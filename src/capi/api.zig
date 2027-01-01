//! The C API, described once. `gen.zig` writes `issuez.h` and
//! `issuez-api.json` from it; `lib.zig` exports every function declared
//! here, checking at compile time that the implementation has exactly the
//! declared type.
//!
//! The types below are the ABI types themselves: the implementation uses
//! them directly, so the header can't drift from the code.
//! A `///` comment on one of their fields or values is its documentation
//! in the header and the JSON; a `//` comment stays here.
//!
//! Records the library owns only ever grow at the end (callers read them
//! through pointers). Value types and caller-allocated types are frozen;
//! the latter carry `reserved` space instead.

const std = @import("std");

/// The library's; a git suffix (`-12-ga3e21cfa`) parses as its pre-release.
pub const version: std.SemanticVersion =
    std.SemanticVersion.parse(@import("issuez").version) catch unreachable;
/// Major in the high 16 bits, minor in the low 16.
pub const abi_version: u32 = (version.major << 16) | version.minor;

// ─── Basic types ───────────────────────────────────────────────────────

pub const Str = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    pub const c_name = "issuez_str";
    pub const type_kind: TypeKind = .value;

    pub fn of(s: []const u8) Str {
        return .{ .ptr = s.ptr, .len = s.len };
    }

    pub fn slice(s: Str) []const u8 {
        const p = s.ptr orelse return "";
        return p[0..s.len];
    }
};

pub const Oid = extern struct {
    /// 20 (SHA-1), 32 (SHA-256), 0: none
    len: u8 = 0,
    bytes: [32]u8 = @splat(0),

    pub const c_name = "issuez_oid";
    pub const type_kind: TypeKind = .value;
};

pub const Time = extern struct {
    unix_seconds: i64 = 0,
    /// east of UTC: +0130 is 90
    tz_offset_minutes: i16 = 0,

    pub const c_name = "issuez_time";
    pub const type_kind: TypeKind = .value;
};

pub const Date = extern struct {
    year: i16 = 0,
    /// 1..12
    month: u8 = 0,
    /// 1..31
    day: u8 = 0,

    pub const c_name = "issuez_date";
    pub const type_kind: TypeKind = .value;
};

pub const Person = extern struct {
    /// {NULL,0} for assignees, which store no name
    name: Str = .{},
    email: Str = .{},
    /// the host's stable identity, a UUID; {NULL,0} when none
    user_id: Str = .{},

    pub const c_name = "issuez_person";
    pub const type_kind: TypeKind = .value;
};

pub const Actor = extern struct {
    name: Str = .{},
    email: Str = .{},
    /// optional UUID: X-Author-Id on every commit the call writes
    user_id: Str = .{},
    /// NULL: now, in UTC
    at: ?*const Time = null,
    /// zero
    reserved: [4]u64 = @splat(0),

    pub const c_name = "issuez_actor";
    pub const type_kind: TypeKind = .input;
};

// ─── Enums ─────────────────────────────────────────────────────────────

pub const Code = enum(c_int) {
    ok = 0,
    /// header/library mismatch
    e_abi = 1,
    /// NULL handle, malformed UUID or oid, ...
    e_invalid_argument,
    /// a value breaks a format rule; see problems
    e_invalid_value,
    /// over a limit (title bytes, labels, ...)
    e_limit,
    e_not_found,
    /// resolve: several matches
    e_ambiguous,
    /// an expected tip didn't match (HTTP 409)
    e_version_mismatch,
    /// a hierarchy or milestone rule refused it; see problems
    e_guard,
    /// still racing after the retry budget (limit cas_retries): final
    e_contended,
    /// the issue was purged; it can't come back
    e_purged,
    /// history that can't be read as an issue
    e_corrupt,
    /// push check refused at least one ref
    e_rejected,
    e_not_a_repository,
    /// git failed; see the error's git stderr
    e_git,
    /// git older than 2.30
    e_git_version,
    e_timeout,
    e_cancelled,
    /// git-lfs missing or a transfer failed
    e_lfs,
    /// not in this build, or not possible here
    e_unsupported,
    e_nomem,
    /// a bug: please report
    e_internal,
    _,

    pub const c_name = "issuez_code";
    pub const c_prefix = "ISSUEZ_";
};

pub const Kind = enum(u32) {
    unknown = 0,
    issue,
    milestone,
    // `refs/attachments/<uuid>`, in push verdicts.
    attachments,
    // `refs/issuez-purged/<uuid>`, in push verdicts.
    tombstone,
    // `refs/patches/<uuid>/<commit>`, in push verdicts.
    revision,
    /// an issue that proposes a change, in issuez_issue_info.kind
    patch,
    _,

    pub const c_name = "issuez_kind";
    pub const c_prefix = "ISSUEZ_KIND_";
};

pub const ProblemKind = enum(u32) {
    unknown = 0,
    /// a title or text that is blank
    empty,
    /// LF/CR in a single-line value
    newline,
    too_long,
    too_many,
    /// date, email, state slug, UUID, ...
    bad_format,
    /// text whose last paragraph would read as trailers
    trailer_body,
    unknown_workflow_state,
    /// e.g. NUMBER: X-Number isn't written any more
    read_only_field,
    /// target not valid in this op list
    unknown_target,
    /// e.g. ADD on a scalar
    bad_verb,
    /// the target's slot is empty
    missing_value,
    /// these ops can't share one commit
    incompatible,
    self_reference,
    cycle,
    too_deep,
    /// parent, blocker or milestone not there
    missing_target,
    deleted_target,
    /// closing or deleting with live sub-issues
    open_children,
    /// opening work under a closed parent
    closed_ancestor,
    /// completed or retired
    milestone_closed,
    milestone_open_work,
    /// no longer reported (X-Number isn't written any more)
    duplicate_number,
    /// concurrent setters disagree (reads)
    conflict,
    /// a stored value that doesn't parse (reads)
    invalid_stored_value,
    /// an event whose comment hasn't arrived (reads)
    pending_event,
    /// fails fsck, can't be read, or has an X-Rewritten-From that
    /// names one of its commits (push check)
    invalid_history,
    /// a Format-Version other than 1 (push check)
    unsupported_format,
    /// the new tip doesn't contain the old (push check)
    non_fast_forward,
    /// a delete no purge allows (push check)
    ref_deleted,
    /// refs/issuez-* that never leave a clone (push check)
    local_ref,
    /// not a UUID under an issuez prefix (push check)
    bad_ref_name,
    /// a new commit not by the pusher (push check)
    author_mismatch,
    /// purged issue or text coming back (push check)
    purged,
    /// a purge without ISSUEZ_OPT_ALLOW_PURGE (push check)
    purge_not_allowed,
    /// a tombstone commit that doesn't read as one (push check)
    not_a_purge,
    /// an attachments commit that isn't derived (push check)
    not_derived,
    /// completing a milestone that an open milestone blocks
    milestone_blocked,
    /// an open or completed milestone has the name already
    milestone_name_taken,
    /// a ref under refs/patches/ on a commit that is no revision of its
    /// patch, or not the one it names (push check)
    not_a_revision,
    _,

    pub const c_name = "issuez_problem_kind";
    pub const c_prefix = "ISSUEZ_PROBLEM_";
};

pub const Field = enum(u32) {
    unknown = 0,
    title,
    description,
    comment,
    state,
    workflow_state,
    labels,
    assignees,
    priority,
    milestone,
    parent,
    blocked_by,
    start_date,
    due_date,
    estimate,
    number,
    locked,
    ref,
    deleted,
    fixed_by,
    release,
    reason,
    /// writes: ADD str = the image's bytes, name = its file name, id = its v4 UUID if the caller
    /// chooses it; REMOVE str = a UUID
    attachments,
    /// update: ADD str = an emoji, REMOVE str takes it back; alone, with REACTION_TARGET for a
    /// comment, EXPECT and SUBJECT
    reactions,
    /// milestones
    name,
    milestone_status,
    /// a host field (X-Forgejo-*) or another unknown trailer
    extra,
    /// timeline only: the lock's reason changed (the LOCKED change of the same commit carries it
    /// too)
    lock_reason,
    /// X-Rank, the place in an order set by hand
    rank,
    /// patches: the branch it is to be merged into
    base,
    /// patches: the branch it comes from
    head,
    /// patches: not ready for review
    draft,
    /// patches: the commit proposed
    revision,
    /// patches: whose review is asked for
    reviewers,
    /// patches: the issues merging it closes
    closes,
    _,

    pub const c_name = "issuez_field";
    pub const c_prefix = "ISSUEZ_FIELD_";

    pub fn key(field: Field) []const u8 {
        return switch (field) {
            .title => "Title",
            .description => "Description",
            .comment => "Comment",
            .state => "State",
            .workflow_state => "X-Workflow-State",
            .labels => "Labels",
            .assignees => "Assignee",
            .priority => "Priority",
            .milestone => "X-Milestone-Id",
            .parent => "X-Parent",
            .blocked_by => "X-Blocked-By",
            .start_date => "X-Start-Date",
            .due_date => "X-Due-Date",
            .estimate => "X-Estimate-Minutes",
            .number => "X-Number",
            .locked => "X-Locked",
            .ref => "X-Ref",
            .deleted => "X-Deleted",
            .fixed_by => "Fixed-By",
            .release => "Release",
            .reason => "Reason",
            .attachments => "X-Attachment",
            .reactions => "X-Reaction",
            .name => "Name",
            .milestone_status => "X-Milestone-Status",
            .extra => "",
            .lock_reason => "X-Lock-Reason",
            .rank => "X-Rank",
            .base => "X-Base",
            .head => "X-Head",
            .draft => "X-Draft",
            .revision => "X-Revision",
            .reviewers => "X-Reviewers",
            .closes => "X-Closes",
            .unknown, _ => "",
        };
    }
};

pub const Verb = enum(u32) {
    unknown = 0,
    /// scalar or option: the value
    set,
    /// scalar: none; set: empty; option: default
    clear,
    /// set or list option: one member
    add,
    /// set: one member
    remove,
    /// milestone: follow the parent's
    inherit,
    _,

    pub const c_name = "issuez_verb";
    pub const c_prefix = "ISSUEZ_OP_";
};

pub const Opt = enum(u32) {
    unknown = 0,

    /// writes: oid. Fail with VERSION_MISMATCH if the tip isn't this
    expect = 0x100,
    /// writes: str. Commit subject where the library picks one
    subject,
    /// writes: str. Provenance for imports; not an issue field
    original_author,
    /// writes: str
    original_id,
    /// update: oid. The write edits this comment instead: COMMENT SET is its new text, with
    /// ATTACHMENTS, EXPECT and SUBJECT
    edit_comment,
    /// update: num. Fail with VERSION_MISMATCH unless the text the write edits (the description
    /// with SET DESCRIPTION, the comment with EDIT_COMMENT) was edited exactly this often (its EDIT
    /// revisions): a form's version of the text, which other changes to the issue don't touch
    expect_edits,
    /// update: oid. The write hides this comment instead; only EXPECT and SUBJECT go with it
    delete_comment,
    /// update: oid. The write shows this hidden comment again; only EXPECT and SUBJECT go with it
    restore_comment,
    /// update: oid. The comment REACTIONS ADD or REMOVE is on; without it, the issue
    reaction_target,
    /// ADD str: "<id> <media_type> <size> sha256:<sha256> <name>", from
    /// issuez_prepared_attachment_info; external storage only
    prepared_attachment,
    /// update: str, an issue's full UUID. The issue goes right before that one in your order, among
    /// the issues of its board column, its key (RANK) chosen to fit, with the other changes; not
    /// with RANK, a comment event, a reaction or DELETED
    rank_before,
    /// update: str. As RANK_BEFORE, right after that issue
    rank_after,
    /// writes: str, a Provider-ID ("forgejo:git.example.com/o/r#12"): the issue's number on that
    /// forge. On create on the root; alone in an update, a "Record export to <forge> #12" commit.
    /// How a host numbers its issues (PUSH_CHECK's HOST_REPOSITORY). github:, gitea: and
    /// forgejo: IDs must name a repository and a number; another tracker's ("gitlab:g/app#3")
    /// is written as given
    provider_id,
    /// update: oid. COMMENT answers this comment
    reply_to,
    /// update: oid, any comment of the thread. The write settles the thread instead; only EXPECT
    /// and SUBJECT go with it
    resolve_thread,
    /// update: oid. The write opens the thread again; as RESOLVE_THREAD
    unresolve_thread,
    /// threads, review: num 0/1 (default 0). The drafts kept in this repository are among the
    /// threads; a review submits them, before its comments
    drafts,

    /// query: num 0 not done (default), 1 done, -1 any
    q_done = 0x200,
    /// query: num 0 (default), 1, -1
    q_deleted,
    /// query: ADD str; members OR
    q_state,
    /// query: ADD str; OR
    q_workflow_state,
    /// query: ADD str; must have all
    q_label,
    /// query: ADD str; must have none
    q_not_label,
    /// query: SET
    q_no_labels,
    /// query: ADD str, an email or user id, "" unassigned; OR
    q_assignee,
    /// query: ADD str; OR
    q_author,
    /// query: ADD num (issuez_priority); OR
    q_priority,
    /// query: ADD str, the effective milestone, "" none; OR
    q_milestone,
    /// query: SET str
    q_parent,
    /// query: SET num 1 actively blocked, 0 not
    q_blocked,
    /// query: SET num after, num2 before (unix; 0 open end)
    q_updated,
    /// query: SET str, a fixed string; num 1 ignores case
    q_text,
    /// query: SET num (issuez_sort), num2 1 ascending
    q_order,
    /// query: SET num (default 100)
    q_limit,
    /// query: SET str, a cursor from issuez_issue_list_next_cursor
    q_after,
    /// query: num 0 only issues (default), 1 only patches, -1 both
    q_patches,
    /// query: ADD str, an email: patches that wait for its review; OR
    q_review_requested,

    /// open: str. Default "git" from PATH
    git_path = 0x300,
    /// open: SET name=str; CLEAR without name starts empty. Default: the process environment
    env,
    /// open: person (name, email), without <, >, newline or NUL. Default: git's identity
    committer,
    /// open: ADD str; overrides git config issue.doneStates
    done_state,
    /// open: ADD str; overrides issue.workflowStates
    workflow_state,
    /// open: ADD str; one "scope/x" label per issue: adding one takes the others off, two in one
    /// write are refused
    exclusive_scope,
    /// open: ADD str; allowed EXTRA keys (default "X-Forgejo-")
    extra_prefix,
    /// open: num; concurrent git sessions (default 4)
    pool_size,
    /// open: num
    timeout_local_ms,
    /// open: name ("max_labels", ...), num
    limit,
    /// open: num; issues kept loaded for queries (default 10000, 0 off)
    cache_issues,
    /// open: num 0/1 (default 1). 0: the caller keeps attachment bytes (a host's LFS store); writes
    /// store none and need no git-lfs
    attachment_store,
    /// open: str, the remote patches' branches are on ("origin"): BASE is read there, as last
    /// fetched, and a merge fetches from it and pushes to it. Default: none, the branches here,
    /// as a host has them
    patch_remote,

    /// push check: person; its user_id counts as pusher_user_id
    pusher = 0x500,
    /// push check: ADD str, the pusher's other verified emails
    pusher_email,
    /// push check: num (issuez_author_policy)
    author_policy,
    /// push check: num 0/1 (default 0)
    allow_numbers,
    /// push check: str, the quarantine's GIT_OBJECT_DIRECTORY
    object_dir,
    /// push check: str, GIT_ALTERNATE_OBJECT_DIRECTORIES
    alternate_object_dirs,
    /// push check: num 0/1 (default 0), the pusher may push tombstones
    allow_purge,
    /// push check: ADD str, the pusher's UUIDs: under the author policy, a new commit's X-Author-Id
    /// must be one
    pusher_user_id,
    /// push check: str, the host's own repository as a forge ("forgejo:git.example.com/o/r"):
    /// its issue numbers are Provider-IDs naming it, which only the host writes unless
    /// ALLOW_NUMBERS; NEEDS_NUMBER says which issues have none yet
    host_repository,

    /// threads: ADD str, only those on this file; diff: ADD str, only this file or directory. From
    /// the top of the tree; OR
    path = 0x600,
    /// threads: num 0/1 (default 0). Where they are in the work tree's files as they are, HEAD's
    /// in a bare repository; not with REVISION
    work_tree,
    /// diff: num, unchanged lines around a change (default 3)
    context,
    /// diff: num 0/1 (default 1). 0: only the files and how many lines changed
    hunks,

    /// merge: num (issuez_merge_strategy, default MERGE)
    merge_strategy = 0x700,
    /// merge: str, the message of the merge or the squashed commit. Default: "Merge patch 1a2b3c4:
    /// title", or the patch's title and description
    merge_message,
    /// merge: num, how many approvals it needs. Default: [patches] requiredApprovals of .gitissuez
    required_approvals,
    /// merge: num 0/1 (default 0). Despite missing approvals, change requests and open blockers
    force,
    /// merge: num 0/1 (default 0). Deletes the branch it comes from too, if that has nothing more
    delete_head,
    /// merge: num 0/1 (default 0). Everything but the merge: READY says it would go through now
    dry_run,
    _,

    pub const c_name = "issuez_opt";
    pub const c_prefix = "ISSUEZ_OPT_";
};

pub const OpList = enum(u32) {
    unknown = 0,
    issue_create,
    issue_update,
    milestone_create,
    milestone_update,
    query,
    open,
    push_check,
    patch_threads,
    patch_review,
    diff,
    patch_merge,
    _,

    pub const c_name = "issuez_op_list";
    pub const c_prefix = "ISSUEZ_LIST_";
};

pub const LogLevel = enum(u32) {
    off = 0,
    @"error",
    warn,
    info,
    /// one event per git request
    debug,
    trace,
    _,

    pub const c_name = "issuez_log_level";
    pub const c_prefix = "ISSUEZ_LOG_";
};

pub const State = enum(u32) {
    unknown = 0,
    open,
    closed,
    /// see issuez_issue_info.state_name
    other,
    _,

    pub const c_name = "issuez_state";
    pub const c_prefix = "ISSUEZ_STATE_";
};

pub const Priority = enum(u32) {
    /// also: not set
    unknown = 0,
    low,
    medium,
    high,
    critical,
    _,

    pub const c_name = "issuez_priority";
    pub const c_prefix = "ISSUEZ_PRIORITY_";
};

pub const EntryKind = enum(u32) {
    unknown = 0,
    created,
    /// comment points at it; may carry changes too
    comment,
    /// field changes only
    update,
    description_edit,
    comment_edit,
    comment_delete,
    comment_restore,
    reaction,
    /// changes only where it resolved a conflict
    merge,
    /// the thread comment starts is settled
    thread_resolve,
    /// the thread comment starts is open again
    thread_unresolve,
    _,

    pub const c_name = "issuez_entry_kind";
    pub const c_prefix = "ISSUEZ_ENTRY_";
};

pub const Sort = enum(u32) {
    unknown = 0,
    created,
    updated,
    /// the number on the default mirror's forge (issuez_issue_info.number)
    number,
    priority,
    due_date,
    comments,
    state,
    /// your order (X-Rank): issues with a key by key, then the rest oldest
    /// first; ascending reverses it, as for due dates and state
    rank,
    /// A to Z, ignoring ASCII case; ascending reverses it
    title,
    /// earliest first, the due date where there is no start date;
    /// ascending reverses it
    start_date,
    /// ascending reverses it
    id,
    _,

    pub const c_name = "issuez_sort";
    pub const c_prefix = "ISSUEZ_SORT_";
};

/// A `[mirrors]` key of `.gitissuez`.
pub const ConfigSetting = enum(u32) {
    unknown = 0,
    /// default: where issues go when one forge has to be picked
    default_mirror,
    /// commitNumbers: the mirror whose numbers commit messages use
    commit_numbers,
    /// deletions: mirror or hub
    deletions,
    /// maxDeletes
    max_deletes,
    /// maxWrites
    max_writes,
    /// priorityLabel
    priority_label,
    /// workflowLabel
    workflow_label,
    _,

    pub const c_name = "issuez_config_setting";
    pub const c_prefix = "ISSUEZ_CONFIG_";
};

/// An `[issue]` key of `.gitissuez`.
pub const IssueSetting = enum(u32) {
    unknown = 0,
    workflow_states,
    done_states,
    work_days,
    hours_per_day,
    _,

    pub const c_name = "issuez_issue_setting";
    pub const c_prefix = "ISSUEZ_ISSUE_SETTING_";
};

/// What a `[view]` shows.
pub const ViewKind = enum(u32) {
    unknown = 0,
    list,
    board,
    milestones,
    timeline,
    _,

    pub const c_name = "issuez_view_kind";
    pub const c_prefix = "ISSUEZ_VIEW_";
};

/// Which issues a view starts from.
pub const ViewScope = enum(u32) {
    unknown = 0,
    open,
    done,
    all,
    _,

    pub const c_name = "issuez_view_scope";
    pub const c_prefix = "ISSUEZ_VIEW_SCOPE_";
};

/// Which milestones a milestones view starts from.
pub const MilestoneScope = enum(u32) {
    unknown = 0,
    open,
    completed,
    retired,
    all,
    _,

    pub const c_name = "issuez_milestone_scope";
    pub const c_prefix = "ISSUEZ_MILESTONE_SCOPE_";
};

pub const MilestoneSort = enum(u32) {
    unknown = 0,
    /// earliest first
    due,
    /// A to Z
    name,
    /// least done first
    progress,
    /// most open work first
    open,
    /// worst first
    health,
    /// newest first
    created,
    _,

    pub const c_name = "issuez_milestone_sort";
    pub const c_prefix = "ISSUEZ_MILESTONE_SORT_";
};

/// A `[person]`'s identity key.
pub const PersonField = enum(u32) {
    unknown = 0,
    name,
    email,
    _,

    pub const c_name = "issuez_person_field";
    pub const c_prefix = "ISSUEZ_PERSON_";
};

pub const MilestoneStatus = enum(u32) {
    unknown = 0,
    open,
    completed,
    retired,
    _,

    pub const c_name = "issuez_milestone_status";
    pub const c_prefix = "ISSUEZ_MILESTONE_";
};

pub const FsckKind = enum(u32) {
    unknown = 0,
    /// error: fails one of upstream fsck's checks
    integrity,
    /// note: an X-Milestone-Status no reader takes; it reads as open
    milestone_status,
    /// note: an attachment trailer the history ignores
    attachment_trailer,
    /// note: an attachment's bytes aren't in this repository
    attachment_missing,
    /// error: an attachment's stored bytes don't match it
    attachment_corrupt,
    /// note: refs/attachments/<id> is missing or stale
    derived_ref,
    /// error: checking attachments failed
    attachments_failed,
    /// note: without git-lfs the bytes weren't checked
    bytes_unchecked,
    /// note: stored objects no issue references (failed writes)
    orphans,
    /// note: remote versions a merge refused, subject the remote
    quarantined,
    /// note: a hierarchy or blocker problem across issues
    projection,
    /// note: a milestone blocked by one that isn't there, itself, or a loop
    milestone_blocker,
    /// note: two milestones that aren't retired have one name
    milestone_name,
    /// note: a patch's revision without its ref refs/patches/<id>/<commit>
    revision_unpinned,
    /// note: a ref under refs/patches/ that names no revision of a patch
    stray_pin,
    _,

    pub const c_name = "issuez_fsck_kind";
    pub const c_prefix = "ISSUEZ_FSCK_";
};

pub const FsckFinding = extern struct {
    /// issuez_fsck_kind
    kind: u32,
    /// counted as an error; notes aren't
    is_error: bool,
    /// issuez_kind of subject; UNKNOWN for the repository
    subject_kind: u32,
    /// an issue or milestone UUID, a remote; {NULL,0} for the repository
    subject: Str,
    /// one sentence without a front end's commands
    message: Str,

    pub const c_name = "issuez_fsck_finding";
    pub const type_kind: TypeKind = .record;
};

pub const AuthorPolicy = enum(u32) {
    unknown = 0,
    /// default
    any,
    /// accept, flag commits not by the pusher
    warn,
    /// reject them
    enforce,
    _,

    pub const c_name = "issuez_author_policy";
    pub const c_prefix = "ISSUEZ_AUTHOR_";
};

pub const PushAction = enum(u32) {
    unknown = 0,
    /// not an issuez ref: the host's business
    ignored,
    create,
    fast_forward,
    /// rejected unless a tombstone allows it (ISSUEZ_OPT_ALLOW_PURGE)
    rewrite,
    /// rejected unless a tombstone allows it (ISSUEZ_OPT_ALLOW_PURGE)
    delete,
    _,

    pub const c_name = "issuez_push_action";
    pub const c_prefix = "ISSUEZ_PUSH_";
};

pub const CompletionKind = enum(u32) {
    unknown = 0,
    /// "label:": a key, its value to follow
    key,
    label,
    milestone,
    assignee,
    priority,
    state,
    workflow,
    is,
    parent,
    /// the milestones filter's has: and no:
    field,
    /// the milestones filter's due:
    due,
    /// whose review a patch waits for
    review,
    _,

    pub const c_name = "issuez_completion_kind";
    pub const c_prefix = "ISSUEZ_COMPLETION_";
};

// ─── Handles ───────────────────────────────────────────────────────────

fn Handle(comptime name: []const u8) type {
    return opaque {
        pub const c_name = name;
    };
}

pub const Error = Handle("issuez_error");
pub const Problems = Handle("issuez_problems");
pub const Cancel = Handle("issuez_cancel");
pub const Repo = Handle("issuez_repo");
pub const PreparedAttachment = Handle("issuez_prepared_attachment");
pub const Snapshot = Handle("issuez_snapshot");
pub const Issue = Handle("issuez_issue");
pub const IssueList = Handle("issuez_issue_list");
pub const Write = Handle("issuez_write");
pub const Milestone = Handle("issuez_milestone");
pub const MilestoneList = Handle("issuez_milestone_list");
pub const FsckReport = Handle("issuez_fsck_report");
pub const PushVerdicts = Handle("issuez_push_verdicts");
pub const PurgeResult = Handle("issuez_purge_result");
pub const RepoConfig = Handle("issuez_repo_config");
pub const Completion = Handle("issuez_completion");
pub const Threads = Handle("issuez_threads");
pub const Diff = Handle("issuez_diff");
pub const RangeDiff = Handle("issuez_range_diff");
pub const Merge = Handle("issuez_merge");

// ─── Records ───────────────────────────────────────────────────────────

pub const TypeKind = enum {
    /// Frozen: copied freely, used in both directions.
    value,
    /// Owned by the library; grows only at the end.
    record,
    /// Allocated by the caller; frozen, with reserved space.
    input,
};

pub const Problem = extern struct {
    /// issuez_problem_kind
    kind: u32,
    /// issuez_field: what the caller should highlight
    field: u32,
    /// trailer key, for ISSUEZ_FIELD_EXTRA
    key: Str,
    /// the offending value, when there is one
    value: Str,
    /// the other issue or milestone UUID involved
    subject: Str,
    /// human-readable
    message: Str,
    /// the op that caused it; -1 when not from an op
    op_index: i64,

    pub const c_name = "issuez_problem";
    pub const type_kind: TypeKind = .record;
};

pub const LogEvent = extern struct {
    /// issuez_log_level
    level: u32,
    /// "issue.update", "git.cat-file", "repo.open"
    operation: Str,
    message: Str,
    /// {NULL,0} when not about a repo
    repo_path: Str,
    /// issue/milestone UUID or ref, if any
    subject: Str,
    /// -1 when not a timed step
    duration_ns: i64,
    /// retry number, 0 for the first
    attempt: u32,

    pub const c_name = "issuez_log_event";
    pub const type_kind: TypeKind = .record;
};

pub const LogFn = ?*const fn (userdata: ?*anyopaque, event: *const LogEvent) callconv(.c) void;

pub const IssueInfo = extern struct {
    id: Str,
    /// pass as expect
    tip: Oid,
    /// its number on the default mirror's forge (.gitissuez: the only mirror,
    /// or [mirrors] default), what #n names; false and 0 when it isn't there
    has_number: bool,
    number: u64,
    format_version: Str,
    commit_count: u32,
    title: Str,
    description: Str,
    author: ?*const Person,
    created: Time,
    updated: Time,
    /// issuez_state
    state: u32,
    /// "open", "closed", "wontfix", ...
    state_name: Str,
    /// closed or one of the repo's done states
    is_done: bool,
    /// defaulted for open issues; {NULL,0} for done ones
    workflow_state: Str,
    /// who last made the issue done; NULL while it isn't
    closed_by: ?*const Person,
    /// when closed_by did; zero while it isn't done
    closed_at: Time,
    fixed_by: Str,
    release: Str,
    reason: Str,
    is_deleted: bool,
    is_locked: bool,
    lock_reason: Str,
    /// issuez_priority
    priority: u32,
    /// direct only, not one inherited from a parent
    milestone_id: Str,
    parent_id: Str,
    /// zero: none
    start_date: Date,
    /// zero: none
    due_date: Date,
    /// false: no estimate, and estimate_minutes is 0; true with 0 is an estimate of 0
    has_estimate_minutes: bool,
    estimate_minutes: u32,
    /// a branch or tag
    ref: Str,
    /// an imported issue's author in the other tracker; {NULL,0} otherwise
    original_author: Str,
    original_id: Str,
    /// issuez_issue_load_since's since isn't in the history; false from other loads
    rewritten: bool,
    /// its key in your order (X-Rank); {NULL,0} for none
    rank: Str,
    /// issuez_kind: ISSUE or PATCH (see issuez_issue_patch); UNKNOWN: a kind this version
    /// doesn't know
    kind: u32,

    pub const c_name = "issuez_issue_info";
    pub const type_kind: TypeKind = .record;
};

pub const ForgeId = extern struct {
    /// the mirror's name in .gitissuez
    mirror: Str,
    /// what it is shown with: the mirror's alias, else its name (gh in gh#40)
    label: Str,
    /// the issue's number on that forge
    number: u64,
    /// the issue's page there
    url: Str,

    pub const c_name = "issuez_forge_id";
    pub const type_kind: TypeKind = .record;
};

pub const ConfigMirror = extern struct {
    /// the section's subsection, its name for good
    name: Str,
    /// github:owner/repo, forgejo:host/owner/repo, ...
    url: Str,
    /// {NULL,0}: none
    alias: Str,
    /// [mirrors] default names it, or it is the only mirror
    is_default: bool,

    pub const c_name = "issuez_config_mirror";
    pub const type_kind: TypeKind = .record;
};

pub const ConfigSettings = extern struct {
    /// the mirror's name; {NULL,0}: none set
    default_mirror: Str,
    /// the mirror's name; {NULL,0}: the default mirror's
    commit_numbers: Str,
    /// mirror or hub
    deletions: Str,
    max_deletes: u32,
    max_writes: u32,
    priority_label: Str,
    workflow_label: Str,

    pub const c_name = "issuez_config_settings";
    pub const type_kind: TypeKind = .record;
};

pub const ConfigPerson = extern struct {
    /// the section's subsection
    key: Str,
    /// {NULL,0}: not set
    name: Str,
    email: Str,
    /// see issuez_repo_config_login_at
    login_count: usize,

    pub const c_name = "issuez_config_person";
    pub const type_kind: TypeKind = .record;
};

pub const ConfigLogin = extern struct {
    /// the mirror's name, lowercase as git reads keys
    mirror: Str,
    login: Str,

    pub const c_name = "issuez_config_login";
    pub const type_kind: TypeKind = .record;
};

pub const ConfigView = extern struct {
    /// the section's subsection: one line, at most 32 bytes
    name: Str,
    /// the tab's digit, '5' to '9' or '0'; 0: none
    key: u8,
    /// issuez_view_kind
    kind: u32,
    /// words and key:value terms, as in the terminal UI's filter
    filter: Str,
    /// issuez_view_scope; 0 for milestones
    scope: u32,
    /// issuez_milestone_scope; 0 unless milestones
    milestone_scope: u32,
    /// issuez_sort, but not NUMBER or COMMENTS; 0 for milestones
    sort: u32,
    /// issuez_milestone_sort; 0 unless milestones
    milestone_sort: u32,
    /// the sort's natural order the other way round
    reverse: bool,
    /// issuez_sort: orders the issues equal in sort; 0: none
    then: u32,
    then_reverse: bool,
    /// sub-issues under their parents
    tree: bool,

    pub const c_name = "issuez_config_view";
    pub const type_kind: TypeKind = .record;
};

pub const ConfigProblem = extern struct {
    /// the line of .gitissuez
    line: u32,
    message: Str,

    pub const c_name = "issuez_config_problem";
    pub const type_kind: TypeKind = .record;
};

pub const MilestoneInfo = extern struct {
    id: Str,
    tip: Oid,
    name: Str,
    description: Str,
    /// issuez_milestone_status
    status: u32,
    /// zero: none
    due_date: Date,
    created: Time,
    /// of its latest commit
    updated: Time,
    /// false: no commit after the root set the status, and status_changed is zero
    has_status_changed: bool,
    /// when the status it has was set, by the last commit after the root that set it: a completed
    /// milestone's closing time
    status_changed: Time,
    /// who created it
    author: ?*const Person,
    /// a milestone it is blocked by (issuez_milestone_blocker_at) is open
    blocked: bool,

    pub const c_name = "issuez_milestone_info";
    pub const type_kind: TypeKind = .record;
};

pub const CompletionItem = extern struct {
    /// in place of the term: a whole term ("label:bug", "-@ada"), or a key ("label:")
    text: Str,
    /// what a list shows: the value ("bug"), the key; a parent's ID and title
    display: Str,
    /// issuez_completion_kind
    kind: u32,
    /// how many issues have it, a milestone's status; {"",0} for none
    detail: Str,
    /// higher is better; the items come best first
    score: i32,
    /// the typed characters' offsets into display: issuez_completion_position_at
    position_count: usize,

    pub const c_name = "issuez_completion_item";
    pub const type_kind: TypeKind = .record;
};

pub const Reaction = extern struct {
    /// ":+1:" or a unicode emoji, as written
    emoji: Str,
    /// see issuez_reaction_user_at
    user_count: usize,

    pub const c_name = "issuez_reaction";
    pub const type_kind: TypeKind = .record;
};

pub const Comment = extern struct {
    /// full commit OID: the comment's stable ID
    id: Oid,
    author: ?*const Person,
    created: Time,
    /// of the latest edit; = created if none
    updated: Time,
    /// current text, trailers stripped
    text: Str,
    edited: bool,
    /// text still readable, for moderators
    deleted: bool,
    /// see issuez_comment_attachment_at
    attachment_count: usize,
    /// imported: its author in the other tracker; {NULL,0} otherwise
    original_author: Str,
    /// imported: its ID in the other tracker
    original_id: Str,
    /// a purge took its text, attachments and origin; its fields stay
    purged: bool,
    /// the comment it answers; zero for none
    reply_to: Oid = .{},
    /// the thread it starts is settled
    resolved: bool = false,
    /// where it is in a patch's files; NULL when on none
    anchor: ?*const Anchor = null,
    /// issuez_verdict: it is a review of a patch; 0 otherwise
    verdict: u32 = 0,
    /// the revision a review judges
    reviewed: Oid = .{},
    /// not submitted yet, only in this repository (issuez_patch_threads with DRAFTS)
    draft: bool = false,

    pub const c_name = "issuez_comment";
    pub const type_kind: TypeKind = .record;
};

pub const PatchStatus = enum(u32) {
    unknown = 0,
    open,
    /// open, and not ready for review
    draft,
    merged,
    /// without being merged
    closed,
    _,

    pub const c_name = "issuez_patch_status";
    pub const c_prefix = "ISSUEZ_PATCH_";
};

pub const Verdict = enum(u32) {
    unknown = 0,
    approve,
    /// stands in a merge's way until its reviewer's next verdict
    request_changes,
    /// neither
    comment,
    _,

    pub const c_name = "issuez_verdict";
    pub const c_prefix = "ISSUEZ_VERDICT_";
};

pub const Side = enum(u32) {
    unknown = 0,
    /// the file in the revision
    new,
    /// the file in its base, for deleted lines
    old,
    _,

    pub const c_name = "issuez_side";
    pub const c_prefix = "ISSUEZ_SIDE_";
};

/// Where a comment was written, in the files of a patch's revision.
pub const Anchor = extern struct {
    /// the revision's commit
    revision: Oid,
    path: Str,
    /// issuez_side
    side: u32,
    /// from 1; 0: on the whole file
    first_line: u32,
    /// = first_line for one line
    last_line: u32,

    pub const c_name = "issuez_anchor";
    pub const type_kind: TypeKind = .record;
};

pub const PatchInfo = extern struct {
    /// issuez_patch_status
    status: u32,
    /// the branch it is to be merged into
    base: Str,
    /// the branch it comes from; {NULL,0} for none
    head: Str,
    /// the number of the revision proposed now, from 1 (issuez_issue_revision_at's k + 1); 0: none
    current: u32,
    /// what was merged; zero otherwise
    merged_revision: Oid,

    pub const c_name = "issuez_patch_info";
    pub const type_kind: TypeKind = .record;
};

pub const PatchRevision = extern struct {
    /// the commit proposed
    commit: Oid,
    /// its merge base with the base branch then: what a diff of it starts from; zero when unknown
    base: Oid,
    /// the issue commit that recorded it first
    recorded_in: Oid,
    /// who recorded it, whoever synced first: the commit says who wrote it
    author: ?*const Person,
    at: Time,

    pub const c_name = "issuez_patch_revision";
    pub const type_kind: TypeKind = .record;
};

pub const Review = extern struct {
    /// the comment with its summary
    comment: Oid,
    /// the revision it judges
    revision: Oid,
    /// issuez_verdict
    verdict: u32,
    author: ?*const Person,
    at: Time,
    /// an approval that counts (of the current revision, not the author's own), or a change request
    /// that stands
    counts: bool,

    pub const c_name = "issuez_review";
    pub const type_kind: TypeKind = .record;
};

/// Metadata prepared from validated image bytes. All strings belong to its handle.
pub const AttachmentSpec = extern struct {
    id: Str,
    media_type: Str,
    size: u64,
    sha256: Str,
    name: Str,

    pub const c_name = "issuez_attachment_spec";
    pub const type_kind: TypeKind = .record;
};

pub const Attachment = extern struct {
    /// v4 UUID; links in text are attachment:<id>
    id: Str,
    /// image/png, image/jpeg or image/webp
    media_type: Str,
    size: u64,
    /// 64 lowercase hex digits: the LFS object ID
    sha256: Str,
    name: Str,
    /// the commit that added it: a comment, the root, an edit
    added_in: Oid,
    added_by: ?*const Person,
    /// hidden by X-Attachment-Removed; its bytes are still referenced
    removed: bool,
    /// the comment it belongs to: added_in's comment, or the comment it edits; zero for the
    /// description's (the root, a description edit)
    comment: Oid = .{},
    /// when added_in was written
    at: Time = .{},

    pub const c_name = "issuez_attachment";
    pub const type_kind: TypeKind = .record;
};

pub const Change = extern struct {
    /// issuez_field; one change per field and member, whichever trailers said it
    field: u32,
    /// trailer key
    key: Str,
    /// issuez_verb: SET, CLEAR, ADD or REMOVE
    op: u32,
    /// canonical text: "2026-12-01", "high", a UUID, ...; the value before, also when the trailer
    /// didn't say it (a first TITLE: the root's subject, a first STATE: "open")
    old_value: Str,
    /// a cleared TITLE: the root's subject again
    new_value: Str,
    /// ASSIGNEES, REVIEWERS: the member removed, parsed; NULL otherwise
    old_person: ?*const Person = null,
    /// ASSIGNEES, REVIEWERS: the member added, parsed; NULL otherwise
    new_person: ?*const Person = null,
    /// START_DATE, DUE_DATE: parsed; zero: none
    old_date: Date = .{},
    /// START_DATE, DUE_DATE: parsed; zero: none
    new_date: Date = .{},
    /// STATE: whether the old state is done, by the repo's done states
    old_done: bool = false,
    /// STATE: whether the new state is done
    new_done: bool = false,
    /// LOCKED: the lock's reason as of this commit
    reason: Str = .{},

    pub const c_name = "issuez_change";
    pub const type_kind: TypeKind = .record;
};

pub const Entry = extern struct {
    /// issuez_entry_kind
    kind: u32,
    commit: Oid,
    author: ?*const Person,
    at: Time,
    /// COMMENT; the target for COMMENT_*; NULL otherwise
    comment: ?*const Comment,
    /// see issuez_entry_change_at
    change_count: usize,
    /// not reachable from issuez_issue_load_since's since; true elsewhere
    is_new: bool,

    pub const c_name = "issuez_entry";
    pub const type_kind: TypeKind = .record;
};

pub const RevisionKind = enum(u32) {
    unknown = 0,
    /// the comment itself, or the issue's root
    original,
    edit,
    /// text: what it hid
    delete,
    /// text: what it showed again
    restore,
    _,

    pub const c_name = "issuez_revision_kind";
    pub const c_prefix = "ISSUEZ_REVISION_";
};

pub const Revision = extern struct {
    /// the commit that wrote it: the comment, the root, or an event
    commit: Oid,
    author: ?*const Person,
    at: Time,
    /// issuez_revision_kind
    kind: u32,
    /// the whole text after it
    text: Str,

    pub const c_name = "issuez_revision";
    pub const type_kind: TypeKind = .record;
};

pub const Op = extern struct {
    /// issuez_verb
    verb: u32 = 0,
    /// issuez_field or issuez_opt
    target: u32 = 0,
    /// EXTRA key, ENV variable, LIMIT name, ATTACHMENTS file name
    name: Str = .{},
    str: Str = .{},
    /// integers, enums, flags (0/1), unix seconds
    num: i64 = 0,
    num2: i64 = 0,
    date: Date = .{},
    oid: Oid = .{},
    person: Person = .{},
    /// ADD ATTACHMENTS: the v4 UUID to give it (empty: one is picked)
    id: Str = .{},
    /// zero
    reserved: [2]u64 = @splat(0),

    pub const c_name = "issuez_op";
    pub const type_kind: TypeKind = .input;
};

pub const ReviewComment = extern struct {
    /// Markdown
    text: Str = .{},
    /// the comment it answers, which has the place then; zero: none
    reply_to: Oid = .{},
    /// the file it is on, from the top of the tree; empty: on the whole patch
    path: Str = .{},
    /// issuez_side; 0: NEW. OLD: the lines are counted as in the base, for deleted ones
    side: u32 = 0,
    /// from 1; 0: on the whole file
    first_line: u32 = 0,
    /// 0: the one line
    last_line: u32 = 0,
    /// the revision path and lines are of; zero: the one reviewed, or the current one
    revision: Oid = .{},
    /// zero
    reserved: [4]u64 = @splat(0),

    pub const c_name = "issuez_review_comment";
    pub const type_kind: TypeKind = .input;
};

pub const Thread = extern struct {
    /// settled
    resolved: bool,
    /// its lines changed or went since: it has no place, its first comment's anchor says where
    /// it was
    outdated: bool,
    /// where it is now; {NULL,0} when outdated, or on no file
    path: Str,
    /// issuez_side; 0 without a path
    side: u32,
    /// 0: on the whole file
    first_line: u32,
    last_line: u32,
    /// see issuez_thread_comment_at
    comment_count: usize,

    pub const c_name = "issuez_thread";
    pub const type_kind: TypeKind = .record;
};

pub const MergeStrategy = enum(u32) {
    unknown = 0,
    /// a merge commit, always
    merge,
    /// one commit with all changes, by the author of the first, the others as Co-authored-by
    squash,
    /// each commit again on top of the base, with its author and message
    rebase,
    /// the base branch moves to the patch's commit, or it isn't merged
    ff_only,
    _,

    pub const c_name = "issuez_merge_strategy";
    pub const c_prefix = "ISSUEZ_MERGE_STRATEGY_";
};

pub const MergeOutcome = enum(u32) {
    unknown = 0,
    merged,
    /// preview, DRY_RUN: nothing is in its way
    ready,
    /// see the obstacles
    refused,
    /// see the conflicts
    conflicts,
    /// it has another revision by now, not the one to merge: look at that one first
    superseded,
    _,

    pub const c_name = "issuez_merge_outcome";
    pub const c_prefix = "ISSUEZ_MERGE_";
};

pub const BranchMove = enum(u32) {
    /// not asked to
    unknown = 0,
    moved,
    /// it has the commit already
    current,
    /// no such branch here
    absent,
    /// it has commits the other doesn't
    diverged,
    /// changes in the work tree it is checked out in are in the way
    in_use,
    _,

    pub const c_name = "issuez_branch_move";
    pub const c_prefix = "ISSUEZ_BRANCH_MOVE_";
};

pub const BranchDelete = enum(u32) {
    /// not asked to
    unknown = 0,
    deleted,
    absent,
    /// it has other commits now: it stays
    moved,
    /// checked out in a work tree: it stays
    in_use,
    /// another open patch comes from it or goes into it: it stays
    needed,
    _,

    pub const c_name = "issuez_branch_delete";
    pub const c_prefix = "ISSUEZ_BRANCH_DELETE_";
};

pub const MergeInfo = extern struct {
    /// issuez_merge_outcome
    outcome: u32,
    /// the one merged, or to be; SUPERSEDED: the one it has now; zero when it has none
    revision: Oid,
    /// MERGED: the merge, the last commit written, or revision itself
    commit: Oid,
    /// the branch merged into; {NULL,0} when unknown
    base: Str,
    /// the base branch had it already, by a plain git merge say: only the patch is closed
    found: bool,
    /// whether it conflicts was looked at; a preview can't where the base branch or the commits
    /// aren't here, or git is older than 2.40
    conflicts_known: bool,
    /// issuez_branch_move: the base branch here, after a merge on the remote
    local_base: u32,
    /// DELETE_HEAD: the branch it came from; {NULL,0} otherwise
    head: Str,
    /// issuez_branch_delete: head on the remote
    head_remote: u32,
    /// issuez_branch_delete: head here
    head_local: u32,
    /// an issuez_code: MERGED, but what comes after went wrong with this, and the next sync does
    /// the rest; 0 otherwise
    trouble: u32,
    /// what it says of it
    trouble_message: Str,

    pub const c_name = "issuez_merge_info";
    pub const type_kind: TypeKind = .record;
};

pub const ObstacleKind = enum(u32) {
    unknown = 0,
    /// merged, closed or deleted
    done,
    draft,
    /// it has no commits
    no_revision,
    /// have of need
    approvals,
    /// person and review
    changes_requested,
    /// blocker isn't done
    blocked_by,
    _,

    pub const c_name = "issuez_obstacle_kind";
    pub const c_prefix = "ISSUEZ_OBSTACLE_";
};

pub const Obstacle = extern struct {
    /// issuez_obstacle_kind
    kind: u32,
    /// in a few words, in English: "it has 1 of 2 approvals"
    message: Str,
    /// FORCE merges despite it
    can_force: bool,
    /// APPROVALS
    have: u32,
    need: u32,
    /// CHANGES_REQUESTED: by whom; NULL otherwise
    person: ?*const Person,
    /// CHANGES_REQUESTED: the review's comment
    review: Oid,
    /// BLOCKED_BY: a UUID
    blocker: Str,

    pub const c_name = "issuez_obstacle";
    pub const type_kind: TypeKind = .record;
};

pub const ClosingResult = enum(u32) {
    unknown = 0,
    closed,
    /// it was already, or is deleted
    done,
    /// it isn't here
    missing,
    /// it stays open, see message
    refused,
    _,

    pub const c_name = "issuez_closing_result";
    pub const c_prefix = "ISSUEZ_CLOSING_";
};

pub const Closing = extern struct {
    id: Str,
    /// {NULL,0} when MISSING
    title: Str,
    /// issuez_closing_result
    result: u32,
    /// REFUSED: why, open sub-issues say
    message: Str,

    pub const c_name = "issuez_closing";
    pub const type_kind: TypeKind = .record;
};

pub const FileStatus = enum(u32) {
    unknown = 0,
    added,
    deleted,
    modified,
    renamed,
    copied,
    /// a file that became a symlink, say
    type_changed,
    _,

    pub const c_name = "issuez_file_status";
    pub const c_prefix = "ISSUEZ_FILE_";
};

pub const DiffFile = extern struct {
    /// issuez_file_status
    status: u32,
    /// {NULL,0} when added
    old_path: Str,
    /// {NULL,0} when deleted
    new_path: Str,
    /// as in a tree: 0100644, 0100755, 0120000 (a symlink), 0160000 (a submodule); 0: none
    old_mode: u32,
    new_mode: u32,
    /// zero when added
    old_blob: Oid,
    /// zero when deleted
    new_blob: Oid,
    /// RENAMED, COPIED: in percent
    similarity: u32,
    /// it has no lines: no hunks, and nothing is counted
    binary: bool,
    added: u32,
    deleted: u32,
    /// see issuez_diff_file_hunk_at
    hunk_count: usize,

    pub const c_name = "issuez_diff_file";
    pub const type_kind: TypeKind = .record;
};

pub const DiffHunk = extern struct {
    /// from 1; the line before when the hunk has none on that side
    old_start: u32,
    old_count: u32,
    new_start: u32,
    new_count: u32,
    /// what git found it to be in: a function's line, often
    section: Str,
    /// see issuez_diff_hunk_line_at
    line_count: usize,

    pub const c_name = "issuez_diff_hunk";
    pub const type_kind: TypeKind = .record;
};

pub const LineKind = enum(u32) {
    unknown = 0,
    context,
    added,
    deleted,
    _,

    pub const c_name = "issuez_line_kind";
    pub const c_prefix = "ISSUEZ_LINE_";
};

pub const DiffLine = extern struct {
    /// issuez_line_kind
    kind: u32,
    /// its number in the old file; 0 where it isn't
    old_line: u32,
    /// its number in the new file; 0 where it isn't
    new_line: u32,
    /// without its LF; bytes as they are, of any encoding
    text: Str,
    /// the file ends here without an LF
    no_newline: bool,

    pub const c_name = "issuez_diff_line";
    pub const type_kind: TypeKind = .record;
};

pub const CommitChange = enum(u32) {
    unknown = 0,
    same,
    /// see issuez_range_pair_line_at
    changed,
    added,
    deleted,
    _,

    pub const c_name = "issuez_commit_change";
    pub const c_prefix = "ISSUEZ_COMMIT_";
};

pub const RangePair = extern struct {
    /// issuez_commit_change
    change: u32,
    /// zero when added
    old_commit: Oid,
    /// zero when deleted
    new_commit: Oid,
    subject: Str,
    /// CHANGED: lines of the diff of the two commits' patches
    line_count: usize,

    pub const c_name = "issuez_range_pair";
    pub const type_kind: TypeKind = .record;
};

pub const RefUpdate = extern struct {
    ref: Str = .{},
    /// len 0 for a create
    old_oid: Oid = .{},
    /// len 0 for a delete
    new_oid: Oid = .{},
    /// zero
    reserved: [2]u64 = @splat(0),

    pub const c_name = "issuez_ref_update";
    pub const type_kind: TypeKind = .input;
};

pub const PushVerdict = extern struct {
    ref: Str,
    /// issuez_kind; ISSUEZ_KIND_UNKNOWN for other refs
    kind: u32,
    id: Str,
    /// issuez_push_action
    action: u32,
    accept: bool,
    /// why not, or what to flag (author mismatch under WARN)
    problems: ?*const Problems,
    /// with HOST_REPOSITORY: an issue without a Provider-ID naming it after the push, to give
    /// a number (SET PROVIDER_ID) once the push is in; false without HOST_REPOSITORY
    needs_number: bool,
    /// adds commits to a locked issue
    touches_locked: bool,
    /// new commits
    commit_count: usize,
    /// issues: the new commits as timeline entries, see issuez_push_verdict_entry_at; 0 for other
    /// kinds
    entry_count: usize,
    /// issues: who opened it (the pusher's own issue or not); NULL otherwise
    issue_author: ?*const Person = null,
    /// issues: attachments the new commits add, see issuez_push_verdict_attachment_at
    attachment_count: usize = 0,

    pub const c_name = "issuez_push_verdict";
    pub const type_kind: TypeKind = .record;
};

// ─── The header, in order ──────────────────────────────────────────────

pub const Func = struct {
    name: []const u8,
    T: type,
    params: []const []const u8,
    doc: []const u8 = "",
};

pub const Helper = struct {
    name: []const u8 = "",
    verb: Verb = .unknown,
    /// A Field or Opt tag name; "opt:<name>" for an Opt that shares a
    /// Field's name.
    target: []const u8 = "",
    slot: enum {
        str,
        num,
        date,
        oid,
        person,
        none,
        name_str,
        committer,
        /// num and a str (a lock and its reason).
        num_str,
        /// str and num (a text query and its case).
        str_num,
        /// num and num2.
        num_num2,
        /// name and num (a limit).
        name_num,
        /// id, name and the bytes as str (an attachment).
        attachment,
    } = .none,
    /// The C type and name of the num slot's parameter: an enum's type,
    /// `bool` for a 0/1 flag.
    num_type: []const u8 = "int64_t",
    param: []const u8 = "v",
    /// The same for num2 (or the str of num_str and str_num).
    num2_type: []const u8 = "int64_t",
    param2: []const u8 = "v2",
};

/// `issuez_q_<query option>`, `issuez_<verb>_<field>` (one label: ADD and
/// REMOVE take the singular) or `issuez_opt_<option>`.
fn helperName(comptime verb: Verb, comptime target: []const u8) []const u8 {
    if (std.mem.startsWith(u8, target, "q_")) return "issuez_" ++ target;
    if (std.mem.startsWith(u8, target, "opt:")) return "issuez_opt_" ++ target[4..];
    if (!@hasField(Field, target)) return "issuez_opt_" ++ target;
    const one = (verb == .add or verb == .remove) and target[target.len - 1] == 's';
    return "issuez_" ++ @tagName(verb) ++ "_" ++ if (one) target[0 .. target.len - 1] else target;
}

/// A helper's row. `more` has its parameters where they aren't the default,
/// and its name where it doesn't follow from the target.
fn h(
    comptime verb: Verb,
    comptime target: []const u8,
    comptime slot: @FieldType(Helper, "slot"),
    comptime more: Helper,
) Helper {
    var row = more;
    row.verb = verb;
    row.target = target;
    row.slot = slot;
    if (row.name.len == 0) row.name = helperName(verb, target);
    return row;
}

pub const Item = union(enum) {
    /// A banner and an optional comment below it.
    section: struct { []const u8, []const u8 },
    /// A comment block.
    prose: []const u8,
    /// C text emitted as is.
    raw: []const u8,
    handles: []const type,
    type: type,
    func: Func,
    helpers: []const Helper,
};

fn f(
    comptime name: []const u8,
    comptime T: type,
    comptime params: []const []const u8,
    comptime doc: []const u8,
) Item {
    return .{ .func = .{ .name = name, .T = T, .params = params, .doc = doc } };
}

const Err = ?*?*Error;
const Can = ?*Cancel;
const OpsPtr = ?[*]const Op;

pub const preamble =
    \\issuez.h - C API of git-native-issuez.
    \\
    \\Issues stored in git (refs/issues/<uuid>), compatible with
    \\git-native-issue format 1. Meant to be wrapped by bindings (Go, Rust,
    \\Python, Node) and usable from plain C.
    \\
    \\Generated from src/capi/api.zig by src/capi/gen.zig: don't edit.
    \\
    \\--------------------------------- Conventions ---------------------------------
    \\
    \\Status codes
    \\  Fallible functions return issuez_code: ISSUEZ_OK (0) or an
    \\  ISSUEZ_E_* code, so a switch over it can warn on a missing case.
    \\  Their last parameter is `issuez_error **err`. Pass NULL to ignore the
    \\  details; otherwise *err is set on failure (free with issuez_error_free)
    \\  and left untouched on success. Accessors on loaded objects never fail
    \\  and take no err.
    \\
    \\Ownership
    \\  - Every handle a function hands back through an out parameter
    \\    (`issuez_x **out`) is owned by the caller: free it with that type's
    \\    issuez_x_free (NULL is a no-op). The exception says so: the repo is
    \\    closed with issuez_repo_close.
    \\  - Everything an accessor returns (strings, `const T *` records, list
    \\    items) is borrowed from the handle it came from and lives until that
    \\    handle is freed.
    \\  - Handles that need the repo keep it alive, so handles may be freed in
    \\    any order, from any thread; issuez_repo_close drops the caller's
    \\    reference.
    \\
    \\Types
    \\  - Value types (issuez_str, issuez_oid, issuez_time, issuez_date,
    \\    issuez_person) are frozen and copied freely.
    \\  - Records the library returns (issue and milestone info, comments,
    \\    entries, problems, ...) only ever grow at the end: read them through
    \\    the pointer, never copy one by value, never allocate one. Nested lists
    \\    are read with *_count and *_at accessors, never as arrays of records.
    \\  - Inputs the caller allocates (issuez_op, issuez_actor,
    \\    issuez_ref_update) are frozen and carry reserved space: zero it.
    \\  - Enum-valued fields of structs are uint32_t; the enums give the
    \\    values. Every enum has *_UNKNOWN = 0 (or OFF/OK) and may gain values
    \\    in minor versions: handle unknown values.
    \\
    \\Strings
    \\  issuez_str is ptr+len, UTF-8 (not validated where git doesn't), and
    \\  every string the library returns is also NUL-terminated (ptr[len] ==
    \\  0). An absent optional string is {NULL, 0}; an empty one is {"", 0}.
    \\  Inputs are read during the call only and never retained; for inputs
    \\  {NULL,0} and {"",0} mean the same.
    \\
    \\Writes
    \\  A write is one commit: a comment, a state change (with FIXED_BY,
    \\  RELEASE, REASON) and field edits together. A delete or restore is a
    \\  commit of its own, and a description edit can't carry a comment;
    \\  those combinations fail with ISSUEZ_E_INVALID_VALUE, problem INCOMPATIBLE.
    \\
    \\Op lists (writes, queries, options)
    \\  Calls taking several optional values take an array of issuez_op: a
    \\  verb (SET, CLEAR, ADD, REMOVE, INHERIT), a target (an issuez_field or
    \\  an issuez_opt) and the value in the slot the target names (str, num,
    \\  num2, date, oid, person, name). There are no builder objects: a
    \\  static inline helper builds each op (issuez_set_title, issuez_add_label,
    \\  issuez_q_done, issuez_opt_git_path, ...). Use the helpers; the struct
    \\  is the ABI under them. examples/c/quickstart.c shows the idiom.
    \\  - Ops apply in order; a later op on the same scalar wins. A set is
    \\    replaced by CLEAR followed by ADDs.
    \\  - Unused slots must be zero: start from ISSUEZ_OP_INIT or a helper.
    \\  - Nothing is checked until the call, which then reports every problem
    \\    at once (ISSUEZ_E_INVALID_VALUE), each with the index of its op.
    \\    issuez_ops_validate checks the format alone, without a repo.
    \\
    \\Names
    \\  issuez_<handle>_<verb>, the verb saying what a call does:
    \\  - _open, _close        the repo (issuez_repo_open, issuez_repo_close)
    \\  - _new                 a handle built from what the call is given
    \\                         (issuez_cancel_new)
    \\  - _load*               an issue or milestone, read from git
    \\  - _info_of             a handle's single values, one record
    \\                         (issuez_issue_info_of, issuez_milestone_info_of)
    \\  - _take                a value read off the repo into a handle
    \\                         (issuez_snapshot_take)
    \\  - plain verbs          operations (issuez_query_run, issuez_issue_update)
    \\  - _free                every other handle
    \\  - _len, _at            the items of a list handle
    \\  - _<item>_count, _<item>_at
    \\                         a list inside another handle
    \\                         (issuez_issue_label_count);
    \\                         a _count without an _at is a plain number
    \\
    \\Optional values
    \\  Optional strings are an issuez_str, {NULL,0} when absent; optional
    \\  objects (oids, actors) a pointer, NULL when absent.
    \\
    \\Threads
    \\  An issuez_repo is safe to use from any number of threads at once; it
    \\  keeps a pool of git sessions. Loaded objects are immutable and can be
    \\  read from any thread. issuez_repo_close may come while other threads'
    \\  calls on the repo run: each holds the repo until it returns. It must
    \\  not race a call's start: a call made after it, or at the same time,
    \\  uses a freed repo.
    \\
    \\Blocking, cancellation and signals
    \\  Calls that touch git block. They take an `issuez_cancel *` (may be
    \\  NULL): triggering it from any thread makes the call return
    \\  ISSUEZ_E_CANCELLED within about 50 ms, killing a git request that is
    \\  running. Writes are atomic: a write that returns
    \\  CANCELLED didn't happen (a ref update, once started, isn't
    \\  interrupted), and one whose commit landed returns OK, memory left
    \\  or not: its receipt is allocated first, and its entry may then
    \\  lack its changes and author. Exceptions, where a failed call
    \\  may have written: GIT when git's answer to the ref update couldn't
    \\  be read, and an issuez_purge_comment that can't read the issue
    \\  back. Reload to see which. An issuez_patch_merge makes several
    \\  writes and may have merged whatever it returns but OK. The library
    \\  installs no signal handlers. It writes to
    \\  pipes, so a host must not die of SIGPIPE: ignore it, or handle it as
    \\  the Go runtime does.
    \\
    \\IDs
    \\  Operations take full canonical UUIDs (lowercase, hyphenated). Turn
    \\  user input ("a7f3", "#12") into one with issuez_resolve_one. Versions and
    \\  commits are issuez_oid values.
;

pub const items = [_]Item{
    .{ .section = .{ "Version and init", "" } },
    .{ .raw =
    \\#define ISSUEZ_VERSION_MAJOR @MAJOR@
    \\#define ISSUEZ_VERSION_MINOR @MINOR@
    \\#define ISSUEZ_VERSION_PATCH @PATCH@
    \\/* Major in the high 16 bits, minor in the low 16. The library accepts a
    \\ * header with the same major and a minor <= its own; before 1.0 the minor
    \\ * must match. */
    \\#define ISSUEZ_ABI_VERSION ((ISSUEZ_VERSION_MAJOR << 16) | ISSUEZ_VERSION_MINOR)
    },
    .{ .handles = &.{ Error, Write, Milestone } },
    // Every fallible function returns it, issuez_init first.
    .{ .type = Code },
    f(
        "issuez_version",
        fn () callconv(.c) [*:0]const u8,
        &.{},
        "\"1.2.3\", or \"1.2.3-12-ga3e21cfa\" built from a git checkout past the tag. " ++
            "Static storage.",
    ),
    f(
        "issuez_init",
        fn (u32, Err) callconv(.c) Code,
        &.{ "abi_version", "err" },
        "Checks that the header and the library match: ISSUEZ_E_ABI when they " ++
            "don't. Optional: the first call of any function initialises the " ++
            "library; further calls are cheap no-ops.",
    ),

    .{ .section = .{ "Basic types", "" } },
    .{ .type = Str },
    .{ .raw =
    \\/* From a C literal or a NUL-terminated string. */
    \\#ifdef __cplusplus
    \\#define ISSUEZ_STR(lit) (issuez_str{ (lit), sizeof(lit) - 1 })
    \\#else
    \\#define ISSUEZ_STR(lit) ((issuez_str){ (lit), sizeof(lit) - 1 })
    \\#endif
    \\static inline issuez_str issuez_str_c(const char *s) {
    \\    issuez_str r;
    \\    r.ptr = s;
    \\    r.len = 0;
    \\    if (s) while (s[r.len]) r.len++;
    \\    return r;
    \\}
    },
    .{ .prose = "A git object ID: SHA-1 or SHA-256. A value type: copy it freely." },
    .{ .type = Oid },
    .{ .prose = "A point in time as git records it." },
    .{ .type = Time },
    .{ .prose = "A calendar day (start and due dates)." },
    .{ .type = Date },
    .{ .prose = "A person as stored in git." },
    .{ .type = Person },
    .{ .prose = "The acting user of a write: the commit's author. The committer is the " ++
        "identity the repo was opened with. Name and email can't hold <, >, a newline or " ++
        "a NUL, and the time zone is less than a day off UTC: else the write fails with " ++
        "INVALID_ARGUMENT." },
    .{ .type = Actor },

    .{ .section = .{ "Errors and problems", "" } },
    f(
        "issuez_code_name",
        fn (Code) callconv(.c) [*:0]const u8,
        &.{"code"},
        "Static and stable, e.g. \"VERSION_MISMATCH\".",
    ),
    .{ .handles = &.{Problems} },
    f("issuez_error_free", fn (?*Error) callconv(.c) void, &.{"err"}, ""),
    f("issuez_error_code", fn (?*const Error) callconv(.c) Code, &.{"err"}, ""),
    f(
        "issuez_error_message",
        fn (?*const Error) callconv(.c) Str,
        &.{"err"},
        "One sentence for humans, English, no trailing newline.",
    ),
    f(
        "issuez_error_subject",
        fn (?*const Error) callconv(.c) Str,
        &.{"err"},
        "What it is about, when known: an issue UUID, a ref, a field key.",
    ),
    f(
        "issuez_error_git_stderr",
        fn (?*const Error) callconv(.c) Str,
        &.{"err"},
        "git's stderr (trimmed, bounded), for GIT and LFS.",
    ),
    f(
        "issuez_error_current_tip",
        fn (?*const Error, ?*Oid) callconv(.c) bool,
        &.{ "err", "out" },
        "VERSION_MISMATCH: the issue's tip now.",
    ),
    f(
        "issuez_error_problems",
        fn (?*const Error) callconv(.c) ?*const Problems,
        &.{"err"},
        "INVALID_VALUE and GUARD carry every problem found. May be NULL.",
    ),
    f(
        "issuez_error_write",
        fn (?*const Error) callconv(.c) ?*const Write,
        &.{"err"},
        "A write that failed after its commit landed: its receipt, borrowed from " ++
            "err. NULL in this version: a cancelled write didn't happen, and one " ++
            "whose commit landed returns OK (see Blocking, cancellation and signals).",
    ),
    .{ .type = ProblemKind },
    .{ .type = Field },
    f(
        "issuez_field_key",
        fn (Field) callconv(.c) [*:0]const u8,
        &.{"field"},
        "Trailer key (\"Labels\", \"X-Due-Date\"), static storage.",
    ),
    .{ .type = Problem },
    f("issuez_problems_len", fn (?*const Problems) callconv(.c) usize, &.{"p"}, ""),
    f(
        "issuez_problems_at",
        fn (?*const Problems, usize) callconv(.c) ?*const Problem,
        &.{ "p", "i" },
        "",
    ),
    f(
        "issuez_problems_free",
        fn (?*Problems) callconv(.c) void,
        &.{"p"},
        "Only for lists returned as owned (`issuez_problems **out`).",
    ),

    .{ .section = .{
        "Op lists",
        "See \"Op lists\" in the conventions. Write targets, their slots and verbs:\n" ++
            "  TITLE, DESCRIPTION, COMMENT, STATE, FIXED_BY, RELEASE, REASON, NAME  SET str\n" ++
            "  REF                        SET str, CLEAR\n" ++
            "  WORKFLOW_STATE             SET str, CLEAR (default)\n" ++
            "  LABELS, BLOCKED_BY         ADD/REMOVE str, CLEAR\n" ++
            "  ASSIGNEES                  ADD/REMOVE person, CLEAR\n" ++
            "  PRIORITY                   SET num (issuez_priority), CLEAR\n" ++
            "  MILESTONE                  SET str (UUID), CLEAR, INHERIT\n" ++
            "  PARENT                     SET str (UUID), CLEAR\n" ++
            "  START_DATE, DUE_DATE       SET date, CLEAR\n" ++
            "  ESTIMATE                   SET num (minutes), CLEAR\n" ++
            "  LOCKED                     SET num (0/1), str (reason)\n" ++
            "  DELETED                    SET num (0/1): soft delete and restore\n" ++
            "  NUMBER                     refused: forges number issues (forge IDs)\n" ++
            "  MILESTONE_STATUS           SET num (issuez_milestone_status)\n" ++
            "  EXTRA                      SET name, str (\"\" clears)\n" ++
            "Patches (a create with BASE makes one; an update on an issue fails):\n" ++
            "  BASE                       SET str, the branch to merge into\n" ++
            "  HEAD                       SET str, the branch it comes from, CLEAR\n" ++
            "  REVISION                   SET oid, the commit proposed; zero: HEAD's now\n" ++
            "  DRAFT                      SET num (0/1)\n" ++
            "  REVIEWERS                  ADD/REMOVE person\n" ++
            "  CLOSES                     ADD/REMOVE str (UUID)\n" ++
            "DESCRIPTION on create is the body; on update a description-edit event,\n" ++
            "which can't share a commit with COMMENT. COMMENT on create is INCOMPATIBLE.",
    } },
    .{ .type = Verb },
    .{ .type = Opt },
    .{ .type = Op },
    .{ .raw =
    \\#ifdef __cplusplus
    \\#define ISSUEZ_OP_INIT {}
    \\#else
    \\#define ISSUEZ_OP_INIT { 0 }
    \\#endif
    \\#define ISSUEZ_COUNT(arr) (sizeof(arr) / sizeof((arr)[0]))
    },
    .{ .type = OpList },
    f(
        "issuez_ops_validate",
        fn (OpList, OpsPtr, usize, ?*?*Problems, Err) callconv(.c) Code,
        &.{ "list", "ops", "n", "out", "err" },
        "Format rules only (no repo): verbs, slots, value grammar, default limits. " ++
            "*out is an empty list when everything is fine.",
    ),
    .{ .prose = "Helpers that build each op are at the end, under \"Op helpers\", after " ++
        "the enums they take." },

    .{ .section = .{ "Cancel and logging", "" } },
    .{ .handles = &.{Cancel} },
    f("issuez_cancel_new", fn () callconv(.c) ?*Cancel, &.{}, "NULL when out of memory."),
    f(
        "issuez_cancel_trigger",
        fn (?*Cancel) callconv(.c) void,
        &.{"c"},
        "Thread-safe and idempotent; affects every call using this token.",
    ),
    f("issuez_cancel_free", fn (?*Cancel) callconv(.c) void, &.{"c"}, ""),
    .{ .type = LogLevel },
    .{ .type = LogEvent },
    .{ .raw = "typedef void (*issuez_log_fn)(void *userdata, const issuez_log_event *event);" },
    f(
        "issuez_set_logger",
        fn (LogLevel, LogFn, ?*anyopaque) callconv(.c) void,
        &.{ "min_level", "cb", "userdata" },
        "Process-wide. Called from any thread, possibly concurrently; the event " ++
            "lives only during the call. Must not call back into issuez. NULL cb disables.",
    ),

    .{ .section = .{ "Repo", "" } },
    .{ .handles = &.{Repo} },
    f(
        "issuez_repo_open",
        fn (Str, OpsPtr, usize, ?*?*Repo, Err) callconv(.c) Code,
        &.{ "path", "opts", "n_opts", "out", "err" },
        "path: a work tree, any directory in it, or the git dir of a bare repo. " ++
            "opts: ISSUEZ_OPT_GIT_PATH .. ISSUEZ_OPT_PATCH_REMOTE (may be NULL, 0). Checks " ++
            "git's version; git sessions start lazily.",
    ),
    f(
        "issuez_repo_close",
        fn (?*Repo) callconv(.c) void,
        &.{"repo"},
        "Drops the caller's reference (see Ownership).",
    ),
    f("issuez_repo_git_dir", fn (?*const Repo) callconv(.c) Str, &.{"repo"}, ""),
    f(
        "issuez_repo_set_logger",
        fn (?*Repo, LogLevel, LogFn, ?*anyopaque) callconv(.c) void,
        &.{ "repo", "min_level", "cb", "userdata" },
        "A logger for this repo's calls, in place of the process-wide one (issuez_set_logger) " ++
            "while they run; the same rules. NULL cb goes back to the process-wide one.",
    ),
    f(
        "issuez_repo_begin_import",
        fn (?*Repo, Can, ?*?*Repo, Err) callconv(.c) Code,
        &.{ "repo", "cancel", "out", "err" },
        "A staging repo inheriting repo's settings and options, sharing its objects. " ++
            "Replay with ordinary writes, then commit_import. Closing it removes its " ++
            "private refs, also after failure. The target stays alive while staging. " ++
            "Do not write to a staging repo concurrently with commit or close. It has " ++
            "none of the target's branches, so create patches in the target itself.",
    ),
    f(
        "issuez_repo_commit_import",
        fn (?*Repo, Can, ?*usize, Err) callconv(.c) Code,
        &.{ "staging", "cancel", "adopted", "err" },
        "Publishes staging's shared refs to its target in one transaction. CONTENDED " ++
            "if a target ref already exists; no refs are published then. Call once on " ++
            "success, stop writing and close staging. Does not publish local cache refs.",
    ),
    f(
        "issuez_repo_limit",
        fn (?*const Repo, Str, ?*u64) callconv(.c) bool,
        &.{ "repo", "name", "out" },
        "The effective value of a limit (\"max_attachment_bytes\", \"cas_retries\", the " ++
            "names ISSUEZ_OPT_LIMIT takes); false for no such limit.",
    ),

    .{ .section = .{ "Resolve and change detection", "" } },
    .{ .type = Kind },
    .{ .raw =
    \\/* The buffer issuez_resolve_one writes: a hyphenated UUID and a NUL. */
    \\#define ISSUEZ_UUID_BUFSIZE 37
    },
    f(
        "issuez_resolve_one",
        fn (?*Repo, Kind, Str, Can, ?[*]u8, Err) callconv(.c) Code,
        &.{ "repo", "kind", "input", "cancel", "buf", "err" },
        "User input to a UUID: a full UUID, a unique prefix (\"a7f3\"), a forge ID " ++
            "(\"gh#40\", \"#40\" on the default mirror, \"github:owner/repo#40\"), or for " ++
            "milestones a name. Exactly one, or NOT_FOUND / AMBIGUOUS. " ++
            "Writes the UUID and a NUL into buf (ISSUEZ_UUID_BUFSIZE bytes).",
    ),
    .{ .prose = "Snapshot: every issue and milestone ref with its tip. Cheap (no issue is " ++
        "read). A host stores what it indexed in the encoding issuez_snapshot_decode reads." },
    .{ .handles = &.{Snapshot} },
    f(
        "issuez_snapshot_take",
        fn (?*Repo, Can, ?*?*Snapshot, Err) callconv(.c) Code,
        &.{ "repo", "cancel", "out", "err" },
        "",
    ),
    f("issuez_snapshot_free", fn (?*Snapshot) callconv(.c) void, &.{"s"}, ""),
    f("issuez_snapshot_len", fn (?*const Snapshot) callconv(.c) usize, &.{"s"}, ""),
    f(
        "issuez_snapshot_at",
        fn (?*const Snapshot, usize, ?*Kind, ?*Str, ?*Oid) callconv(.c) void,
        &.{ "s", "i", "kind", "id", "tip" },
        "The i-th entry, sorted by kind, then UUID.",
    ),
    f(
        "issuez_snapshot_decode",
        fn (Str, ?*?*Snapshot, Err) callconv(.c) Code,
        &.{ "bytes", "out", "err" },
        "The stable, versioned encoding: \"issuez-snapshot 1\\n\", then a line " ++
            "\"i <uuid> <tip>\\n\" or \"m <uuid> <tip>\\n\" per issue or milestone, the tip in " ++
            "full lowercase hex. Empty bytes decode to an empty snapshot.",
    ),

    .{ .section = .{ "Issues: read", "" } },
    .{ .handles = &.{ Issue, IssueList } },
    f(
        "issuez_issue_load",
        fn (?*Repo, Str, Can, ?*?*Issue, Err) callconv(.c) Code,
        &.{ "repo", "id", "cancel", "out", "err" },
        "",
    ),
    f(
        "issuez_issue_load_at",
        fn (?*Repo, Str, ?*const Oid, ?*const Oid, Can, ?*?*Issue, Err) callconv(.c) Code,
        &.{ "repo", "id", "tip", "since", "cancel", "out", "err" },
        "Loads the exact tip, even after its ref moved or disappeared. tip must be nonzero " ++
            "and use the repository's object format. since is optional, as in load_since. " ++
            "Historical objects must still exist; this does not retain purged objects.",
    ),
    f(
        "issuez_issue_load_since",
        fn (?*Repo, Str, ?*const Oid, Can, ?*?*Issue, Err) callconv(.c) Code,
        &.{ "repo", "id", "since", "cancel", "out", "err" },
        "issuez_issue_load, with each timeline entry's is_new saying whether its commit " ++
            "is new since the tip since: what a host that projected the issue at since " ++
            "hasn't seen, merged-in commits included. NULL since: every entry is new. A " ++
            "since outside the issue's history (a purge rewrote it, or it isn't this " ++
            "issue's) makes none new and issuez_issue_info.rewritten true.",
    ),
    f("issuez_issue_free", fn (?*Issue) callconv(.c) void, &.{"issue"}, ""),
    .{ .type = State },
    .{ .type = Priority },
    .{ .prose = "An issue's single values, one record; lists and lookups have their own calls " ++
        "below. Filled once, when the handle is built: reading it costs nothing and is safe " ++
        "from any thread, like the rest of a loaded object. A newer library may add fields at " ++
        "the end, which doesn't break a program built against this header because the library " ++
        "owns the memory: read it through the pointer, never copy or allocate one." },
    .{ .type = IssueInfo },
    f(
        "issuez_issue_info_of",
        fn (?*const Issue) callconv(.c) ?*const IssueInfo,
        &.{"i"},
        "Borrowed from i. NULL for a NULL handle.",
    ),
    f("issuez_issue_label_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f("issuez_issue_label_at", fn (?*const Issue, usize) callconv(.c) Str, &.{ "i", "k" }, ""),
    f("issuez_issue_assignee_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_assignee_at",
        fn (?*const Issue, usize) callconv(.c) ?*const Person,
        &.{ "i", "k" },
        "",
    ),
    f("issuez_issue_blocker_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f("issuez_issue_blocker_at", fn (?*const Issue, usize) callconv(.c) Str, &.{ "i", "k" }, ""),
    f("issuez_issue_ref_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_ref_at",
        fn (?*const Issue, usize) callconv(.c) Str,
        &.{ "i", "k" },
        "Every branch and tag it is about, in order (X-Refs); info.ref is the one X-Ref names.",
    ),
    .{ .prose = "An issue's IDs on the forges .gitissuez mirrors it to (gh#40), from its " ++
        "Provider-ID trailers, in the order .gitissuez lists the mirrors. The mirrors are read " ++
        "when the repo is opened." },
    .{ .type = ForgeId },
    f("issuez_issue_forge_id_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_forge_id_at",
        fn (?*const Issue, usize) callconv(.c) ?*const ForgeId,
        &.{ "i", "k" },
        "Borrowed from i. NULL out of range.",
    ),
    f(
        "issuez_issue_extra_count",
        fn (?*const Issue) callconv(.c) usize,
        &.{"i"},
        "Fields this library doesn't interpret (X-Forgejo-* and others).",
    ),
    f(
        "issuez_issue_extra_at",
        fn (?*const Issue, usize, ?*Str, ?*Str) callconv(.c) void,
        &.{ "i", "k", "key", "value" },
        "",
    ),
    f(
        "issuez_issue_problems",
        fn (?*const Issue) callconv(.c) ?*const Problems,
        &.{"i"},
        "Invalid stored values (kept and ignored), unresolved events, and " ++
            "conflicts (two clones disagreed).",
    ),
    .{ .type = Reaction },
    f(
        "issuez_issue_reaction_count",
        fn (?*const Issue, ?*const Oid) callconv(.c) usize,
        &.{ "i", "comment" },
        "On the issue (comment NULL) or a comment.",
    ),
    f(
        "issuez_issue_reaction_at",
        fn (?*const Issue, ?*const Oid, usize) callconv(.c) ?*const Reaction,
        &.{ "i", "comment", "k" },
        "",
    ),
    f(
        "issuez_reaction_user_at",
        fn (?*const Reaction, usize) callconv(.c) ?*const Person,
        &.{ "r", "k" },
        "",
    ),
    .{ .prose = "Comments: text someone wrote, in order, deleted ones included. Field-only " ++
        "commits and merges are in the timeline." },
    .{ .type = Side },
    .{ .type = Anchor },
    .{ .type = Verdict },
    .{ .type = Comment },
    f("issuez_issue_comment_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_comment_at",
        fn (?*const Issue, usize) callconv(.c) ?*const Comment,
        &.{ "i", "k" },
        "",
    ),
    f(
        "issuez_comment_attachment_at",
        fn (?*const Comment, usize) callconv(.c) Str,
        &.{ "c", "k" },
        "The UUID of an attachment the comment's commit added; {NULL,0} past the end.",
    ),
    .{ .prose = "Attachments: images on the issue (format.md §7), present ones first, oldest " ++
        "first, then the removed ones. The bytes are LFS objects; this library's CLI keeps " ++
        "them in the repository, a host in its LFS store." },
    .{ .type = Attachment },
    f("issuez_issue_attachment_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_attachment_at",
        fn (?*const Issue, usize) callconv(.c) ?*const Attachment,
        &.{ "i", "k" },
        "",
    ),
    .{ .prose = "Timeline: every commit of the issue as a typed entry, oldest first. The " ++
        "changes use the verbs of writes: SET (old -> new), CLEAR, ADD, REMOVE." },
    .{ .type = Change },
    .{ .type = EntryKind },
    .{ .type = Entry },
    f("issuez_issue_timeline_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_timeline_at",
        fn (?*const Issue, usize) callconv(.c) ?*const Entry,
        &.{ "i", "k" },
        "",
    ),
    f(
        "issuez_entry_change_at",
        fn (?*const Entry, usize) callconv(.c) ?*const Change,
        &.{ "e", "k" },
        "",
    ),
    .{ .prose = "Every version of the description (comment NULL) or a comment, oldest first. " ++
        "After concurrent edits the current text is the one the merge rule resolves to, " ++
        "which needn't be the last version." },
    .{ .type = RevisionKind },
    .{ .type = Revision },
    f(
        "issuez_issue_history_count",
        fn (?*const Issue, ?*const Oid) callconv(.c) usize,
        &.{ "i", "comment" },
        "",
    ),
    f(
        "issuez_issue_history_at",
        fn (?*const Issue, ?*const Oid, usize) callconv(.c) ?*const Revision,
        &.{ "i", "comment", "k" },
        "",
    ),

    .{ .section = .{
        "Patches: reading",
        "A patch is an issue (issuez_issue_info.kind) that proposes commits to be merged into " ++
            "a branch. Queries leave patches out unless Q_PATCHES asks for them. These read " ++
            "one off its issue: NULL and no items on an issue that is none.",
    } },
    .{ .type = PatchStatus },
    .{ .type = PatchInfo },
    f("issuez_issue_patch", fn (?*const Issue) callconv(.c) ?*const PatchInfo, &.{"i"}, ""),
    .{ .prose = "The commits proposed, in the order they were recorded first. git keeps each, " ++
        "whatever happens to the branch: diff from base to commit." },
    .{ .type = PatchRevision },
    f("issuez_issue_revision_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_revision_at",
        fn (?*const Issue, usize) callconv(.c) ?*const PatchRevision,
        &.{ "i", "k" },
        "",
    ),
    .{ .prose = "Every review, oldest first. Their summaries are comments too." },
    .{ .type = Review },
    f("issuez_issue_review_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_review_at",
        fn (?*const Issue, usize) callconv(.c) ?*const Review,
        &.{ "i", "k" },
        "",
    ),
    f("issuez_issue_reviewer_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_reviewer_at",
        fn (?*const Issue, usize) callconv(.c) ?*const Person,
        &.{ "i", "k" },
        "Whose review is asked for, whether they gave one or not.",
    ),
    f("issuez_issue_closes_count", fn (?*const Issue) callconv(.c) usize, &.{"i"}, ""),
    f(
        "issuez_issue_closes_at",
        fn (?*const Issue, usize) callconv(.c) Str,
        &.{ "i", "k" },
        "The UUID of an issue that merging it closes.",
    ),

    .{ .section = .{
        "Patches: threads and diffs",
        "What a patch changes is the diff from its revision's base to its commit. Line numbers " ++
            "and paths are as issuez_review_comment takes them.",
    } },
    .{ .handles = &.{ Threads, Diff, RangeDiff } },
    f(
        "issuez_patch_threads",
        fn (?*Repo, Str, OpsPtr, usize, Can, ?*?*Threads, Err) callconv(.c) Code,
        &.{ "repo", "id", "ops", "n", "cancel", "out", "err" },
        "The comments of a patch as threads, and where the lines each is on are in the current " ++
            "revision, or with REVISION SET oid in another one or any commit. They follow " ++
            "their lines through changes and renames. Of an issue: its threads, on no file. " ++
            "ops: FIELD_REVISION, OPT_WORK_TREE, OPT_DRAFTS, OPT_PATH (may be NULL, 0).",
    ),
    f("issuez_threads_len", fn (?*const Threads) callconv(.c) usize, &.{"t"}, ""),
    .{ .type = Thread },
    f(
        "issuez_threads_at",
        fn (?*const Threads, usize) callconv(.c) ?*const Thread,
        &.{ "t", "i" },
        "",
    ),
    f(
        "issuez_thread_comment_at",
        fn (?*const Thread, usize) callconv(.c) ?*const Comment,
        &.{ "t", "k" },
        "The first starts the thread, the rest answer it, oldest first.",
    ),
    f("issuez_threads_free", fn (?*Threads) callconv(.c) void, &.{"t"}, ""),
    f(
        "issuez_diff_commits",
        fn (?*Repo, ?*const Oid, ?*const Oid, OpsPtr, usize, Can, ?*?*Diff, Err) callconv(.c) Code,
        &.{ "repo", "old_or_null", "new_commit", "ops", "n", "cancel", "out", "err" },
        "What two commits differ in, renames found; old NULL: everything is added. ops: " ++
            "OPT_PATH, OPT_CONTEXT, OPT_HUNKS (may be NULL, 0). NOT_FOUND: a commit isn't here.",
    ),
    f(
        "issuez_diff_too_long",
        fn (?*const Diff) callconv(.c) bool,
        &.{"d"},
        "The hunks are too many to hand out: there are none. Ask for single files.",
    ),
    f("issuez_diff_file_count", fn (?*const Diff) callconv(.c) usize, &.{"d"}, ""),
    .{ .type = FileStatus },
    .{ .type = DiffFile },
    f(
        "issuez_diff_file_at",
        fn (?*const Diff, usize) callconv(.c) ?*const DiffFile,
        &.{ "d", "i" },
        "By path, as git orders them.",
    ),
    .{ .type = DiffHunk },
    f(
        "issuez_diff_file_hunk_at",
        fn (?*const DiffFile, usize) callconv(.c) ?*const DiffHunk,
        &.{ "f", "k" },
        "",
    ),
    .{ .type = LineKind },
    .{ .type = DiffLine },
    f(
        "issuez_diff_hunk_line_at",
        fn (?*const DiffHunk, usize) callconv(.c) ?*const DiffLine,
        &.{ "h", "k" },
        "",
    ),
    f("issuez_diff_free", fn (?*Diff) callconv(.c) void, &.{"d"}, ""),
    f(
        "issuez_range_diff_commits",
        fn (
            ?*Repo,
            ?*const Oid,
            ?*const Oid,
            ?*const Oid,
            ?*const Oid,
            Can,
            ?*?*RangeDiff,
            Err,
        ) callconv(.c) Code,
        &.{ "repo", "old_base", "old_commit", "new_base", "new_commit", "cancel", "out", "err" },
        "How the commits of one revision became those of another (git range-diff), in the " ++
            "order of the new one.",
    ),
    f("issuez_range_diff_len", fn (?*const RangeDiff) callconv(.c) usize, &.{"d"}, ""),
    .{ .type = CommitChange },
    .{ .type = RangePair },
    f(
        "issuez_range_diff_at",
        fn (?*const RangeDiff, usize) callconv(.c) ?*const RangePair,
        &.{ "d", "i" },
        "",
    ),
    f(
        "issuez_range_pair_line_at",
        fn (?*const RangePair, usize) callconv(.c) Str,
        &.{ "p", "k" },
        "+, - or a space for what changed between the two patches, then the patch's own line.",
    ),
    f("issuez_range_diff_free", fn (?*RangeDiff) callconv(.c) void, &.{"d"}, ""),

    .{ .section = .{ "Issues: query", "" } },
    .{ .type = Sort },
    f(
        "issuez_query_run",
        fn (?*Repo, OpsPtr, usize, Can, ?*?*IssueList, Err) callconv(.c) Code,
        &.{ "repo", "ops", "n", "cancel", "out", "err" },
        "ops: ISSUEZ_OPT_Q_*. Defaults: not done, not deleted, newest first, 100 per " ++
            "page. Q_TEXT is a fixed-string match, not a search engine.",
    ),
    f("issuez_issue_list_len", fn (?*const IssueList) callconv(.c) usize, &.{"l"}, ""),
    f(
        "issuez_issue_list_at",
        fn (?*const IssueList, usize) callconv(.c) ?*const Issue,
        &.{ "l", "i" },
        "",
    ),
    f(
        "issuez_issue_list_next_cursor",
        fn (?*const IssueList) callconv(.c) Str,
        &.{"l"},
        "{NULL,0} on the last page.",
    ),
    f(
        "issuez_issue_list_skipped_count",
        fn (?*const IssueList) callconv(.c) usize,
        &.{"l"},
        "Issues matched that couldn't be read (damaged).",
    ),
    f(
        "issuez_issue_list_skipped_at",
        fn (?*const IssueList, usize) callconv(.c) Str,
        &.{ "l", "i" },
        "",
    ),
    f("issuez_issue_list_free", fn (?*IssueList) callconv(.c) void, &.{"l"}, ""),
    .{ .section = .{
        "Issues: write",
        "One op list, one commit: a user action (\"comment and close\", \"edit labels and " ++
            "assignees\", \"delete\") is one call. ISSUEZ_OPT_EXPECT and the other write " ++
            "options go in the same list.",
    } },
    f(
        "issuez_issue_create",
        fn (?*Repo, OpsPtr, usize, ?*const Actor, Can, ?*?*Write, Err) callconv(.c) Code,
        &.{ "repo", "ops", "n", "actor", "cancel", "out", "err" },
        "TITLE is required.",
    ),
    f(
        "issuez_issue_update",
        fn (?*Repo, Str, OpsPtr, usize, ?*const Actor, Can, ?*?*Write, Err) callconv(.c) Code,
        &.{ "repo", "id", "ops", "n", "actor", "cancel", "out", "err" },
        "Every write to an existing issue: fields, a comment, a comment's edit, " ++
            "delete or restore (issuez_edit_comment, issuez_delete_comment, " ++
            "issuez_restore_comment), a reaction (issuez_add_reaction, " ++
            "issuez_reaction_target). A list that changes nothing (empty, or every " ++
            "value as it is) is OK and writes nothing (issuez_write_wrote).",
    ),
    .{ .handles = &.{PreparedAttachment} },
    .{ .type = AttachmentSpec },
    f(
        "issuez_attachment_prepare",
        fn (?*Repo, Str, Str, Str, Can, ?*?*PreparedAttachment, Err) callconv(.c) Code,
        &.{ "repo", "id", "name", "data", "cancel", "out", "err" },
        "Validates and hashes bytes once, sanitizes the name and chooses an ID when empty. " ++
            "Store the bytes in the host's LFS store before writing " ++
            "ISSUEZ_OPT_PREPARED_ATTACHMENT. " ++
            "The write requires ATTACHMENT_STORE 0 and checks metadata and limits again.",
    ),
    f(
        "issuez_prepared_attachment_info",
        fn (?*const PreparedAttachment) callconv(.c) ?*const AttachmentSpec,
        &.{"p"},
        "Borrowed metadata for the host's storage, valid until p is freed.",
    ),
    f("issuez_prepared_attachment_free", fn (?*PreparedAttachment) callconv(.c) void, &.{"p"}, ""),
    .{ .prose = "The receipt of a write." },
    f("issuez_write_free", fn (?*Write) callconv(.c) void, &.{"w"}, ""),
    f("issuez_write_kind", fn (?*const Write) callconv(.c) Kind, &.{"w"}, ""),
    f("issuez_write_id", fn (?*const Write) callconv(.c) Str, &.{"w"}, ""),
    f(
        "issuez_write_wrote",
        fn (?*const Write) callconv(.c) bool,
        &.{"w"},
        "false: nothing to write (a no-op list, an idempotent reaction).",
    ),
    f("issuez_write_commit", fn (?*const Write) callconv(.c) Oid, &.{"w"}, ""),
    f("issuez_write_old_tip", fn (?*const Write) callconv(.c) Oid, &.{"w"}, "len 0 on create."),
    f("issuez_write_new_tip", fn (?*const Write) callconv(.c) Oid, &.{"w"}, "The next expect."),
    f(
        "issuez_write_retries",
        fn (?*const Write) callconv(.c) u32,
        &.{"w"},
        "Times the write started over after a concurrent change; usually 0.",
    ),
    f(
        "issuez_write_entry",
        fn (?*const Write) callconv(.c) ?*const Entry,
        &.{"w"},
        "The commit as a timeline entry, with its typed changes.",
    ),
    f(
        "issuez_write_load_issue",
        fn (?*const Write, Can, ?*?*Issue, Err) callconv(.c) Code,
        &.{ "w", "cancel", "out", "err" },
        "The issue as of the new tip, owned by the caller.",
    ),

    f(
        "issuez_write_load_milestone",
        fn (?*const Write, Can, ?*?*Milestone, Err) callconv(.c) Code,
        &.{ "w", "cancel", "out", "err" },
        "The milestone at the receipt's exact new tip, owned by the caller.",
    ),
    .{ .section = .{
        "Patches: review",
        "A patch is made and changed like any issue: issuez_issue_create with BASE proposes a " ++
            "branch, issuez_issue_update with REVISION records its new commits. A review is " ++
            "a verdict on one revision, with a summary and comments on its lines.",
    } },
    .{ .type = ReviewComment },
    .{ .raw =
    \\#ifdef __cplusplus
    \\#define ISSUEZ_REVIEW_COMMENT_INIT {}
    \\#else
    \\#define ISSUEZ_REVIEW_COMMENT_INIT { 0 }
    \\#endif
    },
    f(
        "issuez_patch_review",
        fn (
            ?*Repo,
            Str,
            Verdict,
            ?[*]const ReviewComment,
            usize,
            OpsPtr,
            usize,
            ?*const Actor,
            Can,
            ?*?*Write,
            Err,
        ) callconv(.c) Code,
        &.{
            "repo",   "id",  "verdict", "comments", "n_comments", "ops", "n_ops", "actor",
            "cancel", "out", "err",
        },
        "The comments and the verdict, all at once or not at all, each a commit. ops: " ++
            "FIELD_COMMENT (the summary), FIELD_REVISION (the one judged, default the " ++
            "current), OPT_EXPECT, OPT_DRAFTS. VERDICT_COMMENT without a summary writes only " ++
            "the comments: how to comment on lines at once. The receipt's commit is the " ++
            "last one, the review's when there is one; issuez_issue_load_since its old tip " ++
            "has the others. An approval by the patch's author doesn't count.",
    ),
    f(
        "issuez_patch_draft_add",
        fn (?*Repo, Str, ?*const ReviewComment, Can, ?*Oid, Err) callconv(.c) Code,
        &.{ "repo", "id", "comment", "cancel", "out", "err" },
        "Keeps a comment in this repository, for one person's clone: no sync sends it until " ++
            "a review with OPT_DRAFTS submits it. issuez_patch_threads shows it with " ++
            "OPT_DRAFTS. out: its ID. A host with many users keeps their drafts itself.",
    ),
    f(
        "issuez_patch_draft_edit",
        fn (?*Repo, Str, ?*const Oid, Str, Can, ?*Oid, Err) callconv(.c) Code,
        &.{ "repo", "id", "draft", "text", "cancel", "out", "err" },
        "Another text, in the same place. out: its ID now, another one.",
    ),
    f(
        "issuez_patch_draft_remove",
        fn (?*Repo, Str, ?*const Oid, Can, Err) callconv(.c) Code,
        &.{ "repo", "id", "draft_or_null", "cancel", "err" },
        "NULL: all of them.",
    ),

    .{ .section = .{
        "Patches: merging",
        "A merge needs no work tree, so a bare repository will do. With OPT_PATCH_REMOTE it is " ++
            "made on the base branch as the remote has it now, and goes there together with " ++
            "the closed patch or not at all; the branch here follows if it can. Without, the " ++
            "base branch here is merged into: a host's own hooks don't run, and it tells " ++
            "its clients. The issues the patch closes are closed after that.",
    } },
    .{ .handles = &.{Merge} },
    .{ .type = MergeStrategy },
    .{ .type = MergeOutcome },
    .{ .type = BranchMove },
    .{ .type = BranchDelete },
    .{ .type = MergeInfo },
    f(
        "issuez_patch_merge",
        fn (
            ?*Repo,
            Str,
            OpsPtr,
            usize,
            ?*const Actor,
            Can,
            ?*?*Merge,
            Err,
        ) callconv(.c) Code,
        &.{ "repo", "id", "ops", "n", "actor", "cancel", "out", "err" },
        "OK says that it was looked at: whether it is merged is issuez_merge_info.outcome. ops: " ++
            "FIELD_REVISION (the one shown to who merges: with another by now it is SUPERSEDED; " ++
            "default the current), OPT_MERGE_STRATEGY, OPT_MERGE_MESSAGE, " ++
            "OPT_REQUIRED_APPROVALS, OPT_FORCE, OPT_DELETE_HEAD, OPT_DRY_RUN (may be NULL, " ++
            "0). GUARD: this way to merge can't do it (FF_ONLY on a base that moved on), or " ++
            "nothing of it is left to merge. Anything else but OK: it may be merged, reload.",
    ),
    f(
        "issuez_patch_merge_preview",
        fn (?*Repo, Str, OpsPtr, usize, Can, ?*?*Merge, Err) callconv(.c) Code,
        &.{ "repo", "id", "ops", "n", "cancel", "out", "err" },
        "What a merge would meet as far as is known here, for a page that shows the patch: " ++
            "asks no remote and writes nothing. All obstacles and conflicts at once; ops: " ++
            "OPT_REQUIRED_APPROVALS, OPT_FORCE (may be NULL, 0), the others count for nothing.",
    ),
    f("issuez_merge_info_of", fn (?*const Merge) callconv(.c) ?*const MergeInfo, &.{"m"}, ""),
    f("issuez_merge_obstacle_count", fn (?*const Merge) callconv(.c) usize, &.{"m"}, ""),
    .{ .type = ObstacleKind },
    .{ .type = Obstacle },
    f(
        "issuez_merge_obstacle_at",
        fn (?*const Merge, usize) callconv(.c) ?*const Obstacle,
        &.{ "m", "i" },
        "What is in its way; none left out.",
    ),
    f("issuez_merge_conflict_count", fn (?*const Merge) callconv(.c) usize, &.{"m"}, ""),
    f(
        "issuez_merge_conflict_at",
        fn (?*const Merge, usize) callconv(.c) Str,
        &.{ "m", "i" },
        "A file both sides changed.",
    ),
    f("issuez_merge_closing_count", fn (?*const Merge) callconv(.c) usize, &.{"m"}, ""),
    .{ .type = ClosingResult },
    .{ .type = Closing },
    f(
        "issuez_merge_closing_at",
        fn (?*const Merge, usize) callconv(.c) ?*const Closing,
        &.{ "m", "i" },
        "What became of the issues it closes; when READY, what would.",
    ),
    f("issuez_merge_free", fn (?*Merge) callconv(.c) void, &.{"m"}, ""),

    .{ .section = .{ "Milestones", "" } },
    .{ .handles = &.{MilestoneList} },
    .{ .type = MilestoneStatus },
    f(
        "issuez_milestone_load",
        fn (?*Repo, Str, Can, ?*?*Milestone, Err) callconv(.c) Code,
        &.{ "repo", "id", "cancel", "out", "err" },
        "",
    ),
    f(
        "issuez_milestone_load_at",
        fn (?*Repo, Str, ?*const Oid, Can, ?*?*Milestone, Err) callconv(.c) Code,
        &.{ "repo", "id", "tip", "cancel", "out", "err" },
        "The milestone at an exact, nonzero tip, even after its ref moved or disappeared.",
    ),
    f(
        "issuez_milestone_list_all",
        fn (?*Repo, Can, ?*?*MilestoneList, Err) callconv(.c) Code,
        &.{ "repo", "cancel", "out", "err" },
        "",
    ),
    f("issuez_milestone_free", fn (?*Milestone) callconv(.c) void, &.{"m"}, ""),
    f("issuez_milestone_list_len", fn (?*const MilestoneList) callconv(.c) usize, &.{"l"}, ""),
    f(
        "issuez_milestone_list_at",
        fn (?*const MilestoneList, usize) callconv(.c) ?*const Milestone,
        &.{ "l", "i" },
        "",
    ),
    f("issuez_milestone_list_free", fn (?*MilestoneList) callconv(.c) void, &.{"l"}, ""),
    .{ .prose = "A milestone's single values, one record, like issuez_issue_info: filled once " ++
        "when the handle is built, and fields may be added at the end, so read it through the " ++
        "pointer and never copy or allocate one." },
    .{ .type = MilestoneInfo },
    f(
        "issuez_milestone_info_of",
        fn (?*const Milestone) callconv(.c) ?*const MilestoneInfo,
        &.{"m"},
        "Borrowed from m. NULL for a NULL handle.",
    ),
    f("issuez_milestone_blocker_count", fn (?*const Milestone) callconv(.c) usize, &.{"m"}, ""),
    f(
        "issuez_milestone_blocker_at",
        fn (?*const Milestone, usize) callconv(.c) Str,
        &.{ "m", "k" },
        "The UUID of a milestone to reach first (X-Blocked-By).",
    ),
    f(
        "issuez_milestone_problems",
        fn (?*const Milestone) callconv(.c) ?*const Problems,
        &.{"m"},
        "",
    ),
    f(
        "issuez_milestone_create",
        fn (?*Repo, OpsPtr, usize, ?*const Actor, Can, ?*?*Write, Err) callconv(.c) Code,
        &.{ "repo", "ops", "n", "actor", "cancel", "out", "err" },
        "Fields: NAME (required on create), DESCRIPTION, DUE_DATE, MILESTONE_STATUS " ++
            "(COMPLETED is a GUARD problem while issues are open or a blocker is), " ++
            "BLOCKED_BY (ADD; on update REMOVE too: full milestone UUIDs), plus ISSUEZ_OPT_EXPECT.",
    ),
    f(
        "issuez_milestone_update",
        fn (?*Repo, Str, OpsPtr, usize, ?*const Actor, Can, ?*?*Write, Err) callconv(.c) Code,
        &.{ "repo", "id", "ops", "n", "actor", "cancel", "out", "err" },
        "",
    ),

    .{ .section = .{
        "Repository config",
        "The repository's .gitissuez: its mirrors, [mirrors] settings, [issue] settings, " ++
            "people and views (docs/config.md). Read from the work tree, else HEAD. Every write " ++
            "edits the work tree's file in place, keeping its comments and order, checks what " ++
            "it is given as git issue does, and, when out is not NULL, gives the config as " ++
            "written. A bare clone has none to write: UNSUPPORTED. The repo's forge IDs keep " ++
            "the mirrors it was opened with.",
    } },
    .{ .handles = &.{RepoConfig} },
    .{ .type = ConfigSetting },
    .{ .type = IssueSetting },
    .{ .type = PersonField },
    f(
        "issuez_repo_config_load",
        fn (?*Repo, Can, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "cancel", "out", "err" },
        "An empty config without a .gitissuez.",
    ),
    f("issuez_repo_config_free", fn (?*RepoConfig) callconv(.c) void, &.{"c"}, ""),
    .{ .type = ConfigMirror },
    f("issuez_repo_config_mirror_count", fn (?*const RepoConfig) callconv(.c) usize, &.{"c"}, ""),
    f(
        "issuez_repo_config_mirror_at",
        fn (?*const RepoConfig, usize) callconv(.c) ?*const ConfigMirror,
        &.{ "c", "k" },
        "Borrowed from c, in the file's order. NULL out of range.",
    ),
    .{ .type = ConfigSettings },
    f(
        "issuez_repo_config_settings",
        fn (?*const RepoConfig) callconv(.c) ?*const ConfigSettings,
        &.{"c"},
        "[mirrors], defaults filled in. Borrowed from c.",
    ),
    f(
        "issuez_repo_config_issue_setting",
        fn (?*const RepoConfig, u32) callconv(.c) Str,
        &.{ "c", "setting" },
        "An [issue] key as written (issuez_issue_setting); {NULL,0} when unset.",
    ),
    .{ .type = ConfigPerson },
    f("issuez_repo_config_person_count", fn (?*const RepoConfig) callconv(.c) usize, &.{"c"}, ""),
    f(
        "issuez_repo_config_person_at",
        fn (?*const RepoConfig, usize) callconv(.c) ?*const ConfigPerson,
        &.{ "c", "k" },
        "Borrowed from c. NULL out of range.",
    ),
    .{ .type = ConfigLogin },
    f(
        "issuez_repo_config_login_at",
        fn (?*const RepoConfig, usize, usize) callconv(.c) ?*const ConfigLogin,
        &.{ "c", "person", "k" },
        "The person's k-th login (issuez_config_person.login_count). NULL out of range.",
    ),
    .{ .type = ViewKind },
    .{ .type = ViewScope },
    .{ .type = MilestoneScope },
    .{ .type = MilestoneSort },
    .{ .type = ConfigView },
    f("issuez_repo_config_view_count", fn (?*const RepoConfig) callconv(.c) usize, &.{"c"}, ""),
    f(
        "issuez_repo_config_view_at",
        fn (?*const RepoConfig, usize) callconv(.c) ?*const ConfigView,
        &.{ "c", "k" },
        "Borrowed from c, what the file leaves out as the view's default. A view of a " ++
            "kind this version doesn't know is a problem, not here. NULL out of range.",
    ),
    f(
        "issuez_view_issues",
        fn (?*Repo, ?*const ConfigView, usize, Str, Can, ?*?*IssueList, Err) callconv(.c) Code,
        &.{ "repo", "view", "limit", "after", "cancel", "out", "err" },
        "The issues of a list, board or timeline view, in its order: what the terminal UI " ++
            "shows for it. The view is one of issuez_repo_config_view_at or your own (its " ++
            "name and key don't matter; a scope or sort of 0 is the kind's default). Only the " ++
            "matches, flat: with tree, put them under their parents; on a board, in the " ++
            "columns of their workflow states. limit 0: all of them; after: {NULL,0}, or " ++
            "issuez_issue_list_next_cursor of the page before. Days are those of the repo's " ++
            "environment (TZ). INVALID_VALUE for a milestones view, a value outside the enums, " ++
            "or a filter term with a value there isn't (is:overdue).",
    ),
    f(
        "issuez_view_milestones",
        fn (?*Repo, ?*const ConfigView, Can, ?*?*MilestoneList, Err) callconv(.c) Code,
        &.{ "repo", "view", "cancel", "out", "err" },
        "The milestones of a milestones view, in its order. As issuez_view_issues.",
    ),
    .{ .type = ConfigProblem },
    f(
        "issuez_repo_config_problem_count",
        fn (?*const RepoConfig) callconv(.c) usize,
        &.{"c"},
        "",
    ),
    f(
        "issuez_repo_config_problem_at",
        fn (?*const RepoConfig, usize) callconv(.c) ?*const ConfigProblem,
        &.{ "c", "k" },
        "What the file has that was skipped. Borrowed from c. NULL out of range.",
    ),
    f(
        "issuez_repo_config_add_mirror",
        fn (?*Repo, Str, Str, Str, bool, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "name", "url", "alias", "make_default", "out", "err" },
        "url: any form git issue mirror add takes (a web or git URL, " ++
            "github:owner/repo,). name {NULL,0}: one from its host; alias {NULL,0}: " ++
            "none. INVALID_VALUE for a bad name, alias or URL, an instance no forge " ++
            "is known for, or a repository that is a mirror already. A second " ++
            "mirror makes the first the default unless make_default.",
    ),
    f(
        "issuez_repo_config_remove_mirror",
        fn (?*Repo, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "name", "out", "err" },
        "NOT_FOUND without it. Settings naming it go too.",
    ),
    f(
        "issuez_repo_config_set_mirror_alias",
        fn (?*Repo, Str, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "name", "alias", "out", "err" },
        "alias {NULL,0} removes it; settings naming the mirror by its old alias follow.",
    ),
    f(
        "issuez_repo_config_set_mirror_url",
        fn (?*Repo, Str, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "name", "url", "out", "err" },
        "The repository url names, in any form add_mirror takes; the mirror " ++
            "keeps its name. Clones that trusted the old URL must trust it again.",
    ),
    f(
        "issuez_repo_config_set_setting",
        fn (?*Repo, u32, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "setting", "value", "out", "err" },
        "setting: issuez_config_setting. value {NULL,0} or the default unsets it.",
    ),
    f(
        "issuez_repo_config_set_issue_setting",
        fn (?*Repo, u32, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "setting", "value", "out", "err" },
        "setting: issuez_issue_setting, as git config issue.* takes it. value " ++
            "{NULL,0} or the default unsets it.",
    ),
    f(
        "issuez_repo_config_add_person",
        fn (?*Repo, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "name", "out", "err" },
        "A person with this name, keyed from its first word: the config's last person.",
    ),
    f(
        "issuez_repo_config_set_person_field",
        fn (?*Repo, Str, u32, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "key", "field", "value", "out", "err" },
        "field: issuez_person_field. value {NULL,0} unsets it.",
    ),
    f(
        "issuez_repo_config_set_person_logins",
        fn (?*Repo, Str, Str, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "key", "mirror", "logins", "out", "err" },
        "In place of the logins there: words, any separator; the first is the " ++
            "one written to. {NULL,0} removes them.",
    ),
    f(
        "issuez_repo_config_remove_person",
        fn (?*Repo, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "key", "out", "err" },
        "",
    ),
    f(
        "issuez_repo_config_set_view",
        fn (?*Repo, ?*const ConfigView, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "view", "out", "err" },
        "In place of the view of that name: only what differs from the view's " ++
            "defaults is written. A scope or sort of 0 is the kind's default. " ++
            "INVALID_VALUE for a value outside the enums, a milestones scope or sort on " ++
            "another view or the other way round, a filter term with a value there isn't, a " ++
            "key other than 5 to 9 or 0, or a bad name.",
    ),
    f(
        "issuez_repo_config_remove_view",
        fn (?*Repo, Str, ?*?*RepoConfig, Err) callconv(.c) Code,
        &.{ "repo", "name", "out", "err" },
        "",
    ),

    .{ .section = .{
        "Filter completion",
        "What may come in place of the filter term at the cursor, as the terminal UI's " ++
            "filter offers it: keys, and the values the issues and milestones have, ranked by " ++
            "a fuzzy match of what is typed. A value with a blank goes in double quotes " ++
            "(milestone:\"v1.0 Launch\"), as the filter reads it.",
    } },
    .{ .type = CompletionKind },
    .{ .type = CompletionItem },
    .{ .handles = &.{Completion} },
    f(
        "issuez_complete_filter",
        fn (?*Repo, Str, usize, usize, Can, ?*?*Completion, Err) callconv(.c) Code,
        &.{ "repo", "text", "cursor", "limit", "cancel", "out", "err" },
        "For an issue filter (a list, board or timeline view's): the term at cursor, a byte " ++
            "offset into text (past the end: the end), with its leading -. limit 0: up to " ++
            "ISSUEZ_FUZZY_MAX_CANDIDATES. is:unpushed and is:quarantined count no issues " ++
            "here.",
    ),
    f(
        "issuez_complete_milestone_filter",
        fn (?*Repo, Str, usize, usize, Can, ?*?*Completion, Err) callconv(.c) Code,
        &.{ "repo", "text", "cursor", "limit", "cancel", "out", "err" },
        "For a milestones view's filter (is:, has:, no:, due:, names). As " ++
            "issuez_complete_filter.",
    ),
    f(
        "issuez_completion_start",
        fn (?*const Completion) callconv(.c) usize,
        &.{"c"},
        "The term's first byte in the text: what an item's text replaces, up to " ++
            "issuez_completion_end. Equal to it for an empty term.",
    ),
    f("issuez_completion_end", fn (?*const Completion) callconv(.c) usize, &.{"c"}, ""),
    f("issuez_completion_len", fn (?*const Completion) callconv(.c) usize, &.{"c"}, ""),
    f(
        "issuez_completion_at",
        fn (?*const Completion, usize) callconv(.c) ?*const CompletionItem,
        &.{ "c", "i" },
        "Best first. NULL out of range.",
    ),
    f(
        "issuez_completion_position_at",
        fn (?*const Completion, usize, usize) callconv(.c) u32,
        &.{ "c", "i", "k" },
        "Item i's k-th typed character: a byte offset into its display. UINT32_MAX out of " ++
            "range.",
    ),
    f("issuez_completion_free", fn (?*Completion) callconv(.c) void, &.{"c"}, ""),
    .{ .raw =
    \\/* issuez_fuzzy_match: longer queries and candidates match nothing; the
    \\   completions look at this many candidates at most. */
    \\#define ISSUEZ_FUZZY_MAX_QUERY 32
    \\#define ISSUEZ_FUZZY_MAX_CANDIDATE 256
    \\#define ISSUEZ_FUZZY_MAX_CANDIDATES 1024
    },
    f(
        "issuez_fuzzy_match",
        fn (Str, Str, ?*i32, ?[*]u32, ?*usize) callconv(.c) bool,
        &.{ "query", "candidate", "score", "positions", "position_count" },
        "Whether query's characters are in candidate in order, ASCII letters in any case, " ++
            "other bytes as they are; the best match's score (higher is better: at the start, " ++
            "at word starts, in runs) and the byte offsets in candidate of the query's " ++
            "characters. positions: NULL or room for ISSUEZ_FUZZY_MAX_QUERY. An empty query " ++
            "matches, with score 0.",
    ),

    .{ .section = .{
        "Fsck",
        "Checking the issue data, as git issue fsck does: upstream fsck's checks on every " ++
            "issue and milestone, attachment trailers and bytes, derived attachment refs, " ++
            "quarantined remote versions, and hierarchy and blocker problems. Nothing is " ++
            "written. With ISSUEZ_OPT_ATTACHMENT_STORE 0 the bytes are the caller's to check.",
    } },
    .{ .type = FsckKind },
    .{ .type = FsckFinding },
    .{ .handles = &.{FsckReport} },
    f(
        "issuez_fsck",
        fn (?*Repo, Can, ?*?*FsckReport, Err) callconv(.c) Code,
        &.{ "repo", "cancel", "out", "err" },
        "",
    ),
    f("issuez_fsck_report_issue_count", fn (?*const FsckReport) callconv(.c) usize, &.{"r"}, ""),
    f(
        "issuez_fsck_report_milestone_count",
        fn (?*const FsckReport) callconv(.c) usize,
        &.{"r"},
        "",
    ),
    f("issuez_fsck_report_error_count", fn (?*const FsckReport) callconv(.c) usize, &.{"r"}, ""),
    f("issuez_fsck_report_len", fn (?*const FsckReport) callconv(.c) usize, &.{"r"}, ""),
    f(
        "issuez_fsck_report_at",
        fn (?*const FsckReport, usize) callconv(.c) ?*const FsckFinding,
        &.{ "r", "i" },
        "In the order the checks ran.",
    ),
    f("issuez_fsck_report_free", fn (?*FsckReport) callconv(.c) void, &.{"r"}, ""),

    .{ .section = .{
        "Push check",
        "For a server's pre-receive hook: may these ref updates be accepted? A " ++
            "judgement on the format only; the host adds its own policy (permissions, " ++
            "locks) using the verdicts.",
    } },
    .{ .handles = &.{PushVerdicts} },
    .{ .type = AuthorPolicy },
    .{ .type = RefUpdate },
    .{ .type = PushAction },
    .{ .type = PushVerdict },
    f(
        "issuez_push_check",
        fn (
            ?*Repo,
            ?[*]const RefUpdate,
            usize,
            OpsPtr,
            usize,
            Can,
            ?*?*PushVerdicts,
            Err,
        ) callconv(.c) Code,
        &.{ "repo", "updates", "n_updates", "opts", "n_opts", "cancel", "out", "err" },
        "opts: ISSUEZ_OPT_PUSHER .. ISSUEZ_OPT_ALLOW_PURGE. Reads the objects " ++
            "from the quarantine and writes nothing (format.md §11). OK when every " ++
            "verdict accepts, REJECTED otherwise (the verdicts are still set).",
    ),
    f("issuez_push_verdicts_len", fn (?*const PushVerdicts) callconv(.c) usize, &.{"v"}, ""),
    f(
        "issuez_push_verdicts_at",
        fn (?*const PushVerdicts, usize) callconv(.c) ?*const PushVerdict,
        &.{ "v", "i" },
        "",
    ),
    f(
        "issuez_push_verdict_entry_at",
        fn (?*const PushVerdict, usize) callconv(.c) ?*const Entry,
        &.{ "v", "k" },
        "The new commits of an issue as timeline entries, k < entry_count.",
    ),
    f(
        "issuez_push_verdict_attachment_at",
        fn (?*const PushVerdict, usize) callconv(.c) ?*const Attachment,
        &.{ "v", "k" },
        "An attachment the new commits add, k < attachment_count: its sha256 and size are " ++
            "the LFS object the host's store must have before it accepts the push.",
    ),
    f("issuez_push_verdicts_free", fn (?*PushVerdicts) callconv(.c) void, &.{"v"}, ""),

    .{ .section = .{
        "Purge",
        "Hard delete for moderation and legal requests. Rewrites or removes history, " ++
            "unlike everything else here, and leaves a tombstone " ++
            "(refs/issuez-purged/<uuid>) so syncs and pushes can't bring it back. Clones " ++
            "that already have the data keep it: the result says what was published.",
    } },
    .{ .handles = &.{PurgeResult} },
    f(
        "issuez_purge_issue",
        fn (?*Repo, Str, ?*const Actor, Str, Can, ?*?*PurgeResult, Err) callconv(.c) Code,
        &.{ "repo", "id", "actor", "reason", "cancel", "out", "err" },
        "",
    ),
    f(
        "issuez_purge_comment",
        fn (
            ?*Repo,
            Str,
            ?*const Oid,
            ?*const Actor,
            Str,
            Can,
            ?*?*PurgeResult,
            Err,
        ) callconv(.c) Code,
        &.{ "repo", "id", "comment", "actor", "reason", "cancel", "out", "err" },
        "Removes one comment's text and attachments; every later commit is " ++
            "rewritten, so tips change.",
    ),
    f("issuez_purge_result_free", fn (?*PurgeResult) callconv(.c) void, &.{"r"}, ""),
    f(
        "issuez_purge_result_new_tip",
        fn (?*const PurgeResult) callconv(.c) Oid,
        &.{"r"},
        "len 0: the issue is gone.",
    ),
    f(
        "issuez_purge_result_exposed_remote_count",
        fn (?*const PurgeResult) callconv(.c) usize,
        &.{"r"},
        "Remotes whose tracking refs show they had the purged commits, one synced by URL " ++
            "or path as the url-<hash> its refs are kept under. The next git issue sync " ++
            "with each replaces their copy (leased on what it fetched).",
    ),
    f(
        "issuez_purge_result_exposed_remote_at",
        fn (?*const PurgeResult, usize) callconv(.c) Str,
        &.{ "r", "i" },
        "",
    ),
    f(
        "issuez_purge_result_attachment_count",
        fn (?*const PurgeResult) callconv(.c) usize,
        &.{"r"},
        "The attachments the purge took out of history: a host drops its copies of " ++
            "their bytes.",
    ),
    f(
        "issuez_purge_result_attachment_at",
        fn (?*const PurgeResult, usize) callconv(.c) Str,
        &.{ "r", "i" },
        "A UUID.",
    ),

    .{ .section = .{
        "Op helpers",
        "issuez_<verb>_<field>, issuez_q_<query option>, issuez_opt_<open option>, " ++
            "issuez_expect: one static inline function per op, typed and named for its " ++
            "value. Conveniences for C; bindings build issuez_op themselves.",
    } },
    .{ .helpers = &helpers },
};

pub const helpers = [_]Helper{
    h(.set, "title", .str, .{}),
    h(.set, "description", .str, .{}),
    h(.set, "comment", .str, .{}),
    h(.set, "state", .str, .{}),
    h(.set, "fixed_by", .str, .{}),
    h(.set, "release", .str, .{}),
    h(.set, "reason", .str, .{}),
    h(.set, "workflow_state", .str, .{}),
    h(.clear, "workflow_state", .none, .{}),
    h(.add, "labels", .str, .{}),
    h(.remove, "labels", .str, .{}),
    h(.clear, "labels", .none, .{}),
    h(.add, "assignees", .person, .{}),
    h(.remove, "assignees", .person, .{}),
    h(.clear, "assignees", .none, .{}),
    h(.set, "priority", .num, .{ .num_type = "issuez_priority", .param = "priority" }),
    h(.clear, "priority", .none, .{}),
    h(.set, "milestone", .str, .{}),
    h(.inherit, "milestone", .none, .{}),
    h(.clear, "milestone", .none, .{}),
    h(.set, "parent", .str, .{}),
    h(.clear, "parent", .none, .{}),
    h(.add, "blocked_by", .str, .{ .name = "issuez_add_blocker" }),
    h(.remove, "blocked_by", .str, .{ .name = "issuez_remove_blocker" }),
    h(.set, "start_date", .date, .{}),
    h(.clear, "start_date", .none, .{}),
    h(.set, "due_date", .date, .{}),
    h(.clear, "due_date", .none, .{}),
    h(.set, "estimate", .num, .{}),
    h(.clear, "estimate", .none, .{}),
    h(.set, "deleted", .num, .{ .num_type = "bool", .param = "deleted" }),
    h(.set, "number", .num, .{}),
    h(.set, "name", .str, .{}),
    h(.set, "milestone_status", .num, .{
        .num_type = "issuez_milestone_status",
        .param = "status",
    }),
    h(.set, "extra", .name_str, .{}),
    h(.set, "expect", .oid, .{ .name = "issuez_expect" }),
    h(.set, "subject", .str, .{ .name = "issuez_set_subject" }),
    h(.add, "q_label", .str, .{}),
    h(.add, "q_not_label", .str, .{}),
    h(.add, "q_assignee", .str, .{}),
    h(.add, "q_state", .str, .{}),
    h(.set, "q_done", .num, .{ .param = "done" }),
    h(.set, "q_limit", .num, .{}),
    h(.set, "q_after", .str, .{}),
    h(.set, "q_patches", .num, .{ .param = "patches" }),
    h(.add, "q_review_requested", .str, .{}),
    h(.set, "git_path", .str, .{}),
    h(.set, "committer", .committer, .{}),
    h(.set, "pool_size", .num, .{}),
    h(.set, "pusher", .person, .{}),
    h(.add, "pusher_email", .str, .{}),
    h(.set, "author_policy", .num, .{ .num_type = "issuez_author_policy", .param = "policy" }),
    h(.set, "allow_numbers", .num, .{ .num_type = "bool", .param = "allow" }),
    h(.set, "allow_purge", .num, .{ .num_type = "bool", .param = "allow" }),
    h(.add, "pusher_user_id", .str, .{}),
    h(.set, "host_repository", .str, .{}),
    h(.set, "object_dir", .str, .{}),
    h(.set, "alternate_object_dirs", .str, .{}),
    h(.set, "ref", .str, .{}),
    h(.clear, "ref", .none, .{}),
    h(.add, "ref", .str, .{}),
    h(.remove, "ref", .str, .{}),
    h(.set, "rank", .str, .{}),
    h(.clear, "rank", .none, .{}),
    h(.set, "rank_before", .str, .{ .name = "issuez_rank_before" }),
    h(.set, "rank_after", .str, .{ .name = "issuez_rank_after" }),
    h(.set, "locked", .num_str, .{ .num_type = "bool", .param = "locked", .param2 = "reason" }),
    h(.add, "attachments", .attachment, .{}),
    h(.remove, "attachments", .str, .{}),
    h(.set, "original_author", .str, .{ .name = "issuez_set_original_author" }),
    h(.set, "original_id", .str, .{ .name = "issuez_set_original_id" }),
    h(.set, "provider_id", .str, .{ .name = "issuez_set_provider_id" }),
    h(.set, "edit_comment", .oid, .{ .name = "issuez_edit_comment" }),
    h(.set, "expect_edits", .num, .{ .name = "issuez_expect_edits" }),
    h(.set, "delete_comment", .oid, .{ .name = "issuez_delete_comment" }),
    h(.set, "restore_comment", .oid, .{ .name = "issuez_restore_comment" }),
    h(.add, "reactions", .str, .{}),
    h(.remove, "reactions", .str, .{}),
    h(.set, "reaction_target", .oid, .{ .name = "issuez_reaction_target" }),
    h(.set, "base", .str, .{}),
    h(.set, "head", .str, .{}),
    h(.clear, "head", .none, .{}),
    h(.set, "draft", .num, .{ .num_type = "bool", .param = "draft" }),
    h(.set, "revision", .oid, .{}),
    h(.add, "reviewers", .person, .{}),
    h(.remove, "reviewers", .person, .{}),
    h(.add, "closes", .str, .{ .name = "issuez_add_closes" }),
    h(.remove, "closes", .str, .{ .name = "issuez_remove_closes" }),
    h(.set, "reply_to", .oid, .{ .name = "issuez_reply_to" }),
    h(.set, "resolve_thread", .oid, .{ .name = "issuez_resolve_thread" }),
    h(.set, "unresolve_thread", .oid, .{ .name = "issuez_unresolve_thread" }),
    h(.set, "patch_remote", .str, .{}),
    h(.set, "drafts", .num, .{ .num_type = "bool", .param = "drafts" }),
    h(.add, "path", .str, .{}),
    h(.set, "work_tree", .num, .{ .num_type = "bool", .param = "work_tree" }),
    h(.set, "context", .num, .{ .param = "lines" }),
    h(.set, "hunks", .num, .{ .num_type = "bool", .param = "hunks" }),
    h(.set, "merge_strategy", .num, .{
        .num_type = "issuez_merge_strategy",
        .param = "strategy",
    }),
    h(.set, "merge_message", .str, .{}),
    h(.set, "required_approvals", .num, .{ .param = "approvals" }),
    h(.set, "force", .num, .{ .num_type = "bool", .param = "force" }),
    h(.set, "delete_head", .num, .{ .num_type = "bool", .param = "delete_head" }),
    h(.set, "dry_run", .num, .{ .num_type = "bool", .param = "dry_run" }),
    h(.set, "q_deleted", .num, .{ .param = "deleted" }),
    h(.add, "q_workflow_state", .str, .{}),
    h(.set, "q_no_labels", .none, .{}),
    h(.add, "q_author", .str, .{}),
    h(.add, "q_priority", .num, .{ .num_type = "issuez_priority", .param = "priority" }),
    h(.add, "q_milestone", .str, .{}),
    h(.set, "q_parent", .str, .{}),
    h(.set, "q_blocked", .num, .{ .num_type = "bool", .param = "blocked" }),
    h(.set, "q_updated", .num_num2, .{ .param = "after", .param2 = "before" }),
    h(.set, "q_text", .str_num, .{ .param = "text", .num2_type = "bool", .param2 = "ignore_case" }),
    h(.set, "q_order", .num_num2, .{
        .num_type = "issuez_sort",
        .param = "sort",
        .num2_type = "bool",
        .param2 = "ascending",
    }),
    h(.set, "env", .name_str, .{}),
    h(.add, "done_state", .str, .{}),
    h(.add, "opt:workflow_state", .str, .{}),
    h(.add, "exclusive_scope", .str, .{}),
    h(.add, "extra_prefix", .str, .{}),
    h(.set, "timeout_local_ms", .num, .{}),
    h(.set, "limit", .name_num, .{ .param = "value" }),
    h(.set, "cache_issues", .num, .{}),
    h(.set, "attachment_store", .num, .{ .num_type = "bool", .param = "store" }),
};
