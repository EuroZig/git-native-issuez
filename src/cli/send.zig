//! `git issue sync` in a clone that can't push: your own issues, comments
//! and reactions go to the forge as you (`issuez.mirror.Sender`), and the
//! hub's mirror brings them in. git config `issue.<remote>.send` says
//! whether this clone does that: `true`, `false`, or unset (asked once
//! when a push is refused). With it unset, a clone that pushes sends its
//! own new issues and comments as you before the push (`asAuthor`) where
//! `.gitissuez` names a mirror this clone trusts to send to
//! (`sender.pickTarget`) and you saved a token for it, not in CI.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("context.zig");
const common = @import("common.zig");
const forge_mod = @import("forge.zig");

const imp = issuez.import;
const contract = imp.contract;
const AnyForge = forge_mod.AnyForge;
const sender = issuez.mirror.sender;

/// Where a clone that pushes sends as you first, if anywhere
/// (`issuez.mirror.sender.asMe`).
pub fn asMe(
    comptime B: type,
    ctx: *context.Context(B),
    backend: *B,
    remote: []const u8,
) ?sender.AsMe {
    return sender.asMe(B, backend, ctx.arena, remote, ctx.repoConfig(), inCi(B, ctx));
}

/// In CI (`CI` set): the token there is a bot's.
pub fn inCi(comptime B: type, ctx: *const context.Context(B)) bool {
    return ctx.environ_map.get("CI") != null;
}

/// Where sending goes (`sender.pickTarget`): the only mirror, the default
/// with several, else the remote's forge. Null when none is.
pub fn target(
    comptime B: type,
    ctx: *context.Context(B),
    backend: *B,
    remote: []const u8,
) ?contract.Repository {
    return sender.targetOf(B, backend, ctx.arena, remote, ctx.repoConfig());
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
    if (sender.configured(B, backend, ctx.arena, remote) != null) return null;
    const r = target(B, ctx, backend, remote) orelse return null;
    var conn = forge_mod.open(B, ctx, r, .{}) orelse return null;
    defer conn.deinit();
    const forge = &conn.forge;
    const can = forge.canPush(ctx.arena) catch null;
    const site = r.forge.displayName();
    if (can == null) {
        if (conn.anonymous()) {
            ctx.err.print(
                "hint: without push access, your issues and comments can go to {s} as you:\n" ++
                    "      sign in with git issue auth login --host {s}, then sync again\n",
                .{ site, r.host },
            ) catch {};
            wanted(B, ctx, r, .push);
        }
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
    sender.remember(B, backend, ctx.arena, remote, yes) catch {
        ctx.err.print("warning: couldn't remember it in git config issue.{s}.send\n", .{
            remote,
        }) catch {};
    };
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
    c.* = .init(backend, sender.remoteKeyOf(arena, remote) catch return null, emails.items);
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
    report: ?*?sender.Result,
) u8 {
    var lock = @import("cmd/export.zig").Lock.take(B, ctx) orelse return common.exit_tempfail;
    defer lock.release(ctx);
    const arena = ctx.arena;
    const pick = sender.pickTarget(B, repo.backend, arena, remote, ctx.repoConfig());
    const r = pick.repository() orelse {
        const why = sender.whyNoTarget(arena, pick) catch return common.oom(ctx.err);
        ctx.err.print("error: can't tell which forge to send to: {s}\n", .{why}) catch {};
        return common.exit_error;
    };
    const site = r.forge.displayName();
    var conn = forge_mod.open(B, ctx, r, .{}) orelse return common.exit_error;
    defer conn.deinit();
    if (conn.anonymous()) {
        ctx.err.print(
            "error: sending to {s} takes your token: git issue auth login --host {s}\n",
            .{ site, r.host },
        ) catch {};
        wanted(B, ctx, r, .send);
        return common.exit_error;
    }
    var s = issuez.mirror.Sender(B, AnyForge).init(repo, &conn.forge);
    const result = s.run(arena, .{
        .remote = sender.remoteKeyOf(arena, remote) catch return common.oom(ctx.err),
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

/// A forge a token would have done more with, for `--json`'s `sign_in`.
pub fn wanted(
    comptime B: type,
    ctx: *context.Context(B),
    r: contract.Repository,
    purpose: issuez.auth.login.Purpose,
) void {
    if (ctx.sign_in == null) ctx.sign_in = .{ .repository = r, .purpose = purpose };
}

/// The connection sending as you before the push takes: only with a
/// token you saved; gh's own login can't say whose it is. Without one,
/// a note says so.
fn authorConnection(
    comptime B: type,
    ctx: *context.Context(B),
    remote: []const u8,
    r: contract.Repository,
) ?forge_mod.Connection {
    var conn = forge_mod.open(B, ctx, r, .{}) orelse return null;
    if (conn.credential) |cred| if (sender.AsMe.takes(cred.source)) return conn;
    conn.deinit();
    ctx.err.print(
        "note: not posting to {s} as you: no token saved for {s}\n" ++
            "      (git issue auth login --host {s}, or git config issue.{s}.send false)\n",
        .{ r.forge.displayName(), r.host, r.host, remote },
    ) catch {};
    wanted(B, ctx, r, .as_you);
    return null;
}

/// `--dry-run`: what would go to the forge `r` as you, counted here
/// (`issuez.mirror.sender.outgoing`), without asking the forge. Before
/// the push (`.author`) only with a token you saved.
pub fn preview(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    remote: []const u8,
    r: contract.Repository,
    mode: sender.Mode,
) void {
    const arena = ctx.arena;
    const key = sender.remoteKeyOf(arena, remote) catch return;
    if (!(sender.anyUnsettled(B, repo, arena, key) catch true)) return;
    if (mode == .author) {
        var conn = authorConnection(B, ctx, remote, r) orelse return;
        conn.deinit();
    }
    const n = sender.outgoing(B, repo, arena, key, r, mode, &.{}) catch |e| {
        ctx.err.print("warning: couldn't tell what would be sent: {s}\n", .{
            @errorName(e),
        }) catch {};
        return;
    };
    if (n.issues == 0 and n.comments == 0) return;
    ctx.out.print("Would send {d} {s}, {d} {s} to {s} as you\n", .{
        n.issues,
        if (n.issues == 1) "issue" else "issues",
        n.comments,
        if (n.comments == 1) "comment" else "comments",
        repoName(arena, r),
    }) catch {};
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
    as_me: sender.AsMe,
    report: ?*?sender.Result,
) void {
    var lock = @import("cmd/export.zig").Lock.take(B, ctx) orelse return;
    defer lock.release(ctx);
    const arena = ctx.arena;
    const r = as_me.repository;
    const site = r.forge.displayName();
    const key = sender.remoteKeyOf(arena, remote) catch return;
    // Every issue as the remote has it: nothing to send, no token to read
    // nor forge to ask (a push hook's sync, most of the time).
    if (!(sender.anyUnsettled(B, repo, arena, key) catch true)) return;
    var conn = authorConnection(B, ctx, remote, r) orelse return;
    defer conn.deinit();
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
    _ = sender.link(B, repo, arena, key, r) catch |e| {
        ctx.err.print("warning: couldn't record what went to {s}: {s}\n", .{
            site, @errorName(e),
        }) catch {};
    };
}

/// After a push that sent as you first: what the remote has now needs no
/// record.
pub fn forget(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    remote: []const u8,
) void {
    const key = sender.remoteKeyOf(ctx.arena, remote) catch return;
    sender.forget(B, repo, ctx.arena, key) catch {};
}

fn printResult(
    ctx: anytype,
    r: contract.Repository,
    result: sender.Result,
    author: bool,
) void {
    const out = ctx.out;
    const name = repoName(ctx.arena, r);
    const W = sender.What;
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
    if (result.posted() > 0) {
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
