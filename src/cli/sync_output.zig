//! Output shared by `merge`, `push` and `sync`. The issue lines are
//! upstream's, the quarantine lines are ours.

const std = @import("std");
const issuez = @import("issuez");
const uuid = issuez.format.uuid;
const sync = issuez.sync;

/// `a7f3c21` for an issue, `milestone a7f3c21` for a milestone.
pub fn label(buf: *[32]u8, ns: sync.Namespace, id: []const u8) []const u8 {
    if (ns != .milestones) return uuid.shortId(id);
    return std.fmt.bufPrint(buf, "milestone {s}", .{uuid.shortId(id)}) catch uuid.shortId(id);
}

pub fn printMerge(
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    remote: []const u8,
    report: sync.MergeReport,
    check: bool,
) void {
    if (report.entries.len == 0) {
        out.print("No issues found on remote '{s}'.\n", .{remote}) catch {};
        return;
    }
    for (report.entries) |e| {
        var buf: [32]u8 = undefined;
        const short = label(&buf, e.namespace, e.id);
        switch (e.outcome) {
            .created => if (check)
                out.print("[new] {s}: {s}\n", .{ short, e.title }) catch {}
            else
                out.print("Created {s}: {s}\n", .{ short, e.title }) catch {},
            .fast_forwarded => if (check)
                out.print("[fast-forward] {s}\n", .{short}) catch {}
            else
                out.print("Fast-forwarded {s}\n", .{short}) catch {},
            .merged => |base| if (check)
                out.print(
                    "[diverged] {s} (base: {s})\n",
                    .{ short, base.hex().short() },
                ) catch {}
            else
                out.print(
                    "Merged {s} (diverged at {s})\n",
                    .{ short, base.hex().short() },
                ) catch {},
            .up_to_date, .local_ahead => {},
            .purged => if (!check) out.print("Purged {s}\n", .{short}) catch {},
            .replaced => if (check)
                out.print("[arrived] {s}\n", .{short}) catch {}
            else
                out.print(
                    "Arrived {s}: what you sent is on '{s}' now\n",
                    .{ short, remote },
                ) catch {},
            .waiting => out.print(
                "Waiting {s}: sent, not on '{s}' yet\n",
                .{ short, remote },
            ) catch {},
            .quarantined => |reason| if (!e.kept_local) err.print("{s} {s}: {s}\n", .{
                if (check) "[quarantine]" else "Quarantined",
                short,
                reason.describe(),
            }) catch {},
        }
        for (e.conflicts) |c| err.print(
            "Conflict {s}: {f} was edited concurrently; kept '{s}', not '{s}'\n",
            .{ short, c.target, c.value, c.lost },
        ) catch {};
    }
    if (report.revisions > 0) out.print(
        "Fetched the commits of {d} patch revision(s)\n",
        .{report.revisions},
    ) catch {};
    for (report.patches) |p| printFollowed(out, err, p);
    const up_to_date = report.count(.up_to_date) + report.count(.local_ahead);
    const counts = .{
        report.count(.created),
        report.count(.fast_forwarded),
        report.count(.merged),
        up_to_date,
    };
    if (check) {
        out.print("Check complete: {d} new, {d} fast-forward, " ++
            "{d} diverged, {d} up-to-date", counts) catch {};
    } else {
        out.print("Merge complete: {d} created, {d} fast-forwarded, " ++
            "{d} merged, {d} up-to-date", counts) catch {};
    }
    const quarantined = report.count(.quarantined);
    if (quarantined > 0) out.print(", {d} quarantined", .{quarantined}) catch {};
    out.writeAll("\n") catch {};
    var unacknowledged: usize = 0;
    for (report.entries) |e| if (e.outcome == .quarantined and !e.kept_local) {
        unacknowledged += 1;
    };
    if (unacknowledged > 0 and !check) {
        err.print(
            "warning: {d} remote issue(s) were not merged; local copies are untouched\n" ++
                "         and won't be pushed. See 'git issue status' to resolve them.\n",
            .{unacknowledged},
        ) catch {};
    }
}

/// What a sync did to a patch whose branches moved.
fn printFollowed(out: *std.Io.Writer, err: *std.Io.Writer, p: issuez.patches.Followed) void {
    const short = uuid.shortId(p.id);
    switch (p.what) {
        .revision => |head| out.print(
            "Patch {s} has a new revision {s}: {s}\n",
            .{ short, head.hex().short(), p.title },
        ) catch {},
        .merged => |m| {
            out.print(
                "Patch {s} is merged in {s}: {s}\n",
                .{ short, m.by.hex().short(), p.title },
            ) catch {};
            printClosed(out, err, m.closed);
        },
    }
}

/// The issues a merged patch closed, and those it couldn't.
pub fn printClosed(
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    closed: []const issuez.patches.Closing,
) void {
    for (closed) |c| {
        const short = uuid.shortId(c.id);
        switch (c.result) {
            .closed => out.print("Closed {s}: {s}\n", .{ short, c.title }) catch {},
            .done => {},
            .missing => err.print("warning: issue {s}, which it closes, isn't here\n", .{
                short,
            }) catch {},
            .refused => |e| err.print("warning: {s} stays open: {s}\n", .{
                short, issuez.errors.describe(e) orelse @errorName(e),
            }) catch {},
        }
    }
}

/// `{id, revision}`, or `{id, merged_by, closes: [{id, result, problem}]}`.
pub fn followedJson(s: *std.json.Stringify, p: issuez.patches.Followed) !void {
    try s.beginObject();
    try s.objectField("id");
    try s.write(p.id);
    switch (p.what) {
        .revision => |head| {
            try s.objectField("revision");
            try s.write(head.hex().slice());
        },
        .merged => |m| {
            try s.objectField("merged_by");
            try s.write(m.by.hex().slice());
            try s.objectField("closes");
            try closedJson(s, m.closed);
        },
    }
    try s.endObject();
}

pub fn closedJson(s: *std.json.Stringify, closed: []const issuez.patches.Closing) !void {
    try s.beginArray();
    for (closed) |c| {
        try s.beginObject();
        try s.objectField("id");
        try s.write(c.id);
        try s.objectField("result");
        try s.write(@tagName(c.result));
        try s.objectField("problem");
        try s.write(switch (c.result) {
            .refused => |e| issuez.errors.describe(e) orelse @errorName(e),
            else => null,
        });
        try s.endObject();
    }
    try s.endArray();
}

pub fn printPush(
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    remote: []const u8,
    report: sync.PushReport,
) void {
    for (report.merges) |m| {
        out.print("The remote had new issue changes; merged them first:\n", .{}) catch {};
        printMerge(out, err, remote, m, false);
    }
    if (report.pushed == 0 and report.attachment_refs == 0 and report.revisions == 0) {
        out.writeAll("Everything up-to-date\n") catch {};
    } else if (report.pushed > 0) {
        out.print("Pushed {d} issue(s) to {s}.\n", .{ report.pushed, remote }) catch {};
    } else if (report.revisions > 0) {
        out.print(
            "Pushed the commits of {d} patch revision(s) to {s}.\n",
            .{ report.revisions, remote },
        ) catch {};
    } else {
        out.print(
            "Pushed {d} attachment ref(s) to {s}.\n",
            .{ report.attachment_refs, remote },
        ) catch {};
    }
    if (report.lfs_uploaded > 0) out.print(
        "Uploaded {d} attachment object(s) to {s}'s LFS server.\n",
        .{ report.lfs_uploaded, remote },
    ) catch {};
    if (report.skipped_quarantined > 0) {
        err.print(
            "warning: {d} quarantined issue(s) not pushed " ++
                "(see 'git issue status {s}').\n",
            .{ report.skipped_quarantined, remote },
        ) catch {};
    }
}
