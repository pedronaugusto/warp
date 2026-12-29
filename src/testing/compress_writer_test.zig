//! The compressors' `std.Io.Writer`s: each finished block or chunk reaches
//! the output in one write, and the stream is the one `write`, `flush` and
//! `finish` give in pieces.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = @import("gen");
const brotli = @import("../brotli.zig");
const bzip2 = @import("../bzip2.zig");
const lz4 = @import("../lz4.zig");
const lzma = @import("../lzma.zig");
const lzw = @import("../lzw.zig");
const snappy = @import("../snappy.zig");
const xz = @import("../xz.zig");
const zstd = @import("../zstd.zig");
const Deflate = @import("../stream/Deflate.zig");
const FailsOnce = @import("FailsOnce.zig");

/// `in` through `T.Writer` over an output with no buffer, flushed halfway:
/// at most `most` writes, and the bytes `pieces`, a compressor as `whole`
/// is, gives 4 KiB at a time.
fn expectWrites(comptime T: type, whole: *T, pieces: *T, in: []const u8, most: u64) !void {
    const gpa = testing.allocator;
    const halves = [_][]const u8{ in[0 .. in.len / 2], in[in.len / 2 ..] };
    var counting: shakedown.CountingWriter = .init(&.{}, .{ .keep = gpa });
    defer counting.deinit();
    var writer: T.Writer = .init(whole, &counting.writer, &.{});
    try writer.interface.writeAll(halves[0]);
    try writer.interface.flush();
    try writer.interface.writeAll(halves[1]);
    try writer.finish();

    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    var buffer: [4096]u8 = undefined;
    for (halves, 0..) |half, i| {
        var at: usize = 0;
        while (at < half.len) {
            const step = try pieces.write(half[at..], &buffer);
            at += step.in_len;
            try want.appendSlice(gpa, buffer[0..step.out_len]);
        }
        while (true) {
            const result = try (if (i == 0) pieces.flush(&buffer) else pieces.finish(&buffer));
            try want.appendSlice(gpa, buffer[0..result.out_len]);
            if (result.done) break;
        }
    }
    try testing.expectEqualSlices(u8, want.items, counting.written());
    testing.expect(counting.drains <= most) catch |err| {
        std.debug.print("{d} writes, {d} at most\n", .{ counting.drains, most });
        return err;
    };
}

/// Four blocks of 64 KiB that do not compress; the caller frees them.
fn noise() ![]u8 {
    return gen.alloc(testing.allocator, .noise, 11, 4 << 16);
}

test "bzip2: the writer gives each block in one write" {
    const in = try noise();
    defer testing.allocator.free(in);
    var whole = try bzip2.Compress.init(testing.allocator, .{ .level = 1 });
    defer whole.deinit();
    var pieces = try bzip2.Compress.init(testing.allocator, .{ .level = 1 });
    defer pieces.deinit();
    // Each half is a whole block of 100,000 bytes and the rest; the stream's
    // header goes with the first, its end with the last.
    try expectWrites(bzip2.Compress, &whole, &pieces, in, 4);
}

test "lz4: the writer gives each block in one write" {
    const in = try noise();
    defer testing.allocator.free(in);
    for ([_]bool{ true, false }) |independent| {
        const options: lz4.Compress.Options = .{ .frame = .{ .block_size = .@"64KiB", .independent = independent } };
        var whole = try lz4.Compress.init(testing.allocator, options);
        defer whole.deinit();
        var pieces = try lz4.Compress.init(testing.allocator, options);
        defer pieces.deinit();
        // The descriptor goes with the first of the four blocks; the end
        // mark and checksum follow the last.
        try expectWrites(lz4.Compress, &whole, &pieces, in, 5);
    }
}

test "snappy: the writer gives each chunk, the padding's pages and the index in one write each" {
    const in = try noise();
    defer testing.allocator.free(in);
    const options: snappy.Compress.Options = .{
        .compressor = .{ .format = .s2 },
        .stream = .{ .block_size = .literal("64KiB"), .padding = .literal("1MiB"), .index = .append },
    };
    var whole = try snappy.Compress.init(testing.allocator, options);
    defer whole.deinit();
    var pieces = try snappy.Compress.init(testing.allocator, options);
    defer pieces.deinit();
    // Four chunks, the identifier with the first; the padding's header, its
    // zeros in whole pages and what is left of one, the index.
    try expectWrites(snappy.Compress, &whole, &pieces, in, 8);
}

/// An output that keeps nothing, and notes the shortest piece it was given
/// to repeat.
const Repeats = struct {
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    shortest: usize = std.math.maxInt(usize),
    bytes: usize = 0,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const r: *Repeats = @alignCast(@fieldParentPtr("writer", w)); // the vtable is only ever a Repeats'
        if (splat > 1) r.shortest = @min(r.shortest, data[data.len - 1].len);
        const taken = std.Io.Writer.countSplat(data, splat);
        r.bytes += taken;
        return taken;
    }
};

// One write of a repeated byte and one of a repeated page count alike, but
// std gives the system 64 bytes at a time of the first.
test "snappy: the writer never gives the padding as a repeated byte" {
    const in = try noise();
    defer testing.allocator.free(in);
    var state = try snappy.Compress.init(testing.allocator, .{
        .compressor = .{ .format = .s2 },
        .stream = .{ .block_size = .literal("64KiB"), .padding = .literal("1MiB") },
    });
    defer state.deinit();
    var output: Repeats = .{};
    var writer: snappy.Compress.Writer = .init(&state, &output.writer, &.{});
    try writer.interface.writeAll(in);
    try writer.finish();
    try testing.expectEqual(@as(usize, 1 << 20), output.bytes);
    // The padding was repeated, and in pages.
    try testing.expectEqual(@as(usize, 4096), output.shortest);
}

test "lzma: the writer gives each LZMA2 chunk in one write" {
    const in = try noise();
    defer testing.allocator.free(in);
    const options: lzma.Compress.Options = .{ .lzma = .preset(0, false) };
    var whole = try lzma.Compress.init(testing.allocator, options);
    defer whole.deinit();
    var pieces = try lzma.Compress.init(testing.allocator, options);
    defer pieces.deinit();
    // At most three chunks for each half, and the end byte.
    try expectWrites(lzma.Compress, &whole, &pieces, in, 7);
}

test "zstd: the writer gives each block in one write" {
    const in = try gen.alloc(testing.allocator, .noise, 12, 4 << 17);
    defer testing.allocator.free(in);
    var whole = try zstd.Compress.init(testing.allocator, .{});
    defer whole.deinit();
    var pieces = try zstd.Compress.init(testing.allocator, .{});
    defer pieces.deinit();
    // The header, four blocks of 128 KiB, the checksum.
    try expectWrites(zstd.Compress, &whole, &pieces, in, 6);
}

test "xz: the writer gives each LZMA2 chunk in one write, and a staged block with its header" {
    const in = try noise();
    defer testing.allocator.free(in);
    // Unstaged, a block for each half: its header, at most three chunks, the
    // end byte, its check. Staged, four blocks. The stream's header and its
    // index beside them.
    for ([_]?u64{ null, 1 << 16 }, [_]u64{ 2 + 2 * 6, 2 + 4 }) |block_size, most| {
        const options: xz.Compress.Options = .{ .lzma = .preset(0, false), .block_size = block_size };
        var whole = try xz.Compress.init(testing.allocator, options);
        defer whole.deinit();
        var pieces = try xz.Compress.init(testing.allocator, options);
        defer pieces.deinit();
        try expectWrites(xz.Compress, &whole, &pieces, in, most);
    }
}

/// An output with no buffer that takes the first slice it is given and no
/// more, as an output may; an empty one is refused, where taking nothing
/// would be asked for again without end.
const FirstSlice = struct {
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    taken: std.ArrayList(u8) = .empty,

    fn drain(w: *std.Io.Writer, data: []const []const u8, _: usize) std.Io.Writer.Error!usize {
        const f: *FirstSlice = @alignCast(@fieldParentPtr("writer", w));
        if (data[0].len == 0) return error.WriteFailed;
        f.taken.appendSlice(testing.allocator, data[0]) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
        };
        return data[0].len;
    }
};

test "xz: an output that takes one slice at a time is given the whole stream" {
    const gpa = testing.allocator;
    const in = try noise();
    defer gpa.free(in);
    for ([_]?u64{ null, 1 << 16 }) |block_size| {
        var s = try xz.Compress.init(gpa, .{ .lzma = .preset(0, false), .block_size = block_size });
        defer s.deinit();
        var whole: std.Io.Writer.Allocating = .init(gpa);
        defer whole.deinit();
        var writer: xz.Compress.Writer = .init(&s, &whole.writer, &.{});
        try writer.interface.writeAll(in);
        try writer.finish();

        s.reset();
        var first: FirstSlice = .{};
        defer first.taken.deinit(gpa);
        writer = .init(&s, &first.writer, &.{});
        try writer.interface.writeAll(in);
        try writer.finish();
        try testing.expectEqualSlices(u8, whole.written(), first.taken.items);
    }
}

test "brotli: the writer gives each meta-block in one write" {
    // Halves that end inside an input block.
    const in = try gen.alloc(testing.allocator, .noise, 13, 300_000);
    defer testing.allocator.free(in);
    for ([_]u4{ 1, 5 }) |quality| {
        var whole = try brotli.Compress.init(testing.allocator, .{ .quality = quality });
        defer whole.deinit();
        var pieces = try brotli.Compress.init(testing.allocator, .{ .quality = quality });
        defer pieces.deinit();
        // A meta-block for each half, the flush's padding, the end.
        try expectWrites(brotli.Compress, &whole, &pieces, in, 4);
    }
}

/// `in` through `writer`, some of it staged at the flush and at the end.
fn writeThrough(writer: anytype, in: []const u8) std.Io.Writer.Error!void {
    try writer.interface.writeAll(in);
    try writer.interface.flush();
    try writer.interface.writeAll(in[0..1000]);
    try writer.finish();
}

/// `in`, longer than a block and than the staging buffer, through `state`'s
/// writer over an output that refuses one write, a later one each time until
/// the stream ends before it: every call after that one fails, and nothing
/// more is written.
fn failsForGood(state: anytype, in: []const u8) !void {
    const gpa = testing.allocator;
    const Compress = @TypeOf(state.*);
    const staging = try gpa.alloc(u8, 200 << 10);
    defer gpa.free(staging);
    var left: usize = 0;
    var failures: usize = 0;
    while (true) : (left += 1 + left / 2) {
        errdefer std.debug.print("{s}, {d} writes before the one refused\n", .{ @typeName(Compress), left });
        if (Compress == brotli.Compress) try state.reset(.{ .quality = 1 }) else if (Compress == Deflate) state.reset(.nothing) else state.reset();
        var room: [1024]u8 = undefined;
        var output: FailsOnce = .init(&room, left);
        var writer: Compress.Writer = if (Compress == Deflate) try .init(state, &output.writer, staging) else .init(state, &output.writer, staging);
        writeThrough(&writer, in) catch |err| switch (err) {
            error.WriteFailed => {
                failures += 1;
                const bytes = output.bytes;
                const held = output.writer.end;
                for (0..2) |_| {
                    try testing.expectError(error.WriteFailed, writer.interface.flush());
                    try testing.expectError(error.WriteFailed, writer.interface.writeAll(in));
                    try testing.expectError(error.WriteFailed, writer.finish());
                    // The cause was the output, and stays so.
                    if (Compress != Deflate) try testing.expectEqual(null, writer.err());
                }
                try testing.expectEqual(bytes, output.bytes);
                try testing.expectEqual(held, output.writer.end);
                continue;
            },
        };
        try testing.expect(!output.met);
        // Ended again, the stream is as it was.
        const given = output.bytes + output.writer.end;
        try writer.finish();
        try testing.expectEqual(given, output.bytes + output.writer.end);
        break;
    }
    try testing.expect(failures != 0);
}

test "a writer whose output fails once takes nothing more, whatever its codec" {
    const gpa = testing.allocator;
    const in = try noise();
    defer gpa.free(in);
    {
        var s: Deflate = try .init(gpa, .{ .container = .gzip });
        defer s.deinit();
        try failsForGood(&s, in);
    }
    {
        var s: zstd.Compress = try .init(gpa, .{});
        defer s.deinit();
        try failsForGood(&s, in);
    }
    {
        var s: lz4.Compress = try .init(gpa, .{ .frame = .{ .block_size = .@"64KiB" } });
        defer s.deinit();
        try failsForGood(&s, in);
    }
    {
        var s: brotli.Compress = try .init(gpa, .{ .quality = 1 });
        defer s.deinit();
        try failsForGood(&s, in);
    }
    for ([_]lzma.Compress.Format{ .lzma2, .{ .lzma1 = .{ .end_marker = true } } }) |format| {
        var s: lzma.Compress = try .init(gpa, .{ .lzma = .preset(0, false), .format = format });
        defer s.deinit();
        try failsForGood(&s, in);
    }
    for ([_]?u64{ null, 1 << 16 }) |block_size| {
        var s: xz.Compress = try .init(gpa, .{ .lzma = .preset(0, false), .block_size = block_size });
        defer s.deinit();
        try failsForGood(&s, in);
    }
    {
        var s: snappy.Compress = try .init(gpa, .{});
        defer s.deinit();
        try failsForGood(&s, in);
    }
    {
        var s: bzip2.Compress = try .init(gpa, .{ .level = 1 });
        defer s.deinit();
        try failsForGood(&s, in);
    }
    {
        var s: lzw.Compress = try .init(.tiff);
        try failsForGood(&s, in);
    }
}

test "deflate: a flush the output stopped halfway leaves a writer whose every call fails" {
    const gpa = testing.allocator;
    const in = try noise();
    defer gpa.free(in);
    var s: Deflate = try .init(gpa, .{});
    defer s.deinit();
    const staging = try gpa.alloc(u8, 60_000);
    defer gpa.free(staging);
    for ([_]usize{ 0, 1, 10, 100 }) |left| for (std.enums.values(Deflate.Flush)) |mode| {
        s.reset(.nothing);
        var room: [64]u8 = undefined;
        var output: FailsOnce = .init(&room, left);
        var writer: Deflate.Writer = try .init(&s, &output.writer, staging);
        // All of it is staged, and does not compress: the flush gives more
        // than 900 pieces of 64 bytes.
        try writer.interface.writeAll(in[0..staging.len]);
        try testing.expectError(error.WriteFailed, writer.flushMode(mode));
        try testing.expect(output.met);
        try testing.expectError(error.WriteFailed, writer.finish());
        try testing.expectError(error.WriteFailed, writer.flushMode(.sync));
        try testing.expectError(error.WriteFailed, writer.interface.writeAll(in));
    };
}

test "deflate: a writer whose stream has ended refuses bytes and a flush" {
    var s: Deflate = try .init(testing.allocator, .{});
    defer s.deinit();
    var staging: [4096]u8 = undefined;
    var room: [128]u8 = undefined;
    for (0..3) |after| {
        s.reset(.nothing);
        var output: std.Io.Writer = .fixed(&room);
        var writer: Deflate.Writer = try .init(&s, &output, &staging);
        try writer.interface.writeAll("abc");
        try writer.finish();
        try writer.finish();
        const ended = output.end;
        switch (after) {
            0 => try testing.expectError(error.WriteFailed, writer.interface.flush()),
            1 => {
                // Staged, and refused where the writer would compress it.
                try writer.interface.writeAll("d");
                try testing.expectError(error.WriteFailed, writer.finish());
            },
            else => {
                const more: [staging.len + 1]u8 = @splat('d');
                try testing.expectError(error.WriteFailed, writer.interface.writeAll(&more));
            },
        }
        try testing.expectError(error.WriteFailed, writer.finish());
        try testing.expectEqual(ended, output.end);
    }
}

test "a writer whose codec refused goes on naming the first cause" {
    var s: zstd.Compress = try .init(testing.allocator, .{ .pledged_size = .fromRaw(5) });
    defer s.deinit();
    var output: FailsOnce = .init(&.{}, std.math.maxInt(usize));
    var writer: zstd.Compress.Writer = .init(&s, &output.writer, &.{});
    try writer.interface.writeAll("abc");
    try testing.expectError(error.WriteFailed, writer.finish());
    try testing.expectEqual(error.SizeMismatch, writer.err().?);
    try testing.expectError(error.WriteFailed, writer.interface.writeAll("de"));
    try testing.expectError(error.WriteFailed, writer.interface.flush());
    try testing.expectError(error.WriteFailed, writer.finish());
    try testing.expectEqual(error.SizeMismatch, writer.err().?);
}
