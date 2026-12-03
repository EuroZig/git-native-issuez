//! Copying to the clipboard: the ⧉ buttons of the detail view, a click on
//! the status bar's message, and C's menu of what an issue has to copy.
//! The text goes to the terminal (OSC 52), which puts it on the system
//! clipboard; `State.copyText` holds it until the frame is written.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");

const ui = @import("ui.zig");
const modal = @import("modal.zig");
const detail_view = @import("detail_view.zig");
const AppState = @import("State.zig");

const shortId = issuez.format.uuid.shortId;
const Comment = issuez.model.issue.Comment;

/// A comment as written: its first paragraph, then its text without
/// trailers.
pub fn commentText(a: Allocator, cm: Comment) Allocator.Error![]const u8 {
    const body = try std.mem.join(a, "\n", cm.body);
    if (std.mem.trim(u8, body, " \n").len == 0) return cm.head;
    return std.mem.trimEnd(u8, try std.mem.concat(a, u8, &.{ cm.head, "\n\n", body }), "\n");
}

/// `7cc2ad7-tui-light-and-dark-palettes`: a branch for the issue, its
/// short ID and its title's letters and digits, cut at a word.
pub fn branchName(a: Allocator, id: []const u8, title: []const u8) Allocator.Error![]const u8 {
    const max_slug = 40;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, shortId(id));
    const start = out.items.len;
    var words = std.mem.tokenizeAny(u8, title, &non_alphanumeric);
    while (words.next()) |word| {
        const used = out.items.len - start;
        if (used + 1 + word.len > max_slug) {
            // A first word too long for it is cut.
            if (used == 0) try appendLower(a, &out, word[0 .. max_slug - 1]);
            break;
        }
        try appendLower(a, &out, word);
    }
    return out.items;
}

fn appendLower(a: Allocator, out: *std.ArrayList(u8), word: []const u8) Allocator.Error!void {
    try out.append(a, '-');
    for (word) |c| try out.append(a, std.ascii.toLower(c));
}

/// Every byte but ASCII letters and digits.
const non_alphanumeric = blk: {
    var bytes: [256 - 62]u8 = undefined;
    var n: usize = 0;
    for (0..256) |c| if (!std.ascii.isAlphanumeric(@intCast(c))) {
        bytes[n] = @intCast(c);
        n += 1;
    };
    break :blk bytes;
};

/// C: what the issue `i` has to copy, as a menu.
pub fn openMenu(s: *AppState, i: u32) void {
    s.closeModal();
    const a = s.modalArena();
    const issue = s.snap.issues[i];
    const short = shortId(issue.id);
    var options: std.ArrayList(modal.Menu.Option) = .empty;
    const add = struct {
        fn add(
            o: *std.ArrayList(modal.Menu.Option),
            ar: Allocator,
            what: []const u8,
            preview: []const u8,
            value: []const u8,
        ) Allocator.Error!void {
            const line = std.mem.sliceTo(preview, '\n');
            const cut = line[0..previewEnd(line, 48)];
            const more = line.len < preview.len or cut.len < line.len;
            try o.append(ar, .{
                .label = try std.fmt.allocPrint(
                    ar,
                    "{s: <12}{s}{s}",
                    .{ what, cut, if (more) "…" else "" },
                ),
                .value = value,
            });
        }
    }.add;
    const ok = blk: {
        add(&options, a, "ID", short, short) catch break :blk false;
        add(&options, a, "Full ID", issue.id, issue.id) catch break :blk false;
        add(&options, a, "Title", issue.title, issue.title) catch break :blk false;
        const ref = std.fmt.allocPrint(a, "#{s} {s}", .{ short, issue.title }) catch
            break :blk false;
        add(&options, a, "Reference", ref, ref) catch break :blk false;
        const branch = branchName(a, issue.id, issue.title) catch break :blk false;
        add(&options, a, "Branch", branch, branch) catch break :blk false;
        if (std.mem.trim(u8, issue.description, " \n").len > 0) {
            add(&options, a, "Description", issue.description, issue.description) catch
                break :blk false;
        }
        for (issue.provider_ids) |pid| {
            const url = (detail_view.forgeUrl(a, pid) catch break :blk false) orelse continue;
            add(&options, a, "Link", url, url) catch break :blk false;
        }
        const show = std.fmt.allocPrint(a, "git issue show {s}", .{short}) catch
            break :blk false;
        add(&options, a, "Command", show, show) catch break :blk false;
        break :blk true;
    };
    if (!ok) return s.fail("out of memory", .{});
    s.openModal(.{ .menu = .{
        .title = std.fmt.allocPrint(a, "Copy from #{s}", .{short}) catch "Copy",
        .options = options.items,
        .purpose = .copy,
    } });
}

/// Where to cut `line` at most `max` bytes in, not inside a character.
fn previewEnd(line: []const u8, max: usize) usize {
    if (line.len <= max) return line.len;
    var end = max;
    while (end > 0 and (line[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

/// The menu's choice: its value, named by the label's first word.
pub fn chosen(s: *AppState, o: modal.Menu.Option) void {
    const what = std.mem.trimEnd(u8, o.label[0..@min(o.label.len, 12)], " ");
    s.copyText(o.value, what);
}

/// A ⧉ button or the status bar's message, clicked.
pub fn clicked(s: *AppState, c: ui.Copy) void {
    if (c == .status) {
        // `copyText` takes the text before it says so in the status bar.
        if (s.status_len > 0) s.copyText(s.status(), "the message");
        return;
    }
    const i = s.detail.issue(s.snap) orelse return;
    const issue = s.snap.issues[i];
    const a = s.input_arena.allocator();
    switch (c) {
        .status => unreachable,
        .id => s.copyText(shortId(issue.id), "ID"),
        .description => s.copyText(issue.description, "description"),
        .comment => |n| {
            if (n >= issue.comments.len or issue.comments[n].deleted) return;
            const text = commentText(a, issue.comments[n]) catch
                return s.fail("out of memory", .{});
            s.copyText(text, "comment");
        },
        .link => |n| {
            if (n >= issue.provider_ids.len) return;
            const url = (detail_view.forgeUrl(a, issue.provider_ids[n]) catch
                return s.fail("out of memory", .{})) orelse return;
            s.copyText(url, "link");
        },
    }
}

const testing = std.testing;

test previewEnd {
    try testing.expectEqual(3, previewEnd("abc", 5));
    // "ä" is two bytes: not cut between them.
    try testing.expectEqual(1, previewEnd("aäb", 2));
    try testing.expectEqual(3, previewEnd("aäb", 3));
}

test branchName {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const id = "7cc2ad75-18c8-4d6e-98cd-404053f1efa2";
    try testing.expectEqualStrings(
        "7cc2ad7-tui-light-and-dark-palettes",
        try branchName(ar, id, "TUI: light and dark palettes"),
    );
    try testing.expectEqualStrings("7cc2ad7", try branchName(ar, id, "  ?! "));
    try testing.expectEqualStrings("7cc2ad7-ber-2", try branchName(ar, id, "Über 2"));
    // Cut at a word, at most 40 characters after the ID.
    const long = try branchName(
        ar,
        id,
        "the quick brown fox jumps over the lazy dog and keeps on running far away",
    );
    try testing.expectEqualStrings("7cc2ad7-the-quick-brown-fox-jumps-over-the-lazy", long);
    try testing.expect(long.len - 7 <= 40);
    // One word longer than the limit: cut inside it.
    const a60: [60]u8 = @splat('a');
    const one = try branchName(ar, id, &a60);
    try testing.expect(one.len - 7 <= 40);
}
