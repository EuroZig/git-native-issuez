# Signing in to the forges

`git issue import`, `export` and `sync` (with mirrors, or a provider) talk
to GitHub, Gitea and Forgejo over HTTP themselves, with a token. Without a
token of their own they use the forges' CLIs (`gh`, `gt`) when those are
installed and signed in, as before. Nothing needs installing for a cron host, a
container or Windows: a token in the environment is enough.

```
export GH_TOKEN=github_pat_...           # github.com
export FORGEJO_TOKEN=...                 # Codeberg (Forgejo)
export GITEA_TOKEN=...                   # gitea.com
git issue sync
```

Or save a token once, for every repository on this machine:

```
git issue auth login                     # the default mirror's forge, the remote's, or github.com
git issue auth login --host codeberg.org
git issue auth status                    # who each token is, and its scopes
```

## Which token a host gets

The first one found:

1. `--token <token>`; then the variable a mirror names
   (`git config issue.mirror.<name>.tokenEnv MY_VAR`);
2. the environment:
   - github.com: `GH_TOKEN`, then `GITHUB_TOKEN` (in GitHub Actions, the
     run's own token: what it writes shows as github-actions[bot]);
   - other GitHub hosts (Enterprise): `GH_ENTERPRISE_TOKEN`, then
     `GITHUB_ENTERPRISE_TOKEN`;
   - Gitea: `GITEA_TOKEN`; Forgejo (Codeberg): `FORGEJO_TOKEN`. These name
     no instance: they go to the forge's default one (gitea.com,
     codeberg.org), or to the one `GITEA_INSTANCE_URL` or `GITEA_CLI_HOST`
     (Gitea), `FORGEJO_INSTANCE_URL` or `FORGEJO_CLI_HOST` (Forgejo) names.
     With two such forges, give each mirror its own variable with
     `tokenEnv`;
3. the token `git issue auth login` saved for the host;
4. git's credential helper for the host (`git credential fill`), never
   prompting: a helper that holds a forge token, like Git Credential
   Manager's, works as it is;
5. Gitea and Forgejo: git-native-issue's token files,
   `~/.config/git-native-issue/<forge>-token`, for the same instance as
   the variables;
6. with `issue.transport = http` only: `gh auth token`, `gt auth token`.

None: public repositories can still be read, anonymously; writes and
private repositories fail with what to set.

## Which way: HTTP or the CLIs

`git config issue.transport`, or `--transport` on the command (each clone
its own, so not in `.gitissuez`):

| Value | What |
| --- | --- |
| `auto` (default) | HTTP when steps 1 to 4 find a token; else `gh` or `gt` when installed, with their own login; else HTTP without a token |
| `http` | always HTTP, with any token found, `gh`'s and `gt`'s too |
| `cli` | always `gh` or `gt`; Gitea and Forgejo get the token found, in `gt`'s environment |

`git issue mirror status` says which way each mirror goes and where its
token comes from.

## The tokens to make

A personal access token, made on the forge's page:

| Forge | Page | Scopes |
| --- | --- | --- |
| GitHub | `https://github.com/settings/tokens` (classic) or fine-grained tokens | classic: `repo` (`public_repo` is enough for public repositories); fine-grained: the repository, with Issues read and write, Metadata read, Contents read |
| Gitea, Forgejo | `https://<host>/user/settings/applications` | `write:issue`, `write:repository`, `read:user`; a token limited to the repository: `write:issue`, `write:repository` (below) |

For a mirror, the token is a bot's, never a person's: the forge shows
every copy as written by the token's account, so with a person's token
everything mirrored there, other people's comments too, shows as theirs,
fills their notifications and profile, and depends on them staying. On
GitHub, in GitHub Actions, the run's own token is the bot
(github-actions[bot]): no secret, and its writes start no workflow. On
other forges, make a dedicated account (`acme-mirror`) and give it a
token limited to the repository. A person's own token is for trying it
out. People post as themselves from their own clones, not from CI
([mirror.md](mirror.md#as-yourself-with-push-access)). So that a person's
token doesn't run a mirror by accident, a plain `git issue sync` runs the
mirrors only in CI, unless `git config issue.mirrorOnSync true` says
otherwise ([mirror.md](mirror.md#in-a-clone)).

### Tokens limited to one repository

For CI, a token that reaches only the mirrored repository is the safer
one: a fine-grained token on GitHub, a token limited to the repository on
Forgejo (Codeberg). Forgejo's can't have the user scope, so it can't say
which account it is, though a mirror must know (only its own posts'
hidden markers count, and its own reactions there). Nothing needs
setting: the mirror takes the account its state remembers from earlier
runs, and learns it from its first write there, whose answer names the
author. GitHub's fine-grained tokens say who they are; the run's own
token is github-actions[bot].

## `git issue auth`

- `git issue auth login [--host <host>] [--forge <forge>] [--with-token]`:
  says where to make a token and which scopes it needs, reads it (hidden;
  with `--with-token` from stdin, for scripts), asks the forge who it is
  (`GET /user`), and saves it. A GitHub classic token without `repo` or
  `public_repo` is refused. Without `--host` (here and for `logout` and
  `token`), the default mirror's forge (the only one, or `[mirrors] default`)
  when this clone trusts it, else the
  forge of the remote that sync uses, else github.com; `--forge` names the kind of a host git issue
  can't tell (it asks `/api/v1/version`, else takes GitHub Enterprise).
- `git issue auth status [--host <host>]`: every host with a saved token,
  github.com when `GH_TOKEN` or `GITHUB_TOKEN` is set, and the forges
  `.gitissuez` mirrors to: the account, where the token comes from, its
  scopes. Each token is checked; the exit status is 1 when one fails.
- `git issue auth logout [--host <host>] [--login <login>]`: forgets the
  saved token. It keeps working until revoked on the forge's page.
- `git issue auth token [--host <host>]`: prints the token a host gets,
  for scripts.

In the terminal UI, whatever wanted a token asks for one: an import the
forge refuses, sending in place of a push, a refused push (to find out
whether you may push), a mirror whose forge refuses the login, and, once
a session, posting as you before the push. The token is checked and
saved as `auth login` does, then the import or sync runs again. Library:
`issuez.auth.login`.

## Where tokens are saved

`credentials.zon` in `git-issue/` of the user's configuration folder, next
to the terminal UI's `tui.zon`: `$XDG_CONFIG_HOME` (default `~/.config`) on
Linux and the BSDs, `~/Library/Application Support` on macOS,
`%LOCALAPPDATA%` (else `%USERPROFILE%\AppData\Local`) on Windows. A
variable that is empty or not an absolute path counts as unset, so the
file never lands in the folder a command runs in. `GIT_ISSUE_CREDENTIALS`
names another file.

It holds the tokens as text, like `gh`'s and `gt`'s own files: it is
written readable by you only (mode 0600, in a 0700 folder), and git issue
refuses to read it once others may. Keep it out of backups you share;
`logout` and revoking the token on the forge undo a login.

## Over HTTP

- The API's address: `https://api.github.com`, `https://<host>/api/v3` for
  GitHub Enterprise, `https://<host>/api/v1` for Gitea and Forgejo.
  `GIT_ISSUE_API_URL` replaces it for every host (tests, an instance served
  over plain HTTP).
- The token goes only to the API's host and the instance's, over HTTPS.
  Redirects of reads are followed; a hop to another host (GitHub's image
  storage) goes without it.
- TLS against the system's certificates. `HTTPS_PROXY`, `HTTP_PROXY` and
  `ALL_PROXY` are used unless `NO_PROXY` names the host.
- A request that answers 502, 503 or 504, or a rate limit with a short
  `Retry-After`, is tried once more; longer limits stop the run (exit
  status 75 for a mirror, so cron tries again later).
