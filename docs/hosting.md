# Hosting

`issuez-host` serves issuez repositories over SSH. Anyone can read the
issues. People who are not maintainers can create issues and comment, under
rules that each repository sets. The pre-receive hook (the git hook that runs
before a push is accepted) applies those rules to every push.

The server is a container: OpenSSH with one login, `git`, and
`issuez-host` as the only program a key can run.

## Run the server

1. Get the image. Each release publishes it for amd64 and arm64:

   ```
   docker pull ghcr.io/eurozig/issuez-host:latest
   ```

   `latest` is the latest release, `X.Y.Z` a release, and `edge` the
   latest commit on main. In the commands below, name it
   `ghcr.io/eurozig/issuez-host` in place of `issuez-host`.

   Or build it yourself. This needs docker:

   ```
   zig build container
   ```

   `zig build` cross-compiles `issuez-host` for Linux on this machine's CPU.
   To build for another CPU, add `-Dcontainer-arch=aarch64` (or another).
2. Start it with a volume for its data, and with your email and public key
   as the first admin:

   ```
   docker run -d --name issues --hostname issues.example.org \
     -p 2222:22 -v issues-data:/data \
     -e ISSUEZ_ADMIN_EMAIL=you@example.org \
     -e ISSUEZ_ADMIN_KEY="$(cat ~/.ssh/id_ed25519.pub)" \
     issuez-host
   ```

   > **Give the container its public name with `--hostname`.** The hostname
   > names the server in every number it gives
   > (`issuez:issues.example.org/project#12`), and these numbers stay in
   > the issues' history: it cannot change later. Without `--hostname`,
   > Docker names the container by its ID, and the server gives no numbers.

   On the first start, the volume has no registry, and setup reads the admin
   variables. Later starts ignore them. To change the size limit of
   attachments, also give `-e ISSUEZ_HOST_MAX_OBJECT_BYTES=<bytes>` (see
   Attachments).
   To turn off the numbers that the server gives new issues, give
   `-e ISSUEZ_HOST_NUMBERS=off` (see Numbers).
3. Create a repository: push to a name that does not exist yet. The URL is
   `ssh://git@<host>:2222/<name>.git`. Put everything you want to import in
   this first push, the issues included:

   ```
   git push ssh://git@issues.example.org:2222/project.git \
     'refs/heads/*:refs/heads/*' 'refs/issues/*:refs/issues/*' \
     'refs/milestones/*:refs/milestones/*'
   ```

   Only the first push is an import (see Repositories). `git push <url>`
   without refspecs pushes the current branch only. If the issues come in a
   later push, the hook checks their authors: commits by other people are
   refused.

   If you get `repository '<name>' not found`, the server does not see you
   as an admin. If you have several keys, read the next section.

`zig build test-container` builds the image, starts it with a new volume and
drives it over real ssh.

On every start, the container runs `issuez-host setup` and then sshd. Setup
is safe to run again. It makes the host keys only once. Thus the server keeps
its identity after you replace the image.

## Use it

People need an SSH key, and git with `git issue`. They do not register first.

1. Clone a repository:

   ```
   git clone ssh://git@issues.example.org:2222/project.git
   cd project
   git issue sync origin
   ```
2. Create issues and comments as usual, then push them:

   ```
   git issue create "Crash on start"
   git issue sync origin
   ```

The first push registers the key, with the one email that the push's commits
use. `git push` and `git issue sync` show the server's answer,
`Registered your key as ID 7, with you@example.org.` Later, `whoami` shows
the ID.

The server also gives each new issue a number, and shows it:
`issues.example.org#12 is issue 3f9a1c2 (Crash on start)`. Your next
`git issue sync` fetches the number (see Numbers).

The email in `git config user.email` is the account. The name is only for
display. To commit with another email, add it first:

```
ssh -p 2222 git@issues.example.org emails add you@home.example
```

`ssh git@<host> help` lists the commands. `whoami` shows the ID, its keys and
its emails.

### Several keys

The server accepts every key, so that anyone can read. Your ssh client offers
your keys one at a time, and the server accepts the first one. Thus ssh logs
you in with whatever key it offers first. If that key is not in your ID, the
server does not know that it is you. It refuses your pushes, because your
email belongs to your ID and not to that key. Admin commands and
push-to-create fail too. In these cases the server adds a hint:
`hint: this key has no ID. Run 'ssh git@<host> whoami' to see which key ssh
uses.`

To see which key ssh uses, run `whoami`. It shows the key's fingerprint, and
marks it `(this key)` when it is in your ID:

```
ssh -p 2222 git@issues.example.org whoami
```

To make every key work, add all your public keys to your ID. Connect with a
key that is in your ID, once for each other public key:

```
ssh -p 2222 -i ~/.ssh/id_ed25519 -o IdentitiesOnly=yes git@issues.example.org \
  keys add < ~/.ssh/id_other.pub
```

As an alternative, tell ssh which key to use for the server, in
`~/.ssh/config`:

```
Host issues.example.org
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
```

For one push only, set the key in `GIT_SSH_COMMAND`:

```
GIT_SSH_COMMAND='ssh -i ~/.ssh/id_ed25519 -o IdentitiesOnly=yes' git push
```

## Identities

An ID is a set of entries that belong to one person. The server gives it a
number. Commits never carry the number: the git email in a commit is what
identifies its author.

An entry has a type:

- `ssh:` is an SSH key fingerprint, as `ssh-keygen -lf` shows it.
- `mail:` is an email, or `*@<domain>` for every email of a domain (a
  wildcard).

These rules apply:

- A key and an email belong to one ID only.
- An ID can have many keys and many emails. One email can be its primary.
- Emails compare without regard to ASCII case. `you+tag@` is another email
  than `you@`.
- Anybody can claim an email that no ID has.
- Only registry admins add wildcards. A wildcard wins over the exact emails
  that it covers. Those emails stay in the registry, dormant. If the
  wildcard goes, they become active again. A banned email wins over a
  wildcard.
- A removed email goes back to the pool at once, so that a person can move it
  to another ID.
- When an ID loses its last key, the ID goes, and all its emails go back to
  the pool.

Two IDs have names, not numbers. `anonymous` is every key that no ID has: it
can read and register, and nothing else. `banned` holds banned emails,
domains and keys. Nobody can claim them, and no commit can use them.

Warning: a freed email keeps its old commits. Whoever claims it next becomes
the author of those commits for every rule of the policy. For example, they
own the issues that the email opened. For this reason, `emails remove` and
removing the last key need `--yes`.

## The registry

The registry holds the IDs. It is private: the server does not publish keys
or emails through it. One registry serves every repository on the server, so
a person registers once.

It is the file `registry` on the branch `main` of `/data/registry.git`. Each
change is a commit, so the history shows who changed what. One entry is on
each line:

```
# issuez-host registry: <id> <type>:<value> [primary]
next 8
1 ssh:SHA256:MNbl9IHFNMvUvOn80iFI+nX2hIdzye1sJTvPphRiy8k
1 mail:carol@example.org primary
7 ssh:SHA256:Xq3TbQ6r3hKqvHJNTwcB8O9nW1QmVL0Eb+QI1yq2y0o
7 mail:alice@example.org primary
7 mail:alice@old-job.example
banned mail:*@spam.example
```

`next` is the number the next ID gets. Numbers are never used again. Other
entry types are kept and ignored, so that later versions can add types.

Beside the registry, `registry.git` holds a policy file, `policy`. The admins
that it names are the registry admins. Its other rules are not used, except
`anonymous allow register` or `deny register`. That rule decides whether a key
can sign up with `emails add`.

## The policy

Each repository has its own policy: the file `policy` in the ref
`refs/meta/public-policy`. Only the repository's admins can push it. A pushed
policy must parse, else the push is refused.

```
admin mail:carol@example.org
admin ssh:SHA256:MNbl9IHFNMvUvOn80iFI+nX2hIdzye1sJTvPphRiy8k

user allow create comment react
user allow own:description own:field:Title own:field:State
user deny field:X-Locked
```

An `admin` line names one admin by email or by key. If an `admin` line names
the pusher's key or one of their ID's emails, the pusher is an admin.

A `relay` line names one relayer by key or by email, in the same way:
`relay ssh:<fingerprint>` or `relay mail:<email>`. A relayer can push commits
by other authors, for example the issues that a mirror brings from a forge.
No rule and no `all` gives this, and the policy names no relayer by default.
See Mirrors.

The roles are `anonymous` (a key that no ID has), `user` (an ID) and `admin`.
A rule line is `<role> allow <actions>` or `<role> deny <actions>`. These are
the actions:

- `register`: a first push, or `emails add`, creates an ID. Only `anonymous`
  has this action. `anonymous` has no actions other than `register` and
  `attachments`.
- `create`: create an issue.
- `comment`: comment, or edit, delete and restore one's own comment.
- `react`: react to an issue or a comment.
- `moderate`: edit, delete or restore another person's comment.
- `description`: edit an issue's description.
- `field:<Key>`: change a field, for example `field:Labels`. `field:*` is
  every field.
- `locked`: write to a locked issue.
- `attachments`: add, rename or remove attachments. For `anonymous`, it
  lets a key without an ID upload an attachment's bytes. `git issue sync`
  uploads the bytes before it pushes, and that push is what registers a new
  key.
- `milestones`: push milestones.
- `purge`: push tombstones (format.md §10).
- `refs`: push refs outside the issue namespaces, for example code, and a
  mirror's state (`refs/issuez-mirror/<name>`, see Mirrors).
- `all`: every action.

`own:` limits an action to the pusher's own issues: the issues whose first
commit has an email of the pusher's ID. It applies to `comment`, `react`,
`moderate`, `description`, `field`, `locked` and `attachments`.

If an `allow` rule of the role matches an action and no `deny` rule matches
it, the action is allowed. A role that the file does not mention keeps its
defaults:

```
anonymous allow register attachments
user allow create comment react attachments
user allow own:description own:field:Title own:field:State
admin allow all
```

The first rule for a role replaces all its defaults. To close sign-ups,
write `anonymous deny register`.

## What a push must pass

The hook takes these steps for each push:

1. It locks the registry, which every repository shares.
2. It finds the ID of the pusher's key. A banned key is refused.
3. It reads the author emails of the push's new commits.
4. For a key that no ID has, the push must have exactly one email. Nobody can
   have it, and it cannot be banned. The policy must let anonymous users
   register. The key and the email become a new ID.
5. For a key that has an ID, every author email must be the ID's own, unless
   the pusher is a relayer. A push never adds an email to an ID that exists.
   The role and the relayer test use the key and the ID's emails only. An
   email in the push that is not the ID's never makes the pusher an admin or
   a relayer.
6. It runs the format check, `git issue push-check`, with every author
   enforced (format.md §11). For a relayer, commits by other authors pass.
   The policy decides whether the pusher can push tombstones. Nobody can
   give the server's numbers: the format check refuses them.
7. It applies the policy to each new commit, for the pusher's role.
8. Each attachment that a new commit adds must have its bytes on the server
   already (see Attachments).
9. If the push passes, it saves a new ID to the registry. After a relayer's
   push, it bans each author email that no ID has, as after an import, and
   lists them.

The hook prints each problem, so the pusher sees why a push was refused:

```
remote: error: refs/issues/…: the policy doesn't let users do field:State on someone else's issue in 3f9a1c2d8b0e
remote: error: push refused
```

What a commit does decides which actions it needs:

- The first commit of an issue is `create`, and a field action for each field
  that it sets.
- A description edit is `description`, and a reaction is `react`.
- An edit, delete or restore of a comment is `comment` for one's own comment,
  and `moderate` for another person's.
- A commit whose text is a comment (format.md §2) is `comment`.
- Each field trailer is `field:<Key>`. `X-Attachment` and
  `X-Attachment-Removed` are `attachments`. `X-Number`, which clients before
  0.8.0 wrote, is no action: it does nothing (format.md §3).
- Any commit to an issue that was locked before the push is also `locked`.

A trailer that repeats a field's current value counts as a change to that
field. `git issue` writes only real changes.

A merge commit is different. `git issue sync` writes its merges as
`git-issue <git-issue@invalid>`, and the format check proves that they add
nothing, so they need no action. Other merges, for example upstream
git-native-issue's, which are written as the user, restate the fields that
their parents resolve to. A restated value is no change. A merge needs the
actions for the fields that it sets to another value, for its events and for
its text, as any other commit does.

## Commands

People run these as `ssh git@<host> <command>`. A command works on the ID of
the key that connects.

```
help
whoami
keys   list | add <type> <base64> [comment] | remove <fingerprint> [--yes]
emails list | add <email> | remove <email> [--yes] | primary <email>
```

`keys add` without a key reads it from stdin:

```
ssh git@<host> keys add < ~/.ssh/id_ed25519.pub
```

If the registry policy lets anonymous users register, a key without an ID
can sign up with `emails add <email>`.

Registry admins also have these commands:

```
admin show <ID | email | fingerprint>
admin ban <email | *@domain>
admin unban <email | *@domain | fingerprint>
admin wildcard add <ID> <domain>
admin wildcard remove <domain>
admin give <email> <ID>
repo list
repo delete <name> [--yes]
```

`admin ban` of an email that an ID holds bans the person: every key, email
and wildcard of the ID goes to `banned`, and the reply lists them. An email
that an ID has only through its wildcard is banned alone. `admin unban` frees
one entry at a time: an email, a domain or a key. A freed key has no ID.
`admin give` moves an exact email to an ID, or to `banned`. Each change is a
registry commit that names the admin.

## Numbers

The server gives each new issue a short number, such as `#12`. Clients
cannot do this safely, because two offline clones can pick the same number.
Thus the format makes numbers the host's job (format.md §9 and §11).

- After the server accepts a push, git runs the `post-receive` hook. The
  hook gives a number to each issue of the push that has no number from this
  server. Issues get numbers in the order of their creation.
- The number is one commit on the issue, by `issuez-host
  <issuez-host@invalid>`:

  ```
  Number the issue #12 on issues.example.org

  Provider-ID: issuez:issues.example.org/project#12
  ```

  The `Provider-ID` names the server by its hostname and the repository by
  its name. So the server's numbers are a source of their own, next to a
  forge's (`github:acme/project#40`) and another server's: they never
  collide.
- The pusher sees `remote: issues.example.org#12 is issue 3f9a1c2 (Crash on
  start)`. If the repository's `.gitissuez` at `HEAD` names the server in a
  `[host]` section, the line uses its alias instead: `fc#12 is issue …`.
- A client gets the number with its next `git issue sync`. A sync keeps the
  server's number, also when the client changed the issue in the meantime.
  Then `git issue show issues.example.org#12`, or `fc#12` with the alias
  (docs/config.md), and the TUI find the issue by its number. A bare `#12`
  is the default source's number: the server's only when `.gitissuez`
  makes it the default (`[mirrors] default = fc`).
- The server never uses a number again, not even after its issue is purged.
  The repository's git configuration value `issuez-host.nextNumber` holds
  the next number. Without it, the server starts one above the highest
  number it gave in the repository.
- A deleted issue gets no number.
- Nobody else gives the server's numbers, not even an admin: the format check
  refuses a pushed `Provider-ID` that names this server. An import keeps the
  numbers that this server gave before, for example from a backup.
- `X-Number`, which clients before 0.8.0 wrote, is no number. A push with it
  passes, and the server numbers the issue as any other.

The server numbers every repository: an import, a repository that was in the
volume before, and one with a primary mirror (see Mirrors). With Docker's
default hostname, the container's ID, the server gives no numbers, and setup
and the hook say to start the container with `--hostname`.

A push never waits for its numbers, and a refused push uses no number. If
the hook cannot give a number, it prints a warning and the push stays done.
The next push or the next run of `setup` gives the number.

To turn numbering off on the whole server, start the container with
`-e ISSUEZ_HOST_NUMBERS=off`. Then the server gives no numbers, after a push
or in `setup`. If you turn numbering on again, the server goes on from its
counter, and the next start of the container numbers the issues that came
in while it was off.

A plain `git push` of an issue that the server numbered after your last
push is refused as `(fetch first)`. `git issue sync` fetches and merges
first, so it does not have this problem.

## Mirrors

A mirror (docs/mirror.md) keeps the issues of a repository the same as on
GitHub, Gitea or Forgejo. The mirror runs in a clone, for example in CI, and
can use this server as its git remote.

- After each run, the mirror pushes its state, `refs/issuez-mirror/<name>`,
  to its git remote. The state is what the forge showed at the last run.
  With it, every place that runs the mirror starts from the same snapshot.
  The format check accepts a state only as a create or a fast-forward, with
  one file, `state`, in each commit (format.md §11). The `refs` action
  decides who can push it. By default, only admins can.
- A mirror's pull writes the trailer `Provider-ID`, which links an issue to
  its copy on a forge. This is the action `field:Provider-ID`. By default,
  only admins have it, so a user cannot link an issue to another issue on a
  forge.
- The forge's numbers and the server's are two sources: an issue that a
  mirror brings has both, the forge's (`gh#40`) and the server's
  (`fc#12`). A primary mirror does not change what the server numbers.
- A mirror's pull writes commits by the issues' authors on the forge. The
  hook refuses commits whose author email is not one of the pusher's,
  unless the policy names the pusher in a `relay` line.
- If the server refuses your `git issue sync`, and `.gitissuez` names a
  primary mirror that your clone trusts, sync offers to send your issues
  and comments to that forge as you (docs/mirror.md). They come to this
  server through the mirror. Without a primary mirror, sync asks no forge,
  because this server is not one. It shows the hook's reasons.

To run a mirror into this server, give it an ID of its own:

1. Make a key for the mirror only, for example in CI. Do not use a person's
   key.
2. Push one issue of the mirror's own with that key. The push registers the
   key with the mirror's email as a new ID.
3. As an admin of the repository, add these lines to its policy:

   ```
   admin ssh:<the mirror's fingerprint>
   relay ssh:<the mirror's fingerprint>
   ```

4. Run the mirror with the key, and this server as its git remote.

The policy applies to relayed commits for the relayer's role, not the
authors'. A relayed issue is not the relayer's own, so a relayer that is
only a user can relay comments, but no new issue (its first commit sets
`State`), no label and no close. That is why the mirror is also an admin.

After each relayed push, the server bans the authors' emails that no ID has,
and lists them, as after an import. Nobody can then claim a forge user's
email with a first push. When that person wants to push here, an admin
lifts the ban, and their first push registers their key.

A relayer can write in anybody's name, registered users included, because a
mirror must carry the comments of people who also have an ID here. Name only
a key that does nothing but run the mirror, and name it with `relay ssh:`.
A person's own key stays unnamed, so their sync never relays by accident:
foreign commits in their clone are refused, as without relaying.

## Repositories

A registry admin creates a repository with a push to a name that does not
exist. A name has only `a-z`, `0-9`, `.`, `_` and `-`, and ends in `.git`.
You can leave out the `.git` in every URL and command: `project` is
`project.git`.
When anybody else pushes to a free name, or fetches it, the answer is
`repository '<name>' not found`. Only admins learn which names are free.

The server creates the repository with a policy that names the pusher as its
admin. The first push into it is an import:

- Only a registry admin can make it.
- The format check applies. The author rules and the policy do not, because
  an existing project's history has commits by many people. A pushed
  `refs/meta/public-policy` replaces the first policy.
- After the import, the server bans every author email of the history that no
  ID has. It lists them, so that the admin can lift each ban or give each
  email to its owner's ID. Without the bans, anybody can claim a maintainer's
  email with a first push and own the maintainer's issues.

Every later push gets the usual checks. If the import is refused, the next
push is an import again. The import's issues get numbers, as after any push.
Numbers that this server gave before stay (see Numbers).

`setup` does the same for the repositories that are in the volume at the
start. A repository without a policy gets one that names the registry admins.
Then setup bans the emails of its history that no ID has. It gives numbers
to the issues that have none (see Numbers).

## Attachments

Images on issues (docs/attachments.md) need git-lfs 3.0 or later on the
client. git-lfs then transfers the bytes over the same SSH connection: it
runs `git-lfs-transfer`, which `issuez-host` serves. The server needs no
git-lfs and no HTTP. `git issue sync` uploads the bytes before it pushes
the refs, and `git issue attach cat` downloads them when it needs them.

- Anyone can download bytes, as anyone can read.
- An upload needs the `attachments` action for the key's role in the
  repository's policy. The default policy gives it to users, on any issue.
- By default, a key without an ID can upload too (`anonymous allow
  attachments`). Thus a new user's first `git issue sync` works even if it
  carries images: the bytes go up first, and the push that follows registers
  the key. A repository that writes only `anonymous allow register` makes new
  users register first, with a push without attachments or with
  `emails add`. The server then refuses their uploads, and git-lfs shows the
  reason.
- One object can have at most 15 MiB. To change the limit, start the
  container with `-e ISSUEZ_HOST_MAX_OBJECT_BYTES=<bytes>`. The format allows
  at most 64 MiB. `git issue` itself refuses more than 5 MiB, until a user
  raises its limit.
- The server makes sure that the SHA-256 and the size of each object match.
  It does not check that the bytes are an image.
- A push that adds an attachment is refused if the server does not have its
  bytes. Then readers can always fetch them.
- A registry admin's upload to a name that does not exist creates the
  repository, as a push does. Thus a first sync of a project with
  attachments imports it.

The bytes are stored as git-lfs stores them, in
`/data/repos/<name>.git/lfs/objects/`. The server does not support LFS
locks.

## The data directory

All of the server's data is in one directory, `/data` in the container. To use
another directory, set `ISSUEZ_HOST_DATA` or give `issuez-host --data <dir>`.

```
/data/repos/<name>.git    the repositories (bare), with their lfs/objects/
                          and issuez-host-numbers.lock, the numbering lock
/data/registry.git        the registry and the registry policy
/data/registry.lock       the registry lock
/data/hooks/pre-receive   a link to issuez-host, for core.hooksPath
/data/hooks/post-receive  the same link, for the numbers
/data/ssh/                sshd's host keys
```

To back up the server, copy this directory while the container is stopped.

## Security

The design trusts only what sshd proves: that the person who connects has
the private key of a public key.

A person with a key can do these things:

- Read every repository. Reads are public.
- Register once, with one email that nobody has.
- Write as their ID's emails, and only as the policy allows.

A person with a key cannot do these things:

- Run a shell or any program other than `issuez-host`. sshd runs the forced
  command for every key, with `restrict`. sshd allows no forwarding, no
  tunnel, no TTY, no user environment and no sftp.
- Author a commit with another person's email. The hook refuses it.
- Change history. The format check refuses rewrites and deletes, except
  tombstones from people that the policy lets purge.
- Learn which repository names are free, or read the registry.

These risks remain:

- Emails are not verified. A person can claim any email that nobody has,
  including an email that is not theirs. To protect a domain, give it to an
  ID with `admin wildcard add`, or ban it.
- An email that goes back to the pool brings its old commits to the next
  person who claims it (see Identities).
- Sign-ups cost nothing, so one person can make many IDs. The server has no
  rate limits or IP bans yet.
- Email comparison ignores the case of the whole address. RFC 5321 lets the
  part before the `@` be case-sensitive. This server treats `Alice@` and
  `alice@` as one email.
- A key that someone steals acts as its ID until somebody removes it with
  `keys remove`, or bans it.
- The server does not delete attachment bytes that nothing references any
  more. Until it does, a purge does not remove the bytes of a purged
  comment's attachments from the server.
- The size limit of one object and the upload rule are the only limits on
  disk use. There is no quota per repository or per user. By default, a key
  without an ID can upload too. To stop that, write `anonymous allow
  register` in the policy.

## Not built yet

- A terminal UI over SSH: sign-up and key management, then the issuez TUI,
  read-only for anonymous keys.
- Turning numbering off for a repository.
- Deleting attachment bytes that nothing references any more.
- Reads and pushes over HTTP.
- Rate limits, IP bans, and links to GitHub accounts by their published keys.
- Sync between several servers.
- Wildcards for subdomains (`*@*.example.org`).
