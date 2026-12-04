//! The server side of git-lfs's SSH transfer protocol (git-lfs
//! docs/proposals/ssh_adapter.md): `ssh git@<host> git-lfs-transfer
//! <path> upload|download`, with pkt-lines on stdin and stdout.
//!
//! What the git-lfs client (its `ssh` and `tq` packages) does, which the
//! spec leaves open:
//! - It reads the capabilities first, needs `version=1`, and ignores the
//!   rest; it never checks `locking`. Then `version 1` wants `status 200`.
//! - batch: `transfer=ssh`, `hash-algo=sha256`, maybe `refname=`, then
//!   `<oid> <size>` lines. A reply line is `<oid> <size> <action>`, the
//!   action `upload`, `download` or `noop`. A download the server can't
//!   serve is `noop`: the client skips it quietly. Every oid must get a
//!   line, or the client waits for it forever.
//! - put-object sends the data in packets of 32 KiB and always follows
//!   with verify-object. get-object needs `size=`; the client checks the
//!   SHA-256 itself.
//! - With this protocol in use the client sends lock commands whatever the
//!   capabilities say, so list-lock answers an empty list and lock and
//!   unlock an error.
//! - quit wants a status and a flush.
//! - Each worker of the client runs its own process, so several can
//!   upload the same object at once: a file is renamed into place whole.
//!
//! Objects are stored as git-lfs stores them:
//! `<repo>/lfs/objects/<ab>/<cd>/<sha256>`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pktline = @import("pktline.zig");

pub const Operation = enum { upload, download };

/// 15 MiB, the server's default limit on one object.
pub const default_max_bytes: u64 = 15 * 1024 * 1024;

pub const Store = struct {
    io: std.Io,
    /// The repository's git directory.
    repo: []const u8,
    max_bytes: u64 = default_max_bytes,

    /// `<repo>/lfs/objects/ab/cd/<oid>`.
    pub fn objectPath(s: Store, buf: []u8, oid: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}/lfs/objects/{s}/{s}/{s}", .{
            s.repo, oid[0..2], oid[2..4], oid,
        }) catch unreachable;
    }

    /// The stored object's size; null when it isn't stored.
    pub fn size(s: Store, oid: []const u8) ?u64 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const st = std.Io.Dir.cwd().statFile(s.io, s.objectPath(&buf, oid), .{}) catch return null;
        return st.size;
    }
};

/// 64 lowercase hex digits.
pub fn validOid(oid: []const u8) bool {
    if (oid.len != 64) return false;
    for (oid) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

pub const Error = pktline.ReadError || std.Io.Writer.Error || Allocator.Error;

/// Serves one connection until `quit` or the end of `r`. With `refusal`,
/// uploads are refused: batch and put-object answer 403 with it. Refused
/// inside the protocol, the client shows it; a session refused before the
/// handshake makes git-lfs fall back to HTTP, and the reason is lost.
pub fn serve(
    gpa: Allocator,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    store: Store,
    op: Operation,
    refusal: ?[]const u8,
) Error!void {
    try pktline.writeText(w, "version=1", .{});
    try pktline.writeFlush(w);
    try w.flush();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var c: Conn = .{ .r = r, .w = w, .store = store, .op = op, .refusal = refusal };
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const done = c.command(arena_state.allocator()) catch |e| switch (e) {
            // The client went away between commands.
            error.EndOfStream => return,
            else => return e,
        };
        try w.flush();
        if (done) return;
    }
}

const Conn = struct {
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    store: Store,
    op: Operation,
    refusal: ?[]const u8,
    buf: [pktline.max_payload]u8 = undefined,

    /// A command's first line and arguments, up to its delimiter or flush.
    const Head = struct {
        name: []const u8,
        /// What follows the name on the first line: an oid.
        rest: []const u8,
        args: []const Arg,
        /// A delimiter ended the arguments: lines or data follow.
        delim: bool,

        fn arg(h: Head, key: []const u8) ?[]const u8 {
            for (h.args) |a| if (std.mem.eql(u8, a.key, key)) return a.value;
            return null;
        }
    };
    const Arg = struct { key: []const u8, value: []const u8 };

    /// Handles one command. True after `quit`.
    fn command(c: *Conn, arena: Allocator) Error!bool {
        const head = try c.readHead(arena);
        const name = head.name;
        if (std.mem.eql(u8, name, "quit")) {
            try c.drainIf(head);
            try c.status(200);
            try pktline.writeFlush(c.w);
            return true;
        }
        if (std.mem.eql(u8, name, "version")) {
            try c.drainIf(head);
            if (!std.mem.eql(u8, head.rest, "1")) {
                try c.fail(400, "only version 1", .{});
                return false;
            }
            try c.status(200);
            try pktline.writeFlush(c.w);
        } else if (std.mem.eql(u8, name, "batch")) {
            try c.batch(arena, head);
        } else if (std.mem.eql(u8, name, "put-object")) {
            try c.putObject(head);
        } else if (std.mem.eql(u8, name, "verify-object")) {
            try c.drainIf(head);
            try c.verifyObject(head);
        } else if (std.mem.eql(u8, name, "get-object")) {
            try c.drainIf(head);
            try c.getObject(head);
        } else if (std.mem.eql(u8, name, "list-lock")) {
            try c.drainIf(head);
            // No locks: an empty list.
            try c.status(200);
            try pktline.writeFlush(c.w);
        } else if (std.mem.eql(u8, name, "lock") or std.mem.eql(u8, name, "unlock")) {
            try c.drainIf(head);
            try c.fail(501, "issuez-host doesn't support LFS locking", .{});
        } else {
            try c.drainIf(head);
            try c.fail(400, "unknown command '{s}'", .{name});
        }
        return false;
    }

    fn readHead(c: *Conn, arena: Allocator) Error!Head {
        const first = try pktline.read(c.r, &c.buf);
        const line = first.text() orelse return error.BadPacket;
        const sp = std.mem.indexOfScalar(u8, line, ' ');
        const name = try arena.dupe(u8, if (sp) |i| line[0..i] else line);
        const rest = try arena.dupe(u8, if (sp) |i| line[i + 1 ..] else "");
        var args: std.ArrayList(Arg) = .empty;
        while (true) {
            const p = try pktline.read(c.r, &c.buf);
            switch (p) {
                .flush, .delim => return .{
                    .name = name,
                    .rest = rest,
                    .args = args.items,
                    .delim = p == .delim,
                },
                .data => {
                    const t = p.text().?;
                    const eq = std.mem.indexOfScalar(u8, t, '=') orelse t.len;
                    try args.append(arena, .{
                        .key = try arena.dupe(u8, t[0..eq]),
                        .value = try arena.dupe(u8, if (eq < t.len) t[eq + 1 ..] else ""),
                    });
                },
            }
        }
    }

    /// After a delimiter, reads to the flush.
    fn drainIf(c: *Conn, head: Head) Error!void {
        if (!head.delim) return;
        while (true) switch (try pktline.read(c.r, &c.buf)) {
            .flush => return,
            else => {},
        };
    }

    fn status(c: *Conn, code: u16) Error!void {
        try pktline.writeText(c.w, "status {d}", .{code});
    }

    /// `status <code>`, a delimiter, the message, a flush.
    fn fail(c: *Conn, code: u16, comptime fmt: []const u8, args: anytype) Error!void {
        try c.status(code);
        try pktline.writeDelim(c.w);
        try pktline.writeText(c.w, fmt, args);
        try pktline.writeFlush(c.w);
    }

    fn batch(c: *Conn, arena: Allocator, head: Head) Error!void {
        const Line = struct { oid: []const u8, size: u64 };
        var lines: std.ArrayList(Line) = .empty;
        var bad: ?[]const u8 = null;
        if (head.delim) while (true) {
            const p = try pktline.read(c.r, &c.buf);
            const t = switch (p) {
                .flush => break,
                .delim => continue,
                .data => p.text().?,
            };
            var it = std.mem.tokenizeScalar(u8, t, ' ');
            const oid = it.next() orelse "";
            const n = parseSize(it.next());
            if (!validOid(oid) or n == null) {
                if (bad == null) bad = try arena.dupe(u8, t);
                continue;
            }
            try lines.append(arena, .{ .oid = try arena.dupe(u8, oid), .size = n.? });
        };
        if (head.arg("hash-algo")) |algo| if (!std.mem.eql(u8, algo, "sha256"))
            return c.fail(400, "unsupported hash algorithm '{s}'", .{algo});
        if (bad) |b| return c.fail(400, "not an object: '{s}'", .{b});
        if (c.op == .upload) if (c.refusal) |why| return c.fail(403, "{s}", .{why});
        if (c.op == .upload) for (lines.items) |l| if (l.size > c.store.max_bytes) {
            return c.fail(413, "{s} has {d} bytes: this server takes at most {d}", .{
                l.oid, l.size, c.store.max_bytes,
            });
        };
        try c.status(200);
        try pktline.writeText(c.w, "hash-algo=sha256", .{});
        try pktline.writeDelim(c.w);
        for (lines.items) |l| {
            const stored = c.store.size(l.oid);
            const action = switch (c.op) {
                .upload => if (stored == l.size) "noop" else "upload",
                // What the server lacks, the client skips.
                .download => if (stored != null) "download" else "noop",
            };
            try pktline.writeText(c.w, "{s} {d} {s}", .{ l.oid, stored orelse l.size, action });
        }
        try pktline.writeFlush(c.w);
    }

    fn putObject(c: *Conn, head: Head) Error!void {
        const oid = head.rest;
        const want = parseSize(head.arg("size"));
        // The data always comes, so read it whatever happens to it.
        var sink: Sink = .{};
        defer sink.close(c.store);
        const refuse: ?Refusal = if (c.op != .upload)
            .{ .code = 403, .msg = "this connection is for downloads" }
        else if (c.refusal) |why|
            .{ .code = 403, .msg = why }
        else if (!validOid(oid))
            .{ .code = 400, .msg = "not an object id" }
        else if (want == null)
            .{ .code = 400, .msg = "size= is needed" }
        else if (want.? > c.store.max_bytes)
            .{ .code = 413, .msg = "the object is over the server's limit" }
        else
            null;
        if (refuse == null) sink.open(c.store, oid) catch |e| {
            try c.drainIf(head);
            return c.fail(500, "can't store {s}: {t}", .{ oid, e });
        };
        if (head.delim) while (true) {
            const p = try pktline.read(c.r, &c.buf);
            const d = switch (p) {
                .flush => break,
                .delim => continue,
                .data => |d| d,
            };
            sink.add(c.store, d);
        };
        if (refuse) |f| return c.fail(f.code, "{s}", .{f.msg});
        if (sink.failed) return c.fail(500, "can't store {s}", .{oid});
        if (sink.count > c.store.max_bytes)
            return c.fail(413, "{s} is over the server's limit of {d} bytes", .{
                oid,
                c.store.max_bytes,
            });
        if (sink.count != want.?)
            return c.fail(400, "{s}: size={d}, but {d} bytes came", .{ oid, want.?, sink.count });
        var digest: [32]u8 = undefined;
        sink.hash.final(&digest);
        const got = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &got, oid))
            return c.fail(400, "the data's SHA-256 is {s}, not {s}", .{ &got, oid });
        sink.commit(c.store, oid) catch |e|
            return c.fail(500, "can't store {s}: {t}", .{ oid, e });
        try c.status(200);
        try pktline.writeFlush(c.w);
    }

    fn verifyObject(c: *Conn, head: Head) Error!void {
        const want = parseSize(head.arg("size")) orelse return c.fail(400, "size= is needed", .{});
        if (!validOid(head.rest) or c.store.size(head.rest) != want)
            return c.fail(404, "the server doesn't have {s} with {d} bytes", .{ head.rest, want });
        try c.status(200);
        try pktline.writeFlush(c.w);
    }

    fn getObject(c: *Conn, head: Head) Error!void {
        const oid = head.rest;
        if (c.op != .download) return c.fail(403, "this connection is for uploads", .{});
        if (!validOid(oid)) return c.fail(400, "not an object id", .{});
        const io = c.store.io;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const file = std.Io.Dir.cwd().openFile(io, c.store.objectPath(&path_buf, oid), .{}) catch
            return c.fail(404, "the server doesn't have {s}", .{oid});
        defer file.close(io);
        const st = file.stat(io) catch return c.fail(500, "can't read {s}", .{oid});
        try c.status(200);
        try pktline.writeText(c.w, "size={d}", .{st.size});
        try pktline.writeDelim(c.w);
        var fr = file.reader(io, &.{});
        var chunk: [pktline.max_payload]u8 = undefined;
        while (true) {
            const n = fr.interface.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try pktline.writeData(c.w, chunk[0..n]);
            if (n < chunk.len) break;
        }
        try pktline.writeFlush(c.w);
    }
};

const Refusal = struct { code: u16, msg: []const u8 };

/// Where put-object's data goes: a temporary file, hashed and counted on
/// the way, renamed into place when it checks out.
const Sink = struct {
    file: ?std.Io.File = null,
    tmp_buf: [std.fs.max_path_bytes]u8 = undefined,
    tmp_len: usize = 0,
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    count: u64 = 0,
    failed: bool = false,
    committed: bool = false,

    fn open(s: *Sink, store: Store, oid: []const u8) !void {
        const io = store.io;
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try std.fmt.bufPrint(&dir_buf, "{s}/lfs/tmp", .{store.repo});
        try std.Io.Dir.cwd().createDirPath(io, dir);
        var rand: [8]u8 = undefined;
        io.random(&rand);
        const tmp = try std.fmt.bufPrint(&s.tmp_buf, "{s}/{s}-{x}", .{ dir, oid, rand });
        s.tmp_len = tmp.len;
        s.file = try std.Io.Dir.cwd().createFile(io, tmp, .{ .exclusive = true });
    }

    fn add(s: *Sink, store: Store, data: []const u8) void {
        s.count += data.len;
        if (s.file == null or s.failed or s.count > store.max_bytes) return;
        s.hash.update(data);
        s.file.?.writeStreamingAll(store.io, data) catch {
            s.failed = true;
        };
    }

    fn commit(s: *Sink, store: Store, oid: []const u8) !void {
        const io = store.io;
        const file = s.file.?;
        try file.sync(io);
        file.close(io);
        s.file = null;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = store.objectPath(&path_buf, oid);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        const cwd = std.Io.Dir.cwd();
        try cwd.rename(s.tmp_buf[0..s.tmp_len], cwd, path, io);
        s.committed = true;
    }

    fn close(s: *Sink, store: Store) void {
        if (s.file) |f| f.close(store.io);
        if (!s.committed and s.tmp_len > 0)
            std.Io.Dir.cwd().deleteFile(store.io, s.tmp_buf[0..s.tmp_len]) catch {};
    }
};

fn parseSize(text: ?[]const u8) ?u64 {
    const t = text orelse return null;
    if (t.len == 0) return null;
    for (t) |ch| if (ch < '0' or ch > '9') return null;
    return std.fmt.parseInt(u64, t, 10) catch null;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A client's requests, as pkt-lines.
const Requests = struct {
    out: std.Io.Writer.Allocating,

    fn init(gpa: Allocator) Requests {
        return .{ .out = .init(gpa) };
    }

    fn text(q: *Requests, line: []const u8) !void {
        try pktline.writeText(&q.out.writer, "{s}", .{line});
    }

    fn data(q: *Requests, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, 32768);
            try pktline.writeData(&q.out.writer, rest[0..n]);
            rest = rest[n..];
        }
    }

    fn delim(q: *Requests) !void {
        try pktline.writeDelim(&q.out.writer);
    }

    fn flush(q: *Requests) !void {
        try pktline.writeFlush(&q.out.writer);
    }
};

/// The server's replies to `requests`, one packet a line: text without its
/// LF, `0001` and `0000`; data that isn't text as `<n bytes>`.
fn transcript(
    arena: Allocator,
    store: Store,
    op: Operation,
    requests: []const u8,
    data_out: ?*std.ArrayList(u8),
) ![]const u8 {
    return transcriptRefusing(arena, store, op, requests, data_out, null);
}

fn transcriptRefusing(
    arena: Allocator,
    store: Store,
    op: Operation,
    requests: []const u8,
    data_out: ?*std.ArrayList(u8),
    refusal: ?[]const u8,
) ![]const u8 {
    var r: std.Io.Reader = .fixed(requests);
    var out: std.Io.Writer.Allocating = .init(arena);
    try serve(arena, &r, &out.writer, store, op, refusal);
    var replies: std.Io.Reader = .fixed(out.written());
    var buf: [pktline.max_payload]u8 = undefined;
    var t: std.Io.Writer.Allocating = .init(arena);
    while (pktline.read(&replies, &buf)) |p| switch (p) {
        .flush => try t.writer.writeAll("0000\n"),
        .delim => try t.writer.writeAll("0001\n"),
        .data => |d| if (std.mem.endsWith(u8, d, "\n")) {
            try t.writer.print("{s}\n", .{p.text().?});
        } else {
            if (data_out) |o| try o.appendSlice(arena, d);
            try t.writer.print("<{d} bytes>\n", .{d.len});
        },
    } else |e| try testing.expectEqual(error.EndOfStream, e);
    return t.written();
}

fn oidOf(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const Fx = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    store: Store,

    fn init(fx: *Fx) !void {
        fx.arena_state = .init(testing.allocator);
        fx.tmp = testing.tmpDir(.{});
        fx.store = .{
            .io = testing.io,
            .repo = try std.fmt.allocPrint(
                fx.arena_state.allocator(),
                ".zig-cache/tmp/{s}",
                .{fx.tmp.sub_path},
            ),
            .max_bytes = 100_000,
        };
    }

    fn deinit(fx: *Fx) void {
        fx.tmp.cleanup();
        fx.arena_state.deinit();
    }

    fn arena(fx: *Fx) Allocator {
        return fx.arena_state.allocator();
    }

    /// What the upload of `bytes` gets: batch, put-object, verify-object.
    fn upload(fx: *Fx, bytes: []const u8, claimed: []const u8, size: usize) ![]const u8 {
        var q: Requests = .init(fx.arena());
        try q.text("batch");
        try q.text("transfer=ssh");
        try q.text("hash-algo=sha256");
        try q.delim();
        try q.text(try std.fmt.allocPrint(fx.arena(), "{s} {d}", .{ claimed, size }));
        try q.flush();
        try q.text(try std.fmt.allocPrint(fx.arena(), "put-object {s}", .{claimed}));
        try q.text(try std.fmt.allocPrint(fx.arena(), "size={d}", .{size}));
        try q.delim();
        try q.data(bytes);
        try q.flush();
        try q.text(try std.fmt.allocPrint(fx.arena(), "verify-object {s}", .{claimed}));
        try q.text(try std.fmt.allocPrint(fx.arena(), "size={d}", .{size}));
        try q.flush();
        return transcript(fx.arena(), fx.store, .upload, q.out.written(), null);
    }

    fn tmpFiles(fx: *Fx) !usize {
        var dir = fx.tmp.dir.openDir(testing.io, "lfs/tmp", .{ .iterate = true }) catch return 0;
        defer dir.close(testing.io);
        var n: usize = 0;
        var it = dir.iterate();
        while (try it.next(testing.io)) |_| n += 1;
        return n;
    }
};

test "handshake, version, quit" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var q: Requests = .init(fx.arena());
    try q.text("version 1");
    try q.flush();
    try q.text("version 2");
    try q.flush();
    try q.text("quit");
    try q.flush();
    try q.text("version 1");
    try q.flush();
    try testing.expectEqualStrings(
        \\version=1
        \\0000
        \\status 200
        \\0000
        \\status 400
        \\0001
        \\only version 1
        \\0000
        \\status 200
        \\0000
        \\
    , try transcript(fx.arena(), fx.store, .upload, q.out.written(), null));
}

test "upload: batch, put-object, verify-object, then noop" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const bytes: [40000]u8 = @splat('z');
    const oid = oidOf(&bytes);
    const want = try std.fmt.allocPrint(fx.arena(),
        \\version=1
        \\0000
        \\status 200
        \\hash-algo=sha256
        \\0001
        \\{s} 40000 upload
        \\0000
        \\status 200
        \\0000
        \\status 200
        \\0000
        \\
    , .{&oid});
    try testing.expectEqualStrings(want, try fx.upload(&bytes, &oid, bytes.len));
    try testing.expectEqual(40000, fx.store.size(&oid).?);
    try testing.expectEqual(0, try fx.tmpFiles());

    // Stored already: nothing to send.
    var q: Requests = .init(fx.arena());
    try q.text("batch");
    try q.delim();
    try q.text(try std.fmt.allocPrint(fx.arena(), "{s} 40000", .{&oid}));
    try q.flush();
    const again = try transcript(fx.arena(), fx.store, .upload, q.out.written(), null);
    try testing.expect(std.mem.indexOf(u8, again, " 40000 noop\n") != null);
}

test "upload: a wrong hash or size stores nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const bytes = "real bytes";
    const other = oidOf("other bytes");
    const wrong_hash = try fx.upload(bytes, &other, bytes.len);
    const refused = "status 400\n0001\nthe data's SHA-256 is";
    try testing.expect(std.mem.indexOf(u8, wrong_hash, refused) != null);
    try testing.expectEqual(null, fx.store.size(&other));

    const oid = oidOf(bytes);
    const wrong_size = try fx.upload(bytes, &oid, bytes.len + 1);
    try testing.expect(std.mem.indexOf(u8, wrong_size, "but 10 bytes came") != null);
    try testing.expectEqual(null, fx.store.size(&oid));
    try testing.expectEqual(0, try fx.tmpFiles());
}

test "upload: the size limit" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.store.max_bytes = 10;
    const bytes = "eleven byte";
    const oid = oidOf(bytes);
    const got = try fx.upload(bytes, &oid, bytes.len);
    // Refused in batch, and in put-object should a client go on anyway.
    try testing.expect(std.mem.indexOf(u8, got, "status 413\n0001\n" ++ "") != null);
    try testing.expect(std.mem.indexOf(u8, got, "this server takes at most 10") != null);
    try testing.expect(std.mem.indexOf(u8, got, "over the server's limit") != null);
    try testing.expectEqual(null, fx.store.size(&oid));
}

test "download: batch, get-object in several packets, a missing object" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var bytes: [70000]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i);
    const oid = oidOf(&bytes);
    _ = try fx.upload(&bytes, &oid, bytes.len);
    const missing = oidOf("nobody has this");

    var q: Requests = .init(fx.arena());
    try q.text("batch");
    try q.delim();
    try q.text(try std.fmt.allocPrint(fx.arena(), "{s} 70000", .{&oid}));
    try q.text(try std.fmt.allocPrint(fx.arena(), "{s} 5", .{&missing}));
    try q.flush();
    try q.text(try std.fmt.allocPrint(fx.arena(), "get-object {s}", .{&oid}));
    try q.text("size=70000");
    try q.flush();
    try q.text(try std.fmt.allocPrint(fx.arena(), "get-object {s}", .{&missing}));
    try q.flush();
    var data: std.ArrayList(u8) = .empty;
    const got = try transcript(fx.arena(), fx.store, .download, q.out.written(), &data);
    const want = try std.fmt.allocPrint(fx.arena(),
        \\version=1
        \\0000
        \\status 200
        \\hash-algo=sha256
        \\0001
        \\{s} 70000 download
        \\{s} 5 noop
        \\0000
        \\status 200
        \\size=70000
        \\0001
        \\<65516 bytes>
        \\<4484 bytes>
        \\0000
        \\status 404
        \\0001
        \\the server doesn't have {s}
        \\0000
        \\
    , .{ &oid, &missing, &missing });
    try testing.expectEqualStrings(want, got);
    try testing.expectEqualSlices(u8, &bytes, data.items);
}

test "the wrong direction, locks, unknown commands, bad batches" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const oid = oidOf("x");
    var q: Requests = .init(fx.arena());
    // An upload on a download connection: its data is read and dropped.
    try q.text(try std.fmt.allocPrint(fx.arena(), "put-object {s}", .{&oid}));
    try q.text("size=1");
    try q.delim();
    try q.data("x");
    try q.flush();
    try q.text("list-lock");
    try q.text("limit=100");
    try q.flush();
    try q.text("lock");
    try q.text("path=a.png");
    try q.flush();
    try q.text("frobnicate");
    try q.flush();
    try q.text("batch");
    try q.text("hash-algo=sha1");
    try q.delim();
    try q.text(try std.fmt.allocPrint(fx.arena(), "{s} 1", .{&oid}));
    try q.flush();
    try q.text("batch");
    try q.delim();
    try q.text("NOTANOID 1");
    try q.flush();
    try testing.expectEqualStrings(
        \\version=1
        \\0000
        \\status 403
        \\0001
        \\this connection is for downloads
        \\0000
        \\status 200
        \\0000
        \\status 501
        \\0001
        \\issuez-host doesn't support LFS locking
        \\0000
        \\status 400
        \\0001
        \\unknown command 'frobnicate'
        \\0000
        \\status 400
        \\0001
        \\unsupported hash algorithm 'sha1'
        \\0000
        \\status 400
        \\0001
        \\not an object: 'NOTANOID 1'
        \\0000
        \\
    , try transcript(fx.arena(), fx.store, .download, q.out.written(), null));
    try testing.expectEqual(null, fx.store.size(&oid));
}

test "uploads refused inside the protocol, so the client shows why" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const oid = oidOf("x");
    var q: Requests = .init(fx.arena());
    try q.text("version 1");
    try q.flush();
    try q.text("batch");
    try q.delim();
    try q.text(try std.fmt.allocPrint(fx.arena(), "{s} 1", .{&oid}));
    try q.flush();
    try q.text(try std.fmt.allocPrint(fx.arena(), "put-object {s}", .{&oid}));
    try q.text("size=1");
    try q.delim();
    try q.data("x");
    try q.flush();
    const why = "a key without an ID can't upload attachments here";
    try testing.expectEqualStrings(
        \\version=1
        \\0000
        \\status 200
        \\0000
        \\status 403
        \\0001
        \\a key without an ID can't upload attachments here
        \\0000
        \\status 403
        \\0001
        \\a key without an ID can't upload attachments here
        \\0000
        \\
    , try transcriptRefusing(fx.arena(), fx.store, .upload, q.out.written(), null, why));
    try testing.expectEqual(null, fx.store.size(&oid));
}

test validOid {
    try testing.expect(validOid(&oidOf("a")));
    try testing.expect(!validOid("abc"));
    try testing.expect(!validOid(&(@as([64]u8, @splat('A')))));
}
