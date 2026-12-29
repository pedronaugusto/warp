//! A reader of `bytes` whose read at `at` fails, once: what comes after it is
//! there for whoever reads on.
const FailsAt = @This();

const std = @import("std");
const Io = std.Io;

interface: Io.Reader,
bytes: []const u8,
at: usize,
pos: usize = 0,
failed: bool = false,

pub fn init(bytes: []const u8, at: usize, buffer: []u8) FailsAt {
    return .{ .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 }, .bytes = bytes, .at = at };
}

fn stream(interface: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
    const f: *FailsAt = @alignCast(@fieldParentPtr("interface", interface)); // the vtable is only ever a FailsAt's
    if (f.pos == f.at and !f.failed) {
        f.failed = true;
        return error.ReadFailed;
    }
    const rest = f.bytes[f.pos..if (f.failed) f.bytes.len else f.at];
    if (rest.len == 0) return error.EndOfStream;
    const n = try w.write(limit.sliceConst(rest));
    f.pos += n;
    return n;
}
