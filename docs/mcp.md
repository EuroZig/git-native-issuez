# MCP server

`git issue mcp` serves the repository's issues to coding agents over the
[Model Context Protocol](https://modelcontextprotocol.io/specification/2025-11-25):
newline-delimited JSON-RPC on stdin and stdout. It is part of the default
(full) build; `zig build -Dminimal` or `-Dmcp=false` leaves it out.

```
git issue mcp [--repo <path>]
```

`--repo` names the repository; the default is the current directory. The
server opens it on the first tool call, so it starts outside a repository
too; each call then fails with "not a git repository: <path>". Every tool
call reads the repository afresh, so the server sees what `git issue`,
another clone's sync or another agent wrote in the meantime.

Every tool also takes an optional `repo`, the absolute path of any
directory in another repository; the server opens it the same way and
keeps up to 16 open. A client starts the server once per session and
doesn't tell it when the agent changes directory, so an agent working in
another repository passes `repo`.

The server doesn't use the client's roots. Claude Code's are the directory
it was started in and any `--add-dir` directories, and they don't change
when the agent changes directory either. The `--add-dir` directories are
all they would add, and with several roots the server can't tell which one
a call is for, so the agent passes `repo` there too.

## Clients

Choose your client (user-wide by default):

```sh
git issue mcp install --client claude
git issue mcp install --client codex
git issue mcp install --client opencode
```

Each runs the client's own `mcp add` command, preserving its other
settings. The default is `--client claude --scope user`, so the existing
`git issue mcp install` command still registers with Claude Code.
OpenCode's automatic installer and printed configuration target OpenCode 2.
The client must be installed and on PATH for automatic registration;
`--print` needs no client executable and changes nothing.

User registrations use this binary's stable absolute path, since a client
started from a desktop often has a shorter PATH than a terminal. `--name`
changes the server's name (default `git-issue`); for registration it
can't start with `-`, which the client's CLI would take for an option.

| Client | Automatic scopes | Shared project configuration |
| --- | --- | --- |
| Claude Code | `user`, `local`, `project` | `.mcp.json` |
| Codex | `user` | `.codex/config.toml`, using `--print` below |
| OpenCode 2 | `user`, `project` | `opencode.json(c)` |

`user` makes the server available in every project. Claude's `local`
registers it just for you in the current project. `project` registers it
in the shared configuration at the top of the work tree, even when run
from a subdirectory:

```sh
git issue mcp install --client claude --scope project
git issue mcp install --client opencode --scope project
```

These shared registrations use `git issue mcp`, so they work on another
machine too. Unsupported automatic scopes fail explicitly; they never
fall back to a different scope.

### Manual configuration

`--print` emits the selected client's configuration to merge into its
existing config file. The default JSON is also suitable for Claude
Desktop, Cursor and other clients using `mcpServers`:

```sh
git issue mcp install --print
```

```json
{
  "mcpServers": {
    "git-issue": {
      "command": "/abs/path/git-issue",
      "args": ["mcp"]
    }
  }
}
```

For Codex, `--client codex --print` emits TOML for the user config. Its
CLI registers only at user scope; to configure a project, merge the output
of this command into `.codex/config.toml`:

```sh
git issue mcp install --client codex --scope project --print
```

```toml
[mcp_servers."git-issue"]
command = "git"
args = ["issue", "mcp"]
```

Codex loads project config only for trusted projects. See
[Codex configuration](https://developers.openai.com/codex/config-basic/).

For OpenCode 2, `--client opencode --print` emits JSON with a local server
under `mcp.servers`, and its command and arguments in one array. With
`--scope project --print`, that entry is:

```json
{
  "mcp": {
    "servers": {
      "git-issue": {
        "type": "local",
        "command": ["git", "issue", "mcp"]
      }
    }
  }
}
```

See [OpenCode MCP servers](https://opencode.ai/docs/mcp-servers/) and its
[CLI commands](https://opencode.ai/docs/cli/commands/#mcp).

A client without a working directory (Claude Desktop) needs `"--repo",
"/path/to/repo"` in `args`, or tools called with `repo`.

To try it, run `npx @modelcontextprotocol/inspector git issue mcp`.

## Tools

| Tool | Does |
| --- | --- |
| `list_issues` | Issues that aren't done, newest first; filters for state, label, assignee, priority, workflow state, problems, conflicts and deleted issues, a sort order (`rank`: your order, as on the board), a limit (default 100) and the total |
| `show_issue` | One issue with its description and its updates, each a `comment` or an `update` (`kind`; deleted comments left out), with reactions, import provenance and purged comments marked |
| `search_issues` | Issues whose title, fields, description or comments contain a text, with the matching lines; a limit (default 50) and the total |
| `list_milestones` | The milestone catalog with each milestone's progress and blockers (`blocked_by`, `blocked`), each after the milestones that block it |
| `create_issue` | A new issue, with labels, assignee, priority, milestone, parent, blockers, dates, estimate, workflow state, rank, a host's own `X-` fields and import provenance; dates are `YYYY-MM-DD` or relative to today in the user's time zone (`today`, `+3d`, `fri`, `eom`) |
| `comment_issue` | A comment on an issue, with import provenance |
| `edit_issue` | Title, description and fields (a host's own `X-` fields too) in one commit; an empty value clears a field; `before` or `after` another issue places it in your order, among the issues of that one's board column |
| `react_issue` | An emoji reaction on an issue or a comment, or taking it back |
| `set_issue_state` | Close, reopen or set another state, with reason, fixing commit and release |
| `list_patches` | Patches (issues that propose a change), by default the open ones; filters for merged or closed ones, the base branch and whose review is asked for (`me`: yours) |
| `show_patch` | One patch: its revisions, reviews and reviewers, what is in the way of merging it, and its comments as threads with the lines they are about in the current revision, your drafts included |
| `patch_diff` | What a revision changes: files and text with the line numbers `comment_patch` takes; only some files, only the counts, or what changed since another revision |
| `create_patch` | Proposes a branch, with what it closes, reviewers, labels, or as a draft |
| `update_patch` | Records the branch's new commits as the next revision; another base, a note, more or fewer issues it closes |
| `comment_patch` | A comment on a patch, a file or lines of it, or an answer to one; at once, or as a draft for the review |
| `resolve_thread` | Settles a thread of comments, or opens it again |
| `review_patch` | Approves, requests changes or comments on one revision, with a summary and every draft of this clone |

A patch is an issue, so the issue tools work on it too: `edit_issue` its
title, labels, `draft` and reviewers, `set_issue_state` closes it without
merging, `comment_issue` and `react_issue` as on any. `list_issues` leaves
patches out, `search_issues` has them; every issue says what it is in
`kind`. See [Patches](#patches).

Purging stays out on purpose: it can't be undone, so it is
`git issue purge --yes` or the library's, not one agent call away.

Every tool returns structured content and declares its output schema. The
issue fields follow `git issue ls --json` ([json.md](json.md)), except that
`fields` is a list of `{ "key", "value" }`, `attachments` is a count,
`problems` have no `key` and `value`, and a field without a value is left
out instead of `null`. `show_issue`'s comments follow `show --json`'s
without `deleted` (deleted comments are left out) and `attachments`. Issues
also have:

- `version`: the issue's tip commit. Pass it as `expect_version` to a write:
  if the issue changed since, the write fails instead of overwriting the
  change.
- `done`: the state is `closed` or one of `git config issue.doneStates`.

Milestones follow the command line's rules: `milestone` is a name, which
links the one open catalog milestone with exactly that name and is otherwise
written as plain text; `milestone_id` takes a catalog milestone by ID prefix
or name; `milestone_mode` is `inherit`, `none` or `explicit`. An issue's
`forge_ids` are its IDs on `.gitissuez`'s mirrors (`gh#40`), and its
`milestone` is the linked milestone's name as it is now, `effective_milestone`
the name of the one it is in, inherited ones included.

Issues are named by their UUID or a unique prefix, like on the command line,
or by a forge ID: `gh#40` (a mirror's alias or name in `.gitissuez`), `#40`
(the default mirror's) or a `Provider-ID` (`github:owner/repo#40`).
A forge ID two issues carry is an error naming both.
Errors (an ambiguous prefix, closing an issue with open sub-issues, an
unknown workflow state, ...) come back as tool errors with a message saying
what to do. Arguments a tool doesn't know are ignored, except `number`:
issues have no numbers of their own since 0.8.0, so `create_issue` and
`edit_issue` refuse it and say to pass a forge ID as `id`.

## Patches

An agent as the author commits to a branch, calls `create_patch`, and
`update_patch` once it has committed what the review asked for. It answers
comments with `comment_patch`'s `reply_to` and settles them with
`resolve_thread`.

As the reviewer it finds what waits for it with `list_patches`
(`review_requested`: `me`), reads `show_patch` and `patch_diff`, and comments
on lines. In the diff each line comes after its number in the old and the new
file:

```
src/login.zig
@@ -1,4 +1,5 @@
    1     1  pub fn login(user: []const u8) !void {
          2 +    if (user.len == 0) return error.NoUser;
    2     3      const session = try open(user);
```

`line` is the right number, or with `side`: `old` the left one, for lines the
patch deletes. With `draft` a comment stays in this clone until
`review_patch` submits all of them with the verdict. An approval counts for
the revision it is given for, so pass the `revision` you read.

A patch's `patch` has the field names of `git issue patch --json`
([json.md](json.md#patch)). Reviews are the git identity's: an agent that
reviews what was proposed under the same identity can comment and request
changes, but its approval doesn't count.

## Resources and live updates

The server's repository (`--repo`, else the current directory) is also
served as resources, JSON in the tools' result types:

| URI | Same as |
| --- | --- |
| `git-issue://issues` | `list_issues` without arguments: the issues that aren't done, at most 100 |
| `git-issue://milestones` | `list_milestones` without arguments: the open milestones |
| `git-issue://issues/{id}` | `show_issue`; `id` is the UUID or a unique prefix (a template) |

A URI that names nothing, an unknown issue included, is a
resource-not-found error (-32002). Repositories named by `repo` have no
resources.

`resources/subscribe` takes any of them. The first subscription starts
watching the repository's git dir (only the issue refs, `packed-refs`,
`reftable/` and `config`), and from then on the server sends
`notifications/resources/updated` for each subscribed URI that a change
touched, whoever made it: `git issue`, another server, a TUI, a sync, this
server's own tools. The lists change with any issue or milestone; an issue
with its own changes, any milestone change and a change to git config.
What an issue shows of other issues (a parent's progress, `blocked`) isn't
followed. Notifications come once things have been quiet for 40 ms, at
least every 400 ms during a burst. Up to 128 subscriptions.

## Not in the server

Merging a patch (`git issue patch merge`) pushes to the base branch, and
sync (`git issue sync <remote>`) shares the issues: both are for you to run,
or to ask an agent for. Taking back or editing a draft, attachments, milestone
changes, deletion and quarantine stay on the command line for now.

The tools are built on the library (`Repo`, `query`, `projection`,
`Catalog`), not on the CLI's commands; see [design.md](design.md).
