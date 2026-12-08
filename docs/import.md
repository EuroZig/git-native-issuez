# Importing issues

`git issue import` reads a tracker's issues and comments into this
repository: GitHub, Gitea and Forgejo, over HTTP with a token, or with
their CLIs (`gh`, `gt`). In the terminal UI, `I` does the same and lets you pick the
issues. Running it again adds what is new.

```
git issue import                         # the provider of the remote's URL
git issue import github:owner/repo --state all
git issue import forgejo:owner/repo      # codeberg.org
git issue import forgejo:git.example.com/owner/repo
git issue import https://codeberg.org/owner/repo
git issue import gitea:owner/repo --dry-run
```

A provider is named as in [`.gitissuez`](config.md): `forge:owner/repo`,
with another instance before the owner (`forgejo:git.example.com/owner/repo`),
or the repository's web or git URL (another host's API says whether it runs
Gitea or Forgejo). Upstream's `--url https://git.example.com` works too.
Off the forge's default instance the IDs it writes name the instance
(`forgejo:git.example.com/owner/repo#12`), so they aren't taken for
Codeberg's; IDs upstream wrote there without it (`forgejo:owner/repo#12`)
still link their issues.

Sign in first: `git issue auth login`, or a token in `GH_TOKEN` (GitHub),
`FORGEJO_TOKEN` (Forgejo, Codeberg) or `GITEA_TOKEN` (Gitea), or `--token`; upstream's
`~/.config/git-native-issue/<platform>-token` files work too. Without a
token, `gh` or `gt` is used when installed, with its own login. See
[auth.md](auth.md) for the order, the scopes and `issue.transport`.
`git config issue.gh <path>` and `issue.gt <path>` run another program
than the one on `PATH`.

## What lands

For each remote issue (pull requests are skipped):

- the root commit: title, body, `State: open`, `Labels`, the assignees,
  `Milestone` (linked to the open catalog milestone with that name, as
  `--milestone` does; else as text), and `Provider-ID: github:owner/repo#12`, which
  is the issue's number there (`gh#12`, `#12` on the default mirror). Its author is the
  remote author (their profile's name and email, else
  `<login>@users.noreply.github.com` or `<login>@noreply.<host>`), at the
  issue's creation time;
- a commit per comment, by its author at its time, with
  `Provider-Comment-ID: github:owner/repo#comment-34`. Empty comments are
  skipped;
- for a closed issue, a `Close issue` commit at its close time, among the
  comments where that time puts it, by who closed it where the forge says
  (GitHub), with `Reason` from GitHub's `state_reason` (`completed`,
  `not_planned` as `wontfix`, `duplicate`). It restates `Provider-ID`.

Running it again finds imported issues by `Provider-ID` and comments by
`Provider-Comment-ID`, upstream's as well as ours, and adds:

- new comments;
- a remote close or reopen, when the state here was last set by an import
  (the root or a state change with `Provider-ID`). Changed here, it stays,
  and the output says so.

Title, body, labels and assignees are never changed by a re-import. Every
write is an ordinary write: an import that stops (a rate limit, the network,
Ctrl-C) keeps what it wrote, and the next run completes it.

Not imported, as with upstream: reactions, comment edits and deletions,
attachments (image links stay links to the forge).

## Differences from upstream's import

The format is the same, so both tools re-import each other's imports
without duplicates. Upstream's options and output lines work as they did.
What differs:

- no `jq` or `curl`: HTTP with a token, else the forge's CLI with its own
  login ([auth.md](auth.md));
- the provider as `forge:host/owner/repo` or the repository's URL;
- the provider can come from the remote's URL (`--remote <name>`);
- Gitea and Forgejo imports have comments, milestones and close commits on
  the first run too;
- the close commit sits at its time, by `closed_by`, with `Reason`;
- every assignee, not only the first;
- a remote close or reopen follows on re-import;
- `--json` prints the plan (with `--dry-run`) or the result (docs/json.md).

GitLab and Azure DevOps imports, export and provider sync stay upstream's:
`git issue import gitlab:...` points to its `git-issue-import`.

## In the terminal UI

`I` opens a prompt with the remote's address (`github:owner/repo`,
`forgejo:git.example.com/owner/repo`); a URL works too. The issues are read in the
background; a picker lists those with something to import, with what
(`new`, `2 new comments`, `closed on GitHub`), open ones and updates
marked. Type to filter, tab marks, Enter imports the marked ones, in the
background. Issues already up to date aren't offered.

## The library

`issuez.import` is what the CLI and the TUI use; a host can use it with
sources of its own.

- **The source contract** (`src/import/contract.zig`), checked at compile
  time by `assertSource`: `repository`, `check`, `issues` (a page and the
  next page's cursor), `issue`, `comments`, `user` and `problem`. Its
  `Error` includes `SourceError` (`ToolMissing`, `NotSignedIn`, `NotFound`,
  `Forbidden`, `RateLimited`, `Network`, `BadResponse`, `Canceled`); after
  one, `problem()` says what to do about it. Sources never prompt.
- **REST sources** (`Rest(T)`, in the dialect of the repository's forge)
  build the API requests and decode the answers, over a transport `T`
  (`assertTransport`): one `get(arena, path or URL)` returning status,
  body and the `Link` header's next page. `import.Http` speaks HTTP with
  a token, `import.cli.Cli` runs the forge's CLI (one `gh api --include`
  or `gt api --include` per request); `import.connect` picks one as
  `issue.transport` says (`auto`: HTTP when a token is found, else the
  CLI when installed, else HTTP without a token).
- **`Importer(B, S)`**: `plan` reads every page and says per remote issue
  `create`, `update` (new comments, a state change) or
  `unchanged`; `apply` writes the items a selection marks, with progress
  callbacks and a cancel flag. Typed results, nothing printed.
- **`FakeSource`**: issues, comments and users in memory, failures
  injected per call, for tests and the simulator.

A host that chooses the source at run time wraps the ones it has in a
tagged union whose methods switch over it: the union satisfies the
contract itself.
