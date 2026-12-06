//! gr0b_code.zig — Bare-Metal Zig 0.17.0 Structural Code Intelligence Engine
//! Reverse-engineered from graphify and enhanced with bare-metal performance,
//! bi-temporal Knowledge Graph hooks, and .gr0b brain integration.
//!
//! Subcommands:
//!   gr0b-code index [--repo <dir>]
//!   gr0b-code explain <symbol> [--slice] [--repo <dir>]
//!   gr0b-code path <from_symbol> <to_symbol> [--max-hops 6] [--repo <dir>]
//!   gr0b-code gods [--top 15] [--repo <dir>]
//!   gr0b-code blast <symbol_or_file> [--depth 3] [--weak] [--repo <dir>]
//!   gr0b-code query "<terms>" [--repo <dir>]

const std = @import("std");
const cli = @import("cli.zig");
const common = @import("common.zig");
const py_graph = @import("py_graph.zig");
const zig_graph = @import("zig_graph.zig");
const locate = @import("locate.zig");
const c = common.c;
const cStr = common.cStr;
const colText = common.colText;
const bindText = common.bindText;
const execSql = common.execSql;
const getEnvHome = common.getEnvHome;
const readFileMax = common.readFileMax;
const fileExists = common.fileExists;
const OutputBuffer = common.OutputBuffer;

extern "c" fn clock() c_ulong;
const CLOCKS_PER_SEC: c_ulong = 1_000_000; // POSIX / Darwin

// ── Models & Primitives ───────────────────────────────────────────────────────

pub const Symbol = struct {
    symbol_id: []const u8,
    name: []const u8,
    kind: []const u8,
    rel_path: []const u8,
    line_start: usize,
    line_end: usize,
    signature: []const u8,
    docstring: []const u8,
    in_degree: i64 = 0,
    out_degree: i64 = 0,
    community_id: i64 = 0,
    is_god_node: i64 = 0,
    /// false when the strings live in the Python front end's arena (not freed per symbol)
    owned: bool = true,
    /// body vocabulary for full-text search (Python only; never owned)
    body: []const u8 = "",
};

pub const Edge = struct {
    caller_id: []const u8,
    relation: []const u8,
    callee_id: []const u8,
    rel_path: []const u8,
    line: usize,
    confidence: []const u8,
    owned: bool = true,
};

pub const RawCall = struct {
    caller_idx: usize,
    callee_name: []const u8,
    line: usize,
};

pub const RawImport = struct {
    caller_path: []const u8,
    import_path: []const u8,
    line: usize,
};

// ── File & Language Detection ────────────────────────────────────────────────

pub fn isSupportedCodeFile(name: []const u8) bool {
    return common.hasSuffixAny(name, &.{
        ".zig", ".py",  ".rs", ".go",   ".c",   ".h",
        ".cpp", ".hpp", ".cc", ".cxx",  ".js",  ".jsx",
        ".ts",  ".tsx", ".sh", ".bash", ".zsh",
    });
}

pub fn detectLang(rel_path: []const u8) []const u8 {
    const rules = [_]struct { exts: []const []const u8, lang: []const u8 }{
        .{ .exts = &.{".zig"}, .lang = "zig" },
        .{ .exts = &.{".py"}, .lang = "python" },
        .{ .exts = &.{".rs"}, .lang = "rust" },
        .{ .exts = &.{".go"}, .lang = "go" },
        .{ .exts = &.{ ".c", ".h" }, .lang = "c" },
        .{ .exts = &.{ ".cpp", ".hpp", ".cc", ".cxx" }, .lang = "cpp" },
        .{ .exts = &.{ ".ts", ".tsx" }, .lang = "typescript" },
        .{ .exts = &.{ ".js", ".jsx" }, .lang = "javascript" },
        .{ .exts = &.{ ".sh", ".bash", ".zsh" }, .lang = "shell" },
    };
    for (rules) |r| if (common.hasSuffixAny(rel_path, r.exts)) return r.lang;
    return "text";
}

pub fn getDirname(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| return if (idx == 0) "/" else path[0..idx];
    return ".";
}

pub fn hashDir(dir: []const u8) i64 {
    var h: u64 = 2166136261;
    for (dir) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return @intCast((h % 9000) + 1000);
}

pub fn isStdlibOrGenericNoise(name: []const u8) bool {
    return common.inStrList(&.{
        "init",              "deinit",         "dupe",               "free",          "alloc",
        "append",            "appendSlice",    "get",                "getPtr",        "put",
        "contains",          "iterator",       "next",               "reset",         "clearRetainingCapacity",
        "toOwnedSlice",      "toSlice",        "eql",                "eqlIgnoreCase", "startsWith",
        "endsWith",          "indexOf",        "indexOfPos",         "indexOfScalar", "indexOfScalarPos",
        "lastIndexOfScalar", "splitScalar",    "tokenizeAny",        "trim",          " trimLeft",
        "trimRight",         "span",           "allocPrint",         "bufPrint",      "print",
        "writeAll",          "writeByte",      "write",              "read",          "open",
        "close",             "stat",           "lstat",              "fstat",         "opendir",
        "closedir",          "readdir",        "mkdir",              "unlink",        "getenv",
        "realpath",          "realpathAlloc",  "now",                "durationTo",    "step",
        "finalize",          "prepare_v2",     "bind_text",          "bind_int64",    "bind_double",
        "column_text",       "column_bytes",   "column_int64",       "column_double", "exec",
        "expect",            "expectEqual",    "expectEqualStrings", "format",        "parseInt",
        "parseFloat",        "isAlphanumeric", "isAlphabetic",       "isDigit",       "toLower",
    }, name);
}

pub fn isKeyword(name: []const u8) bool {
    if (name.len <= 2 or isStdlibOrGenericNoise(name)) return true;
    if (name.len > 12) return false;
    return common.inStrList(&.{
        "alignof",     "anytype",   "assert",   "await",    "bool",     "break",     "case",
        "catch",       "class",     "comptime", "const",    "continue", "def",       "default",
        "defer",       "else",      "enum",     "errdefer", "export",   "extern",    "false",
        "float",       "fn",        "for",      "func",     "if",       "import",    "inline",
        "int",         "interface", "len",      "loop",     "match",    "new",       "null",
        "opaque",      "panic",     "print",    "pub",      "range",    "return",    "self",
        "sizeof",      "str",       "struct",   "super",    "switch",   "test",      "this",
        "throw",       "true",      "try",      "type",     "typeof",   "undefined", "union",
        "unreachable", "var",       "void",     "while",    "yield",
    }, name);
}

// ── Directory Walker ─────────────────────────────────────────────────────────

pub fn walkRepoFiles(
    alloc: std.mem.Allocator,
    repo_path: []const u8,
    file_list: *std.ArrayListUnmanaged([]const u8),
) !void {
    try walkDirInternal(alloc, repo_path, "", file_list);
}

fn walkDirInternal(
    alloc: std.mem.Allocator,
    abs_base: []const u8,
    rel_sub: []const u8,
    file_list: *std.ArrayListUnmanaged([]const u8),
) !void {
    const cur_path = if (rel_sub.len == 0)
        try alloc.dupe(u8, abs_base)
    else
        try std.fmt.allocPrint(alloc, "{s}/{s}", .{ abs_base, rel_sub });
    defer alloc.free(cur_path);

    var dir = common.DirIter.open(alloc, cur_path) orelse return;
    defer dir.close();

    const skip_dirs = [_][]const u8{
        "zig-out",      "node_modules", "__pycache__", "target",  "venv",    "vendor",
        "zig-pkg",      "worktrees",    "build",       "dist",    "out",     "zigset",
        "zig-curation", "_to_delete",   "checkpoints", "results", "backups", "eval",
    };
    while (dir.next()) |name| {
        if (name[0] == '.') continue;
        var skip = false;
        for (skip_dirs) |sd| {
            if (std.mem.eql(u8, name, sd)) {
                skip = true;
                break;
            }
        }
        if (skip) continue;

        const next_rel = if (rel_sub.len == 0) try alloc.dupe(u8, name) else try std.fmt.allocPrint(alloc, "{s}/{s}", .{ rel_sub, name });
        const full_sub = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ abs_base, next_rel });
        defer alloc.free(full_sub);
        if (common.statPath(alloc, full_sub)) |st| {
            if ((st.mode & 0o170000) == 0o040000) {
                try walkDirInternal(alloc, abs_base, next_rel, file_list);
                alloc.free(next_rel);
            } else if ((st.mode & 0o170000) == 0o100000 and isSupportedCodeFile(name)) {
                try file_list.append(alloc, next_rel);
            } else {
                alloc.free(next_rel);
            }
        } else {
            alloc.free(next_rel);
        }
    }
}

// ── AST & Symbol Extraction ──────────────────────────────────────────────────

fn extractIdent(line: []const u8, start_idx: usize) ?[]const u8 {
    var i = start_idx;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    const s = i;
    while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) : (i += 1) {}
    if (i > s) return line[s..i];
    return null;
}

fn extractQuotedString(line: []const u8, quote_char: u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, line, quote_char)) |start| {
        if (std.mem.indexOfScalarPos(u8, line, start + 1, quote_char)) |end| {
            return line[start + 1 .. end];
        }
    }
    return null;
}

/// Adds the `{` / `}` on one source line to `depth`, skipping string and char literals, `//`
/// comments and Zig `\\` multiline-string lines, so a brace in a string doesn't stretch a symbol.
fn countBraces(line: []const u8, depth: *i32, entered: *bool) void {
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "\\\\")) return;
    var j: usize = 0;
    while (j < line.len) : (j += 1) {
        const ch = line[j];
        if (ch == '/' and j + 1 < line.len and line[j + 1] == '/') return;
        if (ch == '"' or ch == '`') {
            j += 1;
            while (j < line.len and line[j] != ch) : (j += 1) {
                if (line[j] == '\\') j += 1;
            }
        } else if (ch == '\'') {
            // A char literal closes within a few bytes ('x', '\n', '\''); a Rust lifetime ('a) doesn't.
            var e = j + 1;
            if (e < line.len and line[e] == '\\') e += 2 else e += 1;
            if (e < line.len and line[e] == '\'') j = e;
        } else if (ch == '{') {
            depth.* += 1;
            entered.* = true;
        } else if (ch == '}') {
            depth.* -= 1;
        }
    }
}

test "countBraces ignores braces in strings, chars and comments" {
    var d: i32 = 0;
    var e = false;
    countBraces("    try expect(f(\"pub fn r() T {\", x));", &d, &e);
    try std.testing.expectEqual(@as(i32, 0), d);
    countBraces("    const open = '{'; // {", &d, &e);
    try std.testing.expectEqual(@as(i32, 0), d);
    countBraces("    \\\\{\"name\": {", &d, &e);
    try std.testing.expectEqual(@as(i32, 0), d);
    countBraces("impl<'a> Foo<'a> {", &d, &e);
    try std.testing.expectEqual(@as(i32, 1), d);
    countBraces("    let s = \"a\\\"{\"; }", &d, &e);
    try std.testing.expectEqual(@as(i32, 0), d);
    try std.testing.expect(e);
}

pub fn parseSourceSymbolsAndCalls(
    alloc: std.mem.Allocator,
    rel_path: []const u8,
    content: []const u8,
    symbols: *std.ArrayListUnmanaged(Symbol),
    raw_calls: *std.ArrayListUnmanaged(RawCall),
    raw_imports: *std.ArrayListUnmanaged(RawImport),
) !void {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);

    var line_iter = std.mem.splitScalar(u8, content, '\n');
    while (line_iter.next()) |line| {
        var trimmed = line;
        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '\r') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
        try lines.append(alloc, trimmed);
    }

    const total_lines = lines.items.len;
    if (total_lines > 25000) return; // Skip giant bundles / generated code

    var doc_buf = OutputBuffer{ .alloc = alloc };
    defer doc_buf.deinit();

    var line_idx: usize = 0;
    while (line_idx < total_lines) : (line_idx += 1) {
        const line = lines.items[line_idx];
        const trimmed = std.mem.trim(u8, line, " \t");
        const line_num = line_idx + 1;

        // Check doc comments
        if (std.mem.startsWith(u8, trimmed, "///") or std.mem.startsWith(u8, trimmed, "//!")) {
            const comment_text = std.mem.trim(u8, trimmed[3..], " \t");
            if (doc_buf.list.items.len > 0) try doc_buf.writeByte(' ');
            try doc_buf.writeAll(comment_text);
            continue;
        } else if (std.mem.startsWith(u8, trimmed, "//") or std.mem.startsWith(u8, trimmed, "#")) {
            continue;
        } else if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "\\\\")) {
            doc_buf.list.clearRetainingCapacity();
            continue;
        }

        // Check imports
        if (std.mem.indexOf(u8, trimmed, "@import(")) |pos| {
            if (extractQuotedString(trimmed[pos..], '"')) |imp| {
                try raw_imports.append(alloc, .{
                    .caller_path = try alloc.dupe(u8, rel_path),
                    .import_path = try alloc.dupe(u8, imp),
                    .line = line_num,
                });
            }
        } else if (std.mem.startsWith(u8, trimmed, "import ") or std.mem.startsWith(u8, trimmed, "from ")) {
            if (extractIdent(trimmed, 7)) |imp| {
                try raw_imports.append(alloc, .{
                    .caller_path = try alloc.dupe(u8, rel_path),
                    .import_path = try alloc.dupe(u8, imp),
                    .line = line_num,
                });
            }
        } else if (std.mem.startsWith(u8, trimmed, "use ")) {
            if (extractIdent(trimmed, 4)) |imp| {
                try raw_imports.append(alloc, .{
                    .caller_path = try alloc.dupe(u8, rel_path),
                    .import_path = try alloc.dupe(u8, imp),
                    .line = line_num,
                });
            }
        } else if (std.mem.startsWith(u8, trimmed, "#include \"")) {
            if (extractQuotedString(trimmed, '"')) |imp| {
                try raw_imports.append(alloc, .{
                    .caller_path = try alloc.dupe(u8, rel_path),
                    .import_path = try alloc.dupe(u8, imp),
                    .line = line_num,
                });
            }
        }

        // Check Symbol declarations across Zig, Python, Go, Rust, TypeScript/JS, and C/C++
        var found_name: ?[]const u8 = null;
        var found_kind: []const u8 = "fn";
        var is_test = false;

        if (common.hasPrefixAny(trimmed, &.{ "pub fn ", "fn ", "pub inline fn ", "inline fn ", "export fn ", "pub async fn ", "async fn ", "pub(crate) fn ", "pub unsafe fn ", "unsafe fn " })) {
            found_name = extractIdent(trimmed, if (std.mem.indexOf(u8, trimmed, "fn ")) |p| p + 3 else 3);
            found_kind = "fn";
            if (found_name != null and std.mem.startsWith(u8, found_name.?, "test_")) {
                found_kind = "test";
                is_test = true;
            }
        } else if (common.hasPrefixAny(trimmed, &.{ "test ", "test\"" })) {
            found_kind = "test";
            is_test = true;
            found_name = extractQuotedString(trimmed, '"') orelse extractIdent(trimmed, 5);
        } else if (std.mem.indexOf(u8, trimmed, "= struct") != null or std.mem.indexOf(u8, trimmed, "= enum") != null) {
            const is_st = std.mem.indexOf(u8, trimmed, "= struct") != null;
            if (extractIdent(trimmed, 0)) |id_name| {
                const off: usize = if (std.mem.startsWith(u8, trimmed, "pub const ")) 10 else 6;
                found_name = if (std.mem.eql(u8, id_name, "pub") or std.mem.eql(u8, id_name, "const")) extractIdent(trimmed, off) else id_name;
                found_kind = if (is_st) "struct" else "enum";
            }
        } else if (common.hasPrefixAny(trimmed, &.{ "pub struct ", "struct ", "pub(crate) struct " })) {
            if (std.mem.indexOf(u8, trimmed, "struct ")) |p| {
                found_name = extractIdent(trimmed, p + 7);
                found_kind = "struct";
            }
        } else if (common.hasPrefixAny(trimmed, &.{ "pub enum ", "enum ", "pub(crate) enum " })) {
            if (std.mem.indexOf(u8, trimmed, "enum ")) |p| {
                found_name = extractIdent(trimmed, p + 5);
                found_kind = "enum";
            }
        } else if (common.hasPrefixAny(trimmed, &.{ "pub trait ", "trait " })) {
            if (std.mem.indexOf(u8, trimmed, "trait ")) |p| {
                found_name = extractIdent(trimmed, p + 6);
                found_kind = "interface";
            }
        } else if (common.hasPrefixAny(trimmed, &.{ "class ", "export class ", "export default class " })) {
            if (std.mem.indexOf(u8, trimmed, "class ")) |p| {
                found_name = extractIdent(trimmed, p + 6);
                found_kind = "class";
            }
        } else if (common.hasPrefixAny(trimmed, &.{ "function ", "async function ", "export function ", "export async function ", "export default function " })) {
            if (std.mem.indexOf(u8, trimmed, "function ")) |p| {
                found_name = extractIdent(trimmed, p + 9);
                found_kind = "fn";
            }
        } else if (common.hasPrefixAny(trimmed, &.{ "interface ", "export interface " })) {
            if (std.mem.indexOf(u8, trimmed, "interface ")) |p| {
                found_name = extractIdent(trimmed, p + 10);
                found_kind = "interface";
            }
        } else if (std.mem.startsWith(u8, trimmed, "func ")) {
            if (std.mem.indexOfScalar(u8, trimmed, '(')) |p_open| {
                if (std.mem.startsWith(u8, trimmed, "func (")) {
                    if (std.mem.indexOfScalarPos(u8, trimmed, p_open + 1, ')')) |p_close| {
                        found_name = extractIdent(trimmed, p_close + 1);
                    }
                } else {
                    found_name = extractIdent(trimmed, 5);
                }
            }
            if (found_name != null and std.mem.startsWith(u8, found_name.?, "Test")) {
                found_kind = "test";
                is_test = true;
            } else {
                found_kind = "fn";
            }
        } else if (std.mem.startsWith(u8, trimmed, "type ") and (std.mem.indexOf(u8, trimmed, " struct") != null or std.mem.indexOf(u8, trimmed, " interface") != null)) {
            found_name = extractIdent(trimmed, 5);
            found_kind = if (std.mem.indexOf(u8, trimmed, " interface") != null) "interface" else "struct";
        }

        if (found_name) |sym_name| {
            if (sym_name.len > 0) {
                const start_line = line_num;
                var end_line = start_line;

                // Determine end_line by brace depth
                {
                    var brace_depth: i32 = 0;
                    var entered_brace = false;
                    var k = line_idx;
                    while (k < total_lines) : (k += 1) {
                        countBraces(lines.items[k], &brace_depth, &entered_brace);
                        if (entered_brace and brace_depth <= 0) {
                            end_line = k + 1;
                            break;
                        }
                        if (k > line_idx + 5000) {
                            end_line = k + 1;
                            break;
                        }
                    }
                }

                if (end_line < start_line) end_line = start_line;

                const sym_id = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ rel_path, sym_name });
                const signature = try alloc.dupe(u8, trimmed);
                const docstring = try alloc.dupe(u8, doc_buf.list.items);
                doc_buf.list.clearRetainingCapacity();

                const symbol_idx = symbols.items.len;
                try symbols.append(alloc, .{
                    .symbol_id = sym_id,
                    .name = try alloc.dupe(u8, sym_name),
                    .kind = found_kind,
                    .rel_path = try alloc.dupe(u8, rel_path),
                    .line_start = start_line,
                    .line_end = end_line,
                    .signature = signature,
                    .docstring = docstring,
                    .community_id = hashDir(getDirname(rel_path)),
                    .is_god_node = 0,
                });

                // Extract call sites and body vocabulary inside function/test/struct symbol body
                var body_buf = OutputBuffer{ .alloc = alloc };
                defer body_buf.deinit();
                var seen_words = std.StringHashMap(void).init(alloc);
                defer seen_words.deinit();

                if (std.mem.eql(u8, found_kind, "fn") or std.mem.eql(u8, found_kind, "test") or std.mem.eql(u8, found_kind, "struct")) {
                    var call_k = line_idx;
                    const max_call_k = @min(end_line, total_lines);
                    while (call_k < max_call_k) : (call_k += 1) {
                        const b_line = lines.items[call_k];
                        const b_trimmed = std.mem.trimStart(u8, b_line, " \t");
                        if (std.mem.startsWith(u8, b_trimmed, "//") or std.mem.startsWith(u8, b_trimmed, "\\\\")) continue;
                        const b_num = call_k + 1;
                        var char_i: usize = 0;
                        while (char_i < b_line.len) {
                            if (std.ascii.isAlphabetic(b_line[char_i]) or b_line[char_i] == '_') {
                                const word_start = char_i;
                                while (char_i < b_line.len and (std.ascii.isAlphanumeric(b_line[char_i]) or b_line[char_i] == '_')) : (char_i += 1) {}
                                const word = b_line[word_start..char_i];

                                // Record unique body vocabulary terms (comments, identifiers, strings)
                                if (word.len >= 3 and word.len <= 48 and !isKeyword(word) and !isStdlibOrGenericNoise(word) and body_buf.list.items.len < 900) {
                                    const gop = try seen_words.getOrPut(word);
                                    if (!gop.found_existing) {
                                        if (body_buf.list.items.len > 0) try body_buf.writeByte(' ');
                                        try body_buf.writeAll(word);
                                    }
                                }

                                // Check if followed by '('
                                if (!std.mem.eql(u8, found_kind, "struct")) {
                                    var skip_ws = char_i;
                                    while (skip_ws < b_line.len and (b_line[skip_ws] == ' ' or b_line[skip_ws] == '\t')) : (skip_ws += 1) {}
                                    if (skip_ws < b_line.len and b_line[skip_ws] == '(') {
                                        if (!isKeyword(word) and !std.mem.eql(u8, word, sym_name)) {
                                            try raw_calls.append(alloc, .{
                                                .caller_idx = symbol_idx,
                                                .callee_name = try alloc.dupe(u8, word),
                                                .line = b_num,
                                            });
                                        }
                                    }
                                }
                            } else {
                                char_i += 1;
                            }
                        }
                    }
                }
                if (body_buf.list.items.len > 0) {
                    symbols.items[symbol_idx].body = try alloc.dupe(u8, body_buf.list.items);
                }
            }
        }
    }
}

// ── SQLite Database Schema & Initialization ──────────────────────────────────

const SCHEMA_SQL: [:0]const u8 =
    \\PRAGMA journal_mode = WAL;
    \\PRAGMA synchronous = NORMAL;
    \\PRAGMA temp_store = MEMORY;
    \\CREATE TABLE IF NOT EXISTS code_files (
    \\    rel_path TEXT PRIMARY KEY,
    \\    mtime REAL,
    \\    size_bytes INTEGER,
    \\    lang TEXT,
    \\    symbol_count INTEGER
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS code_symbols (
    \\    symbol_id TEXT PRIMARY KEY,
    \\    name TEXT,
    \\    kind TEXT,
    \\    rel_path TEXT,
    \\    line_start INTEGER,
    \\    line_end INTEGER,
    \\    signature TEXT,
    \\    docstring TEXT,
    \\    in_degree INTEGER DEFAULT 0,
    \\    out_degree INTEGER DEFAULT 0,
    \\    community_id INTEGER DEFAULT 0,
    \\    is_god_node INTEGER DEFAULT 0
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_symbols_name ON code_symbols(name);
    \\CREATE INDEX IF NOT EXISTS idx_symbols_relpath ON code_symbols(rel_path);
    \\CREATE INDEX IF NOT EXISTS idx_symbols_community ON code_symbols(community_id);
    \\CREATE INDEX IF NOT EXISTS idx_symbols_god ON code_symbols(is_god_node);
    \\
    \\CREATE VIRTUAL TABLE IF NOT EXISTS code_symbols_fts USING fts5(
    \\    symbol_id,
    \\    name,
    \\    kind,
    \\    rel_path,
    \\    signature,
    \\    docstring,
    \\    body,
    \\    tokenize = 'porter unicode61'
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS code_edges (
    \\    edge_id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    caller_id TEXT,
    \\    relation TEXT,
    \\    callee_id TEXT,
    \\    rel_path TEXT,
    \\    line INTEGER,
    \\    confidence TEXT,
    \\    UNIQUE(caller_id, relation, callee_id)
    \\);
    \\
    \\CREATE INDEX IF NOT EXISTS idx_edges_caller ON code_edges(caller_id);
    \\CREATE INDEX IF NOT EXISTS idx_edges_callee ON code_edges(callee_id);
    \\CREATE INDEX IF NOT EXISTS idx_edges_rel ON code_edges(relation);
;

pub fn getAtlasCodeDbPath(alloc: std.mem.Allocator, repo_path: []const u8) ![]const u8 {
    return try std.fmt.allocPrint(alloc, "{s}/.atlas/code.db", .{repo_path});
}

pub fn ensureAtlasDir(alloc: std.mem.Allocator, repo_path: []const u8) !void {
    const atlas_dir = try std.fmt.allocPrint(alloc, "{s}/.atlas", .{repo_path});
    defer alloc.free(atlas_dir);
    const atlas_z = try cStr(alloc, atlas_dir);
    defer alloc.free(atlas_z);
    _ = c.mkdir(atlas_z.ptr, 0o755);
}

pub fn openCodeDb(alloc: std.mem.Allocator, repo_path: []const u8, read_only: bool) !?*c.sqlite3 {
    try ensureAtlasDir(alloc, repo_path);
    const db_path = try getAtlasCodeDbPath(alloc, repo_path);
    defer alloc.free(db_path);
    const db = try common.openSqlite(alloc, db_path, 10000);
    if (!read_only) try execSql(db, SCHEMA_SQL);
    return db;
}

pub fn isIndexFresh(alloc: std.mem.Allocator, repo_path: []const u8) bool {
    const db_path = getAtlasCodeDbPath(alloc, repo_path) catch return false;
    defer alloc.free(db_path);
    const db_st = common.statPath(alloc, db_path) orelse return false;
    if (db_st.size < 4096) return false;
    var db_mtime = db_st.mtime;
    if (std.fmt.allocPrint(alloc, "{s}-wal", .{db_path})) |wal_path| {
        defer alloc.free(wal_path);
        if (common.statPath(alloc, wal_path)) |wal_st| {
            if (wal_st.mtime > db_mtime) db_mtime = wal_st.mtime;
        }
    } else |_| {}

    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (files.items) |f| alloc.free(f);
        files.deinit(alloc);
    }
    walkRepoFiles(alloc, repo_path, &files) catch return false;

    for (files.items) |rel| {
        const full = std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo_path, rel }) catch return false;
        defer alloc.free(full);
        const st = common.statPath(alloc, full) orelse return false;
        if (st.mtime > db_mtime) return false;
    }

    const db = common.openSqlite(alloc, db_path, 0) catch return false;
    defer _ = c.sqlite3_close(db);
    var ps = common.SqlStmt.prepareOpt(db, "SELECT body FROM code_symbols_fts LIMIT 0;") orelse return false;
    ps.deinit();

    const zig_legacy = c.getenv("GR0B_ZIG_LEGACY") != null;
    if (common.SqlStmt.prepareOpt(db, "SELECT (SELECT COUNT(*) FROM code_files WHERE lang = 'zig') = 0 OR ((SELECT COUNT(*) FROM code_symbols WHERE kind = 'module' AND rel_path LIKE '%.zig') > 0) = ?1;")) |*ms_val| {
        var ms = ms_val.*;
        defer ms.deinit();
        ms.bindInt(1, if (zig_legacy) 0 else 1);
        if (ms.stepRow() and ms.int(0) == 0) return false;
    }
    var stmt = common.SqlStmt.prepareOpt(db, "SELECT COUNT(*) FROM code_files;") orelse return false;
    defer stmt.deinit();
    return stmt.stepRow() and stmt.int(0) == @as(i64, @intCast(files.items.len));
}

// ── Indexing Pipeline & Community Detection ──────────────────────────────────

fn computeDegreesAndCommunities(
    alloc: std.mem.Allocator,
    symbols: []Symbol,
    edges: []const Edge,
    legacy_lp: bool,
) !void {
    if (symbols.len == 0) return;

    var sym_idx_map = std.StringHashMap(usize).init(alloc);
    defer sym_idx_map.deinit();
    for (symbols, 0..) |s, idx| {
        try sym_idx_map.put(s.symbol_id, idx);
    }

    var adj_lists = try alloc.alloc(std.ArrayListUnmanaged(usize), symbols.len);
    defer {
        for (adj_lists) |*al| al.deinit(alloc);
        alloc.free(adj_lists);
    }
    for (adj_lists) |*al| al.* = .empty;

    var seen_call = std.AutoHashMap(u64, void).init(alloc);
    defer seen_call.deinit();

    for (edges) |e| {
        if (!std.mem.eql(u8, e.relation, "calls")) continue;
        const u_idx = sym_idx_map.get(e.caller_id) orelse continue;
        const v_idx = sym_idx_map.get(e.callee_id) orelse continue;
        if (u_idx == v_idx) continue;
        const edge_key: u64 = (@as(u64, @intCast(u_idx)) << 32) | @as(u64, @intCast(v_idx));
        const gop = try seen_call.getOrPut(edge_key);
        if (!gop.found_existing) {
            symbols[u_idx].out_degree += 1;
            symbols[v_idx].in_degree += 1;
            try adj_lists[u_idx].append(alloc, v_idx);
            try adj_lists[v_idx].append(alloc, u_idx);
        }
    }

    if (legacy_lp) {
        var next_cids = try alloc.alloc(i64, symbols.len);
        defer alloc.free(next_cids);

        var lp_round: usize = 0;
        while (lp_round < 5) : (lp_round += 1) {
            for (symbols, 0..) |s, idx| {
                const nbrs = adj_lists[idx].items;
                if (nbrs.len == 0) {
                    next_cids[idx] = s.community_id;
                    continue;
                }
                var best_cid = s.community_id;
                var max_v: usize = 0;
                for (nbrs) |n_idx| {
                    const cand_cid = symbols[n_idx].community_id;
                    var v_cnt: usize = 0;
                    for (nbrs) |m_idx| {
                        if (symbols[m_idx].community_id == cand_cid) v_cnt += 1;
                    }
                    if (v_cnt > max_v) {
                        max_v = v_cnt;
                        best_cid = cand_cid;
                    }
                }
                next_cids[idx] = best_cid;
            }
            for (symbols, 0..) |*s, idx| {
                s.community_id = next_cids[idx];
            }
        }
        return;
    }

    // Hub-penalized Newman-Girvan modularity clustering:
    // 1. Seed each distinct file with a collision-free deterministic community_id.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var file_cid = std.StringHashMap(i64).init(a);
    var used_cids = std.AutoHashMap(i64, void).init(a);
    var dir_set = std.StringHashMap(void).init(a);
    var file_members = std.StringHashMap(std.ArrayListUnmanaged(usize)).init(a);

    var non_mod_total: usize = 0;
    for (symbols, 0..) |*s, idx| {
        if (!std.mem.eql(u8, s.kind, "module") and !std.mem.eql(u8, s.kind, "file")) {
            non_mod_total += 1;
        }
        try dir_set.put(getDirname(s.rel_path), {});
        const fg = try file_members.getOrPut(s.rel_path);
        if (!fg.found_existing) fg.value_ptr.* = .empty;
        try fg.value_ptr.append(a, idx);

        if (file_cid.get(s.rel_path)) |cid| {
            s.community_id = cid;
        } else {
            var cid = hashDir(s.rel_path);
            while (used_cids.contains(cid)) {
                cid = @mod(cid - 999, 9000) + 1000;
            }
            try used_cids.put(cid, {});
            try file_cid.put(s.rel_path, cid);
            s.community_id = cid;
        }
    }

    if (non_mod_total < 4) return;
    const multi_dir = dir_set.count() > 1;
    const max_comm_size: usize = @max(2, (non_mod_total * 45) / 100);

    // 2. Build weighted undirected edge list excluding pure leaf utility hubs across files.
    const WEdge = struct { u: usize, v: usize, w: f64 };
    var wedges: std.ArrayListUnmanaged(WEdge) = .empty;
    var pair_idx = std.AutoHashMap(u64, usize).init(a);

    const addWeighted = struct {
        fn add(
            al: std.mem.Allocator,
            we: *std.ArrayListUnmanaged(WEdge),
            pm: *std.AutoHashMap(u64, usize),
            ua: usize,
            vb: usize,
            w: f64,
        ) !void {
            if (ua == vb or w <= 0) return;
            const lo = @min(ua, vb);
            const hi = @max(ua, vb);
            const key: u64 = (@as(u64, @intCast(lo)) << 32) | @as(u64, @intCast(hi));
            const gop = try pm.getOrPut(key);
            if (gop.found_existing) {
                we.items[gop.value_ptr.*].w += w;
            } else {
                gop.value_ptr.* = we.items.len;
                try we.append(al, .{ .u = lo, .v = hi, .w = w });
            }
        }
    }.add;

    for (edges) |e| {
        if (!std.mem.eql(u8, e.relation, "calls") and
            !std.mem.eql(u8, e.relation, "references") and
            !std.mem.eql(u8, e.relation, "inherits")) continue;
        if (isWeakConfidence(e.confidence)) continue;
        const u = sym_idx_map.get(e.caller_id) orelse continue;
        const v = sym_idx_map.get(e.callee_id) orelse continue;
        if (u == v) continue;
        const su = symbols[u];
        const sv = symbols[v];
        if (std.mem.eql(u8, su.kind, "module") or std.mem.eql(u8, sv.kind, "module")) continue;

        const same_file = std.mem.eql(u8, su.rel_path, sv.rel_path);
        const u_leaf_hub = su.in_degree > 15 and su.out_degree <= 2;
        const v_leaf_hub = sv.in_degree > 15 and sv.out_degree <= 2;
        if (!same_file and (u_leaf_hub or v_leaf_hub)) continue;

        const du = @max(@as(i64, 1), su.in_degree + su.out_degree);
        const dv = @max(@as(i64, 1), sv.in_degree + sv.out_degree);
        var w: f64 = 1.0 / @sqrt(@as(f64, @floatFromInt(du * dv)));
        if (std.mem.eql(u8, e.relation, "references")) w *= 0.5;
        if (same_file) {
            w *= 1.5;
        } else if (multi_dir and std.mem.eql(u8, getDirname(su.rel_path), getDirname(sv.rel_path))) {
            w += 0.25;
        }
        try addWeighted(a, &wedges, &pair_idx, u, v, w);
    }

    // Intra-file anchor & container-method cohesion so isolated helpers stay with their file.
    var fit = file_members.iterator();
    while (fit.next()) |entry| {
        const idxs = entry.value_ptr.items;
        var anchor: ?usize = null;
        var best_deg: i64 = -1;
        for (idxs) |si| {
            const sy = symbols[si];
            if (std.mem.eql(u8, sy.kind, "module") or std.mem.eql(u8, sy.kind, "file")) continue;
            const d = sy.in_degree + sy.out_degree;
            if (d > best_deg) {
                best_deg = d;
                anchor = si;
            }
            if (std.mem.lastIndexOfScalar(u8, sy.symbol_id, '.')) |dot| {
                if (std.mem.indexOf(u8, sy.symbol_id, "::")) |dc| {
                    if (dot > dc) {
                        if (sym_idx_map.get(sy.symbol_id[0..dot])) |parent_idx| {
                            try addWeighted(a, &wedges, &pair_idx, parent_idx, si, 1.0);
                        }
                    }
                }
            }
        }
        if (anchor) |anc| {
            for (idxs) |si| {
                if (si == anc) continue;
                if (std.mem.eql(u8, symbols[si].kind, "module") or std.mem.eql(u8, symbols[si].kind, "file")) continue;
                try addWeighted(a, &wedges, &pair_idx, anc, si, 0.40);
            }
        }
    }

    if (wedges.items.len == 0) return;

    var node_strength = try a.alloc(f64, symbols.len);
    @memset(node_strength, 0);
    var two_m: f64 = 0;
    for (wedges.items) |we| {
        node_strength[we.u] += we.w;
        node_strength[we.v] += we.w;
        two_m += 2.0 * we.w;
    }
    if (two_m <= 0) return;

    // 3. Greedy Newman-Girvan modularity agglomeration over file communities (resolution = 1.15).
    const gamma: f64 = 1.15;
    var comm_size = std.AutoHashMap(i64, usize).init(a);
    var comm_vol = std.AutoHashMap(i64, f64).init(a);
    for (symbols, 0..) |s, idx| {
        if (std.mem.eql(u8, s.kind, "module") or std.mem.eql(u8, s.kind, "file")) continue;
        const sg = try comm_size.getOrPut(s.community_id);
        if (!sg.found_existing) sg.value_ptr.* = 0;
        sg.value_ptr.* += 1;
        const vg = try comm_vol.getOrPut(s.community_id);
        if (!vg.found_existing) vg.value_ptr.* = 0;
        vg.value_ptr.* += node_strength[idx];
    }

    var cross_w = std.AutoHashMap(u64, f64).init(a);
    var step: usize = 0;
    while (step < 256) : (step += 1) {
        cross_w.clearRetainingCapacity();
        for (wedges.items) |we| {
            const cu = symbols[we.u].community_id;
            const cv = symbols[we.v].community_id;
            if (cu == cv) continue;
            const lo_c: u32 = @intCast(@min(cu, cv));
            const hi_c: u32 = @intCast(@max(cu, cv));
            const pk: u64 = (@as(u64, lo_c) << 32) | @as(u64, hi_c);
            const cg = try cross_w.getOrPut(pk);
            if (!cg.found_existing) cg.value_ptr.* = 0;
            cg.value_ptr.* += we.w;
        }

        var best_dq: f64 = 1e-7;
        var best_pair: ?u64 = null;
        var cit = cross_w.iterator();
        while (cit.next()) |entry| {
            const pk = entry.key_ptr.*;
            const ca: i64 = @intCast(pk >> 32);
            const cb: i64 = @intCast(pk & 0xffff_ffff);
            const sz_a = comm_size.get(ca) orelse 0;
            const sz_b = comm_size.get(cb) orelse 0;
            if (sz_a + sz_b > max_comm_size) continue;

            const vol_a = comm_vol.get(ca) orelse 0;
            const vol_b = comm_vol.get(cb) orelse 0;
            const e_ab = entry.value_ptr.*;
            // Exact modularity gain (up to positive factor 2 / two_m): e_ab - gamma * vol_a * vol_b / two_m
            const dq = e_ab - gamma * (vol_a * vol_b) / two_m;
            if (dq > best_dq or (dq == best_dq and best_pair != null and pk < best_pair.?)) {
                best_dq = dq;
                best_pair = pk;
            }
        }

        const chosen = best_pair orelse break;
        const c1: i64 = @intCast(chosen >> 32);
        const c2: i64 = @intCast(chosen & 0xffff_ffff);
        const sz1 = comm_size.get(c1) orelse 0;
        const sz2 = comm_size.get(c2) orelse 0;
        const keep = if (sz1 >= sz2) c1 else c2;
        const drop = if (sz1 >= sz2) c2 else c1;

        for (symbols) |*s| {
            if (s.community_id == drop) s.community_id = keep;
        }
        try comm_size.put(keep, sz1 + sz2);
        _ = comm_size.remove(drop);
        try comm_vol.put(keep, (comm_vol.get(keep) orelse 0) + (comm_vol.get(drop) orelse 0));
        _ = comm_vol.remove(drop);
    }
}

pub fn runIndex(
    alloc: std.mem.Allocator,
    repo_path: []const u8,
    io: ?std.Io,
    quiet: bool,
) !void {
    // GR0B_CODE_TIMING=1 prints per-phase CPU time to stderr.
    const timing = c.getenv("GR0B_CODE_TIMING") != null;
    var t_phase = clock();

    var file_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (file_list.items) |f| alloc.free(f);
        file_list.deinit(alloc);
    }

    try walkRepoFiles(alloc, repo_path, &file_list);

    var symbols: std.ArrayListUnmanaged(Symbol) = .empty;
    defer {
        for (symbols.items) |s| {
            if (!s.owned) continue;
            alloc.free(s.symbol_id);
            alloc.free(s.name);
            alloc.free(s.rel_path);
            alloc.free(s.signature);
            alloc.free(s.docstring);
            if (s.body.len > 0) alloc.free(s.body);
        }
        symbols.deinit(alloc);
    }

    var raw_calls: std.ArrayListUnmanaged(RawCall) = .empty;
    defer {
        for (raw_calls.items) |rc| alloc.free(rc.callee_name);
        raw_calls.deinit(alloc);
    }

    var raw_imports: std.ArrayListUnmanaged(RawImport) = .empty;
    defer {
        for (raw_imports.items) |ri| {
            alloc.free(ri.caller_path);
            alloc.free(ri.import_path);
        }
        raw_imports.deinit(alloc);
    }

    // Python and Zig go through dedicated AST front ends; their strings live in dedicated arenas.
    const zig_legacy = c.getenv("GR0B_ZIG_LEGACY") != null;
    var py_arena = std.heap.ArenaAllocator.init(alloc);
    defer py_arena.deinit();
    const pa = py_arena.allocator();
    var py_files: std.ArrayListUnmanaged(py_graph.PyFile) = .empty;

    var zig_arena = std.heap.ArenaAllocator.init(alloc);
    defer zig_arena.deinit();
    const za = zig_arena.allocator();
    var zig_files: std.ArrayListUnmanaged(zig_graph.ZigFile) = .empty;

    // Extract AST from all files
    for (file_list.items) |rel_path| {
        const full_file_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo_path, rel_path });
        defer alloc.free(full_file_path);

        const lang = detectLang(rel_path);
        if (std.mem.eql(u8, lang, "python")) {
            const py_content = readFileMax(pa, full_file_path, 8 * 1024 * 1024) catch null;
            if (py_content) |bytes| {
                try py_files.append(pa, try py_graph.parseFile(pa, alloc, rel_path, bytes));
            }
            continue;
        }
        if (!zig_legacy and std.mem.eql(u8, lang, "zig")) {
            const zig_content = readFileMax(alloc, full_file_path, 8 * 1024 * 1024) catch null;
            if (zig_content) |bytes| {
                defer alloc.free(bytes);
                try zig_files.append(za, try zig_graph.parseFile(za, alloc, rel_path, bytes));
            }
            continue;
        }

        const content = readFileMax(alloc, full_file_path, 8 * 1024 * 1024) catch null;
        if (content) |bytes| {
            defer alloc.free(bytes);
            try parseSourceSymbolsAndCalls(
                alloc,
                rel_path,
                bytes,
                &symbols,
                &raw_calls,
                &raw_imports,
            );
        }
    }

    // Symbol Maps for 3-tier Call Resolution
    var file_sym_map = std.StringHashMap(std.StringHashMap([]const u8)).init(alloc);
    defer {
        var it = file_sym_map.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit();
        }
        file_sym_map.deinit();
    }

    var global_sym_map = std.StringHashMap([]const u8).init(alloc);
    defer global_sym_map.deinit();
    var global_sym_counts = std.StringHashMap(usize).init(alloc);
    defer global_sym_counts.deinit();

    for (symbols.items) |s| {
        if (!file_sym_map.contains(s.rel_path)) {
            try file_sym_map.put(s.rel_path, std.StringHashMap([]const u8).init(alloc));
        }
        var sub_map = file_sym_map.getPtr(s.rel_path).?;
        try sub_map.put(s.name, s.symbol_id);

        const prev_cnt = global_sym_counts.get(s.name) orelse 0;
        try global_sym_counts.put(s.name, prev_cnt + 1);
        if (prev_cnt == 0) {
            try global_sym_map.put(s.name, s.symbol_id);
        }
    }

    // File imports map: maps caller file -> list of imported target files
    var file_imp_targets = std.StringHashMap(std.ArrayListUnmanaged([]const u8)).init(alloc);
    defer {
        var it = file_imp_targets.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(alloc);
        }
        file_imp_targets.deinit();
    }

    for (raw_imports.items) |ri| {
        if (!file_imp_targets.contains(ri.caller_path)) {
            try file_imp_targets.put(ri.caller_path, .empty);
        }
        var list = file_imp_targets.getPtr(ri.caller_path).?;

        for (file_list.items) |fl| {
            if (std.mem.endsWith(u8, fl, ri.import_path)) {
                try list.append(alloc, fl);
                break;
            }
        }
    }

    if (timing) {
        const now = clock();
        std.debug.print("[gr0b-code timing] parse: {d} ms\n", .{@divTrunc((now - t_phase) * 1000, CLOCKS_PER_SEC)});
        t_phase = now;
    }
    // Resolve 3-tier Call Edges
    var edges: std.ArrayListUnmanaged(Edge) = .empty;
    defer {
        for (edges.items) |e| {
            if (!e.owned) continue;
            alloc.free(e.caller_id);
            alloc.free(e.callee_id);
            alloc.free(e.rel_path);
        }
        edges.deinit(alloc);
    }

    var same_file_count: usize = 0;
    var imported_count: usize = 0;
    var repo_global_count: usize = 0;

    const appendOwnedEdge = struct {
        fn f(a: std.mem.Allocator, list: *std.ArrayListUnmanaged(Edge), caller: []const u8, rel: []const u8, callee: []const u8, path: []const u8, line: usize, conf: []const u8) !void {
            try list.append(a, .{
                .caller_id = try a.dupe(u8, caller),
                .relation = rel,
                .callee_id = try a.dupe(u8, callee),
                .rel_path = try a.dupe(u8, path),
                .line = line,
                .confidence = conf,
            });
        }
    }.f;

    for (raw_calls.items) |rc| {
        if (rc.caller_idx >= symbols.items.len) continue;
        const caller_sym = symbols.items[rc.caller_idx];
        if (file_sym_map.get(caller_sym.rel_path)) |sub_map| {
            if (sub_map.get(rc.callee_name)) |target_id| {
                try appendOwnedEdge(alloc, &edges, caller_sym.symbol_id, "calls", target_id, caller_sym.rel_path, rc.line, "same-file");
                same_file_count += 1;
                continue;
            }
        }
        var resolved_tier2 = false;
        if (file_imp_targets.get(caller_sym.rel_path)) |cand_files| {
            for (cand_files.items) |cand_file| {
                if (file_sym_map.get(cand_file)) |cand_map| {
                    if (cand_map.get(rc.callee_name)) |target_id| {
                        try appendOwnedEdge(alloc, &edges, caller_sym.symbol_id, "calls", target_id, caller_sym.rel_path, rc.line, "imported-file");
                        imported_count += 1;
                        resolved_tier2 = true;
                        break;
                    }
                }
            }
        }
        if (resolved_tier2) continue;
        if ((global_sym_counts.get(rc.callee_name) orelse 0) == 1) {
            if (global_sym_map.get(rc.callee_name)) |target_id| {
                try appendOwnedEdge(alloc, &edges, caller_sym.symbol_id, "calls", target_id, caller_sym.rel_path, rc.line, "repo-global");
                repo_global_count += 1;
            }
        }
    }

    for (raw_imports.items) |ri| {
        for (file_list.items) |target_file| {
            if (std.mem.endsWith(u8, target_file, ri.import_path)) {
                try appendOwnedEdge(alloc, &edges, ri.caller_path, "imports", target_file, target_file, ri.line, "direct");
                break;
            }
        }
    }

    if (timing) {
        const now = clock();
        std.debug.print("[gr0b-code timing] resolve (non-Python): {d} ms\n", .{@divTrunc((now - t_phase) * 1000, CLOCKS_PER_SEC)});
        t_phase = now;
    }

    const ingestGraph = struct {
        fn f(a: std.mem.Allocator, syms_dst: *std.ArrayListUnmanaged(Symbol), edges_dst: *std.ArrayListUnmanaged(Edge), syms_in: []const common.GraphSymbol, edges_in: []const common.GraphEdge, use_dirname: bool) !void {
            for (syms_in) |gs| {
                try syms_dst.append(a, .{
                    .symbol_id = gs.id,
                    .name = gs.name,
                    .kind = gs.kind,
                    .rel_path = gs.rel_path,
                    .line_start = gs.line_start,
                    .line_end = gs.line_end,
                    .signature = gs.signature,
                    .docstring = gs.doc,
                    .body = gs.terms,
                    .community_id = hashDir(if (use_dirname) getDirname(gs.rel_path) else gs.rel_path),
                    .is_god_node = 0,
                    .owned = false,
                });
            }
            for (edges_in) |ge| {
                try edges_dst.append(a, .{
                    .caller_id = ge.caller,
                    .relation = ge.relation,
                    .callee_id = ge.callee,
                    .rel_path = ge.rel_path,
                    .line = ge.line,
                    .confidence = ge.confidence,
                    .owned = false,
                });
            }
        }
    }.f;

    var py_stats = py_graph.Stats{};
    if (py_files.items.len > 0) {
        var py_syms: std.ArrayListUnmanaged(common.GraphSymbol) = .empty;
        var py_edges: std.ArrayListUnmanaged(common.GraphEdge) = .empty;
        py_stats = try py_graph.resolve(pa, py_files.items, file_list.items, &py_syms, &py_edges);
        try ingestGraph(alloc, &symbols, &edges, py_syms.items, py_edges.items, true);
    }

    if (timing) {
        const now = clock();
        std.debug.print("[gr0b-code timing] resolve (Python): {d} ms\n", .{@divTrunc((now - t_phase) * 1000, CLOCKS_PER_SEC)});
        t_phase = now;
    }
    var zig_stats = zig_graph.Stats{};
    if (zig_files.items.len > 0) {
        var zig_syms: std.ArrayListUnmanaged(common.GraphSymbol) = .empty;
        var zig_edges: std.ArrayListUnmanaged(common.GraphEdge) = .empty;
        zig_stats = try zig_graph.resolve(za, zig_files.items, &zig_syms, &zig_edges);
        try ingestGraph(alloc, &symbols, &edges, zig_syms.items, zig_edges.items, false);
    }
    if (timing and zig_files.items.len > 0) {
        const now = clock();
        std.debug.print("[gr0b-code timing] resolve (Zig AST): {d} ms\n", .{@divTrunc((now - t_phase) * 1000, CLOCKS_PER_SEC)});
        t_phase = now;
    }

    try computeDegreesAndCommunities(alloc, symbols.items, edges.items, zig_legacy);

    if (timing) {
        const now = clock();
        std.debug.print("[gr0b-code timing] degrees + communities: {d} ms\n", .{@divTrunc((now - t_phase) * 1000, CLOCKS_PER_SEC)});
        t_phase = now;
    }
    // Database Insertion Transaction
    const db = try openCodeDb(alloc, repo_path, false);
    defer _ = c.sqlite3_close(db);

    try execSql(db, "BEGIN IMMEDIATE;");

    try execSql(db, "DELETE FROM code_files;");
    try execSql(db, "DELETE FROM code_symbols;");
    // Recreate the FTS table so indexes built before the `body` column get it.
    try execSql(db, "DROP TABLE IF EXISTS code_symbols_fts;");
    try execSql(db, "CREATE VIRTUAL TABLE code_symbols_fts USING fts5(symbol_id, name, kind, rel_path, signature, docstring, body, tokenize = 'porter unicode61');");
    try execSql(db, "DELETE FROM code_edges;");

    // Insert Files
    if (common.SqlStmt.prepareOpt(db, "INSERT OR REPLACE INTO code_files (rel_path, mtime, size_bytes, lang, symbol_count) VALUES (?, ?, ?, ?, ?);")) |*sf_val| {
        var stmt_f = sf_val.*;
        defer stmt_f.deinit();
        for (file_list.items) |fl| {
            const full_p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo_path, fl });
            defer alloc.free(full_p);
            const st_opt = common.statPath(alloc, full_p);
            stmt_f.reset();
            stmt_f.bindStr(1, fl);
            stmt_f.bindFloat(2, if (st_opt) |st| @floatFromInt(st.mtime) else 0);
            stmt_f.bindInt(3, if (st_opt) |st| st.size else 0);
            stmt_f.bindStr(4, detectLang(fl));
            stmt_f.bindInt(5, 0);
            _ = stmt_f.stepDone();
        }
    }

    if (common.SqlStmt.prepareOpt(db, "INSERT OR REPLACE INTO code_symbols (symbol_id, name, kind, rel_path, line_start, line_end, signature, docstring, in_degree, out_degree, community_id, is_god_node) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);")) |*ss_val| {
        var stmt_s = ss_val.*;
        defer stmt_s.deinit();
        if (common.SqlStmt.prepareOpt(db, "INSERT INTO code_symbols_fts (symbol_id, name, kind, rel_path, signature, docstring, body) VALUES (?, ?, ?, ?, ?, ?, ?);")) |*sf_val| {
            var stmt_fts = sf_val.*;
            defer stmt_fts.deinit();
            for (symbols.items) |s| {
                stmt_s.reset();
                stmt_s.bindStr(1, s.symbol_id);
                stmt_s.bindStr(2, s.name);
                stmt_s.bindStr(3, s.kind);
                stmt_s.bindStr(4, s.rel_path);
                stmt_s.bindInt(5, @intCast(s.line_start));
                stmt_s.bindInt(6, @intCast(s.line_end));
                stmt_s.bindStr(7, s.signature);
                stmt_s.bindStr(8, s.docstring);
                stmt_s.bindInt(9, s.in_degree);
                stmt_s.bindInt(10, s.out_degree);
                stmt_s.bindInt(11, s.community_id);
                stmt_s.bindInt(12, s.is_god_node);
                _ = stmt_s.stepDone();

                stmt_fts.reset();
                stmt_fts.bindStr(1, s.symbol_id);
                stmt_fts.bindStr(2, s.name);
                stmt_fts.bindStr(3, s.kind);
                stmt_fts.bindStr(4, s.rel_path);
                stmt_fts.bindStr(5, s.signature);
                stmt_fts.bindStr(6, s.docstring);
                stmt_fts.bindStr(7, s.body);
                _ = stmt_fts.stepDone();
            }
        }
    }

    if (common.SqlStmt.prepareOpt(db, "INSERT OR IGNORE INTO code_edges (caller_id, relation, callee_id, rel_path, line, confidence) VALUES (?, ?, ?, ?, ?, ?);")) |*se_val| {
        var stmt_e = se_val.*;
        defer stmt_e.deinit();
        for (edges.items) |e| {
            stmt_e.reset();
            stmt_e.bindStr(1, e.caller_id);
            stmt_e.bindStr(2, e.relation);
            stmt_e.bindStr(3, e.callee_id);
            stmt_e.bindStr(4, e.rel_path);
            stmt_e.bindInt(5, @intCast(e.line));
            stmt_e.bindStr(6, e.confidence);
            _ = stmt_e.stepDone();
        }
    }

    // Mark God Nodes (Top 15 highest degree hubs with both callers and callees)
    const update_gods_sql: [:0]const u8 =
        \\UPDATE code_symbols SET is_god_node = 1 WHERE symbol_id IN (
        \\    SELECT symbol_id FROM code_symbols
        \\    WHERE kind NOT IN ('file', 'module') AND in_degree > 0 AND out_degree > 0
        \\    ORDER BY (in_degree + out_degree) DESC, in_degree DESC
        \\    LIMIT 15
        \\);
    ;
    try execSql(db, update_gods_sql);

    try execSql(db, "COMMIT;");

    if (timing) {
        const now = clock();
        std.debug.print("[gr0b-code timing] sqlite insert: {d} ms\n", .{@divTrunc((now - t_phase) * 1000, CLOCKS_PER_SEC)});
        t_phase = now;
    }

    if (!quiet) {
        var buf = OutputBuffer{ .alloc = alloc };
        defer buf.deinit();

        try buf.print("[gr0b-code] Indexed repository: {s}\n", .{repo_path});
        try buf.print("[gr0b-code] Files indexed:       {d}\n", .{file_list.items.len});
        try buf.print("[gr0b-code] Symbols extracted:   {d}\n", .{symbols.items.len});
        try buf.print("[gr0b-code] Edges stored:        {d} (fallback scanner calls: same-file {d}, imported {d}, repo-global {d})\n", .{
            edges.items.len, same_file_count, imported_count, repo_global_count,
        });
        if (zig_files.items.len > 0) {
            try buf.print("[gr0b-code] Zig call sites:      {d} -> in-repo: same-file {d}, imported {d}, typed {d}; std/external/local: {d}; references: {d}, imports: {d}\n", .{
                zig_stats.call_sites,  zig_stats.calls_same_file,  zig_stats.calls_imported,
                zig_stats.calls_typed, zig_stats.calls_unresolved, zig_stats.references,
                zig_stats.imports,
            });
        }
        if (py_files.items.len > 0) {
            try buf.print("[gr0b-code] Python call sites:   {d} -> in-repo: same-file {d}, imported {d}, typed {d}, unique-name fallback {d} (+{d} override edges, +{d} implicit dunder edges); out-of-repo: external {d}, builtin {d}; unresolved {d}\n", .{
                py_stats.call_sites,    py_stats.calls_same_file,  py_stats.calls_imported, py_stats.calls_typed,
                py_stats.calls_unique,  py_stats.calls_override,   py_stats.calls_implicit, py_stats.calls_external,
                py_stats.calls_builtin, py_stats.calls_unresolved,
            });
            try buf.print("[gr0b-code] Python references:   {d}, inherits: {d}\n", .{ py_stats.references, py_stats.inherits });
        }
        try buf.print("[gr0b-code] Communities:         {s}\n", .{if (zig_legacy) "5-round label propagation" else "hub-penalized modularity"});
        try buf.print("[gr0b-code] Database ready at:   {s}/.atlas/code.db\n", .{repo_path});

        try common.writeStreamOrDebug(io, false, buf.list.items);
    }
}

pub fn autoIndexIfNeeded(alloc: std.mem.Allocator, repo_path: []const u8, io: ?std.Io) !void {
    if (!isIndexFresh(alloc, repo_path)) {
        try runIndex(alloc, repo_path, io, true);
    }
}

// ── Symbol lookup shared by explain / path / blast ──────────────────────────

/// Exact id, then exact name or qualified tail (`Class.method`, `file.py::Class.method`, `mod.fn`),
/// preferring exact ids, then real symbols over modules, then the best-connected one.
const SYMBOL_LOOKUP_SQL =
    \\SELECT symbol_id FROM code_symbols
    \\WHERE symbol_id = ?1 OR name = ?1
    \\   OR substr(symbol_id, -(length(?1) + 2)) = '::' || ?1
    \\   OR substr(symbol_id, -(length(?1) + 1)) = '.' || ?1
    \\   OR substr(symbol_id, -(length(?1) + 1)) = '/' || ?1
    \\   OR replace(replace(replace(replace(symbol_id, '/__init__.py::', '.'), '.py::', '.'), '.zig::', '.'), '/', '.') = replace(?1, '::', '.')
    \\   OR substr(replace(replace(replace(replace(symbol_id, '/__init__.py::', '.'), '.py::', '.'), '.zig::', '.'), '/', '.'), -(length(replace(?1, '::', '.')) + 1)) = '.' || replace(?1, '::', '.')
    \\ORDER BY (symbol_id = ?1) DESC, (kind = 'module') ASC, (in_degree + out_degree) DESC, symbol_id ASC
    \\LIMIT ?2;
;

pub fn lookupSymbolIds(alloc: std.mem.Allocator, db: ?*c.sqlite3, query: []const u8, limit: i64) !std.ArrayListUnmanaged([]const u8) {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    if (common.SqlStmt.prepareOpt(db, SYMBOL_LOOKUP_SQL)) |*st_val| {
        var st = st_val.*;
        defer st.deinit();
        st.bindStr(1, query);
        st.bindInt(2, limit);
        while (st.stepRow()) try out.append(alloc, try alloc.dupe(u8, st.text(0)));
    }
    return out;
}

fn rowToSymbol(st: common.SqlStmt, alloc: ?std.mem.Allocator) !Symbol {
    const d = struct {
        fn f(a_opt: ?std.mem.Allocator, s: []const u8) ![]const u8 {
            return if (a_opt) |a| try a.dupe(u8, s) else s;
        }
    }.f;
    return .{
        .symbol_id = try d(alloc, st.text(0)),
        .name = try d(alloc, st.text(1)),
        .kind = try d(alloc, st.text(2)),
        .rel_path = try d(alloc, st.text(3)),
        .line_start = @intCast(st.int(4)),
        .line_end = @intCast(st.int(5)),
        .signature = try d(alloc, st.text(6)),
        .docstring = try d(alloc, st.text(7)),
        .in_degree = st.int(8),
        .out_degree = st.int(9),
        .community_id = st.int(10),
        .is_god_node = st.int(11),
    };
}

fn looksLikePath(q: []const u8) bool {
    if (std.mem.indexOfScalar(u8, q, '/') != null and std.mem.indexOf(u8, q, "::") == null) return true;
    return isSupportedCodeFile(q);
}

fn communityIsInformative(db: ?*c.sqlite3, community_id: i64) bool {
    var st = common.SqlStmt.prepareOpt(db, "SELECT (SELECT COUNT(*) FROM code_symbols WHERE community_id = ?1) * 2 <= (SELECT COUNT(*) FROM code_symbols);") orelse return true;
    defer st.deinit();
    st.bindInt(1, community_id);
    return !st.stepRow() or st.int(0) != 0;
}

fn writeUnlinkedCallSites(
    alloc: std.mem.Allocator,
    db: ?*c.sqlite3,
    repo_path: []const u8,
    symbol_id: []const u8,
    name: []const u8,
    def_path: []const u8,
    def_line: i64,
    show: usize,
    out: *OutputBuffer,
) !usize {
    if (name.len < 2) return 0;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var linked: std.StringHashMapUnmanaged(void) = .empty;
    if (common.SqlStmt.prepareOpt(db, "SELECT caller_id FROM code_edges WHERE callee_id = ?;")) |*st_val| {
        var st = st_val.*;
        defer st.deinit();
        st.bindStr(1, symbol_id);
        while (st.stepRow()) try linked.put(a, try a.dupe(u8, st.text(0)), {});
    }

    const zig_legacy = c.getenv("GR0B_ZIG_LEGACY") != null;
    const is_zig_def = !zig_legacy and std.mem.endsWith(u8, def_path, ".zig");
    var container_name: ?[]const u8 = null;
    if (std.mem.indexOf(u8, symbol_id, "::")) |dc| {
        const qual = symbol_id[dc + 2 ..];
        if (std.mem.lastIndexOfScalar(u8, qual, '.')) |dot| container_name = qual[0..dot];
    }
    const is_qualified_method = container_name != null;

    var cross_file_callable = true;
    if (is_zig_def) {
        const vis_id = if (container_name) |cn| try std.fmt.allocPrint(a, "{s}::{s}", .{ def_path, cn }) else symbol_id;
        if (common.SqlStmt.prepareOpt(db, "SELECT signature FROM code_symbols WHERE symbol_id = ? LIMIT 1;")) |*vst_val| {
            var vst = vst_val.*;
            defer vst.deinit();
            vst.bindStr(1, vis_id);
            if (vst.stepRow() and !std.mem.startsWith(u8, vst.text(0), "pub ")) cross_file_callable = false;
        }
    }

    var zig_importers: std.StringHashMapUnmanaged(void) = .empty;
    if (is_zig_def) {
        try zig_importers.put(a, def_path, {});
        if (cross_file_callable) {
            var rev_imp = std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]const u8)).empty;
            if (common.SqlStmt.prepareOpt(db, "SELECT caller_id, callee_id FROM code_edges WHERE relation = 'imports';")) |*ist_val| {
                var ist = ist_val.*;
                defer ist.deinit();
                while (ist.stepRow()) {
                    const gop = try rev_imp.getOrPut(a, try a.dupe(u8, ist.text(1)));
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    try gop.value_ptr.append(a, try a.dupe(u8, ist.text(0)));
                }
            }
            var q_imp: std.ArrayListUnmanaged([]const u8) = .empty;
            try q_imp.append(a, def_path);
            var qi: usize = 0;
            while (qi < q_imp.items.len) : (qi += 1) {
                if (rev_imp.get(q_imp.items[qi])) |callers| {
                    for (callers.items) |cf| {
                        const gop = try zig_importers.getOrPut(a, cf);
                        if (!gop.found_existing) try q_imp.append(a, cf);
                    }
                }
            }
        }
    }

    var own_def: std.StringHashMapUnmanaged(void) = .empty;
    if (zig_legacy or !is_qualified_method) {
        if (common.SqlStmt.prepareOpt(db, "SELECT DISTINCT rel_path FROM code_symbols WHERE name = ? AND symbol_id != ?;")) |*st_val| {
            var st = st_val.*;
            defer st.deinit();
            st.bindStr(1, name);
            st.bindStr(2, symbol_id);
            while (st.stepRow()) try own_def.put(a, try a.dupe(u8, st.text(0)), {});
        }
    }

    var resolved_other_site: std.StringHashMapUnmanaged(void) = .empty;
    if (!zig_legacy) {
        if (common.SqlStmt.prepareOpt(db, "SELECT DISTINCT e.rel_path, e.line FROM code_edges e JOIN code_symbols s ON s.symbol_id = e.callee_id WHERE e.relation IN ('calls', 'references') AND s.name = ? AND e.callee_id != ?;")) |*st_val| {
            var st = st_val.*;
            defer st.deinit();
            st.bindStr(1, name);
            st.bindStr(2, symbol_id);
            while (st.stepRow()) try resolved_other_site.put(a, try std.fmt.allocPrint(a, "{s}:{d}", .{ st.text(0), st.int(1) }), {});
        }
    }

    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    if (common.SqlStmt.prepareOpt(db, "SELECT rel_path FROM code_files ORDER BY rel_path LIMIT 20000;")) |*st_val| {
        var st = st_val.*;
        defer st.deinit();
        while (st.stepRow()) try files.append(a, try a.dupe(u8, st.text(0)));
    }

    var encl = common.SqlStmt.prepareOpt(db, "SELECT symbol_id FROM code_symbols WHERE rel_path = ? AND line_start <= ? AND line_end >= ? AND kind NOT IN ('file', 'module') ORDER BY (line_end - line_start) ASC LIMIT 1;") orelse return 0;
    defer encl.deinit();

    const container_leaf: ?[]const u8 = if (container_name) |cn| (if (std.mem.lastIndexOfScalar(u8, cn, '.')) |d| cn[d + 1 ..] else cn) else null;

    var count: usize = 0;
    var listing = OutputBuffer{ .alloc = a };
    for (files.items) |rel| {
        if (own_def.contains(rel)) continue;
        const is_zig_file = !zig_legacy and std.mem.endsWith(u8, rel, ".zig");
        if (is_zig_def and is_zig_file and !zig_importers.contains(rel)) continue;
        const full = try std.fs.path.join(a, &.{ repo_path, rel });
        const content = (readFileMax(a, full, 2 * 1024 * 1024) catch null) orelse continue;
        if (std.mem.indexOf(u8, content, name) == null) continue;

        var zig_std_vars: std.StringHashMapUnmanaged(void) = .empty;
        if (is_zig_file) try collectZigStdBoundVars(a, content, &zig_std_vars);

        var line_no: i64 = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            line_no += 1;
            if (std.mem.indexOf(u8, line, name) == null) continue;
            const trimmed = std.mem.trimStart(u8, line, " \t");
            if (std.mem.startsWith(u8, trimmed, "//") or std.mem.startsWith(u8, trimmed, "#") or std.mem.startsWith(u8, trimmed, "\\\\")) continue;
            if (line_no == def_line and std.mem.eql(u8, rel, def_path)) continue;
            if (!hasCallOfZigAware(line, name, is_zig_file, container_leaf, &zig_std_vars)) continue;
            if (!zig_legacy and resolved_other_site.contains(try std.fmt.allocPrint(a, "{s}:{d}", .{ rel, line_no }))) continue;

            encl.reset();
            encl.bindStr(1, rel);
            encl.bindInt(2, line_no);
            encl.bindInt(3, line_no);
            const owner = if (encl.stepRow()) try a.dupe(u8, encl.text(0)) else "(top level)";
            if (linked.contains(owner) or std.mem.eql(u8, owner, symbol_id)) continue;

            count += 1;
            if (count <= show) try listing.print("  ? {s}:{d} in {s}\n", .{ rel, line_no, owner });
        }
    }
    if (count == 0) return 0;
    if (show == 0) {
        try out.print("{d} call site(s) of `{s}(` aren't linked to it and may widen this radius (gr0b explain {s} lists them).\n", .{ count, name, name });
        return count;
    }
    try out.print("\n### Call sites not linked to it ({d})\n", .{count});
    try out.print("Text matches of `{s}(` the graph didn't resolve to this symbol: missed calls, or calls to another `{s}`.\n", .{ name, name });
    try out.writeAll(listing.list.items);
    if (count > show) try out.print("  ... {d} more\n", .{count - show});
    return count;
}

/// Collects local/global variable names explicitly bound to `std.` or `c.` in a `.zig` file
/// (e.g. `var arena = std.heap.ArenaAllocator.init(...)`, `var list: std.ArrayListUnmanaged(...)`, `const Ast = std.zig.Ast`).
fn collectZigStdBoundVars(a: std.mem.Allocator, content: []const u8, out_vars: *std.StringHashMapUnmanaged(void)) !void {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        const t = std.mem.trimStart(u8, line, " \t");
        const after_kw = if (std.mem.startsWith(u8, t, "var "))
            t[4..]
        else if (std.mem.startsWith(u8, t, "const "))
            t[6..]
        else if (std.mem.startsWith(u8, t, "pub const "))
            t[10..]
        else
            continue;
        var e: usize = 0;
        while (e < after_kw.len and (std.ascii.isAlphanumeric(after_kw[e]) or after_kw[e] == '_')) : (e += 1) {}
        if (e == 0) continue;
        const vname = after_kw[0..e];
        const rest = std.mem.trimStart(u8, after_kw[e..], " \t");
        if (std.mem.startsWith(u8, rest, ":")) {
            const ty = std.mem.trimStart(u8, rest[1..], " \t?*");
            if (std.mem.startsWith(u8, ty, "std.") or std.mem.startsWith(u8, ty, "c.")) {
                try out_vars.put(a, vname, {});
            }
        } else if (std.mem.startsWith(u8, rest, "=")) {
            const rhs = std.mem.trimStart(u8, rest[1..], " \t");
            const unwrapped = if (std.mem.startsWith(u8, rhs, "try ")) std.mem.trimStart(u8, rhs[4..], " \t") else rhs;
            if (std.mem.startsWith(u8, unwrapped, "std.") or std.mem.startsWith(u8, unwrapped, "c.")) {
                try out_vars.put(a, vname, {});
            }
        }
    }
}

fn zigChainRootBeforeDot(before_dot: []const u8) []const u8 {
    var k = before_dot.len;
    while (k > 0) {
        const ch = before_dot[k - 1];
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '?' or ch == '*') {
            k -= 1;
        } else break;
    }
    const chain = before_dot[k..];
    const first_dot = std.mem.indexOfScalar(u8, chain, '.') orelse chain.len;
    return chain[0..first_dot];
}

fn zigLastSegBeforeDot(before_dot: []const u8) []const u8 {
    var k = before_dot.len;
    while (k > 0) {
        const ch = before_dot[k - 1];
        if (std.ascii.isAlphanumeric(ch) or ch == '_') k -= 1 else break;
    }
    return before_dot[k..];
}

/// `name(` in `line` as a call: not part of a longer identifier and not its own definition.
fn hasCallOf(line: []const u8, name: []const u8) bool {
    var empty: std.StringHashMapUnmanaged(void) = .empty;
    return hasCallOfZigAware(line, name, false, null, &empty);
}

fn hasCallOfZigAware(
    line: []const u8,
    name: []const u8,
    filter_zig_ext: bool,
    container_leaf: ?[]const u8,
    zig_std_vars: *const std.StringHashMapUnmanaged(void),
) bool {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, line, start, name)) |i| {
        start = i + 1;
        if (i > 0 and (std.ascii.isAlphanumeric(line[i - 1]) or line[i - 1] == '_' or line[i - 1] == '@')) continue;
        if (filter_zig_ext and i > 0 and line[i - 1] == '.') {
            const root = zigChainRootBeforeDot(line[0 .. i - 1]);
            if (std.mem.eql(u8, root, "std") or std.mem.eql(u8, root, "c") or std.mem.eql(u8, root, "builtin")) continue;
            if (root.len > 0 and zig_std_vars.contains(root)) continue;
            // Static `OtherType.init(` on a different PascalCase type is not `Container.init(`.
            if (container_leaf) |cleaf| {
                if (std.mem.eql(u8, name, "init")) {
                    const prev_seg = zigLastSegBeforeDot(line[0 .. i - 1]);
                    if (prev_seg.len == 0) continue; // e.g. `StringHashMap(T).init(`
                    if (std.ascii.isUpper(prev_seg[0]) and !std.mem.eql(u8, prev_seg, cleaf) and !std.mem.eql(u8, prev_seg, "Self")) {
                        continue;
                    }
                }
            }
        }
        var j = i + name.len;
        while (j < line.len and line[j] == ' ') j += 1;
        if (j >= line.len or line[j] != '(') continue;
        const before = std.mem.trimEnd(u8, line[0..i], " ");
        const def_words = [_][]const u8{ "fn", "def", "func", "function", "class", "struct" };
        var is_def = false;
        for (def_words) |w| {
            if (std.mem.endsWith(u8, before, w) and (before.len == w.len or !std.ascii.isAlphanumeric(before[before.len - w.len - 1]))) is_def = true;
        }
        if (!is_def) return true;
    }
    return false;
}

test "hasCallOf finds calls, not definitions or longer names" {
    try std.testing.expect(hasCallOf("    const t = resolve(sub);", "resolve"));
    try std.testing.expect(hasCallOf("x = self.resolve (a)", "resolve"));
    try std.testing.expect(!hasCallOf("pub fn resolve(sub: []const u8) T {", "resolve"));
    try std.testing.expect(!hasCallOf("def resolve(self):", "resolve"));
    try std.testing.expect(!hasCallOf("resolveAll(x)", "resolve"));
    try std.testing.expect(!hasCallOf("my_resolve(x)", "resolve"));
    try std.testing.expect(!hasCallOf("const resolve = 3;", "resolve"));
}

/// A name unlikely to occur as an ordinary word: mixed case, `_`, a digit, or 10+ characters.
fn identLike(name: []const u8) bool {
    if (name.len >= 10) return true;
    for (name, 0..) |ch, idx| {
        if (ch == '_' or std.ascii.isDigit(ch) or (idx > 0 and std.ascii.isUpper(ch))) return true;
    }
    return false;
}

test "identLike and wordIn" {
    try std.testing.expect(!identLike("main"));
    try std.testing.expect(!identLike("resolve"));
    try std.testing.expect(identLike("colText"));
    try std.testing.expect(identLike("parse_file"));
    try std.testing.expect(wordIn("calls colText(x)", "colText"));
    try std.testing.expect(!wordIn("calls colTexts", "colText"));
    try std.testing.expect(!wordIn("my_colText", "colText"));
}

/// `word` in `text` with no letter, digit or `_` glued to either side, case-sensitive.
fn wordIn(text: []const u8, word: []const u8) bool {
    if (word.len == 0) return false;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, text, start, word)) |i| {
        start = i + 1;
        const end = i + word.len;
        const left = i == 0 or !(std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_');
        const right = end >= text.len or !(std.ascii.isAlphanumeric(text[end]) or text[end] == '_');
        if (left and right) return true;
    }
    return false;
}

pub fn handleExplain(
    alloc: std.mem.Allocator,
    repo_path: []const u8,
    symbol_query: []const u8,
    slice_mode: bool,
    io: ?std.Io,
) !void {
    try autoIndexIfNeeded(alloc, repo_path, io);

    const db = try openCodeDb(alloc, repo_path, true);
    defer _ = c.sqlite3_close(db);

    // Look up symbol
    var candidates = try lookupSymbolIds(alloc, db, symbol_query, 6);
    defer {
        for (candidates.items) |cid| alloc.free(cid);
        candidates.deinit(alloc);
    }
    const lookup_sql =
        \\SELECT symbol_id, name, kind, rel_path, line_start, line_end, signature, docstring, in_degree, out_degree, community_id, is_god_node
        \\FROM code_symbols
        \\WHERE symbol_id = ?
        \\LIMIT 1;
    ;

    var found_sym: ?Symbol = null;
    if (candidates.items.len > 0) {
        if (common.SqlStmt.prepareOpt(db, lookup_sql)) |*st_val| {
            var stmt = st_val.*;
            defer stmt.deinit();
            stmt.bindStr(1, candidates.items[0]);
            if (stmt.stepRow()) found_sym = try rowToSymbol(stmt, alloc);
        }
    }
    if (found_sym == null) {
        if (common.SqlStmt.prepareOpt(db, "SELECT symbol_id, name, kind, rel_path, line_start, line_end, signature, docstring, in_degree, out_degree, community_id, is_god_node FROM code_symbols WHERE name LIKE ? OR symbol_id LIKE ? ORDER BY in_degree DESC LIMIT 1;")) |*sl_val| {
            var stmt_like = sl_val.*;
            defer stmt_like.deinit();
            const pattern = try std.fmt.allocPrint(alloc, "%{s}%", .{symbol_query});
            defer alloc.free(pattern);
            stmt_like.bindStr(1, pattern);
            stmt_like.bindStr(2, pattern);
            if (stmt_like.stepRow()) found_sym = try rowToSymbol(stmt_like, alloc);
        }
    }

    if (found_sym == null) {
        const not_found = try std.fmt.allocPrint(alloc, "Error: Symbol matching '{s}' not found in {s}\n", .{ symbol_query, repo_path });
        defer alloc.free(not_found);
        try common.writeStreamOrDebug(io, true, not_found);
        std.process.exit(1);
    }
    const sym = found_sym.?;
    defer {
        alloc.free(sym.symbol_id);
        alloc.free(sym.name);
        alloc.free(sym.kind);
        alloc.free(sym.rel_path);
        alloc.free(sym.signature);
        alloc.free(sym.docstring);
    }

    var out = OutputBuffer{ .alloc = alloc };
    defer out.deinit();

    try out.print("## {s} ({s}{s})\nSymbol ID:    {s}\nLocation:     {s}:{d}-{d}\nSignature:    {s}\n", .{
        sym.name, sym.kind, if (sym.is_god_node == 1) ", god node" else "", sym.symbol_id, sym.rel_path, sym.line_start, sym.line_end, sym.signature,
    });
    if (sym.docstring.len > 0) try out.print("Docstring:    {s}\n", .{sym.docstring});
    try out.print("Call Stats:   {d} caller(s), {d} callee(s)\n", .{ sym.in_degree, sym.out_degree });
    if (candidates.items.len > 1) {
        try out.writeAll("Also matches: ");
        for (candidates.items[1..], 0..) |cid, ci| {
            if (ci > 0) try out.writeAll(", ");
            try out.writeAll(cid);
        }
        if (candidates.items.len == 6) try out.writeAll(", ...");
        try out.writeAll(" (pass a qualified name or symbol ID to pick one)\n");
    }

    const writeEdgeDir = struct {
        fn f(d: ?*c.sqlite3, sql: []const u8, sid: []const u8, arrow: []const u8, empty_msg: []const u8, o: *OutputBuffer) !void {
            var n: usize = 0;
            if (common.SqlStmt.prepareOpt(d, sql)) |*st_val| {
                var st = st_val.*;
                defer st.deinit();
                st.bindStr(1, sid);
                while (st.stepRow()) {
                    n += 1;
                    try o.print("  {s} {s} [{s}/{s} @ {s}:{d}]\n", .{ arrow, st.text(0), st.text(4), st.text(3), st.text(1), st.int(2) });
                }
            }
            if (n == 0) try o.writeAll(empty_msg);
        }
    }.f;

    try out.writeAll("\n### Callers\n");
    try writeEdgeDir(db, "SELECT caller_id, rel_path, line, confidence, relation FROM code_edges WHERE callee_id = ? AND relation IN ('calls', 'references', 'inherits') ORDER BY relation = 'calls' DESC, " ++ WEAK_SQL ++ " ASC, line ASC LIMIT 40;", sym.symbol_id, "<-", "  (No direct callers recorded in repository)\n", &out);
    _ = try writeUnlinkedCallSites(alloc, db, repo_path, sym.symbol_id, sym.name, sym.rel_path, @intCast(sym.line_start), 8, &out);

    try out.writeAll("\n### Callees\n");
    try writeEdgeDir(db, "SELECT callee_id, rel_path, line, confidence, relation FROM code_edges WHERE caller_id = ? AND relation IN ('calls', 'references', 'inherits') ORDER BY relation = 'calls' DESC, " ++ WEAK_SQL ++ " ASC, line ASC LIMIT 40;", sym.symbol_id, "->", "  (No outgoing callees recorded)\n", &out);

    if (communityIsInformative(db, sym.community_id)) {
        try out.writeAll("\n### Same community\n");
        if (common.SqlStmt.prepareOpt(db, "SELECT name, kind, rel_path, line_start, in_degree, out_degree FROM code_symbols WHERE community_id = ? AND symbol_id != ? ORDER BY (in_degree + out_degree) DESC LIMIT 5;")) |*sp_val| {
            var stmt_p = sp_val.*;
            defer stmt_p.deinit();
            stmt_p.bindInt(1, sym.community_id);
            stmt_p.bindStr(2, sym.symbol_id);
            while (stmt_p.stepRow()) {
                try out.print("  * {s} ({s}) [in: {d}, out: {d}] at {s}:{d}\n", .{ stmt_p.text(0), stmt_p.text(1), stmt_p.int(4), stmt_p.int(5), stmt_p.text(2), stmt_p.int(3) });
            }
        }
    }

    try out.writeAll("\n### Vault\n");
    const vault_dir = try common.resolveVaultDir(alloc, null);
    defer alloc.free(vault_dir);
    const gr0b_db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault_dir});
    defer alloc.free(gr0b_db_path);

    var gr0b_found = false;
    if (fileExists(alloc, gr0b_db_path)) {
        if (common.openSqlite(alloc, gr0b_db_path, 5000) catch null) |g_db| {
            defer _ = c.sqlite3_close(g_db);
            if (common.SqlStmt.prepareOpt(g_db, "SELECT pitfall_id, title, target_anchor, failure_point, why_not_retry FROM pitfalls WHERE target_anchor LIKE '%' || ? || '%' OR target_anchor LIKE '%' || ? || '%' OR title LIKE '%' || ? || '%' OR failure_point LIKE '%' || ? || '%' LIMIT 40;")) |*spit_val| {
                var stmt_pit = spit_val.*;
                defer stmt_pit.deinit();
                stmt_pit.bindStr(1, sym.name);
                stmt_pit.bindStr(2, sym.rel_path);
                stmt_pit.bindStr(3, sym.name);
                stmt_pit.bindStr(4, sym.name);
                var shown: usize = 0;
                while (shown < 3 and stmt_pit.stepRow()) {
                    const title = stmt_pit.text(1);
                    const anchor = stmt_pit.text(2);
                    const on_file = std.mem.indexOf(u8, anchor, sym.rel_path) != null;
                    const by_name = identLike(sym.name) and (wordIn(anchor, sym.name) or wordIn(title, sym.name) or wordIn(stmt_pit.text(3), sym.name));
                    if (!on_file and !by_name) continue;
                    shown += 1;
                    gr0b_found = true;
                    const lesson = stmt_pit.text(4);
                    try out.print("  pitfall {s}: {s}\n", .{ stmt_pit.text(0), title[0..@min(title.len, 200)] });
                    if (lesson.len > 0) try out.print("    {s}\n", .{lesson[0..@min(lesson.len, 160)]});
                }
            }

            if (common.SqlStmt.prepareOpt(g_db, "SELECT subject_id, predicate, object_id FROM kg_edges WHERE (object_id LIKE '%' || ? || '%' OR object_id LIKE '%/' || ?) AND predicate IN ('modified', 'references', 'supersedes') ORDER BY edge_id DESC LIMIT 8;")) |*skg_val| {
                var stmt_kg = skg_val.*;
                defer stmt_kg.deinit();
                stmt_kg.bindStr(1, sym.rel_path);
                stmt_kg.bindStr(2, sym.name);
                var sessions = OutputBuffer{ .alloc = alloc };
                defer sessions.deinit();
                while (stmt_kg.stepRow()) {
                    gr0b_found = true;
                    const subj = stmt_kg.text(0);
                    const pred = stmt_kg.text(1);
                    if (std.mem.eql(u8, pred, "modified") and std.mem.startsWith(u8, subj, "session:")) {
                        if (sessions.list.items.len > 0) try sessions.writeAll(", ");
                        try sessions.writeAll(subj["session:".len..]);
                    } else {
                        try out.print("  {s} {s} {s}\n", .{ subj, pred, stmt_kg.text(2) });
                    }
                }
                if (sessions.list.items.len > 0) {
                    try out.print("  sessions that changed {s}: {s}\n", .{ std.fs.path.basename(sym.rel_path), sessions.list.items });
                }
            }
        }
    }
    if (!gr0b_found) {
        try out.writeAll("  nothing recorded\n");
    }

    // Exact Source Slice
    try out.print("\n### Source ({s}:{d}-{d})\n", .{ sym.rel_path, sym.line_start, sym.line_end });
    const full_source_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo_path, sym.rel_path });
    defer alloc.free(full_source_path);

    if (readFileMax(alloc, full_source_path, 8 * 1024 * 1024) catch null) |source_bytes| {
        defer alloc.free(source_bytes);

        var cur_line: usize = 1;
        var iter = std.mem.splitScalar(u8, source_bytes, '\n');
        var printed_lines: usize = 0;
        const total_slice_lines = sym.line_end - sym.line_start + 1;
        const max_preview: usize = if (slice_mode) 100000 else 25;

        while (iter.next()) |line_slice| : (cur_line += 1) {
            if (cur_line >= sym.line_start and cur_line <= sym.line_end) {
                if (printed_lines < max_preview) {
                    var l_trimmed = line_slice;
                    if (l_trimmed.len > 0 and l_trimmed[l_trimmed.len - 1] == '\r') {
                        l_trimmed = l_trimmed[0 .. l_trimmed.len - 1];
                    }
                    try out.print("{d:>5} | {s}\n", .{ cur_line, l_trimmed });
                    printed_lines += 1;
                }
            }
        }

        if (!slice_mode and total_slice_lines > max_preview) {
            try out.print("       ... ({d} more lines. Pass --slice to view full {d} lines)\n", .{
                total_slice_lines - max_preview, total_slice_lines,
            });
        }

    } else {
        try out.writeAll("  (Could not read source file from disk)\n");
    }

    try common.writeStreamOrDebug(io, false, out.list.items);
}

// ── Edge strength ───────────────────────────────────────────────────────────

const WEAK_CONFIDENCES = [_][]const u8{ "unique-name", "unique-method", "hierarchy", "override" };

pub fn isWeakConfidence(conf: []const u8) bool {
    return common.inStrList(&WEAK_CONFIDENCES, conf);
}

/// SQL expression: 1 for weak edges (sorts strong first).
const WEAK_SQL = "(confidence IN ('unique-name', 'unique-method', 'hierarchy', 'override'))";

// ── Command 3: Path ──────────────────────────────────────────────────────────

const PathEdge = struct {
    target_id: []const u8,
    relation: []const u8,
    line: usize,
    forward: bool,
    weak: bool,
};

pub fn handlePath(
    alloc: std.mem.Allocator,
    repo_path: []const u8,
    from_query: []const u8,
    to_query: []const u8,
    max_hops: usize,
    io: ?std.Io,
) !void {
    try autoIndexIfNeeded(alloc, repo_path, io);

    const db = try openCodeDb(alloc, repo_path, true);
    defer _ = c.sqlite3_close(db);

    // Resolve from_id and to_id
    var from_id: ?[]const u8 = null;
    var to_id: ?[]const u8 = null;

    // A bare name can match several symbols (every binary has a `main`); keep the first, count the rest.
    var from_more: usize = 0;
    var to_more: usize = 0;
    {
        var from_c = try lookupSymbolIds(alloc, db, from_query, 6);
        defer from_c.deinit(alloc);
        if (from_c.items.len > 0) from_id = from_c.items[0];
        if (from_c.items.len > 1) {
            from_more = from_c.items.len - 1;
            for (from_c.items[1..]) |x| alloc.free(x);
        }
        var to_c = try lookupSymbolIds(alloc, db, to_query, 6);
        defer to_c.deinit(alloc);
        if (to_c.items.len > 0) to_id = to_c.items[0];
        if (to_c.items.len > 1) {
            to_more = to_c.items.len - 1;
            for (to_c.items[1..]) |x| alloc.free(x);
        }
    }

    // Fallback LIKE
    const resolveLike = struct {
        fn f(a: std.mem.Allocator, d: ?*c.sqlite3, q: []const u8) !?[]const u8 {
            var st = common.SqlStmt.prepareOpt(d, "SELECT symbol_id FROM code_symbols WHERE name LIKE ? LIMIT 1;") orelse return null;
            defer st.deinit();
            const pat = try std.fmt.allocPrint(a, "%{s}%", .{q});
            defer a.free(pat);
            st.bindStr(1, pat);
            return if (st.stepRow()) try a.dupe(u8, st.text(0)) else null;
        }
    }.f;
    if (from_id == null) from_id = try resolveLike(alloc, db, from_query);
    if (to_id == null) to_id = try resolveLike(alloc, db, to_query);

    if (from_id == null or to_id == null) {
        var err_b = OutputBuffer{ .alloc = alloc };
        defer err_b.deinit();
        if (from_id == null) try err_b.print("Error: Could not resolve start symbol '{s}'\n", .{from_query});
        if (to_id == null) try err_b.print("Error: Could not resolve target symbol '{s}'\n", .{to_query});
        try common.writeStreamOrDebug(io, true, err_b.list.items);
        std.process.exit(1);
    }
    defer {
        alloc.free(from_id.?);
        alloc.free(to_id.?);
    }

    var graph = std.StringHashMap(std.ArrayListUnmanaged(PathEdge)).init(alloc);
    defer {
        var it = graph.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.items) |e| {
                alloc.free(e.target_id);
                alloc.free(e.relation);
            }
            entry.value_ptr.deinit(alloc);
            alloc.free(entry.key_ptr.*);
        }
        graph.deinit();
    }

    if (common.SqlStmt.prepareOpt(db, "SELECT caller_id, relation, callee_id, line, confidence FROM code_edges WHERE relation IN ('calls', 'references', 'imports', 'inherits');")) |*se_val| {
        var stmt_e = se_val.*;
        defer stmt_e.deinit();
        while (stmt_e.stepRow()) {
            const u = stmt_e.text(0);
            const rel = stmt_e.text(1);
            const v = stmt_e.text(2);
            const line: usize = @intCast(stmt_e.int(3));
            const weak = isWeakConfidence(stmt_e.text(4));

            // Forward
            if (!graph.contains(u)) {
                try graph.put(try alloc.dupe(u8, u), .empty);
            }
            try graph.getPtr(u).?.append(alloc, .{
                .target_id = try alloc.dupe(u8, v),
                .relation = try alloc.dupe(u8, rel),
                .line = line,
                .forward = true,
                .weak = weak,
            });

            // Backward
            if (!graph.contains(v)) {
                try graph.put(try alloc.dupe(u8, v), .empty);
            }
            try graph.getPtr(v).?.append(alloc, .{
                .target_id = try alloc.dupe(u8, u),
                .relation = try alloc.dupe(u8, rel),
                .line = line,
                .forward = false,
                .weak = weak,
            });
        }
    }

    // Run BFS
    const QueueItem = struct {
        node_id: []const u8,
        depth: usize,
    };

    var queue: std.ArrayListUnmanaged(QueueItem) = .empty;
    defer queue.deinit(alloc);

    var visited = std.StringHashMap(void).init(alloc);
    defer visited.deinit();

    const ParentEdge = struct {
        prev_node: []const u8,
        relation: []const u8,
        line: usize,
        forward: bool,
    };
    var parents = std.StringHashMap(ParentEdge).init(alloc);
    defer parents.deinit();

    // Pass 1 follows edges in their direction (a real call chain); pass 2 ignores direction.
    var found_target = false;
    // Passes: strong directed, any directed, strong undirected, any undirected.
    const Pass = struct { forward_only: bool, strong_only: bool, label: []const u8 };
    const passes = [_]Pass{
        .{ .forward_only = true, .strong_only = true, .label = "directed" },
        .{ .forward_only = true, .strong_only = false, .label = "directed, uses weak (guessed) edges" },
        .{ .forward_only = false, .strong_only = true, .label = "undirected: no directed chain exists" },
        .{ .forward_only = false, .strong_only = false, .label = "undirected, uses weak (guessed) edges" },
    };
    var pass_label: []const u8 = passes[0].label;
    for (passes) |pass| {
        const forward_only = pass.forward_only;
        pass_label = pass.label;
        queue.clearRetainingCapacity();
        visited.clearRetainingCapacity();
        parents.clearRetainingCapacity();
        try queue.append(alloc, .{ .node_id = from_id.?, .depth = 0 });
        try visited.put(from_id.?, {});
        var q_head: usize = 0;

        while (q_head < queue.items.len) : (q_head += 1) {
            const item = queue.items[q_head];
            if (std.mem.eql(u8, item.node_id, to_id.?)) {
                found_target = true;
                break;
            }

            if (item.depth >= max_hops) continue;

            if (graph.get(item.node_id)) |edges_list| {
                for (edges_list.items) |e| {
                    if (forward_only and !e.forward) continue;
                    if (pass.strong_only and e.weak) continue;
                    if (!visited.contains(e.target_id)) {
                        try visited.put(e.target_id, {});
                        try parents.put(e.target_id, .{
                            .prev_node = item.node_id,
                            .relation = e.relation,
                            .line = e.line,
                            .forward = e.forward,
                        });
                        try queue.append(alloc, .{ .node_id = e.target_id, .depth = item.depth + 1 });
                    }
                }
            }
        }
        if (found_target) break;
    }

    var out = OutputBuffer{ .alloc = alloc };
    defer out.deinit();

    try out.print("## Path: {s} -> {s}\n", .{ from_id.?, to_id.? });
    if (from_more > 0) try out.print("'{s}' also matches {d}{s} other symbol(s); pass file::name to pick one.\n", .{ from_query, from_more, if (from_more == 5) "+" else "" });
    if (to_more > 0) try out.print("'{s}' also matches {d}{s} other symbol(s); pass file::name to pick one.\n", .{ to_query, to_more, if (to_more == 5) "+" else "" });

    if (found_target) {
        // Reconstruct path
        var path_nodes: std.ArrayListUnmanaged([]const u8) = .empty;
        defer path_nodes.deinit(alloc);
        var path_edges: std.ArrayListUnmanaged(ParentEdge) = .empty;
        defer path_edges.deinit(alloc);

        var cur = to_id.?;
        try path_nodes.append(alloc, cur);

        while (!std.mem.eql(u8, cur, from_id.?)) {
            const p = parents.get(cur).?;
            try path_edges.append(alloc, p);
            cur = p.prev_node;
            try path_nodes.append(alloc, cur);
        }

        // Reverse path
        std.mem.reverse([]const u8, path_nodes.items);
        std.mem.reverse(ParentEdge, path_edges.items);

        try out.print("Found connecting chain ({d} hop(s), {s}):\n\n", .{ path_edges.items.len, pass_label });
        try out.print("  {s}\n", .{path_nodes.items[0]});

        var step_idx: usize = 0;
        while (step_idx < path_edges.items.len) : (step_idx += 1) {
            const pe = path_edges.items[step_idx];
            const next_n = path_nodes.items[step_idx + 1];
            if (pe.forward) {
                try out.print("    --[{s} @ L{d}]--> {s}\n", .{ pe.relation, pe.line, next_n });
            } else {
                try out.print("    <--[{s} @ L{d}]-- {s}\n", .{ pe.relation, pe.line, next_n });
            }
        }
    } else {
        try out.print("No connecting path found between '{s}' and '{s}' within {d} hops.\n", .{
            from_query, to_query, max_hops,
        });
    }

    try common.writeStreamOrDebug(io, false, out.list.items);
}

// ── Command 4: Gods ──────────────────────────────────────────────────────────

pub fn handleGods(
    alloc: std.mem.Allocator,
    repo_path: []const u8,
    top_n: usize,
    io: ?std.Io,
) !void {
    try autoIndexIfNeeded(alloc, repo_path, io);

    const db = try openCodeDb(alloc, repo_path, true);
    defer _ = c.sqlite3_close(db);

    var out = OutputBuffer{ .alloc = alloc };
    defer out.deinit();

    try out.print("## Most-connected symbols (top {d})\n", .{top_n});

    const gods_sql =
        \\SELECT symbol_id, name, kind, rel_path, line_start, line_end, signature, in_degree, out_degree, community_id
        \\FROM code_symbols
        \\WHERE kind NOT IN ('file', 'module') AND in_degree > 0 AND out_degree > 0
        \\ORDER BY (in_degree + out_degree) DESC, in_degree DESC
        \\LIMIT ?;
    ;

    var rank: usize = 1;
    if (common.SqlStmt.prepareOpt(db, gods_sql)) |*sg_val| {
        var stmt_g = sg_val.*;
        defer stmt_g.deinit();
        stmt_g.bindInt(1, @intCast(top_n));
        while (stmt_g.stepRow()) : (rank += 1) {
            try out.print("#{d:<2} {s} ({s})  in {d} · out {d}  {s}:{d}-{d}\n    {s}\n", .{
                rank, stmt_g.text(1), stmt_g.text(2), stmt_g.int(7), stmt_g.int(8), stmt_g.text(3), stmt_g.int(4), stmt_g.int(5), stmt_g.text(6),
            });
        }
    }

    try out.writeAll("\n## Communities\n");
    var largest: i64 = 0;
    var total: i64 = 0;
    if (common.SqlStmt.prepareOpt(db, "SELECT COALESCE(MAX(n), 0), COALESCE(SUM(n), 0) FROM (SELECT COUNT(*) AS n FROM code_symbols WHERE kind NOT IN ('file', 'module') GROUP BY community_id);")) |*st_val| {
        var st = st_val.*;
        defer st.deinit();
        if (st.stepRow()) {
            largest = st.int(0);
            total = st.int(1);
        }
    }
    const lumped = total > 0 and largest * 2 > total;
    if (lumped) try out.print("  One cluster holds {d} of {d} symbols, so communities don't split this repo.\n\n", .{ largest, total });

    if (!lumped) {
        if (common.SqlStmt.prepareOpt(db, "SELECT community_id, COUNT(*) as sym_count FROM code_symbols WHERE community_id > 0 GROUP BY community_id HAVING sym_count >= 2 ORDER BY sym_count DESC LIMIT 8;")) |*sc_val| {
            var stmt_c = sc_val.*;
            defer stmt_c.deinit();
            while (stmt_c.stepRow()) {
                const cid = stmt_c.int(0);
                try out.print("Community #{d} ({d} symbols):\n", .{ cid, stmt_c.int(1) });
                if (common.SqlStmt.prepareOpt(db, "SELECT name, (in_degree + out_degree) as deg FROM code_symbols WHERE community_id = ? ORDER BY (in_degree + out_degree) DESC LIMIT 3;")) |*sh_val| {
                    var stmt_h = sh_val.*;
                    defer stmt_h.deinit();
                    stmt_h.bindInt(1, cid);
                    try out.writeAll("  Hubs:  ");
                    var hub_first = true;
                    while (stmt_h.stepRow()) {
                        if (!hub_first) try out.writeAll(", ");
                        try out.print("{s} (deg {d})", .{ stmt_h.text(0), stmt_h.int(1) });
                        hub_first = false;
                    }
                    try out.writeByte('\n');
                }
                if (common.SqlStmt.prepareOpt(db, "SELECT DISTINCT rel_path FROM code_symbols WHERE community_id = ? LIMIT 4;")) |*sfl_val| {
                    var stmt_fl = sfl_val.*;
                    defer stmt_fl.deinit();
                    stmt_fl.bindInt(1, cid);
                    try out.writeAll("  Files: ");
                    var file_first = true;
                    while (stmt_fl.stepRow()) {
                        if (!file_first) try out.writeAll(", ");
                        try out.print("{s}", .{stmt_fl.text(0)});
                        file_first = false;
                    }
                    try out.writeByte('\n');
                }
                try out.writeByte('\n');
            }
        }
    }

    try out.writeAll("## Cross-directory calls\n");
    var bridge_count: usize = 0;
    if (common.SqlStmt.prepareOpt(db, "SELECT e.caller_id, e.callee_id, e.rel_path, e.line, s1.rel_path as caller_path, s2.rel_path as callee_path FROM code_edges e JOIN code_symbols s1 ON s1.symbol_id = e.caller_id JOIN code_symbols s2 ON s2.symbol_id = e.callee_id WHERE e.relation = 'calls' AND s1.rel_path != s2.rel_path ORDER BY (s1.rel_path LIKE 'src/%') DESC;")) |*sb_val| {
        var stmt_b = sb_val.*;
        defer stmt_b.deinit();
        while (stmt_b.stepRow()) {
            const caller_dir = getDirname(stmt_b.text(4));
            const callee_dir = getDirname(stmt_b.text(5));
            if (!std.mem.eql(u8, caller_dir, callee_dir)) {
                bridge_count += 1;
                try out.print("  {s} ({s}) --[calls @ L{d}]--> {s} ({s})\n", .{ stmt_b.text(0), caller_dir, stmt_b.int(3), stmt_b.text(1), callee_dir });
                if (bridge_count >= 15) break;
            }
        }
    }
    if (bridge_count == 0) try out.writeAll("  none\n");

    try common.writeStreamOrDebug(io, false, out.list.items);
}

// ── Command 5: Blast Radius ──────────────────────────────────────────────────

pub fn handleBlast(
    alloc: std.mem.Allocator,
    repo_path: []const u8,
    target_query: []const u8,
    max_depth: usize,
    include_weak: bool,
    io: ?std.Io,
) !void {
    try autoIndexIfNeeded(alloc, repo_path, io);

    const db = try openCodeDb(alloc, repo_path, true);
    defer _ = c.sqlite3_close(db);

    var seeds: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (seeds.items) |s| alloc.free(s);
        seeds.deinit(alloc);
    }

    // Symbols first (unless the target looks like a path), then files.
    if (!looksLikePath(target_query)) {
        var sym_c = try lookupSymbolIds(alloc, db, target_query, 1);
        defer sym_c.deinit(alloc);
        for (sym_c.items) |sid| try seeds.append(alloc, sid);
    }

    if (seeds.items.len == 0) {
        if (common.SqlStmt.prepareOpt(db, "SELECT symbol_id FROM code_symbols WHERE rel_path = ? OR rel_path LIKE ?;")) |*sfs_val| {
            var stmt_fs = sfs_val.*;
            defer stmt_fs.deinit();
            const pat = try std.fmt.allocPrint(alloc, "%{s}%", .{target_query});
            defer alloc.free(pat);
            stmt_fs.bindStr(1, target_query);
            stmt_fs.bindStr(2, pat);
            while (stmt_fs.stepRow()) try seeds.append(alloc, try alloc.dupe(u8, stmt_fs.text(0)));
        }
    }
    if (seeds.items.len == 0) {
        if (common.SqlStmt.prepareOpt(db, "SELECT symbol_id FROM code_symbols WHERE name = ? OR symbol_id = ? OR name LIKE ? LIMIT 1;")) |*sss_val| {
            var stmt_ss = sss_val.*;
            defer stmt_ss.deinit();
            const pat = try std.fmt.allocPrint(alloc, "%{s}%", .{target_query});
            defer alloc.free(pat);
            stmt_ss.bindStr(1, target_query);
            stmt_ss.bindStr(2, target_query);
            stmt_ss.bindStr(3, pat);
            if (stmt_ss.stepRow()) try seeds.append(alloc, try alloc.dupe(u8, stmt_ss.text(0)));
        }
    }

    if (seeds.items.len == 0) {
        const not_found = try std.fmt.allocPrint(alloc, "Error: No file or symbol matching '{s}' found for blast radius.\n", .{target_query});
        defer alloc.free(not_found);
        try common.writeStreamOrDebug(io, true, not_found);
        std.process.exit(1);
    }

    var out = OutputBuffer{ .alloc = alloc };
    defer out.deinit();

    try out.print("## Blast radius: {s} (depth {d})\n", .{ target_query, max_depth });

    var visited = std.StringHashMap(void).init(alloc);
    defer {
        var it = visited.iterator();
        while (it.next()) |entry| alloc.free(entry.key_ptr.*);
        visited.deinit();
    }

    var current_frontier: std.ArrayListUnmanaged([]const u8) = .empty;
    defer current_frontier.deinit(alloc);

    for (seeds.items) |s| {
        try visited.put(try alloc.dupe(u8, s), {});
        try current_frontier.append(alloc, s);
    }

    var affected_tests = std.StringHashMap([]const u8).init(alloc);
    defer {
        var it = affected_tests.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            alloc.free(entry.value_ptr.*);
        }
        affected_tests.deinit();
    }

    const caller_query_sql =
        \\SELECT e.caller_id, e.rel_path, e.line, s.kind, s.name, e.relation, e.confidence
        \\FROM code_edges e
        \\LEFT JOIN code_symbols s ON s.symbol_id = e.caller_id
        \\WHERE e.callee_id = ? AND e.relation IN ('calls', 'references', 'inherits');
    ;

    var total_affected: usize = 0;
    var skipped_weak = std.StringHashMap(void).init(alloc);
    defer skipped_weak.deinit();
    var depth: usize = 1;

    while (depth <= max_depth and current_frontier.items.len > 0) : (depth += 1) {
        // Ownership of next_frontier moves into current_frontier at the end of the hop.
        var next_frontier: std.ArrayListUnmanaged([]const u8) = .empty;

        var hop_printed = false;

        if (common.SqlStmt.prepareOpt(db, caller_query_sql)) |*scq_val| {
            var stmt_cq = scq_val.*;
            defer stmt_cq.deinit();
            for (current_frontier.items) |target_id| {
                stmt_cq.reset();
                stmt_cq.bindStr(1, target_id);
                while (stmt_cq.stepRow()) {
                    const caller_id = stmt_cq.text(0);
                    const c_path = stmt_cq.text(1);
                    const line = stmt_cq.int(2);
                    const s_kind = stmt_cq.text(3);
                    const s_name = stmt_cq.text(4);
                    const e_rel = stmt_cq.text(5);
                    const e_conf = stmt_cq.text(6);

                    if (!include_weak and isWeakConfidence(e_conf)) {
                        if (!visited.contains(caller_id) and !skipped_weak.contains(caller_id)) {
                            try skipped_weak.put(try alloc.dupe(u8, caller_id), {});
                        }
                        continue;
                    }
                    if (!visited.contains(caller_id)) {
                        try visited.put(try alloc.dupe(u8, caller_id), {});
                        try next_frontier.append(alloc, try alloc.dupe(u8, caller_id));
                        total_affected += 1;
                        if (!hop_printed) {
                            try out.print("\n[Hop {d}] Upstream Callers:\n", .{depth});
                            hop_printed = true;
                        }
                        if (isWeakConfidence(e_conf)) {
                            try out.print("  <- {s} [{s}/{s}, weak @ {s}:{d}]\n", .{ caller_id, e_rel, e_conf, c_path, line });
                        } else {
                            try out.print("  <- {s} [{s} @ {s}:{d}]\n", .{ caller_id, e_rel, c_path, line });
                        }

                        if ((std.mem.eql(u8, s_kind, "test") or std.mem.startsWith(u8, s_name, "test") or std.mem.startsWith(u8, c_path, "test") or std.mem.indexOf(u8, c_path, "/test") != null or std.mem.indexOf(u8, c_path, "_test.") != null) and !affected_tests.contains(caller_id)) {
                            const loc = if (std.mem.eql(u8, s_kind, "test") and std.mem.endsWith(u8, c_path, ".zig") and s_name.len > 0 and !std.mem.startsWith(u8, s_name, "test@")) blk: {
                                var escaped = OutputBuffer{ .alloc = alloc };
                                defer escaped.deinit();
                                for (s_name) |ch| {
                                    if (ch == '"' or ch == '\\') try escaped.writeByte('\\');
                                    try escaped.writeByte(ch);
                                }
                                break :blk try std.fmt.allocPrint(alloc, "{s}:{d} — `zig test {s} --test-filter \"{s}\"`", .{ c_path, line, c_path, escaped.list.items });
                            } else if (std.mem.eql(u8, s_kind, "test") and std.mem.endsWith(u8, c_path, ".zig"))
                                try std.fmt.allocPrint(alloc, "{s}:{d} — `zig test {s}`", .{ c_path, line, c_path })
                            else
                                try std.fmt.allocPrint(alloc, "{s}:{d}", .{ c_path, line });
                            try affected_tests.put(try alloc.dupe(u8, caller_id), loc);
                        }
                    }
                }
            }
        }

        current_frontier.deinit(alloc);
        current_frontier = next_frontier;
    }

    try out.print("\nTotal affected symbols in blast radius: {d}\n", .{total_affected});
    if (seeds.items.len == 1) {
        if (common.SqlStmt.prepareOpt(db, "SELECT name, rel_path, line_start FROM code_symbols WHERE symbol_id = ?;")) |*st_val| {
            var st = st_val.*;
            defer st.deinit();
            st.bindStr(1, seeds.items[0]);
            if (st.stepRow()) _ = try writeUnlinkedCallSites(alloc, db, repo_path, seeds.items[0], st.text(0), st.text(1), st.int(2), 0, &out);
        }
    }
    if (!include_weak) {
        var extra: usize = 0;
        var it_w = skipped_weak.keyIterator();
        while (it_w.next()) |k| {
            if (!visited.contains(k.*)) extra += 1;
        }
        if (extra > 0) try out.print("(+{d} more caller(s) reachable only through weak, guessed edges; add --weak to include them)\n", .{extra});
    }

    try out.writeAll("\n## Tests to run\n");

    if (affected_tests.count() == 0) {
        try out.writeAll("  (No affected test suites identified in the blast radius)\n");
    } else {
        var it = affected_tests.iterator();
        while (it.next()) |entry| {
            try out.print("  * {s} (at {s})\n", .{ entry.key_ptr.*, entry.value_ptr.* });
        }
    }

    try common.writeStreamOrDebug(io, false, out.list.items);
}

// ── Command 6: Query ─────────────────────────────────────────────────────────

pub fn handleQuery(
    alloc: std.mem.Allocator,
    repo_path: []const u8,
    terms: []const u8,
    io: ?std.Io,
) !void {
    try autoIndexIfNeeded(alloc, repo_path, io);

    const db = try openCodeDb(alloc, repo_path, true);
    defer _ = c.sqlite3_close(db);

    var out = OutputBuffer{ .alloc = alloc };
    defer out.deinit();

    try out.print("## Query: \"{s}\"\n", .{terms});

    var matches: usize = 0;
    const writeOneHop = struct {
        fn f(d: ?*c.sqlite3, sql: []const u8, sid: []const u8, label: []const u8, o: *OutputBuffer) !void {
            if (common.SqlStmt.prepareOpt(d, sql)) |*st_val| {
                var st = st_val.*;
                defer st.deinit();
                st.bindStr(1, sid);
                try o.writeAll(label);
                var first = true;
                while (st.stepRow()) {
                    if (!first) try o.writeAll(", ");
                    try o.writeAll(st.text(0));
                    first = false;
                }
                if (first) try o.writeAll("(none)");
                try o.writeByte('\n');
            }
        }
    }.f;
    if (common.SqlStmt.prepareOpt(db, "SELECT s.symbol_id, s.name, s.kind, s.rel_path, s.line_start, s.line_end, s.signature, s.docstring, f.rank FROM code_symbols_fts f JOIN code_symbols s ON s.symbol_id = f.symbol_id WHERE code_symbols_fts MATCH ? ORDER BY f.rank ASC LIMIT 15;")) |*st_val| {
        var stmt = st_val.*;
        defer stmt.deinit();
        stmt.bindStr(1, terms);
        while (stmt.stepRow()) {
            matches += 1;
            const sym_id = stmt.text(0);
            try out.print("#{d}  {s} ({s}) at {s}:{d}-{d}\n    Signature: {s}\n", .{ matches, stmt.text(1), stmt.text(2), stmt.text(3), stmt.int(4), stmt.int(5), stmt.text(6) });
            const doc = stmt.text(7);
            if (doc.len > 0) try out.print("    Docstring: {s}\n", .{doc});
            try writeOneHop(db, "SELECT caller_id FROM code_edges WHERE callee_id = ? AND relation = 'calls' LIMIT 3;", sym_id, "    Callers:   ", &out);
            try writeOneHop(db, "SELECT callee_id FROM code_edges WHERE caller_id = ? AND relation = 'calls' LIMIT 3;", sym_id, "    Callees:   ", &out);
            try out.writeByte('\n');
        }
    }

    if (matches == 0) {
        if (common.SqlStmt.prepareOpt(db, "SELECT symbol_id, name, kind, rel_path, line_start, line_end, signature, docstring FROM code_symbols WHERE name LIKE ? OR signature LIKE ? ORDER BY in_degree DESC LIMIT 10;")) |*sl_val| {
            var stmt_l = sl_val.*;
            defer stmt_l.deinit();
            const pat = try std.fmt.allocPrint(alloc, "%{s}%", .{terms});
            defer alloc.free(pat);
            stmt_l.bindStr(1, pat);
            stmt_l.bindStr(2, pat);
            while (stmt_l.stepRow()) {
                matches += 1;
                try out.print("#{d}  {s} ({s}) at {s}:{d}-{d}\n    Signature: {s}\n\n", .{
                    matches, stmt_l.text(1), stmt_l.text(2), stmt_l.text(3), stmt_l.int(4), stmt_l.int(5), stmt_l.text(6),
                });
            }
        }
    }

    if (matches == 0) {
        try out.print("No symbols matching query '{s}'.\n", .{terms});
    }

    try common.writeStreamOrDebug(io, false, out.list.items);
}

// ── Main Entrypoint ──────────────────────────────────────────────────────────

/// The commands gr0b-code runs, in help order; usage and options live in cli.zig.
const code_commands = [_][]const u8{ "index", "explain", "path", "gods", "blast", "query", "locate" };

/// Fallback for argument shapes cli.check cannot see (flags before the command); exits 2.
fn usageExit(alloc: std.mem.Allocator, io: std.Io, name: []const u8) !noreturn {
    const msg = try std.fmt.allocPrint(alloc, "Usage: {s}\n", .{cli.find(name).?.usage});
    try std.Io.File.stderr().writeStreamingAll(io, msg);
    std.process.exit(2);
}

fn isCodeCommand(name: []const u8) bool {
    const cmd = cli.find(name) orelse return false;
    for (code_commands) |n| {
        if (cli.find(n).? == cmd) return true;
    }
    return false;
}

pub fn runWithArgs(alloc: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    if (args.len < 2 or cli.isHelp(args[1]) or std.mem.eql(u8, args[1], "help")) {
        var help: OutputBuffer = .{ .alloc = alloc };
        try help.writeAll("gr0b-code: the code graph commands, normally run as `gr0b <command>`.\n\nUsage:\n");
        for (code_commands) |name| try help.print("  {s}\n", .{cli.find(name).?.usage});
        try std.Io.File.stdout().writeStreamingAll(io, help.list.items);
        return;
    }
    if (isCodeCommand(args[1])) {
        try cli.enforce(alloc, io, cli.find(args[1]).?, args[2..]);
    } else if (!std.mem.startsWith(u8, args[1], "-")) {
        const msg = try std.fmt.allocPrint(alloc, "gr0b-code: unknown command '{s}'. Run `gr0b-code --help`.\n", .{args[1]});
        try std.Io.File.stderr().writeStreamingAll(io, msg);
        std.process.exit(2);
    }

    // Parse global flags
    var repo_dir: []const u8 = ".";
    var slice_flag = false;
    var weak_flag = false;
    var code_flag = false;
    var tests_flag = false;
    var no_graph_flag = false;
    var top_given = false;
    var issue_file: ?[]const u8 = null;
    var max_hops: usize = 6;
    var top_n: usize = 15;
    var depth: usize = 3;

    var clean_args: std.ArrayListUnmanaged([]const u8) = .empty;
    defer clean_args.deinit(alloc);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (cli.matchOpt(args, &i, "--repo")) |v| {
            repo_dir = v;
        } else if (cli.matchOpt(args, &i, "--issue-file")) |v| {
            issue_file = v;
        } else if (cli.matchOpt(args, &i, "--max-hops")) |v| {
            max_hops = std.fmt.parseInt(usize, v, 10) catch 6;
        } else if (cli.matchOpt(args, &i, "--top")) |v| {
            top_n = std.fmt.parseInt(usize, v, 10) catch 15;
            top_given = true;
        } else if (cli.matchOpt(args, &i, "--depth")) |v| {
            depth = std.fmt.parseInt(usize, v, 10) catch 3;
        } else if (std.mem.eql(u8, arg, "--slice")) {
            slice_flag = true;
        } else if (std.mem.eql(u8, arg, "--weak")) {
            weak_flag = true;
        } else if (std.mem.eql(u8, arg, "--code")) {
            code_flag = true;
        } else if (std.mem.eql(u8, arg, "--no-graph")) {
            no_graph_flag = true;
        } else if (std.mem.eql(u8, arg, "--include-tests")) {
            tests_flag = true;
        } else {
            try clean_args.append(alloc, arg);
        }
    }

    if (clean_args.items.len == 0) {
        try std.Io.File.stderr().writeStreamingAll(io, "gr0b-code: no command given. Run `gr0b-code --help`.\n");
        std.process.exit(2);
    }
    const subcmd = clean_args.items[0];

    const repo_dir_z = try cStr(alloc, repo_dir);
    defer alloc.free(repo_dir_z);
    var resolved_buf: [1024]u8 = undefined;
    const resolved_ptr = c.realpath(repo_dir_z.ptr, &resolved_buf);
    const final_repo = if (resolved_ptr != null) try alloc.dupe(u8, std.mem.span(resolved_ptr.?)) else try alloc.dupe(u8, repo_dir);
    defer alloc.free(final_repo);

    if (std.mem.eql(u8, subcmd, "index")) {
        try runIndex(alloc, final_repo, io, false);
    } else if (std.mem.eql(u8, subcmd, "explain")) {
        if (clean_args.items.len < 2) try usageExit(alloc, io, "explain");
        try handleExplain(alloc, final_repo, clean_args.items[1], slice_flag, io);
    } else if (std.mem.eql(u8, subcmd, "path")) {
        if (clean_args.items.len < 3) try usageExit(alloc, io, "path");
        try handlePath(alloc, final_repo, clean_args.items[1], clean_args.items[2], max_hops, io);
    } else if (std.mem.eql(u8, subcmd, "gods")) {
        try handleGods(alloc, final_repo, top_n, io);
    } else if (std.mem.eql(u8, subcmd, "blast")) {
        if (clean_args.items.len < 2) try usageExit(alloc, io, "blast");
        try handleBlast(alloc, final_repo, clean_args.items[1], depth, weak_flag, io);
    } else if (std.mem.eql(u8, subcmd, "locate")) {
        var text: []const u8 = "";
        if (issue_file) |path| {
            text = (readFileMax(alloc, path, 4 * 1024 * 1024) catch null) orelse {
                try std.Io.File.stderr().writeStreamingAll(io, "Error: cannot read --issue-file\n");
                std.process.exit(1);
            };
        } else if (clean_args.items.len >= 2) {
            text = clean_args.items[1];
        } else {
            try usageExit(alloc, io, "locate");
        }
        try autoIndexIfNeeded(alloc, final_repo, io);
        const db = try openCodeDb(alloc, final_repo, true);
        defer _ = c.sqlite3_close(db);
        var out = OutputBuffer{ .alloc = alloc };
        try locate.run(alloc, db, final_repo, text, locate.envOptions(.{ .top = if (top_given) top_n else 10, .show_code = code_flag, .include_tests = tests_flag, .no_graph = no_graph_flag }), &out);
        try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
    } else if (std.mem.eql(u8, subcmd, "query")) {
        if (clean_args.items.len < 2) try usageExit(alloc, io, "query");
        try handleQuery(alloc, final_repo, clean_args.items[1], io);
    } else {
        const unknown_msg = try std.fmt.allocPrint(alloc, "gr0b-code: unknown command '{s}'. Run `gr0b-code --help`.\n", .{subcmd});
        defer alloc.free(unknown_msg);
        try std.Io.File.stderr().writeStreamingAll(io, unknown_msg);
        std.process.exit(2);
    }
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

test {
    _ = py_graph;
    _ = zig_graph;
    _ = locate;
}

test "isSupportedCodeFile and detectLang" {
    try std.testing.expect(isSupportedCodeFile("main.zig"));
    try std.testing.expect(isSupportedCodeFile("indexer.py"));
    try std.testing.expect(isSupportedCodeFile("handler.rs"));
    try std.testing.expect(!isSupportedCodeFile("image.png"));
    try std.testing.expect(!isSupportedCodeFile("doc.pdf"));

    try std.testing.expectEqualStrings("zig", detectLang("src/common.zig"));
    try std.testing.expectEqualStrings("python", detectLang("scripts/analyze.py"));
    try std.testing.expectEqualStrings("rust", detectLang("engine/src/lib.rs"));
    try std.testing.expectEqualStrings("go", detectLang("pkg/server.go"));
}

test "hashDir directory hashing stability" {
    const h1 = hashDir("src");
    const h2 = hashDir("src");
    const h3 = hashDir("scripts");
    try std.testing.expectEqual(h1, h2);
    try std.testing.expect(h1 >= 1000 and h1 < 10000);
    try std.testing.expect(h3 >= 1000 and h3 < 10000);
}

test "code_symbols and code_edges in-memory SQLite schema" {
    var db: ?*c.sqlite3 = null;
    const rc = c.sqlite3_open(":memory:", &db);
    try std.testing.expectEqual(c.SQLITE_OK, rc);
    defer _ = c.sqlite3_close(db);

    try execSql(db, SCHEMA_SQL);

    // Insert test symbol
    const ins_sym = "INSERT INTO code_symbols (symbol_id, name, kind, rel_path, line_start, line_end, signature, docstring, in_degree, out_degree, community_id, is_god_node) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, ins_sym.ptr, @intCast(ins_sym.len), &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);

    bindText(stmt, 1, "src/test.zig::runTest");
    bindText(stmt, 2, "runTest");
    bindText(stmt, 3, "fn");
    bindText(stmt, 4, "src/test.zig");
    _ = c.sqlite3_bind_int64(stmt, 5, 10);
    _ = c.sqlite3_bind_int64(stmt, 6, 25);
    bindText(stmt, 7, "pub fn runTest() void");
    bindText(stmt, 8, "Runs unit tests");
    _ = c.sqlite3_bind_int64(stmt, 9, 3);
    _ = c.sqlite3_bind_int64(stmt, 10, 1);
    _ = c.sqlite3_bind_int64(stmt, 11, 2045);
    _ = c.sqlite3_bind_int64(stmt, 12, 1);

    try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(stmt));

    // Verify symbol query
    const q_sql = "SELECT name, kind, in_degree, is_god_node FROM code_symbols WHERE name = 'runTest';";
    var q_stmt: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, q_sql.ptr, @intCast(q_sql.len), &q_stmt, null));
    defer _ = c.sqlite3_finalize(q_stmt);

    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(q_stmt));
    try std.testing.expectEqualStrings("runTest", colText(q_stmt, 0));
    try std.testing.expectEqualStrings("fn", colText(q_stmt, 1));
    try std.testing.expectEqual(@as(i64, 3), c.sqlite3_column_int64(q_stmt, 2));
    try std.testing.expectEqual(@as(i64, 1), c.sqlite3_column_int64(q_stmt, 3));
}

test "parseSourceSymbolsAndCalls extracts Zig symbols" {
    const alloc = std.testing.allocator;
    const sample_zig =
        \\//! Test module
        \\const std = @import("std");
        \\
        \\/// Handles search queries
        \\pub fn handleSearch(query: []const u8) !void {
        \\    const trimmed = std.mem.trim(u8, query, " ");
        \\    runIndex();
        \\}
        \\
        \\fn runIndex() void {
        \\    _ = std.time.milliTimestamp();
        \\}
        \\
        \\test "search test" {
        \\    try handleSearch("foo");
        \\}
    ;

    var symbols: std.ArrayListUnmanaged(Symbol) = .empty;
    defer {
        for (symbols.items) |s| {
            alloc.free(s.symbol_id);
            alloc.free(s.name);
            alloc.free(s.rel_path);
            alloc.free(s.signature);
            alloc.free(s.docstring);
            if (s.body.len > 0) alloc.free(s.body);
        }
        symbols.deinit(alloc);
    }

    var raw_calls: std.ArrayListUnmanaged(RawCall) = .empty;
    defer {
        for (raw_calls.items) |rc| alloc.free(rc.callee_name);
        raw_calls.deinit(alloc);
    }

    var raw_imports: std.ArrayListUnmanaged(RawImport) = .empty;
    defer {
        for (raw_imports.items) |ri| {
            alloc.free(ri.caller_path);
            alloc.free(ri.import_path);
        }
        raw_imports.deinit(alloc);
    }

    try parseSourceSymbolsAndCalls(
        alloc,
        "src/sample.zig",
        sample_zig,
        &symbols,
        &raw_calls,
        &raw_imports,
    );

    try std.testing.expectEqual(@as(usize, 3), symbols.items.len);
    try std.testing.expectEqualStrings("handleSearch", symbols.items[0].name);
    try std.testing.expectEqualStrings("fn", symbols.items[0].kind);
    try std.testing.expectEqualStrings("runIndex", symbols.items[1].name);
    try std.testing.expectEqualStrings("test", symbols.items[2].kind);
    try std.testing.expect(symbols.items[0].line_end >= symbols.items[0].line_start);

    try std.testing.expect(raw_calls.items.len >= 2);
}

test "DiskRepo checkAnchors resolves symbol and Container.method spans via .atlas/code.db" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const repo_dir = try std.fmt.allocPrint(a, "/tmp/gr0b_anchor_codedb_{d}", .{c.getpid()});
    const src_dir = try std.fmt.allocPrint(a, "{s}/src", .{repo_dir});
    const git_dir = try std.fmt.allocPrint(a, "{s}/.git", .{repo_dir});
    try common.ensureDirRecursive(a, src_dir);
    try common.ensureDirRecursive(a, git_dir);

    const eng_path = try std.fmt.allocPrint(a, "{s}/engine.zig", .{src_dir});
    try common.writeFile(a, eng_path,
        \\const std = @import("std");
        \\
        \\pub const PacketGuard = struct {
        \\    pub fn validate(buf: []const u8) bool {
        \\        const min_hdr: usize = 8;
        \\        return buf.len >= min_hdr;
        \\    }
        \\};
    );

    try runIndex(a, repo_dir, null, true);
    const disk_repo = common.DiskRepo{ .root = repo_dir };

    const ok1 = try common.checkAnchors(a, disk_repo.source(), "src/engine.zig::PacketGuard.validate, const min_hdr: usize = 8;");
    try std.testing.expect(ok1 == .fresh);

    const stale_sym = try common.checkAnchors(a, disk_repo.source(), "src/engine.zig::PacketGuard.oldValidate");
    try std.testing.expect(stale_sym == .stale);

    const stale_span = try common.checkAnchors(a, disk_repo.source(), "src/engine.zig::PacketGuard.validate, legacy_crc32();");
    try std.testing.expect(stale_span == .stale);
}
