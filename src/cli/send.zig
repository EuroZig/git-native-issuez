//! `git issue sync` in a clone that can't push: your own issues, comments
//! and reactions go to the forge as you (`issuez.mirror.Sender`), and the
//! hub's mirror brings them in. git config `issue.<remote>.send` says
//! whether this clone does that: `true`, `false`, or unset (asked once
//! when a push is refused). A clone that pushes sends its own new issues
//! and comments as you before the push (`author`): by default where
//! `.gitissuez` names a primary mirror and you saved a token for it;
//! `issue.sendAsMe` true or false says otherwise.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("context.zig");
const common = @import("common.zig");
const forge_mod = @import("forge.zig");

const imp = issuez.import;
const contract = imp.contract;
const AnyForge = forge_mod.AnyForge;

pub const Setting = enum { unset, yes, no };

pub fn setting(
    comptime B: type,
    ctx: *context.Context(B),
    backend: *B,
    remote: []const u8,
) Setting {
    const v = issuez.mirror.sender.configured(B, backend, ctx.arena, remote) orelse return .unset;
    return if (v) .yes else .no;
}

fn remember(
    comptime B: type,
    ctx: *context.Context(B),
    backend: *B,
    remote: []const u8,
    yes: bool,
) void {
    issuez.mirror.sender.remember(B, backend, ctx.arena, remote, yes) catch {
        ctx.err.print("warning: couldn't remember it in git config issue.{s}.send\n", .{
            remote,
        }) catch {};
    };
}

/// Where a clone that pushes sends as you first, if anywhere
/// (`issuez.mirror.sender.asMe`).
pub fn asMe(
    comptime B: type,
    ctx: *context.Context(B),
    backend: *B,
    remote: []const u8,
) ?issuez.mirror.sender.AsMe {
    const cfg: ?*const issuez.repo_config.RepoConfig = if (ctx.repo_config) |*c| c else null;
    const ci = ctx.environ_map.get("CI") != null;
    return issuez.mirror.sender.asMe(B, backend, ctx.arena, remote, cfg, ci);
}

/// Where sending goes: `.gitissuez`'s primary mirror, else the forge the
/// remote's URL names. Null when neither says.
pub fn target(
    comptime B: type,
    ctx: *context.Context(B),
    backend: *B,
    remote: []const u8,
) ?contract.Repository {
    const cfg: ?*const issuez.repo_config.RepoConfig = if (ctx.repo_config) |*c| c else null;
    return issuez.mirror.sender.targetOf(B, backend, ctx.arena, remote, cfg);
}

fn remoteKey(arena: std.mem.Allocator, remote: []const u8) ![]const u8 {
    return issuez.mirror.sender.remoteKeyOf(arena, remote);
}

fn repoName(arena: std.mem.Allocator, r: contract.Repository) []const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ r.owner, r.name }) catch r.name;
}

pub const Offer = struct {
    repository: contract.Repository,
    login: []const u8,
};

/// Shared eligibility check. An anonymous or ambiguous response is not consent.
pub fn probe(comptime B: type, ctx: *context.Context(B), backend: *B, remote: []const u8) ?Offer {
    if (setting(B, ctx, backend, remote) != .unset) return null;
    const r = target(B, ctx, backend, remote) orelse return null;
    var conn = forge_mod.open(B, ctx, r, .{}) orelse return null;
    defer conn.deinit();
    const forge = &conn.forge;
    const can = forge.canPush(ctx.arena) catch null;
    const site = r.forge.displayName();
    if (can == null) {
        if (conn.credential == null and conn.kind == .http) ctx.err.print(
            "hint: without push access, your issues and comments can go to {s} as you:\n" ++
                "      sign in with git issue auth login --host {s}, then sync again\n",
            .{ site, r.host },
        ) catch {};
        return null;
    }
    if (can.?) return null;
    const me = forge.me(ctx.arena) catch return null;
    if (me.login.len == 0) return null;
    return .{ .repository = r, .login = me.login };
}

/// Offer once after a refused push. True means send now.
pub fn offer(comptime B: type, ctx: *context.Context(B), backend: *B, remote: []const u8) bool {
    const choice = probe(B, ctx, backend, remote) orelse return false;
    const name = repoName(ctx.arena, choice.repository);
    const site = choice.repository.forge.displayName();
    const stdin = std.Io.File.stdin();
    if (!(stdin.isTty(ctx.io) catch false)) {
        ctx.err.print(
            "hint: you can't push to {s}. To send your issues and comments to {s}\n" ++
                "      as @{s} instead: git config issue.{s}.send true\n",
            .{ name, site, choice.login, remote },
        ) catch {};
        return false;
    }
    ctx.err.print("You can't push to {s}. Send your issues and comments to {s} as @{s}? [Y/n] ", .{
        name, site, choice.login,
    }) catch {};
    ctx.err.flush() catch {};
    var buf: [256]u8 = undefined;
    var rd = stdin.readerStreaming(ctx.io, &buf);
    const line = rd.interface.takeDelimiter('\n') catch null;
    const answer = std.mem.trim(u8, line orelse return false, " \t\r\n");
    const yes = answer.len == 0 or answer[0] == 'y' or answer[0] == 'Y';
    remember(B, ctx, backend, remote, yes);
    if (!yes) ctx.err.print(
        "Not sending; git config issue.{s}.send true changes your mind.\n",
        .{remote},
    ) catch {};
    return yes;
}

/// The delivery check sync's merge takes, for what was sent before.
pub fn checker(
    comptime B: type,
    ctx: *context.Context(B),
    backend: *B,
    remote: []const u8,
    author: bool,
) ?*issuez.mirror.delivery.Checker(B) {
    const arena = ctx.arena;
    var emails: std.ArrayList([]const u8) = .empty;
    if (backend.identity(arena)) |id| {
        emails.append(arena, id.author.email) catch return null;
    } else |_| {}
    const c = arena.create(issuez.mirror.delivery.Checker(B)) catch return null;
    const destination = target(B, ctx, backend, remote) orelse return null;
    c.* = .init(backend, remoteKey(arena, remote) catch return null, emails.items);
    c.repository = destination;
    c.author = author;
    return c;
}

/// Sends, and prints what went: in place of a push.
pub fn run(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    remote: []const u8,
    report: ?*?issuez.mirror.sender.Result,
) u8 {
    var lock = @import("cmd/export.zig").Lock.take(B, ctx) orelse return common.exit_tempfail;
    defer lock.release(ctx);
    const arena = ctx.arena;
    const r = target(B, ctx, repo.backend, remote) orelse return common.fail(
        ctx.err,
        "error: can't tell which forge to send to: name a primary mirror in .gitissuez,\n" ++
            "       or sync with a remote on GitHub, Codeberg or another Forgejo or Gitea\n",
    );
    const site = r.forge.displayName();
    var conn = forge_mod.open(B, ctx, r, .{}) orelse return common.exit_error;
    defer conn.deinit();
    if (conn.credential == null and conn.kind == .http) {
        ctx.err.print(
            "error: sending to {s} takes your token: git issue auth login --host {s}\n",
            .{ site, r.host },
        ) catch {};
        return common.exit_error;
    }
    if (!@import("cmd/mirror.zig").canPublish(B, ctx, &conn.forge)) return common.exit_error;
    var s = issuez.mirror.Sender(B, AnyForge).init(repo, &conn.forge);
    const result = s.run(arena, .{
        .remote = remoteKey(arena, remote) catch return common.oom(ctx.err),
    }) catch |e| {
        ctx.err.print("error: sending to {s} failed: {s}", .{ site, @errorName(e) }) catch {};
        const p = conn.forge.problem();
        if (p.len > 0) ctx.err.print(" ({s})", .{p}) catch {};
        ctx.err.writeAll("\n") catch {};
        return common.exit_error;
    };
    if (report) |p| p.* = result;
    printResult(ctx, r, result, false);
    if (result.stopped != null) return common.exit_tempfail;
    return if (result.failures.len > 0) common.exit_error else common.exit_ok;
}

/// Before a push (`asMe`): your new issues and comments, and edits of
/// what you posted, go to the forge as you, and are linked here so the
/// push tells the hub's mirror. Never stops the push: what didn't go, the
/// mirror posts.
pub fn asAuthor(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    remote: []const u8,
    as_me: issuez.mirror.sender.AsMe,
    report: ?*?issuez.mirror.sender.Result,
) void {
    var lock = @import("cmd/export.zig").Lock.take(B, ctx) orelse return;
    defer lock.release(ctx);
    const arena = ctx.arena;
    const r = as_me.repository;
    const site = r.forge.displayName();
    var conn = forge_mod.open(B, ctx, r, .{}) orelse return;
    defer conn.deinit();
    if (!as_me.explicit) {
        // The default takes only a token you saved; gh's own login can't
        // say whose it is.
        const cred = conn.credential orelse return;
        if (!issuez.mirror.sender.AsMe.takes(cred.source)) return;
    } else if (conn.credential == null and conn.kind == .http) {
        ctx.err.print(
            "note: issue.sendAsMe: no token for {s}, so its mirror posts yours\n" ++
                "      (git issue auth login --host {s})\n",
            .{ site, r.host },
        ) catch {};
        return;
    }
    if (!@import("cmd/mirror.zig").canPublish(B, ctx, &conn.forge)) return;
    const key = remoteKey(arena, remote) catch return;
    var s = issuez.mirror.Sender(B, AnyForge).init(repo, &conn.forge);
    const result = s.run(arena, .{ .remote = key, .mode = .author }) catch |e| {
        ctx.err.print("warning: sending to {s} as you failed: {s}", .{
            site, @errorName(e),
        }) catch {};
        const p = conn.forge.problem();
        if (p.len > 0) ctx.err.print(" ({s})", .{p}) catch {};
        ctx.err.writeAll("; its mirror posts them\n") catch {};
        return;
    };
    if (report) |p| p.* = result;
    printResult(ctx, r, result, true);
    _ = issuez.mirror.sender.link(B, repo, arena, key, r) catch |e| {
        ctx.err.print("warning: couldn't record what went to {s}: {s}\n", .{
            site, @errorName(e),
        }) catch {};
    };
}

/// After a push with `issue.sendAsMe`: what the remote has now needs no
/// record.
pub fn forget(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    remote: []const u8,
) void {
    const key = remoteKey(ctx.arena, remote) catch return;
    issuez.mirror.sender.forget(B, repo, ctx.arena, key) catch {};
}

fn printResult(
    ctx: anytype,
    r: contract.Repository,
    result: issuez.mirror.sender.Result,
    author: bool,
) void {
    const out = ctx.out;
    const name = repoName(ctx.arena, r);
    const W = issuez.mirror.sender.What;
    const kinds = [_]struct { W, []const u8, []const u8 }{
        .{ .issue, "issue", "issues" },
        .{ .comment, "comment", "comments" },
        .{ .title, "title", "titles" },
        .{ .description, "description", "descriptions" },
        .{ .state, "close or reopen", "closes or reopens" },
        .{ .comment_edit, "comment edit", "comment edits" },
        .{ .comment_delete, "comment delete", "comment deletes" },
        .{ .react, "reaction", "reactions" },
        .{ .unreact, "reaction taken back", "reactions taken back" },
    };
    var total: usize = 0;
    for (result.sent) |x| total += @intFromBool(!x.repaired);
    if (total > 0) {
        out.print("Sent to {s} as @{s}:", .{ name, result.account.login }) catch {};
        var first = true;
        for (kinds) |k| {
            const n = result.count(k[0]);
            if (n == 0) continue;
            const word = if (n == 1) k[1] else k[2];
            out.print("{s} {d} {s}", .{ if (first) "" else ",", n, word }) catch {};
            first = false;
        }
        out.writeAll("\n") catch {};
        if (!author)
            out.print("They show here once {s}'s issues are mirrored.\n", .{name}) catch {};
    }
    for (result.held) |h| {
        const short = h.id[0..@min(7, h.id.len)];
        switch (h.why) {
            .locked => out.print(
                "Waiting {s}: locked on {s}; {d} comment(s) go once it's unlocked\n",
                .{ short, name, h.comments },
            ) catch {},
            .not_on_forge => out.print(
                "Waiting {s}: not on {s} yet; {d} comment(s) go once it is\n",
                .{ short, name, h.comments },
            ) catch {},
        }
    }
    for (result.failures) |f| {
        const short = f.id[0..@min(7, f.id.len)];
        ctx.err.print("error: {s}: {s}", .{ short, @errorName(f.err) }) catch {};
        if (f.problem.len > 0) ctx.err.print(" ({s})", .{f.problem}) catch {};
        ctx.err.writeAll("\n") catch {};
    }
    if (result.stopped) |e| {
        ctx.err.print("Stopped early ({s}", .{@errorName(e)}) catch {};
        if (result.problem.len > 0) ctx.err.print(": {s}", .{result.problem}) catch {};
        ctx.err.writeAll("); the next sync goes on\n") catch {};
    }
}
