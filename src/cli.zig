//! One table of gr0b subcommands: their usage, positional arguments and options. The dispatcher
//! (gr0b) and gr0b-code check arguments against it before acting, so `--help` prints usage and
//! exits 0 everywhere, and an unknown option, a missing value or a wrong argument count exits 2
//! with the usage line (docs/TASTE.md, principles 3 and 4).

const std = @import("std");

pub const FlagKind = enum { bool, value, number };

pub const Flag = struct {
    name: []const u8,
    kind: FlagKind = .bool,
};

pub const Command = struct {
    names: []const []const u8,
    usage: []const u8,
    summary: []const u8,
    min_args: usize = 0,
    /// null: any number.
    max_args: ?usize = 0,
    flags: []const Flag = &.{},
    /// A flag that stands in for the positional arguments (locate --issue-file).
    args_flag: ?[]const u8 = null,
};

const repo: Flag = .{ .name = "--repo", .kind = .value };

/// Commands the gr0b dispatcher checks. gr0b decisions, brief and code parse their own
/// arguments and are not listed.
pub const commands = [_]Command{
    .{
        .names = &.{"preflight"},
        .usage = "gr0b preflight [\"<task>\"] [--files a.zig,b.zig] [--agent <name>] [--budget 1600] [--repo <dir>] [--json]",
        .summary = "1-call session start: seat collision check, BRIEF state, top locate symbols, and target guardrails.",
        .min_args = 0,
        .max_args = 1,
        .flags = &.{
            .{ .name = "--files", .kind = .value },
            .{ .name = "--agent", .kind = .value },
            .{ .name = "--seat", .kind = .value },
            .{ .name = "--pid", .kind = .number },
            .{ .name = "--budget", .kind = .number },
            .{ .name = "--json" },
            repo,
        },
    },
    .{
        .names = &.{"close"},
        .usage = "gr0b close [<log_path>] [--worked \"...\"] [--agent <name>] [--project <p>] [--decisions \"...\"] [--files \"...\"] [--shortcuts \"none\"] [--unverified \"none\"] [--checks \"clean\"] [--next \"...\"] [--strict-dr] [--repo <dir>]",
        .summary = "Verify session log (7 headings + Five Checks + anti-sycophancy), seal SHA-256, release seat, and sync BRIEF/vault.",
        .min_args = 0,
        .max_args = 1,
        .flags = &.{
            .{ .name = "--worked", .kind = .value },
            .{ .name = "--agent", .kind = .value },
            .{ .name = "--project", .kind = .value },
            .{ .name = "--seat", .kind = .value },
            .{ .name = "--pid", .kind = .number },
            .{ .name = "--decisions", .kind = .value },
            .{ .name = "--files", .kind = .value },
            .{ .name = "--shortcuts", .kind = .value },
            .{ .name = "--unverified", .kind = .value },
            .{ .name = "--checks", .kind = .value },
            .{ .name = "--next", .kind = .value },
            .{ .name = "--strict-dr" },
            repo,
        },
    },
    .{ .names = &.{"map"}, .usage = "gr0b map", .summary = "Vault counts and recent files (the default with no command)." },
    .{ .names = &.{"search"}, .usage = "gr0b search \"<query>\" [--category <cat>] [--limit N]", .summary = "Full-text BM25 search over the vault, plus pitfall radar.", .min_args = 1, .max_args = 1, .flags = &.{ .{ .name = "--category", .kind = .value }, .{ .name = "--limit", .kind = .number } } },
    .{ .names = &.{"guard"}, .usage = "gr0b guard <file|symbol|concept>", .summary = "Pitfalls, sessions and DRs linked to a target; run before editing.", .min_args = 1, .max_args = 1 },
    .{ .names = &.{"graph"}, .usage = "gr0b graph [traverse <entity_id> | link <subject> <predicate> <object>]", .summary = "List graph entities, walk supersedes / references / modified edges, or add an edge.", .max_args = 4 },
    .{ .names = &.{"sync"}, .usage = "gr0b sync", .summary = "Re-index the vault after writing to it." },
    .{ .names = &.{"sql"}, .usage = "gr0b sql \"<query>\"", .summary = "Run SQL against ~/.gr0b/.atlas/gr0b.db.", .min_args = 1, .max_args = null },
    .{ .names = &.{"core"}, .usage = "gr0b core [--all] [--quiet]", .summary = "This project's state, open scars and recent DRs (--all: every project).", .flags = &.{ .{ .name = "--all" }, .{ .name = "--quiet" } } },
    .{ .names = &.{ "doctor", "status", "health" }, .usage = "gr0b doctor [--json] [--quiet]", .summary = "Health check: index, binaries, wiring, stale claims.", .flags = &.{ .{ .name = "--json" }, .{ .name = "--quiet" }, .{ .name = "-q" } } },
    .{ .names = &.{ "log-verify", "verify-log" }, .usage = "gr0b log-verify <path>", .summary = "Check a session log's sections and Five Checks.", .min_args = 1, .max_args = 1 },
    .{ .names = &.{"index"}, .usage = "gr0b code index [--repo <dir>]", .summary = "Rebuild .atlas/code.db by hand.", .flags = &.{repo} },
    .{ .names = &.{"explain"}, .usage = "gr0b explain <symbol> [--slice] [--repo <dir>]", .summary = "Definition, callers and callees.", .min_args = 1, .max_args = 1, .flags = &.{ .{ .name = "--slice" }, repo } },
    .{ .names = &.{"path"}, .usage = "gr0b path <from> <to> [--max-hops 6] [--repo <dir>]", .summary = "Shortest call/import path.", .min_args = 2, .max_args = 2, .flags = &.{ .{ .name = "--max-hops", .kind = .number }, repo } },
    .{ .names = &.{"gods"}, .usage = "gr0b gods [--top 15] [--repo <dir>]", .summary = "Most-connected symbols and communities.", .flags = &.{ .{ .name = "--top", .kind = .number }, repo } },
    .{ .names = &.{"blast"}, .usage = "gr0b blast <symbol|file> [--depth 3] [--weak] [--repo <dir>]", .summary = "Upstream callers and affected tests.", .min_args = 1, .max_args = 1, .flags = &.{ .{ .name = "--depth", .kind = .number }, .{ .name = "--weak" }, repo } },
    .{ .names = &.{"query"}, .usage = "gr0b code query \"<terms>\" [--repo <dir>]", .summary = "Full-text search over the code index.", .min_args = 1, .max_args = 1, .flags = &.{repo} },
    .{ .names = &.{"locate"}, .usage = "gr0b locate \"<issue text>\" | --issue-file <path> [--top 10] [--code] [--include-tests] [--no-graph] [--repo <dir>]", .summary = "Ranked files and functions for a bug report or traceback.", .min_args = 1, .max_args = 1, .args_flag = "--issue-file", .flags = &.{ .{ .name = "--issue-file", .kind = .value }, .{ .name = "--top", .kind = .number }, .{ .name = "--code" }, .{ .name = "--include-tests" }, .{ .name = "--no-graph" }, repo } },
};

pub fn find(name: []const u8) ?*const Command {
    for (&commands) |*cmd| {
        for (cmd.names) |n| {
            if (std.mem.eql(u8, n, name)) return cmd;
        }
    }
    return null;
}

pub const Verdict = union(enum) {
    ok,
    help,
    /// The message to print above the usage line.
    usage_error: []const u8,
};

pub fn isHelp(a: []const u8) bool {
    return std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h");
}

pub fn hasHelp(args: anytype) bool {
    for (args) |a| {
        if (isHelp(a)) return true;
    }
    return false;
}

/// Matches `--flag <val>` or `--flag=<val>` at `args[idx.*]`, advancing `idx.*` when a separate
/// value token is consumed. Eliminates repetitive 8-line flag-value branches across CLI modules.
pub fn matchOpt(args: anytype, idx: *usize, name: []const u8) ?[]const u8 {
    const a: []const u8 = args[idx.*];
    if (std.mem.eql(u8, a, name)) {
        if (idx.* + 1 < args.len) {
            idx.* += 1;
            return args[idx.*];
        }
        return null;
    }
    if (a.len > name.len + 1 and std.mem.startsWith(u8, a, name) and a[name.len] == '=') {
        return a[name.len + 1 ..];
    }
    return null;
}

fn findFlag(cmd: *const Command, name: []const u8) ?Flag {
    for (cmd.flags) |f| {
        if (std.mem.eql(u8, f.name, name)) return f;
    }
    return null;
}

/// Checks `args` (the words after the subcommand) against `cmd`. `--help` anywhere wins.
pub fn check(alloc: std.mem.Allocator, cmd: *const Command, args: []const [:0]const u8) !Verdict {
    for (args) |a| {
        if (isHelp(a)) return .help;
    }
    const name = cmd.names[0];
    var positional: usize = 0;
    var args_flag_seen = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (a.len < 2 or a[0] != '-') {
            positional += 1;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, a, '=');
        const flag_name = if (eq) |e| a[0..e] else a;
        const flag = findFlag(cmd, flag_name) orelse
            return .{ .usage_error = try std.fmt.allocPrint(alloc, "gr0b {s}: unknown option '{s}'.", .{ name, flag_name }) };
        if (cmd.args_flag) |af| {
            if (std.mem.eql(u8, af, flag.name)) args_flag_seen = true;
        }
        if (flag.kind == .bool) {
            if (eq != null) return .{ .usage_error = try std.fmt.allocPrint(alloc, "gr0b {s}: {s} takes no value.", .{ name, flag.name }) };
            continue;
        }
        var value: []const u8 = undefined;
        if (eq) |e| {
            value = a[e + 1 ..];
        } else {
            if (i + 1 >= args.len) return .{ .usage_error = try std.fmt.allocPrint(alloc, "gr0b {s}: {s} needs a value.", .{ name, flag.name }) };
            i += 1;
            value = args[i];
        }
        if (flag.kind == .number) {
            _ = std.fmt.parseInt(usize, value, 10) catch
                return .{ .usage_error = try std.fmt.allocPrint(alloc, "gr0b {s}: {s} needs a whole number, got '{s}'.", .{ name, flag.name, value }) };
        }
    }
    const min = if (args_flag_seen) 0 else cmd.min_args;
    if (positional < min) {
        return .{ .usage_error = try std.fmt.allocPrint(alloc, "gr0b {s}: missing argument.", .{name}) };
    }
    if (cmd.max_args) |max| {
        if (positional > max) {
            const hint = if (max == 1) " Quote text that has spaces." else "";
            return .{ .usage_error = try std.fmt.allocPrint(alloc, "gr0b {s}: takes at most {d} argument{s}, got {d}.{s}", .{ name, max, if (max == 1) "" else "s", positional, hint }) };
        }
    }
    return .ok;
}

/// Runs `check` and acts on it: on `--help` prints usage to stdout and exits 0; on a usage error
/// prints the message and usage to stderr and exits 2. Returns only when the arguments are fine.
pub fn enforce(alloc: std.mem.Allocator, io: std.Io, cmd: *const Command, args: []const [:0]const u8) !void {
    switch (try check(alloc, cmd, args)) {
        .ok => return,
        .help => {
            const text = try std.fmt.allocPrint(alloc, "Usage: {s}\n\n{s}\n", .{ cmd.usage, cmd.summary });
            try std.Io.File.stdout().writeStreamingAll(io, text);
            std.process.exit(0);
        },
        .usage_error => |msg| {
            const text = try std.fmt.allocPrint(alloc, "{s}\nUsage: {s}\n", .{ msg, cmd.usage });
            try std.Io.File.stderr().writeStreamingAll(io, text);
            std.process.exit(2);
        },
    }
}

fn expectVerdict(expected: std.meta.Tag(Verdict), cmd_name: []const u8, args: []const [:0]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try check(arena.allocator(), find(cmd_name).?, args);
    try std.testing.expectEqual(expected, std.meta.activeTag(v));
}

test "help anywhere wins and never counts as an argument" {
    try expectVerdict(.help, "explain", &.{"--help"});
    try expectVerdict(.help, "explain", &.{ "foo", "-h" });
    try expectVerdict(.help, "guard", &.{"--help"});
    try expectVerdict(.help, "sync", &.{"--help"});
    try expectVerdict(.help, "blast", &.{ "--bogus", "--help" });
}

test "unknown options, missing values and bad numbers are usage errors" {
    try expectVerdict(.usage_error, "explain", &.{ "foo", "--bogus" });
    try expectVerdict(.usage_error, "explain", &.{ "foo", "--repo" });
    try expectVerdict(.usage_error, "gods", &.{ "--top", "x" });
    try expectVerdict(.usage_error, "gods", &.{"--top=x"});
    try expectVerdict(.usage_error, "gods", &.{"--slice"});
    try expectVerdict(.usage_error, "doctor", &.{"--bogus"});
    try expectVerdict(.usage_error, "explain", &.{ "foo", "--slice=1" });
}

test "argument counts" {
    try expectVerdict(.usage_error, "explain", &.{});
    try expectVerdict(.usage_error, "guard", &.{});
    try expectVerdict(.usage_error, "path", &.{"a"});
    try expectVerdict(.usage_error, "search", &.{ "two", "words" });
    try expectVerdict(.usage_error, "map", &.{"extra"});
    try expectVerdict(.ok, "path", &.{ "a", "b", "--max-hops=4" });
    try expectVerdict(.ok, "explain", &.{ "--repo", "/tmp", "foo", "--slice" });
    try expectVerdict(.ok, "sql", &.{ "SELECT", "1" });
    try expectVerdict(.ok, "graph", &.{ "traverse", "DR-193" });
    try expectVerdict(.ok, "gods", &.{});
}

test "locate takes text or --issue-file" {
    try expectVerdict(.usage_error, "locate", &.{});
    try expectVerdict(.ok, "locate", &.{"KeyError in parser"});
    try expectVerdict(.ok, "locate", &.{ "--issue-file", "issue.txt", "--top", "10", "--code" });
}

test "aliases resolve to one command" {
    try std.testing.expectEqual(find("doctor").?, find("health").?);
    try std.testing.expect(find("decisions") == null);
    try std.testing.expect(find("log") == null);
}

test "preflight and close flag grammar" {
    try expectVerdict(.ok, "preflight", &.{});
    try expectVerdict(.ok, "preflight", &.{ "fix sort bug", "--files", "src/gr0b_brief.zig", "--agent", "claude", "--budget", "1600", "--json" });
    try expectVerdict(.usage_error, "preflight", &.{ "one", "two" });
    try expectVerdict(.usage_error, "preflight", &.{ "--budget", "abc" });
    try expectVerdict(.help, "preflight", &.{"--help"});

    try expectVerdict(.ok, "close", &.{"session.md"});
    try expectVerdict(.ok, "close", &.{ "--worked", "shipped wave 1", "--agent=gemini", "--checks", "clean", "--strict-dr" });
    try expectVerdict(.usage_error, "close", &.{ "a.md", "b.md" });
    try expectVerdict(.usage_error, "close", &.{"--bogus"});
    try expectVerdict(.help, "close", &.{"-h"});
}
