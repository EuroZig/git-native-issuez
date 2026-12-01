//! The connection to a forge, for every command that talks to one
//! (import, export, mirror, sync): `issuez.import.connect` with what the
//! command line, git config and `.gitissuez` say.
//!
//! - The transport: `--transport`, else git config `issue.transport`,
//!   else `auto`.
//! - The programs: `issue.gh`, `issue.gt` (default: on `PATH`).
//! - The tokens: `--token`, the mirror's `issue.mirror.<name>.tokenEnv`,
//!   then token.zig's order; the store is `git issue auth login`'s.
//! - `GIT_ISSUE_API_URL`: every API's root (tests, plain HTTP).

const std = @import("std");
const issuez = @import("issuez");
const context = @import("context.zig");
const common = @import("common.zig");
const cmd_import = @import("cmd/import.zig");

const connect = issuez.import.connect;
const contract = issuez.import.contract;
const store = issuez.auth.store;
const token_mod = issuez.auth.token;

pub const Connection = connect.Connection;
pub const AnyForge = connect.AnyForge;

pub const Flags = struct {
    /// `--token`.
    token: ?[]const u8 = null,
    /// A mirror's name, for its `tokenEnv`.
    mirror: ?[]const u8 = null,
    /// `--transport`.
    transport: ?[]const u8 = null,
};

/// git config `issue.mirror.<name>.login`: the account a mirror's token
/// is, for a token that can't read it itself.
fn loginOf(comptime B: type, ctx: *context.Context(B), mirror: ?[]const u8) ?[]const u8 {
    const name = mirror orelse return null;
    const backend = ctx.backend catch return null;
    const key = std.fmt.allocPrint(ctx.arena, "issue.mirror.{s}.login", .{name}) catch return null;
    const v = (backend.configGet(ctx.arena, key) catch null) orelse return null;
    const l = std.mem.trim(u8, v, " \t");
    return if (l.len > 0) l else null;
}

/// The transport a command uses; errors are printed, null returned.
pub fn preference(
    comptime B: type,
    ctx: *context.Context(B),
    flag: ?[]const u8,
) ?connect.Preference {
    const text, const from = if (flag) |f| .{ f, "--transport" } else blk: {
        if (ctx.backend) |backend| {
            if (backend.configGet(ctx.arena, "issue.transport") catch null) |v|
                break :blk .{ v, "issue.transport" };
        } else |_| {}
        return .auto;
    };
    return connect.Preference.parse(text) orelse {
        ctx.err.print("error: {s} must be auto, http or cli, not '{s}'\n", .{
            from, text,
        }) catch {};
        return null;
    };
}

/// Where tokens come from, for `forge` hosts: the store, if it reads.
pub fn tokenOptions(comptime B: type, ctx: *context.Context(B), flags: Flags) token_mod.Options {
    var o: token_mod.Options = .{
        .token = flags.token,
        .gh = cmd_import.toolPath(B, ctx, .github) orelse "gh",
        .gt = cmd_import.toolPath(B, ctx, .gitea) orelse "gt",
    };
    if (flags.mirror) |name| if (ctx.backend) |backend| {
        const key = std.fmt.allocPrint(ctx.arena, "issue.mirror.{s}.tokenenv", .{name}) catch
            return o;
        o.token_env = backend.configGet(ctx.arena, key) catch null;
    } else |_| {};
    const path = (store.path(ctx.arena, ctx.environ_map) catch null) orelse return o;
    o.store_path = path;
    o.store = store.load(ctx.io, ctx.arena, path) catch |err| blk: {
        switch (err) {
            error.TooOpen => ctx.err.print(
                "warning: not using {s}: others may read it (chmod 600 '{s}')\n",
                .{ path, path },
            ) catch {},
            error.Malformed => ctx.err.print(
                "warning: not using {s}: git issue can't read it\n",
                .{path},
            ) catch {},
            else => {},
        }
        break :blk null;
    };
    return o;
}

/// `GIT_ISSUE_API_URL`.
pub fn apiOverride(environ: *const std.process.Environ.Map) ?[]const u8 {
    const v = environ.get("GIT_ISSUE_API_URL") orelse return null;
    return if (v.len > 0) v else null;
}

/// The connection for `r`, in the arena; null when the flags or config
/// are wrong (printed).
pub fn open(
    comptime B: type,
    ctx: *context.Context(B),
    r: contract.Repository,
    flags: Flags,
) ?Connection {
    const pref = preference(B, ctx, flags.transport) orelse return null;
    return connect.open(ctx.io, ctx.gpa, ctx.arena, ctx.environ_map, r, .{
        .preference = pref,
        .tokens = tokenOptions(B, ctx, flags),
        .api = apiOverride(ctx.environ_map),
        .login = loginOf(B, ctx, flags.mirror),
    }) catch {
        _ = common.oom(ctx.err);
        return null;
    };
}
