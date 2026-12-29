//! An output that keeps nothing and refuses one write, the one after `left`
//! others: those that follow it are taken.
const FailsOnce = @This();

const std = @import("std");
const Io = std.Io;

writer: Io.Writer,
left: usize,
met: bool = false,
/// The bytes taken from the writer and its buffer.
bytes: u64 = 0,

pub fn init(buffer: []u8, left: usize) FailsOnce {
    return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .left = left };
}

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const f: *FailsOnce = @alignCast(@fieldParentPtr("writer", w)); // the vtable is only ever a FailsOnce's
    if (!f.met and f.left == 0) {
        f.met = true;
        return error.WriteFailed;
    }
    f.left -|= 1;
    const taken = Io.Writer.countSplat(data, splat);
    f.bytes += w.end + taken;
    w.end = 0;
    return taken;
}
