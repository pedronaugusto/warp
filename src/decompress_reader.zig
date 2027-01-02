//! The `std.Io.Reader` over a resumable decoder, its calls written once for
//! every codec. Each codec declares its own struct, so that its fields and
//! calls are read where the codec is, and takes from here what it does as the
//! others do. The fields read here are `interface`, `state`, `input` and
//! `failure`.

const std = @import("std");
const Io = std.Io;

/// Gives a slice the next bytes, one or more, and an empty slice none: a
/// decoder that keeps a window has a byte waiting there by then.
/// `EndOfStream` where no byte follows.
pub fn Fill(comptime Reader: type) type {
    return fn (r: *Reader, out: []u8) Io.Reader.Error!usize;
}

/// `Fill` by the decoder `State`, from `input`. `ended` is the status after
/// which it takes and gives nothing; null for one that ends with its input.
pub fn fill(comptime Reader: type, comptime State: type, comptime ended: ?State.Status) Fill(Reader) {
    return struct {
        fn fill(r: *Reader, out: []u8) Io.Reader.Error!usize {
            var input: []const u8 = &.{};
            while (true) {
                const step = r.state.decode(input, out) catch |failure| {
                    r.failure = failure;
                    return error.ReadFailed;
                };
                r.input.toss(step.in_len);
                if (step.out_len != 0 or step.status == .output_full) return step.out_len;
                if (ended) |end| if (step.status == end) return error.EndOfStream;
                // What a decoder that asks for more has not taken comes
                // again, with more: bzip2 gives back a header's start.
                const left = if (step.status == .need_input) input.len - step.in_len else 0;
                input = try more(r, left + 1);
            }
        }
    }.fill;
}

/// `n` bytes of input or more for the decoder; where there are none, the
/// stream is over, or cut short and refused.
pub fn more(r: anytype, n: usize) Io.Reader.Error![]const u8 {
    return r.input.peekGreedy(n) catch |failure| {
        if (failure == error.ReadFailed) return failure;
        r.state.finish() catch |codec_error| {
            r.failure = codec_error;
            return error.ReadFailed;
        };
        return error.EndOfStream;
    };
}

/// The decoded bytes that wait in a decoder's window, and its count of those
/// taken, which moves with each.
pub const Held = struct { bytes: []const u8, taken: *usize };

/// The `stream` of a reader whose decoder keeps a window: from there to the
/// writer, as the reader's own buffer may hold bytes not yet read.
pub fn stream(comptime Reader: type, comptime next: Fill(Reader), comptime held: fn (r: *Reader) Held) fn (*Io.Reader, *Io.Writer, Io.Limit) Io.Reader.StreamError!usize {
    return struct {
        fn stream(interface: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const r: *Reader = @alignCast(@fieldParentPtr("interface", interface));
            if (limit == .nothing) return 0;
            // The writer is asked only once something is there for it.
            _ = try next(r, &.{});
            const waiting = held(r);
            const n = try writer.write(limit.sliceConst(waiting.bytes));
            waiting.taken.* += n;
            return n;
        }
    }.stream;
}

/// The `readVec` of a reader: into the caller's first slice, or its own
/// buffer where that is empty.
pub fn readVec(comptime Reader: type, comptime next: Fill(Reader)) fn (*Io.Reader, [][]u8) Io.Reader.Error!usize {
    return struct {
        fn readVec(interface: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
            const r: *Reader = @alignCast(@fieldParentPtr("interface", interface));
            if (data[0].len != 0) return next(r, data[0]);
            const n = try next(r, interface.buffer[interface.end..]);
            interface.end += n;
            return 0;
        }
    }.readVec;
}
