const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseSafe,
    });

    const test_step = b.step("test", "Run all gr0b Zig 0.17.0 unit tests");

    // Stamp the commit gr0b was built from so `gr0b doctor` can spot a dirty or outdated install.
    const stamp = b.addSystemCommand(&.{
        "sh", "-c",
        \\s=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
        \\[ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ] && s="$s-dirty"
        \\printf 'pub const git_sha: []const u8 = "%s";\n' "$s"
    });
    stamp.setCwd(b.path("."));
    stamp.has_side_effects = true;
    const build_info = stamp.captureStdOut(.{ .basename = "build_info.zig" });

    // Single unified gr0b binary
    const gr0b_mod = b.createModule(.{
        .root_source_file = b.path("src/gr0b_cli.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gr0b_mod.addAnonymousImport("build_info", .{ .root_source_file = build_info });
    gr0b_mod.linkSystemLibrary("sqlite3", .{});

    const exe = b.addExecutable(.{
        .name = "gr0b",
        .root_module = gr0b_mod,
    });
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);

    // Compatibility symlinks in zig-out/bin so argv[0] aliases resolve cleanly.
    const bin_dir: std.Build.LazyPath = .{ .relative = .{ .base = .install_bin } };
    const link_cmd = b.addSystemCommand(&.{
        "sh",
        "-c",
        "mkdir -p \"$1\" && for a in gr0b-decisions gr0b-brief gr0b-doctor gr0b-code; do ln -sfn gr0b \"$1/$a\"; done",
        "sh",
    });
    link_cmd.addDirectoryArg2(bin_dir, .{});
    link_cmd.has_side_effects = true;
    link_cmd.step.dependOn(&install_exe.step);
    b.getInstallStep().dependOn(&link_cmd.step);

    // Unified test target covering gr0b_cli and all transitively referenced modules in src/
    const t_mod = b.createModule(.{
        .root_source_file = b.path("src/gr0b_cli.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    t_mod.addAnonymousImport("build_info", .{ .root_source_file = build_info });
    t_mod.linkSystemLibrary("sqlite3", .{});
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = t_mod })).step);

    // Cross-target Linux compilation gate (`zig build check-linux` verifies x86_64 + aarch64 portability).
    const check_linux_step = b.step("check-linux", "Verify Linux x86_64-linux-gnu and aarch64-linux-gnu object compilation");
    const linux_triples = [_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu },
    };
    for (linux_triples, 0..) |q, li| {
        const l_target = b.resolveTargetQuery(q);
        const l_mod = b.createModule(.{
            .root_source_file = b.path("src/gr0b_cli.zig"),
            .target = l_target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        });
        l_mod.addAnonymousImport("build_info", .{ .root_source_file = build_info });
        const l_obj = b.addObject(.{
            .name = if (li == 0) "gr0b_linux_x86_64" else "gr0b_linux_aarch64",
            .root_module = l_mod,
        });
        check_linux_step.dependOn(&l_obj.step);
    }
}
