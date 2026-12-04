//! The right click's menu: what can be copied where the mouse is, at the
//! mouse. On a description's or comment's line: that line as written, the
//! links on it, the whole text, and a selection starting there (v); then
//! whatever the issue there has to copy (C's menu). Elsewhere, on the
//! status bar's message: the message.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");

const ui = @import("ui.zig");
const modal = @import("modal.zig");
const detail_view = @import("detail_view.zig");
const md_view = @import("markdown.zig");
const copy_mod = @import("copy.zig");
const AppState = @import("State.zig");

const Option = modal.Menu.Option;

/// Where the menu was opened: a block of a text in the detail view, to
/// start a selection at.
pub const At = struct {
    text: ?detail_view.Text = null,
    unit: u32 = 0,
};

/// The value of the option that starts a selection, not a text to copy.
pub const select_value = "\x00select";

/// Opens the menu for a right click at `m` on `found`; says so when there
/// is nothing to copy there.
pub fn open(s: *AppState, m: vaxis.Mouse, found: ?ui.Hits.Found) Allocator.Error!void {
    s.closeModal();
    const a = s.modalArena();
    var options: std.ArrayList(Option) = .empty;
    var at: At = .{};
    if (found) |h| if (h.target.eql(.{ .copy = .status }) and s.status_len > 0) {
        try copy_mod.addOption(&options, a, "Message", s.status(), try a.dupe(u8, s.status()));
    };
    if (s.view == .detail and s.modal == null) {
        if (detail_view.unitAt(s, m.col, m.row)) |hit| {
            at = .{ .text = hit.text, .unit = hit.unit };
            try textOptions(s, a, &options, hit);
        }
    }
    const issue: ?u32 = switch (s.view) {
        .detail => s.detail.issue(s.snap),
        else => if (found) |h| if (onIssue(h.target)) s.current() else null else null,
    };
    if (issue) |i| try copy_mod.issueOptions(s, a, i, &options);
    if (options.items.len == 0) return s.info("nothing to copy here", .{});
    s.openModal(.{ .menu = .{
        .title = "Copy",
        .options = options.items,
        .purpose = .{ .context = at },
        .at = .{ .col = m.col, .row = m.row },
    } });
}

/// A row or card of an issue, which a left click there selects first.
fn onIssue(t: ui.Target) bool {
    return switch (t) {
        .row, .card, .mrow, .tl_row => true,
        else => false,
    };
}

/// The line under the mouse, its links, the whole text, a selection.
fn textOptions(
    s: *AppState,
    a: Allocator,
    options: *std.ArrayList(Option),
    hit: detail_view.UnitHit,
) Allocator.Error!void {
    const body = try detail_view.textOf(s, a, hit.text) orelse return;
    const lines = md_view.balanced(body, hit.lines);
    const line = md_view.sourceText(body, lines);
    const n = lines.last - lines.first + 1;
    if (std.mem.trim(u8, line, " \t").len > 0)
        try copy_mod.addOption(options, a, if (n == 1) "Line" else "Lines", line, line);
    var links = Links{ .text = line };
    while (links.next()) |url| try copy_mod.addOption(options, a, "Link", url, url);
    const whole = if (hit.text == .description) "Description" else "Comment";
    try copy_mod.addOption(options, a, whole, body, body);
    try options.append(a, .{ .label = "Select from here…  v", .value = select_value });
}

/// The menu's choice: a text copied, or a selection started.
pub fn chosen(s: *AppState, at: At, o: Option) void {
    if (std.mem.eql(u8, o.value, select_value)) {
        if (at.text) |t| detail_view.selectAt(s, t, at.unit);
        return;
    }
    copy_mod.chosen(s, o);
}

/// The URLs in Markdown text: `[x](url)`, `<url>` and bare `http(s)://`.
pub const Links = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(l: *Links) ?[]const u8 {
        while (l.at < l.text.len) {
            const rest = l.text[l.at..];
            const http = std.mem.find(u8, rest, "http://");
            const https = std.mem.find(u8, rest, "https://");
            const start = if (http) |x| (if (https) |y| @min(x, y) else x) else https orelse {
                l.at = l.text.len;
                return null;
            };
            const from = l.at + start;
            var end = from;
            while (end < l.text.len and !endsUrl(l.text[end])) end += 1;
            // Sentence punctuation after a bare URL isn't part of it.
            while (end > from and std.mem.findScalar(u8, ".,;:!?'\"", l.text[end - 1]) != null)
                end -= 1;
            l.at = @max(end, from + 1);
            if (end > from) return l.text[from..end];
        }
        return null;
    }

    fn endsUrl(c: u8) bool {
        return c <= ' ' or c == ')' or c == '>' or c == ']' or c == '"' or c == '`';
    }
};

test Links {
    var l: Links = .{ .text = "See [docs](https://a.example/x?y=1) or <http://b.example>, " ++
        "and https://c.example/p. `https://d.example`" };
    try std.testing.expectEqualStrings("https://a.example/x?y=1", l.next().?);
    try std.testing.expectEqualStrings("http://b.example", l.next().?);
    try std.testing.expectEqualStrings("https://c.example/p", l.next().?);
    try std.testing.expectEqualStrings("https://d.example", l.next().?);
    try std.testing.expectEqual(null, l.next());
}
