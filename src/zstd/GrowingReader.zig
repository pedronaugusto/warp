//! Every frame of a stream read over one window that grows to what their
//! headers name. A stream's frames may each name another window, and only
//! its header says which: the memory is the largest named so far and one
//! block, taken from an allocator as the frames come, within a limit.
const GrowingReader = @This();

const std = @import("std");
const aegis = @import("aegis");
const Decompress = @import("Decompress.zig");
const frame = @import("frame.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// `format` is `.standard`: a frame without its magic number does not
    /// say where the next begins to a reader that looks at headers first.
    decompress: Decompress.Options = .{},
    /// The widest window a frame may name. One that names a wider is
    /// `WindowTooLarge`, before memory is asked for.
    max_window: aegis.units.Bytes(usize) = .literal("128MiB"),
};

pub const InitError = error{
    /// Magicless frames.
    InvalidOptions,
};

pub const Error = Decompress.Error || Allocator.Error;

/// The bytes `input`'s buffer holds at least: the longest frame header.
pub const input_buffer_min = 18;

interface: Io.Reader,
input: *Io.Reader,
gpa: Allocator,
max_window: usize,
/// Private: the frames' state; its window is this reader's memory.
state: Decompress,
/// Private: why the last read failed, when it was the stream or memory.
failure: ?Error = null,

/// A reader of `input`, whose buffer holds `input_buffer_min` bytes or
/// more, giving what it reads through `buffer`, a byte or more. Nothing is
/// read or allocated before the first read. It must not move while its
/// `interface` is used.
pub fn init(gpa: Allocator, input: *Io.Reader, buffer: []u8, options: Options) InitError!GrowingReader {
    if (options.decompress.format != .standard) return error.InvalidOptions;
    return .{
        .interface = .{ .vtable = &.{ .stream = stream, .readVec = readVec }, .buffer = buffer, .seek = 0, .end = 0 },
        .input = input,
        .gpa = gpa,
        .max_window = options.max_window.raw(),
        .state = .init(&.{}, options.decompress),
    };
}

pub fn deinit(r: *GrowingReader) void {
    r.gpa.free(r.state.window);
    r.* = undefined;
}

/// The error behind an `error.ReadFailed`, when it was the stream's or its
/// window's memory.
pub fn err(r: *const GrowingReader) ?Error {
    return r.failure;
}

/// Decode into `out` until it holds a byte or more; for an empty `out`,
/// until a byte waits in the window. `EndOfStream` where none does.
fn readInto(r: *GrowingReader, out: []u8) Io.Reader.Error!usize {
    var input: []const u8 = &.{};
    while (true) {
        const step = r.state.decode(input, out) catch |failure| {
            r.failure = failure;
            return error.ReadFailed;
        };
        r.input.toss(step.in_len);
        if (step.out_len != 0 or step.status == .output_full) return step.out_len;
        if (step.status == .done) return error.EndOfStream;
        input = try r.nextInput() orelse {
            r.state.finish() catch |failure| {
                r.failure = failure;
                return error.ReadFailed;
            };
            return error.EndOfStream;
        };
    }
}

/// Input for the state, none of it past a frame whose window it has not:
/// at a frame's start, a skippable frame's header alone, or whatever
/// follows once the window is what the header names. Null where the input
/// ends.
fn nextInput(r: *GrowingReader) Io.Reader.Error!?[]const u8 {
    var wanted: usize = 1;
    while (true) {
        const in = r.input.peekGreedy(wanted) catch |failure| switch (failure) {
            error.ReadFailed => return error.ReadFailed,
            // A header cut short: the state refuses it as one.
            error.EndOfStream => return if (r.input.bufferedLen() == 0) null else r.input.buffered(),
        };
        if (r.state.phase == .skip) return in[0..@min(in.len, r.state.skip)];
        if (r.state.phase != .header or r.state.have != 0) return in;
        var fault: frame.Fault = undefined;
        const head = frame.parse(in, .standard, &fault) catch |failure| switch (failure) {
            error.Truncated => {
                // The next length that tells more, always past `in`.
                wanted = @max(in.len + 1, if (in.len < 5) 5 else frame.startLen(in, .standard));
                continue;
            },
            // The state refuses it, and names where.
            error.InvalidStream, error.WindowTooLarge => return in,
        };
        switch (head) {
            .skippable => return in[0..8],
            .zstd => |h| {
                r.grow(h) catch |failure| {
                    r.failure = failure;
                    return error.ReadFailed;
                };
                return in;
            },
        }
    }
}

/// The window a frame of header `h` needs, taken where the last is
/// shorter. One wider than the limit takes none, and the state refuses the
/// frame: its window holds no more than the limit and a block.
fn grow(r: *GrowingReader, h: frame.Header) Allocator.Error!void {
    const most = if (r.state.options.max_output) |max| @min(h.window_size, max.raw()) else h.window_size;
    if (most > r.max_window) return;
    const need = std.math.add(usize, @intCast(most), h.blockMax()) catch return error.OutOfMemory;
    if (need <= r.state.window.len) return;
    // The frames before are given: no byte of the old window is read again.
    r.gpa.free(r.state.window);
    r.state.window = &.{};
    r.state.pending = 0;
    r.state.pending_end = 0;
    r.state.window = try r.gpa.alloc(u8, need);
    // Memory refused before is no longer why a read fails.
    r.failure = null;
}

/// From the window to the writer: the reader's own buffer may hold bytes
/// not yet read.
fn stream(interface: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
    const r: *GrowingReader = @alignCast(@fieldParentPtr("interface", interface));
    if (limit == .nothing) return 0;
    _ = try r.readInto(&.{});
    const s = &r.state;
    const n = try writer.write(limit.sliceConst(s.window[s.pending..s.pending_end]));
    s.pending += n;
    return n;
}

fn readVec(interface: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
    const r: *GrowingReader = @alignCast(@fieldParentPtr("interface", interface));
    if (data[0].len != 0) return r.readInto(data[0]);
    const n = try r.readInto(interface.buffer[interface.end..]);
    interface.end += n;
    return 0;
}
