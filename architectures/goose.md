# Goose Language Architecture

Source inspected: [`/home/xagi/Desktop/zig_com/goose`](file:///home/xagi/Desktop/zig_com/goose/README.md) ([`docs/implementation.md`](file:///home/xagi/Desktop/zig_com/goose/docs/implementation.md), [`src/`](file:///home/xagi/Desktop/zig_com/goose/src/jit.h)).

Goose (by Wouter van Oortmerssen) is a **statically typed, memory-safe systems language with NO heap allocator, NO garbage collector, NO reference counting, NO destructors, and NO lifetime annotations**. It achieves speed often exceeding idiomatic C++ and safe Rust (`README.md`) primarily through **contiguous inline data layouts** and a **compiler-assigned multi-data-stack memory model** where growing arrays never relocate existing elements.

---

## 1. Compiler Pipeline & Dual Backends (`C99` + `libtcc` JIT)

As implemented in `src/main.cpp` and documented in [`docs/implementation.md` §1](file:///home/xagi/Desktop/zig_com/goose/docs/implementation.md#L64-L230):

```mermaid
flowchart LR
    Src[".goose Source + Imports"] --> Lex["Lexer & Parser (lexer.h, parser.h)"]
    Lex --> Res["Name Resolution (resolve.h)"]
    Res --> TC["Whole-Program Typechecker & Root Provenance Checker (typecheck*.h)"]
    TC --> Spec["Per-Call Specialization (FnSpec clones)"]
    Spec --> Opt["In-Place AST Optimizer (optimize*.h: inline, TRE, fold, loops)"]
    Opt --> BCE["Difference-Constraint BCE (bce.h)"]
    BCE --> CG["Single-File C99 Emitter (codegen*.h + runtime_inline.h)"]
    CG -->|"goose run (no -o)"| TCC["In-Process TinyCC JIT (libtcc -> RunJit)"]
    CG -->|"goose build / -o"| CC["External C Compiler (-O2 Clang/GCC/MSVC) + Shared Runtime Object"]
```

- **AST Arena Ownership**: Every AST node, type, `VarDef`, and specialization lives in append-only tables (`Ast` owns everything; nothing has destructors). Functions are cloned per call-site specialization (`FnSpec`). Compilation runs on a dedicated **64 MB compiler stack thread** (`COMPILERSTACK`) because the typechecker and TinyCC recurse deeply.
- **Bundled Native JIT ([`src/jit.h`](file:///home/xagi/Desktop/zig_com/goose/src/jit.h))**: `goose run` compiles the generated C string completely in-memory via vendored **TinyCC (`libtcc`)**, registering built-in and package C symbols (`tcc_add_symbol`), relocating into memory, invoking `main`, and tearing down cleanly (`gs_jit_cleanup`).
- **AOT & Language Server**: `goose build` compiles via system `-O2` GCC/Clang/MSVC (linking a prebuilt `GS_RUNTIME_OBJECT` matched by `GS_RUNTIME_VERSION` source hash); `goose format` checks token/AST roundtrip equivalence (`CheckSame`); `goose lsp` serves editor diagnostics (`lsp*.h`).

---

## 2. Zero-Heap Data Stack Memory Model

Documented in [`docs/implementation.md` §6.2 & §7](file:///home/xagi/Desktop/zig_com/goose/docs/implementation.md#L5206-L5245) (`codegen_stacks.h`, `src/runtime/`):

- **Compile-Time Stack Assignment**: Instead of a global `malloc`/`free` heap, a program has only the native CPU call stack, static data, and **$N$ virtual-memory data stacks** (`gs_stks` accessed via hidden index `int64_t gs_sp`). Every function with resizable locals declares `k` stack slots (`GS(gs_sp + k)`) and calls callees with `gs_sp + <live_slots>`, making maximum concurrent stack count (`BoundStacks`, default cap `GS_MAX_STACKS = 1024`) a static compile-time constant!
- **2 GB Reserved Regions + Guard Gaps**: Each data stack reserves `GS_STACK_RESERVE` (default `2 GB`) of virtual address space with an unmapped guard tail (`GS_STACK_GAP`). Linux/macOS demand-page physical RAM on touch; Windows commits pages on fault via a vectored exception handler (`os.trim_memory` / `gs_trim_memory` reclaims unused pages via `MADV_DONTNEED` / decommit).
- **O(1) Allocation & Free**: Because at most one dynamically growing value sits at the top of a given stack at its point of growth, `push` is a **single pointer bump** (no capacity check, no reallocation copy!). Freeing an entire arbitrarily nested tree at scope exit (`CScope`, statement scope `SC_STMT`) is a **single store restoring the stack watermark**.
- **References Survive Growth**: Because a stack reservation never moves (`base` never reallocates), a `T&` reference into element `0` remains valid after pushing 1,000,000 elements — eliminating `reserve()` heuristics and index-indirection boilerplate required in C++ `std::vector` and Rust `Vec`.

---

## 3. Memory Safety Without Lifetime Annotations: Roots & Provenance

Documented in [`docs/implementation.md` §3.4](file:///home/xagi/Desktop/zig_com/goose/docs/implementation.md#L1171-L1280):

- Rather than Rust-style explicit lifetime parameters (`'a`) and exclusive `&mut` aliasing rules, Goose's whole-program typechecker tracks a `Prov` record on every reference/slice containing `Roots { vector<RootAlt> alts }`, `writable`, `reusable`, and `byteview`:
  - Each `RootAlt` tracks the owning `VarDef *root`, whether storage is `exact`, and source container (`from` / `slotread` / `classread`).
  - **Lexical Depth Comparison**: Along each compile-time call specialization path, every `VarDef` receives a nesting depth `depth`. Outliving simplifies to `Depth(A) <= Depth(B)` — rejecting any assignment storing a deeper-rooted reference into a shallower variable or container (`FitsAt`).
  - Function polymorphism works seamlessly because specializations are re-checked per concrete call-site root provenance (`typecheck_calls.h`), inferring everything with zero user annotations.

---

## 4. Representation, Inline Data Layouts & Self-Relative Links

Documented in [`docs/implementation.md` §6.1, §6.4–6.5, §6.9](file:///home/xagi/Desktop/zig_com/goose/docs/implementation.md#L5084-L5820):

| Feature | Representation | Architectural Benefit |
| :--- | :--- | :--- |
| **Packed Byte-Exact Layouts** | `#pragma pack(1)` structs, unaligned 1-byte scalar typedefs, explicit `pad`/`pad n` | Predictable wire/memory sizes, zero hidden tail padding |
| **Family of Array Types** | `T[k]` fixed; `T[]`/`T[varint]` frozen inline length; `T[..k]`/`T[..]` capped; `T[>..]` grow-only on stack (`gs_rhdr { base, len }`); `T[>..<]` grow-shrink | Variable-size structs & nested `u8[varint]` strings store **100% inline** (`[metadata][elements]`) with **0 heap allocations & 0 pointer chasing** |
| **Dual-Mode ADTs (No Classes)** | **Fixed mode (`Shape`)**: tag (`u8`/`u16`) + max-variant union. **Variable mode (`Shape..`)**: exact bytes of active variant only + in-place payload refs | Zero vtables; case functions dispatch via dense tag jump tables; variable ADTs shrink array footprint dramatically |
| **Self-Relative References** | `T&<u32>?` (offset from field to target in same array) / `T&<u32 in pool>` | 4-byte links; **zero-copy position-independent serialization** (`to_bytes` -> `from_bytes<T>` verified in linear framing+link pass) |
| **Slot & Slice Pools** | Stdlib `slot_pool<T>` (grow-only array + freelist) & `slice_pool<T>` (`gs_slice_pool_*` 512B B+ tree over spans) | Safe non-nested / graph-like lifetimes without heap allocation or dangling pointers |
| **In-Place Construction (`Dst`)** | Hidden destination channels (`gs_stack *`, out pointers) flow top-down through calls (`EnsureEr` `_er` twins for `append(f())`) | **Copy-free construction**: `xs.filter() { ... }` and `v.push(parse())` write straight into final storage |
| **Field-Split C ABI** | Slices (`data`, `len`), fat refs (`hdr`, `stk`), and pools pass as separate C args (`ParamFields`), **not** structs | Prevents C compiler aliasing reloads after byte writes on Windows x64 / AArch64 |

---

## 5. Optimizer, Difference-Constraint BCE & Runtime Optimizations

- **Optimizer ([`docs/implementation.md` §4](file:///home/xagi/Desktop/zig_com/goose/docs/implementation.md#L4144-L4490))**: Runs in call-graph postorder (`ReachRoots`, `OptBlock`, `TryInline`, base-case specialization `SetupBaseCase`, tail-recursion elimination `TailRecurse` with associative regrouping, loop shaping for strip-mining/countdowns/sum-reductions).
- **Difference-Constraint BCE ([`docs/implementation.md` §5](file:///home/xagi/Desktop/zig_com/goose/docs/implementation.md#L4492-L5070))**: Models integer & length inequalities (`l <= r + c` up to 200 facts per state) solved via shortest-path Bellman-Ford (`Dist`) with **versioned base generations (`(v, g)`)** bridging monotonic grows (`old <= new`) vs kills (`pop`). Eliminates bounds checks (`Index::nobc`), enables **loop-invariant stack-top caching** (`hoistrefs`, `hoistfields`, caching stack `top` into C locals), and emits SIMD-friendly elementwise float & restated loops.
- **Fast Byte & Copy Primitives**: Custom inline `gs_memeq` / `gs_memcpy` up to `256B` avoids `memcmp`/`memcpy` PLT dispatch on short keys/strings; `find_any` / `find_pair` dispatch to SSE2/SSSE3 `pshufb` or AArch64 NEON `TBL`/`shrn` 16-byte SIMD loops (with tail masking so reads never cross into stack guard gaps).
- **Multi-Frame `return from` & Shared-Nothing Concurrency ([`§6.8`](file:///home/xagi/Desktop/zig_com/goose/docs/implementation.md#L5721-L5749))**:
  - Statically verified `return err from fn` propagates via discriminants without stack unwinding.
  - Worker threads compile as **isolated program instances** (`gs_gl` thread-local `gs_globals_t`, own stack block, shared read-only `gshared` statics) communicating strictly via typed `memcpy` queues (`gs_queue`), making data races, atomics, and locks impossible in user code. Workers can also run `contained`, catching `abort`/`gs_fail` via `setjmp`/`longjmp` without taking down the process.
