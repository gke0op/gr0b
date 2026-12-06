//! config.zig — Externalized `~/.gr0b/config.json` loader and `gr0b config` CLI
//! (`init [--discover] [--force]`, `show`, `path`).
//!
//! Keeps `src/` 100% free of hardcoded personal paths, usernames, or project names.
//! When `~/.gr0b/config.json` is absent (fresh install), safe defaults apply.

const std = @import("std");
const common = @import("common.zig");
const c = common.c;
const cStr = common.cStr;
const OutputBuffer = common.OutputBuffer;

pub const DEFAULT_CONTAINERS = [_][]const u8{
    "Desktop",
    "Developer",
    "Documents",
    "Projects",
    "Code",
    "Repos",
    "worktrees",
};

pub const DEFAULT_HOUSEKEEPING_DIRS = [_][]const u8{
    "archives",
    "captures",
    "views",
    "node_modules",
    "outputs",
};

pub const ProjectAlias = struct {
    prefix: []const u8,
    project: []const u8,
};

pub const KeywordRule = struct {
    project: []const u8,
    terms: []const []const u8,
};

pub const Gr0bConfig = struct {
    containers: []const []const u8 = &DEFAULT_CONTAINERS,
    known_projects: []const []const u8 = &.{},
    project_aliases: []const ProjectAlias = &.{},
    project_keywords: []const KeywordRule = &.{},
    housekeeping_dirs: []const []const u8 = &DEFAULT_HOUSEKEEPING_DIRS,
    junk_phrases: []const []const u8 = &.{},
    path_strips: []const []const u8 = &.{},

    pub fn isKnownProject(self: *const Gr0bConfig, cand: []const u8) ?[]const u8 {
        if (std.ascii.eqlIgnoreCase(cand, "gr0b")) return "gr0b";
        for (self.known_projects) |kp| {
            if (std.ascii.eqlIgnoreCase(cand, kp)) return kp;
        }
        for (self.project_aliases) |al| {
            if (std.ascii.eqlIgnoreCase(cand, al.project)) return al.project;
        }
        for (self.project_keywords) |kr| {
            if (std.ascii.eqlIgnoreCase(cand, kr.project)) return kr.project;
        }
        return null;
    }
};

var g_cache_arena: ?std.heap.ArenaAllocator = null;
var g_cached_cfg: Gr0bConfig = .{};
var g_cached_path: [1024]u8 = undefined;
var g_cached_path_len: usize = 0;
var g_cached_mtime: i64 = -2;

pub fn resetCache() void {
    if (g_cache_arena) |*ar| {
        ar.deinit();
        g_cache_arena = null;
    }
    g_cached_cfg = .{};
    g_cached_path_len = 0;
    g_cached_mtime = -2;
}

pub fn resolveConfigPath(alloc: std.mem.Allocator, vault_dir_opt: ?[]const u8) ![]const u8 {
    if (c.getenv("GR0B_CONFIG")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return try alloc.dupe(u8, s);
    }
    if (vault_dir_opt) |vd| if (vd.len > 0) return std.fmt.allocPrint(alloc, "{s}/config.json", .{vd});
    const vd = try common.resolveVaultDir(alloc, null);
    defer alloc.free(vd);
    return std.fmt.allocPrint(alloc, "{s}/config.json", .{vd});
}

pub fn expandHomePath(alloc: std.mem.Allocator, home: []const u8, raw_path: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, raw_path, "~/")) {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ std.mem.trimEnd(u8, home, "/"), raw_path[2..] });
    }
    if (std.mem.eql(u8, raw_path, "~")) {
        return alloc.dupe(u8, std.mem.trimEnd(u8, home, "/"));
    }
    return alloc.dupe(u8, raw_path);
}

fn parseStrArray(alloc: std.mem.Allocator, val: std.json.Value) ![]const []const u8 {
    if (val != .array) return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (val.array.items) |it| {
        if (it == .string) {
            const trimmed = std.mem.trim(u8, it.string, " \t\r\n");
            if (trimmed.len > 0) try out.append(alloc, try alloc.dupe(u8, trimmed));
        }
    }
    return out.toOwnedSlice(alloc);
}

fn addUniqueStr(alloc: std.mem.Allocator, list: *std.ArrayListUnmanaged([]const u8), val: []const u8) !void {
    if (val.len == 0) return;
    for (list.items) |ex| {
        if (std.ascii.eqlIgnoreCase(ex, val)) return;
    }
    try list.append(alloc, try alloc.dupe(u8, val));
}

pub fn parseConfigJson(alloc: std.mem.Allocator, json_bytes: []const u8) !Gr0bConfig {
    var cfg = Gr0bConfig{};
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{}) catch return cfg;
    defer parsed.deinit();
    if (parsed.value != .object) return cfg;
    const obj = parsed.value.object;

    if (obj.get("containers")) |v| {
        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        for (DEFAULT_CONTAINERS) |dc| try addUniqueStr(alloc, &list, dc);
        if (v == .array) {
            for (v.array.items) |it| {
                if (it == .string) try addUniqueStr(alloc, &list, std.mem.trim(u8, it.string, " \t\r\n"));
            }
        }
        cfg.containers = try list.toOwnedSlice(alloc);
    }

    var known_list: std.ArrayListUnmanaged([]const u8) = .empty;
    if (obj.get("known_projects")) |v| {
        if (v == .array) {
            for (v.array.items) |it| {
                if (it == .string) try addUniqueStr(alloc, &known_list, std.mem.trim(u8, it.string, " \t\r\n"));
            }
        }
    }

    if (obj.get("project_aliases")) |v| {
        var aliases: std.ArrayListUnmanaged(ProjectAlias) = .empty;
        if (v == .object) {
            var it = v.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* == .string) {
                    const pref = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
                    const proj = std.mem.trim(u8, kv.value_ptr.string, " \t\r\n");
                    if (pref.len > 0 and proj.len > 0) {
                        try aliases.append(alloc, .{
                            .prefix = try alloc.dupe(u8, pref),
                            .project = try alloc.dupe(u8, proj),
                        });
                        try addUniqueStr(alloc, &known_list, proj);
                    }
                }
            }
        } else if (v == .array) {
            for (v.array.items) |item| {
                if (item != .object) continue;
                const p = if (item.object.get("prefix")) |pv| (if (pv == .string) pv.string else "") else "";
                const j = if (item.object.get("project")) |jv| (if (jv == .string) jv.string else "") else "";
                if (p.len > 0 and j.len > 0) {
                    try aliases.append(alloc, .{
                        .prefix = try alloc.dupe(u8, p),
                        .project = try alloc.dupe(u8, j),
                    });
                    try addUniqueStr(alloc, &known_list, j);
                }
            }
        }
        // Sort longest prefix first so specific nested paths win over shorter parent prefixes.
        if (aliases.items.len > 1) {
            std.mem.sort(ProjectAlias, aliases.items, {}, struct {
                fn less(_: void, a: ProjectAlias, b: ProjectAlias) bool {
                    if (a.prefix.len != b.prefix.len) return a.prefix.len > b.prefix.len;
                    return std.mem.order(u8, a.prefix, b.prefix) == .lt;
                }
            }.less);
        }
        cfg.project_aliases = try aliases.toOwnedSlice(alloc);
    }

    if (obj.get("project_keywords")) |v| {
        var kw_rules: std.ArrayListUnmanaged(KeywordRule) = .empty;
        if (v == .object) {
            var it = v.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* == .array) {
                    const proj = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
                    const terms = try parseStrArray(alloc, kv.value_ptr.*);
                    if (proj.len > 0 and terms.len > 0) {
                        try kw_rules.append(alloc, .{
                            .project = try alloc.dupe(u8, proj),
                            .terms = terms,
                        });
                        try addUniqueStr(alloc, &known_list, proj);
                    }
                }
            }
        }
        cfg.project_keywords = try kw_rules.toOwnedSlice(alloc);
    }
    cfg.known_projects = try known_list.toOwnedSlice(alloc);

    if (obj.get("housekeeping_dirs")) |v| {
        var hk: std.ArrayListUnmanaged([]const u8) = .empty;
        for (DEFAULT_HOUSEKEEPING_DIRS) |d| try addUniqueStr(alloc, &hk, d);
        if (v == .array) {
            for (v.array.items) |it| {
                if (it == .string) try addUniqueStr(alloc, &hk, std.mem.trim(u8, it.string, " \t\r\n"));
            }
        }
        cfg.housekeeping_dirs = try hk.toOwnedSlice(alloc);
    }

    if (obj.get("junk_phrases")) |v| {
        cfg.junk_phrases = try parseStrArray(alloc, v);
    }
    if (obj.get("path_strips")) |v| {
        cfg.path_strips = try parseStrArray(alloc, v);
    }

    return cfg;
}

/// Cached process-wide config loader keyed by resolved `config.json` path and file `mtime`.
pub fn load(vault_dir_opt: ?[]const u8) *const Gr0bConfig {
    var tmp_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer tmp_arena.deinit();
    const ta = tmp_arena.allocator();

    const cfg_path = resolveConfigPath(ta, vault_dir_opt) catch return &g_cached_cfg;
    const path_z = cStr(ta, cfg_path) catch return &g_cached_cfg;
    var st: c.struct_stat = undefined;
    const exists = (c.stat(path_z.ptr, &st) == 0);
    const mtime: i64 = if (exists) @intCast(st.st_mtimespec.tv_sec) else -1;

    if (cfg_path.len == g_cached_path_len and
        std.mem.eql(u8, g_cached_path[0..g_cached_path_len], cfg_path) and
        g_cached_mtime == mtime)
    {
        return &g_cached_cfg;
    }

    resetCache();
    var ar = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const pa = ar.allocator();

    if (exists) {
        if (common.readFileMax(pa, cfg_path, 2 * 1024 * 1024) catch null) |raw| {
            g_cached_cfg = parseConfigJson(pa, raw) catch Gr0bConfig{};
        } else {
            g_cached_cfg = .{};
        }
    } else {
        g_cached_cfg = .{};
    }

    if (cfg_path.len <= g_cached_path.len) {
        @memcpy(g_cached_path[0..cfg_path.len], cfg_path);
        g_cached_path_len = cfg_path.len;
        g_cached_mtime = mtime;
    }
    g_cache_arena = ar;
    return &g_cached_cfg;
}

fn writeJsonStrArray(out: *OutputBuffer, key: []const u8, items: []const []const u8, suffix: []const u8) !void {
    try out.print("{s}[", .{key});
    for (items, 0..) |it, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeJsonStr(it);
    }
    try out.print("]{s}", .{suffix});
}

pub fn serializeConfigJson(alloc: std.mem.Allocator, cfg: *const Gr0bConfig, out: *OutputBuffer) !void {
    _ = alloc;
    try out.writeAll("{\n");
    try writeJsonStrArray(out, "  \"containers\": ", cfg.containers, ",\n");
    try writeJsonStrArray(out, "  \"known_projects\": ", cfg.known_projects, ",\n");

    try out.writeAll("  \"project_aliases\": {");
    for (cfg.project_aliases, 0..) |al, i| {
        if (i > 0) try out.writeByte(',');
        try out.writeAll("\n    ");
        try out.writeJsonStr(al.prefix);
        try out.writeAll(": ");
        try out.writeJsonStr(al.project);
    }
    if (cfg.project_aliases.len > 0) try out.writeAll("\n  ");
    try out.writeAll("},\n");

    try out.writeAll("  \"project_keywords\": {");
    for (cfg.project_keywords, 0..) |kr, i| {
        if (i > 0) try out.writeByte(',');
        try out.writeAll("\n    ");
        try out.writeJsonStr(kr.project);
        try writeJsonStrArray(out, ": ", kr.terms, "");
    }
    if (cfg.project_keywords.len > 0) try out.writeAll("\n  ");
    try out.writeAll("},\n");

    try writeJsonStrArray(out, "  \"housekeeping_dirs\": ", cfg.housekeeping_dirs, ",\n");
    try writeJsonStrArray(out, "  \"junk_phrases\": ", cfg.junk_phrases, ",\n");
    try writeJsonStrArray(out, "  \"path_strips\": ", cfg.path_strips, "\n}\n");
}

pub fn discoverHostConfig(alloc: std.mem.Allocator, home: []const u8, vault_dir: []const u8) !Gr0bConfig {
    var containers: std.ArrayListUnmanaged([]const u8) = .empty;
    for (DEFAULT_CONTAINERS) |dc| try addUniqueStr(alloc, &containers, dc);
    var known: std.ArrayListUnmanaged([]const u8) = .empty;
    var aliases: std.ArrayListUnmanaged(ProjectAlias) = .empty;
    var strips: std.ArrayListUnmanaged([]const u8) = .empty;

    const desktop = try std.fmt.allocPrint(alloc, "{s}/Desktop", .{home});
    try addUniqueStr(alloc, &strips, try std.fmt.allocPrint(alloc, "{s}/Desktop/", .{home}));

    if (common.DirIter.open(alloc, desktop)) |*d_it_val| {
        var d_it = d_it_val.*;
        defer d_it.close();
        while (d_it.next()) |name| {
            if (name[0] == '.') continue;
            const sub = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ desktop, name });
            if (common.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/.git", .{sub}))) {
                try addUniqueStr(alloc, &known, name);
                continue;
            }
            var s_it = common.DirIter.open(alloc, sub) orelse continue;
            defer s_it.close();
            var child_repos: usize = 0;
            while (s_it.next()) |cname| {
                if (cname[0] == '.') continue;
                const cpath = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ sub, cname });
                if (common.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/.git", .{cpath}))) {
                    child_repos += 1;
                    try addUniqueStr(alloc, &known, cname);
                } else if (common.DirIter.open(alloc, cpath)) |*g_it_val| {
                    var g_it = g_it_val.*;
                    defer g_it.close();
                    var g_repos: usize = 0;
                    while (g_it.next()) |gname| {
                        if (gname[0] != '.' and common.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/{s}/.git", .{ cpath, gname }))) {
                            g_repos += 1;
                            try addUniqueStr(alloc, &known, gname);
                        }
                    }
                    if (g_repos > 0) {
                        child_repos += g_repos;
                        try addUniqueStr(alloc, &containers, cname);
                    }
                }
            }
            if (child_repos > 0) {
                try addUniqueStr(alloc, &containers, name);
                try addUniqueStr(alloc, &strips, try std.fmt.allocPrint(alloc, "{s}/Desktop/{s}/", .{ home, name }));
            }
        }
    }

    // 2. Harvest `known_projects` & `(path/alias)` mappings from `integrity/open.md` and `BRIEF.md`
    const open_p = try std.fmt.allocPrint(alloc, "{s}/integrity/open.md", .{vault_dir});
    if (common.readFileMax(alloc, open_p, 1 << 20) catch null) |open_txt| {
        var lit = std.mem.splitScalar(u8, open_txt, '\n');
        while (lit.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (!std.mem.startsWith(u8, line, "## ")) continue;
            const hdr = std.mem.trim(u8, line[3..], " \t");
            const sep = std.mem.indexOf(u8, hdr, " — ") orelse std.mem.indexOfScalar(u8, hdr, '(') orelse hdr.len;
            const lead = std.mem.trim(u8, hdr[0..sep], " \t`");
            if (std.mem.indexOfScalar(u8, hdr, '(')) |lp| {
                if (std.mem.indexOfScalarPos(u8, hdr, lp + 1, ')')) |rp| {
                    const inner = std.mem.trim(u8, hdr[lp + 1 .. rp], " \t");
                    if (std.mem.indexOfScalar(u8, inner, '/') != null and lead.len > 0 and lead.len <= 40) {
                        const base_repo = std.fs.path.basename(inner);
                        try addUniqueStr(alloc, &known, base_repo);
                        try aliases.append(alloc, .{
                            .prefix = try alloc.dupe(u8, inner),
                            .project = try alloc.dupe(u8, base_repo),
                        });
                    }
                }
            } else if (lead.len >= 2 and lead.len <= 36 and std.mem.indexOfScalar(u8, lead, ' ') == null) {
                try addUniqueStr(alloc, &known, lead);
            }
        }
    }

    const brief_p = try std.fmt.allocPrint(alloc, "{s}/BRIEF.md", .{vault_dir});
    if (common.readFileMax(alloc, brief_p, 512 * 1024) catch null) |b_txt| {
        var lit = std.mem.splitScalar(u8, b_txt, '\n');
        while (lit.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "### ")) {
                const p = std.mem.trim(u8, line[4..], " \t");
                if (p.len >= 2 and p.len <= 48 and !std.mem.startsWith(u8, p, "housekeeping")) {
                    try addUniqueStr(alloc, &known, p);
                }
            }
        }
    }

    const dec_dir = try std.fmt.allocPrint(alloc, "{s}/decisions", .{vault_dir});
    if (common.DirIter.open(alloc, dec_dir)) |*d_it_val| {
        var d_it = d_it_val.*;
        defer d_it.close();
        while (d_it.next()) |name| {
            if (!std.mem.startsWith(u8, name, "DR-") or !std.mem.endsWith(u8, name, ".md")) continue;
            const head = (common.readFileMax(alloc, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dec_dir, name }), 1024) catch null) orelse continue;
            var pit = std.mem.splitScalar(u8, common.frontmatterField(head, "project"), ',');
            while (pit.next()) |raw_p| {
                const p = std.mem.trim(u8, raw_p, " \t");
                if (p.len >= 2 and !std.ascii.eqlIgnoreCase(p, "all") and !std.ascii.eqlIgnoreCase(p, "unfiled")) try addUniqueStr(alloc, &known, p);
            }
        }
    }

    return .{
        .containers = try containers.toOwnedSlice(alloc),
        .known_projects = try known.toOwnedSlice(alloc),
        .project_aliases = try aliases.toOwnedSlice(alloc),
        .path_strips = try strips.toOwnedSlice(alloc),
    };
}

const config_help =
    \\Usage: gr0b config <subcommand> [options]
    \\
    \\Subcommands:
    \\  init [--discover] [--force]   Write ~/.gr0b/config.json (clean defaults, or discover host repos)
    \\  show                          Print active resolved configuration as JSON
    \\  path                          Print resolved path to config.json
    \\
;

pub fn runCli(alloc: std.mem.Allocator, io: std.Io, vault_dir: []const u8, args: []const [:0]const u8) !void {
    if (args.len < 3 or std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h")) {
        try std.Io.File.stdout().writeStreamingAll(io, config_help);
        return;
    }
    const sub = args[2];
    const cfg_path = try resolveConfigPath(alloc, vault_dir);

    if (std.mem.eql(u8, sub, "path")) {
        const line = try std.fmt.allocPrint(alloc, "{s}\n", .{cfg_path});
        try std.Io.File.stdout().writeStreamingAll(io, line);
        return;
    }

    if (std.mem.eql(u8, sub, "show")) {
        const cfg = load(vault_dir);
        var out = OutputBuffer{ .alloc = alloc };
        try serializeConfigJson(alloc, cfg, &out);
        try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
        return;
    }

    if (std.mem.eql(u8, sub, "init")) {
        var discover = false;
        var force = false;
        for (args[3..]) |a| {
            if (std.mem.eql(u8, a, "--discover") or std.mem.eql(u8, a, "--export-legacy")) {
                discover = true;
            } else if (std.mem.eql(u8, a, "--force")) {
                force = true;
            } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                try std.Io.File.stdout().writeStreamingAll(io, config_help);
                return;
            } else {
                const msg = try std.fmt.allocPrint(alloc, "gr0b config init: unknown flag '{s}'\n", .{a});
                try std.Io.File.stderr().writeStreamingAll(io, msg);
                std.process.exit(2);
            }
        }

        if (common.fileExists(alloc, cfg_path) and !force) {
            const msg = try std.fmt.allocPrint(alloc, "[gr0b config] {s} already exists (pass --force to overwrite)\n", .{cfg_path});
            try std.Io.File.stdout().writeStreamingAll(io, msg);
            return;
        }

        const home = try common.getEnvHome(alloc);
        const cfg = if (discover)
            try discoverHostConfig(alloc, home, vault_dir)
        else
            Gr0bConfig{};

        var out = OutputBuffer{ .alloc = alloc };
        try serializeConfigJson(alloc, &cfg, &out);
        if (std.fs.path.dirname(cfg_path)) |parent| {
            try common.ensureDirRecursive(alloc, parent);
        }
        try common.writeFileAtomic(alloc, cfg_path, out.list.items);
        resetCache();

        const done = try std.fmt.allocPrint(
            alloc,
            "[gr0b config] wrote {s} ({s})\n",
            .{ cfg_path, if (discover) "host-discovered profile" else "clean defaults" },
        );
        try std.Io.File.stdout().writeStreamingAll(io, done);
        return;
    }

    const msg = try std.fmt.allocPrint(alloc, "gr0b config: unknown subcommand '{s}'\n{s}", .{ sub, config_help });
    try std.Io.File.stderr().writeStreamingAll(io, msg);
    std.process.exit(2);
}

test "parseConfigJson parses aliases and keywords" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sample =
        \\{
        \\  "containers": ["Workspace"],
        \\  "project_aliases": { "org/core-engine": "core-engine" },
        \\  "project_keywords": { "core-engine": ["simd-kernel", "arena-pool"] }
        \\}
    ;
    const cfg = try parseConfigJson(a, sample);
    try std.testing.expectEqualStrings("core-engine", cfg.isKnownProject("CORE-ENGINE").?);
}
