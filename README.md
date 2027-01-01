# git-native-issuez

Sane issue tracking for humans (and agents), stored in git: a drop-in
git-issue command, a terminal UI, an MCP server for coding agents and a Zig
library.

It reads and writes the format of
[git-native-issue](https://github.com/remenoscodes/git-native-issue) (format
1), so issues written by either tool work with the other.

- **No server, no database:** issues are commit chains under
  `refs/issues/<uuid>`, shared through any git remote.
- **More than format 1:** parent issues, blockers, dates, estimates,
  workflow states, milestones and image attachments, as extra trailers that
  upstream keeps and shows.
- **Patches:** propose a branch, review it line by line and merge it, with
  nothing but a git remote.
- **GitHub, Gitea and Forgejo:** one `git issue sync` keeps mirrors on the
  forges the same, both ways, from a clone, cron or CI; import and export
  over HTTP, without `gh` or `gt`.
- **A terminal UI:** a list, a kanban board, milestones and an editable
  timeline, usable with the mouse, updating live when anyone else writes.
- **For coding agents:** `git issue mcp`, a Model Context Protocol server.
- **For scripts:** `--json` on the commands that read issues, man pages and
  shell completions.
- **For other languages:** a C API and a
  [Go binding](bindings/go/README.md).

![The board: a column per workflow state, cards with priority, progress, labels and assignee](docs/issuez-board.png)

![The timeline: issues grouped by milestone as bars over the weeks, with due dates, blockers and a warning where work ends after the due date](docs/issuez-gantt.png)

![The list: issues with their labels, priority, workflow state, assignee and due date, sorted by priority](docs/issuez-list.png)

> [!WARNING]
> Generative AI was used to edit and/or produce large portions of this code.
> Every line in this repo was verified by a human.

## Contents

- [Install](#install)
- [Quick start](#quick-start)
- [Features](#features)
  - [Planning and milestones](#planning-and-milestones)
  - [Patches](#patches)
  - [History is never rewritten](#history-is-never-rewritten)
  - [Sync](#sync)
  - [Attachments](#attachments)
  - [Terminal UI](#terminal-ui)
  - [Coding agents (MCP)](#coding-agents-mcp)
  - [Scripts and other tools](#scripts-and-other-tools)
  - [GitHub, Gitea and Forgejo](#github-gitea-and-forgejo)
  - [Mirroring in CI: GitHub and Codeberg](#mirroring-in-ci-github-and-codeberg)
- [Using the library](#using-the-library)
- [Docs](#docs)
- [Installing in detail](#installing-in-detail)
  - [Flavors and archives](#flavors-and-archives)
  - [install.sh](#installsh)
  - [Homebrew](#homebrew)
  - [Nix](#nix)
  - [mise](#mise)
  - [From source](#from-source)
- [Development](#development)
- [License](#license)

## Install

```sh
# Linux and macOS
curl -fsSL https://raw.githubusercontent.com/EuroZig/git-native-issuez/main/install.sh | sh

# Homebrew (macOS 13 or later, Linux)
brew tap eurozig/tap
brew trust eurozig/tap
brew install git-native-issuez

# Nix (Linux, Apple silicon)
nix profile install github:EuroZig/nix-git-native-issuez
```

Windows archives, the CLI-only flavor, the installer's options, [mise](#mise)
and building from source: [Installing in detail](#installing-in-detail).

## Quick start

```sh
git issue create "Login page crashes" -l bug -p high
git issue ls
git issue comment a7f3 -m "Happens on Safari only."
git issue edit a7f3 -a ada@example.com --estimate 2h
git issue close a7f3 --fixed-by 1a2b3c4
git issue sync origin            # merge the remote's issues, push ours
git issue                        # at a terminal: the terminal UI
```

Issue IDs can be shortened to any unique prefix.
`git issue <command> --help` (or `man git-issue-<command>`) describes each
command.

## Features

### Planning and milestones

```sh
git issue edit a7f3 --parent 5e21 --due 2026-12-01
git issue tree                         # parents, sub-issues, progress, blockers
git issue milestone create v1.0 --due 2026-12-01
git issue edit 5e21 --milestone v1.0   # sub-issues inherit it
git issue milestone show v1.0          # its issues and progress
```

- An issue is in a milestone directly or through its parent;
  `git issue milestone complete v1.0` marks a milestone completed, once all
  of its issues are closed.
- Milestones live under `refs/milestones/<uuid>` and sync with the issues.
  Linking one also writes upstream's `Milestone:` field.

### Patches

```sh
git issue patch create --closes a7f3   # propose the branch checked out
git issue patch ls --review-requested me
git issue patch diff c6b4
git issue patch comment c6b4 --path src/login.zig --line 12-14 --draft -m "Why?"
git issue patch review c6b4 --approve  # submits the drafts with the verdict
git issue patch merge c6b4             # onto the remote's branch, and pushes it
```

- A patch is an issue with the commits to be merged: labels, comments,
  blockers and `git issue sync` work on it, and every clone can review it
  offline. New commits on its branch are recorded as revisions, all kept.
- Comments on lines stay with them as the code moves, and are outdated once
  the lines change.
- `merge` needs no work tree. The branch and the closed patch are pushed
  together or not at all, and `--squash`, `--rebase` and `--ff-only` do what
  they say. `.gitissuez` sets how many approvals it takes
  ([docs/config.md](docs/config.md)).
- Patches stay in git: no mirror sends them to a forge, or brings in pull
  requests.

See the [guide](site/content/docs/guides/patches.smd).

### History is never rewritten

- Editing, deleting and restoring comments (`comment --edit`, `--delete`,
  `--restore`) and issues (`delete`, `restore`) each add a commit.
- `git issue show --ids` shows comment IDs; `git issue ls --problems` lists
  issues whose parent or blocker is missing or loops back.

### Sync

- `git issue sync <remote>` fetches, merges and pushes issues and
  milestones. Concurrent edits get a merge commit, and
  `git issue ls --conflicts` shows where clones disagreed.
- It never force-pushes or drops a version: an issue whose remote history
  was rewritten is quarantined until you decide (`git issue status`,
  `git issue quarantine`).
- Clones can also sync with upstream's `git issue merge` and `git push`.
- With mirrors set up (`git issue mirror add`), the same sync keeps the
  issues on GitHub, Gitea and Forgejo the same too, and without push
  access it sends your issues and comments through the forge as you: see
  [GitHub, Gitea and Forgejo](#github-gitea-and-forgejo).

### Attachments

```sh
git issue comment a7f3 -m "Cut off on small screens." --attach login.png
git issue attach cat a7f3 fc7b > login.png
```

PNG, JPEG or WebP images, stored as git-lfs objects that `git issue sync`
uploads; `attach cat` and `attach fetch` download them, a sync never does.
Without git-lfs only the attachment commands refuse.
See [docs/attachments.md](docs/attachments.md).

### Terminal UI

`git issue tui`, or plain `git issue` at a terminal: a list (optionally a
tree of sub-issues), a kanban board by workflow state and a detail view
where every field is edited in place. `M` lists the open milestones with
their progress to filter by, `?` shows the keys; the mouse works
everywhere. The list is sortable and filterable
(`label:ui @ada p:high is:blocked -label:wontfix`). Patches have a tab, with
their diffs, reviews and merges. It updates live when the CLI, another TUI or
an agent writes.

Descriptions and comments are rendered as Markdown: headings, emphasis,
code, lists, quotes, tables and links (clickable where the terminal
supports it); `r` in an issue shows them as written. `git issue show` does
the same on a terminal, and prints the text as written into a pipe or a
file, or with `--raw`; `--color never` or `NO_COLOR` leaves the styling
out, `--color always` renders into a pipe too. The Markdown is
[markdownz](https://github.com/EuroZig/markdownz)'s: no raw HTML,
entities or bare URLs. In the TUI, image attachments the text links
(also as GitHub's `<img>` tags) are drawn in place where the terminal has
the kitty graphics protocol (Ghostty, kitty, WezTerm), PNGs for now.

The editor integration edits descriptions and comments in your editor,
for now [Flow Control](https://github.com/neurocyte/flow): run the TUI in
a terminal of flow (where `FLOW_TERMINAL` is set), with nothing to set up.
`e`, a click on the description, or `c` for a comment opens the text as a
file in flow (`flow FILE`, the file in the git directory), and the TUI's
dialog waits. `ctrl+o` does it on request: in an issue, for the
description (or a new comment with Activity focused), and in the dialog,
for the text typed so far. Saved and closed, the text is written; closed
without saving, or `esc` in the dialog, cancels, or returns to the dialog
it was sent from. Where flow can't open it, the dialog edits it as before.
In flow, every editor selection works too: select the part you want, copy
it, and close without saving.

The board (`2`) is in your order: drag a card to a place in its column or
in another one, where a line shows where it lands, or move it with `J` and
`K`. The list does the same once sorted by rank (`s`), without the tree.
`b` sorts then by a second key, within the groups of issues the first
one has in common: by priority then by rank, say, a line marks where
each priority ends, and cards move by hand within their priority.
The order is the issues' `X-Rank` keys, shared like any field
([docs/format.md](docs/format.md) §3), and new issues come last. `git
issue edit --before` / `--after` and `ls --sort rank` use it from the
command line.

Now and then the status bar asks for a star on GitHub: never in a
session's first ten minutes, at most once a month, a few times in all.
With the GitHub CLI (`gh`) logged in it stays quiet once you have
starred the project, and one click stars it (or `!`, then `Star it`);
without `gh` the click opens the project's page. `Never` stops it for
good. What it asked when is kept in the TUI's state file, `git-issue/tui.zon` in your configuration folder
(`~/.config`, `~/Library/Application Support` on macOS, `%LOCALAPPDATA%`
on Windows).

Milestones (`3`) shows every milestone with its progress, due date and
health, sorted and filtered as you like; `n` creates one. Enter opens its
issues, where `m`, `[` `]`, marks and a second pane (`v`) move work
between milestones, and `n` or `N` adds work to it. The timeline (`4`)
draws milestones, issues and blockers over the days. In its edit mode
(`E`) bars move and stretch with the keys or the mouse, nothing is written
until `ctrl+s` applies every change at once, and the view can't be left
with changes neither applied nor discarded. Schedules count working days
when `git config issue.workDays "mon,tue,wed,thu,fri"` says which they
are, and an estimate's day is `git config issue.hoursPerDay` hours
(default 8).

The `⇅` badge in the top bar says what isn't pushed (`↑`), what the
remote's history was refused for (`!`) and what is left in conflict
(`✕`). `y` syncs (fetch, merge, push, as `git issue sync`) in the
background, and sends your issues to the forge as you or runs the
mirrors where that's on; `Y` opens the sync panel, where quarantines are
resolved, conflicts opened and `m` runs the mirrors. `F` sets up the
forges the issues are mirrored to (see [docs/mirror.md](docs/mirror.md)),
the rest of `.gitissuez` (people, settings, shared views) and this clone's
Send as you; the list, the cards and an issue show its
IDs there (`gh#40`, a forge's alias or name), and each forge's
`show IDs` box in `F` (a click, or `v`) hides them from the list and
cards for you; `I` imports issues from GitHub, Gitea or
Forgejo, and whatever wants a token asks for one. `git config issue.remote` picks the remote, and `git
config issue.autoSync 10` fetches and merges every 10 minutes (it never
pushes on its own). git never prompts: it runs without a terminal, ssh in
batch mode unless you set your own ssh command, so a key needs an agent.

When it starts, the UI fetches and merges what the remote has, in the
background; it pushes nothing, and a remote it can't reach only shows in
the badge. `.pull_on_start = false` in `git-issue/tui.zon`, in your
configuration folder, turns that off for all your repositories (the whole
file, if there is none yet: `.{ .pull_on_start = false }`).

`C` copies the selected issue's ID, title, `#id title`, a branch name,
description, links or `git issue show` command; in an issue, ⧉ copies the
description or a comment as written, and a click copies an `#ID`, a forge
link or the status bar's message. To copy part of a text, `v` selects it a
line at a time (`j` `k`, then `y`), and a right click offers the line
under the mouse as written, its links, the whole text and the issue's
ID, title or branch. The copy goes through the terminal
(OSC 52), so it works over ssh where the terminal allows it.

The colors follow the terminal's light or dark theme, also when it
changes while the UI runs. `P` picks the terminal's, dark or light; in a
terminal of the other kind they bring their own background. The choice
is kept in `tui.zon` (`--dark` or `--light` pick for one session).
Where the terminal tells its colors and takes 24-bit ones, the grays
are mixed from its background and text, as lazygit does. In Ghostty,
whose light or dark answer can't be trusted, the terminal is taken as
dark.

Views of your own sit next to the four on `1` to `4`: `V`, or the
`+ View` button after the tabs, saves the filter and sort shown (of the
list, the board, the milestones or the timeline) under a name and a key of
`5` to `0`, and that key, or its tab, shows them again. The default view
keeps its own filter and sort meanwhile; `X`, or the `×` on its tab,
deletes the view shown. Each repository has its own views (its worktrees
share them), kept in the TUI's state file, `git-issue/tui.zon`. `ctrl+t`,
or `☰` after the tabs, saves them under a name as a template, for loading
in place of another repository's.

Views for everyone who works on the repository go in `.gitissuez`, the
config file committed with the code. They show beside your own, marked
`⌂`:

```ini
[view "bugs"]
	view = board
	filter = label:bug
```

To share a view of yours, press `F` in it, then `⏎`: that writes the
section, and the others get it once you commit and push the file. `F`
lists all the views, yours and the shared ones; `d` there takes one out of
`.gitissuez` again, and yours stays. [docs/config.md](docs/config.md) lists
the keys a view takes.

### Coding agents (MCP)

`git issue mcp` serves the issues over the
[Model Context Protocol](https://modelcontextprotocol.io) on stdio: tools to
list, show, search, create, comment on, edit and close issues, and to propose
and review patches, and resources that notify subscribers of changes. Choose your client (user-wide by
default):

```sh
git issue mcp install --client claude
git issue mcp install --client codex
git issue mcp install --client opencode
```

Claude is the default; OpenCode support targets OpenCode 2. `--print`
emits the client's configuration (JSON, or TOML for Codex).
[docs/mcp.md](docs/mcp.md) has the tools, scopes and manual project setup.

To make agents track their work with git issue, put this in your
project's `AGENTS.md` (or `CLAUDE.md`):

```markdown
## Issues

This project tracks its work with git-native-issuez (`git issue`): issues
live in the repository's `refs/issues/*`. Track every task, bug and plan
there: not in TODO files, plan files or a `tasks/` folder, and not in a
forge's issues.

- Use the `git-issue` MCP tools. Before creating an issue, look for one
  with `list_issues`, `search_issues` and `show_issue`. Without the tools,
  use the `git issue` CLI (`git issue <command> --help`) and tell the user
  the server is missing.
- Label every issue you create `ai`.
- A feature is a parent issue with a sub-issue per step (`parent`), in the
  order given by `blocked_by`. The plan goes into the issues.
- Set `workflow` as the work goes (backlog, ready, in-progress, review),
  and record decisions and progress with `comment_issue`.
- Close an issue (`set_issue_state`, reason `completed`, `fixed_by` the
  commit) once its work is committed and verified. Commit messages name
  the issue by its short ID.
- Propose finished work as a patch when asked for a review: commit to a
  branch, `create_patch` with the issues it `closes`, and `update_patch`
  after changes. To review one: `show_patch`, `patch_diff`,
  `comment_patch`, `review_patch`. Don't merge it unless asked.
- Pass `expect_version` when editing an issue you read earlier, so a
  change made meanwhile isn't overwritten.
- Don't sync: `git issue sync origin` shares the issues, only when asked,
  like a push.

Setup: `git issue mcp install --client <client>` (`claude`, `codex`
or `opencode`). See `git issue mcp --help` for shared project setup.
```

### Scripts and other tools

- `--json` on `ls`, `show`, `tree`, `search`, `status`, `attach ls`,
  `milestone ls`, `milestone show` and `patch`; fields are only ever added
  ([docs/json.md](docs/json.md)).
- The `git-issue-<command>` entry points are installed like upstream's, so
  scripts calling them keep working.
- [lazygit](https://github.com/jesseduffield/lazygit): an issues menu under
  one key ([docs/lazygit.md](docs/lazygit.md)).

### GitHub, Gitea and Forgejo

```sh
git issue auth login                # a token for github.com; --host codeberg.org
git issue import                    # the issues of the remote's forge
git issue import github:owner/repo --state all
git issue import forgejo:owner/repo --url https://git.example.com
git issue export forgejo:owner/repo # these issues there; again sends what changed
git issue sync github:owner/repo    # both ways with one forge
git issue sync                      # the remote and every forge .gitissuez names
```

They talk to the forges over HTTP with a token: the one `git issue auth
login` saved, or `GH_TOKEN` / `FORGEJO_TOKEN` / `GITEA_TOKEN` (cron), or git's credential
helper's. Without a token they use `gh` (GitHub's CLI) or `gt` (Gitea's,
for Gitea and Forgejo) when installed and signed in
([docs/auth.md](docs/auth.md)). Running it again adds new comments and follows a remote close or reopen. In the
terminal UI, `I` lists the issues to pick. Imported issues keep their
remote number when it is free, and carry upstream's `Provider-ID`, so
either tool re-imports the other's imports without duplicates. Export
creates what isn't there, then sends edits, new, edited and deleted
comments and deleted issues; neither tool's export duplicates the
other's. `git issue sync` keeps this repository, its git remote and
several forges the same, both ways: the forges go into a committed
`.gitissuez` ([docs/config.md](docs/config.md)), and a clone, cron or CI
runs it; in the terminal UI, `Y` then `m`. Details: [docs/import.md](docs/import.md),
[docs/mirror.md](docs/mirror.md).

In GitHub Actions or Forgejo Actions, the
[issuez-sync](https://github.com/marketplace/actions/issuez-sync) action
runs it. This repository mirrors its own issues to GitHub that way:
[.github/workflows/issuez.yml](.github/workflows/issuez.yml), with every
input of the action set and every output read, and
[.gitissuez](.gitissuez), which names the forge.

GitLab and Azure DevOps come from upstream: install
[git-native-issue](https://github.com/remenoscodes/git-native-issue) next to
this one and run its `git-issue-sync`, `git-issue-import` and
`git-issue-export` in the same repository. Both share the issue refs, so
imported issues work here as they are. Install upstream first: both install
`git-issue` and its `git-issue-<command>` entry points, so upstream
installed after this one into the same prefix overwrites ours (run
`update-git-native-issuez` again to fix it). Upstream's
[Platform Bridges](https://github.com/remenoscodes/git-native-issue#platform-bridges)
cover providers, tokens and options.

### Mirroring in CI: GitHub and Codeberg

The [issuez-sync](https://github.com/marketplace/actions/issuez-sync)
action runs `git issue sync` in GitHub Actions or Forgejo Actions: an
issue's event mirrors that issue within a minute, an hourly and a daily
run catch the rest. This repository's own setup is the reference to copy:
[`.gitissuez`](.gitissuez) names the forges,
[`.github/workflows/issuez.yml`](.github/workflows/issuez.yml) sets every
input of the action and reads every output.

- **GitHub:** copy both files and change the mirror's `url`; the job's own
  token is enough. Start with **Run workflow** and `dry-run` on.
- **Codeberg too:** add it to `.gitissuez`, a mirror account's token to
  `tokens` (`codeberg: ${{ secrets.CODEBERG_TOKEN }}`), and on Codeberg a
  small workflow that hands its issue events to GitHub's run.
- **Codeberg only:** the same action in Forgejo Actions,
  `uses: https://codeberg.org/EuroZig/issuez-sync@v1`.

The steps, both workflows and the action's inputs and outputs:
[docs/mirror.md, The reference setup](docs/mirror.md#the-reference-setup).

## Using the library

Add the package with `zig fetch --save <url>` and import the `issuez`
module:

```zig
// build.zig
const issuez_dep = b.dependency("git_native_issuez", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("issuez", issuez_dep.module("issuez"));
```

```zig
const issuez = @import("issuez");
const GitProcess = issuez.GitProcess; // or GitSim, or your own backend

var git = try GitProcess.open(io, gpa, .{ .path = ".", .environ_map = env });
defer git.close();
const h = try issuez.open(GitProcess, arena, &git); // the repository's settings
const created = try h.repo.create(arena, .{ .title = "Login page crashes", .labels = &.{"bug"} }, .{});
_ = try h.repo.comment(arena, created.id, .{ .text = "Seen on 1.4.2." }, .{});
const open = try issuez.query.list(arena, try h.repo.loadAll(arena), .{ .state = .open }, .{});
for (open) |issue| std.debug.print("{s} {s}\n", .{ issue.state.text(), issue.title });
```

- `Repo` is generic over its backend: `GitProcess` drives the `git` binary,
  `GitSim` is an in-memory repository for tests, or bring your own
  ([docs/design.md](docs/design.md)).
- As a dependency the package builds only the library: libvaxis,
  blitzmcp, nightwatch, markdownz and uucode are never fetched. Pass `.tui = true` or `.mcp = true` to build them into
  `git-issue`.

| Example                                           | Shows                                                                                  | Run                                        |
| ------------------------------------------------- | -------------------------------------------------------------------------------------- | ------------------------------------------ |
| [quickstart.zig](examples/quickstart.zig)         | create, resolve by prefix, comment, edit, close, list, show (in memory, no git needed) | `zig build example-quickstart`             |
| [sync.zig](examples/sync.zig)                     | two clones syncing through a remote, with a concurrent edit (in memory)                | `zig build example-sync`                   |
| [attachments.zig](examples/attachments.zig)       | validate, attach with a comment, read bytes back, rename and remove (in memory)        | `zig build example-attachments`            |
| [real_repo.zig](examples/real_repo.zig)           | the same API on a real repository through `GitProcess`                                 | `zig build example-real-repo -- <repo> ls` |
| [custom_backend.zig](examples/custom_backend.zig) | your own backend (audit log, write policy) and ETag-style `.expect` versions           | `zig build example-custom-backend`         |
| [c/quickstart.c](examples/c/quickstart.c)         | the C API: create, comment, edit, close, list, show                                    | `zig build example-c-quickstart`           |

From C (and any language with a C FFI), each release has the library as
`libissuez-*` archives, and `zig build capi` writes
`zig-out/lib/libissuez.a` and `zig-out/include/issuez.h`; the header's
preamble covers errors, ownership and threads. Go has a binding of its
own, with `go get github.com/EuroZig/git-native-issuez-go/issuez`:
[bindings/go](bindings/go/README.md).

## Docs

- [docs/format.md](docs/format.md): the format on disk.
- [docs/attachments.md](docs/attachments.md): attachments in the CLI and the
  library.
- [docs/json.md](docs/json.md): the `--json` output.
- [docs/mirror.md](docs/mirror.md): mirrors on GitHub, Gitea and Forgejo,
  export, and sending as yourself.
- [docs/import.md](docs/import.md): importing from the forges.
- [docs/auth.md](docs/auth.md): tokens for the forges.
- [docs/config.md](docs/config.md): `.gitissuez`, the repository's own
  settings.
- [docs/contributing-issues.md](docs/contributing-issues.md): issues from
  people without push access, through the forge.
- [docs/lazygit.md](docs/lazygit.md): an issues menu for lazygit.
- [docs/mcp.md](docs/mcp.md): the MCP server for coding agents.
- [docs/design.md](docs/design.md): how the library is put together.
- [docs/embedding.md](docs/embedding.md): embedding the library in a host,
  from Zig, C or Go.
- [docs/compatibility.md](docs/compatibility.md): where the CLI differs from
  upstream on purpose.
- [CHANGELOG.md](CHANGELOG.md): what changed.

## Installing in detail

### Flavors and archives

Each [release](https://github.com/EuroZig/git-native-issuez/releases) has
two flavors, for Linux and macOS (x86_64, aarch64) and Windows (x86_64):

- `full`, the default: with the terminal UI and the MCP server;
- `minimal`: the CLI only.

The Linux and macOS archives also have the shell completions, man pages and
docs under `share/`. The Windows archive has `git-issue.exe` only: run
`git issue <command>` there. `SHA256SUMS` lists the checksums. To install
one by hand, unpack it into a prefix with `bin/` on your `PATH`:

```sh
gh release download v0.11.0 --repo EuroZig/git-native-issuez --pattern '*-full-aarch64-macos.tar.gz'
tar -xzf git-native-issuez-0.11.0-full-aarch64-macos.tar.gz --strip-components=1 -C ~/.local
```

On macOS, an archive downloaded with a browser is quarantined and
`git-issue` won't run: download it with `gh` or `curl -LO`, or run
`xattr -d com.apple.quarantine <archive>` before unpacking.

### install.sh

It downloads the latest release for your machine, checks it against
`SHA256SUMS` and unpacks it into `~/.local`.

- Options go after `sh -s --`: `--flavor minimal`, `--version 0.11.0`,
  `--prefix /usr/local`. For a prefix you can't write to, pipe it into
  `sudo sh -s -- --prefix /usr/local`.
- It doesn't touch your shell configuration: if `~/.local/bin` isn't on
  `PATH`, it says so.
- To read it first, download it and run `sh install.sh`.
- `update-git-native-issuez`, installed next to `git-issue`, updates with
  the same flavor and prefix; extra arguments (`--version`, `--no-verify`)
  go to `install.sh`.
- `--no-verify` skips the checksum check, for that run only.
- `update-git-native-issuez --uninstall` (or
  `install.sh --uninstall --prefix <dir>`) removes everything it installed,
  and nothing else. The issues in your repositories stay.

### Homebrew

The [EuroZig tap](https://github.com/EuroZig/homebrew-tap) installs the full
flavor with the man pages and the bash, zsh and fish completions. Homebrew
only loads formulae from taps outside its own once you trust them, so
`brew trust eurozig/tap` is needed once; after that, `brew upgrade` keeps
git-native-issuez up to date with your other packages. A Homebrew without
`brew trust` doesn't need that line.

### Nix

The [EuroZig flake](https://github.com/EuroZig/nix-git-native-issuez)
installs the release archives, both flavors, for Linux (NixOS included)
and Apple silicon, with the entry points, the man pages and the bash, zsh
and fish completions. Each release updates it and tags it `vX.Y.Z` there:

```sh
nix run github:EuroZig/nix-git-native-issuez -- version
nix profile install github:EuroZig/nix-git-native-issuez           # full
nix profile install github:EuroZig/nix-git-native-issuez#minimal   # the CLI only
```

In a flake, pin a release as an input
(`github:EuroZig/nix-git-native-issuez/v0.11.0`) and take its
`packages.<system>.default`, or its overlay for `pkgs.git-native-issuez`.

### mise

[mise](https://mise.jdx.dev) installs and verifies releases with its
`packslip` backend: each release from 0.7.0 on carries a bundle that the
release workflow signs, `packslip.sigstore.json`. mise checks that this
repository's release workflow signed it and that the archive matches, then
puts `git-issue` on `PATH` with the bash, zsh and fish completions. From
0.7.1, also the `git-issue-<command>` entry points and the man pages on
Linux and macOS (the Windows archive has neither).

```sh
mise use packslip:EuroZig/git-native-issuez
```

Or in `mise.toml`:

```toml
[tools]
"packslip:EuroZig/git-native-issuez" = "latest"
# The CLI only:
# "packslip:EuroZig/git-native-issuez" = { version = "latest", variant = "minimal" }
```

mise offers a new release as `latest` a day after it is out (its
`minimum_release_age`); name the version to take it sooner. mise keeps one
install per version, so to change the variant of an installed version, run
`mise install --force`. `mise upgrade` keeps it up to date.

### From source

With Zig 0.17 (0.17.1 recommended) and git 2.30 or newer:

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local   # add -Dminimal for the CLI only
```

## Development

```sh
zig build                      # git-issue with the TUI and the MCP server, links, completions, man pages
zig build link                 # also symlink it into ~/.local (-Dlink-prefix=<dir>); unlink removes them
zig build -Dminimal            # without the TUI and the MCP server (or -Dtui=false / -Dmcp=false)
zig build test                 # unit, backend, CLI, simulator and fuzz smoke tests, examples
zig build test-interop         # both tools on shared repositories (fetches upstream)
zig build e2e                  # the MCP server with the official SDK client (Node.js, npm),
                               # and two TUIs on pseudo-terminals following each other's writes
zig build test-tui-e2e         # only the TUIs' (Linux, macOS)
zig build test-upstream-suite  # upstream's t/*.sh against our git-issue
zig build test-perf            # `ls -a` over 10 000 issues within 2 s
zig build ci -Dseed=N          # all of the above, plus long fuzz runs: what CI runs
zig build update-snapshots     # rewrite examples/*.out after an intended output change
zig build release              # the release archives for every platform, in zig-out/release/
```

- Every command also runs in a simulator on an in-memory repository, where
  an independent oracle checks what it may change, and a fuzzer runs random
  commands through both ([docs/design.md](docs/design.md)).
- The in-memory examples must print exactly their snapshot
  (`examples/<name>.out`).
- Upstream is only fetched for `test-interop` and `test-upstream-suite`, and
  never vendored.
- [CONTRIBUTING.md](CONTRIBUTING.md) has the rules for changes.

## License

MIT, see [LICENSE](LICENSE). Upstream git-native-issue is GPL-2.0 and no
part of it is included here.
