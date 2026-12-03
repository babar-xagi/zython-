const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const PyList = value_mod.PyList;
const PyTuple = value_mod.PyTuple;
const PyDict = value_mod.PyDict;
const PyFunction = value_mod.PyFunction;
const PyIterator = value_mod.PyIterator;
const PyInstance = value_mod.PyInstance;
const DictEntry = value_mod.DictEntry;
const bytecode_mod = @import("bytecode.zig");
const Chunk = bytecode_mod.Chunk;
const Opcode = bytecode_mod.Opcode;
const Instruction = bytecode_mod.Instruction;
const ast_mod = @import("ast.zig");

/// Raw unboxed internal entrypoint ABI (used for fast self-recursion & JIT-to-JIT calls).
/// Return codes: 0 = ok, 1 = deopt fallback, 2 = RecursionError, 3 = runtime error
pub const JitRawFnPtr = *const fn (
    vm_ptr: *anyopaque,
    raw_args: [*]const u64,
    arg_tys: [*]const ValType,
    argc: usize,
    out_bits: *u64,
    out_ty: *ValType,
    depth: u32,
) callconv(.c) c_int;

/// Universal native JIT entrypoint ABI.
pub const JitFnPtr = *const fn (
    vm_ptr: *anyopaque,
    args: [*]const Value,
    argc: usize,
    ret_out: *Value,
    depth: u32,
) callconv(.c) c_int;

pub const ValType = enum(u8) {
    unknown = 0,
    i64 = 1,
    f64 = 2,
    bool = 3,
    list = 4,
    instance = 5,
    func = 6,
    module = 7,
    range_iter = 8,
    list_iter = 9,
    none = 10,
    any_boxed = 11, // pointer to 16-byte Value in runtime/stack slot
    builtin = 12,
    string = 13,
};

pub const SlotInfo = struct {
    ty: ValType,
    is_local: bool,
    idx: usize,
};

pub const DeoptDesc = struct {
    chunk: *Chunk,
    ip: usize,
    num_locals: usize,
    local_types: []ValType,
    stack_len: usize,
    stack_types: []ValType,
};

/// External VM callbacks wired once by VM to decouple `jit.zig` from circular imports.
pub const RuntimeBridge = struct {
    call_fn: *const fn (
        vm_ptr: *anyopaque,
        callee_bits: u64,
        callee_ty: ValType,
        raw_args: [*]const u64,
        arg_tys: [*]const ValType,
        argc: usize,
        out_bits: *u64,
        out_ty: *ValType,
        depth: u32,
    ) callconv(.c) c_int,
    call_method_fn: *const fn (
        vm_ptr: *anyopaque,
        recv_bits: u64,
        recv_ty: ValType,
        name_ptr: [*]const u8,
        name_len: usize,
        raw_args: [*]const u64,
        arg_tys: [*]const ValType,
        argc: usize,
        out_bits: *u64,
        out_ty: *ValType,
        depth: u32,
    ) callconv(.c) c_int,
    load_global_fn: *const fn (
        vm_ptr: *anyopaque,
        chunk_ptr: *Chunk,
        name_idx: usize,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int,
    store_global_fn: *const fn (
        vm_ptr: *anyopaque,
        chunk_ptr: *Chunk,
        name_idx: usize,
        val_bits: u64,
        val_ty: ValType,
    ) callconv(.c) c_int,
    build_list_fn: *const fn (
        vm_ptr: *anyopaque,
        raw_args: [*]const u64,
        arg_tys: [*]const ValType,
        count: usize,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int,
    build_tuple_fn: *const fn (
        vm_ptr: *anyopaque,
        raw_args: [*]const u64,
        arg_tys: [*]const ValType,
        count: usize,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int,
    list_repeat_fn: *const fn (
        vm_ptr: *anyopaque,
        elem_bits: u64,
        elem_ty: ValType,
        count: i64,
        out_bits: *u64,
    ) callconv(.c) c_int,
    list_append_fn: *const fn (
        vm_ptr: *anyopaque,
        list_ptr: *PyList,
        val_bits: u64,
        val_ty: ValType,
    ) callconv(.c) c_int,
    list_pop_fn: *const fn (
        vm_ptr: *anyopaque,
        list_ptr: *PyList,
        argc: usize,
        idx_i64: i64,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int,
    get_subscr_fn: *const fn (
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        key_bits: u64,
        key_ty: ValType,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int,
    set_subscr_fn: *const fn (
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        key_bits: u64,
        key_ty: ValType,
        val_bits: u64,
        val_ty: ValType,
    ) callconv(.c) c_int,
    get_slice_fn: *const fn (
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        lo_bits: u64,
        lo_ty: ValType,
        hi_bits: u64,
        hi_ty: ValType,
        st_bits: u64,
        st_ty: ValType,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int,
    get_attr_fn: *const fn (
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        name_ptr: [*]const u8,
        name_len: usize,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int,
    set_attr_fn: *const fn (
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        name_ptr: [*]const u8,
        name_len: usize,
        val_bits: u64,
        val_ty: ValType,
    ) callconv(.c) c_int,
    deopt_resume_fn: *const fn (
        vm_ptr: *anyopaque,
        desc: *const DeoptDesc,
        locals_raw: [*]const u64,
        locals_ty: [*]const ValType,
        stack_raw: [*]const u64,
        stack_ty: [*]const ValType,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int,
};

pub const JitMemory = struct {
    pages: std.ArrayList([]align(4096) u8),
    current_page: ?[]align(4096) u8 = null,
    offset: usize = 0,
    allocator: Allocator,

    pub fn init(allocator: Allocator) JitMemory {
        return .{
            .pages = .empty,
            .current_page = null,
            .offset = 0,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *JitMemory) void {
        for (self.pages.items) |page| {
            if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
                std.posix.munmap(page);
            }
        }
        self.pages.deinit(self.allocator);
    }

    pub fn allocateExecutable(self: *JitMemory, size: usize) ![]u8 {
        const aligned_size = (size + 63) & ~@as(usize, 63);
        if (self.current_page == null or self.offset + aligned_size > self.current_page.?.len) {
            if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
                const alloc_bytes = @max(@as(usize, 65536), (aligned_size + 4095) & ~@as(usize, 4095));
                const page = try std.posix.mmap(
                    null,
                    alloc_bytes,
                    .{ .READ = true, .WRITE = true, .EXEC = true },
                    .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                    -1,
                    0,
                );
                try self.pages.append(self.allocator, page);
                self.current_page = page;
                self.offset = 0;
            } else {
                return error.UnsupportedPlatform;
            }
        }
        const start = self.offset;
        self.offset += aligned_size;
        return self.current_page.?[start .. start + size];
    }
};

// =========================================================================
// Clean x86_64 Machine Code Assembler
// =========================================================================

const Reg = enum(u8) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15 = 15,

    inline fn low3(self: Reg) u8 {
        return @intFromEnum(self) & 7;
    }

    inline fn ext(self: Reg) u8 {
        return (@intFromEnum(self) >> 3) & 1;
    }
};

const Xmm = enum(u8) {
    xmm0 = 0,
    xmm1 = 1,
    xmm2 = 2,
    xmm3 = 3,
};

const Cc = enum(u8) {
    o = 0x0, // overflow
    z = 0x4, // zero / equal
    nz = 0x5, // non-zero / not-equal
    ae = 0x3, // unsigned >=
    b = 0x2, // unsigned <
    a = 0x7, // unsigned >
    l = 0xC, // signed <
    ge = 0xD, // signed >=
    le = 0xE, // signed <=
    g = 0xF, // signed >
    p = 0xA, // parity (NaN check for ucomisd)
};

const Asm = struct {
    buf: std.ArrayList(u8),
    alloc: Allocator,

    fn init(alloc: Allocator) Asm {
        return .{ .buf = .empty, .alloc = alloc };
    }

    fn deinit(self: *Asm) void {
        self.buf.deinit(self.alloc);
    }

    inline fn b1(self: *Asm, v: u8) !void {
        try self.buf.append(self.alloc, v);
    }

    inline fn i32le(self: *Asm, v: i32) !void {
        const u: u32 = @bitCast(v);
        try self.buf.appendSlice(self.alloc, &.{
            @truncate(u),
            @truncate(u >> 8),
            @truncate(u >> 16),
            @truncate(u >> 24),
        });
    }

    inline fn u64le(self: *Asm, v: u64) !void {
        try self.buf.appendSlice(self.alloc, &.{
            @truncate(v),
            @truncate(v >> 8),
            @truncate(v >> 16),
            @truncate(v >> 24),
            @truncate(v >> 32),
            @truncate(v >> 40),
            @truncate(v >> 48),
            @truncate(v >> 56),
        });
    }

    inline fn rex(self: *Asm, w: bool, r: Reg, x: Reg, b: Reg) !void {
        const byte: u8 = 0x40 |
            (if (w) @as(u8, 8) else 0) |
            (r.ext() << 2) |
            (x.ext() << 1) |
            b.ext();
        if (w or byte != 0x40) try self.b1(byte);
    }

    fn pushR(self: *Asm, r: Reg) !void {
        if (r.ext() != 0) try self.b1(0x41);
        try self.b1(0x50 + r.low3());
    }

    fn popR(self: *Asm, r: Reg) !void {
        if (r.ext() != 0) try self.b1(0x41);
        try self.b1(0x58 + r.low3());
    }

    fn ret(self: *Asm) !void {
        try self.b1(0xC3);
    }

    fn movRR(self: *Asm, dst: Reg, src: Reg) !void {
        try self.rex(true, src, .rax, dst);
        try self.b1(0x89);
        try self.b1(0xC0 | (src.low3() << 3) | dst.low3());
    }

    fn movImm64(self: *Asm, dst: Reg, val: i64) !void {
        const u: u64 = @bitCast(val);
        if (val >= 0 and val <= std.math.maxInt(i32)) {
            if (dst.ext() != 0) try self.b1(0x41);
            try self.b1(0xB8 + dst.low3());
            try self.i32le(@intCast(val));
            return;
        }
        try self.rex(true, .rax, .rax, dst);
        try self.b1(0xB8 + dst.low3());
        try self.u64le(u);
    }

    fn movImmU64(self: *Asm, dst: Reg, val: u64) !void {
        try self.rex(true, .rax, .rax, dst);
        try self.b1(0xB8 + dst.low3());
        try self.u64le(val);
    }

    fn leaRbpDisp(self: *Asm, dst: Reg, disp: i32) !void {
        try self.rex(true, dst, .rax, .rbp);
        try self.b1(0x8D);
        try self.b1(0x80 | (dst.low3() << 3) | 5);
        try self.i32le(disp);
    }

    fn loadMem64(self: *Asm, dst: Reg, base: Reg, disp: i32) !void {
        try self.rex(true, dst, .rax, base);
        try self.b1(0x8B);
        if (base.low3() == 4) {
            try self.b1(0x84 | (dst.low3() << 3));
            try self.b1(0x24);
        } else {
            try self.b1(0x80 | (dst.low3() << 3) | base.low3());
        }
        try self.i32le(disp);
    }

    fn storeMem64(self: *Asm, base: Reg, disp: i32, src: Reg) !void {
        try self.rex(true, src, .rax, base);
        try self.b1(0x89);
        if (base.low3() == 4) {
            try self.b1(0x84 | (src.low3() << 3));
            try self.b1(0x24);
        } else {
            try self.b1(0x80 | (src.low3() << 3) | base.low3());
        }
        try self.i32le(disp);
    }

    fn loadMem8Z(self: *Asm, dst: Reg, base: Reg, disp: i32) !void {
        try self.rex(false, dst, .rax, base);
        try self.b1(0x0F);
        try self.b1(0xB6);
        if (base.low3() == 4) {
            try self.b1(0x84 | (dst.low3() << 3));
            try self.b1(0x24);
        } else {
            try self.b1(0x80 | (dst.low3() << 3) | base.low3());
        }
        try self.i32le(disp);
    }

    fn storeMem8(self: *Asm, base: Reg, disp: i32, src: Reg) !void {
        try self.b1(0x40 | (src.ext() << 2) | base.ext());
        try self.b1(0x88);
        if (base.low3() == 4) {
            try self.b1(0x84 | (src.low3() << 3));
            try self.b1(0x24);
        } else {
            try self.b1(0x80 | (src.low3() << 3) | base.low3());
        }
        try self.i32le(disp);
    }

    fn loadMemIdx64(self: *Asm, dst: Reg, base: Reg, idx: Reg) !void {
        try self.rex(true, dst, idx, base);
        try self.b1(0x8B);
        if (base == .rbp or base == .r13) {
            try self.b1(0x44 | (dst.low3() << 3));
            try self.b1(0xC0 | (idx.low3() << 3) | base.low3());
            try self.b1(0x00);
        } else {
            try self.b1(0x04 | (dst.low3() << 3));
            try self.b1(0xC0 | (idx.low3() << 3) | base.low3());
        }
    }

    fn storeMemIdx64(self: *Asm, base: Reg, idx: Reg, src: Reg) !void {
        try self.rex(true, src, idx, base);
        try self.b1(0x89);
        if (base == .rbp or base == .r13) {
            try self.b1(0x44 | (src.low3() << 3));
            try self.b1(0xC0 | (idx.low3() << 3) | base.low3());
            try self.b1(0x00);
        } else {
            try self.b1(0x04 | (src.low3() << 3));
            try self.b1(0xC0 | (idx.low3() << 3) | base.low3());
        }
    }

    fn addRR(self: *Asm, dst: Reg, src: Reg) !void {
        try self.rex(true, src, .rax, dst);
        try self.b1(0x01);
        try self.b1(0xC0 | (src.low3() << 3) | dst.low3());
    }

    fn addRImm32(self: *Asm, dst: Reg, imm: i32) !void {
        try self.rex(true, .rax, .rax, dst);
        try self.b1(0x81);
        try self.b1(0xC0 | dst.low3());
        try self.i32le(imm);
    }

    fn subRR(self: *Asm, dst: Reg, src: Reg) !void {
        try self.rex(true, src, .rax, dst);
        try self.b1(0x29);
        try self.b1(0xC0 | (src.low3() << 3) | dst.low3());
    }

    fn subRImm32(self: *Asm, dst: Reg, imm: i32) !void {
        try self.rex(true, .rax, .rax, dst);
        try self.b1(0x81);
        try self.b1(0xE8 | dst.low3());
        try self.i32le(imm);
    }

    fn imulRR(self: *Asm, dst: Reg, src: Reg) !void {
        try self.rex(true, dst, .rax, src);
        try self.b1(0x0F);
        try self.b1(0xAF);
        try self.b1(0xC0 | (dst.low3() << 3) | src.low3());
    }

    fn negR(self: *Asm, r: Reg) !void {
        try self.rex(true, .rax, .rax, r);
        try self.b1(0xF7);
        try self.b1(0xD8 | r.low3());
    }

    fn notR(self: *Asm, r: Reg) !void {
        try self.rex(true, .rax, .rax, r);
        try self.b1(0xF7);
        try self.b1(0xD0 | r.low3());
    }

    fn andRR(self: *Asm, dst: Reg, src: Reg) !void {
        try self.rex(true, src, .rax, dst);
        try self.b1(0x21);
        try self.b1(0xC0 | (src.low3() << 3) | dst.low3());
    }

    fn orRR(self: *Asm, dst: Reg, src: Reg) !void {
        try self.rex(true, src, .rax, dst);
        try self.b1(0x09);
        try self.b1(0xC0 | (src.low3() << 3) | dst.low3());
    }

    fn xorRR(self: *Asm, dst: Reg, src: Reg) !void {
        try self.rex(true, src, .rax, dst);
        try self.b1(0x31);
        try self.b1(0xC0 | (src.low3() << 3) | dst.low3());
    }

    fn andRImm32(self: *Asm, dst: Reg, imm: i32) !void {
        try self.rex(true, .rax, .rax, dst);
        try self.b1(0x81);
        try self.b1(0xE0 | dst.low3());
        try self.i32le(imm);
    }

    fn shlRCl(self: *Asm, r: Reg) !void {
        try self.rex(true, .rax, .rax, r);
        try self.b1(0xD3);
        try self.b1(0xE0 | r.low3());
    }

    fn sarRCl(self: *Asm, r: Reg) !void {
        try self.rex(true, .rax, .rax, r);
        try self.b1(0xD3);
        try self.b1(0xF8 | r.low3());
    }

    fn sarRImm(self: *Asm, r: Reg, imm: u6) !void {
        try self.rex(true, .rax, .rax, r);
        try self.b1(0xC1);
        try self.b1(0xF8 | r.low3());
        try self.b1(imm);
    }

    fn cqo(self: *Asm) !void {
        try self.b1(0x48);
        try self.b1(0x99);
    }

    fn idivR(self: *Asm, r: Reg) !void {
        try self.rex(true, .rax, .rax, r);
        try self.b1(0xF7);
        try self.b1(0xF8 | r.low3());
    }

    fn cmpRR(self: *Asm, a: Reg, b: Reg) !void {
        try self.rex(true, b, .rax, a);
        try self.b1(0x39);
        try self.b1(0xC0 | (b.low3() << 3) | a.low3());
    }

    fn cmpRImm32(self: *Asm, a: Reg, imm: i32) !void {
        try self.rex(true, .rax, .rax, a);
        try self.b1(0x81);
        try self.b1(0xF8 | a.low3());
        try self.i32le(imm);
    }

    fn testRR(self: *Asm, a: Reg, b: Reg) !void {
        try self.rex(true, b, .rax, a);
        try self.b1(0x85);
        try self.b1(0xC0 | (b.low3() << 3) | a.low3());
    }

    fn setcc(self: *Asm, cc: Cc, dst: Reg) !void {
        if (dst.ext() != 0 or @intFromEnum(dst) >= 4) try self.rex(false, .rax, .rax, dst);
        try self.b1(0x0F);
        try self.b1(0x90 + @intFromEnum(cc));
        try self.b1(0xC0 | dst.low3());
        // movzx rax, al / zero-extend 64-bit:
        try self.rex(true, dst, .rax, dst);
        try self.b1(0x0F);
        try self.b1(0xB6);
        try self.b1(0xC0 | (dst.low3() << 3) | dst.low3());
    }

    fn jmpRel32Placeholder(self: *Asm) !usize {
        try self.b1(0xE9);
        const pos = self.buf.items.len;
        try self.i32le(0);
        return pos;
    }

    fn jccRel32Placeholder(self: *Asm, cc: Cc) !usize {
        try self.b1(0x0F);
        try self.b1(0x80 + @intFromEnum(cc));
        const pos = self.buf.items.len;
        try self.i32le(0);
        return pos;
    }

    fn patchRel32(self: *Asm, patch_pos: usize, target_offset: usize) void {
        const rel: i64 = @as(i64, @intCast(target_offset)) - @as(i64, @intCast(patch_pos + 4));
        const r32: i32 = @intCast(rel);
        const u: u32 = @bitCast(r32);
        self.buf.items[patch_pos] = @truncate(u);
        self.buf.items[patch_pos + 1] = @truncate(u >> 8);
        self.buf.items[patch_pos + 2] = @truncate(u >> 16);
        self.buf.items[patch_pos + 3] = @truncate(u >> 24);
    }

    fn callRel32(self: *Asm, target_offset: usize) !void {
        try self.b1(0xE8);
        const next_ip: i64 = @intCast(self.buf.items.len + 4);
        const rel: i32 = @intCast(@as(i64, @intCast(target_offset)) - next_ip);
        try self.i32le(rel);
    }

    fn callReg(self: *Asm, r: Reg) !void {
        if (r.ext() != 0) try self.b1(0x41);
        try self.b1(0xFF);
        try self.b1(0xD0 | r.low3());
    }

    fn callAbs(self: *Asm, fn_addr: usize) !void {
        try self.movImmU64(.rax, @intCast(fn_addr));
        try self.callReg(.rax);
    }

    // SSE2 Double scalar encodings:
    fn movqXmmReg(self: *Asm, dst: Xmm, src: Reg) !void {
        try self.b1(0x66);
        try self.rex(true, @enumFromInt(@intFromEnum(dst)), .rax, src);
        try self.b1(0x0F);
        try self.b1(0x6E);
        try self.b1(0xC0 | (@intFromEnum(dst) << 3) | src.low3());
    }

    fn movqRegXmm(self: *Asm, dst: Reg, src: Xmm) !void {
        try self.b1(0x66);
        try self.rex(true, @enumFromInt(@intFromEnum(src)), .rax, dst);
        try self.b1(0x0F);
        try self.b1(0x7E);
        try self.b1(0xC0 | (@intFromEnum(src) << 3) | dst.low3());
    }

    fn cvtsi2sd(self: *Asm, dst: Xmm, src: Reg) !void {
        try self.b1(0xF2);
        try self.rex(true, @enumFromInt(@intFromEnum(dst)), .rax, src);
        try self.b1(0x0F);
        try self.b1(0x2A);
        try self.b1(0xC0 | (@intFromEnum(dst) << 3) | src.low3());
    }

    fn sseSdOp(self: *Asm, op: u8, dst: Xmm, src: Xmm) !void {
        try self.b1(0xF2);
        try self.b1(0x0F);
        try self.b1(op);
        try self.b1(0xC0 | (@intFromEnum(dst) << 3) | @intFromEnum(src));
    }

    fn ucomisd(self: *Asm, a: Xmm, b: Xmm) !void {
        try self.b1(0x66);
        try self.b1(0x0F);
        try self.b1(0x2E);
        try self.b1(0xC0 | (@intFromEnum(a) << 3) | @intFromEnum(b));
    }
};

// =========================================================================
// Abstract Stack & Type Inference Over Bytecode Chunk
// =========================================================================

const StateSnapshot = struct {
    valid: bool = false,
    locals: []ValType = &.{},
    stack: []ValType = &.{},
    const_i64: []?i64 = &.{},
    globals: []?[]const u8 = &.{},
};

pub const JitEngine = struct {
    allocator: Allocator,
    memory: JitMemory,
    bridge: ?RuntimeBridge = null,
    descs: std.ArrayList(*DeoptDesc),

    pub fn init(allocator: Allocator) JitEngine {
        return .{
            .allocator = allocator,
            .memory = JitMemory.init(allocator),
            .bridge = null,
            .descs = .empty,
        };
    }

    pub fn deinit(self: *JitEngine) void {
        self.memory.deinit();
        for (self.descs.items) |d| {
            self.allocator.free(d.local_types);
            self.allocator.free(d.stack_types);
            self.allocator.destroy(d);
        }
        self.descs.deinit(self.allocator);
    }

    fn valToType(v: Value) ValType {
        return switch (v) {
            .int => .i64,
            .float => .f64,
            .bool => .bool,
            .list => .list,
            .string => .string,
            .instance => .instance,
            .function => .func,
            .builtin => .builtin,
            .module => .module,
            .none => .none,
            else => .any_boxed,
        };
    }

    /// Compiles ANY bytecode `Chunk` (either a named user `PyFunction` or an anonymous loop chunk)
    /// to native x86_64 machine code on Linux x86_64 with full overflow/deopt safety.
    pub fn tryCompileFunction(
        self: *JitEngine,
        func: ?*PyFunction,
        chunk: *Chunk,
        args: []const Value,
        resolve_global: *const fn (ctx: *anyopaque, name: []const u8) ?Value,
        ctx: *anyopaque,
    ) bool {
        if (builtin.cpu.arch != .x86_64 or (builtin.os.tag != .linux and builtin.os.tag != .macos)) return false;
        const br = self.bridge orelse return false;
        if (func) |f| {
            if (f.jit_entry != null or f.jit_failed) return f.jit_entry != null;
            if (!chunk.has_loop and f.call_count < 3) return false;
        }
        if (chunk.code.items.len == 0 or chunk.num_locals > 96) {
            if (func) |f| f.jit_failed = true;
            return false;
        }

        const compiled = self.compileChunkNative(func, chunk, args, resolve_global, ctx, br) catch {
            if (func) |f| f.jit_failed = true;
            return false;
        };
        if (compiled == null) {
            if (func) |f| f.jit_failed = true;
            return false;
        }
        if (func) |f| {
            f.jit_entry = compiled.?;
            f.jit_raw_entry = compiled.?;
            f.jit_kind = 10; // generic universal JitRawFnPtr ABI
        }
        return true;
    }

    pub fn compileLoopChunk(
        self: *JitEngine,
        chunk: *Chunk,
        resolve_global: *const fn (ctx: *anyopaque, name: []const u8) ?Value,
        ctx: *anyopaque,
    ) ?JitRawFnPtr {
        if (builtin.cpu.arch != .x86_64 or (builtin.os.tag != .linux and builtin.os.tag != .macos)) return null;
        const br = self.bridge orelse return null;
        if (chunk.code.items.len == 0 or chunk.num_locals > 96) return null;
        const res = self.compileChunkNative(null, chunk, &.{}, resolve_global, ctx, br) catch return null;
        return @ptrCast(@alignCast(res orelse return null));
    }

    fn joinType(a: ValType, b: ValType) ValType {
        if (a == .unknown) return b;
        if (b == .unknown) return a;
        if (a == b) return a;
        if (a == .any_boxed or b == .any_boxed) return .any_boxed;
        return .any_boxed;
    }

    fn analyzeTypes(
        self: *JitEngine,
        func: ?*PyFunction,
        chunk: *Chunk,
        args: []const Value,
        resolve_global: *const fn (ctx: *anyopaque, name: []const u8) ?Value,
        ctx: *anyopaque,
    ) !?[]StateSnapshot {
        const n_ins = chunk.code.items.len;
        const n_loc = chunk.num_locals;
        var states = try self.allocator.alloc(StateSnapshot, n_ins + 1);
        for (states) |*s| s.* = .{};

        // Initialize entry state at IP 0
        var init_locs = try self.allocator.alloc(ValType, n_loc);
        @memset(init_locs, .none);
        if (func) |f| {
            for (0..@min(args.len, n_loc)) |i| init_locs[i] = valToType(args[i]);
            var i = args.len;
            while (i < f.defaults.len and i < n_loc) : (i += 1) {
                init_locs[i] = valToType(f.defaults[i]);
            }
        }
        states[0] = .{
            .valid = true,
            .locals = init_locs,
            .stack = &.{},
            .const_i64 = try self.allocator.alloc(?i64, 0),
            .globals = try self.allocator.alloc(?[]const u8, 0),
        };

        var worklist: std.ArrayList(usize) = .empty;
        defer worklist.deinit(self.allocator);
        try worklist.append(self.allocator, 0);

        var max_steps: usize = 0;
        while (worklist.pop()) |ip| {
            max_steps += 1;
            if (max_steps > 20000 or ip >= n_ins) continue;
            const st = states[ip];
            if (!st.valid) continue;

            const locs = try self.allocator.dupe(ValType, st.locals);
            defer self.allocator.free(locs);
            var stk: std.ArrayList(ValType) = .empty;
            defer stk.deinit(self.allocator);
            try stk.appendSlice(self.allocator, st.stack);
            var ci64: std.ArrayList(?i64) = .empty;
            defer ci64.deinit(self.allocator);
            try ci64.appendSlice(self.allocator, st.const_i64);
            var cglo: std.ArrayList(?[]const u8) = .empty;
            defer cglo.deinit(self.allocator);
            try cglo.appendSlice(self.allocator, st.globals);

            const ins = chunk.code.items[ip];
            var next_ip: ?usize = ip + 1;
            var jump_ip: ?usize = null;
            var jump_pop_one = false;

            const popT = struct {
                fn go(s: *std.ArrayList(ValType), c: *std.ArrayList(?i64), g: *std.ArrayList(?[]const u8)) struct { ValType, ?i64 } {
                    const t = s.pop() orelse .unknown;
                    const kv = c.pop() orelse null;
                    _ = g.pop();
                    return .{ t, kv };
                }
            }.go;
            const pushT = struct {
                fn go(a: Allocator, s: *std.ArrayList(ValType), c: *std.ArrayList(?i64), g: *std.ArrayList(?[]const u8), t: ValType, kv: ?i64, gn: ?[]const u8) !void {
                    try s.append(a, t);
                    try c.append(a, kv);
                    try g.append(a, gn);
                }
            }.go;

            switch (ins.op) {
                .op_pop => _ = popT(&stk, &ci64, &cglo),
                .op_dup => {
                    const top_t = if (stk.items.len > 0) stk.items[stk.items.len - 1] else return null;
                    const top_c = if (ci64.items.len > 0) ci64.items[ci64.items.len - 1] else null;
                    const top_g = if (cglo.items.len > 0) cglo.items[cglo.items.len - 1] else null;
                    try pushT(self.allocator, &stk, &ci64, &cglo, top_t, top_c, top_g);
                },
                .op_dup2 => {
                    if (stk.items.len < 2) return null;
                    const t1 = stk.items[stk.items.len - 2];
                    const t2 = stk.items[stk.items.len - 1];
                    const c1 = ci64.items[ci64.items.len - 2];
                    const c2 = ci64.items[ci64.items.len - 1];
                    const g1 = cglo.items[cglo.items.len - 2];
                    const g2 = cglo.items[cglo.items.len - 1];
                    try pushT(self.allocator, &stk, &ci64, &cglo, t1, c1, g1);
                    try pushT(self.allocator, &stk, &ci64, &cglo, t2, c2, g2);
                },
                .op_swap => {
                    if (stk.items.len < 2) return null;
                    std.mem.swap(ValType, &stk.items[stk.items.len - 1], &stk.items[stk.items.len - 2]);
                    std.mem.swap(?i64, &ci64.items[ci64.items.len - 1], &ci64.items[ci64.items.len - 2]);
                    std.mem.swap(?[]const u8, &cglo.items[cglo.items.len - 1], &cglo.items[cglo.items.len - 2]);
                },
                .op_rot_three => {
                    if (stk.items.len < 3) return null;
                    const top = stk.items[stk.items.len - 1];
                    const mid = stk.items[stk.items.len - 2];
                    const bot = stk.items[stk.items.len - 3];
                    stk.items[stk.items.len - 3] = top;
                    stk.items[stk.items.len - 2] = bot;
                    stk.items[stk.items.len - 1] = mid;
                    const ctop = ci64.items[ci64.items.len - 1];
                    const cmid = ci64.items[ci64.items.len - 2];
                    const cbot = ci64.items[ci64.items.len - 3];
                    ci64.items[ci64.items.len - 3] = ctop;
                    ci64.items[ci64.items.len - 2] = cbot;
                    ci64.items[ci64.items.len - 1] = cmid;
                    const gtop = cglo.items[cglo.items.len - 1];
                    const gmid = cglo.items[cglo.items.len - 2];
                    const gbot = cglo.items[cglo.items.len - 3];
                    cglo.items[cglo.items.len - 3] = gtop;
                    cglo.items[cglo.items.len - 2] = gbot;
                    cglo.items[cglo.items.len - 1] = gmid;
                },
                .op_none => try pushT(self.allocator, &stk, &ci64, &cglo, .none, null, null),
                .op_true, .op_false => try pushT(self.allocator, &stk, &ci64, &cglo, .bool, null, null),
                .op_const => {
                    const cv = chunk.constants.items[ins.arg];
                    try pushT(self.allocator, &stk, &ci64, &cglo, valToType(cv), if (cv == .int) cv.int else null, null);
                },
                .op_load_fast, .op_load_fast_0, .op_load_fast_1, .op_load_fast_2, .op_load_fast_3 => {
                    const slot: usize = switch (ins.op) {
                        .op_load_fast_0 => 0,
                        .op_load_fast_1 => 1,
                        .op_load_fast_2 => 2,
                        .op_load_fast_3 => 3,
                        else => ins.arg,
                    };
                    if (slot >= n_loc) return null;
                    try pushT(self.allocator, &stk, &ci64, &cglo, locs[slot], null, null);
                },
                .op_store_fast, .op_store_fast_0, .op_store_fast_1, .op_store_fast_2, .op_store_fast_3 => {
                    const slot: usize = switch (ins.op) {
                        .op_store_fast_0 => 0,
                        .op_store_fast_1 => 1,
                        .op_store_fast_2 => 2,
                        .op_store_fast_3 => 3,
                        else => ins.arg,
                    };
                    if (slot >= n_loc) return null;
                    const vt = popT(&stk, &ci64, &cglo);
                    locs[slot] = vt[0];
                },
                .op_load_global, .op_load_global_own => {
                    const name = chunk.names.items[ins.arg];
                    if (resolve_global(ctx, name)) |gv| {
                        try pushT(self.allocator, &stk, &ci64, &cglo, valToType(gv), if (gv == .int) gv.int else null, name);
                    } else {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .any_boxed, null, name);
                    }
                },
                .op_store_global => {
                    _ = popT(&stk, &ci64, &cglo);
                },
                .op_add, .op_add_int, .op_add_float, .op_sub, .op_sub_int, .op_sub_float, .op_mul, .op_mul_int, .op_mul_float => {
                    const b = popT(&stk, &ci64, &cglo);
                    const a = popT(&stk, &ci64, &cglo);
                    if (a[0] == .i64 and b[0] == .i64) {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .i64, null, null);
                    } else if ((a[0] == .f64 or a[0] == .i64) and (b[0] == .f64 or b[0] == .i64)) {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .f64, null, null);
                    } else if ((ins.op == .op_mul or ins.op == .op_mul_int) and a[0] == .list and b[0] == .i64) {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .list, null, null);
                    } else if ((ins.op == .op_add or ins.op == .op_add_int) and a[0] == .list and b[0] == .list) {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .list, null, null);
                    } else {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .any_boxed, null, null);
                    }
                },
                .op_div, .op_div_float => {
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                    try pushT(self.allocator, &stk, &ci64, &cglo, .f64, null, null);
                },
                .op_floor_div, .op_floor_div_int, .op_mod, .op_mod_int => {
                    const b = popT(&stk, &ci64, &cglo);
                    const a = popT(&stk, &ci64, &cglo);
                    if (a[0] == .i64 and b[0] == .i64) {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .i64, null, null);
                    } else if ((a[0] == .f64 or a[0] == .i64) and (b[0] == .f64 or b[0] == .i64)) {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .f64, null, null);
                    } else {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .any_boxed, null, null);
                    }
                },
                .op_pow => {
                    const b = popT(&stk, &ci64, &cglo);
                    const a = popT(&stk, &ci64, &cglo);
                    if (a[0] == .i64 and b[0] == .i64 and b[1] != null and b[1].? >= 0) {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .i64, null, null);
                    } else {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .f64, null, null);
                    }
                },
                .op_bit_and, .op_bit_or, .op_bit_xor, .op_lshift, .op_rshift => {
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                    try pushT(self.allocator, &stk, &ci64, &cglo, .i64, null, null);
                },
                .op_neg => {
                    const a = popT(&stk, &ci64, &cglo);
                    const out_t: ValType = if (a[0] == .f64) .f64 else if (a[0] == .i64) .i64 else .any_boxed;
                    try pushT(self.allocator, &stk, &ci64, &cglo, out_t, null, null);
                },
                .op_invert => {
                    _ = popT(&stk, &ci64, &cglo);
                    try pushT(self.allocator, &stk, &ci64, &cglo, .i64, null, null);
                },
                .op_not => {
                    _ = popT(&stk, &ci64, &cglo);
                    try pushT(self.allocator, &stk, &ci64, &cglo, .bool, null, null);
                },
                .op_eq, .op_ne, .op_lt, .op_le, .op_gt, .op_ge, .op_lt_int, .op_le_int, .op_gt_int, .op_ge_int, .op_eq_int, .op_ne_int, .op_in, .op_not_in, .op_is, .op_is_not => {
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                    try pushT(self.allocator, &stk, &ci64, &cglo, .bool, null, null);
                },
                .op_jump => {
                    next_ip = null;
                    jump_ip = ins.arg;
                },
                .op_jump_if_false, .op_jump_if_true => {
                    jump_ip = ins.arg;
                },
                .op_pop_jump_if_false, .op_pop_jump_if_true => {
                    _ = popT(&stk, &ci64, &cglo);
                    jump_ip = ins.arg;
                },
                .op_get_iter => {
                    const it = popT(&stk, &ci64, &cglo);
                    const iter_t: ValType = if (it[0] == .range_iter) .range_iter else .list_iter;
                    try pushT(self.allocator, &stk, &ci64, &cglo, iter_t, null, null);
                },
                .op_for_iter, .op_for_iter_range => {
                    const top_t = if (stk.items.len > 0) stk.items[stk.items.len - 1] else return null;
                    jump_ip = ins.arg;
                    jump_pop_one = true;
                    const item_t: ValType = if (top_t == .range_iter) .i64 else .any_boxed;
                    try pushT(self.allocator, &stk, &ci64, &cglo, item_t, null, null);
                },
                .op_get_subscript, .op_get_subscript_list => {
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                    try pushT(self.allocator, &stk, &ci64, &cglo, .any_boxed, null, null);
                },
                .op_set_subscript, .op_set_subscript_list => {
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                },
                .op_get_slice => {
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                    const target = popT(&stk, &ci64, &cglo);
                    try pushT(self.allocator, &stk, &ci64, &cglo, if (target[0] == .list) .list else .any_boxed, null, null);
                },
                .op_get_attr, .op_get_attr_cached => {
                    _ = popT(&stk, &ci64, &cglo);
                    try pushT(self.allocator, &stk, &ci64, &cglo, .any_boxed, null, null);
                },
                .op_set_attr => {
                    _ = popT(&stk, &ci64, &cglo);
                    _ = popT(&stk, &ci64, &cglo);
                },
                .op_call => {
                    const argc = ins.arg;
                    if (stk.items.len < argc + 1) return null;
                    const callee_pos = stk.items.len - argc - 1;
                    var ret_ty: ValType = .any_boxed;
                    if (cglo.items[callee_pos]) |cname| {
                        if (func != null and std.mem.eql(u8, cname, func.?.name)) {
                            ret_ty = .any_boxed;
                        } else if (std.mem.eql(u8, cname, "len") or std.mem.eql(u8, cname, "int")) {
                            ret_ty = .i64;
                        } else if (std.mem.eql(u8, cname, "float")) {
                            ret_ty = .f64;
                        } else if (std.mem.eql(u8, cname, "range") and argc >= 1 and argc <= 3 and ip + 1 < n_ins and chunk.code.items[ip + 1].op == .op_get_iter) {
                            if (resolve_global(ctx, "range")) |rgv| {
                                if (rgv == .builtin) ret_ty = .range_iter;
                            }
                        } else if (std.mem.eql(u8, cname, "list")) {
                            ret_ty = .list;
                        }
                    }
                    stk.items.len = callee_pos;
                    ci64.items.len = callee_pos;
                    cglo.items.len = callee_pos;
                    try pushT(self.allocator, &stk, &ci64, &cglo, ret_ty, null, null);
                },
                .op_call_method => {
                    const argc = ins.arg & 0xFF;
                    if (stk.items.len < argc + 1) return null;
                    const recv_pos = stk.items.len - argc - 1;
                    stk.items.len = recv_pos;
                    ci64.items.len = recv_pos;
                    cglo.items.len = recv_pos;
                    try pushT(self.allocator, &stk, &ci64, &cglo, .any_boxed, null, null);
                },
                .op_build_list => {
                    if (stk.items.len < ins.arg) return null;
                    stk.items.len -= ins.arg;
                    ci64.items.len -= ins.arg;
                    cglo.items.len -= ins.arg;
                    try pushT(self.allocator, &stk, &ci64, &cglo, .list, null, null);
                },
                .op_build_tuple => {
                    if (stk.items.len < ins.arg) return null;
                    stk.items.len -= ins.arg;
                    ci64.items.len -= ins.arg;
                    cglo.items.len -= ins.arg;
                    try pushT(self.allocator, &stk, &ci64, &cglo, .any_boxed, null, null);
                },
                .op_list_append => {
                    _ = popT(&stk, &ci64, &cglo);
                },
                .op_unpack_tuple => {
                    _ = popT(&stk, &ci64, &cglo);
                    var k: usize = 0;
                    while (k < ins.arg) : (k += 1) {
                        try pushT(self.allocator, &stk, &ci64, &cglo, .any_boxed, null, null);
                    }
                },
                .op_return, .op_halt => {
                    next_ip = null;
                },
                else => return null,
            }

            if (jump_ip) |jip| {
                const trim_len = if (jump_pop_one and stk.items.len > 0) stk.items.len - 1 else stk.items.len;
                if (try self.mergeState(&states[jip], locs, stk.items[0..trim_len], ci64.items[0..trim_len], cglo.items[0..trim_len])) {
                    try worklist.append(self.allocator, jip);
                }
            }
            if (next_ip) |nip| {
                if (try self.mergeState(&states[nip], locs, stk.items, ci64.items, cglo.items)) {
                    try worklist.append(self.allocator, nip);
                }
            }
        }
        return states;
    }

    fn mergeState(self: *JitEngine, dst: *StateSnapshot, locs: []const ValType, stk: []const ValType, ci64: []const ?i64, cglo: []const ?[]const u8) !bool {
        if (!dst.valid) {
            dst.valid = true;
            dst.locals = try self.allocator.dupe(ValType, locs);
            dst.stack = try self.allocator.dupe(ValType, stk);
            dst.const_i64 = try self.allocator.dupe(?i64, ci64);
            dst.globals = try self.allocator.dupe(?[]const u8, cglo);
            return true;
        }
        if (dst.stack.len != stk.len) return false;
        var changed = false;
        for (dst.locals, 0..) |*dt, i| {
            const nt = joinType(dt.*, locs[i]);
            if (nt != dt.*) {
                dt.* = nt;
                changed = true;
            }
        }
        for (dst.stack, 0..) |*dt, i| {
            const nt = joinType(dt.*, stk[i]);
            if (nt != dt.*) {
                dt.* = nt;
                changed = true;
            }
            if (dst.const_i64[i] != null and dst.const_i64[i] != ci64[i]) {
                dst.const_i64[i] = null;
            }
            if (dst.globals[i] != null) {
                const same = cglo[i] != null and std.mem.eql(u8, dst.globals[i].?, cglo[i].?);
                if (!same) {
                    dst.globals[i] = null;
                    changed = true;
                }
            }
        }
        return changed;
    }

    /// Lowers analyzed bytecode into native x86_64 machine code with exact pre-op deopt bridges.
    /// Runtime stack layout inside frame (`[rbp - off]`):
    ///   - `locals[0..num_locals]`        (2 slots per local: `[0]=raw_u64`, `[1]=runtime_ValType u64`)
    ///   - `eval_stack[0..max_stack]`     (2 slots per item:  `[0]=raw_u64`, `[1]=runtime_ValType u64`)
    ///   - `iter_pool[0..8]`              (3 qwords each: `cur/idx`, `stop/list_ptr`, `step/kind`)
    ///   - `scratch_args[0..16]`          (raw u64 args + ValType tags for C helper calls)
    ///   - `deopt_locals_buf[0..num_loc]` + `deopt_stack_buf[0..max_stk]` + `out_tmp[2]`
    fn compileChunkNative(
        self: *JitEngine,
        func: ?*PyFunction,
        chunk: *Chunk,
        args: []const Value,
        resolve_global: *const fn (ctx: *anyopaque, name: []const u8) ?Value,
        ctx: *anyopaque,
        br: RuntimeBridge,
    ) !?*const anyopaque {
        const states = (try self.analyzeTypes(func, chunk, args, resolve_global, ctx)) orelse return null;
        defer {
            for (states) |s| {
                if (s.valid) {
                    self.allocator.free(s.locals);
                    self.allocator.free(s.stack);
                    self.allocator.free(s.const_i64);
                    self.allocator.free(s.globals);
                }
            }
            self.allocator.free(states);
        }

        const n_ins = chunk.code.items.len;
        const n_loc = chunk.num_locals;
        var max_stk: usize = 8;
        for (states) |s| {
            if (s.valid and s.stack.len + 4 > max_stk) max_stk = s.stack.len + 4;
        }
        if (max_stk > 48) return null;

        // Bytecode IP -> ASM offset & forward jump fixups
        var ip_offsets = try self.allocator.alloc(usize, n_ins + 1);
        defer self.allocator.free(ip_offsets);
        @memset(ip_offsets, 0);

        const Fixup = struct { pos: usize, target_ip: usize };
        var fixups: std.ArrayList(Fixup) = .empty;
        defer fixups.deinit(self.allocator);

        const DeoptFixup = struct { pos: usize, desc: *DeoptDesc };
        var deopt_fixups: std.ArrayList(DeoptFixup) = .empty;
        defer deopt_fixups.deinit(self.allocator);

        // Compute stack frame offsets (all negative relative to RBP; preserve [rbp-8..-40] saved regs rbx..r15)
        const off_local_base: i32 = 64; // local[idx] raw at -(64 + idx*16), ty at -(72 + idx*16)
        const off_stk_base: i32 = off_local_base + @as(i32, @intCast(@max(n_loc, 1))) * 16;
        const off_iter_top: i32 = off_stk_base + @as(i32, @intCast(max_stk)) * 16;
        const off_iter_base: i32 = off_iter_top + 24; // iter[slot] starts at -(off_iter_top + 24 + slot*24) with fields +0, +8, +16
        const off_cargs_raw: i32 = off_iter_top + 8 * 24 + 128; // up to 16 u64s growing UP by +i*8
        const off_cargs_ty: i32 = off_cargs_raw + 32; // up to 16 u8s growing UP by +i
        const off_out_bits: i32 = off_cargs_ty + 16;
        const off_out_ty: i32 = off_out_bits + 16;
        const off_deopt_loc: i32 = off_out_ty + @as(i32, @intCast(@max(n_loc, 1))) * 8;
        const off_deopt_loc_ty: i32 = off_deopt_loc + @as(i32, @intCast(@max(n_loc, 1))) * 8;
        const off_deopt_stk: i32 = off_deopt_loc_ty + @as(i32, @intCast(max_stk)) * 8;
        const off_deopt_stk_ty: i32 = off_deopt_stk + @as(i32, @intCast(max_stk)) * 8;
        const raw_frame_bytes: u32 = @intCast(off_deopt_stk_ty + 160);
        // After 6 callee-saved pushes + ret addr = 56B, subtract (16k + 8) so RSP % 16 == 0 before CALLs!
        const frame_sub: i32 = @intCast(((raw_frame_bytes + 15) & ~@as(u32, 15)) + 8);

        const localDisp = struct {
            fn go(base: i32, idx: usize) i32 {
                return -(base + @as(i32, @intCast(idx)) * 16);
            }
        }.go;
        const stkDisp = struct {
            fn go(base: i32, idx: usize) i32 {
                return -(base + @as(i32, @intCast(idx)) * 16);
            }
        }.go;
        const iterDisp = struct {
            fn go(base: i32, slot: usize, field: i32) i32 {
                return -(base + @as(i32, @intCast(slot)) * 24) + field * 8;
            }
        }.go;

        var a = Asm.init(self.allocator);
        defer a.deinit();

        var passthrough_fixups: std.ArrayList(usize) = .empty;
        defer passthrough_fixups.deinit(self.allocator);

        // ----- Raw Unboxed Entry Prologue (`JitRawFnPtr`) -----
        // SysV args:
        //   rdi = vm_ptr, rsi = raw_args*, rdx = arg_tys*, rcx = argc,
        //   r8 = out_bits*, r9 = out_ty*, [rbp+16] = depth (7th arg on stack at entry!)
        try a.pushR(.rbp);
        try a.movRR(.rbp, .rsp);
        try a.pushR(.rbx);
        try a.pushR(.r12);
        try a.pushR(.r13);
        try a.pushR(.r14);
        try a.pushR(.r15);
        try a.subRImm32(.rsp, frame_sub);

        // Pinned registers:
        //   rbx = vm_ptr, r13 = out_bits*, r14 = out_ty*, r12 = depth, r15 = argc
        try a.movRR(.rbx, .rdi);
        try a.movRR(.r13, .r8);
        try a.movRR(.r14, .r9);
        try a.movRR(.r15, .rcx);
        try a.loadMem64(.r12, .rbp, 16); // 7th arg `depth` (32-bit in SysV stack slot)
        try a.rex(false, .r12, .rax, .r12); // mov r12d, r12d (zero-extend 32->64 bits)
        try a.b1(0x89);
        try a.b1(0xE4);

        // Depth check >= 1000 => return 2 (RecursionError)
        try a.cmpRImm32(.r12, 1000);
        const depth_ok_jmp = try a.jccRel32Placeholder(.l);
        try a.movImm64(.rax, 2);
        try passthrough_fixups.append(self.allocator, try a.jmpRel32Placeholder());
        a.patchRel32(depth_ok_jmp, a.buf.items.len);

        // Load raw args into local slots [0..param_count] (rsi=raw_args*, rdx=arg_tys*)
        const param_count: usize = if (func) |f| f.param_names.len else 0;
        var pi: usize = 0;
        while (pi < param_count) : (pi += 1) {
            try a.cmpRImm32(.r15, @intCast(pi));
            const has_arg = try a.jccRel32Placeholder(.a);
            if (func != null and pi < func.?.defaults.len) {
                const dv = func.?.defaults[pi];
                const d_idx = try chunk.addConstant(dv);
                const d_ty = valToType(dv);
                const d_bits = if (d_ty == .any_boxed) @intFromPtr(&chunk.constants.items[d_idx]) else valueToRawBits(dv);
                try a.movImmU64(.rax, d_bits);
                try a.storeMem64(.rbp, localDisp(off_local_base, pi), .rax);
                try a.movImm64(.rax, @intFromEnum(d_ty));
                try a.storeMem64(.rbp, localDisp(off_local_base, pi) - 8, .rax);
            } else {
                try a.movImm64(.rax, 0);
                try a.storeMem64(.rbp, localDisp(off_local_base, pi), .rax);
                try a.movImm64(.rax, @intFromEnum(ValType.none));
                try a.storeMem64(.rbp, localDisp(off_local_base, pi) - 8, .rax);
            }
            const done_arg = try a.jmpRel32Placeholder();
            a.patchRel32(has_arg, a.buf.items.len);
            try a.loadMem64(.rax, .rsi, @intCast(pi * 8));
            try a.storeMem64(.rbp, localDisp(off_local_base, pi), .rax);
            try a.loadMem8Z(.rax, .rdx, @intCast(pi));
            try a.storeMem64(.rbp, localDisp(off_local_base, pi) - 8, .rax);
            a.patchRel32(done_arg, a.buf.items.len);
        }
        // Remaining locals initialized to .none
        while (pi < n_loc) : (pi += 1) {
            try a.movImm64(.rax, 0);
            try a.storeMem64(.rbp, localDisp(off_local_base, pi), .rax);
            try a.movImm64(.rax, @intFromEnum(ValType.none));
            try a.storeMem64(.rbp, localDisp(off_local_base, pi) - 8, .rax);
        }

        // Helper closure to create DeoptDesc cleanly for exact pre-instruction bailout
        const makeDeopt = struct {
            fn go(
                jit: *JitEngine,
                ch: *Chunk,
                cur_ip: usize,
                loc_cnt: usize,
                st: StateSnapshot,
            ) !*DeoptDesc {
                const d = try jit.allocator.create(DeoptDesc);
                const lt = try jit.allocator.dupe(ValType, st.locals);
                const sk = try jit.allocator.dupe(ValType, st.stack);
                d.* = .{
                    .chunk = ch,
                    .ip = cur_ip,
                    .num_locals = loc_cnt,
                    .local_types = lt,
                    .stack_len = sk.len,
                    .stack_types = sk,
                };
                try jit.descs.append(jit.allocator, d);
                return d;
            }
        }.go;

        // Emit each bytecode instruction sequentially
        for (chunk.code.items, 0..) |ins, ip| {
            ip_offsets[ip] = a.buf.items.len;
            const st = states[ip];
            if (!st.valid) continue;
            const sp_len = st.stack.len;

            switch (ins.op) {
                .op_pop => {},
                .op_dup => {
                    const top = sp_len - 1;
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, top));
                    try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, top) - 8);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len), .rax);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len) - 8, .rcx);
                },
                .op_dup2 => {
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 2));
                    try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len), .rax);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len) - 8, .rcx);
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len + 1), .rax);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len + 1) - 8, .rcx);
                },
                .op_swap => {
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.loadMem64(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 2));
                    try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rcx);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1), .rdx);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1) - 8, .r8);
                },
                .op_rot_three => {
                    // stack: [bot, mid, top] -> [top, bot, mid]
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.loadMem64(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 2));
                    try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                    try a.loadMem64(.r9, .rbp, stkDisp(off_stk_base, sp_len - 3));
                    try a.loadMem8Z(.r10, .rbp, stkDisp(off_stk_base, sp_len - 3) - 8);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 3), .rax);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 3) - 8, .rcx);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .r9);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .r10);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1), .rdx);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1) - 8, .r8);
                },
                .op_none => {
                    try a.movImm64(.rax, 0);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len), .rax);
                    try a.movImm64(.rax, @intFromEnum(ValType.none));
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len) - 8, .rax);
                },
                .op_true, .op_false => {
                    try a.movImm64(.rax, if (ins.op == .op_true) 1 else 0);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len), .rax);
                    try a.movImm64(.rax, @intFromEnum(ValType.bool));
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len) - 8, .rax);
                },
                .op_const => {
                    const cv = chunk.constants.items[ins.arg];
                    const c_ty = valToType(cv);
                    const c_bits = if (c_ty == .any_boxed) @intFromPtr(&chunk.constants.items[ins.arg]) else valueToRawBits(cv);
                    try a.movImmU64(.rax, c_bits);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len), .rax);
                    try a.movImm64(.rax, @intFromEnum(c_ty));
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len) - 8, .rax);
                },
                .op_load_fast, .op_load_fast_0, .op_load_fast_1, .op_load_fast_2, .op_load_fast_3 => {
                    const slot: usize = switch (ins.op) {
                        .op_load_fast_0 => 0,
                        .op_load_fast_1 => 1,
                        .op_load_fast_2 => 2,
                        .op_load_fast_3 => 3,
                        else => ins.arg,
                    };
                    try a.loadMem64(.rax, .rbp, localDisp(off_local_base, slot));
                    try a.loadMem8Z(.rcx, .rbp, localDisp(off_local_base, slot) - 8);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len), .rax);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len) - 8, .rcx);
                },
                .op_store_fast, .op_store_fast_0, .op_store_fast_1, .op_store_fast_2, .op_store_fast_3 => {
                    const slot: usize = switch (ins.op) {
                        .op_store_fast_0 => 0,
                        .op_store_fast_1 => 1,
                        .op_store_fast_2 => 2,
                        .op_store_fast_3 => 3,
                        else => ins.arg,
                    };
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.storeMem64(.rbp, localDisp(off_local_base, slot), .rax);
                    try a.storeMem64(.rbp, localDisp(off_local_base, slot) - 8, .rcx);
                },
                .op_load_global, .op_load_global_own => {
                    try a.movRR(.rdi, .rbx);
                    try a.movImmU64(.rsi, @intFromPtr(chunk));
                    try a.movImm64(.rdx, @intCast(ins.arg));
                    try a.leaRbpDisp(.rcx, stkDisp(off_stk_base, sp_len));
                    try a.leaRbpDisp(.r8, stkDisp(off_stk_base, sp_len) - 8);
                    try a.callAbs(@intFromPtr(br.load_global_fn));
                    try a.testRR(.rax, .rax);
                    const ok_lg = try a.jccRel32Placeholder(.z);
                    try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = try makeDeopt(self, chunk, ip, n_loc, st) });
                    a.patchRel32(ok_lg, a.buf.items.len);
                },
                .op_store_global => {
                    try a.movRR(.rdi, .rbx);
                    try a.movImmU64(.rsi, @intFromPtr(chunk));
                    try a.movImm64(.rdx, @intCast(ins.arg));
                    try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.callAbs(@intFromPtr(br.store_global_fn));
                    try a.testRR(.rax, .rax);
                    const ok_sg = try a.jccRel32Placeholder(.z);
                    try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = try makeDeopt(self, chunk, ip, n_loc, st) });
                    a.patchRel32(ok_sg, a.buf.items.len);
                },

                // ----- Arithmetic -----
                .op_add, .op_add_int, .op_sub, .op_sub_int, .op_mul, .op_mul_int => {
                    const ta = st.stack[sp_len - 2];
                    const tb = st.stack[sp_len - 1];
                    const is_add = (ins.op == .op_add or ins.op == .op_add_int);
                    const is_sub = (ins.op == .op_sub or ins.op == .op_sub_int);
                    const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                    if (!is_add and !is_sub and ta == .list and tb == .i64) {
                        // [x] * N
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - 2));
                        try a.movImm64(.rdx, @intFromEnum(ValType.list));
                        try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.leaRbpDisp(.r8, stkDisp(off_stk_base, sp_len - 2));
                        try a.callAbs(@intFromPtr(br.list_repeat_fn));
                        try a.movImm64(.rax, @intFromEnum(ValType.list));
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                    } else if ((ta == .f64 or ta == .i64 or ta == .any_boxed) and (tb == .f64 or tb == .i64 or tb == .any_boxed)) {
                        const definitely_float = (ta == .f64 or tb == .f64);
                        if (definitely_float) {
                            // Runtime verify both are i64/f64
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
                            const fa_ok = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                            a.patchRel32(fa_ok, a.buf.items.len);
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
                            const fb_ok = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                            a.patchRel32(fb_ok, a.buf.items.len);
                            try emitLoadAsF64(&a, off_stk_base, sp_len - 2, .xmm0);
                            try emitLoadAsF64(&a, off_stk_base, sp_len - 1, .xmm1);
                            const sse_op: u8 = if (is_add) 0x58 else if (is_sub) 0x5C else 0x59;
                            try a.sseSdOp(sse_op, .xmm0, .xmm1);
                            try a.movqRegXmm(.rax, .xmm0);
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                            try a.movImm64(.rax, @intFromEnum(ValType.f64));
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                        } else {
                            // Try fast i64 first; if either is f64 fall to float path, else deopt!
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            const a_not_i = try a.jccRel32Placeholder(.nz);
                            try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                            try a.cmpRImm32(.rdx, @intFromEnum(ValType.i64));
                            const b_not_i = try a.jccRel32Placeholder(.nz);

                            try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 2));
                            try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                            if (is_add) {
                                try a.addRR(.rax, .rcx);
                            } else if (is_sub) {
                                try a.subRR(.rax, .rcx);
                            } else {
                                try a.imulRR(.rax, .rcx);
                            }
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.o), .desc = ddesc });
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                            try a.movImm64(.rax, @intFromEnum(ValType.i64));
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                            const arith_done = try a.jmpRel32Placeholder();

                            a.patchRel32(a_not_i, a.buf.items.len);
                            a.patchRel32(b_not_i, a.buf.items.len);
                            // Check float fallback for any_boxed mixed results (like f_poly(x))
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
                            const a_is_f = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                            a.patchRel32(a_is_f, a.buf.items.len);
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
                            const b_is_f = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                            a.patchRel32(b_is_f, a.buf.items.len);
                            try emitLoadAsF64(&a, off_stk_base, sp_len - 2, .xmm0);
                            try emitLoadAsF64(&a, off_stk_base, sp_len - 1, .xmm1);
                            const sse_op: u8 = if (is_add) 0x58 else if (is_sub) 0x5C else 0x59;
                            try a.sseSdOp(sse_op, .xmm0, .xmm1);
                            try a.movqRegXmm(.rax, .xmm0);
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                            try a.movImm64(.rax, @intFromEnum(ValType.f64));
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                            a.patchRel32(arith_done, a.buf.items.len);
                        }
                    } else {
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                    }
                },
                .op_add_float, .op_sub_float, .op_mul_float, .op_div, .op_div_float => {
                    const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                    const is_div = (ins.op == .op_div or ins.op == .op_div_float);
                    try emitLoadAsF64(&a, off_stk_base, sp_len - 2, .xmm0);
                    try emitLoadAsF64(&a, off_stk_base, sp_len - 1, .xmm1);
                    if (is_div) {
                        // Zero check: xor xmm2, xmm2; ucomisd xmm1, xmm2; jp/jz deopt
                        try a.movImm64(.rax, 0);
                        try a.movqXmmReg(.xmm2, .rax);
                        try a.ucomisd(.xmm1, .xmm2);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.z), .desc = ddesc });
                    }
                    const sse_op: u8 = if (ins.op == .op_add_float) 0x58 else if (ins.op == .op_sub_float) 0x5C else if (ins.op == .op_mul_float) 0x59 else 0x5E;
                    try a.sseSdOp(sse_op, .xmm0, .xmm1);
                    try a.movqRegXmm(.rax, .xmm0);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                    try a.movImm64(.rax, @intFromEnum(ValType.f64));
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                },
                .op_floor_div, .op_floor_div_int, .op_mod, .op_mod_int => {
                    const ta = st.stack[sp_len - 2];
                    const tb = st.stack[sp_len - 1];
                    const is_mod = (ins.op == .op_mod or ins.op == .op_mod_int);
                    const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                    if ((ta == .i64 or ta == .any_boxed) and (tb == .i64 or tb == .any_boxed)) {
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                        // Fast power-of-2 constant divisor optimization (`% 2`, `// 2`, `% 2^k`)
                        const cb = st.const_i64[sp_len - 1];
                        if (cb != null and cb.? > 0 and (cb.? & (cb.? - 1)) == 0 and cb.? <= std.math.maxInt(i32)) {
                            const k = cb.?;
                            try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 2));
                            if (is_mod) {
                                try a.andRImm32(.rax, @intCast(k - 1));
                            } else {
                                const sh: u6 = @intCast(@ctz(@as(u64, @intCast(k))));
                                if (sh > 0) try a.sarRImm(.rax, sh);
                            }
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                        } else {
                            try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 2));
                            try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                            try a.testRR(.rcx, .rcx);
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.z), .desc = ddesc });
                            try a.cqo();
                            try a.idivR(.rcx);
                            try a.testRR(.rdx, .rdx);
                            const exact_j = try a.jccRel32Placeholder(.z);
                            try a.movRR(.r8, .rdx);
                            try a.xorRR(.r8, .rcx);
                            try a.testRR(.r8, .r8);
                            const same_sign_j = try a.jccRel32Placeholder(.ge);
                            if (is_mod) {
                                try a.addRR(.rdx, .rcx);
                            } else {
                                try a.subRImm32(.rax, 1);
                            }
                            a.patchRel32(exact_j, a.buf.items.len);
                            a.patchRel32(same_sign_j, a.buf.items.len);
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), if (is_mod) .rdx else .rax);
                        }
                        try a.movImm64(.rax, @intFromEnum(ValType.i64));
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                    } else {
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                    }
                },
                .op_bit_and, .op_bit_or, .op_bit_xor, .op_lshift, .op_rshift => {
                    const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                    try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                    try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                    try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 2));
                    try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    switch (ins.op) {
                        .op_bit_and => try a.andRR(.rax, .rcx),
                        .op_bit_or => try a.orRR(.rax, .rcx),
                        .op_bit_xor => try a.xorRR(.rax, .rcx),
                        .op_lshift => try a.shlRCl(.rax),
                        .op_rshift => try a.sarRCl(.rax),
                        else => unreachable,
                    }
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                    try a.movImm64(.rax, @intFromEnum(ValType.i64));
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                },
                .op_neg => {
                    const ta = st.stack[sp_len - 1];
                    if (ta == .i64) {
                        const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                        try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.negR(.rax);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.o), .desc = ddesc });
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1), .rax);
                    } else if (ta == .f64) {
                        try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.movImmU64(.rcx, 0x8000_0000_0000_0000);
                        try a.xorRR(.rax, .rcx);
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1), .rax);
                    } else {
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = try makeDeopt(self, chunk, ip, n_loc, st) });
                    }
                },
                .op_invert => {
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.notR(.rax);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1), .rax);
                },
                .op_not => {
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.testRR(.rax, .rax);
                    try a.setcc(.z, .rax);
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1), .rax);
                    try a.movImm64(.rax, @intFromEnum(ValType.bool));
                    try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1) - 8, .rax);
                },

                // ----- Comparisons -----
                .op_eq, .op_ne, .op_lt, .op_le, .op_gt, .op_ge, .op_eq_int, .op_ne_int, .op_lt_int, .op_le_int, .op_gt_int, .op_ge_int => {
                    const ta = st.stack[sp_len - 2];
                    const tb = st.stack[sp_len - 1];
                    const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                    const cc_i: Cc = switch (ins.op) {
                        .op_eq, .op_eq_int => .z,
                        .op_ne, .op_ne_int => .nz,
                        .op_lt, .op_lt_int => .l,
                        .op_le, .op_le_int => .le,
                        .op_gt, .op_gt_int => .g,
                        .op_ge, .op_ge_int => .ge,
                        else => .z,
                    };
                    if ((ta == .f64 or ta == .i64 or ta == .bool or ta == .any_boxed) and (tb == .f64 or tb == .i64 or tb == .bool or tb == .any_boxed)) {
                        const definitely_float = (ta == .f64 or tb == .f64);
                        if (definitely_float) {
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
                            const fa = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                            a.patchRel32(fa, a.buf.items.len);
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
                            const fb = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                            a.patchRel32(fb, a.buf.items.len);
                            try emitFloatCmp(&a, ins.op, off_stk_base, sp_len);
                        } else {
                            // Runtime i64/bool fast compare, else float, else deopt!
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            const a_i = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.bool));
                            const a_not_i = try a.jccRel32Placeholder(.nz);
                            a.patchRel32(a_i, a.buf.items.len);

                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            const b_i = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.bool));
                            const b_not_i = try a.jccRel32Placeholder(.nz);
                            a.patchRel32(b_i, a.buf.items.len);

                            try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 2));
                            try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                            try a.cmpRR(.rax, .rcx);
                            try a.setcc(cc_i, .rax);
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                            try a.movImm64(.rax, @intFromEnum(ValType.bool));
                            try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                            const cmp_done = try a.jmpRel32Placeholder();

                            a.patchRel32(a_not_i, a.buf.items.len);
                            a.patchRel32(b_not_i, a.buf.items.len);
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
                            const fa = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                            a.patchRel32(fa, a.buf.items.len);
                            try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
                            const fb = try a.jccRel32Placeholder(.z);
                            try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                            try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                            a.patchRel32(fb, a.buf.items.len);
                            try emitFloatCmp(&a, ins.op, off_stk_base, sp_len);
                            a.patchRel32(cmp_done, a.buf.items.len);
                        }
                    } else {
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                    }
                },

                // ----- Control Flow -----
                .op_jump => {
                    try fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .target_ip = ins.arg });
                },
                .op_pop_jump_if_false, .op_jump_if_false => {
                    const top_t = st.stack[sp_len - 1];
                    if (top_t != .i64 and top_t != .bool) {
                        const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                        const ok_i = try a.jccRel32Placeholder(.z);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.bool));
                        const ok_b = try a.jccRel32Placeholder(.z);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.none));
                        const ok_n = try a.jccRel32Placeholder(.z);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_i, a.buf.items.len);
                        a.patchRel32(ok_b, a.buf.items.len);
                        a.patchRel32(ok_n, a.buf.items.len);
                    }
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.testRR(.rax, .rax);
                    try fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.z), .target_ip = ins.arg });
                },
                .op_pop_jump_if_true, .op_jump_if_true => {
                    const top_t = st.stack[sp_len - 1];
                    if (top_t != .i64 and top_t != .bool) {
                        const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                        const ok_i = try a.jccRel32Placeholder(.z);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.bool));
                        const ok_b = try a.jccRel32Placeholder(.z);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.none));
                        const ok_n = try a.jccRel32Placeholder(.z);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_i, a.buf.items.len);
                        a.patchRel32(ok_b, a.buf.items.len);
                        a.patchRel32(ok_n, a.buf.items.len);
                    }
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.testRR(.rax, .rax);
                    try fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .target_ip = ins.arg });
                },

                // ----- Loops & Zero-Alloc Inline Range/List Iteration -----
                .op_get_iter => {
                    const iter_slot = countIterDepth(st.stack[0 .. sp_len - 1]);
                    if (iter_slot >= 8) return null;
                    const it_t = st.stack[sp_len - 1];
                    if (it_t == .range_iter) {
                        // Range iter already unpacked in stack slot `cur`, `iter_slot` already holds `(cur, stop, step)`!
                    } else if (it_t == .list or it_t == .any_boxed) {
                        // Runtime guard: must actually be .list (dicts, strings, boxed ranges cleanly deopt to VM)
                        const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.list));
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                        // List iter: cur_idx = 0, stop_slot = list_ptr, step = 0x7FFF_FFFF (sentinel: list)
                        try a.movImm64(.rax, 0);
                        try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 0), .rax);
                        try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 1), .rax);
                        try a.movImm64(.rax, 0x7FFF_FFFF);
                        try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 2), .rax);
                        try a.movImm64(.rax, @intCast(iter_slot));
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1), .rax);
                        try a.movImm64(.rax, @intFromEnum(ValType.list_iter));
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 1) - 8, .rax);
                    } else {
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = try makeDeopt(self, chunk, ip, n_loc, st) });
                    }
                },
                .op_for_iter, .op_for_iter_range => {
                    const iter_slot = countIterDepth(st.stack[0 .. sp_len - 1]);
                    if (iter_slot >= 8) return null;
                    const top_t = st.stack[sp_len - 1];
                    if (top_t == .list_iter) {
                        try a.loadMem64(.rax, .rbp, iterDisp(off_iter_base, iter_slot, 0)); // idx
                        try a.loadMem64(.rcx, .rbp, iterDisp(off_iter_base, iter_slot, 1)); // *PyList
                        try a.loadMem64(.rdx, .rcx, @offsetOf(PyList, "len"));
                        try a.cmpRR(.rax, .rdx);
                        try fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.ae), .target_ip = ins.arg });
                        // Increment idx
                        try a.movRR(.r8, .rax);
                        try a.addRImm32(.r8, 1);
                        try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 0), .r8);
                        // Push list[idx] via fast packed_i64 check or helper
                        try a.loadMem8Z(.r8, .rcx, @offsetOf(PyList, "kind"));
                        try a.cmpRImm32(.r8, @intFromEnum(value_mod.ListKind.packed_i64));
                        const not_i64 = try a.jccRel32Placeholder(.nz);
                        try a.loadMem64(.rdx, .rcx, @offsetOf(PyList, "data"));
                        try a.loadMemIdx64(.rax, .rdx, .rax);
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len), .rax);
                        try a.movImm64(.rax, @intFromEnum(ValType.i64));
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len) - 8, .rax);
                        const done_fi = try a.jmpRel32Placeholder();
                        a.patchRel32(not_i64, a.buf.items.len);
                        try a.movRR(.rdi, .rbx);
                        try a.movRR(.rsi, .rcx);
                        try a.movImm64(.rdx, @intFromEnum(ValType.list));
                        try a.movRR(.rcx, .rax);
                        try a.movImm64(.r8, @intFromEnum(ValType.i64));
                        try a.leaRbpDisp(.r9, stkDisp(off_stk_base, sp_len));
                        // pass 7th arg `out_ty` on stack `[rsp]`
                        try a.leaRbpDisp(.rax, stkDisp(off_stk_base, sp_len) - 8);
                        try a.storeMem64(.rsp, 0, .rax);
                        try a.callAbs(@intFromPtr(br.get_subscr_fn));
                        a.patchRel32(done_fi, a.buf.items.len);
                    } else {
                        try a.loadMem64(.rax, .rbp, iterDisp(off_iter_base, iter_slot, 0)); // cur
                        try a.loadMem64(.rcx, .rbp, iterDisp(off_iter_base, iter_slot, 1)); // stop
                        try a.loadMem64(.rdx, .rbp, iterDisp(off_iter_base, iter_slot, 2)); // step
                        try a.cmpRImm32(.rdx, 0);
                        const neg_step_j = try a.jccRel32Placeholder(.l);
                        try a.cmpRR(.rax, .rcx);
                        try fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.ge), .target_ip = ins.arg });
                        const cont_step_j = try a.jmpRel32Placeholder();
                        a.patchRel32(neg_step_j, a.buf.items.len);
                        try a.cmpRR(.rax, .rcx);
                        try fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.le), .target_ip = ins.arg });
                        a.patchRel32(cont_step_j, a.buf.items.len);
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len), .rax);
                        try a.addRR(.rax, .rdx);
                        try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 0), .rax);
                        try a.movImm64(.rax, @intFromEnum(ValType.i64));
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len) - 8, .rax);
                    }
                },

                // ----- Subscripts (Direct Inline packed_i64 + Fast Helper Fallback) -----
                .op_get_subscript, .op_get_subscript_list => {
                    const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                    const tgt_ty = st.stack[sp_len - 2];
                    const key_ty = st.stack[sp_len - 1];
                    if ((tgt_ty == .list or tgt_ty == .any_boxed) and (key_ty == .i64 or key_ty == .any_boxed)) {
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.list));
                        const slow_ty = try a.jccRel32Placeholder(.nz);
                        try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.cmpRImm32(.rax, @intFromEnum(ValType.i64));
                        const slow_kty = try a.jccRel32Placeholder(.nz);
                        try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2)); // *PyList
                        try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1)); // idx
                        try a.loadMem8Z(.rdx, .rcx, @offsetOf(PyList, "kind"));
                        try a.cmpRImm32(.rdx, @intFromEnum(value_mod.ListKind.packed_i64));
                        const slow_get = try a.jccRel32Placeholder(.nz);
                        try a.loadMem64(.rdx, .rcx, @offsetOf(PyList, "len"));
                        try a.cmpRR(.rax, .rdx);
                        const oob_pos = try a.jccRel32Placeholder(.ae);
                        try a.loadMem64(.rdx, .rcx, @offsetOf(PyList, "data"));
                        try a.loadMemIdx64(.rax, .rdx, .rax);
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2), .rax);
                        try a.movImm64(.rax, @intFromEnum(ValType.i64));
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, sp_len - 2) - 8, .rax);
                        const done_get = try a.jmpRel32Placeholder();
                        a.patchRel32(slow_ty, a.buf.items.len);
                        a.patchRel32(slow_kty, a.buf.items.len);
                        a.patchRel32(slow_get, a.buf.items.len);
                        a.patchRel32(oob_pos, a.buf.items.len);
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - 2));
                        try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.leaRbpDisp(.r9, stkDisp(off_stk_base, sp_len - 2));
                        try a.leaRbpDisp(.rax, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.storeMem64(.rsp, 0, .rax);
                        try a.callAbs(@intFromPtr(br.get_subscr_fn));
                        try a.testRR(.rax, .rax);
                        const ok_gs = try a.jccRel32Placeholder(.z);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_gs, a.buf.items.len);
                        a.patchRel32(done_get, a.buf.items.len);
                    } else {
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - 2));
                        try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.leaRbpDisp(.r9, stkDisp(off_stk_base, sp_len - 2));
                        try a.leaRbpDisp(.rax, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.storeMem64(.rsp, 0, .rax);
                        try a.callAbs(@intFromPtr(br.get_subscr_fn));
                        try a.testRR(.rax, .rax);
                        const ok_gs = try a.jccRel32Placeholder(.z);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_gs, a.buf.items.len);
                    }
                },
                .op_set_subscript, .op_set_subscript_list => {
                    const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                    const tgt_ty = st.stack[sp_len - 2];
                    const key_ty = st.stack[sp_len - 1];
                    const val_ty = st.stack[sp_len - 3];
                    if ((tgt_ty == .list or tgt_ty == .any_boxed) and (key_ty == .i64 or key_ty == .any_boxed) and (val_ty == .i64 or val_ty == .any_boxed)) {
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.cmpRImm32(.rcx, @intFromEnum(ValType.list));
                        const slow_lty = try a.jccRel32Placeholder(.nz);
                        try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.cmpRImm32(.rax, @intFromEnum(ValType.i64));
                        const slow_kty = try a.jccRel32Placeholder(.nz);
                        try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 2)); // *PyList
                        try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1)); // idx
                        try a.loadMem8Z(.rdx, .rcx, @offsetOf(PyList, "kind"));
                        try a.cmpRImm32(.rdx, @intFromEnum(value_mod.ListKind.packed_i64));
                        const slow_set = try a.jccRel32Placeholder(.nz);
                        try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 3) - 8);
                        try a.cmpRImm32(.r8, @intFromEnum(ValType.i64));
                        const slow_val = try a.jccRel32Placeholder(.nz);
                        try a.loadMem64(.rdx, .rcx, @offsetOf(PyList, "len"));
                        try a.cmpRR(.rax, .rdx);
                        const oob_set = try a.jccRel32Placeholder(.ae);
                        try a.loadMem64(.r8, .rbp, stkDisp(off_stk_base, sp_len - 3));
                        try a.loadMem64(.rdx, .rcx, @offsetOf(PyList, "data"));
                        try a.storeMemIdx64(.rdx, .rax, .r8);
                        const done_set = try a.jmpRel32Placeholder();
                        a.patchRel32(slow_lty, a.buf.items.len);
                        a.patchRel32(slow_kty, a.buf.items.len);
                        a.patchRel32(slow_set, a.buf.items.len);
                        a.patchRel32(slow_val, a.buf.items.len);
                        a.patchRel32(oob_set, a.buf.items.len);
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - 2));
                        try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.loadMem64(.r9, .rbp, stkDisp(off_stk_base, sp_len - 3));
                        try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, sp_len - 3) - 8);
                        try a.storeMem64(.rsp, 0, .rax);
                        try a.callAbs(@intFromPtr(br.set_subscr_fn));
                        try a.testRR(.rax, .rax);
                        const ok_ss = try a.jccRel32Placeholder(.z);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_ss, a.buf.items.len);
                        a.patchRel32(done_set, a.buf.items.len);
                    } else {
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - 2));
                        try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                        try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.loadMem64(.r9, .rbp, stkDisp(off_stk_base, sp_len - 3));
                        try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, sp_len - 3) - 8);
                        try a.storeMem64(.rsp, 0, .rax);
                        try a.callAbs(@intFromPtr(br.set_subscr_fn));
                        try a.testRR(.rax, .rax);
                        const ok_ss = try a.jccRel32Placeholder(.z);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_ss, a.buf.items.len);
                    }
                },
                .op_get_slice => {
                    try a.movRR(.rdi, .rbx);
                    try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - 4));
                    try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 4) - 8);
                    try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 3));
                    try a.loadMem8Z(.r8, .rbp, stkDisp(off_stk_base, sp_len - 3) - 8);
                    try a.loadMem64(.r9, .rbp, stkDisp(off_stk_base, sp_len - 2));
                    // 7th..11th args on stack
                    try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                    try a.storeMem64(.rsp, 0, .rax);
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.storeMem64(.rsp, 8, .rax);
                    try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.storeMem64(.rsp, 16, .rax);
                    try a.leaRbpDisp(.rax, stkDisp(off_stk_base, sp_len - 4));
                    try a.storeMem64(.rsp, 24, .rax);
                    try a.leaRbpDisp(.rax, stkDisp(off_stk_base, sp_len - 4) - 8);
                    try a.storeMem64(.rsp, 32, .rax);
                    try a.callAbs(@intFromPtr(br.get_slice_fn));
                },

                // ----- Attributes & Calls & Methods -----
                .op_get_attr, .op_get_attr_cached => {
                    const ic = &chunk.ic_entries.items[ins.arg];
                    const aname = chunk.names.items[ic.name_idx];
                    try a.movRR(.rdi, .rbx);
                    try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.movImmU64(.rcx, @intFromPtr(aname.ptr));
                    try a.movImm64(.r8, @intCast(aname.len));
                    try a.leaRbpDisp(.r9, stkDisp(off_stk_base, sp_len - 1));
                    try a.leaRbpDisp(.rax, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.storeMem64(.rsp, 0, .rax);
                    try a.callAbs(@intFromPtr(br.get_attr_fn));
                    try a.testRR(.rax, .rax);
                    const ok_ga = try a.jccRel32Placeholder(.z);
                    try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = try makeDeopt(self, chunk, ip, n_loc, st) });
                    a.patchRel32(ok_ga, a.buf.items.len);
                },
                .op_set_attr => {
                    const aname = chunk.names.items[ins.arg];
                    try a.movRR(.rdi, .rbx);
                    try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - 2));
                    try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 2) - 8);
                    try a.movImmU64(.rcx, @intFromPtr(aname.ptr));
                    try a.movImm64(.r8, @intCast(aname.len));
                    try a.loadMem64(.r9, .rbp, stkDisp(off_stk_base, sp_len - 1));
                    try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                    try a.storeMem64(.rsp, 0, .rax);
                    try a.callAbs(@intFromPtr(br.set_attr_fn));
                    try a.testRR(.rax, .rax);
                    const ok_sa = try a.jccRel32Placeholder(.z);
                    try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = try makeDeopt(self, chunk, ip, n_loc, st) });
                    a.patchRel32(ok_sa, a.buf.items.len);
                },
                .op_call => {
                    const argc = ins.arg;
                    if (argc > 16) return null;
                    const callee_pos = sp_len - argc - 1;

                    // Fast inline `len(list)` & `range(...)` (including arbitrary arg expressions)!
                    var handled_inline = false;
                    if (st.globals[callee_pos]) |cname| {
                        if (std.mem.eql(u8, cname, "len") and argc == 1 and st.stack[callee_pos + 1] == .list) {
                            const blen = resolve_global(ctx, "len");
                            if (blen != null and blen.? == .builtin) {
                                const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                                try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, callee_pos) - 8);
                                try a.cmpRImm32(.rcx, @intFromEnum(ValType.builtin));
                                try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                                try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos));
                                try a.movImmU64(.rcx, @intFromPtr(blen.?.builtin));
                                try a.cmpRR(.rax, .rcx);
                                try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                                try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, callee_pos + 1) - 8);
                                try a.cmpRImm32(.rcx, @intFromEnum(ValType.list));
                                try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                                try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, callee_pos + 1));
                                try a.loadMem64(.rax, .rcx, @offsetOf(PyList, "len"));
                                try a.storeMem64(.rbp, stkDisp(off_stk_base, callee_pos), .rax);
                                try a.movImm64(.rax, @intFromEnum(ValType.i64));
                                try a.storeMem64(.rbp, stkDisp(off_stk_base, callee_pos) - 8, .rax);
                                handled_inline = true;
                            }
                        } else if (std.mem.eql(u8, cname, "range") and argc >= 1 and argc <= 3 and ip + 1 < n_ins and chunk.code.items[ip + 1].op == .op_get_iter) {
                            // Unpack inline range `(cur, stop, step)` directly into next iter_slot!
                            const iter_slot = countIterDepth(st.stack[0..callee_pos]);
                            const brng = resolve_global(ctx, "range");
                            if (iter_slot < 8 and brng != null and brng.? == .builtin) {
                                const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                                try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, callee_pos) - 8);
                                try a.cmpRImm32(.rcx, @intFromEnum(ValType.builtin));
                                try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                                try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos));
                                try a.movImmU64(.rcx, @intFromPtr(brng.?.builtin));
                                try a.cmpRR(.rax, .rcx);
                                try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                                var rai: usize = 0;
                                while (rai < argc) : (rai += 1) {
                                    try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, callee_pos + 1 + rai) - 8);
                                    try a.cmpRImm32(.rcx, @intFromEnum(ValType.i64));
                                    try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.nz), .desc = ddesc });
                                }
                                if (argc == 1) {
                                    try a.movImm64(.rax, 0);
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 0), .rax);
                                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos + 1));
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 1), .rax);
                                    try a.movImm64(.rax, 1);
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 2), .rax);
                                } else if (argc == 2) {
                                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos + 1));
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 0), .rax);
                                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos + 2));
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 1), .rax);
                                    try a.movImm64(.rax, 1);
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 2), .rax);
                                } else {
                                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos + 1));
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 0), .rax);
                                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos + 2));
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 1), .rax);
                                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos + 3));
                                    try a.testRR(.rax, .rax);
                                    try deopt_fixups.append(self.allocator, .{ .pos = try a.jccRel32Placeholder(.z), .desc = ddesc });
                                    try a.storeMem64(.rbp, iterDisp(off_iter_base, iter_slot, 2), .rax);
                                }
                                try a.movImm64(.rax, @intCast(iter_slot));
                                try a.storeMem64(.rbp, stkDisp(off_stk_base, callee_pos), .rax);
                                try a.movImm64(.rax, @intFromEnum(ValType.range_iter));
                                try a.storeMem64(.rbp, stkDisp(off_stk_base, callee_pos) - 8, .rax);
                                handled_inline = true;
                            }
                        }
                    }

                    if (!handled_inline) {
                        const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);
                        // Pack args into off_cargs_raw (u64 stride=8) / off_cargs_ty (ValType stride=1)
                        var ai: usize = 0;
                        while (ai < argc) : (ai += 1) {
                            try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos + 1 + ai));
                            try a.storeMem64(.rbp, -off_cargs_raw + @as(i32, @intCast(ai)) * 8, .rax);
                            try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, callee_pos + 1 + ai) - 8);
                            try a.storeMem8(.rbp, -off_cargs_ty + @as(i32, @intCast(ai)), .rax);
                        }

                        // Fast native direct self-recursion when callee == `func`!
                        var fallback_patch: ?usize = null;
                        if (func) |f| {
                            try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, callee_pos) - 8);
                            try a.cmpRImm32(.rax, @intFromEnum(ValType.func));
                            const p_not_fn = try a.jccRel32Placeholder(.nz);
                            try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, callee_pos));
                            try a.movImmU64(.rcx, @intFromPtr(f));
                            try a.cmpRR(.rax, .rcx);
                            const p_not_self = try a.jccRel32Placeholder(.nz);

                            // Self-recursive native `CALL rel32(0)`!
                            try a.movRR(.rdi, .rbx);
                            try a.leaRbpDisp(.rsi, -off_cargs_raw);
                            try a.leaRbpDisp(.rdx, -off_cargs_ty);
                            try a.movImm64(.rcx, @intCast(argc));
                            try a.leaRbpDisp(.r8, stkDisp(off_stk_base, callee_pos));
                            try a.leaRbpDisp(.r9, stkDisp(off_stk_base, callee_pos) - 8);
                            try a.movRR(.rax, .r12);
                            try a.addRImm32(.rax, 1);
                            try a.storeMem64(.rsp, 0, .rax);
                            try a.callRel32(0);
                            const self_done = try a.jmpRel32Placeholder();
                            fallback_patch = self_done;
                            a.patchRel32(p_not_fn, a.buf.items.len);
                            a.patchRel32(p_not_self, a.buf.items.len);
                        }

                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, callee_pos));
                        try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, callee_pos) - 8);
                        try a.leaRbpDisp(.rcx, -off_cargs_raw);
                        try a.leaRbpDisp(.r8, -off_cargs_ty);
                        try a.movImm64(.r9, @intCast(argc));
                        try a.leaRbpDisp(.rax, stkDisp(off_stk_base, callee_pos));
                        try a.storeMem64(.rsp, 0, .rax);
                        try a.leaRbpDisp(.rax, stkDisp(off_stk_base, callee_pos) - 8);
                        try a.storeMem64(.rsp, 8, .rax);
                        try a.movRR(.rax, .r12);
                        try a.addRImm32(.rax, 1);
                        try a.storeMem64(.rsp, 16, .rax);
                        try a.callAbs(@intFromPtr(br.call_fn));
                        if (fallback_patch) |fp| a.patchRel32(fp, a.buf.items.len);

                        try a.testRR(.rax, .rax);
                        const ok_c = try a.jccRel32Placeholder(.z);
                        try a.cmpRImm32(.rax, 2);
                        const not_rec = try a.jccRel32Placeholder(.nz);
                        try passthrough_fixups.append(self.allocator, try a.jmpRel32Placeholder());
                        a.patchRel32(not_rec, a.buf.items.len);
                        try a.cmpRImm32(.rax, 3);
                        const not_err = try a.jccRel32Placeholder(.nz);
                        try passthrough_fixups.append(self.allocator, try a.jmpRel32Placeholder());
                        a.patchRel32(not_err, a.buf.items.len);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_c, a.buf.items.len);
                    }
                },
                .op_call_method => {
                    const argc = ins.arg & 0xFF;
                    const cache_idx = ins.arg >> 8;
                    const ic = &chunk.ic_entries.items[cache_idx];
                    const mname = chunk.names.items[ic.name_idx];
                    const recv_pos = sp_len - argc - 1;
                    const ddesc = try makeDeopt(self, chunk, ip, n_loc, st);

                    var handled_m = false;
                    if (st.stack[recv_pos] == .list and std.mem.eql(u8, mname, "append") and argc == 1) {
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, recv_pos));
                        try a.loadMem64(.rdx, .rbp, stkDisp(off_stk_base, recv_pos + 1));
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, recv_pos + 1) - 8);
                        try a.callAbs(@intFromPtr(br.list_append_fn));
                        try a.movImm64(.rax, 0);
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, recv_pos), .rax);
                        try a.movImm64(.rax, @intFromEnum(ValType.none));
                        try a.storeMem64(.rbp, stkDisp(off_stk_base, recv_pos) - 8, .rax);
                        handled_m = true;
                    } else if (st.stack[recv_pos] == .list and std.mem.eql(u8, mname, "pop") and argc <= 1) {
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, recv_pos));
                        try a.movImm64(.rdx, @intCast(argc));
                        if (argc == 1) {
                            try a.loadMem64(.rcx, .rbp, stkDisp(off_stk_base, recv_pos + 1));
                        } else {
                            try a.movImm64(.rcx, -1);
                        }
                        try a.leaRbpDisp(.r8, stkDisp(off_stk_base, recv_pos));
                        try a.leaRbpDisp(.r9, stkDisp(off_stk_base, recv_pos) - 8);
                        try a.callAbs(@intFromPtr(br.list_pop_fn));
                        try a.testRR(.rax, .rax);
                        const ok_mp = try a.jccRel32Placeholder(.z);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_mp, a.buf.items.len);
                        handled_m = true;
                    }

                    if (!handled_m) {
                        if (argc > 16) return null;
                        var ai: usize = 0;
                        while (ai < argc) : (ai += 1) {
                            try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, recv_pos + 1 + ai));
                            try a.storeMem64(.rbp, -off_cargs_raw + @as(i32, @intCast(ai)) * 8, .rax);
                            try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, recv_pos + 1 + ai) - 8);
                            try a.storeMem8(.rbp, -off_cargs_ty + @as(i32, @intCast(ai)), .rax);
                        }
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, recv_pos));
                        try a.loadMem8Z(.rdx, .rbp, stkDisp(off_stk_base, recv_pos) - 8);
                        try a.movImmU64(.rcx, @intFromPtr(mname.ptr));
                        try a.movImm64(.r8, @intCast(mname.len));
                        try a.leaRbpDisp(.r9, -off_cargs_raw);
                        try a.leaRbpDisp(.rax, -off_cargs_ty);
                        try a.storeMem64(.rsp, 0, .rax);
                        try a.movImm64(.rax, @intCast(argc));
                        try a.storeMem64(.rsp, 8, .rax);
                        try a.leaRbpDisp(.rax, stkDisp(off_stk_base, recv_pos));
                        try a.storeMem64(.rsp, 16, .rax);
                        try a.leaRbpDisp(.rax, stkDisp(off_stk_base, recv_pos) - 8);
                        try a.storeMem64(.rsp, 24, .rax);
                        try a.movRR(.rax, .r12);
                        try a.addRImm32(.rax, 1);
                        try a.storeMem64(.rsp, 32, .rax);
                        try a.callAbs(@intFromPtr(br.call_method_fn));
                        try a.testRR(.rax, .rax);
                        const ok_cm = try a.jccRel32Placeholder(.z);
                        try a.cmpRImm32(.rax, 2);
                        const not_rec_cm = try a.jccRel32Placeholder(.nz);
                        try passthrough_fixups.append(self.allocator, try a.jmpRel32Placeholder());
                        a.patchRel32(not_rec_cm, a.buf.items.len);
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = ddesc });
                        a.patchRel32(ok_cm, a.buf.items.len);
                    }
                },
                .op_build_list => {
                    const count = ins.arg;
                    if (count > 16) return null;
                    const base_pos = sp_len - count;
                    var ai: usize = 0;
                    while (ai < count) : (ai += 1) {
                        try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, base_pos + ai));
                        try a.storeMem64(.rbp, -off_cargs_raw + @as(i32, @intCast(ai)) * 8, .rax);
                        try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, base_pos + ai) - 8);
                        try a.storeMem8(.rbp, -off_cargs_ty + @as(i32, @intCast(ai)), .rax);
                    }
                    try a.movRR(.rdi, .rbx);
                    try a.leaRbpDisp(.rsi, -off_cargs_raw);
                    try a.leaRbpDisp(.rdx, -off_cargs_ty);
                    try a.movImm64(.rcx, @intCast(count));
                    try a.leaRbpDisp(.r8, stkDisp(off_stk_base, base_pos));
                    try a.leaRbpDisp(.r9, stkDisp(off_stk_base, base_pos) - 8);
                    try a.callAbs(@intFromPtr(br.build_list_fn));
                },
                .op_build_tuple => {
                    const count = ins.arg;
                    if (count > 16) return null;
                    const base_pos = sp_len - count;
                    var ai: usize = 0;
                    while (ai < count) : (ai += 1) {
                        try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, base_pos + ai));
                        try a.storeMem64(.rbp, -off_cargs_raw + @as(i32, @intCast(ai)) * 8, .rax);
                        try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, base_pos + ai) - 8);
                        try a.storeMem8(.rbp, -off_cargs_ty + @as(i32, @intCast(ai)), .rax);
                    }
                    try a.movRR(.rdi, .rbx);
                    try a.leaRbpDisp(.rsi, -off_cargs_raw);
                    try a.leaRbpDisp(.rdx, -off_cargs_ty);
                    try a.movImm64(.rcx, @intCast(count));
                    try a.leaRbpDisp(.r8, stkDisp(off_stk_base, base_pos));
                    try a.leaRbpDisp(.r9, stkDisp(off_stk_base, base_pos) - 8);
                    try a.callAbs(@intFromPtr(br.build_tuple_fn));
                },
                .op_list_append => {
                    const list_depth: usize = 3 + ins.arg;
                    if (sp_len < list_depth or st.stack[sp_len - list_depth] != .list) {
                        try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = try makeDeopt(self, chunk, ip, n_loc, st) });
                    } else {
                        try a.movRR(.rdi, .rbx);
                        try a.loadMem64(.rsi, .rbp, stkDisp(off_stk_base, sp_len - list_depth));
                        try a.loadMem64(.rdx, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.loadMem8Z(.rcx, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.callAbs(@intFromPtr(br.list_append_fn));
                    }
                },
                .op_return, .op_halt => {
                    if (sp_len > 0) {
                        try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1));
                        try a.storeMem64(.r13, 0, .rax);
                        try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, sp_len - 1) - 8);
                        try a.storeMem8(.r14, 0, .rax);
                    } else {
                        try a.movImm64(.rax, 0);
                        try a.storeMem64(.r13, 0, .rax);
                        try a.movImm64(.rax, @intFromEnum(ValType.none));
                        try a.storeMem8(.r14, 0, .rax);
                    }
                    try a.movImm64(.rax, 0);
                    try passthrough_fixups.append(self.allocator, try a.jmpRel32Placeholder());
                },
                else => {
                    try deopt_fixups.append(self.allocator, .{ .pos = try a.jmpRel32Placeholder(), .desc = try makeDeopt(self, chunk, ip, n_loc, st) });
                },
            }
        }

        // Epilogue (target `ip == n_ins`):
        ip_offsets[n_ins] = a.buf.items.len;
        try a.movImm64(.rax, 0);
        try a.storeMem64(.r13, 0, .rax);
        try a.movImm64(.rax, @intFromEnum(ValType.none));
        try a.storeMem8(.r14, 0, .rax);
        try a.movImm64(.rax, 0);
        const epilogue_exit_off = a.buf.items.len;
        for (passthrough_fixups.items) |pf| {
            a.patchRel32(pf, epilogue_exit_off);
        }
        try a.addRImm32(.rsp, frame_sub);
        try a.popR(.r15);
        try a.popR(.r14);
        try a.popR(.r13);
        try a.popR(.r12);
        try a.popR(.rbx);
        try a.popR(.rbp);
        try a.ret();

        // Patch forward jumps
        for (fixups.items) |fx| {
            a.patchRel32(fx.pos, ip_offsets[fx.target_ip]);
        }

        // Cold Out-of-Line Deopt Stubs
        for (deopt_fixups.items) |df| {
            a.patchRel32(df.pos, a.buf.items.len);
            const d = df.desc;
            var li: usize = 0;
            while (li < d.num_locals) : (li += 1) {
                try a.loadMem64(.rax, .rbp, localDisp(off_local_base, li));
                try a.storeMem64(.rbp, -off_deopt_loc + @as(i32, @intCast(li)) * 8, .rax);
                try a.loadMem8Z(.rax, .rbp, localDisp(off_local_base, li) - 8);
                try a.storeMem8(.rbp, -off_deopt_loc_ty + @as(i32, @intCast(li)), .rax);
            }
            var si: usize = 0;
            var iter_depth: usize = 0;
            while (si < d.stack_len) : (si += 1) {
                if (d.stack_types[si] == .range_iter or d.stack_types[si] == .list_iter) {
                    try a.leaRbpDisp(.rax, iterDisp(off_iter_base, iter_depth, 0));
                    try a.storeMem64(.rbp, -off_deopt_stk + @as(i32, @intCast(si)) * 8, .rax);
                    try a.movImm64(.rax, @intFromEnum(d.stack_types[si]));
                    try a.storeMem8(.rbp, -off_deopt_stk_ty + @as(i32, @intCast(si)), .rax);
                    iter_depth += 1;
                } else {
                    try a.loadMem64(.rax, .rbp, stkDisp(off_stk_base, si));
                    try a.storeMem64(.rbp, -off_deopt_stk + @as(i32, @intCast(si)) * 8, .rax);
                    try a.loadMem8Z(.rax, .rbp, stkDisp(off_stk_base, si) - 8);
                    try a.storeMem8(.rbp, -off_deopt_stk_ty + @as(i32, @intCast(si)), .rax);
                }
            }
            try a.movRR(.rdi, .rbx);
            try a.movImmU64(.rsi, @intFromPtr(d));
            try a.leaRbpDisp(.rdx, -off_deopt_loc);
            try a.leaRbpDisp(.rcx, -off_deopt_loc_ty);
            try a.leaRbpDisp(.r8, -off_deopt_stk);
            try a.leaRbpDisp(.r9, -off_deopt_stk_ty);
            try a.storeMem64(.rsp, 0, .r13);
            try a.storeMem64(.rsp, 8, .r14);
            try a.callAbs(@intFromPtr(br.deopt_resume_fn));
            try a.addRImm32(.rsp, frame_sub);
            try a.popR(.r15);
            try a.popR(.r14);
            try a.popR(.r13);
            try a.popR(.r12);
            try a.popR(.rbx);
            try a.popR(.rbp);
            try a.ret();
        }

        const exec_mem = try self.memory.allocateExecutable(a.buf.items.len);
        @memcpy(exec_mem, a.buf.items);
        return @ptrCast(exec_mem.ptr);
    }

    fn countIterDepth(types: []const ValType) usize {
        var c: usize = 0;
        for (types) |t| {
            if (t == .range_iter or t == .list_iter) c += 1;
        }
        return c;
    }

    pub fn valueToRawBits(v: Value) u64 {
        return switch (v) {
            .none => 0,
            .bool => |b| if (b) 1 else 0,
            .int => |i| @bitCast(i),
            .float => |f| @bitCast(f),
            .list => |l| @intFromPtr(l),
            .string => |s| @intFromPtr(s),
            .instance => |ins| @intFromPtr(ins),
            .function => |f| @intFromPtr(f),
            .builtin => |b| @intFromPtr(b),
            .module => |m| @intFromPtr(m),
            else => 0,
        };
    }

    fn emitFloatCmp(a: *Asm, op: Opcode, off_base: i32, sp_len: usize) !void {
        const disp_a = -(off_base + @as(i32, @intCast(sp_len - 2)) * 16);
        const disp_b = -(off_base + @as(i32, @intCast(sp_len - 1)) * 16);
        switch (op) {
            .op_lt, .op_lt_int => {
                // b > a
                try emitLoadAsF64(a, off_base, sp_len - 1, .xmm0);
                try emitLoadAsF64(a, off_base, sp_len - 2, .xmm1);
                try a.ucomisd(.xmm0, .xmm1);
                try a.setcc(.a, .rax);
            },
            .op_le, .op_le_int => {
                // b >= a
                try emitLoadAsF64(a, off_base, sp_len - 1, .xmm0);
                try emitLoadAsF64(a, off_base, sp_len - 2, .xmm1);
                try a.ucomisd(.xmm0, .xmm1);
                try a.setcc(.ae, .rax);
            },
            .op_gt, .op_gt_int => {
                try emitLoadAsF64(a, off_base, sp_len - 2, .xmm0);
                try emitLoadAsF64(a, off_base, sp_len - 1, .xmm1);
                try a.ucomisd(.xmm0, .xmm1);
                try a.setcc(.a, .rax);
            },
            .op_ge, .op_ge_int => {
                try emitLoadAsF64(a, off_base, sp_len - 2, .xmm0);
                try emitLoadAsF64(a, off_base, sp_len - 1, .xmm1);
                try a.ucomisd(.xmm0, .xmm1);
                try a.setcc(.ae, .rax);
            },
            .op_eq, .op_eq_int => {
                try emitLoadAsF64(a, off_base, sp_len - 2, .xmm0);
                try emitLoadAsF64(a, off_base, sp_len - 1, .xmm1);
                try a.ucomisd(.xmm0, .xmm1);
                // equal iff ZF=1 && PF=0
                const is_nan = try a.jccRel32Placeholder(.p);
                try a.setcc(.z, .rax);
                const done = try a.jmpRel32Placeholder();
                a.patchRel32(is_nan, a.buf.items.len);
                try a.movImm64(.rax, 0);
                a.patchRel32(done, a.buf.items.len);
            },
            else => {
                // != iff ZF=0 || PF=1
                try emitLoadAsF64(a, off_base, sp_len - 2, .xmm0);
                try emitLoadAsF64(a, off_base, sp_len - 1, .xmm1);
                try a.ucomisd(.xmm0, .xmm1);
                const is_nan = try a.jccRel32Placeholder(.p);
                try a.setcc(.nz, .rax);
                const done = try a.jmpRel32Placeholder();
                a.patchRel32(is_nan, a.buf.items.len);
                try a.movImm64(.rax, 1);
                a.patchRel32(done, a.buf.items.len);
            },
        }
        try a.storeMem64(.rbp, disp_a, .rax);
        try a.movImm64(.rax, @intFromEnum(ValType.bool));
        try a.storeMem64(.rbp, disp_a - 8, .rax);
        _ = disp_b;
    }

    fn emitLoadAsF64(a: *Asm, off_base: i32, idx: usize, dst: Xmm) !void {
        const disp = -(off_base + @as(i32, @intCast(idx)) * 16);
        try a.loadMem8Z(.rcx, .rbp, disp - 8);
        try a.cmpRImm32(.rcx, @intFromEnum(ValType.f64));
        const is_f64 = try a.jccRel32Placeholder(.z);
        try a.loadMem64(.rax, .rbp, disp);
        try a.cvtsi2sd(dst, .rax);
        const done = try a.jmpRel32Placeholder();
        a.patchRel32(is_f64, a.buf.items.len);
        try a.loadMem64(.rax, .rbp, disp);
        try a.movqXmmReg(dst, .rax);
        a.patchRel32(done, a.buf.items.len);
    }
};
