//! Top-level usage. Like upstream, usage goes to stdout and exits with 1.

const context = @import("../context.zig");
const common = @import("../common.zig");
const build_options = @import("build_options");

pub const text =
    \\usage: git issue <command> [<args>]
    \\
    \\Upstream-compatible commands:
    \\   create      Create a new issue
    \\   ls          List issues
    \\   show        Show an issue with its comments
    \\   comment     Add a comment to an issue
    \\   edit        Change issue metadata
    \\   state       Close or reopen an issue
    \\   search      Search issues by text
    \\   import      Import issues from GitHub, Gitea or Forgejo
    \\   export      Export issues to GitHub, Gitea or Forgejo
    \\   merge       Merge issues from a remote
    \\   fsck        Check issue data integrity
    \\   init        Configure the repository for issue tracking
    \\   version     Print version information
    \\
    \\git-native-issuez commands:
    \\   push        Push issues to a remote
    \\   sync        Merge from and push to a remote, or sync with a provider
    \\   mirror      Set up the forges issues are mirrored to (.gitissuez)
    \\   auth        Sign in to GitHub, Gitea and Forgejo with a token
    \\   close       Close an issue (state --close)
    \\   reopen      Reopen an issue (state --open)
    \\   delete      Delete an issue (restore brings it back)
    \\   restore     Restore a deleted issue
    \\   tree        Show the parent/child tree with progress and blockers
    \\   milestone   Create, list and manage milestones
    \\   patch       Propose, review and merge changes
    \\   attach      Attach images to an issue (add, ls, cat, rename, rm)
    \\   react       React to an issue or a comment
    \\   purge       Remove an issue or a comment from history for good
    \\   push-check  Check a push in a server's pre-receive hook
    \\   status      Show unpushed, quarantined and conflicted issues
    \\   quarantine  Resolve a quarantined issue
    \\   completion  Print a shell completion script (bash, zsh, fish)
++ (if (build_options.tui) "\n   tui         Interactive terminal UI" else "") ++
    (if (build_options.mcp)
        "\n   mcp         Serve the issues to coding agents (MCP, stdio)"
    else
        "") ++
    \\
    \\
    \\Run 'git issue <command> --help' for details on a command.
++ (if (build_options.tui) "\nIn a terminal, 'git issue' alone opens the terminal UI." else "") ++
    \\
    \\GitLab and Azure DevOps: use upstream git-native-issue's git-issue-import /
    \\git-issue-export / git-issue-sync on the same repository, see
    \\https://github.com/remenoscodes/git-native-issue#platform-bridges
    \\
;

pub fn usage(comptime B: type, ctx: *context.Context(B)) u8 {
    ctx.out.writeAll(text) catch {};
    return common.exit_error;
}
