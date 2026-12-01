//! The mirror's property test, long: `zig build ci` runs it with
//! ISSUEZ_MIRROR_SEED and ISSUEZ_MIRROR_ROUNDS (src/mirror/sim.zig).

const std = @import("std");
const testing = std.testing;
const issuez = @import("issuez");

fn envInt(env: *const std.process.Environ.Map, key: []const u8) ?u64 {
    const v = env.get(key) orelse return null;
    return std.fmt.parseInt(u64, v, 10) catch null;
}

test "mirror simulation, long" {
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    const seed = envInt(&env, "ISSUEZ_MIRROR_SEED") orelse 20261129;
    const rounds = envInt(&env, "ISSUEZ_MIRROR_ROUNDS") orelse 100;
    const seeds = envInt(&env, "ISSUEZ_MIRROR_SEEDS") orelse 8;
    for (0..seeds) |k| {
        const s = seed +% k;
        _ = issuez.mirror.sim.simulate(s, @intCast(rounds)) catch |err| {
            std.debug.print("mirror simulation: seed {d}, {d} rounds: {t}\n", .{ s, rounds, err });
            return err;
        };
    }
}
