//! py_graph.zig — Python front end for gr0b-code (Zig 0.17.0).
//! A real tokenizer (strings, triple quotes, comments, bracket-aware logical lines),
//! class-qualified symbols, import bindings (relative, aliased, re-exported through
//! packages, star imports), self/cls/super and base-class method lookup, light type
//! hints (`x = Foo()`, `x: Foo`, `self.x = Foo()`), and calls/references/inherits edges.
//!
//! Everything here is allocated from one arena owned by the caller; outputs are
//! slices into that arena (and into the file contents, which must outlive resolve()).

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common.zig");

pub const NONE = common.GRAPH_NONE;

// ── Tokenizer ────────────────────────────────────────────────────────────────

pub const TokKind = enum { name, op, string, number, newline };

pub const Tok = struct {
    kind: TokKind,
    text: []const u8,
    start: u32,
    line: u32,
    end_line: u32,
    /// Indentation of the physical line holding the token (meaningful for the
    /// first token of a logical line).
    indent: u32,
};

fn isIdentStart(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_' or ch >= 0x80;
}

fn isIdentChar(ch: u8) bool {
    return isIdentStart(ch) or (ch >= '0' and ch <= '9');
}

fn isStrPrefix(s: []const u8) bool {
    if (s.len == 0 or s.len > 2) return false;
    for (s) |ch| switch (ch) {
        'r', 'R', 'b', 'B', 'u', 'U', 'f', 'F' => {},
        else => return false,
    };
    return true;
}

fn lineIndent(src: []const u8, line_start: usize) u32 {
    var col: u32 = 0;
    var i = line_start;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            ' ' => col += 1,
            '\t' => col = (col / 8 + 1) * 8,
            '\x0c' => col = 0,
            else => break,
        }
    }
    return col;
}

const multi_ops = [_][]const u8{
    "**=", "//=", ">>=", "<<=", "...", "->", "==", "!=", "<=", ">=", ":=", "+=", "-=", "*=", "/=",
    "%=",  "&=",  "|=",  "^=",  "@=",  "**", "//", "<<", ">>",
};

/// Appends the tokens of every `{expr}` in an f-string body src[from..to]
/// (format spec, conversion and `=` debug suffix stripped; `{{` is a literal brace).
fn fstringExprs(a: Allocator, src: []const u8, from: usize, to: usize, line0: u32, indent: u32, toks: *std.ArrayListUnmanaged(Tok)) anyerror!void {
    var k = from;
    var line = line0;
    while (k < to) : (k += 1) {
        const ch = src[k];
        if (ch == '\n') {
            line += 1;
            continue;
        }
        if (ch != '{') continue;
        if (k + 1 < to and src[k + 1] == '{') {
            k += 1;
            continue;
        }
        // Find the matching '}' and the end of the expression part.
        var d: i32 = 0;
        var m = k + 1;
        var expr_end: ?usize = null;
        var in_q: u8 = 0;
        while (m < to) : (m += 1) {
            const c2 = src[m];
            if (in_q != 0) {
                if (c2 == in_q) in_q = 0;
                continue;
            }
            switch (c2) {
                '\'', '"' => in_q = c2,
                '(', '[', '{' => d += 1,
                ')', ']' => d -= 1,
                '}' => {
                    if (d == 0) break;
                    d -= 1;
                },
                '!' => if (d == 0 and expr_end == null and !(m + 1 < to and src[m + 1] == '=')) {
                    expr_end = m;
                },
                ':' => if (d == 0 and expr_end == null) {
                    expr_end = m;
                },
                else => {},
            }
        }
        if (m >= to) return;
        var e = expr_end orelse m;
        // {x=} debug form
        var t_end = e;
        while (t_end > k + 1 and (src[t_end - 1] == ' ' or src[t_end - 1] == '\t')) t_end -= 1;
        if (t_end > k + 1 and src[t_end - 1] == '=' and !(t_end > k + 2 and std.mem.indexOfScalar(u8, "=!<>", src[t_end - 2]) != null)) e = t_end - 1;
        if (e > k + 1) {
            const sub = try tokenize(a, src[k + 1 .. e]);
            for (sub) |st| {
                if (st.kind == .newline) continue;
                var t2 = st;
                t2.start += @intCast(k + 1);
                t2.line = line + st.line - 1;
                t2.end_line = line + st.end_line - 1;
                t2.indent = indent;
                try toks.append(a, t2);
            }
        }
        k = m;
    }
}

pub fn tokenize(a: Allocator, src: []const u8) ![]Tok {
    var toks: std.ArrayListUnmanaged(Tok) = .empty;
    var i: usize = 0;
    var line: u32 = 1;
    var line_start: usize = 0;
    var depth: i32 = 0;
    var open_logical = false;
    var cur_indent: u32 = 0;

    while (i < src.len) {
        const ch = src[i];
        if (ch == '\n') {
            i += 1;
            line += 1;
            line_start = i;
            if (depth <= 0 and open_logical) {
                try toks.append(a, .{ .kind = .newline, .text = "", .start = @intCast(i - 1), .line = line - 1, .end_line = line - 1, .indent = 0 });
                open_logical = false;
            }
            continue;
        }
        if (ch == '\\' and i + 1 < src.len and (src[i + 1] == '\n' or src[i + 1] == '\r')) {
            i += 1;
            if (src[i] == '\r') i += 1;
            if (i < src.len and src[i] == '\n') {
                i += 1;
                line += 1;
                line_start = i;
            }
            continue;
        }
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\x0c') {
            i += 1;
            continue;
        }
        if (ch == '#') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }

        if (!open_logical) {
            cur_indent = lineIndent(src, line_start);
            open_logical = true;
        }
        const tok_start = i;
        const tok_line = line;

        // Identifier or string with prefix
        var str_at: ?usize = null;
        if (ch == '"' or ch == '\'') {
            str_at = i;
        } else if (isIdentStart(ch)) {
            var j = i;
            while (j < src.len and isIdentChar(src[j])) : (j += 1) {}
            if (j < src.len and (src[j] == '"' or src[j] == '\'') and isStrPrefix(src[i..j])) {
                str_at = j;
            } else {
                try toks.append(a, .{ .kind = .name, .text = src[i..j], .start = @intCast(i), .line = tok_line, .end_line = tok_line, .indent = cur_indent });
                i = j;
                continue;
            }
        }

        if (str_at) |q_pos| {
            const q = src[q_pos];
            const triple = q_pos + 2 < src.len and src[q_pos + 1] == q and src[q_pos + 2] == q;
            var j = q_pos + (if (triple) @as(usize, 3) else 1);
            while (j < src.len) {
                const sc = src[j];
                if (sc == '\\' and j + 1 < src.len) {
                    if (src[j + 1] == '\n') {
                        line += 1;
                        line_start = j + 2;
                    }
                    j += 2;
                    continue;
                }
                if (sc == '\n') {
                    if (!triple) break; // unterminated single-quoted string: recover at EOL
                    line += 1;
                    line_start = j + 1;
                    j += 1;
                    continue;
                }
                if (sc == q) {
                    if (!triple) {
                        j += 1;
                        break;
                    }
                    if (j + 2 < src.len and src[j + 1] == q and src[j + 2] == q) {
                        j += 3;
                        break;
                    }
                }
                j += 1;
            }
            if (j > src.len) j = src.len;
            try toks.append(a, .{ .kind = .string, .text = src[tok_start..j], .start = @intCast(tok_start), .line = tok_line, .end_line = line, .indent = cur_indent });
            // f-strings: the expressions inside {...} are code.
            const is_f = std.mem.indexOfAny(u8, src[tok_start..q_pos], "fF") != null;
            const qlen: usize = if (triple) 3 else 1;
            if (is_f and j >= q_pos + 2 * qlen) {
                try fstringExprs(a, src, q_pos + qlen, j - qlen, tok_line, cur_indent, &toks);
            }
            i = j;
            continue;
        }

        if ((ch >= '0' and ch <= '9') or (ch == '.' and i + 1 < src.len and src[i + 1] >= '0' and src[i + 1] <= '9')) {
            var j = i + 1;
            while (j < src.len) : (j += 1) {
                const nc = src[j];
                if (isIdentChar(nc) or nc == '.') continue;
                if ((nc == '+' or nc == '-') and (src[j - 1] == 'e' or src[j - 1] == 'E') and !(src[i] == '0' and i + 1 < src.len and (src[i + 1] == 'x' or src[i + 1] == 'X'))) continue;
                break;
            }
            try toks.append(a, .{ .kind = .number, .text = src[i..j], .start = @intCast(i), .line = tok_line, .end_line = tok_line, .indent = cur_indent });
            i = j;
            continue;
        }

        // Operators
        var op_len: usize = 1;
        for (multi_ops) |mo| {
            if (std.mem.startsWith(u8, src[i..], mo)) {
                op_len = mo.len;
                break;
            }
        }
        const op = src[i .. i + op_len];
        if (op_len == 1) {
            switch (ch) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => depth -= 1,
                else => {},
            }
        }
        if (op_len == 1 and ch == ';' and depth <= 0) {
            // Statement separator: close this logical line, keep the indentation.
            try toks.append(a, .{ .kind = .newline, .text = "", .start = @intCast(i), .line = line, .end_line = line, .indent = 0 });
            i += 1;
            // Next statement on the same physical line keeps cur_indent.
            const saved = cur_indent;
            open_logical = false;
            // Peek: if anything else follows on this line, it starts a logical line at saved indent.
            var k = i;
            while (k < src.len and (src[k] == ' ' or src[k] == '\t')) : (k += 1) {}
            if (k < src.len and src[k] != '\n' and src[k] != '#') {
                open_logical = true;
                cur_indent = saved;
            }
            continue;
        }
        try toks.append(a, .{ .kind = .op, .text = op, .start = @intCast(i), .line = tok_line, .end_line = tok_line, .indent = cur_indent });
        i += op_len;
    }
    if (open_logical) {
        try toks.append(a, .{ .kind = .newline, .text = "", .start = @intCast(src.len), .line = line, .end_line = line, .indent = 0 });
    }
    return toks.toOwnedSlice(a);
}

// ── Parsed file model ────────────────────────────────────────────────────────

pub const Chain = common.GraphChain;

pub const DefKind = enum { class, func, method };

pub const Def = struct {
    name: []const u8,
    qual: []const u8,
    kind: DefKind,
    is_test: bool,
    parent: u32,
    header_indent: u32,
    line_start: u32,
    line_end: u32,
    signature: []const u8,
    doc: []const u8 = "",
    bases: []const Chain = &.{},
    /// @property / @cached_property / @x.setter: attribute access runs it.
    is_property: bool = false,
    is_staticmethod: bool = false,
    is_classmethod: bool = false,
    /// `-> Foo` return annotation
    ret_ann: ?Chain = null,
    /// `return Foo(...)` / `return make(...)` call chains (first few)
    ret_calls: std.ArrayListUnmanaged(Chain) = .empty,
    /// `return self`
    ret_self: bool = false,
    /// Positional/keyword parameter names in order (`self` included for methods).
    params: []const []const u8 = &.{},
    /// Identifiers and string-literal words used in the body (for full-text search).
    terms: std.ArrayListUnmanaged([]const u8) = .empty,
};

/// A local's type evidence: the value of calling `chain` (x = Foo()) or an annotation (x: Foo).
pub const Hint = struct {
    chain: Chain,
    is_call: bool,
};

pub const Binding = struct {
    name: []const u8,
    module: []const u8 = "",
    attr: ?[]const u8 = null,
    /// module-level `name = a.b` / `name = a or b`: the first alternative found in the repo wins
    alias: ?[]const Chain = null,
};

pub const Ref = struct {
    scope: u32,
    chain: Chain,
    is_call: bool,
    line: u32,
    /// For calls with at least one plain-name argument: every argument in order
    /// (chain empty when the argument is not a plain name/attribute).
    args: []const Arg = &.{},
    /// Implicit dunder call (`a + b`, `a[k]`, `len(a)`, `for x in a`, `with a`): only
    /// becomes an edge when the receiver is an instance of a known class.
    implicit: bool = false,
};

const BinDunder = struct { op: []const u8, dunder: []const u8, reflected: ?[]const u8 };
const bin_dunders = [_]BinDunder{
    .{ .op = "+", .dunder = "__add__", .reflected = "__radd__" },
    .{ .op = "-", .dunder = "__sub__", .reflected = "__rsub__" },
    .{ .op = "*", .dunder = "__mul__", .reflected = "__rmul__" },
    .{ .op = "/", .dunder = "__truediv__", .reflected = "__rtruediv__" },
    .{ .op = "//", .dunder = "__floordiv__", .reflected = "__rfloordiv__" },
    .{ .op = "%", .dunder = "__mod__", .reflected = "__rmod__" },
    .{ .op = "**", .dunder = "__pow__", .reflected = "__rpow__" },
    .{ .op = "@", .dunder = "__matmul__", .reflected = "__rmatmul__" },
    .{ .op = "&", .dunder = "__and__", .reflected = "__rand__" },
    .{ .op = "|", .dunder = "__or__", .reflected = "__ror__" },
    .{ .op = "^", .dunder = "__xor__", .reflected = "__rxor__" },
    .{ .op = "<<", .dunder = "__lshift__", .reflected = "__rlshift__" },
    .{ .op = ">>", .dunder = "__rshift__", .reflected = "__rrshift__" },
    .{ .op = "==", .dunder = "__eq__", .reflected = "__eq__" },
    .{ .op = "!=", .dunder = "__ne__", .reflected = "__ne__" },
    .{ .op = "<", .dunder = "__lt__", .reflected = "__gt__" },
    .{ .op = "<=", .dunder = "__le__", .reflected = "__ge__" },
    .{ .op = ">", .dunder = "__gt__", .reflected = "__lt__" },
    .{ .op = ">=", .dunder = "__ge__", .reflected = "__le__" },
    .{ .op = "+=", .dunder = "__iadd__", .reflected = null },
    .{ .op = "-=", .dunder = "__isub__", .reflected = null },
    .{ .op = "*=", .dunder = "__imul__", .reflected = null },
};

fn binDunder(t: Tok) ?BinDunder {
    if (t.kind != .op) return null;
    for (bin_dunders) |b| if (std.mem.eql(u8, t.text, b.op)) return b;
    return null;
}

const wrapper_dunders = [_][2][]const u8{
    .{ "len", "__len__" },   .{ "str", "__str__" },     .{ "repr", "__repr__" },     .{ "iter", "__iter__" },
    .{ "next", "__next__" }, .{ "hash", "__hash__" },   .{ "abs", "__abs__" },       .{ "bool", "__bool__" },
    .{ "int", "__int__" },   .{ "float", "__float__" }, .{ "format", "__format__" }, .{ "reversed", "__reversed__" },
};

pub const Arg = struct {
    /// keyword name, "*" for a starred positional (ends positional mapping), or null
    kw: ?[]const u8 = null,
    chain: Chain = &.{},
};

pub const AttrType = struct {
    class_idx: u32,
    attr: []const u8,
    chain: Chain,
    scope: u32,
    /// true: the attribute holds an instance of `chain` (x = Foo(), x: Foo);
    /// false: it holds `chain` itself (x = some_function, x = staticmethod(f)).
    is_instance: bool,
    /// with is_instance: the value came from calling `chain` (so a function's return type applies)
    from_call: bool = false,
};

pub const PyFile = struct {
    rel_path: []const u8,
    module: []const u8 = "",
    package: []const u8 = "",
    n_lines: u32 = 1,
    doc: []const u8 = "",
    module_terms: std.ArrayListUnmanaged([]const u8) = .empty,
    defs: std.ArrayListUnmanaged(Def) = .empty,
    bindings: std.ArrayListUnmanaged(Binding) = .empty,
    stars: std.ArrayListUnmanaged([]const u8) = .empty,
    star_rel: std.ArrayListUnmanaged(RelImport) = .empty,
    refs: std.ArrayListUnmanaged(Ref) = .empty,
    attr_types: std.ArrayListUnmanaged(AttrType) = .empty,
    /// "{scope}\x00{name}" -> {} for function-local names (params, assignment targets)
    locals: std.StringHashMapUnmanaged(void) = .empty,
    /// "{scope}\x00{name}" -> chain of the call/annotation that typed it
    hints: std.StringHashMapUnmanaged(Hint) = .empty,
    /// (scope, param) -> class instance inferred from the arguments at resolved call sites
    param_types: std.StringHashMapUnmanaged(Target) = .empty,
    /// "{scope}\x00{name}" -> chain the local is bound to (x = self.method, def f(cb=mod.func))
    aliases: std.StringHashMapUnmanaged([]const Chain) = .empty,
    /// raw from-imports: resolved to absolute modules once the module name is known
    rel_bindings: std.ArrayListUnmanaged(RelBinding) = .empty,

    // Resolution indices (built in resolve())
    child: std.StringHashMapUnmanaged(u32) = .empty,
    bind_map: std.StringHashMapUnmanaged(u32) = .empty,
    attr_map: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,
    base_state: []u8 = &.{},
    base_targets: []([]Target) = &.{},
    ret_state: []u8 = &.{},
    ret_targets: []Target = &.{},
};

pub const RelImport = struct { level: u32, module: []const u8 };
pub const RelBinding = struct { name: []const u8, level: u32, module: []const u8, attr: ?[]const u8 };

const KeyBuf = common.GraphKeyBuf;
const scopeKey = common.scopeKey;
const lookupKey = common.lookupScopeKey;
const inList = common.inStrList;

fn isOp(t: Tok, s: []const u8) bool {
    return t.kind == .op and std.mem.eql(u8, t.text, s);
}

fn isName(t: Tok, s: []const u8) bool {
    return t.kind == .name and std.mem.eql(u8, t.text, s);
}

fn stepBracket(t: Tok) i32 {
    if (t.kind == .op and t.text.len == 1) return switch (t.text[0]) {
        '(', '[', '{' => 1,
        ')', ']', '}' => -1,
        else => 0,
    };
    return 0;
}

fn enclosingClassInDefs(defs: []const Def, scope: u32) u32 {
    var s = scope;
    while (s != NONE) {
        const d = defs[s];
        if (d.kind == .method) return d.parent;
        if (d.kind == .class) return s;
        s = d.parent;
    }
    return NONE;
}

const py_keywords = [_][]const u8{
    "False",   "None",     "True",     "and",    "as",   "assert", "async",  "await",
    "break",   "class",    "continue", "def",    "del",  "elif",   "else",   "except",
    "finally", "for",      "from",     "global", "if",   "import", "in",     "is",
    "lambda",  "nonlocal", "not",      "or",     "pass", "raise",  "return", "try",
    "while",   "with",     "yield",
};

pub fn isPyKeyword(s: []const u8) bool {
    return inList(&py_keywords, s);
}

fn docFromString(a: Allocator, s: []const u8) ![]const u8 {
    var i: usize = 0;
    while (i < s.len and s[i] != '"' and s[i] != '\'') : (i += 1) {}
    if (i >= s.len) return "";
    const q = s[i];
    var body = s[i..];
    if (body.len >= 6 and body[1] == q and body[2] == q) {
        body = body[3..];
        if (body.len >= 3) body = body[0 .. body.len - 3];
    } else if (body.len >= 2) {
        body = body[1 .. body.len - 1];
    }
    return common.collapseSignatureWs(a, body, 2000, false);
}

pub fn moduleNameFor(a: Allocator, rel_path: []const u8, pkg_dirs: *const std.StringHashMapUnmanaged(void)) ![]const u8 {
    // Walk up while the directory is a package (has __init__.py); the first
    // non-package directory is the import root (a sys.path entry).
    var no_ext = rel_path;
    if (std.mem.endsWith(u8, no_ext, ".py")) no_ext = no_ext[0 .. no_ext.len - 3];
    var root_end: usize = 0; // byte index where the module path starts
    var dir_end: ?usize = std.mem.lastIndexOfScalar(u8, no_ext, '/');
    while (dir_end) |de| {
        const dir = no_ext[0..de];
        if (!pkg_dirs.contains(dir)) {
            root_end = de + 1;
            break;
        }
        dir_end = std.mem.lastIndexOfScalar(u8, dir, '/');
        if (dir_end == null) root_end = 0;
    }
    var mod_path = no_ext[root_end..];
    if (std.mem.eql(u8, mod_path, "__init__")) return a.dupe(u8, "");
    if (std.mem.endsWith(u8, mod_path, "/__init__")) mod_path = mod_path[0 .. mod_path.len - 9];
    const out = try a.dupe(u8, mod_path);
    for (out) |*ch| {
        if (ch.* == '/') ch.* = '.';
    }
    return out;
}

fn fullPathModule(a: Allocator, rel_path: []const u8) ![]const u8 {
    var no_ext = rel_path;
    if (std.mem.endsWith(u8, no_ext, ".py")) no_ext = no_ext[0 .. no_ext.len - 3];
    if (std.mem.endsWith(u8, no_ext, "/__init__")) no_ext = no_ext[0 .. no_ext.len - 9];
    const out = try a.dupe(u8, no_ext);
    for (out) |*ch| {
        if (ch.* == '/') ch.* = '.';
    }
    return out;
}

// ── Parser ───────────────────────────────────────────────────────────────────

const Parser = struct {
    a: Allocator,
    tmp: Allocator,
    src: []const u8,
    toks: []const Tok,
    f: *PyFile,
    stack: std.ArrayListUnmanaged(u32) = .empty,
    pending_decorators: std.ArrayListUnmanaged(Ref) = .empty,
    /// Raw references (scratch); compacted into f.refs when the file is done.
    refs: std.ArrayListUnmanaged(Ref) = .empty,
    pending_doc: u32 = NONE,

    fn scopeIsFunc(self: *Parser, scope: u32) bool {
        return scope != NONE and self.f.defs.items[scope].kind != .class;
    }

    /// Function locals, and module globals under scope NONE (class bodies are skipped).
    fn addLocal(self: *Parser, scope: u32, name: []const u8) !void {
        if (scope != NONE and !self.scopeIsFunc(scope)) return;
        if (isPyKeyword(name)) return;
        try self.f.locals.put(self.a, try scopeKey(self.a, scope, name), {});
    }

    fn addAlias(self: *Parser, scope: u32, name: []const u8, alts_in: []const Chain) !void {
        // `x = x if c else y`: the `x` alternative is the old value, not new evidence.
        var keep: std.ArrayListUnmanaged(Chain) = .empty;
        for (alts_in) |alt| {
            if (!(alt.len == 1 and std.mem.eql(u8, alt[0], name))) try keep.append(self.a, alt);
        }
        const alts = keep.items;
        if (alts.len == 0) return;
        const gop = try self.f.aliases.getOrPut(self.a, try scopeKey(self.a, scope, name));
        if (!gop.found_existing) {
            gop.value_ptr.* = alts;
        } else {
            // Later assignments (x = None ... x = Foo) add alternatives.
            gop.value_ptr.* = try std.mem.concat(self.a, Chain, &.{ gop.value_ptr.*, alts });
        }
    }

    /// RHS made only of names/attributes joined by `or` or `A if cond else B`
    /// (optionally parenthesized): returns those chains, else empty.
    fn rhsAlternatives(self: *Parser, rs_in: usize, re_in: usize) ![]const Chain {
        var rs = rs_in;
        var re = re_in;
        if (rs < re and isOp(self.toks[rs], "(") and self.matchClose(rs, re) == re - 1) {
            rs += 1;
            re -= 1;
        }
        var alts: std.ArrayListUnmanaged(Chain) = .empty;
        var k = rs;
        while (k < re) {
            const rc = try self.readChain(k, re);
            if (rc.chain.len == 0 or isPyKeyword(rc.chain[0])) {
                if (!(rc.chain.len == 1 and std.mem.eql(u8, rc.chain[0], "None"))) return &.{};
            } else {
                try alts.append(self.a, rc.chain);
            }
            k = rc.next;
            if (k >= re) break;
            if (isName(self.toks[k], "or")) {
                k += 1;
            } else if (isName(self.toks[k], "if")) {
                var d: i32 = 0;
                while (k < re) : (k += 1) {
                    d += stepBracket(self.toks[k]);
                    if (d == 0 and isName(self.toks[k], "else")) break;
                }
                if (k >= re) return &.{};
                k += 1;
            } else return &.{};
        }
        return alts.toOwnedSlice(self.a);
    }

    fn addHint(self: *Parser, scope: u32, name: []const u8, chain: Chain, is_call: bool) !void {
        try common.putFirstScopeVal(Hint, self.a, &self.f.hints, scope, name, .{ .chain = chain, .is_call = is_call });
    }

    /// `-> Foo`, `-> pkg.Foo`, `-> "Foo"` (string annotation) between from..to.
    fn annotationChain(self: *Parser, from: usize, to: usize) !?Chain {
        if (from >= to) return null;
        if (self.toks[from].kind == .string and from + 1 == to) {
            const raw = self.toks[from].text;
            if (raw.len < 3) return null;
            const inner = raw[1 .. raw.len - 1];
            var n: usize = 1;
            for (inner) |ch| {
                if (ch == '.') n += 1 else if (!isIdentChar(ch)) return null;
            }
            if (inner.len == 0 or !isIdentStart(inner[0])) return null;
            const parts = try self.a.alloc([]const u8, n);
            var it = std.mem.splitScalar(u8, inner, '.');
            var k: usize = 0;
            while (it.next()) |part| : (k += 1) parts[k] = part;
            return parts;
        }
        const rc = try self.readChain(from, to);
        if (rc.chain.len == 0 or rc.next != to or isPyKeyword(rc.chain[0])) return null;
        return rc.chain;
    }

    /// Reads NAME(.NAME)* starting at i; returns chain and index after it.
    const ChainRead = struct { chain: Chain, next: usize };

    fn readChain(self: *Parser, i: usize, e: usize) !ChainRead {
        return self.readChainIn(self.a, i, e);
    }

    /// NAME(.NAME)* at i, allocated exactly once in `al`.
    fn readChainIn(self: *Parser, al: Allocator, i: usize, e: usize) !ChainRead {
        var n: usize = 0;
        var j = i;
        if (j < e and self.toks[j].kind == .name) {
            n = 1;
            j += 1;
            while (j + 1 < e and isOp(self.toks[j], ".") and self.toks[j + 1].kind == .name) {
                n += 1;
                j += 2;
            }
        }
        // Names sit at token positions i, i+2, i+4, ... (dots in between).
        const parts = try al.alloc([]const u8, n);
        for (parts, 0..) |*part, pi| part.* = self.toks[i + 2 * pi].text;
        return .{ .chain = parts, .next = j };
    }

    fn matchClose(self: *Parser, open_idx: usize, e: usize) usize {
        var d: i32 = 0;
        for (self.toks[open_idx..e], open_idx..) |t, j| {
            const step = stepBracket(t);
            d += step;
            if (step < 0 and d == 0) return j;
        }
        return e;
    }

    fn extractRefs(self: *Parser, s: usize, e: usize, scope: u32, out: *std.ArrayListUnmanaged(Ref)) !void {
        // Names already consumed as part of a call-result chain (Foo().bar()).
        const consumed = try self.tmp.alloc(bool, e - s);
        defer self.tmp.free(consumed);
        @memset(consumed, false);
        var i = s;
        while (i < e) {
            const t = self.toks[i];
            if (t.kind != .name or isPyKeyword(t.text) or consumed[i - s]) {
                i += 1;
                continue;
            }
            if (i > s and isOp(self.toks[i - 1], ".")) {
                // attribute of a non-name expression: foo().bar(), x[0].bar(), "s".join()
                if (i + 1 < e and isOp(self.toks[i + 1], "(")) {
                    const ch = try self.tmp.alloc([]const u8, 2);
                    ch[0] = "";
                    ch[1] = t.text;
                    try out.append(self.tmp, .{ .scope = scope, .chain = ch, .is_call = true, .line = t.line });
                }
                i += 1;
                continue;
            }
            // type(self)(...) constructs the receiver's class
            if (std.mem.eql(u8, t.text, "type") and i + 4 < e and isOp(self.toks[i + 1], "(") and
                (isName(self.toks[i + 2], "self") or isName(self.toks[i + 2], "cls")) and
                isOp(self.toks[i + 3], ")") and isOp(self.toks[i + 4], "("))
            {
                const ch = try self.tmp.alloc([]const u8, 2);
                ch[0] = "self";
                ch[1] = "__class__";
                try out.append(self.tmp, .{ .scope = scope, .chain = ch, .is_call = true, .line = t.line });
                i += 4;
                continue;
            }
            // super().name(...)
            if (std.mem.eql(u8, t.text, "super") and i + 4 < e and isOp(self.toks[i + 1], "(")) {
                const close = self.matchClose(i + 1, e);
                if (close + 2 < e and isOp(self.toks[close + 1], ".") and self.toks[close + 2].kind == .name) {
                    const ch = try self.tmp.alloc([]const u8, 2);
                    ch[0] = "super()";
                    ch[1] = self.toks[close + 2].text;
                    const is_call = close + 3 < e and isOp(self.toks[close + 3], "(");
                    try out.append(self.tmp, .{ .scope = scope, .chain = ch, .is_call = is_call, .line = t.line });
                    i = close + 3;
                    continue;
                }
            }
            const rc = try self.readChainIn(self.tmp, i, e);
            const next = rc.next;
            const is_call = next < e and isOp(self.toks[next], "(");
            const is_target = next < e and isOp(self.toks[next], "=");
            const bare_self = rc.chain.len == 1 and (std.mem.eql(u8, t.text, "self") or std.mem.eql(u8, t.text, "cls"));
            if (is_call or (!is_target and !bare_self)) {
                const args: []const Arg = if (is_call) try self.callArgs(next, e) else &.{};
                try out.append(self.tmp, .{ .scope = scope, .chain = rc.chain, .is_call = is_call, .line = t.line, .args = args });
            }
            if (!is_call) try self.implicitRefs(s, e, i, next, rc.chain, scope, t.line, out);
            // Foo(...).bar(...).baz -> chains {Foo, (), bar}, {Foo, (), bar, (), baz}
            if (is_call) {
                var parts: std.ArrayListUnmanaged([]const u8) = .empty;
                try parts.appendSlice(self.tmp, rc.chain);
                var open = next;
                while (true) {
                    const close = self.matchClose(open, e);
                    if (close + 2 >= e or !isOp(self.toks[close + 1], ".") or self.toks[close + 2].kind != .name) break;
                    const nm = self.toks[close + 2];
                    consumed[close + 2 - s] = true;
                    try parts.append(self.tmp, "()");
                    try parts.append(self.tmp, nm.text);
                    const sub_call = close + 3 < e and isOp(self.toks[close + 3], "(");
                    const ch = try self.tmp.dupe([]const u8, parts.items);
                    try out.append(self.tmp, .{ .scope = scope, .chain = ch, .is_call = sub_call, .line = nm.line });
                    if (!sub_call) break;
                    open = close + 3;
                }
            }
            i = next;
        }
    }

    fn addImplicit(self: *Parser, chain: Chain, dunder: []const u8, scope: u32, line: u32, out: *std.ArrayListUnmanaged(Ref)) !void {
        const ch = try self.tmp.alloc([]const u8, chain.len + 1);
        @memcpy(ch[0..chain.len], chain);
        ch[chain.len] = dunder;
        try out.append(self.tmp, .{ .scope = scope, .chain = ch, .is_call = true, .line = line, .implicit = true });
    }

    /// Implicit dunder calls on the operand chain at tokens i..next.
    fn implicitRefs(self: *Parser, s: usize, e: usize, i: usize, next: usize, chain: Chain, scope: u32, line: u32, out: *std.ArrayListUnmanaged(Ref)) !void {
        if (chain.len == 0) return;
        // left operand of a binary operator / subscript
        if (next < e) {
            const nt = self.toks[next];
            if (binDunder(nt)) |b| try self.addImplicit(chain, b.dunder, scope, line, out);
            if (isOp(nt, "[")) {
                const close = self.matchClose(next, e);
                const store = close + 1 < e and isOp(self.toks[close + 1], "=");
                try self.addImplicit(chain, if (store) "__setitem__" else "__getitem__", scope, line, out);
            }
        }
        if (i <= s) return;
        const pv = self.toks[i - 1];
        // right operand of a binary operator (not unary: the token before the operator ends an operand)
        if (binDunder(pv)) |b| {
            if (b.reflected) |rd| {
                if (i >= s + 2) {
                    const before = self.toks[i - 2];
                    const ends_operand = before.kind == .name or before.kind == .number or before.kind == .string or
                        isOp(before, ")") or isOp(before, "]");
                    const after_ok = next >= e or !isOp(self.toks[next], "[");
                    if (ends_operand and after_ok and !(before.kind == .name and isPyKeyword(before.text))) {
                        try self.addImplicit(chain, rd, scope, line, out);
                    }
                }
            }
        }
        // `x in a` -> a.__contains__;  `for v in a` -> a.__iter__
        if (isName(pv, "in")) {
            var fors: usize = 0;
            var ins: usize = 0;
            var k = s;
            while (k + 1 < i) : (k += 1) {
                if (isName(self.toks[k], "for")) fors += 1;
                if (isName(self.toks[k], "in")) ins += 1;
            }
            try self.addImplicit(chain, if (fors > ins) "__iter__" else "__contains__", scope, line, out);
        }
        // len(a), str(a), ... with `a` as the only argument
        if (isOp(pv, "(") and i >= s + 2 and next < e and isOp(self.toks[next], ")")) {
            const fnt = self.toks[i - 2];
            if (fnt.kind == .name and !(i >= s + 3 and isOp(self.toks[i - 3], "."))) {
                for (wrapper_dunders) |wd| {
                    if (std.mem.eql(u8, fnt.text, wd[0])) try self.addImplicit(chain, wd[1], scope, line, out);
                }
            }
        }
        // with a:  /  with a as b:
        if (isName(pv, "with") or (isName(pv, "async") and false)) {
            try self.addImplicit(chain, "__enter__", scope, line, out);
            try self.addImplicit(chain, "__exit__", scope, line, out);
        }
    }

    /// Arguments of the call whose '(' is at `open`; empty unless one is a plain name/attribute.
    fn callArgs(self: *Parser, open: usize, e: usize) ![]const Arg {
        const close = self.matchClose(open, e);
        if (close >= e or close == open + 1) return &.{};
        var out: std.ArrayListUnmanaged(Arg) = .empty;
        var any = false;
        var part = open + 1;
        var d: i32 = 0;
        var k = open + 1;
        while (k <= close) : (k += 1) {
            const t = self.toks[k];
            const at_end = k == close;
            if (!at_end) d += stepBracket(t);
            if (!(at_end or (d == 0 and isOp(t, ",")))) continue;
            if (part < k) {
                var arg = Arg{};
                var vs = part;
                if (isOp(self.toks[part], "*")) {
                    arg.kw = "*";
                    vs = k; // no value mapping
                } else if (isOp(self.toks[part], "**")) {
                    arg.kw = "**";
                    vs = k;
                } else if (part + 1 < k and self.toks[part].kind == .name and isOp(self.toks[part + 1], "=")) {
                    arg.kw = self.toks[part].text;
                    vs = part + 2;
                }
                if (vs < k) {
                    const rc = try self.readChainIn(self.tmp, vs, k);
                    if (rc.chain.len > 0 and rc.next == k and !isPyKeyword(rc.chain[0])) {
                        arg.chain = rc.chain;
                        any = true;
                    }
                }
                try out.append(self.tmp, arg);
            }
            part = k + 1;
        }
        if (!any) return &.{};
        return out.items;
    }

    fn parse(self: *Parser) !void {
        var s: usize = 0;
        var first_stmt = true;
        while (s < self.toks.len) {
            var e = s;
            while (e < self.toks.len and self.toks[e].kind != .newline) : (e += 1) {}
            if (e > s) {
                try self.statement(s, e, first_stmt);
                first_stmt = false;
            }
            s = e + 1;
        }
    }

    fn allStrings(self: *Parser, s: usize, e: usize) bool {
        var i = s;
        while (i < e) : (i += 1) if (self.toks[i].kind != .string) return false;
        return true;
    }

    fn statement(self: *Parser, s: usize, e: usize, first_stmt: bool) !void {
        const f = self.f;
        const ind = self.toks[s].indent;
        const last_line = self.toks[e - 1].end_line;

        if (self.pending_doc != NONE) {
            const d = &f.defs.items[self.pending_doc];
            if (ind > d.header_indent and self.allStrings(s, e)) {
                d.doc = try docFromString(self.a, self.toks[s].text);
            }
            self.pending_doc = NONE;
        }
        if (first_stmt and ind == 0 and self.allStrings(s, e)) {
            f.doc = try docFromString(self.a, self.toks[s].text);
        }

        while (self.stack.items.len > 0 and f.defs.items[self.stack.items[self.stack.items.len - 1]].header_indent >= ind) {
            _ = self.stack.pop();
        }
        for (self.stack.items) |di| {
            if (f.defs.items[di].line_end < last_line) f.defs.items[di].line_end = last_line;
        }
        const scope: u32 = if (self.stack.items.len > 0) self.stack.items[self.stack.items.len - 1] else NONE;
        const t0 = self.toks[s];
        try self.collectTerms(s, e, scope);

        if (isOp(t0, "@")) {
            try self.extractRefs(s + 1, e, scope, &self.pending_decorators);
            return;
        }
        const is_async_def = isName(t0, "async") and s + 1 < e and isName(self.toks[s + 1], "def");
        if (isName(t0, "def") or is_async_def) {
            try self.defStmt(s, e, scope, if (is_async_def) s + 1 else s, ind);
            return;
        }
        if (isName(t0, "class")) {
            try self.classStmt(s, e, scope, ind);
            return;
        }
        // Decorators only precede def/class; anything else drops them back into scope.
        if (self.pending_decorators.items.len > 0) {
            for (self.pending_decorators.items) |r| try self.refs.append(self.tmp, r);
            self.pending_decorators.clearRetainingCapacity();
        }
        if (isName(t0, "import")) {
            try self.importStmt(s + 1, e);
            return;
        }
        if (isName(t0, "from")) {
            var k = s + 1;
            while (k < e and !isName(self.toks[k], "import")) : (k += 1) {}
            if (k < e) {
                try self.fromImportStmt(s + 1, k, k + 1, e);
                return;
            }
        }
        try self.simpleStmt(s, e, scope);
    }

    /// Body vocabulary of the innermost def (or the module): identifiers and words inside
    /// string literals (error codes, messages). Capped per symbol.
    fn collectTerms(self: *Parser, s: usize, e: usize, scope: u32) !void {
        const list = if (scope == NONE) &self.f.module_terms else &self.f.defs.items[scope].terms;
        const cap = 800;
        var k = s;
        while (k < e and list.items.len < cap) : (k += 1) {
            const t = self.toks[k];
            if (t.kind == .name) {
                if (t.text.len >= 2 and !isPyKeyword(t.text) and !isSelfName(t.text)) try list.append(self.a, t.text);
            } else if (t.kind == .string) {
                var w = t.text;
                // skip the prefix and opening quote
                while (w.len > 0 and w[0] != '"' and w[0] != '\'') w = w[1..];
                var i: usize = 0;
                while (i < w.len and list.items.len < cap) {
                    if (!isIdentChar(w[i])) {
                        i += 1;
                        continue;
                    }
                    const ws = i;
                    while (i < w.len and isIdentChar(w[i])) : (i += 1) {}
                    if (i - ws >= 3) try list.append(self.a, w[ws..i]);
                }
            }
        }
    }

    fn headerColon(self: *Parser, from: usize, e: usize) usize {
        var d: i32 = 0;
        for (self.toks[from..e], from..) |t, j| {
            d += stepBracket(t);
            if (d == 0 and isOp(t, ":")) return j;
        }
        return e;
    }

    fn newDef(self: *Parser, name: []const u8, kind: DefKind, scope: u32, ind: u32, s: usize, hc: usize, e: usize) !u32 {
        const f = self.f;
        const qual = if (scope == NONE) name else try std.fmt.allocPrint(self.a, "{s}.{s}", .{ f.defs.items[scope].qual, name });
        const sig_end_tok = if (hc < e) hc else e - 1;
        const sig_end = self.toks[sig_end_tok].start + self.toks[sig_end_tok].text.len;
        const sig = try common.collapseSignatureWs(self.a, self.src[self.toks[s].start..sig_end], 400, false);
        const idx: u32 = @intCast(f.defs.items.len);
        try f.defs.append(self.a, .{
            .name = name,
            .qual = qual,
            .kind = kind,
            .is_test = kind != .class and std.mem.startsWith(u8, name, "test"),
            .parent = scope,
            .header_indent = ind,
            .line_start = self.toks[s].line,
            .line_end = self.toks[sig_end_tok].end_line,
            .signature = sig,
        });
        const property_decorators = [_][]const u8{ "property", "cached_property", "getter", "setter", "deleter", "abstractproperty" };
        for (self.pending_decorators.items) |r| {
            if (r.chain.len > 0 and inList(&property_decorators, r.chain[r.chain.len - 1])) f.defs.items[idx].is_property = true;
            if (r.chain.len == 1 and std.mem.eql(u8, r.chain[0], "staticmethod")) f.defs.items[idx].is_staticmethod = true;
            if (r.chain.len == 1 and std.mem.eql(u8, r.chain[0], "classmethod")) f.defs.items[idx].is_classmethod = true;
            try self.refs.append(self.tmp, r);
            var rr = r;
            rr.scope = idx;
            rr.is_call = false;
            try self.refs.append(self.tmp, rr);
        }
        self.pending_decorators.clearRetainingCapacity();
        return idx;
    }

    fn defStmt(self: *Parser, s: usize, e: usize, scope: u32, def_tok: usize, ind: u32) !void {
        const f = self.f;
        const name_i = def_tok + 1;
        if (name_i >= e or self.toks[name_i].kind != .name) return self.simpleStmt(s, e, scope);
        const name = self.toks[name_i].text;
        var p_open = name_i + 1;
        var p_close = p_open;
        if (p_open < e and isOp(self.toks[p_open], "[")) {
            // PEP 695 generics: def f[T](x: T)
            const g_close = self.matchClose(p_open, e);
            if (g_close + 1 < e and isOp(self.toks[g_close + 1], "(")) p_open = g_close + 1;
        }
        if (p_open < e and isOp(self.toks[p_open], "(")) p_close = self.matchClose(p_open, e);
        const hc = self.headerColon(p_close, e);
        const kind: DefKind = if (scope != NONE and f.defs.items[scope].kind == .class) .method else .func;
        const idx = try self.newDef(name, kind, scope, ind, s, hc, e);

        // Single-pass parameter scan: locals, ordered positional params, default aliases, and annotations.
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        var stop_pos = false;
        var d: i32 = 0;
        var j = p_open;
        while (j < p_close and j < e) : (j += 1) {
            const t = self.toks[j];
            d += stepBracket(t);
            if (d != 1 or j == p_open) continue;
            const pv = self.toks[j - 1];
            const after_sep = isOp(pv, "(") or isOp(pv, ",");
            if (after_sep and (isOp(t, "*") or isOp(t, "**"))) stop_pos = true;
            if (t.kind == .name and (after_sep or isOp(pv, "*") or isOp(pv, "**"))) {
                if (after_sep and !stop_pos) try names.append(self.a, t.text);
                try self.addLocal(idx, t.text);
                var q = j + 1;
                var qd: i32 = 1;
                while (q < p_close) : (q += 1) {
                    const qt = self.toks[q];
                    qd += stepBracket(qt);
                    if (qd == 1 and isOp(qt, ",")) break;
                    if (qd == 1 and isOp(qt, "=")) {
                        const dc = try self.readChain(q + 1, p_close + 1);
                        if (dc.chain.len > 0 and !isPyKeyword(dc.chain[0]) and dc.next <= p_close and (isOp(self.toks[dc.next], ",") or dc.next == p_close)) {
                            const one = try self.a.alloc(Chain, 1);
                            one[0] = dc.chain;
                            try self.addAlias(idx, t.text, one);
                        }
                        break;
                    }
                }
                if (j + 2 < e and isOp(self.toks[j + 1], ":") and self.toks[j + 2].kind == .name) {
                    const rc = try self.readChain(j + 2, e);
                    if (rc.next < e and (isOp(self.toks[rc.next], ",") or isOp(self.toks[rc.next], ")") or isOp(self.toks[rc.next], "="))) {
                        try self.addHint(idx, t.text, rc.chain, false);
                    }
                }
            }
        }
        f.defs.items[idx].params = try names.toOwnedSlice(self.a);
        if (p_close + 1 < hc and isOp(self.toks[p_close + 1], "->")) {
            f.defs.items[idx].ret_ann = try self.annotationChain(p_close + 2, hc);
        }
        if (name_i + 1 < hc) try self.extractRefs(name_i + 1, @min(hc, e), idx, &self.refs);
        try self.stack.append(self.tmp, idx);
        if (hc + 1 < e) try self.simpleStmt(hc + 1, e, idx) else self.pending_doc = idx;
    }

    fn classStmt(self: *Parser, s: usize, e: usize, scope: u32, ind: u32) !void {
        const f = self.f;
        const name_i = s + 1;
        if (name_i >= e or self.toks[name_i].kind != .name) return self.simpleStmt(s, e, scope);
        const name = self.toks[name_i].text;
        var j = name_i + 1;
        if (j < e and isOp(self.toks[j], "[")) j = self.matchClose(j, e) + 1;
        var bases: std.ArrayListUnmanaged(Chain) = .empty;
        var p_close = j;
        if (j < e and isOp(self.toks[j], "(")) {
            p_close = self.matchClose(j, e);
            var part_s = j + 1;
            var d: i32 = 0;
            var k = j + 1;
            while (k <= p_close and k < e) : (k += 1) {
                const t = self.toks[k];
                const at_end = k == p_close;
                if (!at_end) d += stepBracket(t);
                if (at_end or (d == 0 and isOp(t, ","))) {
                    if (part_s < k and self.toks[part_s].kind == .name) {
                        const rc = try self.readChain(part_s, k);
                        if (!(rc.next < k and isOp(self.toks[rc.next], "=")) and rc.chain.len > 0) try bases.append(self.a, rc.chain);
                    }
                    part_s = k + 1;
                }
            }
        }
        const hc = self.headerColon(if (p_close > j) p_close else j, e);
        const idx = try self.newDef(name, .class, scope, ind, s, hc, e);
        f.defs.items[idx].bases = try bases.toOwnedSlice(self.a);
        // Non-base header refs (metaclass=..., keyword args) — refs to bases become inherits edges.
        if (p_close > j) {
            var tmp: std.ArrayListUnmanaged(Ref) = .empty;
            defer tmp.deinit(self.tmp);
            try self.extractRefs(j + 1, p_close, idx, &tmp);
            for (tmp.items) |r| {
                var is_base = false;
                for (f.defs.items[idx].bases) |b| {
                    if (chainEql(b, r.chain)) is_base = true;
                }
                if (!is_base) try self.refs.append(self.tmp, r);
            }
        }
        try self.stack.append(self.tmp, idx);
        if (hc + 1 < e) {
            try self.simpleStmt(hc + 1, e, idx);
        } else {
            self.pending_doc = idx;
        }
    }

    fn importStmt(self: *Parser, s: usize, e: usize) !void {
        var i = s;
        while (i < e) {
            const rc = try self.readChain(i, e);
            if (rc.chain.len == 0) {
                i += 1;
                continue;
            }
            var j = rc.next;
            const dotted = try std.mem.join(self.a, ".", rc.chain);
            if (j + 1 < e and isName(self.toks[j], "as") and self.toks[j + 1].kind == .name) {
                try self.f.bindings.append(self.a, .{ .name = self.toks[j + 1].text, .module = dotted });
                j += 2;
            } else {
                try self.f.bindings.append(self.a, .{ .name = rc.chain[0], .module = rc.chain[0] });
            }
            i = j;
            while (i < e and !isOp(self.toks[i], ",")) : (i += 1) {}
            i += 1;
        }
    }

    fn fromImportStmt(self: *Parser, ms: usize, me: usize, ns: usize, ne: usize) !void {
        var level: u32 = 0;
        var i = ms;
        while (i < me and (isOp(self.toks[i], ".") or isOp(self.toks[i], "..."))) : (i += 1) {
            level += @intCast(self.toks[i].text.len);
        }
        const rc = try self.readChain(i, me);
        const mod = try std.mem.join(self.a, ".", rc.chain);
        var j = ns;
        while (j < ne) {
            const t = self.toks[j];
            if (isOp(t, "*")) {
                try self.f.star_rel.append(self.a, .{ .level = level, .module = mod });
                j += 1;
                continue;
            }
            if (t.kind == .name and !isName(t, "as")) {
                var bind_name = t.text;
                if (j + 2 < ne and isName(self.toks[j + 1], "as") and self.toks[j + 2].kind == .name) {
                    bind_name = self.toks[j + 2].text;
                    try self.f.rel_bindings.append(self.a, .{ .name = bind_name, .level = level, .module = mod, .attr = t.text });
                    j += 3;
                    continue;
                }
                try self.f.rel_bindings.append(self.a, .{ .name = bind_name, .level = level, .module = mod, .attr = t.text });
            }
            j += 1;
        }
    }

    fn compoundColon(self: *Parser, s: usize, e: usize) ?usize {
        var k = s;
        if (isName(self.toks[k], "async") and k + 1 < e) k += 1;
        const kw = self.toks[k];
        if (kw.kind != .name) return null;
        const compound = [_][]const u8{ "if", "elif", "else", "while", "for", "try", "except", "finally", "with" };
        if (!inList(&compound, kw.text)) return null;
        const c_idx = self.headerColon(k, e);
        return if (c_idx < e) c_idx else null;
    }

    fn simpleStmt(self: *Parser, s: usize, e: usize, scope: u32) !void {
        const f = self.f;
        // Return-type evidence: `return self`, `return Foo(...)`
        if (isName(self.toks[s], "return") and self.scopeIsFunc(scope)) {
            const d = &f.defs.items[scope];
            if (e == s + 2 and isName(self.toks[s + 1], "self")) {
                d.ret_self = true;
            } else if (d.ret_calls.items.len < 4) {
                const rc = try self.readChain(s + 1, e);
                if (rc.chain.len > 0 and !isPyKeyword(rc.chain[0]) and rc.next < e and isOp(self.toks[rc.next], "(") and self.matchClose(rc.next, e) == e - 1) {
                    try d.ret_calls.append(self.a, rc.chain);
                }
            }
        }
        if (self.compoundColon(s, e)) |colon| {
            // Header (`for x in y`, `with a as b`, `except E as e`, conditions), then inline body.
            if (scope == NONE or self.scopeIsFunc(scope)) try self.headerLocals(s, colon, scope);
            try self.extractRefs(s, colon, scope, &self.refs);
            if (colon + 1 < e) try self.simpleStmt(colon + 1, e, scope);
            return;
        }
        // Assignment structure: top-level '=' positions
        var eqs: std.ArrayListUnmanaged(usize) = .empty;
        defer eqs.deinit(self.tmp);
        var d: i32 = 0;
        var j = s;
        var aug_target_end: ?usize = null;
        var ann_colon: ?usize = null;
        while (j < e) : (j += 1) {
            const t = self.toks[j];
            if (t.kind != .op) continue;
            d += stepBracket(t);
            if (d != 0) continue;
            if (isOp(t, "=")) {
                try eqs.append(self.tmp, j);
            } else if (isOp(t, ":") and ann_colon == null and eqs.items.len == 0) {
                ann_colon = j;
            } else if (t.text.len >= 2 and t.text[t.text.len - 1] == '=' and !inList(&.{ "==", "!=", "<=", ">=", ":=" }, t.text)) {
                if (aug_target_end == null) aug_target_end = j;
            }
        }
        const first_kw = self.toks[s].kind == .name and isPyKeyword(self.toks[s].text);

        // Function-local names (and module-level globals)
        if (scope == NONE or self.scopeIsFunc(scope)) {
            var seg_s = s;
            for (eqs.items) |eq| {
                try self.targetNames(seg_s, if (ann_colon) |ac| @min(ac, eq) else eq, scope);
                seg_s = eq + 1;
            }
            if (aug_target_end) |ae| try self.targetNames(s, ae, scope);
            if (ann_colon) |ac| {
                if (!first_kw) try self.targetNames(s, ac, scope);
            }
            try self.headerLocals(s, e, scope);
        }

        // Types and aliases:  x = Foo(...)  x = obj.attr  x: Foo  self.x = ...  self.x: Foo
        // (in a class body, NAME = ... / NAME: Foo describe the class attribute NAME)
        const is_class_body = scope != NONE and f.defs.items[scope].kind == .class;
        const lhs_end = if (ann_colon) |ac| ac else if (eqs.items.len > 0) eqs.items[0] else e;
        const lhs_name = lhs_end == s + 1 and self.toks[s].kind == .name and !first_kw;
        const lhs_self_attr = lhs_end == s + 3 and (isName(self.toks[s], "self") or isName(self.toks[s], "cls")) and
            isOp(self.toks[s + 1], ".") and self.toks[s + 2].kind == .name;
        if (eqs.items.len == 1 and !first_kw) {
            const eq = eqs.items[0];
            var rs = eq + 1;
            var re = e;
            // staticmethod(f) / classmethod(f) wrappers are transparent
            if (rs + 2 < e and (isName(self.toks[rs], "staticmethod") or isName(self.toks[rs], "classmethod")) and
                isOp(self.toks[rs + 1], "(") and self.matchClose(rs + 1, e) == e - 1)
            {
                rs += 2;
                re = e - 1;
            }
            const rhs = try self.readChain(rs, re);
            const rhs_is_call = rhs.chain.len > 0 and rhs.next < re and isOp(self.toks[rhs.next], "(") and self.matchClose(rhs.next, re) == re - 1;
            var alts: []const Chain = if (rhs_is_call) &.{} else try self.rhsAlternatives(rs, re);
            // p = partial(f, ...): calling p runs f
            const is_partial = rhs_is_call and std.mem.eql(u8, rhs.chain[rhs.chain.len - 1], "partial");
            if (is_partial) {
                const pargs = try self.callArgs(rhs.next, re);
                if (pargs.len > 0 and pargs[0].kw == null and pargs[0].chain.len > 0) {
                    const one = try self.a.alloc(Chain, 1);
                    one[0] = try self.a.dupe([]const u8, pargs[0].chain);
                    alts = one;
                }
            }
            const attr_cls: u32 = if (lhs_name and is_class_body) scope else if (lhs_self_attr) enclosingClassInDefs(f.defs.items, scope) else NONE;
            const attr_name: []const u8 = if (lhs_name) self.toks[s].text else if (lhs_self_attr) self.toks[s + 2].text else "";
            if (attr_cls != NONE) {
                if (rhs_is_call) try f.attr_types.append(self.a, .{ .class_idx = attr_cls, .attr = attr_name, .chain = rhs.chain, .scope = scope, .is_instance = true, .from_call = true });
                for (alts) |alt| try f.attr_types.append(self.a, .{ .class_idx = attr_cls, .attr = attr_name, .chain = alt, .scope = scope, .is_instance = false });
            } else if (lhs_name) {
                if (rhs_is_call and !is_partial) try self.addHint(scope, attr_name, rhs.chain, true);
                if (alts.len > 0) {
                    if (scope == NONE) try f.bindings.append(self.a, .{ .name = attr_name, .alias = alts }) else try self.addAlias(scope, attr_name, alts);
                }
            }
        }
        if (ann_colon) |ac| {
            if (!first_kw and ac + 1 < e and self.toks[ac + 1].kind == .name) {
                const rc = try self.readChain(ac + 1, e);
                if (rc.next == e or isOp(self.toks[rc.next], "=")) {
                    const attr_cls: u32 = if (lhs_name and is_class_body) scope else if (lhs_self_attr) enclosingClassInDefs(f.defs.items, scope) else NONE;
                    if (attr_cls != NONE) {
                        try f.attr_types.append(self.a, .{ .class_idx = attr_cls, .attr = if (lhs_name) self.toks[s].text else self.toks[s + 2].text, .chain = rc.chain, .scope = scope, .is_instance = true });
                    } else if (lhs_name) {
                        try self.addHint(scope, self.toks[s].text, rc.chain, false);
                    }
                }
            }
        }

        try self.extractRefs(s, e, scope, &self.refs);
    }

    /// Names bound by `for x in`, `as x`, `x :=` and `lambda x:` anywhere in s..e.
    fn headerLocals(self: *Parser, s: usize, e: usize, scope: u32) !void {
        var k = s;
        while (k < e) : (k += 1) {
            const t = self.toks[k];
            if (isName(t, "for")) {
                var m = k + 1;
                while (m < e and !isName(self.toks[m], "in")) : (m += 1) {
                    if (self.toks[m].kind == .name) try self.addLocal(scope, self.toks[m].text);
                }
            } else if (isName(t, "as") and k + 1 < e and self.toks[k + 1].kind == .name) {
                try self.addLocal(scope, self.toks[k + 1].text);
            } else if (isOp(t, ":=") and k > s and self.toks[k - 1].kind == .name) {
                try self.addLocal(scope, self.toks[k - 1].text);
            } else if (isName(t, "lambda")) {
                var m = k + 1;
                while (m < e and !isOp(self.toks[m], ":")) : (m += 1) {
                    if (self.toks[m].kind == .name) try self.addLocal(scope, self.toks[m].text);
                }
            }
        }
    }

    fn targetNames(self: *Parser, s: usize, e: usize, scope: u32) !void {
        var d: i32 = 0;
        for (self.toks[s..e], s..) |t, k| {
            d += stepBracket(t);
            if (t.kind == .name and d <= 1) {
                const prev_dot = k > s and isOp(self.toks[k - 1], ".");
                const next_attr = k + 1 < e and (isOp(self.toks[k + 1], ".") or isOp(self.toks[k + 1], "["));
                if (!prev_dot and !next_attr) try self.addLocal(scope, t.text);
            }
        }
    }
};

fn isTestPath(p: []const u8) bool {
    const base = if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[i + 1 ..] else p;
    return std.mem.startsWith(u8, p, "test/") or std.mem.startsWith(u8, p, "tests/") or
        std.mem.indexOf(u8, p, "/test/") != null or std.mem.indexOf(u8, p, "/tests/") != null or
        std.mem.startsWith(u8, base, "test_") or std.mem.endsWith(u8, base, "_test.py") or
        std.mem.eql(u8, base, "conftest.py");
}

fn isSelfName(s: []const u8) bool {
    return std.mem.eql(u8, s, "self") or std.mem.eql(u8, s, "cls");
}

fn chainEql(x: Chain, y: Chain) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

/// `a` owns the parsed model; `tmp` is used for the token array and parser scratch,
/// which are freed before returning.
pub fn parseFile(a: Allocator, tmp: Allocator, rel_path: []const u8, src: []const u8) !PyFile {
    var f = PyFile{ .rel_path = rel_path };
    var n: u32 = 1;
    for (src) |ch| {
        if (ch == '\n') n += 1;
    }
    f.n_lines = n;
    var scratch = std.heap.ArenaAllocator.init(tmp);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const toks = try tokenize(sa, src);
    var p = Parser{ .a = a, .tmp = sa, .src = src, .toks = toks, .f = &f };
    try p.parse();
    for (p.pending_decorators.items) |r| try p.refs.append(sa, r);

    var keep: usize = 0;
    for (p.refs.items) |r| if (keepRef(&f, r)) {
        keep += 1;
    };
    try f.refs.ensureTotalCapacityPrecise(a, keep);
    for (p.refs.items) |r| if (keepRef(&f, r)) {
        var rr = r;
        rr.chain = try a.dupe([]const u8, r.chain);
        if (r.args.len > 0) {
            const args = try a.alloc(Arg, r.args.len);
            for (r.args, args) |src_arg, *dst| dst.* = .{ .kw = src_arg.kw, .chain = try a.dupe([]const u8, src_arg.chain) };
            rr.args = args;
        }
        f.refs.appendAssumeCapacity(rr);
    };
    return f;
}

fn keepRef(f: *const PyFile, r: Ref) bool {
    if (!r.is_call and r.scope != NONE and r.chain.len == 1 and r.chain[0].len > 0 and !isSelfName(r.chain[0])) {
        var kb: KeyBuf = undefined;
        const key = lookupKey(&kb, r.scope, r.chain[0]);
        if (f.locals.contains(key) and !f.hints.contains(key) and !f.aliases.contains(key)) return false;
    }
    return true;
}

// ── Resolver ─────────────────────────────────────────────────────────────────

pub const TargetKind = enum { none, local, external, module, def };

pub const Target = struct {
    kind: TargetKind = .none,
    file: u32 = 0,
    def: u32 = 0,
    instance: bool = false,
    typed: bool = false,
    exact: bool = false,
};

pub const OutSymbol = common.GraphSymbol;
pub const OutEdge = common.GraphEdge;

fn joinTerms(a: Allocator, terms: []const []const u8) ![]const u8 {
    if (terms.len == 0) return "";
    var all: std.ArrayListUnmanaged([]const u8) = .empty;
    for (terms) |t| {
        try all.append(a, t);
        var start: usize = 0;
        var i: usize = 1;
        while (i <= t.len) : (i += 1) {
            if (i == t.len or (std.ascii.isUpper(t[i]) and std.ascii.isLower(t[i - 1]))) {
                if ((start > 0 or i < t.len) and i - start >= 3) try all.append(a, t[start..i]);
                start = i;
            }
        }
    }
    return common.sortDedupSpaceJoined(a, all.items);
}

pub const Stats = struct {
    call_sites: usize = 0,
    calls_same_file: usize = 0,
    calls_imported: usize = 0,
    calls_typed: usize = 0,
    calls_unique: usize = 0,
    calls_override: usize = 0,
    calls_implicit: usize = 0,
    calls_unresolved: usize = 0,
    calls_external: usize = 0,
    calls_builtin: usize = 0,
    references: usize = 0,
    inherits: usize = 0,
};

const py_builtins = [_][]const u8{
    "abs",                "aiter",               "all",               "anext",             "any",                "ascii",              "bin",
    "bool",               "breakpoint",          "bytearray",         "bytes",             "callable",           "chr",                "classmethod",
    "compile",            "complex",             "delattr",           "dict",              "dir",                "divmod",             "enumerate",
    "eval",               "exec",                "filter",            "float",             "format",             "frozenset",          "getattr",
    "globals",            "hasattr",             "hash",              "help",              "hex",                "id",                 "input",
    "int",                "isinstance",          "issubclass",        "iter",              "len",                "list",               "locals",
    "map",                "max",                 "memoryview",        "min",               "next",               "object",             "oct",
    "open",               "ord",                 "pow",               "print",             "property",           "range",              "repr",
    "reversed",           "round",               "set",               "setattr",           "slice",              "sorted",             "staticmethod",
    "str",                "sum",                 "super",             "tuple",             "type",               "vars",               "zip",
    "__import__",         "Exception",           "ValueError",        "TypeError",         "KeyError",           "IndexError",         "AttributeError",
    "RuntimeError",       "NotImplementedError", "OSError",           "IOError",           "ImportError",        "StopIteration",      "AssertionError",
    "LookupError",        "ArithmeticError",     "ZeroDivisionError", "UnicodeError",      "UnicodeDecodeError", "UnicodeEncodeError", "Warning",
    "DeprecationWarning", "UserWarning",         "RuntimeWarning",    "FileNotFoundError", "PermissionError",    "TimeoutError",       "BaseException",
};

/// Methods of builtin types that are far more often called on builtins than on
/// repository classes; never resolved by the unique-method fallback.
const common_methods = [_][]const u8{
    "get",     "items",      "keys",      "values",     "append",   "extend",       "pop",
    "update",  "add",        "remove",    "discard",    "join",     "split",        "rsplit",
    "strip",   "lstrip",     "rstrip",    "format",     "replace",  "startswith",   "endswith",
    "lower",   "upper",      "read",      "write",      "close",    "open",         "copy",
    "sort",    "index",      "count",     "insert",     "clear",    "setdefault",   "encode",
    "decode",  "find",       "rfind",     "match",      "search",   "sub",          "group",
    "groups",  "splitlines", "partition", "rpartition", "readline", "readlines",    "flush",
    "seek",    "tell",       "isdigit",   "isalpha",    "title",    "capitalize",   "fromkeys",
    "popitem", "reverse",    "issubset",  "issuperset", "union",    "intersection", "difference",
    "exists",  "mkdir",      "send",      "recv",       "acquire",  "release",      "wait",
    "put",     "start",      "run",       "stop",       "set",      "is_set",       "fileno",
};

const UniqueEntry = struct { count: u32, file: u32, def: u32 };
const max_overrides = 8;

pub const Resolver = struct {
    a: Allocator,
    files: []PyFile,
    mod_map: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,
    top_unique: std.StringHashMapUnmanaged(UniqueEntry) = .empty,
    all_unique: std.StringHashMapUnmanaged(UniqueEntry) = .empty,
    children: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(u64)) = .empty,
    attr_memo: std.StringHashMapUnmanaged(Target) = .empty,
    override_memo: std.StringHashMapUnmanaged([]const Target) = .empty,
    member_memo: std.StringHashMapUnmanaged(Target) = .empty,
    mro_memo: std.AutoHashMapUnmanaged(u64, []const u64) = .empty,
    cut: bool = false,
    attr_busy: std.StringHashMapUnmanaged(void) = .empty,
    member_busy: std.StringHashMapUnmanaged(void) = .empty,
    mro_busy: std.AutoHashMapUnmanaged(u64, void) = .empty,
    method_defs: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u64)) = .empty,
    family_memo: std.StringHashMapUnmanaged(?Target) = .empty,
    ids: [][][]const u8 = &.{},

    fn cutShort(self: *Resolver, t: Target) Target {
        self.cut = true;
        return t;
    }

    fn beginCut(self: *Resolver) bool {
        const s = self.cut;
        self.cut = false;
        return s;
    }

    fn endCut(self: *Resolver, saved: bool) bool {
        const w = self.cut;
        self.cut = saved or w;
        return w;
    }

    fn classKey(fi: u32, di: u32) u64 {
        return (@as(u64, fi) << 32) | di;
    }

    /// Overrides of `name` below class (fi, di); empty when there are none or more than max_overrides.
    fn overridesCached(self: *Resolver, fi: u32, di: u32, name: []const u8) ![]const Target {
        var kb: [340]u8 = undefined;
        const probe = std.fmt.bufPrint(&kb, "{d}:{d}\x00{s}", .{ fi, di, name }) catch return &.{};
        if (self.override_memo.get(probe)) |hit| return hit;
        var out: std.ArrayListUnmanaged(Target) = .empty;
        try self.overrides(fi, di, name, &out);
        const res: []const Target = if (out.items.len > max_overrides) &.{} else try out.toOwnedSlice(self.a);
        try self.override_memo.put(self.a, try self.a.dupe(u8, probe), res);
        return res;
    }

    /// Methods named `name` that override it in transitive subclasses of class (fi, di).
    fn overrides(self: *Resolver, fi: u32, di: u32, name: []const u8, out: *std.ArrayListUnmanaged(Target)) !void {
        var queue: std.ArrayListUnmanaged(u64) = .empty;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        try queue.append(self.a, classKey(fi, di));
        try seen.put(self.a, classKey(fi, di), {});
        var head: usize = 0;
        while (head < queue.items.len and out.items.len <= max_overrides) : (head += 1) {
            const kids = self.children.get(queue.items[head]) orelse continue;
            for (kids.items) |k| {
                if ((try seen.getOrPut(self.a, k)).found_existing) continue;
                try queue.append(self.a, k);
                const kf: u32 = @intCast(k >> 32);
                const kd: u32 = @truncate(k);
                if (try self.child(kf, kd, name)) |m| try out.append(self.a, defTarget(kf, m));
            }
        }
    }

    fn dirOf(p: []const u8) []const u8 {
        return if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[0..i] else "";
    }

    fn commonPrefix(x: []const u8, y: []const u8) usize {
        var n: usize = 0;
        while (n < x.len and n < y.len and x[n] == y[n]) : (n += 1) {}
        return n;
    }

    pub fn findModule(self: *Resolver, name: []const u8, from_file: u32) ?u32 {
        if (name.len == 0) return null;
        const list = self.mod_map.get(name) orelse return null;
        if (list.items.len == 1) return list.items[0];
        const from_dir = dirOf(self.files[from_file].rel_path);
        var best: u32 = list.items[0];
        var best_n: usize = 0;
        for (list.items) |fi| {
            const n = commonPrefix(from_dir, dirOf(self.files[fi].rel_path));
            if (n > best_n) {
                best_n = n;
                best = fi;
            }
        }
        return best;
    }

    fn child(self: *Resolver, fi: u32, parent: u32, name: []const u8) !?u32 {
        var kb: KeyBuf = undefined;
        return self.files[fi].child.get(lookupKey(&kb, parent, name));
    }

    fn isLocal(self: *Resolver, fi: u32, scope: u32, name: []const u8) !bool {
        var kb: KeyBuf = undefined;
        return self.files[fi].locals.contains(lookupKey(&kb, scope, name));
    }

    fn hint(self: *Resolver, fi: u32, scope: u32, name: []const u8) !?Hint {
        var kb: KeyBuf = undefined;
        return self.files[fi].hints.get(lookupKey(&kb, scope, name));
    }

    fn defTarget(fi: u32, di: u32) Target {
        return .{ .kind = .def, .file = fi, .def = di };
    }

    /// An annotation `x: T`: an instance of T when T is a class (exact type unknown).
    fn instanceOf(self: *Resolver, t: Target) Target {
        if (t.kind == .def and self.files[t.file].defs.items[t.def].kind == .class) {
            var r = t;
            r.instance = true;
            r.typed = true;
            r.exact = false;
            return r;
        }
        return .{ .kind = .local };
    }

    /// The value produced by calling `t`: a constructed instance (exact class), or a
    /// function's return type, or unknown.
    fn callResult(self: *Resolver, t: Target, depth: u32) anyerror!Target {
        if (t.kind != .def) return .{ .kind = .local };
        const d = self.files[t.file].defs.items[t.def];
        if (d.kind == .class) {
            if (t.instance) return .{ .kind = .local }; // instance() -> __call__'s result: unknown
            var r = t;
            r.instance = true;
            r.typed = true;
            r.exact = true;
            return r;
        }
        return self.returnType(t.file, t.def, depth + 1);
    }

    fn hintValue(self: *Resolver, fi: u32, scope: u32, h: Hint, depth: u32) anyerror!Target {
        const t = try self.resolveChain(fi, scope, h.chain, depth + 1);
        return if (h.is_call) self.callResult(t, depth) else self.instanceOf(t);
    }

    fn returnType(self: *Resolver, fi: u32, di: u32, depth: u32) anyerror!Target {
        const f = &self.files[fi];
        if (f.ret_state[di] == 2) return f.ret_targets[di];
        if (f.ret_state[di] == 1 or depth > 12) return self.cutShort(.{ .kind = .local });
        f.ret_state[di] = 1;
        const saved = self.beginCut();
        const d = f.defs.items[di];
        var res: Target = .{ .kind = .local };
        if (d.ret_ann) |ann| res = self.instanceOf(try self.resolveChain(fi, di, ann, depth + 1));
        if (res.kind != .def) {
            for (d.ret_calls.items) |rc| {
                const r = try self.callResult(try self.resolveChain(fi, di, rc, depth + 1), depth + 1);
                if (r.kind == .def) {
                    res = r;
                    res.exact = false;
                    break;
                }
            }
        }
        if (res.kind != .def and d.ret_self and d.kind == .method and d.parent != NONE) {
            res = .{ .kind = .def, .file = fi, .def = d.parent, .instance = true, .typed = true };
        }
        if (self.endCut(saved)) {
            self.files[fi].ret_state[di] = 0;
        } else {
            self.files[fi].ret_targets[di] = res;
            self.files[fi].ret_state[di] = 2;
        }
        return res;
    }

    pub fn resolveName(self: *Resolver, fi: u32, scope: u32, name: []const u8, depth: u32) anyerror!Target {
        if (depth > 12) return self.cutShort(.{ .kind = .external });
        const f = &self.files[fi];
        var s = scope;
        var innermost = true;
        while (s != NONE) {
            const d = f.defs.items[s];
            if (d.kind != .class or innermost) {
                if (try self.child(fi, s, name)) |di| return defTarget(fi, di);
                if (d.kind != .class and try self.isLocal(fi, s, name)) {
                    if (try self.hint(fi, s, name)) |h| {
                        return self.hintValue(fi, s, h, depth);
                    }
                    var kb: KeyBuf = undefined;
                    if (f.param_types.get(lookupKey(&kb, s, name))) |pt| return pt;
                    if (f.aliases.get(lookupKey(&kb, s, name))) |alts| {
                        for (alts) |al| {
                            const t = try self.resolveChain(fi, s, al, depth + 1);
                            if (t.kind == .module) return t;
                            if (t.kind == .def) {
                                const v = try self.aliasValue(t, depth);
                                if (v.kind == .def) return v;
                            }
                        }
                    }
                    return .{ .kind = .local };
                }
            }
            innermost = false;
            s = d.parent;
        }
        if (try self.child(fi, NONE, name)) |di| return defTarget(fi, di);
        if (try self.hint(fi, NONE, name)) |h| {
            return self.hintValue(fi, NONE, h, depth);
        }
        if (f.bind_map.get(name)) |bi| return self.resolveBinding(fi, f.bindings.items[bi], depth + 1);
        for (f.stars.items) |sm| {
            if (self.findModule(sm, fi)) |mf| {
                const t = try self.lookupModuleAttr(mf, name, depth + 1);
                if (t.kind != .none) return t;
            }
        }
        // A module-level variable (A, B = symbols(...)): known to exist, type unknown.
        if (try self.isLocal(fi, NONE, name)) return .{ .kind = .local };
        return .{ .kind = .none };
    }

    fn resolveBinding(self: *Resolver, fi: u32, b: Binding, depth: u32) anyerror!Target {
        if (depth > 12) return self.cutShort(.{ .kind = .external });
        if (b.alias) |alts| {
            var last: Target = .{ .kind = .external };
            for (alts) |ch| {
                last = try self.resolveChain(fi, NONE, ch, depth + 1);
                if (last.kind == .def or last.kind == .module) return last;
            }
            return if (last.kind == .none) .{ .kind = .local } else last;
        }
        if (b.attr) |attr| {
            const sub = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ b.module, attr });
            if (self.findModule(sub, fi)) |mf| return .{ .kind = .module, .file = mf };
            if (b.module.len == 0) return .{ .kind = .external };
            if (self.findModule(b.module, fi)) |mf| {
                const t = try self.lookupModuleAttr(mf, attr, depth + 1);
                if (t.kind == .none) return .{ .kind = .external };
                return t;
            }
            return .{ .kind = .external };
        }
        if (self.findModule(b.module, fi)) |mf| return .{ .kind = .module, .file = mf };
        return .{ .kind = .external };
    }

    pub fn lookupModuleAttr(self: *Resolver, mf: u32, attr: []const u8, depth: u32) anyerror!Target {
        if (depth > 12) return self.cutShort(.{ .kind = .external });
        var kb: KeyBuf = undefined;
        const probe = lookupKey(&kb, mf, attr);
        if (self.attr_memo.get(probe)) |hit| return hit;
        if (self.attr_busy.contains(probe)) return self.cutShort(.{ .kind = .none });
        const key = try self.a.dupe(u8, probe);
        try self.attr_busy.put(self.a, key, {});
        const saved = self.beginCut();
        const t = try self.lookupModuleAttrUncached(mf, attr, depth);
        _ = self.attr_busy.remove(key);
        if (!self.endCut(saved)) try self.attr_memo.put(self.a, key, t);
        return t;
    }

    fn lookupModuleAttrUncached(self: *Resolver, mf: u32, attr: []const u8, depth: u32) anyerror!Target {
        const f = &self.files[mf];
        if (try self.child(mf, NONE, attr)) |di| return defTarget(mf, di);
        if (try self.hint(mf, NONE, attr)) |h| return self.hintValue(mf, NONE, h, depth);
        if (f.bind_map.get(attr)) |bi| return self.resolveBinding(mf, f.bindings.items[bi], depth + 1);
        if (f.module.len > 0) {
            const sub = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ f.module, attr });
            if (self.findModule(sub, mf)) |sf| return .{ .kind = .module, .file = sf };
        }
        for (f.stars.items) |sm| {
            if (self.findModule(sm, mf)) |sf| {
                if (sf != mf) {
                    const t = try self.lookupModuleAttr(sf, attr, depth + 1);
                    if (t.kind != .none) return t;
                }
            }
        }
        return .{ .kind = .none };
    }

    fn bases(self: *Resolver, fi: u32, di: u32, depth: u32) anyerror![]Target {
        const f = &self.files[fi];
        if (f.base_state[di] == 2) return f.base_targets[di];
        if (f.base_state[di] == 1) {
            self.cut = true;
            return &.{};
        }
        f.base_state[di] = 1;
        const saved = self.beginCut();
        const d = f.defs.items[di];
        var out: std.ArrayListUnmanaged(Target) = .empty;
        for (d.bases) |bc| try out.append(self.a, try self.resolveChain(fi, d.parent, bc, depth + 1));
        const res = try out.toOwnedSlice(self.a);
        if (self.endCut(saved)) {
            self.files[fi].base_state[di] = 0;
        } else {
            self.files[fi].base_targets[di] = res;
            self.files[fi].base_state[di] = 2;
        }
        return res;
    }

    fn memberOf(self: *Resolver, t: Target, attr: []const u8, depth: u32) anyerror!Target {
        if (depth > 16) return self.cutShort(.{ .kind = .external });
        switch (t.kind) {
            .module => {
                const r = try self.lookupModuleAttr(t.file, attr, depth + 1);
                return if (r.kind == .none) .{ .kind = .external } else r;
            },
            .def => {
                if (self.files[t.file].defs.items[t.def].kind != .class) return .{ .kind = .external };
                var kb: KeyBuf = undefined;
                const probe = memberKey(&kb, t.file, t.def, attr);
                var r = if (self.member_memo.get(probe)) |hit| hit else blk: {
                    if (self.member_busy.contains(probe)) break :blk self.cutShort(.{ .kind = .external });
                    const key = try self.a.dupe(u8, probe);
                    try self.member_busy.put(self.a, key, {});
                    const saved = self.beginCut();
                    const res = try self.classMember(t, attr, depth);
                    _ = self.member_busy.remove(key);
                    if (!self.endCut(saved)) try self.member_memo.put(self.a, key, res);
                    break :blk res;
                };
                if (r.kind == .def) r.typed = r.typed or t.typed;
                return r;
            },
            .local, .none, .external => return t,
        }
    }

    fn memberKey(buf: *KeyBuf, fi: u32, di: u32, attr: []const u8) []const u8 {
        if (attr.len > buf.len - 8) return "\xff\xff\xff\xff\xff\xff\xff\xff\xff";
        std.mem.writeInt(u32, buf[0..4], fi, .little);
        std.mem.writeInt(u32, buf[4..8], di, .little);
        @memcpy(buf[8 .. 8 + attr.len], attr);
        return buf[0 .. 8 + attr.len];
    }

    /// Uncached member lookup on a class: own methods/nested defs, typed attributes, then bases.
    /// Uncached member lookup on a class, walking its C3 method resolution order. In each
    /// class: own methods/nested defs, then attribute assignments. A class-body assignment
    /// shadows the bases even when its value cannot be resolved (`parser = os.path`).
    fn classMember(self: *Resolver, t: Target, attr: []const u8, depth: u32) anyerror!Target {
        for (try self.mro(t.file, t.def, depth + 1)) |ck| {
            const cf: u32 = @intCast(ck >> 32);
            const cd: u32 = @truncate(ck);
            if (try self.child(cf, cd, attr)) |di| return defTarget(cf, di);
            var kb: KeyBuf = undefined;
            const ais = self.files[cf].attr_map.get(lookupKey(&kb, cd, attr)) orelse continue;
            var shadowed = false;
            // Every assignment counts (self.x = param; ... self.x = Default()); first typed one wins.
            for (ais.items) |ai| {
                const at = self.files[cf].attr_types.items[ai];
                if (at.scope == cd) shadowed = true;
                const r = try self.resolveChain(cf, at.scope, at.chain, depth + 1);
                if (r.kind != .def) continue;
                if (at.is_instance) {
                    var inst = if (at.from_call) try self.callResult(r, depth) else self.instanceOf(r);
                    inst.exact = false; // attributes can be reassigned elsewhere
                    if (inst.kind == .def) return inst;
                    continue;
                }
                const v = try self.aliasValue(r, depth);
                if (v.kind == .def) return v;
            }
            if (shadowed) return .{ .kind = .external };
        }
        // Not found: if every class in the hierarchy is in the repo, it is an instance
        // attribute of unknown type (.local); otherwise it may come from an external base.
        return if (try self.hasExternalBase(t.file, t.def, depth)) .{ .kind = .external } else .{ .kind = .local };
    }

    fn hasExternalBase(self: *Resolver, fi: u32, di: u32, depth: u32) anyerror!bool {
        for (try self.mro(fi, di, depth + 1)) |ck| {
            const cf: u32 = @intCast(ck >> 32);
            const cd: u32 = @truncate(ck);
            for (try self.bases(cf, cd, depth + 1)) |bt| {
                if (bt.kind != .def) return true;
            }
        }
        return false;
    }

    /// When every method named `name` in the repo lives in one class hierarchy, the root's
    /// method (the class that appears in every defining class's MRO). Memoized.
    fn familyRoot(self: *Resolver, name: []const u8) !?Target {
        if (self.family_memo.get(name)) |hit| return hit;
        var res: ?Target = null;
        if (self.method_defs.get(name)) |list| {
            if (list.items.len >= 2) {
                cand: for (list.items) |ck| {
                    const cf: u32 = @intCast(ck >> 32);
                    const cd: u32 = @truncate(ck);
                    const root_cls = classKey(cf, self.files[cf].defs.items[cd].parent);
                    for (list.items) |ok| {
                        const of: u32 = @intCast(ok >> 32);
                        const od: u32 = @truncate(ok);
                        const ocls = self.files[of].defs.items[od].parent;
                        if (std.mem.indexOfScalar(u64, try self.mro(of, ocls, 0), root_cls) == null) continue :cand;
                    }
                    res = defTarget(cf, cd);
                    break;
                }
            }
        }
        try self.family_memo.put(self.a, name, res);
        return res;
    }

    /// What `x` holds after `x = <chain>` when the chain resolved to `r`: a property's value
    /// (its return type), otherwise the object itself (class, function, instance).
    fn aliasValue(self: *Resolver, r: Target, depth: u32) anyerror!Target {
        if (r.kind != .def) return r;
        const d = self.files[r.file].defs.items[r.def];
        if (d.kind == .method and d.is_property) return self.returnType(r.file, r.def, depth + 1);
        var rr = r;
        rr.typed = true;
        return rr;
    }

    /// C3 linearization over in-repo bases (external bases contribute nothing). Memoized.
    fn mro(self: *Resolver, fi: u32, di: u32, depth: u32) anyerror![]const u64 {
        const key = classKey(fi, di);
        if (self.mro_memo.get(key)) |m| return m;
        if (self.mro_busy.contains(key)) {
            self.cut = true;
            return &.{};
        }
        try self.mro_busy.put(self.a, key, {});
        const saved = self.beginCut();
        var seqs: std.ArrayListUnmanaged(std.ArrayListUnmanaged(u64)) = .empty;
        var direct: std.ArrayListUnmanaged(u64) = .empty;
        for (try self.bases(fi, di, depth + 1)) |bt| {
            if (bt.kind != .def or self.files[bt.file].defs.items[bt.def].kind != .class) continue;
            const bk = classKey(bt.file, bt.def);
            if (bk == key) continue;
            try direct.append(self.a, bk);
            var seq: std.ArrayListUnmanaged(u64) = .empty;
            try seq.appendSlice(self.a, try self.mro(bt.file, bt.def, depth + 1));
            try seqs.append(self.a, seq);
        }
        try seqs.append(self.a, direct);
        var out: std.ArrayListUnmanaged(u64) = .empty;
        try out.append(self.a, key);
        while (true) {
            var cand: ?u64 = null;
            outer: for (seqs.items) |seq| {
                if (seq.items.len == 0) continue;
                const h = seq.items[0];
                for (seqs.items) |other| {
                    if (other.items.len > 1 and std.mem.indexOfScalar(u64, other.items[1..], h) != null) continue :outer;
                }
                cand = h;
                break;
            }
            const h = cand orelse break;
            try out.append(self.a, h);
            for (seqs.items) |*seq| {
                if (seq.items.len > 0 and seq.items[0] == h) _ = seq.orderedRemove(0);
            }
        }
        for (seqs.items) |seq| for (seq.items) |k| {
            if (std.mem.indexOfScalar(u64, out.items, k) == null) try out.append(self.a, k);
        };
        _ = self.mro_busy.remove(key);
        if (!self.endCut(saved)) try self.mro_memo.put(self.a, key, out.items);
        return out.items;
    }

    pub fn resolveChain(self: *Resolver, fi: u32, scope: u32, chain: Chain, depth: u32) anyerror!Target {
        if (chain.len == 0) return .{ .kind = .external };
        if (depth > 12) return self.cutShort(.{ .kind = .external });
        const head = chain[0];
        var t: Target = undefined;
        var start: usize = 1;
        if (head.len == 0) {
            return .{ .kind = .none };
        } else if (std.mem.eql(u8, head, "self") or std.mem.eql(u8, head, "cls")) {
            const cls = enclosingClassInDefs(self.files[fi].defs.items, scope);
            if (cls == NONE) {
                t = try self.resolveName(fi, scope, head, depth + 1);
            } else {
                const is_cls = std.mem.eql(u8, head, "cls") or (chain.len >= 2 and std.mem.eql(u8, chain[1], "__class__"));
                t = .{ .kind = .def, .file = fi, .def = cls, .instance = !is_cls };
                if (chain.len >= 2 and std.mem.eql(u8, chain[1], "__class__")) start = 2;
            }
        } else if (std.mem.eql(u8, head, "super()")) {
            const cls = enclosingClassInDefs(self.files[fi].defs.items, scope);
            if (cls == NONE or chain.len < 2) return .{ .kind = .external };
            for (try self.bases(fi, cls, depth + 1)) |bt| {
                if (bt.kind != .def) continue;
                const r = try self.memberOf(bt, chain[1], depth + 1);
                if (r.kind == .def) {
                    t = r;
                    start = 2;
                    break;
                }
            } else return .{ .kind = .external };
            if (start != 2) return .{ .kind = .external };
        } else {
            t = try self.resolveName(fi, scope, head, depth + 1);
        }
        var i = start;
        while (i < chain.len) : (i += 1) {
            if (t.kind != .def and t.kind != .module) return t;
            if (std.mem.eql(u8, chain[i], "()")) {
                // Result of a call: a constructed instance or the callee's return type.
                t = try self.callResult(t, depth);
                if (t.kind != .def) return .{ .kind = .local };
                continue;
            }
            t = try self.memberOf(t, chain[i], depth + 1);
        }
        return t;
    }

    fn buildIds(self: *Resolver) !void {
        self.ids = try self.a.alloc([][]const u8, self.files.len);
        for (self.files, 0..) |f, fi| {
            const row = try self.a.alloc([]const u8, f.defs.items.len + 1);
            for (f.defs.items, 0..) |d, di| row[di] = try std.fmt.allocPrint(self.a, "{s}::{s}", .{ f.rel_path, d.qual });
            row[f.defs.items.len] = try std.fmt.allocPrint(self.a, "{s}::<module>", .{f.rel_path});
            self.ids[fi] = row;
        }
    }

    const ParamCand = struct { file: u32, def: u32, conflict: bool };

    /// One round of argument-to-parameter typing. A parameter gets a class when every
    /// resolved call site that passes a typed instance agrees on that class. Returns
    /// whether any new parameter type was found.
    fn inferParamTypes(self: *Resolver) !bool {
        var cands: std.StringHashMapUnmanaged(ParamCand) = .empty;
        defer cands.deinit(self.a);
        for (self.files, 0..) |f, fi_usize| {
            const fi: u32 = @intCast(fi_usize);
            for (f.refs.items) |ref| {
                if (!ref.is_call or ref.args.len == 0) continue;
                const t = try self.resolveChain(fi, ref.scope, ref.chain, 0);
                if (t.kind != .def) continue;
                var callee = t;
                var offset: usize = 0;
                const td = self.files[t.file].defs.items[t.def];
                switch (td.kind) {
                    .class => {
                        if (t.instance) continue;
                        callee = try self.memberOf(.{ .kind = .def, .file = t.file, .def = t.def }, "__init__", 0);
                        if (callee.kind != .def) continue;
                        offset = 1;
                    },
                    .method => {
                        if (td.is_staticmethod) {
                            offset = 0;
                        } else if (td.is_classmethod) {
                            offset = 1;
                        } else if (ref.chain.len >= 2) {
                            const rt = try self.resolveChain(fi, ref.scope, ref.chain[0 .. ref.chain.len - 1], 0);
                            // Class.method(obj, ...) passes self explicitly
                            offset = if (rt.kind == .def and !rt.instance and self.files[rt.file].defs.items[rt.def].kind == .class and !isSelfName(ref.chain[0])) 0 else 1;
                        } else continue;
                    },
                    .func => {},
                }
                const cd = self.files[callee.file].defs.items[callee.def];
                var pos: usize = offset;
                for (ref.args) |arg| {
                    var pname: ?[]const u8 = null;
                    if (arg.kw) |kw| {
                        if (std.mem.eql(u8, kw, "*")) break;
                        if (std.mem.eql(u8, kw, "**")) continue;
                        for (cd.params) |p| if (std.mem.eql(u8, p, kw)) {
                            pname = p;
                        };
                    } else {
                        if (pos < cd.params.len) pname = cd.params[pos];
                        pos += 1;
                    }
                    const pn = pname orelse continue;
                    if (arg.chain.len == 0 or isSelfName(pn)) continue;
                    var kb: KeyBuf = undefined;
                    const key = lookupKey(&kb, callee.def, pn);
                    const cf = &self.files[callee.file];
                    if (cf.hints.contains(key) or cf.aliases.contains(key) or cf.param_types.contains(key)) continue;
                    const at = try self.resolveChain(fi, ref.scope, arg.chain, 0);
                    if (at.kind != .def or !at.instance) continue;
                    if (self.files[at.file].defs.items[at.def].kind != .class) continue;
                    var ck: [340]u8 = undefined;
                    const cprobe = std.fmt.bufPrint(&ck, "{d}:{d}\x00{s}", .{ callee.file, callee.def, pn }) catch continue;
                    if (cands.getPtr(cprobe)) |c| {
                        if (c.file != at.file or c.def != at.def) c.conflict = true;
                    } else {
                        try cands.put(self.a, try self.a.dupe(u8, cprobe), .{ .file = at.file, .def = at.def, .conflict = false });
                    }
                }
            }
        }
        var changed = false;
        var it = cands.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.conflict) continue;
            const key = entry.key_ptr.*;
            const colon = std.mem.indexOfScalar(u8, key, ':') orelse continue;
            const nul = std.mem.indexOfScalar(u8, key, 0) orelse continue;
            const cfile = std.fmt.parseInt(u32, key[0..colon], 10) catch continue;
            const cdef = std.fmt.parseInt(u32, key[colon + 1 .. nul], 10) catch continue;
            const pkey = try scopeKey(self.a, cdef, key[nul + 1 ..]);
            const gop = try self.files[cfile].param_types.getOrPut(self.a, pkey);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .kind = .def, .file = entry.value_ptr.file, .def = entry.value_ptr.def, .instance = true, .typed = true };
                changed = true;
            }
        }
        return changed;
    }

    fn symId(self: *Resolver, fi: u32, di: u32) ![]const u8 {
        const row = self.ids[fi];
        return if (di == NONE) row[row.len - 1] else row[di];
    }

    fn noteUnique(self: *Resolver, map: *std.StringHashMapUnmanaged(UniqueEntry), name: []const u8, fi: u32, di: u32) !void {
        const gop = try map.getOrPut(self.a, name);
        if (gop.found_existing) {
            gop.value_ptr.count += 1;
        } else {
            gop.value_ptr.* = .{ .count = 1, .file = fi, .def = di };
        }
    }
};

fn absModule(a: Allocator, package: []const u8, level: u32, module: []const u8) ![]const u8 {
    if (level == 0) return module;
    var base = package;
    var up: u32 = 1;
    while (up < level) : (up += 1) {
        base = if (std.mem.lastIndexOfScalar(u8, base, '.')) |i| base[0..i] else "";
    }
    if (module.len == 0) return base;
    if (base.len == 0) return module;
    return std.fmt.allocPrint(a, "{s}.{s}", .{ base, module });
}

/// Resolves all parsed files into symbols and edges. `all_rel_paths` is every
/// file in the repository (used to find package directories).
pub fn resolve(
    a: Allocator,
    files: []PyFile,
    all_rel_paths: []const []const u8,
    out_syms: *std.ArrayListUnmanaged(OutSymbol),
    out_edges: *std.ArrayListUnmanaged(OutEdge),
) !Stats {
    var stats = Stats{};
    var pkg_dirs: std.StringHashMapUnmanaged(void) = .empty;
    for (all_rel_paths) |p| {
        if (std.mem.endsWith(u8, p, "/__init__.py")) try pkg_dirs.put(a, p[0 .. p.len - 12], {});
    }

    var r = Resolver{ .a = a, .files = files };

    // Module names, packages, absolute imports, indices
    for (files, 0..) |*f, fi_usize| {
        const fi: u32 = @intCast(fi_usize);
        f.module = try moduleNameFor(a, f.rel_path, &pkg_dirs);
        const is_pkg = std.mem.endsWith(u8, f.rel_path, "__init__.py");
        f.package = if (is_pkg) f.module else if (std.mem.lastIndexOfScalar(u8, f.module, '.')) |i| f.module[0..i] else "";
        for ([_][]const u8{ f.module, try fullPathModule(a, f.rel_path) }) |key| {
            if (key.len == 0) continue;
            const gop = try r.mod_map.getOrPut(a, key);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            var dup = false;
            for (gop.value_ptr.items) |x| if (x == fi) {
                dup = true;
            };
            if (!dup) try gop.value_ptr.append(a, fi);
        }
        for (f.rel_bindings.items) |rb| {
            try f.bindings.append(a, .{ .name = rb.name, .module = try absModule(a, f.package, rb.level, rb.module), .attr = rb.attr });
        }
        for (f.star_rel.items) |sr| try f.stars.append(a, try absModule(a, f.package, sr.level, sr.module));
        for (f.bindings.items, 0..) |b, bi| {
            const gop = try f.bind_map.getOrPut(a, b.name);
            if (!gop.found_existing) gop.value_ptr.* = @intCast(bi);
        }
        for (f.defs.items, 0..) |d, di| {
            try common.putFirstScopeVal(u32, a, &f.child, d.parent, d.name, @intCast(di));
            if (d.parent == NONE) try r.noteUnique(&r.top_unique, d.name, fi, @intCast(di));
            if (d.kind == .method and !std.mem.startsWith(u8, d.name, "__")) {
                const mg = try r.method_defs.getOrPut(a, d.name);
                if (!mg.found_existing) mg.value_ptr.* = .empty;
                try mg.value_ptr.append(a, Resolver.classKey(fi, @intCast(di)));
            }
            try r.noteUnique(&r.all_unique, d.name, fi, @intCast(di));
        }
        for (f.attr_types.items, 0..) |at, ai| {
            const gop = try f.attr_map.getOrPut(a, try scopeKey(a, at.class_idx, at.attr));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, @intCast(ai));
        }
        f.base_state = try a.alloc(u8, f.defs.items.len);
        @memset(f.base_state, 0);
        f.base_targets = try a.alloc([]Target, f.defs.items.len);
        f.ret_state = try a.alloc(u8, f.defs.items.len);
        @memset(f.ret_state, 0);
        f.ret_targets = try a.alloc(Target, f.defs.items.len);
    }

    try r.buildIds();

    // Symbols
    for (files, 0..) |f, fi_usize| {
        const fi: u32 = @intCast(fi_usize);
        try out_syms.append(a, .{
            .id = try r.symId(fi, NONE),
            .name = if (f.module.len > 0) f.module else f.rel_path,
            .kind = "module",
            .rel_path = f.rel_path,
            .line_start = 1,
            .line_end = f.n_lines,
            .signature = f.rel_path,
            .doc = f.doc,
            .terms = try joinTerms(a, f.module_terms.items),
        });
        for (f.defs.items, 0..) |d, di| {
            try out_syms.append(a, .{
                .id = try r.symId(fi, @intCast(di)),
                .name = d.name,
                .kind = if (d.is_test) "test" else switch (d.kind) {
                    .class => "class",
                    .func => "fn",
                    .method => "method",
                },
                .rel_path = f.rel_path,
                .line_start = d.line_start,
                .line_end = d.line_end,
                .signature = d.signature,
                .doc = d.doc,
                .terms = try joinTerms(a, d.terms.items),
            });
        }
    }

    // Parameter types from call-site arguments (two rounds: the first round's types
    // can type the arguments of the second).
    var round: usize = 0;
    while (round < 2) : (round += 1) {
        if (!try r.inferParamTypes()) break;
        r.attr_memo.clearRetainingCapacity();
        r.member_memo.clearRetainingCapacity();
        for (files) |*f| @memset(f.ret_state, 0);
    }

    // Class hierarchy (for override edges)
    for (files, 0..) |f, fi_usize| {
        const fi: u32 = @intCast(fi_usize);
        for (f.defs.items, 0..) |d, di_usize| {
            if (d.kind != .class) continue;
            const di: u32 = @intCast(di_usize);
            for (try r.bases(fi, di, 0)) |bt| {
                if (bt.kind != .def or r.files[bt.file].defs.items[bt.def].kind != .class) continue;
                const gop = try r.children.getOrPut(a, Resolver.classKey(bt.file, bt.def));
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(a, Resolver.classKey(fi, di));
            }
        }
    }

    const EmitCtx = struct {
        a: Allocator,
        r: *Resolver,
        out: *std.ArrayListUnmanaged(OutEdge),
        stats: *Stats,
        fn edge(self: @This(), caller: []const u8, rel: []const u8, cf: u32, cd: u32, path: []const u8, line: usize, conf: []const u8) !void {
            try self.out.append(self.a, .{ .caller = caller, .relation = rel, .callee = try self.r.symId(cf, cd), .rel_path = path, .line = line, .confidence = conf });
        }
        fn overrides(self: @This(), fi: u32, scope: u32, caller: []const u8, path: []const u8, line: usize, ovs: []const Target) !void {
            for (ovs) |ov| {
                if (ov.file == fi and ov.def == scope) continue;
                try self.edge(caller, "calls", ov.file, ov.def, path, line, "override");
                self.stats.calls_override += 1;
            }
        }
    };
    const emit = EmitCtx{ .a = a, .r = &r, .out = out_edges, .stats = &stats };

    for (files, 0..) |f, fi_usize| {
        const fi: u32 = @intCast(fi_usize);
        for (f.defs.items, 0..) |d, di_usize| {
            const di: u32 = @intCast(di_usize);
            if (d.kind != .class) continue;
            for (try r.bases(fi, di, 0)) |bt| {
                if (bt.kind != .def or r.files[bt.file].defs.items[bt.def].kind != .class) continue;
                try emit.edge(try r.symId(fi, di), "inherits", bt.file, bt.def, f.rel_path, d.line_start, if (bt.file == fi) "same-file" else "imported");
                stats.inherits += 1;
            }
        }
        for (f.refs.items) |ref| {
            if (ref.implicit) {
                const recv = try r.resolveChain(fi, ref.scope, ref.chain[0 .. ref.chain.len - 1], 0);
                if (recv.kind != .def or !recv.instance) continue;
                const m = try r.memberOf(recv, ref.chain[ref.chain.len - 1], 0);
                if (m.kind != .def or r.files[m.file].defs.items[m.def].kind == .class or (m.file == fi and m.def == ref.scope)) continue;
                const conf: []const u8 = if (recv.typed or m.typed) "typed" else if (m.file == fi) "same-file" else "imported";
                try emit.edge(try r.symId(fi, ref.scope), "calls", m.file, m.def, f.rel_path, ref.line, conf);
                stats.calls_implicit += 1;
                continue;
            }
            if (ref.is_call) stats.call_sites += 1;
            const caller = try r.symId(fi, ref.scope);
            const t = try r.resolveChain(fi, ref.scope, ref.chain, 0);
            if (t.kind == .def) {
                if (t.file == fi and t.def == ref.scope) continue;
                const td = r.files[t.file].defs.items[t.def];
                const conf: []const u8 = if (t.typed) "typed" else if (t.file == fi) "same-file" else "imported";
                if (ref.is_call or (td.kind == .method and td.is_property)) {
                    var callee_t = t;
                    if (td.kind == .class and t.instance and ref.is_call) {
                        const m = try r.memberOf(.{ .kind = .def, .file = t.file, .def = t.def }, "__call__", 0);
                        if (m.kind != .def) {
                            stats.calls_external += 1;
                            continue;
                        }
                        callee_t = m;
                    }
                    try emit.edge(caller, "calls", callee_t.file, callee_t.def, f.rel_path, ref.line, conf);
                    if (t.typed) stats.calls_typed += 1 else if (t.file == fi) stats.calls_same_file += 1 else stats.calls_imported += 1;
                    if (td.kind == .class and !t.instance and ref.is_call) {
                        for ([_][]const u8{ "__new__", "__init__" }) |ctor| {
                            const m = try r.memberOf(.{ .kind = .def, .file = t.file, .def = t.def }, ctor, 0);
                            if (m.kind == .def) try emit.edge(caller, "calls", m.file, m.def, f.rel_path, ref.line, conf);
                        }
                    }
                    const ctd = r.files[callee_t.file].defs.items[callee_t.def];
                    if (ctd.kind == .method and ref.chain.len >= 2 and (t.typed or isSelfName(ref.chain[0])) and ctd.parent != NONE) {
                        var recv_file = callee_t.file;
                        var recv_def = ctd.parent;
                        const rt = try r.resolveChain(fi, ref.scope, ref.chain[0 .. ref.chain.len - 1], 0);
                        if (rt.kind == .def and r.files[rt.file].defs.items[rt.def].kind == .class) {
                            recv_file = rt.file;
                            recv_def = rt.def;
                        }
                        const ovs: []const Target = if (rt.kind == .def and rt.exact) &.{} else try r.overridesCached(recv_file, recv_def, ctd.name);
                        try emit.overrides(fi, ref.scope, caller, f.rel_path, ref.line, ovs);
                    }
                } else {
                    try emit.edge(caller, "references", t.file, t.def, f.rel_path, ref.line, conf);
                    stats.references += 1;
                }
                continue;
            }
            const last = ref.chain[ref.chain.len - 1];
            var fb: ?UniqueEntry = null;
            var fb_conf: []const u8 = "";
            var attr_fallback = false;
            if (ref.chain.len >= 2 and (t.kind == .local or t.kind == .none) and !inList(&common_methods, last) and !std.mem.startsWith(u8, last, "__")) {
                const recv = if (ref.chain[0].len == 0) Target{ .kind = .none } else try r.resolveChain(fi, ref.scope, ref.chain[0 .. ref.chain.len - 1], 0);
                attr_fallback = recv.kind == .local or recv.kind == .none;
            }
            if (!ref.is_call) {
                if (!attr_fallback) continue;
                var target: ?Target = null;
                var conf: []const u8 = "";
                if (r.all_unique.get(last)) |u| {
                    if (u.count == 1) {
                        target = Resolver.defTarget(u.file, u.def);
                        conf = "unique-method";
                    } else if (try r.familyRoot(last)) |root| {
                        target = root;
                        conf = "hierarchy";
                    }
                }
                const tg = target orelse continue;
                const tgd = r.files[tg.file].defs.items[tg.def];
                if (tgd.kind != .method or !tgd.is_property or (tg.file == fi and tg.def == ref.scope)) continue;
                try emit.edge(caller, "calls", tg.file, tg.def, f.rel_path, ref.line, conf);
                stats.calls_unique += 1;
                continue;
            }
            if (ref.chain.len == 1 and t.kind == .none and !inList(&py_builtins, last)) {
                if (r.top_unique.get(last)) |u| if (u.count == 1) {
                    fb = u;
                    fb_conf = "unique-name";
                };
            } else if (attr_fallback) {
                if (r.all_unique.get(last)) |u| {
                    if (u.count == 1) {
                        fb = u;
                        fb_conf = "unique-method";
                    } else if (try r.familyRoot(last)) |root| {
                        if (!(root.file == fi and root.def == ref.scope)) {
                            try emit.edge(caller, "calls", root.file, root.def, f.rel_path, ref.line, "hierarchy");
                            stats.calls_unique += 1;
                            const rd = r.files[root.file].defs.items[root.def];
                            try emit.overrides(fi, ref.scope, caller, f.rel_path, ref.line, try r.overridesCached(root.file, rd.parent, rd.name));
                            continue;
                        }
                    }
                }
            }
            if (fb) |u| {
                if (u.file == fi and u.def == ref.scope) continue;
                if (isTestPath(r.files[u.file].rel_path) and !std.mem.eql(u8, Resolver.dirOf(r.files[u.file].rel_path), Resolver.dirOf(f.rel_path))) {
                    stats.calls_unresolved += 1;
                    continue;
                }
                try emit.edge(caller, "calls", u.file, u.def, f.rel_path, ref.line, fb_conf);
                stats.calls_unique += 1;
            } else if (t.kind == .external) {
                stats.calls_external += 1;
            } else if (ref.chain.len == 1 and t.kind == .none and inList(&py_builtins, last)) {
                stats.calls_builtin += 1;
            } else {
                stats.calls_unresolved += 1;
            }
        }
    }
    return stats;
}

// ── Tests ────────────────────────────────────────────────────────────────────

fn testRun(a: Allocator, paths: []const []const u8, srcs: []const []const u8) !struct { syms: []OutSymbol, edges: []OutEdge, stats: Stats } {
    var files: std.ArrayListUnmanaged(PyFile) = .empty;
    for (paths, srcs) |p, s| try files.append(a, try parseFile(a, std.testing.allocator, p, s));
    var syms: std.ArrayListUnmanaged(OutSymbol) = .empty;
    var edges: std.ArrayListUnmanaged(OutEdge) = .empty;
    const st = try resolve(a, files.items, paths, &syms, &edges);
    return .{ .syms = syms.items, .edges = edges.items, .stats = st };
}

fn hasEdge(edges: []const OutEdge, caller: []const u8, rel: []const u8, callee: []const u8) bool {
    for (edges) |e| {
        if (std.mem.eql(u8, e.caller, caller) and std.mem.eql(u8, e.relation, rel) and std.mem.eql(u8, e.callee, callee)) return true;
    }
    return false;
}

test "py tokenizer: strings, comments, continuation, brackets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\x = f("a(b)", r'c\'d')  # g(h)
        \\y = """doc
        \\call_me(1)
        \\""" + z(
        \\    1,
        \\    2) \
        \\  + w()
        \\
    ;
    const toks = try tokenize(a, src);
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var newlines: usize = 0;
    for (toks) |t| {
        if (t.kind == .name) try names.append(a, t.text);
        if (t.kind == .newline) newlines += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), newlines);
    const want = [_][]const u8{ "x", "f", "y", "z", "w" };
    const ftoks = try tokenize(a, "s = f\"{a.b(c)!r:>{width}} {{lit}} {d=}\"\n");
    var fnames: std.ArrayListUnmanaged([]const u8) = .empty;
    for (ftoks) |t| if (t.kind == .name) try fnames.append(a, t.text);
    const fwant = [_][]const u8{ "s", "a", "b", "c", "d" };
    try std.testing.expectEqual(fwant.len, fnames.items.len);
    for (fwant, fnames.items) |w, n| try std.testing.expectEqualStrings(w, n);
    try std.testing.expectEqual(want.len, names.items.len);
    for (want, names.items) |w, n| try std.testing.expectEqualStrings(w, n);
}

test "py graph: short names, nesting, methods with same name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\def b():
        \\    return 1
        \\
        \\def a():
        \\    return b()
        \\
        \\class P:
        \\    def __init__(self):
        \\        self.x = 1
        \\    def run(self):
        \\        return self.go()
        \\    def go(self):
        \\        # not_a_call()
        \\        """also_not(a_call)"""
        \\        return a()
        \\
        \\class Q:
        \\    def __init__(self):
        \\        pass
        \\    def run(self):
        \\        p = P()
        \\        return p.run()
        \\
    ;
    const res = try testRun(a, &.{"m.py"}, &.{src});
    try std.testing.expect(hasEdge(res.edges, "m.py::a", "calls", "m.py::b"));
    try std.testing.expect(hasEdge(res.edges, "m.py::P.run", "calls", "m.py::P.go"));
    try std.testing.expect(hasEdge(res.edges, "m.py::P.go", "calls", "m.py::a"));
    try std.testing.expect(hasEdge(res.edges, "m.py::Q.run", "calls", "m.py::P"));
    try std.testing.expect(hasEdge(res.edges, "m.py::Q.run", "calls", "m.py::P.__init__"));
    try std.testing.expect(hasEdge(res.edges, "m.py::Q.run", "calls", "m.py::P.run"));
    try std.testing.expect(!hasEdge(res.edges, "m.py::Q.run", "calls", "m.py::Q.run"));
    var n_init: usize = 0;
    for (res.syms) |s| {
        if (std.mem.eql(u8, s.name, "__init__")) n_init += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), n_init);
    for (res.edges) |e| {
        try std.testing.expect(std.mem.indexOf(u8, e.callee, "not_a_call") == null);
        try std.testing.expect(std.mem.indexOf(u8, e.callee, "also_not") == null);
    }
}

test "py graph: relative, aliased and re-exported imports; inheritance; super" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = [_][]const u8{ "pkg/__init__.py", "pkg/core.py", "pkg/util/__init__.py", "pkg/util/helpers.py", "app.py" };
    const srcs = [_][]const u8{
        "from .core import Engine\n",
        \\from .util import helpers as h
        \\from .util.helpers import slugify
        \\
        \\class Base:
        \\    def start(self):
        \\        return slugify("x")
        \\
        \\class Engine(Base):
        \\    def start(self):
        \\        super().start()
        \\        return h.clean(1)
        \\
        ,
        "",
        \\def slugify(s):
        \\    return clean(s)
        \\
        \\def clean(s):
        \\    return s
        \\
        ,
        \\import pkg
        \\from pkg import Engine as E
        \\
        \\def main(engine: E):
        \\    engine.start()
        \\    pkg.core.Base().start()
        \\    return E
        \\
    };
    const res = try testRun(a, &paths, &srcs);
    try std.testing.expect(hasEdge(res.edges, "pkg/core.py::Engine", "inherits", "pkg/core.py::Base"));
    try std.testing.expect(hasEdge(res.edges, "pkg/core.py::Engine.start", "calls", "pkg/core.py::Base.start"));
    try std.testing.expect(hasEdge(res.edges, "pkg/core.py::Engine.start", "calls", "pkg/util/helpers.py::clean"));
    try std.testing.expect(hasEdge(res.edges, "pkg/core.py::Base.start", "calls", "pkg/util/helpers.py::slugify"));
    try std.testing.expect(hasEdge(res.edges, "app.py::main", "calls", "pkg/core.py::Engine.start"));
    try std.testing.expect(hasEdge(res.edges, "app.py::main", "calls", "pkg/core.py::Base.start"));
    try std.testing.expect(hasEdge(res.edges, "app.py::main", "references", "pkg/core.py::Engine"));
}

test "py graph: locals shadow module names; module-level instance hint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\class Decoder:
        \\    def decode(self, s):
        \\        return s
        \\
        \\_default = Decoder()
        \\
        \\def loads(s):
        \\    return _default.decode(s)
        \\
        \\def other(Decoder):
        \\    return Decoder()
        \\
    ;
    const res = try testRun(a, &.{"j.py"}, &.{src});
    try std.testing.expect(hasEdge(res.edges, "j.py::loads", "calls", "j.py::Decoder.decode"));
    try std.testing.expect(!hasEdge(res.edges, "j.py::other", "calls", "j.py::Decoder"));
}

test "py graph: properties, cls(), type(self)(), instance __call__, or-alternatives, attribute types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\def c_impl(x):
        \\    return x
        \\
        \\def py_impl(x):
        \\    return x
        \\
        \\scan = None or py_impl
        \\
        \\class Registry:
        \\    def __call__(self, v):
        \\        return v
        \\
        \\S = Registry()
        \\
        \\class Interp:
        \\    def before(self, v):
        \\        return v
        \\
        \\class Node:
        \\    parser = staticmethod(py_impl)
        \\    _default = Interp()
        \\    def __init__(self, interp=None):
        \\        self.interp = interp
        \\        self.interp = self._default
        \\    @property
        \\    def name(self):
        \\        return "n"
        \\    @classmethod
        \\    def make(cls):
        \\        return cls()
        \\    def clone(self):
        \\        return type(self)()
        \\    def run(self, v):
        \\        self.interp.before(v)
        \\        self.parser(v)
        \\        return self.name
        \\
        \\def use():
        \\    scan(1)
        \\    return S(2)
        \\
    ;
    const res = try testRun(a, &.{"n.py"}, &.{src});
    try std.testing.expect(hasEdge(res.edges, "n.py::Node.run", "calls", "n.py::Node.name"));
    try std.testing.expect(hasEdge(res.edges, "n.py::Node.run", "calls", "n.py::Interp.before"));
    try std.testing.expect(hasEdge(res.edges, "n.py::Node.run", "calls", "n.py::py_impl"));
    try std.testing.expect(hasEdge(res.edges, "n.py::Node.make", "calls", "n.py::Node.__init__"));
    try std.testing.expect(hasEdge(res.edges, "n.py::Node.clone", "calls", "n.py::Node.__init__"));
    try std.testing.expect(hasEdge(res.edges, "n.py::use", "calls", "n.py::py_impl"));
    try std.testing.expect(hasEdge(res.edges, "n.py::use", "calls", "n.py::Registry.__call__"));
    try std.testing.expect(!hasEdge(res.edges, "n.py::use", "calls", "n.py::Registry"));
}

test "py graph: overrides start at the receiver class; module globals block name fallbacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = [_][]const u8{ "core.py", "other/tests/test_x.py", "user.py" };
    const srcs = [_][]const u8{
        \\class Expr:
        \\    def expand(self):
        \\        return self
        \\
        \\class Tensor(Expr):
        \\    def canon(self):
        \\        return self.expand()
        \\
        \\class Mul(Tensor):
        \\    def expand(self):
        \\        return self
        \\
        \\class Expectation(Expr):
        \\    def expand(self):
        \\        return self
        \\
        ,
        \\class D:
        \\    pass
        \\
        ,
        \\A, D = make_symbols()
        \\
        \\def f():
        \\    return D(1)
        \\
    };
    const res = try testRun(a, &paths, &srcs);
    try std.testing.expect(hasEdge(res.edges, "core.py::Tensor.canon", "calls", "core.py::Expr.expand"));
    try std.testing.expect(hasEdge(res.edges, "core.py::Tensor.canon", "calls", "core.py::Mul.expand"));
    try std.testing.expect(!hasEdge(res.edges, "core.py::Tensor.canon", "calls", "core.py::Expectation.expand"));
    try std.testing.expect(!hasEdge(res.edges, "user.py::f", "calls", "other/tests/test_x.py::D"));
}

test "py graph: argument types flow into parameters; return types; exact receivers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\class Parser:
        \\    def get(self, k):
        \\        return k
        \\    def section(self, name):
        \\        return Proxy(self, name)
        \\
        \\class Proxy:
        \\    def __init__(self, parser, name):
        \\        self._parser = parser
        \\    def value(self):
        \\        return self._parser.get(1)
        \\
        \\class Base:
        \\    def run(self):
        \\        return 1
        \\    def chain(self) -> "Base":
        \\        return self
        \\
        \\class Sub(Base):
        \\    def run(self):
        \\        return 2
        \\
        \\def make():
        \\    return Base()
        \\
        \\def use():
        \\    b = Base()
        \\    b.run()
        \\    make().run()
        \\    m = make()
        \\    return m.chain().run()
        \\
    ;
    const res = try testRun(a, &.{"p.py"}, &.{src});
    try std.testing.expect(hasEdge(res.edges, "p.py::Proxy.value", "calls", "p.py::Parser.get"));
    try std.testing.expect(hasEdge(res.edges, "p.py::use", "calls", "p.py::Base.run"));
    try std.testing.expect(hasEdge(res.edges, "p.py::use", "calls", "p.py::Base.chain"));
    var override_from_exact = false;
    for (res.edges) |e| {
        if (std.mem.eql(u8, e.callee, "p.py::Sub.run") and std.mem.eql(u8, e.caller, "p.py::use") and e.line == 26) override_from_exact = true;
    }
    try std.testing.expect(!override_from_exact);
}

test "py graph: C3 method resolution order, class-body shadowing, property aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\import os
        \\
        \\class ParserBase:
        \\    def sep(self):
        \\        return "/"
        \\
        \\class PureBase:
        \\    parser = ParserBase()
        \\    def is_abs(self):
        \\        return 0
        \\
        \\class PathBase(PureBase):
        \\    pass
        \\
        \\class Pure(PureBase):
        \\    parser = os.path
        \\    def is_abs(self):
        \\        return 1
        \\    @property
        \\    def drive(self):
        \\        return Pure()
        \\
        \\class Path(PathBase, Pure):
        \\    def check(self):
        \\        self.parser.sep()
        \\        return self.is_abs()
        \\
        \\class Parents:
        \\    def __init__(self, path: Pure):
        \\        self._drv = path.drive
        \\    def get(self):
        \\        return self._drv
        \\
    ;
    const res = try testRun(a, &.{"pl.py"}, &.{src});
    try std.testing.expect(hasEdge(res.edges, "pl.py::Path.check", "calls", "pl.py::Pure.is_abs"));
    try std.testing.expect(!hasEdge(res.edges, "pl.py::Path.check", "calls", "pl.py::PureBase.is_abs"));
    try std.testing.expect(!hasEdge(res.edges, "pl.py::Path.check", "calls", "pl.py::ParserBase.sep"));
    try std.testing.expect(hasEdge(res.edges, "pl.py::Parents.__init__", "calls", "pl.py::Pure.drive"));
    try std.testing.expect(!hasEdge(res.edges, "pl.py::Parents.get", "calls", "pl.py::Pure.drive"));
}

test "py graph: hierarchy fallback for untyped receivers; property reads on untyped receivers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\class Expr:
        \\    def as_coeff(self):
        \\        return self
        \\    @property
        \\    def args(self):
        \\        return ()
        \\
        \\class Mul(Expr):
        \\    def as_coeff(self):
        \\        return self
        \\
        \\class Other:
        \\    def only_here(self):
        \\        return 1
        \\
        \\def f(e):
        \\    e.as_coeff()
        \\    return e.args
        \\
    ;
    const res = try testRun(a, &.{"h.py"}, &.{src});
    var root_conf: []const u8 = "";
    for (res.edges) |e| {
        if (std.mem.eql(u8, e.caller, "h.py::f") and std.mem.eql(u8, e.callee, "h.py::Expr.as_coeff")) root_conf = e.confidence;
    }
    try std.testing.expectEqualStrings("hierarchy", root_conf);
    try std.testing.expect(hasEdge(res.edges, "h.py::f", "calls", "h.py::Mul.as_coeff"));
    try std.testing.expect(hasEdge(res.edges, "h.py::f", "calls", "h.py::Expr.args"));
}

test "py graph: implicit dunder calls on typed operands; partial aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\from functools import partial
        \\
        \\class Vec:
        \\    def __add__(self, o):
        \\        return self
        \\    def __rmul__(self, k):
        \\        return self
        \\    def __getitem__(self, i):
        \\        return 0
        \\    def __len__(self):
        \\        return 2
        \\    def __iter__(self):
        \\        return iter(())
        \\
        \\def scale(v, k):
        \\    return v
        \\
        \\def use(x):
        \\    v = Vec()
        \\    w = v + v
        \\    z = 2 * v
        \\    n = len(v)
        \\    for item in v:
        \\        pass
        \\    q = x + x
        \\    s2 = partial(scale, k=2)
        \\    s2(v)
        \\    return v[0]
        \\
    ;
    const res = try testRun(a, &.{"v.py"}, &.{src});
    try std.testing.expect(hasEdge(res.edges, "v.py::use", "calls", "v.py::Vec.__add__"));
    try std.testing.expect(hasEdge(res.edges, "v.py::use", "calls", "v.py::Vec.__rmul__"));
    try std.testing.expect(hasEdge(res.edges, "v.py::use", "calls", "v.py::Vec.__len__"));
    try std.testing.expect(hasEdge(res.edges, "v.py::use", "calls", "v.py::Vec.__iter__"));
    try std.testing.expect(hasEdge(res.edges, "v.py::use", "calls", "v.py::Vec.__getitem__"));
    try std.testing.expect(hasEdge(res.edges, "v.py::use", "calls", "v.py::scale"));
}
