# Changelog

All notable changes to git-native-issuez. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions
follow [Semantic Versioning](https://semver.org/). Before 1.0, minor
versions may change the library API; the on-disk format only ever grows (see
[docs/format.md](docs/format.md)).

## [Unreleased]

### Added

- The terminal UI fetches and merges what the remote has when it starts,
  in the background, and pushes nothing. `.pull_on_start = false` in your
  `git-issue/tui.zon` turns it off.

### Changed

- In the terminal UI, `y` during an automatic fetch and merge starts after
  it instead of being refused, and `q` quits without asking about one.
- Loading all issues (`ls`, `search`, `status`, the terminal UI's start,
  the MCP server's lists) asks git for many commits at once instead of
  waiting for each. On a virtual machine, where each wait is dear, `ls -a`
  over 10,000 issues takes 1.6 s, was 3.7 s.
- Library: a backend may have `readObjects`, for reading many objects at
  once; `GitProcess` does. `Repo.Loader` loads a list of issues with it.

## [0.11.0] - 2027-01-01

Patches: propose a branch, review it line by line and merge it, all in git,
from the command line, the terminal UI, an MCP client, C and Go. They sync
with the issues; no forge is involved.

Upgrading from 0.10.2:

- Run `git issue init <remote>` again in each clone: it adds the refspec
  that fetches patches' commits.
- A host that hands `issuez_push_check` only some of a push's refs has to
  include `refs/patches/` from now on.
- Merging patches needs git 2.40; for everything else 2.30 is enough, as
  before.

### Added

- The C API has patches (#74): an issue's `kind`, `issuez_issue_patch` and
  its revisions, reviews, reviewers and the issues it closes, a comment's
  place in the files, what it answers and whether its thread is settled.
  A create with `issuez_set_base` proposes a branch, an update takes
  `issuez_set_revision`, `_head`, `_draft`, reviewers and closes. On any
  issue, `issuez_reply_to` answers a comment, `issuez_resolve_thread` and
  `_unresolve_thread` settle a thread. Queries leave patches out unless
  asked with `issuez_q_patches`; `issuez_opt_patch_remote` names the remote
  their branches are on. `issuez_patch_threads` has the comments as
  threads, where their lines are now, `issuez_diff_commits` a diff as
  files, hunks and lines, `issuez_range_diff_commits` what became of each
  commit between two revisions. `issuez_patch_review` writes a verdict with
  comments on lines, all or none; `issuez_patch_draft_add`, `_edit` and
  `_remove` keep comments in a clone until then. `issuez_patch_merge`
  merges as the command does, into the branch here or the remote's, and
  says what was in its way, `issuez_patch_merge_preview` before anyone
  tries. In the library:
  `Patches.headTip`, `Drafts.submit` takes comments that are no drafts, and
  `view.Field` has a patch's fields.
- The Go binding has patches (#74): `Issue.Patch` with its revisions,
  reviews, reviewers and the issues it closes, `Edit.SetBase`, `SetHead`,
  `SetRevision`, `SetDraft`, `AddReviewer` and `AddCloses`,
  `Query.Patches` and `ReviewRequested`, `Repo.PatchThreads`,
  `DiffCommits`, `RangeDiff`, `Review`, `AddDraft`, `MergePatch` and
  `PreviewMerge`, and the option `WithPatchRemote`. On any issue,
  `Edit.ReplyTo`, `ResolveThread` and `UnresolveThread`, and `Comment` says
  what it answers and whether it is resolved. See
  [Embedding in a host](docs/embedding.md#patches).
- `git issue mcp` has patches (#74): `list_patches`, `show_patch` and
  `patch_diff`, which numbers the lines as `comment_patch` takes them, for
  agents that review (`review_patch`, `resolve_thread`), and `create_patch`
  and `update_patch` for those that propose. `edit_issue` takes `draft`,
  `add_reviewers` and `remove_reviewers` for a patch, `comment_issue`
  `reply_to`; issues say their `kind` and a patch's `patch`. Merging stays
  on the command line, as sync does. In the library:
  `patches.openPatchOf`.
- `git issue patch` (#72): `create` proposes the branch checked out, with a
  single commit's own message unless you give a title; `ls`, `show`,
  `update` (record new commits as a revision), `checkout` (never moving a
  branch of yours that isn't the patch's), `reviewers`, `ready`, `draft`,
  `close` and `reopen`. `<patch>` may be left out on the patch's branch. `diff` prints a revision's change, or only files of it
  or how much changed (`--path`, `--stat`), and with `--range 1..2` what
  changed between two revisions, commit by commit. `comment` comments on
  the patch, on lines of it (`--path src/a.zig --line 12-14`) or answers a
  comment, `comments` prints the threads where their lines are now, in
  another revision or the work tree (`--at worktree`, for editors),
  `resolve` and `unresolve` settle one. `comment --draft` keeps comments
  here until `review --approve`, `--request-changes` or `--comment`
  submits them with the verdict; `drafts` lists them. `merge` merges it
  onto the remote's base without your work tree, with a merge commit,
  `--squash`, `--rebase` or `--ff-only`, pushed with the closed patch, all
  or nothing, with the objects git-lfs keeps of it; it says what is in
  the way, and `--dry-run` only that. `git issue show` shows a patch the
  same way: its branches, revision, reviews and whether it can be merged.
  In the library: `Patches.describe`, `model.patch.statusOf`, `Patch.named`.
- Patches, issues that propose a change, in the format and the library
  (docs/format.md §12): `Issue.kind` and `Issue.patch` have the
  revisions, reviews, reviewers and the issues a merge closes, a comment
  its place in the code, what it answers and whether its thread is
  resolved, `patch.threads` the threads, and `Projection.patchObstacles`
  what stands in a merge's way (approvals, change requests, blockers)
  (#68).
- The library writes them (#71): `CreateSpec.patch` makes a patch,
  `EditSpec.patch` changes its branches, draft, revision (with the ref that
  keeps its commits), reviewers and what it closes, and `EditSpec.about`
  gives a comment what it answers, the lines it is on or a review's
  verdict. `CommentEvent` has `resolve` and `unresolve`, on a thread
  through any of its comments. `issuez.Patches` proposes a branch
  (`propose`) and records its new commits (`update`). `issuez.Drafts`
  keeps a review's comments in this clone until they are submitted, all at
  once with the verdict. `issuez.PatchMerge` merges a patch onto the
  remote's base branch (merge commit, squash, rebase or fast-forward only)
  and pushes it with the closed patch, all or nothing; it says which rules
  or files are in the way, and closes the issues of `X-Closes`.
- For embedders' backends: `deleteBranch`, optional with the other branch
  operations, and `checkout`, for those with a work tree
  (`Patches.checkout`). `Sync.PushOptions.only` pushes only some issues.
- `git issue sync` and `merge` follow open patches' branches on the remote
  (#71): a head branch that moved there is a new revision, and a patch
  whose commits are in its base branch is closed as merged, with the
  issues it closes; one that can't be closed is named with the reason.
  `MergeReport.patches` and `sync --json` (`remote.patches`) have them.
- The terminal UI has a tab of the patches, `p` (#73): each with where it
  stands (a draft, waiting for your review, approved, changes requested),
  its branches and its author, with a filter of their own. The tab says how
  many wait for your review. A patch's view has its revision, its reviews,
  what is in the way of a merge and its comments as threads; `T` makes a
  draft ready. `D` shows what it changes: the files, their lines and the
  threads where their lines are now, another revision, or what changed
  since one. There `c` comments on a line, the lines selected or a file,
  `r` answers, `x` resolves; comments stay here until `R` submits them with
  your verdict. `M` merges a patch in the background, from the tab too,
  onto the remote's base and with the strategy you pick. In its view `U`
  records the branch's new commits, `B` checks it out and `i` asks reviewers.
  `o` opens the file at its line in flow, in a Flow Control terminal.
  In the tab `n` proposes the branch checked out. `F` has the `[patches]`
  settings.
- Filters (`/` in the terminal UI, the views of `.gitissuez`, `filter.zig`)
  leave patches out unless a term asks for them: `is:patch`, `is:draft`,
  `is:merged`, or `review:ada`, those that wait for Ada's review (#73).
- `--json` has patches (docs/json.md, #72): an issue's `kind` and `patch`,
  a comment's `reply_to`, `resolved`, `anchor` and `review`; in the library
  `issuez.json.threads`, `diff` and `rangeDiff`. `Code.threads` places a
  patch's threads in another revision or the work tree.
- `git issue ls` and `tree` leave patches out: `ls --kind patch` lists them,
  `--kind all` both. `search` finds them too, marked. `query.Filter` hides
  them unless `patches` says otherwise (#72).
- `X-Reply-To` and the events `thread-resolve` and `thread-unresolve`, for
  comments of any issue. The timeline has them as `thread_resolve` and
  `thread_unresolve` (C API: `ISSUEZ_ENTRY_THREAD_RESOLVE`,
  `ISSUEZ_ENTRY_THREAD_UNRESOLVE`). A purge keeps replies on the comment
  they answer.
- The commits of patches' revisions sync with the issues: a ref
  `refs/patches/<uuid>/<commit>` keeps each, `git issue init` adds the
  refspec that fetches them (run it again on a remote set up before), the
  push check takes only refs that name a revision of their patch
  (`not_a_revision`), a purge of the patch removes them, and `fsck` notes
  a revision without one and a ref without a revision (#69).
- The library reads and compares code, for patches (#70): the backends
  `GitProcess` and `GitSim` have `revList`, `diffCommits` (typed files,
  hunks and lines, `backend.diff`, which can write them as `git diff`
  does), `rangeDiff` and `mergeCommits` (the merged tree or the files in
  conflict, no work tree touched; needs git 2.40), optional for other
  backends (`contract.hasCode`). `issuez.code` reads a commit's files,
  anchors a comment to lines and finds them in another revision or the
  work tree. Trees keep their entries' modes (`object.Tree.Entry.mode`).
- The backends know the branches people work on, for patches (#71):
  `commitOf` (what a name stands for), `symbolicRef` (`HEAD`, a remote's)
  and `fastForward`, which moves a local branch and the work tree it is
  checked out in only when nothing is lost. Optional
  (`contract.hasBranches`).
- `.gitissuez` takes `[patches]`: `requiredApprovals`, which counts as the
  branch merged into has it, and `defaultBase` (docs/config.md), in the
  library as `RepoConfig.patches` and `repo_config.patchSettingEdit` (#71).
- The library: `issuez.pins`, `MergeReport.revisions` and
  `PushReport.revisions`. The C API: `ISSUEZ_KIND_REVISION`,
  `ISSUEZ_PROBLEM_NOT_A_REVISION`, `ISSUEZ_FSCK_REVISION_UNPINNED` and
  `ISSUEZ_FSCK_STRAY_PIN`.

### Removed

- The library: `GitProcess.Memo`, `memoGet` and `memoPut`, deprecated in
  0.10.2.

### Fixed

- The terminal UI's sync badge and the buttons beside it were missing at
  some widths, where `+ View` or `☰` had taken their place, and the badge
  in windows too narrow for the buttons. It stays now as long as it fits.
- The mirror: an issue linked to a forge that the mirror hadn't seen there
  yet (sent as you, or imported, since its last run, or after a lost
  state) keeps what was changed there meanwhile. The first run took this
  repository's copy for the truth: an issue closed by a merged pull
  request before the mirror ran was reopened, and a new title, text or
  label there was written over. Now what the forge says was changed there
  comes in where it is the later change (docs/mirror.md, "The hub")
  (#123).
- `git issue sync` says that it doesn't use a token store others may read
  also when no mirror runs and nothing is sent (`--no-mirror`, a clone
  whose mirrors run in CI), once a sync. The API check runs all the same,
  with a token from elsewhere (`GH_TOKEN`, a mirror's `tokenEnv`), where
  0.10.2 fetched on every sync (#122).
- The library: a write through `import.rest.Rest` drops every prefetched
  read it changes, not only its own target's: a comment's edit, delete or
  reaction its issue's comment list, and a sub-issue's move the lists of
  the parents. No mirror run read one of these after such a write (#121).

## [0.10.2] - 2026-12-31

Fixes a regression of 0.10.1: a sync whose mirror is the git remote's
own repository, in a fresh clone (CI's), imported the forge's issues
again under new IDs. Upgrade from 0.10.1.

### Fixed

- A merge commit that restates a field as its parents resolve it no
  longer counts as an edit of it (format.md §4: restating changes
  nothing). It did, so a later change on a side the merge didn't have
  showed as a conflict that nobody made, and every sync printed it
  again: an issue closed, reopened and closed on one side, while the
  other side only commented, said "State was edited concurrently". The
  value was right all along.

- `git issue sync` with a mirror of the remote's own repository (CI's,
  say) no longer imports the forge's issues again as new ones. The API
  check before the merge listed this clone's issues, and the mirror kept
  that listing after the merge: in a fresh clone none, so issues opened
  on the forge came in a second time, under new IDs. 0.10.1 only. The
  same stale listing made `sync --issue` there fail with "'origin' kept
  changing while pushing".
- The mirror: a failed search for copies made before (the repair of a
  create whose answer was lost) runs once a run, not once for each new
  issue, and its 404 no longer asks for a listing of every issue.
- The mirror's reads at once: one asked for twice (a comment's
  reactions) is read once, and a write to an issue drops what was read
  of it also in a repository or under an owner named `issues`.
- `sync --no-mirror` says nothing about the forge's setup (a token store
  others may read, say): the API check opens it quietly, and a sync
  that mirrors says it once, not twice.
- `sync --issue` and `--event` no longer read a page of the forge's
  issue listing they don't use.
- A mirror's failure of this clone's (a ref that moved meanwhile) no
  longer comes with an earlier, unrelated answer of the forge.

### Changed

- The library: `Repo.loadAll` keeps what it loaded in `call.listing`
  (`Repo.Listing.issues`), where 0.10.1 kept it in the backend by the
  arena's address, which a reset arena could reuse. `GitProcess.Memo`,
  `memoGet` and `memoPut` are deprecated and do nothing; they go in
  0.11. A listing is of one backend, and `GitProcess.readGeneration`
  counts its changes also without `cache_reads`, so a listing sees the
  refs a merge wrote there in the library too.
- The release workflow points `.github/workflows/issuez.yml` at the
  release once it is published (its `pin` job, `tools/pin-workflow.sh`),
  not the release commit before it: a run in between found no release to
  install (0.10.0's issue events, 0.10.1's hourly run). `tools/check-release.sh` checks that README.md,
  `install.sh` and the Go binding's README name the version: README.md's
  install examples still named 0.8.0.

## [0.10.1] - 2026-12-31

`git issue sync` with nothing to do takes well under a second, fit for a
pre-push hook: when a mirror's repository is the git remote's own, its
forge's API says whether anything moved, and there is no fetch. A
listing of every issue is eight times faster, and the Syncing guide
shows a pre-push hook with hk.

### Added

- `git issue sync --incremental`: only what changed on the forges, also
  when the daily listing of every issue is due, for frequent runs (cron)
  while a scheduled one lists them all. A listing of every issue a run
  asked for (a copy gone there, two hosts' states combined) comes all
  the same. Where no mirror runs, and with `--no-mirror`, it changes
  nothing.
- The Syncing guide: a pre-push hook with [hk](https://hk.jdx.dev) and
  mise, `git issue sync --no-mirror`, and the mirror from CI or cron with
  a bot's token.

### Changed

- A listing of every issue (`--full`, and once a day) reads eight issues'
  comments, timelines, reactions and links at once over HTTP, an issue's
  timeline only once it changed there, its comments only when the
  listing counts some, and the listing's pages at once where the forge
  says how many (Forgejo's and Gitea's `X-Total-Count`): 398 issues on a
  Forgejo instance took 35 s instead of 277 s. Library: `Rest.prefetch`,
  `Http.getMany`.
- `git issue sync` with nothing to do takes under a second, fit for a
  pre-push hook: 0.5 to 0.8 s for 398 issues mirrored to a Forgejo
  instance that is also `origin`, instead of 5.3 s (9.4 s before the
  fetch and push fixes below).
  - When a mirror's repository is the git remote's own, its API says
    whether the remote's refs moved (`git/refs`, `git/matching-refs`),
    over the connection the mirror uses anyway, in one round with the
    run's first reads: unmoved, no fetch. A fetch costs most of a second
    on such an instance, whose `git-upload-pack` is slow to start, over
    SSH or HTTPS alike.
  - The mirror states come with the issues' fetch, not in one of their
    own, and are pushed only when they differ from the remote's.
  - The fetch leaves submodules alone: in a repository with one, each
    sync fetched it too, over a connection of its own.
  - It sends nothing as you, and so reads no token and asks the forge
    nothing, when every issue is as the remote has it. Before, it asked
    the forge who you are and read a record per issue (398 `git
    rev-parse`), and said "not posting to … as you" every time.
  - The forge's account and repository are read once a run, not once per
    phase, and the lookup of issues a lost create may have made only
    when an issue has no copy there yet.
  - The CLI reads git's config and refs once per command, and again only
    after its own writes (`OpenOptions.cache_reads`), and loads the
    issues once while they stay as they are: a sync ran some 70 git
    commands, at about 7 ms each, now 24. It keeps the commits and trees
    it read, so each step's load of every issue reads git once.
  - `--no-mirror`, and a sync that runs no mirror, asks a trusted mirror
    of the remote's repository whether its issue refs moved, as one that
    runs it does: 0.5 to 0.6 s instead of 1.1 s, the fetch it skips.
  - The mirror asks for git-lfs only when an image is to come in or go
    out, relinks only texts with an image here, and finds `#n` in an
    index, not by a look at every issue: a run's own work with nothing
    to do went from about 350 ms to 100 ms for 398 issues, and the
    merge reads the issues while the forge answers.

## [0.10.0] - 2026-12-30

A sync no longer fails every run because of one thing a forge refuses
(4748a2c, and a review of the GitHub and Forgejo code after it, 81c5e0e,
checked against github.com and Forgejo 17.0): what a forge refuses for
good fails alone, and only that exits 3. Milestone names stay apart,
a dry run previews every phase, and the TUI's filter completes what is
typed.

### Added

- Milestone names stay apart (b738c29): `git issue milestone create`, a
  rename with `edit --name`, and `reopen` or `complete` of a retired
  milestone are refused when an open or completed milestone has that name
  (byte for byte, case included; a retired one's name is free). Two that
  clones made each and a merge brought together stay valid; `git issue
  fsck` notes them. A host of the C API brings in no second milestone
  with a name in use (only the mirror can, from a forge that has two).
  Library: `error.MilestoneNameTaken`,
  `milestone.nameTaken`, `Catalog.CreateSpec.allow_taken_name`, fsck event
  `milestone_name`; C API `ISSUEZ_PROBLEM_MILESTONE_NAME_TAKEN` and
  `ISSUEZ_FSCK_MILESTONE_NAME`, Go `ProblemMilestoneNameTaken` and
  `FsckMilestoneName`.
- `git issue sync` exits with 3 when only items a forge refused failed
  (blockers, sub-issues, reactions, images, milestones, a close Forgejo
  holds, an issue it refuses with 422): everything else landed and the next
  run sends them again, so a pre-push hook can let 3 pass. A forge down (a
  5xx with no answer to the read back) or a token without the scope (a 403 in
  the words a forge says so) isn't a refusal: exit 1, as before. A link to an
  issue gone there fails alone, and the next run lists everything.
  issuez-sync before 1.3.0 fails the step on 3, as on 1; 1.3.0 takes it for a
  warning (`fail-on-refused`). `--json`: `refused` on each of `failures` and
  `pushed[].failures`, and `links`, the relation writes sent. Library:
  `mirror.run.Failure.refused`, `exporter.Failure.refused`, `Result.links`,
  `LinkWrite`.
- A likely typo in a filter is hinted at in the TUI's status line, after
  `⏎` or when a saved view opens (a6c549b): a label, assignee, milestone,
  state, workflow state or parent no issue has, negated or not, with the
  nearest there is (`no issue has label:bgu, did you mean label:bug?`),
  and a misspelled key (`labl:bug`) where no issue has that word. Library:
  `filter.hint`, `milestone_filter.hint`.
- The TUI's filter completes what is typed: in the list, the board, the
  timeline, an issue's milestone view and the milestones view, a dropdown
  under it offers what may come in place of the term at the cursor, best
  first by a fuzzy match (`bu` finds `bug` and `rebuild`), the matched
  letters highlighted: the keys, and the labels, milestones (open ones
  first), assignees, priorities, states, workflow states, `is:` values and
  parents the issues have, with how many issues have each; the milestones
  view's own keys and the milestones' names. It opens once something is
  typed (`ctrl+n` opens it on an empty term); `↓↑` (`ctrl+n`/`ctrl+p`)
  pick, `Tab`, `⏎` on a picked one or a click puts it in, `Esc` closes it
  before it clears the filter. With no list, `⏎`, `↓` and `Tab` leave the
  filter as before. Filters take a value with a space in double quotes
  (`milestone:"v1.0 Launch"`, `label:"needs review"`); a quote opens one
  only where a value starts, `\"` and `\\` in it are a quote and a
  backslash, and text after the closing quote is reported. The list puts
  such values in that way, an assignee's whole email too, and a typo hint
  suggests them quoted; a term that also matches others says so
  (`+1 more`). `milestone:=` (`m:=`) matches a milestone's whole name,
  case aside, and `M` filters that way (`m:="Q3 2027"`), so "Q3 2027
  hotfix" isn't in it. Library: `fuzzy.match`, `fuzzy.rank`, `filter.complete`,
  `filter.Completion`, `milestone_filter.complete`; C API `issuez_complete_filter`,
  `issuez_complete_milestone_filter`, `issuez_completion_start`, `_end`,
  `_len`, `_at`, `_position_at`, `_free`, `issuez_completion_item`,
  `issuez_completion_kind`, `issuez_fuzzy_match`; Go
  `Repo.CompleteFilter`, `Repo.CompleteMilestoneFilter`, `Completion`,
  `CompletionItem`, `CompletionKind`, `FuzzyMatch`.
- `git issue sync --dry-run` previews every phase: the relation writes
  it would send (`codeberg: #12 parent of #14`), those a forge's change
  makes on another forge too, and the reactions, images and milestones it
  would write (`planned` in `--json`); an issue transferred away shows as
  a new copy there. Before, it skipped those phases and could end with 0
  where the run then failed. A dry run writes nothing, the mirror states
  included. Changes to fields and comments taken in from one forge still
  show as taken in, not as the writes to the other; a relation from a
  forge that the hub would refuse (a loop) is previewed as taken in
  (f6ae157).
- In the TUI, `F` lists the views too, the repository's (`.gitissuez`) and
  yours: `⏎` shares one of yours, or writes yours over a shared one that
  differs; `d` takes one out of `.gitissuez`, and yours stays. In a view of
  yours `F` has it selected, and saving one says so. It replaces `Share in
  .gitissuez` in the dialog of `X`, which only deletes now; that share wrote
  through `git config`, this one as the rest of `F` does. A view of yours
  deleted, the repository's of that name shows at once.
- The library runs a view (d5a5649): the TUI's filter text, scopes and
  sorts are `issuez.filter` and `issuez.milestone_filter` now, over a
  projection (`Sync.heldBack` for `is:unpushed` and `is:quarantined`), and
  the TUI uses them from there. C API: `issuez_view_issues`, in pages, and
  `issuez_view_milestones`, for a view of `.gitissuez` or one of your own;
  `ISSUEZ_SORT_TITLE`, `_START_DATE` and `_ID`, in queries too. Go:
  `Repo.ViewIssues`, `Repo.ViewMilestones`, `SortTitle`, `SortStartDate`,
  `SortID` (docs/embedding.md).

### Changed

- TUI: an issue with sub-issues shows how many are done, of all, at a
  glance: at the right of its title in the list, in line from row to row,
  and at the top right of its card on the board, a short bar and `2/5` in
  bold, green once all are done. Before, `2/5` followed the title or the
  priority in grey.
- TUI: sharing a view (`F`, `⏎`) moves it into `.gitissuez`: yours goes,
  and the file's shows on the `key` the file pins, else on your tab, now
  written as its `key` unless another view of the file has it. Yours, as
  the file has it but for its key, is a copy: it waits, kept, while the
  file's shows on the file's key (else in its place), so a `key` set in
  `.gitissuez` takes effect for the one who shared it too; without a
  view by its name in the file, yours is back, on a free tab if its own
  is taken. Views the file pins take their tabs
  before those it leaves unpinned, and of two pinned to one key the later
  takes a free one; before, an earlier unpinned one could take a later
  one's tab and leave it out. A shared view's tab has its `⌂` after the
  name (`9 bugs ⌂`), the tab's digit first as on every other.
- TUI: `12 open · 30 done` counts what the view's filter holds, open and
  done whichever the scope shows, at the right of the filter's bar (in a
  milestone, the focused pane's); before, it counted every issue, in the
  top bar. Library: `filter.counts`.
- **Breaking for the library, the C API and Go:** a view of `.gitissuez`
  is typed, not strings (0384039). Library: `repo_config.View.shows`, a
  union of `list`, `board`, `timeline` and `milestones` with enums for
  scope and sorts, in place of `view`, `scope`, `sort`, …; `viewDefaults`
  takes and gives these, and `view_names` is gone. C API:
  `issuez_config_view` has `kind`, `scope`, `milestone_scope`, `sort`,
  `milestone_sort` and `then` as numbers of `issuez_view_kind`,
  `issuez_view_scope`, `issuez_milestone_scope`, `issuez_sort` and
  `issuez_milestone_sort`. Go: `ConfigView.Kind` in place of `View`, and
  `ViewKind`, `ViewScope`, `MilestoneScope`, `Sort`, `MilestoneSort`.
- Writing a view with a scope or sort there isn't, or a milestones one on
  another view, is refused with `INVALID_VALUE` by C and Go; before, it
  went into `.gitissuez` (e55717b).
- Forgejo won't close an issue whose dependencies are open (412; on Forgejo a
  parent depends on each child): the close waits there until they are closed,
  the rest of the edit goes, and the run exits 3; before, the whole edit
  failed every run (94ea643). An issue closed together with its dependencies,
  or freed of them, closes in the same run. An issue deleted here that
  Forgejo can't delete has its dependencies there taken off, and closes with
  the note; what it blocked there can close. One that won't go leaves the
  note, and the close waits for a later run (exit 3).
- On GitHub, labels that differ only in case are one, as GitHub has them:
  a hub label `Bug` uses GitHub's `bug` there, keeps its spelling here and
  on the other forges, and neither spelling is a change; before, the
  mirror made `Bug` there, GitHub answered 422 `already_exists`, and the
  issue failed every run (bb53cbf). `Bug` and `bug` both here are one
  label there; taken off there, both go here.
- A description over GitHub's 65536 characters, or a comment over its
  262144 bytes, is cut there with a note (how much, and `git issue show`
  for the whole); before, GitHub answered 422 and the issue failed every
  run. The other forges get the whole text, and an edit of the cut copy
  on GitHub isn't taken in, note or no note: the mirror's state says
  which copies are cut, also after it is lost or a 0.9 run saved it
  (001c98f).

### Fixed

- A push whose pre-push hook says a lot (one running a build, its lints
  and tests) no longer fails with "git produced more output than allowed"
  when the push itself went: git's error output is kept to its last
  64 KiB instead, and an error message quotes its end, git's own words.
  `git issue sync` failed so pushing the mirror states.
- On Forgejo, an issue whose dependencies came in as blockers and that
  got children here among them (`git issue edit A --parent E`) made every
  sync fail with `answered 500 to …/issues/E/dependencies`: the mirror
  sent each dependency Forgejo already had again, every run. The one
  dependency is now both the blocker and the child, and nothing is sent;
  removing the parent while the blocker stays keeps it (4748a2c). Deleted
  on Forgejo, that dependency goes here as both the blocker and the
  parent; before, the blocker stayed and was sent back.
- A relation write a forge refuses is read back there: one already there
  (Forgejo's 500, GitHub's 422) or already gone (Forgejo's 500, GitHub's
  404) counts as done instead of failing every run (4748a2c).
- Forgejo's 409 to locking a locked issue, or unlocking an unlocked one,
  counts as done instead of failing the push until a listing reads it
  (f7486c4).
- GitHub's read of hidden comments no longer takes writes from the write
  budget: a large repository's full listing no longer used it up before
  the push (0f49778).
- An assignee replaced here by one the forge refuses: the old one is
  taken off there, and the refused one isn't sent again; before, every
  run sent two edits and the old assignee stayed (95c5292). On Forgejo,
  whose issue edit answers such an assignee with 500, the edit is sent
  again without it, as after GitHub's 422; before, the issue failed every
  run (f675902).
- A login a forge writes in another case (`janbeelte` for `JanBeelte`) is
  the same assignee: before, each run sent it again, and a login whose
  case changed there was unassigned here and on the other forges.
- An issue deleted here that is gone on the forge already (deleted by a
  GitHub admin, say), where the API can't delete it: the mirror's close
  answers 404, and it is dropped instead of failing the push every run
  (5e8fa8c).
- A 403 on one issue (on Forgejo, its author blocked the mirror's
  account) fails that issue alone when the forge knows the account and
  lets it push; before, it stopped the push to that forge at that issue,
  every run (e2e1f5b).
- The push sends each part of an issue on its own: a close, lock, edit or
  comment edit the forge refuses no longer keeps the issue's other parts
  off, and a new comment it refuses for good (too long) no longer keeps
  the comments after it off, every run (073ee1f). An issue with a part
  refused and one that failed otherwise (an outage) counts as failed: exit
  1.
- A write to an issue deleted on the forge since the last full listing
  (404) makes the next run list everything, which takes the delete in;
  before, the push failed every run until the daily full listing
  (f0c417d). A transferred one still waits for the full listing: GitHub's
  redirect for it looks like a renamed repository's.
- Reactions on a comment deleted or hidden there are no longer read: the
  forge's 404 stopped the reactions of that whole forge, every run
  (ea321fc). A reaction the forge refuses (one the instance doesn't
  allow, an author who blocked the account) fails alone, exit 3, and the
  rest of the issue's and the other issues' reactions go; before, it
  ended that forge's reactions and lost what the run had recorded
  (a6a34e7).
- The write budget or a rate limit running out after the push (among
  relations or reactions) exits 75, as at any other point; before, 1.
  Any run where something else failed too exits 1 (1f52cd8), also when
  another host moved the mirror states meanwhile.
- Two hosts that ran the mirrors at once (CI and a clone, say) bring their
  mirror states together, in the same sync; before, the second warned and
  exited 75, and so did every later sync of that clone (3cf7c1e).
- Images go to Forgejo with an extension from their type: one that came
  in from GitHub or Forgejo is named after its URL (`<uuid>`), and
  Forgejo, which allows attachment types by their extension, refused it
  every run. An image the forge refuses (too large) fails alone, exit 3,
  and the next one goes; before, it ended that forge's uploads (d50d6e7).
- A label added on a forge that the hub can't take (with a comma, or more
  than it allows) is left there, and stays when the push sends the issue's
  other labels, as one an import left does now; before, the
  issue was held and the change failed every run. A comment edited there
  to text the hub can't take stays as it is here, as a new one does
  (e77e89a).
- A milestone a forge refuses (on GitHub, a second catalog milestone with
  a title it has) no longer keeps every later milestone off that forge; the
  error names it, and it alone exits 3 (9d00fd5).
- `git issue send`: a reaction on a comment deleted there is done, one
  the instance doesn't allow is recorded and said once (another 403, a
  token's or a block, waits and goes once it's gone), and the reactions
  of a locked issue wait until it is unlocked, as its comments do;
  before, each failed every send (d24659a).
- A GitHub that refuses `duplicate` as a close's reason (GitHub
  Enterprise Server before it had one) gets the close as not planned,
  from then on, instead of failing the issue every run, also when the
  edit sets an assignee it refuses (fe6d690).
- `git issue send`: a reaction Forgejo has already (a send that stopped
  after Forgejo took it) is read back there and done; Forgejo answers it
  with 500, which failed every send (a3f1fb8).
- Two catalog milestones with one name, or one named like a retired
  milestone closed on the forge, made GitHub refuse the second every sync
  (422 `already_exists`), and a rename onto a title GitHub has failed the
  same way (b738c29). Such a milestone now goes as `v2 (2)`, `v2 (3)`, …,
  the first title free there, on every forge; its issues name that title
  there, the next run sends nothing, and the milestone keeps its name
  here. A forge's two milestones with one title come in as two. With the
  mirror state lost they pair again, nothing doubled, whatever order the
  forge lists them in.
- A due date cleared here no longer comes back from Forgejo, whose API
  can't clear one (checked): Forgejo keeps its date, the mirror's state
  says so, and neither the pull nor the push takes it for a change; a date
  set there later comes in (93f421c).
- A view's bad value in `.gitissuez` (`scope = opne`, `reverse = maybe`,
  `key = 3`) is reported with its line and the view's default used; a view
  of an unknown kind, or with a name none can have, is reported and left
  out. Before, nothing was said, though the docs said so, and the TUI left
  out a view with a `key` of 1 to 4 (9a90b80).
- An issue filter with a value there isn't (`is:overdue`, `p:hgih`) says so
  in the TUI's status line, as the milestones view's did, instead of
  showing nothing without a word (3773666). In a view of `.gitissuez`, of
  issues or milestones, it is reported with its line; sharing, writing or
  running such a view is refused with the reason (`INVALID_VALUE` in C and
  Go). Library: `filter.problem`, `View.Shows.filterProblem`.
- In the TUI, a view of `.gitissuez` stays shown, with its filter and sort
  as you changed them, when the terminal gets the focus back, on a reload
  (`ctrl+r`) or when another view leaves the file; before, each went back
  to the default tab.
- A forge user can no longer take over a hub issue or comment by putting
  its marker behind a decoy one: text with a marker is a copy only when the
  mirror's account wrote it, and every leading marker goes from anyone
  else's (with a copy's header line after the last).
- Mirror: one stray backtick no longer stops `#n` from being rewritten in
  the rest of the text: a code span needs a closing run of the same length
  and ends at a blank line, and ```` ``` ```` and `~~~` fences no longer
  close each other.
- Mirror: an edit on GitHub of an issue with an "image not mirrored" note
  no longer puts the note in place of the hub's `attachment:` image: the
  note keeps which attachment it stands for (an image without alt text is
  noted `_(image not mirrored)_`). Such copies are written once more.
- `git issue mirror people` quotes names as `.gitissuez` reads them back:
  `C# Dev` and `Robert "Bob" Smith` stay whole.
- Mirror: `<!-- git-issue:links -->` written in a text no longer cuts it,
  and an `@` in an author's name pings nobody on the forge.
- Bash completion runs nothing a cloned repository wrote: a `[mirror]` in
  `.gitissuez` or a git remote named `x$(touch pwned)` ran that command on
  `TAB`. A `[mirror]` whose name has other than letters, digits, `-`, `_`
  and `.` (or starts with `-` or `.`) is ignored and reported, and the
  bash script matches the words itself instead of
  `compgen -W`. zsh and fish were not affected.
- `import` and `mirror` over `gh` or `gt`: a next page (`Link`) that isn't
  on the forge's host stops paging with an error, instead of going to the
  CLI as an argument.
- A ref name with a comma (`create`/`edit --ref`, `--add-ref`, the C API)
  and an assignee's email with a comma are refused: the ref read back as
  two, and `X-Assignees` and the import's user cache split the email.
- `install.sh` refuses a `--prefix` or `--from` that starts with `-`, and
  `git issue mcp install` an empty `--name` or one that starts with `-`.
- `zig build test-go`, `fuzz-go` and `test-go-e2e` work when the cache
  directory's path has a space.

## [0.9.1] - 2026-12-21

Event runs that bring nothing new end without asking any forge, and
`sync --issue` finds issues the merge brings.

### Added

- `git issue sync --event <file>`: the event's payload
  (`$GITHUB_EVENT_PATH`) for its `--issue`. When the mirror's state saw
  that issue there as late or later, with as many comments, the run reads
  nothing of it from any forge (`current` in `--json`): the runs the
  mirror's own writes start, and the ones an earlier run took in, end
  without a request. Library: `mirror.run.Seen` on `Only.forge`,
  `Result.current`, `mirror.event.parse`.

### Fixed

- `git issue sync --issue <id>` resolves the issue after the merge from
  the remote: an issue another clone pushed, or one a fresh CI checkout
  hasn't fetched yet, is found instead of "not found".

## [0.9.0] - 2026-12-14

Milestones that wait for others, issues about several branches, and `edit
--field`. The C API and the Go binding grow (no breaking change), and the
on-disk format gains `X-Blocked-By` on milestones and `X-Refs`.

### Added

- `.gitissuez` from the library, the C API and Go: read every section
  (mirrors, `[mirrors]` and `[issue]` settings, people with their logins,
  views, what was skipped) and edit each, checked as `git issue` checks it
  and written in place with the file's comments kept. Library:
  `repo_config.viewEdits`, `removeView`, `viewDefaults`, `urlEdit`,
  `checkNewMirror`, `RepoConfig.issueSettings` beside the helpers there
  were. C API: `issuez_repo_config_load` and its readers,
  `issuez_repo_config_add_mirror`, `_remove_mirror`, `_set_mirror_alias`,
  `_set_mirror_url`, `_set_setting`, `_set_issue_setting`, `_add_person`,
  `_set_person_field`, `_set_person_logins`, `_remove_person`, `_set_view`,
  `_remove_view`. Go: `Repo.Config` and `AddMirror`, `RemoveMirror`,
  `SetMirrorAlias`, `SetMirrorURL`, `SetConfigSetting`, `SetIssueSetting`,
  `AddPerson`, `SetPersonField`, `SetPersonLogins`, `RemovePerson`,
  `SetView`, `RemoveView` (docs/config.md).

- A milestone can be blocked by other milestones (GH #63):
  `git issue milestone create|edit --blocked-by <milestone>`, `edit
  --unblock`. `milestone ls` lists each after the ones that block it and
  says which open ones do, `show` prints `Blocked by:`, and `complete`
  refuses while one of them is open. Their issues aren't blocked by it.
  JSON has `blocked_by` and `blocked`; `fsck` notes a blocker that is
  missing, itself or in a loop. Stored as `X-Blocked-By` on the milestone,
  which only this tool reads (docs/format.md §6).
- TUI milestones view: `b` makes the selected milestone wait for another
  (only open ones that don't wait for it in turn are offered), `B` stops
  it; a waiting milestone shows `⧗ waits`.
- MCP `list_milestones` gives `blocked_by` and `blocked`, in blocker order.
  C API: `issuez_milestone_blocker_count`/`_at`, `issuez_milestone_info.blocked`,
  BLOCKED_BY ops on milestone create (ADD) and update (ADD, REMOVE), the
  problem `ISSUEZ_PROBLEM_MILESTONE_BLOCKED` and the fsck kind
  `ISSUEZ_FSCK_MILESTONE_BLOCKER`. Go: `Milestone.BlockedBy`, `Blocked`,
  `MilestoneEdit.AddBlocker`/`RemoveBlocker`, `ProblemMilestoneBlocked`,
  `FsckMilestoneBlocker`.
- An issue can be about several branches and tags (GH #66): `create --ref`
  (repeatable), `edit --add-ref`, `--remove-ref`; `edit --ref` still sets
  the only one. `show` prints `Refs:`, JSON has `refs` beside `ref`.
  Stored as `X-Refs` beside `X-Ref`, which keeps the first, so 0.8 shows
  that one; a 0.8 client's `--ref` sets them to that one (docs/format.md
  §3). Refs with a comma can't be one of several.
- TUI: the detail view's fields have `Refs`, every branch and tag the issue
  is about (instead of `ref` in its header line); editing it takes them
  space-separated.
- MCP: `create_issue` takes `refs`, `edit_issue` `add_refs` and
  `remove_refs`; issues show `refs`. C API: `issuez_issue_ref_count`/`_at`,
  `issuez_add_ref`, `issuez_remove_ref` (ADD on create, ADD and REMOVE on
  update). Go: `Issue.Refs`, `Edit.AddRef`, `RemoveRef`. In the timeline a
  ref change is a change of `X-Refs`, as one of the assignees is of
  `X-Assignees`.
- `git issue edit --field KEY=VALUE` sets, changes or (`KEY=`) clears a
  host field, as `create --field` and MCP `edit_issue` already do (GH #65).

### Changed

- Patches, issues that propose a change, are coming (docs/format.md): their
  keys (`X-Kind`, `X-Base`, `X-Head`, `X-Review…`, ...) are reserved and no
  longer taken as host fields by `--field`, MCP or the C API, and an issue
  whose `X-Kind` isn't `issue` goes to no forge, so this version never
  mirrors a later version's patches as issues.

- An import from a forge instance other than the provider's default
  (`import --url`, `forgejo:git.example.com/...`) writes the instance into
  its Provider-IDs, as the mirrors already do, so they no longer show as an
  ID of a same-named mirror on the default instance. Old IDs without a host
  are still read. Upstream's own `import --url` doesn't recognise these and
  would import such issues again (docs/compatibility.md).
- C API and Go: creating an issue checks a `github:`, `gitea:` or `forgejo:`
  Provider-ID as editing does; other trackers' IDs are accepted on create
  and edit alike.
- A login a forge's profile gave for an email carries to the other forges,
  mapped through `[person]` like a noreply login (docs/mirror.md).
- The TUI's Forge column is as wide as the IDs in view, none when no row
  has one, and gives way before the title gets narrower than 24 columns.
- markdownz is fetched from its new home, github.com/EuroZig/markdownz
  (the same commit).

### Fixed

- A shared timeline view that leaves `tree` out (its default) shows
  sub-issues under their parents, as the view it was shared from did;
  `.gitissuez`'s views read with each view's own defaults.

- After a transfer or re-export, an issue's newest Provider-ID on a forge
  is its forge ID there; the old number no longer shows or names it.
- A forge ID two issues carry (`gh#40`) is refused as ambiguous with both
  issues listed, in the CLI, MCP and the C API, and reported as the problem
  `duplicate_forge_id`.
- Changing or removing a mirror's alias in the TUI rewrites `default` and
  `commitNumbers` that named the mirror by it. Mirror names that differ
  only in case are refused.
- `--field X-Number=...` (and MCP `fields`) says X-Number is retired instead
  of "invalid value"; MCP refuses the removed `number` argument of
  `create_issue` and `edit_issue` instead of ignoring it.
- Renaming a milestone works out which issues to restate on every attempt,
  so an issue linked or relinked meanwhile gets the right name. Rename and
  complete are one transaction; renaming to the same name repairs texts
  left with an old one.
- A mirror URL in `.gitissuez` that names no repository gets a message
  naming the mirror and the forms it can take.
- TUI: `t` help says it toggles trust, the mirror actions help lists the
  URL, the sync panel's help has its keys, a single mirror isn't offered
  "Make it the default", and hidden Forge columns of removed mirrors are
  dropped from `tui.zon`.

## [0.8.0] - 2026-12-06

The C API and the Go binding change (forge IDs replace `X-Number`): a
minor release.

### Added

- `git issue mcp install --client claude|codex|opencode` registers the
  server through the selected client's CLI (Claude remains the default).
  OpenCode 2 supports user and project registration; Codex supports user
  registration. `--print` emits each client's format: Claude JSON,
  Codex TOML (also for manual project setup), or OpenCode 2 JSON.
- Nix: the flake [EuroZig/nix-git-native-issuez](https://github.com/EuroZig/nix-git-native-issuez)
  installs the release archives (`nix profile install
  github:EuroZig/nix-git-native-issuez`, `#minimal` for the CLI only) on
  Linux and Apple silicon. The release workflow updates and tags it.

- `.gitissuez`: a mirror's `alias` (`[mirror "github"] alias = gh`), a
  short name its issues' IDs will show with (`gh#40`) that names the
  mirror wherever its name does (`--mirror gh`, `mirror status gh`,
  `sync --issue gh#40`, `default = gh`). `git issue mirror add --alias`.
- An issue's forge IDs: where `.gitissuez` mirrors it, the `Provider-ID`s
  in its history give its number on each forge, shown with the mirror's
  alias or name (`gh#40`). `show` prints them (`Forges:  gh#40,
  codeberg#7`); `--json` and the MCP tools have `forge_ids` (`mirror`,
  `label`, `id`, `number`, `url`); the C API `issuez_issue_forge_id_count`
  and `issuez_issue_forge_id_at` (`issuez_forge_id`), the Go binding
  `Issue.ForgeIDs`. The library's `forge_ids.of` does it for every front
  end.
- A host can number its issues as a forge: push checks take the host's
  own repository (`issuez_opt_host_repository`, Go
  `PushPolicy.HostRepository`); a client's `Provider-ID` naming it is
  refused unless clients may number, and `needs_number` says which issues
  have none there yet. The host records one with `ISSUEZ_OPT_PROVIDER_ID`
  (Go `Edit.SetProviderID`): on the root of a new issue, or alone in an
  update as a `Record export to Forgejo #12` commit.
- The terminal UI shows an issue's forge IDs: a Forge column in the list,
  on its card and in the issue (`gh#40`). In `F`, each forge's
  `[x] show IDs` box (a click, or `v`) hides its IDs from the list and
  cards for you (kept per repository in `tui.zon`), and ⏎ on a forge
  sets its alias.
- A forge ID names an issue wherever an ID is taken (the CLI, MCP, the C
  API's `issuez_resolve_one`): `gh#40` by a mirror's alias or name,
  `#40` on the default mirror, `github:owner/repo#40` as a
  `Provider-ID`. The parents cache (`issuez-parents 3`) keeps each
  issue's `Provider-ID`s for it, so the lookup loads no issue.

### Changed

- The primary mirror is now the default mirror: `[mirrors] default`
  (`primary`, its old name, is still read and is dropped when `default`
  is written), `mirror add --default` (`--primary` still works), and the
  terminal UI's forge setup says Default. It is needed only with several
  mirrors: the only one is the default without it, and adding the second
  makes the first the default, so issues keep going where they went.
  What the primary decided in a mirror run (whose logins `@mentions` are
  in, where `#n` of an issue not on a forge links, the numbers commit
  messages use without `commitNumbers`, the key `mirror people`
  suggests, `auth login`'s default host) is now the default mirror's,
  which with one mirror is that one. Clones before 0.8.0 don't read
  `default` or `alias`: a `.gitissuez` they share keeps `primary` until
  they update.
- Without push access, your own issues go to `.gitissuez`'s mirror: with
  several, the default, else the one on the remote's forge; with none, the
  remote's forge. Before, a repository with one mirror
  and no primary sent to the remote's forge, which no mirror brings
  back. When none fits, sync and the terminal UI say why: the mirror
  isn't trusted here, or several and no `[mirrors] default`. Sending as
  you with push access follows the same rule.
- Renaming a milestone (`milestone edit --name`, the TUI, MCP, the C API)
  also writes the new name into each issue that links it, in the same
  transaction (renamed and completed at once: right after it), so
  upstream git-native-issue, which only reads that `Milestone` text,
  shows the new name too (format.md §6). A clone that sends through a
  forge renames too: the restatements aren't an edit the forge takes.
- The terminal UI's help (`?`) is a table: one key per line in its own
  column, what it does beside it, a section per view (the forge setup,
  the sync panel and the milestones' filter have their own), notes set
  apart.

### Removed

- `X-Number` is no longer written: an issue's numbers are its forge IDs
  (`Provider-ID`), which the mirrors and imports record anyway, and `#n`
  is the default mirror's number. Gone: `create`/`edit --number`, the MCP
  tools' `number` argument, imports and mirrors giving the remote number,
  the duplicate-number problem and the `number-<n>` guard. `--json`'s and
  the MCP's `number` and the C API's `issuez_issue_info.number` are now
  the default mirror's forge number (null or 0 without one), `show`
  prints `Forges:` in place of `Number:`, and `ISSUEZ_FIELD_NUMBER`
  (Go `Edit.SetNumber`) is refused. `import --no-numbers` is accepted and
  does nothing; its `--json` keeps `x_number` (null) and `number_taken`
  (false). An `X-Number` already in a history stays there: merges and
  purges restate it as before, so clones of every version still write the
  same commits. Issues numbered only by hand or by a host lose their `#n`.

### Fixed

- Mirror references keep their source URL when several mirrors have no
  default. A run selecting only another mirror still translates references
  through the configured default's numbers.
- Push checks with `allow_numbers` reject duplicate host `Provider-ID`
  numbers in one push, and a different host number for an already numbered
  issue, including two assignments in a newly pushed history.
- Imports link an issue's milestone to the open catalog milestone with its
  name, as `--milestone` does, instead of keeping the name only (GitHub,
  Gitea and Forgejo; `git issue import` and mirror runs). A mirror run
  links issues an earlier import left with the name only, once the catalog
  has the milestone (`milestones_linked` in `--json`).
- A milestone changed on a forge moves the catalog link here too; it kept
  the old link, so the change didn't stick and went back out.
- A mirror's first run no longer writes imported text back to the forge:
  a body or comment with CRLF line ends (git keeps LF) counted as changed
  here.
- A mirror keeps assigning people an import knew by their profile's email
  (not a noreply address): the login goes into the mirror state
  (`person`), so the next run doesn't unassign them there. A mirror's
  first run after a `git issue import` finds them in the import's user
  cache (`.git/issue-user-cache.<platform>`), as docs/mirror.md says.
- A mirror leaves a forge's own text as its author wrote it: a comment
  with CRLF line ends on an issue already linked was edited by the next
  run, and a `#n` on a forge other than the default that names no issue
  here was written back there as a link.
- A mirror's dry run says that it can't preview what follows from the
  issues it would import.
- The terminal UI links an issue's copy on a forge instance off the
  default one (`forgejo:git.example.com/acme/app#3`) too.
- `show`, `ls --format full`, `--json` and the MCP tools name a linked
  milestone as it is called now, not by the copy each issue keeps, which
  a rename before 0.8.0 didn't rewrite (reported by Julian Dax, #61). An issue that
  inherits its milestone from its parent shows it too (`show`:
  `Milestone: v1 (inherited)`; JSON and MCP: `effective_milestone`).

## [0.7.1] - 2026-12-03

### Added

- The TUI draws image attachments that a description or comment links
  (`![alt](attachment:<id>)`, the `<img>` tags GitHub writes for pasted
  images, or a GitHub, Codeberg, Forgejo or Gitea image URL whose bytes a
  mirror downloaded) in place, in terminals with the kitty
  graphics protocol (Ghostty, kitty, WezTerm): PNGs, scaled down to the
  width, at most 24 rows tall, clipped when scrolled. Bytes not in the clone
  are fetched in the background. Elsewhere, and for JPEG and WebP, the
  caption names the attachment.
- docs/mirror.md, the site and the README: setting up issuez-sync for
  GitHub and Codeberg from this repository's reference setup, with
  Codeberg's dispatch workflow and a Codeberg-only workflow.
- In an issue in the TUI, `v` selects part of the description or a
  comment, a block (a line, a list item, a heading) at a time: `j` and `k`
  move the selection's end, `o` its other end, and `y` or Enter copies its
  lines as written, a code block with both fences. Past a text's end the
  selection goes on in the next one.
- A right click in the TUI opens a menu of what can be copied there, at
  the mouse: on a line of a description or comment, the line as written,
  the links on it, the whole text, or a selection starting there; on an
  issue's row, card or page, what `C` offers; on the status bar, the
  message.
- The TUI's editor integration (descriptions and comments in flow, in a
  Flow Control terminal) also starts on request: `ctrl+o` in an issue
  sends the description, or a new comment with Activity focused, and in
  the description or comment dialog the text typed so far. Cancelled in
  the editor, text sent from the dialog returns to it. Without an editor
  integration, the status bar says so.

### Fixed

- A comment whose first paragraph spans several lines (a Markdown list,
  say) keeps its line breaks. Its text was rebuilt from git's one-line
  subject, so a rewrite joined them: when a mirror downloaded a comment's
  image and relinked it, sync wrote the joined text back to the forge.
  `show`, the TUI's comments and copy, the C API and the MCP server's
  comment `subject` give the text as written, too.
- mise (`packslip:EuroZig/git-native-issuez`) puts the
  `git-issue-<command>` entry points on `PATH` and the man pages on
  `MANPATH` too, on Linux and macOS: the release's packslip bundle lists
  them. Installed with 0.7.0, mise found `git-issue` and its completions
  only.
- A commit that only adds or removes attachments, with the subject the tool
  writes for it ("Add attachment"), is an update, not a comment: a mirror
  downloading a forge's image no longer posts "Add attachment" back to the
  forge as a comment, and `git issue attach add` without `-m` adds no
  comment. A comment with images that reads like that subject is marked
  `X-Message: comment` and stays one.
- A clone without push access sends to a public primary mirror while
  `.gitissuez` names other mirrors too. Sending, which only ever goes to
  the primary and only with your own issues and comments, ran the mirrors'
  visibility check, which took every other mirror for a possibly private
  source and refused. The check's error now names the private or unchecked
  mirror, or the git remote, instead of "another mirror or the git remote".

## [0.7.0] - 2026-12-03

One `git issue sync` keeps this repository, its git remote and GitHub,
Gitea and Forgejo mirrors the same, both ways, from a clone, cron or CI;
import and export talk to the forges over HTTP themselves, without `gh` or
`gt`; without push access, sync sends your issues and comments through the
forge as you. The on-disk format gains refs and trailers only:
`refs/issuez-mirror/<name>` (a mirror's state, pushed with the issues),
`X-Sent-Commit` and `X-Local-Only` (format.md §2; `Format-Version` stays 1),
which upstream ignores. A repository's own settings can live in a committed
`.gitissuez`. The C API is unchanged, but a C host needs the 0.7.0
`issuez.h` (before 1.0, the header and the library must have the same minor
version). Building the terminal UI no longer fetches known-folders.

### Added

- The terminal UI copies to the clipboard (through the terminal, OSC 52):
  ⧉ on an issue's description and comments copies them as written, a
  click on its `#ID` or a forge link copies that, a click on the status
  bar's message copies the message, and `C` offers the selected issue's
  ID, title, `#id title`, a branch name, description, links and
  `git issue show` command.

- The terminal UI has a light palette next to the dark one and follows
  the terminal's theme, also when it changes while the UI runs (mode
  2031; otherwise the background color, asked again when the terminal
  gets the focus back). In Ghostty, whose light or dark answer can't be
  trusted, the terminal is taken as dark. `P` picks the colors: the
  terminal's, dark or light, kept in `tui.zon` for the next session (in
  an issue `P` is still its parent); `git issue tui --dark` or `--light`
  picks for one session. Colors of the other kind than the terminal's
  bring their own background, so light colors in a dark terminal are
  readable. As in lazygit, the grays (bars, panels, the selected row,
  buttons, muted text) are mixed from the terminal's own background and
  text colors where it tells them and takes 24-bit colors, so they sit on
  any theme.

- `git issue ls --workflow <state>` and `list_issues`' `workflow` list the
  open issues in a workflow state ("what waits in review"); an issue
  without one is in the first. Library: `query.Filter.workflow`.
- Without push access, `git issue sync` sends your own issues, comments,
  edits and reactions to the forge as you (with your token), and the
  repository's mirror brings them in under the same IDs. A refused push
  asks once (`issue.<remote>.send`), in the terminal UI in a dialog
  (`F` shows the answer, Send as you, and changes it);
  what the forge wouldn't take from
  you fails at once, `--local` writes it anyway and forge sync leaves
  that issue alone (`X-Local-Only`, Git sync still carries it); `ls`, `show`, `--json`
  and the terminal UI mark what is waiting; once the remote has the
  mirror's copy, sync takes it in place of the local one. Library:
  `mirror.Sender`, `mirror.delivery`, `MergeOptions.delivery` with the
  `replaced` and `waiting` outcomes, and `Repo.policy`. See
  [docs/mirror.md](docs/mirror.md#without-push-access).

- With push access, sync posts your own new issues and comments, and
  edits of them, to the primary mirror's forge as you before each push,
  so they don't show as the mirror's account there; the push hands the
  mirror the links. On when this clone trusts the primary mirror and you
  saved a token for its forge, outside CI (without one, sync says so, and
  the terminal UI asks for it once a session); `issue.<remote>.send`
  false turns it off. Library: `mirror.sender.asMe`,
  `link`, `Mode.author`, `PushOptions.delivery`. See
  [docs/mirror.md](docs/mirror.md#as-yourself-with-push-access).
- `git config issue.<remote>.send false` sends nothing to the forge as
  you, ever, and asks nothing; `true` sends in place of a refused push
  only. `git issue sync --no-send` and `git issue push --no-send` send
  nothing as you that time (`--no-mirror` leaves sending alone), and
  `git issue sync --dry-run` says what would go ("Would send 1 issue, 2
  comments to acme/app as you"). Library: `mirror.sender.outgoing`
  counts it without asking the forge.

- Import, export, mirror and sync talk to GitHub, Gitea and Forgejo over
  HTTP themselves: `gh` and `gt` are no longer needed. A token comes from
  `--token`, a mirror's `tokenEnv`, `GH_TOKEN` / `GITHUB_TOKEN`,
  `GH_ENTERPRISE_TOKEN`, `GITEA_TOKEN` (Gitea), `FORGEJO_TOKEN` (Forgejo), the one
  `git issue auth login` saved, or git's credential helper; without one,
  `gh` or `gt` are used as before when installed. `issue.transport`
  (`auto`, `http`, `cli`) and `--transport` choose. `git issue auth`
  `login`, `status`, `logout` and `token` manage the saved tokens, kept
  readable by the user only; without `--host` they take the primary
  mirror's host when this clone trusts it, else the remote's. In the TUI,
  whatever wants a token asks for one (an import, sending, a refused
  push, a mirror, posting as you), saves it and runs again; `git issue
  sync --json` says which forge and what for (`sign_in`). See
  [docs/auth.md](docs/auth.md).
- Library: `issuez.import.Http` (the HTTP transport), `import.connect`
  (the transport and forge for a repository, `AnyForge`), and
  `issuez.auth` (`store`, `token.resolve`, `token.verify`, and `login`,
  which checks a token and saves it, for the CLI and the terminal UI).
- `git issue import` from GitHub, Gitea and Forgejo, over HTTP or with
  `gh`/`gt`, with upstream's provider strings (`github:owner/repo`, ...),
  `--state`, `--dry-run`, `--url` and `--token`, and its output, and
  `--remote`, `--no-numbers` and `--json` of its own. It also takes the
  forms `.gitissuez` does, as export, provider sync and the TUI's `I` do:
  another instance before the owner (`forgejo:git.example.com/owner/repo`)
  and the repository's web or git URL (`https://codeberg.org/owner/repo`;
  library: `repo_config.parseAddress`). Without a
  provider it takes the remote's. Re-running adds new comments and follows
  a remote close or reopen. It writes upstream's `Provider-ID` and
  `Provider-Comment-ID`, so either tool re-imports the other's imports
  without duplicates; imported issues keep their remote number (`#12`)
  when it is free here. See [docs/import.md](docs/import.md).
- `git issue export` to GitHub, Gitea and Forgejo, over HTTP or with
  `gh`/`gt`, with upstream's provider strings, `--remote`, `--dry-run`,
  `--cross-platform` and
  record commits: neither tool's export duplicates the other's. A second
  run sends only what changed here, comment edits and deletes and deleted
  issues included; a run that stopped halfway is repaired by the next.
  `--max-writes`, `--json`, a lock, and exit status 75 for cron. See
  [docs/mirror.md](docs/mirror.md).
- In the TUI, `I` imports: the issues of the remote's forge in a picker,
  open ones marked, Enter imports the marked ones in the background.
- Library: `issuez.import`, the source contract (comptime, like the
  backends), GitHub and Gitea REST sources over a transport, the `gh` and
  `gt` transports, and `Importer` with `plan` and `apply`.
  `Original.provider_id` and `provider_comment_id` write the bridge
  trailers; `StateSpec` takes an `Original`; comments report
  `provider_id`, `provider_comment_id` and `exported_commit`.
- Library: `issuez.mirror` with `Exporter` (the push half of a mirror),
  the mirror state in `refs/issuez-mirror/<name>`, and the marker text;
  `import.assertForge` and `FakeForge`; the GitHub and Gitea sources write
  too. `Repo.recordExport` writes upstream's records; `Issue.provider_ids`
  has every Provider-ID, which no longer conflict.

- `git issue sync` keeps this repository, its git remote and several
  forges (GitHub, Gitea, Forgejo) the same, both ways, from a clone, cron
  or CI. The forges, the
  people behind their logins and a few settings go into a committed
  `.gitissuez` ([docs/config.md](docs/config.md)); a mirror runs only once
  this clone trusted its URL. Changes on every forge come in in time order
  (scalars latest-wins, labels and assignees as adds and removes), then
  every forge gets the hub's: comments, priority and workflow state as
  labels, milestones as objects, reactions, sub-issues and blockers
  (Forgejo dependencies), images, `#n` and `@login` rewritten per forge.
  Careful deletes with a mass guard (`--confirm`), a write budget, a lock,
  and exit 75 to try again later. A run syncs the git remote `git issue
  sync` uses before and after (`--no-remote`: none). Each mirror's state
  ref gets one commit per run, none when nothing changed. `--issue` runs
  for one issue (its URL, `<mirror>#<n>` or its ID here), read by its
  number, for an event or webhook. A run lists only what changed on each
  forge since the last one, every issue once a day or with `--full`. See
  [docs/mirror.md](docs/mirror.md).
- A mirror trusts a copy's hidden marker only from its own accounts (now
  or before a token switch, kept in its state); anyone else's marked issue
  or comment is theirs, so nobody can claim one here by copying a marker.
  With a GitHub Actions run's own token (which `/user` refuses) the mirror
  writes as github-actions[bot]. An issue someone sent through a forge from
  their clone (a marker naming a UUID new here) keeps its UUID; a sent
  comment carries `X-Sent-Commit`. Locked conversations are mirrored both
  ways, and new comments on a locked issue wait for the unlock; a comment
  hidden on GitHub is deleted here and on the other forges, and restored
  here when unhidden.
- A mirror runs with a token limited to the repository (for CI). Forgejo's
  can't say which account it is: the mirror takes the one its state
  remembers and learns it from its first write, with nothing to set
  ([docs/auth.md](docs/auth.md#tokens-limited-to-one-repository)).
  Library: `Made.author`, `MadeComment.author`.
- A mirror's copy says in one line who wrote it, where, and where else it
  is, with links: `_Opened by **Ada** on [GitHub #12](…) · also on
  [Codeberg #3](…)_`; Codeberg is named as such. Assignees go to the same
  login on another forge when no `[person]` says otherwise, and a
  `[person]` with logins only (no email) maps them too. A link takes the
  instance from the mirror's `url`, and a comment's copy is rewritten when
  its link changes.
- A mirror's `Provider-ID` names its instance off the default ones
  (`forgejo:git.example.com/owner/repo#12`); one without an instance
  (upstream's) is the forge's default instance, owner and name as written
  (GitHub's ignoring case). `import`, `export` and provider `sync` name a
  repository as upstream does, `--url` for an instance: they write and read
  upstream's IDs without the instance, so neither tool duplicates the
  other's issues, and read a mirror's too. A mirror url spelled otherwise
  lists every issue once and links its copies again.
- Safeguards: a private mirror's issues don't go to a public one unless
  this clone says so (`git config issue.mirror.<name>.allowPublic true`),
  and a git remote that isn't one of the mirrors counts as possibly
  private. Deletes made here count against `mirrors.maxDeletes` like
  those from forges. Forgejo and Gitea, which delete for admins only, get
  the copy closed with a note instead. The mirror state skips keys a
  newer version wrote instead of starting over.
- `git config issue.gh` and `issue.gt` name other programs than the `gh`
  and `gt` on `PATH`.
- `git issue sync` is one command for all of it: merge from the remote
  (the one named, else `issue.remote`, else origin), the mirrors this clone
  trusts, push; `--mirror <name>` picks mirrors, `--no-remote` leaves the
  git remote out, `--no-mirror` the forges (`issue.mirrorOnSync`), with
  `--issue`, `--full`, `--dry-run`, `--confirm`, `--max-writes` and
  `--json`. A sync that runs the mirrors names those not trusted here in
  one note. `y` in the TUI syncs the same way. A plain sync runs the
  trusted mirrors by default only in CI (`CI` set), so a person's token
  never runs one by accident; elsewhere `--mirror <name>`, `--no-remote`
  (`m` in the TUI) or `git config issue.mirrorOnSync true` run them.
  Trusting a mirror only allows its URL. Library:
  `repo_config.mirrorOnSync` takes whether it is CI.
- `git issue mirror` sets the forges up: `add <address>` writes one into
  `.gitissuez` from its web or git URL, `forge:owner/repo` or
  `forge:host/owner/repo` (`--name`, `--primary`, `--forge` for a host it
  doesn't know), trusts it here and says what's next (`auth login` when no
  token is at hand, a dry run, the commit); `remove`; `status`; `trust`,
  which without names lists the URLs and asks on a terminal and takes
  `--all` elsewhere, and `--off` takes trust back; `people`; `link`. An
  unknown mirror's name gets the names there are.
- `--json` prints one JSON object also when a command fails: `sync` its
  own, with `exit_code`, `failed_phase` (`setup` before anything ran),
  `problem`, and in `failures` each mirror that couldn't run (`NotTrusted`,
  a forge's error) or stopped the run; any other command
  `{"exit_code", "problem"}` (docs/json.md).
- `git issue sync github:owner/repo` (and `gitea:`, `forgejo:`, with
  another instance before the owner), upstream's provider sync: a mirror
  with that one forge.
- `.gitissuez`, the repository's own config in git's config syntax: mirrors,
  people, views, and `workflowStates`, `doneStates`, `workDays`,
  `hoursPerDay`, which git config overrides.
- In the TUI, `F` sets up the forges: add one from a git remote or a URL
  (named and trusted here), the primary, trust, removal and the
  `[mirrors]` settings; the people (from the logins the forges saw, or by
  hand) and the `[issue]` settings. Written into `.gitissuez` with its
  comments and order kept (`repo_config.editFile`, `proposeMirror`,
  `settingEdit`, `issueSettingEdit`, `mirror.people.edits`).
- `settings.read` (the TUI, the MCP server, the C library) takes
  `.gitissuez`'s `[issue]` settings under git config's, as the CLI did.
- In the TUI, the sync panel lists the mirrors and `m` runs them; an
  issue's detail lists its URLs on the forges; the repository's views from
  `.gitissuez` show beside your own (⌂), and a view of yours can be shared
  into it (only what differs from the view's defaults, without its tab).
- Library: `issuez.mirror.Mirror` (the hub and its forges), `milestones`,
  `images`, `refs` and `labels`; the forge contract has timelines,
  reactions, relations, milestones, image uploads and downloads and
  editors; `issuez.mirror.sim` is the mirror's property test (`zig build
  mirror-sim`).
- Releases carry a signed [packslip](https://packslip.dev) bundle,
  `packslip.sigstore.json`, and GitHub attestations of the archives:
  `mise use packslip:EuroZig/git-native-issuez` installs and verifies
  git-issue, with its completions. `variant = "minimal"` picks the CLI-only
  flavor.
- In a terminal of the Flow Control editor (`FLOW_TERMINAL` is set), the TUI
  edits descriptions and comments in flow: `flow FILE` opens a file in the git
  directory there, and the dialog waits. Saved and closed, the text is
  written. Closed without saving, or `esc` in the dialog, cancels. When flow
  cannot open it, the text is edited in the dialog as before.
- The shell completions complete `mirror`'s and `auth`'s subcommands, the
  mirrors `.gitissuez` names (`git issue completion --mirrors`) for
  `--mirror` and `mirror`'s arguments, and the values of `--transport` and
  `--forge`.

### Changed

- A done issue is in no workflow state: `show` leaves out the one it was
  closed in, `effective_workflow` (`--json`, MCP) is null for it, and the
  terminal UI shows its state instead, as the C API already did. The
  value stays as written (`workflow`) for when it is reopened. Library:
  `Projection.workflow` is null for done issues.
- The terminal UI's state file (`tui.zon`) and the tokens of `git issue
  auth login` (`credentials.zon`) find the configuration folder with one
  lookup, `issuez.userdir`, so they are always side by side. Building the
  terminal UI no longer fetches known-folders. A relative
  `XDG_CONFIG_HOME`, `HOME` or `LOCALAPPDATA` counts as unset, as the XDG
  spec has it, so neither file is written under the folder a command runs
  in; on Windows without `LOCALAPPDATA`, `%USERPROFILE%\AppData\Local`.

### Fixed

- The shell completions offered `open closed all` for `--workflow` on
  `create` and `edit`; they offer the repository's workflow states now
  (`git issue completion --workflow-states`), and `edit --state` no longer
  offers `all`.
- A description edit dropped the lock, ref, host fields and provenance
  given with it.
- `edit --help` printed `--after` and `--parent` on one line, and the shell
  completions, made from the help, offered no `--parent` for `edit`.

## [0.6.0] - 2026-11-18

Your own order on the board, views of your own, a second sort key in the
TUI, and Markdown rendered in the TUI and `show`. The on-disk format gains
one optional field, `X-Rank` (format.md §3; `Format-Version` stays 1):
upstream keeps it like any `X-` field, and older versions of
git-native-issuez show it among the other fields. A C host needs the 0.6.0
`issuez.h` (before 1.0, the header and the library must have the same
minor version); `issuez_issue_info` gains `rank` at its end. In Zig,
`query.SortKey` and the view's fields gain `rank`, so an exhaustive switch
over either needs a branch for it. Building git-issue now also fetches
markdownz and uucode (and, for the TUI, known-folders); projects that only
use the library fetch none of them.

### Added

- Descriptions and comments rendered as Markdown, with
  [markdownz](https://github.com/StaffinityAI/markdownz)'s markdown-term:
  in the TUI's issue view (`r` shows them as written, and back), and by
  `show` on a terminal, wrapped to its width and styled unless `NO_COLOR`
  is set. Into a pipe or a file, and with `--json`, `show` prints the text
  as written, as before; `--raw` does on a terminal too. `--color always`
  renders and styles into a pipe as well, `--color never` renders without
  styles. An update's field lines (`Priority: high`) stay as written. The
  library and the C API hand out the text as written.
- TUI: now and then, never early in a session and at most once a month, the
  status bar asks for a star on GitHub. With `gh` logged in it stays quiet
  once the project is starred (before a notice, `gh` asks GitHub whether
  it is) and stars it in one click, or with `!` and `Star it`; otherwise
  it opens the project's page. `Never` stops it for good.
- TUI: views of your own. `V`, or `+ View` after the tabs, saves the filter
  and sort of the list, the board, the milestones or the timeline under a
  name and a key of 5 to 0, next to the default views' 1 to 4; the key or
  its tab shows it again, `X` or the `×` on its tab deletes it. The default
  view keeps its own filter and sort meanwhile. Each repository has its
  own (its worktrees share them), kept in the TUI's state file, `tui.zon`.
  `ctrl+t` (or `☰`) saves them under a name as a template, and
  loads or deletes one: a template's views replace a repository's.
- Your own order on the board: `X-Rank`, a new issue field (format.md §3),
  is each issue's key in an order set by hand, merged like any field. The
  board is in that order by default; drag a card to a place in its column
  or in another (a line shows where), or move it with `J` and `K`. Most
  moves write the moved issue alone; how keys are given is in format.md
  §3. New issues come last. The board has its own filter and sort
  now, apart from the list's. The list, sorted by rank, orders rows the
  same way: dragged onto another row, or with `J` and `K`.
- TUI: sort then by a second key. `b`, `→ then by…` in the sort menu, the
  filter bar's `then` or a shift-click on a column title picks the key
  that orders the issues equal in the sort's; `B` reverses it. With one,
  `updated` and `created` count by the local day, so "updated, then by
  priority" orders each day's work. Each group has its name above it, in
  the list on a line of its own and on the board between the cards (not
  in the tree, nor for titles, IDs and ranks, which hardly tie). Sorted
  then by rank, `J`, `K` and drags order by hand within a group, as rank
  can't move an issue out of it. Views of your own keep the second key.
- `create --rank`, `edit --rank`, `--no-rank`, `--before` and `--after`,
  `ls --sort rank`; `rank` in the JSON. MCP: `rank` on `create_issue`,
  `rank`, `before` and `after` on `edit_issue`, `rank` as a sort. Library:
  `issuez.format.rank`, `issuez.order`, `Repo.reorder` and
  `Repo.reorderBeside`. C API: `ISSUEZ_FIELD_RANK`,
  `ISSUEZ_OPT_RANK_BEFORE` / `_AFTER`, `ISSUEZ_SORT_RANK` and `rank` in
  `issuez_issue_info`; Go: `Edit.SetRank`, `RankBefore`, `RankAfter`,
  `Issue.Rank`, `SortRank`. With `Ascending`, `SortRank` is reversed, as
  `SortDueDate` and `SortState` are.

### Fixed

- TUI: a comment of more than one paragraph showed only the text after
  its first; the first paragraph (the commit's subject) shows too.
- `THIRD_PARTY_LICENSES` listed nightwatch in libissuez and the Go module
  since 0.4.0; it is only in the full flavor. It listed zigimg, which
  libvaxis no longer links, since 0.5.0.

### Known limitations

- Two TUIs on one repository (its worktrees too) each write the views
  they have: views saved in one are lost when the other saves its own.
- `edit --before` / `--after` place the issue in the anchor's board
  column, also when the same edit moves it to another workflow state.
- The Windows builds are released but not tested yet.

## [0.5.0] - 2026-11-10

Zig 0.17, and a purge fix. The library API, the C ABI and the on-disk
format are as in 0.4.0, but a C host needs the 0.5.0 `issuez.h`: before
1.0, the header and the library must have the same minor version.

### Changed

- Building needs Zig 0.17 (0.17.1 recommended); Zig 0.16 is no longer
  supported. The TUI, MCP server and watcher dependencies (libvaxis,
  blitzmcp, nightwatch) moved to their Zig 0.17 versions. Projects that
  depend on the library need Zig 0.17 too.

### Fixed

- A Zig call to the header's `issuez_add_attachment`, translated with
  translate-c (`b.addTranslateC`), builds on x86_64 macOS again: the LLVM
  error listed under 0.4.0's known limitations was Zig 0.16's.
- A comment purge that upstream's merge undid, the comment back beside its
  rewrite, could leave an edit of the comment with its text. The next sync
  then rewrote the issue differently from the remote's copy, merged the two
  with a conflict, and pushed a history the push check refuses
  (`invalid_history`, `purged`). Purging now rewrites until nothing changes
  ([docs/format.md](docs/format.md) §10). A push check on 0.4.0 still
  refuses such a history: update the hosts that run one.
- In that state, purging the comment's rewrite recorded the rewrite in the
  tombstone instead of the comment, which the tombstone already had.

## [0.4.0] - 2026-11-08

The library can now be embedded from other languages, through a C API and a Go
binding. Also new: purge, for moderation and legal requests; a push check for
pre-receive hooks; and reactions, locks, issue numbers, several assignees and
import provenance. The Zig library's API changed in many places (see Changed);
the on-disk format only grew.

- C: the `libissuez-*` archives with this release, or `zig build capi`.
- Go: `go get github.com/EuroZig/git-native-issuez-go/issuez`.

### Added

- `zig build link` symlinks a checkout's build (`git-issue`, its entry
  points, completions and man pages) into `~/.local`, or `-Dlink-prefix`,
  so each later `zig build` updates what runs. `zig build unlink` removes
  those symlinks and nothing else.
- Host APIs: exact-tip issue and milestone reads and receipt reloads;
  C/Go prepared attachments for an external LFS store; staged imports
  with inherited options, atomic publication and automatic cleanup.
  `GitProcess.beginImport` exposes staging to Zig callers.
- Text edit preconditions in Zig (`EditSpec.expect_edits`) are checked inside the CAS retry loop,
  so unrelated writes do not cause false text conflicts.
- Attachments in the commit of another write: a new issue's root, a
  comment, a description or comment edit (`CreateSpec.attachments`,
  `EditSpec.attachments`; `Attachments.prepare` and `storeBytes`). In the C API, ADD and REMOVE
  ATTACHMENTS in issue op lists, `ISSUEZ_OPT_EDIT_COMMENT`,
  `ISSUEZ_OPT_ATTACHMENT_STORE` (a host keeps the bytes),
  and `issuez_issue_attachment_count`/`_at`;
  in Go, `Edit.AddAttachment`, `RemoveAttachment`, `EditComment`,
  `WithAttachmentStore` and `Issue.Attachments`.
- `X-Author-Id: <uuid>` (format.md §2): an actor's `user_id` goes on every
  commit it writes, and comes back as the author's `user_id` on issues,
  comments, timeline entries and receipts (Go `Person.UserID`). Hosts map
  authors by it, not by an email that may change. The push check refuses
  an `X-Author-Id` that isn't the pusher's under its author policy
  (`ISSUEZ_OPT_PUSHER_USER_ID`, the pusher's `user_id`, Go
  `PushPolicy.PusherUserIDs`).
- Go: end-to-end tests (`bindings/go/issuez/e2e`, build tag `e2e`) of the
  binding as a host uses it, against the CLI as clients do: indexing
  pushes, a pre-receive hook in Go, numbers, purges, attachments,
  concurrent writes and upstream's issues.
  `zig build test-go-e2e` runs them, `zig build test-bindings` every C API
  and Go test.
- Go: fuzz tests for `ParseOID`, `Snapshot.UnmarshalBinary` and
  validating an `Edit`, run by `zig build fuzz-go [-Dfuzz-time=60s]`. The build
  tag `issuez_debug` links an archive that counts its allocations, so they
  also check for leaks. `zig build test-go` runs their seeds that way and
  fails under 95% statement coverage.
- Go: `SetDefaultLogger` with `LogLevel` and `LogEvent`, `WithCacheIssues`, and
  the problem kinds it didn't name yet.
- `WriteOptions.dry_run`: a write runs every check, guards included (closed
  ancestor, open sub-issues, cycles, numbers taken, closed milestones), and
  writes nothing.
- Issues and milestones can be created closed (or in any state, with
  `Fixed-By`, `Release`, `Reason`) and completed or retired, on their
  root commit: imports bring them that way. `CreateSpec.state`,
  milestone `CreateSpec.status`; in the C API `SET STATE` and
  `SET MILESTONE_STATUS` on create.
- MCP: `react_issue` (an emoji on an issue or a comment, or taking it
  back); `create_issue`, `edit_issue` and `comment_issue` take a host's
  `fields` and import provenance (`original_author`, `original_id`);
  `show_issue` reports reactions, provenance and purged comments. Purging
  stays out of the MCP server on purpose.
- TUI: the detail view shows the number, a lock and its reason, the ref,
  where an imported issue or comment came from, every assignee, reactions
  and purged comments.
- C API: cancelling a call kills a git request that is running within about
  50 ms; a repo handle keeps issues loaded by tip (`ISSUEZ_OPT_CACHE_ISSUES`),
  so queries load only issues that changed; `issuez_write_retries` reports
  the write's CAS retries (`Receipt.retries` in the library).
- Push check, for a host's pre-receive hook ([docs/format.md](docs/format.md)
  §11): `git issue push-check [--authors any|warn|enforce] [--pusher-email
  <email>]... [--pusher-id <uuid>]... [--allow-numbers] [--allow-purge]` reads
  the hook's input and
  refuses non-fast-forwards, deletes, local-only refs, histories that fail
  `fsck` or have another `Format-Version`, client numbers, other people's
  commits (by policy), tombstones without leave to purge and attachment
  refs that aren't derived commits of their issue, purged text under any
  UUID (a tombstone's purged comments and purged issue roots) and an
  `X-Rewritten-From` that names a commit of the history; it reports issues
  without a number and commits to locked issues. Sync merges are checked
  within a budget (`Policy.max_merge_work`), past which none is exempt.
  One update per line on stdin. Reads git's quarantine and writes nothing.
  `PushCheck(B)` in the library, `issuez_push_check` with
  `ISSUEZ_OPT_ALLOW_PURGE` in the C API, `Repo.PushCheck` in the Go
  binding.
- Purge, for moderation and legal requests ([docs/format.md](docs/format.md)
  §10): `git issue purge <id> [--comment <id>] [--reason <text>] --yes`
  removes an issue, or one comment's text, attachments and origin, from
  history. A comment purge rewrites the issue deterministically from that
  commit on (`X-Purged`, `X-Rewritten-From`), so every clone gets the same
  commits; an `X-Rewritten-From` naming a commit still in the history is
  ignored. A tombstone, `refs/issuez-purged/<uuid>` (an issue's names its
  root, `X-Purged-Root`), syncs with the
  issues; merge and push apply it and replace or delete the remote's copy
  with the one push that isn't a fast-forward, leased on what was fetched.
  `purged` per comment in `--json`; `Purge(B)` in the library, the backend
  op `pushLeased`, `issuez_purge_issue`/`_comment` in the C API,
  `PurgeIssue`/`PurgeComment` in the Go binding.
- Reactions: `git issue react <id> <emoji> [--on <comment>] [--undo]`,
  event commits with `X-Event: reaction` and `X-Reaction: +<emoji>` or
  `-<emoji>`, per (target, emoji, author) merged like a set member
  ([docs/format.md](docs/format.md) §5); `reactions` in `--json`,
  `Repo.react` and `Issue.reactions` in the library. Reacting the same
  way twice writes nothing.
- Host fields and import provenance ([docs/format.md](docs/format.md) §2):
  `X-` keys the format doesn't use are fields of a host's own
  (`X-Forgejo-Project`), and `X-Original-Author` / `X-Original-Id` say
  where imported text came from, per commit; a commit that only sets host
  fields reads as an update. `create`/`edit --field
  KEY=VALUE`, `--original-author`, `--original-id` (also on `comment`);
  `original_author`/`original_id` in `show --json`; `CreateSpec.extra`,
  `EditSpec.extra`, `.original` on create, edit and comment specs.
- Locks and refs: `X-Locked` with `X-Lock-Reason` (information for hosts,
  which decide who may still comment) and `X-Ref`, the branch or tag an
  issue is about, a name `git check-ref-format --allow-onelevel` takes
  ([docs/format.md](docs/format.md) §3). `edit --lock`,
  `--lock-reason`, `--unlock`, `--ref`; `locked`, `lock_reason` and `ref`
  in `--json` and the MCP server; `EditSpec.locked`, `.lock_reason`, `.ref`.
- Issue numbers: `X-Number` ([docs/format.md](docs/format.md) §3), the
  issue's number in its host, written once and unique in a clone
  (`NumberAlreadySet`, `NumberTaken`, guarded by
  `refs/issuez-guard/number-<n>`). `#12` names an issue wherever an ID is
  taken, through the parents cache (now version 2, with each issue's
  number). `create`/`edit --number`, `number` in `--json` and the MCP
  server, `show` prints it, `ls --problems` reports duplicates from
  other clones (`duplicate_number`).
- Several assignees: `X-Assignees` ([docs/format.md](docs/format.md) §3),
  written beside `Assignee` (the first) only when there are two or more,
  so one assignee stays format 1 as it is; upstream's own `Assignee` edit
  sets them to that one. After concurrent edits `Assignee` is the newest
  one still assigned, else the first. `create`/`edit --add-assignee`, `edit
  --unassign`, `assignees` in `--json` and the MCP server, `ls -a`
  matching anyone assigned; `CreateSpec.assignees`,
  `EditSpec.set_assignees`/`add_assignees`/`remove_assignees` and
  `Extensions.assignees` in the library.
- A comment, a state change and field edits in one commit:
  `edit -c <text>`, `edit --state <value>` (with `--fixed-by`, `--release`,
  `--reason`), `state`/`close`/`reopen -c <text>`, and `comment` on the MCP
  server's `edit_issue` and `set_issue_state`. The commit's text is the
  comment, marked `X-Message: comment` so it reads as one beside the fields
  ([docs/format.md](docs/format.md) §2); upstream shows it as text with
  one more trailer line. `EditSpec.state`, `.fixed_by`, `.release`,
  `.reason` and `.comment` in the library.
- Every version of the description and of each comment: `show --history`,
  `description_history` and per-comment `history` in `show --json`, and
  `Issue.description_history` / `Comment.history` in the library.
- What each commit changed, typed: `changes` per comment and
  `created_changes` in `show --json` (`set`, `clear`, `add`, `remove`, with
  the values as written), `Comment.changes`, `Issue.created_changes` and
  `Issue.steps` (every commit after the root, events included) in the
  library; the C API's timeline entries and write receipts carry them.
- `libissuez-<version>-<platform>.tar.gz` in each release: the C library, its
  header and its API description, for macOS and Linux (glibc and musl).
- `issuez.version`, the version of the Zig library. The C API's
  `issuez_version()` and Go's `Version()` report it, like `git issue version`
  and the MCP server: `0.4.0-12-ga3e21cfa` built from a checkout past the tag.
  The header's `ISSUEZ_VERSION_*` follow `build.zig.zon`.
- `THIRD_PARTY_LICENSES` in every release archive, with the notices of the code
  they link.
- A C API for embedding the library in other languages: `zig build capi`
  builds `libissuez.a` with `issuez.h`, both generated from one description
  (`src/capi/api.zig`), and `docs/issuez-api.json` for binding generators.
  Op lists instead of builders, typed problems that point at the op they
  came from, cancel tokens, a thread-safe repo with a pool of git sessions
  (a call in flight keeps it open). An actor or committer git can't sign
  with is refused.
  An issue's and a milestone's single values come as one record
  (`issuez_issue_info_of`, `issuez_milestone_info_of`) that grows only at
  the end; lists and lookups have their own calls.
- A Go binding, `bindings/go` (cgo, Go 1.26): results copied into Go
  values, contexts for cancellation, `issuez.Edit` and `issuez.Query`
  values for writes and queries. `zig build go-libs`, `test-go`. Each release
  writes `github.com/EuroZig/git-native-issuez-go`, the binding with the
  archives in the module, so `go get` is all it takes. It also tags the module
  here as `bindings/go/vX.Y.Z`, which links the release's `libissuez` archive
  through `CGO_LDFLAGS` (see its README).
- `GitProcess.OpenOptions.git`: the git binary to run.
- Go: `RefPrefixes`, `IsRef` and `RefSpecs`, the library's ref namespaces
  and forced refspecs for mirrors, so hosts don't restate them.
- Go: `WithEnvOverrides`, variables on top of the process environment
  (`WithEnv` replaces it), so a host forces its own without copying
  `os.Environ()`.
- Go: `UserMessage(err)`, the message of a write refused for a rule the
  user can act on (an invalid value, a limit, a guard), for hosts to show.
- Go: `Repo.ResolveNumber(n)`, the issue numbered n.
- Go: `StateOpen` and `StateClosed` for `Edit.SetState`.
- Go: `Issue.Edits` and `Comment.Edits`, how often the description and a
  comment were edited, without `LoadHistory`: a version for a host's
  optimistic locking that doesn't need every text copied.
- Go: `Revision.Previous`, the text an edit replaced, for notifications
  that show both.
- `issuez_issue_load_since`: timeline entries say whether their commit is
  new since a tip a host saw (`issuez_entry.is_new`), by reachability, so
  commits merged in from a clone count even when they sort before it; a
  tip outside the history (a purge rewrote it) sets
  `issuez_issue_info.rewritten`. In Go, the load option `Since(tip)`,
  `Entry.New`, `Issue.Rewritten` and `Issue.NewEntries`.
- `issuez_repo_limit` (Go `Repo.Limit`), a limit's effective value, so a
  host checks sizes against the library's limits without restating them;
  Go `WithRetries`, the write retry budget (limit `cas_retries`).
  `ISSUEZ_E_CONTENDED` (Go `CodeContended`) is documented as final.
- Go: `Pool`, open repositories kept per key for hosts that serve many:
  shared by concurrent calls, the least recently used idle ones closed
  past a bound, dropped when a repository moves, `Forget` and `Close`.
- C API: `issuez_push_verdict.entry_count`, how many timeline entries
  `issuez_push_verdict_entry_at` has; `commit_count` counts commits.
- An attachment says the comment it belongs to and when it was added
  (`issuez_attachment.comment`, `at`; Go `Attachment.Comment`, `At`): the
  comment that added it or that its edit edits; none for the
  description's.
- `ISSUEZ_OPT_EXPECT_EDITS` (Go `Edit.ExpectEdits`): an update that edits
  the description or a comment fails with `VERSION_MISMATCH` unless that
  text was edited exactly so often, a form's version of the text that
  other changes to the issue don't touch.
- Milestones say when they were last changed, when their status was
  set (a completed one's closing time) and who created them
  (`updated`, `status_changed` and `author` of `issuez_milestone_info`; Go `Milestone.Updated`, `StatusChanged`,
  `Author`; in the library `Milestone.updated`, `status_changed`,
  `author`, `author_id`).
- Purge results list the attachments the purge took out of history
  (`issuez_purge_result_attachment_count`/`_at`, Go
  `PurgeResult.RemovedAttachments`), for hosts that keep the bytes.
- Push verdicts carry what a host's permission rules need without
  loading the issue: who opened it (`issuez_push_verdict.issue_author`,
  Go `PushVerdict.IssueAuthor`) and the attachments the new commits add
  with their LFS pointers (`attachment_count`,
  `issuez_push_verdict_attachment_at`; Go `PushVerdict.Attachments`).
  Go timeline entries name the author of the comment they add or touch
  (`Entry.CommentAuthor`).
- `Repo.dropAll`: every ref of the library's deleted in one transaction, to undo an
  import into a repository that had none.
- `Repo.adoptFrom`: a repository takes every issue, milestone,
  attachment and tombstone ref of another in one transaction. An import
  written into a scratch repository that uses this one's objects lands
  at once or not at all.
- C API: op helpers for every target the op lists take; new are
  `issuez_set_ref`, `issuez_clear_ref`, `issuez_set_locked`,
  `issuez_add_attachment`, `issuez_remove_attachment`,
  `issuez_set_original_author`, `issuez_set_original_id`,
  `issuez_edit_comment`, `issuez_expect_edits`, the query helpers
  `issuez_q_deleted`, `_workflow_state`, `_no_labels`, `_author`,
  `_priority`, `_milestone`, `_parent`, `_blocked`, `_updated`, `_text`,
  `_order`, and the open options `issuez_opt_env`,
  `_done_state`, `_workflow_state`, `_exclusive_scope`, `_extra_prefix`,
  `_timeout_local_ms`, `_limit`, `_cache_issues`, `_attachment_store`.
- Across issues, for pickers, filters and lists: the labels in use with
  counts, the people the history knows (authors and assignees), and the
  shortest unique ID prefixes. In the library `query.labelCounts`,
  `query.people`, `query.shortIds`.
- Writing the settings: `settings.write` (done and workflow states into
  git config, checked).
- `issuez_repo_set_logger` (Go `Repo.SetLogger`): a repo's own logger
  for its calls, in place of the process-wide one, so a host serving many
  repositories, or tests running side by side, can tell their events
  apart.
- Setting a remote up for issues is the library's (`remote.default`,
  `remote.configure`), not the CLI's; `git issue init` calls it.
- Fsck is the library's (`fsck.Fsck(B).run`, a report of events with
  `describe`); `git issue fsck` renders it with the same output. In the
  C API `issuez_fsck` with its report, in Go `Repo.Fsck`: they write nothing,
  and leave the bytes alone when the host keeps them (`check_bytes`).
- `Repo.open(arena, backend)` and `Repo.fromSettings(backend, settings)`: a
  repo with git config's issue settings applied (`Repo.settings`),
  refusing an invalid `issue.doneStates` (`error.InvalidDoneStates`).
  The CLI, MCP server and TUI use them in place of reading and applying
  the settings themselves.
- `Repo.update(arena, id, Update, WriteOptions)`: one entry for every
  write to an issue (fields, comments, description and comment edits,
  comment deletes and restores, soft deletes, reactions), routed to the
  commit it takes, with a `Receipt` (tip, wrote, retries, kind) in place
  of the `retries` and `skipped` pointer fields. The C API's update goes
  through it.
- C API: comment deletes and restores and reactions are update ops too
  (`ISSUEZ_OPT_DELETE_COMMENT`, `ISSUEZ_OPT_RESTORE_COMMENT`,
  `ISSUEZ_FIELD_REACTIONS` ADD and REMOVE with
  `ISSUEZ_OPT_REACTION_TARGET`; helpers `issuez_delete_comment`,
  `issuez_restore_comment`, `issuez_add_reaction`,
  `issuez_remove_reaction`, `issuez_reaction_target`), so every write
  to an issue goes through `issuez_issue_update`. Go `Edit.DeleteComment`,
  `Edit.RestoreComment`, `Edit.React`.
- `issuez.Store(B)`: a live view of a repository (every issue and
  milestone with the projection, `Snapshot.find`, `resolve`,
  `milestoneName`), whose `refresh` reloads only the issues whose refs
  moved and says what changed. The TUI's store is built on it, so a
  change elsewhere no longer reloads every issue.
- `issuez.view`: an issue as front ends show it, worked out once: its
  closure (who closed it, when), timeline entries with their comment and
  per-field typed changes, and each attachment's comment. The C API reads
  it instead of its own copies.
- Writes say what they refused: `errors.Diagnostics` (on `Repo`, or per
  call in `WriteOptions`) collects the error with the field's trailer
  key, the value and the limit. The C API's problems carry that key and
  value instead of a field guessed from the error.
- `issuez.open(B, arena, backend)` and `issuez.Handle(B)`: one entry to
  the library, a repository opened with its settings and every part over
  it (`milestones`, `sync`, `attachments`, `purge`, `pushCheck`, `fsck`,
  `store`, `configureRemote`). `Sync.fromRepo` keeps a repo's settings.
- `closed` in issue JSON (`ls`, `show`, `tree`, `search --json`,
  MCP issues): who closed a done issue, when, and
  the commit (`issuez.view.closure`); `null` while it is open.
- TUI: `M` lists the open milestones with their progress and filters the
  list and board by the one chosen (or by none).
- `git issue merge`, `push` and `sync` (and `Sync` in the library) take a
  URL or path instead of a remote's name: fetch and push go there, its
  refs under `refs/issuez-sync/url-<hash>/`. Only `github:`, `gitlab:`,
  `gitea:` and `forgejo:` targets are upstream's bridges.
- `examples/c/quickstart.c`, the C API's quickstart: `zig build
  example-c-quickstart`; `test-capi` runs it too.
- Go: every enum has a `String` method, its value's name in snake case
  (`PushFastForward` prints `fast_forward`, `PriorityNone` `none`), generated
  by `internal/enumgen` (`go generate`).
- Go: `Repo.All(ctx, q)`, an `iter.Seq2[*Issue, error]` over every page
  of a query: `for issue, err := range repo.All(ctx, q)`.

### Changed

- Faster on ReleaseSafe builds, which is what releases are: short lists no
  longer pay for `std.mem.sort`'s 512-item cache, which took half the time of
  `git issue ls -a` over 10 000 issues (1.18 s to 0.55 s).
- On macOS, `GitProcess` runs the real git rather than `/usr/bin/git`, which
  spends about 5 ms finding it on every run. Only when that stub is what's
  first on `PATH` and no other git was asked for.
- `git issue version` and `git issue help` no longer run git.
- `zig build test` and `ci` split `capi-zig`, `cli_git`, `interop` and
  `backend_git` into parallel runs, and `ci` runs upstream's suite and the Go
  tests alongside everything else: their output now only shows on a failure.
  `zig build test-upstream-suite` alone still prints its report.
- `zig build test-perf` and `ci` time both flavors, each fully ReleaseSafe. It
  used to time the CLI-only flavor with the library built for `-Doptimize`.
- Built from a git checkout, `git issue version` names the commit:
  `0.3.0-12-ga3e21cfa` twelve commits after v0.3.0, with `-dirty` for
  uncommitted changes. Release builds print just the version.
- Library writes take an issue's UUID where they took its ref name
  (`edit`, `comment`, `setState`, `setDeleted`, `commentEvent`,
  attachments), and `Repo.find` loads an issue by UUID; callers stop
  building `refs/issues/<uuid>` themselves.
- Write specs take dates as `format.fields.Date`: `CreateSpec.start_date`/
  `due_date` and the milestone `CreateSpec.due`, and `.{ .set = date }`
  or `.clear` (`EditSpec.DateEdit`) in `EditSpec` and the milestone
  `EditSpec.due`. `""` no longer clears a date. `Date.isValid`.
- Write specs take assignees as `format.fields.Assignee` (`.byEmail(e)`, or
  `.{ .uuid, .email }` for a host user): `CreateSpec.assignees`,
  `EditSpec.set_assignees` and `add_assignees`; `remove_assignees` are
  emails. `CreateSpec.assignee` and `EditSpec.assignee` are gone:
  `set_assignees = &.{}` unassigns everyone.
- The milestone of a write is one field, `CreateSpec.milestone`/
  `EditSpec.milestone: ?MilestoneEdit`: a text and a link (`keep`,
  `.id`, `pin`, `inherit`, `none`), with `.named(text)` and `.linked(id)`.
  It replaces `milestone`, `milestone_id` and `milestone_mode`;
  `Catalog.Choice.edit()` gives one from a name.
- One way to clear a field in `EditSpec`: `.clear`. `parent`, `workflow`
  and `ref` are `Edit([]const u8)` like the dates, estimate and priority;
  `.fromInput(text)` reads empty input as `.clear`. `""` no longer clears them.
- `Repo` holds only `backend`, `limits` and `settings`: `done_states` and
  `workflow_states` are `doneStates()` and `workflowStates()` (from the
  settings), and the per-call `retries`, `skipped` and `listing` moved to
  the internal `call`; pass `WriteOptions` and read the `Receipt`.
  `Settings.apply` is gone.
- Every issue write returns a `Receipt` (tip, wrote, retries, kind, and an
  edit's `changes`): `comment`, `setState`, `setDeleted` and `commentEvent`
  are shorthands for `update`, and `edit` for one edit commit. `EditResult`
  and `editDescription` (use `edit` with `.description`) are gone.
- `Repo.Created.id` and `Catalog.Created.id` are the full UUID as a
  string, what `find`, `resolve` and every write take (was a `Uuid`:
  drop `.slice()`). `issuez.shortId` gives the 7-character form (was
  `id.short()`).
- The root re-exports the types callers name most (`issuez.GitProcess`,
  `GitSim`, `Oid`, `Issue`, `IssueRef`, the write specs, `Update`,
  `Receipt`, `WriteOptions`, `Created`, `Edit`, `CommentEvent`).
  `CommentEvent` and the issue `Created` moved out of `Repo(B)`:
  `issuez.CommentEvent`, not `Repo(B).CommentEvent`. The quickstart and
  README start from `issuez.open`.
- `Oid.hexAlloc(gpa)` for the hex in memory; `MilestoneEdit.of`/`parts`
  are `fromParts`/`toParts`, and `Edit(T).input` is `fromInput`.
- `Sync.sync` and `Sync.push` take their `PushOptions` (`.{}` for none);
  `syncWith` and `pushWith` are gone.
- `Repo.check` takes `CheckOptions{ .root_keys }` (`checkWith` is gone).
  Every part comes from a repo the same way: `Catalog.fromRepo` (was
  `of`), as `Sync` and `Attachments`. `appendWith` is `appendIssue`,
  beside `appendMilestone`.
- `Repo.Error` is the union of named area sets, `ReadError`,
  `FormatError`, `GuardError`, `RaceError` and `AttachmentError`, so a
  `switch` can handle an area at once. Reads (`load`, `find`, `loadAll`,
  `loadPage`, `refs`, `resolve`, ...) return `LoadError`, without the write
  errors.
- `Issue` is flat: the extension fields (`parent`, `blocked_by`,
  `assignees`, `number`, `due_date`, `milestone_id`, ...) sit on it
  instead of under `issue.ext` (`issue.extensions()` gives them as one
  `Extensions` value), and `priority` and `milestone` are typed fields
  (`priority()` is gone; `field("Priority")` keeps the text).
  `Extensions.invalid` is `invalid_fields`.
- Library plumbing used only in its own file is private: `FixedMessage`,
  `Catalog.projection`, `errors.hasGitDetail`, `settings.parse`,
  `parseDoneStates`, `parseWorkflowStates` and `checkWorkflowState` (use
  `Settings.checkWorkflow`), and `trailers.parseLines`.
  `Sync.mergeCommitForTest` is gone.
- `RacingSim`, a test backend, moved out of `engine` (and so out of the
  public API) into `src/engine/racing_sim.zig`, which only tests import.
- `Repo.setDeleted(arena, id, .{ .deleted = false })` takes a
  `DeleteSpec` instead of a positional `deleted` flag, and
  `commentEvent(arena, id, .{ .target, .event, .text })` a
  `CommentEventSpec` instead of three positional values; `LifecycleSpec`
  is no longer public.
- `Repo.loadPage` takes `PageOptions{ .after, .limit }`, `checkCommits`
  takes `CheckOptions` like `check`, `refs` returns `[]const IssueRef`
  (so does `Catalog.refs`), and `milestoneInfo` returns `LoadError`.
- Library plumbing that sibling parts need stays `pub` (Zig has no
  package-private declarations), but says so: its doc starts with
  "Internal:" (`refFor`, `Repo.appendIssue`, `writeCommit`, `identity`,
  `readGuardRef`, the attachment derivation, purge's
  `readAt`/`rewrite`/`apply`/`unionOf`, ...), and `root.zig` states the
  rule. `readGuardRef` is a `Repo` method instead of taking `backend:
  anytype`, and `Guarded.ops` is private.
- Backends: `fetch` and `push` take `contract.FetchOptions{ .prune }`
  and `contract.PushOptions{ .atomic }` instead of a positional flag; a
  custom backend changes its signatures to match.
- Backends: one `contract.ConfigEntry` (GitProcess's and GitSim's are
  aliases), and the contract lists the optional `configList`;
  `settings.fromConfig` takes `[]const contract.ConfigEntry` instead of
  `anytype`.
- `Sync.pushFetched` is gone: `push(arena, remote, .{ .fetch = false })`
  right after a `merge` (`PushOptions.fetch`, as `MergeOptions.fetch`).
- `Attachments(B).derivedRefName` is `attachments.refName` at module
  level, like `purge.refName`.
- Problems print with `{f}`: `Repo(B).Problem` and `projection.Problem` have
  `format` (was `describeProblem` and `Problem.describe(arena)`), and
  `AttachmentProblem.Kind.text()` gives a problem kind's text.
- `Catalog.resolve` tells a retired milestone's name apart
  (`.retired_name`); `lookup`, its twin, and `editDescription` (use
  `edit(.{ .description })`) are gone.
- `changes.RefState.read` and `settings.read` take `comptime B: type` and
  `backend: *B` (as `issuez.open`) instead of `backend: anytype`, and name
  their error sets.
- `changes.Diff.empty()` is `isEmpty()`: `.empty` names an empty value in
  Zig, not a check.
- `attachments.Entry` and `Availability` are module-level (were
  `Attachments(B).Entry`).
- `Projection`'s query methods take `*const Projection` (it is large),
  and `Projection.empty` is the projection over no issues.
- `format.fields.MilestoneMode.of(written, .{ .has_id, .has_parent })`
  and `format.trailers.textLines(arena, body, .{ .has_title })` take an
  options struct instead of positional flags.
- `schedule` takes the projection by `*const` (`summarize`, `isStarted`,
  `spans`, `milestoneSpan`, `warnings`) and `Dates.of` the issue by
  `*const`; `spans` takes one `?schedule.Overlay{ .context, .dates }`
  instead of a function and a context.
- `sync.defaultRemote(B, arena, backend)` is generic over the backend
  type with a named error set (`B.Error || error{UnknownIssueRemote}`);
  `sync.chooseRemote(names, configured)` picks among remotes already
  read.
- `local_time.parseTzif` names its error set (`Allocator.Error ||
  error{Malformed}`); `format.dates.resolve` is gone, `dates.parse`
  gives the typed `Date`; `Repo.editBatchWith` is marked Internal (the
  milestone catalog's hook into `editBatch`).
- Every write takes `WriteOptions` as its last argument: `Repo.create`,
  `comment`, `setState`, `setDeleted`, `commentEvent`, `edit` and
  `editBatch`; `Catalog.create`, `edit` and `editBatch`; `Attachments.add`,
  `remove` and `rename` (`.{}` for none). An author ID stamps every commit a
  write makes, a batch's too; a dry run checks everything and writes nothing:
  `editBatch` updates no ref, `add` stores no bytes.

### Fixed

- The terminal UI redraws when the terminal is resized.
- Push and sync failed when the remote's ref moved while it received the
  push (`[remote rejected] (atomic transaction failed)`, "cannot lock
  ref"): a host writing an issue as a client pushed it. That is the
  remote moving, like a non-fast-forward: merge and push again.
- An edit that added and removed labels checked the label limit before the
  removals, so a full issue couldn't swap one label for another.
- A derived `refs/attachments/<uuid>` whose `X-Issue-Tip` left the issue's
  history (after `quarantine --accept-remote`) is regenerated before a
  push, so it never names a tip the remote doesn't have.
- A write that restates labels, assignees or blockers in another order
  is no change: it keeps the order the issue has and writes nothing. It
  wrote a commit that only reordered them. Documented: an update that
  states values the issue has writes nothing, so a host can state the
  whole state it wants.
- zsh completion offered no subcommands for `git issue attach`: the
  apostrophe in "attachment's" left `_arguments`' list unparsed.

### Known limitations

- Zig 0.16 can't compile a call to the header's `issuez_add_attachment`
  through `@cImport` on x86_64 macOS (LLVM: "Intrinsic has incorrect
  argument type!"). Build that op by hand there, as
  `test/capi_zig/helpers_test.zig` does; C and Go callers aren't affected.

## [0.3.0] - 2026-11-05

### Added
- The terminal UI's milestones view (`3`): every milestone with a progress
  bar, open, done and blocked counts, the due date and how far off it is,
  and its health (on track, at risk, overdue). Sorted by due date, name,
  progress, open work, health or creation, scoped to open, completed,
  retired or all, filtered with `is:overdue`, `is:at-risk`, `is:empty`,
  `due:<date` and words. Milestones are created, renamed, given a due date,
  completed (after saying what is still open), retired and reopened there.
- One milestone's issues, or those in none: moved to another milestone with
  a menu, `[` and `]`, several at once with marks, or dragged between two
  panes; created in it with the form or one title after another. Moving an
  issue that inherits its milestone asks whether alone or with its parent.
  `+` (or the "Add issues" button) brings existing issues in: a list of
  everything elsewhere to search as you type, Tab marks several. `m` (or
  "Move to…") moves the selected or marked issues out the same way.
- An issue's detail view adds existing issues as sub-issues: `A` (or the
  "+ Existing" button, or the row under the sub-issues) opens the same
  list to search, Tab marks several, and they move under it in one write.
  Its ancestors and current sub-issues aren't offered; `a` still creates
  a new one.
- The timeline (`4`): milestones, issues and blockers over the days, by
  day, week or month, with what doesn't fit marked. Its edit mode stages
  moves, new dates, estimates, milestones and blockers, by key or by
  dragging, with undo; `ctrl+s` writes them all at once, and leaving the
  view asks to apply or discard them. Changes made elsewhere meanwhile are
  marked, to keep or drop.
- Syncing from the TUI: a badge with what is unpushed, quarantined and in
  conflict for the remote; `y` syncs in the background (fetch, merge,
  push) with progress in the status line; `Y` opens a panel listing them,
  resolving quarantines (`a` accepts the remote's version, `l` keeps
  ours) and opening conflicting fields. `↑` and `!` mark issues in the
  list, board and detail view, and `is:unpushed` / `is:quarantined`
  filter them.
  `git config issue.remote` picks the remote and `issue.autoSync`
  fetches and merges every so many minutes, never pushing. git never
  prompts on the TUI's terminal: it runs without one, ssh in batch mode
  unless you set your own ssh command. With OpenSSH 8.4 or later, outside
  Windows, syncs share one ssh connection for 5 minutes through a socket
  in a private directory, so the fetch, the push and the next syncs pay
  the handshake once; a push right after a fetch doesn't fetch again.
  Quitting during a sync stops it.
- Dates take `today`, `tomorrow`, `+3d`, `-1w`, `+2m`, `fri`, `eom` and
  `eow` besides `YYYY-MM-DD`: in the TUI, which shows the date they mean
  as they are typed, in `--start` and `--due` (issues and milestones), and
  in the MCP tools' `start` and `due`. "Today" is the local date, from
  `TZ` or `/etc/localtime`. What is written is always `YYYY-MM-DD`.
- `git config issue.workDays` and `issue.hoursPerDay`: which days count in
  a schedule, and how long an estimate's day is.
- Library: sync progress phases, `Sync.unpushed` and `Sync.counts`,
  `sync.defaultRemote` (`UnknownIssueRemote` when `issue.remote` names
  no remote), and the `issue.autoSync` setting.
- Library: `format.dates` parses dates as people type them, relative to
  a given today (`dates.resolve` gives `YYYY-MM-DD`); `local_time` reads
  the local time zone (`TZ`, `/etc/localtime`) without libc; `Date` has
  `addMonths`, `endOfMonth` and `daysInMonth`.
- Library: `GitProcess.OpenOptions.no_terminal` runs git without a
  controlling terminal (a session of its own on POSIX, no console on
  Windows); stopping such a call stops its whole process group.
- Library: `Repo.editBatch` and `Catalog.editBatch` write several issues'
  edits, and milestones' due dates, in one ref transaction, checking the
  rules (parents, depth, blockers, milestones) on the issues as the batch
  leaves them; `Catalog.editBatch` returns the milestones' new tips too.
  `schedule` summarizes milestones, rates their health (in the caller's
  time zone), and turns dates and estimates into timeline spans with
  their warnings; `fields.Date` counts days and `fields.WorkDays` working
  days.

### Changed
- Library: `settings.parse(arena, done, workflow)` is now
  `settings.parse(arena, raw)`, taking every raw `issue.*` value at once.
- The TUI's milestone menu links by milestone ID, so two milestones of one
  name are no longer refused, and offers inheriting from the parent.
- `install.sh` is a quarter of its size: download, check against
  `SHA256SUMS`, unpack, and write `update-git-native-issuez`. `--uninstall`
  stays. Gone: the sudo handling (pipe it into `sudo sh` for a system
  prefix), the downgrade and reinstall guards, and the wget and openssl
  fallbacks (it needs `curl`, and `sha256sum` or `shasum`).

### Fixed
- Timeline draft conflicts on milestones can be kept with `r` or dropped
  with `X`; applying selects the stale milestone without losing other edits.
- The TUI refreshes its sync badge and filters when the CLI or another TUI
  changes sync records, including pushes that leave every issue tip alone.
- Restoring a closed issue is refused while open work sits below it
  (`OpenDescendants`), as closing it is. Work reopened under it while it
  was deleted left it closed over open sub-issues.

## [0.2.0] - 2026-11-03

### Added
- The terminal UI, `git issue tui`, built on the library. A sortable,
  filterable issue list, optionally as a tree of sub-issues; a kanban board
  with a column per workflow state and done work last; and a detail view
  where every field, the title and the description are edited in place,
  comments are added, and sub-issues are created from their parent. The
  filter takes words and `key:value` terms (`label:ui @ada p:high
  is:blocked -label:wontfix`). The mouse works everywhere: clicking selects
  and edits, double-clicking opens, column titles sort, cards drag between
  board columns, and the wheel scrolls. Writes check the issue hasn't
  changed since it was shown, and dialogs stay open when a write fails.
- Live updates. The terminal UI shows what other processes write (`git
  issue`, another TUI, an agent, a sync) as it happens, keeping the
  selection and open dialogs, and says which issue changed elsewhere.
- The MCP server serves the repository as resources (`git-issue://issues`,
  `git-issue://milestones`, `git-issue://issues/{id}`) with subscriptions:
  a client hears `notifications/resources/updated` when anyone changes
  what it subscribed to.
- `issuez.changes`: `RefState` and `diff`, what moved in a repository's
  issues between two reads, for long-running front ends.
- `git issue` without a command opens the terminal UI when run by a person
  at a terminal in a repository. Elsewhere (a pipe, a script, outside a
  repository, a minimal build) it still prints the usage.
- `install.sh --uninstall` (also `update-git-native-issuez --uninstall`)
  removes git-issue, its entry points, completions, man pages, docs and the
  updater from the prefix, installs by 0.1.0's script included. Other
  tools' `git-issue-*` files and the issues in your repositories stay.

### Changed
- The full build flavor, the default, now includes the terminal UI;
  `-Dtui=false` leaves it out, and `-Dminimal` still builds the CLI only.
  It adds two lazy dependencies, fetched only for builds with the TUI or
  the MCP server: libvaxis (the TUI) and nightwatch (watching the
  repository for live updates).

## [0.1.0] - 2026-11-03

The first release; everything below is new.

### Format and compatibility

- Reads and writes git-native-issue format 1. Issues written by either tool
  work in the other, and upstream's `fsck` passes on ours. Checked by
  cross-tool tests and by upstream's own test suite (219 required cases).
- Fields are computed from the whole commit history by the causal ordering
  rule. Concurrent edits are reported as conflicts instead of silently lost.
- Deterministic merge commits: clones that merge the same pair write the
  same commit. They restate the merged fields, extension fields included,
  and cleared fields as empty, so upstream shows the merged values.
- Extensions, all format-1 compatible ([docs/format.md](docs/format.md)):
  - planning fields: parent, blockers, start and due dates, estimate,
    workflow state;
  - lifecycle events: edit, delete and restore comments; edit the
    description; delete and restore issues;
  - a milestone catalog (`refs/milestones/*`) with issues linked by ID,
    inheritance through the hierarchy, and completion and retirement rules;
  - image attachments: `X-Attachment` trailers, bytes in an LFS store that
    `git lfs prune` can't lose, and a derived `refs/attachments/*` ref for
    git-lfs and LFS servers.

### CLI (`git-issue`)

- A drop-in replacement for upstream's commands: `create`, `ls`, `show`,
  `comment`, `edit`, `state`, `search`, `fsck`, `init`, `merge`, plus the
  `git-issue-<command>` entry points.
- New commands:
  - `push`, `sync` (git remotes), `status`, `quarantine`;
  - `close`, `reopen`, `delete`, `restore`, `tree`, `milestone`, `attach`;
  - `completion`.
- `sync` stages fetched refs instead of overwriting local ones, and
  quarantines unrelated or rewound remote histories instead of merging them.
  `init --fix-refspec` removes upstream's unsafe refspec.
- `--json` on read commands ([docs/json.md](docs/json.md)). `show --json`
  and the MCP server's `show_issue` mark each update as a `comment` or an
  `update` (`kind`).
- `closed` and the states in `git config issue.doneStates` (default
  `wontfix,duplicate`) count as done. `ls` lists what isn't done, and
  guards, blocking and progress treat the rest as open work.
- Shell completions (bash, zsh, fish) and man pages, generated from the help
  texts and installed by `zig build install`.
- Built for large trackers: git runs as a few long-lived processes per
  command, merge reads each remote history once and writes all refs in one
  transaction, and `show` and the write guards read only the issues around
  the one at hand (sub-issues through a local cache,
  `refs/issuez-cache/parents`). A merge of 2,000 issues where nothing
  changed takes under half a second.
- `mcp`: an MCP server on stdio for coding agents
  ([docs/mcp.md](docs/mcp.md)), with tools to list, show and search issues
  and milestones, and to create, comment on, edit and change the state of
  issues. Writes take the issue's `version` to refuse stale edits. The
  server starts outside a repository too, and every tool takes an optional
  `repo` (an absolute path), so one server serves every repository an agent
  works in. `git issue mcp install` registers it with Claude Code
  (`claude mcp add`, for every project by default); `--print` prints the
  JSON configuration for other clients.
- Two build flavors: full (the default, with the MCP server) and `-Dminimal`
  (CLI only; also `-Dmcp=false`). Releases ship both for Linux, macOS and
  Windows. Release binaries are stripped; the Windows archive has
  `git-issue.exe` only, for `git issue <command>`.
- `install.sh` installs a release on Linux and macOS: the latest by default,
  checked against its `SHA256SUMS`, into `~/.local`, with `sudo` for the
  copy only when the prefix needs it. `update-git-native-issuez` updates it
  with the same options.
- Provider import, export and sync (GitHub, GitLab, …) stay upstream's by
  design: the commands refuse and point to upstream's `git-issue-import` and
  `git-issue-export`.

### Library (`issuez`)

- `Repo`, `Sync`, `Catalog`, `Attachments`, `query` and `projection` over a
  comptime backend contract. Backends: `GitProcess` (real git) and `GitSim`
  (in memory, deterministic).
- Writes are compare-and-swap with retries, and accept an optional expected
  version (`expect`). Guards that check other issues add `verify` lines to
  the same `update-ref` transaction, and local `refs/issuez-guard/*` refs
  make a close or delete conflict with a concurrent new child.
- Typed values: `Issue.state` is a `State` (`open`, `closed` or another
  state as text), `issue.priority()` a `Priority` (the raw text stays in
  `field("Priority")`), and a conflict's `target` names a field, the
  description or a comment by its commit. Write specs take the same types.
- `settings` reads `issue.doneStates` and `issue.workflowStates`;
  `format.time.IsoDate` formats commit times; `projection.Problem.describe`
  says what a problem means; `Catalog.choose` turns a milestone name, ID and
  mode into what an issue write needs, with typed refusals;
  `Catalog.project` builds the projection front ends show; `errors.describe`
  says what every library error means (`errors.Description` with the numbers
  of the limits); `GitProcess.refresh` lets a long-running program see refs
  others wrote.
- Writes refuse what only the CLI refused before: an empty title or comment
  (`EmptyText`), a label with a comma (`InvalidLabel`), a workflow state
  outside `issue.workflowStates` (`UnknownWorkflowState`, from
  `Repo.workflow_states`; `InvalidWorkflowStates` while that setting is
  invalid). Attachment comments must not be blank either; a blank commit
  message gives the default subject, as upstream treats an empty `-m`.
- Attachments take and return bytes, with typed results. Sync takes a
  `before_push` hook for your own LFS upload.
- Examples in [examples/](examples/).

### Known limitations

- Not tested on Windows or with git 2.30.
- Not yet checked: a forge's LFS garbage collection with pointers only in
  `refs/attachments/*`.
