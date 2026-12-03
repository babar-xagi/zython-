# Zython Final Compiler & Runtime Architecture (`v1.0` Blueprint)

> [!IMPORTANT]
> **Design Mandate**: Build a single, self-contained **Pure Rust** Python compiler and VM that synthesizes:
> 1. **Codon's** high-level Pythonic IR optimizations (dict fusion, generator fusion, escape elision) and unboxed loop speed.
> 2. **CPython 3.16's** 100% dynamic semantic fidelity, borrowed stack references (`_PyStackRef`), inline caches, trace-recording Tier-2 optimizer, and free-threaded BRC + QSBR reclamation.
> 3. **Goose's** virtual-memory Data Stacks, zero-annotation provenance/escape safety, packed inline layouts, difference-constraint Bounds-Check Elimination (BCE), and shared-nothing worker threads.
> 4. **Zython `v0.10.0` (`src_rs/`)** foundations: 8-byte NaN-boxed `Value`, `MULTI_THREADED` atomic elision, thread-local slabs, `ShapeRegistry`, lock-free `GlobalIC`, and zero heavy C++/LLVM bloat (`< 2 ms` startup, `~2–3 MB` binary).

---

## 1. Architectural Synthesis Matrix

Each of the four reference architectures solves one dimension extraordinarily well while sacrificing another. Zython Final resolves those tensions by combining their complementary mechanisms inside one unified runtime:

| Design Dimension | Reference Inspiration | What Zython Adopts | What Zython Rejects (Why) |
| :--- | :--- | :--- | :--- |
| **Static vs Dynamic Typing** | **CPython 3.16** + **Codon** | 100% dynamic Python semantics at language level; **speculative monomorphization & guarded trace specialization** at runtime | Requiring AOT whole-program static typing like Codon (breaks `eval`, heterogeneous lists, arbitrary `BigInt`, monkey-patching) |
| **Data Layout & Arrays** | **Goose** + **Zython `src_rs/`** | Unboxed packed storage (`PackedI64`, `PackedF64`, `FlatMatrix2D`), inline OOP slots (`ShapeRegistry` v2), SSO short strings | Uniform `PyObject *` indirection everywhere (CPython) or uniform boxed `*mut Value` lists for numeric matrices (current Zython) |
| **Memory Allocation & Reclamation** | **Goose** + **Zython `src_rs/`** + **CPython 3.16** | **Hybrid Model**: Goose-style virtual-memory **Data Stacks** for frame/loop temporaries + **Thread-Local Slab** + **BRC & QSBR** + container-only cycle sweep | Pure zero-heap (cannot handle Python's arbitrary dynamic escaping graphs) or Boehm conservative GC / leaking arenas |
| **Memory Safety Without Annotations** | **Goose** | Static provenance/escape proofs in compiler + **1-instruction write barrier (`promote_if_scoped`)** on escaping stores + **Difference-Constraint BCE** + guard-tailed stacks | Exposing raw unchecked C-pointers or relying purely on programmer `unsafe` discipline |
| **JIT & Backend Simplicity** | **Zython `src_rs/`** + **Codon CIR** + **CPython Tier-2** | **Pure Rust 3-Tier Engine**: Tier-0 quickened VM -> Tier-A fast scalar JIT -> **Tier-B trace-recording ZIR optimizer + native codegen** | Shipping a 100+ MB LLVM/Clang toolchain inside the runtime (kills `< 2 ms` startup & small binary) or leaving `invoke_tier_b` as a stub |
| **Concurrency** | **Goose** + **Zython `src_rs/`** + **CPython Free-Threaded** | Single-thread **zero-atomic fast path (`MULTI_THREADED`)** + **Shared BRC/QSBR `threading`** + **Goose-style Isolated Worker Channels** | A Global Interpreter Lock (GIL) |

---

## 2. End-to-End Compilation & Execution Pipeline

Instead of maintaining disconnected engines (like legacy `src/interpreter.zig` + `src/vm.zig`), Zython Final preserves and extends `src_rs/`'s **single unified frontend -> bytecode -> 3-tier execution pipeline**:

```mermaid
flowchart LR
    Src["Python Source (.py)"] --> Lex["Indentation Lexer + Pratt Parser"]
    Lex --> Comp["Single-Pass Compiler -> Chunk + ICs"]
    Comp -->|"Optional Cache"| Zyc["Self-Relative Snapshot (.zyc)"]
    Comp --> T0["Tier 0: Borrowed-Stack Quickened VM"]

    T0 -->|"Scalar/1D Fn Warmup >= 8"| TA["Tier A: Fast Abstract-Interp JIT (under 100 us)"]
    TA -->|"Int Overflow / Type Bail"| T0

    T0 -->|"Hot Loop Backedge / OOP / Nested List / Tier-A Bail"| Rec["Trace Recorder (Superblock + Guards)"]
    Rec --> ZIR["ZIR Optimizer (~40 Typed SSA UOps)"]
    ZIR --> Passes["Codon Passes + Goose BCE & Escape-to-Stack"]
    Passes --> Reg["Linear-Scan RegAlloc + x86_64/AArch64 + SIMD"]
    Reg --> TB["Tier B: Native Machine Code (ExecPage)"]

    TB -->|"Guard Fail (Side-Exit Stub)"| Reconst["Frame State Reconstruction"]
    Reconst --> T0
```

### Stage Responsibilities
1. **Frontend ([`src_rs/lexer.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/lexer.rs), [`parser.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/parser.rs), [`compiler.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/compiler.rs))**:
   - Fast single-pass compilation directly into [`Chunk`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bytecode.rs#L308) with inline caches (`AttrIC`, `MethodIC`, `GlobalIC`, plus new `SubscriptIC` and `IterIC`), exception tables, and `cell_var_slots`.
   - Zero heavy AST-arena retention after bytecode emission (`eval`/`exec` reuse the exact same compiler).
2. **Tier 0 — Adaptive Borrowed-Stack VM (evolved [`src_rs/vm.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/vm.rs))**:
   - Starts execution in `< 1.8 ms` total cold wall time.
   - Rewrites cold opcodes into quickened forms (`BinaryAddInt`, `GetSubscriptListInt`, `ForIterRange`, `GetAttrShapeSlot`) and gathers live type/shape/representation profiles inside IC descriptors.
   - Separates **borrowed** stack operands from **owned** stack slots (mirroring CPython's `_PyStackRef` `Py_TAG_REFCNT` optimization) so local arithmetic and attribute reads skip `incref`/`decref` cycles completely.
3. **Tier A — Fast Baseline Method JIT (existing [`src_rs/jit.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/jit.rs))**:
   - Fires early (`JIT_WARMUP_THRESHOLD = 8..12`) for straight scalar/1D numeric functions (`p01` fib/ackermann, `p02` Collatz, `p04` Mandelbrot, `p10` N-Queens), compiling in sub-millisecond time without IR construction overhead.
4. **Tier B — Trace-Recording ZIR Optimizer & Native Codegen (replacing [`invoke_tier_b`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/jit.rs#L2107-L2113))**:
   - Handles everything Tier A refuses: **2D/nested lists, OOP (`PyInstanceObj`), dictionaries, strings, generators/comprehensions, and polymorphic branches** with biased cold paths turned into **side-exit guards** instead of whole-function bailouts.

---

## 3. Value Representation & Goose-Style Inline Data Layouts

Memory bandwidth and pointer chasing—not instruction decoding—determine runtime speed on realistic Python programs (`matrix_multiply_mod`, `dynamic_programming`, `oop_particle_simulation`, `dict_and_string_workload`).

### 3.1 Evolution of the 8-Byte NaN-Boxed `Value`
Currently in [`src_rs/value.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/value.rs#L30-L35), Zython uses `TAG_INT` (`0xFFFC`), `TAG_SPEC` (`0xFFFD`), `TAG_IMM` (`0xFFFE`), and `TAG_PTR` (`0xFFFF`). Notice that negative quiet-NaN prefixes `0xFFF8` through `0xFFFB` remain unused! We exploit two of them without enlarging `Value` beyond **8 bytes**:

```mermaid
flowchart TD
    V["64-bit Value (8 Bytes)"] --> R1["0x0000..0xFFF7: IEEE-754 f64 (Unboxed Float, 0 heap alloc)"]
    V --> R2["0xFFF8..0xFFF9 + 6B: TAG_SMALLSTR (Inline max 5-6 Byte ASCII/UTF-8 String, 0 alloc, 0 RC)"]
    V --> R3["0xFFFB + 48-bit Ptr: TAG_REG_PTR (Goose Data-Stack Temp Ptr, 0 RC, below TAG_PTR)"]
    V --> R4["0xFFFC + i48: TAG_INT (Unboxed Signed 48-bit Int +/-140.7T, promotes to BigInt)"]
    V --> R5["0xFFFD + Tag: TAG_SPEC (None, Missing, False, True, Unboxed Sentinel / Small Borrow Token)"]
    V --> R6["0xFFFE + 48-bit Ptr: TAG_IMM (Immortal Static ObjHeader, 0 RC)"]
    V --> R7["0xFFFF + 48-bit Ptr: TAG_PTR (Slab-Allocated Heap ObjHeader with BRC/RC)"]
```

> [!TIP]
> **Critical Hardware/Instruction-Level Synergy**: Because `TAG_REG_PTR` (`0xFFFB_...`) and `TAG_SMALLSTR` (`0xFFF8_...`) sit numerically **below `TAG_PTR` (`0xFFFF_...`)**, the existing fast path in [`Value::incref`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/value.rs#L148-L170) (`if self.0 >= TAG_PTR`) **automatically skips reference counting for inline strings AND Data-Stack region objects with zero extra branches!**

### 3.2 Unboxed Adaptive Container & Object Layouts (Inspired by Goose & Codon)
Currently, [`PyListObj`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L274-L280) stores every element as a boxed 8-byte `Value` (`*mut Value`), and nested lists (`[[0]*N for _ in range(M)]`) require double indirection plus per-row heap headers. Zython Final introduces **Storage Strategies** dispatched via 3 bits in `ObjHeader::flags` (`repr_kind`) while preserving 100% Python `list` semantics:

| Python Type | Current `src_rs/` Layout | Final Adaptive Inline Layout | Speed & Memory Benefit | Python Fallback Guarantee |
| :--- | :--- | :--- | :--- | :--- |
| **`list` (`PyListObj`)** | Always `*mut Value` array | **`PackedI64`** (`*mut i64`), **`PackedF64`** (`*mut f64`), **`FlatGrid2D`** (`rows, cols, stride, *mut i64/f64`), or **`GenericValue`** (`*mut Value`) | Zero tag checks in loops; 1D/2D `dp[i][j]` compiles to 1 direct `[base + i*stride + j]` load/store; AVX2 SIMD loops | Storing a `float`, `BigInt`, `str`, or aliasing an inner row (`r = dp[i]`) triggers a one-time lossless promotion/split into `GenericValue` |
| **`instance` (`PyInstanceObj`)** | `inline_slots: [Value; 6]` (`Value` tagged only) | **Typed Shape Slots** via `ShapeRegistry` v2: `shape_id` encodes field types (`UnboxedI64`, `UnboxedF64`, `Value`) stored raw inside the 48-byte `inline_slots` (`[u64; 6]`) | `self.x += self.vx * dt` loads straight into `xmm` registers with zero `Value::from_float` NaN canonicalization | Assigning an unexpected type transitions `shape_id` to a boxed slot shape (`Value`), invalidating only affected JIT guards |
| **`str` (`PyStrObj`)** | `PyStrObj` slab + nested Rust heap `String` | **3-Tier String**: `<= 5B` inline in `TAG_SMALLSTR` (0 heap); `6..=23B` inline inside 48B slab (`SSO`); `> 23B` arena/heap UTF-8 buffer + Codon-style `is_ascii` & cached hash | Zero double-pointer chase or second `malloc` for almost all dict keys, identifiers, and tokens | Immutable UTF-8 + `O(1)` byte-slice indexing when `is_ascii == 1`, exact codepoint scan only on non-ASCII |
| **`dict` (`PyDictObj`)** | Polymorphic `DictEntry { hash, key, val }` (`24B`) | Compact **Str-Keyed** & **Int-Keyed** fast paths storing pre-hashed `u64` / inline `i64` keys + `GlobalIC` slot-pointer stability | Faster probing, cache-dense entries, fused `d[k] = d.get(k, 0) + 1` in Tier B | Seamless promotion to generic `value_equals` / `value_hash` table if arbitrary keys are inserted |
| **`tuple` (`PyTupleObj`)** | Heap/slab `Box<[Value]>` | **Scalarized / Data-Stack Tuple**: non-escaping `(a, b)` eliminated completely in registers (SROA) or allocated on `DataStack` (`TAG_REG_PTR`) | Function multi-returns (`return a, b`) and `zip`/`enumerate` pairs allocate **0 bytes** on the heap | If tuple escapes frame (stored in list/global/returned past caller), `promote_if_scoped` clones to slab |

---

## 4. Memory Safety Like Goose — Adapted for Dynamic Python

Goose proves memory safety with **no GC and no lifetime annotations** by combining: (a) virtual-memory $N$ data stacks with guard pages, (b) static root provenance (`Depth(A) <= Depth(B)`), (c) difference-constraint bounds checking, and (d) shared-nothing threads. Dynamic Python allows arbitrary closures, exceptions, and cyclic objects (`a = []; a.append(a)`), so a pure-Goose model alone cannot run general Python.

Zython Final bridges this cleanly with a **3-Zone Provenance-Guarded Memory Architecture**:

```mermaid
flowchart TD
    Alloc["Allocation Request"] --> ESC{"Compiler / Trace Provenance Analysis"}
    ESC -->|"Proven Frame-Local / Loop-Local"| DS["Zone 1: Per-Thread Virtual Data Stack (TAG_REG_PTR)"]
    ESC -->|"Potentially Escapes / Unknown"| SL["Zone 2: Thread-Local Slab Heap (TAG_PTR)"]
    ESC -->|"Compile-Time Constant / Code / Type"| IM["Zone 3: Immortal Static Arena (TAG_IMM)"]

    DS -->|"Virtual 2GB Reserve + Unmapped Guard Tail"| Bump["O(1) Bump Alloc + Watermark Free (sp = saved_sp)"]
    DS -->|"Dynamic Escaping Store (Write Barrier)"| WB["Check: (val & TAG_MASK) == TAG_REG_PTR -> promote_if_scoped()"]
    WB -->|"Deep-Copy/Move to Slab"| SL

    SL -->|"MULTI_THREADED == false"| ST["Non-Atomic RC + Zero SpinLocks"]
    SL -->|"MULTI_THREADED == true"| MT["Biased RC (ob_ref_local / ob_ref_shared) + QSBR Backing Free"]
    SL -->|"Mutable Container Roots Only"| CYC["Incremental Trial-Deletion Cycle Collector"]
```

### The Five Guarantees of Goose-Style Safety in Zython

1. **Per-Thread Virtual-Memory Data Stacks (`DataStack`) for Non-Escaping Data**:
   - Like Goose's virtual data stacks (`GS_STACK_RESERVE` + guard tail), each OS thread reserves a contiguous virtual address space via `mmap` (demand-paged by the OS kernel, periodically returned via `madvise(MADV_DONTNEED)` when high-water drops, with an **unmapped `PROT_NONE` guard page** at the stack boundary).
   - **Zero Relocation Stability**: Inside a `DataStack`, growing scratch lists, intermediate comprehensions, short string builders, or `BigInt` temporaries **never relocate prior frames** and free in **1 CPU store (`stack.sp = frame_saved_sp`)** on loop iteration exit or function return.
2. **Dynamic Provenance & Escape Write Barrier (Eliminating Use-After-Free by Construction)**:
   - Every `DataStack` allocation is tagged `TAG_REG_PTR` (`0xFFFB`) and carries an 8-byte mini-header with `(kind, region_depth)` — **no reference count field**.
   - **Invariant**: A `TAG_REG_PTR` object at `region_depth = d` may **only** be referenced by stack/local slots at depth `>= d` or another `DataStack` object at depth `>= d` (mirroring Goose's `Depth(src) <= Depth(dst)` provenance rule!).
   - **Hardware-Fast Runtime Enforcement**: Any escaping write (`StoreGlobal`, `SetAttr`, `StoreDeref`, storing into a `TAG_PTR` list/dict/tuple, `Return` out of region, or passing across C-API) executes `promote_if_scoped(val, target_depth)`:
     - In 99% of scalar/heap stores, a single masked compare `(val.0 & TAG_MASK) == TAG_REG_PTR` misses cleanly (predicted not-taken).
     - When a scoped object *does* escape dynamically (`x = [i*i for i in range(10)]; global_list.append(x)`), `promote_if_scoped` transparently clones it to the Zone-2 Thread-Local Slab (`TAG_PTR`) and rewrites the reference — making **dangling pointers impossible in Python**, even with `eval` or arbitrary monkey-patching!
   - When Tier-B ZIR proves an object never escapes (`CaptureAnalysis` / Goose provenance), even the write barrier is elided completely.
3. **Biased Reference Counting (`brc`) + QSBR Reclamation on Thread-Local Slabs (`TAG_PTR`)**:
   - Single-threaded execution keeps Zython's existing zero-atomic path in [`src_rs/value.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/value.rs#L151-L191) (`!is_multithreaded()`).
   - Once `mark_multithreaded()` flips `MULTI_THREADED = true`, Zython evolves `ObjHeader` cleanly for lock-free concurrent read safety (inspired by CPython 3.16's `brc.c` + `qsbr.c`):
     - `ob_tid`: creator/owning thread ID. Only the owning thread mutates `ob_ref_local` non-atomically (`0` atomic `lock xadd` overhead for thread-private heap objects even in multi-threaded apps!).
     - Remote threads update `ob_ref_shared` atomically and push merge requests when zeroing.
     - **QSBR Grace-Period Buffer Reclamation**: When `PyListObj` or `PyDictObj` resizes its backing array while another thread or Tier-B lock-free read may be traversing it, the old buffer is placed in a per-thread retirement list and freed only once all active VM/JIT threads pass a bytecode backedge / safe-point epoch (`rd_seq >= wr_seq`). **Zero UAF under concurrent container reads.**
4. **Zero-Overhead-When-Acyclic Cycle Collector**:
   - Standard refcounting alone leaks cycles (`a = []; a.append(a)`). Zone-2 mutable containers (`List`, `Dict`, `Instance`, `ClosureCell`) join an intrusive per-thread generational list.
   - Numeric/string/tuple-only code allocates **0 cyclic candidates** and pays **0% cycle GC cost**. Only when container allocation delta exceeds threshold does an incremental trial-deletion pass trace `ObjKind::visit_children` to reclaim unreachable cycles.
5. **Difference-Constraint Bounds Check Elimination (BCE) & Strict `unsafe` Containment**:
   - Every array/list/slice access is **bounds-checked semantically** (raising `IndexError`, never undefined memory access).
   - In Tier-B ZIR, Goose's Bellman-Ford difference-constraint solver (`l <= r + c` with versioned array length generations `(arr, gen)`) statically proves inner-loop accesses safe (`0 <= i < len`), hoisting the single check above the loop and compiling the body with **zero inner-loop branches**.
   - Inside Rust, all raw `mmap` / pointer writes remain isolated behind audited safe invariants (`DataStack`, `ExecPage`, `SlabAllocator`) verified under `#[deny(unsafe_op_in_unsafe_fn)]`, AddressSanitizer (`-Z sanitizer=address`), and Miri tests for runtime structures.

---

## 5. Tier-B Engine: Trace Recording, ZIR Passes & Side-Exit Deoptimization

To close Zython's largest current performance gap (where [`invoke_tier_b`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/jit.rs#L2107-L2113) is a stub and nested lists/OOP/dicts fall back to Tier 0), Tier B combines **CPython 3.16's trace recording** with **Codon's high-level CIR passes** and **Goose's BCE + register hoisting** — implemented cleanly in ~3–4K lines of pure Rust without LLVM.

```mermaid
sequenceDiagram
    participant VM as Tier-0 Quickened VM
    participant TR as Trace Recorder
    participant OPT as ZIR Optimizer (Codon + Goose Passes)
    participant JIT as Tier-B Native Code (x86_64/AArch64)

    VM->>TR: Loop backedge hot (count >= 32) or Tier-A bail
    Note over TR: Records hot linear path + inline cache observations (ShapeId, PackedI64/F64, GlobalEpoch, BranchBias)
    TR->>OPT: Emit ~40-op Typed SSA ZIR Superblock
    OPT->>OPT: 1. Hoist & Coalesce Guards (ShapeId, Epoch, Repr)
    OPT->>OPT: 2. Pythonic Passes (Dict Fusion, Gen/Comp Fusion)
    OPT->>OPT: 3. Escape/Provenance -> SROA or DataStack (TAG_REG_PTR)
    OPT->>OPT: 4. Difference-Constraint BCE + DataPtr Register Hoisting
    OPT->>JIT: Linear-Scan RegAlloc + Direct Machine Code + SIMD
    JIT-->>VM: Install Executor at Loop Header / Function Meta

    loop Fast Native Execution (Zero Boxing, Zero Inner Bounds Checks)
        VM->>JIT: Enter Tier B with Unboxed Registers
        alt Guard Holds
            JIT->>JIT: Execute Optimized Loop (AVX2 / Inline Slots / Register ALU)
        else Guard Fails (e.g. i48 -> BigInt overflow, ShapeId mismatch, str in int list)
            JIT->>VM: Jump to SideExit Stub -> Restore Stack/Locals/IP -> Resume Tier 0!
        end
    end
```

### The Compact ZIR Pass Pipeline (~40 Typed SSA Micro-Ops)

Why keep ZIR at a Python/Container abstraction level rather than jumping straight from bytecode to assembly? Because **Codon and Goose proved high-level semantics unlock optimizations low-level backends cannot see**:

1. **Trace Superblock Recording (CPython 3.16 model)**:
   - Triggered on hot loop backedges (`Jump` backwards) or OOP/container call chains.
   - Inlines hot small Python callees (`_max_inline_ops = 128`) directly into the loop trace, turning method calls (`p.step(dt)`) into flat straight-line IR.
   - Instead of abandoning compilation on a single rarely taken `if error: raise ...` branch (Tier A's limitation), records the taken branch and inserts a cheap **`GuardTrue` / `GuardFalse` side exit** for the untaken cold branch.
2. **Guard Hoisting & Epoch Coalescing**:
   - Moves invariant guards (`GuardGlobalEpoch`, `GuardCallableEpoch`, `GuardShapeId(obj, s)`, `GuardListRepr(xs, PackedI64)`) to the **loop preheader**, ensuring zero guard checks run inside the inner loop unless a side-effect inside the loop could mutate that object/class.
3. **Pythonic Idiom Passes (Codon CIR model)**:
   - **Dict Arithmetic Fusion**: Collapses `d[k] = d.get(k, 0) + delta` into a single `DictUpdateAdd(d, k, delta)` hash probe.
   - **Comprehension / Generator Fusion**: Rewrites `sum(x * x for x in range(n) if x & 1)` or `[f(x) for x in xs]` directly into an accumulator loop or single-allocation `DataStack`/`Flat` buffer fill with **0 coroutine frames and 0 intermediate `PyListObj` allocations**.
   - **String Builder Coalescing**: Rewrites repeated `s += piece` inside loops using owned-buffer doubling on `DataStack` or `PyStrObj`.
4. **Goose Provenance Escape Demotion & SROA**:
   - Tuples, small `range()` iterators, intermediate `PySliceObj`, and temporary objects whose `Root` never reaches an escaping op are **scalarized into CPU registers (SROA)** or lowered to **bump-allocated `DataStack` (`TAG_REG_PTR`) allocations** with `sp` reset on every loop backedge (`0` slab allocations per iteration!).
5. **Goose Difference-Constraint BCE & Hoisting**:
   - Models loop bounds (`0 <= i`, `i < n`, `n <= len(arr)`) using a compact Bellman-Ford constraint table (capped at 128 facts per block so optimization finishes in `< 200 µs`).
   - Proves `GetListPackedI64` / `SetListPackedI64` / `GetFlatGrid2D` safe -> drops per-iteration bounds checks and negative-index normalization, hoisting `arr.data` pointer into a dedicated callee-saved GPR.
6. **Overflow Range Narrowing + Dual-Arch Register-Allocated Codegen**:
   - Tracks 48-bit/32-bit interval bounds on loop induction variables (`for i in range(N)` when `N` fits comfortably in `i48` and `acc` interval fits `i48`): turns `i48` overflow checks from per-iteration branches into a single preheader range guard (`GuardLoopFitsI48`) + fallback to BigInt slow path!
   - Uses a fast **Linear-Scan Register Allocator** (keeping Python locals & loop accumulators pinned in `rax/rbx/rcx/r12..r15` and `xmm0..xmm7`) emitting clean native **x86_64** (with AVX2 vectorized reductions/mem scans) and an explicit target backend trait for **AArch64** (NEON) — keeping the entire JIT compiler self-contained inside `< 6,000` lines of Rust.
7. **Exact Side-Exit Frame Reconstruction (`DeoptMap`)**:
   - Every guard attaches a compact compressed table (`vm_ip`, `stack_depth`, mapping each live VM stack/local slot to a CPU GPR/XMM/Spill/Constant).
   - If a guard fails mid-iteration, execution jumps to a cold `SideExit` stub that materializes any promoted `Value`s (`i64 -> Value::from_i48`, `f64 -> Value::from_float`, `i64 overflow -> PyBigIntObj`) directly into `VM::stack` and `VM::locals_buf`, restores `CallFrame::ip`, and seamlessly resumes Tier-0 execution with **100% CPython equivalence**.

---

## 6. Dual Concurrency Architecture: Shared `threading` + Isolated Workers

Zython already eliminates CPython's GIL via [`MULTI_THREADED`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/value.rs#L8-L20) and [`SpinLock`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L18-L59). Zython Final combines **100% Python `threading` parity** with **Goose's zero-contention isolated workers**:

```mermaid
flowchart LR
    subgraph ModeA["Mode A: Compatible Shared Threading (threading / ThreadPoolExecutor)"]
        T1["OS Thread 1 (Private DataStack + Slab)"] <-->|"BRC (ob_ref_local / shared) + SpinLock + QSBR"| Shared["Shared Heap Objects (TAG_PTR)"]
        T2["OS Thread 2 (Private DataStack + Slab)"] <-->|"BRC (ob_ref_local / shared) + SpinLock + QSBR"| Shared
    end

    subgraph ModeB["Mode B: Goose-Style Isolated Workers (zython.workers / isolated=True)"]
        W1["Worker 1 (Private DataStack + Private Heap, 0 Atomics)"] -->|"Move (rc == 1) or Deep-Copy Channel"| Q["Typed Lock-Free SPSC/MPMC Queue"]
        Q -->|"Move (rc == 1) or Deep-Copy Channel"| W2["Worker 2 (Private DataStack + Private Heap, 0 Atomics)"]
        RO["Immortal Shared Globals & Code (TAG_IMM)"] -.->|"Read-Only (0 Locks)"| W1
        RO -.->|"Read-Only (0 Locks)"| W2
    end
```

- **Mode A (Default Python Compatibility)**: Any `threading.Thread` sees standard shared globals, lists, dicts, `Lock`, `RLock`, `Semaphore`, and `Event`. Flipping `MULTI_THREADED = true` switches on atomic Biased RC merges, fine-grained critical-section locks, and QSBR array reclamation — preserving **zero-overhead single-threaded speed** whenever only 1 thread runs.
- **Mode B (High-Throughput Parallel Compute)**: Inspired directly by Goose's worker threads and `contained` fault isolation, workers spawned with isolated contexts run on thread-local `DataStack`s and private non-atomic `SLAB_CACHE`s (`ob_tid == self`, zero `SpinLock` contention, shared read-only `TAG_IMM` constants/code chunks), exchanging data via typed message queues that perform **zero-copy pointer moves** whenever `rc == 1` (`unique_ownership`) or deep-copy flat buffers — plus panic/exception containment so a failing worker returns a Python `Error` without crashing sibling workers.

---

## 7. 100% Compatibility, Serialization (`.zyc`) & C-API Bridge

### 7.1 Zero-Compromise Python Semantics
Every optimization in Zython Final is **speculative and reversible**:
- **Arbitrary-Precision `BigInt`**: Operations in Tier A and Tier B execute in native 48-bit/64-bit registers, with overflow checks (`jo`) or loop-header interval guards triggering exact promotion to [`PyBigIntObj`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L918-L941) / Tier-0 fallback.
- **Dynamic Reflection (`eval`, `exec`, `sys._getframe`, `setattr`, `__class__` assignment)**:
  - `eval`/`exec` invoke the fast single-pass compiler directly at runtime.
  - Frames run in contiguous `VM::stack`/`locals_buf` without allocating heap frame objects; Python frame inspection materializes wrappers lazily on demand (CPython 3.16 pattern).
  - Mutating classes, globals, or functions bumps [`GLOBAL_EPOCH`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bytecode.rs#L284-L306), [`CALLABLE_EPOCH`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bytecode.rs#L285), or `ShapeRegistry` version tags, invalidating only dependent inline caches and JIT traces.
- **Generators & `async`/`await`**: Heap state machines embed their suspended frame slice cleanly; simple non-yielding generator expressions inside loops are eliminated completely by ZIR's Generator Loop Fusion pass.

### 7.2 Safe CPython C-API & `ctypes` Bridge (`src_rs/capi.rs`)
To maintain compatibility with compiled C `.so` extensions via [`src_rs/capi.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/capi.rs) (`CPyObject`, `CPyListObject`, `PyModuleDef`) while keeping Zython objects free of 16B–32B CPython headers:
- **Boundary Materialization Protocol**:
  1. Any `TAG_REG_PTR` Data-Stack value crossing into C (`capi.rs` or `ctypes`) is **immediately promoted to Zone-2 Slab (`TAG_PTR`)** so C code never holds pointers into a thread's unwinding `DataStack`.
  2. Unboxed `PackedI64`/`PackedF64`/`FlatGrid2D` lists or `TAG_SMALLSTR` values lazily allocate and link a canonical `CPyObject` proxy inside a thread-safe `CProxyTable` (and synchronize elements when mutated via `PyList_SetItem`), letting pure-Python execution stay lean while C extensions operate on exact CPython binary ABI structs.

### 7.3 Goose-Inspired Self-Relative Bytecode & Snapshot Cache (`.zyc`)
Borrowing Goose's self-relative pointer offsets (`T&<u32>` -> zero-copy position-independent serialization):
- Compiled [`Chunk`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bytecode.rs#L308) trees, string tables, constant pools, and shape templates serialize into contiguous **position-independent `.zyc` bytecode blobs** using 32-bit relative offsets.
- Warm reloads validate a fast 64-bit source content hash (`hash_bytes`) and `mmap`/read the pre-compiled image directly without re-lexing or re-parsing stdlib modules, keeping large multi-file applications under `~2–3 ms` startup.

---

## 8. Expected Performance & Memory Profile vs Reference Systems

By preserving Zython `v0.10.0`'s strengths while closing the `invoke_tier_b` and container-boxing gaps, Zython Final targets the following envelope across all core Python workload classes:

| Workload Class | Zython `v0.10.0` (Today) | Target Bottleneck Removed in Final Architecture | Expected Target Envelope |
| :--- | :--- | :--- | :--- |
| **Scalar / Recursion Loops (`p01`, `p02`, `p04`, `p10`)** | Already **3.07x–7.37x** faster than CPython | Tier-B linear-scan register allocation + loop overflow narrowing + tail-call self-recursion | Faster than Tier A, zero `Value` spill on branches |
| **Nested Lists & 2D Grids (`p05`, `p09`, `p11`, `p15`)** | `0.32x–0.91x` (Tier-B stub falls back to VM) | `PackedI64`/`PackedF64`/`FlatGrid2D` + **Tier-B Trace + Goose BCE** + `DataPtr` register hoisting | **10x–30x+ faster than CPython** (near-C/Codon loop density) |
| **OOP Hierarchies & Simulations (`p13`)** | VM fallback (`< 1x` CPython) | `ShapeRegistry` v2 unboxed inline float/int slots + **Method inlining & shape-guarded Tier-B traces** | **5x–15x+ faster than CPython** |
| **Dicts, Strings & Comprehensions (`p14`)** | VM dict lookups + string heap allocs | `TAG_SMALLSTR` / SSO + **Codon Dict Arithmetic Fusion** + Generator Fusion + `DataStack` temp strings | **3x–8x+ faster than CPython**, ~3x fewer heap allocations |
| **Temporary Allocation / Peak Memory** | Already **53.5% lower geomean RSS** than CPython via slab | `DataStack` zero-RC loop/frame temporaries + unboxed `8B/elem` arrays + cyclic container sweep | Flat constant RSS on long-running loops & zero memory leaks on reference cycles |
| **Cold Startup & Binary Footprint** | `1.79 ms` startup, `1.71 MB` release binary | Pure Rust backend (no LLVM/libtcc) + `.zyc` self-relative snapshot cache | `< 2.0 ms` cold start, `~2.2–2.8 MB` standalone binary |

---

## 9. Incremental Implementation Roadmap (`src_rs/` -> `v1.0`)

Because `src_rs/` already passes `223 / 223` differential tests and `255 / 255` feature probes cleanly, Zython Final can be rolled out **incrementally without breaking compatibility at any step**:

1. **Phase 1 — Memory Layout & Data Stack Foundation (`value.rs`, `objects.rs`)**:
   - Add `TAG_REG_PTR` (`0xFFFB`) and `TAG_SMALLSTR` (`0xFFF8..0xFFF9`) to [`Value`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/value.rs#L44), keeping `>= TAG_PTR` RC invariant untouched.
   - Implement per-thread virtual `DataStack` in [`src_rs/value.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/value.rs) (`mmap` + guard page + `promote_if_scoped` write barrier) and container-only cycle collector (`ObjKind::visit_children`).
   - Add `PackedI64`, `PackedF64`, and `FlatGrid2D` representations to [`PyListObj`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L274) with lossless fallback promotion on heterogeneous write or row alias.
2. **Phase 2 — Borrowed VM Stack & OOP Typed Shapes (`bytecode.rs`, `vm.rs`, `objects.rs`)**:
   - Add borrowed local/operand fast paths (`LoadFastBorrow`) in [`vm.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/vm.rs) + `SubscriptIC` / `IterIC` descriptors in [`bytecode.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bytecode.rs).
   - Upgrade [`ShapeRegistry`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L1011) to track unboxed `f64`/`i64` slot types inside [`PyInstanceObj::inline_slots`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L1228).
3. **Phase 3 — Tier-B Trace Recorder & ZIR Optimizer (`jit.rs` -> `jit/` module)**:
   - Replace [`invoke_tier_b`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/jit.rs#L2107-L2113) with a modular pure-Rust `jit/` subsystem: `recorder.rs` (superblock traces + guards), `zir.rs` (~40 SSA UOps), `passes.rs` (Guard hoisting, Codon dict/generator fusion, Goose Escape-to-DataStack + Bellman-Ford BCE), `regalloc.rs` (linear scan), `emit_x86_64.rs` (plus SIMD), and `deopt.rs` (exact Tier-0 frame reconstruction).
4. **Phase 4 — Free-Threaded BRC + QSBR & Goose Isolated Workers (`value.rs`, `objects.rs`, `stdlib.rs`)**:
   - Upgrade multithreaded `ObjHeader` (`MULTI_THREADED == true`) to Biased RC (`ob_tid`, `ob_ref_local`, `ob_ref_shared`) + epoch QSBR reclamation for concurrent container resizes.
   - Expose isolated message-passing worker channels (`zython.workers` + isolated `ThreadPoolExecutor` fast path).
5. **Phase 5 — Snapshot Serialization & Multi-Arch Backend**:
   - Add position-independent `.zyc` bytecode/constant snapshots and an `emit_aarch64.rs` backend sharing the exact same `ZIR` + `regalloc.rs` pipeline.
