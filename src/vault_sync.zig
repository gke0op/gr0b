//! vault_sync.zig — Git-backed cross-machine vault sync (`gr0b vault init|status|pull|push`)
//! for keeping `~/.gr0b` synchronized across macOS and Linux machines.
//!
//! Tracks portable markdown & config state (`index.md`, `BRIEF.md`, `config.json`, `decisions/`,
//! `integrity/`, `plans/`, `session-logs/{claude,gemini,codex}/`) while ignoring
//! derived machine-local caches (`.atlas/`, `bin/`).

const std = @import("std");
const common = @import("common.zig");
const vault_index = @import("vault_index.zig");
const gr0b_brief = @import("gr0b_brief.zig");
const gr0b_doctor = @import("gr0b_doctor.zig");
const c = common.c;
const OutputBuffer = common.OutputBuffer;

pub const VAULT_GITIGNORE =
    \\# gr0b derived & machine-local state (rebuilt per host via `gr0b sync` / `install.sh`)
    \\.atlas/
    \\bin/
    \\session-logs/*.log
    \\*.tmp*
    \\.DS_Store
    \\
;

pub const AGENT_LOG_DIRS = common.AGENTS;

const vault_help =
    \\Usage: gr0b vault <subcommand> [options]
    \\
    \\Subcommands:
    \\  init [--force]             Initialize git & .gitignore in $GR0B_VAULT for Mac <-> Linux VM sync
    \\  status                     Show git status & remote sync state of $GR0B_VAULT
    \\  pull                       Run `git pull --rebase --autostash` and re-index $GR0B_VAULT
    \\  push [-m|--message "..."]  Verify integrity, stage vault records, commit, and `git push`
    \\
;

pub fn ensureVaultGitignore(alloc: std.mem.Allocator, vault_dir: []const u8, force: bool) !bool {
    try common.ensureDirRecursive(alloc, vault_dir);
    for (AGENT_LOG_DIRS) |ag| {
        try common.ensureDirRecursive(alloc, try std.fmt.allocPrint(alloc, "{s}/session-logs/{s}", .{ vault_dir, ag }));
    }
    const gi_path = try std.fmt.allocPrint(alloc, "{s}/.gitignore", .{vault_dir});
    if (!force and common.fileExists(alloc, gi_path)) return false;
    try common.writeFileAtomic(alloc, gi_path, VAULT_GITIGNORE);
    return true;
}

const CmdResult = struct {
    exit_code: c_int,
    output: []u8,
};

fn runExec(alloc: std.mem.Allocator, argv: []const []const u8) !CmdResult {
    var env_argv = try alloc.alloc([]const u8, argv.len + 1);
    env_argv[0] = "env";
    @memcpy(env_argv[1..], argv);
    var out = OutputBuffer{ .alloc = alloc };
    const code = try common.runArgvCapture(alloc, "/usr/bin/env", env_argv, &out);
    return .{
        .exit_code = code,
        .output = try out.list.toOwnedSlice(alloc),
    };
}

fn hasGitRemote(alloc: std.mem.Allocator, vault_dir: []const u8) bool {
    const res = runExec(alloc, &.{ "git", "-C", vault_dir, "remote" }) catch return false;
    defer alloc.free(res.output);
    if (res.exit_code != 0) return false;
    return std.mem.trim(u8, res.output, " \t\r\n").len > 0;
}

fn formatUtcTimestamp(buf: *[32]u8) []const u8 {
    var now: c.time_t = c.time(null);
    var tm_val: c.tm = .{};
    _ = c.gmtime_r(&now, &tm_val);
    const y: u32 = @intCast(@max(1970, tm_val.tm_year + 1900));
    const m: u32 = @intCast(@max(1, tm_val.tm_mon + 1));
    const d: u32 = @intCast(@max(1, tm_val.tm_mday));
    const hh: u32 = @intCast(@max(0, tm_val.tm_hour));
    const mm: u32 = @intCast(@max(0, tm_val.tm_min));
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{ y, m, d, hh, mm }) catch "sync";
}

pub fn runCli(alloc: std.mem.Allocator, io: std.Io, vault_dir: []const u8, args: []const [:0]const u8) !void {
    if (args.len < 3 or std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h")) {
        try std.Io.File.stdout().writeStreamingAll(io, vault_help);
        return;
    }
    const sub = args[2];

    if (std.mem.eql(u8, sub, "init")) {
        var force = false;
        for (args[3..]) |a| {
            if (std.mem.eql(u8, a, "--force")) {
                force = true;
            } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                try std.Io.File.stdout().writeStreamingAll(io, vault_help);
                return;
            } else {
                const msg = try std.fmt.allocPrint(alloc, "gr0b vault init: unknown flag '{s}'\n", .{a});
                try std.Io.File.stderr().writeStreamingAll(io, msg);
                std.process.exit(2);
            }
        }
        const wrote_gi = try ensureVaultGitignore(alloc, vault_dir, force);
        const git_dir = try std.fmt.allocPrint(alloc, "{s}/.git", .{vault_dir});
        var init_note: []const u8 = "existing git repository";
        if (!common.fileExists(alloc, git_dir)) {
            const r = try runExec(alloc, &.{ "git", "-C", vault_dir, "init", "-b", "main" });
            if (r.exit_code != 0) {
                try std.Io.File.stderr().writeStreamingAll(io, r.output);
                std.process.exit(1);
            }
            init_note = "initialized git repository (branch main)";
        }
        var out = OutputBuffer{ .alloc = alloc };
        try out.print("[gr0b vault] {s} at {s} (.gitignore {s})\n", .{
            init_note,
            vault_dir,
            if (wrote_gi) "written" else "preserved",
        });
        try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
        return;
    }

    if (std.mem.eql(u8, sub, "status")) {
        _ = try ensureVaultGitignore(alloc, vault_dir, false);
        const git_dir = try std.fmt.allocPrint(alloc, "{s}/.git", .{vault_dir});
        if (!common.fileExists(alloc, git_dir)) {
            const msg = try std.fmt.allocPrint(alloc, "[gr0b vault] {s} is not a git repository yet; run `gr0b vault init`\n", .{vault_dir});
            try std.Io.File.stdout().writeStreamingAll(io, msg);
            return;
        }
        const st_res = try runExec(alloc, &.{ "git", "-C", vault_dir, "status", "-sb" });
        try std.Io.File.stdout().writeStreamingAll(io, st_res.output);
        if (!hasGitRemote(alloc, vault_dir)) {
            try std.Io.File.stdout().writeStreamingAll(io, "(no git remote configured; add one via `git -C ~/.gr0b remote add origin <url>`)\n");
        }
        return;
    }

    if (std.mem.eql(u8, sub, "pull")) {
        _ = try ensureVaultGitignore(alloc, vault_dir, false);
        const git_dir = try std.fmt.allocPrint(alloc, "{s}/.git", .{vault_dir});
        if (!common.fileExists(alloc, git_dir)) {
            try std.Io.File.stderr().writeStreamingAll(io, "gr0b vault pull: vault is not a git repository; run `gr0b vault init` first\n");
            std.process.exit(1);
        }
        if (hasGitRemote(alloc, vault_dir)) {
            const pull_res = try runExec(alloc, &.{ "git", "-C", vault_dir, "pull", "--rebase", "--autostash" });
            if (pull_res.exit_code != 0) {
                try std.Io.File.stderr().writeStreamingAll(io, pull_res.output);
                std.process.exit(1);
            }
            if (pull_res.output.len > 0) try std.Io.File.stdout().writeStreamingAll(io, pull_res.output);
        } else {
            try std.Io.File.stdout().writeStreamingAll(io, "[gr0b vault] no git remote configured; skipping network pull and re-indexing local vault\n");
        }
        var out = OutputBuffer{ .alloc = alloc };
        try vault_index.run(alloc, vault_dir, &.{"sync"}, &out);
        _ = gr0b_brief.refreshBriefIfStale(alloc, vault_dir) catch false;
        try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
        return;
    }

    if (std.mem.eql(u8, sub, "push")) {
        var custom_msg: ?[]const u8 = null;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--message")) {
                if (i + 1 >= args.len) {
                    try std.Io.File.stderr().writeStreamingAll(io, "gr0b vault push: --message requires a value\n");
                    std.process.exit(2);
                }
                i += 1;
                custom_msg = args[i];
            } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                try std.Io.File.stdout().writeStreamingAll(io, vault_help);
                return;
            } else {
                const msg = try std.fmt.allocPrint(alloc, "gr0b vault push: unknown flag '{s}'\n", .{a});
                try std.Io.File.stderr().writeStreamingAll(io, msg);
                std.process.exit(2);
            }
        }

        _ = try ensureVaultGitignore(alloc, vault_dir, false);
        const git_dir = try std.fmt.allocPrint(alloc, "{s}/.git", .{vault_dir});
        if (!common.fileExists(alloc, git_dir)) {
            const init_r = try runExec(alloc, &.{ "git", "-C", vault_dir, "init", "-b", "main" });
            if (init_r.exit_code != 0) {
                try std.Io.File.stderr().writeStreamingAll(io, init_r.output);
                std.process.exit(1);
            }
        }

        // Integrity sanity check (warn on untagged open scars before pushing)
        if (gr0b_doctor.collectIntegrity(alloc, vault_dir)) |integ| {
            if (integ.untagged_items > 0) {
                const w = try std.fmt.allocPrint(
                    alloc,
                    "[gr0b vault] warning: {d} open item(s) in integrity/open.md lack a [SCAR-NNN] tag\n",
                    .{integ.untagged_items},
                );
                try std.Io.File.stderr().writeStreamingAll(io, w);
            }
        } else |_| {}

        _ = gr0b_brief.refreshBriefIfStale(alloc, vault_dir) catch false;

        // Stage portable vault paths that exist
        var add_argv: std.ArrayListUnmanaged([]const u8) = .empty;
        try add_argv.appendSlice(alloc, &.{ "git", "-C", vault_dir, "add", ".gitignore" });
        const tracked_candidates = [_][]const u8{
            "index.md",
            "BRIEF.md",
            "config.json",
            "decisions",
            "integrity",
            "plans",
            "session-logs",
        };
        for (tracked_candidates) |rel| {
            const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ vault_dir, rel });
            if (common.fileExists(alloc, p)) try add_argv.append(alloc, rel);
        }
        const add_res = try runExec(alloc, add_argv.items);
        if (add_res.exit_code != 0) {
            try std.Io.File.stderr().writeStreamingAll(io, add_res.output);
            std.process.exit(1);
        }

        const diff_res = try runExec(alloc, &.{ "git", "-C", vault_dir, "diff", "--cached", "--quiet" });
        if (diff_res.exit_code != 0) {
            var ts_buf: [32]u8 = undefined;
            const cmsg = custom_msg orelse try std.fmt.allocPrint(alloc, "vault: sync shared brain ({s})", .{formatUtcTimestamp(&ts_buf)});
            const commit_res = try runExec(alloc, &.{ "git", "-C", vault_dir, "commit", "-m", cmsg });
            if (commit_res.exit_code != 0) {
                try std.Io.File.stderr().writeStreamingAll(io, commit_res.output);
                std.process.exit(1);
            }
            try std.Io.File.stdout().writeStreamingAll(io, commit_res.output);
        } else {
            try std.Io.File.stdout().writeStreamingAll(io, "[gr0b vault] working tree clean; nothing new to commit\n");
        }

        if (hasGitRemote(alloc, vault_dir)) {
            const push_res = try runExec(alloc, &.{ "git", "-C", vault_dir, "push" });
            if (push_res.exit_code != 0) {
                try std.Io.File.stderr().writeStreamingAll(io, push_res.output);
                std.process.exit(1);
            }
            try std.Io.File.stdout().writeStreamingAll(io, "[gr0b vault] pushed to remote\n");
        } else {
            try std.Io.File.stdout().writeStreamingAll(io, "[gr0b vault] committed locally (no git remote configured yet; add one via `git -C ~/.gr0b remote add origin <url>`)\n");
        }
        return;
    }

    const msg = try std.fmt.allocPrint(alloc, "gr0b vault: unknown subcommand '{s}'\n{s}", .{ sub, vault_help });
    try std.Io.File.stderr().writeStreamingAll(io, msg);
    std.process.exit(2);
}

test "ensureVaultGitignore creates .gitignore and agent session-log dirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const vdir = try std.fmt.allocPrint(a, "/tmp/test_gr0b_vault_sync_{d}", .{c.getpid()});
    const wrote = try ensureVaultGitignore(a, vdir, true);
    try std.testing.expect(wrote);

    const gi_path = try std.fmt.allocPrint(a, "{s}/.gitignore", .{vdir});
    const gi = (try common.readFileMax(a, gi_path, 4096)).?;
    try std.testing.expect(std.mem.indexOf(u8, gi, ".atlas/") != null);
    try std.testing.expect(std.mem.indexOf(u8, gi, "bin/") != null);

    const claude_dir = try std.fmt.allocPrint(a, "{s}/session-logs/claude", .{vdir});
    try std.testing.expect(common.fileExists(a, claude_dir));

    // Second call without force preserves existing file
    try std.testing.expect(!(try ensureVaultGitignore(a, vdir, false)));
    _ = runExec(a, &.{ "rm", "-rf", vdir }) catch {};
}
