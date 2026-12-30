//! `git issue mcp install`: register with a client through its own CLI,
//! or print its configuration for a manual setup.

const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Scope = enum { user, local, project };

pub const Client = enum {
    claude,
    codex,
    opencode,

    pub fn supports(c: Client, scope: Scope) bool {
        return switch (c) {
            .claude => true,
            .codex => scope == .user,
            .opencode => scope != .local,
        };
    }

    pub fn projectFile(c: Client) []const u8 {
        return switch (c) {
            .claude => ".mcp.json",
            .codex => ".codex/config.toml",
            .opencode => "opencode.json(c)",
        };
    }
};

pub const Options = struct {
    client: Client = .claude,
    scope: Scope = .user,
    name: []const u8 = "git-issue",
    /// Print the client configuration instead of registering it.
    print: bool = false,
};

/// The command a client runs. In a repository's shared config (project
/// scope), `git issue mcp`, which works on every machine; otherwise this
/// binary by its absolute path, since clients started from a desktop
/// often have a shorter PATH than a terminal.
pub const Command = struct {
    command: []const u8,
    args: []const []const u8,
};

pub fn command(scope: Scope, exe: []const u8) Command {
    return switch (scope) {
        .project => .{ .command = "git", .args = &.{ "issue", "mcp" } },
        .user, .local => .{ .command = exe, .args = &.{"mcp"} },
    };
}

/// The native client command; only supported automatic scopes are accepted,
/// and a name the client's CLI can't take for an option.
pub fn clientArgv(arena: Allocator, options: Options, cmd: Command) ![]const []const u8 {
    if (!options.client.supports(options.scope)) return error.UnsupportedScope;
    if (!validName(options.name)) return error.InvalidName;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ @tagName(options.client), "mcp", "add" });
    switch (options.client) {
        .claude => try argv.appendSlice(arena, &.{ "--scope", @tagName(options.scope) }),
        .codex, .opencode => {},
    }
    try argv.append(arena, options.name);
    if (options.client == .opencode and options.scope == .user)
        try argv.append(arena, "--global");
    try argv.appendSlice(arena, &.{ "--", cmd.command });
    try argv.appendSlice(arena, cmd.args);
    return argv.items;
}

/// Not empty, and not read as an option: the clients' CLIs take the name
/// before `--`.
fn validName(name: []const u8) bool {
    return name.len > 0 and name[0] != '-';
}

/// The selected client's configuration, to merge into its config file.
pub fn writeConfig(out: *Io.Writer, client: Client, name: []const u8, cmd: Command) !void {
    switch (client) {
        .claude => try writeJson(out, name, cmd),
        .codex => {
            try out.writeAll("[mcp_servers.");
            try tomlString(out, name);
            try out.writeAll("]\ncommand = ");
            try tomlString(out, cmd.command);
            try out.writeAll("\nargs = [");
            for (cmd.args, 0..) |arg, i| {
                if (i > 0) try out.writeAll(", ");
                try tomlString(out, arg);
            }
            try out.writeAll("]\n");
        },
        .opencode => {
            var s: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
            try s.beginObject();
            try s.objectField("mcp");
            try s.beginObject();
            try s.objectField("servers");
            try s.beginObject();
            try s.objectField(name);
            try s.beginObject();
            try s.objectField("type");
            try s.write("local");
            try s.objectField("command");
            try s.beginArray();
            try s.write(cmd.command);
            for (cmd.args) |arg| try s.write(arg);
            try s.endArray();
            try s.endObject();
            try s.endObject();
            try s.endObject();
            try s.endObject();
            try out.writeByte('\n');
        },
    }
}

/// TOML basic strings also escape DEL, which JSON allows literally.
fn tomlString(out: *Io.Writer, value: []const u8) Io.Writer.Error!void {
    try out.writeByte('"');
    for (value) |c| switch (c) {
        '"', '\\' => {
            try out.writeByte('\\');
            try out.writeByte(c);
        },
        0...0x1f, 0x7f => try out.print("\\u00{x:0>2}", .{c}),
        else => try out.writeByte(c),
    };
    try out.writeByte('"');
}

/// The `mcpServers` entry that Claude Desktop, Cursor and others read.
pub fn writeJson(out: *Io.Writer, name: []const u8, cmd: Command) Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try s.beginObject();
    try s.objectField("mcpServers");
    try s.beginObject();
    try s.objectField(name);
    try s.write(cmd);
    try s.endObject();
    try s.endObject();
    try out.writeByte('\n');
}

/// This program by a stable path: `git-issue` on PATH if that is this
/// binary (a package manager's link survives upgrades), else the binary
/// itself.
fn exePath(io: Io, arena: Allocator, environ_map: *const std.process.Environ.Map) ![]const u8 {
    const self = try std.process.executablePathAlloc(io, arena);
    const path = environ_map.get("PATH") orelse return self;
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const candidate = try std.fs.path.join(arena, &.{ dir, "git-issue" });
        const real = Io.Dir.realPathFileAbsoluteAlloc(io, candidate, arena) catch continue;
        if (std.mem.eql(u8, real, self)) return candidate;
    }
    return self;
}

/// The top of the work tree, where a client's project config goes.
fn topLevel(io: Io, arena: Allocator, environ_map: *const std.process.Environ.Map) !?[]const u8 {
    const result = try std.process.run(arena, io, .{
        .argv = &.{ "git", "rev-parse", "--show-toplevel" },
        .environ_map = environ_map,
    });
    if (result.term != .exited or result.term.exited != 0) return null;
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

pub fn run(
    io: Io,
    arena: Allocator,
    environ_map: *const std.process.Environ.Map,
    out: *Io.Writer,
    err: *Io.Writer,
    options: Options,
) !u8 {
    const cmd = command(options.scope, try exePath(io, arena, environ_map));
    if (options.print) {
        try writeConfig(out, options.client, options.name, cmd);
        return 0;
    }

    if (!validName(options.name)) {
        try err.print("error: --name must not be empty or start with '-'\n", .{});
        return 1;
    }
    if (!options.client.supports(options.scope)) {
        try err.print(
            "error: --client {s} does not support automatic --scope {s} registration\n",
            .{ @tagName(options.client), @tagName(options.scope) },
        );
        try err.print("       use --scope user, or --print for manual configuration ({s})\n", .{
            options.client.projectFile(),
        });
        return 1;
    }
    var cwd: std.process.Child.Cwd = .inherit;
    if (options.scope == .project) {
        const top = try topLevel(io, arena, environ_map) orelse {
            try err.print("fatal: --scope project needs a work tree: {s} belongs at its top\n", .{
                options.client.projectFile(),
            });
            return 128;
        };
        cwd = .{ .path = top };
    }
    const argv = try clientArgv(arena, options, cmd);
    const result = std.process.run(
        arena,
        io,
        .{ .argv = argv, .cwd = cwd, .environ_map = environ_map },
    ) catch |e| switch (e) {
        error.FileNotFound => {
            try err.print(
                "error: '{s}' is not on PATH. Install the client, or run\n" ++
                    "       'git issue mcp install --client {s} --print' for manual setup.\n",
                .{ @tagName(options.client), @tagName(options.client) },
            );
            return 1;
        },
        else => return e,
    };
    try out.writeAll(result.stdout);
    try err.writeAll(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        try err.print("error: '{s}' failed\n", .{try std.mem.join(arena, " ", argv)});
        return 1;
    }
    return 0;
}

const testing = std.testing;

test "the command by scope" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const user = command(.user, "/opt/bin/git-issue");
    try testing.expectEqualDeep(
        @as(
            []const []const u8,
            &.{
                "claude",
                "mcp",
                "add",
                "--scope",
                "user",
                "git-issue",
                "--",
                "/opt/bin/git-issue",
                "mcp",
            },
        ),
        try clientArgv(arena, .{}, user),
    );
    const project = command(.project, "/opt/bin/git-issue");
    try testing.expectEqualDeep(
        @as(
            []const []const u8,
            &.{
                "claude",
                "mcp",
                "add",
                "--scope",
                "project",
                "issues",
                "--",
                "git",
                "issue",
                "mcp",
            },
        ),
        try clientArgv(arena, .{ .scope = .project, .name = "issues" }, project),
    );

    var json: Io.Writer.Allocating = .init(arena);
    try writeJson(&json.writer, "git-issue", command(.user, "/a \"b\"/git-issue"));
    try testing.expectEqualStrings(
        \\{
        \\  "mcpServers": {
        \\    "git-issue": {
        \\      "command": "/a \"b\"/git-issue",
        \\      "args": [
        \\        "mcp"
        \\      ]
        \\    }
        \\  }
        \\}
        \\
    , json.written());
}

test "native client arguments and unsupported scopes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const user = command(.user, "/opt/my tools/git-issue");
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{
            "codex", "mcp", "add", "issues", "--", "/opt/my tools/git-issue", "mcp",
        }),
        try clientArgv(a, .{ .client = .codex, .name = "issues" }, user),
    );
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{
            "opencode",
            "mcp",
            "add",
            "git-issue",
            "--global",
            "--",
            "/opt/my tools/git-issue",
            "mcp",
        }),
        try clientArgv(a, .{ .client = .opencode }, user),
    );
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{
            "opencode", "mcp", "add", "git-issue", "--", "git", "issue", "mcp",
        }),
        try clientArgv(a, .{ .client = .opencode, .scope = .project }, command(.project, "unused")),
    );
    for ([_]Scope{ .local, .project }) |scope|
        try testing.expectError(error.UnsupportedScope, clientArgv(a, .{
            .client = .codex,
            .scope = scope,
        }, user));
    try testing.expectError(error.UnsupportedScope, clientArgv(a, .{
        .client = .opencode,
        .scope = .local,
    }, user));
    for ([_][]const u8{ "", "-x", "--scope=project" }) |name|
        try testing.expectError(error.InvalidName, clientArgv(a, .{ .name = name }, user));
}

test "client configuration formats and escaping" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var toml: Io.Writer.Allocating = .init(a);
    try writeConfig(&toml.writer, .codex, "quote\".\\name", .{
        .command = "C:\\tools\"\n\x7f/git-issue",
        .args = &.{ "mcp", "--repo", "/a b" },
    });
    try testing.expectEqualStrings(
        "[mcp_servers.\"quote\\\".\\\\name\"]\n" ++
            "command = \"C:\\\\tools\\\"\\u000a\\u007f/git-issue\"\n" ++
            "args = [\"mcp\", \"--repo\", \"/a b\"]\n",
        toml.written(),
    );
    var json: Io.Writer.Allocating = .init(a);
    try writeConfig(&json.writer, .opencode, "quote\"name", command(.project, "unused"));
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json.written(), .{});
    const servers = parsed.value.object.get("mcp").?.object.get("servers").?;
    const server = servers.object.get("quote\"name").?;
    try testing.expectEqualStrings("local", server.object.get("type").?.string);
    const cmd = server.object.get("command").?.array.items;
    try testing.expectEqual(@as(usize, 3), cmd.len);
    try testing.expectEqualStrings("git", cmd[0].string);
    try testing.expectEqualStrings("issue", cmd[1].string);
    try testing.expectEqualStrings("mcp", cmd[2].string);
    try testing.expect(server.object.get("enabled") == null);
}
