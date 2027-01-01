//! One merge of a patch, as `git issue patch merge` does it, summed up for
//! the status line. Runs on any backend: the TUI's worker thread opens its
//! own, the tests run it inline on the simulator.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");

const sync_job = @import("sync_job.zig");
const Id = @import("store.zig").Id;

const Oid = issuez.engine.Oid;
const shortId = issuez.format.uuid.shortId;

pub const Ask = struct {
    id: Id,
    /// The one looked at.
    revision: Oid,
    strategy: issuez.patch_merge.Strategy,
    rules: issuez.model.patch.Rules = .{},
    force: bool = false,
    delete_head: bool = false,
};

/// What came of it, in a fixed buffer: it outlives the job's memory.
pub const Result = struct {
    merged: bool = false,
    text_buf: [400]u8 = undefined,
    text_len: u16 = 0,

    pub fn text(r: *const Result) []const u8 {
        return r.text_buf[0..r.text_len];
    }

    pub fn say(r: *Result, comptime format: []const u8, args: anytype) void {
        r.text_len = @intCast(sync_job.printCut(&r.text_buf, format, args).len);
    }
};

/// `remote`: null merges into the base branch here.
pub fn run(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    remote: ?[]const u8,
    ask: *const Ask,
    progress: ?issuez.sync.Progress,
) Result {
    var out: Result = .{};
    attempt(B, backend, arena, remote, ask, progress, &out) catch |e| out.say(
        "not merged: {f}",
        .{sync_job.Why{ .err = e, .last = sync_job.lastLine(backend, e) }},
    );
    return out;
}

fn attempt(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    remote: ?[]const u8,
    ask: *const Ask,
    progress: ?issuez.sync.Progress,
    out: *Result,
) !void {
    const repo = try issuez.Repo(B).open(arena, backend);
    const id = ask.id.slice();
    const outcome = try issuez.PatchMerge(B).init(repo, remote).merge(arena, id, .{
        .strategy = ask.strategy,
        .revision = ask.revision,
        .rules = .{ .base_or = ask.rules },
        .force = ask.force,
        .delete_head = ask.delete_head,
        .progress = progress,
    }, .{});
    const m = switch (outcome) {
        .merged => |m| m,
        .refused => |list| {
            var why: std.Io.Writer.Allocating = .init(arena);
            for (list, 0..) |o, n| try why.writer.print("{s}{f}", .{ if (n > 0) "; " else "", o });
            return out.say("not merged: {s}", .{why.written()});
        },
        .conflicts => |paths| return out.say("not merged, both sides changed {s}: merge the " ++
            "base into the branch, then U", .{try std.mem.join(arena, ", ", paths)}),
        .superseded => return out.say(
            "not merged: it has a newer revision by now, look at that one first",
            .{},
        ),
    };
    out.merged = true;
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    try w.print("{s} #{s} {s} {s}", .{
        if (m.found) "closed" else "merged",
        shortId(id),
        if (m.found) "that was already in" else "into",
        m.base,
    });
    var closed: usize = 0;
    for (m.closes) |c| switch (c.result) {
        .closed => closed += 1,
        .done, .missing => {},
        .refused => |e| try w.print(" · #{s} stays open: {s}", .{
            shortId(c.id), issuez.errors.describe(e) orelse @errorName(e),
        }),
    };
    if (closed > 0) try w.print(" · closed {d} {s}", .{
        closed, if (closed == 1) "issue" else "issues",
    });
    if (m.trouble) |e| try w.print(" · but then: {s}; y sends the rest", .{
        issuez.errors.describe(e) orelse @errorName(e),
    });
    if (m.local) |l| switch (l) {
        .moved, .current, .absent => {},
        .diverged => try w.print(" · your {s} has other commits, so it stays", .{m.base}),
        .in_use => try w.print(" · your {s} stays: changes are in the way", .{m.base}),
    };
    if (m.head_branch) |h| {
        const gone = h.here == .deleted or (h.remote orelse .absent) == .deleted;
        const kept = switch (h.here) {
            .in_use => " here, it is checked out",
            .moved => " here, it has other commits",
            .needed => ": another open patch needs it",
            .deleted, .absent => if ((h.remote orelse .absent) == .moved)
                " on the remote, it has other commits"
            else
                "",
        };
        if (gone) try w.print(" · deleted {s}", .{h.name});
        if (kept.len > 0) try w.print(" · {s} stays{s}", .{ h.name, kept });
    }
    out.say("{s}", .{text.written()});
}
