//! vault_index.zig — the ~/.gr0b vault index: sync, map, graph, guard and sql over gr0b.db.
//! Schema definitions live in schema.zig.

const std = @import("std");
const common = @import("common.zig");
const cStr = common.cStr;
const colText = common.colText;
const execSql = common.execSql;
const readFileMax = common.readFileMax;
const schema = @import("schema.zig");
const brief = @import("gr0b_brief.zig");
const c = common.c;
pub const OutputBuffer = common.OutputBuffer;

const CachedArtifact = struct {
    id: i64,
    mtime: f64,
    size_bytes: i64,
    seen: bool = false,
};

const ExtractedMeta = struct {
    title: []const u8,
    summary: []const u8,
    tags_json: []const u8,
    word_count: i64,
    body: []const u8,
};

pub fn openDatabase(alloc: std.mem.Allocator, db_path: []const u8) !?*c.sqlite3 {
    if (!common.fileExists(alloc, db_path)) if (std.fs.path.dirname(db_path)) |parent| {
        try common.ensureDirRecursive(alloc, parent);
    };
    const db = try common.openSqlite(alloc, db_path, 5000);
    try execSql(db, "PRAGMA journal_mode = WAL;");
    try schema.ensureSchema(db);
    return db;
}

pub fn computeSha256Hex(alloc: std.mem.Allocator, path: []const u8) ![64]u8 {
    const path_z = try cStr(alloc, path);
    const fd = c.open(path_z.ptr, c.O_RDONLY);
    if (fd < 0) return @splat('0');
    defer _ = c.close(fd);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) break;
        hasher.update(buf[0..@intCast(n)]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn isTextExtension(ext: []const u8) bool {
    return common.inStrListIgnoreCase(&.{ ".md", ".txt", ".zig", ".py", ".mjs", ".js", ".ts", ".sh", ".toml", ".yaml", ".yml", ".sql", ".html", ".css" }, ext);
}

fn countWords(s: []const u8) i64 {
    var count: i64 = 0;
    var in_word = false;
    for (s) |ch| {
        const ws = (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r');
        if (!ws and !in_word) {
            in_word = true;
            count += 1;
        } else if (ws) {
            in_word = false;
        }
    }
    return count;
}

fn stemFromFilename(fname: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, fname, '.')) |dot| {
        if (dot > 0) return fname[0..dot];
    }
    return fname;
}

fn extFromFilename(fname: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, fname, '.')) |dot| {
        if (dot > 0) return fname[dot..];
    }
    return "";
}

fn jsonFirstStr(obj: std.json.ObjectMap, keys: []const []const u8) ?[]const u8 {
    for (keys) |k| if (obj.get(k)) |v| if (v == .string and v.string.len > 0) return v.string;
    return null;
}

fn extractDocTitleSummary(content: []const u8, default_title: []const u8, allow_h1: bool) struct { title: []const u8, summary: []const u8 } {
    const fm_title = common.frontmatterField(content, "title");
    var title: []const u8 = if (fm_title.len > 0) fm_title else default_title;
    var summary: []const u8 = "";
    var lines = std.mem.splitScalar(u8, common.splitFrontmatter(content).body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (allow_h1 and std.mem.startsWith(u8, line, "# ") and std.mem.eql(u8, title, default_title)) {
            title = std.mem.trim(u8, line[2..], " \t\r");
        } else if (summary.len == 0 and line.len > 12 and
            !common.hasPrefixAny(line, &.{ "#", "![", "[!", "<", "//", "/*", "*", "---", "```" }) and
            !common.inStrList(&.{ "(no context provided)", "_No additional context provided._" }, line))
        {
            summary = line[0..@min(line.len, 220)];
        }
    }
    return .{ .title = title, .summary = summary };
}

fn extractMetadata(alloc: std.mem.Allocator, full_path: []const u8, fname: []const u8, ext: []const u8) !ExtractedMeta {
    const default_stem = stemFromFilename(fname);
    var title: []const u8 = default_stem;
    var summary: []const u8 = "";
    var word_count: i64 = 0;
    var body: []const u8 = "";

    if (isTextExtension(ext)) {
        if (try readFileMax(alloc, full_path, 25000)) |content| {
            body = content;
            word_count = countWords(content);
            const ts = extractDocTitleSummary(content, default_stem, true);
            title = ts.title;
            summary = ts.summary;
        }
    } else if (std.ascii.eqlIgnoreCase(ext, ".json")) {
        if (try readFileMax(alloc, full_path, 25000)) |content| {
            body = content;
            word_count = countWords(content);
            if (std.json.parseFromSlice(std.json.Value, alloc, content, .{})) |parsed| {
                switch (parsed.value) {
                    .object => |obj| {
                        if (jsonFirstStr(obj, &.{ "name", "title", "platform" })) |t| title = t;
                        if (jsonFirstStr(obj, &.{ "text", "description" })) |s| summary = s[0..@min(s.len, 220)];
                    },
                    .array => |arr| summary = try std.fmt.allocPrint(alloc, "JSON array ({d} items)", .{arr.items.len}),
                    else => {},
                }
            } else |_| {}
        }
    }
    return .{ .title = title, .summary = summary, .tags_json = "[]", .word_count = word_count, .body = body };
}

fn isIgnoredDir(name: []const u8) bool {
    return name.len == 0 or name[0] == '.' or common.inStrList(&.{
        "node_modules", "zig-cache", "zig-out", "__pycache__", "runs", "command_logs",
        "cache",        "work",      "deliverables", "quick",
    }, name);
}

fn isCanonicalTopDir(name: []const u8, is_gr0b: bool) bool {
    const gr0b_dirs = [_][]const u8{ "decisions", "session-logs", "plans", "integrity", "mind-seeds", "strategies", "insights", "docs", "fleet", "dream" };
    const ws_dirs = [_][]const u8{ "core", "projects", "investigations", "signals", "campaigns", "memory", "skills", "bin", "sessions" };
    return common.inStrList(if (is_gr0b) &gr0b_dirs else &ws_dirs, name);
}

fn upsertKgEntity(db: ?*c.sqlite3, entity_id: []const u8, entity_type: []const u8, name: []const u8, summary: []const u8) void {
    var st = common.SqlStmt.prepareOpt(db,
        \\INSERT INTO kg_entities(entity_id, entity_type, name, summary, updated_at) VALUES(?1, ?2, ?3, ?4, unixepoch())
        \\ON CONFLICT(entity_id) DO UPDATE SET
        \\  name=CASE WHEN excluded.name <> '' AND excluded.name <> excluded.entity_id THEN excluded.name ELSE kg_entities.name END,
        \\  summary=CASE WHEN excluded.summary <> '' THEN excluded.summary ELSE kg_entities.summary END, updated_at=unixepoch();
    ) orelse return;
    defer st.deinit();
    st.bindStr(1, entity_id);
    st.bindStr(2, entity_type);
    st.bindStr(3, name);
    st.bindStr(4, summary);
    _ = st.stepDone();
}

fn ensureKgEntityStub(db: ?*c.sqlite3, entity_id: []const u8, entity_type: []const u8, fallback_name: []const u8) void {
    var st = common.SqlStmt.prepareOpt(db, "INSERT OR IGNORE INTO kg_entities(entity_id, entity_type, name, summary, updated_at) VALUES(?1, ?2, ?3, '', unixepoch());") orelse return;
    defer st.deinit();
    st.bindStr(1, entity_id);
    st.bindStr(2, entity_type);
    st.bindStr(3, fallback_name);
    _ = st.stepDone();
}

fn upsertKgEdge(db: ?*c.sqlite3, subj: []const u8, pred: []const u8, obj: []const u8, source_ref: []const u8) void {
    var st = common.SqlStmt.prepareOpt(db, "INSERT OR IGNORE INTO kg_edges(subject_id, predicate, object_id, source_ref) VALUES(?1, ?2, ?3, ?4);") orelse return;
    defer st.deinit();
    st.bindStr(1, subj);
    st.bindStr(2, pred);
    st.bindStr(3, obj);
    st.bindStr(4, source_ref);
    _ = st.stepDone();
}

fn parseCanonicalDrId(alloc: std.mem.Allocator, s: []const u8) !?[]const u8 {
    if (s.len < 4) return null;
    if (!std.ascii.eqlIgnoreCase(s[0..3], "DR-")) return null;
    var d_len: usize = 0;
    while (3 + d_len < s.len and d_len < 4 and std.ascii.isDigit(s[3 + d_len])) : (d_len += 1) {}
    if (d_len == 0) return null;
    if (3 + d_len < s.len and std.ascii.isAlphanumeric(s[3 + d_len])) return null;
    return try std.fmt.allocPrint(alloc, "DR-{s}", .{s[3 .. 3 + d_len]});
}

fn normalizeGr0bFilePath(alloc: std.mem.Allocator, raw_in: []const u8) !?[]const u8 {
    var s = std.mem.trim(u8, raw_in, " \t\r\n`\"'()[]<>,.;:");
    if (s.len == 0) return null;
    if (std.mem.indexOf(u8, s, "](file://")) |md_idx| {
        const inner = std.mem.trim(u8, s[0..md_idx], " \t[`");
        if (inner.len > 0) s = inner;
    }
    if (std.mem.startsWith(u8, s, "file://")) {
        s = s["file://".len..];
    }
    const cfg = @import("config.zig").load(null);
    for (cfg.path_strips) |ps| {
        if (ps.len > 0 and std.mem.startsWith(u8, s, ps)) {
            s = s[ps.len..];
            break;
        }
    }
    if (common.getEnvHome(alloc) catch null) |home| {
        defer alloc.free(home);
        const desk = try std.fmt.allocPrint(alloc, "{s}/Desktop/", .{home});
        defer alloc.free(desk);
        const home_sl = try std.fmt.allocPrint(alloc, "{s}/", .{home});
        defer alloc.free(home_sl);
        if (std.mem.startsWith(u8, s, desk)) {
            s = s[desk.len..];
        } else if (std.mem.startsWith(u8, s, home_sl)) {
            s = try std.fmt.allocPrint(alloc, "~/{s}", .{s[home_sl.len..]});
        }
    }
    while (s.len > 1 and (s[s.len - 1] == '*' or s[s.len - 1] == '/')) {
        s = s[0 .. s.len - 1];
    }
    if (s.len < 3 or s.len > 180) return null;
    if (std.ascii.eqlIgnoreCase(s, "none") or std.ascii.eqlIgnoreCase(s, "n/a")) return null;
    if (std.mem.startsWith(u8, s, "http://") or std.mem.startsWith(u8, s, "https://") or s[0] == '-') return null;
    for (s) |ch| {
        if (ch == '{' or ch == '}' or ch == '*' or ch == '>' or ch == '<' or ch == '|' or ch == '$' or ch == '=') return null;
    }
    const has_slash = std.mem.indexOfScalar(u8, s, '/') != null;
    const has_dot = std.mem.indexOfScalar(u8, s, '.') != null;
    if (!has_slash and !has_dot) return null;
    if (std.mem.indexOfScalar(u8, s, ' ') != null and !has_slash) return null;
    var has_alpha = false;
    for (s) |ch| {
        if (std.ascii.isAlphabetic(ch)) {
            has_alpha = true;
            break;
        }
    }
    if (!has_alpha) return null;
    if (!has_slash) {
        if (std.mem.lastIndexOfScalar(u8, s, '.')) |dot| {
            const ext_part = s[dot + 1 ..];
            if (ext_part.len == 0 or ext_part.len > 6) return null;
            for (ext_part) |ec| {
                if (!std.ascii.isAlphanumeric(ec)) return null;
            }
            if (std.ascii.isDigit(s[0]) and std.ascii.isDigit(ext_part[0])) return null;
        }
    }
    return try alloc.dupe(u8, s);
}

fn indexGr0bDecisionKg(alloc: std.mem.Allocator, db: ?*c.sqlite3, rel_path: []const u8, fname: []const u8, title: []const u8, summary: []const u8, body: []const u8) !void {
    const this_dr = (try parseCanonicalDrId(alloc, fname)) orelse return;
    const this_entity = try std.fmt.allocPrint(alloc, "decision:{s}", .{this_dr});
    upsertKgEntity(db, this_entity, "decision", title, summary);
    // The `project:` stamp, so guard can leave out other projects' decisions.
    var stamp = common.frontmatterField(body, "project");
    if (brief.isContainerStamp(@import("config.zig").load(null), stamp)) {
        const full_dr = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ title, body });
        const cls = try brief.classifySessionProject(alloc, full_dr);
        if (!std.mem.eql(u8, cls.project, "unfiled")) {
            stamp = cls.project;
        }
    }
    if (common.SqlStmt.prepareOpt(db, "UPDATE kg_entities SET attributes = CASE WHEN ?2 = '' THEN '{}' ELSE json_object('project', ?2) END WHERE entity_id = ?1;")) |*ast_v| {
        var ast = ast_v.*;
        defer ast.deinit();
        ast.bindStr(1, this_entity);
        ast.bindStr(2, stamp);
        _ = ast.stepDone();
    }

    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        // Only the two forms `gr0b decisions supersede` writes into the superseded record count.
        // Prose that merely mentions "superseded ... by DR-" (DR-198 quotes the format) does not.
        const is_sup_by_line = std.ascii.startsWithIgnoreCase(line, "superseded-by:") or
            std.ascii.startsWithIgnoreCase(line, "**Superseded ");

        var idx: usize = 0;
        while (idx + 4 <= line.len) : (idx += 1) {
            if (idx > 0 and std.ascii.isAlphanumeric(line[idx - 1])) continue;
            if (try parseCanonicalDrId(alloc, line[idx..])) |other_dr| {
                if (!std.mem.eql(u8, other_dr, this_dr)) {
                    const other_entity = try std.fmt.allocPrint(alloc, "decision:{s}", .{other_dr});
                    ensureKgEntityStub(db, other_entity, "decision", other_dr);
                    // Only the superseded record itself declares a supersession ("superseded-by:",
                    // "Superseded <date> by DR-X", written by `gr0b decisions supersede`). A newer
                    // DR saying "supersedes DR-X's ..." is a reference: DR-197 once marked the
                    // still-accepted DR-192 superseded that way.
                    if (is_sup_by_line) {
                        upsertKgEdge(db, other_entity, "supersedes", this_entity, rel_path);
                    } else {
                        upsertKgEdge(db, this_entity, "references", other_entity, rel_path);
                    }
                }
            }
        }
    }
}

fn indexGr0bSessionKg(alloc: std.mem.Allocator, db: ?*c.sqlite3, rel_path: []const u8, fname: []const u8, title: []const u8, summary: []const u8, body: []const u8) !void {
    const stem = stemFromFilename(fname);
    if (stem.len == 0) return;
    const sess_entity = try std.fmt.allocPrint(alloc, "session:{s}", .{stem});
    var sess_upserted = false;

    var lines = std.mem.splitScalar(u8, body, '\n');
    var in_files_section = false;
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        if (std.mem.startsWith(u8, line, "##")) {
            in_files_section = std.ascii.findIgnoreCasePos(line, 0, "files changed") != null;
        } else if (in_files_section and (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ") or std.mem.startsWith(u8, line, "• "))) {
            const after_bullet = std.mem.trim(u8, line[2..], " \t");
            var matched_norm: ?[]const u8 = null;
            var search_pos: usize = 0;
            while (std.mem.indexOfScalarPos(u8, after_bullet, search_pos, '`')) |b1| {
                if (std.mem.indexOfScalarPos(u8, after_bullet, b1 + 1, '`')) |b2| {
                    const span = after_bullet[b1 + 1 .. b2];
                    if (try normalizeGr0bFilePath(alloc, span)) |np| {
                        matched_norm = np;
                        break;
                    }
                    search_pos = b2 + 1;
                } else break;
            }
            if (matched_norm == null) {
                var tok_it = std.mem.tokenizeAny(u8, after_bullet, " \t");
                if (tok_it.next()) |first_tok| {
                    matched_norm = try normalizeGr0bFilePath(alloc, first_tok);
                }
            }
            if (matched_norm) |norm_path| {
                if (!std.mem.endsWith(u8, norm_path, fname)) {
                    if (!sess_upserted) {
                        upsertKgEntity(db, sess_entity, "session", title, summary);
                        sess_upserted = true;
                    }
                    const file_entity = try std.fmt.allocPrint(alloc, "file:{s}", .{norm_path});
                    ensureKgEntityStub(db, file_entity, "file", norm_path);
                    upsertKgEdge(db, sess_entity, "modified", file_entity, rel_path);
                }
            }
        }

        // Scan line for DR-XXX references
        var idx: usize = 0;
        while (idx + 4 <= line.len) : (idx += 1) {
            if (idx > 0 and std.ascii.isAlphanumeric(line[idx - 1])) continue;
            if (try parseCanonicalDrId(alloc, line[idx..])) |dr_code| {
                if (!sess_upserted) {
                    upsertKgEntity(db, sess_entity, "session", title, summary);
                    sess_upserted = true;
                }
                const dr_entity = try std.fmt.allocPrint(alloc, "decision:{s}", .{dr_code});
                ensureKgEntityStub(db, dr_entity, "decision", dr_code);
                upsertKgEdge(db, sess_entity, "references", dr_entity, rel_path);
            }
        }
    }
}

fn syncGr0bKgFromFts(outer_alloc: std.mem.Allocator, db: ?*c.sqlite3) !void {
    _ = outer_alloc;
    var row_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer row_arena.deinit();

    try execSql(db, "DELETE FROM kg_edges WHERE source_ref <> 'manual'; DELETE FROM kg_entities WHERE entity_type IN ('decision', 'session', 'file', 'plan', 'insight');");

    if (common.SqlStmt.prepareOpt(db, "SELECT rowid, rel_path, file_name, category, title, summary, body_content FROM artifacts_fts WHERE category IN ('decisions', 'session-logs', 'plans') AND rowid > 0;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        while (st.stepRow()) {
            defer _ = row_arena.reset(.{ .retain_with_limit = 1024 * 1024 });
            const alloc = row_arena.allocator();
            const row_id = st.int(0);
            const rel_path = try alloc.dupe(u8, st.text(1));
            const fname = try alloc.dupe(u8, st.text(2));
            const cat = try alloc.dupe(u8, st.text(3));
            var title: []const u8 = try alloc.dupe(u8, st.text(4));
            var summary: []const u8 = try alloc.dupe(u8, st.text(5));
            const body = try alloc.dupe(u8, st.text(6));

            if (std.mem.eql(u8, cat, "decisions") and std.mem.startsWith(u8, fname, "DR-")) {
                const stem = stemFromFilename(fname);
                if (std.mem.eql(u8, title, stem) or std.mem.startsWith(u8, summary, "title:")) {
                    const ts = extractDocTitleSummary(body, title, false);
                    title = ts.title;
                    if (ts.summary.len > 0) summary = ts.summary;
                    for ([_][]const u8{
                        "UPDATE artifacts SET title=?1, summary=?2 WHERE id=?3;",
                        "UPDATE artifacts_fts SET title=?1, summary=?2 WHERE rowid=?3;",
                    }) |usql| if (common.SqlStmt.prepareOpt(db, usql)) |*uv| {
                        var ust = uv.*;
                        defer ust.deinit();
                        ust.bindStr(1, title);
                        ust.bindStr(2, summary);
                        ust.bindInt(3, row_id);
                        _ = ust.stepDone();
                    };
                }
                try indexGr0bDecisionKg(alloc, db, rel_path, fname, title, summary, body);
            } else if (std.mem.eql(u8, cat, "session-logs") and std.mem.endsWith(u8, fname, ".md")) {
                try indexGr0bSessionKg(alloc, db, rel_path, fname, title, summary, body);
            }

            // Basic-Memory [[WikiLink]] and - [category] observation extraction
            var source_entity: ?[]const u8 = null;
            if (std.mem.eql(u8, cat, "decisions")) {
                if (try parseCanonicalDrId(alloc, fname)) |dr_code| {
                    source_entity = try std.fmt.allocPrint(alloc, "decision:{s}", .{dr_code});
                }
            } else if (std.mem.eql(u8, cat, "session-logs")) {
                const stem = stemFromFilename(fname);
                if (stem.len > 0) source_entity = try std.fmt.allocPrint(alloc, "session:{s}", .{stem});
            } else if (std.mem.eql(u8, cat, "plans")) {
                const stem = stemFromFilename(fname);
                if (stem.len > 0) {
                    source_entity = try std.fmt.allocPrint(alloc, "plan:{s}", .{stem});
                    ensureKgEntityStub(db, source_entity.?, "plan", stem);
                }
            } else if (std.mem.eql(u8, cat, "insights")) {
                const stem = stemFromFilename(fname);
                if (stem.len > 0) {
                    source_entity = try std.fmt.allocPrint(alloc, "insight:{s}", .{stem});
                    ensureKgEntityStub(db, source_entity.?, "insight", stem);
                }
            }

            if (source_entity) |src_ent| {
                var p: usize = 0;
                while (std.mem.indexOfPos(u8, body, p, "[[")) |b1| {
                    if (std.mem.indexOfPos(u8, body, b1 + 2, "]]")) |b2| {
                        const raw_span = body[b1 + 2 .. b2];
                        p = b2 + 2;
                        var target = std.mem.trim(u8, raw_span, " \t\r\n");
                        if (target.len == 0) continue;
                        if (std.mem.indexOfScalar(u8, target, '|')) |pipe| {
                            target = std.mem.trim(u8, target[0..pipe], " \t");
                        }
                        if (std.mem.indexOfScalar(u8, target, ':')) |colon| {
                            target = std.mem.trim(u8, target[0..colon], " \t");
                        }
                        if (try parseCanonicalDrId(alloc, target)) |dr_code| {
                            const dr_entity = try std.fmt.allocPrint(alloc, "decision:{s}", .{dr_code});
                            ensureKgEntityStub(db, dr_entity, "decision", dr_code);
                            upsertKgEdge(db, src_ent, "references", dr_entity, rel_path);
                        } else if (target.len >= 10 and std.ascii.isDigit(target[0]) and std.ascii.isDigit(target[1])) {
                            const sess_entity = try std.fmt.allocPrint(alloc, "session:{s}", .{target});
                            ensureKgEntityStub(db, sess_entity, "session", target);
                            upsertKgEdge(db, src_ent, "references", sess_entity, rel_path);
                        }
                    } else break;
                }

                var line_it = std.mem.splitScalar(u8, body, '\n');
                while (line_it.next()) |raw_line| {
                    const line = std.mem.trim(u8, raw_line, " \t\r");
                    if (std.mem.startsWith(u8, line, "- [") and !std.mem.startsWith(u8, line, "- [ ]") and !std.mem.startsWith(u8, line, "- [x]")) {
                        if (std.mem.indexOfScalarPos(u8, line, 3, ']')) |rb| {
                            const tag = std.mem.trim(u8, line[3..rb], " \t");
                            if (try parseCanonicalDrId(alloc, tag)) |dr_code| {
                                const dr_entity = try std.fmt.allocPrint(alloc, "decision:{s}", .{dr_code});
                                ensureKgEntityStub(db, dr_entity, "decision", dr_code);
                                upsertKgEdge(db, src_ent, "references", dr_entity, rel_path);
                            }
                        }
                    }
                }
            }
        }
    }

    // A superseded decision's own references stop being current (what `gr0b decisions supersede`
    // used to do directly, and lost on the next rebuild).
    try execSql(db,
        \\UPDATE kg_edges SET valid_until = unixepoch(), system_until = unixepoch()
        \\WHERE predicate = 'references' AND valid_until = 2147483647
        \\  AND subject_id IN (SELECT object_id FROM kg_edges WHERE predicate = 'supersedes' AND valid_until = 2147483647);
    );
}

/// One row of `pitfalls`. Every writer of that table goes through `PitfallWriter`.
pub const Pitfall = struct {
    id: []const u8,
    title: []const u8,
    category: []const u8,
    blocking: bool = true,
    anchor: []const u8 = "",
    failure: []const u8 = "",
    why: []const u8 = "",
    project: []const u8 = "",
};

/// The single writer for `pitfalls` (DR-192): the vault's integrity file, pitfall registry,
/// and opt-in external scar/memory harvesters all upsert through this one statement.
pub const PitfallWriter = struct {
    stmt: common.SqlStmt,

    pub fn init(db: ?*c.sqlite3) !PitfallWriter {
        return .{ .stmt = try common.SqlStmt.prepare(db, "INSERT OR REPLACE INTO pitfalls(pitfall_id, title, category, blocking, target_anchor, failure_point, why_not_retry, project) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);") };
    }

    pub fn deinit(self: *PitfallWriter) void {
        self.stmt.deinit();
    }

    pub fn put(self: *PitfallWriter, p: Pitfall) void {
        self.stmt.reset();
        self.stmt.bindStr(1, p.id);
        self.stmt.bindStr(2, p.title);
        self.stmt.bindStr(3, p.category);
        self.stmt.bindInt(4, if (p.blocking) 1 else 0);
        self.stmt.bindStr(5, p.anchor);
        self.stmt.bindStr(6, p.failure);
        self.stmt.bindStr(7, p.why);
        self.stmt.bindStr(8, p.project);
        _ = self.stmt.stepDone();
    }
};

/// An open.md item: an optional leading `[SCAR-NNN]` tag, then the text.
const ScarItem = struct { id: ?[]const u8, body: []const u8 };

fn scarItem(text: []const u8) ScarItem {
    if (std.mem.startsWith(u8, text, "[SCAR-")) {
        if (std.mem.indexOfScalar(u8, text, ']')) |close| {
            return .{ .id = text[1..close], .body = std.mem.trim(u8, text[close + 1 ..], " \t") };
        }
    }
    return .{ .id = null, .body = text };
}

/// The bold lead of an item, else the text before its first colon, else its first 80 bytes.
fn scarTitle(body: []const u8) []const u8 {
    if (std.mem.indexOf(u8, body, "**")) |b1| {
        if (std.mem.indexOfPos(u8, body, b1 + 2, "**")) |b2| {
            if (b2 > b1 + 2) return body[b1 + 2 .. b2];
        }
    }
    if (std.mem.indexOfScalar(u8, body, ':')) |c_idx| {
        if (c_idx > 3) return body[0..c_idx];
    }
    return @import("epistemic.zig").utf8Prefix(body, 80);
}

test "scar items: leading tag, else none" {
    const tagged = scarItem("[SCAR-012] **Lean units** are the tuning set");
    try std.testing.expectEqualStrings("SCAR-012", tagged.id.?);
    try std.testing.expectEqualStrings("**Lean units** are the tuning set", tagged.body);
    try std.testing.expectEqualStrings("Lean units", scarTitle(tagged.body));
    const mention = scarItem("Research ran on pro; scar SCAR-2026-10-15-01.");
    try std.testing.expect(mention.id == null);
    try std.testing.expectEqualStrings("Retracted", scarTitle("Retracted: IS +323%"));
}

fn syncGr0bOpenIntegrity(outer_alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8) !void {
    _ = outer_alloc;
    var fn_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer fn_arena.deinit();
    const alloc = fn_arena.allocator();
    var row_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer row_arena.deinit();

    const file_path = try std.fmt.allocPrint(alloc, "{s}/integrity/open.md", .{root_path});
    const content = (try readFileMax(alloc, file_path, 2_000_000)) orelse return;

    // open.md is the whole source of integrity_open rows and their ids are positional,
    // so ticking an item renumbers the rest: replace the set instead of upserting into it.
    try common.execSql(db, "DELETE FROM pitfalls WHERE category = 'integrity_open';");

    var writer = PitfallWriter.init(db) catch return;
    defer writer.deinit();

    var current_header: []const u8 = "open.md";
    var lines = std.mem.splitScalar(u8, content, '\n');
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        if (std.mem.startsWith(u8, line, "## ")) {
            current_header = line[3..];
            continue;
        }

        if (std.mem.startsWith(u8, line, "- [ ]")) {
            const item = scarItem(std.mem.trim(u8, line[5..], " \t"));
            const body = item.body;
            if (body.len == 0) continue;
            const title = scarTitle(body);

            // Tagged items keep their tag; untagged ones are named after their title, so
            // ticking or moving another item never renumbers them.
            const base_id = item.id orelse try std.fmt.allocPrint(alloc, "SCAR-{x:0>6}", .{@as(u24, @truncate(std.hash.Wyhash.hash(0, title)))});
            var pitfall_id = base_id;
            var dup: usize = 2;
            while (seen_ids.contains(pitfall_id)) : (dup += 1) {
                pitfall_id = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ base_id, dup });
            }
            try seen_ids.put(alloc, pitfall_id, {});

            const anchors = try common.backtickSpans(alloc, body);
            defer _ = row_arena.reset(.{ .retain_with_limit = 1024 * 1024 });
            const proj = brief.inferPitfallProject(row_arena.allocator(), db, root_path, pitfall_id, "", title, anchors, body, current_header) catch "";
            writer.put(.{ .id = pitfall_id, .title = title, .category = "integrity_open", .anchor = anchors, .failure = body, .why = current_header, .project = proj });
        }
    }
}

fn syncGr0bPitfallRegistry(outer_alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8) !void {
    _ = outer_alloc;
    var fn_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer fn_arena.deinit();
    const alloc = fn_arena.allocator();
    var row_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer row_arena.deinit();

    const file_path = try std.fmt.allocPrint(alloc, "{s}/dream/pitfall_registry.json", .{root_path});
    const content = (try readFileMax(alloc, file_path, 10_000_000)) orelse return;

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, content, .{}) catch return;
    defer parsed.deinit();

    var items_slice: []const std.json.Value = &.{};
    if (parsed.value == .array) {
        items_slice = parsed.value.array.items;
    } else if (parsed.value == .object) {
        if (parsed.value.object.get("pitfalls")) |v| {
            if (v == .array) items_slice = v.array.items;
        }
    }

    var writer = PitfallWriter.init(db) catch return;
    defer writer.deinit();

    for (items_slice) |item| {
        if (item != .object) continue;
        const obj = item.object;

        var blocking = true;
        if (obj.get("blocking")) |bv| {
            if (bv == .bool) blocking = bv.bool else if (bv == .integer) blocking = bv.integer != 0;
        }
        const pitfall_id = jsonFirstStr(obj, &.{ "pitfall_id", "id" }) orelse continue;
        const title = jsonFirstStr(obj, &.{"title"}) orelse pitfall_id;
        const category = jsonFirstStr(obj, &.{"category"}) orelse "systems_defect";
        const failure_point = jsonFirstStr(obj, &.{ "exact_failure_point", "failure_point", "pitfall" }) orelse "";
        const why_not_retry = jsonFirstStr(obj, &.{ "why_not_retry", "what_would_fix_it" }) orelse "";

        var anchor_buf: std.ArrayListUnmanaged(u8) = .empty;
        if (jsonFirstStr(obj, &.{ "target_anchor", "provenance_path" })) |ta| {
            try anchor_buf.appendSlice(alloc, ta);
        } else for ([_][]const u8{ "code_anchors", "drs" }) |akey| {
            if (anchor_buf.items.len > 0) break;
            if (obj.get(akey)) |av| if (av == .array) for (av.array.items, 0..) |elem, idx| if (elem == .string) {
                if (idx > 0) try anchor_buf.appendSlice(alloc, ", ");
                try anchor_buf.appendSlice(alloc, elem.string);
            };
        }

        const explicit_proj = jsonFirstStr(obj, &.{"project"}) orelse "";
        defer _ = row_arena.reset(.{ .retain_with_limit = 1024 * 1024 });
        const proj = brief.inferPitfallProject(row_arena.allocator(), db, root_path, pitfall_id, explicit_proj, title, anchor_buf.items, failure_point, why_not_retry) catch "";
        writer.put(.{ .id = pitfall_id, .title = title, .category = category, .blocking = blocking, .anchor = anchor_buf.items, .failure = failure_point, .why = why_not_retry, .project = proj });
    }
}

fn syncGr0bPitfalls(alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8) !void {
    try syncGr0bOpenIntegrity(alloc, db, root_path);
    try syncGr0bPitfallRegistry(alloc, db, root_path);
}

pub fn ensurePitfallsPopulated(alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8) !void {
    if (common.queryScalarInt(db, "SELECT count(*) FROM pitfalls LIMIT 1;", 0) == 0) {
        try syncGr0bPitfalls(alloc, db, root_path);
    }
}

const WalkCtx = struct {
    alloc: std.mem.Allocator,
    db: ?*c.sqlite3,
    root_path: []const u8,
    is_gr0b: bool,
    cache: *std.StringHashMapUnmanaged(CachedArtifact),
    new_cnt: usize = 0,
    upd_cnt: usize = 0,
};

fn indexSingleFile(ctx: *WalkCtx, full_path: []const u8, rel_path: []const u8, fname: []const u8, cat: []const u8, st: c.struct_stat) !void {
    const mtime: f64 = @as(f64, @floatFromInt(st.st_mtimespec.tv_sec)) +
        @as(f64, @floatFromInt(st.st_mtimespec.tv_nsec)) * 1e-9;
    const size_bytes: i64 = @intCast(st.st_size);

    if (ctx.cache.getPtr(rel_path)) |entry| {
        entry.seen = true;
        if (@abs(entry.mtime - mtime) < 0.001 and entry.size_bytes == size_bytes) return;
        try upsertAndIndexArtifact(ctx, entry.id, full_path, rel_path, fname, cat, size_bytes, mtime);
        ctx.upd_cnt += 1;
    } else {
        try upsertAndIndexArtifact(ctx, null, full_path, rel_path, fname, cat, size_bytes, mtime);
        ctx.new_cnt += 1;
    }
}

fn upsertAndIndexArtifact(
    ctx: *WalkCtx,
    existing_id: ?i64,
    full_path: []const u8,
    rel_path: []const u8,
    fname: []const u8,
    cat: []const u8,
    size_bytes: i64,
    mtime: f64,
) !void {
    var file_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer file_arena.deinit();
    const fa = file_arena.allocator();
    const sha_hex = try computeSha256Hex(fa, full_path);
    const ext = extFromFilename(fname);
    const meta = try extractMetadata(fa, full_path, fname, ext);

    var row_id: i64 = existing_id orelse 0;
    if (existing_id) |eid| {
        if (common.SqlStmt.prepareOpt(ctx.db,
            \\UPDATE artifacts SET size_bytes=?1, sha256=?2, mtime=?3, title=?4, summary=?5, tags=?6, word_count=?7, is_deleted=0, updated_at=unixepoch() WHERE id=?8;
        )) |*st_v| {
            var st = st_v.*;
            defer st.deinit();
            st.bindInt(1, size_bytes);
            st.bindStr(2, &sha_hex);
            st.bindFloat(3, mtime);
            st.bindStr(4, meta.title);
            st.bindStr(5, meta.summary);
            st.bindStr(6, meta.tags_json);
            st.bindInt(7, meta.word_count);
            st.bindInt(8, eid);
            _ = st.stepDone();
        }
    } else {
        if (common.SqlStmt.prepareOpt(ctx.db,
            \\INSERT INTO artifacts(rel_path, file_name, extension, category, size_bytes, sha256, mtime, title, summary, tags, word_count, is_deleted)
            \\VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, 0)
            \\ON CONFLICT(rel_path) DO UPDATE SET size_bytes=excluded.size_bytes, sha256=excluded.sha256, mtime=excluded.mtime,
            \\  title=excluded.title, summary=excluded.summary, word_count=excluded.word_count, is_deleted=0, updated_at=unixepoch();
        )) |*st_v| {
            var st = st_v.*;
            defer st.deinit();
            st.bindStr(1, rel_path);
            st.bindStr(2, fname);
            st.bindStr(3, ext);
            st.bindStr(4, cat);
            st.bindInt(5, size_bytes);
            st.bindStr(6, &sha_hex);
            st.bindFloat(7, mtime);
            st.bindStr(8, meta.title);
            st.bindStr(9, meta.summary);
            st.bindStr(10, meta.tags_json);
            st.bindInt(11, meta.word_count);
            _ = st.stepDone();
        }
        row_id = c.sqlite3_last_insert_rowid(ctx.db);
        if (common.SqlStmt.prepareOpt(ctx.db, "SELECT id FROM artifacts WHERE rel_path = ?1 LIMIT 1;")) |*id_v| {
            var id_st = id_v.*;
            defer id_st.deinit();
            id_st.bindStr(1, rel_path);
            if (id_st.stepRow()) row_id = id_st.int(0);
        }
    }
    if (common.SqlStmt.prepareOpt(ctx.db, "DELETE FROM artifacts_fts WHERE rowid=?1;")) |*d_v| {
        var dst = d_v.*;
        defer dst.deinit();
        dst.bindInt(1, row_id);
        _ = dst.stepDone();
    }
    if (common.SqlStmt.prepareOpt(ctx.db, "INSERT INTO artifacts_fts(rowid, rel_path, file_name, category, title, tags, summary, body_content) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);")) |*f_v| {
        var fst = f_v.*;
        defer fst.deinit();
        fst.bindInt(1, row_id);
        fst.bindStr(2, rel_path);
        fst.bindStr(3, fname);
        fst.bindStr(4, cat);
        fst.bindStr(5, meta.title);
        fst.bindStr(6, meta.tags_json);
        fst.bindStr(7, meta.summary);
        fst.bindStr(8, meta.body);
        if (!fst.stepDone()) std.debug.print("[gr0b sync] search index insert failed for {s}\n", .{rel_path});
    }
    if (ctx.is_gr0b) {
        if (std.mem.eql(u8, cat, "decisions") and std.mem.startsWith(u8, fname, "DR-")) {
            try indexGr0bDecisionKg(fa, ctx.db, rel_path, fname, meta.title, meta.summary, meta.body);
        } else if (std.mem.eql(u8, cat, "session-logs") and std.mem.endsWith(u8, fname, ".md")) {
            try indexGr0bSessionKg(fa, ctx.db, rel_path, fname, meta.title, meta.summary, meta.body);
        }
    }
}

fn walkDirectoryRecursive(ctx: *WalkCtx, abs_dir: []const u8, rel_prefix: []const u8, top_cat: []const u8, depth: usize) !void {
    if (depth > 8) return;
    const dir_z = try cStr(ctx.alloc, abs_dir);
    const dp = c.opendir(dir_z.ptr) orelse return;
    defer _ = c.closedir(dp);

    while (c.readdir(dp)) |ent| {
        const name_ptr: [*:0]const u8 = @ptrCast(&ent.*.d_name);
        const name = std.mem.span(name_ptr);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (name.len == 0 or name[0] == '.') continue;
        if (std.mem.endsWith(u8, name, "-wal") or std.mem.endsWith(u8, name, "-shm") or std.mem.endsWith(u8, name, ".db")) continue;

        const child_abs = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ abs_dir, name });
        const child_rel = if (rel_prefix.len == 0)
            try ctx.alloc.dupe(u8, name)
        else
            try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ rel_prefix, name });

        const child_z = try cStr(ctx.alloc, child_abs);
        var st: c.struct_stat = undefined;
        if (c.lstat(child_z.ptr, &st) != 0) continue;

        var mode = st.st_mode & c.S_IFMT;
        if (mode == c.S_IFLNK) {
            if (depth == 1 and std.mem.eql(u8, top_cat, "projects")) {
                if (c.stat(child_z.ptr, &st) != 0) continue;
                mode = st.st_mode & c.S_IFMT;
            } else continue;
        }
        if (mode == c.S_IFDIR) {
            if (depth == 0) {
                if (!isCanonicalTopDir(name, ctx.is_gr0b)) continue;
                try walkDirectoryRecursive(ctx, child_abs, child_rel, name, depth + 1);
            } else {
                if (isIgnoredDir(name)) continue;
                try walkDirectoryRecursive(ctx, child_abs, child_rel, top_cat, depth + 1);
            }
        } else if (mode == c.S_IFREG) {
            if (depth == 0 and !ctx.is_gr0b) continue;
            if (std.mem.endsWith(u8, name, ".Lock")) continue;
            const ext = extFromFilename(name);
            if ((std.mem.eql(u8, top_cat, "dream") or std.mem.eql(u8, top_cat, "fleet")) and std.ascii.eqlIgnoreCase(ext, ".json")) continue;
            if (std.mem.eql(u8, top_cat, "projects") and !isTextExtension(ext) and !std.ascii.eqlIgnoreCase(ext, ".json")) continue;
            try indexSingleFile(ctx, child_abs, child_rel, name, if (depth == 0) "root" else top_cat, st);
        }
    }
}

fn isVaultFreshSinceLastSync(alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8) bool {
    var st = common.SqlStmt.prepareOpt(db, "SELECT val_int, unixepoch() FROM sync_meta WHERE key='last_sync';") orelse return false;
    defer st.deinit();
    if (!st.stepRow()) return false;
    const last_sync = st.int(0);
    const now_ts = st.int(1);
    if (last_sync <= 0 or now_ts < last_sync or (now_ts - last_sync) >= 3600) return false;

    const watch_rels = [_][]const u8{
        "decisions",           "integrity/open.md",  "session-logs", "session-logs/claude",
        "session-logs/gemini", "session-logs/codex", "docs",
    };
    for (watch_rels) |rel| {
        const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root_path, rel }) catch return false;
        if (common.statPath(alloc, p)) |meta| if (meta.mtime >= last_sync) return false;
    }
    return true;
}

fn syncWorkspace(alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8, is_gr0b: bool, out: *OutputBuffer, quiet: bool) !void {
    if (quiet and isVaultFreshSinceLastSync(alloc, db, root_path)) {
        return;
    }
    var cache: std.StringHashMapUnmanaged(CachedArtifact) = .empty;
    if (common.SqlStmt.prepareOpt(db, "SELECT id, rel_path, mtime, size_bytes FROM artifacts WHERE is_deleted = 0;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        while (st.stepRow()) {
            try cache.put(alloc, try alloc.dupe(u8, st.text(1)), .{ .id = st.int(0), .mtime = st.float(2), .size_bytes = st.int(3) });
        }
    }
    if (common.SqlStmt.prepareOpt(db, "SELECT rel_path FROM artifacts a WHERE is_deleted = 0 AND NOT EXISTS (SELECT 1 FROM artifacts_fts f WHERE f.rowid = a.id);")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        while (st.stepRow()) if (cache.getPtr(st.text(0))) |entry| {
            entry.mtime = -1;
        };
    }

    try execSql(db, "BEGIN IMMEDIATE;");
    errdefer execSql(db, "ROLLBACK;") catch {};

    var ctx = WalkCtx{ .alloc = alloc, .db = db, .root_path = root_path, .is_gr0b = is_gr0b, .cache = &cache };
    try walkDirectoryRecursive(&ctx, root_path, "", "root", 0);

    var del_cnt: usize = 0;
    var upd_del = common.SqlStmt.prepareOpt(db, "UPDATE artifacts SET is_deleted=1, updated_at=unixepoch() WHERE id=?1;");
    defer if (upd_del) |*s| s.deinit();
    var fts_del = common.SqlStmt.prepareOpt(db, "DELETE FROM artifacts_fts WHERE rowid=?1;");
    defer if (fts_del) |*s| s.deinit();
    var it = cache.iterator();
    while (it.next()) |entry| {
        if (!entry.value_ptr.seen) {
            const id = entry.value_ptr.id;
            if (upd_del) |*s| {
                s.reset();
                s.bindInt(1, id);
                _ = s.stepDone();
            }
            if (fts_del) |*s| {
                s.reset();
                s.bindInt(1, id);
                _ = s.stepDone();
            }
            del_cnt += 1;
        }
    }

    try execSql(db, "DELETE FROM artifacts_fts WHERE rowid NOT IN (SELECT id FROM artifacts WHERE is_deleted = 0);");
    if (!quiet) {
        try syncGr0bKgFromFts(alloc, db);
        try syncGr0bPitfalls(alloc, db, root_path);
    }
    try execSql(db, "INSERT OR REPLACE INTO sync_meta(key, val_int) VALUES('last_sync', unixepoch());");
    try execSql(db, "COMMIT;");
    if (!quiet) try out.print("Synced: {d} new, {d} updated, {d} deleted\n", .{ ctx.new_cnt, ctx.upd_cnt, del_cnt });
}

fn cmdMap(alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8, is_gr0b: bool, out: *OutputBuffer) !void {
    try syncWorkspace(alloc, db, root_path, is_gr0b, out, true);
    if (common.SqlStmt.prepareOpt(db, "SELECT active_files, kg_nodes, active_kg_edges FROM v_map;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        if (st.stepRow()) try out.print("=== GR0B MAP ({d} indexed files | {d} KG nodes | {d} KG edges) ===\n", .{ st.int(0), st.int(1), st.int(2) });
    }
    if (!is_gr0b) return;
    if (common.SqlStmt.prepareOpt(db, "SELECT category, COUNT(*) FROM artifacts WHERE is_deleted=0 GROUP BY category ORDER BY COUNT(*) DESC;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        try out.writeAll("[SECTIONS]");
        var first = true;
        while (st.stepRow()) {
            try out.writeAll(if (!first) " | " else " ");
            first = false;
            try out.print("{s}: {d}", .{ st.text(0), st.int(1) });
        }
        try out.writeAll("\n");
    }
    if (common.SqlStmt.prepareOpt(db, "SELECT rel_path, title FROM artifacts WHERE is_deleted=0 ORDER BY mtime DESC LIMIT 8;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        try out.writeAll("[RECENT BRAIN ARTIFACTS]\n");
        while (st.stepRow()) try out.print("  • {s} — {s}\n", .{ st.text(0), st.text(1) });
    }
}

fn cmdGraph(alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8, is_gr0b: bool, args: []const []const u8, out: *OutputBuffer) !void {
    try syncWorkspace(alloc, db, root_path, is_gr0b, out, true);
    if (args.len >= 4 and std.mem.eql(u8, args[0], "link")) {
        const subj = args[1];
        const pred = args[2];
        const obj = args[3];
        upsertKgEntity(db, subj, if (std.mem.indexOfScalar(u8, subj, ':')) |col| subj[0..col] else "entity", subj, "");
        upsertKgEntity(db, obj, if (std.mem.indexOfScalar(u8, obj, ':')) |col| obj[0..col] else "entity", obj, "");
        upsertKgEdge(db, subj, pred, obj, "manual");
        try out.print("Linked: {s} --[{s}]--> {s}\n", .{ subj, pred, obj });
        return;
    }
    if (args.len >= 2 and std.mem.eql(u8, args[0], "traverse")) {
        const seed = args[1];
        const q =
            \\WITH RECURSIVE walk(node, path, depth) AS (
            \\    SELECT ?1, ?1, 0 UNION ALL
            \\    SELECT CASE WHEN e.subject_id = w.node THEN e.object_id ELSE e.subject_id END,
            \\        w.path || CASE WHEN e.subject_id = w.node THEN ' --[' || e.predicate || ']--> ' || e.object_id ELSE ' <--[' || e.predicate || ']-- ' || e.subject_id END,
            \\        w.depth + 1
            \\    FROM kg_edges e JOIN walk w ON (e.subject_id = w.node OR e.object_id = w.node)
            \\    WHERE w.depth < 3 AND e.valid_until = 2147483647 AND instr(w.path, CASE WHEN e.subject_id = w.node THEN e.object_id ELSE e.subject_id END) = 0
            \\) SELECT DISTINCT depth, path FROM walk WHERE depth > 0 ORDER BY depth ASC;
        ;
        try out.print("=== KG TRAVERSAL FROM '{s}' ===\n", .{seed});
        if (common.SqlStmt.prepareOpt(db, q)) |*st_v| {
            var st = st_v.*;
            defer st.deinit();
            st.bindStr(1, seed);
            while (st.stepRow()) try out.print("  [hop {d}] {s}\n", .{ st.int(0), st.text(1) });
        }
        return;
    }
    if (common.SqlStmt.prepareOpt(db, "SELECT entity_id, entity_type, name, summary FROM kg_entities ORDER BY entity_type, entity_id LIMIT 25;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        try out.writeAll("=== KNOWLEDGE GRAPH ENTITIES ===\n");
        while (st.stepRow()) {
            const s = st.text(3);
            try out.print("  • {s} ({s}): {s} — {s}\n", .{ st.text(0), st.text(1), st.text(2), s[0..@min(s.len, 80)] });
        }
    }
    if (common.SqlStmt.prepareOpt(db, "SELECT subject_id, predicate, object_id FROM kg_edges WHERE valid_until=2147483647 LIMIT 25;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        try out.writeAll("Active Bi-Temporal Edges:\n");
        while (st.stepRow()) try out.print("  • {s} --[{s}]--> {s}\n", .{ st.text(0), st.text(1), st.text(2) });
    }
}

fn writeGuardDecisionRow(out: *OutputBuffer, dr_count: *usize, st: *const common.SqlStmt) !void {
    if (dr_count.* == 0) try out.writeAll("\nRelevant Decision Records:\n");
    dr_count.* += 1;
    const sup_by = st.text(3);
    if (sup_by.len > 0) {
        try out.print("  - {s}: {s} [superseded by {s}]\n", .{ st.text(0), st.text(1), sup_by });
    } else {
        try out.print("  - {s}: {s}\n", .{ st.text(0), st.text(1) });
    }
    const dr_sum = st.text(2);
    if (dr_sum.len > 0) try out.print("    Summary: {s}\n", .{dr_sum[0..@min(dr_sum.len, 140)]});
}

fn cmdGuard(alloc: std.mem.Allocator, db: ?*c.sqlite3, root_path: []const u8, is_gr0b: bool, target_raw: []const u8, out: *OutputBuffer) !void {
    try syncWorkspace(alloc, db, root_path, is_gr0b, out, true);
    if (is_gr0b) try ensurePitfallsPopulated(alloc, db, root_path);

    const target = std.mem.trim(u8, target_raw, " \t\r\n");
    if (target.len == 0) return out.writeAll("ERROR: target required for guard (e.g. 'daemon_muzero.zig', 'DR-157')\n");
    try out.print("=== GR0B GUARD: '{s}' ===\n", .{target});

    const like_pat = try std.fmt.allocPrint(alloc, "%{s}%", .{target});
    const base = std.fs.path.basename(target);
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
    const stem_pat = try std.fmt.allocPrint(alloc, "%{s}%", .{if (stem.len >= 3) stem else target});

    if (c.getenv("GR0B_GUARD_DUMP") != null) {
        if (common.SqlStmt.prepareOpt(db, "SELECT pitfall_id, blocking, (target_anchor LIKE ?1), (title LIKE ?1), (failure_point LIKE ?1) FROM pitfalls WHERE title LIKE ?1 OR target_anchor LIKE ?1 OR failure_point LIKE ?1 ORDER BY blocking DESC, pitfall_id ASC;")) |*ast_v| {
            var ast = ast_v.*;
            defer ast.deinit();
            ast.bindStr(1, like_pat);
            var rank: usize = 0;
            while (ast.stepRow()) : (rank += 1) {
                std.debug.print("kwdump\t{s}\t{d}\t{d}\t{d}\t{d}\t{d}\n", .{ ast.text(0), rank, ast.int(1), ast.int(2), ast.int(3), ast.int(4) });
            }
        }
    }

    const repo_root = common.repoRoot(alloc) catch |err| blk: {
        std.debug.print("[gr0b guard] could not find the repo root ({}); anchors not checked\n", .{err});
        break :blk null;
    };
    const disk_repo = common.DiskRepo{ .root = repo_root orelse "" };
    var pitfall_count: usize = 0;
    if (common.SqlStmt.prepareOpt(db, "SELECT pitfall_id, title, category, blocking, target_anchor, failure_point, why_not_retry FROM pitfalls WHERE title LIKE ?1 OR target_anchor LIKE ?1 OR failure_point LIKE ?1 ORDER BY blocking DESC, pitfall_id ASC LIMIT 8;")) |*st_v| {
        var st = st_v.*;
        defer st.deinit();
        st.bindStr(1, like_pat);
        while (st.stepRow()) {
            if (pitfall_count == 0) try out.writeAll("\nActive Pitfalls & Scars:\n");
            pitfall_count += 1;
            const panchor = st.text(4);
            const pfail = st.text(5);
            const pwhy = st.text(6);
            const check: common.AnchorCheck = if (repo_root != null) try common.checkAnchors(alloc, disk_repo.source(), panchor) else .unchecked;
            const block_tag = switch (check) {
                .stale => |why| try std.fmt.allocPrint(alloc, "STALE: {s}", .{why}),
                else => if (st.int(3) != 0) "BLOCKING" else "advisory",
            };
            try out.print("  - [{s}] {s} [{s}] ({s})\n", .{ st.text(0), st.text(1), block_tag, st.text(2) });
            if (panchor.len > 0) try out.print("    Anchors: {s}\n", .{panchor});
            if (pfail.len > 0) try out.print("    Failure: {s}\n", .{pfail[0..@min(pfail.len, 180)]});
            if (pwhy.len > 0) try out.print("    Why: {s}\n", .{pwhy[0..@min(pwhy.len, 180)]});
        }
    }
    if (pitfall_count == 0) try out.writeAll("\nActive Pitfalls & Scars:\n  (none matching target)\n");

    var session_count: usize = 0;
    const sessions_shown = 3;
    if (common.SqlStmt.prepareOpt(db, "SELECT DISTINCT subject_id, source_ref FROM kg_edges WHERE predicate = 'modified' AND object_id LIKE ?1 AND valid_until = 2147483647 ORDER BY subject_id DESC;")) |*sst_v| {
        var sst = sst_v.*;
        defer sst.deinit();
        sst.bindStr(1, like_pat);
        while (sst.stepRow()) {
            if (session_count == 0) try out.writeAll("\nSessions Modifying Target:\n");
            session_count += 1;
            if (session_count <= sessions_shown) try out.print("  - {s} (log: {s})\n", .{ sst.text(0), sst.text(1) });
        }
    }
    if (session_count > sessions_shown) try out.print("  (+{d} older)\n", .{session_count - sessions_shown});
    if (session_count == 0) try out.writeAll("\nSessions Modifying Target:\n  (no modifying sessions recorded in KG)\n");

    var dr_count: usize = 0;
    var other_project_drs: usize = 0;
    const cwd_project = brief.cwdProject(alloc, try common.getEnvHome(alloc)) catch |err| blk: {
        std.debug.print("[gr0b guard] project of the current directory unknown ({s}); not filtering decisions by project\n", .{@errorName(err)});
        break :blk null;
    };
    const dr_sql =
        \\SELECT e.object_id, COALESCE(ent.name, ''), COALESCE(ent.summary, ''),
        \\  (SELECT s.subject_id FROM kg_edges s WHERE s.predicate='supersedes' AND s.object_id=e.object_id AND s.valid_until=2147483647 LIMIT 1) AS sup_by,
        \\  COALESCE(json_extract(ent.attributes, '$.project'), ''),
        \\  (e.object_id LIKE ?1 OR ent.name LIKE ?2 OR ent.summary LIKE ?2), COUNT(DISTINCT e.subject_id)
        \\FROM kg_edges e LEFT JOIN kg_entities ent ON ent.entity_id = e.object_id
        \\WHERE e.predicate = 'references' AND e.object_id LIKE 'decision:%' AND e.valid_until = 2147483647
        \\  AND (e.subject_id IN (SELECT subject_id FROM kg_edges WHERE predicate='modified' AND object_id LIKE ?1 AND valid_until=2147483647) OR e.object_id LIKE ?1)
        \\GROUP BY e.object_id
        \\ORDER BY (e.object_id LIKE ?1 OR ent.name LIKE ?2 OR ent.summary LIKE ?2) DESC, COUNT(DISTINCT e.subject_id) DESC, e.object_id DESC;
    ;
    if (common.SqlStmt.prepareOpt(db, dr_sql)) |*dst_v| {
        var dst = dst_v.*;
        defer dst.deinit();
        dst.bindStr(1, like_pat);
        dst.bindStr(2, stem_pat);
        var dr_rank: usize = 0;
        while (dst.stepRow()) : (dr_rank += 1) {
            const dr_project = dst.text(4);
            if (c.getenv("GR0B_GUARD_DUMP") != null) {
                const other = if (cwd_project) |p| dr_project.len > 0 and !common.stampIncludes(dr_project, p) else false;
                std.debug.print("drdump\t{s}\t{d}\t{d}\t{d}\t{d}\n", .{ dst.text(0), dr_rank, dst.int(5), dst.int(6), @intFromBool(other) });
            }
            if (cwd_project) |p| if (dr_project.len > 0 and !common.stampIncludes(dr_project, p)) {
                other_project_drs += 1;
                continue;
            };
            if (dr_count < 5) try writeGuardDecisionRow(out, &dr_count, &dst);
        }
    }
    if (dr_count == 0) {
        const direct_dr_sql =
            \\SELECT entity_id, COALESCE(name, ''), COALESCE(summary, ''),
            \\  (SELECT s.subject_id FROM kg_edges s WHERE s.predicate='supersedes' AND s.object_id=kg_entities.entity_id AND s.valid_until=2147483647 LIMIT 1) AS sup_by
            \\FROM kg_entities WHERE entity_type = 'decision' AND (entity_id LIKE ?1 OR name LIKE ?1) LIMIT 5;
        ;
        if (common.SqlStmt.prepareOpt(db, direct_dr_sql)) |*dd_v| {
            var dd = dd_v.*;
            defer dd.deinit();
            dd.bindStr(1, like_pat);
            while (dd.stepRow()) try writeGuardDecisionRow(out, &dr_count, &dd);
        }
    }
    if (dr_count == 0) try out.writeAll("\nRelevant Decision Records:\n  (no decision records linked)\n");
    if (other_project_drs > 0) try out.print("  ({d} linked decision{s} from other projects left out)\n", .{ other_project_drs, if (other_project_drs == 1) "" else "s" });
}

fn cmdSql(db: ?*c.sqlite3, sql_raw: []const u8, out: *OutputBuffer) !void {
    var st = common.SqlStmt.prepareOpt(db, sql_raw) orelse return out.writeAll("SQL Error\n");
    defer st.deinit();
    const col_cnt = st.colCount();
    while (st.stepRow()) {
        var col: c_int = 0;
        while (col < col_cnt) : (col += 1) {
            if (col > 0) try out.writeAll(" | ");
            const cname = st.colName(col);
            if (cname.len > 0) try out.print("{s}=", .{cname});
            try out.writeAll(st.text(col));
        }
        try out.writeAll("\n");
    }
}

/// Runs one vault command, as `atlas --gr0b <verb> ...` did: `sync`, `map` (the default),
/// `graph traverse <id>`, `guard <target>`, `sql <query>`. `vault` is the vault root (~/.gr0b).
pub fn run(alloc: std.mem.Allocator, vault: []const u8, args: []const []const u8, out: *OutputBuffer) !void {
    const db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault});
    const db = try openDatabase(alloc, db_path);
    defer _ = c.sqlite3_close(db);
    const cmd = if (args.len > 0) args[0] else "map";
    if (std.mem.eql(u8, cmd, "sync")) {
        try syncWorkspace(alloc, db, vault, true, out, false);
    } else if (std.mem.eql(u8, cmd, "graph")) {
        try cmdGraph(alloc, db, vault, true, args[1..], out);
    } else if (std.mem.eql(u8, cmd, "guard")) {
        try cmdGuard(alloc, db, vault, true, if (args.len > 1) args[1] else "", out);
    } else if (std.mem.eql(u8, cmd, "sql")) {
        if (args.len > 1) try cmdSql(db, try std.mem.join(alloc, " ", args[1..]), out);
    } else {
        try cmdMap(alloc, db, vault, true, out);
    }
}

test "vault_index compiles every command" {
    std.testing.refAllDecls(@This());
}

/// Re-indexes the vault at `vault` (~/.gr0b) and writes the "Synced: ..." line to `out`.
/// What `gr0b sync`, the MCP write tools, `gr0b decisions` and `gr0b reflect` call.
pub fn sync(alloc: std.mem.Allocator, vault: []const u8, out: *OutputBuffer) !void {
    const db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault});
    const db = try openDatabase(alloc, db_path);
    defer _ = c.sqlite3_close(db);
    try syncWorkspace(alloc, db, vault, true, out, false);
}

/// Quiet incremental refresh before search when `vault` exists on disk.
pub fn ensureFresh(alloc: std.mem.Allocator, vault: []const u8) !void {
    if (!common.fileExists(alloc, vault)) return;
    const db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault});
    const db = try openDatabase(alloc, db_path);
    defer _ = c.sqlite3_close(db);
    var dummy = OutputBuffer{ .alloc = alloc };
    defer dummy.deinit();
    try syncWorkspace(alloc, db, vault, true, &dummy, true);
}

test "supersedes edges come only from the superseded record; its references expire" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    try schema.ensureSchema(db);
    try execSql(db,
        \\INSERT INTO artifacts_fts(rel_path, file_name, category, title, tags, summary, body_content) VALUES
        \\ ('decisions/DR-001-old.md', 'DR-001-old.md', 'decisions', 'old', '', '', 'status: superseded
        \\superseded-by: DR-002
        \\Builds on DR-000.'),
        \\ ('decisions/DR-002-new.md', 'DR-002-new.md', 'decisions', 'new', '', '', 'Supersedes DR-001. This supersedes DR-005''s open phases too.
        \\Quoting the format: superseded by DR-007 is how it reads.'),
        \\ ('decisions/DR-005-kept.md', 'DR-005-kept.md', 'decisions', 'kept', '', '', 'status: accepted');
    );
    try syncGr0bKgFromFts(a, db);

    const q = "SELECT subject_id||'>'||predicate||'>'||object_id||':'||(valid_until = 2147483647) FROM kg_edges ORDER BY 1;";
    var st: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, q.ptr, @intCast(q.len), &st, null));
    defer _ = c.sqlite3_finalize(st);
    var got: std.ArrayListUnmanaged(u8) = .empty;
    while (c.sqlite3_step(st) == c.SQLITE_ROW) {
        try got.appendSlice(a, colText(st, 0));
        try got.append(a, '\n');
    }
    try std.testing.expectEqualStrings(
        \\decision:DR-001>references>decision:DR-000:0
        \\decision:DR-002>references>decision:DR-001:1
        \\decision:DR-002>references>decision:DR-005:1
        \\decision:DR-002>references>decision:DR-007:1
        \\decision:DR-002>supersedes>decision:DR-001:1
        \\
    , got.items);
}

test "PitfallWriter upserts by id" {
    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    try schema.ensureSchema(db);
    var w = try PitfallWriter.init(db);
    defer w.deinit();
    w.put(.{ .id = "P-1", .title = "first", .category = "x" });
    w.put(.{ .id = "P-1", .title = "second", .category = "x", .blocking = false });
    const q = "SELECT title, blocking, count(*) FROM pitfalls;";
    var st: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, q.ptr, @intCast(q.len), &st, null));
    defer _ = c.sqlite3_finalize(st);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(st));
    try std.testing.expectEqualStrings("second", colText(st, 0));
    try std.testing.expectEqual(@as(i64, 0), c.sqlite3_column_int64(st, 1));
    try std.testing.expectEqual(@as(i64, 1), c.sqlite3_column_int64(st, 2));
}

test "sync restores a live file's missing search row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vault = "/tmp/test_gr0b_vault_fts_repair";
    const dirs = [_][:0]const u8{ vault, vault ++ "/decisions", vault ++ "/.atlas" };
    for (dirs) |d| _ = c.mkdir(d.ptr, 0o755);
    try common.writeFile(a, vault ++ "/decisions/DR-001-repair.md", "---\ntitle: \"Repair me\"\nstatus: accepted\n---\nsearchable words here\n");
    defer {
        const files = [_][:0]const u8{ vault ++ "/decisions/DR-001-repair.md", vault ++ "/.atlas/gr0b.db", vault ++ "/.atlas/gr0b.db-wal", vault ++ "/.atlas/gr0b.db-shm" };
        for (files) |f| _ = c.unlink(f.ptr);
    }

    var out = OutputBuffer{ .alloc = a };
    try sync(a, vault, &out);
    const db = try openDatabase(a, vault ++ "/.atlas/gr0b.db");
    defer _ = c.sqlite3_close(db);
    try execSql(db, "DELETE FROM artifacts_fts;");
    try sync(a, vault, &out);

    const q = "SELECT count(*) FROM artifacts_fts WHERE artifacts_fts MATCH 'searchable';";
    var st: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, q.ptr, @intCast(q.len), &st, null));
    defer _ = c.sqlite3_finalize(st);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(st));
    try std.testing.expectEqual(@as(i64, 1), c.sqlite3_column_int64(st, 0));
}

test "cold uninitialized vault: map and guard create parent directories cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cold_vault = try std.fmt.allocPrint(a, "/tmp/test_gr0b_cold_vault_{d}/.gr0b", .{c.getpid()});
    const db_file = try std.fmt.allocPrint(a, "{s}/.atlas/gr0b.db", .{cold_vault});
    const db_wal = try std.fmt.allocPrint(a, "{s}/.atlas/gr0b.db-wal", .{cold_vault});
    const db_shm = try std.fmt.allocPrint(a, "{s}/.atlas/gr0b.db-shm", .{cold_vault});
    defer {
        _ = c.unlink((cStr(a, db_file) catch unreachable).ptr);
        _ = c.unlink((cStr(a, db_wal) catch unreachable).ptr);
        _ = c.unlink((cStr(a, db_shm) catch unreachable).ptr);
    }

    var map_out = OutputBuffer{ .alloc = a };
    try run(a, cold_vault, &.{"map"}, &map_out);
    try std.testing.expect(std.mem.indexOf(u8, map_out.list.items, "=== GR0B MAP (0 indexed files | 0 KG nodes | 0 KG edges) ===") != null);

    var guard_out = OutputBuffer{ .alloc = a };
    try run(a, cold_vault, &.{ "guard", "src/gr0b_cli.zig" }, &guard_out);
    try std.testing.expect(std.mem.indexOf(u8, guard_out.list.items, "=== GR0B GUARD: 'src/gr0b_cli.zig' ===") != null);
}
