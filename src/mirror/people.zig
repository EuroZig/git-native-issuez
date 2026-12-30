//! `[person]` sections for `.gitissuez` (`git issue mirror people`): the
//! logins the mirrors' forges wrote issues and comments as (their noreply
//! addresses) that no `[person]` names yet, grouped by the name they
//! came with. The output is the same for the same issues, whatever order
//! they load in: people by name, each one's logins in the mirrors' order
//! in `.gitissuez`, the section named after the default mirror's login (else
//! the first mirror's), so pasting it twice gives the same text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issue_model = @import("../model/issue.zig");
const Signature = @import("../backend/object.zig").Signature;
const repo_config = @import("../engine/repo_config.zig");
const gitconfig = @import("../format/gitconfig.zig");
const exporter = @import("Exporter.zig");

pub const Suggestion = struct {
    /// The section's name: `[person "<key>"]`.
    key: []const u8,
    name: []const u8,
    /// In the mirrors' order.
    logins: []const repo_config.Login,
};

/// Who wrote the issues and their comments.
pub fn authors(arena: Allocator, issues: []const issue_model.Issue) Allocator.Error![]Signature {
    var out: std.ArrayList(Signature) = .empty;
    for (issues) |i| {
        try out.append(arena, i.author);
        for (i.comments) |c| try out.append(arena, c.author);
    }
    return out.items;
}

/// The people among `signatures` the mirrors' forges know and
/// `.gitissuez` doesn't.
pub fn suggest(
    arena: Allocator,
    cfg: repo_config.RepoConfig,
    signatures: []const Signature,
) Allocator.Error![]const Suggestion {
    const Seen = struct { logins: []?[]const u8 };
    var by_name: std.StringArrayHashMapUnmanaged(Seen) = .empty;
    for (signatures) |sig| try see(arena, cfg, &by_name, sig);
    const names = try arena.dupe([]const u8, by_name.keys());
    std.mem.sort([]const u8, names, {}, lessThan);
    var out: std.ArrayList(Suggestion) = .empty;
    var keys: std.StringHashMapUnmanaged(void) = .empty;
    for (cfg.people) |p| try keys.put(arena, p.key, {});
    for (names) |name| {
        const seen = by_name.get(name).?;
        var logins: std.ArrayList(repo_config.Login) = .empty;
        var key: ?[]const u8 = null;
        for (cfg.mirrors, seen.logins) |m, maybe| {
            const login = maybe orelse continue;
            try logins.append(arena, .{ .mirror = m.name, .login = login });
            if (m.is_default or key == null) key = login;
        }
        // Another section's name already: the login with a number.
        var unique = key.?;
        var n: u32 = 2;
        while (keys.contains(unique)) : (n += 1) {
            unique = try std.fmt.allocPrint(arena, "{s}-{d}", .{ key.?, n });
        }
        try keys.put(arena, unique, {});
        try out.append(arena, .{ .key = unique, .name = name, .logins = logins.items });
    }
    return out.items;
}

fn see(
    arena: Allocator,
    cfg: repo_config.RepoConfig,
    by_name: anytype,
    sig: Signature,
) Allocator.Error!void {
    for (cfg.mirrors, 0..) |m, n| {
        const r = m.repository() catch continue;
        const login = exporter.noreplyLogin(r, sig.email) orelse continue;
        if (cfg.personOn(m.name, login) != null) continue;
        const gop = try by_name.getOrPut(arena, sig.name);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .logins = try arena.alloc(?[]const u8, cfg.mirrors.len) };
            @memset(gop.value_ptr.logins, null);
        }
        // The smallest login when a name has several on one forge.
        const slot = &gop.value_ptr.logins[n];
        if (slot.* == null or std.mem.lessThan(u8, login, slot.*.?)) slot.* = login;
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The suggestions as `.gitissuez` edits (`repo_config.editFile`): each
/// a `[person]` with its name and logins.
pub fn edits(
    arena: Allocator,
    suggestions: []const Suggestion,
) Allocator.Error![]const repo_config.Edit {
    var out: std.ArrayList(repo_config.Edit) = .empty;
    for (suggestions) |p| {
        try out.append(arena, .{ .set = .{
            .section = "person",
            .subsection = p.key,
            .key = "name",
            .value = p.name,
        } });
        for (p.logins) |l| try out.append(arena, .{ .add = .{
            .section = "person",
            .subsection = p.key,
            .key = l.mirror,
            .value = l.login,
        } });
    }
    return out.items;
}

/// The sections, ready to paste: quoted as `.gitissuez` reads them back
/// (`C# Dev` would be `C` and a comment unquoted).
pub fn write(
    arena: Allocator,
    w: *std.Io.Writer,
    suggestions: []const Suggestion,
) (std.Io.Writer.Error || Allocator.Error)!void {
    for (suggestions) |p| {
        try w.print("\n{s}\n{s}\n\t# email = \n", .{
            try gitconfig.headerText(arena, "person", p.key),
            try gitconfig.keyText(arena, "\t", "name", p.name),
        });
        for (p.logins) |l| {
            try w.print("{s}\n", .{try gitconfig.keyText(arena, "\t", l.mirror, l.login)});
        }
    }
}

const testing = std.testing;

test "suggest: by name, logins in the mirrors' order, keyed by the default's" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cfg = try repo_config.parse(a,
        \\[mirrors]
        \\    default = codeberg
        \\[mirror "github"]
        \\    url = github:acme/app
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
        \\[person "known"]
        \\    github = known
        \\[person "ada-l"]
        \\    name = Someone else
    );
    const sig = struct {
        fn of(name: []const u8, email: []const u8) Signature {
            return .{ .name = name, .email = email, .time = 0, .tz_offset_minutes = 0 };
        }
    }.of;
    var sigs = [_]Signature{
        sig("Zed", "9+zed@users.noreply.github.com"),
        sig("Ada", "1+ada@users.noreply.github.com"),
        sig("Known", "2+known@users.noreply.github.com"),
        sig("Ada", "ada-l@noreply.codeberg.org"),
        sig("Someone", "someone@example.com"),
    };
    const got = try suggest(a, cfg, &sigs);
    var aw: std.Io.Writer.Allocating = .init(a);
    try write(a, &aw.writer, got);
    try testing.expectEqualStrings("\n[person \"ada-l-2\"]\n\tname = Ada\n\t# email = \n" ++
        "\tgithub = ada\n\tcodeberg = ada-l\n" ++
        "\n[person \"zed\"]\n\tname = Zed\n\t# email = \n\tgithub = zed\n", aw.written());
    // Loaded in another order: the same.
    std.mem.reverse(Signature, &sigs);
    var again: std.Io.Writer.Allocating = .init(a);
    try write(a, &again.writer, try suggest(a, cfg, &sigs));
    try testing.expectEqualStrings(aw.written(), again.written());
}

test "write: names git config would read otherwise come back as they are" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const names = [_][]const u8{ "C# Dev", "Robert \"Bob\" Smith", "semi;colon", " pad\\ " };
    var found: [names.len]Suggestion = undefined;
    for (&found, names, 0..) |*f, name, n| f.* = .{
        .key = try std.fmt.allocPrint(a, "k{d}", .{n}),
        .name = name,
        .logins = &.{.{ .mirror = "github", .login = "x" }},
    };
    var aw: std.Io.Writer.Allocating = .init(a);
    try aw.writer.writeAll("[mirror \"github\"]\n\turl = github:acme/app\n");
    try write(a, &aw.writer, &found);
    const cfg = try repo_config.parse(a, aw.written());
    try testing.expectEqual(names.len, cfg.people.len);
    for (cfg.people, names) |p, name| try testing.expectEqualStrings(name, p.name.?);
}
