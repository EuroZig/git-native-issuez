//! The whole TUI on the simulator, driven by keys and clicks.

const std = @import("std");
const testing = std.testing;
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const ui = @import("ui.zig");
const store_mod = @import("store.zig");
const State = @import("State.zig");
const sync_job = @import("sync_job.zig");
const modal = @import("modal.zig");
const filter = @import("issuez").filter;
const timeline_view = @import("timeline_view.zig");
const timeline_edit = @import("timeline_edit.zig");
const star = @import("star.zig");
const custom_view = @import("custom_view.zig");
const mirror_setup = @import("mirror_setup.zig");
const user_state = @import("user_state.zig");
const milestone_filter = @import("issuez").milestone_filter;
const App = @import("app.zig").App;

const core = issuez.format.core;
const shortId = issuez.format.uuid.shortId;
const GitSim = issuez.backend.GitSim;
const K = vaxis.Key;
const D = issuez.format.fields.Date;

fn date(s: []const u8) issuez.engine.EditSpec.DateEdit {
    return .{ .set = D.parse(s).? };
}

pub const Harness = struct {
    arena_state: std.heap.ArenaAllocator,
    world: GitSim.World,
    sim: GitSim,
    app: App(GitSim),
    screen: vaxis.Screen,
    now_ms: i64 = 1_700_000_000_000,

    pub const cols = 140;
    pub const rows = 40;

    pub fn create() !*Harness {
        return createWorld(.{ .clones = &.{.{ .name = "local" }} });
    }

    /// With a remote, `origin`, which is clone 1 of the world.
    pub fn createRemote() !*Harness {
        return createWorld(.{ .seed = 5, .clones = &.{
            .{ .name = "local", .config = &.{.{ .key = "remote.origin.url", .value = "sim:hub" }} },
            .{ .name = "hub" },
        } });
    }

    /// The remote as another process sees it: write, then `commit`.
    pub fn hub(h: *Harness) !*GitSim {
        const sim = try h.arena_state.allocator().create(GitSim);
        sim.* = try GitSim.init(h.arena_state.allocator(), &h.world, 1);
        // Clones share the world's seed: other UUIDs than ours.
        var burn: [16]u8 = undefined;
        for (0..1000) |_| sim.randomBytes(&burn);
        return sim;
    }

    /// After another clone committed: this one sees the world anew, as
    /// a new process would. Commit its own writes before the other's.
    pub fn reopen(h: *Harness) !void {
        h.sim = try GitSim.init(h.arena_state.allocator(), &h.world, 0);
        try h.app.store.reload();
        try h.draw();
    }

    pub fn createWorld(world: GitSim.World) !*Harness {
        const h = try testing.allocator.create(Harness);
        errdefer testing.allocator.destroy(h);
        h.arena_state = .init(testing.allocator);
        h.now_ms = 1_700_000_000_000;
        h.world = world;
        // The caller's list is a temporary; commits write into it.
        h.world.clones = try h.arena_state.allocator().dupe(GitSim.World.Clone, world.clones);
        h.sim = try GitSim.init(h.arena_state.allocator(), &h.world, 0);
        h.app.init(testing.allocator, &h.sim);
        try h.app.store.reload();
        h.screen = try .init(
            testing.allocator,
            .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 },
        );
        try h.draw();
        return h;
    }

    pub fn destroy(h: *Harness) void {
        h.screen.deinit(testing.allocator);
        h.app.deinit();
        h.arena_state.deinit();
        testing.allocator.destroy(h);
    }

    /// Both of an issue's dates, `YYYY-MM-DD`.
    pub fn setDates(h: *Harness, id: []const u8, start: []const u8, due: []const u8) !void {
        try h.app.store.edit(id, .{ .start_date = date(start), .due_date = date(due) });
    }

    pub fn win(h: *Harness) ui.Window {
        return .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = cols,
            .height = rows,
            .screen = &h.screen,
        };
    }

    pub fn draw(h: *Harness) !void {
        try h.app.draw(h.win(), @divFloor(h.now_ms, 1000));
    }

    pub fn input(h: *Harness, in: State.Input) !void {
        h.now_ms += 50;
        try testing.expect(try h.app.handle(in, h.now_ms));
        try h.draw();
    }

    pub fn press(h: *Harness, cp: u21, mods: K.Modifiers) !void {
        var buf: [4]u8 = undefined;
        const printable = cp >= 0x20 and cp < 0x7f and !mods.ctrl;
        const n = if (printable) std.unicode.utf8Encode(cp, &buf) catch 0 else 0;
        try h.input(
            .{
                .key = .{
                    .codepoint = cp,
                    .mods = mods,
                    .text = if (printable) buf[0..n] else null,
                },
            },
        );
    }

    pub fn typeText(h: *Harness, s: []const u8) !void {
        for (s) |c| try h.press(c, .{});
    }

    /// A click in the middle of the first hit with this target, which
    /// must be the one on top there.
    pub fn click(h: *Harness, target: ui.Target) !void {
        return h.clickWith(target, .{});
    }

    pub fn clickWith(h: *Harness, target: ui.Target, mods: vaxis.Mouse.Modifiers) !void {
        const hit = for (h.app.state.hits.items.items) |x| {
            if (x.target.eql(target)) break x;
        } else return error.NoSuchTarget;
        const m: vaxis.Mouse = .{
            .col = @intCast(hit.x + hit.w / 2),
            .row = @intCast(hit.y + hit.h / 2),
            .button = .left,
            .mods = mods,
            .type = .press,
        };
        const found = h.app.state.hits.find(m.col, m.row) orelse return error.TargetCovered;
        if (!found.target.eql(target)) return error.TargetCovered;
        try h.input(.{ .mouse = m });
        var up = m;
        up.type = .release;
        try h.input(.{ .mouse = up });
    }

    pub fn snap(h: *Harness) *const store_mod.Snapshot {
        return &h.app.store.snap;
    }

    pub fn byTitle(h: *Harness, title: []const u8) ?u32 {
        for (h.snap().issues, 0..) |issue, i| {
            if (std.mem.eql(u8, issue.title, title)) return @intCast(i);
        }
        return null;
    }

    /// Whether the screen shows the text on some row.
    /// The cell `needle` starts on, on the first row showing it.
    pub fn cellOf(h: *Harness, needle: []const u8) ?vaxis.Cell {
        const p = h.posOf(needle) orelse return null;
        return h.screen.readCell(p.x, p.y);
    }

    /// A right click on the screen cell `x`, `y`.
    pub fn rightClick(h: *Harness, x: u16, y: u16) !void {
        const m: vaxis.Mouse = .{
            .col = @intCast(x),
            .row = @intCast(y),
            .button = .right,
            .mods = .{},
            .type = .press,
        };
        try h.input(.{ .mouse = m });
        var up = m;
        up.type = .release;
        try h.input(.{ .mouse = up });
    }

    /// The screen, to look at while writing a test.
    pub fn dump(h: *Harness) void {
        for (0..rows) |y| {
            for (0..cols) |x| {
                const cell = h.screen.readCell(@intCast(x), @intCast(y)) orelse continue;
                std.debug.print("{s}", .{cell.char.grapheme});
            }
            std.debug.print("\n", .{});
        }
    }

    /// Where `needle` starts on the screen.
    pub fn posOf(h: *Harness, needle: []const u8) ?struct { x: u16, y: u16 } {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(testing.allocator);
        var starts: std.ArrayList(u16) = .empty;
        defer starts.deinit(testing.allocator);
        for (0..rows) |y| {
            line.clearRetainingCapacity();
            starts.clearRetainingCapacity();
            for (0..cols) |x| {
                const cell = h.screen.readCell(@intCast(x), @intCast(y)) orelse continue;
                for (cell.char.grapheme) |_|
                    starts.append(testing.allocator, @intCast(x)) catch return null;
                line.appendSlice(testing.allocator, cell.char.grapheme) catch return null;
            }
            const at = std.mem.find(u8, line.items, needle) orelse continue;
            return .{ .x = starts.items[at], .y = @intCast(y) };
        }
        return null;
    }

    pub fn shows(h: *Harness, needle: []const u8) bool {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(testing.allocator);
        for (0..rows) |y| {
            line.clearRetainingCapacity();
            for (0..cols) |x| {
                const cell = h.screen.readCell(@intCast(x), @intCast(y)) orelse continue;
                line.appendSlice(testing.allocator, cell.char.grapheme) catch return false;
            }
            if (std.mem.find(u8, line.items, needle) != null) return true;
        }
        return false;
    }
};

test "create an issue from the list with the keyboard" {
    const h = try Harness.create();
    defer h.destroy();
    try testing.expect(h.shows("No issues yet."));

    try h.press('n', .{});
    try testing.expect(h.app.state.modal != null);
    try h.typeText("Fix the login page");
    try h.press(K.tab, .{});
    try h.typeText("It breaks.");
    try h.press(K.tab, .{});
    try h.press(K.right, .{});
    try h.press(K.right, .{});
    try h.press(K.right, .{}); // high
    try h.press(K.tab, .{});
    try h.press(K.tab, .{});
    try h.typeText("bug, ui");
    try h.press('s', .{ .ctrl = true });

    try testing.expect(h.app.state.modal == null);
    const i = h.byTitle("Fix the login page").?;
    const issue = h.snap().issues[i];
    try testing.expectEqualStrings("It breaks.", issue.description);
    try testing.expectEqualStrings("high", issue.field("Priority").?);
    try testing.expectEqual(@as(usize, 2), issue.labels.len);
    try testing.expect(h.shows("Fix the login page"));
}

test "a sub-issue from the parent's detail view, by mouse" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Release 1.0" });
    try h.draw();

    // Double-click opens.
    try h.click(.{ .row = 0 });
    try h.click(.{ .row = 0 });
    try testing.expectEqual(ui.View.detail, h.app.state.view);
    try testing.expect(h.shows("Sub-issues"));

    // The section's item: "+ add sub-issue".
    const add = for (h.app.state.detail.items.items, 0..) |it, n| {
        if (it == .add_child and n >= h.app.state.detail.first) break n;
    } else unreachable;
    try h.click(.{ .item = @intCast(add) });
    try testing.expect(h.app.state.modal.? == .form);
    try h.typeText("Write the changelog");
    try h.click(.{ .modal = .ok });

    const parent = h.byTitle("Release 1.0").?;
    const child = h.byTitle("Write the changelog").?;
    try testing.expectEqual(parent, h.snap().proj.parent[child]);
    // Still on the parent, which lists it.
    try testing.expectEqual(ui.View.detail, h.app.state.view);
    try testing.expect(h.shows("Write the changelog"));
    try testing.expect(h.shows("0/1 done"));
}

test "existing issues as sub-issues from the detail view" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const grand = try st.create(.{ .title = "Roadmap" });
    const parent = try st.create(.{ .title = "Release 1.0", .parent = grand.slice() });
    _ = try st.create(.{ .title = "Already a child", .parent = parent.slice() });
    const other = try st.create(.{ .title = "Other parent" });
    _ = try st.create(.{ .title = "Login page" });
    _ = try st.create(.{ .title = "Logout button", .parent = other.slice() });
    try h.draw();
    h.app.state.openIssue(parent.slice());
    try h.draw();

    // A lists all but itself, its ancestors and its sub-issues.
    try h.press('A', .{});
    const p = &h.app.state.modal.?.picker;
    try testing.expectEqual(@as(usize, 3), p.items.len);
    for (p.items) |it| {
        try testing.expect(std.mem.indexOf(u8, it.label, "Roadmap") == null);
        try testing.expect(std.mem.indexOf(u8, it.label, "Already a child") == null);
    }
    try testing.expect(h.shows("Add sub-issues to #"));
    try testing.expect(h.shows("sub-issue of #"));
    // Both "Log" ones in one go, one of them moving from another parent.
    try h.typeText("log");
    try h.press(K.tab, .{});
    try h.press(K.tab, .{});
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("added 2 issues as sub-issues"));
    const pi = h.byTitle("Release 1.0").?;
    try testing.expectEqual(pi, h.snap().proj.parent[h.byTitle("Login page").?]);
    try testing.expectEqual(pi, h.snap().proj.parent[h.byTitle("Logout button").?]);
    try testing.expect(h.shows("0/3 done"));

    // By mouse, from the section's row.
    const add = for (h.app.state.detail.items.items, 0..) |it, n| {
        if (it == .add_existing and n >= h.app.state.detail.first) break n;
    } else unreachable;
    try h.click(.{ .item = @intCast(add) });
    try h.typeText("other");
    try h.click(.{ .modal = .{ .choice = 0 } });
    try testing.expectEqual(pi, h.snap().proj.parent[h.byTitle("Other parent").?]);
    try testing.expect(h.shows("as a sub-issue of"));
}

test "edit fields in the detail view" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Old title" });
    try h.draw();
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.detail, h.app.state.view);

    // Title by shortcut.
    try h.press('t', .{});
    try h.press('u', .{ .ctrl = true });
    try h.typeText("New title");
    try h.press(K.enter, .{});
    try testing.expect(h.byTitle("New title") != null);

    // Priority from the menu, by clicking the field.
    try h.click(.{ .item = for (h.app.state.detail.items.items, 0..) |it, n| {
        if (it == .field and it.field == .priority) break @intCast(n);
    } else unreachable });
    try testing.expect(h.app.state.modal.? == .menu);
    try h.click(.{ .modal = .{ .choice = 4 } }); // critical
    const i = h.byTitle("New title").?;
    try testing.expectEqualStrings("critical", h.snap().issues[i].field("Priority").?);

    // A bad date stays in the prompt.
    try h.press('d', .{});
    try h.typeText("someday");
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal != null);
    try h.press('u', .{ .ctrl = true });
    try h.typeText("2026-12-01");
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.snap().issues[h.byTitle("New title").?].due_date != null);

    // Description and a comment.
    try h.press('e', .{});
    try h.typeText("Line one");
    try h.press(K.enter, .{});
    try h.typeText("Line two");
    try h.press('s', .{ .ctrl = true });
    try testing.expectEqualStrings(
        "Line one\nLine two",
        h.snap().issues[h.byTitle("New title").?].description,
    );
    try h.press('c', .{});
    try h.typeText("Done soon.");
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.shows("Done soon."));

    // Close it.
    try h.press('x', .{});
    try testing.expect(h.snap().isDone(h.byTitle("New title").?));
}

test "detail: lock, ref, origin, reactions and purged comments" {
    const h = try Harness.create();
    defer h.destroy();
    const a = h.arena_state.allocator();
    const repo = issuez.Repo(GitSim).init(&h.sim);
    const created = try repo.create(a, .{
        .title = "Imported",
        .original = .{ .author = "octo@github", .id = "gh-12" },
    }, .{});
    const ref = try std.fmt.allocPrint(a, "refs/issues/{s}", .{created.id});
    _ = try repo.edit(
        a,
        ref,
        .{ .locked = true, .lock_reason = "too heated", .ref = .{ .set = "v2" } },
        .{},
    );
    const bad = try repo.comment(a, ref, .{ .text = "Abuse" }, .{});
    const fine = try repo.comment(
        a,
        ref,
        .{ .text = "Fine", .original = .{ .author = "cat@github" } },
        .{},
    );
    _ = try repo.react(a, ref, .{ .emoji = ":+1:" }, .{});
    _ = try repo.react(a, ref, .{ .target = fine.tip, .emoji = "heart" }, .{});
    _ = try issuez.purge.Purge(GitSim).fromRepo(repo).comment(a, ref, bad.tip, .{}, .{});
    try h.app.store.reload();
    try h.draw();
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.detail, h.app.state.view);
    try testing.expect(h.shows(" locked "));
    try testing.expect(h.shows("locked: too heated"));
    try testing.expect(h.shows("Refs        v2"));
    try testing.expect(h.shows("imported from octo@github (gh-12)"));
    try testing.expect(h.shows(":+1: 1"));
    try testing.expect(h.shows("(via cat@github)"));
    try testing.expect(h.shows("heart 1"));
    try testing.expect(h.shows("(purged)"));
    try testing.expect(!h.shows("Abuse"));
}

test "detail: descriptions and comments as Markdown, r as written" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{
        .title = "Doc",
        .body = "# Plan\n\nSome **bold** and [a link](https://example.com).\n\n" ++
            "- one\n- two\n\n[WIP",
    });
    try h.app.store.comment(id.slice(), "A *note*\n\nmore text");
    h.app.state.openIssue(id.slice());
    try h.draw();
    try testing.expect(h.shows("Some bold and a link."));
    try testing.expect(!h.shows("**"));
    try testing.expect(h.shows("[WIP"));
    // The subject is the comment's first paragraph.
    try testing.expect(h.shows("A note"));
    try testing.expect(h.shows("more text"));
    const bold = h.cellOf("bold and").?;
    try testing.expect(bold.style.bold);
    const link = h.cellOf("a link").?;
    try testing.expectEqualStrings("https://example.com", link.link.uri);

    try h.press('r', .{});
    try testing.expect(h.shows("Some **bold** and [a link](https://example.com)."));
    try testing.expect(h.shows("A *note*"));
    try h.press('r', .{});
    try testing.expect(!h.shows("**"));
}

const FakeImages = struct {
    issue: []const u8 = "",
    loads: u32 = 0,

    fn load(
        context: *anyopaque,
        issue_id: []const u8,
        a: issuez.model.issue.Attachment,
    ) ?vaxis.Image {
        const self: *FakeImages = @ptrCast(@alignCast(context));
        self.issue = issue_id;
        self.loads += 1;
        _ = a;
        // 200×100 pixels: 20 columns by 5 rows of 10×20 cells.
        return .init(3, 200, 100);
    }
};

fn imageCells(h: *Harness) u32 {
    var n: u32 = 0;
    for (h.screen.buf) |cell| if (cell.image != null) {
        n += 1;
    };
    return n;
}

test "detail: an image attachment GitHub linked with <img> is drawn, or named" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Shots" });
    const a = h.arena_state.allocator();
    const repo = h.app.store.repo();
    const ref = try std.fmt.allocPrint(a, "refs/issues/{s}", .{id.slice()});
    const added = try issuez.Attachments(GitSim).fromRepo(repo).add(a, ref, .{ .files = &.{.{
        .name = "shot.png",
        .data = issuez.format.attachment.samples.png,
    }} }, .{});
    try h.app.store.reload();
    const text = try std.fmt.allocPrint(
        a,
        "Look:\n\n> <img width=\"452\" alt=\"image\" src=\"attachment:{s}\" />\n\nafter",
        .{added.ids[0]},
    );
    try h.app.store.comment(id.slice(), text);
    h.app.state.openIssue(id.slice());

    // A terminal without images: the caption names it.
    try h.draw();
    try testing.expect(h.shows("Image: image  shot.png"));
    try testing.expectEqual(@as(u32, 0), imageCells(h));

    // With images and the cell size: drawn, in the quote, no caption.
    var fake: FakeImages = .{};
    h.app.state.images = .{ .context = &fake, .loadFn = FakeImages.load };
    h.screen.width_pix = Harness.cols * 10;
    h.screen.height_pix = Harness.rows * 20;
    try h.draw();
    try testing.expectEqual(@as(u32, 1), imageCells(h));
    try testing.expectEqualStrings(id.slice(), fake.issue);
    try testing.expect(!h.shows("Image: image"));
    try testing.expect(h.shows("Look:"));
    try testing.expect(h.shows("after"));
}

test "detail: v selects blocks of a text, y copies their lines as written" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{
        .title = "Doc",
        .body = "# Plan\n\nFirst line\nsecond **line**\n\n```\ncode\n```\n\nEnd.",
    });
    try h.app.store.comment(id.slice(), "A *note*\n\nmore text");
    h.app.state.openIssue(id.slice());
    const st = &h.app.state;
    st.detail.focused = .{ .item = .description };
    try h.draw();

    // From the description's first block: the heading, then down a line.
    try h.press('v', .{});
    try testing.expect(h.shows("y ⏎ copy"));
    try h.press('j', .{});
    try testing.expectEqual(ui.palette.select_bg, h.cellOf("First line").?.style.bg);
    try h.press('y', .{});
    try testing.expectEqualStrings("# Plan\n\nFirst line", st.takeClipboard().?);
    try testing.expect(h.shows("copied 3 lines of the description"));
    try testing.expectEqual(null, st.detail.select);
    try testing.expect(!std.meta.eql(h.cellOf("First line").?.style.bg, ui.palette.select_bg));

    // Into the code block: with both its fences.
    try h.press('v', .{});
    try h.press('j', .{});
    try h.press('j', .{});
    // The other end: from the third block to the last but one.
    try h.press('o', .{});
    try h.press('G', .{});
    try h.press('k', .{});
    try h.press('y', .{});
    try testing.expectEqualStrings("second **line**\n\n```\ncode\n```", st.takeClipboard().?);

    // Past the description's end: the comment, a selection of its own.
    try h.press('v', .{});
    try h.press('G', .{});
    try h.press('j', .{});
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("A *note*", st.takeClipboard().?);
    try testing.expect(h.shows("copied 1 line of the comment"));

    // esc cancels; as written (r), a unit is a line.
    try h.press('r', .{});
    try h.press('v', .{});
    try h.press('j', .{});
    try h.press('j', .{});
    try h.press('y', .{});
    try testing.expectEqualStrings("# Plan\n\nFirst line", st.takeClipboard().?);
    try h.press('v', .{});
    try h.press(K.escape, .{});
    try testing.expectEqual(null, st.detail.select);
    try testing.expect(h.shows("v select text"));
}

test "copy: a right click offers the line, its links, the text and the issue" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{
        .title = "Doc",
        .body = "Intro\n\nSee [the docs](https://example.com/d) **now**\n\nEnd.",
    });
    const st = &h.app.state;
    try h.draw();
    // On a list row: that issue's, as C has them, at the mouse.
    const row = h.posOf("Doc").?;
    try h.rightClick(row.x, row.y);
    try testing.expect(h.shows("Reference"));
    try testing.expect(h.shows("Branch"));
    const menu = &st.modal.?.menu;
    try testing.expect(menu.at != null);
    try h.press(K.enter, .{});
    try testing.expectEqualStrings(
        issuez.format.uuid.shortId(id.slice()),
        st.takeClipboard().?,
    );

    // On a line of the description: the line as written, its link, the
    // description, a selection from there.
    st.openIssue(id.slice());
    try h.draw();
    const line = h.posOf("See the docs").?;
    try h.rightClick(line.x + 3, line.y);
    try testing.expect(h.shows("Select from here"));
    try testing.expect(h.shows("Link        https://example.com/d"));
    try h.press(K.enter, .{});
    const written = "See [the docs](https://example.com/d) **now**";
    try testing.expectEqualStrings(written, st.takeClipboard().?);
    try h.rightClick(line.x, line.y);
    try h.press('j', .{});
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("https://example.com/d", st.takeClipboard().?);
    // Select from here: v's selection, on that line.
    try h.rightClick(line.x, line.y);
    const opts = st.modal.?.menu.options;
    const sel = for (opts, 0..) |o, n| {
        if (std.mem.startsWith(u8, o.label, "Select")) break n;
    } else unreachable;
    st.modal.?.menu.selected = @intCast(sel);
    try h.press(K.enter, .{});
    try h.press('j', .{});
    try h.press('y', .{});
    try testing.expectEqualStrings(written ++ "\n\nEnd.", st.takeClipboard().?);
    // Off the text, in the issue: the issue's.
    const title = h.posOf("opened by").?;
    try h.rightClick(title.x, title.y);
    try testing.expect(h.shows("Reference"));
    try testing.expect(!h.shows("Select from here"));
    try h.press(K.escape, .{});
    // On the status bar's message: the message.
    st.fail("run: git issue auth login", .{});
    try h.draw();
    const msg = h.posOf("run: git issue").?;
    try h.rightClick(msg.x, msg.y);
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("run: git issue auth login", st.takeClipboard().?);
}

test "copy: the detail view's buttons, the ID and the status message" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Doc", .body = "# Plan\n\n**as written**" });
    try h.app.store.comment(id.slice(), "A *note*\n\nmore text");
    h.app.state.openIssue(id.slice());
    try h.draw();
    const st = &h.app.state;
    try testing.expectEqual(null, st.takeClipboard());
    try testing.expect(h.shows("─ ⧉ copy  ✎ edit  e"));

    try h.click(.{ .copy = .description });
    try testing.expectEqualStrings("# Plan\n\n**as written**", st.takeClipboard().?);
    try testing.expect(h.shows("copied description"));
    // Once: the terminal has it.
    try testing.expectEqual(null, st.takeClipboard());

    const i = h.byTitle("Doc").?;
    const at = for (h.snap().issues[i].comments, 0..) |cm, n| {
        if (std.mem.eql(u8, cm.subject, "A *note*")) break n;
    } else unreachable;
    try h.click(.{ .copy = .{ .comment = @intCast(at) } });
    try testing.expectEqualStrings("A *note*\n\nmore text", st.takeClipboard().?);

    try h.click(.{ .copy = .id });
    try testing.expectEqualStrings(issuez.format.uuid.shortId(id.slice()), st.takeClipboard().?);

    // The message, as it was: not "copied the message".
    st.fail("run: git issue auth login --host example.com", .{});
    try h.draw();
    try h.click(.{ .copy = .status });
    try testing.expectEqualStrings(
        "run: git issue auth login --host example.com",
        st.takeClipboard().?,
    );
}

test "copy: C's menu, from the list and in an issue" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Light and dark: palettes", .body = "Body" });
    const short = issuez.format.uuid.shortId(id.slice());
    try h.draw();
    const st = &h.app.state;

    try h.press('C', .{});
    try testing.expect(st.modal.? == .menu);
    try testing.expect(h.shows("Copy from #"));
    // A letter jumps: Branch.
    try h.press('b', .{});
    try h.press(K.enter, .{});
    try testing.expect(st.modal == null);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        try std.fmt.bufPrint(&buf, "{s}-light-and-dark-palettes", .{short}),
        st.takeClipboard().?,
    );
    try testing.expect(h.shows("copied Branch"));

    try h.press(K.enter, .{});
    try testing.expect(st.view == .detail);
    try h.press('C', .{});
    try h.press('r', .{});
    try h.press(K.enter, .{});
    try testing.expectEqualStrings(
        try std.fmt.bufPrint(&buf, "#{s} Light and dark: palettes", .{short}),
        st.takeClipboard().?,
    );

    // Nothing to copy from on the milestones view.
    try h.press(K.escape, .{});
    try h.press('3', .{});
    try h.press('C', .{});
    try testing.expect(st.modal == null);
    try testing.expectEqual(null, st.takeClipboard());
}

test "theme: P's menu marks the choice and hands the new one over once" {
    const h = try Harness.create();
    defer h.destroy();
    try h.draw();
    const st = &h.app.state;
    try testing.expectEqual(.system, st.theme);

    try h.press('P', .{});
    try testing.expect(st.modal.? == .menu);
    try testing.expect(h.shows("Colors"));
    try testing.expectEqual(0, st.modal.?.menu.selected);
    // A letter jumps: Light.
    try h.press('l', .{});
    try h.press(K.enter, .{});
    try testing.expect(st.modal == null);
    try testing.expectEqual(.light, st.takeTheme().?);
    try testing.expectEqual(null, st.takeTheme());
    try testing.expect(h.shows("colors: light"));

    // Opened again, at the choice; Escape changes nothing.
    try h.press('P', .{});
    try testing.expectEqual(2, st.modal.?.menu.selected);
    try h.press(K.escape, .{});
    try testing.expectEqual(null, st.takeTheme());
    try testing.expectEqual(.light, st.theme);
    // In an issue, P is its parent.
    _ = try h.app.store.create(.{ .title = "Child" });
    try h.press('1', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.detail, st.view);
    try h.press('P', .{});
    try testing.expect(st.modal != null and !h.shows("Colors"));
}

test "board: move cards with keys and by dragging" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Card" });
    try h.press('2', .{});
    try testing.expectEqual(ui.View.board, h.app.state.view);
    try testing.expect(h.shows("backlog"));

    try h.press('>', .{});
    try testing.expectEqualStrings("ready", h.snap().issues[h.byTitle("Card").?].workflow.?);

    // Drag from "ready" (column 1) to "review" (column 3).
    const card = for (h.app.state.hits.items.items) |x| {
        if (x.target == .card) break x;
    } else unreachable;
    const target = for (h.app.state.hits.items.items) |x| {
        if (x.target == .column and x.target.column == 3) break x;
    } else unreachable;
    const press: vaxis.Mouse = .{
        .col = @intCast(card.x + 2),
        .row = @intCast(card.y + 1),
        .button = .left,
        .mods = .{},
        .type = .press,
    };
    try h.input(.{ .mouse = press });
    var drag = press;
    drag.type = .drag;
    drag.col = @intCast(target.x + 2);
    drag.row = @intCast(target.y + 4);
    try h.input(.{ .mouse = drag });
    try testing.expect(h.shows("drop"));
    var up = drag;
    up.type = .release;
    try h.input(.{ .mouse = up });
    try testing.expectEqualStrings("review", h.snap().issues[h.byTitle("Card").?].workflow.?);

    // To done closes, and with scope "open" done work is hidden.
    try h.press('>', .{});
    try testing.expect(h.snap().isDone(h.byTitle("Card").?));
    try testing.expect(h.shows("Done work is hidden."));
}

test "board: your order by default; J and K move a card, keys only where needed" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "One" });
    _ = try h.app.store.create(.{ .title = "Two" });
    _ = try h.app.store.create(.{ .title = "Three" });
    try h.press('2', .{});
    const s = &h.app.state;
    try testing.expectEqual(filter.SortKey.rank, s.bd_query.key);
    // None has a key: oldest first, new ones last.
    const titles = struct {
        fn of(hh: *Harness) [3][]const u8 {
            var out: [3][]const u8 = undefined;
            const cards = hh.app.state.board.columns[0].cards;
            for (cards[0..3], &out) |i, *t| t.* = hh.snap().issues[i].title;
            return out;
        }
    }.of;
    try testing.expectEqualStrings("One", titles(h)[0]);
    try testing.expectEqualStrings("Three", titles(h)[2]);
    // The list keeps its own sort.
    try testing.expectEqual(filter.SortKey.updated, s.query.key);

    // Three up one place: One and Two above it get keys, then Three.
    try h.press('G', .{});
    try h.press('K', .{});
    try testing.expectEqualStrings("Three", titles(h)[1]);
    try testing.expectEqualStrings("Two", titles(h)[2]);
    try testing.expect(h.snap().issues[h.byTitle("One").?].rank != null);
    try testing.expect(h.snap().issues[h.byTitle("Three").?].rank != null);
    try testing.expect(h.snap().issues[h.byTitle("Two").?].rank == null);
    // The selection follows the card.
    try testing.expectEqualStrings("Three", h.snap().issues[s.board.selectedIssue().?].title);
    // To the top with shift+↑: Three alone is written.
    const two_tip = h.snap().issues[h.byTitle("Two").?].tip;
    const one_tip = h.snap().issues[h.byTitle("One").?].tip;
    try h.press(K.up, .{ .shift = true });
    try testing.expectEqualStrings("Three", titles(h)[0]);
    try testing.expect(h.snap().issues[h.byTitle("One").?].tip.eql(one_tip));
    try testing.expect(h.snap().issues[h.byTitle("Two").?].tip.eql(two_tip));
    // Already at the top: nothing.
    try h.press('K', .{});
    try testing.expectEqualStrings("Three", titles(h)[0]);
    // J back down.
    try h.press('J', .{});
    try testing.expectEqualStrings("One", titles(h)[0]);
    try testing.expectEqualStrings("Three", titles(h)[1]);

    // Sorted otherwise, or reversed: a hint, nothing written.
    const three_tip = h.snap().issues[h.byTitle("Three").?].tip;
    try h.press('S', .{});
    try h.press('K', .{});
    try testing.expect(h.shows("S first"));
    try h.press('S', .{});
    try h.press('s', .{});
    try h.press('t', .{});
    try h.press(K.enter, .{});
    try h.press('K', .{});
    try testing.expect(h.shows("s → rank orders cards by hand"));
    try testing.expect(h.snap().issues[h.byTitle("Three").?].tip.eql(three_tip));
}

/// Holds a board card and moves the pointer to `to`, `dy` rows into it,
/// without letting go.
fn dragCard(h: *Harness, from: ui.Target, to: ui.Target, dy: u16) !vaxis.Mouse {
    const hit = struct {
        fn of(hh: *Harness, t: ui.Target) !ui.Hit {
            for (hh.app.state.hits.items.items) |x| if (x.target.eql(t)) return x;
            return error.NoSuchTarget;
        }
    }.of;
    const a = try hit(h, from);
    const b = try hit(h, to);
    // Not a double click with the last press.
    h.now_ms += State.double_click_ms;
    const press: vaxis.Mouse = .{
        .col = @intCast(a.x + 2),
        .row = @intCast(a.y + @min(a.h -| 1, 1)),
        .button = .left,
        .mods = .{},
        .type = .press,
    };
    try h.input(.{ .mouse = press });
    var drag = press;
    drag.type = .drag;
    drag.col = @intCast(b.x + 2);
    drag.row = @intCast(b.y + dy);
    try h.input(.{ .mouse = drag });
    return drag;
}

fn release(h: *Harness, at: vaxis.Mouse) !void {
    var up = at;
    up.type = .release;
    try h.input(.{ .mouse = up });
}

test "board: a card dragged to a place, in its column or another, with a drop line" {
    const h = try Harness.create();
    defer h.destroy();
    for ([_][]const u8{ "One", "Two", "Three" }) |t| _ = try h.app.store.create(.{ .title = t });
    const ready = try h.app.store.create(.{ .title = "Ready", .workflow = "ready" });
    try h.app.store.edit(ready.slice(), .{ .rank = .{ .set = "i" } });
    try h.press('2', .{});
    const s = &h.app.state;
    const card = struct {
        fn of(c: u16, n: u32) ui.Target {
            return .{ .card = .{ .column = c, .index = n } };
        }
    }.of;
    const title = struct {
        fn at(hh: *Harness, c: u16, n: u32) []const u8 {
            return hh.snap().issues[hh.app.state.board.columns[c].cards[n]].title;
        }
    }.at;

    // One into the lower half of Three: last; the line shows meanwhile.
    var at = try dragCard(h, card(0, 0), card(0, 2), 3);
    try testing.expectEqual(@as(?u32, 3), s.drag.?.slot);
    try testing.expect(h.shows("━━━━"));
    try release(h, at);
    try testing.expectEqualStrings("Two", title(h, 0, 0));
    try testing.expectEqualStrings("Three", title(h, 0, 1));
    try testing.expectEqualStrings("One", title(h, 0, 2));
    // Where it was: nothing written, no line.
    const tip = h.snap().issues[h.byTitle("One").?].tip;
    at = try dragCard(h, card(0, 2), card(0, 2), 0);
    try testing.expect(!h.shows("━━━━"));
    try release(h, at);
    try testing.expect(h.snap().issues[h.byTitle("One").?].tip.eql(tip));

    // Two above Ready in the next column: one commit, state and place.
    at = try dragCard(h, card(0, 0), card(1, 0), 0);
    try release(h, at);
    const two = h.snap().issues[h.byTitle("Two").?];
    try testing.expectEqualStrings("ready", two.workflow.?);
    try testing.expectEqualStrings("Two", title(h, 1, 0));
    try testing.expectEqualStrings("Ready", title(h, 1, 1));
    try testing.expect(h.snap().issues[h.byTitle("Ready").?].rank.?.len > 0);
    try testing.expect(h.shows("→ ready"));

    // Sorted otherwise: in its column a hint, across a plain move.
    try h.press('s', .{});
    try h.press('t', .{});
    try h.press(K.enter, .{});
    const three = h.snap().issues[h.byTitle("Three").?].tip;
    at = try dragCard(h, card(0, 0), card(0, 1), 3);
    try testing.expect(!h.shows("━━━━"));
    try release(h, at);
    try testing.expect(h.shows("s → rank orders cards by hand"));
    try testing.expect(h.snap().issues[h.byTitle("Three").?].tip.eql(three));
}

test "board: a drop after the column changed under the drag goes by the card's ID" {
    const h = try Harness.create();
    defer h.destroy();
    for ([_][]const u8{ "One", "Two", "Three" }) |t| _ = try h.app.store.create(.{ .title = t });
    try h.press('2', .{});
    const s = &h.app.state;
    // Three held (the third card), then the others close elsewhere: the
    // column holds Three alone when it is let go of at its end.
    const at = try dragCard(h, .{ .card = .{ .column = 0, .index = 2 } }, .{ .column = 0 }, 4);
    for ([_][]const u8{ "One", "Two" }) |t| {
        try h.app.store.setState(h.snap().issues[h.byTitle(t).?].id, .closed, null);
    }
    try h.draw();
    try testing.expectEqual(1, s.board.columns[0].cards.len);
    const tip = h.snap().issues[h.byTitle("Three").?].tip;
    try release(h, at);
    // Where it already is: nothing written, nothing out of bounds.
    try testing.expect(h.snap().issues[h.byTitle("Three").?].tip.eql(tip));

    // Within done work too, as J and K do.
    s.bd_query.scope = .all;
    s.filterChanged();
    try h.draw();
    const done: u16 = for (s.board.columns, 0..) |c, n| {
        if (c.done and c.cards.len == 2) break @intCast(n);
    } else return error.NoDoneColumn;
    const cards = s.board.columns[done].cards;
    // The snapshot goes with the write.
    const first = try testing.allocator.dupe(u8, h.snap().issues[cards[0]].title);
    defer testing.allocator.free(first);
    const to = try dragCard(h, .{ .card = .{ .column = done, .index = 0 } }, .{
        .card = .{ .column = done, .index = 1 },
    }, 3);
    try release(h, to);
    const now = s.board.columns[done].cards;
    try testing.expectEqualStrings(first, h.snap().issues[now[1]].title);
}

test "list: rows in your order, dragged to a place or moved with J and K" {
    const h = try Harness.create();
    defer h.destroy();
    for ([_][]const u8{ "One", "Two", "Three" }) |t| _ = try h.app.store.create(.{ .title = t });
    try h.draw();
    const s = &h.app.state;
    const title = struct {
        fn at(hh: *Harness, n: u32) []const u8 {
            return hh.snap().issues[hh.app.state.list.rows[n].issue].title;
        }
    }.at;
    // Sorted otherwise: a hint, nothing written.
    try h.press('K', .{});
    try testing.expect(h.shows("s → rank orders rows by hand"));
    try h.press('s', .{});
    try h.press('r', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(filter.SortKey.rank, s.query.key);
    try testing.expectEqualStrings("One", title(h, 0));

    // Three dragged onto One takes its place, marked meanwhile.
    const at = try dragCard(h, .{ .row = 2 }, .{ .row = 0 }, 0);
    try testing.expectEqual(@as(?u32, 0), s.drag.?.slot);
    try testing.expect(h.shows("▶"));
    try release(h, at);
    try testing.expectEqualStrings("Three", title(h, 0));
    try testing.expectEqualStrings("One", title(h, 1));
    try testing.expectEqualStrings("Two", title(h, 2));
    // J moves the selected row down.
    s.list.selected = 0;
    s.list.selected_id = .of(h.snap().issues[s.list.rows[0].issue].id);
    try h.press('J', .{});
    try testing.expectEqualStrings("One", title(h, 0));
    try testing.expectEqualStrings("Three", title(h, 1));
    try testing.expectEqualStrings("Three", h.snap().issues[s.list.selectedIssue().?].title);
    // In the tree: a hint.
    try h.press('t', .{});
    try h.press('K', .{});
    try testing.expect(h.shows("t first"));
}

test "then by rank: J, K and drags order within the group, not out of it" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "A", .priority = .high });
    _ = try h.app.store.create(.{ .title = "B", .priority = .high });
    _ = try h.app.store.create(.{ .title = "C", .priority = .low });
    const s = &h.app.state;
    const tip = struct {
        fn of(hh: *Harness, t: []const u8) issuez.engine.Oid {
            return hh.snap().issues[hh.byTitle(t).?].tip;
        }
    }.of;
    const card = struct {
        fn of(n: u32) ui.Target {
            return .{ .card = .{ .column = 0, .index = n } };
        }
    }.of;

    // The board, by priority, then by rank: high's A and B, then C.
    try h.press('2', .{});
    s.bd_query.key = .priority;
    try h.press('J', .{});
    try testing.expect(h.shows("b → rank within groups"));
    s.bd_query.then = .rank;
    try h.draw();
    try expectTitles(h, s.board.columns[0].cards, &.{ "A", "B", "C" });
    try h.press('J', .{});
    try expectTitles(h, s.board.columns[0].cards, &.{ "B", "A", "C" });
    const a = tip(h, "A");
    const c = tip(h, "C");
    try h.press('J', .{});
    try testing.expect(h.shows("rank orders cards within high"));
    try testing.expect(tip(h, "A").eql(a) and tip(h, "C").eql(c));
    // Into another group: no drop line, a hint, nothing written.
    var at = try dragCard(h, card(2), card(0), 0);
    try testing.expect(!h.shows("━━━━"));
    try release(h, at);
    try testing.expect(h.shows("rank orders cards within low"));
    try testing.expect(tip(h, "C").eql(c));
    // Within it: B after A.
    at = try dragCard(h, card(0), card(1), 3);
    try testing.expect(h.shows("━━━━"));
    try release(h, at);
    try expectTitles(h, s.board.columns[0].cards, &.{ "A", "B", "C" });
    try h.press('B', .{});
    try h.press('J', .{});
    try testing.expect(h.shows("B first"));
    // By titles, which make no groups: rank orders nothing.
    s.bd_query = .{ .key = .title, .then = .rank };
    try h.press('J', .{});
    try testing.expect(h.shows("s → rank orders cards by hand"));

    // The list, the same.
    try h.press('1', .{});
    s.query.key = .priority;
    s.query.then = .rank;
    try h.draw();
    try expectRows(h, &.{ "A", "B", "C" });
    s.list.selected = 0;
    s.list.selected_id = .of(h.snap().issues[s.list.rows[0].issue].id);
    try h.press('J', .{});
    try expectRows(h, &.{ "B", "A", "C" });
    try h.press('J', .{});
    try testing.expect(h.shows("rank orders rows within high"));
    at = try dragCard(h, .{ .row = 2 }, .{ .row = 0 }, 0);
    try testing.expect(!h.shows("▶"));
    try release(h, at);
    try testing.expect(h.shows("rank orders rows within low"));
    try testing.expect(tip(h, "C").eql(c));
    at = try dragCard(h, .{ .row = 1 }, .{ .row = 0 }, 0);
    try release(h, at);
    try expectRows(h, &.{ "A", "B", "C" });
}

test "list: filter, scope and sort" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Alpha", .labels = &.{"ui"}, .priority = .low });
    _ = try h.app.store.create(.{ .title = "Beta", .priority = .critical });
    const gamma = try h.app.store.create(.{ .title = "Gamma" });
    try h.app.store.setState(gamma.slice(), .closed, null);
    try h.draw();
    try testing.expectEqual(@as(usize, 2), h.app.state.list.rows.len);

    try h.press('/', .{});
    try h.typeText("label:ui");
    try testing.expectEqual(@as(usize, 1), h.app.state.list.rows.len);
    try h.press(K.escape, .{});
    try testing.expectEqual(@as(usize, 2), h.app.state.list.rows.len);
    try h.press(K.escape, .{});

    try h.click(.{ .scope = .all });
    try testing.expectEqual(@as(usize, 3), h.app.state.list.rows.len);

    try h.click(.{ .sort = .priority });
    const first = h.app.state.list.rows[0].issue;
    try testing.expectEqualStrings("Beta", h.snap().issues[first].title);
    try h.click(.{ .sort = .priority });
    try testing.expect(h.app.state.query.reverse);

    // The sort menu: a letter jumps to the key, choosing the current one flips.
    try h.press('s', .{});
    try h.press('t', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(filter.SortKey.title, h.app.state.query.key);
    try testing.expect(h.app.state.modal == null);
    try h.click(.{ .command = .sort });
    try h.click(.{ .modal = .{ .choice = @backingInt(filter.SortKey.priority) } });
    try testing.expectEqual(filter.SortKey.priority, h.app.state.query.key);
    try testing.expect(!h.app.state.query.reverse);
}

test "milestones: M picks one to filter by; y syncs or says why not" {
    const h = try Harness.create();
    defer h.destroy();
    const repo = issuez.Repo(GitSim).init(&h.sim);
    const cat = issuez.Catalog(GitSim).fromRepo(repo);
    const v1 = try cat.create(h.arena_state.allocator(), .{ .name = "v1.0" }, .{});
    _ = try h.app.store.create(.{ .title = "In it" });
    const in_it = h.app.store.snap.issues[0].id;
    try h.app.store.edit(in_it, .{ .milestone = .linked(v1.id) });
    _ = try h.app.store.create(.{ .title = "Not in it" });
    try h.draw();
    try testing.expectEqual(@as(usize, 2), h.app.state.list.rows.len);

    try h.press('M', .{});
    const menu = h.app.state.modal.?.menu;
    try testing.expectEqual(@as(usize, 2), menu.options.len);
    try testing.expect(std.mem.startsWith(u8, menu.options[0].label, "v1.0  0/1 done"));
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("m:=v1.0", h.app.state.search.text());
    try testing.expectEqual(@as(usize, 1), h.app.state.list.rows.len);

    // "No milestone" filters by none.
    try h.press('M', .{});
    try h.press(K.down, .{});
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("m:", h.app.state.search.text());
    try testing.expectEqual(@as(usize, 1), h.app.state.list.rows.len);

    // A name with a blank goes in whole, not by its first word, and only
    // that one: not "2026 Q4 hotfix", which has it too.
    const q3 = try h.app.store.createMilestone(.{ .name = "2026 Q3" });
    const q4 = try h.app.store.createMilestone(.{ .name = "2026 Q4" });
    const hotfix = try h.app.store.createMilestone(.{ .name = "2026 Q4 hotfix" });
    // A quote in it: escaped.
    const quoted = try h.app.store.createMilestone(.{ .name = "Say \"hi\" \\o/" });
    _ = try h.app.store.create(.{ .title = "Third", .milestone_id = q3.slice() });
    _ = try h.app.store.create(.{ .title = "Fourth", .milestone_id = q4.slice() });
    _ = try h.app.store.create(.{ .title = "Hotfix", .milestone_id = hotfix.slice() });
    _ = try h.app.store.create(.{ .title = "Greeting", .milestone_id = quoted.slice() });
    try h.draw();
    const pick = struct {
        fn pick(hh: *Harness, label: []const u8) !void {
            try hh.press('M', .{});
            for (hh.app.state.modal.?.menu.options) |o| {
                if (std.mem.startsWith(u8, o.label, label)) break;
                try hh.press(K.down, .{});
            }
            try hh.press(K.enter, .{});
        }
    }.pick;
    try pick(h, "2026 Q4  ");
    try testing.expectEqualStrings("m:=\"2026 Q4\"", h.app.state.search.text());
    try testing.expectEqual(@as(usize, 1), h.app.state.list.rows.len);
    try testing.expect(h.shows("Fourth"));
    try pick(h, "Say");
    try testing.expectEqualStrings("m:=\"Say \\\"hi\\\" \\\\o/\"", h.app.state.search.text());
    try testing.expectEqual(@as(usize, 1), h.app.state.list.rows.len);
    try testing.expect(h.shows("Greeting"));

    try h.press('y', .{});
    try testing.expect(std.mem.startsWith(u8, h.app.state.status(), "no remote: add one"));
}

test "tree mode shows sub-issues under their parent" {
    const h = try Harness.create();
    defer h.destroy();
    const p = try h.app.store.create(.{ .title = "Parent" });
    _ = try h.app.store.create(.{ .title = "Child", .parent = p.slice() });
    _ = try h.app.store.create(.{ .title = "Other" });
    try h.press('t', .{});
    const rows = h.app.state.list.rows;
    try testing.expectEqual(@as(usize, 3), rows.len);
    for (rows, 0..) |r, n| {
        if (std.mem.eql(u8, h.snap().issues[r.issue].title, "Child")) {
            try testing.expectEqual(@as(u8, 1), r.depth);
            try testing.expectEqualStrings("Parent", h.snap().issues[rows[n - 1].issue].title);
        }
    }
    // Filtering keeps the parent as context.
    try h.press('/', .{});
    try h.typeText("Child");
    try testing.expectEqual(@as(usize, 2), h.app.state.list.rows.len);
    try testing.expect(h.app.state.list.rows[0].context);
}

test "dialogs keep their values, also across a reload" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(
        .{ .title = "Labelled", .labels = &.{ "backend", "security" } },
    );
    const parent = try h.app.store.create(.{ .title = "Parent" });
    h.app.state.openIssue(id.slice());
    try h.draw();

    // The prompt starts with the issue's value.
    try h.press('l', .{});
    try testing.expectEqualStrings("backend, security", h.app.state.modal.?.prompt.input.text());
    try h.press(K.escape, .{});

    // A menu outlives a reload, as when the terminal gets the focus back:
    // the custom state among the options is the snapshot's.
    try h.app.store.setState(id.slice(), core.State.parse("on-hold"), null);
    try h.press('s', .{});
    h.app.refresh();
    try h.draw();
    const options = h.app.state.modal.?.menu.options;
    try testing.expectEqualStrings("on-hold", options[options.len - 1].label);
    try testing.expect(h.shows("on-hold"));
    try h.press('o', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("now open", h.app.state.status());

    // The status names the parent, read before the write's reload.
    try h.press(K.escape, .{});
    try h.press('n', .{});
    try h.typeText("Child");
    try h.click(.{ .modal = .{ .field = 6 } });
    try h.typeText(shortId(parent.slice()));
    try h.press('s', .{ .ctrl = true });
    var buf: [64]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf, "of #{s}", .{shortId(parent.slice())});
    try testing.expect(std.mem.endsWith(u8, h.app.state.status(), want));
}

test "sort by ID" {
    const h = try Harness.create();
    defer h.destroy();
    for ([_][]const u8{ "One", "Two", "Three", "Four" }) |t| {
        _ = try h.app.store.create(.{ .title = t });
    }
    try h.click(.{ .sort = .id });
    try testing.expectEqual(filter.SortKey.id, h.app.state.query.key);
    const rows = h.app.state.list.rows;
    try testing.expectEqual(@as(usize, 4), rows.len);
    for (rows[0 .. rows.len - 1], rows[1..]) |a, b| {
        try testing.expect(
            std.mem.order(u8, h.snap().issues[a.issue].id, h.snap().issues[b.issue].id) == .lt,
        );
    }
}

test "saving what the issue already has writes nothing" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Same", .body = "Text" });
    h.app.state.openIssue(id.slice());
    try h.draw();
    const tip = h.snap().issues[h.snap().find(id.slice()).?].tip;

    try h.press('t', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("unchanged", h.app.state.status());
    try h.press('p', .{}); // the menu starts on the current "(none)"
    try h.press(K.enter, .{});
    try h.press('e', .{});
    try h.press('s', .{ .ctrl = true });
    try h.press('d', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqual(tip, h.snap().issues[h.snap().find(id.slice()).?].tip);

    // A real change still writes.
    try h.press('p', .{});
    try h.press('h', .{});
    try h.press(K.enter, .{});
    try testing.expectEqualStrings(
        "high",
        h.snap().issues[h.snap().find(id.slice()).?].field("Priority").?,
    );
}

test "the wheel scrolls the editor away from the cursor" {
    const h = try Harness.create();
    defer h.destroy();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..200) |n| try body.print(testing.allocator, "line {d}\n", .{n});
    const id = try h.app.store.create(.{ .title = "Long", .body = body.items });
    h.app.state.openIssue(id.slice());
    try h.draw();
    try h.press('e', .{});
    const input = &h.app.state.modal.?.editor.input;
    const bottom = input.scroll;
    try testing.expect(bottom > 0);
    const wheel: vaxis.Mouse = .{
        .col = Harness.cols / 2,
        .row = Harness.rows / 2,
        .button = .wheel_up,
        .mods = .{},
        .type = .press,
    };
    try h.input(.{ .mouse = wheel });
    try h.input(.{ .mouse = wheel });
    try testing.expectEqual(bottom - 6, input.scroll);
    // Typing brings the cursor back into view.
    try h.typeText("x");
    try testing.expectEqual(bottom, input.scroll);
}

test "ctrl+c asks again when text would be lost" {
    const h = try Harness.create();
    defer h.destroy();
    const ctrl_c: State.Input = .{ .key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } } };
    try h.press('n', .{});
    try h.typeText("Half-written");
    try testing.expect(try h.app.handle(ctrl_c, h.now_ms));
    try testing.expect(h.app.state.modal != null);
    try testing.expect(!try h.app.handle(ctrl_c, h.now_ms));

    // Nothing typed: quits at once.
    h.app.state.closeModal();
    try testing.expect(!try h.app.handle(ctrl_c, h.now_ms));
}

/// Of the runners that only sync.
fn noMerge(_: *anyopaque, _: ?[]const u8, _: *const @import("merge_job.zig").Ask) anyerror!void {
    unreachable;
}

/// Stands in for flow: notes what it was given, the test answers.
const FakeEditor = struct {
    name: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    starts: u32 = 0,
    cancels: u32 = 0,
    refuse: bool = false,

    fn runner(f: *FakeEditor) App(GitSim).EditorRunner {
        return .{ .context = f, .start = start, .cancel = cancel };
    }

    fn start(context: *anyopaque, name: []const u8, text: []const u8) anyerror!void {
        const f: *FakeEditor = @ptrCast(@alignCast(context));
        if (f.refuse) return error.FileNotFound;
        f.starts += 1;
        f.name.clearRetainingCapacity();
        try f.name.appendSlice(testing.allocator, name);
        f.text.clearRetainingCapacity();
        try f.text.appendSlice(testing.allocator, text);
    }

    fn cancel(context: *anyopaque) void {
        const f: *FakeEditor = @ptrCast(@alignCast(context));
        f.cancels += 1;
    }

    fn deinit(f: *FakeEditor) void {
        f.name.deinit(testing.allocator);
        f.text.deinit(testing.allocator);
    }
};

fn descriptionOf(h: *Harness, id: store_mod.Id) []const u8 {
    return h.snap().issues[h.snap().find(id.slice()).?].description;
}

fn waitingEditor(h: *Harness) bool {
    const m = h.app.state.modal orelse return false;
    return m == .editor and m.editor.waiting;
}

test "in the user's editor: the dialog waits, and what was saved is written" {
    const h = try Harness.create();
    defer h.destroy();
    var fake: FakeEditor = .{};
    defer fake.deinit();
    h.app.editor_runner = fake.runner();
    const id = try h.app.store.create(.{ .title = "Elsewhere", .body = "Text" });
    h.app.state.openIssue(id.slice());
    try h.draw();
    try h.press('e', .{});
    try testing.expect(waitingEditor(h));
    try testing.expectEqualStrings("Text", fake.text.items);
    const name = try std.fmt.allocPrint(
        testing.allocator,
        "ISSUE_DESCRIPTION-{s}.md",
        .{shortId(id.slice())},
    );
    defer testing.allocator.free(name);
    try testing.expectEqualStrings(name, fake.name.items);
    try testing.expect(h.shows("Waiting for your editor"));
    // Typing does nothing meanwhile, nor does saving.
    try h.typeText("x");
    try h.press('s', .{ .ctrl = true });
    try testing.expect(waitingEditor(h));
    try testing.expectEqualStrings("Text", h.app.state.modal.?.editor.input.text());

    h.app.editorDone(.{ .saved = "Text, edited" });
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("saved", h.app.state.status());
    try testing.expectEqualStrings("Text, edited", descriptionOf(h, id));

    // Saved as it was: nothing written.
    try h.press('e', .{});
    h.app.editorDone(.{ .saved = "Text, edited" });
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("unchanged", h.app.state.status());

    // A comment, the same way.
    try h.press('c', .{});
    try testing.expect(waitingEditor(h));
    try testing.expectEqualStrings("", fake.text.items);
    h.app.editorDone(.{ .saved = "A comment" });
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("commented", h.app.state.status());
    try testing.expectEqual(@as(u32, 0), fake.cancels);
}

test "in the user's editor: closed without saving, or esc, cancels" {
    const h = try Harness.create();
    defer h.destroy();
    var fake: FakeEditor = .{};
    defer fake.deinit();
    h.app.editor_runner = fake.runner();
    const id = try h.app.store.create(.{ .title = "Elsewhere", .body = "Text" });
    h.app.state.openIssue(id.slice());
    try h.draw();
    try h.press('e', .{});
    h.app.editorDone(.cancelled);
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("cancelled", h.app.state.status());
    try testing.expectEqualStrings("Text", descriptionOf(h, id));

    try h.press('e', .{});
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqual(@as(u32, 1), fake.cancels);
    // A result after that is for no dialog.
    h.app.editorDone(.{ .saved = "Late" });
    try testing.expectEqualStrings("Text", descriptionOf(h, id));

    // The dialog's cancel button, too.
    try h.press('e', .{});
    try h.draw();
    try h.click(.{ .modal = .cancel });
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqual(@as(u32, 2), fake.cancels);
}

test "in the user's editor: ctrl+o sends it there, from the issue or the dialog" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Elsewhere", .body = "Text" });
    h.app.state.openIssue(id.slice());
    try h.draw();
    const st = &h.app.state;

    // No editor integration: said, and the dialog edits it.
    try h.press('e', .{});
    try h.press('o', .{ .ctrl = true });
    try testing.expect(st.modal != null and !waitingEditor(h));
    try testing.expect(std.mem.startsWith(u8, st.status(), "no editor integration here"));
    st.closeModal();
    try h.press('o', .{ .ctrl = true });
    try testing.expect(st.modal.?.editor.purpose == .description);
    try testing.expect(std.mem.startsWith(u8, st.status(), "no editor integration here"));
    st.closeModal();

    var fake: FakeEditor = .{};
    defer fake.deinit();
    h.app.editor_runner = fake.runner();
    // From the issue: straight there.
    try h.press('o', .{ .ctrl = true });
    try testing.expect(waitingEditor(h));
    try testing.expectEqualStrings("Text", fake.text.items);
    h.app.editorDone(.cancelled);
    try testing.expect(st.modal == null);

    // From the dialog, with what was typed; cancelled there, back here.
    fake.refuse = true;
    try h.press('e', .{});
    fake.refuse = false;
    try h.typeText(" typed");
    try h.press('o', .{ .ctrl = true });
    try testing.expect(waitingEditor(h));
    try testing.expectEqualStrings("Text typed", fake.text.items);
    h.app.editorDone(.cancelled);
    try testing.expect(st.modal != null and !waitingEditor(h));
    try testing.expectEqualStrings("Text typed", st.modal.?.editor.input.text());
    try testing.expectEqualStrings("not saved in your editor: edit it here", st.status());
    // esc while it waits: back here too.
    try h.press('o', .{ .ctrl = true });
    try h.press(K.escape, .{});
    try testing.expect(st.modal != null and !waitingEditor(h));
    try testing.expectEqual(@as(u32, 1), fake.cancels);
    // Saved there: written.
    try h.press('o', .{ .ctrl = true });
    h.app.editorDone(.{ .saved = "Text, from flow" });
    try testing.expect(st.modal == null);
    try testing.expectEqualStrings("Text, from flow", descriptionOf(h, id));
}

test "in the user's editor: when it can't, the text is edited here" {
    const h = try Harness.create();
    defer h.destroy();
    var fake: FakeEditor = .{};
    defer fake.deinit();
    h.app.editor_runner = fake.runner();
    const id = try h.app.store.create(.{ .title = "Elsewhere", .body = "Text" });
    h.app.state.openIssue(id.slice());
    try h.draw();

    // It fails after opening.
    try h.press('e', .{});
    h.app.editorDone(.{ .failed = "flow: no such server" });
    try testing.expect(h.app.state.modal != null and !waitingEditor(h));
    try testing.expectEqualStrings("flow: no such server: edit it here", h.app.state.status());
    try testing.expectEqualStrings("Text", h.app.state.modal.?.editor.input.text());
    h.app.state.closeModal();

    // It can't start.
    fake.refuse = true;
    try h.press('e', .{});
    try testing.expect(h.app.state.modal != null and !waitingEditor(h));
    try testing.expect(std.mem.endsWith(u8, h.app.state.status(), "edit it here"));
    try h.typeText(" here");
    try h.press('s', .{ .ctrl = true });
    try testing.expectEqualStrings("Text here", descriptionOf(h, id));
    fake.refuse = false;

    // Someone else wrote meanwhile: what was saved is kept, here, to save
    // again.
    try h.press('e', .{});
    try h.app.store.edit(id.slice(), .{ .description = "Theirs" });
    h.app.editorDone(.{ .saved = "Mine" });
    try testing.expect(h.app.state.modal != null and !waitingEditor(h));
    try testing.expect(std.mem.endsWith(
        u8,
        h.app.state.status(),
        "changed meanwhile: save again to replace it with yours",
    ));
    try testing.expectEqualStrings("Theirs", descriptionOf(h, id));
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("Mine", descriptionOf(h, id));
}

fn setConfig(h: *Harness, key: []const u8, value: []const u8) !void {
    try h.sim.config.append(h.arena_state.allocator(), .{ .key = key, .value = value });
    try h.app.store.reload();
    try h.draw();
}

test "sort by state: open first, in workflow order" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Review", .workflow = "review" });
    _ = try h.app.store.create(.{ .title = "Ready", .workflow = "ready" });
    _ = try h.app.store.create(.{ .title = "Default" });
    try h.click(.{ .sort = .state });
    const rows = h.app.state.list.rows;
    const want = [_][]const u8{ "Default", "Ready", "Review" };
    for (want, rows) |t, r| try testing.expectEqualStrings(t, h.snap().issues[r.issue].title);
}

fn expectTitles(h: *Harness, issues: []const u32, want: []const []const u8) !void {
    try testing.expectEqual(want.len, issues.len);
    for (want, issues) |t, i| try testing.expectEqualStrings(t, h.snap().issues[i].title);
}

fn expectRows(h: *Harness, want: []const []const u8) !void {
    var issues: [16]u32 = undefined;
    for (h.app.state.list.rows, 0..) |r, n| issues[n] = r.issue;
    try expectTitles(h, issues[0..h.app.state.list.rows.len], want);
}

test "sort then by a second key: by day, each key in its own order" {
    const h = try Harness.create();
    defer h.destroy();
    // 2023-11-13, then 2023-11-14 at 21:13 and 22:13 UTC.
    h.world.clock.now = 1_700_000_000 - 86_400;
    _ = try h.app.store.create(.{ .title = "Old low", .priority = .low });
    _ = try h.app.store.create(.{ .title = "Old high", .priority = .high });
    h.world.clock.now = 1_700_000_000 - 3600;
    _ = try h.app.store.create(.{ .title = "New low", .priority = .low });
    h.world.clock.now = 1_700_000_000;
    _ = try h.app.store.create(.{ .title = "New none" });
    _ = try h.app.store.create(.{ .title = "New high", .priority = .high });
    try h.draw();
    const q = &h.app.state.query;
    try expectRows(h, &.{ "New high", "New none", "New low", "Old high", "Old low" });

    q.then = .priority;
    try h.draw();
    try expectRows(h, &.{ "New high", "New low", "New none", "Old high", "Old low" });
    q.then_reverse = true;
    try h.draw();
    try expectRows(h, &.{ "New none", "New low", "New high", "Old low", "Old high" });
    q.then_reverse = false;
    q.reverse = true;
    try h.draw();
    try expectRows(h, &.{ "Old high", "Old low", "New high", "New low", "New none" });
    q.reverse = false;

    // Two hours ahead of UTC, 22:13 is the next day, and 21:13 the day
    // the old ones are on.
    h.app.state.utc_offset_s = 2 * 3600;
    try h.draw();
    try expectRows(h, &.{ "New high", "New none", "Old high", "New low", "Old low" });
    const rows = h.app.state.list.rows;
    const cq = h.app.state.currentQuery();
    try testing.expect(filter.sameGroup(h.snap().source(), cq, rows[0].issue, rows[1].issue));
    try testing.expect(!filter.sameGroup(h.snap().source(), cq, rows[1].issue, rows[2].issue));
    try testing.expect(filter.sameGroup(h.snap().source(), cq, rows[2].issue, rows[4].issue));
    h.app.state.utc_offset_s = 0;

    // A key without equal issues leaves nothing to `then`.
    q.key = .title;
    try h.draw();
    try expectRows(h, &.{ "New high", "New low", "New none", "Old high", "Old low" });

    // The board's columns and done work, sorted the same.
    const done = h.byTitle("Old low").?;
    try h.app.store.setState(h.snap().issues[done].id, .closed, null);
    h.app.state.bd_query = .{
        .key = .priority,
        .then = .title,
        .then_reverse = true,
        .scope = .all,
    };
    try h.press('2', .{});
    const cols = h.app.state.board.columns;
    const open = for (cols) |c| {
        if (c.cards.len > 0) break c;
    } else return error.NoCards;
    try expectTitles(h, open.cards, &.{ "Old high", "New high", "New low", "New none" });
    try expectTitles(h, cols[cols.len - 1].cards, &.{"Old low"});
}

test "then by: the menu, b and B, the bar and shift-clicked column titles" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Beta", .priority = .low });
    _ = try h.app.store.create(.{ .title = "Alpha", .priority = .low });
    _ = try h.app.store.create(.{ .title = "Gamma", .priority = .high });
    try h.click(.{ .sort = .priority });
    const q = &h.app.state.query;
    try testing.expect(h.shows("then  … "));

    // b: the menu; a letter jumps, as in the sort menu.
    try h.press('b', .{});
    try h.press('t', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(filter.SortKey.title, q.then.?);
    try expectRows(h, &.{ "Gamma", "Alpha", "Beta" });
    try testing.expect(h.shows("then  title ▾  ↓ "));
    try h.press('B', .{});
    try expectRows(h, &.{ "Gamma", "Beta", "Alpha" });
    try h.click(.then_reverse);
    try testing.expect(!q.then_reverse);

    // From the sort menu; choosing the key in use flips it.
    try h.press('s', .{});
    const keys = std.enums.values(filter.SortKey).len;
    try h.click(.{ .modal = .{ .choice = keys } });
    try testing.expectEqualStrings("Then by", h.app.state.modal.?.menu.title);
    try h.click(.{ .modal = .{ .choice = @backingInt(filter.SortKey.title) } });
    try testing.expect(q.then_reverse);
    try testing.expect(h.app.state.modal == null);

    // None: the ties alone; B says how to get one.
    try h.click(.{ .command = .then_sort });
    try h.click(.{ .modal = .{ .choice = keys } });
    try testing.expect(q.then == null and !q.then_reverse);
    try h.press('B', .{});
    try testing.expect(h.shows("b picks the key"));

    // Shift on a column title: then by it; the key stays.
    try h.clickWith(.{ .sort = .id }, .{ .shift = true });
    try testing.expectEqual(filter.SortKey.priority, q.key);
    try testing.expectEqual(filter.SortKey.id, q.then.?);
    try h.clickWith(.{ .sort = .id }, .{ .shift = true });
    try testing.expect(q.then_reverse);
    try h.click(.{ .sort = .title });
    try testing.expectEqual(filter.SortKey.title, q.key);
    try testing.expectEqual(filter.SortKey.id, q.then.?);
}

test "then by: a group's name above it, in the list and on the board" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Beta", .priority = .high });
    _ = try h.app.store.create(.{ .title = "Alpha", .priority = .high });
    _ = try h.app.store.create(.{ .title = "Gamma", .priority = .low });
    const s = &h.app.state;
    s.query.key = .priority;
    try h.draw();
    try testing.expect(!h.shows("── high ──"));

    s.query.then = .title;
    try h.draw();
    try expectRows(h, &.{ "Alpha", "Beta", "Gamma" });
    try testing.expect(h.shows("── high ──"));
    try testing.expect(h.shows("── low ──"));
    // A line of its own, not a row: rows go on by row.
    const y = struct {
        fn of(hh: *Harness, needle: []const u8) usize {
            for (0..Harness.rows) |row| {
                var line: [512]u8 = undefined;
                var len: usize = 0;
                for (0..Harness.cols) |x| {
                    const g = hh.screen.readCell(@intCast(x), @intCast(row)).?.char.grapheme;
                    if (len + g.len > line.len) break;
                    @memcpy(line[len..][0..g.len], g);
                    len += g.len;
                }
                if (std.mem.find(u8, line[0..len], needle) != null) return row;
            }
            unreachable;
        }
    }.of;
    try testing.expectEqual(y(h, "── high ──") + 1, y(h, "Alpha"));
    try testing.expectEqual(y(h, "Alpha") + 1, y(h, "Beta"));
    try testing.expectEqual(y(h, "Beta") + 2, y(h, "Gamma"));
    try h.click(.{ .row = 2 });
    try testing.expectEqualStrings("Gamma", h.snap().issues[s.list.selectedIssue().?].title);
    // In the tree, or by a key without ties: none.
    s.query.tree = true;
    try h.draw();
    try testing.expect(!h.shows("── high ──"));
    s.query.tree = false;
    s.query.key = .title;
    try h.draw();
    try testing.expect(!h.shows("── "));

    try h.press('2', .{});
    h.app.state.bd_query.key = .priority;
    try h.draw();
    try testing.expect(!h.shows("── high ──"));
    h.app.state.bd_query.then = .title;
    try h.draw();
    try testing.expect(h.shows("── high ──"));
    try testing.expect(h.shows("── low ──"));
}

test "then by: with a divider over every row, the selection stays in view" {
    const h = try Harness.create();
    defer h.destroy();
    var buf: [16]u8 = undefined;
    for (1..29) |d| {
        const id = try h.app.store.create(.{
            .title = try std.fmt.bufPrint(&buf, "Due {d:0>2}", .{d}),
        });
        const due = date(try std.fmt.bufPrint(&buf, "2026-12-{d:0>2}", .{d}));
        try h.app.store.edit(id.slice(), .{ .due_date = due });
    }
    h.app.state.query.key = .due;
    h.app.state.query.then = .title;
    try h.draw();
    try testing.expect(h.shows("── due 2026-12-01 ──"));
    try h.press('G', .{});
    const selected = h.app.state.list.selectedIssue().?;
    try testing.expectEqualStrings("Due 28", h.snap().issues[selected].title);
    try testing.expect(h.shows("Due 28"));
    try testing.expect(h.shows("── due 2026-12-28 ──"));
    try testing.expect(!h.shows("Due 01"));
    // Frames that don't follow the selection keep it in view.
    try h.draw();
    try h.draw();
    try testing.expect(h.shows("Due 28"));
    try h.press('g', .{});
    try testing.expect(h.shows("Due 01"));
    // The wheel reaches the last row, and no further.
    h.app.state.list.scrollBy(1000);
    try h.draw();
    try testing.expect(h.shows("Due 28") and !h.shows("Due 01"));
    try testing.expect(h.app.state.list.scroll < 28);
}

test "board: a column for a state that isn't configured takes no cards" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Stale", .workflow = "review" });
    const card = try h.app.store.create(.{ .title = "Done" });
    try h.app.store.setState(card.slice(), .closed, null);
    try setConfig(h, "issue.workflowStates", "backlog, ready");
    try h.press('2', .{});
    try h.click(.{ .scope = .all });
    const cols = h.app.state.board.columns;
    try testing.expectEqualStrings("review", cols[cols.len - 2].name);
    try testing.expect(!cols[cols.len - 2].target);

    // The done card, moved left onto "review": refused, still closed.
    try h.click(.{ .card = .{ .column = @intCast(cols.len - 1), .index = 0 } });
    try h.press('<', .{});
    try testing.expect(h.snap().isDone(h.snap().find(card.slice()).?));
    try testing.expect(std.mem.startsWith(u8, h.app.state.status(), "'review' isn't"));
}

test "board: done stays reachable with more columns than fit" {
    const h = try Harness.create();
    defer h.destroy();
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(testing.allocator);
    for (0..80) |n| try names.print(testing.allocator, "{s}s{d}", .{ if (n == 0) "" else ",", n });
    try setConfig(h, "issue.workflowStates", names.items);
    try h.press('2', .{});
    const cols = h.app.state.board.columns;
    try testing.expect(cols.len <= 64);
    try testing.expect(cols[cols.len - 1].done);
    for (0..100) |_| try h.press(K.right, .{});
    try testing.expectEqual(@as(u16, @intCast(cols.len - 1)), h.app.state.board.column);
}

test "list: filtering keeps the selection in view" {
    const h = try Harness.create();
    defer h.destroy();
    for (0..80) |n| {
        var buf: [16]u8 = undefined;
        _ = try h.app.store.create(.{ .title = try std.fmt.bufPrint(&buf, "Issue {d}", .{n}) });
    }
    try h.draw();
    try h.press('G', .{});
    try h.press('/', .{});
    try h.typeText("Issue");
    const l = &h.app.state.list;
    try testing.expect(l.scroll > 0);
    try testing.expect(l.selected >= l.scroll and l.selected < l.scroll + l.visible);
}

test "changes made elsewhere show, and say so" {
    const h = try Harness.create();
    defer h.destroy();
    const arena = h.arena_state.allocator();
    const other = issuez.Repo(GitSim).init(&h.sim);
    const mine = try h.app.store.create(.{ .title = "Mine" });
    h.app.state.select(mine);
    try h.draw();

    // Nothing moved: no reload, no message.
    const generation = h.app.store.generation;
    h.app.changedElsewhere(false);
    try testing.expectEqual(generation, h.app.store.generation);
    try testing.expectEqualStrings("", h.app.state.status());

    const theirs = try other.create(arena, .{ .title = "Written by another process" }, .{});
    h.app.changedElsewhere(false);
    try h.draw();
    try testing.expect(h.shows("Written by another process"));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        try std.fmt.bufPrint(&buf, "#{s} changed elsewhere", .{shortId(theirs.id)}),
        h.app.state.status(),
    );
    // The selection stays.
    const selected = h.app.state.list.selectedIssue().?;
    try testing.expectEqualStrings(mine.slice(), h.app.store.snap.issues[selected].id);

    const ref = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{mine.slice()});
    _ = try other.edit(arena, ref, .{ .title = "Mine, renamed elsewhere" }, .{});
    _ = try other.create(arena, .{ .title = "Another" }, .{});
    h.app.changedElsewhere(false);
    try h.draw();
    try testing.expect(h.shows("Mine, renamed elsewhere"));
    try testing.expectEqualStrings("2 issues changed elsewhere", h.app.state.status());

    // An error stays on the status line.
    h.app.state.fail("something failed", .{});
    _ = try other.create(arena, .{ .title = "Third" }, .{});
    h.app.changedElsewhere(false);
    try h.draw();
    try testing.expect(h.shows("Third"));
    try testing.expectEqualStrings("something failed", h.app.state.status());
}

test "detail: the focus stays on its item when a reload adds items" {
    const h = try Harness.create();
    defer h.destroy();
    const p = try h.app.store.create(.{ .title = "Parent" });
    _ = try h.app.store.create(.{ .title = "First", .parent = p.slice() });
    h.app.state.openIssue(p.slice());
    try h.draw();
    try h.press('G', .{});
    const d = &h.app.state.detail;
    try testing.expect(d.items.items[d.focus] == .comment);

    _ = try h.app.store.create(.{ .title = "Second", .parent = p.slice() });
    h.app.refresh();
    try h.draw();
    try testing.expect(d.items.items[d.focus] == .comment);
}

fn paste(h: *Harness, keys: []const vaxis.Key) !void {
    try h.input(.paste_start);
    for (keys) |k| try h.input(.{ .key = k });
    try h.input(.paste_end);
}

fn char(c: *const [1]u8) vaxis.Key {
    return .{ .codepoint = c[0], .text = c };
}

test "a paste outside a text box runs no commands" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Keep open" });
    try h.draw();
    // h.input fails the test if a key quits.
    try paste(h, &.{ char("x"), char("n"), char("f"), char("q") });
    try testing.expect(!h.snap().isDone(h.snap().find(id.slice()).?));
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqual(filter.Scope.open, h.app.state.query.scope);
}

test "a paste into the form's description keeps its tabs and newlines" {
    const h = try Harness.create();
    defer h.destroy();
    try h.press('n', .{});
    try h.typeText("Pasted");
    try h.press(K.tab, .{});
    try paste(h, &.{
        char("a"), .{ .codepoint = K.tab },
        char("b"), .{ .codepoint = 'j', .mods = .{ .ctrl = true } },
        char("c"), .{ .codepoint = K.enter },
        char("d"),
    });
    const form = &h.app.state.modal.?.form;
    try testing.expectEqual(@as(u8, 1), form.focus);
    try testing.expectEqualStrings("a\tb\nc\nd", form.description.text());
    try testing.expectEqual(@as(u8, 0), form.priority);
}

test "a long status is cut at a character, with an ellipsis" {
    const h = try Harness.create();
    defer h.destroy();
    const long: []const u8 = @ptrCast(&@as([600][2]u8, @splat("é".*)));
    h.app.state.fail("no issue '{s}'", .{long});
    const st = h.app.state.status();
    try testing.expect(std.unicode.utf8ValidateSlice(st));
    try testing.expect(std.mem.endsWith(u8, st, "…"));
    try testing.expect(std.mem.startsWith(u8, st, "no issue 'éé"));
}

test "a description changed meanwhile isn't overwritten without asking" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Shared", .body = "Text" });
    h.app.state.openIssue(id.slice());
    try h.draw();
    try h.press('e', .{});
    try h.typeText(" mine");
    // Someone else, then a reload.
    try h.app.store.edit(id.slice(), .{ .description = "Theirs" });
    try h.press('s', .{ .ctrl = true });
    const desc = struct {
        fn of(hh: *Harness, i: store_mod.Id) []const u8 {
            return hh.snap().issues[hh.snap().find(i.slice()).?].description;
        }
    }.of;
    try testing.expect(h.app.state.modal != null);
    try testing.expectEqualStrings("Theirs", desc(h, id));
    try testing.expect(
        std.mem.endsWith(
            u8,
            h.app.state.status(),
            "changed meanwhile: save again to replace it with yours",
        ),
    );
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("Text mine", desc(h, id));
}

test "a field changed elsewhere while its dialog is open isn't overwritten without asking" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Shared", .labels = &.{"bug"} });
    h.app.state.openIssue(id.slice());
    try h.draw();
    try h.press('l', .{});
    try h.typeText(", ui");
    // Another process adds one, and the TUI follows.
    const ref = try std.fmt.allocPrint(
        h.arena_state.allocator(),
        "{s}{s}",
        .{ issuez.engine.issue_ref_prefix, id.slice() },
    );
    const other = issuez.Repo(GitSim).init(&h.sim);
    _ = try other.edit(h.arena_state.allocator(), ref, .{ .add_labels = &.{"urgent"} }, .{});
    h.app.changedElsewhere(false);
    try h.draw();
    const labels = struct {
        fn of(hh: *Harness, i: store_mod.Id) []const []const u8 {
            return hh.snap().issues[hh.snap().find(i.slice()).?].labels;
        }
    }.of;
    try testing.expectEqual(@as(usize, 2), labels(h, id).len);

    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal != null);
    try testing.expectEqual(@as(usize, 2), labels(h, id).len);
    try testing.expect(
        std.mem.endsWith(
            u8,
            h.app.state.status(),
            "changed meanwhile: save again to replace it with yours",
        ),
    );
    // Told, saving again is meant.
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    const now = labels(h, id);
    try testing.expectEqual(@as(usize, 2), now.len);
    for (now) |l| try testing.expect(std.mem.eql(u8, l, "bug") or std.mem.eql(u8, l, "ui"));
}

test "a menu answer that was the issue's when it opened still writes once it changed" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Shared" });
    h.app.state.openIssue(id.slice());
    try h.draw();
    try h.press('p', .{}); // on the current "(none)"
    try h.app.store.edit(id.slice(), .{ .priority = .{ .set = .high } });
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal != null);
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqual(
        @as(?[]const u8, null),
        h.snap().issues[h.snap().find(id.slice()).?].field("Priority"),
    );
}

test "a failed reload after a create doesn't keep the form for a second one" {
    const h = try Harness.create();
    defer h.destroy();
    try h.press('n', .{});
    try h.typeText("Once");
    try h.sim.configAdd("issue.doneStates", "open");
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.app.state.modal == null);
    try testing.expect(
        std.mem.startsWith(u8, h.app.state.status(), "git config issue.doneStates is invalid"),
    );
    try h.sim.configUnsetValue("issue.doneStates", "open");
    try h.app.store.reload();
    try testing.expectEqual(@as(usize, 1), h.snap().issues.len);
}

test "a terminal too small shows nothing and keys act on nothing" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Keep open" });
    try h.draw();
    var small = h.win();
    small.width = 10;
    small.height = 4;
    try h.app.draw(small, 0);
    try testing.expectEqual(@as(usize, 0), h.app.state.list.rows.len);
    try testing.expect(try h.app.handle(.{ .key = .{ .codepoint = 'x' } }, h.now_ms));
    try testing.expect(!h.snap().isDone(0));
    try testing.expect(!try h.app.handle(.{ .key = .{ .codepoint = 'q', .text = "q" } }, h.now_ms));
}

test "an ID prefix picks the issue that isn't deleted" {
    const h = try Harness.create();
    defer h.destroy();
    // 17 issues: two share a first character.
    var ids: [17]store_mod.Id = undefined;
    for (&ids) |*id| id.* = try h.app.store.create(.{ .title = "x" });
    const pair: [2]usize = outer: for (ids, 0..) |a, n| {
        for (ids[n + 1 ..], n + 1..) |b, m| if (a.buf[0] == b.buf[0]) break :outer .{ n, m };
    } else unreachable;
    const prefix = ids[pair[0]].buf[0..1];
    // Leave one issue with that first character not deleted.
    const repo = issuez.Repo(GitSim).init(&h.sim);
    for (ids, 0..) |id, n| {
        if (n == pair[0] or id.buf[0] != prefix[0]) continue;
        const ref = try std.fmt.allocPrint(
            h.arena_state.allocator(),
            "{s}{s}",
            .{ issuez.engine.issue_ref_prefix, id.slice() },
        );
        _ = try repo.setDeleted(h.arena_state.allocator(), ref, .{}, .{});
    }
    try h.app.store.reload();
    const got = h.snap().resolve(prefix);
    try testing.expect(got == .one);
    try testing.expectEqualStrings(ids[pair[0]].slice(), h.snap().issues[got.one].id);
}

test "detail: the milestone menu links by ID, inherits and clears" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    // Two milestones named alike (as two clones merged bring them): the
    // completed one isn't offered.
    const old = try st.createMilestone(.{ .name = "v1" });
    try st.editMilestone(old.slice(), .{ .status = .completed });
    const cat = issuez.Catalog(GitSim).fromRepo(issuez.Repo(GitSim).init(&h.sim));
    const v1: store_mod.Id = .of((try cat.create(h.arena_state.allocator(), .{
        .name = "v1",
        .due = .parse("2026-12-01"),
        .allow_taken_name = true,
    }, .{})).id);
    try st.reload();
    const parent = try st.create(.{ .title = "Parent", .milestone_id = v1.slice() });
    _ = try st.create(.{ .title = "Child", .parent = parent.slice() });
    try h.draw();
    const child = h.byTitle("Child").?;
    try testing.expectEqualStrings(v1.slice(), h.snap().proj.milestone[child].?);

    h.app.state.openIssue(h.snap().issues[child].id);
    try h.draw();
    try h.press('m', .{});
    const menu = h.app.state.modal.?.menu;
    try testing.expectEqual(@as(usize, 4), menu.options.len); // v1, none, inherit, other
    try testing.expect(menu.options[2].current);
    // (none): no milestone, and no longer inherited.
    try h.click(.{ .modal = .{ .choice = 1 } });
    try testing.expect(h.snap().proj.milestone[h.byTitle("Child").?] == null);
    try h.press('m', .{});
    try testing.expect(h.app.state.modal.?.menu.options[1].current);
    try h.click(.{ .modal = .{ .choice = 2 } });
    try testing.expectEqualStrings(v1.slice(), h.snap().proj.milestone[h.byTitle("Child").?].?);
    try h.press('m', .{});
    try h.click(.{ .modal = .{ .choice = 0 } });
    const c = h.snap().issues[h.byTitle("Child").?];
    try testing.expectEqualStrings(v1.slice(), c.milestone_id.?);
    try testing.expectEqualStrings("v1", c.field("Milestone").?);
}

test "store: milestones created and edited" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const id = try st.createMilestone(
        .{ .name = "v2", .due = .parse("2027-01-15"), .description = "Next." },
    );
    try testing.expectEqual(@as(usize, 1), h.snap().milestones.len);
    try st.editMilestone(id.slice(), .{ .name = "v2.0", .due = .clear });
    const m = h.snap().milestones[h.snap().findMilestone(id.slice()).?];
    try testing.expectEqualStrings("v2.0", m.name);
    try testing.expect(m.due == null);
    try testing.expectEqualStrings("Next.", m.description);
    // Completing needs the work done.
    const i = try st.create(.{ .title = "Work", .milestone_id = id.slice() });
    try testing.expectError(
        error.OpenWorkInMilestone,
        st.editMilestone(id.slice(), .{ .status = .completed }),
    );
    try st.setState(i.slice(), .closed, null);
    try st.editMilestone(id.slice(), .{ .status = .completed });
    // And then takes no new work.
    const j = try st.create(.{ .title = "Late" });
    try testing.expectError(
        error.MilestoneCompleted,
        st.setMilestoneLink(j.slice(), .{ .id = id.slice() }, null),
    );
}

test "milestones view: create, sort, filter, complete" {
    const h = try Harness.create();
    defer h.destroy();
    try h.press('3', .{});
    try testing.expectEqual(ui.View.milestones, h.app.state.view);
    try testing.expect(h.shows("No milestones yet."));

    // n, a name, Enter.
    try h.press('n', .{});
    try h.typeText("v1.0");
    try h.press(K.tab, .{});
    try h.typeText("2026-12-01");
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqual(@as(usize, 1), h.snap().milestones.len);
    try h.press('n', .{});
    try h.typeText("Alpha");
    try h.press(K.enter, .{});
    const v1 = h.snap().milestones[h.snap().findMilestone(h.snap().milestones[0].id).?];
    _ = v1;
    // Due first, none last: v1.0, then Alpha, then "(no milestone)".
    var rows = h.app.state.milestones.rows;
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("v1.0", h.snap().milestones[rows[0]].name);
    try testing.expect(h.shows("(no milestone)"));
    // By name.
    try h.click(.{ .ms_sort = .name });
    rows = h.app.state.milestones.rows;
    try testing.expectEqualStrings("Alpha", h.snap().milestones[rows[0]].name);

    // Work in v1.0, half done.
    const id = h.snap().milestones[rows[1]].id;
    const a = try h.app.store.create(.{ .title = "One", .milestone_id = id });
    _ = try h.app.store.create(.{ .title = "Two", .milestone_id = id });
    try h.app.store.setState(a.slice(), .closed, null);
    try h.draw();
    try testing.expect(h.shows("50%"));
    try h.press('/', .{});
    try h.typeText("is:empty");
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(usize, 1), h.app.state.milestones.rows.len);
    try h.press(K.escape, .{});

    // Completing with open work says so, and shows it.
    const vi = for (h.app.state.milestones.rows, 0..) |n, r| {
        if (n < h.snap().milestones.len and std.mem.eql(
            u8,
            h.snap().milestones[n].name,
            "v1.0",
        )) break r;
    } else unreachable;
    try h.click(.{ .ms_row = @intCast(vi) });
    try h.press('c', .{});
    try testing.expect(h.app.state.modal.? == .confirm);
    try testing.expect(h.shows("1 of its 2 issues are still open"));
    try h.press(K.enter, .{}); // Show open issues
    try testing.expectEqual(ui.View.milestone, h.app.state.view);
    try testing.expect(h.shows("Two"));
    try testing.expect(!h.shows("One"));
    // Close it there, then complete.
    try h.press('x', .{});
    try h.press('c', .{});
    try testing.expect(h.shows("All 2 issues are done."));
    try h.press(K.enter, .{});
    try testing.expectEqual(
        issuez.format.fields.MilestoneStatus.completed,
        h.snap().milestones[h.snap().findMilestone(id).?].status,
    );
    // Back to the list of milestones; completed ones are in their scope.
    try h.press(K.escape, .{});
    try testing.expectEqual(ui.View.milestones, h.app.state.view);
    try testing.expect(!h.shows("v1.0"));
    try h.click(.{ .ms_scope = .completed });
    try testing.expect(h.shows("v1.0"));
    try testing.expect(h.shows("done"));
}

test "milestones view: rename, due date, retire, reopen" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.createMilestone(.{ .name = "Draft" });
    try h.press('3', .{});
    try h.press('r', .{});
    try h.press('u', .{ .ctrl = true });
    try h.typeText("Release");
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("Release", h.snap().milestones[0].name);
    try h.press('d', .{});
    try h.typeText("+2w");
    try testing.expect(h.shows("→ 2023-11-28"));
    try h.press(K.enter, .{});
    try testing.expect(
        h.snap().milestones[0].due.?.eql(D.parse("2023-11-28").?),
    );
    try h.press('R', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(
        issuez.format.fields.MilestoneStatus.retired,
        h.snap().milestones[0].status,
    );
    try h.click(.{ .ms_scope = .all });
    try h.press('g', .{});
    try h.press('o', .{});
    try testing.expectEqual(
        issuez.format.fields.MilestoneStatus.open,
        h.snap().milestones[0].status,
    );
    // Edited in the form: one commit for both.
    try h.press('e', .{});
    try h.press(K.tab, .{});
    try h.press('u', .{ .ctrl = true });
    try h.press(K.tab, .{});
    try h.typeText("For the release.");
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.snap().milestones[0].due == null);
    try testing.expectEqualStrings("For the release.", h.snap().milestones[0].description);
}

test "milestones view: a name another milestone has is refused, and says so" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.createMilestone(.{ .name = "v1" });
    _ = try h.app.store.createMilestone(.{ .name = "v2" });
    try h.press('3', .{});
    try h.press('n', .{});
    try h.typeText("v1");
    try h.press(K.enter, .{});
    try h.draw();
    try testing.expect(h.shows("has that name already"));
    try testing.expectEqual(@as(usize, 2), h.snap().milestones.len);
}

test "milestones view: b and B make a milestone wait for another and stop" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const alpha = try st.createMilestone(.{ .name = "Alpha" });
    const look = try st.createMilestone(.{ .name = "Look" });
    try h.press('3', .{});
    // By name: Alpha first, selected.
    try h.press('b', .{});
    const menu = h.app.state.modal.?.menu;
    try testing.expectEqual(@as(usize, 1), menu.options.len);
    try testing.expectEqualStrings(look.slice(), menu.options[0].value);
    try h.press(K.enter, .{});
    const m = h.snap().milestones[h.snap().findMilestone(alpha.slice()).?];
    try testing.expect(m.blocked);
    try testing.expectEqualStrings(look.slice(), m.blocked_by[0]);
    try testing.expect(h.shows("⧗ waits"));
    // Look can't wait for Alpha in turn: no option.
    try h.press('j', .{});
    try h.press('b', .{});
    try testing.expect(h.app.state.modal == null);
    try h.press('k', .{});
    try h.press('B', .{});
    try h.press(K.enter, .{});
    const after = h.snap().milestones[h.snap().findMilestone(alpha.slice()).?];
    try testing.expectEqual(@as(usize, 0), after.blocked_by.len);
}

test "milestone view: create in it, quick add, move with ] and the menu" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2026-12-01") });
    const v2 = try st.createMilestone(.{ .name = "v2", .due = .parse("2027-01-01") });
    try h.press('3', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.milestone, h.app.state.view);
    try testing.expect(h.shows("No issues in this milestone yet"));

    // The form puts it in the milestone.
    try h.press('n', .{});
    try h.typeText("In v1");
    try h.press('s', .{ .ctrl = true });
    const in_v1 = h.snap().issues[h.byTitle("In v1").?];
    try testing.expectEqualStrings(v1.slice(), in_v1.milestone_id.?);
    // Quick add: two titles, then Esc.
    try h.press('N', .{});
    try h.typeText("Quick one");
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal != null);
    try h.typeText("Quick two");
    try h.press(K.enter, .{});
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqual(@as(usize, 3), h.app.state.milestone.panes[0].rows.len);
    try testing.expectEqualStrings(v1.slice(), h.snap().proj.milestone[h.byTitle("Quick two").?].?);

    // ] to the next milestone.
    h.app.state.milestone.panes[0].selected_id = .of(h.snap().issues[h.byTitle("Quick one").?].id);
    try h.draw();
    try h.press(']', .{});
    try testing.expectEqualStrings(v2.slice(), h.snap().proj.milestone[h.byTitle("Quick one").?].?);
    try testing.expect(h.shows("moved #"));
    // [ from the first open milestone: to none.
    try h.press('[', .{});
    try testing.expect(h.shows("to no milestone"));
    try testing.expectEqual(@as(usize, 1), h.app.state.milestone.panes[0].rows.len);
    // Mark what is left, and one of v2's through the second pane, and
    // move them with the menu, in one write.
    try h.press(K.space, .{});
    try testing.expect(h.shows("1 marked"));
    try h.press('v', .{});
    try h.press('p', .{});
    try h.click(.{ .modal = .{ .choice = 2 } }); // (no milestone)
    try testing.expectEqual(@as(u16, 1), h.app.state.milestone.pane);
    try h.press(K.space, .{});
    try testing.expectEqual(@as(usize, 2), h.app.state.milestone.marks.items.len);
    try h.press('m', .{});
    const picker = h.app.state.modal.?.picker;
    try testing.expectEqualStrings("v1", picker.items[0].label);
    try testing.expectEqualStrings("due 2026-12-01", picker.items[0].detail);
    // Typing narrows it down; Enter picks.
    try h.typeText("v2");
    try testing.expect(h.shows("1 of 3"));
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(usize, 0), h.app.state.milestone.marks.items.len);
    try testing.expect(h.shows("moved 2 issues to v2"));
    var in_v2: u32 = 0;
    for (h.snap().proj.milestone) |m| {
        if (m) |x| if (std.mem.eql(u8, x, v2.slice())) {
            in_v2 += 1;
        };
    }
    try testing.expectEqual(@as(u32, 3), in_v2);
}

test "milestone view: inherited sub-issues, split pane and dragging" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1" });
    const parent = try st.create(.{ .title = "Parent", .milestone_id = v1.slice() });
    _ = try st.create(.{ .title = "Child", .parent = parent.slice() });
    _ = try st.create(.{ .title = "Loose" });
    try h.draw();
    h.app.state.openMilestone(.{ .id = v1 });
    try h.draw();
    try testing.expect(h.shows("↳ inherited"));

    // Moving the child alone asks first.
    h.app.state.milestone.panes[0].selected_id = .of(h.snap().issues[h.byTitle("Child").?].id);
    try h.draw();
    try h.press('m', .{});
    try h.click(.{ .modal = .{ .choice = 1 } }); // (no milestone)
    try testing.expect(h.app.state.modal.? == .confirm);
    try h.press('w', .{}); // With the parents
    try testing.expect(h.snap().proj.milestone[h.byTitle("Parent").?] == null);
    try testing.expect(h.snap().proj.milestone[h.byTitle("Child").?] == null);
    try testing.expect(h.shows("with 1 sub-issues that inherit"));

    // Split: v1 left, the backlog right; drag Loose over to v1.
    try h.press('v', .{});
    try testing.expect(h.app.state.milestone.split);
    try testing.expect(h.shows("(no milestone) · "));
    const row = for (h.app.state.hits.items.items) |x| {
        if (x.target == .mrow and x.target.mrow.column == 1 and
            std.mem.eql(
                u8,
                h.snap().issues[
                    h.app.state.milestone.panes[1].rows[x.target.mrow.index].issue
                ].title,
                "Loose",
            )) break x;
    } else unreachable;
    const pane = for (h.app.state.hits.items.items) |x| {
        if (x.target == .mpane and x.target.mpane == 0) break x;
    } else unreachable;
    const press: vaxis.Mouse = .{
        .col = @intCast(row.x + 12),
        .row = @intCast(row.y),
        .button = .left,
        .mods = .{},
        .type = .press,
    };
    try h.input(.{ .mouse = press });
    var drag = press;
    drag.type = .drag;
    drag.col = @intCast(pane.x + 4);
    drag.row = @intCast(pane.y + 3);
    try h.input(.{ .mouse = drag });
    var up = drag;
    up.type = .release;
    try h.input(.{ .mouse = up });
    try testing.expectEqualStrings(v1.slice(), h.snap().proj.milestone[h.byTitle("Loose").?].?);
    // Opening an issue and coming back lands here.
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.detail, h.app.state.view);
    try h.press(K.escape, .{});
    try testing.expectEqual(ui.View.milestone, h.app.state.view);
    try h.press(K.escape, .{});
    try testing.expectEqual(ui.View.list, h.app.state.view);
}

test "milestones view: lateness fits, the selection outlasts a filter, re-sorting follows it" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    // Harness time: 2023-11-14.
    _ = try st.createMilestone(.{ .name = "Late one", .due = .parse("2023-11-02") });
    _ = try st.createMilestone(.{ .name = "Soon one", .due = .parse("2023-11-15") });
    try h.press('3', .{});
    try testing.expect(h.shows("2023-11-02 12d late"));
    try testing.expect(h.shows("2023-11-15 tomorrow"));

    // Filtered out and back: the selection is still on it.
    const v = &h.app.state.milestones;
    try h.press('j', .{});
    try h.press('/', .{});
    try h.typeText("late");
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(usize, 1), v.rows.len);
    try h.press(K.escape, .{});
    try testing.expectEqualStrings(
        "Soon one",
        h.snap().milestones[v.selectedMilestone(h.snap()).?].name,
    );
    // A term it doesn't know says so.
    try h.press('/', .{});
    try h.typeText("is:late");
    try testing.expect(h.shows("filter: unknown is:late"));
    try h.press(K.escape, .{});
    try h.press(K.escape, .{});

    // More than fit; the last one selected, then first after re-sorting.
    const a = h.arena_state.allocator();
    for (0..40) |n| _ = try st.createMilestone(
        .{ .name = try std.fmt.allocPrint(a, "M{d:0>2}", .{n}) },
    );
    try h.draw();
    try h.click(.{ .ms_sort = .name });
    try h.press('G', .{});
    try h.press('k', .{});
    try testing.expectEqualStrings(
        "Soon one",
        h.snap().milestones[v.selectedMilestone(h.snap()).?].name,
    );
    try testing.expect(v.scroll > 0);
    try h.press('S', .{});
    try testing.expectEqual(@as(u32, 0), v.selected);
    try testing.expectEqual(@as(u32, 0), v.scroll);
    try h.press('G', .{});
    try h.press('k', .{});
    try h.click(.sort_reverse);
    try testing.expect(v.selected >= v.scroll and v.selected < v.scroll + v.visible);
    try h.press('G', .{});
    try h.press('k', .{});
    try h.click(.{ .ms_sort = .name });
    try testing.expect(v.selected >= v.scroll and v.selected < v.scroll + v.visible);
}

test "milestones view: the no-milestone row shows whenever it is selectable" {
    const h = try Harness.create();
    defer h.destroy();
    try h.press('3', .{});
    var small = try vaxis.Screen.init(
        testing.allocator,
        .{ .rows = 8, .cols = 60, .x_pixel = 0, .y_pixel = 0 },
    );
    defer small.deinit(testing.allocator);
    const w: ui.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 60,
        .height = 8,
        .screen = &small,
    };
    try h.app.draw(w, @divFloor(h.now_ms, 1000));
    const row = for (h.app.state.hits.items.items) |x| {
        if (x.target == .ms_row) break x;
    } else return error.NoRow;
    try testing.expectEqual(@as(u32, 0), row.target.ms_row);
}

test "milestone view: pane button, header follows focus, marks, completed milestones" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2026-12-01") });
    const v2 = try st.createMilestone(.{ .name = "v2", .due = .parse("2027-01-01") });
    const old = try st.createMilestone(.{ .name = "Shipped" });
    try st.editMilestone(old.slice(), .{ .status = .completed });
    _ = try st.create(.{ .title = "A1", .milestone_id = v1.slice() });
    _ = try st.create(.{ .title = "B1", .milestone_id = v2.slice() });
    _ = try st.create(.{ .title = "Loose" });
    try h.draw();
    h.app.state.openMilestone(.{ .id = v1 });
    try h.draw();
    const mv = &h.app.state.milestone;

    // p, then esc: still one pane.
    try h.press('p', .{});
    try h.press(K.escape, .{});
    try testing.expect(!mv.split);
    // Split; the button on the right pane's title picks it.
    try h.press('v', .{});
    try h.click(.{ .command = .pick_pane });
    const options = h.app.state.modal.?.menu.options;
    const pick = struct {
        fn at(opts: []const modal.Menu.Option, label: []const u8) u16 {
            for (opts, 0..) |o, n| if (std.mem.eql(u8, o.label, label)) return @intCast(n);
            unreachable;
        }
    }.at;
    try testing.expect(options[pick(options, "Shipped")].disabled);
    try h.click(.{ .modal = .{ .choice = pick(options, "Shipped") } });
    try testing.expect(h.shows("reopen it first"));
    try h.click(.{ .modal = .{ .choice = pick(options, "v2") } });
    try testing.expect(mv.other.eql(.{ .id = v2 }));
    try testing.expectEqual(@as(u16, 1), mv.pane);
    // The header is the focused pane's: completing is v2's.
    try h.click(.{ .command = .ms_complete });
    try testing.expect(h.shows("Complete v2?"));
    try h.press(K.escape, .{});

    // A mark on the right, the focus on the left: v1 isn't where it is.
    try h.press(K.space, .{});
    try h.press(K.tab, .{});
    try h.press('m', .{});
    for (h.app.state.modal.?.picker.items) |it| {
        try testing.expectEqual(std.mem.eql(u8, it.label, "v2"), it.current);
    }
    try h.press(K.escape, .{});
    // In one pane the mark is hidden: m is for the selected issue.
    try h.press('v', .{});
    try testing.expect(h.shows("0 marked, 1 hidden"));
    try h.press('m', .{});
    const a1 = h.snap().issues[h.byTitle("A1").?].id;
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(h.arena_state.allocator(), "Move #{s} to", .{shortId(a1)}),
        h.app.state.modal.?.picker.title,
    );
    try h.press(K.escape, .{});
    // Adding issues keeps the marks.
    try h.press('+', .{});
    try h.typeText("loose");
    try h.press(K.enter, .{});
    try testing.expectEqualStrings(v1.slice(), h.snap().proj.milestone[h.byTitle("Loose").?].?);
    try testing.expectEqual(@as(usize, 1), mv.marks.items.len);

    // Nothing moves into a completed milestone.
    try h.press('v', .{});
    mv.other = .{ .id = old };
    mv.pane = 0;
    try h.draw();
    try h.press('>', .{});
    try testing.expect(h.shows("Shipped is completed: reopen it"));
    try testing.expectEqualStrings(v1.slice(), h.snap().proj.milestone[h.byTitle("A1").?].?);
}

test "milestone view: context rows aren't in it, and say so" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2026-12-01") });
    const v2 = try st.createMilestone(.{ .name = "v2", .due = .parse("2027-01-01") });
    const grand = try st.create(.{ .title = "Grand", .milestone_id = v2.slice() });
    const parent = try st.create(.{ .title = "Parent", .parent = grand.slice() });
    _ = try st.create(.{ .title = "Child", .parent = parent.slice(), .milestone_id = v1.slice() });
    try h.draw();
    h.app.state.openMilestone(.{ .id = v1 });
    try h.draw();
    const pane = &h.app.state.milestone.panes[0];
    try testing.expectEqual(@as(usize, 3), pane.rows.len);
    // Parent inherits v2, not v1.
    try testing.expect(!h.shows("↳ inherited"));
    pane.selected_id = .of(parent.slice());
    try h.draw();
    try h.press(']', .{});
    try testing.expect(h.shows("isn't in v1"));
    try testing.expectEqualStrings(v2.slice(), h.snap().proj.milestone[h.byTitle("Parent").?].?);
    try h.press(K.space, .{});
    try testing.expectEqual(@as(usize, 0), h.app.state.milestone.marks.items.len);
    try h.press('m', .{});
    try testing.expect(h.app.state.modal == null);
}

test "milestone view: why it is empty; open-only for one opening" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .description = "First\tline\r\nSecond" });
    const old = try st.createMilestone(.{ .name = "Shipped" });
    try st.editMilestone(old.slice(), .{ .status = .completed });
    const v3 = try st.createMilestone(.{ .name = "v3" });
    for ([_][]const u8{ "One", "Two" }) |t| {
        const id = try st.create(.{ .title = t, .milestone_id = v1.slice() });
        try st.setState(id.slice(), .closed, null);
    }
    _ = try st.create(.{ .title = "Open work", .milestone_id = v3.slice() });
    try h.draw();
    h.app.state.openMilestone(.{ .id = v1 });
    try h.draw();
    try testing.expect(h.shows("None of the 2 issues here match"));
    try testing.expect(h.shows("2/2 done"));
    try testing.expect(!h.shows("yet"));
    // The description's first line, with no control characters.
    try testing.expect(h.shows(" First line "));
    try testing.expect(!h.shows("Second"));
    h.app.state.openMilestone(.{ .id = old });
    try h.draw();
    try testing.expect(h.shows("No issues in this milestone: it is completed."));

    // "Show open issues" shows them, this once.
    try h.press(K.escape, .{});
    h.app.state.mv_query.scope = .all;
    try h.press('3', .{});
    const v = &h.app.state.milestones;
    while (!std.mem.eql(
        u8,
        h.snap().milestones[v.selectedMilestone(h.snap()).?].name,
        "v3",
    )) try h.press(
        'j',
        .{},
    );
    try h.press('c', .{});
    try h.press(K.enter, .{}); // Show open issues
    try testing.expectEqual(ui.View.milestone, h.app.state.view);
    try testing.expectEqual(filter.Scope.open, h.app.state.mv_query.scope);
    try h.press(K.escape, .{});
    try testing.expectEqual(filter.Scope.all, h.app.state.mv_query.scope);
}

test "moving issues: the ones gone, and every sub-issue that follows" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1" });
    const parent = try st.create(.{ .title = "Parent", .milestone_id = v1.slice() });
    const child = try st.create(.{ .title = "Child", .parent = parent.slice() });
    _ = try st.create(.{ .title = "Grandchild", .parent = child.slice() });
    try h.draw();
    const gone: store_mod.Id = .of("ffffffff-ffff-4fff-bfff-ffffffffffff");
    h.app.moveIssues(&.{ parent, gone }, .none, &.{});
    try h.draw();
    try testing.expect(h.shows("moved #"));
    try testing.expect(h.shows("with 2 sub-issues that inherit; 1 issue is gone meanwhile"));
    // The child moves itself: only the grandchild follows.
    h.app.moveIssues(&.{ parent, child }, .{ .id = v1.slice() }, &.{});
    try h.draw();
    try testing.expect(h.shows("moved 2 issues to v1, with 1 sub-issues that inherit"));
    h.app.moveIssues(&.{gone}, .none, &.{});
    try h.draw();
    try testing.expect(h.shows("1 issue is gone meanwhile: nothing to move"));
}

test "milestone view: moving marked issues unmarks them from the modal's IDs" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1" });
    const v2 = try st.createMilestone(.{ .name = "v2" });
    const a = try st.create(.{ .title = "A", .milestone_id = v1.slice() });
    const b = try st.create(.{ .title = "B", .milestone_id = v1.slice() });
    try h.draw();
    try h.app.state.milestone.marks.append(h.app.state.gpa, a);
    try h.app.state.milestone.marks.append(h.app.state.gpa, b);
    // The IDs past the modal arena's oldest node: closing it frees them.
    const ma = h.app.state.modalArena();
    _ = try ma.alloc(u8, 1 << 16);
    _ = try ma.alloc(u8, 1 << 16);
    const ids = try ma.dupe(store_mod.Id, &.{ a, b });
    h.app.moveIssues(ids, .{ .id = v2.slice() }, ids);
    try testing.expectEqual(@as(usize, 0), h.app.state.milestone.marks.items.len);
    try testing.expectEqualStrings(v2.slice(), h.snap().proj.milestone[h.byTitle("A").?].?);
}

test "timeline: bars, groups, blockers, zoom" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    // Harness time: 2023-11-14, a Tuesday.
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
    const design = try st.create(.{ .title = "Design", .milestone_id = v1.slice() });
    try h.setDates(design.slice(), "2023-11-13", "2023-11-17");
    const build = try st.create(.{ .title = "Build", .milestone_id = v1.slice() });
    try st.edit(
        build.slice(),
        .{
            .start_date = date("2023-11-16"),
            .due_date = date("2023-12-05"),
            .add_blocked_by = &.{design.slice()},
        },
    );
    const docs = try st.create(.{ .title = "Docs", .milestone_id = v1.slice() });
    try st.edit(
        docs.slice(),
        .{ .due_date = date("2023-11-28"), .estimate_minutes = .{ .set = 16 * 60 } },
    );
    _ = try st.create(.{ .title = "Someday", .milestone_id = v1.slice() });
    const loose = try st.create(.{ .title = "Loose" });
    try st.edit(loose.slice(), .{ .due_date = date("2023-11-20") });
    try h.press('4', .{});
    try testing.expectEqual(ui.View.timeline, h.app.state.view);
    const t = &h.app.state.timeline;
    try testing.expect(h.shows("◆ v1"));
    try testing.expect(h.shows("1 without dates"));
    try testing.expect(h.shows("work ends after the due date"));
    try testing.expect(h.shows("Nov 2023"));
    // Design's bar starts on its start date: chart at column 36, rows
    // below the bar, the timeline's two and the header.
    const design_row = for (t.rows, 0..) |r, n| {
        if (r.kind == .issue and std.mem.eql(u8, h.snap().issues[r.issue].title, "Design")) break n;
    } else unreachable;
    const y: u16 = @intCast(4 + design_row - t.scroll);
    const x0: u16 = @intCast(36 + t.x(D.parse("2023-11-13").?.toDays()));
    try testing.expectEqualStrings("█", h.screen.readCell(x0, y).?.char.grapheme);
    try testing.expectEqualStrings("█", h.screen.readCell(x0 + 4, y).?.char.grapheme);
    try testing.expect(!std.mem.eql(u8, "█", h.screen.readCell(x0 + 5, y).?.char.grapheme));

    // Build: blocked by Design, which it starts before.
    try h.press('j', .{});
    try h.press('j', .{});
    try testing.expectEqualStrings("Build", h.snap().issues[t.selectedIssue().?].title);
    try testing.expect(h.shows("starts before #"));
    try testing.expect(h.shows("ends after its milestone is due"));
    try testing.expectEqualStrings("◀", h.screen.readCell(35, y).?.char.grapheme);

    // Zoom in keeps Build's start in place, more or less.
    const before = t.x(D.parse("2023-11-16").?.toDays());
    try h.press('z', .{});
    try testing.expectEqual(timeline_view.Zoom.day, t.zoom);
    try testing.expect(@abs(t.x(D.parse("2023-11-16").?.toDays()) - before) <= 3);
    try h.press('Z', .{});
    try h.press('Z', .{});
    try testing.expectEqual(timeline_view.Zoom.month, t.zoom);
    try h.click(.{ .tl_zoom = .week });
    try testing.expectEqual(timeline_view.Zoom.week, t.zoom);
    const origin = t.origin;
    try h.press(K.right, .{});
    try testing.expectEqual(origin + 7, t.origin);
    try h.press('.', .{});

    // Folding the group, unfolding what has no dates.
    const n = t.rows.len;
    try h.press('g', .{});
    try h.press(K.space, .{});
    try testing.expectEqual(n - 4, t.rows.len);
    try h.press(K.space, .{});
    const unscheduled = for (t.rows, 0..) |r, i| {
        if (r.kind == .unscheduled) break i;
    } else unreachable;
    try h.click(.{ .tl_row = @intCast(unscheduled) });
    try h.press(K.space, .{});
    try testing.expect(h.shows("Someday"));
    // Enter on a group: the milestone's issues.
    try h.press('g', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.milestone, h.app.state.view);
    // T there: back to the timeline at the milestone.
    try h.press('T', .{});
    try testing.expectEqual(ui.View.timeline, h.app.state.view);
    try testing.expectEqual(timeline_view.Row.Kind.group, t.rows[t.selected].kind);
}

test "timeline edit mode: staged, applied all at once, guarded when leaving" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
    const design = try st.create(.{ .title = "Design", .milestone_id = v1.slice() });
    try h.setDates(design.slice(), "2023-11-13", "2023-11-17");
    const build = try st.create(.{ .title = "Build", .milestone_id = v1.slice() });
    try h.setDates(build.slice(), "2023-11-20", "2023-11-24");
    const dates = struct {
        fn of(hh: *Harness, title: []const u8) [2]?D {
            const issue = hh.snap().issues[hh.byTitle(title).?];
            return .{ issue.start_date, issue.due_date };
        }
    }.of;
    try h.press('4', .{});
    const t = &h.app.state.timeline;
    try h.press('j', .{}); // Design
    try testing.expectEqualStrings("Design", h.snap().issues[t.selectedIssue().?].title);

    try h.press('E', .{});
    try testing.expect(t.editing);
    try testing.expect(h.shows("EDIT MODE"));
    try testing.expect(h.shows("no changes yet"));
    // A day later, then the due date one more: staged, not written.
    try h.press(K.right, .{});
    try h.press('>', .{});
    try testing.expect(h.shows("1 change not applied"));
    try testing.expect(dates(h, "Design")[0].?.eql(D.parse("2023-11-13").?));
    try testing.expect(
        timeline_view.datesOf(
            &h.app.state,
            h.byTitle("Design").?,
        ).due.?.eql(D.parse("2023-11-19").?),
    );
    // Undo and redo.
    try h.press('u', .{});
    try h.press('u', .{});
    try testing.expect(h.shows("no changes yet"));
    try h.press('U', .{});
    try h.press('U', .{});
    try testing.expect(h.shows("1 change not applied"));

    // Leaving asks; Esc keeps editing.
    try h.press('2', .{});
    try testing.expectEqual(ui.View.timeline, h.app.state.view);
    try testing.expect(h.app.state.modal.? == .confirm);
    try testing.expect(h.shows("not applied yet"));
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(t.editing);
    // So does quitting: ctrl+c twice.
    try h.press('c', .{ .ctrl = true });
    try testing.expect(h.shows("ctrl+c again quits without them"));
    try h.press('j', .{});
    try h.press('k', .{});

    // Drag Build two days later by its body.
    try h.press('j', .{});
    try testing.expectEqualStrings("Build", h.snap().issues[t.selectedIssue().?].title);
    const row_y = for (h.app.state.hits.items.items) |x| {
        if (x.target == .tl_row and x.target.tl_row == t.selected) break x.y;
    } else unreachable;
    const bx: u16 = @intCast(@as(i32, t.chart_x) + t.x(D.parse("2023-11-22").?.toDays()));
    const press: vaxis.Mouse = .{
        .col = @intCast(bx),
        .row = @intCast(row_y),
        .button = .left,
        .mods = .{},
        .type = .press,
    };
    try h.input(.{ .mouse = press });
    var drag = press;
    drag.type = .drag;
    drag.col = @intCast(@as(i32, t.chart_x) + t.x(D.parse("2023-11-24").?.toDays()));
    try h.input(.{ .mouse = drag });
    try testing.expect(
        timeline_view.datesOf(
            &h.app.state,
            h.byTitle("Build").?,
        ).start.?.eql(D.parse("2023-11-22").?),
    );
    var up = drag;
    up.type = .release;
    try h.input(.{ .mouse = up });
    try testing.expect(h.shows("2 changes not applied"));
    try testing.expect(dates(h, "Build")[0].?.eql(D.parse("2023-11-20").?));

    // Build waits for Design, linked in the draft.
    try h.press('b', .{});
    try h.press('k', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("now waits for"));
    // The milestone's due date a week on.
    try h.press('g', .{});
    try h.press('L', .{});
    try testing.expect(h.shows("3 changes not applied"));

    // Apply: a summary, then one write.
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.app.state.modal.? == .confirm);
    try testing.expect(h.shows("Apply 3 changes?"));
    try testing.expect(h.shows("All of it is written at once"));
    try h.press(K.enter, .{});
    try testing.expect(!t.editing);
    try testing.expect(dates(h, "Design")[1].?.eql(D.parse("2023-11-19").?));
    try testing.expect(dates(h, "Design")[0].?.eql(D.parse("2023-11-14").?));
    try testing.expect(dates(h, "Build")[0].?.eql(D.parse("2023-11-22").?));
    try testing.expect(dates(h, "Build")[1].?.eql(D.parse("2023-11-26").?));
    try testing.expectEqual(@as(usize, 1), h.snap().issues[h.byTitle("Build").?].blocked_by.len);
    try testing.expect(h.snap().milestones[0].due.?.eql(D.parse("2023-12-07").?));
    try testing.expect(h.shows("applied 3 changes"));

    // Changed elsewhere meanwhile: marked, applying refuses until chosen.
    try h.press('E', .{});
    h.app.state.timeline.selected_key = .{ .issue = .{ .id = .of(design.slice()) } };
    try h.draw();
    try h.press(K.right, .{});
    try st.edit(design.slice(), .{ .title = "Design, renamed" });
    try h.draw();
    try testing.expect(h.shows("! 1 changed elsewhere"));
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("r keeps your change"));
    try h.press('r', .{});
    try h.press('s', .{ .ctrl = true });
    try h.press(K.enter, .{});
    try testing.expect(dates(h, "Design, renamed")[0].?.eql(D.parse("2023-11-15").?));

    // Discarding writes nothing.
    try h.press('E', .{});
    try h.press(K.right, .{});
    try h.press(K.escape, .{});
    try testing.expect(h.shows("Discard timeline changes?"));
    try h.press('d', .{});
    try testing.expect(!t.editing);
    try testing.expect(dates(h, "Design, renamed")[0].?.eql(D.parse("2023-11-15").?));

    // Leaving with Apply writes, then goes.
    try h.press('E', .{});
    try h.press(K.right, .{});
    try h.press('1', .{});
    try h.press('a', .{});
    try testing.expectEqual(ui.View.list, h.app.state.view);
    try testing.expect(dates(h, "Design, renamed")[0].?.eql(D.parse("2023-11-16").?));
}

test "every view draws at any size, small or large" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(
        .{
            .name = "A milestone with a rather long name",
            .due = .parse("2023-11-30"),
            .description = "Line one.\nLine two.",
        },
    );
    const p = try st.create(
        .{
            .title = "A parent issue whose title goes on and on and on",
            .milestone_id = v1.slice(),
        },
    );
    const c = try st.create(.{ .title = "Child", .parent = p.slice() });
    try st.edit(
        c.slice(),
        .{
            .start_date = date("2023-10-01"),
            .due_date = date("2024-03-01"),
            .estimate_minutes = .{ .set = 600 },
        },
    );
    const d = try st.create(.{ .title = "Due only", .milestone_id = v1.slice() });
    try st.edit(d.slice(), .{ .due_date = date("2023-11-20"), .add_blocked_by = &.{c.slice()} });
    _ = try st.create(.{ .title = "Loose" });

    var big = try vaxis.Screen.init(
        testing.allocator,
        .{ .rows = 70, .cols = 260, .x_pixel = 0, .y_pixel = 0 },
    );
    defer big.deinit(testing.allocator);
    const sizes = [_][2]u16{
        .{ 20, 6 },
        .{ 24, 8 },
        .{ 40, 12 },
        .{ 60, 16 },
        .{ 80, 24 },
        .{ 100, 30 },
        .{ 260, 70 },
    };
    const views = [_]u8{ '1', '2', '3', '4' };
    for (views) |v| {
        try h.press(v, .{});
        for (sizes) |sz| {
            const w: ui.Window = .{
                .x_off = 0,
                .y_off = 0,
                .parent_x_off = 0,
                .parent_y_off = 0,
                .width = sz[0],
                .height = sz[1],
                .screen = &big,
            };
            try h.app.draw(w, @divFloor(h.now_ms, 1000));
            // Scrolled far away and zoomed, and with each modal kind.
            if (v == '4') {
                for (0..3) |_| try h.app.draw(w, @divFloor(h.now_ms, 1000));
                h.app.state.timeline.scrollDays(10_000);
                try h.app.draw(w, @divFloor(h.now_ms, 1000));
                h.app.state.timeline.scrollDays(-20_000);
                try h.app.draw(w, @divFloor(h.now_ms, 1000));
                h.app.state.timeline.center_on = h.app.state.today.toDays();
            }
        }
    }
    // The milestone view, split, and the timeline in edit mode.
    try h.press('3', .{});
    try h.press(K.enter, .{});
    try h.press('v', .{});
    for (sizes) |sz| {
        const w: ui.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = sz[0],
            .height = sz[1],
            .screen = &big,
        };
        try h.app.draw(w, @divFloor(h.now_ms, 1000));
    }
    try h.press('4', .{});
    try h.press('E', .{});
    try h.press('j', .{});
    try h.press(K.right, .{});
    for ([_]u8{ 'z', 'z', 'Z', 'Z', 'Z' }) |z| {
        try h.press(z, .{});
        for (sizes) |sz| {
            const w: ui.Window = .{
                .x_off = 0,
                .y_off = 0,
                .parent_x_off = 0,
                .parent_y_off = 0,
                .width = sz[0],
                .height = sz[1],
                .screen = &big,
            };
            try h.app.draw(w, @divFloor(h.now_ms, 1000));
        }
    }
    try h.press('s', .{ .ctrl = true });
    for (sizes) |sz| {
        const w: ui.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = sz[0],
            .height = sz[1],
            .screen = &big,
        };
        try h.app.draw(w, @divFloor(h.now_ms, 1000));
    }
}

test "timeline edit mode: a row dragged onto another milestone's group" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
    const v2 = try st.createMilestone(.{ .name = "v2", .due = .parse("2023-12-30") });
    const a = try st.create(.{ .title = "Work", .milestone_id = v1.slice() });
    try st.edit(a.slice(), .{ .due_date = date("2023-11-20") });
    _ = try st.create(.{ .title = "Other", .milestone_id = v2.slice() });
    try h.press('4', .{});
    try h.press('E', .{});
    const t = &h.app.state.timeline;
    const hit = struct {
        fn row(hh: *Harness, kind: timeline_view.Row.Kind, what: []const u8) ui.Hit {
            const tl = &hh.app.state.timeline;
            for (hh.app.state.hits.items.items) |x| {
                if (x.target != .tl_row) continue;
                const r = tl.rows[x.target.tl_row];
                if (r.kind != kind) continue;
                const name = if (kind == .group)
                    hh.snap().milestones[tl.groups[r.group].milestone.?].name
                else
                    hh.snap().issues[r.issue].title;
                if (std.mem.eql(u8, name, what)) return x;
            }
            unreachable;
        }
    }.row;
    const from = hit(h, .issue, "Work");
    const to = hit(h, .group, "v2");
    const press: vaxis.Mouse = .{
        .col = @intCast(from.x + 6),
        .row = @intCast(from.y),
        .button = .left,
        .mods = .{},
        .type = .press,
    };
    // Over v2, then off the rows to the top bar: letting go there cancels.
    {
        try h.input(.{ .mouse = press });
        var off = press;
        off.type = .drag;
        off.row = @intCast(to.y);
        try h.input(.{ .mouse = off });
        off.row = 0;
        try h.input(.{ .mouse = off });
        off.type = .release;
        try h.input(.{ .mouse = off });
        try testing.expectEqual(@as(usize, 0), t.changes());
    }
    try h.input(.{ .mouse = press });
    var drag = press;
    drag.type = .drag;
    drag.row = @intCast(to.y);
    try h.input(.{ .mouse = drag });
    var up = drag;
    up.type = .release;
    try h.input(.{ .mouse = up });
    try testing.expect(h.shows("(staged)"));
    try testing.expectEqual(@as(usize, 1), t.changes());
    // Shown in v2 already; written on apply.
    try testing.expectEqualStrings(v1.slice(), h.snap().proj.milestone[h.byTitle("Work").?].?);
    try h.press('s', .{ .ctrl = true });
    try h.press(K.enter, .{});
    try testing.expectEqualStrings(v2.slice(), h.snap().proj.milestone[h.byTitle("Work").?].?);
}

test "timeline edit mode: its keys come first, writes at once are refused" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
    const design = try st.create(.{ .title = "Design", .milestone_id = v1.slice() });
    try h.setDates(design.slice(), "2023-11-13", "2023-11-17");
    try h.press('4', .{});
    const t = &h.app.state.timeline;
    try h.press('j', .{});
    try h.press('E', .{});
    // The start, due and estimate prompts, not the sort menu.
    for ([_]struct {
        u21,
        []const u8,
    }{ .{ 's', "Start of #" }, .{ 'd', "Due of #" }, .{ 'e', "Estimate of #" } }) |x| {
        try h.press(x[0], .{});
        try testing.expect(h.app.state.modal.? == .prompt);
        try testing.expect(h.shows(x[1]));
        try h.press(K.escape, .{});
        try testing.expect(h.app.state.modal == null);
    }
    // Creating writes at once: refused, like closing.
    const before = h.snap().issues.len;
    for ([_]u21{ 'n', 'a', 'x' }) |c| {
        try h.press(c, .{});
        try testing.expect(h.app.state.modal == null);
        try testing.expect(h.shows("writes at once"));
    }
    try testing.expectEqual(before, h.snap().issues.len);
    try testing.expect(!h.snap().isDone(h.byTitle("Design").?));
    // Sort and scope stay as they are.
    const q = h.app.state.tl_query;
    try h.press('S', .{});
    try h.press('f', .{});
    try testing.expectEqual(q.scope, h.app.state.tl_query.scope);
    try testing.expectEqual(q.reverse, h.app.state.tl_query.reverse);
    // ctrl+r reloads; U redoes.
    try h.press(K.right, .{});
    try h.press('u', .{});
    try h.press('r', .{ .ctrl = true });
    try testing.expectEqual(@as(usize, 0), t.changes());
    try h.press('U', .{});
    try testing.expectEqual(@as(usize, 1), t.changes());
    // Esc with a filter set: out of linking, then out of edit mode,
    // asking; the filter stays.
    try h.press('/', .{});
    try h.typeText("Design");
    try h.press(K.enter, .{});
    try h.press('b', .{});
    try testing.expect(t.linking != null);
    try h.press(K.escape, .{});
    try testing.expect(t.linking == null and t.editing);
    try h.press(K.escape, .{});
    try testing.expect(h.shows("Discard timeline changes?"));
    try testing.expectEqualStrings("Design", h.app.state.tl_search.text());
    try h.press('d', .{});
    try testing.expect(!t.editing);
}

test "timeline: an issue shown in two groups, each row reachable" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
    const v2 = try st.createMilestone(.{ .name = "v2", .due = .parse("2023-12-30") });
    const p = try st.create(.{ .title = "Parent", .milestone_id = v1.slice() });
    try h.setDates(p.slice(), "2023-11-13", "2023-11-17");
    const c = try st.create(.{ .title = "Child", .parent = p.slice(), .milestone_id = v2.slice() });
    try h.setDates(c.slice(), "2023-11-20", "2023-11-24");
    try h.press('4', .{});
    const t = &h.app.state.timeline;
    // v1, Parent, v2, Parent (above its child), Child.
    try testing.expectEqual(@as(usize, 5), t.rows.len);
    try testing.expect(t.rows[3].context);
    try h.press('g', .{});
    for (1..5) |n| {
        try h.press('j', .{});
        try testing.expectEqual(@as(u32, @intCast(n)), t.selected);
    }
    try testing.expectEqualStrings("Child", h.snap().issues[t.selectedIssue().?].title);
    try h.press('k', .{});
    try testing.expectEqual(@as(u32, 3), t.selected);
    try h.press('[', .{});
    try testing.expectEqual(@as(u32, 2), t.selected);
}

test "timeline edit mode: an issue deleted between the question and applying stops it" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const a = try st.create(.{ .title = "A" });
    const b = try st.create(.{ .title = "B" });
    for ([_]store_mod.Id{ a, b }) |id| try st.edit(
        id.slice(),
        .{
            .start_date = date("2023-11-20"),
            .due_date = date("2023-11-24"),
        },
    );
    try h.press('4', .{});
    try h.press('E', .{});
    for ([_]store_mod.Id{ a, b }) |id| {
        h.app.state.timeline.selected_key = .{ .issue = .{ .id = id } };
        try h.draw();
        try h.press('l', .{});
    }
    try testing.expectEqual(@as(usize, 2), h.app.state.timeline.changes());
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.shows("Apply 2 changes?"));
    // Deleted elsewhere while the question is open.
    const repo = issuez.Repo(GitSim).init(&h.sim);
    const ref = try std.fmt.allocPrint(
        h.arena_state.allocator(),
        "{s}{s}",
        .{ issuez.engine.issue_ref_prefix, b.slice() },
    );
    _ = try repo.setDeleted(h.arena_state.allocator(), ref, .{}, .{});
    try st.reload();
    try h.press(K.enter, .{});
    try testing.expect(h.shows("deleted elsewhere"));
    // Nothing written: A is as it was, and its change still staged.
    try testing.expect(
        issuez.schedule.Dates.of(
            &h.snap().issues[h.byTitle("A").?],
        ).start.?.eql(D.parse("2023-11-20").?),
    );
    try testing.expectEqual(@as(usize, 1), h.app.state.timeline.changes());
}

test "timeline edit mode: a bar changed elsewhere while held is staged stale" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
    const build = try st.create(.{ .title = "Build", .milestone_id = v1.slice() });
    try h.setDates(build.slice(), "2023-11-20", "2023-11-24");
    try h.press('4', .{});
    const t = &h.app.state.timeline;
    try h.press('j', .{});
    try h.press('E', .{});
    const y = for (h.app.state.hits.items.items) |x| {
        if (x.target == .tl_row and x.target.tl_row == t.selected) break x.y;
    } else unreachable;
    const at = @as(i32, t.chart_x) + t.x(D.parse("2023-11-22").?.toDays());
    var m: vaxis.Mouse = .{
        .col = @intCast(at),
        .row = @intCast(y),
        .button = .left,
        .mods = .{},
        .type = .press,
    };
    try h.input(.{ .mouse = m });
    // Someone moves Build's due date while it is held.
    try st.edit(build.slice(), .{ .due_date = date("2023-11-28") });
    try h.draw();
    m.type = .drag;
    m.col = @intCast(@as(i32, t.chart_x) + t.x(D.parse("2023-11-24").?.toDays()));
    try h.input(.{ .mouse = m });
    m.type = .release;
    try h.input(.{ .mouse = m });
    try testing.expectEqual(@as(usize, 1), t.changes());
    try h.draw();
    // Applying asks first rather than overwriting their date.
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.shows("r keeps your change"));
    const written = issuez.schedule.Dates.of(&h.snap().issues[h.byTitle("Build").?]);
    try testing.expect(written.due.?.eql(D.parse("2023-11-28").?));
}

test "timeline edit mode: drags across a reload and after leaving" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
    const build = try st.create(.{ .title = "Build", .milestone_id = v1.slice() });
    try h.setDates(build.slice(), "2023-11-20", "2023-11-24");
    try h.press('4', .{});
    const t = &h.app.state.timeline;
    try h.press('j', .{});
    try h.press('E', .{});
    const grab = struct {
        fn f(hh: *Harness) !vaxis.Mouse {
            const tl = &hh.app.state.timeline;
            const y = for (hh.app.state.hits.items.items) |x| {
                if (x.target == .tl_row and x.target.tl_row == tl.selected) break x.y;
            } else unreachable;
            const bx = @as(i32, tl.chart_x) + tl.x(D.parse("2023-11-22").?.toDays());
            const m: vaxis.Mouse = .{
                .col = @intCast(bx),
                .row = @intCast(y),
                .button = .left,
                .mods = .{},
                .type = .press,
            };
            try hh.input(.{ .mouse = m });
            return m;
        }
    }.f;
    const later = @as(i32, t.chart_x) + t.x(D.parse("2023-11-24").?.toDays());

    // Held while others write: what is let go of lands on Build still.
    var m = try grab(h);
    const was = h.byTitle("Build").?;
    var others: [3]store_mod.Id = undefined;
    for (&others) |*o| {
        o.* = try st.create(.{ .title = "Other", .milestone_id = v1.slice() });
        try h.setDates(o.slice(), "2023-11-06", "2023-11-08");
    }
    try h.draw();
    // Elsewhere in the snapshot now.
    try testing.expect(h.byTitle("Build").? != was);
    m.type = .drag;
    m.col = @intCast(later);
    try h.input(.{ .mouse = m });
    m.type = .release;
    try h.input(.{ .mouse = m });
    try testing.expectEqual(@as(usize, 1), t.changes());
    try testing.expect(
        timeline_view.datesOf(
            &h.app.state,
            h.byTitle("Build").?,
        ).start.?.eql(D.parse("2023-11-22").?),
    );
    for (others) |o| {
        const i = h.snap().find(o.slice()).?;
        try testing.expect(
            timeline_view.datesOf(&h.app.state, i).start.?.eql(D.parse("2023-11-06").?),
        );
    }

    // A drag that comes back stages nothing.
    t.selected_key = .{ .issue = .{ .id = build } };
    try h.draw();
    m = try grab(h);
    m.type = .drag;
    m.col = @intCast(later);
    try h.input(.{ .mouse = m });
    m.col = @intCast(@as(i32, t.chart_x) + t.x(D.parse("2023-11-24").?.toDays() - 2));
    try h.input(.{ .mouse = m });
    m.type = .release;
    try h.input(.{ .mouse = m });
    try testing.expectEqual(@as(usize, 1), t.draft.len);

    // Esc while holding: edit mode ends, letting go stages nothing.
    try h.press('u', .{});
    try testing.expectEqual(@as(usize, 0), t.changes());
    m = try grab(h);
    m.type = .drag;
    m.col = @intCast(later);
    try h.input(.{ .mouse = m });
    try h.press(K.escape, .{});
    try testing.expect(!t.editing and t.bar_drag == null);
    m.type = .release;
    try h.input(.{ .mouse = m });
    try h.press('E', .{});
    try testing.expectEqual(@as(usize, 0), t.draft.len);
}

test "timeline edit mode: a bar the wrong way round still moves" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const odd = try st.create(.{ .title = "Odd" });
    try h.setDates(odd.slice(), "2023-11-24", "2023-11-20");
    try h.press('4', .{});
    const t = &h.app.state.timeline;
    try h.press('j', .{});
    try h.press('E', .{});
    try h.press('l', .{});
    try testing.expectEqual(@as(usize, 1), t.changes());
    const i = h.byTitle("Odd").?;
    try testing.expect(timeline_view.datesOf(&h.app.state, i).due.?.eql(D.parse("2023-11-21").?));
    // Its left end is its due date: dragging it moves that.
    const y = for (h.app.state.hits.items.items) |x| {
        if (x.target == .tl_row and x.target.tl_row == t.selected) break x.y;
    } else unreachable;
    var m: vaxis.Mouse = .{
        .col = @intCast(@as(i32, t.chart_x) + t.x(D.parse("2023-11-21").?.toDays())),
        .row = @intCast(y),
        .button = .left,
        .mods = .{},
        .type = .press,
    };
    try h.input(.{ .mouse = m });
    m.type = .drag;
    m.col = @intCast(@as(i32, t.chart_x) + t.x(D.parse("2023-11-17").?.toDays()));
    try h.input(.{ .mouse = m });
    m.type = .release;
    try h.input(.{ .mouse = m });
    const d = timeline_view.datesOf(&h.app.state, i);
    try testing.expect(d.due.?.eql(D.parse("2023-11-17").?));
    try testing.expect(d.start.?.eql(D.parse("2023-11-25").?));
    // Unsaved text and the draft: one warning names both.
    try h.press('s', .{});
    try h.typeText("x");
    try h.press('c', .{ .ctrl = true });
    try testing.expect(h.shows("unsaved text and 1 timeline changes"));
}

test "timeline edit mode: q on a terminal too small keeps a draft" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const design = try st.create(.{ .title = "Design" });
    try h.setDates(design.slice(), "2023-11-13", "2023-11-17");
    try h.press('4', .{});
    try h.press('j', .{});
    try h.press('E', .{});
    try h.press(K.right, .{});
    var tiny = try vaxis.Screen.init(
        testing.allocator,
        .{ .rows = 5, .cols = 20, .x_pixel = 0, .y_pixel = 0 },
    );
    defer tiny.deinit(testing.allocator);
    const w: ui.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 20,
        .height = 5,
        .screen = &tiny,
    };
    try h.app.draw(w, @divFloor(h.now_ms, 1000));
    try testing.expect(h.app.state.too_small);
    const q: State.Input = .{ .key = .{ .codepoint = 'q', .text = "q" } };
    try testing.expect(try h.app.handle(q, h.now_ms));
    try testing.expect(std.mem.find(u8, h.app.state.status(), "larger") != null);
    try testing.expect(h.app.state.timeline.editing);
    // Without changes it quits.
    h.app.state.timeline.draft.clear();
    try testing.expect(!try h.app.handle(q, h.now_ms));
}

test "timeline edit mode: the rows without dates fold, warnings follow a staged move" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
    const v2 = try st.createMilestone(.{ .name = "v2", .due = .parse("2023-12-30") });
    const late = try st.create(.{ .title = "Late", .milestone_id = v1.slice() });
    try h.setDates(late.slice(), "2023-11-27", "2023-12-05");
    _ = try st.create(.{ .title = "Someday", .milestone_id = v1.slice() });
    try h.press('4', .{});
    const t = &h.app.state.timeline;
    try h.press('E', .{});
    // ⏎ on "1 without dates" shows them.
    const unscheduled = for (t.rows, 0..) |r, i| {
        if (r.kind == .unscheduled) break i;
    } else unreachable;
    t.selected_key = .{ .unscheduled = t.groups[t.rows[unscheduled].group].scope };
    try h.draw();
    try testing.expect(!h.shows("Someday"));
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Someday"));

    // Ends after v1 is due; staged into v2 it fits.
    const i = h.byTitle("Late").?;
    var buf: [4]issuez.schedule.Warning = undefined;
    try testing.expectEqual(@as(usize, 1), timeline_view.warningsOf(&h.app.state, i, &buf).len);
    try testing.expect(
        timeline_edit.stage(&h.app.state, .{ .milestone = .{ .id = late, .link = .{ .id = v2 } } }),
    );
    try h.draw();
    try testing.expectEqual(@as(usize, 0), timeline_view.warningsOf(&h.app.state, i, &buf).len);
}

test "milestone view: add existing issues with a search, move with one" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1" });
    const v2 = try st.createMilestone(.{ .name = "v2" });
    _ = try st.create(.{ .title = "Login page" });
    _ = try st.create(.{ .title = "Logout button" });
    _ = try st.create(.{ .title = "Elsewhere", .milestone_id = v2.slice() });
    _ = try st.create(.{ .title = "Already in v1", .milestone_id = v1.slice() });
    try h.draw();
    h.app.state.openMilestone(.{ .id = v1 });
    try h.draw();

    // + lists what isn't in v1, with where it is now.
    try h.press('+', .{});
    var p = &h.app.state.modal.?.picker;
    try testing.expectEqual(@as(usize, 3), p.items.len);
    try testing.expect(h.shows("Add issues to v1"));
    try testing.expect(h.shows("no milestone"));
    // Filter, mark both "Log" ones with tab, add them in one go.
    try h.typeText("log");
    try testing.expect(h.shows("2 of 3"));
    try h.press(K.tab, .{});
    try h.press(K.tab, .{});
    p = &h.app.state.modal.?.picker;
    try testing.expect(h.shows("Add 2"));
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("moved 2 issues to v1"));
    try testing.expectEqual(@as(usize, 3), h.app.state.milestone.panes[0].rows.len);
    // One from another milestone, by clicking it.
    try h.click(.{ .command = .ms_add });
    try h.typeText("else");
    try h.click(.{ .modal = .{ .choice = 0 } });
    try testing.expectEqualStrings(v1.slice(), h.snap().proj.milestone[h.byTitle("Elsewhere").?].?);

    // m: out to another milestone, typed.
    h.app.state.milestone.panes[0].selected_id = .of(h.snap().issues[h.byTitle("Login page").?].id);
    try h.draw();
    try h.click(.{ .command = .ms_move });
    try testing.expect(h.shows("Move #"));
    try h.typeText("v2");
    try h.press(K.enter, .{});
    try testing.expectEqualStrings(
        v2.slice(),
        h.snap().proj.milestone[h.byTitle("Login page").?].?,
    );
    // And to none.
    h.app.state.milestone.panes[0].selected_id = .of(
        h.snap().issues[h.byTitle("Logout button").?].id,
    );
    try h.draw();
    try h.press('m', .{});
    try h.typeText("no mile");
    try h.press(K.enter, .{});
    try testing.expect(h.snap().proj.milestone[h.byTitle("Logout button").?] == null);
    // Esc clears the filter first, then closes.
    try h.press('+', .{});
    try h.typeText("zzz");
    try testing.expect(h.shows("nothing matches"));
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal != null);
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal == null);
}

test "help: keys scroll it, a few close it" {
    const h = try Harness.create();
    defer h.destroy();
    try h.press('?', .{});
    try testing.expect(h.shows("Everywhere"));
    try testing.expect(!h.shows("has:due"));
    // What each key does starts in one column, under every section.
    const views = h.posOf("list, board, milestones").?;
    try testing.expectEqual(views.x, h.posOf("new issue").?.x);
    try testing.expectEqual(views.x, h.posOf("first / last").?.x);
    // G to the end, g back, j a line, space a page.
    try h.press('G', .{});
    try testing.expect(h.shows("has:due"));
    try testing.expect(!h.shows("Everywhere"));
    try h.press('g', .{});
    try testing.expectEqual(@as(u16, 0), h.app.state.modal.?.help.scroll);
    try h.press('j', .{});
    try testing.expectEqual(@as(u16, 1), h.app.state.modal.?.help.scroll);
    try h.press(K.space, .{});
    const rows = h.app.state.modal.?.help.rows;
    try testing.expectEqual(rows, h.app.state.modal.?.help.scroll);
    try h.press(K.page_up, .{});
    try h.press('k', .{});
    try testing.expectEqual(@as(u16, 0), h.app.state.modal.?.help.scroll);
    // Other keys do nothing; esc, q, ? and enter close.
    try h.press('x', .{});
    try testing.expect(h.app.state.modal != null);
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal == null);
    for ([_]u21{ 'q', '?', K.enter }) |cp| {
        try h.press('?', .{});
        try h.press(cp, .{});
        try testing.expect(h.app.state.modal == null);
    }
}

test "confirm: the opening key again, or a shared first letter, answers nothing" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.createMilestone(.{ .name = "Empty" });
    try h.press('3', .{});
    const Status = issuez.format.fields.MilestoneStatus;
    // c c: Complete and Cancel both start with c, and c opened it.
    try h.press('c', .{});
    try h.press('c', .{});
    try h.press('C', .{});
    try testing.expect(h.app.state.modal.? == .confirm);
    try testing.expectEqual(Status.open, h.snap().milestones[0].status);
    try h.press(K.escape, .{});
    // R R, or r: R opened it.
    try h.press('R', .{});
    try h.press('R', .{});
    try h.press('r', .{});
    try testing.expect(h.app.state.modal.? == .confirm);
    try testing.expectEqual(Status.open, h.snap().milestones[0].status);
    try h.press(K.enter, .{});
    try testing.expectEqual(Status.retired, h.snap().milestones[0].status);

    // Opened otherwise: a letter only one answer starts with picks it.
    modal.openConfirm(&h.app.state, "Which?", &.{}, &.{
        .{ .label = "Keep", .action = .none },
        .{ .label = "Kill", .action = .reload },
        .{ .label = "Back", .action = .none },
    });
    try h.draw();
    try h.press('k', .{});
    try testing.expect(h.app.state.modal != null);
    try h.press('b', .{});
    try testing.expect(h.app.state.modal == null);
}

test "a milestone confirm saves once told the milestone changed meanwhile" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const id = try st.createMilestone(.{ .name = "M" });
    try h.press('3', .{});
    try h.click(.{ .ms_scope = .all });
    const Status = issuez.format.fields.MilestoneStatus;
    for ([_]struct { u21, Status }{ .{ 'c', .completed }, .{ 'R', .retired } }) |c| {
        if (h.snap().milestones[0].status != .open) try st.editMilestone(
            id.slice(),
            .{ .status = .open },
        );
        try h.draw();
        try h.press(c[0], .{});
        try testing.expect(h.app.state.modal.? == .confirm);
        try st.editMilestone(id.slice(), .{ .description = "theirs" });
        try h.draw();
        try h.press(K.enter, .{});
        try testing.expect(h.shows("changed meanwhile"));
        try testing.expect(h.app.state.modal.? == .confirm);
        try testing.expectEqual(Status.open, h.snap().milestones[0].status);
        try h.press(K.enter, .{});
        try testing.expect(h.app.state.modal == null);
        try testing.expectEqual(c[1], h.snap().milestones[0].status);
        try st.editMilestone(id.slice(), .{ .description = "" });
    }
}

test "a milestone edited in the form after it changed meanwhile keeps theirs" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const id = try st.createMilestone(.{ .name = "Draft" });
    try h.press('3', .{});
    try h.press('e', .{});
    try h.typeText(" 2");
    try st.editMilestone(id.slice(), .{ .description = "theirs" });
    try h.draw();
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.shows("changed meanwhile"));
    try testing.expect(h.app.state.modal.? == .milestone_form);
    try testing.expectEqualStrings("Draft", h.snap().milestones[0].name);
    try h.press('s', .{ .ctrl = true });
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqualStrings("Draft 2", h.snap().milestones[0].name);
    try testing.expectEqualStrings("theirs", h.snap().milestones[0].description);
}

test "picker: marks aren't dropped without asking; moving the cursor keeps the row" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1" });
    _ = try st.create(.{ .title = "Login" });
    _ = try st.create(.{ .title = "Logout" });
    _ = try st.create(.{ .title = "Other" });
    h.app.state.openMilestone(.{ .id = v1 });
    try h.draw();
    try h.press('+', .{});
    try h.typeText("l");
    try h.press(K.down, .{});
    try h.press(K.left, .{});
    try testing.expectEqual(@as(u32, 1), h.app.state.modal.?.picker.selected);
    try h.press(K.right, .{});
    try h.typeText("o");
    try testing.expectEqual(@as(u32, 0), h.app.state.modal.?.picker.selected);
    // Esc clears the filter first; with marks it asks, then drops them.
    try h.press(K.tab, .{});
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal != null);
    try h.press(K.escape, .{});
    try testing.expect(h.shows("1 marked: press esc again"));
    try testing.expect(h.app.state.modal != null);
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal == null);
    // A click beside it asks too, and so does ctrl+c.
    try h.press('+', .{});
    try h.press(K.tab, .{});
    const beside: vaxis.Mouse = .{
        .col = 0,
        .row = 1,
        .button = .left,
        .mods = .{},
        .type = .press,
    };
    try h.input(.{ .mouse = beside });
    try testing.expect(h.app.state.modal != null);
    try h.input(.{ .mouse = beside });
    try testing.expect(h.app.state.modal == null);
    try h.press('+', .{});
    try h.press(K.tab, .{});
    const ctrl_c: State.Input = .{ .key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } } };
    try testing.expect(try h.app.handle(ctrl_c, h.now_ms));
    try testing.expect(h.app.state.modal != null);
    try h.press(K.enter, .{});
    try testing.expect(h.shows("moved"));

    // A click doesn't mark what can't be chosen.
    const a = h.app.state.modalArena();
    const items = try a.dupe(modal.Picker.Item, &.{
        .{ .label = "one", .value = "1" },
        .{ .label = "two", .value = "2", .disabled = true },
    });
    h.app.state.openModal(
        .{
            .picker = .{
                .title = "Pick",
                .items = items,
                .multi = true,
                .purpose = .{ .add_to = .none },
                .verb = "Add",
            },
        },
    );
    try h.draw();
    try h.press(K.tab, .{});
    try h.click(.{ .modal = .{ .choice = 1 } });
    try testing.expect(!h.app.state.modal.?.picker.items[1].marked);
    h.app.state.closeModal();
}

test "a prompt is unsaved only when its text differs from what it opened with" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "One" });
    try h.draw();
    const ctrl_c: State.Input = .{ .key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } } };
    // Fresh, but filled in: nothing typed yet.
    modal.openPrompt(&h.app.state, "Due", "", "2026-01-01", .{ .stage_ms_due = id }, true);
    try testing.expect(!h.app.state.modal.?.unsaved());
    try h.typeText("x");
    try testing.expect(h.app.state.modal.?.unsaved());
    // Rebased: still what it opened with.
    modal.editTitle(&h.app.state, h.byTitle("One").?);
    h.app.state.rebaseModal();
    try testing.expect(!try h.app.handle(ctrl_c, h.now_ms));
}

test "detail: the Refs field sets every ref at once" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    _ = try st.create(.{ .title = "One" });
    try h.draw();
    modal.editField(&h.app.state, h.byTitle("One").?, .refs);
    try h.press('u', .{ .ctrl = true });
    try h.typeText("feature/x main");
    try h.press(K.enter, .{});
    var issue = h.snap().issues[h.byTitle("One").?];
    try testing.expectEqualStrings("feature/x", issue.ref.?);
    try testing.expectEqual(@as(usize, 2), issue.refs.len);
    modal.editField(&h.app.state, h.byTitle("One").?, .refs);
    try h.press('u', .{ .ctrl = true });
    try h.typeText("a,b c");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("'a,b' isn't a branch or tag name"));
    h.app.state.closeModal();
    modal.editField(&h.app.state, h.byTitle("One").?, .refs);
    try h.press('u', .{ .ctrl = true });
    try h.press(K.enter, .{});
    issue = h.snap().issues[h.byTitle("One").?];
    try testing.expectEqual(@as(usize, 0), issue.refs.len);
}

test "menus: a letter jumps by its first character, j and k still move" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    _ = try st.createMilestone(.{ .name = "Über" });
    _ = try st.createMilestone(.{ .name = "alpha" });
    _ = try st.createMilestone(.{ .name = "Beta" });
    _ = try st.create(.{ .title = "One" });
    try h.draw();
    modal.editField(&h.app.state, h.byTitle("One").?, .milestone);
    try h.draw();
    const label = struct {
        fn of(hh: *Harness) []const u8 {
            const m = hh.app.state.modal.?.menu;
            return m.options[m.selected].label;
        }
    }.of;
    try h.press('b', .{});
    try testing.expectEqualStrings("Beta", label(h));
    try h.input(.{ .key = .{ .codepoint = 'Ü', .text = "Ü" } });
    try testing.expectEqualStrings("Über", label(h));
    try h.press('A', .{});
    try testing.expectEqualStrings("alpha", label(h));
    const at = h.app.state.modal.?.menu.selected;
    try h.press('j', .{});
    try testing.expectEqual(at + 1, h.app.state.modal.?.menu.selected);
    try h.press('k', .{});
    try testing.expectEqual(at, h.app.state.modal.?.menu.selected);
}

test "sync: the badge is in the bar at every width, and no view button takes its place" {
    const h = try Harness.createRemote();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Made here" });
    try h.draw();
    var big = try vaxis.Screen.init(
        testing.allocator,
        .{ .rows = 24, .cols = 200, .x_pixel = 0, .y_pixel = 0 },
    );
    defer big.deinit(testing.allocator);
    for (90..201) |width| {
        errdefer std.debug.print("{d} columns\n", .{width});
        const w: ui.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = @intCast(width),
            .height = 24,
            .screen = &big,
        };
        try h.app.draw(w, @divFloor(h.now_ms, 1000));
        var bar: std.ArrayList(u8) = .empty;
        defer bar.deinit(testing.allocator);
        for (0..width) |x| {
            const cell = big.readCell(@intCast(x), 0) orelse continue;
            try bar.appendSlice(testing.allocator, cell.char.grapheme);
        }
        try testing.expect(std.mem.find(u8, bar.items, "⇅ origin ↑1") != null);
        if (std.mem.find(u8, bar.items, "+ View") != null)
            try testing.expect(std.mem.find(u8, bar.items, "+ New") != null);
    }
}

test "sync: y brings in what the remote has and pushes ours; the badge counts" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const a = h.arena_state.allocator();
    const mine = try h.app.store.create(.{ .title = "Made here" });
    try h.draw();
    try testing.expect(h.shows("⇅ origin ↑1"));
    try testing.expect(h.shows("↑")); // in the list
    try testing.expect(h.app.state.snap.remote.isUnpushed(mine.slice()));
    // Someone pushed one meanwhile.
    const hub = try h.hub();
    const theirs = try issuez.Repo(GitSim).init(hub).create(a, .{ .title = "Made elsewhere" }, .{});
    try hub.commit();

    try h.press('/', .{});
    try h.typeText("is:unpushed");
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(usize, 1), h.app.state.list.rows.len);
    try h.press(K.escape, .{});

    try h.press('y', .{});
    try testing.expect(h.app.state.sync.running == null);
    try testing.expect(h.shows("synced with origin: 1 in, 1 out"));
    try testing.expect(h.shows("Made elsewhere"));
    try testing.expect(h.shows("⇅ origin ✓"));
    try testing.expect(h.snap().find(theirs.id) != null);
    // On the remote now.
    try h.sim.commit();
    const after = try h.hub();
    try testing.expect(
        try after.resolveRef(try std.fmt.allocPrint(a, "refs/issues/{s}", .{mine.slice()})) != null,
    );

    // Changed after: unpushed, and the detail view says so.
    try h.app.store.edit(mine.slice(), .{ .title = "Made here, renamed" });
    h.app.state.openIssue(mine.slice());
    try h.draw();
    try testing.expect(h.shows("these changes aren't on origin yet"));
}

test "sync: no remote says how to add one" {
    const h = try Harness.create();
    defer h.destroy();
    try testing.expect(h.shows("⇅ no remote"));
    try h.press('y', .{});
    try testing.expect(h.shows("no remote: add one with git remote add"));
    try h.click(.{ .command = .sync_panel });
    try testing.expect(h.app.state.modal == null);
}

test "sync panel: conflicts jump to the field, quarantines are kept or taken" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const a = h.arena_state.allocator();
    const st = &h.app.store;
    const contested = try st.create(.{ .title = "Contested", .priority = .low });
    const doubled = try st.create(.{ .title = "Doubled" });
    try h.press('y', .{});
    try h.sim.commit();

    // The remote: a concurrent priority, and an unrelated history under
    // Doubled's ID.
    var hub = try h.hub();
    const ref = struct {
        fn f(al: std.mem.Allocator, id: []const u8) []const u8 {
            return std.fmt.allocPrint(al, "refs/issues/{s}", .{id}) catch unreachable;
        }
    }.f;
    _ = try issuez.Repo(
        GitSim,
    ).init(hub).edit(a, ref(a, contested.slice()), .{ .priority = .{ .set = .high } }, .{});
    const repo = issuez.Repo(GitSim).init(hub);
    const foreign = try repo.writeCommit(
        a,
        &.{},
        try repo.identity(a, null),
        "Doubled elsewhere\n\nState: open\nFormat-Version: 1\n",
    );
    const old = (try hub.resolveRef(ref(a, doubled.slice()))).?;
    try hub.updateRefs(
        &.{
            .{
                .name = ref(a, doubled.slice()),
                .op = .{ .update = .{ .new = foreign, .old = old } },
            },
        },
    );
    try hub.commit();
    try h.reopen();

    try st.edit(contested.slice(), .{ .priority = .{ .set = .critical } });
    try h.press('y', .{});
    try testing.expect(h.shows("1 quarantined"));
    try testing.expect(h.shows("1 in conflict (Y)"));
    try testing.expect(h.shows("!1"));
    try testing.expect(h.shows("✕1"));

    try h.press('Y', .{});
    const p = &h.app.state.modal.?.sync_panel;
    try testing.expect(h.shows("Quarantined (1)"));
    try testing.expect(h.shows("remote issue has unrelated history"));
    try testing.expect(h.shows("In conflict (1)"));
    try testing.expect(h.shows("Priority: kept"));
    // To the quarantined row, keep ours.
    while (p.rows[p.selected] != .quarantined) try h.press(K.down, .{});
    try h.press('l', .{});
    try testing.expect(h.app.state.modal.? == .confirm);
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal.? == .sync_panel);
    try testing.expect(h.shows("kept local"));
    // The panel opened again on the same row; j and k move.
    const p2 = &h.app.state.modal.?.sync_panel;
    try testing.expect(p2.rows[p2.selected] == .quarantined);
    try h.press('j', .{});
    try testing.expect(p2.rows[p2.selected] == .conflict);
    try h.press('k', .{});
    try testing.expect(p2.rows[p2.selected] == .quarantined);
    try testing.expect(h.app.state.modal.? == .sync_panel);
    // The conflict: Enter opens the issue on its priority.
    while (p2.rows[p2.selected] != .conflict) try h.press('j', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.detail, h.app.state.view);
    const focused = h.app.state.detail.items.items[h.app.state.detail.focus];
    try testing.expect(focused == .field and focused.field == .priority);
}

test "sync: quitting while one runs asks first" {
    const h = try Harness.createRemote();
    defer h.destroy();
    h.app.state.sync.running = .sync;
    try h.input(.{ .key = .{ .codepoint = 'q', .text = "q" } });
    try testing.expect(h.shows("q again quits and stops it"));
    h.now_ms += 50;
    try testing.expect(!try h.app.handle(.{ .key = .{ .codepoint = 'q', .text = "q" } }, h.now_ms));
}

test "sync: y during an automatic pull runs after it; q doesn't wait for one" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const Fake = struct {
        var kinds: [4]sync_job.Kind = undefined;
        var calls: u32 = 0;
        fn start(
            _: *anyopaque,
            _: []const u8,
            kind: sync_job.Kind,
            _: bool,
            _: bool,
        ) anyerror!void {
            kinds[calls] = kind;
            calls += 1;
        }
    };
    var context: u8 = 0;
    h.app.runner = .{ .context = &context, .start = Fake.start, .merge = noMerge };
    h.app.startSync(.merge, true);
    try testing.expect(h.app.state.quitUnlessSyncing() == .quit);

    try h.press('y', .{});
    try testing.expectEqual(1, Fake.calls);
    try testing.expect(h.shows("sync with origin starts after the fetch and merge"));
    // The user's own waits now: that one is asked about.
    try testing.expect(h.app.state.quitUnlessSyncing() != .quit);

    // Also when the pull failed: the user's says why.
    var failed: sync_job.Summary = .{ .kind = .merge, .auto = true };
    failed.setRemote("origin");
    failed.fail("fetch and merge with origin failed", .{});
    h.app.syncDone(failed, 1_700_000_000);
    try testing.expectEqual(2, Fake.calls);
    try testing.expectEqual(sync_job.Kind.sync, Fake.kinds[1]);
    try testing.expect(!h.app.state.sync.auto);
    // Once.
    h.app.syncDone(.{ .kind = .sync }, 1_700_000_001);
    try testing.expectEqual(2, Fake.calls);
}

test "sync: issue.autoSync fetches and merges on its own, never pushes" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const a = h.arena_state.allocator();
    try h.sim.configAdd("issue.autoSync", "5");
    try h.app.store.reload();
    _ = try h.app.store.create(.{ .title = "Not for pushing" });
    const hub = try h.hub();
    _ = try issuez.Repo(GitSim).init(hub).create(a, .{ .title = "Arrived on its own" }, .{});
    try hub.commit();
    const t0: i64 = 1_700_000_000;
    h.app.tick(t0); // starts the clock
    h.app.tick(t0 + 60);
    try testing.expect(h.snap().issues.len == 1);
    h.app.tick(t0 + 5 * 60);
    try h.draw();
    try testing.expectEqual(@as(usize, 2), h.snap().issues.len);
    try testing.expect(h.shows("fetched from origin: 1 in, 0 out"));
    try testing.expect(h.shows("↑1"));
}

test "sync: push right after a fetch pushes, without fetching again" {
    const h = try Harness.createRemote();
    defer h.destroy();
    try h.press('y', .{});
    try testing.expect(h.app.state.sync.fetched_at > 0);
    try testing.expectEqualStrings("origin", h.app.state.sync.fetchedFrom());
    _ = try h.app.store.create(.{ .title = "After the fetch" });
    try h.draw();
    try h.press('Y', .{});
    try h.press('p', .{});
    try testing.expect(h.shows("pushed to origin: 0 in, 1 out"));
    try testing.expect(h.shows("⇅ origin ✓"));
    // Long after: a push fetches first, and still pushes.
    h.app.state.sync.fetched_at -= 3600;
    _ = try h.app.store.create(.{ .title = "Much later" });
    // The panel stays open, showing what the push did.
    try testing.expect(h.app.state.modal.? == .sync_panel);
    try h.press('p', .{});
    try testing.expect(h.shows("pushed to origin: 0 in, 1 out"));
}

/// The remote gets a history of its own under `ref`, as another process
/// would write it: the next sync quarantines it.
fn rewriteOnHub(h: *Harness, ref: []const u8, message: []const u8) !void {
    const a = h.arena_state.allocator();
    try h.sim.commit();
    const hub = try h.hub();
    const repo = issuez.Repo(GitSim).init(hub);
    const foreign = try repo.writeCommit(a, &.{}, try repo.identity(a, null), message);
    const old = (try hub.resolveRef(ref)).?;
    try hub.updateRefs(&.{.{ .name = ref, .op = .{ .update = .{ .new = foreign, .old = old } } }});
    try hub.commit();
    try h.reopen();
}

test "sync panel: a takes the remote's version of a quarantined issue" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const a = h.arena_state.allocator();
    const doubled = try h.app.store.create(.{ .title = "Doubled" });
    try h.press('y', .{});
    try rewriteOnHub(
        h,
        try std.fmt.allocPrint(a, "refs/issues/{s}", .{doubled.slice()}),
        "Doubled elsewhere\n\nState: open\nFormat-Version: 1\n",
    );
    try h.press('y', .{});
    try testing.expect(h.shows("1 quarantined"));
    try h.press('Y', .{});
    const p = &h.app.state.modal.?.sync_panel;
    while (p.rows[p.selected] != .quarantined) try h.press('j', .{});
    try h.press('a', .{});
    try testing.expect(h.shows("Accept the remote version of"));
    try h.press(K.enter, .{});
    try testing.expect(h.shows("took the remote version"));
    try testing.expect(h.shows("Quarantined (0)"));
    try testing.expectEqualStrings(
        "Doubled elsewhere",
        h.snap().issues[h.snap().find(doubled.slice()).?].title,
    );
}

test "sync panel: a quarantined milestone opens in the milestone view" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const a = h.arena_state.allocator();
    const id = try h.app.store.createMilestone(.{ .name = "Beta" });
    try h.press('y', .{});
    try rewriteOnHub(
        h,
        try std.fmt.allocPrint(a, "refs/milestones/{s}", .{id.slice()}),
        "Beta elsewhere\n\nFormat-Version: 1\n",
    );
    try h.press('y', .{});
    try testing.expect(h.shows("1 quarantined"));
    try h.press('Y', .{});
    try testing.expect(h.shows("milestone Beta"));
    const p = &h.app.state.modal.?.sync_panel;
    while (p.rows[p.selected] != .quarantined) try h.press('j', .{});
    try testing.expect(p.rows[p.selected].quarantined.local);
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.milestone, h.app.state.view);
}

test "sync panel: ←→ pick another remote, not while a sync runs" {
    const h = try Harness.createWorld(.{ .seed = 5, .clones = &.{
        .{ .name = "local", .config = &.{
            .{ .key = "remote.origin.url", .value = "sim:hub" },
            .{ .key = "remote.other.url", .value = "sim:other" },
        } },
        .{ .name = "hub" },
        .{ .name = "other" },
    } });
    defer h.destroy();
    try testing.expect(h.shows("⇅ origin"));
    try h.press('Y', .{});
    try h.press(K.right, .{});
    try testing.expectEqualStrings("other", h.snap().remote.name.?);
    try testing.expectEqualStrings("other", h.app.state.modal.?.sync_panel.remote);
    try testing.expect(h.shows("syncs go to other now"));
    try h.press(K.left, .{});
    try testing.expectEqualStrings("origin", h.snap().remote.name.?);
    try h.click(.{ .modal = .{ .option = .{ .field = 0, .option = 1 } } });
    try testing.expectEqualStrings("other", h.snap().remote.name.?);
    try h.press('y', .{});
    try testing.expect(h.shows("synced with other"));

    // While a sync runs: neither a remote switch nor a resolve.
    h.app.state.sync.running = .sync;
    h.app.state.sync.setRunningRemote("other");
    try h.press(K.left, .{});
    try testing.expectEqualStrings("other", h.snap().remote.name.?);
    try testing.expect(h.shows("the sync with other is running"));
    const zeros: [40]u8 = @splat('0');
    try testing.expect(h.app.perform(.{ .resolve = .{ .id = .of(&zeros), .how = .keep_local } }));
    try h.draw();
    try testing.expect(h.shows("the sync with other is running"));
    // The badge names the running one's remote.
    h.app.state.closeModal();
    try h.app.store.chooseRemote("origin");
    try h.draw();
    try testing.expect(h.shows("⇅ other starting…"));
}

test "sync: a sync that can't start says why; an automatic one only in the badge" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const Fake = struct {
        var err: anyerror = error.ConcurrencyUnavailable;
        var calls: u32 = 0;
        fn start(_: *anyopaque, _: []const u8, _: sync_job.Kind, _: bool, _: bool) anyerror!void {
            calls += 1;
            return err;
        }
    };
    var context: u8 = 0;
    h.app.runner = .{
        .context = &context,
        .start = Fake.start,
        .merge = noMerge,
    };
    try h.press('y', .{});
    try testing.expect(h.app.state.sync.running == null);
    try testing.expect(h.shows("sync with origin couldn't start"));
    try testing.expect(h.shows("⇅ origin ⚠"));
    Fake.err = error.SyncRunning;
    try h.press('y', .{});
    try testing.expect(h.shows("a sync is running already"));

    // Automatic: quietly, and not again at the next tick.
    Fake.err = error.ConcurrencyUnavailable;
    h.app.state.info("", .{});
    try h.sim.configAdd("issue.autoSync", "5");
    try h.app.store.reload();
    const t0: i64 = 1_700_000_000;
    h.app.state.sync.last_at = 0;
    h.app.state.sync.auto_at = 0;
    h.app.tick(t0);
    const before = Fake.calls;
    h.app.tick(t0 + 5 * 60);
    try testing.expectEqual(before + 1, Fake.calls);
    h.app.tick(t0 + 5 * 60 + 15);
    try testing.expectEqual(before + 1, Fake.calls);
    try h.draw();
    try testing.expect(!h.shows("couldn't start"));
    try testing.expect(h.shows("⇅ origin ⚠"));
}

test "sync: a push the forge says you can't make asks whether to send through it" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const Fake = struct {
        var kinds: [4]sync_job.Kind = undefined;
        var calls: u32 = 0;
        fn start(
            _: *anyopaque,
            _: []const u8,
            kind: sync_job.Kind,
            _: bool,
            _: bool,
        ) anyerror!void {
            kinds[calls] = kind;
            calls += 1;
        }
    };
    var context: u8 = 0;
    h.app.runner = .{
        .context = &context,
        .start = Fake.start,
        .merge = noMerge,
    };
    try h.press('y', .{});
    var refused: sync_job.Summary = .{ .kind = .sync };
    refused.setRemote("origin");
    refused.fail("push to origin failed: permission denied", .{});
    refused.setOffer("Send your issues and comments to GitHub (acme/app) as @ada?", .{});
    h.app.syncDone(refused, 1_700_000_000);
    try h.draw();
    try testing.expect(h.app.state.modal.? == .confirm);
    try testing.expect(h.shows("as @ada?"));
    try testing.expect(h.shows("issue.origin.send"));

    // Don't send: remembered, nothing runs.
    h.app.state.modal.?.confirm.selected = 1;
    try h.press(K.enter, .{});
    const no = try h.sim.configGet(h.arena_state.allocator(), "issue.origin.send");
    try testing.expectEqualStrings("false", no.?);
    try testing.expectEqual(@as(u32, 1), Fake.calls);

    // Asked again (here by hand), Send: remembered, and it sends now.
    h.app.syncDone(refused, 1_700_000_010);
    try h.press(K.enter, .{});
    const yes = try h.sim.configGet(h.arena_state.allocator(), "issue.origin.send");
    try testing.expectEqualStrings("true", yes.?);
    try testing.expectEqual(@as(u32, 2), Fake.calls);
    try testing.expectEqual(sync_job.Kind.push, Fake.kinds[1]);
    // The local rules check is on.
    try testing.expect(h.app.store.live.policy != null);
}

test "sync: what wants a token asks for it, then runs again; as you, once a session" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const Fake = struct {
        var kinds: [4]sync_job.Kind = undefined;
        var calls: u32 = 0;
        fn start(
            _: *anyopaque,
            _: []const u8,
            kind: sync_job.Kind,
            _: bool,
            _: bool,
        ) anyerror!void {
            kinds[calls] = kind;
            calls += 1;
        }
    };
    Fake.calls = 0;
    var context: u8 = 0;
    h.app.runner = .{
        .context = &context,
        .start = Fake.start,
        .merge = noMerge,
    };
    var sign_in: FakeSignIn = .{ .h = h };
    sign_in.install();

    // Sending takes a token: the prompt, then the push again.
    try h.press('Y', .{});
    try h.press('p', .{});
    var refused: sync_job.Summary = .{ .kind = .push };
    refused.setRemote("origin");
    refused.fail("sending to GitHub takes your token", .{});
    refused.setSignIn(.github, "github.com", .send);
    h.app.syncDone(refused, 1_700_000_000);
    try h.draw();
    try testing.expect(h.app.state.modal.?.prompt.secret);
    try testing.expect(h.shows("Sign in to github.com"));
    try testing.expect(h.shows("sending to GitHub takes your token: paste a token"));
    const before = Fake.calls;
    try h.typeText("ghp_secret");
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("github.com", sign_in.host);
    try testing.expectEqual(before + 1, Fake.calls);
    try testing.expectEqual(sync_job.Kind.push, Fake.kinds[Fake.calls - 1]);

    // Not over a dialog with what the user typed: the message only.
    h.app.state.sync.running = null;
    try h.press('n', .{});
    h.app.syncDone(refused, 1_700_000_010);
    try testing.expect(h.app.state.modal.? != .prompt or !h.app.state.modal.?.prompt.secret);
    try h.press(K.escape, .{});

    // Not posted as you: said, and asked once a session.
    var as_you: sync_job.Summary = .{ .kind = .sync };
    as_you.setRemote("origin");
    as_you.setSignIn(.github, "github.com", .as_you);
    h.app.syncDone(as_you, 1_700_000_020);
    try h.draw();
    try testing.expect(h.app.state.modal.?.prompt.secret);
    try h.press(K.escape, .{});
    h.app.syncDone(as_you, 1_700_000_030);
    try h.draw();
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("not posted as you: no token for github.com"));
}

test "mirror: a forge that refuses the login asks for a token, then mirrors again" {
    const h = try Harness.createRemote();
    defer h.destroy();
    var fake: FakeMirror = .{};
    h.app.mirror_runner = .{ .context = &fake, .start = FakeMirror.start };
    var sign_in: FakeSignIn = .{ .h = h };
    sign_in.install();
    try h.press('Y', .{});
    h.app.state.modal.?.sync_panel.mirrors = true;
    try h.press('m', .{});
    try testing.expectEqual(@as(u32, 1), fake.started);
    var done: sync_job.Summary = .{};
    done.setSignIn(.forgejo, "codeberg.org", .mirror);
    h.app.mirrorDone(false, "mirrored, with failures: codeberg 0 in, 0 out", &done);
    try h.draw();
    try testing.expect(h.shows("Sign in to codeberg.org"));
    try testing.expect(h.shows("codeberg.org refused the mirror's login"));
    try h.typeText("tok");
    try h.press(K.enter, .{});
    // Refused: asked again; then taken, and the mirrors run again.
    try testing.expect(h.shows("codeberg.org refused the token"));
    try h.typeText("ghp_secret");
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(u32, 2), fake.started);
    try testing.expect(fake.remote == null);
}

test "sync: an automatic one that fails turns the badge red, and the panel says why" {
    const h = try Harness.createWorld(.{ .clones = &.{
        .{ .name = "local", .config = &.{.{ .key = "remote.origin.url", .value = "sim:nowhere" }} },
    } });
    defer h.destroy();
    try h.sim.configAdd("issue.autoSync", "5");
    try h.app.store.reload();
    const t0: i64 = 1_700_000_000;
    h.app.tick(t0);
    h.app.tick(t0 + 5 * 60);
    try h.draw();
    try testing.expect(!h.shows("failed"));
    try testing.expect(h.shows("⇅ origin ⚠"));
    try h.press('Y', .{});
    try testing.expect(h.shows("fetch and merge with origin failed"));
    // One that fails while the panel is open leaves it red too.
    try h.press('p', .{});
    try testing.expect(h.shows("push with origin failed"));
    try h.press(K.escape, .{});
    try testing.expect(h.shows("⇅ origin ⚠"));
    try h.press('Y', .{});
    try h.press(K.escape, .{});
    try testing.expect(h.shows("⇅ origin ✓"));
}

test "sync: a remote that couldn't be read says why" {
    const h = try Harness.createRemote();
    defer h.destroy();
    h.app.store.snap.remote = .{
        .remotes = &.{"origin"},
        .problem = "git config issue.remote: no such remote",
    };
    try h.draw();
    try testing.expect(h.shows("⇅ remote ⚠"));
    try h.press('y', .{});
    try testing.expect(h.shows("git config issue.remote: no such remote"));
}

test "sync panel: the remote's problem outlives the snapshot it came from" {
    const h = try Harness.createRemote();
    defer h.destroy();
    var problem = "can't tell what isn't pushed".*;
    h.app.store.snap.remote = .{ .name = "origin", .remotes = &.{"origin"}, .problem = &problem };
    try h.press('Y', .{});
    try testing.expect(h.app.state.modal.? == .sync_panel);
    // As a reload freeing the old snapshot's arena would.
    @memset(&problem, 'x');
    h.app.store.snap.remote = .{ .name = "origin", .remotes = &.{"origin"} };
    try h.draw();
    try testing.expect(h.shows("can't tell what isn't pushed"));
}

test "sync: leaving the timeline to quit asks first while one runs" {
    const h = try Harness.createRemote();
    defer h.destroy();
    h.app.state.sync.running = .merge;
    h.app.state.sync.setRunningRemote("origin");
    try testing.expect(h.app.perform(.{ .leave_timeline = .{ .apply = false, .then = .quit } }));
    try h.draw();
    try testing.expect(h.shows("a fetch and merge with origin is running: q again quits"));
    try testing.expect(!h.app.perform(.{ .leave_timeline = .{ .apply = false, .then = .quit } }));
}

test "sync panel: X-Milestone-Mode conflicts open the milestone field" {
    const A = App(GitSim);
    try testing.expectEqual(modal.Field.milestone, A.fieldOf(.{ .field = "X-Milestone-Mode" }).?);
}

test "timeline: keep or drop a stale milestone without losing other draft edits" {
    const Status = issuez.format.fields.MilestoneStatus;
    for ([_]Status{ .open, .completed, .retired }) |status| {
        for ([_]u21{ 'r', 'X' }) |key| {
            const h = try Harness.create();
            defer h.destroy();
            const st = &h.app.store;
            const id = try st.createMilestone(.{ .name = "v1", .due = .parse("2023-11-30") });
            const issue = try st.create(.{ .title = "Work" });
            try st.edit(issue.slice(), .{ .start_date = date("2023-11-14") });
            try h.press('4', .{});
            try h.press('E', .{});
            try h.press('l', .{}); // The milestone's due date.
            h.app.state.timeline.selected_key = .{ .issue = .{ .id = issue } };
            try h.draw();
            try h.press('l', .{}); // An independent issue edit.
            try testing.expectEqual(@as(usize, 2), h.app.state.timeline.changes());
            try st.editMilestone(id.slice(), .{ .name = "Renamed elsewhere", .status = status });
            // Even without group rows, applying selects the stale milestone.
            h.app.state.timeline.grouping = .none;
            try h.draw();
            try h.press('s', .{ .ctrl = true });
            try testing.expect(h.shows("r keeps your change"));
            const t = &h.app.state.timeline;
            try testing.expectEqual(timeline_view.Row.Kind.group, t.rows[t.selected].kind);
            try testing.expect(t.groups[t.rows[t.selected].group].scope.id.eql(id.slice()));
            try h.press(key, .{});
            try testing.expectEqual(@as(usize, 0), t.plan.?.stale.len);
            try testing.expectEqual(@as(usize, 1), t.plan.?.issues.len);
            try testing.expectEqual(@as(usize, if (key == 'r') 1 else 0), t.plan.?.milestones.len);
            try h.press('s', .{ .ctrl = true });
            try h.press(K.enter, .{});
            try testing.expect(!t.editing);
            const m = h.snap().milestones[h.snap().findMilestone(id.slice()).?];
            try testing.expectEqualStrings("Renamed elsewhere", m.name);
            try testing.expectEqual(status, m.status);
            const due = if (key == 'r') "2023-12-01" else "2023-11-30";
            try testing.expect(m.due.?.eql(D.parse(due).?));
            const i = h.snap().find(issue.slice()).?;
            const start = D.parse("2023-11-15").?;
            try testing.expect(h.snap().issues[i].start_date.?.eql(start));
        }
    }
}

test "external pushes refresh the badge and unpushed filter without moving issues" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "One" });
    try h.press('/', .{});
    try h.typeText("is:unpushed");
    try h.press(K.enter, .{});
    try testing.expect(h.snap().remote.isUnpushed(id.slice()));
    try testing.expectEqual(@as(usize, 1), h.app.state.list.rows.len);
    const generation = h.app.store.generation;
    _ = try issuez.Sync(GitSim).init(&h.sim).push(h.arena_state.allocator(), "origin", .{});
    h.app.changedElsewhere(false);
    try h.draw();
    try testing.expect(h.app.store.generation != generation);
    try testing.expect(!h.snap().remote.isUnpushed(id.slice()));
    try testing.expectEqual(@as(usize, 0), h.app.state.list.rows.len);
    try testing.expect(h.shows("origin ✓"));
    // Unchanged records do not trigger another reload.
    try testing.expect(try h.app.store.reloadIfChanged(false) == null);
}

test "star notice: not at start, shown once checked, a click stars, gone untouched" {
    const h = try Harness.create();
    defer h.destroy();
    const Fake = struct {
        var checks: u32 = 0;
        var stars: u32 = 0;
        var with_gh: bool = false;
        var declines: u32 = 0;
        fn check(_: *anyopaque) anyerror!void {
            checks += 1;
        }
        fn star(_: *anyopaque, gh: bool) anyerror!void {
            stars += 1;
            with_gh = gh;
        }
        fn decline(_: *anyopaque) void {
            declines += 1;
        }
    };
    var context: u8 = 0;
    h.app.star_runner = .{
        .context = &context,
        .check = Fake.check,
        .star = Fake.star,
        .decline = Fake.decline,
    };
    const t0: i64 = 1_700_000_000;
    h.app.tick(t0);
    h.app.tick(t0 + (star.Timing{}).session_s - 1);
    try testing.expectEqual(@as(u32, 0), Fake.checks);
    h.app.tick(t0 + (star.Timing{}).session_s);
    try testing.expectEqual(@as(u32, 1), Fake.checks);
    // Once a session.
    h.app.tick(t0 + (star.Timing{}).session_s + 15);
    try testing.expectEqual(@as(u32, 1), Fake.checks);
    try h.draw();
    try testing.expect(!h.shows("Like git issue?"));

    h.app.starChecked(.ask_gh, t0 + (star.Timing{}).session_s);
    try h.draw();
    try testing.expect(h.shows("★ Like git issue?"));
    // Not over a dialog.
    try h.press('?', .{});
    try testing.expect(!h.shows("Like git issue?"));
    try h.press(K.escape, .{});
    try testing.expect(h.shows("Like git issue?"));
    try h.click(.{ .star = .star });
    try testing.expectEqual(@as(u32, 1), Fake.stars);
    try testing.expect(Fake.with_gh);
    try testing.expect(h.shows("Starring…"));
    h.app.starDone(.starred);
    try h.draw();
    try testing.expect(!h.shows("Like git issue?"));
    try testing.expect(h.shows("thank you!"));

    // Shown, then left alone: it goes after a while, saying nothing.
    h.app.state.star = .{ .phase = .checking };
    h.app.starChecked(.ask_browser, t0);
    try h.draw();
    try testing.expect(h.shows("Star it on GitHub ↗"));
    h.app.tick(t0 + (star.Timing{}).visible_s);
    try h.draw();
    try testing.expect(!h.shows("Like git issue?"));

    // Never: written down.
    h.app.state.star = .{ .phase = .checking };
    h.app.starChecked(.ask_browser, t0);
    try h.draw();
    try h.click(.{ .star = .never });
    try testing.expectEqual(@as(u32, 1), Fake.declines);
    try testing.expect(!h.shows("Like git issue?"));
    try testing.expectEqual(star.Ui.Phase.off, h.app.state.star.phase);

    // With the keyboard: `!` only while it shows; Esc leaves it be.
    try h.press('!', .{});
    try testing.expect(h.app.state.modal == null);
    h.app.state.star = .{ .phase = .checking };
    h.app.starChecked(.ask_browser, t0);
    try h.draw();
    try h.press('!', .{});
    try testing.expect(h.shows("Star git issue on GitHub"));
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("Like git issue?"));
    try h.press('!', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expectEqual(@as(u32, 2), Fake.stars);
    try testing.expect(!Fake.with_gh);
    try testing.expect(h.shows("Starring…"));

    // The dialog open past the notice's time: Never still counts.
    h.app.state.star = .{ .phase = .checking };
    h.app.starChecked(.ask_browser, t0);
    try h.draw();
    try h.press('!', .{});
    h.app.tick(t0 + (star.Timing{}).visible_s + 60);
    try testing.expectEqual(star.Ui.Phase.shown, h.app.state.star.phase);
    try h.press('n', .{});
    try testing.expectEqual(@as(u32, 2), Fake.declines);
    try testing.expect(h.app.state.modal == null);
}

/// The state file's views and templates, in memory.
const MemoryStore = struct {
    arena: std.heap.ArenaAllocator,
    state: user_state.State = .{},

    fn store(m: *MemoryStore) App(GitSim).ViewsStore {
        return .{ .context = m, .save = save, .templates = templates, .set_template = setTemplate };
    }

    fn save(context: *anyopaque, views: []const custom_view.Saved) bool {
        const m: *MemoryStore = @ptrCast(@alignCast(context));
        const a = m.arena.allocator();
        const owned = dupeViews(a, views);
        m.state = user_state.withViews(a, m.state, "/repo/.git", owned) catch return false;
        return true;
    }

    fn templates(context: *anyopaque, _: std.mem.Allocator) ?[]const user_state.Template {
        const m: *MemoryStore = @ptrCast(@alignCast(context));
        return m.state.templates;
    }

    fn setTemplate(context: *anyopaque, name: []const u8, views: ?[]const custom_view.Saved) bool {
        const m: *MemoryStore = @ptrCast(@alignCast(context));
        const a = m.arena.allocator();
        const owned = if (views) |v| dupeViews(a, v) else null;
        const n = a.dupe(u8, name) catch return false;
        m.state = user_state.withTemplate(a, m.state, n, owned) catch return false;
        return true;
    }

    /// Their strings are the views'; those go with the next input.
    fn dupeViews(a: std.mem.Allocator, views: []const custom_view.Saved) []const custom_view.Saved {
        const out = a.alloc(custom_view.Saved, views.len) catch return &.{};
        for (views, out) |v, *o| {
            o.* = v;
            o.name = a.dupe(u8, v.name) catch "";
            o.filter = a.dupe(u8, v.filter) catch "";
            o.view = a.dupe(u8, v.view) catch "";
            o.scope = a.dupe(u8, v.scope) catch "";
            o.sort = a.dupe(u8, v.sort) catch "";
        }
        return out;
    }

    fn noTemplates(_: *anyopaque, _: std.mem.Allocator) ?[]const user_state.Template {
        return &.{};
    }

    fn refuse(_: *anyopaque, _: []const u8, _: ?[]const custom_view.Saved) bool {
        return false;
    }
};

test "templates: views saved under a name, loaded elsewhere in place of others, deleted" {
    const h = try Harness.create();
    defer h.destroy();
    var mem: MemoryStore = .{ .arena = .init(testing.allocator) };
    defer mem.arena.deinit();
    h.app.views_store = mem.store();
    const s = &h.app.state;

    // Nothing to save yet.
    try h.press('t', .{ .ctrl = true });
    try testing.expect(h.shows("Templates of views"));
    try h.press(K.enter, .{});
    try testing.expect(h.shows("no views of yours to save yet"));
    try h.press(K.escape, .{});

    _ = try custom_view.load(s, &.{
        .{ .name = "Bugs", .key = 5, .filter = "label:bug" },
        .{ .name = "Board", .key = 6, .view = "board" },
    });
    try h.draw();
    try testing.expect(h.shows("+ View   ☰"));
    try h.click(.{ .command = .templates });
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Save these views as a template"));
    try h.typeText("Triage");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("template Triage saved: 2 views"));
    try testing.expectEqual(2, user_state.findTemplate(mem.state.templates, "Triage").?.views.len);
    // The same name again asks first.
    try h.press('t', .{ .ctrl = true });
    try h.press(K.enter, .{});
    try h.typeText("Triage");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Replace this template"));
    try h.press(K.escape, .{});

    // Another set of views here; loading Triage asks, then replaces them.
    _ = try custom_view.load(s, &.{.{ .name = "Other", .key = 9 }});
    try h.press('9', .{});
    try testing.expectEqual(@as(?u8, 4), s.custom);
    try h.press('t', .{ .ctrl = true });
    try h.press(K.down, .{});
    try testing.expect(h.shows("Load Triage  2 views"));
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Load this template"));
    try h.press('L', .{});
    try testing.expect(h.shows("template Triage loaded: 2 views"));
    try testing.expect(s.custom == null);
    try testing.expect(s.views[4] == null);
    try testing.expectEqualStrings("Bugs", s.views[0].?.name);
    try testing.expectEqual(2, user_state.viewsOf(mem.state, "/repo/.git").len);

    // Deleted, after asking.
    try h.press('t', .{ .ctrl = true });
    try h.press(K.down, .{});
    try h.press(K.down, .{});
    try testing.expect(h.shows("Delete Triage"));
    try h.press(K.enter, .{});
    try h.press('D', .{});
    try testing.expect(user_state.findTemplate(mem.state.templates, "Triage") == null);
    try testing.expect(h.shows("template Triage deleted"));
}

test "custom views: saved from a default view, on their key, kept apart from it" {
    const h = try Harness.create();
    defer h.destroy();
    const Fake = struct {
        var saves: u32 = 0;
        var ok: bool = true;
        var last: [custom_view.max]?custom_view.Saved = @splat(null);
        var names: [custom_view.max][custom_view.max_name]u8 = undefined;
        fn save(_: *anyopaque, views: []const custom_view.Saved) bool {
            saves += 1;
            last = @splat(null);
            for (views, 0..) |v, n| {
                @memcpy(names[n][0..v.name.len], v.name);
                last[n] = v;
                last[n].?.name = names[n][0..v.name.len];
            }
            return ok;
        }
    };
    var context: u8 = 0;
    h.app.views_store = .{
        .context = &context,
        .save = Fake.save,
        .templates = MemoryStore.noTemplates,
        .set_template = MemoryStore.refuse,
    };
    _ = try h.app.store.create(.{ .title = "Alpha", .labels = &.{"ui"}, .priority = .low });
    _ = try h.app.store.create(.{ .title = "Beta", .labels = &.{"ui"}, .priority = .critical });
    _ = try h.app.store.create(.{ .title = "Gamma" });
    try h.draw();
    const s = &h.app.state;

    // A key without a view says how to make one.
    try h.press('5', .{});
    try testing.expect(h.shows("no view on 5"));

    // The list filtered and sorted, saved as 5.
    try h.press('/', .{});
    try h.typeText("label:ui");
    try h.press(K.enter, .{});
    try h.click(.{ .sort = .priority });
    try testing.expect(h.shows("p Patches   + View"));
    try h.click(.{ .command = .save_view });
    try testing.expect(h.shows("Save this view"));
    try h.typeText("UI work");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Key for UI work"));
    try testing.expect(h.shows("5  free"));
    try h.press(K.enter, .{});
    try testing.expect(s.modal == null);
    try testing.expect(h.shows("view UI work saved: 5 shows it, F shares it"));
    try testing.expectEqual(@as(u32, 1), Fake.saves);
    try testing.expectEqualStrings("UI work", Fake.last[0].?.name);
    try testing.expectEqualStrings("label:ui", Fake.last[0].?.filter);
    try testing.expectEqualStrings("priority", Fake.last[0].?.sort);
    try testing.expectEqual(@as(?u8, 5), Fake.last[0].?.key);
    try testing.expect(h.shows("5 UI work  ×   + View"));
    try testing.expectEqual(@as(?u8, 0), s.custom);

    // The default list gets its own back; 5 shows the view again.
    // Saved from it, the list kept what it had.
    try h.press('1', .{});
    try testing.expect(s.custom == null);
    try testing.expectEqualStrings("label:ui", s.search.text());
    try h.press('/', .{});
    try h.press(K.escape, .{});
    try h.typeText("Gamma");
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(usize, 1), s.list.rows.len);
    try h.press('5', .{});
    try testing.expectEqualStrings("label:ui", s.search.text());
    try testing.expectEqual(@as(usize, 2), s.list.rows.len);
    try testing.expectEqualStrings("Beta", h.snap().issues[s.list.rows[0].issue].title);
    // Changed in the view, then its key again: as saved.
    try h.press('S', .{});
    try h.press('5', .{});
    try testing.expect(!s.query.reverse);
    // The board leaves it, and has the list's own filter.
    try h.press('2', .{});
    try testing.expectEqualStrings("Gamma", s.search.text());
    try h.press('1', .{});
    try testing.expectEqualStrings("Gamma", s.search.text());
    // A click on its tab shows it too; an issue opened from it goes back to it.
    try h.click(.{ .custom_view = 0 });
    try testing.expectEqualStrings("label:ui", s.search.text());
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.detail, s.view);
    // Not where nothing can be saved.
    try testing.expect(!h.shows("+ View"));
    try h.press(K.escape, .{});
    try testing.expectEqual(ui.View.list, s.view);
    try testing.expectEqual(@as(?u8, 0), s.custom);

    // The milestones view as 0; saving again offers the view's own name and key.
    try h.press('3', .{});
    try h.click(.{ .ms_scope = .all });
    try h.press('V', .{});
    try h.typeText("All milestones");
    try h.press(K.enter, .{});
    try h.press('0', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(u32, 2), Fake.saves);
    try testing.expectEqualStrings("milestones", Fake.last[1].?.view);
    try testing.expectEqualStrings("all", Fake.last[1].?.scope);
    try h.click(.{ .ms_scope = .open });
    try h.press('3', .{});
    try testing.expectEqual(milestone_filter.Scope.all, s.ms_query.scope);
    try h.click(.{ .ms_scope = .retired });
    try h.press('0', .{});
    try testing.expectEqual(ui.View.milestones, s.view);
    try testing.expectEqual(milestone_filter.Scope.all, s.ms_query.scope);
    try h.press('V', .{});
    try testing.expect(h.shows("All milestones"));
    try h.press(K.enter, .{});
    try testing.expect(h.shows("0  All milestones, replaced"));
    try h.press(K.escape, .{});

    // X deletes the one shown, not a default one; then the default's are back.
    try h.press('1', .{});
    try h.press('X', .{});
    try testing.expect(h.shows("this is a default one"));
    try h.press('5', .{});
    try testing.expect(h.shows("5 UI work  ×"));
    try testing.expect(!h.shows("0 All milestones  ×"));
    try h.click(.{ .command = .delete_view });
    try testing.expect(h.shows("Delete this view"));
    try h.press(K.escape, .{});
    try testing.expect(s.views[0] != null);
    try h.press('X', .{});
    try testing.expect(h.shows("Delete this view"));
    try h.press('D', .{});
    try testing.expect(s.views[0] == null);
    try testing.expect(s.custom == null);
    try testing.expectEqualStrings("Gamma", s.search.text());
    try testing.expectEqual(@as(u32, 3), Fake.saves);
    try testing.expect(Fake.last[0] != null and Fake.last[1] == null);
    try testing.expect(!h.shows("5 UI work"));

    // When the file can't be written, the view is kept for the session and it says so.
    Fake.ok = false;
    try h.press('V', .{});
    try h.typeText("Mine");
    try h.press(K.enter, .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("for this session only"));
    try testing.expect(s.views[0] != null);
}

test "custom views: back from a long way keeps the view on its base" {
    const h = try Harness.create();
    defer h.destroy();
    const id = try h.app.store.create(.{ .title = "Alpha" });
    try h.draw();
    const s = &h.app.state;
    _ = try custom_view.load(s, &.{.{ .name = "B", .key = 5, .view = "board" }});
    try h.press('5', .{});
    try testing.expectEqual(ui.View.board, s.view);
    // More issues and milestones than the way back holds.
    for (0..10) |_| {
        s.openIssue(id.slice());
        s.openMilestone(.none);
    }
    for (0..30) |_| s.back();
    try h.draw();
    try testing.expectEqual(ui.View.board, s.view);
    try testing.expect(s.custom != null);
    // Saving from here saves the view shown (it crashed when back fell
    // through to another tab with the view still set).
    try h.press('V', .{});
    try h.typeText("X");
    try h.press(K.enter, .{});
    try h.press(K.enter, .{});
}

test "custom views: a template's count leaves out what it skips; 4 leaves a timeline view" {
    const h = try Harness.create();
    defer h.destroy();
    const s = &h.app.state;
    try testing.expectEqual(1, try custom_view.load(s, &.{
        .{ .name = "Late", .key = 6, .view = "timeline" },
        .{ .name = "Taken", .key = 6 },
        .{ .name = "Newer", .key = 7, .view = "gantt" },
    }));
    try h.draw();
    try h.press('6', .{});
    try testing.expectEqual(ui.View.timeline, s.view);
    try testing.expect(s.custom != null);
    // As the dialog for timeline changes does after Discard, on 4.
    _ = h.app.perform(.{ .leave_timeline = .{ .apply = false, .then = .{ .view = .timeline } } });
    try testing.expectEqual(ui.View.timeline, s.view);
    try testing.expect(s.custom == null);
}

test "custom views: many give way to the sync badge and the buttons" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const s = &h.app.state;
    var saved: [custom_view.max]custom_view.Saved = undefined;
    for (&saved, 0..) |*v, n| {
        v.* = .{ .name = "A rather long view name", .key = custom_view.keys[n] - '0' };
    }
    _ = try custom_view.load(s, &saved);
    try h.draw();
    try testing.expect(h.shows("5 A rather long view name"));
    try testing.expect(!h.shows("0 A rather long view name"));
    try testing.expect(h.shows("…"));
    try testing.expect(h.shows("⇅ origin"));
    try testing.expect(h.shows("+ New"));
}

test "custom views: a name is checked; a timeline draft holds the key back" {
    const h = try Harness.create();
    defer h.destroy();
    const s = &h.app.state;
    _ = try custom_view.load(s, &.{
        .{ .name = "Late", .key = 6, .view = "timeline", .scope = "all" },
    });
    try h.draw();
    try testing.expect(h.shows("6 Late"));

    try h.press('V', .{});
    try h.typeText("   ");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("one line of at most 32 bytes"));
    try h.press(K.escape, .{});

    const id = try h.app.store.create(.{ .title = "Dated" });
    try h.setDates(id.slice(), "2023-11-13", "2023-11-17");
    try h.press('4', .{});
    try h.press('j', .{});
    try h.press('E', .{});
    try testing.expect(s.timeline.editing);
    try h.press('>', .{});
    try testing.expectEqual(@as(usize, 1), s.timeline.changes());
    try h.press('6', .{});
    // Asked first: leaving would lose the change.
    try testing.expect(s.modal != null and s.modal.? == .confirm);
    try testing.expect(s.custom == null);
    try h.press('D', .{});
    try testing.expectEqual(@as(?u8, 1), s.custom);
    try testing.expectEqual(filter.Scope.all, s.tl_query.scope);
    try h.press('4', .{});
    try testing.expectEqual(filter.Scope.open, s.tl_query.scope);
    try testing.expectEqual(filter.SortKey.start, s.tl_query.key);
}

/// Imports on the simulator, from a fake source, posting back at once as
/// the TUI's worker does when its task ends.
const InlineImport = struct {
    const import_job = @import("import_job.zig");
    const FakeSource = issuez.import.FakeSource;
    const Job = import_job.Job(GitSim, FakeSource);

    h: *Harness,
    source: FakeSource,
    job: ?Job = null,
    plans: u32 = 0,
    last_source: []const u8 = "",

    fn install(self: *InlineImport) void {
        self.h.app.import_runner = .{ .context = self, .plan = plan, .apply = apply };
    }

    fn plan(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *InlineImport = @ptrCast(@alignCast(context));
        _ = try import_job.parseSource(self.h.arena_state.allocator(), text);
        self.last_source = try self.h.arena_state.allocator().dupe(u8, text);
        self.plans += 1;
        const a = self.h.arena_state.allocator();
        self.job = .init(self.h.app.store.repo(), &self.source);
        var summary: import_job.Summary = .{};
        const rows = self.job.?.planRows(a, &summary) orelse return self.h.app.importDone(summary);
        const items: u32 = @intCast(self.job.?.plan.?.items.len);
        self.h.app.importPlanned(summary.source(), rows, items);
    }

    fn apply(context: *anyopaque, selected: []const bool) anyerror!void {
        const self: *InlineImport = @ptrCast(@alignCast(context));
        const summary = self.job.?.apply(self.h.arena_state.allocator(), selected);
        self.h.app.importDone(summary);
    }
};

const import_t0: issuez.import.contract.Time = .{ .seconds = 1_600_000_000 };
const import_octocat: issuez.import.contract.User = .{
    .login = "octocat",
    .id = 1,
    .name = "Octo",
};
const import_issues = [_]issuez.import.contract.Issue{
    .{ .number = 1, .title = "Crash on start", .author = import_octocat, .created = import_t0 },
    .{
        .number = 2,
        .title = "Old idea",
        .author = import_octocat,
        .created = import_t0,
        .state = .closed,
        .closed = import_t0,
    },
    .{ .number = 3, .title = "Dark mode", .author = import_octocat, .created = import_t0 },
};

test "import: pick from the plan, then again adds nothing" {
    const h = try Harness.createWorld(.{ .clones = &.{.{
        .name = "local",
        .config = &.{.{ .key = "remote.origin.url", .value = "git@github.com:octo/demo.git" }},
    }} });
    defer h.destroy();
    var runner: InlineImport = .{ .h = h, .source = .{ .issue_list = &import_issues } };
    runner.install();

    try h.press('I', .{});
    const m = &h.app.state.modal.?;
    try testing.expectEqualStrings("github:octo/demo", m.prompt.input.text());
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(u32, 1), runner.plans);
    // Open ones are marked, the closed one isn't.
    try testing.expect(h.shows("Import from github:octo/demo"));
    try testing.expect(h.shows("#1 Crash on start"));
    try testing.expect(h.shows("2 marked"));
    const p = &h.app.state.modal.?.picker;
    try testing.expectEqual(@as(usize, 3), p.items.len);
    try testing.expect(p.items[0].marked and !p.items[1].marked and p.items[2].marked);
    // Not #3 either.
    try h.press(K.down, .{});
    try h.press(K.down, .{});
    try h.press(K.tab, .{});
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("imported 1, updated 0 from github:octo/demo"));
    try testing.expect(h.byTitle("Crash on start") != null);
    try testing.expect(h.byTitle("Dark mode") == null);
    try testing.expect(h.shows("Crash on start"));

    // The rest, later; what is there already isn't offered.
    try h.press('I', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("1 up to date"));
    try testing.expectEqual(@as(usize, 2), h.app.state.modal.?.picker.items.len);
    try h.press(K.escape, .{});
    try h.press(K.escape, .{});
    try testing.expect(h.app.state.modal == null);
}

test "import: a source that fails says why" {
    const h = try Harness.create();
    defer h.destroy();
    var runner: InlineImport = .{ .h = h, .source = .{ .check_error = error.NotSignedIn } };
    runner.install();
    try h.press('I', .{});
    try testing.expectEqualStrings("", h.app.state.modal.?.prompt.input.text());
    try h.typeText("gitlab:a/b");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("the repository's URL, or github:owner/repo"));
    try testing.expect(h.app.state.modal != null);
    for (0..10) |_| try h.press(K.backspace, .{});
    try h.typeText("github:a/b");
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("import from github:octo/demo failed: fake: sign in"));
}

/// Signs in inline: takes the token if it is `good`, else the forge
/// refuses it; and stops `clears`'s error, as a saved token would.
const FakeSignIn = struct {
    h: *Harness,
    good: []const u8 = "ghp_secret",
    clears: ?*@FieldType(issuez.import.FakeSource, "check_error") = null,
    tokens: u32 = 0,
    host: []const u8 = "",

    fn install(self: *FakeSignIn) void {
        self.h.app.sign_in_runner = .{ .context = self, .start = start };
    }

    fn start(
        context: *anyopaque,
        forge: issuez.import.contract.Forge,
        host: []const u8,
        token: []const u8,
    ) anyerror!void {
        const self: *FakeSignIn = @ptrCast(@alignCast(context));
        self.tokens += 1;
        self.host = try self.h.arena_state.allocator().dupe(u8, host);
        const good = std.mem.eql(u8, token, self.good);
        if (good) if (self.clears) |c| {
            c.* = null;
        };
        self.h.app.signedIn(.{
            .forge = forge,
            .host = self.host,
            .outcome = if (good) .{ .saved = "ada" } else .refused,
        });
    }
};

test "import: refused, a token prompt signs in and reads again" {
    const h = try Harness.create();
    defer h.destroy();
    var runner: InlineImport = .{
        .h = h,
        .source = .{ .check_error = error.NotSignedIn, .issue_list = &import_issues },
    };
    runner.install();
    var sign_in: FakeSignIn = .{ .h = h, .clears = &runner.source.check_error };
    sign_in.install();
    try h.press('I', .{});
    try h.typeText("github:a/b");
    try h.press(K.enter, .{});
    const m = &h.app.state.modal.?;
    try testing.expect(m.* == .prompt and m.prompt.secret);
    try testing.expect(h.shows("Sign in to github.com"));
    try testing.expect(h.shows("settings/tokens/new"));
    // Refused: asked again.
    try h.typeText("wrong");
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal.?.prompt.secret);
    try testing.expect(h.shows("github.com refused the token"));
    try h.typeText("ghp_secret");
    try testing.expect(!h.shows("ghp_secret"));
    try testing.expect(h.shows("••••"));
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(u32, 2), sign_in.tokens);
    try testing.expectEqualStrings("github.com", sign_in.host);
    try testing.expectEqual(@as(u32, 2), runner.plans);
    try testing.expect(h.shows("#1 Crash on start"));
}

test "import: without a runner, I says so" {
    const h = try Harness.create();
    defer h.destroy();
    try h.press('I', .{});
    try testing.expect(h.app.state.modal == null);
    try testing.expect(h.shows("importing isn't available here"));
}

const FakeMirror = struct {
    started: u32 = 0,

    remote: ?[]const u8 = null,

    fn start(context: *anyopaque, remote: ?[]const u8) anyerror!void {
        const m: *FakeMirror = @ptrCast(@alignCast(context));
        m.started += 1;
        m.remote = remote;
    }
};

test "forge IDs: in the list, on cards and in the detail; shown or hidden per forge (F, v)" {
    const local: GitSim.World.Clone = .{ .name = "local" };
    const h = try Harness.createWorld(.{ .seed = 7, .clones = &.{local}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" ++
            "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n",
    }} });
    defer h.destroy();
    const a = h.arena_state.allocator();
    const repo = issuez.Repo(GitSim).init(&h.sim);
    const created = try repo.create(a, .{ .title = "Mirrored" }, .{});
    _ = try repo.recordExport(a, created.id, .{
        .forge = "GitHub",
        .number = 40,
        .what = .{ .issue = "github:acme/app#40" },
    }, .{});
    _ = try repo.recordExport(a, created.id, .{
        .forge = "Codeberg",
        .number = 7,
        .what = .{ .issue = "forgejo:acme/app#7" },
    }, .{});
    h.app.loadTeamViews();
    try h.app.store.reload();
    try h.draw();
    // The list: a Forge column, the alias or the name.
    try testing.expect(h.shows("Forge"));
    try testing.expect(h.shows("gh#40 codeberg#7"));
    // F: each forge has a "show IDs" box; v, or a click on it, toggles it.
    try h.press('F', .{});
    try testing.expect(h.shows("[x] show IDs"));
    try testing.expect(h.shows("Show IDs  v"));
    // The boxes line up, whatever the names' lengths.
    var box_x: ?u16 = null;
    var boxes: u32 = 0;
    for (h.app.state.hits.items.items) |x| {
        const o = switch (x.target) {
            .modal => |m| if (m == .option) m.option else continue,
            else => continue,
        };
        if (o.field != @import("mirror_setup.zig").checkbox_field) continue;
        if (box_x) |bx| try testing.expectEqual(bx, x.x) else box_x = x.x;
        boxes += 1;
    }
    try testing.expectEqual(@as(u32, 2), boxes);
    h.app.state.modal.?.mirror_setup.select(.{ .mirror = "codeberg" });
    try h.press('v', .{});
    try testing.expect(h.shows("[ ] show IDs"));
    try testing.expect(h.shows("github (gh)"));
    _ = h.app.state.takeHiddenForges().?;
    const setup = h.app.state.modal.?.mirror_setup;
    const row: u8 = @intCast(setup.selected);
    try h.click(.option(@import("mirror_setup.zig").checkbox_field, row));
    try testing.expect(!h.shows("[ ] show IDs"));
    try h.click(.option(@import("mirror_setup.zig").checkbox_field, row));
    try testing.expect(h.shows("[ ] show IDs"));
    const hidden = h.app.state.takeHiddenForges().?;
    try testing.expectEqual(@as(usize, 1), hidden.len);
    try testing.expectEqualStrings("codeberg", hidden[0]);
    try h.press(K.escape, .{});
    try h.draw();
    try testing.expect(h.shows("gh#40"));
    try testing.expect(!h.shows("codeberg#7"));
    // On the board's card too.
    try h.press('2', .{});
    try testing.expect(h.shows("gh#40"));
    try testing.expect(!h.shows("codeberg#7"));
    // The issue itself names every forge's.
    try h.press('1', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.detail, h.app.state.view);
    try testing.expect(h.shows("gh#40"));
    try testing.expect(h.shows("codeberg#7"));
    // F, ⏎ on codeberg, its alias: .gitissuez says so, and the IDs show it.
    try h.press(K.escape, .{});
    try h.press('F', .{});
    h.app.state.modal.?.mirror_setup.select(.{ .mirror = "codeberg" });
    try h.press(K.enter, .{});
    h.app.state.modal.?.menu.selected = 3;
    try h.press(K.enter, .{});
    try h.typeText("cb");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("codeberg (cb)"));
    const file = h.sim.readFile(".gitissuez").?;
    try testing.expect(std.mem.indexOf(u8, file, "alias = cb") != null);
    try testing.expectEqualStrings("cb", h.app.state.forges[1].label());
}

test "forge IDs: the column fits the rows in view; hidden mirrors gone are dropped" {
    const local: GitSim.World.Clone = .{ .name = "local" };
    const h = try Harness.createWorld(.{ .seed = 7, .clones = &.{local}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" ++
            "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n",
    }} });
    defer h.destroy();
    const a = h.arena_state.allocator();
    const repo = issuez.Repo(GitSim).init(&h.sim);
    const created = try repo.create(a, .{ .title = "Mirrored" }, .{});
    h.app.loadTeamViews();
    try h.app.store.reload();
    try h.draw();
    // No row has an ID: no column.
    try testing.expect(!h.shows("Forge"));
    _ = try repo.recordExport(a, created.id, .{
        .forge = "GitHub",
        .number = 40,
        .what = .{ .issue = "github:acme/app#40" },
    }, .{});
    try h.app.store.reload();
    try h.draw();
    try testing.expect(h.shows("Forge"));
    try testing.expect(h.shows("gh#40 "));
    // A hidden mirror .gitissuez no longer has goes when it is read.
    const hidden = [_][]const u8{ "gone", "codeberg" };
    try h.app.state.setForges(h.app.state.forges, &hidden);
    try testing.expect(h.app.state.takeHiddenForges() == null);
    h.app.loadTeamViews();
    const kept = h.app.state.takeHiddenForges().?;
    try testing.expectEqual(@as(usize, 1), kept.len);
    try testing.expectEqualStrings("codeberg", kept[0]);
    // All there: nothing to save.
    h.app.loadTeamViews();
    try testing.expect(h.app.state.takeHiddenForges() == null);
}

test "forges: one forge's actions: no Make it the default, its URL" {
    const local: GitSim.World.Clone = .{ .name = "local" };
    const h = try Harness.createWorld(.{ .seed = 7, .clones = &.{local}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[mirror \"github\"]\n\turl = github:acme/app\n",
    }} });
    defer h.destroy();
    h.app.loadTeamViews();
    try h.press('F', .{});
    h.app.state.modal.?.mirror_setup.select(.{ .mirror = "github" });
    try h.press(K.enter, .{});
    try testing.expect(h.app.state.modal.? == .menu);
    try testing.expect(!h.shows("Make it the default"));
    try testing.expect(!h.shows("The default: issues go there"));
    try testing.expect(h.shows("Change its URL…"));
    try testing.expect(h.shows("Trust it in this clone"));
}

test "sync panel: the mirrors of .gitissuez, and m runs them" {
    const h = try Harness.createWorld(.{ .seed = 5, .clones = &.{
        .{ .name = "local", .config = &.{
            .{ .key = "remote.origin.url", .value = "sim:hub" },
            .{ .key = "issue.mirror.codeberg.trusted", .value = "forgejo:codeberg.org/acme/app" },
        } },
        .{ .name = "hub" },
    }, .files = &.{.{
        .path = ".gitissuez",
        .data = "[mirrors]\n\tdefault = github\n[mirror \"github\"]\n\turl = github:acme/app\n" ++
            "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n",
    }} });
    defer h.destroy();
    var fake: FakeMirror = .{};
    h.app.mirror_runner = .{ .context = &fake, .start = FakeMirror.start };
    try h.press('Y', .{});
    try testing.expect(h.app.state.modal.?.sync_panel.mirrors);
    try testing.expect(h.shows("Mirrors (2)"));
    try testing.expect(h.shows("github:acme/app · never run · 0 of 0 issues there"));
    try testing.expect(h.shows("not trusted here"));
    try testing.expect(h.shows("Mirror  m"));
    try h.press('m', .{});
    try testing.expectEqual(@as(u32, 1), fake.started);
    try testing.expect(h.shows("mirroring…"));
    h.app.mirrorDone(true, "mirrored: github 1 in, 0 out · codeberg 0 in, 1 out", &.{});
    try h.draw();
    try testing.expect(h.shows("mirrored: github 1 in"));
    try testing.expect(h.app.state.modal.? == .sync_panel);
}

test "sync: y invokes the full pipeline once with the selected remote" {
    const trusted = "forgejo:codeberg.org/acme/app";
    for ([_]bool{ true, false }) |on| {
        const h = try Harness.createWorld(.{ .seed = 6, .clones = &.{
            .{ .name = "local", .config = &.{
                .{ .key = "remote.origin.url", .value = "sim:hub" },
                .{ .key = "remote.backup.url", .value = "sim:backup" },
                .{ .key = "issue.remote", .value = "backup" },
                .{ .key = "issue.mirror.codeberg.trusted", .value = trusted },
                .{ .key = "issue.mirroronsync", .value = if (on) "true" else "false" },
            } },
            .{ .name = "hub" },
        }, .files = &.{.{
            .path = ".gitissuez",
            .data = "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n",
        }} });
        defer h.destroy();
        var fake: FakeMirror = .{};
        h.app.mirror_runner = .{ .context = &fake, .start = FakeMirror.start };
        try h.press('y', .{});
        try h.press('y', .{});
        try testing.expectEqual(@as(u32, 1), fake.started);
        try testing.expectEqualStrings("backup", fake.remote.?);
    }
}

test "forges: F sets up the mirrors; added from a git remote, trusted, default, settings" {
    const h = try Harness.createWorld(.{ .seed = 7, .clones = &.{.{ .name = "local", .config = &.{
        .{ .key = "remote.origin.url", .value = "sim:hub" },
        .{ .key = "remote.codeberg.url", .value = "git@codeberg.org:acme/app.git" },
    } }} });
    defer h.destroy();
    try h.press('F', .{});
    try testing.expect(h.app.state.modal.? == .mirror_setup);
    try testing.expect(h.shows("Forges (0)"));
    try testing.expect(h.shows("+ Add a forge"));
    try testing.expect(h.shows("Max writes"));
    // a: the git remotes that are a repository's, then another URL.
    try h.press('a', .{});
    try testing.expect(h.shows("codeberg  git@codeberg.org:acme/app.git"));
    try testing.expect(h.shows("Another URL"));
    try h.press(K.enter, .{});
    // The name proposed: kept.
    try testing.expect(h.app.state.modal.?.prompt.input.text().len > 0);
    try testing.expectEqualStrings("codeberg", h.app.state.modal.?.prompt.input.text());
    try h.press(K.enter, .{});
    try testing.expect(h.shows("added codeberg"));
    try testing.expectEqualStrings(
        "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n",
        h.sim.readFile(".gitissuez").?,
    );
    try testing.expect(h.shows("trusted here"));
    try testing.expect(h.shows("Forges (1)"));
    // p: the only forge is where issues go anyway; nothing written.
    try h.press('p', .{});
    try testing.expect(h.shows("codeberg is the only forge"));
    try testing.expect(!h.shows("★ codeberg"));
    try testing.expectEqualStrings(
        "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n",
        h.sim.readFile(".gitissuez").?,
    );
    // A setting: max writes 100, then empty, the default again.
    const setup = &h.app.state.modal.?.mirror_setup;
    setup.select(.{ .setting = .max_writes });
    try h.press(K.enter, .{});
    // It opens with the value it has.
    try testing.expectEqualStrings("500", h.app.state.modal.?.prompt.input.text());
    h.app.state.modal.?.prompt.input.clear();
    try h.typeText("100");
    try h.press(K.enter, .{});
    const file = h.sim.readFile(".gitissuez").?;
    try testing.expect(std.mem.indexOf(u8, file, "maxWrites = 100") != null);
    h.app.state.modal.?.mirror_setup.select(.{ .setting = .max_writes });
    try h.press(K.enter, .{});
    const field = &h.app.state.modal.?.prompt.input;
    field.clear();
    try h.press(K.enter, .{});
    try testing.expect(std.mem.indexOf(u8, h.sim.readFile(".gitissuez").?, "maxWrites") == null);
    try testing.expect(h.shows("(default)"));
    // Another URL, on an instance not known: which forge, then the name.
    try h.press('a', .{});
    h.app.state.modal.?.menu.selected = @intCast(h.app.state.modal.?.menu.options.len - 1);
    try h.press(K.enter, .{});
    try h.typeText("https://git.example.com/acme/app");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Which forge is git.example.com?"));
    h.app.state.modal.?.menu.selected = 1;
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("example", h.app.state.modal.?.prompt.input.text());
    try h.press(K.enter, .{});
    try testing.expect(h.shows("gitea:git.example.com/acme/app"));
    // The second: the first stays the default; ★ shows it. p moves it.
    try testing.expect(h.shows("★ codeberg"));
    const two = h.sim.readFile(".gitissuez").?;
    try testing.expect(std.mem.indexOf(u8, two, "default = codeberg") != null);
    h.app.state.modal.?.mirror_setup.select(.{ .mirror = "example" });
    try h.press('p', .{});
    try testing.expect(h.shows("★ example"));
    const after_p = h.app.state.modal.?.mirror_setup;
    try testing.expect(after_p.rows[after_p.selected] == .mirror);
    const moved = h.sim.readFile(".gitissuez").?;
    try testing.expect(std.mem.indexOf(u8, moved, "default = example") != null);
    // t: not trusted here; d: removed, after asking.
    h.app.state.modal.?.mirror_setup.select(.{ .mirror = "example" });
    try h.press('t', .{});
    try testing.expect(h.shows("not trusted here (t)"));
    try h.press('d', .{});
    try testing.expect(h.shows("Remove the forge example?"));
    h.app.state.modal.?.confirm.selected = 1;
    try h.press(K.enter, .{});
    try testing.expect(h.shows("removed example"));
    // One left: no default needed.
    const one = h.sim.readFile(".gitissuez").?;
    try testing.expect(std.mem.indexOf(u8, one, "example") == null);
    try testing.expect(std.mem.indexOf(u8, one, "default") == null);
}

test "forges: this clone's sending as you, auto, on or off" {
    const h = try Harness.createRemote();
    defer h.destroy();
    const a = h.arena_state.allocator();
    try h.press('F', .{});
    try testing.expect(h.shows("This clone  git config issue.origin.send"));
    h.app.state.modal.?.mirror_setup.select(.send);
    try h.draw();
    try testing.expect(h.shows("Send as you"));
    try testing.expect(h.shows("auto  (default)"));
    // Off: never, and nothing asked.
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Send to the forge as you (origin)"));
    h.app.state.modal.?.menu.selected = 2;
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("false", (try h.sim.configGet(a, "issue.origin.send")).?);
    try testing.expect(h.app.state.modal.? == .mirror_setup);
    try testing.expect(h.shows("for origin: off"));
    // Auto again: unset.
    try h.press(K.enter, .{});
    try testing.expectEqual(2, h.app.state.modal.?.menu.selected);
    h.app.state.modal.?.menu.selected = 0;
    try h.press(K.enter, .{});
    try testing.expect(try h.sim.configGet(a, "issue.origin.send") == null);
    try testing.expect(h.shows("auto  (default)"));
}

test "forges: people from the logins the forges saw, a person by hand, [issue] settings" {
    const local: []const GitSim.World.Clone = &.{.{ .name = "local" }};
    const h = try Harness.createWorld(.{ .seed = 8, .clones = local, .files = &.{.{
        .path = ".gitissuez",
        .data = "[mirror \"github\"]\n\turl = github:acme/app\n",
    }} });
    defer h.destroy();
    const ada: issuez.engine.Signature = .{
        .name = "Ada",
        .email = "1+ada@users.noreply.github.com",
        .time = 1_700_000_000,
        .tz_offset_minutes = 0,
    };
    _ = try h.app.store.repo().create(h.arena_state.allocator(), .{
        .title = "From GitHub",
        .author = ada,
    }, .{});
    try h.app.store.reload();
    try h.press('F', .{});
    const pick = struct {
        fn row(hh: *Harness, tag: std.meta.Tag(mirror_setup.MirrorSetup.Row)) void {
            const p = &hh.app.state.modal.?.mirror_setup;
            for (p.rows, 0..) |r, n| if (r == tag) {
                p.selected = @intCast(n);
                return;
            };
        }
    }.row;
    // The logins seen: asked, then added.
    pick(h, .add_people);
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Add 1 people to .gitissuez?"));
    try testing.expect(h.shows("Ada:  github ada"));
    h.app.state.modal.?.confirm.selected = 1;
    try h.press(K.enter, .{});
    try testing.expect(h.shows("added 1 people"));
    try testing.expect(h.shows("github ada"));
    // Their email.
    h.app.state.modal.?.mirror_setup.select(.{ .person = "ada" });
    try h.press(K.enter, .{});
    h.app.state.modal.?.menu.selected = 1;
    try h.press(K.enter, .{});
    try h.typeText("ada@acme.org");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Ada <ada@acme.org>"));
    // One by hand, then removed.
    pick(h, .add_person);
    try h.press(K.enter, .{});
    try h.typeText("Grace Hopper");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("added Grace Hopper as grace"));
    try h.press('d', .{});
    try testing.expect(h.shows("Remove the person grace?"));
    h.app.state.modal.?.confirm.selected = 1;
    try h.press(K.enter, .{});
    try testing.expect(h.shows("removed grace"));
    // [issue]: hours per day 6, then one it doesn't take.
    h.app.state.modal.?.mirror_setup.select(.{ .issue_setting = .hours_per_day });
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("8", h.app.state.modal.?.prompt.input.text());
    h.app.state.modal.?.prompt.input.clear();
    try h.typeText("6");
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(u8, 6), h.app.store.snap.settings.hours_per_day);
    h.app.state.modal.?.mirror_setup.select(.{ .issue_setting = .hours_per_day });
    try h.press(K.enter, .{});
    h.app.state.modal.?.prompt.input.clear();
    try h.typeText("30");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("Hours per day: not one it takes"));
    try testing.expectEqualStrings("[mirror \"github\"]\n\turl = github:acme/app\n\n" ++
        "[person \"ada\"]\n\tname = Ada\n\tgithub = ada\n\temail = ada@acme.org\n\n" ++
        "[issue]\n\thoursPerDay = 6\n", h.sim.readFile(".gitissuez").?);
}

test "views: the repository's from .gitissuez, beside your own, read-only" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"bugs\"]\n\tkey = 7\n\tfilter = label:bug\n" ++
            "[view \"mine\"]\n\tkey = 8\n",
    }} });
    defer h.destroy();
    // One of your own on 8, named otherwise: the repository's 8 waits.
    _ = try custom_view.load(&h.app.state, &.{.{ .name = "own", .key = 8 }});
    h.app.loadTeamViews();
    try h.draw();
    try testing.expect(h.shows("7 bugs ⌂"));
    try testing.expect(h.shows("8 own"));
    try testing.expect(!h.shows("mine"));
    // Not written to the state file.
    const saved = try custom_view.toSaved(&h.app.state, h.arena_state.allocator());
    try testing.expectEqual(@as(usize, 1), saved.len);
    try h.press('7', .{});
    try testing.expect(h.app.state.custom.? == custom_view.slotOf('7').?);
    try h.click(.{ .command = .delete_view });
    try testing.expect(h.shows("bugs is the repository's view: F removes it from .gitissuez"));
    try testing.expect(h.app.state.views[custom_view.slotOf('7').?] != null);
}

test "views: F shares yours in .gitissuez, updates it and takes it out again" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "# ours\n[view \"team\"]\n\tkey = 7\n\tfilter = label:bug\n",
    }} });
    defer h.destroy();
    const s = &h.app.state;
    // Two by one name: each its own row.
    _ = try custom_view.load(s, &.{
        .{ .name = "mine", .key = 5, .view = "board", .filter = "label:ui", .sort = "rank" },
        .{ .name = "mine", .key = 6, .filter = "label:docs", .sort = "updated" },
    });
    h.app.loadTeamViews();
    try h.draw();
    // On a view of yours, F has it selected: ⏎ shares it.
    try h.press('5', .{});
    try h.press('F', .{});
    try testing.expect(h.shows("⌂ team  shared"));
    try testing.expect(h.shows("5 mine  yours only"));
    try h.press('d', .{});
    try testing.expect(h.shows("mine isn't in .gitissuez"));
    try h.press(K.enter, .{});
    try testing.expect(h.shows("view mine is in .gitissuez: commit it to share it"));
    // Moved: the file has it, on its tab here; yours on 5 is gone, and your
    // other one by that name hides the file's.
    try testing.expect(s.views[0] == null);
    try testing.expect(!h.shows("5 mine"));
    try testing.expect(h.shows("6 mine  shared, but yours differs"));
    const team = "# ours\n[view \"team\"]\n\tkey = 7\n\tfilter = label:bug\n";
    const shared = team ++ "\n[view \"mine\"]\n\tview = board\n\tkey = 5\n" ++
        "\tfilter = label:ui\n";
    try testing.expectEqualStrings(shared, h.sim.readFile(".gitissuez").?);
    // d takes it out, asked; yours stays.
    s.modal.?.mirror_setup.select(.{ .view = .{ .name = "mine", .slot = 1 } });
    try h.press('d', .{});
    try testing.expect(h.shows("Remove the view mine from .gitissuez?"));
    try testing.expect(h.shows("Yours stays, on 6."));
    s.modal.?.confirm.selected = 1;
    try h.press(K.enter, .{});
    try testing.expect(h.shows("removed the view mine from .gitissuez"));
    try testing.expect(std.mem.find(u8, h.sim.readFile(".gitissuez").?, "mine") == null);
    try h.press(K.escape, .{});

    // One shared, not yours: ⏎ writes nothing, d takes it from here too.
    try h.press('7', .{});
    try h.press('F', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("team is shared already"));
    try h.press('d', .{});
    try testing.expect(h.shows("It goes here now."));
    s.modal.?.confirm.selected = 1;
    try h.press(K.enter, .{});
    try testing.expect(s.custom == null);
    try testing.expect(s.views[custom_view.slotOf('7').?] == null);
}

test "views: sharing again keeps the tab .gitissuez pins; yours moves there, still shown" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"bugs\"]\n\tkey = 9\n\tfilter = label:bug\n",
    }} });
    defer h.destroy();
    const s = &h.app.state;
    _ = try custom_view.load(s, &.{.{ .name = "bugs", .key = 5, .filter = "label:crash" }});
    h.app.loadTeamViews();
    try h.draw();
    try h.press('5', .{});
    try h.press('F', .{});
    try testing.expect(h.shows("5 bugs  shared, but yours differs"));
    try h.press(K.enter, .{});
    const text = h.sim.readFile(".gitissuez").?;
    try testing.expect(std.mem.find(u8, text, "key = 9") != null);
    try testing.expect(std.mem.find(u8, text, "filter = label:crash") != null);
    try testing.expect(std.mem.find(u8, text, "label:bug") == null);
    // Yours is gone, the file's on 9 and shown; the state file has none.
    try testing.expect(h.shows("⌂ bugs  shared"));
    try testing.expect(s.views[0] == null);
    try testing.expectEqual(custom_view.slotOf('9'), s.custom);
    try testing.expectEqualStrings("label:crash", s.search.text());
    const saved = try custom_view.toSaved(s, h.arena_state.allocator());
    try testing.expectEqual(@as(usize, 0), saved.len);
    try h.press(K.escape, .{});
    try h.draw();
    try testing.expect(h.shows("9 bugs ⌂"));
}

test "views: yours, as .gitissuez has it but for the key, is a copy: hidden, kept, back later" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"a\"]\n\tkey = 8\n\tfilter = label:a\n" ++
            "[view \"b\"]\n\tkey = 9\n\tfilter = label:b\n",
    }} });
    defer h.destroy();
    var mem: MemoryStore = .{ .arena = .init(testing.allocator) };
    defer mem.arena.deinit();
    h.app.views_store = mem.store();
    const s = &h.app.state;
    // a: a copy on 5, left by sharing it before; b: yours, another filter.
    _ = try custom_view.load(s, &.{
        .{ .name = "a", .key = 5, .filter = "label:a" },
        .{ .name = "b", .key = 6, .filter = "label:mine" },
    });
    h.app.loadTeamViews();
    try h.draw();
    try testing.expect(s.views[0] == null);
    try testing.expect(h.shows("8 a ⌂"));
    // b differs: yours wins, and F says so.
    try testing.expect(h.shows("6 b"));
    try testing.expect(s.views[custom_view.slotOf('9').?] == null);
    // The copy is kept: written with yours, on its key, and reading the
    // file wrote nothing.
    const saved = try custom_view.toSaved(s, h.arena_state.allocator());
    try testing.expectEqual(@as(usize, 2), saved.len);
    try testing.expectEqualStrings("a", saved[1].name);
    try testing.expectEqual(@as(?u8, 5), saved[1].key);
    try testing.expectEqual(0, user_state.viewsOf(mem.state, "/repo/.git").len);
    try h.press('F', .{});
    try testing.expect(h.shows("6 b  shared, but yours differs"));
    try h.press(K.escape, .{});
    // The file without a (another branch, the share undone): yours is back.
    const without_a = "[view \"b\"]\n\tkey = 9\n";
    _ = try h.sim.writeRepoFile(h.arena_state.allocator(), ".gitissuez", without_a);
    h.app.loadTeamViews();
    try h.draw();
    try testing.expectEqualStrings("a", s.views[0].?.name);
    try testing.expect(!s.views[0].?.shared);
    try testing.expect(h.shows("5 a"));
}

test "views: a copy whose key the file pins is taken: the file's takes the copy's place" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"bugs\"]\n\tkey = 5\n\tfilter = label:bug\n",
    }} });
    defer h.destroy();
    const s = &h.app.state;
    _ = try custom_view.load(s, &.{
        .{ .name = "other", .key = 5, .filter = "label:x" },
        .{ .name = "bugs", .key = 6, .filter = "label:bug" },
    });
    h.app.loadTeamViews();
    try h.draw();
    try testing.expect(h.shows("5 other"));
    try testing.expect(h.shows("6 bugs ⌂"));
    const saved = try custom_view.toSaved(s, h.arena_state.allocator());
    try testing.expectEqual(@as(usize, 2), saved.len);
}

test "views: sharing writes no key another view of .gitissuez pins; both show" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"x\"]\n\tkey = 5\n\tfilter = label:x\n",
    }} });
    defer h.destroy();
    var mem: MemoryStore = .{ .arena = .init(testing.allocator) };
    defer mem.arena.deinit();
    h.app.views_store = mem.store();
    const s = &h.app.state;
    // Yours on 5: x, pinned there, waits.
    _ = try custom_view.load(s, &.{.{ .name = "mine", .key = 5, .filter = "label:mine" }});
    h.app.loadTeamViews();
    try h.draw();
    try testing.expect(!h.shows("x ⌂"));
    try h.press('5', .{});
    try h.press('F', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("view mine is in .gitissuez: commit it to share it"));
    const text = h.sim.readFile(".gitissuez").?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "key = 5"));
    try h.press(K.escape, .{});
    try h.draw();
    // x on its key, mine on a free one, shown still; yours gone, written so.
    try testing.expect(h.shows("5 x ⌂"));
    try testing.expect(h.shows("6 mine ⌂"));
    try testing.expectEqual(custom_view.slotOf('6'), s.custom);
    try testing.expectEqual(0, user_state.viewsOf(mem.state, "/repo/.git").len);
}

test "views: a copy waits while .gitissuez has the view, changed or not; pinned ones get theirs" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"x\"]\n\tkey = 5\n\tfilter = label:x\n" ++
            "[view \"a\"]\n\tkey = 8\n\tfilter = label:a\n",
    }} });
    defer h.destroy();
    const s = &h.app.state;
    const arena = h.arena_state.allocator();
    // A copy of a on 5, where x is pinned: x gets 5 all the same, each time.
    _ = try custom_view.load(s, &.{.{ .name = "a", .key = 5, .filter = "label:a" }});
    for (0..2) |_| {
        h.app.loadTeamViews();
        try h.draw();
        try testing.expect(h.shows("5 x ⌂"));
        try testing.expect(h.shows("8 a ⌂"));
    }
    // A teammate changes a: the file's, changed, shows; the copy waits.
    const changed = "[view \"x\"]\n\tkey = 5\n\tfilter = label:x\n" ++
        "[view \"a\"]\n\tkey = 8\n\tfilter = label:aa\n";
    _ = try h.sim.writeRepoFile(arena, ".gitissuez", changed);
    h.app.loadTeamViews();
    try testing.expectEqualStrings("label:aa", s.views[custom_view.slotOf('8').?].?.filter);
    try testing.expectEqual(@as(usize, 1), s.view_copies.items.len);
}

test "views: a copy is written on a key of its own, and back on a free one" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"a\"]\n\tkey = 8\n\tfilter = label:a\n",
    }} });
    defer h.destroy();
    const s = &h.app.state;
    const arena = h.arena_state.allocator();
    _ = try custom_view.load(s, &.{.{ .name = "a", .key = 5, .filter = "label:a" }});
    h.app.loadTeamViews();
    try h.draw();
    // z saved on 5, the copy's key, while it waits.
    try custom_view.save(s, 0, "z");
    const saved = try custom_view.toSaved(s, arena);
    try testing.expectEqual(@as(usize, 2), saved.len);
    try testing.expectEqual(@as(?u8, 5), saved[0].key);
    try testing.expectEqual(@as(?u8, 6), saved[1].key);
    // Read back, without a in the file: both there. The strings are the
    // views', which load frees.
    const back = try arena.dupe(custom_view.Saved, saved);
    for (back) |*b| {
        b.name = try arena.dupe(u8, b.name);
        b.filter = try arena.dupe(u8, b.filter);
    }
    _ = try custom_view.load(s, back);
    _ = try h.sim.writeRepoFile(arena, ".gitissuez", "");
    h.app.loadTeamViews();
    try testing.expectEqualStrings("z", s.views[0].?.name);
    try testing.expectEqualStrings("a", s.views[1].?.name);
}

test "views: an edited shared view shared again: the copy by its name goes with it" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"a\"]\n\tkey = 8\n\tfilter = label:a\n",
    }} });
    defer h.destroy();
    const s = &h.app.state;
    _ = try custom_view.load(s, &.{.{ .name = "a", .key = 5, .filter = "label:a" }});
    h.app.loadTeamViews();
    try h.draw();
    // a on 8, its filter changed, saved there as yours, then shared.
    try h.press('8', .{});
    try h.press('/', .{});
    try h.typeText("a");
    try h.press(K.enter, .{});
    try testing.expectEqualStrings("label:aa", s.search.text());
    try custom_view.save(s, custom_view.slotOf('8').?, "a");
    try h.press('F', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("view a is in .gitissuez: commit it to share it"));
    try testing.expectEqual(@as(usize, 0), s.view_copies.items.len);
    try testing.expect(s.views[0] == null);
    try testing.expectEqual(custom_view.slotOf('8'), s.custom);
    try testing.expectEqualStrings("label:aa", s.views[custom_view.slotOf('8').?].?.filter);
    try testing.expect(std.mem.find(u8, h.sim.readFile(".gitissuez").?, "label:aa") != null);
}

test "views: one .gitissuez leaves unpinned takes no tab a later one pins" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"loose\"]\n\tfilter = label:a\n" ++
            "[view \"pinned\"]\n\tkey = 5\n\tfilter = label:b\n",
    }} });
    defer h.destroy();
    h.app.loadTeamViews();
    try h.draw();
    try testing.expect(h.shows("5 pinned ⌂"));
    try testing.expect(h.shows("6 loose ⌂"));
}

test "views: a shared one stays shown when .gitissuez is read again, while it is there" {
    const h = try Harness.createWorld(.{ .clones = &.{.{ .name = "local" }}, .files = &.{.{
        .path = ".gitissuez",
        .data = "[view \"a\"]\n\tfilter = label:a\n[view \"bugs\"]\n\tfilter = label:bug\n",
    }} });
    defer h.destroy();
    const s = &h.app.state;
    _ = try h.app.store.create(.{ .title = "Alpha", .labels = &.{"bug"} });
    h.app.loadTeamViews();
    try h.draw();
    try h.press('/', .{});
    try h.typeText("own");
    try h.press(K.enter, .{});
    // The focus back: the same view, its sort as changed here, the issue open.
    try h.press('6', .{});
    try h.press('S', .{});
    try h.press(K.enter, .{});
    try testing.expectEqual(ui.View.detail, s.view);
    h.app.changedElsewhere(true);
    try testing.expectEqual(ui.View.detail, s.view);
    try h.press(K.escape, .{});
    try testing.expectEqual(@as(?u8, 1), s.custom);
    try testing.expectEqualStrings("label:bug", s.search.text());
    try testing.expect(s.query.reverse);
    // `a` out of the file, by F: bugs moves to 5, still shown.
    try h.press('F', .{});
    s.modal.?.mirror_setup.select(.{ .view = .{ .name = "a", .slot = null } });
    try h.press('d', .{});
    s.modal.?.confirm.selected = 1;
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(?u8, 0), s.custom);
    try testing.expectEqualStrings("bugs", s.views[0].?.name);
    try testing.expectEqualStrings("label:bug", s.search.text());
    try testing.expect(s.query.reverse);
    try h.press(K.escape, .{});
    // On another of the four views now: that isn't the one shown.
    const rc = issuez.repo_config;
    const a = h.arena_state.allocator();
    const board = try rc.viewEdits(a, .{ .name = "bugs", .shows = rc.viewDefaults(.board) });
    try rc.editFile(@TypeOf(h.app.store.backend.*), a, h.app.store.backend, board);
    h.app.changedElsewhere(true);
    try testing.expect(s.custom == null);
    try testing.expectEqual(ui.View.list, s.view);
    // The list has its own filter and sort back.
    try testing.expectEqualStrings("own", s.search.text());
    try testing.expect(!s.query.reverse);
}

test "filter: a value no term has is said, in each view of issues; such a view isn't shared" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "sync: Alpha", .labels = &.{"bug"} });
    for ("124") |tab| {
        try h.press(tab, .{});
        try h.press('/', .{});
        try h.typeText("is:overdue");
        try h.press(K.enter, .{});
        try testing.expect(h.shows("filter: unknown is:overdue, try blocked"));
        try h.press('/', .{});
        // Cleared, then out of the box.
        try h.press(K.escape, .{});
        try h.press(K.escape, .{});
        try testing.expect(!h.shows("filter: unknown"));
    }
    // A word with a colon is a word.
    try h.press('1', .{});
    try h.press('/', .{});
    try h.typeText("sync: label:bug");
    try h.press(K.enter, .{});
    try testing.expect(!h.shows("filter: unknown"));
    try testing.expectEqual(@as(usize, 1), h.app.state.list.rows.len);
    _ = try custom_view.load(&h.app.state, &.{.{ .name = "late", .key = 5, .filter = "p:hgih" }});
    try h.press('5', .{});
    try h.press('F', .{});
    try h.press(K.enter, .{});
    try testing.expect(h.shows("view late isn't shared, its filter: unknown priority:hgih"));
    try testing.expect(h.sim.readFile(".gitissuez") == null);
}

test "filter: a likely typo is hinted at once the filter is typed, not a value yet unused" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    _ = try st.create(.{ .title = "sync: Alpha", .labels = &.{ "bug", "needs info" } });
    const gone = try st.create(.{ .title = "Gone", .labels = &.{"wontfix"} });
    _ = try st.repo().setDeleted(h.arena_state.allocator(), gone.slice(), .{}, .{});
    try st.reload();
    _ = try st.createMilestone(.{ .name = "v1" });
    try h.draw();
    var buf: [filter.problem_max]u8 = undefined;
    const src = h.snap().source();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "label:bgu", "no issue has label:bgu, did you mean label:bug?" },
        .{ "sync: -l:BUGS", "no issue has label:BUGS, did you mean label:bug?" },
        .{ "labl:bug", "no issue has labl:bug, did you mean label:bug?" },
        .{ "isa:blocked", "no issue has isa:blocked, did you mean is:blocked?" },
        .{ "@ada", "no issue has assignee:ada" },
        .{ "m:v2", "no issue has milestone:v2, did you mean milestone:v1?" },
        .{ "w:reviw", "no issue has workflow:reviw, did you mean workflow:review?" },
        .{ "s:opne", "no issue has state:opne, did you mean state:open?" },
        // Only on a deleted issue; a label with a space, quoted.
        .{ "label:wontfix", "no issue has label:wontfix" },
        .{
            "label:needs-info",
            "no issue has label:needs-info, did you mean label:\"needs info\"?",
        },
        .{
            "l:\"neds info\"",
            "no issue has label:\"neds info\", did you mean label:\"needs info\"?",
        },
        .{ "m:=v2", "no issue has milestone:=v2, did you mean milestone:=v1?" },
        // There, though no issue has it; what is none now; words.
        .{ "m:v1 w:review s:closed is:conflict p:high label: @", null },
        .{ "sync: label:BUG in:progress https://x zeta", null },
    };
    for (cases) |case| {
        const got = filter.hint(&buf, src, case[0]);
        if (case[1]) |want| {
            try testing.expectEqualStrings(want, got orelse "none");
        } else try testing.expectEqualStrings("none", got orelse "none");
    }

    // After ⏎, once; not while it is typed.
    try h.press('/', .{});
    try h.typeText("label:bgu");
    try testing.expect(!h.shows("did you mean"));
    try h.press(K.enter, .{});
    try testing.expect(h.shows("filter: no issue has label:bgu, did you mean label:bug?"));
    try h.press('j', .{});
    try testing.expect(!h.shows("did you mean"));
    // A saved view says so when it opens.
    _ = try custom_view.load(&h.app.state, &.{.{ .name = "x", .key = 5, .filter = "labl:bug" }});
    try h.press('5', .{});
    try testing.expect(h.shows("filter: no issue has labl:bug, did you mean label:bug?"));
    // The milestones view's keys.
    try h.press('3', .{});
    try h.press('/', .{});
    try h.typeText("si:empty");
    try h.press(K.enter, .{});
    try testing.expect(h.shows("filter: no milestone has si:empty, did you mean is:empty?"));
}

/// The filter's completions shown, their texts space-separated.
fn completions(h: *Harness) ![]const u8 {
    const a = h.arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (h.app.state.completion.items, 0..) |it, n| {
        if (n > 0) try out.append(a, ' ');
        try out.appendSlice(a, it.text);
    }
    return out.items;
}

test "filter completion: the dropdown, Tab puts the item in, Enter filters" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Login", .labels = &.{ "bug", "ui" } });
    _ = try h.app.store.create(.{ .title = "Crash", .labels = &.{"bug"} });
    _ = try h.app.store.create(.{ .title = "Docs", .labels = &.{"rebuild"} });
    try h.draw();
    const s = &h.app.state;

    // None for an empty filter: Escape and Tab do what they did.
    try h.press('/', .{});
    try testing.expectEqual(@as(usize, 0), s.completion.items.len);
    try h.press(K.escape, .{});
    try testing.expect(!s.search_focused);
    // ctrl+n opens it there: the keys.
    try h.press('/', .{});
    try h.press('n', .{ .ctrl = true });
    try testing.expectEqualStrings("label:", s.completion.items[0].text);
    try testing.expect(h.shows("milestone:"));
    try h.typeText("l:bu");
    try testing.expectEqualStrings("label:bug label:rebuild", try completions(h));
    // The best first, its typed characters highlighted, kind and detail on the right.
    const at = h.posOf(" bug").?;
    try testing.expectEqual(@as(u16, 2), at.y);
    const b = h.screen.readCell(at.x + 1, at.y).?;
    try testing.expect(b.style.bold);
    try testing.expect(h.shows("label  2 issues"));
    // A narrow terminal: the rows clipped to it, not wrapped.
    var narrow = h.win();
    narrow.width = 30;
    h.screen.clear();
    try h.app.draw(narrow, @divFloor(h.now_ms, 1000));
    var rows: usize = 0;
    for (s.hits.items.items) |x| if (x.target == .completion) {
        rows += 1;
        try testing.expect(x.x + x.w <= 30 and x.h == 1);
    };
    try testing.expectEqual(@as(usize, 2), rows);
    try h.draw();
    try h.press(K.tab, .{});
    try testing.expectEqualStrings("label:bug ", s.search.text());
    try testing.expectEqual(@as(u32, 10), s.search.cursor);
    // After a whole term: nothing until the next is typed, and Tab leaves.
    try testing.expectEqual(@as(usize, 0), s.completion.items.len);
    try h.press(K.tab, .{});
    try testing.expect(!s.search_focused);
    try testing.expectEqualStrings("label:bug ", s.search.text());
    try h.press('/', .{});
    // Enter on a highlighted item takes it; then Enter filters.
    try h.typeText("ui");
    try h.press(K.down, .{});
    try h.press(K.enter, .{});
    try testing.expect(s.search_focused);
    try testing.expectEqualStrings("label:bug label:ui ", s.search.text());
    try h.press(K.enter, .{});
    try testing.expect(!s.search_focused);
    try testing.expectEqual(@as(usize, 1), s.list.rows.len);
    try testing.expectEqual(@as(usize, 0), s.completion.items.len);
}

test "filter completion: arrows, negation, a key, a click" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Login", .labels = &.{ "bug", "ui" } });
    _ = try h.app.store.create(.{ .title = "Docs", .labels = &.{"rebuild"} });
    try h.draw();
    const s = &h.app.state;
    try h.press('/', .{});
    try h.typeText("-bu");
    try testing.expectEqualStrings("-label:bug -label:rebuild", try completions(h));
    try h.press(K.down, .{});
    try h.press('n', .{ .ctrl = true });
    try h.press(K.down, .{});
    try testing.expectEqual(@as(?u8, 1), s.completion_sel);
    try h.press('p', .{ .ctrl = true });
    try h.press(K.up, .{});
    try testing.expectEqual(@as(?u8, null), s.completion_sel);
    try h.press(K.up, .{});
    try h.press(K.tab, .{});
    try testing.expectEqualStrings("-label:rebuild ", s.search.text());
    try testing.expectEqual(@as(usize, 1), s.list.rows.len);
    // A key goes in without a blank: its value comes next.
    try h.typeText("mi");
    try testing.expectEqualStrings("milestone:", s.completion.items[0].text);
    try h.press(K.tab, .{});
    try testing.expectEqualStrings("-label:rebuild milestone:", s.search.text());
    // In the middle: the term at the cursor, the rest kept.
    try s.search.set(testing.allocator, "-label:u milestone:");
    s.search.cursor = 8;
    try h.draw();
    try testing.expectEqualStrings("-label:ui", s.completion.items[0].text);
    try h.click(.{ .completion = 0 });
    try testing.expect(s.search_focused);
    try testing.expectEqualStrings("-label:ui milestone:", s.search.text());
    try testing.expectEqual(@as(u32, 10), s.search.cursor);
}

test "filter completion: Escape closes the dropdown, then clears, then leaves" {
    const h = try Harness.create();
    defer h.destroy();
    _ = try h.app.store.create(.{ .title = "Login", .labels = &.{"bug"} });
    try h.draw();
    const s = &h.app.state;
    try h.press('/', .{});
    try h.typeText("bu");
    try testing.expect(h.shows("label  1 issue"));
    try h.press(K.escape, .{});
    try testing.expect(!h.shows("label  1 issue"));
    try testing.expect(s.search_focused);
    try testing.expectEqualStrings("bu", s.search.text());
    // Closed, ↓ leaves the box as before.
    try h.press(K.down, .{});
    try testing.expect(!s.search_focused);
    try h.press('/', .{});
    try testing.expect(h.shows("label  1 issue"));
    try h.press(K.escape, .{});
    try h.press(K.escape, .{});
    try testing.expectEqualStrings("", s.search.text());
    try testing.expect(s.search_focused);
    try h.press(K.escape, .{});
    try testing.expect(!s.search_focused);
    // Nothing to offer, no dropdown: Escape clears at once.
    try h.press('/', .{});
    try h.typeText("zzz");
    try testing.expectEqual(@as(usize, 0), s.completion.items.len);
    try h.press(K.escape, .{});
    try testing.expectEqualStrings("", s.search.text());
}

test "filter completion: the board, an issue's milestone view, the milestones view" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const v1 = try st.createMilestone(.{ .name = "v1.0", .due = .parse("2023-11-02") });
    _ = try st.createMilestone(.{ .name = "2026 Q4" });
    const id = try st.create(.{ .title = "Login", .labels = &.{"bug"} });
    try st.edit(id.slice(), .{ .milestone = .linked(v1.slice()) });
    try h.draw();
    const s = &h.app.state;

    try h.press('2', .{});
    try h.press('/', .{});
    try h.typeText("m:v");
    try testing.expectEqualStrings("milestone:v1.0", s.completion.items[0].text);
    try h.press(K.tab, .{});
    try testing.expectEqualStrings("milestone:v1.0 ", s.bd_search.text());
    try h.press(K.enter, .{});

    try h.press('3', .{});
    try h.press('/', .{});
    try h.typeText("is:ov");
    try testing.expectEqualStrings("is:overdue", s.completion.items[0].text);
    try h.press(K.tab, .{});
    try testing.expectEqualStrings("is:overdue ", s.ms_search.text());
    try h.typeText("q4");
    try testing.expectEqualStrings("\"2026 Q4\"", s.completion.items[0].text);
    try testing.expect(h.shows("2026 Q4"));
    try h.press(K.escape, .{});
    try h.press(K.escape, .{});
    try h.press(K.escape, .{});

    s.openMilestone(.{ .id = v1 });
    try h.draw();
    try h.press('/', .{});
    try h.typeText("l:");
    try testing.expectEqualStrings("label:bug", s.completion.items[0].text);
    try h.press(K.tab, .{});
    try testing.expectEqualStrings("label:bug ", s.mv_search.text());
}

test "filter completion: a milestone with a blank goes in whole, quoted, and filters" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const launch = try st.createMilestone(.{ .name = "v1.0 Launch" });
    _ = try st.createMilestone(.{ .name = "v1.1 Sharing" });
    _ = try st.create(.{ .title = "Work", .milestone_id = launch.slice() });
    _ = try st.create(.{ .title = "Other" });
    try h.draw();
    const s = &h.app.state;
    try h.press('/', .{});
    try h.typeText("m:v1");
    try testing.expectEqualStrings("milestone:\"v1.0 Launch\"", s.completion.items[0].text);
    try h.press(K.tab, .{});
    try testing.expectEqualStrings("milestone:\"v1.0 Launch\" ", s.search.text());
    try h.press(K.enter, .{});
    try testing.expectEqual(@as(usize, 1), s.list.rows.len);
    try testing.expect(h.shows("Work"));
}

test "sub-issues done of all: at the right of the list's title, the board card's top right" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const epic = try st.create(.{ .title = "Epic" });
    const a = try st.create(.{ .title = "Part a", .parent = epic.slice() });
    const b = try st.create(.{ .title = "Part b", .parent = epic.slice() });
    _ = try st.create(.{ .title = "Part c", .parent = epic.slice() });
    try st.setState(a.slice(), .closed, null);
    try h.draw();

    // The list: bold, in the accent's color while some are open, right of
    // the title.
    const in_list = h.posOf("1/3").?;
    try testing.expectEqual(h.posOf("Epic").?.y, in_list.y);
    try testing.expect(in_list.x > h.posOf("Epic").?.x + "Epic".len + 1);
    const cell = h.cellOf("1/3").?;
    try testing.expect(cell.style.bold);
    try testing.expectEqual(ui.palette.accent, cell.style.fg);

    // The board: on the card's first line, after its ID.
    try h.press('2', .{});
    try h.draw();
    const short = issuez.format.uuid.shortId(epic.slice());
    const on_card = h.posOf("1/3").?;
    try testing.expectEqual(h.posOf(short).?.y, on_card.y);
    try testing.expect(on_card.x > h.posOf(short).?.x + short.len);
    try testing.expect(h.cellOf("1/3").?.style.bold);

    // All done: in `ok`'s color.
    try st.setState(b.slice(), .closed, null);
    try st.setState(h.snap().issues[h.byTitle("Part c").?].id, .closed, null);
    try h.draw();
    try testing.expectEqual(ui.palette.ok, h.cellOf("3/3").?.style.fg);
}

test "open and done counts: in the filter bar, of what the filter holds" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    _ = try st.create(.{ .title = "Alpha", .labels = &.{"ui"} });
    _ = try st.create(.{ .title = "Beta" });
    const gamma = try st.create(.{ .title = "Gamma", .labels = &.{"ui"} });
    try st.setState(gamma.slice(), .closed, null);
    try h.draw();
    // On the filter bar's row, not the top bar's; done ones counted though
    // the scope shows open ones.
    try testing.expectEqual(h.posOf("Sort").?.y, h.posOf("2 open · 1 done").?.y);
    try h.press('/', .{});
    try h.typeText("label:ui");
    try h.draw();
    try testing.expect(h.shows("1 open · 1 done"));
    try h.press(K.escape, .{});
    try h.press(K.escape, .{});
    // The board's filter is its own.
    try h.press('2', .{});
    try h.draw();
    try testing.expect(h.shows("2 open · 1 done"));
}

test "sub-issue counts line up, right-aligned, with the bars before them" {
    const h = try Harness.create();
    defer h.destroy();
    const st = &h.app.store;
    const small = try st.create(.{ .title = "Small" });
    const big = try st.create(.{ .title = "Big" });
    for (0..2) |_| _ = try st.create(.{ .title = "s", .parent = small.slice() });
    for (0..12) |_| _ = try st.create(.{ .title = "b", .parent = big.slice() });
    try h.draw();
    for ([_]u21{ '1', '2' }) |view| {
        try h.press(view, .{});
        try h.draw();
        // "0/2" padded to the width of "0/12": their last digits in one
        // column, and so their bars.
        const a = h.posOf("0/2").?;
        const b = h.posOf("0/12").?;
        try testing.expect(a.y != b.y);
        try testing.expectEqual(a.x + 3, b.x + 4);
    }
}
