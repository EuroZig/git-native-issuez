//! `git-issue`: the drop-in CLI.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("context.zig");
const dispatch = @import("dispatch.zig");
const fatal = @import("fatal.zig");
const build_options = @import("build_options");

const GitProcess = issuez.backend.GitProcess;

pub const std_options: std.Options = .{
    // libvaxis logs debug output (e.g. on every resize) that must not leak
    // into a user's terminal.
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .warn }},
};

/// With the TUI, a panic first gives the terminal back: cooked mode, the
/// main screen, no mouse reports.
pub const panic = std.debug.FullPanic(
    if (build_options.tui) @import("tui").panic else std.debug.defaultPanic,
);

var stdout_buffer: [16 * 1024]u8 = undefined;
var stderr_buffer: [4 * 1024]u8 = undefined;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = init.minimal.args.toSlice(arena) catch |err| switch (err) {
        error.OutOfMemory => |e| fatal.oom(e),
        else => fatal.msg("unable to read command line arguments", .{}),
    };
    std.debug.assert(args.len >= 1);

    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);

    const rest: []const []const u8 = @ptrCast(args[1..]);

    // Opened up front. Commands that need a repository report a failure.
    var git = if (dispatch.usesRepository(args[0], rest))
        GitProcess.open(io, init.gpa, .{
            .path = ".",
            .environ_map = init.environ_map,
            .cache_reads = true,
        })
    else
        error.NotARepository;
    defer if (git) |*g| g.close() else |_| {};

    var ctx: context.Context(GitProcess) = .{
        .io = io,
        .gpa = init.gpa,
        .arena = arena,
        .out = &stdout_writer.interface,
        .err = &stderr_writer.interface,
        .environ_map = init.environ_map,
        .backend = if (git) |*g| g else |e| e,
    };

    const code = dispatch.run(GitProcess, &ctx, args[0], rest);
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};
    return code;
}

test {
    _ = dispatch;
    _ = @import("common.zig");
    _ = @import("simulate.zig");
    _ = @import("completion.zig");
    _ = @import("json.zig");
    _ = @import("manpage.zig");
}
