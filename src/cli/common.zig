//! Helpers shared by subcommands.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("context.zig");

pub const engine = issuez.engine;

/// Like upstream (and git): 1 for user errors, 128 for "not a repository"
/// and a missing identity.
pub const exit_ok: u8 = 0;
pub const exit_error: u8 = 1;
pub const exit_fatal: u8 = 128;
/// sysexits' EX_TEMPFAIL: try again later (a rate limit, a held lock, a
/// run's write budget), for cron and schedulers.
pub const exit_tempfail: u8 = 75;

pub const Args = struct {
    list: []const []const u8,
    i: usize = 0,
    options_done: bool = false,
    /// Set right after the `--` that ends options. A later `--` is a plain
    /// argument.
    was_separator: bool = false,

    pub fn next(a: *Args) ?[]const u8 {
        if (a.i >= a.list.len) return null;
        defer a.i += 1;
        return a.list[a.i];
    }

    /// Consumes `--` itself.
    pub fn isOption(a: *Args, arg: []const u8) bool {
        a.was_separator = false;
        if (a.options_done) return false;
        if (std.mem.eql(u8, arg, "--")) {
            a.options_done = true;
            a.was_separator = true;
            return false;
        }
        return arg.len > 1 and arg[0] == '-';
    }

    pub fn value(a: *Args, err: *std.Io.Writer, flag: []const u8) ?[]const u8 {
        if (a.i >= a.list.len) {
            err.print("error: {s} requires a value\n", .{flag}) catch {};
            return null;
        }
        defer a.i += 1;
        return a.list[a.i];
    }
};

/// A flag's names, like "-m --message", and what it does. A missing value is
/// reported under the first name, however the flag was spelled.
pub const Flag = struct { []const u8, FlagAction };

pub const FlagAction = union(enum) {
    /// Takes a value; the last one stands.
    text: *?[]const u8,
    /// `text`, refusing a newline; the second is what to call the value then.
    line: struct { *?[]const u8, []const u8 },
    /// Takes a value; repeatable.
    list: *std.ArrayList([]const u8),
    /// `list`, of labels: one line and no commas.
    label: *std.ArrayList([]const u8),
    /// No value.
    on: *bool,
    /// No value.
    off: *bool,
    /// No value: stands for this text, for flags sharing a variable.
    constant: struct { *?[]const u8, []const u8 },
};

pub const Positionals = union(enum) {
    /// Takes none: anything but help is an unknown option, `--` too.
    none,
    /// Keeps the first and, like upstream, ignores the rest.
    first: *?[]const u8,
    /// Keeps one, and refuses another with this `missing` message.
    only: struct { *?[]const u8, []const u8 },
    words: *std.ArrayList([]const u8),
    /// `words`, with the `--` that ends options as one of them.
    words_and_separator: *std.ArrayList([]const u8),
};

pub const ArgSpec = struct {
    command: []const u8,
    help: []const u8,
    positionals: Positionals,
    flags: []const Flag = &.{},
    /// A command that writes what the user typed: it takes `--local`.
    writes: bool = false,
};

/// For a command whose flags are all in its table. Null to go on; otherwise
/// the command's exit code, with the reason already printed.
pub fn parseArgs(ctx: anytype, argv: []const []const u8, spec: ArgSpec) ?u8 {
    var parser = argParser(ctx, argv, spec);
    if (parser.next()) |arg| return parser.unknown(arg);
    return parser.exit;
}

/// For a command with flags a table can't say: it handles what `next` returns,
/// then checks `exit`. `spec.flags` must outlive the parser.
pub fn argParser(ctx: anytype, argv: []const []const u8, spec: ArgSpec) ArgParser {
    const Ctx = @typeInfo(@TypeOf(ctx)).pointer.child;
    return .{
        .args = .{ .list = argv },
        .out = ctx.out,
        .err = ctx.err,
        .arena = ctx.arena,
        .spec = spec,
        .local = if (spec.writes and @hasField(Ctx, "local_only")) &ctx.local_only else null,
    };
}

pub const ArgParser = struct {
    args: Args,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    arena: std.mem.Allocator,
    spec: ArgSpec,
    /// `--local`, which the commands that write take: the context's
    /// `local_only`.
    local: ?*bool = null,
    /// Set when parsing stopped early: help was shown or an argument refused.
    exit: ?u8 = null,

    /// Handles help, positionals and the table. Returns the next option that
    /// isn't in the table; null at the end or once `exit` is set.
    pub fn next(p: *ArgParser) ?[]const u8 {
        while (p.exit == null) {
            const arg = p.args.next() orelse return null;
            if (p.spec.positionals != .none and !p.args.isOption(arg)) {
                p.positional(arg);
            } else if (isHelp(arg)) {
                p.out.writeAll(p.spec.help) catch {};
                p.exit = exit_ok;
            } else if (p.local != null and std.mem.eql(u8, arg, "--local")) {
                p.local.?.* = true;
            } else {
                const flag = for (p.spec.flags) |f| {
                    if (isFlag(arg, f[0])) break f;
                } else return arg;
                p.apply(flag);
            }
        }
        return null;
    }

    /// The value of a flag, or null with `exit` set.
    pub fn value(p: *ArgParser, flag: []const u8) ?[]const u8 {
        return p.args.value(p.err, flag) orelse {
            p.exit = exit_error;
            return null;
        };
    }

    pub fn unknown(p: *ArgParser, arg: []const u8) u8 {
        return unknownOption(p.err, p.spec.command, arg);
    }

    fn positional(p: *ArgParser, arg: []const u8) void {
        const separator = p.args.was_separator;
        switch (p.spec.positionals) {
            .none => unreachable,
            .first => |slot| if (!separator and slot.* == null) {
                slot.* = arg;
            },
            .only => |only| if (!separator) {
                if (only[0].* != null) p.exit = missing(p.err, p.spec.command, only[1]);
                only[0].* = arg;
            },
            .words => |list| if (!separator) p.append(list, arg),
            .words_and_separator => |list| p.append(list, arg),
        }
    }

    fn apply(p: *ArgParser, flag: Flag) void {
        const name = flag[0][0 .. std.mem.findScalar(u8, flag[0], ' ') orelse flag[0].len];
        switch (flag[1]) {
            .text => |target| target.* = p.value(name) orelse return,
            .line => |line| {
                const v = p.value(name) orelse return;
                if (hasNewline(v)) {
                    p.err.print("error: {s} must not contain newlines\n", .{line[1]}) catch {};
                    p.exit = exit_error;
                }
                line[0].* = v;
            },
            .list => |list| p.append(list, p.value(name) orelse return),
            .label => |list| {
                const v = p.value(name) orelse return;
                if (hasNewline(v)) {
                    p.exit = fail(p.err, "error: label must not contain newlines\n");
                } else if (std.mem.findScalar(u8, v, ',') != null) {
                    p.err.print(
                        "error: label '{s}' contains a comma (use multiple -l flags instead)\n",
                        .{v},
                    ) catch {};
                    p.exit = exit_error;
                } else p.append(list, v);
            },
            .on => |target| target.* = true,
            .off => |target| target.* = false,
            .constant => |constant| constant[0].* = constant[1],
        }
    }

    fn append(p: *ArgParser, list: *std.ArrayList([]const u8), item: []const u8) void {
        list.append(p.arena, item) catch {
            p.exit = oom(p.err);
        };
    }
};

/// `names` as in a `Flag`.
pub fn isFlag(arg: []const u8, names: []const u8) bool {
    var it = std.mem.splitScalar(u8, names, ' ');
    while (it.next()) |name| if (std.mem.eql(u8, arg, name)) return true;
    return false;
}

test "ArgParser: the table, positionals and refusals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [128]u8 = undefined;
    var err: std.Io.Writer = .fixed(&buffer);
    var out: std.Io.Writer = .fixed(&.{});
    var first: ?[]const u8 = null;
    var text: ?[]const u8 = null;
    var words: std.ArrayList([]const u8) = .empty;
    var on = false;
    const flags = [_]Flag{
        .{ "-t --text", .{ .text = &text } },
        .{ "--line", .{ .line = .{ &text, "line" } } },
        .{ "-l --label", .{ .label = &words } },
        .{ "--on", .{ .on = &on } },
    };
    const start: ArgParser = .{
        .args = .{ .list = &.{} },
        .out = &out,
        .err = &err,
        .arena = arena.allocator(),
        .spec = .{
            .command = "x",
            .help = "",
            .positionals = .{ .first = &first },
            .flags = &flags,
        },
    };

    // The first positional wins; after `--` nothing is a flag.
    var p = start;
    p.args.list = &.{ "--text", "t", "a", "b", "--", "--on" };
    try std.testing.expectEqual(null, p.next());
    try std.testing.expectEqualStrings("a", first.?);
    try std.testing.expectEqualStrings("t", text.?);
    try std.testing.expect(p.exit == null and !on);

    // Names match whole.
    p = start;
    p.args.list = &.{"-t --text"};
    try std.testing.expectEqualStrings("-t --text", p.next().?);

    // Taking no positionals, a word and `--` are unknown options, help isn't.
    p = start;
    p.spec.positionals = .none;
    p.args.list = &.{ "w", "--", "-h", "--bogus" };
    try std.testing.expectEqualStrings("w", p.next().?);
    try std.testing.expectEqualStrings("--", p.next().?);
    try std.testing.expectEqual(null, p.next());
    try std.testing.expectEqual(exit_ok, p.exit.?);

    // Refusals are reported under the first name, and stop the parse.
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ "--text", "t", "--text" }, "error: -t requires a value\n" },
        .{ &.{ "--line", "a\nb", "--bogus" }, "error: line must not contain newlines\n" },
        .{ &.{ "-l", "a\nb", "--bogus" }, "error: label must not contain newlines\n" },
        .{
            &.{ "-l", "a,b", "--bogus" },
            "error: label 'a,b' contains a comma (use multiple -l flags instead)\n",
        },
    }) |refused| {
        _ = err.consumeAll();
        p = start;
        p.args.list = refused[0];
        try std.testing.expectEqual(null, p.next());
        try std.testing.expectEqual(exit_error, p.exit.?);
        try std.testing.expectEqualStrings(refused[1], err.buffered());
    }
}

/// `-s/--state` of `ls` and `search`: a state, or `all` (null).
pub fn stateFilter(value: []const u8) ?issuez.format.core.State {
    if (std.mem.eql(u8, value, "all")) return null;
    return issuez.format.core.State.parse(value);
}

pub fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

pub fn unknownOption(err: *std.Io.Writer, cmd: []const u8, arg: []const u8) u8 {
    err.print(
        "error: unknown option '{s}'\nRun 'git issue {s} --help' for usage.\n",
        .{ arg, cmd },
    ) catch {};
    return exit_error;
}

pub fn missing(err: *std.Io.Writer, cmd: []const u8, what: []const u8) u8 {
    err.print("error: {s}\nRun 'git issue {s} --help' for usage.\n", .{ what, cmd }) catch {};
    return exit_error;
}

/// `msg` is a complete line, like "error: title must not be empty\n".
pub fn fail(err: *std.Io.Writer, msg: []const u8) u8 {
    err.writeAll(msg) catch {};
    return exit_error;
}

pub fn oom(err: *std.Io.Writer) u8 {
    return fail(err, "error: out of memory\n");
}

/// For any error from the library.
pub fn repoFailed(comptime B: type, ctx: *context.Context(B), e: anyerror) u8 {
    reportRepoError(B, ctx, e);
    return engineExitCode(e);
}

pub fn openRepo(comptime B: type, ctx: *context.Context(B)) ?engine.Repo(B) {
    const backend = ctx.backend catch |err| {
        reportOpenError(ctx.err, err);
        return null;
    };
    // One git call for every setting read here.
    const config = backend.configList(ctx.arena) catch {
        ctx.err.writeAll("error: could not read git config\n") catch {};
        return null;
    };
    warnUnsafeRefspecs(ctx.arena, config, ctx.err);
    // `.gitissuez`'s shared settings first: git config's come after and win.
    const repo_config = issuez.repo_config.load(B, ctx.arena, backend) catch null;
    ctx.repo_config = repo_config;
    const Entry = issuez.backend.contract.ConfigEntry;
    const layered = if (repo_config) |rc| if (rc.issue.len > 0)
        std.mem.concat(ctx.arena, Entry, &.{ rc.issue, config }) catch {
            _ = oom(ctx.err);
            return null;
        }
    else
        config else config;
    const settings = issuez.settings.fromConfig(ctx.arena, layered) catch {
        _ = oom(ctx.err);
        return null;
    };
    var repo = engine.Repo(B).fromSettings(backend, settings) catch {
        ctx.err.print(
            "error: issue.doneStates has '{s}'; " ++ issuez.settings.done_states_rule ++ "\n",
            .{settings.invalid_done_state.?},
        ) catch {};
        return null;
    };
    ctx.settings = settings;
    // `gh#40` and `#40` name issues by their forge IDs.
    if (repo_config) |rc| repo.mirrors = rc.mirrors;
    // One listing of the issues per command, until a write.
    repo.call.listing = ctx.arena.create(engine.Repo(B).Listing) catch {
        _ = oom(ctx.err);
        return null;
    };
    repo.call.listing.?.* = .{};
    return repo;
}

/// `openRepo` for a command that writes what the user typed: in a clone
/// that sends through a forge (`issue.<remote>.send`), with the local
/// rules check, unless `--local`.
pub fn openRepoForWrite(comptime B: type, ctx: *context.Context(B)) ?engine.Repo(B) {
    var repo = openRepo(B, ctx) orelse return null;
    if (ctx.local_only) {
        repo.call.local_only = true;
        return repo;
    }
    const sender = issuez.mirror.sender;
    const arena = ctx.arena;
    const remote = (issuez.sync.defaultRemote(B, arena, repo.backend) catch null) orelse
        return repo;
    if (sender.configured(B, repo.backend, arena, remote) != true) return repo;
    const emails = arena.alloc([]const u8, 1) catch return repo;
    emails[0] = (repo.backend.identity(arena) catch return repo).author.email;
    const p = arena.create(sender.Policy(B)) catch return repo;
    p.* = .{ .emails = emails };
    repo.policy = p.policy();
    ctx.send_policy = p;
    const site = sender.targetOf(B, repo.backend, arena, remote, ctx.repoConfig());
    ctx.send_site = if (site) |r| std.fmt.allocPrint(arena, "{s} ({s}/{s})", .{
        r.forge.displayName(), r.owner, r.name,
    }) catch "the forge" else "the forge";
    return repo;
}

/// In a clone that sends through a forge: what was sent and isn't back
/// from the remote yet, and the forge's repository ("octo/demo") for the
/// marks. Null elsewhere.
pub const Waiting = struct {
    site: []const u8,
    list: []const issuez.mirror.sender.Waiting,

    pub fn of(w: Waiting, id: []const u8) ?issuez.mirror.sender.Waiting {
        for (w.list) |x| if (std.mem.eql(u8, x.id, id)) return x;
        return null;
    }
};

pub fn waiting(comptime B: type, ctx: *context.Context(B), repo: engine.Repo(B)) ?Waiting {
    const sender = issuez.mirror.sender;
    const arena = ctx.arena;
    const remote = (issuez.sync.defaultRemote(B, arena, repo.backend) catch null) orelse
        return null;
    if (sender.configured(B, repo.backend, arena, remote) != true) return null;
    const key = sender.remoteKeyOf(arena, remote) catch return null;
    const list = sender.waiting(B, repo, arena, key) catch return null;
    const site = if (sender.targetOf(B, repo.backend, arena, remote, ctx.repoConfig())) |r|
        std.fmt.allocPrint(arena, "{s}/{s}", .{ r.owner, r.name }) catch remote
    else
        remote;
    return .{ .site = site, .list = list };
}

/// For `init`, which deals with the refspec itself.
pub fn openRepoQuiet(comptime B: type, ctx: *context.Context(B)) ?engine.Repo(B) {
    const backend = ctx.backend catch |err| {
        reportOpenError(ctx.err, err);
        return null;
    };
    return engine.Repo(B).init(backend);
}

/// Upstream's `init` sets `+refs/issues/*:refs/issues/*`, so a plain
/// `git fetch` can overwrite local issue refs and lose unpushed commits.
/// We warn on every command until it is fixed.
fn warnUnsafeRefspecs(
    arena: std.mem.Allocator,
    config: []const issuez.backend.contract.ConfigEntry,
    err: *std.Io.Writer,
) void {
    var warned: std.ArrayList([]const u8) = .empty;
    for (config) |e| {
        if (!std.mem.startsWith(u8, e.key, "remote.") or !std.mem.endsWith(u8, e.key, ".fetch"))
            continue;
        if (e.key.len <= "remote.".len + ".fetch".len) continue;
        const remote = e.key["remote.".len .. e.key.len - ".fetch".len];
        if (!std.mem.eql(u8, std.mem.trimStart(u8, e.value, "+"), "refs/issues/*:refs/issues/*"))
            continue;
        const seen = for (warned.items) |w| {
            if (std.mem.eql(u8, w, remote)) break true;
        } else false;
        if (seen) continue;
        warned.append(arena, remote) catch return;
        err.print(
            "warning: remote '{s}' fetches straight into refs/issues/*\n" ++
                "         (set by upstream git-issue init). A plain 'git fetch' can then\n" ++
                "         overwrite local issues and drop unpushed changes.\n" ++
                "         Fix with: git issue init {s} --fix-refspec\n",
            .{ remote, remote },
        ) catch {};
    }
}

fn reportOpenError(err: *std.Io.Writer, e: anyerror) void {
    switch (e) {
        error.NotARepository => err.writeAll("fatal: not a git repository\n") catch {},
        error.GitTooOld => err.print("fatal: git {d}.{d} or newer is required\n", .{
            issuez.backend.GitProcess.min_git_version.major,
            issuez.backend.GitProcess.min_git_version.minor,
        }) catch {},
        error.GitSpawnFailed => err.writeAll(
            "fatal: could not run git (is it installed and on PATH?)\n",
        ) catch {},
        else => err.print("fatal: could not open the repository ({t})\n", .{e}) catch {},
    }
}

pub fn resolveOne(
    comptime B: type,
    repo: engine.Repo(B),
    arena: std.mem.Allocator,
    err: *std.Io.Writer,
    prefix: []const u8,
) ?engine.IssueRef {
    const resolution = repo.resolve(arena, prefix) catch |e| {
        reportEngineError(err, e);
        return null;
    };
    switch (resolution) {
        .one => |r| return r,
        .none => {
            err.print("error: issue '{s}' not found\n", .{prefix}) catch {};
            // `#40` is the default mirror's: without one, name the forge.
            const default = issuez.repo_config.RepoConfig.defaultOf(repo.mirrors);
            if (prefix.len > 1 and prefix[0] == '#' and default == null) {
                if (repo.mirrors.len == 0) err.writeAll(
                    "hint: #n is an issue's number on the forge .gitissuez mirrors it to, " ++
                        "and there is no .gitissuez mirror (X-Number isn't read since 0.8.0)\n",
                ) catch {} else err.print(
                    "hint: .gitissuez has several mirrors and no [mirrors] default: " ++
                        "name the forge, {s}{s}\n",
                    .{ repo.mirrors[0].label(), prefix },
                ) catch {};
            }
            return null;
        },
        .many => |matches| {
            // Two issues claim one forge issue: more of it can't tell them apart.
            if (issuez.forge_ids.isForgeId(prefix)) err.print(
                "error: '{s}' names {d} issues; name one by its ID:\n",
                .{ prefix, matches.len },
            ) catch {} else err.print(
                "error: ambiguous issue prefix '{s}', matches:\n",
                .{prefix},
            ) catch {};
            for (matches) |m| {
                const title = if (repo.load(arena, m)) |issue| issue.title else |_| "?";
                err.print("  {s}  {s}\n", .{ issuez.format.uuid.shortId(m.id()), title }) catch {};
            }
            return null;
        },
    }
}

/// The comment a prefix of its ID names, for `react --on` and `purge --comment`.
/// Null after printing why.
pub fn findCommentOid(
    err: *std.Io.Writer,
    issue: engine.Issue,
    prefix: []const u8,
) ?engine.Oid {
    var found: ?engine.Oid = null;
    for (issue.comments) |comment| {
        if (comment.is_merge) continue;
        const hex = comment.oid.hex();
        if (!std.mem.startsWith(u8, hex.slice(), prefix)) continue;
        if (found != null) {
            _ = fail(err, "error: ambiguous comment ID\n");
            return null;
        }
        found = comment.oid;
    }
    if (found == null) _ = fail(err, "error: no such comment on this issue\n");
    return found;
}

/// `issuez.errors.describe`, with the CLI's own wording where it says
/// more (a command to run, `fatal:` for setup problems).
/// The CLI's repos run with the default limits.
pub fn reportEngineError(err: *std.Io.Writer, e: anyerror) void {
    const msg: []const u8 = switch (e) {
        error.IdentityUnknown => "fatal: no git identity configured\n" ++
            "       run: git config user.name \"Your Name\"\n" ++
            "            git config user.email \"you@example.com\"\n",
        error.BodyLooksLikeTrailers => "error: the last paragraph of the text would be read " ++
            "as issue metadata\n" ++
            "       (lines like 'Key: value'); reword it or add a sentence after it\n",
        error.OpenDescendants => "error: the issue has open sub-issues; close them first " ++
            "(see 'git issue tree <id>')\n",
        error.ActiveChildren => "error: the issue has sub-issues that aren't deleted; " ++
            "delete or move them first (see 'git issue tree <id>')\n",
        error.MilestoneCompleted => "error: the milestone is completed; reopen it first " ++
            "('git issue milestone reopen')\n",
        error.UnsupportedType => "not a PNG, JPEG or WebP image\n",
        error.AnimatedImage => "animated images aren't supported\n",
        error.MediaMismatch => "the file's type doesn't match its contents\n",
        // After the file's name, like the ones above.
        error.AttachmentTooLarge => {
            err.print("{f}\n", .{issuez.errors.Description{ .err = e, .limits = .{} }}) catch {};
            return;
        },
        error.EmptyAttachment => "the file is empty\n",
        error.LfsUploadFailed => "error: git-lfs couldn't upload the attachments' objects, so " ++
            "nothing was pushed\n" ++
            "       (does the remote have an LFS server? see 'git lfs env')\n",
        error.OpenWorkInMilestone => "error: the milestone still has open issues; close or " ++
            "move them first (see 'git issue milestone show')\n",
        error.BlockedMilestone => "error: a milestone it is blocked by is still open; complete " ++
            "that one first (see 'git issue milestone show')\n",
        error.MilestoneNameTaken => "error: an open or completed milestone has that name " ++
            "already; pick another name, or rename or retire that one " ++
            "(see 'git issue milestone ls --all')\n",
        error.NothingToEdit => "error: at least one edit option is required\n",
        // Its own messages say which value; this is the rest.
        error.InvalidValue => "error: invalid value\n",
        error.MessageHasBody => "error: with --description, -m is only the subject (no blank " ++
            "lines)\n",
        error.CorruptIssue => "error: issue data is damaged (run 'git issue fsck')\n",
        error.GitSpawnFailed => "fatal: could not run git (is it installed and on PATH?)\n",
        else => {
            err.print(
                "error: {f}\n",
                .{issuez.errors.Description{ .err = e, .limits = .{} }},
            ) catch {};
            return;
        },
    };
    err.writeAll(msg) catch {};
}

/// Also prints git's own stderr when a git command failed, so users see
/// e.g. "Permission denied".
pub fn reportRepoError(comptime B: type, ctx: *context.Context(B), e: anyerror) void {
    if (e == error.NotAllowedHere) if (ctx.send_policy) |p| if (p.last) |r| {
        ctx.err.print(
            "error: {s} wouldn't take that from you: {s} ({s})\n" ++
                "       this clone sends to {s} instead of pushing; with --local it is " ++
                "written here only\n",
            .{ ctx.send_site, r.why, r.key, ctx.send_site },
        ) catch {};
        return;
    };
    // Before reportMissingIdentity runs git again.
    const detail = gitDetail(B, ctx, e);
    if (e == error.IdentityUnknown) if (reportMissingIdentity(B, ctx)) return;
    reportEngineError(ctx.err, e);
    printDetail(ctx.err, detail);
}

/// git's error output for `e`, as `git:` lines (`issuez.errors.gitDetail`).
pub fn printGitDetail(comptime B: type, ctx: *context.Context(B), e: anyerror) void {
    printDetail(ctx.err, gitDetail(B, ctx, e));
}

/// A copy, since the next git command replaces the backend's.
fn gitDetail(comptime B: type, ctx: *context.Context(B), e: anyerror) ?[]const u8 {
    const backend = ctx.backend catch return null;
    const d = issuez.errors.gitDetail(backend, e) orelse return null;
    return ctx.arena.dupe(u8, d) catch null;
}

fn printDetail(err: *std.Io.Writer, detail: ?[]const u8) void {
    var lines = std.mem.splitScalar(u8, detail orelse return, '\n');
    while (lines.next()) |line| if (line.len > 0) err.print("       git: {s}\n", .{line}) catch {};
}

/// Upstream's `validate_git_identity` messages. Returns false when both
/// name and email are set and git refused the identity for another reason.
fn reportMissingIdentity(comptime B: type, ctx: *context.Context(B)) bool {
    const parts = [_]struct { key: []const u8, env: [2][]const u8, hint: []const u8 }{
        .{
            .key = "user.name",
            .env = .{ "GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME" },
            .hint = "git config user.name \"Your Name\"",
        },
        .{
            .key = "user.email",
            .env = .{ "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL" },
            .hint = "git config user.email \"you@example.com\"",
        },
    };
    const backend = ctx.backend catch return false;
    for (parts) |part| {
        const set = for (part.env) |name| {
            if (ctx.environ_map.get(name)) |v| if (v.len > 0) break true;
        } else blk: {
            const value = backend.configGet(ctx.arena, part.key) catch break :blk true;
            break :blk value != null and value.?.len > 0;
        };
        if (set) continue;
        ctx.err.print("fatal: {s} not set\n       run: {s}\n", .{ part.key, part.hint }) catch {};
        return true;
    }
    return false;
}

pub fn engineExitCode(e: anyerror) u8 {
    return switch (e) {
        error.IdentityUnknown => exit_fatal,
        else => exit_error,
    };
}

/// An email, or `<uuid> <email>`.
/// A value `validateAssignee` passed.
pub fn assigneeOf(value: []const u8) issuez.format.fields.Assignee {
    return issuez.format.fields.Assignee.parse(value).?;
}

pub fn validateAssignee(err: *std.Io.Writer, value: []const u8) bool {
    const space = std.mem.findScalar(u8, value, ' ') orelse
        return validateEmail(err, "assignee", value);
    if (!issuez.format.uuid.isCanonical(value[0..space]))
        return validateEmail(err, "assignee", value);
    const a = issuez.format.fields.Assignee.parse(value) orelse {
        err.writeAll("error: assignee must be an email or '<uuid> <email>'\n") catch {};
        return false;
    };
    return validateEmail(err, "assignee", a.email);
}

/// Upstream's `validate_email` messages. Empty is allowed and clears the
/// assignee.
pub fn validateEmail(err: *std.Io.Writer, field: []const u8, email: []const u8) bool {
    if (email.len == 0) return true;
    const problem = issuez.format.core.checkEmail(email) orelse return true;
    const what = switch (problem) {
        .not_an_email => "must be a valid email address (format: user@domain.com)",
        .missing_local_part => "email missing local part (before @)",
        .missing_domain => "email missing domain (between @ and .)",
        .missing_tld => "email missing TLD (after final .)",
        .comma => "email must not contain a comma",
    };
    err.print("error: {s} {s}\n", .{ field, what }) catch {};
    return false;
}

/// `validateAssignee`, with the message for a newline first.
pub fn validateAssigneeLine(err: *std.Io.Writer, value: []const u8) bool {
    if (hasNewline(value)) {
        err.writeAll("error: assignee must not contain newlines\n") catch {};
        return false;
    }
    return validateAssignee(err, value);
}

/// Null after printing why.
pub fn priorityOf(err: *std.Io.Writer, value: []const u8) ?issuez.format.core.Priority {
    return issuez.format.core.Priority.parse(value) orelse {
        err.writeAll("error: priority must be low, medium, high, or critical\n") catch {};
        return null;
    };
}

/// Each a ref name git takes, without a comma: the separator of the set
/// the refs are written as. False after saying which isn't.
pub fn validateRefs(err: *std.Io.Writer, flag: []const u8, refs: []const []const u8) bool {
    for (refs) |r| {
        if (!issuez.format.fields.isRefName(r)) {
            err.print("error: {s} takes a branch or tag name, not '{s}'\n", .{ flag, r }) catch {};
            return false;
        }
        if (std.mem.findScalar(u8, r, ',') != null) {
            err.print("error: {s} '{s}': a ref name must not contain a comma\n", .{ flag, r }) catch
                {};
            return false;
        }
    }
    return true;
}

pub fn hasNewline(s: []const u8) bool {
    return std.mem.findAny(u8, s, "\r\n") != null;
}

pub const IsoDate = issuez.format.time.IsoDate;

/// `--field KEY=VALUE` and `--original-author`/`--original-id`, shared by
/// create, edit and comment.
pub const Extras = struct {
    fields: std.ArrayList(issuez.engine.HostField) = .empty,
    original: issuez.engine.Original = .{},

    /// True when `arg` was one of them; false otherwise. Null on an error,
    /// already reported.
    pub fn parse(
        x: *Extras,
        arena: std.mem.Allocator,
        err: *std.Io.Writer,
        args: *Args,
        arg: []const u8,
    ) ?bool {
        if (isFlag(arg, "--field")) {
            const v = args.value(err, arg) orelse return null;
            const eq = std.mem.findScalar(u8, v, '=') orelse {
                err.writeAll("error: --field takes KEY=VALUE\n") catch {};
                return null;
            };
            if (hasNewline(v)) {
                err.writeAll("error: --field value must be one line\n") catch {};
                return null;
            }
            if (issuez.model.issue.hostKeyRefusal(v[0..eq])) |why| {
                err.print("error: --field {s}: {s}\n", .{ v[0..eq], why }) catch {};
                return null;
            }
            x.fields.append(arena, .{ .key = v[0..eq], .value = v[eq + 1 ..] }) catch return null;
            return true;
        }
        if (isFlag(arg, "--original-author --original-id")) {
            const v = args.value(err, arg) orelse return null;
            if (hasNewline(v) or v.len == 0) {
                err.print("error: {s} takes one line of text\n", .{arg}) catch {};
                return null;
            }
            if (isFlag(arg, "--original-author")) x.original.author = v else x.original.id = v;
            return true;
        }
        return false;
    }
};

test "Extras: --field takes host fields; X-Number is retired" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&buffer);
    var x: Extras = .{};
    var args: Args = .{ .list = &.{ "X-Team=core", "X-Number=5" } };
    try std.testing.expect(x.parse(arena.allocator(), &err, &args, "--field").?);
    try std.testing.expect(x.parse(arena.allocator(), &err, &args, "--field") == null);
    try std.testing.expectEqual(@as(usize, 1), x.fields.items.len);
    try std.testing.expect(std.mem.startsWith(
        u8,
        err.buffered(),
        "error: --field X-Number: X-Number is retired",
    ));
}
