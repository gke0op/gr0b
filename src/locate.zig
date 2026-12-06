//! locate.zig — issue text → ranked shortlist of likely bug locations, in one call.
//!
//! 1. Cues from the text: traceback frames (`File "x.py", line N, in f`), `.py` paths,
//!    dotted names, code-like identifiers (snake_case, CamelCase, `name(`, `backticks`),
//!    and plain words.
//! 2. Seeds, strongest first: traceback functions, exact qualified names, rare identifiers
//!    (weight / number of symbols with that name), files named in the text, BM25 matches
//!    over names, signatures and docstrings.
//! 3. Personalised PageRank from the seeds over strong edges (calls / references /
//!    inherits; weak, guessed edges are left out), so code next to several cues rises.
//! 4. Compact output: top files, then top symbols with id, location, signature and why, and
//!    under each a `calls:` line with its cue-matching callees not already listed.

const std = @import("std");
const common = @import("common.zig");
const c = common.c;
const OutputBuffer = common.OutputBuffer;

pub const Options = struct {
    top: usize = 10,
    top_files: usize = 5,
    show_code: bool = false,
    include_tests: bool = false,
    /// Ablation: rank by the seeds alone (no PageRank over the graph).
    no_graph: bool = false,
    /// PageRank restart probability (higher keeps mass nearer the seeds).
    restart: f64 = 0.85,
    /// Hub penalty: final score divided by (1 + degree)^hub_beta.
    hub_beta: f64 = 0.0,
    /// Weight of walking an edge backwards (callee -> caller); forward edges weigh 1.
    back_w: f64 = 0.2,
    /// Weight of class <-> method containment links (0 = none).
    contain_w: f64 = 1.0,
    /// Under each of the first `callees_of` symbols, list up to `callees_k` of its callees
    /// (methods, for a class) that are not already in the list, best score first. The issue
    /// often names an entry point while the fix sits one call down; this lets the reader decide.
    callees_of: usize = 10,
    callees_k: usize = 3,
    /// Only list callees that match a cue themselves.
    callees_seeded: bool = true,
};

/// Optional overrides for tuning runs: GR0B_LOCATE_RESTART, GR0B_LOCATE_HUB.
pub fn envOptions(base: Options) Options {
    var o = base;
    if (c.getenv("GR0B_LOCATE_RESTART")) |v| o.restart = std.fmt.parseFloat(f64, std.mem.span(v)) catch o.restart;
    if (c.getenv("GR0B_LOCATE_HUB")) |v| o.hub_beta = std.fmt.parseFloat(f64, std.mem.span(v)) catch o.hub_beta;
    if (c.getenv("GR0B_LOCATE_BACK")) |v| o.back_w = std.fmt.parseFloat(f64, std.mem.span(v)) catch o.back_w;
    if (c.getenv("GR0B_LOCATE_CONTAIN")) |v| o.contain_w = std.fmt.parseFloat(f64, std.mem.span(v)) catch o.contain_w;
    if (c.getenv("GR0B_LOCATE_CALLEES_OF")) |v| o.callees_of = std.fmt.parseInt(usize, std.mem.span(v), 10) catch o.callees_of;
    if (c.getenv("GR0B_LOCATE_CALLEES_K")) |v| o.callees_k = std.fmt.parseInt(usize, std.mem.span(v), 10) catch o.callees_k;
    if (c.getenv("GR0B_LOCATE_CALLEES_ANY")) |v| o.callees_seeded = std.mem.span(v)[0] == '0';
    return o;
}

const Sym = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    rel_path: []const u8,
    line_start: i64,
    line_end: i64,
    signature: []const u8,
};

var blocked_global: []const bool = &.{};
const n_cue = 6;
var comp_global: [][n_cue]f64 = &.{};

fn cueKind(why: []const u8) usize {
    if (std.mem.startsWith(u8, why, "in traceback")) return 0;
    if (std.mem.startsWith(u8, why, "named in issue (")) return 1;
    if (std.mem.eql(u8, why, "named in issue")) return 2;
    if (std.mem.startsWith(u8, why, "word") or std.mem.startsWith(u8, why, "symbol name")) return 3;
    if (std.mem.startsWith(u8, why, "file")) return 4;
    return 5;
}

/// Split an identifier into lowercased snake_case / CamelCase / acronym sub-words (len >= 3, non-stop).
fn appendIdentParts(alloc: std.mem.Allocator, name: []const u8, out_parts: *std.ArrayListUnmanaged([]const u8)) !void {
    var ps: usize = 0;
    var pi: usize = 0;
    while (pi <= name.len) : (pi += 1) {
        const at_end = pi == name.len;
        const is_sep = !at_end and (name[pi] == '_' or !std.ascii.isAlphanumeric(name[pi]));
        const is_camel = !at_end and pi > ps and std.ascii.isUpper(name[pi]) and
            (std.ascii.isLower(name[pi - 1]) or
                (std.ascii.isUpper(name[pi - 1]) and pi + 1 < name.len and std.ascii.isLower(name[pi + 1])));
        if (at_end or is_sep or is_camel) {
            if (pi > ps) {
                const raw = name[ps..pi];
                if (raw.len >= 3 and !isStop(raw)) {
                    const lower = try alloc.alloc(u8, raw.len);
                    for (raw, 0..) |ch, k| lower[k] = std.ascii.toLower(ch);
                    var dup = false;
                    for (out_parts.items) |prev| {
                        if (std.mem.eql(u8, prev, lower)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try out_parts.append(alloc, lower);
                }
            }
            ps = if (is_sep) pi + 1 else pi;
        }
    }
}

const Frame = struct { path: []const u8, line: i64, func: []const u8, code: []const u8 };

const stopwords = [_][]const u8{
    "the",      "and",    "for",     "with",      "that",      "this",   "from",   "when",    "what",    "which",
    "have",     "has",    "had",     "not",       "but",       "are",    "was",    "were",    "will",    "would",
    "should",   "could",  "can",     "does",      "doesn",     "didn",   "isn",    "into",    "than",    "then",
    "there",    "their",  "they",    "them",      "these",     "those",  "been",   "being",   "also",    "only",
    "just",     "like",   "some",    "such",      "more",      "most",   "very",   "here",    "how",     "why",
    "where",    "who",    "all",     "any",       "each",      "other",  "about",  "after",   "before",  "because",
    "expected", "actual", "error",   "issue",     "bug",       "using",  "use",    "used",    "get",     "gets",
    "work",     "works",  "working", "example",   "following", "output", "result", "results", "returns", "return",
    "value",    "values", "true",    "false",     "none",      "self",   "import", "print",   "python",  "def",
    "class",    "file",   "line",    "code",      "case",      "cases",  "fix",    "fixed",   "same",    "instead",
    "however",  "seems",  "problem", "currently", "want",      "need",   "make",   "makes",   "added",
};

fn isStop(w: []const u8) bool {
    for (stopwords) |s| if (std.ascii.eqlIgnoreCase(w, s)) return true;
    return false;
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn codeLike(tok: []const u8) bool {
    if (std.mem.indexOfScalar(u8, tok, '_') != null) return true;
    var lower_seen = false;
    for (tok, 0..) |ch, i| {
        if (std.ascii.isLower(ch)) lower_seen = true;
        if (i > 0 and std.ascii.isUpper(ch) and lower_seen) return true;
    }
    return false;
}

fn isTestPath(p: []const u8) bool {
    const base = if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[i + 1 ..] else p;
    return std.mem.startsWith(u8, p, "test/") or std.mem.startsWith(u8, p, "tests/") or
        std.mem.indexOf(u8, p, "/test/") != null or std.mem.indexOf(u8, p, "/tests/") != null or
        std.mem.startsWith(u8, base, "test_") or std.mem.endsWith(u8, base, "_test.py") or
        std.mem.endsWith(u8, base, "_test.zig") or std.mem.eql(u8, base, "conftest.py");
}

fn isContainerKind(kind: []const u8, zig_ast: bool) bool {
    if (std.mem.eql(u8, kind, "class")) return true;
    if (!zig_ast) return false;
    return std.mem.eql(u8, kind, "struct") or std.mem.eql(u8, kind, "enum") or
        std.mem.eql(u8, kind, "union") or std.mem.eql(u8, kind, "opaque");
}

fn parseFrames(alloc: std.mem.Allocator, text: []const u8) !std.ArrayListUnmanaged(Frame) {
    const zig_ast = c.getenv("GR0B_ZIG_LEGACY") == null;
    var frames: std.ArrayListUnmanaged(Frame) = .empty;
    // Warning / compiler / panic style: /path/to/file.py:730: or src/foo.zig:105:12: ... in fnName
    const exts = if (zig_ast) &[_][]const u8{ ".py:", ".zig:" } else &[_][]const u8{".py:"};
    for (exts) |ext| {
        var q: usize = 0;
        while (std.mem.indexOfPos(u8, text, q, ext)) |at| {
            q = at + ext.len;
            var k = at + ext.len;
            while (k < text.len and std.ascii.isDigit(text[k])) : (k += 1) {}
            if (k == at + ext.len) continue;
            var b = at;
            while (b > 0 and !std.ascii.isWhitespace(text[b - 1]) and text[b - 1] != '"' and text[b - 1] != '\'' and text[b - 1] != '(' and text[b - 1] != '`') b -= 1;
            const line = std.fmt.parseInt(i64, text[at + ext.len .. k], 10) catch 0;
            const eol = std.mem.indexOfScalarPos(u8, text, k, '\n') orelse text.len;
            var func: []const u8 = "";
            if (zig_ast and std.mem.eql(u8, ext, ".zig:")) {
                const rest = text[k..eol];
                if (std.mem.indexOf(u8, rest, " in ")) |ii| {
                    var fk = ii + 4;
                    while (fk < rest.len and (isIdentChar(rest[fk]) or rest[fk] == '.')) : (fk += 1) {}
                    const full_fn = rest[ii + 4 .. fk];
                    func = if (std.mem.lastIndexOfScalar(u8, full_fn, '.')) |dot| full_fn[dot + 1 ..] else full_fn;
                }
            }
            var code: []const u8 = "";
            if (eol < text.len) {
                const nl_end = std.mem.indexOfScalarPos(u8, text, eol + 1, '\n') orelse text.len;
                const nxt = text[eol + 1 .. nl_end];
                const trimmed = std.mem.trim(u8, nxt, " \t\r");
                if (nxt.len > trimmed.len and trimmed.len >= 6 and !std.mem.startsWith(u8, trimmed, "^")) code = trimmed;
            }
            try frames.append(alloc, .{ .path = text[b .. at + ext.len - 1], .line = line, .func = func, .code = code });
        }
    }
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "File \"")) |at| {
        const ps = at + 6;
        const pe = std.mem.indexOfScalarPos(u8, text, ps, '"') orelse break;
        pos = pe + 1;
        var line: i64 = 0;
        var func: []const u8 = "";
        const eol = std.mem.indexOfScalarPos(u8, text, pe, '\n') orelse text.len;
        const rest = text[pe..eol];
        if (std.mem.indexOf(u8, rest, "line ")) |li| {
            var k = li + 5;
            while (k < rest.len and std.ascii.isDigit(rest[k])) : (k += 1) {}
            line = std.fmt.parseInt(i64, rest[li + 5 .. k], 10) catch 0;
        }
        if (std.mem.indexOf(u8, rest, ", in ")) |ii| {
            var k = ii + 5;
            while (k < rest.len and isIdentChar(rest[k])) : (k += 1) {}
            func = rest[ii + 5 .. k];
        }
        // The source line Python prints under the frame (anchors the frame across versions).
        var code: []const u8 = "";
        if (eol < text.len) {
            const nl_end = std.mem.indexOfScalarPos(u8, text, eol + 1, '\n') orelse text.len;
            const nxt = text[eol + 1 .. nl_end];
            const trimmed = std.mem.trim(u8, nxt, " \t\r");
            if (nxt.len > trimmed.len and trimmed.len >= 6 and !std.mem.startsWith(u8, trimmed, "File \"") and !std.mem.startsWith(u8, trimmed, "^")) code = trimmed;
        }
        try frames.append(alloc, .{ .path = text[ps..pe], .line = line, .func = func, .code = code });
    }
    return frames;
}

fn trailingMatch(x: []const u8, y: []const u8) usize {
    var n: usize = 0;
    var xi = std.mem.splitBackwardsScalar(u8, x, '/');
    var yi = std.mem.splitBackwardsScalar(u8, y, '/');
    while (true) {
        const a = xi.next() orelse break;
        const b = yi.next() orelse break;
        if (!std.mem.eql(u8, a, b)) break;
        n += 1;
    }
    return n;
}

/// Repo file sharing the most trailing path components with `p` (tracebacks carry absolute,
/// site-packages or src-less paths: `.../site-packages/matplotlib/colors.py` matches
/// `lib/matplotlib/colors.py`). Needs 2 components, or 1 when the file name is unique.
fn matchRepoFile(files: []const []const u8, p: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_n: usize = 0;
    var n_best: usize = 0; // how many files share best_n
    for (files) |f| {
        const n = trailingMatch(f, p);
        if (n == 0 or n < best_n) continue;
        if (n > best_n) {
            best = f;
            best_n = n;
            n_best = 1;
        } else {
            n_best += 1;
            if (f.len < best.?.len) best = f;
        }
    }
    if (best_n >= 2 or (best_n == 1 and n_best == 1)) return best;
    return null;
}

pub const Hit = struct {
    symbol_id: []const u8,
    rel_path: []const u8,
    line_start: i64,
    line_end: i64,
    rel_score: f64,
    signature: []const u8,
    why: []const u8,
    calls_label: []const u8,
    calls: []const u8,
};

pub const StructuredResult = struct {
    no_symbols: bool = false,
    no_cues: bool = false,
    top_files: []const []const u8 = &.{},
    hits: []const Hit = &.{},
};

const RankedLocate = struct {
    no_symbols: bool = false,
    no_cues: bool = false,
    syms: []const Sym = &.{},
    by_file: std.StringHashMap(std.ArrayListUnmanaged(u32)),
    seed: []const f64 = &.{},
    reason: []const []const u8 = &.{},
    adj: []const std.ArrayListUnmanaged(u32) = &.{},
    callees: []const std.ArrayListUnmanaged(u32) = &.{},
    r: []const f64 = &.{},
    order: []const u32 = &.{},
    file_score: std.StringHashMap(f64),
    files_sorted: []const []const u8 = &.{},
    cue_frames: []const []const u8 = &.{},
    cue_names: []const []const u8 = &.{},
    cue_paths: []const []const u8 = &.{},
};

fn rankSymbols(alloc: std.mem.Allocator, db: ?*c.sqlite3, repo_path: []const u8, text: []const u8, opts: Options) !RankedLocate {
    // ── Load symbols ────────────────────────────────────────────────────────
    var syms: std.ArrayListUnmanaged(Sym) = .empty;
    var by_id = std.StringHashMap(u32).init(alloc);
    var by_name = std.StringHashMap(std.ArrayListUnmanaged(u32)).init(alloc);
    var by_file = std.StringHashMap(std.ArrayListUnmanaged(u32)).init(alloc);
    {
        var st = try common.SqlStmt.prepare(db, "SELECT symbol_id, name, kind, rel_path, line_start, line_end, signature FROM code_symbols;");
        defer st.deinit();
        while (st.stepRow()) {
            const idx: u32 = @intCast(syms.items.len);
            const s = Sym{
                .id = try alloc.dupe(u8, st.text(0)),
                .name = try alloc.dupe(u8, st.text(1)),
                .kind = try alloc.dupe(u8, st.text(2)),
                .rel_path = try alloc.dupe(u8, st.text(3)),
                .line_start = st.int(4),
                .line_end = st.int(5),
                .signature = try alloc.dupe(u8, st.text(6)),
            };
            try syms.append(alloc, s);
            try by_id.put(s.id, idx);
            const g = try by_name.getOrPut(s.name);
            if (!g.found_existing) g.value_ptr.* = .empty;
            try g.value_ptr.append(alloc, idx);
            const gf = try by_file.getOrPut(s.rel_path);
            if (!gf.found_existing) gf.value_ptr.* = .empty;
            try gf.value_ptr.append(alloc, idx);
        }
    }
    const n = syms.items.len;
    if (n == 0) {
        return .{ .no_symbols = true, .by_file = by_file, .file_score = std.StringHashMap(f64).init(alloc) };
    }
    var file_list: std.ArrayListUnmanaged([]const u8) = .empty;
    {
        var it = by_file.keyIterator();
        while (it.next()) |k| try file_list.append(alloc, k.*);
    }

    // ── Seeds ───────────────────────────────────────────────────────────────
    const seed = try alloc.alloc(f64, n);
    @memset(seed, 0);
    const reason = try alloc.alloc([]const u8, n);
    @memset(reason, "");
    const reason_w = try alloc.alloc(f64, n);
    @memset(reason_w, 0);
    const blocked = try alloc.alloc(bool, n);
    for (syms.items, 0..) |sy, k| blocked[k] = !opts.include_tests and (isTestPath(sy.rel_path) or std.mem.eql(u8, sy.kind, "test"));
    blocked_global = blocked;
    // Seed mass by cue kind (for GR0B_LOCATE_DUMP): frame, qualified, name, word, file, text.
    const comp = try alloc.alloc([n_cue]f64, n);
    for (comp) |*cc| cc.* = @splat(0);
    comp_global = comp;
    const Adder = struct {
        fn add(sd: []f64, rs: [][]const u8, rw: []f64, i: u32, w: f64, why: []const u8) void {
            if (blocked_global[i]) return; // tests do not seed unless asked for
            sd[i] += w;
            comp_global[i][cueKind(why)] += w;
            if (w > rw[i]) {
                rw[i] = w;
                rs[i] = why;
            }
        }
    };

    var cue_frames: std.ArrayListUnmanaged([]const u8) = .empty;
    var cue_names: std.ArrayListUnmanaged([]const u8) = .empty;
    var cue_paths: std.ArrayListUnmanaged([]const u8) = .empty;
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var seen_tok = std.StringHashMap(void).init(alloc);

    const frames = try parseFrames(alloc, text);
    // Traceback frames: the deepest in-repo frame matters most, except decorator plumbing.
    const plumbing = [_][]const u8{ "wrapper", "wrapped", "inner", "func_wrapper", "decorator", "_wrapper", "__call__", "<module>" };
    for (frames.items, 0..) |fr, fi| {
        const rf = matchRepoFile(file_list.items, fr.path) orelse continue;
        var depth_w: f64 = 1.5 + 2.0 * @as(f64, @floatFromInt(fi + 1)) / @as(f64, @floatFromInt(frames.items.len));
        for (plumbing) |pl| if (std.mem.eql(u8, fr.func, pl)) {
            depth_w = 0.5;
        };
        _ = try seen_tok.getOrPut(rf); // not also a "file named in issue" cue
        // Re-anchor the line on the printed source text, nearest the reported line.
        var line = fr.line;
        if (fr.code.len > 0) {
            const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo_path, rf });
            if (common.readFileMax(alloc, full, 16 * 1024 * 1024) catch null) |src| {
                var ln: i64 = 1;
                var best_ln: i64 = 0;
                var lines = std.mem.splitScalar(u8, src, '\n');
                while (lines.next()) |l| : (ln += 1) {
                    if (std.mem.eql(u8, std.mem.trim(u8, l, " \t\r"), fr.code)) {
                        if (best_ln == 0 or @abs(ln - fr.line) < @abs(best_ln - fr.line)) best_ln = ln;
                    }
                }
                if (best_ln > 0) line = best_ln;
            }
        }
        try cue_frames.append(alloc, try std.fmt.allocPrint(alloc, "{s}:{d} in {s}", .{ rf, line, fr.func }));
        const idxs = by_file.get(rf) orelse continue;
        // The innermost function/method at that line, preferring one with the frame's name;
        // if line numbers moved (another version), the same-named symbol nearest the line.
        var best: ?u32 = null;
        var best_key: i64 = std.math.maxInt(i64);
        for (idxs.items) |si| {
            const sy = syms.items[si];
            if (std.mem.eql(u8, sy.kind, "module")) continue;
            const named = fr.func.len > 0 and std.mem.eql(u8, sy.name, fr.func);
            const in_span = line > 0 and sy.line_start <= line and line <= sy.line_end;
            if (!in_span and !named) continue;
            const span = sy.line_end - sy.line_start;
            const dist: i64 = if (in_span) 0 else @intCast(@abs(sy.line_start - line));
            // named & containing < containing (by span) < named elsewhere (by distance)
            const key: i64 = if (named and in_span) span else if (in_span) 1_000_000 + span else 2_000_000 + dist;
            if (key < best_key) {
                best_key = key;
                best = si;
            }
        }
        if (best) |b| {
            Adder.add(seed, reason, reason_w, b, depth_w, try std.fmt.allocPrint(alloc, "in traceback ({s}:{d})", .{ rf, line }));
        } else for (idxs.items) |si| Adder.add(seed, reason, reason_w, si, 0.2, "file in traceback");
    }

    // Dotted form of every symbol: lib/matplotlib/pyplot.py::get_cmap -> lib.matplotlib.pyplot.get_cmap
    const zig_ast = c.getenv("GR0B_ZIG_LEGACY") == null;
    const dotted = try alloc.alloc([]const u8, n);
    for (syms.items, 0..) |sy, k| {
        const dc = std.mem.indexOf(u8, sy.id, "::") orelse {
            dotted[k] = sy.id;
            continue;
        };
        var path = sy.id[0..dc];
        if (std.mem.endsWith(u8, path, ".py")) path = path[0 .. path.len - 3];
        if (zig_ast and std.mem.endsWith(u8, path, ".zig")) path = path[0 .. path.len - 4];
        if (std.mem.endsWith(u8, path, "/__init__")) path = path[0 .. path.len - 9];
        const qual = sy.id[dc + 2 ..];
        const buf = try alloc.alloc(u8, path.len + (if (std.mem.eql(u8, qual, "<module>")) 0 else qual.len + 1));
        @memcpy(buf[0..path.len], path);
        for (buf[0..path.len]) |*ch| {
            if (ch.* == '/') ch.* = '.';
        }
        if (!std.mem.eql(u8, qual, "<module>")) {
            buf[path.len] = '.';
            @memcpy(buf[path.len + 1 ..], qual);
        }
        dotted[k] = buf;
    }

    // Imports in the issue's code: `import numpy as np`, `from django.db import models`.
    var aliases = std.StringHashMap([]const u8).init(alloc);
    {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| {
            const t = std.mem.trim(u8, l, " \t>.");
            if (std.mem.startsWith(u8, t, "import ")) {
                var mods = std.mem.splitScalar(u8, t[7..], ',');
                while (mods.next()) |m0| {
                    const m = std.mem.trim(u8, m0, " ");
                    if (std.mem.indexOf(u8, m, " as ")) |as_at| {
                        try aliases.put(std.mem.trim(u8, m[as_at + 4 ..], " "), std.mem.trim(u8, m[0..as_at], " "));
                    }
                }
            } else if (std.mem.startsWith(u8, t, "from ")) {
                const imp = std.mem.indexOf(u8, t, " import ") orelse continue;
                const mod = std.mem.trim(u8, t[5..imp], " ");
                var names = std.mem.splitScalar(u8, t[imp + 8 ..], ',');
                while (names.next()) |n0| {
                    const nm = std.mem.trim(u8, n0, " ()");
                    if (nm.len == 0 or std.mem.eql(u8, nm, "*")) continue;
                    var local = nm;
                    var orig = nm;
                    if (std.mem.indexOf(u8, nm, " as ")) |as_at| {
                        orig = std.mem.trim(u8, nm[0..as_at], " ");
                        local = std.mem.trim(u8, nm[as_at + 4 ..], " ");
                    }
                    try aliases.put(local, try std.fmt.allocPrint(alloc, "{s}.{s}", .{ mod, orig }));
                }
            }
        }
    }

    // Names the issue defines itself (user code in the report): `class X`, `def f`, `x = ...`.
    var user_defined = std.StringHashMap(void).init(alloc);
    {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| {
            const t = std.mem.trim(u8, l, " \t>.");
            for ([_][]const u8{ "class ", "def " }) |kw| {
                if (std.mem.startsWith(u8, t, kw)) {
                    var e2: usize = kw.len;
                    while (e2 < t.len and isIdentChar(t[e2])) : (e2 += 1) {}
                    if (e2 > kw.len) try user_defined.put(t[kw.len..e2], {});
                }
            }
            var e3: usize = 0;
            while (e3 < t.len and isIdentChar(t[e3])) : (e3 += 1) {}
            if (e3 > 0 and e3 + 2 < t.len and t[e3] == ' ' and t[e3 + 1] == '=' and t[e3 + 2] == ' ') try user_defined.put(t[0..e3], {});
        }
    }

    // Tokens
    var i: usize = 0;
    while (i < text.len) {
        if (!isIdentStart(text[i])) {
            i += 1;
            continue;
        }
        const ts = i;
        while (i < text.len and (isIdentChar(text[i]) or (text[i] == '.' and i + 1 < text.len and isIdentStart(text[i + 1])) or
            (text[i] == '/' and i + 1 < text.len and isIdentStart(text[i + 1])))) : (i += 1)
        {}
        var tok = text[ts..i];
        const called = i < text.len and text[i] == '(';
        const ticked = (ts > 0 and text[ts - 1] == '`') or (i < text.len and text[i] == '`');
        const is_zig_path = zig_ast and std.mem.endsWith(u8, tok, ".zig");
        if (std.mem.endsWith(u8, tok, ".py") or is_zig_path or std.mem.indexOfScalar(u8, tok, '/') != null) {
            // file path
            const p = if (std.mem.endsWith(u8, tok, ".py") or is_zig_path) tok else continue;
            if (matchRepoFile(file_list.items, p)) |rf| {
                if (!(try seen_tok.getOrPut(rf)).found_existing) {
                    try cue_paths.append(alloc, rf);
                    if (by_file.get(rf)) |idxs| for (idxs.items) |si| {
                        const w: f64 = if (std.mem.eql(u8, syms.items[si].kind, "module")) 1.0 else 0.3;
                        Adder.add(seed, reason, reason_w, si, w, "file named in issue");
                    };
                }
            }
            continue;
        }
        if ((try seen_tok.getOrPut(tok)).found_existing) continue;
        // Expand an import alias at the head: plt.get_cmap -> matplotlib.pyplot.get_cmap
        var expanded = tok;
        {
            const head_end = std.mem.indexOfScalar(u8, tok, '.') orelse tok.len;
            if (aliases.get(tok[0..head_end])) |full| {
                expanded = try std.fmt.allocPrint(alloc, "{s}{s}", .{ full, tok[head_end..] });
            }
        }
        if (std.mem.indexOfScalar(u8, expanded, '.') != null) {
            // dotted module path: a symbol whose dotted form ends with it (component-aligned);
            // re-exports (pkg.Name defined deeper) fall back to package prefix + name.
            var dot_hits: usize = 0;
            for (dotted, 0..) |df, k| {
                if (std.mem.endsWith(u8, df, expanded) and (df.len == expanded.len or df[df.len - expanded.len - 1] == '.')) {
                    Adder.add(seed, reason, reason_w, @intCast(k), 2.5, "named in issue (module path)");
                    dot_hits += 1;
                }
            }
            if (dot_hits == 0) {
                const first_end = std.mem.indexOfScalar(u8, expanded, '.').?;
                const last_start = std.mem.lastIndexOfScalar(u8, expanded, '.').? + 1;
                const pkg = expanded[0..first_end];
                const nm = expanded[last_start..];
                var cands: std.ArrayListUnmanaged(u32) = .empty;
                for (dotted, 0..) |df, k| {
                    if (std.mem.endsWith(u8, df, nm) and df.len > nm.len and df[df.len - nm.len - 1] == '.' and
                        (std.mem.startsWith(u8, df, pkg) or std.mem.indexOf(u8, df, try std.fmt.allocPrint(alloc, ".{s}.", .{pkg})) != null) and
                        !std.mem.eql(u8, syms.items[k].kind, "module"))
                    {
                        try cands.append(alloc, @intCast(k));
                    }
                }
                if (cands.items.len > 0 and cands.items.len <= 3) {
                    for (cands.items) |k| Adder.add(seed, reason, reason_w, k, 2.0, "named in issue (re-exported path)");
                    dot_hits = cands.items.len;
                }
            }
            if (dot_hits > 0 and !std.mem.eql(u8, expanded, tok)) try cue_names.append(alloc, expanded);
        }
        if (std.mem.indexOfScalar(u8, tok, '.') != null) {
            // dotted name: exact qualified match, then its parts
            var matched = false;
            var it = by_id.iterator();
            while (it.next()) |entry| {
                const sid = entry.key_ptr.*;
                const dc = std.mem.indexOf(u8, sid, "::") orelse continue;
                const qual = sid[dc + 2 ..];
                if (std.mem.endsWith(u8, tok, qual) and (tok.len == qual.len or tok[tok.len - qual.len - 1] == '.') and std.mem.indexOfScalar(u8, qual, '.') != null) {
                    Adder.add(seed, reason, reason_w, entry.value_ptr.*, 2.5, "named in issue (qualified)");
                    matched = true;
                }
            }
            if (matched) try cue_names.append(alloc, tok);
            var parts = std.mem.splitScalar(u8, tok, '.');
            var last: []const u8 = "";
            while (parts.next()) |p| last = p;
            tok = last;
            if (tok.len == 0 or (try seen_tok.getOrPut(tok)).found_existing) continue;
        }
        if (user_defined.contains(tok)) continue;
        const strong = codeLike(tok) or called or ticked;
        if (by_name.get(tok)) |idxs| {
            const cnt = idxs.items.len;
            const base: f64 = if (strong) 2.0 else 1.0;
            if ((strong and cnt <= 60) or (!strong and tok.len >= 4 and cnt <= 15 and !isStop(tok))) {
                const w = @max(0.1, base / @as(f64, @floatFromInt(cnt)));
                for (idxs.items) |si| Adder.add(seed, reason, reason_w, si, w, if (strong) "named in issue" else "word matches a symbol name");
                if (strong) try cue_names.append(alloc, tok);
            }
        }
        if (tok.len >= 3 and !isStop(tok)) try words.append(alloc, tok);
        // CamelCase / snake_case parts as extra search words
        if (codeLike(tok)) {
            var ps: usize = 0;
            var pi: usize = 1;
            while (pi <= tok.len) : (pi += 1) {
                const boundary = pi == tok.len or tok[pi] == '_' or (std.ascii.isUpper(tok[pi]) and std.ascii.isLower(tok[pi - 1]));
                if (boundary) {
                    const part = std.mem.trim(u8, tok[ps..pi], "_");
                    if (part.len >= 3 and !isStop(part) and part.len < tok.len) try words.append(alloc, part);
                    ps = pi;
                }
            }
        }
    }

    // Case-folded CamelCase/snake_case symbol-name sub-token matching + multi-word coordination.
    // SQLite FTS5's default `porter unicode61` treats `evalNullCanary` as one indivisible token,
    // so plain-word queries like "null canary" otherwise miss the `name` column and let short
    // helper bodies outrank the actual matching symbol.
    if (words.items.len > 0) {
        var q_words: std.ArrayListUnmanaged([]const u8) = .empty;
        for (words.items) |w| {
            if (w.len < 3 or isStop(w)) continue;
            const lw = try alloc.alloc(u8, w.len);
            for (w, 0..) |ch, k| lw[k] = std.ascii.toLower(ch);
            var dup = false;
            for (q_words.items) |prev| {
                if (std.mem.eql(u8, prev, lw)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try q_words.append(alloc, lw);
        }
        if (q_words.items.len > 0) {
            var by_part = std.StringHashMap(std.ArrayListUnmanaged(u32)).init(alloc);
            var sym_parts: std.ArrayListUnmanaged([]const u8) = .empty;
            for (syms.items, 0..) |sy, k| {
                if (blocked[k] or std.mem.eql(u8, sy.kind, "module")) continue;
                sym_parts.clearRetainingCapacity();
                try appendIdentParts(alloc, sy.name, &sym_parts);
                for (sym_parts.items) |part| {
                    const gp = try by_part.getOrPut(part);
                    if (!gp.found_existing) gp.value_ptr.* = .empty;
                    try gp.value_ptr.append(alloc, @intCast(k));
                }
            }
            const part_hits = try alloc.alloc(u32, n);
            @memset(part_hits, 0);
            for (q_words.items) |qw| {
                if (by_part.get(qw)) |idxs| {
                    const cnt = idxs.items.len;
                    if (cnt == 0 or cnt > 80) continue;
                    const w = 1.0 / @sqrt(@as(f64, @floatFromInt(cnt)));
                    for (idxs.items) |si| {
                        part_hits[si] += 1;
                        Adder.add(seed, reason, reason_w, si, w, "word matches symbol name part");
                    }
                }
            }
            for (part_hits, 0..) |hits, k| {
                if (hits >= 2) {
                    const bonus = 0.8 * @as(f64, @floatFromInt(hits - 1));
                    Adder.add(seed, reason, reason_w, @intCast(k), bonus, "symbol name matches multiple query words");
                }
            }
        }
    }

    // BM25 over names, signatures, docstrings
    if (words.items.len > 0) {
        var q = OutputBuffer{ .alloc = alloc };
        for (words.items, 0..) |w, wi| {
            if (wi > 0) try q.writeAll(" OR ");
            try q.writeAll("\"");
            for (w) |ch| if (ch != '"') try q.writeByte(ch);
            try q.writeAll("\"");
            if (wi >= 60) break;
        }
        if (common.SqlStmt.prepareOpt(db, "SELECT symbol_id FROM code_symbols_fts WHERE code_symbols_fts MATCH ? ORDER BY bm25(code_symbols_fts, 0.0, 10.0, 0.0, 3.0, 4.0, 2.0, 1.0) LIMIT 60;")) |*st_val| {
            var st = st_val.*;
            defer st.deinit();
            st.bindStr(1, q.list.items);
            var rank: usize = 0;
            while (st.stepRow()) : (rank += 1) {
                const si = by_id.get(st.text(0)) orelse continue;
                Adder.add(seed, reason, reason_w, si, 0.8 * (1.0 - @as(f64, @floatFromInt(rank)) / 60.0), "text match (name/signature/docstring)");
            }
        }
    }



    var seed_total: f64 = 0;
    for (seed) |v| seed_total += v;
    if (seed_total == 0) {
        return .{ .no_cues = true, .by_file = by_file, .file_score = std.StringHashMap(f64).init(alloc) };
    }

    // ── Personalised PageRank over strong edges ─────────────────────────────
    var adj = try alloc.alloc(std.ArrayListUnmanaged(u32), n);
    for (adj) |*l| l.* = .empty;
    var adj_w = try alloc.alloc(std.ArrayListUnmanaged(f64), n);
    for (adj_w) |*l| l.* = .empty;
    var callees = try alloc.alloc(std.ArrayListUnmanaged(u32), n);
    for (callees) |*l| l.* = .empty;
    if (common.SqlStmt.prepareOpt(db, "SELECT caller_id, callee_id FROM code_edges WHERE relation IN ('calls', 'references', 'inherits') AND confidence NOT IN ('unique-name', 'unique-method', 'hierarchy', 'override');")) |*st_val| {
        var st = st_val.*;
        defer st.deinit();
        while (st.stepRow()) {
            const u = by_id.get(st.text(0)) orelse continue;
            const v = by_id.get(st.text(1)) orelse continue;
            if (u == v) continue;
            try adj[u].append(alloc, v);
            try adj_w[u].append(alloc, 1.0);
            try adj[v].append(alloc, u);
            try adj_w[v].append(alloc, opts.back_w);
            try callees[u].append(alloc, v);
        }
    }
    if (opts.contain_w > 0) {
        // class <-> its methods / nested defs (id prefix "<file>::<Class>.")
        for (syms.items, 0..) |sy, k| {
            if (!std.mem.eql(u8, sy.kind, "method") and !std.mem.eql(u8, sy.kind, "fn")) continue;
            const dot = std.mem.lastIndexOfScalar(u8, sy.id, '.') orelse continue;
            const dc = std.mem.indexOf(u8, sy.id, "::") orelse continue;
            if (dot < dc) continue;
            const parent = by_id.get(sy.id[0..dot]) orelse continue;
            try adj[parent].append(alloc, @intCast(k));
            try adj_w[parent].append(alloc, opts.contain_w);
            try adj[k].append(alloc, parent);
            try adj_w[k].append(alloc, opts.contain_w * 0.5);
        }
    }
    const wsum = try alloc.alloc(f64, n);
    for (adj_w, 0..) |l, k| {
        var t: f64 = 0;
        for (l.items) |w| t += w;
        wsum[k] = t;
    }
    const p = try alloc.alloc(f64, n);
    for (seed, 0..) |v, k| p[k] = v / seed_total;
    var r = try alloc.dupe(f64, p);
    var nr = try alloc.alloc(f64, n);
    const restart = opts.restart;
    var iter: usize = 0;
    const iters: usize = if (opts.no_graph) 0 else 25;
    while (iter < iters) : (iter += 1) {
        for (p, 0..) |pv, k| nr[k] = restart * pv;
        var dangling: f64 = 0;
        for (r, 0..) |rv, k| {
            if (wsum[k] <= 0) {
                dangling += rv;
                continue;
            }
            const share = (1.0 - restart) * rv / wsum[k];
            for (adj[k].items, adj_w[k].items) |v, w| nr[v] += share * w;
        }
        for (p, 0..) |pv, k| nr[k] += (1.0 - restart) * dangling * pv; // dangling mass returns to seeds
        std.mem.swap([]f64, &r, &nr);
    }

    if (c.getenv("GR0B_LOCATE_DUMP")) |dp| try dumpFeatures(alloc, std.mem.span(dp), syms.items, &by_id, seed, comp, r, callees, adj);

    // ── Rank ────────────────────────────────────────────────────────────────
    // Bugs are fixed inside functions/methods: classes & Zig containers keep a reduced share of their score.
    for (syms.items, 0..) |s, k| {
        if (isContainerKind(s.kind, zig_ast)) r[k] *= 0.5;
        if (opts.hub_beta > 0 and !opts.no_graph) r[k] /= std.math.pow(f64, 1.0 + @as(f64, @floatFromInt(adj[k].items.len)), opts.hub_beta);
    }
    var order: std.ArrayListUnmanaged(u32) = .empty;
    for (syms.items, 0..) |s, k| {
        if (r[k] <= 0) continue;
        if (std.mem.eql(u8, s.kind, "module")) continue;
        if (!opts.include_tests and (std.mem.eql(u8, s.kind, "test") or isTestPath(s.rel_path))) continue;
        try order.append(alloc, @intCast(k));
    }
    const Ctx = struct {
        r: []const f64,
        fn lessThan(ctx: @This(), x: u32, y: u32) bool {
            return ctx.r[x] > ctx.r[y];
        }
    };
    std.mem.sort(u32, order.items, Ctx{ .r = r }, Ctx.lessThan);

    // Files: sum of member scores
    var file_score = std.StringHashMap(f64).init(alloc);
    for (order.items) |k| {
        const g = try file_score.getOrPut(syms.items[k].rel_path);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += r[k];
    }
    var files_sorted: std.ArrayListUnmanaged([]const u8) = .empty;
    {
        var it = file_score.keyIterator();
        while (it.next()) |k| try files_sorted.append(alloc, k.*);
    }
    const FCtx = struct {
        m: *std.StringHashMap(f64),
        fn lessThan(ctx: @This(), x: []const u8, y: []const u8) bool {
            return ctx.m.get(x).? > ctx.m.get(y).?;
        }
    };
    std.mem.sort([]const u8, files_sorted.items, FCtx{ .m = &file_score }, FCtx.lessThan);

    return .{
        .syms = syms.items,
        .by_file = by_file,
        .seed = seed,
        .reason = reason,
        .adj = adj,
        .callees = callees,
        .r = r,
        .order = order.items,
        .file_score = file_score,
        .files_sorted = files_sorted.items,
        .cue_frames = cue_frames.items,
        .cue_names = cue_names.items,
        .cue_paths = cue_paths.items,
    };
}

fn explainWhy(alloc: std.mem.Allocator, ranked: *const RankedLocate, k: u32) ![]const u8 {
    if (ranked.reason[k].len > 0) return ranked.reason[k];
    var best: ?u32 = null;
    for (ranked.adj[k].items) |v| {
        if (ranked.seed[v] > 0 and (best == null or ranked.r[v] > ranked.r[best.?])) best = v;
    }
    if (best) |b| {
        return try std.fmt.allocPrint(alloc, "next to {s}", .{ranked.syms[b].id});
    }
    return "graph neighbourhood of the cues";
}

const CalleesLine = struct {
    label: []const u8 = "",
    list: []const u8 = "",
};

fn formatCalleesInline(alloc: std.mem.Allocator, opts: Options, syms: []const Sym, by_file: *const std.StringHashMap(std.ArrayListUnmanaged(u32)), shown: []const u32, k: u32, calls: []const u32, seed: []const f64, r: []const f64) !CalleesLine {
    const s = syms[k];
    const is_class = isContainerKind(s.kind, c.getenv("GR0B_ZIG_LEGACY") == null);
    var cands: std.ArrayListUnmanaged(u32) = .empty;
    if (is_class) {
        if (by_file.get(s.rel_path)) |idxs| for (idxs.items) |si| {
            const id = syms[si].id;
            if (id.len > s.id.len + 1 and std.mem.startsWith(u8, id, s.id) and id[s.id.len] == '.' and
                std.mem.indexOfScalarPos(u8, id, s.id.len + 1, '.') == null) try cands.append(alloc, si);
        };
    } else try cands.appendSlice(alloc, calls);
    var picked: std.ArrayListUnmanaged(u32) = .empty;
    for (cands.items) |v| {
        if (v == k or blocked_global[v] or std.mem.eql(u8, syms[v].kind, "module")) continue;
        if (opts.callees_seeded and seed[v] <= 0) continue;
        if (r[v] <= 0) continue;
        if (std.mem.indexOfScalar(u32, shown, v) != null) continue;
        if (std.mem.indexOfScalar(u32, picked.items, v) != null) continue;
        try picked.append(alloc, v);
    }
    if (picked.items.len == 0) return .{ .label = "", .list = "" };
    const Ctx = struct {
        r: []const f64,
        fn lessThan(ctx: @This(), x: u32, y: u32) bool {
            return ctx.r[x] > ctx.r[y];
        }
    };
    std.mem.sort(u32, picked.items, Ctx{ .r = r }, Ctx.lessThan);
    var buf = OutputBuffer{ .alloc = alloc };
    for (picked.items[0..@min(opts.callees_k, picked.items.len)], 0..) |v, j| {
        if (j > 0) try buf.writeAll(", ");
        const id = syms[v].id;
        if (std.mem.eql(u8, syms[v].rel_path, s.rel_path)) {
            if (std.mem.indexOf(u8, id, "::")) |dc| try buf.writeAll(id[dc..]) else try buf.writeAll(id);
        } else try buf.writeAll(id);
    }
    return .{
        .label = if (is_class) "methods" else "calls",
        .list = buf.list.items,
    };
}

/// Structured in-memory localization for `gr0b preflight` (top files + top symbol hits).
pub fn queryStructured(alloc: std.mem.Allocator, db: ?*c.sqlite3, repo_path: []const u8, text: []const u8, opts: Options) !StructuredResult {
    const ranked = try rankSymbols(alloc, db, repo_path, text, opts);
    if (ranked.no_symbols) return .{ .no_symbols = true };
    if (ranked.no_cues) return .{ .no_cues = true };

    const top_r = if (ranked.order.len > 0) ranked.r[ranked.order[0]] else 1.0;
    const file_cap = @min(opts.top_files, ranked.files_sorted.len);
    const top_files = try alloc.dupe([]const u8, ranked.files_sorted[0..file_cap]);

    var hits: std.ArrayListUnmanaged(Hit) = .empty;
    const shown = ranked.order[0..@min(opts.top, ranked.order.len)];
    for (shown, 0..) |k, rank| {
        const s = ranked.syms[k];
        const why = try explainWhy(alloc, &ranked, k);
        const cal: CalleesLine = if (rank < opts.callees_of)
            try formatCalleesInline(alloc, opts, ranked.syms, &ranked.by_file, shown, k, ranked.callees[k].items, ranked.seed, ranked.r)
        else
            .{};
        try hits.append(alloc, .{
            .symbol_id = s.id,
            .rel_path = s.rel_path,
            .line_start = s.line_start,
            .line_end = s.line_end,
            .rel_score = ranked.r[k] / top_r,
            .signature = s.signature,
            .why = why,
            .calls_label = cal.label,
            .calls = cal.list,
        });
    }
    return .{
        .top_files = top_files,
        .hits = hits.items,
    };
}

pub fn run(alloc: std.mem.Allocator, db: ?*c.sqlite3, repo_path: []const u8, text: []const u8, opts: Options, out: *OutputBuffer) !void {
    const ranked = try rankSymbols(alloc, db, repo_path, text, opts);
    if (ranked.no_symbols) {
        try out.writeAll("No symbols indexed.\n");
        return;
    }
    if (ranked.no_cues) {
        try out.writeAll("No cues from the issue text matched the repository. Try `gr0b-code query` with other words.\n");
        return;
    }

    // ── Output ──────────────────────────────────────────────────────────────
    const top_r = if (ranked.order.len > 0) ranked.r[ranked.order[0]] else 1.0;
    try out.writeAll("LOCATE — likely locations for the issue (strong edges only)\n");
    if (ranked.cue_frames.len > 0) {
        try out.writeAll("Traceback: ");
        for (ranked.cue_frames, 0..) |cf, k| {
            if (k > 0) try out.writeAll(" -> ");
            try out.writeAll(cf);
        }
        try out.writeAll("\n");
    }
    if (ranked.cue_names.len > 0) {
        try out.writeAll("Names matched: ");
        for (ranked.cue_names, 0..) |cn, k| {
            if (k >= 20) break;
            if (k > 0) try out.writeAll(", ");
            try out.writeAll(cn);
        }
        try out.writeAll("\n");
    }
    if (ranked.cue_paths.len > 0) {
        try out.writeAll("Files named: ");
        for (ranked.cue_paths, 0..) |cp, k| {
            if (k > 0) try out.writeAll(", ");
            try out.writeAll(cp);
        }
        try out.writeAll("\n");
    }
    try out.writeAll("\nTop files:\n");
    for (ranked.files_sorted, 0..) |fp, k| {
        if (k >= opts.top_files) break;
        try out.print("  {d}. {s}  ({d:.2})\n", .{ k + 1, fp, ranked.file_score.get(fp).? / top_r });
    }
    try out.writeAll("\nTop symbols (score relative to #1):\n");
    const shown = ranked.order[0..@min(opts.top, ranked.order.len)];
    for (shown, 0..) |k, rank| {
        const s = ranked.syms[k];
        const why = try explainWhy(alloc, &ranked, k);
        try out.print("  {d}. {s}  [{s}:{d}-{d}] {d:.2}\n     {s}\n     why: {s}\n", .{ rank + 1, s.id, s.rel_path, s.line_start, s.line_end, ranked.r[k] / top_r, s.signature, why });
        if (rank < opts.callees_of) {
            const cal = try formatCalleesInline(alloc, opts, ranked.syms, &ranked.by_file, shown, k, ranked.callees[k].items, ranked.seed, ranked.r);
            if (cal.list.len > 0) {
                try out.print("     {s}: {s}\n", .{ cal.label, cal.list });
            }
        }
        if (opts.show_code and rank < 3) {
            const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo_path, s.rel_path });
            if (common.readFileMax(alloc, full, 8 * 1024 * 1024) catch null) |src| {
                var lines = std.mem.splitScalar(u8, src, '\n');
                var ln: i64 = 1;
                const stop = @min(s.line_end, s.line_start + 39);
                while (lines.next()) |l| : (ln += 1) {
                    if (ln < s.line_start) continue;
                    if (ln > stop) break;
                    try out.print("     {d:>5}| {s}\n", .{ ln, l });
                }
                if (s.line_end > stop) try out.print("     ... ({d} more lines)\n", .{s.line_end - stop});
            }
        }
    }
    if (ranked.order.len == 0) try out.writeAll("  (nothing outside tests matched)\n");
}

/// Tuning aid: one JSON line per candidate (seeded, or in the top 300 after PageRank) with the
/// raw signals, so reranking ideas can be tried offline against gold locations.
fn dumpFeatures(alloc: std.mem.Allocator, path: []const u8, syms: []const Sym, by_id: *const std.StringHashMap(u32), seed: []const f64, comp: []const [n_cue]f64, r: []const f64, callees: []const std.ArrayListUnmanaged(u32), adj: []const std.ArrayListUnmanaged(u32)) !void {
    const n = syms.len;
    const keep = try alloc.alloc(bool, n);
    for (seed, 0..) |v, k| keep[k] = v > 0;
    {
        var idx = try alloc.alloc(u32, n);
        for (idx, 0..) |*x, k| x.* = @intCast(k);
        const Ctx = struct {
            r: []const f64,
            fn lessThan(ctx: @This(), x: u32, y: u32) bool {
                return ctx.r[x] > ctx.r[y];
            }
        };
        std.mem.sort(u32, idx, Ctx{ .r = r }, Ctx.lessThan);
        for (idx[0..@min(300, n)]) |k| keep[k] = true;
    }
    const n_callers = try alloc.alloc(u32, n);
    const seeded_callers = try alloc.alloc(u32, n);
    const max_caller_seed = try alloc.alloc(f64, n);
    @memset(n_callers, 0);
    @memset(seeded_callers, 0);
    @memset(max_caller_seed, 0);
    for (callees, 0..) |l, u| for (l.items) |v| {
        n_callers[v] += 1;
        if (seed[u] > 0) seeded_callers[v] += 1;
        max_caller_seed[v] = @max(max_caller_seed[v], seed[u]);
    };
    // "Named" mass: cues that point at one symbol (frame, qualified name, code-like name).
    const named = try alloc.alloc(f64, n);
    for (comp, 0..) |cc, k| named[k] = cc[0] + cc[1] + cc[2];
    const named_caller1 = try alloc.alloc(f64, n);
    const named_caller2 = try alloc.alloc(f64, n);
    @memset(named_caller1, 0);
    @memset(named_caller2, 0);
    for (callees, 0..) |l, u| for (l.items) |v| {
        named_caller1[v] = @max(named_caller1[v], named[u]);
    };
    for (callees, 0..) |l, u| for (l.items) |v| {
        named_caller2[v] = @max(named_caller2[v], named_caller1[u]);
    };
    var out = OutputBuffer{ .alloc = alloc };
    for (syms, 0..) |s, k| {
        var named_parent: f64 = 0;
        if (std.mem.lastIndexOfScalar(u8, s.id, '.')) |dot| {
            if (std.mem.indexOf(u8, s.id, "::")) |dc| if (dot > dc) {
                if (by_id.get(s.id[0..dot])) |par| named_parent = named[par];
            };
        }
        if (!(keep[k] or named_caller1[k] > 0 or named_parent > 0) or std.mem.eql(u8, s.kind, "module") or blocked_global[k]) continue;
        var seeded_callees: u32 = 0;
        var max_callee_seed: f64 = 0;
        for (callees[k].items) |v| {
            if (seed[v] > 0) seeded_callees += 1;
            max_callee_seed = @max(max_callee_seed, seed[v]);
        }
        try out.print("{{\"id\":\"{s}\",\"file\":\"{s}\",\"kind\":\"{s}\",\"span\":{d},\"seed\":{e},\"c\":[{e},{e},{e},{e},{e},{e}],\"pr\":{e},\"n_callees\":{d},\"n_callers\":{d},\"n_adj\":{d},\"seeded_callees\":{d},\"seeded_callers\":{d},\"max_callee_seed\":{e},\"max_caller_seed\":{e},\"named_caller1\":{e},\"named_caller2\":{e},\"named_parent\":{e}}}\n", .{
            s.id,             s.rel_path,        s.kind,               s.line_end - s.line_start, seed[k],
            comp[k][0],       comp[k][1],        comp[k][2],           comp[k][3],                comp[k][4],
            comp[k][5],       r[k],              callees[k].items.len, n_callers[k],              adj[k].items.len,
            seeded_callees,   seeded_callers[k], max_callee_seed,      max_caller_seed[k],        named_caller1[k],
            named_caller2[k], named_parent,
        });
    }
    try common.writeFile(alloc, path, out.list.items);
}


test "locate: traceback frames carry the printed source line; code-like tokens" {
    const a = std.testing.allocator;
    const text =
        \\Traceback (most recent call last):
        \\  File "/x/site-packages/pkg/mod.py", line 12, in run
        \\    value = helper(x)
        \\  File "/x/site-packages/pkg/util.py", line 3, in helper
        \\    raise ValueError
        \\ValueError
    ;
    var frames = try parseFrames(a, text);
    defer frames.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), frames.items.len);
    try std.testing.expectEqualStrings("run", frames.items[0].func);
    try std.testing.expectEqual(@as(i64, 12), frames.items[0].line);
    try std.testing.expectEqualStrings("value = helper(x)", frames.items[0].code);
    const files = [_][]const u8{ "pkg/mod.py", "pkg/util.py", "other/mod.py" };
    try std.testing.expectEqualStrings("pkg/mod.py", matchRepoFile(&files, frames.items[0].path).?);
    try std.testing.expect(codeLike("args_cnc"));
    try std.testing.expect(codeLike("TensorProduct"));
    try std.testing.expect(!codeLike("tensor"));
}

test "locate: CamelCase symbol name sub-tokens outrank short body-only BM25 matches" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);

    try common.execSql(db,
        \\CREATE TABLE code_symbols (
        \\  symbol_id TEXT PRIMARY KEY, name TEXT, kind TEXT, rel_path TEXT,
        \\  line_start INTEGER, line_end INTEGER, signature TEXT
        \\);
        \\CREATE VIRTUAL TABLE code_symbols_fts USING fts5(
        \\  symbol_id, name, kind, rel_path, signature, docstring, body,
        \\  tokenize = 'porter unicode61'
        \\);
        \\CREATE TABLE code_edges (
        \\  caller_id TEXT, callee_id TEXT, relation TEXT, confidence TEXT
        \\);
        \\INSERT INTO code_symbols VALUES
        \\  ('helper.py::show', 'show', 'fn', 'helper.py', 1, 5, 'def show(tag, r):'),
        \\  ('src/heartbeat.zig::evalNullCanary', 'evalNullCanary', 'fn', 'src/heartbeat.zig', 10, 40, 'pub fn evalNullCanary(n: NullInput) void'),
        \\  ('src/silicon.zig::isOutBufCanaryClean', 'isOutBufCanaryClean', 'fn', 'src/silicon.zig', 50, 70, 'fn isOutBufCanaryClean(buf: []u8) bool');
        \\INSERT INTO code_symbols_fts VALUES
        \\  ('helper.py::show', 'show', 'fn', 'helper.py', 'def show(tag, r):', '', 'print("null canary:", r)'),
        \\  ('src/heartbeat.zig::evalNullCanary', 'evalNullCanary', 'fn', 'src/heartbeat.zig', 'pub fn evalNullCanary(n: NullInput) void', '', 'return ok;'),
        \\  ('src/silicon.zig::isOutBufCanaryClean', 'isOutBufCanaryClean', 'fn', 'src/silicon.zig', 'fn isOutBufCanaryClean(buf: []u8) bool', '', 'const canary = buf[0]; return canary == 0;');
    );

    var out = OutputBuffer{ .alloc = a };
    try run(a, db, ".", "null canary", .{}, &out);
    const txt = out.list.items;
    const pos_eval = std.mem.indexOf(u8, txt, "1. src/heartbeat.zig::evalNullCanary");
    const pos_clean = std.mem.indexOf(u8, txt, "src/silicon.zig::isOutBufCanaryClean");
    const pos_show = std.mem.indexOf(u8, txt, "helper.py::show");
    try std.testing.expect(pos_eval != null);
    try std.testing.expect(pos_clean != null);
    try std.testing.expect(pos_show != null);
    try std.testing.expect(pos_eval.? < pos_clean.?);
    try std.testing.expect(pos_clean.? < pos_show.?);
}

test "locate: Zig panic/compiler frames, .zig file cues, and dotted module paths" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();

    const trace =
        \\/Users/dev/gr0b/src/locate.zig:214:18: 0x104a1b2c in rankSymbols (gr0b)
        \\    const r = try alloc.dupe(f64, p);
    ;
    var frames = try parseFrames(a, trace);
    defer frames.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), frames.items.len);
    try std.testing.expectEqualStrings("/Users/dev/gr0b/src/locate.zig", frames.items[0].path);
    try std.testing.expectEqual(@as(i64, 214), frames.items[0].line);
    try std.testing.expectEqualStrings("rankSymbols", frames.items[0].func);
    try std.testing.expectEqualStrings("const r = try alloc.dupe(f64, p);", frames.items[0].code);

    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);

    try common.execSql(db,
        \\CREATE TABLE code_symbols (
        \\  symbol_id TEXT PRIMARY KEY, name TEXT, kind TEXT, rel_path TEXT,
        \\  line_start INTEGER, line_end INTEGER, signature TEXT
        \\);
        \\CREATE VIRTUAL TABLE code_symbols_fts USING fts5(
        \\  symbol_id, name, kind, rel_path, signature, docstring, body,
        \\  tokenize = 'porter unicode61'
        \\);
        \\CREATE TABLE code_edges (
        \\  caller_id TEXT, callee_id TEXT, relation TEXT, confidence TEXT
        \\);
        \\INSERT INTO code_symbols VALUES
        \\  ('src/common.zig::OutputBuffer', 'OutputBuffer', 'struct', 'src/common.zig', 160, 190, 'pub const OutputBuffer = struct'),
        \\  ('src/common.zig::OutputBuffer.print', 'print', 'method', 'src/common.zig', 179, 183, 'pub fn print(self: *OutputBuffer, comptime fmt: []const u8, args: anytype) !void'),
        \\  ('src/other.zig::noop', 'noop', 'fn', 'src/other.zig', 1, 4, 'pub fn noop() void');
        \\INSERT INTO code_symbols_fts VALUES
        \\  ('src/common.zig::OutputBuffer', 'OutputBuffer', 'struct', 'src/common.zig', 'pub const OutputBuffer = struct', '', ''),
        \\  ('src/common.zig::OutputBuffer.print', 'print', 'method', 'src/common.zig', 'pub fn print(self: *OutputBuffer, comptime fmt: []const u8, args: anytype) !void', '', ''),
        \\  ('src/other.zig::noop', 'noop', 'fn', 'src/other.zig', 'pub fn noop() void', '', '');
    );

    var out = OutputBuffer{ .alloc = a };
    try run(a, db, ".", "bug in common.OutputBuffer.print inside src/common.zig", .{}, &out);
    const txt = out.list.items;
    try std.testing.expect(std.mem.indexOf(u8, txt, "Files named: src/common.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, txt, "1. src/common.zig::OutputBuffer.print") != null);
}
