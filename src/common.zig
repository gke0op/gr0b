//! common.zig — Shared bare-metal Zig 0.17.0 C & SQLite bindings and primitives for .gr0b
//! Cross-platform runtime targeting macOS (Darwin arm64/x86_64) and Linux (x86_64/aarch64).

const std = @import("std");
const builtin = @import("builtin");
const is_darwin = builtin.os.tag.isDarwin();
const is_linux = (builtin.os.tag == .linux);

pub const c = struct {
    pub const sqlite3 = opaque {};
    pub const sqlite3_stmt = opaque {};
    pub const sqlite3_destructor_type = ?*anyopaque;

    pub const SQLITE_OK: c_int = 0;
    pub const SQLITE_ERROR: c_int = 1;
    pub const SQLITE_BUSY: c_int = 5;
    pub const SQLITE_ROW: c_int = 100;
    pub const SQLITE_DONE: c_int = 101;
    pub const SQLITE_OPEN_READONLY: c_int = 0x1;
    pub const SQLITE_OPEN_READWRITE: c_int = 0x2;
    pub const SQLITE_OPEN_CREATE: c_int = 0x4;

    pub extern "c" fn sqlite3_open(filename: [*:0]const u8, ppDb: *?*sqlite3) c_int;
    pub extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*sqlite3, flags: c_int, zVfs: ?[*:0]const u8) c_int;
    pub extern "c" fn sqlite3_close(db: ?*sqlite3) c_int;
    pub extern "c" fn sqlite3_busy_timeout(db: ?*sqlite3, ms: c_int) c_int;
    pub extern "c" fn sqlite3_exec(
        db: ?*sqlite3,
        sql: [*:0]const u8,
        callback: ?*const anyopaque,
        arg: ?*anyopaque,
        errmsg: ?*[*c]u8,
    ) c_int;
    pub extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;
    pub extern "c" fn sqlite3_prepare_v2(
        db: ?*sqlite3,
        zSql: [*]const u8,
        nByte: c_int,
        ppStmt: *?*sqlite3_stmt,
        pzTail: ?*[*c]const u8,
    ) c_int;
    pub extern "c" fn sqlite3_step(pStmt: ?*sqlite3_stmt) c_int;
    pub extern "c" fn sqlite3_finalize(pStmt: ?*sqlite3_stmt) c_int;
    pub extern "c" fn sqlite3_reset(pStmt: ?*sqlite3_stmt) c_int;
    pub extern "c" fn sqlite3_clear_bindings(pStmt: ?*sqlite3_stmt) c_int;
    pub extern "c" fn sqlite3_bind_text(
        pStmt: ?*sqlite3_stmt,
        idx: c_int,
        val: [*]const u8,
        n: c_int,
        destructor: sqlite3_destructor_type,
    ) c_int;
    pub extern "c" fn sqlite3_bind_blob(
        pStmt: ?*sqlite3_stmt,
        idx: c_int,
        val: ?*const anyopaque,
        n: c_int,
        destructor: sqlite3_destructor_type,
    ) c_int;
    pub extern "c" fn sqlite3_bind_null(pStmt: ?*sqlite3_stmt, idx: c_int) c_int;
    pub extern "c" fn sqlite3_bind_int64(pStmt: ?*sqlite3_stmt, idx: c_int, val: i64) c_int;
    pub extern "c" fn sqlite3_bind_double(pStmt: ?*sqlite3_stmt, idx: c_int, val: f64) c_int;
    pub extern "c" fn sqlite3_column_text(pStmt: ?*sqlite3_stmt, iCol: c_int) [*c]const u8;
    pub extern "c" fn sqlite3_column_blob(pStmt: ?*sqlite3_stmt, iCol: c_int) ?*const anyopaque;
    pub extern "c" fn sqlite3_column_bytes(pStmt: ?*sqlite3_stmt, iCol: c_int) c_int;
    pub extern "c" fn sqlite3_column_int64(pStmt: ?*sqlite3_stmt, iCol: c_int) i64;
    pub extern "c" fn sqlite3_column_double(pStmt: ?*sqlite3_stmt, iCol: c_int) f64;
    pub extern "c" fn sqlite3_column_count(pStmt: ?*sqlite3_stmt) c_int;
    pub extern "c" fn sqlite3_column_name(pStmt: ?*sqlite3_stmt, N: c_int) [*c]const u8;
    pub extern "c" fn sqlite3_changes(db: ?*sqlite3) c_int;
    pub extern "c" fn sqlite3_last_insert_rowid(db: ?*sqlite3) i64;

    pub const timespec = extern struct {
        tv_sec: isize,
        tv_nsec: isize,
    };

    pub const struct_stat = if (is_darwin) extern struct {
        st_dev: i32,
        st_mode: u16,
        st_nlink: u16,
        st_ino: u64,
        st_uid: u32,
        st_gid: u32,
        st_rdev: i32,
        st_atimespec: timespec,
        st_mtimespec: timespec,
        st_ctimespec: timespec,
        st_birthtimespec: timespec,
        st_size: i64,
        st_blocks: i64,
        st_blksize: i32,
        st_flags: u32,
        st_gen: u32,
        st_lspare: i32,
        st_qspare: [2]i64,
    } else struct {
        st_mode: u16 = 0,
        st_size: i64 = 0,
        st_mtimespec: timespec = .{ .tv_sec = 0, .tv_nsec = 0 },
    };

    pub const dirent = if (is_darwin) extern struct {
        d_ino: u64,
        d_seekoff: u64,
        d_reclen: u16,
        d_namlen: u16,
        d_type: u8,
        d_name: [1024]u8,
    } else extern struct {
        d_ino: u64,
        d_off: i64,
        d_reclen: u16,
        d_type: u8,
        d_name: [256]u8,
    };

    pub const DIR = opaque {};
    pub const O_RDONLY: c_int = 0x0000;
    pub const O_WRONLY: c_int = 0x0001;
    pub const O_RDWR: c_int = 0x0002;
    pub const O_CREAT: c_int = if (is_darwin) 0x0200 else 0o100;
    pub const O_TRUNC: c_int = if (is_darwin) 0x0400 else 0o1000;
    pub const O_APPEND: c_int = if (is_darwin) 0x0008 else 0o2000;
    pub const S_IFMT: u16 = 0o170000;
    pub const S_IFREG: u16 = 0o100000;
    pub const S_IFDIR: u16 = 0o040000;
    pub const S_IFLNK: u16 = 0o120000;
    pub const PATH_MAX: usize = if (is_darwin) 1024 else 4096;

    pub const time_t = isize;
    pub const tm = extern struct {
        tm_sec: c_int = 0,
        tm_min: c_int = 0,
        tm_hour: c_int = 0,
        tm_mday: c_int = 0,
        tm_mon: c_int = 0,
        tm_year: c_int = 0,
        tm_wday: c_int = 0,
        tm_yday: c_int = 0,
        tm_isdst: c_int = 0,
        tm_gmtoff: c_long = 0,
        tm_zone: [*c]const u8 = null,
    };

    const darwin_fs = struct {
        extern "c" fn stat(path: [*:0]const u8, buf: *struct_stat) c_int;
        extern "c" fn lstat(path: [*:0]const u8, buf: *struct_stat) c_int;
        extern "c" fn fstat(fd: c_int, buf: *struct_stat) c_int;
        extern "c" fn readdir(dirp: ?*DIR) ?*dirent;
        extern "c" fn __error() *c_int;
        extern "c" fn @"realpath$DARWIN_EXTSN"(file_name: [*:0]const u8, resolved_name: ?[*]u8) ?[*:0]u8;
    };
    pub const linux_fs = struct {
        pub extern "c" fn readdir64(dirp: ?*DIR) ?*dirent;
        pub extern "c" fn __errno_location() *c_int;
        pub extern "c" fn realpath(file_name: [*:0]const u8, resolved_name: ?[*]u8) ?[*:0]u8;
        pub extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    };

    pub fn stat(path: [*:0]const u8, buf: *struct_stat) c_int {
        if (comptime is_darwin) return darwin_fs.stat(path, buf);
        if (comptime is_linux) {
            const linux = std.os.linux;
            var sx: linux.Statx = undefined;
            const rc = linux.statx(linux.AT.FDCWD, path, 0, linux.STATX.BASIC_STATS, &sx);
            if (linux.errno(rc) != .SUCCESS) return -1;
            buf.* = .{
                .st_mode = sx.mode,
                .st_size = @intCast(sx.size),
                .st_mtimespec = .{ .tv_sec = @intCast(sx.mtime.sec), .tv_nsec = @intCast(sx.mtime.nsec) },
            };
            return 0;
        }
        return -1;
    }

    pub fn lstat(path: [*:0]const u8, buf: *struct_stat) c_int {
        if (comptime is_darwin) return darwin_fs.lstat(path, buf);
        if (comptime is_linux) {
            const linux = std.os.linux;
            var sx: linux.Statx = undefined;
            const rc = linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &sx);
            if (linux.errno(rc) != .SUCCESS) return -1;
            buf.* = .{
                .st_mode = sx.mode,
                .st_size = @intCast(sx.size),
                .st_mtimespec = .{ .tv_sec = @intCast(sx.mtime.sec), .tv_nsec = @intCast(sx.mtime.nsec) },
            };
            return 0;
        }
        return -1;
    }

    pub fn fstat(fd: c_int, buf: *struct_stat) c_int {
        if (comptime is_darwin) return darwin_fs.fstat(fd, buf);
        if (comptime is_linux) {
            const linux = std.os.linux;
            var sx: linux.Statx = undefined;
            const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &sx);
            if (linux.errno(rc) != .SUCCESS) return -1;
            buf.* = .{
                .st_mode = sx.mode,
                .st_size = @intCast(sx.size),
                .st_mtimespec = .{ .tv_sec = @intCast(sx.mtime.sec), .tv_nsec = @intCast(sx.mtime.nsec) },
            };
            return 0;
        }
        return -1;
    }

    pub extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
    pub extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
    pub extern "c" fn close(fd: c_int) c_int;
    pub extern "c" fn read(fd: c_int, buf: ?*anyopaque, nbyte: usize) isize;
    pub extern "c" fn write(fd: c_int, buf: ?*const anyopaque, nbyte: usize) isize;
    pub extern "c" fn opendir(name: [*:0]const u8) ?*DIR;
    pub extern "c" fn closedir(dirp: ?*DIR) c_int;
    pub const readdir = if (is_darwin) darwin_fs.readdir else linux_fs.readdir64;
    pub extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
    pub extern "c" fn unlink(path: [*:0]const u8) c_int;
    pub extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
    pub const ESRCH: c_int = 3;

    pub extern "c" fn getpid() c_int;
    pub extern "c" fn getppid() c_int;
    pub extern "c" fn kill(pid: c_int, sig: c_int) c_int;
    pub const errnoPtr = if (is_darwin) darwin_fs.__error else linux_fs.__errno_location;
    pub extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
    pub extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    pub extern "c" fn time(tloc: ?*time_t) time_t;
    pub extern "c" fn localtime_r(timer: *const time_t, result: *tm) ?*tm;
    pub extern "c" fn gmtime_r(timer: *const time_t, result: *tm) ?*tm;
    pub extern "c" fn timegm(timeptr: *tm) time_t;

    pub extern "c" fn getuid() u32;
    pub extern "c" fn fork() c_int;
    pub extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
    pub extern "c" fn pipe(fds: *[2]c_int) c_int;
    pub extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    pub extern "c" fn _exit(status: c_int) noreturn;
    pub extern "c" fn isatty(fd: c_int) c_int;
    pub const realpath = if (is_darwin) darwin_fs.@"realpath$DARWIN_EXTSN" else linux_fs.realpath;
};

pub const SQLITE_TRANSIENT: c.sqlite3_destructor_type = @ptrFromInt(std.math.maxInt(usize));

pub const OutputBuffer = struct {
    list: std.ArrayListUnmanaged(u8) = .empty,
    alloc: std.mem.Allocator,

    pub fn deinit(self: *OutputBuffer) void {
        self.list.deinit(self.alloc);
    }

    pub fn print(self: *OutputBuffer, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.list.appendSlice(self.alloc, s);
    }

    pub fn writeAll(self: *OutputBuffer, s: []const u8) !void {
        try self.list.appendSlice(self.alloc, s);
    }

    pub fn writeByte(self: *OutputBuffer, b: u8) !void {
        try self.list.append(self.alloc, b);
    }

    /// Writes `s` as a JSON string literal (`"..."`), escaping quotes, backslashes, and control bytes.
    pub fn writeJsonStr(self: *OutputBuffer, s: []const u8) !void {
        try self.writeByte('"');
        for (s) |ch| {
            switch (ch) {
                '"' => try self.writeAll("\\\""),
                '\\' => try self.writeAll("\\\\"),
                '\n' => try self.writeAll("\\n"),
                '\r' => try self.writeAll("\\r"),
                '\t' => try self.writeAll("\\t"),
                else => if (ch < 0x20) try self.print("\\u{x:0>4}", .{ch}) else try self.writeByte(ch),
            }
        }
        try self.writeByte('"');
    }

    pub fn writeJsonField(self: *OutputBuffer, prefix: []const u8, s: []const u8) !void {
        try self.writeAll(prefix);
        try self.writeJsonStr(s);
    }
};

/// Canonical agent roster shared across vault_sync, doctor, and session_loop.
pub const AGENTS = [_][]const u8{ "claude", "gemini", "codex" };

pub fn cStr(alloc: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(buf, s);
    return buf;
}

pub fn colText(stmt: ?*c.sqlite3_stmt, col: c_int) []const u8 {
    const ptr = c.sqlite3_column_text(stmt, col);
    if (ptr == null) return "";
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    return ptr[0..len];
}

pub fn colBlob(stmt: ?*c.sqlite3_stmt, col: c_int) []const u8 {
    const ptr = c.sqlite3_column_blob(stmt, col) orelse return &.{};
    const len: usize = @intCast(@max(0, c.sqlite3_column_bytes(stmt, col)));
    return @as([*]const u8, @ptrCast(ptr))[0..len];
}

pub fn bindText(stmt: ?*c.sqlite3_stmt, idx: c_int, s: []const u8) void {
    _ = c.sqlite3_bind_text(stmt, idx, s.ptr, @intCast(s.len), SQLITE_TRANSIENT);
}

pub fn bindBlob(stmt: ?*c.sqlite3_stmt, idx: c_int, bytes: []const u8) void {
    const ptr: ?*const anyopaque = if (bytes.len > 0) bytes.ptr else null;
    _ = c.sqlite3_bind_blob(stmt, idx, ptr, @intCast(bytes.len), SQLITE_TRANSIENT);
}

pub fn execSql(db: ?*c.sqlite3, sql: [:0]const u8) !void {
    var err_msg: [*c]u8 = null;
    if (c.sqlite3_exec(db, sql.ptr, null, null, &err_msg) != c.SQLITE_OK) {
        if (err_msg != null) {
            c.sqlite3_free(err_msg);
        }
        return error.SqliteExecFailed;
    }
}

/// Lightweight RAII prepared-statement wrapper eliminating 15-line sqlite3_prepare_v2 ceremonies.
pub const SqlStmt = struct {
    raw: ?*c.sqlite3_stmt = null,

    pub fn prepare(db: ?*c.sqlite3, sql: []const u8) !SqlStmt {
        var st: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &st, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        return .{ .raw = st };
    }

    pub fn prepareOpt(db: ?*c.sqlite3, sql: []const u8) ?SqlStmt {
        return prepare(db, sql) catch null;
    }

    pub fn deinit(self: *SqlStmt) void {
        if (self.raw) |st| {
            _ = c.sqlite3_finalize(st);
            self.raw = null;
        }
    }

    pub fn reset(self: *SqlStmt) void {
        _ = c.sqlite3_reset(self.raw);
        _ = c.sqlite3_clear_bindings(self.raw);
    }

    pub fn bindStr(self: *SqlStmt, idx: c_int, s: []const u8) void {
        bindText(self.raw, idx, s);
    }

    pub fn bindInt(self: *SqlStmt, idx: c_int, val: i64) void {
        _ = c.sqlite3_bind_int64(self.raw, idx, val);
    }

    pub fn bindFloat(self: *SqlStmt, idx: c_int, val: f64) void {
        _ = c.sqlite3_bind_double(self.raw, idx, val);
    }

    pub fn bindBytes(self: *SqlStmt, idx: c_int, bytes: []const u8) void {
        bindBlob(self.raw, idx, bytes);
    }

    pub fn stepRow(self: *SqlStmt) bool {
        return c.sqlite3_step(self.raw) == c.SQLITE_ROW;
    }

    pub fn stepDone(self: *SqlStmt) bool {
        return c.sqlite3_step(self.raw) == c.SQLITE_DONE;
    }

    pub fn text(self: *const SqlStmt, col: c_int) []const u8 {
        return colText(self.raw, col);
    }

    pub fn int(self: *const SqlStmt, col: c_int) i64 {
        return c.sqlite3_column_int64(self.raw, col);
    }

    pub fn float(self: *const SqlStmt, col: c_int) f64 {
        return c.sqlite3_column_double(self.raw, col);
    }

    pub fn blob(self: *const SqlStmt, col: c_int) []const u8 {
        return colBlob(self.raw, col);
    }

    pub fn colCount(self: *const SqlStmt) c_int {
        return c.sqlite3_column_count(self.raw);
    }

    pub fn colName(self: *const SqlStmt, col: c_int) []const u8 {
        const ptr = c.sqlite3_column_name(self.raw, col);
        return if (ptr != null) std.mem.span(ptr) else "";
    }
};

pub fn openSqlite(alloc: std.mem.Allocator, path: []const u8, busy_ms: c_int) !?*c.sqlite3 {
    const z = try cStr(alloc, path);
    defer alloc.free(z);
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(z.ptr, &db) != c.SQLITE_OK) {
        if (db != null) _ = c.sqlite3_close(db);
        return error.SqliteOpenFailed;
    }
    if (busy_ms > 0) _ = c.sqlite3_busy_timeout(db, busy_ms);
    return db;
}

pub fn queryScalarInt(db: ?*c.sqlite3, sql: []const u8, default_val: i64) i64 {
    var st = SqlStmt.prepareOpt(db, sql) orelse return default_val;
    defer st.deinit();
    return if (st.stepRow()) st.int(0) else default_val;
}

pub fn getEnvHome(alloc: std.mem.Allocator) ![]const u8 {
    // Every binary resolves HOME, so this keeps the build stamp from being dead-stripped in release builds.
    std.mem.doNotOptimizeAway(&build_stamp);
    if (c.getenv("HOME")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return try alloc.dupe(u8, s);
    }
    if (std.c.getpwuid(c.getuid())) |pw| {
        if (pw.dir) |dptr| {
            const dir = std.mem.span(dptr);
            if (dir.len > 0) return try alloc.dupe(u8, dir);
        }
    }
    return error.HomeDirNotFound;
}

pub fn readFileMax(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) !?[]u8 {
    const path_z = try cStr(alloc, path);
    defer alloc.free(path_z);
    const fd = c.open(path_z.ptr, c.O_RDONLY);
    if (fd < 0) return null;
    defer _ = c.close(fd);

    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0) return null;
    if (st.st_size < 0) return null;

    const to_read: usize = @min(@as(usize, @intCast(st.st_size)), max_bytes);
    const buf = try alloc.alloc(u8, to_read);
    var total: usize = 0;
    while (total < to_read) {
        const n = c.read(fd, buf[total..].ptr, to_read - total);
        if (n <= 0) break;
        total += @intCast(n);
    }
    return buf[0..total];
}

/// Resolves `$GR0B_VAULT` when set, otherwise `<home>/.gr0b` (resolving `$HOME` when `home_opt` is null).
pub fn resolveVaultDir(alloc: std.mem.Allocator, home_opt: ?[]const u8) ![]const u8 {
    if (c.getenv("GR0B_VAULT")) |p| {
        const s = std.mem.trim(u8, std.mem.span(p), " \t\r\n");
        if (s.len > 0) return try alloc.dupe(u8, s);
    }
    if (home_opt) |h| return try std.fmt.allocPrint(alloc, "{s}/.gr0b", .{h});
    const h = try getEnvHome(alloc);
    defer alloc.free(h);
    return try std.fmt.allocPrint(alloc, "{s}/.gr0b", .{h});
}

/// Splits a Markdown document into its leading `--- ... ---` frontmatter block (without fences) and trimmed body.
pub fn splitFrontmatter(text: []const u8) struct { frontmatter: []const u8, body: []const u8 } {
    if (!std.mem.startsWith(u8, text, "---")) return .{ .frontmatter = "", .body = text };
    const first_nl = std.mem.indexOfScalar(u8, text, '\n') orelse return .{ .frontmatter = "", .body = text };
    if (!std.mem.eql(u8, std.mem.trim(u8, text[0..first_nl], " \t\r"), "---")) return .{ .frontmatter = "", .body = text };
    var pos = first_nl + 1;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        if (std.mem.eql(u8, std.mem.trim(u8, text[pos..nl], " \t\r"), "---")) {
            const body_start = if (nl < text.len) nl + 1 else text.len;
            return .{ .frontmatter = text[first_nl + 1 .. pos], .body = text[body_start..] };
        }
        pos = if (nl < text.len) nl + 1 else text.len;
    }
    return .{ .frontmatter = "", .body = text };
}

/// The value of `key:` in a markdown file's leading `---` frontmatter, unquoted; "" when absent.
pub fn frontmatterField(text: []const u8, key: []const u8) []const u8 {
    const sp = splitFrontmatter(text);
    if (sp.frontmatter.len == 0) return "";
    var lines = std.mem.splitScalar(u8, sp.frontmatter, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > key.len and std.mem.startsWith(u8, line, key) and line[key.len] == ':') {
            return std.mem.trim(u8, line[key.len + 1 ..], " \t\"'");
        }
    }
    return "";
}

/// Cross-platform directory iterator skipping `.` and `..`.
pub const DirIter = struct {
    dp: *c.DIR,

    pub fn open(alloc: std.mem.Allocator, path: []const u8) ?DirIter {
        const z = cStr(alloc, path) catch return null;
        defer alloc.free(z);
        const dp = c.opendir(z.ptr) orelse return null;
        return .{ .dp = dp };
    }

    pub fn close(self: *DirIter) void {
        _ = c.closedir(self.dp);
    }

    pub fn next(self: *DirIter) ?[]const u8 {
        while (c.readdir(self.dp)) |ent| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.d_name)), 0);
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return name;
        }
        return null;
    }
};

pub const FileMeta = struct { mtime: i64, size: i64, mode: u16 };

pub fn statPath(alloc: std.mem.Allocator, path: []const u8) ?FileMeta {
    const z = cStr(alloc, path) catch return null;
    defer alloc.free(z);
    var st: c.struct_stat = undefined;
    if (c.stat(z.ptr, &st) != 0) return null;
    return .{ .mtime = @intCast(st.st_mtimespec.tv_sec), .size = st.st_size, .mode = st.st_mode };
}

pub fn formatLocalDate(epoch: i64, buf: *[16]u8) []const u8 {
    var t: c.time_t = @intCast(epoch);
    var tm_v: c.tm = .{};
    _ = c.localtime_r(&t, &tm_v);
    const y: u32 = @intCast(@max(1970, tm_v.tm_year + 1900));
    const m: u32 = @intCast(@max(1, tm_v.tm_mon + 1));
    const d: u32 = @intCast(@max(1, tm_v.tm_mday));
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ y, m, d }) catch "1970-01-01";
}

pub fn formatLocalStamp(epoch: i64, date_time_sep: u8, hm_sep: u8, buf: *[24]u8) []const u8 {
    var t: c.time_t = @intCast(epoch);
    var tm_v: c.tm = .{};
    _ = c.localtime_r(&t, &tm_v);
    const y: u32 = @intCast(@max(1970, tm_v.tm_year + 1900));
    const m: u32 = @intCast(@max(1, tm_v.tm_mon + 1));
    const d: u32 = @intCast(@max(1, tm_v.tm_mday));
    const hh: u32 = @intCast(@max(0, tm_v.tm_hour));
    const mm: u32 = @intCast(@max(0, tm_v.tm_min));
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}{c}{d:0>2}{c}{d:0>2}", .{ y, m, d, date_time_sep, hh, hm_sep, mm }) catch "1970-01-01 00:00";
}

/// Whether a decision's `project:` stamp ("gr0b", "alpha, gr0b", "all") includes `project`.
pub fn stampIncludes(stamp: []const u8, project: []const u8) bool {
    var parts = std.mem.splitScalar(u8, stamp, ',');
    while (parts.next()) |raw| {
        const p = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, p, "all") or std.ascii.eqlIgnoreCase(p, project)) return true;
    }
    return false;
}

test "frontmatter project stamps" {
    const dr = "---\nid: DR-1\ntitle: \"x\"\nproject: alpha, gr0b\n---\n\nproject: not this\n";
    try std.testing.expectEqualStrings("alpha, gr0b", frontmatterField(dr, "project"));
    try std.testing.expectEqualStrings("", frontmatterField("---\nid: DR-2\n---\nproject: body\n", "project"));
    try std.testing.expectEqualStrings("", frontmatterField("no frontmatter", "project"));
    try std.testing.expect(stampIncludes("alpha, gr0b", "gr0b"));
    try std.testing.expect(stampIncludes("all", "other-service"));
    try std.testing.expect(!stampIncludes("other-service", "gr0b"));
}

// ── Scar anchors ─────────────────────────────────────────────────────────────
// Scars and pitfalls cite code in backticks (`src/x.zig:120`, `if (!flag)`), stored as
// one ", "-joined list. The code moves on and the citation does not; these checks say
// when a citation no longer matches the repo, so a stale scar is not read as blocking.

/// The nearest ancestor of `start_dir` holding `.git`, or null.
pub fn repoRootFrom(alloc: std.mem.Allocator, start_dir: []const u8) !?[]const u8 {
    var dir: []const u8 = std.mem.trimEnd(u8, start_dir, "/");
    while (dir.len > 1) {
        const git = try std.fmt.allocPrint(alloc, "{s}/.git", .{dir});
        defer alloc.free(git);
        if (fileExists(alloc, git)) return try alloc.dupe(u8, dir);
        dir = std.fs.path.dirname(dir) orelse return null;
    }
    return null;
}

/// The nearest ancestor of the working directory holding `.git`, or null.
pub fn repoRoot(alloc: std.mem.Allocator) !?[]const u8 {
    var buf: [1024]u8 = undefined;
    const cwd_z = c.getcwd(&buf, buf.len) orelse return null;
    return repoRootFrom(alloc, std.mem.span(cwd_z));
}

/// True when `pid` refers to a live process on this host (`kill(pid, 0)` succeeds or fails with
/// `EPERM` rather than `ESRCH`). Non-positive PIDs are treated as unknown/alive (TTL governs).
pub fn isPidAlive(pid: i64) bool {
    if (pid <= 0 or pid > std.math.maxInt(c_int)) return true;
    if (comptime is_linux) {
        var pbuf: [64]u8 = undefined;
        if (std.fmt.bufPrint(pbuf[0 .. pbuf.len - 1], "/proc/{d}", .{pid})) |ps| {
            pbuf[ps.len] = 0;
            const pz: [*:0]const u8 = @ptrCast(pbuf[0..ps.len :0]);
            var st: c.struct_stat = undefined;
            return c.stat(pz, &st) == 0;
        } else |_| {}
    }
    if (c.kill(@intCast(pid), 0) == 0) return true;
    return c.errnoPtr().* != c.ESRCH;
}

pub const AnchorCheck = union(enum) {
    /// No cited file exists in this repo, so the anchors cannot be judged here.
    unchecked,
    fresh,
    /// Why the anchors no longer match.
    stale: []const u8,
};

/// What anchor checks read: a repo on disk, or a fake one in tests.
pub const AnchorSource = struct {
    ctx: *const anyopaque,
    /// File contents by repo-relative path, or null when absent.
    read: *const fn (ctx: *const anyopaque, alloc: std.mem.Allocator, rel: []const u8) ?[]const u8,
    /// Whether a repo-relative directory exists.
    hasDir: *const fn (ctx: *const anyopaque, alloc: std.mem.Allocator, rel: []const u8) bool,
    /// Optional repo root directory on disk (enables `.atlas/code.db` symbol-span lookup).
    repoRoot: ?*const fn (ctx: *const anyopaque) ?[]const u8 = null,
};

const FileAnchor = struct {
    path: []const u8,
    max_line: usize = 0,
    symbol: ?[]const u8 = null,
};

/// Parses `src/x.zig::Container.method`, `src/x.zig:12-40,55`, or `src/x.zig`.
/// Returns null for anything that is not a repo-relative file path.
pub fn parseFileAnchor(tok: []const u8) ?FileAnchor {
    var path_part = tok;
    var sym_part: ?[]const u8 = null;
    if (std.mem.indexOf(u8, tok, "::")) |dc| {
        path_part = tok[0..dc];
        const s = std.mem.trim(u8, tok[dc + 2 ..], " \t");
        if (s.len == 0 or std.mem.indexOfAny(u8, s, " \t()") != null) return null;
        sym_part = s;
    }

    const colon = if (sym_part == null) std.mem.indexOfScalar(u8, path_part, ':') else null;
    const path = if (colon) |i| path_part[0..i] else path_part;
    if (std.mem.indexOfScalar(u8, path, '/') == null) return null;
    if (std.mem.indexOfAny(u8, path, " *?()") != null) return null;
    if (std.mem.startsWith(u8, path, "/") or std.mem.startsWith(u8, path, "~") or std.mem.startsWith(u8, path, ".")) return null;
    if (std.mem.indexOfScalar(u8, std.fs.path.basename(path), '.') == null) return null;
    var max_line: usize = 0;
    if (colon) |i| {
        var nums = std.mem.tokenizeAny(u8, path_part[i + 1 ..], ",- ");
        while (nums.next()) |n| {
            const v = std.fmt.parseInt(usize, n, 10) catch return null;
            max_line = @max(max_line, v);
        }
    }
    return .{ .path = path, .max_line = max_line, .symbol = sym_part };
}

/// A backticked span that is code rather than a name: has call or statement punctuation.
fn isCodeAnchor(tok: []const u8) bool {
    if (tok.len < 4 or std.mem.indexOf(u8, tok, "...") != null) return false;
    return std.mem.indexOfAny(u8, tok, "(){};=") != null;
}

fn sliceLines1Based(text: []const u8, start_line: usize, end_line: usize) ?[]const u8 {
    if (start_line == 0 or end_line < start_line) return null;
    var cur_line: usize = 1;
    var start_byte: ?usize = null;
    var end_byte: usize = text.len;
    var idx: usize = 0;
    while (idx <= text.len) {
        if (cur_line == start_line and start_byte == null) start_byte = idx;
        const nl = std.mem.indexOfScalarPos(u8, text, idx, '\n') orelse {
            if (cur_line == end_line) end_byte = text.len;
            break;
        };
        if (cur_line == end_line) {
            end_byte = nl + 1;
            break;
        }
        cur_line += 1;
        idx = nl + 1;
    }
    const sb = start_byte orelse return null;
    if (sb > text.len) return null;
    return text[sb..@min(end_byte, text.len)];
}

fn lookupSymbolLinesInCodeDb(
    alloc: std.mem.Allocator,
    repo_root: []const u8,
    rel_path: []const u8,
    sym_qual: []const u8,
) ?struct { start: usize, end: usize } {
    if (repo_root.len == 0) return null;
    const db_path = std.fmt.allocPrint(alloc, "{s}/.atlas/code.db", .{repo_root}) catch return null;
    defer alloc.free(db_path);
    const db_z = cStr(alloc, db_path) catch return null;
    defer alloc.free(db_z);
    var db_st: c.struct_stat = undefined;
    if (c.stat(db_z.ptr, &db_st) != 0) return null;

    const full_file = std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo_root, rel_path }) catch return null;
    defer alloc.free(full_file);
    const full_z = cStr(alloc, full_file) catch return null;
    defer alloc.free(full_z);
    var file_st: c.struct_stat = undefined;
    if (c.stat(full_z.ptr, &file_st) != 0) return null;

    var db_mtime = db_st.st_mtimespec.tv_sec;
    if (std.fmt.allocPrint(alloc, "{s}-wal", .{db_path})) |wal_p| {
        defer alloc.free(wal_p);
        if (cStr(alloc, wal_p)) |wal_z| {
            defer alloc.free(wal_z);
            var wal_st: c.struct_stat = undefined;
            if (c.stat(wal_z.ptr, &wal_st) == 0 and wal_st.st_mtimespec.tv_sec > db_mtime) {
                db_mtime = wal_st.st_mtimespec.tv_sec;
            }
        } else |_| {}
    } else |_| {}

    // If the file on disk is newer than `.atlas/code.db`, fall back to scanning source text directly.
    if (file_st.st_mtimespec.tv_sec > db_mtime) return null;

    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(db_z.ptr, &db) != c.SQLITE_OK) {
        if (db != null) _ = c.sqlite3_close(db);
        return null;
    }
    defer _ = c.sqlite3_close(db);
    _ = c.sqlite3_busy_timeout(db, 1000);

    const exact_id = std.fmt.allocPrint(alloc, "{s}::{s}", .{ rel_path, sym_qual }) catch return null;
    defer alloc.free(exact_id);

    const sql =
        \\SELECT line_start, line_end FROM code_symbols
        \\WHERE rel_path = ?1
        \\  AND (symbol_id = ?2 OR name = ?3 OR substr(symbol_id, -(length(?3) + 1)) = '.' || ?3)
        \\ORDER BY (symbol_id = ?2) DESC, (line_end - line_start) ASC
        \\LIMIT 1;
    ;
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) return null;
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, rel_path);
    bindText(stmt, 2, exact_id);
    bindText(stmt, 3, sym_qual);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
    const ls = c.sqlite3_column_int64(stmt, 0);
    const le = c.sqlite3_column_int64(stmt, 1);
    if (ls <= 0 or le < ls) return null;
    return .{ .start = @intCast(ls), .end = @intCast(le) };
}

fn lineDeclaresSymbol(trimmed: []const u8, sym_name: []const u8) bool {
    if (std.mem.startsWith(u8, trimmed, "//") or std.mem.startsWith(u8, trimmed, "#")) return false;
    // `test "sym_name"`
    if (std.mem.startsWith(u8, trimmed, "test ") or std.mem.startsWith(u8, trimmed, "test\"")) {
        if (std.mem.indexOfScalar(u8, trimmed, '"')) |q1| {
            if (std.mem.indexOfScalarPos(u8, trimmed, q1 + 1, '"')) |q2| {
                if (std.mem.eql(u8, trimmed[q1 + 1 .. q2], sym_name)) return true;
            }
        }
    }
    // `fn sym`, `pub fn sym`, `def sym`, `class sym`, `func sym`, `function sym`, `struct sym`, `enum sym`, `type sym`
    const kw_prefixes = [_][]const u8{
        "fn ", "def ", "class ", "func ", "function ", "struct ", "enum ", "trait ", "interface ", "type ", "test ",
    };
    for (kw_prefixes) |kw| {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, trimmed, pos, kw)) |at| {
            pos = at + kw.len;
            if (at > 0 and (std.ascii.isAlphanumeric(trimmed[at - 1]) or trimmed[at - 1] == '_')) continue;
            var s = at + kw.len;
            // Go receiver `func (r *Recv) sym(`
            if (std.mem.eql(u8, kw, "func ") and s < trimmed.len and trimmed[s] == '(') {
                if (std.mem.indexOfScalarPos(u8, trimmed, s + 1, ')')) |close_p| {
                    s = close_p + 1;
                    while (s < trimmed.len and (trimmed[s] == ' ' or trimmed[s] == '\t')) : (s += 1) {}
                }
            }
            var e = s;
            while (e < trimmed.len and (std.ascii.isAlphanumeric(trimmed[e]) or trimmed[e] == '_')) : (e += 1) {}
            if (e > s and std.mem.eql(u8, trimmed[s..e], sym_name)) return true;
        }
    }
    // Zig container/type binding: `pub const Foo = struct` / `const Foo = enum` / `const Foo = union` / `const Foo = opaque`
    for ([_][]const u8{ "pub const ", "const " }) |ckw| {
        if (std.mem.startsWith(u8, trimmed, ckw)) {
            const rest = std.mem.trimStart(u8, trimmed[ckw.len..], " \t");
            var e: usize = 0;
            while (e < rest.len and (std.ascii.isAlphanumeric(rest[e]) or rest[e] == '_')) : (e += 1) {}
            if (e > 0 and std.mem.eql(u8, rest[0..e], sym_name)) {
                const after = std.mem.trimStart(u8, rest[e..], " \t");
                if (std.mem.startsWith(u8, after, "=")) return true;
            }
        }
    }
    return false;
}

fn extractSpanFromLine(text: []const u8, decl_byte_start: usize, is_py: bool) []const u8 {
    if (is_py) {
        // Indentation-delimited block for Python `def` / `class`
        const first_nl = std.mem.indexOfScalarPos(u8, text, decl_byte_start, '\n') orelse return text[decl_byte_start..];
        const decl_line = text[decl_byte_start..first_nl];
        var base_indent: usize = 0;
        while (base_indent < decl_line.len and (decl_line[base_indent] == ' ' or decl_line[base_indent] == '\t')) : (base_indent += 1) {}
        var cur = first_nl + 1;
        while (cur < text.len) {
            const nl = std.mem.indexOfScalarPos(u8, text, cur, '\n') orelse text.len;
            const line = text[cur..nl];
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len > 0 and trimmed[0] != '#') {
                var ind: usize = 0;
                while (ind < line.len and (line[ind] == ' ' or line[ind] == '\t')) : (ind += 1) {}
                if (ind <= base_indent) return text[decl_byte_start..cur];
            }
            cur = nl + 1;
        }
        return text[decl_byte_start..];
    }

    // Brace-delimited block for Zig / Rust / Go / C / TS
    var depth: i32 = 0;
    var entered = false;
    var cur = decl_byte_start;
    while (cur < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, cur, '\n') orelse text.len;
        const line = text[cur..nl];
        const t = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, t, "//") and !std.mem.startsWith(u8, t, "\\\\")) {
            var j: usize = 0;
            while (j < line.len) : (j += 1) {
                const ch = line[j];
                if (ch == '/' and j + 1 < line.len and line[j + 1] == '/') break;
                if (ch == '"' or ch == '`') {
                    j += 1;
                    while (j < line.len and line[j] != ch) : (j += 1) {
                        if (line[j] == '\\') j += 1;
                    }
                } else if (ch == '\'') {
                    var e = j + 1;
                    if (e < line.len and line[e] == '\\') e += 2 else e += 1;
                    if (e < line.len and line[e] == '\'') j = e;
                } else if (ch == '{') {
                    depth += 1;
                    entered = true;
                } else if (ch == '}') {
                    depth -= 1;
                    if (entered and depth <= 0) return text[decl_byte_start..@min(nl + 1, text.len)];
                } else if (!entered and ch == ';') {
                    return text[decl_byte_start..@min(nl + 1, text.len)];
                }
            }
        }
        cur = nl + 1;
    }
    return text[decl_byte_start..];
}

fn findSymbolBodyInSource(text: []const u8, rel_path: []const u8, sym_qual: []const u8) ?[]const u8 {
    const is_py = std.mem.endsWith(u8, rel_path, ".py");
    var scope_text = text;
    var rem = sym_qual;
    while (std.mem.indexOfScalar(u8, rem, '.')) |dot| {
        const container = rem[0..dot];
        rem = rem[dot + 1 ..];
        scope_text = findSingleDeclInText(scope_text, container, is_py) orelse return null;
    }
    return findSingleDeclInText(scope_text, rem, is_py);
}

fn findSingleDeclInText(scope_text: []const u8, sym_name: []const u8, is_py: bool) ?[]const u8 {
    var cur: usize = 0;
    while (cur < scope_text.len) {
        const nl = std.mem.indexOfScalarPos(u8, scope_text, cur, '\n') orelse scope_text.len;
        const line = scope_text[cur..nl];
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (lineDeclaresSymbol(trimmed, sym_name)) {
            return extractSpanFromLine(scope_text, cur, is_py);
        }
        cur = nl + 1;
    }
    return null;
}

/// Checks a ", "-joined anchor list against `src`. Stale only when the anchors are
/// demonstrably about this repo (some cited file exists here) and something they cite
/// is gone: a file, a line past its end, a missing `file::Symbol`, or a code span found
/// in none of the cited files/symbol bodies.
pub fn checkAnchors(alloc: std.mem.Allocator, src: AnchorSource, anchors: []const u8) !AnchorCheck {
    var present: std.ArrayListUnmanaged([]const u8) = .empty;
    defer present.deinit(alloc);
    var present_labels: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (present_labels.items) |lbl| alloc.free(lbl);
        present_labels.deinit(alloc);
    }
    var gone: ?[]const u8 = null;
    var past_end: ?[]const u8 = null;
    var missing_sym: ?[]const u8 = null;

    const root_opt: ?[]const u8 = if (src.repoRoot) |rr| rr(src.ctx) else null;

    var toks = std.mem.splitSequence(u8, anchors, ", ");
    while (toks.next()) |raw| {
        const tok = std.mem.trim(u8, raw, " \t");
        const fa = parseFileAnchor(tok) orelse continue;
        const top = fa.path[0..std.mem.indexOfScalar(u8, fa.path, '/').?];
        if (!src.hasDir(src.ctx, alloc, top)) continue; // another repo's path
        const text = src.read(src.ctx, alloc, fa.path) orelse {
            if (gone == null) gone = try std.fmt.allocPrint(alloc, "{s} is gone", .{fa.path});
            continue;
        };

        if (fa.symbol) |sym_qual| {
            var sym_slice: ?[]const u8 = null;
            if (root_opt) |rpath| {
                if (lookupSymbolLinesInCodeDb(alloc, rpath, fa.path, sym_qual)) |span| {
                    sym_slice = sliceLines1Based(text, span.start, span.end);
                }
            }
            if (sym_slice == null) {
                sym_slice = findSymbolBodyInSource(text, fa.path, sym_qual);
            }
            if (sym_slice) |body_slice| {
                try present.append(alloc, body_slice);
                try present_labels.append(alloc, try std.fmt.allocPrint(alloc, "{s}::{s}", .{ fa.path, sym_qual }));
            } else {
                try present.append(alloc, text);
                try present_labels.append(alloc, try alloc.dupe(u8, fa.path));
                if (missing_sym == null) {
                    missing_sym = try std.fmt.allocPrint(alloc, "symbol `{s}` no longer in {s}", .{ sym_qual, fa.path });
                }
            }
            continue;
        }

        try present.append(alloc, text);
        try present_labels.append(alloc, try alloc.dupe(u8, fa.path));
        const lines = std.mem.count(u8, text, "\n") + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
        if (fa.max_line > lines and past_end == null) {
            past_end = try std.fmt.allocPrint(alloc, "{s} has {d} lines; cites line {d}", .{ fa.path, lines, fa.max_line });
        }
    }
    if (present.items.len == 0) return .unchecked;
    if (gone) |g| return .{ .stale = g };
    if (missing_sym) |ms| return .{ .stale = ms };
    if (past_end) |p| return .{ .stale = p };

    toks = std.mem.splitSequence(u8, anchors, ", ");
    while (toks.next()) |raw| {
        const tok = std.mem.trim(u8, raw, " \t");
        if (!isCodeAnchor(tok) or parseFileAnchor(tok) != null) continue;
        const found = for (present.items) |text| {
            if (std.mem.indexOf(u8, text, tok) != null) break true;
        } else false;
        if (!found) return .{ .stale = try std.fmt.allocPrint(alloc, "`{s}` no longer in {s}", .{ tok, present_labels.items[0] }) };
    }
    return .fresh;
}

/// AnchorSource over a repo directory on disk. Files are read up to 16 MB.
pub const DiskRepo = struct {
    root: []const u8,

    pub fn source(self: *const DiskRepo) AnchorSource {
        return .{ .ctx = self, .read = read, .hasDir = hasDir, .repoRoot = getRoot };
    }

    fn read(ctx: *const anyopaque, alloc: std.mem.Allocator, rel: []const u8) ?[]const u8 {
        const self: *const DiskRepo = @ptrCast(@alignCast(ctx));
        const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.root, rel }) catch return null;
        defer alloc.free(p);
        return readFileMax(alloc, p, 16 << 20) catch null;
    }

    fn hasDir(ctx: *const anyopaque, alloc: std.mem.Allocator, rel: []const u8) bool {
        const self: *const DiskRepo = @ptrCast(@alignCast(ctx));
        const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.root, rel }) catch return false;
        defer alloc.free(p);
        return fileExists(alloc, p);
    }

    fn getRoot(ctx: *const anyopaque) ?[]const u8 {
        const self: *const DiskRepo = @ptrCast(@alignCast(ctx));
        return if (self.root.len > 0) self.root else null;
    }
};

const FakeRepo = struct {
    fn read(_: *const anyopaque, _: std.mem.Allocator, rel: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, rel, "src/a.zig")) return "const x = 1;\nfn go() void {}\n";
        if (std.mem.eql(u8, rel, "src/moved.zig")) return
        \\// 10 lines of refactored preamble added above Buffer
        \\const pad1 = 1;
        \\const pad2 = 2;
        \\const pad3 = 3;
        \\pub const Buffer = struct {
        \\    pub fn writeAll(self: *Buffer, bytes: []const u8) void {
        \\        _ = self;
        \\        std.mem.doNotOptimizeAway(bytes);
        \\    }
        \\    pub fn reset(self: *Buffer) void {
        \\        _ = self;
        \\    }
        \\};
        \\pub fn helperOutside() void {
        \\    const legacy_call = oldFlag();
        \\    _ = legacy_call;
        \\}
        ;
        return null;
    }
    fn hasDir(_: *const anyopaque, _: std.mem.Allocator, rel: []const u8) bool {
        return std.mem.eql(u8, rel, "src");
    }
};

test "scar anchors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake = AnchorSource{ .ctx = &arena, .read = FakeRepo.read, .hasDir = FakeRepo.hasDir };
    try std.testing.expect((try checkAnchors(a, fake, "src/a.zig:2, fn go()")) == .fresh);
    try std.testing.expect((try checkAnchors(a, fake, "themes/b.zig:9, if (x)")) == .unchecked);
    try std.testing.expect((try checkAnchors(a, fake, "if (x)")) == .unchecked);
    try std.testing.expectEqualStrings("src/a.zig has 2 lines; cites line 5", (try checkAnchors(a, fake, "src/a.zig:1-5")).stale);
    try std.testing.expectEqualStrings("`if (!flag)` no longer in src/a.zig", (try checkAnchors(a, fake, "src/a.zig, if (!flag)")).stale);
    try std.testing.expectEqualStrings("src/gone.zig is gone", (try checkAnchors(a, fake, "src/a.zig, src/gone.zig:3")).stale);
    try std.testing.expect((try checkAnchors(a, fake, "src/a.zig, u64_(cAdd(...))")) == .fresh);
}

test "scar symbol anchors survive line shifts and detect renamed/deleted symbols or removed spans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake = AnchorSource{ .ctx = &arena, .read = FakeRepo.read, .hasDir = FakeRepo.hasDir };

    // 1. Moved symbol + matching code span inside symbol body stays fresh
    try std.testing.expect((try checkAnchors(a, fake, "src/moved.zig::Buffer.writeAll, doNotOptimizeAway(bytes)")) == .fresh);
    try std.testing.expect((try checkAnchors(a, fake, "src/moved.zig::helperOutside, oldFlag()")) == .fresh);

    // 2. Renamed or deleted method/function flips to stale
    try std.testing.expectEqualStrings(
        "symbol `Buffer.flush` no longer in src/moved.zig",
        (try checkAnchors(a, fake, "src/moved.zig::Buffer.flush")).stale,
    );
    try std.testing.expectEqualStrings(
        "symbol `deletedFn` no longer in src/moved.zig",
        (try checkAnchors(a, fake, "src/moved.zig::deletedFn")).stale,
    );

    // 3. Code span removed from `Buffer.writeAll` (even though `oldFlag()` still exists elsewhere in `src/moved.zig`!) flips to stale
    try std.testing.expectEqualStrings(
        "`oldFlag()` no longer in src/moved.zig::Buffer.writeAll",
        (try checkAnchors(a, fake, "src/moved.zig::Buffer.writeAll, oldFlag()")).stale,
    );
}

pub fn writeFile(alloc: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    const path_z = try cStr(alloc, path);
    defer alloc.free(path_z);
    const fd = c.open(path_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(u16, 0o644));
    if (fd < 0) return error.WriteFailed;
    defer _ = c.close(fd);
    var written: usize = 0;
    while (written < content.len) {
        const n = c.write(fd, content[written..].ptr, content.len - written);
        if (n <= 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

/// Creates `path` and any missing parent directories (`mkdir -p` semantics, mode `0o755`).
pub fn ensureDirRecursive(alloc: std.mem.Allocator, path: []const u8) !void {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return;

    var idx: usize = if (trimmed[0] == '/') 1 else 0;
    while (idx <= trimmed.len) : (idx += 1) {
        if (idx == trimmed.len or trimmed[idx] == '/') {
            const sub = trimmed[0..idx];
            if (sub.len == 0) continue;
            if (!fileExists(alloc, sub)) {
                const sub_z = try cStr(alloc, sub);
                defer alloc.free(sub_z);
                _ = c.mkdir(sub_z.ptr, 0o755);
            }
        }
    }
}

/// Writes `content` to a temporary file beside `path`, then renames it over `path`, so a reader
/// sees the old file or the new one, never a half-written one.
pub fn writeFileAtomic(alloc: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    const tmp = try std.fmt.allocPrint(alloc, "{s}.tmp-{d}", .{ path, c.getpid() });
    defer alloc.free(tmp);
    try writeFile(alloc, tmp, content);
    const tmp_z = try cStr(alloc, tmp);
    defer alloc.free(tmp_z);
    const path_z = try cStr(alloc, path);
    defer alloc.free(path_z);
    if (c.rename(tmp_z.ptr, path_z.ptr) != 0) {
        _ = c.unlink(tmp_z.ptr);
        return error.RenameFailed;
    }
}

/// The backticked spans of `text`, joined with ", " (the form the pitfalls table stores anchors in).
pub fn backtickSpans(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, text, pos, '`')) |b1| {
        const b2 = std.mem.findScalarPos(u8, text, b1 + 1, '`') orelse break;
        if (b2 > b1 + 1) {
            if (out.items.len > 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, text[b1 + 1 .. b2]);
        }
        pos = b2 + 1;
    }
    return out.toOwnedSlice(alloc);
}

test "writeFileAtomic, ensureDirRecursive and backtickSpans" {
    const alloc = std.testing.allocator;
    const p = "/tmp/gr0b_atomic_test.txt";
    try writeFileAtomic(alloc, p, "one");
    try writeFileAtomic(alloc, p, "two");
    const got = (try readFileMax(alloc, p, 64)).?;
    defer alloc.free(got);
    try std.testing.expectEqualStrings("two", got);
    _ = c.unlink(p);

    const nested_dir = "/tmp/gr0b_mkdir_p_test/a/b";
    try ensureDirRecursive(alloc, nested_dir);
    try std.testing.expect(fileExists(alloc, nested_dir));

    const spans = try backtickSpans(alloc, "a `src/x.zig:3` b `if (y)` c ``");
    defer alloc.free(spans);
    try std.testing.expectEqualStrings("src/x.zig:3, if (y)", spans);
}

/// 'DR-193' -> 'decision:DR-193', '2026-10-29_06-40' -> 'session:...', a path -> 'file:...';
/// already-prefixed IDs pass through. Shared by `gr0b graph traverse` and MCP gr0b_kg_traverse.
pub fn normalizeEntityId(alloc: std.mem.Allocator, raw_id: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, raw_id, " \t\r\n");
    if (std.mem.findScalar(u8, s, ':')) |colon_idx| {
        const prefix = s[0..colon_idx];
        const rest = s[colon_idx + 1 ..];
        if (std.ascii.eqlIgnoreCase(prefix, "decision")) {
            if (rest.len >= 3 and (std.ascii.eqlIgnoreCase(rest[0..3], "dr-"))) {
                var digits_end: usize = 3;
                while (digits_end < rest.len and std.ascii.isDigit(rest[digits_end])) : (digits_end += 1) {}
                if (digits_end > 3) {
                    return try std.fmt.allocPrint(alloc, "decision:DR-{s}", .{rest[3..digits_end]});
                }
            }
        }
        return try alloc.dupe(u8, s);
    }

    if (s.len >= 3 and std.ascii.eqlIgnoreCase(s[0..3], "dr-")) {
        var all_digits = true;
        for (s[3..]) |ch| {
            if (!std.ascii.isDigit(ch)) {
                all_digits = false;
                break;
            }
        }
        if (all_digits and s.len > 3) {
            return try std.fmt.allocPrint(alloc, "decision:DR-{s}", .{s[3..]});
        }
    }

    if (s.len >= 11 and
        std.ascii.isDigit(s[0]) and std.ascii.isDigit(s[1]) and std.ascii.isDigit(s[2]) and std.ascii.isDigit(s[3]) and
        s[4] == '-' and
        std.ascii.isDigit(s[5]) and std.ascii.isDigit(s[6]) and
        s[7] == '-' and
        std.ascii.isDigit(s[8]) and std.ascii.isDigit(s[9]) and
        (s[10] == '_' or s[10] == '-'))
    {
        return try std.fmt.allocPrint(alloc, "session:{s}", .{s});
    }

    if (std.mem.findScalar(u8, s, '/') != null or std.mem.findScalar(u8, s, '.') != null) {
        return try std.fmt.allocPrint(alloc, "file:{s}", .{s});
    }

    return try alloc.dupe(u8, s);
}

pub const version = "0.4.0";
/// The commit this binary was built from ("217e48f", "217e48f-dirty", or "unknown").
pub const git_sha: []const u8 = @import("build_info").git_sha;
// Exported so it survives into every Mach-O and ELF binary, where `gr0b doctor` reads it from the file.
pub const build_stamp = ("gr0b-build-sha:" ++ git_sha ++ "\x00").*;
comptime {
    @export(&build_stamp, .{ .name = "gr0b_build_stamp" });
}

/// The build stamp inside a gr0b binary file, or null if it predates stamps or can't be read.
pub fn readBuildStamp(alloc: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const bytes = (readFileMax(alloc, path, 32 * 1024 * 1024) catch null) orelse return null;
    defer alloc.free(bytes);
    const tag = "gr0b-build-sha:";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, from, tag)) |i| {
        from = i + tag.len;
        const rest = bytes[from..];
        const end = std.mem.indexOfScalar(u8, rest, 0) orelse break;
        // The tag literal in this very function also sits in the binary, followed by NUL.
        if (end == 0 or end > 40) continue;
        return try alloc.dupe(u8, rest[0..end]);
    }
    return null;
}

test "readBuildStamp finds the stamp, not the bare tag" {
    const alloc = std.testing.allocator;
    const path = "/tmp/test_gr0b_build_stamp.bin";
    try writeFile(alloc, path, "junk gr0b-build-sha:\x00 more gr0b-build-sha:abc1234-dirty\x00 tail");
    defer {
        const z = cStr(alloc, path) catch unreachable;
        defer alloc.free(z);
        _ = c.unlink(z.ptr);
    }
    const got = (try readBuildStamp(alloc, path)).?;
    defer alloc.free(got);
    try std.testing.expectEqualStrings("abc1234-dirty", got);
}

const darwin_exec = struct {
    extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
};

fn selfExecutablePath(real: *[c.PATH_MAX]u8) ?[]const u8 {
    if (comptime is_darwin) {
        var raw: [c.PATH_MAX]u8 = undefined;
        var raw_len: u32 = @intCast(raw.len);
        if (darwin_exec._NSGetExecutablePath(&raw, &raw_len) == 0) {
            if (c.realpath(@ptrCast(&raw), real)) |self_z| {
                return std.mem.span(self_z);
            }
        }
        return null;
    }
    if (comptime is_linux) {
        const n = c.linux_fs.readlink("/proc/self/exe", real, real.len - 1);
        if (n > 0 and @as(usize, @intCast(n)) < real.len) {
            real[@intCast(n)] = 0;
            return real[0..@intCast(n)];
        }
    }
    return null;
}

/// Path of a gr0b binary: next to the running executable when it is there, so a dev build in
/// zig-out/bin runs its own siblings; otherwise ~/.local/bin/<name>.
pub fn binaryPath(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var real: [c.PATH_MAX]u8 = undefined;
    if (selfExecutablePath(&real)) |self| {
        if (std.fs.path.dirname(self)) |dir| {
            const cand = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
            const cand_z = try cStr(alloc, cand);
            defer alloc.free(cand_z);
            var st: c.struct_stat = undefined;
            if (c.stat(cand_z.ptr, &st) == 0 and (st.st_mode & 0o111) != 0) return cand;
            alloc.free(cand);
        }
    }
    const home = try getEnvHome(alloc);
    defer alloc.free(home);
    return std.fmt.allocPrint(alloc, "{s}/.local/bin/{s}", .{ home, name });
}

test "binaryPath falls back to ~/.local/bin for a name with no sibling" {
    const p = try binaryPath(std.testing.allocator, "no-such-gr0b-binary");
    defer std.testing.allocator.free(p);
    try std.testing.expect(std.mem.endsWith(u8, p, "/.local/bin/no-such-gr0b-binary"));
}

pub fn fileExists(alloc: std.mem.Allocator, path: []const u8) bool {
    const path_z = cStr(alloc, path) catch return false;
    defer alloc.free(path_z);
    var st: c.struct_stat = undefined;
    return c.stat(path_z.ptr, &st) == 0;
}

pub fn nextDrId(alloc: std.mem.Allocator, decisions_dir: []const u8) ![]const u8 {
    const dir_z = try cStr(alloc, decisions_dir);
    defer alloc.free(dir_z);
    _ = c.mkdir(dir_z.ptr, 0o755);
    var max_num: u32 = 0;
    if (c.opendir(dir_z.ptr)) |dirp| {
        defer _ = c.closedir(dirp);
        while (c.readdir(dirp)) |entry| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.d_name)), 0);
            if (name.len >= 3 and (std.mem.startsWith(u8, name, "DR-") or std.mem.startsWith(u8, name, "dr-"))) {
                var num: u32 = 0;
                var has_digits = false;
                for (name[3..]) |ch| {
                    if (ch >= '0' and ch <= '9') {
                        num = num * 10 + (ch - '0');
                        has_digits = true;
                    } else {
                        break;
                    }
                }
                if (has_digits and num > max_num) {
                    max_num = num;
                }
            }
        }
    }
    return try std.fmt.allocPrint(alloc, "DR-{d:0>3}", .{max_num + 1});
}

/// Spawns `bin_path` with `argv` directly via `pipe` + `fork` + `dup2` + `execv` (zero `/bin/sh`)
/// and streams all stdout + stderr into `out`.
pub fn runArgvCapture(
    alloc: std.mem.Allocator,
    bin_path: []const u8,
    argv: []const []const u8,
    out: *OutputBuffer,
) !c_int {
    const bin_z = try cStr(alloc, bin_path);
    defer alloc.free(bin_z);

    var c_args = try alloc.alloc(?[*:0]const u8, argv.len + 1);
    defer {
        for (0..argv.len) |i| {
            if (c_args[i]) |p| {
                const slice = std.mem.span(p);
                alloc.free(slice.ptr[0 .. slice.len + 1]);
            }
        }
        alloc.free(c_args);
    }
    for (argv, 0..) |arg, i| {
        const az = try cStr(alloc, arg);
        c_args[i] = az.ptr;
    }
    c_args[argv.len] = null;
    const argv_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(c_args.ptr);

    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
        return error.ForkFailed;
    }
    if (pid == 0) {
        _ = c.close(fds[0]);
        _ = c.dup2(fds[1], 1);
        _ = c.dup2(fds[1], 2);
        _ = c.close(fds[1]);
        _ = c.execv(bin_z.ptr, argv_ptr);
        c._exit(127);
    }

    _ = c.close(fds[1]);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fds[0], &buf, buf.len);
        if (n <= 0) break;
        try out.writeAll(buf[0..@intCast(n)]);
    }
    _ = c.close(fds[0]);

    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    return status;
}

// ── Shared Code-Graph & String Primitives (Wave 2 Spine) ────────────────────

pub const GRAPH_NONE: u32 = std.math.maxInt(u32);
pub const GraphChain = []const []const u8;
pub const GraphKeyBuf = [384]u8;

pub const GraphSymbol = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    rel_path: []const u8,
    line_start: usize,
    line_end: usize,
    signature: []const u8,
    doc: []const u8,
    terms: []const u8 = "",
};

pub const GraphEdge = struct {
    caller: []const u8,
    relation: []const u8,
    callee: []const u8,
    rel_path: []const u8,
    line: usize,
    confidence: []const u8,
};

pub fn scopeKey(a: std.mem.Allocator, scope: u32, name: []const u8) ![]const u8 {
    const k = try a.alloc(u8, 4 + name.len);
    std.mem.writeInt(u32, k[0..4], scope, .little);
    @memcpy(k[4..], name);
    return k;
}

pub fn lookupScopeKey(buf: *GraphKeyBuf, scope: u32, name: []const u8) []const u8 {
    if (name.len > buf.len - 4) return "\xff\xff\xff\xff\xff";
    std.mem.writeInt(u32, buf[0..4], scope, .little);
    @memcpy(buf[4 .. 4 + name.len], name);
    return buf[0 .. 4 + name.len];
}

pub fn putFirstScopeVal(comptime V: type, a: std.mem.Allocator, map: *std.StringHashMapUnmanaged(V), scope: u32, name: []const u8, val: V) !void {
    const gop = try map.getOrPut(a, try scopeKey(a, scope, name));
    if (!gop.found_existing) gop.value_ptr.* = val;
}

pub fn inStrList(list: []const []const u8, s: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, s, item)) return true;
    return false;
}

pub fn collapseSignatureWs(a: std.mem.Allocator, s: []const u8, max_len: usize, strip_line_comments: bool) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var prev_ws = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (strip_line_comments and s[i] == '/' and i + 1 < s.len and s[i + 1] == '/') {
            while (i < s.len and s[i] != '\n') : (i += 1) {}
            if (!prev_ws and out.items.len > 0) {
                try out.append(a, ' ');
                prev_ws = true;
            }
            continue;
        }
        const ws = s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == '\r';
        if (ws) {
            if (!prev_ws and out.items.len > 0) try out.append(a, ' ');
            prev_ws = true;
        } else {
            try out.append(a, s[i]);
            prev_ws = false;
        }
        if (out.items.len >= max_len) break;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return out.toOwnedSlice(a);
}

pub fn sortDedupSpaceJoined(a: std.mem.Allocator, items: [][]const u8) ![]const u8 {
    if (items.len == 0) return "";
    std.mem.sort([]const u8, items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var prev: []const u8 = "";
    for (items) |t| {
        if (t.len == 0 or std.mem.eql(u8, t, prev)) continue;
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, t);
        prev = t;
    }
    return out.toOwnedSlice(a);
}

// ── Shared Prefix/Suffix, Stream & DR Helpers (Wave 3 Spine) ────────────────

pub fn hasPrefixAny(s: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| if (std.mem.startsWith(u8, s, p)) return true;
    return false;
}

pub fn hasSuffixAny(s: []const u8, suffixes: []const []const u8) bool {
    for (suffixes) |sfx| if (std.mem.endsWith(u8, s, sfx)) return true;
    return false;
}

pub fn inStrListIgnoreCase(list: []const []const u8, s: []const u8) bool {
    for (list) |item| if (std.ascii.eqlIgnoreCase(s, item)) return true;
    return false;
}

pub fn writeStreamOrDebug(io: ?std.Io, is_err: bool, bytes: []const u8) !void {
    if (io) |real_io| {
        const f = if (is_err) std.Io.File.stderr() else std.Io.File.stdout();
        try f.writeStreamingAll(real_io, bytes);
    } else {
        std.debug.print("{s}", .{bytes});
    }
}

pub fn extractDrId(text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "DR-", "dr-" }) |prefix| {
        if (std.mem.indexOf(u8, text, prefix)) |idx| {
            const after = text[idx + 3 ..];
            var end_d: usize = 0;
            while (end_d < after.len and std.ascii.isDigit(after[end_d])) : (end_d += 1) {}
            if (end_d > 0 and end_d <= 8) return text[idx .. idx + 3 + end_d];
        }
    }
    return null;
}

pub fn extractUpperDrId(buf: *[16]u8, text: []const u8) ?[]const u8 {
    const raw = extractDrId(text) orelse return null;
    if (raw.len > buf.len) return null;
    return std.ascii.upperString(buf[0..raw.len], raw);
}

// ── Shared Session, Path & Clip Helpers (Wave 4 Spine) ──────────────────────

pub fn isBenignNone(raw: []const u8, allow_clean: bool) bool {
    var s = std.mem.trim(u8, raw, " \t\r-*");
    if (s.len == 0) return true;
    if (s.len >= 2 and s[0] == '(' and s[s.len - 1] == ')') s = std.mem.trim(u8, s[1 .. s.len - 1], " \t");
    const bare = std.mem.trimEnd(u8, s, ".;:");
    if (allow_clean and std.ascii.eqlIgnoreCase(bare, "clean")) return true;
    return inStrListIgnoreCase(&.{ "none", "n/a", "nil" }, bare) or
        std.ascii.startsWithIgnoreCase(bare, "none ") or
        std.ascii.startsWithIgnoreCase(bare, "none—") or
        std.ascii.startsWithIgnoreCase(bare, "none-") or
        std.ascii.startsWithIgnoreCase(bare, "none(");
}

pub fn collapseClip(alloc: std.mem.Allocator, s: []const u8, max_bytes: usize, suffix: []const u8) ![]const u8 {
    var collapsed: std.ArrayListUnmanaged(u8) = .empty;
    defer collapsed.deinit(alloc);
    var prev_ws = true;
    for (s) |b| {
        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
            if (!prev_ws) {
                try collapsed.append(alloc, ' ');
                prev_ws = true;
            }
        } else {
            try collapsed.append(alloc, b);
            prev_ws = false;
        }
    }
    const trimmed = std.mem.trim(u8, collapsed.items, " ");
    if (trimmed.len <= max_bytes) return try alloc.dupe(u8, trimmed);
    var cut_limit = if (max_bytes > suffix.len) max_bytes - suffix.len else max_bytes -| 1;
    while (cut_limit > 0 and (trimmed[cut_limit] & 0xC0) == 0x80) : (cut_limit -= 1) {}
    var cut_pos = cut_limit;
    while (cut_pos > 0 and trimmed[cut_pos] != ' ') : (cut_pos -= 1) {}
    if (cut_pos == 0) cut_pos = cut_limit;
    return try std.fmt.allocPrint(alloc, "{s}{s}", .{ trimmed[0..cut_pos], suffix });
}

pub fn stripHomeRel(alloc: std.mem.Allocator, home_dir: []const u8, path: []const u8) ?[]const u8 {
    const clean = std.mem.trimEnd(u8, path, "/");
    const clean_home = std.mem.trimEnd(u8, home_dir, "/");
    if (clean_home.len <= 1) return null;
    if (clean.len > clean_home.len + 1 and std.mem.startsWith(u8, clean, clean_home) and clean[clean_home.len] == '/') {
        return clean[clean_home.len + 1 ..];
    }
    const hz = cStr(alloc, clean_home) catch return null;
    defer alloc.free(hz);
    var rbuf: [c.PATH_MAX]u8 = undefined;
    if (c.realpath(hz.ptr, &rbuf)) |rp| {
        const real_home = std.mem.span(rp);
        if (clean.len > real_home.len + 1 and std.mem.startsWith(u8, clean, real_home) and clean[real_home.len] == '/') {
            return clean[real_home.len + 1 ..];
        }
    }
    return null;
}

test "cStr sentinel and equality" {
    const alloc = std.testing.allocator;
    const s = "hello gr0b";
    const res = try cStr(alloc, s);
    defer alloc.free(res);
    try std.testing.expectEqualStrings(s, res);
    try std.testing.expectEqual(@as(u8, 0), res[res.len]);
}

test "OutputBuffer operations" {
    const alloc = std.testing.allocator;
    var buf = OutputBuffer{ .alloc = alloc };
    defer buf.deinit();

    try buf.writeAll("item: ");
    try buf.print("count={d}, name={s}\n", .{ 42, "test" });
    try buf.writeByte('!');

    try std.testing.expectEqualStrings("item: count=42, name=test\n!", buf.list.items);
}

test "getEnvHome returns non-empty path" {
    const alloc = std.testing.allocator;
    const home = try getEnvHome(alloc);
    defer alloc.free(home);
    try std.testing.expect(home.len > 0);
}

test "sqlite bindings: in-memory exec, bind, and colText" {
    const alloc = std.testing.allocator;
    var db: ?*c.sqlite3 = null;
    const rc = c.sqlite3_open(":memory:", &db);
    try std.testing.expectEqual(c.SQLITE_OK, rc);
    defer _ = c.sqlite3_close(db);

    const ddl =
        \\CREATE TABLE test_nodes (
        \\    id INTEGER PRIMARY KEY,
        \\    name TEXT NOT NULL,
        \\    score REAL
        \\);
    ;
    try execSql(db, ddl);

    // Prepare insert
    const insert_sql = "INSERT INTO test_nodes (id, name, score) VALUES (?, ?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, insert_sql.ptr, @intCast(insert_sql.len), &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);

    _ = c.sqlite3_bind_int64(stmt, 1, 101);
    bindText(stmt, 2, "alpha_node");
    _ = c.sqlite3_bind_double(stmt, 3, 99.5);
    try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(stmt));

    // Query back
    const query_sql = "SELECT id, name, score FROM test_nodes WHERE id = 101;";
    var q_stmt: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, query_sql.ptr, @intCast(query_sql.len), &q_stmt, null));
    defer _ = c.sqlite3_finalize(q_stmt);

    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(q_stmt));
    try std.testing.expectEqual(@as(i64, 101), c.sqlite3_column_int64(q_stmt, 0));
    try std.testing.expectEqualStrings("alpha_node", colText(q_stmt, 1));
    try std.testing.expectEqual(@as(f64, 99.5), c.sqlite3_column_double(q_stmt, 2));
    _ = alloc;
}

test "readFileMax, writeFile, and fileExists" {
    const alloc = std.testing.allocator;
    const test_path = "/tmp/gr0b_common_test_fixture.txt";

    // Clean up if already exists
    const test_path_z = try cStr(alloc, test_path);
    defer alloc.free(test_path_z);
    _ = c.unlink(test_path_z.ptr);

    try std.testing.expect(!fileExists(alloc, test_path));

    const content = "Gr0b bare-metal Zig 0.17.0 common module verification test payload.";
    try writeFile(alloc, test_path, content);
    try std.testing.expect(fileExists(alloc, test_path));

    const read_content = try readFileMax(alloc, test_path, 4096);
    try std.testing.expect(read_content != null);
    defer alloc.free(read_content.?);
    try std.testing.expectEqualStrings(content, read_content.?);

    _ = c.unlink(test_path_z.ptr);
    try std.testing.expect(!fileExists(alloc, test_path));
}

test "runArgvCapture captures stdout without shell interpretation" {
    const alloc = std.testing.allocator;
    var out = OutputBuffer{ .alloc = alloc };
    defer out.deinit();

    const argv = [_][]const u8{ "/bin/echo", "-n", "hello $HOME `whoami` 'quote'" };
    const status = try runArgvCapture(alloc, "/bin/echo", &argv, &out);
    try std.testing.expectEqual(@as(c_int, 0), status);
    try std.testing.expectEqualStrings("hello $HOME `whoami` 'quote'", out.list.items);
}

test "nextDrId increments past highest DR number" {
    const alloc = std.testing.allocator;
    const tmp_dir = "/tmp/gr0b_next_dr_test";
    const tmp_dir_z = try cStr(alloc, tmp_dir);
    defer alloc.free(tmp_dir_z);
    _ = c.mkdir(tmp_dir_z.ptr, 0o755);

    const f1 = "/tmp/gr0b_next_dr_test/DR-009-first.md";
    const f2 = "/tmp/gr0b_next_dr_test/DR-042-second.md";
    try writeFile(alloc, f1, "---\nid: DR-009\n---\n");
    try writeFile(alloc, f2, "---\nid: DR-042\n---\n");
    defer {
        if (cStr(alloc, f1)) |z| {
            _ = c.unlink(z.ptr);
            alloc.free(z);
        } else |_| {}
        if (cStr(alloc, f2)) |z| {
            _ = c.unlink(z.ptr);
            alloc.free(z);
        } else |_| {}
    }

    const next_id = try nextDrId(alloc, tmp_dir);
    defer alloc.free(next_id);
    try std.testing.expectEqualStrings("DR-043", next_id);
}

test "Spine primitives: SqlStmt, queryScalarInt, writeJsonStr, and splitFrontmatter" {
    const alloc = std.testing.allocator;
    var db: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    try execSql(db, "CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER);");

    var ins = try SqlStmt.prepare(db, "INSERT INTO kv (k, v) VALUES (?1, ?2);");
    defer ins.deinit();
    ins.bindStr(1, "alpha");
    ins.bindInt(2, 77);
    try std.testing.expect(ins.stepDone());
    ins.reset();
    ins.bindStr(1, "beta");
    ins.bindInt(2, 23);
    try std.testing.expect(ins.stepDone());

    try std.testing.expectEqual(@as(i64, 100), queryScalarInt(db, "SELECT SUM(v) FROM kv;", 0));

    var jb = OutputBuffer{ .alloc = alloc };
    defer jb.deinit();
    try jb.writeJsonStr("a\"b\nc");
    try std.testing.expectEqualStrings("\"a\\\"b\\nc\"", jb.list.items);

    const sp = splitFrontmatter("---\nstatus: accepted\n---\nBody line\n");
    try std.testing.expectEqualStrings("status: accepted\n", sp.frontmatter);
    try std.testing.expectEqualStrings("Body line\n", sp.body);
}

test "Wave 2 graph Spine primitives: scopeKey, collapseSignatureWs, sortDedupSpaceJoined, inStrList" {
    const alloc = std.testing.allocator;
    const k = try scopeKey(alloc, 42, "parseFile");
    defer alloc.free(k);
    var kb: GraphKeyBuf = undefined;
    try std.testing.expectEqualSlices(u8, k, lookupScopeKey(&kb, 42, "parseFile"));

    const sig = try collapseSignatureWs(alloc, "pub fn foo(\n  a: u32, // note\n  b: u32\n) void", 200, true);
    defer alloc.free(sig);
    try std.testing.expectEqualStrings("pub fn foo( a: u32, b: u32 ) void", sig);

    var words = [_][]const u8{ "zeta", "alpha", "zeta", "beta" };
    const joined = try sortDedupSpaceJoined(alloc, &words);
    defer alloc.free(joined);
    try std.testing.expectEqualStrings("alpha beta zeta", joined);

    try std.testing.expect(inStrList(&.{ "u8", "u32", "usize" }, "u32"));
    try std.testing.expect(!inStrList(&.{ "u8", "u32", "usize" }, "f64"));
}

test "Wave 4 Spine primitives: isBenignNone, collapseClip, stripHomeRel, writeJsonField" {
    const alloc = std.testing.allocator;
    try std.testing.expect(isBenignNone("- (none.)", false));
    try std.testing.expect(isBenignNone("none — verified", false));
    try std.testing.expect(isBenignNone("clean", true));
    try std.testing.expect(!isBenignNone("clean", false));
    try std.testing.expect(!isBenignNone("hardcoded timeout", true));

    const clipped = try collapseClip(alloc, "  alpha   beta\n\tgamma delta epsilon  ", 22, " ...");
    defer alloc.free(clipped);
    try std.testing.expectEqualStrings("alpha beta gamma ...", clipped);
    try std.testing.expect(clipped.len <= 22);

    try std.testing.expectEqualStrings("Desktop/gr0b", stripHomeRel(alloc, "/Users/dev", "/Users/dev/Desktop/gr0b/").?);
    try std.testing.expect(stripHomeRel(alloc, "/Users/dev", "/Users/dev_other/gr0b") == null);

    var jb = OutputBuffer{ .alloc = alloc };
    defer jb.deinit();
    try jb.writeJsonField("{\"k\": ", "v");
    try std.testing.expectEqualStrings("{\"k\": \"v\"", jb.list.items);
}
