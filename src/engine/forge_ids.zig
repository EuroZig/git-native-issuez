//! An issue's numbers on its sources: `fc#12`, `gh#40`. Each comes from a
//! `Provider-ID` in its history (format.md §9) that names a source
//! `.gitissuez` lists, an issuez-host (`[host]`) or a forge it is mirrored
//! to (`[mirror]`); the source's alias, else its name,
//! is what it is shown with. An issuez-host's ID that no `[host]` names is
//! shown with its hostname. One function for every front end.
//!
//! An issue can have several `Provider-ID`s of one source: exported again
//! after a transfer, or re-numbered by a mirror. The live one is the one
//! added last (`Issue.provider_ids` lists them in the order the history
//! added them, each once): it is the issue's number there, and the earlier
//! ones name nothing any more.

const std = @import("std");
const Allocator = std.mem.Allocator;
const repo_config = @import("repo_config.zig");
const ic = @import("../import/contract.zig");
const HostRepository = @import("../format/host_repository.zig").HostRepository;

pub const ForgeId = struct {
    /// The source's name in `.gitissuez`; an issuez-host's hostname when
    /// no `[host]` names it.
    mirror: []const u8,
    /// What it is shown with: the source's alias, else its name.
    label: []const u8,
    /// The issue's number there.
    number: u64,
    /// The issue's page there; "" on an issuez-host, which has none.
    url: []const u8,

    /// `gh#40`.
    pub fn format(id: ForgeId, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}#{d}", .{ id.label, id.number });
    }
};

/// The IDs of an issue with `provider_ids` (`Issue.provider_ids`): the
/// hosts' in the order `.gitissuez` lists them, then those of issuez-hosts
/// it doesn't list, then the mirrors' in its order. On each, its live
/// number (`liveNumber`). A source it isn't on gives none, nor does a forge ID
/// of no mirror's repository. `sources` is `RepoConfig.sources`, or only
/// its mirrors.
pub fn of(
    arena: Allocator,
    sources: []const repo_config.Mirror,
    provider_ids: []const []const u8,
) Allocator.Error![]const ForgeId {
    var out: std.ArrayList(ForgeId) = .empty;
    for (sources) |m| if (m.kind == .host) try append(arena, &out, m, provider_ids);
    // Hosts no `[host]` names: by hostname, once each, at their live number.
    for (provider_ids, 0..) |pid, i| {
        const h = HostRepository.fromProviderId(pid) orelse continue;
        const listed = for (sources) |m| {
            if (m.hostRepository()) |r| if (r.eql(h)) break true;
        } else false;
        if (listed) continue;
        const seen = for (provider_ids[0..i]) |earlier| {
            if (h.numberOf(earlier) != null) break true;
        } else false;
        if (seen) continue;
        var live = h.numberOf(pid).?;
        for (provider_ids[i + 1 ..]) |later| live = h.numberOf(later) orelse live;
        try out.append(arena, .{
            .mirror = h.hostname,
            .label = h.hostname,
            .number = live,
            .url = "",
        });
    }
    for (sources) |m| if (m.kind == .forge) try append(arena, &out, m, provider_ids);
    return out.items;
}

fn append(
    arena: Allocator,
    out: *std.ArrayList(ForgeId),
    m: repo_config.Mirror,
    provider_ids: []const []const u8,
) Allocator.Error!void {
    const n = liveNumber(m, provider_ids) orelse return;
    const url = if (m.repository()) |r| try issueUrl(arena, r, n) else |_| "";
    try out.append(arena, .{ .mirror = m.name, .label = m.label(), .number = n, .url = url });
}

/// The issue's number on source `r` (anything with `numberOf(provider_id)
/// ?u64`: an `ic.Repository`, a `HostRepository`, a `.gitissuez` source):
/// of its `Provider-ID`s naming an issue there, the one added last. Null
/// when none does.
pub fn liveNumber(r: anytype, provider_ids: []const []const u8) ?u64 {
    var i = provider_ids.len;
    while (i > 0) {
        i -= 1;
        if (r.numberOf(provider_ids[i])) |n| return n;
    }
    return null;
}

/// Whether `input` is a forge ID (`gh#40`, `#40`, `github:o/r#40`) rather
/// than an issue ID's prefix.
pub fn isForgeId(input: []const u8) bool {
    return std.mem.findScalar(u8, input, '#') != null;
}

/// The issue's live number on source `name` (by name or alias), if it is
/// there.
pub fn numberOn(
    mirrors: []const repo_config.Mirror,
    name: []const u8,
    provider_ids: []const []const u8,
) ?u64 {
    for (mirrors) |m| {
        if (!m.isNamed(name)) continue;
        return liveNumber(m, provider_ids);
    }
    return null;
}

/// The issue's number on the default source (`[mirrors] default`, a
/// mirror or a host, else the only mirror), if it is there: what `#n`
/// names. `mirrors` is `RepoConfig.sources`, or only its mirrors.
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
        "github:acme/app#41",
        "github:Acme/App#40",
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

test "of, numberOn: the ID added last is the live one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cfg = try repo_config.parse(a,
        \\[mirror "github"]
        \\    url = github:acme/app
        \\    alias = gh
    );
    // Exported as #40, transferred away, exported again as #55.
    const pids: []const []const u8 = &.{
        "github:acme/app#40", "forgejo:acme/app#3", "github:acme/app#55",
    };
    const ids = try of(a, cfg.mirrors, pids);
    try testing.expectEqual(@as(usize, 1), ids.len);
    try testing.expectEqual(@as(u64, 55), ids[0].number);
    try testing.expectEqual(@as(?u64, 55), numberOn(cfg.mirrors, "gh", pids));
    try testing.expectEqual(@as(?u64, 55), numberOnDefault(cfg.mirrors, pids));
    const r = try ic.Repository.parse("github:acme/app");
    try testing.expectEqual(@as(?u64, 55), liveNumber(r, pids));
    try testing.expectEqual(@as(?u64, null), liveNumber(r, &.{"github:acme/app#comment-4"}));
    try testing.expect(isForgeId("gh#40") and isForgeId("#4") and !isForgeId("385bb15"));
}

test "of: hosts first, then hosts no [host] names, then mirrors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cfg = try repo_config.parse(a,
        \\[mirror "github"]
        \\    url = github:acme/app
        \\    alias = gh
        \\[host "flow"]
        \\    url = issuez:flow-control.dev/app
        \\    alias = fc
    );
    const ids = try of(a, cfg.sources, &.{
        "github:acme/app#40",
        "issuez:other.example/app#3",
        "issuez:other.example/app#4",
        "issuez:Flow-Control.dev/app#12",
    });
    try testing.expectEqual(@as(usize, 3), ids.len);
    try testing.expectEqualStrings("fc", ids[0].label);
    try testing.expectEqual(@as(u64, 12), ids[0].number);
    try testing.expectEqualStrings("", ids[0].url);
    try testing.expectEqualStrings("other.example", ids[1].label);
    try testing.expectEqual(@as(u64, 4), ids[1].number);
    try testing.expectEqualStrings("gh", ids[2].label);
    try testing.expectEqual(@as(?u64, 12), numberOn(cfg.sources, "fc", &.{
        "issuez:flow-control.dev/app#12",
    }));
    // Mirrors only: the host is one no [host] names.
    const plain = try of(a, cfg.mirrors, &.{"issuez:flow-control.dev/app#12"});
    try testing.expectEqualStrings("flow-control.dev", plain[0].label);
}
