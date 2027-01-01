//! The TUI over one repository: the UI state, the store, and carrying out
//! the actions input produces.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");

const ui = @import("ui.zig");
const store_mod = @import("store.zig");
const State = @import("State.zig");
const sync_job = @import("sync_job.zig");
const merge_job = @import("merge_job.zig");
const modal = @import("modal.zig");
const milestone_view = @import("milestone_view.zig");
const filter = @import("issuez").filter;
const timeline_edit = @import("timeline_edit.zig");
const star = @import("star.zig");
const custom_view = @import("custom_view.zig");
const user_state = @import("user_state.zig");
const import_job = @import("import_job.zig");
const mirror_setup = @import("mirror_setup.zig");
const rc = issuez.repo_config;
const Forge = issuez.import.contract.Forge;

const core = issuez.format.core;
const shortId = issuez.format.uuid.shortId;

pub fn App(comptime B: type) type {
    return struct {
        const Self = @This();
        pub const Store = store_mod.Store(B);

        store: Store,
        state: State,
        /// Runs syncs in the background; null runs them here, which the
        /// tests do on the simulator.
        runner: ?Runner = null,
        /// Checks for and gives the star the notice asks for, in the
        /// background; null never asks, as in the tests.
        star_runner: ?StarRunner = null,
        /// For syncs run here: the simulator keeps what they write in
        /// it, so it lives as long as the app and is never reset. It
        /// grows with each sync, which only tests run.
        inline_arena: std.heap.ArenaAllocator,
        /// `state.patch_info`'s.
        patch_arena: std.heap.ArenaAllocator,
        /// Writes the user's views to the state file; null keeps them for
        /// the session, as in the tests.
        views_store: ?ViewsStore = null,
        /// Runs imports: reads the source into a plan, writes what is
        /// picked. Null: importing isn't there.
        import_runner: ?ImportRunner = null,
        /// Runs `git issue sync` with the mirrors for the sync panel's `m`; it posts its
        /// result back to `mirrorDone`. Null: mirroring isn't there.
        mirror_runner: ?MirrorRunner = null,
        /// Edits descriptions and comments in the user's editor, in the
        /// background; null edits them in the dialog, as in the tests.
        editor_runner: ?EditorRunner = null,
        /// Opens a file of the work tree in the user's editor.
        code_opener: ?CodeOpener = null,
        /// Checks a token with its forge and saves it, in the background;
        /// posts back to `signedIn`. Null: no signing in here.
        sign_in_runner: ?SignInRunner = null,
        /// The token prompt's forge, and what runs again once signed in.
        sign_in: SignIn = .{},
        /// Asked this session for the token that posts as you.
        asked_as_you: bool = false,

        pub const SignInRunner = struct {
            context: *anyopaque,
            /// `issuez.auth.login`; error.SignInRunning when one runs.
            start: *const fn (
                context: *anyopaque,
                forge: Forge,
                host: []const u8,
                token: []const u8,
            ) anyerror!void,
        };

        /// A token prompt's forge and host, and what to do again with
        /// the token: an import of `text`, a sync with the remote `text`,
        /// the mirrors.
        pub const SignIn = struct {
            forge: Forge = .github,
            host_buf: [128]u8 = undefined,
            host_len: u8 = 0,
            retry: Retry = .none,
            text_buf: [256]u8 = undefined,
            text_len: u16 = 0,

            pub const Retry = union(enum) { none, import, sync: sync_job.Kind, mirror };

            pub fn host(p: *const SignIn) []const u8 {
                return p.host_buf[0..p.host_len];
            }

            pub fn text(p: *const SignIn) []const u8 {
                return p.text_buf[0..p.text_len];
            }
        };

        pub const MirrorRunner = struct {
            context: *anyopaque,
            /// error.MirrorRunning when one is running already.
            start: *const fn (context: *anyopaque, remote: ?[]const u8) anyerror!void,
        };

        /// Each posts its result back: `plan` to `importPlanned`, `apply`
        /// to `importDone`. A runner without a thread of its own calls
        /// back before it returns.
        pub const ImportRunner = struct {
            context: *anyopaque,
            /// The prompt's text, checked by `import_job.parseSource`.
            plan: *const fn (context: *anyopaque, source: []const u8) anyerror!void,
            /// One flag per item of the plan.
            apply: *const fn (context: *anyopaque, selected: []const bool) anyerror!void,
        };

        /// The result comes back to `editorDone`.
        pub const EditorRunner = struct {
            context: *anyopaque,
            /// `text` into the file `name`, opened in the editor.
            start: *const fn (
                context: *anyopaque,
                name: []const u8,
                text: []const u8,
            ) anyerror!void,
            /// No result comes back.
            cancel: *const fn (context: *anyopaque) void,
        };

        pub const CodeOpener = struct {
            context: *anyopaque,
            /// `path` from the top of the work tree. Returns at once.
            open: *const fn (context: *anyopaque, path: []const u8, line: u32) anyerror!void,
        };

        pub const Runner = struct {
            context: *anyopaque,
            /// error.SyncRunning when one is running already.
            start: *const fn (
                context: *anyopaque,
                remote: []const u8,
                kind: sync_job.Kind,
                auto: bool,
                fetched: bool,
            ) anyerror!void,
            /// Merges a patch; the result goes to `patchMerged`.
            merge: *const fn (
                context: *anyopaque,
                remote: ?[]const u8,
                ask: *const merge_job.Ask,
            ) anyerror!void,
        };

        /// Each posts its result back: to `starChecked`, `starDone`.
        pub const StarRunner = struct {
            context: *anyopaque,
            check: *const fn (context: *anyopaque) anyerror!void,
            star: *const fn (context: *anyopaque, gh: bool) anyerror!void,
            /// "Never", written down at once.
            decline: *const fn (context: *anyopaque) void,
        };

        pub const ViewsStore = struct {
            context: *anyopaque,
            /// False when they couldn't be written.
            save: *const fn (context: *anyopaque, views: []const custom_view.Saved) bool,
            /// The templates, in `a`; null when they can't be read.
            templates: *const fn (context: *anyopaque, a: Allocator) ?[]const user_state.Template,
            /// `views` as the template `name`, in place of one of that name;
            /// null drops it. False when it couldn't be written.
            set_template: *const fn (
                context: *anyopaque,
                name: []const u8,
                views: ?[]const custom_view.Saved,
            ) bool,
        };

        /// In place: the state points into the store.
        pub fn init(self: *Self, gpa: Allocator, backend: *B) void {
            self.store = .init(gpa, backend);
            self.state = .init(gpa, &self.store.snap);
            self.runner = null;
            self.star_runner = null;
            self.views_store = null;
            self.import_runner = null;
            self.mirror_runner = null;
            self.editor_runner = null;
            self.code_opener = null;
            self.sign_in_runner = null;
            self.sign_in = .{};
            self.asked_as_you = false;
            self.inline_arena = .init(gpa);
            self.patch_arena = .init(gpa);
        }

        pub fn deinit(self: *Self) void {
            self.inline_arena.deinit();
            self.patch_arena.deinit();
            self.state.deinit();
            self.store.deinit();
            self.* = undefined;
        }

        pub fn draw(self: *Self, win: ui.Window, now_s: i64) Allocator.Error!void {
            assert(self.state.snap == &self.store.snap);
            self.readPatch();
            self.readDiff();
            try self.state.draw(win, now_s);
        }

        /// What the snapshot doesn't have of the patch shown, unless it is
        /// here already.
        fn readPatch(self: *Self) void {
            const s = &self.state;
            if (s.view != .detail) return;
            const issue = &s.snap.issues[s.detail.issue(s.snap) orelse return];
            if (issue.patch == null) return;
            const rules = s.patch_config.rules();
            const generation = self.store.generation;
            if (s.patch_info.isOf(issue.id, generation, rules)) return;
            _ = self.patch_arena.reset(.retain_capacity);
            const a = self.patch_arena.allocator();
            var info: @TypeOf(s.patch_info) = .{
                .id = .of(issue.id),
                .generation = generation,
                .rules = rules,
            };
            self.store.readPatch(a, issue.id, rules, &info) catch |e| {
                var buf: [400]u8 = undefined;
                info.problem = a.dupe(u8, self.store.describe(e, &buf)) catch "out of memory";
            };
            s.patch_info = info;
        }

        /// The change the diff view shows, unless it is here already.
        fn readDiff(self: *Self) void {
            const s = &self.state;
            if (s.view != .diff) return;
            const d = &s.diff;
            const tip = s.tipOf(d.id.slice()) orelse return;
            if (!d.wants(tip)) return;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            const data = self.store.readDiff(arena.allocator(), d.id.slice(), d.ask) catch |e| {
                arena.deinit();
                var buf: [400]u8 = undefined;
                return d.fail(tip, self.store.describe(e, &buf));
            };
            d.adopt(arena, data, tip);
        }

        /// False once the user quits.
        pub fn handle(self: *Self, input: State.Input, now_ms: i64) Allocator.Error!bool {
            const action = try self.state.handle(input, now_ms);
            return self.perform(action);
        }

        /// Reads the repository again, keeping what is shown. Quietly: for
        /// when the terminal gets the focus back.
        pub fn refresh(self: *Self) void {
            self.store.reload() catch |e| self.failWith(e);
        }

        /// Someone else may have written: the watcher saw the refs or
        /// `settings` (git config) change, or the terminal got the focus
        /// back. Reloads if the refs moved, keeping what is shown, and
        /// says what changed unless an error is showing.
        pub fn changedElsewhere(self: *Self, settings: bool) void {
            const s = &self.state;
            if (settings) self.loadTeamViews();
            // Branches and drafts are no versions of a patch.
            s.patch_info.id = .{};
            if (s.view == .diff) if (s.diff.data) |*d| {
                const now = self.store.draftsRef(d.issue.id) catch d.drafts_ref;
                if (!std.meta.eql(now, d.drafts_ref)) s.diff.refresh(null);
            };
            const found = self.store.reloadIfChanged(settings) catch |e| return self.failWith(e);
            const out = found orelse return;
            if (s.status_kind == .err and s.status().len > 0) return;
            if (out.issues == 1) {
                s.info("#{s} changed elsewhere", .{shortId(out.first.slice())});
            } else if (out.issues > 1) {
                s.info("{d} issues changed elsewhere", .{out.issues});
            } else if (out.milestones) {
                s.info("milestones changed elsewhere", .{});
            }
        }

        fn failWith(self: *Self, err: anyerror) void {
            var buf: [400]u8 = undefined;
            const msg = self.store.describe(err, &buf);
            self.state.fail("{s}", .{msg});
            if (err == error.VersionMismatch) {
                self.store.reload() catch {};
                // Told, so saving again replaces what is there now.
                self.state.rebaseModal();
            }
        }

        pub fn perform(self: *Self, action: State.Action) bool {
            const s = &self.state;
            const st = &self.store;
            switch (action) {
                .none => {},
                .quit => return false,
                .reload => {
                    st.reload() catch |e| return self.failed(e);
                    self.loadTeamViews();
                    s.info("reloaded: {d} issues", .{st.snap.issues.len});
                },
                .create => |input| {
                    const id = st.create(input) catch |e| return self.failed(e);
                    // The input lives in the modal arena.
                    if (input.parent) |p| {
                        s.info(
                            "created sub-issue #{s} of #{s}",
                            .{ shortId(id.slice()), shortId(p) },
                        );
                    } else s.info("created #{s}", .{shortId(id.slice())});
                    s.closeModal();
                    s.select(id);
                },
                .edit => |e| {
                    var spec = e.spec;
                    spec.expect = s.expectedTip(e.id.slice());
                    st.edit(e.id.slice(), spec) catch |err| return self.failed(err);
                    s.closeModal();
                    s.info("saved", .{});
                },
                .milestone => |m| {
                    st.setMilestone(
                        m.id.slice(),
                        m.name,
                        s.expectedTip(m.id.slice()),
                    ) catch |err| return self.failed(err);
                    s.closeModal();
                    s.info("saved", .{});
                },
                .milestone_link => |m| {
                    st.setMilestoneLink(
                        m.id.slice(),
                        m.link,
                        s.expectedTip(m.id.slice()),
                    ) catch |err| return self.failed(err);
                    s.closeModal();
                    s.info("saved", .{});
                },
                .state => |x| {
                    if (!core.isState(x.state)) {
                        s.fail("'{s}' isn't a state", .{x.state});
                        return true;
                    }
                    st.setState(
                        x.id.slice(),
                        core.State.parse(x.state),
                        s.expectedTip(x.id.slice()),
                    ) catch |err| return self.failed(err);
                    s.info("now {s}", .{x.state});
                    s.closeModal();
                },
                .comment => |c| {
                    st.comment(c.id.slice(), c.text) catch |err| return self.failed(err);
                    s.closeModal();
                    s.info("commented", .{});
                },
                .external_edit, .open_editor => {
                    const r = self.editor_runner orelse {
                        if (action == .open_editor) s.fail(
                            "no editor integration here: in a Flow Control terminal, " ++
                                "the text opens in flow",
                            .{},
                        );
                        return true;
                    };
                    const m = &(s.modal orelse return true);
                    if (m.* != .editor) return true;
                    const e = &m.editor;
                    const name = e.fileName(s.modalArena()) catch {
                        s.fail("out of memory", .{});
                        return true;
                    };
                    r.start(r.context, name, e.input.text()) catch |err| {
                        s.fail("your editor can't open it ({t}): edit it here", .{err});
                        return true;
                    };
                    e.waiting = true;
                },
                .cancel_external_edit => {
                    if (self.editor_runner) |r| r.cancel(r.context);
                    // Sent from the dialog: back to it, with its text.
                    if (s.modal) |*m| if (m.* == .editor and m.editor.back_here) {
                        m.editor.waiting = false;
                        s.info("not taken from your editor: edit it here", .{});
                        return true;
                    };
                    s.closeModal();
                    s.info("cancelled", .{});
                },
                .toggle => |id| {
                    const i = st.snap.find(id.slice()) orelse return true;
                    const done = st.snap.isDone(i);
                    st.setState(
                        id.slice(),
                        if (done) .open else .closed,
                        null,
                    ) catch |err| return self.failed(err);
                    s.info(
                        "{s} #{s}",
                        .{ if (done) "reopened" else "closed", shortId(id.slice()) },
                    );
                },
                .draft => |d| {
                    st.edit(d.id.slice(), .{ .patch = .{ .draft = d.draft } }) catch |err|
                        return self.failed(err);
                    s.info("#{s} is {s}", .{
                        shortId(d.id.slice()),
                        if (d.draft) "a draft now" else "ready for review",
                    });
                },
                .draft_comment => |c| {
                    const oid = st.draftComment(c.to, c.text) catch |e| return self.failed(e);
                    s.closeModal();
                    s.patch_info.id = .{};
                    s.diff.refresh(oid);
                    s.info("kept here: R submits it with your review", .{});
                },
                .open_code => |at| {
                    const r = self.code_opener orelse {
                        s.fail("no editor integration here: in a Flow Control terminal, " ++
                            "files open in flow", .{});
                        return true;
                    };
                    const found = st.inWorkTree(at) catch |e| return self.failed(e);
                    const file = found orelse {
                        s.fail("{s} isn't in your work tree: esc, then B checks the patch out", .{
                            at.path,
                        });
                        return true;
                    };
                    r.open(r.context, file.path, file.line) catch |e| {
                        s.fail("your editor can't open it: {t}", .{e});
                        return true;
                    };
                    s.info("opened {s}:{d}", .{ file.path, file.line });
                },
                .drop_draft => |x| {
                    st.dropDraft(x.id.slice(), x.draft) catch |e| return self.failed(e);
                    s.closeModal();
                    s.patch_info.id = .{};
                    s.diff.refresh(null);
                    s.info("dropped", .{});
                },
                .propose_patch => switch (st.proposed(s.patch_config) catch |e|
                    return self.failed(e)) {
                    .known => |id| {
                        s.openIssue(id.slice());
                        s.info("your branch is this patch already: U records its new commits", .{});
                    },
                    .new => |p| modal.newPatch(s, p),
                },
                .merge_menu => |id| {
                    s.openIssue(id.slice());
                    // The menu says what is in the way.
                    self.readPatch();
                    if (st.snap.find(id.slice())) |i| modal.openMerge(s, i);
                },
                .create_patch => |p| {
                    const id = st.createPatch(p) catch |e| return self.failed(e);
                    s.closeModal();
                    s.openIssue(id.slice());
                    s.info("created patch #{s}: y shares it, i asks reviewers", .{
                        shortId(id.slice()),
                    });
                },
                .merge_patch => |*ask| {
                    s.closeModal();
                    self.mergePatch(ask);
                },
                .update_patch => |id| {
                    const n = st.updatePatch(id.slice()) catch |e| return self.failed(e);
                    if (n) |number| s.info("revision {d} is recorded", .{number}) else s.info(
                        "nothing to record: the branch has no other commits",
                        .{},
                    );
                },
                .checkout_patch => |id| {
                    const to = st.checkoutPatch(id.slice()) catch |e| return self.failed(e);
                    s.info("on {s} now", .{to});
                },
                .reply => |r| {
                    st.reply(r.id.slice(), r.to, r.text) catch |e| return self.failed(e);
                    s.closeModal();
                    s.info("answered", .{});
                },
                .resolve_thread => |r| {
                    st.resolveThread(r.id.slice(), r.comment, r.resolved) catch |e|
                        return self.failed(e);
                    s.closeModal();
                    s.info("{s}", .{if (r.resolved) "resolved" else "open again"});
                },
                .review => |r| {
                    const with = st.review(r.of, r.text) catch |e| {
                        if (e != error.EmptyComment) return self.failed(e);
                        s.fail("nothing to submit yet: it needs some text", .{});
                        return true;
                    };
                    s.closeModal();
                    s.diff.refresh(null);
                    s.info("{s} #{s}{s}", .{
                        switch (r.of.verdict) {
                            .approve => "approved",
                            .request_changes => "requested changes on",
                            .comment => "commented on",
                        },
                        shortId(r.of.id.slice()),
                        if (with == 0) "" else s.fmtInput(", with {d} {s} on the code", .{
                            with, if (with == 1) "comment" else "comments",
                        }),
                    });
                },
                .move => |m| self.move(m.id, m.column, m.done),
                .reorder => |r| self.reorder(r.id, r.others, r.at, r.column),
                .create_milestone => |input| {
                    const id = st.createMilestone(input) catch |e| return self.failed(e);
                    s.info("created milestone {s}", .{input.name});
                    s.closeModal();
                    s.milestones.select(id);
                },
                .edit_milestone => |m| {
                    st.editMilestone(m.id.slice(), m.edit) catch |e| return self.failed(e);
                    s.closeModal();
                    const name = if (st.snap.findMilestone(
                        m.id.slice(),
                    )) |n| st.snap.milestones[n].name else "";
                    if (m.edit.status) |status| {
                        s.info("{s} {s}", .{ switch (status) {
                            .completed => "completed",
                            .retired => "retired",
                            .open => "reopened",
                        }, name });
                    } else s.info("saved {s}", .{name});
                },
                .show_milestone => |m| {
                    s.closeModal();
                    s.openMilestone(.{ .id = m.id });
                    // Only when it opened, and only for this opening.
                    const shown = s.view == .milestone and s.milestone.scope == .id and
                        s.milestone.scope.id.eql(
                            m.id.slice(),
                        );
                    if (m.open_only and shown) milestone_view.showOpenOnly(s);
                },
                .move_issues => |m| self.moveIssues(m.ids, m.link, m.unmark),
                .adopt => |x| self.adopt(x.parent, x.ids),
                .stage => |op| {
                    // Not staged: the dialog stays, with why.
                    if (!timeline_edit.stage(s, op)) return true;
                    s.closeModal();
                    s.info("staged", .{});
                },
                .apply_draft => {
                    s.closeModal();
                    self.applyDraft();
                },
                .leave_timeline => |l| {
                    s.closeModal();
                    if (l.apply) {
                        self.applyDraft();
                        // Still there: it failed, and stays.
                        if (s.timeline.editing) return true;
                    } else {
                        timeline_edit.reset(&s.timeline);
                        s.info("timeline changes discarded", .{});
                    }
                    switch (l.then) {
                        // From a view of the user's to the timeline, too.
                        .view => |v| if (v != .timeline or s.custom != null) s.switchView(v),
                        .custom => |slot| custom_view.open(s, slot),
                        .quit => return s.quitUnlessSyncing() != .quit,
                        .issue => |id| s.openIssue(id.slice()),
                        .milestone => |m| s.openMilestone(m),
                    }
                },
                .sync => |kind| self.startSync(kind, false),
                .send_through_forge => |choice| self.sendThroughForge(
                    choice.remote,
                    choice.kind,
                    choice.yes,
                ),
                .open_sync_panel => {
                    // Looked at: the badge isn't red anymore.
                    s.sync.failed = false;
                    self.openSyncPanel();
                },
                .resolve => |x| {
                    if (self.refuseWhileSyncing()) return true;
                    st.resolve(x.id.slice(), x.how) catch |e| return self.failed(e);
                    s.info(
                        "{s}",
                        .{
                            if (x.how == .accept_remote) "took the remote version; yours is " ++
                                "kept under refs/issuez-sync/" else "kept yours",
                        },
                    );
                    self.openSyncPanel();
                },
                .choose_remote => |name| {
                    if (self.refuseWhileSyncing()) return true;
                    st.chooseRemote(name) catch |e| return self.failed(e);
                    s.info("syncs go to {s} now", .{name});
                    self.openSyncPanel();
                },
                .star => |choice| self.starChoice(choice),
                .save_view => |sv| self.saveView(sv.slot, sv.name),
                .delete_view => |slot| self.deleteView(slot),
                .templates_menu => self.templatesMenu(),
                .save_template => |t| self.saveTemplate(t.name, t.replace),
                .load_template => |t| self.loadTemplate(t.name, t.confirmed),
                .delete_template => |name| self.deleteTemplate(name),
                .import_open => self.openImport(),
                .mirror_run => self.startMirror(),
                .mirror_setup => |op| self.mirrorSetup(op),
                .import_plan => |text| self.startImportPlan(text),
                .import_apply => |indices| self.startImportApply(indices),
                .sign_in => |t| self.startSignIn(t),
                .quick_create => |input| {
                    const id = st.create(input) catch |e| return self.failed(e);
                    s.info(
                        "created #{s}: {s}; next title, or esc",
                        .{ shortId(id.slice()), input.title },
                    );
                    s.select(id);
                    if (s.modal) |*md| if (md.* == .prompt) md.prompt.input.clear();
                },
            }
            // The write went through; showing it didn't.
            if (st.takeReloadError()) |e| self.failWith(e);
            return true;
        }

        /// The prompt for where to import from, with the remote's provider.
        fn openImport(self: *Self) void {
            const s = &self.state;
            if (self.import_runner == null)
                return s.fail("importing isn't available here", .{});
            if (s.import.phase) |ph| return s.info("an import is {s} already", .{
                if (ph == .planning) "reading issues" else "running",
            });
            const a = s.input_arena.allocator();
            const url: ?[]const u8 = if (self.store.snap.remote.name) |name|
                self.store.remoteUrl(a, name)
            else
                null;
            const value = import_job.prefill(a, url) catch "";
            modal.openPrompt(
                s,
                "Import issues",
                "the repository's URL, or github:owner/repo, forgejo:owner/repo, " ++
                    "gitea:host/owner/repo; signed in with git issue auth, or gh/gt",
                value,
                .import_source,
                true,
            );
        }

        fn startImportPlan(self: *Self, text: []const u8) void {
            const s = &self.state;
            const r = self.import_runner orelse
                return s.fail("importing isn't available here", .{});
            const source = s.fmtInput("{s}", .{text});
            s.closeModal();
            s.import.phase = .planning;
            s.info("reading the issues of {s}…", .{source});
            r.plan(r.context, source) catch |e| {
                s.import.phase = null;
                var buf: [400]u8 = undefined;
                s.fail("import couldn't start: {s}", .{self.store.describe(e, &buf)});
            };
        }

        /// The plan is read: the picker of what to import. `rows` are
        /// copied; `items` is the plan's length.
        pub fn importPlanned(
            self: *Self,
            source: []const u8,
            rows: []const import_job.Row,
            items: u32,
        ) void {
            const s = &self.state;
            s.import.phase = null;
            s.import.items = items;
            const up_to_date = items - @as(u32, @intCast(rows.len));
            if (rows.len == 0) return s.info(
                "nothing new to import from {s} ({d} up to date)",
                .{ source, up_to_date },
            );
            // Not over a dialog the user opened meanwhile.
            if (s.modal != null) return s.info(
                "issues of {s} read: close the dialog, then I again",
                .{source},
            );
            s.closeModal();
            const a = s.modalArena();
            const list = a.alloc(modal.Picker.Item, rows.len) catch
                return s.fail("out of memory", .{});
            for (rows, list) |row, *it| it.* = .{
                .label = std.fmt.allocPrint(a, "#{d} {s}", .{ row.number, row.title }) catch "",
                .detail = a.dupe(u8, row.detail) catch "",
                .value = std.fmt.allocPrint(a, "{d}", .{row.index}) catch "0",
                .done = row.closed,
                .marked = row.premark,
            };
            const title = if (up_to_date > 0)
                std.fmt.allocPrint(a, "Import from {s} · {d} up to date", .{
                    source, up_to_date,
                }) catch ""
            else
                std.fmt.allocPrint(a, "Import from {s}", .{source}) catch "";
            s.openModal(.{ .picker = .{
                .title = title,
                .items = list,
                .multi = true,
                .purpose = .import,
                .verb = "Import",
            } });
        }

        /// Whether a token prompt may open now: no runner, or a dialog
        /// with what the user typed, and it waits.
        fn mayAskToken(self: *Self) bool {
            const m = self.state.modal orelse return self.sign_in_runner != null;
            return self.sign_in_runner != null and m == .sync_panel;
        }

        /// The token prompt for `forge` at `host`, saying `why`; once the
        /// token is saved, `retry` runs again with `text`.
        fn askToken(
            self: *Self,
            forge: Forge,
            host: []const u8,
            retry: SignIn.Retry,
            text: []const u8,
            comptime why: []const u8,
            args: anytype,
        ) void {
            const s = &self.state;
            // `host` and `text` may be the old prompt's.
            var next: SignIn = .{ .forge = forge, .retry = retry };
            next.host_len = @intCast(@min(host.len, next.host_buf.len));
            @memcpy(next.host_buf[0..next.host_len], host[0..next.host_len]);
            next.text_len = @intCast(@min(text.len, next.text_buf.len));
            @memcpy(next.text_buf[0..next.text_len], text[0..next.text_len]);
            self.sign_in = next;
            const p = &self.sign_in;
            const a = s.input_arena.allocator();
            const token = issuez.auth.token;
            const page = token.tokenPage(a, forge, p.host()) catch "";
            // Short enough for the dialog: no scheme, no query.
            var shown = page;
            if (std.mem.find(u8, shown, "://")) |i| shown = shown[i + 3 ..];
            if (std.mem.findScalar(u8, shown, '?')) |q| shown = shown[0..q];
            const title = std.fmt.allocPrint(a, "Sign in to {s}", .{p.host()}) catch "Sign in";
            const hint = std.fmt.allocPrint(a, "a token from {s}, saved like auth login", .{
                shown,
            }) catch "";
            s.closeModal();
            modal.openPrompt(s, title, hint, "", .token, true);
            if (s.modal) |*m| if (m.* == .prompt) {
                m.prompt.secret = true;
            };
            s.fail(why ++ ": paste a token with {s}, or esc", args ++ .{token.neededScopes(forge)});
        }

        fn startSignIn(self: *Self, token: []const u8) void {
            const s = &self.state;
            const r = self.sign_in_runner orelse return;
            // Out of the modal's memory before it closes; the worker
            // copies it before `start` returns.
            var buf: [512]u8 = undefined;
            if (token.len > buf.len) return s.fail("that token is too long", .{});
            @memcpy(buf[0..token.len], token);
            defer @memset(&buf, 0);
            s.closeModal();
            const p = &self.sign_in;
            s.info("checking the token with {s}…", .{p.host()});
            r.start(r.context, p.forge, p.host(), buf[0..token.len]) catch |e| {
                var why: [400]u8 = undefined;
                return s.fail("couldn't check the token: {s}", .{self.store.describe(e, &why)});
            };
        }

        /// The token is checked: saved, and what wanted it runs again;
        /// refused, the prompt again.
        pub fn signedIn(self: *Self, r: issuez.auth.login.Result) void {
            const s = &self.state;
            const p = &self.sign_in;
            const login = switch (r.outcome) {
                .saved => |l| l,
                .refused => return self.askToken(p.forge, p.host(), p.retry, p.text(), "{s} " ++
                    "refused the token", .{r.host}),
                else => return s.fail("{f}", .{r}),
            };
            s.info("signed in to {s} as @{s}", .{ r.host, login });
            const retry = p.retry;
            p.retry = .none;
            switch (retry) {
                .none => {},
                .import => self.startImportPlan(p.text()),
                .sync => |kind| self.startSyncWith(p.text(), kind, false),
                .mirror => self.startMirror(),
            }
        }

        fn startImportApply(self: *Self, indices: []const u32) void {
            const s = &self.state;
            const r = self.import_runner orelse return;
            const selected = s.input_arena.allocator().alloc(bool, s.import.items) catch
                return s.fail("out of memory", .{});
            @memset(selected, false);
            for (indices) |n| if (n < selected.len) {
                selected[n] = true;
            };
            s.closeModal();
            s.import.phase = .applying;
            const plural = if (indices.len == 1) "" else "s";
            s.info("importing {d} issue{s}…", .{ indices.len, plural });
            r.apply(r.context, selected) catch |e| {
                s.import.phase = null;
                var buf: [400]u8 = undefined;
                s.fail("import couldn't start: {s}", .{self.store.describe(e, &buf)});
            };
        }

        fn startMirror(self: *Self) void {
            const s = &self.state;
            const r = self.mirror_runner orelse
                return s.fail("mirroring needs git issue sync (not in this build)", .{});
            self.startForgeSync(r, null);
        }

        fn startForgeSync(self: *Self, r: MirrorRunner, remote: ?[]const u8) void {
            const s = &self.state;
            if (self.refuseWhileSyncing()) return;
            r.start(r.context, remote) catch |e| {
                if (e == error.MirrorRunning) return s.info("a mirror run is going already", .{});
                var buf: [400]u8 = undefined;
                return s.fail("mirror couldn't start: {s}", .{self.store.describe(e, &buf)});
            };
            s.sync.running = .sync;
            s.sync.auto = false;
            s.sync.setRunningRemote(remote orelse "the forges");
            if (remote) |name| s.info("sync with {s}…", .{name}) else s.info("mirroring…", .{});
        }

        /// A mirror run is over: what it did shows, and what it brought;
        /// `done` has its remote, offer and forge to sign in to.
        pub fn mirrorDone(
            self: *Self,
            ok: bool,
            text: []const u8,
            done: *const sync_job.Summary,
        ) void {
            const s = &self.state;
            s.sync.running = null;
            s.sync.phase = null;
            s.sync.failed = !ok;
            s.sync.last_at = s.now_s;
            if (ok) s.info("{s}", .{text}) else s.fail("{s}", .{text});
            self.store.reload() catch |e| return self.failWith(e);
            if (s.modal) |*m| if (m.* == .sync_panel) self.openSyncPanel();
            self.afterSync(done);
        }

        /// After a sync the user ran: whether to send through the forge,
        /// or the token that would have done more; the sync runs again
        /// with it. The token to post as you is asked once a session.
        fn afterSync(self: *Self, done: *const sync_job.Summary) void {
            if (done.offer_len > 0) return self.offerSend(done);
            const x = done.sign_in orelse return;
            if (!self.mayAskToken()) return;
            const site = x.forge.displayName();
            const remote = done.remote();
            const retry: SignIn.Retry = if (remote.len == 0) .mirror else .{ .sync = done.kind };
            switch (x.purpose) {
                .as_you => {
                    if (self.asked_as_you) return;
                    self.asked_as_you = true;
                    self.askToken(x.forge, x.host(), .none, "", "not posted to {s} as you, " ++
                        "for want of a token", .{site});
                },
                .send => self.askToken(x.forge, x.host(), retry, remote, "sending to {s} " ++
                    "takes your token", .{site}),
                .push => self.askToken(x.forge, x.host(), retry, remote, "can't push to {s}; " ++
                    "your issues and comments can go to {s} as you", .{ remote, site }),
                .mirror => self.askToken(x.forge, x.host(), retry, remote, "{s} refused the " ++
                    "mirror's login", .{x.host()}),
            }
        }

        /// An import is over, or its plan failed: what it did shows.
        pub fn importDone(self: *Self, summary: import_job.Summary) void {
            const s = &self.state;
            s.import.phase = null;
            const refused = summary.planning and summary.signed_out;
            if (refused and self.mayAskToken()) return self.askToken(
                summary.forge,
                summary.host(),
                .import,
                summary.source(),
                "{s} refused the login",
                .{summary.host()},
            );
            var buf: [640]u8 = undefined;
            const text = summary.report(&buf);
            if (summary.ok) s.info("{s}", .{text}) else s.fail("{s}", .{text});
            if (summary.planning) return;
            self.store.reload() catch |e| return self.failWith(e);
        }

        fn saveView(self: *Self, slot: u8, name: []const u8) void {
            const s = &self.state;
            // The name is in the modal arena.
            defer s.closeModal();
            custom_view.save(s, slot, name) catch return s.fail("out of memory", .{});
            const v = s.views[slot].?;
            const key = custom_view.keys[slot];
            if (self.saveViews()) return s.info(
                "view {s} saved: {c} shows it, F shares it",
                .{ v.name, key },
            );
            s.fail("view {s} is on {c} for this session only: {s}", .{ v.name, key, unwritten });
        }

        fn deleteView(self: *Self, slot: u8) void {
            const s = &self.state;
            s.closeModal();
            const v = s.views[slot] orelse return;
            const name = s.fmtInput("{s}", .{v.name});
            custom_view.delete(s, slot);
            // The repository's of that name shows again.
            self.loadTeamViews();
            if (self.saveViews()) return s.info("view {s} deleted", .{name});
            s.fail("view {s} is gone for this session only: {s}", .{ name, unwritten });
        }

        /// The repository's views, from `.gitissuez`, beside the user's.
        pub fn loadTeamViews(self: *Self) void {
            const s = &self.state;
            var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const read = issuez.repo_config.load(B, a, self.store.backend);
            const cfg = (read catch null) orelse issuez.repo_config.RepoConfig{};
            _ = custom_view.loadShared(s, cfg.views) catch s.fail("out of memory", .{});
            // Its mirrors, for the issues' forge IDs.
            s.setForges(cfg.mirrors, s.hidden_forges) catch s.fail("out of memory", .{});
            s.setPatchConfig(cfg.patches) catch s.fail("out of memory", .{});
            // Read: the hidden ones of mirrors gone go too.
            if (read) |_| s.pruneHiddenForges() else |_| {}
        }

        const unwritten = "the state file couldn't be written";
        const no_templates = "templates live in the state file, which can't be read here";

        /// The templates, in the input arena; null, said, when there are none
        /// to have.
        fn readTemplates(self: *Self) ?[]const user_state.Template {
            const s = &self.state;
            const vs = self.views_store orelse {
                s.fail("{s}", .{no_templates});
                return null;
            };
            return vs.templates(vs.context, s.input_arena.allocator()) orelse {
                s.fail("{s}", .{no_templates});
                return null;
            };
        }

        fn templatesMenu(self: *Self) void {
            const s = &self.state;
            modal.openTemplates(s, self.readTemplates() orelse return);
        }

        fn saveTemplate(self: *Self, name_in: []const u8, replace: bool) void {
            const s = &self.state;
            // In the modal arena, which closing resets.
            const name = s.fmtInput("{s}", .{name_in});
            s.closeModal();
            const list = self.readTemplates() orelse return;
            const taken = user_state.findTemplate(list, name) != null;
            if (taken and !replace) return modal.openConfirm(s, "Replace this template", &.{
                s.fmtInput("{s} has views already: yours take their place.", .{name}),
            }, &.{
                .{ .label = "Keep it", .action = .none },
                .{
                    .label = "Replace",
                    .action = .{ .save_template = .{
                        .name = s.modalArena().dupe(u8, name) catch "",
                        .replace = true,
                    } },
                },
            });
            const vs = self.views_store.?;
            const views = custom_view.ownSaved(s, s.input_arena.allocator()) catch
                return s.fail("out of memory", .{});
            if (!vs.set_template(vs.context, name, views)) return s.fail("{s}", .{unwritten});
            s.info("template {s} saved: {d} views", .{ name, views.len });
        }

        fn loadTemplate(self: *Self, name_in: []const u8, confirmed: bool) void {
            const s = &self.state;
            const name = s.fmtInput("{s}", .{name_in});
            s.closeModal();
            const list = self.readTemplates() orelse return;
            const t = user_state.findTemplate(list, name) orelse
                return s.fail("template {s} is gone", .{name});
            const have = custom_view.count(s);
            if (have > 0 and !confirmed) return modal.openConfirm(s, "Load this template", &.{
                s.fmtInput(
                    "Its {d} views take the place of your {d} here.",
                    .{ t.views.len, have },
                ),
            }, &.{
                .{ .label = "Keep mine", .action = .none },
                .{
                    .label = "Load",
                    .action = .{ .load_template = .{
                        .name = s.modalArena().dupe(u8, name) catch "",
                        .confirmed = true,
                    } },
                },
            });
            const loaded = custom_view.load(s, t.views) catch return s.fail("out of memory", .{});
            if (!self.saveViews()) return s.fail(
                "template {s} is loaded for this session only: {s}",
                .{ name, unwritten },
            );
            s.info("template {s} loaded: {d} views", .{ name, loaded });
        }

        fn deleteTemplate(self: *Self, name_in: []const u8) void {
            const s = &self.state;
            const name = s.fmtInput("{s}", .{name_in});
            s.closeModal();
            const vs = self.views_store orelse return s.fail("{s}", .{no_templates});
            if (!vs.set_template(vs.context, name, null)) return s.fail("{s}", .{unwritten});
            s.info("template {s} deleted", .{name});
        }

        /// True when written, or when there is nowhere to write them.
        fn saveViews(self: *Self) bool {
            const vs = self.views_store orelse return true;
            var arena_state: std.heap.ArenaAllocator = .init(self.state.gpa);
            defer arena_state.deinit();
            const views = custom_view.toSaved(
                &self.state,
                arena_state.allocator(),
            ) catch return false;
            return vs.save(vs.context, views);
        }

        /// `failWith`, then go on.
        fn failed(self: *Self, err: anyerror) bool {
            self.failWith(err);
            return true;
        }

        /// A sync with the remote, in the background with a runner.
        pub fn startSync(self: *Self, kind: sync_job.Kind, auto: bool) void {
            const name = self.store.snap.remote.name orelse {
                if (!auto) self.noRemote();
                return;
            };
            self.startSyncWith(name, kind, auto);
        }

        fn startSyncWith(self: *Self, name: []const u8, kind: sync_job.Kind, auto: bool) void {
            const s = &self.state;
            if (s.sync.running) |r| {
                // Not lost to one the user didn't start.
                if (!auto and s.sync.auto) {
                    s.sync.queued = kind;
                    return s.info(
                        "{s} with {s} starts after the {s}",
                        .{ kind.label(), name, r.label() },
                    );
                }
                if (!auto) s.info(
                    "a {s} with {s} is running already",
                    .{ r.label(), s.sync.runningRemote() },
                );
                return;
            }
            // A full sync uses the CLI pipeline once, with the selected remote.
            if (kind == .sync and !auto) if (self.mirror_runner) |r|
                return self.startForgeSync(r, name);
            // Fetched from it just now: a push needs one connection only.
            const fetched = kind == .push and s.sync.fetched_at > 0 and
                std.mem.eql(
                    u8,
                    s.sync.fetchedFrom(),
                    name,
                ) and s.now_s - s.sync.fetched_at < sync_job.fetch_fresh_s;
            if (self.runner) |r| {
                r.start(r.context, name, kind, auto, fetched) catch |e| {
                    if (e == error.SyncRunning) {
                        if (!auto) s.info("a sync is running already", .{});
                        return;
                    }
                    var summary: sync_job.Summary = .{ .kind = kind, .auto = auto };
                    summary.setRemote(name);
                    var buf: [400]u8 = undefined;
                    summary.fail(
                        "{s} with {s} couldn't start: {s}",
                        .{ kind.label(), name, self.store.describe(e, &buf) },
                    );
                    return self.syncDone(summary, s.now_s);
                };
            }
            s.sync.running = kind;
            s.sync.setRunningRemote(name);
            s.sync.auto = auto;
            s.sync.phase = null;
            if (!auto) s.info("{s} with {s}…", .{ kind.label(), name });
            if (self.runner != null) return;
            const summary = sync_job.run(
                B,
                self.store.backend,
                self.inline_arena.allocator(),
                name,
                kind,
                auto,
                fetched,
                null,
                null,
            );
            self.syncDone(summary, s.now_s);
        }

        /// In the background with a runner, as a sync is, and never beside
        /// one.
        fn mergePatch(self: *Self, ask: *const merge_job.Ask) void {
            const s = &self.state;
            if (self.refuseWhileSyncing()) return;
            const remote = self.store.snap.remote.name;
            if (self.runner) |r| r.merge(r.context, remote, ask) catch |e| {
                var buf: [400]u8 = undefined;
                return s.fail("the merge couldn't start: {s}", .{self.store.describe(e, &buf)});
            };
            s.sync.running = .patch;
            s.sync.setRunningRemote(remote orelse "your base branch");
            s.sync.auto = false;
            s.sync.phase = null;
            s.info("merging #{s}…", .{shortId(ask.id.slice())});
            if (self.runner != null) return;
            const arena = self.inline_arena.allocator();
            const done = merge_job.run(B, self.store.backend, arena, remote, ask, null);
            self.patchMerged(&done);
        }

        /// The merge is over: what came of it shows, and all reloads.
        pub fn patchMerged(self: *Self, done: *const merge_job.Result) void {
            const s = &self.state;
            s.sync.running = null;
            s.sync.phase = null;
            s.patch_info.id = .{};
            if (done.merged) s.info("{s}", .{done.text()}) else s.fail("{s}", .{done.text()});
            self.store.reload() catch |e| return self.failWith(e);
        }

        fn sendThroughForge(
            self: *Self,
            name: []const u8,
            kind: sync_job.Kind,
            yes: bool,
        ) void {
            const s = &self.state;
            var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena_state.deinit();
            const remote = arena_state.allocator().dupe(u8, name) catch return;
            s.closeModal();
            issuez.mirror.sender.remember(
                B,
                self.store.backend,
                arena_state.allocator(),
                remote,
                yes,
            ) catch return s.fail("couldn't write git config issue.{s}.send", .{remote});
            // The local rules check comes with it.
            self.store.reload() catch |e| return self.failWith(e);
            if (!yes) return s.info("not sending; F, Send as you, changes your mind", .{});
            self.startSyncWith(remote, if (self.mirror_runner == null) .push else kind, false);
        }

        /// Writes that would race the running sync's are refused.
        fn refuseWhileSyncing(self: *Self) bool {
            const s = &self.state;
            const kind = s.sync.running orelse return false;
            s.fail(
                "the {s} with {s} is running: try again when it's done",
                .{ kind.label(), s.sync.runningRemote() },
            );
            return true;
        }

        /// Why there is no remote to sync with.
        fn noRemote(self: *Self) void {
            const problem = self.store.snap.remote.problem;
            if (problem.len > 0) return self.state.fail("{s}", .{problem});
            self.state.fail(
                "no remote: add one with git remote add origin <url>, then y syncs",
                .{},
            );
        }

        pub fn syncPhase(self: *Self, phase: issuez.sync.Phase) void {
            const s = &self.state;
            s.sync.phase = phase;
            if (!s.sync.auto and (s.status_kind != .err or s.status().len == 0)) {
                s.info(
                    "{s} with {s}: {s}…",
                    .{ s.sync.running.?.label(), s.sync.runningRemote(), @tagName(phase) },
                );
            }
        }

        /// The job is over: what it did shows, and everything reloads.
        pub fn syncDone(self: *Self, summary: sync_job.Summary, now_s: i64) void {
            const s = &self.state;
            s.sync.running = null;
            s.sync.phase = null;
            const queued = s.sync.queued;
            s.sync.queued = null;
            s.sync.last = summary;
            s.sync.last_at = now_s;
            s.sync.failed = !summary.ok;
            if (summary.fetched) s.sync.setFetched(summary.remote(), now_s);
            var buf: [512]u8 = undefined;
            const text = sync_job.report(&buf, &s.sync.last.?);
            if (!summary.ok) {
                // An automatic one's failure shows in the badge only: it
                // would come back every few minutes.
                if (!summary.auto) s.fail("{s}", .{text});
            } else if (!summary.auto or summary.incoming > 0 or summary.quarantined > 0 or
                summary.conflicts > 0)
            {
                s.info("{s}", .{text});
            }
            // Records moved too, not only issues: read it all again.
            self.store.reload() catch |e| return self.failWith(e);
            // An open panel shows the new state.
            if (s.modal) |*m| if (m.* == .sync_panel) self.openSyncPanel();
            // Refused, and the forge says you can't push there: ask.
            if (!summary.auto) self.afterSync(&s.sync.last.?);
            if (queued) |kind| self.startSync(kind, false);
        }

        pub fn offerSend(self: *Self, offer: *const sync_job.Summary) void {
            const s = &self.state;
            const remote = offer.remote();
            const question = s.fmtInput("{s}", .{offer.offer()});
            const name = s.modalArena().dupe(u8, remote) catch return;
            modal.openConfirm(s, "You can't push here", &.{
                s.fmtInput("{s} refused the push.", .{remote}),
                question,
                s.fmtInput("Your answer stays in git config issue.{s}.send; F changes it.", .{
                    remote,
                }),
            }, &.{
                .{ .label = "Send", .action = .{ .send_through_forge = .{
                    .yes = true,
                    .remote = name,
                    .kind = offer.kind,
                } } },
                .{ .label = "Don't send", .action = .{ .send_through_forge = .{
                    .yes = false,
                    .remote = name,
                    .kind = offer.kind,
                } } },
            });
        }

        /// Every few seconds: an automatic fetch and merge when
        /// `issue.autoSync` says it's time.
        pub fn tick(self: *Self, now_s: i64) void {
            self.tickStar(now_s);
            const s = &self.state;
            const minutes = self.store.snap.settings.auto_sync_minutes orelse return;
            if (self.store.snap.remote.name == null or s.sync.running != null) return;
            const since = @max(s.sync.last_at, s.sync.auto_at);
            if (since == 0) {
                // The first one a while after starting, not at once.
                s.sync.auto_at = now_s;
                return;
            }
            if (now_s - since < @as(i64, minutes) * 60) return;
            // Also when it can't start: the next try is minutes away.
            s.sync.auto_at = now_s;
            self.startSync(.merge, true);
        }

        /// The star notice: checked for once the session has run a while,
        /// gone again after a few minutes untouched.
        fn tickStar(self: *Self, now_s: i64) void {
            const u = &self.state.star;
            switch (u.phase) {
                .idle => {
                    const r = self.star_runner orelse return;
                    if (u.started_at == 0) {
                        u.started_at = now_s;
                        return;
                    }
                    if (now_s - u.started_at < u.timing.session_s) return;
                    u.phase = .checking;
                    r.check(r.context) catch {
                        u.phase = .off;
                    };
                },
                // Not while its dialog is open, so a choice there counts.
                .shown => if (now_s - u.shown_at >= u.timing.visible_s and
                    !modal.isStarOpen(&self.state))
                {
                    u.phase = .off;
                },
                .checking, .starring, .off => {},
            }
        }

        pub fn editorDone(self: *Self, result: modal.EditorResult) void {
            const action = modal.editedElsewhere(&self.state, result) catch {
                self.state.fail("out of memory", .{});
                return;
            };
            _ = self.perform(action);
        }

        pub fn starChecked(self: *Self, check: star.Check, now_s: i64) void {
            const u = &self.state.star;
            if (u.phase != .checking) return;
            if (check == .off) {
                u.phase = .off;
                return;
            }
            u.phase = .shown;
            u.gh = check == .ask_gh;
            u.shown_at = now_s;
        }

        fn starChoice(self: *Self, choice: ui.StarChoice) void {
            const s = &self.state;
            const u = &s.star;
            if (u.phase != .shown) return;
            // Chosen in `!`'s dialog, or on the notice.
            s.closeModal();
            switch (choice) {
                .star => {
                    const r = self.star_runner orelse return;
                    u.phase = .starring;
                    r.star(r.context, u.gh) catch {
                        u.phase = .off;
                        s.info("★ star it at {s}: thank you!", .{star.url});
                    };
                },
                .later => {
                    u.phase = .off;
                    s.info("★ later, then", .{});
                },
                .never => {
                    u.phase = .off;
                    if (self.star_runner) |r| r.decline(r.context);
                    s.info("★ it won't ask again", .{});
                },
            }
        }

        pub fn starDone(self: *Self, outcome: star.Outcome) void {
            const s = &self.state;
            s.star.phase = .off;
            switch (outcome) {
                .starred => s.info("★ starred {s} on GitHub: thank you!", .{star.repo}),
                .opened => s.info("★ opened {s} in the browser: thank you!", .{star.url}),
                .no_browser => s.info("★ star it at {s}: thank you!", .{star.url}),
            }
        }

        /// The sync panel, with what local refs say now.
        fn openSyncPanel(self: *Self) void {
            const s = &self.state;
            const st = &self.store;
            const snap = &st.snap;
            const name = snap.remote.name orelse {
                s.closeModal();
                return self.noRemote();
            };
            // The same row stays selected, if it's still there.
            var was: ?struct { tag: std.meta.Tag(modal.SyncPanel.Row), id: store_mod.Id } = null;
            if (s.modal) |*m| if (m.* == .sync_panel) {
                const p = &m.sync_panel;
                if (p.selected < p.rows.len) was = switch (p.rows[p.selected]) {
                    .unpushed => |u| .{ .tag = .unpushed, .id = u.id },
                    .quarantined => |q| .{ .tag = .quarantined, .id = q.id },
                    .conflict => |c| .{ .tag = .conflict, .id = c.id },
                    .heading, .empty, .mirror => null,
                };
            };
            s.closeModal();
            const a = s.modalArena();
            const status = (st.syncStatus(a) catch |e| return self.failWith(e)) orelse return;
            const Row = modal.SyncPanel.Row;
            var rows: std.ArrayList(Row) = .empty;
            const label = struct {
                fn issue(
                    arena: std.mem.Allocator,
                    sn: *const store_mod.Snapshot,
                    id: []const u8,
                    fallback: []const u8,
                ) []const u8 {
                    if (sn.find(id)) |i| return std.fmt.allocPrint(
                        arena,
                        "#{s} {s}",
                        .{ shortId(id), sn.issues[i].title },
                    ) catch "";
                    if (sn.findMilestone(id)) |n| return std.fmt.allocPrint(
                        arena,
                        "milestone {s}",
                        .{sn.milestones[n].name},
                    ) catch "";
                    return std.fmt.allocPrint(
                        arena,
                        "#{s} {s}",
                        .{ shortId(id), fallback },
                    ) catch "";
                }
            };
            rows.append(
                a,
                .{
                    .heading = std.fmt.allocPrint(
                        a,
                        "Not pushed ({d})",
                        .{status.unpushed.len},
                    ) catch "",
                },
            ) catch {};
            for (status.unpushed) |u| rows.append(a, .{ .unpushed = .{
                .id = .of(u.id),
                .label = label.issue(a, snap, u.id, "?"),
                .new = u.new,
                .milestone = u.namespace == .milestones,
            } }) catch {};
            if (status.unpushed.len == 0) rows.append(
                a,
                .{ .empty = "everything is pushed" },
            ) catch {};
            rows.append(
                a,
                .{
                    .heading = std.fmt.allocPrint(
                        a,
                        "Quarantined ({d})",
                        .{status.quarantined.len},
                    ) catch "",
                },
            ) catch {};
            for (status.quarantined) |q| rows.append(a, .{ .quarantined = .{
                .id = .of(q.id),
                .label = label.issue(a, snap, q.id, q.title),
                .reason = if (q.reason) |rs| rs.describe() else "no longer applies; the next " ++
                    "sync clears it",
                .kept = q.kept_local,
                .local = if (q.namespace == .milestones) snap.findMilestone(
                    q.id,
                ) != null else snap.find(q.id) != null,
                .milestone = q.namespace == .milestones,
            } }) catch {};
            if (status.quarantined.len == 0) rows.append(
                a,
                .{ .empty = "nothing refused" },
            ) catch {};
            // A row per field in conflict.
            var conflicts: usize = 0;
            for (snap.issues) |issue| {
                if (!issue.deleted) conflicts += issue.conflicts.len;
            }
            rows.append(
                a,
                .{ .heading = std.fmt.allocPrint(a, "In conflict ({d})", .{conflicts}) catch "" },
            ) catch {};
            for (snap.issues) |issue| {
                if (issue.deleted) continue;
                for (issue.conflicts) |cf| rows.append(a, .{ .conflict = .{
                    .id = .of(issue.id),
                    .label = label.issue(a, snap, issue.id, ""),
                    .what = std.fmt.allocPrint(
                        a,
                        "{f}: kept '{s}', lost '{s}'",
                        .{ cf.target, cf.value, cf.lost },
                    ) catch "",
                    .field = fieldOf(cf.target),
                } }) catch {};
            }
            if (conflicts == 0) rows.append(
                a,
                .{ .empty = "no concurrent edits left over" },
            ) catch {};
            // The mirrors of `.gitissuez`, as their state refs have them.
            const mirrors = st.mirrors(a) catch &.{};
            if (mirrors.len > 0) {
                const head = std.fmt.allocPrint(a, "Mirrors ({d})", .{mirrors.len}) catch "";
                rows.append(a, .{ .heading = head }) catch {};
            }
            for (mirrors) |m| {
                const when = if (m.last_run == 0)
                    "never run"
                else
                    std.fmt.allocPrint(a, "last change {s}", .{
                        ago(a, s.now_s, m.last_run),
                    }) catch "";
                rows.append(a, .{ .mirror = .{
                    .name = m.name,
                    .detail = std.fmt.allocPrint(a, "{s} · {s} · {d} of {d} issues there", .{
                        m.url, when, m.linked, snap.issues.len,
                    }) catch "",
                    .trusted = m.trusted,
                } }) catch {};
            }
            var panel: modal.SyncPanel = .{
                .mirrors = mirrors.len > 0,
                .remote = a.dupe(u8, name) catch "",
                .url = st.remoteUrl(a, name),
                // The snapshot's arena goes with the next reload.
                .problem = a.dupe(u8, snap.remote.problem) catch "",
                .rows = rows.items,
            };
            panel.first();
            if (was) |w| for (rows.items, 0..) |row, n| {
                const id = switch (row) {
                    .unpushed => |u| u.id,
                    .quarantined => |q| q.id,
                    .conflict => |c| c.id,
                    .heading, .empty, .mirror => continue,
                };
                if (row == w.tag and std.mem.eql(u8, id.slice(), w.id.slice())) {
                    panel.selected = @intCast(n);
                    break;
                }
            };
            s.openModal(.{ .sync_panel = panel });
        }

        /// The repository's setup (F): opened, or what it asked carried out on
        /// `.gitissuez` and this clone's trust; then it shows again.
        fn mirrorSetup(self: *Self, op: mirror_setup.Op) void {
            switch (op) {
                // On the view shown: ⏎ shares it.
                .open => self.openMirrorSetup(self.shownViewFocus()),
                .add_start => self.mirrorAddStart(),
                .add => |x| self.mirrorAdd(x.input, x.forge),
                .add_named => |x| self.mirrorAddNamed(x.name, x.url),
                .set => |x| self.mirrorSet(x.setting, x.value),
                .trust => |x| self.mirrorTrust(x.name, x.on),
                .remove => |name| self.mirrorRemove(name),
                .url => |x| self.mirrorUrl(x.name, x.input),
                .alias => |x| self.mirrorAlias(x.name, x.value),
                .show_ids => |x| {
                    const name = self.state.fmtInput("{s}", .{x.name});
                    self.state.showForge(name, x.show);
                    const said = self.state.fmtInput("{s}", .{self.state.status()});
                    self.openMirrorSetup(.{ .mirror = name });
                    self.state.info("{s}", .{said});
                },
                .add_people => self.addPeople(false),
                .add_people_now => self.addPeople(true),
                .send => |x| self.mirrorSend(x.remote, x.value),
                .add_person => |name| self.addPerson(name),
                .person_field => |x| {
                    const field: rc.Edit = rc.personField(
                        x.person,
                        if (x.email) .email else .name,
                        x.value,
                    );
                    self.personEdit(x.person, &.{field}, if (x.email) "email" else "name");
                },
                .person_logins => |x| {
                    const ia = self.state.input_arena.allocator();
                    const edits = rc.personLogins(ia, x.person, x.mirror, x.logins) catch
                        return self.state.fail("out of memory", .{});
                    self.personEdit(x.person, edits, "logins");
                },
                .person_remove => |key| {
                    const kept = self.state.fmtInput("{s}", .{key});
                    const ia = self.state.input_arena.allocator();
                    if (!self.editRepoConfig(ia, &.{rc.removePerson(kept)})) return;
                    self.openMirrorSetup(null);
                    self.state.info("removed {s} from .gitissuez", .{kept});
                },
                .view_share => |slot| self.viewShare(slot),
                .view_remove => |name| self.viewRemove(name),
                .issue_set => |x| self.issueSet(x.setting, x.value),
                .patch_set => |x| self.patchSet(x.setting, x.value),
            }
        }

        const SetupFocus = mirror_setup.MirrorSetup.Focus;

        fn openMirrorSetup(self: *Self, focus: ?SetupFocus) void {
            const s = &self.state;
            const st = &self.store;
            // What to select, out of the modal arena closing resets.
            const kept: ?SetupFocus = if (focus) |f| switch (f) {
                .mirror => |n| .{ .mirror = s.fmtInput("{s}", .{n}) },
                .person => |n| .{ .person = s.fmtInput("{s}", .{n}) },
                .view => |v| .{ .view = .{ .name = s.fmtInput("{s}", .{v.name}), .slot = v.slot } },
                .setting, .issue_setting, .patch_setting, .send => f,
            } else null;
            s.closeModal();
            const a = s.modalArena();
            const Row = mirror_setup.MirrorSetup.Row;
            var rows: std.ArrayList(Row) = .empty;
            var notes: std.ArrayList([]const u8) = .empty;
            const cfg: rc.RepoConfig = (rc.load(B, a, st.backend) catch blk: {
                notes.append(a, ".gitissuez couldn't be read") catch {};
                break :blk null;
            }) orelse .{};
            for (cfg.problems) |p| notes.append(a, std.fmt.allocPrint(a, ".gitissuez:{d}: {s}", .{
                p.line, p.message,
            }) catch "") catch {};
            const infos = st.mirrors(a) catch &.{};
            rows.append(a, .{ .heading = std.fmt.allocPrint(a, "Forges ({d})", .{
                cfg.mirrors.len,
            }) catch "" }) catch {};
            for (cfg.mirrors) |m| {
                var detail: []const u8 = "never run";
                var trusted = false;
                for (infos) |info| if (std.mem.eql(u8, info.name, m.name)) {
                    trusted = info.trusted;
                    if (info.last_run != 0) detail = std.fmt.allocPrint(
                        a,
                        "last change {s} · {d} of {d} issues there",
                        .{ ago(a, s.now_s, info.last_run), info.linked, st.snap.issues.len },
                    ) catch "";
                };
                rows.append(a, .{
                    .mirror = .{
                        .name = m.name,
                        .url = m.url,
                        // Shown only when there is a choice.
                        .is_default = cfg.mirrors.len > 1 and m.is_default,
                        .trusted = trusted,
                        .alias = m.alias,
                        .shown = !s.forgeHidden(m.name),
                        .detail = detail,
                    },
                }) catch {};
            }
            if (cfg.mirrors.len == 0) rows.append(a, .{
                .empty = "none yet: add one, and its issues come here and go there",
            }) catch {};
            rows.append(a, .add) catch {};
            rows.append(a, .{ .heading = "Settings  [mirrors]" }) catch {};
            for (std.enums.values(rc.Setting)) |setting| {
                const value = setting.current(a, cfg.settings) catch "";
                rows.append(a, .{ .setting = .{
                    .setting = setting,
                    .value = value,
                    .default = std.mem.eql(u8, value, setting.default()),
                } }) catch {};
            }
            rows.append(a, .{ .heading = std.fmt.allocPrint(a, "People  [person] ({d})", .{
                cfg.people.len,
            }) catch "" }) catch {};
            for (cfg.people) |person| {
                var who: std.ArrayList(u8) = .empty;
                if (person.name) |n| who.appendSlice(a, n) catch {};
                if (person.email) |e| who.print(a, "{s}<{s}>", .{
                    if (who.items.len > 0) " " else "", e,
                }) catch {};
                var logins: std.ArrayList(u8) = .empty;
                for (person.logins, 0..) |l, n| logins.print(a, "{s}{s} {s}", .{
                    if (n > 0) " · " else "",
                    l.mirror,
                    l.login,
                }) catch {};
                rows.append(a, .{ .person = .{
                    .key = person.key,
                    .who = who.items,
                    .logins = logins.items,
                } }) catch {};
            }
            if (cfg.mirrors.len > 0) rows.append(a, .add_people) catch {};
            rows.append(a, .add_person) catch {};
            rows.append(a, .{ .heading = "Issues  [issue]" }) catch {};
            for (std.enums.values(rc.IssueSetting)) |setting| {
                const value = setting.current(cfg) orelse "";
                const effective = if (value.len > 0) value else setting.default();
                const git = st.backend.configGet(a, setting.configKey()) catch null;
                rows.append(a, .{ .issue_setting = .{
                    .setting = setting,
                    .value = value,
                    .overridden = if (git) |g|
                        if (!std.mem.eql(u8, g, effective)) g else null
                    else
                        null,
                } }) catch {};
            }
            rows.append(a, .{ .heading = "Patches  [patches]" }) catch {};
            for (std.enums.values(rc.PatchSetting)) |setting| rows.append(a, .{ .patch_setting = .{
                .setting = setting,
                .value = setting.current(a, cfg.patches) catch "",
            } }) catch {};
            self.viewRows(a, cfg.views, &rows);
            if (st.snap.remote.name) |remote| {
                const head = std.fmt.allocPrint(a, "This clone  git config issue.{s}.send", .{
                    remote,
                }) catch "";
                rows.append(a, .{ .heading = head }) catch {};
                rows.append(a, .{ .send = .{
                    .remote = a.dupe(u8, remote) catch "",
                    .value = issuez.mirror.sender.configured(B, st.backend, a, remote),
                } }) catch {};
            }
            var panel: mirror_setup.MirrorSetup = .{ .rows = rows.items, .notes = notes.items };
            panel.first();
            if (kept) |f| panel.select(f);
            s.openModal(.{ .mirror_setup = panel });
        }

        /// `.gitissuez`'s views, then the user's not in it; one row for
        /// both by one name. Rows are in `a`.
        fn viewRows(
            self: *Self,
            a: Allocator,
            shared: []const rc.View,
            rows: *std.ArrayList(mirror_setup.MirrorSetup.Row),
        ) void {
            const s = &self.state;
            rows.append(a, .{ .heading = "Views  [view]" }) catch {};
            const before = rows.items.len;
            for (shared) |r| {
                const own = for (s.views) |maybe| {
                    const v = maybe orelse continue;
                    if (!v.shared and std.mem.eql(u8, v.name, r.name)) break true;
                } else false;
                if (!own) rows.append(a, .{ .view = .{
                    .name = r.name,
                    .slot = null,
                    .view = @tagName(r.shows),
                    .filter = r.shows.filter(),
                    .shared = .yes,
                } }) catch {};
            }
            for (&s.views, 0..) |*maybe, n| if (maybe.*) |*v| {
                if (v.shared) continue;
                const there: ?rc.View = for (shared) |r| {
                    if (std.mem.eql(u8, v.name, r.name)) break r;
                } else null;
                rows.append(a, .{ .view = .{
                    .name = a.dupe(u8, v.name) catch "",
                    .slot = @intCast(n),
                    .view = @tagName(v.base),
                    .filter = a.dupe(u8, v.filter) catch "",
                    .shared = if (there) |r|
                        if (v.toRepo().shows.eql(r.shows)) .yes else .differs
                    else
                        .no,
                } }) catch {};
            };
            if (rows.items.len == before) rows.append(a, .{
                .empty = "none yet: V in a view saves its filter and sort as one",
            }) catch {};
        }

        /// The view of the user's or the repository's shown now, for `F`.
        fn shownViewFocus(self: *Self) ?SetupFocus {
            const s = &self.state;
            const slot = s.custom orelse return null;
            if (!custom_view.shown(s, slot)) return null;
            const v = s.views[slot].?;
            return .{ .view = .{ .name = v.name, .slot = if (v.shared) null else slot } };
        }

        fn viewShare(self: *Self, slot: u8) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const v = &(s.views[slot] orelse return);
            var r = v.toRepo();
            // The tab the file pins it to stays; without one, its tab here,
            // unless another view of the file has that one.
            const file = self.repoConfig(ia).views;
            r.key = custom_view.keys[slot];
            for (file) |there| if (!std.mem.eql(u8, there.name, r.name)) {
                if (there.key == r.key) r.key = null;
            };
            for (file) |there| {
                if (std.mem.eql(u8, there.name, r.name)) r.key = there.key orelse r.key;
            }
            var why: [issuez.filter.problem_max]u8 = undefined;
            if (r.shows.filterProblem(&why)) |msg|
                return s.fail("view {s} isn't shared, its filter: {s}", .{ v.name, msg });
            const edits = rc.viewEdits(ia, r) catch |e| return switch (e) {
                error.OutOfMemory => s.fail("out of memory", .{}),
                error.InvalidValue => s.fail("that can't go into .gitissuez", .{}),
            };
            if (!self.editRepoConfig(ia, edits)) return;
            const name = s.fmtInput("{s}", .{v.name});
            // Moved: yours goes, from the state file too, and the file's
            // takes its place, on the key the file pins.
            custom_view.forget(s, slot);
            self.loadTeamViews();
            self.openMirrorSetup(.{ .view = .{ .name = name, .slot = null } });
            if (!self.saveViews())
                return s.fail("view {s} is in .gitissuez, but {s}", .{ name, unwritten });
            s.info("view {s} is in .gitissuez: commit it to share it", .{name});
        }

        fn viewRemove(self: *Self, name_in: []const u8) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const name = s.fmtInput("{s}", .{name_in});
            if (!self.editRepoConfig(ia, &.{rc.removeView(name)})) return;
            self.loadTeamViews();
            self.openMirrorSetup(self.shownViewFocus());
            s.info("removed the view {s} from .gitissuez; commit it to share that", .{name});
        }

        /// `.gitissuez` with `edits`; false after saying why not.
        fn editRepoConfig(self: *Self, a: Allocator, edits: []const rc.Edit) bool {
            rc.editFile(B, a, self.store.backend, edits) catch |e| {
                switch (e) {
                    error.NoWorkTree => self.state.fail(
                        "a bare clone has no .gitissuez to change",
                        .{},
                    ),
                    error.InvalidName, error.InvalidValue => self.state.fail(
                        "that can't go into .gitissuez",
                        .{},
                    ),
                    else => {
                        var buf: [400]u8 = undefined;
                        self.state.fail(".gitissuez couldn't be written: {s}", .{
                            self.store.describe(e, &buf),
                        });
                    },
                }
                return false;
            };
            return true;
        }

        fn repoConfig(self: *Self, a: Allocator) rc.RepoConfig {
            return (rc.load(B, a, self.store.backend) catch null) orelse .{};
        }

        /// The git remotes that aren't forges yet, and "Another URL…".
        fn mirrorAddStart(self: *Self) void {
            const s = &self.state;
            const st = &self.store;
            const ia = s.input_arena.allocator();
            const cfg = self.repoConfig(ia);
            var options: std.ArrayList(modal.Menu.Option) = .empty;
            for (st.snap.remote.remotes) |name| {
                const url = st.remoteUrl(ia, name);
                if (url.len == 0) continue;
                const p = rc.proposeMirror(ia, cfg, url, null) catch continue;
                options.append(ia, switch (p) {
                    .already => |m| .{
                        .label = std.fmt.allocPrint(ia, "{s}  {s}  (the forge {s})", .{
                            name, url, m,
                        }) catch "",
                        .value = url,
                        .disabled = true,
                    },
                    else => .{
                        .label = std.fmt.allocPrint(ia, "{s}  {s}", .{ name, url }) catch "",
                        .value = url,
                    },
                }) catch {};
            }
            if (options.items.len == 0) return mirror_setup.openUrlPrompt(s, "");
            options.append(ia, .{ .label = "Another URL…", .value = "", .other = true }) catch {};
            s.closeModal();
            const a = s.modalArena();
            const kept = a.alloc(modal.Menu.Option, options.items.len) catch return;
            for (kept, options.items) |*k, o| k.* = .{
                .label = a.dupe(u8, o.label) catch "",
                .value = a.dupe(u8, o.value) catch "",
                .other = o.other,
                .disabled = o.disabled,
            };
            var selected: u16 = 0;
            while (selected < kept.len and kept[selected].disabled) selected += 1;
            s.openModal(.{ .menu = .{
                .title = "Add a forge: one of the git remotes?",
                .options = kept,
                .selected = selected,
                .purpose = .{ .mirror = .pick },
            } });
        }

        fn mirrorAdd(self: *Self, input: []const u8, forge: ?issuez.import.contract.Forge) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const in = s.fmtInput("{s}", .{input});
            const p = rc.proposeMirror(ia, self.repoConfig(ia), in, forge) catch |e| {
                if (e == error.OutOfMemory) return s.fail("out of memory", .{});
                mirror_setup.openUrlPrompt(s, in);
                return s.fail("not a repository's URL: like https://codeberg.org/acme/app", .{});
            };
            switch (p) {
                .which_forge => |host| mirror_setup.openForgeMenu(s, in, host),
                .already => |name| {
                    self.openMirrorSetup(.{ .mirror = name });
                    s.fail("that repository is the forge {s} already", .{name});
                },
                .mirror => |m| mirror_setup.openNamePrompt(s, m.url, m.name),
            }
        }

        fn mirrorAddNamed(self: *Self, name_in: []const u8, url_in: []const u8) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const name = s.fmtInput("{s}", .{name_in});
            const url = s.fmtInput("{s}", .{url_in});
            if (self.repoConfig(ia).byNameOrAlias(name) != null) {
                mirror_setup.openNamePrompt(s, url, name);
                return s.fail("a forge is named {s} already", .{name});
            }
            const adds = rc.addMirrorEdits(ia, self.repoConfig(ia), name, url, null, false) catch
                return s.fail("out of memory", .{});
            if (!self.editRepoConfig(ia, adds)) return;
            const cfg = self.repoConfig(ia);
            // Added here by you: trusted here.
            if (cfg.mirror(name)) |m| _ = rc.trust(B, ia, self.store.backend, m) catch {};
            self.openMirrorSetup(.{ .mirror = name });
            s.info("added {s} ({s}) and trusted it here; commit .gitissuez to share it", .{
                name, url,
            });
        }

        fn mirrorSet(self: *Self, setting: rc.Setting, value_in: []const u8) void {
            const s = &self.state;
            const from_mirror = if (s.modal) |*m| switch (m.*) {
                .mirror_setup => true,
                .menu => |*mn| mn.purpose == .mirror and mn.purpose.mirror == .actions,
                else => false,
            } else false;
            const ia = s.input_arena.allocator();
            const value = s.fmtInput("{s}", .{value_in});
            const edits = rc.settingEdits(ia, self.repoConfig(ia), setting, value) catch {
                self.openMirrorSetup(.{ .setting = setting });
                return s.fail("{s}: {s}", .{ mirror_setup.label(setting), switch (setting) {
                    .default_mirror, .commit_numbers => "one of the forges, or none",
                    .deletions => "mirror or hub",
                    .max_deletes => "a whole number",
                    .max_writes => "a whole number, 1 or more",
                    .priority_label, .workflow_label => "one word, like priority:",
                } });
            };
            if (!self.editRepoConfig(ia, edits)) return;
            // p on a forge: that forge stays selected.
            if (setting == .default_mirror and value.len > 0 and from_mirror) {
                self.openMirrorSetup(.{ .mirror = value });
            } else self.openMirrorSetup(.{ .setting = setting });
            const shown = if (value.len > 0) value else "none";
            s.info("{s}: {s}", .{ mirror_setup.label(setting), shown });
        }

        /// `issue.<remote>.send`, from F: auto (null), on or off.
        fn mirrorSend(self: *Self, remote_in: []const u8, value: ?bool) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const remote = s.fmtInput("{s}", .{remote_in});
            issuez.mirror.sender.remember(B, self.store.backend, ia, remote, value) catch
                return s.fail("couldn't write git config issue.{s}.send", .{remote});
            // The local rules check comes or goes with it.
            self.store.reload() catch |e| return self.failWith(e);
            self.openMirrorSetup(.send);
            s.info("sending to the forge as you for {s}: {s}", .{ remote, if (value) |v|
                if (v) "on, in place of the push" else "off"
            else
                "auto" });
        }

        fn mirrorTrust(self: *Self, name_in: []const u8, on: bool) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const name = s.fmtInput("{s}", .{name_in});
            const m = self.repoConfig(ia).mirror(name) orelse
                return s.fail("no forge {s}", .{name});
            if (on) {
                const value = rc.trust(B, ia, self.store.backend, m) catch |e|
                    return self.failWith(e);
                self.openMirrorSetup(.{ .mirror = name });
                s.info("trusted {s} in this clone: {s}", .{ name, value });
            } else {
                rc.untrust(B, ia, self.store.backend, name) catch |e| return self.failWith(e);
                self.openMirrorSetup(.{ .mirror = name });
                s.info("{s} isn't trusted in this clone now: it doesn't run here", .{name});
            }
        }

        fn mirrorAlias(self: *Self, name_in: []const u8, value_in: []const u8) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const name = s.fmtInput("{s}", .{name_in});
            const value = s.fmtInput("{s}", .{value_in});
            const cfg = self.repoConfig(ia);
            if (cfg.mirror(name) == null) return s.fail("no forge {s}", .{name});
            if (!rc.aliasFree(cfg, name, value) or std.ascii.eqlIgnoreCase(value, name))
                return s.fail("{s} names another forge already, or is its name", .{value});
            // `[mirrors]` settings naming the old alias follow it.
            const edits = rc.aliasEdits(ia, cfg, name, value) catch
                return s.fail("out of memory", .{});
            if (!self.editRepoConfig(ia, edits)) return;
            // Its IDs show with it from now on.
            self.loadTeamViews();
            self.openMirrorSetup(.{ .mirror = name });
            if (value.len == 0) return s.info("{s}'s IDs show with its name", .{name});
            s.info("{s}'s IDs show as {s}#n; commit .gitissuez to share that", .{ name, value });
        }

        fn mirrorRemove(self: *Self, name_in: []const u8) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const name = s.fmtInput("{s}", .{name_in});
            const edits = rc.removeMirror(ia, self.repoConfig(ia), name) catch
                return s.fail("out of memory", .{});
            if (!self.editRepoConfig(ia, edits)) return;
            rc.untrust(B, ia, self.store.backend, name) catch {};
            self.openMirrorSetup(null);
            s.info("removed {s} from .gitissuez; commit it to share that", .{name});
        }

        fn mirrorUrl(self: *Self, name_in: []const u8, input: []const u8) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const name = s.fmtInput("{s}", .{name_in});
            const in = s.fmtInput("{s}", .{input});
            const made = rc.urlEdit(ia, self.repoConfig(ia), name, in) catch |e| {
                self.openMirrorSetup(.{ .mirror = name });
                return switch (e) {
                    error.OutOfMemory => s.fail("out of memory", .{}),
                    error.MirrorNotFound => s.fail("no forge {s}", .{name}),
                    error.InvalidUrl => s.fail(
                        "not a repository's URL: like https://codeberg.org/acme/app",
                        .{},
                    ),
                    error.RepositoryTaken => s.fail("another forge is that repository", .{}),
                    error.UnknownInstance => s.fail("an instance not known: " ++
                        "forgejo:host/owner/repo or gitea:host/owner/repo", .{}),
                };
            };
            const edit = made orelse {
                self.openMirrorSetup(.{ .mirror = name });
                return s.info("unchanged", .{});
            };
            const url = edit.set.value;
            if (!self.editRepoConfig(ia, &.{edit})) return;
            if (self.repoConfig(ia).mirror(name)) |m| {
                _ = rc.trust(B, ia, self.store.backend, m) catch {};
            }
            self.openMirrorSetup(.{ .mirror = name });
            s.info("{s} is {s} now, trusted here", .{ name, url });
        }

        /// The people the forges saw that no `[person]` names: asked
        /// about, then (`now`) added.
        fn addPeople(self: *Self, now: bool) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const cfg = self.repoConfig(ia);
            const issues = self.store.repo().loadAll(ia) catch |e| return self.failWith(e);
            const people = issuez.mirror.people;
            const seen = people.authors(ia, issues) catch return s.fail("out of memory", .{});
            const found = people.suggest(ia, cfg, seen) catch return s.fail("out of memory", .{});
            if (found.len == 0) {
                self.openMirrorSetup(null);
                return s.info("no one new: each login the forges' issues show has a person", .{});
            }
            if (!now) {
                var lines: std.ArrayList([]const u8) = .empty;
                for (found[0..@min(found.len, 8)]) |p| {
                    var line: std.ArrayList(u8) = .empty;
                    line.print(ia, "{s}:", .{p.name}) catch {};
                    for (p.logins) |l| line.print(ia, "  {s} {s}", .{ l.mirror, l.login }) catch {};
                    lines.append(ia, line.items) catch {};
                }
                if (found.len > 8) lines.append(ia, std.fmt.allocPrint(ia, "and {d} more", .{
                    found.len - 8,
                }) catch "") catch {};
                s.closeModal();
                const title = s.fmtInput("Add {d} people to .gitissuez?", .{found.len});
                modal.openConfirm(s, title, lines.items, &.{
                    .{ .label = "Not now", .action = .{ .mirror_setup = .open } },
                    .{ .label = "Add them", .action = .{ .mirror_setup = .add_people_now } },
                });
                return;
            }
            const edits = people.edits(ia, found) catch return s.fail("out of memory", .{});
            if (!self.editRepoConfig(ia, edits)) return;
            self.openMirrorSetup(.{ .person = found[0].key });
            s.info("added {d} people; ⏎ on one adds their email", .{found.len});
        }

        fn addPerson(self: *Self, name_in: []const u8) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const name = s.fmtInput("{s}", .{name_in});
            const p = rc.addPerson(ia, self.repoConfig(ia), name) catch
                return s.fail("a name is one line", .{});
            if (!self.editRepoConfig(ia, &.{p.edit})) return;
            self.openMirrorSetup(.{ .person = p.key });
            s.info("added {s} as {s}: ⏎ adds their logins and email", .{ name, p.key });
        }

        fn personEdit(
            self: *Self,
            person_in: []const u8,
            edits: []const rc.Edit,
            what: []const u8,
        ) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const person = s.fmtInput("{s}", .{person_in});
            if (!self.editRepoConfig(ia, edits)) return;
            self.openMirrorSetup(.{ .person = person });
            s.info("{s}: {s} written", .{ person, what });
        }

        fn issueSet(self: *Self, setting: rc.IssueSetting, value_in: []const u8) void {
            const s = &self.state;
            const ia = s.input_arena.allocator();
            const value = s.fmtInput("{s}", .{value_in});
            const edit = rc.issueSettingEdit(ia, setting, value) catch |e| {
                if (e == error.OutOfMemory) return s.fail("out of memory", .{});
                self.openMirrorSetup(.{ .issue_setting = setting });
                return s.fail("{s}: not one it takes", .{mirror_setup.issueLabel(setting)});
            };
            if (!self.editRepoConfig(ia, &.{edit})) return;
            // The issues' settings changed: read them again.
            self.store.reload() catch |e| return self.failWith(e);
            self.openMirrorSetup(.{ .issue_setting = setting });
            s.info("{s}: {s}", .{
                mirror_setup.issueLabel(setting),
                if (edit == .set) value else "the default",
            });
        }

        fn patchSet(self: *Self, setting: rc.PatchSetting, value_in: []const u8) void {
            const s = &self.state;
            const value = s.fmtInput("{s}", .{value_in});
            const label = mirror_setup.patchLabel(setting);
            const edit = rc.patchSettingEdit(setting, value) catch {
                self.openMirrorSetup(.{ .patch_setting = setting });
                return s.fail("{s}: not one it takes", .{label});
            };
            if (!self.editRepoConfig(s.input_arena.allocator(), &.{edit})) return;
            self.loadTeamViews();
            self.openMirrorSetup(.{ .patch_setting = setting });
            s.info("{s}: {s}", .{ label, if (edit == .set) value else "the default" });
        }

        /// "5m ago", "3h ago", "2d ago"; the date when older than weeks.
        fn ago(a: Allocator, now: i64, t: i64) []const u8 {
            const d = now - t;
            if (now == 0) return std.fmt.allocPrint(a, "at {d}", .{t}) catch "";
            if (d < 60) return "just now";
            const unit: struct { i64, []const u8 } = if (d < 3600)
                .{ 60, "m" }
            else if (d < 86400)
                .{ 3600, "h" }
            else
                .{ 86400, "d" };
            const n = @divFloor(d, unit[0]);
            return std.fmt.allocPrint(a, "{d}{s} ago", .{ n, unit[1] }) catch "";
        }

        /// The detail view's field a conflicting trailer is.
        pub fn fieldOf(t: issuez.model.issue.Conflict.Target) ?modal.Field {
            const key = switch (t) {
                .field => |k| k,
                else => return null,
            };
            const map = [_]struct { []const u8, modal.Field }{
                .{ "State", .state },                 .{ "X-Workflow-State", .workflow },
                .{ "Priority", .priority },           .{ "Assignee", .assignee },
                .{ "Labels", .labels },               .{ "Milestone", .milestone },
                .{ "X-Milestone-Id", .milestone },    .{ "X-Milestone-Mode", .milestone },
                .{ "X-Parent", .parent },             .{ "X-Blocked-By", .blocked_by },
                .{ "X-Start-Date", .start },          .{ "X-Due-Date", .due },
                .{ "X-Estimate-Minutes", .estimate },
            };
            for (map) |m| if (std.ascii.eqlIgnoreCase(m[0], key)) return m[1];
            return null;
        }

        /// The timeline's draft in one write: every change or none. On
        /// success edit mode ends.
        fn applyDraft(self: *Self) void {
            const s = &self.state;
            const st = &self.store;
            const t = &s.timeline;
            const a = s.input_arena.allocator();
            const plan = t.draft.plan(a, &st.snap) catch return s.fail("out of memory", .{});
            if (plan.count() == 0) {
                timeline_edit.reset(t);
                return s.info("nothing to apply", .{});
            }
            if (timeline_edit.refuse(s, plan)) return;
            var items: std.ArrayList(store_mod.BatchItem) = .empty;
            var dues: std.ArrayList(store_mod.DueItem) = .empty;
            const date = struct {
                fn f(d: ?issuez.format.fields.Date) issuez.engine.EditSpec.DateEdit {
                    return if (d) |v| .{ .set = v } else .clear;
                }
            }.f;
            for (plan.issues) |*c| {
                const base = t.draft.baseOf(c.id.slice()).?;
                var spec: issuez.engine.EditSpec = .{ .expect = base.tip };
                if (c.start) |v| spec.start_date = date(v);
                if (c.due) |v| spec.due_date = date(v);
                if (c.estimate) |v| spec.estimate_minutes = if (v) |m| .{ .set = m } else .clear;
                if (c.link) |l| switch (l) {
                    .id => |*id| spec.milestone = .linked(a.dupe(u8, id.slice()) catch ""),
                    .none => spec.milestone = .{ .link = .none },
                    .inherit => spec.milestone = .{ .link = .inherit },
                };
                var add: std.ArrayList([]const u8) = .empty;
                for (c.add) |*x| add.append(a, a.dupe(u8, x.slice()) catch "") catch {};
                var remove: std.ArrayList([]const u8) = .empty;
                for (c.remove) |*x| remove.append(a, a.dupe(u8, x.slice()) catch "") catch {};
                spec.add_blocked_by = add.items;
                spec.remove_blocked_by = remove.items;
                items.append(
                    a,
                    .{ .id = a.dupe(u8, c.id.slice()) catch "", .spec = spec },
                ) catch return s.fail("out of memory", .{});
            }
            for (plan.milestones) |*c| {
                const base = t.draft.baseOf(c.id.slice()).?;
                dues.append(
                    a,
                    .{
                        .id = a.dupe(u8, c.id.slice()) catch "",
                        .due = date(c.due),
                        .expect = base.tip,
                    },
                ) catch return s.fail("out of memory", .{});
            }
            st.applyPlan(items.items, dues.items) catch |e| return self.failWith(e);
            const n = plan.count();
            timeline_edit.reset(t);
            s.info("applied {d} {s}", .{ n, if (n == 1) "change" else "changes" });
        }

        /// One write for all of them: each moves, or none does.
        pub fn moveIssues(
            self: *Self,
            ids: []const store_mod.Id,
            link: store_mod.MilestoneLink,
            unmark: []const store_mod.Id,
        ) void {
            const s = &self.state;
            const st = &self.store;
            var items: std.ArrayList(store_mod.BatchItem) = .empty;
            const a = s.input_arena.allocator();
            const moved = a.alloc(
                bool,
                st.snap.issues.len,
            ) catch return s.fail("out of memory", .{});
            @memset(moved, false);
            // Deleted meanwhile, by a sync or elsewhere.
            var gone: u32 = 0;
            for (ids) |*id| {
                const i = st.snap.find(id.slice()) orelse {
                    gone += 1;
                    continue;
                };
                if (st.snap.issues[i].deleted) {
                    gone += 1;
                    continue;
                }
                // Already there: nothing to write.
                const there = switch (link) {
                    .id => |mid| if (st.snap.proj.milestone[i]) |m| std.mem.eql(
                        u8,
                        m,
                        mid,
                    ) and st.snap.issues[i].milestone_id != null else false,
                    .none => st.snap.proj.milestone[i] == null and
                        !filter.inherits(st.snap.source(), i),
                    .inherit => filter.inherits(st.snap.source(), i),
                };
                if (there) continue;
                moved[i] = true;
                var spec: issuez.engine.EditSpec = .{ .expect = st.snap.issues[i].tip };
                spec.milestone = switch (link) {
                    .id => |mid| .linked(mid),
                    .none => .{ .link = .none },
                    .inherit => .{ .link = .inherit },
                };
                items.append(
                    a,
                    .{ .id = id.slice(), .spec = spec },
                ) catch return s.fail("out of memory", .{});
            }
            const to: []const u8 = switch (link) {
                .none => "no milestone",
                .inherit => "the parent's milestone",
                .id => |mid| if (st.snap.findMilestone(mid)) |n| a.dupe(
                    u8,
                    st.snap.milestones[n].name,
                ) catch "" else "?",
            };
            const gone_note = if (gone == 0) "" else std.fmt.allocPrint(
                a,
                "; {d} {s} gone meanwhile",
                .{ gone, if (gone == 1) "issue is" else "issues are" },
            ) catch "";
            if (items.items.len == 0) {
                s.closeModal();
                if (gone == ids.len) return s.fail("{s}: nothing to move", .{gone_note[2..]});
                return s.info("already in {s}{s}", .{ to, gone_note });
            }
            const inheriting = inheritors(
                &st.snap,
                a,
                moved,
            ) catch return s.fail("out of memory", .{});
            // The IDs are in the modal arena, which closing it resets.
            const what = if (items.items.len == 1)
                std.fmt.allocPrint(a, "#{s}", .{shortId(items.items[0].id)}) catch ""
            else
                std.fmt.allocPrint(a, "{d} issues", .{items.items.len}) catch "";
            st.editBatch(items.items) catch |e| return self.failWith(e);
            // `unmark` is in the modal arena too: before closing it.
            s.milestone.unmark(a, &st.snap, unmark) catch {};
            s.closeModal();
            if (inheriting > 0) {
                s.info(
                    "moved {s} to {s}, with {d} sub-issues that inherit{s}",
                    .{ what, to, inheriting, gone_note },
                );
            } else s.info("moved {s} to {s}{s}", .{ what, to, gone_note });
        }

        /// The descendants that move along with the `moved` issues: they
        /// follow their parent's milestone, through a chain of such
        /// parents, and don't move themselves.
        fn inheritors(
            snap: *const store_mod.Snapshot,
            a: Allocator,
            moved: []const bool,
        ) Allocator.Error!u32 {
            var count: u32 = 0;
            var stack: std.ArrayList(u32) = .empty;
            for (moved, 0..) |m, i| if (m) try stack.append(a, @intCast(i));
            // Each issue has one parent: none is reached twice.
            while (stack.pop()) |i| {
                for (snap.proj.children[i]) |c| {
                    if (moved[c] or !filter.followsParent(snap.source(), c)) continue;
                    count += 1;
                    try stack.append(a, c);
                }
            }
            return count;
        }

        /// One write for all of them: each becomes a sub-issue of
        /// `parent`, or none does.
        fn adopt(self: *Self, parent: store_mod.Id, ids: []const store_mod.Id) void {
            const s = &self.state;
            const st = &self.store;
            const a = s.input_arena.allocator();
            // The IDs are in the modal arena, which closing it resets.
            const p = a.dupe(u8, parent.slice()) catch return s.fail("out of memory", .{});
            const pi = st.snap.find(
                p,
            ) orelse return s.fail("#{s} isn't here any more", .{shortId(p)});
            var items: std.ArrayList(store_mod.BatchItem) = .empty;
            for (ids) |*id| {
                const i = st.snap.find(id.slice()) orelse continue;
                if (st.snap.proj.parent[i] == pi) continue;
                const full = a.dupe(u8, id.slice()) catch return s.fail("out of memory", .{});
                items.append(
                    a,
                    .{
                        .id = full,
                        .spec = .{ .parent = .{ .set = p }, .expect = st.snap.issues[i].tip },
                    },
                ) catch return s.fail("out of memory", .{});
            }
            if (items.items.len == 0) {
                s.closeModal();
                return s.info("already sub-issues of #{s}", .{shortId(p)});
            }
            const what = if (items.items.len == 1)
                std.fmt.allocPrint(a, "#{s}", .{shortId(items.items[0].id)}) catch ""
            else
                std.fmt.allocPrint(a, "{d} issues", .{items.items.len}) catch "";
            st.editBatch(items.items) catch |e| return self.failWith(e);
            s.closeModal();
            s.info(
                "added {s} as {s} of #{s}",
                .{ what, if (items.items.len == 1) "a sub-issue" else "sub-issues", shortId(p) },
            );
        }

        /// A card to another column: close it, reopen it, set its workflow
        /// state.
        /// To `at` among `others`; from another column into `column`, a
        /// workflow state, with the state change in the same commit.
        fn reorder(
            self: *Self,
            id: store_mod.Id,
            others: []const store_mod.Id,
            at: u32,
            column: ?[]const u8,
        ) void {
            const s = &self.state;
            const st = &self.store;
            const i = st.snap.find(id.slice()) orelse return;
            var spec: issuez.engine.EditSpec = .{};
            // The column name lives in the snapshot the write replaces.
            var name_buf: [256]u8 = undefined;
            var name: ?[]const u8 = null;
            if (column) |c| {
                if (c.len > name_buf.len) return self.failWith(error.UnknownWorkflowState);
                @memcpy(name_buf[0..c.len], c);
                const workflow = if (std.mem.eql(u8, c, "(none)")) "" else name_buf[0..c.len];
                // A done issue's own, kept for when it is reopened.
                const current = st.snap.proj.workflow(i) orelse
                    st.snap.proj.issues[i].workflow orelse "";
                if (!std.mem.eql(u8, current, workflow)) spec.workflow = .fromInput(workflow);
                if (st.snap.isDone(i)) spec.state = .open;
                name = name_buf[0..c.len];
            }
            st.reorder(id.slice(), others, at, spec) catch |e| return self.failWith(e);
            if (name) |n| s.info("#{s} → {s}", .{ shortId(id.slice()), n });
        }

        fn move(self: *Self, id: store_mod.Id, column: []const u8, to_done: bool) void {
            const s = &self.state;
            const st = &self.store;
            const i = st.snap.find(id.slice()) orelse return;
            const done = st.snap.isDone(i);
            if (to_done) {
                if (done) return;
                st.setState(id.slice(), .closed, null) catch |e| return self.failWith(e);
                s.info("closed #{s}", .{shortId(id.slice())});
                return;
            }
            // The column name lives in the snapshot a write replaces.
            var name_buf: [256]u8 = undefined;
            if (column.len > name_buf.len) return self.failWith(error.UnknownWorkflowState);
            @memcpy(name_buf[0..column.len], column);
            const name = name_buf[0..column.len];
            const workflow = if (std.mem.eql(u8, name, "(none)")) "" else name;
            // Checked before reopening, so a refused state changes nothing.
            if (workflow.len > 0)
                st.snap.settings.checkWorkflow(workflow) catch |e| return self.failWith(e);
            if (done) {
                st.setState(id.slice(), .open, null) catch |e| return self.failWith(e);
                if (st.takeReloadError()) |e| return self.failWith(e);
            }
            const now = st.snap.find(id.slice()) orelse return;
            // The column it shows in, the default state included.
            const current = st.snap.proj.workflow(now) orelse "";
            if (!std.mem.eql(u8, current, workflow)) {
                st.edit(id.slice(), .{ .workflow = .fromInput(workflow) }) catch |e|
                    return self.failWith(e);
            }
            s.info(
                "#{s} → {s}",
                .{ shortId(id.slice()), if (workflow.len == 0) "(none)" else workflow },
            );
        }
    };
}
