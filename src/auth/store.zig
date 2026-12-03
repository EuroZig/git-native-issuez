//! The tokens `git issue auth login` saves: `credentials.zon` in the
//! user's local configuration folder (`git-issue/`, beside the TUI's
//! `tui.zon`, userdir.zig), readable by the user only. One entry per host
//! and login.
//!
//! The bytes API (`parse`, `write`, `put`, `remove`, `find`) is apart
//! from the file (`path`, `load`, `save`), so a GUI can keep the entries
//! in its own keychain.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const userdir = @import("../userdir.zig");

/// What kind of token: a personal access token. Room for OAuth's later
/// (an expiry, a refresh token), without a new format.
pub const Kind = enum { pat };

pub const Entry = struct {
    /// As a repository names it: `github.com`, `git.example.com:3000/sub`.
    host: []const u8,
    /// The account, as the forge's `GET /user` names it.
    login: []const u8 = "",
    token: []const u8,
    kind: Kind = .pat,
    /// What the forge says the token may do; empty when it doesn't say.
    scopes: []const []const u8 = &.{},
    /// When it was saved, seconds since 1970.
    saved: i64 = 0,
};

pub const File = struct {
    version: u32 = 1,
    entries: []const Entry = &.{},
};

pub const ParseError = error{ Malformed, OutOfMemory };

pub fn parse(arena: Allocator, bytes: []const u8) ParseError!File {
    const source = try arena.dupeSentinel(u8, bytes, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(File, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
}

const header =
    \\// git issue auth: tokens for GitHub, Gitea and Forgejo, saved by
    \\// `git issue auth login`. Keep this file private; `git issue auth
    \\// logout` removes an entry.
    \\
;

pub fn write(file: File, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(header);
    try std.zon.stringify.serialize(file, .{}, w);
    try w.writeByte('\n');
}

/// The entry for `host`: the one for `login` when given, else the first.
pub fn find(file: File, host: []const u8, login: ?[]const u8) ?Entry {
    for (file.entries) |e| {
        if (!std.ascii.eqlIgnoreCase(e.host, host)) continue;
        if (login) |l| if (!std.mem.eql(u8, e.login, l)) continue;
        return e;
    }
    return null;
}

/// `entry` first, in place of the one for its host and login.
pub fn put(arena: Allocator, file: File, entry: Entry) Allocator.Error!File {
    var out: std.ArrayList(Entry) = .empty;
    try out.append(arena, entry);
    for (file.entries) |e| {
        if (std.ascii.eqlIgnoreCase(e.host, entry.host) and std.mem.eql(u8, e.login, entry.login))
            continue;
        try out.append(arena, e);
    }
    return .{ .version = file.version, .entries = out.items };
}

/// Without the entries for `host` (only `login`'s when given); `removed`
/// counts them.
pub fn remove(
    arena: Allocator,
    file: File,
    host: []const u8,
    login: ?[]const u8,
    removed: *usize,
) Allocator.Error!File {
    var out: std.ArrayList(Entry) = .empty;
    removed.* = 0;
    for (file.entries) |e| {
        const same_host = std.ascii.eqlIgnoreCase(e.host, host);
        const same_login = if (login) |l| std.mem.eql(u8, e.login, l) else true;
        if (same_host and same_login) {
            removed.* += 1;
            continue;
        }
        try out.append(arena, e);
    }
    return .{ .version = file.version, .entries = out.items };
}

/// `<config>/git-issue/credentials.zon`; `GIT_ISSUE_CREDENTIALS` names
/// another file. Null without a folder.
pub fn path(
    arena: Allocator,
    environ: *const std.process.Environ.Map,
) Allocator.Error!?[]const u8 {
    if (environ.get("GIT_ISSUE_CREDENTIALS")) |p| if (p.len > 0) return p;
    return userdir.configFile(arena, environ, "credentials.zon");
}

pub const LoadError = error{
    /// Others may read it (group or world bits): not used until fixed.
    TooOpen,
    Malformed,
    Unreadable,
    Canceled,
    OutOfMemory,
};

const max_bytes = 1024 * 1024;

/// The file's entries; none when there is no file.
pub fn load(io: Io, arena: Allocator, file_path: []const u8) LoadError!File {
    const cwd = Io.Dir.cwd();
    const f = cwd.openFile(io, file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.Canceled => return error.Canceled,
        else => return error.Unreadable,
    };
    defer f.close(io);
    if (comptime Io.File.Permissions.has_executable_bit) {
        const st = f.stat(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.Unreadable,
        };
        if (st.permissions.toMode() & 0o077 != 0) return error.TooOpen;
    }
    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    const bytes = r.interface.allocRemaining(arena, .limited(max_bytes)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unreadable,
        };
    return parse(arena, bytes);
}

pub const SaveError = error{ Unwritable, Canceled, OutOfMemory };

/// Whole or not at all, readable by the user only: a temporary file
/// made 0600 in a folder made 0700, renamed over the old one.
pub fn save(io: Io, arena: Allocator, file_path: []const u8, file: File) SaveError!void {
    var out: Io.Writer.Allocating = .init(arena);
    write(file, &out.writer) catch return error.OutOfMemory;
    const cwd = Io.Dir.cwd();
    const private_dir: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit)
        .fromMode(0o700)
    else
        .default_dir;
    const private_file: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit)
        .fromMode(0o600)
    else
        .default_file;
    if (std.fs.path.dirname(file_path)) |dir|
        _ = cwd.createDirPathStatus(io, dir, private_dir) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.Unwritable,
        };
    var suffix: [8]u8 = undefined;
    io.random(&suffix);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp-{x}", .{ file_path, suffix });
    const options: Io.Dir.CreateFileOptions = .{ .exclusive = true, .permissions = private_file };
    const f = cwd.createFile(io, tmp, options) catch |err|
        switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.Unwritable,
        };
    var ok = false;
    defer if (!ok) cwd.deleteFile(io, tmp) catch {};
    {
        defer f.close(io);
        // The umask can't widen 0600, but an old file's mode isn't ours.
        if (comptime Io.File.Permissions.has_executable_bit)
            f.setPermissions(io, private_file) catch return error.Unwritable;
        f.writeStreamingAll(io, out.written()) catch return error.Unwritable;
        f.sync(io) catch {};
    }
    Io.Dir.rename(cwd, tmp, cwd, file_path, io) catch return error.Unwritable;
    ok = true;
}

const testing = std.testing;

test "put, find, remove, and back through the bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f: File = .{};
    f = try put(a, f, .{ .host = "github.com", .login = "octo", .token = "t1" });
    f = try put(a, f, .{ .host = "codeberg.org", .login = "fj", .token = "t2", .scopes = &.{
        "write:issue",
    } });
    f = try put(a, f, .{ .host = "github.com", .login = "octo", .token = "t3", .saved = 9 });
    try testing.expectEqual(@as(usize, 2), f.entries.len);
    try testing.expectEqualStrings("t3", find(f, "GitHub.com", null).?.token);
    try testing.expect(find(f, "github.com", "other") == null);

    var out: Io.Writer.Allocating = .init(a);
    try write(f, &out.writer);
    const back = try parse(a, out.written());
    try testing.expectEqual(@as(usize, 2), back.entries.len);
    try testing.expectEqualStrings("write:issue", find(back, "codeberg.org", "fj").?.scopes[0]);
    try testing.expectEqual(@as(i64, 9), find(back, "github.com", null).?.saved);
    try testing.expectError(error.Malformed, parse(a, ".{ .entries = 3 }"));

    var n: usize = 0;
    const left = try remove(a, back, "github.com", null, &n);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(@as(usize, 1), left.entries.len);
}

test "save and load: private, and refused when others may read it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const file = try std.fs.path.join(a, &.{ root, "git-issue", "credentials.zon" });
    try testing.expectEqual(@as(usize, 0), (try load(testing.io, a, file)).entries.len);
    const f = try put(a, .{}, .{ .host = "github.com", .login = "octo", .token = "secret" });
    try save(testing.io, a, file, f);
    try save(testing.io, a, file, f);
    const got = try load(testing.io, a, file);
    try testing.expectEqualStrings("secret", got.entries[0].token);

    const h = try Io.Dir.cwd().openFile(testing.io, file, .{});
    const st = try h.stat(testing.io);
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    try h.setPermissions(testing.io, .fromMode(0o644));
    h.close(testing.io);
    try testing.expectError(error.TooOpen, load(testing.io, a, file));
}

test path {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect(try path(a, &env) == null);
    try env.put("GIT_ISSUE_CREDENTIALS", "/x/c.zon");
    try testing.expectEqualStrings("/x/c.zon", (try path(a, &env)).?);
}
