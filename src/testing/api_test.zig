//! The surface around the engines: decoding from a `std.Io.Reader`, gzip
//! headers and members, trailers, std as an oracle in both directions,
//! fuzzing every entry, and the bounds on memory and stack.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = @import("gen");
const Compressor = @import("../Compressor.zig");
const Decompressor = @import("../Decompressor.zig");
const Diagnostic = @import("../Diagnostic.zig");
const container = @import("../container.zig");
const gzip = @import("../gzip.zig");
const inflate = @import("../inflate.zig");
const bits = @import("../bits.zig");

/// `in` compressed whole, in memory `gpa` owns.
fn compressed(gpa: std.mem.Allocator, in: []const u8, options: Compressor.Options, frame: Compressor.Frame) ![]u8 {
    var c = try Compressor.init(gpa, options);
    defer c.deinit();
    const out = try gpa.alloc(u8, Compressor.bound(in.len, frame));
    errdefer gpa.free(out);
    const n = try c.compress(in, out, frame);
    return gpa.realloc(out, n);
}

/// `in` compressed by std at `level`, in memory `gpa` owns.
fn stdCompressed(gpa: std.mem.Allocator, in: []const u8, kind: std.compress.flate.Container, level: std.compress.flate.Compress.Options) ![]u8 {
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 64);
    errdefer out.deinit();
    var c = try std.compress.flate.Compress.init(&out.writer, window, kind, level);
    try c.writer.writeAll(in);
    try c.finish();
    return out.toOwnedSlice();
}

fn newDecompressor(gpa: std.mem.Allocator) !*Decompressor {
    const d = try gpa.create(Decompressor);
    d.* = .init;
    return d;
}

test "inflateReader decodes from a reader that hands out a few bytes at a time, and leaves what follows the stream" {
    const gpa = testing.allocator;
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    const in = try gen.alloc(gpa, .text, 4, 50_000);
    defer gpa.free(in);
    const out = try gpa.alloc(u8, in.len + inflate.margin);
    defer gpa.free(out);
    const tail = "what follows";
    for ([_]container.Container{ .raw, .zlib, .gzip }) |kind| for ([_]u4{ 0, 1, 6 }) |level| {
        const stream = try compressed(gpa, in, .{ .level = level }, .{ .container = kind });
        defer gpa.free(stream);
        const data = try std.mem.concat(gpa, u8, &.{ stream, tail });
        defer gpa.free(data);
        const accept: container.Accept = switch (kind) {
            .raw => .raw,
            .zlib => .zlib,
            .gzip => .gzip,
        };
        for ([_]usize{ 1, 3, 64, 1 << 20 }) |chunk| {
            var buffer: [64]u8 = undefined;
            var r: std.testing.Reader = .init(&buffer, &.{.{ .buffer = data }});
            r.artificial_limit = .limited(chunk);
            // A gzip stream would read on for another member.
            const result = try d.inflateReader(&r.interface, out, .{ .accept = accept, .members = .one });
            try testing.expect(result.finished);
            try testing.expectEqual(stream.len, result.in_len);
            try testing.expectEqualSlices(u8, in, out[0..result.out_len]);
            var rest: [tail.len + 1]u8 = undefined;
            const n = try r.interface.readSliceShort(&rest);
            try testing.expectEqualStrings(tail, rest[0..n]);
        }
        // The stream alone, in a fixed reader: all of it is used.
        var r: std.Io.Reader = .fixed(stream);
        const result = try d.inflateReader(&r, out, .{ .accept = accept });
        try testing.expectEqualSlices(u8, in, out[0..result.out_len]);
        try testing.expectEqual(@as(usize, 0), r.bufferedLen());
    };
}

test "inflateReader says ReadFailed when the reader fails, and Truncated when it ends early" {
    const d = try newDecompressor(testing.allocator);
    defer testing.allocator.destroy(d);
    var out: [64]u8 = undefined;
    // std's failing reader, with a buffer to fill.
    var buffer: [64]u8 = undefined;
    var failing: std.Io.Reader = .failing;
    failing.buffer = &buffer;
    try testing.expectError(error.ReadFailed, d.inflateReader(&failing, &out, .{}));
    var short: std.Io.Reader = .fixed(&.{ 0x78, 0x9c, 0x4b });
    try testing.expectError(error.Truncated, d.inflateReader(&short, &out, .{}));
}

/// A reader that gives `size` bytes at a time and none on every other read,
/// then ends or fails.
const Halting = struct {
    interface: std.Io.Reader,
    data: []const u8,
    size: usize,
    end: std.Io.Reader.Error,
    pause: bool = true,

    fn init(data: []const u8, size: usize, end: std.Io.Reader.Error, buffer: []u8) Halting {
        return .{ .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 }, .data = data, .size = size, .end = end };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const h: *Halting = @alignCast(@fieldParentPtr("interface", r));
        h.pause = !h.pause;
        if (!h.pause) return 0;
        if (h.data.len == 0) return h.end;
        const n = try w.write(h.data[0..limit.minInt(@min(h.size, h.data.len))]);
        h.data = h.data[n..];
        return n;
    }
};

test "inflateReader reads on where the reader gives no bytes and has not ended" {
    const gpa = testing.allocator;
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    const in = try gen.alloc(gpa, .text, 12, 5000);
    defer gpa.free(in);
    const twice = try std.mem.concat(gpa, u8, &.{ in, in });
    defer gpa.free(twice);
    const out = try gpa.alloc(u8, twice.len + inflate.margin);
    defer gpa.free(out);
    const zlib = try compressed(gpa, in, .{}, .{ .container = .zlib });
    defer gpa.free(zlib);
    const member = try compressed(gpa, in, .{}, .{ .container = .gzip });
    defer gpa.free(member);
    const members = try std.mem.concat(gpa, u8, &.{ member, member });
    defer gpa.free(members);
    for ([_]usize{ 1, 7, 64 }) |size| for ([_]struct { []const u8, []const u8, container.Accept }{ .{ zlib, in, .zlib }, .{ members, twice, .gzip } }) |case| {
        const stream, const want, const accept = case;
        var buffer: [64]u8 = undefined;
        var r: Halting = .init(stream, size, error.EndOfStream, &buffer);
        const result = try d.inflateReader(&r.interface, out, .{ .accept = accept });
        try testing.expect(result.finished);
        try testing.expectEqual(stream.len, result.in_len);
        try testing.expectEqualSlices(u8, want, out[0..result.out_len]);
    };
}

test "inflateReader says ReadFailed when the reader fails after a gzip member" {
    const gpa = testing.allocator;
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    const in = "one member, and perhaps another";
    const member = try compressed(gpa, in, .{}, .{ .container = .gzip });
    defer gpa.free(member);
    const members = try std.mem.concat(gpa, u8, &.{ member, member });
    defer gpa.free(members);
    var out: [2 * in.len]u8 = undefined;
    for ([_]usize{ 1, 64 }) |size| for ([_][]const u8{ member, members }) |stream| {
        var buffer: [64]u8 = undefined;
        var r: Halting = .init(stream, size, error.ReadFailed, &buffer);
        try testing.expectError(error.ReadFailed, d.inflateReader(&r.interface, &out, .{ .accept = .gzip }));
        // One member asked for is whole, whatever the reader does next.
        r = .init(stream, size, error.ReadFailed, &buffer);
        const result = try d.inflateReader(&r.interface, &out, .{ .accept = .gzip, .members = .one });
        try testing.expectEqual(member.len, result.in_len);
        try testing.expectEqualStrings(in, out[0..result.out_len]);
    };
}

/// A reader of the bytes it is given that says whether it was asked for more.
const LastBytes = struct {
    interface: std.Io.Reader,
    asked: bool = false,

    /// `bytes` at the start of `buffer`, which has room for more.
    fn init(buffer: []u8, len: usize) LastBytes {
        return .{ .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = len } };
    }

    fn stream(r: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const last: *LastBytes = @alignCast(@fieldParentPtr("interface", r));
        last.asked = true;
        return error.ReadFailed;
    }
};

test "inflateReader does not ask the reader for more than a raw stream has" {
    const gpa = testing.allocator;
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    var out: [3000]u8 = undefined;
    for ([_]gen.Kind{ .text, .binary, .runs, .noise }) |kind| for ([_]usize{ 0, 1, 2, 3, 5, 8, 13, 100, 101, 102, 103, 3000 }) |len| {
        const in = try gen.alloc(gpa, kind, 10, len);
        defer gpa.free(in);
        for ([_]Compressor.Strategy{ .default, .fixed }) |strategy| {
            const stream = try compressed(gpa, in, .{ .strategy = strategy }, .{ .container = .raw });
            defer gpa.free(stream);
            const buffer = try gpa.alloc(u8, stream.len + 16);
            defer gpa.free(buffer);
            @memcpy(buffer[0..stream.len], stream);
            var r: LastBytes = .init(buffer, stream.len);
            const result = try d.inflateReader(&r.interface, &out, .{ .accept = .raw });
            try testing.expectEqualSlices(u8, in, out[0..result.out_len]);
            try testing.expect(!r.asked);
        }
    };
    // A dynamic block with nothing in it: few bits follow its last code length.
    var buffer: [32]u8 = undefined;
    var w: bits.Writer = .init(&buffer, 0);
    w.add(0b101, 3); // final, dynamic
    w.add(0, 5); // 257 literal and length codes
    w.add(0, 5); // one distance code
    w.add(14, 4); // 18 lengths of the code lengths' code:
    for ([_]u3{ 0, 0, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 }) |code_len| {
        w.flush();
        w.add(code_len, 3); // 18 in one bit, 0 and 1 in two
    }
    w.flush();
    w.add(0b0, 1); // 138 zeros
    w.add(127, 7);
    w.add(0b0, 1); // 118 more
    w.add(107, 7);
    w.add(0b11, 2); // the end of block: one bit
    w.add(0b01, 2); // the distance code: none
    w.add(0b0, 1); // the end of block
    w.alignToByte();
    var r: LastBytes = .init(&buffer, w.at);
    const result = try d.inflateReader(&r.interface, &out, .{ .accept = .raw });
    try testing.expect(result.finished);
    try testing.expectEqual(@as(usize, 0), result.out_len);
    try testing.expect(!r.asked);
}

test "std's streams at every level decode, zlib and gzip, and std decodes warp's" {
    const gpa = testing.allocator;
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    const levels = [_]std.compress.flate.Compress.Options{ .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9 };
    for ([_]gen.Kind{ .text, .binary, .png, .runs }) |kind| for ([_]usize{ 0, 1, 1000, 100_000 }) |len| {
        const in = try gen.alloc(gpa, kind, 9, len);
        defer gpa.free(in);
        const out = try gpa.alloc(u8, in.len);
        defer gpa.free(out);
        for (levels) |level| for ([_]std.compress.flate.Container{ .zlib, .gzip }) |kind_| {
            const stream = try stdCompressed(gpa, in, kind_, level);
            defer gpa.free(stream);
            const accept: container.Accept = if (kind_ == .zlib) .zlib else .gzip;
            const result = try d.inflate(stream, out, .{ .accept = accept });
            try testing.expectEqual(stream.len, result.in_len);
            try testing.expectEqualSlices(u8, in, out[0..result.out_len]);
        };
    };
}

test "a wrong trailer is ChecksumMismatch, for the reason it is wrong" {
    const gpa = testing.allocator;
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    const in = "hello, hello, hello, hello\n";
    var out: [64]u8 = undefined;
    const cases = [_]struct { container.Container, usize, Diagnostic.Reason }{
        // From the end: the zlib Adler-32; the gzip CRC-32, then its size.
        .{ .zlib, 1, .adler32 },
        .{ .gzip, 8, .crc32 },
        .{ .gzip, 1, .size },
    };
    for (cases) |case| {
        const stream = try compressed(gpa, in, .{}, .{ .container = case[0] });
        defer gpa.free(stream);
        stream[stream.len - case[1]] ^= 1;
        var diag: Diagnostic = undefined;
        const accept: container.Accept = if (case[0] == .zlib) .zlib else .gzip;
        try testing.expectError(error.ChecksumMismatch, d.inflate(stream, &out, .{ .accept = accept, .diagnostic = &diag }));
        try testing.expectEqual(case[2], diag.reason);
    }
}

test "a stream whose last code ends inside the bytes read past it is whole" {
    // A fixed block of three literals and its end, thirty-five bits in five
    // bytes: the decoder reads ahead past the end of the block, and the
    // bits that are there are the ones the block needs.
    const d = try newDecompressor(testing.allocator);
    defer testing.allocator.destroy(d);
    var out: [16]u8 = undefined;
    const result = try d.inflate(&.{ 0xb3, 0xdb, 0xab, 0x00, 0x00 }, &out, .{ .accept = .raw });
    try testing.expectEqualSlices(u8, "\x3e\xbd\x20", out[0..result.out_len]);
}

test "partial decoding into no output returns at once, unfinished" {
    const d = try newDecompressor(testing.allocator);
    defer testing.allocator.destroy(d);
    const stream = [_]u8{ 0x78, 0x9c, 0x4b, 0x4c, 0x04, 0x02, 0x00, 0x02, 0x87, 0x01, 0x07 };
    const result = try d.inflate(&stream, &.{}, .{ .partial = true });
    try testing.expect(!result.finished);
    try testing.expectEqual(@as(usize, 0), result.out_len);
}

test "gzip members: all of them, empty ones between, one when asked, and what follows refused or left" {
    const gpa = testing.allocator;
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    const a = try compressed(gpa, "first member, ", .{}, .{ .container = .gzip });
    defer gpa.free(a);
    const empty = try compressed(gpa, "", .{}, .{ .container = .gzip });
    defer gpa.free(empty);
    const b = try compressed(gpa, "second member", .{ .level = 1 }, .{ .container = .gzip, .gzip = .{ .name = "b.txt", .comment = "c", .extra = "xy", .header_crc = true } });
    defer gpa.free(b);
    const all = try std.mem.concat(gpa, u8, &.{ a, empty, b, empty });
    defer gpa.free(all);
    var out: [64]u8 = undefined;
    const whole = try d.inflate(all, &out, .{ .accept = .gzip });
    try testing.expectEqualStrings("first member, second member", out[0..whole.out_len]);
    try testing.expectEqual(all.len, whole.in_len);
    const one = try d.inflate(all, &out, .{ .accept = .gzip, .members = .one });
    try testing.expectEqualStrings("first member, ", out[0..one.out_len]);
    try testing.expectEqual(a.len, one.in_len);

    const trailing = try std.mem.concat(gpa, u8, &.{ a, "junk" });
    defer gpa.free(trailing);
    var diag: Diagnostic = undefined;
    try testing.expectError(error.InvalidStream, d.inflate(trailing, &out, .{ .accept = .gzip, .diagnostic = &diag }));
    try testing.expectEqual(Diagnostic.Reason.trailing_data, diag.reason);
    try testing.expectEqual(@as(u64, 8 * a.len), diag.bit_offset.raw());
    const left = try d.inflate(trailing, &out, .{ .accept = .gzip, .members = .one });
    try testing.expectEqual(a.len, left.in_len);
}

test "gzip headers: every field written is read back, and a wrong header CRC is refused" {
    const gpa = testing.allocator;
    const header: gzip.Header = .{ .text = true, .mtime = 1_700_000_000, .xfl = 2, .os = 3, .extra = "AB\x02\x00hi", .name = "notes.txt", .comment = "made by a test", .header_crc = true };
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try gzip.writeHeader(&w, header);
    const written = w.buffered();
    try testing.expectEqual(gzip.headerLen(header), written.len);
    const parsed = try gzip.parseHeader(written);
    try testing.expectEqual(written.len, parsed.len);
    try testing.expectEqual(header.text, parsed.header.text);
    try testing.expectEqual(header.mtime, parsed.header.mtime);
    try testing.expectEqual(header.xfl, parsed.header.xfl);
    try testing.expectEqual(header.os, parsed.header.os);
    try testing.expectEqualStrings(header.extra.?, parsed.header.extra.?);
    try testing.expectEqualStrings(header.name.?, parsed.header.name.?);
    try testing.expectEqualStrings(header.comment.?, parsed.header.comment.?);
    try testing.expect(parsed.header.header_crc);
    for (0..written.len) |cut| try testing.expectError(error.Truncated, gzip.parseHeader(written[0..cut]));
    const bad = try gpa.dupe(u8, written);
    defer gpa.free(bad);
    bad[bad.len - 1] ^= 1;
    try testing.expectError(error.InvalidHeader, gzip.parseHeader(bad));
    // The decoder reads the same header, and says why it refuses the bad one.
    const stream = try compressed(gpa, "x", .{}, .{ .container = .gzip, .gzip = header });
    defer gpa.free(stream);
    try testing.expectEqualSlices(u8, written[0..8], stream[0..8]);
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    var out: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), (try d.inflate(stream, &out, .{ .accept = .gzip })).out_len);
    stream[written.len - 1] ^= 1;
    var diag: Diagnostic = undefined;
    try testing.expectError(error.ChecksumMismatch, d.inflate(stream, &out, .{ .accept = .gzip, .diagnostic = &diag }));
    try testing.expectEqual(Diagnostic.Reason.header_crc, diag.reason);
}

/// A field's bytes with no zero in them, or none.
fn headerField(case: *shakedown.Case) !?[]const u8 {
    if (!shakedown.gen.boolean(case.source)) return null;
    const bytes = try shakedown.gen.string(case.source, case.gpa, .{ .kind = .bytes, .max_len = 40, .average = 8 });
    for (bytes) |*b| if (b.* == 0) {
        b.* = 'z';
    };
    return bytes;
}

/// Arbitrary bytes, or a written header cut, changed or followed by more:
/// parsed whole or refused, and when parsed, written back byte for byte and
/// read the same by the parser in pieces.
fn parseAnyHeader(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const input = if (shakedown.gen.boolean(s)) try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 120, .average = 24 }) else blk: {
        const header: gzip.Header = .{
            .text = shakedown.gen.boolean(s),
            .mtime = shakedown.gen.int(s, u32),
            .xfl = shakedown.gen.int(s, u8),
            .os = shakedown.gen.int(s, u8),
            .extra = try headerField(case),
            .name = try headerField(case),
            .comment = try headerField(case),
            .header_crc = shakedown.gen.boolean(s),
        };
        const tail = try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 8, .average = 2 });
        const bytes = try case.gpa.alloc(u8, gzip.headerLen(header) + tail.len);
        var w: std.Io.Writer = .fixed(bytes);
        try gzip.writeHeader(&w, header);
        @memcpy(bytes[gzip.headerLen(header)..], tail);
        if (shakedown.gen.boolean(s)) bytes[shakedown.gen.intRange(s, usize, 0, bytes.len - 1)] ^= @as(u8, 1) << shakedown.gen.int(s, u3);
        break :blk bytes[0..shakedown.gen.intRange(s, usize, 0, bytes.len)];
    };
    case.note("{d} bytes", .{input.len});
    const whole = gzip.parseHeader(input);

    var parser: gzip.Parser = .{};
    var buffers: [3][64]u8 = undefined;
    var fields: gzip.Fields = .{ .extra_buffer = &buffers[0], .name_buffer = &buffers[1], .comment_buffer = &buffers[2] };
    var at: usize = 0;
    var status: gzip.Parser.Status = .more;
    while (at < input.len and status == .more) {
        const piece = input[at..][0..shakedown.gen.intRange(s, usize, 1, input.len - at)];
        const fed = parser.feed(piece, &fields);
        at += fed.used;
        status = fed.status;
    }

    const parsed = whole catch |err| {
        try testing.expectEqual(@as(gzip.Parser.Status, if (err == error.Truncated) .more else .invalid), status);
        return;
    };
    try testing.expectEqual(gzip.Parser.Status.done, status);
    try testing.expectEqual(parsed.len, at);
    const header = parser.header();
    try testing.expectEqual(parsed.header.header_crc, header.header_crc);
    for ([_]?[]const u8{ parsed.header.extra, parsed.header.name, parsed.header.comment }, [_]?[]const u8{ fields.header.extra, fields.header.name, fields.header.comment }) |a, b| {
        try testing.expectEqual(a == null, b == null);
        if (a) |bytes| try testing.expectEqualStrings(bytes, b.?);
    }
    const again = try case.gpa.alloc(u8, gzip.headerLen(parsed.header));
    var w: std.Io.Writer = .fixed(again);
    try gzip.writeHeader(&w, parsed.header);
    try testing.expectEqualSlices(u8, input[0..parsed.len], again);
}

test "fuzz: any bytes into the gzip header parser are parsed whole, as in pieces, and written back the same, or refused" {
    try shakedown.check(testing.allocator, {}, parseAnyHeader, .{ .cases = 2000 });
}

test "init survives every allocation failure, at every level" {
    for (0..13) |level| {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn initOnce(gpa: std.mem.Allocator, options: Compressor.Options) !void {
                var c = try Compressor.init(gpa, options);
                c.deinit();
            }
        }.initOnce, .{Compressor.Options{ .level = @intCast(level) }});
    }
}

test "degenerate inputs compress and come back at every level: zeros, period two, period 258" {
    const gpa = testing.allocator;
    const d = try newDecompressor(gpa);
    defer gpa.destroy(d);
    const len = 300_000;
    const in = try gpa.alloc(u8, len);
    defer gpa.free(in);
    const back = try gpa.alloc(u8, len);
    defer gpa.free(back);
    for ([_]usize{ 1, 2, 258 }) |period| {
        for (in, 0..) |*b, i| b.* = @truncate((i % period) *% 151);
        for (1..13) |level| {
            const stream = try compressed(gpa, in, .{ .level = @intCast(level) }, .{});
            defer gpa.free(stream);
            const result = try d.inflate(stream, back, .{});
            try testing.expectEqualSlices(u8, in, back[0..result.out_len]);
        }
    }
}

test "whole-buffer decoding runs on a 64 KiB thread stack, the Decompressor on it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    // The bound is the frames of an ordinary build: ThreadSanitizer's
    // instrumentation makes every frame larger, and the stack with them.
    if (builtin.sanitize_thread) return error.SkipZigTest;
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 8, 200_000);
    defer gpa.free(in);
    const stream = try compressed(gpa, in, .{}, .{ .container = .gzip });
    defer gpa.free(stream);
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    const Run = struct {
        fn decode(s: []const u8, o: []u8, result: *Decompressor.InflateError!Decompressor.Result) void {
            var d: Decompressor = .init;
            result.* = d.inflate(s, o, .{ .accept = .gzip });
        }
    };
    var result: Decompressor.InflateError!Decompressor.Result = undefined;
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Run.decode, .{ stream, out, &result });
    thread.join();
    try testing.expectEqual(in.len, (try result).out_len);
    try testing.expectEqualSlices(u8, in, out);
}

/// Every refusal is an answer to arbitrary bytes.
fn refused(err: Decompressor.InflateError) void {
    switch (err) {
        error.InvalidStream, error.ChecksumMismatch, error.DictionaryMismatch, error.Truncated, error.OutputTooSmall => {},
    }
}

/// Arbitrary bytes into every decoder entry: refused cleanly or decoded,
/// and what is decoded as raw DEFLATE std decodes to the same bytes.
fn decodeAnything(_: void, case: *shakedown.Case) !void {
    const input = try shakedown.gen.string(case.source, case.gpa, .{ .kind = .bytes, .max_len = 600, .average = 64 });
    const d = try newDecompressor(case.gpa);
    const ours = try case.gpa.alloc(u8, 8192);
    for (std.enums.values(container.Accept)) |accept| for ([_]bool{ false, true }) |partial| {
        _ = d.inflate(input, ours, .{ .accept = accept, .partial = partial }) catch |err| refused(err);
    };
    var r: std.Io.Reader = .fixed(input);
    _ = d.inflateReader(&r, ours, .{ .accept = .gzip_or_zlib }) catch |err| switch (err) {
        error.ReadFailed => return error.TestUnexpectedResult,
        else => |e| refused(e),
    };
    const result = d.inflate(input, ours, .{ .accept = .raw }) catch return;
    const window = try case.gpa.alloc(u8, std.compress.flate.max_window_len);
    var sr: std.Io.Reader = .fixed(input);
    var sd: std.compress.flate.Decompress = .init(&sr, .raw, window);
    const theirs = try case.gpa.alloc(u8, result.out_len + 1);
    const n = sd.reader.readSliceShort(theirs) catch return error.TestUnexpectedResult;
    case.note("{d} input bytes, {d} decoded", .{ input.len, result.out_len });
    try testing.expectEqualSlices(u8, theirs[0..n], ours[0..result.out_len]);
}

test "fuzz: any bytes into any decoder entry are refused cleanly or decoded as std decodes them" {
    try shakedown.check(testing.allocator, {}, decodeAnything, .{ .cases = 2000 });
}

/// Arbitrary input, level, strategy and container: the stream comes back
/// whole, and std reads the same raw stream.
fn roundTripAnything(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const input = if (shakedown.gen.boolean(s))
        try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 5000, .average = 300 })
    else
        try gen.alloc(case.gpa, shakedown.gen.enumValue(s, gen.Kind), shakedown.gen.int(s, u16), shakedown.gen.intRange(s, usize, 0, 70_000));
    const options: Compressor.Options = .{ .level = shakedown.gen.intRange(s, u4, 0, 15), .strategy = shakedown.gen.enumValue(s, Compressor.Strategy) };
    const kind = shakedown.gen.enumValue(s, container.Container);
    case.note("{d} bytes, level {d}, {t}, {t}", .{ input.len, options.level, options.strategy, kind });
    const stream = try compressed(case.gpa, input, options, .{ .container = kind });
    const d = try newDecompressor(case.gpa);
    const back = try case.gpa.alloc(u8, input.len);
    const accept: container.Accept = switch (kind) {
        .raw => .raw,
        .zlib => .zlib,
        .gzip => .gzip,
    };
    const result = try d.inflate(stream, back, .{ .accept = accept });
    try testing.expectEqual(stream.len, result.in_len);
    try testing.expectEqualSlices(u8, input, back[0..result.out_len]);
}

test "fuzz: any input at any level, strategy and container comes back whole" {
    try shakedown.check(testing.allocator, {}, roundTripAnything, .{ .cases = 300 });
}

/// The bound of every compressor for an input of `len` bytes.
fn bounds(len: usize) [20]usize {
    const warp = @import("../warp.zig");
    return .{
        warp.Compressor.bound(len, .{}),
        warp.zstd.Compressor.bound(len),
        warp.lz4.blockBound(len),
        warp.lz4.Compressor.bound(len, .{}),
        warp.lz4.Compressor.bound(len, .{ .format = .legacy }),
        warp.lz4.parallel.Compressor.bound(.{}, len),
        warp.brotli.Compressor.bound(len),
        warp.bzip2.Compressor.bound(len),
        warp.bzip2.parallel.Compressor.bound(len),
        warp.lzma.Compressor.bound(.{ .lzma1 = .{} }, len),
        warp.lzma.Compressor.bound(.lzma2, len),
        warp.lzma.Compressor.bound(.{ .alone = .{} }, len),
        warp.xz.Compressor.bound(.{}, len),
        warp.xz.parallel.Compressor.bound(.{}, len),
        warp.snappy.blockBound(len),
        warp.snappy.Compressor.chunkBound(len),
        warp.snappy.streamBound(.{}, len, .{}),
        warp.gdeflate.pageBound(len),
        warp.gdeflate.bound(len),
        warp.lzw.Compress.bound(len, .{}),
    };
}

test "every codec's bound holds its input, and is maxInt(usize) where that is past the address space" {
    const most = std.math.maxInt(usize);
    for ([_]usize{ most, most - 1, most - 32 }) |len| for (bounds(len), 0..) |bound, i| {
        errdefer std.debug.print("bound {d} of {d} bytes\n", .{ i, len });
        try testing.expectEqual(most, bound);
    };
    for ([_]usize{ 0, 1, 65535, 1 << 20, most / 16 * 11, most / 16 * 13, most / 16 * 15 }) |len| for (bounds(len), 0..) |bound, i| {
        errdefer std.debug.print("bound {d} of {d} bytes\n", .{ i, len });
        try testing.expect(bound >= len);
        // A legacy LZ4 block is 8 MiB, however little of it is there.
        if (len <= 1 << 20) try testing.expect(bound < 16 << 20);
    };
    const snappy = @import("../snappy.zig");
    try testing.expectEqual(most, snappy.Index.bound(most / 16));
}

test "each type a public field holds is named from warp's public paths" {
    const warp = @import("../warp.zig");
    const named = .{
        warp.bzip2.parallel.Decompressor.Worker,  warp.bzip2.parallel.Decompressor.Outcome,
        warp.bzip2.Compress.Phase,                warp.bzip2.parallel.Compressor.Worker,
        warp.lz4.parallel.Compressor.Worker,      warp.lz4.parallel.Decompressor.Worker,
        warp.lz4.Compress.Phase,                  warp.lz4.Compressor.Bound,
        warp.lz4.Decompress.Phase,                warp.lzma.Compress.Phase,
        warp.parallel.Worker,                     warp.parallel.DecodeWorker,
        warp.snappy.Compress.Phase,               warp.snappy.Compressor.Pair(u16),
        warp.snappy.Compressor.Work,              warp.snappy.Compressor.DictTables,
        warp.snappy.Decompress.Phase,             warp.snappy.parallel.Compressor.Worker,
        warp.snappy.parallel.Decompressor.Worker, warp.Deflate.Closing,
        warp.Deflate.Closing.Stage,               warp.Deflate.Mode,
        warp.Deflate.Change,                      warp.Inflate.Tables,
        warp.xz.Compress.Phase,                   warp.xz.Decompress.Phase,
        warp.xz.parallel.Compressor.Worker,       warp.xz.parallel.Decompressor.Job,
        warp.xz.parallel.Decompressor.Worker,     warp.zstd.Compress.Phase,
        warp.zstd.Decompress.Phase,               warp.zstd.parallel.Config,
        warp.zstd.parallel.Worker,                warp.zstd.parallel.Job,
        warp.zstd.parallel.Decompressor.Slot,     warp.lz4.Compressor.Indexed,
        warp.AnyReader.State,                     warp.lzw.Compress.Phase,
    };
    try testing.expectEqual(38, named.len);
}
