//! The patches: the list's table with a patch's own columns, on a query of
//! its own that holds patches only.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const ui = @import("ui.zig");
const filter = issuez.filter;
const store = @import("store.zig");
const list_view = @import("list_view.zig");
const AppState = @import("State.zig");

const patch_model = issuez.model.patch;
const palette = &ui.palette;

pub fn draw(s: *AppState, f: ui.Frame, win: ui.Window) Allocator.Error!void {
    _ = try list_view.drawFilterBar(s, f, win.child(.{ .height = 1 }), false, 0);
    const any = for (s.snap.issues) |issue| {
        if (issue.kind == .patch and !issue.deleted) break true;
    } else false;
    try list_view.drawTable(s, f, win.child(.{ .y_off = 1, .height = win.height -| 1 }), .{
        .l = &s.patches,
        .rows = try filter.rows(f.arena, s.source(), s.currentQuery()),
        .query = s.pt_query,
        .columns = .patches,
        .empty = if (any) "No patches match the filter." else "No patches yet: " ++
            "n proposes the branch you are on.",
    });
}

pub fn key(s: *AppState, k: vaxis.Key) Allocator.Error!AppState.Action {
    // Patches have no sub-issues.
    if (k.matches('t', .{}) or k.matches('a', .{})) return .none;
    if (k.matches('D', .{})) {
        if (s.patches.selectedIssue()) |i| s.openDiff(s.snap.issues[i].id, null);
        return .none;
    }
    if (k.matches('M', .{})) {
        const i = s.patches.selectedIssue() orelse return .none;
        return .{ .merge_menu = .of(s.snap.issues[i].id) };
    }
    return list_view.tableKey(s, &s.patches, k) orelse .none;
}

/// Where a patch stands, in a few words.
pub const Standing = struct { text: []const u8, fg: vaxis.Color };

pub fn standing(s: *const AppState, a: Allocator, i: u32) Allocator.Error!Standing {
    const issue = &s.snap.issues[i];
    const p = &(issue.patch orelse return .{ .text = "", .fg = palette.muted });
    switch (patch_model.statusOf(issue, s.snap.settings.done_states)) {
        .merged => return .{ .text = "merged", .fg = palette.done },
        .closed => return .{ .text = "closed", .fg = palette.muted },
        .draft => return .{ .text = "draft", .fg = palette.muted },
        .open => {},
    }
    if (s.snap.me.len > 0 and p.awaitsReviewOf(s.snap.me))
        return .{ .text = "● your review", .fg = palette.accent };
    if ((try p.changeRequests(a)).len > 0)
        return .{ .text = "✗ changes requested", .fg = palette.err };
    const have = (try p.approvals(a)).len;
    const need = s.patch_config.rules().required_approvals;
    if (have < need) return .{
        .text = try std.fmt.allocPrint(a, "{d}/{d} approvals", .{ have, need }),
        .fg = palette.medium,
    };
    if (have > 0) return .{ .text = "✓ approved", .fg = palette.ok };
    return .{ .text = "no review yet", .fg = palette.faint };
}

/// `fast → main`.
pub fn branches(a: Allocator, p: *const patch_model.Patch) Allocator.Error![]const u8 {
    const base = p.base orelse "?";
    const head = p.head orelse return std.fmt.allocPrint(a, "→ {s}", .{base});
    return std.fmt.allocPrint(a, "{s} → {s}", .{ head, base });
}

/// Open patches that wait for your review.
pub fn awaiting(snap: *const store.Snapshot) u32 {
    if (snap.me.len == 0) return 0;
    var n: u32 = 0;
    for (snap.issues, 0..) |issue, i| {
        if (issue.deleted or snap.isDone(@intCast(i))) continue;
        const p = &(issue.patch orelse continue);
        if (!p.draft and p.awaitsReviewOf(snap.me)) n += 1;
    }
    return n;
}
