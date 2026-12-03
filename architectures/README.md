# Language & Runtime Architectures Reference

This directory documents the internal compiler, virtual machine, type system, memory model, and concurrency architectures of all four repositories in `/home/xagi/Desktop/zig_com`:

- **[`codon.md`](file:///home/xagi/Desktop/zig_com/zython-/architectures/codon.md)** — **Codon (`0.20.8`)**: Static AOT/ORC-JIT Python compiler with Hindley-Milner (`LTS-DI`) inference, monomorphization, bidirectional CIR, LLVM backend, OpenMP + NVPTX GPU extraction, and Boehm GC.
- **[`cpython.md`](file:///home/xagi/Desktop/zig_com/zython-/architectures/cpython.md)** — **CPython (`3.16.0 alpha 2+dev`)**: Token-stream PEG parser, Tier-1 PEP 659 adaptive bytecode interpreter (switch / computed-goto / `musttail`), `_PyStackRef` tagged stack refs, Tier-2 micro-op trace optimizer + Copy-and-Patch JIT, and dual GIL / Free-Threaded (`brc` + QSBR + Mimalloc) memory models.
- **[`goose.md`](file:///home/xagi/Desktop/zig_com/zython-/architectures/goose.md)** — **Goose**: Zero-heap systems language using compiler-assigned $N$ virtual-memory data stacks, static root/provenance lifetime inference, inline packed arrays/ADTs, self-relative persistent offsets, copy-free in-place construction, difference-constraint BCE, single-file C99 codegen + TinyCC JIT, and shared-nothing message-passing worker threads.
- **[`zython.md`](file:///home/xagi/Desktop/zig_com/zython-/architectures/zython.md)** — **Zython (Rust `2024` rewrite + legacy Zig `0.17.1`)**: 8-byte NaN-boxed `Value`, dual single/multi-threaded atomic elision (`MULTI_THREADED`), thread-local slab + RC, `ShapeRegistry` + 6-slot inline instances, quickenable bytecode VM, and lock-free x86_64 Tier-A native JIT.

---

## Side-by-Side Architecture Comparison

| Dimension | Codon (`0.20.8`) | CPython (`3.16.0a2+dev`) | Goose | Zython (Rust `src_rs/`) |
| :--- | :--- | :--- | :--- | :--- |
| **Repo Role** | Static native Python compiler | Official dynamic Python reference runtime | Zero-heap memory-safe systems language | High-speed dynamic Python runtime (Rust rewrite of Zig Zython) |
| **Implementation Language** | C++20 + LLVM + Python stdlib | C11/C99 + Python code generators (`Tools/`) | C++ + C99 runtime + bundled `libtcc` | Pure Rust `2024` (0 external crates) |
| **Frontend / Parser** | PEG grammar (`grammar.peg`, `peglib`) | Token-stream PEG (`python.gram`, `PyArena`) | Hand-written lexer + recursive descent + `format` roles | Indentation-aware lexer + Pratt parser |
| **Type System** | Iterative Hindley-Milner (`LTS-DI`) + monomorphization | 100% dynamic runtime types + PEP 659 feedback | Strict static structural types + static root provenance | 100% dynamic runtime types + quickening + Tier-A abstract interp |
| **IR Layers** | AST -> Typed AST -> **CIR** -> **LLVM IR** | ASDL AST -> Instruction Seq -> CFG -> Bytecode -> **UOp Superblocks** | AST -> Specialized AST (`FnSpec`) -> **Single-file C99** | AST -> **Quickened Bytecode (`Chunk`)** + Tier-A Reg IR |
| **Execution Engine** | LLVM `CodeGenOptLevel::Aggressive` AOT + LLVM ORC `LLJIT` | Tier-1 Adaptive VM + Tier-2 Trace Optimizer + Copy-and-Patch Stencil JIT | External C (`-O2` GCC/Clang/MSVC) or in-process `libtcc` JIT | Stack Register-Window VM (`vm.rs`) + Direct x86_64 Tier-A JIT (`jit.rs`) |
| **Value Representation** | Unboxed LLVM scalars (`i64`/`double`/`i8`), value tuples, heap class ptrs | `PyObject *` + tagged `_PyStackRef` (borrowed & inline `Py_INT_TAG` small ints) | Packed `#pragma pack(1)` structs, unboxed inline arrays/bytes, no boxes | 8-byte NaN-boxed `Value` (`i48`, `f64`, `TAG_SPEC`, `TAG_IMM`, `TAG_PTR`) |
| **Memory Management** | Boehm-Demers-Weiser Conservative GC (`libgc`) + LLVM escape elision | Refcounting + Cyclic GC (or Free-Threaded `ob_ref_local`/`ob_ref_shared` + `brc` + Mimalloc + QSBR) | **Zero heap allocator / Zero GC**: $N$ compiler-assigned virtual data stacks + scope-exit bump restore | Thread-local slab allocator (`SLAB_CACHE`) + single/multi-thread RC; zero-cost fast-paths when single-threaded |
| **Dynamic OOP / Shapes** | Static class field offsets (`@__type_id__` / `FieldOffsetResolver` in subclasses) | Object dicts / inline attribute caches (`LOAD_ATTR_SLOT`, etc.) | No classes/vtables; fixed & variable ADTs + overloaded case functions | `ShapeRegistry` hidden classes + `shape_id` + 6 inline `Value` slots on `PyInstanceObj` |
| **Parallelism & Concurrency** | No GIL; GC-patched OpenMP (`@par`) + NVPTX CUDA GPU extraction | Default GIL build **or** Free-Threaded build (`Py_GIL_DISABLED`, `PyMutex`, QSBR) | Thread programs as isolated instances with private globals + typed queue `memcpy` (0 shared memory) | True OS threads (`std::thread`), `MULTI_THREADED` lock switching, GIL-free `PyMutex`/spinlocks |
| **Python Compatibility** | High syntax/stdlib parity, static subset (`from python import` bridge for CPython) | 100% reference semantics (`eval`, `BigInt`, dynamic class patching, C-API) | Distinct systems language (Go/Rust/C family syntax) | Full dynamic Python targeting 100% parity (`223/223` diff tests) + `capi.rs` / `ctypes` |

---

## Key Architectural Takeaways for Zython's Future Performance

1. **From CPython (`3.16`)**: Trace-recording hot loops (`JUMP_BACKWARD`) into **micro-op superblocks** with side-exit guards avoids full-function bailouts when a single rarely taken branch handles dynamic objects. `_PyStackRef` borrowed tags also mirror how Zython can eliminate temporary RC bumps on stack operations.
2. **From Codon**: Keeping a compact **high-level IR (like CIR)** before machine codegen allows domain-specific passes — such as collapsing `d[k] = d.get(k, 0) + 1`, eliminating array bounds checks (`NumPyBoundsCheckElisionPass`), and lowering homogeneous buffers directly to contiguous `i64`/`f64` loops with SIMD and escape-based stack promotion.
3. **From Goose**: **Data layout dominates throughput and cache bandwidth.** Storing arrays/elements inline (`[len][elements...]`), keeping metadata tiny (`1`/`2`/`4`-byte offsets or unboxed storage strategies), passing fat descriptors by decomposed scalar fields instead of stack copies, and running difference-constraint **Bounds-Check Elimination (BCE)** dramatically cut allocations and indirections.

See each individual document in [`architectures/`](file:///home/xagi/Desktop/zig_com/zython-/architectures/README.md) for verified file paths, struct layouts, pass pipelines, and architectural diagrams.
