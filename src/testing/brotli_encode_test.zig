//! The Brotli encoder against the format's reference library (google/brotli
//! 1.2.1): for every stream the reference wrote, with its parameters,
//! dictionary, flushes and metadata, the encoder writes the same bytes;
//! what it writes for anything else decodes to its input.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const corpus = @import("corpus.zig");
const decode_test = @import("brotli_decode_test.zig");
const Compressor = @import("../brotli/Compressor.zig");
const Compress = @import("../brotli/Compress.zig");
const Decompressor = @import("../brotli/Decompressor.zig");
const Prepared = @import("../brotli/Prepared.zig");
const metablock = @import("../brotli/metablock.zig");
const tree = @import("../brotli/tree.zig");

const input = @import("zstd_decode_test.zig").input;

/// A captured record's parameters ("quality=5 window=22 mode=generic ...").
const Params = struct {
    options: Compressor.Options,
    size_hint: bool,
    flush_every: usize,
    metadata: usize,

    fn parse(text: []const u8) !Params {
        var p: Params = .{ .options = .{}, .size_hint = false, .flush_every = 0, .metadata = 0 };
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        while (it.next()) |pair| {
            const eq = std.mem.findScalar(u8, pair, '=').?;
            const key = pair[0..eq];
            const value = pair[eq + 1 ..];
            if (std.mem.eql(u8, key, "quality")) p.options.quality = try std.fmt.parseInt(u4, value, 10);
            if (std.mem.eql(u8, key, "window")) p.options.window_bits = try std.fmt.parseInt(u5, value, 10);
            if (std.mem.eql(u8, key, "mode")) p.options.mode = std.meta.stringToEnum(Compressor.Mode, value).?;
            if (std.mem.eql(u8, key, "large_window")) p.options.large_window = std.mem.eql(u8, value, "true");
            if (std.mem.eql(u8, key, "size_hint")) p.size_hint = std.mem.eql(u8, value, "true");
            if (std.mem.eql(u8, key, "flush_every")) p.flush_every = try std.fmt.parseInt(usize, value, 10);
            if (std.mem.eql(u8, key, "metadata")) p.metadata = try std.fmt.parseInt(usize, value, 10);
        }
        return p;
    }
};

/// Drive `c` as the capture drove the reference: metadata first, then the
/// input whole or in flushed pieces, then the end; output `step` bytes at
/// a time.
fn stream(gpa: std.mem.Allocator, c: *Compress, in: []const u8, p: Params, step: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const buf = try gpa.alloc(u8, step);
    defer gpa.free(buf);
    if (p.metadata != 0) {
        const meta = try gpa.alloc(u8, p.metadata);
        defer gpa.free(meta);
        for (meta, 0..) |*m, i| m.* = @truncate(i * 7);
        var at: usize = 0;
        while (true) {
            const r = try c.metadata(meta[at..], buf);
            at += r.in_len;
            try out.appendSlice(gpa, buf[0..r.out_len]);
            if (r.done) break;
        }
    }
    const piece = if (p.flush_every == 0) @max(in.len, 1) else p.flush_every;
    var at: usize = 0;
    while (at < in.len) {
        const end = @min(at + piece, in.len);
        while (at < end) {
            const r = try c.write(in[at..end], buf);
            at += r.in_len;
            try out.appendSlice(gpa, buf[0..r.out_len]);
        }
        if (p.flush_every != 0) while (true) {
            const r = try c.flush(buf);
            try out.appendSlice(gpa, buf[0..r.out_len]);
            if (r.done) break;
        };
    }
    while (true) {
        const r = try c.finish(buf);
        try out.appendSlice(gpa, buf[0..r.out_len]);
        if (r.done) break;
    }
    return out.toOwnedSlice(gpa);
}

fn prepared(gpa: std.mem.Allocator, dict: []const u8) !?Prepared {
    if (dict.len == 0) return null;
    return try Prepared.init(gpa, dict);
}

test "for every stream the reference wrote, the encoder writes the same bytes, streaming and whole" {
    const gpa = testing.allocator;
    const c = try corpus.Corpus.parse(decode_test.streams);
    var it = c.records();
    var count: usize = 0;
    // One encoder of each kind for every stream, in corpus order: each
    // stream starts on what another, often larger, left in its buffers.
    var kept_whole = Compressor.init(gpa, .{});
    defer kept_whole.deinit();
    var kept = try Compress.init(gpa, .{});
    defer kept.deinit();
    while (it.next()) |r| {
        if (!std.mem.eql(u8, r.fields[0], "brotli 1.2.1")) continue;
        const p = try Params.parse(r.fields[1]);
        const in = try input(gpa, r.fields[2]);
        defer gpa.free(in);
        const dict = if (r.fields[3].len > 0) try input(gpa, r.fields[3]) else try gpa.alloc(u8, 0);
        defer gpa.free(dict);
        var prep = try prepared(gpa, dict);
        defer if (prep) |*d| d.deinit(gpa);
        var options = p.options;
        options.dictionary = if (prep) |*d| d else null;
        if (p.size_hint) options.size_hint = in.len;
        const want = r.fields[4];
        // Output a byte at a time for small streams: waiting output, on a
        // fresh encoder; in large pieces, on the kept one.
        for ([_]usize{ 1 << 16, if (want.len < 4096) 1 else 777 }) |step| {
            var fresh: ?Compress = null;
            defer if (fresh) |*f| f.deinit();
            const s = if (step == 1 << 16) kept: {
                try kept.reset(options);
                break :kept &kept;
            } else made: {
                fresh = try Compress.init(gpa, options);
                break :made &fresh.?;
            };
            const got = try stream(gpa, s, in, p, step);
            defer gpa.free(got);
            testing.expectEqualSlices(u8, want, got) catch |err| {
                std.debug.print("{s} | {s} | {s}: step {d}\n", .{ r.fields[1], r.fields[2], r.fields[3], step });
                return err;
            };
        }
        // The whole-buffer encoder: the input's length is its size hint,
        // as when the reference reads the whole input before its first
        // block.
        if (p.flush_every == 0 and p.metadata == 0 and in.len > 0) {
            const out = try gpa.alloc(u8, Compressor.bound(in.len));
            defer gpa.free(out);
            kept_whole.options = options;
            const n = try kept_whole.compress(in, out);
            try testing.expectEqualSlices(u8, want, out[0..n]);
        }
        count += 1;
    }
    try testing.expect(count > 400);
}

fn roundTrip(gpa: std.mem.Allocator, z: []const u8, in: []const u8, dict: []const u8, large_window: bool) !void {
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    const back = try gpa.alloc(u8, in.len + 1);
    defer gpa.free(back);
    const r = try d.decompress(z, back, .{ .dictionary = dict, .large_window = large_window, .streams = .one });
    try testing.expectEqual(z.len, r.in_len);
    try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
}

/// The machine the fuzz property runs on: the smallest the suite has, preflight's QEMU guests,
/// hold 2 GiB, their run's files included, and a case holds two streaming encoders at once (a
/// fresh one and the kept one), each written whole by the test allocator. A streaming encoder
/// fed in pieces holds a ring of 2^(1 + max(window, block)) bytes past its window, as the
/// reference's does, and qualities 10 and 11 add a binary-tree finder of 2^window nodes; the
/// windows the property draws keep each encoder within `encoder_bytes`. Wider windows are the
/// reference corpus's (25, 26 and 30 bits, byte for byte).
const Machine = struct {
    const encoder_bytes = 320 << 20;
    const large_window_bits = 27;
    const tree_window_bits = 24;
    const block_bits = 24;

    fn windowBits(quality: u4, large: bool) u5 {
        return if (large and quality < 10) large_window_bits else tree_window_bits;
    }
};

/// One encoder of each kind that every fuzz case uses after a fresh one,
/// on whatever the case before it left.
const Kept = struct {
    whole: Compressor,
    stream: Compress,
};

const Case = struct {
    fn run(kept: *Kept, case: *shakedown.Case) !void {
        const gpa = case.gpa;
        const src = case.source;
        const in = try shakedown.gen.string(src, gpa, .{ .kind = .bytes, .max_len = 20000, .average = 2000 });
        const repeat = shakedown.gen.intRange(src, usize, 0, 3);
        // Repeats give the match finders something to find.
        for (0..repeat) |_| if (in.len > 64) {
            const from = shakedown.gen.intRange(src, usize, 0, in.len - 32);
            const to = shakedown.gen.intRange(src, usize, 0, in.len - 32);
            const n = shakedown.gen.intRange(src, usize, 1, @min(in.len - from, in.len - to));
            @memmove(in[to..][0..n], in[from..][0..n]);
        };
        const dict = if (shakedown.gen.boolean(src)) in[0..@min(in.len, shakedown.gen.intRange(src, usize, 0, 5000))] else in[0..0];
        var prep = try prepared(gpa, dict);
        defer if (prep) |*d| d.deinit(gpa);
        const large = shakedown.gen.intRange(src, u8, 0, 7) == 0;
        const quality = shakedown.gen.intRange(src, u4, 0, 11);
        const options: Compressor.Options = .{
            .quality = quality,
            .window_bits = shakedown.gen.intRange(src, u5, 10, Machine.windowBits(quality, large)),
            .large_window = large,
            .mode = shakedown.gen.enumValue(src, Compressor.Mode),
            .block_bits = if (shakedown.gen.boolean(src)) shakedown.gen.intRange(src, u5, 16, Machine.block_bits) else null,
            .disable_literal_context_modeling = shakedown.gen.boolean(src),
            .dictionary = if (prep) |*d| d else null,
        };
        const p: Params = .{ .options = options, .size_hint = false, .flush_every = if (shakedown.gen.boolean(src)) shakedown.gen.intRange(src, usize, 1, 3000) else 0, .metadata = if (shakedown.gen.intRange(src, u8, 0, 7) == 0) shakedown.gen.intRange(src, usize, 1, 500) else 0 };
        const step = shakedown.gen.intRange(src, usize, 1, 5000);
        var s = try Compress.init(gpa, options);
        defer s.deinit();
        const z = try stream(gpa, &s, in, p, step);
        defer gpa.free(z);
        try roundTrip(gpa, z, in, dict, large or options.window_bits > 24);
        // The same stream on an encoder another case left.
        try kept.stream.reset(options);
        const again = try stream(gpa, &kept.stream, in, p, step);
        defer gpa.free(again);
        try testing.expectEqualSlices(u8, z, again);
        var whole = Compressor.init(gpa, options);
        defer whole.deinit();
        const out = try gpa.alloc(u8, Compressor.bound(in.len));
        defer gpa.free(out);
        const n = try whole.compress(in, out);
        try roundTrip(gpa, out[0..n], in, dict, large or options.window_bits > 24);
        kept.whole.options = options;
        const out_again = try gpa.alloc(u8, Compressor.bound(in.len));
        defer gpa.free(out_again);
        const m = try kept.whole.compress(in, out_again);
        try testing.expectEqualSlices(u8, out[0..n], out_again[0..m]);
    }
};

/// One third of the encoder's 300 fuzz cases, from a seed of its own drawn from the run's, so
/// the three parts are 300 distinct cases and each stays inside the test runner's 120 s bound
/// on the slowest hosted runner (Windows, Debug), where the 300 in one test passed it. Each test
/// calls `check` in its own body, where a fuzzing build's first pass finds it.
///
/// The kept encoders live across cases, and a native fuzzer checks each input for leaks on its
/// own (the hardened fuzz campaign), so they take a heap of their own, checked for leaks when the
/// part ends; what a case allocates stays the case's.
const Part = struct {
    heap: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{}),
    kept: Kept = undefined,

    /// The kept encoders on the part's heap, which holds `part` in place until `drop`.
    fn begin(part: *Part) !*Kept {
        part.kept = .{ .whole = .init(part.heap.allocator(), .{}), .stream = try .init(part.heap.allocator(), .{}) };
        return &part.kept;
    }

    fn drop(part: *Part) void {
        part.kept.stream.deinit();
        part.kept.whole.deinit();
    }

    /// Drops the kept encoders and fails on what the part's heap still holds.
    fn end(part: *Part) !void {
        part.drop();
        try testing.expectEqual(0, part.heap.deinit());
    }

    fn options(n: u64) shakedown.CheckOptions {
        return .{ .cases = 100, .seed = testing.random_seed ^ (n *% 0x9e3779b97f4a7c15) };
    }
};

test "brotli encode fuzz: any input, options, dictionary, flushes and metadata decode to the input (1 of 3)" {
    var part: Part = .{};
    const kept = try part.begin();
    {
        errdefer part.drop();
        try shakedown.check(testing.allocator, kept, Case.run, Part.options(1));
    }
    try part.end();
}

test "brotli encode fuzz: any input, options, dictionary, flushes and metadata decode to the input (2 of 3)" {
    var part: Part = .{};
    const kept = try part.begin();
    {
        errdefer part.drop();
        try shakedown.check(testing.allocator, kept, Case.run, Part.options(2));
    }
    try part.end();
}

test "brotli encode fuzz: any input, options, dictionary, flushes and metadata decode to the input (3 of 3)" {
    var part: Part = .{};
    const kept = try part.begin();
    {
        errdefer part.drop();
        try shakedown.check(testing.allocator, kept, Case.run, Part.options(3));
    }
    try part.end();
}

test "without a size hint a stream is the one its first write's length asks for" {
    // Past 1 MiB, where the length picks the match finder of qualities 4-9 (and of windows past
    // 24 bits), and not a whole number of blocks, so both encoders end inside the last one.
    const gpa = testing.allocator;
    const in = try input(gpa, "text 21 1100000");
    defer gpa.free(in);
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    for ([_]struct { u4, u5 }{ .{ 4, 22 }, .{ 5, 22 }, .{ 7, 22 }, .{ 9, 22 }, .{ 4, 25 } }) |c| {
        errdefer std.debug.print("quality {d}, window {d}\n", .{ c[0], c[1] });
        const options: Compressor.Options = .{ .quality = c[0], .window_bits = c[1] };
        const n = n: {
            var whole = Compressor.init(gpa, options);
            defer whole.deinit();
            break :n try whole.compress(in, out);
        };
        var s = try Compress.init(gpa, options);
        defer s.deinit();
        const got = try stream(gpa, &s, in, .{ .options = options, .size_hint = false, .flush_every = 0, .metadata = 0 }, 1 << 16);
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, out[0..n], got);
    }
}

test "the fuzz property's widest encoders fit the machine it runs on" {
    // Two bytes flushed apart: the second feed grows the ring to its whole size, and each
    // flush ends a block, which takes the match finder.
    const p: Params = .{ .options = .{}, .size_hint = false, .flush_every = 1, .metadata = 0 };
    for ([_]u4{ 0, 4, 9, 10, 11 }) |quality| for ([_]bool{ false, true }) |large| {
        if (quality >= 10 and large) continue;
        var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
        const gpa = counting.allocator();
        var s = try Compress.init(gpa, .{
            .quality = quality,
            .window_bits = Machine.windowBits(quality, large),
            .large_window = large,
            .block_bits = Machine.block_bits,
        });
        defer s.deinit();
        const z = try stream(testing.allocator, &s, "ab", p, 64);
        defer testing.allocator.free(z);
        const held = counting.allocated_bytes - counting.freed_bytes;
        testing.expect(held <= Machine.encoder_bytes) catch |err| {
            std.debug.print("quality {d}, large {}: {d} bytes held\n", .{ quality, large, held });
            return err;
        };
    };
}

test "a whole-buffer encoder keeps what a stream the size of one it wrote before needs" {
    const gpa = testing.allocator;
    const in = try input(gpa, "text 7 60000");
    defer gpa.free(in);
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    for ([_]u4{ 0, 1, 2, 3, 5, 9, 10, 11 }) |quality| {
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        var c = Compressor.init(counting.allocator(), .{ .quality = quality });
        defer c.deinit();
        const first = try c.compress(in, out);
        const first_bytes = counting.allocated_bytes;
        try testing.expect(first_bytes > 0);
        // The same input again, on the buffers the first left. (A shorter
        // one is another size hint, and may take another hasher.) From
        // quality 4 the block splitter still takes its working sets in each
        // meta-block, as the reference does; nothing kept is taken again.
        try testing.expectEqual(first, try c.compress(in, out));
        const second_bytes = counting.allocated_bytes - first_bytes;
        try testing.expect(second_bytes < first_bytes);
        if (quality <= 3) try testing.expectEqual(0, second_bytes);
        try testing.expectEqual(first, try c.compress(in, out));
        try testing.expectEqual(second_bytes, counting.allocated_bytes - first_bytes - second_bytes);
    }
}

test "quality 11 keeps its list of matches from call to call, grown only where it is too short" {
    const gpa = testing.allocator;
    const long = try input(gpa, "text 7 60000");
    defer gpa.free(long);
    for ([_][]const u8{ "sixteen bytes in", "a line, a line, a line", long }) |in| {
        const out = try gpa.alloc(u8, Compressor.bound(in.len));
        defer gpa.free(out);
        var c = Compressor.init(gpa, .{ .quality = 11 });
        defer c.deinit();
        const first = try c.compress(in, out);
        const kept = c.encoder.?.scratch.zopfli.matches;
        try testing.expect(kept.len != 0);
        try testing.expectEqual(first, try c.compress(in, out));
        const after = c.encoder.?.scratch.zopfli.matches;
        try testing.expectEqual(kept.len, after.len);
        try testing.expectEqual(kept.ptr, after.ptr);
    }
}

test "the whole-buffer encoder refuses an output too small for its stream, and stores what does not compress" {
    const gpa = testing.allocator;
    const in = try input(gpa, "noise 3 5000");
    defer gpa.free(in);
    var c = Compressor.init(gpa, .{ .quality = 5 });
    defer c.deinit();
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    try testing.expectError(error.OutputTooSmall, c.compress(in, out[0..100]));
    try testing.expectError(error.OutputTooSmall, c.compress(in, out[0..0]));
    const n = try c.compress(in, out);
    try testing.expect(n <= Compressor.bound(in.len));
    try roundTrip(gpa, out[0..n], in, &.{}, false);
}

test "streaming refuses input after the end and metadata over 16 MiB or interrupted" {
    const gpa = testing.allocator;
    var s = try Compress.init(gpa, .{ .quality = 2 });
    defer s.deinit();
    var buf: [256]u8 = undefined;
    const big = try gpa.alloc(u8, (1 << 24) + 1);
    defer gpa.free(big);
    try testing.expectError(error.MetadataTooLong, s.metadata(big, &buf));
    // A metadata block that has not ended takes no other input.
    var small: [1]u8 = undefined;
    const meta = [_]u8{ 1, 2, 3, 4, 5 };
    const r = try s.metadata(&meta, small[0..0]);
    if (!r.done) try testing.expectError(error.MetadataPending, s.write("x", &buf));
    var at = r.in_len;
    while (true) {
        const m = try s.metadata(meta[at..], &buf);
        at += m.in_len;
        if (m.done) break;
    }
    _ = try s.write("hello", &buf);
    while (!(try s.finish(&buf)).done) {}
    try testing.expectError(error.Finished, s.write("x", &buf));
    try testing.expectError(error.Finished, s.flush(&buf));
}

test "the writer adapter writes what streaming writes" {
    const gpa = testing.allocator;
    const in = try input(gpa, "text 4 50000");
    defer gpa.free(in);
    var s = try Compress.init(gpa, .{ .quality = 6 });
    defer s.deinit();
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    var staging: [300]u8 = undefined;
    var w: Compress.Writer = .init(&s, &sink.writer, &staging);
    // As `stream` with a flush every 20000 bytes: after each piece.
    for ([_]usize{ 0, 20000, 40000 }) |at| {
        try w.interface.writeAll(in[at..@min(at + 20000, in.len)]);
        try w.interface.flush();
    }
    try w.finish();
    var direct = try Compress.init(gpa, .{ .quality = 6 });
    defer direct.deinit();
    const want = try stream(gpa, &direct, in, .{ .options = .{ .quality = 6 }, .size_hint = false, .flush_every = 20000, .metadata = 0 }, 4096);
    defer gpa.free(want);
    try testing.expectEqualSlices(u8, want, sink.written());
}

test "a prefix dictionary past the format's reach is refused" {
    const long = try testing.allocator.alloc(u8, Prepared.max_len + 1);
    defer testing.allocator.free(long);
    try testing.expectError(error.DictionaryTooLong, Prepared.init(testing.allocator, long));
}

test "a stream refused memory anywhere takes no other call, and a new one starts clean" {
    const gpa = testing.allocator;
    const in = try input(gpa, "text 6 3000");
    defer gpa.free(in);
    var buf: [256]u8 = undefined;
    for ([_]u4{ 0, 1, 2, 5, 10 }) |quality| {
        const options: Compressor.Options = .{ .quality = quality, .window_bits = 16 };
        const p: Params = .{ .options = options, .size_hint = false, .flush_every = 1000, .metadata = 0 };
        var direct = try Compress.init(gpa, options);
        defer direct.deinit();
        const want = try stream(gpa, &direct, in, p, 100);
        defer gpa.free(want);
        // Each allocation of the stream refused in turn.
        var refused: usize = 0;
        var index: usize = 0;
        while (true) : (index += 1) {
            var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = index });
            var s = Compress.init(failing.allocator(), options) catch continue;
            defer s.deinit();
            if (stream(gpa, &s, in, p, 100)) |whole| {
                defer gpa.free(whole);
                try testing.expectEqualSlices(u8, want, whole);
                break;
            } else |err| try testing.expectEqual(error.OutOfMemory, err);
            refused += 1;
            // Memory again: the stream is still over.
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectError(error.OutOfMemory, s.write(in, &buf));
            try testing.expectError(error.OutOfMemory, s.flush(&buf));
            try testing.expectError(error.OutOfMemory, s.metadata("x", &buf));
            try testing.expectError(error.OutOfMemory, s.finish(&buf));
            try s.reset(options);
            const again = try stream(gpa, &s, in, p, 100);
            defer gpa.free(again);
            try testing.expectEqualSlices(u8, want, again);
        }
        try testing.expect(refused > 0);
    }
}

test "the encoders release everything on allocation failure" {
    const in = try input(testing.allocator, "text 6 3000");
    defer testing.allocator.free(in);
    for ([_]u4{ 0, 1, 2, 4, 5, 9, 10, 11 }) |q| {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn once(gpa: std.mem.Allocator, data: []const u8, quality: u4) !void {
                var prep: Prepared = try .init(gpa, data[0..1000]);
                defer prep.deinit(gpa);
                var c = Compressor.init(gpa, .{ .quality = quality, .dictionary = &prep });
                defer c.deinit();
                var out: [4096]u8 = undefined;
                _ = try c.compress(data, &out);
                // A second stream on what the first left, at another quality.
                c.options.quality = if (quality == 11) 0 else quality + 1;
                _ = try c.compress(data[0..2000], &out);
                var s = try Compress.init(gpa, .{ .quality = quality, .window_bits = 16 });
                defer s.deinit();
                _ = try s.write(data, &out);
                _ = try s.finish(&out);
            }
        }.once, .{ in, q });
    }
}

test "a meta-block of many input blocks is looked at for UTF-8 once" {
    const gpa = testing.allocator;
    // Four input blocks of one text over and over: one meta-block.
    const text = try input(gpa, "text 7 1000");
    defer gpa.free(text);
    const in = try gpa.alloc(u8, 4 << 16);
    defer gpa.free(in);
    for (in, 0..) |*b, i| b.* = text[i % text.len];
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    var c = Compressor.init(gpa, .{ .quality = 10, .block_bits = 16 });
    defer c.deinit();
    metablock.testing.mode_bytes = 0;
    _ = try c.compress(in, out);
    try testing.expectEqual(in.len, metablock.testing.mode_bytes);
}

test "quality 11 keeps its tree from call to call, grown only for a longer input" {
    const gpa = testing.allocator;
    const text = try input(gpa, "text 7 5000");
    defer gpa.free(text);
    const out = try gpa.alloc(u8, Compressor.bound(text.len));
    defer gpa.free(out);
    var want: [2][8192]u8 = undefined;
    for ([_]u4{ 10, 11 }) |quality| {
        const lens = [_]usize{ 3000, 1000 };
        var n: [2]usize = undefined;
        for (lens, 0..) |len, i| {
            var fresh = Compressor.init(gpa, .{ .quality = quality });
            defer fresh.deinit();
            n[i] = try fresh.compress(text[0..len], &want[i]);
        }
        var c = Compressor.init(gpa, .{ .quality = quality });
        defer c.deinit();
        _ = try c.compress(text[0..lens[0]], out);
        const kept = c.encoder.?.hasher.impl.?.h10;
        for ([_]usize{ 1, 0 }) |i| {
            const written = try c.compress(text[0..lens[i]], out);
            try testing.expectEqualSlices(u8, want[i][0..n[i]], out[0..written]);
            const after = c.encoder.?.hasher.impl.?.h10;
            try testing.expectEqual(kept.forest, after.forest);
            try testing.expectEqual(kept.buckets, after.buckets);
        }
        _ = try c.compress(text, out);
        const grown = c.encoder.?.hasher.impl.?.h10;
        try testing.expect(grown.forest.len > kept.forest.len);
        try testing.expectEqual(kept.buckets, grown.buckets);
    }
}

test "a short input at qualities 10 and 11 empties its own buckets alone, and is a new encoder's stream" {
    const gpa = testing.allocator;
    const text = try input(gpa, "text 9 40000");
    defer gpa.free(text);
    const out = try gpa.alloc(u8, Compressor.bound(text.len));
    defer gpa.free(out);
    var want: [4096]u8 = undefined;
    for ([_]u4{ 10, 11 }) |quality| {
        var c = Compressor.init(gpa, .{ .quality = quality });
        defer c.deinit();
        for ([_]usize{ 1, 4, 37, 2048, text.len, 500, 2047 }) |len| {
            errdefer std.debug.print("quality {d}, {d} bytes\n", .{ quality, len });
            // From the text's end, so that what an earlier call stored is
            // other bytes at the same positions.
            const in = text[text.len - len ..];
            tree.testing.cleared = 0;
            const n = try c.compress(in, out);
            if (len > 2048) continue;
            try testing.expect(tree.testing.cleared <= len);
            var fresh = Compressor.init(gpa, .{ .quality = quality });
            defer fresh.deinit();
            const w = try fresh.compress(in, &want);
            try testing.expectEqualSlices(u8, want[0..w], out[0..n]);
        }
    }
}

test "qualities 10 and 11 search the static dictionary only where a word could be the longest match" {
    const gpa = testing.allocator;
    // A block of a hundred bytes, and a byte that differs after each.
    const block = try input(gpa, "noise 5 100");
    defer gpa.free(block);
    var in: [60 * 101]u8 = undefined;
    for (0..60) |i| {
        @memcpy(in[101 * i ..][0..100], block);
        in[101 * i + 100] = @intCast(i);
    }
    var out: [Compressor.bound(in.len)]u8 = undefined;
    for ([_]u4{ 10, 11 }) |quality| {
        var c = Compressor.init(gpa, .{ .quality = quality });
        defer c.deinit();
        tree.testing.searches = 0;
        _ = try c.compress(&in, &out);
        try testing.expect(tree.testing.searches > 0);
        try testing.expect(tree.testing.searches < in.len / 2);
    }
}
