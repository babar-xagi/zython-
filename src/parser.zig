const std = @import("std");
const Allocator = std.mem.Allocator;
const token_mod = @import("token.zig");
const Token = token_mod.Token;
const TokenType = token_mod.TokenType;
const lexer_mod = @import("lexer.zig");
const Lexer = lexer_mod.Lexer;
const ast_mod = @import("ast.zig");
const Expr = ast_mod.Expr;
const Stmt = ast_mod.Stmt;
const BinaryOp = ast_mod.BinaryOp;
const UnaryOp = ast_mod.UnaryOp;
const CompareOp = ast_mod.CompareOp;
const BoolOp = ast_mod.BoolOp;
const Kwarg = ast_mod.Kwarg;
const SliceExpr = ast_mod.SliceExpr;
const Param = ast_mod.Param;
const ElifBranch = ast_mod.ElifBranch;
const ExceptHandler = ast_mod.ExceptHandler;
const value_mod = @import("value.zig");
const Value = value_mod.Value;

pub const Parser = struct {
    allocator: Allocator,
    lexer: Lexer,
    current: Token,
    previous: Token,
    last_error: ?[]const u8 = null,

    pub fn init(allocator: Allocator, source: []const u8) !Parser {
        var lex = Lexer.init(allocator, source);
        const cur = try lex.nextToken();
        return Parser{
            .allocator = allocator,
            .lexer = lex,
            .current = cur,
            .previous = cur,
            .last_error = null,
        };
    }

    pub fn deinit(self: *Parser) void {
        self.lexer.deinit();
    }

    fn advance(self: *Parser) !void {
        self.previous = self.current;
        self.current = try self.lexer.nextToken();
    }

    fn check(self: *Parser, tag: TokenType) bool {
        return self.current.tag == tag;
    }

    fn match(self: *Parser, tag: TokenType) !bool {
        if (self.check(tag)) {
            try self.advance();
            return true;
        }
        return false;
    }

    fn consume(self: *Parser, tag: TokenType, msg: []const u8) !Token {
        if (self.check(tag)) {
            try self.advance();
            return self.previous;
        }
        self.last_error = std.fmt.allocPrint(self.allocator, "expected '{s}', got '{s}'. {s} at line {d}:{d}", .{
            @tagName(tag),
            @tagName(self.current.tag),
            msg,
            self.current.line,
            self.current.column,
        }) catch null;
        return error.ParseError;
    }

    fn skipNewlines(self: *Parser) !void {
        while (self.check(.newline) or self.check(.semicolon)) {
            try self.advance();
        }
    }

    pub fn parseModule(self: *Parser) ![]Stmt {
        var statements: std.ArrayList(Stmt) = .empty;
        try self.skipNewlines();

        while (!self.check(.eof)) {
            const stmt = try self.parseStmt();
            try statements.append(self.allocator, stmt);
            try self.skipNewlines();
        }

        return statements.items;
    }

    fn parseStmt(self: *Parser) anyerror!Stmt {
        if (try self.match(.kw_def)) return self.parseDef();
        if (try self.match(.kw_class)) return self.parseClass();
        if (try self.match(.kw_if)) return self.parseIf();
        if (try self.match(.kw_while)) return self.parseWhile();
        if (try self.match(.kw_for)) return self.parseFor();
        if (try self.match(.kw_try)) return self.parseTry();
        if (try self.match(.kw_return)) return self.parseReturn();
        if (try self.match(.kw_break)) return .break_stmt;
        if (try self.match(.kw_continue)) return .continue_stmt;
        if (try self.match(.kw_pass)) return .pass_stmt;
        if (try self.match(.kw_raise)) return self.parseRaise();
        if (try self.match(.kw_import)) return self.parseImport();
        if (try self.match(.kw_from)) return self.parseFromImport();
        if (try self.match(.kw_global)) return self.parseGlobal();
        if (try self.match(.kw_nonlocal)) return self.parseNonlocal();
        if (try self.match(.kw_del)) return self.parseDel();
        if (try self.match(.kw_assert)) return self.parseAssert();
        if (try self.match(.kw_with)) return self.parseWith();
        if (try self.match(.at)) return self.parseDecorated();
        if (try self.match(.kw_async)) {
            _ = try self.consume(.kw_def, "Expected 'def' after 'async'");
            var def_s = try self.parseDef();
            def_s.def_stmt.is_async = true;
            return def_s;
        }
        if (self.check(.identifier) and std.mem.eql(u8, self.current.lexeme, "match") and self.looksLikeMatchStmt()) {
            return self.parseMatch();
        }

        return self.parseSimpleStmt();
    }

    fn parseWith(self: *Parser) anyerror!Stmt {
        const ctx_expr = try self.parseExpr();
        var opt_vars: ?*Expr = null;
        if (try self.match(.kw_as)) {
            opt_vars = try self.parseExpr();
        }
        const body = try self.parseSuite();
        return Stmt{
            .with_stmt = .{
                .context_expr = ctx_expr,
                .optional_vars = opt_vars,
                .body = body,
            },
        };
    }

    fn parseDecorated(self: *Parser) anyerror!Stmt {
        var decs: std.ArrayList(*Expr) = .empty;
        const first_dec = try self.parseExpr();
        try decs.append(self.allocator, first_dec);
        try self.skipNewlines();

        while (try self.match(.at)) {
            const next_dec = try self.parseExpr();
            try decs.append(self.allocator, next_dec);
            try self.skipNewlines();
        }

        if (try self.match(.kw_async)) {
            _ = try self.consume(.kw_def, "Expected 'def' after 'async'");
            var def_s = try self.parseDef();
            def_s.def_stmt.decorators = decs.items;
            def_s.def_stmt.is_async = true;
            return def_s;
        } else if (try self.match(.kw_def)) {
            var def_s = try self.parseDef();
            def_s.def_stmt.decorators = decs.items;
            return def_s;
        } else if (try self.match(.kw_class)) {
            var cls_s = try self.parseClass();
            cls_s.class_stmt.decorators = decs.items;
            return cls_s;
        }
        return error.UnexpectedToken;
    }

    fn parseSuite(self: *Parser) anyerror![]Stmt {
        _ = try self.consume(.colon, "Expected ':' before suite");

        if (try self.match(.newline)) {
            _ = try self.consume(.indent, "Expected indented block");
            var stmts: std.ArrayList(Stmt) = .empty;

            while (!self.check(.dedent) and !self.check(.eof)) {
                try self.skipNewlines();
                if (self.check(.dedent) or self.check(.eof)) break;
                const s = try self.parseStmt();
                try stmts.append(self.allocator, s);
                try self.skipNewlines();
            }

            _ = try self.consume(.dedent, "Expected dedent at end of block");
            return stmts.items;
        } else {
            // Single-line suite
            const s = try self.parseStmt();
            const single = try self.allocator.alloc(Stmt, 1);
            single[0] = s;
            return single;
        }
    }

    fn parseDef(self: *Parser) !Stmt {
        const name_tok = try self.consume(.identifier, "Expected function name");
        _ = try self.consume(.lparen, "Expected '(' after function name");

        var params: std.ArrayList(Param) = .empty;
        var kwonly = false;
        if (!self.check(.rparen)) {
            while (true) {
                var is_vararg = false;
                var is_kwarg = false;

                if (try self.match(.star_star)) {
                    is_kwarg = true;
                } else if (try self.match(.star)) {
                    if (self.check(.comma)) {
                        kwonly = true;
                        _ = try self.match(.comma);
                        if (self.check(.rparen)) break;
                        continue;
                    }
                    is_vararg = true;
                } else if (try self.match(.slash)) {
                    // Positional-only marker '/'
                    if (!try self.match(.comma)) break;
                    if (self.check(.rparen)) break;
                    continue;
                }

                const p_tok = try self.consume(.identifier, "Expected parameter name");
                var default_expr: ?*Expr = null;

                // Optional type annotation e.g. x: int
                if (try self.match(.colon)) {
                    _ = try self.parseExpr();
                }

                if (try self.match(.equal)) {
                    default_expr = try self.parseExpr();
                }

                try params.append(self.allocator, .{
                    .name = p_tok.lexeme,
                    .default = default_expr,
                    .is_vararg = is_vararg,
                    .is_kwarg = is_kwarg,
                    .is_kwonly = kwonly and !is_kwarg and !is_vararg,
                });
                if (is_vararg) kwonly = true;

                if (!try self.match(.comma)) break;
                if (self.check(.rparen)) break;
            }
        }
        _ = try self.consume(.rparen, "Expected ')' after parameters");

        // Optional return type annotation e.g. -> int
        if (try self.match(.arrow)) {
            _ = try self.parseExpr();
        }

        const body = try self.parseSuite();
        return Stmt{
            .def_stmt = .{
                .name = name_tok.lexeme,
                .params = params.items,
                .body = body,
                .decorators = &.{},
            },
        };
    }

    fn parseClass(self: *Parser) !Stmt {
        const name_tok = try self.consume(.identifier, "Expected class name");
        var bases: std.ArrayList(*Expr) = .empty;

        if (try self.match(.lparen)) {
            if (!self.check(.rparen)) {
                while (true) {
                    const base_expr = try self.parseExpr();
                    try bases.append(self.allocator, base_expr);
                    if (!try self.match(.comma)) break;
                    if (self.check(.rparen)) break;
                }
            }
            _ = try self.consume(.rparen, "Expected ')' after class bases");
        }

        const body = try self.parseSuite();
        return Stmt{
            .class_stmt = .{
                .name = name_tok.lexeme,
                .bases = bases.items,
                .body = body,
            },
        };
    }

    fn parseIf(self: *Parser) !Stmt {
        const cond = try self.parseExpr();
        const then_branch = try self.parseSuite();
        var elif_branches: std.ArrayList(ElifBranch) = .empty;
        var else_branch: ?[]Stmt = null;

        while (try self.match(.kw_elif)) {
            const elif_cond = try self.parseExpr();
            const elif_body = try self.parseSuite();
            try elif_branches.append(self.allocator, .{
                .condition = elif_cond,
                .body = elif_body,
            });
        }

        if (try self.match(.kw_else)) {
            else_branch = try self.parseSuite();
        }

        return Stmt{
            .if_stmt = .{
                .condition = cond,
                .then_branch = then_branch,
                .elif_branches = elif_branches.items,
                .else_branch = else_branch,
            },
        };
    }

    fn parseWhile(self: *Parser) !Stmt {
        const cond = try self.parseExpr();
        const body = try self.parseSuite();
        var else_branch: ?[]Stmt = null;
        if (try self.match(.kw_else)) {
            else_branch = try self.parseSuite();
        }
        return Stmt{
            .while_stmt = .{
                .condition = cond,
                .body = body,
                .else_branch = else_branch,
            },
        };
    }

    fn parseTupleExprOrSingle(self: *Parser) anyerror!*Expr {
        const first = if (try self.match(.star)) blk: {
            const inner = try self.parseExpr();
            const sn = try self.allocator.create(Expr);
            sn.* = .{ .starred = inner };
            break :blk sn;
        } else try self.parseExpr();

        if (try self.match(.comma)) {
            var items: std.ArrayList(*Expr) = .empty;
            try items.append(self.allocator, first);
            while (!self.check(.newline) and !self.check(.semicolon) and !self.check(.eof) and !self.check(.dedent) and !self.check(.colon) and !self.check(.rparen) and !self.check(.rbracket)) {
                const next_item = if (try self.match(.star)) blk: {
                    const inner = try self.parseExpr();
                    const sn = try self.allocator.create(Expr);
                    sn.* = .{ .starred = inner };
                    break :blk sn;
                } else try self.parseExpr();
                try items.append(self.allocator, next_item);
                if (!try self.match(.comma)) break;
            }
            const node = try self.allocator.create(Expr);
            node.* = .{ .tuple_expr = items.items };
            return node;
        }
        return first;
    }

    fn parseForTarget(self: *Parser) anyerror!*Expr {
        const first = if (try self.match(.star)) blk: {
            const inner = try self.parseBitwiseOr();
            const sn = try self.allocator.create(Expr);
            sn.* = .{ .starred = inner };
            break :blk sn;
        } else try self.parseBitwiseOr();
        if (try self.match(.comma)) {
            var items: std.ArrayList(*Expr) = .empty;
            try items.append(self.allocator, first);
            while (true) {
                if (self.check(.kw_in)) break;
                const next_item = if (try self.match(.star)) blk: {
                    const inner = try self.parseBitwiseOr();
                    const sn = try self.allocator.create(Expr);
                    sn.* = .{ .starred = inner };
                    break :blk sn;
                } else try self.parseBitwiseOr();
                try items.append(self.allocator, next_item);
                if (!try self.match(.comma)) break;
            }
            const node = try self.allocator.create(Expr);
            node.* = .{ .tuple_expr = items.items };
            return node;
        }
        return first;
    }

    fn parseFor(self: *Parser) !Stmt {
        const target = try self.parseForTarget();
        _ = try self.consume(.kw_in, "Expected 'in' in for loop");
        const iter = try self.parseExpr();
        const body = try self.parseSuite();
        var else_branch: ?[]Stmt = null;
        if (try self.match(.kw_else)) {
            else_branch = try self.parseSuite();
        }
        return Stmt{
            .for_stmt = .{
                .target = target,
                .iter = iter,
                .body = body,
                .else_branch = else_branch,
            },
        };
    }

    fn parseTry(self: *Parser) !Stmt {
        const body = try self.parseSuite();
        var handlers: std.ArrayList(ExceptHandler) = .empty;
        var else_branch: ?[]Stmt = null;
        var finally_branch: ?[]Stmt = null;

        while (try self.match(.kw_except)) {
            var exc_type: ?*Expr = null;
            var name: ?[]const u8 = null;

            if (!self.check(.colon)) {
                exc_type = try self.parseExpr();
                if (try self.match(.kw_as)) {
                    const n_tok = try self.consume(.identifier, "Expected variable name after 'as'");
                    name = n_tok.lexeme;
                }
            }

            const handler_body = try self.parseSuite();
            try handlers.append(self.allocator, .{
                .exc_type = exc_type,
                .name = name,
                .body = handler_body,
            });
        }

        if (try self.match(.kw_else)) {
            else_branch = try self.parseSuite();
        }
        if (try self.match(.kw_finally)) {
            finally_branch = try self.parseSuite();
        }

        return Stmt{
            .try_stmt = .{
                .body = body,
                .handlers = handlers.items,
                .else_branch = else_branch,
                .finally_branch = finally_branch,
            },
        };
    }

    fn parseReturn(self: *Parser) !Stmt {
        var expr: ?*Expr = null;
        if (!self.check(.newline) and !self.check(.semicolon) and !self.check(.eof) and !self.check(.dedent)) {
            expr = try self.parseTupleExprOrSingle();
        }
        return Stmt{ .return_stmt = expr };
    }

    fn parseNonlocal(self: *Parser) !Stmt {
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            const n_tok = try self.consume(.identifier, "Expected variable name in nonlocal statement");
            try names.append(self.allocator, n_tok.lexeme);
            if (!try self.match(.comma)) break;
        }
        return Stmt{ .nonlocal_stmt = names.items };
    }

    fn parseDel(self: *Parser) !Stmt {
        var targets: std.ArrayList(*Expr) = .empty;
        while (true) {
            const t = try self.parseExpr();
            try targets.append(self.allocator, t);
            if (!try self.match(.comma)) break;
        }
        return Stmt{ .del_stmt = targets.items };
    }

    fn looksLikeMatchStmt(self: *Parser) bool {
        var temp_lex = self.lexer;
        const next_tok = temp_lex.nextToken() catch return false;
        switch (next_tok.tag) {
            .equal, .plus_equal, .minus_equal, .star_equal, .slash_equal, .dot, .lbracket, .comma, .colon, .newline, .eof => return false,
            else => {},
        }
        var cur = next_tok;
        var depth: i32 = 0;
        var steps: usize = 0;
        while (steps < 64) : (steps += 1) {
            if (cur.tag == .lparen or cur.tag == .lbracket or cur.tag == .lbrace) depth += 1;
            if (cur.tag == .rparen or cur.tag == .rbracket or cur.tag == .rbrace) depth -= 1;
            if (cur.tag == .colon and depth == 0) return true;
            if (cur.tag == .newline or cur.tag == .eof) return false;
            cur = temp_lex.nextToken() catch return false;
        }
        return false;
    }

    fn parseMatch(self: *Parser) !Stmt {
        _ = try self.advance(); // consume 'match'
        const subject = try self.parseTupleExprOrSingle();
        _ = try self.consume(.colon, "Expected ':' after match subject");
        _ = try self.consume(.newline, "Expected newline after 'match:'");
        _ = try self.consume(.indent, "Expected indented block in match");

        var cases: std.ArrayList(ast_mod.MatchCase) = .empty;
        while (!self.check(.dedent) and !self.check(.eof)) {
            try self.skipNewlines();
            if (self.check(.dedent) or self.check(.eof)) break;
            if (!(self.check(.identifier) and std.mem.eql(u8, self.current.lexeme, "case"))) {
                return error.ParseError;
            }
            try self.advance(); // consume 'case'
            const pat = try self.parseMatchPattern();
            var guard: ?*Expr = null;
            if (try self.match(.kw_if)) {
                guard = try self.parseExpr();
            }
            const body = try self.parseSuite();
            try cases.append(self.allocator, .{ .pattern = pat, .guard = guard, .body = body });
            try self.skipNewlines();
        }
        _ = try self.consume(.dedent, "Expected dedent after match cases");
        return Stmt{ .match_stmt = .{ .subject = subject, .cases = cases.items } };
    }

    fn parseMatchPattern(self: *Parser) anyerror!ast_mod.MatchPattern {
        const first = try self.parseSingleMatchPattern();
        if (try self.match(.pipe)) {
            var alts: std.ArrayList(ast_mod.MatchPattern) = .empty;
            try alts.append(self.allocator, first);
            while (true) {
                try alts.append(self.allocator, try self.parseSingleMatchPattern());
                if (!try self.match(.pipe)) break;
            }
            return .{ .or_pat = alts.items };
        }
        return first;
    }

    fn parseSingleMatchPattern(self: *Parser) anyerror!ast_mod.MatchPattern {
        if (try self.match(.lbracket)) {
            var seq: std.ArrayList(ast_mod.MatchPattern) = .empty;
            if (!self.check(.rbracket)) {
                while (true) {
                    try seq.append(self.allocator, try self.parseMatchPattern());
                    if (!try self.match(.comma) or self.check(.rbracket)) break;
                }
            }
            _ = try self.consume(.rbracket, "Expected ']' in sequence pattern");
            return .{ .sequence = seq.items };
        }
        if (try self.match(.lparen)) {
            var seq: std.ArrayList(ast_mod.MatchPattern) = .empty;
            if (!self.check(.rparen)) {
                while (true) {
                    try seq.append(self.allocator, try self.parseMatchPattern());
                    if (!try self.match(.comma) or self.check(.rparen)) break;
                }
            }
            _ = try self.consume(.rparen, "Expected ')' in tuple pattern");
            return .{ .sequence = seq.items };
        }
        if (try self.match(.int_lit)) {
            const v = try parseIntLiteralValue(self.allocator, self.previous.lexeme);
            return .{ .literal = v };
        }
        if (try self.match(.minus)) {
            if (try self.match(.int_lit)) {
                const v = try parseIntLiteralValue(self.allocator, self.previous.lexeme);
                return .{ .literal = if (v == .int) Value.makeInt(-v.int) else v };
            }
            return error.ParseError;
        }
        if (try self.match(.string_lit)) {
            return .{ .literal = try Value.makeImmortalString(self.allocator, self.previous.lexeme) };
        }
        if (try self.match(.kw_none)) return .{ .literal = .none };
        if (try self.match(.kw_true)) return .{ .literal = Value.makeBool(true) };
        if (try self.match(.kw_false)) return .{ .literal = Value.makeBool(false) };
        if (try self.match(.identifier)) {
            if (std.mem.eql(u8, self.previous.lexeme, "_")) return .wildcard;
            return .{ .capture = self.previous.lexeme };
        }
        return error.ParseError;
    }

    fn parseRaise(self: *Parser) !Stmt {
        var expr: ?*Expr = null;
        if (!self.check(.newline) and !self.check(.semicolon) and !self.check(.eof)) {
            expr = try self.parseExpr();
        }
        return Stmt{ .raise_stmt = expr };
    }

    fn parseImport(self: *Parser) !Stmt {
        var mod_buf: std.ArrayList(u8) = .empty;
        const first_tok = try self.consume(.identifier, "Expected module name after 'import'");
        try mod_buf.appendSlice(self.allocator, first_tok.lexeme);

        while (try self.match(.dot)) {
            try mod_buf.append(self.allocator, '.');
            const next_tok = try self.consume(.identifier, "Expected identifier after '.' in module name");
            try mod_buf.appendSlice(self.allocator, next_tok.lexeme);
        }
        const mod_name = try mod_buf.toOwnedSlice(self.allocator);

        var as_name: ?[]const u8 = null;
        if (try self.match(.kw_as)) {
            const as_tok = try self.consume(.identifier, "Expected alias name after 'as'");
            as_name = as_tok.lexeme;
        }
        return Stmt{
            .import_stmt = .{
                .module_name = mod_name,
                .as_name = as_name,
            },
        };
    }

    fn parseFromImport(self: *Parser) !Stmt {
        var mod_buf: std.ArrayList(u8) = .empty;
        const first_tok = try self.consume(.identifier, "Expected module name after 'from'");
        try mod_buf.appendSlice(self.allocator, first_tok.lexeme);

        while (try self.match(.dot)) {
            try mod_buf.append(self.allocator, '.');
            const next_tok = try self.consume(.identifier, "Expected identifier after '.' in module name");
            try mod_buf.appendSlice(self.allocator, next_tok.lexeme);
        }
        const mod_name = try mod_buf.toOwnedSlice(self.allocator);

        _ = try self.consume(.kw_import, "Expected 'import' after module name");

        var names: std.ArrayList([]const u8) = .empty;
        var as_names: std.ArrayList(?[]const u8) = .empty;

        while (true) {
            const n_tok = try self.consume(.identifier, "Expected imported name");
            try names.append(self.allocator, n_tok.lexeme);

            var as_name: ?[]const u8 = null;
            if (try self.match(.kw_as)) {
                const as_tok = try self.consume(.identifier, "Expected alias after 'as'");
                as_name = as_tok.lexeme;
            }
            try as_names.append(self.allocator, as_name);

            if (!try self.match(.comma)) break;
        }

        return Stmt{
            .import_from_stmt = .{
                .module_name = mod_name,
                .names = names.items,
                .as_names = as_names.items,
            },
        };
    }

    fn parseGlobal(self: *Parser) !Stmt {
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            const n_tok = try self.consume(.identifier, "Expected variable name in global statement");
            try names.append(self.allocator, n_tok.lexeme);
            if (!try self.match(.comma)) break;
        }
        return Stmt{ .global_stmt = names.items };
    }

    fn parseAssert(self: *Parser) !Stmt {
        const cond = try self.parseExpr();
        var msg: ?*Expr = null;
        if (try self.match(.comma)) {
            msg = try self.parseExpr();
        }
        return Stmt{
            .assert_stmt = .{
                .condition = cond,
                .message = msg,
            },
        };
    }

    fn parseSimpleStmt(self: *Parser) !Stmt {
        var first = if (try self.match(.star)) blk: {
            const inner = try self.parseExpr();
            const sn = try self.allocator.create(Expr);
            sn.* = .{ .starred = inner };
            break :blk sn;
        } else try self.parseExpr();

        if (try self.match(.comma)) {
            var items: std.ArrayList(*Expr) = .empty;
            try items.append(self.allocator, first);
            while (!self.check(.newline) and !self.check(.semicolon) and !self.check(.eof) and !self.check(.dedent) and !self.check(.equal)) {
                const next_item = if (try self.match(.star)) blk: {
                    const inner = try self.parseExpr();
                    const sn = try self.allocator.create(Expr);
                    sn.* = .{ .starred = inner };
                    break :blk sn;
                } else try self.parseExpr();
                try items.append(self.allocator, next_item);
                if (!try self.match(.comma)) break;
            }
            const tup_node = try self.allocator.create(Expr);
            tup_node.* = .{ .tuple_expr = items.items };
            first = tup_node;
        }

        // Check for aug_assign
        const aug_op: ?BinaryOp = if (try self.match(.plus_equal))
            .add
        else if (try self.match(.minus_equal))
            .sub
        else if (try self.match(.star_equal))
            .mul
        else if (try self.match(.slash_equal))
            .div
        else if (try self.match(.slash_slash_equal))
            .floor_div
        else if (try self.match(.percent_equal))
            .mod
        else if (try self.match(.star_star_equal))
            .pow
        else if (try self.match(.amp_equal))
            .bit_and
        else if (try self.match(.pipe_equal))
            .bit_or
        else if (try self.match(.caret_equal))
            .bit_xor
        else if (try self.match(.lshift_equal))
            .lshift
        else if (try self.match(.rshift_equal))
            .rshift
        else
            null;

        if (aug_op) |op| {
            const value = try self.parseTupleExprOrSingle();
            return Stmt{
                .aug_assign = .{
                    .target = first,
                    .op = op,
                    .value = value,
                },
            };
        }

        // Check for standard assign =
        if (try self.match(.equal)) {
            var targets: std.ArrayList(*Expr) = .empty;
            try targets.append(self.allocator, first);

            var next_expr = try self.parseTupleExprOrSingle();
            while (try self.match(.equal)) {
                try targets.append(self.allocator, next_expr);
                next_expr = try self.parseTupleExprOrSingle();
            }

            return Stmt{
                .assign = .{
                    .targets = targets.items,
                    .value = next_expr,
                },
            };
        }

        return Stmt{ .expr_stmt = first };
    }

    // Expression parsing (Pratt precedence)
    pub fn parseExpr(self: *Parser) anyerror!*Expr {
        return self.parseNamedExpr();
    }

    fn parseNamedExpr(self: *Parser) anyerror!*Expr {
        const expr = try self.parseTernary();
        if (expr.* == .identifier and try self.match(.colon_equal)) {
            const val = try self.parseExpr();
            const node = try self.allocator.create(Expr);
            node.* = .{ .walrus = .{ .name = expr.identifier.name, .value = val } };
            return node;
        }
        return expr;
    }

    fn parseTernary(self: *Parser) anyerror!*Expr {
        const expr = try self.parseLambda();
        if (try self.match(.kw_if)) {
            const cond = try self.parseExpr();
            _ = try self.consume(.kw_else, "Expected 'else' in conditional expression");
            const else_val = try self.parseExpr();
            const node = try self.allocator.create(Expr);
            node.* = .{
                .ternary = .{
                    .if_val = expr,
                    .condition = cond,
                    .else_val = else_val,
                },
            };
            return node;
        }
        return expr;
    }

    fn parseLambda(self: *Parser) anyerror!*Expr {
        if (try self.match(.kw_lambda)) {
            var params: std.ArrayList(Param) = .empty;
            var kwonly = false;
            if (!self.check(.colon)) {
                while (true) {
                    var is_vararg = false;
                    var is_kwarg = false;
                    if (try self.match(.star_star)) {
                        is_kwarg = true;
                    } else if (try self.match(.star)) {
                        if (self.check(.comma)) {
                            kwonly = true;
                            _ = try self.match(.comma);
                            if (self.check(.colon)) break;
                            continue;
                        }
                        is_vararg = true;
                    }
                    const p_tok = try self.consume(.identifier, "Expected parameter name in lambda");
                    var def_expr: ?*Expr = null;
                    if (try self.match(.equal)) {
                        def_expr = try self.parseExpr();
                    }
                    try params.append(self.allocator, .{
                        .name = p_tok.lexeme,
                        .default = def_expr,
                        .is_vararg = is_vararg,
                        .is_kwarg = is_kwarg,
                        .is_kwonly = kwonly and !is_vararg and !is_kwarg,
                    });
                    if (is_vararg) kwonly = true;
                    if (!try self.match(.comma)) break;
                    if (self.check(.colon)) break;
                }
            }
            _ = try self.consume(.colon, "Expected ':' after lambda arguments");
            const body = try self.parseExpr();
            const node = try self.allocator.create(Expr);
            node.* = .{
                .lambda = .{
                    .params = params.items,
                    .body = body,
                },
            };
            return node;
        }
        return self.parseOr();
    }

    fn parseOr(self: *Parser) anyerror!*Expr {
        var expr = try self.parseAnd();
        while (try self.match(.kw_or)) {
            const right = try self.parseAnd();
            var vals = try self.allocator.alloc(*Expr, 2);
            vals[0] = expr;
            vals[1] = right;
            const node = try self.allocator.create(Expr);
            node.* = .{ .bool_op = .{ .op = .op_or, .values = vals } };
            expr = node;
        }
        return expr;
    }

    fn parseAnd(self: *Parser) anyerror!*Expr {
        var expr = try self.parseNot();
        while (try self.match(.kw_and)) {
            const right = try self.parseNot();
            var vals = try self.allocator.alloc(*Expr, 2);
            vals[0] = expr;
            vals[1] = right;
            const node = try self.allocator.create(Expr);
            node.* = .{ .bool_op = .{ .op = .op_and, .values = vals } };
            expr = node;
        }
        return expr;
    }

    fn parseNot(self: *Parser) anyerror!*Expr {
        if (try self.match(.kw_not)) {
            const expr = try self.parseNot();
            const node = try self.allocator.create(Expr);
            node.* = .{ .unary = .{ .op = .not, .expr = expr } };
            return node;
        }
        return self.parseComparison();
    }

    fn parseComparison(self: *Parser) anyerror!*Expr {
        const expr = try self.parseBitwiseOr();

        var ops: std.ArrayList(CompareOp) = .empty;
        var rights: std.ArrayList(*Expr) = .empty;

        while (true) {
            var op: ?CompareOp = null;
            if (try self.match(.equal_equal)) op = .eq;
            if (op == null and try self.match(.not_equal)) op = .ne;
            if (op == null and try self.match(.less_equal)) op = .le;
            if (op == null and try self.match(.less)) op = .lt;
            if (op == null and try self.match(.greater_equal)) op = .ge;
            if (op == null and try self.match(.greater)) op = .gt;
            if (op == null and try self.match(.kw_in)) op = .in;
            if (op == null and try self.match(.kw_not)) {
                _ = try self.consume(.kw_in, "Expected 'in' after 'not'");
                op = .not_in;
            }
            if (op == null and try self.match(.kw_is)) {
                if (try self.match(.kw_not)) {
                    op = .is_not;
                } else {
                    op = .is;
                }
            }

            if (op) |cmp_op| {
                const right = try self.parseBitwiseOr();
                try ops.append(self.allocator, cmp_op);
                try rights.append(self.allocator, right);
            } else {
                break;
            }
        }

        if (ops.items.len > 0) {
            const node = try self.allocator.create(Expr);
            node.* = .{
                .compare = .{
                    .left = expr,
                    .ops = ops.items,
                    .rights = rights.items,
                },
            };
            return node;
        }

        return expr;
    }

    fn parseBitwiseOr(self: *Parser) anyerror!*Expr {
        var expr = try self.parseBitwiseXor();
        while (try self.match(.pipe)) {
            const right = try self.parseBitwiseXor();
            const node = try self.allocator.create(Expr);
            node.* = .{ .binary = .{ .left = expr, .op = .bit_or, .right = right } };
            expr = node;
        }
        return expr;
    }

    fn parseBitwiseXor(self: *Parser) anyerror!*Expr {
        var expr = try self.parseBitwiseAnd();
        while (try self.match(.caret)) {
            const right = try self.parseBitwiseAnd();
            const node = try self.allocator.create(Expr);
            node.* = .{ .binary = .{ .left = expr, .op = .bit_xor, .right = right } };
            expr = node;
        }
        return expr;
    }

    fn parseBitwiseAnd(self: *Parser) anyerror!*Expr {
        var expr = try self.parseShift();
        while (try self.match(.ampersand)) {
            const right = try self.parseShift();
            const node = try self.allocator.create(Expr);
            node.* = .{ .binary = .{ .left = expr, .op = .bit_and, .right = right } };
            expr = node;
        }
        return expr;
    }

    fn parseShift(self: *Parser) anyerror!*Expr {
        var expr = try self.parseAddition();
        while (true) {
            var op: ?BinaryOp = null;
            if (try self.match(.lshift)) op = .lshift;
            if (op == null and try self.match(.rshift)) op = .rshift;

            if (op) |bin_op| {
                const right = try self.parseAddition();
                const node = try self.allocator.create(Expr);
                node.* = .{ .binary = .{ .left = expr, .op = bin_op, .right = right } };
                expr = node;
            } else break;
        }
        return expr;
    }

    fn parseAddition(self: *Parser) anyerror!*Expr {
        var expr = try self.parseMultiplication();
        while (true) {
            var op: ?BinaryOp = null;
            if (try self.match(.plus)) op = .add;
            if (op == null and try self.match(.minus)) op = .sub;

            if (op) |bin_op| {
                const right = try self.parseMultiplication();
                const node = try self.allocator.create(Expr);
                node.* = .{ .binary = .{ .left = expr, .op = bin_op, .right = right } };
                expr = node;
            } else break;
        }
        return expr;
    }

    fn parseMultiplication(self: *Parser) anyerror!*Expr {
        var expr = try self.parseUnary();
        while (true) {
            var op: ?BinaryOp = null;
            if (try self.match(.star)) op = .mul;
            if (op == null and try self.match(.slash_slash)) op = .floor_div;
            if (op == null and try self.match(.slash)) op = .div;
            if (op == null and try self.match(.percent)) op = .mod;

            if (op) |bin_op| {
                const right = try self.parseUnary();
                const node = try self.allocator.create(Expr);
                node.* = .{ .binary = .{ .left = expr, .op = bin_op, .right = right } };
                expr = node;
            } else break;
        }
        return expr;
    }

    fn parseUnary(self: *Parser) anyerror!*Expr {
        if (try self.match(.kw_await)) {
            const expr = try self.parseUnary();
            const node = try self.allocator.create(Expr);
            node.* = .{ .await_expr = expr };
            return node;
        }
        if (try self.match(.plus)) {
            const expr = try self.parseUnary();
            const node = try self.allocator.create(Expr);
            node.* = .{ .unary = .{ .op = .plus, .expr = expr } };
            return node;
        }
        if (try self.match(.minus)) {
            const expr = try self.parseUnary();
            const node = try self.allocator.create(Expr);
            node.* = .{ .unary = .{ .op = .minus, .expr = expr } };
            return node;
        }
        if (try self.match(.tilde)) {
            const expr = try self.parseUnary();
            const node = try self.allocator.create(Expr);
            node.* = .{ .unary = .{ .op = .invert, .expr = expr } };
            return node;
        }
        return self.parsePower();
    }

    fn parsePower(self: *Parser) anyerror!*Expr {
        var expr = try self.parseCall();
        if (try self.match(.star_star)) {
            const right = try self.parseUnary(); // right-associative
            const node = try self.allocator.create(Expr);
            node.* = .{ .binary = .{ .left = expr, .op = .pow, .right = right } };
            expr = node;
        }
        return expr;
    }

    fn parseCall(self: *Parser) anyerror!*Expr {
        var expr = try self.parsePrimary();

        while (true) {
            if (try self.match(.lparen)) {
                var args: std.ArrayList(*Expr) = .empty;
                var arg_stars: std.ArrayList(bool) = .empty;
                var kwargs: std.ArrayList(Kwarg) = .empty;

                if (!self.check(.rparen)) {
                    while (true) {
                        if (try self.match(.star_star)) {
                            const kw_map_expr = try self.parseExpr();
                            try kwargs.append(self.allocator, .{
                                .name = null,
                                .value = kw_map_expr,
                            });
                            if (!try self.match(.comma) or self.check(.rparen)) break;
                            continue;
                        }
                        if (try self.match(.star)) {
                            const star_expr = try self.parseExpr();
                            try args.append(self.allocator, star_expr);
                            try arg_stars.append(self.allocator, true);
                            if (!try self.match(.comma) or self.check(.rparen)) break;
                            continue;
                        }

                        // Check if keyword arg: identifier = expr
                        if (self.check(.identifier)) {
                            const name_tok = self.current;
                            var temp_lex = self.lexer;
                            const next_tok = try temp_lex.nextToken();
                            if (next_tok.tag == .equal) {
                                try self.advance(); // consume identifier
                                try self.advance(); // consume '='
                                const val_expr = try self.parseExpr();
                                try kwargs.append(self.allocator, .{
                                    .name = name_tok.lexeme,
                                    .value = val_expr,
                                });
                                if (!try self.match(.comma) or self.check(.rparen)) break;
                                continue;
                            }
                        }

                        const first_arg = try self.parseExpr();
                        if (args.items.len == 0 and kwargs.items.len == 0 and try self.match(.kw_for)) {
                            const clauses = try self.parseCompClauses();
                            const ge = try self.allocator.create(Expr);
                            ge.* = .{ .gen_expr = .{ .elt = first_arg, .clauses = clauses } };
                            try args.append(self.allocator, ge);
                            try arg_stars.append(self.allocator, false);
                            break;
                        }
                        try args.append(self.allocator, first_arg);
                        try arg_stars.append(self.allocator, false);
                        if (!try self.match(.comma) or self.check(.rparen)) break;
                    }
                }
                _ = try self.consume(.rparen, "Expected ')' after call arguments");
                const node = try self.allocator.create(Expr);
                node.* = .{
                    .call = .{
                        .callee = expr,
                        .args = args.items,
                        .arg_stars = arg_stars.items,
                        .kwargs = kwargs.items,
                    },
                };
                expr = node;
            } else if (try self.match(.dot)) {
                const attr_tok = try self.consume(.identifier, "Expected attribute name after '.'");
                const node = try self.allocator.create(Expr);
                node.* = .{
                    .attribute = .{
                        .value = expr,
                        .attr = attr_tok.lexeme,
                    },
                };
                expr = node;
            } else if (try self.match(.lbracket)) {
                var lower: ?*Expr = null;
                var upper: ?*Expr = null;
                var step: ?*Expr = null;
                var is_index = true;

                if (!self.check(.colon)) {
                    lower = try self.parseExpr();
                }

                if (try self.match(.colon)) {
                    is_index = false;
                    if (!self.check(.rbracket) and !self.check(.colon)) {
                        upper = try self.parseExpr();
                    }
                    if (try self.match(.colon)) {
                        if (!self.check(.rbracket)) {
                            step = try self.parseExpr();
                        }
                    }
                }

                _ = try self.consume(.rbracket, "Expected ']' after slice or index");
                const slice_node = try self.allocator.create(SliceExpr);
                slice_node.* = .{
                    .lower = lower,
                    .upper = upper,
                    .step = step,
                    .is_index = is_index,
                };
                const node = try self.allocator.create(Expr);
                node.* = .{
                    .subscript = .{
                        .value = expr,
                        .slice = slice_node,
                    },
                };
                expr = node;
            } else {
                break;
            }
        }

        return expr;
    }

    fn parseIntLiteralValue(allocator: Allocator, lex: []const u8) !Value {
        var clean_buf: [256]u8 = undefined;
        var clean_heap: ?[]u8 = null;
        var len: usize = 0;
        if (lex.len <= 256) {
            for (lex) |ch| {
                if (ch != '_') {
                    clean_buf[len] = ch;
                    len += 1;
                }
            }
        } else {
            const hb = try allocator.alloc(u8, lex.len);
            for (lex) |ch| {
                if (ch != '_') {
                    hb[len] = ch;
                    len += 1;
                }
            }
            clean_heap = hb;
        }
        const clean = if (clean_heap) |hb| hb[0..len] else clean_buf[0..len];

        var base: u8 = 10;
        var digits = clean;
        if (clean.len >= 2 and clean[0] == '0') {
            if (clean[1] == 'x' or clean[1] == 'X') {
                base = 16;
                digits = clean[2..];
            } else if (clean[1] == 'b' or clean[1] == 'B') {
                base = 2;
                digits = clean[2..];
            } else if (clean[1] == 'o' or clean[1] == 'O') {
                base = 8;
                digits = clean[2..];
            }
        }
        if (std.fmt.parseInt(i64, digits, base)) |iv| {
            return Value.makeInt(iv);
        } else |err| {
            if (err == error.Overflow) {
                var m = try std.math.big.int.Managed.init(allocator);
                try m.setString(base, digits);
                const bn = try value_mod.PyBigInt.initFromManaged(allocator, m);
                bn.gc.immortal = true;
                return .{ .bignum = bn };
            }
            return err;
        }
    }

    fn parseFloatStrip(allocator: Allocator, lex: []const u8) !f64 {
        if (std.mem.indexOfScalar(u8, lex, '_') == null) {
            return std.fmt.parseFloat(f64, lex);
        }
        const clean = try allocator.alloc(u8, lex.len);
        var len: usize = 0;
        for (lex) |c| {
            if (c != '_') {
                clean[len] = c;
                len += 1;
            }
        }
        return std.fmt.parseFloat(f64, clean[0..len]);
    }

    fn parseCompClauses(self: *Parser) anyerror![]ast_mod.CompClause {
        var clauses: std.ArrayList(ast_mod.CompClause) = .empty;
        while (true) {
            const target = try self.parseForTarget();
            _ = try self.consume(.kw_in, "Expected 'in' in comprehension");
            const iter = try self.parseOr();
            var conds: std.ArrayList(*Expr) = .empty;
            while (try self.match(.kw_if)) {
                try conds.append(self.allocator, try self.parseOr());
            }
            try clauses.append(self.allocator, .{
                .target = target,
                .iter = iter,
                .conditions = conds.items,
            });
            if (!try self.match(.kw_for)) break;
        }
        return clauses.items;
    }

    fn parsePrimary(self: *Parser) anyerror!*Expr {
        const node = try self.allocator.create(Expr);

        if (try self.match(.kw_yield)) {
            if (try self.match(.kw_from)) {
                const sub = try self.parseExpr();
                node.* = .{ .yield_from_expr = sub };
                return node;
            }
            var val: ?*Expr = null;
            if (!self.check(.newline) and !self.check(.rparen) and !self.check(.rbracket) and !self.check(.comma) and !self.check(.colon) and !self.check(.eof) and !self.check(.semicolon) and !self.check(.dedent)) {
                val = try self.parseTupleExprOrSingle();
            }
            node.* = .{ .yield_expr = val };
            return node;
        }

        if (try self.match(.kw_none)) {
            node.* = .{ .literal = .none };
            return node;
        }
        if (try self.match(.kw_true)) {
            node.* = .{ .literal = .{ .bool = true } };
            return node;
        }
        if (try self.match(.kw_false)) {
            node.* = .{ .literal = .{ .bool = false } };
            return node;
        }
        if (try self.match(.int_lit)) {
            const val = try parseIntLiteralValue(self.allocator, self.previous.lexeme);
            node.* = .{ .literal = val };
            return node;
        }
        if (try self.match(.float_lit)) {
            const f = try parseFloatStrip(self.allocator, self.previous.lexeme);
            node.* = .{ .literal = .{ .float = f } };
            return node;
        }
        if (try self.match(.imag_lit)) {
            const lex = self.previous.lexeme;
            const num_part = if (lex.len > 0) lex[0 .. lex.len - 1] else "0";
            const im = try parseFloatStrip(self.allocator, num_part);
            const c = try value_mod.PyComplex.create(self.allocator, 0.0, im);
            c.gc.immortal = true;
            node.* = .{ .literal = .{ .complex = c } };
            return node;
        }
        if (try self.match(.bytes_lit)) {
            const by = try value_mod.PyBytes.init(self.allocator, self.previous.lexeme, false);
            by.gc.immortal = true;
            node.* = .{ .literal = .{ .bytes = by } };
            return node;
        }
        if (try self.match(.string_lit)) {
            const s = try Value.makeImmortalString(self.allocator, self.previous.lexeme);
            node.* = .{ .literal = s };
            return node;
        }
        if (try self.match(.fstring_lit)) {
            const lex = self.previous.lexeme;
            var parts: std.ArrayList(ast_mod.FStringPart) = .empty;
            var lit_acc: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < lex.len) {
                if (lex[i] == '{') {
                    if (i + 1 < lex.len and lex[i + 1] == '{') {
                        try lit_acc.append(self.allocator, '{');
                        i += 2;
                        continue;
                    }
                    if (lit_acc.items.len > 0) {
                        try parts.append(self.allocator, .{ .literal = try lit_acc.toOwnedSlice(self.allocator) });
                    }
                    i += 1;
                    const expr_start = i;
                    var depth: usize = 1;
                    var spec_colon: ?usize = null;
                    var in_sq: bool = false;
                    var in_dq: bool = false;
                    while (i < lex.len and depth > 0) : (i += 1) {
                        const ch = lex[i];
                        if (ch == '\'' and !in_dq) in_sq = !in_sq else if (ch == '"' and !in_sq) in_dq = !in_dq;
                        if (!in_sq and !in_dq) {
                            if (ch == '{' or ch == '[' or ch == '(') depth += 1;
                            if (ch == '}' or ch == ']' or ch == ')') {
                                depth -= 1;
                                if (depth == 0) break;
                            } else if (ch == ':' and depth == 1 and spec_colon == null) {
                                spec_colon = i;
                            }
                        }
                    }
                    const expr_end = spec_colon orelse i;
                    const expr_str = lex[expr_start..expr_end];
                    const spec_str: ?[]const u8 = if (spec_colon) |sc| lex[sc + 1 .. i] else null;
                    if (i < lex.len and lex[i] == '}') i += 1;

                    var sub_parser = try Parser.init(self.allocator, expr_str);
                    defer sub_parser.deinit();
                    const parsed_expr = try sub_parser.parseExpr();
                    try parts.append(self.allocator, .{ .expr = .{ .node = parsed_expr, .spec = spec_str } });
                } else if (lex[i] == '}' and i + 1 < lex.len and lex[i + 1] == '}') {
                    try lit_acc.append(self.allocator, '}');
                    i += 2;
                } else {
                    try lit_acc.append(self.allocator, lex[i]);
                    i += 1;
                }
            }
            if (lit_acc.items.len > 0) {
                try parts.append(self.allocator, .{ .literal = try lit_acc.toOwnedSlice(self.allocator) });
            }
            node.* = .{ .f_string = .{ .parts = parts.items } };
            return node;
        }
        if (try self.match(.identifier)) {
            node.* = .{ .identifier = .{ .name = self.previous.lexeme } };
            return node;
        }

        // Parentheses: grouped expression, tuple, or generator expression
        if (try self.match(.lparen)) {
            if (try self.match(.rparen)) {
                node.* = .{ .tuple_expr = &[_]*Expr{} };
                return node;
            }

            const first = if (try self.match(.star)) blk: {
                const sn = try self.allocator.create(Expr);
                sn.* = .{ .starred = try self.parseExpr() };
                break :blk sn;
            } else try self.parseExpr();

            if (try self.match(.kw_for)) {
                const clauses = try self.parseCompClauses();
                _ = try self.consume(.rparen, "Expected ')' after generator expression");
                node.* = .{ .gen_expr = .{ .elt = first, .clauses = clauses } };
                return node;
            }

            if (try self.match(.comma)) {
                var items: std.ArrayList(*Expr) = .empty;
                try items.append(self.allocator, first);
                while (!self.check(.rparen)) {
                    const item = if (try self.match(.star)) blk: {
                        const sn = try self.allocator.create(Expr);
                        sn.* = .{ .starred = try self.parseExpr() };
                        break :blk sn;
                    } else try self.parseExpr();
                    try items.append(self.allocator, item);
                    if (!try self.match(.comma)) break;
                }
                _ = try self.consume(.rparen, "Expected ')' after tuple");
                node.* = .{ .tuple_expr = items.items };
                return node;
            }

            _ = try self.consume(.rparen, "Expected ')' after grouped expression");
            return first;
        }

        // List literal [*a, b, c] or list comprehension [x for ...]
        if (try self.match(.lbracket)) {
            if (try self.match(.rbracket)) {
                node.* = .{ .list_expr = &[_]*Expr{} };
                return node;
            }

            const first_item = if (try self.match(.star)) blk: {
                const sn = try self.allocator.create(Expr);
                sn.* = .{ .starred = try self.parseExpr() };
                break :blk sn;
            } else try self.parseExpr();

            if (first_item.* != .starred and try self.match(.kw_for)) {
                const clauses = try self.parseCompClauses();
                _ = try self.consume(.rbracket, "Expected ']' after list comprehension");
                node.* = .{
                    .list_comp = .{
                        .elt = first_item,
                        .clauses = clauses,
                    },
                };
                return node;
            }

            var items: std.ArrayList(*Expr) = .empty;
            try items.append(self.allocator, first_item);
            if (try self.match(.comma)) {
                while (!self.check(.rbracket)) {
                    const item = if (try self.match(.star)) blk: {
                        const sn = try self.allocator.create(Expr);
                        sn.* = .{ .starred = try self.parseExpr() };
                        break :blk sn;
                    } else try self.parseExpr();
                    try items.append(self.allocator, item);
                    if (!try self.match(.comma)) break;
                }
            }
            _ = try self.consume(.rbracket, "Expected ']' after list literal");
            node.* = .{ .list_expr = items.items };
            return node;
        }

        // Dict or Set literal / comprehension {k: v, **d, ...} or {a, *b, ...}
        if (try self.match(.lbrace)) {
            if (try self.match(.rbrace)) {
                node.* = .{ .dict_expr = .{ .keys = &[_]*Expr{}, .values = &[_]*Expr{}, .entries = &.{} } };
                return node;
            }

            if (try self.match(.star_star)) {
                const first_map = try self.parseExpr();
                var entries: std.ArrayList(ast_mod.DictEntryAst) = .empty;
                var keys: std.ArrayList(*Expr) = .empty;
                var values: std.ArrayList(*Expr) = .empty;
                try entries.append(self.allocator, .{ .key = null, .value = first_map });
                while (try self.match(.comma)) {
                    if (self.check(.rbrace)) break;
                    if (try self.match(.star_star)) {
                        try entries.append(self.allocator, .{ .key = null, .value = try self.parseExpr() });
                    } else {
                        const k = try self.parseExpr();
                        _ = try self.consume(.colon, "Expected ':' after dict key");
                        const v = try self.parseExpr();
                        try entries.append(self.allocator, .{ .key = k, .value = v });
                        try keys.append(self.allocator, k);
                        try values.append(self.allocator, v);
                    }
                }
                _ = try self.consume(.rbrace, "Expected '}' after dict literal");
                node.* = .{ .dict_expr = .{ .keys = keys.items, .values = values.items, .entries = entries.items } };
                return node;
            }

            const first_expr = if (try self.match(.star)) blk: {
                const sn = try self.allocator.create(Expr);
                sn.* = .{ .starred = try self.parseExpr() };
                break :blk sn;
            } else try self.parseExpr();

            if (first_expr.* != .starred and try self.match(.colon)) {
                const first_val = try self.parseExpr();
                if (try self.match(.kw_for)) {
                    const clauses = try self.parseCompClauses();
                    _ = try self.consume(.rbrace, "Expected '}' after dict comprehension");
                    node.* = .{ .dict_comp = .{ .key = first_expr, .value = first_val, .clauses = clauses } };
                    return node;
                }
                var entries: std.ArrayList(ast_mod.DictEntryAst) = .empty;
                var keys: std.ArrayList(*Expr) = .empty;
                var values: std.ArrayList(*Expr) = .empty;
                try entries.append(self.allocator, .{ .key = first_expr, .value = first_val });
                try keys.append(self.allocator, first_expr);
                try values.append(self.allocator, first_val);

                while (try self.match(.comma)) {
                    if (self.check(.rbrace)) break;
                    if (try self.match(.star_star)) {
                        try entries.append(self.allocator, .{ .key = null, .value = try self.parseExpr() });
                    } else {
                        const k = try self.parseExpr();
                        _ = try self.consume(.colon, "Expected ':' after dict key");
                        const v = try self.parseExpr();
                        try entries.append(self.allocator, .{ .key = k, .value = v });
                        try keys.append(self.allocator, k);
                        try values.append(self.allocator, v);
                    }
                }
                _ = try self.consume(.rbrace, "Expected '}' after dict literal");
                node.* = .{ .dict_expr = .{ .keys = keys.items, .values = values.items, .entries = entries.items } };
                return node;
            } else if (first_expr.* != .starred and try self.match(.kw_for)) {
                const clauses = try self.parseCompClauses();
                _ = try self.consume(.rbrace, "Expected '}' after set comprehension");
                node.* = .{ .set_comp = .{ .elt = first_expr, .clauses = clauses } };
                return node;
            } else {
                var items: std.ArrayList(*Expr) = .empty;
                try items.append(self.allocator, first_expr);
                while (try self.match(.comma)) {
                    if (self.check(.rbrace)) break;
                    const item = if (try self.match(.star)) blk: {
                        const sn = try self.allocator.create(Expr);
                        sn.* = .{ .starred = try self.parseExpr() };
                        break :blk sn;
                    } else try self.parseExpr();
                    try items.append(self.allocator, item);
                }
                _ = try self.consume(.rbrace, "Expected '}' after set literal");
                node.* = .{ .set_expr = items.items };
                return node;
            }
        }

        self.last_error = std.fmt.allocPrint(self.allocator, "unexpected token in primary expression: {s} ('{s}') at line {d}:{d}", .{
            @tagName(self.current.tag),
            self.current.lexeme,
            self.current.line,
            self.current.column,
        }) catch null;
        return error.ParseError;
    }
};
