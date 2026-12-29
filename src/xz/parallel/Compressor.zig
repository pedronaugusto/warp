//! Parallel `.xz` encoding: the input cut into blocks (three dictionaries
//! by default, at least 1 MiB, as `xz -T` cuts them), each encoded by a
//! worker into its own buffer, the blocks written out in order and the
//! index made from the records the workers kept of them. The stream is the
//! bytes the whole-buffer encoder writes with the same options and block size.

const Compressor = @This();

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Serial = @import("../Compressor.zig");
const Lzma = @import("../../lzma/Compressor.zig");
const format = @import("../format.zig");
const grow = @import("../../grow.zig");

pub const Options = struct {
    /// Workers, each encoding one block at a time.
    concurrency: u16 = 4,
    /// The encoder's options; a null block size is three dictionaries, at
    /// least 1 MiB.
    xz: Serial.Options = .{},

    /// The block size the workers cut.
    pub fn blockSize(o: Options) u64 {
        return o.xz.block_size orelse @max(@as(u64, o.xz.lzma.dictionary) * 3, 1 << 20);
    }

    /// The serial options with the block size the workers cut.
    pub fn blocks(o: Options) Serial.Options {
        var x = o.xz;
        x.block_size = o.blockSize();
        return x;
    }
};

pub const InitError = Serial.InitError;
pub const Error = Serial.Error || Io.Cancelable;

/// A worker's encoder and output, made and run only by the parallel compressor: its fields are internal.
pub const Worker = struct {
    group: Io.Group = .init,
    encoder: Serial,
    /// The block encoded, and its index record (its length the span).
    out: []u8,
    record: Serial.Record = .{ .unpadded = 0, .uncompressed = 0, .span = 0 },
    failure: ?Serial.Error = null,

    fn run(w: *Worker, in: []const u8) void {
        w.record = w.encoder.blockRecord(in, w.out) catch |err| {
            w.failure = err;
            return;
        };
    }
};

options: Options,
workers: []Worker,
/// Private: the records of the blocks placed in the current stream; at most
/// `Serial.max_records`.
records: aegis.bounded.Buffer(Serial.Record),
gpa: Allocator,

pub fn init(gpa: Allocator, options: Options) InitError!Compressor {
    if (options.concurrency == 0) return error.InvalidOptions;
    const o = options.blocks();
    if (!o.valid()) return error.InvalidOptions;
    // A block past the address space has no memory for its encoding.
    const block = std.math.cast(usize, options.blockSize()) orelse return error.OutOfMemory;
    const workers = try gpa.alloc(Worker, options.concurrency);
    var made: usize = 0;
    errdefer {
        for (workers[0..made]) |*w| {
            w.encoder.deinit();
            gpa.free(w.out);
        }
        gpa.free(workers);
    }
    // Each worker's tables are the serial encoder's, so its blocks are too.
    for (workers) |*w| {
        var encoder: Serial = try .init(gpa, o);
        errdefer encoder.deinit();
        // The filters' copy for the longest block, so that no worker allocates.
        if (o.filters.len != 0 and encoder.scratch.len < block) {
            gpa.free(encoder.scratch);
            encoder.scratch = &.{};
            encoder.scratch = try gpa.alloc(u8, block);
        }
        w.* = .{ .encoder = encoder, .out = try gpa.alloc(u8, blockBound(o, block)) };
        made += 1;
    }
    const records = aegis.bounded.Buffer(Serial.Record).initAllocated(gpa, 0, Serial.max_records) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.CapacityExceeded => aegis.assert.never("max_records fits the address space"),
    };
    return .{ .options = options, .workers = workers, .gpa = gpa, .records = records };
}

pub fn deinit(c: *Compressor) void {
    for (c.workers) |*w| {
        w.encoder.deinit();
        c.gpa.free(w.out);
    }
    c.records.deinit(grow.keep(Serial.Record));
    c.gpa.free(c.workers);
    c.* = undefined;
}

/// One block's largest encoding: header, LZMA2, padding, check; maxInt(usize)
/// where that is past the address space.
fn blockBound(o: Serial.Options, len: usize) usize {
    const data = Lzma.bound(.lzma2, len);
    const header = format.blockHeaderLen(.{ .compressed = data, .uncompressed = len, .filters = o.filters, .dictionary = o.lzma.dictionary });
    return header +| format.padded(data) +| o.check.size();
}

/// The largest stream an input of `len` bytes encodes to; maxInt(usize)
/// where that is past the address space.
pub fn bound(options: Options, len: usize) usize {
    return Serial.bound(options.blocks(), len);
}

/// One stream of `in` into `out`; its length.
pub fn compress(c: *Compressor, io: Io, in: []const u8, out: []u8) Error!usize {
    const o = c.options.blocks();
    defer for (c.workers) |*w| w.group.cancel(io);
    if (out.len < format.header_len) return error.OutputTooSmall;
    format.writeStreamHeader(out[0..format.header_len], o.check);
    var pos: usize = format.header_len;
    c.records.clear(grow.keep(Serial.Record));
    const block: usize = @intCast(c.options.blockSize());
    // A record for each block, room for them all made first.
    try grow.room(Serial.Record, &c.records, Serial.max_records, if (in.len == 0) 0 else (in.len - 1) / block + 1);
    var at: usize = 0;
    var next: usize = 0;
    var busy: usize = 0;
    while (at < in.len) {
        // The oldest block out first, when its worker is wanted again.
        const w = &c.workers[next];
        if (busy == c.workers.len) {
            try w.group.await(io);
            pos = try c.place(w, out, pos);
            busy -= 1;
        }
        const n = @min(block, in.len - at);
        w.failure = null;
        w.group.async(io, Worker.run, .{ w, in[at..][0..n] });
        busy += 1;
        at += n;
        next = (next + 1) % c.workers.len;
    }
    // The rest, oldest first.
    var i = (next + c.workers.len - busy) % c.workers.len;
    while (busy != 0) : (busy -= 1) {
        const w = &c.workers[i];
        try w.group.await(io);
        pos = try c.place(w, out, pos);
        i = (i + 1) % c.workers.len;
    }
    pos += try Serial.writeIndex(out, pos, c.records.items(), o.check);
    return pos;
}

/// A worker's block after the ones before it, its record kept for the index.
fn place(c: *Compressor, w: *Worker, out: []u8, pos: usize) Serial.Error!usize {
    if (w.failure) |err| return err;
    const len = w.record.span;
    if (out.len - pos < len) return error.OutputTooSmall;
    @memcpy(out[pos..][0..len], w.out[0..len]);
    c.records.append(w.record) catch aegis.assert.never("room was made for every block's record");
    return pos + len;
}
