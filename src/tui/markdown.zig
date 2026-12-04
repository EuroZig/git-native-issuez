//! Descriptions and comments as Markdown in the detail view: markdown-term's
//! blocks, wrapped with the widths vaxis draws and painted in the palette.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const issuez = @import("issuez");
const term = @import("markdown-term");

const ui = @import("ui.zig");
const text_mod = @import("text.zig");

const palette = &ui.palette;

/// A text's blocks, measured for one width.
pub const Doc = struct {
    blocks: []const term.Block,
    layouts: []const term.BlockLayout,
    /// The row each block starts on, after its gap.
    starts: []const usize,
    /// Per block: the image drawn in it, for an image block whose
    /// attachment the terminal shows.
    pictures: []const ?Picture,
    /// Per block: the source lines it was built from, for selecting and
    /// copying the text as written; null for a block that shows nothing
    /// (a blank line).
    lines: []const ?Lines,
    /// Rows, gaps included.
    height: usize,
};

/// Source lines `first` to `last`, both included, counted from 0. The
/// text's line breaks are the source's: tabs and `<img>` tags are
/// rewritten within their line.
pub const Lines = struct { first: u32, last: u32 };

/// An image in a block: right of its quote bars, `cols` by the block's
/// rows.
pub const Picture = struct {
    image: vaxis.Image,
    /// Where the image starts: the block's prefix.
    x: u16,
    cols: u16,
};

/// The images a text may show: its issue's attachments, by
/// `attachment:<uuid>` links. Without `images`, or a cell size, their
/// captions name them.
pub const Pictures = struct {
    images: ?ui.Images,
    issue_id: []const u8,
    attachments: []const Attachment,
    /// The mirrors' records of forge URLs (`Snapshot.image_urls`).
    known: []const forge_images.Known = &.{},
    /// A cell's size in pixels.
    cell_w: u16,
    cell_h: u16,

    /// For `win`'s terminal; images only if it says its size in pixels.
    pub fn of(
        images: ?ui.Images,
        issue_id: []const u8,
        attachments: []const Attachment,
        known: []const forge_images.Known,
        win: *const ui.Window,
    ) Pictures {
        const screen = win.screen;
        const cw = if (screen.width == 0) 0 else screen.width_pix / screen.width;
        const ch = if (screen.height == 0) 0 else screen.height_pix / screen.height;
        return .{
            .images = images,
            .issue_id = issue_id,
            .attachments = attachments,
            .known = known,
            .cell_w = cw,
            .cell_h = ch,
        };
    }
};

const Attachment = issuez.model.issue.Attachment;
const forge_images = issuez.mirror.images;
const scheme = "attachment:";

/// The tallest an image is drawn, in rows.
pub const max_image_rows = 24;

/// `text` rendered `width` columns wide, allocated in `arena` (one frame's);
/// null when it is larger than git issue writes, to show it as it is.
/// With `pictures`, the images it links stand alone show as images.
pub fn layout(
    arena: Allocator,
    text: []const u8,
    width: u16,
    measure: term.Measure,
    pictures: ?Pictures,
) Allocator.Error!?Doc {
    if (text.len > (issuez.Limits{}).max_body_bytes) return null;
    const source = try imgTags(arena, text_mod.expandTabs(arena, text));
    const nodes = try term.markdown.parse(arena, source, .{});
    const doc = try term.build(arena, nodes);
    const blocks = try arena.dupe(term.Block, doc.blocks);
    const layouts = try arena.alloc(term.BlockLayout, blocks.len);
    const starts = try arena.alloc(usize, blocks.len);
    const placed = try arena.alloc(?Picture, blocks.len);
    var row: usize = 0;
    for (blocks, layouts, starts, placed, 0..) |*block, *l, *start, *pic, n| {
        if (n > 0) row += block.gap_before;
        var options: term.LayoutOptions = .{ .width = @max(width, 1), .measure = measure };
        pic.* = null;
        if (block.kind == .image) {
            const a = if (pictures) |p| try attachmentOf(arena, p, block.kind.image) else null;
            if (pictures) |p| if (a) |att| {
                if (place(p, att.*, block.*, options.width, measure)) |fit| {
                    pic.* = fit.picture;
                    options.image_height = fit.rows;
                }
            };
            // Not drawn: the caption says which attachment it is.
            if (pic.* == null) if (a) |att| {
                block.spans = try captioned(arena, block.spans, att.*);
            };
        }
        l.* = try term.layoutBlock(arena, block.*, options);
        start.* = row;
        row += l.height;
    }
    return .{
        .blocks = blocks,
        .layouts = layouts,
        .starts = starts,
        .pictures = placed,
        .lines = try sourceLines(arena, source, blocks),
        .height = row,
    };
}

/// Each block's source lines: those its text is sliced from (markdown-term
/// keeps slices of the source, a block a line or so), and for a block
/// with no text of the source (a rule, say) the next line written after
/// the block before.
fn sourceLines(
    arena: Allocator,
    source: []const u8,
    blocks: []const term.Block,
) Allocator.Error![]const ?Lines {
    var starts: std.ArrayList(u32) = .empty;
    try starts.append(arena, 0);
    for (source, 0..) |ch, n| if (ch == '\n') try starts.append(arena, @intCast(n + 1));
    const out = try arena.alloc(?Lines, blocks.len);
    var next: u32 = 0;
    for (blocks, out) |block, *l| {
        var range: Range = .{ .source = source };
        for (block.spans) |sp| range.add(sp.text);
        switch (block.kind) {
            .image => |path| range.add(path),
            .table => |table| for (table.columns) |col| {
                for (col.header) |sp| range.add(sp.text);
                for (col.values) |cell| for (cell) |sp| range.add(sp.text);
            },
            else => {},
        }
        const found: Lines = if (range.end) |end| .{
            .first = lineAt(starts.items, range.start),
            .last = lineAt(starts.items, end),
        } else if (shows(block)) blk: {
            // Past blank lines and a code block's closing fence, to the
            // line this block was written on.
            var at = @min(next, @as(u32, @intCast(starts.items.len - 1)));
            while (at + 1 < starts.items.len) : (at += 1) {
                const t = lineText(source, starts.items, at);
                if (!blank(t) and !isFence(t)) break;
            }
            break :blk .{ .first = at, .last = at };
        } else {
            l.* = null;
            continue;
        };
        l.* = found;
        next = @max(next, found.last + 1);
    }
    return out;
}

/// The bytes of `source` some texts are sliced from.
const Range = struct {
    source: []const u8,
    start: usize = 0,
    /// The last byte's offset; null until a text of the source is added.
    end: ?usize = null,

    fn add(r: *Range, t: []const u8) void {
        if (t.len == 0) return;
        const base = @intFromPtr(r.source.ptr);
        const at = @intFromPtr(t.ptr);
        if (at < base or at + t.len > base + r.source.len) return;
        const first = at - base;
        const last = first + t.len - 1;
        if (r.end) |e| {
            r.start = @min(r.start, first);
            r.end = @max(e, last);
        } else {
            r.start = first;
            r.end = last;
        }
    }
};

/// The line holding byte `offset`, by the lines' starts.
fn lineAt(starts: []const u32, offset: usize) u32 {
    var lo: usize = 0;
    var hi: usize = starts.len;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (starts[mid] <= offset) lo = mid else hi = mid;
    }
    return @intCast(lo);
}

fn lineText(source: []const u8, starts: []const u32, n: u32) []const u8 {
    const end = if (n + 1 < starts.len) starts[n + 1] - 1 else source.len;
    return source[starts[n]..end];
}

fn blank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t\r").len == 0;
}

/// Whether a block without text of the source shows anything.
fn shows(block: term.Block) bool {
    if (block.kind != .normal) return true;
    for (block.spans) |sp| if (!blank(sp.text)) return true;
    return false;
}

/// `l` of `text`, widened so code fences come in pairs: a code block's
/// lines are copied with the fences around them.
pub fn balanced(text: []const u8, l: Lines) Lines {
    var out = l;
    var fences: u32 = 0;
    var n: u32 = l.first;
    while (n <= l.last) : (n += 1) fences += @intFromBool(isFence(sourceText(text, .{
        .first = n,
        .last = n,
    })));
    var inside = fences;
    // Fences before the range: odd means it starts inside a code block.
    n = 0;
    var before: u32 = 0;
    while (n < l.first) : (n += 1) before += @intFromBool(isFence(sourceText(text, .{
        .first = n,
        .last = n,
    })));
    if (before % 2 == 1) {
        // Back to the opening fence.
        while (out.first > 0) {
            out.first -= 1;
            if (isFence(sourceText(text, .{ .first = out.first, .last = out.first }))) break;
        }
        inside += 1;
    }
    if (inside % 2 == 1) {
        // On to the closing fence.
        const lines: u32 = @intCast(std.mem.countScalar(u8, text, '\n') + 1);
        while (out.last + 1 < lines) {
            out.last += 1;
            if (isFence(sourceText(text, .{ .first = out.last, .last = out.last }))) break;
        }
    }
    return out;
}

fn isFence(line: []const u8) bool {
    const bare = std.mem.trimStart(u8, line, " >");
    return std.mem.startsWith(u8, bare, "```") or std.mem.startsWith(u8, bare, "~~~");
}

/// Lines `l` of `text`, as written.
pub fn sourceText(text: []const u8, l: Lines) []const u8 {
    var n: u32 = 0;
    var start: usize = 0;
    while (n < l.first) : (n += 1) {
        start = (std.mem.findScalarPos(u8, text, start, '\n') orelse return "") + 1;
    }
    var end = start;
    while (true) : (n += 1) {
        end = std.mem.findScalarPos(u8, text, end, '\n') orelse return text[start..];
        if (n == l.last) return text[start..end];
        end += 1;
    }
}

/// The attachment an image's path is: `attachment:<uuid>`, or a forge's
/// URL for it (`forge_images.attachmentFor`).
fn attachmentOf(
    arena: Allocator,
    p: Pictures,
    path: []const u8,
) Allocator.Error!?*const Attachment {
    const id = if (std.mem.startsWith(u8, path, scheme)) path[scheme.len..] else blk: {
        const named = try arena.alloc(forge_images.Named, p.attachments.len);
        for (p.attachments, named) |a, *n| n.* = .{ .id = a.id, .name = a.name };
        break :blk forge_images.attachmentFor(path, p.known, named) orelse return null;
    };
    for (p.attachments) |*a| if (std.mem.eql(u8, a.id, id)) return a;
    return null;
}

const Fit = struct { picture: Picture, rows: u16 };

/// `a` as an image right of `block`'s prefix: as wide as it is, or the
/// width there, and at most `max_image_rows` tall.
fn place(
    p: Pictures,
    a: Attachment,
    block: term.Block,
    width: u16,
    measure: term.Measure,
) ?Fit {
    const x = prefixWidth(block, measure);
    const room = width -| x;
    if (room == 0 or p.cell_w == 0 or p.cell_h == 0) return null;
    const images = p.images orelse return null;
    const image = images.load(p.issue_id, a) orelse return null;
    if (image.width == 0 or image.height == 0) return null;
    // Scaled down to fit, never up.
    const w: f64 = @floatFromInt(image.width);
    const h: f64 = @floatFromInt(image.height);
    const cw: f64 = @floatFromInt(p.cell_w);
    const ch: f64 = @floatFromInt(p.cell_h);
    const room_w = @as(f64, @floatFromInt(room)) * cw;
    const scale = @min(1.0, @min(room_w / w, max_image_rows * ch / h));
    const cols: u16 = @intFromFloat(@max(1, @ceil(w * scale / cw)));
    const rows: u16 = @intFromFloat(@max(1, @ceil(h * scale / ch)));
    return .{ .picture = .{ .image = image, .x = x, .cols = @min(cols, room) }, .rows = rows };
}

fn prefixWidth(block: term.Block, measure: term.Measure) u16 {
    var widest: usize = 0;
    for ([_][]const term.Span{ block.prefix, block.continuation }) |spans| {
        var n: usize = 0;
        for (spans) |span| n += measure.textWidth(span.text);
        widest = @max(widest, n);
    }
    return @intCast(@min(widest, std.math.maxInt(u16)));
}

/// "Image: alt", then the attachment's name and size.
fn captioned(
    arena: Allocator,
    spans: []const term.Span,
    a: Attachment,
) Allocator.Error![]const term.Span {
    const out = try arena.alloc(term.Span, spans.len + 1);
    @memcpy(out[0..spans.len], spans);
    out[spans.len] = .{
        .text = try std.fmt.allocPrint(arena, "  {s}, {Bi:.0}", .{ a.name, a.size }),
        .style = .{ .dim = true },
    };
    return out;
}

/// GitHub writes pasted images as HTML: each `<img ... src="..." ...>` as
/// `![alt](src)`, so it reads as an image. Not in fenced code.
pub fn imgTags(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, "<img") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var fence: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        const bare = std.mem.trimStart(u8, line, " >");
        if (fence) |f| {
            if (std.mem.startsWith(u8, bare, f)) fence = null;
            try out.appendSlice(arena, line);
            continue;
        }
        if (std.mem.startsWith(u8, bare, "```")) fence = "```";
        if (std.mem.startsWith(u8, bare, "~~~")) fence = "~~~";
        if (fence != null) {
            try out.appendSlice(arena, line);
            continue;
        }
        var i: usize = 0;
        while (std.mem.findPos(u8, line, i, "<img")) |at| {
            const end = std.mem.findScalarPos(u8, line, at, '>') orelse break;
            const tag = line[at .. end + 1];
            const after = if (tag.len > 4) tag[4] else ' ';
            const src = attr(tag, "src");
            if (src == null or !(after == ' ' or after == '\t' or after == '/')) {
                try out.appendSlice(arena, line[i .. end + 1]);
                i = end + 1;
                continue;
            }
            try out.appendSlice(arena, line[i..at]);
            try out.print(arena, "![{s}]({s})", .{ attr(tag, "alt") orelse "", src.? });
            i = end + 1;
        }
        try out.appendSlice(arena, line[i..]);
    }
    return out.items;
}

/// An attribute's value in a tag, quoted with " or '.
fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.findPos(u8, tag, i, name)) |at| {
        i = at + name.len;
        if (at == 0 or !std.ascii.isWhitespace(tag[at - 1])) continue;
        var k = at + name.len;
        while (k < tag.len and tag[k] == ' ') k += 1;
        if (k >= tag.len or tag[k] != '=') continue;
        k += 1;
        while (k < tag.len and tag[k] == ' ') k += 1;
        if (k >= tag.len or (tag[k] != '"' and tag[k] != '\'')) continue;
        const q = tag[k];
        const close = std.mem.findScalarPos(u8, tag, k + 1, q) orelse return null;
        const value = tag[k + 1 .. close];
        // Markdown would end the link at these.
        if (std.mem.findAny(u8, value, " ()[]") != null) return null;
        return value;
    }
    return null;
}

/// Paints `doc` from its row `from` on into `win`, which is as wide as the
/// width it was measured for.
pub fn paint(win: ui.Window, doc: Doc, from: usize, measure: term.Measure) void {
    const region: term.Region = .{
        .surface = .{ .context = @constCast(&win), .writeCellFn = writeCell },
        .width = win.width,
        .height = win.height,
    };
    for (doc.blocks, doc.layouts, doc.starts, doc.pictures) |block, l, start, pic| {
        const end = start + l.height;
        if (end <= from) continue;
        if (start >= from + win.height) break;
        const skipped = from -| start;
        const y: u16 = @intCast(start -| from);
        const height: u16 = @intCast(@min(l.height - skipped, win.height - y));
        const part = region.child(.{ .y_off = y, .height = height });
        if (pic) |p| {
            _ = term.paintPrefix(part, block, skipped, measure);
            drawPicture(win.child(.{
                .x_off = p.x,
                .y_off = y,
                .width = p.cols,
                .height = height,
            }), p, l.height, skipped);
        } else term.paintBlock(part, block, l, skipped, measure);
    }
}

/// The rows of `p` from `skipped` on that fit `win`: the image clipped to
/// them, scaled to the cells.
fn drawPicture(win: ui.Window, p: Picture, rows: usize, skipped: usize) void {
    if (win.height == 0 or rows == 0) return;
    const h: usize = p.image.height;
    const top: u16 = @intCast(h * skipped / rows);
    const bottom: u16 = @intCast(@min(h, h * (skipped + win.height) / rows));
    p.image.draw(win, .{
        .clip_region = .{ .y = top, .height = bottom -| top },
        .size = .{ .rows = win.height, .cols = p.cols },
    }) catch {};
}

/// Measures with the width method vaxis detected, so wrapping matches what
/// it draws. `win` must outlive the measure.
pub fn measureOf(win: *const ui.Window) term.Measure {
    return .{ .context = &win.screen.width_method, .widthFn = measureWidth };
}

fn measureWidth(context: ?*const anyopaque, grapheme: []const u8) u16 {
    const method: *const vaxis.gwidth.Method = @ptrCast(@alignCast(context.?));
    return vaxis.gwidth.gwidth(grapheme, method.*);
}

fn writeCell(context: *anyopaque, col: u16, row: u16, cell: term.Cell) void {
    const win: *const ui.Window = @ptrCast(@alignCast(context));
    win.writeCell(col, row, .{
        .char = .{ .grapheme = cell.grapheme, .width = cell.width },
        .style = styleOf(cell.style),
        .link = if (cell.link) |uri| .{ .uri = uri } else .{},
        .wrapped = cell.wrapped,
    });
}

fn styleOf(style: term.Style) ui.Style {
    return .{
        .fg = fgOf(style.fg),
        .bg = bgOf(style.bg),
        .ul_style = if (style.underline) .single else .off,
        .bold = style.bold,
        .dim = style.dim,
        .italic = style.italic,
        .reverse = style.reverse,
        .strikethrough = style.strikethrough,
    };
}

/// markdown-term's ANSI colors as the palette's.
fn fgOf(color: term.Color) vaxis.Color {
    return switch (color) {
        .default => .default,
        .rgb => |rgb| .{ .rgb = rgb },
        .index => |n| switch (n) {
            // Code.
            2 => palette.ok,
            // Level 4 headings, alerts.
            3 => palette.medium,
            // Links, and markers and quote bars.
            4, 6 => palette.accent,
            // Emoji shortcodes.
            5 => palette.done,
            // Table borders.
            8 => palette.faint,
            // On a heading's or a table header's bar.
            15 => .default,
            else => .{ .index = n },
        },
    };
}

fn bgOf(color: term.Color) vaxis.Color {
    return switch (color) {
        .default => .default,
        .rgb => |rgb| .{ .rgb = rgb },
        .index => |n| switch (n) {
            // Code blocks and spans, striped table rows.
            0 => palette.panel_bg,
            // Headings and table headers.
            4, 5 => palette.accent_bg,
            else => .{ .index = n },
        },
    };
}

test "layout: any bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x6d64);
    const alphabet = "#*_`[]()!>-+|:~=\\ \n\tab1.\xc3\xa4\xff";
    var buf: [256]u8 = undefined;
    for (0..2000) |_| {
        const len = prng.random().uintAtMost(usize, buf.len);
        for (buf[0..len]) |*c| c.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        _ = try layout(arena.allocator(), buf[0..len], 20, .unicode, null);
    }
}

test "layout: larger than git issue writes is shown as it is" {
    const text = try std.testing.allocator.alloc(u8, (issuez.Limits{}).max_body_bytes + 1);
    defer std.testing.allocator.free(text);
    @memset(text, '*');
    try std.testing.expectEqual(null, try layout(std.testing.allocator, text, 20, .unicode, null));
}

test imgTags {
    const a = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t = std.testing;
    try t.expectEqualStrings(
        "> ![image](attachment:x)\n> \n> after",
        try imgTags(
            arena,
            "> <img width=\"452\" height=\"131\" alt=\"image\" " ++
                "src=\"attachment:x\" />\n> \n> after",
        ),
    );
    try t.expectEqualStrings("a ![](u.png) b", try imgTags(arena, "a <img src='u.png'> b"));
    // Not an image tag, no src, in code: as written.
    try t.expectEqualStrings("<imgx src=\"u\">", try imgTags(arena, "<imgx src=\"u\">"));
    try t.expectEqualStrings("<img alt=\"x\">", try imgTags(arena, "<img alt=\"x\">"));
    try t.expectEqualStrings(
        "```\n<img src=\"u\">\n```\n![](v)",
        try imgTags(arena, "```\n<img src=\"u\">\n```\n<img src=\"v\">"),
    );
    // Unclosed tag, odd quotes: as written.
    try t.expectEqualStrings("<img src=\"u", try imgTags(arena, "<img src=\"u"));
}

const TestImages = struct {
    loads: u32 = 0,

    fn load(context: *anyopaque, issue_id: []const u8, att: Attachment) ?vaxis.Image {
        _ = issue_id;
        const self: *TestImages = @ptrCast(@alignCast(context));
        self.loads += 1;
        if (att.media != .png) return null;
        // 400×100 pixels.
        return .init(7, 400, 100);
    }
};

fn testAttachment(id: []const u8, media: issuez.format.attachment.Media) Attachment {
    return .{
        .id = id,
        .media = media,
        .size = 54775,
        .sha256 = .of(""),
        .name = "shot.png",
        .added_in = .{ .object_format = .sha1, .bytes = @splat(0) },
        .added_by = .{ .name = "T", .email = "t@e.x", .time = 0, .tz_offset_minutes = 0 },
    };
}

test "layout: an attachment image gets rows, scaled to the width" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: TestImages = .{};
    const atts = [_]Attachment{ testAttachment("aa", .png), testAttachment("bb", .jpeg) };
    // Cells 10×20 pixels: 400×100 is 40 columns by 5 rows.
    const pictures: Pictures = .{
        .images = .{ .context = &fake, .loadFn = TestImages.load },
        .issue_id = "i",
        .attachments = &atts,
        .cell_w = 10,
        .cell_h = 20,
    };
    const text = "Before\n\n> <img alt=\"image\" src=\"attachment:aa\" />\n\n" ++
        "![x](attachment:bb)\n\n![y](attachment:cc)";
    const doc = (try layout(arena, text, 80, .unicode, pictures)).?;
    var at: [3]usize = undefined;
    var found: usize = 0;
    for (doc.blocks, 0..) |b, n| if (b.kind == .image) {
        at[found] = n;
        found += 1;
    };
    try std.testing.expectEqual(@as(usize, 3), found);
    const pic = doc.pictures[at[0]].?;
    try std.testing.expectEqual(@as(u16, 40), pic.cols);
    try std.testing.expectEqual(@as(usize, 5), doc.layouts[at[0]].height);
    // Inside a quote: right of its bar.
    try std.testing.expect(pic.x > 0);
    // A JPEG isn't drawn: its caption names it.
    try std.testing.expectEqual(null, doc.pictures[at[1]]);
    const spans = doc.blocks[at[1]].spans;
    try std.testing.expect(std.mem.find(u8, spans[spans.len - 1].text, "shot.png") != null);
    // Not an attachment here: the plain caption.
    try std.testing.expectEqual(null, doc.pictures[at[2]]);
    // Narrower than the image: scaled to fit, same shape.
    const narrow = (try layout(arena, "![](attachment:aa)", 20, .unicode, pictures)).?;
    try std.testing.expectEqual(@as(u16, 20), narrow.pictures[0].?.cols);
    try std.testing.expectEqual(@as(usize, 3), narrow.layouts[0].height);
    // Without pictures, no images.
    const plain = (try layout(arena, text, 80, .unicode, null)).?;
    for (plain.pictures) |p| try std.testing.expectEqual(null, p);
    // A terminal without images: captions name the attachment.
    var no_images = pictures;
    no_images.images = null;
    const named = (try layout(arena, text, 80, .unicode, no_images)).?;
    try std.testing.expectEqual(null, named.pictures[at[0]]);
    const first = named.blocks[at[0]].spans;
    try std.testing.expect(std.mem.find(u8, first[first.len - 1].text, "shot.png") != null);
}

test "layout: a forge's image URL shows its attachment" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: TestImages = .{};
    var gh = testAttachment("aa", .png);
    gh.name = "ea5d8783-c491-48a4-a733-92957174c24d";
    var cb = testAttachment("bb", .png);
    cb.name = "3c1a9f20-7d4e-4b3a-9a51-0e5b6c7d8e9f";
    const atts = [_]Attachment{ gh, cb, testAttachment("cc", .png) };
    const known = [_]forge_images.Known{
        .{ .uuid = "cc", .url = "https://git.example.org/x/y.png" },
    };
    const pictures: Pictures = .{
        .images = .{ .context = &fake, .loadFn = TestImages.load },
        .issue_id = "i",
        .attachments = &atts,
        .known = &known,
        .cell_w = 10,
        .cell_h = 20,
    };
    const gh_url = "https://github.com/user-attachments/assets/" ++
        "ea5d8783-c491-48a4-a733-92957174c24d";
    const cb_url = "https://codeberg.org/o/r/attachments/" ++
        "3c1a9f20-7d4e-4b3a-9a51-0e5b6c7d8e9f";
    const text = "<img alt=\"gh\" src=\"" ++ gh_url ++ "\" />\n\n" ++
        "![cb](" ++ cb_url ++ ")\n\n" ++
        "![mirror](https://git.example.org/x/y.png)\n\n" ++
        "![elsewhere](https://example.com/z.png)";
    const doc = (try layout(arena, text, 80, .unicode, pictures)).?;
    var drawn: u32 = 0;
    var images: u32 = 0;
    for (doc.blocks, doc.pictures) |b, p| {
        if (b.kind == .image) images += 1;
        if (p != null) drawn += 1;
    }
    try std.testing.expectEqual(@as(u32, 4), images);
    // Not an attachment here: no image, no fetch.
    try std.testing.expectEqual(@as(u32, 3), drawn);
    try std.testing.expectEqual(@as(u32, 3), fake.loads);
}

test "layout: each block's source lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "# Title\n" ++ // 0
        "\n" ++
        "A paragraph\n" ++ // 2
        "over **two** lines.\n" ++ // 3
        "\n" ++
        "- one\n" ++ // 5
        "- two\n" ++ // 6
        "\n" ++
        "```zig\n" ++ // 8
        "const x = 1;\n" ++
        "```\n" ++ // 10
        "\n" ++
        "---\n" ++ // 12
        "\n" ++
        "> quoted\t<img src=\"u.png\">\n" ++ // 14
        "\n" ++
        "End."; // 16
    const doc = (try layout(arena, text, 80, .unicode, null)).?;
    var got: std.ArrayList(u8) = .empty;
    for (doc.lines) |line| if (line) |l| try got.print(arena, "{d}-{d} ", .{ l.first, l.last });
    // A line a block, the code's fence with its language too.
    try std.testing.expectEqualStrings("0-0 2-2 3-3 5-5 6-6 8-8 9-9 12-12 14-14 16-16 ", got.items);
    // Balanced: a code block's lines with both fences.
    const t = std.testing;
    try t.expectEqual(Lines{ .first = 8, .last = 10 }, balanced(text, .{ .first = 9, .last = 9 }));
    try t.expectEqual(Lines{ .first = 8, .last = 10 }, balanced(text, .{ .first = 8, .last = 9 }));
    try t.expectEqual(Lines{ .first = 2, .last = 3 }, balanced(text, .{ .first = 2, .last = 3 }));
    try std.testing.expectEqualStrings(
        "A paragraph\nover **two** lines.",
        sourceText(text, .{ .first = 2, .last = 3 }),
    );
    try std.testing.expectEqualStrings("End.", sourceText(text, .{ .first = 16, .last = 16 }));
    try std.testing.expectEqualStrings("", sourceText(text, .{ .first = 30, .last = 31 }));
}
