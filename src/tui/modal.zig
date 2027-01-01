//! Dialogs over the views: a one-line prompt, a multi-line editor, a menu
//! of choices, the create form and the help. A dialog stays open when its
//! write fails, so nothing typed is lost.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const ui = @import("ui.zig");
const store = @import("store.zig");
const filter = @import("issuez").filter;
const text_mod = @import("text.zig");
const dates = issuez.format.dates;
const milestone_filter = @import("issuez").milestone_filter;
const draft_mod = @import("timeline_draft.zig");
const star = @import("star.zig");
const AppState = @import("State.zig");
const custom_view = @import("custom_view.zig");
const user_state = @import("user_state.zig");
const mirror_setup = @import("mirror_setup.zig");

const Id = store.Id;
const TextArea = text_mod.TextArea;
const Action = AppState.Action;
const K = vaxis.Key;
const palette = &ui.palette;
const fields_fmt = issuez.format.fields;
const Date = fields_fmt.Date;
const review_fmt = issuez.format.review;
const diff_view = @import("diff_view.zig");
const core = issuez.format.core;
const shortId = issuez.format.uuid.shortId;

pub const Field = enum {
    state,
    workflow,
    priority,
    assignee,
    /// Of a patch.
    reviewers,
    labels,
    milestone,
    parent,
    blocked_by,
    start,
    due,
    estimate,
    refs,

    pub fn label(f: Field) []const u8 {
        return switch (f) {
            .state => "State",
            .workflow => "Workflow",
            .priority => "Priority",
            .assignee => "Assignee",
            .reviewers => "Reviewers",
            .labels => "Labels",
            .milestone => "Milestone",
            .parent => "Parent",
            .blocked_by => "Blocked by",
            .start => "Start",
            .due => "Due",
            .estimate => "Estimate",
            .refs => "Refs",
        };
    }
};

/// What a dialog's answer is for.
pub const Purpose = union(enum) {
    title: Id,
    field: struct { id: Id, field: Field },
    description: Id,
    comment: Id,
    /// The list and board order, not a write.
    sort,
    /// The order within the sort's groups, not a write.
    then_sort,
    /// A milestone to filter by, not a write.
    milestones,
    /// The milestones view's order.
    milestone_sort,
    /// A milestone's name or due date, at the tip the dialog showed.
    milestone: MilestonePart,
    /// Where these issues go, by milestone.
    move: []const Id,
    /// What the milestone view's second pane shows.
    pane_pick,
    /// Titles for new issues in a milestone, one after another.
    quick_add: filter.MilestoneScope,
    /// Existing issues into this milestone, or out of every one.
    add_to: filter.MilestoneScope,
    /// Existing issues as sub-issues of this one.
    adopt: Id,
    // Into the timeline's draft, not written.
    stage_date: struct { id: Id, start: bool },
    stage_estimate: Id,
    stage_ms_due: Id,
    stage_milestone: Id,
    stage_unblock: Id,
    /// A milestone this one waits for, or one it no longer waits for.
    milestone_block: Id,
    milestone_unblock: Id,
    /// A name for the filter and sort shown, as a view of the user's.
    view_name,
    /// The key for the view named so, in the modal arena.
    view_key: []const u8,
    /// Save, load or delete a template of views.
    templates,
    /// A name for the views as a template.
    template_name,
    /// Where to import issues from: `github:owner/repo`, ...
    import_source,
    /// A token for the forge something was refused by (`App.askToken`).
    token,
    /// Which issues of the plan to import.
    import,
    /// The forges' setup (F).
    mirror: mirror_setup.Purpose,
    /// The chosen value to the clipboard (C).
    copy,
    /// A right click's: a value to the clipboard, or a selection there.
    context: @import("context_menu.zig").At,
    /// The colors (P).
    theme,
    /// Which revision of a patch the diff view shows.
    diff_revision,
    /// A comment on a patch, kept here until the review is submitted.
    draft: diff_view.Draft,
    /// An answer to a comment, at once.
    reply: struct { id: Id, to: issuez.engine.Oid },
    /// What a thread that is on no code can be told.
    thread: struct { id: Id, comment: issuez.engine.Oid },
    /// The title of a new patch; strings in the modal arena.
    new_patch: store.NewPatch,
    /// How to merge a patch.
    merge: Id,
    /// Which verdict on this revision.
    verdict: struct { id: Id, revision: issuez.engine.Oid },
    /// What to say with it.
    review: diff_view.Review,

    pub const MilestonePart = struct { id: Id, tip: issuez.engine.Oid, what: enum { name, due } };

    /// The issue whose fields the answer replaces, so its write expects
    /// the tip the dialog showed. A comment replaces nothing.
    pub fn issue(p: Purpose) ?Id {
        return switch (p) {
            .title, .description => |id| id,
            .field => |fp| fp.id,
            .comment, .sort, .then_sort, .milestones, .milestone_sort, .milestone => null,
            .move, .pane_pick, .quick_add, .add_to, .adopt => null,
            .stage_date, .stage_estimate, .stage_ms_due, .stage_milestone, .stage_unblock => null,
            .milestone_block, .milestone_unblock => null,
            .view_name, .view_key, .templates, .template_name => null,
            .import_source, .import, .token, .mirror, .copy, .context, .theme => null,
            .diff_revision, .draft, .reply, .thread, .new_patch, .merge, .verdict, .review => null,
        };
    }
};

pub const Prompt = struct {
    title: []const u8,
    hint: []const u8,
    input: TextArea = .init(false),
    /// Takes a date (`dates.parse`): shows which one as it is typed.
    date: bool = false,
    /// The value it started with: saving that again writes nothing. Null
    /// when any answer is a change.
    original: ?[]const u8 = null,
    /// The text it opened with: closing with that loses nothing.
    opened: []const u8 = "",
    /// Shown as dots: a token.
    secret: bool = false,
    purpose: Purpose,
};

pub const Editor = struct {
    title: []const u8,
    input: TextArea = .init(true),
    /// What it started with, to tell whether there is anything to lose.
    original: []const u8,
    purpose: Purpose,
    /// The text is open in the user's editor: `App.editor_runner`.
    waiting: bool = false,
    /// Sent to the editor from this dialog (ctrl+o): cancelled there, it
    /// comes back here instead of closing.
    back_here: bool = false,

    /// The file the user's editor opens, in the git directory.
    pub fn fileName(e: *const Editor, a: Allocator) Allocator.Error![]const u8 {
        return switch (e.purpose) {
            .description => |id| std.fmt.allocPrint(
                a,
                "ISSUE_DESCRIPTION-{s}.md",
                .{shortId(id.slice())},
            ),
            .comment => |id| std.fmt.allocPrint(a, "ISSUE_COMMENT-{s}.md", .{shortId(id.slice())}),
            .reply => |r| std.fmt.allocPrint(a, "PATCH_COMMENT-{s}.md", .{shortId(r.id.slice())}),
            .draft => |d| std.fmt.allocPrint(a, "PATCH_COMMENT-{s}.md", .{shortId(d.id.slice())}),
            .review => |r| std.fmt.allocPrint(a, "PATCH_REVIEW-{s}.md", .{shortId(r.id.slice())}),
            else => unreachable,
        };
    }
};

/// What the user's editor did with an `Editor`'s text.
pub const EditorResult = union(enum) {
    /// Closed, with this text in the file.
    saved: []const u8,
    /// Closed without saving.
    cancelled,
    /// Why it couldn't be edited there.
    failed: []const u8,
};

pub const Menu = struct {
    title: []const u8,
    options: []Option,
    selected: u16 = 0,
    scroll: u16 = 0,
    purpose: Purpose,
    /// The screen cell it opens at, below and right of it where there is
    /// room (a right click's); null: centered.
    at: ?struct { col: i32, row: i32 } = null,

    pub const Option = struct {
        label: []const u8,
        /// What choosing it writes. `other` asks for text instead.
        value: []const u8,
        other: bool = false,
        current: bool = false,
        /// Shown, but choosing it only says why not.
        disabled: bool = false,
    };
};

/// A question with a few answers, each an action; the first is what ⏎
/// picks, Esc cancels.
pub const Confirm = struct {
    title: []const u8,
    lines: []const []const u8,
    choices: []Choice,
    selected: u16 = 0,
    /// The letter whose key opened it: pressed again, or held, it picks
    /// nothing, so a doubled key doesn't answer unread.
    opener: ?u21 = null,

    pub const Choice = struct {
        label: []const u8,
        /// `.none` just closes the dialog. Strings in the modal arena.
        action: Action,
    };
};

/// A list to search as you type: one item, or several marked with Tab.
pub const Picker = struct {
    title: []const u8,
    items: []Item,
    filter: TextArea = .init(false),
    /// Several can be marked.
    multi: bool = false,
    /// A position among the shown items.
    selected: u32 = 0,
    scroll: u32 = 0,
    purpose: Purpose,
    /// What OK says: "Add", "Move".
    verb: []const u8,

    pub const Item = struct {
        label: []const u8,
        /// Muted, after the label: where it is now, its due date.
        detail: []const u8 = "",
        /// What choosing it means, in the modal arena.
        value: []const u8,
        current: bool = false,
        disabled: bool = false,
        done: bool = false,
        marked: bool = false,
    };

    /// The items the filter text matches, in order: every word in the
    /// label or the detail, ignoring case.
    pub fn shown(p: *const Picker, a: Allocator) Allocator.Error![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        next: for (p.items, 0..) |it, n| {
            var words = std.mem.tokenizeAny(u8, p.filter.text(), " \t");
            while (words.next()) |w| {
                const w_ = std.mem.trimStart(u8, w, "#");
                if (std.ascii.findIgnoreCase(
                    it.label,
                    w_,
                ) == null and std.ascii.findIgnoreCase(it.detail, w_) == null) continue :next;
            }
            try out.append(a, @intCast(n));
        }
        return out.items;
    }

    fn marked(p: *const Picker) usize {
        var n: usize = 0;
        for (p.items) |it| n += @intFromBool(it.marked);
        return n;
    }
};

/// What is unpushed, quarantined and in conflict for the sync remote,
/// with the ways to sync and to resolve.
pub const SyncPanel = struct {
    remote: []const u8,
    url: []const u8 = "",
    /// What about the remote couldn't be read.
    problem: []const u8 = "",
    rows: []const Row,
    selected: u32 = 0,
    scroll: u32 = 0,
    /// `.gitissuez` names mirrors: `m` runs them.
    mirrors: bool = false,

    pub const Row = union(enum) {
        heading: []const u8,
        /// A mirror: its name, and its last change and how much is there.
        mirror: struct { name: []const u8, detail: []const u8, trusted: bool },
        /// Nothing in a section.
        empty: []const u8,
        unpushed: struct { id: Id, label: []const u8, new: bool, milestone: bool },
        quarantined: struct {
            id: Id,
            label: []const u8,
            reason: []const u8,
            kept: bool,
            local: bool,
            milestone: bool = false,
        },
        conflict: struct { id: Id, label: []const u8, what: []const u8, field: ?Field },
    };

    fn selectable(r: Row) bool {
        return switch (r) {
            .heading, .empty, .mirror => false,
            else => true,
        };
    }

    fn step(p: *SyncPanel, by: i32) void {
        var n: i64 = p.selected;
        while (true) {
            n += by;
            if (n < 0 or n >= p.rows.len) return;
            if (selectable(p.rows[@intCast(n)])) break;
        }
        p.selected = @intCast(n);
    }

    pub fn first(p: *SyncPanel) void {
        p.selected = 0;
        if (p.rows.len > 0 and !selectable(p.rows[0])) p.step(1);
    }
};

pub const Help = struct {
    scroll: u16 = 0,
    /// The lines the last draw showed: a page.
    rows: u16 = 0,
};

pub const Modal = union(enum) {
    prompt: Prompt,
    editor: Editor,
    menu: Menu,
    picker: Picker,
    sync_panel: SyncPanel,
    mirror_setup: mirror_setup.MirrorSetup,
    form: Form,
    milestone_form: MilestoneForm,
    confirm: Confirm,
    help: Help,

    pub fn deinit(m: *Modal, gpa: Allocator) void {
        switch (m.*) {
            .prompt => |*p| p.input.deinit(gpa),
            .editor => |*e| e.input.deinit(gpa),
            .form => |*f| f.deinit(gpa),
            .milestone_form => |*f| f.deinit(gpa),
            .picker => |*p| p.filter.deinit(gpa),
            .menu, .help, .confirm, .sync_panel, .mirror_setup => {},
        }
    }

    pub fn issue(m: *const Modal) ?Id {
        return switch (m.*) {
            .prompt => |*p| p.purpose.issue(),
            .editor => |*e| e.purpose.issue(),
            .menu => |*mn| mn.purpose.issue(),
            .form, .help, .milestone_form, .confirm, .picker, .sync_panel, .mirror_setup => null,
        };
    }

    /// Whether closing it loses something typed or marked.
    pub fn unsaved(m: *const Modal) bool {
        return switch (m.*) {
            .prompt => |*p| !std.mem.eql(u8, p.input.text(), p.opened),
            .editor => |*e| !std.mem.eql(u8, e.input.text(), e.original),
            .form => |*f| f.hasText(),
            .milestone_form => |*f| f.changed(),
            .picker => |*p| p.marked() > 0,
            .menu, .help, .confirm, .sync_panel, .mirror_setup => false,
        };
    }

    pub fn hint(m: *const Modal) []const u8 {
        return switch (m.*) {
            .prompt => |*p| if (p.date) "⏎ save  esc cancel  (" ++ dates.hint ++
                ")" else "⏎ save  esc cancel",
            .editor => |*e| if (e.waiting)
                "esc cancel"
            else
                "ctrl+s save  ctrl+o in your editor  esc cancel  (⏎ new line)",
            .menu => "↑↓ j k choose  a letter jumps  ⏎ select  esc cancel",
            .form => "tab/↑↓ next field  ←→ choose  ctrl+s create  esc cancel",
            .milestone_form => "tab/↑↓ next field  ctrl+s save  esc cancel",
            .confirm => "←→ choose  ⏎ select  esc cancel",
            .sync_panel => |*p| if (p.mirrors)
                "y sync  f fetch & merge  p push  m mirror  F forges  ←→ remote  ↑↓ choose  " ++
                    "⏎ open  a accept remote  l keep local  esc close"
            else
                "y sync  f fetch & merge  p push  F forges  ←→ remote  ↑↓ choose  ⏎ open  " ++
                    "a accept remote  l keep local  esc close",
            .mirror_setup => "a add a forge  ⏎ edit, share a view  p default  v IDs  t trust  " ++
                "d remove  ↑↓ j k choose  esc close",
            .picker => |*p| if (p.multi) "type to filter  ↑↓ choose  tab mark several  ⏎ add  " ++
                "esc cancel" else "type to filter  ↑↓ choose  ⏎ select  esc cancel",
            .help => "↑↓ j k scroll  space pgup pgdn a page  g G ends  esc q ? or click to close",
        };
    }

    pub fn draw(m: *Modal, s: *AppState, f: ui.Frame, win: ui.Window) Allocator.Error!void {
        try f.hit(win, .backdrop);
        switch (m.*) {
            .prompt => |*p| try drawPrompt(s, f, win, p),
            .editor => |*e| try drawEditor(f, win, e),
            .menu => |*mn| try drawMenu(f, win, mn),
            .form => |*fm| try fm.draw(s, f, win),
            .milestone_form => |*fm| try fm.draw(s, f, win),
            .confirm => |*c| try drawConfirm(f, win, c),
            .picker => |*p| try drawPicker(f, win, p),
            .sync_panel => |*p| try drawSyncPanel(s, f, win, p),
            .mirror_setup => |*p| try mirror_setup.draw(f, win, p),
            .help => |*h| try drawHelp(f, win, h),
        }
    }

    pub fn wheel(
        m: *Modal,
        s: *AppState,
        found: ?ui.Hits.Found,
        delta: i32,
    ) Allocator.Error!Action {
        _ = found;
        const a = s.input_arena.allocator();
        switch (m.*) {
            .editor => |*e| if (!e.waiting) try e.input.scrollBy(a, delta),
            .form => |*fm| try fm.description.scrollBy(a, delta),
            .milestone_form => |*fm| try fm.description.scrollBy(a, delta),
            .menu => |*mn| {
                const n: i32 = @intCast(mn.options.len);
                mn.selected = @intCast(
                    std.math.clamp(@as(i32, mn.selected) + std.math.sign(delta), 0, n - 1),
                );
            },
            .help => |*h| h.scroll = @intCast(
                std.math.clamp(@as(i32, h.scroll) + delta, 0, help_lines.len),
            ),
            .prompt, .confirm => {},
            .sync_panel => |*p| p.step(std.math.sign(delta)),
            .mirror_setup => |*p| p.step(std.math.sign(delta)),
            .picker => |*p| {
                const n: i64 = @intCast((try p.shown(a)).len);
                p.selected = @intCast(
                    std.math.clamp(@as(i64, p.selected) + std.math.sign(delta), 0, @max(n - 1, 0)),
                );
            },
        }
        return .none;
    }

    pub fn click(m: *Modal, s: *AppState, h: ui.Hits.Found) Allocator.Error!Action {
        const a = s.input_arena.allocator();
        const t = switch (h.target) {
            .modal => |t| t,
            .backdrop => {
                switch (m.*) {
                    .picker => |*p| closePicker(s, p),
                    .menu, .help, .confirm, .sync_panel, .mirror_setup => s.closeModal(),
                    else => {},
                }
                return .none;
            },
            else => return .none,
        };
        if (m.* == .help) {
            s.closeModal();
            return .none;
        }
        if (m.* == .editor and m.editor.waiting) {
            return if (t == .cancel) .cancel_external_edit else .none;
        }
        switch (t) {
            .ok => return submit(s),
            .cancel => s.closeModal(),
            .choice => |c| switch (m.*) {
                .menu => |*mn| {
                    if (c >= mn.options.len) return .none;
                    mn.selected = @intCast(c);
                    return submit(s);
                },
                .confirm => |*cf| {
                    if (c >= cf.choices.len) return .none;
                    cf.selected = @intCast(c);
                    return submit(s);
                },
                .sync_panel => |*p| {
                    if (c >= p.rows.len or !SyncPanel.selectable(p.rows[c])) return .none;
                    p.selected = c;
                    return syncPanelOpen(s, p);
                },
                .mirror_setup => |*p| {
                    if (c >= p.rows.len) return .none;
                    const was = p.selected;
                    p.selected = c;
                    p.step(0);
                    if (was != c) return .none;
                    return mirror_setup.open(s, p);
                },
                .picker => |*p| {
                    const shown = try p.shown(a);
                    if (c >= shown.len) return .none;
                    p.selected = c;
                    // With marks, a click marks; else it picks.
                    if (p.multi and p.marked() > 0) {
                        const it = &p.items[shown[c]];
                        if (!it.disabled) it.marked = !it.marked;
                        s.discard_armed = false;
                        return .none;
                    }
                    return submit(s);
                },
                else => {},
            },
            .field => |n| switch (m.*) {
                .form => |*fm| {
                    fm.focus = n;
                    if (fm.textArea(n)) |ta| {
                        if (ta.multiline) try ta.click(a, h.y, h.x) else ta.clickLine(h.x);
                    }
                },
                .milestone_form => |*fm| {
                    fm.focus = n;
                    const ta = fm.textArea(n);
                    if (ta.multiline) try ta.click(a, h.y, h.x) else ta.clickLine(h.x);
                },
                .prompt => |*p| p.input.clickLine(h.x),
                .picker => |*p| p.filter.clickLine(h.x),
                .editor => |*e| try e.input.click(a, h.y, h.x),
                else => {},
            },
            .option => |o| switch (m.*) {
                .mirror_setup => |*p| return if (o.field == mirror_setup.checkbox_field)
                    mirror_setup.toggleIds(s, p, o.option)
                else
                    mirror_setup.button(s, p, o.option),
                .sync_panel => |*p| {
                    if (o.field == 0) return nextRemote(s, p, if (o.option == 0) -1 else 1);
                    if (o.option == 4) return .{ .mirror_setup = .open };
                    if (o.option == 3) return .mirror_run;
                    return .{ .sync = switch (o.option) {
                        0 => .sync,
                        1 => .merge,
                        else => .push,
                    } };
                },
                .form => |*fm| {
                    fm.focus = o.field;
                    fm.setOption(o.field, o.option);
                },
                else => {},
            },
        }
        return .none;
    }
};

// Opening dialogs from the detail view.

fn dupe(s: *AppState, v: []const u8) []const u8 {
    return s.modalArena().dupe(u8, v) catch "";
}

fn print(s: *AppState, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(s.modalArena(), format, args) catch "";
}

/// `value` may live in the modal arena, which closing the open dialog
/// resets: it is copied first. `value` is the issue's, unless `fresh`.
/// From a dialog on the same issue (a menu's "Other…"), the tip that one
/// showed is kept.
pub fn openPrompt(
    s: *AppState,
    title: []const u8,
    hint: []const u8,
    value: []const u8,
    purpose: Purpose,
    fresh: bool,
) void {
    var input: TextArea = .init(false);
    input.set(s.gpa, value) catch {};
    const kept = s.modal_tip;
    s.closeModal();
    s.openModal(.{ .prompt = .{
        .title = dupe(s, title),
        .hint = dupe(s, hint),
        .original = if (fresh) null else dupe(s, input.text()),
        .opened = dupe(s, input.text()),
        .input = input,
        .purpose = purpose,
    } });
    if (kept) |k| if (s.modal_tip) |*t| if (t.id.eql(k.id.slice())) {
        t.tip = k.tip;
    };
}

/// For an answer that is what the issue already has: no write.
fn unchanged(s: *AppState) Action {
    s.closeModal();
    return s.noted("unchanged", .{});
}

pub fn editTitle(s: *AppState, i: u32) void {
    const issue = s.snap.issues[i];
    openPrompt(s, "Title", "", issue.title, .{ .title = .of(issue.id) }, false);
}

/// In the user's editor, if they have one: `.external_edit`.
pub fn editDescription(s: *AppState, i: u32) Action {
    const issue = s.snap.issues[i];
    s.closeModal();
    var e: Editor = .{
        .title = print(s, "Description of #{s}", .{shortId(issue.id)}),
        .original = dupe(s, issue.description),
        .purpose = .{ .description = .of(issue.id) },
    };
    e.input.set(s.gpa, issue.description) catch {};
    s.openModal(.{ .editor = e });
    return .external_edit;
}

/// Like `editDescription`.
pub fn addComment(s: *AppState, i: u32) Action {
    const issue = s.snap.issues[i];
    s.closeModal();
    s.openModal(.{ .editor = .{
        .title = print(s, "Comment on #{s}", .{shortId(issue.id)}),
        .original = "",
        .purpose = .{ .comment = .of(issue.id) },
    } });
    return .external_edit;
}

/// An `Editor` for `text`; in the user's own, if they have one.
fn openEditor(
    s: *AppState,
    purpose: Purpose,
    text: []const u8,
    comptime title: []const u8,
    args: anytype,
) Action {
    // It may name what the open dialog has in its arena.
    const name = s.fmtInput(title, args);
    s.closeModal();
    var e: Editor = .{
        .title = dupe(s, name),
        .original = dupe(s, text),
        .purpose = purpose,
    };
    e.input.set(s.gpa, text) catch {};
    s.openModal(.{ .editor = e });
    return .external_edit;
}

/// A comment on lines of a patch, or a file, kept until submitted.
pub fn draftComment(s: *AppState, issue: *const issuez.engine.Issue, at: diff_view.Where) Action {
    const old = if (at.side == .old) " (old)" else "";
    const lines = if (at.lines) |l| s.fmtInput(":{f}", .{l}) else "";
    const act = openEditor(s, .{ .draft = .{ .id = .of(issue.id), .on = .{
        .place = at,
    } } }, "", "Comment on {s}{s}{s}", .{ at.path, lines, old });
    const place = &s.modal.?.editor.purpose.draft.on.place;
    place.path = dupe(s, at.path);
    return act;
}

pub fn answerDraft(s: *AppState, id: Id, to: issuez.engine.Oid, who: []const u8) Action {
    return openEditor(
        s,
        .{ .draft = .{ .id = id, .on = .{ .reply_to = to } } },
        "",
        "Answer {s}",
        .{who},
    );
}

pub fn editDraft(s: *AppState, id: Id, draft: issuez.engine.Oid, text: []const u8) Action {
    return openEditor(
        s,
        .{ .draft = .{ .id = id, .on = .{ .edit = draft } } },
        text,
        "Your comment, not submitted yet",
        .{},
    );
}

/// What to do with a thread that is on no code: `at` is its first comment.
pub fn openThread(s: *AppState, issue: *const issuez.engine.Issue, at: u32) void {
    const c = &issue.comments[at];
    s.closeModal();
    const options = s.modalArena().dupe(Menu.Option, &.{
        .{ .label = "Answer", .value = "answer" },
        if (c.resolved)
            .{ .label = "Open again", .value = "unresolve" }
        else
            .{ .label = "Resolve", .value = "resolve" },
    }) catch return s.fail("out of memory", .{});
    s.openModal(.{ .menu = .{
        .title = print(s, "{s}'s comment", .{c.author.name}),
        .options = options,
        .purpose = .{ .thread = .{ .id = .of(issue.id), .comment = c.oid } },
    } });
}

/// `new` with its title to be changed.
pub fn newPatch(s: *AppState, new: store.NewPatch) void {
    const commit = new.head.len >= 40 and for (new.head) |c| {
        if (!std.ascii.isHex(c)) break false;
    } else true;
    const head = if (commit) new.head[0..7] else new.head;
    openPrompt(
        s,
        s.fmtInput("Propose {s} into {s}", .{ head, new.base }),
        "its title; the description can come after",
        new.title,
        .{ .new_patch = new },
        true,
    );
    // In the dialog's arena, now that it is open.
    const kept = &s.modal.?.prompt.purpose.new_patch;
    kept.* = .{
        .title = "",
        .head = dupe(s, new.head),
        .body = dupe(s, new.body),
        .base = dupe(s, new.base),
    };
}

/// How to merge the patch, unless it can't be.
pub fn openMerge(s: *AppState, i: u32) void {
    const issue = &s.snap.issues[i];
    const p = &(issue.patch orelse return);
    const info = &s.patch_info;
    const status = issuez.model.patch.statusOf(issue, s.snap.settings.done_states);
    if (status == .merged) return s.fail("it is merged already", .{});
    if (status == .closed) return s.fail("it is closed: x reopens it", .{});
    if (p.draft) return s.fail("it is a draft: T makes it ready for review", .{});
    if (p.latest() == null) return s.fail("it has no commits", .{});
    if (info.merge) |m| {
        // Without a remote no sync closes it, but this does.
        const again = if (p.merged_revision) |r| r.eql(p.latest().?.head) else false;
        if (m.contained and again) return s.fail(
            "{s} has had these commits since it was merged: U brings new ones",
            .{p.base orelse "its base"},
        );
        if (m.contained and s.snap.remote.name != null) return s.fail(
            "{s} has these commits already: y closes it",
            .{p.base orelse "its base"},
        );
        if (m.conflicts) |paths| if (paths.len > 0) return s.fail("both sides changed {s}: " ++
            "merge {s} into the branch, then U", .{ paths[0], p.base orelse "the base" });
    }
    s.closeModal();
    const options = s.modalArena().dupe(Menu.Option, &.{
        .{ .label = "A merge commit", .value = "merge" },
        .{ .label = "Squash: one commit", .value = "squash" },
        .{ .label = "Rebase: its commits on top", .value = "rebase" },
        .{ .label = "Fast-forward only", .value = "ff-only" },
    }) catch return s.fail("out of memory", .{});
    s.openModal(.{ .menu = .{
        .title = print(s, "Merge #{s} into {s}", .{ shortId(issue.id), p.base orelse "?" }),
        .options = options,
        .purpose = .{ .merge = .of(issue.id) },
    } });
}

/// Before the merge: what is in the way, and what else it does.
fn confirmMerge(
    s: *AppState,
    id: Id,
    strategy: issuez.patch_merge.Strategy,
) Allocator.Error!void {
    const issue = &s.snap.issues[s.snap.find(id.slice()) orelse return s.closeModal()];
    const p = &(issue.patch orelse return s.closeModal());
    const now = p.latest() orelse return s.closeModal();
    s.closeModal();
    const a = s.modalArena();
    const base = p.base orelse "?";
    var lines: std.ArrayList([]const u8) = .empty;
    var ask: @import("merge_job.zig").Ask = .{
        .id = id,
        .revision = now.head,
        .strategy = strategy,
        .rules = s.patch_config.rules(),
    };
    try lines.append(a, print(s, "{s}, revision {d}: {s}", .{
        issue.title, p.current.? + 1,
        switch (strategy) {
            .merge => "a merge commit",
            .squash => "squashed into one commit",
            .rebase => "its commits on top of the base",
            .ff_only => "the base moves to it, or nothing is merged",
        },
    }));
    try lines.append(a, if (s.snap.remote.name) |r|
        print(s, "Fetches {s} from {s} and pushes both.", .{ base, r })
    else
        print(s, "Into {s} here: there is no remote.", .{base}));
    if (s.patch_info.id.eql(id.slice())) if (s.patch_info.merge) |m| {
        for (m.closes) |c| if (c.result == .closed)
            try lines.append(a, print(s, "Closes #{s} {s}", .{ shortId(c.id), c.title }));
        for (m.obstacles) |o| {
            ask.force = true;
            try lines.append(a, print(s, "In the way: {f}", .{o}));
        }
    };
    var with = ask;
    with.delete_head = true;
    var choices: std.ArrayList(Confirm.Choice) = .empty;
    const word = if (ask.force) "Merge anyway" else "Merge";
    const cancel: Confirm.Choice = .{ .label = "Cancel", .action = .none };
    if (ask.force) try choices.append(a, cancel);
    try choices.append(a, .{ .label = word, .action = .{ .merge_patch = ask } });
    if (p.head) |h| try choices.append(a, .{
        .label = print(s, "{s}, delete {s}", .{ word, h }),
        .action = .{ .merge_patch = with },
    });
    if (!ask.force) try choices.append(a, cancel);
    openConfirm(s, print(s, "Merge into {s}", .{base}), lines.items, choices.items);
}

/// The verdicts on `revision`, with your `drafts`.
pub fn openReview(
    s: *AppState,
    id: Id,
    issue: *const issuez.engine.Issue,
    revision: issuez.engine.Oid,
    drafts: usize,
) void {
    const p = &(issue.patch orelse return);
    s.closeModal();
    const own = s.snap.me.len > 0 and std.ascii.eqlIgnoreCase(s.snap.me, p.author.email);
    const options = s.modalArena().dupe(Menu.Option, &.{
        .{
            .label = if (own) "Approve (your own: it won't count)" else "Approve",
            .value = review_fmt.Verdict.approve.text(),
        },
        .{ .label = "Request changes", .value = review_fmt.Verdict.request_changes.text() },
        .{ .label = "Comment only", .value = review_fmt.Verdict.comment.text() },
    }) catch return s.fail("out of memory", .{});
    const with = if (drafts == 0) "" else print(s, ", with {d} {s}", .{
        drafts, if (drafts == 1) "comment" else "comments",
    });
    s.openModal(.{
        .menu = .{
            .title = print(s, "Review revision {d}{s}", .{ p.numberOf(revision) orelse 0, with }),
            .options = options,
            // Whoever reviews their own has something to say, not to approve.
            .selected = if (own) 2 else 0,
            .purpose = .{ .verdict = .{ .id = id, .revision = revision } },
        },
    });
}

pub fn editField(s: *AppState, i: u32, field: Field) void {
    const snap = s.snap;
    const issue = snap.issues[i];
    const purpose: Purpose = .{ .field = .{ .id = .of(issue.id), .field = field } };
    const a = s.modalArena();
    s.closeModal();
    const hint: []const u8, const value: []const u8 = switch (field) {
        .state, .workflow, .priority, .milestone => return openFieldMenu(s, i, field, purpose),
        .assignee => .{ "an email; empty unassigns", issue.field("Assignee") orelse "" },
        .reviewers => blk: {
            var out: std.ArrayList([]const u8) = .empty;
            if (issue.patch) |p| for (p.reviewers) |r| out.append(a, r.email) catch {};
            break :blk .{
                "emails, comma-separated; empty asks nobody",
                std.mem.join(a, ", ", out.items) catch "",
            };
        },
        .labels => .{
            "comma-separated; empty removes all",
            std.mem.join(a, ", ", issue.labels) catch "",
        },
        .parent => blk: {
            const p = snap.proj.parent[i];
            break :blk .{
                "an issue ID (prefix); empty makes it top-level",
                if (p == std.math.maxInt(u32)) "" else shortId(snap.issues[p].id),
            };
        },
        .blocked_by => blk: {
            var ids: std.ArrayList(u8) = .empty;
            for (issue.blocked_by, 0..) |b, n| {
                if (n > 0) ids.append(a, ' ') catch {};
                ids.appendSlice(a, shortId(b)) catch {};
            }
            break :blk .{ "issue IDs (prefixes), space-separated; empty clears", ids.items };
        },
        .start, .due => blk: {
            const d = if (field == .start) issue.start_date else issue.due_date;
            break :blk .{ dates.hint, if (d) |date| print(s, "{f}", .{date}) else "" };
        },
        .estimate => .{
            "like 90m, 2h or 1h30m; empty clears",
            if (issue.estimate_minutes) |m| durationText(s, m) else "",
        },
        .refs => .{
            "branches or tags, space-separated; empty clears",
            std.mem.join(a, " ", issue.refs) catch "",
        },
    };
    openPrompt(s, field.label(), hint, value, purpose, false);
    if (field == .start or field == .due) s.modal.?.prompt.date = true;
}

/// A field with a few values, the issue's marked. Copied: the menu outlives
/// a reload of the snapshot they're in.
const FieldOptions = struct {
    a: Allocator,
    current: []const u8,
    list: std.ArrayList(Menu.Option) = .empty,

    fn add(o: *FieldOptions, label: []const u8, value: []const u8) void {
        o.list.append(o.a, .{
            .label = o.a.dupe(u8, label) catch return,
            .value = o.a.dupe(u8, value) catch return,
            .current = std.mem.eql(u8, value, o.current),
        }) catch {};
    }
};

fn openFieldMenu(s: *AppState, i: u32, field: Field, purpose: Purpose) void {
    const snap = s.snap;
    const issue = snap.issues[i];
    var o: FieldOptions = .{
        .a = s.modalArena(),
        .current = switch (field) {
            .state => issue.state.text(),
            .workflow => issue.workflow orelse "",
            .priority => issue.field("Priority") orelse "",
            // Catalog milestones by ID; a plain-text one is none of the options.
            .milestone => milestoneCurrent(snap, i),
            else => unreachable,
        },
    };
    switch (field) {
        .state => {
            o.add("open", "open");
            o.add("closed", "closed");
            for (snap.settings.done_states) |d| o.add(d, d);
            if (issue.state == .other and !issue.state.isDone(snap.settings.done_states)) {
                o.add(issue.state.text(), issue.state.text());
            }
        },
        .workflow => {
            for (snap.settings.workflow_states) |w| o.add(w, w);
            o.add("(default)", "");
        },
        .priority => {
            o.add("(none)", "");
            for ([_][]const u8{ "low", "medium", "high", "critical" }) |p| o.add(p, p);
        },
        .milestone => {
            for (snap.milestones) |m| if (m.status == .open) o.add(m.name, m.id);
            o.add("(none)", link_none);
            if (snap.proj.parent[i] != std.math.maxInt(u32)) {
                o.add("(inherit from parent)", link_inherit);
            }
            o.list.append(o.a, .{ .label = "Other…", .value = "", .other = true }) catch {};
        },
        else => unreachable,
    }
    var selected: u16 = 0;
    for (o.list.items, 0..) |option, n| if (option.current) {
        selected = @intCast(n);
    };
    s.openModal(.{ .menu = .{
        .title = print(s, "{s} of #{s}", .{ field.label(), shortId(issue.id) }),
        .options = o.list.items,
        .selected = selected,
        .purpose = purpose,
    } });
}

/// Menu values for milestone links that aren't a catalog ID.
pub const link_none = "none";
pub const link_inherit = "inherit";

/// The milestone menu's current value: the linked ID, `link_inherit`
/// when it follows its parent, `link_none` without one, and nothing for a
/// milestone written as plain text.
fn milestoneCurrent(snap: *const store.Snapshot, i: u32) []const u8 {
    const ext = &snap.issues[i];
    const has_parent = snap.proj.parent[i] != std.math.maxInt(u32);
    return switch (fields_fmt.MilestoneMode.of(
        ext.milestone_mode,
        .{ .has_id = ext.milestone_id != null, .has_parent = has_parent },
    )) {
        .explicit => ext.milestone_id orelse "\x00",
        .inherit => link_inherit,
        .none => if ((snap.issues[i].field(
            "Milestone",
        ) orelse @as([]const u8, "")).len > 0) "\x00" else link_none,
    };
}

/// A milestone menu value as a link. IDs are in the modal arena.
pub fn linkOf(value: []const u8) store.MilestoneLink {
    if (std.mem.eql(u8, value, link_none)) return .none;
    if (std.mem.eql(u8, value, link_inherit)) return .inherit;
    return .{ .id = value };
}

fn durationText(s: *AppState, minutes: u32) []const u8 {
    const h = minutes / 60;
    const m = minutes % 60;
    if (h == 0) return print(s, "{d}m", .{m});
    if (m == 0) return print(s, "{d}h", .{h});
    return print(s, "{d}h{d}m", .{ h, m });
}

/// The sort keys, and the second one's menu last; choosing the current
/// one flips the order.
pub fn openSort(s: *AppState) void {
    // Not a letter first: t still jumps to title.
    const then: Menu.Option = .{ .label = "→ then by…  b", .value = then_value };
    openSortMenu(s, filter.SortKey, s.issueQuery().key, "Sort by", .sort, &.{then});
}

/// The sort menu's entry for the second key's.
const then_value = "then";

/// The keys that order the issues equal in the sort's, or none.
pub fn openThenSort(s: *AppState) void {
    const q = s.issueQuery();
    const none: Menu.Option = .{
        .label = "none      ties by the newest",
        .value = "",
        .current = q.then == null,
    };
    openSortMenu(s, filter.SortKey, q.then, "Then by", .then_sort, &.{none});
}

/// `Key`'s values as a menu, `current` marked, and `extra` after them.
fn openSortMenu(
    s: *AppState,
    comptime Key: type,
    current: ?Key,
    title: []const u8,
    purpose: Purpose,
    extra: []const Menu.Option,
) void {
    s.closeModal();
    const keys = std.enums.values(Key);
    const options = s.modalArena().alloc(
        Menu.Option,
        keys.len + extra.len,
    ) catch return s.fail("out of memory", .{});
    var selected: u16 = 0;
    for (keys, options[0..keys.len], 0..) |k, *o, n| {
        if (k == current) selected = @intCast(n);
        o.* = .{
            .label = print(s, "{s:<9} {s}", .{ k.label(), k.order() }),
            .value = k.label(),
            .current = k == current,
        };
    }
    @memcpy(options[keys.len..], extra);
    for (extra, keys.len..) |o, n| if (o.current) {
        selected = @intCast(n);
    };
    s.openModal(.{ .menu = .{
        .title = title,
        .options = options,
        .selected = selected,
        .purpose = purpose,
    } });
}

/// P: the terminal's colors, or dark or light always; saved for the
/// next session.
pub fn openTheme(s: *AppState) void {
    s.closeModal();
    const choices = [_]struct { user_state.Theme, []const u8 }{
        .{ .system, "system    the terminal's, light or dark, as it changes" },
        .{ .dark, "dark" },
        .{ .light, "light" },
    };
    const options = s.modalArena().alloc(Menu.Option, choices.len) catch
        return s.fail("out of memory", .{});
    var selected: u16 = 0;
    for (choices, options, 0..) |c, *o, n| {
        if (c[0] == s.theme) selected = @intCast(n);
        o.* = .{ .label = c[1], .value = @tagName(c[0]), .current = c[0] == s.theme };
    }
    s.openModal(.{ .menu = .{
        .title = "Colors",
        .options = options,
        .selected = selected,
        .purpose = .theme,
    } });
}

/// Choosing the key in use flips the order; another sorts by it.
fn toggleSort(q: anytype, comptime Key: type, value: []const u8) void {
    const k = std.meta.stringToEnum(Key, value).?;
    if (q.key == k) q.reverse = !q.reverse else {
        q.key = k;
        q.reverse = false;
    }
}

/// Choosing the second key in use flips its order; another sorts by it,
/// none by the ties alone.
pub fn toggleThen(q: *filter.Query, then: ?filter.SortKey) void {
    const k = then orelse {
        q.then = null;
        q.then_reverse = false;
        return;
    };
    if (q.then == k) q.then_reverse = !q.then_reverse else {
        q.then = k;
        q.then_reverse = false;
    }
}

/// The open milestones with their progress; choosing one filters the
/// list and the board by its whole name (`m:=`), "No milestone" by none.
pub fn openMilestones(s: *AppState) void {
    s.closeModal();
    const a = s.modalArena();
    var options: std.ArrayList(Menu.Option) = .empty;
    for (s.snap.milestones) |m| {
        if (m.status != .open) continue;
        const p = s.snap.proj.milestoneProgress(a, m.id) catch return s.fail("out of memory", .{});
        const due = if (m.due) |d| print(s, "  due {f}", .{d}) else "";
        const typed = filter.writable(a, "m:=", m.name, false, &.{}) catch
            return s.fail("out of memory", .{});
        options.append(a, .{
            .label = print(s, "{s}  {d}/{d} done{s}", .{ m.name, p.closed, p.total, due }),
            .value = typed.text,
        }) catch return s.fail("out of memory", .{});
    }
    options.append(a, .{ .label = "No milestone", .value = "m:" }) catch
        return s.fail("out of memory", .{});
    s.openModal(.{ .menu = .{
        .title = "Milestones",
        .options = options.items,
        .purpose = .milestones,
    } });
}

// Keys.

pub fn key(s: *AppState, k: vaxis.Key) Allocator.Error!Action {
    const m = &s.modal.?;
    const gpa = s.gpa;
    const a = s.input_arena.allocator();
    if (s.pasting) {
        try pasteKey(s, m, k);
        return .none;
    }
    const save = k.matches('s', .{ .ctrl = true }) or k.matches(K.f2, .{});
    switch (m.*) {
        .help => |*h| helpKey(s, h, k),
        .prompt => |*p| {
            if (k.matches(K.escape, .{})) {
                s.closeModal();
            } else if (k.matches(K.enter, .{}) or save) {
                return submit(s);
            } else {
                s.discard_armed = false;
                _ = try p.input.key(gpa, a, k);
            }
        },
        .editor => |*e| {
            if (e.waiting) {
                if (k.matches(K.escape, .{})) return .cancel_external_edit;
            } else if (k.matches(K.escape, .{})) {
                const changed = !std.mem.eql(u8, e.input.text(), e.original);
                const ask = "unsaved text: press esc again to discard, ctrl+s to save";
                closeOrAsk(s, changed, ask, .{});
            } else if (save) {
                return submit(s);
            } else if (k.matches('o', .{ .ctrl = true })) {
                e.back_here = true;
                return .open_editor;
            } else {
                s.discard_armed = false;
                _ = try e.input.key(gpa, a, k);
            }
        },
        .menu => |*mn| {
            const n: i32 = @intCast(mn.options.len);
            if (k.matches(K.escape, .{}) or k.matches('q', .{})) {
                s.closeModal();
            } else if (k.matches(K.down, .{}) or k.matches('j', .{}) or k.matches(K.tab, .{})) {
                mn.selected = @intCast(@mod(@as(i32, mn.selected) + 1, n));
            } else if (k.matches(K.up, .{}) or k.matches('k', .{}) or
                k.matches(K.tab, .{ .shift = true }))
            {
                mn.selected = @intCast(@mod(@as(i32, mn.selected) - 1, n));
            } else if (k.matches(K.enter, .{}) or k.matches(K.space, .{})) {
                return submit(s);
            } else if (letterOf(k)) |l| {
                // Jump to the next option starting with the letter; q, j
                // and k keep closing and moving.
                if (nextStarting(mn.options, mn.selected, l)) |idx| mn.selected = @intCast(idx);
            }
        },
        .form => |*fm| return fm.key(s, k, save),
        .milestone_form => |*fm| return fm.key(s, k, save),
        .sync_panel => |*p| return syncPanelKey(s, p, k),
        .mirror_setup => |*p| return mirror_setup.key(s, p, k),
        .picker => |*p| return pickerKey(s, p, k, save),
        .confirm => |*c| {
            const n: i32 = @intCast(c.choices.len);
            if (k.matches(K.escape, .{}) or k.matches('q', .{})) {
                s.closeModal();
            } else if (k.matches(K.right, .{}) or k.matches(K.tab, .{}) or k.matches('l', .{})) {
                c.selected = @intCast(@mod(@as(i32, c.selected) + 1, n));
            } else if (k.matches(
                K.left,
                .{},
            ) or k.matches(K.tab, .{ .shift = true }) or k.matches('h', .{})) {
                c.selected = @intCast(@mod(@as(i32, c.selected) - 1, n));
            } else if (k.matches(K.enter, .{}) or k.matches(K.space, .{})) {
                return submit(s);
            } else if (letterOf(k)) |l| {
                // The first letter of an answer picks it, unless it is the
                // opening key's or another answer starts with it too.
                if (c.opener) |o| if (sameLetter(o, l)) return .none;
                const idx = nextStarting(c.choices, c.choices.len - 1, l) orelse return .none;
                if (nextStarting(c.choices, idx, l).? != idx) return .none;
                c.selected = @intCast(idx);
                return submit(s);
            }
        },
    }
    return .none;
}

fn helpKey(s: *AppState, h: *Help, k: vaxis.Key) void {
    const page: i32 = @max(h.rows -| 1, 1);
    const all: i32 = help_lines.len;
    const by: i32 = if (k.matches(K.down, .{}) or k.matches('j', .{}))
        1
    else if (k.matches(K.up, .{}) or k.matches('k', .{}))
        -1
    else if (k.matches(K.page_down, .{}) or k.matches(K.space, .{}))
        page
    else if (k.matches(K.page_up, .{}))
        -page
    else if (k.matches('g', .{}) or k.matches(K.home, .{}))
        -all
    else if (k.matches('G', .{}) or k.matches(K.end, .{}))
        all
    else {
        if (k.matches(K.escape, .{}) or k.matches('q', .{}) or k.matches('?', .{}) or
            k.matches(K.enter, .{}) or k.matches(K.f1, .{})) s.closeModal();
        return;
    };
    // Drawing keeps it within the lines.
    h.scroll = @intCast(std.math.clamp(@as(i32, h.scroll) + by, 0, all));
}

fn pickerKey(s: *AppState, p: *Picker, k: vaxis.Key, save: bool) Allocator.Error!Action {
    if (k.matches(K.escape, .{})) {
        if (p.filter.text().len > 0) {
            p.filter.clear();
            p.selected = 0;
        } else closePicker(s, p);
        return .none;
    }
    s.discard_armed = false;
    const a = s.input_arena.allocator();
    const shown = try p.shown(a);
    const last: i64 = @max(@as(i64, @intCast(shown.len)) - 1, 0);
    const ctrl: K.Modifiers = .{ .ctrl = true };
    const by: ?i64 = if (k.matches(K.down, .{}) or k.matches('n', ctrl) or k.matches('j', ctrl))
        1
    else if (k.matches(K.up, .{}) or k.matches('p', ctrl) or k.matches('k', ctrl))
        -1
    else if (k.matches(K.page_down, .{}))
        10
    else if (k.matches(K.page_up, .{}))
        -10
    else
        null;
    if (by) |b| {
        p.selected = @intCast(std.math.clamp(@as(i64, p.selected) + b, 0, last));
    } else if (p.multi and (k.matches(K.tab, .{}) or k.matches(K.tab, .{ .shift = true }))) {
        if (p.selected < shown.len) {
            const it = &p.items[shown[p.selected]];
            if (!it.disabled) it.marked = !it.marked;
            if (k.matches(K.tab, .{})) p.selected = @intCast(@min(@as(i64, p.selected) + 1, last));
        }
    } else if (k.matches(K.enter, .{}) or save) {
        return submit(s);
    } else {
        // Moving the cursor keeps the row; new text starts over.
        const before = try a.dupe(u8, p.filter.text());
        _ = try p.filter.key(s.gpa, a, k);
        if (!std.mem.eql(u8, before, p.filter.text())) p.selected = 0;
    }
    return .none;
}

/// Closing with something to lose asks once.
fn closeOrAsk(s: *AppState, losing: bool, comptime format: []const u8, args: anytype) void {
    if (losing and !s.discard_armed) {
        s.discard_armed = true;
        s.fail(format, args);
    } else s.closeModal();
}

/// Marks are a choice made: closing asks once before dropping them.
fn closePicker(s: *AppState, p: *const Picker) void {
    const marked = p.marked();
    closeOrAsk(s, marked > 0, "{d} marked: press esc again to drop them", .{marked});
}

/// The first character a key types, if it types one.
fn letterOf(k: vaxis.Key) ?u21 {
    return firstCodepoint(k.text orelse return null);
}

fn firstCodepoint(t: []const u8) ?u21 {
    if (t.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(t[0]) catch return null;
    if (n > t.len) return null;
    return std.unicode.utf8Decode(t[0..n]) catch null;
}

/// Letters equal ignoring ASCII case; others only when they are the same.
fn sameLetter(a: u21, b: u21) bool {
    if (a < 0x80 and b < 0x80) return std.ascii.toLower(
        @intCast(a),
    ) == std.ascii.toLower(@intCast(b));
    return a == b;
}

/// The next item after `from`, going round, whose label starts with the
/// letter `l`: `from` itself when it is the only one.
fn nextStarting(items: anytype, from: usize, l: u21) ?usize {
    for (1..items.len + 1) |step| {
        const idx = (from + step) % items.len;
        if (sameLetter(firstCodepoint(items[idx].label) orelse continue, l)) return idx;
    }
    return null;
}

/// After a key: a confirm it opened notes the key's letter.
pub fn noteOpener(s: *AppState, had_confirm: bool, k: vaxis.Key) void {
    if (had_confirm) return;
    const m = &(s.modal orelse return);
    if (m.* == .confirm) m.confirm.opener = letterOf(k);
}

/// Pasted text goes into the focused text box, whatever it holds; menus,
/// the help and a form's option fields take none of it.
fn pasteKey(s: *AppState, m: *Modal, k: vaxis.Key) Allocator.Error!void {
    const ta: *TextArea = switch (m.*) {
        .prompt => |*p| &p.input,
        .editor => |*e| if (e.waiting) return else &e.input,
        .form => |*fm| fm.textArea(fm.focus) orelse return,
        .milestone_form => |*fm| fm.textArea(fm.focus),
        .picker => |*p| &p.filter,
        .menu, .help, .confirm, .sync_panel, .mirror_setup => return,
    };
    s.discard_armed = false;
    try ta.pasteKey(s.gpa, k);
}

// Answers into actions.

/// The issue changed since the dialog opened (`AppState.modalStale`):
/// what it showed as unchanged may not be any more. Once the user has
/// been told, saving again replaces what is there now.
pub fn rebase(s: *AppState) void {
    const m = &(s.modal orelse return);
    switch (m.*) {
        // Any answer is a change now.
        .prompt => |*p| p.original = null,
        .menu => |*mn| for (mn.options) |*o| {
            o.current = false;
        },
        .editor => |*e| if (e.purpose == .description) {
            const i = s.snap.find(e.purpose.description.slice()) orelse return;
            e.original = dupe(s, s.snap.issues[i].description);
        },
        // An answer that writes a milestone expects the tip shown now.
        .confirm => |*c| for (c.choices) |*ch| if (ch.action == .edit_milestone) {
            const em = &ch.action.edit_milestone;
            if (s.snap.findMilestone(em.id.slice())) |n| em.edit.expect = s.snap.milestones[n].tip;
        },
        .form, .help, .picker, .sync_panel, .mirror_setup => {},
        .milestone_form => |*f| if (f.editing) |*e| {
            if (s.snap.findMilestone(e.id.slice())) |n| e.tip = s.snap.milestones[n].tip;
        },
    }
    if (m.* == .prompt and m.prompt.purpose == .milestone) {
        const mp = &m.prompt.purpose.milestone;
        if (s.snap.findMilestone(mp.id.slice())) |n| mp.tip = s.snap.milestones[n].tip;
    }
}

/// The user's editor is done with the open `Editor`'s text. Saved, it is
/// submitted, and stays open here when that fails; failed, it is edited
/// here instead.
pub fn editedElsewhere(s: *AppState, result: EditorResult) Allocator.Error!Action {
    const m = &(s.modal orelse return .none);
    if (m.* != .editor or !m.editor.waiting) return .none;
    const e = &m.editor;
    e.waiting = false;
    switch (result) {
        .saved => |t| {
            // A verdict needs no words.
            if (std.mem.eql(u8, t, e.original) and e.purpose != .review) return unchanged(s);
            try e.input.set(s.gpa, t);
            return submit(s);
        },
        .cancelled => {
            // Sent from the dialog: back to it, with its text.
            if (e.back_here) return s.noted("not saved in your editor: edit it here", .{});
            s.closeModal();
            return s.noted("cancelled", .{});
        },
        .failed => |why| return s.failed("{s}: edit it here", .{why}),
    }
}

fn submit(s: *AppState) Action {
    const m = &s.modal.?;
    if (s.modalStale()) {
        const id = m.issue().?;
        s.rebaseModal();
        return s.failed(
            "#{s} changed meanwhile: save again to replace it with yours",
            .{shortId(id.slice())},
        );
    }
    if (milestoneStale(s)) |name| {
        rebase(s);
        return s.failed(
            "milestone {s} changed meanwhile: save again to replace it with yours",
            .{name},
        );
    }
    switch (m.*) {
        .help => return .none,
        .form => |*fm| return fm.submit(s),
        .milestone_form => |*fm| return fm.submit(s),
        .confirm => |*c| {
            const act = c.choices[c.selected].action;
            if (act == .none) s.closeModal();
            return act;
        },
        .picker => |*p| return pickerSubmit(s, p),
        .sync_panel => |*p| return syncPanelOpen(s, p),
        .mirror_setup => |*p| return mirror_setup.open(s, p),
        .editor => |*e| {
            const t = e.input.text();
            switch (e.purpose) {
                .description => |id| {
                    if (std.mem.eql(u8, t, e.original)) return unchanged(s);
                    return .{ .edit = .{ .id = id, .spec = .{ .description = t } } };
                },
                .comment => |id| {
                    if (std.mem.trim(u8, t, " \t\n").len == 0) {
                        return s.failed("a comment needs some text", .{});
                    }
                    return .{ .comment = .{ .id = id, .text = t } };
                },
                .draft, .reply => {
                    if (std.mem.trim(u8, t, " \t\n").len == 0) {
                        return s.failed("a comment needs some text", .{});
                    }
                    if (std.mem.eql(u8, t, e.original)) return unchanged(s);
                    return if (e.purpose == .draft)
                        .{ .draft_comment = .{ .to = e.purpose.draft, .text = t } }
                    else
                        .{ .reply = .{
                            .id = e.purpose.reply.id,
                            .to = e.purpose.reply.to,
                            .text = t,
                        } };
                },
                .review => |r| return .{ .review = .{ .of = r, .text = t } },
                else => unreachable,
            }
        },
        .menu => |*mn| return menuSubmit(s, mn),
        .prompt => |*p| return promptSubmit(s, p),
    }
}

fn menuSubmit(s: *AppState, mn: *Menu) Action {
    const o = mn.options[mn.selected];
    if (o.disabled and mn.purpose == .mirror)
        return s.failed("{s}: a forge already", .{o.label});
    if (o.disabled and mn.purpose != .templates)
        return s.failed("{s}: reopen it first to add open work", .{o.label});
    switch (mn.purpose) {
        .mirror => |mp| return mirror_setup.menuSubmit(s, mp, o),
        .stage_milestone => |id| {
            const link: draft_mod.Link = switch (linkOf(o.value)) {
                .none => .none,
                .inherit => .inherit,
                .id => |v| .{ .id = .of(v) },
            };
            return .{ .stage = .{ .milestone = .{ .id = id, .link = link } } };
        },
        .stage_unblock => |id| return .{
            .stage = .{ .remove_blocker = .{ .id = id, .blocker = .of(o.value) } },
        },
        .milestone_block => |id| return .{
            .edit_milestone = .{ .id = id, .edit = .{ .block = .of(o.value) } },
        },
        .milestone_unblock => |id| return .{
            .edit_milestone = .{ .id = id, .edit = .{ .unblock = .of(o.value) } },
        },
        .pane_pick => {
            const v = &s.milestone;
            v.other = if (std.mem.eql(u8, o.value, link_none)) .none else .{ .id = .of(o.value) };
            v.split = true;
            v.pane = 1;
            v.panes[1] = .{};
        },
        .milestones => {
            s.searchBox().set(s.gpa, o.value) catch return s.failed("out of memory", .{});
            s.closeModal();
            s.filterChanged();
            return .none;
        },
        .sort => {
            if (std.mem.eql(u8, o.value, then_value)) {
                openThenSort(s);
                return .none;
            }
            toggleSort(s.issueQuery(), filter.SortKey, o.value);
        },
        .then_sort => toggleThen(s.issueQuery(), std.meta.stringToEnum(filter.SortKey, o.value)),
        .milestone_sort => {
            toggleSort(&s.ms_query, milestone_filter.SortKey, o.value);
            s.milestones.follow = true;
        },
        .templates => {
            if (o.disabled) return s.failed("no views of yours to save yet: V saves one", .{});
            if (std.mem.eql(u8, o.value, "save")) {
                openPrompt(
                    s,
                    "Save these views as a template",
                    "a name; the template keeps every view of yours, with its key",
                    "",
                    .template_name,
                    true,
                );
                return .none;
            }
            const name = o.value["load:".len..];
            if (std.mem.startsWith(u8, o.value, "load:"))
                return .{ .load_template = .{ .name = name } };
            openConfirm(s, "Delete this template", &.{
                s.fmtInput("{s} goes, for good.", .{name}),
                "Views loaded from it stay as they are.",
            }, &.{
                .{ .label = "Keep it", .action = .none },
                .{ .label = "Delete", .action = .{ .delete_template = dupe(s, name) } },
            });
            return .none;
        },
        .copy => @import("copy.zig").chosen(s, o),
        .diff_revision => diff_view.chooseRevision(s, o.value),
        .thread => |t| {
            if (std.mem.eql(u8, o.value, "answer")) return openEditor(
                s,
                .{ .reply = .{ .id = t.id, .to = t.comment } },
                "",
                "Answer on #{s}",
                .{shortId(t.id.slice())},
            );
            return .{ .resolve_thread = .{
                .id = t.id,
                .comment = t.comment,
                .resolved = std.mem.eql(u8, o.value, "resolve"),
            } };
        },
        .merge => |id| {
            confirmMerge(s, id, issuez.patch_merge.Strategy.parse(o.value).?) catch
                s.fail("out of memory", .{});
            return .none;
        },
        .verdict => |v| {
            const verdict = review_fmt.Verdict.parse(o.value).?;
            return openEditor(
                s,
                .{ .review = .{ .id = v.id, .verdict = verdict, .revision = v.revision } },
                "",
                "{s} #{s}: what to say, if anything",
                .{ switch (verdict) {
                    .approve => "Approve",
                    .request_changes => "Request changes on",
                    .comment => "Comment on",
                }, shortId(v.id.slice()) },
            );
        },
        .context => |at| @import("context_menu.zig").chosen(s, at, o),
        .theme => s.chooseTheme(std.meta.stringToEnum(user_state.Theme, o.value).?),
        .view_key => |name| return .{ .save_view = .{
            .slot = custom_view.slotOf(o.value[0]).?,
            .name = name,
        } },
        .field => |fp| {
            if (o.current) return unchanged(s);
            if (o.other) {
                openPrompt(
                    s,
                    "Milestone",
                    "a milestone name, kept as text if no open milestone has it",
                    "",
                    mn.purpose,
                    true,
                );
                return .none;
            }
            return switch (fp.field) {
                .state => .{ .state = .{ .id = fp.id, .state = o.value } },
                .workflow => .{
                    .edit = .{ .id = fp.id, .spec = .{ .workflow = .fromInput(o.value) } },
                },
                .priority => .{ .edit = .{ .id = fp.id, .spec = .{
                    .priority = if (core.Priority.parse(o.value)) |p| .{ .set = p } else .clear,
                } } },
                .milestone => .{ .milestone_link = .{ .id = fp.id, .link = linkOf(o.value) } },
                else => unreachable,
            };
        },
        else => unreachable,
    }
    s.closeModal();
    return .none;
}

fn promptSubmit(s: *AppState, p: *Prompt) Action {
    const t = std.mem.trim(u8, p.input.text(), " \t");
    if (p.original) |o| {
        if (std.mem.eql(u8, t, std.mem.trim(u8, o, " \t"))) return unchanged(s);
    }
    switch (p.purpose) {
        .title => |id| {
            if (t.len == 0) return s.failed("the title can't be empty", .{});
            return .{ .edit = .{ .id = id, .spec = .{ .title = t } } };
        },
        .field => |fp| return fieldAction(s, s.modalArena(), fp.id, fp.field, t),
        .stage_date => |sd| {
            const d: ?Date = if (t.len == 0) null else dateOrFail(s, t) orelse return .none;
            const i = s.snap.find(sd.id.slice()) orelse return .none;
            const cur = @import("timeline_view.zig").datesOf(s, i);
            const start = if (sd.start) d else cur.start;
            const due = if (sd.start) cur.due else d;
            if (start != null and due != null and start.?.order(due.?) == .gt) {
                return s.failed("the start can't be after the due date", .{});
            }
            // Only the date typed: the other stays what it is when applied.
            return .{ .stage = .{
                .dates = if (sd.start) .{ .id = sd.id, .start = d } else .{ .id = sd.id, .due = d },
            } };
        },
        .new_patch => |new| {
            if (t.len == 0) return s.failed("a patch needs a title", .{});
            var named = new;
            named.title = t;
            return .{ .create_patch = named };
        },
        .stage_ms_due => |id| {
            const d: ?Date = if (t.len == 0) null else dateOrFail(s, t) orelse return .none;
            return .{ .stage = .{ .milestone_due = .{ .id = id, .due = d } } };
        },
        .stage_estimate => |id| {
            const m: ?u32 = if (t.len == 0) null else durationOrFail(s, t) orelse return .none;
            return .{ .stage = .{ .estimate = .{ .id = id, .minutes = m } } };
        },
        .quick_add => |scope| {
            if (t.len == 0) {
                s.closeModal();
                return .none;
            }
            return .{ .quick_create = .{
                .title = t,
                .milestone_id = if (scope == .id) dupe(s, scope.id.slice()) else null,
            } };
        },
        .token => {
            if (t.len == 0 or std.mem.findAny(u8, t, " \t") != null)
                return s.failed("a token is one word", .{});
            return .{ .sign_in = t };
        },
        .mirror => |mp| return mirror_setup.promptSubmit(s, mp, t),
        .import_source => {
            const a = s.input_arena.allocator();
            _ = @import("import_job.zig").parseSource(a, t) catch return s.failed(
                "the repository's URL, or github:owner/repo, forgejo:owner/repo, " ++
                    "gitea:owner/repo, with another instance before the owner",
                .{},
            );
            return .{ .import_plan = t };
        },
        .template_name => {
            if (!custom_view.validName(t)) return s.failed(
                "a template's name is one line of at most {d} bytes",
                .{custom_view.max_name},
            );
            return .{ .save_template = .{ .name = t } };
        },
        .view_name => {
            if (!custom_view.validName(t)) return s.failed(
                "a view's name is one line of at most {d} bytes",
                .{custom_view.max_name},
            );
            openViewKeys(s, t);
            return .none;
        },
        .milestone => |mp| {
            var edit: store.MilestoneEdit = .{ .expect = mp.tip };
            switch (mp.what) {
                .name => {
                    if (!validName(s, t)) return .none;
                    edit.name = t;
                },
                .due => edit.due = dateValue(s, t) orelse return .none,
            }
            return .{ .edit_milestone = .{ .id = mp.id, .edit = edit } };
        },
        else => unreachable,
    }
}

/// What `Catalog` takes as a name, checked first to say why.
fn validName(s: *AppState, t: []const u8) bool {
    if (t.len == 0) {
        s.fail("a milestone needs a name", .{});
        return false;
    }
    if (t.len > 256 or std.mem.findAny(u8, t, "\r\n") != null) {
        s.fail("a milestone name is one line of at most 256 bytes", .{});
        return false;
    }
    return true;
}

/// The name of the milestone the open dialog edits, when it changed
/// since the dialog opened.
fn milestoneStale(s: *AppState) ?[]const u8 {
    const m = &(s.modal orelse return null);
    const mt: struct { Id, issuez.engine.Oid } = switch (m.*) {
        .prompt => |*p| if (p.purpose == .milestone) .{
            p.purpose.milestone.id,
            p.purpose.milestone.tip,
        } else return null,
        .milestone_form => |*f| if (f.editing) |e| .{ e.id, e.tip } else return null,
        else => return null,
    };
    const n = s.snap.findMilestone(mt[0].slice()) orelse return null;
    const now = s.snap.milestones[n];
    if (now.tip.eql(mt[1])) return null;
    return now.name;
}

fn fieldAction(s: *AppState, a: Allocator, id: Id, field: Field, t: []const u8) Action {
    const edit = struct {
        fn f(i: Id, spec: issuez.engine.EditSpec) Action {
            return .{ .edit = .{ .id = i, .spec = spec } };
        }
    }.f;
    switch (field) {
        .assignee => {
            if (t.len == 0) return edit(id, .{ .set_assignees = &.{} });
            const one = fields_fmt.Assignee.parse(t) orelse {
                return s.failed("'{s}' isn't an email", .{t});
            };
            const list = a.dupe(fields_fmt.Assignee, &.{one}) catch return .none;
            return edit(id, .{ .set_assignees = list });
        },
        .reviewers => {
            const i = s.snap.find(id.slice()) orelse return .none;
            const had = (s.snap.issues[i].patch orelse return .none).reviewers;
            const want = splitLabels(a, t) catch return .none;
            var add: std.ArrayList(fields_fmt.Assignee) = .empty;
            var remove: std.ArrayList([]const u8) = .empty;
            for (want) |email| {
                const one = fields_fmt.Assignee.parse(email) orelse
                    return s.failed("'{s}' isn't an email", .{email});
                const known = for (had) |h| {
                    if (std.ascii.eqlIgnoreCase(h.email, one.email)) break true;
                } else false;
                if (!known) add.append(a, one) catch return .none;
            }
            for (had) |h| {
                for (want) |email| {
                    if (std.ascii.eqlIgnoreCase(h.email, email)) break;
                } else remove.append(a, h.email) catch return .none;
            }
            return edit(id, .{ .patch = .{
                .add_reviewers = add.items,
                .remove_reviewers = remove.items,
            } });
        },
        .labels => return edit(id, .{ .set_labels = splitLabels(a, t) catch return .none }),
        .milestone => return .{ .milestone = .{ .id = id, .name = t } },
        .parent => {
            if (t.len == 0) return edit(id, .{ .parent = .clear });
            const p = resolve(s, t) orelse return .none;
            return edit(id, .{ .parent = .{ .set = p } });
        },
        .blocked_by => {
            var ids: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, t, " ,\t");
            while (it.next()) |prefix| {
                const b = resolve(s, std.mem.trimStart(u8, prefix, "#")) orelse return .none;
                ids.append(a, b) catch return .none;
            }
            return edit(id, .{ .set_blocked_by = ids.items });
        },
        .start, .due => {
            const value = dateValue(s, t) orelse return .none;
            return edit(
                id,
                if (field == .start) .{ .start_date = value } else .{ .due_date = value },
            );
        },
        .estimate => {
            if (t.len == 0) return edit(id, .{ .estimate_minutes = .clear });
            const m = durationOrFail(s, t) orelse return .none;
            return edit(id, .{ .estimate_minutes = .{ .set = m } });
        },
        .refs => {
            var refs: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, t, " \t");
            while (it.next()) |r| {
                const ok = fields_fmt.isRefName(r) and std.mem.findScalar(u8, r, ',') == null;
                if (!ok) return s.failed("'{s}' isn't a branch or tag name", .{r});
                refs.append(a, r) catch return .none;
            }
            // The first is the only one, then the rest added: exactly these.
            if (refs.items.len == 0) return edit(id, .{ .ref = .clear });
            return edit(id, .{ .ref = .{ .set = refs.items[0] }, .add_refs = refs.items[1..] });
        },
        .state, .workflow, .priority => unreachable,
    }
}

/// A typed date as an edit: empty clears it. Null, with a failure shown,
/// when it isn't one.
fn dateValue(s: *AppState, t: []const u8) ?issuez.engine.EditSpec.DateEdit {
    if (t.len == 0) return .clear;
    return .{ .set = dateOrFail(s, t) orelse return null };
}

/// A typed date; null, with a failure shown, when it isn't one.
fn dateOrFail(s: *AppState, t: []const u8) ?Date {
    return dates.parse(t, s.today, s.snap.settings.work_days) orelse {
        s.fail("'{s}' isn't a date like 2026-12-31, +3d or fri", .{t});
        return null;
    };
}

/// A typed duration in minutes; null, with a failure shown, when it
/// isn't one.
fn durationOrFail(s: *AppState, t: []const u8) ?u32 {
    return fields_fmt.parseDuration(t) orelse {
        s.fail("'{s}' isn't a duration like 90m, 2h or 1h30m", .{t});
        return null;
    };
}

fn splitLabels(a: Allocator, t: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, t, ',');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t");
        if (l.len > 0) try out.append(a, l);
    }
    return out.items;
}

/// An issue's full ID from a prefix, or a failure in the status line. In
/// the modal arena: the action outlives the snapshot its write replaces.
fn resolve(s: *AppState, prefix: []const u8) ?[]const u8 {
    const p = std.mem.trimStart(u8, prefix, "#");
    switch (s.snap.resolve(p)) {
        .one => |i| return s.modalArena().dupe(u8, s.snap.issues[i].id) catch {
            s.fail("out of memory", .{});
            return null;
        },
        .none => s.fail("no issue '{s}'", .{p}),
        .many => s.fail("'{s}' matches more than one issue; give more of the ID", .{p}),
    }
    return null;
}

// Drawing.

fn buttons(f: ui.Frame, win: ui.Window, row: u16, ok: []const u8) Allocator.Error!void {
    const ow = win.gwidth(ok) + 2;
    const cancel = "Cancel  esc";
    const cw = win.gwidth(cancel) + 2;
    var x = win.width -| (ow + cw + 1);
    x += try ui.button(f, win, x, row, cancel, .{ .modal = .cancel }, ui.buttonStyle(false));
    x += 1;
    _ = try ui.button(f, win, x, row, ok, .{ .modal = .ok }, ui.buttonStyle(true));
}

fn drawPrompt(s: *AppState, f: ui.Frame, win: ui.Window, p: *Prompt) Allocator.Error!void {
    const box = ui.centered(win, 72, 7);
    const inner = ui.panel(box, p.title, .{ .bg = palette.panel_bg });
    const input = inner.child(.{ .x_off = 1, .y_off = 1, .width = inner.width -| 2, .height = 1 });
    if (p.secret) {
        input.fill(.{ .style = .{ .bg = palette.input_bg } });
        const n = @min(p.input.text().len, input.width -| 1);
        const dots = try f.arena.alloc(u8, n * "•".len);
        for (0..n) |k| @memcpy(dots[k * "•".len ..][0.."•".len], "•");
        _ = ui.text(input, 0, 0, dots, .{ .bg = palette.input_bg });
    } else try p.input.draw(f.arena, input, .{ .bg = palette.input_bg }, true, "");
    try f.hit(input, .{ .modal = .{ .field = 0 } });
    const typed = std.mem.trim(u8, p.input.text(), " \t");
    const bg = palette.panel_bg;
    const note: []const u8, const style: ui.Style = if (!p.date or typed.len == 0)
        .{ p.hint, .{ .fg = palette.muted, .bg = bg, .italic = true } }
    else if (dates.parse(typed, s.today, s.snap.settings.work_days)) |d|
        .{ f.fmt("→ {f}, {s}", .{ d, d.weekday().short() }), .{ .fg = palette.ok, .bg = bg } }
    else
        .{ "not a date yet", .{ .fg = palette.err, .bg = bg, .italic = true } };
    _ = ui.text(inner, 1, 2, note, style);
    try buttons(f, inner, inner.height -| 1, "Save  ⏎");
}

fn drawEditor(f: ui.Frame, win: ui.Window, e: *Editor) Allocator.Error!void {
    if (e.waiting) {
        const box = ui.centered(win, 72, 7);
        const inner = ui.panel(box, e.title, .{ .bg = palette.panel_bg });
        const bg = palette.panel_bg;
        _ = ui.text(inner, 1, 1, "Waiting for your editor", .{ .bg = bg });
        const hint = "Save and close it there, or close it without saving to cancel.";
        _ = ui.text(inner, 1, 2, hint, .{
            .fg = palette.muted,
            .bg = bg,
            .italic = true,
        });
        const cancel = "Cancel  esc";
        const x = inner.width -| (inner.gwidth(cancel) + 3);
        const style = ui.buttonStyle(false);
        _ = try ui.button(f, inner, x, inner.height -| 1, cancel, .{ .modal = .cancel }, style);
        return;
    }
    const box = ui.centered(win, 100, win.height -| 4);
    const inner = ui.panel(box, e.title, .{ .bg = palette.panel_bg });
    const input = inner.child(
        .{ .x_off = 1, .y_off = 1, .width = inner.width -| 2, .height = inner.height -| 3 },
    );
    try e.input.draw(
        f.arena,
        input,
        .{ .bg = palette.input_bg },
        true,
        "Write here. Enter starts a new line.",
    );
    try f.hit(input, .{ .modal = .{ .field = 0 } });
    try buttons(f, inner, inner.height -| 1, "Save  ctrl+s");
}

/// A `w` by `h` box at the screen cell `col`, `row`: below and right of
/// it, else above or left, inside `win`.
fn near(win: ui.Window, col: i32, row: i32, w: u16, h: u16) ui.Window {
    const x0: i32 = col - win.x_off;
    const y0: i32 = row - win.y_off;
    const x = std.math.clamp(x0, 0, @max(@as(i32, win.width) - w, 0));
    const below = y0 + 1;
    const y = if (below + h <= win.height) below else @max(y0 - h, 0);
    return win.child(.{ .x_off = @intCast(x), .y_off = @intCast(y), .width = w, .height = h });
}

fn drawMenu(f: ui.Frame, win: ui.Window, m: *Menu) Allocator.Error!void {
    var w: u16 = @intCast(@min(win.gwidth(m.title) + 6, 60));
    for (m.options) |o| w = @max(w, @as(u16, @intCast(@min(win.gwidth(o.label) + 8, 60))));
    const h: u16 = @intCast(@min(m.options.len + 2, win.height -| 2));
    const box = if (m.at) |at| near(win, at.col, at.row, w, h) else ui.centered(win, w, h);
    const inner = ui.panel(box, m.title, .{ .bg = palette.panel_bg });
    const rows = inner.height;
    if (m.selected < m.scroll) m.scroll = m.selected;
    if (m.selected >= m.scroll + rows) m.scroll = m.selected - rows + 1;
    var y: u16 = 0;
    while (y < rows and m.scroll + y < m.options.len) : (y += 1) {
        const n = m.scroll + y;
        const o = m.options[n];
        const row = inner.child(.{ .y_off = y, .height = 1 });
        const sel = n == m.selected;
        const bg: vaxis.Color = if (sel) palette.accent_bg else palette.panel_bg;
        row.fill(.{ .style = .{ .bg = bg } });
        _ = ui.text(row, 1, 0, if (o.current) "●" else " ", .{ .fg = palette.accent, .bg = bg });
        _ = ui.text(
            row,
            3,
            0,
            o.label,
            .{
                .bg = bg,
                .bold = sel and !o.disabled,
                .italic = o.other,
                .fg = if (o.disabled) palette.faint else .default,
            },
        );
        try f.hit(row, .{ .modal = .{ .choice = n } });
    }
}

fn syncPanelKey(s: *AppState, p: *SyncPanel, k: vaxis.Key) Action {
    if (k.matches(K.escape, .{}) or k.matches('q', .{}) or k.matches('Y', .{})) {
        s.closeModal();
        return .none;
    }
    if (k.matches(K.down, .{}) or k.matches('j', .{}) or k.matches(K.tab, .{})) {
        p.step(1);
    } else if (k.matches(
        K.up,
        .{},
    ) or k.matches('k', .{}) or k.matches(K.tab, .{ .shift = true })) {
        p.step(-1);
    } else if (k.matches(K.enter, .{})) {
        return syncPanelOpen(s, p);
    } else if (k.matches('y', .{})) {
        return .{ .sync = .sync };
    } else if (k.matches('f', .{})) {
        return .{ .sync = .merge };
    } else if (k.matches('p', .{})) {
        return .{ .sync = .push };
    } else if (k.matches('m', .{})) {
        if (!p.mirrors) return s.noted("no mirrors: F adds a forge", .{});
        return .mirror_run;
    } else if (k.matches('F', .{})) {
        return .{ .mirror_setup = .open };
    } else if (k.matches(K.left, .{}) or k.matches(K.right, .{})) {
        return nextRemote(s, p, if (k.matches(K.left, .{})) -1 else 1);
    } else if (k.matches('a', .{}) or k.matches('l', .{})) {
        if (p.selected >= p.rows.len) return .none;
        const row = p.rows[p.selected];
        if (row != .quarantined) return s.noted("select a quarantined issue first", .{});
        const q = row.quarantined;
        const accept = k.matches('a', .{});
        const lines: []const []const u8 = if (accept) &.{
            "The remote's version replaces yours here.",
            "Yours is kept in refs/issuez-sync/<remote>/replaced/, nothing is lost.",
        } else &.{
            "Yours stays. A rewritten remote becomes the new baseline, so the",
            "next sync pushes yours; other refusals stop being reported.",
        };
        openConfirm(s, s.fmtInput(
            "{s} {s}?",
            .{
                if (accept) "Accept the remote version of" else "Keep the local version of",
                q.label,
            },
        ), lines, &.{
            .{
                .label = if (accept) "Accept remote" else "Keep local",
                .action = .{
                    .resolve = .{ .id = q.id, .how = if (accept) .accept_remote else .keep_local },
                },
            },
            .{ .label = "Cancel", .action = .open_sync_panel },
        });
    }
    return .none;
}

fn nextRemote(s: *AppState, p: *SyncPanel, by: i32) Action {
    const names = s.snap.remote.remotes;
    if (names.len < 2) return .none;
    var at: usize = 0;
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, p.remote)) {
        at = i;
    };
    const next: usize = @intCast(@mod(@as(i64, @intCast(at)) + by, @as(i64, @intCast(names.len))));
    return .{ .choose_remote = dupe(s, names[next]) };
}

/// Enter on a row: the issue it is about.
fn syncPanelOpen(s: *AppState, p: *SyncPanel) Action {
    if (p.selected >= p.rows.len) return .none;
    const id: Id, const field: ?Field = switch (p.rows[p.selected]) {
        .unpushed => |u| if (u.milestone) return .none else .{ u.id, null },
        .quarantined => |q| if (!q.local) {
            return s.noted("only on the remote: accept it (a) to see it here", .{});
        } else if (q.milestone) {
            if (s.snap.findMilestone(q.id.slice()) == null) return .none;
            s.closeModal();
            s.openMilestone(.{ .id = q.id });
            return .none;
        } else .{ q.id, null },
        .conflict => |c| .{ c.id, c.field },
        .heading, .empty, .mirror => return .none,
    };
    if (s.snap.find(id.slice()) == null) return .none;
    s.closeModal();
    s.openIssue(id.slice());
    // Not when the timeline's draft held the user back.
    if (s.view != .detail) return .none;
    if (field) |fl| @import("detail_view.zig").focusField(s, fl);
    return .none;
}

fn drawSyncPanel(s: *AppState, f: ui.Frame, win: ui.Window, p: *SyncPanel) Allocator.Error!void {
    const box = ui.centered(win, @min(win.width -| 4, 104), win.height -| 2);
    const inner = ui.panel(box, "Sync", .{ .bg = palette.panel_bg });
    const bg = palette.panel_bg;
    const mt: ui.Style = .{ .fg = palette.muted, .bg = bg };
    // The remote, and the last sync.
    var l: ui.Line = .{ .f = f, .win = inner, .x = 1 };
    const off = ui.buttonStyle(false);
    const choose = s.snap.remote.remotes.len > 1;
    l.text("Remote ", mt);
    if (choose) try l.button("◂", .option(0, 0), off);
    l.x += 1;
    l.word(p.remote, .{ .fg = palette.accent, .bg = bg, .bold = true });
    if (choose) try l.button("▸", .option(0, 1), off);
    l.x += 2;
    l.text(p.url, mt);
    const last = if (s.sync.running) |kind|
        f.fmt(
            "{s} running: {s}…",
            .{ kind.label(), if (s.sync.phase) |ph| @tagName(ph) else "starting" },
        )
    else if (s.sync.last) |*synced| blk: {
        var buf: [512]u8 = undefined;
        break :blk f.fmt(
            "{s}, {s}",
            .{ @import("sync_job.zig").report(&buf, synced), ui.ago(f, s.sync.last_at) },
        );
    } else "not synced in this session";
    _ = ui.text(inner, 1, 1, "Last   ", mt);
    _ = ui.text(
        inner,
        8,
        1,
        last,
        .{
            .fg = if (s.sync.last != null and !s.sync.last.?.ok) palette.err else .default,
            .bg = bg,
        },
    );
    if (p.problem.len > 0) _ = ui.text(inner, 8, 2, p.problem, .{ .fg = palette.err, .bg = bg });

    const rows_h: u16 = inner.height -| 5;
    ui.keepInView(&p.scroll, p.selected, rows_h);
    var y: u16 = 0;
    while (y < rows_h and p.scroll + y < p.rows.len) : (y += 1) {
        const n = p.scroll + y;
        const row = inner.child(.{ .y_off = 3 + y, .height = 1 });
        const sel = n == p.selected;
        const rbg: vaxis.Color = if (sel) palette.accent_bg else bg;
        if (sel) row.fill(.{ .style = .{ .bg = rbg } });
        switch (p.rows[n]) {
            .heading => |h| _ = ui.text(
                row,
                1,
                0,
                h,
                .{ .fg = palette.accent, .bg = bg, .bold = true },
            ),
            .empty => |e| _ = ui.text(
                row,
                3,
                0,
                e,
                .{ .fg = palette.faint, .bg = bg, .italic = true },
            ),
            .mirror => |m| {
                var cells: ui.Line = .{ .f = f, .win = row, .x = 3 };
                cells.text(m.name, .{ .bg = bg, .bold = true });
                cells.x += 2;
                cells.text(m.detail, .{ .fg = palette.medium, .bg = bg });
                if (!m.trusted) {
                    cells.x += 2;
                    cells.text("not trusted here", .{ .fg = palette.err, .bg = bg });
                }
            },
            .unpushed => |u| {
                _ = ui.text(row, 3, 0, u.label, .{ .bg = rbg, .bold = sel });
                const tag = if (u.new) "new" else "edited";
                _ = ui.text(row, row.width -| 8, 0, tag, .{ .fg = palette.muted, .bg = rbg });
            },
            .quarantined => |q| {
                var cells: ui.Line = .{ .f = f, .win = row, .x = 3 };
                const fg = if (q.kept) palette.muted else vaxis.Color.default;
                cells.text(q.label, .{ .bg = rbg, .bold = sel, .fg = fg });
                cells.x += 2;
                cells.text(
                    if (q.kept) f.fmt("{s} · kept local", .{q.reason}) else q.reason,
                    .{ .fg = if (q.kept) palette.faint else palette.err, .bg = rbg },
                );
            },
            .conflict => |c| {
                var cells: ui.Line = .{ .f = f, .win = row, .x = 3 };
                cells.text(c.label, .{ .bg = rbg, .bold = sel });
                cells.x += 2;
                cells.text(c.what, .{ .fg = palette.medium, .bg = rbg });
            },
        }
        try f.hit(row, .{ .modal = .{ .choice = @intCast(n) } });
    }
    // Actions.
    const bar = inner.height -| 1;
    var acts: ui.Line = .{ .f = f, .win = inner, .x = 1, .y = bar };
    const labels = [_][]const u8{
        "Sync  y", "Fetch & merge  f", "Push  p", "Mirror  m", "Forges  F",
    };
    for (labels, 0..) |label, i| {
        if (i == 3 and !p.mirrors) continue;
        try acts.button(label, .option(1, @intCast(i)), ui.buttonStyle(i == 0));
        acts.x += 1;
    }
    const close = "Close  esc";
    _ = try ui.button(
        f,
        inner,
        inner.width -| (inner.gwidth(close) + 3),
        bar,
        close,
        .{ .modal = .cancel },
        off,
    );
}

fn pickerSubmit(s: *AppState, p: *Picker) Action {
    const a = s.modalArena();
    const shown = p.shown(s.input_arena.allocator()) catch return .none;
    // The marked ones, else the highlighted one.
    var values: std.ArrayList([]const u8) = .empty;
    for (p.items) |it| if (it.marked) values.append(a, it.value) catch {};
    if (values.items.len == 0) {
        if (p.selected >= shown.len) return s.noted("nothing matches", .{});
        const it = p.items[shown[p.selected]];
        if (it.disabled) return s.failed("{s}: reopen it first to add open work", .{it.label});
        if (it.current and !p.multi) return unchanged(s);
        values.append(a, it.value) catch {};
    }
    const mv = @import("milestone_view.zig");
    switch (p.purpose) {
        .move => |ids| return mv.requestMove(s, ids, linkOf(values.items[0])),
        .add_to => |scope| {
            const ids = a.alloc(Id, values.items.len) catch return .none;
            for (ids, values.items) |*id, v| id.* = .of(v);
            return mv.requestMove(s, ids, switch (scope) {
                .none => .none,
                .id => |m| .{ .id = dupe(s, m.slice()) },
            });
        },
        .adopt => |parent| {
            const ids = a.alloc(Id, values.items.len) catch return .none;
            for (ids, values.items) |*id, v| id.* = .of(v);
            return .{ .adopt = .{ .parent = parent, .ids = ids } };
        },
        .import => {
            const indices = a.alloc(u32, values.items.len) catch return .none;
            for (indices, values.items) |*n, v| n.* = std.fmt.parseInt(u32, v, 10) catch 0;
            return .{ .import_apply = indices };
        },
        else => return .none,
    }
}

fn drawPicker(f: ui.Frame, win: ui.Window, p: *Picker) Allocator.Error!void {
    const shown = try p.shown(f.arena);
    if (shown.len > 0) p.selected = @min(
        p.selected,
        @as(u32, @intCast(shown.len - 1)),
    ) else p.selected = 0;
    const box = ui.centered(
        win,
        @min(win.width -| 4, 100),
        @min(win.height -| 2, @as(u16, @intCast(@min(p.items.len, 18))) + 6),
    );
    const inner = ui.panel(box, p.title, .{ .bg = palette.panel_bg });
    const bg = palette.panel_bg;
    _ = ui.text(inner, 1, 0, "/", .{ .fg = palette.accent, .bg = bg });
    const input = inner.child(.{ .x_off = 3, .y_off = 0, .width = inner.width -| 4, .height = 1 });
    try p.filter.draw(
        f.arena,
        input,
        .{ .bg = palette.input_bg },
        true,
        "type to filter: words in the title, an ID, a milestone",
    );
    try f.hit(input, .{ .modal = .{ .field = 0 } });
    const rows: u16 = inner.height -| 3;
    ui.keepInView(&p.scroll, p.selected, rows);
    var y: u16 = 0;
    while (y < rows and p.scroll + y < shown.len) : (y += 1) {
        const n = p.scroll + y;
        const it = p.items[shown[n]];
        const row = inner.child(.{ .y_off = y + 1, .height = 1 });
        const sel = n == p.selected;
        const rbg: vaxis.Color =
            if (sel) palette.accent_bg else if (it.marked) palette.mark_bg else bg;
        row.fill(.{ .style = .{ .bg = rbg } });
        _ = ui.text(
            row,
            1,
            0,
            if (it.marked) "✓" else if (it.current) "●" else " ",
            .{ .fg = if (it.marked) palette.ok else palette.accent, .bg = rbg },
        );
        const fg: vaxis.Color =
            if (it.disabled) palette.faint else if (it.done) palette.muted else .default;
        const lw = ui.text(
            row,
            3,
            0,
            it.label,
            .{ .fg = fg, .bg = rbg, .bold = sel and !it.disabled, .strikethrough = it.done },
        );
        if (it.detail.len > 0) {
            const dw = row.gwidth(it.detail);
            const dx = @max(3 + lw + 2, row.width -| (dw + 1));
            _ = ui.text(row, dx, 0, it.detail, .{ .fg = palette.muted, .bg = rbg });
        }
        try f.hit(row, .{ .modal = .{ .choice = @intCast(n) } });
    }
    if (shown.len == 0) _ = ui.text(
        inner,
        3,
        1,
        "nothing matches",
        .{ .fg = palette.muted, .bg = bg, .italic = true },
    );
    const marked = p.marked();
    const count = if (marked > 0)
        f.fmt("{d} of {d} · {d} marked", .{ shown.len, p.items.len, marked })
    else if (p.multi)
        f.fmt("{d} of {d} · tab marks several", .{ shown.len, p.items.len })
    else
        f.fmt("{d} of {d}", .{ shown.len, p.items.len });
    _ = ui.text(inner, 1, inner.height -| 1, count, .{ .fg = palette.muted, .bg = bg });
    const ok = if (marked > 0) f.fmt(
        "{s} {d}  ⏎",
        .{ p.verb, marked },
    ) else f.fmt("{s}  ⏎", .{p.verb});
    try buttons(f, inner, inner.height -| 1, ok);
}

fn drawConfirm(f: ui.Frame, win: ui.Window, c: *Confirm) Allocator.Error!void {
    var w: u16 = @intCast(@min(win.gwidth(c.title) + 6, 76));
    for (c.lines) |l| w = @max(w, @as(u16, @intCast(@min(win.gwidth(l) + 4, 76))));
    var bw: u16 = 0;
    for (c.choices) |ch| bw += win.gwidth(ch.label) + 3;
    w = @max(w, @min(bw + 4, 76));
    const box = ui.centered(win, w, @intCast(@min(c.lines.len + 5, win.height)));
    const inner = ui.panel(box, c.title, .{ .bg = palette.panel_bg });
    for (c.lines, 0..) |l, y| _ = ui.text(
        inner,
        1,
        @intCast(y + 1),
        l,
        .{ .bg = palette.panel_bg },
    );
    var l: ui.Line = .{ .f = f, .win = inner, .x = inner.width -| bw, .y = inner.height -| 1 };
    for (c.choices, 0..) |ch, n| {
        const target: ui.Target = .{ .modal = .{ .choice = @intCast(n) } };
        try l.button(ch.label, target, ui.buttonStyle(n == c.selected));
        l.x += 1;
    }
}

/// The question, with its texts copied into the modal arena. Keeps the
/// arena, where the answers' actions may have their strings: an open
/// dialog it replaces doesn't take them along.
pub fn openConfirm(
    s: *AppState,
    title: []const u8,
    lines: []const []const u8,
    choices: []const Confirm.Choice,
) void {
    const a = s.modalArena();
    const ls = a.alloc([]const u8, lines.len) catch return s.fail("out of memory", .{});
    for (ls, lines) |*o, l| o.* = dupe(s, l);
    const cs = a.alloc(Confirm.Choice, choices.len) catch return s.fail("out of memory", .{});
    for (cs, choices) |*o, ch| o.* = .{ .label = dupe(s, ch.label), .action = ch.action };
    s.openModal(.{ .confirm = .{ .title = dupe(s, title), .lines = ls, .choices = cs } });
}

/// Whether `!`'s dialog is open: the notice waits for it.
pub fn isStarOpen(s: *const AppState) bool {
    const m = s.modal orelse return false;
    if (m != .confirm) return false;
    for (m.confirm.choices) |ch| if (ch.action == .star) return true;
    return false;
}

/// `!` while the star notice shows: its buttons, with the keys.
pub fn openStar(s: *AppState) void {
    openConfirm(s, "Star git issue on GitHub", &.{
        if (s.star.gh) "One click stars it, with gh." else "Opens " ++ star.url ++ ".",
        "Later may ask again in a month; Never stops asking.",
    }, &.{
        .{ .label = "Star it", .action = .{ .star = .star } },
        .{ .label = "Later", .action = .{ .star = .later } },
        .{ .label = "Never", .action = .{ .star = .never } },
    });
}

// The user's views.

/// `V`: a name for the filter and sort shown, then a key for them. The
/// name of the view shown is offered, to save it again.
pub fn openSaveView(s: *AppState) void {
    const name = if (s.custom) |c| s.views[c].?.name else "";
    openPrompt(
        s,
        "Save this view",
        "its filter and sort, under a name; next, a key of 5 to 0",
        name,
        .view_name,
        true,
    );
}

/// The keys 5 to 0, with the views on them, the suggested one selected.
fn openViewKeys(s: *AppState, name: []const u8) void {
    // In the modal arena, which closing the prompt resets.
    const kept = s.fmtInput("{s}", .{name});
    s.closeModal();
    const a = s.modalArena();
    const options = a.alloc(Menu.Option, custom_view.max) catch return s.fail("out of memory", .{});
    for (options, 0..) |*o, n| {
        const digit = custom_view.keys[n .. n + 1];
        o.* = .{
            .label = if (s.views[n]) |v|
                print(s, "{s}  {s}, replaced", .{ digit, v.name })
            else
                print(s, "{s}  free", .{digit}),
            .value = digit,
            .current = if (s.custom) |c| c == n else false,
        };
    }
    s.openModal(.{ .menu = .{
        .title = print(s, "Key for {s}", .{kept}),
        .options = options,
        .selected = custom_view.suggestedSlot(s),
        .purpose = .{ .view_key = dupe(s, kept) },
    } });
}

/// ctrl+t: save the views as a template, or load or delete one.
pub fn openTemplates(s: *AppState, templates: []const user_state.Template) void {
    s.closeModal();
    const a = s.modalArena();
    var options: std.ArrayList(Menu.Option) = .empty;
    const views = custom_view.count(s);
    options.append(a, .{
        .label = print(s, "Save these {d} views as…", .{views}),
        .value = "save",
        .disabled = views == 0,
    }) catch return s.fail("out of memory", .{});
    for (templates) |t| options.append(a, .{
        .label = print(s, "Load {s}  {d} {s}", .{
            t.name,
            t.views.len,
            if (t.views.len == 1) "view" else "views",
        }),
        .value = print(s, "load:{s}", .{t.name}),
    }) catch return s.fail("out of memory", .{});
    for (templates) |t| options.append(a, .{
        .label = print(s, "Delete {s}", .{t.name}),
        .value = print(s, "drop:{s}", .{t.name}),
    }) catch return s.fail("out of memory", .{});
    s.openModal(.{ .menu = .{
        .title = "Templates of views",
        .options = options.items,
        .purpose = .templates,
    } });
}

/// `X` in a view of the user's.
pub fn confirmDeleteView(s: *AppState, slot: u8) void {
    const v = s.views[slot].?;
    if (v.shared) {
        _ = s.noted("{s} is the repository's view: F removes it from .gitissuez", .{v.name});
        return;
    }
    openConfirm(s, "Delete this view", &.{
        s.fmtInput("{c} {s} goes, for good.", .{ custom_view.keys[slot], v.name }),
        "Its issues stay as they are.",
    }, &.{
        .{ .label = "Keep it", .action = .none },
        .{ .label = "Delete", .action = .{ .delete_view = slot } },
    });
}

// Milestone dialogs.

/// The milestones view's sort keys; choosing the current one flips.
pub fn openMilestoneSort(s: *AppState) void {
    openSortMenu(
        s,
        milestone_filter.SortKey,
        s.ms_query.key,
        "Sort milestones by",
        .milestone_sort,
        &.{},
    );
}

/// Renaming a milestone, or setting its due date: by catalog position.
pub fn editMilestonePart(
    s: *AppState,
    n: u32,
    what: @FieldType(Purpose.MilestonePart, "what"),
) void {
    const m = s.snap.milestones[n];
    const purpose: Purpose = .{ .milestone = .{ .id = .of(m.id), .tip = m.tip, .what = what } };
    switch (what) {
        .name => openPrompt(
            s,
            s.fmtInput("Rename milestone {s}", .{m.name}),
            "one line, at most 256 bytes",
            m.name,
            purpose,
            false,
        ),
        .due => {
            const value = if (m.due) |d| print(s, "{f}", .{d}) else "";
            openPrompt(
                s,
                s.fmtInput("Due date of {s}", .{m.name}),
                dates.hint,
                value,
                purpose,
                false,
            );
            s.modal.?.prompt.date = true;
        },
    }
}

pub fn newMilestone(s: *AppState) void {
    s.closeModal();
    s.openModal(.{ .milestone_form = .{} });
}

pub fn editMilestone(s: *AppState, n: u32) void {
    const m = s.snap.milestones[n];
    s.closeModal();
    var f: MilestoneForm = .{ .editing = .{
        .id = .of(m.id),
        .tip = m.tip,
        .name = dupe(s, m.name),
        .due = if (m.due) |d| print(s, "{f}", .{d}) else "",
        .description = dupe(s, m.description),
    } };
    f.name.set(s.gpa, m.name) catch {};
    f.due.set(s.gpa, f.editing.?.due) catch {};
    f.description.set(s.gpa, m.description) catch {};
    s.openModal(.{ .milestone_form = f });
}

/// Creating or editing a milestone: name, due date, description.
pub const MilestoneForm = struct {
    name: TextArea = .init(false),
    due: TextArea = .init(false),
    description: TextArea = .init(true),
    focus: u8 = 0,
    /// The milestone edited, with what it had; null creates one.
    editing: ?Editing = null,

    pub const Editing = struct {
        id: Id,
        tip: issuez.engine.Oid,
        name: []const u8,
        due: []const u8,
        description: []const u8,
    };

    const labels = [_][]const u8{ "Name", "Due", "Description" };
    const description_rows = 5;

    pub fn deinit(f: *MilestoneForm, gpa: Allocator) void {
        f.name.deinit(gpa);
        f.due.deinit(gpa);
        f.description.deinit(gpa);
    }

    pub fn textArea(f: *MilestoneForm, n: u8) *TextArea {
        return switch (n) {
            0 => &f.name,
            1 => &f.due,
            else => &f.description,
        };
    }

    fn changed(f: *const MilestoneForm) bool {
        const e = f.editing orelse return f.name.text().len > 0 or f.due.text().len > 0 or
            f.description.text().len > 0;
        return !std.mem.eql(u8, f.name.text(), e.name) or !std.mem.eql(u8, f.due.text(), e.due) or
            !std.mem.eql(u8, f.description.text(), e.description);
    }

    fn key(f: *MilestoneForm, s: *AppState, k: vaxis.Key, save: bool) Allocator.Error!Action {
        if (save) return f.submit(s);
        if (k.matches(K.escape, .{})) {
            closeOrAsk(s, f.changed(), "press esc again to discard this milestone", .{});
            return .none;
        }
        s.discard_armed = false;
        const multiline = f.focus == 2;
        if (k.matches(K.tab, .{}) or (!multiline and k.matches(K.down, .{}))) {
            f.focus = (f.focus + 1) % 3;
            return .none;
        }
        if (k.matches(K.tab, .{ .shift = true }) or (!multiline and k.matches(K.up, .{}))) {
            f.focus = (f.focus + 2) % 3;
            return .none;
        }
        // Enter saves from a one-line field: name, Enter is a milestone.
        if (k.matches(K.enter, .{}) and !multiline) return f.submit(s);
        _ = try f.textArea(f.focus).key(s.gpa, s.input_arena.allocator(), k);
        return .none;
    }

    fn submit(f: *MilestoneForm, s: *AppState) Action {
        const name = std.mem.trim(u8, f.name.text(), " \t");
        if (!validName(s, name)) {
            f.focus = 0;
            return .none;
        }
        const due_text = std.mem.trim(u8, f.due.text(), " \t");
        const due = dateValue(s, due_text) orelse {
            f.focus = 1;
            return .none;
        };
        const description = std.mem.trimEnd(u8, f.description.text(), " \n");
        const e = f.editing orelse return .{ .create_milestone = .{
            .name = name,
            .due = if (due == .set) due.set else null,
            .description = description,
        } };
        var edit: store.MilestoneEdit = .{ .expect = e.tip };
        if (!std.mem.eql(u8, name, e.name)) edit.name = name;
        const was = Date.parse(e.due);
        const same_due = switch (due) {
            .clear => was == null,
            .set => |d| was != null and was.?.eql(d),
        };
        if (!same_due) edit.due = due;
        if (!std.mem.eql(
            u8,
            description,
            std.mem.trimEnd(u8, e.description, " \n"),
        )) edit.description = description;
        if (edit.name == null and edit.due == null and edit.description == null) return unchanged(
            s,
        );
        return .{ .edit_milestone = .{ .id = e.id, .edit = edit } };
    }

    fn draw(f: *MilestoneForm, s: *AppState, fr: ui.Frame, win: ui.Window) Allocator.Error!void {
        const h: u16 = description_rows + 9;
        const box = ui.centered(win, 80, h);
        const title = if (f.editing) |e| fr.fmt(
            "Edit milestone {s}",
            .{e.name},
        ) else "New milestone";
        const inner = ui.panel(box, title, .{ .bg = palette.panel_bg });
        const label_w: u16 = 13;
        const bg = palette.panel_bg;
        var y: u16 = 1;
        for (labels, 0..) |name, idx| {
            const n: u8 = @intCast(idx);
            const focused = f.focus == n;
            const rows: u16 = if (n == 2) description_rows else 1;
            _ = ui.text(
                inner,
                1,
                y,
                name,
                .{
                    .fg = if (focused) palette.accent else palette.muted,
                    .bg = bg,
                    .bold = focused,
                },
            );
            try fr.hit(
                inner.child(.{ .x_off = 1, .y_off = y, .width = label_w - 1, .height = 1 }),
                .{ .modal = .{ .field = n } },
            );
            const field_win = inner.child(
                .{
                    .x_off = label_w,
                    .y_off = y,
                    .width = inner.width -| label_w -| 1,
                    .height = rows,
                },
            );
            const placeholder: []const u8 = switch (n) {
                0 => "e.g. v1.0",
                1 => "optional: 2026-12-01, +2w, fri, eom",
                else => "What it is for (optional)",
            };
            const ta = f.textArea(n);
            try ta.draw(
                fr.arena,
                field_win,
                .{ .bg = if (focused) palette.input_bg else palette.select_bg },
                focused,
                placeholder,
            );
            try fr.hit(field_win, .{ .modal = .{ .field = n } });
            if (n == 1) {
                // The date it will be, as typed.
                const typed = std.mem.trim(u8, ta.text(), " \t");
                if (typed.len > 0) {
                    const parsed = dates.parse(typed, s.today, s.snap.settings.work_days);
                    const note = if (parsed) |d|
                        fr.fmt("→ {f}, {s}", .{ d, d.weekday().short() })
                    else
                        "not a date yet";
                    const fg = if (parsed != null) palette.ok else palette.err;
                    _ = ui.text(inner, label_w, y + 1, note, .{ .fg = fg, .bg = bg });
                }
                y += 1;
            }
            y += rows + 1;
        }
        try buttons(
            fr,
            inner,
            inner.height -| 1,
            if (f.editing != null) "Save  ctrl+s" else "Create  ⏎",
        );
    }
};

/// A line of the help: a section's title, a key and what it does (a key
/// of "" continues the line above), a note, or a gap between sections.
const HelpLine = union(enum) {
    section: []const u8,
    key: struct { []const u8, []const u8 },
    note: []const u8,
    gap,
};

fn helpSection(title: []const u8) HelpLine {
    return .{ .section = title };
}

fn helpBinding(keys: []const u8, what: []const u8) HelpLine {
    return .{ .key = .{ keys, what } };
}

fn helpNote(text: []const u8) HelpLine {
    return .{ .note = text };
}

const help_box_width = 78;
/// The keys' column, and where what they do starts.
const help_key_col = 2;
const help_what_col = 20;

const help_lines = [_]HelpLine{
    helpSection("Views"),
    helpBinding("1 2 3 4  tab", "list, board, milestones, timeline"),
    helpBinding("p", "patches (in an issue: its priority)"),
    helpBinding("5 … 9 0", "your views: a saved filter and sort of one of the four"),
    helpBinding("V", "save the filter and sort shown as a view"),
    helpBinding("X", "delete one of your views"),
    helpBinding("F", "share one in .gitissuez, for everyone (below)"),
    helpBinding("ctrl+t", "templates: save your views under a name, load them in"),
    helpBinding("", "another repository"),
    .gap,
    helpSection("Everywhere"),
    helpBinding("n", "new issue"),
    helpBinding("/", "filter (the syntax is at the end)"),
    helpBinding("s  S", "sort by… / reverse"),
    helpBinding("b  B", "then by…: order within the sort's groups / reverse"),
    helpBinding("f", "open, done, all"),
    helpBinding("M", "milestones (patches: merge)"),
    helpBinding("F", "forges, people, settings, shared views (below)"),
    helpBinding("P", "colors (not in an issue)"),
    helpBinding("C", "copy from the selected issue"),
    helpBinding("ctrl+r", "reload"),
    helpBinding("!", "star git issue on GitHub, while the status bar asks"),
    helpBinding("?  F1", "this help"),
    helpBinding("q", "quit (back, in an issue)"),
    helpNote("In menus a letter jumps to an option; j k q still move and close."),
    .gap,
    helpSection("List and board"),
    helpBinding("↑↓  j k", "move"),
    helpBinding("g  G", "first / last"),
    helpBinding("⏎", "open"),
    helpBinding("a", "new sub-issue"),
    helpBinding("x", "close / reopen"),
    helpBinding("t", "tree (list)"),
    helpBinding("←→  h l", "column (board)"),
    helpBinding("< >", "move the card to the column before / after (board)"),
    helpBinding("J K  shift+↑↓", "move a row or card down / up in your order (s → rank),"),
    helpBinding("", "or within the sort's groups (b → rank); or drag it"),
    .gap,
    helpSection("Issue"),
    helpBinding("↑↓  j k  tab", "select a part"),
    helpBinding("⏎  space", "edit or open it"),
    helpBinding("esc  ← h", "back"),
    helpBinding("t", "title"),
    helpBinding("e", "description"),
    helpBinding("c", "comment"),
    helpBinding("x", "close / reopen"),
    helpBinding("a", "new sub-issue"),
    helpBinding("A", "add existing issues as sub-issues"),
    helpBinding("o", "go to the parent"),
    helpBinding("s  w  p", "state, workflow, priority"),
    helpBinding("u  l  m", "assignee, labels, milestone"),
    helpBinding("P  b", "parent, blocked by"),
    helpBinding("S  d  E", "start, due, estimate"),
    helpBinding("r", "Markdown as written / rendered"),
    helpBinding("ctrl+o", "the description in your editor; with Activity focused,"),
    helpBinding("", "the comment; in a dialog, its text"),
    helpBinding("v", "select text: j k extend, o other end, y copies it"),
    helpBinding("C", "copy: ID, title, reference, branch name, description,"),
    helpBinding("", "link (also in lists and on the board)"),
    helpBinding("⧉", "copy a description or comment"),
    helpBinding("click", "on #ID copies the ID, on a link the link"),
    helpBinding("right click", "copy what is there: a line as written, its links, the"),
    helpBinding("", "ID, title, branch…; or select text from that line"),
    helpNote("Editor integration: flow in a Flow Control terminal."),
    .gap,
    helpSection("Patch"),
    helpNote("An issue that proposes a change: the issue's keys, and"),
    helpBinding("D", "what it changes (also in the list)"),
    helpBinding("⏎", "on a comment: the lines it is on; answer or resolve it"),
    helpBinding("R", "review: approve, request changes or comment, with the"),
    helpBinding("", "comments you made in the diff"),
    helpBinding("T", "ready for review / a draft"),
    helpBinding("M", "merge it onto its base (also in the list)"),
    helpBinding("U", "record the branch's new commits as a revision"),
    helpBinding("B", "check its branch out"),
    helpBinding("i", "reviewers"),
    .gap,
    helpSection("A patch's diff (D)"),
    helpBinding("↑↓  j k", "line by line, over comments' text"),
    helpBinding("] [", "next / previous file"),
    helpBinding("n N", "next / previous change"),
    helpBinding("m M", "next / previous thread"),
    helpBinding("⏎  space", "fold or unfold a file or thread"),
    helpBinding("v  J K", "select lines (or drag over them)"),
    helpBinding("c  ⏎", "comment on the line, the lines selected or the file:"),
    helpBinding("", "kept here until R submits it"),
    helpBinding("r  x", "answer the thread / settle it, or open it again"),
    helpBinding("e  d", "edit / drop a comment not submitted"),
    helpBinding("R", "review: submit them with your verdict"),
    helpBinding("o", "open the file at the line, in flow"),
    helpBinding("s", "another revision, or what changed since one"),
    helpBinding("← →", "scroll long lines"),
    helpBinding("esc", "back"),
    .gap,
    helpSection("Repository (F)"),
    helpNote("Forges, people, settings, views (.gitissuez), this clone's Send as you."),
    helpBinding("↑↓  j k  tab", "select a forge, person, setting or view"),
    helpBinding("⏎", "its actions: default, trust, URL, alias, IDs, remove;"),
    helpBinding("", "a view of yours: share it (commit .gitissuez after)"),
    helpBinding("a", "add a forge"),
    helpBinding("p", "make the forge the default"),
    helpBinding("t", "trust it in this clone, or stop"),
    helpBinding("v", "show or hide its issue IDs (gh#40) for you"),
    helpBinding("d", "remove it (a view: from .gitissuez, yours stays)"),
    helpBinding("esc  q  F", "close"),
    .gap,
    helpSection("Sync"),
    helpNote("The ⇅ badge: ↑ unpushed, ! quarantined, ✕ in conflict."),
    helpBinding("y", "sync now, in the background: fetch and merge, send"),
    helpBinding("", "yours to the forge as you (F), run the mirrors where"),
    helpBinding("", "they're on (issue.mirrorOnSync, CI), push"),
    helpBinding("Y", "the sync panel: unpushed, quarantined, in conflict"),
    helpBinding("I", "import from GitHub, Gitea or Forgejo (HTTP, or gh/gt):"),
    helpBinding("", "pick them, tab marks, ⏎ imports; again adds what's new"),
    helpNote("A refused push asks whether to send as you instead."),
    helpNote("What wants a token asks for one, saves it as `auth login`, runs again."),
    helpNote("git config issue.remote <name> picks the remote; issue.autoSync"),
    helpNote("<minutes> fetches and merges on its own (never pushes). So does"),
    helpNote("starting, unless git-issue/tui.zon has .pull_on_start = false."),
    .gap,
    helpSection("Sync panel (Y)"),
    helpBinding("↑↓  j k  tab", "select a row"),
    helpBinding("⏎", "open the field"),
    helpBinding("a  l", "accept remote / keep local"),
    helpBinding("f  p", "fetch only / push only"),
    helpBinding("m", "run the mirrors"),
    helpBinding("←→", "another remote"),
    helpBinding("F", "forges"),
    helpBinding("esc  q  Y", "close"),
    .gap,
    helpSection("Milestones"),
    helpBinding("⏎", "its issues"),
    helpBinding("n", "new milestone"),
    helpBinding("e  r", "edit / rename"),
    helpBinding("d", "due date"),
    helpBinding("c  R  o", "complete / retire / reopen"),
    helpBinding("b  B", "wait for another milestone / stop waiting"),
    helpBinding("s  S", "sort / reverse"),
    helpBinding("f", "open, completed, retired, all"),
    helpBinding("w", "progress bars show work in progress too"),
    .gap,
    helpSection("A milestone's issues"),
    helpBinding("+", "add existing issues"),
    helpBinding("m", "move to… (type to search)"),
    helpBinding("[ ]", "previous / next milestone"),
    helpBinding("space  *  u", "mark / mark all / unmark"),
    helpBinding("n  N", "new issue here / quick add"),
    helpBinding("v", "split: a second pane"),
    helpBinding("p", "pick its milestone"),
    helpBinding("tab", "other pane"),
    helpBinding("> <", "move across; or drag rows between the panes"),
    helpBinding("esc", "back"),
    .gap,
    helpSection("Timeline"),
    helpBinding("←→  h l  ( )", "scroll in time"),
    helpBinding("H L  shift+←→", "a screen"),
    helpBinding("z  Z", "zoom in / out"),
    helpBinding(".", "today"),
    helpBinding("↑↓  j k", "rows"),
    helpBinding("[ ]", "previous / next group"),
    helpBinding("space", "fold a group"),
    helpBinding("⏎", "open the issue or milestone"),
    helpBinding("D", "blocker lines: selected, all, off"),
    helpBinding("v", "grouping"),
    helpBinding("E", "edit mode (below)"),
    helpNote("◀ ▶ in the gutter: what the selected issue waits for / blocks."),
    helpNote("⚠: it doesn't fit."),
    .gap,
    helpSection("Timeline edit mode (E)"),
    helpNote("Nothing is written until applied."),
    helpBinding("←→  h l", "move the bar a day"),
    helpBinding("H L  shift+←→", "move it a week"),
    helpBinding("< >", "due date"),
    helpBinding("{ }", "start"),
    helpBinding("alt+←→  alt+b f", "start a day"),
    helpBinding("d  s  e", "type the due date, start, estimate"),
    helpBinding("( )  ctrl+←→", "scroll in time"),
    helpBinding("⏎", "schedule from today"),
    helpBinding("m", "milestone"),
    helpBinding("b  B", "link / unlink a blocker"),
    helpBinding("u  U", "undo / redo"),
    helpBinding("r  X", "keep / drop yours when it changed elsewhere"),
    helpBinding("ctrl+s", "apply all, or none"),
    helpBinding("esc", "leave, discarding after asking"),
    helpNote("n a x are refused: they write at once; apply or leave first."),
    helpNote("Drag bars and their ends."),
    .gap,
    helpSection("Mouse"),
    helpBinding("click", "select; double-click opens"),
    helpBinding("click a field", "edit it"),
    helpBinding("click a title", "sort by the column; shift-click: then by it"),
    helpBinding("drag", "cards between board columns"),
    helpBinding("wheel", "scroll lists, columns, issues and text boxes"),
    .gap,
    helpSection("Dates"),
    helpNote("2026-12-01  today  tomorrow  +3d  -1w  +2m  fri  eom  eow"),
    .gap,
    helpSection("Filter"),
    helpBinding("words", "match title, ID or label"),
    helpBinding("label:x  @who", "a label, an assignee"),
    helpBinding("p:high  s:closed", "priority, state"),
    helpBinding("w:review  m:1.0", "workflow, milestone"),
    helpBinding("parent:ID", "the issue's sub-issues"),
    helpBinding("is:", "blocked child root parent unassigned"),
    helpBinding("", "conflict problem unpushed quarantined"),
    helpBinding("", "patch draft merged (patches show only then)"),
    helpBinding("review:", "patches waiting for this person's review"),
    helpBinding("-", "negates: -label:wontfix"),
    helpBinding("\"…\"", "a value with spaces: m:\"v1.0 Launch\""),
    helpBinding("↓↑  ctrl+n p", "while typing: pick what the list offers"),
    helpBinding("tab  ⏎  click", "put it in; esc closes the list"),
    helpBinding("ctrl+n", "the list for an empty term"),
    .gap,
    helpSection("Filter, milestones"),
    helpBinding("words", "match the name"),
    helpBinding("is:", "overdue at-risk on-track empty blocked"),
    helpBinding("has:due  no:due", "with / without a due date"),
    helpBinding("due:<2026-12-31", "due before, due:> after"),
};

fn drawHelp(f: ui.Frame, win: ui.Window, h: *Help) Allocator.Error!void {
    const box = ui.centered(
        win,
        help_box_width,
        @intCast(@min(help_lines.len + 2, win.height -| 2)),
    );
    const inner = ui.panel(box, "Help", .{ .bg = palette.panel_bg });
    try f.hit(box, .{ .modal = .cancel });
    h.rows = inner.height;
    h.scroll = @min(h.scroll, @as(u16, @intCast(help_lines.len -| inner.height)));
    const bg = palette.panel_bg;
    var y: u16 = 0;
    while (y < inner.height and h.scroll + y < help_lines.len) : (y += 1) {
        switch (help_lines[h.scroll + y]) {
            .gap => {},
            .section => |title| {
                const x = 1 + ui.text(inner, 1, y, title, .{
                    .bg = bg,
                    .fg = palette.accent,
                    .bold = true,
                });
                var c: u16 = x + 1;
                while (c + 1 < inner.width) : (c += 1) {
                    _ = ui.text(inner, c, y, "─", .{ .bg = bg, .fg = palette.faint });
                }
            },
            .key => |kw| {
                _ = ui.text(inner, help_key_col, y, kw[0], .{
                    .bg = bg,
                    .fg = palette.id,
                    .bold = true,
                });
                _ = ui.text(inner, help_what_col, y, kw[1], .{ .bg = bg });
            },
            .note => |text| _ = ui.text(inner, help_key_col, y, text, .{
                .bg = bg,
                .fg = palette.muted,
            }),
        }
    }
}

test "help: every line fits the box, keys their column" {
    const inner = help_box_width - 2;
    for (help_lines) |line| switch (line) {
        .gap => {},
        .section => |t| try std.testing.expect(1 + try std.unicode.utf8CountCodepoints(t) < inner),
        .key => |kw| {
            try std.testing.expect(
                help_key_col + try std.unicode.utf8CountCodepoints(kw[0]) < help_what_col,
            );
            try std.testing.expect(
                help_what_col + try std.unicode.utf8CountCodepoints(kw[1]) < inner,
            );
        },
        .note => |t| try std.testing.expect(
            help_key_col + try std.unicode.utf8CountCodepoints(t) < inner,
        ),
    };
}

/// Creating an issue, or a sub-issue of `parent`.
pub const Form = struct {
    title: TextArea = .init(false),
    description: TextArea = .init(true),
    labels: TextArea = .init(false),
    assignee: TextArea = .init(false),
    parent: TextArea = .init(false),
    focus: u8 = 0,
    priority: u8 = 0,
    /// 0 is the default state.
    workflow: u8 = 0,
    workflow_states: []const []const u8,
    /// The parent it was opened for, to show its title.
    for_parent: ?[]const u8 = null,
    /// 0 is none (or the parent's, for a sub-issue), then open milestones.
    milestone: u8 = 0,
    milestone_ids: []const []const u8 = &.{},
    milestone_names: []const []const u8 = &.{},

    const fields = [_][]const u8{
        "Title",
        "Description",
        "Priority",
        "Workflow",
        "Labels",
        "Assignee",
        "Parent",
        "Milestone",
    };
    const milestone_field = 7;
    const priorities = [_][]const u8{ "none", "low", "medium", "high", "critical" };
    const description_rows = 6;

    pub fn init(s: *AppState, parent: ?u32) Allocator.Error!Form {
        const a = s.modalArena();
        var f: Form = .{ .workflow_states = try dupeAll(a, s.snap.settings.workflow_states) };
        var ids: std.ArrayList([]const u8) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        for (s.snap.milestones) |m| {
            if (m.status != .open or ids.items.len == 254) continue;
            try ids.append(a, try a.dupe(u8, m.id));
            try names.append(a, try a.dupe(u8, m.name));
        }
        f.milestone_ids = ids.items;
        f.milestone_names = names.items;
        // In a milestone's view, into that milestone; a sub-issue
        // inherits its parent's.
        if (s.view == .milestone and parent == null) {
            const scope = s.milestone.focusedScope();
            if (scope == .id) for (f.milestone_ids, 0..) |id, n| {
                if (scope.id.eql(id)) f.milestone = @intCast(n + 1);
            };
        }
        if (parent) |p| {
            const issue = s.snap.issues[p];
            try f.parent.set(s.gpa, shortId(issue.id));
            f.for_parent = try std.fmt.allocPrint(
                a,
                "#{s} {s}",
                .{ shortId(issue.id), issue.title },
            );
        }
        // On the board, in the selected column.
        if (s.view == .board) if (s.board.columns.len > s.board.column) {
            const col = s.board.columns[s.board.column];
            if (!col.done) for (f.workflow_states, 0..) |w, n| {
                if (std.mem.eql(u8, w, col.name)) f.workflow = @intCast(n + 1);
            };
        };
        return f;
    }

    fn dupeAll(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
        const out = try a.alloc([]const u8, @min(list.len, 254));
        for (out, list[0..out.len]) |*o, v| o.* = try a.dupe(u8, v);
        return out;
    }

    pub fn deinit(f: *Form, gpa: Allocator) void {
        f.title.deinit(gpa);
        f.description.deinit(gpa);
        f.labels.deinit(gpa);
        f.assignee.deinit(gpa);
        f.parent.deinit(gpa);
    }

    pub fn textArea(f: *Form, n: u8) ?*TextArea {
        return switch (n) {
            0 => &f.title,
            1 => &f.description,
            4 => &f.labels,
            5 => &f.assignee,
            6 => &f.parent,
            else => null,
        };
    }

    fn optionCount(f: *const Form, n: u8) u8 {
        return switch (n) {
            2 => priorities.len,
            3 => @intCast(f.workflow_states.len + 1),
            milestone_field => @intCast(f.milestone_ids.len + 1),
            else => 0,
        };
    }

    pub fn setOption(f: *Form, n: u8, option: u8) void {
        if (option >= f.optionCount(n)) return;
        switch (n) {
            2 => f.priority = option,
            3 => f.workflow = option,
            milestone_field => f.milestone = option,
            else => {},
        }
    }

    fn hasText(f: *const Form) bool {
        return f.title.text().len > 0 or f.description.text().len > 0 or f.labels.text().len > 0 or
            f.assignee.text().len > 0;
    }

    fn key(f: *Form, s: *AppState, k: vaxis.Key, save: bool) Allocator.Error!Action {
        const gpa = s.gpa;
        const a = s.input_arena.allocator();
        if (save) return f.submit(s);
        if (k.matches(K.escape, .{})) {
            closeOrAsk(s, f.hasText(), "press esc again to discard this issue", .{});
            return .none;
        }
        s.discard_armed = false;
        const n = fields.len;
        const multiline = f.focus == 1;
        const next = k.matches(K.tab, .{}) or (!multiline and k.matches(K.down, .{}));
        const prev = k.matches(K.tab, .{ .shift = true }) or (!multiline and k.matches(K.up, .{}));
        if (next) {
            f.focus = @intCast((f.focus + 1) % n);
            return .none;
        }
        if (prev) {
            f.focus = @intCast((f.focus + n - 1) % n);
            return .none;
        }
        if (k.matches(K.enter, .{}) and !multiline) {
            // Enter on the last field creates; elsewhere it moves on.
            if (f.focus == n - 1) return f.submit(s);
            f.focus += 1;
            return .none;
        }
        if (f.textArea(f.focus)) |ta| {
            _ = try ta.key(gpa, a, k);
            return .none;
        }
        // An option field.
        const count = f.optionCount(f.focus);
        const cur = f.optionOf(f.focus);
        if (k.matches(K.left, .{}) or k.matches('h', .{})) {
            f.setOption(f.focus, if (cur == 0) count - 1 else cur - 1);
        } else if (k.matches(K.right, .{}) or k.matches('l', .{}) or k.matches(K.space, .{})) {
            f.setOption(f.focus, (cur + 1) % count);
        }
        return .none;
    }

    fn optionOf(f: *const Form, n: u8) u8 {
        return switch (n) {
            2 => f.priority,
            3 => f.workflow,
            else => f.milestone,
        };
    }

    fn submit(f: *Form, s: *AppState) Action {
        const a = s.modalArena();
        const title = std.mem.trim(u8, f.title.text(), " \t");
        if (title.len == 0) {
            f.focus = 0;
            return s.failed("an issue needs a title", .{});
        }
        const parent_text = std.mem.trim(u8, f.parent.text(), " \t");
        const parent: ?[]const u8 = if (parent_text.len == 0)
            null
        else
            resolve(s, parent_text) orelse {
                f.focus = 6;
                return .none;
            };
        const assignee = std.mem.trim(u8, f.assignee.text(), " \t");
        return .{ .create = .{
            .title = title,
            .body = std.mem.trimEnd(u8, f.description.text(), " \n"),
            .labels = splitLabels(a, f.labels.text()) catch &.{},
            .assignee = if (assignee.len == 0) null else assignee,
            .priority = if (f.priority == 0) null else core.Priority.parse(priorities[f.priority]),
            .workflow = if (f.workflow == 0) null else f.workflow_states[f.workflow - 1],
            .parent = parent,
            .milestone_id = if (f.milestone == 0) null else f.milestone_ids[f.milestone - 1],
        } };
    }

    fn draw(f: *Form, s: *AppState, fr: ui.Frame, win: ui.Window) Allocator.Error!void {
        _ = s;
        // On a short terminal the gaps go, then description rows.
        const roomy: u16 = 2 * fields.len + description_rows + 4;
        const gap: u16 = if (win.height >= roomy) 1 else 0;
        const desc_rows: u16 = if (gap == 1) description_rows else std.math.clamp(
            win.height -| @as(u16, fields.len + 4),
            1,
            description_rows,
        );
        const h: u16 = if (gap == 1) roomy else @as(u16, fields.len - 1) + desc_rows + 4;
        const box = ui.centered(win, 90, h);
        const title = if (f.for_parent) |p| fr.fmt("New sub-issue of {s}", .{p}) else "New issue";
        const inner = ui.panel(box, title, .{ .bg = palette.panel_bg });
        const label_w: u16 = 13;
        const bg = palette.panel_bg;
        var y: u16 = 1;
        for (fields, 0..) |name, idx| {
            const n: u8 = @intCast(idx);
            const focused = f.focus == n;
            const rows: u16 = if (n == 1) desc_rows else 1;
            const chosen: ui.Style = .{
                .fg = palette.on_accent,
                .bg = if (focused) palette.accent_bg else palette.button_bg,
                .bold = true,
            };
            _ = ui.text(
                inner,
                1,
                y,
                name,
                .{
                    .fg = if (focused) palette.accent else palette.muted,
                    .bg = bg,
                    .bold = focused,
                },
            );
            const label_win = inner.child(
                .{ .x_off = 1, .y_off = y, .width = label_w - 1, .height = 1 },
            );
            try fr.hit(label_win, .{ .modal = .{ .field = n } });
            const field_win = inner.child(
                .{
                    .x_off = label_w,
                    .y_off = y,
                    .width = inner.width -| label_w -| 1,
                    .height = rows,
                },
            );
            if (f.textArea(n)) |ta| {
                const placeholder: []const u8 = switch (n) {
                    0 => "What needs doing?",
                    1 => "Details, steps, context… (Enter for new lines)",
                    4 => "comma-separated, e.g. bug, ui",
                    5 => "an email",
                    6 => "an issue ID prefix, for a sub-issue",
                    else => "",
                };
                try ta.draw(
                    fr.arena,
                    field_win,
                    .{ .bg = if (focused) palette.input_bg else palette.select_bg },
                    focused,
                    placeholder,
                );
                try fr.hit(field_win, .{ .modal = .{ .field = n } });
            } else if (n == milestone_field) {
                // One at a time: there may be many.
                const lab = if (f.milestone == 0)
                    (if (f.parent.text().len > 0) "the parent's" else "none")
                else
                    f.milestone_names[f.milestone - 1];
                var l: ui.Line = .{ .f = fr, .win = field_win };
                const count = f.optionCount(n);
                const before = if (f.milestone == 0) count - 1 else f.milestone - 1;
                try l.button("◂", .option(n, before), ui.buttonStyle(false));
                l.x += 1;
                try l.button(lab, .{ .modal = .{ .field = n } }, chosen);
                l.x += 1;
                try l.button("▸", .option(n, (f.milestone + 1) % count), ui.buttonStyle(false));
                if (count == 1) {
                    l.x += 2;
                    l.text("no open milestones", .{ .fg = palette.faint, .bg = bg });
                }
            } else {
                var l: ui.Line = .{ .f = fr, .win = field_win };
                const count = f.optionCount(n);
                const cur = f.optionOf(n);
                var o: u8 = 0;
                while (o < count) : (o += 1) {
                    const lab = if (n == 2)
                        priorities[o]
                    else if (o == 0)
                        "default"
                    else
                        f.workflow_states[o - 1];
                    const st: ui.Style =
                        if (o == cur) chosen else .{ .fg = palette.muted, .bg = palette.select_bg };
                    if (l.x >= field_win.width) break;
                    try l.button(lab, .option(n, o), st);
                    l.x += 1;
                }
            }
            y += rows + gap;
            if (n == 1) y -= gap;
        }
        try buttons(fr, inner, inner.height -| 1, "Create  ctrl+s");
    }
};
