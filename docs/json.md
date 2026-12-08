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
  "numbers": [
    { "provider": "issuez:flow-control.dev/app", "number": 12 },
    { "provider": "github:acme/app", "number": 40 }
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
  "author": { "name": "Ada", "email": "ada@example.com" },
  "created": "2026-10-20T20:55:58+05:30",
  "updated": "2026-10-21T09:12:03+05:30",
  "fields": { "Priority": "high", "Milestone": "v1.0" },
  "conflicts": [{ "field": "Priority", "kept": "high", "lost": "low" }],
  "attachments": [],
  "reactions": [{ "comment": null, "emoji": ":+1:", "users": ["ada@example.com"] }],
  "closed": null,
  "effective_milestone_id": "95586de8-b8e3-47c9-ba85-887af6b78eba",
  "effective_milestone": "v1.0",
  "effective_workflow": "in-progress",
  "progress": { "closed": 1, "total": 3 },
  "blocked": false,
  "problems": []
}
```

- `numbers` are the issue's numbers on forges and issuez-hosts: each
  `Provider-ID` in its history (format.md §9), once, split at the `#`,
  `provider` as written. They are the same in every clone: `.gitissuez`
  ([config.md](config.md)) only orders them, its sources first (hosts,
  then mirrors, each in its order), then the others in the order of the
  history. No source is left out, and no alias appears: `gh#40` is for
  display, and a script that wants it maps `provider` to a source's `url`.
  Empty when the issue has none. A forge's `provider` names its instance
  (`forgejo:git.example.com/acme/app`) unless the instance is the forge's
  default: `forgejo:acme/app` is Codeberg's, `gitea:acme/app` gitea.com's,
  as a mirror's `url` and an import write them. The exception is an export
  or `sync <provider>` with `--url`: it writes IDs without the instance,
  as upstream does, so the history doesn't say which instance they are
  on. Two such instances with the same `owner/repo` give the same
  `provider`.
- `assignee` is the email, also for the `<uuid> <email>` form.
  `assignees` lists everyone assigned, by email (format.md §3); `assignee`
  is one of them, usually the first, `null` when there are none.
- `milestone` is the name of the milestone `milestone_id` links, as it is
  called now, also where the copy each issue keeps in `fields` is older
  (a rename before 0.8.0, or one a client before it made). Without a link, or one that names no milestone, it
  is the text as written. `effective_milestone_id` follows `inherit` up the
  parent chain, and `effective_milestone` is its name.
- `X-Number`, which clients before 0.8.0 wrote, isn't one of the
  `numbers`. `number` and `forge_ids`, which 0.8.0 gave, are gone: they
  depended on each clone's `.gitissuez`.
  `locked`, `lock_reason` and `ref` are `X-Locked`,
  `X-Lock-Reason` and `X-Ref`.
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
  It comes after `closed`.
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
  "conflicts": []
}
```

`milestone show --json` adds `"progress": { "closed", "total" }` (the leaf
issues) and `"issues"`, the IDs of every issue in the milestone. That
includes inherited ones and excludes deleted ones.
