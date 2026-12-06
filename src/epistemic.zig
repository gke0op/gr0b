//! epistemic.zig — Epistemic Truth, Temporal Falsification Arc & Delirium Filter for .gr0b
//!
//! Solves the "glorious delirium vs. later truth" problem in RAG/search:
//!   1. Syncs `trajectory_deltas.json` + live session-log audit/retraction scans into
//!      `epistemic_deltas` in `~/.gr0b/.atlas/gr0b.db` and pre-warms their BGE vectors.
//!   2. Distinguishes Epistemic Tiers:
//!      - Active Law (`decisions` without supersession or audit rejection)
//!      - Known Dead-Ends & Scars (`pitfalls`, `epistemic_deltas`, `dream/knowledge/failed_*.md`)
//!      - Verified Execution (`session-logs` with extracted Decisions, Shortcuts, Unverified, & Five-Checks)
//!      - Pre-Execution Speculation (`archived-plans`, `plans` — demoted and explicitly badged)
//!   3. Attaches "WHAT HAPPENED LATER (T2 > T1)" falsification/retraction banners directly to
//!      any earlier session log, DR, or file hit that was later contradicted, retracted, or repaired.
//!   4. Synthesizes a chronological "Epistemic Truth & Temporal Arc" (Oldest Claim -> Later Audit -> Latest State)
//!      at the top of `gr0b search` (both CLI and MCP).

const std = @import("std");
const common = @import("common.zig");
const schema = @import("schema.zig");
const vault_index = @import("vault_index.zig");
const c = common.c;
const OutputBuffer = common.OutputBuffer;

const DeltaRow = struct {
    anchor_type: []const u8,
    anchor_id: []const u8,
    delta_type: []const u8,
    before_agent: []const u8 = "",
    after_agent: []const u8 = "",
    before_session: []const u8 = "",
    after_session: []const u8 = "",
    before_ts: []const u8 = "",
    after_ts: []const u8 = "",
    after_state: []const u8,
    before_quote: []const u8 = "",
    after_quote: []const u8,
};

fn emitDelta(ins_st: *common.SqlStmt, r: DeltaRow) bool {
    ins_st.reset();
    for ([_][]const u8{
        r.anchor_type,   r.anchor_id, r.delta_type, r.before_agent, r.after_agent,  r.before_session,
        r.after_session, r.before_ts, r.after_ts,   r.after_state,  r.before_quote, r.after_quote,
    }, 1..) |s, idx| ins_st.bindStr(@intCast(idx), s);
    return ins_st.stepDone();
}


/// epistemic_deltas and transcript_audit_meta are part of the gr0b.db schema (`schema.zig`, DR-192).
pub fn ensureEpistemicTable(db: ?*c.sqlite3) void {
    schema.ensureSchema(db) catch |err| {
        std.debug.print("[gr0b-epistemic] gr0b.db schema check failed: {s}\n", .{@errorName(err)});
    };
}

fn jsonStrField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return std.mem.trim(u8, v.string, " \t\r\n");
    }
    return "";
}

/// Syncs `~/.gr0b/dream/trajectory_deltas.json` AND live session-log audit/retraction markers
/// into `epistemic_deltas`.
pub fn syncEpistemicDeltas(alloc: std.mem.Allocator, db: ?*c.sqlite3, gr0b_root: []const u8) !usize {
    _ = alloc;
    if (db == null) return 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    ensureEpistemicTable(db);

    const ins_sql =
        \\INSERT OR IGNORE INTO epistemic_deltas
        \\(anchor_type, anchor_id, delta_type, before_agent, after_agent, before_session, after_session, before_timestamp, after_timestamp, after_state, before_quote, after_quote)
        \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12);
    ;
    var ins_st = common.SqlStmt.prepareOpt(db, ins_sql) orelse return 0;
    defer ins_st.deinit();

    var inserted: usize = 0;
    // A failed BEGIN fails the sync: the inserts are not run outside a transaction. The caller
    // reports the error and the next sync catches up (INSERT OR IGNORE).
    try common.execSql(db, "BEGIN IMMEDIATE;");
    var committed = false;
    errdefer if (!committed) common.execSql(db, "ROLLBACK;") catch |err| {
        std.debug.print("[gr0b-epistemic] ROLLBACK failed: {}\n", .{err});
    };

    // 1. Load ~/.gr0b/dream/trajectory_deltas.json if present
    const td_path = try std.fmt.allocPrint(a, "{s}/dream/trajectory_deltas.json", .{gr0b_root});
    if (common.readFileMax(a, td_path, 16 * 1024 * 1024) catch null) |json_bytes| {
        if (std.json.parseFromSlice(std.json.Value, a, json_bytes, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                const root_obj = parsed.value.object;
                const list_keys = [_][]const u8{ "deltas", "contradiction_edges" };
                for (list_keys) |lk| {
                    if (root_obj.get(lk)) |arr_val| {
                        if (arr_val == .array) {
                            for (arr_val.array.items) |item| {
                                if (item != .object) continue;
                                const o = item.object;
                                const a_type = jsonStrField(o, "anchor_type");
                                const a_id = jsonStrField(o, "anchor_id");
                                const d_type = jsonStrField(o, "delta_type");
                                if (a_id.len == 0 or d_type.len == 0) continue;

                                const after_v = jsonStrField(o, "after_verbatim");
                                if (emitDelta(&ins_st, .{
                                    .anchor_type = a_type,
                                    .anchor_id = a_id,
                                    .delta_type = d_type,
                                    .before_agent = jsonStrField(o, "before_agent"),
                                    .after_agent = jsonStrField(o, "after_agent"),
                                    .before_session = jsonStrField(o, "before_session"),
                                    .after_session = jsonStrField(o, "after_session"),
                                    .before_ts = jsonStrField(o, "before_timestamp"),
                                    .after_ts = jsonStrField(o, "after_timestamp"),
                                    .after_state = jsonStrField(o, "after_state"),
                                    .before_quote = jsonStrField(o, "before_quote"),
                                    .after_quote = if (after_v.len > 0) after_v else jsonStrField(o, "after_quote"),
                                })) inserted += 1;
                            }
                        }
                    }
                }
                if (root_obj.get("dr_collisions")) |col_val| if (col_val == .array) {
                    for (col_val.array.items) |item| {
                        if (item != .object) continue;
                        const dr_id = jsonStrField(item.object, "dr_id");
                        const v_title = jsonStrField(item.object, "vault_title");
                        if (dr_id.len == 0 or v_title.len == 0) continue;
                        if (emitDelta(&ins_st, .{ .anchor_type = "dr", .anchor_id = dr_id, .delta_type = "DR_RETRACTION_NOTE", .after_session = dr_id, .after_state = "RETRACTED", .after_quote = v_title })) inserted += 1;
                    }
                };
            }
        } else |_| {}
    }

    if (common.SqlStmt.prepareOpt(db,
        \\SELECT file_name, title, body_content FROM artifacts_fts WHERE category = 'session-logs'
        \\  AND (body_content MATCH '"REJECTED" OR "NOT CONFIRMED" OR "mirage" OR "Lookahead Leakage" OR "retracted" OR "supersedes"');
    )) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        while (st.stepRow()) {
            const fname = st.text(0);
            const stem = if (std.mem.endsWith(u8, fname, ".md")) fname[0 .. fname.len - 3] else fname;
            const title_dr = common.extractDrId(st.text(1));
            var line_it = std.mem.splitScalar(u8, st.text(2), '\n');
            while (line_it.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, " \t\r*-");
                if (line.len < 12 or line.len > 500) continue;
                var hit = false;
                for ([_][]const u8{ "REJECTED", "NOT CONFIRMED", "Lookahead Leakage", "backtest mirage", "claims retracted" }) |m| {
                    if (std.mem.indexOf(u8, line, m) != null) hit = true;
                }
                if (!hit) continue;
                var dr_buf: [16]u8 = undefined;
                if (common.extractUpperDrId(&dr_buf, line) orelse if (title_dr) |td| common.extractUpperDrId(&dr_buf, td) else null) |dr_id| {
                    _ = emitDelta(&ins_st, .{ .anchor_type = "dr", .anchor_id = dr_id, .delta_type = "LIVE_AUDIT_FALSIFICATION", .after_session = stem, .after_ts = if (stem.len >= 10) stem[0..10] else stem, .after_state = "CONTRADICTED_BY_AUDIT", .after_quote = line });
                }
            }
        }
    }

    // 2b. Dynamically discover tombstone/deprecation/retraction DRs from `decisions` and link to earlier sessions
    linkEntityTombstones(a, db, &ins_st) catch |err| {
        std.debug.print("[gr0b-epistemic] linkEntityTombstones warning: {}\n", .{err});
    };

    try common.execSql(db, "COMMIT;");
    committed = true;

    return inserted;
}

fn isTombstoneSubjectStop(w: []const u8) bool {
    return common.inStrListIgnoreCase(&.{
        "and",         "the",    "for",   "with",  "from", "all",  "are", "was", "not",
        "performance", "claims", "claim", "fleet", "wide", "only",
    }, w);
}

fn extractDrFrontmatterDate(body: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    var line_idx: usize = 0;
    while (it.next()) |raw| : (line_idx += 1) {
        if (line_idx > 16) break;
        const t = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, t, "date:")) {
            const val = std.mem.trim(u8, t[5..], " \t\r\"'");
            if (val.len >= 10 and val[4] == '-' and val[7] == '-') {
                return val[0..10];
            }
        }
    }
    return null;
}

/// Dynamically discovers tombstone/deprecation/retraction Decision Records from `decisions` in `artifacts_fts`
/// (titles containing `destroyed`, `disabled`, `deprecated`, `decommissioned`, `claims retracted`),
/// extracts their subject tokens and frontmatter date, and links earlier session logs (`sess_date < dr_date`).
fn linkEntityTombstones(alloc: std.mem.Allocator, db: ?*c.sqlite3, ins_st: *common.SqlStmt) !void {
    const TombstoneRule = struct {
        entity_term: []const u8,
        fts_query: []const u8,
        dr_id: []const u8,
        cutoff_date: []const u8,
        verdict: []const u8,
    };
    var rules: std.ArrayListUnmanaged(TombstoneRule) = .empty;

    var dr_st = common.SqlStmt.prepareOpt(db, "SELECT file_name, title, body_content FROM artifacts_fts WHERE category = 'decisions';") orelse return;
    defer dr_st.deinit();

    const verbs = [_][]const u8{ " destroyed", " disabled", " deprecated", " decommissioned", " claims retracted" };

    while (dr_st.stepRow()) {
        const fname = dr_st.text(0);
        const title = dr_st.text(1);
        const body = dr_st.text(2);

        var dr_buf: [16]u8 = undefined;
        const dr_id = try alloc.dupe(u8, common.extractUpperDrId(&dr_buf, fname) orelse continue);
        const cutoff = try alloc.dupe(u8, extractDrFrontmatterDate(body) orelse continue);

        var verb_pos: ?usize = null;
        for (verbs) |v| if (std.ascii.findIgnoreCase(title, v)) |p| {
            if (verb_pos == null or p < verb_pos.?) verb_pos = p;
        };
        if (verb_pos == null or verb_pos.? < 3) continue;

        const subj_prefix = title[0..verb_pos.?];
        var toks: std.ArrayListUnmanaged([]const u8) = .empty;
        var i: usize = 0;
        while (i < subj_prefix.len and toks.items.len < 2) {
            if (subj_prefix[i] == '(') break;
            while (i < subj_prefix.len and !std.ascii.isAlphanumeric(subj_prefix[i])) : (i += 1) {
                if (subj_prefix[i] == '(') break;
            }
            if (i < subj_prefix.len and subj_prefix[i] == '(') break;
            const start = i;
            while (i < subj_prefix.len and (std.ascii.isAlphanumeric(subj_prefix[i]) or subj_prefix[i] == '-')) : (i += 1) {}
            if (i > start) {
                const w = subj_prefix[start..i];
                if (w.len >= 3 and !isTombstoneSubjectStop(w)) try toks.append(alloc, try alloc.dupe(u8, w));
            }
        }
        if (toks.items.len == 0) continue;

        const entity_term = if (toks.items.len >= 2) try std.fmt.allocPrint(alloc, "{s}-{s}", .{ toks.items[0], toks.items[1] }) else try alloc.dupe(u8, toks.items[0]);
        const fts_query = if (toks.items.len >= 2) try std.fmt.allocPrint(alloc, "\"{s}\" AND \"{s}\"", .{ toks.items[0], toks.items[1] }) else try std.fmt.allocPrint(alloc, "\"{s}\"", .{toks.items[0]});
        const verdict = try std.fmt.allocPrint(alloc, "{s} ({s}): {s}", .{ dr_id, cutoff, title });
        try rules.append(alloc, .{ .entity_term = entity_term, .fts_query = fts_query, .dr_id = dr_id, .cutoff_date = cutoff, .verdict = verdict });
    }

    var st = common.SqlStmt.prepareOpt(db, "SELECT file_name FROM artifacts_fts WHERE category = 'session-logs' AND artifacts_fts MATCH ?1;") orelse return;
    defer st.deinit();

    for (rules.items) |r| {
        st.reset();
        st.bindStr(1, r.fts_query);
        while (st.stepRow()) {
            const fname = st.text(0);
            const stem = if (std.mem.endsWith(u8, fname, ".md")) fname[0 .. fname.len - 3] else fname;
            if (stem.len >= 10 and std.mem.order(u8, stem[0..10], r.cutoff_date) == .lt) {
                _ = emitDelta(ins_st, .{ .anchor_type = "entity", .anchor_id = r.entity_term, .delta_type = "LATER_TOMBSTONED_BY_DR", .before_session = try alloc.dupe(u8, stem), .after_session = r.dr_id, .before_ts = stem[0..10], .after_ts = r.cutoff_date, .after_state = "RETRACTED", .after_quote = r.verdict });
            }
        }
    }
}

/// Extracts a clean, complete clause title from a scar or pitfall body without cutting on
/// decimal points (`0.02`, `zig 0.15.2`), dotfiles (`~/.cache`, `.git/index.lock`), filenames
/// (`build.zig`, `Predict.fun`), or leading item numbers (`34: ...`).
pub fn extractCleanScarTitle(raw_body: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw_body, " \t\r\n");
    if (std.mem.startsWith(u8, s, "**")) s = std.mem.trimStart(u8, s[2..], " \t");
    if (s.len == 0) return s;

    // Strip leading numeric item labels like "34: " before scanning for the clause separator.
    {
        var d: usize = 0;
        while (d < s.len and d < 5 and std.ascii.isDigit(s[d])) : (d += 1) {}
        if (d > 0 and d + 1 < s.len and s[d] == ':' and s[d + 1] == ' ') {
            s = std.mem.trimStart(u8, s[d + 2 ..], " \t");
            if (std.mem.startsWith(u8, s, "**")) s = std.mem.trimStart(u8, s[2..], " \t");
        }
    }
    if (s.len == 0) return s;
    const min_end: usize = @min(s.len, 15);
    var best_end: usize = s.len;

    const multi_seps = [_][]const u8{ " — ", " - ", "; " };
    for (multi_seps) |sep| {
        if (std.mem.indexOfPos(u8, s, min_end, sep)) |p| {
            if (p < best_end) best_end = p;
        }
    }

    var idx: usize = min_end;
    while (idx + 1 < s.len and idx < best_end) : (idx += 1) {
        if ((s[idx] == ':' or s[idx] == '.') and s[idx + 1] == ' ') {
            // Do not split on zsh modifiers like "$sha:r" or path/URL colons.
            if (s[idx] == ':' and idx > 0 and (s[idx - 1] == '$' or s[idx - 1] == '/')) continue;
            best_end = idx;
            break;
        }
    }

    var candidate = if (best_end < s.len and best_end <= 125)
        s[0..best_end]
    else
        clipWords(s, 105);

    // Strip any markdown bold closure `**` inside or at the end of the title.
    if (std.mem.indexOf(u8, candidate, "**")) |bpos| {
        if (bpos >= min_end) candidate = candidate[0..bpos];
    }
    candidate = std.mem.trimEnd(u8, candidate, " \t\r\n*:-;");

    // Avoid dangling open parenthesis `(point` at the end of a title.
    var open_parens: isize = 0;
    var last_open: usize = 0;
    for (candidate, 0..) |ch, ci| {
        if (ch == '(') {
            if (open_parens == 0) last_open = ci;
            open_parens += 1;
        } else if (ch == ')') {
            if (open_parens > 0) open_parens -= 1;
        }
    }
    if (open_parens > 0) {
        if (std.mem.indexOfScalarPos(u8, s, candidate.len, ')')) |close_idx| {
            if (close_idx + 1 <= 125) {
                candidate = s[0 .. close_idx + 1];
            } else if (last_open >= min_end) {
                candidate = std.mem.trimEnd(u8, candidate[0..last_open], " \t*:-;");
            }
        } else if (last_open >= min_end) {
            candidate = std.mem.trimEnd(u8, candidate[0..last_open], " \t*:-;");
        }
    }
    return candidate;
}


pub const EpistemicBadge = struct {
    tier_label: []const u8,
    rank_weight: f64,
    is_speculative: bool = false,
    is_dead_end: bool = false,
    is_falsified: bool = false,
};

pub fn classifyArtifactEpistemicTier(
    category: []const u8,
    file_name: []const u8,
    is_superseded: bool,
    has_audit_rejection: bool,
) EpistemicBadge {
    if (std.mem.eql(u8, category, "archived-plans") or std.mem.eql(u8, category, "plans")) {
        return .{ .tier_label = "[plan, not an outcome]", .rank_weight = 0.38, .is_speculative = true };
    }
    if (std.mem.eql(u8, category, "dream")) {
        if (std.mem.startsWith(u8, file_name, "failed_")) {
            return .{ .tier_label = "[dead end, do not retry]", .rank_weight = 0.85, .is_dead_end = true, .is_falsified = true };
        }
        if (std.mem.startsWith(u8, file_name, "theorem_")) return .{ .tier_label = "[verified theorem]", .rank_weight = 1.40 };
        return .{ .tier_label = "[dream note]", .rank_weight = 0.85 };
    }
    if (std.mem.eql(u8, category, "decisions")) {
        if (has_audit_rejection and is_superseded) {
            return .{ .tier_label = "[superseded, rejected by a later audit]", .rank_weight = 0.45, .is_dead_end = true, .is_falsified = true };
        }
        if (has_audit_rejection) return .{ .tier_label = "[qualified by a later audit, see below]", .rank_weight = 0.65, .is_falsified = true };
        if (is_superseded) return .{ .tier_label = "[superseded]", .rank_weight = 0.50 };
        return .{ .tier_label = "[active]", .rank_weight = 1.55 };
    }
    if (std.mem.eql(u8, category, "integrity")) return .{ .tier_label = "[integrity]", .rank_weight = 1.60, .is_falsified = true };
    if (std.mem.eql(u8, category, "session-logs")) {
        if (has_audit_rejection) return .{ .tier_label = "[later retracted or rejected by audit]", .rank_weight = 0.75, .is_falsified = true };
        return .{ .tier_label = "", .rank_weight = 1.25 };
    }
    return .{ .tier_label = "", .rank_weight = 1.0 };
}

pub const SessionEpistemicDigest = struct {
    decision_line: []const u8 = "",
    shortcut_line: []const u8 = "",
    unverified_line: []const u8 = "",
    five_checks_flag: []const u8 = "",
};

fn extractFirstMeaningfulBullet(alloc: std.mem.Allocator, section_body: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, section_body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r*-");
        if (line.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(line, "none") or std.mem.startsWith(u8, line, "none ")) continue;
        if (std.mem.startsWith(u8, line, "— or,")) continue;
        if (std.mem.startsWith(u8, line, "claims made this session")) continue;
        const clip = utf8Prefix(line, 220);
        return try alloc.dupe(u8, clip);
    }
    return "";
}

/// Parses a `.gr0b` session log body to surface its `Key decisions made`, `Shortcuts taken`,
/// `Unverified`, and any non-clean `Five checks` flags so search never hides caveats.
pub fn extractSessionEpistemicDigest(alloc: std.mem.Allocator, body: []const u8) !SessionEpistemicDigest {
    var digest = SessionEpistemicDigest{};
    if (body.len == 0) return digest;

    const Section = enum { other, decisions, shortcuts, unverified, five_checks };
    var cur: Section = .other;

    var dec_buf = OutputBuffer{ .alloc = alloc };
    defer dec_buf.deinit();
    var short_buf = OutputBuffer{ .alloc = alloc };
    defer short_buf.deinit();
    var unv_buf = OutputBuffer{ .alloc = alloc };
    defer unv_buf.deinit();
    var fc_buf = OutputBuffer{ .alloc = alloc };
    defer fc_buf.deinit();

    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "## ")) {
            const h = line[3..];
            if (std.mem.startsWith(u8, h, "Key decisions")) {
                cur = .decisions;
            } else if (std.mem.startsWith(u8, h, "Shortcuts taken")) {
                cur = .shortcuts;
            } else if (std.mem.startsWith(u8, h, "Unverified")) {
                cur = .unverified;
            } else if (std.mem.startsWith(u8, h, "Five checks")) {
                cur = .five_checks;
            } else {
                cur = .other;
            }
            continue;
        }
        switch (cur) {
            .decisions => {
                try dec_buf.writeAll(line);
                try dec_buf.writeByte('\n');
            },
            .shortcuts => {
                try short_buf.writeAll(line);
                try short_buf.writeByte('\n');
            },
            .unverified => {
                try unv_buf.writeAll(line);
                try unv_buf.writeByte('\n');
            },
            .five_checks => {
                if (line.len > 0 and !std.mem.startsWith(u8, line, "(replace")) {
                    try fc_buf.writeAll(line);
                    try fc_buf.writeByte('\n');
                }
            },
            .other => {},
        }
    }

    digest.decision_line = try extractFirstMeaningfulBullet(alloc, dec_buf.list.items);
    digest.shortcut_line = try extractFirstMeaningfulBullet(alloc, short_buf.list.items);
    digest.unverified_line = try extractFirstMeaningfulBullet(alloc, unv_buf.list.items);

    const fc_raw = std.mem.trim(u8, fc_buf.list.items, " \t\r\n");
    if (fc_raw.len > 0) {
        const clean_canonical = "court: clean | future: clean | answer key: clean | swallow: clean | narrowing: clean";
        if (!std.mem.eql(u8, fc_raw, clean_canonical)) {
            digest.five_checks_flag = try alloc.dupe(u8, utf8Prefix(fc_raw, 220));
        }
    }
    return digest;
}

pub fn extractDrIdFromText(text: []const u8) ?[]const u8 {
    return common.extractDrId(text);
}

/// IDs (pitfalls, deltas) already printed in one search, so the same pitfall isn't repeated under every hit.
pub const SeenIds = struct {
    arena: std.heap.ArenaAllocator,
    set: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(parent: std.mem.Allocator) SeenIds {
        return .{ .arena = std.heap.ArenaAllocator.init(parent) };
    }
    pub fn deinit(self: *SeenIds) void {
        self.arena.deinit();
    }
    pub fn has(self: *const SeenIds, id: []const u8) bool {
        return self.set.contains(id);
    }
    pub fn add(self: *SeenIds, id: []const u8) !void {
        if (self.set.contains(id)) return;
        const a = self.arena.allocator();
        try self.set.put(a, try a.dupe(u8, id), {});
    }
};

/// The part of `text` after a leading copy of `title` (pitfall bodies often open by restating it,
/// wrapped in `**`), or `text` unchanged.
pub fn afterTitle(text: []const u8, title: []const u8) []const u8 {
    const lead = std.mem.trimStart(u8, text, " *`");
    if (title.len == 0 or !std.mem.startsWith(u8, lead, title)) return text;
    // A title stored truncated mid-word must not cut the body mid-word too.
    if (lead.len > title.len) {
        const next = lead[title.len..];
        const sep = std.mem.indexOfScalar(u8, " *:-`", next[0]) != null or std.mem.startsWith(u8, next, "\u{2014}");
        if (!sep) return text;
    }
    var rest = std.mem.trim(u8, lead[title.len..], " *:-");
    if (std.mem.startsWith(u8, rest, "\u{2014}")) rest = std.mem.trim(u8, rest["\u{2014}".len..], " ");
    return rest;
}

test "afterTitle drops a restated title only at a word boundary" {
    try std.testing.expectEqualStrings("`f` was on by default", afterTitle("**Cascade on**: `f` was on by default", "Cascade on"));
    try std.testing.expectEqualStrings("A headline inverted", afterTitle("A headline inverted", "A headline invert"));
    try std.testing.expectEqualStrings("wired into build.zig's list", afterTitle("wired into build.zig's list", "wired into build"));
    try std.testing.expectEqualStrings("unrelated body", afterTitle("unrelated body", "Title"));
    try std.testing.expectEqualStrings("next", afterTitle("Title \u{2014} next", "Title"));
}

/// At most `max` bytes of `text`, never ending inside a UTF-8 sequence.
pub fn utf8Prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// `text` cut to at most `max` bytes at the last space, so words and UTF-8 sequences stay whole;
/// a single long token is cut at a character boundary instead.
pub fn clipWords(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var cut = std.mem.lastIndexOfScalar(u8, text[0..max], ' ') orelse return utf8Prefix(text, max);
    if (std.mem.lastIndexOfScalar(u8, text[0..cut], '(')) |lp| {
        if (lp + 32 >= cut and std.mem.indexOfScalarPos(u8, text[0..cut], lp, ')') == null) {
            if (lp > 0) cut = lp;
        }
    }
    return std.mem.trimEnd(u8, text[0..cut], " ,;:");
}

/// Writes `prefix` + `text` clipped to `max` with " ..." when cut, and a newline.
fn printClipped(out: anytype, prefix: []const u8, text: []const u8, max: usize) !void {
    const clip = clipWords(text, max);
    try out.print("{s}{s}{s}\n", .{ prefix, clip, if (clip.len < text.len) " ..." else "" });
}

test "clipWords keeps whole words" {
    try std.testing.expectEqualStrings("short", clipWords("short", 10));
    try std.testing.expectEqualStrings("one two", clipWords("one two three", 9));
    try std.testing.expectEqualStrings("unb", clipWords("unbroken", 3));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xc3\xa9", 2));
}

/// One keyword hit, shared by `gr0b search` and MCP `gr0b_search`.
pub const SearchHit = struct {
    rel_path: []const u8,
    file_name: []const u8,
    category: []const u8,
    title: []const u8,
    summary: []const u8,
    snip: []const u8,
    body: []const u8,
    superseded_by: []const u8,
    badge: EpistemicBadge,
};

/// Heading with status, path, what happened later, a session log's digest, and the FTS snippet
/// only when it says more than the title.
pub fn writeSearchHit(alloc: std.mem.Allocator, db: ?*c.sqlite3, hit: SearchHit, seen: ?*SeenIds, out: anytype) !void {
    const title = if (hit.title.len > 0) hit.title else hit.file_name;
    if (seen) |sn| try sn.add(hit.rel_path);
    if (hit.superseded_by.len > 0) {
        try out.print("## {s} ⚠️ [SUPERSEDED by {s}]\n", .{ title, hit.superseded_by });
    } else if (hit.badge.tier_label.len > 0) {
        try out.print("## {s} {s}\n", .{ title, hit.badge.tier_label });
    } else {
        try out.print("## {s}\n", .{title});
    }
    try out.print("{s}\n", .{hit.rel_path});

    _ = appendLaterOutcomesForEntity(alloc, db, hit.category, hit.file_name, seen, out) catch |err| blk: {
        std.debug.print("[gr0b-search] later outcomes for {s} failed: {s}\n", .{ hit.file_name, @errorName(err) });
        break :blk false;
    };

    var has_digest = false;
    if (std.mem.eql(u8, hit.category, "session-logs")) {
        if (extractSessionEpistemicDigest(alloc, hit.body)) |d| {
            has_digest = d.decision_line.len + d.shortcut_line.len + d.unverified_line.len + d.five_checks_flag.len > 0;
            defer {
                if (d.decision_line.len > 0) alloc.free(d.decision_line);
                if (d.shortcut_line.len > 0) alloc.free(d.shortcut_line);
                if (d.unverified_line.len > 0) alloc.free(d.unverified_line);
                if (d.five_checks_flag.len > 0) alloc.free(d.five_checks_flag);
            }
            if (d.decision_line.len > 0) try printClipped(out, "  decision: ", d.decision_line, 140);
            if (d.shortcut_line.len > 0) try printClipped(out, "  shortcut: ", d.shortcut_line, 140);
            if (d.unverified_line.len > 0) try printClipped(out, "  unverified: ", d.unverified_line, 140);
            if (d.five_checks_flag.len > 0) try printClipped(out, "  five checks: ", d.five_checks_flag, 140);
        } else |_| {}
    }

    const raw_snip = if (hit.snip.len > 0) hit.snip else hit.summary;
    var buf: [600]u8 = undefined;
    var n: usize = 0;
    for (raw_snip) |ch| {
        if (n == buf.len) break;
        buf[n] = if (ch == '\n' or ch == '\r') ' ' else ch;
        n += 1;
    }
    const snip = std.mem.trim(u8, buf[0..n], " ");
    // A session's digest says more than its keyword snippet.
    if (!has_digest and snip.len > 0 and !snippetRepeatsTitle(snip, title)) {
        try printClipped(out, "  > ", snip, 140);
    }
    try out.writeAll("\n");
}

/// True when the snippet, with FTS `[...]` highlight brackets removed, contains the title's opening.
fn snippetRepeatsTitle(snip: []const u8, title: []const u8) bool {
    var plain: [600]u8 = undefined;
    var n: usize = 0;
    for (snip) |ch| {
        if (ch == '[' or ch == ']') continue;
        plain[n] = ch;
        n += 1;
    }
    const head = title[0..@min(title.len, 32)];
    return head.len > 0 and std.ascii.findIgnoreCase(plain[0..n], head) != null;
}

/// Checks if a DR or session stem has any later falsification / audit rejection / retraction
/// in `epistemic_deltas` or `pitfalls`, and appends the warning lines to `out`.
pub fn appendLaterOutcomesForEntity(
    alloc: std.mem.Allocator,
    db: ?*c.sqlite3,
    category: []const u8,
    file_name: []const u8,
    seen: ?*SeenIds,
    out: anytype,
) !bool {
    if (db == null) return false;
    ensureEpistemicTable(db);
    var found_any = false;

    if (std.mem.eql(u8, category, "decisions")) {
        var dr_buf: [16]u8 = undefined;
        if (common.extractUpperDrId(&dr_buf, file_name)) |dr_id| {
            if (common.SqlStmt.prepareOpt(db, "SELECT delta_type, after_session, after_state, after_quote FROM epistemic_deltas WHERE anchor_id = ?1 ORDER BY after_timestamp DESC LIMIT 3;")) |*st_v| {
                var st = st_v.*;
                defer st.deinit();
                st.bindStr(1, dr_id);
                while (st.stepRow()) {
                    try out.print("  later ({s}, {s} -> {s}): {s}\n", .{ st.text(1), st.text(0), st.text(2), clipWords(st.text(3), 160) });
                    found_any = true;
                }
            }

            const like_dr = try std.fmt.allocPrint(alloc, "%{s}%", .{dr_id});
            defer alloc.free(like_dr);
            if (common.SqlStmt.prepareOpt(db, "SELECT pitfall_id, title, failure_point FROM pitfalls WHERE target_anchor LIKE ?1 OR title LIKE ?1 LIMIT 2;")) |*pst_v| {
                var pst = pst_v.*;
                defer pst.deinit();
                pst.bindStr(1, like_dr);
                while (pst.stepRow()) {
                    const pid = pst.text(0);
                    if (seen) |sn| {
                        if (sn.has(pid)) continue;
                        try sn.add(pid);
                    }
                    const ptitle = pst.text(1);
                    const rest = afterTitle(pst.text(2), ptitle);
                    const t_clip = clipWords(ptitle, 160);
                    const r_clip = if (t_clip.len < ptitle.len) "" else clipWords(rest, 200 - t_clip.len);
                    if (r_clip.len > 0) {
                        try out.print("  pitfall {s}: {s}: {s}{s}\n", .{ pid, t_clip, r_clip, if (r_clip.len < rest.len) " ..." else "" });
                    } else {
                        try out.print("  pitfall {s}: {s}{s}\n", .{ pid, t_clip, if (t_clip.len < ptitle.len) " ..." else "" });
                    }
                    found_any = true;
                }
            }
        }
    } else if (std.mem.eql(u8, category, "session-logs")) {
        const stem = if (std.mem.endsWith(u8, file_name, ".md")) file_name[0 .. file_name.len - 3] else file_name;
        if (common.SqlStmt.prepareOpt(db, "SELECT anchor_id, delta_type, after_session, after_state, after_quote FROM epistemic_deltas WHERE before_session = ?1 AND after_session != ?1 ORDER BY after_timestamp DESC LIMIT 3;")) |*st_v| {
            var st = st_v.*;
            defer st.deinit();
            st.bindStr(1, stem);
            while (st.stepRow()) {
                try out.print("  later on {s} ({s}, {s} -> {s}): {s}\n", .{ st.text(0), st.text(2), st.text(1), st.text(3), clipWords(st.text(4), 160) });
                found_any = true;
            }
        }
    }

    return found_any;
}

pub fn hasNegativeEpistemicDelta(db: ?*c.sqlite3, category: []const u8, file_name: []const u8) bool {
    if (db == null) return false;
    var dr_buf: [16]u8 = undefined;
    const is_dec = std.mem.eql(u8, category, "decisions");
    if (!is_dec and !std.mem.eql(u8, category, "session-logs")) return false;
    const key = if (is_dec) (common.extractUpperDrId(&dr_buf, file_name) orelse return false) else if (std.mem.endsWith(u8, file_name, ".md")) file_name[0 .. file_name.len - 3] else file_name;
    const sql = if (is_dec)
        "SELECT 1 FROM epistemic_deltas WHERE anchor_id = ?1 AND after_state IN ('CONTRADICTED_BY_AUDIT', 'RETRACTED', 'ABANDONED_DEAD_END') LIMIT 1;"
    else
        "SELECT 1 FROM epistemic_deltas WHERE before_session = ?1 AND after_session != ?1 AND after_state IN ('CONTRADICTED_BY_AUDIT', 'RETRACTED', 'ABANDONED_DEAD_END') LIMIT 1;";
    var st = common.SqlStmt.prepareOpt(db, sql) orelse return false;
    defer st.deinit();
    st.bindStr(1, key);
    return st.stepRow();
}


fn buildFts5OrQuery(alloc: std.mem.Allocator, raw_query: []const u8) ![]const u8 {
    var out = OutputBuffer{ .alloc = alloc };
    var count: usize = 0;
    var i: usize = 0;
    while (i < raw_query.len and count < 14) {
        while (i < raw_query.len and !(std.ascii.isAlphanumeric(raw_query[i]) or raw_query[i] == '_' or raw_query[i] == '-')) : (i += 1) {}
        const start = i;
        while (i < raw_query.len and (std.ascii.isAlphanumeric(raw_query[i]) or raw_query[i] == '_' or raw_query[i] == '-')) : (i += 1) {}
        if (i > start) {
            const tok = raw_query[start..i];
            if (tok.len >= 2) {
                if (count > 0) try out.writeAll(" OR ");
                try out.writeByte('"');
                try out.writeAll(tok);
                try out.writeAll("\"*");
                count += 1;
            }
        }
    }
    return out.list.toOwnedSlice(alloc);
}

/// English function words; excluded when counting how much of a query a hit covers.
const STOPWORDS = [_][]const u8{
    "a",     "an",     "the",   "and",   "or",     "of",    "to",    "in",   "on",    "for",
    "with",  "by",     "at",    "from",  "is",     "are",   "was",   "were", "be",    "been",
    "being", "it",     "its",   "this",  "that",   "these", "those", "as",   "how",   "what",
    "why",   "when",   "where", "who",   "whom",   "which", "do",    "does", "did",   "done",
    "we",    "i",      "you",   "he",    "she",    "they",  "them",  "our",  "my",    "your",
    "their", "should", "can",   "could", "would",  "will",  "shall", "may",  "might", "must",
    "not",   "no",     "about", "into",  "than",   "then",  "so",    "if",   "but",   "there",
    "here",  "over",   "under", "up",    "down",   "out",   "also",  "just", "only",  "very",
    "any",   "all",    "some",  "each",  "other",  "such",  "own",   "same", "too",   "more",
    "most",  "has",    "have",  "had",   "having", "am",    "me",    "us",   "him",   "her",
    "his",   "hers",   "ours",  "yours", "theirs", "whats",
};

/// The query's content words: 2+ characters, not stopwords, lowercased, each once.
pub fn contentWords(alloc: std.mem.Allocator, query: []const u8) ![]const []const u8 {
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    while (i < query.len) {
        while (i < query.len and !(std.ascii.isAlphanumeric(query[i]) or query[i] == '_' or query[i] == '-')) : (i += 1) {}
        const start = i;
        while (i < query.len and (std.ascii.isAlphanumeric(query[i]) or query[i] == '_' or query[i] == '-')) : (i += 1) {}
        const tok = query[start..i];
        if (tok.len < 2 or common.inStrListIgnoreCase(&STOPWORDS, tok) or common.inStrListIgnoreCase(words.items, tok)) continue;
        try words.append(alloc, try std.ascii.allocLowerString(alloc, tok));
    }
    return words.toOwnedSlice(alloc);
}

/// Share of `words` that start a word somewhere in `parts` (case-insensitive prefix, like the
/// FTS query's `"word"*`).
pub fn wordCoverage(words: []const []const u8, parts: []const []const u8) f64 {
    if (words.len == 0) return 1;
    var found: usize = 0;
    for (words) |w| {
        for (parts) |p| {
            if (startsWordIn(p, w)) {
                found += 1;
                break;
            }
        }
    }
    return @as(f64, @floatFromInt(found)) / @as(f64, @floatFromInt(words.len));
}

fn startsWordIn(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, from, word)) |at| {
        if (at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) return true;
        from = at + 1;
    }
    return false;
}

test "contentWords and wordCoverage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const words = try contentWords(arena.allocator(), "How do we bake Sourdough at home, sourdough?");
    try std.testing.expectEqual(@as(usize, 3), words.len);
    try std.testing.expectEqualStrings("bake", words[0]);
    const parts = [_][]const u8{ "Sourdoughs rise", "baked at home" };
    try std.testing.expectEqual(@as(f64, 1), wordCoverage(words, &parts));
    const partial = [_][]const u8{"homebaked bread"};
    try std.testing.expectEqual(@as(f64, 1.0 / 3.0), wordCoverage(words, &partial));
}

/// Unified in-process Epistemic + FTS5 BM25 search over `~/.gr0b/.atlas/gr0b.db`.
/// Used by `gr0b search` CLI so CLI and MCP share identical Epistemic Tiering, Radar, WHAT HAPPENED LATER banners,
/// Session Log Anatomy digests, and KG link enrichment.
pub fn renderEpistemicVaultSearch(
    parent_alloc: std.mem.Allocator,
    db_path: []const u8,
    raw_query: []const u8,
    category: []const u8,
    max_results: usize,
    out: *OutputBuffer,
) !void {
    var arena = std.heap.ArenaAllocator.init(parent_alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var cat_resolved = std.mem.trim(u8, category, " \t\r\n");
    if (cat_resolved.len == 0 or std.ascii.eqlIgnoreCase(cat_resolved, "all")) {
        cat_resolved = "all";
    } else if (std.ascii.eqlIgnoreCase(cat_resolved, "sessions") or std.ascii.eqlIgnoreCase(cat_resolved, "session")) {
        cat_resolved = "session-logs";
    } else if (std.ascii.eqlIgnoreCase(cat_resolved, "knowledge")) {
        cat_resolved = "docs";
    }

    const fts_expr = try buildFts5OrQuery(alloc, raw_query);
    if (fts_expr.len == 0) {
        try out.print("ERROR: Query '{s}' contained no searchable tokens.\n", .{raw_query});
        return;
    }

    if (std.fs.path.dirname(db_path)) |atlas_dir| {
        if (std.fs.path.dirname(atlas_dir)) |vault_dir| {
            vault_index.ensureFresh(alloc, vault_dir) catch {};
        }
    }
    if (!common.fileExists(alloc, db_path)) {
        try out.print("# Search '{s}' ({s}, 0 keyword hits)\n\nNothing matched.\n", .{ raw_query, cat_resolved });
        return;
    }

    const db = common.openSqlite(alloc, db_path, 10000) catch {
        try out.writeAll("ERROR: Database not available.\n");
        return;
    };
    defer _ = c.sqlite3_close(db);
    schema.ensureSchema(db) catch {};

    const min_cov: f64 = if (c.getenv("GR0B_SEARCH_MIN_COVERAGE")) |v| (std.fmt.parseFloat(f64, std.mem.span(v)) catch 0.5) else 0.5;
    const content_words = try contentWords(alloc, raw_query);

    const filter_by_cat = !std.ascii.eqlIgnoreCase(cat_resolved, "all");
    const sel_head =
        "SELECT rel_path, file_name, category, title, summary, " ++ "snippet(artifacts_fts, 6, '[', ']', '...', 18) AS snip, " ++ "bm25(artifacts_fts, 8.0, 6.0, 2.0, 5.0, 4.0, 3.0, 1.0) AS score, body_content " ++ "FROM artifacts_fts WHERE artifacts_fts MATCH ?";
    const sql = if (filter_by_cat) sel_head ++ " AND category = ? ORDER BY score ASC LIMIT ?" else sel_head ++ " AND category <> 'archived-plans' ORDER BY score ASC LIMIT ?";

    var stmt = common.SqlStmt.prepareOpt(db, sql) orelse {
        try out.writeAll("ERROR searching gr0b.db: failed to prepare statement\n");
        return;
    };
    defer stmt.deinit();

    const cand_limit: i64 = @intCast(@max(max_results * 3, 30));
    stmt.bindStr(1, fts_expr);
    if (filter_by_cat) {
        stmt.bindStr(2, cat_resolved);
        stmt.bindInt(3, cand_limit);
    } else {
        stmt.bindInt(2, cand_limit);
    }

    const Row = struct {
        rel_path: []const u8,
        file_name: []const u8,
        category: []const u8,
        title: []const u8,
        summary: []const u8,
        snip: []const u8,
        body: []const u8,
        score: f64,
        epistemic_score: f64,
        is_superseded: bool,
        superseded_by: []const u8,
        badge: EpistemicBadge,
    };
    var rows: std.ArrayListUnmanaged(Row) = .empty;

    while (stmt.stepRow()) {
        const rel_p = try alloc.dupe(u8, stmt.text(0));
        const fname = try alloc.dupe(u8, stmt.text(1));
        const cat = try alloc.dupe(u8, stmt.text(2));
        const title = try alloc.dupe(u8, stmt.text(3));
        const summary = try alloc.dupe(u8, stmt.text(4));
        const snip = try alloc.dupe(u8, stmt.text(5));
        const raw_bm25 = stmt.float(6);
        const body_col = stmt.text(7);
        if (min_cov > 0 and content_words.len > 0) {
            const parts = [_][]const u8{ title, summary, body_col };
            if (wordCoverage(content_words, &parts) < min_cov) continue;
        }
        const body_clip = try alloc.dupe(u8, body_col[0..@min(body_col.len, 8192)]);

        var is_sup = false;
        var sup_by: []const u8 = "";
        if (std.mem.eql(u8, cat, "decisions")) {
            var dr_buf: [16]u8 = undefined;
            if (common.extractUpperDrId(&dr_buf, fname)) |dr_id| {
                const check_eid = try std.fmt.allocPrint(alloc, "decision:{s}", .{dr_id});
                if (common.SqlStmt.prepareOpt(db, "SELECT subject_id FROM kg_edges WHERE predicate = 'supersedes' AND object_id = ?1 AND valid_until = 2147483647 LIMIT 1")) |*sup_v| {
                    var sup_stmt = sup_v.*;
                    defer sup_stmt.deinit();
                    sup_stmt.bindStr(1, check_eid);
                    if (sup_stmt.stepRow()) {
                        is_sup = true;
                        sup_by = try alloc.dupe(u8, sup_stmt.text(0));
                    }
                }
            }
        }
        const has_neg = hasNegativeEpistemicDelta(db, cat, fname);
        const badge = classifyArtifactEpistemicTier(cat, fname, is_sup, has_neg);
        const ep_score = raw_bm25 * badge.rank_weight;

        try rows.append(alloc, .{
            .rel_path = rel_p,
            .file_name = fname,
            .category = cat,
            .title = title,
            .summary = summary,
            .snip = snip,
            .body = body_clip,
            .score = raw_bm25,
            .epistemic_score = ep_score,
            .is_superseded = is_sup,
            .superseded_by = sup_by,
            .badge = badge,
        });
    }

    const RowSort = struct {
        fn lessThan(_: void, a: Row, b: Row) bool {
            return a.epistemic_score < b.epistemic_score;
        }
    };
    std.mem.sort(Row, rows.items, {}, RowSort.lessThan);
    const show_count = @min(rows.items.len, max_results);

    try out.print("# Search '{s}' ({s}, {d} keyword hits)\n\n", .{ raw_query, cat_resolved, show_count });

    var seen = SeenIds.init(alloc);
    defer seen.deinit();

    for (rows.items[0..show_count]) |r| {
        try writeSearchHit(alloc, db, .{
            .rel_path = r.rel_path,
            .file_name = r.file_name,
            .category = r.category,
            .title = r.title,
            .summary = r.summary,
            .snip = r.snip,
            .body = r.body,
            .superseded_by = if (r.is_superseded) r.superseded_by else "",
            .badge = r.badge,
        }, &seen, out);
    }

    if (show_count == 0) try out.writeAll("Nothing matched.\n");
}

/// The semantic block after the keyword hits; with no keyword hits it says what the block is,
/// or that nothing matched at all. Shared by `gr0b search` and MCP `gr0b_search`.
pub fn writeSemanticTail(out: anytype, keyword_hits: usize, semantic: []const u8) !void {
    if (keyword_hits == 0) {
        if (semantic.len == 0) return out.writeAll("Nothing matched.\n");
        try out.writeAll("No keyword hits. Anything below is only similar in meaning and may be unrelated.\n\n");
    }
    try out.writeAll(semantic);
}

test "extractSessionEpistemicDigest: extracts decisions, shortcuts, unverified, and non-clean five checks" {
    const alloc = std.testing.allocator;
    const sample =
        \\# Session — 2026-10-17 01:01
        \\
        \\## What was worked on
        \\- Built Jupiter cyclone shader.
        \\
        \\## Key decisions made
        \\- Retracted DR-072 static image warp in favor of 2D QG solver.
        \\
        \\## Files changed
        \\- themes/Jupiter_North_Pole.zig
        \\
        \\## Shortcuts taken
        \\- Baked a 1024x1024 static photograph as the visual source · left in, flagged
        \\
        \\## Unverified
        \\- 60fps timing on dual-display setups
        \\
        \\## Five checks
        \\court: clean | future: clean | answer key: FAIL — Shortcuts line 1 | swallow: clean | narrowing: clean
        \\
        \\## Open threads / next steps
        \\- Replace with QG solver.
    ;

    const d = try extractSessionEpistemicDigest(alloc, sample);
    defer {
        if (d.decision_line.len > 0) alloc.free(d.decision_line);
        if (d.shortcut_line.len > 0) alloc.free(d.shortcut_line);
        if (d.unverified_line.len > 0) alloc.free(d.unverified_line);
        if (d.five_checks_flag.len > 0) alloc.free(d.five_checks_flag);
    }

    try std.testing.expectEqualStrings("Retracted DR-072 static image warp in favor of 2D QG solver.", d.decision_line);
    try std.testing.expectEqualStrings("Baked a 1024x1024 static photograph as the visual source · left in, flagged", d.shortcut_line);
    try std.testing.expectEqualStrings("60fps timing on dual-display setups", d.unverified_line);
    try std.testing.expect(std.mem.indexOf(u8, d.five_checks_flag, "answer key: FAIL") != null);
}

test "extractCleanScarTitle: preserves decimal numbers, dotfiles, filenames, and strips item numbers" {
    try std.testing.expectEqualStrings(
        "an arm can be armed",
        extractCleanScarTitle("34: an arm can be armed — C2 blind"),
    );
    try std.testing.expectEqualStrings(
        "zig 0.15.2 cannot link Darwin libc",
        extractCleanScarTitle("zig 0.15.2 cannot link Darwin libc — per-file"),
    );
    try std.testing.expectEqualStrings(
        "Never delete ~/.cache/zig/o alone",
        extractCleanScarTitle("Never delete ~/.cache/zig/o alone: orphaned manifests"),
    );
    try std.testing.expectEqualStrings(
        "smooth@0.50 looked best on BTC and fell apart on ETH (BTC-overfit; 0.30 generalizes)",
        extractCleanScarTitle("smooth@0.50 looked best on BTC and fell apart on ETH (BTC-overfit; 0.30 generalizes) — discover on train"),
    );
}


