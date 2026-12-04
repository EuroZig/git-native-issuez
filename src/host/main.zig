//! `issuez-host`: the server side of issuez hosting over SSH. One program
//! for sshd's AuthorizedKeysCommand and forced command, git's pre-receive
//! hook, the management commands and setup.

const std = @import("std");
const context = @import("context.zig");
const dispatch = @import("dispatch.zig");
const Layout = @import("layout.zig").Layout;

var stdout_buffer: [16 * 1024]u8 = undefined;
var stderr_buffer: [4 * 1024]u8 = undefined;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);
    defer {
        stdout_writer.interface.flush() catch {};
        stderr_writer.interface.flush() catch {};
    }

    var ctx: context.Context = .{
        .io = io,
        .gpa = init.gpa,
        .arena = arena,
        .out = &stdout_writer.interface,
        .err = &stderr_writer.interface,
        .environ_map = init.environ_map,
        .layout = Layout.fromEnviron(init.environ_map),
    };
    const args = init.minimal.args.toSlice(arena) catch return ctx.oom();
    std.debug.assert(args.len >= 1);
    const rest: []const []const u8 = @ptrCast(args[1..]);
    return dispatch.run(&ctx, args[0], rest);
}

test {
    _ = dispatch;
    _ = @import("layout.zig");
    _ = @import("registry.zig");
    _ = @import("registry_store.zig");
    _ = @import("policy.zig");
    _ = @import("evaluator.zig");
    _ = @import("shell.zig");
    _ = @import("keys_command.zig");
    _ = @import("hook.zig");
    _ = @import("setup.zig");
    _ = @import("manage.zig");
    _ = @import("admin.zig");
    _ = @import("repos.zig");
    _ = @import("pktline.zig");
    _ = @import("lfs_transfer.zig");
    _ = @import("numbers.zig");
}
