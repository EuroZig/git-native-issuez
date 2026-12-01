# `.gitissuez`: the repository's own config

A file committed with the code, in git's config syntax (like
`.gitmodules`). It holds what everyone working on the repository shares:
the forges its issues are mirrored to, the people behind their logins,
views, and a few settings. Its `[issue]` keys are overridden by the same
keys in git config, so each clone can still set its own.

```
[mirrors]
	primary = github

[mirror "github"]
	url = github:acme/app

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
the terminal UI does when you ask it to: sharing a view, and its forges'
setup (`F`), both writing only what differs from the defaults and keeping
the file's comments and order.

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

### `[mirrors]`

| Key | Default | What |
| --- | --- | --- |
| `primary` | none | the mirror whose numbers this repository's `#n` follow (`X-Number`) |
| `commitNumbers` | `primary` | the mirror whose numbers commit messages use (`Fixes #12`) |
| `deletions` | `mirror` | `mirror`: a delete goes everywhere; `hub`: deleted here only |
| `maxDeletes` | `10` | more deletes than this in one run wait for `--confirm` |
| `maxWrites` | `500` | writes per forge in one run |
| `priorityLabel` | `priority:` | the label prefix priority goes into on the forges |
| `workflowLabel` | `status:` | the label prefix the workflow state goes into |

### `[mirror "<name>"]`

`url`: `github:owner/repo`, `forgejo:owner/repo` (Codeberg) or
`gitea:owner/repo` (gitea.com); another instance goes before the owner,
`forgejo:git.example.com/owner/repo`, with a port or a path if it has
them (`gitea:git.example.com:3000/sub/owner/repo`).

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
are written as its noreply address. `git issue mirror people` prints the
sections for the logins seen so far, the same text each time. A login
under two people is reported.

### `[view "<name>"]`

A view of the terminal UI everyone gets beside their own (⌂): `view`
(`list`, `board`, `milestones`, `timeline`), and only where it differs
from that view's defaults `filter`, `scope`, `sort`, `reverse`, `then`,
`thenReverse`, `tree`. `key` (a digit, `5` to `9` or `0`) pins its tab;
without one it takes a free tab.

Anything else is reported and ignored, and so are keys that moved
(`[mirrors] remote` and `transport` are this clone's git config now,
`instance` is part of `url`, `primary` is `[mirrors] primary`). The file
is repository content: it can't run anything, can't hold tokens, and
can't name programs.

## Trust

A pull request could point a mirror at someone else's repository and so
send your issues there. A mirror named in `.gitissuez` is therefore used
only after this clone trusted its URL: `git issue mirror trust` records it
in local git config (`issue.mirror.<name>.trusted`) as
`forge:host/owner/repo`, so another spelling of the same repository stays
trusted. A URL that names another repository needs trusting again.

## This clone's own

Some settings never go into `.gitissuez`, because they are about this
clone or its secrets. They live in its git config:

| Key | What |
| --- | --- |
| `issue.mirror.<name>.trusted` | the repository `git issue mirror trust` trusted, `forge:host/owner/repo` |
| `issue.mirror.<name>.allowPublic` | `true`: this public mirror may show a private one's issues |
| `issue.mirror.<name>.tokenEnv` | the environment variable with this mirror's token, read before the usual ones ([auth.md](auth.md)) |
| `issue.mirror.<name>.login` | the account this mirror's token is, for a token that can't say (one limited to the repository on Forgejo; [auth.md](auth.md#tokens-limited-to-one-repository)) |
| `issue.transport` | `auto`, `http` or `cli`: how the forges are reached ([auth.md](auth.md)) |
| `issue.remote` | the git remote `git issue sync` syncs with when none is named |
| `issue.mirrorOnSync` | `false`: `git issue sync` (and `y` in the terminal UI) runs no mirror unless `--mirror` names it |
