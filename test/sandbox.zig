//! A fresh git repository in a temporary directory, with git isolated from
//! user and system config, for tests that run our binaries against real git.

const std = @import("std");
const testing = std.testing;

const io = testing.io;

const Sandbox = @This();

tmp: testing.TmpDir,
repo: []const u8,
/// Where the test started. The build may pass executables relative to it.
cwd: []const u8,
env: std.process.Environ.Map,
arena_state: std.heap.ArenaAllocator,

pub const Options = struct {
    /// Set GIT_AUTHOR_*/GIT_COMMITTER_* to a fixed identity.
    identity: bool = true,
};

pub const identity_name = "Example Tester";
pub const identity_email = "example@example.invalid";

pub fn init(options: Options) !Sandbox {
    var sb: Sandbox = .{
        .tmp = testing.tmpDir(.{}),
        .repo = undefined,
        .cwd = undefined,
        .env = try testing.environ.createMap(testing.allocator),
        .arena_state = .init(testing.allocator),
    };
    errdefer sb.deinit();
    const cwd = try std.process.currentPathAlloc(io, sb.arena());
    sb.cwd = cwd;
    sb.repo = try std.fmt.allocPrint(
        sb.arena(),
        "{s}/.zig-cache/tmp/{s}/repo",
        .{ cwd, sb.tmp.sub_path },
    );

    // Nothing of the user's own: the TUI's state file is under it.
    const home = try std.fmt.allocPrint(
        sb.arena(),
        "{s}/.zig-cache/tmp/{s}/home",
        .{ cwd, sb.tmp.sub_path },
    );
    try std.Io.Dir.cwd().createDirPath(io, home);
    try sb.env.put("HOME", home);
    try sb.env.put("XDG_CONFIG_HOME", try std.fmt.allocPrint(sb.arena(), "{s}/.config", .{home}));
    try sb.env.put("GIT_CONFIG_NOSYSTEM", "1");
    try sb.env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    for ([_][]const u8{
        "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "EMAIL",
    }) |name| _ = sb.env.swapRemove(name);
    // Not in CI, wherever the tests run: what CI changes, a test sets.
    _ = sb.env.swapRemove("CI");
    // Run from a git hook (pre-commit), git says where its own repository
    // is: the sandbox's git would write that index, those objects.
    for ([_][]const u8{
        "GIT_INDEX_FILE",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_PREFIX",
        "GIT_OBJECT_DIRECTORY",
        "GIT_COMMON_DIR",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_NAMESPACE",
    }) |name| _ = sb.env.swapRemove(name);
    if (options.identity) {
        try sb.env.put("GIT_AUTHOR_NAME", identity_name);
        try sb.env.put("GIT_AUTHOR_EMAIL", identity_email);
        try sb.env.put("GIT_COMMITTER_NAME", identity_name);
        try sb.env.put("GIT_COMMITTER_EMAIL", identity_email);
    }

    try sb.git(&.{ "init", "-q", sb.repo });
    return sb;
}

pub fn deinit(sb: *Sandbox) void {
    sb.env.deinit();
    sb.arena_state.deinit();
    sb.tmp.cleanup();
}

pub fn arena(sb: *Sandbox) std.mem.Allocator {
    return sb.arena_state.allocator();
}

pub const Output = struct { stdout: []const u8, stderr: []const u8, code: u8 };

/// Runs `argv` in `cwd` with `env`. A signal or the like is code 255.
pub fn exec(
    arena_: std.mem.Allocator,
    cwd: []const u8,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
) !Output {
    const result = try std.process.run(arena_, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
    });
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .code = code };
}

/// Runs `argv` with the sandbox environment, in `cwd` (default: the repo).
pub fn runIn(sb: *Sandbox, cwd: ?[]const u8, argv: []const []const u8) !Output {
    return exec(sb.arena(), cwd orelse sb.repo, argv, &sb.env);
}

pub fn run(sb: *Sandbox, argv: []const []const u8) !Output {
    return sb.runIn(null, argv);
}

/// A file of the repository's work tree.
pub fn write(sb: *Sandbox, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(sb.arena(), &.{ sb.repo, name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

/// Runs `git args...` in the repo. Fails the test if git fails.
pub fn git(sb: *Sandbox, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(sb.arena(), "git");
    try argv.appendSlice(sb.arena(), args);
    // `git init <path>` runs before the repo exists.
    const out = try sb.runIn(if (std.mem.eql(u8, args[0], "init")) "." else null, argv.items);
    if (out.code != 0) {
        std.debug.print("git {s} failed: {s}\n", .{ args[0], out.stderr });
        return error.GitFailed;
    }
}

/// A built executable, as an absolute path. The build may pass one
/// relative to where the test started, and commands run in the repo.
pub fn exe(sb: *Sandbox, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(sb.arena(), &.{ sb.cwd, path });
}

/// Runs `program args...` in `dir` (default: the repo).
pub fn toolIn(
    sb: *Sandbox,
    dir: ?[]const u8,
    program: []const u8,
    args: []const []const u8,
) !Output {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(sb.arena(), try sb.exe(program));
    try argv.appendSlice(sb.arena(), args);
    return sb.runIn(dir, argv.items);
}

/// Runs `program args...` in the repo.
pub fn tool(sb: *Sandbox, program: []const u8, args: []const []const u8) !Output {
    return sb.toolIn(null, program, args);
}

/// A bare repository beside the repo, for clones to sync through.
pub fn hub(sb: *Sandbox) ![]const u8 {
    const path = try std.fmt.allocPrint(sb.arena(), "{s}-hub.git", .{sb.repo});
    try sb.git(&.{ "init", "-q", "--bare", path });
    return path;
}

/// A hub that is the repo's `origin`.
pub fn originHub(sb: *Sandbox) ![]const u8 {
    const path = try sb.hub();
    try sb.git(&.{ "remote", "add", "origin", path });
    return path;
}

/// Another repository beside the repo, with `url` as its `origin`.
pub fn clone(sb: *Sandbox, name: []const u8, url: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(sb.arena(), "{s}-{s}", .{ sb.repo, name });
    try sb.git(&.{ "init", "-q", path });
    try expectSuccess(try sb.runIn(path, &.{ "git", "remote", "add", "origin", url }));
    return path;
}

pub fn expectSuccess(out: Output) !void {
    if (out.code != 0) std.debug.print("command failed ({d}): {s}\n", .{ out.code, out.stderr });
    try testing.expectEqual(@as(u8, 0), out.code);
}
