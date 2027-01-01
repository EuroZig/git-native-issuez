//! What a patch changes: its files and their lines, with the threads where
//! their lines are, those not submitted yet too. `App` reads it when the
//! patch, its drafts or the revision asked for change; the rows are laid
//! out from it once per width, and only those in view are drawn.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const ui = @import("ui.zig");
const store = @import("store.zig");
const text_mod = @import("text.zig");
const md_view = @import("markdown.zig");
const copy_mod = @import("copy.zig");
const patch_detail = @import("patch_detail.zig");
const patches_view = @import("patches_view.zig");
const modal = @import("modal.zig");
const AppState = @import("State.zig");

const diff_mod = issuez.backend.diff;
const model = issuez.model.patch;
const review_fmt = issuez.format.review;
const Oid = issuez.engine.Oid;
const Issue = issuez.engine.Issue;
const Id = store.Id;
const K = vaxis.Key;
const palette = &ui.palette;
const shortId = issuez.format.uuid.shortId;

/// Files with more changed lines start folded.
const long_file = 1500;
/// The file list, where the window has room for it beside the lines.
const tree_width = 34;
const min_width_with_tree = 110;

/// What is shown: the current revision, or an older one, or what changed
/// between two.
pub const Ask = struct {
    /// Null: the current one.
    revision: ?Oid = null,
    /// Compared with this one, commit by commit; null: with its base.
    since: ?Oid = null,
};

/// Lines of a file, or all of it, in the revision shown.
pub const Where = struct {
    revision: Oid,
    base: ?Oid,
    path: []const u8,
    side: review_fmt.Side,
    /// Null: the file.
    lines: ?review_fmt.Lines,
};

/// A comment kept here until the review is submitted.
pub const Draft = struct {
    id: Id,
    on: union(enum) {
        /// Its path in the modal arena.
        place: Where,
        reply_to: Oid,
        /// A new text for this one.
        edit: Oid,
    },
};

/// A verdict on the revision looked at.
pub const Review = struct { id: Id, verdict: review_fmt.Verdict, revision: Oid };

/// Read by `App`, in an arena of its own.
pub const Data = struct {
    /// The patch with your drafts as its newest comments.
    issue: Issue,
    /// Those that are drafts.
    drafts: []const Oid = &.{},
    /// What keeps them, to see that they changed.
    drafts_ref: ?Oid = null,
    /// The one shown.
    revision: model.Revision,
    diff: diff_mod.Diff = .{ .files = &.{} },
    /// With their places in this revision.
    threads: []const issuez.code.PlacedThread = &.{},
    /// Instead of the diff, with `Ask.since`.
    range: ?diff_mod.RangeDiff = null,
    /// Who wrote each revision's commit; null when it isn't here.
    authors: []const ?[]const u8 = &.{},

    pub fn isDraft(d: *const Data, comment: Oid) bool {
        for (d.drafts) |x| if (x.eql(comment)) return true;
        return false;
    }

    /// Who wrote the revision `head`: whoever synced first recorded it,
    /// which says nothing about it.
    fn authorOf(d: *const Data, head: Oid) ?[]const u8 {
        for (d.issue.patch.?.revisions, d.authors) |r, name| if (r.head.eql(head)) return name;
        return null;
    }

    fn hasDraft(d: *const Data, t: model.Thread) bool {
        for (t.replies) |r| if (d.isDraft(d.issue.comments[r].oid)) return true;
        return d.isDraft(d.issue.comments[t.root].oid);
    }
};

pub const Row = union(enum) {
    gap,
    file: u32,
    note: struct { file: u32, text: []const u8 },
    hunk: struct { file: u32, hunk: u32 },
    line: struct { file: u32, hunk: u32, line: u32 },
    /// Before drafts that are on no file: submitted with the rest, so
    /// seen here too.
    whole,
    /// Threads that are on no line shown, after the files.
    elsewhere,
    /// A comment's first line: who, when, where.
    comment: struct { file: ?u32, thread: u32, comment: u32, root: bool },
    text: struct { doc: u32, row: u32 },
    /// Of the comparison of two revisions.
    pair: u32,
    pair_line: struct { pair: u32, line: u32 },

    /// Whether the cursor stops there.
    fn stops(r: Row) bool {
        return switch (r) {
            .gap, .note, .text => false,
            else => true,
        };
    }
};

/// Where the cursor is, whatever the rows become.
const Place = union(enum) {
    top,
    file: []const u8,
    line: struct { path: []const u8, text: []const u8, old: u32, new: u32 },
    /// `key` is its `commentKey`: a draft is another commit once it is
    /// submitted.
    comment: struct { oid: Oid, key: ?u64 = null },
    pair: u32,

    fn dupe(p: Place, a: Allocator) Place {
        return switch (p) {
            .file => |path| .{ .file = a.dupe(u8, path) catch "" },
            .line => |l| .{ .line = .{
                .path = a.dupe(u8, l.path) catch "",
                .text = a.dupe(u8, l.text) catch "",
                .old = l.old,
                .new = l.new,
            } },
            .top, .comment, .pair => p,
        };
    }
};

/// What a comment says, and about what.
fn commentKey(cm: issuez.model.issue.Comment) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(cm.head);
    for (cm.body) |l| {
        h.update("\n");
        h.update(l);
    }
    h.update(&.{0});
    if (cm.reply_to) |to| h.update(to.slice());
    if (cm.anchor) |at| {
        h.update(at.revision.slice());
        h.update(at.path);
        h.update(@tagName(at.side));
        if (at.lines) |l| h.update(std.mem.asBytes(&[2]u32{ l.first, l.last }));
    }
    return h.final();
}

/// A row of the file list: a directory's name, or a file under it.
const TreeRow = union(enum) { dir: []const u8, file: struct { index: u32, name: []const u8 } };

const Rows = struct {
    width: u16,
    list: []const Row,
    docs: []const md_view.Doc,
    tree: []const TreeRow,
    /// Threads of each file.
    threads: []const u32,
};

pub const State = struct {
    id: Id = .{},
    ask: Ask = .{},
    data: ?Data = null,
    arena: ?std.heap.ArenaAllocator = null,
    /// What `data` or the problem is of.
    read: ?struct { id: Id, tip: Oid, ask: Ask } = null,
    /// The drafts changed, which the patch's tip doesn't tell.
    stale: bool = false,
    /// The comment to go to when it is read again.
    next: ?Oid = null,
    problem_buf: [400]u8 = undefined,
    problem_len: u16 = 0,

    rows: ?Rows = null,
    rows_arena: ?std.heap.ArenaAllocator = null,
    /// A position in the rows.
    cursor: u32 = 0,
    /// Where it goes when there are new rows.
    place: Place = .top,
    /// And when that is gone: what a comment is under.
    above: Place = .top,
    /// The other end of selected lines.
    anchor: ?u32 = null,
    scroll: u32 = 0,
    follow: bool = false,
    visible: u16 = 1,
    /// Columns scrolled to the right.
    shift: u16 = 0,
    tree_scroll: u32 = 0,
    /// Files and threads folded, or not, other than they start: by
    /// `foldKey`.
    toggled: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn deinit(d: *State, gpa: Allocator) void {
        if (d.arena) |*a| a.deinit();
        if (d.rows_arena) |*a| a.deinit();
        d.toggled.deinit(gpa);
    }

    /// Shows the patch `id` from its first file, or a comment of it.
    pub fn open(d: *State, id: []const u8, comment: ?Oid) void {
        if (!d.id.eql(id)) {
            d.ask = .{};
            d.toggled.clearRetainingCapacity();
        }
        d.id = .of(id);
        d.scroll = 0;
        d.shift = 0;
        d.cursor = 0;
        d.anchor = null;
        d.place = if (comment) |c| .{ .comment = .{ .oid = c } } else .top;
        d.above = .top;
        // The place is found when the rows are laid out.
        d.dropRows();
        d.follow = true;
    }

    /// Another revision, or what changed since one.
    pub fn show(d: *State, ask: Ask) void {
        d.keepPlace();
        d.ask = ask;
    }

    /// The drafts changed: they are read again, and the cursor goes to
    /// `comment`.
    pub fn refresh(d: *State, comment: ?Oid) void {
        d.stale = true;
        d.next = comment;
    }

    pub fn wants(d: *const State, tip: Oid) bool {
        const r = d.read orelse return true;
        return d.stale or !r.id.eql(d.id.slice()) or !r.tip.eql(tip) or
            !std.meta.eql(r.ask, d.ask);
    }

    /// `data` is in `arena`, which is the state's from now on.
    pub fn adopt(d: *State, arena: std.heap.ArenaAllocator, data: Data, tip: Oid) void {
        d.keepPlace();
        if (d.next) |c| d.place = .{ .comment = .{ .oid = c } };
        d.next = null;
        var next = arena;
        // They may name a path in the old one.
        d.place = d.place.dupe(next.allocator());
        d.above = d.above.dupe(next.allocator());
        d.dropRows();
        if (d.arena) |*a| a.deinit();
        d.arena = next;
        d.data = data;
        d.problem_len = 0;
        d.settled(tip);
    }

    pub fn fail(d: *State, tip: Oid, why: []const u8) void {
        d.dropRows();
        if (d.arena) |*a| a.deinit();
        d.arena = null;
        d.data = null;
        d.place = .top;
        d.above = .top;
        d.problem_len = @intCast(@min(why.len, d.problem_buf.len));
        @memcpy(d.problem_buf[0..d.problem_len], why[0..d.problem_len]);
        d.settled(tip);
    }

    fn settled(d: *State, tip: Oid) void {
        d.read = .{ .id = d.id, .tip = tip, .ask = d.ask };
        d.stale = false;
    }

    fn dropRows(d: *State) void {
        d.rows = null;
        d.anchor = null;
        if (d.rows_arena) |*a| a.deinit();
        d.rows_arena = null;
    }

    fn list(d: *const State) []const Row {
        return if (d.rows) |r| r.list else &.{};
    }

    pub fn current(d: *const State) ?Row {
        const rows = d.list();
        return if (d.cursor < rows.len) rows[d.cursor] else null;
    }

    /// Remembers where the cursor is, for the next rows.
    fn keepPlace(d: *State) void {
        const data = &(d.data orelse return);
        const now = d.current() orelse return;
        d.place = placeOf(data, now);
        d.above = .top;
        if (now != .comment) return;
        // An answer is under the comment that starts its thread, and that
        // one under a line or a file.
        var n = d.cursor;
        while (n > 0) {
            n -= 1;
            const r = d.list()[n];
            const over = switch (r) {
                .line, .file => true,
                .comment => |c| !now.comment.root and c.root,
                else => false,
            };
            if (!over) continue;
            d.above = placeOf(data, r);
            return;
        }
    }

    fn placeOf(data: *const Data, r: Row) Place {
        return switch (r) {
            .gap, .note, .text, .whole, .elsewhere => .top,
            .file => |f| .{ .file = data.diff.files[f].path() },
            .hunk => |h| lineAt(data, h.file, h.hunk, 0),
            .line => |l| lineAt(data, l.file, l.hunk, l.line),
            .comment => |c| blk: {
                const cm = data.issue.comments[c.comment];
                break :blk .{ .comment = .{ .oid = cm.oid, .key = commentKey(cm) } };
            },
            .pair => |p| .{ .pair = p },
            .pair_line => |p| .{ .pair = p.pair },
        };
    }

    fn lineAt(data: *const Data, file: u32, hunk: u32, line: u32) Place {
        const f = &data.diff.files[file];
        const l = f.hunks[hunk].lines[line];
        return .{ .line = .{ .path = f.path(), .text = l.text, .old = l.old, .new = l.new } };
    }

    /// The row the kept place is now, or the nearest before it.
    fn findPlace(d: *const State, data: *const Data) u32 {
        return d.find(data, d.place) orelse d.find(data, d.above) orelse
            d.stop(0, 1) orelse 0;
    }

    fn find(d: *const State, data: *const Data, place: Place) ?u32 {
        const rows = d.list();
        var near: ?u32 = null;
        var best: struct { same: bool, off: u32 } = .{ .same = false, .off = std.math.maxInt(u32) };
        for (rows, 0..) |r, n| {
            const at: u32 = @intCast(n);
            switch (place) {
                .top => break,
                .file => |p| if (r == .file and
                    std.mem.eql(u8, data.diff.files[r.file].path(), p)) return at,
                .line => |want| {
                    const file, const l = switch (r) {
                        .file => |f| .{ f, null },
                        .line => |l| .{
                            l.file, data.diff.files[l.file].hunks[l.hunk].lines[l.line],
                        },
                        else => continue,
                    };
                    if (!std.mem.eql(u8, data.diff.files[file].path(), want.path)) continue;
                    const line = l orelse {
                        near = at;
                        continue;
                    };
                    // The same text if it is there, as near as can be.
                    const side: review_fmt.Side = if (want.new > 0) .new else .old;
                    const number = if (side == .new) line.new else line.old;
                    if (number == 0) continue;
                    const was = if (side == .new) want.new else want.old;
                    const off = @max(number, was) - @min(number, was);
                    const same = std.mem.eql(u8, line.text, want.text);
                    if (same == best.same and off >= best.off or best.same and !same) continue;
                    best = .{ .same = same, .off = off };
                    near = at;
                },
                .comment => |c| if (r == .comment) {
                    const cm = data.issue.comments[r.comment.comment];
                    if (cm.oid.eql(c.oid)) return at;
                    // The newest that says the same.
                    if (c.key) |k| if (commentKey(cm) == k) {
                        near = at;
                    };
                },
                .pair => |p| if (r == .pair and r.pair == p) return at,
            }
        }
        return near;
    }

    pub fn scrollBy(d: *State, delta: i32) void {
        const max: i64 = @intCast(d.list().len -| d.visible);
        d.scroll = @intCast(std.math.clamp(@as(i64, d.scroll) + delta, 0, max));
    }

    fn isFolded(d: *const State, fold_key: u64, starts: bool) bool {
        return starts != d.toggled.contains(fold_key);
    }

    fn flip(d: *State, gpa: Allocator, fold_key: u64) Allocator.Error!void {
        if (!d.toggled.remove(fold_key)) try d.toggled.put(gpa, fold_key, {});
    }

    fn toggle(d: *State, gpa: Allocator, fold_key: u64) Allocator.Error!void {
        try d.flip(gpa, fold_key);
        d.keepPlace();
        d.dropRows();
        d.follow = true;
    }

    /// The first row from `from` on that the cursor stops at, or before it.
    fn stop(d: *const State, from: i64, step: i2) ?u32 {
        const rows = d.list();
        var at = from;
        while (at >= 0 and at < rows.len) : (at += step)
            if (rows[@intCast(at)].stops()) return @intCast(at);
        return null;
    }

    fn moveTo(d: *State, at: u32) void {
        d.cursor = at;
        d.follow = true;
    }

    /// The next row (`step` 1) or the one before (-1) that `wanted` holds
    /// for.
    fn seek(d: *State, step: i2, wanted: *const fn (Row) bool) bool {
        const rows = d.list();
        var at = @as(i64, d.cursor) + step;
        while (at >= 0 and at < rows.len) : (at += step) {
            if (!wanted(rows[@intCast(at)])) continue;
            d.moveTo(@intCast(at));
            return true;
        }
        return false;
    }

    /// The file the cursor is in.
    fn currentFile(d: *const State) ?u32 {
        return switch (d.current() orelse return null) {
            .file => |f| f,
            .hunk => |h| h.file,
            .line => |l| l.file,
            .comment => |c| c.file,
            else => null,
        };
    }
};

fn foldKey(kind: enum { file, thread }, name: []const u8) u64 {
    return std.hash.Wyhash.hash(@backingInt(kind), name);
}

// Laying out.

const Builder = struct {
    a: Allocator,
    d: *State,
    data: *const Data,
    images: ?md_view.Pictures,
    measure: @TypeOf(md_view.measureOf(undefined)),
    width: u16,
    rows: std.ArrayList(Row) = .empty,
    docs: std.ArrayList(md_view.Doc) = .empty,
    placed: []bool,

    fn add(b: *Builder, r: Row) Allocator.Error!void {
        try b.rows.append(b.a, r);
    }

    fn file(b: *Builder, n: u32) Allocator.Error!void {
        const f = &b.data.diff.files[n];
        try b.add(.{ .file = n });
        const long = isLong(f);
        if (b.d.isFolded(foldKey(.file, f.path()), long)) {
            if (long) try b.add(.{ .note = .{ .file = n, .text = "a long change: ⏎ shows it" } });
            return b.add(.gap);
        }
        if (f.status == .renamed or f.status == .copied) try b.note(n, "{s} from {s}", .{
            @tagName(f.status), f.old.?.path,
        });
        if (f.old != null and f.new != null and f.old.?.mode != f.new.?.mode)
            try b.note(n, "mode {o} → {o}", .{ f.old.?.mode, f.new.?.mode });
        if (f.binary) try b.note(n, "a binary file", .{});
        // On the file, on lines the diff doesn't show, or on lines gone.
        for (b.data.threads, 0..) |t, i| {
            const at = t.place orelse continue;
            const here = switch (at) {
                .at => |x| isOn(f, x.path, x.side) and
                    (x.lines == null or !isShown(f, x.side, x.lines.?.last)),
                .outdated => blk: {
                    const was = b.data.issue.comments[t.thread.root].anchor.?;
                    break :blk isOn(f, was.path, was.side);
                },
            };
            if (here and !b.placed[i]) try b.thread(n, @intCast(i));
        }
        for (f.hunks, 0..) |h, hn| {
            try b.add(.{ .hunk = .{ .file = n, .hunk = @intCast(hn) } });
            for (h.lines, 0..) |l, ln| {
                try b.add(.{ .line = .{
                    .file = n,
                    .hunk = @intCast(hn),
                    .line = @intCast(ln),
                } });
                for (b.data.threads, 0..) |t, i| {
                    if (b.placed[i]) continue;
                    const at = switch (t.place orelse continue) {
                        .at => |x| x,
                        .outdated => continue,
                    };
                    const last = (at.lines orelse continue).last;
                    const number = if (at.side == .new) l.new else l.old;
                    if (number == last and isOn(f, at.path, at.side))
                        try b.thread(n, @intCast(i));
                }
            }
        }
        try b.add(.gap);
    }

    fn note(
        b: *Builder,
        n: u32,
        comptime format: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        try b.add(.{ .note = .{
            .file = n,
            .text = try std.fmt.allocPrint(b.a, format, args),
        } });
    }

    fn thread(b: *Builder, f: ?u32, n: u32) Allocator.Error!void {
        b.placed[n] = true;
        const t = b.data.threads[n].thread;
        const root = b.data.issue.comments[t.root].oid;
        try b.add(.{ .comment = .{
            .file = f,
            .thread = n,
            .comment = @intCast(t.root),
            .root = true,
        } });
        // Settled ones show their first line only.
        if (b.d.isFolded(foldKey(.thread, root.slice()), t.resolved)) return b.add(.gap);
        try b.body(t.root);
        for (t.replies) |r| {
            if (b.data.issue.comments[r].deleted) continue;
            try b.add(.{ .comment = .{
                .file = f,
                .thread = n,
                .comment = @intCast(r),
                .root = false,
            } });
            try b.body(r);
        }
        try b.add(.gap);
    }

    fn body(b: *Builder, comment: usize) Allocator.Error!void {
        const cm = b.data.issue.comments[comment];
        if (cm.deleted) return;
        const text = try copy_mod.commentText(b.a, cm);
        const w = b.width -| (text_indent + 2);
        if (w == 0) return;
        const doc = try md_view.layout(b.a, text, w, b.measure, b.images) orelse return;
        const n: u32 = @intCast(b.docs.items.len);
        try b.docs.append(b.a, doc);
        for (0..doc.height) |r| try b.add(.{ .text = .{ .doc = n, .row = @intCast(r) } });
    }

    fn tree(b: *Builder) Allocator.Error![]const TreeRow {
        var out: std.ArrayList(TreeRow) = .empty;
        var dir: []const u8 = "";
        for (b.data.diff.files, 0..) |f, i| {
            const path = f.path();
            const cut = if (std.mem.findScalarLast(u8, path, '/')) |x| x + 1 else 0;
            if (!std.mem.eql(u8, dir, path[0..cut])) {
                dir = path[0..cut];
                try out.append(b.a, .{ .dir = if (cut == 0) "./" else dir });
            }
            try out.append(b.a, .{ .file = .{ .index = @intCast(i), .name = path[cut..] } });
        }
        return out.items;
    }
};

fn isOn(f: *const diff_mod.File, path: []const u8, side: review_fmt.Side) bool {
    const s = switch (side) {
        .new => f.new orelse return false,
        .old => f.old orelse return false,
    };
    return std.mem.eql(u8, s.path, path);
}

fn isShown(f: *const diff_mod.File, side: review_fmt.Side, line: u32) bool {
    for (f.hunks) |h| {
        const start, const count = switch (side) {
            .new => .{ h.new_start, h.new_count },
            .old => .{ h.old_start, h.old_count },
        };
        if (line >= start and line - start < count) return true;
    }
    return false;
}

/// Unfolds what the comment to go to is in.
fn reveal(gpa: Allocator, d: *State, data: *const Data) Allocator.Error!void {
    const wanted = if (d.place == .comment) d.place.comment.oid else return;
    for (data.threads) |t| {
        const all = data.issue.comments;
        const inner = for (t.thread.replies) |r| {
            if (all[r].oid.eql(wanted)) break true;
        } else false;
        const root = &all[t.thread.root];
        if (!inner and !root.oid.eql(wanted)) continue;
        const own = foldKey(.thread, root.oid.slice());
        if (inner and d.isFolded(own, t.thread.resolved)) try d.flip(gpa, own);
        const path, const side = switch (t.place orelse return) {
            .at => |x| .{ x.path, x.side },
            .outdated => .{ root.anchor.?.path, root.anchor.?.side },
        };
        for (data.diff.files) |*f| if (isOn(f, path, side)) {
            const k = foldKey(.file, f.path());
            if (d.isFolded(k, isLong(f))) try d.flip(gpa, k);
        };
        return;
    }
}

fn isLong(f: *const diff_mod.File) bool {
    return @as(u64, f.added) + f.deleted > long_file;
}

fn build(s: *AppState, f: ui.Frame, win: ui.Window) Allocator.Error!void {
    const d = &s.diff;
    const data = &d.data.?;
    if (d.rows) |r| if (r.width == win.width) return;
    d.keepPlace();
    d.dropRows();
    d.rows_arena = .init(s.gpa);
    const a = d.rows_arena.?.allocator();
    var b: Builder = .{
        .a = a,
        .d = d,
        .data = data,
        .images = md_view.Pictures.of(
            f.images,
            data.issue.id,
            data.issue.attachments,
            s.snap.image_urls,
            &win,
        ),
        .measure = md_view.measureOf(&win),
        .width = win.width,
        .placed = try a.alloc(bool, data.threads.len),
    };
    @memset(b.placed, false);
    try reveal(s.gpa, d, data);
    const per_file = try a.alloc(u32, data.diff.files.len);
    @memset(per_file, 0);
    if (data.range) |range| {
        for (range.pairs, 0..) |p, n| {
            try b.add(.{ .pair = @intCast(n) });
            for (0..p.diff.len) |l|
                try b.add(.{ .pair_line = .{ .pair = @intCast(n), .line = @intCast(l) } });
            if (p.diff.len > 0) try b.add(.gap);
        }
    } else {
        var whole = false;
        for (data.threads, 0..) |t, i| {
            if (t.place != null or !data.hasDraft(t.thread)) continue;
            if (!whole) try b.add(.whole);
            whole = true;
            try b.thread(null, @intCast(i));
        }
        for (0..data.diff.files.len) |n| try b.file(@intCast(n));
        // Counted from the places, whether folded or not.
        var rest = false;
        for (data.threads, 0..) |t, i| {
            const at = t.place orelse continue;
            const path, const side = switch (at) {
                .at => |x| .{ x.path, x.side },
                .outdated => .{
                    data.issue.comments[t.thread.root].anchor.?.path,
                    data.issue.comments[t.thread.root].anchor.?.side,
                },
            };
            const of = for (data.diff.files, 0..) |*file, n| {
                if (isOn(file, path, side)) break n;
            } else null;
            if (of) |n| {
                per_file[n] += 1;
                continue;
            }
            if (!rest) try b.add(.elsewhere);
            rest = true;
            try b.thread(null, @intCast(i));
        }
    }
    d.rows = .{
        .width = win.width,
        .list = b.rows.items,
        .docs = b.docs.items,
        .tree = try b.tree(),
        .threads = per_file,
    };
    d.cursor = d.findPlace(data);
    d.follow = true;
}

// Drawing.

/// Before a line: both numbers and its sign, for numbers of `digits`.
fn gutterWidth(digits: u16) u16 {
    return 1 + 2 * digits + 1 + 1 + 2;
}

const text_indent = 6;

pub fn draw(s: *AppState, f: ui.Frame, win: ui.Window) Allocator.Error!void {
    const d = &s.diff;
    const i = s.snap.find(d.id.slice());
    try drawBar(s, f, win.child(.{ .height = 1 }), i);
    const body = win.child(.{ .y_off = 1, .height = win.height -| 1 });
    if (i == null) {
        _ = ui.text(body, 2, 1, "This patch isn't here (any more).", .{ .fg = palette.err });
        return;
    }
    const data = &(d.data orelse {
        _ = ui.text(body, 2, 1, d.problem_buf[0..d.problem_len], .{ .fg = palette.err });
        return;
    });
    try drawSummary(s, f, body.child(.{ .height = 1 }), data);
    const under = body.child(.{ .y_off = 1, .height = body.height -| 1 });
    const with_tree = under.width >= min_width_with_tree and data.range == null and
        data.diff.files.len > 1;
    const left: u16 = if (with_tree) tree_width else 0;
    const main = under.child(.{ .x_off = left, .width = under.width - left });
    try build(s, f, main);
    const rows = d.rows.?;
    d.visible = @max(main.height, 1);
    if (rows.list.len == 0) {
        const why: []const u8 = if (data.diff.too_long)
            "The change is too long to show here: git diff has it."
        else if (data.range != null)
            "Both revisions have the same commits."
        else
            "No file changes.";
        _ = ui.text(main, 2, 1, why, .{ .fg = palette.muted });
        return;
    }
    d.cursor = @min(d.cursor, @as(u32, @intCast(rows.list.len - 1)));
    if (d.follow) {
        // With what belongs to it: a comment's text.
        var last = d.cursor;
        while (last + 1 < rows.list.len and rows.list[last + 1] == .text) last += 1;
        if (last >= d.cursor + d.visible) last = d.cursor + d.visible - 1;
        ui.keepInView(&d.scroll, last, d.visible);
        ui.keepInView(&d.scroll, d.cursor, d.visible);
        d.follow = false;
    }
    d.scroll = @min(d.scroll, @as(u32, @intCast(rows.list.len -| d.visible)));
    if (with_tree) try drawTree(s, f, under.child(.{ .width = left - 1 }), data, rows);

    const digits = digitsOf(data);
    var y: u16 = 0;
    while (y < main.height and d.scroll + y < rows.list.len) : (y += 1) {
        const n = d.scroll + y;
        const row = main.child(.{ .y_off = y, .height = 1 });
        try drawRow(s, f, row, data, rows, n, digits);
        try f.hit(row, .{ .diff_row = n });
    }
}

fn digitsOf(data: *const Data) u16 {
    var most: u32 = 1;
    for (data.diff.files) |f| if (f.hunks.len > 0) {
        const h = f.hunks[f.hunks.len - 1];
        most = @max(most, h.old_start + h.old_count, h.new_start + h.new_count);
    };
    return @max(3, std.math.log10_int(most) + 1);
}

fn drawBar(s: *AppState, f: ui.Frame, bar: ui.Window, i: ?u32) Allocator.Error!void {
    bar.fill(.{ .style = .{ .bg = palette.panel_bg } });
    var l: ui.Line = .{ .f = f, .win = bar, .x = 1, .bg = palette.panel_bg };
    try l.button("‹ Back", .{ .command = .back }, ui.buttonStyle(false));
    l.x += 1;
    const issue = &s.snap.issues[i orelse return];
    const p = &(issue.patch orelse return);
    const d = &s.diff;
    const label = if (d.data) |*data| blk: {
        const now = p.numberOf(data.revision.head) orelse 0;
        break :blk if (d.ask.since) |since|
            f.fmt("since {s}: revision {d} ▾  s", .{
                patch_detail.revisionName(f, p, since), now,
            })
        else
            f.fmt("revision {d} of {d} ▾  s", .{ now, p.revisions.len });
    } else "revision ▾  s";
    try l.button(label, .{ .diff_command = .revision }, ui.buttonStyle(false));
    l.x += 1;
    try l.button("✉ Comment  c", .{ .diff_command = .comment }, ui.buttonStyle(false));
    l.x += 1;
    const drafts = if (d.data) |*data| data.drafts.len else 0;
    const review = if (drafts > 0) f.fmt("✓ Review ({d})  R", .{drafts}) else "✓ Review  R";
    try l.button(review, .{ .diff_command = .review }, ui.buttonStyle(true));
    l.x += 2;
    l.word(f.fmt("#{s}", .{shortId(issue.id)}), .{ .fg = palette.id });
    l.word(issue.title, .{ .bold = true });
}

fn drawSummary(s: *AppState, f: ui.Frame, bar: ui.Window, data: *const Data) Allocator.Error!void {
    _ = s;
    const p = &data.issue.patch.?;
    var l: ui.Line = .{ .f = f, .win = bar, .x = 1 };
    l.word(try patches_view.branches(f.arena, p), .{ .fg = palette.muted });
    if (data.range) |r| {
        var changed: usize = 0;
        for (r.pairs) |pair| changed += @intFromBool(pair.change != .same);
        return l.word(f.fmt("· {d} commits, {d} changed", .{ r.pairs.len, changed }), .{
            .fg = palette.muted,
        });
    }
    l.word(f.fmt("· {d} {s}", .{
        data.diff.files.len, if (data.diff.files.len == 1) "file" else "files",
    }), .{ .fg = palette.muted });
    l.word(f.fmt("+{d}", .{data.diff.added()}), .{ .fg = palette.ok });
    l.word(f.fmt("−{d}", .{data.diff.deleted()}), .{ .fg = palette.err });
    var open: usize = 0;
    for (data.threads) |t| open += @intFromBool(t.place != null and !t.thread.resolved);
    if (open > 0) l.word(f.fmt("· {d} open {s}", .{
        open, if (open == 1) "thread" else "threads",
    }), .{ .fg = palette.muted });
    if (data.drafts.len > 0) l.word(f.fmt("· ✎ {d} not submitted", .{data.drafts.len}), .{
        .fg = palette.medium,
    });
    if (data.revision.head.eql((p.latest() orelse return).head)) return;
    l.word("· not the current revision", .{ .fg = palette.medium });
}

fn statusColor(st: diff_mod.Status) vaxis.Color {
    return switch (st) {
        .added => palette.ok,
        .deleted => palette.err,
        .renamed, .copied => palette.accent,
        .modified, .type_changed => palette.medium,
    };
}

fn drawTree(
    s: *AppState,
    f: ui.Frame,
    win: ui.Window,
    data: *const Data,
    rows: Rows,
) Allocator.Error!void {
    const d = &s.diff;
    const here = d.currentFile();
    // The file the cursor is in stays in view.
    for (rows.tree, 0..) |r, n| if (r == .file and r.file.index == here) {
        ui.keepInView(&d.tree_scroll, @intCast(n), win.height);
        break;
    };
    d.tree_scroll = @min(d.tree_scroll, @as(u32, @intCast(rows.tree.len -| win.height)));
    var y: u16 = 0;
    while (y < win.height and d.tree_scroll + y < rows.tree.len) : (y += 1) {
        const row = win.child(.{ .y_off = y, .width = win.width -| 1, .height = 1 });
        switch (rows.tree[d.tree_scroll + y]) {
            .dir => |name| _ = ui.text(row, 1, 0, clean(f.arena, name), .{ .fg = palette.muted }),
            .file => |x| {
                const file = &data.diff.files[x.index];
                const bg: vaxis.Color = if (here == x.index) palette.select_bg else .default;
                if (bg != .default) row.fill(.{ .style = .{ .bg = bg } });
                const threads = rows.threads[x.index];
                const counts = f.fmt("{s}{s}+{d} −{d}", .{
                    if (threads > 0) f.fmt("✉{d}", .{threads}) else "",
                    if (threads > 0) " " else "",
                    file.added,
                    file.deleted,
                });
                const w = row.gwidth(counts);
                var l: ui.Line = .{ .f = f, .win = row.child(.{
                    .width = row.width -| w -| 1,
                }), .x = 1, .bg = bg };
                l.word(@as(*const [1]u8, switch (file.status) {
                    .added => "A",
                    .deleted => "D",
                    .modified => "M",
                    .renamed => "R",
                    .copied => "C",
                    .type_changed => "T",
                }), .{ .fg = statusColor(file.status) });
                l.text(clean(f.arena, x.name), .{ .bold = here == x.index });
                _ = ui.text(row, row.width -| w, 0, counts, .{ .fg = palette.muted, .bg = bg });
                try f.hit(row, .{ .diff_file = x.index });
            },
        }
    }
    y = 0;
    while (y < win.height) : (y += 1)
        _ = ui.text(win, win.width - 1, y, "│", .{ .fg = palette.faint });
}

fn drawRow(
    s: *AppState,
    f: ui.Frame,
    row: ui.Window,
    data: *const Data,
    rows: Rows,
    n: u32,
    digits: u16,
) Allocator.Error!void {
    const d = &s.diff;
    const here = n == d.cursor;
    const selected = if (d.anchor) |a| n >= @min(a, d.cursor) and n <= @max(a, d.cursor) else false;
    var bg: vaxis.Color = if (here or selected) palette.select_bg else .default;
    switch (rows.list[n]) {
        .gap => {},
        .file => |x| {
            const file = &data.diff.files[x];
            if (bg == .default) bg = palette.panel_bg;
            row.fill(.{ .style = .{ .bg = bg } });
            const folded = n + 1 >= rows.list.len or rows.list[n + 1] == .gap or
                (file.hunks.len > 0 and rows.list[n + 1] == .note and rows.list[n + 2] == .gap);
            var l: ui.Line = .{ .f = f, .win = row, .x = 1, .bg = bg };
            l.word(if (folded) "▸" else "▾", .{ .fg = palette.accent });
            l.word(clean(f.arena, file.path()), .{ .bold = true });
            if (file.status != .modified) l.word(@tagName(file.status), .{
                .fg = statusColor(file.status),
            });
            l.word(f.fmt("+{d}", .{file.added}), .{ .fg = palette.ok });
            l.word(f.fmt("−{d}", .{file.deleted}), .{ .fg = palette.err });
            const threads = rows.threads[x];
            if (threads > 0) l.word(f.fmt("✉ {d}", .{threads}), .{ .fg = palette.medium });
        },
        .note => |x| _ = ui.text(row, 3, 0, clean(f.arena, x.text), .{ .fg = palette.muted }),
        .hunk => |x| {
            const h = &data.diff.files[x.file].hunks[x.hunk];
            row.fill(.{ .style = .{ .bg = bg } });
            const at = f.fmt("⋯ {d}", .{h.new_start});
            const w = ui.text(row, 1, 0, at, .{ .fg = palette.faint, .bg = bg });
            _ = ui.text(row, w + 3, 0, clean(f.arena, h.section), .{
                .fg = palette.muted,
                .bg = bg,
            });
        },
        .line => |x| {
            const line = data.diff.files[x.file].hunks[x.hunk].lines[x.line];
            drawLine(f, row, line, digits, d.shift, bg);
        },
        .whole, .elsewhere => {
            row.fill(.{ .style = .{ .bg = bg } });
            const text = if (rows.list[n] == .whole)
                "On the whole patch"
            else
                "On files this revision doesn't change";
            _ = ui.text(row, 1, 0, text, .{
                .fg = palette.accent,
                .bg = bg,
                .bold = true,
            });
        },
        .comment => |x| drawComment(s, f, row, data, x.thread, x.comment, x.root, bg),
        .text => |x| {
            const box = row.child(.{
                .x_off = text_indent,
                .width = row.width -| text_indent -| 2,
            });
            const under = row.child(.{ .x_off = text_indent - 2 });
            under.fill(.{ .style = .{ .bg = palette.panel_bg } });
            _ = ui.text(row, text_indent - 2, 0, "▌", .{
                .fg = palette.faint,
                .bg = palette.panel_bg,
            });
            md_view.paint(box, rows.docs[x.doc], x.row, md_view.measureOf(&box));
            var c: u16 = 0;
            while (c < box.width) : (c += 1) {
                var cell = box.readCell(c, 0) orelse continue;
                if (cell.style.bg != .default) continue;
                cell.style.bg = palette.panel_bg;
                box.writeCell(c, 0, cell);
            }
        },
        .pair => |x| drawPair(f, row, &data.range.?.pairs[x], bg),
        .pair_line => |x| {
            const t = data.range.?.pairs[x.pair].diff[x.line];
            row.fill(.{ .style = .{ .bg = bg } });
            const fg: vaxis.Color = if (std.mem.startsWith(u8, t, "+"))
                palette.ok
            else if (std.mem.startsWith(u8, t, "-")) palette.err else palette.muted;
            _ = ui.text(row, 4, 0, shifted(f.arena, t, d.shift), .{ .fg = fg, .bg = bg });
        },
    }
    if (here) _ = ui.text(row, 0, 0, "▌", .{ .fg = palette.accent, .bg = bg });
}

fn drawLine(
    f: ui.Frame,
    row: ui.Window,
    line: diff_mod.Line,
    digits: u16,
    shift: u16,
    select: vaxis.Color,
) void {
    const tint: vaxis.Color = switch (line.kind) {
        .context => .default,
        .added => palette.added_bg,
        .deleted => palette.deleted_bg,
    };
    const bg = if (select != .default) select else tint;
    if (bg != .default) row.fill(.{ .style = .{ .bg = bg } });
    const numbers: ui.Style = .{ .fg = palette.faint, .bg = bg };
    var buf: [16]u8 = undefined;
    for ([_]u32{ line.old, line.new }, 0..) |n, i| {
        if (n == 0) continue;
        const t = std.fmt.bufPrint(&buf, "{d}", .{n}) catch continue;
        const end = 1 + digits + @as(u16, @intCast(i)) * (digits + 1);
        _ = ui.text(row, end -| @as(u16, @intCast(t.len)), 0, f.fmt("{s}", .{t}), numbers);
    }
    const x = gutterWidth(digits);
    const fg: vaxis.Color = switch (line.kind) {
        .context => .default,
        .added => palette.ok,
        .deleted => palette.err,
    };
    _ = ui.text(row, x - 2, 0, switch (line.kind) {
        .context => " ",
        .added => "+",
        .deleted => "−",
    }, .{ .fg = fg, .bg = bg, .bold = true });
    const used = ui.text(row, x, 0, shifted(f.arena, line.text, shift), .{ .bg = bg });
    if (line.no_newline) _ = ui.text(row, x + used + 1, 0, "⌿ no newline at the end", .{
        .fg = palette.faint,
        .bg = bg,
    });
}

fn drawPair(
    f: ui.Frame,
    row: ui.Window,
    p: *const diff_mod.RangeDiff.Pair,
    select: vaxis.Color,
) void {
    const bg = if (select != .default) select else palette.panel_bg;
    row.fill(.{ .style = .{ .bg = bg } });
    var l: ui.Line = .{ .f = f, .win = row, .x = 1, .bg = bg };
    const sign, const fg = switch (p.change) {
        .same => .{ "=", palette.muted },
        .changed => .{ "~", palette.medium },
        .added => .{ "+", palette.ok },
        .deleted => .{ "−", palette.err },
    };
    l.word(sign, .{ .fg = fg, .bold = true });
    if (p.new orelse p.old) |c| {
        const hex = c.oid.hex();
        l.word(f.fmt("{s}", .{hex.short()}), .{ .fg = palette.id });
    }
    l.word(clean(f.arena, p.subject), .{ .bold = p.change != .same });
    l.word(switch (p.change) {
        .same => "unchanged",
        .changed => "changed",
        .added => "new",
        .deleted => "gone",
    }, .{ .fg = fg });
}

fn drawComment(
    s: *AppState,
    f: ui.Frame,
    row: ui.Window,
    data: *const Data,
    thread: u32,
    comment: u32,
    root: bool,
    select: vaxis.Color,
) void {
    const t = data.threads[thread];
    const cm = &data.issue.comments[comment];
    const bg = if (select != .default) select else palette.panel_bg;
    const box = row.child(.{ .x_off = text_indent - 2 });
    box.fill(.{ .style = .{ .bg = bg } });
    var l: ui.Line = .{ .f = f, .win = box, .bg = bg };
    const mark: vaxis.Color = if (t.thread.resolved) palette.faint else palette.medium;
    l.word("▌", .{ .fg = if (root) mark else palette.faint });
    const folded = root and s.diff.isFolded(
        foldKey(.thread, cm.oid.slice()),
        t.thread.resolved,
    );
    if (root) l.word(if (folded) "▸" else "▾", .{ .fg = palette.muted });
    if (!root) l.word("↳", .{ .fg = palette.faint });
    l.word(cm.author.name, .{ .bold = true });
    if (cm.deleted) l.word("(deleted)", .{ .fg = palette.faint });
    if (data.isDraft(cm.oid)) {
        l.word(" not submitted ", .{ .fg = palette.on_color, .bg = palette.medium });
    } else l.word(ui.ago(f, cm.author.time), .{ .fg = palette.muted });
    if (cm.edited) l.word("(edited)", .{ .fg = palette.faint });
    if (!root) return;
    if (t.thread.resolved) l.word("✓ resolved", .{ .fg = palette.ok });
    const p = &data.issue.patch.?;
    if (t.place) |place| switch (place) {
        // Under its lines already, unless they are several or not shown.
        .at => |x| if (x.lines) |lines| {
            const file = for (data.diff.files) |*file| {
                if (isOn(file, x.path, x.side)) break file;
            } else null;
            if (file == null) {
                l.word(patch_detail.placeText(f, cm.anchor.?), .{ .fg = palette.accent });
            } else if (lines.count() > 1 or !isShown(file.?, x.side, lines.last))
                l.word(f.fmt("lines {f}", .{lines}), .{ .fg = palette.accent });
        } else l.word("on the file", .{ .fg = palette.accent }),
        .outdated => {
            const was = cm.anchor.?;
            l.word("outdated", .{ .fg = palette.err });
            l.word(f.fmt("{s} in {s}", .{
                patch_detail.placeText(f, was), patch_detail.revisionName(f, p, was.revision),
            }), .{ .fg = palette.muted });
        },
    };
    if (folded and t.thread.replies.len > 0) l.word(f.fmt("{d} {s}", .{
        t.thread.replies.len, if (t.thread.replies.len == 1) "answer" else "answers",
    }), .{ .fg = palette.muted });
}

/// `bytes` as the terminal can take them: tabs as spaces, other control
/// characters and what isn't UTF-8 as `·`.
fn clean(a: Allocator, bytes: []const u8) []const u8 {
    const fine = std.unicode.utf8ValidateSlice(bytes) and for (bytes) |c| {
        if (c < 0x20 or c == 0x7f) break false;
    } else true;
    if (fine) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        const valid = len > 0 and i + len <= bytes.len and
            std.unicode.utf8ValidateSlice(bytes[i..][0..len]);
        const piece: []const u8 = if (c == '\t')
            &@as([text_mod.tab_width]u8, @splat(' '))
        else if (!valid or c < 0x20 or c == 0x7f) "·" else bytes[i..][0..len];
        out.appendSlice(a, piece) catch return "";
        i += if (valid) len else 1;
    }
    return out.items;
}

/// `clean`, without its first `shift` characters.
fn shifted(a: Allocator, bytes: []const u8, shift: u16) []const u8 {
    const t = clean(a, bytes);
    var i: usize = 0;
    var n: u16 = 0;
    while (n < shift and i < t.len) : (n += 1) i += text_mod.clusterLen(t, i);
    return t[i..];
}

test clean {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("a b", clean(a, "a b"));
    try std.testing.expectEqualStrings("    x·", clean(a, "\tx\x1b"));
    try std.testing.expectEqualStrings("·é·", clean(a, "\xffé\xc3"));
    try std.testing.expectEqualStrings("  x", shifted(a, "\tx", 2));
    try std.testing.expectEqualStrings("", shifted(a, "x", 9));
}

// Input.

/// The pages of `ui.rowKey`, from stop to stop.
fn move(d: *State, k: vaxis.Key) bool {
    const to = ui.rowKey(k, d.cursor, d.list().len, d.visible) orelse return false;
    const rows = d.list();
    if (rows.len == 0) return true;
    const max: i64 = @intCast(rows.len - 1);
    const at = std.math.clamp(to, 0, max);
    const step: i2 = if (at >= d.cursor) 1 else -1;
    const found = d.stop(at, step) orelse d.stop(at, -step) orelse return true;
    // At an end, past which there is no stop: what is left comes into view.
    if (found == d.cursor) d.scrollBy(step);
    if (d.anchor) |a| if (!sameHunk(rows[a], rows[found])) return true;
    if (found != d.cursor) d.moveTo(found);
    return true;
}

fn sameHunk(a: Row, b: Row) bool {
    return a == .line and b == .line and a.line.file == b.line.file and a.line.hunk == b.line.hunk;
}

fn isFile(r: Row) bool {
    return r == .file;
}

fn isHunk(r: Row) bool {
    return r == .hunk or r == .pair;
}

fn isThread(r: Row) bool {
    return r == .comment and r.comment.root;
}

pub fn key(s: *AppState, k: vaxis.Key) Allocator.Error!AppState.Action {
    const d = &s.diff;
    if (k.matches(K.escape, .{}) and d.anchor != null) {
        d.anchor = null;
    } else if (k.matches(K.escape, .{}) or k.matches(K.backspace, .{}) or k.matches('h', .{})) {
        s.back();
    } else if (k.matches(K.down, .{ .shift = true }) or k.matches('J', .{})) {
        selectStep(d, 1);
    } else if (k.matches(K.up, .{ .shift = true }) or k.matches('K', .{})) {
        selectStep(d, -1);
    } else if (move(d, k)) {
        // Moved.
    } else if (k.matches(K.right, .{})) {
        d.shift +|= 8;
    } else if (k.matches(K.left, .{})) {
        d.shift -|= 8;
    } else if (k.matches(']', .{})) {
        if (!d.seek(1, isFile)) return s.noted("that was the last file", .{});
    } else if (k.matches('[', .{})) {
        if (!d.seek(-1, isFile)) return s.noted("that was the first file", .{});
    } else if (k.matches('n', .{})) {
        if (!d.seek(1, isHunk)) return s.noted("no change after this one", .{});
    } else if (k.matches('N', .{})) {
        if (!d.seek(-1, isHunk)) return s.noted("no change before this one", .{});
    } else if (k.matches('m', .{})) {
        if (!d.seek(1, isThread)) return s.noted("no thread after this", .{});
    } else if (k.matches('M', .{})) {
        if (!d.seek(-1, isThread)) return s.noted("no thread before this", .{});
    } else if (k.matches('s', .{})) {
        return command(s, .revision);
    } else if (k.matches('v', .{})) {
        if (d.anchor != null) {
            d.anchor = null;
        } else if (d.current()) |r| {
            if (r != .line) return s.noted("v selects lines of code: none here", .{});
            d.anchor = d.cursor;
        }
    } else if (k.matches('c', .{})) {
        return command(s, .comment);
    } else if (k.matches('R', .{})) {
        return command(s, .review);
    } else if (k.matches('o', .{})) {
        return openCode(s);
    } else if (k.matches('r', .{})) {
        return answer(s);
    } else if (k.matches('x', .{})) {
        return resolve(s);
    } else if (k.matches('e', .{})) {
        return editDraft(s);
    } else if (k.matches('d', .{})) {
        return dropDraft(s);
    } else if (k.matches(K.enter, .{}) or k.matches(K.space, .{})) {
        return activate(s);
    }
    return .none;
}

/// Shift and an arrow: selects from here, or more, or less.
fn selectStep(d: *State, step: i2) void {
    const rows = d.list();
    const at = d.current() orelse return;
    if (at != .line) return;
    const from = d.anchor orelse d.cursor;
    var n = @as(i64, d.cursor) + step;
    while (n >= 0 and n < rows.len) : (n += step) switch (rows[@intCast(n)]) {
        .line => {
            if (!sameHunk(rows[from], rows[@intCast(n)])) return;
            d.anchor = from;
            return d.moveTo(@intCast(n));
        },
        .comment, .text, .gap => {},
        else => return,
    };
}

fn activate(s: *AppState) Allocator.Error!AppState.Action {
    const d = &s.diff;
    const data = &(d.data orelse return .none);
    switch (d.current() orelse return .none) {
        .file => |f| try d.toggle(s.gpa, foldKey(.file, data.diff.files[f].path())),
        .comment => |c| {
            const root = data.issue.comments[data.threads[c.thread].thread.root].oid;
            try d.toggle(s.gpa, foldKey(.thread, root.slice()));
            // An answer is folded away.
            d.place = .{ .comment = .{ .oid = root } };
        },
        .line => return addComment(s),
        else => {},
    }
    return .none;
}

pub fn command(s: *AppState, c: ui.DiffCommand) AppState.Action {
    switch (c) {
        .revision => openRevisions(s),
        .comment => return addComment(s),
        .review => openReview(s),
    }
    return .none;
}

/// What the cursor or the selection is on, for a comment. The path is the
/// data's.
fn whereNow(d: *const State) ?Where {
    const data = &(d.data orelse return null);
    const rows = d.list();
    const at = d.current() orelse return null;
    var out: Where = .{
        .revision = data.revision.head,
        .base = data.revision.base,
        .path = "",
        .side = .new,
        .lines = null,
    };
    if (at == .file) {
        const f = &data.diff.files[at.file];
        if (f.new == null) out.side = .old;
        out.path = f.path();
        return out;
    }
    if (at != .line) return null;
    const f = &data.diff.files[at.line.file];
    const lines = f.hunks[at.line.hunk].lines;
    const from = @min(d.anchor orelse d.cursor, d.cursor);
    const to = @max(d.anchor orelse d.cursor, d.cursor);
    // Lines taken away only: on the old side. Else those there are now.
    out.side = for (rows[from .. to + 1]) |r| {
        if (r == .line and lines[r.line.line].kind != .deleted) break .new;
    } else .old;
    var range: review_fmt.Lines = .{ .first = std.math.maxInt(u32), .last = 0 };
    for (rows[from .. to + 1]) |r| {
        if (r != .line) continue;
        const l = lines[r.line.line];
        const n = if (out.side == .new) l.new else l.old;
        if (n == 0) continue;
        range = .{ .first = @min(range.first, n), .last = @max(range.last, n) };
    }
    out.lines = range;
    out.path = (if (out.side == .new) f.new orelse return null else f.old orelse return null).path;
    return out;
}

/// The comment the cursor is on.
fn commentHere(d: *const State) ?struct { thread: model.Thread, oid: Oid, draft: bool } {
    const data = &(d.data orelse return null);
    const c = switch (d.current() orelse return null) {
        .comment => |c| c,
        else => return null,
    };
    const oid = data.issue.comments[c.comment].oid;
    return .{
        .thread = data.threads[c.thread].thread,
        .oid = oid,
        .draft = data.isDraft(oid),
    };
}

/// A new comment, kept here until the review is submitted: on the lines
/// selected, or the one the cursor is on, or the file. On a thread, an
/// answer to it.
fn addComment(s: *AppState) AppState.Action {
    const d = &s.diff;
    if (commentHere(d) != null) return answer(s);
    const where = whereNow(d) orelse
        return s.noted("a comment is on lines or a file: none here", .{});
    const issue = &s.snap.issues[s.snap.find(d.id.slice()) orelse return .none];
    return modal.draftComment(s, issue, where);
}

/// What the cursor is on, in the user's editor: the lines, a comment's or
/// the file.
fn openCode(s: *AppState) AppState.Action {
    const d = &s.diff;
    if (whereNow(d)) |at| return .{ .open_code = at };
    const c = commentHere(d) orelse return s.noted("o opens a file: none here", .{});
    const issue = &d.data.?.issue;
    const a = issue.comments[c.thread.root].anchor orelse
        return s.noted("this thread is on no file", .{});
    const own = issue.patch.?.revision(a.revision) orelse
        return s.noted("its revision isn't the patch's", .{});
    return .{ .open_code = .{
        .revision = a.revision,
        .base = own.base,
        .path = a.path,
        .side = a.side,
        .lines = a.lines,
    } };
}

fn answer(s: *AppState) AppState.Action {
    const d = &s.diff;
    const c = commentHere(d) orelse return s.noted("r answers a comment: none here", .{});
    const data = &d.data.?;
    const root = data.issue.comments[c.thread.root].oid;
    if (data.isDraft(root))
        return s.noted("nobody has this comment yet: e edits it, R submits it", .{});
    return modal.answerDraft(s, d.id, root, data.issue.comments[c.thread.root].author.name);
}

fn resolve(s: *AppState) AppState.Action {
    const d = &s.diff;
    const c = commentHere(d) orelse return s.noted("x settles a thread: none here", .{});
    const root = d.data.?.issue.comments[c.thread.root].oid;
    if (d.data.?.isDraft(root)) return s.noted("nobody has this comment yet: d drops it", .{});
    return .{ .resolve_thread = .{
        .id = d.id,
        .comment = root,
        .resolved = !c.thread.resolved,
    } };
}

fn editDraft(s: *AppState) AppState.Action {
    const d = &s.diff;
    const c = commentHere(d) orelse return s.noted("e edits a comment of yours: none here", .{});
    if (!c.draft) return s.noted("it was submitted: r answers it", .{});
    const comment = for (d.data.?.issue.comments) |x| {
        if (x.oid.eql(c.oid)) break x;
    } else return .none;
    const text = copy_mod.commentText(s.input_arena.allocator(), comment) catch
        return s.failed("out of memory", .{});
    return modal.editDraft(s, d.id, c.oid, text);
}

fn dropDraft(s: *AppState) AppState.Action {
    const d = &s.diff;
    const c = commentHere(d) orelse
        return s.noted("d drops a comment not submitted: none here", .{});
    if (!c.draft) return s.noted("it was submitted: only those not submitted yet go", .{});
    modal.openConfirm(s, "Drop this comment", &.{
        "It wasn't submitted, so nobody else has it.",
    }, &.{
        .{ .label = "Keep it", .action = .none },
        .{ .label = "Drop", .action = .{ .drop_draft = .{ .id = d.id, .draft = c.oid } } },
    });
    return .none;
}

fn openReview(s: *AppState) void {
    const d = &s.diff;
    const data = &(d.data orelse return);
    modal.openReview(s, d.id, &data.issue, data.revision.head, data.drafts.len);
}

/// The revisions to look at, and what changed since each.
fn openRevisions(s: *AppState) void {
    const d = &s.diff;
    const issue = &s.snap.issues[s.snap.find(d.id.slice()) orelse return];
    const p = &(issue.patch orelse return);
    s.closeModal();
    const a = s.modalArena();
    var options: std.ArrayList(modal.Menu.Option) = .empty;
    const shown = if (d.data) |*x| x.revision.head else null;
    var selected: u16 = 0;
    var n = p.revisions.len;
    while (n > 0) {
        n -= 1;
        const r = p.revisions[n];
        const now = p.current == n;
        const here = d.ask.since == null and shown != null and shown.?.eql(r.head);
        if (here) selected = @intCast(options.items.len);
        const hex = r.head.hex();
        const by = if (d.data) |*x| x.authorOf(r.head) else null;
        options.append(a, .{
            .label = std.fmt.allocPrint(a, "revision {d}{s}  {s}{s}{s}", .{
                n + 1,                          if (now) ", the current one" else "", hex.short(),
                if (by != null) " by " else "", by orelse "",
            }) catch "",
            .value = std.fmt.allocPrint(a, "r{f}", .{r.head}) catch "",
            .current = here,
        }) catch return s.fail("out of memory", .{});
    }
    for (p.revisions, 0..) |r, i| {
        if (p.current == i) continue;
        options.append(a, .{
            .label = std.fmt.allocPrint(a, "what changed since revision {d}", .{i + 1}) catch "",
            .value = std.fmt.allocPrint(a, "s{f}", .{r.head}) catch "",
            .current = d.ask.since != null and d.ask.since.?.eql(r.head),
        }) catch return s.fail("out of memory", .{});
    }
    if (options.items.len == 0) return s.info("no commits recorded", .{});
    s.openModal(.{ .menu = .{
        .title = "Show",
        .options = options.items,
        .selected = selected,
        .purpose = .diff_revision,
    } });
}

pub fn chooseRevision(s: *AppState, value: []const u8) void {
    const d = &s.diff;
    const issue = &s.snap.issues[s.snap.find(d.id.slice()) orelse return];
    const p = &(issue.patch orelse return);
    // By its commit: a sync may have put another one before it meanwhile.
    const n = for (p.revisions, 0..) |r, i| {
        const hex = r.head.hex();
        if (std.mem.eql(u8, hex.slice(), value[1..])) break i;
    } else return;
    const head = p.revisions[n].head;
    d.show(if (value[0] == 's')
        .{ .since = head }
    else
        .{ .revision = if (p.current == n) null else head });
}

pub fn click(s: *AppState, n: u32, double: bool) Allocator.Error!AppState.Action {
    const d = &s.diff;
    const rows = d.list();
    if (n >= rows.len) return .none;
    d.anchor = null;
    // On a comment's text: the comment.
    const at = d.stop(n, -1) orelse return .none;
    const again = at == d.cursor;
    d.moveTo(at);
    if (rows[at] == .file or double or (again and rows[at] == .comment)) return activate(s);
    return .none;
}

pub fn clickFile(s: *AppState, index: u32) void {
    const d = &s.diff;
    for (d.list(), 0..) |r, n| if (r == .file and r.file == index) {
        d.anchor = null;
        d.moveTo(@intCast(n));
        // Its lines too, not only its name at the bottom.
        d.scroll = @intCast(n);
        return;
    };
}

/// The mouse, held, over another line: selects up to it.
pub fn dragTo(s: *AppState, found: ?ui.Hits.Found) void {
    const d = &s.diff;
    const n = switch ((found orelse return).target) {
        .diff_row => |n| n,
        else => return,
    };
    const rows = d.list();
    if (n >= rows.len or n == d.cursor) return;
    const from = d.anchor orelse d.cursor;
    if (from >= rows.len or !sameHunk(rows[from], rows[n])) return;
    d.anchor = from;
    d.cursor = n;
}
