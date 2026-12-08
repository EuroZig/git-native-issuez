//! Server-assigned issue numbers (format.md §9 and §11): after a push is
//! accepted, every issue without a number from this server gets the next
//! one, in one commit by the server on the issue's tip:
//!
//!     Number the issue #12 on flow-control.dev
//!
//!     Provider-ID: issuez:flow-control.dev/git-native-issuez#12
//!
//! The `Provider-ID` names the server by its hostname and the repository
//! by its name (`HostRepository`), so its numbers are its own: a forge's,
//! another server's and a mirror's are other sources, and never collide.
//! `X-Number` is no number (format.md §3).
//!
//! A number is never given twice, even after its issue is purged: the
//! counter `issuez-host.nextNumber` in the repository's configuration
//! holds the next one, and only goes up. Without it, it starts one above
//! the highest number of this server in the repository.
//!
//! The caller holds the repository's numbering lock (`lock_file`), so
//! reading the counter, writing the commits and saving the counter happen
//! together.
//!
//! The server numbers every repository, unless `ISSUEZ_HOST_NUMBERS=off`
//! (`enabled`) or its hostname can't name it (`hostName`). The counter
//! stays, so turned on again, numbering goes on from where it stopped.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const object = issuez.backend.object;
const Oid = object.Oid;
const IssueRef = issuez.IssueRef;
const host_repository = issuez.format.host_repository;
const HostRepository = host_repository.HostRepository;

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

/// The server's hostname, which names it in every number it gives.
pub const HostName = union(enum) {
    ok: []const u8,
    /// Docker's default, the container's ID: no name, and a new container
    /// gets another. `docker run --hostname` gives the server its name.
    docker_default: []const u8,
    /// Not a DNS name, or unreadable.
    invalid: []const u8,

    /// Why it gives no numbers, for a warning; null when it does.
    pub fn problem(h: HostName) ?[]const u8 {
        return switch (h) {
            .ok => null,
            .docker_default => "the hostname is Docker's default, the container's ID: " ++
                "start the container with --hostname <public name>",
            .invalid => "the hostname is no DNS name: start the container with " ++
                "--hostname <public name>",
        };
    }
};

/// `gethostname`, judged.
pub fn hostName(arena: Allocator) Allocator.Error!HostName {
    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const name = std.posix.gethostname(&buf) catch return .{ .invalid = "" };
    return judge(try arena.dupe(u8, name));
}

fn judge(name: []const u8) HostName {
    if (host_repository.isDockerDefault(name)) return .{ .docker_default = name };
    if (!host_repository.validHostname(name)) return .{ .invalid = name };
    return .{ .ok = name };
}

/// The served repository at `path` (`<data>/repos/<name>.git`), as this
/// server's numbers name it: `issuez:<hostname>/<name>`. Null when the
/// directory isn't a repository name.
pub fn hostRepository(hostname: []const u8, path: []const u8) ?HostRepository {
    const base = std.fs.path.basename(path);
    const name = if (std.mem.endsWith(u8, base, ".git")) base[0 .. base.len - 4] else base;
    const r: HostRepository = .{ .hostname = hostname, .repo = name };
    var buf: [400]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{s}:{s}/{s}", .{
        host_repository.scheme, hostname, name,
    }) catch return null;
    _ = HostRepository.parse(text) catch return null;
    return r;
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
};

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
        /// This server's repository: whose `Provider-ID`s are its numbers.
        host: HostRepository,

        pub fn init(backend: *B, host: HostRepository) Self {
            return .{ .backend = backend, .host = host };
        }

        /// Numbers the issues at `names` (refs under `refs/issues/`; others
        /// are ignored) that have no number from this server and are not
        /// deleted.
        pub fn numberRefs(self: Self, arena: Allocator, names: []const []const u8) Error!Result {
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
                if (self.numbered(issue) or issue.deleted) continue;
                try candidates.append(arena, .{
                    .ref = ref,
                    .created = issue.created,
                    .title = issue.title,
                });
            }
            std.mem.sort(Candidate, candidates.items, {}, Candidate.lessThan);
            if (candidates.items.len == 0) return .{ .given = &.{}, .missed = missed.items };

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

        /// Every issue of the repository: for setup.
        pub fn numberAll(self: Self, arena: Allocator) Error!Result {
            const all = try self.backend.listRefs(arena, issue_prefix);
            var names: std.ArrayList([]const u8) = .empty;
            for (all) |r| try names.append(arena, r.name);
            return self.numberRefs(arena, names.items);
        }

        /// Whether the issue has a number from this server.
        pub fn numbered(self: Self, issue: issuez.model.issue.Issue) bool {
            for (issue.provider_ids) |pid| if (self.host.numberOf(pid) != null) return true;
            return false;
        }

        /// The counter, moved above every number of this server in the
        /// repository.
        fn startNumber(self: Self, arena: Allocator, repo: Repo) Error!u64 {
            const saved = try self.readCounter(arena);
            const highest = try repo.highestNumber(arena, self.host);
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
                const c = try numberCommit(B, self.backend, arena, self.host, ref.tip, n);
                self.backend.updateRefs(&.{.{
                    .name = ref.name,
                    .op = .{ .update = .{ .new = c, .old = ref.tip } },
                }}) catch |e| switch (e) {
                    error.RefConflict => {
                        const tip = (try self.backend.resolveRef(ref.name)) orelse return false;
                        ref = .{ .name = ref.name, .tip = tip };
                        const issue = repo.load(arena, ref) catch return false;
                        if (self.numbered(issue) or issue.deleted) return false;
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
            return !self.numbered(issue) and !issue.deleted;
        }
    };
}

/// The commit that gives `tip`'s issue the number `n` on `host`: the empty
/// tree, `tip` its only parent, by the backend's identity (the server's).
pub fn numberCommit(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    host: HostRepository,
    tip: Oid,
    n: u64,
) (B.Error || Allocator.Error || error{IdentityUnknown})!Oid {
    const who = try backend.identity(arena);
    const c: object.Commit = .{
        .tree = try backend.writeObject(.tree, ""),
        .parents = try arena.dupe(Oid, &.{tip}),
        .author = who.author,
        .committer = who.committer,
        .message = try std.fmt.allocPrint(arena, "{s}\n\nProvider-ID: {s}\n", .{
            try host_repository.numberSubject(arena, host, n),
            try host.providerId(arena, n),
        }),
    };
    return backend.writeObject(.commit, try c.serializeAlloc(arena));
}

/// What the server's numbers are shown with in the repository whose
/// `.gitissuez` (at `HEAD`) is `config`: the label of the `[host]` naming
/// `host`, else its hostname.
pub fn labelOf(config: ?issuez.repo_config.RepoConfig, host: HostRepository) []const u8 {
    const cfg = config orelse return host.hostname;
    for (cfg.hosts) |h| if (h.hostRepository()) |r| if (r.eql(host)) return h.label();
    return host.hostname;
}

/// `fc#12 is issue 3f9a1c2 (Crash on start)`, one line for each.
pub fn report(w: *std.Io.Writer, label: []const u8, given: []const Given) std.Io.Writer.Error!void {
    for (given) |g| {
        const short = g.id[0..@min(7, g.id.len)];
        try w.print("{s}#{d} is issue {s} ({s})\n", .{ label, g.number, short, oneLine(g.title) });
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

const test_host: HostRepository = .{ .hostname = "issues.example.org", .repo = "p" };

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
        return .init(&fx.sim, test_host);
    }

    /// A new issue's ref name, with a Provider-ID if one is given.
    fn issue(fx: *Fx, title: []const u8, provider_id: ?[]const u8) ![]const u8 {
        const arena = fx.arena_state.allocator();
        const created = try fx.repo().create(arena, .{
            .title = title,
            .original = .{ .provider_id = provider_id },
        }, .{});
        return std.fmt.allocPrint(arena, "{s}{s}", .{ issue_prefix, created.id });
    }

    /// The issue's number on the test host.
    fn numberOf(fx: *Fx, name: []const u8) !?u64 {
        const arena = fx.arena_state.allocator();
        const tip = (try fx.sim.resolveRef(name)).?;
        const i = try fx.repo().load(arena, .{ .name = name, .tip = tip });
        for (i.provider_ids) |pid| if (test_host.numberOf(pid)) |n| return n;
        return null;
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

    const r = try fx.numberer().numberRefs(arena, &.{ second, first, "refs/meta/other" });
    try testing.expectEqual(2, r.given.len);
    try testing.expectEqual(0, r.missed.len);
    try testing.expectEqual(1, (try fx.numberOf(first)).?);
    try testing.expectEqual(2, (try fx.numberOf(second)).?);
    try testing.expectEqual(3, (try fx.numberer().readCounter(arena)).?);

    // The commit: the server's message on the old tip.
    const tip = (try fx.sim.resolveRef(first)).?;
    const obj = (try fx.sim.readObject(arena, tip)).?;
    const c = try object.Commit.parse(arena, .sha1, obj.data);
    try testing.expectEqualStrings(
        "Number the issue #1 on issues.example.org\n\n" ++
            "Provider-ID: issuez:issues.example.org/p#1\n",
        c.message,
    );
    try testing.expectEqual(1, c.parents.len);

    // Numbered issues are left alone.
    const again = try fx.numberer().numberRefs(arena, &.{ first, second });
    try testing.expectEqual(0, again.given.len);

    var out: std.Io.Writer.Allocating = .init(arena);
    try report(&out.writer, "fc", r.given);
    const want = try std.fmt.allocPrint(arena, "fc#1 is issue {s} (First)\n" ++
        "fc#2 is issue {s} (Second)\n", .{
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
    _ = try fx.numberer().numberAll(arena);
    try testing.expectEqual(1, (try fx.numberOf(a)).?);

    // The issue goes (a purge removes its ref): #1 stays used.
    const gone = (try fx.sim.resolveRef(a)).?;
    try fx.sim.updateRefs(&.{.{ .name = a, .op = .{ .delete = gone } }});
    const b = try fx.issue("B", null);
    _ = try fx.numberer().numberAll(arena);
    try testing.expectEqual(2, (try fx.numberOf(b)).?);
}

test "the counter starts above this server's numbers; other sources count for nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    // A forge's #40, another server's #30, and X-Number: none is this
    // server's, so each still gets one.
    const forge = try fx.issue("Forge's", "github:acme/app#40");
    const other = try fx.issue("Other server's", "issuez:other.example/p#30");
    const legacy = try fx.issue("Legacy", null);
    _ = try issuez.engine.legacyNumberForTests(fx.repo(), arena, legacy[issue_prefix.len..], 50);
    const mine = try fx.issue("Imported", "issuez:issues.example.org/p#7");
    _ = try fx.numberer().numberAll(arena);
    try testing.expectEqual(7, (try fx.numberOf(mine)).?);
    const given = [_]?u64{
        try fx.numberOf(forge), try fx.numberOf(other), try fx.numberOf(legacy),
    };
    for (given) |n| try testing.expect(n.? >= 8 and n.? <= 10);
    try testing.expectEqual(11, (try fx.numberer().readCounter(arena)).?);
}

test "a counter that a crash left twice reads as the higher; a counter from before goes on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    try fx.sim.configAdd(counter_key, "4");
    try fx.sim.configAdd(counter_key, "5");
    try testing.expectEqual(5, (try fx.numberer().readCounter(arena)).?);
    const a = try fx.issue("A", null);
    _ = try fx.numberer().numberAll(arena);
    try testing.expectEqual(5, (try fx.numberOf(a)).?);
    const values = try fx.sim.configGetAll(arena, counter_key);
    try testing.expectEqual(1, values.len);
    try testing.expectEqualStrings("6", values[0]);

    try fx.sim.configAdd(counter_key, "x");
    try testing.expectError(error.CounterInvalid, fx.numberer().readCounter(arena));
}

test "deleted issues get no number" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    const a = try fx.issue("A", null);
    _ = try fx.repo().setDeleted(arena, a, .{ .deleted = true }, .{});
    const r = try fx.numberer().numberAll(arena);
    try testing.expectEqual(0, r.given.len);
    try testing.expectEqual(null, try fx.numberOf(a));
    try testing.expectEqual(null, try fx.numberer().readCounter(arena));
}

test "hostName and hostRepository: Docker's default and bad names give none" {
    try testing.expectEqualStrings("issues.example.org", judge("issues.example.org").ok);
    try testing.expect(judge("3f9a1c2b4d5e") == .docker_default);
    try testing.expect(judge("my_box") == .invalid);
    try testing.expect(judge("3f9a1c2b4d5e").problem() != null);
    const r = hostRepository("issues.example.org", "/data/repos/p.git").?;
    try testing.expectEqualStrings("p", r.repo);
    try testing.expectEqual(null, hostRepository("issues.example.org", "/data/repos/P.git"));
}

test labelOf {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const cfg = try issuez.repo_config.parse(arena_state.allocator(),
        \\[host "flow"]
        \\    url = issuez:Issues.example.org/p
        \\    alias = fc
    );
    try testing.expectEqualStrings("fc", labelOf(cfg, test_host));
    try testing.expectEqualStrings("issues.example.org", labelOf(null, test_host));
    const other: HostRepository = .{ .hostname = "issues.example.org", .repo = "q" };
    try testing.expectEqualStrings("issues.example.org", labelOf(cfg, other));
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
