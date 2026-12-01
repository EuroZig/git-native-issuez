//! `git issue export [<provider>]`: this repository's issues to GitHub,
//! Gitea or Forgejo, over HTTP or their CLIs (forge.zig). Upstream's command,
//! with its provider strings, `--dry-run` and `--cross-platform` and its
//! output; it is the push half of a mirror (docs/mirror.md), so running
//! it again sends only what changed.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("../context.zig");
const common = @import("../common.zig");
const json = @import("../json.zig");
const cmd_import = @import("import.zig");
const forge_mod = @import("../forge.zig");

const imp = issuez.import;
const contract = imp.contract;
const exporter = issuez.mirror.exporter;

pub const help =
    \\usage: git issue export [<provider>] [options]
    \\
    \\Export issues and their comments to GitHub, Gitea or Forgejo. Issues
    \\that aren't there are created; for those that are, what changed here
    \\since is sent: title, description, state, labels, assignees,
    \\milestone, new, edited and deleted comments. Running it again sends
    \\only what is new. Issues deleted here are deleted there (on GitHub,
    \\closed with a note).
    \\
    \\Providers:
    \\   github:<owner>/<repo>     GitHub
    \\   forgejo:<owner>/<repo>    Forgejo (default codeberg.org)
    \\   gitea:<owner>/<repo>      Gitea (default gitea.com)
    \\   Without one, the provider of the remote's URL.
    \\
    \\Options:
    \\   --cross-platform    Also issues imported from another provider
    \\                       (as upstream, those are skipped without it)
    \\   --dry-run           Show what would be exported, export nothing
    \\   --max-writes <n>    At most n writes to the forge (default 500);
    \\                       the next run goes on
    \\   --remote <name>     The remote whose URL names the provider
    \\   --url <url>         Gitea/Forgejo: the instance (https://git.example.com)
    \\   --token <token>     A token for the forge (see `git issue auth`)
    \\   --transport <t>     auto, http or cli (default: issue.transport, else auto)
    \\   --json              The result as JSON (docs/json.md)
    \\   -h, --help          Show this help
    \\
    \\Sign in with `git issue auth login`, or set GH_TOKEN or GITEA_TOKEN;
    \\without a token, gh or gt is used when installed (docs/auth.md).
    \\The forge sees the issues written by that account, each with who
    \\wrote it here or where it came from.
    \\
;

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var provider: ?[]const u8 = null;
    var remote_name: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var transport: ?[]const u8 = null;
    var max_text: ?[]const u8 = null;
    var dry_run = false;
    var cross_platform = false;
    var as_json = false;
    if (common.parseArgs(ctx, argv, .{
        .command = "export",
        .help = help,
        .positionals = .{ .only = .{ &provider, "only one provider is allowed" } },
        .flags = &.{
            .{ "--remote", .{ .text = &remote_name } },
            .{ "--url", .{ .text = &url } },
            .{ "--token", .{ .text = &token } },
            .{ "--transport", .{ .text = &transport } },
            .{ "--max-writes", .{ .text = &max_text } },
            .{ "--dry-run", .{ .on = &dry_run } },
            .{ "--cross-platform", .{ .on = &cross_platform } },
            .{ "--json", .{ .on = &as_json } },
        },
    })) |exit| return exit;
    const max_writes: u32 = if (max_text) |m| std.fmt.parseInt(u32, m, 10) catch
        return common.fail(ctx.err, "error: --max-writes takes a number\n") else 500;

    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const t = cmd_import.target(B, ctx, "export", provider, remote_name, url, token) orelse
        return common.exit_error;
    const r = t.repository;

    var lock = Lock.take(B, ctx) orelse return common.exit_tempfail;
    defer lock.release(ctx);

    var conn = forge_mod.open(B, ctx, r, .{
        .token = t.token,
        .transport = transport,
    }) orelse return common.exit_error;
    defer conn.deinit();
    var cache: UserCache = .{};
    cache.load(B, ctx, repo, r.forge);
    const options: exporter.Options = .{
        .cross_platform = cross_platform,
        .dry_run = dry_run,
        .max_writes = max_writes,
        .logins = .{ .context = &cache, .call = UserCache.loginOf },
    };
    const name = stateName(ctx.arena, r) catch return common.oom(ctx.err);
    return runWith(B, ctx, repo, &conn.forge, name, options, as_json);
}

/// The state ref of an export without a configured mirror:
/// `refs/issuez-mirror/<forge>-<host>-<owner>-<name>`.
pub fn stateName(arena: std.mem.Allocator, r: contract.Repository) ![]const u8 {
    const raw = try std.fmt.allocPrint(arena, "{s}-{s}-{s}-{s}", .{
        r.forge.prefix(), r.host, r.owner, r.name,
    });
    const out = try arena.dupe(u8, raw);
    for (out) |*c| switch (c.*) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => c.* = '_',
    };
    return out;
}

fn runWith(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    forge: anytype,
    name: []const u8,
    options: exporter.Options,
    as_json: bool,
) u8 {
    const F = @TypeOf(forge.*);
    const r = forge.repository();
    if (!as_json) {
        ctx.err.print("Exporting to {f}...\n", .{r}) catch {};
        ctx.err.flush() catch {};
    }
    var e = issuez.mirror.Exporter(B, F).init(repo, forge, name);
    const result = e.run(ctx.arena, options) catch |err| {
        if (err == error.OutOfMemory) return common.oom(ctx.err);
        const problem = forge.problem();
        if (problem.len > 0)
            ctx.err.print("error: {s}\n", .{problem}) catch {}
        else
            common.reportRepoError(B, ctx, err);
        return common.exit_error;
    };
    if (as_json) {
        var s = json.begin(ctx.out);
        resultJson(&s, result, options.dry_run) catch |err| return json.failed(ctx.err, err);
        json.end(&s) catch |err| return json.failed(ctx.err, err);
    } else printResult(ctx, result, options.dry_run);
    if (result.stopped) |err| return if (err == error.RateLimited or err == error.WriteBudget)
        common.exit_tempfail
    else
        common.exit_error;
    return if (result.failures.len > 0) common.exit_error else common.exit_ok;
}

pub fn printResult(ctx: anytype, result: exporter.Result, dry_run: bool) void {
    const w = ctx.out;
    const forge = result.repository.forge.displayName();
    // What was done, or with --dry-run what would be.
    const verb: struct { []const u8, []const u8, []const u8, []const u8 } = if (dry_run)
        .{
            "[dry-run] Would export", "[dry-run] Would sync",
            "[dry-run] Would close",  "[dry-run] Would delete",
        }
    else
        .{ "Exported", "Synced", "Closed", "Deleted" };
    var synced: usize = 0;
    for (result.done) |d| {
        const short = issuez.shortId(d.id);
        switch (d.action) {
            .created => if (d.number) |n|
                w.print("{s} {s} as #{d}: {s}\n", .{ verb[0], short, n, d.title }) catch {}
            else
                w.print("{s} {s}: {s}\n", .{ verb[0], short, d.title }) catch {},
            .updated => {
                synced += 1;
                w.print("{s} {s} with #{d}", .{ verb[1], short, d.number orelse 0 }) catch {};
                var sep: []const u8 = " (";
                for (d.fields) |f| {
                    w.print("{s}{s}", .{ sep, f }) catch {};
                    sep = ", ";
                }
                if (d.comments_posted > 0) {
                    w.print("{s}{d} new comment(s) exported", .{ sep, d.comments_posted }) catch {};
                    sep = ", ";
                }
                if (d.comments_edited > 0) {
                    w.print("{s}{d} comment(s) edited", .{ sep, d.comments_edited }) catch {};
                    sep = ", ";
                }
                if (d.comments_deleted > 0) {
                    w.print("{s}{d} comment(s) deleted", .{ sep, d.comments_deleted }) catch {};
                    sep = ", ";
                }
                if (sep.len == 2) w.writeAll(")") catch {};
                w.writeAll("\n") catch {};
            },
            .deleted => if (d.fields.len > 0)
                w.print("{s} #{d} on {s} with a note ({s} is deleted here; " ++
                    "its API can't delete issues)\n", .{
                    verb[2], d.number orelse 0, forge, short,
                }) catch {}
            else
                w.print("{s} #{d} on {s} ({s} is deleted here)\n", .{
                    verb[3], d.number orelse 0, forge, short,
                }) catch {},
            .skipped => w.print("Skipped {s} (imported from another provider; " ++
                "--cross-platform exports it)\n", .{short}) catch {},
            .unchanged => {},
        }
        if (d.repaired > 0) w.print(
            "note: {s}: {d} found on {s} from a run that stopped, recorded now\n",
            .{ short, d.repaired, forge },
        ) catch {};
        if (d.action == .created or d.action == .updated) for (d.unassigned) |a| w.print(
            "note: {s}: {s} has no login on {s} that may be assigned; not assigned there\n",
            .{ short, a, forge },
        ) catch {};
    }
    w.print("Exported {d} issues ({d} skipped, {d} synced, {d} unchanged)\n", .{
        result.count(.created), result.count(.skipped), synced, result.count(.unchanged),
    }) catch {};
    if (result.state_rebuilt)
        w.writeAll("note: the export's saved state was unreadable and was rebuilt\n") catch {};
    for (result.failures) |f| {
        if (result.stopped != null and f.err == result.stopped.?) continue;
        ctx.err.print("error: {s}: ", .{issuez.shortId(f.id)}) catch {};
        if (f.problem.len > 0)
            ctx.err.print("{s}\n", .{f.problem}) catch {}
        else
            common.reportEngineError(ctx.err, f.err);
    }
    if (result.stopped) |e| {
        switch (e) {
            error.WriteBudget => ctx.err.print(
                "Stopped after {d} writes (--max-writes); run it again to go on.\n",
                .{result.writes},
            ) catch {},
            error.Canceled => ctx.err.writeAll("error: canceled\n") catch {},
            else => ctx.err.print("error: {s}\nRun it again to go on.\n", .{
                if (result.problem.len > 0) result.problem else @errorName(e),
            }) catch {},
        }
    }
}

fn resultJson(s: *json.Stringify, result: exporter.Result, dry_run: bool) json.Error!void {
    try s.beginObject();
    try s.objectField("repository");
    try s.print("\"{f}\"", .{result.repository});
    try s.objectField("host");
    try s.write(result.repository.host);
    try s.objectField("dry_run");
    try s.write(dry_run);
    try s.objectField("writes");
    try s.write(result.writes);
    try s.objectField("done");
    try s.beginArray();
    for (result.done) |d| {
        try s.beginObject();
        try s.objectField("id");
        try s.write(d.id);
        try s.objectField("title");
        try s.write(d.title);
        try s.objectField("number");
        try s.write(d.number);
        try s.objectField("action");
        try s.write(@tagName(d.action));
        try s.objectField("fields");
        try s.write(d.fields);
        try s.objectField("comments_posted");
        try s.write(d.comments_posted);
        try s.objectField("comments_edited");
        try s.write(d.comments_edited);
        try s.objectField("comments_deleted");
        try s.write(d.comments_deleted);
        try s.objectField("repaired");
        try s.write(d.repaired);
        try s.objectField("unassigned");
        try s.write(d.unassigned);
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("failures");
    try s.beginArray();
    for (result.failures) |f| {
        try s.beginObject();
        try s.objectField("id");
        try s.write(f.id);
        try s.objectField("number");
        try s.write(f.number);
        try s.objectField("error");
        try s.write(@errorName(f.err));
        try s.objectField("problem");
        try s.write(f.problem);
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("stopped");
    try s.write(if (result.stopped) |e| @errorName(e) else null);
    try s.objectField("problem");
    try s.write(if (result.problem.len > 0) result.problem else null);
    try s.objectField("not_reached");
    try s.write(result.not_reached);
    try s.endObject();
}

/// Upstream's `.git/issue-user-cache.<platform>`: email,login,id,time.
/// What import wrote, for logins of assignees.
pub const UserCache = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn load(
        c: *UserCache,
        comptime B: type,
        ctx: *context.Context(B),
        repo: issuez.engine.Repo(B),
        forge: contract.Forge,
    ) void {
        if (B != issuez.GitProcess) return;
        const dir = repo.backend.common_dir orelse return;
        const file = std.fmt.allocPrint(ctx.arena, "issue-user-cache.{s}", .{forge.prefix()}) catch
            return;
        const path = std.fs.path.join(ctx.arena, &.{ dir, file }) catch return;
        const cwd = std.Io.Dir.cwd();
        const data = cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch return;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var parts = std.mem.splitScalar(u8, line, ',');
            const email = parts.next() orelse continue;
            const login = parts.next() orelse continue;
            if (email.len == 0 or login.len == 0) continue;
            c.map.put(ctx.arena, email, login) catch return;
        }
    }

    pub fn loginOf(context_ptr: ?*anyopaque, email: []const u8) ?[]const u8 {
        const c: *UserCache = @ptrCast(@alignCast(context_ptr.?));
        return c.map.get(email);
    }
};

/// One export or mirror run at a time in a repository:
/// `$GIT_DIR/issuez/mirror.lock`, with its start time. A lock
/// older than six hours is taken over.
pub const Lock = struct {
    path: ?[]const u8 = null,

    const stale_s = 6 * 3600;

    pub fn take(comptime B: type, ctx: *context.Context(B)) ?Lock {
        if (B != issuez.GitProcess) return .{};
        const backend = ctx.backend catch return .{};
        const dir = backend.common_dir orelse return .{};
        const lock_dir = std.fs.path.join(ctx.arena, &.{ dir, "issuez" }) catch return .{};
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(ctx.io, lock_dir) catch {};
        const path = std.fs.path.join(ctx.arena, &.{ lock_dir, "mirror.lock" }) catch return .{};
        const now = nowS(ctx.io);
        var attempt: u2 = 0;
        while (attempt < 2) : (attempt += 1) {
            const file = cwd.createFile(ctx.io, path, .{ .exclusive = true }) catch |e| switch (e) {
                error.PathAlreadyExists => {
                    const text = cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(256)) catch "";
                    const since = parseSince(text);
                    if (since != null and now - since.? < stale_s) {
                        ctx.err.print(
                            "error: another export or mirror runs in this repository " ++
                                "(since {d}s; {s})\n",
                            .{ now - since.?, path },
                        ) catch {};
                        return null;
                    }
                    ctx.err.print("warning: taking over a stale lock ({s})\n", .{path}) catch {};
                    cwd.deleteFile(ctx.io, path) catch {};
                    continue;
                },
                else => return .{},
            };
            defer file.close(ctx.io);
            var buf: [128]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "since {d}\n", .{now}) catch "";
            var wbuf: [128]u8 = undefined;
            var w = file.writer(ctx.io, &wbuf);
            w.interface.writeAll(line) catch {};
            w.interface.flush() catch {};
            return .{ .path = path };
        }
        return .{};
    }

    pub fn release(l: *Lock, ctx: anytype) void {
        const path = l.path orelse return;
        std.Io.Dir.cwd().deleteFile(ctx.io, path) catch {};
    }

    fn parseSince(text: []const u8) ?i64 {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "since ")) {
            return std.fmt.parseInt(i64, line["since ".len..], 10) catch null;
        };
        return null;
    }

    fn nowS(io: std.Io) i64 {
        return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    }
};

test stateName {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const r = try contract.Repository.parse("forgejo:acme/app.js");
    try std.testing.expectEqualStrings(
        "forgejo-codeberg_org-acme-app_js",
        try stateName(arena_state.allocator(), r),
    );
}
