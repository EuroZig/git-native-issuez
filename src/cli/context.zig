//! What every subcommand receives. Commands are generic over the backend,
//! like the library's `Repo(B)`, so the same code runs on real git and on
//! `GitSim`.

const std = @import("std");

pub const ReadFileError = error{ FileNotFound, FileTooLarge, ReadFailed, OutOfMemory };

pub fn Context(comptime B: type) type {
    return struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        out: *std.Io.Writer,
        err: *std.Io.Writer,
        environ_map: *std.process.Environ.Map,
        /// Opened before dispatch. Only commands that need a repository
        /// report the error, so `version` and `help` work anywhere.
        backend: B.Error!*B,
        /// What `openRepo` read from git config. Null before.
        settings: ?@import("issuez").Settings = null,
        /// `.gitissuez`, read by `openRepo`; null without one.
        repo_config: ?@import("issuez").repo_config.RepoConfig = null,
        /// `--local`: a write stays here, though this clone sends through a
        /// forge that wouldn't take it.
        local_only: bool = false,
        /// The local rules check `openRepoForWrite` installed, and the
        /// forge it speaks for ("GitHub"), for the message when it refuses.
        send_policy: ?*@import("issuez").mirror.sender.Policy(B) = null,
        send_site: []const u8 = "",
        /// What relative dates (`+3d`, `fri`) count from. Null: the local
        /// date now, read when first needed.
        today: ?@import("issuez").format.fields.Date = null,
        /// `--json`: what went to `err` (dispatch keeps it), for the
        /// object's `problem` when the command fails.
        err_kept: ?*std.Io.Writer.Allocating = null,
        sync_progress: ?@import("issuez").sync.Progress = null,
        sync_offer: bool = false,
        /// A forge a token would have done more with; the first one.
        sign_in: ?@import("issuez").auth.login.Wanted = null,

        const Self = @This();

        pub fn repoConfig(ctx: *const Self) ?*const @import("issuez").repo_config.RepoConfig {
            return if (ctx.repo_config) |*c| c else null;
        }

        /// `.gitissuez`'s mirrors, once `openRepo` read it; else none.
        pub fn mirrors(ctx: *const Self) []const @import("issuez").repo_config.Mirror {
            return if (ctx.repo_config) |c| c.mirrors else &.{};
        }

        /// `.gitissuez`'s sources of numbers, its hosts then its mirrors:
        /// what an issue's IDs are shown with.
        pub fn sources(ctx: *const Self) []const @import("issuez").repo_config.Mirror {
            return if (ctx.repo_config) |c| c.sources else &.{};
        }

        /// A date as typed (`2026-12-01`, `today`, `+3d`, `fri`, `eom`).
        /// Null when it isn't one.
        pub fn date(ctx: *Self, text: []const u8) ?@import("issuez").format.fields.Date {
            const issuez = @import("issuez");
            const today = ctx.today orelse issuez.local_time.today(
                ctx.io,
                ctx.gpa,
                ctx.environ_map,
            );
            ctx.today = today;
            const work_days: issuez.format.fields.WorkDays =
                if (ctx.settings) |st| st.work_days else .all;
            return issuez.format.dates.parse(text, today, work_days);
        }

        /// A file named on the command line. A backend with files of its
        /// own (the simulator's world) serves them instead of the disk.
        pub fn readFile(ctx: *Self, path: []const u8, limit: usize) ReadFileError![]const u8 {
            if (@hasDecl(B, "readFile")) {
                const sim = ctx.backend catch return error.ReadFailed;
                const data = sim.readFile(path) orelse return error.FileNotFound;
                if (data.len > limit) return error.FileTooLarge;
                return data;
            }
            const cwd = std.Io.Dir.cwd();
            return cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(limit + 1)) catch |e|
                switch (e) {
                    error.FileNotFound => error.FileNotFound,
                    error.StreamTooLong => error.FileTooLarge,
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.ReadFailed,
                };
        }

        /// All of stdin. The simulator serves its world's file `<stdin>`.
        pub fn readStdin(ctx: *Self, limit: usize) ReadFileError![]const u8 {
            if (@hasDecl(B, "readFile")) {
                const sim = ctx.backend catch return error.ReadFailed;
                return sim.readFile("<stdin>") orelse "";
            }
            return ctx.readFile("/dev/stdin", limit);
        }
    };
}
