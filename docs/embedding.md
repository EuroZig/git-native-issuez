# Embedding in a host

Zig callers use allocators, typed specs, optional values, tagged edits and
error unions. C callers use value helpers and owned handles. Go callers
receive ordinary values, use contexts and `errors.Is`/`errors.As`, and
close repository handles. No C-owned memory escapes into a Go result.

## Zig

Open settings once with `issuez.open` and use its `repo`, `milestones()`,
`attachments()`, and other parts. An omitted edit field leaves it alone;
`.clear` clears it, and `.set` provides its typed value:

```zig
const h = try issuez.open(GitProcess, arena, &git);
const receipt = try h.repo.update(arena, id, .{ .edit = .{
    .description = body,
    .expect_edits = form_version,
    .due_date = .{ .set = .{ .year = 2026, .month = 12, .day = 1 } },
    .priority = .clear,
} }, .{});
```

`expect_edits` compares the description's edit count, or the targeted
comment's count for a comment edit. The check runs on every CAS retry;
unrelated comments or labels can land without failing the text edit.
`.expect` compares the whole issue tip instead. Incompatible operations
are errors, including fields alongside a reaction or deletion.

For an exact read, pass an `IssueRef` containing the captured tip to
`Repo.load` or `Catalog.load`. The ref need not still point at that tip.
The caller's allocator owns the result.

Staging is a GitProcess convenience; generic backends retain
`Repo.adoptFrom`. A staging repository shares the target's objects and
has private refs:

```zig
var stage = try git.beginImport(arena);
defer stage.deinit();
var replay = try issuez.Repo(GitProcess).fromSettings(&stage.git, h.repo.settings);
replay.limits = h.repo.limits;
_ = try replay.create(arena, .{ .title = "Imported issue" });
_ = try stage.commit(arena, &git);
```

Do not write while committing or deinitializing staging. Aborting removes
its private refs; unreachable objects are left to Git's normal garbage
collection. `Attachments.prepare` returns a typed spec that a host can
include in a write after storing the image bytes itself.

## C

All fallible functions return a status; optional `issuez_error **` receives
owned details. Free each successful output with its matching `_free`
function. Strings and nested records borrowed from an output remain valid
until that output is freed. No caller-allocated ABI record changed for
these APIs.

An issue's or milestone's single values are one record, filled when the
handle is built; lists and lookups keep their own calls:

```c
const issuez_issue_info *info = issuez_issue_info_of(issue);
printf("%.*s: %.*s\n", (int)info->state_name.len, info->state_name.ptr,
       (int)info->title.len, info->title.ptr);
for (size_t k = 0; k < issuez_issue_label_count(issue); k++) { /* ... */ }
```

Fields may be added at the end of the record in later versions, which is
safe because the library owns the memory: read through the pointer and
never copy or allocate one. An absent string is `{NULL, 0}`, an absent date
zero; the others say so (`has_number`, `has_estimate_minutes`, `closed_by`
NULL, `has_status_changed`).

For an external image store, open with `issuez_opt_attachment_store(0)`,
then prepare an image:

```c
issuez_prepared_attachment *prepared = NULL;
int rc = issuez_attachment_prepare(repo, ISSUEZ_STR(""), name, bytes,
                                  cancel, &prepared, &err);
/* Check rc. Store bytes using issuez_prepared_attachment_info(prepared):
   id, sanitized name, media_type, size and sha256. */
/* The op's str is "<id> <media_type> <size> sha256:<sha256> <name>", from the
   same info. */
issuez_op attachment = ISSUEZ_OP_INIT;
attachment.verb = ISSUEZ_OP_ADD;
attachment.target = ISSUEZ_OPT_PREPARED_ATTACHMENT;
attachment.str = encoded;
issuez_op ops[] = {
    issuez_set_title(ISSUEZ_STR("An image")),
    attachment,
};
issuez_write *w = NULL;
rc = issuez_issue_create(repo, ops, 2, &actor, cancel, &w, &err);
issuez_prepared_attachment_free(prepared);
/* Check rc; free w when done. */
```

The writer checks metadata, attachment counts and limits, but
trusts the host to have stored the validated bytes. Prepared metadata is
rejected when repository-local byte storage is enabled.

`issuez_repo_begin_import` returns an owned staging repo inheriting the
target's open options and effective settings. Use ordinary issue and
milestone writes on it, then `issuez_repo_commit_import` to publish all
shared refs in one transaction. Those writes keep the catalog's rules: a
second milestone with a name an open or completed one has is refused
(`ISSUEZ_PROBLEM_MILESTONE_NAME_TAKEN`), also when the source has two.
Close staging after success or failure;
it retains the target until closed. A conflicting target ref publishes
nothing. Do not write concurrently with commit or close. Staging has none
of the target's branches, and a patch needs the one it goes into: create
patches in the target itself.

`issuez_issue_load_at` and `issuez_milestone_load_at` read captured tips.
`issuez_write_load_issue` and `issuez_write_load_milestone` use the
receipt's exact tip. Reads can fail if objects have since been purged and
collected; they do not retain historical objects. Reload failure does not
undo the earlier write.

## Go

Use `Edit` builders for partial updates. Scalar state and dates remain
Go values; absence and clearing are explicit through omitted methods and
`Clear...` methods. A write's returned receipt says whether it changed
anything. `Reload()` also returns the exact written state:

```go
w, err := repo.Update(ctx, id,
    new(issuez.Edit).SetDescription(body).ExpectEdits(formVersion),
    actor, issuez.Reload())
if err != nil {
    var detail *issuez.Error
    if errors.As(err, &detail) && detail.Write != nil {
        // The mutation committed; only its reload failed. Do not retry it.
    }
    return err
}
// w.Issue.Tip == w.NewTip
```

A mutation cancelled before commit did not happen. Cancellation of a
subsequent reload returns a non-nil receipt alongside the error and in
`Error.Write`, with `errors.Is(err, context.Canceled)` or
`context.DeadlineExceeded` preserved.

`LoadAt(ctx, id, tip, LoadHistory(), Since(previousTip))` reads changes up
to a captured tip. `LoadMilestoneAt` provides the same exact-state read
for milestones. `Snapshot.Tips` is an ordinary Go map; binary marshaling
encodes its current contents and returns independent bytes. Synchronize
map mutations when sharing snapshots between goroutines.

For an external image store, `PrepareAttachment` returns an ordinary
`AttachmentSpec` with the chosen ID, sanitized name and LFS metadata.
Store the bytes first, then call `Edit.AddPreparedAttachment(spec)` on a
repo opened with `WithAttachmentStore(false)`.

An import uses the ordinary Go close/commit pattern:

```go
stage, err := repo.BeginImport(ctx)
if err != nil {
    return err
}
defer stage.Close()
if _, err := stage.Create(ctx, new(issuez.Edit).SetTitle("Imported"), actor); err != nil {
    return err
}
_, err = stage.Commit(ctx)
return err
```

A successful commit closes staging. A failed commit leaves it open for
retry or `Close`. The target may be closed while staging is alive. Do not
write to staging concurrently with commit or close.

## Patches

A [patch](format.md#12-patches) is an issue that proposes commits, so a
host lists, comments on, closes and syncs it like any other. Queries leave
patches out unless asked (`issuez_q_patches`, `Query.Patches`); `kind` and
`issuez_issue_patch`, `Issue.Kind` and `Issue.Patch`, tell which is one.

A branch is proposed by creating an issue with a base, and its new commits
recorded by an update:

```go
w, err := repo.Create(ctx, new(issuez.Edit).
    SetTitle("Parse faster").SetBase("main").SetHead("parser"), actor)
// After a push to parser: the zero OID is what the branch is at now.
_, err = repo.Update(ctx, w.ID, new(issuez.Edit).SetRevision(issuez.OID{}), actor)
```

The page that shows it has three parts. The change is the diff from a
revision's base to its commit, `issuez_diff_commits`; comments are found
where their lines are now with `issuez_patch_threads`; and
`issuez_patch_merge_preview` says what a merge would meet. None of them
moves a ref, asks a remote or needs a work tree.

```go
issue, err := repo.Load(ctx, id)
now := issue.Patch.Latest() // nil: nothing is proposed
diff, err := repo.DiffCommits(ctx, now.Base, now.Commit, issuez.DiffOptions{})
threads, err := repo.PatchThreads(ctx, id, issuez.ThreadsQuery{})
ready, err := repo.PreviewMerge(ctx, id, issuez.MergeOptions{})
```

A review writes its comments and its verdict at once or not at all. Pass
the revision that was on the page, so that a verdict never lands on
commits its reviewer hasn't seen:

```go
_, err = repo.Review(ctx, id, issuez.NewReview{
    Verdict: issuez.VerdictRequestChanges, Summary: "Nearly.", Revision: now.Commit,
    Comments: []issuez.ReviewComment{{Path: "src/parse.zig", FirstLine: 12, LastLine: 14,
        Text: "This runs for every line."}},
}, actor)
```

Comments not sent yet are a host's own to keep, a user's each.
`issuez_patch_draft_add` is for a clone, which has one user.

`issuez_patch_merge` merges into the base branch of the repository it is
opened on, which may be bare. What stops it is no error but the outcome,
with the obstacles or the files that conflict:

```go
m, err := repo.MergePatch(ctx, id, issuez.MergeOptions{Revision: now.Commit}, actor)
switch {
case err != nil: // It may be merged all the same: load it to see.
case m.Outcome == issuez.MergeMerged: // m.Commit brought it into m.Base.
case m.Outcome == issuez.MergeSuperseded: // Show m.Revision first.
}
```

- **Who may merge is the host's to say.** The library checks the patch
  (approvals, change requests, blockers), not the person, and no hook runs:
  a host that protects branches checks that before, and tells webhooks, CI
  and its database after.
- In a clone, open with `issuez_opt_patch_remote`
  (`WithPatchRemote("origin")`): the merge is then made on what the remote
  has now and pushed there together with the closed patch.

## Views

The views a repository shares in `.gitissuez`
([config.md](config.md#view-name)), and the terminal UI's filter text, run
in every language, with the terminal UI's own code. In Zig, over a
projection of the issues:

```zig
const cfg = (try issuez.repo_config.load(GitProcess, arena, &git)) orelse return;
const issues = try h.repo.loadAll(arena);
const proj = try h.milestones().project(arena, issues, .{});
for (cfg.views) |v| switch (v.shows) {
    .list, .board, .timeline => |x| {
        const rows = try issuez.filter.rows(arena, .{ .proj = &proj }, x.query());
        for (rows) |r| std.debug.print("{s}: {s}\n", .{ v.name, issues[r.issue].title });
    },
    .milestones => |x| std.debug.print("{s} by {t}\n", .{ v.name, x.sort }),
};
```

`filter.board` gives the same issues in the board's columns, and
`milestone_filter.rows` a milestones view's. With `Sync.heldBack`'s maps in
the `Source`, `is:unpushed` and `is:quarantined` know the remote. Patches
are left out unless a term asks for them (`is:patch`, `is:draft`,
`is:merged`, `review:ada`), or `patches` in the `Source` does. The query
takes days as UTC's unless its `utc_offset_s` says otherwise.

A filter term with a value there isn't (`is:overdue` for issues, `p:hgih`)
matches nothing: `filter.problem` and `milestone_filter.problem` say which,
and C and Go refuse to run or write such a view, with the reason in the
error. `filter.hint` and `milestone_filter.hint` (Zig only) look at the
issues or milestones too and name a likely typo, like `label:bgu`; that is
no error, since the first `bug` may be yet to come.

In C and Go the matches come as a flat list in the view's order: with
`tree`, put them under their parents; on a board, in the columns of their
workflow states.

```c
const issuez_config_view *v = issuez_repo_config_view_at(cfg, 0);
issuez_issue_list *list = NULL;
if (v && v->kind != ISSUEZ_VIEW_MILESTONES)
    rc = issuez_view_issues(repo, v, 50, after, cancel, &list, &err);
```

```go
page, err := repo.ViewIssues(ctx, cfg.Views[0], 50, "")
// Or a filter of your own.
bugs, err := repo.ViewIssues(ctx, issuez.ConfigView{
    Kind: issuez.ViewList, Filter: "label:bug -is:blocked", Sort: issuez.SortPriority,
}, 0, "")
```

## Filter completion

The terminal UI's filter completes what is typed, and so can a host's:
`filter.complete` (`milestone_filter.complete` for a milestones view's
filter) takes the text and the cursor's byte offset and gives the range of
the term there and what may come in its place, best first. Each item has
the text to put in (a whole term, `label:bug` or `-@ada`, or a key,
`label:`, for its value to follow), what to show, its kind, a detail (how
many issues have it, a milestone's status), and the fuzzy match's score
and positions in what is shown. A term without a key offers the keys and
the labels and milestones; after a key, its values. A value with a blank
goes in quoted (`milestone:"v1.0 Launch"`), as the filter reads it, with
`\"` and `\\` for a quote and a backslash in it (`filter.writable` writes
a value so); the detail says how many other values a term also matches,
as `milestone:` matches part of a name (`milestone:v1` also `v1.0`:
`+1 more`). After `milestone:=`, which matches the whole name, it offers
whole names. An assignee is offered as the whole email, quoted when it
has a blank.
At most `limit` items, from at most 1024 candidates.

`fuzzy.match` and `fuzzy.rank` are the matching itself: a query's
characters in order, ASCII case folded, better at the start, at word starts
and in runs. A query over 32 bytes or a candidate over 256 matches nothing.

```zig
const c = try issuez.filter.complete(arena, .{ .proj = &proj }, "label:ui m:v1", 13, 8);
for (c.items) |it| std.debug.print("{s}  {s}\n", .{ it.text, it.detail });
// milestone:v1.0  open, 2 issues
```

In C, `issuez_complete_filter` and `issuez_complete_milestone_filter` run
it on a repository; `issuez_completion_start`, `_end`, `_len`, `_at`,
`_position_at` read the result and `issuez_completion_free` frees it.
`issuez_fuzzy_match` matches one string. In Go, `Repo.CompleteFilter`,
`Repo.CompleteMilestoneFilter` and `FuzzyMatch`.

```c
issuez_completion *done = NULL;
rc = issuez_complete_filter(repo, text, cursor, 8, cancel, &done, &err);
for (size_t i = 0; rc == ISSUEZ_OK && i < issuez_completion_len(done); i++)
    printf("%s\n", issuez_completion_at(done, i)->text.ptr);
issuez_completion_free(done);
```

```go
c, err := repo.CompleteFilter(ctx, "l:bu", 4, 8)
// c.Items[0].Text == "label:bug"; it replaces text[c.Start:c.End].
```
