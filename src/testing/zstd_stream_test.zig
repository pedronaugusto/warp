//! Resumable decoding across input and output boundaries.
const std = @import("std");
const testing = std.testing;
const zstd = @import("../zstd.zig");
const fixtures = @import("zstd_decode_test.zig");
const corpus = @import("corpus.zig");
const gen = @import("gen");
const shakedown = @import("shakedown");

fn windowSize(in: []const u8, format: zstd.Format) !usize {
    var at: usize = 0;
    var size: u64 = 0;
    while (at < in.len) {
        const head = try zstd.frameHeader(in[at..], format);
        if (head == .zstd) size = @max(size, head.zstd.window_size + head.zstd.blockMax());
        at += try zstd.frameLength(in[at..], format);
    }
    return @intCast(size);
}

fn chunked(gpa: std.mem.Allocator, in: []const u8, expected: []const u8, options: zstd.Decompress.Options, input_chunk: usize, output_chunk: usize) !void {
    const window = try gpa.alloc(u8, try windowSize(in, options.format));
    defer gpa.free(window);
    const state = try gpa.create(zstd.Decompress);
    defer gpa.destroy(state);
    state.* = .init(window, options);
    const out = try gpa.alloc(u8, expected.len + 1);
    defer gpa.free(out);
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        const step = try state.decode(in[ip..][0..@min(input_chunk, in.len - ip)], out[op..][0..@min(output_chunk, out.len - op)]);
        ip += step.in_len;
        op += step.out_len;
        if (step.status == .done) break;
        if (ip == in.len and step.status == .need_input) break;
        try testing.expect(step.in_len != 0 or step.out_len != 0 or step.status == .frame_end);
    }
    try state.finish();
    try testing.expectEqual(in.len, ip);
    try testing.expectEqualSlices(u8, expected, out[0..op]);
}

test "zstd streaming decode: captured frames, dictionaries and concatenation" {
    const gpa = testing.allocator;
    var dictionaries = try fixtures.Dictionaries.load(gpa);
    defer dictionaries.deinit(gpa);
    const captured = try corpus.Corpus.parse(fixtures.frames);
    var records = captured.records();
    while (records.next()) |record| {
        const plain = try fixtures.input(gpa, record.fields[2]);
        defer gpa.free(plain);
        const options: zstd.Decompress.Options = .{ .dictionaries = dictionaries.get(record.fields[3]), .format = if (std.mem.containsAtLeast(u8, record.fields[1], 1, "magicless")) .magicless else .standard };
        try chunked(gpa, record.fields[4], plain, options, 173, 1024);
    }
}

test "zstd streaming decode: single-byte chunks and sliding history" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 81, 20_000);
    defer gpa.free(in);
    var c = try zstd.Compressor.init(gpa, .{ .level = 6, .tuning = .{ .window_log = 10 }, .max_input = .fromRaw(in.len) });
    defer c.deinit();
    const encoded = try gpa.alloc(u8, zstd.Compressor.bound(in.len));
    defer gpa.free(encoded);
    const n = try c.compress(in, encoded, .{ .content_size = false });
    for ([_]usize{ 1, 7, 301, 8192 }) |input_chunk| for ([_]usize{ 1, 13, 1024, 4096 }) |output_chunk| {
        try chunked(gpa, encoded[0..n], in, .{}, input_chunk, output_chunk);
    };
}

test "zstd streaming decode: history stays in place while the next block fits after it" {
    const gpa = testing.allocator;
    const window_size = 1 << 20;
    const block_len = 128 << 10;
    const pairs = 1000;
    // A frame of a 1 MiB window: the window filled by RLE blocks, then
    // blocks of one byte, RLE and compressed.
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    try encoded.appendSlice(gpa, &.{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x50 });
    for (0..window_size / block_len) |_| try encoded.appendSlice(gpa, &.{ 0x02, 0x00, 0x10, 'x' });
    for (0..pairs) |_| try encoded.appendSlice(gpa, &.{ 0x0a, 0, 0, 'y', 0x1c, 0, 0, 0x08, 'z', 0 });
    const small_end = encoded.items.len;
    // A whole block, which does not fit after them, and an empty last one.
    try encoded.appendSlice(gpa, &.{ 0x02, 0x00, 0x10, 'w', 0x01, 0, 0 });

    const total = window_size + 2 * pairs + block_len;
    const expected = try gpa.alloc(u8, total);
    defer gpa.free(expected);
    const whole = try gpa.create(zstd.Decompressor);
    defer gpa.destroy(whole);
    whole.* = .init;
    try testing.expectEqual(@as(usize, total), (try whole.decompress(encoded.items, expected, .{})).out_len);

    const window = try gpa.alloc(u8, window_size + block_len);
    defer gpa.free(window);
    const state = try gpa.create(zstd.Decompress);
    defer gpa.destroy(state);
    state.* = .init(window, .{});
    const out = try gpa.alloc(u8, total);
    defer gpa.free(out);
    const small = try state.decode(encoded.items[0..small_end], out);
    try testing.expectEqual(@as(usize, window_size + 2 * pairs), small.out_len);
    try testing.expectEqual(@as(usize, window_size + 2 * pairs), state.history);
    const rest = try state.decode(encoded.items[small_end..], out[small.out_len..]);
    try testing.expectEqual(zstd.Decompress.Status.frame_end, rest.status);
    // It went to the window's front.
    try testing.expectEqual(@as(usize, block_len), state.history);
    try testing.expectEqualSlices(u8, expected, out[0 .. small.out_len + rest.out_len]);
}

/// Decode a frame of a 1 MiB window whose raw blocks have the lengths
/// `lens`, `repeats` times over, in a window `more` bytes past the least: how
/// many blocks changed the window anywhere but in their own place.
fn movingBlocks(gpa: std.mem.Allocator, lens: []const u24, repeats: usize, more: usize) !usize {
    var total: usize = 0;
    for (lens) |len| total += len * repeats;
    const in = try gen.alloc(gpa, .noise, 83, total);
    defer gpa.free(in);
    const window = try gpa.alloc(u8, (1 << 20) + (128 << 10) + more);
    defer gpa.free(window);
    @memset(window, 0);
    const before = try gpa.dupe(u8, window);
    defer gpa.free(before);
    const out = try gpa.alloc(u8, 128 << 10);
    defer gpa.free(out);
    const state = try gpa.create(zstd.Decompress);
    defer gpa.destroy(state);
    state.* = .init(window, .{});

    _ = try state.decode(&.{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x50 }, out);
    var at: usize = 0;
    var moving: usize = 0;
    for (0..repeats) |_| for (lens) |len| {
        var header: [3]u8 = undefined;
        std.mem.writeInt(u24, &header, len << 3, .little);
        _ = try state.decode(&header, out);
        const step = try state.decode(in[at..][0..len], out);
        try testing.expectEqualSlices(u8, in[at..][0..len], out[0..step.out_len]);
        at += len;
        const end = state.pending_end;
        if (!std.mem.eql(u8, before[0 .. end - len], window[0 .. end - len]) or !std.mem.eql(u8, before[end..], window[end..])) moving += 1;
        @memcpy(before, window);
    };
    return moving;
}

test "zstd streaming decode: the history moves at most once per window of output, and not at all with room for a second block" {
    const gpa = testing.allocator;
    const block_len = 128 << 10;
    // Whole blocks fill the least window to its end.
    try testing.expectEqual(@as(usize, 0), try movingBlocks(gpa, &.{block_len}, 32, 0));
    // Blocks that do not, 4 MiB of them, end each lap short of it.
    const uneven = [_]u24{ block_len, 1, block_len - 5000 };
    try testing.expect(try movingBlocks(gpa, &uneven, 16, 0) <= 4);
    try testing.expectEqual(@as(usize, 0), try movingBlocks(gpa, &uneven, 16, block_len));
}

test "zstd streaming decode: a match reaches a frame's window back into the last lap, and no further" {
    const gpa = testing.allocator;
    const window_size = 1 << 10;
    const last = 500;
    const in = try gen.alloc(gpa, .noise, 86, 2 * window_size + last);
    defer gpa.free(in);
    const state = try gpa.create(zstd.Decompress);
    defer gpa.destroy(state);
    var window: [2 * window_size]u8 = undefined;
    var out: [2 * window_size + last + 3]u8 = undefined;
    // Raw blocks, the third of which starts a lap: after one that filled the
    // window, whose history stays, and after one that did not, whose is moved.
    for ([_]usize{ window_size, 600 }) |second| for ([_]u16{ last - 1, last, last + 1, last + 2, last + 3, window_size, window_size + 1 }) |offset| {
        errdefer std.debug.print("second block {d}, offset {d}\n", .{ second, offset });
        state.* = .init(&window, .{});
        _ = try state.decode(&.{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00 }, &out);
        var at: usize = 0;
        for ([_]usize{ window_size, second, last }) |len| {
            var header: [3]u8 = undefined;
            std.mem.writeInt(u24, &header, @intCast(len << 3), .little);
            _ = try state.decode(&header, out[at..]);
            at += (try state.decode(in[at..][0..len], out[at..])).out_len;
        }
        try testing.expectEqual(@as(usize, last), state.history);
        // The last block: no literals, and one match of three bytes, whose
        // three codes are each a table's only one. The offset's bits end the
        // block, its top one where the stream's closing bit is.
        const value = offset + 3;
        var block = [_]u8{ 0x45, 0, 0, 0, 1, 0x54, 0, std.math.log2_int(u16, value), 0, 0, 0 };
        std.mem.writeInt(u16, block[9..11], value, .little);
        if (offset > window_size) {
            try testing.expectError(error.InvalidStream, state.decode(&block, out[at..]));
            continue;
        }
        const step = try state.decode(&block, out[at..]);
        try testing.expectEqual(zstd.Decompress.Status.frame_end, step.status);
        try testing.expectEqual(@as(usize, 3), step.out_len);
        try testing.expectEqualSlices(u8, in[0..at], out[0..at]);
        try testing.expectEqualSlices(u8, in[at - offset ..][0..3], out[at..][0..3]);
    };
}

test "zstd streaming decode: a window of any length past the least decodes the same" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 82, 60_000);
    defer gpa.free(in);
    const encoded = try gpa.alloc(u8, zstd.Compressor.bound(in.len));
    defer gpa.free(encoded);
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    const state = try gpa.create(zstd.Decompress);
    defer gpa.destroy(state);
    for ([_]i32{ 1, 6, 19 }) |level| {
        var c = try zstd.Compressor.init(gpa, .{ .level = level, .tuning = .{ .window_log = 10 }, .max_input = .fromRaw(in.len) });
        defer c.deinit();
        const n = try c.compress(in, encoded, .{ .content_size = false, .checksum = true });
        const least = try windowSize(encoded[0..n], .standard);
        for ([_]usize{ 0, 1, 31, 500, 1024, 1500, 9000, in.len }) |more| {
            errdefer std.debug.print("level {d}, {d} bytes past the least\n", .{ level, more });
            const window = try gpa.alloc(u8, least + more);
            defer gpa.free(window);
            state.* = .init(window, .{});
            const step = try state.decode(encoded[0..n], out);
            try testing.expectEqual(zstd.Decompress.Status.frame_end, step.status);
            try testing.expectEqualSlices(u8, in, out[0..step.out_len]);
        }
    }
}

test "zstd streaming decode: every prefix is truncated, reset clears errors" {
    const gpa = testing.allocator;
    const in = "truncation checks include header, block and checksum";
    var c = try zstd.Compressor.init(gpa, .{ .max_input = .fromRaw(in.len) });
    defer c.deinit();
    var encoded: [128]u8 = undefined;
    const n = try c.compress(in, &encoded, .{});
    var window: [1024]u8 = undefined;
    const state = try gpa.create(zstd.Decompress);
    defer gpa.destroy(state);
    state.* = .init(&window, .{ .frames = .one });
    var out: [128]u8 = undefined;
    for (0..n) |cut| {
        state.reset();
        const step = try state.decode(encoded[0..cut], &out);
        try testing.expectEqual(zstd.Decompress.Status.need_input, step.status);
        try testing.expectError(error.Truncated, state.finish());
    }
    state.reset();
    const done = try state.decode(encoded[0..n], &out);
    try testing.expectEqual(zstd.Decompress.Status.done, done.status);
    try state.finish();
    try testing.expectEqualSlices(u8, in, out[0..done.out_len]);
}

test "zstd streaming reader: buffered reads and codec errors" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 16, 200_000);
    defer gpa.free(in);
    var c = try zstd.Compressor.init(gpa, .{ .level = 3, .max_input = .fromRaw(in.len) });
    defer c.deinit();
    const encoded = try gpa.alloc(u8, zstd.Compressor.bound(in.len));
    defer gpa.free(encoded);
    const n = try c.compress(in, encoded, .{});
    const window = try gpa.alloc(u8, 4096 + try windowSize(encoded[0..n], .standard));
    defer gpa.free(window);
    const reader = try gpa.create(zstd.Decompress.Reader);
    defer gpa.destroy(reader);
    var input: std.Io.Reader = .fixed(encoded[0..n]);
    reader.* = .init(&input, window, .{});
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    for (out) |*b| b.* = try reader.interface.takeByte();
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
    try testing.expectEqualSlices(u8, in, out);
    input = .fixed(encoded[0 .. n - 1]);
    reader.* = .init(&input, window, .{});
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.ReadFailed, reader.interface.streamRemaining(&sink.writer));
    try testing.expectEqual(error.Truncated, reader.err().?);
}

test "zstd streaming reader: more asked than its buffer holds is refused with every byte kept" {
    const gpa = testing.allocator;
    var in: [5008]u8 = @splat('x');
    in[5000..].* = "\nsecond\n".*;
    var c = try zstd.Compressor.init(gpa, .{ .max_input = .fromRaw(in.len) });
    defer c.deinit();
    var encoded: [zstd.Compressor.bound(in.len)]u8 = undefined;
    const n = try c.compress(&in, &encoded, .{});
    const window = try gpa.alloc(u8, 4096 + try windowSize(encoded[0..n], .standard));
    defer gpa.free(window);
    const reader = try gpa.create(zstd.Decompress.Reader);
    defer gpa.destroy(reader);
    var input: std.Io.Reader = .fixed(encoded[0..n]);
    reader.* = .init(&input, window, .{});
    try testing.expectError(error.StreamTooLong, reader.interface.takeDelimiter('\n'));
    try testing.expectEqual(@as(usize, 4096), reader.interface.bufferedLen());
    var got: [in.len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&got);
    try testing.expectEqual(in.len, try reader.interface.streamRemaining(&writer));
    try testing.expectEqualSlices(u8, &in, writer.buffered());
}

fn property(_: void, case: *shakedown.Case) anyerror!void {
    const in = try shakedown.gen.string(case.source, case.gpa, .{ .kind = .bytes, .min_len = 0, .max_len = 4096, .average = 512 });
    defer case.gpa.free(in);
    var c = try zstd.Compressor.init(case.gpa, .{ .max_input = .fromRaw(in.len) });
    defer c.deinit();
    const encoded = try case.gpa.alloc(u8, zstd.Compressor.bound(in.len));
    defer case.gpa.free(encoded);
    const n = try c.compress(in, encoded, .{});
    try chunked(case.gpa, encoded[0..n], in, .{}, shakedown.gen.intRange(case.source, usize, 1, 257), shakedown.gen.intRange(case.source, usize, 1, 257));
    const stream = try streamEncode(case.gpa, in, .{ .pledged_size = .fromRaw(in.len) }, shakedown.gen.intRange(case.source, usize, 1, 257), shakedown.gen.intRange(case.source, usize, 1, 257));
    defer case.gpa.free(stream);
    try testing.expectEqualSlices(u8, encoded[0..n], stream);
}

test "zstd streaming decode: chunking property" {
    try shakedown.check(testing.allocator, {}, property, .{ .cases = 100, .seed = 0x44ce03 });
}

fn streamEncode(gpa: std.mem.Allocator, in: []const u8, options: zstd.Compress.Options, input_chunk: usize, output_chunk: usize) ![]u8 {
    var s = try zstd.Compress.init(gpa, options);
    defer s.deinit();
    var encoded: std.ArrayList(u8) = .empty;
    errdefer encoded.deinit(gpa);
    const buffer = try gpa.alloc(u8, output_chunk);
    defer gpa.free(buffer);
    var ip: usize = 0;
    while (ip < in.len) {
        const step = try s.write(in[ip..][0..@min(input_chunk, in.len - ip)], buffer);
        ip += step.in_len;
        try encoded.appendSlice(gpa, buffer[0..step.out_len]);
        try testing.expect(step.in_len != 0 or step.out_len != 0);
    }
    while (true) {
        const drain = try s.finish(buffer);
        try encoded.appendSlice(gpa, buffer[0..drain.out_len]);
        if (drain.done) break;
    }
    return encoded.toOwnedSlice(gpa);
}

test "zstd streaming encode: chunking and whole-buffer engines agree" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 12, 300_000);
    defer gpa.free(in);
    const out = try gpa.alloc(u8, zstd.Compressor.bound(in.len));
    defer gpa.free(out);
    for ([_]i32{ -5, 1, 3, 6, 9, 13, 16, 19, 22 }) |level| {
        const options: zstd.Compress.Options = .{ .level = level, .pledged_size = .fromRaw(in.len) };
        var c = try zstd.Compressor.init(gpa, .{ .level = level, .max_input = .fromRaw(in.len) });
        defer c.deinit();
        const n = try c.compress(in, out, .{});
        for ([_]usize{ 1, 257, 8192, in.len }) |chunk| {
            const encoded = try streamEncode(gpa, in, options, chunk, 307);
            defer gpa.free(encoded);
            try testing.expectEqualSlices(u8, out[0..n], encoded);
            try chunked(gpa, encoded, in, .{}, 301, 509);
        }
    }
}

test "zstd streaming encode: flush, unknown sizes, magicless and reset" {
    const gpa = testing.allocator;
    var s = try zstd.Compress.init(gpa, .{ .level = 6, .tuning = .{ .window_log = 10 }, .frame = .{ .format = .magicless } });
    defer s.deinit();
    const in = try gen.alloc(gpa, .text, 74, 20_000);
    defer gpa.free(in);
    var output: [256]u8 = undefined;
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    for (0..2) |_| {
        encoded.clearRetainingCapacity();
        var ip: usize = 0;
        while (ip < in.len) {
            const step = try s.write(in[ip..][0..@min(317, in.len - ip)], &output);
            ip += step.in_len;
            try encoded.appendSlice(gpa, output[0..step.out_len]);
            while (true) {
                const flushed = try s.flush(&output);
                try encoded.appendSlice(gpa, output[0..flushed.out_len]);
                if (flushed.done) break;
            }
        }
        while (true) {
            const finished = try s.finish(&output);
            try encoded.appendSlice(gpa, output[0..finished.out_len]);
            if (finished.done) break;
        }
        try chunked(gpa, encoded.items, in, .{ .format = .magicless }, 1, 13);
        try testing.expectError(error.Finished, s.write("x", &output));
        s.reset();
    }
}

test "zstd streaming encode: attached dictionaries preserve whole-buffer parity and sliding history" {
    const gpa = testing.allocator;
    var dictionaries = try fixtures.Dictionaries.load(gpa);
    defer dictionaries.deinit(gpa);
    const in = try gen.alloc(gpa, .json, 4, 20_000);
    defer gpa.free(in);
    var raw = zstd.Dictionary.raw(in[0..4096]);
    var out: [24_000]u8 = undefined;
    const choices = [_]*const zstd.Dictionary{ &raw, dictionaries.values[0] };
    for (choices) |dictionary| for ([_]i32{ 1, 3, 9, 19 }) |level| {
        const tuning: zstd.Tuning = .{ .window_log = 10 };
        var c = try zstd.Compressor.init(gpa, .{ .level = level, .tuning = tuning, .dictionary = dictionary, .max_input = .fromRaw(in.len) });
        defer c.deinit();
        const n = try c.compress(in, &out, .{});
        const encoded = try streamEncode(gpa, in, .{ .level = level, .tuning = tuning, .dictionary = dictionary, .pledged_size = .fromRaw(in.len) }, 7, 13);
        defer gpa.free(encoded);
        try testing.expectEqualSlices(u8, out[0..n], encoded);
        try chunked(gpa, encoded, in, .{ .dictionaries = &.{dictionary} }, 1, 1);
    };
}

test "zstd streaming encode: long-distance state survives chunking and window compaction" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .noise, 78, 600_000);
    defer gpa.free(in);
    @memcpy(in[400_000..], in[0..200_000]);
    const out = try gpa.alloc(u8, zstd.Compressor.bound(in.len));
    defer gpa.free(out);
    for ([_]i32{ 1, 19 }) |level| {
        const tuning: zstd.Tuning = .{ .long_distance = true, .window_log = 19 };
        var c = try zstd.Compressor.init(gpa, .{ .level = level, .tuning = tuning, .max_input = .fromRaw(in.len) });
        defer c.deinit();
        const n = try c.compress(in, out, .{});
        const encoded = try streamEncode(gpa, in, .{ .level = level, .tuning = tuning, .pledged_size = .fromRaw(in.len) }, 307, 257);
        defer gpa.free(encoded);
        try testing.expectEqualSlices(u8, out[0..n], encoded);
        try chunked(gpa, encoded, in, .{}, 509, 1024);
    }
}

test "zstd streaming encode: other content follows a run longer than the window" {
    const gpa = testing.allocator;
    const in = try gpa.alloc(u8, 200_000);
    defer gpa.free(in);
    @memset(in[0..160_000], 0);
    gen.fill(.text, 31, in[160_000..]);
    for ([_]i32{ 18, 19, 22 }) |level| for ([_]u5{ 10, 14 }) |window_log| {
        const encoded = try streamEncode(gpa, in, .{ .level = level, .tuning = .{ .window_log = window_log } }, 4096, 4096);
        defer gpa.free(encoded);
        try chunked(gpa, encoded, in, .{}, 509, 1024);
    };
}

test "zstd streaming encode: a block to search follows a window of blocks too short to" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 32, 8000);
    defer gpa.free(in);
    const flushes = 1000;
    for ([_]struct { level: i32, min_match: ?u3, piece: usize }{
        .{ .level = 19, .min_match = null, .piece = 7 },
        .{ .level = 16, .min_match = 4, .piece = 6 },
        .{ .level = 22, .min_match = null, .piece = 1 },
    }) |case| {
        var s = try zstd.Compress.init(gpa, .{ .level = case.level, .tuning = .{ .window_log = 10, .min_match = case.min_match } });
        defer s.deinit();
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(gpa);
        var buffer: [4096]u8 = undefined;
        var ip: usize = 0;
        // A window's worth and more in blocks of `piece`, then the rest.
        for (0..flushes * 7 / case.piece) |_| {
            const step = try s.write(in[ip..][0..case.piece], &buffer);
            try testing.expectEqual(case.piece, step.in_len);
            ip += step.in_len;
            try encoded.appendSlice(gpa, buffer[0..step.out_len]);
            const flushed = try s.flush(&buffer);
            try testing.expect(flushed.done);
            try encoded.appendSlice(gpa, buffer[0..flushed.out_len]);
        }
        while (ip < in.len) {
            const step = try s.write(in[ip..], &buffer);
            ip += step.in_len;
            try encoded.appendSlice(gpa, buffer[0..step.out_len]);
        }
        while (true) {
            const finished = try s.finish(&buffer);
            try encoded.appendSlice(gpa, buffer[0..finished.out_len]);
            if (finished.done) break;
        }
        try chunked(gpa, encoded.items, in, .{}, 509, 1024);
    }
}

test "zstd streaming encode: other content follows a window of long-distance matches" {
    const gpa = testing.allocator;
    const period = 16 << 10;
    const in = try gen.alloc(gpa, .noise, 33, (1 << 20) + 50_000);
    defer gpa.free(in);
    for (period..1 << 20) |i| in[i] = in[i - period];
    for ([_]i32{ 16, 19 }) |level| {
        const encoded = try streamEncode(gpa, in, .{ .level = level, .tuning = .{ .long_distance = true, .window_log = 17 } }, 65_536, 65_536);
        defer gpa.free(encoded);
        try chunked(gpa, encoded, in, .{}, 65_536, 65_536);
    }
}

test "zstd streaming encode: pledge mismatch and single-byte finish" {
    const gpa = testing.allocator;
    var s = try zstd.Compress.init(gpa, .{ .pledged_size = .fromRaw(3) });
    defer s.deinit();
    var output: [128]u8 = undefined;
    _ = try s.write("ab", &output);
    try testing.expectError(error.SizeMismatch, s.finish(&output));
    s.reset();
    const encoded = try streamEncode(gpa, "abc", .{ .pledged_size = .fromRaw(3) }, 1, 1);
    defer gpa.free(encoded);
    try chunked(gpa, encoded, "abc", .{}, 1, 1);
}

test "zstd streaming writer: buffered, unbuffered and splatted input" {
    const gpa = testing.allocator;
    for ([_]usize{ 0, 13, 4096 }) |buffer_len| {
        var s = try zstd.Compress.init(gpa, .{ .pledged_size = .fromRaw(13) });
        defer s.deinit();
        var sink: std.Io.Writer.Allocating = .init(gpa);
        defer sink.deinit();
        var buffer: [4096]u8 = undefined;
        var writer: zstd.Compress.Writer = .init(&s, &sink.writer, buffer[0..buffer_len]);
        try writer.interface.writeAll("start");
        try writer.interface.splatByteAll('x', 8);
        try writer.finish();
        try chunked(gpa, sink.written(), "startxxxxxxxx", .{}, 1, 1);
    }
}

fn initStream(gpa: std.mem.Allocator) !void {
    var no_resize = shakedown.alloc.NoResize.init(gpa);
    var s = try zstd.Compress.init(no_resize.allocator(), .{ .level = 6, .pledged_size = .fromRaw(2000) });
    defer s.deinit();
    var in: [2000]u8 = @splat('a');
    var out: [32]u8 = undefined;
    _ = try s.write(&in, &out);
    while (!(try s.finish(&out)).done) {}
}

test "zstd streaming encode: allocation failures and caller storage" {
    try testing.checkAllAllocationFailures(testing.allocator, initStream, .{});
    const options: zstd.Compress.Options = .{ .level = 6, .pledged_size = .fromRaw(37) };
    const buffer = try testing.allocator.alignedAlloc(u8, .@"64", zstd.Compress.memory(options));
    defer testing.allocator.free(buffer);
    var s: zstd.Compress = try .initBuffer(buffer, options);
    defer s.deinit();
    var out: [128]u8 = undefined;
    const in: [37]u8 = @splat('z');
    _ = try s.write(&in, &out);
    try testing.expect((try s.finish(&out)).done);
    var counter: testing.FailingAllocator = .init(testing.allocator, .{});
    var owned = try zstd.Compress.init(counter.allocator(), options);
    defer owned.deinit();
    try testing.expectEqual(zstd.Compress.memory(options), counter.allocated_bytes);
    const allocations = counter.allocations;
    _ = try owned.write(&in, &out);
    _ = try owned.finish(&out);
    owned.reset();
    try testing.expectEqual(allocations, counter.allocations);
}

/// All of `in` decoded in pieces, over a window of `history` bytes and one
/// block, into `out`: how many bytes were given, and how it ended.
fn taken(gpa: std.mem.Allocator, in: []const u8, history: usize, options: zstd.Decompress.Options, out: []u8) !struct { usize, zstd.Decompress.Error!void } {
    const window = try gpa.alloc(u8, history + (128 << 10));
    defer gpa.free(window);
    const state = try gpa.create(zstd.Decompress);
    defer gpa.destroy(state);
    state.* = .init(window, options);
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        const step = state.decode(in[ip..][0..@min(4099, in.len - ip)], out[op..][0..@min(1021, out.len - op)]) catch |err| {
            // The refusal stands.
            try testing.expectError(err, state.decode(&.{}, &.{}));
            return .{ op, err };
        };
        ip += step.in_len;
        op += step.out_len;
        if (step.status == .done or (ip == in.len and step.status == .need_input)) return .{ op, state.finish() };
        try testing.expect(step.in_len != 0 or step.out_len != 0 or step.status == .frame_end);
    }
}

/// `in` as an encoder with a window of 8 MiB writes it, its size stated or not.
fn wideFrame(gpa: std.mem.Allocator, in: []const u8, sized: bool) ![]u8 {
    const encoded = try streamEncode(gpa, in, .{ .tuning = .{ .window_log = 23 }, .pledged_size = if (sized) .fromRaw(in.len) else null }, 8192, 8192);
    errdefer gpa.free(encoded);
    const head = try zstd.frameHeader(encoded, .standard);
    try testing.expectEqual(sized, head.zstd.content_size != null);
    if (!sized) try testing.expectEqual(@as(u64, 8 << 20), head.zstd.window_size);
    return encoded;
}

test "zstd streaming decode: max_output takes a wide window's frame in the room of its content, and not a byte more" {
    const gpa = testing.allocator;
    // The second half is one match, as far back as the first byte.
    const in = try gen.alloc(gpa, .noise, 91, 600_000);
    defer gpa.free(in);
    @memcpy(in[300_000..], in[0..300_000]);
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    for ([_]bool{ false, true }) |sized| {
        const encoded = try wideFrame(gpa, in, sized);
        defer gpa.free(encoded);
        // The match was found.
        try testing.expect(encoded.len < 310_000);
        {
            const n, const ended = try taken(gpa, encoded, in.len, .{ .max_output = .fromRaw(in.len) }, out);
            try ended;
            try testing.expectEqualSlices(u8, in, out[0..n]);
        }
        var diag: zstd.Diagnostic = .{};
        const n, const ended = try taken(gpa, encoded, in.len, .{ .max_output = .fromRaw(in.len - 1), .diagnostic = &diag }, out);
        try testing.expectError(error.OutputTooLarge, ended);
        try testing.expectEqual(zstd.Diagnostic.Reason.output_too_large, diag.reason);
        // A size stated is refused at the header, one that is not at the
        // block that goes past the limit.
        try testing.expectEqual(sized, n == 0);
        try testing.expectEqual(sized, diag.offset.raw() == 0);
        try testing.expectEqualSlices(u8, in[0..n], out[0..n]);
    }
    // Without it the same room is refused, as it was.
    const encoded = try wideFrame(gpa, in, false);
    defer gpa.free(encoded);
    const n, const ended = try taken(gpa, encoded, in.len, .{}, out);
    try testing.expectEqual(@as(usize, 0), n);
    try testing.expectError(error.WindowTooLarge, ended);
    // And with it one that holds less than the limit.
    try testing.expectError(error.WindowTooLarge, (try taken(gpa, encoded, in.len - 1, .{ .max_output = .fromRaw(in.len) }, out))[1]);
}

test "zstd streaming decode: max_output keeps a dictionary in reach of a wide window's frame to its last byte" {
    const gpa = testing.allocator;
    var dictionaries = try fixtures.Dictionaries.load(gpa);
    defer dictionaries.deinit(gpa);
    const bytes = try gen.alloc(gpa, .noise, 94, 32 << 10);
    defer gpa.free(bytes);
    var raw = zstd.Dictionary.raw(bytes);
    const noise = try gen.alloc(gpa, .noise, 95, 200_000);
    defer gpa.free(noise);
    for ([_]*const zstd.Dictionary{ &raw, dictionaries.values[0] }) |dictionary| for ([_]bool{ false, true }) |sized| {
        // The dictionary again, blocks after the frame's first byte.
        const in = try std.mem.concat(gpa, u8, &.{ noise, dictionary.content });
        defer gpa.free(in);
        const encoded = try streamEncode(gpa, in, .{ .tuning = .{ .window_log = 23 }, .dictionary = dictionary, .pledged_size = if (sized) .fromRaw(in.len) else null }, 8192, 8192);
        defer gpa.free(encoded);
        // Matches in the dictionary are all it holds of that.
        try testing.expect(encoded.len < noise.len + dictionary.content.len / 8);
        const out = try gpa.alloc(u8, in.len);
        defer gpa.free(out);
        {
            const n, const ended = try taken(gpa, encoded, in.len, .{ .max_output = .fromRaw(in.len), .dictionaries = &.{dictionary} }, out);
            try ended;
            try testing.expectEqualSlices(u8, in, out[0..n]);
        }
        const n, const ended = try taken(gpa, encoded, in.len - 1, .{ .max_output = .fromRaw(in.len - 1), .dictionaries = &.{dictionary} }, out);
        try testing.expectError(error.OutputTooLarge, ended);
        try testing.expectEqualSlices(u8, in[0..n], out[0..n]);
    };
}

test "zstd streaming decode: max_output counts over all the frames, until the decoder is reset" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 92, 5000);
    defer gpa.free(in);
    const one = try wideFrame(gpa, in, false);
    defer gpa.free(one);
    const two = try std.mem.concat(gpa, u8, &.{ one, one });
    defer gpa.free(two);
    const out = try gpa.alloc(u8, 2 * in.len);
    defer gpa.free(out);
    {
        const n, const ended = try taken(gpa, two, 2 * in.len, .{ .max_output = .fromRaw(2 * in.len) }, out);
        try ended;
        try testing.expectEqual(2 * in.len, n);
        try testing.expectEqualSlices(u8, in, out[in.len..]);
    }
    const n, const ended = try taken(gpa, two, 2 * in.len, .{ .max_output = .fromRaw(2 * in.len - 1) }, out);
    try testing.expectError(error.OutputTooLarge, ended);
    try testing.expectEqual(in.len, n);

    const window = try gpa.alloc(u8, in.len + (128 << 10));
    defer gpa.free(window);
    const state = try gpa.create(zstd.Decompress);
    defer gpa.destroy(state);
    state.* = .init(window, .{ .max_output = .fromRaw(in.len) });
    for (0..2) |_| {
        const step = try state.decode(one, out);
        try testing.expectEqual(in.len, step.out_len);
        try testing.expectError(error.OutputTooLarge, state.decode(one, out));
        state.reset();
    }
}

test "zstd streaming decode: max_output of nothing takes empty frames alone, and past the window it changes nothing" {
    const gpa = testing.allocator;
    var out: [1]u8 = undefined;
    const empty = try wideFrame(gpa, "", false);
    defer gpa.free(empty);
    const none, const ended = try taken(gpa, empty, 0, .{ .max_output = .fromRaw(0) }, &out);
    try ended;
    try testing.expectEqual(@as(usize, 0), none);
    const byte = try wideFrame(gpa, "x", false);
    defer gpa.free(byte);
    try testing.expectError(error.OutputTooLarge, (try taken(gpa, byte, 0, .{ .max_output = .fromRaw(0) }, &out))[1]);

    // A window narrower than the limit goes round as without one.
    const in = try gen.alloc(gpa, .json, 93, 400_000);
    defer gpa.free(in);
    const narrow = try streamEncode(gpa, in, .{ .tuning = .{ .window_log = 12 } }, 8192, 8192);
    defer gpa.free(narrow);
    try chunked(gpa, narrow, in, .{ .max_output = .fromRaw(in.len) }, 173, 1024);
}
