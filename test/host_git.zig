//! `issuez-host` against real git: users clone and push through a fake
//! ssh that runs the real forced command (`issuez-host shell`), which runs
//! git, which runs the real pre-receive hook. Issues come from the real
//! `git-issue`. The binaries' paths come in through the `paths` module.

const std = @import("std");
const testing = std.testing;
const paths = @import("paths");
const Sandbox = @import("sandbox.zig");

const expectSuccess = Sandbox.expectSuccess;

/// The server's data directory, users and their clones.
const Server = struct {
    sb: Sandbox,
    data: []const u8,
    registry: []const u8,
    served: []const u8,
    fake_ssh: []const u8,

    /// Carol is ID 1 and the repository's admin. Nobody else is listed.
    fn init() !Server {
        var sb = try Sandbox.init(.{});
        errdefer sb.deinit();
        const a = sb.arena();
        const root = std.fs.path.dirname(sb.repo).?;
        const data = try std.fmt.allocPrint(a, "{s}/data", .{root});
        const registry = try std.fmt.allocPrint(a, "{s}/registry.git", .{data});
        const served = try std.fmt.allocPrint(a, "{s}/repos/p.git", .{data});
        const host = try sb.exe(paths.issuez_host_exe);

        // registry.git and the repository's policy, before the hook.
        try sb.git(&.{ "init", "-q", "--bare", registry });
        try sb.git(&.{ "init", "-q", "--bare", served });
        try commitFiles(&sb, registry, "refs/heads/main", &.{
            .{ "registry", "next 2\n1 ssh:SHA256:carol\n1 mail:carol@example.org primary\n" },
            .{ "policy", "admin mail:carol@example.org\n" },
        });
        try commitFiles(&sb, served, "refs/meta/public-policy", &.{
            .{ "policy", "admin mail:carol@example.org\n" },
        });

        // The hook, as the container installs it.
        const hooks = try std.fmt.allocPrint(a, "{s}/hooks", .{data});
        try std.Io.Dir.cwd().createDirPath(testing.io, hooks);
        const link = try std.fmt.allocPrint(a, "{s}/pre-receive", .{hooks});
        try expectSuccess(try sb.runIn(root, &.{ "ln", "-s", host, link }));
        try sb.git(&.{ "-C", served, "config", "core.hooksPath", hooks });

        // ssh <fingerprint> [options] <host> <command>, as sshd would run
        // the forced command: a bare environment and SSH_ORIGINAL_COMMAND.
        const fake_ssh = try std.fmt.allocPrint(a, "{s}/fake-ssh", .{root});
        const script = try std.fmt.allocPrint(a,
            \\#!/bin/sh
            \\fp=$1; shift
            \\while [ $# -gt 2 ]; do shift; done
            \\exec env -i PATH="$PATH" SSH_ORIGINAL_COMMAND="$2" \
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

    fn push(u: *User) !Sandbox.Output {
        return u.run(&.{ "git", "push", "-q", "origin", "refs/issues/*:refs/issues/*" });
    }

    fn fetch(u: *User) !void {
        const spec = "+refs/issues/*:refs/issues/*";
        try expectSuccess(try u.run(&.{ "git", "fetch", "-q", "origin", spec }));
    }
};

/// One commit with `files` at `ref` of the bare repository `repo`.
fn commitFiles(
    sb: *Sandbox,
    repo: []const u8,
    ref: []const u8,
    files: []const struct { []const u8, []const u8 },
) !void {
    const a = sb.arena();
    const work = try std.fmt.allocPrint(a, "{s}-work-{d}", .{ repo, files.len });
    try sb.git(&.{ "init", "-q", work });
    for (files) |f| {
        const path = try std.fs.path.join(a, &.{ work, f[0] });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = f[1] });
    }
    try expectSuccess(try sb.runIn(work, &.{ "git", "add", "." }));
    try expectSuccess(try sb.runIn(work, &.{ "git", "commit", "-q", "-m", "Set up" }));
    const spec = try std.fmt.allocPrint(a, "HEAD:{s}", .{ref});
    try expectSuccess(try sb.runIn(work, &.{ "git", "push", "-q", repo, spec }));
}

fn expectRefused(out: Sandbox.Output, why: []const u8) !void {
    if (out.code == 0 or std.mem.indexOf(u8, out.stderr, why) == null) {
        std.debug.print("expected a refusal with '{s}', got ({d}): {s}\n", .{
            why, out.code, out.stderr,
        });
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
    try expectRefused(try mallory.push(), "alice@example.org belongs to another user");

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
    try expectRefused(
        try alice.push(),
        "alice@home.example isn't one of your emails. " ++
            "Add it with: ssh git@<host> emails add alice@home.example",
    );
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

    var carol = try s.user("carol", "carol@example.org", "SHA256:carol");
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

    var carol = try s.user("carol", "carol@example.org", "SHA256:carol");
    try expectSuccess(try carol.run(&.{ "git", "commit", "-q", "--allow-empty", "-m", "code" }));
    try expectSuccess(try carol.run(&.{ "git", "push", "-q", "origin", "HEAD:refs/heads/main" }));
}
