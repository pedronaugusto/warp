//! warp makes no OS calls but CPU detection, and on a target it cannot
//! detect on it uses what the target guarantees: this object builds for
//! wasm32-freestanding, powerpc64 and x86 (`zig build check-freestanding`,
//! `check-big-endian`, `check-32-bit`), and its exports reach every public
//! call, so the whole package is analysed for each.
const std = @import("std");
const warp = @import("warp");

var memory: [1 << 20]u8 align(64) = undefined;
var pipeline_memory: [3 << 20]u8 align(64) = undefined;

/// Every checksum, continued, combined, and the kernels chosen.
export fn warpChecksums(bytes: [*]const u8, len: usize) u32 {
    const b = bytes[0..len];
    var crc: warp.Crc32 = .init;
    crc.update(b);
    var crc_c: warp.Crc32c = .init;
    crc_c.update(b);
    var adler: warp.Adler32 = .init;
    adler.update(b);
    const k = warp.kernels();
    return crc.final() ^ crc_c.final() ^ adler.final() ^
        warp.crc32Combine(warp.crc32(0, b), warp.Crc32.hash(b), len) ^
        warp.crc32cCombine(warp.crc32c(0, b), warp.Crc32c.hash(b), len) ^
        warp.adler32Combine(warp.adler32(1, b), warp.Adler32.hash(b), len) ^
        @backingInt(k.crc32) ^ @backingInt(k.crc32c) ^ @backingInt(k.adler32);
}

/// One stream of `in` into `out` at `level`, in `container` (0 raw, 1 zlib,
/// 2 gzip) with a named gzip member; its length, or -1.
export fn warpCompress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, level: u8, container: u8) isize {
    const options: warp.Compressor.Options = .{ .level = @truncate(level), .max_input = .fromRaw(in_len) };
    const size = warp.Compressor.memory(options);
    if (size > memory.len) return -1;
    var c = warp.Compressor.initBuffer(memory[0..size], options) catch return -1;
    defer c.deinit();
    const frame: warp.Compressor.Frame = .{
        .container = std.enums.fromInt(warp.Container, container) orelse return -1,
        .gzip = .{ .name = "in" },
    };
    if (out_len < warp.Compressor.bound(in_len, frame)) return -1;
    return @intCast(c.compress(in[0..in_len], out[0..out_len], frame) catch return -1);
}

/// `in` decoded into `out`, from memory and through a reader, as `accept`
/// (an `Accept` by number); the bytes written, or -1.
export fn warpDecompress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, accept: u8) isize {
    var d: warp.Decompressor = .init;
    const options: warp.Decompressor.Options = .{ .accept = std.enums.fromInt(warp.Accept, accept) orelse return -1, .partial = out_len < warp.inflate_margin };
    const whole = d.inflate(in[0..in_len], out[0..out_len], options) catch return -1;
    var r: std.Io.Reader = .fixed(in[0..in_len]);
    const read = d.inflateReader(&r, out[0..out_len], options) catch return -1;
    if (read.out_len != whole.out_len) return -1;
    return @intCast(whole.out_len);
}

/// One stream written in pieces with a flush and a level change, through the writer adapter, and
/// read back through the streaming decoder's reader; its length, or -1.
export fn warpStream(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, level: u8) isize {
    const options: warp.Deflate.Options = .{ .level = @truncate(level), .container = .gzip };
    const size = warp.Deflate.memory(options);
    if (size > memory.len) return -1;
    var s = warp.Deflate.initBuffer(memory[0..size], options) catch return -1;
    defer s.deinit();
    var buffer: [4096]u8 = undefined;
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    var w: warp.Deflate.Writer = warp.Deflate.Writer.init(&s, &sink, &buffer) catch return -1;
    w.interface.writeAll(in[0..in_len]) catch return -1;
    w.flushMode(.full) catch return -1;
    const changed = s.setLevel(1, .default, out[sink.end..out_len]);
    if (!changed.done) return -1;
    sink.advance(changed.out_len);
    w.finish() catch return -1;
    var source: std.Io.Reader = .fixed(sink.buffered());
    var r: warp.Inflate.Reader = warp.Inflate.Reader.init(&source, &pipeline_memory, .{ .accept = .gzip }) catch return -1;
    const n = r.interface.readSliceShort(decoded[0..decoded_len]) catch return -1;
    if (n != in_len) return -1;
    return @intCast(sink.end);
}

/// `in` compressed in chunks, an index of the stream built, written, read and used by the
/// parallel decoder, and the stream decoded without it; its length, or -1.
export fn warpParallel(io: *const std.Io, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize) isize {
    const compressor_options: warp.parallel.Options = .{ .level = 1, .chunk_len = .fromRaw(4096), .concurrency = 1 };
    const compressor_size = warp.parallel.Compressor.memory(compressor_options);
    if (compressor_size > memory.len) return -1;
    var c = warp.parallel.Compressor.initBuffer(memory[0..compressor_size], compressor_options) catch return -1;
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    c.compress(io.*, in[0..in_len], &sink) catch return -1;
    c.deinit();
    const encoded = sink.buffered();
    var allocator: std.heap.FixedBufferAllocator = .init(&pipeline_memory);
    const gpa = allocator.allocator();
    var built = warp.gzip.Index.build(gpa, encoded, .gzip, 65536) catch return -1;
    defer built.deinit();
    var written: std.Io.Writer.Allocating = .init(gpa);
    defer written.deinit();
    built.write(&written.writer) catch return -1;
    var index = warp.gzip.Index.read(gpa, written.written()) catch return -1;
    defer index.deinit();
    const options: warp.parallel.Decompressor.Options = .{ .concurrency = 1, .speculative = .{ .chunk_len = .fromRaw(65536), .max_blocks = 64 } };
    const size = warp.parallel.Decompressor.memory(options);
    if (size > memory.len) return -1;
    var d = warp.parallel.Decompressor.initBuffer(memory[0..size], options) catch return -1;
    defer d.deinit();
    const n = d.decompress(io.*, encoded, decoded[0..decoded_len], &index) catch return -1;
    const r = d.inflate(io.*, encoded, decoded[0..decoded_len], .{ .accept = .gzip }) catch return -1;
    if (n != in_len or r.out_len != n) return -1;
    return @intCast(encoded.len);
}

/// A gzip member header read and written back; its length, or -1.
export fn warpGzipHeader(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) isize {
    const parsed = warp.gzip.parseHeader(in[0..in_len]) catch return -1;
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    warp.gzip.writeHeader(&w, parsed.header) catch return -1;
    return @intCast(w.buffered().len);
}

/// Extended decoding and an owned checkpoint in caller memory.
export fn warpExtended(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) isize {
    var d: warp.deflate64.Decompressor = .init;
    const r = d.inflate(in[0..in_len], out[0..out_len], .{ .partial = true }) catch return -1;
    var window: [32768]u8 = undefined;
    var z: warp.Inflate = warp.Inflate.init(&window, .{ .accept = .raw }) catch return -1;
    var checkpoint: warp.Inflate.Checkpoint = .{ .in_offset = 0, .out_offset = 0, .window_bits = 15, .bits = 0, .pending = 0, .wrapper = .raw, .check = 0, .size = 0, .members = 0, .history_len = 0 };
    z.@"resume"(&checkpoint) catch return -1;
    _ = z.decode(in[0..in_len], out[0..out_len]) catch return -1;
    checkpoint = z.checkpoint() catch checkpoint;
    return @intCast(r.out_len);
}

/// BGZF's caller-owned writer on a fixed sink.
export fn warpBlockedGzip(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) isize {
    const options: warp.gzip.Bgzf.Options = .{ .level = 1 };
    const n = warp.gzip.Bgzf.memory(options);
    if (n > memory.len) return -1;
    var b = warp.gzip.Bgzf.initBuffer(memory[0..n], options) catch return -1;
    defer b.deinit();
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    b.write(in[0..in_len], &sink) catch return -1;
    b.finish(&sink) catch return -1;
    return @intCast(sink.buffered().len);
}
/// All zstd strategies, frame options and caller-provided storage.
export fn warpZstdCompress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, level: i32, dict: [*]const u8, dict_len: usize) isize {
    const dictionary = warp.zstd.Dictionary.parse(dict[0..dict_len]) catch return -1;
    const options: warp.zstd.Compressor.Options = .{ .level = level, .max_input = .fromRaw(in_len), .dictionary = &dictionary };
    const size = warp.zstd.Compressor.memory(options);
    if (size > memory.len) return -1;
    var c = warp.zstd.Compressor.initBuffer(memory[0..size], options) catch return -1;
    defer c.deinit();
    if (out_len < warp.zstd.Compressor.bound(in_len)) return -1;
    return @intCast(c.compress(in[0..in_len], out[0..out_len], .{}) catch return -1);
}

/// Dictionary trainers and finalization with caller-provided allocation.
export fn warpZstdTrain(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, exact: bool) isize {
    var allocator: std.heap.FixedBufferAllocator = .init(&memory);
    const samples: []const []const u8 = &.{in[0..in_len]};
    const options: warp.zstd.train.Options = .{ .algorithm = if (exact) .cover else .fast_cover, .steps = 1 };
    const n = warp.zstd.train.train(allocator.allocator(), samples, out[0..out_len], options) catch return -1;
    const dictionary = warp.zstd.Dictionary.parse(out[0..n]) catch return -1;
    const finalized = warp.zstd.train.finalize(allocator.allocator(), dictionary.content, samples, out[0..out_len], options) catch return -1;
    return @intCast(finalized);
}

/// Seekable output, table indexing and frame/range reads.
export fn warpZstdSeekable(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize) isize {
    const options: warp.zstd.seekable.Writer.Options = .{ .frame_len = .fromRaw(1024), .max_frames = 128 };
    const size = warp.zstd.seekable.Writer.memory(options);
    if (size > memory.len) return -1;
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    var writer = warp.zstd.seekable.Writer.initBuffer(memory[0..size], &sink, options) catch return -1;
    defer writer.deinit();
    writer.interface.writeAll(in[0..in_len]) catch return -1;
    writer.finish() catch return -1;
    if (writer.err() != null) return -1;
    _ = warp.zstd.seekable.Index.memory(sink.buffered()) catch return -1;
    var allocator: std.heap.FixedBufferAllocator = .init(&memory);
    var index = warp.zstd.seekable.Index.init(allocator.allocator(), sink.buffered()) catch return -1;
    defer index.deinit();
    var reader: warp.zstd.seekable.Reader = .init(&index, memory[allocator.end_index..], .{});
    _ = reader.readFrame(0, decoded[0..decoded_len]) catch return -1;
    return @intCast(reader.read(0, decoded[0..decoded_len]) catch return -1);
}

/// Zstd decoding, reader decoding, dictionaries and frame inspection.
export fn warpZstdDecompress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, dict: [*]const u8, dict_len: usize, partial: bool) isize {
    var dictionary = warp.zstd.Dictionary.parse(dict[0..dict_len]) catch return -1;
    var d: warp.zstd.Decompressor = .init;
    const options: warp.zstd.Decompressor.Options = .{ .dictionaries = &.{&dictionary}, .partial = partial };
    const whole = d.decompress(in[0..in_len], out[0..out_len], options) catch return -1;
    var r: std.Io.Reader = .fixed(in[0..in_len]);
    const read = d.decompressReader(&r, out[0..out_len], options) catch return -1;
    if (read.out_len != whole.out_len) return -1;
    _ = warp.zstd.frameHeader(in[0..in_len], .standard) catch return -1;
    _ = warp.zstd.frameLength(in[0..in_len], .standard) catch return -1;
    _ = warp.zstd.contentSize(in[0..in_len], .standard) catch return -1;
    _ = warp.zstd.decompressBound(in[0..in_len], .standard) catch return -1;
    _ = warp.zstd.writeSkippable(out[0..out_len], 0, in[0..in_len]) catch return -1;
    return @intCast(whole.out_len);
}

/// The streaming encoder and writer adapter, using the same caller storage.
export fn warpZstdStreamCompress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, level: i32) isize {
    const options: warp.zstd.Compress.Options = .{ .level = level, .target_block_size = .fromRaw(2048), .pledged_size = .fromRaw(in_len) };
    const size = warp.zstd.Compress.memory(options);
    if (size > memory.len) return -1;
    var s = warp.zstd.Compress.initBuffer(memory[0..size], options) catch return -1;
    defer s.deinit();
    const step = s.write(in[0..in_len], out[0..out_len]) catch return -1;
    if (step.in_len != in_len) return -1;
    const final = s.finish(out[step.out_len..out_len]) catch return -1;
    if (!final.done) return -1;
    s.reset();
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    var adapter: warp.zstd.Compress.Writer = .init(&s, &sink, &.{});
    adapter.interface.writeAll(in[0..in_len]) catch return -1;
    adapter.finish() catch return -1;
    if (adapter.err() != null) return -1;
    return @intCast(sink.buffered().len);
}

/// The streaming decoder and its reader adapter.
export fn warpZstdStreamDecompress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) isize {
    var s: warp.zstd.Decompress = .init(&memory, .{ .frames = .one });
    const step = s.decode(in[0..in_len], out[0..out_len]) catch return -1;
    s.finish() catch return -1;
    s.reset();
    var input: std.Io.Reader = .fixed(in[0..in_len]);
    var adapter: warp.zstd.Decompress.Reader = .init(&input, &memory, .{ .frames = .one });
    adapter.interface.readSliceAll(out[0..step.out_len]) catch return -1;
    _ = adapter.interface.takeByte() catch |err| {
        if (err != error.EndOfStream or adapter.err() != null) return -1;
        return @intCast(step.out_len);
    };
    return -1;
}

/// Parallel job storage and both inputs with an Io supplied by the caller.
export fn warpZstdParallel(io: *const std.Io, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, rsyncable: bool) isize {
    const options: warp.zstd.parallel.Options = .{ .job_len = .fromRaw(1024), .concurrency = 1, .tuning = .{ .window_log = 10 }, .rsyncable = rsyncable };
    const size = warp.zstd.parallel.Compressor.memory(options);
    if (size > memory.len) return -1;
    var p = warp.zstd.parallel.Compressor.initBuffer(memory[0..size], options) catch return -1;
    defer p.deinit();
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    p.compress(io.*, in[0..in_len], &sink) catch return -1;
    sink = .fixed(out[0..out_len]);
    var reader: std.Io.Reader = .fixed(in[0..in_len]);
    p.compressReader(io.*, &reader, &sink) catch return -1;
    return @intCast(sink.buffered().len);
}

/// Pipelined block entropy and ordered history execution on every target.
export fn warpZstdPipeline(io: *const std.Io, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, partial: bool) isize {
    const options: warp.zstd.parallel.Decompressor.Options = .{ .concurrency = 1 };
    const size = warp.zstd.parallel.Decompressor.memory(options);
    if (size > pipeline_memory.len) return -1;
    var d = warp.zstd.parallel.Decompressor.initBuffer(pipeline_memory[0..size], options) catch return -1;
    defer d.deinit();
    const result = d.decompress(io.*, in[0..in_len], out[0..out_len], .{ .partial = partial }) catch return -1;
    return @intCast(result.out_len);
}

/// GDeflate's pages and tile streams written, inspected and read.
export fn warpGdeflate(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, level: u8) isize {
    const options: warp.gdeflate.Compressor.Options = .{ .level = @truncate(level) };
    const size = warp.gdeflate.Compressor.memory(options);
    if (size > memory.len) return -1;
    var c = warp.gdeflate.Compressor.initBuffer(memory[0..size], options) catch return -1;
    defer c.deinit();
    var d: warp.gdeflate.Decompressor = .init;
    const page_len: usize = @min(in_len, warp.gdeflate.tile_size);
    if (out_len < warp.gdeflate.pageBound(page_len) or out_len < warp.gdeflate.bound(in_len)) return -1;
    const page = c.compressPage(in[0..page_len], out[0..out_len]) catch return -1;
    const read = d.decompressPage(out[0..page], decoded[0..decoded_len], .{}) catch return -1;
    if (read != page_len) return -1;
    const n = c.compress(in[0..in_len], out[0..out_len]) catch return -1;
    const info = warp.gdeflate.inspect(out[0..n], null) catch return -1;
    if (info.size != in_len) return -1;
    return @intCast(d.decompress(out[0..n], decoded[0..decoded_len], .{}) catch return -1);
}

var lz4_window: [warp.lz4.Decompress.memory(.literal("64KiB")) + 4096]u8 = undefined;

/// An LZ4 block at `level` with each history, filled to a budget, and decoded.
export fn warpLz4Block(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, level: i32, dict: [*]const u8, dict_len: usize) isize {
    const options: warp.lz4.Compressor.Options = .{ .level = level, .max_level = 12, .dictionary = dict[0..dict_len] };
    const size = warp.lz4.Compressor.memory(options);
    if (size > memory.len) return -1;
    var c = warp.lz4.Compressor.initBuffer(memory[0..size], options) catch return -1;
    defer c.deinit();
    c.setLevel(level);
    for ([_]warp.lz4.Compressor.History{ .none, .dictionary, .previous, .{ .bytes = dict[0..dict_len] } }) |h| {
        _ = c.compressBlock(in[0..in_len], out[0..out_len], .{ .history = h }) catch return -1;
    }
    const filled = c.compressBlockDestSize(in[0..in_len], out[0 .. out_len / 2], .{});
    const d = warp.lz4.decompressBlock(out[0..filled.out_len], out[out_len / 2 .. out_len], .{ .history = dict[0..dict_len], .partial = true }) catch return -1;
    return @intCast(d.out_len);
}

/// LZ4 frames written and read: standard and legacy, skippable, inspected.
export fn warpLz4Frame(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, legacy: bool) isize {
    const options: warp.lz4.Compressor.Options = .{ .level = 9 };
    const size = warp.lz4.Compressor.memory(options);
    if (size > memory.len) return -1;
    var c = warp.lz4.Compressor.initBuffer(memory[0..size], options) catch return -1;
    defer c.deinit();
    const frame: warp.lz4.Compressor.Frame = .{ .format = if (legacy) .legacy else .standard, .independent = false, .block_checksum = true };
    var n = warp.lz4.writeSkippable(out[0..out_len], 5, "skip") catch return -1;
    n += c.compress(in[0..in_len], out[n..out_len], frame) catch return -1;
    _ = warp.lz4.frameHeader(out[0..n]) catch return -1;
    const r = warp.lz4.decompress(out[0..n], decoded[0..decoded_len], .{ .max_block_size = .literal("8MiB") }) catch return -1;
    return @intCast(r.out_len);
}

/// LZ4 frames streamed both ways, through the reader and writer adapters.
export fn warpLz4Stream(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize) isize {
    const options: warp.lz4.Compress.Options = .{ .compressor = .{ .level = 2 }, .frame = .{ .block_size = .@"64KiB", .independent = false } };
    const size = warp.lz4.Compress.memory(options);
    if (size > memory.len) return -1;
    var s = warp.lz4.Compress.initBuffer(memory[0..size], options) catch return -1;
    defer s.deinit();
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    var buffer: [256]u8 = undefined;
    var w: warp.lz4.Compress.Writer = .init(&s, &sink, &buffer);
    w.interface.writeAll(in[0..in_len]) catch return -1;
    w.interface.flush() catch return -1;
    w.finish() catch return -1;
    var d: warp.lz4.Decompress = warp.lz4.Decompress.init(lz4_window[0..warp.lz4.Decompress.memory(.literal("64KiB"))], .{ .max_block_size = .literal("64KiB") }) catch return -1;
    const step = d.decode(sink.buffered(), decoded[0..decoded_len]) catch return -1;
    d.finish() catch return -1;
    var source: std.Io.Reader = .fixed(sink.buffered());
    var reader: warp.lz4.Decompress.Reader = warp.lz4.Decompress.Reader.init(&source, &lz4_window, .{ .max_block_size = .literal("64KiB") }) catch return -1;
    const read = reader.interface.readSliceShort(decoded[0..decoded_len]) catch return -1;
    if (read != step.out_len) return -1;
    return @intCast(step.out_len);
}

var brotli_decompressor: warp.brotli.Decompressor = .init;
var brotli_decompress: warp.brotli.Decompress = undefined;
var brotli_reader: warp.brotli.Decompress.Reader = undefined;

/// Brotli at `quality` over a prefix dictionary, written and read back whole; the stream's length,
/// or -1.
export fn warpBrotli(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, quality: u8, dict: [*]const u8, dict_len: usize) isize {
    var allocator: std.heap.FixedBufferAllocator = .init(&pipeline_memory);
    const gpa = allocator.allocator();
    var prepared = warp.brotli.PreparedDictionary.init(gpa, dict[0..dict_len]) catch return -1;
    defer prepared.deinit(gpa);
    var c: warp.brotli.Compressor = .init(gpa, .{ .quality = @min(quality, 11), .window_bits = 16, .dictionary = &prepared });
    defer c.deinit();
    if (out_len < warp.brotli.Compressor.bound(in_len)) return -1;
    const n = c.compress(in[0..in_len], out[0..out_len]) catch return -1;
    const back = brotli_decompressor.decompress(out[0..n], decoded[0..decoded_len], .{ .dictionary = dict[0..dict_len] }) catch return -1;
    if (back.out_len != in_len) return -1;
    return @intCast(n);
}

/// Brotli streamed both ways, metadata first, through the writer and reader adapters; the stream's
/// length, or -1.
export fn warpBrotliStream(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, quality: u8) isize {
    var allocator: std.heap.FixedBufferAllocator = .init(&pipeline_memory);
    const options: warp.brotli.Compress.Options = .{ .quality = @min(quality, 11), .window_bits = 16 };
    var s = warp.brotli.Compress.init(allocator.allocator(), options) catch return -1;
    defer s.deinit();
    const meta = s.metadata("meta", out[0..out_len]) catch return -1;
    if (!meta.done) return -1;
    s.reset(options) catch return -1;
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    var buffer: [256]u8 = undefined;
    var w: warp.brotli.Compress.Writer = .init(&s, &sink, &buffer);
    w.interface.writeAll(in[0..in_len]) catch return -1;
    w.interface.flush() catch return -1;
    w.finish() catch return -1;
    brotli_decompress = .init(memory[0..warp.brotli.Decompress.windowLength(16)], .{ .streams = .one });
    const step = brotli_decompress.decode(sink.buffered(), decoded[0..decoded_len]) catch return -1;
    brotli_decompress.finish() catch return -1;
    brotli_decompress.reset();
    var source: std.Io.Reader = .fixed(sink.buffered());
    brotli_reader = .init(&source, &memory, .{ .streams = .one });
    const read = brotli_reader.interface.readSliceShort(decoded[0..decoded_len]) catch return -1;
    if (read != step.out_len) return -1;
    return @intCast(sink.end);
}

/// LZ4 blocks coded by a worker, written and read back; the frame's length, or -1.
export fn warpLz4Parallel(io: *const std.Io, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, legacy: bool) isize {
    var allocator: std.heap.FixedBufferAllocator = .init(&pipeline_memory);
    const gpa = allocator.allocator();
    const options: warp.lz4.parallel.Compressor.Options = .{ .concurrency = 1, .frame = .{ .format = if (legacy) .legacy else .standard, .block_size = .@"64KiB" } };
    if (out_len < warp.lz4.parallel.Compressor.bound(options, in_len)) return -1;
    var c = warp.lz4.parallel.Compressor.init(gpa, options) catch return -1;
    defer c.deinit();
    const n = c.compress(io.*, in[0..in_len], out[0..out_len]) catch return -1;
    var d = warp.lz4.parallel.Decompressor.init(gpa, .{ .concurrency = 1 }) catch return -1;
    defer d.deinit();
    const r = d.decompress(io.*, out[0..n], decoded[0..decoded_len], .{ .max_block_size = .literal("8MiB") }) catch return -1;
    if (r.out_len != in_len) return -1;
    return @intCast(n);
}

var bzip2_memory: [8 << 20]u8 align(64) = undefined;

/// bzip2 streams decoded whole, by the stream, through the reader and in parallel; the bytes
/// written, or -1.
export fn warpBzip2(io: *const std.Io, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) isize {
    var d = warp.bzip2.Decompressor.initBuffer(&bzip2_memory) catch return -1;
    const whole = d.decompress(in[0..in_len], out[0..out_len], .{}) catch return -1;
    d.deinit();
    var s = warp.bzip2.Decompress.init(&bzip2_memory, .{}) catch return -1;
    const step = s.decode(in[0..in_len], out[0..out_len]) catch return -1;
    s.finish() catch return -1;
    s.reset();
    var source: std.Io.Reader = .fixed(in[0..in_len]);
    var reader = warp.bzip2.Decompress.Reader.init(&source, &bzip2_memory, .{}) catch return -1;
    const read = reader.interface.readSliceShort(out[0..out_len]) catch return -1;
    const options: warp.bzip2.parallel.Decompressor.Options = .{ .concurrency = 1, .block_out = .fromRaw(4096) };
    const size = warp.bzip2.parallel.Decompressor.memory(options);
    if (size > bzip2_memory.len) return -1;
    var p = warp.bzip2.parallel.Decompressor.initBuffer(bzip2_memory[0..size], options) catch return -1;
    defer p.deinit();
    const joined = p.decompress(io.*, in[0..in_len], out[0..out_len], .{}) catch return -1;
    if (step.out_len != whole.out_len or read != whole.out_len or joined.out_len != whole.out_len) return -1;
    return @intCast(whole.out_len);
}

/// bzip2 written whole, by the stream through its writer and by a worker, one stream from the
/// three; its length, or -1.
export fn warpBzip2Compress(io: *const std.Io, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) isize {
    const options: warp.bzip2.Compress.Options = .{ .level = 1 };
    const size = warp.bzip2.Compressor.memory(options);
    if (size > bzip2_memory.len or out_len < warp.bzip2.Compressor.bound(in_len)) return -1;
    var c = warp.bzip2.Compressor.initBuffer(bzip2_memory[0..size], options) catch return -1;
    const n = c.compress(in[0..in_len], out[0..out_len]) catch return -1;
    c.deinit();
    var s = warp.bzip2.Compress.initBuffer(bzip2_memory[0..warp.bzip2.Compress.memory(options)], options) catch return -1;
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    var w: warp.bzip2.Compress.Writer = .init(&s, &sink, &.{});
    w.interface.writeAll(in[0..in_len]) catch return -1;
    w.finish() catch return -1;
    s.reset();
    s.deinit();
    var allocator: std.heap.FixedBufferAllocator = .init(&bzip2_memory);
    var p = warp.bzip2.parallel.Compressor.init(allocator.allocator(), .{ .concurrency = 1, .compressor = options }) catch return -1;
    defer p.deinit();
    const joined = p.compress(io.*, in[0..in_len], out[0..out_len]) catch return -1;
    if (sink.end != n or joined != n) return -1;
    return @intCast(n);
}

/// LZW of any variant written, whole and through the writer, and read back; the stream's length,
/// or -1.
export fn warpLzw(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, literal_width: u8, most: bool, early: bool) isize {
    const options: warp.lzw.Compress.Options = .{ .literal_width = @truncate(literal_width), .bit_order = if (most) .most else .least, .early_change = early };
    if (out_len < warp.lzw.Compress.bound(in_len, options)) return -1;
    const n = warp.lzw.compress(in[0..in_len], out[0..out_len], options) catch return -1;
    var s = warp.lzw.Compress.init(options) catch return -1;
    var sink: std.Io.Writer = .fixed(out[0..out_len]);
    var w: warp.lzw.Compress.Writer = .init(&s, &sink, &.{});
    w.interface.writeAll(in[0..in_len]) catch return -1;
    w.interface.flush() catch return -1;
    w.finish() catch return -1;
    s.reset();
    const r = warp.lzw.decompress(out[0..n], decoded[0..decoded_len], .{ .literal_width = options.literal_width, .bit_order = options.bit_order, .early_change = options.early_change }) catch return -1;
    if (sink.end != n or r.out_len != in_len) return -1;
    return @intCast(n);
}

var any_reader: warp.AnyReader = undefined;

/// A stream of any codec told and read, and one of zstd over a window that grows; the bytes
/// written, or -1. `in` is refilled from 64 bytes at a time.
export fn warpAny(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) isize {
    const codec = switch (warp.detect(in[0..in_len])) {
        .codec => |codec| codec,
        .more, .none => return -1,
    };
    var allocator: std.heap.FixedBufferAllocator = .init(&bzip2_memory);
    const gpa = allocator.allocator();
    var buffer: [64]u8 = undefined;
    var whole: std.Io.Reader = .fixed(in[0..in_len]);
    var source = whole.limited(.unlimited, &buffer);
    any_reader.init(gpa, &source.interface, .{ .max_window = .literal("1MiB") }) catch return -1;
    const n = any_reader.reader().readSliceShort(out[0..out_len]) catch return -1;
    const failure = any_reader.err();
    any_reader.deinit();
    if (failure != null) return -1;
    if (codec != .zstd) return @intCast(n);
    var again: std.Io.Reader = .fixed(in[0..in_len]);
    var small: [16]u8 = undefined;
    var frames = warp.zstd.GrowingReader.init(gpa, &again, &small, .{ .max_window = .literal("1MiB") }) catch return -1;
    defer frames.deinit();
    const m = frames.interface.readSliceShort(out[0..out_len]) catch return -1;
    if (m != n or frames.err() != null) return -1;
    return @intCast(m);
}

/// BCJ2's four streams, each read from `in`, joined into `out`; the bytes written, or -1.
export fn warpBcj2(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) isize {
    var code: std.Io.Reader = .fixed(in[0..in_len]);
    var call: std.Io.Reader = .fixed(in[0..in_len]);
    var jump: std.Io.Reader = .fixed(in[0..in_len]);
    var range: std.Io.Reader = .fixed(in[0..in_len]);
    var buffer: [256]u8 = undefined;
    var r: warp.Bcj2 = .init(.{ .main = &code, .call = &call, .jump = &jump, .range = &range }, &buffer, out_len);
    const n = r.interface.readSliceShort(out[0..out_len]) catch return -1;
    return @intCast(n);
}

/// A Snappy or S2 block, over a dictionary for S2, and a stream with its index, whole, resumable
/// and over workers, written and read back; the stream's length, or -1.
export fn warpSnappy(io: *const std.Io, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, s2: bool, level: u8) isize {
    const snappy = warp.snappy;
    var allocator: std.heap.FixedBufferAllocator = .init(&bzip2_memory);
    const gpa = allocator.allocator();
    const format: snappy.Format = if (s2) .s2 else .snappy;
    const input = in[0..in_len];
    const output = out[0..out_len];
    const back = decoded[0..decoded_len];
    const dictionary: ?snappy.Dict = if (s2) snappy.Dict.make(input, "") else null;
    const parser = std.enums.fromInt(snappy.Compressor.Level, level) orelse return -1;
    var b = snappy.Compressor.init(gpa, .{ .format = format, .level = parser, .dictionary = dictionary }) catch return -1;
    defer b.deinit();
    if (out_len < snappy.blockBound(in_len)) return -1;
    const block = b.compressBlock(input, output) catch return -1;
    if ((snappy.decompressBlock(output[0..block], back, .{ .format = format, .dictionary = dictionary }) catch return -1) != in_len) return -1;
    if ((snappy.concatBlocks(&.{output[0..block]}, back) catch return -1) != block) return -1;

    const options: snappy.Compress.Options = .{ .compressor = .{ .format = format, .level = parser }, .stream = .{ .block_size = .literal("64KiB"), .index = .append } };
    if (out_len < snappy.streamBound(options.compressor, in_len, options.stream)) return -1;
    var c = snappy.Compressor.init(gpa, options.compressor) catch return -1;
    defer c.deinit();
    const whole = c.compress(input, output, options.stream) catch return -1;
    if ((snappy.decompress(output[0..whole.len], back, .{}) catch return -1) != in_len) return -1;
    if ((snappy.decompressedLen(output[0..whole.len], .{}) catch return -1) != in_len) return -1;
    var entries: [64]snappy.Index.Entry = undefined;
    const index = snappy.Index.loadFromEnd(output[0..whole.len], &entries) catch return -1;
    _ = index.find(-1) catch return -1;
    _ = snappy.indexStream(output[0..whole.len], back) catch return -1;

    var s = snappy.Compress.init(gpa, options) catch return -1;
    defer s.deinit();
    var sink: std.Io.Writer = .fixed(output);
    var w: snappy.Compress.Writer = .init(&s, &sink, &.{});
    w.interface.writeAll(input) catch return -1;
    w.interface.flush() catch return -1;
    w.finish() catch return -1;
    var source: std.Io.Reader = .fixed(sink.buffered());
    const largest: snappy.Decompress.Options = .{ .max_block_size = .literal("64KiB") };
    const buffer = gpa.alloc(u8, 4096 + snappy.Decompress.memory(largest.max_block_size)) catch return -1;
    var r = snappy.Decompress.Reader.init(&source, buffer, largest) catch return -1;
    if ((r.interface.readSliceShort(back) catch return -1) != in_len) return -1;

    var p = snappy.parallel.Compressor.init(gpa, .{ .concurrency = 1, .compressor = options.compressor, .stream = options.stream }) catch return -1;
    defer p.deinit();
    const joined = p.compress(io.*, input, output) catch return -1;
    var d = snappy.parallel.Decompressor.init(gpa, .{ .concurrency = 1 }) catch return -1;
    defer d.deinit();
    if ((d.decompress(io.*, output[0..joined.len], back, .{}) catch return -1) != in_len) return -1;
    return @intCast(joined.len);
}

/// LZMA in each of its formats, whole and resumable, written and read back; the last stream's
/// length, or -1.
export fn warpLzma(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, level: u8) isize {
    const lzma = warp.lzma;
    var allocator: std.heap.FixedBufferAllocator = .init(&bzip2_memory);
    const gpa = allocator.allocator();
    const options: lzma.Compressor.Options = .preset(@truncate(level), false);
    var c = lzma.Compressor.init(gpa, options, .fromRaw(in_len)) catch return -1;
    defer c.deinit();
    const window = gpa.alloc(u8, lzma.Decompress.windowLength(options.dictionary)) catch return -1;
    var length: usize = 0;
    for ([_]lzma.Compressor.Format{ .{ .lzma1 = .{ .end_marker = true } }, .lzma2, .{ .alone = .{} } }) |format| {
        if (out_len < lzma.Compressor.bound(format, in_len)) return -1;
        const n = c.compress(in[0..in_len], out[0..out_len], format) catch return -1;
        var d: lzma.Decompressor = .init;
        const whole = switch (format) {
            .lzma1 => d.decompressLzma1(out[0..n], decoded[0..decoded_len], .{ .properties = options.properties, .dictionary = options.dictionary }),
            .lzma2 => d.decompressLzma2(out[0..n], decoded[0..decoded_len], .{ .dictionary = options.dictionary }),
            .alone => d.decompressAlone(out[0..n], decoded[0..decoded_len], .{}),
        } catch return -1;
        if (whole.out_len != in_len) return -1;

        var s = lzma.Compress.init(gpa, .{ .lzma = options, .format = format, .pledged_size = .fromRaw(in_len) }) catch return -1;
        defer s.deinit();
        var sink: std.Io.Writer = .fixed(out[0..out_len]);
        var w: lzma.Compress.Writer = .init(&s, &sink, &.{});
        w.interface.writeAll(in[0..in_len]) catch return -1;
        w.finish() catch return -1;
        var source: std.Io.Reader = .fixed(sink.buffered());
        var r: lzma.Decompress.Reader = .init(&source, &.{}, window, switch (format) {
            .lzma1 => .{ .lzma1 = .{ .properties = options.properties, .dictionary = options.dictionary } },
            .lzma2 => .{ .lzma2 = .{ .dictionary = options.dictionary } },
            .alone => .alone,
        }, .{});
        if ((r.interface.readSliceShort(decoded[0..decoded_len]) catch return -1) != in_len) return -1;
        length = sink.end;
    }
    return @intCast(length);
}

/// `.xz` behind a filter, whole, resumable and over workers, written and read back, and the filter
/// alone over a reader; the last stream's length, or -1.
export fn warpXz(io: *const std.Io, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, decoded: [*]u8, decoded_len: usize, level: u8, converter: u8) isize {
    const xz = warp.xz;
    var allocator: std.heap.FixedBufferAllocator = .init(&bzip2_memory);
    const gpa = allocator.allocator();
    const input = in[0..in_len];
    const output = out[0..out_len];
    const back = decoded[0..decoded_len];
    const filter: xz.Filter = if (std.enums.fromInt(xz.Bcj, converter)) |kind| .{ .bcj = .{ .kind = kind, .start = 0 } } else .{ .delta = 4 };
    const options: xz.Compressor.Options = .{ .lzma = .preset(@truncate(level), false), .check = .sha256, .filters = &.{filter}, .max_input = .fromRaw(in_len) };
    var c = xz.Compressor.init(gpa, options) catch return -1;
    defer c.deinit();
    if (out_len < xz.Compressor.bound(options, in_len)) return -1;
    const n = c.compress(input, output) catch return -1;
    var d: xz.Decompressor = .init;
    const whole = d.decompress(output[0..n], back, .{}) catch return -1;
    if (whole.out_len != in_len) return -1;

    var s = xz.Compress.init(gpa, .{ .lzma = options.lzma, .check = .crc32, .filters = options.filters, .block_size = 65536 }) catch return -1;
    defer s.deinit();
    var sink: std.Io.Writer = .fixed(output);
    var w: xz.Compress.Writer = .init(&s, &sink, &.{});
    w.interface.writeAll(input) catch return -1;
    w.interface.flush() catch return -1;
    w.finish() catch return -1;
    var source: std.Io.Reader = .fixed(sink.buffered());
    var r: xz.Decompress.Reader = .init(gpa, &source, &.{}, 1 << 20, .{});
    defer r.deinit();
    if ((r.interface.readSliceShort(back) catch return -1) != in_len) return -1;

    const workers: xz.parallel.Compressor.Options = .{ .concurrency = 1, .xz = options };
    var p = xz.parallel.Compressor.init(gpa, workers) catch return -1;
    defer p.deinit();
    if (out_len < xz.parallel.Compressor.bound(workers, in_len)) return -1;
    const joined = p.compress(io.*, input, output) catch return -1;
    var q = xz.parallel.Decompressor.init(gpa, .{ .concurrency = 1 }) catch return -1;
    defer q.deinit();
    const parts = q.decompress(io.*, output[0..joined], back, .{}) catch return -1;
    if (parts.out_len != in_len) return -1;

    var plain: std.Io.Reader = .fixed(input);
    var filtered: xz.FilterReader = .init(&plain, &.{}, filter);
    _ = filtered.interface.readSliceShort(back) catch return -1;
    return @intCast(joined);
}
