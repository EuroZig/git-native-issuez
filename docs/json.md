# `--json` output

Read commands take `--json` and print JSON instead of text, for scripts and
for programs that don't link the Zig library. The schema only grows: fields
are added, never renamed, retyped or removed. Unknown fields should be
ignored. Text output is unchanged (and upstream-compatible where it was).

| Command | Prints |
| --- | --- |
| `git issue ls --json` (with every `ls` filter) | array of [issues](#issue) |
| `git issue show <id> --json` | one [issue](#issue) with `description` and `comments` |
| `git issue tree [<id>] --json` | array of [nodes](#node) |
| `git issue search <text> --json` | array of `{ "issue": issue, "matches": [lines] }` |
| `git issue status [<remote>] --json` | [status](#status) |
| `git issue attach ls <id> --json` | array of [attachments](#attachment) with `availability` |
| `git issue milestone ls --json` | array of [milestones](#milestone) |
| `git issue milestone show <m> --json` | [milestone](#milestone) with `progress` and `issues` |
| `git issue patch ls --json`, `patch show <id> --json` | [issues](#patch) with their `patch` |
| `git issue patch comments <id> --json`, `patch diff <id> --json` | [threads, the change](#patch) |
| `git issue import --json`, `export --json` | the [plan or result](#import) |
| `git issue sync --json` | the forges' and the remote's part ([mirror.md](mirror.md#from-cron)) |

A command run with `--json` prints one JSON object or array, also when it
fails: `sync` its own object, with `exit_code`, `failed_phase` and
`problem`; any other that fails before it has a result
`{ "exit_code": 1, "problem": "issue 'x' not found" }`, `problem` being
what it said on stderr after `error:`.

Conventions:
- IDs are full UUIDs (`short_id` is the 7-character display form).
- Times are RFC 3339 with the offset of the commit's author
  (`2026-10-20T20:55:58+05:30`): `created` the issue author's, `updated`
  the last writer's.
- Dates are `YYYY-MM-DD`.
- A field without a value is `null`. Empty lists are `[]`.
- Text is always a JSON string. git allows any bytes, so bytes that
  aren't valid UTF-8 are replaced by U+FFFD.

## Issue

```json
{
  "id": "bd787fc5-d633-489d-b44f-c93a8f1dba8a",
  "short_id": "bd787fc",
  "forge_ids": [
    { "mirror": "github", "label": "gh", "id": "gh#40", "number": 40,
      "url": "https://github.com/acme/app/issues/40" }
  ],
  "title": "Login broken",
  "state": "open",
  "deleted": false,
  "labels": ["bug", "ui"],
  "assignee": "ada@example.com",
  "assignees": ["ada@example.com", "bob@example.com"],
  "priority": "high",
  "milestone": "v1.0",
  "milestone_id": "95586de8-b8e3-47c9-ba85-887af6b78eba",
  "parent": null,
  "blocked_by": [],
  "start": null,
  "due": "2026-12-01",
  "estimate_minutes": 120,
  "workflow": "in-progress",
  "rank": "i",
  "locked": false,
  "lock_reason": null,
  "ref": null,
  "refs": [],
  "author": { "name": "Ada", "email": "ada@example.com" },
  "created": "2026-10-20T20:55:58+05:30",
  "updated": "2026-10-21T09:12:03+05:30",
  "fields": { "Priority": "high", "Milestone": "v1.0" },
  "conflicts": [{ "field": "Priority", "kept": "high", "lost": "low" }],
  "attachments": [],
  "reactions": [{ "comment": null, "emoji": ":+1:", "users": ["ada@example.com"] }],
  "closed": null,
  "kind": "issue",
  "patch": null,
  "effective_milestone_id": "95586de8-b8e3-47c9-ba85-887af6b78eba",
  "effective_milestone": "v1.0",
  "effective_workflow": "in-progress",
  "progress": { "closed": 1, "total": 3 },
  "blocked": false,
  "problems": []
}
```

- `forge_ids` are the issue's IDs on the forges `.gitissuez` mirrors it to
  ([config.md](config.md)), from the `Provider-ID`s in its history, in the
  order `.gitissuez` lists the mirrors: `mirror` is the mirror's name,
  `label` its alias or else its name, `id` the two as shown (`gh#40`),
  `number` the issue's number there and `url` its page: of several
  `Provider-ID`s of one repository, the one added last. Empty without
  `.gitissuez` or when the issue isn't on a mirror yet.
- `assignee` is the email, also for the `<uuid> <email>` form.
  `assignees` lists everyone assigned, by email (format.md §3); `assignee`
  is one of them, usually the first, `null` when there are none.
- `milestone` is the name of the milestone `milestone_id` links, as it is
  called now, also where the copy each issue keeps in `fields` is older
  (a rename before 0.8.0, or one a client before it made). Without a link, or one that names no milestone, it
  is the text as written. `effective_milestone_id` follows `inherit` up the
  parent chain, and `effective_milestone` is its name.
- `number` is the issue's number on the default mirror's forge (the only
  mirror in `.gitissuez`, or `[mirrors] default`), what `#n` names; `null`
  when it isn't there or there is no default. `forge_ids` has every
  forge's. `X-Number`, which clients before 0.8.0 wrote, isn't read for it.
  `locked` and `lock_reason` are `X-Locked` and `X-Lock-Reason`. `refs`
  are the branches and tags it is about, in order (`X-Refs`, format.md §3),
  and `ref` is the one `X-Ref` names, null for none.
- `rank` is `X-Rank`, the issue's key in an order set by hand, as on the
  board: keys compare as bytes; null when it has none, and those come after.
- `workflow` is as written, also on a done issue. `effective_workflow`
  includes the default for open issues without one, and is null for a done
  issue: it waits for nothing.
- `fields` holds every other trailer field with a value, as written (for
  example `Fixed-By`, `Provider-ID` or other extensions).
- `reactions` are grouped by target (`comment` is the comment's ID, `null`
  for the issue's own) and emoji, `users` by email.
- `conflicts` lists fields edited concurrently: `kept` won, `lost` lost.
- `closed` says who closed a done issue (`closed` or one of
  `issue.doneStates`) and when: `{ "author": { "name", "email" },
  "author_id", "date", "commit" }`, the last commit that set a done state.
  `null` for an issue that isn't done, or was created done.
- `waiting` is there only in a clone that sends through the forge instead
  of pushing (`issue.<remote>.send`, mirror.md): the forge's repository
  (`"octo/demo"`) while what was sent isn't mirrored back yet, else `null`.
  It comes after `patch`.
- `kind` is `issue`, `patch` (a proposed change, format.md §12) or `other`
  (a kind this version doesn't know), and `patch` a patch's part, see
  [Patch](#patch); `null` for an issue.
- `progress` counts the issue's leaves; it is `null` for an issue without
  sub-issues that aren't deleted. `closed` counts done leaves (`closed` and
  `issue.doneStates`).
- `blocked` is true when an open blocker remains.
- `problems` are objects `{ "kind", "other", "key", "value", "description" }`,
  for example `parent_cycle`, `milestone_retired` or `duplicate_forge_id`
  (another issue, `other`, has the forge ID `value`). `kind` is the
  machine-readable name; `description` is the text `ls --problems` prints.
- `ls --json` and `search --json` issues have no `description` or `comments`.
  `search --json` issues also have no projection fields
  (`effective_milestone_id`, `effective_milestone`, `effective_workflow`,
  `progress`, `blocked`, `problems`), and their `milestone` is the text as
  written.

With `show --json`, the issue also has:

```json
  "description": "Clicking Sign in crashes.",
  "comments": [
    {
      "id": "1c0e3933b900007b3e513b8b33fb15245148e165",
      "kind": "comment",
      "author": { "name": "Ada", "email": "ada@example.com" },
      "date": "2026-10-20T20:57:44+05:30",
      "subject": "Here's a screenshot",
      "text": "Second paragraph.",
      "state_change": null,
      "merge": false,
      "edited": false,
      "deleted": false,
      "purged": false,
      "attachments": ["720964d9-80f3-4953-bf91-3b32b2897504"],
      "changes": [ { "key": "Labels", "op": "add", "old": null, "new": "ui" } ],
      "reply_to": null,
      "resolved": false,
      "anchor": null,
      "review": null,
      "history": [
        {
          "id": "1c0e3933b900007b3e513b8b33fb15245148e165",
          "kind": "original",
          "author": { "name": "Ada", "email": "ada@example.com" },
          "date": "2026-10-20T20:57:44+05:30",
          "text": "Here's a screenshot\n\nSecond paragraph."
        }
      ]
    }
  ],
  "description_history": [ { "id": "…", "kind": "original", "author": { … }, "date": "…", "text": "…" } ],
  "created_changes": [ { "key": "State", "op": "set", "old": null, "new": "open" } ]
```

- `id` is the commit, the ID `comment --edit/--delete/--restore` takes.
- `comments` has every commit after the first, apart from events
  (description edits and comment edits, deletions and restores, which
  show as the text they changed). `kind` is `comment` for text someone
  wrote, and `update` for a commit that only changed fields or the state,
  merged or recorded an export: its `text` is empty and its `subject` is
  the commit message, the default one saying what changed ("Update
  labels") or the message given with the change.
- `text` is the body without its trailers (the edited text for edited
  comments).
- `deleted` comments are included, so check the flag before showing them.
- `attachments` are the IDs this comment added.
- `changes` (per comment) is what that commit changed in the resolved
  fields, and `created_changes` what the first commit set: `op` is `set`
  or `clear` for a field, `add` or `remove` for a member of a set
  (`Labels`, `X-Blocked-By`) or an attachment (`X-Attachment`, by UUID).
  Values are as written. A merge's are only what the merge itself
  resolved, compared with what its parents merge to.
- `purged` (per comment): `git issue purge --comment` took its text,
  attachments and origin (format.md §10). Its fields and changes stay.
- `original_author` and `original_id`, on the issue and on each comment,
  say where imported text came from (`X-Original-Author`,
  `X-Original-Id`); `null` otherwise. Host fields (`X-Forgejo-...`) are in
  `fields`.
- `history` (per comment) and `description_history` hold every version,
  oldest first: `original` (the comment or the issue's root), then each
  `edit`, `delete` and `restore` event, with its commit `id` and author.
  `text` is the whole text after it (subject and body for a comment);
  delete and restore keep the text they hide and show. After concurrent
  edits the current text is the one §4 of format.md resolves to, which
  needn't be the last version.

- `reply_to` is the ID of the comment it answers, and `resolved` says that
  the thread it starts is settled.
- `anchor` is where in a patch a comment was made: `{ "revision", "path",
  "side", "lines" }`, `revision` a commit, `side` `new` or `old` (the file
  before the change), `lines` `{ "first", "last" }` from 1 or `null` for
  the whole file.
- `review` is a review's `{ "verdict", "revision" }`: `approve`,
  `request-changes` or `comment`.

## Patch

`git issue patch ls --json` and `patch show --json` print
[issues](#issue) whose `patch` is:

```json
{
  "base": "main",
  "head": "fix-login",
  "draft": false,
  "merged": false,
  "merged_revision": null,
  "current": 2,
  "revisions": [
    { "number": 1, "commit": "1c0e39…", "base": "9a8b7c…", "recorded_in": "77aa01…",
      "author": { "name": "Ada", "email": "ada@example.com" },
      "date": "2026-10-20T20:55:58+05:30" }
  ],
  "closes": ["bd787fc5-d633-489d-b44f-c93a8f1dba8a"],
  "reviewers": ["bob@example.com"],
  "approved_by": [],
  "changes_requested_by": ["bob@example.com"],
  "merge": {
    "obstacles": [
      { "kind": "changes_requested", "description": "Bob requested changes",
        "have": null, "need": null, "by": "bob@example.com", "id": null }
    ],
    "contained": false,
    "conflicts": [],
    "closes": [
      { "id": "bd787fc5-…", "title": "Login broken", "result": "closed", "problem": null }
    ]
  }
}
```

- `base` and `head` are branch names, `head` null for commits on no branch.
- `revisions` are in the order they were first recorded, `current` the
  `number` of the one proposed now, which needn't be the last. `commit` is
  the head proposed, `base` its merge base with the base branch then.
  `author` and `date` say who recorded it and when, which is whoever
  synced first: the commit itself says who wrote it.
- `approved_by` are the approvals that count (on the current revision, not
  the author's), `changes_requested_by` the change requests that stand.
- `merge`, in `patch show --json` only, is what merging it would do as far
  as this clone knows. `obstacles` are the reasons not to: `done`,
  `draft`, `no_revision`, `approvals` (`have` of `need`),
  `changes_requested` (`by`) and `blocked_by` (`id`). `contained`: the
  base branch has the commits already. `conflicts` are the files both
  sides changed, null when it can't be told here. `closes` are the issues
  merging closes: `result` `closed`, `done` (closed already), `missing`
  or `refused` with the `problem`.

The subcommands that write print, with `--json`, what the patch is after:

```json
{ "id": "0b6c4f63-6f5a-4a3e-9c2b-1d2e3f4a5b6c", "wrote": true,
  "revision": 2, "commit": "1c0e39…", "comment": null }
```

- `wrote` is false when nothing had to change. `revision` and `commit` are
  the current ones, `comment` the ID of the comment written.
- `patch checkout --json` prints `{ "id", "commit", "branch", "created" }`:
  `branch` null when on none, `created` when it wasn't here before.

`git issue patch comments --json` prints the threads where they are now:

```json
{
  "id": "0b6c4f63-6f5a-4a3e-9c2b-1d2e3f4a5b6c",
  "at": "worktree",
  "threads": [
    {
      "id": "5186cff79af42ee5c6a80d822eec95a842832b34",
      "resolved": false,
      "outdated": false,
      "place": { "path": "src/login.zig", "side": "new", "lines": { "first": 12, "last": 14 } },
      "comments": [
        { "id": "5186cff7…", "author": { … }, "date": "…", "text": "Why?",
          "draft": false, "edited": false, "deleted": false, "purged": false,
          "reply_to": null, "resolved": false,
          "anchor": { "revision": "1c0e39…", "path": "src/login.zig", "side": "new",
            "lines": { "first": 10, "last": 12 } },
          "review": null }
      ]
    }
  ]
}
```

- `at` is `worktree` or the commit the places are for (`--at`).
- `place` is where the thread's lines are there, `null` for one that is on
  no file or `outdated`: its lines changed or are gone, and `anchor` says
  where they were. The first of `comments` starts the thread, the rest
  answer it, oldest first; `text` is the whole text.
- `draft` comments are in this clone only, until the review is submitted.

`git issue patch diff --json` prints the change as git sees it:

```json
{
  "id": "0b6c4f63-6f5a-4a3e-9c2b-1d2e3f4a5b6c",
  "revision": 2, "commit": "1c0e39…", "base": "9a8b7c…",
  "added": 1, "deleted": 1, "too_long": false,
  "files": [
    { "status": "modified", "path": "src/login.zig", "old_path": null,
      "old_mode": "100644", "new_mode": "100644", "similarity": 0, "binary": false,
      "added": 1, "deleted": 1,
      "hunks": [
        { "old_start": 10, "old_count": 3, "new_start": 10, "new_count": 3,
          "section": "fn login() void {",
          "lines": [ { "kind": "deleted", "old": 11, "new": null, "text": "…" } ] }
      ] }
  ]
}
```

- `status` is `added`, `deleted`, `modified`, `renamed`, `copied` or
  `type_changed`; `old_path` is the name before a rename or copy, else
  null, and the mode of the side a file isn't on is null. Lines are `context`, `added` or `deleted`, numbered from 1.
- With `--stat` there are no `hunks`. `too_long`: the change is too big to
  print, and has none either; ask for single files.
- With `--range n..m` it prints `{ "id", "from", "to", "commits" }`, what
  became of each commit: `{ "change", "old", "new", "subject", "diff" }`,
  `change` `same`, `changed`, `added` or `deleted`, `old` and `new`
  commits, `diff` the lines of the diff between the two.

`git issue patch merge --json` prints what it did, or why it didn't (and
exits with 1 then):

```json
{
  "id": "0b6c4f63-6f5a-4a3e-9c2b-1d2e3f4a5b6c",
  "outcome": "merged", "dry_run": false, "strategy": "merge",
  "remote": "origin", "base": "main",
  "revision": "1c0e39…", "by": "44d5e6…", "found": false,
  "local": "moved",
  "obstacles": [], "conflicts": [],
  "closes": [ { "id": "bd787fc5-…", "title": "…", "result": "closed", "problem": null } ],
  "head_branch": { "name": "fix-login", "remote": "deleted", "here": "in_use" },
  "problem": null
}
```

- `outcome` is `merged`, `refused` (see `obstacles`), `conflicts` (the
  files) or `superseded`: the patch has another `revision` by now.
- `by` is the merge, or the last commit written; null in a dry run.
  `found`: the base branch had the commits already.
- `remote` is null when merged into the branch here. `local` is what
  became of that branch otherwise: `moved`, `current` (it had them),
  `absent`, `diverged` (it has other commits and stays) or `in_use`
  (changes in its work tree are in the way); null when it wasn't touched.
- `head_branch` is null without `--delete-branch`; `remote` and `here` are
  `deleted`, `absent`, `moved` (it has other commits and stays), `in_use`
  or `needed` (another open patch comes from it or goes into it).
- `problem`: it is merged, but something after that failed; the next sync
  does it.

## Node

```json
{ "issue": { … }, "children": [ { "issue": { … }, "children": [] } ] }
```

Nodes follow the same rules as `tree`: without `--all`, closed subtrees
with nothing open are left out, and a deleted issue's children take its
place.

## Attachment

```json
{
  "id": "720964d9-80f3-4953-bf91-3b32b2897504",
  "name": "shot.png",
  "media_type": "image/png",
  "size": 45,
  "sha256": "6422564120b76bbc05819b296f96f7e82593e60bb33f3ecf2abaad1cdbf85339",
  "added_in": "1c0e3933b900007b3e513b8b33fb15245148e165",
  "added_by": { "name": "Ada", "email": "ada@example.com" },
  "availability": "local"
}
```

`availability` (`attach ls` only) is `local`, `missing` (the bytes aren't in
this clone yet: `git issue attach fetch`) or `corrupt` (stored at the wrong
size; `attach ls` doesn't read the bytes, `git issue fsck` hashes them). The
bytes themselves come from `git issue attach cat`.

## Status

```json
{
  "remotes": [
    {
      "name": "origin",
      "pending": ["bd787fc5-d633-489d-b44f-c93a8f1dba8a"],
      "quarantined": [
        {
          "id": "…",
          "kind": "issue",
          "title": "…",
          "remote_tip": "…",
          "reason": "unrelated_history",
          "kept_local": false
        }
      ]
    }
  ],
  "conflicts": [{ "id": "…", "field": "Priority", "kept": "high", "lost": "low" }]
}
```

`kind` is `issue` or `milestone`. `reason` is `unrelated_history`,
`rewound` or `invalid_issue`, or `null` when the quarantine clears on the
next merge.

## Import

`git issue import --json`, with `--dry-run` the plan:

```json
{
  "repository": "github:octo/demo",
  "host": "github.com",
  "dry_run": true,
  "pull_requests": 1,
  "items": [
    {
      "number": 12,
      "title": "Crash on start",
      "action": "create",
      "id": null,
      "new_comments": 2,
      "state": null,
      "state_diverged": false,
      "x_number": null,
      "number_taken": false
    }
  ]
}
```

`action` is `create`, `update` or `unchanged`; `id` the issue here, for
updates; `state` the remote close (`closed`) or reopen (`open`) an update
follows, and `state_diverged` true when it differs but was changed here.
`x_number` (always `null`) and `number_taken` (always `false`) are left
from when imports gave numbers (`X-Number`), for scripts.

Without `--dry-run`, what it did:

```json
{
  "repository": "github:octo/demo",
  "host": "github.com",
  "dry_run": false,
  "pull_requests": 1,
  "unchanged": 4,
  "done": [
    {
      "number": 12,
      "id": "bd787fc5-d633-489d-b44f-c93a8f1dba8a",
      "title": "Crash on start",
      "action": "create",
      "comments": 2,
      "comments_skipped": 0,
      "state": null,
      "x_number": null,
      "number_taken": false,
      "labels_dropped": []
    }
  ],
  "failures": [{ "number": 13, "id": null, "error": "TooLong" }],
  "stopped": null,
  "problem": null,
  "not_reached": 0
}
```

`stopped` names the source's error that ended the run early
(`RateLimited`, `Network`, ...), with `problem` its words and
`not_reached` the issues left; the exit status is 1 then, or with any
failure.

## Export

`git issue export --json`:

```json
{
  "repository": "github:octo/demo",
  "host": "github.com",
  "dry_run": false,
  "writes": 4,
  "done": [
    {
      "id": "bd787fc5-d633-489d-b44f-c93a8f1dba8a",
      "title": "Crash on start",
      "number": 12,
      "action": "created",
      "fields": [],
      "comments_posted": 1,
      "comments_edited": 0,
      "comments_deleted": 0,
      "repaired": 0,
      "unassigned": []
    }
  ],
  "failures": [],
  "stopped": null,
  "problem": null,
  "not_reached": 0
}
```

`action` is `created`, `updated`, `deleted`, `unchanged` or `skipped`
(imported from another provider, without `--cross-platform`); `fields`
what an update sent (`title`, `body`, `state`, `labels`, `assignees`,
`milestone`); `repaired` what a run that stopped had made and this one
recorded; `unassigned` the assignees with no login there. `stopped` is
`WriteBudget`, `RateLimited`, `Network`, ... when the run ended early,
with `not_reached` issues left (exit status 75 for a rate limit or the
budget, 1 otherwise).

## Milestone

```json
{
  "id": "95586de8-b8e3-47c9-ba85-887af6b78eba",
  "short_id": "95586de",
  "name": "v1.0",
  "status": "open",
  "due": "2026-12-01",
  "description": "",
  "blocked_by": ["0b3e2a4c-5d6f-4a1b-9c8d-7e6f5a4b3c2d"],
  "blocked": true,
  "conflicts": []
}
```

`blocked_by` are the milestones to reach first (format.md §6), and
`blocked` says one of them is still open. `milestone ls --json` lists each
after the ones that block it.

`milestone show --json` adds `"progress": { "closed", "total" }` (the leaf
issues) and `"issues"`, the IDs of every issue in the milestone (no patches,
format.md §12). That
includes inherited ones and excludes deleted ones.
