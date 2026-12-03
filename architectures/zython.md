# Zython Architecture (Rust `2024` & Legacy Zig `0.17.1`)

Source inspected: [`/home/xagi/Desktop/zig_com/zython-`](file:///home/xagi/Desktop/zig_com/zython-/Cargo.toml) (`src_rs/*.rs`, `src/*.zig`, `final_benchmark/`, `tests/`).

Zython is a custom, zero-dependency Python runtime targeting full Python compatibility (`223 / 223` differential tests passing against CPython `3.14.4`) with fast startup (`1.79 ms` empty script, `1.71 MB` release binary), low peak memory (`53.5%` lower geomean RSS than CPython), true GIL-free multithreading, and a custom native x86_64 machine-code JIT.

The repository preserves **two complete implementations**:
1. **Production Rust `2024` Engine (`src_rs/`, `16` modules, `~27,521` LOC)** — active [`target/release/zython`](file:///home/xagi/Desktop/zig_com/zython-/target/release/zython) runtime solving Zig's memory leaks, correctness bugs, and stencil-only JIT limitations.
2. **Legacy Zig `0.17.1` Engine (`src/`, `15` modules, `~10,078` LOC)** — historical baseline [`zig-out/bin/zython`](file:///home/xagi/Desktop/zig_com/zython-/zig-out/bin/zython) kept intact for benchmark and correctness comparisons.

---

## 1. Current Rust Architecture (`src_rs/`)

```mermaid
flowchart LR
    Src["Python Source"] --> Lex["Lexer (lexer.rs, token.rs)"]
    Lex --> Parse["Pratt Parser (parser.rs -> ast.rs)"]
    Parse --> Comp["Single-Pass Compiler (compiler.rs -> Chunk / GlobalIC / Opcode)"]
    Comp --> VM["Stack-Window Bytecode VM + Quickening (vm.rs, bytecode.rs)"]
    VM -->|"Warmup count >= 12"| A["Tier-A Abstract Interp + x86_64 JIT (jit.rs)"]
    VM -.->|"Nested Lists / OOP Fallback (Tier-B Stub)"| VM
    A -->|"Deopt / Bail (Int overflow, Div0, IndexError)"| VM
    VM <--> Obj["Thread-Local Slab + RC + ShapeRegistry + Compact Dict (objects.rs, value.rs)"]
    VM <--> Ext["Builtins, BigInt, Stdlib, CPython C-API & ctypes (builtins.rs, bigint.rs, stdlib.rs, capi.rs)"]
```

### Module Inventory (`src_rs/`)
- **Frontend**: [`token.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/token.rs) (`155` lines), [`lexer.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/lexer.rs) (`626` lines), [`ast.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/ast.rs) (`287` lines), [`parser.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/parser.rs) (`1,469` lines). Indentation-aware scanner + Pratt precedence parser producing AST nodes (including `AnnAssign`, f-strings, match/comprehensions, decorators, `async`/`yield`).
- **Compiler & Bytecode ([`compiler.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/compiler.rs) `2,190` lines, [`bytecode.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bytecode.rs) `473` lines)**: Emits register-windowed stack bytecode (`Chunk`) with fast-local superinstructions (`LoadFast0..3`, `StoreFast0..3`), `InplaceAddLocal`, specialized arithmetic/comparison targets (`BinaryAddInt`, `BinaryAddFloat`, `BinaryAddStr`, `CmpLtInt`, `CmpLtFloat`), and pre-allocated [`GlobalIC`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bytecode.rs#L255) cache descriptors.
- **8-Byte NaN-Boxed `Value` ([`value.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/value.rs) `389` lines)**:
  - `0x0000_0000_0000_0000 .. TAG_INT`: Native IEEE-754 `f64` (higher NaN bits canonicalized).
  - `TAG_INT  = 0xFFFC_...`: Signed **48-bit inline integer (`i48`, ±140.7 trillion)** stored unboxed directly inside `Value` (overflows promote cleanly to [`PyBigIntObj`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bigint.rs)).
  - `TAG_SPEC = 0xFFFD_...`: `None`, `Missing`, `False`, `True`, control-flow sentinels.
  - `TAG_IMM  = 0xFFFE_...`: **Immortal static object pointers** (reference-count updates completely skipped).
  - `TAG_PTR  = 0xFFFF_...`: **Heap reference-counted object pointers** (`ObjHeader`).
- **Zero-Cost Single-Thread Optimization + Free-Threaded Safety (`value.rs` & [`objects.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L14-L59))**:
  - A global `MULTI_THREADED: AtomicBool` starts `false`. Until a second OS thread spawns (`mark_multithreaded()`), `rc` updates execute non-atomic `Relaxed` loads/stores and every container [`SpinLock`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L18-L59) compiles down to a **zero-atomic null-pointer no-op**. Once multithreaded, RC uses `fetch_add`/`fetch_sub` atomics and fine-grained locks — true GIL-free parallel speedup (`4x` threaded probe `0.044s` vs `0.113s` serial).
- **Thread-Local Slab Allocator & Matched Deallocation (`objects.rs`, `3,305` lines)**:
  - Small/frequent Python objects allocate/free via thread-local size-class slabs (`slab_alloc_typed` / `slab_dealloc_typed`), eliminating Zig's leaking arena (`p11` RSS dropped `657,092 KB -> 10,196 KB`, `p14` `208,964 KB -> 8,584 KB`).
  - **Compact Dict/Set**: Hash-indexed sparse `indices: Vec<i32>` + dense `entries: Vec<DictEntry>` (mirroring CPython's compact insertion-ordered dict) with fast FNV/splitmix hashing (`hash_bytes`, `hash_i64`) and `PyStrObj` cached hashes + $O(1)$ ASCII fast path.
  - **OOP Hidden Classes**: [`ShapeRegistry`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L1011) transitions object layouts dynamically; [`PyInstanceObj`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/objects.rs#L1222-L1230) holds `class`, `shape_id` (offset `16`), and **`inline_slots: [Value; 6]`** (offset `24..72`) before spilling to `overflow`.
  - **Stable Global ICs**: `PyModuleObj::dict` holds `HashMap<String, Box<Value>>` with `get_slot_ptr`, so scalar module global writes update in-place without invalidating [`GlobalIC`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bytecode.rs#L255) or compiled JIT caches (`current_callable_epoch()` separates structural callable/closure mutations from scalar updates).
- **Virtual Machine ([`vm.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/vm.rs) `5,656` lines)**:
  - Stack + locals live in contiguous `Vec<Value>` buffers (`CallFrame` stores `stack_base` and `locals_base`).
  - Adaptive quickening rewrites generic arithmetic/comparison/attr opcodes in-place on first homogeneous execution.
  - Warm functions (`JIT_WARMUP_THRESHOLD = 12`) attempt native compilation in `jit.rs`.
- **Genuine Native x86_64 Tier-A JIT ([`jit.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/jit.rs) `2,113` lines)**:
  - **Zero hardcoded function names**: Uses abstract interpretation (`ValType`: `Int`, `Float`, `Bool`, `NoneType`, `ListInt`, `ListFloat`, `ListSeedInt`, `ListSeedFloat`, `RangeFn`, `RangeIter`, `SelfFn`, `PeerFn`, math/list builtins) over reachable bytecode IPs (`!ana.reachable[ip]` skipped).
  - Emits x86_64 machine code directly into `mmap` executable pages (`PROT_READ | PROT_WRITE -> PROT_EXEC`, `ExecPage`), generating custom `trampoline` + `inner_entry` native calls using unboxed SysV registers (`rax`, `xmm`), `JitCtx` deopt/exception handling (`bail` codes `1..4` for deopt, `RecursionError`, `ZeroDivisionError`, `IndexError` + `Drop` temp cleanup), direct lock-free `PyFunctionObj::jit_meta` pointers, and C helpers (`jit_list_repeat`, `jit_list_range`).
  - Achieves **`7.37×`** (`p01`), **`4.06×`** (`p10`), **`4.04×`** (`p04`), and **`3.07×`** (`p02`) speedups vs CPython `3.14.4`.
  - **Known Limitation**: [`invoke_tier_b`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/jit.rs#L2107-L2113) is still a stub returning `None`, so nested lists (`matrix[i][j]`, `dp[i][j]`), OOP `PyInstanceObj` dispatch (`p13`), and dict/string loops stay on the bytecode VM (`0.32×–0.91×` of CPython).
- **Builtins, C-API & Stdlib**: [`bigint.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/bigint.rs) (`743` lines), [`builtins.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/builtins.rs) (`3,168` lines), [`stdlib.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/stdlib.rs) (`3,791` lines), [`capi.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/capi.rs) (`776` lines for CPython C-API `.so` extensions & `ctypes.CDLL`), [`main.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/main.rs) (`258` lines), and [`repl.rs`](file:///home/xagi/Desktop/zig_com/zython-/src_rs/repl.rs) (`89` lines).

---

## 2. Legacy Zig Architecture (`src/`) & Why It Was Rewritten

The original Zig `0.17.1` implementation (`build.zig`, `src/*.zig`) proved the initial concept (`1.89 ms` startup) but suffered from structural bottlenecks documented in [`final_benchmark/`](file:///home/xagi/Desktop/zig_com/zython-/final_benchmark/results/bench.json):

| Area | Legacy Zig `src/` | Current Rust `src_rs/` |
| :--- | :--- | :--- |
| **`Value` Representation** | Large Zig tagged union (`src/value.zig`, `1,364` lines) | 8-byte NaN-boxed `Value` (`i48`, `f64`, tags) |
| **Memory Allocation** | Arena / non-reclaiming dynamic allocations causing huge RSS spikes (`p11`: `657,092 KB`, `p14`: `208,964 KB`) | Thread-local slab allocator + matched typed `decref`/`drop_object` (`p11`: `10,196 KB`, `p14`: `8,584 KB`) |
| **Execution Architecture** | Hybrid AST tree-walker ([`src/interpreter.zig`](file:///home/xagi/Desktop/zig_com/zython-/src/interpreter.zig) `3,541` lines, `env_pool: [2048]`) + early stack VM ([`src/vm.zig`](file:///home/xagi/Desktop/zig_com/zython-/src/vm.zig) `1,130` lines, `[16384]Value` stack) | Unified bytecode compiler + quickened register-window VM (`vm.rs`) + full Python feature parity |
| **OOP Instances** | Linear 16-slot name-string scan (`inline_slots: [16]FieldSlot` in `src/value.zig#L663`) | `ShapeRegistry` hidden classes + 6-slot inline storage + `shape_id` cache field |
| **JIT Compilation** | Proof-of-concept stencil matcher checking hardcoded function names (`"fib"`, `"count_primes"`, `"insertion_sort"`, `"taylor_exp"`, `"compute_step"` in [`src/jit.zig`](file:///home/xagi/Desktop/zig_com/zython-/src/jit.zig#L143-L193)) | General bytecode abstract-interpretation Tier-A x86_64 codegen (`jit.rs`, zero hardcoded names) |
| **Differential Correctness** | `94 / 223` passing (`2` crashes) in [`correctness.json`](file:///home/xagi/Desktop/zig_com/zython-/final_benchmark/results/correctness.json) | **`223 / 223` passing** in `diff_tester.py`, **`255 / 255`** in `method_matrix.py` |
