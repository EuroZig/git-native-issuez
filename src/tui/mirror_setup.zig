//! F: the forges this repository's issues are mirrored to, and how
//! (`.gitissuez`: its `[mirror]`s and `[mirrors]` settings), the people
//! behind the forges' logins (`[person]`), the `[issue]` and `[patches]`
//! settings and the views (`[view]`) everyone shares, with the user's own
//! to share; then this clone's own: whether it sends to the forge
//! as you (`issue.<remote>.send`). Adding a
//! forge takes a URL as it is pasted, proposes a name and trusts it in
//! this clone; the rest is one key each. Everything is written with
//! `repo_config.editFile`, which keeps the file's comments and order, and
//! only what differs from the defaults.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const issuez = @import("issuez");

const ui = @import("ui.zig");
const AppState = @import("State.zig");
const modal = @import("modal.zig");
const custom_view = @import("custom_view.zig");

const rc = issuez.repo_config;
const Forge = issuez.import.contract.Forge;
const Action = AppState.Action;
const K = vaxis.Key;
const palette = &ui.palette;

/// What the screen does, carried out by `App` (it holds the backend).
/// Strings are in the modal arena.
pub const Op = union(enum) {
    open,
    /// The menu of git remotes to add, or the URL prompt.
    add_start,
    /// What was typed or picked; `forge` once asked which runs the host.
    add: struct { input: []const u8, forge: ?Forge = null },
    add_named: struct { name: []const u8, url: []const u8 },
    set: struct { setting: rc.Setting, value: []const u8 },
    trust: struct { name: []const u8, on: bool },
    remove: []const u8,
    url: struct { name: []const u8, input: []const u8 },
    /// The mirror's alias, `.gitissuez`'s; "" removes it.
    alias: struct { name: []const u8, value: []const u8 },
    /// Its issues' IDs shown here or not: this user's, in tui.zon.
    show_ids: struct { name: []const u8, show: bool },
    /// The people the forges saw that no `[person]` names: asked, then
    /// `add_people_now` adds them.
    add_people,
    add_people_now,
    add_person: []const u8,
    person_field: struct { person: []const u8, email: bool, value: []const u8 },
    person_logins: struct { person: []const u8, mirror: []const u8, logins: []const u8 },
    person_remove: []const u8,
    /// The user's view on this slot into `.gitissuez`, in place of the one
    /// of its name there.
    view_share: u8,
    /// The view of this name out of `.gitissuez`; the user's own stays.
    view_remove: []const u8,
    issue_set: struct { setting: rc.IssueSetting, value: []const u8 },
    patch_set: struct { setting: rc.PatchSetting, value: []const u8 },
    /// `issue.<remote>.send`: true, false, or unset (null).
    send: struct { remote: []const u8, value: ?bool },
};

/// A dialog's question for this screen (`modal.Purpose.mirror`).
pub const Purpose = union(enum) {
    /// Which git remote to add, or another URL.
    pick,
    /// A URL to add.
    input,
    /// Which forge runs the host of this input.
    forge: []const u8,
    /// A name for the mirror at this URL.
    name: []const u8,
    setting: rc.Setting,
    /// What to do with the mirror of this name.
    actions: []const u8,
    /// A new URL for the mirror of this name.
    url: []const u8,
    /// A new alias for the mirror of this name.
    alias: []const u8,
    /// The name of a person to add.
    person_new,
    /// What to change of the person of this key.
    person_actions: []const u8,
    person_name: []const u8,
    person_email: []const u8,
    /// The person's logins on the mirror.
    person_logins: struct { person: []const u8, mirror: []const u8 },
    issue_setting: rc.IssueSetting,
    patch_setting: rc.PatchSetting,
    /// Sending as you, for the remote of this name.
    send: []const u8,
};

pub const MirrorSetup = struct {
    rows: []const Row,
    selected: u32 = 0,
    scroll: u32 = 0,
    /// Lines of `.gitissuez` that don't parse, or why it can't be read.
    notes: []const []const u8 = &.{},

    pub const Row = union(enum) {
        heading: []const u8,
        mirror: Mirror,
        add,
        setting: Setting,
        empty: []const u8,
        person: Person,
        add_people,
        add_person,
        issue_setting: IssueSetting,
        patch_setting: PatchSetting,
        view: View,
        send: Send,
    };

    /// A view of `.gitissuez`, of the user's, or both by one name.
    pub const View = struct {
        name: []const u8,
        /// The user's own: the slot it is on.
        slot: ?u8,
        /// list, board, milestones or timeline.
        view: []const u8,
        filter: []const u8,
        shared: enum { no, yes, differs },
    };

    /// `issue.<remote>.send` of the remote syncs go to.
    pub const Send = struct { remote: []const u8, value: ?bool };

    pub const Person = struct {
        key: []const u8,
        /// "Ada Lovelace <ada@acme.org>", what of it there is.
        who: []const u8,
        /// "github ada · codeberg ada-l".
        logins: []const u8,
    };

    pub const IssueSetting = struct {
        setting: rc.IssueSetting,
        /// `.gitissuez`'s; "" when it has none.
        value: []const u8,
        /// This clone's git config's, when it says otherwise.
        overridden: ?[]const u8 = null,
    };

    /// With its value; "" for none.
    pub const PatchSetting = struct { setting: rc.PatchSetting, value: []const u8 };

    pub const Mirror = struct {
        name: []const u8,
        url: []const u8,
        /// Where issues go with several forges (`[mirrors] default`).
        is_default: bool,
        trusted: bool,
        /// What its issues' IDs show with (`gh#40`), when not its name.
        alias: ?[]const u8 = null,
        /// Its issues' IDs show in the list and on cards here.
        shown: bool = true,
        /// Its last change and how much is there.
        detail: []const u8,
    };

    pub const Setting = struct {
        setting: rc.Setting,
        /// "" for none.
        value: []const u8,
        default: bool,
    };

    fn selectable(r: Row) bool {
        return switch (r) {
            .heading, .empty => false,
            else => true,
        };
    }

    pub fn step(p: *MirrorSetup, by: i32) void {
        var n: i64 = p.selected;
        while (true) {
            n += by;
            if (n < 0 or n >= p.rows.len) return;
            if (selectable(p.rows[@intCast(n)])) break;
        }
        p.selected = @intCast(n);
    }

    pub fn first(p: *MirrorSetup) void {
        p.selected = 0;
        if (p.rows.len > 0 and !selectable(p.rows[0])) p.step(1);
    }

    /// The row of the mirror named so, or of the setting.
    pub const Focus = union(enum) {
        mirror: []const u8,
        setting: rc.Setting,
        person: []const u8,
        issue_setting: rc.IssueSetting,
        patch_setting: rc.PatchSetting,
        /// By its slot too: two of the user's can have one name.
        view: struct { name: []const u8, slot: ?u8 },
        send,
    };

    pub fn select(p: *MirrorSetup, what: Focus) void {
        for (p.rows, 0..) |r, n| switch (r) {
            .mirror => |m| if (what == .mirror and std.mem.eql(u8, m.name, what.mirror)) {
                p.selected = @intCast(n);
            },
            .setting => |st| if (what == .setting and st.setting == what.setting) {
                p.selected = @intCast(n);
            },
            .person => |x| if (what == .person and std.mem.eql(u8, x.key, what.person)) {
                p.selected = @intCast(n);
            },
            .issue_setting => |x| if (what == .issue_setting and x.setting == what.issue_setting) {
                p.selected = @intCast(n);
            },
            .patch_setting => |x| if (what == .patch_setting and x.setting == what.patch_setting) {
                p.selected = @intCast(n);
            },
            .view => |v| if (what == .view and v.slot == what.view.slot and
                std.mem.eql(u8, v.name, what.view.name))
            {
                p.selected = @intCast(n);
            },
            .send => if (what == .send) {
                p.selected = @intCast(n);
            },
            else => {},
        };
    }

    fn person(p: *const MirrorSetup) ?Person {
        if (p.selected >= p.rows.len) return null;
        return switch (p.rows[p.selected]) {
            .person => |x| x,
            else => null,
        };
    }

    fn view(p: *const MirrorSetup) ?View {
        if (p.selected >= p.rows.len) return null;
        return switch (p.rows[p.selected]) {
            .view => |v| v,
            else => null,
        };
    }

    /// The forges' names, for a person's logins.
    fn mirrorNames(p: *const MirrorSetup, a: Allocator) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (p.rows) |r| if (r == .mirror) {
            out.append(a, a.dupe(u8, r.mirror.name) catch "") catch {};
        };
        return out.items;
    }

    fn mirrorCount(p: *const MirrorSetup) usize {
        var n: usize = 0;
        for (p.rows) |r| if (r == .mirror) {
            n += 1;
        };
        return n;
    }

    fn mirror(p: *const MirrorSetup) ?Mirror {
        if (p.selected >= p.rows.len) return null;
        return switch (p.rows[p.selected]) {
            .mirror => |m| m,
            else => null,
        };
    }
};

pub fn label(s: rc.Setting) []const u8 {
    return switch (s) {
        .default_mirror => "Default",
        .commit_numbers => "Commit numbers",
        .deletions => "Deletions",
        .max_deletes => "Max deletes",
        .max_writes => "Max writes",
        .priority_label => "Priority label",
        .workflow_label => "Workflow label",
    };
}

/// What a setting does, and what an empty value means.
fn explain(s: rc.Setting) []const u8 {
    return switch (s) {
        .default_mirror => "where issues go with several forges: #n, sending without push access",
        .commit_numbers => "the forge whose numbers commit messages use (Fixes #12)",
        .deletions => "mirror: a delete goes everywhere; hub: deleted here only",
        .max_deletes => "more deletes than this in one run wait for --confirm",
        .max_writes => "writes per forge in one run; a big repository takes several runs",
        .priority_label => "the label prefix priority goes into on the forges",
        .workflow_label => "the label prefix the workflow state goes into",
    };
}

/// A setting's value as shown: none and defaults in words.
fn shown(st: MirrorSetup.Setting) []const u8 {
    if (st.value.len > 0) return st.value;
    return switch (st.setting) {
        .commit_numbers => "the default's",
        else => "none",
    };
}

pub fn key(s: *AppState, p: *MirrorSetup, k: vaxis.Key) Action {
    if (k.matches(K.escape, .{}) or k.matches('q', .{}) or k.matches('F', .{})) {
        s.closeModal();
        return .none;
    }
    if (k.matches(K.down, .{}) or k.matches('j', .{}) or k.matches(K.tab, .{})) {
        p.step(1);
    } else if (k.matches(K.up, .{}) or k.matches('k', .{}) or
        k.matches(K.tab, .{ .shift = true }))
    {
        p.step(-1);
    } else if (k.matches(K.enter, .{}) or k.matches(K.space, .{})) {
        return open(s, p);
    } else if (k.matches('a', .{})) {
        return .{ .mirror_setup = .add_start };
    } else if (k.matches('p', .{})) {
        const m = p.mirror() orelse return s.noted("select a forge first", .{});
        if (p.mirrorCount() < 2)
            return s.noted("{s} is the only forge: issues go there", .{m.name});
        if (m.is_default) return s.noted("{s} is the default", .{m.name});
        return .{ .mirror_setup = .{ .set = .{ .setting = .default_mirror, .value = m.name } } };
    } else if (k.matches('t', .{})) {
        const m = p.mirror() orelse return s.noted("select a forge first", .{});
        return .{ .mirror_setup = .{ .trust = .{ .name = m.name, .on = !m.trusted } } };
    } else if (k.matches('v', .{})) {
        const m = p.mirror() orelse return s.noted("select a forge first", .{});
        return .{ .mirror_setup = .{ .show_ids = .{ .name = m.name, .show = !m.shown } } };
    } else if (k.matches('d', .{})) {
        if (p.person()) |x| {
            confirmRemovePerson(s, x.key);
            return .none;
        }
        if (p.view()) |v| {
            if (v.shared == .no)
                return s.noted("{s} isn't in .gitissuez: X in the view deletes it", .{v.name});
            confirmRemoveView(s, v);
            return .none;
        }
        const m = p.mirror() orelse
            return s.noted("select a forge, a person or a view first", .{});
        confirmRemove(s, m.name);
    }
    return .none;
}

/// ⏎ or a click on a row.
pub fn open(s: *AppState, p: *MirrorSetup) Action {
    if (p.selected >= p.rows.len) return .none;
    switch (p.rows[p.selected]) {
        .add => return .{ .mirror_setup = .add_start },
        .mirror => |m| openActions(s, m, p.mirrorCount()),
        .setting => |st| openSetting(s, p, st),
        .add_people => return .{ .mirror_setup = .add_people },
        .add_person => modal.openPrompt(
            s,
            "Add a person",
            "their name, as commits and the forges' changes are written by them",
            "",
            .{ .mirror = .person_new },
            true,
        ),
        .person => |x| openPersonActions(s, p, x),
        .send => |x| openSend(s, x),
        .view => |v| {
            const slot = v.slot orelse
                return s.noted("{s} is shared already: d removes it from .gitissuez", .{v.name});
            if (v.shared == .yes)
                return s.noted("{s} is in .gitissuez as you have it", .{v.name});
            return .{ .mirror_setup = .{ .view_share = slot } };
        },
        .issue_setting => |x| {
            const hint = s.fmtInput("{s}; empty: the default, {s}", .{
                issueExplain(x.setting), issueDefault(x.setting),
            });
            const purpose: modal.Purpose = .{ .mirror = .{ .issue_setting = x.setting } };
            const value = if (x.value.len > 0) x.value else x.setting.default();
            modal.openPrompt(s, issueLabel(x.setting), hint, value, purpose, true);
        },
        .patch_setting => |x| {
            const hint = s.fmtInput("{s}; empty: {s}", .{
                patchExplain(x.setting), patchDefault(x.setting),
            });
            const purpose: modal.Purpose = .{ .mirror = .{ .patch_setting = x.setting } };
            modal.openPrompt(s, patchLabel(x.setting), hint, x.value, purpose, true);
        },
        .heading, .empty => {},
    }
    return .none;
}

const send_ways = [_]struct { ?bool, []const u8, []const u8 }{
    .{ null, "auto", "as you before the push, with a token you saved; asked when refused" },
    .{ true, "on", "as you in place of the push: for a clone that can't push" },
    .{ false, "off", "never as you: the mirror posts everything, and nothing is asked" },
};

fn sendWay(value: ?bool) usize {
    return if (value) |v| @as(usize, if (v) 1 else 2) else 0;
}

/// auto, on, off: how this clone sends to the forge as you.
fn openSend(s: *AppState, x: MirrorSetup.Send) void {
    const remote = s.fmtInput("{s}", .{x.remote});
    s.closeModal();
    const a = s.modalArena();
    const options = a.alloc(modal.Menu.Option, send_ways.len) catch
        return s.fail("out of memory", .{});
    for (send_ways, options) |way, *o| o.* = .{
        .label = std.fmt.allocPrint(a, "{s}: {s}", .{ way[1], way[2] }) catch "",
        .value = way[1],
    };
    const now = sendWay(x.value);
    options[now].current = true;
    s.openModal(.{ .menu = .{
        .title = std.fmt.allocPrint(a, "Send to the forge as you ({s})", .{remote}) catch "",
        .options = options,
        .selected = @intCast(now),
        .purpose = .{ .mirror = .{ .send = a.dupe(u8, remote) catch "" } },
    } });
}

/// A click on the bar: add, default, trust, show IDs, remove.
pub fn button(s: *AppState, p: *MirrorSetup, n: u16) Action {
    const keys = [_]u21{ 'a', 'p', 't', 'v', 'd' };
    if (n >= keys.len) return .none;
    return key(s, p, .{ .codepoint = keys[n] });
}

/// The `option` field of a mirror row's "show IDs" box.
pub const checkbox_field = 2;

/// A click on the "show IDs" box of row `n`: toggled, that row selected.
pub fn toggleIds(s: *AppState, p: *MirrorSetup, n: u16) Action {
    _ = s;
    if (n >= p.rows.len) return .none;
    const m = switch (p.rows[n]) {
        .mirror => |m| m,
        else => return .none,
    };
    p.selected = n;
    return .{ .mirror_setup = .{ .show_ids = .{ .name = m.name, .show = !m.shown } } };
}

fn confirmRemove(s: *AppState, name: []const u8) void {
    const kept = s.fmtInput("{s}", .{name});
    s.closeModal();
    modal.openConfirm(s, s.fmtInput("Remove the forge {s}?", .{kept}), &.{
        "It goes from .gitissuez, with its logins in [person] sections,",
        "and this clone stops trusting it. Its issues stay, here and there;",
        "its state stays in refs/issuez-mirror/ until you delete it.",
    }, &.{
        .{ .label = "Keep it", .action = .{ .mirror_setup = .open } },
        .{ .label = "Remove", .action = .{ .mirror_setup = .{ .remove = forModal(s, kept) } } },
    });
}

fn confirmRemovePerson(s: *AppState, key_name: []const u8) void {
    const kept = s.fmtInput("{s}", .{key_name});
    s.closeModal();
    modal.openConfirm(s, s.fmtInput("Remove the person {s}?", .{kept}), &.{
        "Their [person] section goes from .gitissuez: the forges' changes of",
        "theirs are written as the forges' noreply addresses from then on.",
    }, &.{
        .{ .label = "Keep", .action = .{ .mirror_setup = .open } },
        .{
            .label = "Remove",
            .action = .{ .mirror_setup = .{ .person_remove = forModal(s, kept) } },
        },
    });
}

fn confirmRemoveView(s: *AppState, v: MirrorSetup.View) void {
    const kept = s.fmtInput("{s}", .{v.name});
    const here = if (v.slot) |slot|
        s.fmtInput("Yours stays, on {c}.", .{custom_view.keys[slot]})
    else
        "It goes here now.";
    s.closeModal();
    modal.openConfirm(s, s.fmtInput("Remove the view {s} from .gitissuez?", .{kept}), &.{
        here,
        "It goes for everyone else once you commit and push the file.",
    }, &.{
        .{ .label = "Keep it", .action = .{ .mirror_setup = .open } },
        .{
            .label = "Remove",
            .action = .{ .mirror_setup = .{ .view_remove = forModal(s, kept) } },
        },
    });
}

/// A person: their name, email, a login per forge, or removing them.
fn openPersonActions(s: *AppState, p: *const MirrorSetup, x: MirrorSetup.Person) void {
    const ia = s.input_arena.allocator();
    const names = p.mirrorNames(ia);
    const key_name = s.fmtInput("{s}", .{x.key});
    s.closeModal();
    const a = s.modalArena();
    var options: std.ArrayList(modal.Menu.Option) = .empty;
    options.append(a, .{ .label = "Name…", .value = "name" }) catch {};
    options.append(a, .{ .label = "Email…", .value = "email" }) catch {};
    for (names) |n| options.append(a, .{
        .label = std.fmt.allocPrint(a, "Login on {s}…", .{n}) catch "",
        .value = std.fmt.allocPrint(a, "login:{s}", .{n}) catch "",
    }) catch {};
    options.append(a, .{ .label = "Remove…", .value = "remove" }) catch {};
    s.openModal(.{ .menu = .{
        .title = std.fmt.allocPrint(a, "Person {s}", .{key_name}) catch "",
        .options = options.items,
        .purpose = .{ .mirror = .{ .person_actions = a.dupe(u8, key_name) catch "" } },
    } });
}

pub fn patchLabel(st: rc.PatchSetting) []const u8 {
    return switch (st) {
        .required_approvals => "Approvals",
        .default_base => "Base branch",
    };
}

fn patchExplain(st: rc.PatchSetting) []const u8 {
    return switch (st) {
        .required_approvals => "how many a merge takes, unless it is forced",
        .default_base => "where new patches go",
    };
}

fn patchDefault(st: rc.PatchSetting) []const u8 {
    return switch (st) {
        .required_approvals => "0, none",
        .default_base => "the remote's default branch",
    };
}

pub fn issueLabel(st: rc.IssueSetting) []const u8 {
    return switch (st) {
        .workflow_states => "Workflow states",
        .done_states => "Done states",
        .work_days => "Work days",
        .hours_per_day => "Hours per day",
    };
}

fn issueExplain(st: rc.IssueSetting) []const u8 {
    return switch (st) {
        .workflow_states => "the workflow states, in order, comma-separated",
        .done_states => "states besides closed that count as done",
        .work_days => "the days work happens on, for schedules: mon,tue,wed,thu,fri",
        .hours_per_day => "the hours of a work day (1 to 24), for schedules",
    };
}

fn issueDefault(st: rc.IssueSetting) []const u8 {
    const d = st.default();
    return if (d.len > 0) d else "every day";
}

/// `count`: the forges; with one, it is the default anyway.
fn openActions(s: *AppState, m: MirrorSetup.Mirror, count: usize) void {
    const name = s.fmtInput("{s}", .{m.name});
    const is_default = m.is_default;
    const trusted = m.trusted;
    const ids_shown = m.shown;
    s.closeModal();
    const a = s.modalArena();
    const all = a.alloc(modal.Menu.Option, 6) catch return s.fail("out of memory", .{});
    all[0] = .{
        .label = if (is_default) "The default: issues go there" else "Make it the default",
        .value = "default",
        .current = is_default,
    };
    all[1] = if (trusted)
        .{ .label = "Stop trusting it in this clone", .value = "untrust" }
    else
        .{ .label = "Trust it in this clone", .value = "trust" };
    all[2] = .{ .label = "Change its URL…", .value = "url" };
    all[3] = .{ .label = "Its alias (gh in gh#40)…", .value = "alias" };
    all[4] = if (ids_shown)
        .{ .label = "Hide its issue IDs here (v)", .value = "hide" }
    else
        .{ .label = "Show its issue IDs here (v)", .value = "show" };
    all[5] = .{ .label = "Remove it…", .value = "remove" };
    s.openModal(.{ .menu = .{
        .title = std.fmt.allocPrint(a, "Forge {s}", .{name}) catch "",
        .options = if (count > 1) all else all[1..],
        .purpose = .{ .mirror = .{ .actions = a.dupe(u8, name) catch "" } },
    } });
}

fn openSetting(s: *AppState, p: *const MirrorSetup, st: MirrorSetup.Setting) void {
    switch (st.setting) {
        .default_mirror, .commit_numbers, .deletions => {
            // The choices: the forges, or the two ways.
            const names = p.mirrorNames(s.input_arena.allocator());
            const value = s.fmtInput("{s}", .{st.value});
            s.closeModal();
            const a = s.modalArena();
            var options: std.ArrayList(modal.Menu.Option) = .empty;
            if (st.setting == .deletions) {
                const ways = [_]modal.Menu.Option{
                    .{ .label = "mirror: a delete goes everywhere", .value = "mirror" },
                    .{ .label = "hub: deleted here only", .value = "hub" },
                };
                options.appendSlice(a, &ways) catch {};
            } else {
                const none = if (st.setting == .default_mirror)
                    "none: the only forge, if there is one"
                else
                    "the default's";
                options.append(a, .{ .label = none, .value = "" }) catch {};
                for (names) |n| {
                    const kept = a.dupe(u8, n) catch "";
                    options.append(a, .{ .label = kept, .value = kept }) catch {};
                }
            }
            var selected: u16 = 0;
            for (options.items, 0..) |*o, n| if (std.mem.eql(u8, o.value, value)) {
                o.current = true;
                selected = @intCast(n);
            };
            s.openModal(.{ .menu = .{
                .title = label(st.setting),
                .options = options.items,
                .selected = selected,
                .purpose = .{ .mirror = .{ .setting = st.setting } },
            } });
        },
        else => {
            const hint = s.fmtInput("{s}; empty: the default, {s}", .{
                explain(st.setting), st.setting.default(),
            });
            const purpose: modal.Purpose = .{ .mirror = .{ .setting = st.setting } };
            modal.openPrompt(s, label(st.setting), hint, st.value, purpose, true);
        },
    }
}

/// `text` in the open dialog's arena: what an answer carries lives as
/// long as the dialog.
fn forModal(s: *AppState, text: []const u8) []const u8 {
    return s.modalArena().dupe(u8, text) catch "";
}

/// The add flow's first step without remotes to offer, or "Another URL…".
pub fn openUrlPrompt(s: *AppState, value: []const u8) void {
    modal.openPrompt(
        s,
        "Add a forge",
        "its URL as you'd open it (https://codeberg.org/acme/app), a git remote's, " ++
            "or forgejo:owner/repo",
        value,
        .{ .mirror = .input },
        true,
    );
}

/// Which forge runs `host`: asked of a URL on an instance not known.
pub fn openForgeMenu(s: *AppState, input: []const u8, host: []const u8) void {
    const in = s.fmtInput("{s}", .{input});
    const title = s.fmtInput("Which forge is {s}?", .{host});
    s.closeModal();
    const a = s.modalArena();
    const options = a.alloc(modal.Menu.Option, 3) catch return s.fail("out of memory", .{});
    options[0] = .{ .label = "Forgejo (Codeberg's)", .value = "forgejo" };
    options[1] = .{ .label = "Gitea", .value = "gitea" };
    options[2] = .{ .label = "GitHub Enterprise", .value = "github" };
    s.openModal(.{ .menu = .{
        .title = a.dupe(u8, title) catch "",
        .options = options,
        .purpose = .{ .mirror = .{ .forge = a.dupe(u8, in) catch "" } },
    } });
}

/// The name for the new mirror, the proposal filled in.
pub fn openNamePrompt(s: *AppState, url: []const u8, proposal: []const u8) void {
    const kept = s.fmtInput("{s}", .{url});
    modal.openPrompt(
        s,
        s.fmtInput("Name for {s}", .{kept}),
        "for good: it names the mirror's state, its trust and people's logins; " ++
            "letters, digits and -",
        proposal,
        .{ .mirror = .input },
        true,
    );
    // The URL in the new dialog's own arena.
    if (s.modal) |*m| if (m.* == .prompt) {
        m.prompt.purpose = .{ .mirror = .{ .name = s.modalArena().dupe(u8, kept) catch "" } };
    };
}

/// A prompt's answer, for this screen.
pub fn promptSubmit(s: *AppState, purpose: Purpose, t: []const u8) Action {
    switch (purpose) {
        .input => {
            if (t.len == 0) return s.failed("a URL, or esc", .{});
            return .{ .mirror_setup = .{ .add = .{ .input = t } } };
        },
        .name => |url| {
            if (!rc.validMirrorName(t)) return s.failed(
                "a name is a letter, then letters, digits and -, at most 64",
                .{},
            );
            return .{ .mirror_setup = .{ .add_named = .{ .name = t, .url = url } } };
        },
        .url => |name| {
            if (t.len == 0) return s.failed("a URL, or esc", .{});
            return .{ .mirror_setup = .{ .url = .{ .name = name, .input = t } } };
        },
        .alias => |name| {
            const value = std.mem.trim(u8, t, " \t");
            if (value.len > 0 and !rc.validMirrorName(value)) return s.failed(
                "an alias is a letter, then letters, digits and -; empty: none",
                .{},
            );
            return .{ .mirror_setup = .{ .alias = .{ .name = name, .value = value } } };
        },
        .setting => |st| return .{ .mirror_setup = .{
            .set = .{ .setting = st, .value = if (t.len == 0) st.default() else t },
        } },
        .person_new => {
            if (t.len == 0) return s.failed("a name, or esc", .{});
            return .{ .mirror_setup = .{ .add_person = t } };
        },
        .person_name => |key_name| return .{ .mirror_setup = .{
            .person_field = .{ .person = key_name, .email = false, .value = t },
        } },
        .person_email => |key_name| return .{ .mirror_setup = .{
            .person_field = .{ .person = key_name, .email = true, .value = t },
        } },
        .person_logins => |pl| return .{ .mirror_setup = .{
            .person_logins = .{ .person = pl.person, .mirror = pl.mirror, .logins = t },
        } },
        .issue_setting => |st| return .{ .mirror_setup = .{
            .issue_set = .{ .setting = st, .value = t },
        } },
        .patch_setting => |st| return .{ .mirror_setup = .{
            .patch_set = .{ .setting = st, .value = t },
        } },
        .pick, .forge, .actions, .person_actions, .send => return .none,
    }
}

/// A menu's choice, for this screen.
pub fn menuSubmit(s: *AppState, purpose: Purpose, o: modal.Menu.Option) Action {
    switch (purpose) {
        .pick => {
            if (o.other) {
                openUrlPrompt(s, "");
                return .none;
            }
            return .{ .mirror_setup = .{ .add = .{ .input = o.value } } };
        },
        .forge => |input| return .{ .mirror_setup = .{
            .add = .{ .input = input, .forge = Forge.parse(o.value) },
        } },
        .setting => |st| {
            if (o.current) {
                s.closeModal();
                return .{ .mirror_setup = .open };
            }
            return .{ .mirror_setup = .{ .set = .{ .setting = st, .value = o.value } } };
        },
        .actions => |name| {
            if (std.mem.eql(u8, o.value, "default")) {
                if (o.current) return .{ .mirror_setup = .open };
                return .{ .mirror_setup = .{
                    .set = .{ .setting = .default_mirror, .value = name },
                } };
            }
            if (std.mem.eql(u8, o.value, "trust") or std.mem.eql(u8, o.value, "untrust")) {
                return .{ .mirror_setup = .{
                    .trust = .{ .name = name, .on = o.value[0] == 't' },
                } };
            }
            if (std.mem.eql(u8, o.value, "remove")) {
                confirmRemove(s, name);
                return .none;
            }
            if (std.mem.eql(u8, o.value, "show") or std.mem.eql(u8, o.value, "hide")) {
                return .{ .mirror_setup = .{
                    .show_ids = .{ .name = name, .show = o.value[0] == 's' },
                } };
            }
            if (std.mem.eql(u8, o.value, "alias")) {
                const kept_name = s.fmtInput("{s}", .{name});
                modal.openPrompt(
                    s,
                    s.fmtInput("Alias of {s}", .{kept_name}),
                    "what its issues' IDs show with, gh for gh#40, and a name for it; " ++
                        "empty: its name",
                    "",
                    .{ .mirror = .input },
                    true,
                );
                if (s.modal) |*md| if (md.* == .prompt) {
                    md.prompt.purpose = .{ .mirror = .{ .alias = forModal(s, kept_name) } };
                };
                return .none;
            }
            // url: the prompt, with what it is.
            const kept = s.fmtInput("{s}", .{name});
            modal.openPrompt(
                s,
                s.fmtInput("URL of {s}", .{kept}),
                "forgejo:owner/repo, github:owner/repo, or one you'd open; " ++
                    "this clone trusts the new one",
                "",
                .{ .mirror = .input },
                true,
            );
            if (s.modal) |*m| if (m.* == .prompt) {
                m.prompt.purpose = .{ .mirror = .{ .url = forModal(s, kept) } };
            };
            return .none;
        },
        .person_actions => |key_name| {
            if (std.mem.eql(u8, o.value, "remove")) {
                confirmRemovePerson(s, key_name);
                return .none;
            }
            const kept = s.fmtInput("{s}", .{key_name});
            if (std.mem.startsWith(u8, o.value, "login:")) {
                const mirror_name = s.fmtInput("{s}", .{o.value["login:".len..]});
                modal.openPrompt(
                    s,
                    s.fmtInput("Login of {s} on {s}", .{ kept, mirror_name }),
                    "their login there; more for old accounts (the first is written to); " ++
                        "empty: none",
                    "",
                    .{ .mirror = .input },
                    true,
                );
                if (s.modal) |*m| if (m.* == .prompt) {
                    m.prompt.purpose = .{ .mirror = .{ .person_logins = .{
                        .person = forModal(s, kept),
                        .mirror = forModal(s, mirror_name),
                    } } };
                };
                return .none;
            }
            const email = std.mem.eql(u8, o.value, "email");
            modal.openPrompt(
                s,
                s.fmtInput("{s} of {s}", .{ if (email) "Email" else "Name", kept }),
                if (email) "the email changes of theirs on a forge are written with; " ++
                    "empty: the forge's noreply address" else "as git writes their changes",
                "",
                .{ .mirror = .input },
                true,
            );
            if (s.modal) |*m| if (m.* == .prompt) {
                m.prompt.purpose = if (email)
                    .{ .mirror = .{ .person_email = forModal(s, kept) } }
                else
                    .{ .mirror = .{ .person_name = forModal(s, kept) } };
            };
            return .none;
        },
        .send => |remote| {
            const value: ?bool = for (send_ways) |way| {
                if (std.mem.eql(u8, way[1], o.value)) break way[0];
            } else null;
            return .{ .mirror_setup = .{ .send = .{ .remote = remote, .value = value } } };
        },
        .input, .name, .url, .alias, .person_new, .person_name, .person_email => return .none,
        .person_logins, .issue_setting, .patch_setting => return .none,
    }
}

pub fn draw(f: ui.Frame, win: ui.Window, p: *MirrorSetup) Allocator.Error!void {
    // As tall as what it holds: the intro, notes, rows, the bar.
    const want: usize = 2 + p.notes.len + 1 + p.rows.len + 2 + 2;
    const tall: u16 = @intCast(@min(@as(usize, win.height -| 2), want));
    const box = ui.centered(win, @min(win.width -| 4, 104), tall);
    const inner = ui.panel(box, "Repository  .gitissuez", .{ .bg = palette.panel_bg });
    const bg = palette.panel_bg;
    const mt: ui.Style = .{ .fg = palette.muted, .bg = bg };
    _ = ui.text(
        inner,
        1,
        0,
        "The repository's forges, people, settings and views; commit .gitissuez to share them.",
        mt,
    );
    var top: u16 = 1;
    for (p.notes) |n| {
        _ = ui.text(inner, 1, top, n, .{ .fg = palette.err, .bg = bg });
        top += 1;
    }
    top += 1;
    const rows_h: u16 = inner.height -| (top + 3);
    ui.keepInView(&p.scroll, p.selected, rows_h);
    // The forges' boxes in one column: after the longest name and alias.
    var names_w: u16 = 0;
    for (p.rows) |r| if (r == .mirror) {
        const m = r.mirror;
        var w = inner.gwidth(m.name);
        if (m.alias) |x| w += inner.gwidth(x) + 3;
        names_w = @max(names_w, w);
    };
    var y: u16 = 0;
    while (y < rows_h and p.scroll + y < p.rows.len) : (y += 1) {
        const n = p.scroll + y;
        const row = inner.child(.{ .y_off = top + y, .height = 1 });
        const sel = n == p.selected;
        const rbg: vaxis.Color = if (sel) palette.accent_bg else bg;
        if (sel) row.fill(.{ .style = .{ .bg = rbg } });
        // A mirror's "show its IDs" box: a click toggles it.
        var checkbox: ?ui.Window = null;
        switch (p.rows[n]) {
            .heading => |h| {
                _ = ui.text(row, 1, 0, h, .{ .fg = palette.accent, .bg = bg, .bold = true });
            },
            .empty => |e| {
                _ = ui.text(row, 3, 0, e, .{ .fg = palette.faint, .bg = bg, .italic = true });
            },
            .add => {
                const st: ui.Style = .{ .fg = palette.accent, .bg = rbg, .bold = sel };
                _ = ui.text(row, 3, 0, "+ Add a forge…", st);
            },
            .mirror => |m| {
                var cells: ui.Line = .{ .f = f, .win = row, .x = 3 };
                cells.text(if (m.is_default) "★ " else "  ", .{ .fg = palette.accent, .bg = rbg });
                cells.text(m.name, .{ .bg = rbg, .bold = true });
                const id_style: ui.Style = .{ .fg = palette.id, .bg = rbg };
                if (m.alias) |x| cells.text(f.fmt(" ({s})", .{x}), id_style);
                // "★ " and the longest name, then two spaces.
                cells.x = @max(cells.x, 3 + 2 + names_w) + 2;
                // Its issues' IDs in the list and on cards, for you here.
                const box_x = cells.x;
                cells.text(if (m.shown) "[x] " else "[ ] ", .{
                    .fg = if (m.shown) palette.ok else palette.muted,
                    .bg = rbg,
                    .bold = true,
                });
                cells.text("show IDs", .{ .fg = palette.muted, .bg = rbg });
                checkbox = row.child(.{ .x_off = box_x, .width = cells.x -| box_x, .height = 1 });
                cells.x += 2;
                cells.text(m.url, .{ .fg = palette.medium, .bg = rbg });
                cells.x += 2;
                if (m.is_default) {
                    cells.text("default · ", .{ .fg = palette.muted, .bg = rbg });
                }
                if (m.trusted) {
                    cells.text("trusted here", .{ .fg = palette.ok, .bg = rbg });
                } else {
                    cells.text("not trusted here (t)", .{ .fg = palette.err, .bg = rbg });
                }
                cells.x += 2;
                cells.text(m.detail, .{ .fg = palette.faint, .bg = rbg });
                if (sel) {
                    cells.x += 3;
                    cells.text(
                        "show IDs (v): its issues' IDs, like gh#40, in the list and on cards, " ++
                            "for you here",
                        .{ .fg = palette.muted, .bg = rbg },
                    );
                }
            },
            .add_people => {
                const st: ui.Style = .{ .fg = palette.accent, .bg = rbg, .bold = sel };
                _ = ui.text(row, 3, 0, "+ Add the people the forges saw…", st);
            },
            .add_person => {
                const st: ui.Style = .{ .fg = palette.accent, .bg = rbg, .bold = sel };
                _ = ui.text(row, 3, 0, "+ Add a person…", st);
            },
            .person => |x| {
                var cells: ui.Line = .{ .f = f, .win = row, .x = 3 };
                cells.text(x.key, .{ .bg = rbg, .bold = true });
                cells.x += 2;
                cells.text(x.who, .{ .bg = rbg });
                cells.x += 2;
                cells.text(x.logins, .{ .fg = palette.medium, .bg = rbg });
            },
            .issue_setting => |x| {
                _ = ui.text(row, 3, 0, issueLabel(x.setting), .{ .bg = rbg, .bold = sel });
                var cells: ui.Line = .{ .f = f, .win = row, .x = 21 };
                const default = x.value.len == 0;
                const value = if (default) issueDefault(x.setting) else x.value;
                const fg: vaxis.Color = if (default) palette.medium else .default;
                cells.text(value, .{ .fg = fg, .bg = rbg, .bold = !default });
                if (default) {
                    cells.x += 2;
                    cells.text("(default)", .{ .fg = palette.faint, .bg = rbg });
                }
                if (x.overridden) |o| {
                    cells.x += 2;
                    cells.text(f.fmt("this clone's git config: {s}", .{o}), .{
                        .fg = palette.err,
                        .bg = rbg,
                    });
                } else if (sel) {
                    cells.x += 3;
                    cells.text(issueExplain(x.setting), .{ .fg = palette.muted, .bg = rbg });
                }
            },
            .patch_setting => |x| {
                _ = ui.text(row, 3, 0, patchLabel(x.setting), .{ .bg = rbg, .bold = sel });
                var cells: ui.Line = .{ .f = f, .win = row, .x = 21 };
                const default = std.mem.eql(u8, x.value, x.setting.default());
                cells.text(if (default) patchDefault(x.setting) else x.value, .{
                    .fg = if (default) palette.medium else .default,
                    .bg = rbg,
                    .bold = !default,
                });
                if (sel) {
                    cells.x += 3;
                    cells.text(patchExplain(x.setting), .{ .fg = palette.muted, .bg = rbg });
                }
            },
            .view => |v| {
                var cells: ui.Line = .{ .f = f, .win = row, .x = 3 };
                const mark = if (v.slot) |slot| custom_view.keys[slot .. slot + 1] else "⌂";
                cells.text(mark, .{ .fg = palette.muted, .bg = rbg });
                cells.x += 1;
                cells.text(v.name, .{ .bg = rbg, .bold = true });
                cells.x += 2;
                switch (v.shared) {
                    .no => cells.text("yours only (⏎ shares it)", .{
                        .fg = palette.muted,
                        .bg = rbg,
                    }),
                    .yes => cells.text("shared", .{ .fg = palette.ok, .bg = rbg }),
                    .differs => cells.text("shared, but yours differs (⏎ writes yours)", .{
                        .fg = palette.err,
                        .bg = rbg,
                    }),
                }
                cells.x += 2;
                cells.text(v.view, .{ .fg = palette.medium, .bg = rbg });
                cells.x += 2;
                cells.text(v.filter, .{ .fg = palette.faint, .bg = rbg });
            },
            .send => |x| {
                _ = ui.text(row, 3, 0, "Send as you", .{ .bg = rbg, .bold = sel });
                var cells: ui.Line = .{ .f = f, .win = row, .x = 21 };
                const way = send_ways[sendWay(x.value)];
                const fg: vaxis.Color = if (x.value == null) palette.medium else .default;
                cells.text(way[1], .{ .fg = fg, .bg = rbg, .bold = x.value != null });
                if (x.value == null) {
                    cells.x += 2;
                    cells.text("(default)", .{ .fg = palette.faint, .bg = rbg });
                }
                if (sel) {
                    cells.x += 3;
                    cells.text(way[2], .{ .fg = palette.muted, .bg = rbg });
                }
            },
            .setting => |st| {
                _ = ui.text(row, 3, 0, label(st.setting), .{ .bg = rbg, .bold = sel });
                var cells: ui.Line = .{ .f = f, .win = row, .x = 21 };
                const fg: vaxis.Color = if (st.default) palette.medium else .default;
                cells.text(shown(st), .{ .fg = fg, .bg = rbg, .bold = !st.default });
                if (st.default) {
                    cells.x += 2;
                    cells.text("(default)", .{ .fg = palette.faint, .bg = rbg });
                }
                if (sel) {
                    cells.x += 3;
                    cells.text(explain(st.setting), .{ .fg = palette.muted, .bg = rbg });
                }
            },
        }
        try f.hit(row, .{ .modal = .{ .choice = @intCast(n) } });
        // Over the row's: the box toggles, the rest of the row selects.
        if (checkbox) |w| if (n <= std.math.maxInt(u8))
            try f.hit(w, .option(checkbox_field, @intCast(n)));
    }
    const bar = inner.height -| 1;
    var acts: ui.Line = .{ .f = f, .win = inner, .x = 1, .y = bar };
    const labels = [_][]const u8{
        "Add a forge  a",
        "Default  p",
        "Trust  t",
        "Show IDs  v",
        "Remove  d",
    };
    for (labels, 0..) |l, i| {
        try acts.button(l, .option(1, @intCast(i)), ui.buttonStyle(i == 0));
        acts.x += 1;
    }
    const close = "Close  esc";
    const x = inner.width -| (inner.gwidth(close) + 3);
    _ = try ui.button(f, inner, x, bar, close, .{ .modal = .cancel }, ui.buttonStyle(false));
}
