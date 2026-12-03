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
const PyBigInt = value_mod.PyBigInt;
const PyBytes = value_mod.PyBytes;
const PyComplex = value_mod.PyComplex;
const PyBuiltin = value_mod.PyBuiltin;
const PyModule = value_mod.PyModule;
const PyClass = value_mod.PyClass;
const PyInstance = value_mod.PyInstance;
const DictEntry = value_mod.DictEntry;
const ast_mod = @import("ast.zig");
const Environment = @import("environment.zig").Environment;

extern "c" fn system(command: [*:0]const u8) c_int;
extern "c" var environ: [*:null]?[*:0]u8;
extern "c" fn time(?*anyopaque) i64;
extern "c" fn rint(x: f64) f64;

pub const EvalCallbacks = struct {
    call_fn: *const fn (ctx: *anyopaque, callee: Value, args: []const Value, kwargs: []const DictEntry) anyerror!Value,
    binary_fn: *const fn (ctx: *anyopaque, left: Value, op: ast_mod.BinaryOp, right: Value) anyerror!Value,
    compare_fn: *const fn (ctx: *anyopaque, left: Value, op: ast_mod.CompareOp, right: Value) bool,
    getattr_fn: *const fn (ctx: *anyopaque, obj: Value, attr: []const u8) anyerror!Value,
    setattr_fn: *const fn (ctx: *anyopaque, obj: Value, attr: []const u8, val: Value) anyerror!void,
    delattr_fn: *const fn (ctx: *anyopaque, obj: Value, attr: []const u8) anyerror!void,
};

pub var eval_callbacks: ?EvalCallbacks = null;
pub threadlocal var active_eval_ctx: ?*anyopaque = null;

inline fn resolveCtx(ctx: ?*anyopaque) ?*anyopaque {
    return ctx orelse active_eval_ctx;
}

pub fn callRuntimeValue(allocator: Allocator, ctx: ?*anyopaque, callee: Value, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    switch (callee) {
        .builtin => |b| return b.func(allocator, if (b.extra) |ex| ex else resolveCtx(ctx), args, kwargs),
        else => {
            if (eval_callbacks) |cb| {
                if (resolveCtx(ctx)) |c| return cb.call_fn(c, callee, args, kwargs);
            }
            return error.NotCallable;
        },
    }
}

pub fn binaryRuntimeOp(_: Allocator, ctx: ?*anyopaque, left: Value, op: ast_mod.BinaryOp, right: Value) anyerror!Value {
    if (eval_callbacks) |cb| {
        if (resolveCtx(ctx)) |c| return cb.binary_fn(c, left, op, right);
    }
    return error.TypeError;
}

fn compareLessRuntime(ctx: ?*anyopaque, a: Value, b: Value) !bool {
    if (a.compareOrder(b)) |ord| return ord == .lt;
    if (eval_callbacks) |cb| {
        if (resolveCtx(ctx)) |c| {
            return cb.compare_fn(c, a, .lt, b);
        }
    }
    return error.TypeError;
}

fn writeFd(fd: std.posix.fd_t, bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = std.posix.system.write(fd, bytes[written..].ptr, bytes.len - written);
        if (rc <= 0) break;
        written += @intCast(rc);
    }
}

fn writeStdout(bytes: []const u8) void {
    writeFd(1, bytes);
}

pub fn builtinPrint(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    var sep: []const u8 = " ";
    var end: []const u8 = "\n";
    var file_val: Value = .none;

    for (kwargs) |kw| {
        if (kw.key == .string) {
            if (std.mem.eql(u8, kw.key.string.bytes, "sep")) {
                if (kw.val == .none) sep = " " else if (kw.val == .string) sep = kw.val.string.bytes else return error.TypeError;
            } else if (std.mem.eql(u8, kw.key.string.bytes, "end")) {
                if (kw.val == .none) end = "\n" else if (kw.val == .string) end = kw.val.string.bytes else return error.TypeError;
            } else if (std.mem.eql(u8, kw.key.string.bytes, "file")) {
                file_val = kw.val;
            }
        }
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (args, 0..) |arg, i| {
        if (i > 0) try buf.appendSlice(allocator, sep);
        if (arg == .string) {
            try buf.appendSlice(allocator, arg.string.bytes);
        } else {
            const str_rep = if (arg == .instance) blk: {
                if (eval_callbacks) |cb| {
                    if (resolveCtx(ctx)) |c| {
                        if (cb.getattr_fn(c, arg, "__str__")) |dunder| {
                            const rv = try cb.call_fn(c, dunder, &.{}, &.{});
                            break :blk try rv.str(allocator);
                        } else |_| {}
                    }
                }
                break :blk try arg.str(allocator);
            } else try arg.str(allocator);
            try buf.appendSlice(allocator, str_rep);
        }
    }
    try buf.appendSlice(allocator, end);

    if (file_val == .none) {
        writeStdout(buf.items);
    } else if (file_val == .file) {
        _ = try file_val.file.write(buf.items);
    } else if (file_val == .module and std.mem.eql(u8, file_val.module.name, "stderr")) {
        writeFd(2, buf.items);
    } else if (eval_callbacks) |cb| {
        if (resolveCtx(ctx)) |c| {
            const wfn = try cb.getattr_fn(c, file_val, "write");
            const s_val = try Value.makeOwnedString(allocator, buf.items);
            _ = try cb.call_fn(c, wfn, &.{s_val}, &.{});
        }
    } else {
        writeStdout(buf.items);
    }

    return .none;
}

pub fn builtinLen(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    _ = allocator;
    if (args.len != 1) return error.TypeError;
    const v = args[0];
    switch (v) {
        .string => |s| return Value.makeInt(@intCast(s.charLen())),
        .bytes => |b| return Value.makeInt(@intCast(b.bytes.len)),
        .list => |l| return Value.makeInt(@intCast(l.len)),
        .tuple => |t| return Value.makeInt(@intCast(t.items.len)),
        .dict => |d| return Value.makeInt(@intCast(d.live_count)),
        .set => |s| return Value.makeInt(@intCast(s.live_count)),
        .range => |r| return Value.makeInt(@intCast(r.length())),
        .instance => {
            if (eval_callbacks) |cb| {
                if (resolveCtx(ctx)) |c| {
                    if (cb.getattr_fn(c, v, "__len__")) |lfn| {
                        const res = try cb.call_fn(c, lfn, &.{}, &.{});
                        if (res.asInt()) |iv| return Value.makeInt(iv);
                    } else |_| {}
                }
            }
            return error.TypeError;
        },
        else => return error.TypeError,
    }
}

pub fn builtinRange(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 1) {
        const stop = args[0].asInt() orelse return error.TypeError;
        return Value{ .range = try PyRange.create(allocator, 0, stop, 1) };
    } else if (args.len == 2) {
        const start = args[0].asInt() orelse return error.TypeError;
        const stop = args[1].asInt() orelse return error.TypeError;
        return Value{ .range = try PyRange.create(allocator, start, stop, 1) };
    } else if (args.len == 3) {
        const start = args[0].asInt() orelse return error.TypeError;
        const stop = args[1].asInt() orelse return error.TypeError;
        const step = args[2].asInt() orelse return error.TypeError;
        if (step == 0) return error.ValueError;
        return Value{ .range = try PyRange.create(allocator, start, stop, step) };
    }
    return error.TypeError;
}

pub fn builtinType(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 1) {
        const name = args[0].typeName();
        const rep = try std.fmt.allocPrint(allocator, "<class '{s}'>", .{name});
        return Value.makeString(allocator, rep);
    }
    return error.TypeError;
}

pub fn builtinInt(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 0) return Value.makeInt(0);
    const v = args[0];
    if (args.len > 1 and v != .string) return error.TypeError;
    switch (v) {
        .int => |i| return Value.makeInt(i),
        .bignum => return v,
        .float => |f| {
            if (std.math.isNan(f) or std.math.isInf(f)) return error.ValueError;
            const tr = @trunc(f);
            if (tr >= -9223372036854775808.0 and tr < 9223372036854775808.0) {
                return Value.makeInt(@intFromFloat(tr));
            }
            return Value.makeInt(@intFromFloat(f));
        },
        .bool => |b| return Value.makeInt(if (b) 1 else 0),
        .string => |s| {
            var trimmed = std.mem.trim(u8, s.bytes, " \t\r\n");
            if (trimmed.len == 0) return error.ValueError;
            var neg = false;
            if (trimmed[0] == '-') {
                neg = true;
                trimmed = trimmed[1..];
            } else if (trimmed[0] == '+') {
                trimmed = trimmed[1..];
            }
            var base: u8 = 10;
            var explicit_base = false;
            if (args.len > 1) {
                base = @intCast(args[1].asInt() orelse return error.TypeError);
                explicit_base = true;
            }
            if (base == 0 or !explicit_base) {
                if (std.mem.startsWith(u8, trimmed, "0x") or std.mem.startsWith(u8, trimmed, "0X")) {
                    if (base == 0 or base == 16 or !explicit_base) {
                        trimmed = trimmed[2..];
                        base = 16;
                    }
                } else if (std.mem.startsWith(u8, trimmed, "0b") or std.mem.startsWith(u8, trimmed, "0B")) {
                    if (base == 0 or base == 2 or !explicit_base) {
                        trimmed = trimmed[2..];
                        base = 2;
                    }
                } else if (std.mem.startsWith(u8, trimmed, "0o") or std.mem.startsWith(u8, trimmed, "0O")) {
                    if (base == 0 or base == 8 or !explicit_base) {
                        trimmed = trimmed[2..];
                        base = 8;
                    }
                } else if (base == 0) {
                    base = 10;
                }
            } else {
                if (base == 16 and (std.mem.startsWith(u8, trimmed, "0x") or std.mem.startsWith(u8, trimmed, "0X"))) trimmed = trimmed[2..];
                if (base == 2 and (std.mem.startsWith(u8, trimmed, "0b") or std.mem.startsWith(u8, trimmed, "0B"))) trimmed = trimmed[2..];
                if (base == 8 and (std.mem.startsWith(u8, trimmed, "0o") or std.mem.startsWith(u8, trimmed, "0O"))) trimmed = trimmed[2..];
            }
            if (base < 2 or base > 36) return error.ValueError;

            var clean_buf: std.ArrayList(u8) = .empty;
            defer clean_buf.deinit(allocator);
            if (neg) try clean_buf.append(allocator, '-');
            for (trimmed) |c| {
                if (c != '_') try clean_buf.append(allocator, c);
            }
            if (clean_buf.items.len == 0 or (neg and clean_buf.items.len == 1)) return error.ValueError;
            if (std.fmt.parseInt(i64, clean_buf.items, base)) |parsed| {
                return Value.makeInt(parsed);
            } else |_| {
                var m = try std.math.big.int.Managed.init(allocator);
                m.setString(base, clean_buf.items) catch {
                    m.deinit();
                    return error.ValueError;
                };
                if (m.toInt(i64)) |small| {
                    m.deinit();
                    return Value.makeInt(small);
                } else |_| {}
                return Value{ .bignum = try PyBigInt.initFromManaged(allocator, m) };
            }
        },
        else => return error.TypeError,
    }
}

pub fn builtinFloat(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 0) return Value.makeFloat(0.0);
    const v = args[0];
    switch (v) {
        .float => |f| return Value.makeFloat(f),
        .int => |i| return Value.makeFloat(@floatFromInt(i)),
        .bignum => |bn| return Value.makeFloat((bn.managed.toFloat(f64, .nearest_even))[0]),
        .bool => |b| return Value.makeFloat(if (b) 1.0 else 0.0),
        .string => |s| {
            const trimmed = std.mem.trim(u8, s.bytes, " \t\r\n");
            if (trimmed.len == 0) return error.ValueError;
            var clean: std.ArrayList(u8) = .empty;
            defer clean.deinit(allocator);
            for (trimmed) |c| {
                if (c != '_') try clean.append(allocator, c);
            }
            const lower = clean.items;
            if (std.ascii.eqlIgnoreCase(lower, "inf") or std.ascii.eqlIgnoreCase(lower, "+inf") or std.ascii.eqlIgnoreCase(lower, "infinity")) {
                return Value.makeFloat(std.math.inf(f64));
            }
            if (std.ascii.eqlIgnoreCase(lower, "-inf") or std.ascii.eqlIgnoreCase(lower, "-infinity")) {
                return Value.makeFloat(-std.math.inf(f64));
            }
            if (std.ascii.eqlIgnoreCase(lower, "nan") or std.ascii.eqlIgnoreCase(lower, "+nan") or std.ascii.eqlIgnoreCase(lower, "-nan")) {
                return Value.makeFloat(std.math.nan(f64));
            }
            const parsed = std.fmt.parseFloat(f64, lower) catch return error.ValueError;
            return Value.makeFloat(parsed);
        },
        else => return error.TypeError,
    }
}

fn valueToOwnedStrValue(allocator: Allocator, v: Value, is_repr: bool) Allocator.Error!Value {
    if (v == .string and !is_repr) {
        v.string.markShared();
        return v;
    }
    if (v == .int) {
        var buf: [32]u8 = undefined;
        const txt = std.fmt.bufPrint(&buf, "{d}", .{v.int}) catch unreachable;
        return Value.makeOwnedString(allocator, txt);
    }
    const s = if (is_repr) try v.repr(allocator) else try v.str(allocator);
    if (v == .string) {
        // v.repr on .string always allocates a new quoted slice via toOwnedSlice
        return Value.takeString(allocator, @constCast(s));
    }
    return switch (v) {
        .none,
        .bool,
        .bound_method,
        .descriptor,
        .super_obj,
        .exception,
        .iterator,
        .return_flow,
        .break_flow,
        .continue_flow,
        => Value.makeString(allocator, s),
        .set => |st| if (st.live_count == 0) Value.makeString(allocator, s) else Value.takeString(allocator, @constCast(s)),
        else => Value.takeString(allocator, @constCast(s)),
    };
}

pub fn builtinStr(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 0) return Value.makeString(allocator, "");
    if (args[0] == .instance) {
        if (eval_callbacks) |cb| {
            if (resolveCtx(ctx)) |c| {
                if (cb.getattr_fn(c, args[0], "__str__")) |dunder| {
                    const rv = try cb.call_fn(c, dunder, &.{}, &.{});
                    return valueToOwnedStrValue(allocator, rv, false);
                } else |_| if (cb.getattr_fn(c, args[0], "__repr__")) |dunder| {
                    const rv = try cb.call_fn(c, dunder, &.{}, &.{});
                    return valueToOwnedStrValue(allocator, rv, false);
                } else |_| {}
            }
        }
    }
    return valueToOwnedStrValue(allocator, args[0], false);
}

pub fn builtinRepr(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    if (args[0] == .instance) {
        if (eval_callbacks) |cb| {
            if (resolveCtx(ctx)) |c| {
                if (cb.getattr_fn(c, args[0], "__repr__")) |dunder| {
                    const rv = try cb.call_fn(c, dunder, &.{}, &.{});
                    return valueToOwnedStrValue(allocator, rv, false);
                } else |_| {}
            }
        }
    }
    return valueToOwnedStrValue(allocator, args[0], true);
}

pub fn builtinBool(_: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 0) return Value.makeBool(false);
    const v = args[0];
    if (v == .instance) {
        if (eval_callbacks) |cb| {
            if (resolveCtx(ctx)) |c| {
                if (cb.getattr_fn(c, v, "__bool__")) |bfn| {
                    const rv = try cb.call_fn(c, bfn, &.{}, &.{});
                    return Value.makeBool(rv.isTruthy());
                } else |_| if (cb.getattr_fn(c, v, "__len__")) |lfn| {
                    const rv = try cb.call_fn(c, lfn, &.{}, &.{});
                    return Value.makeBool((rv.asInt() orelse 0) != 0);
                } else |_| {}
            }
        }
    }
    return Value.makeBool(v.isTruthy());
}

fn collectIterable(allocator: Allocator, ctx: ?*anyopaque, src: Value) anyerror!*PyList {
    const list = try PyList.init(allocator);
    switch (src) {
        .list => |l| try list.extendSlice(allocator, l),
        .tuple => |t| {
            for (t.items) |it| try list.append(allocator, it);
        },
        .string => |s| {
            var it = std.unicode.Utf8View.initUnchecked(s.bytes).iterator();
            while (it.nextCodepointSlice()) |cp| {
                try list.append(allocator, try Value.makeString(allocator, cp));
            }
        },
        .bytes => |b| {
            for (b.bytes) |byte| try list.append(allocator, Value.makeInt(byte));
        },
        .range => |r| {
            const len = r.length();
            var i: usize = 0;
            while (i < len) : (i += 1) {
                if (r.get(i)) |val| try list.append(allocator, Value.makeInt(val));
            }
        },
        .dict => |d| {
            for (d.entries.items) |e| {
                if (e.occupied) try list.append(allocator, e.key);
            }
        },
        .set => |s| {
            for (s.entries.items) |e| {
                if (e.occupied) try list.append(allocator, e.key);
            }
        },
        .generator => |g| {
            while (g.next()) |it| try list.append(allocator, it);
        },
        .iterator => |it| {
            while (it.next(allocator)) |item| try list.append(allocator, item);
        },
        .instance => {
            if (eval_callbacks) |cb| {
                if (resolveCtx(ctx)) |c| {
                    if (cb.getattr_fn(c, src, "__iter__")) |it_fn| {
                        const iter_obj = try cb.call_fn(c, it_fn, &.{}, &.{});
                        if (iter_obj != .instance) {
                            const sub = try collectIterable(allocator, ctx, iter_obj);
                            try list.extendSlice(allocator, sub);
                            return list;
                        }
                        if (cb.getattr_fn(c, iter_obj, "__next__")) |next_fn| {
                            while (true) {
                                const nv = cb.call_fn(c, next_fn, &.{}, &.{}) catch |err| switch (err) {
                                    error.StopIteration => break,
                                    else => return err,
                                };
                                try list.append(allocator, nv);
                            }
                            return list;
                        } else |_| {}
                    } else |_| {}
                }
            }
            return error.TypeError;
        },
        else => return error.TypeError,
    }
    return list;
}

pub fn builtinList(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 0) return Value{ .list = try PyList.init(allocator) };
    return Value{ .list = try collectIterable(allocator, ctx, args[0]) };
}

pub fn builtinTuple(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 0) {
        const tup = try allocator.create(PyTuple);
        tup.* = .{ .items = &[_]Value{} };
        return Value{ .tuple = tup };
    }
    const l = try collectIterable(allocator, ctx, args[0]);
    const items = try allocator.alloc(Value, l.len);
    for (0..l.len) |i| items[i] = l.get(i);
    return Value{ .tuple = try PyTuple.create(allocator, items) };
}

pub fn builtinDict(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    const d = try PyDict.init(allocator);
    if (args.len > 0) {
        if (args[0] == .dict) {
            for (args[0].dict.entries.items) |e| {
                if (e.occupied) try d.put(allocator, e.key, e.val);
            }
        } else {
            const pairs = try collectIterable(allocator, ctx, args[0]);
            for (0..pairs.len) |i| {
                const pair = try collectIterable(allocator, ctx, pairs.get(i));
                if (pair.len != 2) return error.ValueError;
                try d.put(allocator, pair.get(0), pair.get(1));
            }
        }
    }
    for (kwargs) |kw| {
        try d.put(allocator, kw.key, kw.val);
    }
    return Value{ .dict = d };
}

pub fn builtinSet(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    const s = try PySet.init(allocator);
    if (args.len == 0) return Value{ .set = s };
    const l = try collectIterable(allocator, ctx, args[0]);
    for (0..l.len) |i| try s.add(allocator, l.get(i));
    return Value{ .set = s };
}

pub fn builtinFrozenSet(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    const sv = try builtinSet(allocator, ctx, args, kwargs);
    sv.set.is_frozen = true;
    return sv;
}

pub fn builtinBytes(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len == 0) return Value{ .bytes = try PyBytes.init(allocator, &.{}, false) };
    switch (args[0]) {
        .int => |n| {
            if (n < 0) return error.ValueError;
            const buf = try allocator.alloc(u8, @intCast(n));
            defer allocator.free(buf);
            @memset(buf, 0);
            return Value{ .bytes = try PyBytes.init(allocator, buf, false) };
        },
        .bytes => |b| return Value{ .bytes = try PyBytes.init(allocator, b.bytes, false) },
        .string => |s| return Value{ .bytes = try PyBytes.init(allocator, s.bytes, false) },
        else => {
            const items = try collectIterable(allocator, ctx, args[0]);
            const buf = try allocator.alloc(u8, items.len);
            defer allocator.free(buf);
            for (0..items.len) |i| {
                const iv = items.get(i).asInt() orelse return error.TypeError;
                if (iv < 0 or iv > 255) return error.ValueError;
                buf[i] = @intCast(iv);
            }
            return Value{ .bytes = try PyBytes.init(allocator, buf, false) };
        },
    }
}

pub fn builtinBytearray(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    const bv = try builtinBytes(allocator, ctx, args, kwargs);
    bv.bytes.is_bytearray = true;
    return bv;
}

pub fn builtinComplex(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    if (args.len >= 1) {
        if (args[0] == .complex) {
            re = args[0].complex.re;
            im = args[0].complex.im;
        } else if (args[0] == .string) {
            var s = std.mem.trim(u8, args[0].string.bytes, " \t\r\n()");
            if (std.mem.endsWith(u8, s, "j") or std.mem.endsWith(u8, s, "J")) {
                s = s[0 .. s.len - 1];
                var split_idx: ?usize = null;
                var i: usize = 1;
                while (i < s.len) : (i += 1) {
                    if ((s[i] == '+' or s[i] == '-') and s[i - 1] != 'e' and s[i - 1] != 'E') split_idx = i;
                }
                if (split_idx) |si| {
                    re = std.fmt.parseFloat(f64, s[0..si]) catch return error.ValueError;
                    im = std.fmt.parseFloat(f64, s[si..]) catch return error.ValueError;
                } else {
                    im = if (s.len == 0 or std.mem.eql(u8, s, "+")) 1.0 else if (std.mem.eql(u8, s, "-")) -1.0 else (std.fmt.parseFloat(f64, s) catch return error.ValueError);
                }
            } else {
                re = std.fmt.parseFloat(f64, s) catch return error.ValueError;
            }
        } else {
            re = args[0].asFloat() orelse return error.TypeError;
        }
    }
    if (args.len >= 2) {
        im += args[1].asFloat() orelse return error.TypeError;
    }
    return Value{ .complex = try PyComplex.create(allocator, re, im) };
}

pub fn builtinSum(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    if (args.len < 1 or args.len > 2) return error.TypeError;
    var acc: Value = Value.makeInt(0);
    if (args.len == 2) acc = args[1];
    for (kwargs) |kw| {
        if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, "start")) acc = kw.val;
    }

    if (args[0] == .list and acc == .int) {
        const l = args[0].list;
        if (l.kind == .packed_i64) {
            var sum_i = acc.int;
            var overflowed = false;
            for (l.i64Slice()) |v| {
                const res = @addWithOverflow(sum_i, v);
                if (res[1] != 0) {
                    overflowed = true;
                    break;
                }
                sum_i = res[0];
            }
            if (!overflowed) return Value.makeInt(sum_i);
        } else if (l.kind == .packed_f64) {
            var sum_f: f64 = @floatFromInt(acc.int);
            for (l.f64Slice()) |v| sum_f += v;
            return Value.makeFloat(sum_f);
        }
    }

    const items = try collectIterable(allocator, ctx, args[0]);
    for (0..items.len) |i| {
        const it = items.get(i);
        if (acc == .int and it == .int) {
            const ov = @addWithOverflow(acc.int, it.int);
            if (ov[1] == 0) {
                acc = Value.makeInt(ov[0]);
            } else {
                acc = try value_mod.bigAdd(allocator, acc, it);
            }
        } else if (acc == .bignum or it == .bignum) {
            if (acc == .float or it == .float) {
                acc = Value.makeFloat((acc.asFloat() orelse return error.TypeError) + (it.asFloat() orelse return error.TypeError));
            } else {
                acc = try value_mod.bigAdd(allocator, acc, it);
            }
        } else if ((acc == .float or acc == .int or acc == .bool) and (it == .float or it == .int or it == .bool)) {
            acc = Value.makeFloat((acc.asFloat() orelse return error.TypeError) + (it.asFloat() orelse return error.TypeError));
        } else {
            acc = try binaryRuntimeOp(allocator, ctx, acc, .add, it);
        }
    }
    return acc;
}

fn builtinExtrema(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry, want_max: bool) anyerror!Value {
    var key_fn: ?Value = null;
    var default_val: ?Value = null;
    for (kwargs) |kw| {
        if (kw.key == .string) {
            if (std.mem.eql(u8, kw.key.string.bytes, "key") and kw.val != .none) key_fn = kw.val;
            if (std.mem.eql(u8, kw.key.string.bytes, "default")) default_val = kw.val;
        }
    }
    if (args.len == 0) return error.TypeError;

    var items_slice: []const Value = &.{};
    var collected: ?*PyList = null;
    if (args.len == 1) {
        if (args[0] == .list and args[0].list.kind == .generic) {
            items_slice = args[0].list.genericSlice();
        } else if (args[0] == .tuple) {
            items_slice = args[0].tuple.items;
        } else {
            collected = try collectIterable(allocator, ctx, args[0]);
        }
    } else {
        items_slice = args;
    }

    const total = if (collected) |cl| cl.len else items_slice.len;
    if (total == 0) {
        if (default_val) |dv| return dv;
        return error.ValueError;
    }

    var best_val = if (collected) |cl| cl.get(0) else items_slice[0];
    var best_key = if (key_fn) |kf| try callRuntimeValue(allocator, ctx, kf, &.{best_val}, &.{}) else best_val;
    for (1..total) |i| {
        const cur_val = if (collected) |cl| cl.get(i) else items_slice[i];
        const cur_key = if (key_fn) |kf| try callRuntimeValue(allocator, ctx, kf, &.{cur_val}, &.{}) else cur_val;
        const is_better = if (want_max) try compareLessRuntime(ctx, best_key, cur_key) else try compareLessRuntime(ctx, cur_key, best_key);
        if (is_better) {
            best_val = cur_val;
            best_key = cur_key;
        }
    }
    return best_val;
}

pub fn builtinMin(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    return builtinExtrema(allocator, ctx, args, kwargs, false);
}

pub fn builtinMax(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    return builtinExtrema(allocator, ctx, args, kwargs, true);
}

pub fn builtinAbs(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    switch (args[0]) {
        .int => |i| {
            if (i == std.math.minInt(i64)) return value_mod.bigNeg(allocator, args[0]);
            return Value.makeInt(if (i < 0) -i else i);
        },
        .bool => |b| return Value.makeInt(if (b) 1 else 0),
        .bignum => |bn| {
            var res = try bn.managed.clone();
            res.setSign(true);
            return Value{ .bignum = try PyBigInt.initFromManaged(allocator, res) };
        },
        .float => |f| return Value.makeFloat(@abs(f)),
        .complex => |c| return Value.makeFloat(std.math.hypot(c.re, c.im)),
        .instance => {
            if (eval_callbacks) |cb| {
                if (resolveCtx(ctx)) |c| {
                    if (cb.getattr_fn(c, args[0], "__abs__")) |afn| {
                        return cb.call_fn(c, afn, &.{}, &.{});
                    } else |_| {}
                }
            }
            return error.TypeError;
        },
        else => return error.TypeError,
    }
}

pub fn builtinRound(_: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    if (args.len < 1 or args.len > 2) return error.TypeError;
    var ndigits_opt: ?i64 = null;
    if (args.len == 2 and args[1] != .none) ndigits_opt = args[1].asInt() orelse return error.TypeError;
    for (kwargs) |kw| {
        if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, "ndigits") and kw.val != .none) {
            ndigits_opt = kw.val.asInt() orelse return error.TypeError;
        }
    }

    const v = args[0];
    if (v == .int or v == .bool) {
        const iv = v.asInt().?;
        if (ndigits_opt == null or ndigits_opt.? >= 0) return Value.makeInt(iv);
        const shift_exp: u6 = @intCast(@min(-ndigits_opt.?, 18));
        const unit = std.math.pow(i64, 10, shift_exp);
        const q = @divTrunc(iv, unit);
        const rem = iv - q * unit;
        const abs_rem = if (rem < 0) -rem else rem;
        const half = @divTrunc(unit, 2);
        var rounded_q = q;
        if (abs_rem > half or (abs_rem == half and (@mod(q, 2) != 0))) {
            rounded_q += if (iv >= 0) @as(i64, 1) else @as(i64, -1);
        }
        return Value.makeInt(rounded_q * unit);
    }
    if (v != .float) return error.TypeError;
    const f = v.float;
    if (std.math.isNan(f) or std.math.isInf(f)) {
        if (ndigits_opt == null) return error.ValueError;
        return Value.makeFloat(f);
    }
    if (ndigits_opt == null) {
        // C `rint` uses IEEE FE_TONEAREST (banker's rounding: 0.5 -> 0, 2.5 -> 2, 3.5 -> 4)
        const rf = rint(f);
        return Value.makeInt(@intFromFloat(rf));
    }
    const nd = ndigits_opt.?;
    if (nd >= 0) {
        if (nd <= 15 and @abs(f) < 1e15) {
            const c_io = struct {
                extern "c" fn snprintf(s: [*]u8, maxlen: usize, format: [*:0]const u8, ...) c_int;
            };
            var buf: [160]u8 = undefined;
            buf[0] = '0';
            const wrote = c_io.snprintf(buf[1..].ptr, buf.len - 1, "%.40f", @abs(f));
            if (wrote > 0 and wrote < buf.len - 1) {
                const end_len: usize = 1 + @as(usize, @intCast(wrote));
                if (std.mem.indexOfScalar(u8, buf[0..end_len], '.')) |dot_idx| {
                    const nd_u: usize = @intCast(nd);
                    const cut = if (nd_u == 0) dot_idx else dot_idx + 1 + nd_u;
                    const check_idx = dot_idx + 1 + nd_u;
                    if (check_idx < end_len) {
                        const d = buf[check_idx];
                        var round_up = d > '5';
                        if (d == '5') {
                            var nonzero_tail = false;
                            for (buf[check_idx + 1 .. end_len]) |tc| {
                                if (tc != '0') {
                                    nonzero_tail = true;
                                    break;
                                }
                            }
                            if (nonzero_tail) {
                                round_up = true;
                            } else {
                                const prev_idx = if (nd_u == 0) dot_idx - 1 else check_idx - 1;
                                if (((buf[prev_idx] - '0') & 1) != 0) round_up = true;
                            }
                        }
                        if (round_up) {
                            var ci = cut;
                            while (ci > 0) {
                                ci -= 1;
                                if (buf[ci] == '.') continue;
                                if (buf[ci] < '9') {
                                    buf[ci] += 1;
                                    break;
                                }
                                buf[ci] = '0';
                            }
                        }
                        const start_idx: usize = if (buf[0] == '0' and buf[1] != '.') 1 else 0;
                        const parsed = std.fmt.parseFloat(f64, buf[start_idx..cut]) catch (rint(@abs(f) * std.math.pow(f64, 10.0, @floatFromInt(nd))) / std.math.pow(f64, 10.0, @floatFromInt(nd)));
                        return Value.makeFloat(if (f < 0.0 or std.math.signbit(f)) -parsed else parsed);
                    }
                }
            }
        }
        const factor = std.math.pow(f64, 10.0, @floatFromInt(nd));
        const scaled = f * factor;
        if (std.math.isInf(scaled)) return Value.makeFloat(f);
        return Value.makeFloat(rint(scaled) / factor);
    } else {
        const factor = std.math.pow(f64, 10.0, @floatFromInt(-nd));
        return Value.makeFloat(rint(f / factor) * factor);
    }
}

pub fn builtinPow(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len < 2 or args.len > 3) return error.TypeError;
    const base = args[0];
    const exp = args[1];
    if (args.len == 3 and args[2] != .none) {
        return value_mod.bigModPow(allocator, base, exp, args[2]);
    }
    if ((base == .int or base == .bool or base == .bignum) and (exp == .int or exp == .bool or exp == .bignum)) {
        const exp_nonneg = switch (exp) {
            .int => |e| e >= 0,
            .bool => true,
            .bignum => |bn| bn.managed.isPositive(),
            else => unreachable,
        };
        if (exp_nonneg) {
            return value_mod.bigPowInt(allocator, base, exp);
        }
    }
    const b_f = base.asFloat() orelse return error.TypeError;
    const e_f = exp.asFloat() orelse return error.TypeError;
    if (b_f == 0.0 and e_f < 0.0) return error.ZeroDivisionError;
    return Value.makeFloat(std.math.pow(f64, b_f, e_f));
}

pub fn builtinDivmod(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 2) return error.TypeError;
    const q = try binaryRuntimeOp(allocator, ctx, args[0], .floor_div, args[1]);
    const r = try binaryRuntimeOp(allocator, ctx, args[0], .mod, args[1]);
    const items = try allocator.alloc(Value, 2);
    items[0] = q;
    items[1] = r;
    return Value{ .tuple = try PyTuple.create(allocator, items) };
}

fn formatRadix(allocator: Allocator, val: Value, prefix: []const u8, radix: u8) !Value {
    var iv = switch (val) {
        .int => |i| i,
        .bool => |b| if (b) @as(i64, 1) else 0,
        .bignum => |bn| {
            const abs_neg = !bn.managed.isPositive() and !bn.managed.eqlZero();
            var mag = try bn.managed.clone();
            defer mag.deinit();
            mag.setSign(true);
            const digits = try mag.toString(allocator, radix, .lower);
            defer allocator.free(digits);
            const out = if (abs_neg)
                try std.fmt.allocPrint(allocator, "-{s}{s}", .{ prefix, digits })
            else
                try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, digits });
            return Value.takeString(allocator, out);
        },
        else => return error.TypeError,
    };
    const is_neg = iv < 0;
    const mag_u: u64 = if (is_neg) @intCast(-@as(i128, iv)) else @intCast(iv);
    _ = &iv;
    var buf: [80]u8 = undefined;
    var fbs: std.ArrayList(u8) = .empty;
    defer fbs.deinit(allocator);
    if (is_neg) try fbs.append(allocator, '-');
    try fbs.appendSlice(allocator, prefix);
    const s = switch (radix) {
        2 => std.fmt.bufPrint(&buf, "{b}", .{mag_u}) catch unreachable,
        8 => std.fmt.bufPrint(&buf, "{o}", .{mag_u}) catch unreachable,
        16 => std.fmt.bufPrint(&buf, "{x}", .{mag_u}) catch unreachable,
        else => unreachable,
    };
    try fbs.appendSlice(allocator, s);
    return Value.makeOwnedString(allocator, fbs.items);
}

pub fn builtinHex(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    return formatRadix(allocator, args[0], "0x", 16);
}

pub fn builtinBin(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    return formatRadix(allocator, args[0], "0b", 2);
}

pub fn builtinOct(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    return formatRadix(allocator, args[0], "0o", 8);
}

pub fn builtinHash(_: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    if (args[0] == .instance) {
        if (eval_callbacks) |cb| {
            if (resolveCtx(ctx)) |c| {
                if (cb.getattr_fn(c, args[0], "__hash__")) |hfn| {
                    const rv = try cb.call_fn(c, hfn, &.{}, &.{});
                    return Value.makeInt(rv.asInt() orelse return error.TypeError);
                } else |_| {}
            }
        }
        return Value.makeInt(@bitCast(@as(u64, @intFromPtr(args[0].instance))));
    }
    const h = value_mod.hashValue(args[0]) orelse return error.TypeError;
    return Value.makeInt(@bitCast(h));
}

pub fn builtinId(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    const addr: u64 = switch (args[0]) {
        .string => |s| @intFromPtr(s),
        .list => |l| @intFromPtr(l),
        .dict => |d| @intFromPtr(d),
        .set => |s| @intFromPtr(s),
        .tuple => |t| @intFromPtr(t),
        .instance => |i| @intFromPtr(i),
        .function => |f| @intFromPtr(f),
        .class => |c| @intFromPtr(c),
        .int => |i| @bitCast(i *% 32 +% 0x9e3779b9),
        else => @intFromEnum(std.meta.activeTag(args[0])),
    };
    return Value.makeInt(@bitCast(addr));
}

pub fn builtinAny(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    const l = try collectIterable(allocator, ctx, args[0]);
    for (0..l.len) |i| {
        if (l.get(i).isTruthy()) return Value.makeBool(true);
    }
    return Value.makeBool(false);
}

pub fn builtinAll(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    const l = try collectIterable(allocator, ctx, args[0]);
    for (0..l.len) |i| {
        if (!l.get(i).isTruthy()) return Value.makeBool(false);
    }
    return Value.makeBool(true);
}

pub fn builtinOrd(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1 or args[0] != .string) return error.TypeError;
    const b = args[0].string.bytes;
    if (b.len == 0) return error.TypeError;
    if (b.len == 1 and b[0] < 0x80) return Value.makeInt(b[0]);
    if (args[0].string.charLen() != 1) return error.TypeError;
    const cp = std.unicode.utf8Decode(b) catch return error.TypeError;
    return Value.makeInt(@intCast(cp));
}

pub fn builtinChr(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    const cp_i = args[0].asInt() orelse return error.TypeError;
    if (cp_i < 0 or cp_i > 0x10FFFF) return error.ValueError;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(cp_i), &buf) catch return error.ValueError;
    return Value.makeOwnedString(allocator, buf[0..n]);
}

pub fn builtinCallable(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    return switch (args[0]) {
        .function, .builtin, .class, .bound_method, .c_func => Value.makeBool(true),
        .instance => |ins| Value.makeBool(ins.class.lookup("__call__") != null),
        else => Value.makeBool(false),
    };
}

fn isSubclassOf(sub: *value_mod.PyClass, super: *value_mod.PyClass) bool {
    if (sub == super) return true;
    for (sub.bases) |base| {
        if (isSubclassOf(base, super)) return true;
    }
    return false;
}

fn checkSingleType(inst: Value, ty: Value) anyerror!bool {
    switch (ty) {
        .class => |cls| {
            if (std.mem.eql(u8, cls.name, "object")) return true;
            if (inst == .instance) return isSubclassOf(inst.instance.class, cls);
            return false;
        },
        .builtin => |b| {
            if (std.mem.eql(u8, b.name, "int")) return inst == .int or inst == .bignum or inst == .bool;
            if (std.mem.eql(u8, b.name, "bool")) return inst == .bool;
            if (std.mem.eql(u8, b.name, "float")) return inst == .float;
            if (std.mem.eql(u8, b.name, "str")) return inst == .string;
            if (std.mem.eql(u8, b.name, "list")) return inst == .list;
            if (std.mem.eql(u8, b.name, "tuple")) return inst == .tuple;
            if (std.mem.eql(u8, b.name, "dict")) return inst == .dict;
            if (std.mem.eql(u8, b.name, "set")) return inst == .set and !inst.set.is_frozen;
            if (std.mem.eql(u8, b.name, "frozenset")) return inst == .set and inst.set.is_frozen;
            if (std.mem.eql(u8, b.name, "bytes")) return inst == .bytes and !inst.bytes.is_bytearray;
            if (std.mem.eql(u8, b.name, "bytearray")) return inst == .bytes and inst.bytes.is_bytearray;
            if (std.mem.eql(u8, b.name, "complex")) return inst == .complex;
            if (std.mem.eql(u8, b.name, "range")) return inst == .range;
            return false;
        },
        else => return error.TypeError,
    }
}

pub fn builtinIsInstance(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 2) return error.TypeError;
    const inst = args[0];
    const cls_arg = args[1];
    if (cls_arg == .tuple) {
        for (cls_arg.tuple.items) |sub_ty| {
            if (try checkSingleType(inst, sub_ty)) return Value.makeBool(true);
        }
        return Value.makeBool(false);
    }
    return Value.makeBool(try checkSingleType(inst, cls_arg));
}

pub fn builtinIsSubclass(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 2 or args[0] != .class) return error.TypeError;
    if (args[1] == .tuple) {
        for (args[1].tuple.items) |b| {
            if (b != .class) return error.TypeError;
            if (isSubclassOf(args[0].class, b.class)) return Value.makeBool(true);
        }
        return Value.makeBool(false);
    }
    if (args[1] != .class) return error.TypeError;
    return Value.makeBool(isSubclassOf(args[0].class, args[1].class));
}

pub fn builtinEnumerate(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    if (args.len < 1) return error.TypeError;
    var start: i64 = if (args.len > 1) (args[1].asInt() orelse return error.TypeError) else 0;
    for (kwargs) |kw| {
        if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, "start")) {
            start = kw.val.asInt() orelse return error.TypeError;
        }
    }
    const items = try collectIterable(allocator, ctx, args[0]);
    const result = try PyList.init(allocator);
    for (0..items.len) |idx| {
        const pair = try allocator.alloc(Value, 2);
        pair[0] = Value.makeInt(start + @as(i64, @intCast(idx)));
        pair[1] = items.get(idx);
        const tup = try PyTuple.create(allocator, pair);
        try result.append(allocator, Value{ .tuple = tup });
    }
    return Value{ .list = result };
}

pub fn builtinZip(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    if (args.len == 0) return Value{ .list = try PyList.init(allocator) };
    var strict = false;
    for (kwargs) |kw| {
        if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, "strict")) strict = kw.val.isTruthy();
    }
    const lists = try allocator.alloc(*PyList, args.len);
    defer allocator.free(lists);
    var min_len: usize = std.math.maxInt(usize);
    var max_len: usize = 0;
    for (args, 0..) |arg, ai| {
        lists[ai] = try collectIterable(allocator, ctx, arg);
        min_len = @min(min_len, lists[ai].len);
        max_len = @max(max_len, lists[ai].len);
    }
    if (strict and min_len != max_len) return error.ValueError;

    const result = try PyList.init(allocator);
    var i: usize = 0;
    while (i < min_len) : (i += 1) {
        const tuple_items = try allocator.alloc(Value, args.len);
        for (lists, 0..) |lst, arg_idx| tuple_items[arg_idx] = lst.get(i);
        try result.append(allocator, Value{ .tuple = try PyTuple.create(allocator, tuple_items) });
    }
    return Value{ .list = result };
}

pub fn builtinReversed(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    if (args[0] == .range) {
        const r = args[0].range;
        const len = r.length();
        if (len == 0) return Value{ .range = try PyRange.create(allocator, r.start, r.start, -r.step) };
        const last = r.start + @as(i64, @intCast(len - 1)) * r.step;
        return Value{ .range = try PyRange.create(allocator, last, r.start - r.step, -r.step) };
    }
    const l = try collectIterable(allocator, ctx, args[0]);
    l.reverse();
    return Value{ .list = l };
}

const SortPair = struct { val: Value, key: Value };

fn mergeSortPairs(ctx: ?*anyopaque, items: []SortPair, scratch: []SortPair, reverse: bool) !void {
    const n = items.len;
    if (n <= 1) return;
    const mid = n / 2;
    try mergeSortPairs(ctx, items[0..mid], scratch[0..mid], reverse);
    try mergeSortPairs(ctx, items[mid..], scratch[mid..], reverse);

    var i: usize = 0;
    var j: usize = mid;
    var k: usize = 0;
    while (i < mid and j < n) {
        // Stable merge: pick left first whenever right is NOT strictly before left
        const right_before_left = if (reverse)
            try compareLessRuntime(ctx, items[i].key, items[j].key)
        else
            try compareLessRuntime(ctx, items[j].key, items[i].key);
        if (right_before_left) {
            scratch[k] = items[j];
            j += 1;
        } else {
            scratch[k] = items[i];
            i += 1;
        }
        k += 1;
    }
    while (i < mid) : (i += 1) {
        scratch[k] = items[i];
        k += 1;
    }
    while (j < n) : (j += 1) {
        scratch[k] = items[j];
        k += 1;
    }
    @memcpy(items, scratch[0..n]);
}

pub fn sortPyListInPlace(allocator: Allocator, ctx: ?*anyopaque, list: *PyList, kwargs: []const DictEntry) anyerror!void {
    var key_fn: ?Value = null;
    var reverse = false;
    for (kwargs) |kw| {
        if (kw.key == .string) {
            if (std.mem.eql(u8, kw.key.string.bytes, "key") and kw.val != .none) key_fn = kw.val;
            if (std.mem.eql(u8, kw.key.string.bytes, "reverse")) reverse = kw.val.isTruthy();
        }
    }
    if (list.len <= 1) return;

    if (key_fn == null and list.kind == .packed_i64) {
        const s = list.i64Slice();
        if (reverse) {
            std.mem.sort(i64, s, {}, struct {
                fn cmp(_: void, a: i64, b: i64) bool {
                    return a > b;
                }
            }.cmp);
        } else {
            std.mem.sort(i64, s, {}, std.sort.asc(i64));
        }
        return;
    }

    const n = list.len;
    const pairs = try allocator.alloc(SortPair, n);
    defer allocator.free(pairs);
    const scratch = try allocator.alloc(SortPair, n);
    defer allocator.free(scratch);
    for (0..n) |i| {
        const v = list.get(i);
        const kv = if (key_fn) |kf| try callRuntimeValue(allocator, ctx, kf, &.{v}, &.{}) else v;
        pairs[i] = .{ .val = v, .key = kv };
    }
    try mergeSortPairs(ctx, pairs, scratch, reverse);
    for (0..n) |i| try list.set(allocator, i, pairs[i].val);
}

pub fn builtinSorted(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
    if (args.len < 1) return error.TypeError;
    const l = try collectIterable(allocator, ctx, args[0]);
    try sortPyListInPlace(allocator, ctx, l, kwargs);
    return Value{ .list = l };
}

pub fn builtinMap(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len < 2) return error.TypeError;
    const fn_val = args[0];
    const src_lists = try allocator.alloc(*PyList, args.len - 1);
    defer allocator.free(src_lists);
    var min_len: usize = std.math.maxInt(usize);
    for (args[1..], 0..) |it_arg, i| {
        src_lists[i] = try collectIterable(allocator, ctx, it_arg);
        min_len = @min(min_len, src_lists[i].len);
    }
    const gen = try value_mod.PyGenerator.init(allocator, "map");
    const call_args = try allocator.alloc(Value, src_lists.len);
    defer allocator.free(call_args);
    for (0..min_len) |idx| {
        for (src_lists, 0..) |sl, ai| call_args[ai] = sl.get(idx);
        const mapped = try callRuntimeValue(allocator, ctx, fn_val, call_args, &.{});
        try gen.items.append(allocator, mapped);
    }
    return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .generator = gen }) };
}

pub fn builtinFilter(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 2) return error.TypeError;
    const fn_val = args[0];
    const items = try collectIterable(allocator, ctx, args[1]);
    const gen = try value_mod.PyGenerator.init(allocator, "filter");
    for (0..items.len) |idx| {
        const it = items.get(idx);
        const keep = if (fn_val == .none)
            it.isTruthy()
        else
            (try callRuntimeValue(allocator, ctx, fn_val, &.{it}, &.{})).isTruthy();
        if (keep) try gen.items.append(allocator, it);
    }
    return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .generator = gen }) };
}

pub fn builtinNext(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len < 1 or args.len > 2) return error.TypeError;
    const target = args[0];
    const default_val = if (args.len == 2) args[1] else null;

    switch (target) {
        .iterator => |it| {
            if (it.next(allocator)) |v| return v;
            if (default_val) |d| return d;
            return error.StopIteration;
        },
        .generator => |g| {
            if (g.next()) |v| return v;
            if (default_val) |d| return d;
            return error.StopIteration;
        },
        .instance => {
            if (eval_callbacks) |cb| {
                if (resolveCtx(ctx)) |c| {
                    if (cb.getattr_fn(c, target, "__next__")) |nfn| {
                        return cb.call_fn(c, nfn, &.{}, &.{}) catch |err| switch (err) {
                            error.StopIteration => if (default_val) |d| d else error.StopIteration,
                            else => err,
                        };
                    } else |_| {}
                }
            }
            return error.TypeError;
        },
        else => return error.TypeError,
    }
}

pub fn builtinIter(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    const v = args[0];
    switch (v) {
        .iterator => return v,
        .generator => |g| return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .generator = g }) },
        .range => |r| return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .range = .{ .current = r.start, .stop = r.stop, .step = r.step } }) },
        .list => |l| return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .list = .{ .list = l, .index = 0 } }) },
        .tuple => |t| return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .tuple = .{ .items = t.items, .index = 0 } }) },
        .dict => |d| return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .dict = .{ .dict = d, .index = 0 } }) },
        .set => |s| return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .set = .{ .entries = s.entries.items, .index = 0 } }) },
        .string => |s| return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .string = .{ .str = s.bytes, .index = 0 } }) },
        .bytes => |b| return Value{ .iterator = try value_mod.PyIterator.init(allocator, .{ .bytes = .{ .data = b.bytes, .index = 0 } }) },
        .instance => {
            if (eval_callbacks) |cb| {
                if (resolveCtx(ctx)) |c| {
                    if (cb.getattr_fn(c, v, "__iter__")) |ifn| {
                        return cb.call_fn(c, ifn, &.{}, &.{});
                    } else |_| {}
                }
            }
            return error.TypeError;
        },
        else => return error.TypeError,
    }
}

pub fn builtinGetattr(allocator: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    _ = allocator;
    if (args.len < 2 or args.len > 3 or args[1] != .string) return error.TypeError;
    if (eval_callbacks) |cb| {
        if (resolveCtx(ctx)) |c| {
            return cb.getattr_fn(c, args[0], args[1].string.bytes) catch |err| switch (err) {
                error.AttributeError => if (args.len == 3) args[2] else error.AttributeError,
                else => err,
            };
        }
    }
    return error.AttributeError;
}

pub fn builtinHasattr(_: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 2 or args[1] != .string) return error.TypeError;
    if (eval_callbacks) |cb| {
        if (resolveCtx(ctx)) |c| {
            _ = cb.getattr_fn(c, args[0], args[1].string.bytes) catch return Value.makeBool(false);
            return Value.makeBool(true);
        }
    }
    return Value.makeBool(false);
}

pub fn builtinSetattr(_: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 3 or args[1] != .string) return error.TypeError;
    if (eval_callbacks) |cb| {
        if (resolveCtx(ctx)) |c| {
            try cb.setattr_fn(c, args[0], args[1].string.bytes, args[2]);
            return .none;
        }
    }
    return error.AttributeError;
}

pub fn builtinDelattr(_: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 2 or args[1] != .string) return error.TypeError;
    if (eval_callbacks) |cb| {
        if (resolveCtx(ctx)) |c| {
            try cb.delattr_fn(c, args[0], args[1].string.bytes);
            return .none;
        }
    }
    return error.AttributeError;
}

pub fn formatValue(allocator: Allocator, val: Value, spec: []const u8) ![]const u8 {
    if (spec.len == 0) return val.str(allocator);

    var s = spec;
    var fill: u8 = ' ';
    var align_ch: u8 = 0;
    var width: usize = 0;
    var zero_pad = false;
    var comma_sep = false;

    if (s.len >= 2 and (s[1] == '<' or s[1] == '>' or s[1] == '^')) {
        fill = s[0];
        align_ch = s[1];
        s = s[2..];
    } else if (s.len >= 1 and (s[0] == '<' or s[0] == '>' or s[0] == '^')) {
        align_ch = s[0];
        s = s[1..];
    }

    if (s.len > 0 and s[0] == '0') {
        zero_pad = true;
        fill = '0';
        s = s[1..];
    }

    var w_end: usize = 0;
    while (w_end < s.len and s[w_end] >= '0' and s[w_end] <= '9') : (w_end += 1) {}
    if (w_end > 0) {
        width = std.fmt.parseInt(usize, s[0..w_end], 10) catch 0;
        s = s[w_end..];
    }
    if (s.len > 0 and s[0] == ',') {
        comma_sep = true;
        s = s[1..];
    }

    var precision: ?usize = null;
    if (s.len > 0 and s[0] == '.') {
        s = s[1..];
        var p_end: usize = 0;
        while (p_end < s.len and s[p_end] >= '0' and s[p_end] <= '9') : (p_end += 1) {}
        precision = std.fmt.parseInt(usize, s[0..p_end], 10) catch 0;
        s = s[p_end..];
    }

    const type_ch: u8 = if (s.len > 0) s[s.len - 1] else 0;
    var core: []const u8 = "";
    const is_num = val == .int or val == .float or val == .bignum or val == .bool;

    if (type_ch == 'f' or type_ch == 'F' or type_ch == 'e' or type_ch == 'E' or type_ch == '%' or (type_ch == 0 and precision != null and val == .float)) {
        const p = precision orelse 6;
        const fv = val.asFloat() orelse return error.ValueError;
        var buf: std.ArrayList(u8) = .empty;
        const val_scaled = if (type_ch == '%') fv * 100.0 else fv;
        if (type_ch == 'e' or type_ch == 'E') {
            var tmp: [128]u8 = undefined;
            const raw = std.fmt.bufPrint(&tmp, "{e}", .{val_scaled}) catch try val.str(allocator);
            try buf.appendSlice(allocator, raw);
        } else {
            const mult = std.math.pow(f64, 10.0, @floatFromInt(p));
            const rounded = rint(@abs(val_scaled) * mult);
            const neg = val_scaled < 0.0;
            if (neg) try buf.append(allocator, '-');
            if (p == 0) {
                const iv: u64 = @intFromFloat(rounded);
                const raw = try std.fmt.allocPrint(allocator, "{d}", .{iv});
                try buf.appendSlice(allocator, raw);
            } else {
                const scaled_u: u64 = @intFromFloat(rounded);
                const mult_u: u64 = @intFromFloat(mult);
                const int_part = scaled_u / mult_u;
                const frac_part = scaled_u % mult_u;
                const int_s = try std.fmt.allocPrint(allocator, "{d}.", .{int_part});
                try buf.appendSlice(allocator, int_s);
                const frac_raw = try std.fmt.allocPrint(allocator, "{d}", .{frac_part});
                for (frac_raw.len..p) |_| try buf.append(allocator, '0');
                try buf.appendSlice(allocator, frac_raw);
            }
            if (type_ch == '%') try buf.append(allocator, '%');
        }
        core = try buf.toOwnedSlice(allocator);
    } else if (type_ch == 'x' or type_ch == 'X' or type_ch == 'b' or type_ch == 'o' or type_ch == 'd') {
        const iv = val.asInt() orelse return error.ValueError;
        const neg = iv < 0;
        const mag: u64 = if (neg) @intCast(-@as(i128, iv)) else @intCast(iv);
        var buf: [96]u8 = undefined;
        const digits = switch (type_ch) {
            'x' => std.fmt.bufPrint(&buf, "{x}", .{mag}) catch unreachable,
            'X' => std.fmt.bufPrint(&buf, "{X}", .{mag}) catch unreachable,
            'b' => std.fmt.bufPrint(&buf, "{b}", .{mag}) catch unreachable,
            'o' => std.fmt.bufPrint(&buf, "{o}", .{mag}) catch unreachable,
            else => std.fmt.bufPrint(&buf, "{d}", .{mag}) catch unreachable,
        };
        if (comma_sep and type_ch == 'd' and digits.len > 3) {
            var cbuf: std.ArrayList(u8) = .empty;
            if (neg) try cbuf.append(allocator, '-');
            for (digits, 0..) |ch, di| {
                if (di > 0 and (digits.len - di) % 3 == 0) try cbuf.append(allocator, ',');
                try cbuf.append(allocator, ch);
            }
            core = try cbuf.toOwnedSlice(allocator);
        } else {
            core = if (neg) try std.fmt.allocPrint(allocator, "-{s}", .{digits}) else try allocator.dupe(u8, digits);
        }
    } else {
        core = try val.str(allocator);
        if (comma_sep and val == .int) {
            const iv = val.int;
            const neg = iv < 0;
            const mag: u64 = if (neg) @intCast(-@as(i128, iv)) else @intCast(iv);
            var tmp: [64]u8 = undefined;
            const digits = std.fmt.bufPrint(&tmp, "{d}", .{mag}) catch unreachable;
            var cbuf: std.ArrayList(u8) = .empty;
            if (neg) try cbuf.append(allocator, '-');
            for (digits, 0..) |ch, di| {
                if (di > 0 and (digits.len - di) % 3 == 0) try cbuf.append(allocator, ',');
                try cbuf.append(allocator, ch);
            }
            core = try cbuf.toOwnedSlice(allocator);
        }
    }

    if (core.len >= width) return core;
    const pad_len = width - core.len;
    const eff_align: u8 = if (align_ch != 0) align_ch else if (is_num) '>' else '<';
    var out = try allocator.alloc(u8, width);
    if (eff_align == '<') {
        @memcpy(out[0..core.len], core);
        @memset(out[core.len..], fill);
    } else if (eff_align == '^') {
        const left_p = pad_len / 2;
        @memset(out[0..left_p], fill);
        @memcpy(out[left_p .. left_p + core.len], core);
        @memset(out[left_p + core.len ..], fill);
    } else {
        if (zero_pad and core.len > 0 and core[0] == '-') {
            out[0] = '-';
            @memset(out[1 .. 1 + pad_len], fill);
            @memcpy(out[1 + pad_len ..], core[1..]);
        } else {
            @memset(out[0..pad_len], fill);
            @memcpy(out[pad_len..], core);
        }
    }
    return out;
}

pub fn builtinFormat(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len < 1 or args.len > 2) return error.TypeError;
    const spec = if (args.len == 2 and args[1] == .string) args[1].string.bytes else "";
    return Value.makeString(allocator, try formatValue(allocator, args[0], spec));
}

// Module: math
fn asMathF64(v: Value) !f64 {
    return v.asFloat() orelse error.TypeError;
}

fn regUnaryMath(mod: *PyModule, allocator: Allocator, name: []const u8, comptime f_fn: *const fn (f64) f64) !void {
    const wrapped = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            return Value.makeFloat(f_fn(try asMathF64(args[0])));
        }
    }.call;
    const b = try allocator.create(PyBuiltin);
    b.* = .{ .name = name, .func = wrapped };
    try mod.attributes.put(name, Value{ .builtin = b });
}

pub fn makeMathModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "math");
    try mod.attributes.put("pi", Value.makeFloat(std.math.pi));
    try mod.attributes.put("e", Value.makeFloat(std.math.e));
    try mod.attributes.put("tau", Value.makeFloat(std.math.tau));
    try mod.attributes.put("inf", Value.makeFloat(std.math.inf(f64)));
    try mod.attributes.put("nan", Value.makeFloat(std.math.nan(f64)));

    try regUnaryMath(mod, allocator, "sqrt", struct {
        fn f(x: f64) f64 {
            return @sqrt(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "sin", struct {
        fn f(x: f64) f64 {
            return @sin(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "cos", struct {
        fn f(x: f64) f64 {
            return @cos(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "tan", struct {
        fn f(x: f64) f64 {
            return @tan(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "exp", struct {
        fn f(x: f64) f64 {
            return @exp(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "expm1", struct {
        fn f(x: f64) f64 {
            return std.math.expm1(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "log2", struct {
        fn f(x: f64) f64 {
            return @log2(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "log10", struct {
        fn f(x: f64) f64 {
            return @log10(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "asin", struct {
        fn f(x: f64) f64 {
            return std.math.asin(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "acos", struct {
        fn f(x: f64) f64 {
            return std.math.acos(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "atan", struct {
        fn f(x: f64) f64 {
            return std.math.atan(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "sinh", struct {
        fn f(x: f64) f64 {
            return std.math.sinh(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "cosh", struct {
        fn f(x: f64) f64 {
            return std.math.cosh(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "tanh", struct {
        fn f(x: f64) f64 {
            return std.math.tanh(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "fabs", struct {
        fn f(x: f64) f64 {
            return @abs(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "degrees", struct {
        fn f(x: f64) f64 {
            return std.math.radiansToDegrees(x);
        }
    }.f);
    try regUnaryMath(mod, allocator, "radians", struct {
        fn f(x: f64) f64 {
            return std.math.degreesToRadians(x);
        }
    }.f);

    const Extra = struct {
        fn floorFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            if (args[0] == .int) return args[0];
            return Value.makeInt(@intFromFloat(@floor(try asMathF64(args[0]))));
        }
        fn ceilFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            if (args[0] == .int) return args[0];
            return Value.makeInt(@intFromFloat(@ceil(try asMathF64(args[0]))));
        }
        fn truncFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            if (args[0] == .int) return args[0];
            return Value.makeInt(@intFromFloat(@trunc(try asMathF64(args[0]))));
        }
        fn logFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len == 1) return Value.makeFloat(@log(try asMathF64(args[0])));
            if (args.len == 2) return Value.makeFloat(@log(try asMathF64(args[0])) / @log(try asMathF64(args[1])));
            return error.TypeError;
        }
        fn atan2Fn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2) return error.TypeError;
            return Value.makeFloat(std.math.atan2(try asMathF64(args[0]), try asMathF64(args[1])));
        }
        fn hypotFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len == 0) return Value.makeFloat(0.0);
            var sum_sq: f64 = 0.0;
            for (args) |a| {
                const x = try asMathF64(a);
                sum_sq += x * x;
            }
            return Value.makeFloat(@sqrt(sum_sq));
        }
        fn gcdFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            var acc: u64 = 0;
            for (args) |a| {
                const iv = a.asInt() orelse return error.TypeError;
                const mag: u64 = @intCast(if (iv < 0) -@as(i128, iv) else iv);
                acc = if (acc == 0) mag else std.math.gcd(acc, mag);
            }
            return Value.makeInt(@intCast(acc));
        }
        fn lcmFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len == 0) return Value.makeInt(1);
            var acc: i64 = @intCast(@abs(args[0].asInt() orelse return error.TypeError));
            for (args[1..]) |a| {
                const mag: i64 = @intCast(@abs(a.asInt() orelse return error.TypeError));
                if (acc == 0 or mag == 0) {
                    acc = 0;
                } else {
                    const g: i64 = @intCast(std.math.gcd(@as(u64, @intCast(acc)), @as(u64, @intCast(mag))));
                    acc = @divExact(acc, g) * mag;
                }
            }
            return Value.makeInt(acc);
        }
        fn factFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const n = args[0].asInt() orelse return error.TypeError;
            if (n < 0) return error.ValueError;
            if (n <= 20) {
                var r: i64 = 1;
                var i: i64 = 2;
                while (i <= n) : (i += 1) r *= i;
                return Value.makeInt(r);
            }
            var m = try std.math.big.int.Managed.initSet(a, 1);
            var mul_m = try std.math.big.int.Managed.init(a);
            defer mul_m.deinit();
            var i: i64 = 2;
            while (i <= n) : (i += 1) {
                try mul_m.set(i);
                try m.mul(&m, &mul_m);
            }
            return Value{ .bignum = try PyBigInt.initFromManaged(a, m) };
        }
        fn combFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2) return error.TypeError;
            const n = args[0].asInt() orelse return error.TypeError;
            var k = args[1].asInt() orelse return error.TypeError;
            if (n < 0 or k < 0) return error.ValueError;
            if (k > n) return Value.makeInt(0);
            if (k > n - k) k = n - k;
            var res: i128 = 1;
            var i: i64 = 1;
            while (i <= k) : (i += 1) {
                res = @divExact(res * (n - k + i), i);
            }
            return Value.makeInt(@intCast(res));
        }
        fn isqrtFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const n = args[0].asInt() orelse return error.TypeError;
            if (n < 0) return error.ValueError;
            return Value.makeInt(@intCast(std.math.sqrt(@as(u64, @intCast(n)))));
        }
        fn isnanFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            return Value.makeBool(std.math.isNan(try asMathF64(args[0])));
        }
        fn isinfFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            return Value.makeBool(std.math.isInf(try asMathF64(args[0])));
        }
        fn isfiniteFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            return Value.makeBool(std.math.isFinite(try asMathF64(args[0])));
        }
        fn powFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2) return error.TypeError;
            return Value.makeFloat(std.math.pow(f64, try asMathF64(args[0]), try asMathF64(args[1])));
        }
        fn fmodFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2) return error.TypeError;
            const x = try asMathF64(args[0]);
            const y = try asMathF64(args[1]);
            if (y == 0.0) return error.ValueError;
            return Value.makeFloat(@rem(x, y));
        }
    };

    const extras = [_]struct { n: []const u8, f: value_mod.BuiltinFn }{
        .{ .n = "floor", .f = Extra.floorFn },
        .{ .n = "ceil", .f = Extra.ceilFn },
        .{ .n = "trunc", .f = Extra.truncFn },
        .{ .n = "log", .f = Extra.logFn },
        .{ .n = "atan2", .f = Extra.atan2Fn },
        .{ .n = "hypot", .f = Extra.hypotFn },
        .{ .n = "gcd", .f = Extra.gcdFn },
        .{ .n = "lcm", .f = Extra.lcmFn },
        .{ .n = "factorial", .f = Extra.factFn },
        .{ .n = "comb", .f = Extra.combFn },
        .{ .n = "isqrt", .f = Extra.isqrtFn },
        .{ .n = "isnan", .f = Extra.isnanFn },
        .{ .n = "isinf", .f = Extra.isinfFn },
        .{ .n = "isfinite", .f = Extra.isfiniteFn },
        .{ .n = "pow", .f = Extra.powFn },
        .{ .n = "fmod", .f = Extra.fmodFn },
    };
    for (extras) |ex| {
        const b = try allocator.create(PyBuiltin);
        b.* = .{ .name = ex.n, .func = ex.f };
        try mod.attributes.put(ex.n, Value{ .builtin = b });
    }

    return Value{ .module = mod };
}

// Module: time
pub fn makeTimeModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "time");

    const time_time = struct {
        fn call(_: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            var ts: std.posix.system.timespec = undefined;
            _ = std.posix.system.clock_gettime(std.posix.system.CLOCK.REALTIME, &ts);
            const secs: f64 = @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
            return Value.makeFloat(secs);
        }
    }.call;
    const b_time = try allocator.create(PyBuiltin);
    b_time.* = .{ .name = "time", .func = time_time };
    try mod.attributes.put("time", Value{ .builtin = b_time });

    const time_perf = struct {
        fn call(_: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            var ts: std.posix.system.timespec = undefined;
            _ = std.posix.system.clock_gettime(std.posix.system.CLOCK.MONOTONIC, &ts);
            const secs: f64 = @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
            return Value.makeFloat(secs);
        }
    }.call;
    const b_perf = try allocator.create(PyBuiltin);
    b_perf.* = .{ .name = "perf_counter", .func = time_perf };
    try mod.attributes.put("perf_counter", Value{ .builtin = b_perf });

    const time_sleep = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const secs = if (args[0] == .float) args[0].float else @as(f64, @floatFromInt(args[0].int));
            const total_ns: u64 = @intFromFloat(secs * 1e9);
            var req = std.posix.system.timespec{
                .sec = @intCast(total_ns / 1_000_000_000),
                .nsec = @intCast(total_ns % 1_000_000_000),
            };
            var rem: std.posix.system.timespec = undefined;
            _ = std.posix.system.nanosleep(&req, &rem);
            return .none;
        }
    }.call;
    const b_sleep = try allocator.create(PyBuiltin);
    b_sleep.* = .{ .name = "sleep", .func = time_sleep };
    try mod.attributes.put("sleep", Value{ .builtin = b_sleep });

    return Value{ .module = mod };
}

pub fn builtinExit(_: Allocator, _: ?*anyopaque, exit_args: []const Value, _: []const DictEntry) anyerror!Value {
    const code: u8 = if (exit_args.len > 0 and exit_args[0] == .int) @intCast(exit_args[0].int) else 0;
    std.process.exit(code);
}

// Module: sys
pub fn makeSysModule(allocator: Allocator, args: []const [:0]const u8) !Value {
    const mod = try PyModule.init(allocator, "sys");
    try mod.attributes.put("version", try Value.makeString(allocator, "3.14.0 (Zython Zig runtime)"));
    try mod.attributes.put("platform", try Value.makeString(allocator, "linux"));
    try mod.attributes.put("byteorder", try Value.makeString(allocator, "little"));
    try mod.attributes.put("maxsize", Value.makeInt(std.math.maxInt(i64)));

    const py_argv = try PyList.init(allocator);
    for (args) |arg| {
        const py_arg = try Value.makeString(allocator, arg);
        try py_argv.append(allocator, py_arg);
    }
    try mod.attributes.put("argv", Value{ .list = py_argv });

    const b_exit = try allocator.create(PyBuiltin);
    b_exit.* = .{ .name = "exit", .func = builtinExit };
    try mod.attributes.put("exit", Value{ .builtin = b_exit });

    const get_reclim = struct {
        fn call(_: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            return Value.makeInt(1000);
        }
    }.call;
    const b_reclim = try allocator.create(PyBuiltin);
    b_reclim.* = .{ .name = "getrecursionlimit", .func = get_reclim };
    try mod.attributes.put("getrecursionlimit", Value{ .builtin = b_reclim });

    const makeStreamFile = struct {
        fn build(a: Allocator, path: []const u8, file_ptr: ?*std.c.FILE) !Value {
            const pf = try a.create(value_mod.PyFile);
            pf.* = .{
                .path = path,
                .mode = "w",
                .handle = file_ptr,
                .is_closed = false,
                .allocator = a,
            };
            return Value{ .file = pf };
        }
    }.build;
    const c_streams = struct {
        extern "c" var stdout: ?*std.c.FILE;
        extern "c" var stderr: ?*std.c.FILE;
    };
    _ = makeStreamFile;
    _ = c_streams;
    // Provide lightweight sys.stdout / sys.stderr objects with write() and flush()
    const makeStreamMod = struct {
        fn writeOut(_: Allocator, _: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
            if (av.len != 1 or av[0] != .string) return error.TypeError;
            writeStdout(av[0].string.bytes);
            return Value.makeInt(@intCast(av[0].string.bytes.len));
        }
        fn writeErr(_: Allocator, _: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
            if (av.len != 1 or av[0] != .string) return error.TypeError;
            _ = std.posix.system.write(2, av[0].string.bytes.ptr, av[0].string.bytes.len);
            return Value.makeInt(@intCast(av[0].string.bytes.len));
        }
        fn noopFlush(_: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            return .none;
        }
        fn build(a: Allocator, name: []const u8, w_fn: value_mod.BuiltinFn) !Value {
            const m = try PyModule.init(a, name);
            const bw = try a.create(PyBuiltin);
            bw.* = .{ .name = "write", .func = w_fn };
            try m.attributes.put("write", Value{ .builtin = bw });
            const bf = try a.create(PyBuiltin);
            bf.* = .{ .name = "flush", .func = noopFlush };
            try m.attributes.put("flush", Value{ .builtin = bf });
            return Value{ .module = m };
        }
    };
    try mod.attributes.put("stdout", try makeStreamMod.build(allocator, "stdout", makeStreamMod.writeOut));
    try mod.attributes.put("stderr", try makeStreamMod.build(allocator, "stderr", makeStreamMod.writeErr));

    return Value{ .module = mod };
}

// Module: asyncio
pub fn makeAsyncioModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "asyncio");

    const asyncio_run = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            if (args[0] == .coroutine) {
                return args[0].coroutine.result;
            }
            return args[0];
        }
    }.call;
    const b_run = try allocator.create(PyBuiltin);
    b_run.* = .{ .name = "run", .func = asyncio_run };
    try mod.attributes.put("run", Value{ .builtin = b_run });

    const asyncio_sleep = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const secs = if (args[0] == .float) args[0].float else @as(f64, @floatFromInt(args[0].int));
            const total_ns: u64 = @intFromFloat(secs * 1e9);
            var req = std.posix.system.timespec{
                .sec = @intCast(total_ns / 1_000_000_000),
                .nsec = @intCast(total_ns % 1_000_000_000),
            };
            var rem: std.posix.system.timespec = undefined;
            _ = std.posix.system.nanosleep(&req, &rem);
            return .none;
        }
    }.call;
    const b_sleep = try allocator.create(PyBuiltin);
    b_sleep.* = .{ .name = "sleep", .func = asyncio_sleep };
    try mod.attributes.put("sleep", Value{ .builtin = b_sleep });

    return Value{ .module = mod };
}

// Module: threading
pub fn makeThreadingModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "threading");

    const thread_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            value_mod.threading_active.store(true, .release);
            var target: Value = .none;
            var thread_args: []const Value = &.{};
            var name: []const u8 = "Thread";
            var daemon: bool = false;

            for (kwargs) |kw| {
                if (kw.key == .string) {
                    if (std.mem.eql(u8, kw.key.string.bytes, "target")) {
                        target = kw.val;
                    } else if (std.mem.eql(u8, kw.key.string.bytes, "args")) {
                        if (kw.val == .tuple) {
                            thread_args = kw.val.tuple.items;
                        } else if (kw.val == .list) {
                            thread_args = try kw.val.list.asGenericSlice(a);
                        }
                    } else if (std.mem.eql(u8, kw.key.string.bytes, "name") and kw.val == .string) {
                        name = kw.val.string.bytes;
                    } else if (std.mem.eql(u8, kw.key.string.bytes, "daemon") and kw.val == .bool) {
                        daemon = kw.val.bool;
                    }
                }
            }

            if (target == .none and args.len > 0) {
                target = args[0];
            }
            if (thread_args.len == 0 and args.len > 1) {
                if (args[1] == .tuple) {
                    thread_args = args[1].tuple.items;
                } else if (args[1] == .list) {
                    thread_args = try args[1].list.asGenericSlice(a);
                }
            }

            var th = try value_mod.PyThread.init(a, name, 1, target, thread_args);
            th.daemon = daemon;
            return Value{ .thread = th };
        }
    }.call;
    const b_thread = try allocator.create(PyBuiltin);
    b_thread.* = .{ .name = "Thread", .func = thread_ctor };
    try mod.attributes.put("Thread", Value{ .builtin = b_thread });

    const lock_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            value_mod.threading_active.store(true, .release);
            const l = try value_mod.PyLock.init(a, false);
            return Value{ .lock = l };
        }
    }.call;
    const b_lock = try allocator.create(PyBuiltin);
    b_lock.* = .{ .name = "Lock", .func = lock_ctor };
    try mod.attributes.put("Lock", Value{ .builtin = b_lock });

    const rlock_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            value_mod.threading_active.store(true, .release);
            const l = try value_mod.PyLock.init(a, true);
            return Value{ .lock = l };
        }
    }.call;
    const b_rlock = try allocator.create(PyBuiltin);
    b_rlock.* = .{ .name = "RLock", .func = rlock_ctor };
    try mod.attributes.put("RLock", Value{ .builtin = b_rlock });

    const sem_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            value_mod.threading_active.store(true, .release);
            var val: i64 = 1;
            if (args.len > 0 and args[0] == .int) {
                val = args[0].int;
            }
            for (kwargs) |kw| {
                if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, "value") and kw.val == .int) {
                    val = kw.val.int;
                }
            }
            const s = try value_mod.PySemaphore.init(a, val);
            return Value{ .semaphore = s };
        }
    }.call;
    const b_sem = try allocator.create(PyBuiltin);
    b_sem.* = .{ .name = "Semaphore", .func = sem_ctor };
    try mod.attributes.put("Semaphore", Value{ .builtin = b_sem });

    const event_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            value_mod.threading_active.store(true, .release);
            const ev = try value_mod.PyEvent.init(a);
            return Value{ .event = ev };
        }
    }.call;
    const b_event = try allocator.create(PyBuiltin);
    b_event.* = .{ .name = "Event", .func = event_ctor };
    try mod.attributes.put("Event", Value{ .builtin = b_event });

    const cur_thread = struct {
        fn call(a: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            const main_th = try value_mod.PyThread.init(a, "MainThread", 0, .none, &.{});
            main_th.is_alive = true;
            return Value{ .thread = main_th };
        }
    }.call;
    const b_cur = try allocator.create(PyBuiltin);
    b_cur.* = .{ .name = "current_thread", .func = cur_thread };
    try mod.attributes.put("current_thread", Value{ .builtin = b_cur });

    const active_cnt = struct {
        fn call(_: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            return Value.makeInt(1);
        }
    }.call;
    const b_cnt = try allocator.create(PyBuiltin);
    b_cnt.* = .{ .name = "active_count", .func = active_cnt };
    try mod.attributes.put("active_count", Value{ .builtin = b_cnt });

    const get_ident_fn = struct {
        fn call(_: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            return Value.makeInt(@intCast(std.Thread.getCurrentId()));
        }
    }.call;
    const b_ident = try allocator.create(PyBuiltin);
    b_ident.* = .{ .name = "get_ident", .func = get_ident_fn };
    try mod.attributes.put("get_ident", Value{ .builtin = b_ident });

    return Value{ .module = mod };
}

// Module: concurrent.futures
pub fn makeConcurrentFuturesModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "concurrent.futures");

    const pool_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            value_mod.threading_active.store(true, .release);
            var max_w: usize = 4;
            if (args.len > 0 and args[0] == .int) {
                max_w = @intCast(@max(1, args[0].int));
            }
            for (kwargs) |kw| {
                if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, "max_workers")) {
                    if (kw.val == .int) {
                        max_w = @intCast(@max(1, kw.val.int));
                    }
                }
            }
            const p = try value_mod.PyThreadPool.init(a, max_w);
            return Value{ .thread_pool = p };
        }
    }.call;

    const b_pool = try allocator.create(PyBuiltin);
    b_pool.* = .{ .name = "ThreadPoolExecutor", .func = pool_ctor };
    try mod.attributes.put("ThreadPoolExecutor", Value{ .builtin = b_pool });

    const as_completed_fn = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            var fut_list: std.ArrayList(Value) = .empty;
            defer fut_list.deinit(a);
            switch (args[0]) {
                .list => |l| {
                    for (0..l.len) |idx| try fut_list.append(a, l.get(idx));
                },
                .tuple => |t| try fut_list.appendSlice(a, t.items),
                else => return error.TypeError,
            }
            const res = try value_mod.PyList.init(a);
            for (fut_list.items) |item| {
                if (item == .future) {
                    _ = item.future.event.wait();
                    try res.append(a, item);
                }
            }
            return Value{ .list = res };
        }
    }.call;
    const b_ac = try allocator.create(PyBuiltin);
    b_ac.* = .{ .name = "as_completed", .func = as_completed_fn };
    try mod.attributes.put("as_completed", Value{ .builtin = b_ac });

    const fut_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            const f = try value_mod.PyFuture.init(a);
            return Value{ .future = f };
        }
    }.call;
    const b_fut = try allocator.create(PyBuiltin);
    b_fut.* = .{ .name = "Future", .func = fut_ctor };
    try mod.attributes.put("Future", Value{ .builtin = b_fut });

    return Value{ .module = mod };
}

// Module: ctypes
pub fn makeCtypesModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "ctypes");

    // CDLL constructor
    const cdll_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const path_str = try args[0].str(a);
            const dyn_lib = std.DynLib.open(path_str) catch {
                return error.OSError;
            };
            const c_dll = try value_mod.PyCDll.init(a, path_str, dyn_lib);
            return Value{ .c_dll = c_dll };
        }
    }.call;
    const b_cdll = try allocator.create(PyBuiltin);
    b_cdll.* = .{ .name = "CDLL", .func = cdll_ctor };
    try mod.attributes.put("CDLL", Value{ .builtin = b_cdll });

    // cdll accessor (with LoadLibrary method)
    const cdll_obj = try PyModule.init(allocator, "cdll");
    const load_lib = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const path_str = try args[0].str(a);
            const dyn_lib = std.DynLib.open(path_str) catch {
                return error.OSError;
            };
            const c_dll = try value_mod.PyCDll.init(a, path_str, dyn_lib);
            return Value{ .c_dll = c_dll };
        }
    }.call;
    const b_load = try allocator.create(PyBuiltin);
    b_load.* = .{ .name = "LoadLibrary", .func = load_lib };
    try cdll_obj.attributes.put("LoadLibrary", Value{ .builtin = b_load });
    try mod.attributes.put("cdll", Value{ .module = cdll_obj });

    // C types
    try mod.attributes.put("c_void", Value{ .c_type = .c_void });
    try mod.attributes.put("c_bool", Value{ .c_type = .c_bool });
    try mod.attributes.put("c_byte", Value{ .c_type = .c_byte });
    try mod.attributes.put("c_char", Value{ .c_type = .c_char });
    try mod.attributes.put("c_short", Value{ .c_type = .c_short });
    try mod.attributes.put("c_int", Value{ .c_type = .c_int });
    try mod.attributes.put("c_int32", Value{ .c_type = .c_int });
    try mod.attributes.put("c_long", Value{ .c_type = .c_long });
    try mod.attributes.put("c_int64", Value{ .c_type = .c_long });
    try mod.attributes.put("c_longlong", Value{ .c_type = .c_longlong });
    try mod.attributes.put("c_size_t", Value{ .c_type = .c_size_t });
    try mod.attributes.put("c_float", Value{ .c_type = .c_float });
    try mod.attributes.put("c_double", Value{ .c_type = .c_double });
    try mod.attributes.put("c_char_p", Value{ .c_type = .c_char_p });
    try mod.attributes.put("c_void_p", Value{ .c_type = .c_void_p });

    // sizeof(ctype)
    const sizeof_fn = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            if (args[0] == .c_type) {
                return Value.makeInt(@intCast(args[0].c_type.size()));
            }
            return Value.makeInt(8);
        }
    }.call;
    const b_sizeof = try allocator.create(PyBuiltin);
    b_sizeof.* = .{ .name = "sizeof", .func = sizeof_fn };
    try mod.attributes.put("sizeof", Value{ .builtin = b_sizeof });

    // byref(val)
    const byref_fn = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            return args[0];
        }
    }.call;
    const b_byref = try allocator.create(PyBuiltin);
    b_byref.* = .{ .name = "byref", .func = byref_fn };
    try mod.attributes.put("byref", Value{ .builtin = b_byref });
    try mod.attributes.put("pointer", Value{ .builtin = b_byref });

    return Value{ .module = mod };
}

pub fn builtinOpen(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len < 1 or args.len > 3) return error.TypeError;
    const path = try args[0].str(allocator);
    const mode = if (args.len > 1) try args[1].str(allocator) else "r";
    const py_file = try value_mod.PyFile.open(allocator, path, mode);
    return Value{ .file = py_file };
}

pub fn makeOsPathModule(allocator: Allocator) anyerror!Value {
    const mod = try PyModule.init(allocator, "path");

    const path_exists = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const p = try args[0].str(a);
            const p_z = try a.allocSentinel(u8, p.len, 0);
            defer a.free(p_z);
            @memcpy(p_z, p);
            const res = std.c.access(p_z.ptr, 0);
            return Value.makeBool(res == 0);
        }
    }.call;
    const b_exists = try allocator.create(PyBuiltin);
    b_exists.* = .{ .name = "exists", .func = path_exists };
    try mod.attributes.put("exists", Value{ .builtin = b_exists });

    const path_isfile = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const p = try args[0].str(a);
            const p_z = try a.allocSentinel(u8, p.len, 0);
            defer a.free(p_z);
            @memcpy(p_z, p);

            // If it can be opened as a directory, it's not a regular file
            const d = std.c.opendir(p_z.ptr);
            if (d != null) {
                _ = std.c.closedir(d.?);
                return Value.makeBool(false);
            }

            const f = std.c.fopen(p_z.ptr, "r");
            if (f != null) {
                _ = std.c.fclose(f.?);
                return Value.makeBool(true);
            }
            return Value.makeBool(false);
        }
    }.call;
    const b_isfile = try allocator.create(PyBuiltin);
    b_isfile.* = .{ .name = "isfile", .func = path_isfile };
    try mod.attributes.put("isfile", Value{ .builtin = b_isfile });

    const path_isdir = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const p = try args[0].str(a);
            const p_z = try a.allocSentinel(u8, p.len, 0);
            defer a.free(p_z);
            @memcpy(p_z, p);
            const d = std.c.opendir(p_z.ptr);
            if (d != null) {
                _ = std.c.closedir(d.?);
                return Value.makeBool(true);
            }
            return Value.makeBool(false);
        }
    }.call;
    const b_isdir = try allocator.create(PyBuiltin);
    b_isdir.* = .{ .name = "isdir", .func = path_isdir };
    try mod.attributes.put("isdir", Value{ .builtin = b_isdir });

    const path_join = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            var buf: std.ArrayList(u8) = .empty;
            for (args, 0..) |arg, i| {
                const s = try arg.str(a);
                if (i > 0 and buf.items.len > 0 and buf.items[buf.items.len - 1] != '/' and s.len > 0 and s[0] != '/') {
                    try buf.append(a, '/');
                }
                try buf.appendSlice(a, s);
            }
            return Value.makeString(a, try buf.toOwnedSlice(a));
        }
    }.call;
    const b_join = try allocator.create(PyBuiltin);
    b_join.* = .{ .name = "join", .func = path_join };
    try mod.attributes.put("join", Value{ .builtin = b_join });

    const path_basename = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const s = try args[0].str(a);
            if (std.mem.lastIndexOfScalar(u8, s, '/')) |idx| {
                return Value.makeString(a, s[idx + 1 ..]);
            }
            return Value.makeString(a, s);
        }
    }.call;
    const b_base = try allocator.create(PyBuiltin);
    b_base.* = .{ .name = "basename", .func = path_basename };
    try mod.attributes.put("basename", Value{ .builtin = b_base });

    const path_dirname = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const s = try args[0].str(a);
            if (std.mem.lastIndexOfScalar(u8, s, '/')) |idx| {
                if (idx == 0) return Value.makeString(a, "/");
                return Value.makeString(a, s[0..idx]);
            }
            return Value.makeString(a, "");
        }
    }.call;
    const b_dir = try allocator.create(PyBuiltin);
    b_dir.* = .{ .name = "dirname", .func = path_dirname };
    try mod.attributes.put("dirname", Value{ .builtin = b_dir });

    const path_split = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const s = try args[0].str(a);
            var dir: []const u8 = "";
            var base: []const u8 = s;
            if (std.mem.lastIndexOfScalar(u8, s, '/')) |idx| {
                dir = if (idx == 0) "/" else s[0..idx];
                base = s[idx + 1 ..];
            }
            const tup = try a.create(value_mod.PyTuple);
            const items = try a.alloc(Value, 2);
            items[0] = try Value.makeString(a, dir);
            items[1] = try Value.makeString(a, base);
            tup.* = .{ .items = items };
            return Value{ .tuple = tup };
        }
    }.call;
    const b_split = try allocator.create(PyBuiltin);
    b_split.* = .{ .name = "split", .func = path_split };
    try mod.attributes.put("split", Value{ .builtin = b_split });

    const path_splitext = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const s = try args[0].str(a);
            var root: []const u8 = s;
            var ext: []const u8 = "";
            if (std.mem.lastIndexOfScalar(u8, s, '.')) |idx| {
                root = s[0..idx];
                ext = s[idx..];
            }
            const tup = try a.create(value_mod.PyTuple);
            const items = try a.alloc(Value, 2);
            items[0] = try Value.makeString(a, root);
            items[1] = try Value.makeString(a, ext);
            tup.* = .{ .items = items };
            return Value{ .tuple = tup };
        }
    }.call;
    const b_splitext = try allocator.create(PyBuiltin);
    b_splitext.* = .{ .name = "splitext", .func = path_splitext };
    try mod.attributes.put("splitext", Value{ .builtin = b_splitext });

    return Value{ .module = mod };
}

pub fn makeOsModule(allocator: Allocator) anyerror!Value {
    const mod = try PyModule.init(allocator, "os");
    try mod.attributes.put("name", try Value.makeString(allocator, "posix"));

    const path_mod = try makeOsPathModule(allocator);
    try mod.attributes.put("path", path_mod);

    const os_getcwd = struct {
        fn call(a: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            var buf: [4096]u8 = undefined;
            const res = std.c.getcwd(&buf, 4096);
            if (res == null) return error.OSError;
            const len = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
            return Value.makeOwnedString(a, buf[0..len]);
        }
    }.call;
    const b_getcwd = try allocator.create(PyBuiltin);
    b_getcwd.* = .{ .name = "getcwd", .func = os_getcwd };
    try mod.attributes.put("getcwd", Value{ .builtin = b_getcwd });

    const os_chdir = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const p = try args[0].str(a);
            const p_z = try a.allocSentinel(u8, p.len, 0);
            defer a.free(p_z);
            @memcpy(p_z, p);
            if (std.c.chdir(p_z.ptr) != 0) return error.OSError;
            return .none;
        }
    }.call;
    const b_chdir = try allocator.create(PyBuiltin);
    b_chdir.* = .{ .name = "chdir", .func = os_chdir };
    try mod.attributes.put("chdir", Value{ .builtin = b_chdir });

    const os_listdir = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            const p = if (args.len > 0) try args[0].str(a) else ".";
            const p_z = try a.allocSentinel(u8, p.len, 0);
            defer a.free(p_z);
            @memcpy(p_z, p);

            const dir = std.c.opendir(p_z.ptr);
            if (dir == null) return error.OSError;
            defer _ = std.c.closedir(dir.?);

            const py_list = try PyList.init(a);
            while (true) {
                const entry = std.c.readdir(dir.?);
                if (entry == null) break;
                const d_name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.?.name)));
                if (std.mem.eql(u8, d_name, ".") or std.mem.eql(u8, d_name, "..")) continue;
                const str_val = try Value.makeString(a, d_name);
                try py_list.append(a, str_val);
            }
            return Value{ .list = py_list };
        }
    }.call;
    const b_listdir = try allocator.create(PyBuiltin);
    b_listdir.* = .{ .name = "listdir", .func = os_listdir };
    try mod.attributes.put("listdir", Value{ .builtin = b_listdir });

    const os_mkdir = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const p = try args[0].str(a);
            const p_z = try a.allocSentinel(u8, p.len, 0);
            defer a.free(p_z);
            @memcpy(p_z, p);
            if (std.c.mkdir(p_z.ptr, 0o777) != 0) return error.OSError;
            return .none;
        }
    }.call;
    const b_mkdir = try allocator.create(PyBuiltin);
    b_mkdir.* = .{ .name = "mkdir", .func = os_mkdir };
    try mod.attributes.put("mkdir", Value{ .builtin = b_mkdir });

    const os_remove = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const p = try args[0].str(a);
            const p_z = try a.allocSentinel(u8, p.len, 0);
            defer a.free(p_z);
            @memcpy(p_z, p);
            if (std.c.unlink(p_z.ptr) != 0) return error.OSError;
            return .none;
        }
    }.call;
    const b_remove = try allocator.create(PyBuiltin);
    b_remove.* = .{ .name = "remove", .func = os_remove };
    try mod.attributes.put("remove", Value{ .builtin = b_remove });
    try mod.attributes.put("unlink", Value{ .builtin = b_remove });

    const os_rmdir = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const p = try args[0].str(a);
            const p_z = try a.allocSentinel(u8, p.len, 0);
            defer a.free(p_z);
            @memcpy(p_z, p);
            if (std.c.rmdir(p_z.ptr) != 0) return error.OSError;
            return .none;
        }
    }.call;
    const b_rmdir = try allocator.create(PyBuiltin);
    b_rmdir.* = .{ .name = "rmdir", .func = os_rmdir };
    try mod.attributes.put("rmdir", Value{ .builtin = b_rmdir });

    const os_rename = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2) return error.TypeError;
            const src = try args[0].str(a);
            const dst = try args[1].str(a);
            const src_z = try a.allocSentinel(u8, src.len, 0);
            defer a.free(src_z);
            @memcpy(src_z, src);
            const dst_z = try a.allocSentinel(u8, dst.len, 0);
            defer a.free(dst_z);
            @memcpy(dst_z, dst);
            if (std.c.rename(src_z.ptr, dst_z.ptr) != 0) return error.OSError;
            return .none;
        }
    }.call;
    const b_rename = try allocator.create(PyBuiltin);
    b_rename.* = .{ .name = "rename", .func = os_rename };
    try mod.attributes.put("rename", Value{ .builtin = b_rename });

    const os_system = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const cmd = try args[0].str(a);
            const cmd_z = try a.allocSentinel(u8, cmd.len, 0);
            defer a.free(cmd_z);
            @memcpy(cmd_z, cmd);
            const res = system(cmd_z.ptr);
            return Value.makeInt(res);
        }
    }.call;
    const b_system = try allocator.create(PyBuiltin);
    b_system.* = .{ .name = "system", .func = os_system };
    try mod.attributes.put("system", Value{ .builtin = b_system });

    const os_getenv = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const k = try args[0].str(a);
            const k_z = try a.allocSentinel(u8, k.len, 0);
            defer a.free(k_z);
            @memcpy(k_z, k);
            const res = std.c.getenv(k_z.ptr);
            if (res) |val_ptr| {
                const val_slice = std.mem.span(val_ptr);
                return Value.makeString(a, val_slice);
            }
            if (args.len > 1) return args[1];
            return .none;
        }
    }.call;
    const b_getenv = try allocator.create(PyBuiltin);
    b_getenv.* = .{ .name = "getenv", .func = os_getenv };
    try mod.attributes.put("getenv", Value{ .builtin = b_getenv });

    // os.environ dict
    const env_dict = try PyDict.init(allocator);
    var ep = environ;
    while (ep[0]) |entry_ptr| : (ep += 1) {
        const entry = std.mem.span(entry_ptr);
        if (std.mem.indexOfScalar(u8, entry, '=')) |eq| {
            const k = entry[0..eq];
            const v = entry[eq + 1 ..];
            const k_val = try Value.makeString(allocator, k);
            const v_val = try Value.makeString(allocator, v);
            try env_dict.put(allocator, k_val, v_val);
        }
    }
    try mod.attributes.put("environ", Value{ .dict = env_dict });

    return Value{ .module = mod };
}

pub fn makeSocketModule(allocator: Allocator) anyerror!Value {
    const mod = try PyModule.init(allocator, "socket");

    try mod.attributes.put("AF_INET", Value.makeInt(2));
    try mod.attributes.put("SOCK_STREAM", Value.makeInt(1));
    try mod.attributes.put("SOCK_DGRAM", Value.makeInt(2));
    try mod.attributes.put("SOL_SOCKET", Value.makeInt(1));
    try mod.attributes.put("SO_REUSEADDR", Value.makeInt(2));

    const sock_ctor = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            const family: i32 = if (args.len > 0 and args[0] == .int) @intCast(args[0].int) else 2;
            const sock_type: i32 = if (args.len > 1 and args[1] == .int) @intCast(args[1].int) else 1;
            const proto: i32 = if (args.len > 2 and args[2] == .int) @intCast(args[2].int) else 0;
            const s = try value_mod.PySocket.create(a, family, sock_type, proto);
            return Value{ .socket = s };
        }
    }.call;
    const b_sock = try allocator.create(PyBuiltin);
    b_sock.* = .{ .name = "socket", .func = sock_ctor };
    try mod.attributes.put("socket", Value{ .builtin = b_sock });

    const get_host = struct {
        fn call(a: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            return Value.makeString(a, "localhost");
        }
    }.call;
    const b_host = try allocator.create(PyBuiltin);
    b_host.* = .{ .name = "gethostname", .func = get_host };
    try mod.attributes.put("gethostname", Value{ .builtin = b_host });

    return Value{ .module = mod };
}

pub fn makeJsonModule(allocator: Allocator) anyerror!Value {
    const mod = try PyModule.init(allocator, "json");

    const json_dumps = struct {
        fn dumpVal(a: Allocator, val: Value, buf: *std.ArrayList(u8)) anyerror!void {
            switch (val) {
                .none => try buf.appendSlice(a, "null"),
                .bool => |b| try buf.appendSlice(a, if (b) "true" else "false"),
                .int => |i| {
                    var b: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&b, "{d}", .{i}) catch unreachable;
                    try buf.appendSlice(a, s);
                },
                .bignum => |bn| {
                    const s = try bn.toString(a);
                    try buf.appendSlice(a, s);
                },
                .float => |f| {
                    const s = try Value.formatPythonFloat(a, f);
                    try buf.appendSlice(a, s);
                },
                .string => |s| {
                    try buf.append(a, '"');
                    for (s.bytes) |c| {
                        switch (c) {
                            '"' => try buf.appendSlice(a, "\\\""),
                            '\\' => try buf.appendSlice(a, "\\\\"),
                            '\n' => try buf.appendSlice(a, "\\n"),
                            '\r' => try buf.appendSlice(a, "\\r"),
                            '\t' => try buf.appendSlice(a, "\\t"),
                            else => try buf.append(a, c),
                        }
                    }
                    try buf.append(a, '"');
                },
                .list => |l| {
                    try buf.append(a, '[');
                    for (0..l.len) |idx| {
                        if (idx > 0) try buf.appendSlice(a, ", ");
                        try dumpVal(a, l.get(idx), buf);
                    }
                    try buf.append(a, ']');
                },
                .tuple => |t| {
                    try buf.append(a, '[');
                    for (t.items, 0..) |it, idx| {
                        if (idx > 0) try buf.appendSlice(a, ", ");
                        try dumpVal(a, it, buf);
                    }
                    try buf.append(a, ']');
                },
                .dict => |d| {
                    try buf.append(a, '{');
                    var first = true;
                    for (d.entries.items) |entry| {
                        if (!entry.occupied) continue;
                        if (!first) try buf.appendSlice(a, ", ");
                        first = false;
                        try buf.append(a, '"');
                        const k_str = try entry.key.str(a);
                        for (k_str) |kc| {
                            switch (kc) {
                                '"' => try buf.appendSlice(a, "\\\""),
                                '\\' => try buf.appendSlice(a, "\\\\"),
                                '\n' => try buf.appendSlice(a, "\\n"),
                                '\r' => try buf.appendSlice(a, "\\r"),
                                '\t' => try buf.appendSlice(a, "\\t"),
                                else => try buf.append(a, kc),
                            }
                        }
                        try buf.appendSlice(a, "\": ");
                        try dumpVal(a, entry.val, buf);
                    }
                    try buf.append(a, '}');
                },
                else => {
                    const s = try val.str(a);
                    try buf.append(a, '"');
                    try buf.appendSlice(a, s);
                    try buf.append(a, '"');
                },
            }
        }

        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            var buf: std.ArrayList(u8) = .empty;
            try dumpVal(a, args[0], &buf);
            return Value.makeString(a, try buf.toOwnedSlice(a));
        }
    }.call;
    const b_dumps = try allocator.create(PyBuiltin);
    b_dumps.* = .{ .name = "dumps", .func = json_dumps };
    try mod.attributes.put("dumps", Value{ .builtin = b_dumps });

    const json_loads = struct {
        const Parser = struct {
            src: []const u8,
            pos: usize = 0,
            alloc: Allocator,

            fn skipWs(self: *@This()) void {
                while (self.pos < self.src.len) {
                    const c = self.src[self.pos];
                    if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                        self.pos += 1;
                    } else break;
                }
            }

            fn peek(self: *@This()) ?u8 {
                self.skipWs();
                if (self.pos >= self.src.len) return null;
                return self.src[self.pos];
            }

            fn parseVal(self: *@This()) anyerror!Value {
                self.skipWs();
                if (self.pos >= self.src.len) return error.ValueError;
                const c = self.src[self.pos];
                if (c == '{') return self.parseObj();
                if (c == '[') return self.parseArr();
                if (c == '"') return self.parseStr();
                if (c == 't' and std.mem.startsWith(u8, self.src[self.pos..], "true")) {
                    self.pos += 4;
                    return Value.makeBool(true);
                }
                if (c == 'f' and std.mem.startsWith(u8, self.src[self.pos..], "false")) {
                    self.pos += 5;
                    return Value.makeBool(false);
                }
                if (c == 'n' and std.mem.startsWith(u8, self.src[self.pos..], "null")) {
                    self.pos += 4;
                    return Value.none;
                }
                if (c == '-' or (c >= '0' and c <= '9')) return self.parseNum();
                return error.ValueError;
            }

            fn parseObj(self: *@This()) anyerror!Value {
                self.pos += 1; // '{'
                const d = try PyDict.init(self.alloc);
                self.skipWs();
                if (self.peek() == '}') {
                    self.pos += 1;
                    return Value{ .dict = d };
                }
                while (true) {
                    self.skipWs();
                    if (self.peek() != '"') return error.ValueError;
                    const k = try self.parseStr();
                    self.skipWs();
                    if (self.peek() != ':') return error.ValueError;
                    self.pos += 1; // ':'
                    const v = try self.parseVal();
                    try d.put(self.alloc, k, v);
                    self.skipWs();
                    const next = self.peek();
                    if (next == ',') {
                        self.pos += 1;
                    } else if (next == '}') {
                        self.pos += 1;
                        break;
                    } else return error.ValueError;
                }
                return Value{ .dict = d };
            }

            fn parseArr(self: *@This()) anyerror!Value {
                self.pos += 1; // '['
                const l = try PyList.init(self.alloc);
                self.skipWs();
                if (self.peek() == ']') {
                    self.pos += 1;
                    return Value{ .list = l };
                }
                while (true) {
                    const item = try self.parseVal();
                    try l.append(self.alloc, item);
                    self.skipWs();
                    const next = self.peek();
                    if (next == ',') {
                        self.pos += 1;
                    } else if (next == ']') {
                        self.pos += 1;
                        break;
                    } else return error.ValueError;
                }
                return Value{ .list = l };
            }

            fn parseStr(self: *@This()) anyerror!Value {
                self.pos += 1; // '"'
                var buf: std.ArrayList(u8) = .empty;
                while (self.pos < self.src.len) {
                    const c = self.src[self.pos];
                    if (c == '"') {
                        self.pos += 1;
                        return Value.makeString(self.alloc, try buf.toOwnedSlice(self.alloc));
                    } else if (c == '\\') {
                        self.pos += 1;
                        if (self.pos >= self.src.len) return error.ValueError;
                        const esc = self.src[self.pos];
                        self.pos += 1;
                        switch (esc) {
                            '"' => try buf.append(self.alloc, '"'),
                            '\\' => try buf.append(self.alloc, '\\'),
                            '/' => try buf.append(self.alloc, '/'),
                            'n' => try buf.append(self.alloc, '\n'),
                            'r' => try buf.append(self.alloc, '\r'),
                            't' => try buf.append(self.alloc, '\t'),
                            else => try buf.append(self.alloc, esc),
                        }
                    } else {
                        try buf.append(self.alloc, c);
                        self.pos += 1;
                    }
                }
                return error.ValueError;
            }

            fn parseNum(self: *@This()) anyerror!Value {
                const start = self.pos;
                var is_fl = false;
                if (self.src[self.pos] == '-') self.pos += 1;
                while (self.pos < self.src.len) {
                    const c = self.src[self.pos];
                    if (c >= '0' and c <= '9') {
                        self.pos += 1;
                    } else if (c == '.' or c == 'e' or c == 'E' or c == '+') {
                        is_fl = true;
                        self.pos += 1;
                    } else break;
                }
                const slice = self.src[start..self.pos];
                if (is_fl) {
                    const fl = std.fmt.parseFloat(f64, slice) catch return error.ValueError;
                    return Value.makeFloat(fl);
                } else {
                    const i = std.fmt.parseInt(i64, slice, 10) catch return error.ValueError;
                    return Value.makeInt(i);
                }
            }
        };

        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const s = try args[0].str(a);
            var p = Parser{ .src = s, .pos = 0, .alloc = a };
            return p.parseVal();
        }
    }.call;
    const b_loads = try allocator.create(PyBuiltin);
    b_loads.* = .{ .name = "loads", .func = json_loads };
    try mod.attributes.put("loads", Value{ .builtin = b_loads });

    return Value{ .module = mod };
}

const MT19937 = struct {
    const N = 624;
    const M = 397;
    mt: [N]u32 = undefined,
    mti: usize = N + 1,
    initialized: bool = false,

    fn ensureInit(self: *MT19937) void {
        if (!self.initialized) {
            const t = time(null);
            self.seedU64(@bitCast(t));
        }
    }

    fn initGenrand(self: *MT19937, s: u32) void {
        self.mt[0] = s;
        var i: usize = 1;
        while (i < N) : (i += 1) {
            const prev = self.mt[i - 1];
            self.mt[i] = (1812433253 *% (prev ^ (prev >> 30))) +% @as(u32, @intCast(i));
        }
        self.mti = N;
        self.initialized = true;
    }

    fn initByArray(self: *MT19937, key: []const u32) void {
        self.initGenrand(19650218);
        var i: usize = 1;
        var j: usize = 0;
        var k: usize = @max(N, key.len);
        while (k > 0) : (k -= 1) {
            const prev = self.mt[i - 1];
            self.mt[i] = (self.mt[i] ^ ((prev ^ (prev >> 30)) *% 1664525)) +% key[j] +% @as(u32, @intCast(j));
            i += 1;
            j += 1;
            if (i >= N) {
                self.mt[0] = self.mt[N - 1];
                i = 1;
            }
            if (j >= key.len) j = 0;
        }
        k = N - 1;
        while (k > 0) : (k -= 1) {
            const prev = self.mt[i - 1];
            self.mt[i] = (self.mt[i] ^ ((prev ^ (prev >> 30)) *% 1566083941)) -% @as(u32, @intCast(i));
            i += 1;
            if (i >= N) {
                self.mt[0] = self.mt[N - 1];
                i = 1;
            }
        }
        self.mt[0] = 0x80000000;
        self.initialized = true;
    }

    fn seedU64(self: *MT19937, val: u64) void {
        if (val <= 0xFFFFFFFF) {
            const words = [_]u32{@intCast(val)};
            self.initByArray(&words);
        } else {
            const words = [_]u32{ @intCast(val & 0xFFFFFFFF), @intCast(val >> 32) };
            self.initByArray(&words);
        }
    }

    fn nextU32(self: *MT19937) u32 {
        self.ensureInit();
        const mag01 = [2]u32{ 0, 0x9908b0df };
        if (self.mti >= N) {
            var kk: usize = 0;
            while (kk < N - M) : (kk += 1) {
                const y = (self.mt[kk] & 0x80000000) | (self.mt[kk + 1] & 0x7fffffff);
                self.mt[kk] = self.mt[kk + M] ^ (y >> 1) ^ mag01[y & 1];
            }
            while (kk < N - 1) : (kk += 1) {
                const y = (self.mt[kk] & 0x80000000) | (self.mt[kk + 1] & 0x7fffffff);
                self.mt[kk] = self.mt[kk - (N - M)] ^ (y >> 1) ^ mag01[y & 1];
            }
            const y = (self.mt[N - 1] & 0x80000000) | (self.mt[0] & 0x7fffffff);
            self.mt[N - 1] = self.mt[M - 1] ^ (y >> 1) ^ mag01[y & 1];
            self.mti = 0;
        }
        var y = self.mt[self.mti];
        self.mti += 1;
        y ^= (y >> 11);
        y ^= (y << 7) & 0x9d2c5680;
        y ^= (y << 15) & 0xefc60000;
        y ^= (y >> 18);
        return y;
    }

    fn nextF64(self: *MT19937) f64 {
        const a: f64 = @floatFromInt(self.nextU32() >> 5);
        const b: f64 = @floatFromInt(self.nextU32() >> 6);
        return (a * 67108864.0 + b) * (1.0 / 9007199254740992.0);
    }

    fn randBelow(self: *MT19937, n: u64) u64 {
        if (n <= 1) return 0;
        const bits = 64 - @clz(n - 1);
        while (true) {
            var r: u64 = 0;
            if (bits <= 32) {
                r = self.nextU32() >> @intCast(32 - bits);
            } else {
                const lo: u64 = self.nextU32();
                const hi: u64 = self.nextU32();
                const shift: u6 = @intCast(64 - bits);
                r = ((hi << 32) | lo) >> shift;
            }
            if (r < n) return r;
        }
    }
};

var g_mt: MT19937 = .{};

pub fn makeRandomModule(allocator: Allocator) anyerror!Value {
    const mod = try PyModule.init(allocator, "random");

    const rand_fn = struct {
        fn call(_: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            return Value.makeFloat(g_mt.nextF64());
        }
    }.call;
    const b_rand = try allocator.create(PyBuiltin);
    b_rand.* = .{ .name = "random", .func = rand_fn };
    try mod.attributes.put("random", Value{ .builtin = b_rand });

    const rand_int = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .int or args[1] != .int) return error.TypeError;
            const low = args[0].int;
            const high = args[1].int;
            if (low > high) return error.ValueError;
            const span: u64 = @as(u64, @intCast(high - low)) + 1;
            const offset: i64 = @intCast(g_mt.randBelow(span));
            return Value.makeInt(low + offset);
        }
    }.call;
    const b_randint = try allocator.create(PyBuiltin);
    b_randint.* = .{ .name = "randint", .func = rand_int };
    try mod.attributes.put("randint", Value{ .builtin = b_randint });

    const rand_range = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1 or args.len > 3 or args[0] != .int) return error.TypeError;
            var start: i64 = 0;
            var stop: i64 = args[0].int;
            var step: i64 = 1;
            if (args.len >= 2) {
                if (args[1] != .int) return error.TypeError;
                start = args[0].int;
                stop = args[1].int;
            }
            if (args.len == 3) {
                if (args[2] != .int) return error.TypeError;
                step = args[2].int;
            }
            if (step == 0) return error.ValueError;
            const width = stop - start;
            if (step > 0 and width <= 0) return error.ValueError;
            if (step < 0 and width >= 0) return error.ValueError;
            const count: u64 = if (step > 0)
                @intCast(@divFloor(width + step - 1, step))
            else
                @intCast(@divFloor(width + step + 1, step));
            const idx: i64 = @intCast(g_mt.randBelow(count));
            return Value.makeInt(start + step * idx);
        }
    }.call;
    const b_randrange = try allocator.create(PyBuiltin);
    b_randrange.* = .{ .name = "randrange", .func = rand_range };
    try mod.attributes.put("randrange", Value{ .builtin = b_randrange });

    const rand_uniform = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2) return error.TypeError;
            const a = args[0].asFloat() orelse return error.TypeError;
            const b = args[1].asFloat() orelse return error.TypeError;
            return Value.makeFloat(a + g_mt.nextF64() * (b - a));
        }
    }.call;
    const b_uni = try allocator.create(PyBuiltin);
    b_uni.* = .{ .name = "uniform", .func = rand_uniform };
    try mod.attributes.put("uniform", Value{ .builtin = b_uni });

    const rand_choice = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            switch (args[0]) {
                .list => |l| {
                    if (l.len == 0) return error.IndexError;
                    const idx: usize = @intCast(g_mt.randBelow(l.len));
                    return l.get(idx);
                },
                .tuple => |t| {
                    if (t.items.len == 0) return error.IndexError;
                    const idx: usize = @intCast(g_mt.randBelow(t.items.len));
                    return t.items[idx];
                },
                .string => |s| {
                    if (s.bytes.len == 0) return error.IndexError;
                    const idx: usize = @intCast(g_mt.randBelow(s.bytes.len));
                    return Value.makeString(a, s.bytes[idx .. idx + 1]);
                },
                else => return error.TypeError,
            }
        }
    }.call;
    const b_choice = try allocator.create(PyBuiltin);
    b_choice.* = .{ .name = "choice", .func = rand_choice };
    try mod.attributes.put("choice", Value{ .builtin = b_choice });

    const rand_shuffle = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1 or args[0] != .list) return error.TypeError;
            const l = args[0].list;
            if (l.len <= 1) return .none;
            var i = l.len - 1;
            while (i > 0) : (i -= 1) {
                const j: usize = @intCast(g_mt.randBelow(i + 1));
                const tmp = l.get(i);
                try l.set(a, i, l.get(j));
                try l.set(a, j, tmp);
            }
            return .none;
        }
    }.call;
    const b_shuffle = try allocator.create(PyBuiltin);
    b_shuffle.* = .{ .name = "shuffle", .func = rand_shuffle };
    try mod.attributes.put("shuffle", Value{ .builtin = b_shuffle });

    const rand_sample = struct {
        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2 or args[1] != .int) return error.TypeError;
            const k_i = args[1].int;
            if (k_i < 0) return error.ValueError;
            const k: usize = @intCast(k_i);
            const pool = try (try builtinList(a, null, &.{args[0]}, &.{})).list.asGenericSlice(a);
            if (k > pool.len) return error.ValueError;
            const copy = try a.dupe(Value, pool);
            defer a.free(copy);
            const out = try PyList.init(a);
            for (0..k) |i| {
                const j: usize = @intCast(g_mt.randBelow(copy.len - i));
                try out.append(a, copy[j]);
                copy[j] = copy[copy.len - i - 1];
            }
            return Value{ .list = out };
        }
    }.call;
    const b_sample = try allocator.create(PyBuiltin);
    b_sample.* = .{ .name = "sample", .func = rand_sample };
    try mod.attributes.put("sample", Value{ .builtin = b_sample });

    const rand_seed = struct {
        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len == 0 or args[0] == .none) {
                g_mt.seedU64(@bitCast(time(null)));
                return .none;
            }
            if (args[0] == .int) {
                const abs_u: u64 = @abs(args[0].int);
                g_mt.seedU64(abs_u);
                return .none;
            }
            if (args[0] == .string) {
                g_mt.seedU64(args[0].string.getHash());
                return .none;
            }
            return error.TypeError;
        }
    }.call;
    const b_seed = try allocator.create(PyBuiltin);
    b_seed.* = .{ .name = "seed", .func = rand_seed };
    try mod.attributes.put("seed", Value{ .builtin = b_seed });

    return Value{ .module = mod };
}

pub fn makeHashlibModule(allocator: Allocator) anyerror!Value {
    const mod = try PyModule.init(allocator, "hashlib");

    const hash_class = try PyClass.init(allocator, "HASH", &.{});

    const make_hasher = struct {
        fn build(a: Allocator, cls: *PyClass, comptime Kind: enum { sha256, md5, sha1 }, init_data: []const u8) anyerror!Value {
            const ins = try PyInstance.init(a, cls);

            const HashState = struct {
                data: std.ArrayList(u8),
                alloc: Allocator,

                fn extractBytes(alloc: Allocator, val: Value) anyerror![]const u8 {
                    return switch (val) {
                        .bytes => |by| by.bytes,
                        .string => |st| st.bytes,
                        else => try val.str(alloc),
                    };
                }

                fn updateFn(alloc: Allocator, extra: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                    if (args.len < 1) return error.TypeError;
                    const state: *@This() = @ptrCast(@alignCast(extra.?));
                    const s = try extractBytes(alloc, args[0]);
                    try state.data.appendSlice(state.alloc, s);
                    return .none;
                }

                fn hexdigestFn(alloc: Allocator, extra: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                    const state: *@This() = @ptrCast(@alignCast(extra.?));
                    const hex_chars = "0123456789abcdef";
                    switch (Kind) {
                        .sha256 => {
                            var h = std.crypto.hash.sha2.Sha256.init(.{});
                            h.update(state.data.items);
                            var out: [32]u8 = undefined;
                            h.final(&out);
                            var hex: [64]u8 = undefined;
                            for (out, 0..) |b, i| {
                                hex[i * 2] = hex_chars[b >> 4];
                                hex[i * 2 + 1] = hex_chars[b & 0x0f];
                            }
                            return Value.makeOwnedString(alloc, &hex);
                        },
                        .md5 => {
                            var h = std.crypto.hash.Md5.init(.{});
                            h.update(state.data.items);
                            var out: [16]u8 = undefined;
                            h.final(&out);
                            var hex: [32]u8 = undefined;
                            for (out, 0..) |b, i| {
                                hex[i * 2] = hex_chars[b >> 4];
                                hex[i * 2 + 1] = hex_chars[b & 0x0f];
                            }
                            return Value.makeOwnedString(alloc, &hex);
                        },
                        .sha1 => {
                            var h = std.crypto.hash.Sha1.init(.{});
                            h.update(state.data.items);
                            var out: [20]u8 = undefined;
                            h.final(&out);
                            var hex: [40]u8 = undefined;
                            for (out, 0..) |b, i| {
                                hex[i * 2] = hex_chars[b >> 4];
                                hex[i * 2 + 1] = hex_chars[b & 0x0f];
                            }
                            return Value.makeOwnedString(alloc, &hex);
                        },
                    }
                }
            };

            const st = try a.create(HashState);
            st.* = .{
                .data = .empty,
                .alloc = a,
            };
            try st.data.appendSlice(a, init_data);

            const b_upd = try a.create(PyBuiltin);
            b_upd.* = .{ .name = "update", .func = HashState.updateFn, .extra = st };
            try ins.setAttr(a, "update", Value{ .builtin = b_upd });

            const b_hex = try a.create(PyBuiltin);
            b_hex.* = .{ .name = "hexdigest", .func = HashState.hexdigestFn, .extra = st };
            try ins.setAttr(a, "hexdigest", Value{ .builtin = b_hex });

            return Value{ .instance = ins };
        }
    };

    const argBytes = struct {
        fn get(a: Allocator, args: []const Value) anyerror![]const u8 {
            if (args.len == 0) return "";
            return switch (args[0]) {
                .bytes => |by| by.bytes,
                .string => |st| st.bytes,
                else => try args[0].str(a),
            };
        }
    }.get;

    const ctor_sha256 = struct {
        fn call(a: Allocator, extra: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            const cls: *PyClass = @ptrCast(@alignCast(extra.?));
            const init_s = try argBytes(a, args);
            return make_hasher.build(a, cls, .sha256, init_s);
        }
    }.call;
    const b_s256 = try allocator.create(PyBuiltin);
    b_s256.* = .{ .name = "sha256", .func = ctor_sha256, .extra = hash_class };
    try mod.attributes.put("sha256", Value{ .builtin = b_s256 });

    const ctor_md5 = struct {
        fn call(a: Allocator, extra: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            const cls: *PyClass = @ptrCast(@alignCast(extra.?));
            const init_s = try argBytes(a, args);
            return make_hasher.build(a, cls, .md5, init_s);
        }
    }.call;
    const b_md5 = try allocator.create(PyBuiltin);
    b_md5.* = .{ .name = "md5", .func = ctor_md5, .extra = hash_class };
    try mod.attributes.put("md5", Value{ .builtin = b_md5 });

    const ctor_sha1 = struct {
        fn call(a: Allocator, extra: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            const cls: *PyClass = @ptrCast(@alignCast(extra.?));
            const init_s = try argBytes(a, args);
            return make_hasher.build(a, cls, .sha1, init_s);
        }
    }.call;
    const b_sha1 = try allocator.create(PyBuiltin);
    b_sha1.* = .{ .name = "sha1", .func = ctor_sha1, .extra = hash_class };
    try mod.attributes.put("sha1", Value{ .builtin = b_sha1 });

    return Value{ .module = mod };
}

pub fn builtinStaticmethod(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    const d = try allocator.create(value_mod.PyDescriptor);
    d.* = .{ .kind = .staticmethod, .func = args[0] };
    return Value{ .descriptor = d };
}

pub fn builtinClassmethod(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 1) return error.TypeError;
    const d = try allocator.create(value_mod.PyDescriptor);
    d.* = .{ .kind = .classmethod, .func = args[0] };
    return Value{ .descriptor = d };
}

pub fn builtinProperty(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len < 1 or args.len > 4) return error.TypeError;
    const d = try allocator.create(value_mod.PyDescriptor);
    d.* = .{
        .kind = .property,
        .func = args[0],
        .setter = if (args.len >= 2) args[1] else .none,
    };
    return Value{ .descriptor = d };
}

pub fn builtinSuper(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
    if (args.len != 2 or args[0] != .class or args[1] != .instance) return error.TypeError;
    const sp = try allocator.create(value_mod.PySuper);
    sp.* = .{ .cls = args[0].class, .instance = args[1] };
    return Value{ .super_obj = sp };
}

pub fn populateBuiltins(allocator: Allocator, env: *Environment) !void {
    const b_eval_exc = struct {
        fn makeExc(a: Allocator, cls_name: []const u8) !*PyClass {
            return PyClass.init(a, cls_name, &.{});
        }
    };
    _ = b_eval_exc;

    const defs = [_]struct { name: []const u8, func: value_mod.BuiltinFn }{
        .{ .name = "print", .func = builtinPrint },
        .{ .name = "open", .func = builtinOpen },
        .{ .name = "len", .func = builtinLen },
        .{ .name = "range", .func = builtinRange },
        .{ .name = "type", .func = builtinType },
        .{ .name = "int", .func = builtinInt },
        .{ .name = "float", .func = builtinFloat },
        .{ .name = "str", .func = builtinStr },
        .{ .name = "repr", .func = builtinRepr },
        .{ .name = "bool", .func = builtinBool },
        .{ .name = "list", .func = builtinList },
        .{ .name = "tuple", .func = builtinTuple },
        .{ .name = "dict", .func = builtinDict },
        .{ .name = "set", .func = builtinSet },
        .{ .name = "frozenset", .func = builtinFrozenSet },
        .{ .name = "bytes", .func = builtinBytes },
        .{ .name = "bytearray", .func = builtinBytearray },
        .{ .name = "complex", .func = builtinComplex },
        .{ .name = "sum", .func = builtinSum },
        .{ .name = "min", .func = builtinMin },
        .{ .name = "max", .func = builtinMax },
        .{ .name = "abs", .func = builtinAbs },
        .{ .name = "round", .func = builtinRound },
        .{ .name = "pow", .func = builtinPow },
        .{ .name = "divmod", .func = builtinDivmod },
        .{ .name = "hex", .func = builtinHex },
        .{ .name = "bin", .func = builtinBin },
        .{ .name = "oct", .func = builtinOct },
        .{ .name = "hash", .func = builtinHash },
        .{ .name = "id", .func = builtinId },
        .{ .name = "ord", .func = builtinOrd },
        .{ .name = "chr", .func = builtinChr },
        .{ .name = "any", .func = builtinAny },
        .{ .name = "all", .func = builtinAll },
        .{ .name = "callable", .func = builtinCallable },
        .{ .name = "isinstance", .func = builtinIsInstance },
        .{ .name = "issubclass", .func = builtinIsSubclass },
        .{ .name = "enumerate", .func = builtinEnumerate },
        .{ .name = "zip", .func = builtinZip },
        .{ .name = "reversed", .func = builtinReversed },
        .{ .name = "sorted", .func = builtinSorted },
        .{ .name = "map", .func = builtinMap },
        .{ .name = "filter", .func = builtinFilter },
        .{ .name = "next", .func = builtinNext },
        .{ .name = "iter", .func = builtinIter },
        .{ .name = "getattr", .func = builtinGetattr },
        .{ .name = "hasattr", .func = builtinHasattr },
        .{ .name = "setattr", .func = builtinSetattr },
        .{ .name = "delattr", .func = builtinDelattr },
        .{ .name = "format", .func = builtinFormat },
        .{ .name = "staticmethod", .func = builtinStaticmethod },
        .{ .name = "classmethod", .func = builtinClassmethod },
        .{ .name = "property", .func = builtinProperty },
        .{ .name = "super", .func = builtinSuper },
        .{ .name = "exit", .func = builtinExit },
        .{ .name = "quit", .func = builtinExit },
    };

    for (defs) |d| {
        const b = try allocator.create(PyBuiltin);
        b.* = .{ .name = d.name, .func = d.func };
        try env.set(d.name, Value{ .builtin = b });
    }

    const exc_names = [_][]const u8{
        "object",
        "BaseException",
        "Exception",
        "ValueError",
        "TypeError",
        "KeyError",
        "IndexError",
        "ZeroDivisionError",
        "RuntimeError",
        "RecursionError",
        "AttributeError",
        "NameError",
        "StopIteration",
        "AssertionError",
        "NotImplementedError",
        "OverflowError",
        "OSError",
        "FileNotFoundError",
        "ImportError",
    };
    const base_obj = try PyClass.init(allocator, "object", &.{});
    try env.set("object", Value{ .class = base_obj });
    for (exc_names[1..]) |ename| {
        const bases = try allocator.alloc(*PyClass, 1);
        bases[0] = base_obj;
        const ec = try PyClass.init(allocator, ename, bases);
        try env.set(ename, Value{ .class = ec });
    }
}
