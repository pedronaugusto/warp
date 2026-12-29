//! Resumable Brotli compression: the reference's streaming encoder, the
//! same stream for the same options, input and flushes. Input gathers into
//! blocks of the quality's size before any is encoded; `flush` ends the
//! block at a byte boundary, `finish` ends the stream, and `metadata`
//! writes bytes a decoder skips. A stream that is refused memory is over:
//! part of its input is encoded and part is not, so every later call is
//! refused as that one was, until `reset`.

const Compress = @This();

const std = @import("std");
const Io = std.Io;
const compress_writer = @import("../compress_writer.zig");
const encode = @import("encode.zig");
const settings = @import("settings.zig");

pub const Options = settings.Options;
pub const Step = struct { in_len: usize, out_len: usize };
pub const Drain = struct { out_len: usize, done: bool };
pub const MetadataStep = struct { in_len: usize, out_len: usize, done: bool };
pub const Error = std.mem.Allocator.Error || error{
    /// Input or a flush after `finish`.
    Finished,
    /// A metadata block holds at most 16 MiB.
    MetadataTooLong,
    /// Other input while a metadata block is being written, or its bytes
    /// changed between calls.
    MetadataPending,
};

encoder: encode.Encoder,
/// Private: the refusal that ended the stream, given again until `reset`.
failure: ?std.mem.Allocator.Error = null,

pub fn init(gpa: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Compress {
    return .{ .encoder = try .init(gpa, options.params(options.size_hint), options.dictionary) };
}

pub fn deinit(s: *Compress) void {
    s.encoder.deinit();
    s.* = undefined;
}

/// Start a new stream with `options`, whatever this one had reached, on
/// the buffers this one grew: a server writing many streams allocates for
/// its largest only. The new stream is the one `init` would start.
pub fn reset(s: *Compress, options: Options) std.mem.Allocator.Error!void {
    s.failure = null;
    s.encoder.reset(options.params(options.size_hint), options.dictionary) catch |err| {
        s.failure = err;
        return err;
    };
}

fn run(s: *Compress, op: encode.Operation, in: *[]const u8, out: *[]u8) Error!void {
    s.encoder.compressStream(op, in, out) catch |err| switch (err) {
        error.OutOfMemory => |e| {
            s.failure = e;
            return e;
        },
        // The states below are checked first; what is left is metadata
        // misuse.
        error.InvalidOperation => return error.MetadataPending,
    };
}

fn check(s: *const Compress) Error!void {
    if (s.failure) |err| return err;
    if (s.encoder.stream_state == .finished) return error.Finished;
    if (s.encoder.remaining_metadata_bytes != std.math.maxInt(u32)) return error.MetadataPending;
}

/// Accept input and drain ready bytes. Output an earlier flush left
/// waiting goes first.
pub fn write(s: *Compress, in: []const u8, out: []u8) Error!Step {
    try s.check();
    var rest = in;
    var room = out;
    if (s.encoder.stream_state != .processing) {
        var none: []const u8 = &.{};
        try s.run(.process, &none, &room);
        if (s.encoder.stream_state != .processing) return .{ .in_len = 0, .out_len = out.len - room.len };
    }
    try s.run(.process, &rest, &room);
    return .{ .in_len = in.len - rest.len, .out_len = out.len - room.len };
}

/// Encode what has been accepted, ending at a byte boundary, and drain it.
/// Call until `done`, then resume `write`.
pub fn flush(s: *Compress, out: []u8) Error!Drain {
    try s.check();
    var none: []const u8 = &.{};
    var room = out;
    try s.run(.flush, &none, &room);
    return .{ .out_len = out.len - room.len, .done = s.encoder.stream_state == .processing and !s.encoder.hasMoreOutput() };
}

/// End the stream. Call until `done`.
pub fn finish(s: *Compress, out: []u8) Error!Drain {
    if (s.failure) |err| return err;
    if (s.encoder.remaining_metadata_bytes != std.math.maxInt(u32)) return error.MetadataPending;
    var none: []const u8 = &.{};
    var room = out;
    try s.run(.finish, &none, &room);
    return .{ .out_len = out.len - room.len, .done = s.encoder.isFinished() };
}

/// Write `data` as a metadata block, after flushing what has been
/// accepted. Call with `data[in_len..]` of the same bytes until `done`.
pub fn metadata(s: *Compress, data: []const u8, out: []u8) Error!MetadataStep {
    if (s.failure) |err| return err;
    if (s.encoder.stream_state == .finished) return error.Finished;
    if (data.len > 1 << 24) return error.MetadataTooLong;
    var rest = data;
    var room = out;
    try s.run(.emit_metadata, &rest, &room);
    return .{ .in_len = data.len - rest.len, .out_len = out.len - room.len, .done = s.encoder.remaining_metadata_bytes == std.math.maxInt(u32) and !s.encoder.hasMoreOutput() };
}

/// What is encoded and not yet out, given to `output` from where it lies.
fn handOn(s: *Compress, output: *Io.Writer) Io.Writer.Error!bool {
    const e = &s.encoder;
    if (!e.hasMoreOutput()) return false;
    while (e.hasMoreOutput()) e.taken(try output.write(e.next_out[0..e.available_out]));
    return true;
}

/// An `Io.Writer` over an existing compressor. `buffer` stages input;
/// the compressor is deinitialized separately.
///
/// A call that fails, by the output or by the codec, does not say how much it
/// took, so it ends the stream: every later flush, `finish` and write past
/// `buffer` is `error.WriteFailed`. `reset` the compressor and make another
/// `Writer` to start again.
pub const Writer = struct {
    interface: Io.Writer,
    state: *Compress,
    output: *Io.Writer,
    failure: ?Error = null,

    const shared = compress_writer.Shared(Writer, Compress, .{ .handOn = handOn });

    /// `buffer` stages input, and may be empty.
    pub fn init(state: *Compress, output: *Io.Writer, buffer: []u8) Writer {
        return .{ .state = state, .output = output, .interface = shared.staged(buffer) };
    }

    /// The error behind the first `error.WriteFailed`, when it was the
    /// codec's; null when it was the output's.
    pub fn err(w: *const Writer) ?Error {
        return w.failure;
    }

    /// The buffered input written and the stream ended.
    pub fn finish(w: *Writer) Io.Writer.Error!void {
        return shared.finish(w);
    }
};
