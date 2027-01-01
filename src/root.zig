//! Git-native issue tracking, compatible with the git-native-issue format.
//! See examples/ for complete programs. `open` is the one entry: a
//! repository with its settings and every part of the library over it.
//!
//! Zig has no package-private declarations, so the library's parts reach
//! each other through `pub`. Those whose doc starts with "Internal:" are
//! that plumbing: not API, they may change in any release.

/// `build.zig.zon`'s version; built from a git checkout, with `git describe`'s
/// distance and commit, and `-dirty` for uncommitted changes:
/// `0.5.0-12-ga3e21cfa`. What `git issue version`, the MCP server,
/// `issuez_version()` and the Go binding's `Version()` report.
pub const version: []const u8 = @import("version").version;

/// Internal: see sort.zig.
pub const sort = @import("sort.zig");

pub const backend = struct {
    pub const contract = @import("backend/contract.zig");
    pub const object = @import("backend/object.zig");
    pub const diff = @import("backend/diff.zig");
    pub const GitProcess = @import("backend/GitProcess.zig");
    pub const GitSim = @import("backend/GitSim.zig");

    pub const assertBackend = contract.assertBackend;
};

pub const format = struct {
    pub const trailers = @import("format/trailers.zig");
    pub const labels = @import("format/labels.zig");
    pub const uuid = @import("format/uuid.zig");
    pub const hex = @import("format/hex.zig");
    pub const core = @import("format/core.zig");
    pub const fields = @import("format/fields.zig");
    pub const dates = @import("format/dates.zig");
    pub const attachment = @import("format/attachment.zig");
    pub const time = @import("format/time.zig");
    pub const rank = @import("format/rank.zig");
    pub const review = @import("format/review.zig");
    pub const gitconfig = @import("format/gitconfig.zig");
};

pub const model = struct {
    pub const issue = @import("model/issue.zig");
    pub const patch = @import("model/patch.zig");
};

pub const engine = @import("engine/repo.zig");
pub const Repo = engine.Repo;
pub const sync = @import("engine/sync.zig");
pub const Sync = sync.Sync;
pub const query = @import("engine/query.zig");
/// The filter text, scopes and sorts of the TUI's views, and so of
/// `.gitissuez`'s, over issues and over milestones.
pub const filter = @import("engine/filter.zig");
pub const milestone_filter = @import("engine/milestone_filter.zig");
/// Fuzzy matching and ranking, for the filters' completion.
pub const fuzzy = @import("engine/fuzzy.zig");
pub const projection = @import("engine/projection.zig");
pub const milestone = @import("engine/milestone.zig");
pub const Catalog = milestone.Catalog;
pub const attachments = @import("engine/attachments.zig");
pub const Attachments = attachments.Attachments;
pub const settings = @import("engine/settings.zig");
/// `.gitissuez`, the repository's own config.
pub const repo_config = @import("engine/repo_config.zig");
/// An issue's IDs on its mirrors' forges (`gh#40`).
pub const forge_ids = @import("engine/forge_ids.zig");
pub const errors = @import("engine/errors.zig");
pub const changes = @import("engine/changes.zig");
pub const purge = @import("engine/purge.zig");
/// The refs that keep the commits of patches.
pub const pins = @import("engine/pins.zig");
pub const code = @import("engine/code.zig");
/// Proposing branches as patches, and following them.
pub const patches = @import("engine/patches.zig");
pub const Patches = patches.Patches;
/// Merging them into their base branch.
pub const patch_merge = @import("engine/patch_merge.zig");
pub const PatchMerge = patch_merge.PatchMerge;
/// A patch's review as you write it: comments kept here until submitted.
pub const drafts = @import("engine/drafts.zig");
pub const Drafts = drafts.Drafts;
pub const remote = @import("engine/remote.zig");
pub const fsck = @import("engine/fsck.zig");
pub const json = @import("engine/json.zig");
pub const store = @import("engine/store.zig");
pub const view = @import("engine/view.zig");
pub const handle = @import("engine/handle.zig");
pub const Handle = handle.Handle;
/// A repository opened with its settings, every part of the library over
/// it (`Handle`).
pub const open = handle.open;
pub const Store = store.Store;
pub const push_check = @import("engine/push_check.zig");
pub const PushCheck = push_check.PushCheck;
pub const local_time = @import("engine/local_time.zig");
pub const schedule = @import("engine/schedule.zig");
/// Placing an issue in an order set by hand (`X-Rank`).
pub const order = @import("engine/order.zig");
pub const Settings = settings.Settings;
/// Exporting to and mirroring between forges (docs/mirror.md).
pub const mirror = struct {
    pub const state = @import("mirror/state.zig");
    pub const text = @import("mirror/text.zig");
    pub const refs = @import("mirror/refs.zig");
    pub const labels = @import("mirror/labels.zig");
    pub const images = @import("mirror/images.zig");
    pub const milestones = @import("mirror/milestones.zig");
    pub const people = @import("mirror/people.zig");
    /// The property test, for test/mirror_sim.zig.
    pub const sim = @import("mirror/sim.zig");
    pub const exporter = @import("mirror/Exporter.zig");
    pub const Exporter = exporter.Exporter;
    pub const run = @import("mirror/Mirror.zig");
    pub const Mirror = run.Mirror;
    /// A forge's event about an issue (`$GITHUB_EVENT_PATH`), for `Only`.
    pub const event = @import("mirror/event.zig");
    /// Sending your own writes through a forge, for a clone that can't
    /// push (`sent` records what went).
    pub const sent = @import("mirror/sent.zig");
    pub const sender = @import("mirror/Sender.zig");
    pub const Sender = sender.Sender;
    /// Sync's `DeliveryCheck` for a clone that sends through a forge.
    pub const delivery = @import("mirror/delivery.zig");
};
/// Importing issues from GitHub, Gitea and Forgejo (docs/import.md).
pub const import = struct {
    pub const contract = @import("import/contract.zig");
    pub const FakeSource = @import("import/FakeSource.zig");
    pub const FakeForge = @import("import/FakeForge.zig");
    pub const assertForge = contract.assertForge;
    pub const rest = @import("import/rest.zig");
    pub const Rest = rest.Rest;
    pub const cli = @import("import/cli.zig");
    pub const http = @import("import/http.zig");
    pub const Http = http.Http;
    /// The transport and forge for a repository: HTTP or the CLIs.
    pub const connect = @import("import/connect.zig");
    pub const Importer = @import("import/Importer.zig").Importer;
    pub const importer = @import("import/Importer.zig");

    pub const assertSource = contract.assertSource;
    pub const assertTransport = contract.assertTransport;
    pub const Repository = contract.Repository;
    pub const Forge = contract.Forge;
};
/// Tokens for the forges: which one a host gets, and the store `git issue
/// auth login` saves them in (docs/auth.md).
pub const auth = struct {
    pub const store = @import("auth/store.zig");
    pub const token = @import("auth/token.zig");
    /// `git issue auth login`'s check and save.
    pub const login = @import("auth/login.zig");
    pub const resolve = token.resolve;
    pub const Credential = token.Credential;
};
/// The user's own folders: where the TUI's state and the auth store live.
pub const userdir = @import("userdir.zig");
/// The 7-character ID upstream prints, of an issue or milestone ID.
pub const shortId = format.uuid.shortId;

// The backends, and the types a caller names most, from where they live.
pub const GitProcess = backend.GitProcess;
pub const GitSim = backend.GitSim;
pub const Oid = engine.Oid;
pub const Signature = engine.Signature;
pub const Issue = engine.Issue;
pub const IssueRef = engine.IssueRef;
pub const Resolution = engine.Resolution;
pub const Limits = engine.Limits;
pub const Created = engine.Created;
pub const CreateSpec = engine.CreateSpec;
pub const Update = engine.Update;
pub const EditSpec = engine.EditSpec;
pub const Edit = engine.Edit;
pub const MilestoneEdit = engine.MilestoneEdit;
pub const CommentSpec = engine.CommentSpec;
/// What a comment answers, or the code it is on; a review's verdict.
pub const About = engine.About;
/// What makes a new issue a patch, and what an edit changes of one.
pub const PatchSpec = engine.PatchSpec;
pub const PatchEdit = engine.PatchEdit;
pub const StateSpec = engine.StateSpec;
pub const ExportRecord = engine.ExportRecord;
pub const ReactSpec = engine.ReactSpec;
pub const DeleteSpec = engine.DeleteSpec;
pub const CommentEventSpec = engine.CommentEventSpec;
pub const CommentEvent = engine.CommentEvent;
pub const WriteOptions = engine.WriteOptions;
pub const Receipt = engine.Receipt;

test {
    _ = sort;
    _ = backend.contract;
    _ = backend.object;
    _ = backend.diff;
    _ = backend.GitProcess;
    _ = backend.GitSim;
    _ = format.trailers;
    _ = format.labels;
    _ = format.uuid;
    _ = format.hex;
    _ = format.core;
    _ = format.fields;
    _ = format.dates;
    _ = format.attachment;
    _ = format.time;
    _ = format.rank;
    _ = format.gitconfig;
    _ = repo_config;
    _ = forge_ids;
    _ = model.issue;
    _ = import.contract;
    _ = import.FakeSource;
    _ = import.rest;
    _ = import.cli;
    _ = import.http;
    _ = import.connect;
    _ = auth.store;
    _ = auth.token;
    _ = userdir;
    _ = @import("import/head.zig");
    _ = import.importer;
    _ = import.FakeForge;
    _ = mirror.state;
    _ = mirror.text;
    _ = mirror.event;
    _ = mirror.refs;
    _ = mirror.labels;
    _ = mirror.images;
    _ = mirror.milestones;
    _ = mirror.people;
    _ = mirror.sim;
    _ = mirror.exporter;
    _ = mirror.run;
    _ = mirror.sent;
    _ = mirror.sender;
    _ = mirror.delivery;
    _ = engine;
    _ = sync;
    _ = purge;
    _ = code;
    _ = patches;
    _ = drafts;
    _ = patch_merge;
    _ = remote;
    _ = fsck;
    _ = json;
    _ = store;
    _ = view;
    _ = handle;
    _ = push_check;
    _ = query;
    _ = filter;
    _ = milestone_filter;
    _ = fuzzy;
    _ = projection;
    _ = milestone;
    _ = attachments;
    _ = settings;
    _ = errors;
    _ = changes;
    _ = local_time;
    _ = schedule;
    _ = order;
}
