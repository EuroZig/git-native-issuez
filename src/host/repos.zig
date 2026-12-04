//! The served repositories: push-to-create, and `ssh git@<host> repo
//! list | delete <name> [--yes] | number <name>`, for registry admins.
//!
//! A registry admin creates a repository by pushing to a name that
//! doesn't exist: the shell makes it bare under `repos/`, with the hook and
//! a policy naming the pusher, and marks it new (`import_mark`). The first
//! push into a marked repository is an import (`hook.zig`): the format
//! rules apply, the author rules don't, and the authors' emails that no ID
//! has are banned, as setup does. Then the mark goes.
//!
//! `repo number <name>` numbers a repository that the server never
//! numbered, and starts its counter, so that pushes and setup number its
//! new issues from then on (`numbers.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const GitProcess = issuez.backend.GitProcess;
const context = @import("context.zig");
const Context = context.Context;
const layout_mod = @import("layout.zig");
const registry_mod = @import("registry.zig");
const registry_store = @import("registry_store.zig");
const policy_mod = @import("policy.zig");
const numbers = @import("numbers.zig");
const post_receive = @import("post_receive.zig");

/// A file in a new repository's git directory, until its import push.
pub const import_mark = "issuez-host-import";

pub const CreateError = error{ OutOfMemory, Reported };

/// A new repository `name` for the registry admin `fingerprint`, ready
/// for its import push.
pub fn create(
    ctx: *Context,
    name: []const u8,
    fingerprint: []const u8,
    registry: *const registry_mod.Registry,
) CreateError![]const u8 {
    const arena = ctx.arena;
    const path = (try ctx.layout.repo(arena, name)).?;
    const env = try registry_store.serverEnviron(arena, ctx.environ_map);
    const hooks = try ctx.layout.hooks(arena);
    try run(ctx, env, &.{ "git", "init", "-q", "--bare", "--initial-branch=main", path });
    try run(ctx, env, &.{ "git", "-C", path, "config", "core.hooksPath", hooks });

    // The pusher, by primary email when they have one, else by key.
    const primary = registry.primaryEmail(registry.idOfKey(fingerprint));
    const admin: policy_mod.Admin = if (primary) |p|
        .{ .type = "mail", .value = p }
    else
        .{ .type = "ssh", .value = fingerprint };
    var git = GitProcess.open(ctx.io, ctx.gpa, .{ .path = path, .environ_map = env }) catch |e|
        return report(ctx, "can't open {s}: {t}", .{ path, e });
    defer git.close();
    _ = registry_store.commitFiles(
        GitProcess,
        &git,
        arena,
        policy_mod.ref,
        null,
        &.{},
        &.{.{ .name = policy_mod.file, .data = try policy_mod.initialText(arena, &.{admin}) }},
        "Set up the policy",
    ) catch |e| return report(ctx, "can't write the policy of {s}: {t}", .{ name, e });

    const mark = try std.fs.path.join(arena, &.{ path, import_mark });
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = mark, .data = "" }) catch |e|
        return report(ctx, "can't mark {s} new: {t}", .{ name, e });
    ctx.err.print("Created {s}: this first push imports its history.\n", .{name}) catch {};
    return path;
}

/// `repo list` and `repo delete <name> [--yes]`. `words` starts at `repo`.
pub fn main(ctx: *Context, is_admin: bool, words: []const []const u8) u8 {
    if (!is_admin) return ctx.fail("only registry admins may run repo commands", .{});
    const sub = if (words.len > 1) words[1] else "list";
    const rest = if (words.len > 2) words[2..] else &[_][]const u8{};
    if (std.mem.eql(u8, sub, "list")) {
        if (rest.len > 0) return ctx.fail("repo list takes no arguments", .{});
        const names = list(ctx) catch |e| switch (e) {
            error.OutOfMemory => return ctx.oom(),
            error.Reported => return context.exit_fatal,
        };
        for (names) |n| ctx.out.print("{s}{s}\n", .{
            n.name,
            if (n.new) "  (new: waiting for its import push)" else "",
        }) catch return context.exit_error;
        return context.exit_ok;
    }
    if (std.mem.eql(u8, sub, "delete")) {
        var name: ?[]const u8 = null;
        var yes = false;
        for (rest) |w| {
            if (std.mem.eql(u8, w, "--yes")) {
                yes = true;
            } else if (name == null) {
                name = w;
            } else return ctx.fail("repo delete takes one name", .{});
        }
        const typed = name orelse return ctx.fail("repo delete takes one name", .{});
        const n = layout_mod.fullRepoName(ctx.arena, typed) catch return ctx.oom();
        const path = (ctx.layout.repo(ctx.arena, n) catch return ctx.oom()) orelse
            return ctx.fail("repository '{s}' not found", .{n});
        std.Io.Dir.cwd().access(ctx.io, path, .{}) catch
            return ctx.fail("repository '{s}' not found", .{n});
        if (!yes) return ctx.fail(
            "deleting {s} destroys its issues, comments and history, in every clone " ++
                "that syncs with this server only. Run the command again with --yes " ++
                "to go ahead.",
            .{n},
        );
        std.Io.Dir.cwd().deleteTree(ctx.io, path) catch |e|
            return ctx.fatal("can't delete {s}: {t}", .{ n, e });
        ctx.out.print("Deleted {s}.\n", .{n}) catch return context.exit_error;
        return context.exit_ok;
    }
    if (std.mem.eql(u8, sub, "number")) {
        if (rest.len != 1) return ctx.fail("repo number takes one name", .{});
        return number(ctx, rest[0]) catch |e| switch (e) {
            error.OutOfMemory => ctx.oom(),
            error.Reported => context.exit_fatal,
        };
    }
    return ctx.fail("repo takes list, delete or number", .{});
}

fn number(ctx: *Context, typed: []const u8) CreateError!u8 {
    const arena = ctx.arena;
    const on = numbers.enabled(ctx.environ_map) catch
        return ctx.fail("{s} is neither on nor off", .{numbers.env});
    if (!on) return ctx.fail("numbering is off on this server ({s}=off)", .{numbers.env});
    const n = try layout_mod.fullRepoName(arena, typed);
    const path = (try ctx.layout.repo(arena, n)) orelse
        return ctx.fail("repository '{s}' not found", .{n});
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch
        return ctx.fail("repository '{s}' not found", .{n});
    const mark = try std.fs.path.join(arena, &.{ path, import_mark });
    if (std.Io.Dir.cwd().access(ctx.io, mark, .{})) |_| {
        return ctx.fail("{s} is waiting for its import push", .{n});
    } else |_| {}
    const result = post_receive.numberRepo(ctx, path, null, .start) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Reported => return context.exit_fatal,
    };
    // The numbers went to stderr, as after a push: the summary to stdout.
    ctx.out.print("Numbered {d} issues of {s}. Its new issues get numbers from now on.\n", .{
        result.given.len, n,
    }) catch return context.exit_error;
    return context.exit_ok;
}

pub const Listed = struct { name: []const u8, new: bool };

/// The repositories under `repos/`, by name.
pub fn list(ctx: *Context) CreateError![]const Listed {
    const arena = ctx.arena;
    const repos = try ctx.layout.repos(arena);
    var dir = std.Io.Dir.cwd().openDir(ctx.io, repos, .{ .iterate = true }) catch |e|
        return report(ctx, "can't open {s}: {t}", .{ repos, e });
    defer dir.close(ctx.io);
    var out: std.ArrayList(Listed) = .empty;
    var it = dir.iterate();
    while (true) {
        const next = it.next(ctx.io) catch |e|
            return report(ctx, "can't list {s}: {t}", .{ repos, e });
        const entry = next orelse break;
        if (entry.kind != .directory or !layout_mod.validRepoName(entry.name)) continue;
        const mark = try std.fs.path.join(arena, &.{ repos, entry.name, import_mark });
        const new = if (std.Io.Dir.cwd().access(ctx.io, mark, .{})) true else |_| false;
        try out.append(arena, .{ .name = try arena.dupe(u8, entry.name), .new = new });
    }
    std.mem.sort(Listed, out.items, {}, struct {
        fn lt(_: void, a: Listed, b: Listed) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return out.items;
}

fn run(
    ctx: *Context,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) CreateError!void {
    const options: std.process.RunOptions = .{ .argv = argv, .environ_map = env };
    const result = std.process.run(ctx.arena, ctx.io, options) catch |e|
        return report(ctx, "can't run {s}: {t}", .{ argv[0], e });
    if (result.term != .exited or result.term.exited != 0)
        return report(ctx, "{s} failed: {s}", .{ argv[0], result.stderr });
}

fn report(ctx: *Context, comptime fmt: []const u8, args: anytype) error{Reported} {
    _ = ctx.fatal(fmt, args);
    return error.Reported;
}
