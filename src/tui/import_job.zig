//! One import in the TUI: the source the prompt names, read into a plan,
//! then the rows the user marks written. The same library calls as
//! `git issue import` (`Importer.plan`, `apply`). Runs on any backend and
//! source: the TUI's worker runs it with its own git and the forge's CLI,
//! the tests inline on the simulator with a fake source.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");

const imp = issuez.import;
const contract = imp.contract;
const importer = imp.importer;

/// The prompt's text: an address as `.gitissuez` takes one
/// (`repo_config.parseAddress`: `https://codeberg.org/acme/app`,
/// `forgejo:git.example.com/acme/app`), or `forgejo:owner/repo` with the
/// instance after it: `forgejo:owner/repo git.example.com`.
pub fn parseSource(
    arena: Allocator,
    text: []const u8,
) error{ InvalidProvider, OutOfMemory }!contract.Repository {
    var words = std.mem.tokenizeAny(u8, text, " \t");
    const first = words.next() orelse return error.InvalidProvider;
    const address = issuez.repo_config.parseAddress(arena, first, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUrl => return error.InvalidProvider,
    };
    var r = switch (address) {
        .repository => |r| r,
        .which_forge => return error.InvalidProvider,
    };
    if (words.next()) |instance| {
        if (r.forge == .github) return error.InvalidProvider;
        r.host = imp.cli.hostOf(instance) orelse return error.InvalidProvider;
    }
    if (words.next() != null) return error.InvalidProvider;
    return r;
}

/// What the prompt starts with, from a remote's URL: its address
/// (`forgejo:git.example.com/o/r`), a guess of Forgejo on a host it
/// can't tell. Empty when the URL names no forge repository.
pub fn prefill(arena: Allocator, remote_url: ?[]const u8) Allocator.Error![]const u8 {
    const url = remote_url orelse return "";
    const r = (try imp.cli.parseRemoteUrl(arena, url)) orelse return "";
    const repo = r.repository(r.forge orelse .forgejo);
    return std.fmt.allocPrint(arena, "{f}", .{std.fmt.alt(repo, .formatAddress)});
}

/// A remote issue the picker shows: one with something to import.
pub const Row = struct {
    /// Into the plan's items.
    index: u32,
    number: u64,
    title: []const u8,
    /// `new`, `new · closed there`, `2 new comments`, ...
    detail: []const u8,
    closed: bool,
    /// Marked when the picker opens: new open issues and every update.
    premark: bool,
};

pub fn rowsOf(arena: Allocator, plan: importer.Plan) Allocator.Error![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    const forge = plan.repository.forge.displayName();
    for (plan.items, 0..) |it, n| {
        if (it.action == .unchanged) continue;
        var d: std.Io.Writer.Allocating = .init(arena);
        const w = &d.writer;
        switch (it.action) {
            .create => {
                w.writeAll("new") catch return error.OutOfMemory;
                if (it.remote.state == .closed) w.print(", closed on {s}", .{forge}) catch
                    return error.OutOfMemory;
                if (it.remote.comments) |c| if (c > 0)
                    w.print(", {d} comment{s}", .{ c, plural(c) }) catch return error.OutOfMemory;
            },
            .update => {
                w.print("#{s}:", .{issuez.shortId(it.local.?.id)}) catch return error.OutOfMemory;
                const c = it.new_comments orelse 0;
                if (c > 0)
                    w.print(" {d} new comment{s}", .{ c, plural(c) }) catch
                        return error.OutOfMemory;
                if (it.state) |s| w.print("{s} {s} on {s}", .{
                    if (c > 0) "," else "",
                    if (s == .closed) "closed" else "reopened",
                    forge,
                }) catch return error.OutOfMemory;
                if (it.number) |num| w.print("{s} gets #{d}", .{
                    if (c > 0 or it.state != null) "," else "",
                    num,
                }) catch return error.OutOfMemory;
            },
            .unchanged => unreachable,
        }
        if (it.number_taken) w.writeAll(", no number (taken here)") catch return error.OutOfMemory;
        try rows.append(arena, .{
            .index = @intCast(n),
            .number = it.remote.number,
            .title = it.remote.title,
            .detail = d.written(),
            .closed = it.remote.state == .closed,
            .premark = it.action == .update or it.remote.state == .open,
        });
    }
    return rows.items;
}

fn plural(n: u32) []const u8 {
    return if (n == 1) "" else "s";
}

/// What an import did or why it failed, in fixed buffers: it outlives
/// the job's memory.
pub const Summary = struct {
    ok: bool = true,
    /// It stopped before planning was done: nothing was written.
    planning: bool = false,
    /// The forge refused the login, or there was none: a token would do.
    signed_out: bool = false,
    forge: contract.Forge = .github,
    host_buf: [128]u8 = undefined,
    host_len: u8 = 0,
    created: u32 = 0,
    updated: u32 = 0,
    failed: u32 = 0,
    not_reached: u32 = 0,
    source_buf: [160]u8 = undefined,
    source_len: u8 = 0,
    message_buf: [400]u8 = undefined,
    message_len: u16 = 0,

    pub fn source(s: *const Summary) []const u8 {
        return s.source_buf[0..s.source_len];
    }

    pub fn message(s: *const Summary) []const u8 {
        return s.message_buf[0..s.message_len];
    }

    pub fn host(s: *const Summary) []const u8 {
        return s.host_buf[0..s.host_len];
    }

    pub fn setSource(s: *Summary, r: contract.Repository) void {
        var w: std.Io.Writer = .fixed(&s.source_buf);
        w.print("{f}", .{std.fmt.alt(r, .formatAddress)}) catch {};
        s.source_len = @intCast(w.end);
        const n = @min(r.host.len, s.host_buf.len);
        @memcpy(s.host_buf[0..n], r.host[0..n]);
        s.host_len = @intCast(n);
        s.forge = r.forge;
    }

    pub fn fail(s: *Summary, comptime format: []const u8, args: anytype) void {
        s.ok = false;
        var w: std.Io.Writer = .fixed(&s.message_buf);
        w.print(format, args) catch {};
        s.message_len = @intCast(w.end);
    }

    /// The status line.
    pub fn report(s: *const Summary, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        if (s.planning) {
            w.print("import from {s} failed: {s}", .{ s.source(), s.message() }) catch {};
            return w.buffered();
        }
        w.print("imported {d}, updated {d} from {s}", .{
            s.created, s.updated, s.source(),
        }) catch {};
        if (s.failed > 0) w.print(" · {d} failed", .{s.failed}) catch {};
        if (s.message_len > 0) w.print(": {s}", .{s.message()}) catch {};
        if (s.not_reached > 0)
            w.print(" · {d} not yet: I imports again", .{s.not_reached}) catch {};
        return w.buffered();
    }
};

/// A plan of source `S` into backend `B`, and its apply.
pub fn Job(comptime B: type, comptime S: type) type {
    return struct {
        const Self = @This();

        importer: imp.Importer(B, S),
        plan: ?importer.Plan = null,
        cancel: ?*const std.atomic.Value(bool) = null,

        pub fn init(repo: issuez.engine.Repo(B), source: *S) Self {
            return .{ .importer = .init(repo, source) };
        }

        fn options(self: *const Self) importer.Options {
            // Everything: the picker marks what to take.
            return .{ .state = .all, .cancel = self.cancel };
        }

        /// The rows to choose from, in `arena`, which must outlive the
        /// plan; a failure is said in `summary`.
        pub fn planRows(self: *Self, arena: Allocator, summary: *Summary) ?[]const Row {
            const source = self.importer.source;
            summary.setSource(source.repository());
            summary.planning = true;
            source.check(arena) catch |e| {
                summary.signed_out = e == error.NotSignedIn;
                summary.fail("{s}", .{problemOf(source, e)});
                return null;
            };
            const p = self.importer.plan(arena, self.options()) catch |e| {
                summary.signed_out = e == error.NotSignedIn;
                if (contract.isSourceError(e))
                    summary.fail("{s}", .{problemOf(source, e)})
                else
                    summary.fail("{f}", .{issuez.errors.Description{ .err = e, .limits = .{} }});
                return null;
            };
            self.plan = p;
            summary.planning = false;
            return rowsOf(arena, p) catch {
                summary.planning = true;
                summary.fail("out of memory", .{});
                return null;
            };
        }

        /// The plan's items `selected` marks, written.
        pub fn apply(self: *Self, arena: Allocator, selected: []const bool) Summary {
            var out: Summary = .{};
            const p = self.plan orelse {
                out.fail("nothing planned", .{});
                return out;
            };
            out.setSource(p.repository);
            const r = self.importer.apply(arena, p, selected, self.options()) catch {
                out.fail("out of memory", .{});
                return out;
            };
            out.created = @intCast(r.count(.create));
            out.updated = @intCast(r.count(.update));
            out.failed = @intCast(r.failures.len);
            out.not_reached = @intCast(r.not_reached);
            if (r.stopped) |e| {
                if (e == error.Canceled)
                    out.fail("canceled", .{})
                else
                    out.fail("{s}", .{if (r.problem.len > 0) r.problem else @errorName(e)});
            } else if (r.failures.len > 0) {
                out.fail("#{d}: {f}", .{
                    r.failures[0].number,
                    issuez.errors.Description{ .err = r.failures[0].err, .limits = .{} },
                });
            }
            self.plan = null;
            return out;
        }
    };
}

fn problemOf(source: anytype, e: anyerror) []const u8 {
    const p = source.problem();
    return if (p.len > 0) p else @errorName(e);
}

const testing = std.testing;

test parseSource {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const a = try parseSource(ar, "github:octo/demo");
    try testing.expectEqual(contract.Forge.github, a.forge);
    const b = try parseSource(ar, " forgejo:o/r  https://git.example.com/ ");
    try testing.expectEqualStrings("git.example.com", b.host);
    const c = try parseSource(ar, "forgejo:git.example.com/o/r");
    try testing.expectEqualStrings("git.example.com", c.host);
    const d = try parseSource(ar, "https://codeberg.org/o/r");
    try testing.expectEqual(contract.Forge.forgejo, d.forge);
    try testing.expectEqualStrings("r", d.name);
    try testing.expectError(error.InvalidProvider, parseSource(ar, "github:o/r host"));
    try testing.expectError(error.InvalidProvider, parseSource(ar, ""));
    try testing.expectError(error.InvalidProvider, parseSource(ar, "forgejo:o/r a b"));
    const unknown_host = parseSource(ar, "https://git.example.com/o/r");
    try testing.expectError(error.InvalidProvider, unknown_host);
}

test prefill {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const gh = try prefill(a, "git@github.com:octo/demo.git");
    try testing.expectEqualStrings("github:octo/demo", gh);
    try testing.expectEqualStrings("forgejo:o/r", try prefill(a, "https://codeberg.org/o/r"));
    try testing.expectEqualStrings(
        "forgejo:git.example.com/o/r",
        try prefill(a, "https://git.example.com/o/r.git"),
    );
    try testing.expectEqualStrings("", try prefill(a, "sim:hub"));
    try testing.expectEqualStrings("", try prefill(a, null));
}
