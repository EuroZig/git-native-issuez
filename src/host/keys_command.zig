//! `issuez-host keys-command <type> <key> <fingerprint>`: sshd's
//! AuthorizedKeysCommand, run as `AuthorizedKeysCommand <issuez-host>
//! keys-command %t %k %f`. It accepts every key, so anyone can read, and
//! ties the session to the key: the one line it prints runs
//! `issuez-host shell <fingerprint>` with sshd's `restrict` (no
//! forwarding, no pty unless the shell asks for one later, no
//! ~/.ssh/rc). A banned key gets no line, so sshd refuses it.

const std = @import("std");
const context = @import("context.zig");
const Context = context.Context;
const layout_mod = @import("layout.zig");
const registry_mod = @import("registry.zig");
const registry_store = @import("registry_store.zig");

pub const help =
    \\usage: issuez-host keys-command <type> <key> <fingerprint>
    \\
    \\sshd's AuthorizedKeysCommand (%t %k %f). Prints the authorized_keys
    \\line that runs `issuez-host shell <fingerprint>` for the key, or nothing
    \\for a banned key.
    \\
;

pub fn main(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1 and isHelp(args[0])) {
        ctx.out.writeAll(help) catch {};
        return context.exit_ok;
    }
    if (args.len != 3) return ctx.fail("keys-command takes <type> <key> <fingerprint>", .{});
    const key_type, const key, const fingerprint = args[0..3].*;
    if (!validKeyType(key_type)) return ctx.fail("not a key type: '{s}'", .{key_type});
    if (!validBase64(key)) return ctx.fail("not a base64 key", .{});
    if (!registry_mod.validFingerprint(fingerprint))
        return ctx.fail("not a key fingerprint: '{s}'", .{fingerprint});

    const registry_path = ctx.layout.registry(ctx.arena) catch return ctx.oom();
    var diag: registry_mod.Diagnostic = .{};
    const registry = registry_store.loadFromDisk(
        ctx.io,
        ctx.gpa,
        ctx.arena,
        ctx.environ_map,
        registry_path,
        &diag,
    ) catch |e| switch (e) {
        error.InvalidRegistry => return ctx.fatal(
            "{s}: line {d}: {s}",
            .{ registry_path, diag.line, diag.message },
        ),
        else => return ctx.fatal("can't read {s}: {t}", .{ registry_path, e }),
    };
    if (registry) |r| if (r.registry.idOfKey(fingerprint) == .banned) return context.exit_ok;

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(ctx.io, &exe_buf) catch |e|
        return ctx.fatal("can't find my own path: {t}", .{e});
    const line = authorizedKeysLine(
        ctx.arena,
        exe_buf[0..exe_len],
        ctx.layout.root,
        key_type,
        key,
        fingerprint,
    ) catch |e| switch (e) {
        error.OutOfMemory => return ctx.oom(),
        error.UnsafePath => return ctx.fatal(
            "the program's path and the data directory may only have letters, " ++
                "digits and . _ - / in them",
            .{},
        ),
    };
    ctx.out.writeAll(line) catch return context.exit_error;
    return context.exit_ok;
}

/// `restrict,command="<exe> [--data <dir>] shell <fp>" <type> <key>\n`.
/// Every part is checked, so nothing can close the quotes.
pub fn authorizedKeysLine(
    arena: std.mem.Allocator,
    exe: []const u8,
    data: []const u8,
    key_type: []const u8,
    key: []const u8,
    fingerprint: []const u8,
) error{ OutOfMemory, UnsafePath }![]const u8 {
    if (!safePath(exe) or !safePath(data)) return error.UnsafePath;
    std.debug.assert(validKeyType(key_type) and validBase64(key));
    std.debug.assert(registry_mod.validFingerprint(fingerprint));
    const default = std.mem.eql(u8, data, layout_mod.default_root);
    return std.fmt.allocPrint(arena, "restrict,command=\"{s}{s}{s} shell {s}\" {s} {s}\n", .{
        exe,
        if (default) "" else " --data ",
        if (default) "" else data,
        fingerprint,
        key_type,
        key,
    });
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

/// `ssh-ed25519`, `ecdsa-sha2-nistp256`, `sk-ssh-ed25519@openssh.com`, the
/// `-cert-v01@openssh.com` forms.
fn validKeyType(t: []const u8) bool {
    if (t.len == 0 or t.len > 64) return false;
    for (t) |c| switch (c) {
        'a'...'z', '0'...'9', '-', '.', '@' => {},
        else => return false,
    };
    return true;
}

fn validBase64(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/', '=' => {},
        else => return false,
    };
    return true;
}

fn safePath(p: []const u8) bool {
    if (p.len == 0 or p[0] != '/') return false;
    for (p) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-', '/' => {},
        else => return false,
    };
    return true;
}

const testing = std.testing;

test authorizedKeysLine {
    const arena = testing.allocator;
    const line = try authorizedKeysLine(
        arena,
        "/usr/local/bin/issuez-host",
        "/data",
        "ssh-ed25519",
        "AAAAC3NzaC1lZDI1NTE5AAAAIB",
        "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU",
    );
    defer arena.free(line);
    try testing.expectEqualStrings(
        "restrict,command=\"/usr/local/bin/issuez-host shell " ++
            "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU\" " ++
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB\n",
        line,
    );

    const other = try authorizedKeysLine(arena, "/bin/h", "/srv/x", "ssh-rsa", "AAAA", "SHA256:a");
    defer arena.free(other);
    try testing.expectEqualStrings(
        "restrict,command=\"/bin/h --data /srv/x shell SHA256:a\" ssh-rsa AAAA\n",
        other,
    );

    try testing.expectError(
        error.UnsafePath,
        authorizedKeysLine(arena, "/bin/h", "/srv/my data", "ssh-rsa", "AAAA", "SHA256:a"),
    );
    try testing.expectError(
        error.UnsafePath,
        authorizedKeysLine(arena, "/bin/h\" x", "/data", "ssh-rsa", "AAAA", "SHA256:a"),
    );
}

test "key types and keys" {
    try testing.expect(validKeyType("ssh-ed25519"));
    try testing.expect(validKeyType("sk-ssh-ed25519@openssh.com"));
    try testing.expect(validKeyType("ssh-ed25519-cert-v01@openssh.com"));
    try testing.expect(!validKeyType("ssh ed25519"));
    try testing.expect(!validKeyType("ssh\"x"));
    try testing.expect(validBase64("AAAAC3Nza+/="));
    try testing.expect(!validBase64("AAAA\" x"));
}
