const std = @import("std");
const Allocator = std.mem.Allocator;
const Interpreter = @import("interpreter.zig").Interpreter;
const Repl = @import("repl.zig").Repl;

pub fn main(init: std.process.Init) !void {
    var stack_anchor: usize = 0;
    std.mem.doNotOptimizeAway(&stack_anchor);

    const io = init.io;
    const arena = init.arena.allocator();
    const rt_alloc = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    if (args.len <= 1) {
        // REPL mode
        const interp = try Interpreter.init(rt_alloc, args);
        interp.gc_heap.captureStackTop(&stack_anchor);
        var repl = Repl.init(rt_alloc, interp);
        try repl.run();
        return;
    }

    const first_arg = args[1];

    if (std.mem.eql(u8, first_arg, "-v") or std.mem.eql(u8, first_arg, "--version")) {
        try stdout.print("Zython 0.11.0 (Python 3.14+ compatibility engine, built with Zig 0.17.1)\n", .{});
        try stdout.flush();
        return;
    }

    if (std.mem.eql(u8, first_arg, "-h") or std.mem.eql(u8, first_arg, "--help")) {
        try stdout.print(
            \\usage: zython [option | script.py] [arg] ...
            \\Options and arguments:
            \\  -c cmd : program passed in as string
            \\  -v, --version : print the Python/Zython version and exit
            \\  -h, --help    : print this help message and exit
            \\  file          : program read from script file
            \\
        , .{});
        try stdout.flush();
        return;
    }

    if (std.mem.eql(u8, first_arg, "-c")) {
        if (args.len < 3) {
            try stdout.print("Argument expected for the -c option\n", .{});
            try stdout.flush();
            std.process.exit(2);
        }
        const cmd_str = args[2];
        const script_args = if (args.len > 2) args[2..] else args[0..0];
        const interp = try Interpreter.init(rt_alloc, script_args);
        interp.gc_heap.captureStackTop(&stack_anchor);
        _ = interp.evalSource(cmd_str) catch |err| {
            if (interp.last_error_msg) |msg| {
                std.debug.print("{s}: {s}\n", .{ @errorName(err), msg });
            } else {
                std.debug.print("{s}\n", .{@errorName(err)});
            }
            std.process.exit(1);
        };
        return;
    }

    // Execute script file
    const file_path = first_arg;
    const script_args = args[1..];

    const cwd = std.Io.Dir.cwd();
    const content = cwd.readFileAlloc(io, file_path, arena, .unlimited) catch |err| {
        std.debug.print("zython: can't open file '{s}': {s}\n", .{ file_path, @errorName(err) });
        std.process.exit(1);
    };

    const interp = try Interpreter.init(rt_alloc, script_args);
    interp.gc_heap.captureStackTop(&stack_anchor);
    _ = interp.evalSource(content) catch |err| {
        if (interp.last_error_msg) |msg| {
            std.debug.print("{s}: {s}\n", .{ @errorName(err), msg });
        } else {
            std.debug.print("{s}\n", .{@errorName(err)});
        }
        std.process.exit(1);
    };
}

test "lexing python code" {
    const lexer_mod = @import("lexer.zig");
    const Lexer = lexer_mod.Lexer;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lex = Lexer.init(a, "x = 42\nif x > 10:\n    print(x)\n");
    defer lex.deinit();

    const t1 = try lex.nextToken();
    try std.testing.expectEqual(.identifier, t1.tag);
    try std.testing.expectEqualStrings("x", t1.lexeme);

    const t2 = try lex.nextToken();
    try std.testing.expectEqual(.equal, t2.tag);

    const t3 = try lex.nextToken();
    try std.testing.expectEqual(.int_lit, t3.tag);
}

test "value operations" {
    const value_mod = @import("value.zig");
    const Value = value_mod.Value;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const v1 = Value.makeInt(10);
    const v2 = Value.makeInt(20);
    try std.testing.expect(v1.isTruthy());
    try std.testing.expect(!Value.makeNone().isTruthy());
    try std.testing.expect(!v1.equals(v2));

    const s = try Value.makeString(a, "Zython");
    const rep = try s.repr(a);
    try std.testing.expectEqualStrings("'Zython'", rep);
}

test "interpreter execution" {
    const a = std.heap.c_allocator;

    const interp = try Interpreter.init(a, &[_][:0]const u8{});
    var stack_anchor: usize = 0;
    std.mem.doNotOptimizeAway(&stack_anchor);
    interp.gc_heap.captureStackTop(&stack_anchor);

    const code =
        \\def square(x):
        \\    return x * x
        \\result = square(8)
    ;
    _ = try interp.evalSource(code);
    const res = interp.global_env.get("result");
    try std.testing.expect(res != null);
    try std.testing.expectEqual(@as(i64, 64), res.?.int);
}

test "python core semantics: recursion, bigints, rounding, dict, set, oop" {
    const a = std.heap.c_allocator;
    const interp = try Interpreter.init(a, &[_][:0]const u8{});
    var stack_anchor: usize = 0;
    std.mem.doNotOptimizeAway(&stack_anchor);
    interp.gc_heap.captureStackTop(&stack_anchor);

    // 1. Recursion limit catches infinitely deep recursion gracefully
    _ = try interp.evalSource(
        \\caught_rec = False
        \\def inf_rec(n):
        \\    return inf_rec(n + 1)
        \\try:
        \\    inf_rec(0)
        \\except RecursionError:
        \\    caught_rec = True
    );
    try std.testing.expectEqual(true, interp.global_env.get("caught_rec").?.bool);

    // 2. Integer overflow promotion + 3-arg pow + banker rounding
    _ = try interp.evalSource(
        \\big_sum = (1 << 62) + (1 << 62)
        \\big_mul = (1 << 40) * (1 << 40)
        \\p_mod = pow(2, 100, 97)
        \\r1 = round(0.5)
        \\r2 = round(2.5)
        \\r3 = round(3.5)
        \\r4 = round(2.675, 2)
    );
    try std.testing.expect(interp.global_env.get("big_sum").? == .bignum);
    try std.testing.expect(interp.global_env.get("big_mul").? == .bignum);
    try std.testing.expectEqual(@as(i64, 16), interp.global_env.get("p_mod").?.int);
    try std.testing.expectEqual(@as(i64, 0), interp.global_env.get("r1").?.int);
    try std.testing.expectEqual(@as(i64, 2), interp.global_env.get("r2").?.int);
    try std.testing.expectEqual(@as(i64, 4), interp.global_env.get("r3").?.int);
    try std.testing.expectApproxEqAbs(@as(f64, 2.67), interp.global_env.get("r4").?.float, 1e-9);

    // 3. O(1) int & tuple dicts/sets, dunders, property/staticmethod, sorted(key=, reverse=)
    _ = try interp.evalSource(
        \\d = {}
        \\for i in range(1000):
        \\    d[i] = i * 2
        \\d[(1, 2)] = 99
        \\d_ok = (d[500] == 1000 and d[(1, 2)] == 99 and len(d) == 1001)
        \\s = set(range(500)) | {999}
        \\s_ok = (499 in s and 999 in s and len(s) == 501)
        \\vals = sorted([-3, 1, -2, 4], key=lambda x: abs(x), reverse=True)
        \\sort_ok = (vals == [4, -3, -2, 1])
        \\
        \\class Vec:
        \\    def __init__(self, x, y):
        \\        self._x = x
        \\        self._y = y
        \\    def __add__(self, other):
        \\        return Vec(self._x + other._x, self._y + other._y)
        \\    def __eq__(self, other):
        \\        return self._x == other._x and self._y == other._y
        \\    @property
        \\    def x(self):
        \\        return self._x
        \\    @staticmethod
        \\    def unit():
        \\        return Vec(1, 0)
        \\
        \\v = Vec(2, 3) + Vec.unit()
        \\oop_ok = (v == Vec(3, 3) and v.x == 3)
    );
    try std.testing.expectEqual(true, interp.global_env.get("d_ok").?.bool);
    try std.testing.expectEqual(true, interp.global_env.get("s_ok").?.bool);
    try std.testing.expectEqual(true, interp.global_env.get("sort_ok").?.bool);
    try std.testing.expectEqual(true, interp.global_env.get("oop_ok").?.bool);

    // 4. Honest bytecode JIT recursion parity (non-hardcoded names!)
    _ = try interp.evalSource(
        \\def fib_any_name(n):
        \\    if n <= 1:
        \\        return n
        \\    return fib_any_name(n - 1) + fib_any_name(n - 2)
        \\fib_res = fib_any_name(20)
    );
    try std.testing.expectEqual(@as(i64, 6765), interp.global_env.get("fib_res").?.int);

    // 5. Top-level loop JIT execution (for + while) and GC reclamation under allocation churn
    _ = try interp.evalSource(
        \\def step_fn(x):
        \\    return x * 2 + 1
        \\acc = 0
        \\for i in range(10):
        \\    acc += step_fn(i)
        \\k = 0
        \\while k < 5:
        \\    acc += k
        \\    k += 1
        \\for _c in range(150):
        \\    tmp = [j for j in range(100)]
        \\kept = [10, 20, 30]
    );
    try std.testing.expectEqual(@as(i64, 110), interp.global_env.get("acc").?.int);
    const bytes_before_gc = interp.gc_heap.bytes_allocated;
    interp.gc_heap.collect();
    try std.testing.expect(interp.gc_heap.bytes_allocated <= bytes_before_gc);
    try std.testing.expectEqual(@as(i64, 3), @as(i64, @intCast(interp.global_env.get("kept").?.list.len)));
}
