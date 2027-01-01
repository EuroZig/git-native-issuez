//! Everything the TUI shows and how input changes it, without the
//! repository: input returns an `Action` for `App` to carry out against
//! the store. Views read the snapshot through `snap`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const ui = @import("ui.zig");
const filter = @import("issuez").filter;
const store = @import("store.zig");
const text_mod = @import("text.zig");
const list_view = @import("list_view.zig");
const board_view = @import("board_view.zig");
const detail_view = @import("detail_view.zig");
const context_menu = @import("context_menu.zig");
const milestones_view = @import("milestones_view.zig");
const milestone_view = @import("milestone_view.zig");
const milestone_filter = @import("issuez").milestone_filter;
const timeline_view = @import("timeline_view.zig");
const sync_job = @import("sync_job.zig");
const merge_job = @import("merge_job.zig");
const modal_mod = @import("modal.zig");
const star_mod = @import("star.zig");
const custom_view = @import("custom_view.zig");
const copy_mod = @import("copy.zig");
const filter_completion = @import("filter_completion.zig");
const patches_view = @import("patches_view.zig");
const patch_detail = @import("patch_detail.zig");
const diff_view = @import("diff_view.zig");
const user_state = @import("user_state.zig");

const State = @This();
const Id = store.Id;
const Snapshot = store.Snapshot;
const TextArea = text_mod.TextArea;
pub const Modal = modal_mod.Modal;
pub const Field = modal_mod.Field;

const K = vaxis.Key;

pub const Input = union(enum) {
    key: vaxis.Key,
    mouse: vaxis.Mouse,
    paste_start,
    paste_end,
};

/// What `App` does with the repository. Strings live in the open modal's
/// arena, or are static; `move`'s column name is the snapshot's, which
/// the write replaces.
pub const Action = union(enum) {
    none,
    quit,
    reload,
    create: store.CreateInput,
    edit: struct { id: Id, spec: issuez.engine.EditSpec },
    milestone: struct { id: Id, name: []const u8 },
    milestone_link: struct { id: Id, link: store.MilestoneLink },
    state: struct { id: Id, state: []const u8 },
    comment: struct { id: Id, text: []const u8 },
    /// The open `Editor`'s text into the user's editor, when they have one
    /// (the editor integration): as `e` and `c` open it.
    external_edit,
    /// The same, asked for with ctrl+o: without an editor, says so.
    open_editor,
    /// Stops waiting for the user's editor, and closes the `Editor`.
    cancel_external_edit,
    /// Close an open issue, reopen a done one.
    toggle: Id,
    /// A patch made a draft, or ready for review.
    draft: struct { id: Id, draft: bool },
    /// A comment on a patch, kept here until the review is submitted.
    draft_comment: struct { to: diff_view.Draft, text: []const u8 },
    /// The user's editor at these lines, as they are in the work tree.
    open_code: diff_view.Where,
    drop_draft: struct { id: Id, draft: issuez.engine.Oid },
    review: struct { of: diff_view.Review, text: []const u8 },
    /// The branch checked out, as a new patch: asks for its title first,
    /// or opens the one it has already.
    propose_patch,
    /// Shows the patch, and asks how to merge it.
    merge_menu: Id,
    create_patch: store.NewPatch,
    merge_patch: merge_job.Ask,
    /// The branch's new commits, as the patch's next revision.
    update_patch: Id,
    checkout_patch: Id,
    /// An answer to a comment, at once.
    reply: struct { id: Id, to: issuez.engine.Oid, text: []const u8 },
    /// The thread `comment` is in, settled or open again.
    resolve_thread: struct { id: Id, comment: issuez.engine.Oid, resolved: bool },
    /// To a board column: a workflow state, or done.
    move: struct { id: Id, column: []const u8, done: bool },
    /// To `at` among `others`, its column's other cards in your order as
    /// shown (in the input arena). With `column`, into that board column
    /// from another, its workflow state in the same commit.
    reorder: struct { id: Id, others: []const Id, at: u32, column: ?[]const u8 = null },
    create_milestone: store.MilestoneInput,
    edit_milestone: struct { id: Id, edit: store.MilestoneEdit },
    /// The milestone view, for a catalog milestone.
    show_milestone: struct { id: Id, open_only: bool = false },
    /// Several issues to a milestone, all or none. `unmark`: the marks
    /// they came from, cleared once moved.
    move_issues: struct { ids: []const Id, link: store.MilestoneLink, unmark: []const Id = &.{} },
    /// Several issues under one parent, all or none.
    adopt: struct { parent: Id, ids: []const Id },
    /// `create`, keeping the quick-add prompt open for the next one.
    quick_create: store.CreateInput,
    /// Into the timeline's draft.
    stage: @import("timeline_draft.zig").Op,
    /// Writes the timeline's draft, all or none.
    apply_draft,
    /// Applies or discards the draft, then goes on to `then`.
    leave_timeline: struct { apply: bool, then: timeline_view.edit.Leave },
    /// With the remote, in the background.
    sync: sync_job.Kind,
    /// The answer to "send through the forge?" after a refused push:
    /// remembered in `issue.<remote>.send`; yes sends now.
    send_through_forge: struct { yes: bool, remote: []const u8, kind: sync_job.Kind },
    /// Run the mirrors of `.gitissuez` (`git issue sync`).
    mirror_run,
    /// The repository's setup (F): open it, or change `.gitissuez`.
    mirror_setup: @import("mirror_setup.zig").Op,
    open_sync_panel,
    /// A quarantined issue or milestone, by full ID.
    resolve: struct { id: Id, how: issuez.sync.Resolution },
    /// The remote syncs go to; in the modal arena.
    choose_remote: []const u8,
    /// A click on the star notice.
    star: ui.StarChoice,
    /// The filter and sort shown, as the user's view on `slot`; the name
    /// is in the modal arena.
    save_view: struct { slot: u8, name: []const u8 },
    delete_view: u8,
    /// The templates of views, in a menu: `App` reads them.
    templates_menu,
    /// The views of this repository as the template `name` (in the modal
    /// arena); `replace` once the user said yes to replacing one.
    save_template: struct { name: []const u8, replace: bool = false },
    /// The template's views in place of this repository's; `confirmed`
    /// once the user said yes to replacing them.
    load_template: struct { name: []const u8, confirmed: bool = false },
    delete_template: []const u8,
    /// The import prompt, prefilled from the remote: `App` reads its URL.
    import_open,
    /// Read what the prompt names into a plan, in the background; the
    /// text is in the modal arena.
    import_plan: []const u8,
    /// Write these items of the plan (indices into it), in the background.
    import_apply: []const u32,
    /// Check and save this token for the token prompt's forge, then
    /// run again what wanted it; in the modal arena.
    sign_in: []const u8,
};

/// An import running in the background.
pub const ImportUi = struct {
    phase: ?enum { planning, applying } = null,
    /// The plan's items, for `import_apply`.
    items: u32 = 0,
};

/// Where syncing stands, for the badge and the panel.
pub const SyncUi = struct {
    running: ?sync_job.Kind = null,
    auto: bool = false,
    /// What the user asked for while an automatic one runs: starts after it.
    queued: ?sync_job.Kind = null,
    phase: ?issuez.sync.Phase = null,
    last: ?sync_job.Summary = null,
    /// Unix seconds the last one finished.
    last_at: i64 = 0,
    /// The last one failed and nobody looked yet: the badge is red.
    failed: bool = false,
    /// The last automatic one started, unix seconds.
    auto_at: i64 = 0,
    /// The last fetch that worked: when, and from where.
    fetched_at: i64 = 0,
    fetched_buf: [256]u8 = undefined,
    fetched_len: u16 = 0,
    /// The remote of the one running.
    remote_buf: [256]u8 = undefined,
    remote_len: u16 = 0,

    pub fn fetchedFrom(u: *const SyncUi) []const u8 {
        return u.fetched_buf[0..u.fetched_len];
    }

    pub fn setFetched(u: *SyncUi, remote: []const u8, at: i64) void {
        u.fetched_len = @intCast(@min(remote.len, u.fetched_buf.len));
        @memcpy(u.fetched_buf[0..u.fetched_len], remote[0..u.fetched_len]);
        u.fetched_at = at;
    }

    pub fn runningRemote(u: *const SyncUi) []const u8 {
        return u.remote_buf[0..u.remote_len];
    }

    pub fn setRunningRemote(u: *SyncUi, name: []const u8) void {
        u.remote_len = @intCast(@min(name.len, u.remote_buf.len));
        @memcpy(u.remote_buf[0..u.remote_len], name[0..u.remote_len]);
    }
};

gpa: Allocator,
snap: *const Snapshot,
view: ui.View = .list,
/// The views to go back to, the last one first: from an issue to the
/// milestone it was opened from, to the milestones.
nav: [max_nav]ui.View = undefined,
nav_len: u8 = 0,
/// Without the text, which is `search`'s: see `currentQuery`.
query: filter.Query = .{},
search: TextArea = .init(false),
search_focused: bool = false,
/// The filter was typed, or a view opened: a hint about it is due.
filter_hint_due: bool = false,
/// What may come at the filter's cursor, from the last frame (its arena):
/// what the dropdown's keys and clicks act on (`filter_completion.zig`).
completion: filter.Completion = .{},
/// The dropdown's highlighted item; null: none, Tab takes the first.
completion_sel: ?u8 = null,
/// Escape closed the dropdown; typing opens it again.
completion_closed: bool = false,
/// ctrl+n opened it for an empty term, which shows none by itself: Tab,
/// ↓ and Escape there do what they did before the dropdown.
completion_open: bool = false,
/// The last frame drew it: its keys act only then.
completion_drawn: bool = false,
list: list_view.State = .{},
board: board_view.State = .{},
detail: detail_view.State = .{},
milestones: milestones_view.State = .{},
/// The board's query, in your order first; its text is `bd_search`'s.
bd_query: filter.Query = default_bd_query,
bd_search: TextArea = .init(false),
/// The milestones view's query, without the text, which is `ms_search`'s.
ms_query: milestone_filter.Query = .{},
ms_search: TextArea = .init(false),
milestone: milestone_view.State = .{},
/// The milestone view's issue query, in tree mode first: milestones
/// follow the tree. Its text is `mv_search`'s.
mv_query: filter.Query = .{ .tree = true },
mv_search: TextArea = .init(false),
timeline: timeline_view.State = .{},
/// The timeline's issue query, by start date; its text is `tl_search`'s.
tl_query: filter.Query = default_tl_query,
tl_search: TextArea = .init(false),
patches: list_view.State = .{},
/// The patches' query, the last changed first; its text is `pt_search`'s.
pt_query: filter.Query = .{ .key = .updated },
pt_search: TextArea = .init(false),
/// `[patches]` of `.gitissuez`; set when it is read. Its name is the forge
/// arena's.
patch_config: issuez.repo_config.Patches = .{},
/// Of the patch the detail view shows; `App` keeps it up to date.
patch_info: patch_detail.Info = .{},
/// What the patch it is of changes; `App` reads it.
diff: diff_view.State = .{},
/// The user's views, by key: 5 first, 0 last.
views: [custom_view.max]?custom_view.View = @splat(null),
/// Copies of the repository's views, hidden while those show; the gpa's.
view_copies: std.ArrayList(custom_view.Copy) = .empty,
/// The one shown, by slot: its filter and sort are in its default view's
/// query, whose own wait in `stash`.
custom: ?u8 = null,
stash: custom_view.Stash = .{},
stash_base: custom_view.Base = .list,
/// For dates typed as `+3d` and for what is late: the date of the last
/// frame drawn, where the user is.
today: issuez.format.fields.Date = .{ .year = 1970, .month = 1, .day = 1 },
/// Seconds the local clock is ahead of UTC, set before each frame: it
/// changes with summer time.
utc_offset_s: i32 = 0,
sync: SyncUi = .{},
import: ImportUi = .{},
star: star_mod.Ui = .{},
/// Unix seconds of the last frame drawn.
now_s: i64 = 0,
/// A second q or ctrl+c quits while a sync runs.
quit_armed: bool = false,
modal: ?Modal = null,
/// The issue the open modal edits, at the tip it showed when it opened:
/// what its write expects, so a change made meanwhile isn't overwritten.
modal_tip: ?ModalTip = null,
/// Strings of the open modal and its action.
modal_arena: std.heap.ArenaAllocator,
/// Owns `forges` and `hidden_forges`.
forge_arena: std.heap.ArenaAllocator,
/// `.gitissuez`'s mirrors, for the issues' forge IDs (`gh#40`); set when it
/// is read (`setForges`).
forges: []const issuez.repo_config.Mirror = &.{},
/// The mirrors whose IDs this user hides in this repository, by name: kept
/// in tui.zon by the program (`takeHiddenForges`).
hidden_forges: []const []const u8 = &.{},
hidden_forges_changed: bool = false,
hits: ui.Hits = .{},
/// Set by the terminal loop where the terminal draws images.
images: ?ui.Images = null,
/// One frame's strings, rows and columns. Input reads the rows and
/// columns of the frame last drawn: what the user sees.
frame_arena: std.heap.ArenaAllocator,
/// For arena use while handling input, reset per input.
input_arena: std.heap.ArenaAllocator,
status_buf: [512]u8 = undefined,
status_len: u16 = 0,
status_kind: enum { info, err } = .info,
/// Text for the clipboard, until the frame goes to the terminal
/// (`takeClipboard`).
clipboard: std.ArrayList(u8) = .empty,
clipboard_ready: bool = false,
/// The colors chosen: the terminal's, dark or light. Set by the program
/// at the start; a choice in P's menu waits for it in `theme_chosen`.
theme: user_state.Theme = .system,
theme_chosen: bool = false,
last_click: ?Click = null,
drag: ?Drag = null,
pasting: bool = false,
/// A second Escape in a form with text in it discards it.
discard_armed: bool = false,
/// The last frame showed nothing but "Terminal too small": keys act on
/// nothing but quitting.
too_small: bool = false,

const Click = struct { target: ui.Target, ms: i64 };

pub const ModalTip = struct { id: Id, tip: ?issuez.engine.Oid };

/// A card held with the mouse.
pub const Drag = struct {
    card: ui.Target.Card,
    id: Id,
    /// The column under the pointer.
    over: ?u16 = null,
    /// On the board: where in that column it would land, as an index
    /// into its cards (`board_view.slotAt`).
    slot: ?u32 = null,
    moved: bool = false,
};

pub const double_click_ms = 400;
pub const default_tl_query: filter.Query = .{ .tree = true, .key = .start };
pub const default_bd_query: filter.Query = .{ .key = .rank };
const max_nav = 8;

pub fn init(gpa: Allocator, snap: *const Snapshot) State {
    return .{
        .gpa = gpa,
        .snap = snap,
        .modal_arena = .init(gpa),
        .forge_arena = .init(gpa),
        .frame_arena = .init(gpa),
        .input_arena = .init(gpa),
    };
}

pub fn deinit(s: *State) void {
    s.closeModal();
    custom_view.deinit(s);
    s.search.deinit(s.gpa);
    s.bd_search.deinit(s.gpa);
    s.ms_search.deinit(s.gpa);
    s.mv_search.deinit(s.gpa);
    s.tl_search.deinit(s.gpa);
    s.pt_search.deinit(s.gpa);
    s.diff.deinit(s.gpa);
    s.timeline.deinit(s.gpa);
    s.milestone.deinit(s.gpa);
    s.hits.deinit(s.gpa);
    s.detail.deinit(s.gpa);
    s.clipboard.deinit(s.gpa);
    s.modal_arena.deinit();
    s.forge_arena.deinit();
    s.frame_arena.deinit();
    s.input_arena.deinit();
    s.* = undefined;
}

// Status line.

pub fn info(s: *State, comptime format: []const u8, args: anytype) void {
    s.setStatus(.info, format, args);
}

pub fn fail(s: *State, comptime format: []const u8, args: anytype) void {
    s.setStatus(.err, format, args);
}

/// `fail`, for a key or an answer that goes no further.
pub fn failed(s: *State, comptime format: []const u8, args: anytype) Action {
    s.fail(format, args);
    return .none;
}

/// `info`, likewise.
/// J and K: the issue at `index` of `issues`, shown in your order, a place
/// up or down.
pub fn reorderStep(
    s: *State,
    issues: []const u32,
    index: usize,
    delta: i32,
) Allocator.Error!Action {
    const to = @as(i64, @intCast(index)) + delta;
    if (to < 0 or to >= issues.len) return .none;
    const id: Id = .of(s.snap.issues[issues[index]].id);
    return .{ .reorder = .{ .id = id, .others = try s.othersBut(issues, id), .at = @intCast(to) } };
}

/// `issues` but `skip`, for `Action.reorder`: in the input arena.
pub fn othersBut(s: *State, issues: []const u32, skip: Id) Allocator.Error![]const Id {
    var out: std.ArrayList(Id) = .empty;
    for (issues) |i| {
        if (skip.eql(s.snap.issues[i].id)) continue;
        try out.append(s.input_arena.allocator(), .of(s.snap.issues[i].id));
    }
    return out.items;
}

pub fn noted(s: *State, comptime format: []const u8, args: anytype) Action {
    s.info(format, args);
    return .none;
}

/// A message too long for the buffer is cut, ending in `…`.
fn setStatus(
    s: *State,
    kind: @TypeOf(s.status_kind),
    comptime format: []const u8,
    args: anytype,
) void {
    const ellipsis = "…";
    var w: std.Io.Writer = .fixed(&s.status_buf);
    var len: usize = 0;
    if (w.print(format, args)) |_| {
        len = w.buffered().len;
    } else |_| {
        // Back to a codepoint boundary with room for the ellipsis.
        len = s.status_buf.len - ellipsis.len;
        while (len > 0 and (s.status_buf[len] & 0xC0) == 0x80) len -= 1;
        @memcpy(s.status_buf[len..][0..ellipsis.len], ellipsis);
        len += ellipsis.len;
    }
    s.status_len = @intCast(len);
    s.status_kind = kind;
}

pub fn status(s: *const State) []const u8 {
    return s.status_buf[0..s.status_len];
}

// Clipboard.

/// Puts `text` on the clipboard with the next frame, and says so. `text`
/// may be the status message.
pub fn copyText(s: *State, text: []const u8, what: []const u8) void {
    s.clipboard.clearRetainingCapacity();
    s.clipboard.appendSlice(s.gpa, text) catch {
        s.clipboard_ready = false;
        return s.fail("out of memory", .{});
    };
    s.clipboard_ready = true;
    if (text.len == 0) return s.info("copied {s}: it is empty", .{what});
    s.info("copied {s} ({d} {s})", .{
        what,
        text.len,
        if (text.len == 1) "byte" else "bytes",
    });
}

// Theme.

/// P's choice: the colors from the next frame on, and saved for the
/// next session by the program (`takeTheme`).
pub fn chooseTheme(s: *State, t: user_state.Theme) void {
    s.theme = t;
    s.theme_chosen = true;
    s.info("colors: {s}", .{switch (t) {
        .system => "the terminal's, light or dark",
        .dark => "dark",
        .light => "light",
    }});
}

// Forge IDs.

/// `.gitissuez`'s mirrors and the ones hidden here, copied.
pub fn setForges(
    s: *State,
    mirrors: []const issuez.repo_config.Mirror,
    hidden: []const []const u8,
) Allocator.Error!void {
    var next: std.heap.ArenaAllocator = .init(s.gpa);
    errdefer next.deinit();
    const a = next.allocator();
    const ms = try a.alloc(issuez.repo_config.Mirror, mirrors.len);
    for (mirrors, ms) |m, *o| o.* = .{
        .name = try a.dupe(u8, m.name),
        .url = try a.dupe(u8, m.url),
        .alias = if (m.alias) |x| try a.dupe(u8, x) else null,
        .is_default = m.is_default,
    };
    const hs = try a.alloc([]const u8, hidden.len);
    for (hidden, hs) |h, *o| o.* = try a.dupe(u8, h);
    // It lives there too.
    if (s.patch_config.default_base) |b| s.patch_config.default_base = try a.dupe(u8, b);
    s.forge_arena.deinit();
    s.forge_arena = next;
    s.forges = ms;
    s.hidden_forges = hs;
}

/// `.gitissuez`'s `[patches]`, copied.
pub fn setPatchConfig(s: *State, c: issuez.repo_config.Patches) Allocator.Error!void {
    s.patch_config = .{ .required_approvals = c.required_approvals };
    if (c.default_base) |b| s.patch_config.default_base = try s.forge_arena.allocator().dupe(u8, b);
}

/// Whether mirror `name`'s IDs are hidden here.
pub fn forgeHidden(s: *const State, name: []const u8) bool {
    for (s.hidden_forges) |h| if (std.mem.eql(u8, h, name)) return true;
    return false;
}

/// Shows or hides mirror `name`'s IDs, saved for the next session by the
/// program (`takeHiddenForges`).
pub fn showForge(s: *State, name: []const u8, show: bool) void {
    if (s.forgeHidden(name) != show) return;
    var hidden: std.ArrayList([]const u8) = .empty;
    const a = s.forge_arena.allocator();
    for (s.hidden_forges) |h| if (!std.mem.eql(u8, h, name))
        hidden.append(a, h) catch return s.fail("out of memory", .{});
    if (!show) hidden.append(a, a.dupe(u8, name) catch return s.fail("out of memory", .{})) catch
        return s.fail("out of memory", .{});
    s.hidden_forges = hidden.items;
    s.hidden_forges_changed = true;
    s.info("{s}'s IDs {s} here", .{ name, if (show) "shown" else "hidden" });
}

/// Drops the hidden mirrors `.gitissuez` no longer has; saved by the
/// program (`takeHiddenForges`).
pub fn pruneHiddenForges(s: *State) void {
    var kept: std.ArrayList([]const u8) = .empty;
    const a = s.forge_arena.allocator();
    for (s.hidden_forges) |h| {
        for (s.forges) |m| if (std.mem.eql(u8, m.name, h)) {
            kept.append(a, h) catch return s.fail("out of memory", .{});
            break;
        };
    }
    if (kept.items.len == s.hidden_forges.len) return;
    s.hidden_forges = kept.items;
    s.hidden_forges_changed = true;
}

/// The hidden mirrors, once after `showForge` or `pruneHiddenForges`
/// changed them.
pub fn takeHiddenForges(s: *State) ?[]const []const u8 {
    if (!s.hidden_forges_changed) return null;
    s.hidden_forges_changed = false;
    return s.hidden_forges;
}

/// Issue `i`'s IDs on the mirrors shown here (`gh#40`), in `.gitissuez`'s
/// order.
pub fn forgeIds(
    s: *const State,
    a: Allocator,
    i: u32,
) Allocator.Error![]const issuez.forge_ids.ForgeId {
    if (s.forges.len == 0) return &.{};
    var shown: std.ArrayList(issuez.repo_config.Mirror) = .empty;
    for (s.forges) |m| if (!s.forgeHidden(m.name)) try shown.append(a, m);
    return issuez.forge_ids.of(a, shown.items, s.snap.issues[i].provider_ids);
}

/// `gh#40 cb#12`, or "" without any.
pub fn forgeIdText(s: *const State, a: Allocator, i: u32) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try s.forgeIds(a, i), 0..) |f, k| {
        if (k > 0) try out.append(a, ' ');
        try out.print(a, "{f}", .{f});
    }
    return out.items;
}

/// The theme chosen since the last call, once.
pub fn takeTheme(s: *State) ?user_state.Theme {
    if (!s.theme_chosen) return null;
    s.theme_chosen = false;
    return s.theme;
}

/// What `copyText` put there, once: for the terminal.
pub fn takeClipboard(s: *State) ?[]const u8 {
    if (!s.clipboard_ready) return null;
    s.clipboard_ready = false;
    return s.clipboard.items;
}

pub fn clearStatus(s: *State) void {
    s.status_len = 0;
}

// Modals.

/// Keeps the modal arena: `m` was built in it. Openers that replace a
/// dialog call `closeModal` before building the new one.
pub fn openModal(s: *State, m: Modal) void {
    if (s.modal) |*old| old.deinit(s.gpa);
    s.modal = m;
    s.discard_armed = false;
    s.modal_tip = if (m.issue()) |id| .{ .id = id, .tip = s.tipOf(id.slice()) } else null;
}

pub fn closeModal(s: *State) void {
    if (s.modal) |*m| m.deinit(s.gpa);
    s.modal = null;
    s.modal_tip = null;
    _ = s.modal_arena.reset(.retain_capacity);
    s.discard_armed = false;
}

/// The issue's tip in the snapshot shown; null when it isn't there.
pub fn tipOf(s: *const State, id: []const u8) ?issuez.engine.Oid {
    const i = s.snap.find(id) orelse return null;
    return s.snap.issues[i].tip;
}

/// What a write to `id` expects: the tip the open modal showed, else the
/// one shown now.
pub fn expectedTip(s: *const State, id: []const u8) ?issuez.engine.Oid {
    if (s.modal_tip) |t| if (t.id.eql(id)) return t.tip;
    return s.tipOf(id);
}

/// Whether the issue the open modal edits changed since it opened.
pub fn modalStale(s: *const State) bool {
    const t = s.modal_tip orelse return false;
    const now = s.tipOf(t.id.slice());
    if (t.tip == null or now == null) return t.tip != null or now != null;
    return !t.tip.?.eql(now.?);
}

/// After the user was told the issue changed: the next save is meant to
/// replace what is there now.
pub fn rebaseModal(s: *State) void {
    if (s.modal == null) return;
    if (s.modal_tip) |*t| t.tip = s.tipOf(t.id.slice());
    modal_mod.rebase(s);
}

pub fn modalArena(s: *State) Allocator {
    return s.modal_arena.allocator();
}

// Navigation.

/// When full, the oldest after the first goes: back still ends where
/// you came from, on your own view's base when one is shown.
fn push(s: *State, v: ui.View) void {
    if (s.nav_len == max_nav) {
        std.mem.copyForwards(ui.View, s.nav[1 .. max_nav - 1], s.nav[2..max_nav]);
        s.nav_len -= 1;
    }
    s.nav[s.nav_len] = v;
    s.nav_len += 1;
}

fn pop(s: *State) ?ui.View {
    if (s.nav_len == 0) return null;
    s.nav_len -= 1;
    return s.nav[s.nav_len];
}

pub fn openIssue(s: *State, id: []const u8) void {
    if (!timeline_view.edit.mayLeave(s, .{ .issue = .of(id) })) return;
    if (s.view != .detail) {
        s.push(s.view);
        s.detail.clear();
    }
    s.detail.push(id);
    s.view = .detail;
    s.search_focused = false;
}

/// What a patch changes, at a comment of it.
pub fn openDiff(s: *State, id: []const u8, comment: ?issuez.engine.Oid) void {
    if (s.view != .diff) s.push(s.view);
    s.diff.open(id, comment);
    s.view = .diff;
    s.search_focused = false;
}

/// One milestone's view, or the issues in none.
pub fn openMilestone(s: *State, scope: filter.MilestoneScope) void {
    if (!timeline_view.edit.mayLeave(s, .{ .milestone = scope })) return;
    if (s.view != .milestone) s.push(s.view);
    milestone_view.open(s, scope);
    s.view = .milestone;
    s.search_focused = false;
}

/// The timeline, at a milestone's group.
pub fn openTimeline(s: *State, scope: filter.MilestoneScope) void {
    s.switchView(.timeline);
    timeline_view.showGroup(s, scope);
}

/// A milestones view row: a milestone, or none past the catalog.
pub fn openMilestoneRow(s: *State, n: u32) void {
    if (n >= s.snap.milestones.len) return s.openMilestone(.none);
    s.openMilestone(.{ .id = .of(s.snap.milestones[n].id) });
}

pub fn back(s: *State) void {
    switch (s.view) {
        .detail => if (s.detail.pop()) return,
        .milestone => milestone_view.leave(s),
        .diff => {},
        else => return,
    }
    s.view = s.pop() orelse fallback: {
        const tab: ui.View = if (s.view == .milestone) .milestones else .list;
        // Your own view is only shown on its base.
        if (s.custom) |c| if (custom_view.tabOf(s.views[c].?.base) != tab) custom_view.leave(s);
        break :fallback tab;
    };
    s.search_focused = false;
}

/// Quits, asking once while a sync runs: quitting stops it. Not for an
/// automatic one: it sends nothing, and the next start fetches again.
pub fn quitUnlessSyncing(s: *State) Action {
    const kind = s.sync.running orelse return .quit;
    if (s.quit_armed or (s.sync.auto and s.sync.queued == null)) return .quit;
    s.quit_armed = true;
    return s.failed(
        "a {s} with {s} is running: q again quits and stops it",
        .{ kind.label(), s.sync.runningRemote() },
    );
}

/// What the timeline's draft would change, now: a frame may not have
/// counted it, as on a terminal too small.
fn timelineChanges(s: *State) usize {
    const t = &s.timeline;
    if (!t.editing) return 0;
    const plan = t.draft.plan(s.input_arena.allocator(), s.snap) catch return t.draft.len;
    return plan.count();
}

/// To a tab, unless the timeline's draft holds the user back.
pub fn goTo(s: *State, v: ui.View) void {
    // From a view of the user's to its default one, too.
    if (v == s.view and s.custom == null) return;
    if (!timeline_view.edit.mayLeave(s, .{ .view = v })) return;
    s.switchView(v);
}

/// To a tab: what was open behind it is forgotten.
pub fn switchView(s: *State, v: ui.View) void {
    assert(v != .detail and v != .milestone and v != .diff);
    milestone_view.leave(s);
    custom_view.leave(s);
    s.view = v;
    s.nav_len = 0;
    s.search_focused = false;
}

/// The issue the current view points at, if any.
pub fn current(s: *const State) ?u32 {
    return switch (s.view) {
        .list => s.list.selectedIssue(),
        .board => s.board.selectedIssue(),
        .milestones => null,
        .patches => s.patches.selectedIssue(),
        .timeline => s.timeline.selectedIssue(),
        .milestone => s.milestone.panes[s.milestone.pane].selectedIssue(),
        .detail => s.detail.issue(s.snap),
        .diff => s.snap.find(s.diff.id.slice()),
    };
}

/// The issue query of the view: the board, the milestone view and the
/// timeline have their own.
pub fn issueQuery(s: *State) *filter.Query {
    return switch (s.view) {
        .board => &s.bd_query,
        .milestone => &s.mv_query,
        .timeline => &s.tl_query,
        .patches => &s.pt_query,
        else => &s.query,
    };
}

/// What the view's filter looks at: the patches view at nothing else.
pub fn source(s: *const State) filter.Source {
    var src = s.snap.source();
    src.patches = s.view == .patches;
    return src;
}

/// The filter text box of the view.
pub fn searchBox(s: *State) *TextArea {
    return switch (s.view) {
        .board => &s.bd_search,
        .milestones => &s.ms_search,
        .milestone => &s.mv_search,
        .timeline => &s.tl_search,
        .patches => &s.pt_search,
        else => &s.search,
    };
}

pub fn currentMilestoneQuery(s: *const State) milestone_filter.Query {
    var q = s.ms_query;
    q.text = s.ms_search.text();
    return q;
}

/// Formatted into the input arena: for one input's dialogs.
pub fn fmtInput(s: *State, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(s.input_arena.allocator(), format, args) catch "…";
}

/// After a create: show the new issue where the user is.
pub fn select(s: *State, id: Id) void {
    s.list.selected_id = id;
    s.list.follow = true;
    s.board.selected_id = id;
    s.board.follow = true;
    s.patches.selected_id = id;
    s.patches.follow = true;
    const pane = &s.milestone.panes[s.milestone.pane];
    pane.selected_id = id;
    pane.follow = true;
}

/// The create form, with a parent for a sub-issue.
pub fn newIssue(s: *State, parent: ?u32) void {
    const m = modal_mod.Form.init(s, parent) catch return s.fail("out of memory", .{});
    s.openModal(.{ .form = m });
}

/// The view's issue query with the filter text as typed, and where days start.
pub fn currentQuery(s: *const State) filter.Query {
    var q = switch (s.view) {
        .milestone => s.mv_query,
        .timeline => s.tl_query,
        .board => s.bd_query,
        .patches => s.pt_query,
        else => s.query,
    };
    q.text = switch (s.view) {
        .milestone => s.mv_search.text(),
        .timeline => s.tl_search.text(),
        .board => s.bd_search.text(),
        .patches => s.pt_search.text(),
        else => s.search.text(),
    };
    q.utc_offset_s = s.utc_offset_s;
    return q;
}

/// After the filter or scope changed: the selection stays on its issue
/// when that is still shown, else goes to the top, and is scrolled to.
pub fn filterChanged(s: *State) void {
    s.list.selected = 0;
    s.list.follow = true;
    s.patches.selected = 0;
    s.patches.follow = true;
    s.board.follow = true;
    s.milestones.selected = 0;
    s.milestones.follow = true;
    s.timeline.follow = true;
    for (&s.milestone.panes) |*p| {
        p.selected = 0;
        p.follow = true;
    }
}

// Drawing.

pub fn draw(s: *State, win: ui.Window, now_s: i64) Allocator.Error!void {
    _ = s.frame_arena.reset(.retain_capacity);
    s.hits.reset();
    // It was in the frame arena.
    s.completion = .{};
    const f: ui.Frame = .{
        .gpa = s.gpa,
        .arena = s.frame_arena.allocator(),
        .hits = &s.hits,
        .now = now_s,
        .images = s.images,
    };
    s.today = .fromUnixLocal(now_s, s.utc_offset_s);
    s.now_s = now_s;
    win.clear();
    win.hideCursor();
    s.too_small = win.width < 20 or win.height < 6;
    if (s.too_small) {
        // Nothing shown: the rows and columns were in the frame arena.
        s.list.rows = &.{};
        s.patches.rows = &.{};
        s.board.columns = &.{};
        s.milestones.rows = &.{};
        s.timeline.rows = &.{};
        for (&s.milestone.panes) |*p| p.rows = &.{};
        _ = ui.text(win, 0, 0, "Terminal too small", .{ .fg = ui.palette.err });
        return;
    }
    // The view first: the top bar shows what it found, like the
    // timeline's pending changes.
    try s.drawView(f, win.child(.{ .y_off = 1, .height = win.height - 2 }));
    s.sayFilterProblem();
    try s.drawTopBar(f, win.child(.{ .height = 1 }));
    try s.drawStatusBar(f, win.child(.{ .y_off = @intCast(win.height - 1), .height = 1 }));
    try filter_completion.update(s, f);
    try filter_completion.draw(s, f, win);
    if (s.modal) |*m| {
        s.hits.modal();
        try m.draw(s, f, win);
    }
}

/// A filter term that can match nothing, in the status line while nothing
/// else is there; a likely typo once, when the filter is done.
fn sayFilterProblem(s: *State) void {
    // Not while typing: `label:b` is on its way to `label:bug`.
    const done = s.filter_hint_due and !s.search_focused;
    s.filter_hint_due = s.search_focused;
    if (s.status_len > 0 or s.modal != null) return;
    var buf: [filter.problem_max]u8 = undefined;
    const why = switch (s.view) {
        .list, .board, .timeline, .patches, .milestone => filter.problem(
            &buf,
            s.currentQuery().text,
        ),
        .milestones => milestone_filter.problem(&buf, s.currentMilestoneQuery().text),
        .detail, .diff => null,
    };
    if (why) |msg| return s.fail("filter: {s}", .{msg});
    if (!done) return;
    const hint = switch (s.view) {
        .list, .board, .timeline, .patches, .milestone => filter.hint(
            &buf,
            s.source(),
            s.currentQuery().text,
        ),
        .milestones => milestone_filter.hint(
            &buf,
            s.snap.milestones,
            s.currentMilestoneQuery().text,
        ),
        .detail, .diff => null,
    };
    if (hint) |msg| s.info("filter: {s}", .{msg});
}

/// The body of the current view.
pub fn drawView(s: *State, f: ui.Frame, body: ui.Window) Allocator.Error!void {
    switch (s.view) {
        .list => try list_view.draw(s, f, body),
        .board => try board_view.draw(s, f, body),
        .milestones => try milestones_view.draw(s, f, body),
        .timeline => try timeline_view.draw(s, f, body),
        .patches => try patches_view.draw(s, f, body),
        .milestone => try milestone_view.draw(s, f, body),
        .detail => try detail_view.draw(s, f, body),
        .diff => try diff_view.draw(s, f, body),
    }
}

fn drawTopBar(s: *State, f: ui.Frame, bar: ui.Window) Allocator.Error!void {
    if (s.view == .timeline and s.timeline.editing) return s.drawEditBanner(f, bar);
    const bg: ui.Style = .{ .bg = ui.palette.bar_bg };
    bar.fill(.{ .style = bg });
    var l: ui.Line = .{ .f = f, .win = bar, .x = 1 };
    l.text("◆ issues", .{ .fg = ui.palette.accent, .bg = ui.palette.bar_bg, .bold = true });
    l.x += 2;
    const tabs = [_]struct {
        ui.View,
        []const u8,
    }{
        .{ .list, "List" },
        .{ .board, "Board" },
        .{ .milestones, "Milestones" },
        .{ .timeline, "Timeline" },
    };
    for (tabs, 1..) |t, n| {
        const here = s.view == t[0] or (t[0] == .milestones and s.view == .milestone);
        // Not under the user's view in its place.
        const active = here and s.custom == null;
        try l.button(f.fmt("{d} {s}", .{ n, t[1] }), .{ .tab = t[0] }, ui.buttonStyle(active));
        l.x += 1;
    }
    // With how many wait for your review.
    const waiting = patches_view.awaiting(s.snap);
    const patches = if (waiting > 0) f.fmt("p Patches ({d})", .{waiting}) else "p Patches";
    try l.button(patches, .{ .tab = .patches }, ui.buttonStyle(s.view == .patches));
    l.x += 1;
    const badge = s.syncBadge(f);
    // Right side buttons.
    const buttons = [_]struct { []const u8, ui.Command }{
        .{
            switch (s.view) {
                .milestones => "+ Milestone",
                .patches => "+ Patch",
                else => "+ New",
            },
            if (s.view == .milestones) .new_milestone else .new_issue,
        },
        .{ "⟳", .reload },
        .{ "?", .help },
        .{ "✕", .quit },
    };
    var right: u16 = 0;
    for (buttons) |b| right += bar.gwidth(b[0]) + 3;
    right += bar.gwidth(badge.text) + 3;
    // What comes after the user's views, which give way to it and to the
    // right side.
    const back_label: ?[]const u8 = switch (s.view) {
        .milestone => f.fmt("◆ {s}", .{milestone_view.scopeName(s.snap, s.milestone.scope)}),
        .detail => if (s.detail.issue(s.snap)) |i|
            f.fmt("#{s}", .{issuez.format.uuid.shortId(s.snap.issues[i].id)})
        else
            null,
        .diff => f.fmt("± #{s}", .{issuez.format.uuid.shortId(s.diff.id.slice())}),
        else => null,
    };
    // As much as the right side asks for below, or it would go for a view.
    const keep = right + 3 + if (back_label) |t| bar.gwidth(t) + 2 else 0;
    const fits = struct {
        fn check(line: *const ui.Line, w: u16, kept: u16) bool {
            return @as(u32, line.x) + w + kept <= line.win.width;
        }
    }.check;
    views: {
        for (s.views, 0..) |maybe, n| if (maybe) |v| {
            const slot: u8 = @intCast(n);
            const shown = custom_view.shown(s, slot);
            // ⌂: the repository's, from `.gitissuez`.
            const label = if (v.shared)
                f.fmt("{c} {s} ⌂", .{ custom_view.keys[slot], v.name })
            else
                f.fmt("{c} {s}", .{ custom_view.keys[slot], v.name });
            const w = bar.gwidth(label) + 3 + if (shown) bar.gwidth("×") + 2 else 0;
            if (!fits(&l, w, keep)) {
                l.text("…", .{ .fg = ui.palette.muted, .bg = ui.palette.bar_bg });
                l.x += 1;
                break :views;
            }
            try l.button(label, .{ .custom_view = slot }, ui.buttonStyle(shown));
            // The one shown deletes on its own tab.
            if (shown) try l.button("×", .{ .command = .delete_view }, ui.buttonStyle(true));
            l.x += 1;
        };
        // Where `V` saves one.
        if (custom_view.baseOf(s.view) != null and fits(&l, bar.gwidth("+ View") + 3, keep)) {
            try l.button("+ View", .{ .command = .save_view }, ui.buttonStyle(false));
            l.x += 1;
            // Templates: a menu of them, in a column.
            if (fits(&l, bar.gwidth("☰") + 3, keep)) {
                try l.button("☰", .{ .command = .templates }, ui.buttonStyle(false));
                l.x += 1;
            }
        }
    }
    if (back_label) |t| try l.button(t, .{ .command = .back }, ui.buttonStyle(true));
    if (bar.width > right + l.x + 2) {
        var x = bar.width - right;
        x += try ui.button(f, bar, x, 0, badge.text, .{ .command = .sync_panel }, badge.style);
        x += 1;
        for (buttons) |b| {
            const st = if (b[1] == .new_issue or b[1] == .new_milestone) ui.buttonStyle(
                true,
            ) else ui.buttonStyle(false);
            x += try ui.button(f, bar, x, 0, b[0], .{ .command = b[1] }, st);
            x += 1;
        }
    } else {
        // The buttons have keys; only the badge says where syncing stands.
        const alone = bar.gwidth(badge.text) + 3;
        if (bar.width > alone + l.x) _ = try ui.button(
            f,
            bar,
            bar.width - alone,
            0,
            badge.text,
            .{ .command = .sync_panel },
            badge.style,
        );
    }
}

/// `⇅ origin ↑3 !1 ✕2`: what isn't pushed, is quarantined or in
/// conflict; the phase while syncing; red after a failure, or when the
/// remote couldn't be read.
fn syncBadge(s: *State, f: ui.Frame) struct { text: []const u8, style: ui.Style } {
    const r = &s.snap.remote;
    const trouble: ui.Style = .{ .fg = .{ .index = 231 }, .bg = ui.palette.err, .bold = true };
    if (s.sync.running) |_| {
        const what = if (s.sync.phase) |p| @tagName(p) else "starting";
        return .{
            .text = f.fmt("⇅ {s} {s}…", .{ s.sync.runningRemote(), what }),
            .style = .{ .fg = ui.palette.accent, .bg = ui.palette.bar_bg, .bold = true },
        };
    }
    const name = r.name orelse {
        if (r.problem.len > 0) return .{ .text = "⇅ remote ⚠", .style = trouble };
        return .{
            .text = "⇅ no remote",
            .style = .{ .fg = ui.palette.faint, .bg = ui.palette.bar_bg },
        };
    };
    var conflicts: usize = 0;
    for (s.snap.issues) |issue| {
        if (!issue.deleted and issue.conflicts.len > 0) conflicts += 1;
    }
    const up = r.unpushed.count();
    const q = r.quarantined.count();
    if (s.sync.failed or r.problem.len > 0) return .{
        .text = f.fmt("⇅ {s} ⚠", .{name}),
        .style = trouble,
    };
    if (up == 0 and q == 0 and conflicts == 0) return .{
        .text = f.fmt("⇅ {s} ✓", .{name}),
        .style = .{ .fg = ui.palette.ok, .bg = ui.palette.bar_bg },
    };
    var buf: std.ArrayList(u8) = .empty;
    buf.print(f.arena, "⇅ {s}", .{name}) catch {};
    if (up > 0) buf.print(f.arena, " ↑{d}", .{up}) catch {};
    if (q > 0) buf.print(f.arena, " !{d}", .{q}) catch {};
    if (conflicts > 0) buf.print(f.arena, " ✕{d}", .{conflicts}) catch {};
    const attention = q > 0 or conflicts > 0;
    return .{
        .text = buf.items,
        .style = .{
            .fg = if (attention) ui.palette.medium else ui.palette.button_fg,
            .bg = ui.palette.button_bg,
            .bold = attention,
        },
    };
}

/// Edit mode can't be missed: the bar turns amber and says what is
/// pending, with the ways out.
fn drawEditBanner(s: *State, f: ui.Frame, bar: ui.Window) Allocator.Error!void {
    const t = &s.timeline;
    // The same amber in either theme.
    const banner_bg: vaxis.Color = .{ .index = 220 };
    const st: ui.Style = .{ .fg = .{ .index = 16 }, .bg = banner_bg, .bold = true };
    bar.fill(.{ .style = st });
    var l: ui.Line = .{ .f = f, .win = bar, .x = 1 };
    l.text("✎ EDIT MODE", st);
    l.x += 2;
    const n = t.changes();
    const what = if (n == 0) "no changes yet" else f.fmt(
        "{d} {s} not applied",
        .{ n, if (n == 1) "change" else "changes" },
    );
    l.text(what, .{ .fg = .{ .index = 16 }, .bg = banner_bg });
    if (t.plan) |p| if (p.stale.len > 0) {
        l.x += 2;
        l.text(
            f.fmt("! {d} changed elsewhere", .{p.stale.len}),
            .{ .fg = .{ .index = 160 }, .bg = banner_bg, .bold = true },
        );
    };
    if (t.linking) |id| {
        l.x += 2;
        l.text(
            f.fmt("linking #{s}: pick its blocker", .{issuez.format.uuid.shortId(id.slice())}),
            .{ .fg = .{ .index = 16 }, .bg = banner_bg, .italic = true },
        );
    }
    const buttons = [_]struct { []const u8, ui.TimelineCommand, bool }{
        .{ "Apply  ctrl+s", .apply, true },
        .{ "Discard  esc", .discard, false },
        .{ "↶ Undo  u", .undo, false },
        .{ "↷ Redo  U", .redo, false },
    };
    var w: u16 = 0;
    for (buttons) |b| w += bar.gwidth(b[0]) + 3;
    if (bar.width > l.x + w + 2) {
        var x = bar.width - w;
        for (buttons) |b| {
            const style: ui.Style = if (b[2]) .{
                .fg = .{ .index = 231 },
                .bg = .{ .index = 28 },
                .bold = true,
            } else .{ .fg = .{ .index = 16 }, .bg = .{ .index = 179 } };
            x += try ui.button(f, bar, x, 0, b[0], .{ .tl_command = b[1] }, style);
            x += 1;
        }
    }
}

fn drawStatusBar(s: *State, f: ui.Frame, bar: ui.Window) Allocator.Error!void {
    bar.fill(.{ .style = .{ .bg = ui.palette.bar_bg } });
    if (s.status_len > 0) {
        const fg = if (s.status_kind == .err) ui.palette.err else ui.palette.ok;
        const used = ui.text(
            bar,
            1,
            0,
            s.status(),
            .{ .fg = fg, .bg = ui.palette.bar_bg, .bold = s.status_kind == .err },
        );
        // A click copies it: errors name commands to run.
        try f.hit(bar.child(.{ .x_off = 1, .width = used }), .{ .copy = .status });
        // Beside a message, never over it.
        return s.drawStarNotice(f, bar, 1 + used + 2);
    }
    const hint: []const u8 = if (s.modal) |m| m.hint() else switch (s.view) {
        .list => "↑↓ move  ⏎ open  n new  a sub-issue  x close/reopen  / filter  s sort  " ++
            "b then  t tree  J K order  f scope  ? help  q quit",
        .board => "←→ column  ↑↓ card  ⏎ open  < > move card  J K order  n new  x close/reopen  " ++
            "/ filter  s sort  b then  ? help",
        .milestones => "↑↓ move  ⏎ open  n new  e edit  r rename  d due  c complete  R retire  " ++
            "o reopen  / filter  s sort  f scope  w progress  ? help",
        .timeline => if (s.timeline.editing)
            "←→ move  shift week  < > due  { } start  ( ) scroll  d s e type  ⏎ schedule  m " ++
                "milestone  b/B blocker  u U undo  ctrl+s apply  esc leave"
        else
            "↑↓ row  ←→ scroll  z Z zoom  . today  [ ] group  space fold  ⏎ open  D deps  v " ++
                "grouping  E edit  / filter",
        .patches => "↑↓ move  ⏎ open  n propose your branch  D diff  M merge  x close/reopen  " ++
            "/ filter  s sort  b then  f scope  " ++
            "? help  q quit",
        .milestone => if (s.milestone.split)
            "+ add existing  m move to…  space mark  > < move across  tab pane  p pick pane  [ " ++
                "] prev/next  n new  v single  esc back"
        else
            "↑↓ move  + add existing  m move to…  space mark  [ ] prev/next milestone  " ++
                "n new  N quick add  v split  ⏎ open  esc back",
        .detail => if (s.detail.select != null)
            "↑↓ j k extend  g G to the start / end  o other end  y ⏎ copy  esc cancel"
        else if (s.detail.isPatch(s.snap))
            "↑↓ select  ⏎ edit/open  D diff  R review  M merge  " ++
                "U update  B check out  c comment  T ready/draft  e description  " ++
                "x close/reopen  t title  r raw  v select text  esc back  ? help"
        else
            "↑↓ select  ⏎ edit/open  e description  c comment  a sub-issue  " ++
                "A add existing  x close/reopen  t title  r raw  v select text  esc back  ? help",
        .diff => "↑↓ move  ] [ file  n N change  m M thread  v select lines  c comment  " ++
            "r answer  x resolve  R review  s revision  ⏎ fold  esc back  ? help",
    };
    _ = ui.text(bar, 1, 0, hint, .{ .fg = ui.palette.muted, .bg = ui.palette.bar_bg });
    // Over the end of the hints, which are cut anyway on most terminals.
    try s.drawStarNotice(f, bar, 24);
}

/// `★ Like git issue? Star it on GitHub  !  Later  Never`, at the right of
/// the status bar, when there are `keep` columns left of it. Not over a
/// dialog's hints.
fn drawStarNotice(s: *State, f: ui.Frame, bar: ui.Window, keep: u16) Allocator.Error!void {
    if (s.modal != null) return;
    const shown = s.star.phase == .shown or s.star.phase == .starring;
    if (!shown) return;
    const lead = "★ Like git issue? ";
    const buttons = [_]struct { []const u8, ui.StarChoice }{
        .{
            if (s.star.phase == .starring)
                "Starring…"
            else if (s.star.gh) "Star it on GitHub  !" else "Star it on GitHub ↗  !",
            .star,
        },
        .{ "Later", .later },
        .{ "Never", .never },
    };
    var w: u16 = bar.gwidth(lead) + 2;
    for (buttons) |b| w += bar.gwidth(b[0]) + 3;
    if (bar.width < keep + w) return;
    const notice = bar.child(.{ .x_off = @intCast(bar.width - w), .width = w, .height = 1 });
    const bg = ui.palette.bar_bg;
    notice.fill(.{ .style = .{ .bg = bg } });
    var l: ui.Line = .{ .f = f, .win = notice, .x = 1 };
    l.text(lead, .{ .fg = ui.palette.medium, .bg = bg, .bold = true });
    for (buttons, 0..) |b, n| {
        try l.button(b[0], .{ .star = b[1] }, ui.buttonStyle(n == 0));
        l.x += 1;
    }
}

// Input.

pub fn handle(s: *State, input: Input, now_ms: i64) Allocator.Error!Action {
    _ = s.input_arena.reset(.retain_capacity);
    switch (input) {
        .paste_start => {
            s.pasting = true;
            return .none;
        },
        .paste_end => {
            s.pasting = false;
            return .none;
        },
        .key => |k| {
            s.clearStatus();
            const had_confirm = s.modal != null and s.modal.? == .confirm;
            const action = try s.handleKey(k);
            modal_mod.noteOpener(s, had_confirm, k);
            return action;
        },
        .mouse => |m| return s.handleMouse(m, now_ms),
    }
}

fn handleKey(s: *State, k: vaxis.Key) Allocator.Error!Action {
    if (k.matches('c', .{ .ctrl = true })) {
        // One warning for all that would be lost.
        const text = if (s.modal) |*m| m.unsaved() else false;
        const changes = s.timelineChanges();
        if ((text or changes > 0) and !s.discard_armed) {
            s.discard_armed = true;
            if (text and changes > 0) {
                s.fail(
                    "unsaved text and {d} timeline changes not applied: " ++
                        "ctrl+c again quits without them",
                    .{changes},
                );
            } else if (text) {
                s.fail("unsaved text: ctrl+c again quits without it, ctrl+s saves", .{});
            } else {
                s.fail(
                    "{d} timeline changes aren't applied: " ++
                        "ctrl+c again quits without them, ctrl+s applies",
                    .{changes},
                );
            }
            return .none;
        }
        return s.quitUnlessSyncing();
    }
    if (s.too_small) {
        if (!k.matches('q', .{})) return .none;
        // No room to ask: what would be lost holds it back.
        if (s.timelineChanges() > 0 or (if (s.modal) |*m| m.unsaved() else false)) {
            return s.failed("unsaved changes: make the terminal larger to keep or drop them", .{});
        }
        return s.quitUnlessSyncing();
    }
    if (s.modal != null) return modal_mod.key(s, k);
    if (s.search_focused) return s.searchKey(k);
    // Pasted text isn't commands.
    if (s.pasting) return .none;

    // Shared keys.
    // Keys other than ctrl+c disarm it.
    s.discard_armed = false;
    const armed = s.quit_armed;
    s.quit_armed = false;
    // Edit mode's keys first: `s` is a start date there, not the sort,
    // and nothing is written before it is applied.
    if (s.view == .timeline and s.timeline.editing) {
        if (try timeline_view.edit.key(s, k)) |act| return act;
    }
    // Selecting text: y copies it, not sync.
    if (s.view == .detail and s.detail.select != null) return detail_view.selectKey(s, k);
    if (k.matches('q', .{})) {
        if (s.view == .detail or s.view == .milestone or s.view == .diff) {
            s.back();
            return .none;
        }
        if (!timeline_view.edit.mayLeave(s, .quit)) return .none;
        s.quit_armed = armed;
        return s.quitUnlessSyncing();
    }
    if (k.matches('!', .{}) and s.star.phase == .shown) {
        modal_mod.openStar(s);
        return .none;
    }
    if (k.matches('y', .{})) return .{ .sync = .sync };
    if (k.matches('Y', .{})) return .open_sync_panel;
    if (k.matches('F', .{})) return .{ .mirror_setup = .open };
    if (k.matches('I', .{})) return .import_open;
    if (k.matches('C', .{}) and !(s.view == .timeline and s.timeline.editing)) {
        const i = s.current() orelse return s.noted("no issue selected to copy from", .{});
        copy_mod.openMenu(s, i);
        return .none;
    }
    // In an issue, P is its parent.
    const colors = s.view != .detail and s.view != .diff and
        !(s.view == .timeline and s.timeline.editing);
    if (k.matches('P', .{}) and colors) {
        modal_mod.openTheme(s);
        return .none;
    }
    if (k.matches('?', .{}) or k.matches(K.f1, .{})) {
        s.openModal(.{ .help = .{} });
        return .none;
    }
    if (k.matches('r', .{ .ctrl = true }) or k.matches(K.f5, .{})) return .reload;
    const tabs = [_]struct {
        u21,
        ui.View,
    }{ .{ '1', .list }, .{ '2', .board }, .{ '3', .milestones }, .{ '4', .timeline } };
    for (tabs) |t| if (k.matches(t[0], .{})) {
        s.goTo(t[1]);
        return .none;
    };
    // In an issue p is its priority, in a milestone the other pane.
    if (k.matches('p', .{}) and s.view != .detail and s.view != .diff and s.view != .milestone) {
        s.goTo(.patches);
        return .none;
    }
    for (custom_view.keys, 0..) |c, n| if (k.matches(c, .{})) {
        const slot: u8 = @intCast(n);
        if (s.views[slot] == null) return s.failed(
            "no view on {c}: V saves the filter and sort shown as one",
            .{c},
        );
        custom_view.open(s, slot);
        return .none;
    };
    if (s.view != .detail and s.view != .diff) {
        if (k.matches('/', .{})) {
            s.search_focused = true;
            filter_completion.reset(s);
            return .none;
        }
        if (k.matches(K.escape, .{}) and s.searchBox().text().len > 0) {
            s.searchBox().clear();
            s.filterChanged();
            return .none;
        }
        if (k.matches(K.tab, .{}) and s.view != .milestone) {
            s.goTo(switch (s.view) {
                .list => .board,
                .board => .milestones,
                .milestones => .timeline,
                .timeline => .patches,
                else => .list,
            });
            return .none;
        }
    }
    // The issue tables' keys; not the timeline's edit mode: they sort,
    // filter and create.
    const timeline = s.view == .timeline and !s.timeline.editing;
    const patches = s.view == .patches;
    if (s.view == .list or s.view == .board or s.view == .milestone or patches or timeline) {
        const q = s.issueQuery();
        if (k.matches('n', .{})) {
            if (patches) return .propose_patch;
            s.newIssue(null);
            return .none;
        }
        if (k.matches('s', .{})) {
            modal_mod.openSort(s);
            return .none;
        }
        if (k.matches('S', .{})) {
            q.reverse = !q.reverse;
            return .none;
        }
        if (k.matches('b', .{})) {
            modal_mod.openThenSort(s);
            return .none;
        }
        if (k.matches('B', .{})) {
            if (q.then == null) return s.noted("no then: b picks the key within the sort's", .{});
            q.then_reverse = !q.then_reverse;
            return .none;
        }
        // In the patches tab it is merge, as in a patch.
        if (!patches and k.matches('M', .{})) {
            modal_mod.openMilestones(s);
            return .none;
        }
        if (k.matches('f', .{})) {
            q.scope = switch (q.scope) {
                .open => .done,
                .done => .all,
                .all => .open,
            };
            s.filterChanged();
            return .none;
        }
    }
    if (custom_view.baseOf(s.view) != null and !(s.view == .timeline and s.timeline.editing)) {
        if (k.matches('V', .{})) {
            modal_mod.openSaveView(s);
            return .none;
        }
        if (k.matches('t', .{ .ctrl = true })) return .templates_menu;
        if (k.matches('X', .{})) {
            const slot = s.custom orelse
                return s.failed("X deletes a view of yours, on 5 to 0: this is a default one", .{});
            modal_mod.confirmDeleteView(s, slot);
            return .none;
        }
    }
    return switch (s.view) {
        .list => list_view.key(s, k),
        .board => board_view.key(s, k),
        .milestones => milestones_view.key(s, k),
        .timeline => timeline_view.key(s, k),
        .patches => patches_view.key(s, k),
        .milestone => milestone_view.key(s, k),
        .detail => detail_view.key(s, k),
        .diff => diff_view.key(s, k),
    };
}

fn searchKey(s: *State, k: vaxis.Key) Allocator.Error!Action {
    const box = s.searchBox();
    if (s.pasting) {
        try box.pasteKey(s.gpa, k);
        filter_completion.reset(s);
        s.filterChanged();
        return .none;
    }
    if (try filter_completion.key(s, k)) return .none;
    if (k.matches(K.escape, .{})) {
        if (box.text().len > 0) {
            box.clear();
            s.filterChanged();
        } else s.search_focused = false;
        return .none;
    }
    if (k.matches(K.enter, .{}) or k.matches(K.down, .{}) or k.matches(K.tab, .{})) {
        s.search_focused = false;
        return .none;
    }
    _ = try box.key(s.gpa, s.input_arena.allocator(), k);
    filter_completion.reset(s);
    s.filterChanged();
    return .none;
}

fn handleMouse(s: *State, m: vaxis.Mouse, now_ms: i64) Allocator.Error!Action {
    const found = s.hits.find(m.col, m.row);
    switch (m.button) {
        .wheel_up, .wheel_down, .wheel_left, .wheel_right => {
            const delta: i32 = if (m.button == .wheel_up) -3 else 3;
            if (s.modal) |*md| return md.wheel(s, found, delta);
            if (s.view == .timeline) {
                timeline_view.wheel(s, m, delta);
                return .none;
            }
            if (m.button == .wheel_left or m.button == .wheel_right) return .none;
            switch (s.view) {
                .list => s.list.scrollBy(delta),
                .patches => s.patches.scrollBy(delta),
                .board => board_view.wheel(s, found, delta),
                .milestones => s.milestones.scrollBy(delta),
                .timeline => {},
                .milestone => milestone_view.wheel(s, found, delta),
                .detail => s.detail.scrollBy(delta),
                .diff => s.diff.scrollBy(delta),
            }
            return .none;
        },
        .left => {},
        .right => if (m.type == .press) return s.contextMenu(m, found) else return .none,
        else => return .none,
    }

    switch (m.type) {
        .press => {},
        .drag, .motion => {
            const dragging = s.timeline.bar_drag != null or s.timeline.row_drag != null;
            if (s.view == .timeline and dragging) {
                timeline_view.edit.dragTo(s, found);
                return .none;
            }
            if (s.view == .diff and m.type == .drag) diff_view.dragTo(s, found);
            if (s.drag) |*d| {
                d.moved = true;
                d.over = if (found) |h| switch (h.target) {
                    .column => |c| c,
                    .card => |c| c.column,
                    .mrow => |c| c.column,
                    .mpane => |p| p,
                    else => null,
                } else null;
                d.slot = switch (s.view) {
                    .board => board_view.slotAt(s, found),
                    .list => list_view.slotAt(found),
                    else => null,
                };
            }
            return .none;
        },
        .release => {
            if (s.timeline.bar_drag != null or s.timeline.row_drag != null) {
                timeline_view.edit.release(s);
                return .none;
            }
            const d = s.drag orelse return .none;
            s.drag = null;
            if (!d.moved) return .none;
            if (s.view == .milestone) return milestone_view.drop(s, d);
            if (s.view == .list) return list_view.drop(s, d);
            return board_view.drop(s, d);
        },
    }

    // A press starts afresh: a drag whose release never came is over.
    s.drag = null;
    // Not when it is the message clicked, to copy it.
    const on_status = if (found) |h| h.target.eql(.{ .copy = .status }) else false;
    if (!on_status) s.clearStatus();
    const h = found orelse return .none;
    const double = if (s.last_click) |c|
        c.target.eql(h.target) and now_ms - c.ms <= double_click_ms
    else
        false;
    s.last_click = if (double) null else .{ .target = h.target, .ms = now_ms };

    if (s.modal) |*md| return md.click(s, h);
    const filtering = h.target == .search or h.target == .completion;
    if (s.search_focused and !filtering) s.search_focused = false;

    const q = s.issueQuery();
    switch (h.target) {
        .tab => |v| s.goTo(v),
        .custom_view => |slot| custom_view.open(s, slot),
        .command => |c| return s.command(c),
        .scope => |sc| {
            q.scope = sc;
            s.filterChanged();
        },
        .tree => q.tree = !q.tree,
        .sort => |key| if (m.mods.shift) modal_mod.toggleThen(q, key) else {
            if (q.key == key) q.reverse = !q.reverse else {
                q.key = key;
                q.reverse = false;
            }
        },
        .sort_reverse => if (s.view == .milestones) {
            s.ms_query.reverse = !s.ms_query.reverse;
            s.milestones.follow = true;
        } else {
            q.reverse = !q.reverse;
        },
        .then_reverse => q.then_reverse = !q.then_reverse,
        .search => {
            s.search_focused = true;
            s.searchBox().clickLine(h.x);
            filter_completion.reset(s);
        },
        // A double click's second is on the next frame's items: once.
        .completion => |n| if (!double) try filter_completion.insert(s, n),
        .row => |r| return list_view.click(s, r, double),
        .card => |c| return board_view.click(s, c, double),
        .column => |c| board_view.clickColumn(s, c),
        .item => |i| return detail_view.click(s, i),
        .ms_row => |r| return milestones_view.click(s, r, double),
        .ms_scope => |sc| {
            s.ms_query.scope = sc;
            s.filterChanged();
        },
        .ms_sort => |key| {
            const mq = &s.ms_query;
            if (mq.key == key) mq.reverse = !mq.reverse else {
                mq.key = key;
                mq.reverse = false;
            }
            s.milestones.follow = true;
        },
        .mrow => |r| return milestone_view.click(s, r, double),
        .mpane => |p| milestone_view.clickPane(s, p),
        .tl_row => |r| return timeline_view.click(s, r, h.x, double),
        .tl_header => timeline_view.clickHeader(s, h.x),
        .tl_zoom => |z| timeline_view.setZoom(s, z),
        .tl_command => |c| timeline_view.command(s, c),
        .diff_row => |r| return diff_view.click(s, r, double),
        .diff_file => |x| diff_view.clickFile(s, x),
        .diff_command => |c| return diff_view.command(s, c),
        .star => |c| return .{ .star = c },
        .copy => |c| copy_mod.clicked(s, c),
        .modal, .backdrop => {},
    }
    return .none;
}

/// A right click: what can be copied there, as a menu at the mouse. On
/// an issue's row or card it selects that issue first, as a click does.
fn contextMenu(s: *State, m: vaxis.Mouse, found: ?ui.Hits.Found) Allocator.Error!Action {
    if (s.modal) |*md| {
        // Another right click moves a right click's menu; others stay.
        const context = md.* == .menu and md.menu.purpose == .context;
        if (!context) return .none;
        s.closeModal();
    }
    // Not when it is the message it offers.
    const on_status = if (found) |h| h.target.eql(.{ .copy = .status }) else false;
    if (!on_status) s.clearStatus();
    if (found) |h| switch (h.target) {
        .row => |r| _ = list_view.click(s, r, false),
        .card => |c| _ = board_view.click(s, c, false),
        .mrow => |r| _ = milestone_view.click(s, r, false),
        .tl_row => |r| _ = try timeline_view.click(s, r, h.x, false),
        else => {},
    };
    // Selecting isn't the start of a drag.
    s.drag = null;
    s.timeline.bar_drag = null;
    s.timeline.row_drag = null;
    try context_menu.open(s, m, found);
    return .none;
}

pub fn command(s: *State, c: ui.Command) Action {
    switch (c) {
        .new_issue => switch (s.view) {
            .milestones => modal_mod.newMilestone(s),
            .patches => return .propose_patch,
            else => s.newIssue(null),
        },
        .new_milestone => modal_mod.newMilestone(s),
        .reload => return .reload,
        .help => s.openModal(.{ .help = .{} }),
        .sort => if (s.view == .milestones) modal_mod.openMilestoneSort(
            s,
        ) else modal_mod.openSort(s),
        .then_sort => modal_mod.openThenSort(s),
        .quit => return if (timeline_view.edit.mayLeave(s, .quit)) s.quitUnlessSyncing() else .none,
        .sync_panel => return .open_sync_panel,
        .back => s.back(),
        .ms_edit => if (milestone_view.milestoneOf(
            s.snap,
            s.milestone.focusedScope(),
        )) |n| modal_mod.editMilestone(
            s,
            n,
        ),
        .ms_complete => if (milestone_view.milestoneOf(
            s.snap,
            s.milestone.focusedScope(),
        )) |n| milestones_view.confirmComplete(
            s,
            n,
        ),
        .pick_pane => milestone_view.openPaneMenu(s),
        .ms_add => milestone_view.openAddPicker(s),
        .ms_move => milestone_view.openMoveMenu(s),
        .save_view => if (custom_view.baseOf(s.view) != null) modal_mod.openSaveView(s),
        .templates => return if (custom_view.baseOf(s.view) != null) .templates_menu else .none,
        .delete_view => if (s.custom) |slot| modal_mod.confirmDeleteView(s, slot),
    }
    return .none;
}

/// The issue's state flipped, as an action.
pub fn toggleAction(s: *const State, i: u32) Action {
    return .{ .toggle = .of(s.snap.issues[i].id) };
}
