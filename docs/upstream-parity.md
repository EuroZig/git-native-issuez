# Upstream parity checklist

Feature and behaviour gaps between git-native-issuez and upstream
[git-native-issue](https://github.com/remenoscodes/git-native-issue)
v1.3.3 (commit `004c0f9`, checked out in `reference/git-native-issue` and
pinned as the `git_native_issue` build dependency).

The git data format must stay compatible; CLI behaviour, messages and
reporting may improve on upstream ([library-plan.md §8](library-plan.md)).
Every difference therefore gets one of these decisions:

| Mark | Meaning |
| --- | --- |
| `[ ]` | Open: we will close the gap (slice in parentheses). |
| `[x]` | Done. |
| `[~]` | Deliberate: ours differs on purpose and stays that way (reason given). |
| `[-]` | Upstream-only by policy: never reimplemented, use upstream. |
| `[p]` | Planned in a later phase of [library-plan.md §12](library-plan.md). |

Paths: `U` = `reference/git-native-issue/`, `Z` = `src/`.

## 1. Provider bridges

Import, export and provider sync with GitHub, Gitea and Forgejo are ours
since 2026-11-29 ([import.md](import.md), [mirror.md](mirror.md)); the
GitLab and Azure DevOps bridges stay upstream's
([library-plan.md §2 "Never in scope"](library-plan.md#never-in-scope-permanent)).
Both tools share the issue refs and the records.

- [~] `import` for `github:`, `gitea:`, `forgejo:` (`U bin/git-issue-import`),
  with upstream's `--state` (default open), `--dry-run`, `--url`, `--token`,
  `GITEA_TOKEN` / `FORGEJO_TOKEN` / token files and output lines. Ours
  also takes the provider from the remote's URL, and has `--json` and
  `--no-numbers`; it talks HTTP itself when it finds a token (`GH_TOKEN`,
  `git issue auth login`, ...), else `gh`/`gt` as upstream
  ([auth.md](auth.md)), and `--token` works for GitHub too. `gitlab:` and `azuredevops:` refuse with the pointer to
  upstream's `git-issue-import`.
- [x] GitHub import (`gh`): `--state`/`--dry-run`, PR filtering, idempotent
  re-import, comment sync, original authorship, close commit. Checked
  against upstream's script on one stub `gh` (`zig build test-interop`).
  Ours differs: the close is written at its time among the comments, by
  `closed_by`, with `Reason` from `state_reason`; every assignee; the
  remote number as `X-Number`; a remote close or reopen follows when the
  state here was last set by an import.
- [x] Gitea/Forgejo import, with `gt` instead of curl: also comments,
  milestones and a close commit, which upstream's Gitea script doesn't
  write on a first import; noreply `<login>@noreply.<host>`.
- [x] Persistent user cache `.git/issue-user-cache.<platform>`
  (`U bin/git-issue-lib:245-313`): written by our import for upstream's
  export.
- [~] `export` for `github:`, `gitea:`, `forgejo:` (`U bin/git-issue-export`),
  with `--dry-run` and `--cross-platform` and upstream's records; checked
  against upstream's export on one stub forge. Ours differs: only what
  changed since the last export is sent (a snapshot in
  `refs/issuez-mirror/`), edits and deletes of comments and issues go over,
  bodies carry a marker and who wrote them, labels and milestones are made
  when missing, and a run that stopped is repaired by the next. Plus
  `--max-writes`, `--json`, a lock and exit 75 for cron. `gitlab:` refuses
  with the pointer to upstream.
- [~] Provider `sync <provider> [--state] [--dry-run]` (`U bin/git-issue-sync`)
  for `github:`, `gitea:`, `forgejo:`: a mirror with that one forge
  ([mirror.md](mirror.md)). Ours differs: changes on both sides are merged
  field by field (latest wins, sets by adds and removes), comments, labels,
  milestones, reactions, sub-issues, blockers and images go both ways, and
  `--state` is accepted but everything is mirrored. Without a provider,
  `sync` is ours: merge and push with a git remote.
- [x] `git issue sync` with mirrors: several forges kept the same, with
  `.gitissuez` ([config.md](config.md)). Upstream has none.
- [x] GitHub export: `--cross-platform`/`--dry-run`, assignees (by noreply
  address and the user cache; upstream also searches commits by email),
  record commits, state/assignee sync.
- [-] GitLab bridge (`glab`): import (`--state opened`, `#note-` IDs), export
  of state, assignee and notes.
- [x] Gitea/Forgejo export, with `gt`: label and milestone creation.
- [-] Azure DevOps import (`az`): `--types`, WIQL, state mapping, `type:*`
  labels, HTML stripping, `Parent-ID`.
- [-] `--cross-platform` export; future plugin protocol
  `git-issue-remote-<provider>` (`U ISSUE-FORMAT.md` §8.4).
- [x] Writing `Provider-ID` and `Provider-Comment-ID` (import).
- [x] Writing `Exported-Commit` and "Record export…" commits (export).
- [-] Writing `Parent-ID`. Ours reads and preserves it.

## 2. Core commands

Every upstream option is accepted with the same short and long forms. The
differences are behavioural.

### All commands

- [~] `git issue` without a command opens the TUI when stdin and stdout are
  terminals and the directory is a repository (builds with the TUI only).
  Otherwise it prints the usage and exits 1, like upstream.
- [~] Subcommand `-h`/`--help` exits 0 and prints to stdout (upstream exits 1).
  Asking for help is not an error.
- [~] Usage errors print `error: …` plus a `Run 'git issue X --help'` hint to
  stderr instead of the full usage text on stdout. Keeps stdout clean for
  scripts.
- [~] Words after `--` are kept as positionals instead of being dropped
  (`ls`/`fsck` reject `--` in both). Dropping user input silently is a bug.
- [x] Missing identity: upstream's separate `fatal: user.name not set` /
  `fatal: user.email not set` messages (exit 128), looked up as upstream does
  (`GIT_AUTHOR_*` → `GIT_COMMITTER_*` → config, `U bin/git-issue-lib:102-119`).
  Like upstream, an identity must be set explicitly: `GitProcess` runs
  `git var` with `user.useConfigOnly=true`, so git no longer invents one from
  the login name and hostname. (slice 2, `Z cli/common.zig`,
  `Z backend/GitProcess.zig`)
- [~] Compare-and-swap retry has no 100/200 ms backoff and a different
  message. The retry rebuilds the commit, so no update is lost; a ref update
  is atomic, so sleeping buys nothing.
- [x] Email validation matches upstream's checks exactly, edge cases
  included (`a@b.`, `a@.b.c`, …) (`U bin/git-issue-lib:124-165`). It already
  did; a differential test in `test/interop.zig` now runs upstream's real
  `validate_email` and ours over every string up to length 5 from `{a,@,.}`
  plus hand-picked cases, comparing verdicts and messages. (slice 3)
- [~] Limits on state (64 bytes), title, body, trailer values and label count.
  TigerStyle bounds; upstream has none.
- [~] `version -h` prints help; `help` is a command. Additions only.

### create

- [~] A body whose last paragraph would be read as trailers is refused.
  Upstream lets it inject trailers into the root commit.

### ls

- [~] `-f full` prints labels normalized (`bug, ui`) rather than the raw
  trailer text. Upstream writes the normalized form itself.
- [~] Assignee/Priority/Milestone come from the causal model, so they can
  differ from upstream's "last trailer found" after merges.
- [~] Without `--state`, lists every issue that isn't done (`closed` and
  `git config issue.doneStates`, default `wontfix, duplicate`), so
  `in-review` shows too. Upstream lists `open` only; `--state open` still
  does.
- [~] `--assignee <email>` also matches a `<uuid> <email>` value.
- [~] `--problems` lists issues in any state unless `--state` is given.

### show

- [~] Unknown options after the ID are rejected (upstream ignores them).
- [~] Missing ID: error plus hint, no usage text (see "All commands").
- [~] Shows Fixed-By, Release, Reason, `X-…` fields and Conflict lines.
- [~] On a terminal the description and comments are rendered as Markdown
  (`--raw`, `--color auto|always|never`, `NO_COLOR`). Into a pipe or a file
  they are the text as written, as upstream prints it.
- [x] `Updates (N)` counts merge commits like upstream's
  `rev-list root..tip`. It already did; `test/interop.zig` now compares the
  whole `Updates` section of both tools' `show` on a history with merges
  written by each. (slice 4)

### comment

- [~] Whitespace-only text (`-m " "`) is refused. An empty comment is a mistake.
- [~] Trailer-injection guard checks the last paragraph only (allowlisted
  upstream test). Single-paragraph text is never read as trailers by git.

### edit

- [~] `-t ""` is an error (upstream: silent no-op).
- [~] `--milestone ""` clears the milestone, like `-a ""` clears the assignee
  (upstream: silent no-op).
- [~] `-l` combined with `--add-label`/`--remove-label` applies the `-l` set
  first; upstream silently discards `-l` (`U bin/git-issue-edit:213-274`).

### state

- [x] `--state ""` reports `state is required` like upstream instead of the
  charset error. (slice 2)

### search

- [~] `-i` folds ASCII only. Upstream depends on the locale; ours is
  deterministic.
- [~] The subject line is searched once (upstream searches and counts it twice).
- [~] Searches what the issue says now: title, fields, description and
  comments, edited ones as edited. Upstream greps every commit message, so
  it also finds replaced or deleted text and event trailers.
- [~] Extra `... N more matching lines` line.

### fsck

- [~] Extra `-q` alias and "unreadable history" check. Additions only.

### init

- [x] Several remote arguments: refused with an error instead of taking the
  first (upstream silently takes the last). (slice 2)
- [~] Fetch refspec `+refs/issues/*:refs/remotes/<r>/issues/*` instead of
  upstream's force-overwriting `+refs/issues/*:refs/issues/*`.
- [~] "Already configured" means our refspec is present.
- [x] No remotes: upstream's message with manual sharing hints, using
  `git issue sync` / `git issue merge` instead of upstream's overwriting
  fetch refspec. (slice 2)
- [~] Success wording describes our refspec.

### merge, push, sync

- [~] URLs and paths instead of a remote name: not a gap. Upstream's `merge`
  builds `refs/remotes/<arg>/issues/*` from the argument, so `merge ../a` or
  `merge file:///…` fails there too ("failed to fetch issues", exit 1;
  verified against 004c0f9). Ours syncs with them: the refs go under
  `url-<hash>` in place of a remote's name, and a URL always fetches.
  Only `github:`, `gitlab:`, `gitea:` and `forgejo:` targets are
  upstream's bridges. Anything else still gets `invalid remote name` and
  the `git remote add` hint. (slice 6)
- [~] Unknown remote: `remote 'X' does not exist` plus the same hint (more
  precise than upstream's fetch failure).
- [x] `merge --no-fetch` keeps the staging refs, like upstream; a fetching
  merge still removes the ones it merged. (slice 5)
- [~] Deterministic merge commits (`Merge issue`, fixed identity, sorted
  parents, Title trailer); quarantine; correct `--check` counts.
- [~] `push` and git-remote `sync` are ours only.

## 3. Packaging, install and docs

- [x] Install the `git-issue-<sub>` entry points next to `git-issue` (upstream
  users and scripts call them directly), never the bridge names or
  `git-issue-sync` (upstream's is provider sync). (slice 1,
  `Z cli/entry_points.zig`)
- [~] `make install` / `install.sh`: `zig build install --prefix <dir>` is the
  install command.
- [x] Shell completions for bash, zsh and fish (upstream: bash and zsh in
  `U contrib/completion/`), written from scratch (upstream is GPL-2.0).
  `git issue completion <shell>` generates them from the commands' help
  texts, so they can't drift; `zig build install` installs them under
  `share/` for native builds. They complete `git-issue`, `git issue` and
  the `git-issue-<sub>` entry points: commands, options, option values,
  issue IDs (with titles in zsh/fish) and remotes. (slice 7,
  `Z cli/completion.zig`)
- [x] Man pages: `git-issue(1)` (what `git issue --help` opens through git)
  and `git-issue-<command>(1)` for every command, like upstream's
  `U doc/*.1`. Rendered from the help texts by `git-issue __manpages <dir>`
  (a build helper) and installed under `share/man/man1` for native builds;
  `mandoc -T lint` clean apart from the deliberately missing date
  (reproducible pages). (slice 8, `Z cli/manpage.zig`)
- [p] Distribution packages (AUR, Homebrew, proto, asdf) and a release
  workflow: P8.
- [p] QUICKSTART, CHANGELOG, CONTRIBUTING, user guide: P8.

## 4. Integrations

- [x] lazygit: upstream's `U docs/lazygit.md` custom commands work unchanged
  (`test/cli_git.zig` runs each as lazygit expands it, including the picker
  regex over `ls --format oneline`). [lazygit.md](lazygit.md) documents a
  menu under one key instead, so lazygit's own `c`/`i`/`/` keys stay usable;
  lazygit 0.64 validates it. (slice 9)
- [~] Editor plugins (Claude Code, Vim, VS Code) are upstream projects.

## 5. Format level

- [x] Per-commit provenance trailers (`Provider-Comment-ID`,
  `Exported-Commit`) are not issue fields, so `show` no longer lists the
  latest one as issue metadata; `Provider-ID` still is
  (`Z model/issue.zig` `per_commit_keys`). (slice 4)
- [~] "Record export…" commits appear as updates in `show`, as upstream shows
  them.
- [p] Azure DevOps `Parent-ID` → hierarchy: P3 (`X-Parent`).
- [p] Attachments: P6.
- [~] Format-version-2 ideas (reactions, templates, ACLs, a `Conflict:`
  trailer) are not implemented upstream either; conflicts are derived at read
  time.

## Slices

| # | Slice | Items |
| --- | --- | --- |
| 1 | Install `git-issue-<sub>` entry points | §3 |
| 2 | Message parity: identity, `state --state ""`, `init` arguments and no-remote hints | §2 |
| 3 | Email validation parity | §2 |
| 4 | `show`: update count check, per-commit provenance trailers | §2, §5 |
| 5 | `merge --no-fetch` keeps staging refs | §2 |
| 6 | URL/path remotes: verified not a gap; `git remote add` hint | §2 |
| 7 | Shell completions (bash, zsh, fish) | §3 |
| 8 | Man pages | §3 |
| 9 | lazygit verification and docs ([lazygit.md](lazygit.md)) | §4 |
