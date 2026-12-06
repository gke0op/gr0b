//! zig_graph.zig — Native Zig 0.17.0 `std.zig.Ast` front end for `gr0b-code`.
//!
//! Parses `.zig` files with `std.zig.Ast.parse` (zero external dependencies; recovers across
//! partial syntax errors) and resolves symbols and edges across the whole repository:
//!   - Symbols (`<rel_path>::<Container.decl>`):
//!     * `struct`, `enum`, `union`, `opaque`, and `error` set declarations
//!     * Top-level `fn` and container-qualified `method`s (`src/common.zig::OutputBuffer.print`)
//!       with exact `firstToken..lastToken` line spans and whitespace-collapsed multi-line signatures
//!     * `test "..."`, `test ident`, and anonymous `test {}` blocks (`kind = "test"`)
//!     * Preceding `///` and container `//!` docstrings + body vocabulary for FTS5
//!   - Multi-file resolution (`confidence` tiers):
//!     * `same-file`: direct calls/references inside the same file or `Self` container
//!     * `imported`: `@import("...")` bindings (including conditional `if (...) @import(...)`,
//!       inline `@import("x.zig").fn()`, and `pub const` / `const` symbol & type re-exports)
//!     * `typed`: method calls resolved through parameter types (`out: *OutputBuffer`), `self`/`Self`,
//!       struct literals (`OutputBuffer{ ... }`), constructor/return types (`try MachOImage.parse(...)`),
//!       and typed container fields (`self.buf.writeAll(...)`)
//!     * `references` & `imports`: function pointers passed as values (`.read = FakeRepo.read`) and
//!       file-to-file `@import` edges.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const common = @import("common.zig");

pub const NONE = common.GRAPH_NONE;
pub const Chain = common.GraphChain;

pub const DefKind = enum {
    container,
    func,
    method,
    test_decl,
};

pub const ParamInfo = struct {
    name: []const u8,
    type_chain: Chain,
};

pub const FieldInfo = struct {
    name: []const u8,
    type_chain: Chain,
};

pub const Def = struct {
    name: []const u8,
    qual: []const u8,
    kind: DefKind,
    container_tag: []const u8 = "struct",
    is_pub: bool = false,
    parent: u32 = NONE,
    line_start: u32,
    line_end: u32,
    signature: []const u8,
    doc: []const u8 = "",
    params: []const ParamInfo = &.{},
    fields: []const FieldInfo = &.{},
    ret_type: Chain = &.{},
    terms: std.ArrayListUnmanaged([]const u8) = .empty,
};

pub const ImportBind = struct {
    scope: u32,
    name: []const u8,
    import_spec: []const u8,
    tail: Chain = &.{},
    line: u32,
};

pub const AliasBind = struct {
    scope: u32,
    name: []const u8,
    chain: Chain,
};

pub const LocalHint = struct {
    scope: u32,
    name: []const u8,
    chain: Chain,
    is_call: bool,
};

pub const Ref = struct {
    scope: u32,
    chain: Chain,
    /// Set when the receiver is an inline `@import("foo.zig").bar(...)`.
    inline_import: ?[]const u8 = null,
    is_call: bool,
    line: u32,
};

pub const RawFileImport = struct {
    import_spec: []const u8,
    line: u32,
};

pub const ZigFile = struct {
    rel_path: []const u8,
    n_lines: u32 = 1,
    doc: []const u8 = "",
    module_terms: std.ArrayListUnmanaged([]const u8) = .empty,
    defs: std.ArrayListUnmanaged(Def) = .empty,
    imports: std.ArrayListUnmanaged(ImportBind) = .empty,
    file_imports: std.ArrayListUnmanaged(RawFileImport) = .empty,
    aliases: std.ArrayListUnmanaged(AliasBind) = .empty,
    hints: std.ArrayListUnmanaged(LocalHint) = .empty,
    locals: std.StringHashMapUnmanaged(void) = .empty,
    refs: std.ArrayListUnmanaged(Ref) = .empty,

    // Built during resolve()
    child_map: std.StringHashMapUnmanaged(u32) = .empty,
    import_map: std.StringHashMapUnmanaged(u32) = .empty,
    alias_map: std.StringHashMapUnmanaged(u32) = .empty,
    hint_map: std.StringHashMapUnmanaged(u32) = .empty,
    field_map: std.StringHashMapUnmanaged(Chain) = .empty,
    param_map: std.StringHashMapUnmanaged(Chain) = .empty,
};

pub const OutSymbol = common.GraphSymbol;
pub const OutEdge = common.GraphEdge;

pub const Stats = struct {
    files: usize = 0,
    call_sites: usize = 0,
    calls_same_file: usize = 0,
    calls_imported: usize = 0,
    calls_typed: usize = 0,
    calls_unresolved: usize = 0,
    references: usize = 0,
    imports: usize = 0,
};

// ── Keys & String Helpers ────────────────────────────────────────────────────

const KeyBuf = common.GraphKeyBuf;
const scopeKey = common.scopeKey;
const lookupKey = common.lookupScopeKey;

fn buildLineStarts(a: Allocator, src: []const u8) ![]u32 {
    var starts: std.ArrayListUnmanaged(u32) = .empty;
    try starts.append(a, 0);
    for (src, 0..) |ch, i| {
        if (ch == '\n') try starts.append(a, @intCast(i + 1));
    }
    return starts.toOwnedSlice(a);
}

fn byteToLine(line_starts: []const u32, offset: u32) u32 {
    var lo: usize = 0;
    var hi: usize = line_starts.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (line_starts[mid] <= offset) lo = mid else hi = mid;
    }
    return @intCast(lo + 1);
}

fn unquoteZigIdent(raw: []const u8) []const u8 {
    if (raw.len >= 4 and std.mem.startsWith(u8, raw, "@\"") and raw[raw.len - 1] == '"') {
        return raw[2 .. raw.len - 1];
    }
    return raw;
}

fn unquoteStringLiteral(a: Allocator, raw: []const u8) ![]const u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return raw;
    const inner = raw[1 .. raw.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '\\') == null) return try a.dupe(u8, inner);
    return std.zig.string_literal.parseAlloc(a, raw) catch try a.dupe(u8, inner);
}

const zig_noise_words = [_][]const u8{
    "const",       "var",      "pub",    "return", "try",     "catch",    "orelse",
    "defer",       "errdefer", "switch", "while",  "for",     "break",    "continue",
    "unreachable", "comptime", "inline", "extern", "export",  "struct",   "enum",
    "union",       "opaque",   "error",  "true",   "false",   "null",     "undefined",
    "void",        "bool",     "usize",  "isize",  "anytype", "anyerror", "noreturn",
    "type",        "u8",       "u16",    "u32",    "u64",     "i8",       "i16",
    "i32",         "i64",      "f32",    "f64",    "c_int",   "c_uint",   "c_long",
    "self",        "Self",     "alloc",  "gpa",    "std",     "mem",      "fmt",
    "testing",     "debug",
};

fn isNoiseTerm(w: []const u8) bool {
    return w.len < 3 or w.len > 64 or common.inStrList(&zig_noise_words, w);
}

const zig_primitives = [_][]const u8{
    "bool",         "void",           "noreturn", "type",   "anyerror", "anytype",    "anyopaque",
    "usize",        "isize",          "u1",       "u2",     "u4",       "u8",         "u16",
    "u32",          "u64",            "u128",     "i8",     "i16",      "i32",        "i64",
    "i128",         "f16",            "f32",      "f64",    "f128",     "c_char",     "c_short",
    "c_ushort",     "c_int",          "c_uint",   "c_long", "c_ulong",  "c_longlong", "c_ulonglong",
    "comptime_int", "comptime_float",
};

fn isPrimitiveType(name: []const u8) bool {
    return common.inStrList(&zig_primitives, name);
}

fn chainHasCall(ch: Chain) bool {
    return common.inStrList(ch, "()");
}

fn joinTerms(a: Allocator, terms: []const []const u8) ![]const u8 {
    if (terms.len == 0) return "";
    var all: std.ArrayListUnmanaged([]const u8) = .empty;
    for (terms) |t| if (!isNoiseTerm(t)) try all.append(a, t);
    return common.sortDedupSpaceJoined(a, all.items);
}

// ── Per-File AST Extractor ───────────────────────────────────────────────────

const FileExtractor = struct {
    a: Allocator,
    tmp: Allocator,
    tree: *const Ast,
    line_starts: []const u32,
    f: *ZigFile,

    fn tokLine(self: *const FileExtractor, tok: Ast.TokenIndex) u32 {
        if (tok >= self.tree.tokens.len) return self.f.n_lines;
        return byteToLine(self.line_starts, self.tree.tokenStart(tok));
    }

    fn tokEndLine(self: *const FileExtractor, tok: Ast.TokenIndex) u32 {
        if (tok >= self.tree.tokens.len) return self.f.n_lines;
        const sl = self.tree.tokenSlice(tok);
        const start = self.tree.tokenStart(tok);
        const end_byte: u32 = if (sl.len > 0) start + @as(u32, @intCast(sl.len - 1)) else start;
        return byteToLine(self.line_starts, end_byte);
    }

    fn identSlice(self: *const FileExtractor, tok: Ast.TokenIndex) ![]const u8 {
        return try self.a.dupe(u8, unquoteZigIdent(self.tree.tokenSlice(tok)));
    }

    fn qualName(self: *const FileExtractor, parent: u32, name: []const u8) ![]const u8 {
        return if (parent == NONE) name else std.fmt.allocPrint(self.a, "{s}.{s}", .{ self.f.defs.items[parent].qual, name });
    }

    fn sigSpan(self: *const FileExtractor, first_tok: Ast.TokenIndex, end_tok: Ast.TokenIndex, max_len: usize) ![]const u8 {
        const s = self.tree.tokenStart(first_tok);
        const e = self.tree.tokenStart(end_tok) + @as(u32, @intCast(self.tree.tokenSlice(end_tok).len));
        return common.collapseSignatureWs(self.a, self.tree.source[s..e], max_len, true);
    }

    fn joinDocTokens(self: *const FileExtractor, start_tok: Ast.TokenIndex, end_tok: Ast.TokenIndex, prefix: []const u8) ![]const u8 {
        if (start_tok >= end_tok) return "";
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        var ti = start_tok;
        while (ti < end_tok) : (ti += 1) {
            const raw = self.tree.tokenSlice(ti);
            const body = if (std.mem.startsWith(u8, raw, prefix)) std.mem.trim(u8, raw[prefix.len..], " \t\r") else raw;
            if (body.len == 0) continue;
            if (buf.items.len > 0) try buf.append(self.a, ' ');
            try buf.appendSlice(self.a, body);
            if (buf.items.len >= 1600) break;
        }
        return buf.toOwnedSlice(self.a);
    }

    fn precedingDocComment(self: *const FileExtractor, first_tok: Ast.TokenIndex) ![]const u8 {
        var s = first_tok;
        while (s > 0 and self.tree.tokenTag(s - 1) == .doc_comment) s -= 1;
        return self.joinDocTokens(s, first_tok, "///");
    }

    fn containerInnerDocComment(self: *const FileExtractor, start_tok: Ast.TokenIndex) ![]const u8 {
        var e = start_tok;
        while (e < self.tree.tokens.len and self.tree.tokenTag(e) == .container_doc_comment) e += 1;
        return self.joinDocTokens(start_tok, e, "//!");
    }

    fn collectTokensTerms(self: *FileExtractor, first_tok: Ast.TokenIndex, last_tok: Ast.TokenIndex, scope: u32) !void {
        const list = if (scope == NONE) &self.f.module_terms else &self.f.defs.items[scope].terms;
        if (first_tok >= self.tree.tokens.len) return;
        const end_tok = @min(last_tok, @as(u32, @intCast(self.tree.tokens.len - 1)));
        const byte_start = self.tree.tokenStart(first_tok);
        const byte_end = self.tree.tokenStart(end_tok) + @as(u32, @intCast(self.tree.tokenSlice(end_tok).len));
        const raw = self.tree.source[byte_start..@min(byte_end, @as(u32, @intCast(self.tree.source.len)))];
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.tmp);
        var i: usize = 0;
        while (i < raw.len) {
            if (!(std.ascii.isAlphabetic(raw[i]) or raw[i] == '_')) {
                i += 1;
                continue;
            }
            const ws = i;
            while (i < raw.len and (std.ascii.isAlphanumeric(raw[i]) or raw[i] == '_')) : (i += 1) {}
            const w = raw[ws..i];
            if (!isNoiseTerm(w)) {
                const gop = try seen.getOrPut(self.tmp, w);
                if (!gop.found_existing) try list.append(self.a, try self.a.dupe(u8, w));
            }
        }
    }

    /// Unwraps pointer (`*T`, `[]T`), optional (`?T`), error union (`E!T`), and parentheses
    /// from a type expression, returning the underlying identifier/field chain (e.g. `common.OutputBuffer`).
    fn extractTypeChain(self: *const FileExtractor, node_in: Ast.Node.Index) !Chain {
        var n = node_in;
        var guard: usize = 0;
        while (guard < 16) : (guard += 1) {
            switch (self.tree.nodeTag(n)) {
                .optional_type => n = self.tree.nodeData(n).node,
                .error_union => n = self.tree.nodeData(n).node_and_node[1],
                .grouped_expression => n = self.tree.nodeData(n).node_and_token[0],
                .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                    if (self.tree.fullPtrType(n)) |pt| {
                        n = pt.ast.child_type;
                    } else break;
                },
                else => break,
            }
        }
        // `@This()` resolves to `"@This"` sentinel so enclosing container resolves it.
        switch (self.tree.nodeTag(n)) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const bname = self.tree.tokenSlice(self.tree.nodeMainToken(n));
                if (std.mem.eql(u8, bname, "@This")) {
                    const out = try self.a.alloc([]const u8, 1);
                    out[0] = "@This";
                    return out;
                }
                return &.{};
            },
            else => {},
        }
        const ch = try self.extractExprChain(n);
        if (ch.len == 1 and isPrimitiveType(ch[0])) return &.{};
        return ch;
    }

    /// Reads `a.b.c` (unwrapping `.*`, `.?`, `&`, parentheses) when `node` is a pure chain.
    /// Also supports call-result chains `makeFoo().bar` -> `["makeFoo", "()", "bar"]`.
    fn extractExprChain(self: *const FileExtractor, node_in: Ast.Node.Index) !Chain {
        var parts_rev: std.ArrayListUnmanaged([]const u8) = .empty;
        defer parts_rev.deinit(self.tmp);

        var n = node_in;
        var guard: usize = 0;
        while (guard < 24) : (guard += 1) {
            switch (self.tree.nodeTag(n)) {
                .identifier => {
                    const nm = try self.identSlice(self.tree.nodeMainToken(n));
                    try parts_rev.append(self.tmp, nm);
                    break;
                },
                .field_access => {
                    const lhs, const field_tok = self.tree.nodeData(n).node_and_token;
                    try parts_rev.append(self.tmp, try self.identSlice(field_tok));
                    n = lhs;
                },
                .deref => n = self.tree.nodeData(n).node,
                .unwrap_optional => n = self.tree.nodeData(n).node_and_token[0],
                .address_of, .@"try", .@"comptime", .@"nosuspend" => n = self.tree.nodeData(n).node,
                .grouped_expression => n = self.tree.nodeData(n).node_and_token[0],
                .call, .call_comma, .call_one, .call_one_comma => {
                    var call_buf: [1]Ast.Node.Index = undefined;
                    const call = self.tree.fullCall(&call_buf, n) orelse return &.{};
                    try parts_rev.append(self.tmp, "()");
                    n = call.ast.fn_expr;
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const bname = self.tree.tokenSlice(self.tree.nodeMainToken(n));
                    if (std.mem.eql(u8, bname, "@This")) {
                        try parts_rev.append(self.tmp, "@This");
                        break;
                    }
                    return &.{};
                },
                else => return &.{},
            }
        }
        if (parts_rev.items.len == 0) return &.{};
        const out = try self.a.alloc([]const u8, parts_rev.items.len);
        for (parts_rev.items, 0..) |item, idx| {
            out[parts_rev.items.len - 1 - idx] = item;
        }
        return out;
    }

    /// Detects `@import("foo.zig")`, `@import("foo.zig").Bar`, or `if (cond) @import("foo.zig") else ...`.
    fn extractImportExpr(self: *FileExtractor, node_in: Ast.Node.Index) !?struct { spec: []const u8, tail: Chain, line: u32 } {
        var tail_rev: std.ArrayListUnmanaged([]const u8) = .empty;
        defer tail_rev.deinit(self.tmp);

        var n = node_in;
        var guard: usize = 0;
        while (guard < 16) : (guard += 1) {
            switch (self.tree.nodeTag(n)) {
                .field_access => {
                    const lhs, const ftok = self.tree.nodeData(n).node_and_token;
                    try tail_rev.append(self.tmp, try self.identSlice(ftok));
                    n = lhs;
                },
                .grouped_expression => n = self.tree.nodeData(n).node_and_token[0],
                .if_simple, .@"if" => {
                    const fif = self.tree.fullIf(n) orelse return null;
                    if (try self.extractImportExpr(fif.ast.then_expr)) |hit| {
                        return hit;
                    }
                    if (fif.ast.else_expr.unwrap()) |el| {
                        return try self.extractImportExpr(el);
                    }
                    return null;
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const main_tok = self.tree.nodeMainToken(n);
                    if (!std.mem.eql(u8, self.tree.tokenSlice(main_tok), "@import")) return null;
                    var bbuf: [2]Ast.Node.Index = undefined;
                    const params = self.tree.builtinCallParams(&bbuf, n) orelse return null;
                    if (params.len != 1 or self.tree.nodeTag(params[0]) != .string_literal) return null;
                    const raw_str = self.tree.tokenSlice(self.tree.nodeMainToken(params[0]));
                    const spec = try unquoteStringLiteral(self.a, raw_str);
                    const tail = try self.a.alloc([]const u8, tail_rev.items.len);
                    for (tail_rev.items, 0..) |it, idx| tail[tail_rev.items.len - 1 - idx] = it;
                    return .{ .spec = spec, .tail = tail, .line = self.tokLine(main_tok) };
                },
                else => return null,
            }
        }
        return null;
    }

    /// Unwraps `try`, `catch`, `orelse`, `&`, and parentheses around an initializer RHS.
    fn unwrapInitRhs(self: *const FileExtractor, node_in: Ast.Node.Index) Ast.Node.Index {
        var n = node_in;
        var guard: usize = 0;
        while (guard < 12) : (guard += 1) {
            switch (self.tree.nodeTag(n)) {
                .@"try", .address_of, .@"comptime", .@"nosuspend" => n = self.tree.nodeData(n).node,
                .@"catch", .@"orelse" => n = self.tree.nodeData(n).node_and_node[0],
                .grouped_expression => n = self.tree.nodeData(n).node_and_token[0],
                else => break,
            }
        }
        return n;
    }

    fn recordRawImport(self: *FileExtractor, spec: []const u8, line: u32) !void {
        for (self.f.file_imports.items) |existing| {
            if (std.mem.eql(u8, existing.import_spec, spec)) return;
        }
        try self.f.file_imports.append(self.a, .{ .import_spec = spec, .line = line });
    }

    fn walkContainer(self: *FileExtractor, members: []const Ast.Node.Index, parent: u32) anyerror!void {
        var fn_buf: [1]Ast.Node.Index = undefined;

        for (members) |decl| {
            switch (self.tree.nodeTag(decl)) {
                .fn_decl => {
                    const proto = self.tree.fullFnProto(&fn_buf, decl) orelse continue;
                    const name_tok = proto.name_token orelse continue;
                    const name = try self.identSlice(name_tok);
                    const first_tok = self.tree.firstToken(decl);
                    const last_tok = self.tree.lastToken(decl);
                    const sig = try self.sigSpan(proto.firstToken(), self.tree.lastToken(proto.ast.proto_node), 420);

                    var params_list: std.ArrayListUnmanaged(ParamInfo) = .empty;
                    var pit = proto.iterate(self.tree);
                    while (pit.next()) |param| {
                        const ptok = param.name_token orelse continue;
                        const pname = try self.identSlice(ptok);
                        var tchain: Chain = &.{};
                        if (param.type_expr) |texpr| {
                            tchain = try self.extractTypeChain(texpr);
                        } else if (parent != NONE and std.mem.eql(u8, pname, "self")) {
                            const self_ch = try self.a.alloc([]const u8, 1);
                            self_ch[0] = "@This";
                            tchain = self_ch;
                        }
                        try params_list.append(self.a, .{ .name = pname, .type_chain = tchain });
                    }

                    const idx: u32 = @intCast(self.f.defs.items.len);
                    try self.f.defs.append(self.a, .{
                        .name = name,
                        .qual = try self.qualName(parent, name),
                        .kind = if (parent != NONE) .method else .func,
                        .is_pub = proto.visib_token != null,
                        .parent = parent,
                        .line_start = self.tokLine(first_tok),
                        .line_end = self.tokEndLine(last_tok),
                        .signature = sig,
                        .doc = try self.precedingDocComment(first_tok),
                        .params = try params_list.toOwnedSlice(self.a),
                        .ret_type = if (proto.ast.return_type.unwrap()) |rt| try self.extractTypeChain(rt) else &.{},
                    });
                    for (self.f.defs.items[idx].params) |p| {
                        try self.f.locals.put(self.a, try scopeKey(self.a, idx, p.name), {});
                    }
                    const body_node = self.tree.nodeData(decl).node_and_node[1];
                    try self.collectTokensTerms(self.tree.firstToken(body_node), last_tok, idx);
                    try self.walkStmtOrExpr(body_node, idx);
                },

                .test_decl => {
                    const opt_name_tok, const block_node = self.tree.nodeData(decl).opt_token_and_node;
                    const first_tok = self.tree.firstToken(decl);
                    const last_tok = self.tree.lastToken(decl);
                    const l_start = self.tokLine(first_tok);
                    const test_name = if (opt_name_tok.unwrap()) |ntok|
                        (if (self.tree.tokenTag(ntok) == .string_literal) try unquoteStringLiteral(self.a, self.tree.tokenSlice(ntok)) else try self.identSlice(ntok))
                    else
                        try std.fmt.allocPrint(self.a, "test@{d}", .{l_start});

                    const sig_end_tok = if (opt_name_tok.unwrap()) |nt| nt else self.tree.nodeMainToken(decl);
                    const idx: u32 = @intCast(self.f.defs.items.len);
                    try self.f.defs.append(self.a, .{
                        .name = test_name,
                        .qual = try self.qualName(parent, test_name),
                        .kind = .test_decl,
                        .parent = parent,
                        .line_start = l_start,
                        .line_end = self.tokEndLine(last_tok),
                        .signature = try self.sigSpan(first_tok, sig_end_tok, 240),
                    });
                    try self.collectTokensTerms(self.tree.firstToken(block_node), last_tok, idx);
                    try self.walkStmtOrExpr(block_node, idx);
                },

                .global_var_decl, .simple_var_decl, .local_var_decl, .aligned_var_decl => {
                    try self.handleVarDecl(decl, parent, false);
                },

                .container_field_init, .container_field_align, .container_field => {
                    if (parent != NONE) {
                        if (self.tree.fullContainerField(decl)) |cf| {
                            if (!cf.ast.tuple_like and self.tree.tokenTag(cf.ast.main_token) == .identifier) {
                                const fname = try self.identSlice(cf.ast.main_token);
                                if (cf.ast.type_expr.unwrap()) |tnode| {
                                    const tchain = try self.extractTypeChain(tnode);
                                    if (tchain.len > 0) {
                                        const key = try scopeKey(self.a, parent, fname);
                                        try self.f.field_map.put(self.a, key, tchain);
                                    }
                                }
                                if (cf.ast.value_expr.unwrap()) |vnode| {
                                    try self.walkExpr(vnode, parent, false);
                                }
                            }
                        }
                    }
                },

                .@"comptime" => {
                    const inner = self.tree.nodeData(decl).node;
                    try self.walkStmtOrExpr(inner, parent);
                },

                else => {},
            }
        }
    }

    fn handleVarDecl(self: *FileExtractor, decl: Ast.Node.Index, scope: u32, is_local: bool) anyerror!void {
        const vd = self.tree.fullVarDecl(decl) orelse return;
        const name_tok = vd.ast.mut_token + 1;
        if (self.tree.tokenTag(name_tok) != .identifier) return;
        const vname = try self.identSlice(name_tok);
        const is_const = self.tree.tokenTag(vd.ast.mut_token) == .keyword_const;

        if (is_local or scope == NONE) {
            try self.f.locals.put(self.a, try scopeKey(self.a, scope, vname), {});
        }

        const init_node = vd.ast.init_node.unwrap() orelse {
            if (vd.ast.type_node.unwrap()) |tnode| {
                const tchain = try self.extractTypeChain(tnode);
                if (tchain.len > 0) try self.f.hints.append(self.a, .{ .scope = scope, .name = vname, .chain = tchain, .is_call = false });
            }
            return;
        };

        if (!is_local) {
            var cont_buf: [2]Ast.Node.Index = undefined;
            if (self.tree.fullContainerDecl(&cont_buf, init_node)) |cd| {
                const ctag: []const u8 = switch (self.tree.tokenTag(cd.ast.main_token)) {
                    .keyword_enum => "enum",
                    .keyword_union => "union",
                    .keyword_opaque => "opaque",
                    else => "struct",
                };
                const first_tok = self.tree.firstToken(decl);
                const last_tok = self.tree.lastToken(decl);
                var doc = try self.precedingDocComment(first_tok);
                if (doc.len == 0) {
                    var lbrace = cd.ast.main_token + 1;
                    while (lbrace < last_tok and self.tree.tokenTag(lbrace) != .l_brace) : (lbrace += 1) {}
                    if (lbrace + 1 < last_tok) doc = try self.containerInnerDocComment(lbrace + 1);
                }
                const idx: u32 = @intCast(self.f.defs.items.len);
                try self.f.defs.append(self.a, .{
                    .name = vname,
                    .qual = try self.qualName(scope, vname),
                    .kind = .container,
                    .container_tag = ctag,
                    .is_pub = vd.visib_token != null,
                    .parent = scope,
                    .line_start = self.tokLine(first_tok),
                    .line_end = self.tokEndLine(last_tok),
                    .signature = try self.sigSpan(first_tok, cd.ast.main_token, 240),
                    .doc = doc,
                });
                if (cd.ast.arg.unwrap()) |arg_node| try self.walkExpr(arg_node, idx, false);
                try self.walkContainer(cd.ast.members, idx);
                return;
            }
        }

        if (is_const) {
            if (try self.extractImportExpr(init_node)) |imp| {
                try self.recordRawImport(imp.spec, imp.line);
                try self.f.imports.append(self.a, .{ .scope = scope, .name = vname, .import_spec = imp.spec, .tail = imp.tail, .line = imp.line });
                return;
            }
        }

        if (is_const or is_local) {
            const chain = try self.extractExprChain(self.unwrapInitRhs(init_node));
            if (chain.len > 0 and !chainHasCall(chain)) {
                try self.f.aliases.append(self.a, .{ .scope = scope, .name = vname, .chain = chain });
            }
        }

        try self.recordVarTypeHint(vname, scope, vd.ast.type_node, init_node);
        try self.walkExpr(init_node, scope, false);
    }

    fn recordVarTypeHint(self: *FileExtractor, vname: []const u8, scope: u32, type_opt: Ast.Node.OptionalIndex, init_node: Ast.Node.Index) !void {
        if (type_opt.unwrap()) |tnode| {
            const tchain = try self.extractTypeChain(tnode);
            if (tchain.len > 0) {
                try self.f.hints.append(self.a, .{ .scope = scope, .name = vname, .chain = tchain, .is_call = false });
                return;
            }
        }
        const rhs = self.unwrapInitRhs(init_node);
        var sbuf: [2]Ast.Node.Index = undefined;
        if (self.tree.fullStructInit(&sbuf, rhs)) |si| {
            if (si.ast.type_expr.unwrap()) |texpr| {
                const tchain = try self.extractTypeChain(texpr);
                if (tchain.len > 0) {
                    try self.f.hints.append(self.a, .{ .scope = scope, .name = vname, .chain = tchain, .is_call = false });
                    return;
                }
            }
        }
        var cbuf: [1]Ast.Node.Index = undefined;
        if (self.tree.fullCall(&cbuf, rhs)) |call| {
            const fn_ch = try self.extractExprChain(call.ast.fn_expr);
            if (fn_ch.len > 0 and !chainHasCall(fn_ch)) {
                try self.f.hints.append(self.a, .{ .scope = scope, .name = vname, .chain = fn_ch, .is_call = true });
            }
        }
    }

    fn bindPayloadHint(self: *FileExtractor, payload_opt: ?Ast.TokenIndex, cond_expr: Ast.Node.Index, scope: u32) !void {
        const pt = payload_opt orelse return;
        const actual = if (self.tree.tokenTag(pt) == .asterisk) pt + 1 else pt;
        if (self.tree.tokenTag(actual) != .identifier) return;
        const pname = try self.identSlice(actual);
        try self.f.locals.put(self.a, try scopeKey(self.a, scope, pname), {});
        const cond_ch = try self.extractExprChain(self.unwrapInitRhs(cond_expr));
        if (cond_ch.len > 0 and !chainHasCall(cond_ch)) {
            try self.f.aliases.append(self.a, .{ .scope = scope, .name = pname, .chain = cond_ch });
        }
        try self.recordVarTypeHint(pname, scope, .none, cond_expr);
    }

    fn walkStmtOrExpr(self: *FileExtractor, node: Ast.Node.Index, scope: u32) anyerror!void {
        var blk_buf: [2]Ast.Node.Index = undefined;
        if (self.tree.blockStatements(&blk_buf, node)) |stmts| {
            for (stmts) |st| try self.walkStmtOrExpr(st, scope);
            return;
        }
        switch (self.tree.nodeTag(node)) {
            .local_var_decl, .simple_var_decl, .aligned_var_decl, .global_var_decl => {
                try self.handleVarDecl(node, scope, true);
            },
            .assign_destructure => {
                const ad = self.tree.assignDestructure(node);
                for (ad.ast.variables) |vn| {
                    switch (self.tree.nodeTag(vn)) {
                        .local_var_decl, .simple_var_decl, .aligned_var_decl, .global_var_decl => {
                            if (self.tree.fullVarDecl(vn)) |vd| {
                                const ntok = vd.ast.mut_token + 1;
                                if (self.tree.tokenTag(ntok) == .identifier) {
                                    try self.f.locals.put(self.a, try scopeKey(self.a, scope, try self.identSlice(ntok)), {});
                                }
                            }
                        },
                        else => {},
                    }
                }
                try self.walkExpr(ad.ast.value_expr, scope, false);
            },
            .assign,
            .assign_mul,
            .assign_div,
            .assign_mod,
            .assign_add,
            .assign_sub,
            .assign_shl,
            .assign_shl_sat,
            .assign_shr,
            .assign_bit_and,
            .assign_bit_xor,
            .assign_bit_or,
            .assign_mul_wrap,
            .assign_add_wrap,
            .assign_sub_wrap,
            .assign_mul_sat,
            .assign_add_sat,
            .assign_sub_sat,
            => {
                const lhs, const rhs = self.tree.nodeData(node).node_and_node;
                try self.walkLhs(lhs, scope);
                try self.walkExpr(rhs, scope, false);
            },
            else => try self.walkExpr(node, scope, false),
        }
    }

    /// Walks assignment LHS so index expressions `arr[foo()] = x` or `bar().field = x` record calls,
    /// without treating the assigned target variable itself as a value reference.
    fn walkLhs(self: *FileExtractor, node: Ast.Node.Index, scope: u32) anyerror!void {
        switch (self.tree.nodeTag(node)) {
            .identifier => return,
            .field_access => {
                const lhs, _ = self.tree.nodeData(node).node_and_token;
                try self.walkLhs(lhs, scope);
            },
            .deref => try self.walkLhs(self.tree.nodeData(node).node, scope),
            .unwrap_optional => try self.walkLhs(self.tree.nodeData(node).node_and_token[0], scope),
            .array_access => {
                const arr, const idx = self.tree.nodeData(node).node_and_node;
                try self.walkLhs(arr, scope);
                try self.walkExpr(idx, scope, false);
            },
            else => try self.walkExpr(node, scope, false),
        }
    }

    fn walkSubCallsInChain(self: *FileExtractor, node: Ast.Node.Index, scope: u32) anyerror!void {
        switch (self.tree.nodeTag(node)) {
            .field_access, .unwrap_optional => {
                const lhs, _ = self.tree.nodeData(node).node_and_token;
                try self.walkSubCallsInChain(lhs, scope);
            },
            .deref, .address_of, .@"try", .@"comptime", .@"nosuspend" => {
                try self.walkSubCallsInChain(self.tree.nodeData(node).node, scope);
            },
            .grouped_expression => {
                try self.walkSubCallsInChain(self.tree.nodeData(node).node_and_token[0], scope);
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                try self.walkExpr(node, scope, false);
            },
            else => {},
        }
    }

    /// `in_chain` is true when walking the LHS of a `.field_access` that is already recorded as a
    /// whole chain, preventing intermediate prefixes `a` and `a.b` of `a.b.c` from duplicating refs.
    fn walkExpr(self: *FileExtractor, node: Ast.Node.Index, scope: u32, in_chain: bool) anyerror!void {
        var blk_buf: [2]Ast.Node.Index = undefined;
        if (self.tree.blockStatements(&blk_buf, node)) |stmts| {
            for (stmts) |st| try self.walkStmtOrExpr(st, scope);
            return;
        }

        var call_buf: [1]Ast.Node.Index = undefined;
        if (self.tree.fullCall(&call_buf, node)) |call| {
            const call_line = self.tokLine(call.ast.lparen);
            // 1. Inline `@import("schema.zig").ensureSchema(db)`
            if (try self.extractImportExpr(call.ast.fn_expr)) |imp| {
                try self.recordRawImport(imp.spec, imp.line);
                if (imp.tail.len > 0) {
                    try self.f.refs.append(self.a, .{
                        .scope = scope,
                        .chain = imp.tail,
                        .inline_import = imp.spec,
                        .is_call = true,
                        .line = call_line,
                    });
                }
            } else {
                const ch = try self.extractExprChain(call.ast.fn_expr);
                if (ch.len > 0) {
                    try self.f.refs.append(self.a, .{
                        .scope = scope,
                        .chain = ch,
                        .is_call = true,
                        .line = call_line,
                    });
                    // If `fn_expr` had nested calls (`make().run()`), also visit `make()`!
                    try self.walkSubCallsInChain(call.ast.fn_expr, scope);
                } else {
                    try self.walkExpr(call.ast.fn_expr, scope, false);
                }
            }
            for (call.ast.params) |arg| try self.walkExpr(arg, scope, false);
            return;
        }

        switch (self.tree.nodeTag(node)) {
            .identifier => {
                if (!in_chain) {
                    const tok = self.tree.nodeMainToken(node);
                    const nm = try self.identSlice(tok);
                    if (!isPrimitiveType(nm) and !std.mem.eql(u8, nm, "self") and !std.mem.eql(u8, nm, "_")) {
                        const one = try self.a.alloc([]const u8, 1);
                        one[0] = nm;
                        try self.f.refs.append(self.a, .{
                            .scope = scope,
                            .chain = one,
                            .is_call = false,
                            .line = self.tokLine(tok),
                        });
                    }
                }
            },

            .field_access => {
                if (!in_chain) {
                    if (try self.extractImportExpr(node)) |imp| {
                        try self.recordRawImport(imp.spec, imp.line);
                        if (imp.tail.len > 0) {
                            try self.f.refs.append(self.a, .{
                                .scope = scope,
                                .chain = imp.tail,
                                .inline_import = imp.spec,
                                .is_call = false,
                                .line = imp.line,
                            });
                        }
                        return;
                    }
                    const ch = try self.extractExprChain(node);
                    if (ch.len > 0) {
                        _, const ftok = self.tree.nodeData(node).node_and_token;
                        try self.f.refs.append(self.a, .{
                            .scope = scope,
                            .chain = ch,
                            .is_call = false,
                            .line = self.tokLine(ftok),
                        });
                        try self.walkSubCallsInChain(node, scope);
                        return;
                    }
                }
                const lhs, _ = self.tree.nodeData(node).node_and_token;
                try self.walkExpr(lhs, scope, true);
            },

            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const main_tok = self.tree.nodeMainToken(node);
                const bname = self.tree.tokenSlice(main_tok);
                var bbuf: [2]Ast.Node.Index = undefined;
                if (self.tree.builtinCallParams(&bbuf, node)) |params| {
                    if (std.mem.eql(u8, bname, "@import") and params.len == 1 and self.tree.nodeTag(params[0]) == .string_literal) {
                        const raw = self.tree.tokenSlice(self.tree.nodeMainToken(params[0]));
                        const spec = try unquoteStringLiteral(self.a, raw);
                        try self.recordRawImport(spec, self.tokLine(main_tok));
                        return;
                    }
                    for (params) |p| try self.walkExpr(p, scope, false);
                }
            },

            .if_simple, .@"if" => {
                if (self.tree.fullIf(node)) |fif| {
                    try self.bindPayloadHint(fif.payload_token, fif.ast.cond_expr, scope);
                    try self.walkExpr(fif.ast.cond_expr, scope, false);
                    try self.walkStmtOrExpr(fif.ast.then_expr, scope);
                    if (fif.ast.else_expr.unwrap()) |el| try self.walkStmtOrExpr(el, scope);
                }
            },

            .while_simple, .while_cont, .@"while" => {
                if (self.tree.fullWhile(node)) |wh| {
                    try self.bindPayloadHint(wh.payload_token, wh.ast.cond_expr, scope);
                    try self.walkExpr(wh.ast.cond_expr, scope, false);
                    if (wh.ast.cont_expr.unwrap()) |ce| try self.walkStmtOrExpr(ce, scope);
                    try self.walkStmtOrExpr(wh.ast.then_expr, scope);
                    if (wh.ast.else_expr.unwrap()) |el| try self.walkStmtOrExpr(el, scope);
                }
            },

            .for_simple, .@"for" => {
                if (self.tree.fullFor(node)) |fo| {
                    for (fo.ast.inputs) |inp| try self.walkExpr(inp, scope, false);
                    try self.walkStmtOrExpr(fo.ast.then_expr, scope);
                    if (fo.ast.else_expr.unwrap()) |el| try self.walkStmtOrExpr(el, scope);
                }
            },

            .@"switch", .switch_comma => {
                if (self.tree.fullSwitch(node)) |sw| {
                    try self.walkExpr(sw.ast.condition, scope, false);
                    for (sw.ast.cases) |cs| {
                        if (self.tree.fullSwitchCase(cs)) |sc| {
                            for (sc.ast.values) |v| try self.walkExpr(v, scope, false);
                            try self.walkStmtOrExpr(sc.ast.target_expr, scope);
                        }
                    }
                }
            },

            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init,
            .struct_init_comma,
            => {
                var sbuf: [2]Ast.Node.Index = undefined;
                if (self.tree.fullStructInit(&sbuf, node)) |si| {
                    for (si.ast.fields) |fld| try self.walkExpr(fld, scope, false);
                }
            },

            .array_init_one,
            .array_init_one_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init,
            .array_init_comma,
            => {
                var abuf: [2]Ast.Node.Index = undefined;
                if (self.tree.fullArrayInit(&abuf, node)) |ai| {
                    if (ai.ast.type_expr.unwrap()) |te| try self.walkExpr(te, scope, false);
                    for (ai.ast.elements) |el| try self.walkExpr(el, scope, false);
                }
            },

            .slice_open, .slice, .slice_sentinel => {
                if (self.tree.fullSlice(node)) |sl| {
                    try self.walkExpr(sl.ast.sliced, scope, false);
                    try self.walkExpr(sl.ast.start, scope, false);
                    if (sl.ast.end.unwrap()) |en| try self.walkExpr(en, scope, false);
                    if (sl.ast.sentinel.unwrap()) |sn| try self.walkExpr(sn, scope, false);
                }
            },

            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                if (self.tree.fullPtrType(node)) |pt| {
                    try self.walkExpr(pt.ast.child_type, scope, false);
                }
            },

            .array_type, .array_type_sentinel => {
                if (self.tree.fullArrayType(node)) |at| {
                    try self.walkExpr(at.ast.elem_count, scope, false);
                    try self.walkExpr(at.ast.elem_type, scope, false);
                }
            },

            .@"return" => {
                if (self.tree.nodeData(node).opt_node.unwrap()) |rn| try self.walkExpr(rn, scope, false);
            },
            .@"break", .@"continue" => {
                _, const opt_rhs = self.tree.nodeData(node).opt_token_and_opt_node;
                if (opt_rhs.unwrap()) |rn| try self.walkExpr(rn, scope, false);
            },
            .for_range => {
                const lhs, const opt_rhs = self.tree.nodeData(node).node_and_opt_node;
                try self.walkExpr(lhs, scope, false);
                if (opt_rhs.unwrap()) |rn| try self.walkExpr(rn, scope, false);
            },
            .unwrap_optional, .grouped_expression => {
                const inner, _ = self.tree.nodeData(node).node_and_token;
                try self.walkExpr(inner, scope, in_chain);
            },
            .@"defer",
            .@"errdefer",
            .@"try",
            .@"comptime",
            .@"nosuspend",
            .@"suspend",
            .@"resume",
            .bool_not,
            .negation,
            .bit_not,
            .negation_wrap,
            .address_of,
            .optional_type,
            .deref,
            => {
                try self.walkExpr(self.tree.nodeData(node).node, scope, in_chain);
            },

            .@"catch",
            .@"orelse",
            .equal_equal,
            .bang_equal,
            .less_than,
            .greater_than,
            .less_or_equal,
            .greater_or_equal,
            .merge_error_sets,
            .mul,
            .div,
            .mod,
            .mul_wrap,
            .mul_sat,
            .add,
            .sub,
            .array_cat,
            .add_wrap,
            .sub_wrap,
            .add_sat,
            .sub_sat,
            .shl,
            .shl_sat,
            .shr,
            .bit_and,
            .bit_xor,
            .bit_or,
            .bool_and,
            .bool_or,
            .array_access,
            .switch_range,
            .error_union,
            => {
                const lhs, const rhs = self.tree.nodeData(node).node_and_node;
                try self.walkExpr(lhs, scope, false);
                try self.walkExpr(rhs, scope, false);
            },

            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => {
                // Inline struct inside an expression (`struct { fn lt(...) ... }.lt`)
                var cbuf: [2]Ast.Node.Index = undefined;
                if (self.tree.fullContainerDecl(&cbuf, node)) |cd| {
                    for (cd.ast.members) |m| {
                        if (self.tree.nodeTag(m) == .fn_decl) {
                            const body = self.tree.nodeData(m).node_and_node[1];
                            try self.walkStmtOrExpr(body, scope);
                        }
                    }
                }
            },

            else => {},
        }
    }
};

/// Parses a single `.zig` file into an arena-backed `ZigFile`. `tmp` holds the temporary `Ast`
/// and sentinel buffer, which are freed before `parseFile` returns.
pub fn parseFile(a: Allocator, tmp: Allocator, rel_path: []const u8, src: []const u8) !ZigFile {
    var f = ZigFile{ .rel_path = try a.dupe(u8, rel_path) };

    var scratch = std.heap.ArenaAllocator.init(tmp);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const line_starts = try buildLineStarts(sa, src);
    f.n_lines = @intCast(line_starts.len);

    const src_z = try sa.dupeSentinel(u8, src, 0);
    var tree = try Ast.parse(sa, src_z, .{ .recover = true, .mode = .zig });
    defer tree.deinit(sa);

    var ex = FileExtractor{
        .a = a,
        .tmp = sa,
        .tree = &tree,
        .line_starts = line_starts,
        .f = &f,
    };

    f.doc = try ex.containerInnerDocComment(0);
    try ex.walkContainer(tree.rootDecls(), NONE);
    return f;
}

// ── Multi-File Resolver ──────────────────────────────────────────────────────

const TargetKind = enum { none, local, external, module, def };

const Target = struct {
    kind: TargetKind = .none,
    file: u32 = 0,
    def: u32 = 0,
    instance: bool = false,
    typed: bool = false,
};

const Resolver = struct {
    a: Allocator,
    files: []ZigFile,
    path_to_file: std.StringHashMapUnmanaged(u32) = .empty,
    stem_to_file: std.StringHashMapUnmanaged(u32) = .empty,
    stem_counts: std.StringHashMapUnmanaged(u32) = .empty,
    ids: [][][]const u8 = &.{},

    fn symId(self: *const Resolver, fi: u32, di: u32) []const u8 {
        const row = self.ids[fi];
        return if (di == NONE) row[row.len - 1] else row[di];
    }

    fn defTarget(fi: u32, di: u32) Target {
        return .{ .kind = .def, .file = fi, .def = di };
    }

    fn enclosingContainer(self: *const Resolver, fi: u32, scope: u32) u32 {
        var s = scope;
        const defs = self.files[fi].defs.items;
        while (s != NONE) {
            const d = defs[s];
            if (d.kind == .container) return s;
            s = d.parent;
        }
        return NONE;
    }

    /// Resolves `@import("spec")` relative to `caller_rel_path`, or by unique module stem
    /// (`@import("util")` -> `util/util.zig`) when not ending in `.zig`.
    fn resolveImportSpec(self: *const Resolver, caller_rel_path: []const u8, spec: []const u8) ?u32 {
        if (std.mem.eql(u8, spec, "std") or std.mem.eql(u8, spec, "builtin") or std.mem.eql(u8, spec, "root")) {
            return null;
        }
        if (std.mem.endsWith(u8, spec, ".zig")) {
            var segs: std.ArrayListUnmanaged([]const u8) = .empty;
            defer segs.deinit(self.a);

            if (std.fs.path.dirname(caller_rel_path)) |dir| {
                var dit = std.mem.splitScalar(u8, dir, '/');
                while (dit.next()) |part| {
                    if (part.len > 0 and !std.mem.eql(u8, part, ".")) segs.append(self.a, part) catch return null;
                }
            }
            var sit = std.mem.splitScalar(u8, spec, '/');
            while (sit.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
                if (std.mem.eql(u8, part, "..")) {
                    if (segs.items.len > 0) _ = segs.pop();
                } else {
                    segs.append(self.a, part) catch return null;
                }
            }
            const joined = std.mem.join(self.a, "/", segs.items) catch return null;
            if (self.path_to_file.get(joined)) |fi| return fi;
            // Fallback: exact spec match from repo root
            if (self.path_to_file.get(spec)) |fi| return fi;
            return null;
        }

        // Anonymous module import (`@import("kit")` -> unique `kit.zig` in repo)
        if ((self.stem_counts.get(spec) orelse 0) == 1) {
            return self.stem_to_file.get(spec);
        }
        return null;
    }

    fn childDef(self: *const Resolver, fi: u32, parent: u32, name: []const u8) ?u32 {
        var kb: KeyBuf = undefined;
        return self.files[fi].child_map.get(lookupKey(&kb, parent, name));
    }

    fn isLocal(self: *const Resolver, fi: u32, scope: u32, name: []const u8) bool {
        var kb: KeyBuf = undefined;
        return self.files[fi].locals.contains(lookupKey(&kb, scope, name));
    }

    fn instanceOf(self: *const Resolver, t: Target) Target {
        if (t.kind == .def and self.files[t.file].defs.items[t.def].kind == .container) {
            var r = t;
            r.instance = true;
            r.typed = true;
            return r;
        }
        return .{ .kind = .local };
    }

    fn isConstructorLikeName(name: []const u8) bool {
        return std.mem.eql(u8, name, "init") or
            std.mem.startsWith(u8, name, "init") or
            std.mem.eql(u8, name, "open") or
            std.mem.startsWith(u8, name, "open") or
            std.mem.eql(u8, name, "parse") or
            std.mem.startsWith(u8, name, "parse") or
            std.mem.eql(u8, name, "create") or
            std.mem.startsWith(u8, name, "from");
    }

    fn callResult(self: *Resolver, t: Target, depth: u32) anyerror!Target {
        if (depth > 12 or t.kind != .def) return .{ .kind = .local };
        const d = self.files[t.file].defs.items[t.def];
        if (d.kind == .container) {
            // Generic type factory or struct init
            return self.instanceOf(t);
        }
        if (d.ret_type.len > 0) {
            const rt = try self.resolveChain(t.file, t.def, d.ret_type, depth + 1);
            const inst = self.instanceOf(rt);
            if (inst.kind == .def) return inst;
        }
        if (d.kind == .method and d.parent != NONE and isConstructorLikeName(d.name)) {
            return .{ .kind = .def, .file = t.file, .def = d.parent, .instance = true, .typed = true };
        }
        return .{ .kind = .local };
    }

    fn lookupModuleExport(self: *Resolver, mf: u32, attr: []const u8, depth: u32) anyerror!Target {
        if (depth > 12) return .{ .kind = .external };
        if (self.childDef(mf, NONE, attr)) |di| return defTarget(mf, di);

        var kb: KeyBuf = undefined;
        const key = lookupKey(&kb, NONE, attr);
        if (self.files[mf].import_map.get(key)) |ii| {
            const ib = self.files[mf].imports.items[ii];
            return self.resolveImportBind(mf, ib, depth + 1);
        }
        if (self.files[mf].alias_map.get(key)) |ai| {
            const ab = self.files[mf].aliases.items[ai];
            return self.resolveChain(mf, NONE, ab.chain, depth + 1);
        }
        if (self.files[mf].hint_map.get(key)) |hi| {
            const hb = self.files[mf].hints.items[hi];
            const ht = try self.resolveChain(mf, NONE, hb.chain, depth + 1);
            return if (hb.is_call) self.callResult(ht, depth + 1) else self.instanceOf(ht);
        }
        return .{ .kind = .external };
    }

    fn resolveImportBind(self: *Resolver, fi: u32, ib: ImportBind, depth: u32) anyerror!Target {
        const target_fi = self.resolveImportSpec(self.files[fi].rel_path, ib.import_spec) orelse {
            return .{ .kind = .external };
        };
        var t = Target{ .kind = .module, .file = target_fi };
        for (ib.tail) |attr| {
            t = try self.memberOf(t, attr, depth + 1);
        }
        return t;
    }

    fn memberOf(self: *Resolver, t: Target, attr: []const u8, depth: u32) anyerror!Target {
        if (depth > 14) return .{ .kind = .external };
        switch (t.kind) {
            .module => return self.lookupModuleExport(t.file, attr, depth + 1),
            .def => {
                const d = self.files[t.file].defs.items[t.def];
                if (d.kind != .container) return .{ .kind = .local };

                // 1. Direct method or nested container on this container
                if (self.childDef(t.file, t.def, attr)) |di| {
                    var r = defTarget(t.file, di);
                    r.typed = t.typed or t.instance;
                    return r;
                }

                // 2. Constant alias / import inside this container (`const Self = @This()`, etc.)
                var kb: KeyBuf = undefined;
                const key = lookupKey(&kb, t.def, attr);
                if (self.files[t.file].import_map.get(key)) |ii| {
                    return self.resolveImportBind(t.file, self.files[t.file].imports.items[ii], depth + 1);
                }
                if (self.files[t.file].alias_map.get(key)) |ai| {
                    var r = try self.resolveChain(t.file, t.def, self.files[t.file].aliases.items[ai].chain, depth + 1);
                    if (r.kind == .def) r.typed = r.typed or t.typed;
                    return r;
                }

                // 3. Typed struct field (`self.buf.writeAll(...)` where `buf: OutputBuffer`)
                if (self.files[t.file].field_map.get(key)) |fchain| {
                    const ft = try self.resolveChain(t.file, t.def, fchain, depth + 1);
                    return self.instanceOf(ft);
                }

                return .{ .kind = .local };
            },
            .local, .none, .external => return t,
        }
    }

    fn resolveHead(self: *Resolver, fi: u32, scope: u32, name: []const u8, depth: u32) anyerror!Target {
        if (depth > 14) return .{ .kind = .external };
        const f = &self.files[fi];

        if (std.mem.eql(u8, name, "@This")) {
            const cls = self.enclosingContainer(fi, scope);
            if (cls != NONE) return defTarget(fi, cls);
            return .{ .kind = .module, .file = fi };
        }

        if (std.mem.eql(u8, name, "self")) {
            var kb_p: KeyBuf = undefined;
            if (f.param_map.get(lookupKey(&kb_p, scope, "self"))) |pchain| {
                const pt = try self.resolveChain(fi, scope, pchain, depth + 1);
                const inst = self.instanceOf(pt);
                if (inst.kind == .def) return inst;
            }
            const cls = self.enclosingContainer(fi, scope);
            if (cls != NONE) return .{ .kind = .def, .file = fi, .def = cls, .instance = true, .typed = true };
        }

        // Walk enclosing lexical scopes (`method` -> `container` -> ... -> `NONE`)
        var s = scope;
        while (true) {
            var kb: KeyBuf = undefined;
            const key = lookupKey(&kb, s, name);

            if (s != NONE) {
                const d = f.defs.items[s];
                if (d.kind == .container) {
                    if (self.childDef(fi, s, name)) |di| return defTarget(fi, di);
                }
                if (f.param_map.get(key)) |pchain| {
                    const pt = try self.resolveChain(fi, s, pchain, depth + 1);
                    return self.instanceOf(pt);
                }
            } else {
                if (self.childDef(fi, NONE, name)) |di| return defTarget(fi, di);
            }

            if (f.import_map.get(key)) |ii| {
                return self.resolveImportBind(fi, f.imports.items[ii], depth + 1);
            }
            if (f.hint_map.get(key)) |hi| {
                const hb = f.hints.items[hi];
                const ht = try self.resolveChain(fi, s, hb.chain, depth + 1);
                const inst = if (hb.is_call) try self.callResult(ht, depth + 1) else self.instanceOf(ht);
                if (inst.kind == .def) return inst;
            }
            if (f.alias_map.get(key)) |ai| {
                const ab = f.aliases.items[ai];
                if (!(ab.chain.len == 1 and std.mem.eql(u8, ab.chain[0], name))) {
                    const at = try self.resolveChain(fi, s, ab.chain, depth + 1);
                    if (at.kind == .def or at.kind == .module or at.kind == .external) return at;
                }
            }
            if (self.isLocal(fi, s, name)) return .{ .kind = .local };

            if (s == NONE) break;
            s = f.defs.items[s].parent;
        }

        return .{ .kind = .none };
    }

    fn resolveChain(self: *Resolver, fi: u32, scope: u32, chain: Chain, depth: u32) anyerror!Target {
        if (chain.len == 0 or depth > 14) return .{ .kind = .none };
        var t = try self.resolveHead(fi, scope, chain[0], depth + 1);
        var i: usize = 1;
        while (i < chain.len) : (i += 1) {
            if (t.kind != .def and t.kind != .module) return t;
            if (std.mem.eql(u8, chain[i], "()")) {
                t = try self.callResult(t, depth + 1);
                continue;
            }
            t = try self.memberOf(t, chain[i], depth + 1);
        }
        return t;
    }
};

/// Resolves all parsed `.zig` files into `OutSymbol`s and `OutEdge`s.
pub fn resolve(
    a: Allocator,
    files: []ZigFile,
    out_syms: *std.ArrayListUnmanaged(OutSymbol),
    out_edges: *std.ArrayListUnmanaged(OutEdge),
) !Stats {
    var stats = Stats{ .files = files.len };
    if (files.len == 0) return stats;

    var r = Resolver{ .a = a, .files = files };
    r.ids = try a.alloc([][]const u8, files.len);

    // 1. Build file lookup maps and per-file symbol/binding indices
    for (files, 0..) |*f, fi_usize| {
        const fi: u32 = @intCast(fi_usize);
        try r.path_to_file.put(a, f.rel_path, fi);

        const base = std.fs.path.basename(f.rel_path);
        const stem = if (std.mem.endsWith(u8, base, ".zig")) base[0 .. base.len - 4] else base;
        const prev_cnt = r.stem_counts.get(stem) orelse 0;
        try r.stem_counts.put(a, stem, prev_cnt + 1);
        if (prev_cnt == 0) try r.stem_to_file.put(a, stem, fi);

        const id_row = try a.alloc([]const u8, f.defs.items.len + 1);
        for (f.defs.items, 0..) |d, di| {
            id_row[di] = try std.fmt.allocPrint(a, "{s}::{s}", .{ f.rel_path, d.qual });
            try common.putFirstScopeVal(u32, a, &f.child_map, d.parent, d.name, @intCast(di));
            for (d.params) |p| {
                if (p.type_chain.len > 0) try common.putFirstScopeVal(Chain, a, &f.param_map, @intCast(di), p.name, p.type_chain);
            }
        }
        id_row[f.defs.items.len] = try std.fmt.allocPrint(a, "{s}::<module>", .{f.rel_path});
        r.ids[fi] = id_row;

        for (f.imports.items, 0..) |ib, ii| try common.putFirstScopeVal(u32, a, &f.import_map, ib.scope, ib.name, @intCast(ii));
        for (f.aliases.items, 0..) |ab, ai| try common.putFirstScopeVal(u32, a, &f.alias_map, ab.scope, ab.name, @intCast(ai));
        for (f.hints.items, 0..) |hb, hi| try common.putFirstScopeVal(u32, a, &f.hint_map, hb.scope, hb.name, @intCast(hi));
    }

    // 2. Emit Symbols
    for (files, 0..) |f, fi_usize| {
        const fi: u32 = @intCast(fi_usize);
        try out_syms.append(a, .{
            .id = r.symId(fi, NONE),
            .name = std.fs.path.basename(f.rel_path),
            .kind = "module",
            .rel_path = f.rel_path,
            .line_start = 1,
            .line_end = f.n_lines,
            .signature = f.rel_path,
            .doc = f.doc,
            .terms = try joinTerms(a, f.module_terms.items),
        });
        for (f.defs.items, 0..) |d, di| {
            const kind_str: []const u8 = switch (d.kind) {
                .container => d.container_tag,
                .func => "fn",
                .method => "method",
                .test_decl => "test",
            };
            try out_syms.append(a, .{
                .id = r.symId(fi, @intCast(di)),
                .name = d.name,
                .kind = kind_str,
                .rel_path = f.rel_path,
                .line_start = d.line_start,
                .line_end = d.line_end,
                .signature = d.signature,
                .doc = d.doc,
                .terms = try joinTerms(a, d.terms.items),
            });
        }
    }

    // 3. Emit File-Level `imports` Edges and Symbol-Level `calls` / `references` Edges
    for (files, 0..) |f, fi_usize| {
        const fi: u32 = @intCast(fi_usize);
        for (f.file_imports.items) |ri| {
            if (r.resolveImportSpec(f.rel_path, ri.import_spec)) |target_fi| {
                if (target_fi == fi) continue;
                try out_edges.append(a, .{
                    .caller = f.rel_path,
                    .relation = "imports",
                    .callee = files[target_fi].rel_path,
                    .rel_path = f.rel_path,
                    .line = ri.line,
                    .confidence = "direct",
                });
                stats.imports += 1;
            }
        }

        for (f.refs.items) |ref| {
            if (ref.is_call) stats.call_sites += 1;
            const caller_id = r.symId(fi, ref.scope);

            const t: Target = if (ref.inline_import) |imp_spec| blk: {
                const imp_fi = r.resolveImportSpec(f.rel_path, imp_spec) orelse break :blk Target{ .kind = .external };
                var cur = Target{ .kind = .module, .file = imp_fi };
                for (ref.chain) |attr| {
                    cur = try r.memberOf(cur, attr, 0);
                }
                break :blk cur;
            } else try r.resolveChain(fi, ref.scope, ref.chain, 0);

            if (t.kind != .def) {
                if (ref.is_call) stats.calls_unresolved += 1;
                continue;
            }
            if (t.file == fi and t.def == ref.scope) continue; // ignore direct self-recursion

            const conf: []const u8 = if (t.typed) "typed" else if (t.file == fi) "same-file" else "imported";
            try out_edges.append(a, .{
                .caller = caller_id,
                .relation = if (ref.is_call) "calls" else "references",
                .callee = r.symId(t.file, t.def),
                .rel_path = f.rel_path,
                .line = ref.line,
                .confidence = conf,
            });
            if (!ref.is_call) {
                stats.references += 1;
            } else if (t.typed) {
                stats.calls_typed += 1;
            } else if (t.file == fi) {
                stats.calls_same_file += 1;
            } else {
                stats.calls_imported += 1;
            }
        }
    }

    return stats;
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

fn testResolve(a: Allocator, paths: []const []const u8, srcs: []const []const u8) !struct {
    syms: []OutSymbol,
    edges: []OutEdge,
    stats: Stats,
} {
    var zfiles: std.ArrayListUnmanaged(ZigFile) = .empty;
    for (paths, srcs) |p, s| {
        try zfiles.append(a, try parseFile(a, std.testing.allocator, p, s));
    }
    var syms: std.ArrayListUnmanaged(OutSymbol) = .empty;
    var edges: std.ArrayListUnmanaged(OutEdge) = .empty;
    const st = try resolve(a, zfiles.items, &syms, &edges);
    return .{ .syms = syms.items, .edges = edges.items, .stats = st };
}

fn findSym(syms: []const OutSymbol, id: []const u8) ?OutSymbol {
    for (syms) |s| if (std.mem.eql(u8, s.id, id)) return s;
    return null;
}

fn findEdge(edges: []const OutEdge, caller: []const u8, rel: []const u8, callee: []const u8) ?OutEdge {
    for (edges) |e| {
        if (std.mem.eql(u8, e.caller, caller) and std.mem.eql(u8, e.relation, rel) and std.mem.eql(u8, e.callee, callee)) {
            return e;
        }
    }
    return null;
}

test "zig_graph: containers, qualified methods, Self, multi-line signatures, docstrings, and test names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src =
        \\//! Buffer utilities module.
        \\const std = @import("std");
        \\
        \\/// Append-only byte buffer.
        \\pub const OutputBuffer = struct {
        \\    const Self = @This();
        \\    alloc: std.mem.Allocator,
        \\
        \\    /// Appends raw bytes.
        \\    pub fn writeAll(
        \\        self: *Self,
        \\        bytes: []const u8,
        \\    ) !void {
        \\        _ = self;
        \\        _ = bytes;
        \\    }
        \\
        \\    pub fn print(self: *OutputBuffer, msg: []const u8) !void {
        \\        try self.writeAll(msg);
        \\    }
        \\};
        \\
        \\pub const Mode = enum { fast, safe };
        \\
        \\test "OutputBuffer.print delegates to writeAll" {
        \\    var buf = OutputBuffer{ .alloc = std.testing.allocator };
        \\    try buf.print("ok");
        \\}
    ;

    const res = try testResolve(a, &.{"src/buf.zig"}, &.{src});

    const mod_sym = findSym(res.syms, "src/buf.zig::<module>").?;
    try std.testing.expectEqualStrings("Buffer utilities module.", mod_sym.doc);

    const ob_sym = findSym(res.syms, "src/buf.zig::OutputBuffer").?;
    try std.testing.expectEqualStrings("struct", ob_sym.kind);
    try std.testing.expectEqualStrings("Append-only byte buffer.", ob_sym.doc);

    const mode_sym = findSym(res.syms, "src/buf.zig::Mode").?;
    try std.testing.expectEqualStrings("enum", mode_sym.kind);

    const wa_sym = findSym(res.syms, "src/buf.zig::OutputBuffer.writeAll").?;
    try std.testing.expectEqualStrings("method", wa_sym.kind);
    try std.testing.expectEqualStrings("writeAll", wa_sym.name);
    try std.testing.expectEqualStrings("pub fn writeAll( self: *Self, bytes: []const u8, ) !void", wa_sym.signature);
    try std.testing.expectEqualStrings("Appends raw bytes.", wa_sym.doc);
    try std.testing.expectEqual(@as(usize, 10), wa_sym.line_start);
    try std.testing.expectEqual(@as(usize, 16), wa_sym.line_end);

    const test_sym = findSym(res.syms, "src/buf.zig::OutputBuffer.print delegates to writeAll").?;
    try std.testing.expectEqualStrings("test", test_sym.kind);
    try std.testing.expectEqualStrings("OutputBuffer.print delegates to writeAll", test_sym.name);

    const e_self = findEdge(res.edges, "src/buf.zig::OutputBuffer.print", "calls", "src/buf.zig::OutputBuffer.writeAll").?;
    try std.testing.expectEqualStrings("typed", e_self.confidence);

    const e_test = findEdge(res.edges, "src/buf.zig::OutputBuffer.print delegates to writeAll", "calls", "src/buf.zig::OutputBuffer.print").?;
    try std.testing.expectEqualStrings("typed", e_test.confidence);
}

test "zig_graph: @import aliases, conditional @import, inline @import, const re-exports, and disambiguated runWithArgs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const paths = [_][]const u8{
        "src/common.zig",
        "src/schema.zig",
        "src/doctor.zig",
        "src/brief.zig",
        "src/cli.zig",
    };
    const srcs = [_][]const u8{
        \\pub const OutputBuffer = struct {
        \\    pub fn print(self: *OutputBuffer, s: []const u8) void { _ = self; _ = s; }
        \\};
        \\pub fn colText(idx: usize) []const u8 { _ = idx; return ""; }
        \\pub const FakeRepo = struct {
        \\    pub fn read(p: []const u8) []const u8 { return p; }
        \\};
        ,
        \\pub fn ensureSchema() !void {}
        ,
        \\const common = @import("common.zig");
        \\const colText = common.colText;
        \\const OutputBuffer = common.OutputBuffer;
        \\pub fn runWithArgs(out: *OutputBuffer) !void {
        \\    try @import("schema.zig").ensureSchema();
        \\    out.print(colText(0));
        \\    const fn_ptr = common.FakeRepo.read;
        \\    _ = fn_ptr;
        \\}
        ,
        \\pub fn runWithArgs() !void {}
        ,
        \\const enable_doc = true;
        \\const doctor = if (enable_doc) @import("doctor.zig") else struct {};
        \\const brief = @import("brief.zig");
        \\const common = @import("common.zig");
        \\pub fn main() !void {
        \\    var out = common.OutputBuffer{};
        \\    try doctor.runWithArgs(&out);
        \\    try brief.runWithArgs();
        \\}
        ,
    };

    const res = try testResolve(a, &paths, &srcs);

    // cli.main disambiguates doctor.runWithArgs vs brief.runWithArgs cleanly
    const e_doc = findEdge(res.edges, "src/cli.zig::main", "calls", "src/doctor.zig::runWithArgs").?;
    try std.testing.expectEqualStrings("imported", e_doc.confidence);
    const e_brf = findEdge(res.edges, "src/cli.zig::main", "calls", "src/brief.zig::runWithArgs").?;
    try std.testing.expectEqualStrings("imported", e_brf.confidence);

    // Inline @import("schema.zig").ensureSchema()
    const e_sch = findEdge(res.edges, "src/doctor.zig::runWithArgs", "calls", "src/schema.zig::ensureSchema").?;
    try std.testing.expectEqualStrings("imported", e_sch.confidence);

    // Re-exported `const colText = common.colText` and `const OutputBuffer = common.OutputBuffer`
    const e_col = findEdge(res.edges, "src/doctor.zig::runWithArgs", "calls", "src/common.zig::colText").?;
    try std.testing.expectEqualStrings("imported", e_col.confidence);
    const e_prt = findEdge(res.edges, "src/doctor.zig::runWithArgs", "calls", "src/common.zig::OutputBuffer.print").?;
    try std.testing.expectEqualStrings("typed", e_prt.confidence);

    // Function pointer reference `common.FakeRepo.read`
    const e_ref = findEdge(res.edges, "src/doctor.zig::runWithArgs", "references", "src/common.zig::FakeRepo.read").?;
    try std.testing.expect(e_ref.line > 0);

    // File-level imports
    try std.testing.expect(findEdge(res.edges, "src/doctor.zig", "imports", "src/common.zig") != null);
    try std.testing.expect(findEdge(res.edges, "src/doctor.zig", "imports", "src/schema.zig") != null);
}

test "zig_graph: constructor return types, struct field types, and syntax-error recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src =
        \\pub const Image = struct {
        \\    pub fn parse(bytes: []const u8) !Image {
        \\        _ = bytes;
        \\        return Image{};
        \\    }
        \\    pub fn findSym(self: *const Image, name: []const u8) ?usize {
        \\        _ = self; _ = name;
        \\        return 0;
        \\    }
        \\};
        \\
        \\pub const Loader = struct {
        \\    img: Image,
        \\    pub fn lookup(self: *Loader) ?usize {
        \\        return self.img.findSym("main");
        \\    }
        \\};
        \\
        \\pub fn brokenSyntax(x: usize) void {
        \\    const y = ;
        \\    _ = x; _ = y;
        \\}
        \\
        \\pub fn healthyCaller(raw: []const u8) !?usize {
        \\    var im = try Image.parse(raw);
        \\    return im.findSym("entry");
        \\}
    ;

    const res = try testResolve(a, &.{"src/macho.zig"}, &.{src});
    try std.testing.expect(findSym(res.syms, "src/macho.zig::healthyCaller") != null);
    try std.testing.expect(findEdge(res.edges, "src/macho.zig::healthyCaller", "calls", "src/macho.zig::Image.parse") != null);
    const e_im = findEdge(res.edges, "src/macho.zig::healthyCaller", "calls", "src/macho.zig::Image.findSym").?;
    try std.testing.expectEqualStrings("typed", e_im.confidence);
    const e_fld = findEdge(res.edges, "src/macho.zig::Loader.lookup", "calls", "src/macho.zig::Image.findSym").?;
    try std.testing.expectEqualStrings("typed", e_fld.confidence);
}
