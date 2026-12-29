//! Resumable LZ4 frame decoding: input and output in pieces of any size.
//! A block is decoded once its stored bytes are all in hand, straight from
//! the input when one call holds them. It lands in the caller's window,
//! after the 64 KiB of history linked blocks reach into; one no later block
//! reaches into lands in the output itself, when that has room for the
//! frame's largest block.
const Decompress = @This();

const std = @import("std");
const aegis = @import("aegis");
const adjacent = @import("../adjacent.zig");
const Io = std.Io;
const block = @import("block.zig");
const frame = @import("frame.zig");
const decompress_ = @import("frames.zig");
const Diagnostic = @import("Diagnostic.zig");
const XxHash32 = @import("../checksum/xxhash.zig").XxHash32;

pub const Options = struct {
    frames: decompress_.Frames = .all,
    verify_checksum: bool = true,
    /// What frames that name a dictionary refer back into; the last 64 KiB
    /// count. Borrowed.
    dictionary: []const u8 = &.{},
    dictionary_id: ?u32 = null,
    /// The largest block maximum accepted; it sizes the window. 8 MiB or
    /// more admits legacy frames.
    max_block_size: aegis.units.Bytes(usize) = .literal("4MiB"),
    diagnostic: ?*Diagnostic = null,
};

pub const Status = enum {
    /// Every input byte is taken and the frames go on: more input.
    need_input,
    /// The output is full and the frames go on.
    output_full,
    /// A frame ended and another may follow: the input is complete here if
    /// it ends here.
    frame_end,
    /// The frame asked for ended (`frames = .one`); input after it is not
    /// taken.
    done,
};

pub const Step = struct { in_len: usize, out_len: usize, status: Status };
pub const Error = decompress_.Error;

const history_len = 65536;

/// The bytes of window `init` needs for blocks of at most `max_block_size`:
/// the history, one decoded block, one stored block and its checksum (or
/// a legacy block, the larger, from 8 MiB).
pub fn memory(max_block_size: aegis.units.Bytes(usize)) usize {
    const b = windowBlock(max_block_size);
    return history_len + b + stageLen(b);
}

/// The longest block the window holds: no block is longer than a legacy
/// one, so a larger maximum needs no more.
fn windowBlock(max_block_size: aegis.units.Bytes(usize)) usize {
    const legacy: aegis.units.Bytes(usize) = .fromRaw(frame.legacy_block_len);
    return (if (max_block_size.compare(legacy) == .gt) legacy else max_block_size).raw();
}

pub const InitError = error{
    /// The buffer is shorter than `memory(options.max_block_size)`.
    BufferTooSmall,
};

/// The longest unit gathered: a stored block and its checksum, or, where
/// blocks are shorter than any frame's, a frame's header.
fn stageLen(b: usize) usize {
    return if (b >= frame.legacy_block_len) @max(b + 4, frame.legacy_block_max) else @max(b + 4, frame.max_header_len);
}

/// Where the stream is, kept and moved only by `Decompress`.
pub const Phase = enum { header, skip, block_header, payload, drain, checksum, legacy_header, legacy_payload, done };

/// What a unit read says comes next: a frame of a kind, a block, the end
/// mark with a checksum after it, the last frame's end or another frame, a
/// unit done, or a block given whole to the output.
const Event = enum { skippable, legacy, standard, block, checksum, last, more, read, given };

const Machine = aegis.state.Machine(Phase, Event, .{ .initial = .header, .terminal = &.{.done}, .edges = &.{
    .{ .from = .header, .on = .skippable, .to = .skip },
    .{ .from = .header, .on = .legacy, .to = .legacy_header },
    .{ .from = .header, .on = .standard, .to = .block_header },
    .{ .from = .skip, .on = .read, .to = .header },
    .{ .from = .block_header, .on = .block, .to = .payload },
    .{ .from = .block_header, .on = .checksum, .to = .checksum },
    .{ .from = .block_header, .on = .last, .to = .done },
    .{ .from = .block_header, .on = .more, .to = .header },
    .{ .from = .payload, .on = .read, .to = .drain },
    .{ .from = .payload, .on = .given, .to = .block_header },
    .{ .from = .drain, .on = .standard, .to = .block_header },
    .{ .from = .drain, .on = .legacy, .to = .legacy_header },
    .{ .from = .checksum, .on = .last, .to = .done },
    .{ .from = .checksum, .on = .more, .to = .header },
    .{ .from = .legacy_header, .on = .block, .to = .legacy_payload },
    .{ .from = .legacy_header, .on = .last, .to = .done },
    .{ .from = .legacy_header, .on = .more, .to = .header },
    .{ .from = .legacy_payload, .on = .read, .to = .drain },
    .{ .from = .legacy_payload, .on = .given, .to = .legacy_header },
} });

options: Options,
/// Private: the history and decoded block, then the stored block's staging.
window: []u8,
stage: []u8,
phase: Phase = .header,
/// Private: bytes gathered for the current unit, and how many it needs.
have: usize = 0,
wanted: usize = 4,
header: frame.Header = .{},
block_header: frame.BlockHeader = .{ .len = 0, .uncompressed = false },
/// Private: the input taken so far, where the frame and block started.
offset: u64 = 0,
frame_at: u64 = 0,
block_at: u64 = 0,
skip: u64 = 0,
frames: u64 = 0,
/// Private: a skippable frame was read whole.
skipped: bool = false,
produced: u64 = 0,
/// Private: the window's history before `pending`, and the decoded bytes
/// still to hand out.
history: usize = 0,
pending: usize = 0,
pending_end: usize = 0,
/// Private: the dictionary while the frame's output is shorter than a
/// window.
dictionary: []const u8 = &.{},
hash: XxHash32 = .init(0),
/// Private: the frame being read is a legacy one.
header_is_legacy: bool = false,
failure: ?Error = null,

/// A decoder in `buffer`, refused when shorter than
/// `memory(options.max_block_size)`. The value may move before the first
/// call; keep it in place while decoding.
pub fn init(buffer: []u8, options: Options) InitError!Decompress {
    if (buffer.len < memory(options.max_block_size)) return error.BufferTooSmall;
    const b = windowBlock(options.max_block_size);
    return .{ .options = options, .window = buffer[0 .. history_len + b], .stage = buffer[history_len + b ..][0..stageLen(b)] };
}

pub fn reset(s: *Decompress) void {
    const buffer = adjacent.joined(s.window, s.stage) orelse aegis.assert.never("init cuts the window and the stage end to end from one buffer");
    s.* = init(buffer, s.options) catch aegis.assert.never("init took this buffer and these options once");
}

/// Take input and give output as far as each allows. Bytes of `out` past
/// `out_len` stay as they were; after an error all of them are scratch.
pub fn decode(s: *Decompress, in: []const u8, out: []u8) Error!Step {
    if (s.failure) |err| return err;
    var ip: usize = 0;
    var op: usize = 0;
    while (true) switch (s.phase) {
        .done => return .{ .in_len = ip, .out_len = op, .status = .done },
        .drain => {
            const n = @min(out.len - op, s.pending_end - s.pending);
            @memcpy(out[op..][0..n], s.window[s.pending..][0..n]);
            s.pending += n;
            op += n;
            if (s.pending != s.pending_end) return .{ .in_len = ip, .out_len = op, .status = .output_full };
            if (s.header_is_legacy) s.next(.drain, .legacy, 4) else s.next(.drain, .standard, 4);
        },
        .skip => {
            const n: usize = @intCast(@min(in.len - ip, s.skip));
            ip += n;
            s.offset +|= n;
            s.skip -= n;
            if (s.skip != 0) return .{ .in_len = ip, .out_len = op, .status = .need_input };
            s.skipped = true;
            s.next(.skip, .read, 4);
        },
        .payload => {
            // The whole stored block in this call's input: decoded from it.
            const avail = in.len - ip;
            if (s.have == 0 and avail >= s.wanted) {
                const data = in[ip..][0..@min(avail, s.wanted)];
                ip += s.wanted;
                s.offset +|= s.wanted;
                op += try s.readBlock(data, out[op..]);
                continue;
            }
            const n = @min(in.len - ip, s.lacking());
            @memcpy(s.stage[s.have..][0..n], in[ip..][0..n]);
            s.have += n;
            ip += n;
            s.offset +|= n;
            if (s.have != s.wanted) return .{ .in_len = ip, .out_len = op, .status = .need_input };
            op += try s.readBlock(s.stage[0..s.have], out[op..]);
        },
        .legacy_payload => {
            const avail = in.len - ip;
            if (s.have == 0 and avail >= s.wanted) {
                const data = in[ip..][0..@min(avail, s.wanted)];
                ip += s.wanted;
                s.offset +|= s.wanted;
                op += try s.readLegacyBlock(data, out[op..]);
                continue;
            }
            const n = @min(in.len - ip, s.lacking());
            @memcpy(s.stage[s.have..][0..n], in[ip..][0..n]);
            s.have += n;
            ip += n;
            s.offset +|= n;
            if (s.have != s.wanted) return .{ .in_len = ip, .out_len = op, .status = .need_input };
            op += try s.readLegacyBlock(s.stage[0..s.have], out[op..]);
        },
        inline .header, .block_header, .checksum, .legacy_header => |phase| {
            // A legacy frame ends where the input does, or at a frame.
            if (s.phase == .legacy_header and s.have == 0 and ip == in.len)
                return .{ .in_len = ip, .out_len = op, .status = .need_input };
            const n = @min(in.len - ip, s.lacking());
            @memcpy(s.stage[s.have..][0..n], in[ip..][0..n]);
            s.have += n;
            ip += n;
            s.offset +|= n;
            if (s.have != s.wanted) return .{ .in_len = ip, .out_len = op, .status = .need_input };
            switch (phase) {
                .header => {
                    if (try s.readHeader()) |status| return .{ .in_len = ip, .out_len = op, .status = status };
                },
                .block_header => {
                    if (try s.readBlockHeader()) |status| return .{ .in_len = ip, .out_len = op, .status = status };
                },
                .checksum => {
                    const want = std.mem.readInt(u32, s.stage[0..4], .little);
                    if (s.options.verify_checksum and s.hash.final() != want) return s.fail(error.ChecksumMismatch, s.offset -| 4, .content_checksum);
                    return .{ .in_len = ip, .out_len = op, .status = s.endFrame(.checksum) };
                },
                .legacy_header => {
                    const len = std.mem.readInt(u32, s.stage[0..4], .little);
                    if (len <= frame.legacy_block_max) {
                        s.block_at = s.offset -| 4;
                        s.next(.legacy_header, .block, len);
                        continue;
                    }
                    // Past the largest block: the next frame's magic, and
                    // the legacy frame's end.
                    s.header_is_legacy = false;
                    const status = s.endFrame(.legacy_header);
                    if (status == .done) {
                        // Left unread, as much of it as this call gave.
                        // `n` was taken above, in this call.
                        aegis.assert.invariant(n <= ip, "n <= ip");
                        ip -= n;
                        s.offset -|= n;
                    } else {
                        // The next header's first four bytes.
                        s.have = 4;
                    }
                    return .{ .in_len = ip, .out_len = op, .status = status };
                },
                else => @compileError("the units gathered whole are a header, a block header, a checksum and a legacy header"),
            }
        },
    };
}

/// Declare the end of input after the output is drained: refuses a frame
/// that has not ended, a skippable frame cut short included. Skippable
/// frames alone are a complete input, as they are for `decompress`.
pub fn finish(s: *Decompress) Error!void {
    if (s.failure) |err| return err;
    // Four bytes read as a legacy frame's next block, and the start of a header instead: a
    // legacy frame's magic is one whole.
    if (s.phase == .header and s.have == 4 and s.wanted == 4) _ = try s.readHeader();
    switch (s.phase) {
        .done => return,
        .header => {
            if (s.have == 0 and (s.frames != 0 or s.skipped)) return;
            // Bytes after a frame that end before a magic does.
            if (s.have < 4 and s.frames != 0 and frame.after(s.stage[0..s.have]) == .trailing) return s.fail(error.InvalidStream, s.offset -| s.have, .trailing_data);
        },
        // A legacy frame ends with the input.
        .legacy_header => if (s.have == 0) {
            s.header_is_legacy = false;
            _ = s.endFrame(.legacy_header);
            return;
        },
        else => {},
    }
    return s.fail(error.Truncated, s.offset, .truncated);
}

/// The one place the phase changes: along a declared edge.
fn go(s: *Decompress, comptime from: Phase, comptime on: Event) void {
    aegis.assert.invariant(s.phase == from, "the phase is the edge's from");
    s.phase = comptime Machine.after(from, on);
}

/// The bytes the unit still lacks.
fn lacking(s: *const Decompress) usize {
    aegis.assert.invariant(s.have <= s.wanted, "s.have <= s.wanted");
    return s.wanted - s.have;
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

/// A frame ended in `from`: the next, or done.
fn endFrame(s: *Decompress, comptime from: Phase) Status {
    s.frames += 1;
    if (s.options.frames == .one) {
        s.go(from, .last);
        return .done;
    }
    s.next(from, .more, 4);
    return .frame_end;
}

/// The header gathered so far: complete, or asking for more of itself.
fn readHeader(s: *Decompress) Error!?Status {
    const at = s.offset -| s.have;
    if (s.have == 4 and s.frames > 0 and !frame.startsFrame(s.stage[0..4])) return s.fail(error.InvalidStream, at, .trailing_data);
    var diagnostic: Diagnostic = .{};
    const parsed = frame.parse(s.stage[0..s.have], &diagnostic, at) catch |err| switch (err) {
        error.Truncated => {
            // More of the header: its length is known from its flags.
            s.wanted = if (s.have < 7) (if (std.mem.readInt(u32, s.stage[0..4], .little) & 0xFFFF_FFF0 == frame.skippable_magic) @as(usize, 8) else 7) else headerLen(s.stage[4]);
            if (s.wanted <= s.have) return s.fail(error.InvalidStream, at, .bad_magic);
            return null;
        },
        error.InvalidStream => return s.fail(error.InvalidStream, diagnostic.offset.raw(), diagnostic.reason),
    };
    switch (parsed) {
        .skippable => |k| {
            s.skip = k.len;
            s.go(.header, .skippable);
        },
        .legacy => {
            // Its blocks need a window of 8 MiB.
            if (s.window.len - history_len < frame.legacy_block_len) return s.fail(error.InvalidStream, at, .block_too_large);
            s.frame_at = at;
            s.header_is_legacy = true;
            s.history = 0;
            s.next(.header, .legacy, 4);
        },
        .standard => |f| {
            const h = f.header;
            s.frame_at = at;
            if (h.dictionary_id) |id| {
                if (s.options.dictionary.len == 0) return s.fail(error.DictionaryMismatch, at, .dictionary_mismatch);
                if (s.options.dictionary_id) |want| if (want != id) return s.fail(error.DictionaryMismatch, at, .dictionary_mismatch);
            }
            if (aegis.units.Bytes(usize).fromRaw(h.block_size.bytes()).compare(s.options.max_block_size) == .gt) return s.fail(error.InvalidStream, at, .block_too_large);
            s.header = h;
            s.dictionary = s.options.dictionary[s.options.dictionary.len -| block.max_offset..];
            s.history = 0;
            s.produced = 0;
            s.hash = .init(0);
            s.next(.header, .standard, 4);
        },
    }
    return null;
}

/// A descriptor's length from its FLG byte.
fn headerLen(flg: u8) usize {
    return 4 + 2 + @as(usize, if (flg & (1 << 3) != 0) 8 else 0) + @as(usize, if (flg & 1 != 0) 4 else 0) + 1;
}

fn readBlockHeader(s: *Decompress) Error!?Status {
    const head = s.stage[0..4];
    if (frame.BlockHeader.isEnd(head)) {
        if (s.header.content_size) |n| if (n != s.produced) return s.fail(error.InvalidStream, s.frame_at, .content_size);
        if (s.header.content_checksum) {
            s.next(.block_header, .checksum, 4);
            return null;
        }
        return s.endFrame(.block_header);
    }
    s.block_at = s.offset -| 4;
    s.block_header = frame.BlockHeader.read(head);
    if (s.block_header.len > s.header.block_size.bytes()) return s.fail(error.InvalidStream, s.block_at, .block_too_large);
    s.next(.block_header, .block, @as(usize, s.block_header.len) + @as(usize, if (s.header.block_checksum) 4 else 0));
    return null;
}

/// Where the next decoded block goes: after the history it may reach
/// into, the window moved down when a block would not fit after it.
fn place(s: *Decompress, block_max: usize, linked: bool) usize {
    if (!linked) return 0;
    if (s.window.len - s.history < block_max) {
        const keep = @min(s.history, history_len);
        @memmove(s.window[0..keep], s.window[s.history - keep ..][0..keep]);
        s.history = keep;
        // A whole window of output: the dictionary is out of reach.
        if (keep == history_len) s.dictionary = &.{};
    }
    return s.history;
}

/// The block `stored`, given whole to `out` or left in the window to hand
/// out; the bytes of `out` it took.
fn readBlock(s: *Decompress, stored: []const u8, out: []u8) Error!usize {
    const bh = s.block_header;
    const data = stored[0..bh.len];
    if (s.header.block_checksum and s.options.verify_checksum) {
        const want = std.mem.readInt(u32, stored[bh.len..][0..4], .little);
        if (XxHash32.hash(0, data) != want) return s.fail(error.ChecksumMismatch, s.block_at, .block_checksum);
    }
    const block_max = s.header.block_size.bytes();
    const linked = !s.header.independent;
    // No later block reaches into it: the output will do.
    if (!linked and out.len >= block_max and adjacent.apart(stored, out[0..block_max])) {
        const written = try s.unpack(data, out[0..block_max], 0, bh.uncompressed, .output);
        if (s.header.content_checksum and s.options.verify_checksum) s.hash.update(written);
        s.next(.payload, .given, 4);
        return written.len;
    }
    const at = s.place(block_max, linked);
    // `place` leaves a block's room after `at`.
    aegis.assert.invariant(at <= s.window.len, "at <= s.window.len");
    aegis.assert.invariant(block_max <= s.window.len - at, "block_max <= s.window.len - at");
    const written = try s.unpack(data, s.window[0 .. at + block_max], at, bh.uncompressed, .window);
    if (s.header.content_checksum and s.options.verify_checksum) s.hash.update(written);
    s.pending = at;
    s.pending_end = at + written.len;
    if (linked) s.history = s.pending_end;
    s.go(.payload, .read);
    return 0;
}

/// As `readBlock`, for a legacy frame's block.
fn readLegacyBlock(s: *Decompress, data: []const u8, out: []u8) Error!usize {
    if (out.len >= frame.legacy_block_len and adjacent.apart(data, out[0..frame.legacy_block_len])) {
        const written = try s.unpack(data, out[0..frame.legacy_block_len], 0, false, .output);
        s.next(.legacy_payload, .given, 4);
        return written.len;
    }
    const written = try s.unpack(data, s.window[0..frame.legacy_block_len], 0, false, .window);
    s.pending = 0;
    s.pending_end = written.len;
    s.go(.legacy_payload, .read);
    return 0;
}

/// Decode `data`, or copy it where it is stored as it is, into `to[at..]`,
/// which ends where the frame's largest block would: the bytes written.
/// Matches reach back through `to` and then into a frame's dictionary. In
/// the caller's output nothing is written past the block.
fn unpack(s: *Decompress, data: []const u8, to: []u8, at: usize, uncompressed: bool, into: enum { output, window }) Error![]const u8 {
    if (uncompressed) {
        // A block's header is refused where it says more than the largest.
        const written = to[at..][0..data.len];
        @memcpy(written, data);
        s.produced += written.len;
        return written;
    }
    const r = block.decode(data, to, at, .{
        .history = if (s.header_is_legacy) &.{} else s.dictionary,
        .exact = into == .output,
        .diagnostic = s.options.diagnostic,
        .in_base = s.block_at +| 4,
    }) catch |err| switch (err) {
        error.OutputTooSmall => return s.fail(error.InvalidStream, s.block_at, .block_too_large),
        else => |e| {
            s.failure = e;
            return e;
        },
    };
    s.produced += r.written.len;
    return r.written;
}

/// A `std.Io.Reader` over the same resumable decoder. `buffer` reserves 4
/// KiB for the reader's own buffering, then `memory(max_block_size)`.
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
        // The writer is asked only once something is there for it.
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
