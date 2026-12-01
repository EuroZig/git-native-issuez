//! An HTTP answer's head, as both transports see it: `gh api --include`
//! and `gt api --include` print it, `std.http` hands it over. One parser,
//! so both give the same `contract.Response`.

const std = @import("std");
const contract = @import("contract.zig");

/// The status, the next link and the rate-limit headers, from a head
/// that may have other lines around it (gt's stderr). Null when there is
/// no status line.
pub fn parse(text: []const u8) ?contract.Response {
    var r: contract.Response = .{ .status = 0, .body = "" };
    var lines = std.mem.splitScalar(u8, text, '\n');
    var seen_status = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "HTTP/")) {
            var parts = std.mem.tokenizeScalar(u8, line, ' ');
            _ = parts.next();
            const code = parts.next() orelse continue;
            r.status = std.fmt.parseInt(u16, code, 10) catch continue;
            seen_status = true;
            continue;
        }
        if (!seen_status) continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " ");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(key, "link")) {
            r.next = nextLink(value);
        } else if (std.ascii.eqlIgnoreCase(key, "x-total-count")) {
            r.total = std.fmt.parseInt(u64, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-reset")) {
            r.rate_limit_reset = std.fmt.parseInt(i64, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-remaining")) {
            r.rate_limit_remaining = std.fmt.parseInt(u64, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(key, "x-oauth-scopes")) {
            r.scopes = value;
        } else if (std.ascii.eqlIgnoreCase(key, "retry-after")) {
            // Seconds; the HTTP-date form is rare on the forges' APIs.
            r.retry_after = std.fmt.parseInt(u64, value, 10) catch null;
        }
    }
    return if (seen_status) r else null;
}

/// The `rel="next"` URL of a `Link` header.
pub fn nextLink(value: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |part| {
        const open = std.mem.findScalar(u8, part, '<') orelse continue;
        const close = std.mem.findScalarPos(u8, part, open, '>') orelse continue;
        const params = part[close + 1 ..];
        if (std.mem.find(u8, params, "rel=\"next\"") != null or
            std.mem.find(u8, params, "rel=next") != null) return part[open + 1 .. close];
    }
    return null;
}

const testing = std.testing;

test parse {
    const r = parse("HTTP/1.1 403 Forbidden\r\nRetry-After: 60\r\n" ++
        "x-ratelimit-remaining: 0\r\nX-OAuth-Scopes: repo, gist\r\n\r\n").?;
    try testing.expectEqualStrings("repo, gist", r.scopes.?);
    try testing.expectEqual(@as(u16, 403), r.status);
    try testing.expectEqual(@as(?u64, 60), r.retry_after);
    try testing.expectEqual(@as(?u64, 0), r.rate_limit_remaining);
    try testing.expect(parse("no status") == null);
}
