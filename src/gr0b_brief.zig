//! gr0b_brief.zig — one-screen "state of the brain" for agents and the operator.
//! Bare-metal Zig 0.17.0 implementation with 100% parity with gr0b_brief.py.

const std = @import("std");
const common = @import("common.zig");
const config = @import("config.zig");
const cStr = common.cStr;
const readFileMax = common.readFileMax;
const getEnvHome = common.getEnvHome;

const c = common.c;
pub const OutputBuffer = common.OutputBuffer;
const writeFile = common.writeFile;

pub fn urlUnquote(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try alloc.alloc(u8, s.len);
    var i: usize = 0;
    var o: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const h1 = std.fmt.charToDigit(s[i + 1], 16) catch null;
            const h2 = std.fmt.charToDigit(s[i + 2], 16) catch null;
            if (h1 != null and h2 != null) {
                out[o] = @as(u8, @intCast((h1.? << 4) | h2.?));
                o += 1;
                i += 3;
                continue;
            }
        }
        out[o] = s[i];
        o += 1;
        i += 1;
    }
    const res = try alloc.dupe(u8, out[0..o]);
    alloc.free(out);
    return res;
}

// ── Classification Constants & Externalized Config ───────────────────────────

pub const HOUSEKEEPING = "housekeeping (disk/archives)";

const IGNORE_PREFIXES = [_][]const u8{
    ".gr0b/session-logs",
    ".gr0b/index.md",
    ".gemini",
    ".codex",
    ".claude",
    ".local",
    ".cache",
    "Library",
    "Downloads",
};

pub fn isContainerStamp(cfg: *const config.Gr0bConfig, stamp: []const u8) bool {
    return stamp.len > 0 and (common.inStrListIgnoreCase(&.{ "gemini", "claude", "codex" }, stamp) or common.inStrListIgnoreCase(cfg.containers, stamp));
}

pub fn projectOf(alloc: std.mem.Allocator, raw_rel: []const u8) !?[]const u8 {
    return projectOfWithConfig(alloc, config.load(null), raw_rel);
}

pub fn projectOfWithConfig(alloc: std.mem.Allocator, cfg: *const config.Gr0bConfig, raw_rel: []const u8) !?[]const u8 {
    const unquoted = try urlUnquote(alloc, raw_rel);
    defer alloc.free(unquoted);

    const rel = std.mem.trimEnd(u8, unquoted, ".,;:");

    for (IGNORE_PREFIXES) |ign| {
        if (std.mem.startsWith(u8, rel, ign)) return null;
    }

    // Check configured full-prefix aliases before stripping containers
    for (cfg.project_aliases) |al| {
        if (std.mem.startsWith(u8, rel, al.prefix) and
            (rel.len == al.prefix.len or rel[al.prefix.len] == '/' or std.mem.endsWith(u8, al.prefix, "/")))
        {
            return try alloc.dupe(u8, al.project);
        }
    }

    var seg_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer seg_list.deinit(alloc);

    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |s| {
        if (s.len > 0) try seg_list.append(alloc, s);
    }

    var segs = seg_list.items;
    while (segs.len > 0) {
        const cand_joined = try std.mem.join(alloc, "/", segs);
        defer alloc.free(cand_joined);
        for (cfg.project_aliases) |al| {
            if (std.mem.startsWith(u8, cand_joined, al.prefix) and
                (cand_joined.len == al.prefix.len or cand_joined[al.prefix.len] == '/' or std.mem.endsWith(u8, al.prefix, "/")))
            {
                return try alloc.dupe(u8, al.project);
            }
        }

        var is_container = false;
        for (cfg.containers) |cont| {
            if (std.mem.eql(u8, segs[0], cont)) {
                is_container = true;
                break;
            }
        }
        if (is_container) {
            segs = segs[1..];
        } else {
            break;
        }
    }

    if (segs.len == 0) return null;

    const head = std.mem.trimEnd(u8, segs[0], ".,;:");
    if (common.inStrList(cfg.housekeeping_dirs, head)) return try alloc.dupe(u8, HOUSEKEEPING);
    if (std.mem.startsWith(u8, head, ".gr0b")) return try alloc.dupe(u8, "gr0b");
    if (std.mem.startsWith(u8, head, ".")) return null;
    if (std.mem.indexOfScalar(u8, head[1..], '.') != null and segs.len == 1) return null;

    var final_head = head;
    for ([_][]const u8{ "-testing", "_testing", "-worktrees", "_worktrees", "-worktree", "_worktree" }) |sfx| {
        if (std.mem.endsWith(u8, final_head, sfx)) {
            final_head = final_head[0 .. final_head.len - sfx.len];
            break;
        }
    }
    return try alloc.dupe(u8, final_head);
}

// ── Text Parsing & Bullets ───────────────────────────────────────────────────

fn isJunk(s: []const u8) bool {
    const junk_patterns = [_][]const u8{
        "stand ready",         "standing ready",        "await user",         "awaiting user",         "await the user",    "awaiting the user",
        "await operator",      "awaiting operator",     "await the operator", "awaiting the operator", "await next",        "awaiting next",
        "await instructions",  "awaiting instructions", "await further",      "awaiting further",      "assist user",       "assist the user",
        "assist operator",     "assist the operator",   "ready for next",     "ready for the next",    "ready to next",     "fully satisfied",
        "no further action",   "no further work",       "no further changes", "session complete",      "session concluded", "session ended",
        "session is complete", "session is concluded",  "session is ended",   "next request",          "anything else",     "happy to help",
        "happy to assist",     "mission accomplished",  "let the user open",  "user can now open",     "user can now see",  "user can now enjoy",
    };
    var lower_buf: [256]u8 = undefined;
    const lower = std.ascii.lowerString(lower_buf[0..@min(s.len, lower_buf.len)], s[0..@min(s.len, lower_buf.len)]);
    for (junk_patterns) |pat| if (std.mem.indexOf(u8, lower, pat) != null) return true;
    for (config.load(null).junk_phrases) |jp| if (jp.len > 0 and std.ascii.findIgnoreCasePos(s, 0, jp) != null) return true;
    return std.mem.indexOf(u8, lower, "state") != null and
        (std.mem.indexOf(u8, lower, "optimal") != null or std.mem.indexOf(u8, lower, "peak") != null);
}

pub fn isLiveThread(t: []const u8) bool {
    var s = std.mem.trim(u8, t, " \t\r\n");
    if (std.mem.startsWith(u8, s, "(")) {
        s = std.mem.trimStart(u8, s[1..], " \t");
    }
    // Check ✅ (UTF-8 0xE2, 0x9C, 0x85)
    if (std.mem.startsWith(u8, s, "\xe2\x9c\x85")) return false;

    var lower_buf: [32]u8 = undefined;
    const l_len = @min(s.len, lower_buf.len);
    for (s[0..l_len], 0..) |c_ch, i| lower_buf[i] = std.ascii.toLower(c_ch);
    const lower = lower_buf[0..l_len];

    const inactive_prefixes = [_][]const u8{ "resolved", "done", "closed", "none", "fixed" };
    for (inactive_prefixes) |pfx| {
        if (std.mem.startsWith(u8, lower, pfx)) {
            if (lower.len == pfx.len or std.mem.findScalar(u8, " .,):", lower[pfx.len]) != null) {
                return false;
            }
        }
    }
    return true;
}

test "finished items are not live threads" {
    try std.testing.expect(!isLiveThread("Done: all eval runners ported (32f9bee)"));
    try std.testing.expect(!isLiveThread("Fixed in d9e726c: --help acted"));
    try std.testing.expect(!isLiveThread("Fixed: ghost SCAR-012 row"));
    try std.testing.expect(!isLiveThread("Resolved, see DR-211"));
    try std.testing.expect(isLiveThread("Fix the indexer's memory use"));
    try std.testing.expect(isLiveThread("Ship the parser upgrade to alpha"));
}

pub fn extractBullets(alloc: std.mem.Allocator, lines: []const []const u8) !std.ArrayListUnmanaged([]const u8) {
    var res: std.ArrayListUnmanaged([]const u8) = .empty;
    for (lines) |line| {
        const stripped = std.mem.trim(u8, line, " \t\r\n");
        if (stripped.len == 0 or std.mem.startsWith(u8, stripped, "```") or std.mem.startsWith(u8, stripped, "#")) {
            continue;
        }

        var clean = stripped;
        // Strip numbered list: "1. ", "12. "
        var num_idx: usize = 0;
        while (num_idx < clean.len and clean[num_idx] >= '0' and clean[num_idx] <= '9') : (num_idx += 1) {}
        if (num_idx > 0 and num_idx + 1 < clean.len and clean[num_idx] == '.' and clean[num_idx + 1] == ' ') {
            clean = std.mem.trimStart(u8, clean[num_idx + 2 ..], " \t");
        } else if (std.mem.startsWith(u8, clean, "- ") or std.mem.startsWith(u8, clean, "* ")) {
            clean = std.mem.trimStart(u8, clean[2..], " \t");
        } else if (std.mem.startsWith(u8, clean, "• ")) {
            clean = std.mem.trimStart(u8, clean[3..], " \t");
        }

        clean = std.mem.trim(u8, clean, " \t\r\n");
        if (clean.len > 4 and !isJunk(clean)) {
            try res.append(alloc, try alloc.dupe(u8, clean));
        }
    }
    return res;
}

pub fn clip(alloc: std.mem.Allocator, s: []const u8, n: usize) ![]const u8 {
    return common.collapseClip(alloc, s, n, " …");
}

// ── Date & Session Parsing ───────────────────────────────────────────────────

pub const ParsedDate = struct {
    ts: isize,
    year: u32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
};

pub fn parseDateFromStem(stem: []const u8) ?ParsedDate {
    // Look for YYYY-MM-DD[_\sT]HH[-:]MM
    var i: usize = 0;
    while (i + 10 <= stem.len) : (i += 1) {
        if (stem[i] >= '0' and stem[i] <= '9' and
            stem[i + 1] >= '0' and stem[i + 1] <= '9' and
            stem[i + 2] >= '0' and stem[i + 2] <= '9' and
            stem[i + 3] >= '0' and stem[i + 3] <= '9' and
            stem[i + 4] == '-' and
            stem[i + 5] >= '0' and stem[i + 5] <= '9' and
            stem[i + 6] >= '0' and stem[i + 6] <= '9' and
            stem[i + 7] == '-' and
            stem[i + 8] >= '0' and stem[i + 8] <= '9' and
            stem[i + 9] >= '0' and stem[i + 9] <= '9')
        {
            const y = std.fmt.parseInt(u32, stem[i .. i + 4], 10) catch return null;
            const m = std.fmt.parseInt(u32, stem[i + 5 .. i + 7], 10) catch return null;
            const d = std.fmt.parseInt(u32, stem[i + 8 .. i + 10], 10) catch return null;
            var hr: u32 = 0;
            var min: u32 = 0;

            if (i + 16 <= stem.len) {
                const sep = stem[i + 10];
                if (sep == '_' or sep == ' ' or sep == 'T') {
                    const sep2 = stem[i + 13];
                    if (sep2 == '-' or sep2 == ':') {
                        hr = std.fmt.parseInt(u32, stem[i + 11 .. i + 13], 10) catch 0;
                        min = std.fmt.parseInt(u32, stem[i + 14 .. i + 16], 10) catch 0;
                    }
                }
            }

            var t: c.tm = .{
                .tm_year = @as(c_int, @intCast(y)) - 1900,
                .tm_mon = @as(c_int, @intCast(m)) - 1,
                .tm_mday = @as(c_int, @intCast(d)),
                .tm_hour = @as(c_int, @intCast(hr)),
                .tm_min = @as(c_int, @intCast(min)),
            };
            const epoch = c.timegm(&t);
            return .{
                .ts = epoch,
                .year = y,
                .month = m,
                .day = d,
                .hour = hr,
                .minute = min,
            };
        }
    }
    return null;
}

pub const SessionRecord = struct {
    path: []const u8,
    stem: []const u8,
    agent: []const u8,
    date: ParsedDate,
    worked_on: std.ArrayListUnmanaged([]const u8),
    threads: std.ArrayListUnmanaged([]const u8),
    project: []const u8 = "unfiled",
    filed_by_keyword: bool = false,
};

pub fn parseSession(alloc: std.mem.Allocator, path: []const u8, agent: []const u8) !?SessionRecord {
    const content = (try readFileMax(alloc, path, 1024 * 1024)) orelse return null;
    defer alloc.free(content);

    const base_name = std.fs.path.basename(path);
    const stem = if (std.mem.endsWith(u8, base_name, ".md"))
        base_name[0 .. base_name.len - 3]
    else
        base_name;

    const date = parseDateFromStem(stem) orelse return null;

    var worked_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer worked_lines.deinit(alloc);
    var thread_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer thread_lines.deinit(alloc);

    const Section = enum { none, worked_on, threads, other };
    var cur_sec: Section = .none;

    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "## ")) {
            var lower_head: [64]u8 = undefined;
            const h_len = @min(trimmed.len, lower_head.len);
            for (trimmed[0..h_len], 0..) |c_ch, i| lower_head[i] = std.ascii.toLower(c_ch);
            const lh = lower_head[0..h_len];

            if (std.mem.indexOf(u8, lh, "what was worked on") != null) {
                cur_sec = .worked_on;
            } else if (std.mem.indexOf(u8, lh, "open threads") != null or std.mem.indexOf(u8, lh, "next steps") != null) {
                cur_sec = .threads;
            } else {
                cur_sec = .other;
            }
            continue;
        }

        switch (cur_sec) {
            .worked_on => try worked_lines.append(alloc, trimmed),
            .threads => try thread_lines.append(alloc, trimmed),
            else => {},
        }
    }

    const worked_bullets = try extractBullets(alloc, worked_lines.items);
    var raw_thread_bullets = try extractBullets(alloc, thread_lines.items);
    var live_threads: std.ArrayListUnmanaged([]const u8) = .empty;
    for (raw_thread_bullets.items) |t| {
        if (isLiveThread(t)) {
            try live_threads.append(alloc, t);
        } else {
            alloc.free(t);
        }
    }
    raw_thread_bullets.deinit(alloc);

    // Classify Project from Content
    const proj_info = try classifySessionProject(alloc, content);

    return SessionRecord{
        .path = try alloc.dupe(u8, path),
        .stem = try alloc.dupe(u8, stem),
        .agent = try alloc.dupe(u8, agent),
        .date = date,
        .worked_on = worked_bullets,
        .threads = live_threads,
        .project = proj_info.project,
        .filed_by_keyword = proj_info.by_keyword,
    };
}

pub const ClassifiedProject = struct { project: []const u8, by_keyword: bool };

pub fn classifySessionProject(alloc: std.mem.Allocator, text: []const u8) !ClassifiedProject {
    return classifySessionProjectWithConfig(alloc, config.load(null), text);
}

pub fn classifySessionProjectWithConfig(alloc: std.mem.Allocator, cfg: *const config.Gr0bConfig, text: []const u8) !ClassifiedProject {
    // 1. Path votes
    var vote_keys: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (vote_keys.items) |k| alloc.free(k);
        vote_keys.deinit(alloc);
    }
    var vote_counts: std.ArrayListUnmanaged(u32) = .empty;
    defer vote_counts.deinit(alloc);

    var i: usize = 0;
    while (i < text.len) {
        var start_rel: ?usize = null;
        if (std.mem.startsWith(u8, text[i..], "/Users/")) {
            var slash_idx = i + "/Users/".len;
            while (slash_idx < text.len and text[slash_idx] != '/' and text[slash_idx] != ' ' and text[slash_idx] != '\n') : (slash_idx += 1) {}
            if (slash_idx < text.len and text[slash_idx] == '/') {
                start_rel = slash_idx + 1;
            }
        } else if (std.mem.startsWith(u8, text[i..], "/home/")) {
            var slash_idx = i + "/home/".len;
            while (slash_idx < text.len and text[slash_idx] != '/' and text[slash_idx] != ' ' and text[slash_idx] != '\n') : (slash_idx += 1) {}
            if (slash_idx < text.len and text[slash_idx] == '/') {
                start_rel = slash_idx + 1;
            }
        } else if (std.mem.startsWith(u8, text[i..], "~/")) {
            start_rel = i + 2;
        }

        if (start_rel) |sr| {
            var end_rel = sr;
            while (end_rel < text.len) : (end_rel += 1) {
                const ch = text[end_rel];
                if (ch == ' ') {
                    const rem = text[end_rel..];
                    if (std.mem.startsWith(u8, rem, " lab/") or std.mem.startsWith(u8, rem, " archives/")) {
                        continue;
                    }
                    break;
                }
                if (ch == '\t' or ch == '\r' or ch == '\n' or ch == '`' or ch == '\'' or ch == '"' or ch == ')' or ch == ']') {
                    break;
                }
            }
            if (end_rel > sr) {
                const cand = text[sr..end_rel];
                if (try projectOfWithConfig(alloc, cfg, cand)) |p| {
                    defer alloc.free(p);
                    var found = false;
                    for (vote_keys.items, 0..) |k, idx| {
                        if (std.mem.eql(u8, k, p)) {
                            vote_counts.items[idx] += 1;
                            found = true;
                            break;
                        }
                    }
                    if (!found) {
                        try vote_keys.append(alloc, try alloc.dupe(u8, p));
                        try vote_counts.append(alloc, 1);
                    }
                }
            }
            i = end_rel;
        } else {
            i += 1;
        }
    }

    if (vote_keys.items.len > 0) {
        var max_v: u32 = 0;
        var best_proj = vote_keys.items[0];
        for (vote_keys.items, 0..) |k, idx| {
            if (vote_counts.items[idx] > max_v) {
                max_v = vote_counts.items[idx];
                best_proj = k;
            }
        }
        return .{ .project = try alloc.dupe(u8, best_proj), .by_keyword = false };
    }

    // 2. Keyword fallback from externalized `config.json` + built-in `gr0b` / `housekeeping`
    const builtin_kw = [_]config.KeywordRule{
        .{ .project = "gr0b", .terms = &.{"gr0b"} },
        .{ .project = HOUSEKEEPING, .terms = &.{ "disk audit", "disk space", "disk inventory", "free space" } },
    };

    var text_lower = try alloc.alloc(u8, text.len);
    defer alloc.free(text_lower);
    for (text, 0..) |c_ch, idx| text_lower[idx] = std.ascii.toLower(c_ch);

    var best_kw_cnt: usize = 0;
    var best_kw_proj: ?[]const u8 = null;

    const Helper = struct {
        fn scoreRule(t_low: []const u8, rule: config.KeywordRule, best_cnt: *usize, best_proj: *?[]const u8) void {
            var total_hits: usize = 0;
            for (rule.terms) |raw_term| {
                if (raw_term.len == 0) continue;
                var term_buf: [128]u8 = undefined;
                const tlen = @min(raw_term.len, term_buf.len);
                for (0..tlen) |ti| term_buf[ti] = std.ascii.toLower(raw_term[ti]);
                const term = term_buf[0..tlen];
                var search_pos: usize = 0;
                while (search_pos < t_low.len) {
                    if (std.mem.indexOf(u8, t_low[search_pos..], term)) |hit| {
                        total_hits += 1;
                        search_pos += hit + term.len;
                    } else break;
                }
            }
            if (total_hits > best_cnt.*) {
                best_cnt.* = total_hits;
                best_proj.* = rule.project;
            }
        }
    };

    for (cfg.project_keywords) |rule| Helper.scoreRule(text_lower, rule, &best_kw_cnt, &best_kw_proj);
    for (builtin_kw) |rule| Helper.scoreRule(text_lower, rule, &best_kw_cnt, &best_kw_proj);

    if (best_kw_proj) |bkp| {
        return .{ .project = try alloc.dupe(u8, bkp), .by_keyword = true };
    }

    // 3. Explicit `# Session — YYYY-MM-DD HH:MM (<project>)` heading written by `gr0b log init` / `gr0b close`
    if (std.mem.startsWith(u8, text, "# Session")) {
        const first_eol = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
        const head_line = std.mem.trimEnd(u8, text[0..first_eol], " \t\r");
        if (std.mem.endsWith(u8, head_line, ")")) {
            if (std.mem.lastIndexOfScalar(u8, head_line, '(')) |lp| {
                const ptag = std.mem.trim(u8, head_line[lp + 1 .. head_line.len - 1], " \t");
                if (ptag.len > 0 and !std.ascii.eqlIgnoreCase(ptag, "unfiled")) {
                    return .{ .project = try alloc.dupe(u8, ptag), .by_keyword = false };
                }
            }
        }
    }

    return .{ .project = try alloc.dupe(u8, "unfiled"), .by_keyword = false };
}

/// Extracts a canonical project name from an `integrity/open.md` `## <Header>` string
/// (parenthesized repo path first, else header prefix before `" — "`). Returns `""` when global/unknown.
pub fn projectFromOpenHeader(alloc: std.mem.Allocator, header: []const u8) ![]const u8 {
    return projectFromOpenHeaderWithConfig(alloc, config.load(null), header);
}

pub fn projectFromOpenHeaderWithConfig(alloc: std.mem.Allocator, cfg: *const config.Gr0bConfig, header: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, header, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "open.md")) return try alloc.dupe(u8, "");
    if ((std.mem.endsWith(u8, trimmed, ".md") or std.mem.endsWith(u8, trimmed, ".MD")) and
        std.mem.indexOf(u8, trimmed, " — ") == null and
        std.mem.indexOfScalar(u8, trimmed, '(') == null)
    {
        return try alloc.dupe(u8, "");
    }

    // 1. Parenthesized slash path `(org/group/repo)`
    var p_idx: usize = 0;
    while (std.mem.indexOfScalarPos(u8, trimmed, p_idx, '(')) |open_p| : (p_idx = open_p + 1) {
        const close_p = std.mem.indexOfScalarPos(u8, trimmed, open_p + 1, ')') orelse break;
        const inner = std.mem.trim(u8, trimmed[open_p + 1 .. close_p], " \t");
        if (std.mem.indexOfScalar(u8, inner, '/') != null) {
            if (try projectOfWithConfig(alloc, cfg, inner)) |proj| {
                if (!std.mem.eql(u8, proj, HOUSEKEEPING) and !std.ascii.eqlIgnoreCase(proj, "unfiled")) {
                    return proj;
                }
                alloc.free(proj);
            }
        }
    }

    // 2. Prefix before `" — "` (or `" - "`)
    const sep = std.mem.indexOf(u8, trimmed, " — ") orelse std.mem.indexOf(u8, trimmed, " - ") orelse trimmed.len;
    const lead = std.mem.trim(u8, trimmed[0..sep], " \t`");
    if (lead.len == 0 or
        std.ascii.eqlIgnoreCase(lead, "general") or
        std.ascii.eqlIgnoreCase(lead, "all") or
        std.ascii.eqlIgnoreCase(lead, "global") or
        std.ascii.eqlIgnoreCase(lead, "open") or
        std.ascii.eqlIgnoreCase(lead, "unfiled"))
    {
        return try alloc.dupe(u8, "");
    }
    if (cfg.isKnownProject(lead)) |kp| return try alloc.dupe(u8, kp);
    if (std.mem.indexOfScalar(u8, lead, '/') != null) {
        if (try projectOfWithConfig(alloc, cfg, lead)) |proj| {
            if (!std.mem.eql(u8, proj, HOUSEKEEPING) and !std.ascii.eqlIgnoreCase(proj, "unfiled")) return proj;
            alloc.free(proj);
        }
    }
    // Single-token project header (e.g. `## my-service — Scars`)
    if (std.mem.indexOfScalar(u8, lead, ' ') == null and lead.len >= 2 and lead.len <= 40) {
        return try alloc.dupe(u8, lead);
    }
    return try alloc.dupe(u8, "");
}

fn parseOpenMdCiteLine(text: []const u8) ?usize {
    const needle = "[integrity/open.md:L";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, needle)) |at| : (pos = at + 1) {
        var d = at + needle.len;
        while (d < text.len and std.ascii.isDigit(text[d])) : (d += 1) {}
        if (d > at + needle.len and d < text.len and text[d] == ']') {
            return std.fmt.parseInt(usize, text[at + needle.len .. d], 10) catch null;
        }
    }
    return null;
}

fn parseSessionCite(text: []const u8) ?struct { agent: []const u8, stem: []const u8 } {
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, pos, '[')) |open_b| : (pos = open_b + 1) {
        var p = open_b + 1;
        while (p < text.len and std.ascii.isLower(text[p])) : (p += 1) {}
        if (p == open_b + 1 or p >= text.len or text[p] != '/') continue;
        const agent = text[open_b + 1 .. p];
        const st = p + 1;
        if (st + 11 > text.len or text[st + 4] != '-' or text[st + 7] != '-' or text[st + 10] != '_') continue;
        var e = st + 11;
        while (e < text.len and (std.ascii.isAlphanumeric(text[e]) or text[e] == '_' or text[e] == '-')) : (e += 1) {}
        if (e == st + 11 or e + 2 > text.len or !std.mem.eql(u8, text[e .. e + 2], ":L")) continue;
        var d = e + 2;
        while (d < text.len and std.ascii.isDigit(text[d])) : (d += 1) {}
        if (d > e + 2 and d < text.len and text[d] == ']') {
            return .{ .agent = agent, .stem = text[st..e] };
        }
    }
    return null;
}

fn decodeClaudeFolderProject(alloc: std.mem.Allocator, cfg: *const config.Gr0bConfig, raw_why: []const u8) ![]const u8 {
    const folder = raw_why[0 .. std.mem.indexOfScalar(u8, raw_why, '/') orelse raw_why.len];
    // Format: `-Users-<u>-Desktop-<encoded>` or `-home-<u>-<encoded>`
    var after_user: ?[]const u8 = null;
    for ([_][]const u8{ "-Users-", "-home-" }) |upref| {
        if (std.mem.startsWith(u8, folder, upref)) {
            const rest = folder[upref.len..];
            if (std.mem.indexOfScalar(u8, rest, '-')) |dash| {
                after_user = rest[dash + 1 ..];
                break;
            }
        }
    }
    const rel_enc = after_user orelse return try alloc.dupe(u8, "");
    // Strip configured container prefixes encoded with `-`
    var cur = rel_enc;
    var stripped = true;
    while (stripped and cur.len > 0) {
        stripped = false;
        for (cfg.containers) |cont| {
            var enc_buf: [128]u8 = undefined;
            if (cont.len + 1 > enc_buf.len) continue;
            for (cont, 0..) |ch, ci| enc_buf[ci] = if (ch == ' ' or ch == '/') '-' else ch;
            enc_buf[cont.len] = '-';
            const cp = enc_buf[0 .. cont.len + 1];
            if (std.ascii.startsWithIgnoreCase(cur, cp)) {
                cur = cur[cp.len..];
                stripped = true;
                break;
            }
        }
    }
    if (cur.len == 0) return try alloc.dupe(u8, "");
    if (cfg.isKnownProject(cur)) |kp| return try alloc.dupe(u8, kp);
    for (cfg.project_aliases) |al| {
        var abuf: [128]u8 = undefined;
        if (al.prefix.len > abuf.len) continue;
        for (al.prefix, 0..) |ch, ai| abuf[ai] = if (ch == '/' or ch == ' ') '-' else ch;
        const a_enc = abuf[0..al.prefix.len];
        if (std.ascii.eqlIgnoreCase(cur, a_enc) or
            (cur.len > a_enc.len and std.ascii.startsWithIgnoreCase(cur, a_enc) and cur[a_enc.len] == '-'))
        {
            return try alloc.dupe(u8, al.project);
        }
    }
    for (cfg.known_projects) |kanon| {
        if (cur.len > kanon.len and std.ascii.startsWithIgnoreCase(cur, kanon) and cur[kanon.len] == '-') {
            return try alloc.dupe(u8, kanon);
        }
    }
    return try alloc.dupe(u8, cur);
}

fn lookupCitedDrProject(alloc: std.mem.Allocator, db: ?*c.sqlite3, text: []const u8) !?[]const u8 {
    if (db == null) return null;
    var st = common.SqlStmt.prepareOpt(db, "SELECT COALESCE(json_extract(attributes, '$.project'), '') FROM kg_entities WHERE entity_id = ?1 LIMIT 1;") orelse return null;
    defer st.deinit();
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "DR-")) |at| : (i = at + 3) {
        if (at > 0 and std.ascii.isAlphanumeric(text[at - 1])) continue;
        var e = at + 3;
        while (e < text.len and std.ascii.isDigit(text[e])) : (e += 1) {}
        if (e == at + 3) continue;
        const eid = try std.fmt.allocPrint(alloc, "decision:{s}", .{text[at..e]});
        defer alloc.free(eid);
        st.reset();
        st.bindStr(1, eid);
        if (st.stepRow()) {
            const stamp = std.mem.trim(u8, st.text(0), " \t");
            if (stamp.len > 0 and !std.ascii.eqlIgnoreCase(stamp, "all") and !std.ascii.eqlIgnoreCase(stamp, "unfiled")) {
                const first_p = std.mem.trim(u8, stamp[0 .. std.mem.indexOfScalar(u8, stamp, ',') orelse stamp.len], " \t");
                if (first_p.len > 0) return try alloc.dupe(u8, first_p);
            }
        }
    }
    return null;
}

/// Content-first project attribution for a pitfall (`pitfalls.project`):
///   1. Explicit `project` stamp (ignoring `"unfiled"` / `"all"`).
///   2. `integrity/open.md` `## <Header>` section (`SCAR-*` `why` or `[integrity/open.md:L<n>]`).
///   3. Content scan of `title`, `anchor`, and `failure` (explicit repo paths, cited `DR-NNN`, domain keywords).
///   4. Storage/provenance fallback (`[<agent>/<stem>:L<n>]` session log or `-Users-<u>-Desktop-<dir>` folder).
pub fn inferPitfallProject(
    alloc: std.mem.Allocator,
    db: ?*c.sqlite3,
    vault_root: []const u8,
    pitfall_id: []const u8,
    explicit_project: []const u8,
    title: []const u8,
    anchor: []const u8,
    failure: []const u8,
    why: []const u8,
) ![]const u8 {
    const cfg = config.load(if (vault_root.len > 0) vault_root else null);
    const exp_trim = std.mem.trim(u8, explicit_project, " \t\r\n");
    if (exp_trim.len > 0) {
        if (std.ascii.eqlIgnoreCase(exp_trim, "all") or std.ascii.eqlIgnoreCase(exp_trim, "unfiled")) {
            return try alloc.dupe(u8, "");
        }
        return try alloc.dupe(u8, exp_trim);
    }

    // 2. `SCAR-*` header or `[integrity/open.md:L<n>]` citation
    if (std.mem.startsWith(u8, pitfall_id, "SCAR-") and why.len > 0) {
        const hp = try projectFromOpenHeaderWithConfig(alloc, cfg, why);
        if (hp.len > 0) return hp;
        alloc.free(hp);
    }
    if (parseOpenMdCiteLine(failure) orelse parseOpenMdCiteLine(why)) |line_n| {
        const open_p = try std.fmt.allocPrint(alloc, "{s}/integrity/open.md", .{vault_root});
        defer alloc.free(open_p);
        if (readFileMax(alloc, open_p, 2 * 1024 * 1024) catch null) |open_txt| {
            defer alloc.free(open_txt);
            var cur_hdr: []const u8 = "";
            var ln: usize = 0;
            var it = std.mem.splitScalar(u8, open_txt, '\n');
            while (it.next()) |l| {
                ln += 1;
                if (ln > line_n) break;
                const lt = std.mem.trim(u8, l, " \t\r");
                if (std.mem.startsWith(u8, lt, "## ")) cur_hdr = lt[3..];
            }
            if (cur_hdr.len > 0) {
                const hp = try projectFromOpenHeaderWithConfig(alloc, cfg, cur_hdr);
                if (hp.len > 0) return hp;
                alloc.free(hp);
            }
        }
    }

    // 3. Content-first scan (`title`, `anchor`, `failure` — never storage folder `why`!)
    const content_anchor = if (std.mem.startsWith(u8, anchor, "-Users-") or std.mem.startsWith(u8, anchor, "-home-")) "" else anchor;
    const combined = try std.fmt.allocPrint(alloc, "{s}\n{s}\n{s}", .{ title, content_anchor, failure });
    defer alloc.free(combined);

    const cls = try classifySessionProjectWithConfig(alloc, cfg, combined);
    if (!cls.by_keyword and !std.mem.eql(u8, cls.project, "unfiled") and !std.mem.eql(u8, cls.project, HOUSEKEEPING)) {
        return cls.project;
    }

    if (try lookupCitedDrProject(alloc, db, combined)) |dr_proj| {
        alloc.free(cls.project);
        return dr_proj;
    }

    if (cls.by_keyword and !std.mem.eql(u8, cls.project, "unfiled") and !std.mem.eql(u8, cls.project, HOUSEKEEPING)) {
        return cls.project;
    }
    alloc.free(cls.project);

    for (cfg.known_projects) |cp| {
        if (containsWord(combined, cp)) return try alloc.dupe(u8, cp);
    }

    // 4. Provenance / storage fallback when content names no project
    if (parseSessionCite(failure) orelse parseSessionCite(why)) |sc| {
        const log_p = try std.fmt.allocPrint(alloc, "{s}/session-logs/{s}/{s}.md", .{ vault_root, sc.agent, sc.stem });
        defer alloc.free(log_p);
        if (readFileMax(alloc, log_p, 1024 * 1024) catch null) |log_txt| {
            defer alloc.free(log_txt);
            const scls = try classifySessionProjectWithConfig(alloc, cfg, log_txt);
            if (!std.mem.eql(u8, scls.project, "unfiled") and !std.mem.eql(u8, scls.project, HOUSEKEEPING)) {
                return scls.project;
            }
            alloc.free(scls.project);
        }
    }

    if (std.mem.startsWith(u8, pitfall_id, "CLAUDE-LIVE-") or
        std.mem.startsWith(u8, why, "-Users-") or
        std.mem.startsWith(u8, why, "-home-"))
    {
        return try decodeClaudeFolderProject(alloc, cfg, why);
    }

    return try alloc.dupe(u8, "");
}

pub fn renderCoreBlock(alloc: std.mem.Allocator, vault_path: []const u8, out: *OutputBuffer) !void {
    try out.writeAll("=== GR0B CORE MEMORY BLOCK ===\n");
    try out.writeAll("## Integrity Protocol\n");
    try out.writeAll("Five Checks: court | future | answer key | swallow | narrowing — declare all shortcuts\n\n");

    // 1. Open Scars from ~/.gr0b/integrity/open.md
    const scars_path = try std.fs.path.join(alloc, &.{ vault_path, "integrity", "open.md" });
    defer alloc.free(scars_path);
    var scars: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (scars.items) |s| alloc.free(s);
        scars.deinit(alloc);
    }

    if (readFileMax(alloc, scars_path, 1024 * 1024) catch null) |content| {
        defer alloc.free(content);
        var line_it = std.mem.splitScalar(u8, content, '\n');
        while (line_it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (std.mem.startsWith(u8, line, "- [ ]")) {
                try scars.append(alloc, try alloc.dupe(u8, line));
            }
        }
    }

    try out.print("## Open Integrity Scars ({d})\n", .{scars.items.len});
    if (scars.items.len == 0) {
        try out.writeAll("- none\n");
    } else {
        for (scars.items) |scar| {
            try out.print("{s}\n", .{scar});
        }
    }
    try out.writeAll("\n");

    // 2. The 5 most recent accepted Decision Records from ~/.gr0b/decisions/DR-*.md
    const decisions_dir = try std.fs.path.join(alloc, &.{ vault_path, "decisions" });
    defer alloc.free(decisions_dir);
    var dr_files = try listSortedDrFilesDesc(alloc, decisions_dir);
    defer {
        for (dr_files.items) |df| alloc.free(df.name);
        dr_files.deinit(alloc);
    }
    const items = dr_files.items;

    const epistemic = @import("epistemic.zig");
    const db_path = try std.fs.path.join(alloc, &.{ vault_path, ".atlas/gr0b.db" });
    defer alloc.free(db_path);
    const ep_db = if (common.fileExists(alloc, db_path)) (common.openSqlite(alloc, db_path, 3000) catch null) else null;
    defer if (ep_db != null) {
        _ = common.c.sqlite3_close(ep_db);
    };

    const AcceptedDr = struct { id: []const u8, title: []const u8 };
    var accepted_drs: std.ArrayListUnmanaged(AcceptedDr) = .empty;
    defer {
        for (accepted_drs.items) |adr| {
            alloc.free(adr.id);
            alloc.free(adr.title);
        }
        accepted_drs.deinit(alloc);
    }

    for (items) |df| {
        if (accepted_drs.items.len >= 5) break;
        const fpath = try std.fs.path.join(alloc, &.{ decisions_dir, df.name });
        defer alloc.free(fpath);
        const content = (readFileMax(alloc, fpath, 4096) catch null) orelse continue;
        defer alloc.free(content);
        if (!std.ascii.eqlIgnoreCase(common.frontmatterField(content, "status"), "accepted")) continue;

        const fm_id = common.frontmatterField(content, "id");
        const fm_title = common.frontmatterField(content, "title");
        const id_str = if (fm_id.len > 0) try alloc.dupe(u8, fm_id) else try std.fmt.allocPrint(alloc, "DR-{d:0>3}", .{df.num});
        const raw_t = if (fm_title.len > 0) fm_title else "Untitled";
        const title_str = if (epistemic.hasNegativeEpistemicDelta(ep_db, "decisions", df.name))
            try std.fmt.allocPrint(alloc, "🚨 [QUALIFIED/FALSIFIED BY AUDIT] {s}", .{raw_t})
        else
            try alloc.dupe(u8, raw_t);
        try accepted_drs.append(alloc, .{ .id = id_str, .title = title_str });
    }

    try out.writeAll("## Recent Accepted Decisions\n");
    if (accepted_drs.items.len == 0) {
        try out.writeAll("- none\n");
    } else {
        for (accepted_drs.items) |adr| {
            try out.print("- {s}: {s}\n", .{ adr.id, adr.title });
        }
    }
    try out.writeAll("\n");

    // 3. Top 5 most recently active projects from ~/.gr0b/BRIEF.md
    const brief_path = try std.fs.path.join(alloc, &.{ vault_path, "BRIEF.md" });
    defer alloc.free(brief_path);
    var active_projs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (active_projs.items) |p| alloc.free(p);
        active_projs.deinit(alloc);
    }

    if (readFileMax(alloc, brief_path, 256 * 1024) catch null) |content| {
        defer alloc.free(content);
        var in_active_section = false;
        var line_it = std.mem.splitScalar(u8, content, '\n');
        while (line_it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (std.mem.startsWith(u8, line, "## Active")) {
                in_active_section = true;
                continue;
            }
            if (in_active_section) {
                if (std.mem.startsWith(u8, line, "## ") and !std.mem.startsWith(u8, line, "## Active")) {
                    break;
                }
                if (std.mem.startsWith(u8, line, "### ")) {
                    const proj_name = std.mem.trim(u8, line[4..], " \t\r");
                    if (proj_name.len > 0 and active_projs.items.len < 5) {
                        try active_projs.append(alloc, try alloc.dupe(u8, proj_name));
                    }
                }
            }
        }
    }

    try out.writeAll("## Top Active Projects\n");
    if (active_projs.items.len == 0) {
        try out.writeAll("- none\n");
    } else {
        for (active_projs.items) |p| {
            try out.print("- {s}\n", .{p});
        }
    }
}

/// The project `dir` belongs to, named the way BRIEF.md names it (`~/Desktop/gr0b` -> "gr0b").
/// Falls back to basename when `dir` is a git repo outside `home` (e.g. `/tmp/.../myrepo`).
pub fn dirProject(alloc: std.mem.Allocator, home: []const u8, dir: []const u8) !?[]const u8 {
    if (common.stripHomeRel(alloc, home, dir)) |rel| return projectOf(alloc, rel);
    if (try common.repoRootFrom(alloc, std.mem.trimEnd(u8, dir, "/"))) |root| {
        defer alloc.free(root);
        const base = std.fs.path.basename(root);
        if (base.len > 0 and base[0] != '.') return try alloc.dupe(u8, base);
    }
    return null;
}

/// The project the working directory belongs to, named the way BRIEF.md names it
/// (`~/Desktop/gr0b/.claude/worktrees/x` -> "gr0b"), or null outside any project.
pub fn cwdProject(alloc: std.mem.Allocator, home: []const u8) !?[]const u8 {
    var buf: [c.PATH_MAX]u8 = undefined;
    const cwd_z = c.getcwd(&buf, buf.len) orelse return null;
    return if (common.stripHomeRel(alloc, home, std.mem.span(cwd_z))) |rel| projectOf(alloc, rel) else null;
}

/// Whether a decision record is about `project`: its `project:` stamp when it has one, otherwise
/// the same guess as for sessions (aboutProject).
pub fn decisionAbout(alloc: std.mem.Allocator, text: []const u8, project: []const u8) !bool {
    const stamp = common.frontmatterField(text, "project");
    if (stamp.len > 0) {
        if (common.stampIncludes(stamp, project)) return true;
        if (isContainerStamp(config.load(null), stamp)) {
            return aboutProject(alloc, text, project);
        }
        return false;
    }
    return aboutProject(alloc, text, project);
}

/// True when `text` names `project` or is mostly about its paths.
pub fn aboutProject(alloc: std.mem.Allocator, text: []const u8, project: []const u8) !bool {
    if (containsWord(text, project)) return true;
    const cls = try classifySessionProject(alloc, text);
    defer alloc.free(cls.project);
    return std.mem.eql(u8, cls.project, project);
}

/// Case-insensitive match of `word` in `text` not glued to other letters or digits.
fn containsWord(text: []const u8, word: []const u8) bool {
    if (word.len == 0) return false;
    var start: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, start, word)) |i| {
        const end = i + word.len;
        const left_ok = i == 0 or !std.ascii.isAlphanumeric(text[i - 1]);
        const right_ok = end >= text.len or !std.ascii.isAlphanumeric(text[end]);
        if (left_ok and right_ok) return true;
        start = i + 1;
    }
    return false;
}

const DrFileEntry = struct { num: u32, name: []const u8 };

fn listSortedDrFilesDesc(alloc: std.mem.Allocator, decisions_dir: []const u8) !std.ArrayListUnmanaged(DrFileEntry) {
    var out: std.ArrayListUnmanaged(DrFileEntry) = .empty;
    if (common.DirIter.open(alloc, decisions_dir)) |*it_v| {
        var it = it_v.*;
        defer it.close();
        while (it.next()) |name| {
            if (!std.mem.endsWith(u8, name, ".md") or !std.ascii.startsWithIgnoreCase(name, "DR-")) continue;
            var idx: usize = 3;
            while (idx < name.len and std.ascii.isDigit(name[idx])) : (idx += 1) {}
            if (idx == 3) continue;
            const num = std.fmt.parseInt(u32, name[3..idx], 10) catch continue;
            try out.append(alloc, .{ .num = num, .name = try alloc.dupe(u8, name) });
        }
    }
    std.mem.sort(DrFileEntry, out.items, {}, struct {
        fn gt(_: void, a: DrFileEntry, b: DrFileEntry) bool {
            return a.num > b.num;
        }
    }.gt);
    return out;
}

/// Newest modification time, in seconds, of a session log BRIEF.md is built from (0 when none).
fn newestLogMtime(alloc: std.mem.Allocator, vault_path: []const u8) !isize {
    var newest: isize = 0;
    const logs_root = try std.fmt.allocPrint(alloc, "{s}/session-logs", .{vault_path});
    defer alloc.free(logs_root);
    var root_it = common.DirIter.open(alloc, logs_root) orelse return 0;
    defer root_it.close();
    while (root_it.next()) |agent| {
        if (agent[0] == '.') continue;
        const dir = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ logs_root, agent });
        defer alloc.free(dir);
        var dp = common.DirIter.open(alloc, dir) orelse continue;
        defer dp.close();
        while (dp.next()) |name| {
            if (!std.mem.endsWith(u8, name, ".md")) continue;
            const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
            defer alloc.free(path);
            if (common.statPath(alloc, path)) |meta| newest = @max(newest, @as(isize, @intCast(meta.mtime)));
        }
    }
    return newest;
}

/// Rewrites BRIEF.md in-process when a session log is newer than it. Returns whether it did.
pub fn refreshBriefIfStale(alloc: std.mem.Allocator, vault_path: []const u8) !bool {
    const brief_path = try std.fmt.allocPrint(alloc, "{s}/BRIEF.md", .{vault_path});
    defer alloc.free(brief_path);
    const brief_mtime: isize = if (common.statPath(alloc, brief_path)) |m| @intCast(m.mtime) else 0;
    if (try newestLogMtime(alloc, vault_path) <= brief_mtime) return false;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    _ = try rewriteBrief(arena.allocator(), vault_path, 14, 60);
    return true;
}

/// `gr0b core` for one project: its BRIEF section (last state, open threads), the open scars and
/// recent accepted decisions about it, and a count of scars elsewhere. With `quiet`, prints
/// nothing when the vault holds nothing about the project. Returns whether anything was printed.
pub fn renderProjectCore(alloc: std.mem.Allocator, vault_path: []const u8, project: []const u8, quiet: bool, out: *OutputBuffer) !bool {
    var body = OutputBuffer{ .alloc = alloc };
    defer body.list.deinit(alloc);
    var found_any = false;

    // 1. This project's section of BRIEF.md.
    const brief_path = try std.fs.path.join(alloc, &.{ vault_path, "BRIEF.md" });
    defer alloc.free(brief_path);
    if (readFileMax(alloc, brief_path, 256 * 1024) catch null) |content| {
        defer alloc.free(content);
        var in_section = false;
        var line_it = std.mem.splitScalar(u8, content, '\n');
        while (line_it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, " \t\r");
            if (std.mem.startsWith(u8, line, "### ")) {
                if (in_section) break;
                if (std.mem.eql(u8, std.mem.trim(u8, line[4..], " "), project)) {
                    in_section = true;
                    found_any = true;
                    try body.writeAll("## Where it stands (BRIEF.md)\n");
                }
                continue;
            }
            if (in_section) {
                if (std.mem.startsWith(u8, line, "## ")) break;
                if (line.len > 0) try body.print("{s}\n", .{line});
            }
        }
        if (in_section) try body.writeAll("\n");
    }

    // 2. Open scars about this project; the rest are only counted.
    const scars_path = try std.fs.path.join(alloc, &.{ vault_path, "integrity", "open.md" });
    defer alloc.free(scars_path);
    var other_scars: usize = 0;
    var here_scars: usize = 0;
    // Scar anchors are checked against the repo core runs in, as guard does (scratch memory in an arena).
    var anchor_arena = std.heap.ArenaAllocator.init(alloc);
    defer anchor_arena.deinit();
    const aa = anchor_arena.allocator();
    const repo_root = try common.repoRoot(aa);
    const disk_repo = common.DiskRepo{ .root = repo_root orelse "" };
    if (readFileMax(alloc, scars_path, 1024 * 1024) catch null) |content| {
        defer alloc.free(content);
        var line_it = std.mem.splitScalar(u8, content, '\n');
        while (line_it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (!std.mem.startsWith(u8, line, "- [ ]")) continue;
            if (try aboutProject(alloc, line, project)) {
                if (here_scars == 0) try body.writeAll("## Open integrity scars here\n");
                here_scars += 1;
                const check: common.AnchorCheck = if (repo_root != null) try common.checkAnchors(aa, disk_repo.source(), try common.backtickSpans(aa, line)) else .unchecked;
                switch (check) {
                    .stale => |why| try body.print("{s} [STALE: {s}]\n", .{ line, why }),
                    else => try body.print("{s}\n", .{line}),
                }
            } else {
                other_scars += 1;
            }
        }
        if (here_scars > 0) try body.writeAll("\n");
    }
    if (here_scars > 0) found_any = true;

    // 3. The five newest accepted decisions about this project.
    const decisions_dir = try std.fs.path.join(alloc, &.{ vault_path, "decisions" });
    defer alloc.free(decisions_dir);
    var nums = try listSortedDrFilesDesc(alloc, decisions_dir);
    defer {
        for (nums.items) |n| alloc.free(n.name);
        nums.deinit(alloc);
    }
    var shown_drs: usize = 0;
    for (nums.items) |df| {
        if (shown_drs >= 5) break;
        const fpath = try std.fs.path.join(alloc, &.{ decisions_dir, df.name });
        defer alloc.free(fpath);
        const content = (readFileMax(alloc, fpath, 4096) catch null) orelse continue;
        defer alloc.free(content);
        const accepted = std.ascii.eqlIgnoreCase(common.frontmatterField(content, "status"), "accepted");
        const title = common.frontmatterField(content, "title");
        const id = common.frontmatterField(content, "id");
        if (!accepted or !(try decisionAbout(alloc, content, project))) continue;
        if (shown_drs == 0) try body.writeAll("## Recent decisions here\n");
        shown_drs += 1;
        try body.print("- {s}: {s}\n", .{ if (id.len > 0) id else df.name, title });
    }
    if (shown_drs > 0) {
        found_any = true;
        try body.writeAll("\n");
    }

    if (!found_any and quiet) return false;
    try out.print("=== GR0B CORE: {s} ===\n", .{project});
    try out.writeAll("Five Checks: court | future | answer key | swallow | narrowing — declare all shortcuts\n\n");
    if (!found_any) try out.print("Nothing recorded about {s} yet.\n\n", .{project});
    try out.writeAll(body.list.items);
    if (other_scars > 0) try out.print("{d} open scar(s) in other projects: gr0b core --all\n", .{other_scars});
    try out.writeAll("=== END CORE ===\n");
    return true;
}

// ── Brief Builder & Main Pipeline ────────────────────────────────────────────

pub const BriefRewriteStats = struct {
    content: []const u8,
    brief_path: []const u8,
    sessions_len: usize,
    active_len: usize,
    dormant_len: usize,
    unfiled_cnt: usize,
};

/// Rebuilds `<vault_path>/BRIEF.md` from session logs and runs `vault_index.sync`.
/// Caller should pass an arena allocator for scratch allocations.
pub fn rewriteBrief(alloc: std.mem.Allocator, vault_path: []const u8, active_days: i64, dormant_days: i64) !BriefRewriteStats {
    const logs_dir = try std.fmt.allocPrint(alloc, "{s}/session-logs", .{vault_path});
    try common.ensureDirRecursive(alloc, logs_dir);

    var now_time: isize = c.time(null);
    var now_tm: c.tm = undefined;
    _ = c.localtime_r(&now_time, &now_tm);
    const now_ts = c.timegm(&now_tm);

    const active_cut_ts = now_ts - active_days * 86400;
    const dormant_cut_ts = now_ts - dormant_days * 86400;

    var sessions: std.ArrayListUnmanaged(SessionRecord) = .empty;
    if (common.DirIter.open(alloc, logs_dir)) |*root_v| {
        var root_it = root_v.*;
        defer root_it.close();
        while (root_it.next()) |agent_raw| {
            if (agent_raw[0] == '.') continue;
            const agent = try alloc.dupe(u8, agent_raw);
            const agent_dir = try std.fs.path.join(alloc, &.{ logs_dir, agent });
            var dir_it = common.DirIter.open(alloc, agent_dir) orelse continue;
            defer dir_it.close();
            while (dir_it.next()) |name| {
                if (!std.mem.endsWith(u8, name, ".md")) continue;
                const full_path = try std.fs.path.join(alloc, &.{ agent_dir, name });
                if (try parseSession(alloc, full_path, agent)) |sess| {
                    if (sess.date.ts >= dormant_cut_ts) try sessions.append(alloc, sess);
                }
            }
        }
    }

    // Sort all sessions by date ascending
    std.mem.sort(SessionRecord, sessions.items, {}, struct {
        fn lt(_: void, a: SessionRecord, b: SessionRecord) bool {
            return a.date.ts < b.date.ts;
        }
    }.lt);

    // Group by project
    const ProjectGroup = struct {
        name: []const u8,
        sessions: std.ArrayListUnmanaged(SessionRecord) = .empty,
        last_date_ts: isize = 0,
    };
    var groups: std.ArrayListUnmanaged(ProjectGroup) = .empty;
    var n_kw: usize = 0;
    var unfiled_cnt: usize = 0;

    for (sessions.items) |sess| {
        if (sess.filed_by_keyword) n_kw += 1;
        if (std.mem.eql(u8, sess.project, "unfiled")) unfiled_cnt += 1;

        var found = false;
        for (groups.items) |*g| {
            if (std.mem.eql(u8, g.name, sess.project)) {
                try g.sessions.append(alloc, sess);
                g.last_date_ts = sess.date.ts;
                found = true;
                break;
            }
        }
        if (!found) {
            var g = ProjectGroup{ .name = sess.project, .last_date_ts = sess.date.ts };
            try g.sessions.append(alloc, sess);
            try groups.append(alloc, g);
        }
    }

    // Sort groups descending by last_date_ts
    std.mem.sort(ProjectGroup, groups.items, {}, struct {
        fn gt(_: void, a: ProjectGroup, b: ProjectGroup) bool {
            return a.last_date_ts > b.last_date_ts;
        }
    }.gt);

    var active_groups: std.ArrayListUnmanaged(ProjectGroup) = .empty;
    var dormant_groups: std.ArrayListUnmanaged(ProjectGroup) = .empty;

    for (groups.items) |g| {
        if (std.mem.eql(u8, g.name, "unfiled")) continue;
        if (g.last_date_ts >= active_cut_ts) {
            try active_groups.append(alloc, g);
        } else {
            try dormant_groups.append(alloc, g);
        }
    }

    var brief_out = OutputBuffer{ .alloc = alloc };

    try brief_out.writeAll("# gr0b BRIEF\n\n");
    try brief_out.print("_Generated {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} from {d} session logs (past {d}d). " ++
        "Open threads = the latest session's next steps per project; older ones count as superseded. " ++
        "Re-run: `gr0b brief`_\n\n", .{
        @as(u32, @intCast(@max(0, now_tm.tm_year + 1900))),
        @as(u32, @intCast(@max(0, now_tm.tm_mon + 1))),
        @as(u32, @intCast(@max(0, now_tm.tm_mday))),
        @as(u32, @intCast(@max(0, now_tm.tm_hour))),
        @as(u32, @intCast(@max(0, now_tm.tm_min))),
        sessions.items.len,
        dormant_days,
    });

    try brief_out.print("## Active — touched in the last {d} days ({d})\n\n", .{ active_days, active_groups.items.len });

    for (active_groups.items) |grp| {
        const last = grp.sessions.items[grp.sessions.items.len - 1];
        var latest_with_threads: ?SessionRecord = null;
        var recent_count: usize = 0;
        var unique_agents: std.ArrayListUnmanaged([]const u8) = .empty;

        for (grp.sessions.items) |s| {
            if (s.threads.items.len > 0) latest_with_threads = s;
            if (s.date.ts >= active_cut_ts) {
                recent_count += 1;
                var has_ag = false;
                for (unique_agents.items) |ag| {
                    if (std.mem.eql(u8, ag, s.agent)) {
                        has_ag = true;
                        break;
                    }
                }
                if (!has_ag) try unique_agents.append(alloc, s.agent);
            }
        }

        // Sort unique agents alphabetically
        std.mem.sort([]const u8, unique_agents.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        const agents_str = try std.mem.join(alloc, ", ", unique_agents.items);

        try brief_out.print("### {s}\n", .{grp.name});
        try brief_out.print("_last {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} · {d} sessions in {d}d · {s} · [[{s}]]_\n", .{
            last.date.year,
            last.date.month,
            last.date.day,
            last.date.hour,
            last.date.minute,
            recent_count,
            active_days,
            agents_str,
            last.stem,
        });

        if (last.worked_on.items.len > 0) {
            const clipped_last = try clip(alloc, last.worked_on.items[0], 220);
            try brief_out.print("- **Last:** {s}\n", .{clipped_last});
        }

        if (latest_with_threads) |lt| {
            if (std.mem.eql(u8, lt.stem, last.stem)) {
                try brief_out.writeAll("- **Open:**\n");
            } else {
                try brief_out.print("- **Open _(from [[{s}]], {d:0>2}-{d:0>2})_:**\n", .{ lt.stem, lt.date.month, lt.date.day });
            }
            const thread_limit: usize = @min(lt.threads.items.len, 4);
            for (lt.threads.items[0..thread_limit]) |th| {
                const clipped_th = try clip(alloc, th, 180);
                try brief_out.print("  - {s}\n", .{clipped_th});
            }
        }
        try brief_out.writeAll("\n");
    }

    try brief_out.print("## Dormant — last touched {d}–{d} days ago ({d})\n\n", .{ active_days, dormant_days, dormant_groups.items.len });
    try brief_out.writeAll("_Left mid-flight? Each line is where it stopped._\n\n");

    for (dormant_groups.items) |grp| {
        const last = grp.sessions.items[grp.sessions.items.len - 1];
        var latest_with_threads: ?SessionRecord = null;
        for (grp.sessions.items) |s| {
            if (s.threads.items.len > 0) latest_with_threads = s;
        }

        const age_days = @max(0, @divFloor(now_ts - last.date.ts, 86400));
        var stop_text: []const u8 = "—";
        if (latest_with_threads) |lt| {
            if (lt.threads.items.len > 0) {
                stop_text = try clip(alloc, lt.threads.items[0], 150);
            }
        } else if (last.worked_on.items.len > 0) {
            stop_text = try clip(alloc, last.worked_on.items[0], 150);
        }

        try brief_out.print("- **{s}** · {d}d · {s} — {s}\n", .{ grp.name, age_days, last.agent, stop_text });
    }

    const by_path_cnt = sessions.items.len - n_kw - unfiled_cnt;
    try brief_out.print("\n_Filing: {d} sessions by absolute path, {d} by keyword (inferred), {d} unfiled._\n", .{
        by_path_cnt,
        n_kw,
        unfiled_cnt,
    });

    const brief_path = try std.fs.path.join(alloc, &.{ vault_path, "BRIEF.md" });
    try common.writeFileAtomic(alloc, brief_path, brief_out.list.items);

    // Vault index sync
    {
        var sync_cap = common.OutputBuffer{ .alloc = alloc };
        defer sync_cap.deinit();
        @import("vault_index.zig").sync(alloc, vault_path, &sync_cap) catch {};
    }

    return .{
        .content = brief_out.list.items,
        .brief_path = brief_path,
        .sessions_len = sessions.items.len,
        .active_len = active_groups.items.len,
        .dormant_len = dormant_groups.items.len,
        .unfiled_cnt = unfiled_cnt,
    };
}

pub fn runWithArgs(alloc: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    var active_days: i64 = 14;
    var dormant_days: i64 = 60;
    var dump_stdout = false;
    var core_mode = false;
    var core_all = false;
    var core_quiet = false;

    // `--project-of <path>...`: the project gr0b assigns each path, one `path<TAB>project` line
    // (empty when none). A session log (.md file) is classified by its text, as BRIEF.md does;
    // anything else is a directory named by projectOf. Used by evals.
    if (args.len > 1 and std.mem.eql(u8, args[1], "--project-of")) {
        const home = try getEnvHome(alloc);
        var out = OutputBuffer{ .alloc = alloc };
        for (args[2..]) |path| {
            var project: []const u8 = "";
            if (std.mem.endsWith(u8, path, ".md")) {
                if (try readFileMax(alloc, path, 4 << 20)) |text| project = (try classifySessionProject(alloc, text)).project;
            } else {
                const rel = if (std.mem.startsWith(u8, path, home) and path.len > home.len + 1) path[home.len + 1 ..] else path;
                project = (try projectOf(alloc, rel)) orelse "";
            }
            try out.print("{s}\t{s}\n", .{ path, project });
        }
        try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
        return;
    }

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--active-days") and i + 1 < args.len) {
            i += 1;
            active_days = std.fmt.parseInt(i64, args[i], 10) catch 14;
        } else if (std.mem.eql(u8, a, "--dormant-days") and i + 1 < args.len) {
            i += 1;
            dormant_days = std.fmt.parseInt(i64, args[i], 10) catch 60;
        } else if (std.mem.eql(u8, a, "--stdout")) {
            dump_stdout = true;
        } else if (std.mem.eql(u8, a, "--core")) {
            core_mode = true;
        } else if (std.mem.eql(u8, a, "--all")) {
            core_all = true;
        } else if (std.mem.eql(u8, a, "--quiet")) {
            core_quiet = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try std.Io.File.stdout().writeStreamingAll(io,
                \\gr0b brief — rewrites ~/.gr0b/BRIEF.md from session logs
                \\
                \\Usage:
                \\    gr0b brief [--active-days 14] [--dormant-days 60] [--stdout]
                \\    gr0b core [--all] [--quiet]
                \\        the core block: scoped to the project of the current directory;
                \\        --all for every project; --quiet prints nothing when the vault
                \\        holds nothing about this project
                \\    gr0b-brief --project-of <path>...
                \\        the project gr0b assigns each directory or session log, one per line
                \\
            );
            return;
        } else {
            const msg = try std.fmt.allocPrint(alloc, "gr0b brief: unknown option '{s}'. Pass --help for usage.\n", .{a});
            try std.Io.File.stderr().writeStreamingAll(io, msg);
            std.process.exit(2);
        }
    }

    const home = try getEnvHome(alloc);
    const vault_path = try common.resolveVaultDir(alloc, home);

    if (core_mode) {
        _ = refreshBriefIfStale(alloc, vault_path) catch |err| {
            std.debug.print("[gr0b core] BRIEF.md is older than the newest session log and could not be rewritten ({s}); showing it as it is\n", .{@errorName(err)});
        };
        var out = OutputBuffer{ .alloc = alloc };
        if (if (core_all) null else try cwdProject(alloc, home)) |proj| {
            _ = try renderProjectCore(alloc, vault_path, proj, core_quiet, &out);
            return std.Io.File.stdout().writeStreamingAll(io, out.list.items);
        }
        if (core_quiet) return;
        try renderCoreBlock(alloc, vault_path, &out);
        try out.writeAll("\n=== END CORE MEMORY BLOCK ===\n");
        return std.Io.File.stdout().writeStreamingAll(io, out.list.items);
    }

    const stats = try rewriteBrief(alloc, vault_path, active_days, dormant_days);
    if (dump_stdout) try std.Io.File.stdout().writeStreamingAll(io, stats.content);
    var summary_msg: [512]u8 = undefined;
    const summary = try std.fmt.bufPrint(&summary_msg, "{d} sessions → {d} active, {d} dormant, {d} unfiled · {d} bytes → {s}\n", .{
        stats.sessions_len, stats.active_len, stats.dormant_len, stats.unfiled_cnt, stats.content.len, stats.brief_path,
    });
    try std.Io.File.stdout().writeStreamingAll(io, summary);
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

test "project classification from paths" {
    const alloc = std.testing.allocator;
    const test_cfg = config.Gr0bConfig{
        .containers = &.{ "Desktop", "Workspace", "Labs" },
        .project_aliases = &.{
            .{ .prefix = "Labs/legacy-core", .project = "core-fleet" },
        },
    };

    const p1 = try projectOfWithConfig(alloc, &test_cfg, "Desktop/Labs/legacy-core/instruments/analysis.py");
    defer if (p1) |p| alloc.free(p);
    try std.testing.expectEqualStrings("core-fleet", p1.?);

    const p2 = try projectOfWithConfig(alloc, &test_cfg, "Desktop/photon/notes/post.md");
    defer if (p2) |p| alloc.free(p);
    try std.testing.expectEqualStrings("photon", p2.?);

    const p3 = try projectOfWithConfig(alloc, &test_cfg, "Workspace/tensor-lib/models/transformer.zig");
    defer if (p3) |p| alloc.free(p);
    try std.testing.expectEqualStrings("tensor-lib", p3.?);

    const p4 = try projectOfWithConfig(alloc, &test_cfg, "Desktop/dice-sim/game_driver.gd");
    defer if (p4) |p| alloc.free(p);
    try std.testing.expectEqualStrings("dice-sim", p4.?);

    const p5 = try projectOfWithConfig(alloc, &test_cfg, ".gr0b/session-logs/gemini/2026-10-26.md");
    defer if (p5) |p| alloc.free(p);
    try std.testing.expect(p5 == null);

    const p6 = try projectOfWithConfig(alloc, &test_cfg, ".gr0b/decisions/DR-001.md");
    defer if (p6) |p| alloc.free(p);
    try std.testing.expectEqualStrings("gr0b", p6.?);

    const p7 = try projectOfWithConfig(alloc, &test_cfg, "archives/2026/db_backup.tar.gz");
    defer if (p7) |p| alloc.free(p);
    try std.testing.expectEqualStrings(HOUSEKEEPING, p7.?);
}

test "project classification fallback to keywords" {
    const alloc = std.testing.allocator;
    const test_cfg = config.Gr0bConfig{
        .project_keywords = &.{
            .{ .project = "order-router", .terms = &.{ "orderbook", "matching-engine" } },
            .{ .project = "dice-sim", .terms = &.{ "dice", "wager" } },
            .{ .project = "coastal-map", .terms = &.{ "mangrove", "seagrass" } },
        },
    };

    const t1 = "Today we audited the orderbook latency in matching-engine.";
    const c1 = try classifySessionProjectWithConfig(alloc, &test_cfg, t1);
    defer alloc.free(c1.project);
    try std.testing.expectEqualStrings("order-router", c1.project);
    try std.testing.expect(c1.by_keyword);

    const t2 = "Reviewed dice wager probability table.";
    const c2 = try classifySessionProjectWithConfig(alloc, &test_cfg, t2);
    defer alloc.free(c2.project);
    try std.testing.expectEqualStrings("dice-sim", c2.project);
    try std.testing.expect(c2.by_keyword);

    const t3 = "Checked mangrove and seagrass indices across the coastal library.";
    const c3 = try classifySessionProjectWithConfig(alloc, &test_cfg, t3);
    defer alloc.free(c3.project);
    try std.testing.expectEqualStrings("coastal-map", c3.project);
    try std.testing.expect(c3.by_keyword);
}

test "live thread and clip logic" {
    const alloc = std.testing.allocator;

    try std.testing.expect(!isLiveThread("(resolved in DR-178)"));
    try std.testing.expect(!isLiveThread("done with audit"));
    try std.testing.expect(!isLiveThread("closed."));
    try std.testing.expect(!isLiveThread("none"));
    try std.testing.expect(!isLiveThread("✅ All tasks complete."));
    try std.testing.expect(isLiveThread("Deploy the bare-metal Zig binary to ~/.local/bin/"));

    const long_str = "This is a very long string that describes an open thread for the autonomous agent workflow that needs to be truncated";
    const clipped = try clip(alloc, long_str, 40);
    defer alloc.free(clipped);
    try std.testing.expect(clipped.len <= 45);
    try std.testing.expect(std.mem.endsWith(u8, clipped, "…"));
}

test "session log section and bullet extraction" {
    const alloc = std.testing.allocator;

    const sample =
        \\# Session — 2026-10-26 03:11
        \\
        \\## What was worked on
        \\- Executed the 3-step .gr0b upgrade onto Zig 0.17 atlas spine.
        \\- Ready for the next request.
        \\
        \\## Open threads / next steps
        \\- Implement gr0b-brief in bare-metal Zig 0.17.
        \\- (resolved in previous sprint)
        \\- None.
    ;

    const tmp_path = "/tmp/2026-10-26_03-11.md";
    try writeFile(alloc, tmp_path, sample);
    defer {
        const tmp_z = cStr(alloc, tmp_path) catch unreachable;
        _ = c.unlink(tmp_z.ptr);
        alloc.free(tmp_z);
    }

    const sess_opt = try parseSession(alloc, tmp_path, "gemini");
    try std.testing.expect(sess_opt != null);
    var sess = sess_opt.?;
    defer {
        alloc.free(sess.path);
        alloc.free(sess.stem);
        alloc.free(sess.agent);
        alloc.free(sess.project);
        for (sess.worked_on.items) |w| alloc.free(w);
        sess.worked_on.deinit(alloc);
        for (sess.threads.items) |t| alloc.free(t);
        sess.threads.deinit(alloc);
    }

    try std.testing.expectEqualStrings("2026-10-26_03-11", sess.stem);
    try std.testing.expectEqualStrings("gemini", sess.agent);
    try std.testing.expectEqual(@as(u32, 2026), sess.date.year);
    try std.testing.expectEqual(@as(u32, 10), sess.date.month);
    try std.testing.expectEqual(@as(u32, 26), sess.date.day);
    try std.testing.expectEqual(@as(u32, 3), sess.date.hour);
    try std.testing.expectEqual(@as(u32, 11), sess.date.minute);

    // "Ready for the next request." was filtered out as junk!
    try std.testing.expectEqual(@as(usize, 1), sess.worked_on.items.len);
    try std.testing.expectEqualStrings("Executed the 3-step .gr0b upgrade onto Zig 0.17 atlas spine.", sess.worked_on.items[0]);

    // "(resolved in previous sprint)" and "None." were filtered out from live threads!
    try std.testing.expectEqual(@as(usize, 1), sess.threads.items.len);
    try std.testing.expectEqualStrings("Implement gr0b-brief in bare-metal Zig 0.17.", sess.threads.items[0]);
}

test "gr0b-brief --core block formatting" {
    const alloc = std.testing.allocator;
    const test_dir = "/tmp/test_gr0b_brief_core";
    const dir_z = try cStr(alloc, test_dir);
    defer alloc.free(dir_z);
    _ = c.mkdir(dir_z.ptr, 0o755);

    const int_dir = try std.fmt.allocPrint(alloc, "{s}/integrity", .{test_dir});
    defer alloc.free(int_dir);
    const int_z = try cStr(alloc, int_dir);
    defer alloc.free(int_z);
    _ = c.mkdir(int_z.ptr, 0o755);

    const dec_dir = try std.fmt.allocPrint(alloc, "{s}/decisions", .{test_dir});
    defer alloc.free(dec_dir);
    const dec_z = try cStr(alloc, dec_dir);
    defer alloc.free(dec_z);
    _ = c.mkdir(dec_z.ptr, 0o755);

    // Write open.md
    const open_path = try std.fmt.allocPrint(alloc, "{s}/open.md", .{int_dir});
    defer alloc.free(open_path);
    try writeFile(alloc, open_path,
        \\# Open integrity items
        \\- [ ] First scar description
        \\- [x] Resolved item
        \\- [ ] Second scar description
    );

    // Write DR files
    const dr1 = try std.fmt.allocPrint(alloc, "{s}/DR-001-old.md", .{dec_dir});
    defer alloc.free(dr1);
    try writeFile(alloc, dr1,
        \\---
        \\id: DR-001
        \\title: "First Old Decision"
        \\status: superseded
        \\---
    );

    const dr2 = try std.fmt.allocPrint(alloc, "{s}/DR-002-active.md", .{dec_dir});
    defer alloc.free(dr2);
    try writeFile(alloc, dr2,
        \\---
        \\id: DR-002
        \\title: "Active Core Spec"
        \\status: accepted
        \\---
    );

    // Write BRIEF.md
    const brief_path = try std.fmt.allocPrint(alloc, "{s}/BRIEF.md", .{test_dir});
    defer alloc.free(brief_path);
    try writeFile(alloc, brief_path,
        \\# gr0b BRIEF
        \\## Active — touched in the last 14 days
        \\### gr0b
        \\_last 2026-10-26_
        \\### demo-ui
        \\_last 2026-10-25_
        \\## Dormant
        \\### old-proj
    );

    var out = OutputBuffer{ .alloc = alloc };
    defer out.list.deinit(alloc);
    try renderCoreBlock(alloc, test_dir, &out);

    const res = out.list.items;
    try std.testing.expect(std.mem.indexOf(u8, res, "=== GR0B CORE MEMORY BLOCK ===") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "Five Checks: court | future | answer key | swallow | narrowing") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "## Open Integrity Scars (2)") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "- [ ] First scar description") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "- DR-002: Active Core Spec") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "DR-001") == null); // superseded is excluded!
    try std.testing.expect(std.mem.indexOf(u8, res, "- gr0b") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "- demo-ui") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "old-proj") == null); // dormant is excluded!

    // Cleanup
    const open_z = try cStr(alloc, open_path);
    defer alloc.free(open_z);
    _ = c.unlink(open_z.ptr);
    const dr1_z = try cStr(alloc, dr1);
    defer alloc.free(dr1_z);
    _ = c.unlink(dr1_z.ptr);
    const dr2_z = try cStr(alloc, dr2);
    defer alloc.free(dr2_z);
    _ = c.unlink(dr2_z.ptr);
    const br_z = try cStr(alloc, brief_path);
    defer alloc.free(br_z);
    _ = c.unlink(br_z.ptr);
}

test "core scoped to a project shows only what is about it" {
    const alloc = std.testing.allocator;
    const dir = "/tmp/test_gr0b_brief_core_scoped";
    var mk = [_][]const u8{ dir, dir ++ "/integrity", dir ++ "/decisions" };
    for (&mk) |d| {
        const z = try cStr(alloc, d);
        defer alloc.free(z);
        _ = c.mkdir(z.ptr, 0o755);
    }
    try writeFile(alloc, dir ++ "/integrity/open.md",
        \\- [ ] demo-ui: shader cache goes stale after a theme swap
        \\- [ ] other-service work orders live elsewhere
    );
    try writeFile(alloc, dir ++ "/decisions/DR-010-a.md",
        \\---
        \\id: DR-010
        \\title: "demo-ui ships themes precompiled"
        \\status: accepted
        \\---
    );
    try writeFile(alloc, dir ++ "/decisions/DR-011-b.md",
        \\---
        \\id: DR-011
        \\title: "Other-service moves to Zig"
        \\status: accepted
        \\---
    );
    try writeFile(alloc, dir ++ "/BRIEF.md",
        \\## Active
        \\### demo-ui
        \\- **Last:** fixed the cache
        \\### demo-uifork
        \\- **Last:** not this one
    );
    defer inline for (.{ "/integrity/open.md", "/decisions/DR-010-a.md", "/decisions/DR-011-b.md", "/BRIEF.md" }) |f| {
        const z = cStr(alloc, dir ++ f) catch unreachable;
        defer alloc.free(z);
        _ = c.unlink(z.ptr);
    };

    var out = OutputBuffer{ .alloc = alloc };
    defer out.list.deinit(alloc);
    try std.testing.expect(try renderProjectCore(alloc, dir, "demo-ui", true, &out));
    const res = out.list.items;
    try std.testing.expect(std.mem.indexOf(u8, res, "fixed the cache") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "not this one") == null);
    try std.testing.expect(std.mem.indexOf(u8, res, "shader cache goes stale") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "DR-010: demo-ui ships themes precompiled") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "DR-011") == null);
    try std.testing.expect(std.mem.indexOf(u8, res, "1 open scar(s) in other projects") != null);

    var quiet_out = OutputBuffer{ .alloc = alloc };
    defer quiet_out.list.deinit(alloc);
    try std.testing.expect(!(try renderProjectCore(alloc, dir, "nothing-here", true, &quiet_out)));
    try std.testing.expectEqual(@as(usize, 0), quiet_out.list.items.len);
}

test "empty cold vault: renderCoreBlock and rewriteBrief succeed with 0 DRs and 0 session logs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty_vault = try std.fmt.allocPrint(a, "/tmp/test_gr0b_empty_brief_{d}", .{c.getpid()});
    defer {
        inline for (.{ "/BRIEF.md", "/.atlas/gr0b.db", "/.atlas/gr0b.db-wal", "/.atlas/gr0b.db-shm" }) |rel| {
            const f = std.fmt.allocPrint(a, "{s}{s}", .{ empty_vault, rel }) catch unreachable;
            _ = c.unlink((cStr(a, f) catch unreachable).ptr);
        }
    }

    var core_out = OutputBuffer{ .alloc = a };
    try renderCoreBlock(a, empty_vault, &core_out);
    try std.testing.expect(std.mem.indexOf(u8, core_out.list.items, "## Open Integrity Scars (0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, core_out.list.items, "## Recent Accepted Decisions\n- none") != null);

    const stats = try rewriteBrief(a, empty_vault, 14, 60);
    try std.testing.expectEqual(@as(usize, 0), stats.sessions_len);
    try std.testing.expectEqual(@as(usize, 0), stats.active_len);
    try std.testing.expectEqual(@as(usize, 0), stats.dormant_len);
}

test "inferPitfallProject attributes content before storage folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    try @import("schema.zig").ensureSchema(db);
    try common.execSql(db,
        \\INSERT INTO kg_entities(entity_id, entity_type, name, attributes)
        \\VALUES ('decision:DR-312', 'decision', 'Prequential split gate', '{"project":"alpha"}');
    );

    const test_vault = "/tmp/test_gr0b_infer_proj_vault";
    _ = c.mkdir((try cStr(a, test_vault)).ptr, 0o755);
    const cfg_file = test_vault ++ "/config.json";
    try writeFile(a, cfg_file, "{\"containers\":[\"Desktop\",\"Workspace\",\"Labs\"],\"known_projects\":[\"judge-lib\",\"alpha\",\"render-core\"]}");
    config.resetCache();
    defer {
        if (cStr(a, cfg_file)) |cz| _ = c.unlink(cz.ptr) else |_| {}
        config.resetCache();
    }

    // 1. Content repo path overrides unrelated Claude memory storage folder -> "judge-lib"
    const p1 = try inferPitfallProject(
        a,
        db,
        test_vault,
        "CLAUDE-LIVE-179",
        "",
        "signal-factory: judge-lib prequential rule",
        "-Users-dev-Desktop-Workspace-other-repo/signal-factory.md",
        "Repo `~/Desktop/Workspace/judge-lib` — never reuse spent holdout split.",
        "-Users-dev-Desktop-Workspace-other-repo/signal-factory.md",
    );
    try std.testing.expectEqualStrings("judge-lib", p1);

    // 2. SCAR-* open.md header -> "gr0b" and parenthesized path -> "alpha"
    const p2 = try inferPitfallProject(a, db, test_vault, "SCAR-041", "", "PageRank hub bias", "src/locate.zig", "Hub damping required", "gr0b — Zig Spine");
    try std.testing.expectEqualStrings("gr0b", p2);

    const p3 = try inferPitfallProject(a, db, test_vault, "SCAR-042", "", "Pulse NaN guard", "gpu/train.zig", "Check grad norm", "Training Pipeline (Workspace/Labs/alpha)");
    try std.testing.expectEqualStrings("alpha", p3);

    // 3. Cited DR-NNN project attribute in kg_entities -> "alpha"
    const p4 = try inferPitfallProject(a, db, test_vault, "PITFALL-204", "", "Holdout reuse trap", "", "Violates DR-312 pre-registration contract", "pitfall_registry.json");
    try std.testing.expectEqualStrings("alpha", p4);

    // 4. Generic content falls back to Claude project folder -> "render-core"
    const p5 = try inferPitfallProject(
        a,
        db,
        test_vault,
        "CLAUDE-LIVE-999",
        "",
        "Arena slice lifetime",
        "-Users-dev-Desktop-render-core/memory.md",
        "Never return slice allocated on temporary scratch arena.",
        "-Users-dev-Desktop-render-core/memory.md",
    );
    try std.testing.expectEqualStrings("render-core", p5);

    // 5. Cross-project global scar with no single project -> "" (global)
    const p6 = try inferPitfallProject(a, db, test_vault, "SCAR-EXT-001", "", "SQLite WAL busy timeout", "sqlite3_busy_timeout", "Always set busy_timeout >= 3000ms under concurrent writers", "SCARS.md");
    try std.testing.expectEqualStrings("", p6);
}
