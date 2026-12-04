//! git's pkt-lines (gitprotocol-common(5)), as git-lfs's SSH transfer
//! uses them: four hex digits of length, the length included, then the
//! payload. `0000` is a flush, `0001` a delimiter.

const std = @import("std");

/// The largest payload: 65520 bytes in all, less the four of the length.
pub const max_payload = 65516;

pub const Packet = union(enum) {
    flush,
    delim,
    /// Valid until the next read.
    data: []const u8,

    /// A text packet without its one trailing LF.
    pub fn text(p: Packet) ?[]const u8 {
        const d = switch (p) {
            .data => |d| d,
            else => return null,
        };
        return if (std.mem.endsWith(u8, d, "\n")) d[0 .. d.len - 1] else d;
    }
};

pub const ReadError = error{ EndOfStream, BadPacket, ReadFailed };

/// The next packet; EndOfStream when the stream ends between packets.
pub fn read(r: *std.Io.Reader, buf: *[max_payload]u8) ReadError!Packet {
    const head = r.takeArray(4) catch |e| return switch (e) {
        error.EndOfStream => error.EndOfStream,
        error.ReadFailed => error.ReadFailed,
    };
    const len = std.fmt.parseInt(u16, head, 16) catch return error.BadPacket;
    switch (len) {
        0 => return .flush,
        1 => return .delim,
        2, 3 => return error.BadPacket,
        else => {},
    }
    const n = len - 4;
    if (n > max_payload) return error.BadPacket;
    r.readSliceAll(buf[0..n]) catch |e| return switch (e) {
        error.EndOfStream => error.BadPacket,
        error.ReadFailed => error.ReadFailed,
    };
    return .{ .data = buf[0..n] };
}

pub fn writeData(w: *std.Io.Writer, payload: []const u8) std.Io.Writer.Error!void {
    std.debug.assert(payload.len > 0 and payload.len <= max_payload);
    try w.print("{x:0>4}", .{payload.len + 4});
    try w.writeAll(payload);
}

/// A text packet: `fmt` with a trailing LF.
pub fn writeText(
    w: *std.Io.Writer,
    comptime fmt: []const u8,
    args: anytype,
) std.Io.Writer.Error!void {
    var buf: [max_payload]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch unreachable;
    try writeData(w, line);
}

pub fn writeFlush(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("0000");
}

pub fn writeDelim(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("0001");
}

const testing = std.testing;

test "round trip" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try writeText(w, "version {d}", .{1});
    try writeDelim(w);
    try writeData(w, "raw");
    try writeFlush(w);
    try testing.expectEqualStrings("000eversion 1\n00010007raw0000", out.written());

    var r: std.Io.Reader = .fixed(out.written());
    var buf: [max_payload]u8 = undefined;
    try testing.expectEqualStrings("version 1", (try read(&r, &buf)).text().?);
    try testing.expect(try read(&r, &buf) == .delim);
    try testing.expectEqualStrings("raw", (try read(&r, &buf)).data);
    try testing.expect(try read(&r, &buf) == .flush);
    try testing.expectError(error.EndOfStream, read(&r, &buf));
}

test "bad packets" {
    var buf: [max_payload]u8 = undefined;
    for ([_][]const u8{ "zzzz", "0002", "0003", "0009abc", "ffff" ++ "x" }) |bad| {
        var r: std.Io.Reader = .fixed(bad);
        try testing.expectError(error.BadPacket, read(&r, &buf));
    }
    // The largest payload reads.
    var big: [4 + max_payload]u8 = undefined;
    @memcpy(big[0..4], "fff0");
    @memset(big[4..], 'x');
    var r: std.Io.Reader = .fixed(&big);
    try testing.expectEqual(max_payload, (try read(&r, &buf)).data.len);
}
