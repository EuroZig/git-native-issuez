# Issues from people without push access

A repository's issues live in its `refs/issues/*`, and only people who
can push write there. Everyone else reaches them through the forge's own
issue tracker: the repository's mirror ([mirror.md](mirror.md)) keeps
the forge's issues and `refs/issues/*` the same, both ways. The forge
signs people in and decides what they may do, so nothing on the forge
has to change. This page is for each side: people on the web, people
with `git issue` or the terminal UI, and maintainers.

## On the web

Use the forge's issues as usual: open issues, comment on anyone's,
react, edit and close your own. The next mirror run brings it in, and
the other forges get it from there. What people write with `git issue`
shows up there too, posted by the mirror's account with a line saying
who wrote it.

## With git issue, without push access

Work in your clone as anyone does. `git issue sync` notices that the
remote refuses your push, checks with the forge that you can't push
there, and asks once:

```
You can't push to acme/app. Send your issues and comments to GitHub as @you? [Y/n]
```

Yes sets `git config issue.origin.send true` (no: `false`; run it
yourself to change your mind). Sending takes your own token: sign in
with `git issue auth login` first ([auth.md](auth.md)). The forge is
`.gitissuez`'s mirror (the default when there are several), else the one
the remote's URL names.

From then on `git issue sync` sends instead of pushing (`--no-send`
pushes instead, once; `--dry-run` says what would go):

- issues you opened: their title and description;
- on your own issues: title, description, close (with a reason), reopen;
- your comments, and their edits and deletes;
- your reactions, on any issue or comment.

They appear on the forge as yours, under your account. The repository's
mirror takes them in under the same IDs, so links and references in your
clone stay right.

**What the forge won't take from you fails at once.** The forge lets
people without push access set none of labels, assignees, milestones or
dates, change others' issues or comments, comment on a locked issue,
delete issues, or attach files from here. `git issue`, the MCP server and
the terminal UI refuse those right away and say why:

```
error: GitHub (acme/app) wouldn't take that from you: the forge takes
       only a title and a description from you (Labels)
```

`--local` writes it anyway and marks the issue as Git-only. Forge sync
leaves the whole issue alone, because its current text and fields can
combine local-only and other edits. Ordinary Git sync still carries it.

**Waiting.** Until the mirror has run, what you sent is waiting: `ls`,
`show` and the terminal UI say so ("waiting for acme/app: sent, not
mirrored yet"), and `--json` has `"waiting"`. When the remote has the
mirror's copy with everything you sent, the next `git issue sync` takes
that copy in place of yours ("Arrived ..."); yours is kept under
`refs/issuez-sync/<remote>/replaced/`. Nothing appears twice.

If a local-only change (one written with `--local`) sits beside ones
that went, the issue is quarantined instead, since taking the remote's
copy would lose it: `git issue quarantine` shows it and what to do.

The terminal UI's sync (`y`) asks the same question in a dialog when a
push is refused, and sends the same way.

## For maintainers

1. Name the forges in a committed `.gitissuez`; with several, the one
   people should use as the default ([mirror.md](mirror.md#setting-it-up)).
2. Run the mirror: from cron, or better from CI, so issues come in
   within a minute. On GitHub, a workflow on `issues` and
   `issue_comment` runs `git issue sync --issue <the event's issue>`,
   plus a scheduled full run for everything else
   ([mirror.md](mirror.md#one-issue-from-an-event)). The
   [issuez-sync](https://github.com/EuroZig/issuez-sync) action does
   both; this project's own
   [workflow](https://github.com/EuroZig/git-native-issuez/blob/main/.github/workflows/issuez.yml)
   uses it.
3. Let the mirror write as a bot, not as a person (a person's token makes
   every copy look like theirs; [auth.md](auth.md#the-tokens-to-make)):
   - GitHub Actions' own token works with `issues: write`; the mirror's
     posts then show as github-actions[bot], and they start no workflow,
     so nothing loops.
   - On other forges, a dedicated account (`acme-mirror`) with a token
     limited to the repository. Its writes start that forge's workflows:
     skip them in their `if` (`github.actor != 'acme-mirror'`).

   Switching between the two is safe: the mirror remembers every account
   it wrote as.

   People with push access who trusted the mirror (the default when there
   are several) and saved a token for its forge post their own new issues and comments there as
   themselves, before each push; the mirror links them instead of posting
   copies (`git config issue.<remote>.send false` turns sending off;
   [mirror.md](mirror.md#as-yourself-with-push-access)).
4. Moderate on the forge: a conversation you lock there is locked here and
   on the other forges, and comments from here wait until it is unlocked;
   a comment you hide on GitHub is deleted here and on the other forges.

What keeps it safe: the mirror trusts its own hidden markers only on what
its own accounts wrote. Someone who copies a marker gets an ordinary
issue or comment of theirs, never a claim on one here. Only an issue
whose marked ID is new here keeps that ID, which is what lets a clone's
issue keep its ID.

On Forgejo (Codeberg or your own instance), the same works with stock
Forgejo.
