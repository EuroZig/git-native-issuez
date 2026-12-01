//! A source in memory, for tests and the simulator: issues, comments and
//! users as given, pages of `page_size`, and failures injected per call.

const FakeSource = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const contract = @import("contract.zig");

pub const Error = contract.SourceError;

repo: contract.Repository = .{
    .forge = .github,
    .host = "github.com",
    .owner = "octo",
    .name = "demo",
},
/// Pull requests too, as the forges list them.
issue_list: []const contract.Issue = &.{},
comment_list: []const NumberedComment = &.{},
users: []const contract.User = &.{},
page_size: u32 = 2,
/// The `check` result.
check_error: ?Error = null,
/// Fail the call with this index (0 is the first call of any method).
fail_at: ?Failure = null,
/// Calls made so far, of any method.
calls: u32 = 0,
last_problem: []const u8 = "",

pub const NumberedComment = struct { number: u64, comment: contract.Comment };
pub const Failure = struct { call: u32, err: Error };

pub fn repository(self: *const FakeSource) contract.Repository {
    return self.repo;
}

pub fn problem(self: *const FakeSource) []const u8 {
    return self.last_problem;
}

fn step(self: *FakeSource) Error!void {
    defer self.calls += 1;
    if (self.fail_at) |f| if (f.call == self.calls) {
        self.last_problem = "injected failure";
        return f.err;
    };
}

pub fn check(self: *FakeSource, arena: Allocator) Error!void {
    _ = arena;
    if (self.check_error) |e| {
        self.last_problem = switch (e) {
            error.ToolMissing => "fake: install the tool",
            error.NotSignedIn => "fake: sign in",
            else => "fake: check failed",
        };
        return e;
    }
}

fn matches(i: contract.Issue, state: contract.StateFilter) bool {
    return switch (state) {
        .all => true,
        .open => i.state == .open,
        .closed => i.state == .closed,
    };
}

pub fn issues(self: *FakeSource, arena: Allocator, q: contract.Query) Error!contract.IssuePage {
    try self.step();
    var list: std.ArrayList(contract.Issue) = .empty;
    for (self.issue_list) |i| if (matches(i, q.state)) try list.append(arena, i);
    // Newest first, as the forges list them.
    std.mem.reverse(contract.Issue, list.items);
    const page: usize = if (q.cursor) |c|
        std.fmt.parseInt(usize, c, 10) catch return error.BadResponse
    else
        1;
    const start = @min(list.items.len, (page - 1) * self.page_size);
    const end = @min(list.items.len, start + self.page_size);
    return .{
        .issues = list.items[start..end],
        .next = if (end < list.items.len)
            try std.fmt.allocPrint(arena, "{d}", .{page + 1})
        else
            null,
    };
}

pub fn issue(self: *FakeSource, arena: Allocator, number: u64) Error!contract.Issue {
    _ = arena;
    try self.step();
    for (self.issue_list) |i| if (i.number == number) return i;
    self.last_problem = "no such issue";
    return error.NotFound;
}

pub fn comments(self: *FakeSource, arena: Allocator, number: u64) Error![]const contract.Comment {
    try self.step();
    var list: std.ArrayList(contract.Comment) = .empty;
    for (self.comment_list) |c| if (c.number == number) try list.append(arena, c.comment);
    return list.items;
}

pub fn user(self: *FakeSource, arena: Allocator, login: []const u8) Error!?contract.User {
    _ = arena;
    try self.step();
    for (self.users) |u| if (std.mem.eql(u8, u.login, login)) return u;
    self.last_problem = "no such user";
    return null;
}

test "pages, newest first" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t0: contract.Time = .{ .seconds = 0 };
    const x: contract.User = .{ .login = "x" };
    var src: FakeSource = .{ .issue_list = &.{
        .{ .number = 1, .title = "a", .author = x, .created = t0 },
        .{ .number = 2, .title = "b", .author = x, .created = t0, .state = .closed },
        .{ .number = 3, .title = "c", .author = x, .created = t0 },
    } };
    const p1 = try src.issues(arena, .{ .state = .all });
    try std.testing.expectEqual(@as(usize, 2), p1.issues.len);
    try std.testing.expectEqual(@as(u64, 3), p1.issues[0].number);
    try std.testing.expectEqualStrings("2", p1.next.?);
    const p2 = try src.issues(arena, .{ .state = .all, .cursor = p1.next });
    try std.testing.expectEqual(@as(usize, 1), p2.issues.len);
    try std.testing.expect(p2.next == null);
    const open = try src.issues(arena, .{});
    try std.testing.expectEqual(@as(usize, 2), open.issues.len);
    src.fail_at = .{ .call = src.calls, .err = error.RateLimited };
    try std.testing.expectError(error.RateLimited, src.issue(arena, 1));
}
