//! What the tests over a simulation share.
const std = @import("std");
const shakedown = @import("shakedown");

/// A simulation that ran to its end: the error it failed with, or what else ended it, printed with
/// each task that waited and where.
pub fn finished(outcome: shakedown.Sim.Outcome) !void {
    switch (outcome) {
        .finished => return,
        .failed => |err| return err,
        .deadlock => |reports| for (reports) |report| std.debug.print("{f}\n", .{report}),
        .stuck => |report| std.debug.print("{f}\n", .{report}),
        else => {},
    }
    std.debug.print("the simulation ended at: {t}\n", .{outcome});
    return error.UnfinishedSimulation;
}
