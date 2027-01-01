//! `git-issue` against real git in a temporary repository, for behaviour the
//! simulator can't show (git's identity rules, git config, the environment).
//! The binary's path comes in through the `paths` options module.

const std = @import("std");
const testing = std.testing;
const paths = @import("paths");
const Sandbox = @import("sandbox.zig");

const expectSuccess = Sandbox.expectSuccess;

fn gitIssue(sb: *Sandbox, args: []const []const u8) !Sandbox.Output {
    return sb.tool(paths.git_issue_exe, args);
}

/// `git issue args...` in another repository than the sandbox's.
fn gitIssueIn(sb: *Sandbox, dir: []const u8, args: []const []const u8) !Sandbox.Output {
    return sb.toolIn(dir, paths.git_issue_exe, args);
}

/// The new issue's ID, from the output of a `create` that has to succeed.
fn createdId(out: Sandbox.Output) ![]const u8 {
    try expectSuccess(out);
    return std.mem.trimEnd(u8, out.stdout["Created issue ".len..], "\n");
}

fn expectFailure(out: Sandbox.Output, code: u8, stderr: []const u8) !void {
    testing.expectEqual(code, out.code) catch |err| {
        std.debug.print("stderr: {s}\n", .{out.stderr});
        return err;
    };
    try testing.expectEqualStrings(stderr, out.stderr);
}

test "missing identity" {
    var sb = try Sandbox.init(.{ .identity = false });
    defer sb.deinit();

    // git would otherwise invent an identity from the login and hostname.
    try expectFailure(try gitIssue(&sb, &.{ "create", "No identity" }), 128,
        \\fatal: user.name not set
        \\       run: git config user.name "Your Name"
        \\
    );
    try sb.git(&.{ "config", "user.name", "Only Name" });
    try expectFailure(try gitIssue(&sb, &.{ "create", "No email" }), 128,
        \\fatal: user.email not set
        \\       run: git config user.email "you@example.com"
        \\
    );
    try sb.git(&.{ "config", "user.email", "only@example.invalid" });
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Now it works" }));
}

test "identity from the environment needs no config" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const id = try createdId(try gitIssue(&sb, &.{ "create", "From env" }));
    const shown = try gitIssue(&sb, &.{ "show", id });
    try expectSuccess(shown);
    try testing.expect(std.mem.find(
        u8,
        shown.stdout,
        "Author:  " ++ Sandbox.identity_name ++ " <" ++ Sandbox.identity_email ++ ">",
    ) != null);
}

/// A host field from `show --json`'s `fields`, null when unset.
fn hostField(sb: *Sandbox, id: []const u8, key: []const u8) !?[]const u8 {
    const out = try gitIssue(sb, &.{ "show", id, "--json" });
    try expectSuccess(out);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, sb.arena(), out.stdout, .{});
    const value = parsed.object.get("fields").?.object.get(key) orelse return null;
    return value.string;
}

test "edit --field sets, changes and clears a host field" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const id = try createdId(try gitIssue(&sb, &.{ "create", "Fields", "--field", "X-Team=core" }));
    try expectSuccess(try gitIssue(&sb, &.{
        "edit", id, "--field", "X-Team=infra", "--field", "X-Area=cli",
    }));
    try testing.expectEqualStrings("infra", (try hostField(&sb, id, "X-Team")).?);
    try testing.expectEqualStrings("cli", (try hostField(&sb, id, "X-Area")).?);
    try expectSuccess(try gitIssue(&sb, &.{ "edit", id, "--field", "X-Team=" }));
    try testing.expect(try hostField(&sb, id, "X-Team") == null);
    try expectFailure(
        try gitIssue(&sb, &.{ "edit", id, "--field", "Priority=high" }),
        1,
        "error: --field Priority: a host field is an X- key the format doesn't use\n",
    );
}

test "milestone --blocked-by and --unblock: order, show, complete" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "create", "Look" }));
    try expectSuccess(try gitIssue(&sb, &.{
        "milestone", "create", "Alpha", "--blocked-by", "Look",
    }));
    const ls = try gitIssue(&sb, &.{ "milestone", "ls" });
    try expectSuccess(ls);
    // By name Alpha would come first; its blocker goes before it.
    const look_at = std.mem.find(u8, ls.stdout, "Look\n").?;
    const alpha_at = std.mem.find(u8, ls.stdout, "Alpha  (blocked by Look)\n").?;
    try testing.expect(look_at < alpha_at);
    const show = try gitIssue(&sb, &.{ "milestone", "show", "Alpha" });
    try expectSuccess(show);
    try testing.expect(std.mem.find(u8, show.stdout, "Blocked by: ") != null);
    try expectFailure(
        try gitIssue(&sb, &.{ "milestone", "complete", "Alpha" }),
        1,
        "error: a milestone it is blocked by is still open; complete that one first " ++
            "(see 'git issue milestone show')\n",
    );
    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "edit", "Alpha", "--unblock", "Look" }));
    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "complete", "Alpha" }));
}

test "create --ref, edit --add-ref, --remove-ref and --ref" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const id = try createdId(try gitIssue(&sb, &.{
        "create", "Refs", "--ref", "main", "--ref", "feature/x",
    }));
    const shown = try gitIssue(&sb, &.{ "show", id });
    try expectSuccess(shown);
    try testing.expect(std.mem.find(u8, shown.stdout, "Refs:    main, feature/x\n") != null);
    try expectSuccess(try gitIssue(&sb, &.{
        "edit", id, "--add-ref", "v1", "--remove-ref", "main",
    }));
    const out = try gitIssue(&sb, &.{ "show", id, "--json" });
    try expectSuccess(out);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, sb.arena(), out.stdout, .{});
    const refs = parsed.object.get("refs").?.array.items;
    try testing.expectEqual(@as(usize, 2), refs.len);
    try testing.expectEqualStrings("feature/x", parsed.object.get("ref").?.string);
    try testing.expectEqualStrings("v1", refs[1].string);
    try expectFailure(
        try gitIssue(&sb, &.{ "edit", id, "--add-ref", "a,b" }),
        1,
        "error: --add-ref 'a,b': a ref name must not contain a comma\n",
    );
    try expectFailure(
        try gitIssue(&sb, &.{ "edit", id, "--ref", "a,b" }),
        1,
        "error: --ref 'a,b': a ref name must not contain a comma\n",
    );
    try expectSuccess(try gitIssue(&sb, &.{ "edit", id, "--ref", "only" }));
    const one = try gitIssue(&sb, &.{ "show", id });
    try testing.expect(std.mem.find(u8, one.stdout, "Ref:     only\n") != null);
}

test "init remotes" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();

    const none = try gitIssue(&sb, &.{"init"});
    try expectSuccess(none);
    try testing.expect(std.mem.find(u8, none.stderr, "git issue sync <remote>") != null);
    const manual = "git push <remote> 'refs/issues/*'";
    try testing.expect(std.mem.find(u8, none.stderr, manual) != null);

    try sb.git(&.{ "remote", "add", "origin", "/nonexistent/origin" });
    try sb.git(&.{ "remote", "add", "upstream", "/nonexistent/upstream" });
    try expectFailure(try gitIssue(&sb, &.{ "init", "origin", "upstream" }), 1,
        \\error: only one remote can be given
        \\Run 'git issue init --help' for usage.
        \\
    );
}

/// One line of `ls --format oneline` as lazygit's picker reads it, with the
/// filter from upstream's docs/lazygit.md: `(?P<value>^\S+)\s+\S+\s+(?P<label>.+)$`.
fn pickerEntry(line: []const u8) ?struct { value: []const u8, label: []const u8 } {
    var it = std.mem.tokenizeAny(u8, line, " \t");
    const value = it.next() orelse return null;
    _ = it.next() orelse return null; // state
    const label = std.mem.trim(u8, it.rest(), " \t");
    if (label.len == 0) return null;
    return .{ .value = value, .label = label };
}

test "lazygit commands" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();

    // Shift+C: create, with the priority menu's "-p high" and two labels
    // ("bug, ui" split on commas and trimmed by the template).
    const created = try gitIssue(
        &sb,
        &.{ "create", "Login page crashes", "-p", "high", "-l", "bug", "-l", "ui" },
    );
    try expectSuccess(created);
    // The "none" priority entry expands to nothing.
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Write docs" }));

    // The pickers: every line parses, values are the short IDs.
    const listed = try gitIssue(&sb, &.{ "ls", "--format", "oneline" });
    try expectSuccess(listed);
    var ids: [2][]const u8 = undefined;
    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, listed.stdout, '\n');
    while (lines.next()) |line| : (n += 1) {
        const entry = pickerEntry(line) orelse {
            std.debug.print("picker can't parse '{s}'\n", .{line});
            return error.PickerParse;
        };
        try testing.expectEqual(@as(usize, 7), entry.value.len);
        ids[n] = entry.value;
    }
    try testing.expectEqual(@as(usize, 2), n);

    // i: show the picked issue. C: comment on it.
    try expectSuccess(try gitIssue(&sb, &.{ "show", ids[0] }));
    try expectSuccess(try gitIssue(&sb, &.{ "comment", ids[0], "-m", "Seen on 1.4 too" }));

    // Shift+X: close from the open-issues picker, with and without a reason.
    const open = try gitIssue(&sb, &.{ "ls", "--format", "oneline", "--state", "open" });
    try expectSuccess(open);
    try testing.expect(pickerEntry(std.mem.sliceTo(open.stdout, '\n')) != null);
    try expectSuccess(try gitIssue(&sb, &.{ "state", ids[0], "--close", "-m", "Fixed in abc123" }));
    try expectSuccess(try gitIssue(&sb, &.{ "state", ids[1], "--close" }));

    // Shift+I and /: the popups.
    const full = try gitIssue(&sb, &.{ "ls", "--format", "full" });
    try expectSuccess(full);
    const all = try gitIssue(&sb, &.{ "ls", "--format", "full", "--all" });
    try testing.expect(std.mem.find(u8, all.stdout, "labels:bug, ui priority:high\n") != null);
    const found = try gitIssue(&sb, &.{ "search", "Login" });
    try expectSuccess(found);
    try testing.expect(std.mem.find(u8, found.stdout, "Login page crashes") != null);
}

test "lazygit: the menu in docs/lazygit.md works" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const hub = try sb.originHub();

    // n: with and without the optional priority and label.
    try expectSuccess(try gitIssue(
        &sb,
        &.{ "create", "Login page crashes", "-p", "high", "-l", "bug" },
    ));
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Write docs" }));

    // l, a: the list popups. s, c, x: pickers over oneline output.
    try expectSuccess(try gitIssue(&sb, &.{ "ls", "--format", "full" }));
    try expectSuccess(try gitIssue(&sb, &.{ "ls", "--all", "--format", "full" }));
    for ([_][]const []const u8{
        &.{ "ls", "--all", "--format", "oneline" },
        &.{ "ls", "--format", "oneline" },
        &.{ "ls", "--format", "oneline", "--state", "open" },
    }) |args| {
        const out = try gitIssue(&sb, args);
        try expectSuccess(out);
        var lines = std.mem.tokenizeScalar(u8, out.stdout, '\n');
        while (lines.next()) |line| try testing.expect(pickerEntry(line) != null);
    }
    const picked = pickerEntry(std.mem.sliceTo(
        (try gitIssue(&sb, &.{ "ls", "--format", "oneline" })).stdout,
        '\n',
    )).?.value;
    try expectSuccess(try gitIssue(&sb, &.{ "show", picked }));
    try expectSuccess(try gitIssue(&sb, &.{ "comment", picked, "-m", "It's \"really\" broken" }));
    try expectSuccess(try gitIssue(&sb, &.{ "state", picked, "--close", "--reason", "completed" }));

    // f: search. Y: sync with origin, without `git issue init`.
    try expectSuccess(try gitIssue(&sb, &.{ "search", "docs" }));
    const synced = try gitIssue(&sb, &.{ "sync", "origin" });
    try expectSuccess(synced);
    const pushed = try sb.run(&.{ "git", "--git-dir", hub, "for-each-ref", "refs/issues/" });
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, pushed.stdout, "\n"));
}

test "push-check --pusher-id: an X-Author-Id must be the pusher's" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Checked" }));
    const refs = try sb.run(&.{ "git", "for-each-ref", "--format=%(refname)", "refs/issues/" });
    const ref = std.mem.trim(u8, refs.stdout, "\n");
    const tip = std.mem.trim(u8, (try sb.run(&.{ "git", "rev-parse", ref })).stdout, "\n");
    const tree = std.mem.trim(u8, (try sb.run(&.{
        "git",
        "rev-parse",
        try std.fmt.allocPrint(arena, "{s}^{{tree}}", .{ref}),
    })).stdout, "\n");
    const uuid = "0c8d7a52-3f1e-4b6a-9d2c-5e4f3a2b1c0d";
    const created = try sb.run(&.{
        "git",
        "commit-tree",
        tree,
        "-p",
        tip,
        "-m",
        "Mine",
        "-m",
        "X-Author-Id: " ++ uuid,
    });
    const new = std.mem.trim(u8, created.stdout, "\n");
    const email = Sandbox.identity_email;
    const base = [_][]const u8{ "push-check", "--authors", "enforce", "--pusher-email", email };
    const refused = try gitIssue(&sb, &(base ++ [_][]const u8{ tip, new, ref }));
    try testing.expect(refused.code != 0);
    try expectSuccess(try gitIssue(
        &sb,
        &(base ++ [_][]const u8{ "--pusher-id", uuid, tip, new, ref }),
    ));
    const bad = try gitIssue(&sb, &(base ++ [_][]const u8{ "--pusher-id", "x", tip, new, ref }));
    try testing.expect(bad.code != 0);
}

test "sync with a path or a URL instead of a remote's name" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const hub = try sb.hub();
    const bob = try std.fmt.allocPrint(arena, "{s}-bob", .{sb.repo});
    try sb.git(&.{ "init", "-q", bob });
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Synced by path" }));

    // A path, no remote configured.
    try expectSuccess(try gitIssue(&sb, &.{ "sync", hub }));
    const pushed = try sb.run(&.{ "git", "--git-dir", hub, "for-each-ref", "refs/issues/" });
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, pushed.stdout, "\n"));
    const bookkeeping = try sb.run(
        &.{ "git", "for-each-ref", "--format=%(refname)", "refs/issuez-sync/" },
    );
    try testing.expect(std.mem.startsWith(u8, bookkeeping.stdout, "refs/issuez-sync/url-"));

    // A file:// URL, from another clone.
    const url = try std.fmt.allocPrint(arena, "file://{s}", .{hub});
    const git_issue = try sb.exe(paths.git_issue_exe);
    try expectSuccess(try sb.runIn(bob, &.{ git_issue, "sync", url }));
    const listed = try sb.runIn(bob, &.{ git_issue, "ls" });
    try expectSuccess(listed);
    try testing.expect(std.mem.find(u8, listed.stdout, "Synced by path") != null);

    // Neither a name nor a URL.
    const bad = try gitIssue(&sb, &.{ "sync", "no such remote" });
    try testing.expectEqual(@as(u8, 1), bad.code);
    try testing.expect(std.mem.startsWith(u8, bad.stderr, "error: invalid remote name"));
}

test "quarantine" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const hub = try sb.originHub();
    const bob = try sb.clone("bob", hub);

    // Alice's issue reaches the hub.
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Alice's" }));
    try expectSuccess(try gitIssue(&sb, &.{ "push", "origin" }));
    const list = [_][]const u8{
        "git", "for-each-ref", "--format=%(refname) %(objectname)", "refs/issues/",
    };
    const refs = try sb.run(&list);
    var parts = std.mem.tokenizeAny(u8, refs.stdout, " \n");
    const ref_name = parts.next().?;
    const alice_tip = parts.next().?;
    const short = ref_name["refs/issues/".len..][0..7];

    // Bob has an unrelated issue under the same ID.
    try expectSuccess(try gitIssueIn(&sb, bob, &.{ "create", "Bob's" }));
    const own = try sb.runIn(bob, &list);
    var own_parts = std.mem.tokenizeAny(u8, own.stdout, " \n");
    const own_ref = own_parts.next().?;
    const bob_tip = own_parts.next().?;
    try expectSuccess(try sb.runIn(bob, &.{ "git", "update-ref", ref_name, bob_tip }));
    try expectSuccess(try sb.runIn(bob, &.{ "git", "update-ref", "-d", own_ref }));

    const merged = try gitIssueIn(&sb, bob, &.{ "merge", "origin" });
    try expectSuccess(merged);
    try testing.expect(std.mem.find(u8, merged.stderr, "Quarantined ") != null);
    try testing.expect(std.mem.find(u8, merged.stderr, "git issue status") != null);

    const status = try gitIssueIn(&sb, bob, &.{"status"});
    try expectSuccess(status);
    try testing.expect(std.mem.find(u8, status.stdout, "quarantined: 1") != null);
    try testing.expect(std.mem.find(u8, status.stdout, "unrelated history") != null);
    const hint = try std.fmt.allocPrint(arena, "--accept-remote {s}", .{short});
    try testing.expect(std.mem.find(u8, status.stdout, hint) != null);

    const fsck = try gitIssueIn(&sb, bob, &.{"fsck"});
    try expectSuccess(fsck); // a sync state, not an error
    try testing.expect(std.mem.find(u8, fsck.stderr, "note: 1 issue(s) quarantined") != null);

    // Keep local: still unpushed, but merges stop warning.
    try expectSuccess(
        try gitIssueIn(&sb, bob, &.{ "quarantine", "origin", "--keep-local", short }),
    );
    const quiet = try gitIssueIn(&sb, bob, &.{ "merge", "origin" });
    try expectSuccess(quiet);
    try testing.expect(std.mem.find(u8, quiet.stderr, "Quarantined") == null);
    try testing.expect(std.mem.find(
        u8,
        (try gitIssueIn(&sb, bob, &.{"status"})).stdout,
        "; kept local",
    ) != null);

    // Accept remote: Alice's version, Bob's kept in a ref.
    try expectSuccess(
        try gitIssueIn(&sb, bob, &.{ "quarantine", "origin", "--accept-remote", short }),
    );
    const now = try sb.runIn(bob, &.{ "git", "rev-parse", ref_name });
    try testing.expectEqualStrings(alice_tip, std.mem.trimEnd(u8, now.stdout, "\n"));
    const backup = try std.fmt.allocPrint(
        arena,
        "refs/issuez-sync/origin/replaced/issues/{s}/{s}",
        .{ ref_name["refs/issues/".len..], bob_tip },
    );
    const kept = try sb.runIn(bob, &.{ "git", "rev-parse", backup });
    try testing.expectEqualStrings(bob_tip, std.mem.trimEnd(u8, kept.stdout, "\n"));
    try testing.expect(std.mem.find(
        u8,
        (try gitIssueIn(&sb, bob, &.{"status"})).stdout,
        "in sync",
    ) != null);

    const again = try gitIssueIn(&sb, bob, &.{ "quarantine", "origin", "--keep-local", short });
    try testing.expectEqual(@as(u8, 1), again.code);
}

test "upstream's fetch refspec doesn't reset unpushed changes" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const hub = try sb.originHub();
    const id = try createdId(try gitIssue(&sb, &.{ "create", "Shared" }));
    try expectSuccess(try gitIssue(&sb, &.{ "push", "origin" }));

    // What upstream's `git issue init` writes. A fetch through it would
    // reset the issue to the hub's version.
    try sb.git(&.{ "config", "--add", "remote.origin.fetch", "+refs/issues/*:refs/issues/*" });
    try expectSuccess(try gitIssue(&sb, &.{ "comment", id, "-m", "Not pushed yet" }));
    const tips = [_][]const u8{ "git", "for-each-ref", "--format=%(objectname)", "refs/issues/" };
    const local = (try sb.run(&tips)).stdout;

    try expectSuccess(try gitIssue(&sb, &.{ "merge", "origin" }));
    try testing.expectEqualStrings(local, (try sb.run(&tips)).stdout);
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));
    try testing.expectEqualStrings(local, (try sb.run(&tips)).stdout);
    const on_hub = try sb.run(&.{
        "git", "--git-dir", hub, "for-each-ref", "--format=%(objectname)", "refs/issues/",
    });
    try testing.expectEqualStrings(local, on_hub.stdout);
}

test "sync fetches once" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    _ = try sb.originHub();
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Shared" }));

    // The merge's fetch serves the push: one fetch, one `git remote`.
    const trace = try std.fmt.allocPrint(arena, "{s}-trace", .{sb.repo});
    try sb.env.put("GIT_TRACE", trace);
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));
    _ = sb.env.swapRemove("GIT_TRACE");
    const log = try std.Io.Dir.cwd().readFileAlloc(testing.io, trace, arena, .limited(1 << 24));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "built-in: git fetch "));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "built-in: git remote\n"));
}

test "a patch's commits sync with it, and go with a purge" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const hub = try sb.originHub();
    const other = try sb.clone("other", hub);
    // A commit on no branch, and the patch as another tool may write it.
    try sb.git(&.{ "commit", "-q", "--allow-empty", "-m", "Base" });
    const base = std.mem.trim(u8, (try sb.run(&.{ "git", "rev-parse", "HEAD" })).stdout, "\n");
    const head = std.mem.trim(u8, (try sb.run(&.{
        "git", "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "Faster",
    })).stdout, "\n");
    const empty = std.mem.trim(u8, (try sb.run(&.{
        "git", "hash-object", "-w", "-t", "tree", "/dev/null",
    })).stdout, "\n");
    const text = try std.fmt.allocPrint(
        arena,
        "Faster ls\n\nState: open\nX-Kind: patch\nX-Base: main\nX-Revision: {s}\n" ++
            "X-Revision-Base: {s}\nFormat-Version: 1\n",
        .{ head, base },
    );
    const root = std.mem.trim(u8, (try sb.run(&.{
        "git", "commit-tree", empty, "-m", text,
    })).stdout, "\n");
    const id = "0b6c4f63-6f5a-4a3e-9c2b-1d2e3f4a5b6c";
    const pin = try std.fmt.allocPrint(arena, "refs/patches/{s}/{s}", .{ id, head });
    try sb.git(&.{ "update-ref", "refs/issues/" ++ id, root });
    const unpinned = try gitIssue(&sb, &.{"fsck"});
    try expectSuccess(unpinned);
    try testing.expect(std.mem.find(u8, unpinned.stderr, " has no ref in refs/patches/") != null);
    try sb.git(&.{ "update-ref", pin, head });
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));

    const got = try gitIssueIn(&sb, other, &.{ "sync", "origin" });
    try expectSuccess(got);
    const line = "Fetched the commits of 1 patch revision(s)\n";
    try testing.expect(std.mem.find(u8, got.stdout, line) != null);
    const parent = try std.fmt.allocPrint(arena, "{s}^", .{pin});
    const there = try sb.run(&.{ "git", "-C", other, "rev-parse", pin, parent });
    const want = try std.fmt.allocPrint(arena, "{s}\n{s}\n", .{ head, base });
    try testing.expectEqualStrings(want, there.stdout);
    const quiet = try gitIssueIn(&sb, other, &.{ "fsck", "--quiet" });
    try expectSuccess(quiet);

    // Lost on the hub: the next sync brings it back.
    try sb.git(&.{ "--git-dir", hub, "update-ref", "-d", pin });
    const again = try gitIssueIn(&sb, other, &.{ "push", "origin" });
    try expectSuccess(again);
    try testing.expectEqualStrings(
        "Pushed the commits of 1 patch revision(s) to origin.\n",
        again.stdout,
    );

    try expectSuccess(try gitIssueIn(&sb, other, &.{ "purge", id, "--yes" }));
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "sync", "origin" }));
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));
    for ([_][]const []const u8{
        &.{ "git", "--git-dir", hub, "for-each-ref", "refs/patches/" },
        &.{ "git", "for-each-ref", "refs/patches/", "refs/issuez-sync/origin/pushed/patches/" },
    }) |refs| try testing.expectEqualStrings("", (try sb.run(refs)).stdout);
}

test "a patch follows its branch on the remote, and is merged by a plain git merge" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    _ = try sb.originHub();
    const rev = struct {
        fn of(s: *Sandbox, name: []const u8) ![]const u8 {
            const out = try s.run(&.{ "git", "rev-parse", name });
            try expectSuccess(out);
            return std.mem.trim(u8, out.stdout, "\n");
        }
    }.of;
    try sb.git(&.{ "checkout", "-q", "-B", "main" });
    try sb.git(&.{ "commit", "-q", "--allow-empty", "-m", "Base" });
    const base = try rev(&sb, "HEAD");
    try sb.git(&.{ "checkout", "-q", "-b", "fix" });
    try sb.git(&.{ "commit", "-q", "--allow-empty", "-m", "Fix" });
    try sb.git(&.{ "push", "-q", "origin", "main", "fix" });
    const bug = try createdId(try gitIssue(&sb, &.{ "create", "Bug" }));
    const full = std.mem.trim(u8, (try sb.run(&.{
        "git", "for-each-ref", "--format=%(refname:lstrip=2)", "refs/issues/",
    })).stdout, "\n");
    const empty = std.mem.trim(u8, (try sb.run(&.{
        "git", "hash-object", "-w", "-t", "tree", "/dev/null",
    })).stdout, "\n");
    const head = try rev(&sb, "HEAD");
    const root = std.mem.trim(u8, (try sb.run(&.{
        "git", "commit-tree", empty, "-m",
        try std.fmt.allocPrint(
            arena,
            "Fix it\n\nState: open\nX-Kind: patch\nX-Base: main\nX-Head: fix\n" ++
                "X-Revision: {s}\nX-Revision-Base: {s}\nX-Closes: {s}\nFormat-Version: 1\n",
            .{ head, base, full },
        ),
    })).stdout, "\n");
    const id = "0b6c4f63-6f5a-4a3e-9c2b-1d2e3f4a5b6c";
    try sb.git(&.{ "update-ref", "refs/issues/" ++ id, root });
    const pin = try std.fmt.allocPrint(arena, "refs/patches/{s}/{s}", .{ id, head });
    try sb.git(&.{ "update-ref", pin, head });
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));

    // More commits: nothing while they are only here.
    try sb.git(&.{ "commit", "-q", "--allow-empty", "-m", "Better" });
    const quiet = try gitIssue(&sb, &.{ "sync", "origin", "--quiet" });
    try expectSuccess(quiet);
    try testing.expectEqualStrings("", quiet.stdout);
    try sb.git(&.{ "push", "-q", "origin", "fix" });
    const moved = try gitIssue(&sb, &.{ "sync", "origin" });
    try expectSuccess(moved);
    const second = try rev(&sb, "fix");
    const line = try std.fmt.allocPrint(
        arena,
        "Patch 0b6c4f6 has a new revision {s}: Fix it\n",
        .{second[0..7]},
    );
    try testing.expect(std.mem.find(u8, moved.stdout, line) != null);
    _ = try rev(&sb, try std.fmt.allocPrint(arena, "refs/patches/{s}/{s}", .{ id, second }));

    try sb.git(&.{ "checkout", "-q", "main" });
    try sb.git(&.{ "merge", "-q", "--no-ff", "-m", "Merge fix", "fix" });
    try sb.git(&.{ "push", "-q", "origin", "main" });
    const merged = try gitIssue(&sb, &.{ "sync", "origin", "--json" });
    try expectSuccess(merged);
    const want = try std.fmt.allocPrint(
        arena,
        "\"merged_by\":\"{s}\"",
        .{try rev(&sb, "main")},
    );
    const squeezed = try std.mem.replaceOwned(u8, arena, merged.stdout, "\": ", "\":");
    try testing.expect(std.mem.find(u8, squeezed, want) != null);
    try testing.expect(std.mem.find(u8, squeezed, "\"result\":\"closed\"") != null);
    const shown = try gitIssue(&sb, &.{ "show", bug });
    try testing.expect(std.mem.find(u8, shown.stdout, "[closed]") != null);
}

test "a patch from fix/two syncs after fix is merged and gone" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    _ = try sb.originHub();
    try withBranch(&sb);
    try sb.git(&.{ "push", "-q", "origin", "main", "fix" });
    const first = try createdPatch(try patchCmd(&sb, &.{"create"}));
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));
    try sb.git(&.{ "checkout", "-q", "main" });
    const merged = try patchCmd(&sb, &.{ "merge", first, "--delete-branch" });
    try expectSuccess(merged);
    try expectHas(merged.stdout, "Deleted branch fix on origin\n");

    // git has no fix/two next to a fix, which a sync once saw.
    try sb.git(&.{ "checkout", "-q", "-b", "fix/two" });
    try addLine(&sb, "four\nfive\n", "Add five");
    try sb.git(&.{ "push", "-q", "origin", "fix/two" });
    const second = try createdPatch(try patchCmd(&sb, &.{"create"}));
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));
    try sb.git(&.{ "checkout", "-q", "main" });
    try expectSuccess(try patchCmd(&sb, &.{ "merge", second }));
}

test "patch: branches in any script, and an issue it closes that is gone" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    _ = try sb.originHub();
    try withBranch(&sb);
    try sb.git(&.{ "branch", "-q", "-m", "fix", "ümlaut" });
    try sb.git(&.{ "branch", "-q", "größe", "main" });
    try sb.git(&.{ "push", "-q", "origin", "größe", "ümlaut" });
    const bug = try createdId(try gitIssue(&sb, &.{ "create", "Bug" }));
    const id = try createdPatch(try patchCmd(&sb, &.{
        "create",   "--base",
        "größe",
        "--closes", bug,
    }));
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));
    try addLine(&sb, "four\nfive\n", "Add five");
    try sb.git(&.{ "push", "-q", "origin", "ümlaut" });
    try expectHas((try gitIssue(&sb, &.{ "sync", "origin" })).stdout, " has a new revision ");
    try sb.git(&.{ "checkout", "-q", "main" });
    try expectSuccess(try patchCmd(&sb, &.{ "checkout", id }));

    const full = std.mem.trim(u8, (try sb.run(&.{
        "git",
        "for-each-ref",
        "--format=%(refname:lstrip=2)",
        try std.fmt.allocPrint(arena, "refs/issues/{s}*", .{bug}),
    })).stdout, "\n");
    try expectSuccess(try gitIssue(&sb, &.{ "purge", bug, "--yes" }));
    try expectSuccess(try patchCmd(&sb, &.{ "update", id, "--no-closes", full[0..12] }));
    const shown = (try patchCmd(&sb, &.{ "show", id })).stdout;
    try testing.expect(std.mem.find(u8, shown, full[0..7]) == null);

    try sb.git(&.{ "checkout", "-q", "main" });
    const merged = try patchCmd(&sb, &.{ "merge", id, "--delete-branch" });
    try expectSuccess(merged);
    try expectHas(merged.stdout, "Deleted branch ümlaut\n");
    try expectHas(merged.stdout, "Deleted branch ümlaut on origin\n");
}

test "a merge sends the objects git-lfs keeps of the code" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const hub = try sb.originHub();
    try withBranch(&sb);
    try sb.git(&.{ "push", "-q", "origin", "main" });
    try expectSuccess(try sb.run(&.{ "git", "lfs", "install", "--local" }));
    try expectSuccess(try sb.run(&.{ "git", "lfs", "track", "*.bin" }));
    try sb.write("big.bin", "many bytes\n");
    try sb.git(&.{ "add", "." });
    try sb.git(&.{ "commit", "-q", "-m", "Big" });
    // Never pushed: the patch brings it.
    const id = try createdPatch(try patchCmd(&sb, &.{ "create", "--title", "Big" }));
    try sb.git(&.{ "checkout", "-q", "main" });
    try expectSuccess(try patchCmd(&sb, &.{ "merge", id }));
    const url = try std.fmt.allocPrint(sb.arena(), "file://{s}", .{hub});
    const other = try sb.clone("other", url);
    for ([_][]const []const u8{
        &.{ "git", "lfs", "install", "--local" },
        &.{ "git", "fetch", "-q", "origin" },
        &.{ "git", "checkout", "-q", "main" },
    }) |argv| try expectSuccess(try sb.runIn(other, argv));
    try expectSuccess(try sb.runIn(other, &.{ "grep", "-q", "many bytes", "big.bin" }));
}

/// The short ID `patch create` printed.
fn createdPatch(out: Sandbox.Output) ![]const u8 {
    try expectSuccess(out);
    const prefix = "Created patch ";
    try testing.expect(std.mem.startsWith(u8, out.stdout, prefix));
    return out.stdout[prefix.len..][0..7];
}

/// A repository with `a.txt` on `main` and one more line of it on `fix`,
/// which is checked out.
fn withBranch(sb: *Sandbox) !void {
    try sb.git(&.{ "checkout", "-q", "-B", "main" });
    try sb.write("a.txt", "one\ntwo\nthree\n");
    try sb.git(&.{ "add", "." });
    try sb.git(&.{ "commit", "-q", "-m", "Base" });
    try sb.git(&.{ "checkout", "-q", "-b", "fix" });
    try addLine(sb, "four\n", "Add four\n\nFor good measure.\n\nSigned-off-by: A <a@e.x>");
}

/// Commits `a.txt` with these lines after its first three.
fn addLine(sb: *Sandbox, more: []const u8, message: []const u8) !void {
    const text = try std.mem.concat(sb.arena(), u8, &.{ "one\ntwo\nthree\n", more });
    try sb.write("a.txt", text);
    try sb.git(&.{ "commit", "-q", "-a", "-m", message });
}

fn patchCmd(sb: *Sandbox, args: []const []const u8) !Sandbox.Output {
    return gitIssue(sb, try std.mem.concat(sb.arena(), []const u8, &.{ &.{"patch"}, args }));
}

fn expectOut(want: []const u8, out: Sandbox.Output) !void {
    try expectSuccess(out);
    try testing.expectEqualStrings(want, out.stdout);
}

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
    return error.TestExpectedEqual;
}

test "patch: propose, list, show, update, check out, close" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    try withBranch(&sb);
    const bug = try createdId(try gitIssue(&sb, &.{ "create", "Bug" }));

    // One commit speaks for itself; its trailers don't.
    const made = try patchCmd(&sb, &.{
        "create", "--draft", "--closes", bug, "--reviewer", "bob@example.com",
    });
    const id = try createdPatch(made);
    try testing.expectEqualStrings(": Add four\n", made.stdout["Created patch ".len + 7 ..]);
    const twice = try patchCmd(&sb, &.{"create"});
    try testing.expectEqual(@as(u8, 1), twice.code);
    try expectHas(twice.stderr, "proposes 'fix' already");

    const shown = try patchCmd(&sb, &.{"show"});
    try expectSuccess(shown);
    for ([_][]const u8{
        "[draft]\n",                      "\nMerge:   fix into main\n",     "\nRevision: 1 (",
        "\nReviewers: bob@example.com\n", "Mergeable: no, it is a draft\n", " Bug\n",
        "\nFor good measure.\n",
    }) |part| try expectHas(shown.stdout, part);
    try testing.expect(std.mem.find(u8, shown.stdout, "X-") == null);
    try testing.expect(std.mem.find(u8, shown.stdout, "Signed-off") == null);
    // The same by its ID, as an issue.
    try expectOut(shown.stdout, try gitIssue(&sb, &.{ "show", id }));

    try expectSuccess(try patchCmd(&sb, &.{"ready"}));
    try expectHas((try patchCmd(&sb, &.{"show"})).stdout, "\nMergeable: yes\n");
    const listed = try std.fmt.allocPrint(arena, "{s} [open] Add four (fix into main)\n", .{id});
    try expectOut(listed, try patchCmd(&sb, &.{"ls"}));
    try expectOut(listed, try patchCmd(&sb, &.{ "ls", "--review-requested", "bob@example.com" }));
    try expectOut("", try patchCmd(&sb, &.{ "ls", "--review-requested", "me" }));
    try expectOut("", try patchCmd(&sb, &.{ "ls", "--draft" }));
    try expectOut("", try patchCmd(&sb, &.{ "ls", "--base", "dev" }));
    // Issues are listed without them.
    try testing.expect(std.mem.find(u8, (try gitIssue(&sb, &.{"ls"})).stdout, id) == null);
    const by_kind = try gitIssue(&sb, &.{ "ls", "--kind", "patch" });
    try expectHas(by_kind.stdout, id);
    try expectHas((try gitIssue(&sb, &.{ "search", "four" })).stdout, "Add four (patch)\n");
    const tree = try gitIssue(&sb, &.{"tree"});
    try testing.expect(std.mem.find(u8, tree.stdout, "Add four") == null);

    try addLine(&sb, "four\nfive\n", "Five");
    const two = try patchCmd(&sb, &.{ "update", "-m", "Five too" });
    try expectSuccess(two);
    try expectHas(two.stdout, " is at revision 2 now (");
    try expectHas((try patchCmd(&sb, &.{"update"})).stdout, "has these commits already");
    try expectSuccess(try patchCmd(&sb, &.{ "reviewers", "--remove", "bob@example.com" }));
    try expectOut("", try patchCmd(&sb, &.{"reviewers"}));

    // Into the work tree: on no branch an older one, on its own the newest,
    // made here when there is none.
    const old = try patchCmd(&sb, &.{ "checkout", id, "--revision", "1" });
    try expectSuccess(old);
    try expectHas(old.stdout, "At revision 1 (");
    try testing.expectEqual(@as(u8, 1), (try patchCmd(&sb, &.{"show"})).code);
    try sb.git(&.{ "branch", "-q", "-D", "fix" });
    const new = try patchCmd(&sb, &.{ "checkout", id });
    try expectSuccess(new);
    try expectHas(new.stdout, "On the new branch 'fix' at revision 2 (");
    // A branch behind it moves; one with other commits stays.
    try sb.git(&.{ "reset", "-q", "--hard", "HEAD~" });
    try expectSuccess(try patchCmd(&sb, &.{ "checkout", id }));
    const lines = try sb.run(&.{ "git", "show", "HEAD:a.txt" });
    try testing.expectEqualStrings("one\ntwo\nthree\nfour\nfive\n", lines.stdout);
    try sb.git(&.{ "reset", "-q", "--hard", "HEAD~" });
    try addLine(&sb, "four\nsix\n", "Six");
    const other = try patchCmd(&sb, &.{ "checkout", id });
    try testing.expectEqual(@as(u8, 1), other.code);
    try expectHas(other.stderr, "your branch of that name has other commits");

    try expectSuccess(try patchCmd(&sb, &.{ "close", "-m", "Not now" }));
    try expectOut("", try patchCmd(&sb, &.{"ls"}));
    try expectHas((try patchCmd(&sb, &.{ "ls", "-s", "closed" })).stdout, "[closed]");
    try testing.expectEqual(@as(u8, 1), (try patchCmd(&sb, &.{ "update", id })).code);
    try expectSuccess(try patchCmd(&sb, &.{ "reopen", id }));

    const as_json = try patchCmd(&sb, &.{ "update", id, "--head", "fix", "--json" });
    try expectSuccess(as_json);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, as_json.stdout, .{});
    try testing.expectEqual(@as(i64, 3), v.object.get("revision").?.integer);
    try testing.expect(v.object.get("wrote").?.bool);

    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{}, "subcommand is required" },
        .{ &.{"nope"}, "unknown patch subcommand 'nope'" },
        .{ &.{ "ready", "--draft" }, "--draft goes with create, ls and comment" },
        .{ &.{ "show", bug }, "that is an issue, not a patch" },
        .{ &.{ "create", "--squash" }, "--squash goes with merge" },
        .{ &.{ "checkout", id, "--revision", "9" }, "no revision '9' (it has 3)" },
        .{ &.{ "create", "--base", "nope" }, "the branch to merge into is neither here" },
        .{ &.{ "create", "--head", "main" }, "has these commits already" },
    }) |c| {
        const out = try patchCmd(&sb, c[0]);
        try testing.expectEqual(@as(u8, 1), out.code);
        try expectHas(out.stderr, c[1]);
    }
}

test "patch diff: a revision as git shows it, and what changed between two" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    try withBranch(&sb);
    try expectSuccess(try patchCmd(&sb, &.{"create"}));
    // The first commit again, by another message; a file of its own.
    try sb.write("b c.txt", "new\n");
    try sb.git(&.{ "add", "." });
    try sb.git(&.{ "commit", "-q", "-m", "Another" });
    try expectSuccess(try patchCmd(&sb, &.{"update"}));

    const want = try sb.run(&.{ "git", "-c", "core.abbrev=7", "diff", "main", "fix" });
    try expectOut(want.stdout, try patchCmd(&sb, &.{"diff"}));
    const colored = try patchCmd(&sb, &.{ "diff", "--color", "always" });
    try expectSuccess(colored);
    try expectHas(colored.stdout, "\x1b[36m@@ -1,3 +1,4 @@\x1b[m\n one\n");
    try expectHas(colored.stdout, "\x1b[32m+four\x1b[m\n");
    const one = try patchCmd(&sb, &.{ "diff", "--revision", "1" });
    try expectHas(one.stdout, "\n+four\n");
    try testing.expect(std.mem.find(u8, one.stdout, "b c.txt") == null);
    const file = try patchCmd(&sb, &.{ "diff", "--path", "b c.txt" });
    try expectHas(file.stdout, "+++ b/b c.txt\t\n");
    try testing.expect(std.mem.find(u8, file.stdout, "a.txt") == null);
    try expectOut(
        \\ a.txt   |     1 +
        \\ b c.txt |     1 +
        \\ 2 files changed, 2 added, 0 deleted
        \\
    , try patchCmd(&sb, &.{ "diff", "--stat" }));

    const range = try patchCmd(&sb, &.{ "diff", "--range", "1..2" });
    try expectSuccess(range);
    try expectHas(range.stdout, " Add four\n-:  ------- > 2:  ");
    const as_json = try patchCmd(&sb, &.{ "diff", "--range", "1..2", "--json" });
    try expectSuccess(as_json);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, as_json.stdout, .{});
    const commits = v.object.get("commits").?.array.items;
    try testing.expectEqualStrings("same", commits[0].object.get("change").?.string);
    const whole = try patchCmd(&sb, &.{ "diff", "--json" });
    const d = try std.json.parseFromSliceLeaky(std.json.Value, arena, whole.stdout, .{});
    try testing.expectEqual(@as(i64, 2), d.object.get("revision").?.integer);
    try testing.expectEqual(@as(usize, 2), d.object.get("files").?.array.items.len);
    for ([_][]const []const u8{
        &.{ "diff", "--range", "1" },              &.{ "diff", "--range", "1..3" },
        &.{ "diff", "--range", "1..2", "--stat" }, &.{ "diff", "--color", "x" },
    }) |args| try testing.expectEqual(@as(u8, 1), (try patchCmd(&sb, args)).code);
}

/// Who runs what comes next.
fn become(sb: *Sandbox, name: []const u8) !void {
    const email = try std.fmt.allocPrint(sb.arena(), "{s}@example.com", .{name});
    for ([_][]const u8{ "GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME" }) |k| try sb.env.put(k, name);
    for ([_][]const u8{ "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL" }) |k|
        try sb.env.put(k, email);
}

/// The word after `prefix` in what a command printed.
fn wordAfter(out: Sandbox.Output, prefix: []const u8) ![]const u8 {
    try expectSuccess(out);
    try expectHas(out.stdout, prefix);
    const rest = out.stdout[std.mem.find(u8, out.stdout, prefix).? + prefix.len ..];
    return rest[0 .. std.mem.findAny(u8, rest, " :\n") orelse rest.len];
}

test "patch: comments on lines, drafts, a review, and where they are later" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    try withBranch(&sb);
    try become(&sb, "ada");
    const id = try wordAfter(try patchCmd(&sb, &.{"create"}), "Created patch ");
    try become(&sb, "bob");
    const on_line = try wordAfter(try patchCmd(&sb, &.{
        "comment", "--path", "a.txt", "--line", "4", "-m", "Why four?",
    }), "Added comment ");
    const draft = try wordAfter(try patchCmd(&sb, &.{
        "comment", id,    "--path",  "./a.txt", "--lines", "1-2",
        "--side",  "old", "--draft", "-m",      "Hm",
    }), "Drafted comment ");
    const answer = try wordAfter(try patchCmd(&sb, &.{
        "comment", "--reply-to", on_line, "--draft", "-m", "Because",
    }), "Drafted comment ");
    const listed = try std.fmt.allocPrint(
        arena,
        "{s} a.txt:1-2 (old): Hm\n{s} Because\n",
        .{ draft, answer },
    );
    try expectOut(listed, try patchCmd(&sb, &.{"drafts"}));
    const edited = try patchCmd(&sb, &.{ "drafts", "--edit", draft, "-m", "Really?" });
    try expectSuccess(edited);
    // Only here until the review.
    try testing.expect(
        std.mem.find(u8, (try patchCmd(&sb, &.{"show"})).stdout, "Really?") == null,
    );
    const with_drafts = try patchCmd(&sb, &.{"comments"});
    try expectHas(with_drafts.stdout, " (draft):\n  Really?\n");
    try expectOut(
        try std.fmt.allocPrint(arena, "Requested changes on revision 1 of patch {s} " ++
            "(2 comments)\n", .{id}),
        try patchCmd(&sb, &.{ "review", "--request-changes", "-m", "Not yet" }),
    );
    try expectOut("", try patchCmd(&sb, &.{"drafts"}));
    const shown = try patchCmd(&sb, &.{"show"});
    for ([_][]const u8{
        "\nReviews: bob requested changes on revision 1\n",
        "  [On a.txt:4 in revision 1]\n  Why four?\n",
        "  [On a.txt:1-2 (old) in revision 1]\n  Really?\n",
        "  [Requested changes on revision 1]\n  Not yet\n",
    }) |part| try expectHas(shown.stdout, part);
    try expectHas((try patchCmd(&sb, &.{"ls"})).stdout, "; changes requested by bob)");

    // The next revision has the line further down, and others in its place.
    try become(&sb, "ada");
    try addLine(&sb, "three and a half\nfour\n", "Between");
    try expectSuccess(try patchCmd(&sb, &.{"update"}));
    const now = try patchCmd(&sb, &.{ "comments", "--path", "a.txt" });
    try expectHas(now.stdout, try std.fmt.allocPrint(
        arena,
        "{s} a.txt:5\n  bob (",
        .{on_line},
    ));
    try expectHas(now.stdout, "\n    Because\n");
    try expectHas(now.stdout, " a.txt:1-2 (old)\n");
    const before = try patchCmd(&sb, &.{ "comments", "--at", "1" });
    try expectHas(before.stdout, " a.txt:4\n");
    // As the files are on disk, for an editor.
    try sb.write("a.txt", "zero\none\ntwo\nthree\nthree and a half\nfour\n");
    const on_disk = try patchCmd(&sb, &.{
        "comments", "--at", "worktree", "--path", "a.txt", "--json",
    });
    try expectSuccess(on_disk);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, on_disk.stdout, .{});
    try testing.expectEqualStrings("worktree", v.object.get("at").?.string);
    const thread = v.object.get("threads").?.array.items[0].object;
    const place = thread.get("place").?.object.get("lines").?.object;
    try testing.expectEqual(@as(i64, 6), place.get("first").?.integer);
    try sb.write("a.txt", "one\n");
    const gone = try patchCmd(&sb, &.{ "comments", "--at", "worktree" });
    try expectHas(gone.stdout, " a.txt:4 in revision 1, outdated\n");
    try sb.git(&.{ "checkout", "-q", "a.txt" });

    // Through any comment of it.
    try expectOut(
        try std.fmt.allocPrint(arena, "Thread {s} is resolved\n", .{on_line}),
        try patchCmd(&sb, &.{ "resolve", on_line }),
    );
    try expectHas((try patchCmd(&sb, &.{"comments"})).stdout, "a.txt:5 (resolved)\n");
    try expectHas(
        (try patchCmd(&sb, &.{ "resolve", id, on_line })).stdout,
        "already resolved",
    );
    try expectSuccess(try patchCmd(&sb, &.{ "unresolve", id, on_line }));

    const own = try patchCmd(&sb, &.{ "review", "--approve" });
    try expectSuccess(own);
    try expectHas(own.stderr, "it is your own patch");
    try become(&sb, "bob");
    const yes = try patchCmd(&sb, &.{ "review", "--approve", "--json" });
    try expectSuccess(yes);
    const said = try std.json.parseFromSliceLeaky(std.json.Value, arena, yes.stdout, .{});
    try testing.expect(said.object.get("comment").? == .string);
    try expectHas((try patchCmd(&sb, &.{"ls"})).stdout, "(fix into main; 1 approval)");
    const approved = try patchCmd(&sb, &.{"show"});
    try expectHas(approved.stdout, "ada approved revision 2 (their own, it doesn't count)\n");
    try expectHas(approved.stdout, "bob approved revision 2\n");

    try expectSuccess(try patchCmd(&sb, &.{ "comment", "--draft", "-m", "One" }));
    try expectSuccess(try patchCmd(&sb, &.{ "comment", "--draft", "-m", "Two" }));
    const one = try wordAfter(try patchCmd(&sb, &.{"drafts"}), "");
    try expectHas(
        (try patchCmd(&sb, &.{ "drafts", "--delete", one })).stdout,
        "Dropped 1 draft on patch ",
    );
    try expectHas((try patchCmd(&sb, &.{ "drafts", "--clear" })).stdout, "Dropped 1 draft on ");
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{"comment"}, "a text is required (-m)" },
        .{ &.{ "comment", "-m", " " }, "the text is empty" },
        .{ &.{ "comment", "-m", "x", "--line", "1" }, "--line needs --path" },
        .{ &.{ "comment", "-m", "x", "--path", "no" }, "the revision has no such file" },
        .{
            &.{ "comment", "-m", "x", "--path", "a.txt", "--line", "9" },
            "the file isn't that long",
        },
        .{ &.{ "comment", "-m", "x", "--path", "a.txt", "--line", "0" }, "--line takes a line" },
        .{ &.{ "comment", "-m", "x", "--reply-to", "0000000" }, "no such comment" },
        .{ &.{ "comments", "--at", "nope" }, "--at takes worktree, a revision or a commit" },
        .{ &.{"review"}, "say --approve" },
        .{ &.{ "review", "--comment" }, "nothing to say" },
        .{ &.{ "review", "--comment", "--approve" }, "say --approve" },
        .{ &.{ "drafts", "--clear" }, "no such draft" },
        .{ &.{"resolve"}, "which comment?" },
        .{ &.{ "show", "--approve" }, "--approve goes with review" },
        .{ &.{ "show", "--line", "1" }, "--line goes with comment" },
    }) |c| {
        const out = try patchCmd(&sb, c[0]);
        try testing.expectEqual(@as(u8, 1), out.code);
        try expectHas(out.stderr, c[1]);
    }
}

test "patch merge: onto the remote's base, or refused with nothing changed" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const hub = try sb.originHub();
    try withBranch(&sb);
    try sb.git(&.{ "push", "-q", "origin", "main", "fix" });
    const bug = try createdId(try gitIssue(&sb, &.{ "create", "Bug" }));
    const id = try wordAfter(
        try patchCmd(&sb, &.{ "create", "--draft", "--closes", bug }),
        "Created patch ",
    );
    const at_hub = &.{ "git", "--git-dir", hub, "rev-parse", "main" };
    const before = (try sb.run(at_hub)).stdout;

    const draft = try patchCmd(&sb, &.{ "merge", "--force" });
    try testing.expectEqual(@as(u8, 1), draft.code);
    try expectHas(draft.stderr, "not merged: it is a draft\n");
    try expectSuccess(try patchCmd(&sb, &.{"ready"}));
    try sb.write(".gitissuez", "[patches]\nrequiredApprovals = 1\n");
    const alone = try patchCmd(&sb, &.{"merge"});
    try testing.expectEqual(@as(u8, 1), alone.code);
    try expectHas(alone.stderr, "it has 0 of 1 approvals\n       --force merges it anyway\n");
    const why = try patchCmd(&sb, &.{ "merge", "--json" });
    try testing.expectEqual(@as(u8, 1), why.code);
    var v = try std.json.parseFromSliceLeaky(std.json.Value, arena, why.stdout, .{});
    try testing.expectEqualStrings("refused", v.object.get("outcome").?.string);
    try testing.expectEqual(@as(usize, 1), v.object.get("obstacles").?.array.items.len);

    const plan = try patchCmd(&sb, &.{ "merge", "--force", "--dry-run" });
    try expectSuccess(plan);
    try expectHas(plan.stdout, " can be merged into main\nWould close ");
    try testing.expectEqualStrings(before, (try sb.run(at_hub)).stdout);

    // The remote says no: main and the patch stay.
    const hook = try std.fmt.allocPrint(arena, "{s}/hooks/pre-receive", .{hub});
    try expectSuccess(try sb.run(&.{
        "sh", "-c",
        "printf '#!/bin/sh\\ngrep -q refs/heads/main || exit 0\\necho closed today >&2\\n" ++
            "exit 1\\n' > \"$1\" && chmod +x \"$1\"",
        "sh", hook,
    }));
    const refused = try patchCmd(&sb, &.{ "merge", "--force" });
    try testing.expectEqual(@as(u8, 1), refused.code);
    try expectHas(refused.stderr, "closed today");
    try testing.expectEqualStrings(before, (try sb.run(at_hub)).stdout);
    try expectHas((try patchCmd(&sb, &.{"ls"})).stdout, "[open]");
    try expectSuccess(try sb.run(&.{ "rm", hook }));

    try sb.git(&.{ "checkout", "-q", "--detach" });
    const done = try patchCmd(&sb, &.{ "merge", id, "--force", "--delete-branch" });
    const by = try wordAfter(done, " into main: ");
    try expectHas(done.stdout, "Closed ");
    try expectHas(done.stdout, "Deleted branch fix on origin\nDeleted branch fix\n");
    try expectHas((try sb.run(at_hub)).stdout, by);
    try testing.expectEqualStrings(
        (try sb.run(at_hub)).stdout,
        (try sb.run(&.{ "git", "rev-parse", "main" })).stdout,
    );
    try expectHas((try patchCmd(&sb, &.{ "show", id })).stdout, "[merged]\n");
    try expectHas((try gitIssue(&sb, &.{ "show", bug })).stdout, "[closed]");
    const again = try patchCmd(&sb, &.{ "merge", id });
    try testing.expectEqual(@as(u8, 1), again.code);
    try expectHas(again.stderr, "not merged: it is closed\n");

    // Both sides changed the same lines; without the remote.
    try sb.write(".gitissuez", "");
    try sb.git(&.{ "checkout", "-q", "main" });
    try sb.git(&.{ "checkout", "-q", "-b", "other" });
    try addLine(&sb, "4\n", "Digits");
    try sb.git(&.{ "checkout", "-q", "main" });
    try addLine(&sb, "FOUR\n", "Shout");
    const clash = try wordAfter(
        try patchCmd(&sb, &.{ "create", "--head", "other", "--base", "main" }),
        "Created patch ",
    );
    const both = try patchCmd(&sb, &.{ "merge", clash, "--no-remote" });
    try testing.expectEqual(@as(u8, 1), both.code);
    try expectHas(both.stderr, "both sides changed\n         a.txt\n");
    const fails = try patchCmd(&sb, &.{ "merge", clash, "--no-remote", "--ff-only" });
    try testing.expectEqual(@as(u8, 1), fails.code);
    try expectHas(fails.stderr, "can't just be fast-forwarded");
    try sb.git(&.{ "checkout", "-q", "other" });
    try sb.git(&.{ "reset", "-q", "--hard", "main" });
    try addLine(&sb, "FOUR\n5\n", "Digits");
    try expectSuccess(try patchCmd(&sb, &.{ "update", clash }));
    const squashed = try patchCmd(&sb, &.{
        "merge", clash, "--no-remote", "--squash", "-m", "Five", "--json",
    });
    try expectSuccess(squashed);
    v = try std.json.parseFromSliceLeaky(std.json.Value, arena, squashed.stdout, .{});
    try testing.expectEqualStrings("merged", v.object.get("outcome").?.string);
    try testing.expectEqualStrings("squash", v.object.get("strategy").?.string);
    const subject = try sb.run(&.{ "git", "log", "-1", "--format=%s", "main" });
    try testing.expectEqualStrings("Five\n", subject.stdout);
}

test "remote branches named issues/ are not issues" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    _ = try sb.originHub();
    try sb.git(&.{ "commit", "-q", "--allow-empty", "-m", "Fix login" });
    try sb.git(&.{ "push", "-q", "origin", "HEAD:refs/heads/issues/123-fix-login" });
    // The default refspec tracks it as refs/remotes/origin/issues/123-fix-login.
    try sb.git(&.{ "fetch", "-q", "origin" });
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Shared" }));

    const synced = try gitIssue(&sb, &.{ "sync", "origin" });
    try expectSuccess(synced);
    try testing.expect(std.mem.find(u8, synced.stdout, "uarantine") == null);
    try testing.expect(std.mem.find(u8, synced.stderr, "uarantine") == null);
    const branch = "refs/remotes/origin/issues/123-fix-login";
    try expectSuccess(try sb.run(&.{ "git", "rev-parse", "--verify", "-q", branch }));
}

test "a push the remote refuses" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const hub = try sb.originHub();
    const hook = try std.fmt.allocPrint(arena, "{s}/hooks/pre-receive", .{hub});
    try expectSuccess(try sb.run(&.{
        "sh", "-c",
        "printf '#!/bin/sh\\necho no issues here >&2\\nexit 1\\n' > \"$1\" && chmod " ++
            "+x \"$1\"",
        "sh", hook,
    }));
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Refused" }));

    // No retry rounds: the reason comes straight from the remote.
    const pushed = try gitIssue(&sb, &.{ "push", "origin" });
    try testing.expectEqual(@as(u8, 1), pushed.code);
    try testing.expect(
        std.mem.startsWith(u8, pushed.stderr, "error: failed to push issues to 'origin'\n"),
    );
    try testing.expect(std.mem.find(u8, pushed.stderr, "no issues here") != null);
}

test "push-check as a pre-receive hook, in git's quarantine" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const hub = try sb.originHub();
    const hook = try std.fmt.allocPrint(arena, "{s}/hooks/pre-receive", .{hub});
    const script = try std.fmt.allocPrint(
        arena,
        "#!/bin/sh\nexec '{s}' push-check --authors enforce --pusher-email {s}\n",
        .{ try sb.exe(paths.git_issue_exe), Sandbox.identity_email },
    );
    try expectSuccess(try sb.run(&.{
        "sh", "-c", "printf '%s' \"$2\" > \"$1\" && chmod +x \"$1\"", "sh", hook, script,
    }));
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Checked" }));
    const listed = try sb.run(&.{
        "git",
        "for-each-ref",
        "--format=%(refname:lstrip=2)",
        "refs/issues/",
    });
    const short = listed.stdout[0..8];
    try expectSuccess(try gitIssue(&sb, &.{ "comment", short, "-m", "More" }));
    const pushed = try gitIssue(&sb, &.{ "push", "origin" });
    try expectSuccess(pushed);

    // A rewind is refused, with the hook's reason.
    const refs = try sb.run(&.{ "git", "for-each-ref", "--format=%(refname)", "refs/issues/" });
    var names = std.mem.tokenizeScalar(u8, refs.stdout, '\n');
    const ref = names.next().?;
    const created = try sb.run(&.{ "git", "rev-list", "--max-parents=0", ref });
    const root = std.mem.trim(u8, created.stdout, "\n");
    const forced = try sb.run(&.{
        "git", "push", "-f", "origin", try std.fmt.allocPrint(arena, "{s}:{s}", .{ root, ref }),
    });
    testing.expect(forced.code != 0) catch |e| {
        std.debug.print("forced: {s}\n{s}\n", .{ forced.stdout, forced.stderr });
        return e;
    };
    try testing.expect(std.mem.find(u8, forced.stderr, "not a fast-forward") != null);

    // Someone else's commits are refused under enforce.
    try sb.env.put("GIT_AUTHOR_EMAIL", "mallory@example.invalid");
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Spoofed" }));
    const spoofed = try gitIssue(&sb, &.{ "push", "origin" });
    try testing.expectEqual(@as(u8, 1), spoofed.code);
    try testing.expect(std.mem.find(u8, spoofed.stderr, "isn't the pusher") != null);
}

test "an object git can't write" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    // root writes regardless of permissions.
    const uid = try sb.run(&.{ "id", "-u" });
    try expectSuccess(uid);
    if (std.mem.eql(u8, uid.stdout, "0\n")) return error.SkipZigTest;
    try sb.git(&.{ "commit", "-q", "--allow-empty", "-m", "initial" });

    // Every directory, not just the top one: upstream's test locks only
    // .git/objects, so an object landing in a fanout directory the first
    // commit made still gets written.
    try expectSuccess(try sb.run(&.{ "chmod", "-R", "a-w", ".git/objects" }));
    defer _ = sb.run(&.{ "chmod", "-R", "u+w", ".git/objects" }) catch {};

    const created = try gitIssue(&sb, &.{ "create", "Not written" });
    try testing.expectEqual(@as(u8, 1), created.code);
    try testing.expect(std.mem.startsWith(u8, created.stderr, "error: a git command failed\n"));
    try testing.expect(
        std.mem.find(u8, created.stderr, "git: error: insufficient permission") != null,
    );
    const refs = try sb.run(&.{ "git", "for-each-ref", "refs/issues" });
    try expectSuccess(refs);
    try testing.expectEqualStrings("", refs.stdout);
}

test "one remote per merge, push and sync" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    for ([_][]const u8{ "merge", "push", "sync" }) |verb| {
        const out = try gitIssue(&sb, &.{ verb, "origin", "upstream" });
        const want = try std.fmt.allocPrint(
            sb.arena(),
            "error: unexpected argument\nRun 'git issue {s} --help' for usage.\n",
            .{verb},
        );
        try expectFailure(out, 1, want);
    }
}

test "parallel writers" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const io = testing.io;
    const id = try createdId(try gitIssue(&sb, &.{ "create", "Contended" }));

    // Four commenters and four label adders, all at once.
    const writers = 8;
    var children: [writers]std.process.Child = undefined;
    var spawned: usize = 0;
    defer for (children[0..spawned]) |*c| c.kill(io);
    for (0..writers) |i| {
        const exe = try sb.exe(paths.git_issue_exe);
        const argv: []const []const u8 = if (i % 2 == 0)
            &.{ exe, "comment", id, "-m", try std.fmt.allocPrint(arena, "note {d}", .{i}) }
        else
            &.{ exe, "edit", id, "--add-label", try std.fmt.allocPrint(arena, "l{d}", .{i}) };
        children[i] = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = sb.repo },
            .environ_map = &sb.env,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        spawned += 1;
    }
    var ok: [writers]bool = undefined;
    for (&children, &ok) |*c, *o| {
        const term = try c.wait(io);
        o.* = term == .exited and term.exited == 0;
    }
    spawned = 0;

    const shown = try gitIssue(&sb, &.{ "show", id });
    try expectSuccess(shown);
    var successes: usize = 0;
    for (ok, 0..) |o, i| {
        if (!o) continue; // gave up after its CAS retries: allowed, reported
        successes += 1;
        const needle = if (i % 2 == 0)
            try std.fmt.allocPrint(arena, "note {d}", .{i})
        else
            try std.fmt.allocPrint(arena, "l{d}", .{i});
        testing.expect(std.mem.find(u8, shown.stdout, needle) != null) catch |err| {
            std.debug.print("lost update from writer {d}:\n{s}\n", .{ i, shown.stdout });
            return err;
        };
    }
    try testing.expect(successes > 0);
    try expectSuccess(try gitIssue(&sb, &.{"fsck"}));
}

test "sha256 and reftable" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const version = try sb.run(&.{ "git", "version" });
    const kinds = [_][]const u8{ "--object-format=sha256", "--ref-format=reftable" };
    for (kinds) |flag| {
        const reftable = std.mem.eql(u8, flag, "--ref-format=reftable");
        if (reftable and !atLeast(version.stdout, 2, 45)) continue;
        const repo = try std.fmt.allocPrint(arena, "{s}{s}", .{ sb.repo, flag[2..10] });
        const hub = try std.fmt.allocPrint(arena, "{s}-hub.git", .{repo});
        try sb.git(&.{ "init", "-q", flag, repo });
        try sb.git(&.{ "init", "-q", "--bare", flag, hub });
        try expectSuccess(try sb.runIn(repo, &.{ "git", "remote", "add", "origin", hub }));
        const id = try createdId(try gitIssueIn(&sb, repo, &.{ "create", "Formats", "-l", "bug" }));
        try expectSuccess(try gitIssueIn(&sb, repo, &.{ "comment", id, "-m", "hello" }));
        try expectSuccess(try gitIssueIn(&sb, repo, &.{ "state", id, "--close" }));
        try expectSuccess(try gitIssueIn(&sb, repo, &.{ "sync", "origin" }));
        const listed = try gitIssueIn(&sb, repo, &.{ "ls", "--all" });
        try testing.expect(std.mem.find(u8, listed.stdout, "[closed] Formats") != null);
        try expectSuccess(try gitIssueIn(&sb, repo, &.{"fsck"}));
        const on_hub = try sb.runIn(
            repo,
            &.{ "git", "--git-dir", hub, "for-each-ref", "refs/issues/" },
        );
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, on_hub.stdout, "\n"));
    }
}

fn atLeast(git_version_output: []const u8, major: u32, minor: u32) bool {
    var it = std.mem.tokenizeAny(u8, git_version_output, " .\n");
    _ = it.next(); // git
    _ = it.next(); // version
    const ma = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    const mi = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    return ma > major or (ma == major and mi >= minor);
}

fn have(sb: *Sandbox, tool: []const u8) bool {
    const out = sb.run(&.{ "sh", "-c", std.fmt.allocPrint(
        sb.arena(),
        "command -v {s}",
        .{tool},
    ) catch return false }) catch return false;
    return out.code == 0;
}

/// A remote's name that runs `touch pwned` in a shell that expands it.
const hostile_remote = "x$(touch${IFS}pwned)";

/// zsh's completion system for real: an interactive `zsh -f` in a
/// zpty, TAB pressed after each line. A `compadd` wrapper prints the
/// candidates as `@@a,b@@`; `CASE` separates the lines.
fn zshCompletes(sb: *Sandbox, dir: []const u8, id: []const u8) !void {
    const arena = sb.arena();
    const fdir = try std.fmt.allocPrint(arena, "{s}/zfunc", .{dir});
    try std.Io.Dir.cwd().createDirPath(testing.io, fdir);
    const script = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        try std.fmt.allocPrint(arena, "{s}/completion.zsh", .{dir}),
        arena,
        .limited(1 << 20),
    );
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/_git-issue", .{fdir}),
        .data = script,
    });
    const driver = try std.fmt.allocPrint(arena,
        \\zmodload zsh/zpty 2>/dev/null || {{ print SKIP; exit 0; }}
        \\zpty z 'zsh -f -i'
        \\step() {{ zpty -w z "$1"; zpty -w z 'print RE''ADY'; zpty -r z _ '*READY*'; }}
        \\step 'PS1="" PROMPT_EOL_MARK=""; fpath=({s} $fpath)'
        \\step 'autoload -Uz compinit; compinit -u -D'
        \\# Candidates of the calls that add them, not of _describe's filtering.
        \\step 'compadd() {{ if (( ! ${{@[(I)-[OAD]]}} )); then local -a m
        \\    builtin compadd -O m "$@"; (( $#m )) && print -r -- "@""@${{(j:,:)m}}@""@"
        \\    fi; builtin compadd "$@"; }}'
        \\for line in 'git-issue cr' 'git-issue create -p ' 'git-issue show ' \
        \\    'git-issue attach ' 'git-issue attach -m text ls ' 'git-issue show abcd ' \
        \\    'git-issue push ' 'git-issue mirror status '; do
        \\    zpty -w -n z "$line"$'\t'
        \\    out=""
        \\    for i in {{1..50}}; do
        \\        while zpty -r -t z chunk; do out+=$chunk; done
        \\        [[ $out == *@@*@@* ]] && break
        \\        sleep 0.1
        \\    done
        \\    zpty -w -n z $'\C-u'
        \\    step ':'
        \\    print -r -- CASE; print -r -- "${{out//$'\r'/}}"
        \\done
        \\zpty -d z
        \\
    , .{fdir});
    const path = try std.fmt.allocPrint(arena, "{s}/drive.zsh", .{dir});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = driver });
    const out = try sb.run(&.{ "zsh", "-f", path });
    try expectSuccess(out);
    if (std.mem.startsWith(u8, out.stdout, "SKIP")) return;
    var cases = std.mem.splitSequence(u8, out.stdout, "CASE\n");
    _ = cases.next();
    const want = [_]?[]const u8{
        "create",
        "low,medium,high,critical",
        id,
        "add,ls,cat,rename,rm,fetch",
        // After the subcommand: its arguments; -m's value doesn't count.
        id,
        // show takes one issue: options only.
        null,
        hostile_remote,
        "codeberg",
    };
    for (want) |w| {
        const case = cases.next() orelse return error.MissingCase;
        const first = firstCandidates(case) orelse "";
        if (w) |expected| {
            testing.expectEqualStrings(expected, first) catch |err| {
                std.debug.print("zsh completion case:\n{s}\n", .{case});
                return err;
            };
        } else {
            const offered = try std.fmt.allocPrint(arena, "@@{s}", .{id});
            try testing.expect(std.mem.find(u8, case, offered) == null);
        }
    }
}

/// The first non-empty `@@...@@` in zsh's output.
fn firstCandidates(text: []const u8) ?[]const u8 {
    var rest = text;
    while (std.mem.find(u8, rest, "@@")) |start| {
        const after = rest[start + 2 ..];
        const end = std.mem.find(u8, after, "@@") orelse return null;
        if (end > 0) return after[0..end];
        rest = after[end + 2 ..];
    }
    return null;
}

test "completions and man pages" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    try expectSuccess(try gitIssue(&sb, &.{ "create", "Completion target" }));
    const listed = try gitIssue(&sb, &.{ "ls", "-f", "oneline" });
    const id = listed.stdout[0..7];
    const dir = std.fs.path.dirname(sb.repo).?;
    // Names from the repository that a shell would run if it expanded them:
    // a remote, and a mirror of a cloned `.gitissuez` (which is ignored).
    try sb.git(&.{ "remote", "add", hostile_remote, "https://example.com/x" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/.gitissuez", .{sb.repo}),
        .data = "[mirror \"" ++ hostile_remote ++ "\"]\n\turl = github:acme/app\n" ++
            "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n",
    });

    for ([_][]const u8{ "bash", "zsh", "fish" }) |shell| {
        const script = try gitIssue(&sb, &.{ "completion", shell });
        try expectSuccess(script);
        const path = try std.fmt.allocPrint(arena, "{s}/completion.{s}", .{ dir, shell });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = script.stdout });
        if (!have(&sb, shell)) continue;
        const syntax = try sb.run(&.{ shell, "-n", path });
        testing.expectEqual(@as(u8, 0), syntax.code) catch |err| {
            std.debug.print("{s} -n: {s}\n", .{ shell, syntax.stderr });
            return err;
        };
    }

    const bin_dir = std.fs.path.dirname(try sb.exe(paths.git_issue_exe)).?;
    const old_path = sb.env.get("PATH") orelse "/usr/bin:/bin";
    const path_env = try std.fmt.allocPrint(arena, "{s}:{s}", .{ bin_dir, old_path });
    try sb.env.put("PATH", path_env);
    if (have(&sb, "bash")) {
        // COMP_WORDS by hand, as bash's completion would set them.
        const harness = try std.fmt.allocPrint(arena,
            \\. '{s}/completion.bash'
            \\t() {{ COMP_WORDS=("$@"); COMP_CWORD=$(( ${{#COMP_WORDS[@]}} - 1 )); COMPREPLY=();
            \\      _git_issue_command; echo "${{COMPREPLY[*]}}"; }}
            \\t git-issue cr
            \\t git-issue create -p ""
            \\t git-issue show ""
            \\t git-issue attach ""
            \\t git-issue attach -m text ls ""
            \\t git-issue attach cat abcd ""
            \\t git-issue show abcd ""
            \\t git-issue push ""
            \\t git-issue mirror status ""
            \\
        , .{dir});
        const out = try sb.run(&.{ "bash", "-c", harness });
        try expectSuccess(out);
        var lines = std.mem.splitScalar(u8, out.stdout, '\n');
        try testing.expectEqualStrings("create", lines.next().?);
        try testing.expectEqualStrings("low medium high critical", lines.next().?);
        try testing.expectEqualStrings(id, lines.next().?);
        try testing.expectEqualStrings("add ls cat rename rm fetch", lines.next().?);
        // After the subcommand: its arguments, and -m's value doesn't count.
        try testing.expectEqualStrings(id, lines.next().?);
        try testing.expectEqualStrings("", lines.next().?); // an attachment
        try testing.expectEqualStrings("", lines.next().?); // show takes one
        try testing.expectEqualStrings(hostile_remote, lines.next().?);
        try testing.expectEqualStrings("codeberg", lines.next().?);
    }
    if (have(&sb, "fish")) {
        const cmd = try std.fmt.allocPrint(
            arena,
            "source '{s}/completion.fish'; " ++
                "complete -C 'git-issue show '; complete -C 'git-issue cr'; echo ==; " ++
                "complete -C 'git-issue attach '; echo ==; " ++
                "complete -C 'git-issue attach -m text ls '; echo ==; " ++
                "complete -C 'git-issue show abcd '; echo ==; " ++
                "complete -C 'git-issue push '; echo ==; complete -C 'git-issue mirror status '",
            .{dir},
        );
        const out = try sb.run(&.{ "fish", "--no-config", "-c", cmd });
        try expectSuccess(out);
        // Not on stderr either: an unknown option fails only there.
        try testing.expectEqualStrings("", out.stderr);
        var parts = std.mem.splitSequence(u8, out.stdout, "==\n");
        const first = parts.next().?;
        try testing.expect(std.mem.find(u8, first, id) != null);
        try testing.expect(std.mem.find(u8, first, "create\t") != null);
        const subs = parts.next().?;
        try testing.expect(std.mem.startsWith(u8, subs, "add\t"));
        try testing.expect(std.mem.find(u8, subs, id) == null);
        try testing.expect(std.mem.startsWith(u8, parts.next().?, id));
        try testing.expectEqualStrings("", parts.next().?);
        try testing.expectEqualStrings(hostile_remote ++ "\n", parts.next().?);
        try testing.expectEqualStrings("codeberg\n", parts.next().?);
    }
    if (have(&sb, "zsh")) try zshCompletes(&sb, dir, id);
    // None of them ran the hostile names.
    const pwned = try std.fmt.allocPrint(arena, "{s}/pwned", .{sb.repo});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, pwned, .{}));

    const man = try std.fmt.allocPrint(arena, "{s}/man1", .{dir});
    try expectSuccess(try gitIssue(&sb, &.{ "__manpages", man }));
    if (have(&sb, "mandoc")) {
        var pages = try std.Io.Dir.cwd().openDir(testing.io, man, .{ .iterate = true });
        defer pages.close(testing.io);
        var it = pages.iterate();
        var n: usize = 0;
        while (try it.next(testing.io)) |entry| : (n += 1) {
            const page = try std.fmt.allocPrint(arena, "{s}/{s}", .{ man, entry.name });
            const lint = try sb.run(&.{ "mandoc", "-T", "lint", "-W", "warning", page });
            // The date is left out on purpose (reproducible pages).
            var warnings = std.mem.tokenizeScalar(u8, lint.stdout, '\n');
            while (warnings.next()) |w| if (std.mem.find(u8, w, "missing date") == null) {
                std.debug.print("mandoc: {s}\n", .{w});
                return error.ManPageLint;
            };
        }
        try testing.expect(n >= 15);
    }
}

test "tree and problems" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    // Distinct creation times: siblings are ordered by them.
    const at = struct {
        fn set(s: *Sandbox, t: []const u8) !void {
            try s.env.put("GIT_AUTHOR_DATE", t);
            try s.env.put("GIT_COMMITTER_DATE", t);
        }
    }.set;
    try at(&sb, "1700000001 +0000");
    const epic = try createdId(try gitIssue(&sb, &.{ "create", "Epic" }));
    try at(&sb, "1700000002 +0000");
    const blocker = try createdId(try gitIssue(&sb, &.{ "create", "Blocker" }));
    try at(&sb, "1700000003 +0000");
    const a = try createdId(try gitIssue(
        &sb,
        &.{ "create", "Task A", "--parent", epic, "--blocked-by", blocker },
    ));
    try at(&sb, "1700000004 +0000");
    const b = try createdId(try gitIssue(&sb, &.{ "create", "Task B", "--parent", epic }));
    try expectSuccess(try gitIssue(&sb, &.{ "state", b, "--close" }));

    // Closed issues without open descendants show with --all only. Progress
    // counts them either way.
    const tree = try gitIssue(&sb, &.{"tree"});
    try expectSuccess(tree);
    const want = try std.fmt.allocPrint(sb.arena(),
        \\{s} [open] Epic  (1/2 done)
        \\└── {s} [open] Task A  [blocked by {s}]
        \\{s} [open] Blocker
        \\
    , .{ epic, a, blocker, blocker });
    try testing.expectEqualStrings(want, tree.stdout);
    const full = try gitIssue(&sb, &.{ "tree", "--all" });
    const want_all = try std.fmt.allocPrint(sb.arena(),
        \\{s} [open] Epic  (1/2 done)
        \\├── {s} [open] Task A  [blocked by {s}]
        \\└── {s} [closed] Task B
        \\{s} [open] Blocker
        \\
    , .{ epic, a, blocker, b, blocker });
    try testing.expectEqualStrings(want_all, full.stdout);

    // Another writer adds an issue whose parent isn't here.
    const tip = try sb.run(&.{
        "sh", "-c",
        "printf 'Orphan\\n\\nState: open\\nX-Parent: 0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f\\n" ++
            "Format-Version: 1\\n' | git commit-tree $(git hash-object -t tree /dev/null)",
    });
    try expectSuccess(tip);
    const orphan_ref = "refs/issues/1e1e1e1e-1e1e-4e1e-8e1e-1e1e1e1e1e1e";
    try sb.git(&.{ "update-ref", orphan_ref, std.mem.trimEnd(u8, tip.stdout, "\n") });

    const problems = try gitIssue(&sb, &.{ "ls", "--problems" });
    try expectSuccess(problems);
    try testing.expectEqualStrings(
        "1e1e1e1 [open] Orphan\n       problem: parent not found (0f0f0f0)\n",
        problems.stdout,
    );
    // `--format full` names milestones from the projection; its problems
    // still need --problems.
    const orphan_full = try gitIssue(&sb, &.{ "ls", "--format", "full" });
    try expectSuccess(orphan_full);
    try testing.expect(std.mem.find(u8, orphan_full.stdout, "1e1e1e1 [open] Orphan") != null);
    try testing.expect(std.mem.find(u8, orphan_full.stdout, "problem:") == null);
    const fsck = try gitIssue(&sb, &.{"fsck"});
    try expectSuccess(fsck); // noted, not an error
    try testing.expect(std.mem.find(u8, fsck.stderr, "note: 1e1e1e1: parent not found") != null);
}

test "ls --conflicts" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const hub = try sb.originHub();
    const other = try sb.clone("other", hub);

    const id = try createdId(try gitIssue(&sb, &.{ "create", "Contested", "-p", "low" }));
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "sync", "origin" }));
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "edit", id, "-p", "high" }));
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "sync", "origin" }));
    try expectSuccess(try gitIssue(&sb, &.{ "edit", id, "-p", "critical" }));
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));

    const listed = try gitIssue(&sb, &.{ "ls", "--conflicts" });
    try expectSuccess(listed);
    try testing.expect(std.mem.startsWith(u8, listed.stdout, id));
    const line = "       conflict: Priority kept '";
    try testing.expect(std.mem.find(u8, listed.stdout, line) != null);
    const none = try gitIssue(&sb, &.{ "ls", "--conflicts", "-s", "closed" });
    try testing.expectEqualStrings("", none.stdout);
}

test "your order: --rank, --before and --after, ls --sort rank" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const a = try createdId(try gitIssue(&sb, &.{ "create", "A", "--rank", "m" }));
    const b = try createdId(try gitIssue(&sb, &.{ "create", "B" }));
    const c = try createdId(try gitIssue(&sb, &.{ "create", "C" }));
    // Done work is another column: --before it leaves the open ones alone.
    const done = try createdId(try gitIssue(&sb, &.{ "create", "Done" }));
    try expectSuccess(try gitIssue(&sb, &.{ "close", done }));

    try expectSuccess(try gitIssue(&sb, &.{ "edit", c, "--before", a }));
    // After B, which has no key: B gets one too, after A's.
    try expectSuccess(try gitIssue(&sb, &.{ "edit", a, "--after", b, "-p", "high" }));
    const listed = try gitIssue(&sb, &.{ "ls", "--sort", "rank", "-f", "oneline" });
    try expectSuccess(listed);
    const want = try std.fmt.allocPrint(sb.arena(), "{s} open C\n{s} open B\n{s} open A\n", .{
        c[0..7],
        b[0..7],
        a[0..7],
    });
    try testing.expectEqualStrings(want, listed.stdout);
    const shown = try gitIssue(&sb, &.{ "show", a });
    try testing.expect(std.mem.find(u8, shown.stdout, "Priority: high") != null);
    try testing.expect(std.mem.find(u8, shown.stdout, "Rank:    ") != null);

    try expectFailure(
        try gitIssue(&sb, &.{ "edit", a, "--rank", "a0" }),
        1,
        "error: --rank takes 0-9 and a-z, at most 128 bytes, not ending in 0, not 'a0'\n",
    );
    try expectFailure(
        try gitIssue(&sb, &.{ "edit", a, "--before", b, "--rank", "b" }),
        1,
        "error: --before and --after set the rank themselves\n",
    );
    // A deleted anchor has no place: refused, not to the top.
    try expectSuccess(try gitIssue(&sb, &.{ "delete", b }));
    const gone = try gitIssue(&sb, &.{ "edit", c, "--after", b });
    try testing.expectEqual(@as(u8, 1), gone.code);
    try expectSuccess(try gitIssue(&sb, &.{ "edit", a, "--no-rank" }));
    const json = try gitIssue(&sb, &.{ "show", a, "--json" });
    try testing.expect(std.mem.find(u8, json.stdout, "\"rank\": null") != null);
}

test "lifecycle commands" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const top = try createdId(try gitIssue(&sb, &.{ "create", "Top" }));
    const mid = try createdId(try gitIssue(&sb, &.{ "create", "Mid", "--parent", top }));
    const leaf = try createdId(try gitIssue(&sb, &.{ "create", "Leaf", "--parent", mid }));

    try expectSuccess(try gitIssue(&sb, &.{ "close", leaf, "--reason", "completed" }));
    try expectSuccess(try gitIssue(&sb, &.{ "reopen", leaf }));
    try expectSuccess(try gitIssue(&sb, &.{ "comment", leaf, "-m", "Tpyo" }));
    // The comment is the leaf's tip right now. --ids shows its ID.
    const pattern = try std.fmt.allocPrint(sb.arena(), "refs/issues/{s}*", .{leaf});
    const tip = try sb.run(&.{ "git", "for-each-ref", "--format=%(objectname)", pattern });
    const cid = tip.stdout[0..7];
    const ids = try gitIssue(&sb, &.{ "show", leaf, "--ids" });
    try testing.expect(std.mem.find(u8, ids.stdout, cid) != null);
    try expectSuccess(try gitIssue(&sb, &.{ "comment", leaf, "--edit", cid, "-m", "Typo fixed" }));
    var shown = try gitIssue(&sb, &.{ "show", leaf });
    try testing.expect(std.mem.find(u8, shown.stdout, "(edited):\n  Typo fixed") != null);
    try expectSuccess(try gitIssue(&sb, &.{ "comment", leaf, "--delete", cid }));
    shown = try gitIssue(&sb, &.{ "show", leaf });
    try testing.expect(std.mem.find(u8, shown.stdout, "Typo fixed") == null);

    const refused = try gitIssue(&sb, &.{ "delete", mid });
    try testing.expectEqual(@as(u8, 1), refused.code);
    const why = "sub-issues that aren't deleted";
    try testing.expect(std.mem.find(u8, refused.stderr, why) != null);
    try expectSuccess(try gitIssue(&sb, &.{ "delete", leaf }));
    try expectSuccess(try gitIssue(&sb, &.{ "delete", mid }));
    const listed = try gitIssue(&sb, &.{ "ls", "-f", "oneline" });
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, listed.stdout, "\n"));
    const gone = try gitIssue(&sb, &.{ "ls", "--deleted", "-f", "oneline" });
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, gone.stdout, "\n"));
    // Restoring the leaf under its deleted parent is allowed and reported.
    try expectSuccess(try gitIssue(&sb, &.{ "restore", leaf }));
    const tree = try gitIssue(&sb, &.{"tree"});
    try testing.expect(std.mem.find(u8, tree.stdout, "Leaf") != null); // lifted to Top
    try testing.expect(std.mem.find(u8, tree.stdout, "Mid") == null);
    const problems = try gitIssue(&sb, &.{ "ls", "--problems" });
    try testing.expect(std.mem.find(u8, problems.stdout, "parent is deleted") != null);
}

test "milestone commands and sync" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const hub = try sb.originHub();
    const other = try sb.clone("other", hub);

    const create = [_][]const u8{ "milestone", "create", "v1.0", "--due", "2026-12-01" };
    const created = try gitIssue(&sb, &create);
    try expectSuccess(created);
    try testing.expect(std.mem.startsWith(u8, created.stdout, "Created milestone "));
    try expectSuccess(try gitIssue(&sb, &.{ "init", "origin" }));
    const fetch = try sb.run(&.{ "git", "config", "--get-all", "remote.origin.fetch" });
    const spec = "+refs/milestones/*:refs/remotes/origin/milestones/*";
    try testing.expect(std.mem.find(u8, fetch.stdout, spec) != null);
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));

    // The other clone gets it, completes it, pushes it back.
    const merged = try gitIssueIn(&sb, other, &.{ "sync", "origin" });
    try expectSuccess(merged);
    try testing.expect(std.mem.find(u8, merged.stdout, "Created milestone ") != null);
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "milestone", "complete", "v1.0" }));
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "sync", "origin" }));
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));

    const ls = try gitIssue(&sb, &.{ "milestone", "ls", "--all" });
    const line = "[completed] v1.0  (due 2026-12-01)";
    try testing.expect(std.mem.find(u8, ls.stdout, line) != null);
    const open = try gitIssue(&sb, &.{ "milestone", "ls" });
    try testing.expectEqualStrings("", open.stdout);
}

test "milestone names stay apart; two clones' come together and fsck notes them (b738c29)" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const hub = try sb.originHub();
    const other = try sb.clone("other", hub);
    const taken = "error: an open or completed milestone has that name already; pick another " ++
        "name, or rename or retire that one (see 'git issue milestone ls --all')\n";

    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "create", "v2" }));
    try expectFailure(try gitIssue(&sb, &.{ "milestone", "create", "v2" }), 1, taken);
    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "create", "v3" }));
    try expectFailure(
        try gitIssue(&sb, &.{ "milestone", "edit", "v3", "--name", "v2" }),
        1,
        taken,
    );
    try expectSuccess(try gitIssue(&sb, &.{ "init", "origin" }));
    try expectSuccess(try gitIssue(&sb, &.{ "sync", "origin" }));

    // The other clone made one too: after the merge it has both, and fsck
    // says so without failing.
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "milestone", "create", "v2" }));
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "sync", "origin" }));
    const fsck = try gitIssueIn(&sb, other, &.{"fsck"});
    try expectSuccess(fsck);
    try testing.expect(std.mem.find(u8, fsck.stderr, "has the name 'v2' too; rename or " ++
        "retire one (see 'git issue milestone edit --name')\n") != null);
}

test "issues in milestones" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "create", "v1" }));
    const epic = try createdId(try gitIssue(&sb, &.{ "create", "Epic", "--milestone", "v1" }));
    const task = try createdId(try gitIssue(&sb, &.{ "create", "Task", "--parent", epic }));

    // By name: the catalog ID is written next to the readable name.
    const log = try sb.run(&.{ "git", "log", "--all", "--format=%B" });
    try testing.expect(std.mem.find(u8, log.stdout, "Milestone: v1\n") != null);
    try testing.expect(std.mem.find(u8, log.stdout, "X-Milestone-Mode: explicit\n") != null);

    const show = try gitIssue(&sb, &.{ "milestone", "show", "v1" });
    try expectSuccess(show);
    try testing.expect(std.mem.find(u8, show.stdout, "Progress: 0/1 done\n") != null);
    try testing.expect(std.mem.find(u8, show.stdout, "Issues (2):\n") != null);

    try expectFailure(
        try gitIssue(&sb, &.{ "milestone", "complete", "v1" }),
        1,
        "error: the milestone still has open issues; close or move them first " ++
            "(see 'git issue milestone show')\n",
    );
    try expectSuccess(try gitIssue(&sb, &.{ "close", task }));
    try expectSuccess(try gitIssue(&sb, &.{ "close", epic }));
    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "complete", "v1" }));
    try expectFailure(
        try gitIssue(&sb, &.{ "reopen", epic }),
        1,
        "error: the milestone is completed; reopen it first ('git issue milestone reopen')\n",
    );
    try expectFailure(
        try gitIssue(&sb, &.{ "create", "Late", "--milestone", "v1" }),
        1,
        "error: milestone 'v1' is completed; reopen it first\n",
    );

    // Unknown names stay text (as upstream writes them), with a hint.
    const free = try gitIssue(&sb, &.{ "create", "Free", "--milestone", "someday" });
    try expectSuccess(free);
    try testing.expectEqualStrings(
        "hint: no open milestone is named 'someday'; it is kept as text only " ++
            "(see 'git issue milestone ls')\n",
        free.stderr,
    );
}

test "a renamed milestone shows its new name (GH #61)" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "create", "Old name" }));
    const first = try createdId(
        try gitIssue(&sb, &.{ "create", "first", "--milestone-id", "Old name" }),
    );
    const child = try createdId(try gitIssue(&sb, &.{ "create", "child", "--parent", first }));
    try expectSuccess(
        try gitIssue(&sb, &.{ "milestone", "edit", "Old name", "--name", "New name" }),
    );
    _ = try createdId(try gitIssue(&sb, &.{ "create", "second", "--milestone-id", "New name" }));
    const free = try createdId(try gitIssue(&sb, &.{ "create", "free", "--milestone", "someday" }));

    const show = try gitIssue(&sb, &.{ "show", first });
    try expectSuccess(show);
    try testing.expect(std.mem.find(u8, show.stdout, "Milestone: New name\n") != null);
    try testing.expect(std.mem.find(u8, show.stdout, "Old name") == null);
    // Inherited from the parent, which the child doesn't store.
    const inherited = try gitIssue(&sb, &.{ "show", child });
    try expectSuccess(inherited);
    const line = "Milestone: New name (inherited)\n";
    try testing.expect(std.mem.find(u8, inherited.stdout, line) != null);
    // No link: the text as written.
    const text = try gitIssue(&sb, &.{ "show", free });
    try testing.expect(std.mem.find(u8, text.stdout, "Milestone: someday\n") != null);

    const ls = try gitIssue(&sb, &.{ "ls", "--format", "full" });
    try expectSuccess(ls);
    try testing.expect(std.mem.find(u8, ls.stdout, "milestone:Old name") == null);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, ls.stdout, "milestone:New name"));

    const json = try gitIssue(&sb, &.{ "show", first, "--json" });
    try expectSuccess(json);
    const o = (try std.json.parseFromSliceLeaky(std.json.Value, arena, json.stdout, .{})).object;
    try testing.expectEqualStrings("New name", o.get("milestone").?.string);
    try testing.expectEqualStrings("New name", o.get("effective_milestone").?.string);
    // The rename restated it, for upstream.
    try testing.expectEqualStrings("New name", o.get("fields").?.object.get("Milestone").?.string);
    const cj = try gitIssue(&sb, &.{ "show", child, "--json" });
    const c = (try std.json.parseFromSliceLeaky(std.json.Value, arena, cj.stdout, .{})).object;
    try testing.expect(c.get("milestone").? == .null);
    try testing.expectEqualStrings("New name", c.get("effective_milestone").?.string);
}

test "forge IDs: show and --json name an issue's IDs on .gitissuez's mirrors" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const path = try std.fmt.allocPrint(arena, "{s}/.gitissuez", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" ++
            "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n",
    });
    const id = try createdId(try gitIssue(&sb, &.{ "create", "Mirrored" }));
    // What an export records, as a commit of its own.
    const ref = std.mem.trimEnd(u8, (try sb.run(&.{
        "git", "for-each-ref", "--format=%(refname)", "refs/issues/",
    })).stdout, "\n");
    const tree = std.mem.trimEnd(u8, (try sb.run(&.{
        "git", "hash-object", "-t", "tree", "-w", "/dev/null",
    })).stdout, "\n");
    for ([_][]const u8{ "github:acme/app#40", "forgejo:acme/app#7" }) |pid| {
        const msg = try std.fmt.allocPrint(arena, "Record export\n\nProvider-ID: {s}\n", .{pid});
        const out = try sb.run(&.{ "git", "commit-tree", tree, "-p", ref, "-m", msg });
        try expectSuccess(out);
        const tip = std.mem.trimEnd(u8, out.stdout, "\n");
        try sb.git(&.{ "update-ref", ref, tip });
    }

    const show = try gitIssue(&sb, &.{ "show", id });
    try expectSuccess(show);
    try testing.expect(std.mem.find(u8, show.stdout, "Forges:  gh#40, codeberg#7\n") != null);
    // Named by them, the mirror by alias or name.
    for ([_][]const u8{ "gh#40", "GH#40", "codeberg#7", "github:acme/app#40" }) |forge_id| {
        const by = try gitIssue(&sb, &.{ "show", forge_id });
        try expectSuccess(by);
        try testing.expect(std.mem.find(u8, by.stdout, "Mirrored") != null);
    }
    const missing = try gitIssue(&sb, &.{ "show", "gh#41" });
    try testing.expectEqual(@as(u8, 1), missing.code);
    const json = try gitIssue(&sb, &.{ "show", id, "--json" });
    try expectSuccess(json);
    const o = (try std.json.parseFromSliceLeaky(std.json.Value, arena, json.stdout, .{})).object;
    const ids = o.get("forge_ids").?.array.items;
    try testing.expectEqual(@as(usize, 2), ids.len);
    try testing.expectEqualStrings("github", ids[0].object.get("mirror").?.string);
    try testing.expectEqualStrings("gh#40", ids[0].object.get("id").?.string);
    try testing.expectEqual(@as(i64, 40), ids[0].object.get("number").?.integer);
    try testing.expectEqualStrings(
        "https://codeberg.org/acme/app/issues/7",
        ids[1].object.get("url").?.string,
    );
}

test "attachments" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    // A 1x1 PNG (format/attachment.zig `samples.png`).
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01" ++
        "\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x00IEND\xaeB`\x82";
    const path = try std.fmt.allocPrint(arena, "{s}/shot.png", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = png });
    const id = try createdId(try gitIssue(&sb, &.{ "create", "Shots" }));

    try expectSuccess(try gitIssue(&sb, &.{ "comment", id, "-m", "Look", "--attach", path }));
    try expectFailure(
        try gitIssue(&sb, &.{ "attach", "add", id, "build.zig.zon" }),
        1,
        "error: cannot read 'build.zig.zon': no such file\n",
    );
    const ls = try gitIssue(&sb, &.{ "attach", "ls", id });
    try expectSuccess(ls);
    try testing.expect(std.mem.find(u8, ls.stdout, "image/png   45 B  shot.png") != null);
    const att = ls.stdout[0..7];
    const cat = try gitIssue(&sb, &.{ "attach", "cat", id, att });
    try expectSuccess(cat);
    try testing.expectEqualSlices(u8, png, cat.stdout);
    const show = try gitIssue(&sb, &.{ "show", id });
    try testing.expect(std.mem.find(u8, show.stdout, "Attachments (1):\n") != null);
    try testing.expect(std.mem.find(u8, show.stdout, "  [attached ") != null);

    // The bytes are in the library's store, not git-lfs's.
    const sha = "6422564120b76bbc05819b296f96f7e82593e60bb33f3ecf2abaad1cdbf85339";
    const stored = try std.fmt.allocPrint(
        arena,
        "{s}/.git/issuez/lfs/objects/64/22/{s}",
        .{ sb.repo, sha },
    );
    try std.Io.Dir.cwd().access(testing.io, stored, .{});

    // Losing the derived ref: fsck notes it, --repair brings it back.
    const refs = try sb.run(&.{
        "git", "for-each-ref", "--format=%(refname)", "refs/attachments/",
    });
    const derived = std.mem.trimEnd(u8, refs.stdout, "\n");
    try sb.git(&.{ "update-ref", "-d", derived });
    const fsck = try gitIssue(&sb, &.{ "fsck", "-q" });
    try expectSuccess(fsck);
    const note = "is missing (run 'git issue fsck --repair')";
    try testing.expect(std.mem.find(u8, fsck.stderr, note) != null);
    try expectSuccess(try gitIssue(&sb, &.{ "fsck", "--repair", "-q" }));
    const tree = try std.fmt.allocPrint(arena, "{s}^{{tree}}", .{derived});
    const back = try sb.run(&.{ "git", "cat-file", "-p", tree });
    try testing.expect(std.mem.find(u8, back.stdout, ".png") != null);
}

test "attachments over git-lfs" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    if (!have(&sb, "git-lfs")) return error.SkipZigTest;
    const arena = sb.arena();
    const hub = try sb.hub();
    const url = try std.fmt.allocPrint(arena, "file://{s}", .{hub});
    try sb.git(&.{ "remote", "add", "origin", url });
    const other = try sb.clone("other", url);
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01" ++
        "\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x00IEND\xaeB`\x82";
    const path = try std.fmt.allocPrint(arena, "{s}/shot.png", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = png });

    // With git-lfs's pre-push hook, which would refuse the derived ref of
    // an attachment removed before its first push.
    try expectSuccess(try sb.runIn(sb.repo, &.{ "git", "lfs", "install", "--local" }));
    try expectSuccess(try gitIssue(&sb, &.{ "init", "origin" }));
    const id = try createdId(try gitIssue(&sb, &.{ "create", "Shots" }));
    // Other bytes, so its object is in no store but the derived history.
    const other_path = try std.fmt.allocPrint(arena, "{s}/old.png", .{sb.repo});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = other_path, .data = png ++ "x" });
    const first = try gitIssue(&sb, &.{ "attach", "add", id, other_path });
    try expectSuccess(first);
    const first_id = first.stdout["Attached ".len..][0..7];
    try expectSuccess(try gitIssue(&sb, &.{ "attach", "rm", id, first_id }));
    try expectSuccess(try gitIssue(&sb, &.{ "attach", "add", id, path }));
    const synced = try gitIssue(&sb, &.{ "sync", "origin" });
    try expectSuccess(synced);
    const uploaded = "Uploaded 1 attachment object(s) to origin's LFS server.";
    try testing.expect(std.mem.find(u8, synced.stdout, uploaded) != null);

    try expectSuccess(try gitIssueIn(&sb, other, &.{ "init", "origin" }));
    try expectSuccess(try gitIssueIn(&sb, other, &.{ "sync", "origin" }));
    const ls = try gitIssueIn(&sb, other, &.{ "attach", "ls", id });
    try testing.expect(std.mem.find(u8, ls.stdout, "(bytes not here)") != null);
    const att = ls.stdout[0..7];
    // git-lfs reads the derived ref, so fetch rebuilds a missing one first.
    const derived = try sb.runIn(other, &.{
        "git", "for-each-ref", "--format=%(refname)", "refs/attachments/",
    });
    try expectSuccess(derived);
    const name = std.mem.trimEnd(u8, derived.stdout, "\n");
    try expectSuccess(try sb.runIn(other, &.{ "git", "update-ref", "-d", name }));
    const fetched = try gitIssueIn(&sb, other, &.{ "attach", "fetch", id });
    try expectSuccess(fetched);
    try testing.expectEqualStrings("Fetched 1 attachment(s).\n", fetched.stdout);
    const cat = try gitIssueIn(&sb, other, &.{ "attach", "cat", id, att });
    try expectSuccess(cat);
    try testing.expectEqualSlices(u8, png, cat.stdout);

    // `git lfs prune` empties git-lfs's store, since it ignores custom refs.
    // Our own store keeps the bytes.
    try expectSuccess(try sb.runIn(other, &.{ "git", "commit", "-q", "--allow-empty", "-m", "x" }));
    try expectSuccess(try sb.runIn(other, &.{
        "git",                   "-c",                           "lfs.fetchrecentrefsdays=0",
        "-c",                    "lfs.fetchrecentcommitsdays=0", "-c",
        "lfs.pruneoffsetdays=0", "lfs",                          "prune",
    }));
    const after = try gitIssueIn(&sb, other, &.{ "attach", "cat", id, att });
    try expectSuccess(after);
    try testing.expectEqualSlices(u8, png, after.stdout);
}

test "json output" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    const parse = struct {
        fn f(a: std.mem.Allocator, out: Sandbox.Output) !std.json.Value {
            try expectSuccess(out);
            return std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
        }
    }.f;
    const id = try createdId(
        try gitIssue(&sb, &.{ "create", "Epic", "-l", "ui", "-p", "high" }),
    );
    const child = try gitIssue(&sb, &.{ "create", "Child", "--parent", id, "--due", "2026-12-01" });
    try expectSuccess(child);
    try expectSuccess(try gitIssue(&sb, &.{ "comment", id, "-m", "Needle in a haystack" }));

    const ls = try parse(arena, try gitIssue(&sb, &.{ "ls", "--json" }));
    try testing.expectEqual(@as(usize, 2), ls.array.items.len);
    // Same-second creations: find them by title.
    const first_is_epic = std.mem.eql(u8, ls.array.items[0].object.get("title").?.string, "Epic");
    const epic = ls.array.items[if (first_is_epic) 0 else 1].object;
    try testing.expectEqualStrings("Epic", epic.get("title").?.string);
    try testing.expectEqualStrings("high", epic.get("priority").?.string);
    try testing.expectEqualStrings("ui", epic.get("labels").?.array.items[0].string);
    try testing.expectEqual(@as(i64, 0), epic.get("progress").?.object.get("closed").?.integer);
    const kid = ls.array.items[if (first_is_epic) 1 else 0].object;
    try testing.expectEqualStrings("2026-12-01", kid.get("due").?.string);
    try testing.expectEqualStrings(epic.get("id").?.string, kid.get("parent").?.string);

    const show = try parse(arena, try gitIssue(&sb, &.{ "show", id, "--json" }));
    const comments = show.object.get("comments").?.array.items;
    const subject = comments[0].object.get("subject").?.string;
    try testing.expectEqualStrings("Needle in a haystack", subject);
    try testing.expect(show.object.get("description") != null);
    // RFC 3339 with the author's offset.
    try testing.expect(std.mem.findScalar(u8, show.object.get("created").?.string, 'T') != null);

    const tree = try parse(arena, try gitIssue(&sb, &.{ "tree", "--json" }));
    try testing.expectEqual(@as(usize, 1), tree.array.items.len);
    const children = tree.array.items[0].object.get("children").?.array.items;
    try testing.expectEqual(@as(usize, 1), children.len);

    const found = try parse(arena, try gitIssue(&sb, &.{ "search", "haystack", "--json" }));
    try testing.expectEqual(@as(usize, 1), found.array.items.len);
    const status = try parse(arena, try gitIssue(&sb, &.{ "status", "--json" }));
    try testing.expectEqual(@as(usize, 0), status.object.get("remotes").?.array.items.len);

    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "create", "v1" }));
    try expectSuccess(try gitIssue(&sb, &.{ "edit", id, "--milestone", "v1" }));
    const ms = try parse(arena, try gitIssue(&sb, &.{ "milestone", "show", "v1", "--json" }));
    try testing.expectEqual(@as(usize, 2), ms.object.get("issues").?.array.items.len);
    try testing.expectEqual(@as(i64, 1), ms.object.get("progress").?.object.get("total").?.integer);

    // A bad workflow setting doesn't stop reads, only writes that need it.
    try sb.git(&.{ "config", "issue.workflowStates", "Not A Slug" });
    const listed = try gitIssue(&sb, &.{ "ls", "--json" });
    const again = try parse(arena, listed);
    try testing.expectEqual(@as(usize, 2), again.array.items.len);
    try testing.expect(std.mem.startsWith(u8, listed.stderr, "warning: issue.workflowStates"));
    const refused = try gitIssue(&sb, &.{ "edit", id, "--workflow", "doing" });
    try testing.expectEqual(@as(u8, 1), refused.code);
    try testing.expect(std.mem.startsWith(u8, refused.stderr, "error: issue.workflowStates"));
}

test "dates relative to today, in the local time zone" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const arena = sb.arena();
    // Fourteen hours ahead of UTC: the local date is often not UTC's.
    try sb.env.put("TZ", "XXX-14");
    const in = struct {
        /// The local date `days` from now, as YYYY-MM-DD.
        fn f(a: std.mem.Allocator, days: i64) ![]const u8 {
            const now = std.Io.Timestamp.now(testing.io, .real).toSeconds();
            const local: u64 = @intCast(now + 14 * 3600 + days * std.time.s_per_day);
            const day = (std.time.epoch.EpochSeconds{ .secs = local }).getEpochDay();
            const yd = day.calculateYearDay();
            const md = yd.calculateMonthDay();
            return std.fmt.allocPrint(
                a,
                "{d:0>4}-{d:0>2}-{d:0>2}",
                .{ yd.year, md.month.numeric(), md.day_index + 1 },
            );
        }
    }.f;

    const before = try in(arena, 3);
    try expectSuccess(
        try gitIssue(&sb, &.{ "create", "Soon", "--due", "+3d", "--start", "today" }),
    );
    const ls = try gitIssue(&sb, &.{ "ls", "--json" });
    try expectSuccess(ls);
    const issue = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        ls.stdout,
        .{},
    )).array.items[0].object;
    const due = issue.get("due").?.string;
    // Unless midnight passed in between.
    if (!std.mem.eql(u8, due, before)) try testing.expectEqualStrings(try in(arena, 3), due);
    try testing.expectEqual(@as(usize, 10), issue.get("start").?.string.len);

    try expectFailure(
        try gitIssue(&sb, &.{ "create", "Later", "--due", "soon" }),
        1,
        "error: --due must be a date as YYYY-MM-DD, or like today, +3d, fri, eom, not 'soon'\n",
    );
    const tomorrow = try in(arena, 1);
    try expectSuccess(try gitIssue(&sb, &.{ "milestone", "create", "v1", "--due", "tomorrow" }));
    const shown = try gitIssue(&sb, &.{ "milestone", "ls", "--json" });
    try expectSuccess(shown);
    const ms = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        shown.stdout,
        .{},
    )).array.items[0].object;
    const ms_due = ms.get("due").?.string;
    if (!std.mem.eql(u8, ms_due, tomorrow)) try testing.expectEqualStrings(
        try in(arena, 1),
        ms_due,
    );
}

test "show renders Markdown only when asked or on a terminal" {
    var sb = try Sandbox.init(.{});
    defer sb.deinit();
    const id = try createdId(try gitIssue(&sb, &.{
        "create", "Markdown", "-m", "# Plan\n\nSome **bold** text.\n\n[WIP",
    }));
    try expectSuccess(try gitIssue(&sb, &.{ "comment", id, "-m", "A *note*\n\n- one\n- two" }));

    // A pipe gets the text as it is.
    const piped = try gitIssue(&sb, &.{ "show", id });
    try expectSuccess(piped);
    try testing.expect(std.mem.find(u8, piped.stdout, "Some **bold** text.") != null);
    try testing.expect(std.mem.find(u8, piped.stdout, "\x1b[") == null);

    try sb.env.put("COLUMNS", "40");
    const styled = try gitIssue(&sb, &.{ "show", id, "--color", "always" });
    try expectSuccess(styled);
    try testing.expect(std.mem.find(u8, styled.stdout, "**") == null);
    try testing.expect(std.mem.find(u8, styled.stdout, "\x1b[0;1mbold\x1b[0m") != null);
    try testing.expect(std.mem.find(u8, styled.stdout, "[WIP\n") != null);
    // Comments keep their indent.
    try testing.expect(std.mem.find(u8, styled.stdout, "\n  A \x1b[0;3mnote\x1b[0m\n") != null);

    const raw = try gitIssue(&sb, &.{ "show", id, "--color", "always", "--raw" });
    try testing.expectEqualStrings(piped.stdout, raw.stdout);

    // An update's field lines stay, as written.
    try expectSuccess(try gitIssue(&sb, &.{ "edit", id, "--priority", "high" }));
    const update = try gitIssue(&sb, &.{ "show", id, "--color", "always" });
    try testing.expect(std.mem.find(u8, update.stdout, "\n  Priority: high\n") != null);

    try expectFailure(
        try gitIssue(&sb, &.{ "show", id, "--color", "sometimes" }),
        1,
        "error: --color takes auto, always or never\n",
    );
}
