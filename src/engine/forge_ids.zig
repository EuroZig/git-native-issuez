//! An issue's IDs on the forges it is mirrored to: `gh#40`. Each comes
//! from a `Provider-ID` in its history (format.md §9) that names one of
//! the mirrors `.gitissuez` lists; the mirror's alias, else its name, is
//! what it is shown with. One function for every front end.

const std = @import("std");
const Allocator = std.mem.Allocator;
const repo_config = @import("repo_config.zig");
const ic = @import("../import/contract.zig");

pub const ForgeId = struct {
    /// The mirror's name in `.gitissuez`.
    mirror: []const u8,
    /// What it is shown with: the mirror's alias, else its name.
    label: []const u8,
    /// The issue's number on that forge.
    number: u64,
    /// The issue's page there.
    url: []const u8,

    /// `gh#40`.
    pub fn format(id: ForgeId, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}#{d}", .{ id.label, id.number });
    }
};

/// The forge IDs of an issue with `provider_ids` (`Issue.provider_ids`),
/// in the order `.gitissuez` lists the mirrors: on each, the first of its
/// IDs that names that mirror's repository. A mirror it isn't on gives
/// none, nor does an ID of no mirror's repository.
pub fn of(
    arena: Allocator,
    mirrors: []const repo_config.Mirror,
    provider_ids: []const []const u8,
) Allocator.Error![]const ForgeId {
    var out: std.ArrayList(ForgeId) = .empty;
    for (mirrors) |m| {
        const r = m.repository() catch continue;
        for (provider_ids) |pid| {
            const n = r.numberOf(pid) orelse continue;
            try out.append(arena, .{
                .mirror = m.name,
                .label = m.label(),
                .number = n,
                .url = try issueUrl(arena, r, n),
            });
            break;
        }
    }
    return out.items;
}

/// The issue's number on mirror `name` (by name or alias), if it is there.
pub fn numberOn(
    mirrors: []const repo_config.Mirror,
    name: []const u8,
    provider_ids: []const []const u8,
) ?u64 {
    for (mirrors) |m| {
        if (!m.isNamed(name)) continue;
        const r = m.repository() catch return null;
        for (provider_ids) |pid| if (r.numberOf(pid)) |n| return n;
        return null;
    }
    return null;
}

/// The issue's number on the default mirror (the only one, or
/// `[mirrors] default`), if it is there: what `#n` names.
pub fn numberOnDefault(
    mirrors: []const repo_config.Mirror,
    provider_ids: []const []const u8,
) ?u64 {
    const m = repo_config.RepoConfig.defaultOf(mirrors) orelse return null;
    return numberOn(mirrors, m.name, provider_ids);
}

/// Issue `number`'s page on forge `r`.
pub fn issueUrl(arena: Allocator, r: ic.Repository, number: u64) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "https://{s}/{s}/{s}/issues/{d}", .{
        r.host, r.owner, r.name, number,
    });
}

/// The page a `Provider-ID` names, also one with an instance
/// (`forgejo:git.example.com/o/r#12`); null for a comment's or a malformed
/// one.
pub fn urlOf(arena: Allocator, provider_id: []const u8) Allocator.Error!?[]const u8 {
    const r = ic.Repository.fromProviderId(provider_id) orelse return null;
    const n = r.numberOf(provider_id) orelse return null;
    return try issueUrl(arena, r, n);
}

const testing = std.testing;

test "of: by the mirrors' order, alias or name, IDs of other repositories left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cfg = try repo_config.parse(a,
        \\[mirror "github"]
        \\    url = github:acme/app
        \\    alias = gh
        \\[mirror "west"]
        \\    url = forgejo:git.example.com/acme/app
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
    );
    const ids = try of(a, cfg.mirrors, &.{
        "forgejo:acme/app#7",
        "github:Acme/App#40",
        "github:acme/app#41",
        "github:other/app#1",
        "forgejo:git.example.com/acme/app#3",
    });
    try testing.expectEqual(@as(usize, 3), ids.len);
    try testing.expectEqualStrings("gh", ids[0].label);
    try testing.expectEqual(@as(u64, 40), ids[0].number);
    try testing.expectEqualStrings("https://github.com/acme/app/issues/40", ids[0].url);
    try testing.expectEqualStrings("west", ids[1].label);
    try testing.expectEqualStrings("https://git.example.com/acme/app/issues/3", ids[1].url);
    try testing.expectEqualStrings("codeberg", ids[2].mirror);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("gh#40", try std.fmt.bufPrint(&buf, "{f}", .{ids[0]}));
    try testing.expectEqual(@as(?u64, 7), numberOn(cfg.mirrors, "codeberg", &.{
        "forgejo:acme/app#7",
    }));
    try testing.expectEqual(@as(?u64, 40), numberOn(cfg.mirrors, "GH", &.{"github:acme/app#40"}));
    try testing.expect(numberOn(cfg.mirrors, "west", &.{"github:acme/app#40"}) == null);
    try testing.expectEqualStrings(
        "https://git.example.com/acme/app/issues/3",
        (try urlOf(a, "forgejo:git.example.com/acme/app#3")).?,
    );
    try testing.expect(try urlOf(a, "github:acme/app#comment-3") == null);
}
