//! What a stream's first bytes tell, against the signatures its format's
//! specification or reference gives, and one reader over every codec told.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = @import("gen");
const detect_ = @import("../detect.zig");
const AnyReader = @import("../AnyReader.zig");
const Compressor = @import("../Compressor.zig");
const zstd = @import("../zstd.zig");
const lz4 = @import("../lz4.zig");
const bzip2 = @import("../bzip2.zig");
const xz = @import("../xz.zig");
const snappy = @import("../snappy.zig");
const corpus = @import("corpus.zig");
const FailsAt = @import("FailsAt.zig");

const Codec = detect_.Codec;
const detect = detect_.detect;

/// The formats' signatures, from RFC 1952 2.3.1, RFC 8878 3.1.1, the LZ4
/// frame format 1.6.4, bzip2 1.0.8's streams, the .xz file format 1.2.1's
/// 2.1.1.1 and Snappy's framing format 4.1, whose S2 form s2 names.
const starts = [_]struct { []const u8, Codec }{
    .{ "\x1f\x8b\x08", .gzip },
    .{ "\x28\xb5\x2f\xfd", .zstd },
    .{ "\x04\x22\x4d\x18", .lz4 },
    .{ "\x02\x21\x4c\x18", .lz4 },
    .{ "BZh1\x31\x41\x59\x26\x53\x59", .bzip2 },
    .{ "BZh9\x31\x41\x59\x26\x53\x59", .bzip2 },
    .{ "BZh5\x17\x72\x45\x38\x50\x90", .bzip2 },
    .{ "\xfd7zXZ\x00", .xz },
    .{ "\xff\x06\x00\x00sNaPpY", .snappy },
    .{ "\xff\x06\x00\x00S2sTwO", .s2 },
};

fn expectMore(bytes: []const u8) !u64 {
    switch (detect(bytes)) {
        .more => |n| {
            try testing.expect(n.raw() > bytes.len);
            return n.raw();
        },
        else => return error.TestUnexpectedResult,
    }
}

test "each signature names its codec, whatever follows, and less of it asks for more" {
    for (starts) |s| {
        try testing.expectEqual(detect_.Detected{ .codec = s[1] }, detect(s[0]));
        var longer: [32]u8 = @splat(0xa5);
        @memcpy(longer[0..s[0].len], s[0]);
        try testing.expectEqual(detect_.Detected{ .codec = s[1] }, detect(&longer));
        // Given only what is asked for, the answer is reached.
        for (0..s[0].len) |n| {
            var have = n;
            while (have < s[0].len) have = @intCast(try expectMore(s[0][0..have]));
            try testing.expectEqual(s[0].len, have);
        }
        // With another last byte it is no format's.
        longer[s[0].len - 1] ^= 0x40;
        try testing.expectEqual(detect_.Detected.none, detect(&longer));
    }
}

test "what has no signature is named none, not guessed" {
    for ([_][]const u8{
        "The quick brown fox",
        // A zlib header by its check, and a word.
        "hCard",
        "\x78\x9c\x03\x00\x00\x00\x00\x01",
        // gzip's magic before a method it does not have.
        "\x1f\x8b\x07",
        "BZh0\x31\x41\x59\x26\x53\x59",
        "BZip2 is a compressor",
        "PK\x03\x04",
        "\xff\x06\x00\x00sNaPpX",
    }) |bytes| try testing.expectEqual(detect_.Detected.none, detect(bytes));
}

test "a skippable frame is read past, and says only that zstd or LZ4 follows" {
    // RFC 8878 3.1.2: the magic's last four bits are the writer's, then the
    // payload's length.
    const skip = "\x5f\x2a\x4d\x18\x03\x00\x00\x00abc";
    const empty = "\x50\x2a\x4d\x18\x00\x00\x00\x00";
    try testing.expectEqual(detect_.Detected{ .codec = .zstd }, detect(skip ++ empty ++ "\x28\xb5\x2f\xfd"));
    try testing.expectEqual(detect_.Detected{ .codec = .lz4 }, detect(empty ++ skip ++ "\x04\x22\x4d\x18"));
    try testing.expectEqual(detect_.Detected.none, detect(skip ++ "\x1f\x8b\x08"));
    try testing.expectEqual(@as(u64, 4), try expectMore(skip[0..1]));
    try testing.expectEqual(@as(u64, 8), try expectMore(skip[0..4]));
    // The payload and the next frame's magic.
    try testing.expectEqual(@as(u64, 8 + 3 + 4), try expectMore(skip[0..9]));
    try testing.expectEqual(@as(u64, 8 + 3 + 4), try expectMore(skip));
    // The longest payload a header names: past 4 GiB, on every target.
    try testing.expectEqual(@as(u64, 8 + 0xffff_ffff + 4), try expectMore("\x50\x2a\x4d\x18\xff\xff\xff\xff"));
}

test "fuzz: any bytes are answered, and more bytes never change an answer" {
    try shakedown.check(testing.allocator, {}, struct {
        fn case(_: void, c: *shakedown.Case) !void {
            const s = c.source;
            const bytes = try shakedown.gen.string(s, c.gpa, .{ .kind = .bytes, .max_len = 40, .average = 12 });
            // Half begin as a stream does.
            if (shakedown.gen.boolean(s)) {
                const start = starts[shakedown.gen.intRange(s, usize, 0, starts.len - 1)][0];
                const n = @min(start.len, bytes.len);
                @memcpy(bytes[0..n], start[0..n]);
            }
            const whole = detect(bytes);
            for (0..bytes.len) |n| switch (detect(bytes[0..n])) {
                .more => |more| try testing.expect(more.raw() > n),
                else => |answer| try testing.expectEqual(answer, whole),
            };
        }
    }.case, .{ .cases = 2000 });
}

/// `in` as one stream of `codec`, in memory `gpa` owns; bzip2's is one of
/// libbz2's, and `in` its input.
fn compressed(gpa: std.mem.Allocator, codec: Codec, in: []const u8) ![]u8 {
    switch (codec) {
        .gzip => {
            var c: Compressor = try .init(gpa, .{});
            defer c.deinit();
            const out = try gpa.alloc(u8, Compressor.bound(in.len, .{ .container = .gzip }));
            errdefer gpa.free(out);
            return gpa.realloc(out, try c.compress(in, out, .{ .container = .gzip }));
        },
        .zstd => {
            var c: zstd.Compressor = try .init(gpa, .{});
            defer c.deinit();
            const out = try gpa.alloc(u8, zstd.Compressor.bound(in.len));
            errdefer gpa.free(out);
            return gpa.realloc(out, try c.compress(in, out, .{}));
        },
        .lz4 => {
            var c: lz4.Compressor = try .init(gpa, .{});
            defer c.deinit();
            const out = try gpa.alloc(u8, lz4.Compressor.bound(in.len, .{}));
            errdefer gpa.free(out);
            return gpa.realloc(out, try c.compress(in, out, .{}));
        },
        .xz => {
            var c: xz.Compressor = try .init(gpa, .{ .max_input = .fromRaw(in.len) });
            defer c.deinit();
            const out = try gpa.alloc(u8, xz.Compressor.bound(.{}, in.len));
            errdefer gpa.free(out);
            return gpa.realloc(out, try c.compress(in, out));
        },
        .snappy, .s2 => {
            const options: snappy.Compressor.Options = .{ .format = if (codec == .s2) .s2 else .snappy };
            var c: snappy.Compressor = try .init(gpa, options);
            defer c.deinit();
            const out = try gpa.alloc(u8, snappy.Compressor.streamBound(options, in.len, .{}));
            errdefer gpa.free(out);
            return gpa.realloc(out, (try c.compress(in, out, .{})).len);
        },
        .bzip2 => {
            const c = try corpus.Corpus.parse(@embedFile("bzip2-streams.corpus"));
            var it = c.records();
            while (it.next()) |r| {
                if (!std.mem.eql(u8, r.fields[2], bzip2_input)) continue;
                return gpa.dupe(u8, r.fields[3]);
            }
            return error.TestUnexpectedResult;
        },
    }
}

const bzip2_input = "text 11 950000";

/// All `in` gives through one reader, whose source gives `piece` bytes at a
/// time; the codec found is `want`, where there is one.
fn readAll(gpa: std.mem.Allocator, in: []const u8, piece: usize, options: AnyReader.Options, want: ?Codec) ![]u8 {
    var buffer: [AnyReader.input_buffer_min]u8 = undefined;
    var source: std.testing.Reader = .init(&buffer, &.{.{ .buffer = in }});
    source.artificial_limit = .limited(piece);
    const any = try gpa.create(AnyReader);
    defer gpa.destroy(any);
    try any.init(gpa, &source.interface, options);
    defer any.deinit();
    if (want) |codec| try testing.expectEqual(codec, any.codec);
    return any.reader().allocRemaining(gpa, .unlimited) catch |failure| {
        if (failure == error.ReadFailed) if (any.err()) |e| return e;
        return failure;
    };
}

test "one reader reads every codec's stream, twice over, in pieces of any size" {
    const gpa = testing.allocator;
    const in = try corpus.input(gpa, bzip2_input);
    defer gpa.free(in);
    for (std.enums.values(Codec)) |codec| {
        errdefer std.debug.print("{t}\n", .{codec});
        const stream = try compressed(gpa, codec, in);
        defer gpa.free(stream);
        // Members, frames and streams one after another are one content.
        const twice = try std.mem.concat(gpa, u8, &.{ stream, stream });
        defer gpa.free(twice);
        const want = try std.mem.concat(gpa, u8, &.{ in, in });
        defer gpa.free(want);
        for ([_]usize{ 1, 4096, twice.len }) |piece| {
            const got = try readAll(gpa, twice, piece, .{}, codec);
            defer gpa.free(got);
            try testing.expectEqualSlices(u8, want, got);
        }
        // Cut short, it is refused as the codec refuses it.
        try testing.expectError(error.Truncated, readAll(gpa, stream[0 .. stream.len - 1], stream.len, .{}, codec));
    }
}

test "zstd frames of different windows, among skippable ones, read over memory that grows" {
    const gpa = testing.allocator;
    const large = try gen.alloc(gpa, .text, 3, 400_000);
    defer gpa.free(large);
    const small = try compressed(gpa, .zstd, "small");
    defer gpa.free(small);
    const wide = try compressed(gpa, .zstd, large);
    defer gpa.free(wide);
    const skip = "\x51\x2a\x4d\x18\x05\x00\x00\x00abcde";
    const in = try std.mem.concat(gpa, u8, &.{ skip, small, skip, wide, small, skip });
    defer gpa.free(in);
    const want = try std.mem.concat(gpa, u8, &.{ "small", large, "small" });
    defer gpa.free(want);
    for ([_]usize{ 1, 13, in.len }) |piece| {
        const got = try readAll(gpa, in, piece, .{}, .zstd);
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, want, got);
    }
    // The wide frame names its content's length as its window.
    try testing.expectError(error.WindowTooLarge, readAll(gpa, in, in.len, .{ .max_window = .fromRaw(large.len - 1) }, .zstd));
    const got = try readAll(gpa, in, in.len, .{ .max_window = .fromRaw(large.len) }, .zstd);
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, want, got);
    // Every cut inside a frame is one; between frames, an end.
    try testing.expectError(error.Truncated, readAll(gpa, in[0 .. in.len - 1], in.len, .{}, .zstd));
    try testing.expectError(error.Truncated, readAll(gpa, in[0 .. skip.len + small.len + 3], in.len, .{}, .zstd));
}

test "an input of no codec's is left whole for the caller" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "", "B", "BZh", "plain text, long enough to be told", "\x1f\x8b" }) |in| {
        var source: std.Io.Reader = .fixed(in);
        var any: AnyReader = undefined;
        try testing.expectError(error.UnknownFormat, any.init(gpa, &source, .{}));
        try testing.expectEqualStrings(in, source.buffered());
    }
}

test "a skippable frame that says 4 GiB of itself and ends sooner leads to no codec" {
    const skip = "\x50\x2a\x4d\x18\xff\xff\xff\xff";
    try testing.expectError(error.UnknownFormat, readAll(testing.allocator, skip ++ "\x28\xb5\x2f\xfd", 5, .{}, null));
}

/// `in` as one stream of `codec`, bzip2's too, at its smallest level.
fn compressedShort(gpa: std.mem.Allocator, codec: Codec, in: []const u8) ![]u8 {
    if (codec != .bzip2) return compressed(gpa, codec, in);
    var c: bzip2.Compressor = try .init(gpa, .{ .level = 1 });
    defer c.deinit();
    const out = try gpa.alloc(u8, bzip2.Compressor.bound(in.len));
    errdefer gpa.free(out);
    return gpa.realloc(out, try c.compress(in, out));
}

test "a reader whose input fails once goes on where it does, whatever the codec" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 7, 5000);
    defer gpa.free(in);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const any = try gpa.create(AnyReader);
    defer gpa.destroy(any);
    for (std.enums.values(Codec)) |codec| {
        const stream = try compressedShort(gpa, codec, in);
        defer gpa.free(stream);
        var at: usize = 0;
        while (at <= stream.len) : (at += if (at < 12 or at + 12 > stream.len) 1 else 1 + stream.len / 20) {
            errdefer std.debug.print("{t}, the input failing at {d} of {d}\n", .{ codec, at, stream.len });
            var buffer: [AnyReader.input_buffer_min]u8 = undefined;
            var source: FailsAt = .init(stream, at, &buffer);
            var failures: usize = 0;
            any.init(gpa, &source.interface, .{}) catch |err| switch (err) {
                error.ReadFailed => {
                    failures += 1;
                    try any.init(gpa, &source.interface, .{});
                },
                else => return err,
            };
            defer any.deinit();
            out.clearRetainingCapacity();
            while (true) {
                _ = any.reader().stream(&out.writer, .limited(700)) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.WriteFailed => return err,
                    error.ReadFailed => {
                        try testing.expectEqual(null, any.err());
                        failures += 1;
                        try testing.expect(failures == 1);
                        continue;
                    },
                };
            }
            try testing.expectEqual(1, failures);
            try testing.expectEqualSlices(u8, in, out.written());
        }
    }
}

test "a window's memory refused and then given is not why a later read fails" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 8, 5000);
    defer gpa.free(in);
    for ([_]Codec{ .zstd, .xz }) |codec| {
        errdefer std.debug.print("{t}\n", .{codec});
        const stream = try compressed(gpa, codec, in);
        defer gpa.free(stream);
        var buffer: [AnyReader.input_buffer_min]u8 = undefined;
        var source: FailsAt = .init(stream, stream.len - 1, &buffer);
        var failing: std.testing.FailingAllocator = .init(gpa, .{});
        const any = try gpa.create(AnyReader);
        defer gpa.destroy(any);
        try any.init(failing.allocator(), &source.interface, .{});
        defer any.deinit();
        // The reader's own memory is taken; its window is not yet.
        failing.fail_index = failing.alloc_index;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (0..2) |_| {
            try testing.expectError(error.ReadFailed, any.reader().streamRemaining(&out.writer));
            try testing.expectEqual(error.OutOfMemory, any.err().?);
        }
        failing.fail_index = std.math.maxInt(usize);
        try testing.expectError(error.ReadFailed, any.reader().streamRemaining(&out.writer));
        try testing.expect(source.failed);
        try testing.expectEqual(null, any.err());
        _ = try any.reader().streamRemaining(&out.writer);
        try testing.expectEqualSlices(u8, in, out.written());
    }
}

/// A codec's stream, changed or cut or whole: bytes or the stream's error,
/// and the input itself from a stream left as it was.
fn answered(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const codec = shakedown.gen.enumValue(s, Codec);
    const plain = try gen.alloc(case.gpa, shakedown.gen.enumValue(s, gen.Kind), shakedown.gen.int(s, u16), shakedown.gen.intRange(s, usize, 0, 5000));
    var in = if (codec != .bzip2) try compressed(case.gpa, codec, plain) else blk: {
        var c: bzip2.Compressor = try .init(case.gpa, .{ .level = 1 });
        const out = try case.gpa.alloc(u8, bzip2.Compressor.bound(plain.len));
        break :blk out[0..try c.compress(plain, out)];
    };
    // Snappy's stream of nothing has no byte to tell it by.
    if (in.len == 0) return testing.expectError(error.UnknownFormat, readAll(case.gpa, in, 1, .{}, null));
    const changes = shakedown.gen.intRange(s, usize, 0, 3);
    for (0..changes) |_| in[shakedown.gen.intRange(s, usize, 0, in.len - 1)] ^= shakedown.gen.intRange(s, u8, 1, 255);
    const cut = shakedown.gen.boolean(s);
    if (cut) in = in[0..shakedown.gen.intRange(s, usize, 0, in.len - 1)];
    case.note("{t}, {d} bytes, {d} changed", .{ codec, in.len, changes });
    const got = readAll(case.gpa, in, shakedown.gen.intRange(s, usize, 1, 600), .{ .max_window = .literal("16MiB") }, null) catch |failure| switch (failure) {
        error.UnknownFormat, error.InvalidStream, error.ChecksumMismatch, error.DictionaryMismatch, error.Truncated, error.WindowTooLarge, error.Unsupported => |e| {
            if (changes == 0 and !cut) return e;
            return;
        },
        else => return failure,
    };
    if (changes == 0 and !cut) try testing.expectEqualSlices(u8, plain, got);
}

test "fuzz: any codec's stream, changed or cut, is answered through one reader" {
    try shakedown.check(testing.allocator, {}, answered, .{ .cases = 400, .seed = 0xa4bead });
}

test "the readers free what they took wherever memory is refused" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 5, 20_000);
    defer gpa.free(in);
    for ([_]Codec{ .gzip, .zstd, .lz4, .xz, .s2 }) |codec| {
        const stream = try compressed(gpa, codec, in);
        defer gpa.free(stream);
        try testing.checkAllAllocationFailures(gpa, struct {
            fn once(failing: std.mem.Allocator, bytes: []const u8, want: Codec) !void {
                failing.free(try readAll(failing, bytes, bytes.len, .{}, want));
            }
        }.once, .{ stream, codec });
    }
}
