//! `git issue import [<provider>]`: issues from GitHub, Gitea or Forgejo,
//! over HTTP or their CLIs (`gh`, `gt`; forge.zig). Upstream's command,
//! with the same provider strings, options and output, and the deviations
//! of docs/import.md.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("../context.zig");
const common = @import("../common.zig");
const json = @import("../json.zig");
const forge_mod = @import("../forge.zig");

const imp = issuez.import;
const contract = imp.contract;
const importer = imp.importer;

pub const help =
    \\usage: git issue import [<provider>] [options]
    \\
    \\Import issues and their comments from GitHub, Gitea or Forgejo.
    \\Running it again adds what is new: comments, and a close or reopen
    \\when the issue's state here was last set by an import.
    \\
    \\Providers:
    \\   github:<owner>/<repo>     GitHub
    \\   forgejo:<owner>/<repo>    Forgejo (default codeberg.org)
    \\   gitea:<owner>/<repo>      Gitea (default gitea.com)
    \\   Without one, the provider of the remote's URL.
    \\
    \\Options:
    \\   --state <state>   Which issues: open, closed or all (default: open)
    \\   --dry-run         Show what would be imported, import nothing
    \\   --remote <name>   The remote whose URL names the provider
    \\                     (default: the one sync uses)
    \\   --url <url>       Gitea/Forgejo: the instance (https://git.example.com)
    \\   --token <token>   A token for the forge (see `git issue auth`)
    \\   --transport <t>   auto, http or cli (default: issue.transport, else auto)
    \\   --no-numbers      Don't give imported issues their remote number
    \\   --json            The plan or the result as JSON (docs/json.md)
    \\   -h, --help        Show this help
    \\
    \\Sign in with `git issue auth login`, or set GH_TOKEN, FORGEJO_TOKEN or GITEA_TOKEN;
    \\without a token, gh or gt is used when installed (docs/auth.md).
    \\
;

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var provider: ?[]const u8 = null;
    var state_text: ?[]const u8 = null;
    var remote_name: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var transport: ?[]const u8 = null;
    var dry_run = false;
    var no_numbers = false;
    var as_json = false;
    if (common.parseArgs(ctx, argv, .{
        .command = "import",
        .help = help,
        .positionals = .{ .only = .{ &provider, "only one provider is allowed" } },
        .flags = &.{
            .{ "--state", .{ .text = &state_text } },
            .{ "--remote", .{ .text = &remote_name } },
            .{ "--url", .{ .text = &url } },
            .{ "--token", .{ .text = &token } },
            .{ "--transport", .{ .text = &transport } },
            .{ "--dry-run", .{ .on = &dry_run } },
            .{ "--no-numbers", .{ .on = &no_numbers } },
            .{ "--json", .{ .on = &as_json } },
        },
    })) |exit| return exit;
    const state = contract.StateFilter.parse(state_text orelse "open") orelse
        return common.fail(ctx.err, "error: --state must be open, closed, or all\n");

    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;

    const t = target(B, ctx, "import", provider, remote_name, url, token) orelse
        return common.exit_error;
    var conn = forge_mod.open(B, ctx, t.repository, .{
        .token = t.token,
        .transport = transport,
    }) orelse return common.exit_error;
    defer conn.deinit();
    return runWith(B, ctx, repo, conn.forge, .{
        .state = state,
        .dry_run = dry_run,
        .numbers = !no_numbers,
        .json = as_json,
    });
}

pub const Target = struct { repository: contract.Repository, token: ?[]const u8 };

fn failed(ctx: anytype, msg: []const u8) ?Target {
    _ = common.fail(ctx.err, msg);
    return null;
}

/// The forge repository a command names, or its remote's URL names, with
/// `--token`; errors are printed, null returned. `command` is `import`
/// or `export`, for the pointer to upstream.
pub fn target(
    comptime B: type,
    ctx: *context.Context(B),
    comptime command: []const u8,
    provider: ?[]const u8,
    remote_name: ?[]const u8,
    url: ?[]const u8,
    token_in: ?[]const u8,
) ?Target {
    const arena = ctx.arena;
    const backend = ctx.backend catch return null;
    const token = token_in;
    var r: contract.Repository = undefined;
    if (provider) |p| {
        const upstream_only = [_][]const u8{ "gitlab:", "azuredevops:" };
        for (upstream_only) |upstream| if (std.mem.startsWith(u8, p, upstream)) {
            ctx.err.print(
                "git-issue: {s} with {s} is upstream's: run git-native-issue's\n" ++
                    "git-issue-{s} {s} in this repository, see\n" ++
                    "https://github.com/remenoscodes/git-native-issue#platform-bridges\n",
                .{ command, upstream[0 .. upstream.len - 1], command, p },
            ) catch {};
            return null;
        };
        r = contract.Repository.parse(p) catch {
            ctx.err.print(
                "error: unsupported or invalid provider '{s}'\n" ++
                    "       supported: github:<owner>/<repo>, forgejo:<owner>/<repo>, " ++
                    "gitea:<owner>/<repo>\n",
                .{p},
            ) catch {};
            return null;
        };
    } else {
        const name = remote_name orelse (issuez.sync.defaultRemote(B, arena, backend) catch |e|
            {
                common.reportRepoError(B, ctx, e);
                return null;
            }) orelse return failed(
            ctx,
            "error: no remote to take the provider from; name one, " ++
                "like github:<owner>/<repo>\n",
        );
        const key = std.fmt.allocPrint(arena, "remote.{s}.url", .{name}) catch
            {
                _ = common.oom(ctx.err);
                return null;
            };
        const remote_url = (backend.configGet(arena, key) catch |e|
            {
                common.reportRepoError(B, ctx, e);
                return null;
            }) orelse {
            ctx.err.print("error: remote '{s}' does not exist\n", .{name}) catch {};
            return null;
        };
        const parsed = (imp.cli.parseRemoteUrl(arena, remote_url) catch
            {
                _ = common.oom(ctx.err);
                return null;
            }) orelse {
            ctx.err.print(
                "error: {s}'s URL ({s}) names no GitHub, Gitea or Forgejo repository; " ++
                    "name the provider, like github:<owner>/<repo>\n",
                .{ name, remote_url },
            ) catch {};
            return null;
        };
        const forge = parsed.forge orelse probe(ctx, parsed.host, token) orelse {
            ctx.err.print(
                "error: can't tell which forge {s} is; name it, like " ++
                    "forgejo:{s}/{s} --url https://{s}\n",
                .{ parsed.host, parsed.owner, parsed.name, parsed.host },
            ) catch {};
            return null;
        };
        r = parsed.repository(forge);
    }
    if (url) |u| {
        if (r.forge == .github)
            return failed(ctx, "error: --url is for Gitea and Forgejo\n");
        r.host = hostOf(u) orelse {
            ctx.err.print("error: --url: not an instance URL: {s}\n", .{u}) catch {};
            return null;
        };
    }
    // Upstream's commands: upstream's IDs, also for another instance.
    r.upstream_ids = true;
    return .{ .repository = r, .token = token };
}

const RunOptions = struct {
    state: contract.StateFilter,
    dry_run: bool,
    numbers: bool,
    json: bool,
};

fn runWith(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    source_in: anytype,
    o: RunOptions,
) u8 {
    const arena = ctx.arena;
    var source = source_in;
    const S = @TypeOf(source);
    const r = source.repository();
    if (!o.json) {
        ctx.err.print("Fetching issues from {f}...\n", .{r}) catch {};
        ctx.err.flush() catch {};
    }
    source.check(arena) catch |e| return sourceFailed(ctx, e, source.problem());
    var im = imp.Importer(B, S).init(repo, &source);
    const options: importer.Options = .{ .state = o.state, .numbers = o.numbers };
    const p = im.plan(arena, options) catch |e| {
        if (isSourceError(e)) return sourceFailed(ctx, e, source.problem());
        return common.repoFailed(B, ctx, e);
    };
    if (o.dry_run) {
        if (o.json) return writePlanJson(ctx, p);
        printPlan(ctx, p);
        return common.exit_ok;
    }
    const result = im.apply(arena, p, null, options) catch return common.oom(ctx.err);
    writeUserCache(B, ctx, repo, r.forge, result.users);
    if (o.json) {
        const code = writeResultJson(ctx, p, result);
        return if (code != common.exit_ok) code else exitOf(result);
    }
    printResult(ctx, p, result);
    return exitOf(result);
}

fn exitOf(result: importer.Result) u8 {
    return if (result.failures.len > 0 or result.stopped != null)
        common.exit_error
    else
        common.exit_ok;
}

fn isSourceError(e: anyerror) bool {
    inline for (@typeInfo(contract.SourceError).error_set.error_names.?) |name| {
        if (e == @field(anyerror, name) and e != error.OutOfMemory) return true;
    }
    return false;
}

fn sourceFailed(ctx: anytype, e: anyerror, problem: []const u8) u8 {
    if (e == error.OutOfMemory) return common.oom(ctx.err);
    if (problem.len > 0)
        ctx.err.print("error: {s}\n", .{problem}) catch {}
    else
        ctx.err.print("error: {t}\n", .{e}) catch {};
    return common.exit_error;
}

fn printPlan(ctx: anytype, p: importer.Plan) void {
    const w = ctx.out;
    var to_create: usize = 0;
    var to_update: usize = 0;
    for (p.items) |it| switch (it.action) {
        .create => {
            to_create += 1;
            w.print("[dry-run] Would import #{d}: {s}\n", .{
                it.remote.number, it.remote.title,
            }) catch {};
        },
        .update => {
            to_update += 1;
            const l = it.local.?;
            w.print("[dry-run] Would update {s} from #{d}:", .{
                issuez.shortId(l.id), it.remote.number,
            }) catch {};
            printChanges(w, it.new_comments orelse 0, it.state, it.number);
            w.writeAll("\n") catch {};
        },
        .unchanged => {},
    };
    w.print("Would import {d} issues, update {d} issues ({d} skipped)\n", .{
        to_create, to_update, p.items.len - to_create - to_update,
    }) catch {};
    printPlanNotes(ctx, p);
}

fn printChanges(w: *std.Io.Writer, comments: u32, state: ?contract.State, number: ?u64) void {
    var sep: []const u8 = " ";
    if (comments > 0) {
        w.print("{s}{d} new comment(s)", .{ sep, comments }) catch {};
        sep = ", ";
    }
    if (state) |s| {
        w.print("{s}{s}", .{ sep, if (s == .closed) "closed" else "reopened" }) catch {};
        sep = ", ";
    }
    if (number) |n| w.print("{s}number #{d}", .{ sep, n }) catch {};
}

fn printPlanNotes(ctx: anytype, p: importer.Plan) void {
    const w = ctx.out;
    if (p.pull_requests > 0)
        w.print("Pull requests skipped: {d}\n", .{p.pull_requests}) catch {};
    for (p.items) |it| {
        if (it.number_taken) w.print(
            "note: #{d} gets no number here: another issue has #{d}\n",
            .{ it.remote.number, it.remote.number },
        ) catch {};
        if (it.state_diverged) w.print(
            "note: #{d} is {t} on {s} but {s} here, changed here: left as it is\n",
            .{
                it.remote.number,                 it.remote.state,
                p.repository.forge.displayName(), it.local.?.state.text(),
            },
        ) catch {};
    }
}

fn printResult(ctx: anytype, p: importer.Plan, result: importer.Result) void {
    const w = ctx.out;
    const forge = p.repository.forge.displayName();
    for (result.done) |d| {
        const short = issuez.shortId(d.id);
        switch (d.action) {
            .create => {
                w.print("Imported #{d} as {s}: {s}\n", .{ d.number, short, d.title }) catch {};
            },
            .update => {
                if (d.comments > 0 and d.state == null and d.number_given == null) {
                    w.print("Updated {s} with {d} new comment(s) from #{d}\n", .{
                        short, d.comments, d.number,
                    }) catch {};
                } else {
                    w.print("Updated {s} from #{d}:", .{ short, d.number }) catch {};
                    printChanges(w, d.comments, d.state, d.number_given);
                    if (d.state != null) w.print(" (on {s})", .{forge}) catch {};
                    w.writeAll("\n") catch {};
                }
            },
            .unchanged => {},
        }
        for (d.labels_dropped) |l|
            w.print("note: #{d}: label \"{s}\" not imported (commas aren't allowed)\n", .{
                d.number, l,
            }) catch {};
        if (d.comments_skipped > 0)
            w.print("note: #{d}: {d} empty or too long comment(s) not imported\n", .{
                d.number, d.comments_skipped,
            }) catch {};
    }
    const created = result.count(.create);
    const updated = result.count(.update);
    const skipped = p.count(.unchanged);
    if (updated > 0)
        w.print("Imported {d} issues, updated {d} issues ({d} skipped)\n", .{
            created, updated, skipped,
        }) catch {}
    else
        w.print("Imported {d} issues ({d} skipped)\n", .{ created, skipped }) catch {};
    printPlanNotes(ctx, p);
    for (result.failures) |f| {
        if (result.stopped != null and f.err == result.stopped.?) continue;
        ctx.err.print("error: #{d}: ", .{f.number}) catch {};
        common.reportEngineError(ctx.err, f.err);
    }
    if (result.stopped) |e| {
        if (e == error.Canceled)
            ctx.err.writeAll("error: canceled\n") catch {}
        else
            ctx.err.print("error: {s}\n", .{
                if (result.problem.len > 0) result.problem else @errorName(e),
            }) catch {};
        ctx.err.print("{d} issue(s) not imported yet; run it again to go on.\n", .{
            result.not_reached + 1,
        }) catch {};
    }
}

fn writePlanJson(ctx: anytype, p: importer.Plan) u8 {
    var s = json.begin(ctx.out);
    planJson(&s, p) catch |e| return json.failed(ctx.err, e);
    json.end(&s) catch |e| return json.failed(ctx.err, e);
    return common.exit_ok;
}

fn planJson(s: *json.Stringify, p: importer.Plan) json.Error!void {
    try s.beginObject();
    try s.objectField("repository");
    try s.print("\"{f}\"", .{p.repository});
    try s.objectField("host");
    try s.write(p.repository.host);
    try s.objectField("dry_run");
    try s.write(true);
    try s.objectField("pull_requests");
    try s.write(p.pull_requests);
    try s.objectField("items");
    try s.beginArray();
    for (p.items) |it| {
        try s.beginObject();
        try s.objectField("number");
        try s.write(it.remote.number);
        try s.objectField("title");
        try s.write(it.remote.title);
        try s.objectField("action");
        try s.write(@tagName(it.action));
        try s.objectField("id");
        try s.write(if (it.local) |l| l.id else null);
        try s.objectField("new_comments");
        try s.write(it.new_comments);
        try s.objectField("state");
        try s.write(if (it.state) |x| @tagName(x) else null);
        try s.objectField("state_diverged");
        try s.write(it.state_diverged);
        try s.objectField("x_number");
        try s.write(it.number);
        try s.objectField("number_taken");
        try s.write(it.number_taken);
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
}

fn writeResultJson(ctx: anytype, p: importer.Plan, result: importer.Result) u8 {
    var s = json.begin(ctx.out);
    resultJson(&s, p, result) catch |e| return json.failed(ctx.err, e);
    json.end(&s) catch |e| return json.failed(ctx.err, e);
    return common.exit_ok;
}

fn resultJson(s: *json.Stringify, p: importer.Plan, result: importer.Result) json.Error!void {
    try s.beginObject();
    try s.objectField("repository");
    try s.print("\"{f}\"", .{p.repository});
    try s.objectField("host");
    try s.write(p.repository.host);
    try s.objectField("dry_run");
    try s.write(false);
    try s.objectField("pull_requests");
    try s.write(p.pull_requests);
    try s.objectField("unchanged");
    try s.write(p.count(.unchanged));
    try s.objectField("done");
    try s.beginArray();
    for (result.done) |d| {
        try s.beginObject();
        try s.objectField("number");
        try s.write(d.number);
        try s.objectField("id");
        try s.write(d.id);
        try s.objectField("title");
        try s.write(d.title);
        try s.objectField("action");
        try s.write(@tagName(d.action));
        try s.objectField("comments");
        try s.write(d.comments);
        try s.objectField("comments_skipped");
        try s.write(d.comments_skipped);
        try s.objectField("state");
        try s.write(if (d.state) |x| @tagName(x) else null);
        try s.objectField("x_number");
        try s.write(d.number_given);
        try s.objectField("number_taken");
        try s.write(d.number_taken);
        try s.objectField("labels_dropped");
        try s.write(d.labels_dropped);
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("failures");
    try s.beginArray();
    for (result.failures) |f| {
        try s.beginObject();
        try s.objectField("number");
        try s.write(f.number);
        try s.objectField("id");
        try s.write(f.id);
        try s.objectField("error");
        try s.write(@errorName(f.err));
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

/// Forgejo or Gitea, for a host the URL alone doesn't tell: its
/// `/api/v1/version`, which answers without a token.
fn probe(ctx: anytype, host: []const u8, token: ?[]const u8) ?contract.Forge {
    var t = imp.Http.init(ctx.io, ctx.gpa, ctx.environ_map, .{
        .forge = .gitea,
        .host = host,
        .token = token,
        .api = forge_mod.apiOverride(ctx.environ_map),
        .timeout = .fromSeconds(30),
    }) catch return null;
    defer t.deinit();
    return imp.cli.probeGitea(&t, ctx.arena) catch null;
}

/// `https://git.example.com/` → `git.example.com`; a base path stays.
fn hostOf(url: []const u8) ?[]const u8 {
    var rest = url;
    if (std.mem.find(u8, rest, "://")) |i| {
        const scheme = rest[0..i];
        if (!std.mem.eql(u8, scheme, "https") and !std.mem.eql(u8, scheme, "http")) return null;
        rest = rest[i + 3 ..];
    }
    rest = std.mem.trimEnd(u8, rest, "/");
    if (rest.len == 0 or std.mem.findAny(u8, rest, " \t\r\n@?#") != null) return null;
    return rest;
}

/// `git config issue.gh` / `issue.gt`: another program than the one on PATH.
pub fn toolPath(comptime B: type, ctx: *context.Context(B), forge: contract.Forge) ?[]const u8 {
    const backend = ctx.backend catch return null;
    const key = switch (imp.cli.Tool.of(forge)) {
        .gh => "issue.gh",
        .gt => "issue.gt",
    };
    return backend.configGet(ctx.arena, key) catch null;
}

/// Upstream's `.git/issue-user-cache.<platform>`: `email,login,id,time`
/// lines, newest last, one per email. Its export maps emails back to
/// logins with it.
fn writeUserCache(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    forge: contract.Forge,
    users: []const importer.ResolvedUser,
) void {
    if (B != issuez.GitProcess or users.len == 0) return;
    const dir = repo.backend.common_dir orelse return;
    const arena = ctx.arena;
    const name = std.fmt.allocPrint(arena, "issue-user-cache.{s}", .{forge.prefix()}) catch return;
    const path = std.fs.path.join(arena, &.{ dir, name }) catch return;
    const cwd = std.Io.Dir.cwd();
    const old = cwd.readFileAlloc(ctx.io, path, arena, .limited(16 << 20)) catch "";
    var out: std.Io.Writer.Allocating = .init(arena);
    var lines = std.mem.splitScalar(u8, old, '\n');
    next: while (lines.next()) |line| {
        if (line.len == 0) continue;
        for (users) |u| if (u.id != null and std.mem.startsWith(u8, line, u.email) and
            line.len > u.email.len and line[u.email.len] == ',') continue :next;
        out.writer.print("{s}\n", .{line}) catch return;
    }
    const ns = std.Io.Clock.real.now(ctx.io).nanoseconds;
    const now: i64 = @intCast(@divFloor(ns, std.time.ns_per_s));
    const ts: issuez.format.time.IsoDate = .{ .time = now, .tz = 0, .rfc3339 = true };
    for (users) |u| {
        const id = u.id orelse continue;
        out.writer.print("{s},{s},{d},{f}\n", .{ u.email, u.login, id, ts }) catch return;
    }
    cwd.writeFile(ctx.io, .{ .sub_path = path, .data = out.written() }) catch {};
}

test hostOf {
    const t = std.testing;
    try t.expectEqualStrings("git.example.com", hostOf("https://git.example.com/").?);
    try t.expectEqualStrings("git.example.com:3000/sub", hostOf("git.example.com:3000/sub").?);
    try t.expect(hostOf("ssh://x") == null);
    try t.expect(hostOf("https://") == null);
}
