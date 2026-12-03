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
const PyBytes = value_mod.PyBytes;
const PyComplex = value_mod.PyComplex;
const PyDescriptor = value_mod.PyDescriptor;
const PySuper = value_mod.PySuper;
const PyException = value_mod.PyException;
const PyFunction = value_mod.PyFunction;
const PyBuiltin = value_mod.PyBuiltin;
const PyClass = value_mod.PyClass;
const PyInstance = value_mod.PyInstance;
const PyBoundMethod = value_mod.PyBoundMethod;
const PyModule = value_mod.PyModule;
const PyBigInt = value_mod.PyBigInt;
const PyGenerator = value_mod.PyGenerator;
const PyCoroutine = value_mod.PyCoroutine;
const DictEntry = value_mod.DictEntry;
const ast_mod = @import("ast.zig");
const Expr = ast_mod.Expr;
const Stmt = ast_mod.Stmt;
const BinaryOp = ast_mod.BinaryOp;
const UnaryOp = ast_mod.UnaryOp;
const CompareOp = ast_mod.CompareOp;
const BoolOp = ast_mod.BoolOp;
const Param = ast_mod.Param;
const environment_mod = @import("environment.zig");
const Environment = environment_mod.Environment;
const builtins_mod = @import("builtins.zig");
const stdlib_extra = @import("stdlib_extra.zig");
const parser_mod = @import("parser.zig");
const Parser = parser_mod.Parser;
const bytecode_mod = @import("bytecode.zig");
const Chunk = bytecode_mod.Chunk;
const compiler_mod = @import("compiler.zig");
const Compiler = compiler_mod.Compiler;
const vm_mod = @import("vm.zig");
const VM = vm_mod.VM;
const jit_mod = @import("jit.zig");
const JitEngine = jit_mod.JitEngine;
const capi = @import("capi.zig");

pub threadlocal var current_vm: ?*VM = null;

pub const CachedLoop = struct {
    chunk: *Chunk,
    jit_entry: ?*const anyopaque = null,
    compile_failed: bool = false,
};

pub const Interpreter = struct {
    allocator: Allocator,
    gc_heap: value_mod.GcHeap,
    builtins_env: *Environment,
    global_env: *Environment,
    modules: std.StringHashMap(Value),
    cli_args: []const [:0]const u8,

    // High-performance environment pooling for 0-allocation function execution
    env_pool: [2048]*Environment = undefined,
    env_pool_top: usize = 0,
    env_pool_mutex: value_mod.AtomicMutex = .{},
    thread_counter: std.atomic.Value(i64) = std.atomic.Value(i64).init(1),
    recursion_depth: usize = 0,
    return_value: Value = .none,
    current_yield_gen: ?*PyGenerator = null,
    current_exception: ?anyerror = null,
    current_exception_val: Value = .none,
    vm: VM = undefined,
    jit: JitEngine = undefined,
    alloc_chunks: std.ArrayList(*Chunk) = .empty,
    classes: std.ArrayList(*PyClass) = .empty,
    escaped_envs: std.ArrayList(*Environment) = .empty,
    loop_chunks: std.AutoHashMap(usize, CachedLoop),
    last_error_msg: ?[]const u8 = null,

    fn markDeepValue(heap: *value_mod.GcHeap, val: Value, seen_depth: u8) void {
        value_mod.markValue(heap, val);
        if (seen_depth >= 12) return;
        switch (val) {
            .function => |f| {
                for (f.defaults) |dv| markDeepValue(heap, dv, seen_depth + 1);
                for (f.kwonly_defaults) |opt_dv| {
                    if (opt_dv) |dv| markDeepValue(heap, dv, seen_depth + 1);
                }
            },
            .generator => |g| {
                for (g.items.items) |it| markDeepValue(heap, it, seen_depth + 1);
            },
            .coroutine => |c| markDeepValue(heap, c.result, seen_depth + 1),
            .descriptor => |d| {
                markDeepValue(heap, d.func, seen_depth + 1);
                markDeepValue(heap, d.setter, seen_depth + 1);
            },
            .super_obj => |sp| {
                markDeepValue(heap, sp.instance, seen_depth + 1);
            },
            .exception => {},
            .module => |m| {
                var mit = m.attributes.valueIterator();
                while (mit.next()) |vp| value_mod.markValue(heap, vp.*);
            },
            .class => |cls| {
                var cit = cls.attributes.valueIterator();
                while (cit.next()) |vp| markDeepValue(heap, vp.*, seen_depth + 1);
            },
            else => {},
        }
    }

    fn markEnvRoots(heap: *value_mod.GcHeap, env: *Environment) void {
        var i: u8 = 0;
        while (i < env.fast_count) : (i += 1) {
            markDeepValue(heap, env.fast_slots[i].val, 0);
        }
        if (env.bindings) |*b| {
            var it = b.valueIterator();
            while (it.next()) |vp| markDeepValue(heap, vp.*, 0);
        }
    }

    pub fn markInterpreterGcRoots(heap: *value_mod.GcHeap, ctx: *anyopaque) void {
        const self: *Interpreter = @ptrCast(@alignCast(ctx));
        markEnvRoots(heap, self.builtins_env);
        markEnvRoots(heap, self.global_env);
        markDeepValue(heap, self.return_value, 0);
        markDeepValue(heap, self.current_exception_val, 0);
        if (self.current_yield_gen) |g| {
            for (g.items.items) |it| markDeepValue(heap, it, 0);
        }
        for (self.escaped_envs.items) |e| markEnvRoots(heap, e);
        for (self.classes.items) |cls| {
            var cit = cls.attributes.valueIterator();
            while (cit.next()) |vp| markDeepValue(heap, vp.*, 0);
        }
        for (self.alloc_chunks.items) |ch| {
            for (ch.constants.items) |cv| markDeepValue(heap, cv, 0);
        }
        var lit = self.loop_chunks.valueIterator();
        while (lit.next()) |lc| {
            for (lc.chunk.constants.items) |cv| markDeepValue(heap, cv, 0);
        }
        var mod_it = self.modules.valueIterator();
        while (mod_it.next()) |mv| markDeepValue(heap, mv.*, 0);
        self.vm.markRoots(heap);
        var fi: usize = 0;
        while (fi < self.vm.frame_count) : (fi += 1) {
            if (self.vm.frames[fi].env) |fe| markEnvRoots(heap, fe);
        }
        if (current_vm) |cvm| {
            if (cvm != &self.vm) {
                cvm.markRoots(heap);
                var cfi: usize = 0;
                while (cfi < cvm.frame_count) : (cfi += 1) {
                    if (cvm.frames[cfi].env) |fe| markEnvRoots(heap, fe);
                }
            }
        }
    }

    fn callRuntimeHook(ctx: *anyopaque, callee: Value, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
        const self: *Interpreter = @ptrCast(@alignCast(ctx));
        return self.callValue(callee, args, kwargs);
    }

    fn binaryRuntimeHook(ctx: *anyopaque, left: Value, op: BinaryOp, right: Value) anyerror!Value {
        const self: *Interpreter = @ptrCast(@alignCast(ctx));
        return self.evalBinaryOp(left, op, right);
    }

    fn compareRuntimeHook(ctx: *anyopaque, left: Value, op: CompareOp, right: Value) bool {
        const self: *Interpreter = @ptrCast(@alignCast(ctx));
        return self.evalCompareOp(left, op, right);
    }

    fn getattrRuntimeHook(ctx: *anyopaque, obj: Value, attr: []const u8) anyerror!Value {
        const self: *Interpreter = @ptrCast(@alignCast(ctx));
        return self.evalAttribute(obj, attr);
    }

    fn setattrRuntimeHook(ctx: *anyopaque, obj: Value, attr: []const u8, val: Value) anyerror!void {
        const self: *Interpreter = @ptrCast(@alignCast(ctx));
        if (obj == .instance) {
            try obj.instance.setAttr(self.allocator, attr, val);
            return;
        }
        if (obj == .module) {
            try obj.module.attributes.put(attr, val);
            return;
        }
        if (obj == .class) {
            try obj.class.attributes.put(attr, val);
            return;
        }
        return error.AttributeError;
    }

    fn delattrRuntimeHook(ctx: *anyopaque, obj: Value, attr: []const u8) anyerror!void {
        _ = ctx;
        if (obj == .instance) {
            const ins = obj.instance;
            var i: u8 = 0;
            while (i < ins.inline_count) : (i += 1) {
                if (std.mem.eql(u8, ins.inline_slots[i].name, attr)) {
                    ins.inline_slots[i] = ins.inline_slots[ins.inline_count - 1];
                    ins.inline_count -= 1;
                    return;
                }
            }
            if (ins.attributes) |*attrs| {
                if (attrs.remove(attr)) return;
            }
            return error.AttributeError;
        }
        if (obj == .module) {
            if (obj.module.attributes.remove(attr)) return;
            return error.AttributeError;
        }
        return error.AttributeError;
    }

    pub fn init(allocator: Allocator, cli_args: []const [:0]const u8) !*Interpreter {
        const self = try allocator.create(Interpreter);

        // Separate builtins environment so global_env has completely clean fast_slots
        const b_env = try Environment.init(allocator, null);
        try builtins_mod.populateBuiltins(allocator, b_env);

        const g_env = try Environment.init(allocator, b_env);
        g_env.globals = g_env;

        self.* = .{
            .allocator = allocator,
            .gc_heap = value_mod.GcHeap.init(allocator),
            .builtins_env = b_env,
            .global_env = g_env,
            .modules = std.StringHashMap(Value).init(allocator),
            .cli_args = cli_args,
            .env_pool_top = 0,
            .env_pool_mutex = .{},
            .thread_counter = std.atomic.Value(i64).init(1),
            .recursion_depth = 0,
            .return_value = .none,
            .vm = undefined,
            .jit = undefined,
            .alloc_chunks = .empty,
            .classes = .empty,
            .escaped_envs = .empty,
            .loop_chunks = std.AutoHashMap(usize, CachedLoop).init(allocator),
            .last_error_msg = null,
        };
        self.vm = VM.init(allocator, self);
        self.jit = JitEngine.init(allocator);
        VM.installJitBridge(&self.jit);
        value_mod.attachGcTrace(&self.gc_heap, self, &markInterpreterGcRoots);
        builtins_mod.eval_callbacks = .{
            .call_fn = &callRuntimeHook,
            .binary_fn = &binaryRuntimeHook,
            .compare_fn = &compareRuntimeHook,
            .getattr_fn = &getattrRuntimeHook,
            .setattr_fn = &setattrRuntimeHook,
            .delattr_fn = &delattrRuntimeHook,
        };
        builtins_mod.active_eval_ctx = @ptrCast(self);

        // Preallocate pool of environments
        var pi: usize = 0;
        while (pi < 1024) : (pi += 1) {
            self.env_pool[pi] = try Environment.init(allocator, null);
            self.env_pool[pi].in_pool = true;
        }
        self.env_pool_top = 1024;

        // Preload standard modules
        const mod_math = try builtins_mod.makeMathModule(allocator);
        try self.modules.put("math", mod_math);

        const mod_time = try builtins_mod.makeTimeModule(allocator);
        try self.modules.put("time", mod_time);

        const mod_sys = try builtins_mod.makeSysModule(allocator, cli_args);
        try self.modules.put("sys", mod_sys);

        const mod_asyncio = try builtins_mod.makeAsyncioModule(allocator);
        try self.modules.put("asyncio", mod_asyncio);

        const mod_threading = try builtins_mod.makeThreadingModule(allocator);
        try self.modules.put("threading", mod_threading);

        const mod_cf = try builtins_mod.makeConcurrentFuturesModule(allocator);
        try self.modules.put("concurrent.futures", mod_cf);

        const mod_concurrent = try value_mod.PyModule.init(allocator, "concurrent");
        try mod_concurrent.attributes.put("futures", mod_cf);
        try self.modules.put("concurrent", Value{ .module = mod_concurrent });

        capi.initCApi(allocator);
        const mod_ctypes = try builtins_mod.makeCtypesModule(allocator);
        try self.modules.put("ctypes", mod_ctypes);

        const mod_os = try builtins_mod.makeOsModule(allocator);
        try self.modules.put("os", mod_os);
        if (mod_os == .module) {
            if (mod_os.module.attributes.get("path")) |path_val| {
                try self.modules.put("os.path", path_val);
            }
        }

        const mod_socket = try builtins_mod.makeSocketModule(allocator);
        try self.modules.put("socket", mod_socket);

        const mod_json = try builtins_mod.makeJsonModule(allocator);
        try self.modules.put("json", mod_json);

        const mod_random = try builtins_mod.makeRandomModule(allocator);
        try self.modules.put("random", mod_random);

        const mod_hashlib = try builtins_mod.makeHashlibModule(allocator);
        try self.modules.put("hashlib", mod_hashlib);

        try self.modules.put("string", try stdlib_extra.makeStringModule(allocator));
        try self.modules.put("bisect", try stdlib_extra.makeBisectModule(allocator));
        try self.modules.put("heapq", try stdlib_extra.makeHeapqModule(allocator));
        try self.modules.put("collections", try stdlib_extra.makeCollectionsModule(allocator));
        try self.modules.put("itertools", try stdlib_extra.makeItertoolsModule(allocator));
        try self.modules.put("functools", try stdlib_extra.makeFunctoolsModule(allocator));
        try self.modules.put("statistics", try stdlib_extra.makeStatisticsModule(allocator));
        try self.modules.put("re", try stdlib_extra.makeReModule(allocator));

        return self;
    }

    pub inline fn acquireEnv(self: *Interpreter, parent: ?*Environment) *Environment {
        self.env_pool_mutex.lock();
        if (self.env_pool_top > 0) {
            self.env_pool_top -= 1;
            const env = self.env_pool[self.env_pool_top];
            self.env_pool_mutex.unlock();
            env.reset(parent);
            return env;
        }
        self.env_pool_mutex.unlock();
        return Environment.init(self.allocator, parent) catch unreachable;
    }

    pub inline fn releaseEnv(self: *Interpreter, env: *Environment) void {
        if (env.is_escaped) {
            self.escaped_envs.append(self.allocator, env) catch {};
            return;
        }
        self.env_pool_mutex.lock();
        defer self.env_pool_mutex.unlock();
        if (self.env_pool_top < self.env_pool.len) {
            env.in_pool = true;
            self.env_pool[self.env_pool_top] = env;
            self.env_pool_top += 1;
        }
    }

    pub fn evalSource(self: *Interpreter, source: []const u8) anyerror!Value {
        const stack_probe: usize = 0;
        self.gc_heap.captureStackTop(&stack_probe);
        const prev_ctx = builtins_mod.active_eval_ctx;
        builtins_mod.active_eval_ctx = @ptrCast(self);
        defer builtins_mod.active_eval_ctx = prev_ctx;

        var parser = try Parser.init(self.allocator, source);
        defer parser.deinit();

        const stmts = try parser.parseModule();
        return self.evalSuite(stmts, self.global_env);
    }

    pub fn evalSuite(self: *Interpreter, stmts: []const Stmt, env: *Environment) anyerror!Value {
        var last_val: Value = .none;
        for (stmts) |stmt| {
            const res = try self.evalStmt(stmt, env);
            switch (res) {
                .return_flow, .break_flow, .continue_flow => return res,
                else => {
                    last_val = res;
                },
            }
        }
        return last_val;
    }

    pub fn hasYield(stmts: []const Stmt) bool {
        for (stmts) |stmt| {
            if (stmtHasYield(stmt)) return true;
        }
        return false;
    }

    fn stmtHasYield(stmt: Stmt) bool {
        switch (stmt) {
            .expr_stmt => |e| return exprHasYield(e),
            .assign => |a| return exprHasYield(a.value),
            .aug_assign => |a| return exprHasYield(a.value),
            .return_stmt => |opt_e| return if (opt_e) |e| exprHasYield(e) else false,
            .if_stmt => |s| {
                if (exprHasYield(s.condition)) return true;
                if (hasYield(s.then_branch)) return true;
                for (s.elif_branches) |el| {
                    if (exprHasYield(el.condition) or hasYield(el.body)) return true;
                }
                if (s.else_branch) |eb| {
                    if (hasYield(eb)) return true;
                }
                return false;
            },
            .while_stmt => |s| {
                if (exprHasYield(s.condition)) return true;
                if (hasYield(s.body)) return true;
                if (s.else_branch) |eb| {
                    if (hasYield(eb)) return true;
                }
                return false;
            },
            .for_stmt => |s| {
                if (exprHasYield(s.iter)) return true;
                if (hasYield(s.body)) return true;
                if (s.else_branch) |eb| {
                    if (hasYield(eb)) return true;
                }
                return false;
            },
            .with_stmt => |w| {
                if (exprHasYield(w.context_expr)) return true;
                if (hasYield(w.body)) return true;
                return false;
            },
            .try_stmt => |t| {
                if (hasYield(t.body)) return true;
                for (t.handlers) |h| {
                    if (hasYield(h.body)) return true;
                }
                if (t.else_branch) |eb| {
                    if (hasYield(eb)) return true;
                }
                if (t.finally_branch) |fb| {
                    if (hasYield(fb)) return true;
                }
                return false;
            },
            .assert_stmt => |a| {
                if (exprHasYield(a.condition)) return true;
                if (a.message) |m| return exprHasYield(m);
                return false;
            },
            .del_stmt => return false,
            .match_stmt => |ms| {
                if (exprHasYield(ms.subject)) return true;
                for (ms.cases) |mc| {
                    if (mc.guard) |g| if (exprHasYield(g)) return true;
                    if (hasYield(mc.body)) return true;
                }
                return false;
            },
            .def_stmt, .class_stmt, .break_stmt, .continue_stmt, .pass_stmt, .import_stmt, .import_from_stmt, .raise_stmt, .global_stmt, .nonlocal_stmt => return false,
        }
    }

    fn exprHasYield(expr: *Expr) bool {
        switch (expr.*) {
            .yield_expr, .yield_from_expr => return true,
            .await_expr, .starred => |a| return exprHasYield(a),
            .walrus => |w| return exprHasYield(w.value),
            .binary => |b| return exprHasYield(b.left) or exprHasYield(b.right),
            .unary => |u| return exprHasYield(u.expr),
            .compare => |cmp| {
                if (exprHasYield(cmp.left)) return true;
                for (cmp.rights) |r| {
                    if (exprHasYield(r)) return true;
                }
                return false;
            },
            .bool_op => |bo| {
                for (bo.values) |v| {
                    if (exprHasYield(v)) return true;
                }
                return false;
            },
            .call => |c| {
                if (exprHasYield(c.callee)) return true;
                for (c.args) |a| {
                    if (exprHasYield(a)) return true;
                }
                for (c.kwargs) |kw| {
                    if (exprHasYield(kw.value)) return true;
                }
                return false;
            },
            .attribute => |a| return exprHasYield(a.value),
            .subscript => |s| return exprHasYield(s.value),
            .list_expr, .tuple_expr, .set_expr => |items| {
                for (items) |it| {
                    if (exprHasYield(it)) return true;
                }
                return false;
            },
            .dict_expr => |d| {
                for (d.keys) |k| {
                    if (exprHasYield(k)) return true;
                }
                for (d.values) |v| {
                    if (exprHasYield(v)) return true;
                }
                for (d.entries) |en| {
                    if (en.key) |ek| if (exprHasYield(ek)) return true;
                    if (exprHasYield(en.value)) return true;
                }
                return false;
            },
            .ternary => |t| return exprHasYield(t.if_val) or exprHasYield(t.condition) or exprHasYield(t.else_val),
            .list_comp, .set_comp, .gen_expr => |lc| {
                if (exprHasYield(lc.elt)) return true;
                for (lc.clauses) |cl| {
                    if (exprHasYield(cl.iter)) return true;
                    for (cl.conditions) |cond| if (exprHasYield(cond)) return true;
                }
                return false;
            },
            .dict_comp => |dc| {
                if (exprHasYield(dc.key) or exprHasYield(dc.value)) return true;
                for (dc.clauses) |cl| {
                    if (exprHasYield(cl.iter)) return true;
                    for (cl.conditions) |cond| if (exprHasYield(cond)) return true;
                }
                return false;
            },
            .f_string => |fs| {
                for (fs.parts) |p| {
                    if (p == .expr and exprHasYield(p.expr.node)) return true;
                }
                return false;
            },
            .literal, .identifier, .lambda => return false,
        }
    }

    fn resolveGlobalForLoop(ctx: *anyopaque, name: []const u8) ?Value {
        const self: *Interpreter = @ptrCast(@alignCast(ctx));
        return self.global_env.get(name) orelse self.builtins_env.get(name);
    }

    fn tryRunCompiledLoop(self: *Interpreter, cache_key: usize, stmt: Stmt, env: *Environment) ?anyerror!Value {
        if (env != self.global_env) return null;
        if (self.loop_chunks.getPtr(cache_key)) |entry| {
            if (entry.compile_failed) return null;
            return self.vm.runCompiledLoop(entry.chunk, entry.jit_entry, env);
        }
        const ch = self.allocator.create(Chunk) catch return null;
        ch.* = Chunk.init(self.allocator);
        var comp = Compiler.init(self.allocator, ch);
        const stmts_arr = [_]Stmt{stmt};
        comp.compileSuite(&stmts_arr) catch {
            ch.deinit();
            self.allocator.destroy(ch);
            self.loop_chunks.put(cache_key, .{ .chunk = undefined, .compile_failed = true }) catch {};
            return null;
        };
        _ = comp.emit(.op_none, 0) catch {};
        _ = comp.emit(.op_return, 0) catch {};
        ch.num_locals = comp.local_count;
        const jit_fn = self.jit.compileLoopChunk(ch, &resolveGlobalForLoop, self);
        const je: ?*const anyopaque = if (jit_fn) |jp| @ptrCast(jp) else null;
        self.loop_chunks.put(cache_key, .{ .chunk = ch, .jit_entry = je, .compile_failed = false }) catch {};
        return self.vm.runCompiledLoop(ch, je, env);
    }

    fn matchPattern(self: *Interpreter, pat: ast_mod.MatchPattern, subject: Value, env: *Environment) !bool {
        switch (pat) {
            .wildcard => return true,
            .capture => |name| {
                try env.set(name, subject);
                return true;
            },
            .literal => |lit| return subject.equals(lit),
            .or_pat => |alts| {
                for (alts) |sub_p| {
                    if (try self.matchPattern(sub_p, subject, env)) return true;
                }
                return false;
            },
            .sequence => |pats| {
                if (subject == .list) {
                    if (subject.list.len != pats.len) return false;
                    for (pats, 0..) |sub_p, i| {
                        if (!(try self.matchPattern(sub_p, subject.list.get(i), env))) return false;
                    }
                    return true;
                }
                if (subject == .tuple) {
                    if (subject.tuple.items.len != pats.len) return false;
                    for (pats, 0..) |sub_p, i| {
                        if (!(try self.matchPattern(sub_p, subject.tuple.items[i], env))) return false;
                    }
                    return true;
                }
                return false;
            },
        }
    }

    fn exceptionMatchesType(self: *Interpreter, exc_err: anyerror, et: *Expr, env: *Environment) bool {
        if (et.* == .tuple_expr) {
            for (et.tuple_expr) |sub_e| {
                if (self.exceptionMatchesType(exc_err, sub_e, env)) return true;
            }
            return false;
        }
        const err_name = @errorName(exc_err);
        const actual_name = if (self.current_exception_val == .exception)
            self.current_exception_val.exception.type_name
        else
            err_name;

        var type_name: []const u8 = "";
        if (et.* == .identifier) {
            type_name = et.identifier.name;
        } else {
            const ev = self.evalExpr(et, env) catch return false;
            if (ev == .class) type_name = ev.class.name;
        }
        if (std.mem.eql(u8, type_name, "Exception") or std.mem.eql(u8, type_name, "BaseException")) return true;
        if (std.mem.eql(u8, type_name, actual_name) or std.mem.eql(u8, type_name, err_name)) return true;
        if (std.mem.eql(u8, type_name, "LookupError") and (std.mem.eql(u8, actual_name, "KeyError") or std.mem.eql(u8, actual_name, "IndexError"))) return true;
        if (std.mem.eql(u8, type_name, "ArithmeticError") and (std.mem.eql(u8, actual_name, "ZeroDivisionError") or std.mem.eql(u8, actual_name, "OverflowError"))) return true;
        if (std.mem.eql(u8, type_name, "OSError") and (std.mem.eql(u8, actual_name, "FileNotFoundError") or std.mem.eql(u8, actual_name, "FileNotFound"))) return true;
        if (std.mem.eql(u8, type_name, "FileNotFoundError") and std.mem.eql(u8, err_name, "FileNotFound")) return true;
        return false;
    }

    pub fn evalStmt(self: *Interpreter, stmt: Stmt, env: *Environment) anyerror!Value {
        switch (stmt) {
            .expr_stmt => |e| {
                return self.evalExpr(e, env);
            },
            .assign => |a| {
                const val = try self.evalExpr(a.value, env);
                for (a.targets) |target| {
                    try self.assignTarget(target, val, env);
                }
                return .none;
            },
            .aug_assign => |aa| {
                if (aa.target.* == .identifier) {
                    if (env.getSlotPtr(aa.target.identifier.name)) |slot| {
                        const rhs = try self.evalExpr(aa.value, env);
                        if (slot.* == .int and rhs == .int) {
                            switch (aa.op) {
                                .add => {
                                    const ov = @addWithOverflow(slot.*.int, rhs.int);
                                    slot.* = if (ov[1] == 0) Value.makeInt(ov[0]) else try value_mod.bigAdd(self.allocator, slot.*, rhs);
                                    return .none;
                                },
                                .sub => {
                                    const ov = @subWithOverflow(slot.*.int, rhs.int);
                                    slot.* = if (ov[1] == 0) Value.makeInt(ov[0]) else try value_mod.bigSub(self.allocator, slot.*, rhs);
                                    return .none;
                                },
                                .mul => {
                                    const ov = @mulWithOverflow(slot.*.int, rhs.int);
                                    slot.* = if (ov[1] == 0) Value.makeInt(ov[0]) else try value_mod.bigMul(self.allocator, slot.*, rhs);
                                    return .none;
                                },
                                .floor_div => {
                                    if (rhs.int == 0) return error.ZeroDivisionError;
                                    if (slot.*.int == std.math.minInt(i64) and rhs.int == -1) {
                                        slot.* = try value_mod.bigNeg(self.allocator, slot.*);
                                    } else {
                                        slot.*.int = @divFloor(slot.*.int, rhs.int);
                                    }
                                    return .none;
                                },
                                .mod => {
                                    if (rhs.int == 0) return error.ZeroDivisionError;
                                    slot.*.int = @mod(slot.*.int, rhs.int);
                                    return .none;
                                },
                                .bit_and => {
                                    slot.*.int &= rhs.int;
                                    return .none;
                                },
                                .bit_or => {
                                    slot.*.int |= rhs.int;
                                    return .none;
                                },
                                .bit_xor => {
                                    slot.*.int ^= rhs.int;
                                    return .none;
                                },
                                else => {},
                            }
                        }
                        slot.* = try self.evalBinaryOp(slot.*, aa.op, rhs);
                        return .none;
                    }
                } else if (aa.target.* == .attribute) {
                    const att = &aa.target.attribute;
                    const obj = try self.evalExpr(att.value, env);
                    if (obj == .instance) {
                        const ins = obj.instance;
                        var slot_ptr: ?*Value = null;
                        if (att.cached_slot < ins.inline_count) {
                            const s = &ins.inline_slots[att.cached_slot];
                            if (s.name.ptr == att.attr.ptr or std.mem.eql(u8, s.name, att.attr)) {
                                slot_ptr = &s.val;
                            }
                        }
                        if (slot_ptr == null) {
                            var i: u8 = 0;
                            while (i < ins.inline_count) : (i += 1) {
                                if (ins.inline_slots[i].name.ptr == att.attr.ptr or std.mem.eql(u8, ins.inline_slots[i].name, att.attr)) {
                                    att.cached_slot = i;
                                    slot_ptr = &ins.inline_slots[i].val;
                                    break;
                                }
                            }
                        }
                        if (slot_ptr) |slot| {
                            const rhs = try self.evalExpr(aa.value, env);
                            slot.* = try self.evalBinaryOp(slot.*, aa.op, rhs);
                            return .none;
                        }
                    }
                    const rhs = try self.evalExpr(aa.value, env);
                    const cur = try self.evalAttribute(obj, att.attr);
                    const updated = try self.evalBinaryOp(cur, aa.op, rhs);
                    if (obj == .instance) {
                        try obj.instance.setAttr(self.allocator, att.attr, updated);
                    } else if (obj == .module) {
                        try obj.module.attributes.put(att.attr, updated);
                    } else return error.AttributeError;
                    return .none;
                }
                const rhs = try self.evalExpr(aa.value, env);
                const cur = try self.evalExpr(aa.target, env);
                const updated = try self.evalBinaryOp(cur, aa.op, rhs);
                try self.assignTarget(aa.target, updated, env);
                return .none;
            },
            .if_stmt => |i| {
                const cond_val = try self.evalExpr(i.condition, env);
                if (self.valueIsTruthy(cond_val)) {
                    return self.evalSuite(i.then_branch, env);
                }
                for (i.elif_branches) |branch| {
                    const elif_cond = try self.evalExpr(branch.condition, env);
                    if (self.valueIsTruthy(elif_cond)) {
                        return self.evalSuite(branch.body, env);
                    }
                }
                if (i.else_branch) |eb| {
                    return self.evalSuite(eb, env);
                }
                return .none;
            },
            .while_stmt => |w| {
                if (w.body.len > 0) {
                    if (self.tryRunCompiledLoop(@intFromPtr(w.body.ptr), stmt, env)) |compiled_res| {
                        _ = try compiled_res;
                        return .none;
                    }
                }
                var broke = false;
                while (true) {
                    value_mod.gcMaybeCollect();
                    const cond = try self.evalExpr(w.condition, env);
                    if (!self.valueIsTruthy(cond)) break;

                    const res = try self.evalSuite(w.body, env);
                    switch (res) {
                        .break_flow => {
                            broke = true;
                            break;
                        },
                        .continue_flow => continue,
                        .return_flow => return res,
                        else => {},
                    }
                }
                if (!broke and w.else_branch != null) {
                    return self.evalSuite(w.else_branch.?, env);
                }
                return .none;
            },
            .for_stmt => |f| {
                if (f.body.len > 0) {
                    if (self.tryRunCompiledLoop(@intFromPtr(f.body.ptr), stmt, env)) |compiled_res| {
                        _ = try compiled_res;
                        return .none;
                    }
                }
                const iter_val = try self.evalExpr(f.iter, env);
                var broke = false;

                switch (iter_val) {
                    .range => |r| {
                        const len = r.length();
                        const target_ident: ?[]const u8 = if (f.target.* == .identifier) f.target.identifier.name else null;
                        var cached_slot: ?*Value = if (target_ident) |ti| env.getSlotPtr(ti) else null;
                        if (cached_slot == null and target_ident != null) {
                            try env.set(target_ident.?, Value.makeInt(0));
                            cached_slot = env.getSlotPtr(target_ident.?);
                        }
                        var idx: usize = 0;
                        while (idx < len) : (idx += 1) {
                            const val_int = r.start + @as(i64, @intCast(idx)) * r.step;
                            if (cached_slot) |slot| {
                                slot.* = Value.makeInt(val_int);
                            } else {
                                try self.assignTarget(f.target, Value.makeInt(val_int), env);
                            }
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .list => |l| {
                        var idx: usize = 0;
                        while (idx < l.len) : (idx += 1) {
                            try self.assignTarget(f.target, l.get(idx), env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .tuple => |t| {
                        for (t.items) |it| {
                            try self.assignTarget(f.target, it, env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .set => |s| {
                        for (s.entries.items) |e| {
                            if (!e.occupied) continue;
                            try self.assignTarget(f.target, e.key, env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .string => |s| {
                        var vit = std.unicode.Utf8View.initUnchecked(s.bytes).iterator();
                        while (vit.nextCodepointSlice()) |cp| {
                            try self.assignTarget(f.target, try Value.makeString(self.allocator, cp), env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .bytes => |by| {
                        for (by.bytes) |byte| {
                            try self.assignTarget(f.target, Value.makeInt(byte), env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .dict => |d| {
                        for (d.entries.items) |entry| {
                            if (!entry.occupied) continue;
                            try self.assignTarget(f.target, entry.key, env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .generator => |g| {
                        while (g.next()) |it| {
                            try self.assignTarget(f.target, it, env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .iterator => |it| {
                        while (it.next(self.allocator)) |item| {
                            try self.assignTarget(f.target, item, env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .file => |fl| {
                        while (true) {
                            const line = fl.readline() catch break;
                            if (line.len == 0) break;
                            try self.assignTarget(f.target, try Value.makeString(self.allocator, line), env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    .instance => {
                        const list_val = (try builtins_mod.builtinList(self.allocator, self, &.{iter_val}, &.{})).list;
                        var idx: usize = 0;
                        while (idx < list_val.len) : (idx += 1) {
                            try self.assignTarget(f.target, list_val.get(idx), env);
                            const res = try self.evalSuite(f.body, env);
                            switch (res) {
                                .break_flow => {
                                    broke = true;
                                    break;
                                },
                                .continue_flow => continue,
                                .return_flow => return res,
                                else => {},
                            }
                        }
                    },
                    else => return error.TypeError,
                }

                if (!broke and f.else_branch != null) {
                    return self.evalSuite(f.else_branch.?, env);
                }
                return .none;
            },
            .def_stmt => |d| {
                var pos_names: std.ArrayList([]const u8) = .empty;
                var pos_defaults: std.ArrayList(Value) = .empty;
                var kwonly_names_list: std.ArrayList([]const u8) = .empty;
                var kwonly_defaults_list: std.ArrayList(?Value) = .empty;
                var vararg: ?[]const u8 = null;
                var kwarg: ?[]const u8 = null;

                for (d.params) |p| {
                    if (p.is_vararg) {
                        vararg = p.name;
                    } else if (p.is_kwarg) {
                        kwarg = p.name;
                    } else if (p.is_kwonly) {
                        try kwonly_names_list.append(self.allocator, p.name);
                        const dv: ?Value = if (p.default) |def_e| try self.evalExpr(def_e, env) else null;
                        try kwonly_defaults_list.append(self.allocator, dv);
                    } else {
                        try pos_names.append(self.allocator, p.name);
                        const dv = if (p.default) |def_e| try self.evalExpr(def_e, env) else Value.none;
                        try pos_defaults.append(self.allocator, dv);
                    }
                }

                const p_names = try pos_names.toOwnedSlice(self.allocator);
                const defaults = try pos_defaults.toOwnedSlice(self.allocator);
                const kwonly_names = try kwonly_names_list.toOwnedSlice(self.allocator);
                const kwonly_defaults = try kwonly_defaults_list.toOwnedSlice(self.allocator);

                env.markEscaped();
                if (env != self.global_env) try self.escaped_envs.append(self.allocator, env);

                const is_gen = hasYield(d.body);
                const fn_obj = try self.allocator.create(PyFunction);
                fn_obj.* = .{
                    .name = d.name,
                    .param_names = p_names,
                    .kwonly_names = kwonly_names,
                    .kwonly_defaults = kwonly_defaults,
                    .defaults = defaults,
                    .vararg = vararg,
                    .kwarg = kwarg,
                    .body_opaque = @ptrCast(d.body.ptr),
                    .body_len = d.body.len,
                    .closure_env = @ptrCast(env),
                    .chunk = null,
                    .is_generator = is_gen,
                    .is_async = d.is_async,
                };

                if (vararg == null and kwarg == null and kwonly_names.len == 0 and !is_gen and !d.is_async) {
                    const chunk_ptr = try self.allocator.create(Chunk);
                    chunk_ptr.* = Chunk.init(self.allocator);
                    var comp = Compiler.initFunction(self.allocator, chunk_ptr);

                    var compile_ok = true;
                    for (p_names) |pn| {
                        _ = comp.addLocal(pn) catch {
                            compile_ok = false;
                            break;
                        };
                    }

                    if (compile_ok) {
                        if (comp.compileSuite(d.body)) |_| {
                            _ = comp.emit(.op_none, 0) catch {};
                            _ = comp.emit(.op_return, 0) catch {};
                            comp.chunk.num_locals = comp.local_count;
                            fn_obj.chunk = @ptrCast(chunk_ptr);
                            try self.alloc_chunks.append(self.allocator, chunk_ptr);
                        } else |_| {
                            chunk_ptr.deinit();
                            self.allocator.destroy(chunk_ptr);
                            fn_obj.chunk = null;
                        }
                    } else {
                        chunk_ptr.deinit();
                        self.allocator.destroy(chunk_ptr);
                        fn_obj.chunk = null;
                    }
                }

                var fn_val = Value{ .function = fn_obj };
                if (d.decorators.len > 0) {
                    var i: usize = d.decorators.len;
                    while (i > 0) {
                        i -= 1;
                        const dec_fn = try self.evalExpr(d.decorators[i], env);
                        const wrap_args = [_]Value{fn_val};
                        fn_val = try self.callValue(dec_fn, &wrap_args, &.{});
                    }
                }
                try env.set(d.name, fn_val);
                return .none;
            },
            .class_stmt => |c| {
                var base_classes: std.ArrayList(*PyClass) = .empty;
                for (c.bases) |base_expr| {
                    const base_val = try self.evalExpr(base_expr, env);
                    if (base_val == .class) {
                        try base_classes.append(self.allocator, base_val.class);
                    }
                }

                const cls = try PyClass.init(self.allocator, c.name, try base_classes.toOwnedSlice(self.allocator));
                try self.classes.append(self.allocator, cls);
                const class_env = try Environment.init(self.allocator, env);
                _ = try self.evalSuite(c.body, class_env);

                var i: u8 = 0;
                while (i < class_env.fast_count) : (i += 1) {
                    try cls.attributes.put(class_env.fast_slots[i].name, class_env.fast_slots[i].val);
                }
                if (class_env.bindings) |*b| {
                    var it = b.iterator();
                    while (it.next()) |entry| {
                        try cls.attributes.put(entry.key_ptr.*, entry.value_ptr.*);
                    }
                }

                var cls_val = Value{ .class = cls };
                if (c.decorators.len > 0) {
                    var di: usize = c.decorators.len;
                    while (di > 0) {
                        di -= 1;
                        const dec_fn = try self.evalExpr(c.decorators[di], env);
                        cls_val = try self.callValue(dec_fn, &.{cls_val}, &.{});
                    }
                }
                try env.set(c.name, cls_val);
                return .none;
            },
            .return_stmt => |r| {
                self.return_value = if (r) |ret_expr| try self.evalExpr(ret_expr, env) else Value.none;
                return .return_flow;
            },
            .break_stmt => return .break_flow,
            .continue_stmt => return .continue_flow,
            .pass_stmt => return .none,
            .raise_stmt => |r| {
                if (r) |re| {
                    const val = try self.evalExpr(re, env);
                    self.current_exception_val = val;
                    if (val == .exception) {
                        self.last_error_msg = val.exception.message;
                        return error.PythonException;
                    }
                    const s = try val.str(self.allocator);
                    self.last_error_msg = s;
                    return error.PythonException;
                }
                if (self.current_exception) |ce| return ce;
                return error.RuntimeError;
            },
            .try_stmt => |t| {
                var exc_raised = false;
                var exc_err: anyerror = error.RuntimeError;
                const prev_exc = self.current_exception;
                const prev_exc_val = self.current_exception_val;
                const try_res = self.evalSuite(t.body, env) catch |err| blk: {
                    exc_raised = true;
                    exc_err = err;
                    self.current_exception = err;
                    break :blk Value.none;
                };

                var result: Value = try_res;
                var final_err: ?anyerror = null;

                if (exc_raised) {
                    var handled = false;
                    for (t.handlers) |h| {
                        const matches = if (h.exc_type) |et| self.exceptionMatchesType(exc_err, et, env) else true;
                        if (matches) {
                            if (h.name) |name| {
                                const bound_exc = if (self.current_exception_val == .exception)
                                    self.current_exception_val
                                else
                                    try Value.makeString(self.allocator, self.last_error_msg orelse @errorName(exc_err));
                                try env.set(name, bound_exc);
                            }
                            result = self.evalSuite(h.body, env) catch |herr| {
                                final_err = herr;
                                handled = true;
                                break;
                            };
                            handled = true;
                            break;
                        }
                    }
                    if (!handled) final_err = exc_err;
                } else {
                    if (t.else_branch) |eb| {
                        result = self.evalSuite(eb, env) catch |eerr| {
                            final_err = eerr;
                            return if (t.finally_branch != null) blk: {
                                _ = try self.evalSuite(t.finally_branch.?, env);
                                break :blk eerr;
                            } else eerr;
                        };
                    }
                }

                if (t.finally_branch) |fb| {
                    _ = try self.evalSuite(fb, env);
                }
                self.current_exception = prev_exc;
                if (!exc_raised or final_err == null) self.current_exception_val = prev_exc_val;
                if (final_err) |fe| return fe;
                return result;
            },
            .import_stmt => |im| {
                if (self.modules.get(im.module_name)) |mod_val| {
                    if (im.as_name) |as_n| {
                        try env.set(as_n, mod_val);
                    } else {
                        if (std.mem.indexOfScalar(u8, im.module_name, '.')) |dot_idx| {
                            const root_name = im.module_name[0..dot_idx];
                            if (self.modules.get(root_name)) |root_mod| {
                                try env.set(root_name, root_mod);
                            } else {
                                try env.set(im.module_name, mod_val);
                            }
                        } else {
                            try env.set(im.module_name, mod_val);
                        }
                    }
                    return .none;
                }

                var sp_buf1: [256]u8 = undefined;
                var sp_buf2: [256]u8 = undefined;
                var sp_buf3: [256]u8 = undefined;
                const search_paths = [_][]const u8{
                    std.fmt.bufPrint(&sp_buf1, "./{s}.so", .{im.module_name}) catch "",
                    std.fmt.bufPrint(&sp_buf2, "{s}.so", .{im.module_name}) catch "",
                    std.fmt.bufPrint(&sp_buf3, "/tmp/{s}.so", .{im.module_name}) catch "",
                };
                for (search_paths) |sp| {
                    if (sp.len == 0) continue;
                    if (capi.loadCExtensionModule(self.allocator, im.module_name, sp)) |c_mod| {
                        const mod_val = Value{ .module = c_mod };
                        try self.modules.put(im.module_name, mod_val);
                        if (im.as_name) |as_n| {
                            try env.set(as_n, mod_val);
                        } else {
                            try env.set(im.module_name, mod_val);
                        }
                        return .none;
                    } else |_| {}
                }

                return error.ImportError;
            },
            .import_from_stmt => |ifm| {
                if (self.modules.get(ifm.module_name) == null) {
                    var ifm_buf1: [256]u8 = undefined;
                    var ifm_buf2: [256]u8 = undefined;
                    var ifm_buf3: [256]u8 = undefined;
                    const search_paths = [_][]const u8{
                        std.fmt.bufPrint(&ifm_buf1, "./{s}.so", .{ifm.module_name}) catch "",
                        std.fmt.bufPrint(&ifm_buf2, "{s}.so", .{ifm.module_name}) catch "",
                        std.fmt.bufPrint(&ifm_buf3, "/tmp/{s}.so", .{ifm.module_name}) catch "",
                    };
                    for (search_paths) |sp| {
                        if (sp.len == 0) continue;
                        if (capi.loadCExtensionModule(self.allocator, ifm.module_name, sp)) |c_mod| {
                            const mod_val = Value{ .module = c_mod };
                            try self.modules.put(ifm.module_name, mod_val);
                            break;
                        } else |_| {}
                    }
                }
                if (self.modules.get(ifm.module_name)) |mod_val| {
                    if (mod_val == .module) {
                        for (ifm.names, 0..) |n, idx| {
                            if (std.mem.eql(u8, n, "*")) {
                                var mit = mod_val.module.attributes.iterator();
                                while (mit.next()) |en| {
                                    if (!std.mem.startsWith(u8, en.key_ptr.*, "_")) {
                                        try env.set(en.key_ptr.*, en.value_ptr.*);
                                    }
                                }
                                continue;
                            }
                            const as_n = ifm.as_names[idx] orelse n;
                            if (mod_val.module.attributes.get(n)) |attr_val| {
                                try env.set(as_n, attr_val);
                            } else {
                                return error.ImportError;
                            }
                        }
                    }
                    return .none;
                }
                return error.ImportError;
            },
            .global_stmt => |names| {
                for (names) |n| try env.markGlobal(n);
                return .none;
            },
            .nonlocal_stmt => |names| {
                for (names) |n| try env.markNonlocal(n);
                return .none;
            },
            .del_stmt => |targets| {
                for (targets) |t| {
                    switch (t.*) {
                        .identifier => |id| {
                            if (!env.removeLocalOrGlobal(id.name)) return error.NameError;
                        },
                        .subscript => |sub| {
                            const obj = try self.evalExpr(sub.value, env);
                            if (sub.slice.is_index and sub.slice.lower != null) {
                                const k = try self.evalExpr(sub.slice.lower.?, env);
                                try self.deleteSubscriptValue(obj, k);
                            } else {
                                try self.assignSliceValues(
                                    obj,
                                    if (sub.slice.lower) |le| try self.evalExpr(le, env) else Value.none,
                                    if (sub.slice.upper) |ue| try self.evalExpr(ue, env) else Value.none,
                                    if (sub.slice.step) |se| try self.evalExpr(se, env) else Value.none,
                                    Value{ .list = try PyList.init(self.allocator) },
                                );
                            }
                        },
                        .attribute => |att| {
                            const obj = try self.evalExpr(att.value, env);
                            try delattrRuntimeHook(self, obj, att.attr);
                        },
                        else => return error.TypeError,
                    }
                }
                return .none;
            },
            .match_stmt => |ms| {
                const subj = try self.evalExpr(ms.subject, env);
                for (ms.cases) |mc| {
                    if (try self.matchPattern(mc.pattern, subj, env)) {
                        if (mc.guard) |g| {
                            const gv = try self.evalExpr(g, env);
                            if (!self.valueIsTruthy(gv)) continue;
                        }
                        return self.evalSuite(mc.body, env);
                    }
                }
                return .none;
            },
            .assert_stmt => |a| {
                const cond = try self.evalExpr(a.condition, env);
                if (!self.valueIsTruthy(cond)) {
                    if (a.message) |msg_expr| {
                        const msg = try self.evalExpr(msg_expr, env);
                        const s = try msg.str(self.allocator);
                        self.last_error_msg = s;
                    } else {
                        self.last_error_msg = "AssertionError";
                    }
                    return error.AssertionError;
                }
                return .none;
            },
            .with_stmt => |w| {
                const ctx_val = try self.evalExpr(w.context_expr, env);
                var enter_res: Value = ctx_val;
                if (self.evalAttribute(ctx_val, "__enter__")) |enter_fn| {
                    enter_res = try self.callValue(enter_fn, &.{}, &.{});
                } else |_| {}

                if (w.optional_vars) |target| {
                    try self.assignTarget(target, enter_res, env);
                }

                var exc_caught: ?anyerror = null;
                const body_res = self.evalSuite(w.body, env) catch |err| blk: {
                    exc_caught = err;
                    break :blk Value.none;
                };

                if (self.evalAttribute(ctx_val, "__exit__")) |exit_fn| {
                    const none_val = Value.makeNone();
                    const exit_args = [_]Value{ none_val, none_val, none_val };
                    _ = self.callValue(exit_fn, &exit_args, &.{}) catch {};
                } else |_| {}

                if (exc_caught) |err| return err;
                return body_res;
            },
        }
    }

    fn assignNonlocal(env: *Environment, name: []const u8, val: Value) !bool {
        var cur = env.parent;
        while (cur) |e| {
            if (e.globals != null and e == e.globals.?) break;
            if (e.getSlotPtr(name)) |sp| {
                sp.* = val;
                return true;
            }
            if (e.bindings) |*b| {
                if (b.getPtr(name)) |bp| {
                    bp.* = val;
                    return true;
                }
            }
            cur = e.parent;
        }
        return false;
    }

    fn assignTarget(self: *Interpreter, target: *Expr, val: Value, env: *Environment) anyerror!void {
        switch (target.*) {
            .identifier => |*id| {
                if (env.global_vars) |*gv| {
                    if (gv.contains(id.name)) {
                        if (env.globals) |g| {
                            try g.set(id.name, val);
                            return;
                        }
                    }
                }
                if (env.nonlocal_vars) |*nv| {
                    if (nv.contains(id.name)) {
                        if (try assignNonlocal(env, id.name, val)) return;
                    }
                }
                if (id.slot_idx < env.fast_count) {
                    const slot = &env.fast_slots[id.slot_idx];
                    if (slot.name.ptr == id.name.ptr or std.mem.eql(u8, slot.name, id.name)) {
                        if (val == .string) val.string.markShared();
                        slot.val = val;
                        return;
                    }
                }
                var i: u8 = 0;
                while (i < env.fast_count) : (i += 1) {
                    if (id.name.ptr == env.fast_slots[i].name.ptr or std.mem.eql(u8, env.fast_slots[i].name, id.name)) {
                        id.slot_idx = i;
                        if (val == .string) val.string.markShared();
                        env.fast_slots[i].val = val;
                        return;
                    }
                }
                try env.set(id.name, val);
            },
            .attribute => |*att| {
                const obj = try self.evalExpr(att.value, env);
                if (obj == .instance) {
                    const ins = obj.instance;
                    if (ins.class.lookup(att.attr)) |desc_v| {
                        if (desc_v == .descriptor and desc_v.descriptor.kind == .property) {
                            if (desc_v.descriptor.setter == .none) return error.AttributeError;
                            _ = try self.callValue(desc_v.descriptor.setter, &.{ obj, val }, &.{});
                            return;
                        }
                    }
                    if (att.cached_slot < ins.inline_count) {
                        const s = &ins.inline_slots[att.cached_slot];
                        if (s.name.ptr == att.attr.ptr or std.mem.eql(u8, s.name, att.attr)) {
                            if (val == .string) val.string.markShared();
                            s.val = val;
                            return;
                        }
                    }
                    var i: u8 = 0;
                    while (i < ins.inline_count) : (i += 1) {
                        if (ins.inline_slots[i].name.ptr == att.attr.ptr or std.mem.eql(u8, ins.inline_slots[i].name, att.attr)) {
                            att.cached_slot = i;
                            if (val == .string) val.string.markShared();
                            ins.inline_slots[i].val = val;
                            return;
                        }
                    }
                    try ins.setAttr(self.allocator, att.attr, val);
                } else if (obj == .module) {
                    try obj.module.attributes.put(att.attr, val);
                } else if (obj == .class) {
                    try obj.class.attributes.put(att.attr, val);
                } else if (obj == .c_func) {
                    if (std.mem.eql(u8, att.attr, "restype")) {
                        if (val == .c_type) obj.c_func.restype = val.c_type;
                    } else if (std.mem.eql(u8, att.attr, "argtypes")) {
                        if (val == .list) {
                            obj.c_func.argtypes.clearRetainingCapacity();
                            for (0..val.list.len) |li| {
                                const it = val.list.get(li);
                                if (it == .c_type) try obj.c_func.argtypes.append(self.allocator, it.c_type);
                            }
                        }
                    }
                } else {
                    return error.AttributeError;
                }
            },
            .subscript => |sub| {
                const obj = try self.evalExpr(sub.value, env);
                if (sub.slice.is_index and sub.slice.lower != null) {
                    const key_val = try self.evalExpr(sub.slice.lower.?, env);
                    try self.assignSubscriptValue(obj, key_val, val);
                } else {
                    const lo = if (sub.slice.lower) |le| try self.evalExpr(le, env) else Value.none;
                    const hi = if (sub.slice.upper) |ue| try self.evalExpr(ue, env) else Value.none;
                    const st = if (sub.slice.step) |se| try self.evalExpr(se, env) else Value.none;
                    try self.assignSliceValues(obj, lo, hi, st, val);
                }
            },
            .tuple_expr, .list_expr => |targets| {
                const items_list = (try builtins_mod.builtinList(self.allocator, self, &.{val}, &.{})).list;
                var star_idx: ?usize = null;
                for (targets, 0..) |t, ti| {
                    if (t.* == .starred) {
                        if (star_idx != null) return error.SyntaxError;
                        star_idx = ti;
                    }
                }
                if (star_idx) |si| {
                    if (items_list.len + 1 < targets.len) return error.ValueError;
                    for (0..si) |ti| {
                        try self.assignTarget(targets[ti], items_list.get(ti), env);
                    }
                    const star_len = items_list.len - (targets.len - 1);
                    const star_l = try PyList.init(self.allocator);
                    for (si .. si + star_len) |idx| {
                        try star_l.append(self.allocator, items_list.get(idx));
                    }
                    try self.assignTarget(targets[si].starred, Value{ .list = star_l }, env);
                    for (si + 1..targets.len) |ti| {
                        try self.assignTarget(targets[ti], items_list.get(ti - 1 + star_len), env);
                    }
                } else {
                    if (items_list.len != targets.len) return error.ValueError;
                    for (targets, 0..) |t, idx| {
                        try self.assignTarget(t, items_list.get(idx), env);
                    }
                }
            },
            else => return error.InvalidAssignmentTarget,
        }
    }

    fn evalCompClauses(
        self: *Interpreter,
        clauses: []const ast_mod.CompClause,
        clause_idx: usize,
        env: *Environment,
        kind: enum { list, set, dict },
        elt_expr: *Expr,
        key_expr: ?*Expr,
        out_list: ?*PyList,
        out_set: ?*PySet,
        out_dict: ?*PyDict,
    ) anyerror!void {
        if (clause_idx >= clauses.len) {
            switch (kind) {
                .list => try out_list.?.append(self.allocator, try self.evalExpr(elt_expr, env)),
                .set => try out_set.?.add(self.allocator, try self.evalExpr(elt_expr, env)),
                .dict => {
                    const kv = try self.evalExpr(key_expr.?, env);
                    const vv = try self.evalExpr(elt_expr, env);
                    try out_dict.?.put(self.allocator, kv, vv);
                },
            }
            return;
        }
        const cl = clauses[clause_idx];
        const iter_val = try self.evalExpr(cl.iter, env);
        const seq = (try builtins_mod.builtinList(self.allocator, self, &.{iter_val}, &.{})).list;
        for (0..seq.len) |i| {
            try self.assignTarget(cl.target, seq.get(i), env);
            var pass = true;
            for (cl.conditions) |cond| {
                const cv = try self.evalExpr(cond, env);
                if (!self.valueIsTruthy(cv)) {
                    pass = false;
                    break;
                }
            }
            if (pass) {
                try self.evalCompClauses(clauses, clause_idx + 1, env, kind, elt_expr, key_expr, out_list, out_set, out_dict);
            }
        }
    }

    fn buildCallableFromParams(self: *Interpreter, name: []const u8, params: []const Param, body: []const Stmt, env: *Environment, compile_chunk: bool) anyerror!*PyFunction {
        var pos_names: std.ArrayList([]const u8) = .empty;
        var pos_defaults: std.ArrayList(Value) = .empty;
        var kwonly_names_list: std.ArrayList([]const u8) = .empty;
        var kwonly_defaults_list: std.ArrayList(?Value) = .empty;
        var vararg: ?[]const u8 = null;
        var kwarg: ?[]const u8 = null;

        for (params) |p| {
            if (p.is_vararg) {
                vararg = p.name;
            } else if (p.is_kwarg) {
                kwarg = p.name;
            } else if (p.is_kwonly) {
                try kwonly_names_list.append(self.allocator, p.name);
                const dv: ?Value = if (p.default) |de| try self.evalExpr(de, env) else null;
                try kwonly_defaults_list.append(self.allocator, dv);
            } else {
                try pos_names.append(self.allocator, p.name);
                const dv = if (p.default) |de| try self.evalExpr(de, env) else Value.none;
                try pos_defaults.append(self.allocator, dv);
            }
        }

        const p_names = try pos_names.toOwnedSlice(self.allocator);
        const defaults = try pos_defaults.toOwnedSlice(self.allocator);
        const kwonly_names = try kwonly_names_list.toOwnedSlice(self.allocator);
        const kwonly_defaults = try kwonly_defaults_list.toOwnedSlice(self.allocator);

        env.markEscaped();
        if (env != self.global_env) try self.escaped_envs.append(self.allocator, env);

        const fn_obj = try self.allocator.create(PyFunction);
        fn_obj.* = .{
            .name = name,
            .param_names = p_names,
            .kwonly_names = kwonly_names,
            .kwonly_defaults = kwonly_defaults,
            .defaults = defaults,
            .vararg = vararg,
            .kwarg = kwarg,
            .body_opaque = @ptrCast(body.ptr),
            .body_len = body.len,
            .closure_env = @ptrCast(env),
            .chunk = null,
        };

        if (compile_chunk and vararg == null and kwarg == null and kwonly_names.len == 0) {
            const chunk_ptr = try self.allocator.create(Chunk);
            chunk_ptr.* = Chunk.init(self.allocator);
            var comp = Compiler.initFunction(self.allocator, chunk_ptr);
            var ok = true;
            for (p_names) |pn| {
                _ = comp.addLocal(pn) catch {
                    ok = false;
                    break;
                };
            }
            if (ok) {
                if (comp.compileSuite(body)) |_| {
                    _ = comp.emit(.op_none, 0) catch {};
                    _ = comp.emit(.op_return, 0) catch {};
                    comp.chunk.num_locals = comp.local_count;
                    fn_obj.chunk = @ptrCast(chunk_ptr);
                    try self.alloc_chunks.append(self.allocator, chunk_ptr);
                } else |_| {
                    chunk_ptr.deinit();
                    self.allocator.destroy(chunk_ptr);
                }
            } else {
                chunk_ptr.deinit();
                self.allocator.destroy(chunk_ptr);
            }
        }
        return fn_obj;
    }

    pub fn evalExpr(self: *Interpreter, expr: *Expr, env: *Environment) anyerror!Value {
        switch (expr.*) {
            .literal => |l| return l,
            .identifier => |*id| {
                if (env.global_vars) |*gv| {
                    if (gv.contains(id.name)) {
                        if (env.globals) |g| {
                            if (g.get(id.name)) |gv_val| return gv_val;
                            self.last_error_msg = std.fmt.allocPrint(self.allocator, "name '{s}' is not defined", .{id.name}) catch null;
                            return error.NameError;
                        }
                    }
                }
                if (id.slot_idx < env.fast_count) {
                    const slot = &env.fast_slots[id.slot_idx];
                    if (slot.name.ptr == id.name.ptr or std.mem.eql(u8, slot.name, id.name)) {
                        return slot.val;
                    }
                }
                if (id.cached_val) |cv| {
                    return cv;
                }
                var i: u8 = 0;
                while (i < env.fast_count) : (i += 1) {
                    if (id.name.ptr == env.fast_slots[i].name.ptr or std.mem.eql(u8, env.fast_slots[i].name, id.name)) {
                        id.slot_idx = i;
                        return env.fast_slots[i].val;
                    }
                }
                if (env.get(id.name)) |v| {
                    if (self.builtins_env.get(id.name) != null and env.globals != null and env == env.globals.?) {
                        if (env.getSlotPtr(id.name) == null) id.cached_val = v;
                    }
                    return v;
                }
                self.last_error_msg = std.fmt.allocPrint(self.allocator, "name '{s}' is not defined", .{id.name}) catch null;
                return error.NameError;
            },
            .binary => |b| {
                const left = try self.evalExpr(b.left, env);
                const right = try self.evalExpr(b.right, env);
                if (@as(std.meta.Tag(Value), left) == .int and @as(std.meta.Tag(Value), right) == .int) {
                    switch (b.op) {
                        .add => {
                            const r = @addWithOverflow(left.int, right.int);
                            if (r[1] == 0) return Value.makeInt(r[0]);
                            return value_mod.bigAdd(self.allocator, left, right);
                        },
                        .sub => {
                            const r = @subWithOverflow(left.int, right.int);
                            if (r[1] == 0) return Value.makeInt(r[0]);
                            return value_mod.bigSub(self.allocator, left, right);
                        },
                        .mul => {
                            const r = @mulWithOverflow(left.int, right.int);
                            if (r[1] == 0) return Value.makeInt(r[0]);
                            return value_mod.bigMul(self.allocator, left, right);
                        },
                        .floor_div => {
                            if (right.int == 0) return error.ZeroDivisionError;
                            if (left.int == std.math.minInt(i64) and right.int == -1) return value_mod.bigNeg(self.allocator, left);
                            return Value.makeInt(@divFloor(left.int, right.int));
                        },
                        .mod => {
                            if (right.int == 0) return error.ZeroDivisionError;
                            return Value.makeInt(@mod(left.int, right.int));
                        },
                        .bit_and => return Value.makeInt(left.int & right.int),
                        .bit_or => return Value.makeInt(left.int | right.int),
                        .bit_xor => return Value.makeInt(left.int ^ right.int),
                        .pow => {
                            if (right.int >= 0) return value_mod.bigPowInt(self.allocator, left, right);
                            if (left.int == 0) return error.ZeroDivisionError;
                            return Value.makeFloat(std.math.pow(f64, @as(f64, @floatFromInt(left.int)), @as(f64, @floatFromInt(right.int))));
                        },
                        .lshift => {
                            if (right.int < 0) return error.ValueError;
                            return value_mod.bigBitOp(self.allocator, left, right, .lshift);
                        },
                        .rshift => {
                            if (right.int < 0) return error.ValueError;
                            if (right.int >= 63) return Value.makeInt(if (left.int < 0) -1 else 0);
                            return Value.makeInt(left.int >> @intCast(right.int));
                        },
                        .div => {
                            if (right.int == 0) return error.ZeroDivisionError;
                            return Value.makeFloat(@as(f64, @floatFromInt(left.int)) / @as(f64, @floatFromInt(right.int)));
                        },
                    }
                }
                return self.evalBinaryOp(left, b.op, right);
            },
            .unary => |u| {
                const val = try self.evalExpr(u.expr, env);
                return self.evalUnaryOp(u.op, val);
            },
            .compare => |cmp| {
                var left = try self.evalExpr(cmp.left, env);
                for (cmp.ops, 0..) |op, idx| {
                    const right = try self.evalExpr(cmp.rights[idx], env);
                    if (!self.evalCompareOp(left, op, right)) return Value.makeBool(false);
                    left = right;
                }
                return Value.makeBool(true);
            },
            .bool_op => |bo| {
                if (bo.op == .op_and) {
                    var last: Value = Value.makeBool(true);
                    for (bo.values) |v_expr| {
                        last = try self.evalExpr(v_expr, env);
                        if (!self.valueIsTruthy(last)) return last;
                    }
                    return last;
                } else {
                    var last: Value = Value.makeBool(false);
                    for (bo.values) |v_expr| {
                        last = try self.evalExpr(v_expr, env);
                        if (self.valueIsTruthy(last)) return last;
                    }
                    return last;
                }
            },
            .call => |c| {
                const has_stars = blk: {
                    for (c.arg_stars) |s| if (s) break :blk true;
                    for (c.kwargs) |kw| if (kw.name == null) break :blk true;
                    break :blk false;
                };

                if (!has_stars and c.callee.* == .attribute) {
                    const att = &c.callee.attribute;
                    const obj = try self.evalExpr(att.value, env);

                    if (obj == .list and std.mem.eql(u8, att.attr, "append") and c.args.len == 1 and c.kwargs.len == 0) {
                        const item = try self.evalExpr(c.args[0], env);
                        try obj.list.append(self.allocator, item);
                        return .none;
                    }
                    if (obj == .set and std.mem.eql(u8, att.attr, "add") and c.args.len == 1 and c.kwargs.len == 0) {
                        const item = try self.evalExpr(c.args[0], env);
                        try obj.set.add(self.allocator, item);
                        return .none;
                    }
                    if (obj == .dict and std.mem.eql(u8, att.attr, "get") and (c.args.len == 1 or c.args.len == 2) and c.kwargs.len == 0) {
                        const k = try self.evalExpr(c.args[0], env);
                        const def_val = if (c.args.len == 2) try self.evalExpr(c.args[1], env) else Value.none;
                        return obj.dict.get(k) orelse def_val;
                    }

                    if (obj == .instance) {
                        const ins = obj.instance;
                        var method_opt: ?Value = null;
                        if (att.cached_class != null and att.cached_class.? == @as(*anyopaque, @ptrCast(ins.class))) {
                            method_opt = att.cached_method;
                        } else {
                            if (ins.class.lookup(att.attr)) |m| {
                                if (m == .function) {
                                    att.cached_class = @ptrCast(ins.class);
                                    att.cached_method = m;
                                    method_opt = m;
                                }
                            }
                        }

                        if (method_opt) |method| {
                            if (c.args.len < 7 and c.kwargs.len == 0) {
                                var m_args: [8]Value = undefined;
                                m_args[0] = obj;
                                for (c.args, 0..) |a, i| m_args[i + 1] = try self.evalExpr(a, env);
                                return self.callValue(method, m_args[0 .. c.args.len + 1], &[_]DictEntry{});
                            }
                        }
                    }

                    const callee = try self.evalAttribute(obj, att.attr);
                    if (c.args.len < 8 and c.kwargs.len == 0) {
                        var evaled_args: [8]Value = undefined;
                        for (c.args, 0..) |a, i| evaled_args[i] = try self.evalExpr(a, env);
                        return self.callValue(callee, evaled_args[0..c.args.len], &[_]DictEntry{});
                    }
                    var evaled_args = try self.allocator.alloc(Value, c.args.len);
                    defer self.allocator.free(evaled_args);
                    for (c.args, 0..) |a, i| evaled_args[i] = try self.evalExpr(a, env);
                    var evaled_kwargs = try self.allocator.alloc(DictEntry, c.kwargs.len);
                    defer self.allocator.free(evaled_kwargs);
                    for (c.kwargs, 0..) |kw, i| {
                        const k_val = try Value.makeString(self.allocator, kw.name.?);
                        const v_val = try self.evalExpr(kw.value, env);
                        evaled_kwargs[i] = .{ .key = k_val, .val = v_val };
                    }
                    return self.callValue(callee, evaled_args, evaled_kwargs);
                }

                const callee = try self.evalExpr(c.callee, env);
                if (!has_stars and c.args.len < 8 and c.kwargs.len == 0) {
                    var evaled_args: [8]Value = undefined;
                    for (c.args, 0..) |a, i| evaled_args[i] = try self.evalExpr(a, env);
                    return self.callValue(callee, evaled_args[0..c.args.len], &[_]DictEntry{});
                }

                var arg_buf: std.ArrayList(Value) = .empty;
                defer arg_buf.deinit(self.allocator);
                for (c.args, 0..) |a, i| {
                    const av = try self.evalExpr(a, env);
                    const is_star = i < c.arg_stars.len and c.arg_stars[i];
                    if (is_star) {
                        const unpacked = (try builtins_mod.builtinList(self.allocator, self, &.{av}, &.{})).list;
                        for (0..unpacked.len) |ui| try arg_buf.append(self.allocator, unpacked.get(ui));
                    } else {
                        try arg_buf.append(self.allocator, av);
                    }
                }

                var kw_buf: std.ArrayList(DictEntry) = .empty;
                defer kw_buf.deinit(self.allocator);
                for (c.kwargs) |kw| {
                    const vv = try self.evalExpr(kw.value, env);
                    if (kw.name) |kname| {
                        try kw_buf.append(self.allocator, .{ .key = try Value.makeString(self.allocator, kname), .val = vv });
                    } else {
                        if (vv != .dict) return error.TypeError;
                        for (vv.dict.entries.items) |de| {
                            if (de.occupied) try kw_buf.append(self.allocator, .{ .key = de.key, .val = de.val });
                        }
                    }
                }
                return self.callValue(callee, arg_buf.items, kw_buf.items);
            },
            .attribute => |*att| {
                const val = try self.evalExpr(att.value, env);
                if (val == .instance) {
                    const ins = val.instance;
                    if (att.cached_slot < ins.inline_count) {
                        const s = &ins.inline_slots[att.cached_slot];
                        if (s.name.ptr == att.attr.ptr or std.mem.eql(u8, s.name, att.attr)) {
                            return s.val;
                        }
                    }
                    var i: u8 = 0;
                    while (i < ins.inline_count) : (i += 1) {
                        if (ins.inline_slots[i].name.ptr == att.attr.ptr or std.mem.eql(u8, ins.inline_slots[i].name, att.attr)) {
                            att.cached_slot = i;
                            return ins.inline_slots[i].val;
                        }
                    }
                }
                return self.evalAttribute(val, att.attr);
            },
            .subscript => |sub| {
                const target = try self.evalExpr(sub.value, env);
                return self.evalSubscript(target, sub.slice, env);
            },
            .list_expr => |items| {
                const l = try PyList.init(self.allocator);
                for (items) |it| {
                    if (it.* == .starred) {
                        const sv = try self.evalExpr(it.starred, env);
                        const unpacked = (try builtins_mod.builtinList(self.allocator, self, &.{sv}, &.{})).list;
                        try l.extendSlice(self.allocator, unpacked);
                    } else {
                        try l.append(self.allocator, try self.evalExpr(it, env));
                    }
                }
                return Value{ .list = l };
            },
            .tuple_expr => |items| {
                var arr: std.ArrayList(Value) = .empty;
                for (items) |it| {
                    if (it.* == .starred) {
                        const sv = try self.evalExpr(it.starred, env);
                        const unpacked = (try builtins_mod.builtinList(self.allocator, self, &.{sv}, &.{})).list;
                        for (0..unpacked.len) |ui| try arr.append(self.allocator, unpacked.get(ui));
                    } else {
                        try arr.append(self.allocator, try self.evalExpr(it, env));
                    }
                }
                return Value{ .tuple = try PyTuple.create(self.allocator, try arr.toOwnedSlice(self.allocator)) };
            },
            .dict_expr => |d| {
                const dict = try PyDict.init(self.allocator);
                if (d.entries.len > 0) {
                    for (d.entries) |en| {
                        const vv = try self.evalExpr(en.value, env);
                        if (en.key) |ke| {
                            try dict.put(self.allocator, try self.evalExpr(ke, env), vv);
                        } else {
                            if (vv != .dict) return error.TypeError;
                            for (vv.dict.entries.items) |de| {
                                if (de.occupied) try dict.put(self.allocator, de.key, de.val);
                            }
                        }
                    }
                } else {
                    for (d.keys, 0..) |k_expr, i| {
                        const k = try self.evalExpr(k_expr, env);
                        const v = try self.evalExpr(d.values[i], env);
                        try dict.put(self.allocator, k, v);
                    }
                }
                return Value{ .dict = dict };
            },
            .set_expr => |items| {
                const s = try PySet.init(self.allocator);
                for (items) |it| {
                    if (it.* == .starred) {
                        const sv = try self.evalExpr(it.starred, env);
                        const unpacked = (try builtins_mod.builtinList(self.allocator, self, &.{sv}, &.{})).list;
                        for (0..unpacked.len) |ui| try s.add(self.allocator, unpacked.get(ui));
                    } else {
                        try s.add(self.allocator, try self.evalExpr(it, env));
                    }
                }
                return Value{ .set = s };
            },
            .starred => |inner| return self.evalExpr(inner, env),
            .walrus => |w| {
                const v = try self.evalExpr(w.value, env);
                try env.set(w.name, v);
                return v;
            },
            .ternary => |ter| {
                const cond = try self.evalExpr(ter.condition, env);
                if (self.valueIsTruthy(cond)) {
                    return self.evalExpr(ter.if_val, env);
                } else {
                    return self.evalExpr(ter.else_val, env);
                }
            },
            .lambda => |l| {
                const ret_stmt = try self.allocator.alloc(Stmt, 1);
                ret_stmt[0] = Stmt{ .return_stmt = l.body };
                const fn_obj = try self.buildCallableFromParams("<lambda>", l.params, ret_stmt, env, true);
                return Value{ .function = fn_obj };
            },
            .list_comp => |lc| {
                const comp_env = self.acquireEnv(env);
                defer self.releaseEnv(comp_env);
                const new_list = try PyList.init(self.allocator);
                try self.evalCompClauses(lc.clauses, 0, comp_env, .list, lc.elt, null, new_list, null, null);
                return Value{ .list = new_list };
            },
            .set_comp => |sc| {
                const comp_env = self.acquireEnv(env);
                defer self.releaseEnv(comp_env);
                const new_set = try PySet.init(self.allocator);
                try self.evalCompClauses(sc.clauses, 0, comp_env, .set, sc.elt, null, null, new_set, null);
                return Value{ .set = new_set };
            },
            .dict_comp => |dc| {
                const comp_env = self.acquireEnv(env);
                defer self.releaseEnv(comp_env);
                const new_dict = try PyDict.init(self.allocator);
                try self.evalCompClauses(dc.clauses, 0, comp_env, .dict, dc.value, dc.key, null, null, new_dict);
                return Value{ .dict = new_dict };
            },
            .gen_expr => |ge| {
                const comp_env = self.acquireEnv(env);
                defer self.releaseEnv(comp_env);
                const items_list = try PyList.init(self.allocator);
                try self.evalCompClauses(ge.clauses, 0, comp_env, .list, ge.elt, null, items_list, null, null);
                const gen = try PyGenerator.init(self.allocator, "<genexpr>");
                for (0..items_list.len) |i| try gen.items.append(self.allocator, items_list.get(i));
                return Value{ .generator = gen };
            },
            .f_string => |fs| {
                var buf: std.ArrayList(u8) = .empty;
                for (fs.parts) |p| {
                    switch (p) {
                        .literal => |lit_s| try buf.appendSlice(self.allocator, lit_s),
                        .expr => |ex| {
                            const v = try self.evalExpr(ex.node, env);
                            const spec = ex.spec orelse "";
                            const formatted = try self.formatValueWithSpec(v, spec);
                            try buf.appendSlice(self.allocator, formatted);
                        },
                    }
                }
                return Value.makeString(self.allocator, try buf.toOwnedSlice(self.allocator));
            },
            .yield_expr => |ye| {
                const val = if (ye) |e| try self.evalExpr(e, env) else Value.makeNone();
                if (self.current_yield_gen) |cg| {
                    try cg.items.append(self.allocator, val);
                }
                return val;
            },
            .yield_from_expr => |yf| {
                const src = try self.evalExpr(yf, env);
                const items = (try builtins_mod.builtinList(self.allocator, self, &.{src}, &.{})).list;
                if (self.current_yield_gen) |cg| {
                    for (0..items.len) |i| try cg.items.append(self.allocator, items.get(i));
                }
                return .none;
            },
            .await_expr => |ae| {
                const coro_val = try self.evalExpr(ae, env);
                if (coro_val == .coroutine) {
                    return coro_val.coroutine.result;
                }
                return coro_val;
            },
        }
    }

    pub fn evalUnaryOp(self: *Interpreter, op: UnaryOp, val: Value) anyerror!Value {
        switch (op) {
            .plus => {
                if (val == .int or val == .float or val == .bignum or val == .complex) return val;
                if (val == .bool) return Value.makeInt(if (val.bool) 1 else 0);
                if (val == .instance) {
                    if (val.instance.class.lookup("__pos__")) |pf| return self.callValue(pf, &.{val}, &.{});
                }
                return error.TypeError;
            },
            .minus => {
                if (val == .int) {
                    if (val.int == std.math.minInt(i64)) return value_mod.bigNeg(self.allocator, val);
                    return Value.makeInt(-val.int);
                }
                if (val == .bool) return Value.makeInt(if (val.bool) -1 else 0);
                if (val == .float) return Value.makeFloat(-val.float);
                if (val == .bignum) return value_mod.bigNeg(self.allocator, val);
                if (val == .complex) return Value{ .complex = try PyComplex.create(self.allocator, -val.complex.re, -val.complex.im) };
                if (val == .instance) {
                    if (val.instance.class.lookup("__neg__")) |nf| return self.callValue(nf, &.{val}, &.{});
                }
                return error.TypeError;
            },
            .invert => {
                if (val == .int) return Value.makeInt(~val.int);
                if (val == .bool) return Value.makeInt(if (val.bool) ~@as(i64, 1) else ~@as(i64, 0));
                if (val == .bignum) {
                    const neg_one = Value.makeInt(-1);
                    const negated = try value_mod.bigNeg(self.allocator, val);
                    return value_mod.bigAdd(self.allocator, negated, neg_one);
                }
                if (val == .instance) {
                    if (val.instance.class.lookup("__invert__")) |invf| return self.callValue(invf, &.{val}, &.{});
                }
                return error.TypeError;
            },
            .not => return Value.makeBool(!self.valueIsTruthy(val)),
        }
    }

    pub fn evalBinaryOp(self: *Interpreter, left: Value, op: BinaryOp, right: Value) anyerror!Value {
        if ((left == .int or left == .bool) and (right == .int or right == .bool)) {
            const li = left.asInt().?;
            const ri = right.asInt().?;
            switch (op) {
                .add => {
                    const r = @addWithOverflow(li, ri);
                    if (r[1] == 0) return Value.makeInt(r[0]);
                    return value_mod.bigAdd(self.allocator, Value.makeInt(li), Value.makeInt(ri));
                },
                .sub => {
                    const r = @subWithOverflow(li, ri);
                    if (r[1] == 0) return Value.makeInt(r[0]);
                    return value_mod.bigSub(self.allocator, Value.makeInt(li), Value.makeInt(ri));
                },
                .mul => {
                    const r = @mulWithOverflow(li, ri);
                    if (r[1] == 0) return Value.makeInt(r[0]);
                    return value_mod.bigMul(self.allocator, Value.makeInt(li), Value.makeInt(ri));
                },
                .floor_div => {
                    if (ri == 0) return error.ZeroDivisionError;
                    if (li == std.math.minInt(i64) and ri == -1) return value_mod.bigNeg(self.allocator, Value.makeInt(li));
                    return Value.makeInt(@divFloor(li, ri));
                },
                .mod => {
                    if (ri == 0) return error.ZeroDivisionError;
                    return Value.makeInt(@mod(li, ri));
                },
                .bit_and => return Value.makeInt(li & ri),
                .bit_or => return Value.makeInt(li | ri),
                .bit_xor => return Value.makeInt(li ^ ri),
                .lshift => {
                    if (ri < 0) return error.ValueError;
                    return value_mod.bigBitOp(self.allocator, Value.makeInt(li), Value.makeInt(ri), .lshift);
                },
                .rshift => {
                    if (ri < 0) return error.ValueError;
                    if (ri >= 63) return Value.makeInt(if (li < 0) -1 else 0);
                    return Value.makeInt(li >> @intCast(ri));
                },
                .pow => {
                    if (ri >= 0) {
                        return value_mod.bigPowInt(self.allocator, Value.makeInt(li), Value.makeInt(ri));
                    } else {
                        if (li == 0) return error.ZeroDivisionError;
                        return Value.makeFloat(std.math.pow(f64, @as(f64, @floatFromInt(li)), @as(f64, @floatFromInt(ri))));
                    }
                },
                .div => {
                    if (ri == 0) return error.ZeroDivisionError;
                    return Value.makeFloat(@as(f64, @floatFromInt(li)) / @as(f64, @floatFromInt(ri)));
                },
            }
        }

        if (left == .bignum or right == .bignum) {
            if ((left == .bignum or left == .int or left == .bool) and (right == .bignum or right == .int or right == .bool)) {
                return switch (op) {
                    .add => value_mod.bigAdd(self.allocator, left, right),
                    .sub => value_mod.bigSub(self.allocator, left, right),
                    .mul => value_mod.bigMul(self.allocator, left, right),
                    .floor_div => value_mod.bigFloorDiv(self.allocator, left, right),
                    .mod => value_mod.bigMod(self.allocator, left, right),
                    .bit_and => value_mod.bigBitOp(self.allocator, left, right, .bit_and),
                    .bit_or => value_mod.bigBitOp(self.allocator, left, right, .bit_or),
                    .bit_xor => value_mod.bigBitOp(self.allocator, left, right, .bit_xor),
                    .lshift => value_mod.bigBitOp(self.allocator, left, right, .lshift),
                    .rshift => value_mod.bigBitOp(self.allocator, left, right, .rshift),
                    .pow => {
                        const nonneg = if (right == .bignum) right.bignum.managed.isPositive() else (right.asInt().? >= 0);
                        if (nonneg) return value_mod.bigPowInt(self.allocator, left, right);
                        const lf = left.asFloat() orelse return error.TypeError;
                        const rf = right.asFloat() orelse return error.TypeError;
                        if (lf == 0.0) return error.ZeroDivisionError;
                        return Value.makeFloat(std.math.pow(f64, lf, rf));
                    },
                    .div => {
                        const lf = left.asFloat() orelse return error.TypeError;
                        const rf = right.asFloat() orelse return error.TypeError;
                        if (rf == 0.0) return error.ZeroDivisionError;
                        return Value.makeFloat(lf / rf);
                    },
                };
            }
        }

        if (left == .complex or right == .complex) {
            if ((left == .complex or left == .float or left == .int or left == .bool) and
                (right == .complex or right == .float or right == .int or right == .bool))
            {
                const lr = if (left == .complex) left.complex.re else (left.asFloat() orelse return error.TypeError);
                const li = if (left == .complex) left.complex.im else 0.0;
                const rr = if (right == .complex) right.complex.re else (right.asFloat() orelse return error.TypeError);
                const ri = if (right == .complex) right.complex.im else 0.0;
                return switch (op) {
                    .add => Value{ .complex = try PyComplex.create(self.allocator, lr + rr, li + ri) },
                    .sub => Value{ .complex = try PyComplex.create(self.allocator, lr - rr, li - ri) },
                    .mul => Value{ .complex = try PyComplex.create(self.allocator, lr * rr - li * ri, lr * ri + li * rr) },
                    .div => blk: {
                        const den = rr * rr + ri * ri;
                        if (den == 0.0) return error.ZeroDivisionError;
                        break :blk Value{ .complex = try PyComplex.create(self.allocator, (lr * rr + li * ri) / den, (li * rr - lr * ri) / den) };
                    },
                    else => error.TypeError,
                };
            }
        }

        // Instance dunder dispatch (__add__, __sub__, etc. + reflected __r*__)
        if (left == .instance or right == .instance) {
            const dunder = switch (op) {
                .add => "__add__",
                .sub => "__sub__",
                .mul => "__mul__",
                .div => "__truediv__",
                .floor_div => "__floordiv__",
                .mod => "__mod__",
                .pow => "__pow__",
                .bit_and => "__and__",
                .bit_or => "__or__",
                .bit_xor => "__xor__",
                .lshift => "__lshift__",
                .rshift => "__rshift__",
            };
            const rdunder = switch (op) {
                .add => "__radd__",
                .sub => "__rsub__",
                .mul => "__rmul__",
                .div => "__rtruediv__",
                .floor_div => "__rfloordiv__",
                .mod => "__rmod__",
                .pow => "__rpow__",
                .bit_and => "__rand__",
                .bit_or => "__ror__",
                .bit_xor => "__rxor__",
                .lshift => "__rlshift__",
                .rshift => "__rrshift__",
            };
            if (left == .instance) {
                if (left.instance.class.lookup(dunder)) |df| {
                    return self.callValue(df, &.{ left, right }, &.{});
                }
            }
            if (right == .instance) {
                if (right.instance.class.lookup(rdunder)) |rdf| {
                    return self.callValue(rdf, &.{ right, left }, &.{});
                }
            }
        }

        switch (op) {
            .add => {
                if (left.asFloat()) |lf| {
                    if (right.asFloat()) |rf| return Value.makeFloat(lf + rf);
                }
                if (left == .string and right == .string) {
                    return Value{ .string = try left.string.appendOrConcat(self.allocator, right.string.bytes) };
                }
                if (left == .bytes and right == .bytes) {
                    const out = try self.allocator.alloc(u8, left.bytes.bytes.len + right.bytes.bytes.len);
                    defer self.allocator.free(out);
                    @memcpy(out[0..left.bytes.bytes.len], left.bytes.bytes);
                    @memcpy(out[left.bytes.bytes.len..], right.bytes.bytes);
                    return Value{ .bytes = try PyBytes.init(self.allocator, out, left.bytes.is_bytearray) };
                }
                if (left == .list and right == .list) {
                    const new_list = try PyList.init(self.allocator);
                    try new_list.extendSlice(self.allocator, left.list);
                    try new_list.extendSlice(self.allocator, right.list);
                    return Value{ .list = new_list };
                }
                if (left == .tuple and right == .tuple) {
                    const arr = try self.allocator.alloc(Value, left.tuple.items.len + right.tuple.items.len);
                    @memcpy(arr[0..left.tuple.items.len], left.tuple.items);
                    @memcpy(arr[left.tuple.items.len..], right.tuple.items);
                    return Value{ .tuple = try PyTuple.create(self.allocator, arr) };
                }
                return error.TypeError;
            },
            .sub => {
                if (left.asFloat()) |lf| {
                    if (right.asFloat()) |rf| return Value.makeFloat(lf - rf);
                }
                if (left == .set and right == .set) {
                    const out = try PySet.init(self.allocator);
                    for (left.set.entries.items) |e| {
                        if (e.occupied and !right.set.contains(e.key)) try out.add(self.allocator, e.key);
                    }
                    return Value{ .set = out };
                }
                return error.TypeError;
            },
            .mul => {
                if (left.asFloat()) |lf| {
                    if (right.asFloat()) |rf| return Value.makeFloat(lf * rf);
                }
                if ((left == .string and (right == .int or right == .bool)) or (right == .string and (left == .int or left == .bool))) {
                    const s = if (left == .string) left.string else right.string;
                    const count = if (left == .string) right.asInt().? else left.asInt().?;
                    const times: usize = if (count > 0) @intCast(count) else 0;
                    const tot = times * s.bytes.len;
                    const buf = try self.allocator.alloc(u8, tot);
                    var i: usize = 0;
                    while (i < times) : (i += 1) @memcpy(buf[i * s.bytes.len .. (i + 1) * s.bytes.len], s.bytes);
                    return Value{ .string = try PyString.initOwned(self.allocator, buf, tot) };
                }
                if ((left == .list and (right == .int or right == .bool)) or (right == .list and (left == .int or left == .bool))) {
                    const lst = if (left == .list) left.list else right.list;
                    const count = if (left == .list) right.asInt().? else left.asInt().?;
                    const times: usize = if (count > 0) @intCast(count) else 0;
                    if (lst.len == 1 and times > 0) {
                        return Value{ .list = try PyList.makeRepeated(self.allocator, lst.get(0), times) };
                    }
                    const new_list = try PyList.init(self.allocator);
                    var i: usize = 0;
                    while (i < times) : (i += 1) try new_list.extendSlice(self.allocator, lst);
                    return Value{ .list = new_list };
                }
                if ((left == .tuple and (right == .int or right == .bool)) or (right == .tuple and (left == .int or left == .bool))) {
                    const tup = if (left == .tuple) left.tuple else right.tuple;
                    const count = if (left == .tuple) right.asInt().? else left.asInt().?;
                    const times: usize = if (count > 0) @intCast(count) else 0;
                    const arr = try self.allocator.alloc(Value, times * tup.items.len);
                    var i: usize = 0;
                    while (i < times) : (i += 1) @memcpy(arr[i * tup.items.len .. (i + 1) * tup.items.len], tup.items);
                    return Value{ .tuple = try PyTuple.create(self.allocator, arr) };
                }
                return error.TypeError;
            },
            .div => {
                const l_f = left.asFloat() orelse return error.TypeError;
                const r_f = right.asFloat() orelse return error.TypeError;
                if (r_f == 0.0) return error.ZeroDivisionError;
                return Value.makeFloat(l_f / r_f);
            },
            .floor_div => {
                const l_f = left.asFloat() orelse return error.TypeError;
                const r_f = right.asFloat() orelse return error.TypeError;
                if (r_f == 0.0) return error.ZeroDivisionError;
                return Value.makeFloat(@floor(l_f / r_f));
            },
            .mod => {
                if (left == .string) {
                    return self.formatPercentString(left.string.bytes, right);
                }
                if (left == .float or right == .float) {
                    const l_f = left.asFloat() orelse return error.TypeError;
                    const r_f = right.asFloat() orelse return error.TypeError;
                    if (r_f == 0.0) return error.ZeroDivisionError;
                    return Value.makeFloat(@mod(l_f, r_f));
                }
                return error.TypeError;
            },
            .bit_and => {
                if (left == .set and right == .set) {
                    const out = try PySet.init(self.allocator);
                    for (left.set.entries.items) |e| {
                        if (e.occupied and right.set.contains(e.key)) try out.add(self.allocator, e.key);
                    }
                    return Value{ .set = out };
                }
                return error.TypeError;
            },
            .bit_or => {
                if (left == .set and right == .set) {
                    const out = try PySet.init(self.allocator);
                    for (left.set.entries.items) |e| if (e.occupied) try out.add(self.allocator, e.key);
                    for (right.set.entries.items) |e| if (e.occupied) try out.add(self.allocator, e.key);
                    return Value{ .set = out };
                }
                if (left == .dict and right == .dict) {
                    const out = try PyDict.init(self.allocator);
                    for (left.dict.entries.items) |e| if (e.occupied) try out.put(self.allocator, e.key, e.val);
                    for (right.dict.entries.items) |e| if (e.occupied) try out.put(self.allocator, e.key, e.val);
                    return Value{ .dict = out };
                }
                return error.TypeError;
            },
            .bit_xor => {
                if (left == .set and right == .set) {
                    const out = try PySet.init(self.allocator);
                    for (left.set.entries.items) |e| if (e.occupied and !right.set.contains(e.key)) try out.add(self.allocator, e.key);
                    for (right.set.entries.items) |e| if (e.occupied and !left.set.contains(e.key)) try out.add(self.allocator, e.key);
                    return Value{ .set = out };
                }
                return error.TypeError;
            },
            .lshift, .rshift => return error.TypeError,
            .pow => {
                const l_f = left.asFloat() orelse return error.TypeError;
                const r_f = right.asFloat() orelse return error.TypeError;
                return Value.makeFloat(std.math.pow(f64, l_f, r_f));
            },
        }
    }

    fn formatPercentString(self: *Interpreter, fmt: []const u8, rhs: Value) !Value {
        const args_slice: []const Value = switch (rhs) {
            .tuple => |t| t.items,
            else => &[_]Value{rhs},
        };
        var out: std.ArrayList(u8) = .empty;
        var arg_idx: usize = 0;
        var i: usize = 0;
        while (i < fmt.len) {
            if (fmt[i] != '%') {
                try out.append(self.allocator, fmt[i]);
                i += 1;
                continue;
            }
            if (i + 1 < fmt.len and fmt[i + 1] == '%') {
                try out.append(self.allocator, '%');
                i += 2;
                continue;
            }
            if (rhs == .dict and i + 1 < fmt.len and fmt[i + 1] == '(') {
                const close = std.mem.indexOfScalarPos(u8, fmt, i + 2, ')') orelse return error.ValueError;
                const k_str = try Value.makeString(self.allocator, fmt[i + 2 .. close]);
                const val = rhs.dict.get(k_str) orelse return error.KeyError;
                i = close + 1;
                const sp_start = i;
                while (i < fmt.len and !std.ascii.isAlphabetic(fmt[i])) : (i += 1) {}
                if (i >= fmt.len) return error.ValueError;
                const ch = fmt[i];
                i += 1;
                if (ch == 's') {
                    try out.appendSlice(self.allocator, try val.str(self.allocator));
                } else if (ch == 'r') {
                    try out.appendSlice(self.allocator, try val.repr(self.allocator));
                } else {
                    const spec = fmt[sp_start..i];
                    try out.appendSlice(self.allocator, try builtins_mod.formatValue(self.allocator, val, spec));
                }
                continue;
            }
            if (arg_idx >= args_slice.len) return error.TypeError;
            const val = args_slice[arg_idx];
            arg_idx += 1;
            i += 1;
            const sp_start = i;
            while (i < fmt.len and !std.ascii.isAlphabetic(fmt[i])) : (i += 1) {}
            if (i >= fmt.len) return error.ValueError;
            const ch = fmt[i];
            i += 1;
            if (ch == 's') {
                const sv = try val.str(self.allocator);
                if (i - sp_start > 1) {
                    const spec = try std.fmt.allocPrint(self.allocator, "{s}s", .{fmt[sp_start .. i - 1]});
                    try out.appendSlice(self.allocator, try builtins_mod.formatValue(self.allocator, val, spec));
                } else {
                    try out.appendSlice(self.allocator, sv);
                }
            } else if (ch == 'r') {
                try out.appendSlice(self.allocator, try val.repr(self.allocator));
            } else {
                try out.appendSlice(self.allocator, try builtins_mod.formatValue(self.allocator, val, fmt[sp_start..i]));
            }
        }
        return Value.makeString(self.allocator, try out.toOwnedSlice(self.allocator));
    }

    pub inline fn evalCompareOp(self: *Interpreter, left: Value, op: CompareOp, right: Value) bool {
        if (@as(std.meta.Tag(Value), left) == .int and @as(std.meta.Tag(Value), right) == .int) {
            return switch (op) {
                .eq => left.int == right.int,
                .ne => left.int != right.int,
                .lt => left.int < right.int,
                .le => left.int <= right.int,
                .gt => left.int > right.int,
                .ge => left.int >= right.int,
                else => false,
            };
        }

        if (left == .instance) {
            const dunder: ?[]const u8 = switch (op) {
                .eq => "__eq__",
                .ne => "__ne__",
                .lt => "__lt__",
                .le => "__le__",
                .gt => "__gt__",
                .ge => "__ge__",
                else => null,
            };
            if (dunder) |dn| {
                if (left.instance.class.lookup(dn)) |df| {
                    const res = self.callValue(df, &.{ left, right }, &.{}) catch return false;
                    return res.isTruthy();
                }
            }
        }

        switch (op) {
            .eq => return left.equals(right),
            .ne => return !left.equals(right),
            .lt => return (left.compareOrder(right) orelse return false) == .lt,
            .le => {
                const ord = left.compareOrder(right) orelse return false;
                return ord == .lt or ord == .eq;
            },
            .gt => return (left.compareOrder(right) orelse return false) == .gt,
            .ge => {
                const ord = left.compareOrder(right) orelse return false;
                return ord == .gt or ord == .eq;
            },
            .in => {
                if (right == .list) {
                    const l = right.list;
                    for (0..l.len) |i| if (l.get(i).equals(left)) return true;
                } else if (right == .tuple) {
                    for (right.tuple.items) |it| if (it.equals(left)) return true;
                } else if (right == .string and left == .string) {
                    return std.mem.indexOf(u8, right.string.bytes, left.string.bytes) != null;
                } else if (right == .bytes and left == .int) {
                    return left.int >= 0 and left.int <= 255 and std.mem.indexOfScalar(u8, right.bytes.bytes, @intCast(left.int)) != null;
                } else if (right == .dict) {
                    return right.dict.get(left) != null;
                } else if (right == .set) {
                    return right.set.contains(left);
                } else if (right == .range and (left == .int or left == .bool)) {
                    const x = left.asInt().?;
                    const r = right.range;
                    if (r.step > 0) {
                        return x >= r.start and x < r.stop and @mod(x - r.start, r.step) == 0;
                    } else if (r.step < 0) {
                        return x <= r.start and x > r.stop and @mod(r.start - x, -r.step) == 0;
                    }
                } else if (right == .instance) {
                    if (right.instance.class.lookup("__contains__")) |cf| {
                        const rv = self.callValue(cf, &.{ right, left }, &.{}) catch return false;
                        return rv.isTruthy();
                    }
                }
                return false;
            },
            .not_in => return !self.evalCompareOp(left, .in, right),
            .is => {
                if (left == .none and right == .none) return true;
                if (left == .bool and right == .bool) return left.bool == right.bool;
                if (left == .int and right == .int) return left.int == right.int;
                return left.equals(right);
            },
            .is_not => return !self.evalCompareOp(left, .is, right),
        }
    }

    fn splitWhitespacePython(allocator: Allocator, bytes: []const u8, maxsplit: ?usize) !*PyList {
        const list = try PyList.init(allocator);
        var i: usize = 0;
        var splits: usize = 0;
        while (i < bytes.len) {
            while (i < bytes.len and std.ascii.isWhitespace(bytes[i])) : (i += 1) {}
            if (i >= bytes.len) break;
            if (maxsplit != null and splits >= maxsplit.?) {
                try list.append(allocator, try Value.makeString(allocator, bytes[i..]));
                break;
            }
            const start = i;
            while (i < bytes.len and !std.ascii.isWhitespace(bytes[i])) : (i += 1) {}
            try list.append(allocator, try Value.makeString(allocator, bytes[start..i]));
            splits += 1;
        }
        return list;
    }

    pub fn evalAttribute(self: *Interpreter, val: Value, attr: []const u8) anyerror!Value {
        switch (val) {
            .instance => |ins| {
                // Data descriptor (__get__ on property) checked first
                if (ins.class.lookup(attr)) |cls_attr| {
                    if (cls_attr == .descriptor and cls_attr.descriptor.kind == .property) {
                        return self.callValue(cls_attr.descriptor.func, &.{val}, &.{});
                    }
                }
                if (ins.getAttrRaw(attr)) |raw_a| return raw_a;
                if (ins.class.lookup(attr)) |cls_attr| {
                    switch (cls_attr) {
                        .function => return Value{ .bound_method = try PyBoundMethod.create(self.allocator, val, cls_attr) },
                        .descriptor => |d| switch (d.kind) {
                            .staticmethod => return d.func,
                            .classmethod => return Value{ .bound_method = try PyBoundMethod.create(self.allocator, Value{ .class = ins.class }, d.func) },
                            .property => return self.callValue(d.func, &.{val}, &.{}),
                        },
                        else => return cls_attr,
                    }
                }
                self.last_error_msg = std.fmt.allocPrint(self.allocator, "'{s}' object has no attribute '{s}'", .{ ins.class.name, attr }) catch null;
                return error.AttributeError;
            },
            .super_obj => |sp| {
                for (sp.cls.bases) |base| {
                    if (base.lookup(attr)) |m| {
                        if (sp.instance == .instance) {
                            if (m == .function) return Value{ .bound_method = try PyBoundMethod.create(self.allocator, sp.instance, m) };
                        }
                        return m;
                    }
                }
                return error.AttributeError;
            },
            .class => |cls| {
                if (cls.lookup(attr)) |a| {
                    if (a == .descriptor) {
                        if (a.descriptor.kind == .staticmethod) return a.descriptor.func;
                        if (a.descriptor.kind == .classmethod) return Value{ .bound_method = try PyBoundMethod.create(self.allocator, val, a.descriptor.func) };
                    }
                    return a;
                }
                self.last_error_msg = std.fmt.allocPrint(self.allocator, "type object '{s}' has no attribute '{s}'", .{ cls.name, attr }) catch null;
                return error.AttributeError;
            },
            .module => |mod| {
                if (mod.attributes.get(attr)) |a| return a;
                self.last_error_msg = std.fmt.allocPrint(self.allocator, "module '{s}' has no attribute '{s}'", .{ mod.name, attr }) catch null;
                return error.AttributeError;
            },
            .complex => |c| {
                if (std.mem.eql(u8, attr, "real")) return Value.makeFloat(c.re);
                if (std.mem.eql(u8, attr, "imag")) return Value.makeFloat(c.im);
                if (std.mem.eql(u8, attr, "conjugate")) {
                    const conjFn = struct {
                        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            return Value{ .complex = try PyComplex.create(a, args[0].complex.re, -args[0].complex.im) };
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "conjugate", .func = conjFn };
                    return Value{ .bound_method = try PyBoundMethod.create(self.allocator, val, Value{ .builtin = b }) };
                }
                return error.AttributeError;
            },
            .exception => |ex| {
                if (std.mem.eql(u8, attr, "args")) {
                    const items = try self.allocator.alloc(Value, 1);
                    items[0] = try Value.makeString(self.allocator, ex.message);
                    return Value{ .tuple = try PyTuple.create(self.allocator, items) };
                }
                return error.AttributeError;
            },
            .bytes => |by| {
                const BM = struct {
                    fn decode(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        return Value.makeString(a, args[0].bytes.bytes);
                    }
                    fn hex(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const raw = args[0].bytes.bytes;
                        const out = try a.alloc(u8, raw.len * 2);
                        const h = "0123456789abcdef";
                        for (raw, 0..) |byte, idx| {
                            out[idx * 2] = h[byte >> 4];
                            out[idx * 2 + 1] = h[byte & 0x0f];
                        }
                        return Value.makeString(a, out);
                    }
                    fn count(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .bytes) return error.TypeError;
                        return Value.makeInt(@intCast(std.mem.count(u8, args[0].bytes.bytes, args[1].bytes.bytes)));
                    }
                };
                const fn_opt: ?value_mod.BuiltinFn = if (std.mem.eql(u8, attr, "decode"))
                    BM.decode
                else if (std.mem.eql(u8, attr, "hex"))
                    BM.hex
                else if (std.mem.eql(u8, attr, "count"))
                    BM.count
                else
                    null;
                if (fn_opt) |f_ptr| {
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = attr, .func = f_ptr };
                    return Value{ .bound_method = try PyBoundMethod.create(self.allocator, Value{ .bytes = by }, Value{ .builtin = b }) };
                }
                return error.AttributeError;
            },
            .string => |s| {
                const SM = struct {
                    fn upper(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        return Value.makeString(a, try std.ascii.allocUpperString(a, args[0].string.bytes));
                    }
                    fn lower(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        return Value.makeString(a, try std.ascii.allocLowerString(a, args[0].string.bytes));
                    }
                    fn strip(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const chars = if (args.len > 1 and args[1] == .string) args[1].string.bytes else " \t\n\r\x0b\x0c";
                        return Value.makeString(a, std.mem.trim(u8, args[0].string.bytes, chars));
                    }
                    fn lstrip(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const chars = if (args.len > 1 and args[1] == .string) args[1].string.bytes else " \t\n\r\x0b\x0c";
                        return Value.makeString(a, std.mem.trimStart(u8, args[0].string.bytes, chars));
                    }
                    fn rstrip(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const chars = if (args.len > 1 and args[1] == .string) args[1].string.bytes else " \t\n\r\x0b\x0c";
                        return Value.makeString(a, std.mem.trimEnd(u8, args[0].string.bytes, chars));
                    }
                    fn startswith(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .string) return error.TypeError;
                        return Value.makeBool(std.mem.startsWith(u8, args[0].string.bytes, args[1].string.bytes));
                    }
                    fn endswith(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .string) return error.TypeError;
                        return Value.makeBool(std.mem.endsWith(u8, args[0].string.bytes, args[1].string.bytes));
                    }
                    fn split(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const self_s = args[0].string.bytes;
                        const maxsplit: ?usize = if (args.len > 2 and args[2] == .int and args[2].int >= 0) @intCast(args[2].int) else null;
                        if (args.len == 1 or args[1] == .none) {
                            return Value{ .list = try splitWhitespacePython(a, self_s, maxsplit) };
                        }
                        if (args[1] != .string) return error.TypeError;
                        const sep = args[1].string.bytes;
                        if (sep.len == 0) return error.ValueError;
                        const list = try PyList.init(a);
                        var it = std.mem.splitSequence(u8, self_s, sep);
                        var split_cnt: usize = 0;
                        while (it.next()) |part| {
                            if (maxsplit != null and split_cnt >= maxsplit.?) {
                                try list.append(a, try Value.makeString(a, self_s[part.ptr - self_s.ptr ..]));
                                break;
                            }
                            try list.append(a, try Value.makeString(a, part));
                            split_cnt += 1;
                        }
                        return Value{ .list = list };
                    }
                    fn join(a: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2) return error.TypeError;
                        const sep = args[0].string.bytes;
                        const items = (try builtins_mod.builtinList(a, ctx, &.{args[1]}, &.{})).list;
                        var buf: std.ArrayList(u8) = .empty;
                        for (0..items.len) |idx| {
                            if (idx > 0) try buf.appendSlice(a, sep);
                            const it = items.get(idx);
                            if (it != .string) return error.TypeError;
                            try buf.appendSlice(a, it.string.bytes);
                        }
                        return Value.makeString(a, try buf.toOwnedSlice(a));
                    }
                    fn replace(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 3 or args[1] != .string or args[2] != .string) return error.TypeError;
                        const src = args[0].string.bytes;
                        const old = args[1].string.bytes;
                        const new = args[2].string.bytes;
                        var max_cnt: usize = std.math.maxInt(usize);
                        if (args.len > 3 and args[3] == .int) {
                            if (args[3].int <= 0) return Value{ .string = args[0].string };
                            max_cnt = @intCast(args[3].int);
                        }
                        var out: std.ArrayList(u8) = .empty;
                        var i: usize = 0;
                        var done_cnt: usize = 0;
                        if (old.len == 0) {
                            while (i <= src.len and done_cnt < max_cnt) : (i += 1) {
                                try out.appendSlice(a, new);
                                done_cnt += 1;
                                if (i < src.len) try out.append(a, src[i]);
                            }
                            if (i < src.len) try out.appendSlice(a, src[i..]);
                        } else {
                            while (done_cnt < max_cnt) {
                                if (std.mem.indexOfPos(u8, src, i, old)) |pos| {
                                    try out.appendSlice(a, src[i..pos]);
                                    try out.appendSlice(a, new);
                                    i = pos + old.len;
                                    done_cnt += 1;
                                } else break;
                            }
                            try out.appendSlice(a, src[i..]);
                        }
                        return Value.makeString(a, try out.toOwnedSlice(a));
                    }
                    fn find(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .string) return error.TypeError;
                        const src = args[0].string.bytes;
                        const start: usize = if (args.len > 2 and args[2] == .int and args[2].int > 0) @min(@as(usize, @intCast(args[2].int)), src.len) else 0;
                        const end: usize = if (args.len > 3 and args[3] == .int and args[3].int >= 0) @min(@as(usize, @intCast(args[3].int)), src.len) else src.len;
                        if (start > end) return Value.makeInt(-1);
                        if (std.mem.indexOf(u8, src[start..end], args[1].string.bytes)) |pos| {
                            return Value.makeInt(@intCast(start + pos));
                        }
                        return Value.makeInt(-1);
                    }
                    fn rfind(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .string) return error.TypeError;
                        if (std.mem.lastIndexOf(u8, args[0].string.bytes, args[1].string.bytes)) |pos| {
                            return Value.makeInt(@intCast(pos));
                        }
                        return Value.makeInt(-1);
                    }
                    fn indexFn(a: Allocator, ctx: ?*anyopaque, args: []const Value, kw: []const DictEntry) anyerror!Value {
                        const r = try find(a, ctx, args, kw);
                        if (r.int < 0) return error.ValueError;
                        return r;
                    }
                    fn count(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .string) return error.TypeError;
                        return Value.makeInt(@intCast(std.mem.count(u8, args[0].string.bytes, args[1].string.bytes)));
                    }
                    fn capitalize(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const src = args[0].string.bytes;
                        if (src.len == 0) return Value{ .string = args[0].string };
                        const out = try std.ascii.allocLowerString(a, src);
                        out[0] = std.ascii.toUpper(out[0]);
                        return Value.makeString(a, out);
                    }
                    fn title(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const out = try a.dupe(u8, args[0].string.bytes);
                        var new_word = true;
                        for (out) |*c| {
                            if (std.ascii.isAlphabetic(c.*)) {
                                c.* = if (new_word) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
                                new_word = false;
                            } else {
                                new_word = true;
                            }
                        }
                        return Value.makeString(a, out);
                    }
                    fn zfill(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .int) return error.TypeError;
                        const src = args[0].string.bytes;
                        const w: usize = if (args[1].int > 0) @intCast(args[1].int) else 0;
                        if (w <= src.len) return Value{ .string = args[0].string };
                        const pad = w - src.len;
                        const out = try a.alloc(u8, w);
                        if (src.len > 0 and (src[0] == '-' or src[0] == '+')) {
                            out[0] = src[0];
                            @memset(out[1 .. 1 + pad], '0');
                            @memcpy(out[1 + pad ..], src[1..]);
                        } else {
                            @memset(out[0..pad], '0');
                            @memcpy(out[pad..], src);
                        }
                        return Value.makeString(a, out);
                    }
                    fn padAlign(a: Allocator, src: []const u8, width: usize, fill: u8, mode: enum { center, ljust, rjust }) !Value {
                        if (width <= src.len) return Value.makeString(a, src);
                        const pad = width - src.len;
                        const out = try a.alloc(u8, width);
                        switch (mode) {
                            .ljust => {
                                @memcpy(out[0..src.len], src);
                                @memset(out[src.len..], fill);
                            },
                            .rjust => {
                                @memset(out[0..pad], fill);
                                @memcpy(out[pad..], src);
                            },
                            .center => {
                                const left_p = pad / 2;
                                @memset(out[0..left_p], fill);
                                @memcpy(out[left_p .. left_p + src.len], src);
                                @memset(out[left_p + src.len ..], fill);
                            },
                        }
                        return Value.makeString(a, out);
                    }
                    fn center(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .int) return error.TypeError;
                        const fill: u8 = if (args.len > 2 and args[2] == .string and args[2].string.bytes.len > 0) args[2].string.bytes[0] else ' ';
                        return padAlign(a, args[0].string.bytes, if (args[1].int > 0) @intCast(args[1].int) else 0, fill, .center);
                    }
                    fn ljust(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .int) return error.TypeError;
                        const fill: u8 = if (args.len > 2 and args[2] == .string and args[2].string.bytes.len > 0) args[2].string.bytes[0] else ' ';
                        return padAlign(a, args[0].string.bytes, if (args[1].int > 0) @intCast(args[1].int) else 0, fill, .ljust);
                    }
                    fn rjust(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .int) return error.TypeError;
                        const fill: u8 = if (args.len > 2 and args[2] == .string and args[2].string.bytes.len > 0) args[2].string.bytes[0] else ' ';
                        return padAlign(a, args[0].string.bytes, if (args[1].int > 0) @intCast(args[1].int) else 0, fill, .rjust);
                    }
                    fn isdigit(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const b = args[0].string.bytes;
                        if (b.len == 0) return Value.makeBool(false);
                        for (b) |c| if (!std.ascii.isDigit(c)) return Value.makeBool(false);
                        return Value.makeBool(true);
                    }
                    fn isalpha(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const b = args[0].string.bytes;
                        if (b.len == 0) return Value.makeBool(false);
                        for (b) |c| if (!std.ascii.isAlphabetic(c)) return Value.makeBool(false);
                        return Value.makeBool(true);
                    }
                    fn isalnum(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const b = args[0].string.bytes;
                        if (b.len == 0) return Value.makeBool(false);
                        for (b) |c| if (!std.ascii.isAlphanumeric(c)) return Value.makeBool(false);
                        return Value.makeBool(true);
                    }
                    fn isspace(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const b = args[0].string.bytes;
                        if (b.len == 0) return Value.makeBool(false);
                        for (b) |c| if (!std.ascii.isWhitespace(c)) return Value.makeBool(false);
                        return Value.makeBool(true);
                    }
                    fn isupper(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const b = args[0].string.bytes;
                        var has_case = false;
                        for (b) |c| {
                            if (std.ascii.isLower(c)) return Value.makeBool(false);
                            if (std.ascii.isUpper(c)) has_case = true;
                        }
                        return Value.makeBool(has_case);
                    }
                    fn islower(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const b = args[0].string.bytes;
                        var has_case = false;
                        for (b) |c| {
                            if (std.ascii.isUpper(c)) return Value.makeBool(false);
                            if (std.ascii.isLower(c)) has_case = true;
                        }
                        return Value.makeBool(has_case);
                    }
                    fn encode(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        return Value{ .bytes = try PyBytes.init(a, args[0].string.bytes, false) };
                    }
                    fn removeprefix(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .string) return error.TypeError;
                        const b = args[0].string.bytes;
                        const p = args[1].string.bytes;
                        return Value.makeString(a, if (std.mem.startsWith(u8, b, p)) b[p.len..] else b);
                    }
                    fn removesuffix(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .string) return error.TypeError;
                        const b = args[0].string.bytes;
                        const sf = args[1].string.bytes;
                        return Value.makeString(a, if (std.mem.endsWith(u8, b, sf)) b[0 .. b.len - sf.len] else b);
                    }
                    fn splitlines(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const b = args[0].string.bytes;
                        const out = try PyList.init(a);
                        var start: usize = 0;
                        var i: usize = 0;
                        while (i < b.len) {
                            if (b[i] == '\r' or b[i] == '\n') {
                                try out.append(a, try Value.makeString(a, b[start..i]));
                                if (b[i] == '\r' and i + 1 < b.len and b[i + 1] == '\n') i += 1;
                                i += 1;
                                start = i;
                            } else i += 1;
                        }
                        if (start < b.len) try out.append(a, try Value.makeString(a, b[start..]));
                        return Value{ .list = out };
                    }
                    fn partition(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .string or args[1].string.bytes.len == 0) return error.ValueError;
                        const src = args[0].string.bytes;
                        const sep = args[1].string.bytes;
                        const arr = try a.alloc(Value, 3);
                        if (std.mem.indexOf(u8, src, sep)) |pos| {
                            arr[0] = try Value.makeString(a, src[0..pos]);
                            arr[1] = args[1];
                            arr[2] = try Value.makeString(a, src[pos + sep.len ..]);
                        } else {
                            arr[0] = Value{ .string = args[0].string };
                            arr[1] = try Value.makeString(a, "");
                            arr[2] = try Value.makeString(a, "");
                        }
                        return Value{ .tuple = try PyTuple.create(a, arr) };
                    }
                    fn formatStr(a: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
                        const tmpl = args[0].string.bytes;
                        const pos_args = args[1..];
                        var out: std.ArrayList(u8) = .empty;
                        var auto_idx: usize = 0;
                        var i: usize = 0;
                        while (i < tmpl.len) {
                            if (tmpl[i] == '{') {
                                if (i + 1 < tmpl.len and tmpl[i + 1] == '{') {
                                    try out.append(a, '{');
                                    i += 2;
                                    continue;
                                }
                                const close = std.mem.indexOfScalarPos(u8, tmpl, i + 1, '}') orelse return error.ValueError;
                                const inner = tmpl[i + 1 .. close];
                                i = close + 1;
                                var key_part = inner;
                                var spec_part: []const u8 = "";
                                if (std.mem.indexOfScalar(u8, inner, ':')) |colon| {
                                    key_part = inner[0..colon];
                                    spec_part = inner[colon + 1 ..];
                                }
                                var target_val: Value = .none;
                                if (key_part.len == 0) {
                                    if (auto_idx >= pos_args.len) return error.IndexError;
                                    target_val = pos_args[auto_idx];
                                    auto_idx += 1;
                                } else if (std.fmt.parseInt(usize, key_part, 10)) |pi| {
                                    if (pi >= pos_args.len) return error.IndexError;
                                    target_val = pos_args[pi];
                                } else |_| {
                                    var found = false;
                                    for (kwargs) |kw| {
                                        if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, key_part)) {
                                            target_val = kw.val;
                                            found = true;
                                            break;
                                        }
                                    }
                                    if (!found) return error.KeyError;
                                }
                                try out.appendSlice(a, try builtins_mod.formatValue(a, target_val, spec_part));
                            } else if (tmpl[i] == '}' and i + 1 < tmpl.len and tmpl[i + 1] == '}') {
                                try out.append(a, '}');
                                i += 2;
                            } else {
                                try out.append(a, tmpl[i]);
                                i += 1;
                            }
                        }
                        return Value.makeString(a, try out.toOwnedSlice(a));
                    }
                };
                const fn_opt: ?value_mod.BuiltinFn = if (std.mem.eql(u8, attr, "upper"))
                    SM.upper
                else if (std.mem.eql(u8, attr, "lower"))
                    SM.lower
                else if (std.mem.eql(u8, attr, "strip"))
                    SM.strip
                else if (std.mem.eql(u8, attr, "lstrip"))
                    SM.lstrip
                else if (std.mem.eql(u8, attr, "rstrip"))
                    SM.rstrip
                else if (std.mem.eql(u8, attr, "startswith"))
                    SM.startswith
                else if (std.mem.eql(u8, attr, "endswith"))
                    SM.endswith
                else if (std.mem.eql(u8, attr, "split"))
                    SM.split
                else if (std.mem.eql(u8, attr, "join"))
                    SM.join
                else if (std.mem.eql(u8, attr, "replace"))
                    SM.replace
                else if (std.mem.eql(u8, attr, "find"))
                    SM.find
                else if (std.mem.eql(u8, attr, "rfind"))
                    SM.rfind
                else if (std.mem.eql(u8, attr, "index"))
                    SM.indexFn
                else if (std.mem.eql(u8, attr, "count"))
                    SM.count
                else if (std.mem.eql(u8, attr, "capitalize"))
                    SM.capitalize
                else if (std.mem.eql(u8, attr, "title"))
                    SM.title
                else if (std.mem.eql(u8, attr, "zfill"))
                    SM.zfill
                else if (std.mem.eql(u8, attr, "center"))
                    SM.center
                else if (std.mem.eql(u8, attr, "ljust"))
                    SM.ljust
                else if (std.mem.eql(u8, attr, "rjust"))
                    SM.rjust
                else if (std.mem.eql(u8, attr, "isdigit"))
                    SM.isdigit
                else if (std.mem.eql(u8, attr, "isnumeric"))
                    SM.isdigit
                else if (std.mem.eql(u8, attr, "isalpha"))
                    SM.isalpha
                else if (std.mem.eql(u8, attr, "isalnum"))
                    SM.isalnum
                else if (std.mem.eql(u8, attr, "isspace"))
                    SM.isspace
                else if (std.mem.eql(u8, attr, "isupper"))
                    SM.isupper
                else if (std.mem.eql(u8, attr, "islower"))
                    SM.islower
                else if (std.mem.eql(u8, attr, "encode"))
                    SM.encode
                else if (std.mem.eql(u8, attr, "removeprefix"))
                    SM.removeprefix
                else if (std.mem.eql(u8, attr, "removesuffix"))
                    SM.removesuffix
                else if (std.mem.eql(u8, attr, "splitlines"))
                    SM.splitlines
                else if (std.mem.eql(u8, attr, "partition"))
                    SM.partition
                else if (std.mem.eql(u8, attr, "format"))
                    SM.formatStr
                else
                    null;
                if (fn_opt) |f_ptr| {
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = attr, .func = f_ptr };
                    return Value{ .bound_method = try PyBoundMethod.create(self.allocator, Value{ .string = s }, Value{ .builtin = b }) };
                }
                return error.AttributeError;
            },
            .list => |l| {
                const LM = struct {
                    fn append(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .list) return error.TypeError;
                        try args[0].list.append(a, args[1]);
                        return .none;
                    }
                    fn pop(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 1 or args[0] != .list) return error.TypeError;
                        const sl = args[0].list;
                        if (sl.len == 0) return error.IndexError;
                        if (args.len == 1) return sl.popAt(a, sl.len - 1);
                        var i = args[1].asInt() orelse return error.TypeError;
                        const len: i64 = @intCast(sl.len);
                        if (i < 0) i += len;
                        if (i < 0 or i >= len) return error.IndexError;
                        return sl.popAt(a, @intCast(i));
                    }
                    fn extend(a: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .list) return error.TypeError;
                        if (args[1] == .list) {
                            try args[0].list.extendSlice(a, args[1].list);
                        } else {
                            const items = (try builtins_mod.builtinList(a, ctx, &.{args[1]}, &.{})).list;
                            try args[0].list.extendSlice(a, items);
                        }
                        return .none;
                    }
                    fn insert(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 3 or args[0] != .list) return error.TypeError;
                        const sl = args[0].list;
                        var idx = args[1].asInt() orelse return error.TypeError;
                        const len: i64 = @intCast(sl.len);
                        if (idx < 0) idx += len;
                        if (idx < 0) idx = 0;
                        if (idx > len) idx = len;
                        try sl.insertAt(a, @intCast(idx), args[2]);
                        return .none;
                    }
                    fn remove(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .list) return error.TypeError;
                        const sl = args[0].list;
                        for (0..sl.len) |i| {
                            if (sl.get(i).equals(args[1])) {
                                _ = try sl.popAt(a, i);
                                return .none;
                            }
                        }
                        return error.ValueError;
                    }
                    fn clear(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        args[0].list.clear();
                        return .none;
                    }
                    fn copy(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const nl = try PyList.init(a);
                        try nl.extendSlice(a, args[0].list);
                        return Value{ .list = nl };
                    }
                    fn reverse(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        args[0].list.reverse();
                        return .none;
                    }
                    fn indexFn(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .list) return error.TypeError;
                        const sl = args[0].list;
                        for (0..sl.len) |i| {
                            if (sl.get(i).equals(args[1])) return Value.makeInt(@intCast(i));
                        }
                        return error.ValueError;
                    }
                    fn count(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .list) return error.TypeError;
                        const sl = args[0].list;
                        var c: i64 = 0;
                        for (0..sl.len) |i| if (sl.get(i).equals(args[1])) {
                            c += 1;
                        };
                        return Value.makeInt(c);
                    }
                    fn sortFn(a: Allocator, ctx: ?*anyopaque, args: []const Value, kw: []const DictEntry) anyerror!Value {
                        try builtins_mod.sortPyListInPlace(a, ctx, args[0].list, kw);
                        return .none;
                    }
                };
                const fn_opt: ?value_mod.BuiltinFn = if (std.mem.eql(u8, attr, "append"))
                    LM.append
                else if (std.mem.eql(u8, attr, "pop"))
                    LM.pop
                else if (std.mem.eql(u8, attr, "extend"))
                    LM.extend
                else if (std.mem.eql(u8, attr, "insert"))
                    LM.insert
                else if (std.mem.eql(u8, attr, "remove"))
                    LM.remove
                else if (std.mem.eql(u8, attr, "clear"))
                    LM.clear
                else if (std.mem.eql(u8, attr, "copy"))
                    LM.copy
                else if (std.mem.eql(u8, attr, "reverse"))
                    LM.reverse
                else if (std.mem.eql(u8, attr, "index"))
                    LM.indexFn
                else if (std.mem.eql(u8, attr, "count"))
                    LM.count
                else if (std.mem.eql(u8, attr, "sort"))
                    LM.sortFn
                else
                    null;
                if (fn_opt) |f_ptr| {
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = attr, .func = f_ptr };
                    return Value{ .bound_method = try PyBoundMethod.create(self.allocator, Value{ .list = l }, Value{ .builtin = b }) };
                }
                return error.AttributeError;
            },
            .dict => |d| {
                const DM = struct {
                    fn get(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .dict) return error.TypeError;
                        return args[0].dict.get(args[1]) orelse if (args.len > 2) args[2] else .none;
                    }
                    fn keys(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const l = try PyList.init(a);
                        for (args[0].dict.entries.items) |e| if (e.occupied) try l.append(a, e.key);
                        return Value{ .list = l };
                    }
                    fn values(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const l = try PyList.init(a);
                        for (args[0].dict.entries.items) |e| if (e.occupied) try l.append(a, e.val);
                        return Value{ .list = l };
                    }
                    fn items(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const l = try PyList.init(a);
                        for (args[0].dict.entries.items) |e| {
                            if (!e.occupied) continue;
                            const pair = try a.alloc(Value, 2);
                            pair[0] = e.key;
                            pair[1] = e.val;
                            try l.append(a, Value{ .tuple = try PyTuple.create(a, pair) });
                        }
                        return Value{ .list = l };
                    }
                    fn pop(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .dict) return error.TypeError;
                        if (args[0].dict.get(args[1])) |v| {
                            _ = args[0].dict.remove(args[1]);
                            return v;
                        }
                        if (args.len > 2) return args[2];
                        return error.KeyError;
                    }
                    fn clear(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        args[0].dict.clear();
                        return .none;
                    }
                    fn copy(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const nd = try PyDict.init(a);
                        for (args[0].dict.entries.items) |e| if (e.occupied) try nd.put(a, e.key, e.val);
                        return Value{ .dict = nd };
                    }
                    fn update(a: Allocator, _: ?*anyopaque, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
                        const sd = args[0].dict;
                        if (args.len > 1 and args[1] == .dict) {
                            for (args[1].dict.entries.items) |e| if (e.occupied) try sd.put(a, e.key, e.val);
                        }
                        for (kwargs) |kw| try sd.put(a, kw.key, kw.val);
                        return .none;
                    }
                    fn setdefault(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .dict) return error.TypeError;
                        if (args[0].dict.get(args[1])) |v| return v;
                        const dv = if (args.len > 2) args[2] else .none;
                        try args[0].dict.put(a, args[1], dv);
                        return dv;
                    }
                };
                const fn_opt: ?value_mod.BuiltinFn = if (std.mem.eql(u8, attr, "get"))
                    DM.get
                else if (std.mem.eql(u8, attr, "keys"))
                    DM.keys
                else if (std.mem.eql(u8, attr, "values"))
                    DM.values
                else if (std.mem.eql(u8, attr, "items"))
                    DM.items
                else if (std.mem.eql(u8, attr, "pop"))
                    DM.pop
                else if (std.mem.eql(u8, attr, "clear"))
                    DM.clear
                else if (std.mem.eql(u8, attr, "copy"))
                    DM.copy
                else if (std.mem.eql(u8, attr, "update"))
                    DM.update
                else if (std.mem.eql(u8, attr, "setdefault"))
                    DM.setdefault
                else
                    null;
                if (fn_opt) |f_ptr| {
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = attr, .func = f_ptr };
                    return Value{ .bound_method = try PyBoundMethod.create(self.allocator, Value{ .dict = d }, Value{ .builtin = b }) };
                }
                return error.AttributeError;
            },
            .set => |s| {
                const SetM = struct {
                    fn add(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .set) return error.TypeError;
                        if (args[0].set.is_frozen) return error.AttributeError;
                        try args[0].set.add(a, args[1]);
                        return .none;
                    }
                    fn remove(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .set) return error.TypeError;
                        if (args[0].set.is_frozen) return error.AttributeError;
                        if (!args[0].set.remove(args[1])) return error.KeyError;
                        return .none;
                    }
                    fn discard(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[0] != .set) return error.TypeError;
                        if (args[0].set.is_frozen) return error.AttributeError;
                        _ = args[0].set.remove(args[1]);
                        return .none;
                    }
                    fn clear(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args[0].set.is_frozen) return error.AttributeError;
                        args[0].set.clear();
                        return .none;
                    }
                    fn copy(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const ns = try PySet.init(a);
                        for (args[0].set.entries.items) |e| if (e.occupied) try ns.add(a, e.key);
                        return Value{ .set = ns };
                    }
                    fn update(a: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args[0].set.is_frozen) return error.AttributeError;
                        for (args[1..]) |src| {
                            const items = (try builtins_mod.builtinList(a, ctx, &.{src}, &.{})).list;
                            for (0..items.len) |i| try args[0].set.add(a, items.get(i));
                        }
                        return .none;
                    }
                    fn unionFn(a: Allocator, ctx: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const out = try PySet.init(a);
                        for (args[0].set.entries.items) |e| if (e.occupied) try out.add(a, e.key);
                        for (args[1..]) |src| {
                            const items = (try builtins_mod.builtinList(a, ctx, &.{src}, &.{})).list;
                            for (0..items.len) |i| try out.add(a, items.get(i));
                        }
                        return Value{ .set = out };
                    }
                    fn intersectionFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const out = try PySet.init(a);
                        if (args.len < 2 or args[1] != .set) return error.TypeError;
                        for (args[0].set.entries.items) |e| {
                            if (e.occupied and args[1].set.contains(e.key)) try out.add(a, e.key);
                        }
                        return Value{ .set = out };
                    }
                    fn differenceFn(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        const out = try PySet.init(a);
                        if (args.len < 2 or args[1] != .set) return error.TypeError;
                        for (args[0].set.entries.items) |e| {
                            if (e.occupied and !args[1].set.contains(e.key)) try out.add(a, e.key);
                        }
                        return Value{ .set = out };
                    }
                    fn issubset(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .set) return error.TypeError;
                        for (args[0].set.entries.items) |e| {
                            if (e.occupied and !args[1].set.contains(e.key)) return Value.makeBool(false);
                        }
                        return Value.makeBool(true);
                    }
                    fn issuperset(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                        if (args.len < 2 or args[1] != .set) return error.TypeError;
                        for (args[1].set.entries.items) |e| {
                            if (e.occupied and !args[0].set.contains(e.key)) return Value.makeBool(false);
                        }
                        return Value.makeBool(true);
                    }
                };
                const fn_opt: ?value_mod.BuiltinFn = if (std.mem.eql(u8, attr, "add"))
                    SetM.add
                else if (std.mem.eql(u8, attr, "remove"))
                    SetM.remove
                else if (std.mem.eql(u8, attr, "discard"))
                    SetM.discard
                else if (std.mem.eql(u8, attr, "clear"))
                    SetM.clear
                else if (std.mem.eql(u8, attr, "copy"))
                    SetM.copy
                else if (std.mem.eql(u8, attr, "update"))
                    SetM.update
                else if (std.mem.eql(u8, attr, "union"))
                    SetM.unionFn
                else if (std.mem.eql(u8, attr, "intersection"))
                    SetM.intersectionFn
                else if (std.mem.eql(u8, attr, "difference"))
                    SetM.differenceFn
                else if (std.mem.eql(u8, attr, "issubset"))
                    SetM.issubset
                else if (std.mem.eql(u8, attr, "issuperset"))
                    SetM.issuperset
                else
                    null;
                if (fn_opt) |f_ptr| {
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = attr, .func = f_ptr };
                    return Value{ .bound_method = try PyBoundMethod.create(self.allocator, Value{ .set = s }, Value{ .builtin = b }) };
                }
                return error.AttributeError;
            },
            .generator => |g| {
                if (std.mem.eql(u8, attr, "__iter__")) {
                    const gen_iter = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1) return error.TypeError;
                            return args[0];
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "__iter__", .func = gen_iter };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .generator = g }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "__next__") or std.mem.eql(u8, attr, "send")) {
                    const gen_next = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .generator) return error.TypeError;
                            if (args[0].generator.next()) |item| {
                                return item;
                            }
                            return error.StopIteration;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = attr, .func = gen_next };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .generator = g }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .iterator => |it| {
                if (std.mem.eql(u8, attr, "__iter__")) {
                    const it_iter = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1) return error.TypeError;
                            return args[0];
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "__iter__", .func = it_iter };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .iterator = it }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "__next__")) {
                    const it_next = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .iterator) return error.TypeError;
                            if (args[0].iterator.next(allocator)) |item| {
                                return item;
                            }
                            return error.StopIteration;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "__next__", .func = it_next };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .iterator = it }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .thread => |t| {
                if (std.mem.eql(u8, attr, "start")) {
                    const thread_start = struct {
                        fn call(allocator: Allocator, extra: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            _ = allocator;
                            if (args.len < 1 or args[0] != .thread) return error.TypeError;
                            const th_obj = args[0].thread;
                            const interp_ptr: *Interpreter = @ptrCast(@alignCast(extra.?));

                            const Worker = struct {
                                interp: *Interpreter,
                                target: *value_mod.PyThread,

                                fn run(w: @This()) void {
                                    var worker_vm = VM.init(w.interp.allocator, w.interp);
                                    current_vm = &worker_vm;
                                    defer current_vm = null;

                                    w.target.mutex.lock();
                                    w.target.is_alive = true;
                                    w.target.mutex.unlock();

                                    const res = w.interp.callValue(w.target.target, w.target.args, &.{}) catch |err| {
                                        w.target.mutex.lock();
                                        w.target.err = err;
                                        w.target.is_alive = false;
                                        w.target.mutex.unlock();
                                        return;
                                    };

                                    w.target.mutex.lock();
                                    w.target.result = res;
                                    w.target.is_alive = false;
                                    w.target.mutex.unlock();
                                }
                            };

                            th_obj.thread_handle = try std.Thread.spawn(.{}, Worker.run, .{Worker{ .interp = interp_ptr, .target = th_obj }});
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "start", .func = thread_start, .extra = self };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .thread = t }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "join")) {
                    const thread_join = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .thread) return error.TypeError;
                            const th_obj = args[0].thread;
                            if (th_obj.thread_handle) |handle| {
                                handle.join();
                                th_obj.thread_handle = null;
                                th_obj.has_joined = true;
                            }
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "join", .func = thread_join };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .thread = t }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "is_alive")) {
                    const thread_is_alive = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .thread) return error.TypeError;
                            const th_obj = args[0].thread;
                            th_obj.mutex.lock();
                            defer th_obj.mutex.unlock();
                            return Value.makeBool(th_obj.is_alive);
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "is_alive", .func = thread_is_alive };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .thread = t }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "name")) return Value.makeString(self.allocator, t.name);
                if (std.mem.eql(u8, attr, "ident")) return Value.makeInt(t.ident);
                if (std.mem.eql(u8, attr, "daemon")) return Value.makeBool(t.daemon);
                return error.AttributeError;
            },
            .lock => |l| {
                if (std.mem.eql(u8, attr, "acquire") or std.mem.eql(u8, attr, "__enter__")) {
                    const lock_acq = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .lock) return error.TypeError;
                            args[0].lock.acquire();
                            return args[0];
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "acquire", .func = lock_acq };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .lock = l }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "release") or std.mem.eql(u8, attr, "__exit__")) {
                    const lock_rel = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .lock) return error.TypeError;
                            args[0].lock.release();
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "release", .func = lock_rel };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .lock = l }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "locked")) {
                    const lock_chk = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .lock) return error.TypeError;
                            return Value.makeBool(args[0].lock.is_locked);
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "locked", .func = lock_chk };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .lock = l }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .semaphore => |s| {
                if (std.mem.eql(u8, attr, "acquire") or std.mem.eql(u8, attr, "__enter__")) {
                    const sem_acq = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .semaphore) return error.TypeError;
                            args[0].semaphore.acquire();
                            return args[0];
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "acquire", .func = sem_acq };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .semaphore = s }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "release") or std.mem.eql(u8, attr, "__exit__")) {
                    const sem_rel = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .semaphore) return error.TypeError;
                            args[0].semaphore.release();
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "release", .func = sem_rel };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .semaphore = s }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .event => |ev| {
                if (std.mem.eql(u8, attr, "set")) {
                    const ev_set = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .event) return error.TypeError;
                            args[0].event.set();
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "set", .func = ev_set };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .event = ev }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "clear")) {
                    const ev_clr = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .event) return error.TypeError;
                            args[0].event.clear();
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "clear", .func = ev_clr };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .event = ev }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "is_set") or std.mem.eql(u8, attr, "isSet")) {
                    const ev_chk = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .event) return error.TypeError;
                            return Value.makeBool(args[0].event.isSet());
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "is_set", .func = ev_chk };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .event = ev }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "wait")) {
                    const ev_wait = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .event) return error.TypeError;
                            return Value.makeBool(args[0].event.wait());
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "wait", .func = ev_wait };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .event = ev }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .future => |f| {
                if (std.mem.eql(u8, attr, "result")) {
                    const fut_res = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .future) return error.TypeError;
                            return args[0].future.getResult();
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "result", .func = fut_res };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .future = f }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "done")) {
                    const fut_done = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .future) return error.TypeError;
                            return Value.makeBool(args[0].future.event.isSet());
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "done", .func = fut_done };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .future = f }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "exception")) {
                    const fut_exc = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .future) return error.TypeError;
                            _ = args[0].future.getResult() catch |err| {
                                return Value.makeString(allocator, @errorName(err));
                            };
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "exception", .func = fut_exc };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .future = f }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "cancel")) {
                    const fut_cancel = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .future) return error.TypeError;
                            return Value.makeBool(false);
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "cancel", .func = fut_cancel };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .future = f }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .thread_pool => |p| {
                if (std.mem.eql(u8, attr, "submit")) {
                    const pool_submit = struct {
                        fn call(allocator: Allocator, extra: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 2 or args[0] != .thread_pool) return error.TypeError;
                            const target = args[1];
                            const task_args = try allocator.dupe(Value, args[2..]);
                            const fut = try value_mod.PyFuture.init(allocator);
                            const interp_ptr: *Interpreter = @ptrCast(@alignCast(extra.?));

                            const TaskCtx = struct {
                                interp: *Interpreter,
                                target: Value,
                                args: []const Value,
                                fut: *value_mod.PyFuture,

                                fn run(ctx: @This()) void {
                                    var worker_vm = VM.init(ctx.interp.allocator, ctx.interp);
                                    current_vm = &worker_vm;
                                    defer current_vm = null;

                                    const res = ctx.interp.callValue(ctx.target, ctx.args, &.{}) catch |err| {
                                        ctx.fut.setError(err);
                                        return;
                                    };
                                    ctx.fut.setResult(res);
                                }
                            };

                            const th = try std.Thread.spawn(.{}, TaskCtx.run, .{TaskCtx{
                                .interp = interp_ptr,
                                .target = target,
                                .args = task_args,
                                .fut = fut,
                            }});
                            th.detach();
                            return Value{ .future = fut };
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "submit", .func = pool_submit, .extra = self };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .thread_pool = p }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "map")) {
                    const pool_map = struct {
                        fn call(allocator: Allocator, extra: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 3 or args[0] != .thread_pool) return error.TypeError;
                            const target = args[1];
                            const iterable = args[2];
                            const interp_ptr: *Interpreter = @ptrCast(@alignCast(extra.?));

                            var item_list: std.ArrayList(Value) = .empty;
                            switch (iterable) {
                                .list => |l| {
                                    for (0..l.len) |idx| try item_list.append(allocator, l.get(idx));
                                },
                                .tuple => |t| try item_list.appendSlice(allocator, t.items),
                                .range => |r| {
                                    var curr = r.start;
                                    while ((r.step > 0 and curr < r.stop) or (r.step < 0 and curr > r.stop)) : (curr += r.step) {
                                        try item_list.append(allocator, Value.makeInt(curr));
                                    }
                                },
                                else => return error.TypeError,
                            }

                            const TaskCtx = struct {
                                interp: *Interpreter,
                                target: Value,
                                args: [1]Value,
                                fut: *value_mod.PyFuture,

                                fn run(ctx: @This()) void {
                                    var worker_vm = VM.init(ctx.interp.allocator, ctx.interp);
                                    current_vm = &worker_vm;
                                    defer current_vm = null;

                                    const res = ctx.interp.callValue(ctx.target, &ctx.args, &.{}) catch |err| {
                                        ctx.fut.setError(err);
                                        return;
                                    };
                                    ctx.fut.setResult(res);
                                }
                            };

                            var futures: std.ArrayList(*value_mod.PyFuture) = .empty;
                            for (item_list.items) |it| {
                                const fut = try value_mod.PyFuture.init(allocator);
                                const th = try std.Thread.spawn(.{}, TaskCtx.run, .{TaskCtx{
                                    .interp = interp_ptr,
                                    .target = target,
                                    .args = [1]Value{it},
                                    .fut = fut,
                                }});
                                th.detach();
                                try futures.append(allocator, fut);
                            }

                            const result_list = try value_mod.PyList.init(allocator);
                            for (futures.items) |fut| {
                                const r = fut.getResult() catch .none;
                                try result_list.append(allocator, r);
                            }
                            return Value{ .list = result_list };
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "map", .func = pool_map, .extra = self };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .thread_pool = p }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "shutdown") or std.mem.eql(u8, attr, "__exit__")) {
                    const pool_shut = struct {
                        fn call(_: Allocator, _: ?*anyopaque, _: []const Value, _: []const DictEntry) anyerror!Value {
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = attr, .func = pool_shut };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .thread_pool = p }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "__enter__")) {
                    const pool_enter = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1) return error.TypeError;
                            return args[0];
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "__enter__", .func = pool_enter };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .thread_pool = p }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .c_dll => |d| {
                if (d.lookupSymbol(attr)) |sym| {
                    return sym;
                }
                return error.AttributeError;
            },
            .c_func => |cf| {
                if (std.mem.eql(u8, attr, "restype")) {
                    return Value{ .c_type = cf.restype };
                }
                if (std.mem.eql(u8, attr, "argtypes")) {
                    const l = try PyList.init(self.allocator);
                    for (cf.argtypes.items) |at| {
                        try l.append(self.allocator, Value{ .c_type = at });
                    }
                    return Value{ .list = l };
                }
                return error.AttributeError;
            },
            .file => |fl| {
                if (std.mem.eql(u8, attr, "name")) return Value.makeString(self.allocator, fl.path);
                if (std.mem.eql(u8, attr, "mode")) return Value.makeString(self.allocator, fl.mode);
                if (std.mem.eql(u8, attr, "closed")) return Value.makeBool(fl.is_closed);

                if (std.mem.eql(u8, attr, "read")) {
                    const file_read = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            var max_sz: ?usize = null;
                            if (args.len > 1 and args[1] == .int) {
                                if (args[1].int >= 0) {
                                    max_sz = @intCast(args[1].int);
                                }
                            }
                            const content = try f.read(max_sz);
                            return Value.makeString(allocator, content);
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "read", .func = file_read };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "readline")) {
                    const file_readline = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            const line = try f.readline();
                            return Value.makeString(allocator, line);
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "readline", .func = file_readline };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "readlines")) {
                    const file_readlines = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            const l = try f.readlines();
                            return Value{ .list = l };
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "readlines", .func = file_readlines };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "write")) {
                    const file_write = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 2 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            const s = try args[1].str(allocator);
                            const written = try f.write(s);
                            return Value.makeInt(@intCast(written));
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "write", .func = file_write };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "writelines")) {
                    const file_writelines = struct {
                        fn call(a: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 2 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            switch (args[1]) {
                                .list => |l| {
                                    const s = try l.asGenericSlice(a);
                                    try f.writelines(s);
                                },
                                .tuple => |t| try f.writelines(t.items),
                                else => return error.TypeError,
                            }
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "writelines", .func = file_writelines };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "seek")) {
                    const file_seek = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 2 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            if (args[1] != .int) return error.TypeError;
                            var whence: i32 = 0;
                            if (args.len > 2 and args[2] == .int) {
                                whence = @intCast(args[2].int);
                            }
                            try f.seek(args[1].int, whence);
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "seek", .func = file_seek };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "tell")) {
                    const file_tell = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            const pos = try f.tell();
                            return Value.makeInt(pos);
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "tell", .func = file_tell };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "flush")) {
                    const file_flush = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            f.flush();
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "flush", .func = file_flush };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "close") or std.mem.eql(u8, attr, "__exit__")) {
                    const file_close = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .file) return error.TypeError;
                            const f = args[0].file;
                            f.close();
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "close", .func = file_close };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "__enter__")) {
                    const file_enter = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1) return error.TypeError;
                            return args[0];
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "__enter__", .func = file_enter };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .file = fl }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .socket => |sock| {
                if (std.mem.eql(u8, attr, "connect")) {
                    const sock_connect = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 2 or args[0] != .socket) return error.TypeError;
                            const s = args[0].socket;
                            var host: []const u8 = "127.0.0.1";
                            var port: u16 = 80;
                            if (args[1] == .tuple and args[1].tuple.items.len >= 2) {
                                const h_str = try args[1].tuple.items[0].str(allocator);
                                host = h_str;
                                if (args[1].tuple.items[1] == .int) {
                                    port = @intCast(args[1].tuple.items[1].int);
                                }
                            }
                            try s.connect(host, port);
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "connect", .func = sock_connect };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .socket = sock }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "bind")) {
                    const sock_bind = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 2 or args[0] != .socket) return error.TypeError;
                            const s = args[0].socket;
                            var host: []const u8 = "127.0.0.1";
                            var port: u16 = 0;
                            if (args[1] == .tuple and args[1].tuple.items.len >= 2) {
                                const h_str = try args[1].tuple.items[0].str(allocator);
                                host = h_str;
                                if (args[1].tuple.items[1] == .int) {
                                    port = @intCast(args[1].tuple.items[1].int);
                                }
                            }
                            try s.bind(host, port);
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "bind", .func = sock_bind };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .socket = sock }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "listen")) {
                    const sock_listen = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .socket) return error.TypeError;
                            const s = args[0].socket;
                            var backlog: i32 = 128;
                            if (args.len > 1 and args[1] == .int) {
                                backlog = @intCast(args[1].int);
                            }
                            try s.listen(backlog);
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "listen", .func = sock_listen };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .socket = sock }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "accept")) {
                    const sock_accept = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .socket) return error.TypeError;
                            const s = args[0].socket;
                            const client_sock = try s.accept();
                            const addr_tup = try allocator.alloc(Value, 2);
                            addr_tup[0] = try Value.makeString(allocator, "127.0.0.1");
                            addr_tup[1] = Value.makeInt(0);
                            const addr_pytup = try allocator.create(PyTuple);
                            addr_pytup.* = .{ .items = addr_tup };
                            const addr_val = Value{ .tuple = addr_pytup };

                            const res_tup = try allocator.alloc(Value, 2);
                            res_tup[0] = Value{ .socket = client_sock };
                            res_tup[1] = addr_val;
                            const res_pytup = try allocator.create(PyTuple);
                            res_pytup.* = .{ .items = res_tup };
                            return Value{ .tuple = res_pytup };
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "accept", .func = sock_accept };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .socket = sock }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "send") or std.mem.eql(u8, attr, "sendall")) {
                    const sock_send = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 2 or args[0] != .socket) return error.TypeError;
                            const s = args[0].socket;
                            const data = try args[1].str(allocator);
                            const sent = try s.send(data);
                            return Value.makeInt(@intCast(sent));
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = attr, .func = sock_send };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .socket = sock }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "recv")) {
                    const sock_recv = struct {
                        fn call(allocator: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 2 or args[0] != .socket) return error.TypeError;
                            const s = args[0].socket;
                            if (args[1] != .int) return error.TypeError;
                            const sz: usize = @intCast(@max(0, args[1].int));
                            const buf = try s.recv(sz);
                            return Value.takeString(allocator, buf);
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "recv", .func = sock_recv };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .socket = sock }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "close") or std.mem.eql(u8, attr, "__exit__")) {
                    const sock_close = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1 or args[0] != .socket) return error.TypeError;
                            const s = args[0].socket;
                            s.close();
                            return .none;
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "close", .func = sock_close };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .socket = sock }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                if (std.mem.eql(u8, attr, "__enter__")) {
                    const sock_enter = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1) return error.TypeError;
                            return args[0];
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "__enter__", .func = sock_enter };
                    const bm = try self.allocator.create(PyBoundMethod);
                    bm.* = .{ .instance = .{ .socket = sock }, .function = .{ .builtin = b } };
                    return Value{ .bound_method = bm };
                }
                return error.AttributeError;
            },
            .int, .bool => {
                const iv: i64 = switch (val) {
                    .int => |v| v,
                    .bool => |bv| if (bv) 1 else 0,
                    else => unreachable,
                };
                if (std.mem.eql(u8, attr, "real")) return Value.makeInt(iv);
                if (std.mem.eql(u8, attr, "imag")) return Value.makeInt(0);
                if (std.mem.eql(u8, attr, "bit_length")) {
                    const bit_len_fn = struct {
                        fn call(_: Allocator, _: ?*anyopaque, args: []const Value, _: []const DictEntry) anyerror!Value {
                            if (args.len < 1) return error.TypeError;
                            const v = args[0].asInt() orelse return error.TypeError;
                            if (v == 0) return Value.makeInt(0);
                            const mag: u64 = @intCast(if (v < 0) -@as(i128, v) else v);
                            return Value.makeInt(@intCast(64 - @clz(mag)));
                        }
                    }.call;
                    const b = try self.allocator.create(PyBuiltin);
                    b.* = .{ .name = "bit_length", .func = bit_len_fn };
                    return Value{ .bound_method = try PyBoundMethod.create(self.allocator, val, Value{ .builtin = b }) };
                }
                return error.AttributeError;
            },
            .builtin => |b| {
                if (std.mem.eql(u8, attr, "__name__")) return Value.makeOwnedString(self.allocator, b.name);
                return error.AttributeError;
            },
            else => return error.AttributeError,
        }
    }

    pub inline fn valueIsTruthy(self: *Interpreter, val: Value) bool {
        if (val == .instance) {
            if (val.instance.class.lookup("__bool__")) |bfn| {
                const args = [_]Value{val};
                const res = self.callValue(bfn, &args, &.{}) catch return false;
                return res.isTruthy();
            }
            if (val.instance.class.lookup("__len__")) |lfn| {
                const args = [_]Value{val};
                const res = self.callValue(lfn, &args, &.{}) catch return false;
                return (res.asInt() orelse 0) != 0;
            }
        }
        return val.isTruthy();
    }

    pub fn formatValueWithSpec(self: *Interpreter, val: Value, spec: []const u8) ![]const u8 {
        if (val == .instance) {
            if (val.instance.class.lookup("__format__")) |ffn| {
                const sv = try Value.makeString(self.allocator, spec);
                const args = [_]Value{ val, sv };
                const res = try self.callValue(ffn, &args, &.{});
                return res.str(self.allocator);
            }
        }
        return builtins_mod.formatValue(self.allocator, val, spec);
    }

    pub fn evalSubscriptValue(self: *Interpreter, target: Value, key: Value) anyerror!Value {
        switch (target) {
            .list => |l| {
                const raw_idx = key.asInt() orelse return error.TypeError;
                var idx = raw_idx;
                const len: i64 = @intCast(l.len);
                if (idx < 0) idx += len;
                if (idx < 0 or idx >= len) return error.IndexError;
                return l.get(@intCast(idx));
            },
            .tuple => |t| {
                const raw_idx = key.asInt() orelse return error.TypeError;
                var idx = raw_idx;
                const len: i64 = @intCast(t.items.len);
                if (idx < 0) idx += len;
                if (idx < 0 or idx >= len) return error.IndexError;
                return t.items[@intCast(idx)];
            },
            .string => |s| {
                const raw_idx = key.asInt() orelse return error.TypeError;
                return (try s.charAt(self.allocator, raw_idx)) orelse error.IndexError;
            },
            .bytes => |by| {
                const raw_idx = key.asInt() orelse return error.TypeError;
                var idx = raw_idx;
                const len: i64 = @intCast(by.bytes.len);
                if (idx < 0) idx += len;
                if (idx < 0 or idx >= len) return error.IndexError;
                return Value.makeInt(by.bytes[@intCast(idx)]);
            },
            .range => |r| {
                const raw_idx = key.asInt() orelse return error.TypeError;
                var idx = raw_idx;
                const len: i64 = @intCast(r.length());
                if (idx < 0) idx += len;
                if (idx < 0 or idx >= len) return error.IndexError;
                return Value.makeInt(r.get(@intCast(idx)).?);
            },
            .dict => |d| {
                if (d.get(key)) |v| return v;
                return error.KeyError;
            },
            .instance => |ins| {
                if (ins.class.lookup("__getitem__")) |gi| {
                    const args = [_]Value{ target, key };
                    return self.callValue(gi, &args, &.{});
                }
                return error.TypeError;
            },
            else => return error.TypeError,
        }
    }

    pub fn assignSubscriptValue(self: *Interpreter, target: Value, key: Value, val: Value) anyerror!void {
        switch (target) {
            .list => |l| {
                const raw_idx = key.asInt() orelse return error.TypeError;
                var idx = raw_idx;
                const len: i64 = @intCast(l.len);
                if (idx < 0) idx += len;
                if (idx < 0 or idx >= len) return error.IndexError;
                try l.set(self.allocator, @intCast(idx), val);
            },
            .dict => |d| {
                try d.put(self.allocator, key, val);
            },
            .bytes => |by| {
                if (!by.is_bytearray) return error.TypeError;
                const raw_idx = key.asInt() orelse return error.TypeError;
                const byte_i = val.asInt() orelse return error.TypeError;
                if (byte_i < 0 or byte_i > 255) return error.ValueError;
                var idx = raw_idx;
                const len: i64 = @intCast(by.bytes.len);
                if (idx < 0) idx += len;
                if (idx < 0 or idx >= len) return error.IndexError;
                by.bytes[@intCast(idx)] = @intCast(byte_i);
            },
            .instance => |ins| {
                if (ins.class.lookup("__setitem__")) |si| {
                    const args = [_]Value{ target, key, val };
                    _ = try self.callValue(si, &args, &.{});
                    return;
                }
                return error.TypeError;
            },
            else => return error.TypeError,
        }
    }

    pub fn deleteSubscriptValue(self: *Interpreter, target: Value, key: Value) anyerror!void {
        switch (target) {
            .list => |l| {
                const raw_idx = key.asInt() orelse return error.TypeError;
                var idx = raw_idx;
                const len: i64 = @intCast(l.len);
                if (idx < 0) idx += len;
                if (idx < 0 or idx >= len) return error.IndexError;
                _ = try l.popAt(self.allocator, @intCast(idx));
            },
            .dict => |d| {
                if (d.remove(key) == null) return error.KeyError;
            },
            .instance => |ins| {
                if (ins.class.lookup("__delitem__")) |di| {
                    const args = [_]Value{ target, key };
                    _ = try self.callValue(di, &args, &.{});
                    return;
                }
                return error.TypeError;
            },
            else => return error.TypeError,
        }
    }

    fn evalSubscript(self: *Interpreter, target: Value, slice: *ast_mod.SliceExpr, env: *Environment) anyerror!Value {
        if (slice.is_index and slice.lower != null) {
            const key = try self.evalExpr(slice.lower.?, env);
            return self.evalSubscriptValue(target, key);
        } else {
            const step_v = if (slice.step) |se| try self.evalExpr(se, env) else Value.none;
            const lower_v = if (slice.lower) |le| try self.evalExpr(le, env) else Value.none;
            const upper_v = if (slice.upper) |ue| try self.evalExpr(ue, env) else Value.none;
            return self.evalSliceValues(target, lower_v, upper_v, step_v);
        }
    }

    fn normalizeSliceBounds(len: i64, lower_i: ?i64, upper_i: ?i64, step_i: i64) struct { start: i64, end: i64 } {
        var start: i64 = undefined;
        var end: i64 = undefined;
        if (step_i > 0) {
            start = lower_i orelse 0;
            end = upper_i orelse len;
            if (start < 0) start += len;
            if (end < 0) end += len;
            start = @max(0, @min(start, len));
            end = @max(0, @min(end, len));
        } else {
            start = lower_i orelse (len - 1);
            end = upper_i orelse -1;
            if (start < 0) start += len;
            if (upper_i != null and end < 0) end += len;
            start = @max(-1, @min(start, len - 1));
            if (upper_i != null) {
                end = @max(-1, @min(end, len - 1));
            }
        }
        return .{ .start = start, .end = end };
    }

    pub fn evalSliceValues(self: *Interpreter, target: Value, lower_val: Value, upper_val: Value, step_val: Value) anyerror!Value {
        const step_i: i64 = if (step_val == .none) 1 else (step_val.asInt() orelse return error.TypeError);
        if (step_i == 0) return error.ValueError;
        const lower_i: ?i64 = if (lower_val == .none) null else (lower_val.asInt() orelse return error.TypeError);
        const upper_i: ?i64 = if (upper_val == .none) null else (upper_val.asInt() orelse return error.TypeError);

        if (target == .list) {
            const l = target.list;
            const bounds = normalizeSliceBounds(@intCast(l.len), lower_i, upper_i, step_i);
            const new_l = try PyList.init(self.allocator);
            var i = bounds.start;
            if (step_i > 0) {
                while (i < bounds.end) : (i += step_i) {
                    try new_l.append(self.allocator, l.get(@intCast(i)));
                }
            } else {
                while (i > bounds.end) : (i += step_i) {
                    try new_l.append(self.allocator, l.get(@intCast(i)));
                }
            }
            return Value{ .list = new_l };
        } else if (target == .string) {
            const st = target.string;
            if (st.isAscii()) {
                const bounds = normalizeSliceBounds(@intCast(st.bytes.len), lower_i, upper_i, step_i);
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(self.allocator);
                var i = bounds.start;
                if (step_i > 0) {
                    while (i < bounds.end) : (i += step_i) try buf.append(self.allocator, st.bytes[@intCast(i)]);
                } else {
                    while (i > bounds.end) : (i += step_i) try buf.append(self.allocator, st.bytes[@intCast(i)]);
                }
                return Value.makeOwnedString(self.allocator, buf.items);
            }
            var cps: std.ArrayList([]const u8) = .empty;
            defer cps.deinit(self.allocator);
            var vit = std.unicode.Utf8View.initUnchecked(st.bytes).iterator();
            while (vit.nextCodepointSlice()) |cp| try cps.append(self.allocator, cp);
            const bounds = normalizeSliceBounds(@intCast(cps.items.len), lower_i, upper_i, step_i);
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.allocator);
            var i = bounds.start;
            if (step_i > 0) {
                while (i < bounds.end) : (i += step_i) try buf.appendSlice(self.allocator, cps.items[@intCast(i)]);
            } else {
                while (i > bounds.end) : (i += step_i) try buf.appendSlice(self.allocator, cps.items[@intCast(i)]);
            }
            return Value.makeOwnedString(self.allocator, buf.items);
        } else if (target == .tuple) {
            const bounds = normalizeSliceBounds(@intCast(target.tuple.items.len), lower_i, upper_i, step_i);
            var buf: std.ArrayList(Value) = .empty;
            var i = bounds.start;
            if (step_i > 0) {
                while (i < bounds.end) : (i += step_i) try buf.append(self.allocator, target.tuple.items[@intCast(i)]);
            } else {
                while (i > bounds.end) : (i += step_i) try buf.append(self.allocator, target.tuple.items[@intCast(i)]);
            }
            return Value{ .tuple = try PyTuple.create(self.allocator, try buf.toOwnedSlice(self.allocator)) };
        } else if (target == .bytes) {
            const by = target.bytes;
            const bounds = normalizeSliceBounds(@intCast(by.bytes.len), lower_i, upper_i, step_i);
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.allocator);
            var i = bounds.start;
            if (step_i > 0) {
                while (i < bounds.end) : (i += step_i) try buf.append(self.allocator, by.bytes[@intCast(i)]);
            } else {
                while (i > bounds.end) : (i += step_i) try buf.append(self.allocator, by.bytes[@intCast(i)]);
            }
            return Value{ .bytes = try PyBytes.init(self.allocator, buf.items, by.is_bytearray) };
        } else if (target == .range) {
            const r = target.range;
            const bounds = normalizeSliceBounds(@intCast(r.length()), lower_i, upper_i, step_i);
            const new_start = r.start + bounds.start * r.step;
            const new_step = r.step * step_i;
            const new_stop = r.start + bounds.end * r.step;
            return Value{ .range = try PyRange.create(self.allocator, new_start, new_stop, new_step) };
        }
        return error.TypeError;
    }

    pub fn assignSliceValues(self: *Interpreter, target: Value, lower_val: Value, upper_val: Value, step_val: Value, rhs: Value) anyerror!void {
        if (target != .list) return error.TypeError;
        const l = target.list;
        const step_i: i64 = if (step_val == .none) 1 else (step_val.asInt() orelse return error.TypeError);
        if (step_i == 0) return error.ValueError;
        const lower_i: ?i64 = if (lower_val == .none) null else (lower_val.asInt() orelse return error.TypeError);
        const upper_i: ?i64 = if (upper_val == .none) null else (upper_val.asInt() orelse return error.TypeError);
        const repl_list = (try builtins_mod.builtinList(self.allocator, self, &.{rhs}, &.{})).list;

        const bounds = normalizeSliceBounds(@intCast(l.len), lower_i, upper_i, step_i);
        if (step_i == 1) {
            const s: usize = @intCast(bounds.start);
            const e: usize = if (bounds.end > bounds.start) @intCast(bounds.end) else s;
            const del_count = e - s;
            // Splice: copy prefix + repl + suffix
            var i: usize = 0;
            while (i < del_count) : (i += 1) {
                _ = try l.popAt(self.allocator, s);
            }
            var ri: usize = 0;
            while (ri < repl_list.len) : (ri += 1) {
                try l.insertAt(self.allocator, s + ri, repl_list.get(ri));
            }
        } else {
            var indices: std.ArrayList(usize) = .empty;
            defer indices.deinit(self.allocator);
            var idx = bounds.start;
            if (step_i > 0) {
                while (idx < bounds.end) : (idx += step_i) try indices.append(self.allocator, @intCast(idx));
            } else {
                while (idx > bounds.end) : (idx += step_i) try indices.append(self.allocator, @intCast(idx));
            }
            if (indices.items.len != repl_list.len) return error.ValueError;
            for (indices.items, 0..) |li, ri| {
                try l.set(self.allocator, li, repl_list.get(ri));
            }
        }
    }

    pub fn callCFunc(self: *Interpreter, func: *value_mod.PyCFunc, args: []const Value) anyerror!Value {
        if (func.is_c_extension) {
            const tup_obj = capi.PyTuple_New(@intCast(args.len)) orelse return error.OutOfMemory;
            for (args, 0..) |arg, i| {
                const py_arg = capi.valueToPyObject(self.allocator, arg);
                _ = capi.PyTuple_SetItem(tup_obj, @intCast(i), py_arg);
            }
            const fn_ptr: *const fn (?*capi.PyObject, ?*capi.PyObject) callconv(.c) ?*capi.PyObject = @ptrFromInt(func.addr);
            const res_obj = fn_ptr(null, tup_obj);
            return capi.pyObjectToValue(self.allocator, res_obj, func.restype);
        }

        const is_float_ret = (func.restype == .c_double or func.restype == .c_float);
        const is_str_ret = (func.restype == .c_char_p);
        const is_void_ret = (func.restype == .c_void);

        var int_args = [_]i64{ 0, 0, 0, 0, 0, 0 };
        var float_args = [_]f64{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 };
        var has_floats = false;

        for (args, 0..) |arg, i| {
            if (i >= 6) break;
            switch (arg) {
                .int => |n| {
                    int_args[i] = n;
                    float_args[i] = @floatFromInt(n);
                },
                .float => |f| {
                    has_floats = true;
                    float_args[i] = f;
                    int_args[i] = @intFromFloat(f);
                },
                .bool => |b| {
                    int_args[i] = if (b) 1 else 0;
                },
                .string => |s| {
                    const z = try self.allocator.allocSentinel(u8, s.bytes.len, 0);
                    @memcpy(z, s.bytes);
                    int_args[i] = @intCast(@intFromPtr(z.ptr));
                },
                else => {},
            }
        }

        if (is_float_ret or has_floats) {
            switch (args.len) {
                0 => {
                    const F = *const fn () callconv(.c) f64;
                    const f: F = @ptrFromInt(func.addr);
                    return Value.makeFloat(f());
                },
                1 => {
                    const F = *const fn (f64) callconv(.c) f64;
                    const f: F = @ptrFromInt(func.addr);
                    return Value.makeFloat(f(float_args[0]));
                },
                2 => {
                    const F = *const fn (f64, f64) callconv(.c) f64;
                    const f: F = @ptrFromInt(func.addr);
                    return Value.makeFloat(f(float_args[0], float_args[1]));
                },
                else => {
                    const F = *const fn (f64, f64, f64) callconv(.c) f64;
                    const f: F = @ptrFromInt(func.addr);
                    return Value.makeFloat(f(float_args[0], float_args[1], float_args[2]));
                },
            }
        } else if (is_str_ret) {
            switch (args.len) {
                0 => {
                    const F = *const fn () callconv(.c) ?[*:0]const u8;
                    const f: F = @ptrFromInt(func.addr);
                    if (f()) |s| {
                        const span = std.mem.span(s);
                        return Value.makeOwnedString(self.allocator, span);
                    }
                    return .none;
                },
                1 => {
                    const F = *const fn (i64) callconv(.c) ?[*:0]const u8;
                    const f: F = @ptrFromInt(func.addr);
                    if (f(int_args[0])) |s| {
                        const span = std.mem.span(s);
                        return Value.makeOwnedString(self.allocator, span);
                    }
                    return .none;
                },
                else => {
                    const F = *const fn (i64, i64) callconv(.c) ?[*:0]const u8;
                    const f: F = @ptrFromInt(func.addr);
                    if (f(int_args[0], int_args[1])) |s| {
                        const span = std.mem.span(s);
                        return Value.makeOwnedString(self.allocator, span);
                    }
                    return .none;
                },
            }
        } else {
            var ret: i64 = 0;
            switch (args.len) {
                0 => {
                    const F = *const fn () callconv(.c) i64;
                    const f: F = @ptrFromInt(func.addr);
                    ret = f();
                },
                1 => {
                    const F = *const fn (i64) callconv(.c) i64;
                    const f: F = @ptrFromInt(func.addr);
                    ret = f(int_args[0]);
                },
                2 => {
                    const F = *const fn (i64, i64) callconv(.c) i64;
                    const f: F = @ptrFromInt(func.addr);
                    ret = f(int_args[0], int_args[1]);
                },
                3 => {
                    const F = *const fn (i64, i64, i64) callconv(.c) i64;
                    const f: F = @ptrFromInt(func.addr);
                    ret = f(int_args[0], int_args[1], int_args[2]);
                },
                4 => {
                    const F = *const fn (i64, i64, i64, i64) callconv(.c) i64;
                    const f: F = @ptrFromInt(func.addr);
                    ret = f(int_args[0], int_args[1], int_args[2], int_args[3]);
                },
                5 => {
                    const F = *const fn (i64, i64, i64, i64, i64) callconv(.c) i64;
                    const f: F = @ptrFromInt(func.addr);
                    ret = f(int_args[0], int_args[1], int_args[2], int_args[3], int_args[4]);
                },
                else => {
                    const F = *const fn (i64, i64, i64, i64, i64, i64) callconv(.c) i64;
                    const f: F = @ptrFromInt(func.addr);
                    ret = f(int_args[0], int_args[1], int_args[2], int_args[3], int_args[4], int_args[5]);
                },
            }
            if (is_void_ret) return .none;
            if (func.restype == .c_bool) return Value.makeBool(ret != 0);
            return Value.makeInt(ret);
        }
    }

    pub fn callValue(self: *Interpreter, callee: Value, args: []const Value, kwargs: []const DictEntry) anyerror!Value {
        if (self.recursion_depth >= vm_mod.MAX_RECURSION_DEPTH) {
            self.last_error_msg = "maximum recursion depth exceeded";
            return error.RecursionError;
        }
        self.recursion_depth += 1;
        defer self.recursion_depth -= 1;

        switch (callee) {
            .bound_method => |bm| {
                if (args.len < 7) {
                    var method_buf: [8]Value = undefined;
                    method_buf[0] = bm.instance;
                    @memcpy(method_buf[1 .. args.len + 1], args);
                    return self.callValue(bm.function, method_buf[0 .. args.len + 1], kwargs);
                } else {
                    var method_args = try self.allocator.alloc(Value, args.len + 1);
                    defer self.allocator.free(method_args);
                    method_args[0] = bm.instance;
                    @memcpy(method_args[1..], args);
                    return self.callValue(bm.function, method_args, kwargs);
                }
            },
            .descriptor => |desc| {
                return self.callValue(desc.func, args, kwargs);
            },
            .builtin => |b| {
                return b.func(self.allocator, if (b.extra) |ex| ex else @ptrCast(self), args, kwargs);
            },
            .c_func => |cf| {
                return self.callCFunc(cf, args);
            },
            .c_type => {
                if (args.len > 0) return args[0];
                return Value.makeInt(0);
            },
            .function => |f| {
                if (f.chunk) |chunk_opaque| {
                    const chunk: *Chunk = @ptrCast(@alignCast(chunk_opaque));
                    if (current_vm) |vm_ptr| {
                        return vm_ptr.runFunction(f, chunk, args, kwargs);
                    } else {
                        return self.vm.runFunction(f, chunk, args, kwargs);
                    }
                }
                const parent_env: ?*Environment = if (f.closure_env) |ce| @ptrCast(@alignCast(ce)) else self.global_env;
                const call_env = self.acquireEnv(parent_env);
                defer self.releaseEnv(call_env);

                if (f.vararg == null and f.kwarg == null and f.kwonly_names.len == 0 and kwargs.len == 0 and f.param_names.len <= 32) {
                    if (f.param_names.len == 1 and args.len == 1) {
                        if (args[0] == .string) args[0].string.markShared();
                        call_env.fast_slots[0] = .{ .name = f.param_names[0], .val = args[0] };
                        call_env.fast_count = 1;
                    } else if (f.param_names.len == 2 and args.len == 2) {
                        if (args[0] == .string) args[0].string.markShared();
                        if (args[1] == .string) args[1].string.markShared();
                        call_env.fast_slots[0] = .{ .name = f.param_names[0], .val = args[0] };
                        call_env.fast_slots[1] = .{ .name = f.param_names[1], .val = args[1] };
                        call_env.fast_count = 2;
                    } else {
                        const bind_count = @min(args.len, f.param_names.len);
                        var bi: usize = 0;
                        while (bi < bind_count) : (bi += 1) {
                            if (args[bi] == .string) args[bi].string.markShared();
                            call_env.fast_slots[bi] = .{ .name = f.param_names[bi], .val = args[bi] };
                        }
                        while (bi < f.param_names.len) : (bi += 1) {
                            call_env.fast_slots[bi] = .{ .name = f.param_names[bi], .val = if (bi < f.defaults.len) f.defaults[bi] else .none };
                        }
                        call_env.fast_count = @intCast(f.param_names.len);
                    }
                } else {
                    var used_kw = try self.allocator.alloc(bool, kwargs.len);
                    defer self.allocator.free(used_kw);
                    @memset(used_kw, false);

                    var arg_idx: usize = 0;
                    for (f.param_names, 0..) |p_name, i| {
                        var bound = false;
                        if (arg_idx < args.len) {
                            try call_env.set(p_name, args[arg_idx]);
                            arg_idx += 1;
                            bound = true;
                        }
                        for (kwargs, 0..) |kw, ki| {
                            if (kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, p_name)) {
                                if (bound) return error.TypeError;
                                try call_env.set(p_name, kw.val);
                                used_kw[ki] = true;
                                bound = true;
                                break;
                            }
                        }
                        if (!bound) {
                            if (i < f.defaults.len and f.defaults[i] != .none) {
                                try call_env.set(p_name, f.defaults[i]);
                            } else if (i < f.defaults.len) {
                                try call_env.set(p_name, f.defaults[i]);
                            } else {
                                return error.TypeError;
                            }
                        }
                    }

                    if (f.vararg) |va_name| {
                        const vararg_len = if (args.len > arg_idx) args.len - arg_idx else 0;
                        const v_items = try self.allocator.alloc(Value, vararg_len);
                        for (0..vararg_len) |vi| v_items[vi] = args[arg_idx + vi];
                        try call_env.set(va_name, Value{ .tuple = try PyTuple.create(self.allocator, v_items) });
                        arg_idx = args.len;
                    } else if (arg_idx < args.len) {
                        return error.TypeError;
                    }

                    for (f.kwonly_names, 0..) |kw_name, ki| {
                        var bound = false;
                        for (kwargs, 0..) |kw, kwi| {
                            if (!used_kw[kwi] and kw.key == .string and std.mem.eql(u8, kw.key.string.bytes, kw_name)) {
                                try call_env.set(kw_name, kw.val);
                                used_kw[kwi] = true;
                                bound = true;
                                break;
                            }
                        }
                        if (!bound) {
                            if (ki < f.kwonly_defaults.len and f.kwonly_defaults[ki] != null) {
                                try call_env.set(kw_name, f.kwonly_defaults[ki].?);
                            } else {
                                return error.TypeError;
                            }
                        }
                    }

                    if (f.kwarg) |kwa_name| {
                        const kw_dict = try PyDict.init(self.allocator);
                        for (kwargs, 0..) |kw, ki| {
                            if (!used_kw[ki]) try kw_dict.put(self.allocator, kw.key, kw.val);
                        }
                        try call_env.set(kwa_name, Value{ .dict = kw_dict });
                    } else {
                        for (used_kw) |u| {
                            if (!u) return error.TypeError;
                        }
                    }
                }

                const body_ptr: [*]const Stmt = @ptrCast(@alignCast(f.body_opaque));

                if (f.is_generator) {
                    const gen = try PyGenerator.init(self.allocator, f.name);
                    const prev_gen = self.current_yield_gen;
                    self.current_yield_gen = gen;
                    defer self.current_yield_gen = prev_gen;

                    _ = self.evalSuite(body_ptr[0..f.body_len], call_env) catch |err| switch (err) {
                        error.StopIteration => Value.makeNone(),
                        else => return err,
                    };
                    return Value{ .generator = gen };
                }

                if (f.is_async) {
                    const res = try self.evalSuite(body_ptr[0..f.body_len], call_env);
                    const actual_res = switch (res) {
                        .return_flow => self.return_value,
                        else => Value.makeNone(),
                    };
                    const coro = try PyCoroutine.init(self.allocator, f.name, actual_res);
                    return Value{ .coroutine = coro };
                }

                const res = try self.evalSuite(body_ptr[0..f.body_len], call_env);
                switch (res) {
                    .return_flow => return self.return_value,
                    else => return .none,
                }
            },
            .class => |cls| {
                // Builtin exception instantiation e.g. ValueError("bad")
                if (cls.bases.len > 0 and (std.mem.eql(u8, cls.name, "Exception") or std.mem.eql(u8, cls.bases[0].name, "object")) and cls.lookup("__init__") == null) {
                    const ex = try self.allocator.create(PyException);
                    ex.* = .{
                        .type_name = cls.name,
                        .message = if (args.len > 0) try args[0].str(self.allocator) else "",
                        .cls = cls,
                    };
                    return Value{ .exception = ex };
                }
                const instance = try PyInstance.init(self.allocator, cls);
                const inst_val = Value{ .instance = instance };

                if (cls.lookup("__init__")) |init_fn| {
                    if (args.len < 7) {
                        var init_buf: [8]Value = undefined;
                        init_buf[0] = inst_val;
                        @memcpy(init_buf[1 .. args.len + 1], args);
                        _ = try self.callValue(init_fn, init_buf[0 .. args.len + 1], kwargs);
                    } else {
                        var init_args = try self.allocator.alloc(Value, args.len + 1);
                        defer self.allocator.free(init_args);
                        init_args[0] = inst_val;
                        @memcpy(init_args[1..], args);
                        _ = try self.callValue(init_fn, init_args, kwargs);
                    }
                }

                return inst_val;
            },
            .instance => |ins| {
                if (ins.class.lookup("__call__")) |cfn| {
                    if (args.len < 7) {
                        var buf: [8]Value = undefined;
                        buf[0] = callee;
                        @memcpy(buf[1 .. args.len + 1], args);
                        return self.callValue(cfn, buf[0 .. args.len + 1], kwargs);
                    } else {
                        var cargs = try self.allocator.alloc(Value, args.len + 1);
                        defer self.allocator.free(cargs);
                        cargs[0] = callee;
                        @memcpy(cargs[1..], args);
                        return self.callValue(cfn, cargs, kwargs);
                    }
                }
                return error.NotCallable;
            },
            else => return error.NotCallable,
        }
    }
};
