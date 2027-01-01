//! The forge commands over HTTP, end to end: the binary against a
//! loopback server that plays GitHub, with the token store in the sandbox.

const std = @import("std");
const testing = std.testing;
const paths = @import("paths");
const issuez = @import("issuez");
const Sandbox = @import("sandbox.zig");

const TestServer = issuez.import.http.TestServer;

const octo = "{\"login\":\"octo\"}";

fn sh(sb: *Sandbox, script: []const u8) !Sandbox.Output {
    return sb.run(&.{ "sh", "-c", script });
}

/// No token or forge login of the machine's, and every API at `server`.
fn isolate(sb: *Sandbox, server: *const TestServer) !void {
    const a = sb.arena();
    for ([_][]const u8{
        "GH_TOKEN",    "GITHUB_TOKEN",  "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN",
        "GITEA_TOKEN", "FORGEJO_TOKEN", "GITEA_INSTANCE_URL",  "GITEA_CLI_HOST",
    }) |name| _ = sb.env.swapRemove(name);
    try sb.env.put("GIT_ISSUE_API_URL", try server.origin(a));
    try sb.git(&.{ "config", "issue.gh", "/nonexistent/gh" });
    try sb.git(&.{ "config", "issue.gt", "/nonexistent/gt" });
}

test "auth login, token, status, logout" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const a = sb.arena();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{
            .target = "/user",
            .authorization = "Bearer good",
            .body = octo,
            .headers = &.{.{ .name = "X-OAuth-Scopes", .value = "repo, workflow" }},
        },
        .{
            .target = "/user",
            .authorization = "Bearer weak",
            .body = octo,
            .headers = &.{.{ .name = "X-OAuth-Scopes", .value = "gist" }},
        },
        .{ .target = "/user", .status = 401, .body = "{\"message\":\"Bad credentials\"}" },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();

    try isolate(&sb, &server);
    const creds = try std.fmt.allocPrint(a, "{s}/creds/credentials.zon", .{sb.env.get("HOME").?});
    try sb.env.put("GIT_ISSUE_CREDENTIALS", creds);
    const exe = try sb.exe(paths.git_issue_exe);
    const cmd = struct {
        fn f(ar: std.mem.Allocator, e: []const u8, rest: []const u8) ![]const u8 {
            return std.fmt.allocPrint(ar, "'{s}' auth {s}", .{ e, rest });
        }
    }.f;

    var out = try sh(&sb, try std.fmt.allocPrint(a, "printf bad | {s}", .{
        try cmd(a, exe, "login --host github.com --with-token"),
    }));
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "refused the token") != null);

    out = try sh(&sb, try std.fmt.allocPrint(a, "printf weak | {s}", .{
        try cmd(a, exe, "login --host github.com --with-token"),
    }));
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "lacks the scope repo") != null);

    out = try sh(&sb, try std.fmt.allocPrint(a, "printf 'good\\n' | {s}", .{
        try cmd(a, exe, "login --host github.com --with-token"),
    }));
    try testing.expectEqual(@as(u8, 0), out.code);
    try testing.expect(std.mem.find(u8, out.stdout, "Signed in to github.com as octo") != null);

    out = try sb.run(&.{ exe, "auth", "token", "--host", "github.com" });
    try testing.expectEqual(@as(u8, 0), out.code);
    try testing.expectEqualStrings("good\n", out.stdout);

    out = try sb.run(&.{ exe, "auth", "status", "--host", "github.com" });
    try testing.expectEqual(@as(u8, 0), out.code);
    try testing.expect(std.mem.find(u8, out.stdout, "account: octo") != null);
    try testing.expect(std.mem.find(u8, out.stdout, "repo, workflow") != null);
    try testing.expect(std.mem.find(u8, out.stdout, creds) != null);

    // The environment wins over the saved token.
    try sb.env.put("GH_TOKEN", "weak");
    out = try sb.run(&.{ exe, "auth", "token", "--host", "github.com" });
    try testing.expectEqualStrings("weak\n", out.stdout);
    out = try sb.run(&.{ exe, "auth", "status", "--host", "github.com" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stdout, "GH_TOKEN") != null);
    try testing.expect(std.mem.find(u8, out.stdout, "missing the scope repo") != null);
    _ = sb.env.swapRemove("GH_TOKEN");

    out = try sb.run(&.{ exe, "auth", "logout", "--host", "github.com" });
    try testing.expectEqual(@as(u8, 0), out.code);
    out = try sb.run(&.{ exe, "auth", "token", "--host", "github.com" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "git issue auth login") != null);
    out = try sb.run(&.{ exe, "auth", "logout", "--host", "github.com" });
    try testing.expectEqual(@as(u8, 1), out.code);

    // No --host: the primary mirror's, once trusted here.
    try Sandbox.expectSuccess(try sb.run(&.{
        exe, "mirror", "add", "https://codeberg.org/octo/demo", "--primary",
    }));
    out = try sb.run(&.{ exe, "auth", "token" });
    try testing.expect(std.mem.find(u8, out.stderr, "no token for codeberg.org") != null);
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "trust", "--off", "--all" }));
    out = try sb.run(&.{ exe, "auth", "token" });
    try testing.expect(std.mem.find(u8, out.stderr, "no token for github.com") != null);
}

test "import over HTTP, with the token from the environment" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{
            .target = "/repos/octo/demo",
            .authorization = "Bearer tok",
            .body = "{\"id\":1,\"private\":false,\"has_issues\":true}",
        },
        .{
            .target = "/repos/octo/demo/issues?state=open&per_page=100&sort=created&direction=asc",
            .authorization = "Bearer tok",
            .body =
            \\[{"number":7,"title":"Over HTTP","user":{"login":"octo","id":1},
            \\"labels":[{"name":"bug"}],"state":"open","assignees":[],"comments":0,
            \\"created_at":"2024-01-01T10:00:00Z","updated_at":"2024-01-01T10:00:00Z",
            \\"body":"Fetched with std.http."}]
            ,
        },
        .{ .target = "/users/octo", .authorization = "Bearer tok", .body = octo },
        .{ .target = "/repos/octo/demo/issues/7/comments?per_page=100", .body = "[]" },
        .{ .target = "/repos/octo/demo", .status = 401, .body = "{\"message\":\"Bad\"}" },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    try isolate(&sb, &server);
    const exe = try sb.exe(paths.git_issue_exe);

    // No token: anonymous HTTP, refused.
    var out = try sb.run(&.{ exe, "import", "github:octo/demo" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "GH_TOKEN") != null);

    try sb.env.put("GH_TOKEN", "tok");
    out = try sb.run(&.{ exe, "import", "github:octo/demo" });
    if (out.code != 0) std.debug.print("{s}\n", .{out.stderr});
    try testing.expectEqual(@as(u8, 0), out.code);
    out = try sb.run(&.{ exe, "ls" });
    try testing.expect(std.mem.find(u8, out.stdout, "Over HTTP") != null);
    // The same repository by its web URL, or with its host: nothing new.
    for ([_][]const u8{ "https://github.com/octo/demo", "github:github.com/octo/demo" }) |at| {
        out = try sb.run(&.{ exe, "import", at, "--dry-run" });
        try Sandbox.expectSuccess(out);
        try testing.expect(std.mem.find(u8, out.stdout, "Would import 0 issues") != null);
    }

    // `cli` names gh, which isn't there.
    out = try sb.run(&.{ exe, "import", "github:octo/demo", "--transport", "cli" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "not found") != null);
    try sb.git(&.{ "config", "issue.transport", "bogus" });
    out = try sb.run(&.{ exe, "import", "github:octo/demo" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "auto, http or cli") != null);
}

test "sync without push access: told how, then sends to the forge as you" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const a = sb.arena();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{
            .target = "/repos/octo/demo",
            .authorization = "Bearer tok",
            .body = "{\"id\":1,\"private\":false,\"permissions\":{\"push\":false}}",
        },
        .{
            .target = "/user",
            .authorization = "Bearer tok",
            .body = "{\"login\":\"ada\",\"id\":7}",
        },
        .{
            .target = "/repos/octo/demo/issues?state=all&creator=ada",
            .prefix = true,
            .authorization = "Bearer tok",
            .body = "[]",
        },
        .{
            .method = .POST,
            .target = "/repos/octo/demo/issues",
            .authorization = "Bearer tok",
            .status = 201,
            .body = "{\"number\":5,\"id\":55,\"updated_at\":\"2026-01-01T10:00:00Z\"}",
        },
        .{
            .method = .POST,
            .target = "/repos/octo/demo/issues/5/comments",
            .authorization = "Bearer tok",
            .status = 201,
            .body = "{\"id\":77,\"updated_at\":\"2026-01-01T10:00:01Z\"}",
        },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    try isolate(&sb, &server);
    try sb.env.put("GH_TOKEN", "tok");
    const exe = try sb.exe(paths.git_issue_exe);

    // A hub that refuses every push.
    const hub = try sb.originHub();
    const hook = try std.fmt.allocPrint(a, "{s}/hooks/pre-receive", .{hub});
    const refuse = "#!/bin/sh\nexit 1\n";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = hook, .data = refuse });
    try Sandbox.expectSuccess(try sb.run(&.{ "chmod", "+x", hook }));
    const cfg = try std.fmt.allocPrint(a, "{s}/.gitissuez", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = cfg,
        .data = "[mirrors]\n\tprimary = github\n[mirror \"github\"]\n\turl = github:octo/demo\n" ++
            "[mirror \"cb\"]\n\turl = forgejo:codeberg.org/octo/demo\n",
    });
    // Sending goes only to a primary mirror trusted here; trusted, a
    // sync outside CI still doesn't run it (issue.mirrorOnSync). Only
    // your own writes go, so another mirror, maybe private, is no
    // reason not to.
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "trust", "github" }));

    var out = try sb.run(&.{ exe, "create", "Mine", "-m", "Details." });
    try Sandbox.expectSuccess(out);
    const short = std.mem.trim(u8, out.stdout["Created issue ".len..], " \t\r\n");
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "comment", short, "-m", "And more" }));

    // No terminal to ask on: it says what to set.
    out = try sb.run(&.{ exe, "sync", "origin" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "git config issue.origin.send true") != null);
    try testing.expect(std.mem.find(u8, out.stderr, "as @ada") != null);

    // --no-send: the refused push, and nothing sent.
    try sb.git(&.{ "config", "issue.origin.send", "true" });
    out = try sb.run(&.{ exe, "sync", "--no-send", "origin" });
    try testing.expectEqual(@as(u8, 1), out.code);
    out = try sb.run(&.{ exe, "push", "--no-send", "origin" });
    try testing.expectEqual(@as(u8, 1), out.code);
    for (server.seen.items) |x| try testing.expect(x.method != .POST);
    // Without a token: --json names the forge to sign in to, and why.
    _ = sb.env.swapRemove("GH_TOKEN");
    out = try sb.run(&.{ exe, "sync", "--json", "--no-mirror", "origin" });
    try testing.expectEqual(@as(u8, 1), out.code);
    const failed = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expectEqualStrings("send", failed.object.get("failed_phase").?.string);
    const wanted = failed.object.get("sign_in").?.object;
    try testing.expectEqualStrings("github.com", wanted.get("host").?.string);
    try testing.expectEqualStrings("send", wanted.get("for").?.string);
    const problem = failed.object.get("problem").?.string;
    try testing.expect(std.mem.startsWith(u8, problem, "sending to GitHub takes your token"));
    try sb.env.put("GH_TOKEN", "tok");

    // A dry run says what would go.
    out = try sb.run(&.{ exe, "sync", "--dry-run", "origin" });
    try Sandbox.expectSuccess(out);
    const would = "Would send 1 issue, 1 comment to octo/demo as you";
    try testing.expect(std.mem.find(u8, out.stdout, would) != null);
    for (server.seen.items) |x| try testing.expect(x.method != .POST);

    out = try sb.run(&.{ exe, "sync", "origin" });
    if (out.code != 0) std.debug.print("{s}\n{s}\n", .{ out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 0), out.code);
    const said = "Sent to octo/demo as @ada: 1 issue, 1 comment";
    try testing.expect(std.mem.find(u8, out.stdout, said) != null);
    var posts: usize = 0;
    for (server.seen.items) |s| if (s.method == .POST) {
        posts += 1;
        try testing.expect(std.mem.find(u8, s.body, "<!-- git-issue:") != null);
    };
    try testing.expectEqual(@as(usize, 2), posts);

    // Sent once: the next sync sends nothing.
    out = try sb.run(&.{ exe, "sync", "origin" });
    try testing.expectEqual(@as(u8, 0), out.code);
    try testing.expect(std.mem.find(u8, out.stdout, "Sent to") == null);
    posts = 0;
    for (server.seen.items) |s| posts += @intFromBool(s.method == .POST);
    try testing.expectEqual(@as(usize, 2), posts);

    // Sent, not mirrored back yet: ls and show say so.
    out = try sb.run(&.{ exe, "ls" });
    try testing.expect(std.mem.find(u8, out.stdout, "waiting for octo/demo") != null);
    out = try sb.run(&.{ exe, "show", short });
    try testing.expect(std.mem.find(u8, out.stdout, "Waiting: sent to octo/demo") != null);
    try testing.expect(std.mem.find(u8, out.stdout, "(waiting: sent, not mirrored yet)") != null);
    out = try sb.run(&.{ exe, "ls", "--json" });
    const waits = std.mem.find(u8, out.stdout, "\"waiting\"") orelse return error.NoWaiting;
    try testing.expect(std.mem.find(u8, out.stdout[waits..], "octo/demo") != null);

    // What GitHub wouldn't take from ada fails at once; --local keeps it here.
    out = try sb.run(&.{ exe, "edit", short, "--add-label", "bug" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "--local") != null);
    out = try sb.run(&.{ exe, "edit", short, "--add-label", "bug", "--local" });
    try Sandbox.expectSuccess(out);
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Not for the forge", "--local" }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "origin" }));
    posts = 0;
    for (server.seen.items) |s| posts += @intFromBool(s.method == .POST);
    try testing.expectEqual(@as(usize, 2), posts);

    // --no-mirror runs no mirror, and still sends in place of the push.
    out = try sb.run(&.{ exe, "sync", "--json", "--no-mirror", "origin" });
    try Sandbox.expectSuccess(out);
    var sent = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expect(sent.object.get("failed_phase").? == .null);
    try testing.expect(sent.object.get("delivery").? == .object);
    // --no-send: the git push, not contributor delivery.
    out = try sb.run(&.{ exe, "sync", "--json", "--no-send", "origin" });
    try testing.expect(out.code != 0);
    sent = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expectEqualStrings("push", sent.object.get("failed_phase").?.string);
    try testing.expectEqual(@as(i64, out.code), sent.object.get("exit_code").?.integer);
    try testing.expect(sent.object.get("delivery").? == .null);
}

test "sync with push access: as you before the push, with a token you saved" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const a = sb.arena();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{
            .target = "/repos/octo/demo",
            .authorization = "Bearer tok",
            .body = "{\"id\":1,\"private\":false,\"permissions\":{\"push\":true}}",
        },
        .{
            .target = "/user",
            .authorization = "Bearer tok",
            .body = "{\"login\":\"ada\",\"id\":7}",
            .headers = &.{.{ .name = "X-OAuth-Scopes", .value = "repo" }},
        },
        .{
            .target = "/repos/octo/demo/issues?state=all&creator=ada",
            .prefix = true,
            .authorization = "Bearer tok",
            .body = "[]",
        },
        .{
            .method = .POST,
            .target = "/repos/octo/demo/issues",
            .authorization = "Bearer tok",
            .status = 201,
            .body = "{\"number\":5,\"id\":55,\"updated_at\":\"2026-01-01T10:00:00Z\"}",
            .once = true,
        },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    try isolate(&sb, &server);
    const exe = try sb.exe(paths.git_issue_exe);
    _ = try sb.originHub();
    const cfg = try std.fmt.allocPrint(a, "{s}/.gitissuez", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = cfg,
        .data = "[mirrors]\n\tprimary = github\n[mirror \"github\"]\n\turl = github:octo/demo\n",
    });
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "trust", "github" }));
    const posts = struct {
        fn count(srv: *const TestServer) usize {
            var n: usize = 0;
            for (srv.seen.items) |x| n += @intFromBool(x.method == .POST);
            return n;
        }
    }.count;

    // The environment's token is a bot's in CI: not taken; pushed.
    try sb.env.put("GH_TOKEN", "tok");
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "First", "-m", "One." }));
    var out = try sb.run(&.{ exe, "sync", "origin" });
    try Sandbox.expectSuccess(out);
    try testing.expectEqual(@as(usize, 0), posts(&server));
    // Not in CI either: a note says what a saved token would do.
    if (sb.env.get("CI") == null) {
        try testing.expect(std.mem.find(u8, out.stderr, "not posting to GitHub as you") != null);
        try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Also", "-m", "One more." }));
        out = try sb.run(&.{ exe, "sync", "--json", "origin" });
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
        const for_ = v.object.get("sign_in").?.object.get("for").?.string;
        try testing.expectEqualStrings("as_you", for_);
        // Every issue as the remote has it: nothing would go, no note.
        out = try sb.run(&.{ exe, "sync", "origin" });
        try Sandbox.expectSuccess(out);
        try testing.expect(std.mem.find(u8, out.stderr, "not posting to GitHub as you") == null);
    }
    _ = sb.env.swapRemove("GH_TOKEN");

    // A token you saved: --no-send and issue.origin.send false send none.
    const creds = try std.fmt.allocPrint(a, "{s}/creds/credentials.zon", .{sb.env.get("HOME").?});
    try sb.env.put("GIT_ISSUE_CREDENTIALS", creds);
    out = try sh(&sb, try std.fmt.allocPrint(a, "printf 'tok\\n' | '{s}' auth login " ++
        "--host github.com --with-token", .{exe}));
    try Sandbox.expectSuccess(out);
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Second", "-m", "Two." }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "push", "--no-send", "origin" }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Third", "-m", "Three." }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "--no-send", "origin" }));
    try sb.git(&.{ "config", "issue.origin.send", "false" });
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Fourth", "-m", "Four." }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "origin" }));
    try testing.expectEqual(@as(usize, 0), posts(&server));
    try sb.git(&.{ "config", "--unset", "issue.origin.send" });

    // Pushed already: the hub's mirror posts those. A new one goes as
    // you, also with --no-mirror, and the push hands over its link.
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Fifth", "-m", "Five." }));
    out = try sb.run(&.{ exe, "sync", "--dry-run", "origin" });
    try Sandbox.expectSuccess(out);
    const would = "Would send 1 issue, 0 comments to octo/demo as you";
    try testing.expect(std.mem.find(u8, out.stdout, would) != null);
    try testing.expectEqual(@as(usize, 0), posts(&server));
    out = try sb.run(&.{ exe, "sync", "--no-mirror", "origin" });
    if (out.code != 0) std.debug.print("{s}\n{s}\n", .{ out.stdout, out.stderr });
    try Sandbox.expectSuccess(out);
    try testing.expect(std.mem.find(u8, out.stdout, "Sent to octo/demo as @ada: 1 issue") != null);
    try testing.expect(std.mem.find(u8, out.stdout, "Pushed 1 issue(s) to origin") != null);
    try testing.expectEqual(@as(usize, 1), posts(&server));
    out = try sb.run(&.{ exe, "ls", "--json" });
    try testing.expect(std.mem.find(u8, out.stdout, "github:octo/demo#5") != null or
        std.mem.find(u8, out.stdout, "octo/demo/issues/5") != null);
    // Sent once.
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "origin" }));
    try testing.expectEqual(@as(usize, 1), posts(&server));
}

test "provider sync filters new imports, defaulting to open" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{ .target = "/repos/octo/demo", .body = "{\"private\":false}" },
        .{ .target = "/user", .body = "{\"login\":\"ada\",\"id\":7}" },
        .{
            .target = "/repos/octo/demo/issues/1",
            .body =
            \\{"number":1,"title":"Open one","state":"open","user":{"login":"ada"},
            \\ "created_at":"2026-01-01T10:00:00Z"}
            ,
        },
        .{
            .target = "/repos/octo/demo/issues/2",
            .body =
            \\{"number":2,"title":"Closed two","state":"closed","user":{"login":"ada"},
            \\ "created_at":"2026-01-01T10:00:00Z"}
            ,
        },
        .{
            .target = "/repos/octo/demo/issues?state=all&per_page=100",
            .prefix = true,
            .body =
            \\[{"number":1,"title":"Open one","state":"open","user":{"login":"ada"},
            \\  "created_at":"2026-01-01T10:00:00Z"},
            \\ {"number":2,"title":"Closed two","state":"closed","user":{"login":"ada"},
            \\  "created_at":"2026-01-01T10:00:00Z"}]
            ,
        },
        .{ .target = "/repos/octo/demo/", .prefix = true, .body = "[]" },
        .{
            .method = .POST,
            .target = "/graphql",
            .body = "{\"data\":{\"repository\":{\"issues\":{\"nodes\":[]," ++
                "\"pageInfo\":{\"hasNextPage\":false}}}}}",
        },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    try isolate(&sb, &server);
    const exe = try sb.exe(paths.git_issue_exe);
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "github:octo/demo" }));
    const first = try sb.run(&.{ exe, "ls", "-a" });
    try testing.expect(std.mem.find(u8, first.stdout, "Open one") != null);
    try testing.expect(std.mem.find(u8, first.stdout, "Closed two") == null);
    const closed = try sb.run(&.{ exe, "sync", "github:octo/demo", "--state", "closed" });
    try Sandbox.expectSuccess(closed);
    const second = try sb.run(&.{ exe, "ls", "-a" });
    try testing.expect(std.mem.find(u8, second.stdout, "Closed two") != null);
}

test "sync runs the remote and the mirrors; --mirror, --no-remote, --no-mirror, --json" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const a = sb.arena();
    var server: TestServer = undefined;
    // An empty GitHub repository: every listing empty.
    var routes = [_]TestServer.Route{
        .{
            .target = "/repos/octo/demo",
            .body = "{\"id\":1,\"private\":false,\"has_issues\":true," ++
                "\"permissions\":{\"push\":true}}",
        },
        .{ .target = "/user", .body = "{\"login\":\"octo\",\"id\":1}" },
        .{
            .method = .POST,
            .target = "/repos/octo/demo/issues",
            .status = 201,
            .body = "{\"number\":1,\"id\":11,\"updated_at\":\"2026-01-01T10:00:00Z\"}",
            .once = true,
        },
        .{
            .method = .POST,
            .target = "/repos/octo/demo/issues",
            .status = 201,
            .body = "{\"number\":2,\"id\":12,\"updated_at\":\"2026-01-01T10:00:01Z\"}",
            .once = true,
        },
        .{ .target = "/repos/octo/demo/", .prefix = true, .body = "[]" },
        .{
            .method = .POST,
            .target = "/graphql",
            .body = "{\"data\":{\"repository\":{\"issues\":{\"nodes\":[]," ++
                "\"pageInfo\":{\"hasNextPage\":false}}}}}",
        },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    try isolate(&sb, &server);
    try sb.env.put("GH_TOKEN", "tok");
    const exe = try sb.exe(paths.git_issue_exe);
    const hub = try sb.originHub();
    const cfg = try std.fmt.allocPrint(a, "{s}/.gitissuez", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = cfg,
        .data = "[mirrors]\n\tprimary = github\n[mirror \"github\"]\n\turl = github:octo/demo\n",
    });
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "First" }));

    // Nothing to sync, or flags for mirrors without them: refused at once.
    var out = try sb.run(&.{ exe, "sync", "--no-mirror", "--no-remote" });
    try testing.expectEqual(@as(u8, 1), out.code);
    out = try sb.run(&.{ exe, "sync", "--no-mirror", "--full" });
    try testing.expectEqual(@as(u8, 1), out.code);
    out = try sb.run(&.{ exe, "sync", "--no-remote", "origin" });
    try testing.expectEqual(@as(u8, 1), out.code);
    out = try sb.run(&.{ exe, "sync", "--mirror", "nope" });
    try testing.expectEqual(@as(u8, 2), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "names no mirror 'nope'") != null);

    // In CI a sync runs the mirrors by default. Not trusted: skipped
    // with the hint, the remote synced; named, refused.
    try sb.env.put("CI", "true");
    out = try sb.run(&.{ exe, "sync" });
    _ = sb.env.swapRemove("CI");
    try Sandbox.expectSuccess(out);
    try testing.expect(std.mem.find(u8, out.stderr, "git issue mirror trust github") != null);
    try testing.expect(std.mem.find(u8, out.stdout, "Pushed 1 issue(s) to origin") != null);
    // Outside CI it runs none unless told (issue.mirrorOnSync): no hint.
    out = try sb.run(&.{ exe, "sync" });
    try Sandbox.expectSuccess(out);
    try testing.expect(std.mem.find(u8, out.stderr, "mirror trust") == null);
    // A hook's `--incremental` too, also with `--no-mirror`: the remote synced.
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "--incremental" }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "--incremental", "--no-mirror" }));
    try sb.git(&.{ "config", "issue.mirrorOnSync", "true" });
    out = try sb.run(&.{ exe, "sync" });
    try testing.expect(std.mem.find(u8, out.stderr, "git issue mirror trust github") != null);
    try sb.git(&.{ "config", "--unset", "issue.mirrorOnSync" });
    out = try sb.run(&.{ exe, "sync", "--mirror", "github" });
    try testing.expectEqual(@as(u8, 2), out.code);
    out = try sb.run(&.{ exe, "sync", "--no-remote" });
    try testing.expectEqual(@as(u8, 2), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "not trusted in this clone: github") != null);
    // --json: one object, failed or not, with the mirror that couldn't run.
    out = try sb.run(&.{ exe, "sync", "--no-remote", "--json" });
    try testing.expectEqual(@as(u8, 2), out.code);
    var failed = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expectEqualStrings("setup", failed.object.get("failed_phase").?.string);
    const failure = failed.object.get("failures").?.array.items[0].object;
    try testing.expectEqualStrings("github", failure.get("target").?.string);
    try testing.expectEqualStrings("NotTrusted", failure.get("error").?.string);
    out = try sb.run(&.{ exe, "sync", "--mirror", "nope", "--json" });
    try testing.expectEqual(@as(u8, 2), out.code);
    failed = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    const problem = failed.object.get("problem").?.string;
    try testing.expectEqualStrings(".gitissuez names no mirror 'nope'; mirrors: github", problem);
    // Any --json command: its failure as an object.
    out = try sb.run(&.{ exe, "export", "--json", "--dry-run", "--remote", "nowhere" });
    try testing.expectEqual(@as(u8, 1), out.code);
    failed = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expectEqual(@as(i64, 1), failed.object.get("exit_code").?.integer);
    const why = failed.object.get("problem").?.string;
    try testing.expectEqualStrings("remote 'nowhere' does not exist", why);

    // `mirror` alone: its usage; an unknown subcommand: which ones there are.
    out = try sb.run(&.{ exe, "mirror" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.startsWith(u8, out.stdout, "usage: git issue mirror"));
    out = try sb.run(&.{ exe, "mirror", "run" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "unknown mirror command 'run'") != null);
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "--help" }));
    out = try sb.run(&.{ exe, "mirror", "trust", "github", "typo" });
    try testing.expect(out.code != 0);
    const unknown = ".gitissuez names no mirror 'typo'; mirrors: github\n";
    try testing.expect(std.mem.endsWith(u8, out.stderr, unknown));
    out = try sb.run(&.{ "git", "config", "--get", "issue.mirror.github.trusted" });
    try testing.expect(out.code != 0);
    out = try sb.run(&.{ exe, "mirror", "trust" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "--all") != null);
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "trust", "--all" }));

    // A fresh clone sees the issue on the hub but does not cache it.
    const fresh = try sb.clone("preview-clone", hub);
    const fresh_refs = try sb.runIn(fresh, &.{ "git", "for-each-ref" });
    out = try sb.runIn(fresh, &.{ exe, "sync", "--no-mirror", "--dry-run", "--json", "origin" });
    try Sandbox.expectSuccess(out);
    const preview = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    const merged = preview.object.get("remote").?.object.get("merged").?.object;
    try testing.expectEqual(@as(i64, 1), merged.get("created").?.integer);
    const fresh_after = try sb.runIn(fresh, &.{ "git", "for-each-ref" });
    try testing.expectEqualStrings(fresh_refs.stdout, fresh_after.stdout);

    // Trusted: a dry run, then the forges only, as JSON; the mirror
    // posts the issue there.
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Second" }));
    const before = try sb.run(&.{ "git", "for-each-ref" });
    for ([_][]const u8{ "origin", hub }) |remote| {
        out = try sb.run(&.{ exe, "sync", "--dry-run", "--mirror", "github", remote });
        try Sandbox.expectSuccess(out);
        const after = try sb.run(&.{ "git", "for-each-ref" });
        try testing.expectEqualStrings(before.stdout, after.stdout);
    }
    var posts: usize = 0;
    for (server.seen.items) |s| posts += @intFromBool(s.method == .POST and
        std.mem.endsWith(u8, s.target, "/issues"));
    try testing.expectEqual(@as(usize, 0), posts);
    // The git remote (a path here) isn't the public mirror: it may be
    // private, so its issues don't go to a public forge unasked.
    out = try sb.run(&.{ exe, "sync", "--mirror", "github", "origin" });
    try testing.expectEqual(@as(u8, 2), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "is public, and the git remote 'origin' " ++
        "wasn't checked and may be private") != null);
    try testing.expect(std.mem.find(u8, out.stderr, "allowPublic true") != null);
    try Sandbox.expectSuccess(try sb.run(&.{
        "git", "config", "issue.mirror.github.allowPublic", "true",
    }));
    try Sandbox.expectSuccess(try sb.run(&.{
        "git", "config", "issue.mirrorOnSync", "false",
    }));
    out = try sb.run(&.{ exe, "sync", "--no-remote", "--json" });
    if (out.code != 0) std.debug.print("{s}\n{s}\n", .{ out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 0), out.code);
    try testing.expect(std.mem.find(u8, out.stdout, "\"remote\":null") != null or
        std.mem.find(u8, out.stdout, "\"remote\": null") != null);
    posts = 0;
    for (server.seen.items) |s| posts += @intFromBool(s.method == .POST and
        std.mem.endsWith(u8, s.target, "/issues"));
    try testing.expectEqual(@as(usize, 2), posts);
    out = try sb.run(&.{ exe, "sync", "--json", "--no-mirror" });
    try Sandbox.expectSuccess(out);
    try testing.expect(std.mem.find(u8, out.stdout, "\"remote\":{\"name\":\"origin\"") != null or
        std.mem.find(u8, out.stdout, "\"name\": \"origin\"") != null);
    try testing.expect(std.mem.find(u8, out.stdout, "Pushed") == null);

    // A mirror state present locally must not reach the hub on a rejected issue push.
    const hook = try std.fmt.allocPrint(a, "{s}/hooks/pre-receive", .{hub});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = hook,
        .data = "#!/bin/sh\nwhile read old new ref; do\n" ++
            "  case \"$ref\" in refs/issues/*) exit 1 ;; esac\ndone\n",
    });
    try Sandbox.expectSuccess(try sb.run(&.{ "chmod", "+x", hook }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Git only", "--local" }));
    out = try sb.run(&.{ exe, "sync", "--mirror", "github", "--json", "origin" });
    try testing.expect(out.code != 0);
    const partial = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expectEqualStrings("push", partial.object.get("failed_phase").?.string);
    const hub_refs = try sb.runIn(hub, &.{ "git", "for-each-ref", "refs/issuez-mirror" });
    try Sandbox.expectSuccess(hub_refs);
    try testing.expectEqualStrings("", hub_refs.stdout);

    try Sandbox.expectSuccess(try sb.run(&.{
        "git", "config", "--unset", "issue.mirror.github.allowPublic",
    }));
    // Selecting only the public target must not bypass an uninspected private source.
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = cfg,
        .data = "[mirrors]\n\tprimary = github\n[mirror \"github\"]\n" ++
            "\turl = github:octo/demo\n[mirror \"private\"]\n\turl = github:octo/private\n",
    });
    out = try sb.run(&.{ exe, "sync", "--no-remote", "--mirror", "github" });
    try testing.expectEqual(@as(u8, 2), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "and mirror 'private' wasn't checked") != null);
    try testing.expect(std.mem.find(u8, out.stderr, "allowPublic true") != null);
    out = try sb.run(&.{ exe, "export", "github:octo/demo", "--cross-platform" });
    try testing.expect(out.code != 0);
    try testing.expect(std.mem.find(u8, out.stderr, "allowPublic true") != null);
    posts = 0;
    for (server.seen.items) |s| posts += @intFromBool(s.method == .POST and
        std.mem.endsWith(u8, s.target, "/issues"));
    try testing.expectEqual(@as(usize, 2), posts);

    // Another host's state there, of another repository: 75, but not over a
    // mirror's own failure (no route is left for a third issue).
    try Sandbox.expectSuccess(try sb.run(&.{
        "git", "config", "issue.mirror.github.allowPublic", "true",
    }));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = hook, .data = "#!/bin/sh\n" });
    const mirror_it = [_][]const u8{ exe, "sync", "--mirror", "github", "--json", "origin" };
    try Sandbox.expectSuccess(try sb.run(&mirror_it));
    const other_host = "ref=refs/issuez-mirror/github; " ++
        "blob=$(git cat-file blob $ref:state | sed \"$1\" | git hash-object -w --stdin); " ++
        "tree=$(printf '100644 blob %s\\tstate\\n' $blob | git mktree); " ++
        "git update-ref $ref $(git commit-tree $tree -m 'Another host')";
    try Sandbox.expectSuccess(try sb.runIn(hub, &.{
        "sh", "-c", other_host, "sh", "s,octo/demo,octo/else,",
    }));
    out = try sb.run(&mirror_it);
    try testing.expectEqual(@as(u8, 75), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "moved meanwhile") != null);
    const moved = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expectEqualStrings("publish-state", moved.object.get("failed_phase").?.string);
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "Third" }));
    out = try sb.run(&mirror_it);
    try testing.expect(std.mem.find(u8, out.stderr, "moved meanwhile") != null);
    try testing.expectEqual(@as(u8, 1), out.code);
    const both = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expectEqualStrings("mirror", both.object.get("failed_phase").?.string);

    // Of this repository: both together, there too. (The listing of every
    // issue that follows meets a server without them.)
    try Sandbox.expectSuccess(try sb.runIn(hub, &.{
        "sh", "-c", other_host, "sh", "s,octo/else,octo/demo,",
    }));
    const theirs = try sb.runIn(hub, &.{ "git", "rev-parse", "refs/issuez-mirror/github" });
    out = try sb.run(&mirror_it);
    try testing.expect(std.mem.find(u8, out.stderr, "moved meanwhile") == null);
    const joined = try sb.runIn(hub, &.{
        "git", "log", "--format=%P %s", "--min-parents=2", "refs/issuez-mirror/github",
    });
    try testing.expect(std.mem.startsWith(u8, joined.stdout, theirs.stdout[0..40]));
    try testing.expect(std.mem.endsWith(u8, joined.stdout, "Mirror states of two hosts\n"));
}

test "sync --no-mirror: the forge's API says the remote's refs are as fetched, no fetch" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const a = sb.arena();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{ .target = "/repos/octo/demo/git/matching-refs/issues", .prefix = true, .body = "[]" },
        .{
            .target = "/repos/octo/demo",
            .body = "{\"id\":1,\"private\":true,\"has_issues\":true}",
        },
        .{ .target = "/repos/octo/demo/", .prefix = true, .body = "[]" },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    try isolate(&sb, &server);
    try sb.env.put("GH_TOKEN", "tok");
    const exe = try sb.exe(paths.git_issue_exe);
    const hub = try sb.hub();
    const other = try sb.clone("other", hub);
    const sync_other = struct {
        fn run(box: *Sandbox, x: []const u8, dir: []const u8, title: []const u8) !void {
            try Sandbox.expectSuccess(try box.runIn(dir, &.{ x, "create", title }));
            try Sandbox.expectSuccess(try box.runIn(dir, &.{ x, "sync", "origin" }));
        }
    }.run;
    try sync_other(&sb, exe, other, "Second");
    // origin names the mirror's repository; git reaches it in the hub.
    const url = "https://github.com/octo/demo.git";
    try sb.git(&.{ "remote", "add", "origin", url });
    try sb.git(&.{ "config", try std.fmt.allocPrint(a, "url.{s}.insteadOf", .{hub}), url });
    const cfg = try std.fmt.allocPrint(a, "{s}/.gitissuez", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = cfg,
        .data = "[mirrors]\n\tprimary = github\n[mirror \"github\"]\n\turl = github:octo/demo\n",
    });
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "trust", "github" }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "First" }));
    const has = struct {
        fn title(box: *Sandbox, x: []const u8, t: []const u8) !bool {
            const out = try box.run(&.{ x, "ls" });
            try Sandbox.expectSuccess(out);
            return std.mem.find(u8, out.stdout, t) != null;
        }
    }.title;

    // The forge can't see the repository (a 404 for its refs too): not
    // "no refs there", so the first sync fetches.
    for (&routes) |*r| r.status = 404;
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "origin", "--no-mirror" }));
    try testing.expect(try has(&sb, exe, "Second"));
    for (&routes) |*r| r.status = 200;

    // Third reached seen/ (a fetch of the remote's refs), Fourth only the
    // remote. The forge has what seen/ has: no fetch, and the merge takes
    // seen/'s, Third, not Fourth.
    try sync_other(&sb, exe, other, "Third");
    const into_seen = "refs/issues/*:refs/issuez-sync/origin/seen/issues/*";
    try sb.git(&.{ "fetch", "-q", "origin", into_seen });
    try sync_other(&sb, exe, other, "Fourth");
    const seen = try sh(&sb, "git for-each-ref --format=" ++
        "'{\"ref\":\"refs/issues/%(refname:lstrip=5)\",\"object\":{\"sha\":\"%(objectname)\"}}'" ++
        " refs/issuez-sync/origin/seen/issues/ | paste -sd, -");
    try Sandbox.expectSuccess(seen);
    routes[0].body = try std.fmt.allocPrint(a, "[{s}]", .{std.mem.trimEnd(u8, seen.stdout, "\n")});
    const asked_before = server.seen.items.len;
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "origin", "--no-mirror" }));
    var asked = false;
    for (server.seen.items[asked_before..]) |x| {
        if (std.mem.startsWith(u8, x.target, "/repos/octo/demo/git/matching-refs/issues"))
            asked = true;
    }
    try testing.expect(asked);
    try testing.expect(try has(&sb, exe, "Third"));
    try testing.expect(!try has(&sb, exe, "Fourth"));

    // Moved there: fetched.
    routes[0].body = "[{\"ref\":\"refs/issues/x\",\"object\":{\"sha\":\"0\"}}]";
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "origin", "--no-mirror" }));
    try testing.expect(try has(&sb, exe, "Fourth"));

    // A token store others may read: said once, also when no mirror runs;
    // the token is GH_TOKEN's, so the API is asked all the same.
    const creds = try std.fmt.allocPrint(a, "{s}/credentials.zon", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = creds, .data = ".{}\n" });
    try Sandbox.expectSuccess(try sb.run(&.{ "chmod", "644", creds }));
    try sb.env.put("GIT_ISSUE_CREDENTIALS", creds);
    const probed_before = server.seen.items.len;
    var out = try sb.run(&.{ exe, "sync", "origin", "--no-mirror" });
    try Sandbox.expectSuccess(out);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "warning: not using"));
    var probed = false;
    for (server.seen.items[probed_before..]) |x| {
        if (std.mem.startsWith(u8, x.target, "/repos/octo/demo/git/matching-refs/issues"))
            probed = true;
    }
    try testing.expect(probed);
    try sb.git(&.{ "config", "issue.mirror.github.allowPublic", "true" });
    out = try sb.run(&.{ exe, "sync", "origin", "--mirror", "github" });
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "warning: not using"));
}

test "mirror add, remove, trust --off: .gitissuez and this clone's trust" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const a = sb.arena();
    for ([_][]const u8{ "GH_TOKEN", "GITHUB_TOKEN", "GITEA_TOKEN", "FORGEJO_TOKEN" }) |name|
        _ = sb.env.swapRemove(name);
    try sb.env.put("GIT_ISSUE_API_URL", "http://127.0.0.1:9");
    const exe = try sb.exe(paths.git_issue_exe);
    const cfg = try std.fmt.allocPrint(a, "{s}/.gitissuez", .{sb.repo});
    const read = struct {
        fn f(path: []const u8, ar: std.mem.Allocator) ![]const u8 {
            return std.Io.Dir.cwd().readFileAlloc(testing.io, path, ar, .limited(4096));
        }
    }.f;

    // The only mirror is the default without saying so; --primary is
    // --default's old name.
    var out = try sb.run(&.{
        exe, "mirror", "add", "https://github.com/octo/demo", "--primary", "--alias", "gh",
    });
    try Sandbox.expectSuccess(out);
    try testing.expect(std.mem.find(u8, out.stdout, "auth login --host github.com") != null);
    try testing.expect(std.mem.find(u8, out.stdout, "sync --mirror github --dry-run") != null);
    try testing.expectEqualStrings(
        "[mirror \"github\"]\n\turl = github:octo/demo\n\talias = gh\n",
        try read(cfg, a),
    );
    out = try sb.run(&.{ exe, "mirror", "add", "https://codeberg.org/octo/x", "--alias", "GH" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "--alias") != null);
    out = try sb.run(&.{ "git", "config", "issue.mirror.github.trusted" });
    try testing.expectEqualStrings("github:github.com/octo/demo\n", out.stdout);

    // An instance it can't tell: which forge; with --forge, its own name.
    out = try sb.run(&.{ exe, "mirror", "add", "https://git.example.com/octo/demo" });
    try testing.expectEqual(@as(u8, 1), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "--forge") != null);
    out = try sb.run(&.{
        exe, "mirror", "add", "https://git.example.com/octo/demo", "--forge", "forgejo",
    });
    try Sandbox.expectSuccess(out);
    try testing.expect(std.mem.find(u8, out.stdout, "auth login --host git.example.com") != null);
    // The second: the first stays where issues go.
    try testing.expect(std.mem.find(u8, out.stdout, "github is the default") != null);
    try testing.expect(std.mem.find(u8, try read(cfg, a), "default = github") != null);
    out = try sb.run(&.{ exe, "mirror", "status", "gh" });
    const line = "github (gh): github:octo/demo (default)\n";
    try testing.expect(std.mem.startsWith(u8, out.stdout, line));
    out = try sb.run(&.{ exe, "mirror", "add", "forgejo:git.example.com/octo/demo" });
    try testing.expectEqual(@as(u8, 2), out.code);
    try testing.expect(std.mem.find(u8, out.stderr, "already: 'example'") != null);
    // A token at hand: no sign-in to do.
    try sb.env.put("FORGEJO_TOKEN", "tok");
    out = try sb.run(&.{ exe, "mirror", "add", "forgejo:octo/demo", "--name", "cb" });
    try Sandbox.expectSuccess(out);
    try testing.expect(std.mem.find(u8, out.stdout, "auth login") == null);
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "remove", "cb" }));

    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "trust", "--off", "example" }));
    out = try sb.run(&.{ "git", "config", "issue.mirror.example.trusted" });
    try testing.expect(out.code != 0);
    out = try sb.run(&.{ exe, "mirror", "remove", "github" });
    try Sandbox.expectSuccess(out);
    try testing.expectEqualStrings(
        "[mirror \"example\"]\n\turl = forgejo:git.example.com/octo/demo\n",
        try read(cfg, a),
    );
    out = try sb.run(&.{ "git", "config", "issue.mirror.github.trusted" });
    try testing.expect(out.code != 0);
    out = try sb.run(&.{ exe, "mirror", "remove", "github" });
    try testing.expectEqual(@as(u8, 2), out.code);
    try testing.expect(std.mem.endsWith(u8, out.stderr, "mirrors: example\n"));
}

test "sync --issue with --event: what the mirror saw is not read; an ID the merge brings" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const a = sb.arena();
    var server: TestServer = undefined;
    var routes = [_]TestServer.Route{
        .{
            .target = "/repos/octo/demo",
            .body = "{\"id\":1,\"private\":false,\"has_issues\":true," ++
                "\"permissions\":{\"push\":true}}",
        },
        .{ .target = "/user", .body = "{\"login\":\"octo\",\"id\":1}" },
        .{
            .method = .POST,
            .target = "/repos/octo/demo/issues",
            .status = 201,
            .body = "{\"number\":1,\"id\":11,\"title\":\"First\",\"state\":\"open\"," ++
                "\"body\":\"\",\"user\":{\"login\":\"octo\",\"id\":1},\"comments\":0," ++
                "\"created_at\":\"2026-01-01T10:00:00Z\",\"updated_at\":\"2026-01-01T10:00:00Z\"}",
        },
        .{ .target = "/repos/octo/demo/", .prefix = true, .body = "[]" },
        .{
            .method = .POST,
            .target = "/graphql",
            .body = "{\"data\":{\"repository\":{\"issues\":{\"nodes\":[]," ++
                "\"pageInfo\":{\"hasNextPage\":false}}}}}",
        },
    };
    try server.start(testing.io, testing.allocator, &routes);
    defer server.stop();
    try isolate(&sb, &server);
    try sb.env.put("GH_TOKEN", "tok");
    const exe = try sb.exe(paths.git_issue_exe);
    const hub = try sb.originHub();
    // origin names the mirror's repository (the probe asks its API); git
    // reaches it in the hub.
    const github = "https://github.com/octo/demo.git";
    try sb.git(&.{ "remote", "set-url", "origin", github });
    try sb.git(&.{ "config", try std.fmt.allocPrint(a, "url.{s}.insteadOf", .{hub}), github });
    const gitissuez = "[mirrors]\n\tprimary = github\n[mirror \"github\"]\n" ++
        "\turl = github:octo/demo\n";
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/.gitissuez", .{sb.repo}),
        .data = gitissuez,
    });
    try sb.git(&.{ "config", "issue.mirror.github.allowPublic", "true" });
    try sb.git(&.{ "config", "issue.origin.send", "false" });
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "mirror", "trust", "--all" }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "create", "First" }));
    try Sandbox.expectSuccess(try sb.run(&.{ exe, "sync", "--mirror", "github" }));

    // The event of the mirror's own post: the run reads none of it.
    const url = "https://github.com/octo/demo/issues/1";
    const event = try std.fmt.allocPrint(a, "{s}/event.json", .{sb.env.get("HOME").?});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = event,
        .data = "{\"action\":\"opened\",\"issue\":{\"number\":1,\"html_url\":\"" ++ url ++
            "\",\"updated_at\":\"2026-01-01T10:00:00Z\",\"comments\":0}}",
    });
    const reads = server.seen.items.len;
    const with_event = [_][]const u8{ "--issue", url, "--event", event };
    var out = try sb.run(&(.{ exe, "sync", "--mirror", "github", "--json" } ++ with_event));
    if (out.code != 0) std.debug.print("{s}\n{s}\n", .{ out.stdout, out.stderr });
    try Sandbox.expectSuccess(out);
    const done = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expectEqual(@as(i64, 1), done.object.get("current").?.integer);
    // Nor a page of the listing with the probe: the refs only.
    for (server.seen.items[reads..]) |s| {
        if (std.mem.startsWith(u8, s.target, "/repos/octo/demo/git/matching-refs/")) continue;
        try testing.expect(std.mem.find(u8, s.target, "/issues") == null);
    }
    // --event alone names no issue.
    out = try sb.run(&.{ exe, "sync", "--mirror", "github", "--event", event });
    try testing.expectEqual(@as(u8, 1), out.code);

    // A clone without the issue yet: `--issue <id>` is the one the merge brings.
    const refs = try sb.run(&.{
        "git", "for-each-ref", "--format=%(refname:lstrip=2)", "refs/issues",
    });
    const id = std.mem.trim(u8, refs.stdout, " \n");
    const fresh = try sb.clone("fresh", hub);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/.gitissuez", .{fresh}),
        .data = gitissuez,
    });
    try Sandbox.expectSuccess(try sb.runIn(fresh, &.{
        "git", "config", "issue.origin.send", "false",
    }));
    try Sandbox.expectSuccess(try sb.runIn(fresh, &.{
        "git", "config", "issue.mirror.github.allowPublic", "true",
    }));
    try Sandbox.expectSuccess(try sb.runIn(fresh, &.{ exe, "mirror", "trust", "--all" }));
    out = try sb.runIn(fresh, &.{ exe, "sync", "--mirror", "github", "--issue", id[0..8] });
    if (std.mem.find(u8, out.stderr, id[0..8]) != null) std.debug.print("{s}\n", .{out.stderr});
    try testing.expect(std.mem.find(u8, out.stderr, id[0..8]) == null);
}
