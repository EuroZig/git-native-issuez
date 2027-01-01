//! `--json` output: the library's JSON (`issuez.json`, docs/json.md),
//! with the CLI's exit codes for a failed write.

const std = @import("std");
const issuez = @import("issuez");
const common = @import("common.zig");
const lib = issuez.json;

pub const Stringify = lib.Stringify;
pub const Error = lib.Error;
pub const IssueOptions = lib.IssueOptions;
pub const begin = lib.begin;
pub const end = lib.end;
pub const conflict = lib.conflict;
pub const string = lib.string;
pub const field = lib.field;
pub const optional = lib.optional;
pub const issue = lib.issue;
pub const attachmentList = lib.attachmentList;
pub const attachment = lib.attachment;
pub const milestones = lib.milestones;
pub const milestone = lib.milestone;
pub const milestoneDetail = lib.milestoneDetail;
pub const problem = lib.problem;
pub const oid = lib.oid;
pub const threads = lib.threads;
pub const diff = lib.diff;
pub const rangeDiff = lib.rangeDiff;
pub const obstacles = lib.obstacles;
pub const closes = lib.closes;

/// Why a `--json` command failed: what it said on `err` (`kept` has a
/// copy) from its first `error: ` or `fatal: ` on, without that. Null
/// when it said neither.
pub fn problemOf(err: *std.Io.Writer, kept: ?*std.Io.Writer.Allocating) ?[]const u8 {
    err.flush() catch {};
    const text = (kept orelse return null).written();
    var at: usize = 0;
    while (at < text.len) {
        const line = text[at..];
        for ([_][]const u8{ "error: ", "fatal: " }) |prefix| {
            if (!std.mem.startsWith(u8, line, prefix)) continue;
            const rest = std.mem.trimEnd(u8, line[prefix.len..], " \t\r\n");
            return if (rest.len > 0) rest else null;
        }
        at += (std.mem.findScalar(u8, line, '\n') orelse break) + 1;
    }
    return null;
}

/// `{"exit_code", "problem"}`: what a `--json` command prints that failed
/// before it had anything else to print.
pub fn failure(w: *std.Io.Writer, code: u8, why: ?[]const u8) Error!void {
    var s = begin(w);
    try s.beginObject();
    try s.objectField("exit_code");
    try s.write(code);
    try s.objectField("problem");
    try s.write(why);
    try s.endObject();
    try end(&s);
}

/// The exit code when writing fails: out of memory is reported, like on
/// the text paths, and a closed stdout isn't.
pub fn failed(err: *std.Io.Writer, e: Error) u8 {
    return switch (e) {
        error.OutOfMemory => common.oom(err),
        error.WriteFailed => common.exit_error,
    };
}

test problemOf {
    var kept: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer kept.deinit();
    const w = &kept.writer;
    try std.testing.expect(problemOf(w, &kept) == null);
    try w.writeAll("note: skipped\nerror: no mirror 'x'\n       mirrors: a\n");
    try std.testing.expectEqualStrings("no mirror 'x'\n       mirrors: a", problemOf(w, &kept).?);
    try std.testing.expect(problemOf(w, null) == null);
}
