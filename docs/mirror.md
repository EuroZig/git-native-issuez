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
login that forge's noreply address names, the same login as on the
forge whose noreply address gave them, since people mostly keep theirs
and a forge assigns only people with access to the repository, then the
login that forge's profile gave with their email (to an import, kept in
the mirror state, or in the import's user cache), else the login another
forge's profile gave with it, taken over like a noreply login: their
`[person]`'s login on this forge, else the same login. A `[person]`
without a login on that forge isn't guessed. Pulls go the same way, so
unassigning someone on one forge unassigns them here and on the others. An assignee the forge won't take (not a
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
`github`, `codeberg`), `--alias` gives it a short name its issues' IDs
show with (`gh#40`), `--default` makes it the default, `--forge gitea`
or `forgejo` says what runs a host it doesn't know.

With one forge, issues go there. With several, the default is where
they go when one has to be picked (sending without push access, `#n`):
adding the second makes the first the default, unless `--default` says
otherwise. `primary`, its old name, is still read.

With several mirrors and no default, references imported from a forge
keep their source URL. Selecting only another mirror for a run still
uses the configured default's numbers for references.

```
git issue mirror add https://github.com/acme/app --alias gh
git issue mirror add https://git.example.com/acme/app --forge forgejo --name example
```

In the terminal UI, `F` does the same: add a forge from one of the git
remotes or a URL (an unknown host asks which forge runs it), pick the
default, change the settings. Or by hand: the forges go into
[`.gitissuez`](config.md), committed with the code:

```
[mirrors]
	default = github         # where issues go when one forge has to be picked

[mirror "github"]
	url = github:acme/app
	alias = gh               # its issues show as gh#40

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
git issue auth login                     # the default mirror's host, else the remote's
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
too. The error names the source it means. Standalone export uses the
same check. Contributor delivery doesn't: it sends only your own issues
and comments, and only to the default mirror.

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

An issue linked to a forge without such a snapshot was sent as you, or
imported, since the last run, or the state was lost. There a difference
alone doesn't say which side changed. So the first run takes in what the
forge says was changed there: the fields its timeline names, a close, a
lock never set here, and a text that no version here has. The later change
wins, by the times both sides give; everything else is this repository's
and goes there. Of labels and assignees only adds come in, and a copy the
mirror wrote counts as edited only where the forge names someone else as
its editor (GitHub).

A run lists only the issues updated on each forge since the last listing
(with ten minutes of overlap, for clocks a little apart): a run with
nothing to do reads one page of each forge's issues instead of one per
100. Some changes there don't move an issue's update time: deletes,
transfers, reactions, and on some forges comment edits and sub-issue
links. They come in with a listing of every issue, which a run does once
a day (the state's `full` time), or now with `--full`. `--incremental`
leaves it to another run: a pre-push hook's sync then lists only what
changed, while a scheduled one in CI lists every issue (a mirror's first
run lists them all the same). After two hosts ran at once, such a run
lists what changed since the earlier of their two listings.

A sync whose git remote is one mirror's own repository (a Forgejo
instance that is also `origin`) asks that forge's API whether the
remote's issue refs and mirror states moved, together with the run's
first reads, and fetches only when they did: a sync with nothing to do
takes under a second. `--no-mirror`, or a sync that runs no mirror, asks
a trusted one the same about the issue refs alone, and runs nothing on
the forge. Over `gh` or `gt`, without a token the forge takes, or with
any other remote, it fetches as before. A token store it doesn't use
(others may read it) is said once a sync, and a token from elsewhere
(`GH_TOKEN`) still asks.

A listing of every issue reads each one's comments (when the listing
counts some), reactions and links (Forgejo has no counts of them to skip
by), and its timeline once it changed there: over HTTP, eight of these
reads go at once, and the listing's pages where the forge says how many,
so a few hundred issues take about half a minute instead of several.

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

![A GitHub issue synced from Forgejo: its description starts with "Opened by JanBeelte on GitHub #41 · also on Forgejo #40", and a comment with "Jan Beelte wrote on Forgejo"](issuez-forge-sync.png)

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
| Labels, assignees | adds and removes. A label there that can't be one here (with a comma, or over the limit of 64) stays there. GitHub's label names ignore case: its `bug` is the hub's `Bug`, which keeps its spelling here and on the other forges |
| Priority, workflow state | as prefixed labels (`priority:high`, `status:review`; `mirrors.priorityLabel`, `workflowLabel`) |
| Milestones | as objects: name, description, due date, open or closed; renames follow. Forgejo's API can't clear a due date: one cleared here stays there, and doesn't come back. Two with one name here go as `v2` and `v2 (2)` there; while there are two, a title that is the name so (`v2 (3)`), a rename there included, is that name here |
| Comments | new, edited, deleted |
| Long text | GitHub takes 65536 characters in a description and 262144 bytes in a comment: longer, the copy there is cut, with a note that says so and how to read the whole (`git issue show`). The other forges get the whole. An edit of the cut copy on GitHub isn't taken in, note or no note (the mirror's state says which copies it cut): the whole text stays here and goes back |
| Reactions | each person's own; the mirror's account shows an emoji where someone not on that forge reacted |
| Sub-issues | GitHub's sub-issues; on Forgejo, which has none, the parent depends on the child. Forgejo's dependencies come in as blockers, as there is no telling them apart; a parent set here later for one of them reuses that dependency, and the hub keeps both (another mirror gets the blocker and the sub-issue) |
| Blockers | GitHub's and Forgejo's dependencies. Forgejo won't close an issue whose dependencies (its blockers, and on Forgejo its children) are open: the close waits there until they are closed, the rest of the issue goes, and the run exits 3. Closed here together, they close there in one run |
| Images | uploaded to Forgejo; on GitHub, a link into the repository's LFS when the run's git remote is that repository, else a note (`_(image not mirrored: shot)_`) that keeps, hidden, which attachment it stands for: an edit there brings the image back here, not the note; images on a forge become attachments here |
| Closes by commits | a close by a commit whose `fixes #n` names another issue (numbers differ) is undone |
| Hidden comments | a comment a moderator hid on GitHub (spam, abuse, off-topic...) is deleted here and on the other forges, and stays hidden on GitHub; unhidden there, it is restored here. Seen in the daily full listing (hiding moves no update time). The other forges, which deleted it, don't get it back |
| Locks | a conversation locked on a forge is locked here (`X-Locked`) and on the others, and the other way; GitHub takes only its own reasons (off-topic, too heated, resolved, spam). New comments from here on a locked issue wait until it is unlocked: the mirror's account could write behind the lock |

Milestones are never deleted: one a forge no longer has is retired here, a
retired one is closed on the forges.

A forge's milestone titles are kept apart, on every forge alike: GitHub
refuses a title it has, open or closed, and Forgejo's issues would name
either. A milestone here whose name the forge already uses for another one
(two clones each made a `v2`, or a retired `v2` is closed there) goes as `v2
(2)`, `v2 (3)`, ..., the first title free there, and its issues name that
title there. A run compares with the title it sent, so it isn't sent again,
and the milestone keeps its name here; a rename here gets a fresh free
title. With the name to itself (the other renamed), it gets the name there
too, and a `v2 (2)` made on a forge is a milestone of its own. A forge's two
milestones with one title come here as two (`git issue fsck` notes them).

### Pairing

An issue here and on a forge are the same when this repository has a
`Provider-ID` for it there (upstream's record), when the forge's copy has
the hub's marker (a run that stopped before writing the record), or for a
Forgejo repository migrated from GitHub, by the migration's numbers and
title. A marker counts only on what the mirror's own account wrote there,
now or before (a token switched: the state keeps each account it wrote
as). On anyone else's issue or comment it is dropped, with any more
markers behind it, and the text taken as theirs, so nobody can claim an
issue or comment here by copying its marker; a run reports how many it
dropped. Except one way: someone who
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
- **Two hosts at once** (CI and a clone of yours, say): each keeps its own
  `refs/issuez-mirror/<name>`, and the second to push brings both together:
  the other's, and of its own what the forge doesn't show again (images
  uploaded, creates begun, the accounts it wrote as). The next run lists
  every issue once for the rest. 75 only when another host is ahead three
  times in a row, or the state there is another repository's.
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

- When a push is refused, sync asks the forge whether you may push there:
  `.gitissuez`'s mirror; with several, the default, else the one on the
  remote's forge; with none, the remote's forge. The mirror must be
  trusted here (`git issue mirror trust`); with several and none of them
  the default or the remote's, sync says to set `[mirrors] default`. If
  you may not push, it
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

- `.gitissuez` names a mirror to send to (the only one; with several,
  the default, else the one on the remote's forge), and this clone trusts
  it (`git issue mirror trust`): the mirror posts everything there anyway,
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
visibility) or held deletes; 3 only items a forge refused failed: a
blocker or sub-issue (GitHub's limit of 100 sub-issues, say), a
reaction (one the instance doesn't allow), an image (too large), a
milestone, or a close Forgejo holds while the issue's dependencies are open; everything else landed and
the next run sends them again, so a hook can let 3 pass; 75 try again later (rate limit, write budget,
another run), when nothing else failed.
`--json` gives the result as one JSON object, also when it
fails: `exit_code`, the part that failed (`failed_phase`: `setup`,
`merge`, `send`, `mirror`, `push`, `publish-state`), per forge what came
in (`pulled`) and what went out (`pushed`, with each issue that failed,
`refused` when the forge refused it for good),
issues linked to the catalog milestone their milestone names
(`milestones_linked`), issues an `--event` showed the mirror had seen
(`current`), deletes held (`held`), forges that failed or couldn't run
(`failures`:
`target`, `number`, `error` such as `NotTrusted` or `Network`, `problem`,
and `refused`, true for one item a forge refused), the relations
written, or with `--dry-run` to write (`links`: `target`, `number`,
`other`, `kind` `blocked_by` or `child`, `add`), with `--dry-run` the
run's other writes in words (`planned`: `target`, `number`, `what`:
milestones, before the push; images in and out and reactions, after
it), why the
run stopped or failed (`stopped`, `problem`), the forge a token would
have done more with (`sign_in`: `forge`, `host`, and `for`: `send`,
`push`, `mirror` or `as_you`; else null), and the git remote's part
(`remote`: `name`, `merged` by outcome, `pushed`, and `patches` whose
branches moved there, each its `id` with the new `revision`, or
`merged_by` and what it `closes`: `id`, `title`, `result` `closed`, `done`,
`missing` or `refused` with the `problem`; null with `--no-remote`).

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
nothing is posted as a person. This repository's own setup is the
reference ([below](#the-reference-setup)).

### The reference setup

This project mirrors its own issues to GitHub with issuez-sync, and its
setup is the reference: one step per kind of run, every input of the
action set in the run by hand, every output read, the action and
git-native-issuez pinned to their latest releases (`@v1` and
`version: latest` follow them instead). `.gitissuez` names the forge:

```ini
# The forges this repository's issues are mirrored to (docs/config.md).
# .github/workflows/issuez.yml keeps them the same with issuez-sync.
[mirror "github"]
	url = github:EuroZig/git-native-issuez
	alias = gh
```

[`.github/workflows/issuez.yml`](https://github.com/EuroZig/git-native-issuez/blob/main/.github/workflows/issuez.yml):

```yaml
name: issuez

# This repository's issues live in its git (refs/issues/*). This workflow
# keeps them and the GitHub issues the same, both ways, with the issuez-sync
# action (https://github.com/marketplace/actions/issuez-sync); the forges
# are named in .gitissuez. It is also the reference for using the action:
# every input is set in the "By hand" step, every output read in the last.
#
# Both versions are pinned to the latest releases: the action's tag
# (EuroZig/issuez-sync@v1.3.0) and git-native-issuez's (version). A release
# updates them (CONTRIBUTING.md, Releasing). @v1 would follow every 1.x
# release of the action, and version: latest every release of
# git-native-issuez.

on:
  issues:                          # what the mirror carries, not pins or types
    types: [opened, edited, deleted, transferred, closed, reopened, labeled, unlabeled,
            assigned, unassigned, milestoned, demilestoned, locked, unlocked]
  issue_comment:
  repository_dispatch:             # another forge's issue events, by its own workflow
    types: [issuez-sync]
  schedule:
    - cron: "17 * * * *"           # hourly: what changed
    - cron: "41 3 * * *"           # daily: every issue
  workflow_dispatch:
    inputs:
      mode:
        type: choice
        options: [incremental, full, issue]
        default: incremental
      issue:
        description: "Mode issue: its URL, <mirror>#<n> or #n"
      dry-run:
        type: boolean
        description: "Show what would change, change nothing"
      confirm:
        type: boolean
        description: "Let through deletes mirrors.maxDeletes held"
      args:
        description: "More options for git issue sync, e.g. --max-writes 100"
      fail-on-retry:
        type: boolean
        description: "Fail on exit 75 (try again later) instead of a warning"
      fail-on-refused:
        type: boolean
        description: "Fail on exit 3 (only items a forge refused) instead of a warning"

permissions:
  contents: write                  # push refs/issues/* and the mirror states
  issues: write                    # the GitHub mirror, with the job's token

concurrency:
  group: issuez-sync               # one run at a time: each pulls and pushes
  cancel-in-progress: false

jobs:
  mirror:
    runs-on: ubuntu-latest
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@v7

      # An issue's event mirrors that issue within a minute. A comment on a
      # pull request mirrors nothing.
      - name: The event's issue
        id: event
        if: >-
          github.event_name == 'issues' ||
          (github.event_name == 'issue_comment' && !github.event.issue.pull_request)
        uses: EuroZig/issuez-sync@v1.3.0
        with:
          version: '0.10.2'
          mode: issue
          issue: ${{ github.event.issue.html_url }}

      # Codeberg, another Forgejo or Gitea: a workflow there posts a
      # repository_dispatch with the issue's URL (the action's README,
      # "Fully event driven").
      - name: Another forge's issue
        id: dispatch
        if: github.event_name == 'repository_dispatch'
        uses: EuroZig/issuez-sync@v1.3.0
        with:
          version: '0.10.2'
          mode: issue
          issue: ${{ github.event.client_payload.issue }}

      - name: Hourly, what changed
        id: hourly
        if: github.event.schedule == '17 * * * *'
        uses: EuroZig/issuez-sync@v1.3.0
        with:
          version: '0.10.2'
          mode: incremental

      # Deletes, transfers and reactions don't move an issue's update time.
      - name: Daily, every issue
        id: daily
        if: github.event.schedule == '41 3 * * *'
        uses: EuroZig/issuez-sync@v1.3.0
        with:
          version: '0.10.2'
          mode: full

      # Every input, with what it does; the values left as they are are
      # the defaults.
      - name: By hand
        id: by-hand
        if: github.event_name == 'workflow_dispatch'
        uses: EuroZig/issuez-sync@v1.3.0
        with:
          # git-native-issuez to run: latest, a release, or HEAD (main,
          # built with Zig and cached by commit).
          version: '0.10.2'
          # With version HEAD: the branch to build, e.g. a pull request's.
          ref: main
          # incremental, full or issue; no default, each step says.
          mode: ${{ inputs.mode }}
          # Mode issue: URLs on a mirror's forge, <mirror>#<n>, or issues
          # here (ID prefix, #n), space or line separated.
          issue: ${{ inputs.issue }}
          # One "<mirror>: <token>" per line, by the mirror's name in
          # .gitissuez, for the forges other than this one: a Codeberg
          # mirror would take "codeberg: ${{ secrets.CODEBERG_TOKEN }}".
          tokens: ''
          # For the mirrors on this forge that tokens leaves out.
          token: ${{ github.token }}
          dry-run: ${{ inputs.dry-run }}
          confirm: ${{ inputs.confirm }}
          # sync runs git issue sync; none only installs git-issue on PATH.
          command: sync
          args: ${{ inputs.args }}
          # A dedicated mirror account's login, whose writes start runs that
          # end at once; the job's token starts none.
          skip-actor: ''
          fail-on-retry: ${{ inputs.fail-on-retry }}
          fail-on-refused: ${{ inputs.fail-on-refused }}
          working-directory: .
          # Who issues are written as, when the repository has no identity.
          git-user-name: github-actions[bot]
          git-user-email: 41898282+github-actions[bot]@users.noreply.github.com

      # Every output, of whichever step ran. The job summary already shows
      # what came in from and went out to each forge.
      - name: Outputs
        if: always()
        env:
          VERSION: ${{ steps.event.outputs.version || steps.dispatch.outputs.version || steps.hourly.outputs.version || steps.daily.outputs.version || steps.by-hand.outputs.version }}
          MODE: ${{ steps.event.outputs.mode || steps.dispatch.outputs.mode || steps.hourly.outputs.mode || steps.daily.outputs.mode || steps.by-hand.outputs.mode }}
          EXIT_CODE: ${{ steps.event.outputs.exit-code || steps.dispatch.outputs.exit-code || steps.hourly.outputs.exit-code || steps.daily.outputs.exit-code || steps.by-hand.outputs.exit-code }}
          CHANGED: ${{ steps.event.outputs.changed || steps.dispatch.outputs.changed || steps.hourly.outputs.changed || steps.daily.outputs.changed || steps.by-hand.outputs.changed }}
          RESULT: ${{ steps.event.outputs.result || steps.dispatch.outputs.result || steps.hourly.outputs.result || steps.daily.outputs.result || steps.by-hand.outputs.result }}
        run: |
          echo "git-issue $VERSION, mode $MODE, exit $EXIT_CODE, changed: $CHANGED"
          printf '%s\n' "$RESULT" | jq -c '{failures}' 2>/dev/null || true
```

Start a new setup with a run by hand and `dry-run` on, which shows in
the job summary what would come in and go out. For another forge, add it
to `.gitissuez` and its token to `tokens`, by the mirror's name
(`codeberg: ${{ secrets.CODEBERG_TOKEN }}`): the job's own token only
covers the forge the workflow runs on.

| Input | Default | What |
| --- | --- | --- |
| `version` | `latest` | git-native-issuez to run: `latest`, a release (`0.10.2`), or `HEAD` (main, built and cached by commit) |
| `ref` | `main` | with `version: HEAD`, the branch to build |
| `mode` | (required with `sync`) | `incremental` (what changed), `full` (every issue) or `issue` (the issues in `issue`) |
| `issue` | | mode `issue`: URLs on a mirror's forge, `<mirror>#<n>`, or issues here (ID prefix, `#n`) |
| `tokens` | | one `<mirror>: <token>` per line, for the forges other than the one the workflow runs on |
| `token` | the job's token | for the mirrors on the workflow's own forge that `tokens` leaves out |
| `dry-run` | `false` | show what would change, change nothing |
| `confirm` | `false` | let through deletes `mirrors.maxDeletes` held |
| `command` | `sync` | `none` only installs `git-issue` on `PATH` |
| `args` | | more options for `git issue sync` (`--max-writes 100`) |
| `skip-actor` | | a dedicated mirror account's login: runs its writes start end at once |
| `fail-on-retry` | `false` | fail on exit 75 (try again later) instead of a warning |
| `fail-on-refused` | `false` | fail on exit 3 (only items a forge refused) instead of a warning (issuez-sync 1.3.0 and later) |
| `working-directory` | `.` | the checked-out repository |
| `git-user-name`, `git-user-email` | github-actions[bot] | who issues are written as, when the repository has no identity |

| Output | What |
| --- | --- |
| `version` | the installed `git-issue` version |
| `mode` | what the run did: `incremental`, `full`, `issue` or `none` |
| `exit-code` | `git issue sync`'s exit status: 0 done, 1 failed, 2 setup, 3 items refused, 75 try again later |
| `changed` | `true` when the run changed something here or on a forge |
| `result` | `git issue sync --json`'s result |

#### GitHub and Codeberg

The reference setup runs on GitHub, with GitHub as the default. Codeberg
(or another Forgejo or Gitea) joins it with three changes:

1. Name it in `.gitissuez`, GitHub staying the default
   (`git issue mirror add https://codeberg.org/acme/app` writes both):

   ```ini
   [mirrors]
       default = github

   [mirror "codeberg"]
       url = forgejo:acme/app
   ```

2. Give the workflow a token for it, of a dedicated mirror account with
   access to that repository only ([auth.md](auth.md#the-tokens-to-make)):
   a secret `CODEBERG_TOKEN`, and in every step that syncs

   ```yaml
             tokens: |
               codeberg: ${{ secrets.CODEBERG_TOKEN }}
   ```

   The hourly and daily runs then pick up what changed on Codeberg too.

3. To mirror a Codeberg issue within a minute, as GitHub's own events do,
   let Codeberg's events start GitHub's run: enable Actions for the
   Codeberg repository (its settings, Units) and add
   `.forgejo/workflows/issuez-dispatch.yml` there. It posts a
   `repository_dispatch`, which the reference workflow's "Another forge's
   issue" step takes. `ISSUEZ_DISPATCH_TOKEN` is a fine-grained GitHub
   token for the one repository with *Contents: read and write* (Forgejo
   refuses secret names starting with `GITHUB_`):

   ```yaml
   on:
     issues:
     issue_comment:
   jobs:
     dispatch:
       if: github.event.issue.pull_request == null
       runs-on: codeberg-tiny          # Codeberg's hosted runners; any runner does
       steps:
         - env:
             TOKEN: ${{ secrets.ISSUEZ_DISPATCH_TOKEN }}
             ISSUE: ${{ github.event.issue.html_url }}
           run: |
             curl -fsS -X POST https://api.github.com/repos/acme/app/dispatches \
               -H "Authorization: Bearer $TOKEN" \
               -H "Accept: application/vnd.github+json" \
               -d "{\"event_type\":\"issuez-sync\",\"client_payload\":{\"issue\":\"$ISSUE\"}}"
   ```

   The mirror's own writes on Codeberg start it too; the run they cause
   finds nothing to do. With a dedicated mirror account, skip them with
   `github.actor != '<the account>'` in the `if`.

#### On Codeberg

Without GitHub Actions, the same action runs in Forgejo Actions, from its
copy on Codeberg (the same tags). In `.forgejo/workflows/issuez.yml` of
the Codeberg repository, with Codeberg as the default in `.gitissuez`,
`CODEBERG_TOKEN` the mirror account's token there and, for a GitHub
mirror, `GH_MIRROR_TOKEN` a token of a GitHub mirror account with
*Issues: read and write* on that repository:

```yaml
name: issuez
on:
  issues:
  issue_comment:
  schedule:
    - cron: "17 * * * *"
    - cron: "41 3 * * *"
  workflow_dispatch:
concurrency:
  group: issuez-sync
  cancel-in-progress: false
jobs:
  mirror:
    if: github.event.issue.pull_request == null
    runs-on: codeberg-tiny
    steps:
      - uses: https://data.forgejo.org/actions/checkout@v4
      - uses: https://codeberg.org/EuroZig/issuez-sync@v1
        with:
          mode: ${{ github.event.issue && 'issue' || (github.event.schedule == '41 3 * * *' && 'full' || 'incremental') }}
          issue: ${{ github.event.issue.html_url }}
          token: ${{ secrets.CODEBERG_TOKEN }}
          tokens: |
            github: ${{ secrets.GH_MIRROR_TOKEN }}
```

Codeberg's hosted runners (`codeberg-tiny`) must be enabled for the
repository; a runner of your own works with its label instead. Start with
a run by hand with `dry-run: true` added.

### One issue, from an event

A run lists what changed on every forge. When a forge says which issue
changed (a webhook, a GitHub Actions `issues` or `issue_comment` event),
`--issue` runs for that one only: it is read by its number, pulled,
applied here and pushed to the other forges.

```
git issue sync --issue https://github.com/acme/app/issues/12
git issue sync --issue github#12          # by the mirror's name, or its alias (gh#12)
git issue sync --issue 5ffb2ef            # an issue here
```

`--issue` takes several. An issue opened on that forge is imported and
sent on, like in a full run. Only the issues named are pushed: other
changes here wait for a full run, which has pulled the forges first. What
only a full listing shows (other issues deleted or transferred there,
look-alikes for `mirror link`) waits for it too, so keep the scheduled run.
`--event <file>` hands the run the event's payload (`$GITHUB_EVENT_PATH`
in GitHub and Forgejo Actions). When the mirror's state saw that issue
there as late or later (its `updated_at`), with as many comments (and a
comment event's comment with the same text), the event brings nothing
new: the run reads nothing of it from any forge and counts it in
`current`. That is the run a write of the mirror's own starts, or one
whose change an earlier run already took in. A delete, a transfer or a
pull request's event is always read. What changed here for that issue
then goes with the next run. `--issue` is resolved after the merge from
the remote, so an ID names an issue another clone pushed too.

```
git issue sync --issue "$URL" --event "$GITHUB_EVENT_PATH"
```

A push of `refs/issues/*` (a clone's `git issue sync`) starts no GitHub Actions
workflow, which only branches and tags do: the scheduled run takes those.

### In the terminal UI

The sync panel (`Y`) lists the mirrors with their last change, how many
issues are there and whether they are trusted here; `m` runs the trusted
ones (`git issue sync --no-remote`), and a sync (`y`) runs them where a
plain `git issue sync` would. `F` opens the forges' setup: the
mirrors with their URL, the default (★, with several) and trust, the `[mirrors]` settings
with their defaults, the people (`[person]`), the `[issue]` settings and
this clone's own: Send as you (`issue.<remote>.send` of the sync remote:
auto, on, off).
`a` adds a forge, `p` makes one the default, `t` trusts it here or stops,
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
