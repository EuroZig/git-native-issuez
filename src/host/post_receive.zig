//! `issuez-host post-receive`: git's post-receive hook for a served
//! repository (a link named `post-receive` in `core.hooksPath` runs it).
//! git runs it after it moved the refs, so the push is done: the hook
//! numbers the updated issues that have no number (`numbers.zig`) and
//! tells the pusher which numbers it gave. If it cannot, it warns and
//! exits with success. The next push, or setup, numbers them. With
//! `ISSUEZ_HOST_NUMBERS=off` it does nothing; with a hostname that can't
//! name the server (Docker's default) it warns.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const GitProcess = issuez.backend.GitProcess;
const context = @import("context.zig");
const Context = context.Context;
const hook = @import("hook.zig");
const numbers = @import("numbers.zig");
const registry_store = @import("registry_store.zig");

pub const help =
    \\usage: issuez-host post-receive
    \\
    \\git's post-receive hook for a served repository. Reads `<old> <new> <ref>`
    \\lines from stdin and gives a number to each updated issue that has none.
    \\
;

const max_input = 16 << 20;

pub fn main(ctx: *Context, args: []const []const u8) u8 {
    if (args.len > 0) {
        if (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
            ctx.out.writeAll(help) catch {};
            return context.exit_ok;
        }
        return ctx.fail("post-receive takes no arguments", .{});
    }
    const input = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        "/dev/stdin",
        ctx.arena,
        .limited(max_input),
    ) catch |e| return warn(ctx, "can't read the hook's input: {t}", .{e});
    return run(ctx, input);
}

pub fn run(ctx: *Context, input: []const u8) u8 {
    const arena = ctx.arena;
    // git runs the hook in the repository.
    const names = refNames(arena, input) catch |e| switch (e) {
        error.OutOfMemory => return ctx.oom(),
        error.BadLine => return warn(ctx, "the hook's input is not <old> <new> <ref> lines", .{}),
    };
    if (names.len == 0) return context.exit_ok;
    const on = numbers.enabled(ctx.environ_map) catch {
        const msg = "warning: {s} is neither on nor off: no numbers given\n";
        ctx.err.print(msg, .{numbers.env}) catch {};
        return context.exit_ok;
    };
    if (!on) return context.exit_ok;
    _ = numberRepo(ctx, ".", names) catch |e| switch (e) {
        error.OutOfMemory => return ctx.oom(),
        error.Reported => {},
    };
    return context.exit_ok;
}

/// The refs that the push created or moved: a deleted ref has nothing to
/// number.
fn refNames(arena: Allocator, input: []const u8) ![]const []const u8 {
    // The object format only checks the lengths: both are tried.
    const updates = hook.parseUpdates(arena, .sha1, input) catch
        try hook.parseUpdates(arena, .sha256, input);
    var out: std.ArrayList([]const u8) = .empty;
    for (updates) |u| if (u.new != null) try out.append(arena, u.ref);
    return out.items;
}

pub const Error = error{ OutOfMemory, Reported };

/// Numbers the issues at `names` in the repository at `path`, or all of
/// them when `names` is null, under the repository's numbering lock, and
/// prints a line for each number. A problem is a warning (Reported).
pub fn numberRepo(
    ctx: *Context,
    path: []const u8,
    names: ?[]const []const u8,
) Error!numbers.Result {
    const arena = ctx.arena;
    const name = try numbers.hostName(arena);
    if (name.problem()) |why| {
        ctx.err.print("warning: no numbers given: {s}\n", .{why}) catch {};
        return error.Reported;
    }
    // The repository's own name, also for "." (the hooks run in it).
    const full = if (std.fs.path.isAbsolute(path)) path else blk: {
        const cwd = std.process.currentPathAlloc(ctx.io, arena) catch |e| {
            _ = warn(ctx, "can't find the repository's directory: {t}", .{e});
            return error.Reported;
        };
        break :blk try std.fs.path.resolve(arena, &.{ cwd, path });
    };
    const host = numbers.hostRepository(name.ok, full) orelse {
        _ = warn(ctx, "{s} is no repository name", .{std.fs.path.basename(full)});
        return error.Reported;
    };
    // The server's own identity, and none of git's hook environment.
    const env = try registry_store.serverEnviron(arena, ctx.environ_map);
    const lock_path = try std.fs.path.join(arena, &.{ path, numbers.lock_file });
    const lock = registry_store.lock(ctx.io, lock_path) catch |e| {
        _ = warn(ctx, "can't lock {s}: {t}", .{ lock_path, e });
        return error.Reported;
    };
    defer lock.close(ctx.io);
    var git = GitProcess.open(ctx.io, ctx.gpa, .{ .path = path, .environ_map = env }) catch |e| {
        _ = warn(ctx, "can't open the repository: {t}", .{e});
        return error.Reported;
    };
    defer git.close();
    const n = numbers.Numberer(GitProcess).init(&git, host);
    const numbered = if (names) |list| n.numberRefs(arena, list) else n.numberAll(arena);
    const result = numbered catch |e| {
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CounterInvalid => _ = warn(
                ctx,
                "{s} is not a number: no issues were numbered",
                .{numbers.counter_key},
            ),
            else => _ = warn(ctx, "can't number the issues: {t}", .{e}),
        }
        return error.Reported;
    };
    // The alias of the repository's `.gitissuez` at HEAD, else the hostname.
    const config = issuez.repo_config.load(GitProcess, arena, &git) catch null;
    numbers.report(ctx.err, numbers.labelOf(config, host), result.given) catch {};
    if (result.failure) |e| _ = warn(ctx, "can't number every issue: {t}", .{e});
    for (result.missed) |id|
        ctx.err.print("warning: issue {s} has no number yet\n", .{id[0..@min(7, id.len)]}) catch {};
    return result;
}

/// `warning: <msg>` on stderr, and success: the push itself is done.
fn warn(ctx: *Context, comptime fmt: []const u8, args: anytype) u8 {
    ctx.err.print("warning: " ++ fmt ++ "\n", args) catch {};
    ctx.err.writeAll("warning: the next push or a run of setup gives the numbers\n") catch {};
    return context.exit_ok;
}

test refNames {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zero: [40]u8 = @splat('0');
    const one: [40]u8 = @splat('1');
    const input = zero ++ " " ++ one ++ " refs/issues/a\n" ++
        one ++ " " ++ zero ++ " refs/issues/b\n" ++
        one ++ " " ++ one ++ " refs/meta/public-policy\n";
    const names = try refNames(arena, input);
    try std.testing.expectEqual(2, names.len);
    try std.testing.expectEqualStrings("refs/issues/a", names[0]);
    try std.testing.expectEqualStrings("refs/meta/public-policy", names[1]);
    try std.testing.expectError(error.BadLine, refNames(arena, "nonsense\n"));
}
