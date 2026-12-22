//! Resumable stream decoding: input and output in pieces of any size. A
//! chunk is read once its bytes are all in hand, straight from the input
//! when one call holds them, and its block lands in the caller's output
//! where that has room for all of it, else in the caller's window, to be
//! handed out from there; skippable chunks are read past as they come.
//! Acceptance is the whole-buffer decoder's, S2's reader's, at any cut.
const Decompress = @This();

const std = @import("std");
const aegis = @import("aegis");
const adjacent = @import("../adjacent.zig");
const Io = std.Io;
const frame = @import("frame.zig");
const streams = @import("streams.zig");

pub const Options = streams.Options;
pub const Error = streams.Error;

pub const Status = enum {
    /// Every input byte is taken: more input, or `finish` if the stream
    /// ends here.
    need_input,
    /// The output is full and output is pending.
    output_full,
};

pub const Step = struct { in_len: usize, out_len: usize, status: Status };

/// The bytes of window `init` needs for blocks of at most
/// `max_block_size`: one decoded block, and one chunk staged, the stream
/// identifier's at least. A maximum past the formats' 4 MiB, which `init`
/// refuses, is sized as 4 MiB.
pub fn memory(max_block_size: aegis.units.Bytes(usize)) usize {
    const most: aegis.units.Bytes(usize) = .fromRaw(frame.max_block_size);
    const block = if (max_block_size.compare(most) == .gt) most else max_block_size;
    const chunk: aegis.units.Bytes(usize) = .fromRaw(@intCast(@max(frame.maxChunk(block.raw()), frame.identifier_len - frame.header_len)));
    return (block.add(chunk) catch aegis.assert.never("4 MiB and its largest chunk fit a usize")).raw();
}

pub const InitError = error{
    /// `max_block_size` is past the formats' 4 MiB.
    InvalidOptions,
    /// The buffer is shorter than `memory(options.max_block_size)`.
    BufferTooSmall,
};

/// Where the stream is, kept and moved only by `Decompress`.
pub const Phase = enum { header, body, skip, drain };

/// What a unit read says comes next: a chunk read whole, one to read past,
/// or a block handed out.
const Event = enum { chunk, skippable, read, drained };

const Machine = aegis.state.Machine(Phase, Event, .{ .initial = .header, .terminal = &.{}, .edges = &.{
    .{ .from = .header, .on = .chunk, .to = .body },
    .{ .from = .header, .on = .skippable, .to = .skip },
    .{ .from = .body, .on = .read, .to = .header },
    .{ .from = .body, .on = .chunk, .to = .drain },
    .{ .from = .skip, .on = .read, .to = .header },
    .{ .from = .drain, .on = .drained, .to = .header },
} });

options: Options,
/// Private: the decoded block, then the chunk's staging.
window: []u8,
stage: []u8,
phase: Phase = .header,
/// Private: bytes gathered for the current unit, and how many it needs.
have: usize = 0,
wanted: usize = frame.header_len,
header: frame.Header = .{ .type = 0, .len = 0 },
/// Private: the input taken so far, and where the chunk started.
offset: u64 = 0,
chunk_at: u64 = 0,
/// Private: the chunk read past, still to go.
skipping: u64 = 0,
/// Private: output to drop (`skip`).
dropping: u64 = 0,
first: bool,
snappy: bool = false,
/// Private: the decoded bytes still to hand out.
pending: usize = 0,
pending_end: usize = 0,
failure: ?Error = null,

/// A decoder in `buffer`, refused when shorter than
/// `memory(options.max_block_size)`.
pub fn init(buffer: []u8, options: Options) InitError!Decompress {
    if (options.max_block_size.compare(.fromRaw(frame.max_block_size)) == .gt) return error.InvalidOptions;
    const b = options.max_block_size.raw();
    if (buffer.len < memory(options.max_block_size)) return error.BufferTooSmall;
    return .{ .options = options, .window = buffer[0..b], .stage = buffer[b..memory(options.max_block_size)], .first = !options.from_chunk };
}

pub fn reset(s: *Decompress) void {
    const buffer = adjacent.joined(s.window, s.stage) orelse aegis.assert.never("init cuts the window and the stage end to end from one buffer");
    s.* = init(buffer, s.options) catch aegis.assert.never("init took this buffer and these options once");
}

/// Drop the next `n` bytes of output: blocks wholly inside are read past
/// without decoding or checking their checksums, as S2's `Skip` does.
/// With an index, a reader starts at `Index.find`'s entry (`from_chunk`)
/// and skips the rest of the way.
pub fn skip(s: *Decompress, n: u64) void {
    const held: u64 = s.pending_end - s.pending;
    const now = @min(held, n);
    s.pending += @intCast(now);
    s.dropping += n - now;
}

/// Take input and give output as far as each allows. Bytes of `out` past
/// `out_len` stay as they were; after an error all of them are scratch.
pub fn decode(s: *Decompress, in: []const u8, out: []u8) Error!Step {
    if (s.failure) |err| return err;
    var ip: usize = 0;
    var op: usize = 0;
    while (true) switch (s.phase) {
        .drain => {
            const n = @min(out.len - op, s.pending_end - s.pending);
            @memcpy(out[op..][0..n], s.window[s.pending..][0..n]);
            s.pending += n;
            op += n;
            if (s.pending != s.pending_end) return .{ .in_len = ip, .out_len = op, .status = .output_full };
            s.next(.drain, .drained, frame.header_len);
        },
        .skip => {
            const n: usize = @intCast(@min(in.len - ip, s.skipping));
            ip += n;
            s.offset += n;
            s.skipping -= n;
            if (s.skipping != 0) return .{ .in_len = ip, .out_len = op, .status = .need_input };
            s.next(.skip, .read, frame.header_len);
        },
        .header => {
            const n = @min(in.len - ip, s.wanted - s.have);
            @memcpy(s.stage[s.have..][0..n], in[ip..][0..n]);
            s.have += n;
            ip += n;
            s.offset += n;
            if (s.have != s.wanted) return .{ .in_len = ip, .out_len = op, .status = .need_input };
            try s.readHeader();
        },
        .body => {
            // The whole chunk in this call's input: read from it.
            if (s.have == 0 and in.len - ip >= s.wanted) {
                const body = in[ip..][0..s.wanted];
                ip += s.wanted;
                s.offset += s.wanted;
                op += try s.readBody(body, out[op..]);
                continue;
            }
            const n = @min(in.len - ip, s.wanted - s.have);
            @memcpy(s.stage[s.have..][0..n], in[ip..][0..n]);
            s.have += n;
            ip += n;
            s.offset += n;
            if (s.have != s.wanted) return .{ .in_len = ip, .out_len = op, .status = .need_input };
            op += try s.readBody(s.stage[0..s.have], out[op..]);
        },
    };
}

/// Declare the end of input after the output is drained: refuses a chunk
/// cut short. A stream ends at any chunk's end.
pub fn finish(s: *Decompress) Error!void {
    if (s.failure) |err| return err;
    if (s.phase == .header and s.have == 0) return;
    if (s.phase == .drain) return;
    return s.fail(error.Truncated, s.chunk_at, .truncated);
}

/// The one place the phase changes: along a declared edge.
fn go(s: *Decompress, comptime from: Phase, comptime on: Event) void {
    aegis.assert.invariant(s.phase == from, "the phase is the edge's from");
    s.phase = comptime Machine.after(from, on);
}

/// Take the edge, and start a unit of `wanted` bytes.
fn next(s: *Decompress, comptime from: Phase, comptime on: Event, wanted: usize) void {
    s.go(from, on);
    s.have = 0;
    s.wanted = wanted;
}

/// Refuse the stream: every later call returns `err`.
fn fail(s: *Decompress, err: Error, at: u64, reason: @import("Diagnostic.zig").Reason) Error {
    s.failure = err;
    return streams.fail(s.options, at, reason, err);
}

fn failed(s: *Decompress, err: Error) Error {
    s.failure = err;
    return err;
}

fn readHeader(s: *Decompress) Error!void {
    s.chunk_at = s.offset - frame.header_len;
    s.header = frame.readHeader(s.stage[0..frame.header_len]);
    streams.checkHeader(s.header, s.chunk_at, s.first, s.options) catch |err| return s.failed(err);
    s.first = false;
    if (frame.Type.skippable(s.header.type) and s.header.type != frame.Type.identifier) {
        s.skipping = s.header.len;
        s.go(.header, .skippable);
        return;
    }
    s.next(.header, .chunk, s.header.len);
}

/// The chunk whose bytes are `body`: a block given whole to `out`, or left
/// in the window to hand out; the bytes of `out` it took.
fn readBody(s: *Decompress, body: []const u8, out: []u8) Error!usize {
    const body_at = s.chunk_at + frame.header_len;
    const chunk = streams.readBody(s.header, body, body_at, s.snappy, s.options) catch |err| return s.failed(err);
    switch (chunk) {
        .identifier => |format| {
            s.snappy = format == .snappy;
            s.next(.body, .read, frame.header_len);
        },
        // A skippable chunk is skipped at its header (readHeader); one read
        // whole holds nothing either.
        .skipped => s.next(.body, .read, frame.header_len),
        .data => |data| {
            // A block wholly inside the output dropped is read past.
            if (s.dropping > 0 and s.dropping >= data.len) {
                s.dropping -= data.len;
                s.next(.body, .read, frame.header_len);
                return 0;
            }
            if (s.dropping == 0 and out.len >= data.len and adjacent.apart(body, out[0..data.len])) {
                // No more of the output than the block is, so none is written past it.
                streams.readData(data, body_at, out[0..data.len], s.options) catch |err| return s.failed(err);
                s.next(.body, .read, frame.header_len);
                return data.len;
            }
            streams.readData(data, body_at, s.window, s.options) catch |err| return s.failed(err);
            s.pending = @intCast(s.dropping);
            s.dropping = 0;
            s.pending_end = data.len;
            s.go(.body, .chunk);
        },
    }
    return 0;
}

/// A `std.Io.Reader` of a stream's output from `input`; the end of
/// `input` ends the stream (a chunk cut short is refused). Up to 4 KiB of
/// `buffer` serve the reader, the rest is the window
/// (`memory(options.max_block_size)` bytes).
pub const Reader = struct {
    interface: Io.Reader,
    input: *Io.Reader,
    state: Decompress,
    failure: ?Error = null,

    /// A reader in `buffer`, refused when shorter than 4 KiB and
    /// `memory(options.max_block_size)`.
    pub fn init(input: *Io.Reader, buffer: []u8, options: Options) InitError!Reader {
        if (buffer.len < 4096) return error.BufferTooSmall;
        return .{ .interface = .{ .vtable = &.{ .stream = stream, .readVec = readVec }, .buffer = buffer[0..4096], .seek = 0, .end = 0 }, .input = input, .state = try Decompress.init(buffer[4096..], options) };
    }

    /// The error behind an `error.ReadFailed`, when it was the stream's.
    pub fn err(r: *const Reader) ?Error {
        return r.failure;
    }

    /// Decode into `out` until it holds a byte or more; for an empty `out`,
    /// until a byte waits in the window. `EndOfStream` where none does.
    fn readInto(r: *Reader, out: []u8) Io.Reader.Error!usize {
        var input: []const u8 = &.{};
        while (true) {
            const step = r.state.decode(input, out) catch |failure| {
                r.failure = failure;
                return error.ReadFailed;
            };
            r.input.toss(step.in_len);
            if (step.out_len != 0 or step.status == .output_full) return step.out_len;
            input = r.input.peekGreedy(1) catch |failure| {
                if (failure == error.ReadFailed) return failure;
                r.state.finish() catch |codec_error| {
                    r.failure = codec_error;
                    return error.ReadFailed;
                };
                return error.EndOfStream;
            };
        }
    }

    /// From the window to the writer: the reader's own buffer may hold bytes
    /// not yet read.
    fn stream(interface: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const r: *Reader = @alignCast(@fieldParentPtr("interface", interface));
        if (limit == .nothing) return 0;
        _ = try r.readInto(&.{});
        const s = &r.state;
        const n = try writer.write(limit.sliceConst(s.window[s.pending..s.pending_end]));
        s.pending += n;
        return n;
    }

    fn readVec(interface: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *Reader = @alignCast(@fieldParentPtr("interface", interface));
        if (data[0].len != 0) return r.readInto(data[0]);
        const n = try r.readInto(interface.buffer[interface.end..]);
        interface.end += n;
        return 0;
    }
};
