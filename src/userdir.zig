//! The user's own folders, outside every repository: where the TUI keeps
//! `git-issue/tui.zon` and `git issue auth login` its tokens,
//! `git-issue/credentials.zon`. One lookup for both, so the two files are
//! always side by side.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// The user's local configuration folder: `$XDG_CONFIG_HOME` or
/// `~/.config`, `~/Library/Application Support` on macOS,
/// `%LOCALAPPDATA%` or `%USERPROFILE%\AppData\Local` on Windows. Null
/// when the environment names none.
///
/// A variable that is empty or not an absolute path counts as unset (the
/// XDG spec's rule, kept everywhere): a relative one would put the files,
/// tokens among them, under whatever folder the program runs in.
pub fn configDir(
    arena: Allocator,
    environ: *const std.process.Environ.Map,
) Allocator.Error!?[]const u8 {
    return configDirFor(builtin.os.tag, arena, environ);
}

fn configDirFor(
    os: std.Target.Os.Tag,
    arena: Allocator,
    environ: *const std.process.Environ.Map,
) Allocator.Error!?[]const u8 {
    switch (os) {
        .windows => {
            // Set in every session; without it (a stripped environment),
            // where Windows puts it by default.
            if (absoluteVar(os, environ, "LOCALAPPDATA")) |l| return l;
            const profile = absoluteVar(os, environ, "USERPROFILE") orelse return null;
            return try std.fs.path.join(arena, &.{ profile, "AppData", "Local" });
        },
        .macos, .ios, .tvos, .watchos, .visionos => {
            const home = absoluteVar(os, environ, "HOME") orelse return null;
            return try std.fs.path.join(arena, &.{ home, "Library", "Application Support" });
        },
        else => {
            if (absoluteVar(os, environ, "XDG_CONFIG_HOME")) |x| return x;
            const home = absoluteVar(os, environ, "HOME") orelse return null;
            return try std.fs.path.join(arena, &.{ home, ".config" });
        },
    }
}

/// The variable `name`, when it is a non-empty absolute path on `os`.
fn absoluteVar(
    os: std.Target.Os.Tag,
    environ: *const std.process.Environ.Map,
    name: []const u8,
) ?[]const u8 {
    const v = environ.get(name) orelse return null;
    if (v.len == 0) return null;
    const absolute = if (os == .windows)
        std.fs.path.isAbsoluteWindows(v)
    else
        std.fs.path.isAbsolutePosix(v);
    return if (absolute) v else null;
}

/// `<config>/git-issue/<name>`; null without a folder.
pub fn configFile(
    arena: Allocator,
    environ: *const std.process.Environ.Map,
    name: []const u8,
) Allocator.Error!?[]const u8 {
    const dir = try configDir(arena, environ) orelse return null;
    return try std.fs.path.join(arena, &.{ dir, "git-issue", name });
}

const testing = std.testing;

test configDirFor {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const join = std.fs.path.join;

    try testing.expect(try configDirFor(.linux, a, &env) == null);
    try testing.expect(try configDirFor(.macos, a, &env) == null);
    try testing.expect(try configDirFor(.windows, a, &env) == null);

    try env.put("HOME", "/h");
    try env.put("XDG_CONFIG_HOME", "");
    try env.put("LOCALAPPDATA", "");
    try testing.expectEqualStrings(
        try join(a, &.{ "/h", ".config" }),
        (try configDirFor(.linux, a, &env)).?,
    );
    try testing.expectEqualStrings(
        try join(a, &.{ "/h", "Library", "Application Support" }),
        (try configDirFor(.macos, a, &env)).?,
    );
    try testing.expect(try configDirFor(.windows, a, &env) == null);

    try env.put("XDG_CONFIG_HOME", "/x");
    try env.put("LOCALAPPDATA", "C:\\L");
    try testing.expectEqualStrings("/x", (try configDirFor(.linux, a, &env)).?);
    try testing.expectEqualStrings("C:\\L", (try configDirFor(.windows, a, &env)).?);
    // macOS keeps to Application Support, XDG or not.
    try testing.expectEqualStrings(
        try join(a, &.{ "/h", "Library", "Application Support" }),
        (try configDirFor(.macos, a, &env)).?,
    );

    // Relative values are unset: no files under the working folder.
    try env.put("XDG_CONFIG_HOME", "rel");
    try testing.expectEqualStrings(
        try join(a, &.{ "/h", ".config" }),
        (try configDirFor(.linux, a, &env)).?,
    );
    try env.put("HOME", "h");
    try testing.expect(try configDirFor(.linux, a, &env) == null);
    try testing.expect(try configDirFor(.macos, a, &env) == null);
    try env.put("LOCALAPPDATA", "AppData\\Local");
    try testing.expect(try configDirFor(.windows, a, &env) == null);

    // Windows without LOCALAPPDATA: under the user's profile.
    try env.put("USERPROFILE", "C:\\Users\\j");
    try testing.expectEqualStrings(
        try join(a, &.{ "C:\\Users\\j", "AppData", "Local" }),
        (try configDirFor(.windows, a, &env)).?,
    );
}
