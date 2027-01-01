# Compatibility with upstream

git-native-issuez is a drop-in for
[git-native-issue](https://github.com/remenoscodes/git-native-issue)
v1.3.3. The git format is the same and stays the same. The commands here
accept every upstream option with the same short and long forms. Where the
CLI behaves differently, it is on purpose, and this page says why.

`zig build test-upstream-suite` runs upstream's own tests against this
`git-issue`. `test/upstream-allowlist.txt` lists every test it fails on
purpose, with the reason.

## Provider bridges

`git issue import` reads GitHub, Gitea and Forgejo (over HTTP with a
token, or with `gh` and `gt` as upstream does; [auth.md](auth.md)), with
upstream's provider strings and options, and writes the
`Provider-ID` and `Provider-Comment-ID` trailers exactly as upstream's
bridges do: each tool's re-import of the other's import adds nothing on
the forges' own instances. On another (`--url`) this tool reads
upstream's IDs as its own, but its import and its mirrors write that
instance into theirs, which upstream doesn't take as its own
([format.md](format.md)): upstream's import there again duplicates them.
What it does differently is in [import.md](import.md). Importing from
GitLab or Azure DevOps stays upstream's: run its `git-issue-import`.

`git issue export` writes to GitHub, Gitea and Forgejo, with upstream's
provider strings, `--dry-run` and `--cross-platform`, and upstream's
record commits (`Record export to GitHub #12` with `Provider-ID`, `Record
export of comment ...` with `Provider-Comment-ID` and `Exported-Commit`):
neither tool's export duplicates the other's. It sends only what changed
since the last one, and deleted issues and comments too
([mirror.md](mirror.md)).

Provider `sync` (both ways) is ours for GitHub, Gitea and Forgejo:
`git issue sync github:owner/repo` mirrors this repository with that forge
([mirror.md](mirror.md)), and `git issue sync` keeps several the same
with the git remote, from `.gitissuez`.
Both write upstream's records, so upstream's `git-issue-sync` and ours see
the same pairs. GitLab and Azure DevOps stay upstream's; contributions are
welcome. `Parent-ID` is read and kept, never written.

`git issue sync` without a provider syncs with a git remote
(`git issue sync origin`, or the default one) and runs the mirrors
`.gitissuez` names; with one (anything with a `:`), it is the provider
sync above.

The `git-issue-<command>` entry points installed here never include
`import`, `export` or `sync`, so upstream's stay reachable when both tools
are installed.

## All commands

- `-h`/`--help` on a command prints to stdout and exits 0. Upstream exits
  1. Asking for help is not an error.
- A usage error prints `error: ...` and a `Run 'git issue X --help'` hint to
  stderr, instead of the full usage text on stdout, so stdout stays clean
  for scripts.
- Words after `--` are kept as arguments instead of being dropped.
- A missing identity gives upstream's messages (`fatal: user.name not set`,
  exit 128), looked up the same way (`GIT_AUTHOR_*`, then
  `GIT_COMMITTER_*`, then config). Like upstream, git is not allowed to
  invent an identity from the login name and hostname.
- When a concurrent write moves an issue, the write is rebuilt on the new
  tip and retried at once. Upstream sleeps and re-points its old commit,
  which can lose the other write.
- Lengths and counts are bounded (state, title, body, trailer values,
  labels). Upstream has no limits.
- `help` is a command and `version -h` prints help.

## create

- A body whose last paragraph would be read as trailers is refused.
  Upstream lets it add trailers to the root commit.
- Extra options for planning: `--parent`, `--blocked-by`, `--start`,
  `--due`, `--estimate` and `--workflow` (also on `edit`). Each writes an
  `X-` trailer ([format.md](format.md) §3) that upstream keeps and shows as
  a plain trailer line.
- `-a` also takes `<uuid> <email>`, which names a person independently of
  their address. An email with a comma is refused, which upstream lets
  pass: `X-Assignees` separates the assignees by one.
- Writes that would break the hierarchy are refused: a parent or blocker
  loop, a missing or deleted parent, an open issue under a closed one.
- `--milestone <name>` links the milestone of that name
  ([format.md](format.md) §6) when exactly one open milestone has it, and
  writes `X-Milestone-Id` next to `Milestone`. Otherwise the name is
  written as plain text, as upstream does. `--milestone-id <id or name>`
  links a milestone and fails if there is none. `--milestone-mode inherit`
  takes the parent's milestone, `--milestone-mode none` (or
  `--no-milestone`) none at all. A completed or retired milestone can't be
  linked, and open work can't go into a completed one.

## ls

- `-f full` prints labels normalized (`bug, ui`), as upstream writes them,
  rather than the raw trailer text.
- Assignee, priority and milestone come from the whole history (see
  [format.md](format.md) §4), so after merges they can differ from
  upstream's "last trailer found".
- `--conflicts` lists issues with concurrent writes, and which value won.
- Without `--state`, every issue that isn't done is listed: `closed` and
  the states in `git config issue.doneStates` (default `wontfix,
  duplicate`) are done, so `in-review` is listed too. Upstream lists `open`
  only; `--state open` still does.
- `--assignee <email>` also matches a `<uuid> <email>` value.
- `--problems` lists issues with problems (a parent or blocker that is
  missing or loops back, a missing or retired milestone, an invalid value,
  ...), each with the problem, in
  any state unless `--state` is given.
- Deleted issues are left out. `--deleted` lists only them. Upstream doesn't
  know about deletion and lists them.
- Patches ([format.md](format.md) §12) are left out. `--kind patch` lists
  them, `--kind all` both. To upstream they are issues, and listed.

## show

- Unknown options after the ID are rejected. Upstream ignores them.
- `Fixed-By`, `Release`, `Reason`, the planning fields (parent, blockers,
  dates, estimate, workflow state), other fields and conflicts are shown.
- Edited comments show their current text, deleted ones are left out, and
  the event commits themselves are not listed as updates. Upstream shows
  every commit as it was written. `--ids` adds each comment's ID.
- Attachments are listed after the fields, and each comment names the
  images it added (`[attached 5b0c4e0e login.png]`) instead of showing its
  `X-Attachment` trailer lines.

## comment

- Whitespace-only text (`-m " "`) is refused.
- Only the last paragraph is checked for text that would read as trailers.
  git never reads a single paragraph as trailers.
- `--edit <comment-id> -m <text>`, `--delete <comment-id>` and
  `--restore <comment-id>` change a comment by adding an event commit
  ([format.md](format.md) §5). Nothing is rewritten.
- `--attach <file>` (repeatable) attaches images to the new comment, in
  the same commit ([attachments.md](attachments.md)).

## edit

- `-t ""` is an error. Upstream silently does nothing.
- `--milestone ""` clears the milestone, like `-a ""` clears the assignee.
  Upstream silently does nothing.
- `-l` together with `--add-label`/`--remove-label` applies the `-l` set
  first. Upstream silently drops `-l`.
- `--description <text>` replaces the description with an event commit.
  Other changes in the same `edit` go in that commit, and `-m` is its
  subject.
- The planning options of `create`, plus `--unblock` and `--no-<field>` to
  clear a field (`--no-parent`, `--no-blockers`, `--no-assignee`, ...).

## state

- Closing an issue with open sub-issues, or opening one under a closed
  ancestor, is refused. Upstream has no hierarchy. `closed` and the
  `issue.doneStates` (`wontfix`, `duplicate` by default) count as closed
  here; other states are open work.

## search

- `-i` folds ASCII only, so results don't depend on the locale.
- The subject is searched once. Upstream searches and counts it twice.
- What the issue says now is searched: the title, the fields, the
  description and the comments, edited ones as edited. Upstream greps every
  commit message, so it also finds replaced or deleted text and event
  trailers.
- Long results end with `... N more matching lines`.
- Deleted issues are left out.

## fsck

- Milestones are checked too, with `Name:` in place of `State:`.
- `-q` is accepted as `--quiet`, and unreadable histories are reported.
- Invalid extension values and hierarchy or blocker problems are noted on
  stderr, not counted as errors: other tools can write them.
- Stored attachment bytes are checked against their hashes; damaged ones
  are errors. Missing bytes, ignored attachment trailers, stored objects
  no issue references, and missing or out-of-date `refs/attachments/*`
  are noted. `--repair` rebuilds those derived refs and never touches an
  issue. Without git-lfs the bytes aren't checked (noted), and `--repair`
  refuses.

## init

- The fetch refspec is `+refs/issues/*:refs/remotes/<remote>/issues/*`
  instead of upstream's `+refs/issues/*:refs/issues/*`. Upstream's lets a
  plain `git fetch` overwrite local issues and drop unpushed changes. Every
  command warns while a remote still has it, and `git issue init <remote>
  --fix-refspec` replaces it.
- A second refspec, `+refs/milestones/*:refs/remotes/<remote>/milestones/*`,
  fetches milestones the same way, and a third,
  `+refs/attachments/*:refs/remotes/<remote>/attachments/*`, the derived
  attachment refs. A fourth, since 0.11,
  `+refs/patches/*:refs/remotes/<remote>/issuez-patches/*`, has the commits
  of patches' revisions (not `.../patches/`, which a branch of that name
  would collide with); a remote set up before gets it with another
  `git issue init <remote>`.
- Several remotes as arguments are refused. Upstream takes the last one.

## merge

- A field's merged value comes from the causal rule
  ([format.md](format.md) §4) over the whole history. Upstream does a
  three-way merge of the trailers it finds at the two tips and their merge
  base. The results agree on upstream's own tests. They differ when both
  sides changed a field: upstream takes the side whose tip has the later
  author time, the causal rule the later of the two changes, and reports a
  conflict.
- Merge commits are deterministic (fixed subject, identity and date, sorted
  parents; [format.md](format.md) §4), so two clones merging the same pair
  write the same commit instead of two that need merging again.
- A remote issue with no history in common with the local one, a remote
  that rewrote history since the last merge, or one that fails `fsck` is
  quarantined: left alone and reported by `status`, until `quarantine`
  resolves it. A remote merely reset to an older tip is not: the next push
  restores the local tip.
- Several remotes as arguments are refused, as for `push` and `sync`.
- Milestones are merged too, by the same rules. Upstream ignores them.
- Derived attachment refs are fetched and rebuilt from the merged issues
  ([format.md](format.md) §8). Upstream ignores them.
- The remote must be a configured remote name. URLs and paths are refused
  with a `git remote add` hint; upstream fails on them too, at the fetch.
- `--no-fetch` merges the refs a plain `git fetch` brought to
  `refs/remotes/<remote>/`, and keeps them, like upstream. A fetching merge
  fetches into its own `refs/issuez-sync/<remote>/seen/` instead, which
  stays between syncs, so an unchanged remote costs no ref writes.

## Commands upstream doesn't have

- `push <remote>`: fetches to see what the remote has, then pushes the
  issues and milestones that differ, as fast-forwards. The one exception
  is a purge: when the remote still has purged history, the push replaces
  it, leased on the tip just fetched ([format.md](format.md) §10). When
  the remote moved, it merges first and retries. When the remote refuses a ref (a
  hook, permissions), it stops with the remote's message. Attachment
  bytes are uploaded with `git lfs push` before any ref. If that fails,
  or there are bytes to upload and git-lfs isn't installed, nothing is
  pushed. git-lfs's own pre-push upload is skipped for these pushes.
- `sync <remote>`: `merge`, then `push`.
- `close` and `reopen <id>`: `state --close` and `state --open`.
- `delete` and `restore <id>`: hide an issue from `ls`, `tree` and
  `search`, and bring it back. Nothing is removed from history.
- `tree [<id>]`: the parent and child tree, with progress over each
  parent's leaves, blockers and problems.
- `milestone create|ls|show|edit|complete|reopen|retire`: manage
  milestones. `show` lists a milestone's issues, inherited ones included,
  and its progress. `complete` is refused while any of them is open.
  `edit` writes one commit for all its changes. A retired milestone is
  named by its ID only. Names are kept apart: `create`, a rename with
  `edit --name`, and `reopen` or `complete` of a retired milestone are
  refused when an open or completed milestone has the name (byte for byte);
  `fsck` notes two that came together in a merge ([format.md](format.md)
  §6).
- `patch create|ls|show|update|diff|checkout|comment|comments|resolve|
  unresolve|review|drafts|merge|reviewers|ready|draft|close|reopen`:
  propose a branch's commits, follow them through revisions, review and
  merge them ([format.md](format.md) §12). To upstream a patch is an issue with
  fields it doesn't know.
- `attach add|ls|cat|rename|rm|fetch`: images on issues
  ([attachments.md](attachments.md)). `cat` writes the bytes to stdout and
  downloads them first when they are missing; `fetch` downloads missing
  bytes for one issue or all of them, and fails while any are still
  missing. Every subcommand, and `comment --attach`, refuses without
  git-lfs.
- `status [<remote>]`: issues not pushed yet, quarantined issues and how to
  resolve them, and issues with conflicts. Local state only.
- `quarantine <remote> --accept-remote|--keep-local <id>`: resolves a
  quarantined issue or milestone. Nothing is force-pushed and no version
  is dropped: the replaced local tip stays under `refs/issuez-sync/`.
- `react <id> <emoji> [--on <comment>] [--undo]`: a reaction on an issue
  or a comment, or taking it back ([format.md](format.md) §5). Upstream
  shows the reaction's commit as an update.
- `purge <id> [--comment <id>] [--reason <text>] --yes`: removes an issue,
  or one comment's text and images, from history for good, and records
  it in a tombstone that sync takes to every clone ([format.md](format.md)
  §10). Upstream doesn't read tombstones, so its clones keep what they
  have.
- `push-check`: for a server's pre-receive hook, checks the issues,
  milestones, attachment refs and tombstones a push brings, and refuses
  what the format doesn't allow ([format.md](format.md) §11). It writes
  nothing.

`fsck` notes quarantined issues on stderr without counting them as errors.

## Output and integrations

- `--json` on `ls`, `show`, `tree`, `search`, `status`, `attach ls`,
  `milestone ls` and `milestone show` ([json.md](json.md)). Upstream has
  no JSON output. The text output is unchanged.
- `completion bash|zsh|fish` prints a completion script. Upstream ships
  bash and zsh scripts; these are written from scratch (upstream is
  GPL-2.0) and generated from the help texts. They complete `git-issue`,
  `git issue` and the `git-issue-<command>` entry points: commands,
  subcommands, options, option values, and each argument by its position
  (issue IDs with titles in zsh and fish, remotes, files). They work with
  fish 3 and 4.
- Man pages: `git-issue(1)`, which `git issue --help` opens through git,
  and `git-issue-<command>(1)` for every command, like upstream's. The
  pages carry no date, so builds are reproducible.
- lazygit: the custom commands in upstream's `docs/lazygit.md` work
  unchanged, and `test/cli_git.zig` runs each one as lazygit expands it.
  [lazygit.md](lazygit.md) suggests a menu under one key instead, which
  keeps lazygit's own keys free.
