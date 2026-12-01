//! Priority and workflow state on forges, which have neither: as labels
//! with a prefix (`priority:high`, `status:review`; `.gitissuez`
//! `mirrors.priorityLabel`, `workflowLabel`). Decision 7 on 39debbe.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../format/core.zig");

pub const Map = struct {
    /// Null: priority isn't mirrored.
    priority: ?[]const u8 = "priority:",
    workflow: ?[]const u8 = "status:",
    /// What a workflow label may name; others stay plain labels.
    workflow_states: []const []const u8 = &.{},
};

pub const Split = struct {
    plain: []const []const u8,
    /// The last of each kind, as the labels list them.
    priority: ?core.Priority = null,
    workflow: ?[]const u8 = null,
};

/// A forge's labels: the plain ones, and what the prefixed ones say.
pub fn split(arena: Allocator, labels: []const []const u8, map: Map) Allocator.Error!Split {
    var out: Split = .{ .plain = &.{} };
    var plain: std.ArrayList([]const u8) = .empty;
    for (labels) |l| {
        if (map.priority) |p| if (std.mem.startsWith(u8, l, p)) {
            if (core.Priority.parse(l[p.len..])) |v| {
                out.priority = v;
                continue;
            }
        };
        if (map.workflow) |w| if (std.mem.startsWith(u8, l, w)) {
            const v = l[w.len..];
            const known = for (map.workflow_states) |s| {
                if (std.mem.eql(u8, s, v)) break s;
            } else null;
            if (known) |s| out.workflow = s else try plain.append(arena, l);
            continue;
        };
        try plain.append(arena, l);
    }
    out.plain = plain.items;
    return out;
}

/// What a forge gets: the plain labels and the prefixed ones.
pub fn join(
    arena: Allocator,
    plain: []const []const u8,
    priority: ?core.Priority,
    workflow: ?[]const u8,
    map: Map,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, plain);
    if (map.priority) |p| if (priority) |v|
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{ p, v.text() }));
    if (map.workflow) |w| if (workflow) |v|
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{ w, v }));
    if (out.items.len == plain.len) return plain;
    return out.items;
}

const testing = std.testing;

test "split and join" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const map: Map = .{ .workflow_states = &.{ "backlog", "review" } };
    const given = [_][]const u8{
        "bug", "priority:high", "status:review", "status:bogus", "priority:x",
    };
    const s = try split(a, &given, map);
    try testing.expectEqual(core.Priority.high, s.priority.?);
    try testing.expectEqualStrings("review", s.workflow.?);
    try testing.expectEqual(@as(usize, 3), s.plain.len);
    try testing.expectEqualStrings("status:bogus", s.plain[1]);
    const j = try join(a, &.{"bug"}, .low, "backlog", map);
    try testing.expectEqualStrings("priority:low", j[1]);
    try testing.expectEqualStrings("status:backlog", j[2]);
    const none = try join(a, &.{"bug"}, .low, null, .{ .priority = null, .workflow = null });
    try testing.expectEqual(@as(usize, 1), none.len);
}
