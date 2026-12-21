//! A forge's event about an issue, as GitHub Actions and Forgejo Actions
//! hand it to a job (`$GITHUB_EVENT_PATH`: the webhook's payload): which
//! issue, and what it showed of it (`Mirror.Seen`), so the run for that
//! issue leaves it when the mirror saw as much already.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ic = @import("../import/contract.zig");
const Seen = @import("Mirror.zig").Seen;

pub const Event = struct {
    /// The issue's page there (`html_url`).
    url: []const u8,
    seen: Seen,
};

pub const Error = error{ InvalidEvent, OutOfMemory };

/// The event's issue. Null for an event about none (a schedule, a pull
/// request's comment), or one its `updated_at` and comment count needn't
/// show (a delete, a transfer): the run reads the forge then.
pub fn parse(arena: Allocator, bytes: []const u8) Error!?Event {
    const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidEvent,
    };
    if (root != .object) return error.InvalidEvent;
    if (str(field(root, "action"))) |a| {
        if (std.mem.eql(u8, a, "deleted") or std.mem.eql(u8, a, "transferred")) return null;
    }
    const issue = field(root, "issue") orelse return null;
    if (issue != .object) return null;
    if (field(issue, "pull_request")) |p| if (p != .null) return null;
    const url = str(field(issue, "html_url")) orelse return null;
    const updated = ic.Time.parse(str(field(issue, "updated_at")) orelse return null) catch
        return null;
    const comments = int(field(issue, "comments")) orelse return null;
    var seen: Seen = .{
        .updated = updated.seconds,
        .comments = std.math.cast(u32, comments) orelse return null,
    };
    if (field(root, "comment")) |c| if (c == .object) {
        seen.comment = .{
            .id = int(field(c, "id")) orelse return null,
            .body = str(field(c, "body")) orelse "",
        };
    };
    return .{ .url = url, .seen = seen };
}

fn field(v: Value, key: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn int(v: ?Value) ?u64 {
    const x = v orelse return null;
    return if (x == .integer) std.math.cast(u64, x.integer) else null;
}

const testing = std.testing;

test "event: an issue's, a comment's, and those that name none" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const issue =
        \\"issue": {"number": 12, "html_url": "https://github.com/acme/app/issues/12",
        \\  "updated_at": "2026-12-20T10:00:00Z", "comments": 2}
    ;
    const opened = (try parse(arena, "{\"action\": \"opened\", " ++ issue ++ "}")).?;
    try testing.expectEqualStrings("https://github.com/acme/app/issues/12", opened.url);
    try testing.expectEqual(@as(u32, 2), opened.seen.comments);
    const at = try ic.Time.parse("2026-12-20T10:00:00Z");
    try testing.expectEqual(at.seconds, opened.seen.updated);
    try testing.expect(opened.seen.comment == null);

    const said = (try parse(arena, "{\"action\": \"edited\", " ++ issue ++
        ", \"comment\": {\"id\": 99, \"body\": \"Hi\"}}")).?;
    try testing.expectEqual(@as(u64, 99), said.seen.comment.?.id);
    try testing.expectEqualStrings("Hi", said.seen.comment.?.body);

    // Deletes and transfers: the forge is read.
    try testing.expect(try parse(arena, "{\"action\": \"deleted\", " ++ issue ++ "}") == null);
    try testing.expect(try parse(arena, "{\"action\": \"transferred\", " ++ issue ++ "}") == null);
    // A pull request's comment, a schedule's event, no time.
    try testing.expect(try parse(arena,
        \\{"issue": {"html_url": "https://github.com/acme/app/pull/3", "pull_request": {},
        \\  "updated_at": "2026-12-20T10:00:00Z", "comments": 0}}
    ) == null);
    try testing.expect(try parse(arena, "{\"schedule\": \"17 * * * *\"}") == null);
    try testing.expect(try parse(arena,
        \\{"issue": {"html_url": "https://x/issues/1", "comments": 0}}
    ) == null);
    // Forgejo says no pull request as null.
    try testing.expect(try parse(arena,
        \\{"issue": {"html_url": "https://codeberg.org/acme/app/issues/1", "pull_request": null,
        \\  "updated_at": "2026-12-20T11:00:00+01:00", "comments": 0}}
    ) != null);
    try testing.expectError(error.InvalidEvent, parse(arena, "not json"));
    try testing.expectError(error.InvalidEvent, parse(arena, "[1]"));
}
