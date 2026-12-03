const std = @import("std");
const Allocator = std.mem.Allocator;
const value_mod = @import("value.zig");
const builtins_mod = @import("builtins.zig");
const Value = value_mod.Value;
const PyList = value_mod.PyList;
const PyTuple = value_mod.PyTuple;
const PyDict = value_mod.PyDict;
const PySet = value_mod.PySet;
const PyString = value_mod.PyString;
const PyBuiltin = value_mod.PyBuiltin;
const PyModule = value_mod.PyModule;
const PyClass = value_mod.PyClass;
const PyInstance = value_mod.PyInstance;
const DictEntry = value_mod.DictEntry;

fn makeBuiltin(allocator: Allocator, name: []const u8, func: value_mod.BuiltinFn) !Value {
    const b = try allocator.create(PyBuiltin);
    b.* = .{ .name = name, .func = func };
    return Value{ .builtin = b };
}

fn valueToList(allocator: Allocator, v: Value) !*PyList {
    return (try builtins_mod.builtinList(allocator, null, &.{v}, &.{})).list;
}

// ============================================================================
// Module: string
// ============================================================================
pub fn makeStringModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "string");
    try mod.attributes.put("ascii_lowercase", try Value.makeString(allocator, "abcdefghijklmnopqrstuvwxyz"));
    try mod.attributes.put("ascii_uppercase", try Value.makeString(allocator, "ABCDEFGHIJKLMNOPQRSTUVWXYZ"));
    try mod.attributes.put("ascii_letters", try Value.makeString(allocator, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"));
    try mod.attributes.put("digits", try Value.makeString(allocator, "0123456789"));
    try mod.attributes.put("hexdigits", try Value.makeString(allocator, "0123456789abcdefABCDEF"));
    try mod.attributes.put("octdigits", try Value.makeString(allocator, "01234567"));
    try mod.attributes.put("punctuation", try Value.makeString(allocator, "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"));
    try mod.attributes.put("whitespace", try Value.makeString(allocator, " \t\n\r\x0b\x0c"));
    try mod.attributes.put("printable", try Value.makeString(allocator, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~ \t\n\r\x0b\x0c"));
    return Value{ .module = mod };
}

// ============================================================================
// Module: bisect
// ============================================================================
pub fn makeBisectModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "bisect");

    const Impl = struct {
        fn findPos(l: *PyList, x: Value, lo_init: usize, hi_init: usize, right: bool) anyerror!usize {
            var lo = lo_init;
            var hi = hi_init;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const mv = l.get(mid);
                const ord = mv.compareOrder(x) orelse return error.TypeError;
                const go_right = if (right) (ord != .gt) else (ord == .lt);
                if (go_right) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            return lo;
        }

        fn bisectBounds(l: *PyList, args: []const Value, kwargs: []const DictEntry) !struct { lo: usize, hi: usize } {
            var lo_i: i64 = 0;
            var hi_i: ?i64 = null;
            if (args.len >= 3 and args[2] == .int) lo_i = args[2].int;
            if (args.len >= 4 and args[3] == .int) hi_i = args[3].int;
            for (kwargs) |kw| {
                if (kw.key == .string) {
                    if (std.mem.eql(u8, kw.key.string.bytes, "lo") and kw.val == .int) lo_i = kw.val.int;
                    if (std.mem.eql(u8, kw.key.string.bytes, "hi") and kw.val == .int) hi_i = kw.val.int;
                }
            }
            if (lo_i < 0) return error.ValueError;
            const lo: usize = @min(@as(usize, @intCast(lo_i)), l.len);
            const hi: usize = if (hi_i) |h| blk: {
                if (h < 0) return error.ValueError;
                break :blk @min(@as(usize, @intCast(h)), l.len);
            } else l.len;
            return .{ .lo = lo, .hi = @max(lo, hi) };
        }

        fn bisectLeft(_: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .list) return error.TypeError;
            const l = args[0].list;
            const b = try bisectBounds(l, args, kwargs);
            return Value.makeInt(@intCast(try findPos(l, args[1], b.lo, b.hi, false)));
        }

        fn bisectRight(_: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .list) return error.TypeError;
            const l = args[0].list;
            const b = try bisectBounds(l, args, kwargs);
            return Value.makeInt(@intCast(try findPos(l, args[1], b.lo, b.hi, true)));
        }

        fn insortLeft(a: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .list) return error.TypeError;
            const l = args[0].list;
            const b = try bisectBounds(l, args, kwargs);
            const pos = try findPos(l, args[1], b.lo, b.hi, false);
            try l.insertAt(a, pos, args[1]);
            return .none;
        }

        fn insortRight(a: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .list) return error.TypeError;
            const l = args[0].list;
            const b = try bisectBounds(l, args, kwargs);
            const pos = try findPos(l, args[1], b.lo, b.hi, true);
            try l.insertAt(a, pos, args[1]);
            return .none;
        }
    };

    try mod.attributes.put("bisect_left", try makeBuiltin(allocator, "bisect_left", Impl.bisectLeft));
    try mod.attributes.put("bisect_right", try makeBuiltin(allocator, "bisect_right", Impl.bisectRight));
    try mod.attributes.put("bisect", try makeBuiltin(allocator, "bisect", Impl.bisectRight));
    try mod.attributes.put("insort_left", try makeBuiltin(allocator, "insort_left", Impl.insortLeft));
    try mod.attributes.put("insort_right", try makeBuiltin(allocator, "insort_right", Impl.insortRight));
    try mod.attributes.put("insort", try makeBuiltin(allocator, "insort", Impl.insortRight));
    return Value{ .module = mod };
}

// ============================================================================
// Module: heapq
// ============================================================================
pub fn makeHeapqModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "heapq");

    const Impl = struct {
        fn less(a: Value, b: Value) !bool {
            const ord = a.compareOrder(b) orelse return error.TypeError;
            return ord == .lt;
        }

        fn siftDown(a: Allocator, heap: *PyList, startpos: usize, pos_in: usize) !void {
            var pos = pos_in;
            const newitem = heap.get(pos);
            while (pos > startpos) {
                const parentpos = (pos - 1) >> 1;
                const parent = heap.get(parentpos);
                if (try less(newitem, parent)) {
                    try heap.set(a, pos, parent);
                    pos = parentpos;
                } else break;
            }
            try heap.set(a, pos, newitem);
        }

        fn siftUp(a: Allocator, heap: *PyList, pos_in: usize) !void {
            var pos = pos_in;
            const endpos = heap.len;
            const startpos = pos;
            const newitem = heap.get(pos);
            var childpos = 2 * pos + 1;
            while (childpos < endpos) {
                const rightpos = childpos + 1;
                if (rightpos < endpos and !(try less(heap.get(childpos), heap.get(rightpos)))) {
                    childpos = rightpos;
                }
                try heap.set(a, pos, heap.get(childpos));
                pos = childpos;
                childpos = 2 * pos + 1;
            }
            try heap.set(a, pos, newitem);
            try siftDown(a, heap, startpos, pos);
        }

        fn heappush(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2 or args[0] != .list) return error.TypeError;
            const heap = args[0].list;
            try heap.append(a, args[1]);
            try siftDown(a, heap, 0, heap.len - 1);
            return .none;
        }

        fn heappop(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1 or args[0] != .list) return error.TypeError;
            const heap = args[0].list;
            if (heap.len == 0) return error.IndexError;
            const lastelt = try heap.popAt(a, heap.len - 1);
            if (heap.len > 0) {
                const returnitem = heap.get(0);
                try heap.set(a, 0, lastelt);
                try siftUp(a, heap, 0);
                return returnitem;
            }
            return lastelt;
        }

        fn heapify(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1 or args[0] != .list) return error.TypeError;
            const heap = args[0].list;
            var i: usize = heap.len / 2;
            while (i > 0) {
                i -= 1;
                try siftUp(a, heap, i);
            }
            return .none;
        }

        fn heappushpop(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2 or args[0] != .list) return error.TypeError;
            const heap = args[0].list;
            var item = args[1];
            if (heap.len > 0 and try less(heap.get(0), item)) {
                const top = heap.get(0);
                try heap.set(a, 0, item);
                try siftUp(a, heap, 0);
                item = top;
            }
            return item;
        }

        fn heapreplace(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2 or args[0] != .list) return error.TypeError;
            const heap = args[0].list;
            if (heap.len == 0) return error.IndexError;
            const returnitem = heap.get(0);
            try heap.set(a, 0, args[1]);
            try siftUp(a, heap, 0);
            return returnitem;
        }

        fn nlargest(a: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .int) return error.TypeError;
            const n_raw = args[0].int;
            if (n_raw <= 0) return Value{ .list = try PyList.init(a) };
            const rev_kw = [_]DictEntry{.{ .key = try Value.makeString(a, "reverse"), .val = Value.makeBool(true) }};
            _ = kwargs;
            const sorted_v = try builtins_mod.builtinSorted(a, ctx, &.{args[1]}, &rev_kw);
            const sl = sorted_v.list;
            const take: usize = @min(@as(usize, @intCast(n_raw)), sl.len);
            const out = try PyList.init(a);
            for (0..take) |i| try out.append(a, sl.get(i));
            return Value{ .list = out };
        }

        fn nsmallest(a: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .int) return error.TypeError;
            const n_raw = args[0].int;
            if (n_raw <= 0) return Value{ .list = try PyList.init(a) };
            const sorted_v = try builtins_mod.builtinSorted(a, ctx, &.{args[1]}, &.{});
            const sl = sorted_v.list;
            const take: usize = @min(@as(usize, @intCast(n_raw)), sl.len);
            const out = try PyList.init(a);
            for (0..take) |i| try out.append(a, sl.get(i));
            return Value{ .list = out };
        }
    };

    try mod.attributes.put("heappush", try makeBuiltin(allocator, "heappush", Impl.heappush));
    try mod.attributes.put("heappop", try makeBuiltin(allocator, "heappop", Impl.heappop));
    try mod.attributes.put("heapify", try makeBuiltin(allocator, "heapify", Impl.heapify));
    try mod.attributes.put("heappushpop", try makeBuiltin(allocator, "heappushpop", Impl.heappushpop));
    try mod.attributes.put("heapreplace", try makeBuiltin(allocator, "heapreplace", Impl.heapreplace));
    try mod.attributes.put("nlargest", try makeBuiltin(allocator, "nlargest", Impl.nlargest));
    try mod.attributes.put("nsmallest", try makeBuiltin(allocator, "nsmallest", Impl.nsmallest));
    return Value{ .module = mod };
}

// ============================================================================
// Module: collections
// ============================================================================
pub fn makeCollectionsModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "collections");

    const Impl = struct {
        fn counterCtor(a: Allocator, ctx: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            _ = kwargs;
            const d = try PyDict.init(a);
            if (args.len > 0) {
                if (args[0] == .dict) {
                    for (args[0].dict.entries.items) |e| {
                        if (e.occupied) try d.put(a, e.key, e.val);
                    }
                } else {
                    const items = try valueToList(a, args[0]);
                    for (0..items.len) |i| {
                        const k = items.get(i);
                        const prev = if (d.get(k)) |pv| pv.asInt() orelse 0 else 0;
                        try d.put(a, k, Value.makeInt(prev + 1));
                    }
                }
            }
            _ = ctx;
            return Value{ .dict = d };
        }

        fn defaultdictCtor(a: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
            return Value{ .dict = try PyDict.init(a) };
        }

        fn dequeCtor(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            const cls = try PyClass.init(a, "deque", &.{});
            const ins = try PyInstance.init(a, cls);
            const backing = if (args.len > 0) try valueToList(a, args[0]) else try PyList.init(a);
            try ins.setAttr(a, "_data", Value{ .list = backing });

            const M = struct {
                fn getBacking(self: Value) !*PyList {
                    const v = self.instance.getAttrRaw("_data") orelse return error.AttributeError;
                    return v.list;
                }
                fn appendFn(al: Allocator, ex: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
                    const inst: *PyInstance = @ptrCast(@alignCast(ex.?));
                    const l = try getBacking(Value{ .instance = inst });
                    if (av.len < 1) return error.TypeError;
                    try l.append(al, av[0]);
                    return .none;
                }
                fn appendLeftFn(al: Allocator, ex: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
                    const inst: *PyInstance = @ptrCast(@alignCast(ex.?));
                    const l = try getBacking(Value{ .instance = inst });
                    if (av.len < 1) return error.TypeError;
                    try l.insertAt(al, 0, av[0]);
                    return .none;
                }
                fn popFn(al: Allocator, ex: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                    const inst: *PyInstance = @ptrCast(@alignCast(ex.?));
                    const l = try getBacking(Value{ .instance = inst });
                    if (l.len == 0) return error.IndexError;
                    return l.popAt(al, l.len - 1);
                }
                fn popLeftFn(al: Allocator, ex: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                    const inst: *PyInstance = @ptrCast(@alignCast(ex.?));
                    const l = try getBacking(Value{ .instance = inst });
                    if (l.len == 0) return error.IndexError;
                    return l.popAt(al, 0);
                }
                fn extendFn(al: Allocator, ex: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
                    const inst: *PyInstance = @ptrCast(@alignCast(ex.?));
                    const l = try getBacking(Value{ .instance = inst });
                    if (av.len < 1) return error.TypeError;
                    const src = try valueToList(al, av[0]);
                    try l.extendSlice(al, src);
                    return .none;
                }
                fn clearFn(_: Allocator, ex: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                    const inst: *PyInstance = @ptrCast(@alignCast(ex.?));
                    const l = try getBacking(Value{ .instance = inst });
                    l.clear();
                    return .none;
                }
                fn lenMethod(_: Allocator, _: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
                    const l = try getBacking(av[0]);
                    return Value.makeInt(@intCast(l.len));
                }
                fn iterMethod(_: Allocator, _: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
                    return Value{ .list = try getBacking(av[0]) };
                }
                fn boolMethod(_: Allocator, _: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
                    const l = try getBacking(av[0]);
                    return Value.makeBool(l.len > 0);
                }
            };

            const methods = [_]struct { n: []const u8, f: value_mod.BuiltinFn }{
                .{ .n = "append", .f = M.appendFn },
                .{ .n = "appendleft", .f = M.appendLeftFn },
                .{ .n = "pop", .f = M.popFn },
                .{ .n = "popleft", .f = M.popLeftFn },
                .{ .n = "extend", .f = M.extendFn },
                .{ .n = "clear", .f = M.clearFn },
            };
            for (methods) |m| {
                const b = try a.create(PyBuiltin);
                b.* = .{ .name = m.n, .func = m.f, .extra = ins };
                try ins.setAttr(a, m.n, Value{ .builtin = b });
            }
            const b_len = try a.create(PyBuiltin);
            b_len.* = .{ .name = "__len__", .func = M.lenMethod };
            try cls.attributes.put("__len__", Value{ .builtin = b_len });
            const b_bool = try a.create(PyBuiltin);
            b_bool.* = .{ .name = "__bool__", .func = M.boolMethod };
            try cls.attributes.put("__bool__", Value{ .builtin = b_bool });
            const b_iter = try a.create(PyBuiltin);
            b_iter.* = .{ .name = "__iter__", .func = M.iterMethod };
            try cls.attributes.put("__iter__", Value{ .builtin = b_iter });
            return Value{ .instance = ins };
        }
    };

    try mod.attributes.put("Counter", try makeBuiltin(allocator, "Counter", Impl.counterCtor));
    try mod.attributes.put("defaultdict", try makeBuiltin(allocator, "defaultdict", Impl.defaultdictCtor));
    try mod.attributes.put("OrderedDict", try makeBuiltin(allocator, "OrderedDict", builtins_mod.builtinDict));
    try mod.attributes.put("deque", try makeBuiltin(allocator, "deque", Impl.dequeCtor));
    return Value{ .module = mod };
}

// ============================================================================
// Module: itertools
// ============================================================================
pub fn makeItertoolsModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "itertools");

    const Impl = struct {
        fn chainFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            const out = try PyList.init(a);
            for (args) |arg| {
                const src = try valueToList(a, arg);
                try out.extendSlice(a, src);
            }
            return Value{ .list = out };
        }

        fn isliceFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2) return error.TypeError;
            const src = try valueToList(a, args[0]);
            var start: usize = 0;
            var stop: usize = src.len;
            var step: usize = 1;
            if (args.len == 2) {
                if (args[1] != .none) stop = @intCast(@max(0, args[1].asInt() orelse return error.TypeError));
            } else {
                if (args[1] != .none) start = @intCast(@max(0, args[1].asInt() orelse return error.TypeError));
                if (args[2] != .none) stop = @intCast(@max(0, args[2].asInt() orelse return error.TypeError));
                if (args.len >= 4 and args[3] != .none) {
                    const st = args[3].asInt() orelse return error.TypeError;
                    if (st <= 0) return error.ValueError;
                    step = @intCast(st);
                }
            }
            const out = try PyList.init(a);
            var i = start;
            const limit = @min(stop, src.len);
            while (i < limit) : (i += step) {
                try out.append(a, src.get(i));
            }
            return Value{ .list = out };
        }

        fn repeatFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[1] != .int) return error.TypeError;
            const cnt: usize = @intCast(@max(0, args[1].int));
            return Value{ .list = try PyList.makeRepeated(a, args[0], cnt) };
        }

        fn accumulateFn(a: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const src = try valueToList(a, args[0]);
            const out = try PyList.init(a);
            if (src.len == 0) return Value{ .list = out };
            var acc = src.get(0);
            try out.append(a, acc);
            const has_fn = args.len >= 2 and args[1] != .none;
            for (1..src.len) |i| {
                const cur = src.get(i);
                if (has_fn) {
                    acc = try builtins_mod.callRuntimeValue(a, ctx, args[1], &.{ acc, cur }, &.{});
                } else {
                    acc = try builtins_mod.binaryRuntimeOp(a, ctx, acc, .add, cur);
                }
                try out.append(a, acc);
            }
            return Value{ .list = out };
        }

        fn productFn(a: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
            var repeat_n: usize = 1;
            for (kwargs) |kw| {
                if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, "repeat") and kw.val == .int) {
                    repeat_n = @intCast(@max(0, kw.val.int));
                }
            }
            var pools: std.ArrayList(*PyList) = .empty;
            defer pools.deinit(a);
            for (0..repeat_n) |_| {
                for (args) |arg| {
                    try pools.append(a, try valueToList(a, arg));
                }
            }
            var result = try PyList.init(a);
            const empty_t = try a.create(PyTuple);
            empty_t.* = .{ .items = &.{} };
            try result.append(a, Value{ .tuple = empty_t });

            for (pools.items) |pool| {
                const next_res = try PyList.init(a);
                for (0..result.len) |ri| {
                    const prev_tup = result.get(ri).tuple;
                    for (0..pool.len) |pi| {
                        const buf = try a.alloc(Value, prev_tup.items.len + 1);
                        @memcpy(buf[0..prev_tup.items.len], prev_tup.items);
                        buf[prev_tup.items.len] = pool.get(pi);
                        const nt = try a.create(PyTuple);
                        nt.* = .{ .items = buf };
                        try next_res.append(a, Value{ .tuple = nt });
                    }
                }
                result = next_res;
            }
            return Value{ .list = result };
        }

        fn genCombinations(a: Allocator, pool: *PyList, r: usize, start: usize, cur: []Value, depth: usize, out: *PyList) anyerror!void {
            if (depth == r) {
                const nt = try PyTuple.initDupe(a, cur);
                try out.append(a, Value{ .tuple = nt });
                return;
            }
            var i = start;
            while (i + (r - depth) <= pool.len) : (i += 1) {
                cur[depth] = pool.get(i);
                try genCombinations(a, pool, r, i + 1, cur, depth + 1, out);
            }
        }

        fn combinationsFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 2 or args[1] != .int) return error.TypeError;
            const pool = try valueToList(a, args[0]);
            const r_i = args[1].int;
            if (r_i < 0) return error.ValueError;
            const r: usize = @intCast(r_i);
            const out = try PyList.init(a);
            if (r > pool.len) return Value{ .list = out };
            const cur = try a.alloc(Value, r);
            defer a.free(cur);
            try genCombinations(a, pool, r, 0, cur, 0, out);
            return Value{ .list = out };
        }

        fn genPerms(a: Allocator, pool: *PyList, r: usize, used: []bool, cur: []Value, depth: usize, out: *PyList) anyerror!void {
            if (depth == r) {
                const nt = try PyTuple.initDupe(a, cur);
                try out.append(a, Value{ .tuple = nt });
                return;
            }
            for (0..pool.len) |i| {
                if (used[i]) continue;
                used[i] = true;
                cur[depth] = pool.get(i);
                try genPerms(a, pool, r, used, cur, depth + 1, out);
                used[i] = false;
            }
        }

        fn permutationsFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const pool = try valueToList(a, args[0]);
            const r: usize = if (args.len >= 2 and args[1] != .none) blk: {
                if (args[1] != .int or args[1].int < 0) return error.ValueError;
                break :blk @intCast(args[1].int);
            } else pool.len;
            const out = try PyList.init(a);
            if (r > pool.len) return Value{ .list = out };
            const used = try a.alloc(bool, pool.len);
            defer a.free(used);
            @memset(used, false);
            const cur = try a.alloc(Value, r);
            defer a.free(cur);
            try genPerms(a, pool, r, used, cur, 0, out);
            return Value{ .list = out };
        }
    };

    try mod.attributes.put("chain", try makeBuiltin(allocator, "chain", Impl.chainFn));
    try mod.attributes.put("islice", try makeBuiltin(allocator, "islice", Impl.isliceFn));
    try mod.attributes.put("repeat", try makeBuiltin(allocator, "repeat", Impl.repeatFn));
    try mod.attributes.put("accumulate", try makeBuiltin(allocator, "accumulate", Impl.accumulateFn));
    try mod.attributes.put("product", try makeBuiltin(allocator, "product", Impl.productFn));
    try mod.attributes.put("combinations", try makeBuiltin(allocator, "combinations", Impl.combinationsFn));
    try mod.attributes.put("permutations", try makeBuiltin(allocator, "permutations", Impl.permutationsFn));
    return Value{ .module = mod };
}

// ============================================================================
// Module: functools
// ============================================================================
pub fn makeFunctoolsModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "functools");

    const Impl = struct {
        fn reduceFn(a: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args.len > 3) return error.TypeError;
            const fn_val = args[0];
            const items = try valueToList(a, args[1]);
            var start_idx: usize = 0;
            var acc: Value = undefined;
            if (args.len == 3) {
                acc = args[2];
            } else {
                if (items.len == 0) return error.TypeError;
                acc = items.get(0);
                start_idx = 1;
            }
            for (start_idx..items.len) |i| {
                acc = try builtins_mod.callRuntimeValue(a, ctx, fn_val, &.{ acc, items.get(i) }, &.{});
            }
            return acc;
        }

        fn lruCacheFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len == 1 and args[0] == .function) return args[0];
            const dec = struct {
                fn wrap(_: Allocator, _: ?*anyopaque, av: []const Value, _: []const DictEntry) anyerror!Value {
                    if (av.len < 1) return error.TypeError;
                    return av[0];
                }
            }.wrap;
            return makeBuiltin(a, "lru_cache_decorator", dec);
        }

        fn partialFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 1) return error.TypeError;
            const State = struct {
                func: Value,
                fixed: []Value,
            };
            const st = try a.create(State);
            st.* = .{
                .func = args[0],
                .fixed = try a.dupe(Value, args[1..]),
            };
            const callPartial = struct {
                fn run(al: Allocator, ex: ?*anyopaque, av: []const Value, kw: []const DictEntry) anyerror!Value {
                    const s: *State = @ptrCast(@alignCast(ex.?));
                    const merged = try al.alloc(Value, s.fixed.len + av.len);
                    defer al.free(merged);
                    @memcpy(merged[0..s.fixed.len], s.fixed);
                    @memcpy(merged[s.fixed.len..], av);
                    return builtins_mod.callRuntimeValue(al, null, s.func, merged, kw);
                }
            }.run;
            const b = try a.create(PyBuiltin);
            b.* = .{ .name = "partial", .func = callPartial, .extra = st };
            return Value{ .builtin = b };
        }
    };

    try mod.attributes.put("reduce", try makeBuiltin(allocator, "reduce", Impl.reduceFn));
    try mod.attributes.put("lru_cache", try makeBuiltin(allocator, "lru_cache", Impl.lruCacheFn));
    try mod.attributes.put("cache", try makeBuiltin(allocator, "cache", Impl.lruCacheFn));
    try mod.attributes.put("partial", try makeBuiltin(allocator, "partial", Impl.partialFn));
    return Value{ .module = mod };
}

// ============================================================================
// Module: statistics
// ============================================================================
pub fn makeStatisticsModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "statistics");

    const Impl = struct {
        fn toF64Slice(a: Allocator, v: Value) ![]f64 {
            const l = try valueToList(a, v);
            if (l.len == 0) return error.ValueError;
            const out = try a.alloc(f64, l.len);
            for (0..l.len) |i| {
                out[i] = l.get(i).asFloat() orelse return error.TypeError;
            }
            return out;
        }

        fn meanFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const xs = try toF64Slice(a, args[0]);
            defer a.free(xs);
            var sum: f64 = 0.0;
            for (xs) |x| sum += x;
            return Value.makeFloat(sum / @as(f64, @floatFromInt(xs.len)));
        }

        fn medianFn(a: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const sl = (try builtins_mod.builtinSorted(a, ctx, &.{args[0]}, &.{})).list;
            if (sl.len == 0) return error.ValueError;
            const mid = sl.len / 2;
            if (sl.len % 2 == 1) return sl.get(mid);
            const lo = sl.get(mid - 1).asFloat() orelse return error.TypeError;
            const hi = sl.get(mid).asFloat() orelse return error.TypeError;
            return Value.makeFloat((lo + hi) / 2.0);
        }

        fn varianceCalc(xs: []const f64, pop: bool) !f64 {
            if (pop and xs.len < 1) return error.ValueError;
            if (!pop and xs.len < 2) return error.ValueError;
            var mean: f64 = 0.0;
            var m2: f64 = 0.0;
            for (xs, 1..) |x, n| {
                const delta = x - mean;
                mean += delta / @as(f64, @floatFromInt(n));
                m2 += delta * (x - mean);
            }
            const denom: f64 = @floatFromInt(if (pop) xs.len else xs.len - 1);
            return m2 / denom;
        }

        fn varianceFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const xs = try toF64Slice(a, args[0]);
            defer a.free(xs);
            return Value.makeFloat(try varianceCalc(xs, false));
        }

        fn stdevFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const xs = try toF64Slice(a, args[0]);
            defer a.free(xs);
            return Value.makeFloat(@sqrt(try varianceCalc(xs, false)));
        }

        fn pvarianceFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const xs = try toF64Slice(a, args[0]);
            defer a.free(xs);
            return Value.makeFloat(try varianceCalc(xs, true));
        }

        fn pstdevFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len != 1) return error.TypeError;
            const xs = try toF64Slice(a, args[0]);
            defer a.free(xs);
            return Value.makeFloat(@sqrt(try varianceCalc(xs, true)));
        }
    };

    try mod.attributes.put("mean", try makeBuiltin(allocator, "mean", Impl.meanFn));
    try mod.attributes.put("fmean", try makeBuiltin(allocator, "fmean", Impl.meanFn));
    try mod.attributes.put("median", try makeBuiltin(allocator, "median", Impl.medianFn));
    try mod.attributes.put("variance", try makeBuiltin(allocator, "variance", Impl.varianceFn));
    try mod.attributes.put("stdev", try makeBuiltin(allocator, "stdev", Impl.stdevFn));
    try mod.attributes.put("pvariance", try makeBuiltin(allocator, "pvariance", Impl.pvarianceFn));
    try mod.attributes.put("pstdev", try makeBuiltin(allocator, "pstdev", Impl.pstdevFn));
    return Value{ .module = mod };
}

// ============================================================================
// Module: re (compact backtracking engine)
// ============================================================================
pub fn makeReModule(allocator: Allocator) !Value {
    const mod = try PyModule.init(allocator, "re");

    const Engine = struct {
        const MatchSpan = struct { start: usize, end: usize };

        fn isWordChar(c: u8) bool {
            return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
        }

        fn matchAtom(pat: []const u8, pi: *usize, c: u8) bool {
            const p = pat[pi.*];
            if (p == '.') {
                pi.* += 1;
                return c != '\n';
            }
            if (p == '\\' and pi.* + 1 < pat.len) {
                const esc = pat[pi.* + 1];
                pi.* += 2;
                return switch (esc) {
                    'd' => c >= '0' and c <= '9',
                    'D' => !(c >= '0' and c <= '9'),
                    'w' => isWordChar(c),
                    'W' => !isWordChar(c),
                    's' => c == ' ' or c == '\t' or c == '\n' or c == '\r',
                    'S' => !(c == ' ' or c == '\t' or c == '\n' or c == '\r'),
                    else => c == esc,
                };
            }
            if (p == '[') {
                pi.* += 1;
                var neg = false;
                if (pi.* < pat.len and pat[pi.*] == '^') {
                    neg = true;
                    pi.* += 1;
                }
                var matched = false;
                while (pi.* < pat.len and pat[pi.*] != ']') {
                    if (pi.* + 2 < pat.len and pat[pi.* + 1] == '-' and pat[pi.* + 2] != ']') {
                        if (c >= pat[pi.*] and c <= pat[pi.* + 2]) matched = true;
                        pi.* += 3;
                    } else if (pat[pi.*] == '\\' and pi.* + 1 < pat.len) {
                        var sub_i = pi.*;
                        if (matchAtom(pat, &sub_i, c)) matched = true;
                        pi.* = sub_i;
                    } else {
                        if (c == pat[pi.*]) matched = true;
                        pi.* += 1;
                    }
                }
                if (pi.* < pat.len and pat[pi.*] == ']') pi.* += 1;
                return if (neg) !matched else matched;
            }
            pi.* += 1;
            return c == p;
        }

        fn atomEnd(pat: []const u8, start: usize) usize {
            if (start >= pat.len) return start;
            if (pat[start] == '\\' and start + 1 < pat.len) return start + 2;
            if (pat[start] == '[') {
                var i = start + 1;
                if (i < pat.len and pat[i] == '^') i += 1;
                if (i < pat.len and pat[i] == ']') i += 1;
                while (i < pat.len and pat[i] != ']') : (i += 1) {}
                return if (i < pat.len) i + 1 else i;
            }
            return start + 1;
        }

        fn matchHere(pat: []const u8, pi: usize, txt: []const u8, ti: usize) ?usize {
            if (pi >= pat.len) return ti;
            if (pat[pi] == '$' and pi + 1 == pat.len) return if (ti == txt.len) ti else null;
            if (pat[pi] == '(') {
                var depth: usize = 1;
                var close = pi + 1;
                while (close < pat.len and depth > 0) : (close += 1) {
                    if (pat[close] == '\\') {
                        close += 1;
                    } else if (pat[close] == '(') {
                        depth += 1;
                    } else if (pat[close] == ')') {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                }
                const inner = pat[pi + 1 .. close];
                const after = if (close < pat.len) close + 1 else close;
                if (matchHere(inner, 0, txt, ti)) |inner_end| {
                    return matchHere(pat, after, txt, inner_end);
                }
                return null;
            }
            const a_end = atomEnd(pat, pi);
            if (a_end < pat.len and (pat[a_end] == '*' or pat[a_end] == '+' or pat[a_end] == '?')) {
                const q = pat[a_end];
                const min_rep: usize = if (q == '+') 1 else 0;
                const max_rep: usize = if (q == '?') 1 else txt.len - ti;
                var count: usize = 0;
                var cur = ti;
                while (count < max_rep and cur < txt.len) {
                    var check_pi = pi;
                    if (matchAtom(pat, &check_pi, txt[cur])) {
                        cur += 1;
                        count += 1;
                    } else break;
                }
                while (count >= min_rep) {
                    if (matchHere(pat, a_end + 1, txt, ti + count)) |end_pos| return end_pos;
                    if (count == 0) break;
                    count -= 1;
                }
                return null;
            }
            if (ti < txt.len) {
                var next_pi = pi;
                if (matchAtom(pat, &next_pi, txt[ti])) {
                    return matchHere(pat, next_pi, txt, ti + 1);
                }
            }
            return null;
        }

        fn findFirst(pat: []const u8, txt: []const u8, anchored: bool) ?MatchSpan {
            if (pat.len > 0 and pat[0] == '^') {
                if (matchHere(pat[1..], 0, txt, 0)) |e| return .{ .start = 0, .end = e };
                return null;
            }
            if (anchored) {
                if (matchHere(pat, 0, txt, 0)) |e| return .{ .start = 0, .end = e };
                return null;
            }
            var i: usize = 0;
            while (i <= txt.len) : (i += 1) {
                if (matchHere(pat, 0, txt, i)) |e| return .{ .start = i, .end = e };
            }
            return null;
        }

        fn makeMatchObj(a: Allocator, txt: []const u8, sp: MatchSpan) !Value {
            const cls = try PyClass.init(a, "Match", &.{});
            const ins = try PyInstance.init(a, cls);
            try ins.setAttr(a, "_text", try Value.makeString(a, txt[sp.start..sp.end]));
            try ins.setAttr(a, "_start", Value.makeInt(@intCast(sp.start)));
            try ins.setAttr(a, "_end", Value.makeInt(@intCast(sp.end)));

            const M = struct {
                fn groupFn(_: Allocator, ex: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                    const self: *PyInstance = @ptrCast(@alignCast(ex.?));
                    return self.getAttrRaw("_text") orelse error.IndexError;
                }
                fn startFn(_: Allocator, ex: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                    const self: *PyInstance = @ptrCast(@alignCast(ex.?));
                    return self.getAttrRaw("_start") orelse Value.makeInt(0);
                }
                fn endFn(_: Allocator, ex: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                    const self: *PyInstance = @ptrCast(@alignCast(ex.?));
                    return self.getAttrRaw("_end") orelse Value.makeInt(0);
                }
                fn spanFn(al: Allocator, ex: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                    const self: *PyInstance = @ptrCast(@alignCast(ex.?));
                    const items = try al.alloc(Value, 2);
                    items[0] = self.getAttrRaw("_start") orelse Value.makeInt(0);
                    items[1] = self.getAttrRaw("_end") orelse Value.makeInt(0);
                    return Value{ .tuple = try PyTuple.create(al, items) };
                }
            };

            const methods = [_]struct { n: []const u8, f: value_mod.BuiltinFn }{
                .{ .n = "group", .f = M.groupFn },
                .{ .n = "start", .f = M.startFn },
                .{ .n = "end", .f = M.endFn },
                .{ .n = "span", .f = M.spanFn },
            };
            for (methods) |m| {
                const b = try a.create(PyBuiltin);
                b.* = .{ .name = m.n, .func = m.f, .extra = ins };
                try ins.setAttr(a, m.n, Value{ .builtin = b });
            }
            return Value{ .instance = ins };
        }

        fn reMatch(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .string or args[1] != .string) return error.TypeError;
            const sp = findFirst(args[0].string.bytes, args[1].string.bytes, true) orelse return .none;
            return makeMatchObj(a, args[1].string.bytes, sp);
        }

        fn reSearch(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .string or args[1] != .string) return error.TypeError;
            const sp = findFirst(args[0].string.bytes, args[1].string.bytes, false) orelse return .none;
            return makeMatchObj(a, args[1].string.bytes, sp);
        }

        fn reFindall(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 2 or args[0] != .string or args[1] != .string) return error.TypeError;
            const pat = args[0].string.bytes;
            const txt = args[1].string.bytes;
            const out = try PyList.init(a);
            var pos: usize = 0;
            while (pos <= txt.len) {
                const sp = findFirst(pat, txt[pos..], false) orelse break;
                const abs_s = pos + sp.start;
                const abs_e = pos + sp.end;
                try out.append(a, try Value.makeString(a, txt[abs_s..abs_e]));
                pos = if (abs_e > pos) abs_e else pos + 1;
            }
            return Value{ .list = out };
        }

        fn reSub(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
            if (args.len < 3 or args[0] != .string or args[1] != .string or args[2] != .string) return error.TypeError;
            const pat = args[0].string.bytes;
            const repl = args[1].string.bytes;
            const txt = args[2].string.bytes;
            var out: std.ArrayList(u8) = .empty;
            var pos: usize = 0;
            while (pos <= txt.len) {
                const sp = findFirst(pat, txt[pos..], false) orelse {
                    try out.appendSlice(a, txt[pos..]);
                    break;
                };
                try out.appendSlice(a, txt[pos .. pos + sp.start]);
                try out.appendSlice(a, repl);
                pos += @max(sp.end, 1);
                if (sp.end == 0 and pos <= txt.len) {
                    try out.append(a, txt[pos - 1]);
                }
            }
            return Value.makeString(a, try out.toOwnedSlice(a));
        }
    };

    try mod.attributes.put("match", try makeBuiltin(allocator, "match", Engine.reMatch));
    try mod.attributes.put("search", try makeBuiltin(allocator, "search", Engine.reSearch));
    try mod.attributes.put("findall", try makeBuiltin(allocator, "findall", Engine.reFindall));
    try mod.attributes.put("sub", try makeBuiltin(allocator, "sub", Engine.reSub));
    return Value{ .module = mod };
}
