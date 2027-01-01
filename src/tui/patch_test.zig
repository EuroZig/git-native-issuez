//! Drives the patches' views on the simulator, as `app_test.zig` does the
//! issues'.

const std = @import("std");
const vaxis = @import("vaxis");
const issuez = @import("issuez");
const ui = @import("ui.zig");
const Harness = @import("app_test.zig").Harness;

const Allocator = std.mem.Allocator;
const testing = std.testing;
const GitSim = issuez.backend.GitSim;
const object = issuez.backend.object;
const Oid = issuez.engine.Oid;
const K = vaxis.Key;
const Assignee = issuez.format.fields.Assignee;
const Files = []const [2][]const u8;

/// A commit of the code with these files, at any depth.
fn code(sim: *GitSim, a: Allocator, parents: []const Oid, message: []const u8, files: Files) !Oid {
    return codeBy(sim, a, (try sim.identity(a)).author, parents, message, files);
}

fn codeBy(
    sim: *GitSim,
    a: Allocator,
    author: object.Signature,
    parents: []const Oid,
    message: []const u8,
    files: Files,
) !Oid {
    const who = try sim.identity(a);
    const commit: object.Commit = .{
        .tree = try treeOf(sim, a, files, ""),
        .parents = parents,
        .author = author,
        .committer = who.committer,
        .message = message,
    };
    return sim.writeObject(.commit, try commit.serializeAlloc(a));
}

fn treeOf(sim: *GitSim, a: Allocator, files: Files, dir: []const u8) !Oid {
    var entries: std.ArrayList(object.Tree.Entry) = .empty;
    for (files) |f| {
        if (!std.mem.startsWith(u8, f[0], dir)) continue;
        const rest = f[0][dir.len..];
        const slash = std.mem.findScalar(u8, rest, '/');
        const name = rest[0 .. slash orelse rest.len];
        for (entries.items) |e| {
            if (std.mem.eql(u8, e.name, name)) break;
        } else try entries.append(a, if (slash != null) .{
            .name = name,
            .oid = try treeOf(sim, a, files, f[0][0 .. dir.len + name.len + 1]),
            .mode = object.Tree.Entry.dir_mode,
        } else .{ .name = name, .oid = try sim.writeObject(.blob, f[1]) });
    }
    return sim.writeObject(.tree, try object.Tree.serializeAlloc(a, entries.items));
}

fn setBranch(sim: *GitSim, a: Allocator, name: []const u8, to: Oid) !void {
    const ref = try issuez.patches.branchRef(a, name);
    const old = try sim.resolveRef(ref);
    try sim.updateRefs(&.{.{ .name = ref, .op = if (old) |o|
        .{ .update = .{ .new = to, .old = o } }
    else
        .{ .create = to } }});
}

/// `main`, and what branches off it.
const Project = struct {
    h: *Harness,
    a: Allocator,
    base: Oid,

    const base_files: Files = &.{
        .{ "README.md", "# Demo\n" },
        .{ "src/list.zig", "one\ntwo\nthree\nfour\nfive\n" },
    };

    fn init(h: *Harness) !Project {
        const a = h.arena_state.allocator();
        const base = try code(&h.sim, a, &.{}, "Start\n", base_files);
        try setBranch(&h.sim, a, "main", base);
        return .{ .h = h, .a = a, .base = base };
    }

    /// A patch from the new branch `head`, whose one commit has `files`.
    fn patch(
        p: Project,
        title: []const u8,
        head: []const u8,
        files: Files,
        spec: struct { draft: bool = false, reviewers: []const []const u8 = &.{} },
    ) ![]const u8 {
        const message = try std.fmt.allocPrint(p.a, "{s}\n", .{title});
        const tip = try code(&p.h.sim, p.a, &.{p.base}, message, files);
        try setBranch(&p.h.sim, p.a, head, tip);
        const repo = p.h.app.store.repo();
        const found = try issuez.Patches(GitSim).init(repo, null).propose(p.a, "main", head);
        var of = found.spec();
        of.draft = spec.draft;
        const people = try p.a.alloc(Assignee, spec.reviewers.len);
        for (spec.reviewers, people) |r, *x| x.* = Assignee.parse(r).?;
        of.reviewers = people;
        const made = try repo.create(p.a, .{ .title = title, .patch = of }, .{});
        try p.h.app.store.reload();
        try p.h.draw();
        return made.id;
    }

    /// The patch's next revision.
    fn revise(p: Project, id: []const u8, message: []const u8, files: Files) !void {
        const issue = p.h.snap().issues[p.h.snap().find(id).?];
        const now = issue.patch.?.latest().?;
        const tip = try code(&p.h.sim, p.a, &.{now.head}, message, files);
        const patches = issuez.Patches(GitSim).init(p.h.app.store.repo(), null);
        _ = try patches.update(p.a, id, .{ .commit = tip }, .{});
        try p.h.app.store.reload();
        try p.h.draw();
    }

    fn person(p: Project, name: []const u8) !object.Signature {
        var who = (try p.h.sim.identity(p.a)).author;
        who.name = name;
        who.email = try std.fmt.allocPrint(p.a, "{s}@example.invalid", .{name});
        return who;
    }

    /// Someone's comment on a line of the current revision.
    fn ask(
        p: Project,
        id: []const u8,
        who: object.Signature,
        path: []const u8,
        line: u32,
        text: []const u8,
    ) !Oid {
        const issue = p.h.snap().issues[p.h.snap().find(id).?];
        const now = issue.patch.?.latest().?;
        var files: issuez.code.Code(GitSim) = .init(p.a, &p.h.sim);
        const receipt = try p.h.app.store.repo().update(p.a, id, .{ .edit = .{
            .comment = text,
            .author = who,
            .about = .{ .anchor = try files.anchor(now.head, now.base, .{
                .path = path,
                .lines = .{ .first = line, .last = line },
            }) },
        } }, .{});
        try p.h.app.store.reload();
        try p.h.draw();
        return receipt.tip;
    }
};

const changed: Files = &.{
    .{ "README.md", "# Demo\n" },
    .{ "src/list.zig", "one\ntwo\nTHREE\nfour\nfive\nsix\n" },
};

test "patches have a tab of their own, away from the issues" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    _ = try h.app.store.create(.{ .title = "An issue" });
    const fast = try project.patch("Faster ls", "fast", changed, .{});
    _ = try project.patch("Half done", "half", changed, .{ .draft = true });
    // Not in the list, nor counted there.
    try testing.expect(h.shows("An issue"));
    try testing.expect(!h.shows("Faster ls"));
    try testing.expect(h.shows("1 open · 0 done"));

    try h.press('p', .{});
    try testing.expectEqual(ui.View.patches, h.app.state.view);
    try testing.expect(!h.shows("An issue"));
    try testing.expect(h.shows("Faster ls"));
    try testing.expect(h.shows("fast → main"));
    try testing.expect(h.shows("no review yet"));
    try testing.expect(h.shows("draft"));
    try testing.expect(h.shows("2 open · 0 done"));

    // Its filter is its own.
    try h.press('/', .{});
    try h.typeText("is:draft");
    try h.press(K.enter, .{});
    try testing.expect(!h.shows("Faster ls"));
    try testing.expect(h.shows("Half done"));
    try h.press(K.escape, .{});
    try h.press(K.tab, .{});
    try testing.expectEqual(ui.View.list, h.app.state.view);
    try testing.expect(h.shows("An issue"));

    // Closed: among the done ones.
    try h.click(.{ .tab = .patches });
    h.app.state.patches.selected_id = .of(fast);
    try h.draw();
    try h.press('x', .{});
    try testing.expect(!h.shows("Faster ls"));
    try h.press('f', .{});
    try testing.expect(h.shows("Faster ls"));
}

test "the patches tab says how many wait for your review" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const me = h.snap().me;
    try testing.expect(me.len > 0);
    _ = try project.patch("Look at this", "fast", changed, .{ .reviewers = &.{me} });
    try testing.expect(h.shows("p Patches (1)"));
    try h.press('p', .{});
    try testing.expect(h.shows("● your review"));
}

test "a patch shows its branches, reviews and whether it can be merged" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{
        .draft = true,
        .reviewers = &.{"bob@example.invalid"},
    });
    h.app.state.openIssue(id);
    try h.draw();
    try testing.expect(h.shows(" draft "));
    try testing.expect(h.shows("fast → main revision 1 of 1"));
    try testing.expect(h.shows("waiting for bob@example.invalid"));
    try testing.expect(h.shows("⊘ not to be merged: it is a draft"));
    // Neither a parent nor sub-issues.
    try testing.expect(!h.shows("Sub-issues"));
    try testing.expect(!h.shows("Parent"));

    try h.press('T', .{});
    try testing.expect(h.shows("ready for review"));
    try testing.expect(h.shows("✓ can be merged"));

    // Bob's verdict, a comment on a line and an answer to it.
    const repo = h.app.store.repo();
    const bob = try project.person("Bob");
    const now = h.snap().issues[h.snap().find(id).?].patch.?.latest().?;
    const question = try project.ask(id, bob, "src/list.zig", 3, "Why shout?");
    _ = try repo.update(project.a, id, .{ .edit = .{
        .comment = "Not like this.",
        .author = bob,
        .about = .{ .review = .{ .verdict = .request_changes, .revision = now.head } },
    } }, .{});
    try h.app.store.reload();
    _ = try repo.update(project.a, id, .{ .edit = .{
        .comment = "It matters.",
        .about = .{ .reply_to = question },
    } }, .{});
    try h.app.store.reload();
    try h.draw();
    try testing.expect(h.shows("✗ Bob requested changes on revision 1"));
    try testing.expect(h.shows("⊘ not to be merged: Bob requested changes"));
    try h.press('G', .{});
    try testing.expect(h.shows("src/list.zig:3"));
    // The answer right under the question, not after the review.
    try testing.expect(h.posOf("It matters.").?.y < h.posOf("Not like this.").?.y);
}

test "the diff: files, lines, threads where their lines are" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", &.{
        .{ "README.md", "# Demo\n\tFast.\n" },
        .{ "src/list.zig", "one\ntwo\nTHREE\nfour\nfive\nsix\n" },
    }, .{});
    const bob = try project.person("Bob");
    _ = try project.ask(id, bob, "src/list.zig", 3, "Why shout?");
    try h.press('p', .{});
    try h.press('D', .{});
    try testing.expectEqual(ui.View.diff, h.app.state.view);
    try testing.expect(h.shows("2 files +3 −1 · 1 open thread"));
    // Its files at the left, by directory.
    try testing.expect(h.shows(" src/ "));
    try testing.expect(h.shows("✉1 +2 −1"));
    // Both numbers and the sign; a tab as spaces.
    try testing.expect(h.shows("  3     − three"));
    try testing.expect(h.shows("      3 + THREE"));
    try testing.expect(h.shows("+     Fast."));
    // Under the line it is on.
    try testing.expectEqual(h.posOf("+ THREE").?.y + 1, h.posOf("▾ Bob").?.y);
    try testing.expect(h.shows("Why shout?"));

    // From file to file, folding one.
    try h.press(']', .{});
    try testing.expectEqual(1, h.app.state.diff.current().?.file);
    try h.press(K.enter, .{});
    try testing.expect(!h.shows("+ THREE"));
    try testing.expect(h.shows("▸ src/list.zig"));
    try h.press(']', .{});
    try testing.expect(h.shows("that was the last file"));
    try h.click(.{ .diff_file = 0 });
    try testing.expectEqual(0, h.app.state.diff.current().?.file);

    // Back, and from the thread to its line.
    try h.press(K.escape, .{});
    try testing.expectEqual(ui.View.patches, h.app.state.view);
    try h.press(K.enter, .{});
    try h.press('G', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.diff, h.app.state.view);
    try testing.expect(h.app.state.diff.current().? == .comment);
    try h.press(K.escape, .{});
    try testing.expectEqual(ui.View.detail, h.app.state.view);
}

test "the diff: the cursor stays on its line when the patch changes" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{});
    const bob = try project.person("Bob");
    _ = try project.ask(id, bob, "src/list.zig", 3, "Why shout?");
    h.app.state.openDiff(id, null);
    try h.draw();
    try h.press('G', .{});
    const last = h.app.state.diff.current().?.line;
    try testing.expectEqual(6, last.line);
    // Two lines more above it, and the one asked about gone.
    try project.revise(id, "Calm down\n", &.{
        .{ "README.md", "# Demo\n" },
        .{ "src/list.zig", "zero\none\ntwo\nthree!\nfour\nfive\nsix\n" },
    });
    try testing.expect(h.shows("revision 2 of 2"));
    try testing.expect(h.shows("outdated src/list.zig:3 in revision 1"));
    const now = h.app.state.diff.current().?.line;
    const d = h.app.state.diff.data.?.diff;
    const line = d.files[now.file].hunks[now.hunk].lines[now.line];
    try testing.expectEqual(7, line.new);
    try testing.expectEqualStrings("six", line.text);

    // The older one, where the thread is on its line; and between them.
    try h.press('s', .{});
    try h.press('j', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("not the current revision"));
    try testing.expect(!h.shows("outdated"));
    try h.press('s', .{});
    try h.press('j', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("since revision 1"));
    try testing.expect(h.shows("Calm down new"));
    // Selecting lines stays within a change.
    try h.press('s', .{});
    try h.press('g', .{});
    for (0..5) |_| if (h.app.state.modal.?.menu.selected != 0) try h.press('k', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("revision 2 of 2"));
    try h.press('n', .{});
    try h.press('j', .{});
    try h.press('v', .{});
    for (0..20) |_| try h.press('j', .{});
    const end = h.app.state.diff.current().?;
    try testing.expect(end == .line);
    try testing.expect(h.app.state.diff.anchor != null);
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.diff.anchor == null);
    try testing.expectEqual(ui.View.diff, h.app.state.view);
}

test "a revision is its commit's author's, whoever recorded it" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const a = project.a;
    const id = try project.patch("Faster ls", "fast", changed, .{});
    const bob = try project.person("Bob");
    const first = h.snap().issues[h.snap().find(id).?].patch.?.latest().?;
    const tip = try codeBy(&h.sim, a, bob, &.{first.head}, "Calm down\n", &.{
        .{ "README.md", "# Demo\n" },
        .{ "src/list.zig", "one\ntwo\nthree!\nfour\nfive\n" },
    });
    const patches = issuez.Patches(GitSim).init(h.app.store.repo(), null);
    _ = try patches.update(a, id, .{ .commit = tip }, .{});
    try h.app.store.reload();
    const now = h.snap().issues[h.snap().find(id).?].patch.?.latest().?;
    try testing.expect(!std.mem.eql(u8, "Bob", now.author.name));
    h.app.state.openIssue(id);
    try h.draw();
    try testing.expect(h.shows("revision 2 of 2"));
    try testing.expect(h.shows("by Bob"));

    try h.press('D', .{});
    try h.press('s', .{});
    const options = h.app.state.modal.?.menu.options;
    try testing.expect(std.mem.endsWith(u8, options[0].label, " by Bob"));
    try testing.expect(!std.mem.endsWith(u8, options[1].label, " by Bob"));
    try testing.expect(std.mem.find(u8, options[1].label, " by ") != null);
}

test "the diff: the cursor stays on a draft submitted, and where one was dropped" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{});
    h.app.state.openDiff(id, null);
    try h.draw();
    const d = &h.app.state.diff;
    // The last line, and one above it.
    for ([_][]const u8{ "Why six?", "Why shout?" }, [_]usize{ 0, 3 }) |text, above| {
        try h.press('G', .{});
        for (0..20) |_| {
            if (d.current().? == .line) break;
            try h.press('k', .{});
        }
        for (0..above) |_| try h.press('k', .{});
        try h.press('c', .{});
        try h.typeText(text);
        try save(h);
        try testing.expect(d.current().? == .comment);
    }
    const before = d.data.?.issue.comments[d.current().?.comment.comment];

    try h.press('R', .{});
    h.app.state.modal.?.menu.selected = 2;
    try h.press(K.enter, .{});
    try save(h);
    const after = d.data.?.issue.comments[d.current().?.comment.comment];
    try testing.expect(!before.oid.eql(after.oid));
    try testing.expectEqualStrings("Why shout?", after.head);

    // An answer dropped: back on what it answered.
    try h.press('r', .{});
    try h.typeText("Hm.");
    try save(h);
    try testing.expectEqualStrings(
        "Hm.",
        d.data.?.issue.comments[d.current().?.comment.comment].head,
    );
    try h.press('d', .{});
    try h.press(K.right, .{});
    try h.press(K.enter, .{});
    const left = d.data.?.issue.comments[d.current().?.comment.comment];
    try testing.expect(left.oid.eql(after.oid));

    // A thread dropped: on its line.
    try h.press('k', .{});
    const line = d.current().?.line;
    try h.press('c', .{});
    try h.typeText("Never mind.");
    try save(h);
    try testing.expect(d.current().? == .comment);
    try h.press('d', .{});
    try h.press(K.right, .{});
    try h.press(K.enter, .{});
    // Above it is the other thread of that line.
    try testing.expectEqual(line, d.current().?.line);
}

/// The comments of a patch and the drafts still kept here.
fn counts(h: *Harness, a: Allocator, id: []const u8) ![2]usize {
    const issue = h.snap().issues[h.snap().find(id).?];
    const drafts = issuez.Drafts(GitSim).init(h.app.store.repo());
    return .{ issue.comments.len, (try drafts.list(a, id)).len };
}

fn save(h: *Harness) !void {
    try h.press('s', .{ .ctrl = true });
}

test "the diff: comments are drafts until the review is submitted" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const a = project.a;
    const id = try project.patch("Faster ls", "fast", changed, .{});
    const bob = try project.person("Bob");
    const question = try project.ask(id, bob, "src/list.zig", 3, "Why shout?");
    h.app.state.openDiff(id, question);
    try h.draw();

    // An answer to Bob, and two lines selected: the deleted one and the new.
    try h.press('r', .{});
    try testing.expect(h.shows("Answer Bob"));
    try h.typeText("It matters.");
    try save(h);
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("It matters."));
    try testing.expect(h.app.state.diff.current().? == .comment);
    try testing.expectEqual([2]usize{ 1, 1 }, try counts(h, a, id));

    try h.press('n', .{});
    for (0..20) |_| {
        const at = h.app.state.diff.current().?;
        if (at == .line and at.line.line == 5) break;
        try h.press('j', .{});
    }
    try h.press('v', .{});
    try h.press('j', .{});
    try h.press('c', .{});
    try testing.expect(h.shows("Comment on src/list.zig:5-6"));
    try h.press(K.escape, .{});
    try testing.expectEqual([2]usize{ 1, 1 }, try counts(h, a, id));
    try h.press('c', .{});
    try save(h);
    try testing.expect(h.shows("a comment needs some text"));
    try h.typeText("Both?");
    try save(h);
    try testing.expectEqual([2]usize{ 1, 2 }, try counts(h, a, id));
    try testing.expect(h.shows("✓ Review (2)  R"));

    // Another process drafts one, which moves no patch.
    const drafts = issuez.Drafts(GitSim).init(h.app.store.repo());
    const other = try drafts.add(a, id, .{ .text = "From the CLI", .reply_to = question });
    h.app.changedElsewhere(false);
    try h.draw();
    try testing.expect(h.shows("✓ Review (3)  R"));
    try testing.expect(h.shows("From the CLI"));
    try testing.expect(h.shows("Both?"));
    try drafts.remove(a, id, other);
    h.app.changedElsewhere(false);
    try h.draw();

    // Its text again, and dropped.
    try h.press('e', .{});
    try h.typeText(" Really?");
    try save(h);
    try testing.expect(h.shows("Really?"));
    try testing.expectEqual([2]usize{ 1, 2 }, try counts(h, a, id));
    try h.press('d', .{});
    try h.press(K.right, .{});
    try h.press(K.enter, .{});
    try testing.expectEqual([2]usize{ 1, 1 }, try counts(h, a, id));

    // A deleted line: on the old side. A file: no lines.
    try h.press('g', .{});
    try h.press('c', .{});
    try testing.expect(h.shows("Comment on src/list.zig"));
    try h.press(K.escape, .{});
    // Not on what only parts the lines.
    try h.press('n', .{});
    try h.press('c', .{});
    try testing.expect(h.app.state.modal == null);
    for (0..3) |_| try h.press('j', .{});
    try h.press('c', .{});
    try testing.expect(h.shows("Comment on src/list.zig:3 (old)"));
    try h.typeText("Was fine.");
    try save(h);

    // All of it at once.
    try h.press('R', .{});
    try testing.expect(h.shows("Review revision 1, with 2 comments"));
    try testing.expect(h.shows("it won't count"));
    h.app.state.modal.?.menu.selected = 1;
    try h.press(K.enter, .{});
    try h.typeText("Not yet.");
    try save(h);
    try testing.expect(h.shows("requested changes on"));
    try testing.expectEqual([2]usize{ 4, 0 }, try counts(h, a, id));
    const issue = h.snap().issues[h.snap().find(id).?];
    var sides: usize = 0;
    for (issue.comments) |c| {
        if (c.anchor) |x| if (x.side == .old) {
            sides += 1;
            try testing.expectEqual(3, x.lines.?.first);
        };
    }
    try testing.expectEqual(1, sides);
    try testing.expect(h.shows("✓ Review  R"));
}

test "a thread is settled and opened again, in the diff and the patch" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{});
    const bob = try project.person("Bob");
    const question = try project.ask(id, bob, "src/list.zig", 3, "Why shout?");
    h.app.state.openDiff(id, question);
    try h.draw();
    try h.press('x', .{});
    try testing.expect(h.shows("resolved"));
    try testing.expect(h.shows("no open threads") or !h.shows("1 open thread"));
    try h.press('x', .{});
    try testing.expect(h.shows("open again"));
    try testing.expect(h.shows("1 open thread"));
    try h.press(K.escape, .{});

    // One on no code: answered from the patch itself.
    const repo = h.app.store.repo();
    _ = try repo.update(project.a, id, .{ .edit = .{
        .comment = "Nice idea.",
        .author = bob,
    } }, .{});
    try h.app.store.reload();
    h.app.state.openIssue(id);
    try h.draw();
    try h.press('G', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Bob's comment"));
    try h.press(K.enter, .{});
    try h.typeText("Thanks.");
    try save(h);
    try testing.expect(h.shows("Thanks."));

    // An approval needs no words; a comment does.
    try h.press('R', .{});
    h.app.state.modal.?.menu.selected = 2;
    try h.press(K.enter, .{});
    try save(h);
    try testing.expect(h.shows("nothing to submit yet"));
    try h.press(K.escape, .{});
    try h.press('R', .{});
    h.app.state.modal.?.menu.selected = 0;
    try h.press(K.enter, .{});
    try save(h);
    try testing.expect(h.shows("approved #"));
}

test "a deleted comment says so above its answers, and goes without any" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{});
    const bob = try project.person("Bob");
    const asked = try project.ask(id, bob, "src/list.zig", 3, "A leaked secret");
    const alone = try project.ask(id, bob, "src/list.zig", 5, "A slip");
    const repo = h.app.store.repo();
    _ = try repo.update(project.a, id, .{ .edit = .{
        .comment = "You are right.",
        .about = .{ .reply_to = asked },
    } }, .{});
    for ([_]Oid{ asked, alone }) |c|
        _ = try repo.update(project.a, id, .{
            .comment_event = .{ .target = c, .event = .delete },
        }, .{});
    try h.app.store.reload();
    for ([_]bool{ true, false }) |in_diff| {
        if (in_diff) h.app.state.openDiff(id, null) else h.app.state.openIssue(id);
        try h.draw();
        if (!in_diff) try h.press('G', .{});
        try testing.expect(h.shows("(deleted)"));
        try testing.expect(h.shows("You are right."));
        try testing.expect(!h.shows("A leaked secret"));
        try testing.expect(!h.shows("A slip"));
        if (in_diff) try testing.expect(h.shows("1 open thread"));
    }
}

test "a draft on no file is seen before it is submitted" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{});
    const drafts = issuez.Drafts(GitSim).init(h.app.store.repo());
    _ = try drafts.add(project.a, id, .{ .text = "From an agent" });
    h.app.state.openDiff(id, null);
    try h.draw();
    try testing.expect(h.shows("On the whole patch"));
    try testing.expect(h.shows("From an agent"));
    try testing.expect(h.shows("not submitted"));
}

test "merged by hand in a repository without a remote: the merge closes it" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{});
    const tip = (try h.sim.resolveRef("refs/heads/fast")).?;
    try setBranch(&h.sim, project.a, "main", tip);
    h.app.state.openIssue(id);
    try h.draw();
    try h.press('M', .{});
    try testing.expect(h.shows("Merge #"));
    try h.press(K.enter, .{});
    try h.press(K.enter, .{});
    try testing.expect(h.snap().isDone(h.snap().find(id).?));
    // Opened again, it has nothing new to merge.
    try h.press('x', .{});
    try h.draw();
    try h.press('M', .{});
    try testing.expect(h.shows("since it was merged: U brings new ones"));
}

test "M among the patches merges the selected one, elsewhere it is the milestones" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const cat = issuez.Catalog(GitSim).fromRepo(h.app.store.repo());
    _ = try cat.create(project.a, .{ .name = "v1.0" }, .{});
    try h.app.store.reload();
    try h.press('p', .{});
    // None selected.
    try h.press('M', .{});
    try testing.expect(h.app.state.modal == null);
    const draft = try project.patch("Half done", "half", changed, .{ .draft = true });
    const fast = try project.patch("Faster ls", "fast", changed, .{});
    h.app.state.patches.selected_id = .of(draft);
    try h.draw();
    try h.press('M', .{});
    try testing.expect(h.shows("it is a draft: T makes it ready"));
    try h.press(K.escape, .{});
    try testing.expectEqual(ui.View.patches, h.app.state.view);
    h.app.state.patches.selected_id = .of(fast);
    try h.draw();
    try h.press('M', .{});
    try testing.expectEqualStrings(fast, h.app.state.modal.?.menu.purpose.merge.slice());
    try h.press(K.enter, .{});
    try testing.expect(h.shows("into main"));
    try h.press(K.escape, .{});

    try h.press(K.escape, .{});
    try testing.expectEqual(ui.View.patches, h.app.state.view);
    try h.press(K.tab, .{});
    try testing.expectEqual(ui.View.list, h.app.state.view);
    try h.press('M', .{});
    try testing.expectEqualStrings("milestones", @tagName(h.app.state.modal.?.menu.purpose));
}

test "a patch is merged from its view, and what is in the way is said" {
    const h = try Harness.createWorld(.{ .seed = 7, .clones = &.{
        .{ .name = "me", .config = &.{.{ .key = "remote.origin.url", .value = "sim:hub" }} },
        .{ .name = "hub" },
    } });
    defer h.destroy();
    const project = try Project.init(h);
    const a = project.a;
    const pushed = try h.sim.pushLeased(a, "origin", &.{.{
        .src = try project.base.hexAlloc(a),
        .dst = "refs/heads/main",
        .expect = null,
    }});
    try testing.expect(!pushed.rejected());
    const bug = try h.app.store.create(.{ .title = "ls is slow" });
    const id = try project.patch("Faster ls", "fast", changed, .{ .draft = true });
    _ = try h.app.store.repo().update(a, id, .{ .edit = .{
        .patch = .{ .add_closes = &.{bug.slice()} },
    } }, .{});
    try h.app.store.reload();
    h.app.state.patch_config.required_approvals = 1;
    h.app.state.openIssue(id);
    try h.draw();
    try h.press('M', .{});
    try testing.expect(h.shows("it is a draft: T makes it ready"));
    try h.press('T', .{});

    // Too few approvals: only when told twice.
    try h.press('M', .{});
    try testing.expect(h.shows("into main"));
    try h.press(K.down, .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("squashed into one commit"));
    try testing.expect(h.shows("In the way: it has 0 of 1 approvals"));
    try testing.expect(h.shows("Closes #"));
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(!h.snap().isDone(h.snap().find(id).?));

    try h.press('M', .{});
    try h.press(K.down, .{});
    try h.press(K.enter, .{});
    try h.press(K.right, .{});
    try h.press(K.right, .{});
    try testing.expect(h.shows("Merge anyway, delete fast"));
    try h.press(K.enter, .{});
    try testing.expect(h.shows("closed 1 issue"));
    try testing.expect(h.shows("deleted fast"));
    try testing.expect(h.shows("✓ merged into main: revision 1"));
    try testing.expect(h.snap().isDone(h.snap().find(bug.slice()).?));
    try testing.expect(h.app.state.sync.running == null);
    try h.press('M', .{});
    try testing.expect(h.shows("it is merged already"));
}

test "a patch gets its branch's new commits and its reviewers" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{
        .reviewers = &.{"bob@example.invalid"},
    });
    h.app.state.openIssue(id);
    try h.draw();
    try h.press('U', .{});
    try testing.expect(h.shows("nothing to record"));
    const now = h.snap().issues[h.snap().find(id).?].patch.?.latest().?;
    const more = try code(&h.sim, project.a, &.{now.head}, "More\n", changed);
    try setBranch(&h.sim, project.a, "fast", more);
    try h.press('U', .{});
    try testing.expect(h.shows("revision 2 is recorded"));
    try testing.expect(h.shows("revision 2 of 2"));

    try h.press('i', .{});
    try testing.expect(h.shows("bob@example.invalid"));
    try h.press('u', .{ .ctrl = true });
    try h.typeText("cy@example.invalid");
    try h.press(K.enter, .{});
    const p = h.snap().issues[h.snap().find(id).?].patch.?;
    try testing.expect(p.awaitsReviewOf("cy@example.invalid"));
    try testing.expectEqual(1, p.reviewers.len);
    // Not of an issue, which has no such field either.
    const issue = try h.app.store.create(.{ .title = "An issue" });
    h.app.state.openIssue(issue.slice());
    try h.draw();
    try testing.expect(!h.shows("Reviewers"));
    try h.press('i', .{});
    try testing.expect(h.shows("only patches (p) have reviewers"));
}

test "what a merge takes is a setting of the repository" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{});
    h.app.state.openIssue(id);
    try h.draw();
    try testing.expect(h.shows("✓ can be merged"));
    try h.press('F', .{});
    h.app.state.modal.?.mirror_setup.select(.{ .patch_setting = .required_approvals });
    try h.press(K.enter, .{});
    try h.press('u', .{ .ctrl = true });
    try h.typeText("many");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Approvals: not one it takes"));
    try h.press(K.enter, .{});
    try h.press('u', .{ .ctrl = true });
    try h.typeText("1");
    try h.press(K.enter, .{});
    try testing.expectEqualStrings(
        "[patches]\n\trequiredApprovals = 1\n",
        h.sim.readFile(".gitissuez").?,
    );
    try h.press(K.escape, .{});
    try testing.expect(h.shows("⊘ not to be merged: it has 0 of 1 approvals"));
}

test "the branch checked out becomes a patch, once" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const a = project.a;
    try h.press('p', .{});
    try testing.expect(h.shows("n proposes the branch you are on"));
    // Nothing on it that main doesn't have.
    try h.press('n', .{});
    try testing.expect(h.app.state.modal == null);

    const message = "Faster ls\n\nIt read everything.\n";
    const tip = try code(&h.sim, a, &.{project.base}, message, changed);
    // The simulator's clones are on main: into another one.
    try setBranch(&h.sim, a, "stable", project.base);
    h.app.state.patch_config.default_base = "stable";
    try setBranch(&h.sim, a, "main", tip);
    try h.click(.{ .command = .new_issue });
    try testing.expect(h.shows("Propose main into stable"));
    try testing.expect(h.shows("Faster ls"));
    try h.typeText("!");
    // Another branch now, but this one was named.
    const were = h.sim.world.clones;
    var clones = [1]GitSim.World.Clone{were[0]};
    clones[0].head = "refs/heads/stable";
    h.sim.world.clones = &clones;
    try h.press(K.enter, .{});
    h.sim.world.clones = were;
    try testing.expectEqual(ui.View.detail, h.app.state.view);
    try testing.expect(h.shows("Faster ls!"));
    try testing.expect(h.shows("It read everything."));
    try testing.expect(h.shows("revision 1 of 1"));

    // Again: shown, not made twice.
    try h.press(K.escape, .{});
    try h.press('n', .{});
    try testing.expectEqual(ui.View.detail, h.app.state.view);
    try testing.expect(h.shows("your branch is this patch already"));
    try testing.expectEqual(1, h.snap().issues.len);
}

const FakeOpener = struct {
    path_buf: [100]u8 = undefined,
    path: []const u8 = "",
    line: u32 = 0,

    fn open(context: *anyopaque, path: []const u8, line: u32) anyerror!void {
        const f: *FakeOpener = @ptrCast(@alignCast(context));
        @memcpy(f.path_buf[0..path.len], path);
        f.path = f.path_buf[0..path.len];
        f.line = line;
    }
};

test "the diff: o opens the file where the line is in the work tree" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    const id = try project.patch("Faster ls", "fast", changed, .{});
    h.app.state.openDiff(id, null);
    try h.draw();
    try h.press('G', .{});
    try h.press('o', .{});
    try testing.expect(h.shows("no editor integration here"));
    var fake: FakeOpener = .{};
    h.app.code_opener = .{ .context = &fake, .open = FakeOpener.open };
    try h.press('o', .{});
    try testing.expect(h.shows("isn't in your work tree"));
    try testing.expectEqual(0, fake.line);

    // Two lines further down there.
    const repo = h.app.store.backend;
    const here = "zero\nhalf\none\ntwo\nTHREE\nfour\nfive\nsix\n";
    try testing.expect(try repo.writeRepoFile(project.a, "src/list.zig", here));
    try h.press('o', .{});
    try testing.expectEqualStrings("src/list.zig", fake.path);
    try testing.expectEqual(8, fake.line);
    // Gone since: about where it was.
    try testing.expect(try repo.writeRepoFile(project.a, "src/list.zig", "one\n"));
    try h.press('o', .{});
    try testing.expectEqual(1, fake.line);
}

test "a patch isn't offered as a sub-issue" {
    const h = try Harness.create();
    defer h.destroy();
    const project = try Project.init(h);
    _ = try project.patch("Faster ls", "fast", changed, .{});
    const issue = try h.app.store.create(.{ .title = "An issue" });
    _ = try h.app.store.create(.{ .title = "Another" });
    h.app.state.openIssue(issue.slice());
    try h.draw();
    try h.press('A', .{});
    try testing.expectEqual(1, h.app.state.modal.?.picker.items.len);
}
