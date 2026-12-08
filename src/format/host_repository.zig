//! An issuez-host's repository, `issuez:<hostname>/<repo>` (format.md §9):
//! the source of the numbers that server gives, as `Provider-ID:
//! issuez:flow-control.dev/git-native-issuez#12`. Not a forge: it has no
//! web pages, and the forges' `Repository` doesn't take its IDs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fields = @import("fields.zig");

pub const scheme = "issuez";

pub const HostRepository = struct {
    /// The server's hostname, as it named itself: compared ignoring case.
    hostname: []const u8,
    /// The repository's name on the server, without `.git`.
    repo: []const u8,

    pub const ParseError = error{InvalidHostRepository};

    /// `issuez:<hostname>/<repo>`.
    pub fn parse(text: []const u8) ParseError!HostRepository {
        const rest = stripScheme(text) orelse return error.InvalidHostRepository;
        const slash = std.mem.findScalar(u8, rest, '/') orelse return error.InvalidHostRepository;
        const r: HostRepository = .{ .hostname = rest[0..slash], .repo = rest[slash + 1 ..] };
        if (!validHostname(r.hostname) or !validRepo(r.repo)) return error.InvalidHostRepository;
        return r;
    }

    /// The repository a `Provider-ID` of a host names; null for a forge's,
    /// a comment's or a malformed one.
    pub fn fromProviderId(id: []const u8) ?HostRepository {
        const hash = std.mem.findScalar(u8, id, '#') orelse return null;
        const r = parse(id[0..hash]) catch return null;
        _ = fields.parseNumber(id[hash + 1 ..]) orelse return null;
        return r;
    }

    /// `issuez:<hostname>/<repo>`, the hostname in lower case: what comes
    /// before the `#` of its IDs.
    pub fn prefix(r: HostRepository, arena: Allocator) Allocator.Error![]const u8 {
        const out = try std.fmt.allocPrint(arena, scheme ++ ":{s}/{s}", .{ r.hostname, r.repo });
        const host = out[scheme.len + 1 ..][0..r.hostname.len];
        _ = std.ascii.lowerString(host, host);
        return out;
    }

    /// `Provider-ID` of issue `number`: `issuez:flow-control.dev/app#12`.
    pub fn providerId(r: HostRepository, arena: Allocator, number: u64) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}#{d}", .{ try r.prefix(arena), number });
    }

    /// The number a `Provider-ID` gives in this repository; null for
    /// another's.
    pub fn numberOf(r: HostRepository, provider_id: []const u8) ?u64 {
        const hash = std.mem.findScalar(u8, provider_id, '#') orelse return null;
        const other = parse(provider_id[0..hash]) catch return null;
        if (!r.eql(other)) return null;
        return fields.parseNumber(provider_id[hash + 1 ..]);
    }

    pub fn eql(a: HostRepository, b: HostRepository) bool {
        return std.ascii.eqlIgnoreCase(a.hostname, b.hostname) and std.mem.eql(u8, a.repo, b.repo);
    }
};

/// The subject of the commit that gives an issue its number on a host:
/// "Number the issue #12 on flow-control.dev".
pub fn numberSubject(arena: Allocator, r: HostRepository, number: u64) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "Number the issue #{d} on {s}", .{ number, r.hostname });
}

/// Whether `text` starts `issuez:`: an issuez-host's, whether it parses or
/// not.
pub fn isHostId(text: []const u8) bool {
    return stripScheme(text) != null;
}

fn stripScheme(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, scheme ++ ":")) return null;
    return text[scheme.len + 1 ..];
}

/// A DNS name: labels of letters, digits and `-`, joined by `.`.
pub fn validHostname(s: []const u8) bool {
    if (s.len == 0 or s.len > 253) return false;
    var labels = std.mem.splitScalar(u8, s, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-' => {},
            else => return false,
        };
    }
    return true;
}

/// Docker's default hostname, the container ID's first 12 hex digits: no
/// name for a server, and it changes with every new container.
pub fn isDockerDefault(s: []const u8) bool {
    if (s.len != 12) return false;
    for (s) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// As issuez-host names repositories: `a-z`, `0-9`, `.`, `_` and `-`, no
/// leading `.`.
fn validRepo(s: []const u8) bool {
    if (s.len == 0 or s.len > 100 or s[0] == '.') return false;
    for (s) |c| switch (c) {
        'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

const testing = std.testing;

test "HostRepository: parse, IDs and numbers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try HostRepository.parse("issuez:Flow-Control.dev/app");
    try testing.expectEqualStrings("issuez:flow-control.dev/app#12", try r.providerId(a, 12));
    try testing.expectEqual(12, r.numberOf("issuez:flow-control.dev/app#12").?);
    try testing.expectEqual(12, r.numberOf("issuez:FLOW-CONTROL.DEV/app#12").?);
    try testing.expectEqual(null, r.numberOf("issuez:flow-control.dev/other#12"));
    try testing.expectEqual(null, r.numberOf("issuez:flow-control.dev/app#012"));
    try testing.expectEqual(null, r.numberOf("issuez:flow-control.dev/app#comment-3"));
    try testing.expectEqual(null, r.numberOf("github:flow-control.dev/app#12"));
    try testing.expect(HostRepository.fromProviderId("issuez:h.example/app#3").?.eql(
        try HostRepository.parse("issuez:h.example/app"),
    ));
    try testing.expectEqual(null, HostRepository.fromProviderId("github:o/r#3"));
    for ([_][]const u8{
        "issuez:h",     "issuez:/app",   "issuez:h/",       "issuez:h/a/b", "issuez:h_x/app",
        "issuez:h/App", "issuez:-h/app", "issuez:h..x/app", "github:o/r",
    }) |bad| try testing.expectError(error.InvalidHostRepository, HostRepository.parse(bad));
}

test isDockerDefault {
    try testing.expect(isDockerDefault("3f9a1c2b4d5e"));
    try testing.expect(!isDockerDefault("3f9a1c2b4d5"));
    try testing.expect(!isDockerDefault("issues.example.org"));
    try testing.expect(!isDockerDefault("3F9A1C2B4D5E"));
}
