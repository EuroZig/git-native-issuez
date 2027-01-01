//! The filter's completions: while the filter is typed, a dropdown under
//! it offers what may come in place of the term at the cursor (the
//! library's `filter.complete`, the milestones view's own), best first,
//! the typed characters highlighted. ↓↑ (ctrl+n, ctrl+p) move the
//! highlight, Tab, Enter on a highlighted item or a click puts it in,
//! Escape closes it. An empty term (after `/`, after a whole term put in)
//! shows none until something is typed or ctrl+n opens it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const ui = @import("ui.zig");
const AppState = @import("State.zig");

const filter = issuez.filter;
const milestone_filter = issuez.milestone_filter;
const palette = &ui.palette;
const K = vaxis.Key;

/// Rows the dropdown shows at most: the items asked for.
pub const max_rows = 8;
/// The dropdown's least width, where the terminal has it.
const min_width = 40;

/// The completions for the filter as it is, for this frame's dropdown and
/// the keys until the next: none while the filter isn't typed.
pub fn update(s: *AppState, f: ui.Frame) Allocator.Error!void {
    s.completion = .{};
    s.completion_drawn = false;
    if (!s.search_focused or s.modal != null or s.view == .detail or s.view == .diff) return;
    const box = s.searchBox();
    s.completion = switch (s.view) {
        .milestones => try milestone_filter.complete(
            f.arena,
            s.snap.milestones,
            box.text(),
            box.cursor,
            max_rows,
        ),
        else => try filter.complete(f.arena, s.source(), box.text(), box.cursor, max_rows),
    };
    if (s.completion.start == s.completion.end and !s.completion_open) s.completion.items = &.{};
    if (s.completion_sel) |n| if (n >= s.completion.items.len) {
        s.completion_sel = null;
    };
}

pub fn shown(s: *const AppState) bool {
    return s.search_focused and !s.completion_closed and s.completion.items.len > 0;
}

/// The filter text changed or its cursor moved: the dropdown opens again,
/// nothing highlighted.
pub fn reset(s: *AppState) void {
    s.completion_sel = null;
    s.completion_closed = false;
    s.completion_open = false;
}

/// The dropdown's keys while it shows; false for the others.
pub fn key(s: *AppState, k: vaxis.Key) Allocator.Error!bool {
    if (!shown(s) or !s.completion_drawn) {
        // Opened on purpose, for an empty term too.
        if (!k.matches('n', .{ .ctrl = true }) or !s.search_focused) return false;
        s.completion_open = true;
        s.completion_closed = false;
        return true;
    }
    const last: u8 = @intCast(s.completion.items.len - 1);
    if (k.matches(K.down, .{}) or k.matches('n', .{ .ctrl = true })) {
        s.completion_sel = if (s.completion_sel) |n| @min(n + 1, last) else 0;
        return true;
    }
    if (k.matches(K.up, .{}) or k.matches('p', .{ .ctrl = true })) {
        s.completion_sel = if (s.completion_sel) |n| (if (n == 0) null else n - 1) else last;
        return true;
    }
    if (k.matches(K.tab, .{})) {
        try insert(s, s.completion_sel orelse 0);
        return true;
    }
    // Enter on a highlighted item takes it; else it applies the filter.
    if (k.matches(K.enter, .{})) if (s.completion_sel) |n| {
        try insert(s, n);
        return true;
    };
    if (k.matches(K.escape, .{})) {
        s.completion_closed = true;
        s.completion_sel = null;
        return true;
    }
    return false;
}

/// Item `n` in place of its term, with a blank after a whole term; the
/// cursor after it.
pub fn insert(s: *AppState, n: usize) Allocator.Error!void {
    const c = s.completion;
    if (n >= c.items.len) return;
    const it = c.items[n];
    const box = s.searchBox();
    const text = box.text();
    if (c.start > c.end or c.end > text.len) return;
    const after = text[c.end..];
    const blank_after = after.len > 0 and (after[0] == ' ' or after[0] == '\t');
    const space = it.whole() and !blank_after;
    const a = s.input_arena.allocator();
    const new = try std.mem.concat(a, u8, &.{
        text[0..c.start],
        it.text,
        if (space) " " else "",
        after,
    });
    const cursor = c.start + it.text.len + @intFromBool(it.whole());
    try box.set(s.gpa, new);
    box.cursor = @intCast(@min(cursor, box.text().len));
    reset(s);
    s.filterChanged();
}

/// The dropdown, under the filter box, over the view: after the view is
/// drawn, so its rows take the clicks there.
pub fn draw(s: *AppState, f: ui.Frame, win: ui.Window) Allocator.Error!void {
    if (!shown(s)) return;
    const box = for (s.hits.items.items) |h| {
        if (h.target == .search) break h;
    } else return;
    const top = box.y + 1;
    // Not over the status bar.
    if (top + 1 >= win.height) return;
    const items = s.completion.items;
    const rows: u16 = @intCast(@min(items.len, max_rows, win.height - 1 - top));
    s.completion_drawn = rows > 0;
    const w = @min(@max(box.w, min_width), win.width);
    const x = @min(box.x, win.width - w);
    const drop = win.child(.{ .x_off = x, .y_off = top, .width = w, .height = rows });
    for (items[0..rows], 0..) |it, n| {
        const row: u16 = @intCast(n);
        const selected = if (s.completion_sel) |sel| sel == n else false;
        const bg = if (selected) palette.accent_bg else palette.bar_bg;
        const fg = if (selected) palette.on_accent else palette.base_fg;
        const line = drop.child(.{ .y_off = row, .height = 1 });
        line.fill(.{ .style = .{ .bg = bg } });
        try f.hit(line, .{ .completion = @intCast(n) });

        // The kind and detail on the right, dimmed; at most half the row.
        const right = if (it.detail.len > 0)
            f.fmt("{t}  {s}", .{ it.kind, it.detail })
        else
            f.fmt("{t}", .{it.kind});
        const dim: ui.Style = .{ .fg = if (selected) fg else palette.muted, .bg = bg };
        const rw = @min(line.gwidth(right), w / 2);
        const left_w = w -| rw -| 3;
        if (rw > 0 and left_w > 0) {
            const r = line.child(.{ .x_off = @intCast(w - rw - 1), .width = rw });
            _ = ui.text(r, 0, 0, right, dim);
        }
        const left = line.child(.{ .x_off = 1, .width = left_w });
        drawMatched(left, it.display, it.positions, .{ .fg = fg, .bg = bg }, selected);
    }
}

/// `text` with the characters at `positions` (byte offsets, ascending)
/// highlighted.
fn drawMatched(
    win: ui.Window,
    text: []const u8,
    positions: []const u16,
    style: ui.Style,
    selected: bool,
) void {
    var hl = style;
    hl.bold = true;
    if (!selected) hl.fg = palette.accent;
    var col: u16 = 0;
    var at: usize = 0;
    for (positions) |p| {
        if (p < at or p >= text.len) continue;
        col += ui.text(win, col, 0, text[at..p], style);
        const end = p + (std.unicode.utf8ByteSequenceLength(text[p]) catch 1);
        col += ui.text(win, col, 0, text[p..@min(end, text.len)], hl);
        at = @min(end, text.len);
    }
    _ = ui.text(win, col, 0, text[at..], style);
}
