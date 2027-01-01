//! `git issue mcp --help`. A module of its own, imported by the CLI too, so
//! that builds without the MCP server still have it for completions and man
//! pages.

pub const text =
    \\usage: git issue mcp [--repo <path>]
    \\   or: git issue mcp install [--client <client>] [--scope <scope>]
    \\                             [--name <name>] [--print]
    \\
    \\Serve the repository's issues to MCP clients (coding agents) over
    \\stdio: newline-delimited JSON-RPC on stdin and stdout. Tools list,
    \\show and search issues and milestones, and create, comment on, edit,
    \\close and reopen issues; others propose, show and review patches. For
    \\a client's configuration, the command is `git` with the arguments
    \\`issue mcp`. Each tool takes an optional repo, the absolute path of
    \\another repository.
    \\
    \\install registers the server through the selected client's CLI:
    \\Claude Code (the default), Codex or OpenCode 2. User registrations
    \\use this binary's stable absolute path. Project registrations use
    \\`git issue mcp` at the work tree's top, in .mcp.json (Claude) or
    \\opencode.json(c) (OpenCode).
    \\
    \\Automatic scopes: Claude user/local/project; Codex user; OpenCode
    \\user/project. --print instead emits the client's JSON, or Codex TOML,
    \\to merge into its config. Codex project config: .codex/config.toml
    \\(loaded only for trusted projects).
    \\
    \\Options:
    \\   --repo <path>     The repository (default: the current directory)
    \\   --client <client>  claude (default), codex or opencode
    \\   --scope <scope>   user (every project, the default), local (Claude
    \\                     only, for you) or project (shared config)
    \\   --name <name>     The server's name (default: git-issue)
    \\   --print           Print the client configuration; change nothing
    \\   -h, --help        Show this help
    \\
;
