//! Drawing helpers, colors, and the hit map that makes everything
//! clickable: whatever a frame draws as clickable is recorded with what a
//! click on it means, and mouse events are looked up there.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const filter = @import("issuez").filter;
const TextArea = @import("text.zig").TextArea;
const milestone_filter = @import("issuez").milestone_filter;
const timeline_view = @import("timeline_view.zig");
const issuez = @import("issuez");

const ui = @This();

pub const Window = vaxis.Window;
pub const Style = vaxis.Style;

pub const View = enum { list, board, milestones, timeline, patches, milestone, detail, diff };

/// What a click means. One union for every view, so the hit map is shared.
pub const Target = union(enum) {
    tab: View,
    /// A view of the user's, by slot.
    custom_view: u8,
    command: Command,
    scope: filter.Scope,
    tree,
    sort: filter.SortKey,
    sort_reverse,
    then_reverse,
    search,
    /// An item of the filter's completions, by position.
    completion: u8,
    /// A list row, by position in the rows.
    row: u32,
    card: Card,
    /// A board column's body, for drops and scrolling.
    column: u16,
    /// A detail view item, by position in its items.
    item: u16,
    /// A milestones view row, by position in its rows.
    ms_row: u32,
    ms_scope: milestone_filter.Scope,
    ms_sort: milestone_filter.SortKey,
    /// A row of a milestone view pane: `column` is the pane.
    mrow: Card,
    /// A milestone view pane's body, for drops.
    mpane: u16,
    /// A timeline row, by position in its rows.
    tl_row: u32,
    /// The timeline's dates: a click centers that day.
    tl_header,
    tl_zoom: timeline_view.Zoom,
    tl_command: TimelineCommand,
    /// A row of a patch's diff, a file in its list, a button of its bar.
    diff_row: u32,
    diff_file: u32,
    diff_command: DiffCommand,
    /// The star notice's buttons.
    star: StarChoice,
    /// Text to the clipboard.
    copy: Copy,
    /// Modals.
    modal: ModalTarget,
    /// Anywhere outside the open modal.
    backdrop,

    pub const Card = struct { column: u16, index: u32 };

    /// One of a modal form field's options.
    pub fn option(field: u8, o: u8) Target {
        return .{ .modal = .{ .option = .{ .field = field, .option = o } } };
    }

    pub fn eql(a: Target, b: Target) bool {
        return std.meta.eql(a, b);
    }
};

pub const Command = enum {
    new_issue,
    new_milestone,
    reload,
    help,
    sort,
    /// The second key's menu.
    then_sort,
    quit,
    back,
    ms_edit,
    ms_complete,
    ms_add,
    ms_move,
    pick_pane,
    sync_panel,
    /// The filter and sort shown, as a view of the user's.
    save_view,
    /// The view of the user's shown, after asking.
    delete_view,
    /// The templates of views.
    templates,
};

pub const StarChoice = enum { star, later, never };

/// What a click copies, found when clicked: the issue shown may have
/// been reloaded since the frame.
pub const Copy = union(enum) {
    /// The shown issue's short ID.
    id,
    /// The shown issue's description, as written.
    description,
    /// A comment of the shown issue, as written, by its position in
    /// `comments`.
    comment: u32,
    /// A link to the shown issue on a forge, by its position in
    /// `provider_ids`.
    link: u8,
    /// The status bar's message.
    status,
};

pub const DiffCommand = enum {
    /// Which revision, or what changed since one.
    revision,
    /// On the lines selected, or the thread's.
    comment,
    /// Your verdict, with the comments not submitted yet.
    review,
};

pub const TimelineCommand = enum {
    earlier,
    later,
    today,
    deps,
    grouping,
    edit,
    apply,
    discard,
    undo,
    redo,
};

pub const ModalTarget = union(enum) {
    ok,
    cancel,
    /// A menu entry.
    choice: u32,
    /// A form field, to focus it.
    field: u8,
    /// One of a form field's options.
    option: struct { field: u8, option: u8 },
};

pub const Hit = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    target: Target,
};

/// Rebuilt by every frame, drawn order: later hits are on top.
pub const Hits = struct {
    items: std.ArrayList(Hit) = .empty,
    /// Hits before this are under the open modal and don't take clicks.
    barrier: usize = 0,

    pub const max = 4096;

    pub fn deinit(h: *Hits, gpa: Allocator) void {
        h.items.deinit(gpa);
    }

    pub fn reset(h: *Hits) void {
        h.items.clearRetainingCapacity();
        h.barrier = 0;
    }

    /// The whole of `win`. Off-screen and empty windows take no clicks.
    pub fn add(h: *Hits, gpa: Allocator, win: Window, target: Target) Allocator.Error!void {
        if (win.width == 0 or win.height == 0) return;
        if (win.x_off < 0 or win.y_off < 0) return;
        if (h.items.items.len >= max) return;
        try h.items.append(gpa, .{
            .x = @intCast(win.x_off),
            .y = @intCast(win.y_off),
            .w = win.width,
            .h = win.height,
            .target = target,
        });
    }

    /// From here on, only hits added later take clicks.
    pub fn modal(h: *Hits) void {
        h.barrier = h.items.items.len;
    }

    pub const Found = struct { target: Target, x: u16, y: u16 };

    /// The topmost hit at a cell, and the cell relative to it.
    pub fn find(h: *const Hits, col: i16, row: i16) ?Found {
        if (col < 0 or row < 0) return null;
        const x: u16 = @intCast(col);
        const y: u16 = @intCast(row);
        var i = h.items.items.len;
        while (i > h.barrier) {
            i -= 1;
            const hit = h.items.items[i];
            if (x >= hit.x and x < hit.x + hit.w and y >= hit.y and y < hit.y + hit.h) {
                return .{ .target = hit.target, .x = x - hit.x, .y = y - hit.y };
            }
        }
        return if (h.barrier > 0) .{ .target = .backdrop, .x = x, .y = y } else null;
    }
};

/// What drawing needs besides the window.
pub const Frame = struct {
    gpa: Allocator,
    /// Lives until the frame is rendered: cells point into it.
    arena: Allocator,
    hits: *Hits,
    /// Unix seconds, for relative times.
    now: i64,
    /// Attachments drawn as images; null where the terminal can't (and in
    /// tests): their captions show instead.
    images: ?Images = null,

    pub fn hit(f: Frame, win: Window, target: Target) Allocator.Error!void {
        return f.hits.add(f.gpa, win, target);
    }

    pub fn fmt(f: Frame, comptime format: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(f.arena, format, args) catch "…";
    }
};

/// Image attachments on the terminal, by the kitty graphics protocol. The
/// terminal loop implements it; the views only place what it gives.
pub const Images = struct {
    context: *anyopaque,
    loadFn: *const fn (
        context: *anyopaque,
        issue_id: []const u8,
        a: issuez.model.issue.Attachment,
    ) ?vaxis.Image,

    /// `a`, of the issue `issue_id`, on the terminal, sent there the first
    /// time; null when it can't be shown (not a PNG, the terminal refused,
    /// or its bytes aren't here: they are fetched, and the view drawn again).
    pub fn load(
        self: Images,
        issue_id: []const u8,
        a: issuez.model.issue.Attachment,
    ) ?vaxis.Image {
        return self.loadFn(self.context, issue_id, a);
    }
};

/// Light or dark: which background the palette is for.
pub const Theme = vaxis.Color.Scheme;

/// Colors from the 256-color palette, which terminals without truecolor
/// still have. Plain text is the terminal's own color (`.default`), so it
/// follows the terminal's theme by itself; these are what goes with it.
pub const Palette = struct {
    /// The background and text of cells that set none, when the colors
    /// aren't the terminal's own (`paintDefaults`).
    base_bg: vaxis.Color,
    base_fg: vaxis.Color,
    accent: vaxis.Color,
    accent_bg: vaxis.Color,
    /// Text on `accent_bg`.
    on_accent: vaxis.Color,
    bar_bg: vaxis.Color,
    panel_bg: vaxis.Color,
    input_bg: vaxis.Color,
    select_bg: vaxis.Color,
    hover_bg: vaxis.Color,
    button_bg: vaxis.Color,
    /// Text on `button_bg`.
    button_fg: vaxis.Color,
    muted: vaxis.Color,
    faint: vaxis.Color,
    /// Marked rows.
    mark_bg: vaxis.Color,
    /// Lines a patch adds and takes away.
    added_bg: vaxis.Color,
    deleted_bg: vaxis.Color,
    /// The empty part of a progress bar.
    faint_bg: vaxis.Color,
    /// Text on a badge of `open`, `done`, `err`, `medium` or `label`.
    on_color: vaxis.Color,
    open: vaxis.Color,
    done: vaxis.Color,
    err: vaxis.Color,
    ok: vaxis.Color,
    critical: vaxis.Color,
    high: vaxis.Color,
    medium: vaxis.Color,
    low: vaxis.Color,
    label: vaxis.Color,
    id: vaxis.Color,

    pub const dark: Palette = .{
        .base_bg = .{ .index = 234 },
        .base_fg = .{ .index = 252 },
        .accent = .{ .index = 75 },
        .accent_bg = .{ .index = 24 },
        .on_accent = .{ .index = 231 },
        .bar_bg = .{ .index = 236 },
        .panel_bg = .{ .index = 235 },
        .input_bg = .{ .index = 238 },
        .select_bg = .{ .index = 237 },
        .hover_bg = .{ .index = 239 },
        .button_bg = .{ .index = 240 },
        .button_fg = .{ .index = 252 },
        .muted = .{ .index = 245 },
        .faint = .{ .index = 241 },
        .mark_bg = .{ .index = 22 },
        .added_bg = .{ .index = 22 },
        .deleted_bg = .{ .index = 52 },
        .faint_bg = .{ .index = 238 },
        .on_color = .{ .index = 16 },
        .open = .{ .index = 114 },
        .done = .{ .index = 140 },
        .err = .{ .index = 203 },
        .ok = .{ .index = 114 },
        .critical = .{ .index = 196 },
        .high = .{ .index = 208 },
        .medium = .{ .index = 220 },
        .low = .{ .index = 110 },
        .label = .{ .index = 180 },
        .id = .{ .index = 109 },
    };

    /// Grays the other way round, and darker hues that read on white.
    pub const light: Palette = .{
        .base_bg = .{ .index = 231 },
        .base_fg = .{ .index = 235 },
        .accent = .{ .index = 25 },
        .accent_bg = .{ .index = 153 },
        .on_accent = .{ .index = 16 },
        .bar_bg = .{ .index = 254 },
        .panel_bg = .{ .index = 255 },
        .input_bg = .{ .index = 252 },
        .select_bg = .{ .index = 253 },
        .hover_bg = .{ .index = 251 },
        .button_bg = .{ .index = 250 },
        .button_fg = .{ .index = 235 },
        .muted = .{ .index = 242 },
        .faint = .{ .index = 247 },
        .mark_bg = .{ .index = 194 },
        .added_bg = .{ .index = 194 },
        .deleted_bg = .{ .index = 224 },
        .faint_bg = .{ .index = 252 },
        .on_color = .{ .index = 231 },
        .open = .{ .index = 28 },
        .done = .{ .index = 97 },
        .err = .{ .index = 160 },
        .ok = .{ .index = 28 },
        .critical = .{ .index = 124 },
        .high = .{ .index = 166 },
        .medium = .{ .index = 136 },
        .low = .{ .index = 31 },
        .label = .{ .index = 137 },
        .id = .{ .index = 30 },
    };

    /// The grays as steps from the background `bg` towards the text `fg`:
    /// the steps the indexed palettes take on their own background.
    pub fn mixGrays(p: *Palette, bg: [3]u8, fg: [3]u8) void {
        p.base_bg = .{ .rgb = bg };
        p.base_fg = .{ .rgb = fg };
        p.panel_bg = mix(bg, fg, 60);
        p.bar_bg = mix(bg, fg, 110);
        p.select_bg = mix(bg, fg, 170);
        p.input_bg = mix(bg, fg, 220);
        p.faint_bg = mix(bg, fg, 220);
        p.hover_bg = mix(bg, fg, 270);
        p.button_bg = mix(bg, fg, 320);
        p.button_fg = .{ .rgb = fg };
        p.faint = mix(bg, fg, 420);
        p.muted = mix(bg, fg, 640);
    }

    pub fn of(t: Theme) Palette {
        return switch (t) {
            .dark => dark,
            .light => light,
        };
    }
};

/// The colors every view draws with. One terminal, one UI thread: set by
/// `useTheme` between frames.
pub var palette: Palette = .dark;
pub var theme: Theme = .dark;

/// The terminal's own background and text, as it told them (OSC 11 and
/// OSC 10), and whether it takes 24-bit colors.
pub var terminal_bg: ?[3]u8 = null;
pub var terminal_fg: ?[3]u8 = null;
pub var truecolor = false;

pub fn useTheme(t: Theme) void {
    theme = t;
    palette = .of(t);
    // As lazygit does: grays mixed from the terminal's background and
    // text, so they sit on its theme, whatever its shades.
    const bg = terminal_bg orelse return;
    const fg = terminal_fg orelse return;
    if (truecolor and themeOf(bg) == t) palette.mixGrays(bg, fg);
}

/// `useTheme` again with what the terminal told meanwhile.
pub fn terminalColors(kind: enum { bg, fg }, value: [3]u8) void {
    switch (kind) {
        .bg => terminal_bg = value,
        .fg => terminal_fg = value,
    }
    useTheme(theme);
}

/// `permille` of the way from `from` to `to`.
fn mix(from: [3]u8, to: [3]u8, permille: u16) vaxis.Color {
    var out: [3]u8 = undefined;
    for (&out, from, to) |*o, a, b| {
        const x: i32 = a;
        o.* = @intCast(x + @divTrunc((@as(i32, b) - x) * permille, 1000));
    }
    return .{ .rgb = out };
}

/// The palette's background and text in every cell that sets none, which
/// the terminal would draw in its own: for dark or light colors chosen on
/// a terminal of the other kind.
pub fn paintDefaults(cells: []vaxis.Cell) void {
    for (cells) |*c| {
        // A cleared cell is marked default, which vaxis's diff skips when
        // the last frame's was too: not any more.
        c.default = false;
        if (c.style.bg == .default) c.style.bg = palette.base_bg;
        if (c.style.fg == .default) c.style.fg = palette.base_fg;
    }
}

test paintDefaults {
    const saved = palette;
    defer palette = saved;
    palette = .light;
    const colored: vaxis.Style = .{ .fg = .{ .index = 25 }, .bg = .{ .index = 153 } };
    var cells = [_]vaxis.Cell{ .{}, .{ .style = colored } };
    paintDefaults(&cells);
    try std.testing.expect(cells[0].style.bg.eql(Palette.light.base_bg));
    try std.testing.expect(cells[0].style.fg.eql(Palette.light.base_fg));
    try std.testing.expect(cells[1].style.bg.eql(.{ .index = 153 }));
    try std.testing.expect(cells[1].style.fg.eql(.{ .index = 25 }));
}

/// The theme for a terminal background: light when its luminance is past
/// the middle.
pub fn themeOf(background: [3]u8) Theme {
    // Rec. 709 luma weights, times 10000.
    const y = 2126 * @as(u32, background[0]) + 7152 * @as(u32, background[1]) +
        722 * @as(u32, background[2]);
    return if (y > 10000 * 255 / 2) .light else .dark;
}

test "mixed grays: steps from the terminal's background to its text" {
    const saved = .{ palette, theme, terminal_bg, terminal_fg, truecolor };
    defer palette, theme, terminal_bg, terminal_fg, truecolor = saved;
    truecolor = true;
    terminal_bg = .{ 0xfd, 0xf6, 0xe3 }; // Solarized light
    terminal_fg = .{ 0x65, 0x7b, 0x83 };
    useTheme(.light);
    try std.testing.expect(palette.base_bg.eql(.{ .rgb = .{ 0xfd, 0xf6, 0xe3 } }));
    try std.testing.expect(palette.bar_bg.eql(.{ .rgb = .{ 0xed, 0xe9, 0xd9 } }));
    // Hues stay the palette's.
    try std.testing.expect(palette.accent.eql(Palette.light.accent));
    // Dark colors on that light terminal: the indexed grays.
    useTheme(.dark);
    try std.testing.expect(palette.bar_bg.eql(Palette.dark.bar_bg));
    // Without 24-bit colors, too.
    truecolor = false;
    useTheme(.light);
    try std.testing.expect(palette.bar_bg.eql(Palette.light.bar_bg));
}

test themeOf {
    try std.testing.expectEqual(Theme.dark, themeOf(.{ 0, 0, 0 }));
    try std.testing.expectEqual(Theme.dark, themeOf(.{ 0x28, 0x2c, 0x34 }));
    try std.testing.expectEqual(Theme.light, themeOf(.{ 0xff, 0xff, 0xff }));
    try std.testing.expectEqual(Theme.light, themeOf(.{ 0xfd, 0xf6, 0xe3 }));
    // Solarized dark: blue-ish, dark.
    try std.testing.expectEqual(Theme.dark, themeOf(.{ 0x00, 0x2b, 0x36 }));
}

test "palettes: the light one differs where the background shows" {
    const d = Palette.dark;
    const l = Palette.light;
    const fields = .{ "bar_bg", "panel_bg", "select_bg", "accent_bg", "on_accent", "on_color" };
    inline for (fields) |name| {
        try std.testing.expect(!@field(d, name).eql(@field(l, name)));
    }
}

/// `── name ───`, faint: where a group starts, in the list and on the board.
pub fn divider(line: Window, name: []const u8) void {
    line.fill(.{ .char = .{ .grapheme = "─", .width = 1 }, .style = .{ .fg = palette.faint } });
    // Narrow: the rule alone.
    const w = line.gwidth(name);
    if (w + 6 > line.width) return;
    line.child(.{ .x_off = 2, .width = w + 2 }).fill(.{ .style = .{} });
    _ = text(line, 3, 0, name, .{ .fg = palette.muted });
}

pub fn healthColor(h: issuez.schedule.Health) vaxis.Color {
    return switch (h) {
        .on_track => palette.ok,
        .at_risk => palette.medium,
        .overdue => palette.err,
        .done => palette.done,
        .no_date => palette.muted,
        .retired => palette.faint,
    };
}

pub fn healthGlyph(h: issuez.schedule.Health) []const u8 {
    return switch (h) {
        .on_track => "●",
        .at_risk => "▲",
        .overdue => "✕",
        .done => "✓",
        .no_date => "○",
        .retired => "–",
    };
}

/// `12 open · 30 done`: what the view's filter holds, at the right of its
/// bar, ending before `end`; nothing when it doesn't fit after `from`.
pub fn drawCounts(f: Frame, bar: Window, from: u16, end: u16, c: filter.Counts) void {
    const t = f.fmt("{d} open · {d} done", .{ c.open, c.done });
    const w = bar.gwidth(t);
    if (@as(u32, from) + 2 + w > end) return;
    _ = text(bar, end - w, 0, t, .{ .fg = palette.muted, .bg = palette.panel_bg });
}

/// The widest `done/total` for totals up to `max_total`: the room every
/// badge of a list or board takes for its count, so that they line up.
pub fn progressTextWidth(max_total: u32) u16 {
    const digits: u16 = std.math.log10_int(@max(max_total, 1)) + 1;
    return 2 * digits + 1;
}

/// How wide `progressBadge` draws, with a bar of `bar` cells and `tw` for
/// the count.
pub fn progressWidth(tw: u16, bar: u16) u16 {
    return if (bar == 0) tw else bar + 1 + tw;
}

/// Sub-issues at a glance: a bar of `bar` cells (none for 0), then
/// `done/total` right-aligned in `tw` cells, in bold: the accent's color
/// while some are open, `ok`'s once all are done.
pub fn progressBadge(
    f: Frame,
    win: Window,
    col: u16,
    row: u16,
    bar: u16,
    tw: u16,
    p: issuez.projection.Progress,
    bg: vaxis.Color,
) void {
    if (bar > 0) progressBar(win, col, row, bar, p.closed, 0, p.total, bg);
    const t = f.fmt("{d}/{d}", .{ p.closed, p.total });
    const x = (if (bar == 0) col else col + bar + 1) + (tw -| @as(u16, @intCast(t.len)));
    const fg = if (p.closed >= p.total) palette.ok else palette.accent;
    _ = text(win, x, row, t, .{ .fg = fg, .bg = bg, .bold = true });
}

const eighths = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };

/// A bar of `width` cells: `done` of `total` solid, then `active` lighter,
/// then the rest faint, in eighths of a cell.
pub fn progressBar(
    win: Window,
    col: u16,
    row: u16,
    width: u16,
    done: u32,
    active: u32,
    total: u32,
    bg: vaxis.Color,
) void {
    if (width == 0 or row >= win.height) return;
    const cells: u64 = width;
    const done_8: u64 = if (total == 0) 0 else @as(u64, done) * cells * 8 / total;
    const active_8: u64 = if (total == 0) 0 else @as(u64, done + active) * cells * 8 / total;
    var x: u16 = 0;
    while (x < width) : (x += 1) {
        const lo: u64 = @as(u64, x) * 8;
        const cell = win.child(.{ .x_off = col + x, .y_off = row, .width = 1, .height = 1 });
        if (done_8 >= lo + 8) {
            _ = text(cell, 0, 0, "█", .{ .fg = palette.ok, .bg = bg });
        } else if (active_8 >= lo + 8) {
            // Partly done, the rest in progress: the done part shows.
            const part = done_8 -| lo;
            if (part > 0) {
                _ = text(
                    cell,
                    0,
                    0,
                    eighths[@intCast(part)],
                    .{ .fg = palette.ok, .bg = palette.low },
                );
            } else _ = text(cell, 0, 0, "█", .{ .fg = palette.low, .bg = bg });
        } else if (done_8 > lo) {
            _ = text(
                cell,
                0,
                0,
                eighths[@intCast(done_8 - lo)],
                .{ .fg = palette.ok, .bg = palette.faint_bg },
            );
        } else if (active_8 > lo) {
            _ = text(
                cell,
                0,
                0,
                eighths[@intCast(active_8 - lo)],
                .{ .fg = palette.low, .bg = palette.faint_bg },
            );
        } else {
            _ = text(cell, 0, 0, " ", .{ .bg = palette.faint_bg });
        }
    }
}

pub fn priorityColor(p: ?[]const u8) vaxis.Color {
    const v = p orelse return palette.faint;
    if (std.mem.eql(u8, v, "critical")) return palette.critical;
    if (std.mem.eql(u8, v, "high")) return palette.high;
    if (std.mem.eql(u8, v, "medium")) return palette.medium;
    if (std.mem.eql(u8, v, "low")) return palette.low;
    return palette.muted;
}

/// Prints one line at a cell, clipped to the window, with `…` when cut.
/// Returns the columns used.
pub fn text(win: Window, col: u16, row: u16, s: []const u8, style: Style) u16 {
    if (col >= win.width or row >= win.height or s.len == 0) return 0;
    const res = win.printSegment(.{ .text = s, .style = style }, .{
        .row_offset = row,
        .col_offset = col,
        .wrap = .none,
    });
    if (res.overflow and win.width > 0) {
        win.writeCell(
            win.width - 1,
            row,
            .{ .char = .{ .grapheme = "…", .width = 1 }, .style = style },
        );
        return win.width - col;
    }
    return res.col -| col;
}

/// One row written left to right: each piece goes after the last.
pub const Line = struct {
    f: Frame,
    win: Window,
    x: u16 = 0,
    y: u16 = 0,
    /// Behind pieces whose style has none.
    bg: vaxis.Color = .default,

    pub fn text(l: *Line, s: []const u8, style_in: Style) void {
        var style = style_in;
        if (style.bg == .default) style.bg = l.bg;
        l.x += ui.text(l.win, l.x, l.y, s, style);
    }

    /// `text`, then a gap of one column.
    pub fn word(l: *Line, s: []const u8, style: Style) void {
        l.text(s, style);
        l.x += 1;
    }

    pub fn button(l: *Line, label: []const u8, target: Target, style: Style) Allocator.Error!void {
        l.x += try ui.button(l.f, l.win, l.x, l.y, label, target, style);
    }
};

/// Paints a row's background.
pub fn fillRow(win: Window, row: u16, style: Style) void {
    if (row >= win.height) return;
    win.child(.{ .y_off = row, .height = 1 }).fill(.{ .style = style });
}

/// ` label ` on a button background, clickable. Returns its width.
pub fn button(
    f: Frame,
    win: Window,
    col: u16,
    row: u16,
    label: []const u8,
    target: Target,
    style: Style,
) Allocator.Error!u16 {
    if (col >= win.width or row >= win.height) return 0;
    const w: u16 = @intCast(@min(win.gwidth(label) + 2, win.width - col));
    const b = win.child(.{ .x_off = col, .y_off = row, .width = w, .height = 1 });
    b.fill(.{ .style = style });
    _ = text(b, 1, 0, label, style);
    try f.hit(b, target);
    return w;
}

pub fn buttonStyle(active: bool) Style {
    return if (active)
        .{ .fg = palette.on_accent, .bg = palette.accent_bg, .bold = true }
    else
        .{ .fg = palette.button_fg, .bg = palette.button_bg };
}

/// A box with a title in its top border; returns the inside.
pub fn panel(win: Window, title: []const u8, style: Style) Window {
    win.fill(.{ .style = style });
    const inner = win.child(.{
        .border = .{ .where = .all, .style = .{ .fg = palette.accent, .bg = style.bg } },
    });
    if (title.len > 0 and win.width > 4) {
        _ = text(win, 2, 0, title, .{ .fg = palette.accent, .bg = style.bg, .bold = true });
    }
    return inner;
}

/// A view's filter: the `/` and its box, on a bar filled for it. Returns the
/// column after them.
pub fn filterBox(
    f: Frame,
    bar: Window,
    input: *TextArea,
    focused: bool,
    width: u16,
    placeholder: []const u8,
) Allocator.Error!u16 {
    const bg = palette.panel_bg;
    bar.fill(.{ .style = .{ .bg = bg } });
    const fg = if (focused) palette.accent else palette.muted;
    const col = 1 + text(bar, 1, 0, "/ ", .{ .fg = fg, .bg = bg });
    const box = bar.child(.{ .x_off = col, .width = width, .height = 1 });
    try input.draw(f.arena, box, .{ .bg = palette.input_bg }, focused, placeholder);
    try f.hit(box, .search);
    return col + width + 2;
}

/// Scrolls so that the row `selected` is among `rows` shown.
pub fn keepInView(scroll: *u32, selected: u32, rows: u32) void {
    if (selected < scroll.*) scroll.* = selected;
    if (rows > 0 and selected >= scroll.* + rows) scroll.* = selected - rows + 1;
}

/// A table's scroll for this frame: to the selection when asked to follow
/// it, and never past the last of `rows`.
pub fn settleScroll(scroll: *u32, follow: *bool, selected: u32, rows: usize, visible: u16) void {
    if (follow.*) keepInView(scroll, selected, visible);
    follow.* = false;
    scroll.* = @min(scroll.*, @as(u32, @intCast(rows -| visible)));
}

/// The row a table's movement key goes to, before clamping; null for any
/// other key.
pub fn rowKey(k: vaxis.Key, selected: u32, rows: usize, visible: u16) ?i64 {
    const K = vaxis.Key;
    const sel: i64 = selected;
    const page: i64 = @max(visible, 2) - 1;
    if (k.matches(K.down, .{}) or k.matches('j', .{})) return sel + 1;
    if (k.matches(K.up, .{}) or k.matches('k', .{})) return sel - 1;
    if (k.matches(K.page_down, .{}) or k.matches('d', .{ .ctrl = true })) return sel + page;
    if (k.matches(K.page_up, .{}) or k.matches('u', .{ .ctrl = true })) return sel - page;
    if (k.matches(K.home, .{}) or k.matches('g', .{})) return 0;
    if (k.matches(K.end, .{}) or k.matches('G', .{})) return @as(i64, @intCast(rows)) - 1;
    return null;
}

/// A centered child of at most `w` by `h`.
pub fn centered(win: Window, w: u16, h: u16) Window {
    const cw = @min(w, win.width);
    const ch = @min(h, win.height);
    return win.child(.{
        .x_off = @intCast((win.width - cw) / 2),
        .y_off = @intCast((win.height - ch) / 2),
        .width = cw,
        .height = ch,
    });
}

/// "5m", "3h", "2d", "4w", or the date for older times.
pub fn ago(f: Frame, t: i64) []const u8 {
    const d = f.now - t;
    if (d < 60) return "now";
    if (d < 3600) return f.fmt("{d}m", .{@divFloor(d, 60)});
    if (d < 86400) return f.fmt("{d}h", .{@divFloor(d, 3600)});
    if (d < 86400 * 14) return f.fmt("{d}d", .{@divFloor(d, 86400)});
    if (d < 86400 * 60) return f.fmt("{d}w", .{@divFloor(d, 86400 * 7)});
    return date(f, t);
}

/// `YYYY-MM-DD`, in UTC.
pub fn date(f: Frame, t: i64) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(t, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return f.fmt("{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 });
}

/// "1h30m", like `git issue` writes estimates.
pub fn duration(f: Frame, minutes: u32) []const u8 {
    const h = minutes / 60;
    const m = minutes % 60;
    if (h == 0) return f.fmt("{d}m", .{m});
    if (m == 0) return f.fmt("{d}h", .{h});
    return f.fmt("{d}h{d}m", .{ h, m });
}

test "hits: topmost wins, modal barrier" {
    const gpa = std.testing.allocator;
    var screen = try vaxis.Screen.init(
        gpa,
        .{ .rows = 10, .cols = 20, .x_pixel = 0, .y_pixel = 0 },
    );
    defer screen.deinit(gpa);
    const win: Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 20,
        .height = 10,
        .screen = &screen,
    };
    var hits: Hits = .{};
    defer hits.deinit(gpa);
    try hits.add(gpa, win, .{ .row = 0 });
    try hits.add(gpa, win.child(.{ .x_off = 2, .y_off = 3, .width = 4, .height = 1 }), .tree);
    try std.testing.expect(hits.find(3, 3).?.target.eql(.tree));
    try std.testing.expectEqual(@as(u16, 1), hits.find(3, 3).?.x);
    try std.testing.expect(hits.find(0, 0).?.target.eql(.{ .row = 0 }));
    hits.modal();
    try std.testing.expect(hits.find(0, 0).?.target.eql(.backdrop));
}
