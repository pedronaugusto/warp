//! Chunked compression into one standard stream. Workers have disjoint
//! engines and buffers; only the caller writes the chunks, in input order.
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const deflate = @import("deflate.zig");
const bits = @import("bits.zig");
const match = @import("match.zig");
const checksum = @import("checksum.zig");
const container = @import("container.zig");
const gzip = @import("gzip.zig");
const FrameCompressor = @import("Compressor.zig");

pub const Options = struct {
    level: u4 = 6,
    strategy: deflate.Strategy = .default,
    container: container.Container = .gzip,
    gzip: gzip.Header = .{},
    chunk_len: aegis.units.Bytes(u32) = .literal("128KiB"),
    independent: bool = false,
    concurrency: u16 = 8,
    /// Extra optimization passes at levels 10-12.
    passes: ?u32 = null,
};

/// A deflate worker's engine and buffers, made and run only by the compressor: its fields are internal.
pub const Worker = struct {
    group: Io.Group = .init,
    engine: deflate.Engine,
    input: []u8,
    output: []u8,
    dictionary: []u8,
    in_len: usize = 0,
    dict_len: usize = 0,
    out_len: usize = 0,
    check: u32 = 0,
    final: bool = false,
};

pub const Compressor = struct {
    options: Options,
    workers: []Worker,
    history: []u8,
    history_len: usize = 0,
    owned: []align(64) u8,
    gpa: std.mem.Allocator,

    /// The workers' records, each worker's engine, dictionary, chunk and
    /// output, and the history, one block.
    const Parts = struct { workers: []align(64) Worker, buffers: aegis.parts.Repeat(WorkerParts), history: []u8 };
    const WorkerParts = struct { engine: deflate.Engine.Parts, dictionary: []u8, input: []align(64) u8, output: []align(64) u8 };
    const Block = aegis.parts.Block(Parts);

    fn sizes(options: Options) deflate.Engine.Sizes {
        return .of(options.level, options.strategy, chunkLen(options));
    }

    fn plan(options: Options) Block.Plan {
        aegis.assert.invariant(chunkLen(options) > 0, "chunkLen(options) > 0");
        aegis.assert.invariant(options.concurrency > 0, "options.concurrency > 0");
        const each: aegis.parts.Counts(WorkerParts) = .{
            .engine = sizes(options).counts(),
            .dictionary = 32768,
            .input = chunkLen(options),
            .output = FrameCompressor.bound(chunkLen(options), .{ .container = .raw }) +| 8,
        };
        return Block.plan(.{ .workers = options.concurrency, .buffers = .{ .len = options.concurrency, .each = each }, .history = 32768 });
    }

    pub fn memory(options: Options) usize {
        return (plan(options).size() catch return std.math.maxInt(usize)).raw();
    }

    /// The chunk length, as the engine's lengths are kept.
    fn chunkLen(options: Options) usize {
        return options.chunk_len.raw();
    }

    pub fn init(gpa: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Compressor {
        const block = try plan(options).alloc(gpa);
        var p = assemble(block, options);
        p.owned = block.bytes();
        p.gpa = gpa;
        return p;
    }

    /// Caller memory, aligned to 64 bytes, refused when shorter than
    /// `memory(options)`; deinit frees nothing.
    pub fn initBuffer(buffer: []align(64) u8, options: Options) error{BufferTooSmall}!Compressor {
        return assemble(try plan(options).fit(buffer), options);
    }

    /// The one core of `init` and `initBuffer`: a block holds its parts.
    fn assemble(block: Block, options: Options) Compressor {
        const p = block.parts();
        for (p.workers, 0..) |*worker, i| {
            const b = p.buffers.at(i);
            worker.* = .{ .engine = .fromParts(b.engine, sizes(options)), .input = b.input, .dictionary = b.dictionary, .output = b.output };
        }
        return .{ .options = options, .workers = p.workers, .history = p.history, .owned = &.{}, .gpa = undefined };
    }

    pub fn deinit(p: *Compressor) void {
        if (p.owned.len != 0) p.gpa.free(p.owned);
        p.* = undefined;
    }

    pub const Error = Io.Writer.Error || Io.Cancelable;
    pub const ReadError = Error || error{ReadFailed};

    /// One stream; chunk boundaries and bytes do not depend on concurrency.
    pub fn compress(p: *Compressor, io: Io, in: []const u8, out: *Io.Writer) Error!void {
        var reader: Io.Reader = .fixed(in);
        p.compressReader(io, &reader, out) catch |err| switch (err) {
            error.ReadFailed => aegis.assert.never("a fixed reader cannot fail"),
            else => |e| return e,
        };
    }

    pub fn compressReader(p: *Compressor, io: Io, in: *Io.Reader, out: *Io.Writer) ReadError!void {
        p.history_len = 0;
        try p.header(out);
        var total: u64 = 0;
        var check: u32 = if (p.options.container == .zlib) 1 else 0;
        defer for (p.workers) |*worker| worker.group.cancel(io);
        var final = false;
        var active: usize = 0;
        // The next chunk's first byte, read to learn that there is one.
        var ahead: ?u8 = null;
        for (p.workers) |*worker| {
            final = try p.submit(io, in, &ahead, worker);
            active += 1;
            if (final) break;
        }
        var next: usize = 0;
        while (active != 0) {
            const worker = &p.workers[next];
            try worker.group.await(io);
            try out.writeAll(worker.output[0..worker.out_len]);
            check = switch (p.options.container) {
                .raw => 0,
                .zlib => checksum.adler32Combine(check, worker.check, worker.in_len),
                .gzip => checksum.crc32Combine(check, worker.check, worker.in_len),
            };
            total += worker.in_len;
            active -= 1;
            // Refill the released slot while later chunks still run. The
            // ring keeps input and output ordered without a batch barrier.
            if (!final) {
                final = try p.submit(io, in, &ahead, worker);
                active += 1;
            }
            next = (next + 1) % p.workers.len;
        }
        var trailer: [8]u8 = undefined;
        switch (p.options.container) {
            .raw => {},
            .zlib => {
                std.mem.writeInt(u32, trailer[0..4], check, .big);
                try out.writeAll(trailer[0..4]);
            },
            .gzip => {
                std.mem.writeInt(u32, trailer[0..4], check, .little);
                std.mem.writeInt(u32, trailer[4..8], @truncate(total), .little);
                try out.writeAll(&trailer);
            },
        }
    }

    fn submit(p: *Compressor, io: Io, in: *Io.Reader, ahead: *?u8, worker: *Worker) error{ReadFailed}!bool {
        var held: usize = 0;
        if (ahead.*) |byte| {
            worker.input[0] = byte;
            held = 1;
            ahead.* = null;
        }
        worker.in_len = held + try in.readSliceShort(worker.input[held..]);
        var final = worker.in_len < worker.input.len;
        if (!final) {
            // Read, not peeked: a reader without a buffer cannot peek.
            var byte: [1]u8 = undefined;
            if (try in.readSliceShort(&byte) == 0) final = true else ahead.* = byte[0];
        }
        worker.final = final;
        worker.dict_len = if (p.options.independent) 0 else p.history_len;
        @memcpy(worker.dictionary[0..worker.dict_len], p.history[0..worker.dict_len]);
        p.remember(worker.input[0..worker.in_len]);
        worker.group.async(io, run, .{ worker, p.options });
        return final;
    }

    fn remember(p: *Compressor, bytes: []const u8) void {
        if (bytes.len >= p.history.len) {
            @memcpy(p.history, bytes[bytes.len - p.history.len ..]);
            p.history_len = p.history.len;
        } else {
            const kept = @min(p.history_len, p.history.len - bytes.len);
            @memmove(p.history[0..kept], p.history[p.history_len - kept .. p.history_len]);
            @memcpy(p.history[kept..][0..bytes.len], bytes);
            p.history_len = kept + bytes.len;
        }
    }

    fn header(p: *const Compressor, out: *Io.Writer) Io.Writer.Error!void {
        switch (p.options.container) {
            .raw => {},
            .zlib => {
                var bytes: [6]u8 = undefined;
                const n = container.zlibHeader(15, p.options.level, p.options.strategy == .huffman_only, null, &bytes);
                try out.writeAll(bytes[0..n]);
            },
            .gzip => {
                var header_ = p.options.gzip;
                if (header_.xfl == null) header_.xfl = if (p.options.level >= 9) 2 else if (p.options.level == 1) 4 else 0;
                try gzip.writeHeader(out, header_);
            },
        }
    }
};

fn run(worker: *Worker, options: Options) void {
    const in = worker.input[0..worker.in_len];
    const history: match.History = .{ .in = in, .dict = worker.dictionary[0..worker.dict_len] };
    var writer: bits.Writer = .init(worker.output, 0);
    worker.engine.start(history, 0, in.len + history.dict.len, options.level, options.strategy);
    if (options.passes) |passes| worker.engine.setPasses(passes);
    while (worker.engine.parse(false, history, &writer, if (worker.final) .final else .flush) == .block) {}
    if (!worker.final) {
        // Empty stored block: the next worker starts on a byte boundary.
        writer.add(0, 3);
        writer.alignToByte();
        writer.add(0, 16);
        writer.add(65535, 16);
    }
    writer.alignToByte();
    aegis.assert.invariant(!writer.overflow, "!writer.overflow");
    worker.out_len = writer.at;
    worker.check = switch (options.container) {
        .raw => 0,
        .zlib => checksum.adler32(1, in),
        .gzip => checksum.crc32(0, in),
    };
}

const Inflate = @import("stream/Inflate.zig");
const Index = @import("Index.zig");
const Speculative = @import("parallel/Speculative.zig");
const Native = @import("Decompressor.zig");

/// Decode indexed regions concurrently into disjoint caller slices. An
/// index is built and validated separately; reuse it for repeated reads.
pub const Decompressor = struct {
    workers: []DecodeWorker,
    gpa: std.mem.Allocator,
    owned: []align(64) u8 = &.{},
    speculative: ?Speculative = null,

    pub const Statistics = Speculative.Statistics;
    pub const Options = struct {
        concurrency: u16 = 8,
        /// Reserve bounded marker buffers for unindexed inflate calls.
        /// null keeps the compact indexed-only allocation.
        speculative: ?Speculative.Options = null,
    };
    pub const DecodeError = Inflate.DecodeError || Io.Cancelable || error{ OutputTooSmall, InvalidIndex, Truncated };

    /// The workers' records and, with a speculative search, its options and
    /// parts, one block.
    const Parts = struct { workers: []align(64) DecodeWorker, speculative: ?struct { options: aegis.parts.Given(Speculative.Options), parts: Speculative.Parts } };
    const Block = aegis.parts.Block(Parts);

    fn plan(options: Decompressor.Options) Block.Plan {
        aegis.assert.invariant(options.concurrency > 0, "options.concurrency > 0");
        return Block.plan(.{
            .workers = options.concurrency,
            .speculative = if (options.speculative) |spec| .{ .options = spec, .parts = Speculative.counts(options.concurrency, spec) } else null,
        });
    }

    pub fn memory(options: Decompressor.Options) usize {
        return (plan(options).size() catch return std.math.maxInt(usize)).raw();
    }

    pub fn init(gpa: std.mem.Allocator, options: Decompressor.Options) std.mem.Allocator.Error!Decompressor {
        const block = try plan(options).alloc(gpa);
        var p = assemble(block);
        p.owned = block.bytes();
        p.gpa = gpa;
        return p;
    }

    /// Caller memory, aligned to 64 bytes, refused when shorter than
    /// `memory(options)`; deinit frees nothing.
    pub fn initBuffer(buffer: []align(64) u8, options: Decompressor.Options) error{BufferTooSmall}!Decompressor {
        return assemble(try plan(options).fit(buffer));
    }

    /// The one core of `init` and `initBuffer`: a block holds its parts.
    fn assemble(block: Block) Decompressor {
        const p = block.parts();
        const speculative: ?Speculative = if (p.speculative) |s| .fromParts(s.parts, s.options.value) else null;
        return .{ .workers = p.workers, .gpa = undefined, .speculative = speculative };
    }

    pub fn deinit(p: *Decompressor) void {
        if (p.owned.len != 0) p.gpa.free(p.owned);
        p.* = undefined;
    }

    /// Any single stream, without an index. Reserve speculative buffers at
    /// init to search and decode unknown block starts concurrently. Small
    /// streams, partial output and exhausted searches use the native engine.
    pub fn inflate(p: *Decompressor, io: Io, in: []const u8, out: []u8, options: Native.Options) (Native.InflateError || Io.Cancelable)!Native.Result {
        if (p.speculative) |*spec| return spec.inflate(io, in, out, options);
        var native: Native = .init;
        return native.inflate(in, out, options);
    }

    /// The index must describe this stream. Every region verifies its
    /// ending checksum against the next checkpoint or the stream trailer.
    pub fn decompress(p: *Decompressor, io: Io, in: []const u8, out: []u8, index: *const Index) DecodeError!usize {
        if (index.in_len > in.len) return error.InvalidIndex;
        if (index.out_len > out.len) return error.OutputTooSmall;
        var region: usize = 0;
        while (region <= index.points.len) {
            const count = @min(p.workers.len, index.points.len + 1 - region);
            var group: Io.Group = .init;
            defer group.cancel(io);
            for (p.workers[0..count], region..) |*worker, k| {
                const start: u64 = if (k == 0) 0 else index.points[k - 1].out_offset;
                const end: u64 = if (k == index.points.len) index.out_len else index.points[k].out_offset;
                if (start > end or end > out.len) return error.InvalidIndex;
                worker.input = in[0..@intCast(index.in_len)];
                worker.output = out[@intCast(start)..@intCast(end)];
                worker.start = if (k == 0) null else &index.points[k - 1];
                worker.end = if (k == index.points.len) null else &index.points[k];
                worker.accept = index.accept;
                worker.failed = null;
                group.async(io, decodeRegion, .{worker});
            }
            try group.await(io);
            for (p.workers[0..count]) |*worker| if (worker.failed) |err| return err;
            region += count;
        }
        return @intCast(index.out_len);
    }
};

/// An inflate worker's window and span, made and run only by the decompressor: its fields are internal.
pub const DecodeWorker = struct {
    window: [32768]u8,
    input: []const u8,
    output: []u8,
    start: ?*const Inflate.Checkpoint,
    end: ?*const Inflate.Checkpoint,
    accept: container.Accept,
    failed: ?Decompressor.DecodeError,
};

fn decodeRegion(worker: *DecodeWorker) void {
    decodeRegionInner(worker) catch |err| {
        worker.failed = err;
    };
}

fn decodeRegionInner(worker: *DecodeWorker) Decompressor.DecodeError!void {
    var z: Inflate = Inflate.init(&worker.window, .{ .accept = worker.accept }) catch aegis.assert.never("a 32 KiB window holds the default 15-bit DEFLATE window");
    var at: usize = 0;
    if (worker.start) |point| {
        if (point.in_offset > worker.input.len) return error.InvalidIndex;
        z.@"resume"(point) catch return error.InvalidIndex;
        at = @intCast(point.in_offset);
    }
    var written: usize = 0;
    while (true) {
        if (worker.end) |point| {
            // The region ends at the point itself: blocks without bytes, and
            // whole members' ends, may lie between its last byte and there.
            if (written == worker.output.len and z.at_boundary and z.in_total == point.in_offset and z.bitsleft == point.bits) {
                if (z.state.check != point.check or z.state.size != point.size) return error.InvalidIndex;
                return;
            }
            if (z.in_total > point.in_offset) return error.InvalidIndex;
        }
        const step = try z.decode(worker.input[at..], worker.output[written..]);
        at += step.in_len;
        written += step.out_len;
        if (step.status == .done or (step.status == .member_end and at == worker.input.len)) {
            if (written != worker.output.len or worker.end != null) return error.InvalidIndex;
            return;
        }
        if (step.status == .need_input and at == worker.input.len) return error.Truncated;
        if (step.status == .output_full) return if (worker.end == null) error.OutputTooSmall else error.InvalidIndex;
    }
}
