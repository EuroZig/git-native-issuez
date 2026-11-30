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
const star = @import("star.zig");
const user_state = @import("user_state.zig");
const custom_view = @import("custom_view.zig");
const modal = @import("modal.zig");
const TextArea = @import("text.zig").TextArea;
const local_time = issuez.local_time;

const GitProcess = issuez.backend.GitProcess;
const App = app_mod.App(GitProcess);

/// completion.zig keeps a copy for builds without the TUI.
pub const help =
    \\usage: git issue tui
    \\
    \\Interactive terminal UI: a list, a kanban board, milestones, a timeline
    \\and a detail view.
    \\Press ? inside for the keys; the mouse works everywhere.
    \\
    \\Options:
    \\   -h, --help    Show this help
    \\
;

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    focus_in,
    paste_start,
    paste_end,
    /// The watcher saw others write; what they changed is in `Live`.
    repo_changed,
    /// The sync job moved on: `SyncWorker.phase`.
    sync_phase,
    /// The sync job is done: `SyncWorker.summary`.
    sync_done,
    /// Every few seconds, for automatic syncs.
    tick,
    /// Whether to ask for a star: `StarWorker.checked`.
    star_checked,
    /// The star was given: `StarWorker.outcome`.
    star_done,
    /// The user's editor is done: `EditorWorker.finish`, with the edit.
    editor_done: u32,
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
        // Read each time: git config may have changed meanwhile.
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        w.own_ssh = w.environ_map.get(
            "GIT_SSH_COMMAND",
        ) != null or w.environ_map.get("GIT_SSH") != null or
            (w.config.configGet(arena_state.allocator(), "core.sshCommand") catch null) != null;
        w.task = try w.io.concurrent(work, .{w});
    }

    fn work(w: *SyncWorker) void {
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        w.summary = w.job(arena_state.allocator());
        w.post(.sync_done);
    }

    fn job(w: *SyncWorker, a: std.mem.Allocator) sync_job.Summary {
        const remote = w.remote_buf[0..w.remote_len];
        var out: sync_job.Summary = .{ .kind = w.kind, .auto = w.auto };
        out.setRemote(remote);
        const git_or_error = blk: {
            // Without the terminal (`no_terminal`), ssh can't ask there,
            // and no askpass window asks instead.
            var env = w.environ_map.clone(a) catch |e| break :blk e;
            env.put("SSH_ASKPASS_REQUIRE", "never") catch |e| break :blk e;
            if (!w.own_ssh) {
                var ssh_buf: [512]u8 = undefined;
                env.put(
                    "GIT_SSH_COMMAND",
                    sync_job.sshCommand(&ssh_buf, w.controlDir(a)),
                ) catch |e| break :blk e;
            }
            break :blk GitProcess.open(
                w.io,
                w.gpa,
                .{ .path = ".", .environ_map = &env, .no_terminal = true },
            );
        };
        var git = git_or_error catch |e| {
            out.fail(
                "{s} with {s} failed: {f}",
                .{ w.kind.label(), remote, issuez.errors.Description{ .err = e, .limits = .{} } },
            );
            return out;
        };
        defer git.close();
        return sync_job.run(GitProcess, &git, a, remote, w.kind, w.auto, w.fetched, .{
            .context = w,
            .phase = onPhase,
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
        const file = user_state.path(vf.io, a, vf.environ_map) orelse return;
        const state = user_state.load(vf.io, a, file) orelse
            return s.fail("your views couldn't be read: {s} isn't as it should be", .{file});
        _ = custom_view.load(s, user_state.viewsOf(state, vf.project)) catch
            s.fail("out of memory", .{});
    }

    fn save(context: *anyopaque, views: []const custom_view.Saved) bool {
        const vf: *ViewsFile = @ptrCast(@alignCast(context));
        var arena_state: std.heap.ArenaAllocator = .init(vf.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const file = user_state.path(vf.io, a, vf.environ_map) orelse return false;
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
        const file = user_state.path(vf.io, a, vf.environ_map) orelse return null;
        const state = user_state.load(vf.io, a, file) orelse return null;
        return state.templates;
    }

    fn setTemplate(context: *anyopaque, name: []const u8, views: ?[]const custom_view.Saved) bool {
        const vf: *ViewsFile = @ptrCast(@alignCast(context));
        var arena_state: std.heap.ArenaAllocator = .init(vf.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const file = user_state.path(vf.io, a, vf.environ_map) orelse return false;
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

/// Edits a description or comment in the flow whose terminal this runs
/// in: `flow FILE` opens the file there and exits once its buffer is
/// closed, with 1 when it was closed without saving. A task of its own,
/// so the UI keeps going. Cancelling kills `flow`, which leaves the file
/// open in flow.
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
) u8 {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            out.writeAll(help) catch {};
            return 0;
        }
        err.print("git-issue: tui takes no arguments, not '{s}'\n", .{arg}) catch {};
        return 2;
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

    run(io, gpa, environ_map, app, git.common_dir.?) catch |e| {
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

    // Without it, what others write shows when the terminal gets the
    // focus back, or on `r`.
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
    app.runner = .{ .context = &worker, .start = SyncWorker.start };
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
    // In a flow terminal, descriptions and comments are edited in flow.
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
    var ticker: Ticker = .{ .io = io, .loop = &loop };
    ticker.thread = std.Thread.spawn(.{}, Ticker.run, .{&ticker}) catch null;
    defer if (ticker.thread) |t| {
        ticker.stop.store(true, .release);
        t.join();
    };

    // What today is where the user is.
    var zone = local_time.load(io, gpa, environ_map);
    defer zone.deinit(gpa);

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
            .tick => blk: {
                app.tick(nowS(io));
                break :blk null;
            },
            .star_checked => blk: {
                star_worker.finish();
                app.starChecked(star_worker.checked, nowS(io));
                break :blk null;
            },
            .star_done => blk: {
                star_worker.finish();
                app.starDone(star_worker.outcome);
                break :blk null;
            },
            .editor_done => |edit| blk: {
                if (editor_worker.finish(edit)) |result| app.editorDone(result);
                break :blk null;
            },
        };
        if (input) |in| if (!try app.handle(in, nowMs(io))) break;
        if (live.take()) |change| app.changedElsewhere(change.config);
        const now = nowS(io);
        app.state.utc_offset_s = zone.offsetAt(now);
        try app.draw(vx.window(), now);
        try vx.render(writer);
        try writer.flush();
    }
}

test {
    _ = @import("text.zig");
    _ = @import("markdown.zig");
    _ = @import("filter.zig");
    _ = @import("ui.zig");
    _ = @import("store.zig");
    _ = @import("milestone_filter.zig");
    _ = @import("timeline_view.zig");
    _ = @import("timeline_draft.zig");
    _ = @import("sync_job.zig");
    _ = star;
    _ = user_state;
    _ = custom_view;
    _ = app_mod;
    _ = @import("app_test.zig");
}
