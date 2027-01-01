//! `git issue ls [options]`

const std = @import("std");
const context = @import("../context.zig");
const common = @import("../common.zig");
const core = @import("issuez").format.core;
const issuez = @import("issuez");
const query = issuez.query;
const ext_flags = @import("../ext_flags.zig");
const json = @import("../json.zig");
const labels_fmt = issuez.format.labels;
const uuid = issuez.format.uuid;

pub const help =
    \\usage: git issue ls [options]
    \\
    \\List issues. Patches are left out: see git issue patch ls, or --kind.
    \\
    \\Options:
    \\   -s, --state <state>     open, closed, any custom state, or all [default: every
    \\                           issue that isn't done; git config issue.doneStates
    \\                           lists the states besides closed that are done,
    \\                           default wontfix,duplicate]
    \\   -l, --label <label>     Only issues with this label
    \\   --assignee <email>      Only issues assigned to this address
    \\   --priority <level>      Only issues with this priority
    \\   --workflow <state>      Only open issues in this workflow state (git config
    \\                           issue.workflowStates; without one, the first)
    \\   -a, --all               Same as --state all
    \\   -f, --format <format>   short (default), full or oneline
    \\   --sort <field>          created (default), updated, priority, state or rank
    \\                           (your order, as on the board)
    \\   --reverse               Reverse the sort order
    \\   --problems              Only issues with problems (a parent or blocker that
    \\                           is missing or loops back, invalid values, ...), each
    \\                           with the problem, in any state unless --state
    \\   --conflicts             Only issues with fields edited concurrently, each
    \\                           with the conflict
    \\   --deleted               Only deleted issues (see git issue restore)
    \\   --kind <kind>           issue (default), patch, or all
    \\   --json                  JSON array of issues (docs/json.md); ignores -f
    \\   -h, --help              Show this help
    \\
    \\Formats:
    \\   short    <id> [<state>] <title>
    \\   full     short, plus labels, assignee, priority and milestone
    \\   oneline  <id> <state> <title> (no brackets, for scripts)
    \\
;

const Format = enum { short, full, oneline };

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    const arena = ctx.arena;
    // Unset: what isn't done.
    var state_filter: ?core.State = null;
    var state_given = false;
    var label_filter: ?[]const u8 = null;
    var assignee_filter: ?[]const u8 = null;
    var priority_filter: ?core.Priority = null;
    var workflow_filter: ?[]const u8 = null;
    var format: Format = .short;
    var sort: query.SortKey = .created;
    var reverse = false;
    var only_problems = false;
    var only_conflicts = false;
    var only_deleted = false;
    var patches: ?bool = false;
    var as_json = false;

    const flags = [_]common.Flag{
        .{ "-l --label", .{ .text = &label_filter } },
        .{ "--assignee", .{ .text = &assignee_filter } },
        .{ "--workflow", .{ .text = &workflow_filter } },
        .{ "--reverse", .{ .on = &reverse } },
        .{ "--problems", .{ .on = &only_problems } },
        .{ "--conflicts", .{ .on = &only_conflicts } },
        .{ "--deleted", .{ .on = &only_deleted } },
        .{ "--json", .{ .on = &as_json } },
    };
    var parser = common.argParser(ctx, argv, .{
        .command = "ls",
        .help = help,
        .positionals = .none,
        .flags = &flags,
    });
    while (parser.next()) |arg| {
        if (common.isFlag(arg, "-s --state")) {
            state_filter = common.stateFilter(parser.value("-s") orelse return common.exit_error);
            state_given = true;
        } else if (common.isFlag(arg, "--priority")) {
            const v = parser.value("--priority") orelse return common.exit_error;
            priority_filter = common.priorityOf(ctx.err, v) orelse return common.exit_error;
        } else if (common.isFlag(arg, "-a --all")) {
            state_filter = null;
            state_given = true;
        } else if (common.isFlag(arg, "--kind")) {
            const v = parser.value("--kind") orelse return common.exit_error;
            const Kind = enum { issue, patch, all };
            patches = switch (std.meta.stringToEnum(Kind, v) orelse return common.fail(
                ctx.err,
                "error: kind must be issue, patch, or all\n",
            )) {
                .issue => false,
                .patch => true,
                .all => null,
            };
        } else if (common.isFlag(arg, "-f --format")) {
            const v = parser.value("-f") orelse return common.exit_error;
            format = std.meta.stringToEnum(Format, v) orelse
                return common.fail(ctx.err, "error: format must be short, full, or oneline\n");
        } else if (common.isFlag(arg, "--sort")) {
            const v = parser.value("--sort") orelse return common.exit_error;
            sort = std.meta.stringToEnum(query.SortKey, v) orelse return common.fail(
                ctx.err,
                "error: sort must be created, updated, priority, state, or rank\n",
            );
        } else return parser.unknown(arg);
    }
    if (parser.exit) |exit| return exit;

    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const all = repo.loadAll(arena) catch |e| return common.repoFailed(B, ctx, e);

    const filter: query.Filter = .{
        .state = state_filter,
        .done = if (state_given or only_problems) null else false,
        .done_states = repo.doneStates(),
        .label = label_filter,
        .assignee = assignee_filter,
        .priority = priority_filter,
        .workflow = workflow_filter,
        .workflow_states = repo.workflowStates() orelse &issuez.format.fields.default_workflow,
        .deleted = only_deleted,
        .patches = patches,
    };
    const sorted = query.list(arena, all, filter, .{
        .key = sort,
        .reverse = reverse,
        .done_states = repo.doneStates(),
    }) catch return common.exit_error;
    // `--format full` names milestones as they are now called (GH #61).
    const proj = if (only_problems or as_json or format == .full)
        ext_flags.projectIssues(B, ctx, repo, all) orelse return common.exit_error
    else
        null;
    var kept: std.ArrayList(issuez.engine.Issue) = .empty;
    for (sorted) |issue| {
        if (only_conflicts and issue.conflicts.len == 0) continue;
        if (only_problems) {
            const p = proj.?;
            if (p.problemsOf(p.find(issue.id).?).len == 0) continue;
        }
        kept.append(arena, issue) catch return common.oom(ctx.err);
    }
    const listed = kept.items;
    // Sent through the forge, not back yet.
    const waiting = common.waiting(B, ctx, repo);
    if (as_json) {
        var s = json.begin(ctx.out);
        writeJson(&s, arena, listed, proj.?, waiting, ctx.mirrors()) catch |e|
            return json.failed(ctx.err, e);
        json.end(&s) catch |e| return json.failed(ctx.err, e);
        return common.exit_ok;
    }

    for (listed) |issue| {
        const short = uuid.shortId(issue.id);
        const mark = if (patches == null and issue.kind == .patch) " (patch)" else "";
        defer if (format != .oneline) if (waiting) |w| if (w.of(issue.id) != null) {
            ctx.out.print("       waiting for {s}: sent, not mirrored yet\n", .{w.site}) catch {};
        };
        switch (format) {
            .oneline => ctx.out.print(
                "{s} {s} {s}{s}\n",
                .{ short, issue.state.text(), issue.title, mark },
            ) catch {},
            .short => ctx.out.print(
                "{s} [{s}] {s}{s}\n",
                .{ short, issue.state.text(), issue.title, mark },
            ) catch {},
            .full => {
                ctx.out.print(
                    "{s} [{s}] {s}{s}\n",
                    .{ short, issue.state.text(), issue.title, mark },
                ) catch {};
                var detail: std.Io.Writer.Allocating = .init(arena);
                if (issue.labels.len > 0) detail.writer.print(
                    " labels:{s}",
                    .{labels_fmt.join(arena, issue.labels) catch ""},
                ) catch {};
                if (issue.field("Assignee")) |v| detail.writer.print(
                    " assignee:{s}",
                    .{v},
                ) catch {};
                if (issue.field("Priority")) |v| detail.writer.print(
                    " priority:{s}",
                    .{v},
                ) catch {};
                const milestone = if (proj.?.find(issue.id)) |i|
                    proj.?.milestoneName(i)
                else
                    issue.milestone;
                if (milestone) |v| detail.writer.print(
                    " milestone:{s}",
                    .{v},
                ) catch {};
                if (detail.written().len > 0) ctx.out.print(
                    "       {s}\n",
                    .{detail.written()},
                ) catch {};
            },
        }
        if (format == .oneline) continue;
        // Problems only with --problems: `--format full` builds the
        // projection for milestone names alone.
        if (only_problems) if (proj) |p| {
            for (p.problemsOf(p.find(issue.id).?)) |pr| ctx.out.print(
                "       problem: {s}\n",
                .{ext_flags.describeProblem(arena, pr)},
            ) catch {};
        };
        if (only_conflicts) for (issue.conflicts) |c| ctx.out.print(
            "       conflict: {f} kept '{s}', not '{s}'\n",
            .{ c.target, c.value, c.lost },
        ) catch {};
    }
    return common.exit_ok;
}

fn writeJson(
    s: *json.Stringify,
    arena: std.mem.Allocator,
    listed: []const issuez.engine.Issue,
    proj: issuez.projection.Projection,
    waiting: ?common.Waiting,
    mirrors: []const issuez.repo_config.Mirror,
) json.Error!void {
    try s.beginArray();
    for (listed) |issue| try json.issue(s, arena, issue, .{
        .projection = proj,
        .mirrors = mirrors,
        .waiting = if (waiting) |w|
            .{ .site = if (w.of(issue.id) != null) w.site else null }
        else
            null,
    });
    try s.endArray();
}
