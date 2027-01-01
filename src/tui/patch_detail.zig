//! What a patch has in the detail view that an issue doesn't: its branches
//! and revision, the reviews, whether it can be merged, what that closes,
//! and its comments as threads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const ui = @import("ui.zig");
const store = @import("store.zig");
const detail_view = @import("detail_view.zig");
const patches_view = @import("patches_view.zig");
const AppState = @import("State.zig");

const model = issuez.model.patch;
const Oid = issuez.engine.Oid;
const Issue = issuez.engine.Issue;
const Canvas = detail_view.Canvas;
const palette = &ui.palette;

/// What the snapshot doesn't have of the patch shown: read by `App` before
/// a frame, when it isn't this patch's as it is now.
pub const Info = struct {
    /// Of what it is; empty: of nothing.
    id: store.Id = .{},
    generation: u32 = 0,
    rules: model.Rules = .{},
    /// Null for one that is done.
    merge: ?issuez.patch_merge.Preview = null,
    /// Comments not submitted yet.
    drafts: usize = 0,
    /// Who wrote the commit of the current revision; null when it isn't
    /// here. Whoever synced first recorded it, which says nothing about it.
    author: ?[]const u8 = null,
    /// Why the rest couldn't be read.
    problem: []const u8 = "",

    pub fn isOf(n: *const Info, id: []const u8, generation: u32, rules: model.Rules) bool {
        return n.id.eql(id) and n.generation == generation and std.meta.eql(n.rules, rules);
    }
};

/// `revision 2`, or its commit when the patch has no such revision.
pub fn revisionName(f: ui.Frame, p: *const model.Patch, head: Oid) []const u8 {
    if (p.numberOf(head)) |n| return f.fmt("revision {d}", .{n});
    const hex = head.hex();
    return f.fmt("revision {s}", .{hex.short()});
}

/// `src/a.zig:12-14`, as editors take it; the old side says so.
pub fn placeText(f: ui.Frame, a: model.Anchor) []const u8 {
    const old = if (a.side == .old) " (old)" else "";
    const lines = a.lines orelse return f.fmt("{s}{s}", .{ a.path, old });
    return f.fmt("{s}:{f}{s}", .{ a.path, lines, old });
}

/// The branches, the reviews and whether it can be merged.
pub fn drawSection(c: *Canvas, i: u32) Allocator.Error!void {
    const s = c.s;
    const f = c.f;
    const issue = &s.snap.issues[i];
    const p = &issue.patch.?;
    const info = &s.patch_info;
    const status = model.statusOf(issue, s.snap.settings.done_states);
    {
        const span = try c.begin(.diff);
        try detail_view.sectionHeader(c, span, "Change", "± diff  D");
        try c.end(span);
    }
    if (c.line()) |row| {
        var l: ui.Line = .{ .f = f, .win = row, .x = 2 };
        l.word(try patches_view.branches(f.arena, p), .{ .bold = true });
        if (p.latest()) |now| {
            const hex = now.head.hex();
            l.word(f.fmt("revision {d} of {d}", .{ p.current.? + 1, p.revisions.len }), .{});
            l.word(f.fmt("{s}", .{hex.short()}), .{ .fg = palette.id });
            if (info.author) |name| l.word(f.fmt("by {s}", .{name}), .{ .fg = palette.muted });
            l.word(ui.ago(f, now.author.time), .{ .fg = palette.muted });
        } else l.word("no commits recorded", .{ .fg = palette.muted });
    }
    for (p.standing) |r| {
        const row = c.line() orelse continue;
        var l: ui.Line = .{ .f = f, .win = row, .x = 2 };
        try drawVerdict(&l, r.author.name, p, r);
    }
    const open = status == .open or status == .draft;
    if (open) for (p.reviewers) |a| if (p.awaitsReviewOf(a.email)) {
        const row = c.line() orelse continue;
        var l: ui.Line = .{ .f = f, .win = row, .x = 2 };
        const mine = std.ascii.eqlIgnoreCase(a.email, s.snap.me);
        l.word("○", .{ .fg = if (mine) palette.accent else palette.muted });
        l.word(if (mine) "waiting for your review" else f.fmt("waiting for {s}", .{a.email}), .{
            .fg = if (mine) palette.accent else palette.muted,
        });
    };
    if (info.drafts > 0) c.text(2, f.fmt("✎ {d} {s} of yours not submitted", .{
        info.drafts, if (info.drafts == 1) "comment" else "comments",
    }), .{ .fg = palette.medium });
    if (status == .merged) {
        const by = if (p.merged_revision) |m| revisionName(f, p, m) else "it";
        c.text(2, f.fmt("✓ merged into {s}: {s}", .{ p.base orelse "?", by }), .{
            .fg = palette.done,
        });
    } else if (status != .closed) {
        const m = mergeText(f, info);
        c.text(2, m.text, .{ .fg = m.fg });
    }
    for (p.closes) |id| {
        const verb = if (status == .merged) "closed   " else "closes   ";
        if (s.snap.find(id)) |k| try detail_view.issueLine(c, k, verb) else c.text(
            2,
            f.fmt("{s} {s}, which isn't here", .{ verb, issuez.format.uuid.shortId(id) }),
            .{ .fg = palette.muted },
        );
    }
}

/// `✓ Bob approved revision 2`, and when it doesn't count, why.
fn drawVerdict(
    l: *ui.Line,
    who: []const u8,
    p: *const model.Patch,
    r: model.Review,
) Allocator.Error!void {
    const f = l.f;
    const on = revisionName(f, p, r.revision);
    switch (r.verdict) {
        .approve => {
            const counts = p.isApproval(r);
            const fg = if (counts) palette.ok else palette.muted;
            l.word("✓", .{ .fg = fg });
            l.word(f.fmt("{s} approved {s}", .{ who, on }), .{ .fg = fg });
            if (!counts) l.word(
                if (std.ascii.eqlIgnoreCase(r.author.email, p.author.email))
                    "(their own: it doesn't count)"
                else
                    "(there is a newer one: it doesn't count)",
                .{ .fg = palette.faint },
            );
        },
        .request_changes => {
            l.word("✗", .{ .fg = palette.err });
            l.word(f.fmt("{s} requested changes on {s}", .{ who, on }), .{ .fg = palette.err });
        },
        .comment => {
            l.word("·", .{ .fg = palette.muted });
            l.word(f.fmt("{s} reviewed {s}", .{ who, on }), .{ .fg = palette.muted });
        },
    }
}

/// Whether it can be merged, and what is in the way.
fn mergeText(f: ui.Frame, info: *const Info) patches_view.Standing {
    if (info.problem.len > 0)
        return .{ .text = f.fmt("⚠ {s}", .{info.problem}), .fg = palette.err };
    const unknown: patches_view.Standing = .{
        .text = "whether it can be merged can't be told here",
        .fg = palette.muted,
    };
    const m = info.merge orelse return unknown;
    if (m.contained) return .{ .text = "its base has these commits already", .fg = palette.medium };
    var parts: std.ArrayList(u8) = .empty;
    for (m.obstacles) |o| parts.print(f.arena, "{s}{f}", .{
        if (parts.items.len > 0) "; " else "", o,
    }) catch return unknown;
    if (m.conflicts) |paths| if (paths.len > 0) parts.print(f.arena, "{s}conflicts in {s}", .{
        if (parts.items.len > 0) "; " else "",
        std.mem.join(f.arena, ", ", paths) catch "",
    }) catch return unknown;
    if (parts.items.len > 0)
        return .{ .text = f.fmt("⊘ not to be merged: {s}", .{parts.items}), .fg = palette.err };
    if (m.conflicts == null) return unknown;
    return .{ .text = "✓ can be merged", .fg = palette.ok };
}

/// What a comment is about, after its author in its first line.
pub fn drawAbout(l: *ui.Line, issue: *const Issue, at: usize) void {
    const f = l.f;
    const p = &(issue.patch orelse return);
    const cm = &issue.comments[at];
    if (p.reviewIn(cm.oid)) |r| {
        const on = revisionName(f, p, r.revision);
        switch (r.verdict) {
            .approve => l.word(f.fmt("✓ approved {s}", .{on}), .{ .fg = palette.ok }),
            .request_changes => l.word(f.fmt("✗ requested changes on {s}", .{on}), .{
                .fg = palette.err,
            }),
            .comment => l.word(f.fmt("reviewed {s}", .{on}), .{ .fg = palette.muted }),
        }
    }
    if (cm.anchor) |a| {
        l.word(placeText(f, a), .{ .fg = palette.accent });
        if (p.latest()) |now| if (!now.head.eql(a.revision))
            l.word(f.fmt("in {s}", .{revisionName(f, p, a.revision)}), .{ .fg = palette.faint });
    }
}
