//! gr0b_decisions.zig — decision records as first-class objects in bare-metal Zig 0.17.0.
//! Architectural choices live in ~/.gr0b/decisions/ as lightweight ADRs.
//! Ported with 100% flag parity from gr0b_decisions.py.

const std = @import("std");
const common = @import("common.zig");
const cStr = common.cStr;
const colText = common.colText;
const bindText = common.bindText;
const readFileMax = common.readFileMax;
const getEnvHome = common.getEnvHome;
const brief = @import("gr0b_brief.zig");
const epistemic = @import("epistemic.zig");
const vault_index = @import("vault_index.zig");

const c = common.c;
const SQLITE_TRANSIENT = common.SQLITE_TRANSIENT;
pub const OutputBuffer = common.OutputBuffer;
const writeFile = common.writeFile;

const fileExists = common.fileExists;

fn getTodayDate(buf: *[10]u8) []const u8 {
    var tmp: [16]u8 = undefined;
    const s = common.formatLocalDate(@intCast(c.time(null)), &tmp);
    @memcpy(buf[0..10], s[0..10]);
    return buf[0..10];
}

// ── Colors ───────────────────────────────────────────────────────────────────

fn isTty() bool {
    return c.isatty(1) != 0;
}

fn colorBold(alloc: std.mem.Allocator, tty: bool, s: []const u8) ![]const u8 {
    if (!tty) return s;
    return std.fmt.allocPrint(alloc, "\x1b[1m{s}\x1b[0m", .{s});
}
fn colorGreen(alloc: std.mem.Allocator, tty: bool, s: []const u8) ![]const u8 {
    if (!tty) return s;
    return std.fmt.allocPrint(alloc, "\x1b[32m{s}\x1b[0m", .{s});
}
fn colorYellow(alloc: std.mem.Allocator, tty: bool, s: []const u8) ![]const u8 {
    if (!tty) return s;
    return std.fmt.allocPrint(alloc, "\x1b[33m{s}\x1b[0m", .{s});
}
fn colorCyan(alloc: std.mem.Allocator, tty: bool, s: []const u8) ![]const u8 {
    if (!tty) return s;
    return std.fmt.allocPrint(alloc, "\x1b[36m{s}\x1b[0m", .{s});
}
fn colorRed(alloc: std.mem.Allocator, tty: bool, s: []const u8) ![]const u8 {
    if (!tty) return s;
    return std.fmt.allocPrint(alloc, "\x1b[31m{s}\x1b[0m", .{s});
}
fn colorDim(alloc: std.mem.Allocator, tty: bool, s: []const u8) ![]const u8 {
    if (!tty) return s;
    return std.fmt.allocPrint(alloc, "\x1b[2m{s}\x1b[0m", .{s});
}

// ── Record Struct & Slug ─────────────────────────────────────────────────────

pub const DecisionRecord = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    status: []const u8 = "",
    date: []const u8 = "",
    agent: []const u8 = "",
    tags: []const u8 = "",
    superseded_by: []const u8 = "",
    body: []const u8 = "",
    path: []const u8 = "",
    raw_text: []const u8 = "",
    num_id: u32 = 0,
};

pub fn makeSlug(alloc: std.mem.Allocator, title: []const u8) ![]const u8 {
    var buf = try alloc.alloc(u8, title.len);
    var len: usize = 0;
    var last_dash = true;

    for (title) |ch| {
        if ((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9')) {
            buf[len] = ch;
            len += 1;
            last_dash = false;
        } else if (ch >= 'A' and ch <= 'Z') {
            buf[len] = ch + 32;
            len += 1;
            last_dash = false;
        } else if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == '_' or ch == '-') {
            if (!last_dash) {
                buf[len] = '-';
                len += 1;
                last_dash = true;
            }
        }
    }

    while (len > 0 and buf[len - 1] == '-') {
        len -= 1;
    }

    const max_len = @min(len, 60);
    var final_len = max_len;
    while (final_len > 0 and buf[final_len - 1] == '-') {
        final_len -= 1;
    }

    const res = try alloc.dupe(u8, buf[0..final_len]);
    alloc.free(buf);
    return res;
}

pub fn parseFrontmatter(text: []const u8) struct { rec: DecisionRecord, body: []const u8 } {
    var rec = DecisionRecord{ .raw_text = text };
    if (!std.mem.startsWith(u8, text, "---")) {
        return .{ .rec = rec, .body = text };
    }

    const end_pos = std.mem.indexOf(u8, text[3..], "\n---");
    if (end_pos == null) {
        return .{ .rec = rec, .body = text };
    }
    const fm_end = 3 + end_pos.?;
    const fm_text = std.mem.trim(u8, text[3..fm_end], " \t\r\n");
    var body = text[fm_end + 4 ..];
    if (std.mem.startsWith(u8, body, "\r\n")) {
        body = body[2..];
    } else if (std.mem.startsWith(u8, body, "\n")) {
        body = body[1..];
    }
    body = std.mem.trim(u8, body, " \t\r\n");
    rec.body = body;

    var line_it = std.mem.splitScalar(u8, fm_text, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            const key = std.mem.trim(u8, line[0..colon], " \t");
            var val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
                val = val[1 .. val.len - 1];
            }

            if (std.mem.eql(u8, key, "id")) {
                rec.id = val;
                if (std.mem.startsWith(u8, val, "DR-") or std.mem.startsWith(u8, val, "dr-")) {
                    rec.num_id = std.fmt.parseInt(u32, val[3..], 10) catch 0;
                }
            } else if (std.mem.eql(u8, key, "title")) {
                rec.title = val;
            } else if (std.mem.eql(u8, key, "status")) {
                rec.status = val;
            } else if (std.mem.eql(u8, key, "date")) {
                rec.date = val;
            } else if (std.mem.eql(u8, key, "agent")) {
                rec.agent = val;
            } else if (std.mem.eql(u8, key, "tags")) {
                rec.tags = val;
            } else if (std.mem.eql(u8, key, "superseded-by")) {
                rec.superseded_by = val;
            }
        }
    }

    return .{ .rec = rec, .body = body };
}

pub fn getNextId(alloc: std.mem.Allocator, decisions_dir: []const u8) ![]const u8 {
    return @import("common.zig").nextDrId(alloc, decisions_dir);
}

fn loadAllRecords(alloc: std.mem.Allocator, decisions_dir: []const u8) !std.ArrayListUnmanaged(DecisionRecord) {
    var records: std.ArrayListUnmanaged(DecisionRecord) = .empty;
    common.ensureDirRecursive(alloc, decisions_dir) catch {};
    var dir_it = common.DirIter.open(alloc, decisions_dir) orelse return records;
    defer dir_it.close();
    while (dir_it.next()) |name| {
        if (!std.mem.endsWith(u8, name, ".md") or !std.ascii.startsWithIgnoreCase(name, "DR-")) continue;
        const path = try std.fs.path.join(alloc, &.{ decisions_dir, name });
        const content = readFileMax(alloc, path, 1024 * 1024) catch continue orelse continue;
        var r = parseFrontmatter(content).rec;
        if (r.id.len == 0) continue;
        r.path = path;
        try records.append(alloc, r);
    }

    // Sort ascending by num_id
    std.mem.sort(DecisionRecord, records.items, {}, struct {
        fn lt(_: void, a: DecisionRecord, b: DecisionRecord) bool {
            return a.num_id < b.num_id;
        }
    }.lt);

    return records;
}

fn findRecord(records: []const DecisionRecord, target_id: []const u8) ?DecisionRecord {
    for (records) |r| {
        if (std.ascii.eqlIgnoreCase(r.id, target_id)) return r;
    }
    return null;
}

/// Re-indexes ~/.gr0b in-process (vault_index, DR-192) so the new or changed DR is searchable.
fn syncVault(alloc: std.mem.Allocator, out: *OutputBuffer, tty: bool) void {
    const vault = common.resolveVaultDir(alloc, null) catch return;
    var sync_out = OutputBuffer{ .alloc = alloc };
    vault_index.sync(alloc, vault, &sync_out) catch |err| {
        const msg = std.fmt.allocPrint(alloc, "  [sync] failed: {s}; run `gr0b sync`\n", .{@errorName(err)}) catch return;
        out.writeAll(msg) catch {};
        return;
    };

    const trimmed = std.mem.trim(u8, sync_out.list.items, " \t\r\n");
    if (trimmed.len > 0) {
        const msg = std.fmt.allocPrint(alloc, "  [sync] {s}\n", .{trimmed}) catch return;
        const colored = colorDim(alloc, tty, msg) catch msg;
        out.writeAll(colored) catch {};
    }
}

// ── Commands ─────────────────────────────────────────────────────────────────

/// The project of the current directory, as `gr0b core` names it; "" outside any project.
fn defaultProject(alloc: std.mem.Allocator) ![]const u8 {
    return (try brief.cwdProject(alloc, try getEnvHome(alloc))) orelse "";
}

fn cmdNew(alloc: std.mem.Allocator, decisions_dir: []const u8, args: []const []const u8, out: *OutputBuffer, tty: bool) !void {
    var title_opt: ?[]const u8 = null;
    var status_opt: ?[]const u8 = null;
    var context_opt: ?[]const u8 = null;
    var decision_opt: ?[]const u8 = null;
    var consequences_opt: ?[]const u8 = null;
    var agent_opt: ?[]const u8 = null;
    var tags_opt: ?[]const u8 = null;
    var project_opt: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--title") and i + 1 < args.len) {
            i += 1;
            title_opt = args[i];
        } else if (std.mem.eql(u8, a, "--status") and i + 1 < args.len) {
            i += 1;
            status_opt = args[i];
        } else if (std.mem.eql(u8, a, "--context") and i + 1 < args.len) {
            i += 1;
            context_opt = args[i];
        } else if (std.mem.eql(u8, a, "--decision") and i + 1 < args.len) {
            i += 1;
            decision_opt = args[i];
        } else if (std.mem.eql(u8, a, "--consequences") and i + 1 < args.len) {
            i += 1;
            consequences_opt = args[i];
        } else if (std.mem.eql(u8, a, "--agent") and i + 1 < args.len) {
            i += 1;
            agent_opt = args[i];
        } else if (std.mem.eql(u8, a, "--tags") and i + 1 < args.len) {
            i += 1;
            tags_opt = args[i];
        } else if (std.mem.eql(u8, a, "--project") and i + 1 < args.len) {
            i += 1;
            project_opt = args[i];
        }
    }

    const default_agent = if (c.getenv("GR0B_AGENT")) |p| std.mem.span(p) else "unknown";

    var title: []const u8 = "";
    var status: []const u8 = "accepted";
    var context: []const u8 = "(no context provided)";
    var decision: []const u8 = "";
    var consequences: []const u8 = "(no consequences documented)";
    var agent: []const u8 = default_agent;
    var tags_str: []const u8 = "";

    if (title_opt != null and decision_opt != null) {
        title = title_opt.?;
        decision = decision_opt.?;
        if (status_opt) |s| status = s;
        if (context_opt) |ct| context = ct;
        if (consequences_opt) |cq| consequences = cq;
        if (agent_opt) |ag| agent = ag;
        if (tags_opt) |tg| tags_str = tg;
    } else {
        // Interactive prompt fallback
        const prompt_bold = try colorBold(alloc, tty, "New decision record\n");
        try out.print("\n{s}\n", .{prompt_bold});
        std.debug.print("Interactive mode not supported in non-interactive CLI pipe. Provide --title and --decision.\n", .{});
        return error.MissingRequiredArgs;
    }

    const project = project_opt orelse try defaultProject(alloc);

    var date_buf: [10]u8 = undefined;
    const date = getTodayDate(&date_buf);

    const dr_id = try getNextId(alloc, decisions_dir);
    const slug = try makeSlug(alloc, title);
    const filename = try std.fmt.allocPrint(alloc, "{s}-{s}.md", .{ dr_id, slug });
    const full_path = try std.fs.path.join(alloc, &.{ decisions_dir, filename });

    const content = try std.fmt.allocPrint(alloc,
        \\---
        \\id: {s}
        \\title: "{s}"
        \\status: {s}
        \\date: {s}
        \\agent: {s}
        \\project: {s}
        \\tags: [{s}]
        \\superseded-by: 
        \\---
        \\
        \\## Context
        \\
        \\{s}
        \\
        \\## Decision
        \\
        \\{s}
        \\
        \\## Consequences
        \\
        \\{s}
        \\
    , .{ dr_id, title, status, date, agent, project, tags_str, context, decision, consequences });

    try writeFile(alloc, full_path, content);
    const success_msg = try std.fmt.allocPrint(alloc, "\n  {s} written → {s}\n", .{ dr_id, full_path });
    const colored_msg = try colorGreen(alloc, tty, success_msg);
    try out.writeAll(colored_msg);

    syncVault(alloc, out, tty);
}

/// Newest first. `project` (null: every project) keeps the records about it, as `gr0b core` does;
/// at most `limit` are printed, and the footer says how many were left out.
fn cmdList(alloc: std.mem.Allocator, decisions_dir: []const u8, filter_status: ?[]const u8, project: ?[]const u8, limit: usize, out: *OutputBuffer, tty: bool) !void {
    const records = try loadAllRecords(alloc, decisions_dir);
    if (records.items.len == 0) {
        try out.writeAll("  No decision records found.\n");
        try out.writeAll("  Create one: gr0b-decisions new\n");
        return;
    }

    var count: usize = 0;
    var matched: usize = 0;
    var accepted_cnt: usize = 0;
    var proposed_cnt: usize = 0;
    var superseded_cnt: usize = 0;

    var idx: usize = records.items.len;
    while (idx > 0) {
        idx -= 1;
        const r = records.items[idx];
        if (project) |p| {
            if (!(try brief.decisionAbout(alloc, r.raw_text, p))) continue;
        }
        if (std.mem.eql(u8, r.status, "accepted")) accepted_cnt += 1;
        if (std.mem.eql(u8, r.status, "proposed")) proposed_cnt += 1;
        if (std.mem.eql(u8, r.status, "superseded")) superseded_cnt += 1;

        if (filter_status) |fs| {
            if (!std.ascii.eqlIgnoreCase(r.status, fs)) continue;
        }
        matched += 1;
        if (count >= limit) continue;

        const id_colored = if (std.mem.eql(u8, r.status, "accepted"))
            try colorGreen(alloc, tty, r.id)
        else if (std.mem.eql(u8, r.status, "proposed"))
            try colorYellow(alloc, tty, r.id)
        else
            try colorDim(alloc, tty, r.id);

        const status_padded = try std.fmt.allocPrint(alloc, "{s:<10}", .{r.status});
        const status_colored = if (std.mem.eql(u8, r.status, "accepted"))
            try colorGreen(alloc, tty, status_padded)
        else if (std.mem.eql(u8, r.status, "proposed"))
            try colorYellow(alloc, tty, status_padded)
        else
            try colorDim(alloc, tty, status_padded);

        const date_dim = try colorDim(alloc, tty, r.date);

        var sup_msg: []const u8 = "";
        if (r.superseded_by.len > 0) {
            const raw_sup = try std.fmt.allocPrint(alloc, "  → {s}", .{r.superseded_by});
            sup_msg = try colorDim(alloc, tty, raw_sup);
        }

        try out.print("  {s}  {s}  {s}  {s}{s}\n", .{ id_colored, status_colored, date_dim, r.title, sup_msg });
        count += 1;
    }

    if (count == 0) {
        const msg = try std.fmt.allocPrint(alloc, "  No {s}decisions{s}{s}. --all lists every project.\n", .{ if (filter_status) |fs| try std.fmt.allocPrint(alloc, "{s} ", .{fs}) else "", if (project != null) " about " else "", project orelse "" });
        try out.writeAll(try colorDim(alloc, tty, msg));
    } else {
        var summary_buf: std.ArrayListUnmanaged(u8) = .empty;
        var first = true;
        if (accepted_cnt > 0) {
            try summary_buf.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d} accepted", .{accepted_cnt}));
            first = false;
        }
        if (proposed_cnt > 0) {
            if (!first) try summary_buf.appendSlice(alloc, "  ");
            try summary_buf.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d} proposed", .{proposed_cnt}));
            first = false;
        }
        if (superseded_cnt > 0) {
            if (!first) try summary_buf.appendSlice(alloc, "  ");
            try summary_buf.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d} superseded", .{superseded_cnt}));
        }
        const scope = if (project) |p| try std.fmt.allocPrint(alloc, " about {s}", .{p}) else "";
        const line = try std.fmt.allocPrint(alloc, "\n  {s}{s}\n", .{ summary_buf.items, scope });
        try out.writeAll(try colorDim(alloc, tty, line));
        if (matched > count) {
            const more = try std.fmt.allocPrint(alloc, "  {d} older not shown: --limit N for more{s}.\n", .{ matched - count, if (project != null) ", --all for every project" else "" });
            try out.writeAll(try colorDim(alloc, tty, more));
        } else if (project != null) {
            try out.writeAll(try colorDim(alloc, tty, "  --all for every project.\n"));
        }
    }
}

fn cmdShow(alloc: std.mem.Allocator, decisions_dir: []const u8, raw_id: []const u8, out: *OutputBuffer, tty: bool) !void {
    var target_id = raw_id;
    var norm_id: ?[]const u8 = null;
    if (!std.mem.startsWith(u8, target_id, "DR-") and !std.mem.startsWith(u8, target_id, "dr-")) {
        norm_id = try std.fmt.allocPrint(alloc, "DR-{s}", .{target_id});
        target_id = norm_id.?;
    }

    const records = try loadAllRecords(alloc, decisions_dir);
    const rec_opt = findRecord(records.items, target_id);
    if (rec_opt == null) {
        const err_msg = try std.fmt.allocPrint(alloc, "  {s} not found.\n", .{target_id});
        try out.writeAll(try colorRed(alloc, tty, err_msg));
        return error.RecordNotFound;
    }

    const rec = rec_opt.?;

    const title_bold = try colorBold(alloc, tty, try std.fmt.allocPrint(alloc, "  {s}  {s}", .{ rec.id, rec.title }));
    try out.print("\n{s}\n", .{title_bold});

    const status_col = if (std.mem.eql(u8, rec.status, "accepted"))
        try colorGreen(alloc, tty, rec.status)
    else if (std.mem.eql(u8, rec.status, "proposed"))
        try colorYellow(alloc, tty, rec.status)
    else
        try colorDim(alloc, tty, rec.status);

    const date_dim = try colorDim(alloc, tty, rec.date);
    const agent_dim = try colorDim(alloc, tty, rec.agent);
    try out.print("  {s}  ·  {s}  ·  {s}\n", .{ status_col, date_dim, agent_dim });

    if (rec.tags.len > 0 and !std.mem.eql(u8, rec.tags, "[]")) {
        try out.print("  tags: {s}\n", .{rec.tags});
    }

    if (rec.superseded_by.len > 0) {
        const sup_warn = try colorYellow(alloc, tty, try std.fmt.allocPrint(alloc, "  ⚠  Superseded by {s}\n", .{rec.superseded_by}));
        try out.writeAll(sup_warn);
    }

    try out.print("\n{s}\n", .{rec.body});
}

fn cmdSearch(alloc: std.mem.Allocator, decisions_dir: []const u8, query_tokens: []const []const u8, out: *OutputBuffer) !void {
    const query = try std.mem.join(alloc, " ", query_tokens);
    const vault_dir = std.fs.path.dirname(decisions_dir) orelse blk: {
        const home = try getEnvHome(alloc);
        break :blk try std.fmt.allocPrint(alloc, "{s}/.gr0b", .{home});
    };
    const db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault_dir});
    try epistemic.renderEpistemicVaultSearch(alloc, db_path, query, "decisions", 20, out);
}

pub fn patchSupersededRecord(alloc: std.mem.Allocator, raw_text: []const u8, new_id: []const u8, date: []const u8, reason_opt: ?[]const u8) ![]const u8 {
    var out_lines: std.ArrayListUnmanaged(u8) = .empty;
    defer out_lines.deinit(alloc);
    var line_it = std.mem.splitScalar(u8, raw_text, '\n');
    var in_frontmatter = false;
    var frontmatter_count: usize = 0;
    var saw_superseded_by = false;

    while (line_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, "---")) {
            frontmatter_count += 1;
            if (frontmatter_count == 1) {
                in_frontmatter = true;
                try out_lines.appendSlice(alloc, line);
                try out_lines.append(alloc, '\n');
                continue;
            } else if (frontmatter_count == 2) {
                if (!saw_superseded_by) {
                    try out_lines.appendSlice(alloc, "superseded-by: ");
                    try out_lines.appendSlice(alloc, new_id);
                    try out_lines.append(alloc, '\n');
                }
                in_frontmatter = false;
                try out_lines.appendSlice(alloc, line);
                try out_lines.append(alloc, '\n');
                continue;
            }
        }

        if (in_frontmatter) {
            if (std.mem.startsWith(u8, trimmed, "status:")) {
                try out_lines.appendSlice(alloc, "status: superseded\n");
            } else if (std.mem.startsWith(u8, trimmed, "superseded-by:")) {
                try out_lines.appendSlice(alloc, "superseded-by: ");
                try out_lines.appendSlice(alloc, new_id);
                try out_lines.append(alloc, '\n');
                saw_superseded_by = true;
            } else {
                try out_lines.appendSlice(alloc, line);
                try out_lines.append(alloc, '\n');
            }
        } else {
            try out_lines.appendSlice(alloc, line);
            try out_lines.append(alloc, '\n');
        }
    }

    const trimmed_all = std.mem.trimEnd(u8, out_lines.items, " \t\r\n");
    var note_buf: std.ArrayListUnmanaged(u8) = .empty;
    try note_buf.appendSlice(alloc, trimmed_all);
    try note_buf.appendSlice(alloc, "\n\n---\n\n**Superseded ");
    try note_buf.appendSlice(alloc, date);
    try note_buf.appendSlice(alloc, " by ");
    try note_buf.appendSlice(alloc, new_id);
    try note_buf.appendSlice(alloc, "**");
    if (reason_opt) |reason| {
        if (reason.len > 0) {
            try note_buf.appendSlice(alloc, " — ");
            try note_buf.appendSlice(alloc, reason);
        }
    }
    try note_buf.append(alloc, '\n');

    return try note_buf.toOwnedSlice(alloc);
}

fn cmdSupersede(alloc: std.mem.Allocator, decisions_dir: []const u8, args: []const []const u8, out: *OutputBuffer, tty: bool) !void {
    var old_id_raw: ?[]const u8 = null;
    var by_opt: ?[]const u8 = null;
    var title_opt: ?[]const u8 = null;
    var context_opt: ?[]const u8 = null;
    var decision_opt: ?[]const u8 = null;
    var consequences_opt: ?[]const u8 = null;
    var agent_opt: ?[]const u8 = null;
    var reason_opt: ?[]const u8 = null;
    var project_opt: ?[]const u8 = null;
    var force = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--by") and i + 1 < args.len) {
            i += 1;
            by_opt = args[i];
        } else if (std.mem.eql(u8, a, "--title") and i + 1 < args.len) {
            i += 1;
            title_opt = args[i];
        } else if (std.mem.eql(u8, a, "--context") and i + 1 < args.len) {
            i += 1;
            context_opt = args[i];
        } else if (std.mem.eql(u8, a, "--decision") and i + 1 < args.len) {
            i += 1;
            decision_opt = args[i];
        } else if (std.mem.eql(u8, a, "--consequences") and i + 1 < args.len) {
            i += 1;
            consequences_opt = args[i];
        } else if (std.mem.eql(u8, a, "--agent") and i + 1 < args.len) {
            i += 1;
            agent_opt = args[i];
        } else if (std.mem.eql(u8, a, "--reason") and i + 1 < args.len) {
            i += 1;
            reason_opt = args[i];
        } else if (std.mem.eql(u8, a, "--project") and i + 1 < args.len) {
            i += 1;
            project_opt = args[i];
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (!std.mem.startsWith(u8, a, "--") and old_id_raw == null) {
            old_id_raw = a;
        }
    }

    if (old_id_raw == null) {
        try out.writeAll("Usage: gr0b-decisions supersede <OLD_ID> [--by <NEW_ID>] [--title ... --decision ...]\n");
        return error.MissingRequiredArgs;
    }

    var old_id = old_id_raw.?;
    if (!std.mem.startsWith(u8, old_id, "DR-") and !std.mem.startsWith(u8, old_id, "dr-")) {
        old_id = try std.fmt.allocPrint(alloc, "DR-{s}", .{old_id});
    }

    const records = try loadAllRecords(alloc, decisions_dir);
    const old_rec_opt = findRecord(records.items, old_id);
    if (old_rec_opt == null) {
        const err_msg = try std.fmt.allocPrint(alloc, "  {s} not found.\n", .{old_id});
        try out.writeAll(try colorRed(alloc, tty, err_msg));
        return error.RecordNotFound;
    }
    const old_rec = old_rec_opt.?;

    if (std.mem.eql(u8, old_rec.status, "superseded")) {
        const warn_msg = try std.fmt.allocPrint(alloc, "  {s} is already superseded by {s}.\n", .{ old_id, old_rec.superseded_by });
        try out.writeAll(try colorYellow(alloc, tty, warn_msg));
        if (!force) return error.AlreadySuperseded;
    }

    var new_id_str: []const u8 = "";
    if (title_opt != null and decision_opt != null) {
        const agent = if (agent_opt) |ag| ag else if (c.getenv("GR0B_AGENT")) |p| std.mem.span(p) else "unknown";
        new_id_str = try getNextId(alloc, decisions_dir);
        // The replacement stays in the old record's project unless told otherwise.
        const old_project = common.frontmatterField(old_rec.raw_text, "project");
        const project = project_opt orelse if (old_project.len > 0) old_project else try defaultProject(alloc);

        var date_buf: [10]u8 = undefined;
        const date = getTodayDate(&date_buf);

        const context_val = if (context_opt) |ct| ct else if (reason_opt) |rs|
            try std.fmt.allocPrint(alloc, "Supersedes {s}. {s}", .{ old_id, rs })
        else
            try std.fmt.allocPrint(alloc, "Supersedes {s}.", .{old_id});

        const slug = try makeSlug(alloc, title_opt.?);
        const new_file = try std.fmt.allocPrint(alloc, "{s}-{s}.md", .{ new_id_str, slug });
        const new_path = try std.fs.path.join(alloc, &.{ decisions_dir, new_file });

        const new_content = try std.fmt.allocPrint(alloc,
            \\---
            \\id: {s}
            \\title: "{s}"
            \\status: accepted
            \\date: {s}
            \\agent: {s}
            \\project: {s}
            \\tags: []
            \\superseded-by: 
            \\---
            \\
            \\## Context
            \\
            \\{s}
            \\
            \\## Decision
            \\
            \\{s}
            \\
            \\## Consequences
            \\
            \\{s}
            \\
        , .{ new_id_str, title_opt.?, date, agent, project, context_val, decision_opt.?, consequences_opt orelse "(document consequences here)" });

        try writeFile(alloc, new_path, new_content);
        const written_msg = try std.fmt.allocPrint(alloc, "  {s} written\n", .{new_id_str});
        try out.writeAll(try colorGreen(alloc, tty, written_msg));
    } else if (by_opt) |by_raw| {
        var n_id = by_raw;
        if (!std.mem.startsWith(u8, n_id, "DR-") and !std.mem.startsWith(u8, n_id, "dr-")) {
            n_id = try std.fmt.allocPrint(alloc, "DR-{s}", .{n_id});
        }
        if (findRecord(records.items, n_id) == null) {
            const err_msg = try std.fmt.allocPrint(alloc, "  {s} not found — create it first or use --title + --decision.\n", .{n_id});
            try out.writeAll(try colorRed(alloc, tty, err_msg));
            return error.RecordNotFound;
        }
        new_id_str = n_id;
    } else {
        const err_msg = "  Provide --by DR-NNN (existing) or --title + --decision (new record).\n";
        try out.writeAll(try colorRed(alloc, tty, err_msg));
        return error.MissingRequiredArgs;
    }

    var date_buf: [10]u8 = undefined;
    const today = getTodayDate(&date_buf);
    const patched = try patchSupersededRecord(alloc, old_rec.raw_text, new_id_str, today, reason_opt);
    try writeFile(alloc, old_rec.path, patched);

    const sup_done = try std.fmt.allocPrint(alloc, "  {s} marked as superseded → {s}\n", .{ old_id, new_id_str });
    try out.writeAll(try colorGreen(alloc, tty, sup_done));

    // The re-index derives the supersedes edge from the patched record and expires the old
    // decision's references (vault_index is the only writer of kg_edges, DR-192).
    syncVault(alloc, out, tty);
}

// ── Entry Point ──────────────────────────────────────────────────────────────

fn usageExit(io: std.Io, msg: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io, msg);
    std.process.exit(2);
}

pub fn runWithArgs(alloc: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    const home = try getEnvHome(alloc);
    const vault_dir = try common.resolveVaultDir(alloc, home);
    const decisions_dir = try std.fmt.allocPrint(alloc, "{s}/decisions", .{vault_dir});
    const tty = isTty();
    var out = OutputBuffer{ .alloc = alloc };

    if (args.len <= 1 or std.mem.eql(u8, args[1], "help") or @import("cli.zig").hasHelp(args[1..])) {
        try out.writeAll(
            \\gr0b decisions — decision records (DR-NNN) in ~/.gr0b/decisions
            \\
            \\Usage:
            \\    gr0b decisions list [--status accepted|proposed|superseded] [--limit 20] [--all]
            \\        newest first, about the project of the current directory (--all: every project)
            \\    gr0b decisions show DR-NNN
            \\    gr0b decisions search <query...>
            \\    gr0b decisions new --title "..." --decision "..." [--context ...] [--consequences ...] [--agent claude] [--project <name>]
            \\    gr0b decisions supersede DR-NNN [--by DR-NNN] [--title ... --decision ...] [--reason ...] [--project <name>]
            \\        --project defaults to the current directory's project (as `gr0b core` names it)
            \\
        );
        try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
        return;
    }

    const cmd = args[1];
    var sub_args_list: std.ArrayListUnmanaged([]const u8) = .empty;
    for (args[2..]) |a| try sub_args_list.append(alloc, a);
    const sub_args = sub_args_list.items;

    if (std.mem.eql(u8, cmd, "new")) {
        try cmdNew(alloc, decisions_dir, sub_args, &out, tty);
    } else if (std.mem.eql(u8, cmd, "list")) {
        const list_usage = "Usage: gr0b decisions list [--status accepted|proposed|superseded] [--limit 20] [--all]\n";
        var status_filter: ?[]const u8 = null;
        var all_projects = false;
        var limit: usize = 20;
        var i: usize = 0;
        while (i < sub_args.len) : (i += 1) {
            const a = sub_args[i];
            if (std.mem.eql(u8, a, "--status") and i + 1 < sub_args.len) {
                i += 1;
                status_filter = sub_args[i];
            } else if (std.mem.eql(u8, a, "--limit") and i + 1 < sub_args.len) {
                i += 1;
                limit = std.fmt.parseInt(usize, sub_args[i], 10) catch return usageExit(io, list_usage);
            } else if (std.mem.eql(u8, a, "--all")) {
                all_projects = true;
            } else {
                return usageExit(io, list_usage);
            }
        }
        const project = if (all_projects) null else try brief.cwdProject(alloc, home);
        try cmdList(alloc, decisions_dir, status_filter, project, limit, &out, tty);
    } else if (std.mem.eql(u8, cmd, "show")) {
        if (sub_args.len == 0) {
            return usageExit(io, "Usage: gr0b decisions show DR-NNN\n");
        } else {
            cmdShow(alloc, decisions_dir, sub_args[0], &out, tty) catch {
                try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
                std.process.exit(1);
            };
        }
    } else if (std.mem.eql(u8, cmd, "search")) {
        if (sub_args.len == 0) {
            return usageExit(io, "Usage: gr0b decisions search <query...>\n");
        } else {
            try cmdSearch(alloc, decisions_dir, sub_args, &out);
        }
    } else if (std.mem.eql(u8, cmd, "supersede")) {
        cmdSupersede(alloc, decisions_dir, sub_args, &out, tty) catch {
            try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
            std.process.exit(1);
        };
    } else {
        const msg = try std.fmt.allocPrint(alloc, "gr0b decisions: unknown command '{s}'. Pass --help for usage.\n", .{cmd});
        return usageExit(io, msg);
    }

    try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

test "slug generation" {
    const alloc = std.testing.allocator;
    const title1 = "Bare-Metal Zig 0.17.0 Atlas SQLite + FTS5 + Bi-Temporal KG Navigation Spine for Egregore Workbench and .gr0b";
    const s1 = try makeSlug(alloc, title1);
    defer alloc.free(s1);
    try std.testing.expectEqualStrings("bare-metal-zig-0170-atlas-sqlite-fts5-bi-temporal-kg-navigat", s1);

    const title2 = "OG Geometry Constellation Rune Design";
    const s2 = try makeSlug(alloc, title2);
    defer alloc.free(s2);
    try std.testing.expectEqualStrings("og-geometry-constellation-rune-design", s2);

    const title3 = "   ---Hello, World! 123---   ";
    const s3 = try makeSlug(alloc, title3);
    defer alloc.free(s3);
    try std.testing.expectEqualStrings("hello-world-123", s3);
}

test "frontmatter parsing" {
    const raw =
        \\---
        \\id: DR-178
        \\title: "Bare-Metal Zig 0.17.0 Atlas SQLite"
        \\status: accepted
        \\date: 2026-10-26
        \\agent: unknown
        \\tags: [zig, sqlite]
        \\superseded-by: DR-179
        \\---
        \\
        \\## Context
        \\
        \\Test context.
        \\
        \\## Decision
        \\
        \\Test decision.
    ;

    const res = parseFrontmatter(raw);
    try std.testing.expectEqualStrings("DR-178", res.rec.id);
    try std.testing.expectEqual(@as(u32, 178), res.rec.num_id);
    try std.testing.expectEqualStrings("Bare-Metal Zig 0.17.0 Atlas SQLite", res.rec.title);
    try std.testing.expectEqualStrings("accepted", res.rec.status);
    try std.testing.expectEqualStrings("2026-10-26", res.rec.date);
    try std.testing.expectEqualStrings("unknown", res.rec.agent);
    try std.testing.expectEqualStrings("[zig, sqlite]", res.rec.tags);
    try std.testing.expectEqualStrings("DR-179", res.rec.superseded_by);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "## Decision") != null);
}

test "supersession patching" {
    const alloc = std.testing.allocator;
    const raw =
        \\---
        \\id: DR-011
        \\title: "Discovery of Iceberg Absorption Edge"
        \\status: accepted
        \\date: 2026-06-25
        \\agent: gemini
        \\tags: []
        \\superseded-by: 
        \\---
        \\
        \\## Decision
        \\Old edge.
    ;

    const patched = try patchSupersededRecord(alloc, raw, "DR-012", "2026-06-25", "Updated ex-ante model");
    defer alloc.free(patched);

    try std.testing.expect(std.mem.indexOf(u8, patched, "status: superseded") != null);
    try std.testing.expect(std.mem.indexOf(u8, patched, "superseded-by: DR-012") != null);
    try std.testing.expect(std.mem.indexOf(u8, patched, "**Superseded 2026-06-25 by DR-012** — Updated ex-ante model") != null);
}

test "next id calculation" {
    const alloc = std.testing.allocator;
    const test_dir = "/tmp/test_gr0b_decisions_next_id";
    const dir_z = try cStr(alloc, test_dir);
    defer alloc.free(dir_z);
    _ = c.mkdir(dir_z.ptr, 0o755);

    const f1 = try cStr(alloc, "/tmp/test_gr0b_decisions_next_id/DR-001-first.md");
    defer alloc.free(f1);
    const f2 = try cStr(alloc, "/tmp/test_gr0b_decisions_next_id/DR-045-second.md");
    defer alloc.free(f2);
    const f3 = try cStr(alloc, "/tmp/test_gr0b_decisions_next_id/DR-178-third.md");
    defer alloc.free(f3);

    const fd1 = c.open(f1.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(u16, 0o644));
    if (fd1 >= 0) _ = c.close(fd1);
    const fd2 = c.open(f2.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(u16, 0o644));
    if (fd2 >= 0) _ = c.close(fd2);
    const fd3 = c.open(f3.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(u16, 0o644));
    if (fd3 >= 0) _ = c.close(fd3);

    const next_id = try getNextId(alloc, test_dir);
    defer alloc.free(next_id);
    try std.testing.expectEqualStrings("DR-179", next_id);

    _ = c.unlink(f1.ptr);
    _ = c.unlink(f2.ptr);
    _ = c.unlink(f3.ptr);
}

test "empty decisions vault and unified epistemic decisions search" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vault_dir = try std.fmt.allocPrint(a, "/tmp/test_gr0b_decisions_empty_{d}", .{c.getpid()});
    const dec_dir = try std.fmt.allocPrint(a, "{s}/decisions", .{vault_dir});
    try common.ensureDirRecursive(a, dec_dir);
    defer {
        inline for (.{ "/decisions/DR-001-test.md", "/.atlas/gr0b.db", "/.atlas/gr0b.db-wal", "/.atlas/gr0b.db-shm" }) |rel| {
            const f = std.fmt.allocPrint(a, "{s}{s}", .{ vault_dir, rel }) catch unreachable;
            _ = c.unlink((cStr(a, f) catch unreachable).ptr);
        }
    }

    // Empty decisions directory must not panic on 0 records.
    var list_out = OutputBuffer{ .alloc = a };
    try cmdList(a, dec_dir, null, null, 20, &list_out, false);
    try std.testing.expect(std.mem.indexOf(u8, list_out.list.items, "No decision records found.") != null);

    // Write one DR and verify unified epistemic search finds it without timing stamp.
    try writeFile(a, try std.fmt.allocPrint(a, "{s}/DR-001-test.md", .{dec_dir}),
        \\---
        \\id: DR-001
        \\title: "Unified ReleaseSafe Spine"
        \\status: accepted
        \\date: 2026-12-06
        \\---
        \\## Decision
        \\Collapse into one ReleaseSafe gr0b binary.
    );
    var search_out = OutputBuffer{ .alloc = a };
    try cmdSearch(a, dec_dir, &.{"ReleaseSafe"}, &search_out);
    try std.testing.expect(std.mem.indexOf(u8, search_out.list.items, "Unified ReleaseSafe Spine [active]") != null);
    try std.testing.expect(std.mem.indexOf(u8, search_out.list.items, "gr0b-decisions search:") == null);
}
