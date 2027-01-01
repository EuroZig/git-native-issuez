//! `git issue show <issue-id>`
//!
//! Upstream's layout. Values come from the whole history, so Assignee,
//! Priority and Milestone don't vanish after later updates like they do
//! upstream. On a terminal the description and comments are rendered as
//! Markdown; anywhere else they are the text as it is, like upstream's.

const std = @import("std");
const context = @import("../context.zig");
const common = @import("../common.zig");
const issuez = @import("issuez");
const labels_fmt = issuez.format.labels;
const uuid = issuez.format.uuid;
const attach = @import("attach.zig");
const ext_flags = @import("../ext_flags.zig");
const json = @import("../json.zig");
const patch_output = @import("../patch_output.zig");
const build_options = @import("build_options");
const term = if (build_options.markdown) @import("markdown-term") else struct {};

pub const help =
    \\usage: git issue show <issue-id>
    \\
    \\Show an issue or a patch with its comments and updates. Deleted comments
    \\are left out; edited ones show their current text.
    \\
    \\   <issue-id>    Full UUID or a unique prefix, or a forge ID (gh#40)
    \\   --ids         Show each update's comment ID (for comment --edit, ...)
    \\   --history     Also every earlier version of the description and of
    \\                 edited, deleted or restored comments
    \\   --json        The issue as JSON, comments included (docs/json.md)
    \\   --raw         The description and comments as they are, not rendered
    \\   --color <when>
    \\                 auto (the default): rendered as Markdown on a terminal,
    \\                 styled unless NO_COLOR is set; always: rendered and
    \\                 styled, a pipe too; never: not styled
    \\   -h, --help    Show this help
    \\
;

const rule_heavy = "============================================================";
const rule_light = "------------------------------------------------------------";

const header_fields = [_][]const u8{ "Assignee", "Priority" };

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var issue_prefix: ?[]const u8 = null;
    var ids = false;
    var with_history = false;
    var as_json = false;
    var raw = false;
    var color_mode: ?[]const u8 = null;
    if (common.parseArgs(ctx, argv, .{
        .command = "show",
        .help = help,
        .positionals = .{ .first = &issue_prefix },
        .flags = &.{
            .{ "--ids", .{ .on = &ids } },
            .{ "--history", .{ .on = &with_history } },
            .{ "--json", .{ .on = &as_json } },
            .{ "--raw", .{ .on = &raw } },
            .{ "--color", .{ .text = &color_mode } },
        },
    })) |exit| return exit;
    const color = Color.parse(ctx.err, color_mode) orelse return common.exit_error;
    const prefix = issue_prefix orelse
        return common.missing(ctx.err, "show", "issue ID is required");

    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const ref = common.resolveOne(B, repo, ctx.arena, ctx.err, prefix) orelse
        return common.exit_error;
    return print(B, ctx, repo, ref, .{
        .ids = ids,
        .history = with_history,
        .json = as_json,
        .raw = raw,
        .color = color,
    });
}

pub const Options = struct {
    ids: bool = false,
    history: bool = false,
    json: bool = false,
    raw: bool = false,
    color: Color = .auto,
};

/// For `patch show` too.
pub fn print(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    ref: issuez.engine.IssueRef,
    options: Options,
) u8 {
    const arena = ctx.arena;
    const ids = options.ids;
    const with_history = options.history;
    const issue = repo.load(arena, ref) catch |e| return common.repoFailed(B, ctx, e);
    // What merging it would do.
    const merge = if (issue.patch != null and !issue.deleted and !repo.isDone(issue))
        patch_output.preview(B, ctx, repo, issue.id) catch |e|
            return common.repoFailed(B, ctx, e)
    else
        null;
    // Sent through the forge, not back yet.
    const waiting_all = common.waiting(B, ctx, repo);
    const waiting = if (waiting_all) |w| w.of(issue.id) else null;

    if (options.json) {
        const proj = ext_flags.projectAround(B, ctx, repo, ref) orelse return common.exit_error;
        var s = json.begin(ctx.out);
        json.issue(&s, arena, issue, .{
            .full = true,
            .projection = proj,
            .mirrors = ctx.mirrors(),
            .waiting = if (waiting_all) |w|
                .{ .site = if (waiting != null) w.site else null }
            else
                null,
            .merge = merge,
        }) catch |e|
            return json.failed(ctx.err, e);
        json.end(&s) catch |e| return json.failed(ctx.err, e);
        return common.exit_ok;
    }
    const w = ctx.out;
    const style = styleFor(B, ctx, options.raw, options.color);
    w.print(
        "{s} {s} [{s}]{s}\n{s}\n",
        .{
            if (issue.patch != null) "Patch" else "Issue",
            uuid.shortId(issue.id),
            if (issue.patch != null)
                @tagName(issuez.model.patch.statusOf(&issue, repo.doneStates()))
            else
                issue.state.text(),
            if (issue.deleted) " (deleted)" else "",
            rule_heavy,
        },
    ) catch {};
    w.print("Title:   {s}\n", .{issue.title}) catch {};
    if (waiting) |x| w.print("Waiting: sent to {s}, {s}\n", .{
        waiting_all.?.site,
        if (x.new) "not mirrored yet" else "not all mirrored yet",
    }) catch {};
    const forges = issuez.forge_ids.of(arena, ctx.mirrors(), issue.provider_ids) catch &.{};
    for (forges, 0..) |f, k| w.print("{s}{f}", .{
        if (k == 0) "Forges:  " else ", ",
        f,
    }) catch {};
    if (forges.len > 0) w.writeAll("\n") catch {};
    if (issue.locked) w.print("Locked{s}{s}\n", .{
        if (issue.lock_reason != null) ": " else "",
        issue.lock_reason orelse "",
    }) catch {};
    if (issue.refs.len > 1) {
        const all = std.mem.join(ctx.arena, ", ", issue.refs) catch "";
        w.print("Refs:    {s}\n", .{all}) catch {};
    } else if (issue.ref) |r| w.print("Ref:     {s}\n", .{r}) catch {};
    w.print("Author:  {s} <{s}>\n", .{ issue.author.name, issue.author.email }) catch {};
    w.print(
        "Created: {f}\n",
        .{common.IsoDate{ .time = issue.author.time, .tz = issue.author.tz_offset_minutes }},
    ) catch {};
    if (issue.labels.len > 0) w.print(
        "Labels:  {s}\n",
        .{labels_fmt.join(arena, issue.labels) catch ""},
    ) catch {};
    for (header_fields) |key| {
        if (issue.field(key)) |v| w.print("{s}: {s}\n", .{ key, v }) catch {};
    }
    if (issue.patch) |*p| patch_output.summary(arena, w, .{
        .issue = &issue,
        .patch = p,
        .merge = merge,
    }) catch |e| return json.failed(ctx.err, e);
    // Problems come from other issues too, and the milestone from a parent.
    const proj = ext_flags.projectAround(B, ctx, repo, ref);
    const at = if (proj) |*p| p.find(issue.id) else null;
    if (at) |i| {
        if (proj.?.milestoneName(i)) |name| w.print("Milestone: {s}{s}\n", .{
            name,
            if (proj.?.milestoneInherited(i)) " (inherited)" else "",
        }) catch {};
    } else if (issue.milestone) |name| w.print("Milestone: {s}\n", .{name}) catch {};
    if (issue.assignees.len > 1) {
        w.writeAll("Assignees:") catch {};
        for (
            issue.assignees,
            0..,
        ) |a, k| w.print("{s} {s}", .{ if (k == 0) "" else ",", a.email }) catch {};
        w.writeAll("\n") catch {};
    }
    for (issue.fields) |f| {
        if (isHeaderField(f.key) or isExtensionField(f.key)) continue;
        if (issue.patch != null and patch_output.shows(f.key)) continue;
        w.print("{s}: {s}\n", .{ f.key, f.value }) catch {};
    }
    printExtensions(B, repo, arena, w, issue);
    if (issue.patch) |*p| for (p.closes, 0..) |id, i| w.print("{s}{s}\n", .{
        if (i == 0) "Closes:  " else "         ",
        reference(B, repo, arena, id),
    }) catch {};
    for (issue.conflicts) |c| {
        w.print(
            "Conflict: {f} was edited concurrently; kept '{s}', not '{s}'\n",
            .{ c.target, c.value, c.lost },
        ) catch {};
    }
    if (at) |i| for (proj.?.problemsOf(i)) |p| w.print(
        "Problem: {s}\n",
        .{ext_flags.describeProblem(arena, p)},
    ) catch {};
    if (issue.attachments.len > 0) {
        w.print("Attachments ({d}):\n", .{issue.attachments.len}) catch {};
        for (issue.attachments) |a| w.print("  {s}  {s:<10}  {f}  {s}\n", .{
            uuid.shortId(a.id),
            a.media.mediaType(),
            attach.Size{ .bytes = a.size },
            a.name,
        }) catch {};
    }
    for (issue.reactions) |r| if (r.target == null) {
        w.print("Reaction {s}: {d}\n", .{ r.emoji, r.users.len }) catch {};
    };
    if (issue.description.len > 0) {
        w.writeAll("\n") catch {};
        if (style) |st| {
            render(ctx, w, issue.description, st, 0);
        } else w.print("{s}\n", .{issue.description}) catch {};
    }
    if (with_history and issue.description_history.len > 1) {
        w.writeAll("\nDescription history:\n") catch {};
        printHistory(w, issue.description_history);
    }

    var shown: usize = 0;
    for (issue.comments) |c| {
        if (!c.deleted) shown += 1;
    }
    if (shown > 0) {
        w.print(
            "\n{s}\nUpdates ({d}):\n{s}\n",
            .{ rule_light, shown, rule_light },
        ) catch {};
        for (issue.comments) |c| {
            if (c.deleted) continue;
            const hex = c.oid.hex();
            const comment_waits = if (waiting) |x| x.hasComment(c.oid) else false;
            w.print(
                "\n  {s} ({f}){s}{s}{s}{s}{s}:\n",
                .{
                    c.author.name,
                    common.IsoDate{ .time = c.author.time, .tz = c.author.tz_offset_minutes },
                    if (c.edited) " (edited)" else "",
                    if (c.purged) " (purged)" else "",
                    if (comment_waits) " (waiting: sent, not mirrored yet)" else "",
                    if (ids) " " else "",
                    if (ids) hex.short() else "",
                },
            ) catch {};
            if (c.state_change) |s| w.print("  [State changed to: {s}]\n", .{s.text()}) catch {};
            patch_output.about(w, &issue, c) catch {};
            // Rendered: the subject and body as Markdown, then the lone
            // trailer paragraph upstream shows (`X-Workflow-State: ready`)
            // as written.
            const block = @min(c.body.len, c.text.len);
            const start, const rest = if (style) |st| blk: {
                var text: std.ArrayList(u8) = .empty;
                // The text's first paragraph, line breaks kept.
                text.appendSlice(arena, c.head) catch {};
                if (c.body.len > 0) text.append(arena, '\n') catch {};
                for (c.body) |line| {
                    if (isPurgeLine(line)) continue;
                    text.append(arena, '\n') catch {};
                    text.appendSlice(arena, line) catch {};
                }
                render(ctx, w, text.items, st, 2);
                // `body` is `text` without its trailer block.
                break :blk .{ block, c.text[block..] };
            } else blk: {
                w.print("  {s}\n", .{c.subject}) catch {};
                break :blk .{ 0, c.text };
            };
            for (rest, start..) |line, i| {
                if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
                if (isPurgeLine(line)) continue;
                const said = i >= block and issue.patch != null and patch_output.says(line);
                if (said and !options.raw) continue;
                w.print("  {s}\n", .{line}) catch {};
            }
            for (c.attachments) |id| {
                const a = for (issue.attachments) |x| {
                    if (std.mem.eql(u8, x.id, id)) break x;
                } else continue;
                w.print("  [attached {s} {s}]\n", .{ uuid.shortId(a.id), a.name }) catch {};
            }
            if (with_history and c.history.len > 1) printHistory(w, c.history);
        }
    }
    if (with_history) for (issue.comments) |c| {
        if (!c.deleted or c.history.len < 2) continue;
        const hex = c.oid.hex();
        w.print("\n  Deleted comment {s}:\n", .{hex.short()}) catch {};
        printHistory(w, c.history);
    };
    return common.exit_ok;
}

pub const Color = enum {
    auto,
    always,
    never,

    /// `--color`'s value, null without one. Null after saying what it takes.
    pub fn parse(err: *std.Io.Writer, value: ?[]const u8) ?Color {
        return std.meta.stringToEnum(Color, value orelse return .auto) orelse {
            err.writeAll("error: --color takes auto, always or never\n") catch {};
            return null;
        };
    }

    /// Whether to write colors to stdout: `auto` on a terminal without
    /// NO_COLOR.
    pub fn on(color: Color, ctx: anytype) bool {
        return switch (color) {
            .always => true,
            .never => false,
            .auto => std.Io.File.stdout().isTty(ctx.io) catch false and !noColor(ctx),
        };
    }
};

fn noColor(ctx: anytype) bool {
    return if (ctx.environ_map.get("NO_COLOR")) |v| v.len > 0 else false;
}

/// How the description and comments are rendered: null for as they are.
const Style = struct { width: u16, color: bool };

/// Rendered on a terminal (or with --color always), not with --raw; styled
/// unless NO_COLOR is set or --color=never. Only git-issue renders, not
/// the simulator.
fn styleFor(comptime B: type, ctx: anytype, raw: bool, color: Color) ?Style {
    if (!build_options.markdown or raw) return null;
    if (B != issuez.backend.GitProcess) return null;
    const stdout = std.Io.File.stdout();
    const tty = stdout.isTty(ctx.io) catch false;
    if (!tty and color != .always) return null;
    return .{
        .width = terminalWidth(ctx, stdout) orelse 80,
        .color = switch (color) {
            .always => true,
            .never => false,
            .auto => !noColor(ctx),
        },
    };
}

/// The terminal's columns, else $COLUMNS.
fn terminalWidth(ctx: anytype, file: std.Io.File) ?u16 {
    if (@import("builtin").os.tag != .windows) {
        var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = std.posix.system.ioctl(
            file.handle,
            std.posix.T.IOCGWINSZ,
            @intFromPtr(&ws),
        );
        if (std.posix.errno(rc) == .SUCCESS and ws.col > 0) return ws.col;
    }
    const columns = ctx.environ_map.get("COLUMNS") orelse return null;
    const n = std.fmt.parseInt(u16, columns, 10) catch return null;
    return if (n > 0) n else null;
}

/// `text` as Markdown, each line indented by `indent` columns. A text larger
/// than git issue writes, or one that fails to render, is shown as it is.
fn render(ctx: anytype, w: *std.Io.Writer, text: []const u8, style: Style, indent: u16) void {
    if (!build_options.markdown) unreachable;
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    const rendered = text.len <= (issuez.Limits{}).max_body_bytes and
        if (term.renderText(ctx.gpa, &out.writer, text, .{
            .width = @max(style.width -| indent, 20),
            .color = style.color,
        })) true else |_| false;
    const shown = if (rendered) out.written() else text;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, shown, "\n"), '\n');
    while (lines.next()) |line| {
        if (line.len > 0) w.splatByteAll(' ', indent) catch {};
        w.print("{s}\n", .{line}) catch {};
    }
}

/// Each version with its author and date, the text indented.
fn printHistory(w: *std.Io.Writer, list: []const issuez.model.issue.Revision) void {
    for (list) |r| {
        const hex = r.oid.hex();
        w.print("    {s} {s} by {s} ({f}):\n", .{
            @tagName(r.kind),
            hex.short(),
            r.author.name,
            common.IsoDate{ .time = r.author.time, .tz = r.author.tz_offset_minutes },
        }) catch {};
        var lines = std.mem.splitScalar(u8, r.text, '\n');
        while (lines.next()) |line| w.print("      {s}\n", .{line}) catch {};
    }
}

/// Shown by `printExtensions` instead of verbatim.
const extension_fields = [_][]const u8{
    "X-Parent", "X-Start-Date",       "X-Due-Date",
    "X-Number", "X-Locked",           "X-Lock-Reason",
    "X-Ref",    "X-Estimate-Minutes", "X-Workflow-State",
    "X-Rank",
};

fn isExtensionField(key: []const u8) bool {
    for (extension_fields) |e| if (std.mem.eql(u8, e, key)) return true;
    return false;
}

fn printExtensions(
    comptime B: type,
    repo: issuez.engine.Repo(B),
    arena: std.mem.Allocator,
    w: *std.Io.Writer,
    issue: issuez.engine.Issue,
) void {
    const x = issue.extensions();
    if (x.parent) |p| w.print("Parent:  {s}\n", .{reference(B, repo, arena, p)}) catch {};
    for (x.blocked_by, 0..) |b, i| w.print("{s}{s}\n", .{
        if (i == 0) "Blocked by: " else "            ",
        reference(B, repo, arena, b),
    }) catch {};
    if (x.start_date) |d| w.print("Start:   {f}\n", .{d}) catch {};
    if (x.due_date) |d| w.print("Due:     {f}\n", .{d}) catch {};
    if (x.estimate_minutes) |m| {
        w.print("Estimate: {d} min", .{m}) catch {};
        if (m >= 60) w.print(" ({d}h{s})", .{
            m / 60,
            if (m % 60 == 0) "" else std.fmt.allocPrint(arena, "{d}m", .{m % 60}) catch "",
        }) catch {};
        w.writeAll("\n") catch {};
    }
    // Done, it waits for nothing: the state it was closed in isn't shown.
    if (!issue.state.isDone(repo.doneStates())) {
        if (x.workflow) |s| w.print("Workflow: {s}\n", .{s}) catch {};
    }
    if (x.rank) |r| w.print("Rank:    {s}\n", .{r}) catch {};
}

fn reference(
    comptime B: type,
    repo: issuez.engine.Repo(B),
    arena: std.mem.Allocator,
    id: []const u8,
) []const u8 {
    const short = uuid.shortId(id);
    const res = repo.resolve(arena, id) catch return short;
    const ref = switch (res) {
        .one => |r| r,
        else => return std.fmt.allocPrint(arena, "{s} (not found locally)", .{short}) catch short,
    };
    const target = repo.load(arena, ref) catch return short;
    return std.fmt.allocPrint(arena, "{s} {s}", .{ short, target.title }) catch short;
}

fn isHeaderField(key: []const u8) bool {
    for (header_fields) |h| if (std.mem.eql(u8, h, key)) return true;
    // Printed by name, the milestone's current one (GH #61).
    return std.mem.eql(u8, key, "Milestone");
}

/// What a purge wrote about the commit (format.md §10), not its text.
fn isPurgeLine(line: []const u8) bool {
    const sep = issuez.format.trailers.separatorPos(line) orelse return false;
    const key = std.mem.trimEnd(u8, line[0..sep], " \t");
    return std.ascii.eqlIgnoreCase(key, "X-Purged") or
        std.ascii.eqlIgnoreCase(key, "X-Rewritten-From");
}
