//! Resumable `.xz` encoding: one stream from input in pieces of any size,
//! the filters applied forward through a pipe, LZMA2 from the resumable
//! LZMA encoder, the check over the input as it comes.
//!
//! Without `block_size` the stream is one block whose header names no
//! sizes, as `xz` writes alone, and its LZMA2 goes straight to the
//! caller's output. With it, each block of that much input is staged
//! whole, so its header names both sizes (as `xz -T` writes) and the
//! parallel decoders split the stream. `flush` ends a block either way.

const Compress = @This();

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const format = @import("format.zig");
const compress_writer = @import("../compress_writer.zig");
const grow = @import("../grow.zig");
const filter_ = @import("filter.zig");
const Lzma = @import("../lzma/Compressor.zig");
const LzmaCompress = @import("../lzma/Compress.zig");
const Whole = @import("Compressor.zig");
const Crc32 = @import("../checksum/crc32.zig").Crc32;

pub const Check = format.Check;
pub const Filter = filter_.Filter;

pub const Options = struct {
    lzma: Lzma.Options = .preset(6, false),
    check: Check = .crc64,
    /// At most three filters before LZMA2, applied in order.
    filters: []const Filter = &.{},
    /// Input per block, each staged so its header names its sizes; null:
    /// one block, its header without sizes.
    block_size: ?u64 = null,
    /// The input's size, checked by `finish`.
    pledged_size: ?aegis.units.Bytes(u64) = null,

    fn pledged(o: Options) ?u64 {
        return if (o.pledged_size) |n| n.raw() else null;
    }

    pub fn valid(o: Options) bool {
        const whole: Whole.Options = .{ .lzma = o.lzma, .check = o.check, .filters = o.filters, .block_size = o.block_size };
        return whole.valid();
    }
};

pub const Step = struct { in_len: usize, out_len: usize };
pub const Drain = struct { out_len: usize, done: bool };
pub const InitError = Allocator.Error || error{InvalidOptions};
pub const Error = Allocator.Error || error{
    /// `finish` saw another input size than pledged.
    SizeMismatch,
    /// Another block's record would take the stream's index past the 16 GiB its footer can
    /// name: more blocks than one xz stream holds, which a larger `block_size` avoids. The
    /// stream fails.
    LimitExceeded,
    /// The stream is finished, or failed.
    Finished,
};

/// Where the stream is, kept and moved only by `Compress`.
pub const Phase = enum { header, idle, block, closing, ending, done, failed };
/// `start`: the stream header is out. `open`: a block begins. `close`: its
/// input ends. `closed`: its last bytes are queued. `end`: the input ends
/// between blocks. `out`: the index and footer are out. `fail`: the
/// pledged size was not met. `reset`: another stream begins.
const Event = enum { start, open, close, closed, end, out, fail, reset };
const Machine = aegis.state.Machine(Phase, Event, .{ .initial = .header, .terminal = &.{}, .edges = &.{
    .{ .from = .header, .on = .reset, .to = .header },
    .{ .from = .idle, .on = .reset, .to = .header },
    .{ .from = .block, .on = .reset, .to = .header },
    .{ .from = .closing, .on = .reset, .to = .header },
    .{ .from = .ending, .on = .reset, .to = .header },
    .{ .from = .done, .on = .reset, .to = .header },
    .{ .from = .failed, .on = .reset, .to = .header },
    .{ .from = .header, .on = .start, .to = .idle },
    .{ .from = .idle, .on = .open, .to = .block },
    .{ .from = .block, .on = .close, .to = .closing },
    .{ .from = .closing, .on = .closed, .to = .idle },
    .{ .from = .idle, .on = .end, .to = .ending },
    .{ .from = .ending, .on = .out, .to = .done },
    .{ .from = .header, .on = .fail, .to = .failed },
    .{ .from = .idle, .on = .fail, .to = .failed },
    .{ .from = .block, .on = .fail, .to = .failed },
    .{ .from = .closing, .on = .fail, .to = .failed },
} });

const pipe_len = 1 << 16;

options: Options,
lzma: LzmaCompress,
gpa: Allocator,
phase: Phase = .header,
hasher: format.Hasher,
/// The filters' pipe: input not yet given to LZMA2, converted by each
/// filter up to its count.
pipe: []u8 = &.{},
fill: usize = 0,
converted: [3]usize = @splat(0),
states: [3]filter_.State = undefined,
/// The current block: input taken, LZMA2 out, its header's length.
block_in: u64 = 0,
block_out: u64 = 0,
header_len: usize = 0,
/// A block's LZMA2, staged for its header (with `block_size`).
staged: []u8 = &.{},
/// The index's records so far, encoded, at most `max_record_bytes`; and their count.
records: aegis.bounded.Buffer(u8),
count: u64 = 0,
total: u64 = 0,
/// Bytes queued for the caller: up to three pieces, in order.
pieces: [3][]const u8 = @splat(&.{}),
small: [96]u8 = undefined,
/// The index and footer, made by `end`.
tail: []u8 = &.{},

/// The most bytes of records an index holds beside its indicator, count, padding and CRC-32,
/// within the 16 GiB a footer names.
const max_record_bytes: usize = @intCast(@min(format.max_index_len - 18, std.math.maxInt(usize)));
/// The most bytes one block's record takes: two variable-length integers.
const record_max = 2 * 10;

pub fn init(gpa: Allocator, options: Options) InitError!Compress {
    if (!options.valid()) return error.InvalidOptions;
    var s: Compress = .{
        .options = options,
        .lzma = try .init(gpa, .{ .lzma = options.lzma }),
        .gpa = gpa,
        .hasher = .init(options.check),
        .records = undefined,
    };
    errdefer s.lzma.deinit();
    s.records = aegis.bounded.Buffer(u8).initAllocated(gpa, 0, max_record_bytes) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.CapacityExceeded => aegis.assert.never("max_record_bytes fits the address space"),
    };
    errdefer s.records.deinit(grow.keep(u8));
    if (options.filters.len != 0) s.pipe = try gpa.alloc(u8, pipe_len);
    errdefer gpa.free(s.pipe);
    if (options.block_size) |b| {
        // A block past the address space has no memory to be staged in.
        const len = std.math.cast(usize, b) orelse return error.OutOfMemory;
        s.staged = try gpa.alloc(u8, Lzma.bound(.lzma2, len));
    }
    return s;
}

pub fn deinit(s: *Compress) void {
    s.lzma.deinit();
    s.gpa.free(s.pipe);
    s.gpa.free(s.staged);
    s.records.deinit(grow.keep(u8));
    s.gpa.free(s.tail);
    s.* = undefined;
}

/// Start another stream with the same options, keeping the memory.
pub fn reset(s: *Compress) void {
    s.lzma.reset();
    s.records.clear(grow.keep(u8));
    s.count = 0;
    s.total = 0;
    s.pieces = @splat(&.{});
    switch (s.phase) {
        inline else => |p| s.go(p, .reset),
    }
}

fn go(s: *Compress, comptime from: Phase, comptime on: Event) void {
    aegis.assert.invariant(s.phase == from, "the phase is the edge's from");
    s.phase = comptime Machine.after(from, on);
}

/// Take input and give output as far as each allows. An `OutOfMemory` took
/// and gave nothing: the call may be made again.
pub fn write(s: *Compress, in: []const u8, out: []u8) Error!Step {
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        op += s.drain(out[op..]);
        if (s.queued()) break;
        switch (s.phase) {
            .header => s.start(),
            .idle => {
                if (ip == in.len) break;
                s.open() catch |err| switch (err) {
                    // What this call has done is told first; the next says it.
                    error.OutOfMemory => if (ip != 0 or op != 0) break else return err,
                    else => return err,
                };
            },
            .block => {
                if (s.options.block_size) |b| if (s.block_in == b) {
                    s.go(.block, .close);
                    continue;
                };
                const room: u64 = if (s.options.block_size) |b| b - s.block_in else std.math.maxInt(u64);
                const part = in[ip..][0..@intCast(@min(in.len - ip, room))];
                const step = try s.feed(part, out, &op);
                ip += step.in_len;
                if (step.in_len == 0 and step.out_len == 0) break;
            },
            .closing => if (!try s.close(out, &op)) break,
            .ending, .done, .failed => return error.Finished,
        }
    }
    return .{ .in_len = ip, .out_len = op };
}

/// End the current block, so what is out decodes to every byte taken.
/// Call until `done`.
pub fn flush(s: *Compress, out: []u8) Error!Drain {
    var op: usize = 0;
    while (true) {
        op += s.drain(out[op..]);
        if (s.queued()) return .{ .out_len = op, .done = false };
        switch (s.phase) {
            .header => s.start(),
            .idle => return .{ .out_len = op, .done = true },
            .block => s.go(.block, .close),
            .closing => if (!try s.close(out, &op)) return .{ .out_len = op, .done = false },
            .ending, .done, .failed => return error.Finished,
        }
    }
}

/// End the stream, checking the pledged size. Call until `done`. An
/// `OutOfMemory` gave nothing: the call may be made again.
pub fn finish(s: *Compress, out: []u8) Error!Drain {
    if (s.options.pledged()) |n| if (n != s.total) switch (s.phase) {
        inline .header, .idle, .block, .closing => |p| {
            s.go(p, .fail);
            return error.SizeMismatch;
        },
        else => {},
    };
    var op: usize = 0;
    while (true) {
        op += s.drain(out[op..]);
        if (s.queued()) return .{ .out_len = op, .done = false };
        switch (s.phase) {
            .header => s.start(),
            .block => s.go(.block, .close),
            .closing => if (!try s.close(out, &op)) return .{ .out_len = op, .done = false },
            .idle => s.end() catch |err| switch (err) {
                error.OutOfMemory => if (op != 0) return .{ .out_len = op, .done = false } else return err,
                else => return err,
            },
            .ending => s.go(.ending, .out),
            .done => return .{ .out_len = op, .done = true },
            .failed => return error.SizeMismatch,
        }
    }
}

fn queued(s: *const Compress) bool {
    for (s.pieces) |p| if (p.len != 0) return true;
    return false;
}

fn drain(s: *Compress, out: []u8) usize {
    var op: usize = 0;
    for (&s.pieces) |*p| {
        const n = @min(out.len - op, p.len);
        @memcpy(out[op..][0..n], p.*[0..n]);
        p.* = p.*[n..];
        op += n;
    }
    return op;
}

fn start(s: *Compress) void {
    format.writeStreamHeader(s.small[0..format.header_len], s.options.check);
    s.pieces[0] = s.small[0..format.header_len];
    s.go(.header, .start);
}

fn spec(s: *const Compress, compressed: ?u64, uncompressed: ?u64) format.BlockSpec {
    return .{ .compressed = compressed, .uncompressed = uncompressed, .filters = s.options.filters, .dictionary = s.options.lzma.dictionary };
}

/// A block begins, room made first for its record: past the index's limit the stream fails.
fn open(s: *Compress) Error!void {
    grow.room(u8, &s.records, max_record_bytes, record_max) catch |err| {
        if (err == error.LimitExceeded) s.go(.idle, .fail);
        return err;
    };
    s.block_in = 0;
    s.block_out = 0;
    s.hasher = .init(s.options.check);
    s.fill = 0;
    s.converted = @splat(0);
    for (s.options.filters, 0..) |f, i| s.states[i] = .init(f);
    if (s.options.block_size == null) {
        const open_spec = s.spec(null, null);
        s.header_len = format.blockHeaderLen(open_spec);
        format.writeBlockHeader(&s.small, open_spec);
        s.pieces[0] = s.small[0..s.header_len];
    }
    s.go(.idle, .open);
}

/// Where LZMA2 goes: the caller's output, or the block's stage.
fn dest(s: *Compress, out: []u8, op: usize) []u8 {
    return if (s.options.block_size == null) out[op..] else s.staged[@intCast(s.block_out)..];
}

/// Input into the block: through the filters' pipe, or straight to LZMA2.
fn feed(s: *Compress, part: []const u8, out: []u8, op: *usize) Error!Step {
    if (s.options.filters.len == 0) {
        const step = s.lzma.write(part, s.dest(out, op.*)) catch aegis.assert.never("the block's LZMA2 is active until close finishes it");
        s.hasher.update(part[0..step.in_len]);
        s.taken(step.in_len, step.out_len, op);
        return .{ .in_len = step.in_len, .out_len = step.out_len };
    }
    const n = @min(part.len, s.pipe.len - s.fill);
    @memcpy(s.pipe[s.fill..][0..n], part[0..n]);
    s.hasher.update(part[0..n]);
    s.fill += n;
    s.taken(n, 0, op);
    s.convert(false);
    const out_len = s.pass(out, op);
    return .{ .in_len = n, .out_len = out_len };
}

fn taken(s: *Compress, in_len: usize, out_len: usize, op: *usize) void {
    s.block_in += in_len;
    s.total += in_len;
    s.block_out += out_len;
    if (s.options.block_size == null) op.* += out_len;
}

/// The pipe's bytes every filter is done with, given to LZMA2; its output.
fn pass(s: *Compress, out: []u8, op: *usize) usize {
    const ready = s.converted[s.options.filters.len - 1];
    const step = s.lzma.write(s.pipe[0..ready], s.dest(out, op.*)) catch aegis.assert.never("the block's LZMA2 is active until close finishes it");
    s.block_out += step.out_len;
    if (s.options.block_size == null) op.* += step.out_len;
    const n = step.in_len;
    @memmove(s.pipe[0 .. s.fill - n], s.pipe[n..s.fill]);
    s.fill -= n;
    for (s.converted[0..s.options.filters.len]) |*c| c.* -= n;
    return step.out_len;
}

/// Each filter forward over what the one before it is done with; at the
/// block's end, the tails they leave pass as they are.
fn convert(s: *Compress, ended: bool) void {
    for (s.options.filters, 0..) |f, i| {
        const avail = if (i == 0) s.fill else s.converted[i - 1];
        s.converted[i] += filter_.run(f, &s.states[i], s.pipe[s.converted[i]..avail], true);
        const before_done = i == 0 or s.converted[i - 1] == s.fill;
        if (ended and before_done) s.converted[i] = avail;
    }
}

/// The block's end: the pipe given to LZMA2, LZMA2 finished, then its
/// header (staged blocks), padding and check queued and its record kept.
/// Whether it is closed (else `out` is full).
fn close(s: *Compress, out: []u8, op: *usize) Error!bool {
    if (s.fill != 0) {
        s.convert(true);
        const before = s.fill;
        const out_len = s.pass(out, op);
        if (s.fill == before and out_len == 0) return false;
        return true;
    }
    const d = s.lzma.finish(s.dest(out, op.*)) catch aegis.assert.never("the block's LZMA2 pledges no size");
    s.block_out += d.out_len;
    if (s.options.block_size == null) op.* += d.out_len;
    if (!d.done) return false;
    const data = s.block_out;
    var at: usize = 0;
    if (s.options.block_size != null) {
        const sized = s.spec(data, s.block_in);
        s.header_len = format.blockHeaderLen(sized);
        format.writeBlockHeader(&s.small, sized);
        at = s.header_len;
        s.pieces[0] = s.small[0..at];
        s.pieces[1] = s.staged[0..@intCast(data)];
    }
    const padding: usize = @intCast((4 - data % 4) % 4);
    const check = s.options.check.size();
    @memset(s.small[at..][0..padding], 0);
    s.hasher.final(s.small[at + padding ..][0..check]);
    s.pieces[2] = s.small[at..][0 .. padding + check];
    var vli: [20]u8 = undefined;
    var pos: usize = 0;
    format.putVli(&vli, &pos, s.header_len + data + check);
    format.putVli(&vli, &pos, s.block_in);
    for (vli[0..pos]) |byte| s.records.append(byte) catch aegis.assert.never("open made room for the block's record");
    s.count += 1;
    s.lzma.reset();
    s.go(.closing, .closed);
    return true;
}

/// The index of the blocks' records and the footer, queued.
fn end(s: *Compress) Error!void {
    var vli: [10]u8 = undefined;
    var pos: usize = 0;
    format.putVli(&vli, &pos, s.count);
    const records = s.records.items();
    const index_len = std.mem.alignForward(usize, 1 + pos + records.len, 4) + 4;
    const len = index_len + format.footer_len;
    if (s.tail.len < len) {
        s.gpa.free(s.tail);
        s.tail = &.{};
        s.tail = try s.gpa.alloc(u8, len);
    }
    const tail = s.tail[0..len];
    @memset(tail, 0);
    @memcpy(tail[1..][0..pos], vli[0..pos]);
    @memcpy(tail[1 + pos ..][0..records.len], records);
    std.mem.writeInt(u32, tail[index_len - 4 ..][0..4], Crc32.hash(tail[0 .. index_len - 4]), .little);
    format.writeStreamFooter(tail[index_len..][0..format.footer_len], index_len, s.options.check);
    s.pieces[0] = tail;
    s.go(.idle, .end);
}

/// What is queued, then the open block's LZMA2, given to `output` from
/// where they lie: a staged block with its header, padding and check in one
/// write, and each LZMA2 chunk of a block that is not staged in one.
fn handOn(s: *Compress, output: *Io.Writer) Io.Writer.Error!bool {
    var any = false;
    while (s.queued()) {
        any = true;
        // An output may take its first slice alone: that one holds bytes.
        var first: usize = 0;
        while (s.pieces[first].len == 0) first += 1;
        var n = try output.writeVec(s.pieces[first..]);
        for (&s.pieces) |*p| {
            const taken_len = @min(n, p.len);
            p.* = p.*[taken_len..];
            n -= taken_len;
        }
    }
    if (s.options.block_size != null) return any;
    const l = &s.lzma;
    while (l.pending != l.pending_end) {
        any = true;
        const n = try output.write(l.output[l.pending..l.pending_end]);
        l.pending += n;
        s.block_out += n;
    }
    return any;
}

/// An `Io.Writer` over an existing compressor. `buffer` stages input;
/// the compressor still owns its memory and is deinitialized separately.
/// `flush` ends the block.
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

    const shared = compress_writer.Shared(Writer, Compress, .{ .handOn = handOn, .reads_ahead = true });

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
