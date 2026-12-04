//! `issuez-host <command> [args]`. git runs hooks by name from
//! `core.hooksPath`, so links named `pre-receive` and `post-receive` run
//! the hooks.

const std = @import("std");
const context = @import("context.zig");
const Context = context.Context;
const shell = @import("shell.zig");
const keys_command = @import("keys_command.zig");
const hook = @import("hook.zig");
const post_receive = @import("post_receive.zig");
const setup = @import("setup.zig");

pub const program = "issuez-host";

/// The version `issuez-host version` prints: the library's.
pub const version: []const u8 = @import("issuez").version;

pub const Command = enum {
    shell,
    @"keys-command",
    @"pre-receive",
    @"post-receive",
    setup,
    version,
    @"--version",
    help,
    @"--help",
    @"-h",
};

pub const usage =
    \\usage: issuez-host [--data <dir>] <command> [<args>]
    \\
    \\The server side of issuez hosting over SSH. sshd, git and the container
    \\run these commands. People reach them through `ssh git@<host>`.
    \\
    \\Commands:
    \\   shell <fingerprint>             sshd's forced command for one key
    \\   keys-command <type> <key> <fp>  sshd's AuthorizedKeysCommand
    \\   pre-receive                     git's pre-receive hook (also run as a
    \\                                   link named pre-receive)
    \\   post-receive                    git's post-receive hook: numbers new
    \\                                   issues (also run as a link)
    \\   setup                           Prepare the data directory
    \\   version                         Print the version
    \\   help                            Show this help
    \\
    \\Options:
    \\   --data <dir>                    The data directory: sshd runs commands
    \\                                   with a bare environment, so keys-command
    \\                                   passes it on to the shell this way
    \\
    \\Environment:
    \\   ISSUEZ_HOST_DATA                The data directory (default /data)
    \\   ISSUEZ_HOST_NUMBERS             on (default) or off: whether the server
    \\                                   numbers new issues
    \\
;

pub const Invocation = struct {
    command: ?[]const u8,
    args: []const []const u8,
};

pub fn resolve(argv0: []const u8, args: []const []const u8) Invocation {
    const base = std.fs.path.basename(argv0);
    for ([_][]const u8{ "pre-receive", "post-receive" }) |name| {
        if (std.mem.eql(u8, base, name)) return .{ .command = name, .args = args };
    }
    if (args.len == 0) return .{ .command = null, .args = args };
    return .{ .command = args[0], .args = args[1..] };
}

pub fn run(ctx: *Context, argv0: []const u8, all_args: []const []const u8) u8 {
    var args = all_args;
    if (args.len > 0 and std.mem.eql(u8, args[0], "--data")) {
        if (args.len < 2 or args[1].len == 0) return ctx.fail("--data needs a directory", .{});
        ctx.layout = .{ .root = args[1] };
        args = args[2..];
    }
    const inv = resolve(argv0, args);
    const name = inv.command orelse {
        ctx.err.writeAll(usage) catch {};
        return context.exit_error;
    };
    const cmd = std.meta.stringToEnum(Command, name) orelse
        return ctx.fail("'{s}' is not an issuez-host command. Run 'issuez-host help'.", .{name});
    return switch (cmd) {
        .help, .@"--help", .@"-h" => {
            ctx.out.writeAll(usage) catch return context.exit_error;
            return context.exit_ok;
        },
        .version, .@"--version" => {
            ctx.out.print(program ++ " version {s}\n", .{version}) catch
                return context.exit_error;
            return context.exit_ok;
        },
        .shell => shell.main(ctx, inv.args),
        .@"keys-command" => keys_command.main(ctx, inv.args),
        .@"pre-receive" => hook.main(ctx, inv.args),
        .@"post-receive" => post_receive.main(ctx, inv.args),
        .setup => setup.main(ctx, inv.args),
    };
}

test resolve {
    const t = std.testing;
    const none = resolve("issuez-host", &.{});
    try t.expectEqual(null, none.command);

    const sh = resolve("/usr/bin/issuez-host", &.{ "shell", "SHA256:x" });
    try t.expectEqualStrings("shell", sh.command.?);
    try t.expectEqual(1, sh.args.len);

    const hk = resolve("/data/hooks/pre-receive", &.{});
    try t.expectEqualStrings("pre-receive", hk.command.?);
    try t.expectEqual(0, hk.args.len);

    const post = resolve("/data/hooks/post-receive", &.{});
    try t.expectEqualStrings("post-receive", post.command.?);
}

const Captured = struct {
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    env: std.process.Environ.Map,
    ctx: Context,

    fn init(c: *Captured, arena: std.mem.Allocator) void {
        c.out = .init(arena);
        c.err = .init(arena);
        c.env = .init(arena);
        c.ctx = .{
            .io = std.testing.io,
            .gpa = arena,
            .arena = arena,
            .out = &c.out.writer,
            .err = &c.err.writer,
            .environ_map = &c.env,
            .layout = .{ .root = "/nonexistent" },
        };
    }
};

test run {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var c: Captured = undefined;
    c.init(arena);
    try t.expectEqual(context.exit_ok, run(&c.ctx, "issuez-host", &.{"version"}));
    try t.expect(std.mem.startsWith(u8, c.out.written(), "issuez-host version "));

    c.init(arena);
    try t.expectEqual(context.exit_ok, run(&c.ctx, "issuez-host", &.{"--help"}));
    try t.expect(std.mem.startsWith(u8, c.out.written(), "usage: issuez-host"));

    c.init(arena);
    try t.expectEqual(context.exit_error, run(&c.ctx, "issuez-host", &.{}));
    try t.expect(std.mem.startsWith(u8, c.err.written(), "usage: issuez-host"));

    c.init(arena);
    try t.expectEqual(context.exit_error, run(&c.ctx, "issuez-host", &.{"nonsense"}));
    try t.expectEqualStrings(
        "error: 'nonsense' is not an issuez-host command. Run 'issuez-host help'.\n",
        c.err.written(),
    );

    c.init(arena);
    try t.expectEqual(context.exit_error, run(&c.ctx, "issuez-host", &.{"--data"}));
    try t.expectEqualStrings("error: --data needs a directory\n", c.err.written());

    c.init(arena);
    try t.expectEqual(context.exit_ok, run(&c.ctx, "issuez-host", &.{ "--data", "/srv", "help" }));
    try t.expectEqualStrings("/srv", c.ctx.layout.root);

    // As the hook link, without the shell's key.
    c.init(arena);
    try t.expectEqual(context.exit_error, run(&c.ctx, "/hooks/pre-receive", &.{}));
    try t.expectEqualStrings(
        "error: pushes go through ssh: this one has no key\n",
        c.err.written(),
    );
}
