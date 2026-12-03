const std = @import("std");
const Allocator = std.mem.Allocator;
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const PyString = value_mod.PyString;
const PyList = value_mod.PyList;
const PyTuple = value_mod.PyTuple;
const PyDict = value_mod.PyDict;
const PySet = value_mod.PySet;
const PyRange = value_mod.PyRange;
const PyFunction = value_mod.PyFunction;
const PyInstance = value_mod.PyInstance;
const PyIterator = value_mod.PyIterator;
const DictEntry = value_mod.DictEntry;
const ast_mod = @import("ast.zig");
const CompareOp = ast_mod.CompareOp;
const BinaryOp = ast_mod.BinaryOp;
const bytecode_mod = @import("bytecode.zig");
const Opcode = bytecode_mod.Opcode;
const Instruction = bytecode_mod.Instruction;
const Chunk = bytecode_mod.Chunk;
const environment_mod = @import("environment.zig");
const Environment = environment_mod.Environment;
const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const jit_mod = @import("jit.zig");
const ValType = jit_mod.ValType;
const JitRawFnPtr = jit_mod.JitRawFnPtr;
const DeoptDesc = jit_mod.DeoptDesc;

pub const CallFrame = struct {
    chunk: *Chunk,
    ip: usize = 0,
    base_sp: usize = 0,
    env: ?*Environment = null,
    base_iter_top: usize = 0,
};

pub const BoxSlab = struct {
    items: [128]Value = undefined,
    len: usize = 0,
    next: ?*BoxSlab = null,
};

pub const MAX_RECURSION_DEPTH: usize = 1000;

pub const VM = struct {
    allocator: Allocator,
    interpreter: *Interpreter,
    stack: [32768]Value = undefined,
    sp: usize = 0,
    frames: [1056]CallFrame = undefined,
    frame_count: usize = 0,
    iter_pool: [256]PyIterator = undefined,
    iter_top: usize = 0,
    gc_ticks: u32 = 0,
    first_box_slab: ?*BoxSlab = null,
    cur_box_slab: ?*BoxSlab = null,
    last_jit_err: ?anyerror = null,

    pub fn init(allocator: Allocator, interpreter: *Interpreter) VM {
        return .{
            .allocator = allocator,
            .interpreter = interpreter,
            .sp = 0,
            .frame_count = 0,
            .iter_top = 0,
            .gc_ticks = 0,
            .first_box_slab = null,
            .cur_box_slab = null,
            .last_jit_err = null,
        };
    }

    pub fn jitBoxValue(self: *VM, v: Value) *const Value {
        if (self.cur_box_slab == null or self.cur_box_slab.?.len >= 128) {
            if (self.cur_box_slab != null and self.cur_box_slab.?.next != null) {
                self.cur_box_slab = self.cur_box_slab.?.next;
                self.cur_box_slab.?.len = 0;
            } else {
                const ns = self.allocator.create(BoxSlab) catch unreachable;
                ns.* = .{ .len = 0, .next = null };
                if (self.cur_box_slab) |cs| {
                    cs.next = ns;
                } else {
                    self.first_box_slab = ns;
                }
                self.cur_box_slab = ns;
            }
        }
        const slab = self.cur_box_slab.?;
        const ptr = &slab.items[slab.len];
        ptr.* = v;
        slab.len += 1;
        return ptr;
    }

    pub fn resetBoxSlabs(self: *VM) void {
        var s = self.first_box_slab;
        while (s) |slab| {
            slab.len = 0;
            s = slab.next;
        }
        self.cur_box_slab = self.first_box_slab;
    }

    pub inline fn markRoots(self: *VM, heap: *value_mod.GcHeap) void {
        for (self.stack[0..self.sp]) |v| value_mod.markValue(heap, v);
        var s = self.first_box_slab;
        while (s) |slab| {
            for (slab.items[0..slab.len]) |v| value_mod.markValue(heap, v);
            s = slab.next;
        }
        var ii: usize = 0;
        while (ii < self.iter_top) : (ii += 1) {
            switch (self.iter_pool[ii].kind) {
                .list => |l| heap.markObj(&l.list.gc),
                .dict => |d| heap.markObj(&d.dict.gc),
                .set => {},
                .tuple => {},
                .enumerate => |en| heap.markObj(&en.inner.gc),
                else => {},
            }
        }
    }

    pub inline fn push(self: *VM, val: Value) void {
        self.stack[self.sp] = val;
        self.sp += 1;
    }

    pub inline fn pop(self: *VM) Value {
        self.sp -= 1;
        return self.stack[self.sp];
    }

    pub inline fn peek(self: *VM) Value {
        return self.stack[self.sp - 1];
    }

    inline fn allocPooledIter(self: *VM, inner: PyIterator.Kind) !*PyIterator {
        if (self.iter_top < self.iter_pool.len) {
            const idx = self.iter_top;
            self.iter_top += 1;
            self.iter_pool[idx] = .{
                .gc = .{ .kind = .iterator, .immortal = true },
                .kind = inner,
            };
            return &self.iter_pool[idx];
        }
        return PyIterator.init(self.allocator, inner);
    }

    inline fn maybeReclaimTopIter(self: *VM, it: *PyIterator) void {
        if (self.iter_top > 0 and it == &self.iter_pool[self.iter_top - 1]) {
            self.iter_top -= 1;
        }
    }

    inline fn markStringSharedIfAliased(self: *VM, val: Value, base_sp: usize, num_locals: u32, target_slot: usize) void {
        if (val != .string) return;
        const ps = val.string;
        if (ps.shared) return;
        const limit = base_sp + num_locals;
        var idx = base_sp;
        while (idx < limit) : (idx += 1) {
            if (idx == base_sp + target_slot) continue;
            const slot_v = self.stack[idx];
            if (slot_v == .string and slot_v.string == ps) {
                ps.markShared();
                return;
            }
        }
    }

    pub fn installJitBridge(jit: *jit_mod.JitEngine) void {
        jit.bridge = .{
            .call_fn = &bridgeCallFn,
            .call_method_fn = &bridgeCallMethodFn,
            .load_global_fn = &bridgeLoadGlobalFn,
            .store_global_fn = &bridgeStoreGlobalFn,
            .build_list_fn = &bridgeBuildListFn,
            .build_tuple_fn = &bridgeBuildTupleFn,
            .list_repeat_fn = &bridgeListRepeatFn,
            .list_append_fn = &bridgeListAppendFn,
            .list_pop_fn = &bridgeListPopFn,
            .get_subscr_fn = &bridgeGetSubscrFn,
            .set_subscr_fn = &bridgeSetSubscrFn,
            .get_slice_fn = &bridgeGetSliceFn,
            .get_attr_fn = &bridgeGetAttrFn,
            .set_attr_fn = &bridgeSetAttrFn,
            .deopt_resume_fn = &bridgeDeoptResumeFn,
        };
    }

    fn resolveKwargs(func: *PyFunction, args: []const Value, kwargs: []const DictEntry, buf: *[32]Value) ![]const Value {
        if (func.kwonly_names.len > 0) return error.TypeError;
        if (func.param_names.len > 32) return error.TypeError;
        if (args.len > func.param_names.len) return error.TypeError;
        var filled: [32]bool = undefined;
        @memset(&filled, false);
        for (args, 0..) |a, i| {
            buf[i] = a;
            filled[i] = true;
        }
        for (kwargs) |kw| {
            if (kw.key != .string) return error.TypeError;
            const kname = kw.key.string.bytes;
            var found = false;
            for (func.param_names, 0..) |pn, pi| {
                if (std.mem.eql(u8, pn, kname)) {
                    if (filled[pi]) return error.TypeError;
                    buf[pi] = kw.val;
                    filled[pi] = true;
                    found = true;
                    break;
                }
            }
            if (!found) return error.TypeError;
        }
        for (0..func.param_names.len) |i| {
            if (!filled[i]) {
                buf[i] = if (i < func.defaults.len) func.defaults[i] else .none;
            }
        }
        return buf[0..func.param_names.len];
    }

    pub fn runFunction(self: *VM, func: *PyFunction, chunk: *Chunk, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
        if (self.frame_count >= MAX_RECURSION_DEPTH) return error.RecursionError;

        var kw_buf: [32]Value = undefined;
        const call_args: []const Value = if (kwargs.len > 0)
            try resolveKwargs(func, args, kwargs, &kw_buf)
        else
            args;

        // Try JIT invocation if compiled (universal honest bytecode-driven JIT)
        if (func.jit_entry) |entry| {
            return self.invokeJitEntry(entry, call_args);
        }
        func.call_count += 1;
        if ((func.call_count >= 3 or (chunk.has_loop and func.call_count >= 1)) and !func.jit_failed) {
            if (self.interpreter.jit.tryCompileFunction(func, chunk, call_args, &resolveGlobalCallback, self.interpreter)) {
                if (func.jit_entry) |entry| {
                    return self.invokeJitEntry(entry, call_args);
                }
            }
        }

        const prev_sp = self.sp;
        const prev_frames = self.frame_count;
        const prev_iter_top = self.iter_top;

        self.push(Value{ .function = func });
        const base_sp = self.sp;

        const bind_count = @min(call_args.len, func.param_names.len);
        for (0..bind_count) |i| {
            if (call_args[i] == .string) call_args[i].string.markShared();
            self.push(call_args[i]);
        }
        for (bind_count..func.param_names.len) |i| {
            const def_val = if (i < func.defaults.len) func.defaults[i] else .none;
            self.push(def_val);
        }

        while (self.sp < base_sp + chunk.num_locals) {
            self.push(.none);
        }

        self.frames[self.frame_count] = .{
            .chunk = chunk,
            .ip = 0,
            .base_sp = base_sp,
            .env = if (func.closure_env) |ce| @ptrCast(@alignCast(ce)) else self.interpreter.global_env,
            .base_iter_top = prev_iter_top,
        };
        self.frame_count += 1;

        const res = self.execute() catch |err| {
            self.sp = prev_sp;
            self.frame_count = prev_frames;
            self.iter_top = prev_iter_top;
            return err;
        };

        self.sp = prev_sp;
        self.frame_count = prev_frames;
        self.iter_top = prev_iter_top;
        return res;
    }

    pub fn runCompiledLoop(self: *VM, chunk: *Chunk, jit_entry: ?*const anyopaque, env: *Environment) anyerror!Value {
        if (jit_entry) |je| {
            return self.invokeJitEntry(je, &.{});
        }
        return self.runLoopChunk(chunk, env);
    }

    pub fn runLoopChunk(self: *VM, chunk: *Chunk, env: *Environment) anyerror!Value {
        if (self.frame_count >= MAX_RECURSION_DEPTH) return error.RecursionError;
        const prev_sp = self.sp;
        const prev_frames = self.frame_count;
        const prev_iter_top = self.iter_top;

        self.push(.none);
        const base_sp = self.sp;
        while (self.sp < base_sp + chunk.num_locals) self.push(.none);

        self.frames[self.frame_count] = .{
            .chunk = chunk,
            .ip = 0,
            .base_sp = base_sp,
            .env = env,
            .base_iter_top = prev_iter_top,
        };
        self.frame_count += 1;

        const res = self.execute() catch |err| {
            self.sp = prev_sp;
            self.frame_count = prev_frames;
            self.iter_top = prev_iter_top;
            return err;
        };

        self.sp = prev_sp;
        self.frame_count = prev_frames;
        self.iter_top = prev_iter_top;
        return res;
    }

    fn invokeJitEntry(self: *VM, entry: *const anyopaque, args: []const Value) anyerror!Value {
        const prev_box_slab = self.cur_box_slab;
        const prev_box_len: usize = if (prev_box_slab) |s| s.len else 0;
        defer {
            if (self.frame_count == 0) {
                self.resetBoxSlabs();
            } else if (prev_box_slab) |s| {
                s.len = prev_box_len;
                s.next = null;
                self.cur_box_slab = s;
            }
        }
        var raw_args: [16]u64 = undefined;
        var arg_tys: [16]ValType = undefined;
        const n = @min(args.len, 16);
        for (0..n) |i| {
            const p = self.valueToRaw(args[i]);
            raw_args[i] = p.bits;
            arg_tys[i] = p.ty;
        }
        var out_bits: u64 = 0;
        var out_ty: ValType = .none;
        const fn_ptr: JitRawFnPtr = @ptrCast(@alignCast(entry));
        self.last_jit_err = null;
        const rc = fn_ptr(@ptrCast(self), &raw_args, &arg_tys, n, &out_bits, &out_ty, @intCast(self.frame_count));
        if (rc == 0) return rawToValue(out_bits, out_ty);
        if (rc == 2) return error.RecursionError;
        if (rc == 3) return self.last_jit_err orelse error.RuntimeError;
        return error.RuntimeError;
    }

    pub inline fn valueToRaw(self: *VM, v: Value) struct { bits: u64, ty: ValType } {
        return switch (v) {
            .none => .{ .bits = 0, .ty = .none },
            .bool => |b| .{ .bits = if (b) 1 else 0, .ty = .bool },
            .int => |i| .{ .bits = @bitCast(i), .ty = .i64 },
            .float => |f| .{ .bits = @bitCast(f), .ty = .f64 },
            .list => |l| .{ .bits = @intFromPtr(l), .ty = .list },
            .string => |s| .{ .bits = @intFromPtr(s), .ty = .string },
            .instance => |ins| .{ .bits = @intFromPtr(ins), .ty = .instance },
            .function => |f| .{ .bits = @intFromPtr(f), .ty = .func },
            .builtin => |b| .{ .bits = @intFromPtr(b), .ty = .builtin },
            .module => |m| .{ .bits = @intFromPtr(m), .ty = .module },
            else => .{ .bits = @intFromPtr(self.jitBoxValue(v)), .ty = .any_boxed },
        };
    }

    pub inline fn rawToValue(bits: u64, ty: ValType) Value {
        return switch (ty) {
            .none, .unknown => .none,
            .bool => Value.makeBool(bits != 0),
            .i64 => Value.makeInt(@bitCast(bits)),
            .f64 => Value.makeFloat(@bitCast(bits)),
            .list => .{ .list = @ptrFromInt(bits) },
            .string => .{ .string = @ptrFromInt(bits) },
            .instance => .{ .instance = @ptrFromInt(bits) },
            .func => .{ .function = @ptrFromInt(bits) },
            .builtin => .{ .builtin = @ptrFromInt(bits) },
            .module => .{ .module = @ptrFromInt(bits) },
            .any_boxed => @as(*const Value, @ptrFromInt(bits)).*,
            else => .none,
        };
    }

    pub fn execute(self: *VM) anyerror!Value {
        const initial_frame_count = self.frame_count;
        if (initial_frame_count == 0) return .none;

        while (self.frame_count >= initial_frame_count) {
            var frame = &self.frames[self.frame_count - 1];
            if (frame.ip >= frame.chunk.code.items.len) {
                const ret_val = Value.none;
                self.iter_top = frame.base_iter_top;
                self.sp = if (frame.base_sp > 0) frame.base_sp - 1 else 0;
                self.frame_count -= 1;
                if (self.frame_count < initial_frame_count) return ret_val;
                self.push(ret_val);
                continue;
            }

            const inst = frame.chunk.code.items[frame.ip];
            frame.ip += 1;

            switch (inst.op) {
                .op_pop => _ = self.pop(),
                .op_dup => {
                    const top = self.peek();
                    if (top == .string) top.string.markShared();
                    self.push(top);
                },
                .op_dup2 => {
                    const a = self.stack[self.sp - 2];
                    const b = self.stack[self.sp - 1];
                    if (a == .string) a.string.markShared();
                    if (b == .string) b.string.markShared();
                    self.push(a);
                    self.push(b);
                },
                .op_swap => {
                    const top = self.stack[self.sp - 1];
                    self.stack[self.sp - 1] = self.stack[self.sp - 2];
                    self.stack[self.sp - 2] = top;
                },
                .op_rot_three => {
                    const top = self.stack[self.sp - 1];
                    const mid = self.stack[self.sp - 2];
                    const bot = self.stack[self.sp - 3];
                    self.stack[self.sp - 3] = top;
                    self.stack[self.sp - 2] = bot;
                    self.stack[self.sp - 1] = mid;
                },
                .op_none => self.push(.none),
                .op_true => self.push(Value.makeBool(true)),
                .op_false => self.push(Value.makeBool(false)),
                .op_const => self.push(frame.chunk.constants.items[inst.arg]),

                // Variables & Scopes
                .op_load_fast => self.push(self.stack[frame.base_sp + inst.arg]),
                .op_store_fast => {
                    const val = self.pop();
                    self.markStringSharedIfAliased(val, frame.base_sp, frame.chunk.num_locals, inst.arg);
                    self.stack[frame.base_sp + inst.arg] = val;
                },
                .op_load_global, .op_load_global_own => {
                    const mark_shared = (inst.op == .op_load_global);
                    const name_idx = inst.arg;
                    if (name_idx < 128) {
                        if (frame.chunk.global_cache[name_idx]) |cached_val| {
                            if (mark_shared and cached_val == .string) cached_val.string.markShared();
                            self.push(cached_val);
                            continue;
                        }
                    }
                    const name = frame.chunk.names.items[name_idx];
                    const env = frame.env orelse self.interpreter.global_env;
                    if (env.get(name)) |val| {
                        if (mark_shared and val == .string) val.string.markShared();
                        if (name_idx < 128) frame.chunk.global_cache[name_idx] = val;
                        self.push(val);
                    } else if (self.interpreter.builtins_env.get(name)) |bv| {
                        if (name_idx < 128) frame.chunk.global_cache[name_idx] = bv;
                        self.push(bv);
                    } else {
                        return error.NameError;
                    }
                },
                .op_store_global => {
                    const val = self.pop();
                    const name_idx = inst.arg;
                    if (name_idx < 128) frame.chunk.global_cache[name_idx] = null;
                    const name = frame.chunk.names.items[name_idx];
                    const env = frame.env orelse self.interpreter.global_env;
                    if (val == .string and !val.string.shared) {
                        for (self.stack[0..self.sp]) |sv| {
                            if (sv == .string and sv.string == val.string) {
                                val.string.markShared();
                                break;
                            }
                        }
                    }
                    try env.setOwn(name, val);
                },

                // Superinstructions: Fast Register Access (slots 0..3)
                .op_load_fast_0 => self.push(self.stack[frame.base_sp]),
                .op_load_fast_1 => self.push(self.stack[frame.base_sp + 1]),
                .op_load_fast_2 => self.push(self.stack[frame.base_sp + 2]),
                .op_load_fast_3 => self.push(self.stack[frame.base_sp + 3]),

                .op_store_fast_0 => {
                    const val = self.pop();
                    self.markStringSharedIfAliased(val, frame.base_sp, frame.chunk.num_locals, 0);
                    self.stack[frame.base_sp] = val;
                },
                .op_store_fast_1 => {
                    const val = self.pop();
                    self.markStringSharedIfAliased(val, frame.base_sp, frame.chunk.num_locals, 1);
                    self.stack[frame.base_sp + 1] = val;
                },
                .op_store_fast_2 => {
                    const val = self.pop();
                    self.markStringSharedIfAliased(val, frame.base_sp, frame.chunk.num_locals, 2);
                    self.stack[frame.base_sp + 2] = val;
                },
                .op_store_fast_3 => {
                    const val = self.pop();
                    self.markStringSharedIfAliased(val, frame.base_sp, frame.chunk.num_locals, 3);
                    self.stack[frame.base_sp + 3] = val;
                },

                // Binary Arithmetic (with overflow-safe BigInt promotion + O(1) string concat!)
                .op_add => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        const ov = @addWithOverflow(a.int, b.int);
                        if (ov[1] == 0) {
                            @branchHint(.likely);
                            frame.chunk.code.items[frame.ip - 1].op = .op_add_int;
                            self.push(Value.makeInt(ov[0]));
                        } else {
                            self.push(try value_mod.bigAdd(self.allocator, a, b));
                        }
                    } else if (a == .float and b == .float) {
                        frame.chunk.code.items[frame.ip - 1].op = .op_add_float;
                        self.push(Value.makeFloat(a.float + b.float));
                    } else if (a == .string and b == .string) {
                        const cat = try a.string.appendOrConcat(self.allocator, b.string.bytes);
                        self.push(Value{ .string = cat });
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .add, b));
                    }
                },
                .op_sub => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        const ov = @subWithOverflow(a.int, b.int);
                        if (ov[1] == 0) {
                            @branchHint(.likely);
                            frame.chunk.code.items[frame.ip - 1].op = .op_sub_int;
                            self.push(Value.makeInt(ov[0]));
                        } else {
                            self.push(try value_mod.bigSub(self.allocator, a, b));
                        }
                    } else if (a == .float and b == .float) {
                        frame.chunk.code.items[frame.ip - 1].op = .op_sub_float;
                        self.push(Value.makeFloat(a.float - b.float));
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .sub, b));
                    }
                },
                .op_mul => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        const ov = @mulWithOverflow(a.int, b.int);
                        if (ov[1] == 0) {
                            @branchHint(.likely);
                            frame.chunk.code.items[frame.ip - 1].op = .op_mul_int;
                            self.push(Value.makeInt(ov[0]));
                        } else {
                            self.push(try value_mod.bigMul(self.allocator, a, b));
                        }
                    } else if (a == .float and b == .float) {
                        frame.chunk.code.items[frame.ip - 1].op = .op_mul_float;
                        self.push(Value.makeFloat(a.float * b.float));
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .mul, b));
                    }
                },
                .op_div => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .float and b == .float) {
                        if (b.float == 0.0) return error.ZeroDivisionError;
                        frame.chunk.code.items[frame.ip - 1].op = .op_div_float;
                        self.push(Value.makeFloat(a.float / b.float));
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .div, b));
                    }
                },
                .op_floor_div => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        if (b.int == 0) return error.ZeroDivisionError;
                        if (!(a.int == std.math.minInt(i64) and b.int == -1)) {
                            frame.chunk.code.items[frame.ip - 1].op = .op_floor_div_int;
                            self.push(Value.makeInt(@divFloor(a.int, b.int)));
                        } else {
                            self.push(try value_mod.bigFloorDiv(self.allocator, a, b));
                        }
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .floor_div, b));
                    }
                },
                .op_mod => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        if (b.int == 0) return error.ZeroDivisionError;
                        frame.chunk.code.items[frame.ip - 1].op = .op_mod_int;
                        self.push(Value.makeInt(@mod(a.int, b.int)));
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .mod, b));
                    }
                },
                .op_pow => {
                    const b = self.pop();
                    const a = self.pop();
                    self.push(try self.interpreter.evalBinaryOp(a, .pow, b));
                },
                .op_bit_and => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeInt(a.int & b.int));
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .bit_and, b));
                    }
                },
                .op_bit_or => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeInt(a.int | b.int));
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .bit_or, b));
                    }
                },
                .op_bit_xor => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeInt(a.int ^ b.int));
                    } else {
                        self.push(try self.interpreter.evalBinaryOp(a, .bit_xor, b));
                    }
                },
                .op_lshift => {
                    const b = self.pop();
                    const a = self.pop();
                    self.push(try self.interpreter.evalBinaryOp(a, .lshift, b));
                },
                .op_rshift => {
                    const b = self.pop();
                    const a = self.pop();
                    self.push(try self.interpreter.evalBinaryOp(a, .rshift, b));
                },

                // Specialized Integer Arithmetic (Overflow-Safe -> PyBigInt)
                .op_add_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        const ov = @addWithOverflow(a.int, b.int);
                        if (ov[1] == 0) {
                            @branchHint(.likely);
                            self.push(Value.makeInt(ov[0]));
                        } else {
                            self.push(try value_mod.bigAdd(self.allocator, a, b));
                        }
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_add;
                        if (a == .string and b == .string) {
                            const cat = try a.string.appendOrConcat(self.allocator, b.string.bytes);
                            self.push(Value{ .string = cat });
                        } else {
                            self.push(try self.interpreter.evalBinaryOp(a, .add, b));
                        }
                    }
                },
                .op_sub_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        const ov = @subWithOverflow(a.int, b.int);
                        if (ov[1] == 0) {
                            @branchHint(.likely);
                            self.push(Value.makeInt(ov[0]));
                        } else {
                            self.push(try value_mod.bigSub(self.allocator, a, b));
                        }
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_sub;
                        self.push(try self.interpreter.evalBinaryOp(a, .sub, b));
                    }
                },
                .op_mul_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        const ov = @mulWithOverflow(a.int, b.int);
                        if (ov[1] == 0) {
                            @branchHint(.likely);
                            self.push(Value.makeInt(ov[0]));
                        } else {
                            self.push(try value_mod.bigMul(self.allocator, a, b));
                        }
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_mul;
                        self.push(try self.interpreter.evalBinaryOp(a, .mul, b));
                    }
                },
                .op_floor_div_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        if (b.int == 0) return error.ZeroDivisionError;
                        if (!(a.int == std.math.minInt(i64) and b.int == -1)) {
                            self.push(Value.makeInt(@divFloor(a.int, b.int)));
                        } else {
                            self.push(try value_mod.bigFloorDiv(self.allocator, a, b));
                        }
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_floor_div;
                        self.push(try self.interpreter.evalBinaryOp(a, .floor_div, b));
                    }
                },
                .op_mod_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        if (b.int == 0) return error.ZeroDivisionError;
                        self.push(Value.makeInt(@mod(a.int, b.int)));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_mod;
                        self.push(try self.interpreter.evalBinaryOp(a, .mod, b));
                    }
                },

                // Specialized Float Arithmetic
                .op_add_float => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .float and b == .float) {
                        self.push(Value.makeFloat(a.float + b.float));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_add;
                        self.push(try self.interpreter.evalBinaryOp(a, .add, b));
                    }
                },
                .op_sub_float => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .float and b == .float) {
                        self.push(Value.makeFloat(a.float - b.float));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_sub;
                        self.push(try self.interpreter.evalBinaryOp(a, .sub, b));
                    }
                },
                .op_mul_float => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .float and b == .float) {
                        self.push(Value.makeFloat(a.float * b.float));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_mul;
                        self.push(try self.interpreter.evalBinaryOp(a, .mul, b));
                    }
                },
                .op_div_float => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .float and b == .float) {
                        if (b.float == 0.0) return error.ZeroDivisionError;
                        self.push(Value.makeFloat(a.float / b.float));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_div;
                        self.push(try self.interpreter.evalBinaryOp(a, .div, b));
                    }
                },

                // Unary
                .op_neg => {
                    const val = self.pop();
                    if (val == .int) {
                        self.push(try value_mod.bigNeg(self.allocator, val));
                    } else if (val == .float) {
                        self.push(Value.makeFloat(-val.float));
                    } else {
                        self.push(try self.interpreter.evalUnaryOp(.minus, val));
                    }
                },
                .op_not => {
                    const val = self.pop();
                    self.push(Value.makeBool(!self.interpreter.valueIsTruthy(val)));
                },
                .op_invert => {
                    const val = self.pop();
                    if (val == .int) {
                        self.push(Value.makeInt(~val.int));
                    } else return error.TypeError;
                },

                // Generic Comparisons with Quickening
                .op_eq, .op_ne, .op_lt, .op_le, .op_gt, .op_ge => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        const res = switch (inst.op) {
                            .op_eq => blk: {
                                frame.chunk.code.items[frame.ip - 1].op = .op_eq_int;
                                break :blk a.int == b.int;
                            },
                            .op_ne => blk: {
                                frame.chunk.code.items[frame.ip - 1].op = .op_ne_int;
                                break :blk a.int != b.int;
                            },
                            .op_lt => blk: {
                                frame.chunk.code.items[frame.ip - 1].op = .op_lt_int;
                                break :blk a.int < b.int;
                            },
                            .op_le => blk: {
                                frame.chunk.code.items[frame.ip - 1].op = .op_le_int;
                                break :blk a.int <= b.int;
                            },
                            .op_gt => blk: {
                                frame.chunk.code.items[frame.ip - 1].op = .op_gt_int;
                                break :blk a.int > b.int;
                            },
                            .op_ge => blk: {
                                frame.chunk.code.items[frame.ip - 1].op = .op_ge_int;
                                break :blk a.int >= b.int;
                            },
                            else => unreachable,
                        };
                        self.push(Value.makeBool(res));
                    } else {
                        const cmp_op: CompareOp = switch (inst.op) {
                            .op_eq => .eq,
                            .op_ne => .ne,
                            .op_lt => .lt,
                            .op_le => .le,
                            .op_gt => .gt,
                            .op_ge => .ge,
                            else => unreachable,
                        };
                        self.push(Value.makeBool(self.interpreter.evalCompareOp(a, cmp_op, b)));
                    }
                },
                .op_lt_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeBool(a.int < b.int));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_lt;
                        self.push(Value.makeBool(self.interpreter.evalCompareOp(a, .lt, b)));
                    }
                },
                .op_le_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeBool(a.int <= b.int));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_le;
                        self.push(Value.makeBool(self.interpreter.evalCompareOp(a, .le, b)));
                    }
                },
                .op_gt_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeBool(a.int > b.int));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_gt;
                        self.push(Value.makeBool(self.interpreter.evalCompareOp(a, .gt, b)));
                    }
                },
                .op_ge_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeBool(a.int >= b.int));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_ge;
                        self.push(Value.makeBool(self.interpreter.evalCompareOp(a, .ge, b)));
                    }
                },
                .op_eq_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeBool(a.int == b.int));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_eq;
                        self.push(Value.makeBool(self.interpreter.evalCompareOp(a, .eq, b)));
                    }
                },
                .op_ne_int => {
                    const b = self.pop();
                    const a = self.pop();
                    if (a == .int and b == .int) {
                        self.push(Value.makeBool(a.int != b.int));
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_ne;
                        self.push(Value.makeBool(self.interpreter.evalCompareOp(a, .ne, b)));
                    }
                },
                .op_in => {
                    const container = self.pop();
                    const item = self.pop();
                    self.push(Value.makeBool(self.interpreter.evalCompareOp(item, .in, container)));
                },
                .op_not_in => {
                    const container = self.pop();
                    const item = self.pop();
                    self.push(Value.makeBool(self.interpreter.evalCompareOp(item, .not_in, container)));
                },
                .op_is => {
                    const b = self.pop();
                    const a = self.pop();
                    self.push(Value.makeBool(a.equals(b)));
                },
                .op_is_not => {
                    const b = self.pop();
                    const a = self.pop();
                    self.push(Value.makeBool(!a.equals(b)));
                },

                // Control Flow & Branching (with periodic GC safepoint on backward edges)
                .op_jump => {
                    if (inst.arg <= frame.ip) {
                        self.gc_ticks +%= 1;
                        if ((self.gc_ticks & 4095) == 0) value_mod.gcMaybeCollect();
                    }
                    frame.ip = inst.arg;
                },
                .op_jump_if_false => {
                    if (!self.interpreter.valueIsTruthy(self.peek())) frame.ip = inst.arg;
                },
                .op_pop_jump_if_false => {
                    const val = self.pop();
                    if (!self.interpreter.valueIsTruthy(val)) frame.ip = inst.arg;
                },
                .op_jump_if_true => {
                    if (self.interpreter.valueIsTruthy(self.peek())) frame.ip = inst.arg;
                },
                .op_pop_jump_if_true => {
                    const val = self.pop();
                    if (self.interpreter.valueIsTruthy(val)) frame.ip = inst.arg;
                },

                // Loops & Zero-Allocation Pooled Iteration
                .op_get_iter => {
                    const iterable = self.pop();
                    if (iterable == .iterator) {
                        self.push(iterable);
                        continue;
                    }
                    const iter_obj = switch (iterable) {
                        .range => |r| try self.allocPooledIter(.{ .range = .{ .current = r.start, .stop = r.stop, .step = r.step } }),
                        .list => |l| try self.allocPooledIter(.{ .list = .{ .list = l, .index = 0 } }),
                        .tuple => |t| try self.allocPooledIter(.{ .tuple = .{ .items = t.items, .index = 0 } }),
                        .dict => |d| try self.allocPooledIter(.{ .dict = .{ .dict = d, .index = 0 } }),
                        .set => |s| try self.allocPooledIter(.{ .set = .{ .entries = s.entries.items, .index = 0 } }),
                        .string => |s| try self.allocPooledIter(.{ .string = .{ .str = s.bytes, .index = 0 } }),
                        .bytes => |by| try self.allocPooledIter(.{ .bytes = .{ .data = by.bytes, .index = 0 } }),
                        .generator => |g| try self.allocPooledIter(.{ .generator = g }),
                        else => return error.TypeError,
                    };
                    self.push(Value{ .iterator = iter_obj });
                },
                .op_for_iter => {
                    const iter_val = self.peek();
                    if (iter_val != .iterator) return error.TypeError;
                    if (iter_val.iterator.kind == .range) {
                        frame.chunk.code.items[frame.ip - 1].op = .op_for_iter_range;
                        var r = &iter_val.iterator.kind.range;
                        if (r.step > 0) {
                            if (r.current < r.stop) {
                                const val = r.current;
                                r.current += r.step;
                                self.push(Value.makeInt(val));
                                continue;
                            }
                        } else if (r.step < 0) {
                            if (r.current > r.stop) {
                                const val = r.current;
                                r.current += r.step;
                                self.push(Value.makeInt(val));
                                continue;
                            }
                        }
                        const done_it = self.pop();
                        self.maybeReclaimTopIter(done_it.iterator);
                        frame.ip = inst.arg;
                    } else if (iter_val.iterator.next(self.allocator)) |item| {
                        self.push(item);
                    } else {
                        const done_it = self.pop();
                        self.maybeReclaimTopIter(done_it.iterator);
                        frame.ip = inst.arg;
                    }
                },
                .op_for_iter_range => {
                    const iter_val = self.peek();
                    if (iter_val == .iterator and iter_val.iterator.kind == .range) {
                        var r = &iter_val.iterator.kind.range;
                        if (r.step > 0) {
                            if (r.current < r.stop) {
                                const val = r.current;
                                r.current += r.step;
                                self.push(Value.makeInt(val));
                                continue;
                            }
                        } else if (r.step < 0) {
                            if (r.current > r.stop) {
                                const val = r.current;
                                r.current += r.step;
                                self.push(Value.makeInt(val));
                                continue;
                            }
                        }
                        const done_it = self.pop();
                        self.maybeReclaimTopIter(done_it.iterator);
                        frame.ip = inst.arg;
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_for_iter;
                        if (iter_val != .iterator) return error.TypeError;
                        if (iter_val.iterator.next(self.allocator)) |item| {
                            self.push(item);
                        } else {
                            const done_it = self.pop();
                            self.maybeReclaimTopIter(done_it.iterator);
                            frame.ip = inst.arg;
                        }
                    }
                },

                // Subscripts & Attributes
                .op_get_subscript => {
                    const key = self.pop();
                    const target = self.pop();
                    if (target == .list and key == .int) {
                        frame.chunk.code.items[frame.ip - 1].op = .op_get_subscript_list;
                        const len = target.list.len;
                        const raw = key.int;
                        const idx: usize = if (raw < 0) blk: {
                            const adj = @as(i64, @intCast(len)) + raw;
                            if (adj < 0) return error.IndexError;
                            break :blk @intCast(adj);
                        } else @intCast(raw);
                        if (idx >= len) return error.IndexError;
                        self.push(target.list.get(idx));
                    } else if (target == .tuple and key == .int) {
                        const len = target.tuple.items.len;
                        const raw = key.int;
                        const idx: usize = if (raw < 0) blk: {
                            const adj = @as(i64, @intCast(len)) + raw;
                            if (adj < 0) return error.IndexError;
                            break :blk @intCast(adj);
                        } else @intCast(raw);
                        if (idx >= len) return error.IndexError;
                        self.push(target.tuple.items[idx]);
                    } else if (target == .dict) {
                        self.push(target.dict.get(key) orelse return error.KeyError);
                    } else {
                        self.push(try self.interpreter.evalSubscriptValue(target, key));
                    }
                },
                .op_get_subscript_list => {
                    const key = self.pop();
                    const target = self.pop();
                    if (target == .list and key == .int) {
                        const raw = key.int;
                        const len = target.list.len;
                        if (raw >= 0 and @as(usize, @intCast(raw)) < len) {
                            self.push(target.list.get(@intCast(raw)));
                        } else {
                            const idx_i = if (raw < 0) @as(i64, @intCast(len)) + raw else raw;
                            if (idx_i < 0 or @as(usize, @intCast(idx_i)) >= len) return error.IndexError;
                            self.push(target.list.get(@intCast(idx_i)));
                        }
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_get_subscript;
                        self.push(try self.interpreter.evalSubscriptValue(target, key));
                    }
                },
                .op_set_subscript => {
                    const key = self.pop();
                    const target = self.pop();
                    const val = self.pop();
                    if (target == .list and key == .int) {
                        frame.chunk.code.items[frame.ip - 1].op = .op_set_subscript_list;
                        const len = target.list.len;
                        const raw = key.int;
                        const idx_i = if (raw < 0) @as(i64, @intCast(len)) + raw else raw;
                        if (idx_i < 0 or @as(usize, @intCast(idx_i)) >= len) return error.IndexError;
                        try target.list.set(self.allocator, @intCast(idx_i), val);
                    } else if (target == .dict) {
                        try target.dict.put(self.allocator, key, val);
                    } else {
                        try self.interpreter.assignSubscriptValue(target, key, val);
                    }
                },
                .op_set_subscript_list => {
                    const key = self.pop();
                    const target = self.pop();
                    const val = self.pop();
                    if (target == .list and key == .int) {
                        const raw = key.int;
                        const len = target.list.len;
                        if (raw >= 0 and @as(usize, @intCast(raw)) < len) {
                            try target.list.set(self.allocator, @intCast(raw), val);
                        } else {
                            const idx_i = if (raw < 0) @as(i64, @intCast(len)) + raw else raw;
                            if (idx_i < 0 or @as(usize, @intCast(idx_i)) >= len) return error.IndexError;
                            try target.list.set(self.allocator, @intCast(idx_i), val);
                        }
                    } else {
                        frame.chunk.code.items[frame.ip - 1].op = .op_set_subscript;
                        if (target == .dict) {
                            try target.dict.put(self.allocator, key, val);
                        } else {
                            try self.interpreter.assignSubscriptValue(target, key, val);
                        }
                    }
                },
                .op_del_subscript => {
                    const key = self.pop();
                    const target = self.pop();
                    try self.interpreter.deleteSubscriptValue(target, key);
                },
                .op_get_slice => {
                    const step = self.pop();
                    const upper = self.pop();
                    const lower = self.pop();
                    const target = self.pop();
                    self.push(try self.interpreter.evalSliceValues(target, lower, upper, step));
                },
                .op_set_slice => {
                    const step = self.pop();
                    const upper = self.pop();
                    const lower = self.pop();
                    const target = self.pop();
                    const val = self.pop();
                    try self.interpreter.assignSliceValues(target, lower, upper, step, val);
                },
                .op_get_attr => {
                    const target = self.pop();
                    const cache_idx = inst.arg;
                    const cache = &frame.chunk.ic_entries.items[cache_idx];
                    const name = frame.chunk.names.items[cache.name_idx];
                    if (target == .instance) {
                        var slot_found: ?u16 = null;
                        var i: u8 = 0;
                        while (i < target.instance.inline_count) : (i += 1) {
                            if (target.instance.inline_slots[i].name.ptr == name.ptr or std.mem.eql(u8, target.instance.inline_slots[i].name, name)) {
                                slot_found = i;
                                break;
                            }
                        }
                        if (slot_found) |s| {
                            cache.cached_class = @ptrCast(target.instance.class);
                            cache.slot_index = s;
                            frame.chunk.code.items[frame.ip - 1].op = .op_get_attr_cached;
                            self.push(target.instance.inline_slots[s].val);
                            continue;
                        }
                    }
                    self.push(try self.interpreter.evalAttribute(target, name));
                },
                .op_get_attr_cached => {
                    const target = self.pop();
                    const cache = &frame.chunk.ic_entries.items[inst.arg];
                    if (target == .instance and @as(?*anyopaque, @ptrCast(target.instance.class)) == cache.cached_class) {
                        const slot = cache.slot_index;
                        if (slot < target.instance.inline_count) {
                            self.push(target.instance.inline_slots[slot].val);
                            continue;
                        }
                    }
                    frame.chunk.code.items[frame.ip - 1].op = .op_get_attr;
                    const name = frame.chunk.names.items[cache.name_idx];
                    self.push(try self.interpreter.evalAttribute(target, name));
                },
                .op_set_attr => {
                    const val = self.pop();
                    const target = self.pop();
                    const name = frame.chunk.names.items[inst.arg];
                    if (target == .instance) {
                        try target.instance.setAttr(self.allocator, name, val);
                    } else {
                        return error.AttributeError;
                    }
                },
                .op_call_method => {
                    const argc: usize = inst.arg & 0xFF;
                    const cache_idx: usize = inst.arg >> 8;
                    const ic = &frame.chunk.ic_entries.items[cache_idx];
                    const name = frame.chunk.names.items[ic.name_idx];
                    const recv = self.stack[self.sp - argc - 1];
                    const args = self.stack[self.sp - argc .. self.sp];

                    // Zero-allocation fast paths for hot methods (list.append/pop, instance method)!
                    if (recv == .list) {
                        if (std.mem.eql(u8, name, "append") and argc == 1) {
                            try recv.list.append(self.allocator, args[0]);
                            self.sp -= 2;
                            self.push(.none);
                            continue;
                        } else if (std.mem.eql(u8, name, "pop") and argc <= 1) {
                            if (recv.list.len == 0) return error.IndexError;
                            const idx: usize = if (argc == 0) recv.list.len - 1 else blk: {
                                const raw = args[0].asIntLike() orelse return error.TypeError;
                                const adj = if (raw < 0) @as(i64, @intCast(recv.list.len)) + raw else raw;
                                if (adj < 0 or @as(usize, @intCast(adj)) >= recv.list.len) return error.IndexError;
                                break :blk @intCast(adj);
                            };
                            const pv = try recv.list.popAt(self.allocator, idx);
                            self.sp -= (argc + 1);
                            self.push(pv);
                            continue;
                        }
                    } else if (recv == .instance) {
                        if (recv.instance.class.lookup(name)) |mval| {
                            if (mval == .function and mval.function.chunk != null and mval.function.vararg == null and mval.function.kwarg == null) {
                                const fn_obj = mval.function;
                                const mchunk: *Chunk = @ptrCast(@alignCast(fn_obj.chunk.?));
                                if (self.frame_count >= MAX_RECURSION_DEPTH) return error.RecursionError;
                                // Stack currently holds [recv, arg0, ..., argN-1] -> that's exact self+args!
                                const base_sp = self.sp - (argc + 1);
                                const total_args = argc + 1;
                                var pi: usize = total_args;
                                while (pi < fn_obj.param_names.len) : (pi += 1) {
                                    const dv = if (pi < fn_obj.defaults.len) fn_obj.defaults[pi] else .none;
                                    self.push(dv);
                                }
                                while (self.sp < base_sp + mchunk.num_locals) self.push(.none);
                                // Reserve callee slot at base_sp-1? Notice runFunction uses base_sp-1 on op_return!
                                // So shift? No: push dummy callee or simply set a `pop_cnt`? Wait: op_return pops `ret`, sets `self.sp = frame.base_sp - 1`!
                                // Check: `frame.base_sp` in op_call had callee at `base_sp - 1`, so returning popped `callee + args`!
                                // With `recv` AT `base_sp`: setting `self.stack[base_sp ..]` directly only differs by 1 slot IF `base_sp == 0`! Wait: `self.sp = base_sp` on return leaves `self.sp = recv_slot`, then `self.push(ret)` puts `ret` RIGHT where `recv` was!!
                                // Let's keep invariant: `self.sp = frame.base_sp - 1` on `op_return`, so shift [recv, args] up 1 or push sentinel? Shifting `total_args <= 8` by 1 or placing `.none` before? Shifting small args up by 1 is 3 cycles and keeps `op_return` 100% uniform!
                                var si: usize = self.sp;
                                self.sp += 1;
                                while (si > base_sp) : (si -= 1) {
                                    self.stack[si] = self.stack[si - 1];
                                }
                                self.stack[base_sp] = .{ .function = fn_obj };
                                self.frames[self.frame_count] = .{
                                    .chunk = mchunk,
                                    .ip = 0,
                                    .base_sp = base_sp + 1,
                                    .env = if (fn_obj.closure_env) |ce| @ptrCast(@alignCast(ce)) else self.interpreter.global_env,
                                    .base_iter_top = self.iter_top,
                                };
                                self.frame_count += 1;
                                continue;
                            }
                        }
                    }

                    // Fallback: invoke bound attribute directly via interpreter without leaving dead allocations around
                    const bound = try self.interpreter.evalAttribute(recv, name);
                    const result = try self.interpreter.callValue(bound, args, &[_]DictEntry{});
                    self.sp -= (argc + 1);
                    self.push(result);
                },

                // Collections
                .op_build_list => {
                    const count = inst.arg;
                    const list = try PyList.init(self.allocator);
                    const start_idx = self.sp - count;
                    for (self.stack[start_idx..self.sp]) |it| {
                        try list.append(self.allocator, it);
                    }
                    self.sp = start_idx;
                    self.push(Value{ .list = list });
                },
                .op_build_tuple => {
                    const count = inst.arg;
                    const start_idx = self.sp - count;
                    for (self.stack[start_idx..self.sp]) |it| {
                        if (it == .string) it.string.markShared();
                    }
                    const tup = try PyTuple.initDupe(self.allocator, self.stack[start_idx..self.sp]);
                    self.sp = start_idx;
                    self.push(Value{ .tuple = tup });
                },
                .op_build_dict => {
                    const count = inst.arg;
                    const dict = try PyDict.init(self.allocator);
                    const start_idx = self.sp - count * 2;
                    var di: usize = 0;
                    while (di < count) : (di += 1) {
                        const k = self.stack[start_idx + di * 2];
                        const v = self.stack[start_idx + di * 2 + 1];
                        try dict.put(self.allocator, k, v);
                    }
                    self.sp = start_idx;
                    self.push(Value{ .dict = dict });
                },
                .op_build_set => {
                    const count = inst.arg;
                    const set = try PySet.init(self.allocator);
                    const start_idx = self.sp - count;
                    for (self.stack[start_idx..self.sp]) |it| {
                        try set.add(self.allocator, it);
                    }
                    self.sp = start_idx;
                    self.push(Value{ .set = set });
                },
                .op_list_append => {
                    const val = self.pop();
                    if (self.sp < 2 + inst.arg) return error.RuntimeError;
                    const list_val = self.stack[self.sp - 2 - inst.arg];
                    if (list_val != .list) return error.TypeError;
                    try list_val.list.append(self.allocator, val);
                },
                .op_unpack_tuple => {
                    const count = inst.arg;
                    const tup_val = self.pop();
                    switch (tup_val) {
                        .tuple => |t| {
                            if (t.items.len != count) return error.ValueError;
                            var ui: usize = count;
                            while (ui > 0) {
                                ui -= 1;
                                if (t.items[ui] == .string) t.items[ui].string.markShared();
                                self.push(t.items[ui]);
                            }
                        },
                        .list => |l| {
                            if (l.len != count) return error.ValueError;
                            var ui: usize = count;
                            while (ui > 0) {
                                ui -= 1;
                                const v = l.get(ui);
                                if (v == .string) v.string.markShared();
                                self.push(v);
                            }
                        },
                        else => return error.TypeError,
                    }
                },

                // Functions & Execution
                .op_call => {
                    const argc = inst.arg;
                    const callee = self.stack[self.sp - argc - 1];
                    const args = self.stack[self.sp - argc .. self.sp];

                    if (callee == .function) {
                        const fn_obj = callee.function;
                        if (fn_obj.jit_entry) |entry| {
                            const res = try self.invokeJitEntry(entry, args);
                            self.sp -= (argc + 1);
                            self.push(res);
                            continue;
                        }
                        if (fn_obj.chunk) |chunk_opaque| {
                            const chunk: *Chunk = @ptrCast(@alignCast(chunk_opaque));
                            fn_obj.call_count += 1;
                            if ((fn_obj.call_count >= 3 or (chunk.has_loop and fn_obj.call_count >= 1)) and !fn_obj.jit_failed) {
                                if (self.interpreter.jit.tryCompileFunction(fn_obj, chunk, args, &resolveGlobalCallback, self.interpreter)) {
                                    if (fn_obj.jit_entry) |entry| {
                                        const res = try self.invokeJitEntry(entry, args);
                                        self.sp -= (argc + 1);
                                        self.push(res);
                                        continue;
                                    }
                                }
                            }
                            if (self.frame_count >= MAX_RECURSION_DEPTH) return error.RecursionError;
                            const base_sp = self.sp - argc;
                            var param_idx: usize = argc;
                            while (param_idx < fn_obj.param_names.len) : (param_idx += 1) {
                                const def_val = if (param_idx < fn_obj.defaults.len) fn_obj.defaults[param_idx] else .none;
                                self.push(def_val);
                            }
                            while (self.sp < base_sp + chunk.num_locals) self.push(.none);
                            self.frames[self.frame_count] = .{
                                .chunk = chunk,
                                .ip = 0,
                                .base_sp = base_sp,
                                .env = if (fn_obj.closure_env) |ce| @ptrCast(@alignCast(ce)) else self.interpreter.global_env,
                                .base_iter_top = self.iter_top,
                            };
                            self.frame_count += 1;
                            continue;
                        }
                    }

                    for (args) |a| {
                        if (a == .string) a.string.markShared();
                    }
                    const result = try self.interpreter.callValue(callee, args, &[_]DictEntry{});
                    self.sp -= (argc + 1);
                    self.push(result);
                },
                .op_return => {
                    const ret_val = self.pop();
                    if (ret_val == .string) ret_val.string.markShared();
                    self.iter_top = frame.base_iter_top;
                    self.sp = if (frame.base_sp > 0) frame.base_sp - 1 else 0;
                    self.frame_count -= 1;
                    if (self.frame_count < initial_frame_count) {
                        return ret_val;
                    }
                    self.push(ret_val);
                },
                .op_format_value => {
                    const val = self.pop();
                    const str_bytes = try val.str(self.allocator);
                    const py_s = try PyString.initOwned(self.allocator, try self.allocator.dupe(u8, str_bytes), str_bytes.len);
                    self.push(Value{ .string = py_s });
                },
                .op_format_value_spec => {
                    const spec_val = frame.chunk.constants.items[inst.arg];
                    const val = self.pop();
                    const spec = if (spec_val == .string) spec_val.string.bytes else "";
                    const str_bytes = try self.interpreter.formatValueWithSpec(val, spec);
                    const py_s = try PyString.initOwned(self.allocator, try self.allocator.dupe(u8, str_bytes), str_bytes.len);
                    self.push(Value{ .string = py_s });
                },
                .op_build_string => {
                    const count = inst.arg;
                    const start_idx = self.sp - count;
                    var total_len: usize = 0;
                    for (self.stack[start_idx..self.sp]) |sv| {
                        if (sv == .string) total_len += sv.string.bytes.len;
                    }
                    const out = try self.allocator.alloc(u8, @max(total_len, 16));
                    var pos: usize = 0;
                    for (self.stack[start_idx..self.sp]) |sv| {
                        if (sv == .string) {
                            @memcpy(out[pos .. pos + sv.string.bytes.len], sv.string.bytes);
                            pos += sv.string.bytes.len;
                        }
                    }
                    self.sp = start_idx;
                    const py_s = try PyString.initOwned(self.allocator, out, total_len);
                    self.push(Value{ .string = py_s });
                },
                .op_halt => {
                    self.iter_top = frame.base_iter_top;
                    self.frame_count -= 1;
                    return if (self.sp > frame.base_sp) self.pop() else .none;
                },
            }
        }

        return .none;
    }

    // =========================================================================
    // JIT Runtime Bridge C-ABI Callbacks
    // =========================================================================

    fn resolveGlobalCallback(ctx: *anyopaque, name: []const u8) ?Value {
        const interp: *Interpreter = @ptrCast(@alignCast(ctx));
        return interp.global_env.get(name) orelse interp.builtins_env.get(name);
    }

    fn bridgeCallFn(
        vm_ptr: *anyopaque,
        callee_bits: u64,
        callee_ty: ValType,
        raw_args: [*]const u64,
        arg_tys: [*]const ValType,
        argc: usize,
        out_bits: *u64,
        out_ty: *ValType,
        depth: u32,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        if (depth >= MAX_RECURSION_DEPTH) return 2;

        if (callee_ty == .func) {
            const fn_obj: *PyFunction = @ptrFromInt(callee_bits);
            if (fn_obj.jit_entry) |entry| {
                const fn_ptr: JitRawFnPtr = @ptrCast(@alignCast(entry));
                return fn_ptr(vm_ptr, raw_args, arg_tys, argc, out_bits, out_ty, depth);
            }
            if (fn_obj.chunk) |chunk_opaque| {
                const chunk: *Chunk = @ptrCast(@alignCast(chunk_opaque));
                var tmp_args: [16]Value = undefined;
                for (0..argc) |i| tmp_args[i] = rawToValue(raw_args[i], arg_tys[i]);
                const saved_fc = self.frame_count;
                self.frame_count = depth;
                const rv = self.runFunction(fn_obj, chunk, tmp_args[0..argc], &.{}) catch |err| {
                    self.frame_count = saved_fc;
                    self.last_jit_err = err;
                    return if (err == error.RecursionError) 2 else 3;
                };
                self.frame_count = saved_fc;
                const p = self.valueToRaw(rv);
                out_bits.* = p.bits;
                out_ty.* = p.ty;
                value_mod.gcMaybeCollect();
                return 0;
            }
        }

        const callee_val = rawToValue(callee_bits, callee_ty);
        var tmp_args: [16]Value = undefined;
        for (0..argc) |i| tmp_args[i] = rawToValue(raw_args[i], arg_tys[i]);
        const rv = self.interpreter.callValue(callee_val, tmp_args[0..argc], &.{}) catch |err| {
            self.last_jit_err = err;
            return if (err == error.RecursionError) 2 else 3;
        };
        const p = self.valueToRaw(rv);
        out_bits.* = p.bits;
        out_ty.* = p.ty;
        value_mod.gcMaybeCollect();
        return 0;
    }

    fn bridgeCallMethodFn(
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
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        if (depth >= MAX_RECURSION_DEPTH) return 2;
        const name = name_ptr[0..name_len];
        const recv = rawToValue(recv_bits, recv_ty);
        if (recv == .instance) {
            if (recv.instance.class.lookup(name)) |mval| {
                if (mval == .function) {
                    var mraw: [16]u64 = undefined;
                    var mty: [16]ValType = undefined;
                    mraw[0] = recv_bits;
                    mty[0] = .instance;
                    for (0..argc) |i| {
                        mraw[i + 1] = raw_args[i];
                        mty[i + 1] = arg_tys[i];
                    }
                    return bridgeCallFn(vm_ptr, @intFromPtr(mval.function), .func, &mraw, &mty, argc + 1, out_bits, out_ty, depth);
                }
            }
        }
        var tmp_args: [16]Value = undefined;
        for (0..argc) |i| tmp_args[i] = rawToValue(raw_args[i], arg_tys[i]);
        const bound = self.interpreter.evalAttribute(recv, name) catch |err| {
            self.last_jit_err = err;
            return 3;
        };
        const rv = self.interpreter.callValue(bound, tmp_args[0..argc], &.{}) catch |err| {
            self.last_jit_err = err;
            return if (err == error.RecursionError) 2 else 3;
        };
        const p = self.valueToRaw(rv);
        out_bits.* = p.bits;
        out_ty.* = p.ty;
        return 0;
    }

    fn bridgeLoadGlobalFn(
        vm_ptr: *anyopaque,
        chunk_ptr: *Chunk,
        name_idx: usize,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        if (name_idx < 128) {
            if (chunk_ptr.global_cache[name_idx]) |cv| {
                const p = self.valueToRaw(cv);
                out_bits.* = p.bits;
                out_ty.* = p.ty;
                return 0;
            }
        }
        const name = chunk_ptr.names.items[name_idx];
        const env = self.interpreter.global_env;
        if (env.get(name) orelse self.interpreter.builtins_env.get(name)) |v| {
            if (name_idx < 128) chunk_ptr.global_cache[name_idx] = v;
            const p = self.valueToRaw(v);
            out_bits.* = p.bits;
            out_ty.* = p.ty;
            return 0;
        }
        self.last_jit_err = error.NameError;
        return 1;
    }

    fn bridgeStoreGlobalFn(
        vm_ptr: *anyopaque,
        chunk_ptr: *Chunk,
        name_idx: usize,
        val_bits: u64,
        val_ty: ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        if (name_idx < 128) chunk_ptr.global_cache[name_idx] = null;
        const name = chunk_ptr.names.items[name_idx];
        const v = rawToValue(val_bits, val_ty);
        self.interpreter.global_env.set(name, v) catch |err| {
            self.last_jit_err = err;
            return 1;
        };
        return 0;
    }

    fn bridgeBuildListFn(
        vm_ptr: *anyopaque,
        raw_args: [*]const u64,
        arg_tys: [*]const ValType,
        count: usize,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const list = PyList.init(self.allocator) catch return 1;
        for (0..count) |i| {
            list.append(self.allocator, rawToValue(raw_args[i], arg_tys[i])) catch return 1;
        }
        out_bits.* = @intFromPtr(list);
        out_ty.* = .list;
        value_mod.gcMaybeCollect();
        return 0;
    }

    fn bridgeBuildTupleFn(
        vm_ptr: *anyopaque,
        raw_args: [*]const u64,
        arg_tys: [*]const ValType,
        count: usize,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const items = self.allocator.alloc(Value, count) catch return 1;
        for (0..count) |i| items[i] = rawToValue(raw_args[i], arg_tys[i]);
        const tup = PyTuple.create(self.allocator, items) catch return 1;
        const p = self.valueToRaw(Value{ .tuple = tup });
        out_bits.* = p.bits;
        out_ty.* = p.ty;
        value_mod.gcMaybeCollect();
        return 0;
    }

    fn bridgeListRepeatFn(
        vm_ptr: *anyopaque,
        elem_bits: u64,
        elem_ty: ValType,
        count: i64,
        out_bits: *u64,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const src_val = rawToValue(elem_bits, elem_ty);
        if (src_val == .list) {
            const src_l = src_val.list;
            const rep_cnt: usize = if (count > 0) @intCast(count) else 0;
            if (src_l.len == 1) {
                const nl = PyList.makeRepeated(self.allocator, src_l.get(0), rep_cnt) catch return 1;
                out_bits.* = @intFromPtr(nl);
                return 0;
            }
            const nl = PyList.init(self.allocator) catch return 1;
            var r: usize = 0;
            while (r < rep_cnt) : (r += 1) {
                nl.extendSlice(self.allocator, src_l) catch return 1;
            }
            out_bits.* = @intFromPtr(nl);
            return 0;
        }
        return 1;
    }

    fn bridgeListAppendFn(
        vm_ptr: *anyopaque,
        list_ptr: *PyList,
        val_bits: u64,
        val_ty: ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        list_ptr.append(self.allocator, rawToValue(val_bits, val_ty)) catch return 1;
        return 0;
    }

    fn bridgeListPopFn(
        vm_ptr: *anyopaque,
        list_ptr: *PyList,
        argc: usize,
        idx_i64: i64,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        if (list_ptr.len == 0) return 1;
        const idx: usize = if (argc == 0) list_ptr.len - 1 else blk: {
            const adj = if (idx_i64 < 0) @as(i64, @intCast(list_ptr.len)) + idx_i64 else idx_i64;
            if (adj < 0 or @as(usize, @intCast(adj)) >= list_ptr.len) return 1;
            break :blk @intCast(adj);
        };
        const pv = list_ptr.popAt(self.allocator, idx) catch return 1;
        const p = self.valueToRaw(pv);
        out_bits.* = p.bits;
        out_ty.* = p.ty;
        return 0;
    }

    fn bridgeGetSubscrFn(
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        key_bits: u64,
        key_ty: ValType,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const target = rawToValue(target_bits, target_ty);
        const key = rawToValue(key_bits, key_ty);
        if (target == .list and key == .int) {
            const len = target.list.len;
            const raw = key.int;
            const adj = if (raw < 0) @as(i64, @intCast(len)) + raw else raw;
            if (adj < 0 or @as(usize, @intCast(adj)) >= len) return 1;
            const p = self.valueToRaw(target.list.get(@intCast(adj)));
            out_bits.* = p.bits;
            out_ty.* = p.ty;
            return 0;
        }
        const v = self.interpreter.evalSubscriptValue(target, key) catch return 1;
        const p = self.valueToRaw(v);
        out_bits.* = p.bits;
        out_ty.* = p.ty;
        return 0;
    }

    fn bridgeSetSubscrFn(
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        key_bits: u64,
        key_ty: ValType,
        val_bits: u64,
        val_ty: ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const target = rawToValue(target_bits, target_ty);
        const key = rawToValue(key_bits, key_ty);
        const val = rawToValue(val_bits, val_ty);
        if (target == .list and key == .int) {
            const len = target.list.len;
            const raw = key.int;
            const adj = if (raw < 0) @as(i64, @intCast(len)) + raw else raw;
            if (adj < 0 or @as(usize, @intCast(adj)) >= len) return 1;
            target.list.set(self.allocator, @intCast(adj), val) catch return 1;
            return 0;
        }
        self.interpreter.assignSubscriptValue(target, key, val) catch return 1;
        return 0;
    }

    fn bridgeGetSliceFn(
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
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const target = rawToValue(target_bits, target_ty);
        const lo = rawToValue(lo_bits, lo_ty);
        const hi = rawToValue(hi_bits, hi_ty);
        const st = rawToValue(st_bits, st_ty);
        const res = self.interpreter.evalSliceValues(target, lo, hi, st) catch return 1;
        const p = self.valueToRaw(res);
        out_bits.* = p.bits;
        out_ty.* = p.ty;
        return 0;
    }

    fn bridgeGetAttrFn(
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        name_ptr: [*]const u8,
        name_len: usize,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const target = rawToValue(target_bits, target_ty);
        const name = name_ptr[0..name_len];
        if (target == .instance) {
            if (target.instance.getAttrRaw(name)) |raw_v| {
                const p = self.valueToRaw(raw_v);
                out_bits.* = p.bits;
                out_ty.* = p.ty;
                return 0;
            }
        }
        const res = self.interpreter.evalAttribute(target, name) catch return 1;
        const p = self.valueToRaw(res);
        out_bits.* = p.bits;
        out_ty.* = p.ty;
        return 0;
    }

    fn bridgeSetAttrFn(
        vm_ptr: *anyopaque,
        target_bits: u64,
        target_ty: ValType,
        name_ptr: [*]const u8,
        name_len: usize,
        val_bits: u64,
        val_ty: ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const target = rawToValue(target_bits, target_ty);
        const val = rawToValue(val_bits, val_ty);
        if (target == .instance) {
            target.instance.setAttr(self.allocator, name_ptr[0..name_len], val) catch return 1;
            return 0;
        }
        return 1;
    }

    /// Reconstructs exact pre-instruction VM CallFrame (`locals`, `eval_stack`, `PyIterator`s)
    /// and resumes cleanly in `VM.execute()` at `desc.ip` (e.g. after 64-bit overflow -> PyBigInt).
    fn bridgeDeoptResumeFn(
        vm_ptr: *anyopaque,
        desc: *const DeoptDesc,
        locals_raw: [*]const u64,
        locals_ty: [*]const ValType,
        stack_raw: [*]const u64,
        stack_ty: [*]const ValType,
        out_bits: *u64,
        out_ty: *ValType,
    ) callconv(.c) c_int {
        const self: *VM = @ptrCast(@alignCast(vm_ptr));
        const prev_sp = self.sp;
        const prev_frames = self.frame_count;
        const prev_iter_top = self.iter_top;

        self.push(.none);
        const base_sp = self.sp;

        for (0..desc.num_locals) |li| {
            self.push(rawToValue(locals_raw[li], locals_ty[li]));
        }
        while (self.sp < base_sp + desc.chunk.num_locals) self.push(.none);

        for (0..desc.stack_len) |si| {
            if (stack_ty[si] == .range_iter) {
                const triple: [*]const i64 = @ptrFromInt(stack_raw[si]);
                const it = self.allocPooledIter(.{ .range = .{
                    .current = triple[0],
                    .stop = triple[1],
                    .step = triple[2],
                } }) catch {
                    self.sp = prev_sp;
                    self.frame_count = prev_frames;
                    self.iter_top = prev_iter_top;
                    return 3;
                };
                self.push(Value{ .iterator = it });
            } else if (stack_ty[si] == .list_iter) {
                const triple: [*]const i64 = @ptrFromInt(stack_raw[si]);
                const list_ptr: *PyList = @ptrFromInt(@as(u64, @bitCast(triple[1])));
                const it = self.allocPooledIter(.{ .list = .{
                    .list = list_ptr,
                    .index = @intCast(triple[0]),
                } }) catch {
                    self.sp = prev_sp;
                    self.frame_count = prev_frames;
                    self.iter_top = prev_iter_top;
                    return 3;
                };
                self.push(Value{ .iterator = it });
            } else {
                self.push(rawToValue(stack_raw[si], stack_ty[si]));
            }
        }

        self.frames[self.frame_count] = .{
            .chunk = desc.chunk,
            .ip = desc.ip,
            .base_sp = base_sp,
            .env = self.interpreter.global_env,
            .base_iter_top = prev_iter_top,
        };
        self.frame_count += 1;

        const rv = self.execute() catch |err| {
            self.sp = prev_sp;
            self.frame_count = prev_frames;
            self.iter_top = prev_iter_top;
            self.last_jit_err = err;
            return if (err == error.RecursionError) 2 else 3;
        };

        self.sp = prev_sp;
        self.frame_count = prev_frames;
        self.iter_top = prev_iter_top;

        const p = self.valueToRaw(rv);
        out_bits.* = p.bits;
        out_ty.* = p.ty;
        return 0;
    }
};
