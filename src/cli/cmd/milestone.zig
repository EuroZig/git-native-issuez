//! `git issue milestone <subcommand> ...`

const std = @import("std");
const context = @import("../context.zig");
const common = @import("../common.zig");
const ext_flags = @import("../ext_flags.zig");
const json = @import("../json.zig");
const issuez = @import("issuez");
const uuid = issuez.format.uuid;
const Status = issuez.format.fields.MilestoneStatus;

pub const help =
    \\usage: git issue milestone <subcommand> [options]
    \\
    \\Manage milestones. They live in refs/milestones/ and sync with the
    \\issues. A milestone is named by an ID prefix or its exact name (a
    \\retired one by its ID only). Names are kept apart: create, a rename,
    \\and reopen or complete of a retired one are refused when an open or
    \\completed milestone has the name (byte for byte, case included).
    \\
    \\Subcommands:
    \\   create <name>       Create a milestone (--due, -m, --blocked-by)
    \\   ls                  List open milestones, blockers first (--all: every one)
    \\   show <milestone>    Show a milestone, its progress and its issues
    \\   edit <milestone>    Rename (--name), --due / --no-due, --description, blockers
    \\   complete <milestone>  Mark it completed (its issues closed, blockers done)
    \\   reopen <milestone>  Mark a completed or retired milestone open again
    \\   retire <milestone>  Retire it: no new issues can be added
    \\
    \\Options:
    \\   --name <name>         New name (edit); the issues that link it get it too
    \\   --due <date>          Due date: YYYY-MM-DD, today, +3d, fri, eom (create, edit)
    \\   --no-due              Clear the due date (edit)
    \\   --description <text>  The description (create), or replace it (edit)
    \\   --blocked-by <milestone>  A milestone to reach first (create, edit; repeatable)
    \\   --unblock <milestone>  It no longer blocks this one (edit; repeatable)
    \\   -m, --message <text>  Description (create) or commit message
    \\   -a, --all             Include completed and retired milestones (ls)
    \\   --json                As JSON (ls, show; docs/json.md)
    \\   -h, --help            Show this help
    \\
;

const Sub = enum { create, ls, show, edit, complete, reopen, retire };

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    const arena = ctx.arena;
    if (argv.len == 0) return common.missing(ctx.err, "milestone", "subcommand is required");
    if (common.isHelp(argv[0])) {
        ctx.out.writeAll(help) catch {};
        return common.exit_ok;
    }
    const sub = std.meta.stringToEnum(Sub, argv[0]) orelse {
        ctx.err.print("error: unknown milestone subcommand '{s}'\n", .{argv[0]}) catch {};
        return common.exit_error;
    };

    var words: std.ArrayList([]const u8) = .empty;
    var name: ?[]const u8 = null;
    var due: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    var message: ?[]const u8 = null;
    var all = false;
    var as_json = false;
    var blocked_by: std.ArrayList([]const u8) = .empty;
    var unblock: std.ArrayList([]const u8) = .empty;
    if (common.parseArgs(ctx, argv[1..], .{
        .command = "milestone",
        .help = help,
        .positionals = .{ .words = &words },
        .flags = &.{
            .{ "--name", .{ .text = &name } },
            .{ "--due", .{ .text = &due } },
            .{ "--no-due", .{ .constant = .{ &due, "" } } },
            .{ "--description", .{ .text = &description } },
            .{ "--blocked-by", .{ .list = &blocked_by } },
            .{ "--unblock", .{ .list = &unblock } },
            .{ "-m --message", .{ .text = &message } },
            .{ "-a --all", .{ .on = &all } },
            .{ "--json", .{ .on = &as_json } },
        },
    })) |exit| return exit;
    // `--no-due` is "".
    var due_date: ?issuez.format.fields.Date = null;

    if (as_json and sub != .ls and sub != .show)
        return common.missing(ctx.err, "milestone", "--json goes with ls and show");
    if (all and sub != .ls) return common.missing(ctx.err, "milestone", "--all goes with ls");
    if (name != null and sub != .edit)
        return common.missing(ctx.err, "milestone", "--name goes with edit");
    if (due != null and sub != .create and sub != .edit)
        return common.missing(ctx.err, "milestone", "--due goes with create and edit");
    if (due != null and due.?.len == 0 and sub == .create)
        return common.missing(ctx.err, "milestone", "--no-due goes with edit");
    if (description != null and sub != .create and sub != .edit)
        return common.missing(ctx.err, "milestone", "--description goes with create and edit");
    if (blocked_by.items.len > 0 and sub != .create and sub != .edit)
        return common.missing(ctx.err, "milestone", "--blocked-by goes with create and edit");
    if (unblock.items.len > 0 and sub != .edit)
        return common.missing(ctx.err, "milestone", "--unblock goes with edit");
    if (message != null and (sub == .ls or sub == .show))
        return common.missing(ctx.err, "milestone", "-m doesn't go with ls and show");
    if (sub == .create and description != null and message != null)
        return common.missing(ctx.err, "milestone", "give the description once");
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    // After opening: `eow` counts git config issue.workDays.
    if (due) |d| if (d.len > 0) {
        due_date = ctx.date(d) orelse {
            ctx.err.print(
                "error: --due must be a date as YYYY-MM-DD, or like today, +3d, fri, eom, not " ++
                    "'{s}'\n",
                .{d},
            ) catch {};
            return common.exit_error;
        };
    };
    const cat = issuez.Catalog(B).fromRepo(repo);
    const w = ctx.out;
    const blockers = resolveAll(B, ctx, cat, blocked_by.items) orelse return common.exit_error;
    const unblocked = resolveAll(B, ctx, cat, unblock.items) orelse return common.exit_error;

    switch (sub) {
        .create => {
            const text = std.mem.join(arena, " ", words.items) catch return common.oom(ctx.err);
            if (text.len == 0) return common.missing(ctx.err, "milestone", "a name is required");
            const created = cat.create(arena, .{
                .name = text,
                .due = due_date,
                .description = description orelse message orelse "",
                .blocked_by = blockers,
            }, .{}) catch |e| return common.repoFailed(B, ctx, e);
            w.print("Created milestone {s}: {s}\n", .{ issuez.shortId(created.id), text }) catch {};
        },
        .ls => {
            const list = cat.list(arena) catch |e| return common.repoFailed(B, ctx, e);
            if (as_json) {
                var s = json.begin(w);
                json.milestones(&s, list, .{ .all = all }) catch |e| return json.failed(ctx.err, e);
                json.end(&s) catch |e| return json.failed(ctx.err, e);
                return common.exit_ok;
            }
            for (list) |m| {
                if (!all and m.status != .open) continue;
                w.print("{s} [{t}] {s}", .{ uuid.shortId(m.id), m.status, m.name }) catch {};
                if (m.due) |d| w.print("  (due {f})", .{d}) catch {};
                if (m.blocked) {
                    w.writeAll("  (blocked by") catch {};
                    for (m.blocked_by) |id| {
                        const b = issuez.milestone.findIn(list, id) orelse continue;
                        if (b.status == .open) w.print(" {s}", .{b.name}) catch {};
                    }
                    w.writeAll(")") catch {};
                }
                w.writeAll("\n") catch {};
            }
        },
        .show, .edit, .complete, .reopen, .retire => {
            if (words.items.len == 0) {
                return common.missing(ctx.err, "milestone", "which milestone?");
            }
            const key = std.mem.join(arena, " ", words.items) catch return common.oom(ctx.err);
            const m = ext_flags.findMilestone(B, ctx, cat, key) orelse return common.exit_error;
            const short = uuid.shortId(m.id);
            switch (sub) {
                .show => if (as_json) {
                    const proj = ext_flags.project(B, ctx, repo) orelse return common.exit_error;
                    var s = json.begin(w);
                    json.milestoneDetail(
                        &s,
                        arena,
                        m,
                        proj,
                    ) catch |e| return json.failed(ctx.err, e);
                    json.end(&s) catch |e| return json.failed(ctx.err, e);
                } else {
                    w.print("Milestone {s} [{t}]\n", .{ short, m.status }) catch {};
                    w.writeAll(@as([60]u8, @splat('=')) ++ "\n") catch {};
                    w.print("Name:    {s}\n", .{m.name}) catch {};
                    if (m.due) |d| w.print("Due:     {f}\n", .{d}) catch {};
                    for (m.blocked_by) |id| {
                        const found = cat.find(arena, id) catch |e|
                            return common.repoFailed(B, ctx, e);
                        const b = found orelse {
                            w.print("Blocked by: {s} (not found)\n", .{uuid.shortId(id)}) catch {};
                            continue;
                        };
                        w.print(
                            "Blocked by: {s} [{t}] {s}\n",
                            .{ uuid.shortId(b.id), b.status, b.name },
                        ) catch {};
                    }
                    for (m.conflicts) |c| w.print(
                        "Conflict: {f} was edited concurrently; kept '{s}', not '{s}'\n",
                        .{ c.target, c.value, c.lost },
                    ) catch {};
                    if (m.description.len > 0) w.print("\n{s}\n", .{m.description}) catch {};
                    const proj = ext_flags.project(B, ctx, repo) orelse return common.exit_error;
                    const progress = proj.milestoneProgress(arena, m.id) catch
                        return common.oom(ctx.err);
                    const members = proj.milestoneIssues(arena, m.id) catch
                        return common.oom(ctx.err);
                    w.print(
                        "\nProgress: {d}/{d} done\n",
                        .{ progress.closed, progress.total },
                    ) catch {};
                    if (members.len > 0) w.print("\nIssues ({d}):\n", .{members.len}) catch {};
                    for (members) |i| {
                        const issue = proj.issues[i];
                        w.print(
                            "  {s} [{s}] {s}\n",
                            .{ uuid.shortId(issue.id), issue.state.text(), issue.title },
                        ) catch {};
                    }
                },
                .edit => {
                    const nothing = name == null and due == null and description == null and
                        blockers.len == 0 and unblocked.len == 0;
                    if (nothing) {
                        return common.missing(ctx.err, "milestone", "nothing to edit");
                    }
                    _ = cat.edit(arena, m.id, .{
                        .name = name,
                        .due = if (due_date) |d|
                            .{ .set = d }
                        else if (due != null)
                            .clear
                        else
                            null,
                        .description = description,
                        .add_blocked_by = blockers,
                        .remove_blocked_by = unblocked,
                        .message = message,
                    }, .{}) catch |e| return common.repoFailed(B, ctx, e);
                    w.print("Updated milestone {s}\n", .{short}) catch {};
                },
                .complete, .reopen, .retire => {
                    const to: Status = switch (sub) {
                        .complete => .completed,
                        .retire => .retired,
                        else => .open,
                    };
                    if (m.status == to) {
                        w.print("Milestone {s} is already {t}\n", .{ short, to }) catch {};
                        return common.exit_ok;
                    }
                    _ = cat.edit(arena, m.id, .{ .status = to, .message = message }, .{}) catch |e|
                        return common.repoFailed(B, ctx, e);
                    w.print("Milestone {s} is {t}\n", .{ short, to }) catch {};
                },
                else => unreachable,
            }
        },
    }
    return common.exit_ok;
}

/// Each by ID prefix or name, as full IDs; null after reporting one that
/// names none or several.
fn resolveAll(
    comptime B: type,
    ctx: *context.Context(B),
    cat: issuez.Catalog(B),
    keys: []const []const u8,
) ?[]const []const u8 {
    const out = ctx.arena.alloc([]const u8, keys.len) catch {
        _ = common.oom(ctx.err);
        return null;
    };
    for (keys, out) |key, *id| {
        id.* = (ext_flags.findMilestone(B, ctx, cat, key) orelse return null).id;
    }
    return out;
}
