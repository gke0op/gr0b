//! schema.zig — the gr0b.db schema (DR-192, upgraded to v2 for gr0b v0.4.0).
//! Every table in `~/.gr0b/.atlas/gr0b.db` is declared here and nowhere else.
//! Versioned with `PRAGMA user_version`. A change to any table is a new numbered migration
//! here plus a regenerated fixture (`testdata/gr0b_schema_v2.txt`), never an edit to v1.
//!
//! Schema v2 changes:
//!   - Drops legacy v1 tables (`projects`, `campaigns`, `signals`, `activity_log`) and their indexes.
//!   - Simplifies `v_map` to live vault counts (`active_files`, `kg_nodes`, `active_kg_edges`).
//!   - Adds `project TEXT NOT NULL DEFAULT ''` (+ `idx_pitfalls_project`) to `pitfalls`.
//!   - Adds `active_seats` (+ `idx_active_seats_expires`) for multi-agent collision warnings.

const std = @import("std");
const common = @import("common.zig");
const c = common.c;

/// Schema version written to `PRAGMA user_version` by `ensureSchema`.
pub const version: i64 = 2;

/// Also used on its own for `.atlas/code.db`, which shares the embeddings cache but nothing else.
pub const EMBEDDINGS_CACHE_DDL =
    \\CREATE TABLE IF NOT EXISTS embeddings_cache (
    \\    entity_key TEXT PRIMARY KEY,
    \\    content_hash INTEGER NOT NULL,
    \\    dim INTEGER NOT NULL,
    \\    vec BLOB NOT NULL
    \\);
;

const V1_BEFORE_CACHE =
    \\CREATE TABLE IF NOT EXISTS artifacts (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    rel_path TEXT NOT NULL UNIQUE,
    \\    file_name TEXT NOT NULL,
    \\    extension TEXT NOT NULL,
    \\    category TEXT NOT NULL,
    \\    size_bytes INTEGER NOT NULL,
    \\    sha256 TEXT NOT NULL,
    \\    mtime REAL NOT NULL,
    \\    title TEXT,
    \\    summary TEXT,
    \\    tags TEXT DEFAULT '[]',
    \\    word_count INTEGER DEFAULT 0,
    \\    is_deleted INTEGER DEFAULT 0,
    \\    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    updated_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\CREATE TABLE IF NOT EXISTS projects (
    \\    slug TEXT PRIMARY KEY,
    \\    name TEXT NOT NULL,
    \\    root_rel_path TEXT NOT NULL,
    \\    target_path TEXT NOT NULL,
    \\    primary_language TEXT NOT NULL,
    \\    build_system TEXT,
    \\    description TEXT,
    \\    git_branch TEXT,
    \\    git_commit TEXT,
    \\    file_count INTEGER DEFAULT 0,
    \\    status TEXT DEFAULT 'active',
    \\    updated_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\CREATE TABLE IF NOT EXISTS campaigns (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    queue_file TEXT UNIQUE,
    \\    platform TEXT NOT NULL,
    \\    status TEXT NOT NULL DEFAULT 'staged_draft',
    \\    text_content TEXT NOT NULL,
    \\    char_count INTEGER DEFAULT 0,
    \\    media_paths TEXT DEFAULT '[]',
    \\    external_url TEXT,
    \\    created_at TEXT,
    \\    updated_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\CREATE TABLE IF NOT EXISTS signals (
    \\    signal_key TEXT PRIMARY KEY,
    \\    name TEXT NOT NULL,
    \\    repo_url TEXT NOT NULL,
    \\    tier TEXT NOT NULL,
    \\    tags TEXT DEFAULT '[]',
    \\    source_url TEXT,
    \\    source_platform TEXT,
    \\    source_creator TEXT,
    \\    stars INTEGER DEFAULT 0,
    \\    forks INTEGER DEFAULT 0,
    \\    language TEXT,
    \\    license TEXT,
    \\    last_push TEXT,
    \\    transcript_summary TEXT,
    \\    assessment TEXT,
    \\    relevance_to_organism TEXT,
    \\    action_items TEXT DEFAULT '[]',
    \\    discovered_at TEXT,
    \\    updated_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\CREATE TABLE IF NOT EXISTS kg_entities (
    \\    entity_id TEXT PRIMARY KEY,
    \\    entity_type TEXT NOT NULL,
    \\    name TEXT NOT NULL,
    \\    summary TEXT,
    \\    attributes JSON DEFAULT '{}',
    \\    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    updated_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\CREATE TABLE IF NOT EXISTS kg_edges (
    \\    edge_id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    subject_id TEXT NOT NULL REFERENCES kg_entities(entity_id) ON DELETE CASCADE,
    \\    predicate TEXT NOT NULL,
    \\    object_id TEXT NOT NULL REFERENCES kg_entities(entity_id) ON DELETE CASCADE,
    \\    weight REAL DEFAULT 1.0,
    \\    source_ref TEXT,
    \\    valid_from INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    valid_until INTEGER NOT NULL DEFAULT 2147483647,
    \\    system_from INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    system_until INTEGER NOT NULL DEFAULT 2147483647,
    \\    UNIQUE(subject_id, predicate, object_id, valid_until)
    \\);
    \\CREATE TABLE IF NOT EXISTS activity_log (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    ts INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    actor TEXT NOT NULL DEFAULT 'egregore',
    \\    action TEXT NOT NULL,
    \\    target TEXT,
    \\    summary TEXT NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS sync_meta (
    \\    key TEXT PRIMARY KEY,
    \\    val_int INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_artifacts_cat_del ON artifacts(category, is_deleted);
    \\CREATE INDEX IF NOT EXISTS idx_artifacts_mtime ON artifacts(mtime DESC);
    \\CREATE INDEX IF NOT EXISTS idx_artifacts_sha256 ON artifacts(sha256);
    \\CREATE INDEX IF NOT EXISTS idx_campaigns_status ON campaigns(status, platform);
    \\CREATE INDEX IF NOT EXISTS idx_signals_tier ON signals(tier, stars DESC);
    \\CREATE INDEX IF NOT EXISTS idx_kg_entities_type ON kg_entities(entity_type);
    \\CREATE INDEX IF NOT EXISTS idx_kg_edges_subj ON kg_edges(subject_id, predicate, valid_until);
    \\CREATE INDEX IF NOT EXISTS idx_kg_edges_obj ON kg_edges(object_id, predicate, valid_until);
    \\CREATE INDEX IF NOT EXISTS idx_activity_ts ON activity_log(ts DESC);
    \\CREATE VIRTUAL TABLE IF NOT EXISTS artifacts_fts USING fts5(
    \\    rel_path,
    \\    file_name,
    \\    category,
    \\    title,
    \\    tags,
    \\    summary,
    \\    body_content,
    \\    tokenize = 'porter unicode61 remove_diacritics 2'
    \\);
    \\CREATE VIEW IF NOT EXISTS v_map AS
    \\SELECT
    \\    (SELECT COUNT(*) FROM artifacts WHERE is_deleted = 0) AS active_files,
    \\    (SELECT COUNT(*) FROM projects WHERE status = 'active') AS active_projects,
    \\    (SELECT COUNT(*) FROM campaigns WHERE status = 'staged_draft') AS staged_campaigns,
    \\    (SELECT COUNT(*) FROM signals) AS total_signals,
    \\    (SELECT COUNT(*) FROM signals WHERE tier = 'S') AS tier_s_signals,
    \\    (SELECT COUNT(*) FROM kg_entities) AS kg_nodes,
    \\    (SELECT COUNT(*) FROM kg_edges WHERE valid_until = 2147483647) AS active_kg_edges;
    \\CREATE VIEW IF NOT EXISTS v_recent AS
    \\SELECT
    \\    datetime(mtime, 'unixepoch', 'localtime') AS modified_local,
    \\    category,
    \\    rel_path,
    \\    title,
    \\    size_bytes
    \\FROM artifacts
    \\WHERE is_deleted = 0
    \\ORDER BY mtime DESC
    \\LIMIT 20;
    \\CREATE TABLE IF NOT EXISTS pitfalls (
    \\    pitfall_id TEXT PRIMARY KEY,
    \\    title TEXT NOT NULL,
    \\    category TEXT NOT NULL,
    \\    blocking INTEGER NOT NULL DEFAULT 1,
    \\    target_anchor TEXT NOT NULL DEFAULT '',
    \\    failure_point TEXT NOT NULL DEFAULT '',
    \\    why_not_retry TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_pitfalls_anchor ON pitfalls(target_anchor);
    \\CREATE INDEX IF NOT EXISTS idx_pitfalls_cat ON pitfalls(category, blocking);
    \\CREATE TABLE IF NOT EXISTS transcript_attestations (
    \\    rel_path TEXT PRIMARY KEY,
    \\    size_bytes INTEGER NOT NULL,
    \\    sha256 TEXT NOT NULL,
    \\    attested_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
;

const V2_BEFORE_CACHE =
    \\CREATE TABLE IF NOT EXISTS artifacts (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    rel_path TEXT NOT NULL UNIQUE,
    \\    file_name TEXT NOT NULL,
    \\    extension TEXT NOT NULL,
    \\    category TEXT NOT NULL,
    \\    size_bytes INTEGER NOT NULL,
    \\    sha256 TEXT NOT NULL,
    \\    mtime REAL NOT NULL,
    \\    title TEXT,
    \\    summary TEXT,
    \\    tags TEXT DEFAULT '[]',
    \\    word_count INTEGER DEFAULT 0,
    \\    is_deleted INTEGER DEFAULT 0,
    \\    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    updated_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\CREATE TABLE IF NOT EXISTS kg_entities (
    \\    entity_id TEXT PRIMARY KEY,
    \\    entity_type TEXT NOT NULL,
    \\    name TEXT NOT NULL,
    \\    summary TEXT,
    \\    attributes JSON DEFAULT '{}',
    \\    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    updated_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\CREATE TABLE IF NOT EXISTS kg_edges (
    \\    edge_id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    subject_id TEXT NOT NULL REFERENCES kg_entities(entity_id) ON DELETE CASCADE,
    \\    predicate TEXT NOT NULL,
    \\    object_id TEXT NOT NULL REFERENCES kg_entities(entity_id) ON DELETE CASCADE,
    \\    weight REAL DEFAULT 1.0,
    \\    source_ref TEXT,
    \\    valid_from INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    valid_until INTEGER NOT NULL DEFAULT 2147483647,
    \\    system_from INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    system_until INTEGER NOT NULL DEFAULT 2147483647,
    \\    UNIQUE(subject_id, predicate, object_id, valid_until)
    \\);
    \\CREATE TABLE IF NOT EXISTS sync_meta (
    \\    key TEXT PRIMARY KEY,
    \\    val_int INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_artifacts_cat_del ON artifacts(category, is_deleted);
    \\CREATE INDEX IF NOT EXISTS idx_artifacts_mtime ON artifacts(mtime DESC);
    \\CREATE INDEX IF NOT EXISTS idx_artifacts_sha256 ON artifacts(sha256);
    \\CREATE INDEX IF NOT EXISTS idx_kg_entities_type ON kg_entities(entity_type);
    \\CREATE INDEX IF NOT EXISTS idx_kg_edges_subj ON kg_edges(subject_id, predicate, valid_until);
    \\CREATE INDEX IF NOT EXISTS idx_kg_edges_obj ON kg_edges(object_id, predicate, valid_until);
    \\CREATE VIRTUAL TABLE IF NOT EXISTS artifacts_fts USING fts5(
    \\    rel_path,
    \\    file_name,
    \\    category,
    \\    title,
    \\    tags,
    \\    summary,
    \\    body_content,
    \\    tokenize = 'porter unicode61 remove_diacritics 2'
    \\);
    \\CREATE VIEW IF NOT EXISTS v_map AS
    \\SELECT
    \\    (SELECT COUNT(*) FROM artifacts WHERE is_deleted = 0) AS active_files,
    \\    (SELECT COUNT(*) FROM kg_entities) AS kg_nodes,
    \\    (SELECT COUNT(*) FROM kg_edges WHERE valid_until = 2147483647) AS active_kg_edges;
    \\CREATE VIEW IF NOT EXISTS v_recent AS
    \\SELECT
    \\    datetime(mtime, 'unixepoch', 'localtime') AS modified_local,
    \\    category,
    \\    rel_path,
    \\    title,
    \\    size_bytes
    \\FROM artifacts
    \\WHERE is_deleted = 0
    \\ORDER BY mtime DESC
    \\LIMIT 20;
    \\CREATE TABLE IF NOT EXISTS pitfalls (
    \\    pitfall_id TEXT PRIMARY KEY,
    \\    title TEXT NOT NULL,
    \\    category TEXT NOT NULL,
    \\    blocking INTEGER NOT NULL DEFAULT 1,
    \\    target_anchor TEXT NOT NULL DEFAULT '',
    \\    failure_point TEXT NOT NULL DEFAULT '',
    \\    why_not_retry TEXT NOT NULL DEFAULT '',
    \\    project TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_pitfalls_anchor ON pitfalls(target_anchor);
    \\CREATE INDEX IF NOT EXISTS idx_pitfalls_cat ON pitfalls(category, blocking);
    \\CREATE INDEX IF NOT EXISTS idx_pitfalls_project ON pitfalls(project);
    \\CREATE TABLE IF NOT EXISTS transcript_attestations (
    \\    rel_path TEXT PRIMARY KEY,
    \\    size_bytes INTEGER NOT NULL,
    \\    sha256 TEXT NOT NULL,
    \\    attested_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\CREATE TABLE IF NOT EXISTS active_seats (
    \\    seat_id TEXT PRIMARY KEY,
    \\    agent TEXT NOT NULL,
    \\    pid INTEGER NOT NULL DEFAULT 0,
    \\    cwd TEXT NOT NULL DEFAULT '',
    \\    project TEXT NOT NULL DEFAULT '',
    \\    task TEXT NOT NULL DEFAULT '',
    \\    target_files TEXT NOT NULL DEFAULT '',
    \\    started_at INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    expires_at INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_active_seats_expires ON active_seats(expires_at);
;

const AFTER_CACHE =
    \\CREATE TABLE IF NOT EXISTS epistemic_deltas (
    \\    delta_id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    anchor_type TEXT NOT NULL,
    \\    anchor_id TEXT NOT NULL,
    \\    delta_type TEXT NOT NULL,
    \\    before_agent TEXT NOT NULL DEFAULT '',
    \\    after_agent TEXT NOT NULL DEFAULT '',
    \\    before_session TEXT NOT NULL DEFAULT '',
    \\    after_session TEXT NOT NULL DEFAULT '',
    \\    before_timestamp TEXT NOT NULL DEFAULT '',
    \\    after_timestamp TEXT NOT NULL DEFAULT '',
    \\    after_state TEXT NOT NULL DEFAULT '',
    \\    before_quote TEXT NOT NULL DEFAULT '',
    \\    after_quote TEXT NOT NULL DEFAULT '',
    \\    UNIQUE(anchor_id, before_session, after_session, delta_type)
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_epistemic_anchor ON epistemic_deltas(anchor_id);
    \\CREATE INDEX IF NOT EXISTS idx_epistemic_before ON epistemic_deltas(before_session);
    \\CREATE INDEX IF NOT EXISTS idx_epistemic_after ON epistemic_deltas(after_session);
    \\CREATE TABLE IF NOT EXISTS transcript_audit_meta (
    \\    conv_id TEXT PRIMARY KEY,
    \\    mtime INTEGER NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS harvest_meta (
    \\    source_key TEXT PRIMARY KEY,
    \\    mtime INTEGER NOT NULL
    \\);
;

/// Retained for v1 -> v2 migration tests.
pub const V1_DDL: [:0]const u8 = V1_BEFORE_CACHE ++ "\n" ++ EMBEDDINGS_CACHE_DDL ++ "\n" ++ AFTER_CACHE;

/// Full v2 DDL.
pub const V2_DDL: [:0]const u8 = V2_BEFORE_CACHE ++ "\n" ++ EMBEDDINGS_CACHE_DDL ++ "\n" ++ AFTER_CACHE;

pub fn userVersion(db: ?*c.sqlite3) !i64 {
    var st: ?*c.sqlite3_stmt = null;
    const q = "PRAGMA user_version;";
    if (c.sqlite3_prepare_v2(db, q.ptr, @intCast(q.len), &st, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
    defer _ = c.sqlite3_finalize(st);
    if (c.sqlite3_step(st) != c.SQLITE_ROW) return error.SqliteStepFailed;
    return c.sqlite3_column_int64(st, 0);
}

fn hasTable(db: ?*c.sqlite3, table_name: []const u8) !bool {
    var st: ?*c.sqlite3_stmt = null;
    const q = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1 LIMIT 1;";
    if (c.sqlite3_prepare_v2(db, q.ptr, @intCast(q.len), &st, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
    defer _ = c.sqlite3_finalize(st);
    common.bindText(st, 1, table_name);
    return c.sqlite3_step(st) == c.SQLITE_ROW;
}

/// Brings `db` (gr0b.db) to `version` (v2). Cheap when already current: one PRAGMA read.
/// Version 0 (unversioned atlas/gr0b) and version 1 databases are migrated in place while
/// preserving existing rows and matching `testdata/gr0b_schema_v2.txt` byte-for-byte.
/// A newer version than this binary knows is an error, not a silent downgrade.
pub fn ensureSchema(db: ?*c.sqlite3) !void {
    const v = try userVersion(db);
    if (v == version) return;
    if (v > version) return error.SchemaTooNew;

    // Several agents run their own processes against one file: take the write lock first,
    // then re-read, so only one of them migrates.
    try common.execSql(db, "BEGIN IMMEDIATE;");
    var committed = false;
    defer if (!committed) {
        common.execSql(db, "ROLLBACK;") catch |e| std.debug.print("[gr0b-schema] rollback failed: {s}\n", .{@errorName(e)});
    };
    const v_locked = try userVersion(db);
    if (v_locked == version) {
        try common.execSql(db, "COMMIT;");
        committed = true;
        return;
    }
    if (v_locked > version) return error.SchemaTooNew;

    if (v_locked < 2) {
        const had_pitfalls = try hasTable(db, "pitfalls");
        if (had_pitfalls) {
            try common.execSql(db,
                \\DROP TABLE IF EXISTS temp._gr0b_pitfalls_mig;
                \\CREATE TEMP TABLE _gr0b_pitfalls_mig AS
                \\SELECT pitfall_id, title, category, blocking, target_anchor, failure_point, why_not_retry
                \\FROM pitfalls;
                \\DROP TABLE pitfalls;
            );
        }

        // Drop legacy v1 tables (and their indexes) + old 7-column v_map before V2_DDL.
        try common.execSql(db,
            \\DROP VIEW IF EXISTS v_map;
            \\DROP TABLE IF EXISTS projects;
            \\DROP TABLE IF EXISTS campaigns;
            \\DROP TABLE IF EXISTS signals;
            \\DROP TABLE IF EXISTS activity_log;
        );

        try common.execSql(db, V2_DDL);

        if (had_pitfalls) {
            try common.execSql(db,
                \\INSERT INTO pitfalls (pitfall_id, title, category, blocking, target_anchor, failure_point, why_not_retry)
                \\SELECT pitfall_id, title, category, blocking, target_anchor, failure_point, why_not_retry
                \\FROM temp._gr0b_pitfalls_mig;
                \\DROP TABLE temp._gr0b_pitfalls_mig;
            );
        }

        if (v_locked < 1) {
            // Orphan FTS rows an older epistemic wrote without an `artifacts` row.
            try common.execSql(db, "DELETE FROM artifacts_fts WHERE category = 'unlogged-transcript';");
        }
        try common.execSql(db, "PRAGMA user_version = 2;");
    }

    try common.execSql(db, "COMMIT;");
    committed = true;
}

/// Creates only the embeddings cache (for `.atlas/code.db`).
pub fn ensureEmbeddingsCache(db: ?*c.sqlite3) !void {
    try common.execSql(db, EMBEDDINGS_CACHE_DDL);
}

/// One line per object, `type name`, its `sqlite_master.sql`, then `;;`, ordered by type and
/// name. FTS5 shadow tables and sqlite internals are left out. Same format as the fixture.
pub fn dumpSchema(alloc: std.mem.Allocator, db: ?*c.sqlite3) ![]u8 {
    var out = common.OutputBuffer{ .alloc = alloc };
    errdefer out.list.deinit(alloc);
    const q =
        \\SELECT type, name, sql FROM sqlite_master
        \\WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'artifacts_fts_%'
        \\ORDER BY type, name;
    ;
    var st: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, q.ptr, @intCast(q.len), &st, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
    defer _ = c.sqlite3_finalize(st);
    while (c.sqlite3_step(st) == c.SQLITE_ROW) {
        try out.print("{s} {s}\n{s}\n;;\n", .{ common.colText(st, 0), common.colText(st, 1), common.colText(st, 2) });
    }
    return out.list.toOwnedSlice(alloc);
}

fn openMemory() !?*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(":memory:", &db) != c.SQLITE_OK) return error.SqliteOpenFailed;
    return db;
}

test "schema v2 reproduces the pinned v2 fixture exactly" {
    const a = std.testing.allocator;
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    try ensureSchema(db);
    try std.testing.expectEqual(version, try userVersion(db));
    const got = try dumpSchema(a, db);
    defer a.free(got);
    try std.testing.expectEqualStrings(@embedFile("testdata/gr0b_schema_v2.txt"), got);
}

test "ensureSchema migrates an unversioned atlas-created database to v2 and is idempotent" {
    const a = std.testing.allocator;
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    // What atlas leaves behind: v1 tables, with rows, at user_version 0.
    try common.execSql(db, V1_BEFORE_CACHE);
    try common.execSql(db, "INSERT INTO sync_meta(key, val_int) VALUES ('last_sync', 42);");
    try std.testing.expectEqual(@as(i64, 0), try userVersion(db));
    try ensureSchema(db);
    try ensureSchema(db);
    try std.testing.expectEqual(version, try userVersion(db));
    const got = try dumpSchema(a, db);
    defer a.free(got);
    try std.testing.expectEqualStrings(@embedFile("testdata/gr0b_schema_v2.txt"), got);
    var st: ?*c.sqlite3_stmt = null;
    const q = "SELECT val_int FROM sync_meta WHERE key = 'last_sync';";
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, q.ptr, @intCast(q.len), &st, null));
    defer _ = c.sqlite3_finalize(st);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(st));
    try std.testing.expectEqual(@as(i64, 42), c.sqlite3_column_int64(st, 0));
}

test "ensureSchema migrates a populated v1 database to v2 preserving pitfalls and dropping dead tables" {
    const a = std.testing.allocator;
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);

    try common.execSql(db, V1_DDL);
    try common.execSql(db, "PRAGMA user_version = 1;");
    const got_v1 = try dumpSchema(a, db);
    defer a.free(got_v1);
    try std.testing.expectEqualStrings(@embedFile("testdata/gr0b_schema_v1.txt"), got_v1);

    try common.execSql(db,
        \\INSERT INTO pitfalls(pitfall_id, title, category, blocking, target_anchor, failure_point, why_not_retry)
        \\VALUES ('SCAR-001', 'Empty slice range panic', 'integrity_open', 1, 'src/gr0b_brief.zig', 'for (1..0)', 'use std.mem.sort');
        \\INSERT INTO projects(slug, name, root_rel_path, target_path, primary_language)
        \\VALUES ('dead', 'Legacy V1 Row', '.', '.', 'zig');
    );

    try ensureSchema(db);
    try std.testing.expectEqual(@as(i64, 2), try userVersion(db));
    try std.testing.expect(!(try hasTable(db, "projects")));
    try std.testing.expect(!(try hasTable(db, "campaigns")));
    try std.testing.expect(!(try hasTable(db, "signals")));
    try std.testing.expect(!(try hasTable(db, "activity_log")));
    try std.testing.expect(try hasTable(db, "active_seats"));

    const got_v2 = try dumpSchema(a, db);
    defer a.free(got_v2);
    try std.testing.expectEqualStrings(@embedFile("testdata/gr0b_schema_v2.txt"), got_v2);

    var st: ?*c.sqlite3_stmt = null;
    const q = "SELECT title, project FROM pitfalls WHERE pitfall_id = 'SCAR-001';";
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, q.ptr, @intCast(q.len), &st, null));
    defer _ = c.sqlite3_finalize(st);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(st));
    try std.testing.expectEqualStrings("Empty slice range panic", common.colText(st, 0));
    try std.testing.expectEqualStrings("", common.colText(st, 1));
}

test "ensureSchema refuses a database newer than this binary" {
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    try common.execSql(db, "PRAGMA user_version = 99;");
    try std.testing.expectError(error.SchemaTooNew, ensureSchema(db));
    try std.testing.expectEqual(@as(i64, 99), try userVersion(db));
}

test "embeddings cache DDL alone is what code.db gets" {
    const a = std.testing.allocator;
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    try ensureEmbeddingsCache(db);
    try ensureEmbeddingsCache(db);
    const got = try dumpSchema(a, db);
    defer a.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "table embeddings_cache\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "artifacts") == null);
    try std.testing.expectEqual(@as(i64, 0), try userVersion(db));
}
