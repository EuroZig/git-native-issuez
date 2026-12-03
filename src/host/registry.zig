//! The registry: which SSH keys and which git emails belong to which user.
//! Private to the server; `registry_store.zig` keeps it in `registry.git`.
//!
//! A text file, one entry per line:
//!
//!     next 8
//!     # <id> <type>:<value> [primary]
//!     7 ssh:SHA256:Xq3TbQ...
//!     7 mail:alice@example.org primary
//!     7 mail:*@alice.example
//!     banned mail:*@spam.example
//!
//! An ID is a number from the counter (`next` is the one the next new ID
//! gets; numbers are never used again), `anonymous` or `banned`. Entry
//! types are `ssh:` (a key fingerprint) and `mail:` (an email, or `*@domain`
//! for every email of a domain). Other types are kept and not used.
//!
//! The rules:
//! - every key and every email is in one ID; a numbered ID has a key;
//! - emails compare ignoring ASCII case;
//! - a wildcard wins over the exact emails it matches, which stay in the
//!   file as dormant entries until the wildcard goes; a banned exact email
//!   wins over a wildcard: a ban is meant;
//! - an ID has at most one primary email;
//! - `anonymous` has no entries: it is every key that isn't listed. Keys
//!   under `banned` are refused.
//!
//! The writer puts the entries in ID order and drops comments.

const std = @import("std");
const Allocator = std.mem.Allocator;
const stableSort = @import("issuez").sort.stable;

pub const Id = union(enum) {
    number: u64,
    anonymous,
    banned,

    pub fn parse(text: []const u8) ?Id {
        if (std.mem.eql(u8, text, "anonymous")) return .anonymous;
        if (std.mem.eql(u8, text, "banned")) return .banned;
        if (text.len == 0 or text[0] < '1' or text[0] > '9') return null;
        for (text) |c| if (c < '0' or c > '9') return null;
        return .{ .number = std.fmt.parseInt(u64, text, 10) catch return null };
    }

    pub fn eql(a: Id, b: Id) bool {
        return switch (a) {
            .number => |n| b == .number and b.number == n,
            .anonymous => b == .anonymous,
            .banned => b == .banned,
        };
    }

    /// Numbers first, in order, then `anonymous`, then `banned`.
    pub fn lessThan(a: Id, b: Id) bool {
        return a.rank() < b.rank();
    }

    fn rank(id: Id) u128 {
        return switch (id) {
            .number => |n| n,
            .anonymous => @as(u128, std.math.maxInt(u64)) + 1,
            .banned => @as(u128, std.math.maxInt(u64)) + 2,
        };
    }

    pub fn format(id: Id, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (id) {
            .number => |n| try w.print("{d}", .{n}),
            .anonymous => try w.writeAll("anonymous"),
            .banned => try w.writeAll("banned"),
        }
    }
};

pub const Entry = struct {
    id: Id,
    /// Without the colon: `ssh`, `mail`, or another type, kept as is.
    type: []const u8,
    value: []const u8,
    primary: bool = false,

    pub fn isKey(e: Entry) bool {
        return std.mem.eql(u8, e.type, "ssh");
    }

    pub fn isMail(e: Entry) bool {
        return std.mem.eql(u8, e.type, "mail");
    }

    pub fn isWildcard(e: Entry) bool {
        return e.isMail() and std.mem.startsWith(u8, e.value, "*@");
    }

    pub fn isExactMail(e: Entry) bool {
        return e.isMail() and !e.isWildcard();
    }

    /// The domain of a wildcard.
    pub fn wildcardDomain(e: Entry) []const u8 {
        std.debug.assert(e.isWildcard());
        return e.value[2..];
    }
};

pub const Diagnostic = struct {
    /// 1-based; 0 for the file as a whole.
    line: usize = 0,
    message: []const u8 = "",
};

pub const ParseError = error{InvalidRegistry} || Allocator.Error;

pub const Error = error{
    /// The ID has no entries (a numbered ID), or is the wrong kind of ID.
    UnknownId,
    InvalidKey,
    InvalidEmail,
    InvalidDomain,
    KeyTaken,
    /// Another ID has it, or a wildcard of another ID covers it.
    EmailTaken,
    /// It is under `banned`, or a banned wildcard covers it.
    EmailBanned,
    WildcardTaken,
    NotFound,
} || Allocator.Error;

/// Who an email belongs to.
pub const Owner = struct {
    id: Id,
    /// Through a wildcard rather than its own entry.
    wildcard: bool,
};

/// What removing a key did.
pub const KeyRemoval = struct {
    /// It was the ID's last key: the ID and all its entries are gone.
    id_deleted: bool,
    /// The emails that went back to the pool with it.
    freed: []const []const u8,
};

pub const Registry = struct {
    arena: Allocator,
    next: u64 = 1,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(arena: Allocator) Registry {
        return .{ .arena = arena };
    }

    /// Strings point into `text`, which must outlive the registry.
    pub fn parse(arena: Allocator, text: []const u8, diag: *Diagnostic) ParseError!Registry {
        var r: Registry = .init(arena);
        var next: ?u64 = null;
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            line_no += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const first = words.next().?;
            const second = words.next() orelse return fail(diag, line_no, "expected an entry");
            const third = words.next();
            if (words.next() != null) return fail(diag, line_no, "too many words");

            if (std.mem.eql(u8, first, "next")) {
                if (third != null) return fail(diag, line_no, "too many words");
                if (next != null) return fail(diag, line_no, "a second next line");
                const n = Id.parse(second) orelse Id.anonymous;
                if (n != .number) return fail(diag, line_no, "next needs a number from 1");
                next = n.number;
                continue;
            }
            const id = Id.parse(first) orelse
                return fail(diag, line_no, "not an ID: a number from 1, anonymous or banned");
            const colon = std.mem.findScalar(u8, second, ':') orelse
                return fail(diag, line_no, "an entry is <type>:<value>");
            if (third) |flag| if (!std.mem.eql(u8, flag, "primary"))
                return fail(diag, line_no, "the only flag is primary");
            const entry: Entry = .{
                .id = id,
                .type = second[0..colon],
                .value = second[colon + 1 ..],
                .primary = third != null,
            };
            if (!validType(entry.type)) return fail(diag, line_no, "not a type: a-z, 0-9 and -");
            if (entry.value.len == 0) return fail(diag, line_no, "an entry needs a value");
            if (id == .anonymous) return fail(diag, line_no, "anonymous has no entries");
            if (entry.isKey() and !validFingerprint(entry.value))
                return fail(diag, line_no, "not a key fingerprint: SHA256:<base64>");
            if (entry.isWildcard() and !validDomain(entry.wildcardDomain()))
                return fail(diag, line_no, "not a wildcard: *@<domain>");
            if (entry.isExactMail() and !validEmail(entry.value))
                return fail(diag, line_no, "not an email");
            if (entry.primary and (!entry.isExactMail() or id != .number))
                return fail(diag, line_no, "only an email of a numbered ID can be primary");
            if (r.conflict(entry)) |why| return fail(diag, line_no, why);
            try r.entries.append(arena, entry);
        }
        stableSort(Entry, r.entries.items, {}, entryLessThan);

        var max: u64 = 0;
        for (r.entries.items) |e| if (e.id == .number) {
            max = @max(max, e.id.number);
        };
        r.next = next orelse max + 1;
        if (r.next <= max) return fail(diag, 0, "next must be above every ID");
        for (r.entries.items) |e| if (e.id == .number and r.keyCount(e.id) == 0) {
            const msg = try std.fmt.allocPrint(arena, "ID {f} has no key", .{e.id});
            return fail(diag, 0, msg);
        };
        return r;
    }

    fn fail(diag: *Diagnostic, line: usize, message: []const u8) error{InvalidRegistry} {
        diag.* = .{ .line = line, .message = message };
        return error.InvalidRegistry;
    }

    /// Why `entry` can't join the entries read so far, if it can't.
    fn conflict(r: *const Registry, entry: Entry) ?[]const u8 {
        for (r.entries.items) |e| {
            if (!std.mem.eql(u8, e.type, entry.type)) continue;
            if (entry.isKey() and std.mem.eql(u8, e.value, entry.value))
                return "the key is listed twice";
            if (entry.isMail() and std.ascii.eqlIgnoreCase(e.value, entry.value))
                return "the email is listed twice";
            if (entry.primary and e.primary and e.id.eql(entry.id))
                return "a second primary email for the ID";
        }
        return null;
    }

    /// Entries ordered by ID, each ID's in the order they came.
    pub fn write(r: *const Registry, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("# issuez-host registry: <id> <type>:<value> [primary]\n");
        try w.print("next {d}\n", .{r.next});
        for (r.entries.items) |e| try w.print("{f} {s}:{s}{s}\n", .{
            e.id,
            e.type,
            e.value,
            if (e.primary) " primary" else "",
        });
    }

    pub fn writeAlloc(r: *const Registry, gpa: Allocator) Allocator.Error![]u8 {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        r.write(&aw.writer) catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }

    // ── Lookups ──────────────────────────────────────────────────────────

    /// The ID of a key; `anonymous` when no ID has it.
    pub fn idOfKey(r: *const Registry, fingerprint: []const u8) Id {
        for (r.entries.items) |e|
            if (e.isKey() and std.mem.eql(u8, e.value, fingerprint)) return e.id;
        return .anonymous;
    }

    /// Who an email belongs to: `banned` when it is banned by its own
    /// entry, else a wildcard over its domain, else its own entry. Null:
    /// anyone can claim it.
    pub fn ownerOfEmail(r: *const Registry, email: []const u8) ?Owner {
        const domain = domainOf(email) orelse return null;
        if (r.exactMail(email)) |i| if (r.entries.items[i].id == .banned)
            return .{ .id = .banned, .wildcard = false };
        for (r.entries.items) |e| if (e.isWildcard() and
            std.ascii.eqlIgnoreCase(e.wildcardDomain(), domain))
            return .{ .id = e.id, .wildcard = true };
        if (r.exactMail(email)) |i| return .{ .id = r.entries.items[i].id, .wildcard = false };
        return null;
    }

    /// May `id` author commits with `email`?
    pub fn emailBelongsTo(r: *const Registry, email: []const u8, id: Id) bool {
        const owner = r.ownerOfEmail(email) orelse return false;
        return id == .number and owner.id.eql(id);
    }

    pub fn keysOf(r: *const Registry, arena: Allocator, id: Id) Allocator.Error![]const Entry {
        return r.collect(arena, id, Entry.isKey);
    }

    /// Exact emails and wildcards, dormant ones included.
    pub fn emailsOf(r: *const Registry, arena: Allocator, id: Id) Allocator.Error![]const Entry {
        return r.collect(arena, id, Entry.isMail);
    }

    /// An exact email that a wildcard of another ID covers.
    pub fn isDormant(r: *const Registry, e: Entry) bool {
        if (!e.isExactMail()) return false;
        const owner = r.ownerOfEmail(e.value) orelse return false;
        return owner.wildcard and !owner.id.eql(e.id);
    }

    pub fn primaryEmail(r: *const Registry, id: Id) ?[]const u8 {
        for (r.entries.items) |e| if (e.primary and e.id.eql(id)) return e.value;
        return null;
    }

    fn collect(
        r: *const Registry,
        arena: Allocator,
        id: Id,
        comptime pred: fn (Entry) bool,
    ) Allocator.Error![]const Entry {
        var out: std.ArrayList(Entry) = .empty;
        for (r.entries.items) |e| if (e.id.eql(id) and pred(e)) try out.append(arena, e);
        return out.items;
    }

    fn keyCount(r: *const Registry, id: Id) usize {
        var n: usize = 0;
        for (r.entries.items) |e| {
            if (e.isKey() and e.id.eql(id)) n += 1;
        }
        return n;
    }

    fn exactMail(r: *const Registry, email: []const u8) ?usize {
        for (r.entries.items, 0..) |e, i| if (e.isExactMail() and
            std.ascii.eqlIgnoreCase(e.value, email))
            return i;
        return null;
    }

    fn findEntry(r: *const Registry, id: Id, typ: []const u8, value: []const u8) ?usize {
        for (r.entries.items, 0..) |e, i| {
            if (!e.id.eql(id) or !std.mem.eql(u8, e.type, typ)) continue;
            const same = if (e.isMail())
                std.ascii.eqlIgnoreCase(e.value, value)
            else
                std.mem.eql(u8, e.value, value);
            if (same) return i;
        }
        return null;
    }

    fn exists(r: *const Registry, id: Id) bool {
        return id == .number and r.keyCount(id) > 0;
    }

    // ── Changes ──────────────────────────────────────────────────────────

    /// A new ID for a key that has none, with one email it may claim. The
    /// email becomes its primary.
    pub fn createId(r: *Registry, fingerprint: []const u8, email: []const u8) Error!Id {
        if (!validFingerprint(fingerprint)) return error.InvalidKey;
        if (!validEmail(email)) return error.InvalidEmail;
        if (r.idOfKey(fingerprint) != .anonymous) return error.KeyTaken;
        try r.claimable(email, null);
        const id: Id = .{ .number = r.next };
        // The highest number so far: its entries go last among the numbers.
        try r.append(id, "ssh", fingerprint, false);
        try r.append(id, "mail", email, true);
        r.next += 1;
        return id;
    }

    pub fn addKey(r: *Registry, id: Id, fingerprint: []const u8) Error!void {
        if (!r.exists(id)) return error.UnknownId;
        if (!validFingerprint(fingerprint)) return error.InvalidKey;
        if (r.idOfKey(fingerprint) != .anonymous) return error.KeyTaken;
        try r.append(id, "ssh", fingerprint, false);
    }

    /// Removing the last key deletes the ID: its emails go back to the
    /// pool.
    pub fn removeKey(r: *Registry, id: Id, fingerprint: []const u8) Error!KeyRemoval {
        const i = r.findEntry(id, "ssh", fingerprint) orelse return error.NotFound;
        if (id != .number or r.keyCount(id) > 1) {
            _ = r.entries.orderedRemove(i);
            return .{ .id_deleted = false, .freed = &.{} };
        }
        var freed: std.ArrayList([]const u8) = .empty;
        var j: usize = 0;
        while (j < r.entries.items.len) {
            const e = r.entries.items[j];
            if (!e.id.eql(id)) {
                j += 1;
                continue;
            }
            if (e.isMail()) try freed.append(r.arena, e.value);
            _ = r.entries.orderedRemove(j);
        }
        return .{ .id_deleted = true, .freed = freed.items };
    }

    /// An email nobody has, for an ID that exists. An ID may also list an
    /// email under its own wildcard.
    pub fn addEmail(r: *Registry, id: Id, email: []const u8) Error!void {
        if (!r.exists(id)) return error.UnknownId;
        if (!validEmail(email)) return error.InvalidEmail;
        try r.claimable(email, id);
        try r.append(id, "mail", email, false);
    }

    /// Back to the pool. Dormant entries can go too.
    pub fn removeEmail(r: *Registry, id: Id, email: []const u8) Error!void {
        const i = r.findEntry(id, "mail", email) orelse return error.NotFound;
        if (r.entries.items[i].isWildcard()) return error.NotFound;
        _ = r.entries.orderedRemove(i);
    }

    pub fn setPrimary(r: *Registry, id: Id, email: []const u8) Error!void {
        const i = r.findEntry(id, "mail", email) orelse return error.NotFound;
        if (r.entries.items[i].isWildcard()) return error.InvalidEmail;
        for (r.entries.items) |*e| if (e.id.eql(id)) {
            e.primary = false;
        };
        r.entries.items[i].primary = true;
    }

    /// An admin's move: the exact email to `id` (a numbered ID or
    /// `banned`), from whoever had it. A covering wildcard stays.
    pub fn giveEmail(r: *Registry, id: Id, email: []const u8) Error!void {
        if (id == .anonymous or (id == .number and !r.exists(id))) return error.UnknownId;
        if (!validEmail(email)) return error.InvalidEmail;
        if (r.exactMail(email)) |i| {
            if (r.entries.items[i].id.eql(id)) return;
            _ = r.entries.orderedRemove(i);
        }
        try r.append(id, "mail", email, false);
    }

    /// Bans a person: every entry of the numbered ID `id` (keys, emails,
    /// wildcards, other types) goes to `banned`, and the ID is gone. Returns
    /// what it moved. Unbanning is one entry at a time.
    pub fn banId(r: *Registry, arena: Allocator, id: Id) Error![]const Entry {
        if (!r.exists(id)) return error.UnknownId;
        var moved: std.ArrayList(Entry) = .empty;
        var kept: std.ArrayList(Entry) = .empty;
        for (r.entries.items) |e| {
            if (e.id.eql(id)) try moved.append(arena, e) else try kept.append(r.arena, e);
        }
        r.entries = kept;
        for (moved.items) |e| try r.append(.banned, e.type, e.value, false);
        return moved.items;
    }

    /// Every email of `domain` to `id` (a numbered ID or `banned`). The
    /// exact emails it covers stay, dormant.
    pub fn addWildcard(r: *Registry, id: Id, domain: []const u8) Error!void {
        if (id == .anonymous or (id == .number and !r.exists(id))) return error.UnknownId;
        if (!validDomain(domain)) return error.InvalidDomain;
        for (r.entries.items) |e| if (e.isWildcard() and
            std.ascii.eqlIgnoreCase(e.wildcardDomain(), domain))
            return error.WildcardTaken;
        const value = try std.fmt.allocPrint(r.arena, "*@{s}", .{domain});
        try r.append(id, "mail", value, false);
    }

    /// The dormant exact emails under it are active again.
    pub fn removeWildcard(r: *Registry, domain: []const u8) Error!void {
        for (r.entries.items, 0..) |e, i| if (e.isWildcard() and
            std.ascii.eqlIgnoreCase(e.wildcardDomain(), domain))
        {
            _ = r.entries.orderedRemove(i);
            return;
        };
        return error.NotFound;
    }

    /// May `id` (null: a new ID) claim `email`?
    fn claimable(r: *const Registry, email: []const u8, id: ?Id) Error!void {
        const owner = r.ownerOfEmail(email) orelse return;
        if (owner.id == .banned) return error.EmailBanned;
        const own_wildcard = owner.wildcard and id != null and owner.id.eql(id.?) and
            r.exactMail(email) == null;
        if (!own_wildcard) return error.EmailTaken;
    }

    /// After the ID's last entry, so the entries stay in ID order.
    fn append(r: *Registry, id: Id, typ: []const u8, value: []const u8, primary: bool) !void {
        var at: usize = r.entries.items.len;
        while (at > 0 and id.lessThan(r.entries.items[at - 1].id)) at -= 1;
        try r.entries.insert(r.arena, at, .{
            .id = id,
            .type = typ,
            .value = try r.arena.dupe(u8, value),
            .primary = primary,
        });
    }
};

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return a.id.lessThan(b.id);
}

// ── Syntax ───────────────────────────────────────────────────────────────

fn validType(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

/// OpenSSH's `SHA256:` and the unpadded base64 of the hash.
pub fn validFingerprint(fp: []const u8) bool {
    const prefix = "SHA256:";
    if (!std.mem.startsWith(u8, fp, prefix) or fp.len == prefix.len) return false;
    for (fp[prefix.len..]) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/' => {},
        else => return false,
    };
    return true;
}

/// OpenSSH's fingerprint of a public key, `SHA256:` and the unpadded
/// base64 of the SHA-256 of the key's bytes. Null when `key` (the base64
/// of an authorized_keys line) isn't base64.
pub fn fingerprintOf(key: []const u8, buf: *[50]u8) ?[]const u8 {
    const b64 = std.base64.standard;
    var raw: [16 * 1024]u8 = undefined;
    const n = b64.Decoder.calcSizeForSlice(key) catch return null;
    if (n > raw.len or n == 0) return null;
    b64.Decoder.decode(raw[0..n], key) catch return null;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw[0..n], &digest, .{});
    const prefix = "SHA256:";
    @memcpy(buf[0..prefix.len], prefix);
    const out = std.base64.standard_no_pad.Encoder.encode(buf[prefix.len..], &digest);
    return buf[0 .. prefix.len + out.len];
}

/// `<local>@<domain>`, split at the last `@`, with no spaces or control
/// characters. Not RFC 5321 in full: what git accepts in an identity.
pub fn validEmail(email: []const u8) bool {
    const at = std.mem.findScalarLast(u8, email, '@') orelse return false;
    if (at == 0 or email[0] == '*') return false;
    for (email) |c| if (c <= ' ' or c == 0x7f or c == '<' or c == '>') return false;
    return validDomain(email[at + 1 ..]);
}

/// Labels of letters, digits and `-`, split by dots. Bytes above ASCII
/// pass, for internationalized domains.
pub fn validDomain(domain: []const u8) bool {
    if (domain.len == 0 or domain.len > 253) return false;
    var labels = std.mem.splitScalar(u8, domain, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        for (label) |c| switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', 0x80...0xff => {},
            else => return false,
        };
    }
    return true;
}

fn domainOf(email: []const u8) ?[]const u8 {
    const at = std.mem.findScalarLast(u8, email, '@') orelse return null;
    return email[at + 1 ..];
}

// ── Tests ────────────────────────────────────────────────────────────────

const t = std.testing;

const key_a = "SHA256:aaaa";
const key_b = "SHA256:bbbb";
const key_c = "SHA256:cccc";

fn parseOk(arena: Allocator, text: []const u8) !Registry {
    var diag: Diagnostic = .{};
    return Registry.parse(arena, text, &diag) catch |e| {
        std.debug.print("line {d}: {s}\n", .{ diag.line, diag.message });
        return e;
    };
}

fn expectInvalid(text: []const u8, line: usize, message: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    try t.expectError(error.InvalidRegistry, Registry.parse(arena_state.allocator(), text, &diag));
    try t.expectEqual(line, diag.line);
    try t.expectEqualStrings(message, diag.message);
}

test "parse and write round trip in canonical order" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\# a comment
        \\banned mail:*@spam.example
        \\7 mail:alice@example.org primary
        \\
        \\next 9
        \\1   ssh:SHA256:Kd82
        \\7 ssh:SHA256:Xq3T
        \\1 mail:carol@example.org primary
        \\7 github:alice
        \\
    ;
    const r = try parseOk(arena, text);
    try t.expectEqual(9, r.next);
    try t.expectEqualStrings(
        \\# issuez-host registry: <id> <type>:<value> [primary]
        \\next 9
        \\1 ssh:SHA256:Kd82
        \\1 mail:carol@example.org primary
        \\7 mail:alice@example.org primary
        \\7 ssh:SHA256:Xq3T
        \\7 github:alice
        \\banned mail:*@spam.example
        \\
    , try r.writeAlloc(arena));
    const again = try parseOk(arena, try r.writeAlloc(arena));
    try t.expectEqualStrings(try r.writeAlloc(arena), try again.writeAlloc(arena));
}

test "next defaults to one above the highest ID" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expectEqual(1, (try parseOk(arena, "")).next);
    try t.expectEqual(5, (try parseOk(arena, "4 ssh:SHA256:x\n")).next);
}

test "invalid registries say which line and why" {
    try expectInvalid("next 0\n", 1, "next needs a number from 1");
    try expectInvalid("next 2\nnext 3\n", 2, "a second next line");
    try expectInvalid("next 2\n3 ssh:SHA256:x\n", 0, "next must be above every ID");
    try expectInvalid("0 ssh:SHA256:x\n", 1, "not an ID: a number from 1, anonymous or banned");
    try expectInvalid("07 ssh:SHA256:x\n", 1, "not an ID: a number from 1, anonymous or banned");
    try expectInvalid("1\n", 1, "expected an entry");
    try expectInvalid("1 ssh:SHA256:x primary extra\n", 1, "too many words");
    try expectInvalid("1 sshSHA256\n", 1, "an entry is <type>:<value>");
    try expectInvalid("1 Ssh:x\n", 1, "not a type: a-z, 0-9 and -");
    try expectInvalid("1 ssh:\n", 1, "an entry needs a value");
    try expectInvalid("1 ssh:MD5:ab\n", 1, "not a key fingerprint: SHA256:<base64>");
    try expectInvalid("1 ssh:SHA256:x\n1 mail:nobody\n", 2, "not an email");
    try expectInvalid("1 ssh:SHA256:x\n1 mail:*@\n", 2, "not a wildcard: *@<domain>");
    try expectInvalid("1 ssh:SHA256:x\n1 mail:*@*.x.org\n", 2, "not a wildcard: *@<domain>");
    try expectInvalid("1 ssh:SHA256:x\n1 ssh:SHA256:x\n", 2, "the key is listed twice");
    try expectInvalid(
        "1 ssh:SHA256:x\n2 ssh:SHA256:y\n1 mail:A@x.org\n2 mail:a@X.org\n",
        4,
        "the email is listed twice",
    );
    try expectInvalid(
        "1 ssh:SHA256:x\n1 mail:a@x.org primary\n1 mail:b@x.org primary\n",
        3,
        "a second primary email for the ID",
    );
    try expectInvalid(
        "banned mail:a@x.org primary\n",
        1,
        "only an email of a numbered ID can be primary",
    );
    try expectInvalid("1 ssh:SHA256:x x\n", 1, "the only flag is primary");
    try expectInvalid("anonymous ssh:SHA256:x\n", 1, "anonymous has no entries");
    try expectInvalid("3 mail:a@x.org\n", 0, "ID 3 has no key");
}

test "first push: a new ID with its key and one email" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r = try parseOk(arena, "next 4\nbanned mail:*@spam.example\n");

    try t.expect(r.idOfKey(key_a) == .anonymous);
    const id = try r.createId(key_a, "Alice@Example.org");
    try t.expect(id.eql(.{ .number = 4 }));
    try t.expectEqual(5, r.next);
    try t.expect(r.idOfKey(key_a).eql(id));
    try t.expect(r.emailBelongsTo("alice@example.ORG", id));
    try t.expectEqualStrings("Alice@Example.org", r.primaryEmail(id).?);

    try t.expectError(error.KeyTaken, r.createId(key_a, "other@example.org"));
    try t.expectError(error.EmailTaken, r.createId(key_b, "ALICE@example.org"));
    try t.expectError(error.EmailBanned, r.createId(key_b, "x@SPAM.example"));
    try t.expectError(error.InvalidKey, r.createId("SHA256:", "b@example.org"));
    try t.expectError(error.InvalidEmail, r.createId(key_b, "no-at-sign"));
    // Tags are other addresses.
    _ = try r.createId(key_b, "alice+lists@example.org");
}

test "keys: the last one deletes the ID and frees its emails" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Registry = .init(arena);
    const id = try r.createId(key_a, "a@x.org");
    try r.addEmail(id, "old@x.org");
    try r.addKey(id, key_b);
    try t.expectError(error.KeyTaken, r.addKey(id, key_b));
    try t.expectError(error.UnknownId, r.addKey(.{ .number = 99 }, key_c));

    const first = try r.removeKey(id, key_a);
    try t.expect(!first.id_deleted);
    try t.expect(r.idOfKey(key_b).eql(id));

    const last = try r.removeKey(id, key_b);
    try t.expect(last.id_deleted);
    try t.expectEqual(2, last.freed.len);
    try t.expectEqual(null, r.ownerOfEmail("a@x.org"));
    try t.expectEqual(0, r.entries.items.len);
    // The number isn't used again.
    try t.expect((try r.createId(key_c, "a@x.org")).eql(.{ .number = 2 }));
}

test "emails: claim, remove, primary" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Registry = .init(arena);
    const a = try r.createId(key_a, "a@x.org");
    const b = try r.createId(key_b, "b@x.org");

    try r.addEmail(a, "a2@x.org");
    try t.expectError(error.EmailTaken, r.addEmail(b, "A2@x.org"));
    try t.expectError(error.EmailTaken, r.addEmail(a, "a2@x.org"));
    try t.expectError(error.UnknownId, r.addEmail(.banned, "c@x.org"));

    try r.setPrimary(a, "A2@x.org");
    try t.expectEqualStrings("a2@x.org", r.primaryEmail(a).?);
    try t.expectError(error.NotFound, r.setPrimary(a, "b@x.org"));

    // Freed at once: another ID can claim it.
    try r.removeEmail(a, "a2@x.org");
    try t.expectEqual(null, r.primaryEmail(a));
    try r.addEmail(b, "a2@x.org");
    try t.expect(r.emailBelongsTo("a2@x.org", b));
    try t.expectError(error.NotFound, r.removeEmail(a, "a2@x.org"));
}

test "wildcards win over exact emails, which stay dormant" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Registry = .init(arena);
    const a = try r.createId(key_a, "a@corp.example");
    const b = try r.createId(key_b, "b@other.example");

    try r.addWildcard(b, "Corp.Example");
    try t.expectError(error.WildcardTaken, r.addWildcard(a, "corp.example"));
    try t.expect(!r.emailBelongsTo("a@corp.example", a));
    try t.expect(r.emailBelongsTo("a@corp.example", b));
    try t.expect(r.emailBelongsTo("anyone@CORP.example", b));
    const dormant = (try r.emailsOf(arena, a))[0];
    try t.expect(r.isDormant(dormant));

    // The wildcard's own ID can list an exact email under it; others can't.
    try r.addEmail(b, "b@corp.example");
    try t.expectError(error.EmailTaken, r.addEmail(b, "a@corp.example"));
    try t.expectError(error.EmailTaken, r.addEmail(a, "new@corp.example"));
    try t.expectError(error.InvalidDomain, r.addWildcard(b, "*.corp.example"));

    try r.removeWildcard("corp.example");
    try t.expect(r.emailBelongsTo("a@corp.example", a));
    try t.expect(!r.isDormant(dormant));
    try t.expectError(error.NotFound, r.removeWildcard("corp.example"));
}

test "bans: wildcards and exact emails under banned" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Registry = .init(arena);
    const a = try r.createId(key_a, "a@x.org");
    try r.addEmail(a, "a@spam.example");

    try r.addWildcard(.banned, "spam.example");
    try t.expect(!r.emailBelongsTo("a@spam.example", a));
    try t.expectError(error.EmailBanned, r.addEmail(a, "z@spam.example"));

    // An exact ban moves the email; giving it back moves it again.
    try r.giveEmail(.banned, "a@x.org");
    try t.expect(!r.emailBelongsTo("a@x.org", a));
    try t.expectEqual(Id.banned, r.ownerOfEmail("A@X.org").?.id);
    try t.expectError(error.EmailBanned, r.createId(key_b, "a@x.org"));
    try r.giveEmail(a, "a@x.org");
    try t.expect(r.emailBelongsTo("a@x.org", a));
    try t.expectError(error.UnknownId, r.giveEmail(.anonymous, "a@x.org"));

    // Banned never authors, even an email it holds.
    try t.expect(!r.emailBelongsTo("a@spam.example", .banned));
}

test "banning an ID moves all of it; a banned email wins over a wildcard" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r = try parseOk(arena,
        \\1 ssh:SHA256:aaaa
        \\1 mail:a@corp.example primary
        \\2 ssh:SHA256:bbbb
        \\2 ssh:SHA256:cccc
        \\2 mail:b@x.org primary
        \\2 mail:*@b.example
        \\2 github:bee
        \\
    );
    const two: Id = .{ .number = 2 };
    const moved = try r.banId(arena, two);
    try t.expectEqual(5, moved.len);
    try t.expectEqual(Id.banned, r.idOfKey("SHA256:bbbb"));
    try t.expectEqual(Id.banned, r.ownerOfEmail("b@x.org").?.id);
    try t.expectEqual(Id.banned, r.ownerOfEmail("anyone@b.example").?.id);
    try t.expectEqual(0, (try r.keysOf(arena, two)).len);
    try t.expectError(error.UnknownId, r.banId(arena, two));
    // The file stays valid: no primary under banned.
    const again = try parseOk(arena, try r.writeAlloc(arena));
    try t.expectEqual(r.entries.items.len, again.entries.items.len);

    // ID 1's company wildcard covers a@corp.example; a ban of one address
    // under it holds.
    try r.addWildcard(.{ .number = 1 }, "corp.example");
    try r.giveEmail(.banned, "c@corp.example");
    try t.expectEqual(Id.banned, r.ownerOfEmail("C@corp.example").?.id);
    try t.expect(r.emailBelongsTo("d@corp.example", .{ .number = 1 }));
    try t.expect(!r.isDormant(r.entries.items[r.exactMail("c@corp.example").?]));

    // Unbanning one entry at a time.
    _ = try r.removeKey(.banned, "SHA256:bbbb");
    try t.expectEqual(Id.anonymous, r.idOfKey("SHA256:bbbb"));
    try t.expectEqual(Id.banned, r.idOfKey("SHA256:cccc"));
}

test "unknown entry types are kept and don't count as keys or emails" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try parseOk(arena, "1 ssh:SHA256:x\n1 github:alice\n");
    try t.expectEqual(1, (try r.keysOf(arena, .{ .number = 1 })).len);
    try t.expectEqual(0, (try r.emailsOf(arena, .{ .number = 1 })).len);
    try t.expect(std.mem.indexOf(u8, try r.writeAlloc(arena), "1 github:alice\n") != null);
}

test fingerprintOf {
    var buf: [50]u8 = undefined;
    const key = "AAAAC3NzaC1lZDI1NTE5AAAAIC5S7VLGxBa94NJU+CZCwjgXs/jUKxruM8HuREZ6SI2H";
    // `ssh-keygen -lf` of this key.
    const want = "SHA256:MNbl9IHFNMvUvOn80iFI+nX2hIdzye1sJTvPphRiy8k";
    try t.expectEqualStrings(want, fingerprintOf(key, &buf).?);
    try t.expectEqual(null, fingerprintOf("not base64!", &buf));
}

test "syntax" {
    try t.expect(validEmail("a.b+c@sub.example.org"));
    try t.expect(validEmail("weird@local@example.org"));
    try t.expect(!validEmail("@example.org"));
    try t.expect(!validEmail("a@"));
    try t.expect(!validEmail("a b@example.org"));
    try t.expect(!validEmail("*@example.org"));
    try t.expect(!validEmail("a@ex..org"));
    try t.expect(validFingerprint("SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU"));
    try t.expect(!validFingerprint("SHA256:abc="));
    try t.expect(!validFingerprint("sha256:abc"));
}
