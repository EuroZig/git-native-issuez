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
    \\number or a commit's ID. Files are named from the top of the repository.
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
    \\   comment [<patch>]   Comment on it, on lines of it (--path, --line), or answer
    \\                       a comment (--reply-to); with --draft kept here until the
    \\                       review
    \\   comments [<patch>]  Its threads, where their lines are now, or in another
    \\                       revision or the work tree (--at)
    \\   resolve [<patch>] <comment-id>  Settle the thread the comment is in
    \\   unresolve [<patch>] <comment-id>  Open it again
    \\   review [<patch>]    Submit your drafts with a verdict: --approve,
    \\                       --request-changes or --comment
    \\   drafts [<patch>]    Your comments not submitted yet (--edit, --delete, --clear)
    \\   merge [<patch>]     Merge it: into the branch on the remote, all or nothing,
    \\                       without checking anything out
    \\   reviewers [<patch>]  Who is to review it (--add, --remove)
    \\   ready [<patch>]     Ready for review: no draft any more
    \\   draft [<patch>]     A draft again: it can't be merged
    \\   close [<patch>]     Close it without merging
    \\   reopen [<patch>]    Open it again
    \\
    \\Options:
    \\   -t, --title <text>    The title (create); without one, one commit's message
    \\   -m, --message <text>  The description (create), what is new (update), the
    \\                         comment (comment, drafts --edit), the summary (review),
    \\                         the merge's message (merge), or why (close, reopen);
    \\                         repeat for more paragraphs
    \\   --base <branch>       The branch to merge into (create, update); default
    \\                         .gitissuez's defaultBase or the remote's. ls: only those
    \\   --head <branch>       The branch or commit to propose (create); the commit to
    \\                         record (update)
    \\   --draft               Not ready for review yet (create); only drafts (ls);
    \\                         only here until the review (comment)
    \\   --closes <issue-id>   An issue merging it closes (create, update; repeatable)
    \\   --no-closes <issue-id>  No longer closes it (update; repeatable)
    \\   --reviewer <email>    Ask for a review (create; repeatable)
    \\   -l, --label <label>   A label (create; repeatable)
    \\   --milestone <name>    The milestone (create)
    \\   -s, --state <state>   open (default), merged, closed or all (ls)
    \\   -a, --all             The same as --state all (ls)
    \\   --review-requested <who>  Only those that wait for this email's review, or
    \\                         me (ls)
    \\   --revision <revision>  Another than the current one (diff, checkout, comment,
    \\                         review); the one you looked at (merge)
    \\   --range <n>..<m>      From one revision to another (diff)
    \\   --path <file>         Only this file (diff, comments); the one to comment on
    \\                         (comment)
    \\   --line <n>            The line to comment on, or lines like 12-14; --lines is
    \\                         the same (comment)
    \\   --side <side>         new (default), or old: the file before the change
    \\                         (comment)
    \\   --reply-to <comment-id>  The comment it answers (comment)
    \\   --at <revision>       A revision, any commit, or worktree: the files as they
    \\                         are on disk (comments)
    \\   --approve             It can be merged (review)
    \\   --request-changes     It can't be merged like this (review)
    \\   --comment             Neither (review)
    \\   --edit <comment-id>   Another text, from -m, for a draft (drafts)
    \\   --delete <comment-id>  Drop a draft (drafts)
    \\   --clear               Drop them all (drafts)
    \\   --stat                Only the files and how much changed (diff)
    \\   --detach              On no branch (checkout)
    \\   --merge               With a merge commit, the default (merge)
    \\   --squash              As one commit (merge)
    \\   --rebase              Each commit again on top of the branch (merge)
    \\   --ff-only             Only if the branch hasn't moved on (merge)
    \\   --force               Despite missing approvals, change requests and open
    \\                         blockers (merge)
    \\   --delete-branch       The branch it comes from goes, here and there (merge)
    \\   --dry-run             Only say what would happen (merge)
    \\   --remote <remote>     Another one than git config issue.remote or origin
    \\                         (merge)
    \\   --no-remote           Into the branch here, pushing nothing (merge)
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
    comment,
    comments,
    resolve,
    unresolve,
    review,
    drafts,
    merge,
    reviewers,
    ready,
    draft,
    close,
    reopen,

    fn writes(s: Sub) bool {
        return switch (s) {
            .ls, .show, .diff, .checkout, .comments => false,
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
    line: ?[]const u8 = null,
    side: ?[]const u8 = null,
    reply_to: ?[]const u8 = null,
    at: ?[]const u8 = null,
    approve: bool = false,
    request_changes: bool = false,
    comment: bool = false,
    edit: ?[]const u8 = null,
    delete: ?[]const u8 = null,
    clear: bool = false,
    strategy: ?[]const u8 = null,
    force: bool = false,
    delete_branch: bool = false,
    dry_run: bool = false,
    remote: ?[]const u8 = null,
    no_remote: bool = false,
    add: List = .empty,
    remove: List = .empty,
    ids: bool = false,
    color: ?[]const u8 = null,
    json: bool = false,

    const Use = struct { []const u8, common.FlagAction, []const Sub };

    /// Each flag with the subcommands it goes with.
    fn uses(g: *Given) [41]Use {
        return .{
            .{ "-t --title", .{ .line = .{ &g.title, "title" } }, &.{.create} },
            .{
                "-m --message",
                .{ .list = &g.message },
                &.{ .create, .update, .comment, .review, .drafts, .merge, .close, .reopen },
            },
            .{ "--base", .{ .text = &g.base }, &.{ .create, .update, .ls } },
            .{ "--head", .{ .text = &g.head }, &.{ .create, .update } },
            .{ "--draft", .{ .on = &g.draft }, &.{ .create, .ls, .comment } },
            .{ "--closes", .{ .list = &g.closes }, &.{ .create, .update } },
            .{ "--no-closes", .{ .list = &g.no_closes }, &.{.update} },
            .{ "--reviewer", .{ .list = &g.reviewers }, &.{.create} },
            .{ "-l --label", .{ .label = &g.labels }, &.{.create} },
            .{ "--milestone", .{ .line = .{ &g.milestone, "milestone" } }, &.{.create} },
            .{ "-s --state", .{ .text = &g.state }, &.{.ls} },
            .{ "-a --all", .{ .constant = .{ &g.state, "all" } }, &.{.ls} },
            .{ "--review-requested", .{ .text = &g.review_requested }, &.{.ls} },
            .{
                "--revision",
                .{ .text = &g.revision },
                &.{ .diff, .checkout, .comment, .review, .merge },
            },
            .{ "--range", .{ .text = &g.range }, &.{.diff} },
            .{ "--path", .{ .list = &g.paths }, &.{ .diff, .comment, .comments } },
            .{ "--line --lines", .{ .text = &g.line }, &.{.comment} },
            .{ "--side", .{ .text = &g.side }, &.{.comment} },
            .{ "--reply-to", .{ .text = &g.reply_to }, &.{.comment} },
            .{ "--at", .{ .text = &g.at }, &.{.comments} },
            .{ "--approve", .{ .on = &g.approve }, &.{.review} },
            .{ "--request-changes", .{ .on = &g.request_changes }, &.{.review} },
            .{ "--comment", .{ .on = &g.comment }, &.{.review} },
            .{ "--edit", .{ .text = &g.edit }, &.{.drafts} },
            .{ "--delete", .{ .text = &g.delete }, &.{.drafts} },
            .{ "--clear", .{ .on = &g.clear }, &.{.drafts} },
            .{ "--merge", .{ .constant = .{ &g.strategy, "merge" } }, &.{.merge} },
            .{ "--squash", .{ .constant = .{ &g.strategy, "squash" } }, &.{.merge} },
            .{ "--rebase", .{ .constant = .{ &g.strategy, "rebase" } }, &.{.merge} },
            .{ "--ff-only", .{ .constant = .{ &g.strategy, "ff-only" } }, &.{.merge} },
            .{ "--force", .{ .on = &g.force }, &.{.merge} },
            .{ "--delete-branch", .{ .on = &g.delete_branch }, &.{.merge} },
            .{ "--dry-run", .{ .on = &g.dry_run }, &.{.merge} },
            .{ "--remote", .{ .text = &g.remote }, &.{.merge} },
            .{ "--no-remote", .{ .on = &g.no_remote }, &.{.merge} },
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
        // The long name.
        var names = std.mem.splitScalar(u8, u[0], ' ');
        var flag = names.first();
        if (flag.len == 2) flag = names.next() orelse flag;
        // Flags that set the same thing: the one that was given.
        if (u[1] == .constant and !std.mem.eql(
            u8,
            u[1].constant[0].*.?,
            u[1].constant[1],
        )) continue;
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
        .comment => run.comment(),
        .comments => run.comments(),
        .resolve, .unresolve => run.resolve(sub == .resolve),
        .review => run.review(),
        .drafts => run.drafts(),
        .merge => run.merge(),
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
    const Drafts = issuez.Drafts(B);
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

        fn onTerminal(r: Self) bool {
            return std.Io.File.stdout().isTty(r.ctx.io) catch false;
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
        fn wrote(r: Self, id: []const u8, did: bool, written: ?Oid) !u8 {
            const issue = (try r.repo.find(r.ctx.arena, id)) orelse return error.IssueDisappeared;
            const p = &issue.patch.?;
            var s = json.begin(r.ctx.out);
            try s.beginObject();
            try json.field(&s, "id", issue.id);
            try json.field(&s, "wrote", did);
            try s.objectField("revision");
            try s.write(if (p.current) |c| c + 1 else null);
            try json.oid(&s, "commit", if (p.latest()) |now| now.head else null);
            try json.oid(&s, "comment", written);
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
            const all = try r.repo.loadAll(arena);
            if (issuez.patches.openPatchOf(all, r.repo.doneStates(), proposal)) |i| return r.say(
                "patch {s} proposes '{s}' already; 'git issue patch update' records " ++
                    "its new commits",
                .{ uuid.shortId(i.id), proposal.head.? },
            );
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
            const gone = try arena.alloc([]const u8, g.no_closes.items.len);
            for (g.no_closes.items, gone) |prefix, *id|
                id.* = issue.patch.?.closesNamed(prefix) orelse try r.issueId(prefix);
            const did = try p.update(arena, issue.id, .{
                .commit = commit,
                .base = g.base,
                .note = try g.text(arena),
                .add_closes = try r.issueIds(g.closes.items),
                .remove_closes = gone,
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
            const real = B == issuez.backend.GitProcess;
            const look: output.Look = .{
                .color = real and mode.on(r.ctx),
                .terminal = real and (mode == .always or r.onTerminal()),
            };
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
                    try output.rangeDiff(w, pairs, look);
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
            if (g.stat) try output.stat(arena, w, d) else try output.diff(arena, w, d, look);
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

        /// `-m`'s text, which must say something.
        fn needText(r: Self) ![]const u8 {
            const text = (try r.given.text(r.ctx.arena)) orelse
                return r.usage("a text is required (-m)");
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) return r.usage("the text is empty");
            return text;
        }

        /// The one `--path`, from the top of the repository.
        fn path(r: Self) !?[]const u8 {
            const all = r.given.paths.items;
            if (all.len > 1) return r.usage("only one --path");
            if (all.len == 0) return null;
            return if (std.mem.startsWith(u8, all[0], "./")) all[0][2..] else all[0];
        }

        fn comment(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            const text = try r.needText();
            const file = try r.path();
            if (file == null) for ([_]struct { bool, []const u8 }{
                .{ g.line != null, "--line needs --path" },
                .{ g.side != null, "--side needs --path" },
                .{ g.revision != null, "--revision needs --path" },
            }) |x| if (x[0]) return r.usage(x[1]);
            if (file != null and g.reply_to != null)
                return r.usage("an answer is where the comment is: --reply-to goes without --path");
            const issue = try r.only();
            const p = &issue.patch.?;
            var about: issuez.engine.About = .{};
            if (g.reply_to) |to|
                about.reply_to = common.findCommentOid(r.ctx.err, issue, to) orelse
                    return error.Said;
            if (file) |name| {
                const revision = try r.revisionOf(p) orelse p.latest() orelse
                    return error.NoSuchRevision;
                const range = try r.commitsOf(p, revision);
                var code: issuez.code.Code(B) = .init(arena, r.repo.backend);
                const Side = issuez.format.review.Side;
                const Lines = issuez.format.review.Lines;
                about.anchor = try code.anchor(revision.head, range.base, .{
                    .path = name,
                    .side = Side.parse(g.side orelse "new") orelse
                        return r.usage("--side takes new or old"),
                    .lines = if (g.line) |l| Lines.parse(l) orelse
                        return r.usage("--line takes a line or lines, like 12 or 12-14") else null,
                });
            }
            const short = uuid.shortId(issue.id);
            if (g.draft) {
                const oid = try Drafts.init(r.repo).add(arena, issue.id, .{
                    .text = text,
                    .reply_to = about.reply_to,
                    .anchor = about.anchor,
                });
                if (g.json) return r.wrote(issue.id, true, oid);
                const hex = oid.hex();
                try r.ctx.out.print(
                    "Drafted comment {s} on patch {s}; 'git issue patch review' submits it\n",
                    .{ hex.short(), short },
                );
                return common.exit_ok;
            }
            const did = try r.repo.comment(
                arena,
                issue.id,
                .{ .text = text, .about = about },
                .{},
            );
            if (g.json) return r.wrote(issue.id, did.wrote, did.tip);
            const hex = did.tip.hex();
            try r.ctx.out.print("Added comment {s} to patch {s}\n", .{ hex.short(), short });
            return common.exit_ok;
        }

        fn comments(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            const file = try r.path();
            const id = (try r.only()).id;
            const read = try Drafts.init(r.repo).preview(arena, id);
            const p = &read.issue.patch.?;
            const target: issuez.code.Target = blk: {
                const text = g.at orelse {
                    const now = p.latest() orelse return error.NoSuchRevision;
                    break :blk .{ .revision = .{ .head = now.head, .base = now.base } };
                };
                if (std.mem.eql(u8, text, "worktree")) break :blk .work_tree;
                if (p.named(text)) |x|
                    break :blk .{ .revision = .{ .head = x.head, .base = x.base } };
                const other = (try r.repo.backend.commitOf(arena, text)) orelse
                    return r.say("--at takes worktree, a revision or a commit, not '{s}'", .{text});
                break :blk .{ .revision = .{ .head = other, .base = null } };
            };
            var code: issuez.code.Code(B) = .init(arena, r.repo.backend);
            const threads = try code.threads(&read.issue, target, file);
            const w = r.ctx.out;
            if (!g.json) {
                try output.threads(arena, w, .{
                    .issue = &read.issue,
                    .threads = threads,
                    .drafts = read.drafts,
                }, B == issuez.backend.GitProcess and r.onTerminal());
                return common.exit_ok;
            }
            var s = json.begin(w);
            try s.beginObject();
            try json.field(&s, "id", id);
            if (target == .work_tree) try json.field(&s, "at", "worktree") else {
                try json.oid(&s, "at", target.revision.head);
            }
            try s.objectField("threads");
            try json.threads(&s, arena, .{
                .issue = &read.issue,
                .threads = threads,
                .drafts = read.drafts,
            });
            try s.endObject();
            try json.end(&s);
            return common.exit_ok;
        }

        fn resolve(r: Self, settled: bool) !u8 {
            const words = r.given.words.items;
            if (words.len == 0 or words.len > 2) return r.usage("which comment?");
            const issue = try r.named(if (words.len == 2) words[0] else null);
            const target = common.findCommentOid(r.ctx.err, issue, words[words.len - 1]) orelse
                return error.Said;
            const did = try r.repo.commentEvent(r.ctx.arena, issue.id, .{
                .target = target,
                .event = if (settled) .resolve else .unresolve,
            }, .{});
            const root = model.threadRoot(&issue, target);
            if (r.given.json) return r.wrote(issue.id, did.wrote, root);
            const hex = root.hex();
            try r.ctx.out.print("Thread {s} is {s}{s}\n", .{
                hex.short(),
                if (did.wrote) "" else "already ",
                if (settled) "resolved" else "open",
            });
            return common.exit_ok;
        }

        fn review(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            const n = @as(u8, @intFromBool(g.approve)) + @intFromBool(g.request_changes) +
                @intFromBool(g.comment);
            if (n != 1) return r.usage("say --approve, --request-changes or --comment");
            const issue = try r.only();
            const p = &issue.patch.?;
            const revision = try r.revisionOf(p) orelse p.latest() orelse
                return error.NoSuchRevision;
            const all: Drafts = .init(r.repo);
            const drafted = (try all.list(arena, issue.id)).len;
            const text = try g.text(arena);
            if (g.comment and drafted == 0 and text == null)
                return r.usage("nothing to say: no drafts, and no -m");
            const did = all.submit(arena, issue.id, .{
                .verdict = if (g.approve)
                    .approve
                else if (g.request_changes) .request_changes else .comment,
                .revision = revision.head,
                .text = text,
            }, .{}) catch |e| switch (e) {
                error.EmptyText => return r.usage("the text is empty"),
                else => |x| return x,
            };
            const oid = if (did.kind == .review) did.tip else null;
            if (g.json) return r.wrote(issue.id, did.wrote, oid);
            const w = r.ctx.out;
            try w.print("{s} {f} of patch {s}", .{
                if (g.approve) "Approved" else if (g.request_changes)
                    "Requested changes on"
                else
                    "Reviewed",
                output.revision(p, revision.head),
                uuid.shortId(issue.id),
            });
            if (drafted > 0) try w.print(" ({d} comment{s})", .{
                drafted,
                if (drafted == 1) "" else "s",
            });
            try w.writeByte('\n');
            const me = (try r.repo.backend.identity(arena)).author.email;
            if (g.approve and std.ascii.eqlIgnoreCase(me, p.author.email))
                try r.ctx.err.writeAll("note: it is your own patch: the approval doesn't count\n");
            return common.exit_ok;
        }

        fn drafts(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            const n = @as(u8, @intFromBool(g.edit != null)) +
                @intFromBool(g.delete != null) + @intFromBool(g.clear);
            if (n > 1) return r.usage("only one of --edit, --delete and --clear");
            if (g.edit == null and g.message.items.len > 0) return r.usage("-m goes with --edit");
            const text = if (g.edit != null) try r.needText() else "";
            const issue = try r.only();
            const all: Drafts = .init(r.repo);
            const read = try all.preview(arena, issue.id);
            const short = uuid.shortId(issue.id);
            const w = r.ctx.out;
            if (n == 0) {
                if (g.json) return r.usage("--json goes with --edit, --delete and --clear; see " ++
                    "comments --json");
                for (try all.list(arena, issue.id)) |c| {
                    const hex = c.oid.hex();
                    try w.print("{s} ", .{hex.short()});
                    if (c.anchor) |a|
                        try w.print("{f}: ", .{output.where(a.path, a.side, a.lines)});
                    try w.print("{s}\n", .{c.subject});
                }
                return common.exit_ok;
            }
            const wanted = g.edit orelse g.delete;
            const target = if (wanted) |prefix| try r.draftNamed(read.drafts, prefix) else null;
            if (g.edit != null) {
                const oid = try all.edit(arena, issue.id, target.?, text);
                if (g.json) return r.wrote(issue.id, true, oid);
                const hex = oid.hex();
                try w.print("Draft {s} on patch {s} is rewritten\n", .{ hex.short(), short });
                return common.exit_ok;
            }
            try all.remove(arena, issue.id, target);
            if (g.json) return r.wrote(issue.id, true, null);
            const count: usize = if (target == null) read.drafts.len else 1;
            try w.print("Dropped {d} draft{s} on patch {s}\n", .{
                count,
                if (count == 1) "" else "s",
                short,
            });
            return common.exit_ok;
        }

        fn draftNamed(r: Self, all: []const Oid, prefix: []const u8) !Oid {
            var found: ?Oid = null;
            for (all) |oid| {
                const hex = oid.hex();
                if (!std.mem.startsWith(u8, hex.slice(), prefix)) continue;
                if (found != null) return r.say("ambiguous draft '{s}'", .{prefix});
                found = oid;
            }
            return found orelse error.DraftNotFound;
        }

        fn merge(r: Self) !u8 {
            const arena = r.ctx.arena;
            const g = r.given;
            if (g.remote != null and g.no_remote)
                return r.usage("--remote doesn't go with --no-remote");
            const issue = try r.only();
            const p = &issue.patch.?;
            const revision = try r.revisionOf(p);
            const remote = if (g.no_remote) null else g.remote orelse
                try issuez.sync.defaultRemote(B, arena, r.repo.backend);
            if (g.remote) |name| {
                for (try r.repo.backend.remoteNames(arena)) |n| {
                    if (std.mem.eql(u8, n, name)) break;
                } else return r.say("no remote '{s}' here", .{name});
            }
            const strategy: issuez.patch_merge.Strategy = if (g.strategy) |s|
                issuez.patch_merge.Strategy.parse(s).?
            else
                .default;
            const outcome = try issuez.PatchMerge(B).init(r.repo, remote).merge(arena, issue.id, .{
                .strategy = strategy,
                .revision = if (revision) |x| x.head else null,
                .rules = .{ .base_or = if (r.ctx.repoConfig()) |c| c.patches.rules() else .{} },
                .force = g.force,
                .message = try g.text(arena),
                .delete_head = g.delete_branch,
                .progress = r.ctx.sync_progress,
            }, .{ .dry_run = g.dry_run });
            if (g.json) {
                try output.mergedJson(arena, r.ctx.out, .{
                    .id = issue.id,
                    .strategy = strategy,
                    .dry_run = g.dry_run,
                    .remote = remote,
                }, outcome);
            } else try output.merged(r.ctx.out, r.ctx.err, .{
                .id = issue.id,
                .strategy = strategy,
                .dry_run = g.dry_run,
                .remote = remote,
            }, outcome);
            return if (outcome == .merged) common.exit_ok else common.exit_error;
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
