//! A forge that is one of two types, chosen at run time: a mirror run
//! over GitHub and Codeberg uses `Either(GitHub(Cli), Gitea(Cli))`. It
//! satisfies the forge contract itself, by passing every call on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ic = @import("../import/contract.zig");

pub fn Either(comptime A: type, comptime B: type) type {
    ic.assertForge(A);
    ic.assertForge(B);
    return union(enum) {
        const Self = @This();
        pub const Error = ic.SourceError;

        a: *A,
        b: *B,

        pub const counts_requests = ic.WriteBudget.countsRequests(A) and
            ic.WriteBudget.countsRequests(B);

        pub fn setWriteBudget(self: *Self, budget: ?*ic.WriteBudget) void {
            if (counts_requests) switch (self.*) {
                inline else => |f| f.setWriteBudget(budget),
            };
        }

        pub fn repository(self: *const Self) ic.Repository {
            return switch (self.*) {
                inline else => |f| f.repository(),
            };
        }
        pub fn problem(self: *const Self) []const u8 {
            return switch (self.*) {
                inline else => |f| f.problem(),
            };
        }
        pub fn check(self: *Self, arena: Allocator) Error!void {
            return switch (self.*) {
                inline else => |f| f.check(arena),
            };
        }
        pub fn canPush(self: *Self, arena: Allocator) Error!?bool {
            return switch (self.*) {
                inline else => |f| f.canPush(arena),
            };
        }

        pub fn isPrivate(self: *Self, arena: Allocator) Error!bool {
            return switch (self.*) {
                inline else => |f| f.isPrivate(arena),
            };
        }
        pub fn issues(self: *Self, arena: Allocator, q: ic.Query) Error!ic.IssuePage {
            return switch (self.*) {
                inline else => |f| f.issues(arena, q),
            };
        }
        pub fn issue(self: *Self, arena: Allocator, number: u64) Error!ic.Issue {
            return switch (self.*) {
                inline else => |f| f.issue(arena, number),
            };
        }
        pub fn comments(self: *Self, arena: Allocator, number: u64) Error![]const ic.Comment {
            return switch (self.*) {
                inline else => |f| f.comments(arena, number),
            };
        }
        pub fn user(self: *Self, arena: Allocator, login: []const u8) Error!?ic.User {
            return switch (self.*) {
                inline else => |f| f.user(arena, login),
            };
        }
        pub fn me(self: *Self, arena: Allocator) Error!ic.User {
            return switch (self.*) {
                inline else => |f| f.me(arena),
            };
        }
        pub fn createIssue(self: *Self, arena: Allocator, n: ic.NewIssue) Error!ic.Made {
            return switch (self.*) {
                inline else => |f| f.createIssue(arena, n),
            };
        }
        pub fn editIssue(
            self: *Self,
            arena: Allocator,
            number: u64,
            p: ic.IssuePatch,
        ) Error!ic.Made {
            return switch (self.*) {
                inline else => |f| f.editIssue(arena, number, p),
            };
        }
        pub fn deleteIssue(self: *Self, arena: Allocator, number: u64) Error!bool {
            return switch (self.*) {
                inline else => |f| f.deleteIssue(arena, number),
            };
        }
        pub fn createComment(
            self: *Self,
            arena: Allocator,
            number: u64,
            body: []const u8,
        ) Error!ic.MadeComment {
            return switch (self.*) {
                inline else => |f| f.createComment(arena, number, body),
            };
        }
        pub fn editComment(
            self: *Self,
            arena: Allocator,
            number: u64,
            id: u64,
            body: []const u8,
        ) Error!ic.MadeComment {
            return switch (self.*) {
                inline else => |f| f.editComment(arena, number, id, body),
            };
        }
        pub fn deleteComment(self: *Self, arena: Allocator, number: u64, id: u64) Error!void {
            return switch (self.*) {
                inline else => |f| f.deleteComment(arena, number, id),
            };
        }
        pub fn createdBy(
            self: *Self,
            arena: Allocator,
            login: []const u8,
            since: ic.Time,
        ) Error![]const ic.Issue {
            return switch (self.*) {
                inline else => |f| f.createdBy(arena, login, since),
            };
        }
        pub fn commitMessage(self: *Self, arena: Allocator, sha: []const u8) Error!?[]const u8 {
            return switch (self.*) {
                inline else => |f| f.commitMessage(arena, sha),
            };
        }
        pub fn originalUrl(self: *Self, arena: Allocator) Error!?[]const u8 {
            return switch (self.*) {
                inline else => |f| f.originalUrl(arena),
            };
        }
        pub fn reactions(
            self: *Self,
            arena: Allocator,
            number: u64,
            comment: ?u64,
        ) Error![]const ic.Reaction {
            return switch (self.*) {
                inline else => |f| f.reactions(arena, number, comment),
            };
        }
        pub fn react(
            self: *Self,
            arena: Allocator,
            number: u64,
            comment: ?u64,
            content: []const u8,
        ) Error!void {
            return switch (self.*) {
                inline else => |f| f.react(arena, number, comment, content),
            };
        }
        pub fn unreact(
            self: *Self,
            arena: Allocator,
            number: u64,
            comment: ?u64,
            content: []const u8,
        ) Error!void {
            return switch (self.*) {
                inline else => |f| f.unreact(arena, number, comment, content),
            };
        }
        pub fn editors(self: *Self, arena: Allocator, number: u64) Error!?[]const ic.Editor {
            return switch (self.*) {
                inline else => |f| f.editors(arena, number),
            };
        }
        pub fn uploadImage(
            self: *Self,
            arena: Allocator,
            number: u64,
            image: ic.Image,
        ) Error!?[]const u8 {
            return switch (self.*) {
                inline else => |f| f.uploadImage(arena, number, image),
            };
        }
        pub fn download(self: *Self, arena: Allocator, url: []const u8, max: u64) Error![]const u8 {
            return switch (self.*) {
                inline else => |f| f.download(arena, url, max),
            };
        }
        pub fn milestones(self: *Self, arena: Allocator) Error![]const ic.Milestone {
            return switch (self.*) {
                inline else => |f| f.milestones(arena),
            };
        }
        pub fn createMilestone(
            self: *Self,
            arena: Allocator,
            p: ic.MilestonePatch,
        ) Error!ic.Milestone {
            return switch (self.*) {
                inline else => |f| f.createMilestone(arena, p),
            };
        }
        pub fn editMilestone(
            self: *Self,
            arena: Allocator,
            id: u64,
            p: ic.MilestonePatch,
        ) Error!void {
            return switch (self.*) {
                inline else => |f| f.editMilestone(arena, id, p),
            };
        }
        pub fn blockedBy(self: *Self, arena: Allocator, number: u64) Error![]const u64 {
            return switch (self.*) {
                inline else => |f| f.blockedBy(arena, number),
            };
        }
        pub fn children(self: *Self, arena: Allocator, number: u64) Error!?[]const u64 {
            return switch (self.*) {
                inline else => |f| f.children(arena, number),
            };
        }
        pub fn hidden(self: *Self, arena: Allocator) Error![]const ic.Hidden {
            return switch (self.*) {
                inline else => |f| f.hidden(arena),
            };
        }
        pub fn lock(
            self: *Self,
            arena: Allocator,
            number: u64,
            on: bool,
            reason: ?[]const u8,
        ) Error!void {
            return switch (self.*) {
                inline else => |f| f.lock(arena, number, on, reason),
            };
        }
        pub fn link(self: *Self, arena: Allocator, l: ic.Link, add: bool) Error!void {
            return switch (self.*) {
                inline else => |f| f.link(arena, l, add),
            };
        }
        pub fn timeline(self: *Self, arena: Allocator, number: u64) Error![]const ic.Event {
            return switch (self.*) {
                inline else => |f| f.timeline(arena, number),
            };
        }
    };
}

test Either {
    const FakeForge = @import("../import/FakeForge.zig");
    ic.assertForge(Either(FakeForge, FakeForge));
}
