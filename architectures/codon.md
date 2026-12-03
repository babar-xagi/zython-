# Codon Architecture (`0.20.8`)

Source inspected: [`/home/xagi/Desktop/zig_com/codon`](file:///home/xagi/Desktop/zig_com/codon/README.md) (`CMakeLists.txt` version `0.20.8`, C++20 compiler targeting LLVM).

Codon is a **static, ahead-of-time (AOT) and ORC-JIT native Python compiler** rather than a dynamic bytecode virtual machine. Instead of boxing values or interpreting instructions at runtime, Codon infers concrete types across the entire program, **monomorphizes** generic functions and classes per call-site type signature, optimizes high-level Python idioms in **CIR (Codon IR)**, and lowers everything to **LLVM IR** for aggressive native CPU or CUDA GPU execution.

---

## 1. End-to-End Compilation Pipeline

As orchestrated by [`Compiler`](file:///home/xagi/Desktop/zig_com/codon/codon/compiler/compiler.h) and [`Compiler::parse` / `Compiler::compile`](file:///home/xagi/Desktop/zig_com/codon/codon/compiler/compiler.cpp):

```mermaid
flowchart LR
    Src["Python / .codon Source"] --> PEG["PEG Parser (grammar.peg via peglib)"]
    PEG --> AST["AST Nodes (pmr::monotonic_buffer_resource)"]
    AST --> TC["Iterative Typechecker & Monomorphizer (LTS-DI)"]
    TC --> TR["TranslateVisitor (AST -> CIR)"]
    TR --> CIR["CIR Optimizer (PassManager: Pythonic, NumPy, Folding, OpenMP)"]
    CIR <-->|"Bidirectional IR Realization"| TC
    CIR --> LL["LLVMVisitor (CIR -> LLVM IR)"]
    LL --> OPT["LLVM Aggressive Opt + GC Alloc Elision + GPU Extraction"]
    OPT --> Out["Native Binary / Python Extension (.so) / ORC LLJIT"]
```

### Stage Breakdown
1. **Parsing ([`grammar.peg`](file:///home/xagi/Desktop/zig_com/codon/codon/parser/peg/grammar.peg))**: Uses `cpp-peglib` compiled at build time (`peg2cpp` generating `codon_rules.cpp` and `omp_rules.cpp` in [`CMakeLists.txt`](file:///home/xagi/Desktop/zig_com/codon/CMakeLists.txt#L105-L117)) to produce AST nodes allocated inside a `std::pmr::monotonic_buffer_resource nodeStorage` arena ([`compiler.h`](file:///home/xagi/Desktop/zig_com/codon/codon/compiler/compiler.h#L34)).
2. **Type Checking & Monomorphization ([`infer.cpp`](file:///home/xagi/Desktop/zig_com/codon/codon/parser/visitors/typecheck/infer.cpp))**: Uses an iterative modified Hindley-Milner engine (`LTS-DI`, capped by `MAX_TYPECHECK_ITER = 1000`). Operators (`+`, `<`, `[]`) are rewritten into magic method calls (`int.__add__`), and untyped Python functions are instantiated (monomorphized) separately for each argument type tuple (e.g., `fib[int]`). Type unification handles static values, generics, traits, classes, unions, and optional types (`Optional[T]`).
3. **AST-to-CIR Translation (`codon/parser/visitors/translate/`)**: Lowers the fully typed AST into **Codon IR (CIR)** (`Node -> Module / Var(Func) / Value(Const, Instr, Flow) / Type`).

---

## 2. Codon IR (CIR) & Domain-Specific Passes

As documented in [`docs/developers/ir.md`](file:///home/xagi/Desktop/zig_com/codon/docs/developers/ir.md) and registered in [`PassManager::registerStandardPasses`](file:///home/xagi/Desktop/zig_com/codon/codon/cir/transform/manager.cpp#L161-L262), CIR sits deliberately *above* LLVM IR so compiler passes can still understand Python/NumPy container semantics:

- **Bidirectional Realization**: CIR passes can call back into the frontend (`Module::getOrRealizeFunc`, `Module::getOrRealizeMethod`, `Module::getOrRealizeType`) to instantiate new specialized Codon standard library helpers on demand mid-optimization.
- **Standard Optimization Pass Pipeline (`manager.cpp`)**:
  - **Pythonic Idiom Passes**: `DictArithmeticOptimization` (collapsing `d[k] = d.get(k, 0) + j` into a single lookup), `ListAdditionOptimization`, `GeneratorArgumentOptimization`, `EnumerateOptimization`, `FormattingOptimization`, `StrAppendOptimization`, `IOCatOptimization`, `GeneratorLoopFusion`.
  - **Lowering Passes**: `PipelineLowering`, `ImperativeForFlowLowering`, `MissingReturnLowering`, `ThrowLowering`, `AsyncForLowering`, `AwaitLowering`.
  - **Dataflow & Module Analyses**: Control Flow Graph (`CFAnalysis`), Reaching Definitions (`RDAnalysis`), Dominators (`DominatorAnalysis`), Escape/Capture (`CaptureAnalysis`), Global Variables (`GlobalVarsAnalyses`), `SideEffectAnalysis`.
  - **NumPy Compiler Passes** (`codon/cir/transform/numpy/`): `NumPyExpressionAnalysis`, `NumPyInlinePass`, `NumPyFusionPass` (fusing array expressions to avoid temporaries), `NumPyLifetimePass`, and `NumPyBoundsCheckElisionPass`.
  - **Constant Folding & Devirtualization**: Multi-round `FoldingPassGroup` (`repeat=5`) and cleanup (`GlobalDemotion` in AOT builds — disabled in JIT mode so REPL/interactive cells can still reference globals).

---

## 3. LLVM Lowering, Object Representation & Polymorphism

Implemented in [`LLVMVisitor`](file:///home/xagi/Desktop/zig_com/codon/codon/cir/llvm/llvisitor.h) and [`optimize.cpp`](file:///home/xagi/Desktop/zig_com/codon/codon/cir/llvm/optimize.cpp):

- **Zero-Overhead Primitives & Value Tuples** ([`docs/developers/compilation.md`](file:///home/xagi/Desktop/zig_com/codon/docs/developers/compilation.md#L107-L144)):
  - `int` -> LLVM `i64` (fixed-width 64-bit integer, deviating from CPython's arbitrary-precision ints unless `Int[N]` / `__py_numerics__`).
  - `float` -> LLVM `double`; `bool` -> LLVM `i8` (C ABI compatible).
  - Immutable `tuple`s lower to by-value LLVM structs (e.g. `{i64, double, i8}`) that SROA/mem2reg routinely eliminates into registers.
  - Built-in operators on primitives use `@llvm` inline IR methods directly inside Codon's stdlib class definitions.
- **Mutable Classes & Inheritance Dispatch**:
  - User classes are heap-allocated and passed by pointer. Non-polymorphic fields resolve to fixed byte offsets.
  - For polymorphic inheritance hierarchies, [`LLVMVisitor`](file:///home/xagi/Desktop/zig_com/codon/codon/cir/llvm/llvisitor.h#L155-L189) tracks `FieldOffsetResolver` (constant offset across all known subtypes, helper function `i64(type_id) -> offset`, or dynamic MRO lookup) and `virtualTargets` thunks. In JIT mode, descriptors can update method tables incrementally across cells.
- **Unicode / String Layout ([`lib.h`](file:///home/xagi/Desktop/zig_com/codon/codon/runtime/lib.h#L22-L45))**:
  - `seq_str_t { uint8_t *ptr; seq_int_t meta; }` packs a 2-bit encoding tag (`ASCII`, `LATIN1`, `UCS2`, `UCS4`) in the upper bits (`bits 56..57`) of `meta` alongside the 56-bit length — allowing $O(1)$ zero-copy UTF-8 fast paths for ASCII strings in [`encode_utf8`](file:///home/xagi/Desktop/zig_com/codon/codon/runtime/lib.cpp#L595-L620).
- **Exceptions**: Uses native Itanium zero-cost unwinding on POSIX (`SEQ_EXCEPTION_CLASS`, custom `seq_personality` in `lib.h`) and Windows SEH (`__try` / `__except` via `seq_exc_filter` in [`jit.cpp`](file:///home/xagi/Desktop/zig_com/codon/codon/compiler/jit.cpp#L68-L154)).

---

## 4. Memory Management: Boehm GC (`bdwgc`) + Allocation Optimization

In [`codon/runtime/lib.cpp`](file:///home/xagi/Desktop/zig_com/codon/codon/runtime/lib.cpp#L281-L552):

- **Conservative Tracing GC**: All dynamic allocations (`seq_alloc`, `seq_alloc_atomic` for pointer-free buffers like strings/numeric arrays, `seq_realloc`, `seq_free`, `seq_register_finalizer`) route to **Boehm-Demers-Weiser GC** (`GC_MALLOC`, `GC_MALLOC_ATOMIC`), eliminating reference-counting traffic in hot loops and requiring no cycle detector.
- **Compiler Escape Optimization ([`optimize.cpp`](file:///home/xagi/Desktop/zig_com/codon/codon/cir/llvm/optimize.cpp#L114-L181))**: Custom LLVM passes analyze `seq_alloc`/`seq_realloc`/`seq_free` calls (`AllocInfo`, `isNeverEqualToUnescapedAlloc`) to demote non-escaping small allocations or eliminate unused heap allocations.
- **JIT Integration**: ORC JIT uses `BoehmGCJITLinkMemoryManager` ([`engine.cpp`](file:///home/xagi/Desktop/zig_com/codon/codon/compiler/engine.cpp#L34-L35)) so GC roots and JIT-compiled globals/sections stay tracked correctly.

---

## 5. Concurrency, OpenMP, GPU & Interop

- **GIL-Free OpenMP Multithreading**: `@par` annotations lower in `OpenMPPass` (`manager.cpp#L242`) to standard OpenMP runtime calls (`libomp`). Crucially, `seq_init` in [`lib.cpp`](file:///home/xagi/Desktop/zig_com/codon/codon/runtime/lib.cpp#L296-L307) registers Boehm GC hooks (`__kmpc_set_gc_callbacks(GC_get_stack_base, GC_register_my_thread, GC_add_roots, GC_remove_roots)`) into a GC-patched `libomp` so parallel threads can allocate safely without races. Loop reductions (`total += 1`) are automatically lowered to atomic/reduction ops.
- **CUDA GPU Kernel Extraction ([`gpu.cpp`](file:///home/xagi/Desktop/zig_com/codon/codon/cir/llvm/gpu.cpp#L15-L45))**: `@gpu.kernel` / `@par(gpu=True)` triggers a `GVExtractor` pass that extracts kernel functions and globals into a separate module targeting `nvptx64-nvidia-cuda`, lowering host launches against that GPU module.
- **ORC LLJIT + Python Interop**: [`Engine`](file:///home/xagi/Desktop/zig_com/codon/codon/compiler/engine.cpp#L18-L72) embeds LLVM ORC `LLJIT` with custom IR optimization transform layers, supporting `@codon.jit` from CPython (`jit/codon/decorator.py`), standalone Python C-extensions (`__py_extension__`), and calling CPython libraries via `from python import ...` (`CODON_PYTHON`).
- **Trade-offs vs Standard Python**: Requires ahead-of-time static typeability (no runtime `eval`, heterogeneous unboxed collections, or arbitrary monkey-patching) and defaults to wrapping 64-bit `i64` instead of unbounded `BigInt`.
