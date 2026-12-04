//! Server-assigned issue numbers (format.md §3 and §11): after a push is
//! accepted, every issue without an `X-Number` gets the next one, in one
//! commit by the server on the issue's tip:
//!
//!     Number the issue #12
//!
//!     X-Number: 12
//!
//! A number is never given twice, even after its issue is purged: the
//! counter `issuez-host.nextNumber` in the repository's configuration
//! holds the next one, and only goes up. Without it, it starts one above
//! the highest number in the repository. A number a client gave (an
//! admin, with the policy's `numbers` action) moves it above that number.
//!
//! The caller holds the repository's numbering lock (`lock_file`), so
//! reading the counter, writing the commits and saving the counter happen
//! together.
//!
//! The counter also decides whether the server numbers a repository at
//! all. Without it, the server gives none: the repository's numbers can be
//! a forge's, and only an admin knows. An import starts the counter if
//! none of its issues has a number (`hook.zig`), and `repo number <name>`
//! starts it for a repository that has none (`repos.zig`).
//!
//! `ISSUEZ_HOST_NUMBERS=off` turns numbering off on the whole server
//! (`enabled`). Who may push a number of their own is the policy's
//! `numbers` action either way. The counter stays, so turned on again,
//! numbering goes on from where it stopped.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const object = issuez.backend.object;
const Oid = object.Oid;
const IssueRef = issuez.IssueRef;

/// In the repository's directory.
pub const lock_file = "issuez-host-numbers.lock";
pub const counter_key = "issuez-host.nextNumber";
pub const issue_prefix = "refs/issues/";

/// format.md §3: at most 2^53.
pub const max_number: u64 = 1 << 53;

/// `on` (the default) or `off`. sshd passes it to sessions (`SetEnv`,
/// from the container's entry point), so the hooks see it.
pub const env = "ISSUEZ_HOST_NUMBERS";

/// Whether the server gives numbers: `env` unset, empty or `on`, or not
/// (`off`). Any other value is InvalidSetting.
pub fn enabled(environ_map: *const std.process.Environ.Map) error{InvalidSetting}!bool {
    const value = environ_map.get(env) orelse return true;
    if (value.len == 0 or std.mem.eql(u8, value, "on")) return true;
    if (std.mem.eql(u8, value, "off")) return false;
    return error.InvalidSetting;
}

/// Tries for one issue when pushes keep moving its ref.
const max_tries = 5;

pub const Given = struct {
    number: u64,
    id: []const u8,
    title: []const u8,
};

pub const Result = struct {
    /// In the order the numbers were given.
    given: []const Given,
    /// Issues left without a number: their ref kept moving, or they
    /// could not be read. The next run numbers them.
    missed: []const []const u8,
    /// Why numbering stopped early, if it did.
    failure: ?anyerror = null,
    /// Issues without a number that got none, because the repository has
    /// no counter.
    uncounted: usize = 0,
};

/// Whether numbering needs the counter (`counted`), or starts it if it is
/// missing (`start`).
pub const Start = enum { counted, start };

/// What the order of numbering needs to know of an issue.
pub const Candidate = struct {
    ref: IssueRef,
    created: i64,
    title: []const u8,

    /// The oldest root commit first, then by ID.
    pub fn lessThan(_: void, a: Candidate, b: Candidate) bool {
        if (a.created != b.created) return a.created < b.created;
        return std.mem.lessThan(u8, a.ref.id(), b.ref.id());
    }
};

pub fn Numberer(comptime B: type) type {
    const Repo = issuez.Repo(B);
    return struct {
        const Self = @This();
        pub const Error = B.Error || Repo.LoadError || Allocator.Error ||
            error{ IdentityUnknown, CounterInvalid, NumbersExhausted };

        backend: *B,

        pub fn init(backend: *B) Self {
            return .{ .backend = backend };
        }

        /// Numbers the issues at `names` (refs under `refs/issues/`; others
        /// are ignored) that have none and are not deleted. With `counted`,
        /// a repository without the counter gets no numbers.
        pub fn numberRefs(
            self: Self,
            arena: Allocator,
            names: []const []const u8,
            mode: Start,
        ) Error!Result {
            const repo = Repo.init(self.backend);
            var candidates: std.ArrayList(Candidate) = .empty;
            var missed: std.ArrayList([]const u8) = .empty;
            for (names) |name| {
                if (!std.mem.startsWith(u8, name, issue_prefix)) continue;
                const tip = (try self.backend.resolveRef(name)) orelse continue;
                const ref: IssueRef = .{ .name = name, .tip = tip };
                const issue = repo.load(arena, ref) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        try missed.append(arena, ref.id());
                        continue;
                    },
                };
                if (issue.number != null or issue.deleted) continue;
                try candidates.append(arena, .{
                    .ref = ref,
                    .created = issue.created,
                    .title = issue.title,
                });
            }
            std.mem.sort(Candidate, candidates.items, {}, Candidate.lessThan);
            if (mode == .counted and try self.readCounter(arena) == null) return .{
                .given = &.{},
                .missed = missed.items,
                .uncounted = candidates.items.len,
            };

            var next = try self.startNumber(arena, repo);
            const start = next;
            var given: std.ArrayList(Given) = .empty;
            // If git fails on one, the numbers given so far still count:
            // the counter and the report have them, the rest are missed.
            var failure: ?anyerror = null;
            for (candidates.items) |c| {
                if (next > max_number) {
                    failure = error.NumbersExhausted;
                    break;
                }
                const ok = self.give(arena, repo, c.ref, next) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        failure = e;
                        break;
                    },
                };
                if (ok) {
                    const g: Given = .{ .number = next, .id = c.ref.id(), .title = c.title };
                    try given.append(arena, g);
                    next += 1;
                }
            }
            // A numbered issue whose ref moved meanwhile kept its number:
            // only the ones that kept moving are missed.
            for (candidates.items) |c| {
                for (given.items) |g| {
                    if (std.mem.eql(u8, g.id, c.ref.id())) break;
                } else if (self.stillUnnumbered(arena, repo, c.ref.name) catch true)
                    try missed.append(arena, c.ref.id());
            }
            if (next != start or try self.readCounter(arena) == null)
                try self.saveCounter(arena, next);
            return .{ .given = given.items, .missed = missed.items, .failure = failure };
        }

        /// Every issue of the repository: for setup and `repo number`.
        pub fn numberAll(self: Self, arena: Allocator, mode: Start) Error!Result {
            const all = try self.backend.listRefs(arena, issue_prefix);
            var names: std.ArrayList([]const u8) = .empty;
            for (all) |r| try names.append(arena, r.name);
            return self.numberRefs(arena, names.items, mode);
        }

        /// Starts the counter, if the repository has none, so that the
        /// server numbers its issues from now on.
        pub fn startCounter(self: Self, arena: Allocator) Error!void {
            if (try self.readCounter(arena) == null) try self.saveCounter(arena, 1);
        }

        /// The counter, moved above every number in the repository.
        fn startNumber(self: Self, arena: Allocator, repo: Repo) Error!u64 {
            const saved = try self.readCounter(arena);
            const numbers = try repo.numbers(arena);
            var highest: u64 = 0;
            var it = numbers.keyIterator();
            while (it.next()) |n| highest = @max(highest, n.*);
            return @max(saved orelse 1, highest + 1);
        }

        /// The highest value of the counter: saving adds the new value
        /// before it removes the old, so a crash between leaves both.
        pub fn readCounter(self: Self, arena: Allocator) Error!?u64 {
            const values = try self.backend.configGetAll(arena, counter_key);
            var best: ?u64 = null;
            for (values) |v| {
                const n = std.fmt.parseInt(u64, v, 10) catch return error.CounterInvalid;
                if (n == 0) return error.CounterInvalid;
                best = @max(best orelse 0, n);
            }
            return best;
        }

        fn saveCounter(self: Self, arena: Allocator, next: u64) Error!void {
            const old = try self.backend.configGetAll(arena, counter_key);
            const text = try std.fmt.allocPrint(arena, "{d}", .{next});
            try self.backend.configAdd(counter_key, text);
            for (old) |v| {
                if (!std.mem.eql(u8, v, text)) try self.backend.configUnsetValue(counter_key, v);
            }
        }

        /// One number commit on the issue's tip. If a push moves the ref
        /// in between, it reads the new tip and tries again; a new tip
        /// that has a number keeps it (false).
        fn give(self: Self, arena: Allocator, repo: Repo, first: IssueRef, n: u64) Error!bool {
            var ref = first;
            var tries: usize = 0;
            while (tries < max_tries) : (tries += 1) {
                const c = try numberCommit(B, self.backend, arena, ref.tip, n);
                self.backend.updateRefs(&.{.{
                    .name = ref.name,
                    .op = .{ .update = .{ .new = c, .old = ref.tip } },
                }}) catch |e| switch (e) {
                    error.RefConflict => {
                        const tip = (try self.backend.resolveRef(ref.name)) orelse return false;
                        ref = .{ .name = ref.name, .tip = tip };
                        const issue = repo.load(arena, ref) catch return false;
                        if (issue.number != null or issue.deleted) return false;
                        continue;
                    },
                    else => |other| return other,
                };
                return true;
            }
            return false;
        }

        fn stillUnnumbered(self: Self, arena: Allocator, repo: Repo, name: []const u8) Error!bool {
            const tip = (try self.backend.resolveRef(name)) orelse return false;
            const issue = repo.load(arena, .{ .name = name, .tip = tip }) catch return true;
            return issue.number == null and !issue.deleted;
        }
    };
}

/// The commit that gives `tip`'s issue the number `n`: the empty tree,
/// `tip` its only parent, by the backend's identity (the server's).
pub fn numberCommit(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    tip: Oid,
    n: u64,
) (B.Error || Allocator.Error || error{IdentityUnknown})!Oid {
    const who = try backend.identity(arena);
    const c: object.Commit = .{
        .tree = try backend.writeObject(.tree, ""),
        .parents = try arena.dupe(Oid, &.{tip}),
        .author = who.author,
        .committer = who.committer,
        .message = try std.fmt.allocPrint(
            arena,
            "Number the issue #{d}\n\nX-Number: {d}\n",
            .{ n, n },
        ),
    };
    return backend.writeObject(.commit, try c.serializeAlloc(arena));
}

/// `#12 is issue 3f9a1c2 (Crash on start)`, one line for each.
pub fn report(w: *std.Io.Writer, given: []const Given) std.Io.Writer.Error!void {
    for (given) |g| {
        const short = g.id[0..@min(7, g.id.len)];
        try w.print("#{d} is issue {s} ({s})\n", .{ g.number, short, oneLine(g.title) });
    }
}

/// The title up to its first line break: a title from another tool may
/// have one, and the report is one line per issue.
fn oneLine(title: []const u8) []const u8 {
    const end = std.mem.findAny(u8, title, "\r\n") orelse title.len;
    return title[0..end];
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const GitSim = issuez.backend.GitSim;

const Fx = struct {
    arena_state: std.heap.ArenaAllocator,
    world: GitSim.World,
    sim: GitSim,

    fn init(fx: *Fx) !void {
        fx.arena_state = .init(testing.allocator);
        fx.world = .{ .clones = &.{.{ .name = "served" }} };
        fx.sim = try GitSim.init(fx.arena_state.allocator(), &fx.world, 0);
    }

    fn deinit(fx: *Fx) void {
        fx.arena_state.deinit();
    }

    fn repo(fx: *Fx) issuez.Repo(GitSim) {
        return .init(&fx.sim);
    }

    fn numberer(fx: *Fx) Numberer(GitSim) {
        return .init(&fx.sim);
    }

    /// A new issue's ref name.
    fn issue(fx: *Fx, title: []const u8, number: ?u64) ![]const u8 {
        const arena = fx.arena_state.allocator();
        const created = try fx.repo().create(arena, .{ .title = title, .number = number }, .{});
        return std.fmt.allocPrint(arena, "{s}{s}", .{ issue_prefix, created.id });
    }

    fn numberOf(fx: *Fx, name: []const u8) !?u64 {
        const arena = fx.arena_state.allocator();
        const tip = (try fx.sim.resolveRef(name)).?;
        return (try fx.repo().load(arena, .{ .name = name, .tip = tip })).number;
    }
};

fn candidate(name: []const u8, created: i64) Candidate {
    const z: Oid = .{ .bytes = @splat(0), .object_format = .sha1 };
    return .{ .ref = .{ .name = name, .tip = z }, .created = created, .title = "" };
}

test "Candidate.lessThan: oldest first, then by ID" {
    var list = [_]Candidate{
        candidate("refs/issues/aaa", 9),
        candidate("refs/issues/ccc", 5),
        candidate("refs/issues/bbb", 5),
    };
    std.mem.sort(Candidate, &list, {}, Candidate.lessThan);
    try testing.expectEqualStrings("bbb", list[0].ref.id());
    try testing.expectEqualStrings("ccc", list[1].ref.id());
    try testing.expectEqualStrings("aaa", list[2].ref.id());
}

test "numbers from 1, in order, and the counter goes on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    const first = try fx.issue("First", null);
    const second = try fx.issue("Second", null);

    const r = try fx.numberer().numberRefs(arena, &.{ second, first, "refs/meta/other" }, .start);
    try testing.expectEqual(2, r.given.len);
    try testing.expectEqual(0, r.missed.len);
    try testing.expectEqual(1, (try fx.numberOf(first)).?);
    try testing.expectEqual(2, (try fx.numberOf(second)).?);
    try testing.expectEqual(3, (try fx.numberer().readCounter(arena)).?);

    // The commit: the server's message on the old tip.
    const tip = (try fx.sim.resolveRef(first)).?;
    const obj = (try fx.sim.readObject(arena, tip)).?;
    const c = try object.Commit.parse(arena, .sha1, obj.data);
    try testing.expectEqualStrings("Number the issue #1\n\nX-Number: 1\n", c.message);
    try testing.expectEqual(1, c.parents.len);

    // Numbered issues are left alone.
    const again = try fx.numberer().numberRefs(arena, &.{ first, second }, .counted);
    try testing.expectEqual(0, again.given.len);

    var out: std.Io.Writer.Allocating = .init(arena);
    try report(&out.writer, r.given);
    const want = try std.fmt.allocPrint(arena, "#1 is issue {s} (First)\n" ++
        "#2 is issue {s} (Second)\n", .{
        first[issue_prefix.len..][0..7], second[issue_prefix.len..][0..7],
    });
    try testing.expectEqualStrings(want, out.written());
}

test "a number is never given again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    const a = try fx.issue("A", null);
    _ = try fx.numberer().numberAll(arena, .start);
    try testing.expectEqual(1, (try fx.numberOf(a)).?);

    // The issue goes (a purge removes its ref): #1 stays used.
    const gone = (try fx.sim.resolveRef(a)).?;
    try fx.sim.updateRefs(&.{.{ .name = a, .op = .{ .delete = gone } }});
    const b = try fx.issue("B", null);
    _ = try fx.numberer().numberAll(arena, .start);
    try testing.expectEqual(2, (try fx.numberOf(b)).?);
}

test "the counter starts above the numbers there are, and moves above a client's" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    _ = try fx.issue("Imported", 7);
    const new = try fx.issue("New", null);
    _ = try fx.numberer().numberAll(arena, .start);
    try testing.expectEqual(8, (try fx.numberOf(new)).?);
    try testing.expectEqual(9, (try fx.numberer().readCounter(arena)).?);

    // An admin numbered one #10: the next is #11.
    _ = try fx.issue("Admin's", 10);
    const later = try fx.issue("Later", null);
    _ = try fx.numberer().numberRefs(arena, &.{later}, .counted);
    try testing.expectEqual(11, (try fx.numberOf(later)).?);
}

test "a counter that a crash left twice reads as the higher" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    try fx.sim.configAdd(counter_key, "4");
    try fx.sim.configAdd(counter_key, "5");
    try testing.expectEqual(5, (try fx.numberer().readCounter(arena)).?);
    const a = try fx.issue("A", null);
    _ = try fx.numberer().numberAll(arena, .start);
    try testing.expectEqual(5, (try fx.numberOf(a)).?);
    const values = try fx.sim.configGetAll(arena, counter_key);
    try testing.expectEqual(1, values.len);
    try testing.expectEqualStrings("6", values[0]);

    try fx.sim.configAdd(counter_key, "x");
    try testing.expectError(error.CounterInvalid, fx.numberer().readCounter(arena));
}

test "without the counter, only a start gives numbers" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    _ = try fx.issue("Forge's", 16);
    const a = try fx.issue("A", null);
    const waiting = try fx.numberer().numberAll(arena, .counted);
    try testing.expectEqual(0, waiting.given.len);
    try testing.expectEqual(1, waiting.uncounted);
    try testing.expectEqual(null, try fx.numberOf(a));
    try testing.expectEqual(null, try fx.numberer().readCounter(arena));

    // A start numbers it above the numbers there are, and makes the counter.
    const started = try fx.numberer().numberAll(arena, .start);
    try testing.expectEqual(17, (try fx.numberOf(a)).?);
    try testing.expectEqual(0, started.uncounted);
    const b = try fx.issue("B", null);
    _ = try fx.numberer().numberAll(arena, .counted);
    try testing.expectEqual(18, (try fx.numberOf(b)).?);
}

test "startCounter: from 1, and a counter that exists stays" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    try fx.numberer().startCounter(arena);
    try testing.expectEqual(1, (try fx.numberer().readCounter(arena)).?);
    const a = try fx.issue("A", null);
    _ = try fx.numberer().numberAll(arena, .counted);
    try testing.expectEqual(1, (try fx.numberOf(a)).?);
    try fx.numberer().startCounter(arena);
    try testing.expectEqual(2, (try fx.numberer().readCounter(arena)).?);
}

test "deleted issues get no number" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    const a = try fx.issue("A", null);
    _ = try fx.repo().setDeleted(arena, a, .{ .deleted = true }, .{});
    const r = try fx.numberer().numberAll(arena, .start);
    try testing.expectEqual(0, r.given.len);
    try testing.expectEqual(null, try fx.numberOf(a));
}

test enabled {
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try testing.expect(try enabled(&map));
    try map.put(env, "");
    try testing.expect(try enabled(&map));
    try map.put(env, "on");
    try testing.expect(try enabled(&map));
    try map.put(env, "off");
    try testing.expect(!try enabled(&map));
    try map.put(env, "no");
    try testing.expectError(error.InvalidSetting, enabled(&map));
}

test oneLine {
    try testing.expectEqualStrings("Crash", oneLine("Crash\non start"));
    try testing.expectEqualStrings("Crash on start", oneLine("Crash on start"));
}
