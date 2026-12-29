//! Parallel frame decoding: the caller's thread reads the frames and their
//! block headers, and each block is checked and decoded by a worker straight
//! into its range of the caller's output, since every block of a frame but
//! its last decodes to the frame's block size. The content's checksum is
//! taken on the caller's thread as the blocks come in, in order.
//!
//! Where a block is shorter than that (a writer that flushed), where blocks
//! are linked, and where anything is refused, the whole-buffer decoder
//! decodes the input instead, so the output, errors and diagnostics are
//! always its own.

const Decompressor = @This();

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const block = @import("../block.zig");
const frame = @import("../frame.zig");
const frames = @import("../frames.zig");
const XxHash32 = @import("../../checksum/xxhash.zig").XxHash32;

pub const Options = struct {
    /// Workers, each decoding one block at a time.
    concurrency: u16 = 4,
    /// Where the blocks were decoded, over a call.
    statistics: ?*Statistics = null,
};

pub const Statistics = struct {
    /// Blocks given to a worker.
    parallel: usize = 0,
    /// Whether the whole-buffer decoder decoded the input instead.
    serial: bool = false,
};

pub const InitError = std.mem.Allocator.Error || error{
    /// No workers.
    InvalidOptions,
};
pub const Error = frames.Error || Io.Cancelable;

/// A block as its header and frame give it, read only by the parallel decompressor and its workers: its fields are internal.
pub const Task = struct {
    data: []const u8,
    uncompressed: bool,
    /// The XXH32 `data` must have, where the frame gives it and it is wanted.
    checksum: ?u32,
    /// What the block may refer back into.
    history: []const u8,
};

/// A worker's task, made and run only by the parallel decompressor: its fields are internal.
pub const Worker = struct {
    group: Io.Group = .init,
    refused: bool = false,
    /// The block's range of the output, and how much of it was written.
    out: []u8 = &.{},
    len: usize = 0,

    fn run(w: *Worker, task: Task) void {
        w.len = decode(task, w.out) orelse {
            w.refused = true;
            return;
        };
    }
};

/// A block into `out`, which it must not pass; null where it is refused.
fn decode(task: Task, out: []u8) ?usize {
    if (task.checksum) |want| if (XxHash32.hash(0, task.data) != want) return null;
    if (task.uncompressed) {
        if (task.data.len > out.len) return null;
        @memcpy(out[0..task.data.len], task.data);
        return task.data.len;
    }
    // The whole-buffer decoder names what is refused here.
    const r = block.decode(task.data, out, 0, .{ .history = task.history }) catch return null;
    return r.written.len;
}

options: Options,
workers: []Worker,
gpa: std.mem.Allocator,

pub fn init(gpa: std.mem.Allocator, options: Options) InitError!Decompressor {
    if (options.concurrency == 0) return error.InvalidOptions;
    const workers = try gpa.alloc(Worker, options.concurrency);
    for (workers) |*w| w.* = .{};
    return .{ .options = options, .workers = workers, .gpa = gpa };
}

pub fn deinit(d: *Decompressor) void {
    d.gpa.free(d.workers);
    d.* = undefined;
}

/// Decode the frames of `in` into `out`, as `lz4.decompress` does with the
/// same options. A `partial` decode, whose end only decoding tells, is the
/// whole-buffer decoder's.
pub fn decompress(d: *Decompressor, io: Io, in: []const u8, out: []u8, options: frames.Options) Error!frames.Result {
    var stats: Statistics = .{};
    defer if (d.options.statistics) |s| {
        s.* = stats;
    };
    defer for (d.workers) |*w| w.group.cancel(io);
    if (!options.partial) {
        var walk: Walk = .{ .io = io, .workers = d.workers, .in = in, .out = out, .options = options, .stats = &stats };
        if (walk.run()) |result| return result else |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Refused => {},
        }
        for (d.workers) |*w| try w.group.await(io);
    }
    stats = .{ .serial = true };
    return frames.decompress(in, out, options);
}

const Refused = error{Refused} || Io.Cancelable;

/// One reading of the input's frames, its blocks handed to the workers in
/// turn.
const Walk = struct {
    io: Io,
    workers: []Worker,
    in: []const u8,
    out: []u8,
    options: frames.Options,
    stats: *Statistics,
    ip: usize = 0,
    /// Where the next block's output starts, if every block before it fills
    /// its range.
    op: usize = 0,
    /// The worker the next block goes to, and how many before it have a
    /// block not yet taken in.
    next: usize = 0,
    busy: usize = 0,
    /// The frame's content checksum so far, where it has one that is wanted.
    content: ?XxHash32 = null,

    /// Every frame asked for, as `frames.decompress` reads them.
    fn run(k: *Walk) Refused!frames.Result {
        var count: usize = 0;
        while (count == 0 or (k.options.frames == .all and k.ip != k.in.len)) {
            switch (frame.parse(k.in[k.ip..], null, 0) catch return error.Refused) {
                .skippable => |s| {
                    if (k.in.len - k.ip - 8 < s.len) return error.Refused;
                    k.ip += 8 + @as(usize, s.len);
                    if (k.ip == k.in.len) break;
                    try k.io.checkCancel();
                    continue;
                },
                .legacy => try k.legacy(),
                .standard => |s| try k.standard(s.header, s.header_len),
            }
            count += 1;
        }
        return .{ .in_len = k.ip, .out_len = k.op, .finished = true };
    }

    fn standard(k: *Walk, h: frame.Header, header_len: usize) Refused!void {
        if (!h.independent) return error.Refused;
        if (h.dictionary_id) |id| {
            if (k.options.dictionary.len == 0) return error.Refused;
            if (k.options.dictionary_id) |want| if (want != id) return error.Refused;
        }
        const block_max = h.block_size.bytes();
        if (aegis.units.Bytes(usize).fromRaw(block_max).compare(k.options.max_block_size) == .gt) return error.Refused;
        const verify = k.options.verify_checksum;
        const history = k.options.dictionary[k.options.dictionary.len -| block.max_offset..];
        const tail: usize = if (h.block_checksum) 4 else 0;
        const frame_out = k.op;
        k.ip += header_len;
        k.content = if (h.content_checksum and verify) XxHash32.init(0) else null;
        while (true) {
            const head = try k.take(4);
            if (frame.BlockHeader.isEnd(head[0..4])) break;
            const bh = frame.BlockHeader.read(head[0..4]);
            if (bh.len > block_max) return error.Refused;
            const data = try k.take(bh.len);
            const sum = try k.take(tail);
            try k.give(block_max, .{
                .data = data,
                .uncompressed = bh.uncompressed,
                .checksum = if (h.block_checksum and verify) std.mem.readInt(u32, sum[0..4], .little) else null,
                .history = history,
            });
        }
        try k.settle();
        if (h.content_size) |n| if (n != k.op - frame_out) return error.Refused;
        if (!h.content_checksum) return;
        const want = std.mem.readInt(u32, (try k.take(4))[0..4], .little);
        if (k.content) |*content| if (content.final() != want) return error.Refused;
    }

    /// Blocks until the input ends or a frame starts.
    fn legacy(k: *Walk) Refused!void {
        k.ip += 4;
        k.content = null;
        while (k.ip != k.in.len) {
            const len = std.mem.readInt(u32, (try k.take(4))[0..4], .little);
            if (len > frame.legacy_block_max) {
                // The next frame's magic.
                k.ip -= 4;
                break;
            }
            try k.give(frame.legacy_block_len, .{ .data = try k.take(len), .uncompressed = false, .checksum = null, .history = &.{} });
        }
        try k.settle();
    }

    /// The next `n` bytes of the input.
    fn take(k: *Walk, n: usize) error{Refused}![]const u8 {
        if (k.in.len - k.ip < n) return error.Refused;
        defer k.ip += n;
        return k.in[k.ip..][0..n];
    }

    /// The block to the next worker, once its last one is taken in.
    fn give(k: *Walk, block_max: usize, task: Task) Refused!void {
        const w = &k.workers[k.next];
        if (k.busy == k.workers.len) try k.receive(w, true);
        // An output too short for a whole block may still hold a last one.
        w.out = k.out[k.op..][0..@min(block_max, k.out.len - k.op)];
        w.refused = false;
        k.op += w.out.len;
        w.group.async(k.io, Worker.run, .{ w, task });
        k.stats.parallel += 1;
        k.busy += 1;
        k.next = (k.next + 1) % k.workers.len;
    }

    /// The oldest block's answer: written, and with another after it
    /// (`full`), as long as its range.
    fn receive(k: *Walk, w: *Worker, full: bool) Refused!void {
        aegis.assert.invariant(k.busy != 0, "a block is out");
        try w.group.await(k.io);
        k.busy -= 1;
        if (w.refused or (full and w.len != w.out.len)) return error.Refused;
        if (k.content) |*content| content.update(w.out[0..w.len]);
    }

    /// The frame's last blocks, oldest first; the output ends where the
    /// last of them does.
    fn settle(k: *Walk) Refused!void {
        while (k.busy != 0) {
            const w = &k.workers[(k.next + k.workers.len - k.busy) % k.workers.len];
            const last = k.busy == 1;
            try k.receive(w, !last);
            if (last) k.op -= w.out.len - w.len;
        }
    }
};
