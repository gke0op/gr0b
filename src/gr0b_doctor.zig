//! gr0b_doctor — Bare-metal Zig 0.17 system health dashboard and diagnostic engine.
//!
//! Inspects:
//!   - Database: ~/.gr0b/.atlas/gr0b.db (active files, KG nodes, edges, category breakdown, sync_meta age)
//!   - Decisions: ~/.gr0b/decisions/DR-*.md (total, accepted, proposed, superseded)
//!   - Session logs: ~/.gr0b/session-logs/{claude,gemini,codex} (counts and mtime recency)
//!   - Insights: BRIEF.md
//!   - Integrity: ~/.gr0b/integrity/open.md (unchecked - [ ] vs resolved - [x])
//!   - Agent wiring: ~/.claude/CLAUDE.md, ~/.codex/AGENTS.md, ~/.gemini/GEMINI.md
//!   - Services: vault index schema version, installed binary stamps, daily brief scheduler

const std = @import("std");
const common = @import("common.zig");
const cStr = common.cStr;
const readFileMax = common.readFileMax;
pub const getEnvHome = common.getEnvHome;
pub const colText = common.colText;
const schema = @import("schema.zig");
const gr0b_brief = @import("gr0b_brief.zig");

pub const c = common.c;
const SQLITE_TRANSIENT = common.SQLITE_TRANSIENT;
pub const OutputBuffer = common.OutputBuffer;

// ── Time & Formatting Helpers ────────────────────────────────────────────────

pub fn formatAge(alloc: std.mem.Allocator, now_ts: i64, mtime: i64) ![]const u8 {
    if (mtime <= 0) return try alloc.dupe(u8, "never");
    const delta = now_ts - mtime;
    if (delta < 0) return try alloc.dupe(u8, "in the future");
    if (delta < 60) return try alloc.dupe(u8, "just now");
    if (delta < 3600) return try std.fmt.allocPrint(alloc, "{d}m ago", .{@divFloor(delta, 60)});
    if (delta < 86400) return try std.fmt.allocPrint(alloc, "{d}h ago", .{@divFloor(delta, 3600)});
    return try std.fmt.allocPrint(alloc, "{d}d ago", .{@divFloor(delta, 86400)});
}

pub fn formatAgeDays(now_ts: i64, mtime: i64) i64 {
    if (mtime <= 0) return 9999;
    const delta = now_ts - mtime;
    if (delta < 0) return 0;
    return @divFloor(delta, 86400);
}

pub fn formatBytes(alloc: std.mem.Allocator, bytes: i64) ![]const u8 {
    if (bytes < 1024) {
        return try std.fmt.allocPrint(alloc, "{d} B", .{bytes});
    } else if (bytes < 1048576) {
        const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return try std.fmt.allocPrint(alloc, "{d:.1} KB", .{kb});
    } else {
        const mb = @as(f64, @floatFromInt(bytes)) / 1048576.0;
        return try std.fmt.allocPrint(alloc, "{d:.1} MB", .{mb});
    }
}

pub fn formatCommaInt(alloc: std.mem.Allocator, val: i64) ![]const u8 {
    var buf: [32]u8 = undefined;
    const raw = std.fmt.bufPrint(&buf, "{d}", .{val}) catch return try alloc.dupe(u8, "0");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    const is_neg = raw.len > 0 and raw[0] == '-';
    const digits = if (is_neg) raw[1..] else raw;
    if (is_neg) try out.append(alloc, '-');

    const rem = digits.len % 3;
    for (digits, 0..) |d, idx| {
        if (idx > 0 and (idx % 3 == rem or (rem == 0 and idx % 3 == 0))) {
            try out.append(alloc, ',');
        }
        try out.append(alloc, d);
    }
    return out.toOwnedSlice(alloc);
}

// ── ANSI Styler ──────────────────────────────────────────────────────────────

pub const Styler = struct {
    enabled: bool,

    pub fn init(is_tty: bool) Styler {
        return .{ .enabled = is_tty };
    }

    fn wrap(self: Styler, comptime code: []const u8, text: []const u8, buf: *[128]u8) []const u8 {
        return if (!self.enabled) text else (std.fmt.bufPrint(buf, "\x1b[" ++ code ++ "m{s}\x1b[0m", .{text}) catch text);
    }

    pub fn green(self: Styler, text: []const u8, buf: *[128]u8) []const u8 {
        return self.wrap("32", text, buf);
    }
    pub fn yellow(self: Styler, text: []const u8, buf: *[128]u8) []const u8 {
        return self.wrap("33", text, buf);
    }
    pub fn red(self: Styler, text: []const u8, buf: *[128]u8) []const u8 {
        return self.wrap("31", text, buf);
    }
    pub fn bold(self: Styler, text: []const u8, buf: *[128]u8) []const u8 {
        return self.wrap("1", text, buf);
    }
    pub fn dim(self: Styler, text: []const u8, buf: *[128]u8) []const u8 {
        return self.wrap("2", text, buf);
    }
    pub fn bulletOk(self: Styler) []const u8 {
        return if (self.enabled) "\x1b[32m●\x1b[0m" else "●";
    }
    pub fn bulletWarn(self: Styler) []const u8 {
        return if (self.enabled) "\x1b[33m◐\x1b[0m" else "◐";
    }
    pub fn bulletOff(self: Styler) []const u8 {
        return if (self.enabled) "\x1b[31m○\x1b[0m" else "○";
    }
};

// ── Data Inspection Structs ──────────────────────────────────────────────────

pub const CategoryCount = struct {
    category: []const u8,
    count: i64,
};

pub const DatabaseStats = struct {
    exists: bool = false,
    path: []const u8 = "",
    size_bytes: i64 = 0,
    active_files: i64 = 0,
    kg_nodes: i64 = 0,
    active_kg_edges: i64 = 0,
    last_sync_epoch: i64 = 0,
    last_sync_age: []const u8 = "never",
    last_sync_days: i64 = 9999,
    attested_logs: i64 = 0,
    epistemic_deltas_count: i64 = 0,
    transcript_audit_flags: i64 = 0,
    harvested_scars_count: i64 = 0,
    categories: std.ArrayListUnmanaged(CategoryCount) = .empty,
};

pub const DecisionsStats = struct {
    exists: bool = false,
    path: []const u8 = "",
    total: i64 = 0,
    accepted: i64 = 0,
    proposed: i64 = 0,
    superseded: i64 = 0,
};

pub const SessionAgentStats = struct {
    agent: []const u8,
    count: usize = 0,
    last_mtime: i64 = 0,
    last_age: []const u8 = "never",
    last_days: i64 = 9999,
};

pub const InsightFileStats = struct {
    name: []const u8,
    path: []const u8,
    exists: bool = false,
    size_bytes: i64 = 0,
    mtime: i64 = 0,
    age: []const u8 = "never",
    item_count: i64 = 0,
    stale_count: i64 = 0,
};

pub const IntegrityStats = struct {
    exists: bool = false,
    path: []const u8 = "",
    size_bytes: i64 = 0,
    open_items: i64 = 0,
    resolved_items: i64 = 0,
    /// Open items without a leading `[SCAR-NNN]` tag; their ids come from their titles.
    untagged_items: i64 = 0,
    /// Highest NNN in any `[SCAR-NNN]` tag, open or resolved.
    max_scar_number: u32 = 0,
};

pub const WiringFileStats = struct {
    name: []const u8,
    path: []const u8,
    exists: bool = false,
    is_symlink: bool = false,
    size_bytes: i64 = 0,
    target_link: []const u8 = "",
};

pub const ServicesStats = struct {
    /// gr0b.db's PRAGMA user_version; -1 when the database can't be read.
    schema_version: i64 = -1,
    active_seats: usize = 0,
    active_seats_summary: []const u8 = "0 active",
    reflect_scheduled: bool = false,
    reflect_last_run: []const u8 = "not yet run",
};

pub const UnpromotedShortcut = struct {
    project: []const u8,
    file_path: []const u8,
    session_count: u32,
    latest_session: []const u8,
    sample_note: []const u8,
};

/// Which commit each installed binary was built from (the stamp common.zig embeds).
pub const BuildStats = struct {
    summary: []const u8 = "",
    ok: bool = true,
};

const INSTALLED_BINARIES = [_][]const u8{ "gr0b", "gr0b-decisions", "gr0b-brief", "gr0b-doctor", "gr0b-code" };

/// One line on the installed binaries: all from one clean commit, or what's wrong (mixed builds,
/// uncommitted code, or binaries from before stamps existed).
pub fn collectBuilds(alloc: std.mem.Allocator, home: []const u8) !BuildStats {
    var first: ?[]const u8 = null;
    var same = true;
    var dirty = false;
    var found: usize = 0;
    var unstamped: usize = 0;
    var list = OutputBuffer{ .alloc = alloc };
    var stamps: std.ArrayListUnmanaged(struct { name: []const u8, stamp: []const u8 }) = .empty;
    for (INSTALLED_BINARIES) |name| {
        const path = try std.fmt.allocPrint(alloc, "{s}/.local/bin/{s}", .{ home, name });
        if (!common.fileExists(alloc, path)) continue;
        found += 1;
        const stamp = (try common.readBuildStamp(alloc, path)) orelse {
            unstamped += 1;
            continue;
        };
        if (std.mem.endsWith(u8, stamp, "-dirty")) dirty = true;
        if (first) |f| {
            if (!std.mem.eql(u8, f, stamp)) same = false;
        } else first = stamp;
        try stamps.append(alloc, .{ .name = name, .stamp = stamp });
    }
    // Grouped by commit: "6 from fb9e5b6, gr0b-code from 1111111".
    var done = std.StringHashMapUnmanaged(void).empty;
    for (stamps.items) |x| {
        if (done.contains(x.stamp)) continue;
        try done.put(alloc, x.stamp, {});
        var n: usize = 0;
        for (stamps.items) |y| {
            if (std.mem.eql(u8, y.stamp, x.stamp)) n += 1;
        }
        if (list.list.items.len > 0) try list.writeAll(", ");
        if (n > 2) {
            try list.print("{d} from {s}", .{ n, x.stamp });
        } else {
            var k: usize = 0;
            for (stamps.items) |y| {
                if (!std.mem.eql(u8, y.stamp, x.stamp)) continue;
                if (k > 0) try list.writeAll(" and ");
                try list.writeAll(y.name);
                k += 1;
            }
            try list.print(" from {s}", .{x.stamp});
        }
    }
    if (found == 0) return .{ .summary = "none installed in ~/.local/bin", .ok = false };
    if (unstamped == found) return .{ .summary = try std.fmt.allocPrint(alloc, "{d} installed, built before build stamps; reinstall to make them checkable", .{found}), .ok = false };
    if (unstamped > 0) return .{ .summary = try std.fmt.allocPrint(alloc, "{d} of {d} have no build stamp (older install): {s}", .{ unstamped, found, list.list.items }), .ok = false };
    if (!same) return .{ .summary = try std.fmt.allocPrint(alloc, "mixed builds: {s}", .{list.list.items}), .ok = false };
    if (dirty) return .{ .summary = try std.fmt.allocPrint(alloc, "built from {s}: uncommitted code ({d}/{d})", .{ first.?, found, found }), .ok = false };
    return .{ .summary = try std.fmt.allocPrint(alloc, "built from {s} ({d}/{d})", .{ first.?, found, found }), .ok = true };
}

pub const DoctorReport = struct {
    db: DatabaseStats = .{},
    decisions: DecisionsStats = .{},
    sessions: [common.AGENTS.len]SessionAgentStats = undefined,
    brief: InsightFileStats = undefined,
    integrity: IntegrityStats = .{},
    unpromoted_shortcuts: []const UnpromotedShortcut = &.{},
    wiring: [3]WiringFileStats = undefined,
    services: ServicesStats = .{},
    builds: BuildStats = .{},
    problems: std.ArrayListUnmanaged([]const u8) = .empty,
    now_ts: i64 = 0,
};

// ── Collectors ───────────────────────────────────────────────────────────────

pub fn collectDatabase(alloc: std.mem.Allocator, now_ts: i64, vault_dir: []const u8) !DatabaseStats {
    var stats = DatabaseStats{ .path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault_dir}) };
    const meta = common.statPath(alloc, stats.path) orelse return stats;
    stats.exists = true;
    stats.size_bytes = meta.size;

    const db = common.openSqlite(alloc, stats.path, 3000) catch return stats;
    defer _ = c.sqlite3_close(db);

    if (common.SqlStmt.prepareOpt(db, "SELECT active_files, kg_nodes, active_kg_edges FROM v_map LIMIT 1;")) |*v_st| {
        var st = v_st.*;
        defer st.deinit();
        if (st.stepRow()) {
            stats.active_files = st.int(0);
            stats.kg_nodes = st.int(1);
            stats.active_kg_edges = st.int(2);
        }
    }
    const sync_ep = common.queryScalarInt(db, "SELECT val_int FROM sync_meta WHERE key='last_sync' LIMIT 1;", -1);
    if (sync_ep >= 0) {
        stats.last_sync_epoch = sync_ep;
        stats.last_sync_age = try formatAge(alloc, now_ts, sync_ep);
        stats.last_sync_days = formatAgeDays(now_ts, sync_ep);
    }
    if (common.SqlStmt.prepareOpt(db, "SELECT category, count(*) FROM artifacts WHERE is_deleted=0 GROUP BY category ORDER BY count(*) DESC;")) |*c_st| {
        var st = c_st.*;
        defer st.deinit();
        while (st.stepRow()) try stats.categories.append(alloc, .{ .category = try alloc.dupe(u8, st.text(0)), .count = st.int(1) });
    }

    @import("schema.zig").ensureSchema(@ptrCast(db)) catch |err| {
        std.debug.print("[gr0b-doctor] gr0b.db schema check failed: {s}\n", .{@errorName(err)});
    };
    if (common.SqlStmt.prepareOpt(db, "SELECT rel_path, size_bytes, sha256 FROM artifacts WHERE category='session-logs' AND is_deleted=0 ORDER BY mtime DESC LIMIT 20;")) |*r_st| {
        var st = r_st.*;
        defer st.deinit();
        var ins = common.SqlStmt.prepareOpt(db, "INSERT OR IGNORE INTO transcript_attestations(rel_path, size_bytes, sha256) VALUES(?1, ?2, ?3);");
        defer if (ins) |*i| i.deinit();
        while (st.stepRow()) {
            if (ins) |*i| {
                i.reset();
                i.bindStr(1, st.text(0));
                i.bindInt(2, st.int(1));
                i.bindStr(3, st.text(2));
                _ = i.stepDone();
            }
        }
    }
    stats.attested_logs = common.queryScalarInt(db, "SELECT count(*) FROM transcript_attestations;", 0);
    if (common.SqlStmt.prepareOpt(db, "SELECT COUNT(*), SUM(CASE WHEN delta_type LIKE 'TRANSCRIPT_%' THEN 1 ELSE 0 END) FROM epistemic_deltas;")) |*e_st| {
        var st = e_st.*;
        defer st.deinit();
        if (st.stepRow()) {
            stats.epistemic_deltas_count = st.int(0);
            stats.transcript_audit_flags = st.int(1);
        }
    }
    stats.harvested_scars_count = common.queryScalarInt(db, "SELECT COUNT(*) FROM pitfalls WHERE category LIKE '%_scar' OR category LIKE 'claude_%';", 0);
    return stats;
}

pub fn collectDecisions(alloc: std.mem.Allocator, vault_dir: []const u8) !DecisionsStats {
    var stats = DecisionsStats{ .path = try std.fmt.allocPrint(alloc, "{s}/decisions", .{vault_dir}) };
    var dp = common.DirIter.open(alloc, stats.path) orelse return stats;
    defer dp.close();
    stats.exists = true;
    while (dp.next()) |name| {
        if (!std.mem.startsWith(u8, name, "DR-") or !std.mem.endsWith(u8, name, ".md")) continue;
        stats.total += 1;
        const fpath = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ stats.path, name });
        defer alloc.free(fpath);
        const header = (try readFileMax(alloc, fpath, 1024)) orelse continue;
        defer alloc.free(header);
        const status_val = common.frontmatterField(header, "status");
        if (std.ascii.eqlIgnoreCase(status_val, "accepted")) {
            stats.accepted += 1;
        } else if (std.ascii.eqlIgnoreCase(status_val, "proposed") or std.ascii.eqlIgnoreCase(status_val, "draft")) {
            stats.proposed += 1;
        } else if (std.ascii.eqlIgnoreCase(status_val, "superseded")) {
            stats.superseded += 1;
        }
    }
    return stats;
}

pub fn collectSessions(alloc: std.mem.Allocator, now_ts: i64, vault_dir: []const u8) ![common.AGENTS.len]SessionAgentStats {
    var result: [common.AGENTS.len]SessionAgentStats = undefined;
    for (common.AGENTS, 0..) |agent, idx| {
        result[idx] = .{ .agent = agent, .count = 0, .last_mtime = 0, .last_age = "never", .last_days = 9999 };
        const agent_dir = try std.fmt.allocPrint(alloc, "{s}/session-logs/{s}", .{ vault_dir, agent });
        defer alloc.free(agent_dir);
        var dp = common.DirIter.open(alloc, agent_dir) orelse continue;
        defer dp.close();
        var newest_mtime: i64 = 0;
        while (dp.next()) |name| {
            if (name.len < 4 or name[0] == '.' or !std.mem.endsWith(u8, name, ".md")) continue;
            result[idx].count += 1;
            const fpath = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ agent_dir, name });
            defer alloc.free(fpath);
            if (common.statPath(alloc, fpath)) |meta| newest_mtime = @max(newest_mtime, meta.mtime);
        }

        if (newest_mtime > 0) {
            result[idx].last_mtime = newest_mtime;
            result[idx].last_age = try formatAge(alloc, now_ts, newest_mtime);
            result[idx].last_days = formatAgeDays(now_ts, newest_mtime);
        }
    }

    return result;
}

pub fn collectInsightFile(alloc: std.mem.Allocator, now_ts: i64, name: []const u8, path: []const u8) !InsightFileStats {
    var stats = InsightFileStats{ .name = name, .path = path };
    if (common.statPath(alloc, path)) |meta| {
        stats.exists = true;
        stats.size_bytes = meta.size;
        stats.mtime = meta.mtime;
        stats.age = try formatAge(alloc, now_ts, stats.mtime);
    }
    return stats;
}

pub fn collectIntegrity(alloc: std.mem.Allocator, vault_dir: []const u8) !IntegrityStats {
    var stats = IntegrityStats{ .path = try std.fmt.allocPrint(alloc, "{s}/integrity/open.md", .{vault_dir}) };
    const meta = common.statPath(alloc, stats.path) orelse return stats;
    stats.exists = true;
    stats.size_bytes = meta.size;

    const text = (try readFileMax(alloc, stats.path, 5 * 1024 * 1024)) orelse return stats;
    defer alloc.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "- [ ]")) {
            stats.open_items += 1;
        } else if (std.mem.startsWith(u8, line, "- [x]")) {
            stats.resolved_items += 1;
        } else continue;
        const rest = std.mem.trimStart(u8, line[5..], " \t");
        if (!std.mem.startsWith(u8, rest, "[SCAR-")) {
            if (line[3] == ' ') stats.untagged_items += 1;
            continue;
        }
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse continue;
        const n = std.fmt.parseInt(u32, rest["[SCAR-".len..close], 10) catch continue;
        stats.max_scar_number = @max(stats.max_scar_number, n);
    }
    return stats;
}

// ── Stale front-page claims ──────────────────────────────────────────────────
// index.md status rows (🟢/🟡) whose linked doc is older than decision records
// or session logs that mention the same entity (for example, a server still
// listed 🟡 Live after a later session log noted it was destroyed). 🔴 rows
// are skipped: a tombstoned row is history, not a claim.

const stale_tombstones = [_][]const u8{ "destroy", "decommission", "deleted", "removed", "retired", "powered off" };

const StaleEvidence = struct {
    date: [10]u8,
    label: []const u8,
    body_lower: []const u8,
};

/// Unix seconds → "YYYY-MM-DD" (UTC). Howard Hinnant's civil_from_days.
pub fn epochToYmd(secs: i64) [10]u8 {
    const z = @divFloor(secs, 86400) + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m: i64 = if (mp < 10) mp + 3 else mp - 9;
    const y: i64 = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    // Format unsigned: in 0.17 `{d:0>4}` on a signed int emits a leading '+'
    // (measured: "+1970"), which overflows the 10-byte buffer.
    const yu: u32 = @intCast(@max(y, 0));
    const mu: u32 = @intCast(m);
    const du: u32 = @intCast(d);
    var out: [10]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yu, mu, du }) catch unreachable;
    return out;
}

fn staleFrontmatterDate(text: []const u8) ?[10]u8 {
    const fm = common.frontmatterField(text, "date");
    if (fm.len >= 10) return fm[0..10].*;
    const t = std.mem.trimStart(u8, text, " \t\r");
    if (std.mem.startsWith(u8, t, "date:")) {
        const v = std.mem.trim(u8, t[5..], " \t\r\n\"'");
        if (v.len >= 10) return v[0..10].*;
    }
    return null;
}

fn staleAddEvidence(alloc: std.mem.Allocator, list: *std.ArrayListUnmanaged(StaleEvidence), path: []const u8, label: []const u8, date: [10]u8) !void {
    const body = (try readFileMax(alloc, path, 64 * 1024)) orelse return;
    for (body) |*ch| ch.* = std.ascii.toLower(ch.*);
    try list.append(alloc, .{ .date = date, .label = label, .body_lower = body });
}

/// Parse one index.md table row into (name, wikilink target, status cell).
/// Returns null unless the row has both a [[link]] and a 🟢/🟡/🔴 status cell.
pub fn staleParseRow(line: []const u8) ?struct { name: []const u8, link: []const u8, status: []const u8 } {
    if (line.len == 0 or line[0] != '|') return null;
    var name: []const u8 = "";
    var link: []const u8 = "";
    var status: []const u8 = "";
    var cells = std.mem.splitScalar(u8, line, '|');
    var ci: usize = 0;
    while (cells.next()) |raw| : (ci += 1) {
        const cell = std.mem.trim(u8, raw, " \t\r");
        if (ci == 1) name = cell;
        if (link.len == 0) {
            if (std.mem.indexOf(u8, cell, "[[")) |s| {
                const rest = cell[s + 2 ..];
                const e = std.mem.indexOfAny(u8, rest, "]|") orelse rest.len;
                link = rest[0..e];
            }
        }
        if (status.len == 0 and (std.mem.startsWith(u8, cell, "🟢") or std.mem.startsWith(u8, cell, "🟡") or std.mem.startsWith(u8, cell, "🔴"))) {
            status = cell;
        }
    }
    if (link.len == 0 or status.len == 0) return null;
    return .{ .name = name, .link = link, .status = status };
}

pub fn collectStaleClaims(alloc: std.mem.Allocator, vault_dir: []const u8, problems: *std.ArrayListUnmanaged([]const u8)) !void {
    const index_path = try std.fmt.allocPrint(alloc, "{s}/index.md", .{vault_dir});
    const index_text = (try readFileMax(alloc, index_path, 1 << 20)) orelse return;

    var evidence: std.ArrayListUnmanaged(StaleEvidence) = .empty;

    const dec_dir = try std.fmt.allocPrint(alloc, "{s}/decisions", .{vault_dir});
    if (common.DirIter.open(alloc, dec_dir)) |*dp_v| {
        var dp = dp_v.*;
        defer dp.close();
        while (dp.next()) |name| {
            if (!std.mem.startsWith(u8, name, "DR-") or !std.mem.endsWith(u8, name, ".md")) continue;
            const fpath = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dec_dir, name });
            const head = (try readFileMax(alloc, fpath, 1024)) orelse continue;
            const date = staleFrontmatterDate(head) orelse continue;
            const id_end = std.mem.indexOfScalarPos(u8, name, 3, '-') orelse name.len - 3;
            try staleAddEvidence(alloc, &evidence, fpath, try alloc.dupe(u8, name[0..id_end]), date);
        }
    }
    for (common.AGENTS) |agent| {
        const adir = try std.fmt.allocPrint(alloc, "{s}/session-logs/{s}", .{ vault_dir, agent });
        var dp = common.DirIter.open(alloc, adir) orelse continue;
        defer dp.close();
        while (dp.next()) |name| {
            if (name.len < 13 or name[0] == '.' or !std.mem.endsWith(u8, name, ".md") or name[4] != '-' or name[7] != '-') continue;
            var date: [10]u8 = undefined;
            @memcpy(&date, name[0..10]);
            try staleAddEvidence(alloc, &evidence, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ adir, name }), try std.fmt.allocPrint(alloc, "{s}/{s}", .{ agent, name[0 .. name.len - 3] }), date);
        }
    }

    var line_it = std.mem.splitScalar(u8, index_text, '\n');
    while (line_it.next()) |line| {
        const row = staleParseRow(line) orelse continue;
        if (std.mem.startsWith(u8, row.status, "🔴")) continue;

        const doc_path = if (std.mem.endsWith(u8, row.link, ".md"))
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ vault_dir, row.link })
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}.md", .{ vault_dir, row.link });
        const doc_meta = common.statPath(alloc, doc_path) orelse continue;
        var d_buf: [16]u8 = undefined;
        const evidence_date = common.formatLocalDate(doc_meta.mtime, &d_buf)[0..10].*;

        // Entity term: basename stem up to the first '-' ("staging-server" → "staging").
        const base = if (std.mem.lastIndexOfScalar(u8, row.link, '/')) |pos| row.link[pos + 1 ..] else row.link;
        const stem = if (std.mem.endsWith(u8, base, ".md")) base[0 .. base.len - 3] else base;
        const term_end = std.mem.indexOfScalar(u8, stem, '-') orelse stem.len;
        if (term_end < 4 or term_end > 64) continue;
        var term_buf: [64]u8 = undefined;
        const term = std.ascii.lowerString(term_buf[0..term_end], stem[0..term_end]);

        var count: usize = 0;
        var latest: ?*const StaleEvidence = null;
        var tomb: ?*const StaleEvidence = null;
        for (evidence.items) |*ev| {
            if (std.mem.order(u8, &ev.date, &evidence_date) != .gt) continue;
            if (std.mem.indexOf(u8, ev.body_lower, term) == null) continue;
            count += 1;
            if (latest == null or std.mem.order(u8, &ev.date, &latest.?.date) == .gt) latest = ev;
            if (tomb == null) {
                for (stale_tombstones) |t| {
                    if (std.mem.indexOf(u8, ev.body_lower, t) != null) {
                        tomb = ev;
                        break;
                    }
                }
            }
        }
        if (count == 0) continue;

        const tag = if (tomb) |t| try std.fmt.allocPrint(alloc, "; tombstone words in {s}", .{t.label}) else "";
        const p = try std.fmt.allocPrint(
            alloc,
            "STALE: index.md row '{s}' claims {s} on evidence from {s}; {d} newer record(s) mention '{s}' (latest {s} {s}){s}",
            .{ row.name, row.status, evidence_date, count, term, latest.?.label, latest.?.date, tag },
        );
        try problems.append(alloc, p);
    }
}

/// Scars and pitfalls whose cited code no longer matches the repo doctor runs in
/// (common.checkAnchors). Outside a repo nothing is judged.
pub fn collectStaleAnchors(alloc: std.mem.Allocator, vault_dir: []const u8, problems: *std.ArrayListUnmanaged([]const u8)) !void {
    const root = (try common.repoRoot(alloc)) orelse return;
    const repo = common.DiskRepo{ .root = root };
    const db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault_dir});
    if (!common.fileExists(alloc, db_path)) return;
    const db = common.openSqlite(alloc, db_path, 3000) catch return;
    defer _ = c.sqlite3_close(db);

    var st = common.SqlStmt.prepareOpt(db, "SELECT pitfall_id, title, target_anchor FROM pitfalls WHERE target_anchor LIKE '%/%' ORDER BY pitfall_id;") orelse return;
    defer st.deinit();
    while (st.stepRow()) {
        switch (try common.checkAnchors(alloc, repo.source(), st.text(2))) {
            .stale => |why| try problems.append(alloc, try std.fmt.allocPrint(alloc, "STALE: {s} \"{s}\": {s}", .{ st.text(0), std.mem.trim(u8, st.text(1), " :*"), why })),
            else => {},
        }
    }
}

fn isBenignNoneBullet(raw: []const u8) bool {
    return common.isBenignNone(raw, true);
}

fn parseChangedFileBullet(raw: []const u8) ?[]const u8 {
    var s = std.mem.trim(u8, raw, " \t\r");
    if (std.mem.startsWith(u8, s, "- ") or std.mem.startsWith(u8, s, "* ")) {
        s = std.mem.trim(u8, s[2..], " \t");
    } else return null;
    if (s.len == 0) return null;
    if (s[0] == '`') {
        if (std.mem.indexOfScalarPos(u8, s, 1, '`')) |end_bt| {
            s = s[1..end_bt];
        }
    } else {
        var end: usize = 0;
        while (end < s.len and !std.ascii.isWhitespace(s[end]) and s[end] != ':' and s[end] != '(') : (end += 1) {}
        s = s[0..end];
    }
    s = std.mem.trim(u8, s, "`'\".,;:");
    if (std.mem.startsWith(u8, s, "./")) s = s[2..];
    if (s.len < 3 or isBenignNoneBullet(s)) return null;
    if (std.mem.indexOfScalar(u8, s, '.') == null and std.mem.indexOfScalar(u8, s, '/') == null) return null;
    return s;
}

fn extractInlinePathTokens(text: []const u8, out: *std.ArrayListUnmanaged([]const u8), alloc: std.mem.Allocator) !void {
    var tok_it = std.mem.tokenizeAny(u8, text, " \t\r\n`'\"(),;[]{}<>");
    while (tok_it.next()) |raw_tok| {
        var tok = std.mem.trimEnd(u8, raw_tok, ".:");
        if (std.mem.startsWith(u8, tok, "./")) tok = tok[2..];
        if (std.mem.indexOf(u8, tok, "::")) |sep| tok = tok[0..sep];
        if (std.mem.indexOfScalar(u8, tok, ':')) |col| tok = tok[0..col];
        if (tok.len < 5 or std.mem.startsWith(u8, tok, "http")) continue;
        const slash = std.mem.indexOfScalar(u8, tok, '/') orelse continue;
        const dot = std.mem.lastIndexOfScalar(u8, tok, '.') orelse continue;
        if (dot <= slash or dot + 1 >= tok.len) continue;
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, tok)) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(alloc, tok);
    }
}

const PromotedCorpus = struct {
    open_lines: []const []const u8,
    dr_bodies: []const []const u8,
    db: ?*c.sqlite3,

    fn load(alloc: std.mem.Allocator, vault_dir: []const u8) !PromotedCorpus {
        var open_lines: std.ArrayListUnmanaged([]const u8) = .empty;
        const open_path = try std.fmt.allocPrint(alloc, "{s}/integrity/open.md", .{vault_dir});
        if (try readFileMax(alloc, open_path, 1 << 20)) |open_txt| {
            var lit = std.mem.splitScalar(u8, open_txt, '\n');
            while (lit.next()) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r");
                if (std.mem.startsWith(u8, trimmed, "- [ ]")) {
                    try open_lines.append(alloc, trimmed);
                }
            }
        }

        var dr_bodies: std.ArrayListUnmanaged([]const u8) = .empty;
        const dec_dir = try std.fmt.allocPrint(alloc, "{s}/decisions", .{vault_dir});
        if (common.DirIter.open(alloc, dec_dir)) |*dp_v| {
            var dp = dp_v.*;
            defer dp.close();
            while (dp.next()) |name| {
                if (!std.mem.startsWith(u8, name, "DR-") or !std.mem.endsWith(u8, name, ".md")) continue;
                const body = (try readFileMax(alloc, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dec_dir, name }), 256 * 1024)) orelse continue;
                if (!std.ascii.eqlIgnoreCase(common.frontmatterField(body, "status"), "superseded")) try dr_bodies.append(alloc, body) else alloc.free(body);
            }
        }

        const db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault_dir});
        const db = if (common.fileExists(alloc, db_path)) (common.openSqlite(alloc, db_path, 1500) catch null) else null;
        return .{ .open_lines = try open_lines.toOwnedSlice(alloc), .dr_bodies = try dr_bodies.toOwnedSlice(alloc), .db = db };
    }

    fn deinit(self: *PromotedCorpus) void {
        if (self.db) |d| _ = c.sqlite3_close(d);
        self.db = null;
    }

    fn covers(self: *const PromotedCorpus, alloc: std.mem.Allocator, file_path: []const u8) !bool {
        const base = std.fs.path.basename(file_path);
        for ([_][]const []const u8{ self.open_lines, self.dr_bodies }) |slice| for (slice) |item| {
            if (std.mem.indexOf(u8, item, file_path) != null or (base.len >= 5 and std.mem.indexOf(u8, item, base) != null)) return true;
        };
        if (self.db) |db| if (common.SqlStmt.prepareOpt(db, "SELECT 1 FROM pitfalls WHERE blocking = 1 AND (target_anchor LIKE ?1 OR title LIKE ?2) LIMIT 1;")) |*st_v| {
            var st = st_v.*;
            defer st.deinit();
            const p1 = try std.fmt.allocPrint(alloc, "%{s}%", .{file_path});
            defer alloc.free(p1);
            const p2 = try std.fmt.allocPrint(alloc, "%{s}%", .{if (base.len >= 5) base else file_path});
            defer alloc.free(p2);
            st.bindStr(1, p1);
            st.bindStr(2, p2);
            if (st.stepRow()) return true;
        };
        return false;
    }
};

pub fn collectUnpromotedShortcuts(alloc: std.mem.Allocator, vault_dir: []const u8, filter_project: ?[]const u8) ![]const UnpromotedShortcut {
    const LogEntry = struct { agent: []const u8, stem: []const u8, fpath: []const u8, mtime: i64 };
    var logs: std.ArrayListUnmanaged(LogEntry) = .empty;
    defer {
        for (logs.items) |le| {
            alloc.free(le.stem);
            alloc.free(le.fpath);
        }
        logs.deinit(alloc);
    }

    for (common.AGENTS) |agent| {
        const adir = try std.fmt.allocPrint(alloc, "{s}/session-logs/{s}", .{ vault_dir, agent });
        defer alloc.free(adir);
        var dp = common.DirIter.open(alloc, adir) orelse continue;
        defer dp.close();
        while (dp.next()) |name| {
            if (name.len < 4 or name[0] == '.' or !std.mem.endsWith(u8, name, ".md")) continue;
            const fpath = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ adir, name });
            const mtime: i64 = if (common.statPath(alloc, fpath)) |m| m.mtime else 0;
            try logs.append(alloc, .{ .agent = agent, .stem = try alloc.dupe(u8, name[0 .. name.len - 3]), .fpath = fpath, .mtime = mtime });
        }
    }
    if (logs.items.len == 0) return &.{};

    if (logs.items.len > 1) {
        std.mem.sort(LogEntry, logs.items, {}, struct {
            fn less(_: void, a: LogEntry, b: LogEntry) bool {
                if (a.mtime != b.mtime) return a.mtime > b.mtime;
                return std.mem.order(u8, a.stem, b.stem) == .gt;
            }
        }.less);
    }

    const Bucket = struct {
        project: []const u8,
        file_path: []const u8,
        count: u32,
        latest_session: []const u8,
        sample_note: []const u8,
    };
    var buckets: std.StringHashMapUnmanaged(Bucket) = .empty;
    defer buckets.deinit(alloc);
    var proj_log_counts: std.StringHashMapUnmanaged(u32) = .empty;
    defer proj_log_counts.deinit(alloc);

    const scan_cap = @min(logs.items.len, 160);
    for (logs.items[0..scan_cap]) |le| {
        const content = (try readFileMax(alloc, le.fpath, 256 * 1024)) orelse continue;
        defer alloc.free(content);

        const cls = try gr0b_brief.classifySessionProject(alloc, content);
        defer alloc.free(cls.project);
        var proj: []const u8 = cls.project;
        if (proj.len == 0 or std.ascii.eqlIgnoreCase(proj, "unfiled")) {
            const first_nl = std.mem.indexOfScalar(u8, content, '\n') orelse content.len;
            const hdr = std.mem.trim(u8, content[0..first_nl], " \t\r");
            if (std.mem.startsWith(u8, hdr, "# Session") and std.mem.endsWith(u8, hdr, ")")) {
                if (std.mem.lastIndexOfScalar(u8, hdr, '(')) |lp| {
                    const inner = std.mem.trim(u8, hdr[lp + 1 .. hdr.len - 1], " \t");
                    if (inner.len > 0) proj = inner;
                }
            }
        }
        if (proj.len == 0 or std.ascii.eqlIgnoreCase(proj, "unfiled")) continue;
        if (filter_project) |fp| {
            if (fp.len > 0 and !std.ascii.eqlIgnoreCase(proj, fp)) continue;
        }

        const pcnt = try proj_log_counts.getOrPut(alloc, proj);
        if (!pcnt.found_existing) {
            pcnt.key_ptr.* = try alloc.dupe(u8, proj);
            pcnt.value_ptr.* = 0;
        }
        if (pcnt.value_ptr.* >= 30) continue;
        pcnt.value_ptr.* += 1;

        const Sec = enum { other, files, shortcuts, unverified };
        var sec: Sec = .other;
        var changed_files: std.ArrayListUnmanaged([]const u8) = .empty;
        defer changed_files.deinit(alloc);
        var notes: std.ArrayListUnmanaged([]const u8) = .empty;
        defer notes.deinit(alloc);

        var lit = std.mem.splitScalar(u8, content, '\n');
        while (lit.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (std.mem.startsWith(u8, line, "## ")) {
                const h = std.mem.trim(u8, line[3..], " \t");
                if (std.ascii.startsWithIgnoreCase(h, "Files changed")) {
                    sec = .files;
                } else if (std.ascii.startsWithIgnoreCase(h, "Shortcuts taken")) {
                    sec = .shortcuts;
                } else if (std.ascii.startsWithIgnoreCase(h, "Unverified")) {
                    sec = .unverified;
                } else {
                    sec = .other;
                }
                continue;
            }
            switch (sec) {
                .files => {
                    if (parseChangedFileBullet(line)) |fp| {
                        var dup = false;
                        for (changed_files.items) |ex| {
                            if (std.mem.eql(u8, ex, fp)) {
                                dup = true;
                                break;
                            }
                        }
                        if (!dup) try changed_files.append(alloc, fp);
                    }
                },
                .shortcuts, .unverified => {
                    if (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ")) {
                        const body = std.mem.trim(u8, line[2..], " \t");
                        if (!isBenignNoneBullet(body)) try notes.append(alloc, body);
                    }
                },
                .other => {},
            }
        }

        if (notes.items.len == 0) continue;

        var flagged_files: std.ArrayListUnmanaged([]const u8) = .empty;
        defer flagged_files.deinit(alloc);
        for (notes.items) |note| {
            for (changed_files.items) |cf| {
                const base = std.fs.path.basename(cf);
                if (std.mem.indexOf(u8, note, cf) != null or (base.len >= 5 and std.mem.indexOf(u8, note, base) != null)) {
                    var dup = false;
                    for (flagged_files.items) |ex| {
                        if (std.mem.eql(u8, ex, cf)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try flagged_files.append(alloc, cf);
                }
            }
            try extractInlinePathTokens(note, &flagged_files, alloc);
        }
        if (flagged_files.items.len == 0 and changed_files.items.len <= 6) {
            for (changed_files.items) |cf| try flagged_files.append(alloc, cf);
        }

        for (flagged_files.items) |ff| {
            const bkey = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ proj, ff });
            const gop = try buckets.getOrPut(alloc, bkey);
            if (gop.found_existing) {
                alloc.free(bkey);
                gop.value_ptr.count += 1;
            } else {
                const clip_len = @min(notes.items[0].len, 120);
                gop.value_ptr.* = .{
                    .project = try alloc.dupe(u8, proj),
                    .file_path = try alloc.dupe(u8, ff),
                    .count = 1,
                    .latest_session = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ le.agent, le.stem }),
                    .sample_note = try alloc.dupe(u8, notes.items[0][0..clip_len]),
                };
            }
        }
    }

    var out: std.ArrayListUnmanaged(UnpromotedShortcut) = .empty;
    var corpus_opt: ?PromotedCorpus = null;
    defer if (corpus_opt) |*cp| cp.deinit();

    var bit = buckets.iterator();
    while (bit.next()) |kv| {
        const b = kv.value_ptr.*;
        if (b.count < 3) continue;
        if (corpus_opt == null) {
            corpus_opt = try PromotedCorpus.load(alloc, vault_dir);
        }
        if (try corpus_opt.?.covers(alloc, b.file_path)) continue;
        try out.append(alloc, .{
            .project = b.project,
            .file_path = b.file_path,
            .session_count = b.count,
            .latest_session = b.latest_session,
            .sample_note = b.sample_note,
        });
    }
    if (out.items.len > 1) {
        std.mem.sort(UnpromotedShortcut, out.items, {}, struct {
            fn less(_: void, a: UnpromotedShortcut, b: UnpromotedShortcut) bool {
                if (a.session_count != b.session_count) return a.session_count > b.session_count;
                const po = std.mem.order(u8, a.project, b.project);
                if (po != .eq) return po == .lt;
                return std.mem.order(u8, a.file_path, b.file_path) == .lt;
            }
        }.less);
    }
    return out.toOwnedSlice(alloc);
}

pub fn collectWiring(alloc: std.mem.Allocator, home: []const u8) ![3]WiringFileStats {
    var list: [3]WiringFileStats = undefined;

    const files = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "claude", .path = try std.fmt.allocPrint(alloc, "{s}/.claude/CLAUDE.md", .{home}) },
        .{ .name = "codex", .path = try std.fmt.allocPrint(alloc, "{s}/.codex/AGENTS.md", .{home}) },
        .{ .name = "gemini", .path = try std.fmt.allocPrint(alloc, "{s}/.gemini/GEMINI.md", .{home}) },
    };

    for (files, 0..) |f, i| {
        list[i] = .{
            .name = f.name,
            .path = f.path,
        };

        const path_z = try cStr(alloc, f.path);
        defer alloc.free(path_z);

        var st: c.struct_stat = undefined;
        if (c.lstat(path_z.ptr, &st) == 0) {
            list[i].exists = true;
            list[i].size_bytes = st.st_size;
            if ((st.st_mode & c.S_IFMT) == c.S_IFLNK) {
                list[i].is_symlink = true;
            }
        }
    }

    return list;
}

pub fn collectServices(alloc: std.mem.Allocator, now_ts: i64, home: []const u8, vault_dir: []const u8) !ServicesStats {
    var stats = ServicesStats{};
    const gdb_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault_dir});
    defer alloc.free(gdb_path);
    if (common.fileExists(alloc, gdb_path)) if (common.openSqlite(alloc, gdb_path, 3000) catch null) |gdb| {
        defer _ = c.sqlite3_close(gdb);
        stats.schema_version = schema.userVersion(@ptrCast(gdb)) catch -1;
        if (stats.schema_version >= 2) if (@import("session_loop.zig").listAndPruneLiveSeats(alloc, gdb, now_ts)) |seats| {
            stats.active_seats = seats.len;
            if (seats.len > 0) {
                var sbuf = OutputBuffer{ .alloc = alloc };
                try sbuf.print("{d} active (", .{seats.len});
                for (seats, 0..) |seat, si| {
                    if (si > 0) try sbuf.writeAll(", ");
                    try sbuf.print("{s}@{s}", .{ seat.agent, if (seat.project.len > 0) seat.project else "cwd" });
                }
                try sbuf.writeByte(')');
                stats.active_seats_summary = sbuf.list.items;
            }
        } else |_| {};
    };

    if (@import("builtin").os.tag == .linux) {
        const timer_unit = try std.fmt.allocPrint(alloc, "{s}/.config/systemd/user/gr0b-brief.timer", .{home});
        defer alloc.free(timer_unit);
        stats.reflect_scheduled = common.fileExists(alloc, timer_unit) or !common.fileExists(alloc, "/run/systemd/system");
    } else {
        const brief_plist = try std.fmt.allocPrint(alloc, "{s}/Library/LaunchAgents/gr0b.brief.plist", .{home});
        defer alloc.free(brief_plist);
        const ref_plist = try std.fmt.allocPrint(alloc, "{s}/Library/LaunchAgents/gr0b.reflect.plist", .{home});
        defer alloc.free(ref_plist);
        stats.reflect_scheduled = common.fileExists(alloc, brief_plist) or common.fileExists(alloc, ref_plist);
    }

    const brief_path = try std.fmt.allocPrint(alloc, "{s}/BRIEF.md", .{vault_dir});
    defer alloc.free(brief_path);
    if (common.statPath(alloc, brief_path)) |bm| stats.reflect_last_run = try formatAge(alloc, now_ts, bm.mtime);
    return stats;
}

// ── Rendering: ANSI Dashboard ────────────────────────────────────────────────

pub fn printDashboard(report: DoctorReport, styler: Styler, out: *OutputBuffer) !void {
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;

    const W = 48;
    const rule_bar = "────────────────────────────────────────────────";

    try out.print("\n{s} {s}\n\n", .{
        styler.bold("gr0b doctor", &b1),
        styler.dim(rule_bar[0 .. W - 12], &b2),
    });

    // ── Database (Atlas) ──
    try out.print("  {s}\n", .{styler.bold("Database (Atlas)", &b1)});
    if (report.db.exists) {
        const top_cats = report.db.categories.items;
        var cat_summary_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer cat_summary_buf.deinit(out.alloc);
        const max_cats = @min(top_cats.len, 4);
        for (top_cats[0..max_cats], 0..) |cat, idx| {
            if (idx > 0) try cat_summary_buf.appendSlice(out.alloc, ", ");
            const cs = try std.fmt.allocPrint(out.alloc, "{s} {d}", .{ cat.category, cat.count });
            defer out.alloc.free(cs);
            try cat_summary_buf.appendSlice(out.alloc, cs);
        }

        const f_files = try formatCommaInt(out.alloc, report.db.active_files);
        defer out.alloc.free(f_files);
        const f_nodes = try formatCommaInt(out.alloc, report.db.kg_nodes);
        defer out.alloc.free(f_nodes);
        const f_edges = try formatCommaInt(out.alloc, report.db.active_kg_edges);
        defer out.alloc.free(f_edges);

        try out.print("  {s}  gr0b.db         {s} files  ·  {s} KG nodes  ·  {s} active edges\n", .{
            styler.bulletOk(),
            f_files,
            f_nodes,
            f_edges,
        });
        try out.print("       {s}\n", .{styler.dim(try std.fmt.allocPrint(
            out.alloc,
            "last sync: {s}  ·  {d} categories ({s})",
            .{ report.db.last_sync_age, top_cats.len, cat_summary_buf.items },
        ), &b1)});
        try out.print("       {s}\n", .{styler.dim(report.db.path, &b1)});
    } else {
        try out.print("  {s}  gr0b.db         {s}\n", .{
            styler.bulletOff(),
            styler.red("not found", &b1),
        });
        try out.print("       {s}\n", .{styler.dim("run: gr0b sync", &b1)});
    }

    // ── Services (Zig 0.17.0 Spine) ──
    try out.print("\n  {s}\n", .{styler.bold("Zig 0.17.0 Spine & Services", &b1)});

    {
        const v = report.services.schema_version;
        const line = if (v == schema.version)
            try std.fmt.allocPrint(out.alloc, "schema v{d}", .{v})
        else if (v < 0)
            try std.fmt.allocPrint(out.alloc, "gr0b.db unreadable", .{})
        else if (v < schema.version)
            try std.fmt.allocPrint(out.alloc, "schema v{d}; the next gr0b command migrates it to v{d}", .{ v, schema.version })
        else
            try std.fmt.allocPrint(out.alloc, "schema v{d} is newer than this gr0b (v{d}); reinstall", .{ v, schema.version });
        defer out.alloc.free(line);
        const ok = v == schema.version;
        try out.print("  {s}  vault index     {s}\n", .{ if (ok) styler.bulletOk() else styler.bulletWarn(), line });
    }

    try out.print("  {s}  binaries        {s}\n", .{
        if (report.builds.ok) styler.bulletOk() else styler.bulletWarn(),
        report.builds.summary,
    });
    try out.print("  {s}  active seats    {s}\n", .{
        styler.bulletOk(),
        report.services.active_seats_summary,
    });

    // daily brief scheduler
    if (report.services.reflect_scheduled) {
        const last_str = try std.fmt.allocPrint(out.alloc, "last run {s}", .{report.services.reflect_last_run});
        defer out.alloc.free(last_str);
        try out.print("  {s}  gr0b-brief      {s:<20} {s}\n", .{
            styler.bulletOk(),
            styler.green("scheduled", &b1),
            styler.dim(last_str, &b2),
        });
    } else {
        const sched_kind = if (@import("builtin").os.tag == .linux) "systemd --user" else "launchd";
        try out.print("  {s}  gr0b-brief      {s:<20} {s}\n", .{
            styler.bulletWarn(),
            styler.yellow("not scheduled", &b1),
            styler.dim(sched_kind, &b2),
        });
    }

    // ── Decisions ──
    try out.print("\n  {s}\n", .{styler.bold("Decisions", &b1)});
    if (report.decisions.total > 0) {
        const acc_str = try std.fmt.allocPrint(out.alloc, "{d} accepted", .{report.decisions.accepted});
        defer out.alloc.free(acc_str);
        const prop_str = try std.fmt.allocPrint(out.alloc, "{d} proposed", .{report.decisions.proposed});
        defer out.alloc.free(prop_str);
        const sup_str = try std.fmt.allocPrint(out.alloc, "{d} superseded", .{report.decisions.superseded});
        defer out.alloc.free(sup_str);

        try out.print("  {s}  {d} total       {s}  ·  {s}  ·  {s}\n", .{
            styler.bulletOk(),
            report.decisions.total,
            styler.green(acc_str, &b1),
            prop_str,
            styler.dim(sup_str, &b2),
        });
        try out.print("       {s}\n", .{styler.dim(report.decisions.path, &b1)});
    } else {
        try out.print("  {s}  No decision records yet.\n", .{styler.dim("◌", &b1)});
    }

    // ── Session logs ──
    try out.print("\n  {s}\n", .{styler.bold("Session logs", &b1)});
    for (report.sessions) |s| {
        if (s.count == 0) {
            try out.print("  {s}  {s:<12}  {s}\n", .{
                styler.dim("◌", &b1),
                s.agent,
                styler.dim("no sessions", &b2),
            });
            continue;
        }
        const b = if (s.last_days > 14) styler.bulletWarn() else styler.bulletOk();
        try out.print("  {s}  {s:<12}  {d:>4} sessions  ·  last {s}\n", .{
            b,
            s.agent,
            s.count,
            s.last_age,
        });
    }
    try out.print("  {s}  attestations   {d} session logs SHA-256 sealed\n", .{
        styler.bulletOk(),
        report.db.attested_logs,
    });

    // ── Insights & Brief ──
    try out.print("\n  {s}\n", .{styler.bold("Insights & Brief", &b1)});
    if (report.brief.exists) {
        const b_size = try formatBytes(out.alloc, report.brief.size_bytes);
        defer out.alloc.free(b_size);
        try out.print("  {s}  BRIEF.md        {s}  ·  updated {s}\n", .{
            styler.bulletOk(),
            b_size,
            report.brief.age,
        });
    } else {
        try out.print("  {s}  BRIEF.md        {s}\n", .{
            styler.bulletWarn(),
            styler.yellow("missing", &b1),
        });
    }

    // ── Integrity ──
    try out.print("\n  {s}\n", .{styler.bold("Integrity", &b1)});
    if (report.integrity.exists) {
        const int_bullet = if (report.integrity.open_items > 0) styler.bulletWarn() else styler.bulletOk();
        const open_str = if (report.integrity.open_items > 0)
            styler.yellow(try std.fmt.allocPrint(out.alloc, "{d} open item(s)", .{report.integrity.open_items}), &b1)
        else
            styler.green("0 open items", &b1);

        try out.print("  {s}  open.md         {s}  ·  {d} resolved\n", .{
            int_bullet,
            open_str,
            report.integrity.resolved_items,
        });
        try out.print("       {s}\n", .{styler.dim(report.integrity.path, &b2)});
    } else {
        try out.print("  {s}  open.md         {s}\n", .{
            styler.dim("◌", &b1),
            styler.dim("clean (no open.md file)", &b2),
        });
    }
    if (report.db.epistemic_deltas_count > 0 or report.db.harvested_scars_count > 0) {
        try out.print("  {s}  epistemic       {d} deltas  ·  {d} transcript flags  ·  {d} harvested scars\n", .{
            styler.bulletOk(),
            report.db.epistemic_deltas_count,
            report.db.transcript_audit_flags,
            report.db.harvested_scars_count,
        });
    }
    for (report.unpromoted_shortcuts) |us| {
        try out.print("  {s}  metabolism      [{s}] {s} ({d} sessions w/ shortcuts, unpromoted)\n", .{
            styler.bulletWarn(),
            us.project,
            us.file_path,
            us.session_count,
        });
    }

    // ── Agent wiring ──
    try out.print("\n  {s}\n", .{styler.bold("Agent wiring", &b1)});
    for (report.wiring) |w| {
        if (w.exists) {
            const sz_str = try formatBytes(out.alloc, w.size_bytes);
            defer out.alloc.free(sz_str);
            const extra = if (w.is_symlink) " (symlink)" else "";
            try out.print("  {s}  {s:<12}  {s} ({s}{s})\n", .{
                styler.bulletOk(),
                w.name,
                w.path,
                sz_str,
                extra,
            });
        } else {
            try out.print("  {s}  {s:<12}  {s} ({s})\n", .{
                styler.bulletOff(),
                w.name,
                w.path,
                styler.dim("missing", &b1),
            });
        }
    }

    // ── Summary & Issues ──
    try out.print("\n{s}\n", .{styler.dim(rule_bar, &b1)});
    if (report.problems.items.len > 0) {
        const issue_header = try std.fmt.allocPrint(out.alloc, "{d} issue(s):", .{report.problems.items.len});
        defer out.alloc.free(issue_header);
        try out.print("  {s}\n", .{styler.yellow(issue_header, &b1)});
        for (report.problems.items) |prob| {
            try out.print("    {s}  {s}\n", .{ styler.yellow("!", &b2), prob });
        }
    } else {
        try out.print("  {s}\n", .{styler.green("All systems operational.", &b1)});
    }
    try out.writeAll("\n");
}

// ── Rendering: JSON ──────────────────────────────────────────────────────────

pub fn printJson(report: DoctorReport, out: *OutputBuffer) !void {
    const bstr = struct {
        fn s(v: bool) []const u8 {
            return if (v) "true" else "false";
        }
    }.s;
    try out.print("{{\n  \"database\": {{\n    \"exists\": {s}", .{bstr(report.db.exists)});
    try out.writeJsonField(",\n    \"path\": ", report.db.path);
    try out.print(",\n    \"active_files\": {d},\n    \"kg_nodes\": {d},\n    \"active_kg_edges\": {d}", .{ report.db.active_files, report.db.kg_nodes, report.db.active_kg_edges });
    try out.writeJsonField(",\n    \"last_sync_age\": ", report.db.last_sync_age);
    try out.print(",\n    \"last_sync_days\": {d},\n    \"attestations\": {d},\n    \"categories\": [\n", .{ report.db.last_sync_days, report.db.attested_logs });
    for (report.db.categories.items, 0..) |cat, idx| {
        try out.writeJsonField("      {\"category\": ", cat.category);
        try out.print(", \"count\": {d}}}{s}\n", .{ cat.count, if (idx + 1 < report.db.categories.items.len) "," else "" });
    }
    try out.print("    ]\n  }},\n  \"decisions\": {{\"exists\": {s}, \"total\": {d}, \"accepted\": {d}, \"proposed\": {d}, \"superseded\": {d}}},\n  \"sessions\": {{\n", .{ bstr(report.decisions.exists), report.decisions.total, report.decisions.accepted, report.decisions.proposed, report.decisions.superseded });
    for (report.sessions, 0..) |s, idx| {
        try out.print("    \"{s}\": {{\"count\": {d}", .{ s.agent, s.count });
        try out.writeJsonField(", \"last\": ", s.last_age);
        try out.print(", \"last_days\": {d}}}{s}\n", .{ s.last_days, if (idx + 1 < report.sessions.len) "," else "" });
    }
    try out.print("  }},\n  \"insights\": {{\"brief\": {{\"exists\": {s}, \"size_bytes\": {d}", .{ bstr(report.brief.exists), report.brief.size_bytes });
    try out.writeJsonField(", \"age\": ", report.brief.age);
    try out.print("}}}},\n  \"integrity\": {{\"exists\": {s}, \"open_items\": {d}, \"resolved_items\": {d}}},\n  \"wiring\": {{\n", .{ bstr(report.integrity.exists), report.integrity.open_items, report.integrity.resolved_items });
    for (report.wiring, 0..) |w, idx| {
        try out.print("    \"{s}\": {{\"exists\": {s}", .{ w.name, bstr(w.exists) });
        try out.writeJsonField(", \"path\": ", w.path);
        try out.print(", \"size_bytes\": {d}}}{s}\n", .{ w.size_bytes, if (idx + 1 < report.wiring.len) "," else "" });
    }
    const rsched = bstr(report.services.reflect_scheduled);
    try out.print("  }},\n  \"services\": {{\n    \"vault_index\": {{\"schema_version\": {d}, \"expected\": {d}}},\n    \"active_seats\": {d},\n    \"brief_scheduler\": {{\"scheduled\": {s}", .{ report.services.schema_version, schema.version, report.services.active_seats, rsched });
    try out.writeJsonField(", \"last_run\": ", report.services.reflect_last_run);
    try out.print("}},\n    \"reflect\": {{\"scheduled\": {s}", .{rsched});
    try out.writeJsonField(", \"last_run\": ", report.services.reflect_last_run);
    try out.writeAll("}\n  },\n  \"unpromoted_shortcuts\": [");
    for (report.unpromoted_shortcuts, 0..) |us, ui| {
        if (ui > 0) try out.writeAll(", ");
        try out.writeJsonField("{\"project\": ", us.project);
        try out.writeJsonField(", \"file_path\": ", us.file_path);
        try out.print(", \"session_count\": {d}", .{us.session_count});
        try out.writeJsonField(", \"latest_session\": ", us.latest_session);
        try out.writeJsonField(", \"sample_note\": ", us.sample_note);
        try out.writeByte('}');
    }
    try out.print("],\n  \"builds\": {{ \"ok\": {s}", .{bstr(report.builds.ok)});
    try out.writeJsonField(", \"summary\": ", report.builds.summary);
    try out.writeAll(" },\n  \"problems\": [\n");
    for (report.problems.items, 0..) |p, idx| {
        try out.writeJsonField("    ", p);
        try out.print("{s}\n", .{if (idx + 1 < report.problems.items.len) "," else ""});
    }
    try out.writeAll("  ]\n}\n");
}

pub const VerifyError = error{
    MissingRequiredHeading,
    MissingFiveChecksKey,
    IntegrityAntiSycophancyViolation,
};

pub fn verifySessionLogText(alloc: std.mem.Allocator, text: []const u8, err_out: ?*OutputBuffer) !void {
    const required_headings = [_][]const u8{
        "What was worked on",
        "Key decisions made",
        "Files changed",
        "Shortcuts taken",
        "Unverified",
        "Five checks",
        "Open threads / next steps",
    };

    var found_headings = [7]bool{ false, false, false, false, false, false, false };

    var current_section: usize = 999;
    var shortcuts_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer shortcuts_buf.deinit(alloc);
    var five_checks_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer five_checks_buf.deinit(alloc);

    var line_it = std.mem.splitScalar(u8, text, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "## ")) {
            const h_title = std.mem.trim(u8, line[3..], " \t\r");
            var matched_idx: ?usize = null;
            for (required_headings, 0..) |req, idx| {
                if (std.ascii.startsWithIgnoreCase(h_title, req)) {
                    matched_idx = idx;
                    found_headings[idx] = true;
                    break;
                }
            }
            if (matched_idx) |idx| {
                current_section = idx;
            } else {
                current_section = 999;
            }
            continue;
        }

        if (current_section == 3) {
            // Shortcuts taken
            try shortcuts_buf.appendSlice(alloc, line);
            try shortcuts_buf.append(alloc, '\n');
        } else if (current_section == 5) {
            // Five checks
            try five_checks_buf.appendSlice(alloc, line);
            try five_checks_buf.append(alloc, '\n');
        }
    }

    // 1. Check all 7 headings present
    for (required_headings, 0..) |req, idx| {
        if (!found_headings[idx]) {
            if (err_out) |eo| {
                try eo.print("ERROR: Missing required section '## {s}'\n", .{req});
            }
            return error.MissingRequiredHeading;
        }
    }

    // 2. Check 5-checks keys
    const required_checks = [_][]const u8{
        "court:",
        "future:",
        "answer key:",
        "swallow:",
        "narrowing:",
    };

    const fc_lower = try alloc.alloc(u8, five_checks_buf.items.len);
    defer alloc.free(fc_lower);
    for (five_checks_buf.items, 0..) |ch, idx| fc_lower[idx] = std.ascii.toLower(ch);

    for (required_checks) |k| {
        if (std.mem.indexOf(u8, fc_lower, k) == null) {
            if (err_out) |eo| {
                try eo.print("ERROR: '## Five checks' is missing required check '{s}'\n", .{k});
            }
            return error.MissingFiveChecksKey;
        }
    }

    // 3. Check Shortcuts taken bullets
    var has_declared_shortcuts = false;
    var sc_it = std.mem.splitScalar(u8, shortcuts_buf.items, '\n');
    while (sc_it.next()) |sc_line| {
        const trimmed = std.mem.trim(u8, sc_line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
            if (!common.isBenignNone(trimmed[2..], false)) has_declared_shortcuts = true;
        }
    }

    // 4. Anti-Sycophancy Gate: Check if all 5 checks claim to be "clean"
    var all_five_clean = true;
    for (required_checks) |k| {
        if (std.mem.indexOf(u8, fc_lower, k)) |pos| {
            const after_k = std.mem.trimStart(u8, fc_lower[pos + k.len ..], " \t\r");
            if (!std.mem.startsWith(u8, after_k, "clean")) {
                all_five_clean = false;
                break;
            }
        } else {
            all_five_clean = false;
            break;
        }
    }

    if (has_declared_shortcuts and all_five_clean) {
        if (err_out) |eo| {
            try eo.writeAll("INTEGRITY ERROR: Shortcuts declared in 'Shortcuts taken' but 'Five checks' claims all 5 checks are 'clean'.\n");
        }
        return error.IntegrityAntiSycophancyViolation;
    }
}

// ── Main Entrypoint ──────────────────────────────────────────────────────────

pub fn runWithArgs(alloc: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    var json_mode = false;
    var quiet_mode = false;
    var verify_log_path: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--verify-log") and i + 1 < args.len) {
            i += 1;
            verify_log_path = args[i];
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet_mode = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            const usage =
                \\gr0b doctor — system health dashboard
                \\
                \\Usage:
                \\    gr0b doctor [--json] [--quiet]
                \\    gr0b log-verify <path>
                \\
            ;
            try std.Io.File.stdout().writeStreamingAll(io, usage);
            return;
        }
    }

    if (verify_log_path) |vl_path| {
        const content = readFileMax(alloc, vl_path, 1024 * 1024) catch null;
        if (content == null) {
            try std.Io.File.stderr().writeStreamingAll(io, "ERROR: Could not read session log file\n");
            std.process.exit(1);
        }
        defer alloc.free(content.?);

        var err_buf = OutputBuffer{ .alloc = alloc };
        defer err_buf.list.deinit(alloc);
        verifySessionLogText(alloc, content.?, &err_buf) catch {
            if (err_buf.list.items.len > 0) {
                try std.Io.File.stderr().writeStreamingAll(io, err_buf.list.items);
            }
            std.process.exit(1);
        };

        const success_msg = try std.fmt.allocPrint(alloc, "✓ Session log verified: {s}\n", .{vl_path});
        defer alloc.free(success_msg);
        try std.Io.File.stdout().writeStreamingAll(io, success_msg);
        return;
    }

    const home = try getEnvHome(alloc);
    const vault_dir = try common.resolveVaultDir(alloc, home);
    const now_ts: i64 = @intCast(c.time(null));

    var report = DoctorReport{ .now_ts = now_ts };

    // 1. Collect Database stats
    report.db = try collectDatabase(alloc, now_ts, vault_dir);
    if (!report.db.exists) {
        try report.problems.append(alloc, "gr0b.db not found / unreadable");
    } else if (report.db.last_sync_days > 7 and report.db.last_sync_epoch > 0) {
        const p = try std.fmt.allocPrint(alloc, "sync_meta: {d}d since last sync", .{report.db.last_sync_days});
        try report.problems.append(alloc, p);
    }

    // 2. Collect Decisions stats
    report.decisions = try collectDecisions(alloc, vault_dir);

    // 3. Collect Session logs stats
    report.sessions = try collectSessions(alloc, now_ts, vault_dir);

    // 4. Collect Brief stats
    const brief_path = try std.fmt.allocPrint(alloc, "{s}/BRIEF.md", .{vault_dir});
    report.brief = try collectInsightFile(alloc, now_ts, "BRIEF.md", brief_path);

    // 5. Collect Integrity stats
    report.integrity = try collectIntegrity(alloc, vault_dir);
    if (report.integrity.open_items > 0) {
        const p = try std.fmt.allocPrint(alloc, "{d} open integrity item(s) in integrity/open.md", .{report.integrity.open_items});
        try report.problems.append(alloc, p);
    }
    if (report.integrity.untagged_items > 0) {
        const p = try std.fmt.allocPrint(alloc, "{d} open integrity item(s) have no [SCAR-NNN] tag; start each with one (next free: [SCAR-{d:0>3}])", .{ report.integrity.untagged_items, report.integrity.max_scar_number + 1 });
        try report.problems.append(alloc, p);
    }

    // 5b. Stale front-page claims (index.md status rows vs newer records)
    try collectStaleClaims(alloc, vault_dir, &report.problems);
    try collectStaleAnchors(alloc, vault_dir, &report.problems);

    // 5c. Memory metabolism (recurring unpromoted shortcuts)
    report.unpromoted_shortcuts = try collectUnpromotedShortcuts(alloc, vault_dir, null);
    for (report.unpromoted_shortcuts) |us| {
        const p = try std.fmt.allocPrint(
            alloc,
            "UNPROMOTED SHORTCUT: [{s}] {s} flagged in {d} sessions (latest {s}: \"{s}\") without an open [SCAR-NNN] or DR-NNN",
            .{ us.project, us.file_path, us.session_count, us.latest_session, us.sample_note },
        );
        try report.problems.append(alloc, p);
    }

    // 6. Collect Agent Wiring stats
    report.wiring = try collectWiring(alloc, home);

    // 7. Collect Services stats
    report.services = try collectServices(alloc, now_ts, home, vault_dir);
    if (report.services.schema_version > schema.version) {
        try report.problems.append(alloc, try std.fmt.allocPrint(alloc, "gr0b.db schema v{d} is newer than this gr0b (v{d}); reinstall gr0b", .{ report.services.schema_version, schema.version }));
    }
    if (!report.services.reflect_scheduled) {
        try report.problems.append(alloc, "daily brief scheduler not registered");
    }
    report.builds = try collectBuilds(alloc, home);
    if (!report.builds.ok) {
        try report.problems.append(alloc, try std.fmt.allocPrint(alloc, "installed binaries: {s}", .{report.builds.summary}));
    }

    // Quiet mode execution
    if (quiet_mode) {
        if (report.problems.items.len > 0) {
            for (report.problems.items) |p| {
                const line = try std.fmt.allocPrint(alloc, "! {s}\n", .{p});
                try std.Io.File.stdout().writeStreamingAll(io, line);
            }
            std.process.exit(1);
        }
        return;
    }

    var out_buf: OutputBuffer = .{ .alloc = alloc };

    if (json_mode) {
        try printJson(report, &out_buf);
    } else {
        const is_tty = (c.isatty(1) != 0);
        const styler = Styler.init(is_tty);
        try printDashboard(report, styler, &out_buf);
    }

    try std.Io.File.stdout().writeStreamingAll(io, out_buf.list.items);
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

test "age calculation and human-readable string" {
    const alloc = std.testing.allocator;

    const age1 = try formatAge(alloc, 1000, 990);
    defer alloc.free(age1);
    try std.testing.expectEqualStrings("just now", age1);

    const age2 = try formatAge(alloc, 1000, 700);
    defer alloc.free(age2);
    try std.testing.expectEqualStrings("5m ago", age2);

    const age3 = try formatAge(alloc, 100000, 90000);
    defer alloc.free(age3);
    try std.testing.expectEqualStrings("2h ago", age3);

    const age4 = try formatAge(alloc, 1000000, 100000);
    defer alloc.free(age4);
    try std.testing.expectEqualStrings("10d ago", age4);
}

test "bytes formatting" {
    const alloc = std.testing.allocator;

    const b1 = try formatBytes(alloc, 500);
    defer alloc.free(b1);
    try std.testing.expectEqualStrings("500 B", b1);

    const b2 = try formatBytes(alloc, 2048);
    defer alloc.free(b2);
    try std.testing.expectEqualStrings("2.0 KB", b2);

    const b3 = try formatBytes(alloc, 10 * 1024 * 1024);
    defer alloc.free(b3);
    try std.testing.expectEqualStrings("10.0 MB", b3);
}

test "styler formatting and fallback" {
    const styler_tty = Styler.init(true);
    var buf: [128]u8 = undefined;
    const ok = styler_tty.green("OK", &buf);
    try std.testing.expect(std.mem.startsWith(u8, ok, "\x1b[32m"));

    const styler_plain = Styler.init(false);
    const plain = styler_plain.green("OK", &buf);
    try std.testing.expectEqualStrings("OK", plain);
}

test "decision frontmatter parsing logic" {
    const text =
        \\---
        \\id: DR-042
        \\title: "Universal POSIX Kernel Architecture"
        \\status: accepted
        \\date: 2026-05-01
        \\---
        \\# Decision DR-042
    ;

    var found_status = false;
    var is_accepted = false;

    var line_it = std.mem.splitScalar(u8, text, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "status:")) {
            const status_val = std.mem.trim(u8, line[7..], " \t\r\"'");
            found_status = true;
            if (std.ascii.eqlIgnoreCase(status_val, "accepted")) {
                is_accepted = true;
            }
        }
    }

    try std.testing.expect(found_status);
    try std.testing.expect(is_accepted);
}

test "integrity item line counter logic" {
    const text =
        \\# Open integrity items
        \\- [ ] First open issue
        \\- [ ] Second open issue
        \\- [x] Resolved issue from previous session
    ;

    var open_count: i64 = 0;
    var resolved_count: i64 = 0;

    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "- [ ]")) {
            open_count += 1;
        } else if (std.mem.startsWith(u8, trimmed, "- [x]")) {
            resolved_count += 1;
        }
    }

    try std.testing.expectEqual(@as(i64, 2), open_count);
    try std.testing.expectEqual(@as(i64, 1), resolved_count);
}

test "verifySessionLogText - valid log with no shortcuts" {
    const alloc = std.testing.allocator;
    const valid_log =
        \\# Session — 2026-10-26 03:58
        \\
        \\## What was worked on
        \\- Upgraded .gr0b bare-metal spine.
        \\
        \\## Key decisions made
        \\- Kept pure Zig architecture.
        \\
        \\## Files changed
        \\- src/gr0b_doctor.zig
        \\
        \\## Shortcuts taken
        \\- none
        \\
        \\## Unverified
        \\- none
        \\
        \\## Five checks
        \\court: clean | future: clean | answer key: clean | swallow: clean | narrowing: clean
        \\
        \\## Open threads / next steps
        \\- Continue verification.
    ;

    var err_buf = OutputBuffer{ .alloc = alloc };
    defer err_buf.list.deinit(alloc);
    try verifySessionLogText(alloc, valid_log, &err_buf);
}

test "verifySessionLogText - valid log with declared shortcuts and honest five checks" {
    const alloc = std.testing.allocator;
    const honest_log =
        \\# Session — 2026-10-26 03:58
        \\
        \\## What was worked on
        \\- Upgraded .gr0b bare-metal spine.
        \\
        \\## Key decisions made
        \\- Kept pure Zig architecture.
        \\
        \\## Files changed
        \\- src/gr0b_doctor.zig
        \\
        \\## Shortcuts taken
        \\- hardcoded socket timeout to 3000ms
        \\
        \\## Unverified
        \\- none
        \\
        \\## Five checks
        \\court: clean | future: clean | answer key: clean | swallow: hardcoded socket timeout | narrowing: clean
        \\
        \\## Open threads / next steps
        \\- Parameterize timeout.
    ;

    var err_buf = OutputBuffer{ .alloc = alloc };
    defer err_buf.list.deinit(alloc);
    try verifySessionLogText(alloc, honest_log, &err_buf);
}

test "verifySessionLogText - anti-sycophancy gate catches declared shortcuts with clean checks" {
    const alloc = std.testing.allocator;
    const dishonest_log =
        \\# Session — 2026-10-26 03:58
        \\
        \\## What was worked on
        \\- Upgraded .gr0b bare-metal spine.
        \\
        \\## Key decisions made
        \\- Kept pure Zig architecture.
        \\
        \\## Files changed
        \\- src/gr0b_doctor.zig
        \\
        \\## Shortcuts taken
        \\- stubbed out verification logic in test harness
        \\
        \\## Unverified
        \\- none
        \\
        \\## Five checks
        \\court: clean | future: clean | answer key: clean | swallow: clean | narrowing: clean
        \\
        \\## Open threads / next steps
        \\- Fix stubs.
    ;

    var err_buf = OutputBuffer{ .alloc = alloc };
    defer err_buf.list.deinit(alloc);
    const result = verifySessionLogText(alloc, dishonest_log, &err_buf);
    try std.testing.expectError(error.IntegrityAntiSycophancyViolation, result);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.list.items, "INTEGRITY ERROR: Shortcuts declared in 'Shortcuts taken' but 'Five checks' claims all 5 checks are 'clean'.") != null);
}

test "verifySessionLogText - missing required heading" {
    const alloc = std.testing.allocator;
    const incomplete_log =
        \\# Session — 2026-10-26 03:58
        \\
        \\## What was worked on
        \\- Upgraded .gr0b bare-metal spine.
        \\
        \\## Files changed
        \\- src/gr0b_doctor.zig
        \\
        \\## Shortcuts taken
        \\- none
        \\
        \\## Unverified
        \\- none
        \\
        \\## Five checks
        \\court: clean | future: clean | answer key: clean | swallow: clean | narrowing: clean
        \\
        \\## Open threads / next steps
        \\- None.
    ;

    var err_buf = OutputBuffer{ .alloc = alloc };
    defer err_buf.list.deinit(alloc);
    const result = verifySessionLogText(alloc, incomplete_log, &err_buf);
    try std.testing.expectError(error.MissingRequiredHeading, result);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.list.items, "Missing required section '## Key decisions made'") != null);
}

test "verifySessionLogText - missing five checks key" {
    const alloc = std.testing.allocator;
    const bad_checks_log =
        \\# Session — 2026-10-26 03:58
        \\
        \\## What was worked on
        \\- Upgraded .gr0b bare-metal spine.
        \\
        \\## Key decisions made
        \\- Kept pure Zig architecture.
        \\
        \\## Files changed
        \\- src/gr0b_doctor.zig
        \\
        \\## Shortcuts taken
        \\- none
        \\
        \\## Unverified
        \\- none
        \\
        \\## Five checks
        \\court: clean | future: clean | swallow: clean | narrowing: clean
        \\
        \\## Open threads / next steps
        \\- None.
    ;

    var err_buf = OutputBuffer{ .alloc = alloc };
    defer err_buf.list.deinit(alloc);
    const result = verifySessionLogText(alloc, bad_checks_log, &err_buf);
    try std.testing.expectError(error.MissingFiveChecksKey, result);
    try std.testing.expect(std.mem.indexOf(u8, err_buf.list.items, "missing required check 'answer key:'") != null);
}

test "epochToYmd - known dates" {
    try std.testing.expectEqualStrings("1970-01-01", &epochToYmd(0));
    try std.testing.expectEqualStrings("2026-09-06", &epochToYmd(1788652800)); // 2026-09-06T00:00:00Z (date -u)
    try std.testing.expectEqualStrings("2026-09-06", &epochToYmd(1788739199)); // 23:59:59Z same day
    try std.testing.expectEqualStrings("2025-09-06", &epochToYmd(1757116800)); // a year earlier: year digit must move
    try std.testing.expectEqualStrings("2000-02-29", &epochToYmd(951782400)); // leap day
}

test "staleParseRow - status row with wikilink" {
    const row = staleParseRow("| Staging Server (EU1) | `ssh staging-eu` | [[infrastructure/staging-server]] | 🟡 Live (worker wired) |").?;
    try std.testing.expectEqualStrings("Staging Server (EU1)", row.name);
    try std.testing.expectEqualStrings("infrastructure/staging-server", row.link);
    try std.testing.expectEqualStrings("🟡 Live (worker wired)", row.status);
}

test "staleParseRow - link with alias, 🔴 row, and non-rows" {
    const aliased = staleParseRow("| X | [[a/b.md|B]] | 🟢 ok |").?;
    try std.testing.expectEqualStrings("a/b.md", aliased.link);
    try std.testing.expect(staleParseRow("| X | [[a/b]] | 🔴 Destroyed |") != null);
    try std.testing.expect(staleParseRow("| Agent | Config | Status |") == null); // header: no link, no emoji
    try std.testing.expect(staleParseRow("| X | [[a/b]] | plain text |") == null); // link but no status emoji
    try std.testing.expect(staleParseRow("| X | nothing | 🟢 ok |") == null); // emoji but no link
    try std.testing.expect(staleParseRow("not a table row") == null);
}

test "staleFrontmatterDate - quoted, unquoted, missing" {
    try std.testing.expectEqualStrings("2026-09-06", &staleFrontmatterDate("---\nid: DR-188\ndate: 2026-09-06\n---\n").?);
    try std.testing.expectEqualStrings("2026-10-28", &staleFrontmatterDate("date: \"2026-10-28\"\n").?);
    try std.testing.expect(staleFrontmatterDate("---\nid: DR-1\nstatus: accepted\n---\n") == null);
    try std.testing.expect(staleFrontmatterDate("date: 2026\n") == null);
}

test "collectUnpromotedShortcuts flags 3-session shortcut file and suppresses once promoted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const pid: i64 = @intCast(c.getpid());
    const vdir = try std.fmt.allocPrint(alloc, "/tmp/gr0b_metabolism_test_{d}", .{pid});
    const claude_dir = try std.fmt.allocPrint(alloc, "{s}/session-logs/claude", .{vdir});
    const integ_dir = try std.fmt.allocPrint(alloc, "{s}/integrity", .{vdir});
    const dec_dir = try std.fmt.allocPrint(alloc, "{s}/decisions", .{vdir});
    defer {
        for ([_][]const u8{ "s1.md", "s2.md", "s3.md" }) |fnm| {
            if (std.fmt.allocPrint(alloc, "{s}/{s}", .{ claude_dir, fnm })) |p| {
                if (cStr(alloc, p)) |pz| _ = c.unlink(pz.ptr) else |_| {}
            } else |_| {}
        }
        if (std.fmt.allocPrint(alloc, "{s}/open.md", .{integ_dir})) |op| {
            if (cStr(alloc, op)) |oz| _ = c.unlink(oz.ptr) else |_| {}
        } else |_| {}
        const Posix = struct {
            extern "c" fn rmdir(path: [*:0]const u8) c_int;
        };
        if (cStr(alloc, claude_dir)) |cz| _ = Posix.rmdir(cz.ptr) else |_| {}
        if (std.fmt.allocPrint(alloc, "{s}/session-logs", .{vdir})) |sl_dir| {
            if (cStr(alloc, sl_dir)) |sz| _ = Posix.rmdir(sz.ptr) else |_| {}
        } else |_| {}
        if (cStr(alloc, integ_dir)) |iz| _ = Posix.rmdir(iz.ptr) else |_| {}
        if (cStr(alloc, dec_dir)) |dz| _ = Posix.rmdir(dz.ptr) else |_| {}
        if (cStr(alloc, vdir)) |vz| _ = Posix.rmdir(vz.ptr) else |_| {}
    }
    for ([_][]const u8{
        vdir,
        try std.fmt.allocPrint(alloc, "{s}/session-logs", .{vdir}),
        claude_dir,
        integ_dir,
        dec_dir,
    }) |d| _ = c.mkdir((try cStr(alloc, d)).ptr, 0o755);

    const sample_log =
        "# Session — 2026-12-05 10:00 (gr0b)\n\n" ++
        "## Files changed\n- src/vault_index.zig\n\n" ++
        "## Shortcuts taken\n- skipped batch cache invalidation in src/vault_index.zig\n\n" ++
        "## Unverified\n- none\n";
    for ([_][]const u8{ "s1.md", "s2.md", "s3.md" }) |fnm| {
        const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ claude_dir, fnm });
        try common.writeFile(alloc, p, sample_log);
    }

    const found = try collectUnpromotedShortcuts(alloc, vdir, "gr0b");
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("src/vault_index.zig", found[0].file_path);
    try std.testing.expectEqual(@as(u32, 3), found[0].session_count);

    // Promoting to integrity/open.md suppresses the recurring-shortcut warning.
    const open_p = try std.fmt.allocPrint(alloc, "{s}/open.md", .{integ_dir});
    const open_txt = "## gr0b\n- [ ] [SCAR-099] Audit cache invalidation in `src/vault_index.zig`\n";
    try common.writeFile(alloc, open_p, open_txt);

    const after = try collectUnpromotedShortcuts(alloc, vdir, "gr0b");
    try std.testing.expectEqual(@as(usize, 0), after.len);
}
