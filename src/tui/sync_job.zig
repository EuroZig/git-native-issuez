//! One sync with a remote, as `git issue sync`, `merge` or `push` runs
//! it, summed up for the status line. Runs on any backend: the TUI's
//! worker thread opens its own, the tests run it inline on the simulator.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");

const sync = issuez.sync;

pub const Kind = enum {
    /// Fetch and merge, then push.
    sync,
    /// Fetch and merge only: what automatic syncs do.
    merge,
    push,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .sync => "sync",
            .merge => "fetch and merge",
            .push => "push",
        };
    }
};

/// What a sync did, in fixed buffers: it outlives the job's memory.
pub const Summary = struct {
    remote_buf: [256]u8 = undefined,
    remote_len: u16 = 0,
    kind: Kind = .sync,
    /// Started by `issue.autoSync`, not by the user.
    auto: bool = false,
    ok: bool = true,
    /// It fetched from the remote and merged, even if a push after failed.
    fetched: bool = false,
    /// Why it failed.
    message_buf: [400]u8 = undefined,
    message_len: u16 = 0,
    /// Issues and milestones created, fast-forwarded or merged here.
    incoming: u32 = 0,
    /// Pushed to the remote.
    outgoing: u32 = 0,
    /// Refused by this sync.
    quarantined: u32 = 0,
    /// Merged with fields still in conflict.
    conflicts: u32 = 0,
    /// Sent through the forge in place of a push (`issue.<remote>.send`):
    /// `outgoing` counts the writes there.
    sent: bool = false,
    /// Sent, not back from the remote yet.
    waiting: u32 = 0,
    /// Posted to the forge as you before the push (`sender.asMe`).
    as_me: u32 = 0,
    /// A push refused where the forge says you can't push: the question
    /// to ask ("Send your issues and comments to GitHub as @ada?"), and
    /// what `issue.<remote>.send` then says.
    offer_buf: [200]u8 = undefined,
    offer_len: u8 = 0,
    /// A forge a token would have done more with, and what for.
    sign_in: ?SignIn = null,

    pub const SignIn = struct {
        forge: issuez.import.contract.Forge,
        host_buf: [128]u8 = undefined,
        host_len: u8 = 0,
        purpose: issuez.auth.login.Purpose,

        pub fn host(s: *const SignIn) []const u8 {
            return s.host_buf[0..s.host_len];
        }
    };

    /// The first one stays.
    pub fn setSignIn(
        s: *Summary,
        forge: issuez.import.contract.Forge,
        host: []const u8,
        purpose: issuez.auth.login.Purpose,
    ) void {
        if (s.sign_in != null) return;
        var x: SignIn = .{ .forge = forge, .purpose = purpose };
        x.host_len = @intCast(@min(host.len, x.host_buf.len));
        @memcpy(x.host_buf[0..x.host_len], host[0..x.host_len]);
        s.sign_in = x;
    }

    pub fn remote(s: *const Summary) []const u8 {
        return s.remote_buf[0..s.remote_len];
    }

    pub fn message(s: *const Summary) []const u8 {
        return s.message_buf[0..s.message_len];
    }

    pub fn offer(s: *const Summary) []const u8 {
        return s.offer_buf[0..s.offer_len];
    }

    pub fn setOffer(s: *Summary, comptime format: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&s.offer_buf);
        w.print(format, args) catch return;
        s.offer_len = @intCast(w.end);
    }

    pub fn setRemote(s: *Summary, name: []const u8) void {
        s.remote_len = @intCast(@min(name.len, s.remote_buf.len));
        @memcpy(s.remote_buf[0..s.remote_len], name[0..s.remote_len]);
    }

    pub fn fail(s: *Summary, comptime format: []const u8, args: anytype) void {
        s.ok = false;
        s.message_len = @intCast(printCut(&s.message_buf, format, args).len);
    }

    fn add(s: *Summary, r: sync.MergeReport) void {
        for (r.entries) |e| switch (e.outcome) {
            .created, .fast_forwarded, .merged, .replaced => s.incoming += 1,
            .quarantined => if (!e.kept_local) {
                s.quarantined += 1;
            },
            .waiting => s.waiting += 1,
            .up_to_date, .local_ahead, .purged => {},
        };
        for (r.entries) |e| {
            if (e.conflicts.len > 0) s.conflicts += 1;
        }
    }
};

/// Into `buf`; too long, cut at a character, with an ellipsis.
pub fn printCut(buf: []u8, comptime format: []const u8, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print(format, args) catch {
        const ellipsis = "\u{2026}";
        var end = buf.len - ellipsis.len;
        while (end > 0 and buf[end] & 0xc0 == 0x80) end -= 1;
        @memcpy(buf[end..][0..ellipsis.len], ellipsis);
        return buf[0 .. end + ellipsis.len];
    };
    return w.buffered();
}

/// The note on what wasn't posted as you, with its leading " · ".
pub fn noteAsYou(w: *std.Io.Writer, s: *const Summary) void {
    const x = s.sign_in orelse return;
    if (x.purpose != .as_you) return;
    w.print(" · not posted as you: no token for {s}", .{x.host()}) catch {};
}

/// How long one ssh connection is kept for the next sync to reuse.
pub const ssh_persist_s = 300;

const ssh_base =
    "ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=2";

/// The ssh the sync's git runs, unless the user set their own: it never
/// prompts (the terminal is the TUI's), and gives up on a host that
/// doesn't answer within seconds. With `control_dir`, the first
/// connection to a host is shared by the fetch, the push and the syncs of
/// the next few minutes, so each pays the handshake once.
pub fn sshCommand(buf: []u8, control_dir: ?[]const u8) []const u8 {
    const dir = control_dir orelse return ssh_base;
    return std.fmt.bufPrint(
        buf,
        ssh_base ++ " -o ControlMaster=auto -o ControlPath={s}/%C -o ControlPersist={d}",
        .{ dir, ssh_persist_s },
    ) catch ssh_base;
}

/// A socket path's longest, macOS's: `sockaddr_un.sun_path`, with its 0.
const max_socket_path = 104;
/// What ssh adds to the socket directory: `/` and `%C`, 40 hex digits,
/// then while it sets up a master a temporary suffix, `.` and 16 more.
const socket_suffix = 1 + 40 + 1 + 16;

/// The directory for the shared ssh sockets, null if there is none to
/// trust: `$XDG_RUNTIME_DIR/issuez`, else `/tmp/issuez-<uid>`, made if
/// missing. Another user who could enter it could make our ssh talk
/// through their socket, so it must be a directory, not a link, ours,
/// and closed to everyone else. Short enough for the sockets too.
pub fn controlDir(io: std.Io, buf: []u8, runtime_dir: ?[]const u8, uid: u32) ?[:0]const u8 {
    const dir = if (runtime_dir) |r|
        std.fmt.bufPrintSentinel(
            buf,
            "{s}/issuez",
            .{std.mem.trimEnd(u8, r, "/")},
            0,
        ) catch return null
    else
        std.fmt.bufPrintSentinel(buf, "/tmp/issuez-{d}", .{uid}, 0) catch return null;
    if (dir.len + socket_suffix + 1 > max_socket_path or !std.fs.path.isAbsolute(dir)) return null;
    // It goes unquoted into `GIT_SSH_COMMAND`, which a shell runs, and
    // into ssh's `ControlPath`, which expands `%` and splits on spaces.
    for (dir) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '.', '_', '-' => {},
        else => return null,
    };
    std.Io.Dir.cwd().createDir(io, dir, @fromBackingInt(@intCast(0o700))) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return null,
    };
    return if (isPrivateDir(dir, uid)) dir else null;
}

/// A directory, not a link to one, owned by `uid`, that nobody else may
/// enter, read or write.
fn isPrivateDir(path: [*:0]const u8, uid: u32) bool {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx: linux.Statx = undefined;
        const rc = linux.statx(
            linux.AT.FDCWD,
            path,
            linux.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true, .MODE = true, .UID = true },
            &stx,
        );
        if (linux.errno(rc) != .SUCCESS) return false;
        return linux.S.ISDIR(stx.mode) and stx.uid == uid and stx.mode & 0o077 == 0;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstatat(std.c.AT.FDCWD, path, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return false;
        return std.c.S.ISDIR(st.mode) and st.uid == uid and st.mode & 0o077 == 0;
    }
}

/// The user ID, for the socket directory.
pub fn currentUid() u32 {
    if (builtin.os.tag == .linux) return std.os.linux.getuid();
    return std.c.getuid();
}

/// Whether `ssh -V` says OpenSSH 8.4 or newer. Older ones keep git's
/// stderr open in the master they leave running for the next sync, and
/// git's output only ends when the master exits, minutes later.
pub fn sshSharesSafely(version: []const u8) bool {
    const at = std.mem.find(u8, version, "OpenSSH_") orelse return false;
    var it = std.mem.tokenizeAny(u8, version[at + "OpenSSH_".len ..], ".p, ");
    const major = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    const minor = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    return major > 8 or (major == 8 and minor >= 4);
}

/// A push this soon after a fetch skips fetching again: what the remote
/// had is still known, and a push the remote moved under is rejected and
/// merged anyway.
pub const fetch_fresh_s = 60;

/// Sending through the forge as you: the front end connects to the forge
/// and runs `issuez.mirror.Sender`.
pub const Send = struct {
    pub const Hook = *const fn (
        context: *anyopaque,
        arena: Allocator,
        remote: []const u8,
        out: *Summary,
    ) void;

    context: *anyopaque,
    /// In place of a push, for a clone that can't push
    /// (`issue.<remote>.send`): sets `outgoing`, or fails `out`.
    run: Hook,
    /// Before the push, where `issuez.mirror.sender.asMe` says: sends as
    /// you and links what went (`Sender.link`); sets `as_me`. Never fails
    /// the sync.
    author: ?Hook = null,
    /// After a refused push, with `issue.<remote>.send` unset: asks the
    /// forge, and sets the offer when you can't push there.
    offer: ?Hook = null,
};

/// Runs `kind` against `remote` on `backend`. Never fails: errors are in
/// the summary, with git's own words when it has some. `fetched` says the
/// last fetch from `remote` is fresh: a push then doesn't fetch again.
pub fn run(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    remote: []const u8,
    kind: Kind,
    auto: bool,
    fetched: bool,
    progress: ?sync.Progress,
    send: ?Send,
) Summary {
    var out: Summary = .{ .kind = kind, .auto = auto };
    out.setRemote(remote);
    const s = issuez.Sync(B).init(backend);
    const sender = issuez.mirror.sender;
    const sending = sender.configured(B, backend, arena, remote);
    // What was sent through the forge comes back in the remote's copy.
    var emails: [1][]const u8 = .{""};
    const id_email = if (backend.identity(arena)) |id| id.author.email else |_| "";
    emails[0] = id_email;
    const key = sender.remoteKeyOf(arena, remote) catch remote;
    const mine = emails[0..@intFromBool(id_email.len > 0)];
    var checker = issuez.mirror.delivery.Checker(B).init(backend, key, mine);
    // One that can push sends its own new issues and comments as you first.
    const cfg = issuez.repo_config.load(B, arena, backend) catch null;
    const cfg_ptr: ?*const issuez.repo_config.RepoConfig = if (cfg) |*c| c else null;
    const as_me = sender.asMe(B, backend, arena, remote, cfg_ptr, false) != null;
    checker.author = as_me;
    checker.repository = sender.targetOf(B, backend, arena, remote, cfg_ptr);
    const merge_options: sync.MergeOptions = .{
        .progress = progress,
        .delivery = if (checker.repository != null) checker.delivery() else null,
    };
    const err: anyerror = blk: {
        if (sending == true and kind != .merge) {
            if (kind == .sync) {
                out.add(s.merge(arena, remote, merge_options) catch |e| break :blk e);
                out.fetched = true;
            }
            out.sent = true;
            const hook = send orelse {
                out.fail("sending to the forge for {s}: run git issue sync {s} in a terminal", .{
                    remote, remote,
                });
                return out;
            };
            hook.run(hook.context, arena, remote, &out);
            return out;
        }
        switch (kind) {
            .sync => {
                const merged = s.merge(arena, remote, merge_options) catch |e| break :blk e;
                out.add(merged);
                out.fetched = true;
                if (as_me) if (send) |h| if (h.author) |f| f(h.context, arena, remote, &out);
                const pushed = s.push(arena, remote, .{
                    .progress = progress,
                    .fetch = false,
                    .delivery = merge_options.delivery,
                }) catch |e| break :blk e;
                out.outgoing = @intCast(pushed.pushed);
                for (pushed.merges) |m| out.add(m);
                if (as_me) forget(B, backend, arena, key);
            },
            .merge => {
                out.add(s.merge(arena, remote, merge_options) catch |e| break :blk e);
                out.fetched = true;
            },
            .push => {
                if (as_me) if (send) |h| if (h.author) |f| f(h.context, arena, remote, &out);
                const options: sync.PushOptions = .{
                    .progress = progress,
                    .fetch = !fetched,
                    .delivery = merge_options.delivery,
                };
                const pushed = s.push(arena, remote, options) catch |e| break :blk e;
                out.outgoing = @intCast(pushed.pushed);
                for (pushed.merges) |m| out.add(m);
                if (as_me) forget(B, backend, arena, key);
            },
        }
        return out;
    };
    describe(B, backend, &out, err, remote);
    if (err == error.PushFailed and sending == null) {
        // Maybe it can't push there: the forge says, and the TUI asks.
        if (send) |h| if (h.offer) |f| f(h.context, arena, remote, &out);
    }
    return out;
}

/// After a push that sent as you first: what the remote has now needs no
/// record.
fn forget(comptime B: type, backend: *B, arena: Allocator, key: []const u8) void {
    const repo = issuez.Repo(B).open(arena, backend) catch return;
    issuez.mirror.sender.forget(B, repo, arena, key) catch {};
}

fn describe(comptime B: type, backend: *B, out: *Summary, err: anyerror, remote: []const u8) void {
    const detail = issuez.errors.gitDetail(backend, err);
    // The last line says why; the rest is git's preamble.
    const last = if (detail) |d| blk: {
        var it = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, d, "\n"), '\n');
        break :blk it.first();
    } else null;
    const hint: []const u8 = if (last) |l|
        if (std.ascii.findIgnoreCase(
            l,
            "passphrase",
        ) != null or std.mem.find(u8, l, "Permission denied (") != null or
            std.ascii.findIgnoreCase(l, "Host key verification") != null)
            " (ssh can't ask here: ssh-add the key, or run git issue sync in a terminal once)"
        else if (std.ascii.findIgnoreCase(
            l,
            "terminal prompts disabled",
        ) != null or std.ascii.findIgnoreCase(l, "could not read Username") != null)
            " (the remote wants credentials: set up a credential helper)"
        else
            ""
    else
        "";
    // A server's own reasons, from its hooks, before git's last line.
    var reasons_buf: [400]u8 = undefined;
    const reasons = if (detail) |d| remoteReasons(&reasons_buf, d) else null;
    switch (err) {
        error.UnknownRemote => out.fail("no remote '{s}'", .{remote}),
        else => if (reasons) |r|
            out.fail("{s} with {s} failed: {s}", .{ out.kind.label(), remote, r })
        else if (last) |l|
            out.fail("{s} with {s} failed: {s}{s}", .{ out.kind.label(), remote, l, hint })
        else
            out.fail(
                "{s} with {s} failed: {f}",
                .{
                    out.kind.label(),
                    remote,
                    issuez.errors.Description{ .err = err, .limits = .{} },
                },
            ),
    }
}

/// The reasons a server's hooks gave, from git's stderr: its `remote:
/// error:` and `remote: fatal:` lines, without their prefixes and padding,
/// joined with `; ` into `buf` (cut with an ellipsis). Null when there are
/// none. issuez-host ends its reasons with a bare "push refused", which
/// says nothing more and is left out when there are others.
fn remoteReasons(buf: []u8, detail: []const u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var count: usize = 0;
    var bare_refusal = false;
    var lines = std.mem.splitScalar(u8, detail, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "remote:")) continue;
        const rest = std.mem.trimStart(u8, line["remote:".len..], " \t");
        const text = for ([_][]const u8{ "error:", "fatal:" }) |prefix| {
            if (std.mem.startsWith(u8, rest, prefix))
                break std.mem.trim(u8, rest[prefix.len..], " \t");
        } else continue;
        if (text.len == 0) continue;
        if (std.mem.eql(u8, text, "push refused")) {
            bare_refusal = true;
            continue;
        }
        w.print("{s}{s}", .{ if (count > 0) "; " else "", text }) catch return cut(buf);
        count += 1;
    }
    if (count == 0 and bare_refusal) w.writeAll("push refused") catch return cut(buf);
    if (count == 0 and !bare_refusal) return null;
    return w.buffered();
}

/// `buf`, full, cut at a character with an ellipsis.
fn cut(buf: []u8) []const u8 {
    const ellipsis = "\u{2026}";
    var end = buf.len - ellipsis.len;
    while (end > 0 and buf[end] & 0xc0 == 0x80) end -= 1;
    @memcpy(buf[end..][0..ellipsis.len], ellipsis);
    return buf[0 .. end + ellipsis.len];
}

test remoteReasons {
    var buf: [400]u8 = undefined;
    // issuez-host's refusal, as git prints it: padded, after git's progress.
    const refused =
        \\Enumerating objects: 5, done.
        \\remote: Resolving deltas: 100% (1/1), done.
        \\remote: error: refs/issues/x: the policy doesn't let users do field:Labels in 3f9a        
        \\remote: error: refs/issues/y: alice@x.org isn't one of your emails        
        \\remote: error: push refused        
        \\To host:p.git
        \\ ! [remote rejected] HEAD -> refs/issues/x (pre-receive hook declined)
        \\error: failed to push some refs to 'host:p.git'
    ;
    try std.testing.expectEqualStrings(
        "refs/issues/x: the policy doesn't let users do field:Labels in 3f9a; " ++
            "refs/issues/y: alice@x.org isn't one of your emails",
        remoteReasons(&buf, refused).?,
    );
    // Only the summary: it stays.
    try std.testing.expectEqualStrings(
        "push refused",
        remoteReasons(&buf, "remote: error: push refused\nerror: failed to push").?,
    );
    try std.testing.expectEqualStrings(
        "repository is archived",
        remoteReasons(&buf, "remote: fatal: repository is archived\n").?,
    );
    // Nothing from the server: git's own last line does.
    try std.testing.expectEqual(null, remoteReasons(&buf, "remote: Counting objects\nfatal: x"));
    try std.testing.expectEqual(null, remoteReasons(&buf, "error: failed to push some refs"));
    // Too many reasons: cut, at a character.
    var long: [1024]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&long);
    for (0..20) |_| try lw.writeAll("remote: error: é the policy says no\n");
    const r = remoteReasons(&buf, lw.buffered()).?;
    try std.testing.expect(std.mem.endsWith(u8, r, "\u{2026}"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(r));
}

test "a refused push shows the hook's reasons" {
    // A backend whose last git command printed a hook's refusal.
    const Refused = struct {
        stderr: []const u8,
        pub fn lastStderr(b: *const @This()) []const u8 {
            return b.stderr;
        }
    };
    var backend: Refused = .{ .stderr = "remote: error: refs/issues/x: no\n" ++
        "remote: error: push refused\n" ++
        " ! [remote rejected] HEAD -> refs/issues/x (pre-receive hook declined)\n" ++
        "error: failed to push some refs to 'host:p.git'\n" };
    var out: Summary = .{ .kind = .push };
    describe(Refused, &backend, &out, error.PushFailed, "origin");
    try std.testing.expectEqualStrings("push with origin failed: refs/issues/x: no", out.message());

    // Without reasons from the server, git's last line, as before.
    backend.stderr = "fatal: Could not read from remote repository.\n";
    out = .{ .kind = .push };
    describe(Refused, &backend, &out, error.PushFailed, "origin");
    try std.testing.expectEqualStrings(
        "push with origin failed: fatal: Could not read from remote repository.",
        out.message(),
    );
}

test sshCommand {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 " ++
            "-o ServerAliveCountMax=2 -o ControlMaster=auto " ++
            "-o ControlPath=/run/user/501/issuez/%C -o ControlPersist=300",
        sshCommand(&buf, "/run/user/501/issuez"),
    );
    try std.testing.expectEqualStrings(ssh_base, sshCommand(&buf, null));
}

test controlDir {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    // Short, unlike the test's temporary directory: socket paths are.
    var root_buf: [64]u8 = undefined;
    const t = std.Io.Timestamp.now(io, .real);
    const root = try std.fmt.bufPrint(
        &root_buf,
        "/tmp/issuez-test-{x}",
        .{@as(u64, @intCast(t.nanoseconds))},
    );
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, root, @fromBackingInt(@intCast(0o700)));
    defer cwd.deleteTree(io, root) catch {};
    var tmp = try cwd.openDir(io, root, .{});
    defer tmp.close(io);
    const uid = currentUid();
    var buf: [256]u8 = undefined;
    // Made, private, reused.
    const dir = controlDir(io, &buf, root, uid) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, dir, "/issuez"));
    try std.testing.expect(controlDir(io, &buf, root, uid) != null);
    // Someone else's, or open to others: not used.
    try std.testing.expect(controlDir(io, &buf, root, uid +% 1) == null);
    try tmp.setFilePermissions(io, "issuez", @fromBackingInt(@intCast(0o755)), .{});
    try std.testing.expect(controlDir(io, &buf, root, uid) == null);
    // A link to a private directory isn't one.
    try tmp.deleteDir(io, "issuez");
    try tmp.createDir(io, "real", @fromBackingInt(@intCast(0o700)));
    try tmp.symLink(io, "real", "issuez", .{});
    try std.testing.expect(controlDir(io, &buf, root, uid) == null);
    // Too long for a socket.
    try std.testing.expect(controlDir(io, &buf, "/" ++ @as([60]u8, @splat('x')), uid) == null);
    // What a shell or ssh would read as more than a path, though private.
    for ([_][]const u8{ "a b", "a;id", "$(id)", "a%h", "'q" }) |name| {
        try tmp.createDir(io, name, @fromBackingInt(@intCast(0o700)));
        var bad_buf: [128]u8 = undefined;
        const bad = try std.fmt.bufPrint(&bad_buf, "{s}/{s}", .{ root, name });
        try std.testing.expect(controlDir(io, &buf, bad, uid) == null);
    }
}

test sshSharesSafely {
    try std.testing.expect(sshSharesSafely("OpenSSH_9.9p1, LibreSSL 3.3.6"));
    try std.testing.expect(
        sshSharesSafely("OpenSSH_8.4p1 Debian-5+deb11u3, OpenSSL 1.1.1w  11 Sep 2023"),
    );
    try std.testing.expect(
        !sshSharesSafely("OpenSSH_8.2p1 Ubuntu-4ubuntu0.11, OpenSSL 1.1.1f  31 Mar 2020"),
    );
    try std.testing.expect(!sshSharesSafely("OpenSSH_7.4p1, OpenSSL 1.0.2k-fips"));
    try std.testing.expect(!sshSharesSafely("ssh: command not found"));
}

test "failures say what failed, cut at a character" {
    var s: Summary = .{ .kind = .push };
    s.fail("{s}", .{@as([396]u8, @splat('x')) ++ "é and more"});
    try std.testing.expect(std.unicode.utf8ValidateSlice(s.message()));
    try std.testing.expect(std.mem.endsWith(u8, s.message(), "x\u{2026}"));
    try std.testing.expect(s.message().len <= s.message_buf.len);
}

/// What the status line says when it's done.
pub fn report(buf: []u8, s: *const Summary) []const u8 {
    if (!s.ok) return s.message();
    var w: std.Io.Writer = .fixed(buf);
    const verb: []const u8 = switch (s.kind) {
        .sync => "synced with",
        .merge => "fetched from",
        .push => "pushed to",
    };
    w.print("{s} {s}: {d} in, {d} {s}", .{
        verb,
        s.remote(),
        s.incoming,
        s.outgoing,
        if (s.sent) "sent to the forge" else "out",
    }) catch {};
    if (s.as_me > 0) w.print(" · {d} posted as you", .{s.as_me}) catch {};
    noteAsYou(&w, s);
    if (s.waiting > 0) w.print(" · {d} waiting to come back", .{s.waiting}) catch {};
    if (s.quarantined > 0) w.print(" · {d} quarantined", .{s.quarantined}) catch {};
    if (s.conflicts > 0) w.print(" · {d} in conflict", .{s.conflicts}) catch {};
    if (s.quarantined > 0 or s.conflicts > 0) w.writeAll(" (Y)") catch {};
    return w.buffered();
}

test "with issue.<remote>.send, a sync sends through the forge in place of a push" {
    const GitSim = issuez.backend.GitSim;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var world: GitSim.World = .{ .seed = 5, .clones = &.{
        .{ .name = "me", .config = &.{
            .{ .key = "remote.origin.url", .value = "sim:hub" },
            .{ .key = "issue.origin.send", .value = "true" },
        } },
        .{ .name = "hub" },
    } };
    var sim = try GitSim.init(a, &world, 0);
    const Hook = struct {
        calls: u32 = 0,
        fn run(context: *anyopaque, _: Allocator, _: []const u8, out: *Summary) void {
            const h: *@This() = @ptrCast(@alignCast(context));
            h.calls += 1;
            out.outgoing = 2;
        }
    };
    var hook: Hook = .{};
    const s = run(GitSim, &sim, a, "origin", .sync, false, false, null, .{
        .context = &hook,
        .run = Hook.run,
    });
    try std.testing.expect(s.ok);
    try std.testing.expect(s.sent);
    try std.testing.expectEqual(@as(u32, 1), hook.calls);
    var buf: [200]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, report(&buf, &s), "2 sent to the forge") != null);
    // Without a front end that can send: it says where.
    const t = run(GitSim, &sim, a, "origin", .push, false, true, null, null);
    try std.testing.expect(!t.ok);
    try std.testing.expect(std.mem.find(u8, t.message(), "in a terminal") != null);
}
