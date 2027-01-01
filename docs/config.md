# `.gitissuez`: the repository's own config

A file committed with the code, in git's config syntax (like
`.gitmodules`). It holds what everyone working on the repository shares:
the forges its issues are mirrored to, the people behind their logins,
views, and a few settings. Its `[issue]` keys are overridden by the same
keys in git config, so each clone can still set its own.

```
[mirrors]
	default = github

[mirror "github"]
	url = github:acme/app
	alias = gh

[mirror "codeberg"]
	url = forgejo:acme/app

[person "ada"]
	name = Ada Lovelace
	email = ada@acme.org
	github = ada
	codeberg = ada-l

[view "bugs"]
	view = board
	filter = label:bug
```

Write only what differs from the defaults below: a default left out can
still improve in a later version, and every line is one more to keep
right in a file everyone shares. Nothing writes the file on its own;
the terminal UI does when you ask it to (`F`: the forges, people,
settings and views), and so do `git issue mirror add` and `remove`, all writing
only what differs from the defaults and keeping the file's comments and
order.

## Where it is read

The work tree's `.gitissuez` when there is one, else the file at `HEAD`, so a
bare clone (a cron job's) reads the committed one. A change takes effect
when it is saved; others see it once it is committed and pushed.

## What it may set

### `[issue]`

Only these, each overridden by the same key in git config:

| Key | Default | What |
| --- | --- | --- |
| `workflowStates` | `backlog,ready,in-progress,review` | the workflow states, in order |
| `doneStates` | `wontfix,duplicate` | states besides `closed` that count as done |
| `workDays` | every day | the days work happens on, for schedules |
| `hoursPerDay` | `8` | the hours of a work day (1 to 24), for schedules |

### `[patches]`

What a patch, a proposed change ([format.md](format.md) §12), needs before
it is merged. git issue keeps to it; a plain `git push` to the branch
doesn't ask.

| Key | Default | What |
| --- | --- | --- |
| `requiredApprovals` | `0` | how many reviewers must approve the current revision, the author not counted. A merge goes by the `.gitissuez` of the branch it goes into, so that a patch can't loosen the rule for itself |
| `defaultBase` | the branch the remote's `HEAD` names | the branch a new patch is to be merged into |

### `[mirrors]`

| Key | Default | What |
| --- | --- | --- |
| `default` | the only mirror | where issues go when one forge has to be picked (sending without push access, `#n`, links between forges); needed only with several mirrors. `primary`, its old name, is still read |
| `commitNumbers` | `default` | the mirror whose numbers commit messages use (`Fixes #12`) |
| `deletions` | `mirror` | `mirror`: a delete goes everywhere; `hub`: deleted here only |
| `maxDeletes` | `10` | more deletes than this in one run wait for `--confirm` |
| `maxWrites` | `500` | writes per forge in one run |
| `priorityLabel` | `priority:` | the label prefix priority goes into on the forges |
| `workflowLabel` | `status:` | the label prefix the workflow state goes into |

### `[mirror "<name>"]`

`url`: `github:owner/repo`, `forgejo:owner/repo` (Codeberg) or
`gitea:owner/repo` (gitea.com); another instance goes before the owner,
`forgejo:git.example.com/owner/repo`, with a port or a path if it has
them (`gitea:git.example.com:3000/sub/owner/repo`). `git issue mirror add`
writes it from the repository's web or git URL; import, export and
`sync <provider>` take the same forms.

`alias`: a short name (a letter, then letters, digits and `-`) that the
mirror's issue IDs are shown with (`alias = gh`: `gh#40`) and that names
the mirror wherever its name does (`--mirror gh`, `default = gh`). No
other mirror may have it as name or alias. It can change any time:
changed in the terminal UI, settings that name the mirror by it
(`default = gh`, `commitNumbers`) follow it, and name the mirror by its
name when the alias goes. Changed by hand, change those too.

A name is like an alias: a letter, then letters, digits and `-`, at most
64 (it is a key of every `[person]`); `mirror add` and the terminal UI
give it so. Written by hand, it may also have `_` and `.` (`my_forge`,
`codeberg.org`), though such a mirror has no `[person]` key. A `[mirror]`
with another name (a blank, a `$`, first `-` or `.`) is ignored and
reported. Names and aliases are compared ignoring case: a
`[mirror]` whose name differs from an earlier one's only in case is
ignored and reported.

The name is for good: it names the mirror's state
(`refs/issuez-mirror/<name>`), its trust in each clone and its key in
every `[person]`. A renamed mirror has no state, needs trusting again and
loses its people. Pick it once.

### `[person "<name>"]`

`name` and `email` are the git identity changes made on a forge are
written as; every other key is a mirror's name, and its value the
person's login there (several, for an old account too: the first is the
one written to). Add one for someone on more than one forge, or whose
changes should carry their real email; without one, a forge's changes
are written as its noreply address. Someone with the same login on two
forges is assigned on each without one. `git issue mirror people` prints the
sections for the logins seen so far, the same text each time. A login
under two people is reported.

### `[view "<name>"]`

A view of the terminal UI everyone gets beside their own (⌂): `view`, and
only where it differs from that view's defaults the rest.

| Key | `list`, `board`, `timeline` | `milestones` |
| --- | --- | --- |
| `filter` | what you type after `/`: `label:bug -is:blocked` | the same there: `is:at-risk` |
| `scope` | `open` (default), `done`, `all` | `open` (default), `completed`, `retired`, `all` |
| `sort` | `updated` (the list's default), `created`, `priority`, `title`, `state`, `due`, `start` (the timeline's), `id`, `rank` (the board's) | `due` (default), `name`, `progress`, `open`, `health`, `created` |
| `reverse` | `true` or `false` | `true` or `false` |
| `then`, `thenReverse` | a second sort, for issues equal in the first, and its reverse | not there |
| `tree` | sub-issues under their parents (the timeline's default) | not there |

`key` (a digit, `5` to `9` or `0`) pins its tab;
without one it takes a free tab, after the pinned ones have theirs (two
pinned to one key: the later takes a free one). A view of your own by
the same name hides the file's, and one on a key the file pins keeps it,
unless it is the file's view but for its key: such a copy (left by
sharing it with an older version) waits, kept with your views, while the
file's shows, on its key or else in the copy's place. It waits while the
file has a view by its name, changed since or not; without one (another
branch, the share undone), yours is back, on its key or else a free one.
A value that isn't one of these is reported, and the default used; a view whose `view` is another one is
left out. Issue views leave patches out unless the filter asks for them
(`is:patch`, `is:draft`, `is:merged`, `review:ada`). A `filter` with a term that can match nothing (`is:late`,
`p:hgih`) is reported and kept. By hand, a filter with double quotes goes
in quotes itself, each of its own escaped, as in any git config file:
`filter = "milestone:\"v1.0 Launch\""`; else git's syntax takes them off,
and `Launch` is a word of its own. A backslash the filter has doubles the
same way: the filter `m:="Say \"hi\""` is
`filter = "m:=\"Say \\\"hi\\\"\""`. In the terminal UI, `F` lists the
views: `⏎` on one of yours moves it here, escaped so: the file's view
takes the place of yours, on the `key` the file has, else on your tab,
written as its `key` unless another view of the file has that one. `d`
removes one from the file.

Anything else is reported and ignored. The file is repository content:
it can't run anything, can't hold tokens, and can't name programs.

## From a program

The library reads it with `repo_config.load` and edits it with
`repo_config.editFile` and the helpers beside them (`addMirrorEdits`,
`urlEdit`, `settingEdits`, `issueSettingEdit`, `patchSettingEdit`,
`addPerson`, `viewEdits`, ...), keeping the file's comments and order. The C API has
`issuez_repo_config_load` and an `issuez_repo_config_*` write for each
edit, and the Go binding `Repo.Config` and a method for each; both check
what they write as `git issue` does. A program writes the work tree's
file; committing it is up to you.

A view comes typed: `View.shows` is a union of `list`, `board`,
`timeline` and `milestones` with enums for the scope and the sorts,
`issuez_config_view` has a `kind` and `issuez_*` enums, and Go's
`ConfigView` the same. To show what the terminal UI shows for one, run it:
`filter.rows` and `milestone_filter.rows` in Zig, `issuez_view_issues` and
`issuez_view_milestones` in C, `Repo.ViewIssues` and `Repo.ViewMilestones`
in Go ([embedding.md](embedding.md#views)).

## Trust

A pull request could point a mirror at someone else's repository and so
send your issues there. A mirror named in `.gitissuez` is therefore used
only after this clone trusted its URL: `git issue mirror trust` records it
in local git config (`issue.mirror.<name>.trusted`) as
`forge:host/owner/repo`, so another spelling of the same repository stays
trusted, and `git issue mirror add` does for the mirror it adds. A URL that
names another repository needs trusting again; `mirror trust --off` (and
`mirror remove`) take the trust back.
Trusting a mirror only allows its URL: a plain `git issue sync` runs it
in CI, elsewhere only with `issue.mirrorOnSync` (below) or `--mirror`.

## This clone's own

Some settings never go into `.gitissuez`, because they are about this
clone or its secrets. They live in its git config:

| Key | What |
| --- | --- |
| `issue.mirror.<name>.trusted` | the repository `git issue mirror trust` or `mirror add` trusted, `forge:host/owner/repo` |
| `issue.mirror.<name>.allowPublic` | `true`: this public mirror may show a private one's issues |
| `issue.mirror.<name>.tokenEnv` | the environment variable with this mirror's token, read before the usual ones ([auth.md](auth.md)) |
| `issue.transport` | `auto`, `http` or `cli`: how the forges are reached ([auth.md](auth.md)) |
| `issue.remote` | the git remote `git issue sync` syncs with when none is named |
| `issue.mirrorOnSync` | whether a plain `git issue sync` (and `y` in the terminal UI) runs the trusted mirrors: by default `true` in CI (`CI` set), else `false`; `--mirror` names one anyway |
| `issue.<remote>.send` | `true`: this clone can't push, and sends your own to the forge as you in place of the push; `false`: never sends, never asks; unset: asked once when a push is refused, and with push access your new issues and comments go as you before the push where the default mirror is trusted and you saved a token (not in CI) ([mirror.md](mirror.md#without-push-access)) |
