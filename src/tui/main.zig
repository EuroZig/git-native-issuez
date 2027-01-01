//! `git issue tui`: the issues of the repository in a terminal UI, with
//! a list, a kanban board, the milestones, a timeline and a detail view,
//! all usable with the mouse.

const std = @import("std");
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const RepoWatcher = @import("RepoWatcher");

const app_mod = @import("app.zig");
const State = @import("State.zig");
const sync_job = @import("sync_job.zig");
const merge_job = @import("merge_job.zig");
const star = @import("star.zig");
const user_state = @import("user_state.zig");
const custom_view = @import("custom_view.zig");
const import_job = @import("import_job.zig");
const modal = @import("modal.zig");
const TextArea = @import("text.zig").TextArea;
const ui = @import("ui.zig");
const local_time = issuez.local_time;

const GitProcess = issuez.backend.GitProcess;
const App = app_mod.App(GitProcess);
const Attachment = issuez.model.issue.Attachment;

/// Attachments sent to the terminal as images, once each: by UUID, so
/// they hold for the session (an attachment never changes). Bytes not in
/// this clone are fetched in the background, once per issue.
const Images = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    writer: *std.Io.Writer,
    app: *App,
    loop: *vaxis.Loop(Event),
    environ_map: *const std.process.Environ.Map,
    /// Null: it can't be shown, don't try again.
    sent: std.StringHashMapUnmanaged(?vaxis.Image) = .empty,
    /// Issues whose missing bytes were asked for: not again.
    asked: std.StringHashMapUnmanaged(void) = .empty,
    /// Waiting for the fetch, which takes one issue at a time.
    queue: std.ArrayList([]const u8) = .empty,
    task: ?std.Io.Future(void) = null,
    fetching: [64]u8 = undefined,
    fetching_len: usize = 0,
    stopping: std.atomic.Value(bool) = .init(false),

    fn interface(self: *Images) ui.Images {
        return .{ .context = self, .loadFn = load };
    }

    fn deinit(self: *Images) void {
        self.stopping.store(true, .release);
        if (self.task) |*t| t.cancel(self.io);
        self.task = null;
        var it = self.sent.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.*) |image| self.vx.freeImage(self.writer, image.id);
            self.gpa.free(e.key_ptr.*);
        }
        self.sent.deinit(self.gpa);
        var asked = self.asked.keyIterator();
        while (asked.next()) |k| self.gpa.free(k.*);
        self.asked.deinit(self.gpa);
        self.queue.deinit(self.gpa);
    }

    fn load(context: *anyopaque, issue_id: []const u8, a: Attachment) ?vaxis.Image {
        const self: *Images = @ptrCast(@alignCast(context));
        if (self.sent.get(a.id)) |known| return known;
        if (a.media != .png) return self.remember(a, null);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const files = issuez.Attachments(GitProcess).fromRepo(self.app.store.repo());
        const content = files.read(arena.allocator(), a) catch return self.remember(a, null);
        const bytes = switch (content) {
            .bytes => |b| b,
            // Not remembered: shown once fetched.
            .missing => return self.ask(issue_id),
            .corrupt => return self.remember(a, null),
        };
        // The terminal decodes PNGs itself.
        const sent = self.vx.loadImage(arena.allocator(), self.writer, .{ .mem = bytes });
        const image = sent catch null;
        return self.remember(a, image);
    }

    fn remember(self: *Images, a: Attachment, image: ?vaxis.Image) ?vaxis.Image {
        const key = self.gpa.dupe(u8, a.id) catch return image;
        self.sent.put(self.gpa, key, image) catch self.gpa.free(key);
        return image;
    }

    /// Fetches the issue's missing bytes, once a session.
    fn ask(self: *Images, issue_id: []const u8) ?vaxis.Image {
        if (issue_id.len > self.fetching.len or self.asked.contains(issue_id)) return null;
        const key = self.gpa.dupe(u8, issue_id) catch return null;
        self.asked.put(self.gpa, key, {}) catch {
            self.gpa.free(key);
            return null;
        };
        self.queue.append(self.gpa, key) catch return null;
        self.next();
        return null;
    }

    fn next(self: *Images) void {
        if (self.task != null or self.queue.items.len == 0) return;
        const id = self.queue.orderedRemove(0);
        @memcpy(self.fetching[0..id.len], id);
        self.fetching_len = id.len;
        self.task = self.io.concurrent(work, .{self}) catch {
            self.task = null;
            return;
        };
    }

    /// After `images_fetched`: what wasn't here may be now.
    fn fetched(self: *Images) void {
        if (self.task) |*t| t.await(self.io);
        self.task = null;
        self.next();
    }

    fn work(self: *Images) void {
        defer if (!self.stopping.load(.acquire)) {
            self.loop.postEvent(.images_fetched) catch |e| {
                if (e == error.Canceled) self.io.recancel();
            };
        };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        // No terminal to ask in: ssh and git don't.
        var env = self.environ_map.clone(a) catch return;
        env.put("SSH_ASKPASS_REQUIRE", "never") catch return;
        env.put("GIT_TERMINAL_PROMPT", "0") catch return;
        var git = GitProcess.open(self.io, self.gpa, .{
            .path = ".",
            .environ_map = &env,
            .no_terminal = true,
        }) catch return;
        defer git.close();
        const repo = issuez.Repo(GitProcess).open(a, &git) catch return;
        const id = self.fetching[0..self.fetching_len];
        const issue = (repo.find(a, id) catch return) orelse return;
        const files = issuez.Attachments(GitProcess).fromRepo(repo);
        const remotes = git.remoteNames(a) catch return;
        for (remotes) |r| {
            if (!issuez.backend.contract.isValidRemoteName(r)) continue;
            const report = files.fetch(a, r, &.{issue}) catch continue;
            if (report.missing.len == 0) return;
        }
    }
};

/// completion.zig keeps a copy for builds without the TUI.
pub const help =
    \\usage: git issue tui [--dark | --light]
    \\
    \\Interactive terminal UI: a list, a kanban board, milestones, a timeline
    \\and a detail view.
    \\Press ? inside for the keys; the mouse works everywhere.
    \\Colors follow the terminal's light or dark theme, and its changes
    \\(in Ghostty, dark); P inside picks dark or light instead, with their
    \\own background, kept for the next session.
    \\
    \\Options:
    \\   --dark        Colors for a dark background, this session
    \\   --light       Colors for a light background, this session
    \\   -h, --help    Show this help
    \\
;

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    focus_in,
    /// The terminal's theme, now or after it changed (mode 2031).
    color_scheme: vaxis.Color.Scheme,
    /// The terminal's background, for terminals without mode 2031.
    color_report: vaxis.Color.Report,
    paste_start,
    paste_end,
    /// The watcher saw others write; what they changed is in `Live`.
    repo_changed,
    /// The sync job moved on: `SyncWorker.phase`.
    sync_phase,
    /// The sync job is done: `SyncWorker.summary`.
    sync_done,
    /// The patch's merge is over: `SyncWorker.merged`.
    patch_merged,
    /// Every few seconds, for automatic syncs.
    tick,
    /// Whether to ask for a star: `StarWorker.checked`.
    star_checked,
    /// The star was given: `StarWorker.outcome`.
    star_done,
    /// The import's plan is read: `ImportWorker.rows`.
    import_planned,
    /// The import is over, or its plan failed: `ImportWorker.summary`.
    import_done,
    /// The mirror run is over: `MirrorWorker.text`.
    mirror_done,
    /// The token is checked: `SignInWorker.result`.
    signed_in,
    /// The user's editor is done: `EditorWorker.finish`, with the edit.
    editor_done: u32,
    /// flow couldn't open a file.
    open_failed: anyerror,
    /// An issue's missing image bytes were fetched, or couldn't be.
    images_fetched,
};

/// Syncs as a task of their own with a git of their own, so the UI
/// keeps going while git talks to the remote. Quitting cancels the task,
/// which kills the git it waits on.
const SyncWorker = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// The TUI's environment.
    environ_map: *const std.process.Environ.Map,
    loop: *vaxis.Loop(Event),
    /// The TUI's git, for git config, on the UI's thread.
    config: *GitProcess,
    task: ?std.Io.Future(void) = null,
    /// Set before cancelling: the task posts nothing more.
    stopping: std.atomic.Value(bool) = .init(false),
    remote_buf: [256]u8 = undefined,
    remote_len: usize = 0,
    kind: sync_job.Kind = .sync,
    auto: bool = false,
    fetched: bool = false,
    /// The user set their own ssh command: it runs as they set it.
    own_ssh: bool = false,
    /// Whether ssh may share connections, and where: found by the first
    /// sync, read by the next ones only.
    ssh_checked: bool = false,
    control_buf: [128]u8 = undefined,
    control: ?[]const u8 = null,
    phase: std.atomic.Value(u8) = .init(0),
    /// Written by the task before it posts `sync_done`.
    summary: sync_job.Summary = .{},
    /// To be merged, in place of a sync.
    merge_ask: merge_job.Ask = undefined,
    /// Written by the task before it posts `patch_merged`.
    merged: merge_job.Result = .{},
    /// The task's git, while it runs: what sending reads.
    job_git: ?*GitProcess = null,

    /// error.SyncRunning when one runs already.
    fn start(
        context: *anyopaque,
        remote: []const u8,
        kind: sync_job.Kind,
        auto: bool,
        fetched: bool,
    ) anyerror!void {
        const w: *SyncWorker = @ptrCast(@alignCast(context));
        if (w.task != null) return error.SyncRunning;
        w.remote_len = @min(remote.len, w.remote_buf.len);
        @memcpy(w.remote_buf[0..w.remote_len], remote[0..w.remote_len]);
        w.kind = kind;
        w.auto = auto;
        w.fetched = fetched;
        w.readSshConfig();
        w.task = try w.io.concurrent(work, .{w});
    }

    /// Without a remote, into the branch here. error.SyncRunning too.
    fn startMerge(
        context: *anyopaque,
        remote: ?[]const u8,
        ask: *const merge_job.Ask,
    ) anyerror!void {
        const w: *SyncWorker = @ptrCast(@alignCast(context));
        if (w.task != null) return error.SyncRunning;
        const name = remote orelse "";
        w.remote_len = @min(name.len, w.remote_buf.len);
        @memcpy(w.remote_buf[0..w.remote_len], name[0..w.remote_len]);
        w.merge_ask = ask.*;
        w.readSshConfig();
        w.task = try w.io.concurrent(workMerge, .{w});
    }

    fn workMerge(w: *SyncWorker) void {
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        w.merged = w.mergeJob(arena_state.allocator());
        w.post(.patch_merged);
    }

    fn mergeJob(w: *SyncWorker, a: std.mem.Allocator) merge_job.Result {
        const git_or_error = if (w.environment(a)) |env| w.openGit(&env) else |e| e;
        var git = git_or_error catch |e| {
            var out: merge_job.Result = .{};
            out.say("not merged: {f}", .{
                issuez.errors.Description{ .err = e, .limits = .{} },
            });
            return out;
        };
        defer git.close();
        const remote = if (w.remote_len > 0) w.remote_buf[0..w.remote_len] else null;
        return merge_job.run(GitProcess, &git, a, remote, &w.merge_ask, .{
            .context = w,
            .phase = onPhase,
        });
    }

    fn readSshConfig(w: *SyncWorker) void {
        // Read each time: git config may have changed meanwhile.
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        w.own_ssh = w.environ_map.get(
            "GIT_SSH_COMMAND",
        ) != null or w.environ_map.get("GIT_SSH") != null or
            (w.config.configGet(arena_state.allocator(), "core.sshCommand") catch null) != null;
    }

    fn work(w: *SyncWorker) void {
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        w.summary = w.job(arena_state.allocator());
        w.post(.sync_done);
    }

    fn environment(w: *SyncWorker, a: std.mem.Allocator) !std.process.Environ.Map {
        // Without a terminal, ssh can't ask there or open an askpass window.
        var env = try w.environ_map.clone(a);
        try env.put("SSH_ASKPASS_REQUIRE", "never");
        if (!w.own_ssh) {
            var ssh_buf: [512]u8 = undefined;
            try env.put("GIT_SSH_COMMAND", sync_job.sshCommand(&ssh_buf, w.controlDir(a)));
        }
        return env;
    }

    fn openGit(w: *SyncWorker, env: *const std.process.Environ.Map) !GitProcess {
        return GitProcess.open(w.io, w.gpa, .{
            .path = ".",
            .environ_map = env,
            .no_terminal = true,
        });
    }

    fn job(w: *SyncWorker, a: std.mem.Allocator) sync_job.Summary {
        const remote = w.remote_buf[0..w.remote_len];
        var out: sync_job.Summary = .{ .kind = w.kind, .auto = w.auto };
        out.setRemote(remote);
        const git_or_error = if (w.environment(a)) |env| w.openGit(&env) else |e| e;
        var git = git_or_error catch |e| {
            out.fail(
                "{s} with {s} failed: {f}",
                .{ w.kind.label(), remote, issuez.errors.Description{ .err = e, .limits = .{} } },
            );
            return out;
        };
        defer git.close();
        w.job_git = &git;
        defer w.job_git = null;
        return sync_job.run(GitProcess, &git, a, remote, w.kind, w.auto, w.fetched, .{
            .context = w,
            .phase = onPhase,
        }, .{ .context = w, .run = send, .author = sendAsMe, .offer = offer });
    }

    const connect = issuez.import.connect;

    /// The forge sending goes to, connected with your token; null after
    /// failing `out` (`quiet`: leaves `out` as it is).
    fn forgeFor(
        w: *SyncWorker,
        a: std.mem.Allocator,
        git: *GitProcess,
        remote: []const u8,
        out: *sync_job.Summary,
        quiet: bool,
    ) ?struct { connect.Connection, issuez.import.contract.Repository } {
        const sender = issuez.mirror.sender;
        const cfg = issuez.repo_config.load(GitProcess, a, git) catch null;
        const cfg_ptr: ?*const issuez.repo_config.RepoConfig = if (cfg) |*c| c else null;
        const pick = sender.pickTarget(GitProcess, git, a, remote, cfg_ptr);
        const r = pick.repository() orelse {
            if (!quiet) out.fail("can't tell which forge to send to for {s}: {s} (F)", .{
                remote,
                sender.whyNoTarget(a, pick) catch "",
            });
            return null;
        };
        const conn = connect.open(w.io, w.gpa, a, w.environ_map, r, .{
            .tokens = tokenOptionsOf(w.io, a, w.environ_map, git),
        }) catch {
            if (!quiet) out.fail("out of memory", .{});
            return null;
        };
        return .{ conn, r };
    }

    /// Before the push, where `sender.asMe` says: your new issues and
    /// comments go to the forge as you, and are linked here.
    fn sendAsMe(
        context: *anyopaque,
        a: std.mem.Allocator,
        remote: []const u8,
        out: *sync_job.Summary,
    ) void {
        const w: *SyncWorker = @ptrCast(@alignCast(context));
        const git = w.job_git orelse return;
        const sender = issuez.mirror.sender;
        const cfg = issuez.repo_config.load(GitProcess, a, git) catch null;
        const cfg_ptr: ?*const issuez.repo_config.RepoConfig = if (cfg) |*c| c else null;
        const ci = w.environ_map.get("CI") != null;
        const as_me = sender.asMe(GitProcess, git, a, remote, cfg_ptr, ci) orelse return;
        const r = as_me.repository;
        var conn = connect.open(w.io, w.gpa, a, w.environ_map, r, .{
            .tokens = tokenOptionsOf(w.io, a, w.environ_map, git),
        }) catch return;
        defer conn.deinit();
        const saved = if (conn.credential) |c| sender.AsMe.takes(c.source) else false;
        if (!saved) return out.setSignIn(r.forge, r.host, .as_you);
        const repo = issuez.Repo(GitProcess).open(a, git) catch return;
        var s = issuez.mirror.Sender(GitProcess, connect.AnyForge).init(repo, &conn.forge);
        const key = sender.remoteKeyOf(a, remote) catch remote;
        const res = s.run(a, .{ .remote = key, .mode = .author }) catch return;
        out.as_me += res.posted();
        _ = sender.link(GitProcess, repo, a, key, r) catch {};
    }

    /// After a refused push: whether the forge says you can't push there;
    /// then the TUI asks whether to send through it.
    fn offer(
        context: *anyopaque,
        a: std.mem.Allocator,
        remote: []const u8,
        out: *sync_job.Summary,
    ) void {
        const w: *SyncWorker = @ptrCast(@alignCast(context));
        const git = w.job_git orelse return;
        var conn, const r = w.forgeFor(a, git, remote, out, true) orelse return;
        defer conn.deinit();
        const site = r.forge.displayName();
        const forge = &conn.forge;
        const can = forge.canPush(a) catch null;
        if (can == null) {
            if (conn.anonymous()) {
                out.setSignIn(r.forge, r.host, .push);
                out.fail("can't push to {s}. Without push access, your issues and comments " ++
                    "can go to {s} as you, with your token", .{ remote, site });
            }
            return;
        }
        if (can.?) return;
        const me = forge.me(a) catch return;
        out.setOffer("Send your issues and comments to {s} ({s}/{s}) as @{s}?", .{
            site, r.owner, r.name, me.login,
        });
    }

    /// In place of a push, with `issue.<remote>.send`: your writes go to
    /// the forge as you.
    fn send(
        context: *anyopaque,
        a: std.mem.Allocator,
        remote: []const u8,
        out: *sync_job.Summary,
    ) void {
        const w: *SyncWorker = @ptrCast(@alignCast(context));
        const git = w.job_git orelse return;
        const sender = issuez.mirror.sender;
        var conn, const r = w.forgeFor(a, git, remote, out, false) orelse return;
        defer conn.deinit();
        if (conn.anonymous()) {
            out.setSignIn(r.forge, r.host, .send);
            return out.fail("sending to {s} takes your token", .{r.forge.displayName()});
        }
        const repo = issuez.Repo(GitProcess).open(a, git) catch |e|
            return out.fail("{f}", .{issuez.errors.Description{ .err = e, .limits = .{} }});
        var s = issuez.mirror.Sender(GitProcess, connect.AnyForge).init(repo, &conn.forge);
        const key = sender.remoteKeyOf(a, remote) catch remote;
        const res = s.run(a, .{ .remote = key }) catch |e|
            return out.fail("sending to {s}: {s}", .{ r.forge.displayName(), @errorName(e) });
        out.outgoing = res.posted();
        if (res.failures.len > 0) {
            const f = res.failures[0];
            out.fail("{d} not sent to {s}: {s} {s}", .{
                res.failures.len, r.forge.displayName(), @errorName(f.err), f.problem,
            });
        } else if (res.stopped) |e| out.fail("sending to {s} stopped: {s} {s}", .{
            r.forge.displayName(), @errorName(e), res.problem,
        });
    }

    /// Where ssh keeps the connection it shares, or null for none: never
    /// on Windows, whose ssh can't share, nor with an ssh that would
    /// hold git up, nor without a directory only we can enter.
    fn controlDir(w: *SyncWorker, a: std.mem.Allocator) ?[]const u8 {
        if (@import("builtin").os.tag == .windows) return null;
        if (w.ssh_checked) return w.control;
        w.ssh_checked = true;
        const version = std.process.run(a, w.io, .{ .argv = &.{ "ssh", "-V" } }) catch |e| {
            // Quitting: the sync's git must see it too.
            if (e == error.Canceled) w.io.recancel();
            return null;
        };
        if (!sync_job.sshSharesSafely(version.stderr)) return null;
        w.control = sync_job.controlDir(
            w.io,
            &w.control_buf,
            w.environ_map.get("XDG_RUNTIME_DIR"),
            sync_job.currentUid(),
        );
        return w.control;
    }

    fn onPhase(context: *anyopaque, phase: issuez.sync.Phase) void {
        const w: *SyncWorker = @ptrCast(@alignCast(context));
        w.phase.store(@backingInt(phase), .release);
        w.post(.sync_phase);
    }

    /// Blocks while the queue is full: the loop always drains it, until
    /// quitting, which cancels the wait. The cancel is delivered once:
    /// re-armed, so the sync's next git call stops too.
    fn post(w: *SyncWorker, e: Event) void {
        if (w.stopping.load(.acquire)) return;
        w.loop.postEvent(e) catch |err| if (err == error.Canceled) w.io.recancel();
    }

    /// After `sync_done`: the task is over.
    fn finish(w: *SyncWorker) sync_job.Summary {
        if (w.task) |*t| t.await(w.io);
        w.task = null;
        return w.summary;
    }

    /// After `patch_merged`.
    fn finishMerge(w: *SyncWorker) *const merge_job.Result {
        if (w.task) |*t| t.await(w.io);
        w.task = null;
        return &w.merged;
    }

    /// Quitting: a sync still running is cancelled, and over before what
    /// it uses goes.
    fn stop(w: *SyncWorker) void {
        w.stopping.store(true, .release);
        if (w.task) |*t| t.cancel(w.io);
        w.task = null;
    }
};

/// The user's views of this repository, in the state file.
const ViewsFile = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    /// The project's key: git's common directory, symlinks resolved.
    project: []const u8,

    /// Into the UI; none when the file can't be read.
    fn load(vf: *ViewsFile, s: *State) void {
        var arena_state: std.heap.ArenaAllocator = .init(vf.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const file = user_state.path(a, vf.environ_map) orelse return;
        const state = user_state.load(vf.io, a, file) orelse
            return s.fail("your views couldn't be read: {s} isn't as it should be", .{file});
        _ = custom_view.load(s, user_state.viewsOf(state, vf.project)) catch
            s.fail("out of memory", .{});
        s.setForges(s.forges, user_state.hiddenForgesOf(state, vf.project)) catch
            s.fail("out of memory", .{});
    }

    /// The mirrors whose IDs are hidden here, for the next session.
    fn saveHiddenForges(vf: *ViewsFile, hidden: []const []const u8) bool {
        var arena_state: std.heap.ArenaAllocator = .init(vf.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const file = user_state.path(a, vf.environ_map) orelse return false;
        return user_state.update(vf.io, a, file, .{ vf.project, hidden }, struct {
            fn set(
                c: struct { []const u8, []const []const u8 },
                ar: std.mem.Allocator,
                st: *user_state.State,
            ) !void {
                st.* = try user_state.withHiddenForges(ar, st.*, c[0], c[1]);
            }
        }.set);
    }

    fn save(context: *anyopaque, views: []const custom_view.Saved) bool {
        const vf: *ViewsFile = @ptrCast(@alignCast(context));
        var arena_state: std.heap.ArenaAllocator = .init(vf.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const file = user_state.path(a, vf.environ_map) orelse return false;
        return user_state.update(vf.io, a, file, .{ vf.project, views }, struct {
            fn set(
                c: struct { []const u8, []const custom_view.Saved },
                ar: std.mem.Allocator,
                st: *user_state.State,
            ) !void {
                st.* = try user_state.withViews(ar, st.*, c[0], c[1]);
            }
        }.set);
    }

    fn templates(context: *anyopaque, a: std.mem.Allocator) ?[]const user_state.Template {
        const vf: *ViewsFile = @ptrCast(@alignCast(context));
        const file = user_state.path(a, vf.environ_map) orelse return null;
        const state = user_state.load(vf.io, a, file) orelse return null;
        return state.templates;
    }

    fn setTemplate(context: *anyopaque, name: []const u8, views: ?[]const custom_view.Saved) bool {
        const vf: *ViewsFile = @ptrCast(@alignCast(context));
        var arena_state: std.heap.ArenaAllocator = .init(vf.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const file = user_state.path(a, vf.environ_map) orelse return false;
        return user_state.update(vf.io, a, file, .{ name, views }, struct {
            fn set(
                c: struct { []const u8, ?[]const custom_view.Saved },
                ar: std.mem.Allocator,
                st: *user_state.State,
            ) !void {
                st.* = try user_state.withTemplate(ar, st.*, c[0], c[1]);
            }
        }.set);
    }
};

/// Ghostty, by its own variables: inside it, or over ssh with its terminfo.
fn isGhostty(environ_map: *const std.process.Environ.Map) bool {
    const program = environ_map.get("TERM_PROGRAM") orelse "";
    const term = environ_map.get("TERM") orelse "";
    return std.ascii.eqlIgnoreCase(program, "ghostty") or std.mem.eql(u8, term, "xterm-ghostty");
}

/// The colors of `choice`: with `.system`, the terminal's, once known.
fn applyTheme(choice: user_state.Theme, terminal: ?ui.Theme) void {
    switch (choice) {
        .dark => ui.useTheme(.dark),
        .light => ui.useTheme(.light),
        .system => if (terminal) |t| ui.useTheme(t),
    }
}

/// The colors chosen last time; the terminal's without a readable file.
fn savedTheme(
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) user_state.Theme {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const file = user_state.path(a, environ_map) orelse return .system;
    const state = user_state.load(io, a, file) orelse return .system;
    return user_state.themeOf(state);
}

/// Whether the TUI fetches and merges as it starts. Not when the state
/// file can't be read: it may say no.
fn pullsOnStart(
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const defaults: user_state.State = .{};
    const file = user_state.path(a, environ_map) orelse return defaults.pull_on_start;
    const state = user_state.load(io, a, file) orelse return false;
    return state.pull_on_start;
}

/// False when it couldn't be written.
fn saveTheme(
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    theme: user_state.Theme,
) bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const file = user_state.path(a, environ_map) orelse return false;
    return user_state.update(io, a, file, theme, struct {
        fn set(t: user_state.Theme, _: std.mem.Allocator, st: *user_state.State) !void {
            st.theme = @tagName(t);
        }
    }.set);
}

/// The star notice's checks and clicks, as a task of their own: `gh`
/// talks to GitHub meanwhile. Quitting cancels the task.
const StarWorker = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    loop: *vaxis.Loop(Event),
    timing: star.Timing,
    task: ?std.Io.Future(void) = null,
    /// Set before cancelling: the task posts nothing more.
    stopping: std.atomic.Value(bool) = .init(false),
    /// What the task does: a check, or the star, with `gh` or not.
    job: union(enum) { check, star: bool } = .check,
    /// Written by the task before it posts.
    checked: star.Check = .off,
    outcome: star.Outcome = .no_browser,

    fn check(context: *anyopaque) anyerror!void {
        const w: *StarWorker = @ptrCast(@alignCast(context));
        return w.start(.check);
    }

    fn give(context: *anyopaque, gh: bool) anyerror!void {
        const w: *StarWorker = @ptrCast(@alignCast(context));
        return w.start(.{ .star = gh });
    }

    fn decline(context: *anyopaque) void {
        const w: *StarWorker = @ptrCast(@alignCast(context));
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        star.decline(w.io, arena_state.allocator(), w.environ_map);
    }

    fn start(w: *StarWorker, job: @FieldType(StarWorker, "job")) !void {
        if (w.task != null) return error.Busy;
        w.job = job;
        w.task = try w.io.concurrent(work, .{w});
    }

    fn work(w: *StarWorker) void {
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        switch (w.job) {
            .check => {
                w.checked = star.check(w.io, a, w.environ_map, nowS(w.io), w.timing);
                w.post(.star_checked);
            },
            .star => |gh| {
                w.outcome = star.star(w.io, a, w.environ_map, gh);
                w.post(.star_done);
            },
        }
    }

    /// Like `SyncWorker.post`.
    fn post(w: *StarWorker, e: Event) void {
        if (w.stopping.load(.acquire)) return;
        w.loop.postEvent(e) catch |err| if (err == error.Canceled) w.io.recancel();
    }

    /// After it posted: the task is over.
    fn finish(w: *StarWorker) void {
        if (w.task) |*t| t.await(w.io);
        w.task = null;
    }

    fn stop(w: *StarWorker) void {
        w.stopping.store(true, .release);
        if (w.task) |*t| t.cancel(w.io);
        w.task = null;
    }
};

/// Imports as a task of their own, with a git of their own and the
/// forge's CLI (`gh`, `gt`), which never prompts. The plan, the git and
/// the source live from the plan to its apply, or to the next plan.
const ImportWorker = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    loop: *vaxis.Loop(Event),
    task: ?std.Io.Future(void) = null,
    /// Set before cancelling: the task posts nothing more.
    stopping: std.atomic.Value(bool) = .init(false),
    /// Stops a running import between requests and writes.
    cancel: std.atomic.Value(bool) = .init(false),
    /// What the plan needs until its apply; reset by the next plan.
    arena: std.heap.ArenaAllocator,
    git: ?GitProcess = null,
    conn: ?connect.Connection = null,
    forge: connect.AnyForge = undefined,
    job: ?import_job.Job(GitProcess, connect.AnyForge) = null,
    what: enum { plan, apply } = .plan,
    source_text: []const u8 = "",
    selected: []const bool = &.{},
    /// Written by the task before it posts.
    rows: []const import_job.Row = &.{},
    items: u32 = 0,
    summary: import_job.Summary = .{},

    const connect = issuez.import.connect;
    const auth = issuez.auth;

    fn plan(context: *anyopaque, text: []const u8) anyerror!void {
        const w: *ImportWorker = @ptrCast(@alignCast(context));
        if (w.task != null) return error.ImportRunning;
        w.reset();
        w.source_text = try w.arena.allocator().dupe(u8, text);
        w.what = .plan;
        w.task = try w.io.concurrent(work, .{w});
    }

    fn apply(context: *anyopaque, selected: []const bool) anyerror!void {
        const w: *ImportWorker = @ptrCast(@alignCast(context));
        if (w.task != null) return error.ImportRunning;
        w.selected = try w.arena.allocator().dupe(bool, selected);
        w.what = .apply;
        w.task = try w.io.concurrent(work, .{w});
    }

    /// The last plan's git and source go.
    fn reset(w: *ImportWorker) void {
        w.job = null;
        if (w.conn) |*c| c.deinit();
        w.conn = null;
        if (w.git) |*g| g.close();
        w.git = null;
        _ = w.arena.reset(.retain_capacity);
        w.rows = &.{};
        w.items = 0;
        w.summary = .{};
    }

    fn work(w: *ImportWorker) void {
        switch (w.what) {
            .plan => if (w.planned()) w.post(.import_planned) else w.post(.import_done),
            .apply => {
                var scratch: std.heap.ArenaAllocator = .init(w.gpa);
                defer scratch.deinit();
                // The plan's own memory holds what apply reads.
                w.summary = if (w.job) |*j| j.apply(w.arena.allocator(), w.selected) else blk: {
                    var out: import_job.Summary = .{};
                    out.fail("nothing planned", .{});
                    break :blk out;
                };
                w.post(.import_done);
            },
        }
    }

    fn planned(w: *ImportWorker) bool {
        const a = w.arena.allocator();
        w.summary = .{ .planning = true };
        const r = import_job.parseSource(a, w.source_text) catch {
            w.summary.fail("not a provider: {s}", .{w.source_text});
            return false;
        };
        w.summary.setSource(r);
        // Without the terminal, as the sync's git.
        w.git = GitProcess.open(w.io, w.gpa, .{
            .path = ".",
            .environ_map = w.environ_map,
            .no_terminal = true,
        }) catch |e| {
            w.summary.fail("{f}", .{issuez.errors.Description{ .err = e, .limits = .{} }});
            return false;
        };
        const repo = issuez.Repo(GitProcess).open(a, &w.git.?) catch |e| {
            w.summary.fail("{f}", .{issuez.errors.Description{ .err = e, .limits = .{} }});
            return false;
        };
        w.conn = connect.open(w.io, w.gpa, a, w.environ_map, r, .{
            .preference = w.preference(a),
            .tokens = w.tokenOptions(a),
            .cancel = &w.cancel,
        }) catch {
            w.summary.fail("out of memory", .{});
            return false;
        };
        w.forge = w.conn.?.forge;
        w.job = .init(repo, &w.forge);
        w.job.?.cancel = &w.cancel;
        const rows = w.job.?.planRows(a, &w.summary);
        if (w.job.?.plan) |p| w.items = @intCast(p.items.len);
        w.rows = rows orelse return false;
        return true;
    }

    /// `issue.transport`, as `git issue import` reads it.
    fn preference(w: *ImportWorker, a: std.mem.Allocator) connect.Preference {
        if (w.git) |*g| {
            const v = (g.configGet(a, "issue.transport") catch null) orelse return .auto;
            return connect.Preference.parse(v) orelse .auto;
        }
        return .auto;
    }

    /// Where tokens come from, as for `git issue import`.
    fn tokenOptions(w: *ImportWorker, a: std.mem.Allocator) auth.token.Options {
        return tokenOptionsOf(w.io, a, w.environ_map, if (w.git) |*g| g else null);
    }

    fn sourceName(w: *const ImportWorker) []const u8 {
        return w.summary.source();
    }

    /// Like `SyncWorker.post`.
    fn post(w: *ImportWorker, e: Event) void {
        if (w.stopping.load(.acquire)) return;
        w.loop.postEvent(e) catch |err| if (err == error.Canceled) w.io.recancel();
    }

    /// After it posted: the task is over.
    fn finish(w: *ImportWorker) void {
        if (w.task) |*t| t.await(w.io);
        w.task = null;
    }

    /// Quitting: an import still running stops, and is over before what
    /// it uses goes.
    fn stop(w: *ImportWorker) void {
        w.stopping.store(true, .release);
        w.cancel.store(true, .release);
        if (w.task) |*t| t.cancel(w.io);
        w.task = null;
        w.reset();
        w.arena.deinit();
    }
};

/// Checks a token with its forge and saves it (`issuez.auth.login`), as
/// a task of its own: the forge is asked meanwhile.
const SignInWorker = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    loop: *vaxis.Loop(Event),
    task: ?std.Io.Future(void) = null,
    stopping: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    /// The host, the token and the result, until the next start.
    arena: std.heap.ArenaAllocator,
    forge: issuez.import.contract.Forge = .github,
    host: []const u8 = "",
    token_buf: [512]u8 = undefined,
    token_len: usize = 0,
    /// Written by the task before it posts `signed_in`.
    result: issuez.auth.login.Result = undefined,

    fn start(
        context: *anyopaque,
        forge: issuez.import.contract.Forge,
        host: []const u8,
        token: []const u8,
    ) anyerror!void {
        const w: *SignInWorker = @ptrCast(@alignCast(context));
        if (w.task != null) return error.SignInRunning;
        if (token.len > w.token_buf.len) return error.TokenTooLong;
        _ = w.arena.reset(.retain_capacity);
        w.forge = forge;
        w.host = try w.arena.allocator().dupe(u8, host);
        @memcpy(w.token_buf[0..token.len], token);
        w.token_len = token.len;
        w.task = try w.io.concurrent(work, .{w});
    }

    fn work(w: *SignInWorker) void {
        defer @memset(&w.token_buf, 0);
        w.result = issuez.auth.login.login(w.io, w.gpa, w.arena.allocator(), w.environ_map, .{
            .forge = w.forge,
            .host = w.host,
            .token = w.token_buf[0..w.token_len],
            .cancel = &w.cancel,
        }) catch .{ .forge = w.forge, .host = w.host, .outcome = .{
            .unchecked = "out of memory",
        } };
        if (w.stopping.load(.acquire)) return;
        w.loop.postEvent(.signed_in) catch |err| if (err == error.Canceled) w.io.recancel();
    }

    fn finish(w: *SignInWorker) void {
        if (w.task) |*t| t.await(w.io);
        w.task = null;
    }

    fn stop(w: *SignInWorker) void {
        w.stopping.store(true, .release);
        w.cancel.store(true, .release);
        if (w.task) |*t| t.cancel(w.io);
        w.task = null;
        w.arena.deinit();
    }
};

/// The CLI's sync pipeline, with the TUI worker's Git process and progress.
pub const SyncCall = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    git: *GitProcess,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    /// Kept: `--json`'s `problem` is its first `error:` line.
    err: *std.Io.Writer.Allocating,
    remote: ?[]const u8,
    progress: ?issuez.sync.Progress,
};
const SyncCommand = *const fn (SyncCall) u8;

const MirrorWorker = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    worker: *SyncWorker,
    command: SyncCommand,
    loop: *vaxis.Loop(Event),
    task: ?std.Io.Future(void) = null,
    stopping: std.atomic.Value(bool) = .init(false),
    ok: bool = true,
    text_buf: [400]u8 = undefined,
    text_len: usize = 0,
    /// The remote ("" for the mirrors only), the send offer and the forge
    /// to sign in to, for `App.mirrorDone`.
    summary: sync_job.Summary = .{},

    fn start(context: *anyopaque, remote: ?[]const u8) anyerror!void {
        const w: *MirrorWorker = @ptrCast(@alignCast(context));
        if (w.task != null) return error.MirrorRunning;
        w.worker.readSshConfig();
        const name = if (remote) |n| try w.gpa.dupe(u8, n) else null;
        errdefer if (name) |n| w.gpa.free(n);
        w.task = try w.io.concurrent(work, .{ w, name });
    }

    fn text(w: *const MirrorWorker) []const u8 {
        return w.text_buf[0..w.text_len];
    }

    fn say(w: *MirrorWorker, ok: bool, comptime format: []const u8, args: anytype) void {
        w.ok = ok;
        w.text_len = sync_job.printCut(&w.text_buf, format, args).len;
    }

    fn work(w: *MirrorWorker, remote: ?[]const u8) void {
        defer if (remote) |n| w.gpa.free(n);
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        w.run(a, remote) catch |e| w.say(false, "sync failed: {t}", .{e});
        if (w.stopping.load(.acquire)) return;
        w.loop.postEvent(.mirror_done) catch |err| if (err == error.Canceled) w.io.recancel();
    }

    fn run(w: *MirrorWorker, a: std.mem.Allocator, remote: ?[]const u8) !void {
        w.summary = .{};
        w.summary.setRemote(remote orelse "");
        var env = try w.worker.environment(a);
        var git = try w.worker.openGit(&env);
        defer git.close();
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const code = w.command(.{
            .io = w.io,
            .gpa = w.gpa,
            .arena = a,
            .git = &git,
            .env = &env,
            .out = &out.writer,
            .err = &err,
            .remote = remote,
            .progress = if (remote != null) .{
                .context = w.worker,
                .phase = SyncWorker.onPhase,
            } else null,
        });
        if (out.written().len > 0) return w.summarize(a, out.written(), code == 0);
        const why = firstError(err.written());
        if (remote) |name| return w.say(false, "sync with {s} failed: {s}", .{ name, why });
        w.say(false, "mirror: {s}", .{why});
    }

    /// The first `error:` line, without it; else the first line: not a
    /// note or warning before it.
    fn firstError(stderr: []const u8) []const u8 {
        var lines = std.mem.splitScalar(u8, stderr, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "error: ")) {
            return std.mem.trim(u8, line["error: ".len..], " \t\r");
        };
        lines.reset();
        return std.mem.trim(u8, lines.first(), " \t\r");
    }

    /// "mirrored: github 2 in, 1 out · codeberg 0 in, 3 out".
    fn summarize(
        w: *MirrorWorker,
        a: std.mem.Allocator,
        out: []const u8,
        ok: bool,
    ) !void {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, out, .{});
        var b: std.Io.Writer.Allocating = .init(a);
        const bw = &b.writer;
        const remote = v.object.get("remote") orelse .null;
        if (remote == .object) {
            const fields = remote.object;
            const merged = fields.get("merged").?.object;
            var incoming: i64 = 0;
            for ([_][]const u8{ "created", "fast_forwarded", "merged", "replaced" }) |key| {
                if (merged.get(key)) |n| incoming += n.integer;
            }
            const name = fields.get("name").?.string;
            try bw.print("{s} with {s}: {d} in, {d} out", .{
                if (ok) "synced" else "sync", name, incoming, fields.get("pushed").?.integer,
            });
            if (v.object.get("send_offer")) |offer| if (offer == .object) {
                const repo = offer.object.get("repository").?.object;
                w.summary.setOffer("Send your issues and comments to {s}/{s} on {s} as @{s}?", .{
                    repo.get("owner").?.string,
                    repo.get("name").?.string,
                    repo.get("host").?.string,
                    offer.object.get("login").?.string,
                });
            };
        }
        if (v.object.get("sign_in")) |x| if (x == .object) {
            const forge = issuez.import.contract.Forge.parse(x.object.get("forge").?.string);
            const purpose = std.meta.stringToEnum(
                issuez.auth.login.Purpose,
                x.object.get("for").?.string,
            );
            if (forge != null and purpose != null)
                w.summary.setSignIn(forge.?, x.object.get("host").?.string, purpose.?);
        };
        if (v.object.get("delivery")) |delivery| if (delivery == .object) {
            var sent: i64 = 0;
            for (delivery.object.get("sent").?.object.values()) |n| sent += n.integer;
            try bw.print(" · {d} sent as @{s}", .{ sent, delivery.object.get("login").?.string });
        };
        const pulled = v.object.get("pulled").?.array.items;
        if (pulled.len > 0 or remote == .null) {
            if (remote != .null) try bw.writeAll(" · ");
            try bw.writeAll(if (ok) "mirrored:" else "mirrored, with failures:");
        }
        const pushed = v.object.get("pushed").?.array.items;
        for (pulled, 0..) |p, i| {
            const o = p.object;
            const in = o.get("imported").?.integer + o.get("applied").?.integer;
            const name = o.get("target").?.string;
            const report = for (pushed) |write| {
                const target = write.object.get("target").?.string;
                if (std.mem.eql(u8, target, name)) break write.object;
            } else null;
            const writes = if (report) |r| r.get("writes").?.integer else 0;
            try bw.print("{s} {s} {d} in, {d} out", .{
                if (i == 0) "" else " ·",
                name,
                in,
                writes,
            });
            if (report) |r| {
                const failure = r.get("stopped").?;
                if (failure == .string) try bw.print(" ({s})", .{failure.string});
            }
        }
        sync_job.noteAsYou(bw, &w.summary);
        if (!ok) if (v.object.get("failed_phase")) |p| if (p == .string) {
            try bw.print(" · {s} failed", .{p.string});
        };
        if (v.object.get("problem")) |pr| if (pr == .string) try bw.print(": {s}", .{pr.string});
        w.say(ok, "{s}", .{b.written()});
    }

    fn finish(w: *MirrorWorker) void {
        if (w.task) |*t| t.await(w.io);
        w.task = null;
    }

    fn stop(w: *MirrorWorker) void {
        w.stopping.store(true, .release);
        if (w.task) |*t| t.cancel(w.io);
        w.task = null;
    }
};

test "a mirror run says the JSON's problem and what a token would do" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var w: MirrorWorker = undefined;
    w.summary = .{};
    w.summary.setRemote("origin");
    const json =
        \\{"exit_code":1,"failed_phase":"send","pulled":[],"pushed":[],
        \\"problem":"sending to GitHub takes your token","send_offer":null,
        \\"sign_in":{"forge":"github","host":"github.com","for":"send"},
        \\"delivery":null,"remote":{"name":"origin","merged":{},"pushed":0}}
    ;
    try w.summarize(arena_state.allocator(), json, false);
    try std.testing.expectEqualStrings("sync with origin: 0 in, 0 out · send failed: " ++
        "sending to GitHub takes your token", w.text());
    try std.testing.expect(!w.ok);
    try std.testing.expectEqual(.send, w.summary.sign_in.?.purpose);
    try std.testing.expectEqualStrings("github.com", w.summary.sign_in.?.host());
    const stderr = "warning: .gitissuez:3: unknown key\nerror: no mirror 'x'\n       mirrors: a\n";
    try std.testing.expectEqualStrings("no mirror 'x'", MirrorWorker.firstError(stderr));
    try std.testing.expectEqualStrings("just this", MirrorWorker.firstError("just this\nand"));
}

/// Opens files of the work tree in the flow whose terminal this runs in:
/// `flow FILE:LINE`, which exits once the buffer is closed. Any number at
/// once; quitting ends the waiting, not the editing.
const FileOpener = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    loop: *vaxis.Loop(Event),
    /// The top of the work tree.
    dir: []const u8,
    group: std.Io.Group = .init,

    fn open(context: *anyopaque, path: []const u8, line: u32) anyerror!void {
        const w: *FileOpener = @ptrCast(@alignCast(context));
        const target = try std.fmt.allocPrint(w.gpa, "{s}{c}{s}:{d}", .{
            w.dir, std.fs.path.sep, path, line,
        });
        errdefer w.gpa.free(target);
        try w.group.concurrent(w.io, work, .{ w, target });
    }

    fn work(w: *FileOpener, target: []const u8) std.Io.Cancelable!void {
        defer w.gpa.free(target);
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        _ = std.process.run(arena_state.allocator(), w.io, .{
            .argv = &.{ "flow", target },
            .environ_map = w.environ_map,
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(64 * 1024),
        }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => |x| w.loop.postEvent(.{ .open_failed = x }) catch |p|
                if (p == error.Canceled) return error.Canceled,
        };
    }

    fn stop(w: *FileOpener) void {
        w.group.cancel(w.io);
    }
};

/// The editor integration, for now with flow: edits a description or
/// comment in the flow whose terminal this runs in (`FLOW_TERMINAL`), as
/// `e` and `c` open them and ctrl+o asks. `flow FILE` opens the file
/// there and exits once its buffer is closed, with 1 when it was closed
/// without saving. A task of its own, so the UI keeps going. Cancelling
/// kills `flow`, which leaves the file open in flow.
const EditorWorker = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    loop: *vaxis.Loop(Event),
    /// Where the files are: the git directory.
    dir: []const u8,
    task: ?std.Io.Future(void) = null,
    /// The latest edit: the event of one cancelled before is dropped.
    edit: u32 = 0,
    /// In `gpa`, from `start` until the next one.
    path: []u8 = &.{},
    /// What `start` was given, then what the editor saved.
    text: []u8 = &.{},
    /// Written by the task before it posts.
    outcome: enum { saved, cancelled, failed } = .failed,
    message_buf: [400]u8 = undefined,
    message_len: usize = 0,

    fn start(context: *anyopaque, name: []const u8, text: []const u8) anyerror!void {
        const w: *EditorWorker = @ptrCast(@alignCast(context));
        if (w.task != null) return error.Busy;
        w.release();
        w.path = try std.fs.path.join(w.gpa, &.{ w.dir, name });
        w.text = try w.gpa.dupe(u8, text);
        w.edit +%= 1;
        w.task = try w.io.concurrent(work, .{ w, w.edit });
    }

    fn cancel(context: *anyopaque) void {
        const w: *EditorWorker = @ptrCast(@alignCast(context));
        w.edit +%= 1;
        if (w.task) |*t| t.cancel(w.io);
        w.task = null;
    }

    fn work(w: *EditorWorker, edit: u32) void {
        w.outcome = w.job() catch |e| switch (e) {
            error.Canceled => {
                std.Io.Dir.cwd().deleteFile(w.io, w.path) catch {};
                // Whoever waits on the task must see it too.
                return w.io.recancel();
            },
        };
        std.Io.Dir.cwd().deleteFile(w.io, w.path) catch {};
        w.loop.postEvent(.{ .editor_done = edit }) catch |err| {
            if (err == error.Canceled) w.io.recancel();
        };
    }

    fn job(w: *EditorWorker) error{Canceled}!@FieldType(EditorWorker, "outcome") {
        const io = w.io;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = w.path, .data = w.text }) catch |e| {
            if (e == error.Canceled) return error.Canceled;
            return w.fail("can't write {s}: {t}", .{ w.path, e });
        };
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        const result = std.process.run(arena_state.allocator(), io, .{
            .argv = &.{ "flow", w.path },
            .environ_map = w.environ_map,
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(64 * 1024),
        }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return w.fail("flow isn't on PATH", .{}),
            else => return w.fail("can't run flow: {t}", .{e}),
        };
        const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
        switch (result.term) {
            .exited => |code| if (code == 0) {
                const limit: std.Io.Limit = .limited(TextArea.max_bytes);
                const saved = std.Io.Dir.cwd().readFileAlloc(io, w.path, w.gpa, limit) catch |e| {
                    if (e == error.Canceled) return error.Canceled;
                    return w.fail("can't read {s}: {t}", .{ w.path, e });
                };
                w.gpa.free(w.text);
                w.text = saved;
                return .saved;
            } else if (code == 1 and stderr.len == 0) return .cancelled,
            else => {},
        }
        // What flow said last, else how it ended.
        if (stderr.len > 0) {
            const line = stderr[if (std.mem.findScalarLast(u8, stderr, '\n')) |n| n + 1 else 0..];
            return w.fail("flow: {s}", .{line});
        }
        return w.fail("flow ended: {any}", .{result.term});
    }

    fn fail(
        w: *EditorWorker,
        comptime format: []const u8,
        args: anytype,
    ) @FieldType(EditorWorker, "outcome") {
        const msg = std.fmt.bufPrint(&w.message_buf, format, args) catch &w.message_buf;
        w.message_len = msg.len;
        return .failed;
    }

    /// After `editor_done`: the task is over. Null for a cancelled edit's.
    fn finish(w: *EditorWorker, edit: u32) ?modal.EditorResult {
        if (edit != w.edit) return null;
        if (w.task) |*t| t.await(w.io);
        w.task = null;
        return switch (w.outcome) {
            .saved => .{ .saved = w.text },
            .cancelled => .cancelled,
            .failed => .{ .failed = w.message_buf[0..w.message_len] },
        };
    }

    fn release(w: *EditorWorker) void {
        w.gpa.free(w.path);
        w.gpa.free(w.text);
        w.path = &.{};
        w.text = &.{};
    }

    fn stop(w: *EditorWorker) void {
        cancel(w);
        w.release();
    }
};

/// Posts `tick` every few seconds until stopped.
const Ticker = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    const every_s = 15;

    fn run(t: *Ticker) void {
        var n: u32 = 0;
        while (!t.stop.load(.acquire)) {
            t.io.sleep(.fromMilliseconds(250), .awake) catch {};
            n += 1;
            if (n % (every_s * 4) == 0) _ = t.loop.tryPostEvent(.tick) catch {};
        }
    }
};

/// Live updates: the watcher's listener, on the watcher's thread.
const Live = struct {
    loop: *vaxis.Loop(Event),
    /// `RepoWatcher.Change` bits not handled yet.
    pending: std.atomic.Value(u8) = .init(0),

    fn changed(context: *anyopaque, change: RepoWatcher.Change) void {
        const live: *Live = @ptrCast(@alignCast(context));
        _ = live.pending.fetchOr(@bitCast(change), .acq_rel);
        // Never blocks, so the watcher can always stop. With the queue
        // full the loop wakes anyway, and checks `pending` after every
        // event.
        _ = live.loop.tryPostEvent(.repo_changed) catch {};
    }

    fn take(live: *Live) ?RepoWatcher.Change {
        const change: RepoWatcher.Change = @bitCast(live.pending.swap(0, .acq_rel));
        return if (change.any()) change else null;
    }
};

pub fn main(
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    args: []const []const u8,
    sync_command: SyncCommand,
) u8 {
    // Null: the terminal's.
    var theme: ?ui.Theme = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            out.writeAll(help) catch {};
            return 0;
        }
        const t: ui.Theme = if (std.mem.eql(u8, arg, "--dark"))
            .dark
        else if (std.mem.eql(u8, arg, "--light"))
            .light
        else {
            err.print("git-issue: tui takes --dark or --light, not '{s}'\n", .{arg}) catch {};
            return 2;
        };
        if (theme != null and theme.? != t) {
            err.writeAll("git-issue: tui takes --dark or --light, not both\n") catch {};
            return 2;
        }
        theme = t;
    }
    const interactive = (std.Io.File.stdin().isTty(io) catch false) and
        (std.Io.File.stdout().isTty(io) catch false);
    if (!interactive) {
        err.writeAll("git-issue: 'tui' needs an interactive terminal.\n") catch {};
        return 1;
    }

    var git = GitProcess.open(io, gpa, .{ .path = ".", .environ_map = environ_map }) catch |e| {
        err.print(
            "git-issue: {f}\n",
            .{issuez.errors.Description{ .err = e, .limits = .{} }},
        ) catch {};
        return 1;
    };
    defer git.close();

    const app = gpa.create(App) catch {
        err.writeAll("git-issue: out of memory\n") catch {};
        return 1;
    };
    defer gpa.destroy(app);
    app.init(gpa, &git);
    defer app.deinit();
    // Before taking over the terminal, so a failure is readable.
    app.store.reload() catch |e| {
        var buf: [400]u8 = undefined;
        err.print("git-issue: {s}\n", .{app.store.describe(e, &buf)}) catch {};
        return 1;
    };

    run(io, gpa, environ_map, app, git.common_dir.?, sync_command, theme) catch |e| {
        err.print("git-issue: tui failed: {t}\n", .{e}) catch {};
        return 1;
    };
    return 0;
}

/// The panic handler of a program with the TUI: the terminal back to
/// how it was, if the TUI has it, then the default handler.
pub fn panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    vaxis.recover();
    std.debug.defaultPanic(msg, first_trace_addr);
}

/// For double-clicks: a clock that doesn't jump.
fn nowMs(io: std.Io) i64 {
    const t = std.Io.Timestamp.now(io, .awake);
    return @intCast(@divFloor(t.nanoseconds, std.time.ns_per_ms));
}

/// Unix seconds, for "5m ago".
const nowS = local_time.nowS;

fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
    app: *App,
    git_dir: []const u8,
    sync_command: SyncCommand,
    /// --dark or --light, for this session; null: the saved choice.
    theme_flag: ?ui.Theme,
) !void {
    var buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &buffer);
    defer {
        tty.deinit();
        // Given back: a panic after this leaves the terminal alone.
        vaxis.tty.global_tty = null;
    }
    const writer = tty.writer();

    var vx = try vaxis.init(io, gpa, environ_map, .{});
    defer vx.deinit(gpa, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(writer);
    try writer.flush();
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    // Also turns on focus reports, for `.focus_in`.
    try vx.setMouseMode(writer, true);
    try vx.setBracketedPaste(writer, true);
    try vx.setTitle(writer, "git issue");
    // The colors: the flag's for this session, else the saved choice.
    app.state.theme = if (theme_flag) |t| switch (t) {
        .dark => .dark,
        .light => .light,
    } else savedTheme(io, gpa, environ_map);
    // The terminal's theme, followed even when not used, for P's System:
    // told now and on every change where it can (mode 2031); otherwise
    // its background, asked again with the focus. Ghostty's answers
    // can't be trusted: there it is dark.
    // Its background and text colors too, where it takes 24-bit colors:
    // the grays are mixed from them.
    const ghostty = isGhostty(environ_map);
    var terminal_theme: ?ui.Theme = if (ghostty) .dark else null;
    const colorterm = environ_map.get("COLORTERM") orelse "";
    ui.truecolor = vx.caps.rgb or std.mem.eql(u8, colorterm, "truecolor") or
        std.mem.eql(u8, colorterm, "24bit");
    applyTheme(app.state.theme, terminal_theme);
    if (!ghostty) {
        if (vx.caps.color_scheme_updates) try vx.subscribeToColorSchemeUpdates(writer);
        try vx.queryColor(writer, .bg);
        try vx.queryColor(writer, .fg);
    }

    // Without it, what others write shows when the terminal gets the
    // focus back, or on `r`.
    // Image attachments, where the terminal draws images (kitty's
    // protocol: Ghostty, kitty, WezTerm).
    var images: Images = .{
        .io = io,
        .gpa = gpa,
        .vx = &vx,
        .writer = writer,
        .app = app,
        .loop = &loop,
        .environ_map = environ_map,
    };
    defer images.deinit();
    if (vx.caps.kitty_graphics) app.state.images = images.interface();
    defer app.state.images = null;

    var live: Live = .{ .loop = &loop };
    var watcher: RepoWatcher = undefined;
    var watching = true;
    watcher.init(io, gpa, git_dir, .{ .context = &live, .changed = Live.changed }, .{}) catch |e| {
        watching = false;
        app.state.fail("live updates are off: {t}", .{e});
    };
    // Before the loop stops: the listener posts to it.
    defer if (watching) watcher.deinit();
    // What was written since the first load, before the watcher.
    if (watching) app.changedElsewhere(false);

    // Syncs in the background, with git that never prompts.
    var worker: SyncWorker = .{
        .io = io,
        .gpa = gpa,
        .environ_map = environ_map,
        .loop = &loop,
        .config = app.store.backend,
    };
    app.runner = .{
        .context = &worker,
        .start = SyncWorker.start,
        .merge = SyncWorker.startMerge,
    };
    // Before the loop stops: the task posts to it.
    defer {
        app.runner = null;
        worker.stop();
    }
    // The user's views, kept between sessions.
    // Worktrees share their repository's common directory, and so its views.
    const project: []const u8 = blk: {
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, git_dir, gpa) catch
            break :blk try gpa.dupe(u8, git_dir);
        // Freed as a plain slice: without the sentinel.
        defer gpa.free(real);
        break :blk try gpa.dupe(u8, real);
    };
    defer gpa.free(project);
    var views_file: ViewsFile = .{
        .io = io,
        .gpa = gpa,
        .environ_map = environ_map,
        .project = project,
    };
    views_file.load(&app.state);
    app.views_store = .{
        .context = &views_file,
        .save = ViewsFile.save,
        .templates = ViewsFile.templates,
        .set_template = ViewsFile.setTemplate,
    };
    defer app.views_store = null;
    // After the store: copies of shared views it drops are written so.
    app.loadTeamViews();
    // Now and then, a star on GitHub.
    const timing: star.Timing = .fromEnv(environ_map);
    app.state.star.timing = timing;
    var star_worker: StarWorker = .{
        .io = io,
        .gpa = gpa,
        .environ_map = environ_map,
        .loop = &loop,
        .timing = timing,
    };
    app.star_runner = .{
        .context = &star_worker,
        .check = StarWorker.check,
        .star = StarWorker.give,
        .decline = StarWorker.decline,
    };
    defer {
        app.star_runner = null;
        star_worker.stop();
    }
    var import_worker: ImportWorker = .{
        .io = io,
        .gpa = gpa,
        .environ_map = environ_map,
        .loop = &loop,
        .arena = .init(gpa),
    };
    app.import_runner = .{
        .context = &import_worker,
        .plan = ImportWorker.plan,
        .apply = ImportWorker.apply,
    };
    defer {
        app.import_runner = null;
        import_worker.stop();
    }
    var sign_in_worker: SignInWorker = .{
        .io = io,
        .gpa = gpa,
        .environ_map = environ_map,
        .loop = &loop,
        .arena = .init(gpa),
    };
    app.sign_in_runner = .{ .context = &sign_in_worker, .start = SignInWorker.start };
    defer {
        app.sign_in_runner = null;
        sign_in_worker.stop();
    }
    var mirror_worker: MirrorWorker = .{
        .io = io,
        .gpa = gpa,
        .worker = &worker,
        .command = sync_command,
        .loop = &loop,
    };
    app.mirror_runner = .{ .context = &mirror_worker, .start = MirrorWorker.start };
    defer {
        app.mirror_runner = null;
        mirror_worker.stop();
    }
    // The editor integration: in a flow terminal, descriptions and
    // comments are edited in flow.
    var editor_worker: EditorWorker = .{
        .io = io,
        .gpa = gpa,
        .environ_map = environ_map,
        .loop = &loop,
        .dir = project,
    };
    if (environ_map.get("FLOW_TERMINAL") != null) app.editor_runner = .{
        .context = &editor_worker,
        .start = EditorWorker.start,
        .cancel = EditorWorker.cancel,
    };
    defer {
        app.editor_runner = null;
        editor_worker.stop();
    }
    const work_tree = app.store.backend.work_tree;
    var opener: FileOpener = .{
        .io = io,
        .gpa = gpa,
        .environ_map = environ_map,
        .loop = &loop,
        .dir = work_tree orelse "",
    };
    if (environ_map.get("FLOW_TERMINAL") != null and work_tree != null)
        app.code_opener = .{ .context = &opener, .open = FileOpener.open };
    defer {
        app.code_opener = null;
        opener.stop();
    }
    var ticker: Ticker = .{ .io = io, .loop = &loop };
    ticker.thread = std.Thread.spawn(.{}, Ticker.run, .{&ticker}) catch null;
    defer if (ticker.thread) |t| {
        ticker.stop.store(true, .release);
        t.join();
    };

    // What today is where the user is.
    var zone = local_time.load(io, gpa, environ_map);
    defer zone.deinit(gpa);

    // What the remote has by now, in the background: the UI is there
    // meanwhile, and a remote that can't be reached shows in the badge only.
    if (pullsOnStart(io, gpa, environ_map)) app.startSync(.merge, true);

    // An event loop: runs until the user quits.
    while (true) {
        const input: ?State.Input = switch (try loop.nextEvent()) {
            .key_press => |k| .{ .key = k },
            // The loop has already turned pixel positions into cells.
            // The pointer moving with no button held changes nothing:
            // no frame for it.
            .mouse => |m| if (m.type == .motion and m.button == .none) continue else .{
                .mouse = m,
            },
            .paste_start => .paste_start,
            .paste_end => .paste_end,
            .winsize => |ws| blk: {
                try vx.resize(gpa, tty.writer(), ws);
                break :blk null;
            },
            .focus_in => blk: {
                // Others may have written meanwhile, git config too.
                app.changedElsewhere(true);
                // And the terminal's theme may have changed.
                if (!ghostty and !vx.caps.color_scheme_updates) {
                    try vx.queryColor(writer, .bg);
                    try vx.queryColor(writer, .fg);
                }
                break :blk null;
            },
            .color_scheme => |scheme| blk: {
                if (ghostty) break :blk null;
                terminal_theme = scheme;
                applyTheme(app.state.theme, terminal_theme);
                // Its new shades, for the grays.
                try vx.queryColor(writer, .bg);
                try vx.queryColor(writer, .fg);
                break :blk null;
            },
            .color_report => |report| blk: {
                if (ghostty) break :blk null;
                switch (report.kind) {
                    .bg => {
                        // Mode 2031's word comes first, where it is told.
                        if (!vx.caps.color_scheme_updates) {
                            terminal_theme = ui.themeOf(report.value);
                        }
                        ui.terminalColors(.bg, report.value);
                    },
                    .fg => ui.terminalColors(.fg, report.value),
                    else => {},
                }
                applyTheme(app.state.theme, terminal_theme);
                break :blk null;
            },
            .repo_changed => null,
            .sync_phase => blk: {
                app.syncPhase(@fromBackingInt(@intCast(worker.phase.load(.acquire))));
                break :blk null;
            },
            .sync_done => blk: {
                app.syncDone(worker.finish(), nowS(io));
                break :blk null;
            },
            .patch_merged => blk: {
                app.patchMerged(worker.finishMerge());
                break :blk null;
            },
            .tick => blk: {
                app.tick(nowS(io));
                break :blk null;
            },
            .star_checked => blk: {
                star_worker.finish();
                app.starChecked(star_worker.checked, nowS(io));
                break :blk null;
            },
            .images_fetched => blk: {
                images.fetched();
                break :blk null;
            },
            .star_done => blk: {
                star_worker.finish();
                app.starDone(star_worker.outcome);
                break :blk null;
            },
            .import_planned => blk: {
                import_worker.finish();
                const w = &import_worker;
                app.importPlanned(w.sourceName(), w.rows, w.items);
                break :blk null;
            },
            .import_done => blk: {
                import_worker.finish();
                app.importDone(import_worker.summary);
                break :blk null;
            },
            .mirror_done => blk: {
                mirror_worker.finish();
                app.mirrorDone(mirror_worker.ok, mirror_worker.text(), &mirror_worker.summary);
                break :blk null;
            },
            .signed_in => blk: {
                sign_in_worker.finish();
                app.signedIn(sign_in_worker.result);
                break :blk null;
            },
            .open_failed => |e| blk: {
                app.state.fail("flow can't open it: {t}", .{e});
                break :blk null;
            },
            .editor_done => |edit| blk: {
                if (editor_worker.finish(edit)) |result| app.editorDone(result);
                break :blk null;
            },
        };
        if (input) |in| if (!try app.handle(in, nowMs(io))) break;
        // To the system clipboard, by the terminal (OSC 52).
        if (app.state.takeClipboard()) |text| {
            vx.copyToSystemClipboard(writer, text, gpa) catch |e| {
                app.state.fail("couldn't copy: {t}", .{e});
            };
        }
        // Forge IDs shown or hidden (F): kept for the next session.
        if (app.state.takeHiddenForges()) |hidden| {
            if (!views_file.saveHiddenForges(hidden)) {
                app.state.fail("which forges' IDs show couldn't be saved", .{});
            }
        }
        // P's choice: used, and saved for the next session.
        if (app.state.takeTheme()) |t| {
            applyTheme(t, terminal_theme);
            if (!saveTheme(io, gpa, environ_map, t)) {
                app.state.fail("the colors couldn't be saved for the next session", .{});
            }
        }
        if (live.take()) |change| app.changedElsewhere(change.config);
        const now = nowS(io);
        app.state.utc_offset_s = zone.offsetAt(now);
        try app.draw(vx.window(), now);
        // Colors of the other kind than the terminal's (unknown: dark)
        // bring their own background and text.
        if (ui.theme != (terminal_theme orelse .dark)) ui.paintDefaults(vx.screen.buf);
        try vx.render(writer);
        try writer.flush();
    }
}

test {
    _ = @import("text.zig");
    _ = @import("markdown.zig");
    _ = @import("copy.zig");
    _ = @import("context_menu.zig");
    _ = @import("list_view.zig");
    _ = @import("ui.zig");
    _ = @import("diff_view.zig");
    _ = @import("store.zig");
    _ = @import("timeline_view.zig");
    _ = @import("timeline_draft.zig");
    _ = @import("sync_job.zig");
    _ = import_job;
    _ = star;
    _ = user_state;
    _ = custom_view;
    _ = app_mod;
    _ = @import("app_test.zig");
    _ = @import("patch_test.zig");
}

/// Where tokens come from, as for `git issue import`.
fn tokenOptionsOf(
    io: std.Io,
    a: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    git: ?*GitProcess,
) issuez.auth.token.Options {
    const auth = issuez.auth;
    var o: auth.token.Options = .{};
    if (git) |g| o.toolsFromConfig(a, g);
    const path = (auth.store.path(a, environ_map) catch null) orelse return o;
    o.store_path = path;
    o.store = auth.store.load(io, a, path) catch null;
    return o;
}
