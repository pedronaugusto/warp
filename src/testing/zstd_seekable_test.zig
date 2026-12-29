//! Seek table validation, independent frames and random-access ranges.
const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const zstd = @import("../zstd.zig");
const frame = @import("../zstd/frame.zig");
const gen = @import("gen");
const FailsOnce = @import("FailsOnce.zig");

fn encode(gpa: std.mem.Allocator, in: []const u8, checksum: bool, chunk: usize) ![]u8 {
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    var writer = try zstd.seekable.Writer.init(gpa, &sink.writer, .{ .frame_len = .fromRaw(1024), .max_frames = 24, .checksum = checksum });
    defer writer.deinit();
    var at: usize = 0;
    while (at < in.len) {
        const n = @min(chunk, in.len - at);
        try writer.interface.writeAll(in[at..][0..n]);
        at += n;
    }
    try writer.finish();
    return gpa.dupe(u8, sink.written());
}

test "zstd seekable: frame indexing, arbitrary ranges and chunking invariance" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 17, 20_000);
    defer gpa.free(in);
    const reader = try gpa.create(zstd.seekable.Reader);
    defer gpa.destroy(reader);
    var window: [1024]u8 = undefined;
    var out: [20_000]u8 = undefined;
    for ([_]bool{ true, false }) |checksum| {
        const encoded = try encode(gpa, in, checksum, 307);
        defer gpa.free(encoded);
        const again = try encode(gpa, in, checksum, 1);
        defer gpa.free(again);
        try testing.expectEqualSlices(u8, encoded, again);
        var index = try zstd.seekable.Index.init(gpa, encoded);
        defer index.deinit();
        try testing.expectEqual(@as(u64, in.len), index.content_size);
        try testing.expectEqual(@as(usize, 20), index.entries.len);
        reader.* = .init(&index, &window, .{});
        try testing.expectEqual(in.len, try reader.read(0, &out));
        try testing.expectEqualSlices(u8, in, &out);
        for ([_]usize{ 0, 1, 1023, 1024, 1501, 19_999, 20_000 }) |offset| {
            const n = try reader.read(offset, out[0..17]);
            try testing.expectEqual(@min(17, in.len - offset), n);
            try testing.expectEqualSlices(u8, in[offset..][0..n], out[0..n]);
        }
        try testing.expectError(error.FrameOutOfRange, reader.readFrame(20, &out));
        var d: zstd.Decompressor = .init;
        const all = try d.decompress(encoded, &out, .{});
        try testing.expectEqual(encoded.len, all.in_len);
        try testing.expectEqualSlices(u8, in, &out);
        // Ignore the footer's two unused bits; refuse reserved bits.
        encoded[encoded.len - 5] |= 3;
        var valid = try zstd.seekable.Index.init(gpa, encoded);
        valid.deinit();
        encoded[encoded.len - 5] |= 4;
        try testing.expectError(error.InvalidSeekTable, zstd.seekable.Index.init(gpa, encoded));
    }
}

test "zstd seekable: a range's whole frames are decoded where they are wanted" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 18, 5000);
    defer gpa.free(in);
    const encoded = try encode(gpa, in, true, 307);
    defer gpa.free(encoded);
    var index = try zstd.seekable.Index.init(gpa, encoded);
    defer index.deinit();
    const reader = try gpa.create(zstd.seekable.Reader);
    defer gpa.destroy(reader);
    var window: [1024]u8 = @splat(0xaa);
    var out: [5000]u8 = undefined;
    reader.* = .init(&index, &window, .{});
    // All five frames, the last shorter: none goes by way of the buffer.
    try testing.expectEqual(in.len, try reader.read(0, &out));
    try testing.expectEqualSlices(u8, in, &out);
    try testing.expect(std.mem.allEqual(u8, &window, 0xaa));
    // A buffer shorter than a frame is refused, wherever the frame goes.
    reader.* = .init(&index, window[0..1023], .{});
    try testing.expectError(error.OutputTooSmall, reader.read(0, &out));
}

test "zstd seekable: the buffer is free between reads, for the caller and for other readers" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 19, 5000);
    defer gpa.free(in);
    const other = try gen.alloc(gpa, .text, 20, 5000);
    defer gpa.free(other);
    const encoded = try encode(gpa, in, true, 307);
    defer gpa.free(encoded);
    const encoded_other = try encode(gpa, other, true, 307);
    defer gpa.free(encoded_other);
    var index = try zstd.seekable.Index.init(gpa, encoded);
    defer index.deinit();
    var index_other = try zstd.seekable.Index.init(gpa, encoded_other);
    defer index_other.deinit();
    const readers = try gpa.create([2]zstd.seekable.Reader);
    defer gpa.destroy(readers);
    var buffer: [1024]u8 = undefined;
    var out: [2000]u8 = undefined;
    readers.* = .{ .init(&index, &buffer, .{}), .init(&index_other, &buffer, .{}) };
    for ([_]usize{ 0, 64, 128, 100, 1000, 1024, 1100, 4990 }) |offset| {
        for (readers, [_][]const u8{ in, other }) |*reader, want| {
            const n = try reader.read(offset, out[0..64]);
            try testing.expectEqualSlices(u8, want[offset..@min(want.len, offset + 64)], out[0..n]);
        }
        @memset(&buffer, 0xaa);
        const n = try readers[0].read(offset, &out);
        try testing.expectEqualSlices(u8, in[offset..@min(in.len, offset + out.len)], out[0..n]);
        // The buffer as the output of a whole frame.
        try testing.expectEqual(@as(usize, 1024), try readers[0].readFrame(1, &buffer));
        try testing.expectEqualSlices(u8, in[1024..2048], &buffer);
    }
}

test "zstd seekable: a whole frame is read over its own compressed bytes" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .noise, 21, 1024);
    defer gpa.free(in);
    const encoded = try encode(gpa, in, true, 307);
    defer gpa.free(encoded);
    var index = try zstd.seekable.Index.init(gpa, encoded);
    defer index.deinit();
    const reader = try gpa.create(zstd.seekable.Reader);
    defer gpa.destroy(reader);
    var buffer: [1024]u8 = undefined;
    reader.* = .init(&index, &buffer, .{});
    // What does not compress is longer encoded than decoded.
    try testing.expect(encoded.len > in.len);
    try testing.expectEqual(in.len, try reader.read(0, encoded[0..in.len]));
    try testing.expectEqualSlices(u8, in, encoded[0..in.len]);
}

test "zstd seekable: every missing footer byte, altered sizes and checksum failures" {
    const gpa = testing.allocator;
    const encoded = try encode(gpa, "frame with its checksum in the seek table", true, 1);
    defer gpa.free(encoded);
    for (0..encoded.len) |len| {
        if (zstd.seekable.Index.init(gpa, encoded[0..len])) |value| {
            var index = value;
            index.deinit();
            return error.AcceptedTruncation;
        } else |_| {}
    }
    const reader = try gpa.create(zstd.seekable.Reader);
    defer gpa.destroy(reader);
    var window: [128]u8 = undefined;
    const table_start = encoded.len - 29;
    encoded[table_start + 16] ^= 1;
    var index = try zstd.seekable.Index.init(gpa, encoded);
    defer index.deinit();
    reader.* = .init(&index, &window, .{});
    try testing.expectError(error.ChecksumMismatch, reader.read(0, &window));
    encoded[table_start + 8] ^= 1;
    try testing.expectError(error.InvalidSeekTable, zstd.seekable.Index.init(gpa, encoded));
}

fn allocation(gpa: std.mem.Allocator) !void {
    var output: [256]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&output);
    var writer = try zstd.seekable.Writer.init(gpa, &sink, .{ .frame_len = .fromRaw(64), .max_frames = 2 });
    defer writer.deinit();
    try writer.interface.writeAll("dictionary-free seekable frames");
    try writer.finish();
    var index = try zstd.seekable.Index.init(gpa, sink.buffered());
    defer index.deinit();
}

test "zstd seekable: exact allocation, failures and caller entries" {
    var allocator: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(allocator.allocator(), allocation, .{});
    const options: zstd.seekable.Writer.Options = .{ .frame_len = .fromRaw(64), .max_frames = 2 };
    var counter: testing.FailingAllocator = .init(testing.allocator, .{});
    var output: [256]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&output);
    var writer = try zstd.seekable.Writer.init(counter.allocator(), &sink, options);
    defer writer.deinit();
    try testing.expectEqual(zstd.seekable.Writer.memory(options), counter.allocated_bytes);
    const count = counter.allocations;
    try writer.interface.writeAll("hello");
    try writer.finish();
    try testing.expectEqual(count, counter.allocations);
    var entries: [1]zstd.seekable.Entry = undefined;
    var index = try zstd.seekable.Index.initBuffer(&entries, sink.buffered());
    defer index.deinit();
    try testing.expectEqual(@sizeOf(zstd.seekable.Entry), try zstd.seekable.Index.memory(sink.buffered()));
    try testing.expectEqual(@as(u64, 5), index.content_size);
}

test "zstd seekable: a writer in caller memory refuses the options an allocated one does" {
    var output: [16]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&output);
    const buffer = try testing.allocator.alignedAlloc(u8, .@"64", zstd.seekable.Writer.memory(.{ .frame_len = .fromRaw(1), .max_frames = 1 }));
    defer testing.allocator.free(buffer);
    for ([_]zstd.seekable.Writer.Options{
        .{ .frame_len = .fromRaw(0), .max_frames = 1 },
        .{ .frame_len = .fromRaw((1 << 30) + 1), .max_frames = 1 },
        .{ .frame_len = .fromRaw(1), .max_frames = std.math.maxInt(u32) },
    }) |options| {
        try testing.expectError(error.InvalidOptions, zstd.seekable.Writer.init(testing.allocator, &sink, options));
        try testing.expectError(error.InvalidOptions, zstd.seekable.Writer.initBuffer(buffer, &sink, options));
        try testing.expectEqual(std.math.maxInt(usize), zstd.seekable.Writer.memory(options));
    }
}

test "zstd seekable: output and frame-capacity failures are sticky" {
    const gpa = testing.allocator;
    var output: [2]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&output);
    var writer = try zstd.seekable.Writer.init(gpa, &sink, .{ .frame_len = .fromRaw(64), .max_frames = 1 });
    defer writer.deinit();
    try writer.interface.writeAll("hello");
    try testing.expectError(error.WriteFailed, writer.finish());
    try testing.expectEqual(error.OutputFailed, writer.err().?);
    try testing.expectError(error.WriteFailed, writer.finish());
    var large: [256]u8 = undefined;
    var enough: std.Io.Writer = .fixed(&large);
    var capped = try zstd.seekable.Writer.init(gpa, &enough, .{ .frame_len = .fromRaw(1), .max_frames = 1 });
    defer capped.deinit();
    try testing.expectError(error.WriteFailed, capped.interface.writeAll("three"));
    try testing.expectEqual(error.TooManyFrames, capped.err().?);
}

test "zstd seekable: a flush after the seek table could not be written fails too" {
    // The frame is one write; the one after it is the table's.
    var output: FailsOnce = .init(&.{}, 1);
    var writer = try zstd.seekable.Writer.init(testing.allocator, &output.writer, .{ .frame_len = .fromRaw(64), .max_frames = 4 });
    defer writer.deinit();
    try writer.interface.writeAll("hello");
    try testing.expectError(error.WriteFailed, writer.finish());
    for (0..2) |_| {
        try testing.expectError(error.WriteFailed, writer.interface.flush());
        try testing.expectError(error.WriteFailed, writer.interface.writeAll("more"));
        try testing.expectError(error.WriteFailed, writer.finish());
        try testing.expectEqual(error.OutputFailed, writer.err().?);
    }
}

fn property(_: void, case: *shakedown.Case) !void {
    const in = try shakedown.gen.string(case.source, case.gpa, .{ .kind = .bytes, .min_len = 0, .max_len = 8192, .average = 2048 });
    const encoded = try encode(case.gpa, in, shakedown.gen.boolean(case.source), shakedown.gen.intRange(case.source, usize, 1, 128));
    var index = try zstd.seekable.Index.init(case.gpa, encoded);
    defer index.deinit();
    const reader = try case.gpa.create(zstd.seekable.Reader);
    var window: [1024]u8 = undefined;
    reader.* = .init(&index, &window, .{});
    var out: [2048]u8 = undefined;
    for (0..20) |_| {
        const offset = shakedown.gen.intRange(case.source, usize, 0, in.len + 32);
        const capacity = shakedown.gen.intRange(case.source, usize, 0, out.len);
        const n = try reader.read(offset, out[0..capacity]);
        if (offset >= in.len) {
            try testing.expectEqual(@as(usize, 0), n);
        } else {
            try testing.expectEqual(@min(capacity, in.len - offset), n);
            try testing.expectEqualSlices(u8, in[offset..][0..n], out[0..n]);
        }
    }
}

test "zstd seekable: seeded generated ranges agree with uncompressed input" {
    try shakedown.check(testing.allocator, {}, property, .{ .cases = 100, .seed = 0x687342 });
}

test "zstd seekable: content is hashed apart only where no frame checksum holds its hash" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 41, 10_000);
    defer gpa.free(in);
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    for ([_]bool{ true, false }) |own| for ([_]bool{ true, false }) |table| {
        errdefer std.debug.print("a frame's own {}, the table's {}\n", .{ own, table });
        const apart: usize = if (table and !own) in.len else 0;
        var one: std.Io.Writer.Allocating = .init(gpa);
        defer one.deinit();
        var w = try zstd.seekable.Writer.init(gpa, &one.writer, .{ .frame_len = .fromRaw(3000), .max_frames = 8, .checksum = table, .frame_checksum = own });
        defer w.deinit();
        frame.testing_.hashed = 0;
        try w.interface.writeAll(in);
        try w.finish();
        try testing.expectEqual(apart, frame.testing_.hashed);

        var many: std.Io.Writer.Allocating = .init(gpa);
        defer many.deinit();
        var p = try zstd.parallel.Compressor.init(gpa, .{ .concurrency = 2, .frame = .{ .checksum = own } });
        defer p.deinit();
        var records: [8]zstd.seekable.Record = undefined;
        frame.testing_.hashed = 0;
        _ = try p.writeSeekable(testing.io, in, &many.writer, &records, .fromRaw(3000), table);
        try testing.expectEqual(apart, frame.testing_.hashed);

        for ([_][]u8{ one.written(), many.written() }) |encoded| {
            var index = try zstd.seekable.Index.init(gpa, encoded);
            defer index.deinit();
            const buffer = try gpa.alloc(u8, 3000);
            defer gpa.free(buffer);
            var r: zstd.seekable.Reader = .init(&index, buffer, .{});
            frame.testing_.hashed = 0;
            try testing.expectEqual(in.len, try r.read(0, out));
            try testing.expectEqualSlices(u8, in, out);
            try testing.expectEqual(apart, frame.testing_.hashed);
            if (!table) continue;
            // A table's checksum that is not its frame's is still refused.
            index.entries[1].checksum.? ^= 1;
            var again: zstd.seekable.Reader = .init(&index, buffer, .{});
            try testing.expectError(error.ChecksumMismatch, again.readFrame(1, out));
        }
    };
}
