# `.gitissuez`: the repository's own config

A file committed with the code, in git's config syntax (like
`.gitmodules`). It holds what everyone working on the repository shares:
the forges its issues are mirrored to, the issuez-hosts that serve them,
the people behind their logins, views, and a few settings. Its `[issue]` keys are overridden by the same
keys in git config, so each clone can still set its own.

```
[mirrors]
	default = github

[mirror "github"]
	url = github:acme/app
	alias = gh

[mirror "codeberg"]
	url = forgejo:acme/app

[host "flow-control"]
	url = issuez:flow-control.dev/app
	alias = fc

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
the terminal UI does when you ask it to (sharing a view, and its forges'
setup, `F`), and so do `git issue mirror add` and `remove`, all writing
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

### `[mirrors]`

| Key | Default | What |
| --- | --- | --- |
| `default` | the only mirror | where issues go when one forge has to be picked (sending without push access, `#n`, links between forges); needed only with several mirrors. It can name a `[host]`: then `#n` is its number, and the rest uses the only mirror. `primary`, its old name, is still read |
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

Names and aliases are compared ignoring case: a `[mirror]` whose name
differs from an earlier one's only in case is ignored and reported.

The name is for good: it names the mirror's state
(`refs/issuez-mirror/<name>`), its trust in each clone and its key in
every `[person]`. A renamed mirror has no state, needs trusting again and
loses its people. Pick it once.

### `[host "<name>"]`

An issuez-host that serves the repository and numbers its issues
([hosting.md](hosting.md)). `url`: `issuez:<hostname>/<repo>`, the server's
hostname and the repository's name there, as its numbers' `Provider-ID`s
have them (`issuez:flow-control.dev/app#12`).

`alias`: as a mirror's, what its numbers are shown with and named by
(`alias = fc`: `fc#12`); the section's name without one. No mirror or
other host may have its name or alias: a host whose name or alias is
taken is reported and left out. It is for display only, never written
into the issues, and can change any time. The server's messages after a
push use it too (`fc#12 is issue …`), once it is in the file at the
repository's `HEAD`.

Without a section, a host's numbers are shown with its hostname
(`flow-control.dev#12`), which names them as well. `[mirrors] default`
can name a host: then `#12` is its number. A host is the default only
when named so; the jobs that need a forge (sending, commit messages) then
use the only mirror, if there is one. An issue's numbers are shown hosts
first, then mirrors, each in the file's order.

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

A view of the terminal UI everyone gets beside their own (⌂): `view`
(`list`, `board`, `milestones`, `timeline`), and only where it differs
from that view's defaults `filter`, `scope`, `sort`, `reverse`, `then`,
`thenReverse`, `tree`. `key` (a digit, `5` to `9` or `0`) pins its tab;
without one it takes a free tab.

Anything else is reported and ignored. The file is repository content:
it can't run anything, can't hold tokens, and can't name programs.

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
