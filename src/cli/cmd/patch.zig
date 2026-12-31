//! `git issue patch <subcommand> ...`

const std = @import("std");
const context = @import("../context.zig");
const common = @import("../common.zig");
const ext_flags = @import("../ext_flags.zig");
const json = @import("../json.zig");
const output = @import("../patch_output.zig");
const show = @import("show.zig");
const issuez = @import("issuez");
const uuid = issuez.format.uuid;
const model = issuez.model.patch;
const Issue = issuez.engine.Issue;
const Oid = issuez.engine.Oid;

pub const help =
    \\usage: git issue patch <subcommand> [options]
    \\
    \\Propose changes, review and merge them. A patch is an issue with the
    \\commits to be merged: it is named like one, and labels, milestones,
    \\comments and reactions work on it as on any issue. <patch> may be left
    \\out for the open patch that comes from the branch checked out. Each new
    \\version of the commits is a revision, counted from 1; <revision> is that
    \\number or a commit's ID.
    \\
    \\Subcommands:
    \\   create [<title>]    Propose the branch checked out, or --head
    \\   ls                  List open patches; the options pick others, or those that
    \\                       wait for your review
    \\   show [<patch>]      Show a patch, its reviews and comments, and whether it
    \\                       can be merged
    \\   update [<patch>]    Record the branch's new commits as a revision (-m says
    \\                       what is new); a sync does it for a branch on the remote
    \\   diff [<patch>]      What it changes, or with --range what changed between two
    \\                       revisions, commit by commit
    \\   checkout [<patch>]  Switch to its branch, made or moved forward if needed
    \\   reviewers [<patch>]  Who is to review it (--add, --remove)
    \\   ready [<patch>]     Ready for review: no draft any more
    \\   draft [<patch>]     A draft again: it can't be merged
    \\   close [<patch>]     Close it without merging
    \\   reopen [<patch>]    Open it again
    \\
    \\Options:
    \\   -t, --title <text>    The title (create); without one, one commit's message
    \\   -m, --message <text>  The description (create), what is new (update), or why
    \\                         (close, reopen); repeat for more paragraphs
    \\   --base <branch>       The branch to merge into (create, update); default
    \\                         .gitissuez's defaultBase or the remote's. ls: only those
    \\   --head <branch>       The branch or commit to propose (create); the commit to
    \\                         record (update)
    \\   --draft               Not ready for review yet (create); only drafts (ls)
    \\   --closes <issue-id>   An issue merging it closes (create, update; repeatable)
    \\   --no-closes <issue-id>  No longer closes it (update; repeatable)
    \\   --reviewer <email>    Ask for a review (create; repeatable)
    \\   -l, --label <label>   A label (create; repeatable)
    \\   --milestone <name>    The milestone (create)
    \\   -s, --state <state>   open (default), merged, closed or all (ls)
    \\   -a, --all             The same as --state all (ls)
    \\   --review-requested <who>  Only those that wait for this email's review, or
    \\                         me (ls)
    \\   --revision <revision>  Another than the current one (diff, checkout)
    \\   --range <n>..<m>      From one revision to another (diff)
    \\   --path <file>         Only this file (diff; repeatable)
    \\   --stat                Only the files and how much changed (diff)
    \\   --detach              On no branch (checkout)
    \\   --add <email>         Ask for a review (reviewers; repeatable)
    \\   --remove <email>      Don't ask any more (reviewers; repeatable)
    \\   --ids                 Each comment's ID (show)
    \\   --color <when>        auto (on a terminal, unless NO_COLOR is set), always or
    \\                         never (show, diff)
    \\   --json                The result as JSON (docs/json.md)
    \\   --local               Here only, though this clone sends through a forge
    \\   -h, --help            Show this help
    \\
;

pub const Sub = enum {
    create,
    ls,
    show,
    update,
    diff,
    checkout,
    reviewers,
    ready,
    draft,
    close,
    reopen,

    fn writes(s: Sub) bool {
        return switch (s) {
            .ls, .show, .diff, .checkout => false,
            else => true,
        };
    }
};

const List = std.ArrayList([]const u8);

/// What was given, by flag.
const Given = struct {
    words: List = .empty,
    title: ?[]const u8 = null,
    message: List = .empty,
    base: ?[]const u8 = null,
    head: ?[]const u8 = null,
    draft: bool = false,
    closes: List = .empty,
    no_closes: List = .empty,
    reviewers: List = .empty,
    labels: List = .empty,
    milestone: ?[]const u8 = null,
    state: ?[]const u8 = null,
    review_requested: ?[]const u8 = null,
    revision: ?[]const u8 = null,
    range: ?[]const u8 = null,
    paths: List = .empty,
    stat: bool = false,
    detach: bool = false,
    add: List = .empty,
    remove: List = .empty,
    ids: bool = false,
    color: ?[]const u8 = null,
    json: bool = false,

    const Use = struct { []const u8, common.FlagAction, []const Sub };

    /// Each flag with the subcommands it goes with.
    fn uses(g: *Given) [22]Use {
        return .{
            .{ "-t --title", .{ .line = .{ &g.title, "title" } }, &.{.create} },
            .{
                "-m --message",
                .{ .list = &g.message },
                &.{ .create, .update, .close, .reopen },
            },
            .{ "--base", .{ .text = &g.base }, &.{ .create, .update, .ls } },
            .{ "--head", .{ .text = &g.head }, &.{ .create, .update } },
            .{ "--draft", .{ .on = &g.draft }, &.{ .create, .ls } },
            .{ "--closes", .{ .list = &g.closes }, &.{ .create, .update } },
            .{ "--no-closes", .{ .list = &g.no_closes }, &.{.update} },
            .{ "--reviewer", .{ .list = &g.reviewers }, &.{.create} },
            .{ "-l --label", .{ .label = &g.labels }, &.{.create} },
            .{ "--milestone", .{ .line = .{ &g.milestone, "milestone" } }, &.{.create} },
            .{ "-s --state", .{ .text = &g.state }, &.{.ls} },
            .{ "-a --all", .{ .constant = .{ &g.state, "all" } }, &.{.ls} },
            .{ "--review-requested", .{ .text = &g.review_requested }, &.{.ls} },
            .{ "--revision", .{ .text = &g.revision }, &.{ .diff, .checkout } },
            .{ "--range", .{ .text = &g.range }, &.{.diff} },
            .{ "--path", .{ .list = &g.paths }, &.{.diff} },
            .{ "--stat", .{ .on = &g.stat }, &.{.diff} },
            .{ "--detach", .{ .on = &g.detach }, &.{.checkout} },
            .{ "--add", .{ .list = &g.add }, &.{.reviewers} },
            .{ "--remove", .{ .list = &g.remove }, &.{.reviewers} },
            .{ "--ids", .{ .on = &g.ids }, &.{.show} },
            .{ "--color", .{ .text = &g.color }, &.{ .show, .diff } },
        };
    }

    /// `-m`s as paragraphs; null without one.
    fn text(g: Given, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        if (g.message.items.len == 0) return null;
        return try std.mem.join(arena, "\n\n", g.message.items);
    }
};

fn isGiven(action: common.FlagAction) bool {
    return switch (action) {
        .text => |t| t.* != null,
        .line => |l| l[0].* != null,
        .list, .label => |l| l.items.len > 0,
        .on => |b| b.*,
        .off => |b| !b.*,
        .constant => |c| c[0].* != null,
    };
}

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    const arena = ctx.arena;
    if (argv.len == 0) return common.missing(ctx.err, "patch", "subcommand is required");
    if (common.isHelp(argv[0])) {
        ctx.out.writeAll(help) catch {};
        return common.exit_ok;
    }
    const sub = std.meta.stringToEnum(Sub, argv[0]) orelse {
        ctx.err.print("error: unknown patch subcommand '{s}'\n", .{argv[0]}) catch {};
        return common.exit_error;
    };
    var given: Given = .{};
    const uses = given.uses();
    var flags: [uses.len + 1]common.Flag = undefined;
    for (uses, flags[0..uses.len]) |u, *f| f.* = .{ u[0], u[1] };
    flags[uses.len] = .{ "--json", .{ .on = &given.json } };
    if (common.parseArgs(ctx, argv[1..], .{
        .command = "patch",
        .writes = sub.writes(),
        .help = help,
        .positionals = .{ .words = &given.words },
        .flags = &flags,
    })) |exit| return exit;
    for (uses) |u| {
        if (!isGiven(u[1]) or std.mem.findScalar(Sub, u[2], sub) != null) continue;
        const flag = u[0][if (std.mem.find(u8, u[0], " ")) |i| i + 1 else 0..];
        var with: std.Io.Writer.Allocating = .init(arena);
        for (u[2], 0..) |s, i| with.writer.print("{s}{t}", .{
            if (i == 0) "" else if (i + 1 == u[2].len) " and " else ", ",
            s,
        }) catch return common.oom(ctx.err);
        const text = std.fmt.allocPrint(arena, "{s} goes with {s}", .{ flag, with.written() });
        return common.missing(ctx.err, "patch", text catch return common.oom(ctx.err));
    }

    const repo = (if (sub.writes())
        common.openRepoForWrite(B, ctx)
    else
        common.openRepo(B, ctx)) orelse return common.exit_fatal;
    const run: Run(B) = .{ .ctx = ctx, .repo = repo, .given = given };
    return (switch (sub) {
        .create => run.create(),
        .ls => run.ls(),
        .show => run.show_(),
        .update => run.update(),
        .diff => run.diff(),
        .checkout => run.checkout(),
        .reviewers => run.reviewers(),
        .ready, .draft => run.setDraft(sub == .draft),
        .close, .reopen => run.setClosed(sub == .close),
    }) catch |e| switch (e) {
        error.Said, error.WriteFailed => common.exit_error,
        else => common.repoFailed(B, ctx, e),
    };
}

fn Run(comptime B: type) type {
    const P = issuez.Patches(B);
    return struct {
        const Self = @This();

        ctx: *context.Context(B),
        repo: issuez.engine.Repo(B),
        given: Given,

        /// `error.Said`: refused, and already told why.
        fn say(r: Self, comptime fmt: []const u8, args: anytype) error{Said} {
            r.ctx.err.print("error: " ++ fmt ++ "\n", args) catch {};
            return error.Said;
        }

        fn usage(r: Self, what: []const u8) error{Said} {
            _ = common.missing(r.ctx.err, "patch", what);
            return error.Said;
        }

        fn patches(r: Self) !P {
            return .init(r.repo, try issuez.sync.defaultRemote(B, r.ctx.arena, r.repo.backend));
        }

        fn issueId(r: Self, prefix: []const u8) error{Said}![]const u8 {
            const ref = common.resolveOne(B, r.repo, r.ctx.arena, r.ctx.err, prefix) orelse
                return error.Said;
            return ref.id();
        }

        fn issueIds(r: Self, prefixes: []const []const u8) ![]const []const u8 {
            const out = try r.ctx.arena.alloc([]const u8, prefixes.len);
            for (prefixes, out) |p, *id| id.* = try r.issueId(p);
            return out;
        }

        fn assignees(r: Self, emails: []const []const u8) ![]issuez.format.fields.Assignee {
            const out = try r.ctx.arena.alloc(issuez.format.fields.Assignee, emails.len);
            for (emails, out) |email, *a| {
                if (email.len == 0) return r.say("a reviewer is an email address", .{});
                if (!common.validateAssigneeLine(r.ctx.err, email)) return error.Said;
                a.* = common.assigneeOf(email);
            }
            return out;
        }

        /// The one patch a subcommand takes.
        fn only(r: Self) !Issue {
            const words = r.given.words.items;
            if (words.len > 1) return r.usage("only one patch");
            return r.named(if (words.len > 0) words[0] else null);
        }

        /// The patch of that ID; without one the open patch from the branch
        /// checked out.
        fn named(r: Self, prefix: ?[]const u8) !Issue {
            const arena = r.ctx.arena;
            if (prefix) |p| {
                const ref = common.resolveOne(B, r.repo, arena, r.ctx.err, p) orelse
                    return error.Said;
                const issue = try r.repo.load(arena, ref);
                return if (issue.patch == null) error.NotAPatch else issue;
            }
            const head = try r.repo.backend.symbolicRef(arena, "HEAD");
            const branch = (if (head) |h| issuez.patches.branchName(h) else null) orelse
                return r.usage("which patch? No branch is checked out");
            const found = try r.from(branch);
            if (found.len == 1) return found[0];
            if (found.len == 0) return r.usage(try std.fmt.allocPrint(
                arena,
                "which patch? No open one comes from '{s}'",
                .{branch},
            ));
            r.say("several patches come from '{s}'; name one:", .{branch}) catch {};
            for (found) |i| try r.ctx.err.print("  {s} {s}\n", .{ uuid.shortId(i.id), i.title });
            return error.Said;
        }

        /// The open patches that come from `branch`.
        fn from(r: Self, branch: []const u8) ![]const Issue {
            var found: std.ArrayList(Issue) = .empty;
            for (try r.repo.loadAll(r.ctx.arena)) |i| {
                const p = i.patch orelse continue;
                if (i.deleted or r.repo.isDone(i)) continue;
                const name = issuez.patches.branchName(p.head orelse continue) orelse continue;
                if (std.mem.eql(u8, name, branch)) try found.append(r.ctx.arena, i);
            }
            return found.items;
        }

        fn revisionOf(r: Self, p: *const model.Patch) !?model.Revision {
            return try r.revisionNamed(p, r.given.revision orelse return null);
        }

        fn revisionNamed(r: Self, p: *const model.Patch, text: []const u8) !model.Revision {
            return p.named(text) orelse
                r.say("no revision '{s}' (it has {d})", .{ text, p.revisions.len });
        }

        /// The commits of a revision, for a diff.
        fn commitsOf(
            r: Self,
            p: *const model.Patch,
            revision: model.Revision,
        ) !issuez.backend.diff.Range {
            const base = revision.base orelse return r.say(
                "it isn't recorded what {f} is based on",
                .{output.revision(p, revision.head)},
            );
            const code = try r.patches();
            for ([_]Oid{ base, revision.head }) |oid| {
                if (try code.commitAt(r.ctx.arena, oid) != null) continue;
                const hex = oid.hex();
                return r.say("commit {s} isn't here; 'git issue sync' fetches it", .{hex.short()});
            }
            return .{ .base = base, .head = revision.head };
        }

        /// After a write, for `--json`: `{ "id", "wrote", "revision",
        /// "commit", "comment" }`.
        fn wrote(r: Self, id: []const u8, did: bool, comment: ?Oid) !u8 {
            const issue = (try r.repo.find(r.ctx.arena, id)) orelse return error.IssueDisappeared;
            const p = &issue.patch.?;
            var s = json.begin(r.ctx.out);
            try s.beginObject();
            try json.field(&s, "id", issue.id);
            try json.field(&s, "wrote", did);
            try s.objectField("revision");
            try s.write(if (p.current) |c| c + 1 else null);
            try json.oid(&s, "commit", if (p.latest()) |now| now.head else null);
            try json.oid(&s, "comment", comment);
            try s.endObject();
            try json.end(&s);
            return common.exit_ok;
        }

        // ─── The subcommands ───────────────────────────────────────────

        fn create(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            const words = try std.mem.join(arena, " ", g.words.items);
            if (words.len > 0 and g.title != null) return r.usage("give the title once");
            const closes = try r.issueIds(g.closes.items);
            const asked = try r.assignees(g.reviewers.items);
            const p = try r.patches();
            const base = g.base orelse
                try p.defaultBase(arena, if (r.ctx.repoConfig()) |c| c.patches else .{});
            const proposal = try p.propose(arena, base, g.head);
            if (proposal.head) |head| for (try r.from(head)) |i| {
                if (!std.mem.eql(u8, i.patch.?.base orelse "", base)) continue;
                return r.say(
                    "patch {s} proposes '{s}' already; 'git issue patch update' records " ++
                        "its new commits",
                    .{ uuid.shortId(i.id), head },
                );
            };
            var title = g.title orelse words;
            var body = try g.text(arena);
            if (title.len == 0) {
                const says = (try p.describe(arena, proposal.revision)) orelse
                    return r.usage("a title is required for several commits");
                title = says.title;
                if (body == null) body = says.body;
            }
            if (common.hasNewline(title)) return r.say("title must not contain newlines", .{});
            const ms = ext_flags.resolveMilestone(B, r.ctx, r.repo, .{}, g.milestone, null) orelse
                return error.Said;
            var spec = proposal.spec();
            spec.draft = g.draft;
            spec.closes = closes;
            spec.reviewers = asked;
            const created = try r.repo.create(arena, .{
                .title = title,
                .body = body orelse "",
                .labels = g.labels.items,
                .milestone = ms.edit(),
                .patch = spec,
            }, .{});
            if (g.json) return r.wrote(created.id, true, null);
            try r.ctx.out.print("Created patch {s}: {s}\n", .{ uuid.shortId(created.id), title });
            return common.exit_ok;
        }

        fn ls(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            if (g.words.items.len > 0) return r.usage("ls takes no patch");
            const State = enum { open, merged, closed, all };
            const state = std.meta.stringToEnum(State, g.state orelse "open") orelse
                return r.say("--state takes open, merged, closed or all", .{});
            const who = if (g.review_requested) |w| (if (std.mem.eql(u8, w, "me"))
                (try r.repo.backend.identity(arena)).author.email
            else
                w) else null;
            const all = try r.repo.loadAll(arena);
            const sorted = try issuez.query.list(arena, all, .{
                .done = null,
                .patches = true,
            }, .{});
            var listed: std.ArrayList(Issue) = .empty;
            for (sorted) |i| {
                const p = &i.patch.?;
                const status = model.statusOf(&i, r.repo.doneStates());
                const wanted = switch (state) {
                    .open => status == .open or status == .draft,
                    .merged => status == .merged,
                    .closed => status == .closed,
                    .all => true,
                };
                if (!wanted or (g.draft and !p.draft)) continue;
                if (g.base) |b| if (!std.mem.eql(u8, p.base orelse "", b)) continue;
                if (who) |email| if (!p.awaitsReviewOf(email)) continue;
                try listed.append(arena, i);
            }
            if (!g.json) {
                for (listed.items) |*i| try output.line(arena, r.ctx.out, i, r.repo.doneStates());
                return common.exit_ok;
            }
            const proj = ext_flags.projectIssues(B, r.ctx, r.repo, all) orelse return error.Said;
            var s = json.begin(r.ctx.out);
            try s.beginArray();
            for (listed.items) |i| try json.issue(&s, arena, i, .{
                .projection = proj,
                .mirrors = r.ctx.mirrors(),
            });
            try s.endArray();
            try json.end(&s);
            return common.exit_ok;
        }

        fn show_(r: Self) !u8 {
            const color = show.Color.parse(r.ctx.err, r.given.color) orelse return error.Said;
            const issue = try r.only();
            const ref: issuez.engine.IssueRef = .{
                .name = try std.mem.concat(r.ctx.arena, u8, &.{ "refs/issues/", issue.id }),
                .tip = issue.tip,
            };
            return show.print(B, r.ctx, r.repo, ref, .{
                .ids = r.given.ids,
                .json = r.given.json,
                .color = color,
            });
        }

        fn update(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            const issue = try r.only();
            const before = issue.patch.?.current;
            const p = try r.patches();
            const commit = if (g.head) |h| (try p.propose(
                arena,
                g.base orelse issue.patch.?.base orelse return error.NoSuchBase,
                h,
            )).revision.head else null;
            const did = try p.update(arena, issue.id, .{
                .commit = commit,
                .base = g.base,
                .note = try g.text(arena),
                .add_closes = try r.issueIds(g.closes.items),
                .remove_closes = try r.issueIds(g.no_closes.items),
            }, .{});
            if (g.json) return r.wrote(issue.id, did.wrote, null);
            const now = ((try r.repo.find(arena, issue.id)) orelse
                return error.IssueDisappeared).patch.?;
            const short = uuid.shortId(issue.id);
            const w = r.ctx.out;
            const hex = now.latest().?.head.hex();
            if (!did.wrote) try w.print(
                "Patch {s} has these commits already: revision {d} ({s})\n",
                .{ short, now.current.? + 1, hex.short() },
            ) else if (before == now.current) try w.print("Updated patch {s}\n", .{short}) else {
                try w.print(
                    "Patch {s} is at revision {d} now ({s})\n",
                    .{ short, now.current.? + 1, hex.short() },
                );
            }
            return common.exit_ok;
        }

        fn diff(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            const w = r.ctx.out;
            const mode = show.Color.parse(r.ctx.err, g.color) orelse return error.Said;
            const color = B == issuez.backend.GitProcess and mode.on(r.ctx);
            const issue = try r.only();
            const p = &issue.patch.?;
            if (g.range) |text| {
                if (g.revision != null or g.stat or g.paths.items.len > 0)
                    return r.usage("--range goes without --revision, --path and --stat");
                const dots = std.mem.find(u8, text, "..") orelse
                    return r.usage("--range takes two revisions, like 1..2");
                const old = try r.revisionNamed(p, text[0..dots]);
                const new = try r.revisionNamed(p, text[dots + 2 ..]);
                const pairs = try r.repo.backend.rangeDiff(
                    arena,
                    try r.commitsOf(p, old),
                    try r.commitsOf(p, new),
                );
                if (!g.json) {
                    try output.rangeDiff(w, pairs, color);
                    return common.exit_ok;
                }
                var s = json.begin(w);
                try s.beginObject();
                try json.field(&s, "id", issue.id);
                try json.oid(&s, "from", old.head);
                try json.oid(&s, "to", new.head);
                try json.rangeDiff(&s, pairs);
                try s.endObject();
                try json.end(&s);
                return common.exit_ok;
            }
            const revision = try r.revisionOf(p) orelse p.latest() orelse
                return error.NoSuchRevision;
            const range = try r.commitsOf(p, revision);
            const d = try r.repo.backend.diffCommits(arena, range.base, range.head, .{
                .hunks = !g.stat,
                .paths = g.paths.items,
            });
            if (g.json) {
                var s = json.begin(w);
                try s.beginObject();
                try json.field(&s, "id", issue.id);
                try json.field(&s, "revision", p.numberOf(revision.head).?);
                try json.oid(&s, "commit", revision.head);
                try json.oid(&s, "base", revision.base);
                try json.diff(&s, d);
                try s.endObject();
                try json.end(&s);
                return common.exit_ok;
            }
            if (d.too_long) return r.say(
                "the change is too long to print; ask for files with --path (--stat lists them)",
                .{},
            );
            if (g.stat) try output.stat(arena, w, d) else try output.diff(arena, w, d, color);
            return common.exit_ok;
        }

        fn checkout(r: Self) !u8 {
            const g = r.given;
            const issue = try r.only();
            const p = &issue.patch.?;
            const revision = try r.revisionOf(p);
            const at = try (try r.patches()).checkout(
                r.ctx.arena,
                issue.id,
                if (revision) |x| x.head else null,
                g.detach,
            );
            if (g.json) {
                var s = json.begin(r.ctx.out);
                try s.beginObject();
                try json.field(&s, "id", issue.id);
                try json.oid(&s, "commit", at.commit);
                try json.optional(&s, "branch", at.branch);
                try json.field(&s, "created", at.created);
                try s.endObject();
                try json.end(&s);
                return common.exit_ok;
            }
            const hex = at.commit.hex();
            const what = output.revision(p, at.commit);
            const w = r.ctx.out;
            const branch = at.branch orelse {
                try w.print("At {f} ({s}), on no branch\n", .{ what, hex.short() });
                return common.exit_ok;
            };
            try w.print("On {s}'{s}'", .{ if (at.created) "the new branch " else "", branch });
            if (what.number != null) {
                try w.print(" at {f} ({s})\n", .{ what, hex.short() });
            } else try w.writeAll(
                ", with commits the patch hasn't yet (see 'git issue patch update')\n",
            );
            return common.exit_ok;
        }

        fn reviewers(r: Self) !u8 {
            const g = r.given;
            const issue = try r.only();
            const change = g.add.items.len > 0 or g.remove.items.len > 0;
            if (!change) {
                if (g.json) return r.usage("--json goes with --add and --remove; see show --json");
                for (issue.patch.?.reviewers) |a| try r.ctx.out.print("{s}\n", .{a.email});
                return common.exit_ok;
            }
            const did = try r.repo.edit(r.ctx.arena, issue.id, .{ .patch = .{
                .add_reviewers = try r.assignees(g.add.items),
                .remove_reviewers = g.remove.items,
            } }, .{});
            if (g.json) return r.wrote(issue.id, did.wrote, null);
            try r.ctx.out.print("{s} {s}\n", .{
                if (did.wrote) "Updated patch" else "Nothing to change on patch",
                uuid.shortId(issue.id),
            });
            return common.exit_ok;
        }

        fn setDraft(r: Self, draft: bool) !u8 {
            const issue = try r.only();
            const did = try r.repo.edit(
                r.ctx.arena,
                issue.id,
                .{ .patch = .{ .draft = draft } },
                .{},
            );
            if (r.given.json) return r.wrote(issue.id, did.wrote, null);
            try r.ctx.out.print("Patch {s} is {s}{s}\n", .{
                uuid.shortId(issue.id),
                if (did.wrote) "" else "already ",
                if (draft) "a draft" else "ready for review",
            });
            return common.exit_ok;
        }

        fn setClosed(r: Self, closed: bool) !u8 {
            const arena = r.ctx.arena;
            // The branch has open ones only.
            if (!closed and r.given.words.items.len == 0) return r.usage("which patch?");
            const issue = try r.only();
            const did = try r.repo.setState(arena, issue.id, .{
                .state = if (closed) .closed else .open,
                .message = try r.given.text(arena),
            }, .{});
            if (r.given.json) return r.wrote(issue.id, did.wrote, null);
            const short = uuid.shortId(issue.id);
            const what = if (closed) "closed" else "open";
            try if (did.wrote)
                r.ctx.out.print("Patch {s} is {s}\n", .{ short, what })
            else
                r.ctx.out.print("Patch {s} is already {s}\n", .{ short, what });
            return common.exit_ok;
        }
    };
}
