//! `git issue auth login` for every client: a token checked with its
//! forge (`token.verify`) and saved in the store (store.zig), in one
//! call. The CLI reads the token from the terminal, the TUI from a
//! dialog; both say what `Result` says.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const contract = @import("../import/contract.zig");
const http_mod = @import("../import/http.zig");
const connect = @import("../import/connect.zig");
const store = @import("store.zig");
const token_mod = @import("token.zig");

/// What a token would have done where a command went without one:
/// send in place of the push, find out whether you can push, run a
/// mirror, post as you before the push.
pub const Purpose = enum { send, push, mirror, as_you };

/// The forge to sign in to, and what for (`git issue sync --json`'s
/// `sign_in`).
pub const Wanted = struct { repository: contract.Repository, purpose: Purpose };

pub const Options = struct {
    forge: contract.Forge,
    host: []const u8,
    token: []const u8,
    /// The store's file; null: `store.path`'s.
    path: ?[]const u8 = null,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Outcome = union(enum) {
    /// Saved, for this account.
    saved: []const u8,
    /// The forge refused the token.
    refused,
    /// The forge couldn't be asked: why.
    unchecked: []const u8,
    /// The token lacks this scope.
    missing_scope: []const u8,
    /// No folder to keep the store in: HOME isn't set.
    no_folder,
    unreadable: store.LoadError,
    unsaved: store.SaveError,
};

pub const Result = struct {
    forge: contract.Forge,
    host: []const u8,
    /// The store's file; empty without one.
    path: []const u8 = "",
    outcome: Outcome,

    /// What went wrong, in a line; nothing once saved.
    pub fn format(r: Result, w: *Io.Writer) Io.Writer.Error!void {
        switch (r.outcome) {
            .saved => {},
            .refused => try w.print("{s} refused the token", .{r.host}),
            .unchecked => |why| try w.print("can't check the token with {s}: {s}", .{
                r.host, why,
            }),
            .missing_scope => |m| try w.print("the token lacks the scope {s}", .{m}),
            .no_folder => try w.writeAll("no config folder to keep tokens in (HOME isn't set)"),
            .unreadable => |e| switch (e) {
                error.TooOpen => try w.print(
                    "others may read {s}; make it yours only: chmod 600 '{s}'",
                    .{ r.path, r.path },
                ),
                error.Malformed => try w.print(
                    "{s} isn't a credentials file git issue can read",
                    .{r.path},
                ),
                else => try w.print("can't read {s} ({t})", .{ r.path, e }),
            },
            .unsaved => |e| try w.print("can't save {s} ({t})", .{ r.path, e }),
        }
    }
};

/// Asks the forge who `o.token` is, then saves it in the store for the
/// host, in place of that account's old one.
pub fn login(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    environ: *const Environ.Map,
    o: Options,
) Allocator.Error!Result {
    var r: Result = .{ .forge = o.forge, .host = o.host, .outcome = .no_folder };
    r.path = o.path orelse try store.path(arena, environ) orelse return r;
    const old = store.load(io, arena, r.path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |x| {
            r.outcome = .{ .unreadable = x };
            return r;
        },
    };
    var t = try http_mod.Http.init(io, gpa, environ, .{
        .forge = o.forge,
        .host = o.host,
        .token = o.token,
        .api = connect.apiOverride(environ),
        .timeout = .fromSeconds(30),
        .cancel = o.cancel,
    });
    defer t.deinit();
    const who = token_mod.verify(&t, arena, o.forge) catch |e| {
        r.outcome = switch (e) {
            error.NotSignedIn => .refused,
            error.OutOfMemory => return error.OutOfMemory,
            else => .{ .unchecked = if (t.problem().len > 0)
                try arena.dupe(u8, t.problem())
            else
                @errorName(e) },
        };
        return r;
    };
    if (who.missing) |m| {
        r.outcome = .{ .missing_scope = m };
        return r;
    }
    const ns = Io.Clock.real.now(io).nanoseconds;
    const file = try store.put(arena, old, .{
        .host = o.host,
        .login = who.login,
        .token = o.token,
        .scopes = who.scopes,
        .saved = @intCast(@divFloor(ns, std.time.ns_per_s)),
    });
    store.save(io, arena, r.path, file) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |x| {
            r.outcome = .{ .unsaved = x };
            return r;
        },
    };
    r.outcome = .{ .saved = who.login };
    return r;
}

const testing = std.testing;

test login {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var server: http_mod.TestServer = undefined;
    var routes = [_]http_mod.TestServer.Route{
        .{ .target = "/user", .body = "{\"login\":\"octo\"}", .headers = &.{
            .{ .name = "X-OAuth-Scopes", .value = "repo" },
        } },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const file = try std.fs.path.join(a, &.{ dir, "credentials.zon" });
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("GIT_ISSUE_API_URL", try server.origin(a));
    try env.put("GIT_ISSUE_CREDENTIALS", file);
    const o: Options = .{ .forge = .github, .host = "github.com", .token = "tok" };
    const ok = try login(testing.io, testing.allocator, a, &env, o);
    try testing.expectEqualStrings("octo", ok.outcome.saved);
    const saved = try store.load(testing.io, a, file);
    try testing.expectEqualStrings("tok", store.find(saved, "github.com", null).?.token);
    routes[0].status = 401;
    const no = try login(testing.io, testing.allocator, a, &env, o);
    try testing.expect(no.outcome == .refused);
    try testing.expectEqualStrings(
        "github.com refused the token",
        try std.fmt.allocPrint(a, "{f}", .{no}),
    );
    env.remove("GIT_ISSUE_CREDENTIALS");
    const none = try login(testing.io, testing.allocator, a, &env, o);
    try testing.expect(none.outcome == .no_folder);
}
