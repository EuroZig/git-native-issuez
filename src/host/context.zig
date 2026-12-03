//! What every `issuez-host` command receives.

const std = @import("std");
const Layout = @import("layout.zig").Layout;

pub const exit_ok: u8 = 0;
/// Refused, or a usage error: the message on stderr says which.
pub const exit_error: u8 = 1;
/// The server is broken (a missing volume, git failing): not the user's fault.
pub const exit_fatal: u8 = 128;

pub const no_id_hint =
    "hint: this key has no ID. Run 'ssh git@<host> whoami' to see which key ssh uses.\n";

pub const Context = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    /// Over SSH, the user reads this.
    err: *std.Io.Writer,
    environ_map: *std.process.Environ.Map,
    layout: Layout,

    /// `error: <msg>` on stderr, and `exit_error`.
    pub fn fail(ctx: *Context, comptime fmt: []const u8, args: anytype) u8 {
        ctx.err.print("error: " ++ fmt ++ "\n", args) catch {};
        return exit_error;
    }

    /// `fatal: <msg>` on stderr, and `exit_fatal`.
    pub fn fatal(ctx: *Context, comptime fmt: []const u8, args: anytype) u8 {
        ctx.err.print("fatal: " ++ fmt ++ "\n", args) catch {};
        return exit_fatal;
    }

    /// For a key without an ID that was refused where the wrong key is a
    /// likely reason: ssh logs in with the first key it offers.
    pub fn noIdHint(ctx: *Context) void {
        ctx.err.writeAll(no_id_hint) catch {};
    }

    pub fn oom(ctx: *Context) u8 {
        return ctx.fatal("out of memory", .{});
    }
};
