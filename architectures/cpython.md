# CPython Architecture (`3.16.0 alpha 2+dev`)

Source inspected: [`/home/xagi/Desktop/zig_com/cpython`](file:///home/xagi/Desktop/zig_com/cpython/README.rst) (`InternalDocs/*.md`, `Include/`, `Python/`, `Tools/jit/`).

CPython is the **reference dynamic Python runtime** built around 100% Python semantic fidelity, C-API compatibility, and a multi-tier adaptive VM. In the inspected `3.16.0a2+dev` tree, CPython combines:
1. A **Tier-1 Specializing Adaptive Interpreter (PEP 659)** with inline caches and three selectable dispatch backends (switch, computed-goto, tail-call).
2. A **Tier-2 Trace-Recording Micro-op (`uop`) Optimizer + Copy-and-Patch JIT** (`Python/optimizer.c`, `Python/jit.c`, `Tools/jit/template.c`).
3. **Dual Threading & Memory Architectures**: classic GIL build (16-byte `PyObject` + doubly-linked generational GC) **or** Free-Threaded build (`Py_GIL_DISABLED`: biased refcounting `brc.c`, `PyMutex` critical sections, Mimalloc heaps, and QSBR `qsbr.c`).

---

## 1. Compilation Pipeline: PEG Parser to Bytecode

Documented in [`InternalDocs/compiler.md`](file:///home/xagi/Desktop/zig_com/cpython/InternalDocs/compiler.md):

```mermaid
flowchart LR
    Src["Python Source"] --> Lex["Tokenizer (Parser/lexer + Parser/tokenizer)"]
    Lex --> PEG["Token-Stream PEG Parser (Grammar/python.gram -> parser.c)"]
    PEG -->|"Allocated in PyArena"| AST["ASDL AST (Python.asdl -> _PyAST_*)"]
    AST --> Sym["Symtable + Instruction Sequence (compile.c / instruction_sequence.c)"]
    Sym --> CFG["CFG Flowgraph Optimizer (flowgraph.c)"]
    CFG --> Asm["Bytecode Assembler (assemble.c)"]
    Asm --> CO["PyCodeObject (16-bit Code Units + Inline Caches + co_executors)"]
```

- **Token-Stream PEG Parser**: Parses tokens rather than raw characters using C rules auto-generated from [`Grammar/python.gram`](file:///home/xagi/Desktop/zig_com/cpython/Grammar/python.gram).
- **Arena Allocation (`PyArena`)**: Compiler nodes (`Python.asdl`) allocate into a `PyArena` (`Python/pyarena.c`) freed in a single sweep after bytecode assembly (`PyArena_Free()`).
- **16-Bit Code Units & `EXTENDED_ARG`** ([`InternalDocs/interpreter.md`](file:///home/xagi/Desktop/zig_com/cpython/InternalDocs/interpreter.md#L46-L149)): Instructions are `_Py_CODEUNIT` words (8-bit `opcode`, 8-bit `oparg`; larger operands chain up to three `EXTENDED_ARG` prefixes). Inline cache slots sit inline inside the bytecode stream as extra `_Py_CODEUNIT` structs (`JUMPBY(n)` skips them during execution), zeroed on disk for endian-neutral `.pyc` serialization.

---

## 2. Tier-1 Interpreter: Dispatch, Frames, Specialization & `_PyStackRef`

### Contiguous Frame Stack (`_PyInterpreterFrame`) & Call Inlining
- Python-to-Python calls in `CALL` push a lightweight `_PyInterpreterFrame` directly onto a per-thread contiguous chunk stack (`_PyThreadState_PushFrame` / `_PyFrame_PushUnchecked`) instead of allocating a heap `PyFrameObject` per call, jumping inside `_PyEval_EvalFrameDefault` without consuming C stack frames unless a C extension intervenes (`frame->is_entry`).
- Full `PyFrameObject`s are materialized lazily only on introspection (`sys._getframe()` / `PyEval_GetFrame()`). Generators and `async` coroutines embed a `_PyInterpreterFrame` inside the generator heap object and swap it onto the thread stack on resume.

### Tagged Stack References (`_PyStackRef`)
Documented in [`InternalDocs/stackrefs.md`](file:///home/xagi/Desktop/zig_com/cpython/InternalDocs/stackrefs.md):
- Evaluation stack entries are tagged pointer-sized `_PyStackRef` values rather than plain `PyObject *`:
  - `Py_TAG_REFCNT` unset: owned strong reference.
  - `Py_TAG_REFCNT` set: borrowed reference (e.g., `LOAD_FAST_BORROW` skips both `INCREF` and `DECREF`) or immortal/deferred refcounted object.
  - `Py_INT_TAG` set: **unboxed small integer stored inline directly inside the stackref** (no heap `PyLongObject` allocation on the eval stack!).

### PEP 659 Adaptive Specialization
Defined in [`Python/bytecodes.c`](file:///home/xagi/Desktop/zig_com/cpython/Python/bytecodes.c) via a DSL generating `Python/generated_cases.c.h` (`Python/specialize.c`):
- Cold instructions count down inline cache counters and self-rewrite into type-specialized opcodes (e.g., `LOAD_GLOBAL` -> `LOAD_GLOBAL_MODULE` / `LOAD_GLOBAL_BUILTIN`, checking `globals->keys->dk_version == expected_version` before indexing `entries[cache->index].me_value`).
- Each specialized opcode checks `DEOPT_IF(...)` invariants and reverts to the generic base opcode if assumptions fail.

### Three Interpreter Dispatch Engines
Configured at build time ([`InternalDocs/interpreter.md`](file:///home/xagi/Desktop/zig_com/cpython/InternalDocs/interpreter.md#L508-L540)):
1. **Switch-case** (portable ANSI C fallback).
2. **Computed-goto** (`--with-computed-gotos`, labels-as-values).
3. **Tail-calling interpreter** (`--with-tail-call-interp`): small per-opcode C functions chaining via Clang/MSVC `musttail` + `preserve_none` calling conventions to avoid register spills in one giant switch function.

---

## 3. Tier-2 Execution Engine & Copy-and-Patch JIT

Documented in [`InternalDocs/jit.md`](file:///home/xagi/Desktop/zig_com/cpython/InternalDocs/jit.md), [`Python/tier2_engine.md`](file:///home/xagi/Desktop/zig_com/cpython/Python/tier2_engine.md), [`Python/jit.c`](file:///home/xagi/Desktop/zig_com/cpython/Python/jit.c), and [`Tools/jit/template.c`](file:///home/xagi/Desktop/zig_com/cpython/Tools/jit/template.c):

```mermaid
flowchart TD
    T1["Tier-1 Adaptive Interpreter"] -->|"Backedge JUMP_BACKWARD / RESUME counter hot"| Rec["Trace Recording Mode (ENTER_TRACING -> TRACE_RECORD)"]
    Rec -->|"Translates bytecodes -> uops"| UOpt["Micro-op Optimizer (optimizer_analysis.c -> _PyExecutorObject)"]
    UOpt -->|"Patches JUMP_BACKWARD -> ENTER_EXECUTOR"| Exec{"Build Mode"}
    Exec -->|"--enable-experimental-jit=interpreter"| T2I["Tier-2 UOp Interpreter (executor_cases.c.h)"]
    Exec -->|"--enable-experimental-jit"| JIT["Copy-and-Patch Native JIT (_PyJIT_Compile + jit_stencils.h)"]
    JIT -->|"Cold side exit hot"| Rec
    JIT -->|"DEOPT_IF / _EXIT_TRACE"| T1
    JIT -->|"Hot exit tailcall (TIER2_TO_TIER2)"| JIT
```

- **Trace Recording**: When a loop backedge (`JUMP_BACKWARD`) triggers backoff thresholds, the interpreter enters tracing mode (`ENTER_TRACING()`), translating executed Tier-1 instructions and inline cache observations into a linear/single-loop **superblock** of micro-ops (`uop`s).
- **Micro-op Optimization & Executor Graph**: `_Py_uop_analyze_and_optimize` (`Python/optimizer_analysis.c`) produces an `_PyExecutorObject` cached in `code->co_executors` (and registered in `interp->executor_blooms` / `executor_ptrs` for fast invalidation if globals/types mutate). Hot side exits (`EXIT_IF`) can trace-chain via `musttail` jumps (`TIER2_TO_TIER2`) with top-of-stack register caching (`_tos_cache0`, `_tos_cache1`, `_tos_cache2`).
- **Copy-and-Patch JIT (`jit.c` + `Tools/jit/template.c`)**: At CPython build time, LLVM pre-compiles each micro-op stencil from `executor_cases.c.h` into `jit_stencils.h`. At runtime, `_PyJIT_Compile` stitches pre-compiled machine-code byte stencils into executable `mmap` pages (`jit_alloc`) and patches immediate operands (`_oparg`, `_operand0_64`, `_target`, `_JIT_JUMP_TARGET`) — yielding fast JIT compilation without shipping LLVM at runtime.

---

## 4. Dual Memory & Concurrency Architecture (GIL vs Free-Threaded)

Defined in [`Include/object.h`](file:///home/xagi/Desktop/zig_com/cpython/Include/object.h#L127-L167), [`InternalDocs/garbage_collector.md`](file:///home/xagi/Desktop/zig_com/cpython/InternalDocs/garbage_collector.md), [`Python/brc.c`](file:///home/xagi/Desktop/zig_com/cpython/Python/brc.c), and [`InternalDocs/qsbr.md`](file:///home/xagi/Desktop/zig_com/cpython/InternalDocs/qsbr.md):

| Component | Default GIL Build | Free-Threaded Build (`Py_GIL_DISABLED`) |
| :--- | :--- | :--- |
| **`PyObject` Header** | **16 bytes** (`ob_refcnt` 32-bit + `ob_overflow` + `ob_flags` + `ob_type`) | **32 bytes** (`ob_tid`, `ob_flags`, 1B `ob_mutex`, 1B `ob_gc_bits`, `ob_ref_local`, `ob_ref_shared`, `ob_type`) |
| **Reference Counting** | Single non-atomic `ob_refcnt` serialized by GIL; `PyGC_Head` (`_gc_next`, `_gc_prev`, 16B before object) tracks containers | **Biased Reference Counting**: owning thread (`ob_tid`) mutates `ob_ref_local` non-atomically; remote threads atomically update `ob_ref_shared` & enqueue merges via `_Py_brc_queue_object` |
| **Contention Reduction** | Global Interpreter Lock serializes Python threads | `ob_tid == 0` / immortal objects (`_PyStackRef` deferred refcounting for functions/types/modules) skip RC updates completely |
| **Allocator & Safety** | `pymalloc` arenas / system allocator | **Mimalloc** type-stable pages (`mi_page_t` retained until QSBR safe so concurrent lockless reads still see valid `ob_tid`/refcnt headers) |
| **Safe Reclamation** | Immediate `free` under GIL | **QSBR** (`wr_seq` / per-thread read seq / `rd_seq` updated at `eval_breaker` with 1 MiB / 127-item deferred advance batching) protects lock-free dict/list backing array resizes (`PyDictKeysObject`, `_PyListArray`) |
| **Cyclic GC** | Generational doubly-linked GC (`gc_gil.c`) using `tp_traverse` + `gc_ref` subtraction | Stop-the-world pause (`_PyEval_StopTheWorld` in `gc_free_threading.c`) scanning all tracked containers & thread stackrefs |
| **Container Locking** | Protected by GIL | Per-object `PyMutex` + **Critical Sections** (`critical_section.c`), lock-free concurrent reads on lists/dicts where safe |

- **Strength**: 100% compatibility with dynamic Python semantics and CPython C-API extensions while progressively removing lock and dispatch overhead via Tier-1/Tier-2 JIT and free-threading.
- **Cost**: Per-object heap headers (`16B–32B` + GC/Mimalloc metadata), `PyObject *` indirection on heap containers, and interpreter/trace-exit overhead prevent native C/Rust loop density on polymorphic/OOP code.
