//! The `std.Io.Writer` over a resumable compressor, one for every codec
//! that keeps what it has finished until it is taken. `write`, `flush` and
//! `finish` are given no room, and what they finish goes to the output from
//! where it lies, a block or a chunk in one slice, so an output that writes
//! straight through is asked once for each.

const std = @import("std");
const Io = std.Io;

/// What the adapter takes from a compressor beside its `write` and `finish`.
pub fn Codec(comptime State: type) type {
    return struct {
        /// Gives `output` everything finished and not yet taken, each byte
        /// taken as `output` accepts it; whether there was any.
        handOn: *const fn (state: *State, output: *Io.Writer) Io.Writer.Error!bool,
        /// What a flush of the writer calls until `done`.
        flush: *const fn (state: *State, out: []u8) State.Error!State.Drain = State.flush,
        /// Whether input taken may still hold output once what was finished
        /// is out, as LZMA's window does: a write then goes on until nothing
        /// more comes, and an empty one is the stream's to answer too.
        reads_ahead: bool = false,
    };
}

/// The adapter over `State`: `finish` ends the stream, `flush` calls the
/// codec's.
pub fn CompressWriter(comptime State: type, comptime codec: Codec(State)) type {
    return struct {
        interface: Io.Writer,
        state: *State,
        output: *Io.Writer,
        failure: ?State.Error = null,

        const Writer = @This();

        /// `buffer` stages input, and may be empty; the compressor is
        /// deinitialized separately.
        pub fn init(state: *State, output: *Io.Writer, buffer: []u8) Writer {
            return .{ .state = state, .output = output, .interface = .{ .vtable = &.{ .drain = writeData, .flush = flushInput }, .buffer = buffer, .end = 0 } };
        }

        /// The error behind an `error.WriteFailed`, when it was the codec's.
        pub fn err(w: *const Writer) ?State.Error {
            return w.failure;
        }

        /// The buffered input written and the stream ended.
        pub fn finish(w: *Writer) Io.Writer.Error!void {
            try w.writeBuffered();
            try w.drainWith(State.finish);
        }

        fn fail(w: *Writer, failure: State.Error) Io.Writer.Error {
            w.failure = failure;
            return error.WriteFailed;
        }

        fn writeBuffered(w: *Writer) Io.Writer.Error!void {
            try w.writeSlice(w.interface.buffered());
            w.interface.end = 0;
        }

        fn writeSlice(w: *Writer, in: []const u8) Io.Writer.Error!void {
            var at: usize = 0;
            var more: bool = codec.reads_ahead;
            while (at < in.len or more) {
                const step = w.state.write(in[at..], &.{}) catch |failure| return w.fail(failure);
                at += step.in_len;
                const any = try codec.handOn(w.state, w.output);
                more = codec.reads_ahead and any;
            }
        }

        fn drainWith(w: *Writer, comptime end: *const fn (*State, []u8) State.Error!State.Drain) Io.Writer.Error!void {
            while (true) {
                const result = end(w.state, &.{}) catch |failure| return w.fail(failure);
                _ = try codec.handOn(w.state, w.output);
                if (result.done) return;
            }
        }

        fn writeData(interface: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", interface));
            try w.writeBuffered();
            var n: usize = 0;
            for (data[0 .. data.len - 1]) |part| {
                try w.writeSlice(part);
                n += part.len;
            }
            const tail = data[data.len - 1];
            for (0..splat) |_| try w.writeSlice(tail);
            return n + tail.len * splat;
        }

        fn flushInput(interface: *Io.Writer) Io.Writer.Error!void {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", interface));
            try w.writeBuffered();
            try w.drainWith(codec.flush);
        }
    };
}

/// Gives `output` all of `bytes` after `at`, which follows what it has
/// accepted; whether there was any.
pub fn give(output: *Io.Writer, bytes: []const u8, at: *usize) Io.Writer.Error!bool {
    if (at.* == bytes.len) return false;
    while (at.* != bytes.len) at.* += try output.write(bytes[at.*..]);
    return true;
}

test "bytes given are given once, and nothing left to give is no write" {
    var room: [4]u8 = undefined;
    var output: Io.Writer = .fixed(&room);
    var at: usize = 0;
    try std.testing.expect(!try give(&output, "", &at));
    try std.testing.expect(try give(&output, "abc", &at));
    try std.testing.expectEqual(@as(usize, 3), at);
    try std.testing.expect(!try give(&output, "abc", &at));
    try std.testing.expectEqualStrings("abc", output.buffered());
}
