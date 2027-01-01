//! Commands as data. The fuzzer and the simulator tests build a `Command`,
//! render it with `argv` for the CLI, and hand the same value to the
//! oracle, which so never parses arguments. Issue IDs stay prefixes: the
//! oracle resolves them itself.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Command = union(enum) {
    /// Prints only, or isn't a command at all: nothing may change. As argv.
    read: []const []const u8,
    init: Init,
    create: Create,
    comment: Comment,
    state: State,
    edit: Edit,
    merge: Sync,
    push: Sync,
    sync: Sync,
    quarantine: Quarantine,
    close: Lifecycle,
    reopen: Lifecycle,
    delete: Lifecycle,
    restore: Lifecycle,
    comment_event: CommentEvent,
    milestone: Milestone,
    attach: Attach,
    react: React,
    purge: Purge,
    patch: Patch,
    /// `fsck --repair`.
    repair,

    /// The CLI's name for it, for messages and statistics.
    pub fn verb(c: Command) []const u8 {
        return switch (c) {
            .read => |words| if (words.len > 0) words[0] else "help",
            .comment_event => "comment",
            .attach => |a| if (a.sub == .comment) "comment" else "attach",
            .repair => "fsck",
            .patch => |p| switch (p.sub) {
                inline else => |s| "patch " ++ @tagName(s),
            },
            else => @tagName(c),
        };
    }

    /// Writes to issues, milestones or attachments when it succeeds.
    pub fn writes(c: Command) bool {
        return switch (c) {
            .read, .init, .merge, .push, .sync, .quarantine, .repair => false,
            // It syncs first, which takes whatever the remote has.
            .patch => |p| p.sub != .merge,
            else => true,
        };
    }

    pub fn argv(c: Command, arena: Allocator) Allocator.Error![]const []const u8 {
        var out: Argv = .{ .arena = arena };
        switch (c) {
            .read => |words| return words,
            .init => |x| {
                try out.word("init");
                for (x.remotes) |r| try out.word(r);
            },
            .create => |x| try x.render(&out),
            .comment => |x| try x.render(&out),
            .state => |x| try x.render(&out),
            .edit => |x| try x.render(&out),
            .merge, .push, .sync => |x| try x.render(&out, @tagName(c)),
            .quarantine => |x| try x.render(&out),
            .close, .reopen, .delete, .restore => |x| try x.render(&out, @tagName(c)),
            .comment_event => |x| try x.render(&out),
            .milestone => |x| try x.render(&out),
            .attach => |x| try x.render(&out),
            .react => |x| try x.render(&out),
            .purge => |x| try x.render(&out),
            .patch => |x| try x.render(&out),
            .repair => try out.words(&.{ "fsck", "--repair" }),
        }
        return out.list.items;
    }
};

const Argv = struct {
    arena: Allocator,
    list: std.ArrayList([]const u8) = .empty,

    fn word(a: *Argv, w: []const u8) Allocator.Error!void {
        try a.list.append(a.arena, w);
    }

    fn words(a: *Argv, ws: []const []const u8) Allocator.Error!void {
        try a.list.appendSlice(a.arena, ws);
    }

    /// `flag value`, when there is a value.
    fn opt(a: *Argv, flag: []const u8, value: ?[]const u8) Allocator.Error!void {
        if (value) |v| try a.words(&.{ flag, v });
    }

    /// `flag value` for each value.
    fn each(a: *Argv, flag: []const u8, values: []const []const u8) Allocator.Error!void {
        for (values) |v| try a.words(&.{ flag, v });
    }
};

pub const Init = struct {
    remotes: []const []const u8 = &.{},
};

pub const Create = struct {
    /// Empty, no title is given (the CLI refuses that).
    title: []const u8,
    body: ?[]const u8 = null,
    labels: []const []const u8 = &.{},
    assignee: ?[]const u8 = null,
    /// `--add-assignee` each.
    more_assignees: []const []const u8 = &.{},
    /// `--field KEY=VALUE` each, and provenance.
    fields: []const []const u8 = &.{},
    original_author: ?[]const u8 = null,
    original_id: ?[]const u8 = null,
    priority: ?[]const u8 = null,
    milestone: ?[]const u8 = null,
    ext: Ext = .{},

    fn render(x: Create, out: *Argv) Allocator.Error!void {
        try out.word("create");
        try out.opt("-m", x.body);
        try out.each("-l", x.labels);
        try out.opt("-a", x.assignee);
        try out.each("--add-assignee", x.more_assignees);
        try out.each("--field", x.fields);
        try out.opt("--original-author", x.original_author);
        try out.opt("--original-id", x.original_id);
        try out.opt("-p", x.priority);
        try out.opt("--milestone", x.milestone);
        try x.ext.render(out);
        // Last, so a title like `--` can't turn options into title words.
        if (x.title.len > 0) try out.word(x.title);
    }
};

/// Planning fields. References stay prefixes until the oracle resolves them.
pub const Ext = struct {
    parent: ?[]const u8 = null,
    blocked_by: []const []const u8 = &.{},
    /// Edit only.
    unblock: []const []const u8 = &.{},
    start: ?[]const u8 = null,
    due: ?[]const u8 = null,
    estimate: ?[]const u8 = null,
    workflow: ?[]const u8 = null,
    milestone_id: ?[]const u8 = null,
    milestone_mode: ?[]const u8 = null,
    /// `--no-<field>`, edit only.
    clear: []const []const u8 = &.{},

    pub fn cleared(e: Ext, field: []const u8) bool {
        for (e.clear) |c| if (std.mem.eql(u8, c, field)) return true;
        return false;
    }

    pub fn isEmpty(e: Ext) bool {
        return e.parent == null and e.blocked_by.len == 0 and e.unblock.len == 0 and
            e.start == null and e.due == null and e.estimate == null and e.workflow == null and
            e.milestone_id == null and e.milestone_mode == null and e.clear.len == 0;
    }

    fn render(e: Ext, out: *Argv) Allocator.Error!void {
        try out.opt("--parent", e.parent);
        try out.each("--blocked-by", e.blocked_by);
        try out.each("--unblock", e.unblock);
        try out.opt("--start", e.start);
        try out.opt("--due", e.due);
        try out.opt("--estimate", e.estimate);
        try out.opt("--workflow", e.workflow);
        try out.opt("--milestone-id", e.milestone_id);
        try out.opt("--milestone-mode", e.milestone_mode);
        for (e.clear) |f| try out.word(try std.fmt.allocPrint(out.arena, "--no-{s}", .{f}));
    }
};

pub const Comment = struct {
    id: []const u8,
    /// One `-m` each. None, the CLI refuses.
    paragraphs: []const []const u8 = &.{},
    original_author: ?[]const u8 = null,
    original_id: ?[]const u8 = null,

    fn render(x: Comment, out: *Argv) Allocator.Error!void {
        try out.words(&.{ "comment", x.id });
        try out.each("-m", x.paragraphs);
        try out.opt("--original-author", x.original_author);
        try out.opt("--original-id", x.original_id);
    }
};

pub const State = struct {
    id: []const u8,
    state: []const u8,
    /// `--open` and `--close` instead of `--state open|closed`.
    as_flag: bool = false,
    message: ?[]const u8 = null,
    fixed_by: ?[]const u8 = null,
    release: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    /// `-c` each: a comment in the same commit.
    comment: []const []const u8 = &.{},

    fn render(x: State, out: *Argv) Allocator.Error!void {
        try out.words(&.{ "state", x.id });
        const flag: ?[]const u8 = if (!x.as_flag)
            null
        else if (std.mem.eql(u8, x.state, "open"))
            "--open"
        else if (std.mem.eql(u8, x.state, "closed")) "--close" else null;
        if (flag) |f| try out.word(f) else try out.opt("--state", x.state);
        try out.opt("-m", x.message);
        try out.opt("--fixed-by", x.fixed_by);
        try out.opt("--release", x.release);
        try out.opt("--reason", x.reason);
        try out.each("-c", x.comment);
    }
};

/// Labels are combined with the previous label set: `set_labels` first,
/// then `add`, then `remove`.
pub const Edit = struct {
    id: []const u8,
    title: ?[]const u8 = null,
    set_labels: ?[]const []const u8 = null,
    add: []const []const u8 = &.{},
    /// Each may list several, comma separated.
    remove: []const []const u8 = &.{},
    assignee: ?[]const u8 = null,
    /// `--add-assignee` and `--unassign` each.
    add_assignees: []const []const u8 = &.{},
    unassign: []const []const u8 = &.{},
    /// `--lock` (true) or `--unlock` (false), with `--lock-reason`.
    lock: ?bool = null,
    lock_reason: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    /// `--add-ref` and `--remove-ref` each.
    add_refs: []const []const u8 = &.{},
    remove_refs: []const []const u8 = &.{},
    fields: []const []const u8 = &.{},
    original_author: ?[]const u8 = null,
    original_id: ?[]const u8 = null,
    priority: ?[]const u8 = null,
    milestone: ?[]const u8 = null,
    ext: Ext = .{},
    /// `--description`, written in the same commit as the other changes.
    description: []const []const u8 = &.{},
    /// `-c` each: a comment in the same commit, its text.
    comment: []const []const u8 = &.{},
    /// `--state` and its details, in the same commit.
    state: ?[]const u8 = null,
    fixed_by: ?[]const u8 = null,
    reason: ?[]const u8 = null,

    /// Anything besides the description.
    pub fn changesFields(x: Edit) bool {
        return x.title != null or x.set_labels != null or x.add.len > 0 or
            x.remove.len > 0 or x.assignee != null or x.priority != null or
            x.milestone != null or !x.ext.isEmpty() or x.state != null or
            x.add_assignees.len > 0 or x.unassign.len > 0 or
            x.lock != null or x.ref != null or x.add_refs.len > 0 or x.remove_refs.len > 0 or
            x.fields.len > 0;
    }

    fn render(x: Edit, out: *Argv) Allocator.Error!void {
        try out.words(&.{ "edit", x.id });
        try out.opt("-t", x.title);
        try out.each("-l", x.set_labels orelse &.{});
        try out.each("--add-label", x.add);
        try out.each("--remove-label", x.remove);
        try out.opt("-a", x.assignee);
        try out.each("--add-assignee", x.add_assignees);
        try out.each("--unassign", x.unassign);
        if (x.lock) |l| try out.word(if (l) "--lock" else "--unlock");
        try out.opt("--lock-reason", x.lock_reason);
        try out.opt("--ref", x.ref);
        try out.each("--add-ref", x.add_refs);
        try out.each("--remove-ref", x.remove_refs);
        try out.each("--field", x.fields);
        try out.opt("--original-author", x.original_author);
        try out.opt("--original-id", x.original_id);
        try out.opt("-p", x.priority);
        try out.opt("--milestone", x.milestone);
        try x.ext.render(out);
        try out.each("--description", x.description);
        try out.each("-c", x.comment);
        try out.opt("--state", x.state);
        try out.opt("--fixed-by", x.fixed_by);
        try out.opt("--reason", x.reason);
    }
};

/// `react <id> <emoji> [--on <comment>] [--undo]`.
pub const React = struct {
    id: []const u8,
    emoji: []const u8,
    /// A prefix of a comment's commit ID.
    on: ?[]const u8 = null,
    undo: bool = false,

    fn render(x: React, out: *Argv) Allocator.Error!void {
        try out.words(&.{ "react", x.id, x.emoji });
        try out.opt("--on", x.on);
        if (x.undo) try out.word("--undo");
    }
};

/// `purge <id> [--comment <comment>] [--reason <text>] --yes`.
pub const Purge = struct {
    id: []const u8,
    /// A prefix of a comment's commit ID.
    comment: ?[]const u8 = null,
    reason: ?[]const u8 = null,

    fn render(x: Purge, out: *Argv) Allocator.Error!void {
        try out.words(&.{ "purge", x.id });
        try out.opt("--comment", x.comment);
        try out.opt("--reason", x.reason);
        try out.word("--yes");
    }
};

/// `merge`, `push` and `sync`.
pub const Sync = struct {
    remote: []const u8,
    /// merge only.
    check: bool = false,
    /// merge only.
    no_fetch: bool = false,

    fn render(x: Sync, out: *Argv, verb: []const u8) Allocator.Error!void {
        try out.words(&.{ verb, x.remote });
        if (x.check) try out.word("--check");
        if (x.no_fetch) try out.word("--no-fetch");
    }
};

pub const Quarantine = struct {
    remote: []const u8,
    id: []const u8,
    /// `--accept-remote`, else `--keep-local`.
    accept: bool,

    fn render(x: Quarantine, out: *Argv) Allocator.Error!void {
        const how = if (x.accept) "--accept-remote" else "--keep-local";
        try out.words(&.{ "quarantine", x.remote, how, x.id });
    }
};

/// `close`, `reopen`, `delete` and `restore`.
pub const Lifecycle = struct {
    id: []const u8,
    message: ?[]const u8 = null,

    fn render(x: Lifecycle, out: *Argv, verb: []const u8) Allocator.Error!void {
        try out.words(&.{ verb, x.id });
        try out.opt("-m", x.message);
    }
};

/// `comment <id> --edit|--delete|--restore <comment>`.
pub const CommentEvent = struct {
    id: []const u8,
    kind: enum { edit, delete, restore },
    /// A prefix of the comment's commit ID.
    target: []const u8,
    /// Edit only.
    text: ?[]const u8 = null,

    fn render(x: CommentEvent, out: *Argv) Allocator.Error!void {
        const flag = switch (x.kind) {
            .edit => "--edit",
            .delete => "--delete",
            .restore => "--restore",
        };
        try out.words(&.{ "comment", x.id, flag, x.target });
        try out.opt("-m", x.text);
    }
};

/// `milestone <sub> <name>`. `ls` and `show` are reads.
pub const Milestone = struct {
    sub: enum { create, edit, complete, reopen, retire },
    name: []const u8,
    /// create only.
    due: ?[]const u8 = null,
    /// create only.
    message: ?[]const u8 = null,
    /// edit only.
    new_name: ?[]const u8 = null,

    fn render(x: Milestone, out: *Argv) Allocator.Error!void {
        try out.words(&.{ "milestone", @tagName(x.sub), x.name });
        try out.opt("--due", x.due);
        try out.opt("-m", x.message);
        try out.opt("--name", x.new_name);
    }
};

/// `attach add|rm|rename`, and `comment --attach`. `ls` and `cat` are
/// reads.
pub const Attach = struct {
    sub: enum { add, comment, rm, rename },
    id: []const u8,
    /// Files for add and comment, attachment IDs for rm, the ID and the new
    /// name for rename.
    words: []const []const u8,
    text: ?[]const u8 = null,
    /// add only.
    name: ?[]const u8 = null,

    fn render(x: Attach, out: *Argv) Allocator.Error!void {
        switch (x.sub) {
            .comment => {
                try out.words(&.{ "comment", x.id });
                try out.each("--attach", x.words);
            },
            else => {
                try out.words(&.{ "attach", @tagName(x.sub), x.id });
                try out.words(x.words);
            },
        }
        try out.opt("-m", x.text);
        try out.opt("--name", x.name);
    }
};

/// `patch <sub>`. The subcommands that only print are reads.
pub const Patch = struct {
    sub: Sub,
    /// Every one but create.
    id: []const u8 = "",
    title: ?[]const u8 = null,
    text: ?[]const u8 = null,
    base: ?[]const u8 = null,
    head: ?[]const u8 = null,
    /// create and comment.
    as_draft: bool = false,
    /// `--closes` and `--no-closes` each.
    closes: []const []const u8 = &.{},
    no_closes: []const []const u8 = &.{},
    /// create's `--reviewer`, or `--add` and `--remove`.
    reviewers: []const []const u8 = &.{},
    no_reviewers: []const []const u8 = &.{},
    path: ?[]const u8 = null,
    lines: ?[]const u8 = null,
    old_side: bool = false,
    /// A revision's commit.
    revision: ?[]const u8 = null,
    /// A prefix of a comment's commit ID, or for drafts a draft's:
    /// `--reply-to`, and what resolve, unresolve and drafts are about.
    /// Drafts without one drops them all.
    target: ?[]const u8 = null,
    verdict: enum { approve, @"request-changes", comment } = .comment,
    /// merge only, from here on.
    strategy: Strategy = .merge,
    force: bool = false,
    no_remote: bool = false,
    delete_branch: bool = false,
    dry_run: bool = false,

    pub const Sub = enum {
        create,
        update,
        comment,
        resolve,
        unresolve,
        review,
        drafts,
        reviewers,
        ready,
        draft,
        close,
        reopen,
        merge,
    };
    pub const Strategy = enum { merge, squash, rebase, @"ff-only" };

    fn render(x: Patch, out: *Argv) Allocator.Error!void {
        try out.words(&.{ "patch", @tagName(x.sub) });
        if (x.sub != .create) try out.word(x.id);
        switch (x.sub) {
            .resolve, .unresolve => return out.word(x.target orelse ""),
            .drafts => {
                const flag = if (x.text != null) "--edit" else "--delete";
                if (x.target) |t| try out.words(&.{ flag, t }) else try out.word("--clear");
            },
            .comment => try out.opt("--reply-to", x.target),
            .review => try out.word(switch (x.verdict) {
                inline else => |v| "--" ++ @tagName(v),
            }),
            .merge => {
                try out.word(switch (x.strategy) {
                    inline else => |s| "--" ++ @tagName(s),
                });
                for ([_]struct { bool, []const u8 }{
                    .{ x.force, "--force" },
                    .{ x.no_remote, "--no-remote" },
                    .{ x.delete_branch, "--delete-branch" },
                    .{ x.dry_run, "--dry-run" },
                }) |f| if (f[0]) try out.word(f[1]);
            },
            else => {},
        }
        try out.opt("-t", x.title);
        try out.opt("-m", x.text);
        try out.opt("--base", x.base);
        try out.opt("--head", x.head);
        if (x.as_draft) try out.word("--draft");
        try out.each("--closes", x.closes);
        try out.each("--no-closes", x.no_closes);
        try out.each(if (x.sub == .create) "--reviewer" else "--add", x.reviewers);
        try out.each("--remove", x.no_reviewers);
        try out.opt("--path", x.path);
        try out.opt("--line", x.lines);
        if (x.old_side) try out.words(&.{ "--side", "old" });
        try out.opt("--revision", x.revision);
    }
};

test "argv" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cmd: Command = .{ .state = .{ .id = "a7f3", .state = "closed", .as_flag = true } };
    const argv = try cmd.argv(arena);
    try std.testing.expectEqualStrings("state a7f3 --close", try std.mem.join(arena, " ", argv));
}
