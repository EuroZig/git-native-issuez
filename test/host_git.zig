//! `issuez-host` against real git: users clone and push through a fake
//! ssh that runs the real forced command (`issuez-host shell`), which runs
//! git, which runs the real pre-receive hook. Issues come from the real
//! `git-issue`. The binaries' paths come in through the `paths` module.

const std = @import("std");
const testing = std.testing;
const paths = @import("paths");
const Sandbox = @import("sandbox.zig");
const TestServer = @import("issuez").import.http.TestServer;

const expectSuccess = Sandbox.expectSuccess;

/// The admin's key, and its fingerprint as `ssh-keygen -lf` gives it.
const carol_email = "carol@example.org";
const carol_key_line =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC5S7VLGxBa94NJU+CZCwjgXs/jUKxruM8HuREZ6SI2H carol";
const carol_fp = "SHA256:MNbl9IHFNMvUvOn80iFI+nX2hIdzye1sJTvPphRiy8k";

/// The server's data directory, users and their clones.
const Server = struct {
    sb: Sandbox,
    data: []const u8,
    registry: []const u8,
    served: []const u8,
    fake_ssh: []const u8,

    /// Carol is ID 1 and the admin, from `issuez-host setup`. Nobody
    /// else is listed. `prepare` runs before setup, on the empty served
    /// repository (to give it a history).
    fn init() !Server {
        return initWith(null);
    }

    fn initWith(prepare: ?*const fn (*Sandbox, []const u8) anyerror!void) !Server {
        var sb = try Sandbox.init(.{});
        errdefer sb.deinit();
        const a = sb.arena();
        const root = std.fs.path.dirname(sb.repo).?;
        const data = try std.fmt.allocPrint(a, "{s}/data", .{root});
        const registry = try std.fmt.allocPrint(a, "{s}/registry.git", .{data});
        const served = try std.fmt.allocPrint(a, "{s}/repos/p.git", .{data});
        const host = try sb.exe(paths.issuez_host_exe);

        try sb.git(&.{ "init", "-q", "--bare", served });
        if (prepare) |f| try f(&sb, served);
        const out = try sb.tool(paths.issuez_host_exe, &.{
            "--data",       data,
            "setup",        "--admin-email",
            carol_email,    "--admin-key",
            carol_key_line,
        });
        try expectSuccess(out);

        // ssh <fingerprint> [options] <host> <command>, as sshd would run
        // the forced command: a bare environment and SSH_ORIGINAL_COMMAND,
        // and ISSUEZ_HOST_NUMBERS as the container's SetEnv passes it.
        const fake_ssh = try std.fmt.allocPrint(a, "{s}/fake-ssh", .{root});
        const script = try std.fmt.allocPrint(a,
            \\#!/bin/sh
            \\fp=$1; shift
            \\while [ $# -gt 2 ]; do shift; done
            \\exec env -i PATH="$PATH" SSH_ORIGINAL_COMMAND="$2" \
            \\  ${{ISSUEZ_HOST_NUMBERS:+ISSUEZ_HOST_NUMBERS=$ISSUEZ_HOST_NUMBERS}} \
            \\  {s} --data {s} shell "$fp"
            \\
        , .{ host, data });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = fake_ssh, .data = script });
        try expectSuccess(try sb.runIn(root, &.{ "chmod", "+x", fake_ssh }));

        return .{
            .sb = sb,
            .data = data,
            .registry = registry,
            .served = served,
            .fake_ssh = fake_ssh,
        };
    }

    fn deinit(s: *Server) void {
        s.sb.deinit();
    }

    /// A user: an email for the commits, a key for ssh, and a clone.
    fn user(s: *Server, name: []const u8, email: []const u8, key: []const u8) !User {
        const a = s.sb.arena();
        const env = try a.create(std.process.Environ.Map);
        env.* = try s.sb.env.clone(a);
        const ssh = try std.fmt.allocPrint(a, "{s} {s}", .{ s.fake_ssh, key });
        try env.put("GIT_SSH_COMMAND", ssh);
        const dir = try std.fmt.allocPrint(a, "{s}-{s}", .{ s.sb.repo, name });
        var u: User = .{ .server = s, .env = env, .dir = dir };
        u.as(email);
        const clone = [_][]const u8{ "git", "clone", "-q", "git@host:p.git", dir };
        const out = try Sandbox.exec(a, ".", &clone, env);
        try expectSuccess(out);
        return u;
    }

    fn registryText(s: *Server) ![]const u8 {
        const out = try s.sb.run(&.{ "git", "-C", s.registry, "show", "main:registry" });
        try expectSuccess(out);
        return out.stdout;
    }
};

const User = struct {
    server: *Server,
    env: *std.process.Environ.Map,
    dir: []const u8,

    /// Commits from now on are by `email`.
    fn as(u: *User, email: []const u8) void {
        for ([_][]const u8{ "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL" }) |k|
            u.env.put(k, email) catch unreachable;
    }

    fn run(u: *User, argv: []const []const u8) !Sandbox.Output {
        return Sandbox.exec(u.server.sb.arena(), u.dir, argv, u.env);
    }

    fn issue(u: *User, args: []const []const u8) !Sandbox.Output {
        var argv: std.ArrayList([]const u8) = .empty;
        const a = u.server.sb.arena();
        try argv.append(a, try u.server.sb.exe(paths.git_issue_exe));
        try argv.appendSlice(a, args);
        return u.run(argv.items);
    }

    /// The short ID of a new issue.
    fn create(u: *User, title: []const u8) ![]const u8 {
        const out = try u.issue(&.{ "create", title });
        try expectSuccess(out);
        return std.mem.trimEnd(u8, out.stdout["Created issue ".len..], "\n");
    }

    /// `ssh git@<host> <command>`, through the fake ssh with this user's key.
    fn ssh(u: *User, command: []const u8) !Sandbox.Output {
        const a = u.server.sb.arena();
        const line = u.env.get("GIT_SSH_COMMAND").?;
        const sep = std.mem.indexOfScalar(u8, line, ' ').?;
        return u.run(&.{ line[0..sep], line[sep + 1 ..], try a.dupe(u8, "git@host"), command });
    }

    /// The server numbers new issues after a push, with a commit on each:
    /// this takes those commits first (fast-forwards only), as a sync
    /// would. A ref that also has new local commits stays as it is.
    fn push(u: *User) !Sandbox.Output {
        _ = try u.run(&.{ "git", "fetch", "-q", "origin", "refs/issues/*:refs/issues/*" });
        return u.run(&.{ "git", "push", "-q", "origin", "refs/issues/*:refs/issues/*" });
    }

    fn fetch(u: *User) !void {
        const spec = "+refs/issues/*:refs/issues/*";
        try expectSuccess(try u.run(&.{ "git", "fetch", "-q", "origin", spec }));
    }
};

/// The machine's hostname: what names the server in its numbers.
fn hostName() []const u8 {
    const S = struct {
        var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    };
    return std.posix.gethostname(&S.buf) catch unreachable;
}

/// `fmt` with `{0s}` the hostname, as the server's numbers have it.
fn withHost(s: *Server, comptime fmt: []const u8) ![]const u8 {
    return std.fmt.allocPrint(s.sb.arena(), fmt, .{hostName()});
}

fn expectRefused(out: Sandbox.Output, why: []const u8) !void {
    if (out.code == 0 or std.mem.indexOf(u8, out.stderr, why) == null) {
        std.debug.print("expected a refusal with '{s}', got ({d}): {s}\n", .{
            why, out.code, out.stderr,
        });
        return error.TestUnexpectedResult;
    }
}

fn expectLacks(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("'{s}' in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("'{s}' not in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

test "a first push registers the key with its one email" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    _ = try alice.create("Crash on start");
    const out = try alice.push();
    try expectSuccess(out);
    try expectContains(out.stderr, "Registered your key as ID 2, with alice@example.org.");
    const reg = try s.registryText();
    try expectContains(reg, "next 3\n");
    try expectContains(reg, "2 ssh:SHA256:alice\n2 mail:alice@example.org primary\n");

    // The second push needs no registering.
    _ = try alice.create("Another");
    const again = try alice.push();
    try expectSuccess(again);
    try testing.expect(std.mem.indexOf(u8, again.stderr, "Registered") == null);
}

test "first pushes that can't register" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    _ = try alice.create("Crash");
    try expectSuccess(try alice.push());

    // Someone else's email.
    var mallory = try s.user("mallory", "alice@example.org", "SHA256:mallory");
    _ = try mallory.create("Spam");
    const taken = try mallory.push();
    try expectRefused(taken, "alice@example.org belongs to another user");
    // As often as not, it's the user's own email under another key.
    try expectContains(taken.stderr, "hint: this key has no ID. Run 'ssh git@<host> whoami'");

    // Two emails at once.
    var dave = try s.user("dave", "dave@example.org", "SHA256:dave");
    const id = try dave.create("Idea");
    dave.as("dave@work.example");
    try expectSuccess(try dave.issue(&.{ "comment", id, "-m", "From work" }));
    try expectRefused(
        try dave.push(),
        "a first push registers one email, and this push has commits by",
    );

    // Neither got an ID.
    const reg = try s.registryText();
    try testing.expect(std.mem.indexOf(u8, reg, "mallory") == null);
    try testing.expect(std.mem.indexOf(u8, reg, "dave") == null);
}

test "a registered key may only author with its own emails" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    _ = try alice.create("Crash");
    try expectSuccess(try alice.push());
    alice.as("alice@home.example");
    _ = try alice.create("From home");
    const refused = try alice.push();
    try expectRefused(
        refused,
        "alice@home.example isn't one of your emails. " ++
            "Add it with: ssh git@<host> emails add alice@home.example",
    );
    // The key has an ID: no hint about keys.
    try testing.expect(std.mem.indexOf(u8, refused.stderr, "hint:") == null);
}

test "the policy: comments for all, closing for owners and admins" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    const id = try alice.create("Crash");
    try expectSuccess(try alice.push());

    var bob = try s.user("bob", "bob@example.org", "SHA256:bob");
    try bob.fetch();
    try expectSuccess(try bob.issue(&.{ "comment", id, "-m", "Same here" }));
    try expectSuccess(try bob.push());

    var carol = try s.user("carol", carol_email, carol_fp);
    try carol.fetch();
    try expectSuccess(try carol.issue(&.{ "edit", id, "--add-label", "bug" }));
    try expectSuccess(try carol.push());

    try alice.fetch();
    try expectSuccess(try alice.issue(&.{ "close", id }));
    try expectSuccess(try alice.push());

    try bob.fetch();
    try expectSuccess(try bob.issue(&.{ "edit", id, "--add-label", "wontfix" }));
    try expectRefused(
        try bob.push(),
        "the policy doesn't let users do field:Labels on someone else's issue",
    );
}

test "refs outside the issues are the admins'" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    _ = try alice.create("Crash");
    try expectSuccess(try alice.push());
    try expectSuccess(try alice.run(&.{ "git", "commit", "-q", "--allow-empty", "-m", "code" }));
    try expectRefused(
        try alice.run(&.{ "git", "push", "-q", "origin", "HEAD:refs/heads/main" }),
        "the policy doesn't let users do refs",
    );
    try expectRefused(
        // Forced, so it reaches the server rather than stopping at a
        // fast-forward check here.
        try alice.run(&.{ "git", "push", "-q", "origin", "+HEAD:refs/meta/public-policy" }),
        "only admins may push the policy",
    );

    var carol = try s.user("carol", carol_email, carol_fp);
    try expectSuccess(try carol.run(&.{ "git", "commit", "-q", "--allow-empty", "-m", "code" }));
    try expectSuccess(try carol.run(&.{ "git", "push", "-q", "origin", "HEAD:refs/heads/main" }));
}

test "mirror states: the admins' to push, as a mirror run writes them" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    _ = try alice.create("Crash");
    try expectSuccess(try alice.push());
    const ref = "refs/issuez-mirror/github";
    const push = [_][]const u8{ "git", "push", "-q", "origin", ref ++ ":" ++ ref };

    const first = [_][]const u8{ "sh", "-c", mirror_run, "sh", "one" };
    const next = [_][]const u8{ "sh", "-c", mirror_run, "sh", "one", ref };

    // A user's mirror run can't share its state here.
    try expectSuccess(try alice.run(&first));
    try expectRefused(try alice.run(&push), "the policy doesn't let users do refs");

    // An admin's can, and the next run's state fast-forwards it.
    var carol = try s.user("carol", carol_email, carol_fp);
    try expectSuccess(try carol.run(&first));
    try expectSuccess(try carol.run(&push));
    try expectSuccess(try carol.run(&next));
    try expectSuccess(try carol.run(&push));
    const served = try s.sb.run(&.{ "git", "-C", s.served, "rev-parse", ref });
    const local = try carol.run(&.{ "git", "rev-parse", ref });
    try testing.expectEqualStrings(local.stdout, served.stdout);

    // Not even an admin pushes a state that isn't one file, or deletes one.
    const two = [_][]const u8{ "sh", "-c", mirror_run, "sh", "two", ref };
    try expectSuccess(try carol.run(&two));
    try expectRefused(try carol.run(&push), "a mirror state commit whose tree isn't one file");
    const delete = [_][]const u8{ "git", "push", "-q", "origin", ":" ++ ref };
    try expectRefused(try carol.run(&delete), "deletes a ref");
}

test "forge issues: commits by the forge's users are refused, from an admin too" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s = try Server.init();
    defer s.deinit();
    var forge: TestServer = undefined;
    var routes = forge_routes;
    try forge.start(testing.io, testing.allocator, &routes);
    defer forge.stop();
    var carol = try s.user("carol", carol_email, carol_fp);
    try importFrom(&carol, &forge);
    const log = try carol.run(&.{ "git", "log", "--format=%an <%ae>%n%B", "--glob=refs/issues/*" });
    try expectSuccess(log);
    try expectContains(log.stdout, "Provider-ID: github:octo/demo#7");
    try expectContains(log.stdout, "ada@users.noreply.github.com");

    // The admin's sync of them is refused: the commits are octo's and
    // ada's, not hers. Nothing of them reaches the server.
    const refused = try carol.issue(&.{ "sync", "origin", "--no-send" });
    try expectRefused(refused, "users.noreply.github.com isn't one of your emails");
    const served = try s.sb.run(&.{ "git", "-C", s.served, "for-each-ref", "refs/issues/" });
    try expectSuccess(served);
    try testing.expectEqualStrings("", served.stdout);
}

test "forge issues: a refused sync offers to send only to a primary mirror" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s = try Server.init();
    defer s.deinit();
    var forge: TestServer = undefined;
    var routes = forge_routes;
    try forge.start(testing.io, testing.allocator, &routes);
    defer forge.stop();
    var carol = try s.user("carol", carol_email, carol_fp);
    try importFrom(&carol, &forge);

    // No primary mirror: this server is no forge, so the sync asks none
    // and shows the hook's reasons alone.
    for (&routes) |*r| r.used = false;
    const plain = try carol.issue(&.{ "sync", "origin" });
    try expectRefused(plain, "isn't one of your emails");
    try expectLacks(plain.stderr, "hint:");
    for (routes) |r| if (r.used) {
        std.debug.print("the sync asked the forge for {s}\n", .{r.target});
        return error.TestUnexpectedResult;
    };

    // With a primary mirror that this clone trusts, the hint names the
    // forge and its account, not this server. Without a terminal it only
    // says how to turn sending on.
    const config =
        \\[mirrors]
        \\    primary = github
        \\
        \\[mirror "github"]
        \\    url = github:octo/demo
        \\
    ;
    const path = try std.fmt.allocPrint(s.sb.arena(), "{s}/.gitissuez", .{carol.dir});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = config });
    try expectSuccess(try carol.issue(&.{ "mirror", "trust", "--all" }));
    const offered = try carol.issue(&.{ "sync", "origin" });
    try expectRefused(offered, "isn't one of your emails");
    try expectContains(offered.stderr, "hint: you can't push to octo/demo. To send your issues " ++
        "and comments to GitHub\n      as @carol-gh instead: git config issue.origin.send true");
}

test "relay: a mirror's key pushes the forge's issues, and their authors are banned" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s = try Server.init();
    defer s.deinit();
    var forge: TestServer = undefined;
    var routes = forge_routes;
    try forge.start(testing.io, testing.allocator, &routes);
    defer forge.stop();

    // The mirror's own ID, from a first push of its own, then named in
    // relay and admin lines.
    var mirror = try s.user("mirror", "mirror@example.org", "SHA256:mirror");
    _ = try mirror.create("The mirror's own");
    try expectSuccess(try mirror.push());
    var carol = try s.user("carol", carol_email, carol_fp);
    try setPolicy(&carol, "admin mail:" ++ carol_email ++ "\n" ++
        "admin ssh:SHA256:mirror\nrelay ssh:SHA256:mirror\n");

    // Its sync of the forge's issue passes, and the authors no ID has are
    // banned and listed. The issue keeps the forge's number and gets the
    // server's too: they are two sources.
    try importFrom(&mirror, &forge);
    const synced = try mirror.issue(&.{ "sync", "origin", "--no-send" });
    try expectSuccess(synced);
    try expectContains(synced.stderr, try withHost(&s, "remote: {0s}#2 is issue "));
    try mirror.fetch();
    const both = try mirror.issue(&.{ "show", "github:octo/demo#7" });
    try expectSuccess(both);
    try expectContains(both.stdout, try withHost(&s, "Numbers: {0s}#2\n"));
    // A relayed new issue gets the next one.
    mirror.as("dave@example.org");
    _ = try mirror.create("Dave's");
    const numbered = try mirror.push();
    try expectSuccess(numbered);
    try expectContains(numbered.stderr, try withHost(&s, "{0s}#3 is issue"));
    try expectContains(synced.stderr, "these authors' emails had no ID, so they are banned");
    try expectContains(synced.stderr, "warning:   ada@users.noreply.github.com");
    try expectLacks(synced.stderr, "isn't the pusher");

    // Ada, once the admin lifts her ban, registers with her own first push.
    try expectSuccess(try carol.ssh("admin unban ada@users.noreply.github.com"));
    var ada = try s.user("ada", "ada@users.noreply.github.com", "SHA256:ada");
    _ = try ada.create("Ada's own");
    const first = try ada.push();
    try expectSuccess(first);
    try expectContains(first.stderr, "Registered your key");
}

test "relay: a relayer's role decides, and only the ID's own emails make it one" {
    var s = try Server.init();
    defer s.deinit();
    var carol = try s.user("carol", carol_email, carol_fp);
    const id = try carol.create("Crash");
    try expectSuccess(try carol.push());
    var mirror = try s.user("mirror", "mirror@example.org", "SHA256:mirror");
    _ = try mirror.create("The mirror's own");
    try expectSuccess(try mirror.push());
    // A relayer, not an admin. An admin line for dave's email doesn't make
    // the mirror an admin when its push carries dave's commits.
    try setPolicy(&carol, "admin mail:" ++ carol_email ++ "\nadmin mail:dave@example.org\n" ++
        "relay ssh:SHA256:mirror\n");
    try mirror.fetch();

    // Dave's comment on Carol's issue goes through, and Dave is banned.
    mirror.as("dave@example.org");
    try expectSuccess(try mirror.issue(&.{ "comment", id, "-m", "Relayed." }));
    const relayed = try mirror.push();
    try expectSuccess(relayed);
    try expectContains(relayed.stderr, "warning:   dave@example.org");

    // His label on her issue needs the policy's leave, for the mirror's
    // role: a user's.
    try expectSuccess(try mirror.issue(&.{ "edit", id, "--add-label", "bug" }));
    try expectRefused(
        try mirror.push(),
        "the policy doesn't let users do field:Labels on someone else's issue",
    );
}

/// A GitHub with one issue by octo and a comment by ada, where the
/// token's account, carol-gh, can't push. An import writes them as a
/// mirror's pull does: by their forge identities, with Provider-ID.
const forge_routes = [_]TestServer.Route{
    .{
        .target = "/repos/octo/demo",
        .body = "{\"id\":1,\"private\":false,\"has_issues\":true," ++
            "\"permissions\":{\"push\":false}}",
    },
    .{
        .target = "/repos/octo/demo/issues?state=open&per_page=100&sort=created&direction=asc",
        .body =
        \\[{"number":7,"title":"From the forge","user":{"login":"octo","id":1},
        \\"labels":[],"state":"open","assignees":[],"comments":1,
        \\"created_at":"2024-01-01T10:00:00Z","updated_at":"2024-01-01T11:00:00Z",
        \\"body":"Opened on GitHub."}]
        ,
    },
    .{ .target = "/users/octo", .body = "{\"login\":\"octo\",\"id\":1}" },
    .{ .target = "/users/ada", .body = "{\"login\":\"ada\",\"id\":2}" },
    .{ .target = "/user", .body = "{\"login\":\"carol-gh\",\"id\":3}" },
    .{
        .target = "/repos/octo/demo/issues/7/comments?per_page=100",
        .body =
        \\[{"id":70,"user":{"login":"ada","id":2},"body":"Same here.",
        \\"created_at":"2024-01-01T11:00:00Z","updated_at":"2024-01-01T11:00:00Z"}]
        ,
    },
};

/// `u` imports the forge's issues, with a token from the environment and
/// none of the machine's forge logins.
fn importFrom(u: *User, forge: *const TestServer) !void {
    for ([_][]const u8{
        "GH_TOKEN",    "GITHUB_TOKEN",  "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN",
        "GITEA_TOKEN", "FORGEJO_TOKEN", "GITEA_INSTANCE_URL",  "GITEA_CLI_HOST",
    }) |name| _ = u.env.swapRemove(name);
    try u.env.put("GIT_ISSUE_API_URL", try forge.origin(u.server.sb.arena()));
    try u.env.put("GH_TOKEN", "tok");
    for ([_][]const u8{ "issue.gh", "issue.gt" }) |key|
        try expectSuccess(try u.run(&.{ "git", "config", key, "/nonexistent/x" }));
    try expectSuccess(try u.issue(&.{ "import", "github:octo/demo" }));
}

/// A shell script that writes a state commit as a mirror run does: `$1`
/// is `one` for the file `state` alone, `two` for a second file next to
/// it. `$2`, when given, is the parent.
const mirror_run =
    \\b=$(printf 'issuez-mirror 1\ncursor %s\n' "$$" | git hash-object -w --stdin)
    \\e=$(printf '100644 blob %s\tstate' "$b")
    \\[ "$1" = two ] && e="$e$(printf '\n100644 blob %s\tmore' "$b")"
    \\t=$(printf '%s\n' "$e" | git mktree)
    \\c=$(git commit-tree "$t" ${2:+-p "$2"} -m 'Mirror run, github')
    \\git update-ref refs/issuez-mirror/github "$c"
;

/// A maintainer's issue, pushed straight into the repository before the
/// server is set up.
fn oldHistory(sb: *Sandbox, served: []const u8) anyerror!void {
    try expectSuccess(try sb.tool(paths.git_issue_exe, &.{ "create", "Old bug" }));
    try sb.git(&.{ "push", "-q", served, "refs/issues/*:refs/issues/*" });
}

test "setup: a repository with history gets the hook, a policy and bans" {
    var s = try Server.initWith(&oldHistory);
    defer s.deinit();
    const maint = Sandbox.identity_email;

    try expectContains(try s.registryText(), "banned mail:" ++ maint ++ "\n");
    const show = [_][]const u8{ "git", "-C", s.served, "show", "refs/meta/public-policy:policy" };
    const policy = try s.sb.run(&show);
    try expectSuccess(policy);
    try expectContains(policy.stdout, "admin mail:" ++ carol_email ++ "\n");
    const hooks = try s.sb.run(&.{ "git", "-C", s.served, "config", "core.hooksPath" });
    try expectContains(hooks.stdout, "/data/hooks");

    // Nobody can claim the maintainer's email.
    var mallory = try s.user("mallory", maint, "SHA256:mallory");
    _ = try mallory.create("Mine now");
    try expectRefused(try mallory.push(), maint ++ " is banned");

    // The admin lifts the ban; then the maintainer's first push registers.
    try expectRefused(try mallory.ssh("admin unban " ++ maint), "only registry admins");
    var carol = try s.user("carol", carol_email, carol_fp);
    const unbanned = try carol.ssh("admin unban " ++ maint);
    try expectSuccess(unbanned);
    try expectContains(unbanned.stdout, "Unbanned " ++ maint);
    var maintainer = try s.user("maint", maint, "SHA256:maint");
    _ = try maintainer.create("Mine indeed");
    try expectSuccess(try maintainer.push());
    try expectContains(try s.registryText(), "mail:" ++ maint ++ " primary\n");

    // Again: nothing changes.
    const count = [_][]const u8{ "git", "-C", s.registry, "rev-list", "--count", "main" };
    const before = try s.sb.run(&count);
    const again = try s.sb.tool(paths.issuez_host_exe, &.{ "--data", s.data, "setup" });
    try expectSuccess(again);
    try testing.expectEqualStrings("Ready: 1 repositories\n", again.stdout);
    try testing.expectEqualStrings(before.stdout, (try s.sb.run(&count)).stdout);
}

test "setup: a new server needs its admin" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const data = try std.fmt.allocPrint(sb.arena(), "{s}-data", .{sb.repo});
    const out = try sb.tool(paths.issuez_host_exe, &.{ "--data", data, "setup" });
    try testing.expectEqual(128, out.code);
    try expectContains(out.stderr, "a new server needs --admin-email and --admin-key");
}

test "ssh commands: add an email, then push with it; sign up without a push" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    _ = try alice.create("Crash");
    try expectSuccess(try alice.push());

    const added = try alice.ssh("emails add alice@home.example");
    try expectSuccess(added);
    try testing.expectEqualStrings("Added alice@home.example.\n", added.stdout);
    alice.as("alice@home.example");
    _ = try alice.create("From home");
    try expectSuccess(try alice.push());

    const who = try alice.ssh("whoami");
    try expectSuccess(who);
    try testing.expectEqualStrings(
        \\ID 2
        \\Keys:
        \\  SHA256:alice  (this key)
        \\Emails:
        \\  alice@example.org  (primary)
        \\  alice@home.example
        \\
    , who.stdout);

    // Freeing an email asks first.
    try expectRefused(try alice.ssh("emails remove alice@home.example"), "--yes");
    try expectSuccess(try alice.ssh("emails remove alice@home.example --yes"));

    // A sign-up with no push, and an email that is taken.
    var bob = try s.user("bob", "bob@example.org", "SHA256:bob");
    try expectRefused(try bob.ssh("emails add alice@example.org"), "belongs to another user");
    const signed = try bob.ssh("emails add bob@example.org");
    try expectSuccess(signed);
    const registered = "Registered your key as ID 3, with bob@example.org.\n";
    try testing.expectEqualStrings(registered, signed.stdout);
    try expectContains(try s.registryText(), "3 mail:bob@example.org primary\n");
}

test "push-to-create: an admin's push makes the repository and imports its history" {
    var s = try Server.init();
    defer s.deinit();
    const a = s.sb.arena();
    // An existing project's issues, in the sandbox's own repository.
    try expectSuccess(try s.sb.tool(paths.git_issue_exe, &.{ "create", "Old bug" }));
    const push_all = [_][]const u8{
        "git", "push", "-q", "git@host:new.git", "refs/issues/*:refs/issues/*",
    };

    // Nobody else learns that the name is free.
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    const by_alice = try Sandbox.exec(a, s.sb.repo, &push_all, alice.env);
    try expectRefused(by_alice, "repository 'new.git' not found");
    try expectContains(by_alice.stderr, "hint: this key has no ID");

    var carol = try s.user("carol", carol_email, carol_fp);
    const imported = try Sandbox.exec(a, s.sb.repo, &push_all, carol.env);
    try expectSuccess(imported);
    try expectContains(imported.stderr, "Created new.git");
    try expectContains(imported.stderr, "Imported.");
    try expectContains(imported.stderr, "warning:   " ++ Sandbox.identity_email);
    try expectContains(try s.registryText(), "banned mail:" ++ Sandbox.identity_email ++ "\n");

    const listed = try carol.ssh("repo list");
    try expectSuccess(listed);
    try testing.expectEqualStrings("new.git\np.git\n", listed.stdout);
    const listed_by_alice = try alice.ssh("repo list");
    try expectRefused(listed_by_alice, "only registry admins");
    try expectContains(listed_by_alice.stderr, "hint: this key has no ID");

    // After the import, pushes are checked as usual.
    const new_clone = try std.fmt.allocPrint(a, "{s}-alice-new", .{s.sb.repo});
    const clone = [_][]const u8{ "git", "clone", "-q", "git@host:new.git", new_clone };
    try expectSuccess(try Sandbox.exec(a, ".", &clone, alice.env));
    alice.dir = new_clone;
    _ = try alice.create("New bug");
    const pushed = try alice.push();
    try expectSuccess(pushed);
    try expectContains(pushed.stderr, "Registered your key as ID 2");

    try expectRefused(try carol.ssh("repo delete new.git"), "--yes");
    const deleted = try carol.ssh("repo delete new.git --yes");
    try expectSuccess(deleted);
    try testing.expectEqualStrings("p.git\n", (try carol.ssh("repo list")).stdout);
}

test "a pushed policy must parse" {
    var s = try Server.init();
    defer s.deinit();
    var carol = try s.user("carol", carol_email, carol_fp);
    const fetch = [_][]const u8{ "git", "fetch", "-q", "origin", "refs/meta/public-policy" };
    try expectSuccess(try carol.run(&fetch));
    try expectSuccess(try carol.run(&.{ "git", "checkout", "-q", "FETCH_HEAD" }));
    const policy = try std.fmt.allocPrint(s.sb.arena(), "{s}/policy", .{carol.dir});
    const typo = "user allow shout\n";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = policy, .data = typo });
    try expectSuccess(try carol.run(&.{ "git", "commit", "-q", "-am", "Typo" }));
    try expectRefused(
        try carol.run(&.{ "git", "push", "-q", "origin", "HEAD:refs/meta/public-policy" }),
        "the pushed policy is invalid: line 1: not an action: shout",
    );
}

test "git issue sync works through the server" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    const id = try alice.create("Crash");
    const first = try alice.issue(&.{ "sync", "origin" });
    try expectSuccess(first);
    try expectContains(try s.registryText(), "2 mail:alice@example.org primary\n");
    // The server's notice comes through, as git push shows it.
    const notice = "remote: Registered your key as ID 2, with alice@example.org.";
    try expectContains(first.stderr, notice);

    var bob = try s.user("bob", "bob@example.org", "SHA256:bob");
    try expectSuccess(try bob.issue(&.{ "sync", "origin" }));
    try expectSuccess(try bob.issue(&.{ "comment", id, "-m", "Same here" }));
    try expectSuccess(try bob.issue(&.{ "sync", "origin" }));

    // Concurrent writes: sync merges, and its merge passes the hook.
    try expectSuccess(try alice.issue(&.{ "comment", id, "-m", "More detail" }));
    const merged = try alice.issue(&.{ "sync", "origin" });
    try expectSuccess(merged);
    const shown = try alice.issue(&.{ "show", id });
    try expectContains(shown.stdout, "Same here");
    try expectContains(shown.stdout, "More detail");

    // A refused sync says why.
    try expectSuccess(try bob.issue(&.{ "sync", "origin" }));
    try expectSuccess(try bob.issue(&.{ "edit", id, "--add-label", "wontfix" }));
    try expectRefused(
        try bob.issue(&.{ "sync", "origin" }),
        "the policy doesn't let users do field:Labels on someone else's issue",
    );
}

/// The full ref of an issue from its short ID.
fn issueRef(u: *User, short: []const u8) ![]const u8 {
    return std.fmt.allocPrint(u.server.sb.arena(), "refs/issues/{s}", .{try fullId(u, short)});
}

test "numbers: the server numbers new issues after a push, and never twice" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    const first = try alice.create("First");
    _ = try alice.create("Second");
    const pushed = try alice.push();
    try expectSuccess(pushed);
    try expectContains(pushed.stderr, try withHost(&s, "remote: {0s}#1 is issue "));
    try expectContains(pushed.stderr, try withHost(&s, "remote: {0s}#2 is issue "));

    // After a sync the client has them: <hostname>#2 names an issue, a
    // bare #2 none (a number always has its source).
    try expectSuccess(try alice.issue(&.{ "sync", "origin" }));
    const two = try alice.issue(&.{ "show", try withHost(&s, "{0s}#2") });
    try expectSuccess(two);
    try expectContains(two.stdout, try withHost(&s, "Numbers: {0s}#2\n"));
    try expectSuccess(try alice.issue(&.{ "show", try withHost(&s, "issuez:{0s}/p#2") }));
    try expectRefused(try alice.issue(&.{ "show", "#2" }), "issue '#2' not found");

    // A [host] in .gitissuez gives the server an alias, here and in what
    // the server says once the repository's HEAD has it.
    const config = try withHost(&s, "[host \"flow\"]\n    url = issuez:{0s}/p\n    alias = fc\n");
    var carol = try s.user("carol", carol_email, carol_fp);
    for ([_]*User{ &alice, &carol }) |u| {
        const path = try std.fmt.allocPrint(s.sb.arena(), "{s}/.gitissuez", .{u.dir});
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = config });
    }
    const fc = try alice.issue(&.{ "show", "fc#2" });
    try expectSuccess(fc);
    try expectContains(fc.stdout, "Numbers: fc#2\n");
    const head = try s.sb.run(&.{ "git", "-C", s.served, "symbolic-ref", "HEAD" });
    try expectSuccess(head);
    const branch = std.mem.trimEnd(u8, head.stdout, "\n");
    try expectSuccess(try carol.run(&.{ "git", "add", ".gitissuez" }));
    try expectSuccess(try carol.run(&.{ "git", "commit", "-q", "-m", "The server's alias" }));
    const spec = try std.fmt.allocPrint(s.sb.arena(), "HEAD:{s}", .{branch});
    try expectSuccess(try carol.run(&.{ "git", "push", "-q", "origin", spec }));

    // An edit made before the sync keeps the server's number in the merge.
    const third = try alice.create("Third");
    const numbered = try alice.issue(&.{ "sync", "origin" });
    try expectSuccess(numbered);
    try expectContains(numbered.stderr, "remote: fc#3 is issue ");
    try expectSuccess(try alice.issue(&.{ "comment", third, "-m", "Before the fetch" }));
    var bob = try s.user("bob", "bob@example.org", "SHA256:bob");
    try expectSuccess(try bob.issue(&.{ "sync", "origin" }));
    try expectSuccess(try bob.issue(&.{ "comment", third, "-m", "Meanwhile" }));
    try expectSuccess(try bob.issue(&.{ "sync", "origin" }));
    try expectSuccess(try alice.issue(&.{ "sync", "origin" }));
    const merged = try alice.issue(&.{ "show", third });
    try expectSuccess(merged);
    try expectContains(merged.stdout, "Numbers: fc#3\n");
    try expectContains(merged.stdout, "Meanwhile");

    // #3 goes, as a purge removes it: the next issue still gets #4.
    const ref = try issueRef(&alice, third);
    try expectSuccess(try s.sb.run(&.{ "git", "-C", s.served, "update-ref", "-d", ref }));
    try expectSuccess(try alice.run(&.{ "git", "update-ref", "-d", ref }));
    _ = try alice.create("Fourth");
    const fourth = try alice.push();
    try expectSuccess(fourth);
    try expectContains(fourth.stderr, "remote: fc#4 is issue ");

    // The server's number is the server's to give, even from an admin.
    const by_hand = try carol.create("By hand");
    const tree = try carol.run(&.{ "git", "hash-object", "-t", "tree", "-w", "/dev/null" });
    const hand_ref = try issueRef(&carol, by_hand);
    const claimed = try carol.run(&.{
        "git",                                                       "commit-tree",
        std.mem.trimEnd(u8, tree.stdout, "\n"),                      "-p",
        hand_ref,                                                    "-m",
        try withHost(&s, "Number\n\nProvider-ID: issuez:{0s}/p#10"),
    });
    try expectSuccess(claimed);
    const claimed_tip = std.mem.trimEnd(u8, claimed.stdout, "\n");
    try expectSuccess(try carol.run(&.{ "git", "update-ref", hand_ref, claimed_tip }));
    try expectRefused(try carol.push(), "the host gives its numbers");

    // X-Number, as clients before 0.8.0 wrote it, passes and does nothing:
    // the issue gets the server's number.
    const legacy = try carol.run(&.{
        "git",                                                      "commit-tree",
        std.mem.trimEnd(u8, tree.stdout, "\n"),                     "-p",
        try std.fmt.allocPrint(s.sb.arena(), "{s}~1", .{hand_ref}), "-m",
        "Number\n\nX-Number: 10",
    });
    try expectSuccess(legacy);
    const legacy_tip = std.mem.trimEnd(u8, legacy.stdout, "\n");
    try expectSuccess(try carol.run(&.{ "git", "update-ref", hand_ref, legacy_tip }));
    const passed = try carol.push();
    try expectSuccess(passed);
    try expectContains(passed.stderr, "remote: fc#5 is issue ");

    // A counter from before goes on: no number is given twice.
    try expectSuccess(try s.sb.run(&.{
        "git", "-C", s.served, "config", "issuez-host.nextNumber", "20",
    }));
    _ = try alice.create("Fifth");
    const fifth = try alice.push();
    try expectSuccess(fifth);
    try expectContains(fifth.stderr, "remote: fc#20 is issue ");
    const counter = try s.sb.run(&.{ "git", "-C", s.served, "config", "issuez-host.nextNumber" });
    try testing.expectEqualStrings("21\n", counter.stdout);

    // The number commit is the server's. (First and Second came in the
    // same second: either can be #1.)
    try alice.fetch();
    const shown = try alice.run(&.{
        "git", "log", "-1", "--format=%an <%ae>%n%B", try issueRef(&alice, first),
    });
    try expectSuccess(shown);
    try expectContains(shown.stdout, "issuez-host <issuez-host@invalid>\nNumber the issue #");
    try expectContains(shown.stdout, try withHost(&s, " on {0s}\n\nProvider-ID: issuez:{0s}/p#"));
}

test "numbers: ISSUEZ_HOST_NUMBERS=off turns them off, and on again goes on" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    _ = try alice.create("Numbered");
    try expectContains((try alice.push()).stderr, try withHost(&s, "remote: {0s}#1 is issue "));

    try alice.env.put("ISSUEZ_HOST_NUMBERS", "off");
    const quiet = try alice.create("Not numbered");
    const pushed = try alice.push();
    try expectSuccess(pushed);
    try expectLacks(pushed.stderr, "is issue");
    // Setup gives none either.
    try s.sb.env.put("ISSUEZ_HOST_NUMBERS", "off");
    const setup = [_][]const u8{ "--data", s.data, "setup" };
    try expectSuccess(try s.sb.tool(paths.issuez_host_exe, &setup));
    try alice.fetch();
    const shown = try alice.issue(&.{ "show", quiet });
    try expectSuccess(shown);
    try expectLacks(shown.stdout, "Numbers:");

    // A value that is neither: setup refuses it.
    try s.sb.env.put("ISSUEZ_HOST_NUMBERS", "maybe");
    const bad = try s.sb.tool(paths.issuez_host_exe, &setup);
    try testing.expectEqual(128, bad.code);
    try expectContains(bad.stderr, "ISSUEZ_HOST_NUMBERS is on or off");

    // On again: setup numbers what came in meanwhile, from the counter.
    try s.sb.env.put("ISSUEZ_HOST_NUMBERS", "on");
    try expectSuccess(try s.sb.tool(paths.issuez_host_exe, &setup));
    try alice.fetch();
    const again = try alice.issue(&.{ "show", quiet });
    try expectContains(again.stdout, try withHost(&s, "Numbers: {0s}#2\n"));
}

test "numbers: every repository, one from before the server too; repo number is gone" {
    var s = try Server.initWith(&oldHistory);
    defer s.deinit();
    // The repository was there before the server: setup numbered it.
    const setup = try s.sb.tool(paths.issuez_host_exe, &.{ "--data", s.data, "setup" });
    try expectSuccess(setup);
    try testing.expectEqualStrings("Ready: 1 repositories\n", setup.stdout);
    var carol = try s.user("carol", carol_email, carol_fp);
    try carol.fetch();
    const old = try carol.issue(&.{ "show", try withHost(&s, "{0s}#1") });
    try expectSuccess(old);
    try expectContains(old.stdout, "Old bug");
    _ = try carol.create("After");
    try expectContains((try carol.push()).stderr, try withHost(&s, "remote: {0s}#2 is issue "));
    try expectRefused(try carol.ssh("repo number p"), "repo takes list or delete");
}

test "numbers: an import is numbered, and keeps this server's numbers from a backup" {
    var s = try Server.init();
    defer s.deinit();
    var carol = try s.user("carol", carol_email, carol_fp);
    const push_to = struct {
        fn f(srv: *Server, u: *User, name: []const u8) !Sandbox.Output {
            const url = try std.fmt.allocPrint(srv.sb.arena(), "git@host:{s}", .{name});
            const argv = [_][]const u8{ "git", "push", "-q", url, "refs/issues/*:refs/issues/*" };
            return Sandbox.exec(srv.sb.arena(), srv.sb.repo, &argv, u.env);
        }
    }.f;

    // The issue had #5 here before, as a backup's history has it: it keeps
    // it, and the issue without one gets #6. A forge's number counts for
    // nothing here.
    const kept = try s.sb.tool(paths.git_issue_exe, &.{ "create", "Backed up" });
    try expectSuccess(kept);
    const id = std.mem.trimEnd(u8, kept.stdout["Created issue ".len..], "\n");
    const listed = try s.sb.run(&.{ "git", "for-each-ref", "--format=%(refname)", "refs/issues/" });
    const ref = std.mem.trimEnd(u8, listed.stdout, "\n");
    try testing.expect(std.mem.indexOf(u8, ref, id) != null);
    const tree = try s.sb.run(&.{ "git", "hash-object", "-t", "tree", "-w", "/dev/null" });
    const numbered = try s.sb.run(&.{
        "git",                                                           "commit-tree",
        std.mem.trimEnd(u8, tree.stdout, "\n"),                          "-p",
        ref,                                                             "-m",
        try withHost(&s, "Number\n\nProvider-ID: issuez:{0s}/backup#5"),
    });
    try expectSuccess(numbered);
    try s.sb.git(&.{ "update-ref", ref, std.mem.trimEnd(u8, numbered.stdout, "\n") });
    try expectSuccess(try s.sb.tool(paths.git_issue_exe, &.{ "create", "Forge's" }));
    const imported = try push_to(&s, &carol, "backup.git");
    try expectSuccess(imported);
    try expectContains(imported.stderr, try withHost(&s, "remote: {0s}#6 is issue "));
    try expectLacks(imported.stderr, "#5 is issue");
    try expectLacks(imported.stderr, "#7 is issue");
}

test "repository names work without .git" {
    var s = try Server.init();
    defer s.deinit();
    const a = s.sb.arena();
    var carol = try s.user("carol", carol_email, carol_fp);

    // Push-to-create with a bare name makes new.git.
    try expectSuccess(try s.sb.tool(paths.git_issue_exe, &.{ "create", "Old bug" }));
    const push = [_][]const u8{
        "git", "push", "-q", "git@host:new", "refs/issues/*:refs/issues/*",
    };
    const created = try Sandbox.exec(a, s.sb.repo, &push, carol.env);
    try expectSuccess(created);
    try expectContains(created.stderr, "Created new.git");

    // A clone without .git.
    const dir = try std.fmt.allocPrint(a, "{s}-bare-name", .{s.sb.repo});
    const clone = [_][]const u8{ "git", "clone", "-q", "git@host:p", dir };
    try expectSuccess(try Sandbox.exec(a, ".", &clone, carol.env));

    try expectRefused(try carol.ssh("repo delete new"), "--yes");
    try expectSuccess(try carol.ssh("repo delete new --yes"));
    try testing.expectEqualStrings("p.git\n", (try carol.ssh("repo list")).stdout);
}

test "banning an email bans the person; unbanning is one entry at a time" {
    var s = try Server.init();
    defer s.deinit();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    _ = try alice.create("Crash");
    try expectSuccess(try alice.push());
    try expectSuccess(try alice.ssh("emails add alice@home.example"));

    var carol = try s.user("carol", carol_email, carol_fp);
    const banned = try carol.ssh("admin ban alice@example.org");
    try expectSuccess(banned);
    try testing.expectEqualStrings(
        "Banned ID 2: ssh:SHA256:alice, mail:alice@example.org, " ++
            "mail:alice@home.example.\n",
        banned.stdout,
    );
    // The key is out, and so is the other email.
    try expectRefused(try alice.ssh("whoami"), "this key is banned");
    var other = try s.user("other", "alice@home.example", "SHA256:aliceNew");
    _ = try other.create("Back again");
    try expectRefused(try other.push(), "alice@home.example is banned");

    // The key comes back alone, with no ID; the emails stay banned.
    try expectSuccess(try carol.ssh("admin unban SHA256:alice"));
    try expectContains((try alice.ssh("whoami")).stdout, "has no ID yet");
    _ = try alice.create("Still me");
    try expectRefused(try alice.push(), "alice@example.org is banned");
}

// ── Attachments: git-lfs's SSH transfer ───────────────────────────────────
//
// Without git-lfs: a fixed conversation of pkt-lines goes to the fake ssh's
// stdin, and the replies come back on stdout.

/// A pkt-line with `text` and an LF; `data` is sent as is.
fn pkt(
    out: *std.ArrayList(u8),
    a: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const line = try std.fmt.allocPrint(a, fmt ++ "\n", args);
    try out.print(a, "{x:0>4}{s}", .{ line.len + 4, line });
}

fn pktData(out: *std.ArrayList(u8), a: std.mem.Allocator, data: []const u8) !void {
    try out.print(a, "{x:0>4}{s}", .{ data.len + 4, data });
}

/// `git-lfs-transfer <repo> <op>` as `u`, with `requests` on stdin.
fn lfsTransfer(u: *User, repo: []const u8, op: []const u8, requests: []const u8) !Sandbox.Output {
    const a = u.server.sb.arena();
    const input = try std.fmt.allocPrint(a, "{s}-lfs-input", .{u.dir});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = input, .data = requests });
    const line = u.env.get("GIT_SSH_COMMAND").?;
    const command = try std.fmt.allocPrint(
        a,
        "exec {s} git@host 'git-lfs-transfer {s} {s}' < '{s}'",
        .{ line, repo, op, input },
    );
    return u.run(&.{ "sh", "-c", command });
}

fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// version, batch, put-object, verify-object and quit for `data`.
fn uploadRequests(a: std.mem.Allocator, data: []const u8) ![]const u8 {
    const oid = sha256Hex(data);
    var q: std.ArrayList(u8) = .empty;
    try pkt(&q, a, "version 1", .{});
    try q.appendSlice(a, "0000");
    try pkt(&q, a, "batch", .{});
    try pkt(&q, a, "transfer=ssh", .{});
    try pkt(&q, a, "hash-algo=sha256", .{});
    try q.appendSlice(a, "0001");
    try pkt(&q, a, "{s} {d}", .{ &oid, data.len });
    try q.appendSlice(a, "0000");
    try pkt(&q, a, "put-object {s}", .{&oid});
    try pkt(&q, a, "size={d}", .{data.len});
    try q.appendSlice(a, "0001");
    try pktData(&q, a, data);
    try q.appendSlice(a, "0000");
    try pkt(&q, a, "verify-object {s}", .{&oid});
    try pkt(&q, a, "size={d}", .{data.len});
    try q.appendSlice(a, "0000");
    try pkt(&q, a, "quit", .{});
    try q.appendSlice(a, "0000");
    return q.items;
}

test "attachments: upload with an ID, download for anyone, pushes need the bytes" {
    var s = try Server.init();
    defer s.deinit();
    const a = s.sb.arena();
    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    const id = try alice.create("Crash");
    try expectSuccess(try alice.push());

    const image = "not really a png, and nobody checks";
    const oid = sha256Hex(image);

    // By default a key without an ID may upload: a first git issue sync
    // uploads before its push registers the key.
    var eve = try s.user("eve", "eve@example.org", "SHA256:eve");
    const before = try lfsTransfer(&eve, "p.git", "upload", try uploadRequests(a, "eve's"));
    try expectSuccess(before);
    try expectContains(before.stdout, "upload\n");

    // A policy without `anonymous allow attachments` refuses it, inside the
    // protocol, so git-lfs shows why.
    var carol = try s.user("carol", carol_email, carol_fp);
    try setPolicy(&carol, "admin mail:" ++ carol_email ++ "\nanonymous allow register\n");
    const refused = try lfsTransfer(&eve, "p.git", "upload", try uploadRequests(a, image));
    try expectSuccess(refused);
    try expectContains(refused.stdout, "status 403");
    try expectContains(refused.stdout, "a key without an ID can't upload attachments here");

    // A push whose attachment has no bytes on the server is refused. The
    // commit goes on the server's tip, which has the issue's number.
    try alice.fetch();
    const tip = std.mem.trimEnd(u8, (try alice.run(&.{
        "git", "rev-parse", try std.fmt.allocPrint(a, "refs/issues/{s}", .{try fullId(&alice, id)}),
    })).stdout, "\n");
    const msg = try std.fmt.allocPrint(
        a,
        "Screenshot\n\nX-Attachment: 5b0c4e0e-2b8a-4f5e-9d39-6c1c1f0f2a77 " ++
            "image/png {d} sha256:{s} shot.png\n",
        .{ image.len, &oid },
    );
    const empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
    const commit = std.mem.trimEnd(u8, (try alice.run(&.{
        "git", "commit-tree", empty_tree, "-p", tip, "-m", msg,
    })).stdout, "\n");
    const ref = try std.fmt.allocPrint(a, "refs/issues/{s}", .{try fullId(&alice, id)});
    try expectSuccess(try alice.run(&.{ "git", "update-ref", ref, commit }));
    try expectRefused(try alice.push(), "the bytes of attachment shot.png");

    // Alice uploads them; then the push goes through.
    const up = try lfsTransfer(&alice, "p.git", "upload", try uploadRequests(a, image));
    try expectSuccess(up);
    const action = try std.fmt.allocPrint(a, "{s} {d} upload\n", .{ &oid, image.len });
    try expectContains(up.stdout, action);
    const stored = try std.fmt.allocPrint(
        a,
        "{s}/lfs/objects/{s}/{s}/{s}",
        .{ s.served, oid[0..2], oid[2..4], &oid },
    );
    try testing.expectEqualStrings(
        image,
        try std.Io.Dir.cwd().readFileAlloc(testing.io, stored, a, .limited(1024)),
    );
    try expectSuccess(try alice.push());

    // Anyone downloads, even without an ID.
    var q: std.ArrayList(u8) = .empty;
    try pkt(&q, a, "get-object {s}", .{&oid});
    try pkt(&q, a, "size={d}", .{image.len});
    try q.appendSlice(a, "0000");
    try pkt(&q, a, "quit", .{});
    try q.appendSlice(a, "0000");
    const down = try lfsTransfer(&eve, "p", "download", q.items);
    try expectSuccess(down);
    try expectContains(down.stdout, image);
}

/// The full ID of an issue from its short one.
fn fullId(u: *User, short: []const u8) ![]const u8 {
    const list = [_][]const u8{
        "git", "for-each-ref", "--format=%(refname:lstrip=2)", "refs/issues/",
    };
    const out = try u.run(&list);
    var it = std.mem.tokenizeScalar(u8, out.stdout, '\n');
    while (it.next()) |name| if (std.mem.startsWith(u8, name, short)) return name;
    return error.TestUnexpectedResult;
}

test "attachments with git-lfs: git issue sync uploads, another clone downloads" {
    var s = try Server.init();
    defer s.deinit();
    const a = s.sb.arena();
    const lfs = try s.sb.run(&.{ "git", "lfs", "version" });
    if (lfs.code != 0) return error.SkipZigTest;

    // A 1x1 PNG.
    const png = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48,
        0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00,
        0x00, 0x1f, 0x15, 0xc4, 0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78,
        0xda, 0x63, 0x64, 0x60, 0xf8, 0x5f, 0x0f, 0x00, 0x02, 0x87, 0x01, 0x80, 0xeb, 0x47,
        0xba, 0x92, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    };
    const shot = try std.fmt.allocPrint(a, "{s}-shot.png", .{s.sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = shot, .data = &png });

    var alice = try s.user("alice", "alice@example.org", "SHA256:alice");
    const id = try alice.create("With a screenshot");
    try expectSuccess(try alice.issue(&.{ "attach", "add", id, shot }));
    try expectSuccess(try alice.issue(&.{ "sync", "origin" }));

    var bob = try s.user("bob", "bob@example.org", "SHA256:bob");
    try expectSuccess(try bob.issue(&.{ "sync", "origin" }));
    const listed = try bob.issue(&.{ "attach", "ls", id });
    try expectSuccess(listed);
    var words = std.mem.tokenizeAny(u8, listed.stdout, " \t\n");
    const att = words.next() orelse return error.TestUnexpectedResult;
    const got = try bob.issue(&.{ "attach", "cat", id, att });
    try expectSuccess(got);
    try testing.expectEqualSlices(u8, &png, got.stdout);

    // A policy that wants an ID first: git-lfs shows the server's reason,
    // rather than falling back to HTTP and losing it.
    var carol = try s.user("carol", carol_email, carol_fp);
    try setPolicy(&carol, "admin mail:" ++ carol_email ++ "\nanonymous allow register\n");
    var dave = try s.user("dave", "dave@example.org", "SHA256:dave");
    const dave_id = try dave.create("Mine, with a picture");
    try expectSuccess(try dave.issue(&.{ "attach", "add", dave_id, shot }));
    const refused = try dave.issue(&.{ "sync", "origin" });
    try expectRefused(refused, "a key without an ID can't upload attachments here");
    // Not the hint for a server without LFS: this one answered.
    try expectContains(refused.stderr, "nothing was pushed: the server refused them");
}

/// `u`, an admin, pushes `text` as the repository's policy.
fn setPolicy(u: *User, text: []const u8) !void {
    const fetch = [_][]const u8{ "git", "fetch", "-q", "origin", "refs/meta/public-policy" };
    try expectSuccess(try u.run(&fetch));
    try expectSuccess(try u.run(&.{ "git", "checkout", "-q", "FETCH_HEAD" }));
    const path = try std.fmt.allocPrint(u.server.sb.arena(), "{s}/policy", .{u.dir});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = text });
    try expectSuccess(try u.run(&.{ "git", "commit", "-q", "-am", "Policy" }));
    const push = [_][]const u8{ "git", "push", "-q", "origin", "HEAD:refs/meta/public-policy" };
    try expectSuccess(try u.run(&push));
}
