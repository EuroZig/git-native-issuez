# Exporting and mirroring

`git issue export` sends this repository's issues and comments to GitHub,
Gitea or Forgejo, one way. `git issue sync` keeps this repository, its
git remote and several forges (its mirrors) the same, both ways, from a
clone, a cron job or CI: what changed on each forge comes in, then each
forge gets what it lacks. Export is the push half of a mirror; [the second half of this
page](#mirrors) is about mirrors.

```
git issue export                          # the provider of the remote's URL
git issue export github:owner/repo
git issue export forgejo:git.example.com/owner/repo
git issue export https://codeberg.org/owner/repo --dry-run
```

The forge is named as in [`.gitissuez`](config.md) and for import
([import.md](import.md)); upstream's `--url https://git.example.com` works
too.

Sign in first: `git issue auth login`, or a token in `GH_TOKEN` (GitHub),
`FORGEJO_TOKEN` (Forgejo, Codeberg) or `GITEA_TOKEN` (Gitea)
([auth.md](auth.md)); without one, `gh` or `gt` signed in.
The forge shows everything as written by that account; use a dedicated
one for a mirror.

## What it does

For each issue here (oldest first):

- **Not on the forge yet**: created with its title, labels (made there when
  missing), assignees, milestone (made when missing) and state. Its
  description goes below a hidden marker and a line saying who opened it,
  where if it came from another forge, and where else it is:

  ```
  <!-- git-issue:issue=8a1c…-uuid -->
  _Opened by **Ada Lovelace** on [GitHub #12](https://github.com/acme/app/issues/12)_

  The description.
  ```

  Then upstream's record is written here (`Record export to GitHub #12`,
  `Provider-ID: github:acme/app#12`).
- **There already**: what changed here since the last export is sent in one
  call (title, description, state with its reason, labels, assignees,
  milestone).
- **Comments**: new ones are posted the same way (`_**Bob** wrote:_` and a
  marker) and recorded (`Record export of comment to GitHub #12`,
  `Provider-Comment-ID`, `Exported-Commit`); edited ones are edited there,
  deleted ones deleted.
- **Deleted here**: deleted there. GitHub's API can't delete issues: there
  it is closed as not planned and its text replaced by a note.
- **Imported from that forge**: its text there is its author's and isn't
  rewritten; only what changed here goes over, and comments made here are
  added.

Assignees go over by login: from the noreply address a forge gave them
(`ada@users.noreply.github.com`, `ada@noreply.codeberg.org`), or from the
import's user cache (`.git/issue-user-cache.<platform>`). A mirror run
looks in this order: the login their `[person]` has on that forge (found
by email, or by the login another forge's noreply address names), the
login that forge's noreply address names, else the same login as on the
forge that gave them, since people mostly keep theirs and a forge assigns
only people with access to the repository. A `[person]` without a login
on that forge isn't guessed. An assignee the forge won't take (not a
collaborator) is left out and named in the output, and not tried again
until the assignees change here.

Without `--cross-platform`, as upstream, issues imported from another
provider are skipped.

## Running it again, and stopping halfway

Each export remembers what the forge showed, in
`refs/issuez-mirror/<forge>-<host>-<owner>-<repo>` (not under
`refs/issues/`, so upstream ignores it). The next run sends only what
differs. Without it (a new clone, a deleted ref), the forge's current state
stands in: nothing is created twice, nothing that matches is rewritten.

Every write to the forge is followed by its record here before the next.
A run that stops in between (a crash, Ctrl-C, the network) leaves a marker
on the forge; the next run finds it and records it instead of posting
again. `--max-writes` (default 500) bounds one run; a rate limit stops it
cleanly. Both exit with 75 (`EX_TEMPFAIL`): run it again later and it
goes on. One run at a time: a second one finds the lock
(`issuez/forge-sync.lock` in the repository's git directory) and exits
with 75 too.

## Upstream

Ours and upstream's `git-issue-export` write the same records, so neither
duplicates the other's issues or comments (`zig build test-interop`
checks it on one stub forge). Upstream's export doesn't know about
mirrors: with an issue on two forges it reads only the newest
`Provider-ID`.

## Mirrors

```
git issue sync                   # the remote; the trusted mirrors in CI
git issue sync --mirror github   # this mirror too (repeatable)
git issue sync --no-remote       # the forges only, no git remote
git issue sync --no-mirror       # no mirror, also in CI
git issue sync --no-send         # nothing sent to the forge as you
git issue sync --dry-run         # what would change on the forges, and be sent
git issue mirror add https://codeberg.org/acme/app   # into .gitissuez, trusted here
git issue mirror remove codeberg                     # out of it, untrusted here
git issue mirror status          # trusted here, last change, what is there
git issue mirror trust           # trust the URLs .gitissuez names (asks; --all)
git issue mirror trust --off cb  # stop trusting one here
git issue mirror people          # logins no [person] names yet
git issue mirror link --list     # look-alikes waiting for a decision
```

`git issue sync github:owner/repo` (upstream's provider sync, two ways;
another instance as `forgejo:git.example.com/owner/repo`) mirrors this
repository with that one forge, without `.gitissuez`. A URL there names
a git remote, as for any sync. GitLab and Azure DevOps stay upstream's.

### Setting it up

`git issue mirror add <address>` adds a forge: its web or git URL as
you'd open it, or `forge:owner/repo`, `forge:host/owner/repo`. It writes
`.gitissuez`, trusts the forge in this clone and says what's next: the
`git issue auth login --host` to run when no token is at hand, a dry run,
and committing `.gitissuez`. `--name` names it (else after its host:
`github`, `codeberg`), `--primary` makes it the primary, `--forge
gitea` or `forgejo` says what runs a host it doesn't know.

```
git issue mirror add https://github.com/acme/app --primary
git issue mirror add https://git.example.com/acme/app --forge forgejo --name example
```

In the terminal UI, `F` does the same: add a forge from one of the git
remotes or a URL (an unknown host asks which forge runs it), pick the
primary, change the settings. Or by hand: the forges go into
[`.gitissuez`](config.md), committed with the code:

```
[mirrors]
	primary = github         # this repository's #n follow GitHub's

[mirror "github"]
	url = github:acme/app

[mirror "codeberg"]
	url = forgejo:acme/app   # Codeberg; another instance: forgejo:git.example.com/acme/app

[person "ada"]
	name = Ada Lovelace
	email = ada@acme.org
	github = ada
	codeberg = ada-l
```

Only what differs from the defaults ([config.md](config.md) lists them).
A mirror's name is for good: its state, its trust and the people's logins
go by it.

Then, in the clone that runs it:

```
git issue auth login                     # the primary's host, else the remote's
git issue auth login --host codeberg.org
git issue mirror status                  # the URLs, and whether they are trusted here
git issue mirror trust --all             # records them in this clone's git config
git issue sync --no-remote --dry-run     # what would change on the forges
git issue sync --no-remote               # run the trusted mirrors
```

A mirror runs only once this clone trusted its URL (a pull request could
otherwise point one at someone else's repository). `mirror trust` without
names lists the URLs and asks on a terminal; elsewhere it takes `--all`. Outside CI a plain
`git issue sync` runs it only with `git config issue.mirrorOnSync true`,
for a clone that mirrors with a bot's token ([In a clone](#in-a-clone)). If one forge is private
and another public, the run refuses until
`git config issue.mirror.<name>.allowPublic true` says the public one may
show the private one's issues. Selecting only a public mirror does not
bypass this check: a configured source whose visibility was not checked
is treated as potentially private, and so is a git remote that isn't one
of the mirrors run (another server, a path): its issues may be private
too. Standalone export and contributor delivery use the same check.

### The hub

This repository is the hub: every forge is compared with it, never with
another forge. A sync:

1. merges from the git remote (the one named, else `git config
   issue.remote`, else origin; none with `--no-remote`): other clones'
   issues, and the mirror states other hosts pushed;
2. syncs milestones (the catalog and each forge's);
3. lists what changed on each forge since the last run (every issue on
   the first run, with `--full`, and once a day), then pulls them: a
   migrated copy after its source;
4. applies what changed on all of them, in time order;
5. downloads images the forges host into attachments;
6. pushes the hub's state to every forge, a second time when copies were
   made on a later forge (their links go into the header lines on the
   earlier ones) or images were uploaded;
7. mirrors reactions, sub-issues and blockers;
8. pushes to the git remote.

What a forge showed when a run last looked is kept per mirror in
`refs/issuez-mirror/<name>` (not under `refs/issues/`, so upstream ignores
it). A change on a forge is what differs from that snapshot. A run adds one
commit to it, and none when nothing changed, so a cron job every few
minutes doesn't grow it (or the remote it is pushed to) by itself. Its
time of the last run is that of the last run that changed something.

A run lists only the issues updated on each forge since the last listing
(with ten minutes of overlap, for clocks a little apart): a run with
nothing to do reads one page of each forge's issues instead of one per
100. Some changes there don't move an issue's update time: deletes,
transfers, reactions, and on some forges comment edits and sub-issue
links. They come in with a listing of every issue, which a run does once
a day (the state's `full` time), or now with `--full`.

### Who wins

- **Scalars** (title, description, state, milestone, priority, workflow
  state): the latest change wins, everywhere. A forge's time comes from its
  timeline. A change here counts from when the mirror first saw it, never
  before the last run that changed something, so a clock that is off or an old commit pushed late
  doesn't win against a newer forge change. The hub keeps the record of
  every change; what lost is pushed over.
- **Sets** (labels, assignees): adds and removes, not the whole set, so an
  add on one forge and a remove on another both survive.
- **Comments**: new ones are added, edits are taken by time, deletes only
  for comments the forge used to show.
- **Rules here win**: a forge closing a parent whose sub-issues are open
  here doesn't close it here; the push reopens it there.

No run creates conflicts in this repository, and a run that stops halfway
loses nothing: what it didn't take, the next run sees again.

### Identities

A person is one identity across forges: `[person]` sections map their
logins (`git issue mirror people` lists the logins seen that no section
names, ready to paste). Changes are written here as the person who made
them, with their name and email from the section, else the forge's
noreply address. On GitHub, body and comment edits are credited to the
editor GraphQL names; where a forge doesn't say, the author is credited and
the commit says "(edited on Codeberg)".

On a forge everything is written by the mirror's account: a copy starts
with a hidden marker and one line naming its author, where it was written
and where else it is:

```
<!-- git-issue:issue=8a1c…-uuid -->
_Opened by **Ada Lovelace** on [GitHub #12](https://github.com/acme/app/issues/12) · also on [Gitea #7](https://gitea.com/acme/app/issues/7)_

The description.
```

An issue opened here says `_Opened by **Ada Lovelace** · also on
[Codeberg #12](…)_`, and a comment `_**Bob** wrote on [GitHub](…):_`.
When the issue reaches another forge, the line on the earlier copies gets
its link. Text read back from a forge loses marker and line again.
`@login` mentions become the person's login on each forge (or their name,
where they have none), and `#12` the issue's number there: numbers differ
between forges, so a reference to an issue a forge doesn't have becomes a
URL.

### What is mirrored

| What | How |
| --- | --- |
| Title, description, state and reason | latest wins |
| Labels, assignees | adds and removes |
| Priority, workflow state | as prefixed labels (`priority:high`, `status:review`; `mirrors.priorityLabel`, `workflowLabel`) |
| Milestones | as objects: name, description, due date, open or closed; renames follow |
| Comments | new, edited, deleted |
| Reactions | each person's own; the mirror's account shows an emoji where someone not on that forge reacted |
| Sub-issues | GitHub's sub-issues; on Forgejo, which has none, the parent depends on the child |
| Blockers | GitHub's and Forgejo's dependencies |
| Images | uploaded to Forgejo; on GitHub, a link into the repository's LFS when the run's git remote is that repository, else a note; images on a forge become attachments here |
| Closes by commits | a close by a commit whose `fixes #n` names another issue (numbers differ) is undone |
| Hidden comments | a comment a moderator hid on GitHub (spam, abuse, off-topic...) is deleted here and on the other forges, and stays hidden on GitHub; unhidden there, it is restored here. Seen in the daily full listing (hiding moves no update time). The other forges, which deleted it, don't get it back |
| Locks | a conversation locked on a forge is locked here (`X-Locked`) and on the others, and the other way; GitHub takes only its own reasons (off-topic, too heated, resolved, spam). New comments from here on a locked issue wait until it is unlocked: the mirror's account could write behind the lock |

Milestones are never deleted: one a forge no longer has is retired here, a
retired one is closed on the forges.

### Pairing

An issue here and on a forge are the same when this repository has a
`Provider-ID` for it there (upstream's record), when the forge's copy has
the hub's marker (a run that stopped before writing the record), or for a
Forgejo repository migrated from GitHub, by the migration's numbers and
title. A marker counts only on what the mirror's own account wrote there,
now or before (a token switched: the state keeps each account it wrote
as). On anyone else's issue or comment it is dropped and the text taken
as theirs, so nobody can claim an issue or comment here by copying its
marker; a run reports how many it dropped. Except one way: someone who
can't push can send what they wrote in their clone through the forge,
as themselves, with a marker naming its ID there. An issue whose marked
UUID is new here (no issue has it, none was purged) is imported under it,
so references in their clone stay right; a comment whose marker names a
commit not here is imported with `X-Sent-Commit` naming it. Anything else
marked by them is an ordinary issue or comment of theirs (see
[Without push access](#without-push-access) for the clone's side).

Issues that only look alike (same title, opened within a minute) are
neither imported nor sent: `git issue mirror link --list` shows them,
`git issue mirror link` pairs them and `--reject` keeps them apart.

### Safety

- **Deletes**: only an issue the forge answers 404 or 410 for counts as
  deleted (with `mirrors.deletions = mirror`, the default, it is deleted
  here and on the other forges; `hub` deletes it here only). A redirect is
  a transfer: the issue stays here and the number is marked as gone.
  More than `mirrors.maxDeletes` (10) in one run wait for `--confirm`,
  counted per forge for deletes made here (issues, and comments a forge
  still has); `git issue sync` exits with 2 meanwhile. Forgejo and Gitea
  delete issues for repository admins only: with less, the copy is closed
  with a note, as on GitHub.
- **Budget**: at most `mirrors.maxWrites` (500) writes per forge and run.
  A big repository takes several runs.
- **One run at a time**: a second one finds the lock
  (`issuez/forge-sync.lock` in the repository's git directory, held by
  the running process and released when it ends, also when it crashes)
  and exits with 75.
- **Lost state**: deleting `refs/issuez-mirror/*` pairs everything again
  from records and markers; nothing is doubled.

### In a clone

Trusting a mirror only allows its URL; it doesn't run it. A mirror
writes with the token it finds, and a mirror's token must be a bot's
([auth.md](auth.md)), so outside CI a plain `git issue sync` (and `y` in
the terminal UI) runs none: name one with `--mirror`, run the forges
only with `--no-remote` (`m` in the terminal UI), or set
`git config issue.mirrorOnSync true`. In CI (`CI` set) a plain sync runs
the mirrors this clone trusts, unless `issue.mirrorOnSync` is `false`.

They run between the merge and the push, so what the forges changed
reaches the remote in the same command. Sync prints only what changed or
failed on the forges. When it runs mirrors, the ones not trusted here are
skipped, named in one note (one named with `--mirror` must be trusted,
and so must one of them for `--no-remote`). `--no-mirror` skips them
once. It doesn't stop sending your own as you (below): `--no-send` does.

### Without push access

Someone who can read the repository but not push to it works in their
clone as usual; `git issue sync` sends their own writes to the forge,
as them, and the repository's mirror brings them in:

- When a push is refused, sync asks the forge (`.gitissuez`'s primary
  mirror, else the remote's forge) whether you may push there. If not, it
  asks once: "You can't push to acme/app. Send your issues and comments
  to GitHub as @you?" The answer is kept in git config
  `issue.<remote>.send`; without a terminal, sync prints the line to set.
  With `true`, sync and push send in place of the push (also with
  `--no-mirror`); `--no-send` pushes instead, that time. Sending takes
  your token (`git issue auth login`, docs/auth.md). `--dry-run` says
  what would go ("Would send 1 issue, 2 comments to acme/app as you").
- What goes, with `git issue sync` or `push`: issues you opened, with
  their title and description; on your own issues the title,
  description, close (with a reason) and reopen; your comments, their
  edits and deletes; your reactions on any issue or comment. A marker
  names the issue's UUID or the comment's commit, so the mirror takes
  them under the same IDs. What was sent is recorded in
  `refs/issuez-sent/<remote>/` (never pushed), so nothing goes twice.
- What the forge wouldn't take from you fails at once, in the CLI, MCP
  and the terminal UI: labels, assignees, milestones, dates and other
  fields, others' issues and comments, comments on a locked issue,
  deletes, attachments. `--local` writes it anyway, here only.
- Until the mirror has run, `ls`, `show` and the terminal UI mark what was
  sent as waiting for the forge's repository; `--json` has `"waiting"`.
- Once the remote has the mirror's copy with everything sent (the issue
  imported from the forge issue it was sent as, each comment with
  `X-Sent-Commit` naming it, each edit from you), sync takes that copy in
  place of the local one, without a merge or quarantine; the local tip is
  kept in `refs/issuez-sync/<remote>/replaced/`. Until then the local
  issue waits as it is. A local change the forge can't carry, beside
  ones that went, quarantines the issue (`git issue quarantine`), since
  taking the remote's copy would lose it.
- The terminal UI asks the same question in a dialog after a refused
  push (`y`); Send sends at once. `F` shows the answer under this
  clone's settings (Send as you: auto, on, off) and changes it.

### As yourself, with push access

Without this, everything written here shows on the forges as the
mirror's account, with a line saying who wrote it. Someone with push
access posts their own as themselves instead, on their own, when all of
these hold:

- `.gitissuez` names a primary mirror, and this clone trusts it
  (`git issue mirror trust`): the mirror posts everything there anyway,
  so only who posts it changes;
- you saved a token for that forge (`git issue auth login`, or git's
  credential helper), not one from the environment or `--token`, nor
  `gh`'s or `gt`'s login;
- it isn't CI (`CI` unset);
- git config `issue.<remote>.send` is unset: `false` sends nothing, ever
  (and asks nothing), `true` sends in place of the push instead.

`--no-send` sends nothing for one run, and `git issue sync --dry-run`
says what would go. Without a saved token, sync says it didn't post as
you, and how to (`git issue auth login --host`) or to stop it
(`issue.<remote>.send false`); the terminal UI asks for the token once a
session.

`git issue sync` and `push` (and `y` in the terminal UI) send, as you,
before the push: issues you opened that the remote doesn't have
yet, your new comments, and later edits of the title, description and
state of what you posted there, and of your comments, and their deletes.
They are recorded here as the mirror records its own posts
(`Provider-ID`, `Provider-Comment-ID`), and the push hands the remote
those links: the mirror then takes your posts as the copies on that
forge, and posts its own only on the other forges. What you wrote before,
which the mirror posted, stays its to edit; reactions, labels and the
other fields go through the mirror as before. The summary says what was
posted as you.

If the mirror runs between the send and the push (an `issues` event
starting it within seconds), it takes your issue in from the forge under
its UUID, as for someone without push access, and the push takes the
remote's copy in place of yours.

### From cron

```
*/10 * * * * cd /srv/mirror/app.git && git issue sync --quiet
```

Cron isn't CI: that clone runs its mirrors with
`git config issue.mirrorOnSync true` (or `--mirror <name>` in the line).
A bare clone reads `.gitissuez` from `HEAD`. Exit status: 0 done; 1
something failed (what landed stays); 2 the setup (no mirrors, untrusted,
visibility) or held deletes; 75 try again later (rate limit, write budget,
another run). `--json` gives the result as one JSON object, also when it
fails: `exit_code`, the part that failed (`failed_phase`: `setup`,
`merge`, `send`, `mirror`, `push`, `publish-state`), per forge what came
in (`pulled`) and what went out (`pushed`, with each issue that failed),
deletes held (`held`), forges that failed or couldn't run (`failures`:
`target`, `error` such as `NotTrusted` or `Network`, `problem`), why the
run stopped or failed (`stopped`, `problem`), the forge a token would
have done more with (`sign_in`: `forge`, `host`, and `for`: `send`,
`push`, `mirror` or `as_you`; else null), and the git remote's part
(`remote`: `name`, `merged` by outcome, `pushed`; null with
`--no-remote`).

Codeberg allows few new issues in a short time (17 in 5 minutes): the
first run of a big repository stops with 75 and the next ones go on.

### In CI

[issuez-sync](https://github.com/EuroZig/issuez-sync) runs it in GitHub
Actions or Forgejo Actions: an issue's event mirrors that issue
(`--issue`), an hourly run what changed, a daily one every issue
(`--full`), and a run by hand takes a mode and `--dry-run`. A run in CI
starts from a fresh clone: `git issue sync` merges the remote's issues
and fetches the mirror states first, also in a dry run, so it compares
the forges with the hub. The mirror writes as a bot there: GitHub's run
token, and on other forges a dedicated account with a token limited to
the repository ([auth.md](auth.md#the-tokens-to-make)). `CI` being set,
nothing is posted as a person. This repository's own
[.github/workflows/issuez.yml](https://github.com/EuroZig/git-native-issuez/blob/main/.github/workflows/issuez.yml) is the
reference: every input set, every output read, the action and
git-native-issuez pinned to their latest releases.

### One issue, from an event

A run lists what changed on every forge. When a forge says which issue
changed (a webhook, a GitHub Actions `issues` or `issue_comment` event),
`--issue` runs for that one only: it is read by its number, pulled,
applied here and pushed to the other forges.

```
git issue sync --issue https://github.com/acme/app/issues/12
git issue sync --issue github#12          # by the mirror's name
git issue sync --issue 5ffb2ef            # an issue here
```

`--issue` takes several. An issue opened on that forge is imported and
sent on, like in a full run. Only the issues named are pushed: other
changes here wait for a full run, which has pulled the forges first. What
only a full listing shows (other issues deleted or transferred there,
look-alikes for `mirror link`) waits for it too, so keep the scheduled run.
A push of `refs/issues/*` (a clone's `git issue sync`) starts no GitHub Actions
workflow, which only branches and tags do: the scheduled run takes those.

### In the terminal UI

The sync panel (`Y`) lists the mirrors with their last change, how many
issues are there and whether they are trusted here; `m` runs the trusted
ones (`git issue sync --no-remote`), and a sync (`y`) runs them where a
plain `git issue sync` would. `F` opens the forges' setup: the
mirrors with their URL, primary (★) and trust, the `[mirrors]` settings
with their defaults, the people (`[person]`), the `[issue]` settings and
this clone's own: Send as you (`issue.<remote>.send` of the sync remote:
auto, on, off).
`a` adds a forge, `p` makes one the primary, `t` trusts it here or stops,
`d` removes a forge (with its logins in `[person]` sections) or a person,
`⏎` changes a URL, a setting or a person's name, email and logins. "Add the
people the forges saw" adds a `[person]` for each name behind logins no
one has yet, like `git issue mirror people`.
An issue's detail lists its URLs on the forges.

### Limits

- Pull requests aren't mirrored.
- A forge's edit history isn't: only its current text.
- Reactions are mirrored per person, not counted: the mirror's account
  stands in for everyone not on that forge.
- GitHub can't delete issues through its API: a deleted issue is closed as
  not planned there and its text replaced by a note.
