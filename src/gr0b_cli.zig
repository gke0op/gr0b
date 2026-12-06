//! gr0b — unified single-binary CLI. Runs all vault, brief, decision, doctor, and code-graph
//! subcommands in-process with zero execv overhead. Supports argv[0] basename dispatch so
//! compatibility symlinks (gr0b-brief, gr0b-decisions, gr0b-doctor, gr0b-code -> gr0b) keep
//! existing scripts, LaunchAgents, and eval runners working identically.

const std = @import("std");
const cli = @import("cli.zig");
const common = @import("common.zig");
const getEnvHome = common.getEnvHome;
const config = @import("config.zig");
const epistemic = @import("epistemic.zig");
const schema = @import("schema.zig");
const vault_index = @import("vault_index.zig");
const vault_sync = @import("vault_sync.zig");
const gr0b_brief = @import("gr0b_brief.zig");
const gr0b_decisions = @import("gr0b_decisions.zig");
const gr0b_doctor = @import("gr0b_doctor.zig");
const gr0b_code = @import("gr0b_code.zig");
const session_loop = @import("session_loop.zig");

pub const BinaryAlias = enum {
    gr0b,
    decisions,
    brief,
    doctor,
    code,
};

pub fn resolveArgv0Alias(argv0: []const u8) BinaryAlias {
    const base = std.fs.path.basename(argv0);
    if (std.mem.eql(u8, base, "gr0b-decisions")) return .decisions;
    if (std.mem.eql(u8, base, "gr0b-brief")) return .brief;
    if (std.mem.eql(u8, base, "gr0b-doctor")) return .doctor;
    if (std.mem.eql(u8, base, "gr0b-code")) return .code;
    return .gr0b;
}

pub const SubcommandTarget = struct {
    bin_name: []const u8,
    pass_sub_as_arg: bool,
    custom_flag: ?[]const u8 = null,
};

pub fn resolveSubcommandBinary(sub: []const u8) SubcommandTarget {
    if (std.mem.eql(u8, sub, "decisions") or std.mem.eql(u8, sub, "decide") or std.mem.eql(u8, sub, "dr")) {
        return .{ .bin_name = "gr0b-decisions", .pass_sub_as_arg = false };
    }
    if (std.mem.eql(u8, sub, "core")) {
        return .{ .bin_name = "gr0b-brief", .pass_sub_as_arg = false, .custom_flag = "--core" };
    }
    if (std.mem.eql(u8, sub, "brief")) {
        return .{ .bin_name = "gr0b-brief", .pass_sub_as_arg = false };
    }
    if (std.mem.eql(u8, sub, "log-verify") or std.mem.eql(u8, sub, "verify-log")) {
        return .{ .bin_name = "gr0b-doctor", .pass_sub_as_arg = false, .custom_flag = "--verify-log" };
    }
    if (std.mem.eql(u8, sub, "doctor") or std.mem.eql(u8, sub, "status") or std.mem.eql(u8, sub, "health")) {
        return .{ .bin_name = "gr0b-doctor", .pass_sub_as_arg = false };
    }
    if (std.mem.eql(u8, sub, "code")) {
        return .{ .bin_name = "gr0b-code", .pass_sub_as_arg = false };
    }
    if (std.mem.eql(u8, sub, "explain") or std.mem.eql(u8, sub, "path") or std.mem.eql(u8, sub, "gods") or std.mem.eql(u8, sub, "blast") or std.mem.eql(u8, sub, "locate")) {
        return .{ .bin_name = "gr0b-code", .pass_sub_as_arg = true };
    }
    // Everything else is a vault verb run in-process by vault_index, or unknown.
    return .{ .bin_name = "", .pass_sub_as_arg = true };
}

const help_text =
    \\gr0b — shared memory and code graph for AI coding agents
    \\
    \\2-Call Agent Loop:
    \\  gr0b preflight ["<task>"] [--files a.zig,b.zig] [--agent <name>] [--budget 1600] [--json]
    \\                                     Seat check, BRIEF state, top locate hits, and target guardrails
    \\  gr0b log init [--agent <name>]     Scaffold a 7-heading session log pre-filled from git
    \\  gr0b close [<path>] | --worked "..." [--agent <name>] [--decisions "..."] [--checks "clean"]
    \\                                     Verify log, seal SHA-256, release seat, and sync BRIEF/vault
    \\
    \\Brain (~/.gr0b):
    \\  gr0b core [--all]                  This project's state, open scars and recent DRs (--all: every project)
    \\  gr0b search "<query>" [--category <cat>] [--limit N]
    \\                                     Full-text BM25 search over the vault, plus pitfall radar
    \\  gr0b guard <file|symbol|concept>   Pitfalls, sessions and DRs linked to a target; run before editing
    \\  gr0b decisions list|show|search|new|supersede
    \\  gr0b graph traverse <entity_id>    Walk supersedes / references / modified edges
    \\  gr0b map                           Vault counts and recent files (the default with no command)
    \\  gr0b sync                          Re-index the vault after writing to it
    \\
    \\Code (current directory, or --repo <dir>; auto-indexes on first use):
    \\  gr0b locate "<issue text>"         Ranked files and functions for a bug report or traceback
    \\  gr0b explain <symbol> [--slice]    Definition, callers and callees
    \\  gr0b path <from> <to>              Shortest call/import path
    \\  gr0b blast <symbol|file>           Upstream callers and affected tests
    \\  gr0b gods [--top N]                Most-connected symbols and communities
    \\  gr0b code index                    Rebuild .atlas/code.db by hand
    \\
    \\Config & Cross-Host Vault:
    \\  gr0b config init [--discover] | show | path
    \\  gr0b vault init | status | pull | push
    \\
    \\Upkeep:
    \\  gr0b doctor [--json] [--quiet]     Health check: index, seats, binaries, wiring, stale claims
    \\  gr0b log-verify <path>             Check a session log's sections and Five Checks
    \\  gr0b brief                         Rewrite ~/.gr0b/BRIEF.md
    \\  gr0b --version                     Version and the commit it was built from
    \\
;

/// Vault verbs run in-process by vault_index (`search` runs in epistemic).
fn isVaultVerb(sub: []const u8) bool {
    const verbs = [_][]const u8{ "map", "search", "graph", "sync", "sql", "guard" };
    for (verbs) |v| {
        if (std.mem.eql(u8, sub, v)) return true;
    }
    return false;
}

/// Session loop verbs run in-process by session_loop.zig.
fn isSessionVerb(sub: []const u8) bool {
    return std.mem.eql(u8, sub, "preflight") or std.mem.eql(u8, sub, "log") or std.mem.eql(u8, sub, "close");
}

/// map, sync, graph, guard and sql over ~/.gr0b, in this process. guard adds the semantic
/// pitfall pass.
fn runVaultVerb(alloc: std.mem.Allocator, io: std.Io, vault: []const u8, sub: []const u8, args: []const [:0]const u8) !void {
    var vargs: std.ArrayList([]const u8) = .empty;
    try vargs.append(alloc, sub);
    if (args.len > 2) {
        for (args[2..], 2..) |a, ai| {
            // Accept bare 'DR-193' and session stems without a prefix.
            const is_entity = std.mem.eql(u8, sub, "graph") and ai == 3 and std.mem.eql(u8, args[2], "traverse");
            try vargs.append(alloc, if (is_entity) try common.normalizeEntityId(alloc, a) else a);
        }
    }
    var out = common.OutputBuffer{ .alloc = alloc };
    vault_index.run(alloc, vault, vargs.items, &out) catch |err| {
        try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
        const msg = try std.fmt.allocPrint(alloc, "gr0b {s}: {s}\n", .{ sub, @errorName(err) });
        try std.Io.File.stderr().writeStreamingAll(io, msg);
        std.process.exit(1);
    };
    if (out.list.items.len > 0) {
        try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);

    if (args.len >= 1) {
        switch (resolveArgv0Alias(args[0])) {
            .decisions => return gr0b_decisions.runWithArgs(alloc, io, args),
            .brief => return gr0b_brief.runWithArgs(alloc, io, args),
            .doctor => return gr0b_doctor.runWithArgs(alloc, io, args),
            .code => return gr0b_code.runWithArgs(alloc, io, args),
            .gr0b => {},
        }
    }

    if (args.len >= 2 and (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "version"))) {
        const v = try std.fmt.allocPrint(alloc, "gr0b {s} ({s})\n", .{ common.version, common.git_sha });
        try std.Io.File.stdout().writeStreamingAll(io, v);
        return;
    }
    if (args.len >= 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "help"))) {
        try std.Io.File.stdout().writeStreamingAll(io, help_text);
        return;
    }

    const home = try getEnvHome(alloc);
    const vault = try common.resolveVaultDir(alloc, home);
    const sub = if (args.len >= 2) args[1] else "map";
    if (std.mem.eql(u8, sub, "config")) {
        return config.runCli(alloc, io, vault, args);
    }
    if (std.mem.eql(u8, sub, "vault")) {
        return vault_sync.runCli(alloc, io, vault, args);
    }
    const target = resolveSubcommandBinary(sub);

    if (target.bin_name.len == 0 and !isVaultVerb(sub) and !isSessionVerb(sub)) {
        const msg = try std.fmt.allocPrint(alloc, "gr0b: unknown command '{s}'. Run `gr0b --help`.\n", .{sub});
        try std.Io.File.stderr().writeStreamingAll(io, msg);
        std.process.exit(2);
    }
    // decisions, brief, doctor, code, and log check their own arguments where cli.find returns null.
    if (cli.find(sub)) |cmd| {
        try cli.enforce(alloc, io, cmd, if (args.len > 2) args[2..] else &.{});
    }
    if (isSessionVerb(sub)) {
        const tail = if (args.len > 2) args[2..] else &.{};
        if (std.mem.eql(u8, sub, "preflight")) {
            return session_loop.runPreflightCli(alloc, io, vault, home, tail);
        } else if (std.mem.eql(u8, sub, "log")) {
            return session_loop.runLogCli(alloc, io, vault, home, tail);
        } else {
            return session_loop.runCloseCli(alloc, io, vault, home, tail);
        }
    }

    if (std.mem.eql(u8, sub, "search") and args.len >= 3) {
        const db_path = try std.fmt.allocPrint(alloc, "{s}/.atlas/gr0b.db", .{vault});
        var cat: []const u8 = "all";
        var q_text: []const u8 = "";
        var limit: usize = 10;
        var idx: usize = 2;
        while (idx < args.len) : (idx += 1) {
            if (cli.matchOpt(args, &idx, "--category")) |v| {
                cat = v;
            } else if (cli.matchOpt(args, &idx, "--limit")) |v| {
                limit = std.fmt.parseInt(usize, v, 10) catch 10;
            } else if (!std.mem.startsWith(u8, args[idx], "-")) {
                q_text = args[idx];
            }
        }
        var out = common.OutputBuffer{ .alloc = alloc };
        try epistemic.renderEpistemicVaultSearch(alloc, db_path, q_text, cat, limit, &out);
        if (out.list.items.len > 0) {
            try std.Io.File.stdout().writeStreamingAll(io, out.list.items);
        }
        return;
    }

    if (target.bin_name.len == 0) {
        return runVaultVerb(alloc, io, vault, sub, args);
    }

    // Build synthetic in-process argv slice matching the sub-tool's direct invocation contract.
    var sub_argv: std.ArrayList([:0]const u8) = .empty;
    try sub_argv.append(alloc, try common.cStr(alloc, target.bin_name));

    if (target.custom_flag) |cf| {
        try sub_argv.append(alloc, try common.cStr(alloc, cf));
    }

    const start_idx: usize = if (target.pass_sub_as_arg) 1 else 2;
    if (args.len > start_idx) {
        for (args[start_idx..]) |a| {
            try sub_argv.append(alloc, a);
        }
    }

    if (std.mem.eql(u8, target.bin_name, "gr0b-decisions")) {
        return gr0b_decisions.runWithArgs(alloc, io, sub_argv.items);
    } else if (std.mem.eql(u8, target.bin_name, "gr0b-brief")) {
        return gr0b_brief.runWithArgs(alloc, io, sub_argv.items);
    } else if (std.mem.eql(u8, target.bin_name, "gr0b-doctor")) {
        return gr0b_doctor.runWithArgs(alloc, io, sub_argv.items);
    } else if (std.mem.eql(u8, target.bin_name, "gr0b-code")) {
        return gr0b_code.runWithArgs(alloc, io, sub_argv.items);
    }
    unreachable;
}

test "argv[0] symlink basename alias resolution" {
    try std.testing.expectEqual(BinaryAlias.gr0b, resolveArgv0Alias("gr0b"));
    try std.testing.expectEqual(BinaryAlias.gr0b, resolveArgv0Alias("/Users/op/.local/bin/gr0b"));
    try std.testing.expectEqual(BinaryAlias.brief, resolveArgv0Alias("/Users/op/.local/bin/gr0b-brief"));
    try std.testing.expectEqual(BinaryAlias.decisions, resolveArgv0Alias("zig-out/bin/gr0b-decisions"));
    try std.testing.expectEqual(BinaryAlias.doctor, resolveArgv0Alias("gr0b-doctor"));
    try std.testing.expectEqual(BinaryAlias.code, resolveArgv0Alias("/usr/local/bin/gr0b-code"));
}

test "gr0b CLI subcommand resolution" {
    const r1 = resolveSubcommandBinary("decisions");
    try std.testing.expectEqualStrings("gr0b-decisions", r1.bin_name);
    try std.testing.expect(r1.custom_flag == null);

    const r2 = resolveSubcommandBinary("doctor");
    try std.testing.expectEqualStrings("gr0b-doctor", r2.bin_name);
    try std.testing.expect(r2.custom_flag == null);

    // Vault verbs run in-process since DR-192: no binary.
    const r3 = resolveSubcommandBinary("search");
    try std.testing.expectEqualStrings("", r3.bin_name);
    try std.testing.expect(r3.pass_sub_as_arg);

    const r4 = resolveSubcommandBinary("guard");
    try std.testing.expectEqualStrings("", r4.bin_name);
    try std.testing.expect(r4.pass_sub_as_arg);

    const r5 = resolveSubcommandBinary("log-verify");
    try std.testing.expectEqualStrings("gr0b-doctor", r5.bin_name);
    try std.testing.expectEqualStrings("--verify-log", r5.custom_flag.?);
    try std.testing.expect(!r5.pass_sub_as_arg);

    const r6 = resolveSubcommandBinary("core");
    try std.testing.expectEqualStrings("gr0b-brief", r6.bin_name);
    try std.testing.expectEqualStrings("--core", r6.custom_flag.?);
    try std.testing.expect(!r6.pass_sub_as_arg);

    // Structural Code Graph subcommands
    const r7 = resolveSubcommandBinary("code");
    try std.testing.expectEqualStrings("gr0b-code", r7.bin_name);
    try std.testing.expect(!r7.pass_sub_as_arg);
    try std.testing.expect(r7.custom_flag == null);

    const r8 = resolveSubcommandBinary("explain");
    try std.testing.expectEqualStrings("gr0b-code", r8.bin_name);
    try std.testing.expect(r8.pass_sub_as_arg);
    try std.testing.expect(r8.custom_flag == null);

    const r9 = resolveSubcommandBinary("path");
    try std.testing.expectEqualStrings("gr0b-code", r9.bin_name);
    try std.testing.expect(r9.pass_sub_as_arg);
    try std.testing.expect(r9.custom_flag == null);

    const r10 = resolveSubcommandBinary("gods");
    try std.testing.expectEqualStrings("gr0b-code", r10.bin_name);
    try std.testing.expect(r10.pass_sub_as_arg);
    try std.testing.expect(r10.custom_flag == null);

    const r11 = resolveSubcommandBinary("blast");
    try std.testing.expectEqualStrings("gr0b-code", r11.bin_name);
    try std.testing.expect(r11.pass_sub_as_arg);
    try std.testing.expect(r11.custom_flag == null);

    const r12 = resolveSubcommandBinary("locate");
    try std.testing.expectEqualStrings("gr0b-code", r12.bin_name);
    try std.testing.expect(r12.pass_sub_as_arg);
    try std.testing.expect(r12.custom_flag == null);
}

test {
    _ = cli;
    _ = common;
    _ = config;
    _ = schema;
    _ = vault_index;
    _ = vault_sync;
    _ = epistemic;
    _ = gr0b_brief;
    _ = gr0b_decisions;
    _ = gr0b_doctor;
    _ = gr0b_code;
    _ = session_loop;
}

test "every dispatched command the table checks is one gr0b knows" {
    for (cli.commands) |cmd| {
        for (cmd.names) |n| {
            // index and query are reached through `gr0b code`.
            if (std.mem.eql(u8, n, "index") or std.mem.eql(u8, n, "query")) continue;
            try std.testing.expect(isVaultVerb(n) or isSessionVerb(n) or resolveSubcommandBinary(n).bin_name.len > 0);
        }
    }
}

test "unknown commands are not vault verbs" {
    try std.testing.expect(isVaultVerb("map"));
    try std.testing.expect(isVaultVerb("guard"));
    try std.testing.expect(!isVaultVerb("bogus"));
    try std.testing.expect(!isVaultVerb("--version"));
    try std.testing.expect(!isVaultVerb("mcp"));
    try std.testing.expectEqualStrings("", resolveSubcommandBinary("mcp").bin_name);
}
