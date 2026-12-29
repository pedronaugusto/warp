//! What the tests over a simulation share.
const std = @import("std");
const shakedown = @import("shakedown");

/// A simulation that ran to its end: the error it failed with, or what else ended it, printed.
pub fn finished(outcome: shakedown.Sim.Outcome) !void {
    switch (outcome) {
        .finished => {},
        .failed => |err| return err,
        else => {
            std.debug.print("the simulation ended otherwise: {any}\n", .{outcome});
            return error.UnfinishedCancellation;
        },
    }
}
