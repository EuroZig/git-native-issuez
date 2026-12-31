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
    const who = try sim.identity(a);
    const commit: object.Commit = .{
        .tree = try treeOf(sim, a, files, ""),
        .parents = parents,
        .author = who.author,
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
    const bob = try person(project, "Bob");
    const now = h.snap().issues[h.snap().find(id).?].patch.?.latest().?;
    var files: issuez.code.Code(GitSim) = .init(project.a, &h.sim);
    const on = try files.anchor(now.head, now.base, .{
        .path = "src/list.zig",
        .lines = .{ .first = 3, .last = 3 },
    });
    _ = try repo.update(project.a, id, .{ .edit = .{
        .comment = "Why shout?",
        .author = bob,
        .about = .{ .anchor = on },
    } }, .{});
    _ = try repo.update(project.a, id, .{ .edit = .{
        .comment = "Not like this.",
        .author = bob,
        .about = .{ .review = .{ .verdict = .request_changes, .revision = now.head } },
    } }, .{});
    try h.app.store.reload();
    const comments = h.snap().issues[h.snap().find(id).?].comments;
    const question = for (comments) |c| {
        if (c.anchor != null) break c.oid;
    } else unreachable;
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

fn person(p: Project, name: []const u8) !object.Signature {
    var who = (try p.h.sim.identity(p.a)).author;
    who.name = name;
    who.email = try std.fmt.allocPrint(p.a, "{s}@example.invalid", .{name});
    return who;
}
