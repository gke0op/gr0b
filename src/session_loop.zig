//! session_loop.zig — The 2-call multi-agent session loop (`gr0b preflight`, `gr0b log init`, `gr0b close`).
//!
//! 1. `preflight`: 1-call startup block combining advisory multi-agent `active_seats` registration &
//!    collision warnings, project state from `BRIEF.md` (auto-refreshed if stale), in-memory task
//!    localization (`locate.queryStructured`), and deduplicated guardrails (live anchor-checked
//!    `pitfalls`, negative `epistemic_deltas`, and active project `DR-NNN` cards) under a strict
//!    priority-tiered byte budget (default 1,600 bytes).
//! 2. `log init`: scaffolds a 7-heading session log at `~/.gr0b/session-logs/<agent>/YYYY-MM-DD_HH-MM.md`
//!    with `## Files changed` pre-filled from `git status --porcelain`.
//! 3. `close`: atomic 1-call session teardown supporting both file mode and flag mode; enforces
//!    `gr0b_doctor.verifySessionLogText` (including the anti-sycophancy gate) and `--strict-dr`
//!    BEFORE writing/indexing, seals SHA-256 in `transcript_attestations`, releases the caller's
//!    `active_seats` row, and refreshes `BRIEF.md`, `gr0b.db` FTS/KG, and `epistemic_deltas`.

const std = @import("std");
const common = @import("common.zig");
const vault_index = @import("vault_index.zig");
const gr0b_brief = @import("gr0b_brief.zig");
const gr0b_code = @import("gr0b_code.zig");
const gr0b_doctor = @import("gr0b_doctor.zig");
const locate = @import("locate.zig");
const epistemic = @import("epistemic.zig");

const c = common.c;
const cStr = common.cStr;
const colText = common.colText;
const bindText = common.bindText;
const OutputBuffer = common.OutputBuffer;

pub const seat_ttl_secs: i64 = 7200; // 2 hours
pub const default_budget_bytes: usize = 1600;

pub const ActiveSeat = struct {
    seat_id: []const u8,
    agent: []const u8,
    pid: i64,
    cwd: []const u8,
    project: []const u8,
    task: []const u8,
    target_files: []const u8,
    started_at: i64,
    expires_at: i64,
};

pub const SeatCollision = struct {
    seat_id: []const u8,
    agent: []const u8,
    pid: i64,
    cwd: []const u8,
    project: []const u8,
    task: []const u8,
    overlap_files: []const u8,
    age_secs: i64,
};

pub const GuardPitfall = struct {
    id: []const u8,
    title: []const u8,
    category: []const u8,
    blocking: bool,
    failure: []const u8,
};

pub const GuardFalsification = struct {
    anchor_id: []const u8,
    delta_type: []const u8,
    after_session: []const u8,
    after_state: []const u8,
    quote: []const u8,
};

pub const GuardDecision = struct {
    id: []const u8,
    title: []const u8,
};

pub const PreflightOptions = struct {
    vault_dir: []const u8,
    home_dir: []const u8,
    repo_dir: ?[]const u8 = null,
    task: []const u8 = "",
    explicit_files: []const []const u8 = &.{},
    agent: ?[]const u8 = null,
    seat_id: ?[]const u8 = null,
    pid_override: ?i64 = null,
    budget: usize = default_budget_bytes,
    now_override: ?i64 = null,
};

pub const PreflightReport = struct {
    agent: []const u8,
    seat_id: []const u8,
    pid: i64,
    repo_dir: []const u8,
    project: []const u8,
    task: []const u8,
    target_files: []const []const u8,
    collisions: []const SeatCollision,
    blocking_scars: []const GuardPitfall,
    falsifications: []const GuardFalsification,
    locate_hits: []const locate.Hit,
    brief_last: []const u8,
    brief_open: []const []const u8,
    unpromoted_shortcuts: []const gr0b_doctor.UnpromotedShortcut = &.{},
    advisory_pitfalls: []const GuardPitfall,
    decisions: []const GuardDecision,
    stale_scars_suppressed: usize,
};

pub const CloseOptions = struct {
    vault_dir: []const u8,
    home_dir: []const u8,
    repo_dir: ?[]const u8 = null,
    log_path: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    project: ?[]const u8 = null,
    seat_id: ?[]const u8 = null,
    pid_override: ?i64 = null,
    worked: ?[]const u8 = null,
    decisions: []const u8 = "none",
    files: ?[]const u8 = null,
    shortcuts: []const u8 = "none",
    unverified: []const u8 = "none",
    checks: []const u8 = "clean",
    next: []const u8 = "none",
    strict_dr: bool = false,
};

pub const CloseResult = struct {
    log_path: []const u8,
    rel_path: []const u8,
    sha256: [64]u8,
    size_bytes: usize,
    dr_warning: ?[]const u8 = null,
};

pub const CloseError = error{
    MissingLogInput,
    LogFileUnreadable,
    MissingRequiredHeading,
    MissingFiveChecksKey,
    IntegrityAntiSycophancyViolation,
    StrictDrMissingCitation,
};

/// Resolves and sanitizes the caller's agent identifier (`claude`, `gemini`, `codex`, ...).
pub fn detectAgent(alloc: std.mem.Allocator, explicit_opt: ?[]const u8) ![]const u8 {
    var raw: []const u8 = if (explicit_opt) |exp| std.mem.trim(u8, exp, " \t\r\n") else "";
    if (raw.len == 0) if (c.getenv("GR0B_AGENT")) |p| {
        raw = std.mem.trim(u8, std.mem.span(p), " \t\r\n");
    };
    if (raw.len == 0) if (c.getenv("CLAUDECODE")) |p| if (std.mem.eql(u8, std.mem.span(p), "1")) {
        raw = "claude";
    };
    const probes = [_]struct { k: [:0]const u8, v: []const u8 }{
        .{ .k = "CODEX_SANDBOX", .v = "codex" },
        .{ .k = "CODEX_CI", .v = "codex" },
        .{ .k = "CODEX_THREAD_ID", .v = "codex" },
        .{ .k = "GEMINI_WORKSPACE_DIR", .v = "gemini" },
    };
    if (raw.len == 0) for (probes) |pr| if (c.getenv(pr.k) != null) {
        raw = pr.v;
        break;
    };
    if (raw.len == 0) raw = "unknown";

    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (raw) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            try out.append(alloc, std.ascii.toLower(ch));
        } else if (ch == '-' or ch == '_') {
            try out.append(alloc, ch);
        }
    }
    if (out.items.len == 0) return try alloc.dupe(u8, "unknown");
    return out.toOwnedSlice(alloc);
}

fn defaultOwnerPid(pid_override: ?i64) i64 {
    if (pid_override) |p| return p;
    if (c.getenv("GR0B_SEAT_PID")) |p| {
        if (std.fmt.parseInt(i64, std.mem.span(p), 10)) |parsed| {
            if (parsed > 0) return parsed;
        } else |_| {}
    }
    // Stateless CLI tool calls run inside transient `sh -c` / `$(...)` subshells whose ppid
    // exits immediately; pid=0 keeps the seat governed by `gr0b close` + 2h TTL unless a
    // long-lived supervisor PID is explicitly bound via `--pid` or `$GR0B_SEAT_PID`.
    return 0;
}

fn resolveWorkDir(alloc: std.mem.Allocator, repo_opt: ?[]const u8) ![]const u8 {
    if (repo_opt) |rd| {
        const rd_z = try cStr(alloc, rd);
        defer alloc.free(rd_z);
        var buf: [c.PATH_MAX]u8 = undefined;
        if (c.realpath(rd_z.ptr, &buf)) |rp| {
            return try alloc.dupe(u8, std.mem.span(rp));
        }
        return try alloc.dupe(u8, std.mem.trimEnd(u8, rd, "/"));
    }
    if (try common.repoRoot(alloc)) |root| return root;
    var cwd_buf: [c.PATH_MAX]u8 = undefined;
    if (c.getcwd(&cwd_buf, cwd_buf.len)) |cz| {
        return try alloc.dupe(u8, std.mem.span(cz));
    }
    return try alloc.dupe(u8, ".");
}

fn parseFileListCsv(alloc: std.mem.Allocator, csv: []const u8, out: *std.ArrayListUnmanaged([]const u8)) !void {
    var it = std.mem.tokenizeAny(u8, csv, ",\n\r");
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t`'\"");
        if (item.len == 0) continue;
        try addUniqueFile(alloc, out, item);
    }
}

fn addUniqueFile(alloc: std.mem.Allocator, list: *std.ArrayListUnmanaged([]const u8), path: []const u8) !void {
    const clean = std.mem.trim(u8, path, " \t\r\n");
    if (clean.len == 0) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, clean)) return;
    }
    try list.append(alloc, try alloc.dupe(u8, clean));
}

fn computeOverlappingFiles(alloc: std.mem.Allocator, a_csv: []const u8, b_files: []const []const u8) ![]const u8 {
    if (a_csv.len == 0 or b_files.len == 0) return "";
    var a_list: std.ArrayListUnmanaged([]const u8) = .empty;
    try parseFileListCsv(alloc, a_csv, &a_list);
    if (a_list.items.len == 0) return "";

    var overlaps: std.ArrayListUnmanaged([]const u8) = .empty;
    for (b_files) |bf| {
        const b_base = std.fs.path.basename(bf);
        for (a_list.items) |af| {
            const a_base = std.fs.path.basename(af);
            if (std.mem.eql(u8, af, bf) or (a_base.len > 0 and std.mem.eql(u8, a_base, b_base))) {
                try addUniqueFile(alloc, &overlaps, bf);
                break;
            }
        }
    }
    if (overlaps.items.len == 0) return "";
    return try std.mem.join(alloc, ", ", overlaps.items);
}

/// Prunes expired (`expires_at <= now_ts`) and dead-PID rows from `active_seats` and returns
/// all remaining live seats. Used by `preflight` and `gr0b doctor`.
pub fn listAndPruneLiveSeats(alloc: std.mem.Allocator, db: ?*c.sqlite3, now_ts: i64) ![]const ActiveSeat {
    if (db == null) return &.{};
    if (common.SqlStmt.prepareOpt(db, "DELETE FROM active_seats WHERE expires_at > 0 AND expires_at <= ?1;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        st.bindInt(1, now_ts);
        _ = st.stepDone();
    }
    var live: std.ArrayListUnmanaged(ActiveSeat) = .empty;
    var dead_ids: std.ArrayListUnmanaged([]const u8) = .empty;
    if (common.SqlStmt.prepareOpt(db, "SELECT seat_id, agent, pid, cwd, project, task, target_files, started_at, expires_at FROM active_seats ORDER BY started_at ASC;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        while (st.stepRow()) {
            const sid = try alloc.dupe(u8, st.text(0));
            const pid = st.int(2);
            if (!common.isPidAlive(pid)) {
                try dead_ids.append(alloc, sid);
                continue;
            }
            try live.append(alloc, .{
                .seat_id = sid,
                .agent = try alloc.dupe(u8, st.text(1)),
                .pid = pid,
                .cwd = try alloc.dupe(u8, st.text(3)),
                .project = try alloc.dupe(u8, st.text(4)),
                .task = try alloc.dupe(u8, st.text(5)),
                .target_files = try alloc.dupe(u8, st.text(6)),
                .started_at = st.int(7),
                .expires_at = st.int(8),
            });
        }
    }
    if (dead_ids.items.len > 0) if (common.SqlStmt.prepareOpt(db, "DELETE FROM active_seats WHERE seat_id = ?1;")) |*dst_v| {
        var dst = dst_v.*;
        defer dst.deinit();
        for (dead_ids.items) |did| {
            dst.reset();
            dst.bindStr(1, did);
            _ = dst.stepDone();
        }
    };
    return live.toOwnedSlice(alloc);
}

fn registerSeatAndDetectCollisions(
    alloc: std.mem.Allocator,
    db: ?*c.sqlite3,
    now_ts: i64,
    seat_id: []const u8,
    explicit_seat: bool,
    agent: []const u8,
    pid: i64,
    cwd: []const u8,
    project: []const u8,
    task: []const u8,
    target_files: []const []const u8,
) ![]const SeatCollision {
    const live = try listAndPruneLiveSeats(alloc, db, now_ts);
    var collisions: std.ArrayListUnmanaged(SeatCollision) = .empty;

    for (live) |other| {
        if (std.mem.eql(u8, other.seat_id, seat_id)) continue;
        if (!explicit_seat and std.mem.eql(u8, other.agent, agent) and std.mem.eql(u8, other.cwd, cwd)) continue;

        const same_cwd = cwd.len > 0 and other.cwd.len > 0 and std.mem.eql(u8, other.cwd, cwd);
        const same_proj = project.len > 0 and !std.mem.eql(u8, project, "unfiled") and
            other.project.len > 0 and std.ascii.eqlIgnoreCase(other.project, project);
        const overlap = try computeOverlappingFiles(alloc, other.target_files, target_files);

        if (same_cwd or same_proj or overlap.len > 0) {
            try collisions.append(alloc, .{
                .seat_id = other.seat_id,
                .agent = other.agent,
                .pid = other.pid,
                .cwd = other.cwd,
                .project = other.project,
                .task = other.task,
                .overlap_files = overlap,
                .age_secs = @max(@as(i64, 0), now_ts - other.started_at),
            });
        }
    }

    if (common.SqlStmt.prepareOpt(db, "DELETE FROM active_seats WHERE seat_id = ?1 OR (?4 = 0 AND agent = ?2 AND cwd = ?3);")) |*dst_v| {
        var dst = dst_v.*;
        defer dst.deinit();
        dst.bindStr(1, seat_id);
        dst.bindStr(2, agent);
        dst.bindStr(3, cwd);
        dst.bindInt(4, if (explicit_seat) 1 else 0);
        _ = dst.stepDone();
    }
    if (common.SqlStmt.prepareOpt(db, "INSERT OR REPLACE INTO active_seats(seat_id, agent, pid, cwd, project, task, target_files, started_at, expires_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);")) |*ist_v| {
        var ist = ist_v.*;
        defer ist.deinit();
        ist.bindStr(1, seat_id);
        ist.bindStr(2, agent);
        ist.bindInt(3, pid);
        ist.bindStr(4, cwd);
        ist.bindStr(5, project);
        ist.bindStr(6, task);
        ist.bindStr(7, try std.mem.join(alloc, ",", target_files));
        ist.bindInt(8, now_ts);
        ist.bindInt(9, now_ts + seat_ttl_secs);
        _ = ist.stepDone();
    }
    return collisions.toOwnedSlice(alloc);
}

fn releaseSeat(db: ?*c.sqlite3, seat_id_opt: ?[]const u8, agent: []const u8, cwd: []const u8, pid: i64) void {
    if (db == null) return;
    if (seat_id_opt) |sid| {
        var st = common.SqlStmt.prepareOpt(db, "DELETE FROM active_seats WHERE seat_id = ?1;") orelse return;
        defer st.deinit();
        st.bindStr(1, sid);
        _ = st.stepDone();
        return;
    }
    var st = common.SqlStmt.prepareOpt(db, "DELETE FROM active_seats WHERE agent = ?1 AND (cwd = ?2 OR (?3 > 0 AND pid = ?3));") orelse return;
    defer st.deinit();
    st.bindStr(1, agent);
    st.bindStr(2, cwd);
    st.bindInt(3, pid);
    _ = st.stepDone();
}

fn extractBriefProjectState(
    alloc: std.mem.Allocator,
    vault_dir: []const u8,
    project: []const u8,
) !struct { last: []const u8, open: []const []const u8 } {
    if (project.len == 0 or std.mem.eql(u8, project, "unfiled")) {
        return .{ .last = "", .open = &.{} };
    }
    const brief_path = try std.fmt.allocPrint(alloc, "{s}/BRIEF.md", .{vault_dir});
    const content = (common.readFileMax(alloc, brief_path, 256 * 1024) catch null) orelse {
        return .{ .last = "", .open = &.{} };
    };

    var in_section = false;
    var in_open = false;
    var last_line: []const u8 = "";
    var open_items: std.ArrayListUnmanaged([]const u8) = .empty;

    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw| {
        const trimmed = std.mem.trimEnd(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "### ")) {
            if (in_section) break;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, trimmed[4..], " "), project)) {
                in_section = true;
            }
            continue;
        }
        if (!in_section) continue;
        if (std.mem.startsWith(u8, trimmed, "## ")) break;

        const ltrim = std.mem.trimStart(u8, trimmed, " \t");
        if (std.mem.startsWith(u8, ltrim, "- **Last:**")) {
            last_line = try alloc.dupe(u8, std.mem.trim(u8, ltrim["- **Last:**".len..], " \t"));
            in_open = false;
        } else if (std.mem.startsWith(u8, ltrim, "- **Open")) {
            in_open = true;
        } else if (in_open and std.mem.startsWith(u8, ltrim, "- ")) {
            if (open_items.items.len < 3) {
                try open_items.append(alloc, try alloc.dupe(u8, std.mem.trim(u8, ltrim[2..], " \t")));
            }
        } else if (std.mem.startsWith(u8, trimmed, "- ")) {
            in_open = false;
        }
    }

    return .{
        .last = last_line,
        .open = try open_items.toOwnedSlice(alloc),
    };
}

fn repoHasCodeFiles(alloc: std.mem.Allocator, repo_dir: []const u8) bool {
    const code_db_path = std.fmt.allocPrint(alloc, "{s}/.atlas/code.db", .{repo_dir}) catch return false;
    if (common.fileExists(alloc, code_db_path)) return true;
    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    gr0b_code.walkRepoFiles(alloc, repo_dir, &files) catch return false;
    return files.items.len > 0;
}

/// Core in-process preflight engine. Performs zero `std.process.exit` calls so tests and CLI share
/// the exact same execution path.
pub fn preflight(alloc: std.mem.Allocator, opts: PreflightOptions) !PreflightReport {
    const now_ts: i64 = opts.now_override orelse @intCast(c.time(null));
    const agent = try detectAgent(alloc, opts.agent);
    const pid = defaultOwnerPid(opts.pid_override);
    const work_dir = try resolveWorkDir(alloc, opts.repo_dir);
    const repo_root_opt = try common.repoRootFrom(alloc, work_dir);
    const effective_repo = repo_root_opt orelse work_dir;

    const proj_opt = try gr0b_brief.dirProject(alloc, opts.home_dir, effective_repo);
    const project = proj_opt orelse "unfiled";

    const explicit_seat_env: ?[]const u8 = if (opts.seat_id) |s| s else if (c.getenv("GR0B_SEAT_ID")) |p| std.mem.span(p) else null;
    const explicit_seat = explicit_seat_env != null and explicit_seat_env.?.len > 0;
    const seat_id = if (explicit_seat)
        try alloc.dupe(u8, explicit_seat_env.?)
    else
        try std.fmt.allocPrint(alloc, "{s}:{s}:{d}", .{ agent, effective_repo, pid });

    // 1. Refresh vault FTS/KG quietly & rebuild BRIEF.md if any session log is newer.
    vault_index.ensureFresh(alloc, opts.vault_dir) catch {};
    _ = gr0b_brief.refreshBriefIfStale(alloc, opts.vault_dir) catch false;

    const db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{opts.vault_dir});
    const db = try vault_index.openDatabase(alloc, db_path);
    defer _ = c.sqlite3_close(db);
    vault_index.ensurePitfallsPopulated(alloc, db, opts.vault_dir) catch {};

    // 2. Task Localization (`locate.queryStructured`) when `<task>` is provided.
    var locate_res = locate.StructuredResult{};
    if (opts.task.len > 0 and repoHasCodeFiles(alloc, effective_repo)) {
        if (gr0b_code.autoIndexIfNeeded(alloc, effective_repo, null)) |_| {
            if (gr0b_code.openCodeDb(alloc, effective_repo, true)) |code_db| {
                defer _ = c.sqlite3_close(code_db);
                locate_res = locate.queryStructured(
                    alloc,
                    code_db,
                    effective_repo,
                    opts.task,
                    locate.envOptions(.{ .top = 5, .top_files = 3, .callees_of = 5, .callees_k = 3 }),
                ) catch locate.StructuredResult{};
            } else |_| {}
        } else |_| {}
    }

    // 3. Union of explicit `--files` and top 3 located files.
    var targets: std.ArrayListUnmanaged([]const u8) = .empty;
    for (opts.explicit_files) |ef| {
        try parseFileListCsv(alloc, ef, &targets);
    }
    for (locate_res.top_files) |lf| {
        try addUniqueFile(alloc, &targets, lf);
    }

    // 4. Register/refresh advisory seat and collect concurrent seat collisions.
    const collisions = try registerSeatAndDetectCollisions(
        alloc,
        db,
        now_ts,
        seat_id,
        explicit_seat,
        agent,
        pid,
        effective_repo,
        project,
        opts.task,
        targets.items,
    );

    // 5. Extract BRIEF.md Last + Open state for this project.
    const brief_state = try extractBriefProjectState(alloc, opts.vault_dir, project);

    // 6. Collect deduplicated guardrails (live anchor-checked pitfalls, negative epistemic deltas, active DRs).
    const disk_repo = common.DiskRepo{ .root = repo_root_opt orelse "" };
    var seen_pitfalls: std.StringHashMapUnmanaged(void) = .empty;
    var blocking_scars: std.ArrayListUnmanaged(GuardPitfall) = .empty;
    var advisory_pitfalls: std.ArrayListUnmanaged(GuardPitfall) = .empty;
    var stale_suppressed: usize = 0;

    var seen_fals: std.StringHashMapUnmanaged(void) = .empty;
    var falsifications: std.ArrayListUnmanaged(GuardFalsification) = .empty;

    var seen_drs: std.StringHashMapUnmanaged(void) = .empty;
    var decisions: std.ArrayListUnmanaged(GuardDecision) = .empty;

    const pit_sql = "SELECT pitfall_id, title, category, blocking, target_anchor, failure_point FROM pitfalls WHERE title LIKE ?1 OR target_anchor LIKE ?1 OR failure_point LIKE ?1 ORDER BY blocking DESC, pitfall_id ASC LIMIT 10;";
    const fals_sql = "SELECT anchor_id, delta_type, after_session, after_state, after_quote FROM epistemic_deltas WHERE (anchor_id LIKE ?1 OR before_quote LIKE ?1 OR after_quote LIKE ?1) AND after_state IN ('CONTRADICTED_BY_AUDIT', 'RETRACTED', 'ABANDONED_DEAD_END') ORDER BY after_timestamp DESC LIMIT 4;";
    const dr_sql =
        \\SELECT e.object_id, COALESCE(ent.name, ''),
        \\  (SELECT s.subject_id FROM kg_edges s WHERE s.predicate='supersedes' AND s.object_id=e.object_id AND s.valid_until=2147483647 LIMIT 1) AS sup_by,
        \\  COALESCE(json_extract(ent.attributes, '$.project'), '')
        \\FROM kg_edges e LEFT JOIN kg_entities ent ON ent.entity_id = e.object_id
        \\WHERE e.predicate = 'references' AND e.object_id LIKE 'decision:%' AND e.valid_until = 2147483647
        \\  AND (e.subject_id IN (SELECT subject_id FROM kg_edges WHERE predicate='modified' AND object_id LIKE ?1 AND valid_until=2147483647) OR e.object_id LIKE ?1 OR ent.name LIKE ?2)
        \\GROUP BY e.object_id ORDER BY COUNT(DISTINCT e.subject_id) DESC, e.object_id DESC LIMIT 6;
    ;
    const Collect = struct {
        fn addPitfall(
            a: std.mem.Allocator,
            pst: *const common.SqlStmt,
            proj_filter: ?[]const u8,
            has_repo: bool,
            drepo: *const common.DiskRepo,
            seen: *std.StringHashMapUnmanaged(void),
            blk_out: *std.ArrayListUnmanaged(GuardPitfall),
            adv_out: *std.ArrayListUnmanaged(GuardPitfall),
            stale_cnt: *usize,
        ) !void {
            const pid_str = pst.text(0);
            if (seen.contains(pid_str)) return;
            const ptitle = pst.text(1);
            const pfail = pst.text(5);
            if (proj_filter) |pf| if (!(gr0b_brief.aboutProject(a, try std.fmt.allocPrint(a, "{s} {s}", .{ ptitle, pfail }), pf) catch false)) return;
            try seen.put(a, try a.dupe(u8, pid_str), {});
            const panchor = pst.text(4);
            if (has_repo and panchor.len > 0 and (try common.checkAnchors(a, drepo.source(), panchor)) == .stale) {
                stale_cnt.* += 1;
                return;
            }
            const gp = GuardPitfall{ .id = try a.dupe(u8, pid_str), .title = try a.dupe(u8, ptitle), .category = try a.dupe(u8, pst.text(2)), .blocking = pst.int(3) != 0, .failure = try a.dupe(u8, pfail) };
            try (if (gp.blocking) blk_out else adv_out).append(a, gp);
        }
        fn addFals(a: std.mem.Allocator, d: ?*c.sqlite3, sql: []const u8, pat: []const u8, cap: usize, seen: *std.StringHashMapUnmanaged(void), out: *std.ArrayListUnmanaged(GuardFalsification)) !void {
            var fst = common.SqlStmt.prepareOpt(d, sql) orelse return;
            defer fst.deinit();
            fst.bindStr(1, pat);
            while ((cap == 0 or out.items.len < cap) and fst.stepRow()) {
                const aid = fst.text(0);
                const dtype = fst.text(1);
                const fkey = try std.fmt.allocPrint(a, "{s}:{s}", .{ aid, dtype });
                if (seen.contains(fkey)) continue;
                try seen.put(a, fkey, {});
                try out.append(a, .{ .anchor_id = try a.dupe(u8, aid), .delta_type = try a.dupe(u8, dtype), .after_session = try a.dupe(u8, fst.text(2)), .after_state = try a.dupe(u8, fst.text(3)), .quote = try a.dupe(u8, fst.text(4)) });
            }
        }
        fn addDr(a: std.mem.Allocator, raw_eid: []const u8, title: []const u8, seen: *std.StringHashMapUnmanaged(void), out: *std.ArrayListUnmanaged(GuardDecision)) !void {
            if (seen.contains(raw_eid)) return;
            try seen.put(a, try a.dupe(u8, raw_eid), {});
            const short_id = if (std.mem.startsWith(u8, raw_eid, "decision:")) raw_eid["decision:".len..] else raw_eid;
            try out.append(a, .{ .id = try a.dupe(u8, short_id), .title = try a.dupe(u8, title) });
        }
    };

    for (targets.items) |tgt| {
        const base = std.fs.path.basename(tgt);
        const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
        const like_tgt = try std.fmt.allocPrint(alloc, "%{s}%", .{tgt});
        const like_base = try std.fmt.allocPrint(alloc, "%{s}%", .{if (base.len >= 3) base else tgt});
        const like_stem = try std.fmt.allocPrint(alloc, "%{s}%", .{if (stem.len >= 3) stem else tgt});

        for ([_][]const u8{ like_tgt, like_base }) |pat| {
            if (common.SqlStmt.prepareOpt(db, pit_sql)) |*pst_v| {
                var pst = pst_v.*;
                defer pst.deinit();
                pst.bindStr(1, pat);
                while (pst.stepRow()) try Collect.addPitfall(alloc, &pst, null, repo_root_opt != null, &disk_repo, &seen_pitfalls, &blocking_scars, &advisory_pitfalls, &stale_suppressed);
            }
            if (std.mem.eql(u8, like_tgt, like_base)) break;
        }
        try Collect.addFals(alloc, db, fals_sql, like_base, 0, &seen_fals, &falsifications);

        if (decisions.items.len < 3) if (common.SqlStmt.prepareOpt(db, dr_sql)) |*dst_v| {
            var dst = dst_v.*;
            defer dst.deinit();
            dst.bindStr(1, like_tgt);
            dst.bindStr(2, like_stem);
            while (decisions.items.len < 3 and dst.stepRow()) {
                if (dst.text(2).len > 0) continue;
                const dr_proj = dst.text(3);
                if (proj_opt) |p| if (dr_proj.len > 0 and !common.stampIncludes(dr_proj, p)) continue;
                try Collect.addDr(alloc, dst.text(0), dst.text(1), &seen_drs, &decisions);
            }
        };
    }

    if (proj_opt) |proj| {
        if (common.SqlStmt.prepareOpt(db, "SELECT pitfall_id, title, category, blocking, target_anchor, failure_point FROM pitfalls WHERE category = 'integrity_open' OR project = ?1 ORDER BY blocking DESC, pitfall_id ASC;")) |*pp_v| {
            var ppst = pp_v.*;
            defer ppst.deinit();
            ppst.bindStr(1, proj);
            while (ppst.stepRow()) try Collect.addPitfall(alloc, &ppst, proj, repo_root_opt != null, &disk_repo, &seen_pitfalls, &blocking_scars, &advisory_pitfalls, &stale_suppressed);
        }
        if (decisions.items.len < 3) if (common.SqlStmt.prepareOpt(db,
            \\SELECT entity_id, COALESCE(name, ''), COALESCE(json_extract(attributes, '$.project'), '') FROM kg_entities
            \\WHERE entity_type = 'decision' AND NOT EXISTS (SELECT 1 FROM kg_edges s WHERE s.predicate='supersedes' AND s.object_id=kg_entities.entity_id AND s.valid_until=2147483647) ORDER BY entity_id DESC;
        )) |*pd_v| {
            var pdst = pd_v.*;
            defer pdst.deinit();
            while (decisions.items.len < 3 and pdst.stepRow()) {
                const dname = pdst.text(1);
                const dproj = pdst.text(2);
                if (!(if (dproj.len > 0) common.stampIncludes(dproj, proj) else (gr0b_brief.aboutProject(alloc, dname, proj) catch false))) continue;
                try Collect.addDr(alloc, pdst.text(0), dname, &seen_drs, &decisions);
            }
        };
    }

    if (opts.task.len >= 3 and falsifications.items.len < 3) {
        var words_it = std.mem.tokenizeAny(u8, opts.task, " \t,;:()[]\"'`");
        while (words_it.next()) |tok| {
            if (tok.len < 4 or falsifications.items.len >= 3) continue;
            try Collect.addFals(alloc, db, fals_sql, try std.fmt.allocPrint(alloc, "%{s}%", .{tok}), 3, &seen_fals, &falsifications);
        }
    }

    return .{
        .agent = agent,
        .seat_id = seat_id,
        .pid = pid,
        .repo_dir = effective_repo,
        .project = project,
        .task = opts.task,
        .target_files = try targets.toOwnedSlice(alloc),
        .collisions = collisions,
        .blocking_scars = try blocking_scars.toOwnedSlice(alloc),
        .falsifications = try falsifications.toOwnedSlice(alloc),
        .locate_hits = locate_res.hits,
        .brief_last = brief_state.last,
        .brief_open = brief_state.open,
        .unpromoted_shortcuts = if (project.len > 0)
            (gr0b_doctor.collectUnpromotedShortcuts(alloc, opts.vault_dir, project) catch &.{})
        else
            &.{},
        .advisory_pitfalls = try advisory_pitfalls.toOwnedSlice(alloc),
        .decisions = try decisions.toOwnedSlice(alloc),
        .stale_scars_suppressed = stale_suppressed,
    };
}

fn singleLineClip(alloc: std.mem.Allocator, text: []const u8, max_bytes: usize) ![]const u8 {
    return common.collapseClip(alloc, text, max_bytes, " ...");
}

/// Renders `PreflightReport` into a strict priority-ordered text block guaranteed `<= budget` bytes.
pub fn renderPreflightText(
    alloc: std.mem.Allocator,
    rep: PreflightReport,
    budget: usize,
    out: *OutputBuffer,
) !void {
    if (budget == 0) return;

    const pid_tag = if (rep.pid > 0)
        try std.fmt.allocPrint(alloc, ", pid {d}", .{rep.pid})
    else
        "";
    const stale_tag = if (rep.stale_scars_suppressed > 0)
        try std.fmt.allocPrint(alloc, " · {d} stale suppressed", .{rep.stale_scars_suppressed})
    else
        "";
    const header = try std.fmt.allocPrint(
        alloc,
        "=== GR0B PREFLIGHT [{s}] (seat: {s}{s}{s}) ===\n",
        .{ rep.project, rep.agent, pid_tag, stale_tag },
    );
    if (header.len >= budget) {
        try out.writeAll(epistemic.utf8Prefix(header, budget));
        return;
    }

    var lines: std.ArrayListUnmanaged([]const u8) = .empty;

    // Priority 1: Live seat collisions.
    for (rep.collisions) |col| {
        const age_min = @divFloor(col.age_secs, 60);
        const task_snip = if (col.task.len > 0) try singleLineClip(alloc, col.task, 70) else "active session";
        const files_note = if (col.overlap_files.len > 0)
            try std.fmt.allocPrint(alloc, " [overlap: {s}]", .{try singleLineClip(alloc, col.overlap_files, 60)})
        else
            "";
        const col_meta = if (col.pid > 0)
            try std.fmt.allocPrint(alloc, "pid {d}, {d}m ago", .{ col.pid, age_min })
        else
            try std.fmt.allocPrint(alloc, "{d}m ago", .{age_min});
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "! SEAT COLLISION: {s} ({s}) — \"{s}\"{s}\n",
            .{ col.agent, col_meta, task_snip, files_note },
        ));
    }

    // Priority 2: Active BLOCKING scars & falsifications.
    for (rep.blocking_scars) |sc| {
        const rest = epistemic.afterTitle(sc.failure, sc.title);
        const body = if (rest.len > 0)
            try std.fmt.allocPrint(alloc, "{s}: {s}", .{ sc.title, rest })
        else
            sc.title;
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "! SCAR [{s}] {s}\n",
            .{ sc.id, try singleLineClip(alloc, body, 150) },
        ));
    }
    for (rep.falsifications) |fl| {
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "! FALSIFIED [{s}] ({s}, {s}): {s}\n",
            .{ fl.anchor_id, fl.after_state, fl.after_session, try singleLineClip(alloc, fl.quote, 130) },
        ));
    }

    // Priority 3: Top 5 locate symbol hits.
    for (rep.locate_hits, 0..) |hit, idx| {
        const prefix = if (idx == 0) "Locate:\n" else "";
        const calls_part = if (hit.calls.len > 0)
            try std.fmt.allocPrint(alloc, " [{s}: {s}]", .{ hit.calls_label, try singleLineClip(alloc, hit.calls, 60) })
        else
            "";
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "{s}  {d}. {s}:{d}-{d}  {s}  ({s}){s}\n",
            .{
                prefix,
                idx + 1,
                hit.rel_path,
                hit.line_start,
                hit.line_end,
                try singleLineClip(alloc, hit.signature, 76),
                try singleLineClip(alloc, hit.why, 44),
                calls_part,
            },
        ));
    }

    // Priority 4: BRIEF.md Last + Open bullets.
    if (rep.brief_last.len > 0) {
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "Last: {s}\n",
            .{try singleLineClip(alloc, rep.brief_last, 160)},
        ));
    }
    for (rep.brief_open, 0..) |op, idx| {
        const lead = if (idx == 0) "Open: " else "      ";
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "{s}- {s}\n",
            .{ lead, try singleLineClip(alloc, op, 140) },
        ));
    }

    // Priority 4.5: Recurring unpromoted shortcuts (3+ sessions touching a file with shortcuts).
    for (rep.unpromoted_shortcuts) |us| {
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "~ UNPROMOTED SHORTCUT [{s}] ({d} sessions, latest {s}): {s}\n",
            .{ us.file_path, us.session_count, us.latest_session, try singleLineClip(alloc, us.sample_note, 96) },
        ));
    }

    // Priority 5: Advisory pitfalls & up to 3 active project-scoped DR-NNN cards.
    for (rep.advisory_pitfalls) |ap| {
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "~ Pitfall [{s}] {s}\n",
            .{ ap.id, try singleLineClip(alloc, ap.title, 120) },
        ));
    }
    for (rep.decisions) |dr| {
        try lines.append(alloc, try std.fmt.allocPrint(
            alloc,
            "DR: {s} — {s}\n",
            .{ dr.id, try singleLineClip(alloc, dr.title, 120) },
        ));
    }

    if (lines.items.len == 0) {
        const empty_msg = "Clean slate: no seat collisions, active scars, or prior BRIEF threads here.\n";
        if (header.len + empty_msg.len <= budget) {
            try out.writeAll(header);
            try out.writeAll(empty_msg);
        } else {
            try out.writeAll(header);
        }
        return;
    }

    var total_len: usize = header.len;
    for (lines.items) |ln| total_len += ln.len;

    try out.writeAll(header);
    if (total_len <= budget) {
        for (lines.items) |ln| try out.writeAll(ln);
        return;
    }

    // Strict priority truncation with reserved byte allowance for the omitted-count footer.
    const max_footer_reserve: usize = 52;
    var included: usize = 0;
    for (lines.items) |ln| {
        if (out.list.items.len + ln.len + max_footer_reserve <= budget) {
            try out.writeAll(ln);
            included += 1;
        } else {
            break;
        }
    }
    const omitted = lines.items.len - included;
    const footer = try std.fmt.allocPrint(alloc, "... +{d} item(s) omitted (budget {d}B)\n", .{ omitted, budget });
    if (out.list.items.len + footer.len <= budget) {
        try out.writeAll(footer);
    } else if (budget > out.list.items.len) {
        try out.writeAll(epistemic.utf8Prefix(footer, budget - out.list.items.len));
    }
}

pub fn renderPreflightJson(rep: PreflightReport, out: *OutputBuffer) !void {
    try out.writeJsonField("{\n  \"agent\": ", rep.agent);
    try out.writeJsonField(",\n  \"seat_id\": ", rep.seat_id);
    try out.print(",\n  \"pid\": {d}", .{rep.pid});
    try out.writeJsonField(",\n  \"project\": ", rep.project);
    try out.writeJsonField(",\n  \"repo_dir\": ", rep.repo_dir);
    try out.writeJsonField(",\n  \"task\": ", rep.task);
    try out.print(",\n  \"stale_scars_suppressed\": {d},\n  \"target_files\": [", .{rep.stale_scars_suppressed});
    for (rep.target_files, 0..) |tf, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonStr(tf);
    }
    try out.writeAll("],\n  \"seat_collisions\": [");
    for (rep.collisions, 0..) |col, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonField("{\"agent\": ", col.agent);
        try out.print(", \"pid\": {d}, \"age_secs\": {d}", .{ col.pid, col.age_secs });
        try out.writeJsonField(", \"task\": ", col.task);
        try out.writeJsonField(", \"overlap_files\": ", col.overlap_files);
        try out.writeByte('}');
    }
    try out.writeAll("],\n  \"blocking_scars\": [");
    for (rep.blocking_scars, 0..) |sc, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonField("{\"id\": ", sc.id);
        try out.writeJsonField(", \"title\": ", sc.title);
        try out.writeJsonField(", \"failure\": ", sc.failure);
        try out.writeByte('}');
    }
    try out.writeAll("],\n  \"falsifications\": [");
    for (rep.falsifications, 0..) |fl, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonField("{\"anchor_id\": ", fl.anchor_id);
        try out.writeJsonField(", \"state\": ", fl.after_state);
        try out.writeJsonField(", \"session\": ", fl.after_session);
        try out.writeJsonField(", \"quote\": ", fl.quote);
        try out.writeByte('}');
    }
    try out.writeAll("],\n  \"locate_hits\": [");
    for (rep.locate_hits, 0..) |h, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonField("{\"symbol_id\": ", h.symbol_id);
        try out.writeJsonField(", \"rel_path\": ", h.rel_path);
        try out.print(", \"line_start\": {d}, \"line_end\": {d}, \"score\": {d:.3}", .{ h.line_start, h.line_end, h.rel_score });
        try out.writeJsonField(", \"signature\": ", h.signature);
        try out.writeJsonField(", \"why\": ", h.why);
        try out.writeJsonField(", \"calls\": ", h.calls);
        try out.writeByte('}');
    }
    try out.writeJsonField("],\n  \"brief\": {\"last\": ", rep.brief_last);
    try out.writeAll(", \"open\": [");
    for (rep.brief_open, 0..) |op, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonStr(op);
    }
    try out.writeAll("]},\n  \"advisory_pitfalls\": [");
    for (rep.advisory_pitfalls, 0..) |ap, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonField("{\"id\": ", ap.id);
        try out.writeJsonField(", \"title\": ", ap.title);
        try out.writeByte('}');
    }
    try out.writeAll("],\n  \"unpromoted_shortcuts\": [");
    for (rep.unpromoted_shortcuts, 0..) |us, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonField("{\"file_path\": ", us.file_path);
        try out.print(", \"session_count\": {d}", .{us.session_count});
        try out.writeJsonField(", \"latest_session\": ", us.latest_session);
        try out.writeJsonField(", \"sample_note\": ", us.sample_note);
        try out.writeByte('}');
    }
    try out.writeAll("],\n  \"decisions\": [");
    for (rep.decisions, 0..) |dr, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonField("{\"id\": ", dr.id);
        try out.writeJsonField(", \"title\": ", dr.title);
        try out.writeByte('}');
    }
    try out.writeAll("]\n}\n");
}

// ── Git Changed Files & Session Log Generation ───────────────────────────────

fn formatPathForLog(alloc: std.mem.Allocator, home_dir: []const u8, repo_dir: []const u8, raw_path: []const u8) ![]const u8 {
    const p = std.mem.trim(u8, raw_path, " \t\r\n\"'`");
    if (p.len == 0) return "";
    const base_repo = std.mem.trimEnd(u8, repo_dir, "/");
    const abs = if (std.mem.eql(u8, p, "."))
        try alloc.dupe(u8, base_repo)
    else if (std.mem.startsWith(u8, p, "/") or std.mem.startsWith(u8, p, "~/"))
        try alloc.dupe(u8, p)
    else
        try std.fmt.allocPrint(alloc, "{s}/{s}", .{ base_repo, p });
    if (common.stripHomeRel(alloc, home_dir, abs)) |rel| return try std.fmt.allocPrint(alloc, "~/{s}", .{rel});
    return abs;
}

/// Collects modified + untracked code/doc files from `git status --porcelain` without `/bin/sh`.
pub fn collectGitChangedFiles(alloc: std.mem.Allocator, home_dir: []const u8, repo_dir: []const u8) ![]const []const u8 {
    const git_bins = [_][]const u8{ "/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git" };
    const bin = for (git_bins) |gb| {
        if (common.fileExists(alloc, gb)) break gb;
    } else return &.{};

    const repo_root = (try common.repoRootFrom(alloc, repo_dir)) orelse return &.{};
    var cap = OutputBuffer{ .alloc = alloc };
    const argv = [_][]const u8{ bin, "-C", repo_root, "status", "--porcelain", "-uall" };
    if ((common.runArgvCapture(alloc, bin, &argv, &cap) catch 1) != 0) return &.{};

    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, cap.list.items, '\n');
    while (lines.next()) |line| {
        if (line.len < 4) continue;
        var rel = std.mem.trim(u8, line[3..], " \t\r\"");
        if (std.mem.indexOf(u8, rel, " -> ")) |arrow| rel = std.mem.trim(u8, rel[arrow + 4 ..], " \t\r\"");
        if (rel.len == 0 or common.hasPrefixAny(rel, &.{ ".atlas/", "zig-out/", ".zig-cache/", "node_modules/" })) continue;
        const formatted = try formatPathForLog(alloc, home_dir, repo_root, rel);
        if (formatted.len > 0) try addUniqueFile(alloc, &files, formatted);
    }
    return files.toOwnedSlice(alloc);
}

fn nextSessionLogPath(alloc: std.mem.Allocator, vault_dir: []const u8, agent: []const u8) !struct { path: []const u8, rel_path: []const u8, heading_ts: []const u8 } {
    const now_epoch: i64 = @intCast(c.time(null));
    const agent_dir = try std.fmt.allocPrint(alloc, "{s}/session-logs/{s}", .{ vault_dir, agent });
    try common.ensureDirRecursive(alloc, agent_dir);
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    const base_stem = try alloc.dupe(u8, common.formatLocalStamp(now_epoch, '_', '-', &b1));
    const heading_ts = try alloc.dupe(u8, common.formatLocalStamp(now_epoch, ' ', ':', &b2));
    var stem = base_stem;
    var suffix: usize = 2;
    while (true) : (suffix += 1) {
        const full = try std.fmt.allocPrint(alloc, "{s}/{s}.md", .{ agent_dir, stem });
        if (!common.fileExists(alloc, full)) {
            const rel = try std.fmt.allocPrint(alloc, "session-logs/{s}/{s}.md", .{ agent, stem });
            return .{ .path = full, .rel_path = rel, .heading_ts = heading_ts };
        }
        stem = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ base_stem, suffix });
    }
}

fn writeBulletsSection(out: *OutputBuffer, raw: []const u8) !void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        try out.writeAll("- none\n");
        return;
    }
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |ln_raw| {
        const ln = std.mem.trim(u8, ln_raw, " \t\r");
        if (ln.len == 0) continue;
        if (std.mem.startsWith(u8, ln, "- ") or std.mem.startsWith(u8, ln, "* ")) {
            try out.print("{s}\n", .{ln});
        } else {
            try out.print("- {s}\n", .{ln});
        }
    }
}

fn expandFiveChecks(checks_raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, checks_raw, " \t\r\n");
    if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "clean")) {
        return "court: clean | future: clean | answer key: clean | swallow: clean | narrowing: clean";
    }
    return t;
}

/// Creates a pre-populated 7-heading session log template in `~/.gr0b/session-logs/<agent>/`.
pub fn initSessionLog(
    alloc: std.mem.Allocator,
    vault_dir: []const u8,
    home_dir: []const u8,
    repo_opt: ?[]const u8,
    agent_opt: ?[]const u8,
    project_opt: ?[]const u8,
) ![]const u8 {
    const agent = try detectAgent(alloc, agent_opt);
    const work_dir = try resolveWorkDir(alloc, repo_opt);
    const detected_proj = try gr0b_brief.dirProject(alloc, home_dir, work_dir);
    const project = project_opt orelse detected_proj orelse "unfiled";
    const changed = try collectGitChangedFiles(alloc, home_dir, work_dir);
    const target = try nextSessionLogPath(alloc, vault_dir, agent);

    var buf = OutputBuffer{ .alloc = alloc };
    try buf.print("# Session — {s} ({s})\n\n", .{ target.heading_ts, project });
    try buf.writeAll("## What was worked on\n- TODO: summarize what was built or fixed\n\n");
    try buf.writeAll("## Key decisions made\n- none\n\n");
    try buf.writeAll("## Files changed\n");
    if (changed.len > 0) {
        for (changed) |fp| {
            try buf.print("- `{s}`\n", .{fp});
        }
    } else {
        const formatted_dir = try formatPathForLog(alloc, home_dir, work_dir, ".");
        try buf.print("- `{s}` (no modified git files detected at init)\n", .{formatted_dir});
    }
    try buf.writeAll("\n## Shortcuts taken\n- none\n\n");
    try buf.writeAll("## Unverified\n- none\n\n");
    try buf.writeAll("## Five checks\ncourt: clean | future: clean | answer key: clean | swallow: clean | narrowing: clean\n\n");
    try buf.writeAll("## Open threads / next steps\n- none\n");

    try common.writeFileAtomic(alloc, target.path, buf.list.items);
    return target.path;
}

fn hasSubstantiveDecisionWithoutDr(text: []const u8) bool {
    var in_decisions = false;
    var has_substantive = false;
    var has_dr = false;

    var line_it = std.mem.splitScalar(u8, text, '\n');
    while (line_it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "## ")) {
            in_decisions = std.ascii.startsWithIgnoreCase(std.mem.trim(u8, line[3..], " \t"), "Key decisions made");
            continue;
        }
        if (!in_decisions or line.len == 0) continue;
        if (common.extractDrId(line) != null) has_dr = true;
        const item = if (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* "))
            std.mem.trim(u8, line[2..], " \t\r")
        else
            line;
        if (common.isBenignNone(item, false) or
            std.ascii.startsWithIgnoreCase(item, "no architectural decision") or
            std.ascii.startsWithIgnoreCase(item, "no new decision")) continue;
        has_substantive = true;
    }
    return has_substantive and !has_dr;
}

fn inferAgentFromLogPath(log_path: []const u8) ?[]const u8 {
    if (std.fs.path.dirname(log_path)) |parent| {
        if (std.fs.path.dirname(parent)) |grand| {
            if (std.mem.eql(u8, std.fs.path.basename(grand), "session-logs")) {
                const ag = std.fs.path.basename(parent);
                if (ag.len > 0) return ag;
            }
        }
    }
    return null;
}

/// Core session close engine (supports file mode and flag mode). Validates log structure, Five Checks,
/// anti-sycophancy gate, and `--strict-dr` BEFORE writing/attesting/indexing.
pub fn closeSession(
    alloc: std.mem.Allocator,
    opts: CloseOptions,
    diag_out: *OutputBuffer,
) CloseError!CloseResult {
    const work_dir = resolveWorkDir(alloc, opts.repo_dir) catch ".";
    const inferred_agent = if (opts.agent != null)
        opts.agent
    else if (opts.log_path) |lp|
        inferAgentFromLogPath(lp)
    else
        null;
    const agent = detectAgent(alloc, inferred_agent) catch "unknown";
    const pid = defaultOwnerPid(opts.pid_override);

    var log_content: []const u8 = "";
    var final_path: []const u8 = "";
    var rel_path: []const u8 = "";
    var need_write = false;

    if (opts.log_path) |lp| {
        log_content = (common.readFileMax(alloc, lp, 2 * 1024 * 1024) catch null) orelse {
            diag_out.print("gr0b close: cannot read session log '{s}'.\n", .{lp}) catch {};
            return error.LogFileUnreadable;
        };
        const logs_prefix = std.fmt.allocPrint(alloc, "{s}/session-logs/", .{opts.vault_dir}) catch "";
        if (logs_prefix.len > 0 and std.mem.startsWith(u8, lp, logs_prefix)) {
            final_path = lp;
            rel_path = lp[opts.vault_dir.len + 1 ..];
            need_write = false;
        } else {
            const target = nextSessionLogPath(alloc, opts.vault_dir, agent) catch return error.LogFileUnreadable;
            final_path = target.path;
            rel_path = target.rel_path;
            need_write = true;
        }
    } else if (opts.worked) |worked_text| {
        const detected_proj = (gr0b_brief.dirProject(alloc, opts.home_dir, work_dir) catch null);
        const project = opts.project orelse detected_proj orelse "unfiled";
        const target = nextSessionLogPath(alloc, opts.vault_dir, agent) catch return error.LogFileUnreadable;
        final_path = target.path;
        rel_path = target.rel_path;
        need_write = true;

        var file_items: std.ArrayListUnmanaged([]const u8) = .empty;
        if (opts.files) |explicit_f| {
            var raw_list: std.ArrayListUnmanaged([]const u8) = .empty;
            parseFileListCsv(alloc, explicit_f, &raw_list) catch {};
            for (raw_list.items) |rf| {
                if (std.ascii.eqlIgnoreCase(rf, "none")) continue;
                const fmt_p = formatPathForLog(alloc, opts.home_dir, work_dir, rf) catch rf;
                if (fmt_p.len > 0) addUniqueFile(alloc, &file_items, fmt_p) catch {};
            }
        } else {
            const git_files = collectGitChangedFiles(alloc, opts.home_dir, work_dir) catch &.{};
            for (git_files) |gf| addUniqueFile(alloc, &file_items, gf) catch {};
        }

        var md = OutputBuffer{ .alloc = alloc };
        md.print("# Session — {s} ({s})\n\n", .{ target.heading_ts, project }) catch unreachable;
        md.writeAll("## What was worked on\n") catch unreachable;
        writeBulletsSection(&md, worked_text) catch unreachable;
        md.writeAll("\n## Key decisions made\n") catch unreachable;
        writeBulletsSection(&md, opts.decisions) catch unreachable;
        md.writeAll("\n## Files changed\n") catch unreachable;
        if (file_items.items.len > 0) {
            for (file_items.items) |fi| {
                md.print("- `{s}`\n", .{fi}) catch unreachable;
            }
        } else {
            const repo_hint = formatPathForLog(alloc, opts.home_dir, work_dir, ".") catch work_dir;
            md.print("- none (`{s}`)\n", .{repo_hint}) catch unreachable;
        }
        md.writeAll("\n## Shortcuts taken\n") catch unreachable;
        writeBulletsSection(&md, opts.shortcuts) catch unreachable;
        md.writeAll("\n## Unverified\n") catch unreachable;
        writeBulletsSection(&md, opts.unverified) catch unreachable;
        md.print("\n## Five checks\n{s}\n\n", .{expandFiveChecks(opts.checks)}) catch unreachable;
        md.writeAll("## Open threads / next steps\n") catch unreachable;
        writeBulletsSection(&md, opts.next) catch unreachable;
        log_content = md.list.items;
    } else {
        diag_out.writeAll("gr0b close: provide a <log_path> or --worked \"...\".\n") catch {};
        return error.MissingLogInput;
    }

    // 1. Structural + Five Checks + Anti-Sycophancy Gate BEFORE writing or indexing.
    gr0b_doctor.verifySessionLogText(alloc, log_content, diag_out) catch |verr| {
        switch (verr) {
            error.MissingRequiredHeading => {
                diag_out.writeAll("Fix: include all 7 sections (`gr0b log init` creates the template).\n") catch {};
                return error.MissingRequiredHeading;
            },
            error.MissingFiveChecksKey => {
                diag_out.writeAll("Fix: include all 5 check keys: `court: ... | future: ... | answer key: ... | swallow: ... | narrowing: ...`.\n") catch {};
                return error.MissingFiveChecksKey;
            },
            error.IntegrityAntiSycophancyViolation => {
                diag_out.writeAll("Fix: update the relevant check(s) in '## Five checks' to name the declared shortcut instead of marking all 5 'clean'.\n") catch {};
                return error.IntegrityAntiSycophancyViolation;
            },
            else => return error.LogFileUnreadable,
        }
    };

    // 2. Check substantive decisions lacking a DR-NNN citation.
    var dr_warning: ?[]const u8 = null;
    if (hasSubstantiveDecisionWithoutDr(log_content)) {
        const msg = "warning: '## Key decisions made' describes a decision without citing a DR-NNN record (create one with `gr0b decisions new ...`).\n";
        if (opts.strict_dr) {
            diag_out.writeAll("gr0b close (--strict-dr): ") catch {};
            diag_out.writeAll(msg) catch {};
            return error.StrictDrMissingCitation;
        }
        dr_warning = msg;
    }

    // 3. Write verified log atomically (if generated or staged from outside session-logs/).
    if (need_write) {
        common.writeFileAtomic(alloc, final_path, log_content) catch {
            diag_out.print("gr0b close: failed to write '{s}'.\n", .{final_path}) catch {};
            return error.LogFileUnreadable;
        };
    }

    // 4. Seal SHA-256 in `transcript_attestations`, clear `active_seats`, refresh BRIEF + FTS/KG + epistemic deltas.
    const sha_hex = vault_index.computeSha256Hex(alloc, final_path) catch @as([64]u8, @splat('0'));
    const db_path = std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{opts.vault_dir}) catch return error.LogFileUnreadable;
    if (vault_index.openDatabase(alloc, db_path)) |db| {
        defer _ = c.sqlite3_close(db);

        if (common.SqlStmt.prepareOpt(db, "INSERT OR REPLACE INTO transcript_attestations(rel_path, size_bytes, sha256, attested_at) VALUES (?1, ?2, ?3, unixepoch());")) |*ast_v| {
            var ast = ast_v.*;
            defer ast.deinit();
            ast.bindStr(1, rel_path);
            ast.bindInt(2, @intCast(log_content.len));
            ast.bindStr(3, &sha_hex);
            _ = ast.stepDone();
        }

        const seat_env: ?[]const u8 = if (opts.seat_id) |s| s else if (c.getenv("GR0B_SEAT_ID")) |p| std.mem.span(p) else null;
        releaseSeat(db, seat_env, agent, work_dir, pid);
        if (common.repoRootFrom(alloc, work_dir) catch null) |rroot| {
            if (!std.mem.eql(u8, rroot, work_dir)) {
                releaseSeat(db, seat_env, agent, rroot, pid);
            }
        }
    } else |_| {}

    {
        var brief_arena = std.heap.ArenaAllocator.init(alloc);
        defer brief_arena.deinit();
        _ = gr0b_brief.rewriteBrief(brief_arena.allocator(), opts.vault_dir, 14, 60) catch {};
    }

    {
        var sync_arena = std.heap.ArenaAllocator.init(alloc);
        defer sync_arena.deinit();
        var sync_buf = OutputBuffer{ .alloc = sync_arena.allocator() };
        vault_index.sync(sync_arena.allocator(), opts.vault_dir, &sync_buf) catch {};
    }

    if (vault_index.openDatabase(alloc, db_path)) |db2| {
        defer _ = c.sqlite3_close(db2);
        _ = epistemic.syncEpistemicDeltas(alloc, db2, opts.vault_dir) catch 0;
    } else |_| {}

    return .{
        .log_path = final_path,
        .rel_path = rel_path,
        .sha256 = sha_hex,
        .size_bytes = log_content.len,
        .dr_warning = dr_warning,
    };
}

// ── CLI Entrypoints (`gr0b preflight`, `gr0b log`, `gr0b close`) ─────────────

pub fn runPreflightCli(alloc: std.mem.Allocator, io: std.Io, vault_dir: []const u8, home_dir: []const u8, args: []const [:0]const u8) !void {
    var task: []const u8 = "";
    var explicit_files: std.ArrayListUnmanaged([]const u8) = .empty;
    var agent: ?[]const u8 = null;
    var seat_id: ?[]const u8 = null;
    var pid_override: ?i64 = null;
    var repo_dir: ?[]const u8 = null;
    var budget: usize = default_budget_bytes;
    var json_mode = false;

    const cli = @import("cli.zig");
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (cli.matchOpt(args, &i, "--files")) |v| {
            try explicit_files.append(alloc, v);
        } else if (cli.matchOpt(args, &i, "--agent")) |v| {
            agent = v;
        } else if (cli.matchOpt(args, &i, "--seat")) |v| {
            seat_id = v;
        } else if (cli.matchOpt(args, &i, "--pid")) |v| {
            pid_override = std.fmt.parseInt(i64, v, 10) catch null;
        } else if (cli.matchOpt(args, &i, "--repo")) |v| {
            repo_dir = v;
        } else if (cli.matchOpt(args, &i, "--budget")) |v| {
            budget = std.fmt.parseInt(usize, v, 10) catch default_budget_bytes;
        } else if (std.mem.eql(u8, args[i], "--json")) {
            json_mode = true;
        } else if (!std.mem.startsWith(u8, args[i], "-")) {
            task = args[i];
        }
    }
    const rep = try preflight(alloc, .{ .vault_dir = vault_dir, .home_dir = home_dir, .repo_dir = repo_dir, .task = task, .explicit_files = explicit_files.items, .agent = agent, .seat_id = seat_id, .pid_override = pid_override, .budget = budget });
    var out = OutputBuffer{ .alloc = alloc };
    if (json_mode) try renderPreflightJson(rep, &out) else try renderPreflightText(alloc, rep, budget, &out);
    try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
}

pub fn runLogCli(alloc: std.mem.Allocator, io: std.Io, vault_dir: []const u8, home_dir: []const u8, args: []const [:0]const u8) !void {
    const cli = @import("cli.zig");
    const usage =
        \\Usage:
        \\  gr0b log init [--agent <name>] [--project <p>] [--repo <dir>]
        \\  gr0b log verify <path>
        \\
        \\Creates a 7-heading session log template pre-populated with git-modified files,
        \\or verifies an existing session log before closing.
        \\
    ;
    if (cli.hasHelp(args)) return std.Io.File.stdout().writeStreamingAll(io, usage);
    if (args.len == 0) {
        try std.Io.File.stderr().writeStreamingAll(io, "gr0b log: missing subcommand ('init' or 'verify').\n" ++ usage);
        std.process.exit(2);
    }
    const sub: []const u8 = args[0];
    if (std.mem.eql(u8, sub, "verify")) {
        if (args.len != 2) {
            try std.Io.File.stderr().writeStreamingAll(io, "gr0b log verify: expected <path>.\nUsage: gr0b log verify <path>\n");
            std.process.exit(2);
        }
        var doc_argv = [_][:0]const u8{ try cStr(alloc, "gr0b-doctor"), try cStr(alloc, "--verify-log"), args[1] };
        return gr0b_doctor.runWithArgs(alloc, io, &doc_argv);
    }
    if (!std.mem.eql(u8, sub, "init")) {
        try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(alloc, "gr0b log: unknown subcommand '{s}'. Expected 'init' or 'verify'.\n", .{sub}));
        std.process.exit(2);
    }
    var agent: ?[]const u8 = null;
    var project: ?[]const u8 = null;
    var repo_dir: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (cli.matchOpt(args, &i, "--agent")) |v| {
            agent = v;
        } else if (cli.matchOpt(args, &i, "--project")) |v| {
            project = v;
        } else if (cli.matchOpt(args, &i, "--repo")) |v| {
            repo_dir = v;
        } else {
            try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(alloc, "gr0b log init: unknown option '{s}'.\n{s}", .{ args[i], usage }));
            std.process.exit(2);
        }
    }
    const created = try initSessionLog(alloc, vault_dir, home_dir, repo_dir, agent, project);
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(alloc, "{s}\n", .{created}));
}

pub fn runCloseCli(alloc: std.mem.Allocator, io: std.Io, vault_dir: []const u8, home_dir: []const u8, args: []const [:0]const u8) !void {
    const cli = @import("cli.zig");
    var log_path: ?[]const u8 = null;
    var agent: ?[]const u8 = null;
    var project: ?[]const u8 = null;
    var seat_id: ?[]const u8 = null;
    var pid_override: ?i64 = null;
    var repo_dir: ?[]const u8 = null;
    var worked: ?[]const u8 = null;
    var decisions: []const u8 = "none";
    var files: ?[]const u8 = null;
    var shortcuts: []const u8 = "none";
    var unverified: []const u8 = "none";
    var checks: []const u8 = "clean";
    var next: []const u8 = "none";
    var strict_dr = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (cli.matchOpt(args, &i, "--agent")) |v| {
            agent = v;
        } else if (cli.matchOpt(args, &i, "--project")) |v| {
            project = v;
        } else if (cli.matchOpt(args, &i, "--seat")) |v| {
            seat_id = v;
        } else if (cli.matchOpt(args, &i, "--pid")) |v| {
            pid_override = std.fmt.parseInt(i64, v, 10) catch null;
        } else if (cli.matchOpt(args, &i, "--repo")) |v| {
            repo_dir = v;
        } else if (cli.matchOpt(args, &i, "--worked")) |v| {
            worked = v;
        } else if (cli.matchOpt(args, &i, "--decisions")) |v| {
            decisions = v;
        } else if (cli.matchOpt(args, &i, "--files")) |v| {
            files = v;
        } else if (cli.matchOpt(args, &i, "--shortcuts")) |v| {
            shortcuts = v;
        } else if (cli.matchOpt(args, &i, "--unverified")) |v| {
            unverified = v;
        } else if (cli.matchOpt(args, &i, "--checks")) |v| {
            checks = v;
        } else if (cli.matchOpt(args, &i, "--next")) |v| {
            next = v;
        } else if (std.mem.eql(u8, args[i], "--strict-dr")) {
            strict_dr = true;
        } else if (!std.mem.startsWith(u8, args[i], "-")) {
            log_path = args[i];
        }
    }

    if (log_path == null and worked == null) {
        try std.Io.File.stderr().writeStreamingAll(
            io,
            "gr0b close: provide a <log_path> or --worked \"...\".\nUsage: gr0b close [<log_path>] [--worked \"...\"] [--agent <name>] [--decisions \"...\"] [--files \"...\"] [--shortcuts \"none\"] [--unverified \"none\"] [--checks \"clean\"] [--next \"...\"] [--strict-dr] [--repo <dir>]\n",
        );
        std.process.exit(2);
    }

    var diag = OutputBuffer{ .alloc = alloc };
    const res = closeSession(alloc, .{
        .vault_dir = vault_dir,
        .home_dir = home_dir,
        .repo_dir = repo_dir,
        .log_path = log_path,
        .agent = agent,
        .project = project,
        .seat_id = seat_id,
        .pid_override = pid_override,
        .worked = worked,
        .decisions = decisions,
        .files = files,
        .shortcuts = shortcuts,
        .unverified = unverified,
        .checks = checks,
        .next = next,
        .strict_dr = strict_dr,
    }, &diag) catch |err| {
        if (diag.list.items.len > 0) {
            try std.Io.File.stderr().writeStreamingAll(io, diag.list.items);
        }
        const code: u8 = if (err == error.MissingLogInput) 2 else 1;
        std.process.exit(code);
    };

    if (res.dr_warning) |w| {
        const wmsg = try std.fmt.allocPrint(alloc, "[gr0b close] {s}", .{w});
        try std.Io.File.stderr().writeStreamingAll(io, wmsg);
    }
    const msg = try std.fmt.allocPrint(
        alloc,
        "Closed session: {s} (sha256: {s}, seat released, BRIEF.md updated)\n",
        .{ res.log_path, res.sha256[0..12] },
    );
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

// ── Unit & Two-Agent Integration Tests ───────────────────────────────────────

test "active_seats: TTL expiry and dead-PID pruning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    try @import("schema.zig").ensureSchema(db);

    const self_pid: i64 = @intCast(c.getpid());
    // Insert 1 expired seat, 1 dead-PID seat (99999999), and 1 live seat (self_pid).
    try common.execSql(db,
        \\INSERT INTO active_seats(seat_id, agent, pid, cwd, project, task, target_files, started_at, expires_at) VALUES
        \\ ('expired-seat', 'codex', 1, '/tmp/r', 'r', 'old', '', 100, 200),
        \\ ('dead-pid-seat', 'gemini', 99999999, '/tmp/r', 'r', 'crashed', '', 900, 9999);
    );
    {
        const ins_live = "INSERT INTO active_seats(seat_id, agent, pid, cwd, project, task, target_files, started_at, expires_at) VALUES ('live-seat', 'claude', ?1, '/tmp/r', 'r', 'active', 'src/a.zig', 950, 9999);";
        var st: ?*c.sqlite3_stmt = null;
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, ins_live.ptr, @intCast(ins_live.len), &st, null));
        defer _ = c.sqlite3_finalize(st);
        _ = c.sqlite3_bind_int64(st, 1, self_pid);
        try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(st));
    }

    const live = try listAndPruneLiveSeats(a, db, 1000);
    try std.testing.expectEqual(@as(usize, 1), live.len);
    try std.testing.expectEqualStrings("live-seat", live[0].seat_id);
    try std.testing.expectEqualStrings("claude", live[0].agent);
}

test "two-agent integration: claude + gemini preflight collision, locate+guard fusion, <=1600B cap, and close anti-sycophancy + attestation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const base_dir = try std.fmt.allocPrint(a, "/tmp/gr0b_wave1_e2e_{d}", .{c.getpid()});
    const fake_home = try std.fmt.allocPrint(a, "{s}/home", .{base_dir});
    const vault_dir = try std.fmt.allocPrint(a, "{s}/.gr0b", .{fake_home});
    const repo_dir = try std.fmt.allocPrint(a, "{s}/Desktop/demoapp", .{fake_home});
    const repo_git = try std.fmt.allocPrint(a, "{s}/.git", .{repo_dir});
    const repo_src = try std.fmt.allocPrint(a, "{s}/src", .{repo_dir});
    const dec_dir = try std.fmt.allocPrint(a, "{s}/decisions", .{vault_dir});
    const int_dir = try std.fmt.allocPrint(a, "{s}/integrity", .{vault_dir});

    for ([_][]const u8{ base_dir, fake_home, vault_dir, repo_dir, repo_git, repo_src, dec_dir, int_dir }) |d| {
        try common.ensureDirRecursive(a, d);
    }

    // 1. Seed a mini Zig codebase so `preflight` auto-indexes `.atlas/code.db` and runs `locate`.
    try common.writeFile(a, try std.fmt.allocPrint(a, "{s}/engine.zig", .{repo_src}),
        \\const std = @import("std");
        \\
        \\/// Validates incoming order packet checksums before execution.
        \\pub fn verifyPacketChecksum(packet: []const u8) bool {
        \\    if (packet.len < 4) return false;
        \\    return dispatchOrder(packet);
        \\}
        \\
        \\pub fn dispatchOrder(packet: []const u8) bool {
        \\    return packet[0] == 0xAA;
        \\}
    );

    // 2. Seed one fresh BLOCKING scar on `src/engine.zig` and one STALE scar citing line 999.
    try common.writeFile(a, try std.fmt.allocPrint(a, "{s}/open.md", .{int_dir}),
        \\# Open Integrity Scars
        \\- [ ] [SCAR-101] **Checksum zero-length bypass** in `src/engine.zig:4` — never skip header guard in `demoapp`.
        \\- [ ] [SCAR-102] **Deleted legacy handler** in `src/engine.zig:999` — stale anchor must be suppressed in `demoapp`.
    );

    // 3. Seed an active project-scoped DR-001.
    try common.writeFile(a, try std.fmt.allocPrint(a, "{s}/DR-001-packet-guard.md", .{dec_dir}),
        \\---
        \\id: DR-001
        \\title: "Enforce 4-byte packet header checksums in engine.zig"
        \\status: accepted
        \\date: 2026-12-06
        \\project: demoapp
        \\---
        \\All packets entering `src/engine.zig` must pass `verifyPacketChecksum`.
    );

    var sync_out = OutputBuffer{ .alloc = a };
    try vault_index.sync(a, vault_dir, &sync_out);

    const live_pid: i64 = @intCast(c.getpid());

    // 4. Agent 1 (`claude`) runs preflight on the task.
    const rep_claude = try preflight(a, .{
        .vault_dir = vault_dir,
        .home_dir = fake_home,
        .repo_dir = repo_dir,
        .task = "fix verifyPacketChecksum bypass in engine.zig",
        .agent = "claude",
        .pid_override = live_pid,
        .now_override = 10_000,
    });
    try std.testing.expectEqualStrings("demoapp", rep_claude.project);
    try std.testing.expectEqual(@as(usize, 0), rep_claude.collisions.len);
    try std.testing.expect(rep_claude.locate_hits.len >= 1);
    try std.testing.expectEqualStrings("src/engine.zig::verifyPacketChecksum", rep_claude.locate_hits[0].symbol_id);
    // Fresh SCAR-101 is surfaced; stale SCAR-102 (line 999) is suppressed!
    try std.testing.expectEqual(@as(usize, 1), rep_claude.blocking_scars.len);
    try std.testing.expectEqualStrings("SCAR-101", rep_claude.blocking_scars[0].id);
    try std.testing.expectEqual(@as(usize, 1), rep_claude.stale_scars_suppressed);

    var txt_claude = OutputBuffer{ .alloc = a };
    try renderPreflightText(a, rep_claude, 1600, &txt_claude);
    try std.testing.expect(txt_claude.list.items.len <= 1600);
    try std.testing.expect(std.mem.indexOf(u8, txt_claude.list.items, "SCAR-101") != null);
    try std.testing.expect(std.mem.indexOf(u8, txt_claude.list.items, "SCAR-102") == null);
    try std.testing.expect(std.mem.indexOf(u8, txt_claude.list.items, "verifyPacketChecksum") != null);

    // 5. Agent 2 (`gemini`) enters the same repo 120 seconds later -> gets an immediate SEAT COLLISION warning!
    const rep_gemini = try preflight(a, .{
        .vault_dir = vault_dir,
        .home_dir = fake_home,
        .repo_dir = repo_dir,
        .task = "refactor dispatchOrder",
        .explicit_files = &.{"src/engine.zig"},
        .agent = "gemini",
        .pid_override = live_pid,
        .now_override = 10_120,
    });
    try std.testing.expectEqual(@as(usize, 1), rep_gemini.collisions.len);
    try std.testing.expectEqualStrings("claude", rep_gemini.collisions[0].agent);
    try std.testing.expect(std.mem.indexOf(u8, rep_gemini.collisions[0].overlap_files, "src/engine.zig") != null);

    var txt_gemini = OutputBuffer{ .alloc = a };
    try renderPreflightText(a, rep_gemini, 1600, &txt_gemini);
    try std.testing.expect(txt_gemini.list.items.len <= 1600);
    try std.testing.expect(std.mem.indexOf(u8, txt_gemini.list.items, "! SEAT COLLISION: claude") != null);

    // Also verify tight byte budget truncation (`--budget 260`) prioritizes seat collisions & scars and never exceeds 260 B.
    var tight_txt = OutputBuffer{ .alloc = a };
    try renderPreflightText(a, rep_gemini, 260, &tight_txt);
    try std.testing.expect(tight_txt.list.items.len <= 260);
    try std.testing.expect(std.mem.indexOf(u8, tight_txt.list.items, "! SEAT COLLISION: claude") != null);
    try std.testing.expect(std.mem.indexOf(u8, tight_txt.list.items, "omitted (budget 260B)") != null);

    // Verify `--json` output parses cleanly with `std.json`.
    var json_buf = OutputBuffer{ .alloc = a };
    try renderPreflightJson(rep_gemini, &json_buf);
    var parsed_json = try std.json.parseFromSlice(std.json.Value, a, json_buf.list.items, .{});
    defer parsed_json.deinit();
    try std.testing.expectEqualStrings("gemini", parsed_json.value.object.get("agent").?.string);

    // 6. `closeSession` anti-sycophancy rejection: declared shortcut with `--checks "clean"` MUST fail without writing/indexing!
    var bad_diag = OutputBuffer{ .alloc = a };
    const bad_res = closeSession(a, .{
        .vault_dir = vault_dir,
        .home_dir = fake_home,
        .repo_dir = repo_dir,
        .agent = "claude",
        .pid_override = live_pid,
        .worked = "Hardcoded checksum length",
        .shortcuts = "hardcoded 4-byte threshold",
        .checks = "clean",
    }, &bad_diag);
    try std.testing.expectError(error.IntegrityAntiSycophancyViolation, bad_res);
    try std.testing.expect(std.mem.indexOf(u8, bad_diag.list.items, "INTEGRITY ERROR") != null);

    // 7. `--strict-dr` rejects substantive decision without a `DR-NNN` citation.
    var strict_diag = OutputBuffer{ .alloc = a };
    const strict_res = closeSession(a, .{
        .vault_dir = vault_dir,
        .home_dir = fake_home,
        .repo_dir = repo_dir,
        .agent = "claude",
        .pid_override = live_pid,
        .worked = "Changed packet wire protocol",
        .decisions = "Switched framing header to big-endian without a DR",
        .strict_dr = true,
    }, &strict_diag);
    try std.testing.expectError(error.StrictDrMissingCitation, strict_res);

    // 8. Honest `closeSession` succeeds, seals SHA-256 in `transcript_attestations`, releases `claude`'s seat, and updates `BRIEF.md` + FTS/KG!
    var ok_diag = OutputBuffer{ .alloc = a };
    const closed = try closeSession(a, .{
        .vault_dir = vault_dir,
        .home_dir = fake_home,
        .repo_dir = repo_dir,
        .agent = "claude",
        .pid_override = live_pid,
        .worked = "Enforced 4-byte packet guard per DR-001",
        .decisions = "Applied DR-001 checksum validation in verifyPacketChecksum",
        .files = "src/engine.zig",
        .shortcuts = "none",
        .unverified = "none",
        .checks = "clean",
        .next = "Add fuzz corpus for malformed headers",
        .strict_dr = true,
    }, &ok_diag);
    try std.testing.expect(closed.dr_warning == null);
    try std.testing.expect(common.fileExists(a, closed.log_path));

    // Verify `claude`'s seat was cleared while `gemini`'s seat remains active, and `transcript_attestations` holds the SHA-256 seal.
    const db = try vault_index.openDatabase(a, try std.fmt.allocPrint(a, "{s}/.atlas/gr0b.db", .{vault_dir}));
    defer _ = c.sqlite3_close(db);
    const remaining_seats = try listAndPruneLiveSeats(a, db, 10_200);
    try std.testing.expectEqual(@as(usize, 1), remaining_seats.len);
    try std.testing.expectEqualStrings("gemini", remaining_seats[0].agent);

    {
        const q_att = "SELECT sha256, size_bytes FROM transcript_attestations WHERE rel_path = ?1;";
        var st: ?*c.sqlite3_stmt = null;
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, q_att.ptr, @intCast(q_att.len), &st, null));
        defer _ = c.sqlite3_finalize(st);
        bindText(st, 1, closed.rel_path);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(st));
        try std.testing.expectEqualStrings(&closed.sha256, colText(st, 0));
        try std.testing.expectEqual(@as(i64, @intCast(closed.size_bytes)), c.sqlite3_column_int64(st, 1));
    }

    // Verify `vault_index.sync` indexed the newly closed session log immediately into `artifacts`.
    {
        const q_art = "SELECT sha256 FROM artifacts WHERE rel_path = ?1 AND is_deleted = 0;";
        var ast: ?*c.sqlite3_stmt = null;
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, q_art.ptr, @intCast(q_art.len), &ast, null));
        defer _ = c.sqlite3_finalize(ast);
        bindText(ast, 1, closed.rel_path);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(ast));
        try std.testing.expectEqualStrings(&closed.sha256, colText(ast, 0));
    }

    // Verify `BRIEF.md` now shows `demoapp` with the Last + Open bullets so the next `preflight` picks it up immediately!
    const brief_bytes = (try common.readFileMax(a, try std.fmt.allocPrint(a, "{s}/BRIEF.md", .{vault_dir}), 64 * 1024)).?;
    try std.testing.expect(std.mem.indexOf(u8, brief_bytes, "### demoapp") != null);
    try std.testing.expect(std.mem.indexOf(u8, brief_bytes, "Enforced 4-byte packet guard per DR-001") != null);
    try std.testing.expect(std.mem.indexOf(u8, brief_bytes, "Add fuzz corpus for malformed headers") != null);
}
