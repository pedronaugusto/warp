//! Resumable zstd decoding. Input is assembled one block at a time;
//! decoded blocks live beside the retained history in the caller's window,
//! which they fill in laps: a block that does not fit after the history goes
//! to the window's front, and the last lap stays where it is, history until
//! the new one has covered a frame's window.
const Decompress = @This();
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const decode_ = @import("decode.zig");
const frame = @import("frame.zig");
const Decompressor = @import("Decompressor.zig");
const Dictionary = @import("Dictionary.zig");
const Diagnostic = @import("Diagnostic.zig");
const XxHash64 = @import("../checksum/xxhash.zig").XxHash64;

pub const Options = struct {
    dictionaries: []const *const Dictionary = &.{},
    frames: Decompressor.Frames = .all,
    verify_checksum: bool = true,
    format: frame.Format = .standard,
    /// The most the caller takes: all the frames' content together, from
    /// `init` or `reset` on. No match reaches back past the first byte, so
    /// `window` need hold no more history than this, however wide a window a
    /// frame declares. More is `OutputTooLarge`: at the header of a frame
    /// that states its size, else at the block that goes past it, and
    /// nothing of either is given. Null takes any.
    max_output: ?aegis.units.Bytes(u64) = null,
    diagnostic: ?*Diagnostic = null,
};
pub const Status = enum { need_input, output_full, frame_end, done };
pub const Step = struct { in_len: usize, out_len: usize, status: Status };
pub const Error = Decompressor.Error || error{
    /// The frames decode to more than `Options.max_output`.
    OutputTooLarge,
};

/// Where the stream is, kept and moved only by `Decompress`.
pub const Phase = enum { header, skip, block_header, payload, drain, checksum, frame_end, done };

/// What a unit read says comes next: a frame of a kind, another block,
/// the checksum or the frame's end after the last block, the last frame's
/// end or another frame, or a unit done.
const Event = enum { skippable, zstd, block, checksum, end, last, more, read };

const Machine = aegis.state.Machine(Phase, Event, .{ .initial = .header, .terminal = &.{.done}, .edges = &.{
    .{ .from = .header, .on = .skippable, .to = .skip },
    .{ .from = .header, .on = .zstd, .to = .block_header },
    .{ .from = .skip, .on = .read, .to = .header },
    .{ .from = .block_header, .on = .read, .to = .payload },
    .{ .from = .payload, .on = .read, .to = .drain },
    .{ .from = .drain, .on = .block, .to = .block_header },
    .{ .from = .drain, .on = .checksum, .to = .checksum },
    .{ .from = .drain, .on = .end, .to = .frame_end },
    .{ .from = .checksum, .on = .read, .to = .frame_end },
    .{ .from = .frame_end, .on = .last, .to = .done },
    .{ .from = .frame_end, .on = .more, .to = .header },
} });

options: Options,
window: []u8,
tables: decode_.Tables = undefined,
entropy: decode_.Entropy = .{},
dictionary: []const u8 = &.{},
buffer: [decode_.block_max]u8 = undefined,
have: usize = 0,
wanted: usize,
phase: Phase = .header,
header: frame.Header = undefined,
block: frame.Block = undefined,
offset: u64 = 0,
frame_at: u64 = 0,
block_at: u64 = 0,
skip: u32 = 0,
frames: u64 = 0,
produced: u64 = 0,
/// What the frames produced together, `max_output` at most where it is set.
total: aegis.units.Bytes(u64) = .fromRaw(0),
/// What this lap has written, from the window's front.
history: usize = 0,
/// Where the last lap ended, whose bytes come before this one's; null on a
/// frame's first lap, which only the dictionary comes before.
lap_end: ?usize = null,
pending: usize = 0,
pending_end: usize = 0,
hash: XxHash64 = .init(0),
failure: ?Error = null,

/// `window` holds the declared history, or `max_output` where that is less,
/// plus one regenerated block, as long as the frame's header allows
/// (`blockMax`). The history is moved at most once per window of
/// output, and never where `window` has room for a second block. The value may
/// move before the first call; keep it in place while decoding.
pub fn init(window: []u8, options: Options) Decompress {
    return .{ .window = window, .options = options, .wanted = if (options.format == .standard) 5 else 1 };
}

pub fn reset(s: *Decompress) void {
    s.* = init(s.window, s.options);
}

/// Consume and produce as much as possible. `.frame_end` leaves the next
/// frame unread; `.done` ends `frames = .one`. An empty input can drain
/// pending output, and never declares end of input.
pub fn decode(s: *Decompress, in: []const u8, out: []u8) Error!Step {
    if (s.failure) |err| return err;
    var ip: usize = 0;
    var op: usize = 0;
    while (true) switch (s.phase) {
        .done => return .{ .in_len = ip, .out_len = op, .status = .done },
        .drain => {
            // The block's output not handed out yet, inside the window.
            aegis.assert.invariant(s.pending <= s.pending_end, "s.pending <= s.pending_end");
            aegis.assert.invariant(s.pending_end <= s.window.len, "s.pending_end <= s.window.len");
            const left = s.window[s.pending..s.pending_end];
            const n = @min(out.len - op, left.len);
            @memcpy(out[op..][0..n], left[0..n]);
            s.pending += n;
            op += n;
            if (s.pending != s.pending_end) return .{ .in_len = ip, .out_len = op, .status = .output_full };
            if (!s.block.last) {
                s.next(.drain, .block, 3);
            } else if (s.header.checksum) {
                s.next(.drain, .checksum, 4);
            } else s.go(.drain, .end);
        },
        .frame_end => {
            if (s.header.content_size) |size| if (s.produced != size) return s.fail(error.InvalidStream, s.frame_at, .content_size);
            s.frames += 1;
            if (s.options.frames == .one) {
                s.go(.frame_end, .last);
                return .{ .in_len = ip, .out_len = op, .status = .done };
            }
            s.next(.frame_end, .more, if (s.options.format == .standard) 5 else 1);
            return .{ .in_len = ip, .out_len = op, .status = .frame_end };
        },
        .skip => {
            const n = @min(in.len - ip, s.skip);
            ip += n;
            s.offset += n;
            s.skip -= @intCast(n);
            if (s.skip == 0) s.next(.skip, .read, if (s.options.format == .standard) 5 else 1) else return .{ .in_len = ip, .out_len = op, .status = .need_input };
        },
        inline .header, .block_header, .payload, .checksum => |phase| {
            // A unit is gathered up to what it wants, no further.
            aegis.assert.invariant(s.have <= s.wanted, "s.have <= s.wanted");
            const n = @min(in.len - ip, s.wanted - s.have);
            @memcpy(s.buffer[s.have..][0..n], in[ip..][0..n]);
            s.have += n;
            ip += n;
            s.offset += n;
            if (s.have != s.wanted) return .{ .in_len = ip, .out_len = op, .status = .need_input };
            switch (phase) {
                .header => try s.readHeader(),
                .block_header => try s.readBlockHeader(),
                .payload => try s.readBlock(),
                .checksum => {
                    if (s.options.verify_checksum and std.mem.readInt(u32, s.buffer[0..4], .little) != @as(u32, @truncate(s.hash.final()))) return s.fail(error.ChecksumMismatch, s.offset - 4, .checksum);
                    s.go(.checksum, .read);
                },
                else => @compileError("the units gathered whole are a header, a block header, a payload and a checksum"),
            }
        },
    };
}

/// Declare end of input after draining output. Refuses every unfinished
/// frame, including a skippable frame or a partial checksum. With
/// `frames = .all` an input of no bytes at all is a finished one.
pub fn finish(s: *Decompress) Error!void {
    if (s.failure) |err| return err;
    if (s.phase == .done or (s.phase == .header and s.have == 0 and (s.frames != 0 or s.options.frames == .all))) return;
    return s.fail(error.Truncated, s.offset, .truncated);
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
fn fail(s: *Decompress, err: Error, at: u64, reason: Diagnostic.Reason) Error {
    s.failure = err;
    if (s.options.diagnostic) |d| d.* = .{ .offset = .fromRaw(at), .reason = reason };
    return err;
}

fn readHeader(s: *Decompress) Error!void {
    var fault: frame.Fault = undefined;
    const parsed = frame.parse(s.buffer[0..s.have], s.options.format, &fault) catch |err| {
        if (err == error.Truncated) {
            s.wanted = frame.startLen(s.buffer[0..s.have], s.options.format);
            return;
        }
        return s.fail(err, s.offset -| s.have +| fault.offset, if (s.frames > 0 and fault.reason == .bad_magic) .trailing_data else fault.reason);
    };
    switch (parsed) {
        .skippable => |h| {
            if (h.len > std.math.maxInt(u32) - 8) return s.fail(error.InvalidStream, s.offset - s.have, .bad_magic);
            s.skip = h.len;
            s.go(.header, .skippable);
        },
        .zstd => |h| {
            s.frame_at = s.offset - s.have;
            if (h.content_size) |size| if (s.pastMax(size)) return s.fail(error.OutputTooLarge, s.frame_at, .output_too_large);
            if (s.historyMax(h) > s.window.len or h.blockMax() > s.window.len - @as(usize, @intCast(s.historyMax(h)))) return s.fail(error.WindowTooLarge, s.frame_at, .window_too_large);
            var dictionary: ?*const Dictionary = null;
            if (h.dictionary_id == 0) {
                if (s.options.dictionaries.len != 0) dictionary = s.options.dictionaries[0];
            } else {
                for (s.options.dictionaries) |d| if (d.id == h.dictionary_id) {
                    dictionary = d;
                    break;
                };
                if (dictionary == null) return s.fail(error.DictionaryMismatch, s.frame_at, .dictionary_mismatch);
            }
            s.header = h;
            s.entropy = if (dictionary) |d| d.startEntropy() else .{};
            s.dictionary = if (dictionary) |d| d.content else &.{};
            s.history = 0;
            s.lap_end = null;
            s.produced = 0;
            s.hash = .init(0);
            s.next(.header, .zstd, 3);
        },
    }
}

fn readBlockHeader(s: *Decompress) Error!void {
    s.block_at = s.offset - 3;
    s.block = frame.blockHeader(s.buffer[0..3]) orelse return s.fail(error.InvalidStream, s.block_at, .bad_block_type);
    if (s.block.regenerated > s.header.blockMax()) return s.fail(error.InvalidStream, s.block_at, .block_too_large);
    s.next(.block_header, .read, s.block.size);
}

fn readBlock(s: *Decompress) Error!void {
    // Past the frame's window, no match reaches the dictionary.
    if (s.history > s.header.window_size) s.dictionary = &.{};
    const len: usize = switch (s.block.kind) {
        .raw, .rle => |kind| blk: {
            const n = s.block.regenerated;
            if (n > s.room()) s.startLap();
            // readBlockHeader refused a block that regenerates more than a block.
            aegis.assert.invariant(n <= s.room(), "n <= s.room()");
            const block = s.window[s.history..][0..n];
            // A raw block's payload is what it regenerates.
            if (kind == .raw) @memcpy(block, s.buffer[0..s.have]) else @memset(block, s.buffer[0]);
            break :blk n;
        },
        .compressed => blk: {
            // What a compressed block regenerates shows once it is decoded: one that does
            // not do in less than a block's room is decoded again in all of it, whose
            // answer stands. A table it reads is the last block's or its own, built again.
            if (s.room() < s.header.blockMax()) {
                var f = s.blockFrame();
                if (f.block(s.buffer[0..s.have], s.kept())) |n| {
                    s.entropy = f.entropy;
                    break :blk n;
                } else |_| s.startLap();
            }
            var f = s.blockFrame();
            const n = f.block(s.buffer[0..s.have], s.kept()) catch |err| {
                if (err == error.OutputTooSmall) return s.fail(error.InvalidStream, s.block_at, .block_too_large);
                return s.fail(err, s.block_at +| 3 +| f.fault.offset, f.fault.reason);
            };
            s.entropy = f.entropy;
            break :blk n;
        },
    };
    // A block writes inside its own part of the window.
    aegis.assert.invariant(len <= s.room(), "len <= s.room()");
    if (s.pastMax(len)) return s.fail(error.OutputTooLarge, s.block_at, .output_too_large);
    if (s.header.checksum and s.options.verify_checksum) s.hash.update(s.window[s.history..][0..len]);
    // What the frame produced, compared with its declared content size.
    s.produced = std.math.add(u64, s.produced, len) catch return s.fail(error.InvalidStream, s.frame_at, .content_size);
    s.total = s.total.add(.fromRaw(len)) catch return s.fail(error.InvalidStream, s.frame_at, .content_size);
    s.pending = s.history;
    s.history += len;
    s.pending_end = s.history;
    s.go(.payload, .read);
}

/// Where the next block goes: what the window has after the history, a
/// block's most at most.
fn room(s: *const Decompress) usize {
    // The history earlier blocks left, inside the window.
    aegis.assert.invariant(s.history <= s.window.len, "s.history <= s.window.len");
    return @min(s.header.blockMax(), s.window.len - s.history);
}

/// Whether `more` bytes after the frames so far are past `max_output`.
fn pastMax(s: *const Decompress, more: u64) bool {
    const most = s.options.max_output orelse return false;
    const all = s.total.add(.fromRaw(more)) catch return true;
    return all.compare(most) == .gt;
}

/// The most history a match of a frame with header `h` reaches: its window,
/// or all it may produce where that is less.
fn historyMax(s: *const Decompress, h: frame.Header) u64 {
    return if (s.options.max_output) |most| @min(h.window_size, most.raw()) else h.window_size;
}

/// The history kept for the frame. readHeader took the frame only with it
/// and one block inside the caller's window.
fn windowSize(s: *const Decompress) usize {
    return @intCast(s.historyMax(s.header));
}

/// What of this lap the frame's window keeps, at its end.
fn kept(s: *const Decompress) usize {
    return @min(s.history, s.windowSize());
}

/// Go on from the window's front, where the next block does not fit after
/// the history, and leave the history where it is. A match reaches back a
/// frame's window, so a lap uses up as much of the last one as it writes: a
/// block's room before the last lap's final window is a block's room at every
/// step of this one. A lap that ended short of that room has its final window
/// moved to the window's end first.
fn startLap(s: *Decompress) void {
    const keep = s.windowSize();
    // A block did not fit, and one fits after a frame's window.
    aegis.assert.invariant(keep <= s.history, "keep <= s.history");
    aegis.assert.invariant(s.history <= s.window.len, "s.history <= s.window.len");
    var end = s.history;
    if (end - keep < s.header.blockMax()) {
        end = s.window.len;
        @memmove(s.window[end - keep .. end], s.window[s.history - keep .. s.history]);
    }
    aegis.assert.invariant(end - keep >= s.header.blockMax(), "end - keep >= s.header.blockMax()");
    s.lap_end = end;
    s.history = 0;
}

/// The next block's part of the frame: the history kept, then its room, and
/// before them what the frame's window still holds of the last lap, or the
/// dictionary.
fn blockFrame(s: *Decompress) decode_.Frame {
    const keep = s.kept();
    const before: []const u8 = if (s.lap_end) |end| s.window[end - (s.windowSize() - keep) .. end] else s.dictionary;
    return .{ .tables = &s.tables, .entropy = s.entropy, .out = s.window[s.history - keep .. s.history + s.room()], .start = 0, .dict = before, .block_max = s.header.blockMax() };
}

/// A reader over the same resumable decoder. `buffer` reserves 4 KiB for
/// reader buffering, then the frame's window and one decoded block.
pub const Reader = struct {
    interface: Io.Reader,
    input: *Io.Reader,
    state: Decompress,
    failure: ?Error = null,

    pub fn init(input: *Io.Reader, buffer: []u8, options: Options) Reader {
        const n = @min(buffer.len, 4096);
        return .{ .interface = .{ .vtable = &.{ .stream = stream, .readVec = readVec }, .buffer = buffer[0..n], .seek = 0, .end = 0 }, .input = input, .state = Decompress.init(buffer[n..], options) };
    }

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
            if (step.status == .done) return error.EndOfStream;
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
