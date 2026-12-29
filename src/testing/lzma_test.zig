//! LZMA, LZMA2, `.lzma` and `.xz` decoding against liblzma 5.8.4: its
//! streams decoded to their inputs, and its verdicts on constructed and
//! mutated streams given for the same reasons. 7-Zip 26.05's raw LZMA and
//! LZMA2, out of its 7z and zip archives, decoded to their inputs.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const corpus = @import("corpus.zig");
const lzma = @import("../lzma.zig");
const xz = @import("../xz.zig");
const FailsOnce = @import("FailsOnce.zig");

const streams_corpus = @embedFile("xz-streams.corpus");
const seven_zip_corpus = @embedFile("xz-7zip.corpus");
const invalid_corpus = @embedFile("xz-invalid.corpus");

const Error = xz.Decompressor.Error;

const Decoders = struct { lzma: lzma.Decompressor = .init, xz: xz.Decompressor = .init };

fn input(gpa: std.mem.Allocator, spec: []const u8) ![]u8 {
    return if (spec.len == 0) gpa.alloc(u8, 0) else corpus.input(gpa, spec);
}

/// A `key=value` of a format's text.
fn field(format: []const u8, comptime key: []const u8) ?[]const u8 {
    const at = (std.mem.find(u8, format, " " ++ key ++ "=") orelse return null) + key.len + 2;
    const end = std.mem.findScalarPos(u8, format, at, ' ') orelse format.len;
    return format[at..end];
}

fn number(format: []const u8, comptime key: []const u8) !u64 {
    return std.fmt.parseInt(u64, field(format, key) orelse return error.BadCorpus, 10);
}

/// `in` decoded as the record's format says; null for formats this file
/// does not read.
fn decodeAs(d: *Decoders, format: []const u8, in: []const u8, out: []u8, diag: *lzma.Diagnostic) !?(Error!lzma.Decompressor.Result) {
    if (std.mem.eql(u8, format, "xz")) return d.xz.decompress(in, out, .{ .diagnostic = diag });
    if (std.mem.eql(u8, format, "xz one")) return d.xz.decompress(in, out, .{ .streams = .one, .diagnostic = diag });
    if (std.mem.eql(u8, format, "lzma")) return d.lzma.decompressAlone(in, out, .{ .diagnostic = diag });
    if (std.mem.startsWith(u8, format, "lzma1 ")) {
        const size = field(format, "size") orelse return error.BadCorpus;
        return d.lzma.decompressLzma1(in, out, .{
            .properties = .{ .lc = @intCast(try number(format, "lc")), .lp = @intCast(try number(format, "lp")), .pb = @intCast(try number(format, "pb")) },
            .dictionary = @intCast(try number(format, "dict")),
            .size = if (std.mem.eql(u8, size, "unknown")) null else try std.fmt.parseInt(u64, size, 10),
            .diagnostic = diag,
        });
    }
    if (std.mem.startsWith(u8, format, "lzma2 ")) return d.lzma.decompressLzma2(in, out, .{ .dictionary = @intCast(try number(format, "dict")), .diagnostic = diag });
    return null;
}

test "liblzma's LZMA, LZMA2, .lzma and .xz streams decode to their inputs" {
    try testing.expectEqual(131, try decodeWhole(streams_corpus));
}

test "7-Zip's raw LZMA and LZMA2, out of its 7z and zip archives, decode to their inputs" {
    try testing.expectEqual(99, try decodeWhole(seven_zip_corpus));
}

/// Every stream of a corpus decoded whole to its input, into exactly its
/// length of output, taking exactly its `in_len`; how many there were.
fn decodeWhole(text: []const u8) !usize {
    const gpa = testing.allocator;
    var d: Decoders = .{};
    const c = try corpus.Corpus.parse(text);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| {
        errdefer std.debug.print("{s} {s} ({s}): {s}\n", .{ r.fields[0], r.fields[1], r.fields[2], r.fields[3] });
        const in = try input(gpa, r.fields[3]);
        defer gpa.free(in);
        const out = try gpa.alloc(u8, in.len);
        defer gpa.free(out);
        var diag: lzma.Diagnostic = .{};
        const result = (try decodeAs(&d, r.fields[1], r.fields[4], out, &diag)) orelse continue;
        count += 1;
        const got = result catch |err| {
            std.debug.print("{s} at {d}\n", .{ @tagName(diag.reason), diag.offset.raw() });
            return err;
        };
        try testing.expectEqual(try std.fmt.parseInt(usize, r.fields[5], 10), got.in_len);
        try testing.expectEqualSlices(u8, in, out[0..got.out_len]);
        if (in.len != 0) try testing.expectError(error.OutputTooSmall, (try decodeAs(&d, r.fields[1], r.fields[4], out[0 .. in.len - 1], &diag)).?);
    }
    return count;
}

/// liblzma's verdict, as warp answers it.
fn agrees(verdict: []const u8, result: Error!lzma.Decompressor.Result, out: []const u8) !void {
    if (std.mem.startsWith(u8, verdict, "ok ")) {
        const r = try result;
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(out[0..r.out_len], &h, .{});
        var want: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&want, verdict[3..]);
        try testing.expectEqualSlices(u8, &want, &h);
    } else if (std.mem.eql(u8, verdict, "LZMA_BUF_ERROR")) {
        try testing.expectError(error.Truncated, result);
    } else if (result) |_| return error.TestUnexpectedResult else |err| {
        try testing.expect(err == error.InvalidStream or err == error.ChecksumMismatch);
    }
}

test "liblzma's verdicts on LZMA, LZMA2, .lzma and .xz streams are warp's" {
    const gpa = testing.allocator;
    var d: Decoders = .{};
    const out = try gpa.alloc(u8, 64 << 20);
    defer gpa.free(out);
    const c = try corpus.Corpus.parse(invalid_corpus);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| {
        errdefer std.debug.print("{s} ({s}): {s}\n", .{ r.fields[0], r.fields[1], r.fields[3] });
        var diag: lzma.Diagnostic = .{};
        const result = (try decodeAs(&d, r.fields[1], r.fields[2], out, &diag)) orelse continue;
        count += 1;
        agrees(r.fields[3], result, out) catch |err| {
            std.debug.print("warp: {s} at {d}\n", .{ @tagName(diag.reason), diag.offset.raw() });
            return err;
        };
    }
    try testing.expect(count > 300);
}

/// The resumable decoder's format for a record's, null for .xz.
fn resumableFormat(format: []const u8) !?lzma.Decompress.Format {
    if (std.mem.eql(u8, format, "lzma")) return .alone;
    if (std.mem.startsWith(u8, format, "lzma1 ")) {
        const size = field(format, "size") orelse return error.BadCorpus;
        return .{ .lzma1 = .{
            .properties = .{ .lc = @intCast(try number(format, "lc")), .lp = @intCast(try number(format, "lp")), .pb = @intCast(try number(format, "pb")) },
            .dictionary = @intCast(try number(format, "dict")),
            .size = if (std.mem.eql(u8, size, "unknown")) null else try std.fmt.parseInt(u64, size, 10),
        } };
    }
    if (std.mem.startsWith(u8, format, "lzma2 ")) return .{ .lzma2 = .{ .dictionary = @intCast(try number(format, "dict")) } };
    return null;
}

/// What the resumable decoder makes of `in` given in pieces of `cut` bytes
/// (0: whole) into pieces of output of `out_cut` bytes.
fn streamed(gpa: std.mem.Allocator, format: lzma.Decompress.Format, in: []const u8, out: []u8, cut: usize, out_cut: usize) !lzma.Decompressor.Result {
    const window = try gpa.alloc(u8, 64 << 20);
    defer gpa.free(window);
    var z: lzma.Decompress = .init(window, format, .{});
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        const piece = in[ip..@min(in.len, ip + if (cut == 0) in.len else cut)];
        const room = out[op..@min(out.len, op + if (out_cut == 0) out.len else out_cut)];
        const step = try z.decode(piece, room);
        ip += step.in_len;
        op += step.out_len;
        switch (step.status) {
            .end => return .{ .in_len = ip, .out_len = op },
            .output_full => if (op == out.len) return error.OutputTooSmall,
            .need_input => if (ip == in.len) {
                try z.finish();
                return .{ .in_len = ip, .out_len = op };
            },
        }
    }
}

test "liblzma's LZMA, LZMA2 and .lzma streams decode in pieces of any size, to their exact end" {
    try testing.expectEqual(50, try decodeInPieces(streams_corpus));
}

test "7-Zip's raw LZMA and LZMA2 decode in pieces of any size, to their exact end" {
    try testing.expectEqual(99, try decodeInPieces(seven_zip_corpus));
}

/// Every raw and `.lzma` stream of a corpus decoded by the resumable
/// decoder in pieces, followed by bytes it never takes; how many there
/// were.
fn decodeInPieces(text: []const u8) !usize {
    const gpa = testing.allocator;
    const c = try corpus.Corpus.parse(text);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| {
        const format = try resumableFormat(r.fields[1]) orelse continue;
        errdefer std.debug.print("{s} {s} ({s}): {s}\n", .{ r.fields[0], r.fields[1], r.fields[2], r.fields[3] });
        count += 1;
        const in = try input(gpa, r.fields[3]);
        defer gpa.free(in);
        const out = try gpa.alloc(u8, in.len + 1);
        defer gpa.free(out);
        const stream = r.fields[4];
        // Followed by bytes that are no part of it: never taken.
        const followed = try std.mem.concat(gpa, u8, &.{ stream, "trailing" });
        defer gpa.free(followed);
        // The third: room past the input's length, which none needs.
        for ([_][3]usize{ .{ 1, 0, 0 }, .{ 7, 3, 1 }, .{ 4096, 1000, 0 }, .{ 0, 65536, 1 } }) |cuts| {
            if (cuts[0] == 1 and stream.len > 30_000) continue;
            const got = try streamed(gpa, format, followed, out[0 .. in.len + cuts[2]], cuts[0], cuts[1]);
            try testing.expectEqual(try std.fmt.parseInt(usize, r.fields[5], 10), got.in_len);
            try testing.expectEqualSlices(u8, in, out[0..got.out_len]);
        }
    }
    return count;
}

test "a dictionary past the window is refused, and one past the address space needs a window no memory holds" {
    const windowLength = lzma.Decompress.windowLength;
    const max = std.math.maxInt(usize);
    try testing.expectEqual(@as(usize, 4096), windowLength(0));
    try testing.expectEqual(@as(usize, 1 << 20), windowLength((1 << 20) - 15));
    try testing.expectEqual(@as(usize, max - 15), windowLength(max - 15));
    try testing.expectEqual(@as(usize, max), windowLength(max - 14));
    try testing.expectEqual(@as(usize, max), windowLength(std.math.maxInt(u64)));
    // A header naming the largest dictionary there is, its size unknown.
    var header: [13]u8 = @splat(0xff);
    header[0] = 0x5d;
    var window: [4096]u8 = undefined;
    var alone: lzma.Decompress = .init(&window, .alone, .{});
    try testing.expectError(error.WindowTooLarge, alone.decode(&header, &.{}));
    for ([_]lzma.Decompress.Format{
        .{ .lzma1 = .{ .dictionary = std.math.maxInt(u32) } },
        .{ .lzma2 = .{ .dictionary = std.math.maxInt(u32) } },
    }) |format| {
        var raw: lzma.Decompress = .init(&window, format, .{});
        try testing.expectError(error.WindowTooLarge, raw.decode("\x00", &.{}));
    }
}

test "a stream its marker ends fits an output of exactly its length, and says when it is cut or longer" {
    const gpa = testing.allocator;
    const text = "an end marker writes nothing, nothing, nothing: it needs no room";
    var d: lzma.Decompressor = .init;
    var stream: [256]u8 = undefined;
    var window: [4096]u8 = undefined;
    var out: [text.len]u8 = undefined;
    var options: lzma.Compressor.Options = .preset(6, false);
    options.dictionary = 4096;
    for ([_][]const u8{ "", "a", text }) |in| {
        errdefer std.debug.print("{d} bytes\n", .{in.len});
        var c: lzma.Compressor = try .init(gpa, options, .fromRaw(in.len));
        defer c.deinit();
        const raw = try c.compress(in, &stream, .{ .lzma1 = .{ .end_marker = true } });
        const r = try d.decompressLzma1(stream[0..raw], out[0..in.len], .{ .dictionary = 4096 });
        try testing.expectEqual(raw, r.in_len);
        try testing.expectEqualStrings(in, out[0..r.out_len]);
        const n = try c.compress(in, &stream, .{ .alone = .{ .size_known = false } });
        const a = try d.decompressAlone(stream[0..n], out[0..in.len], .{});
        try testing.expectEqual(n, a.in_len);
        try testing.expectEqualStrings(in, out[0..a.out_len]);
        for (0..in.len) |room| try testing.expectError(error.OutputTooSmall, d.decompressAlone(stream[0..n], out[0..room], .{}));
        for (0..n) |cut| try testing.expectError(error.Truncated, d.decompressAlone(stream[0..cut], out[0..in.len], .{}));
        // Resumable: the same end, the marker read by a call without room.
        var z: lzma.Decompress = .init(&window, .alone, .{});
        const step = try z.decode(stream[0..n], out[0..in.len]);
        try testing.expectEqual(lzma.Decompress.Step{ .in_len = n, .out_len = in.len, .status = .end }, step);
        try z.finish();
    }
}

test "a call without room for output takes nothing past a symbol cut short: any cut decodes to the stream's exact end" {
    const gpa = testing.allocator;
    var in: [600]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x5afe);
    for (&in) |*b| b.* = "abcdefgh"[prng.random().uintLessThan(u8, 8)];
    var options: lzma.Compressor.Options = .preset(6, false);
    options.dictionary = 4096;
    var c: lzma.Compressor = try .init(gpa, options, .fromRaw(in.len));
    defer c.deinit();
    var stream: [2048]u8 = undefined;
    var window: [4096]u8 = undefined;
    var out: [in.len + 1]u8 = undefined;
    const cases = [_]struct { lzma.Compressor.Format, lzma.Decompress.Format }{
        .{ .lzma2, .{ .lzma2 = .{ .dictionary = options.dictionary } } },
        .{ .{ .lzma1 = .{} }, .{ .lzma1 = .{ .dictionary = options.dictionary, .size = in.len } } },
        .{ .{ .lzma1 = .{ .end_marker = true } }, .{ .lzma1 = .{ .dictionary = options.dictionary } } },
        .{ .{ .alone = .{} }, .alone },
        .{ .{ .alone = .{ .size_known = false } }, .alone },
    };
    for (cases) |case| {
        const n = try c.compress(&in, &stream, case[0]);
        // Followed by bytes that are no part of it: never taken.
        @memset(stream[n..][0..100], 0xa5);
        const followed = stream[0 .. n + 100];
        for (0..n) |cut| {
            errdefer std.debug.print("{t}, cut at {d} of {d}\n", .{ case[0], cut, n });
            var z: lzma.Decompress = .init(&window, case[1], .{});
            const before = try z.decode(followed[0..cut], &out);
            var ip = before.in_len;
            var op = before.out_len;
            const between = try z.decode(followed[ip..], &.{});
            try testing.expectEqual(@as(usize, 0), between.out_len);
            ip += between.in_len;
            if (between.status != .end) {
                const after = try z.decode(followed[ip..], out[op..]);
                try testing.expectEqual(lzma.Decompress.Status.end, after.status);
                ip += after.in_len;
                op += after.out_len;
            }
            try testing.expectEqual(n, ip);
            try testing.expectEqualSlices(u8, &in, out[0..op]);
        }
    }
}

/// What the resumable .xz decoder makes of `in` in pieces, its window
/// given as each block's header asks, up to 64 MiB.
fn streamedXz(gpa: std.mem.Allocator, streams: xz.Streams, in: []const u8, out: []u8, cut: usize, out_cut: usize) (xz.Decompress.Error || error{ OutputTooSmall, OutOfMemory })!lzma.Decompressor.Result {
    var window: []u8 = &.{};
    defer gpa.free(window);
    var z: xz.Decompress = .init(window, .{ .streams = streams });
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        const piece = in[ip..@min(in.len, ip + if (cut == 0) in.len else cut)];
        const room = out[op..@min(out.len, op + if (out_cut == 0) out.len else out_cut)];
        const step = try z.decode(piece, room);
        ip += step.in_len;
        op += step.out_len;
        switch (step.status) {
            .done => return .{ .in_len = ip, .out_len = op },
            .output_full => if (op == out.len) return error.OutputTooSmall,
            .need_input => if (ip == in.len) {
                try z.finish();
                return .{ .in_len = ip, .out_len = op };
            },
            .need_window => {
                if (z.windowNeeded() > 64 << 20) return z.refuseWindow();
                gpa.free(window);
                window = &.{};
                window = try gpa.alloc(u8, z.windowNeeded());
                z.setWindow(window);
            },
        }
    }
}

test "liblzma's .xz streams decode in pieces of any size, the first stream to its exact end" {
    const gpa = testing.allocator;
    const c = try corpus.Corpus.parse(streams_corpus);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| {
        const one = std.mem.eql(u8, r.fields[1], "xz one");
        if (!one and !std.mem.eql(u8, r.fields[1], "xz")) continue;
        errdefer std.debug.print("{s} {s} ({s}): {s}\n", .{ r.fields[0], r.fields[1], r.fields[2], r.fields[3] });
        count += 1;
        const in = try input(gpa, r.fields[3]);
        defer gpa.free(in);
        const out = try gpa.alloc(u8, in.len + 1);
        defer gpa.free(out);
        const stream = r.fields[4];
        const in_len = try std.fmt.parseInt(usize, r.fields[5], 10);
        for ([_][2]usize{ .{ 1, 0 }, .{ 7, 3 }, .{ 4096, 1000 }, .{ 0, 65536 } }) |cuts| {
            if (cuts[0] == 1 and stream.len > 30_000) continue;
            const got = try streamedXz(gpa, if (one) .one else .all, stream, out, cuts[0], cuts[1]);
            try testing.expectEqual(in_len, got.in_len);
            try testing.expectEqualSlices(u8, in, out[0..got.out_len]);
        }
    }
    try testing.expectEqual(81, count);
}

test "the resumable .xz decoder given more room than its window decodes the stream whole" {
    const gpa = testing.allocator;
    // 64 KiB of a small alphabet, matches in a 4 KiB dictionary: a run
    // may write no more than the window holds, however much room `out` has.
    const in = try gpa.alloc(u8, 64 << 10);
    defer gpa.free(in);
    var prng: std.Random.DefaultPrng = .init(0xfeddcc1);
    for (in) |*b| b.* = "abcd"[prng.random().uintLessThan(u8, 4)];
    var options: xz.Compressor.Options = .{ .lzma = .preset(0, false) };
    options.lzma.dictionary = 4096;
    var c: xz.Compressor = try .init(gpa, options);
    defer c.deinit();
    const stream = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
    defer gpa.free(stream);
    const n = try c.compress(in, stream);
    const out = try gpa.alloc(u8, in.len + 1);
    defer gpa.free(out);
    const got = try streamedXz(gpa, .all, stream[0..n], out, 0, 0);
    try testing.expectEqual(n, got.in_len);
    try testing.expectEqualSlices(u8, in, out[0..got.out_len]);
}

test "a match reaching back nearly the whole window, its source just ahead of it in the ring, decodes: in pieces and through the reader" {
    const gpa = testing.allocator;
    // 32 KiB repeating 4090 random bytes under a 4 KiB dictionary: once the
    // ring (the dictionary's 4096 bytes) has filled, each match reaches 4090
    // back, its source six bytes ahead of where it writes in the ring and
    // overlapping it. Zig 0.17.1's tarball holds the same shape: matches
    // reaching back nearly its 64 MiB window.
    const period = 4090;
    const in = try gpa.alloc(u8, 32 << 10);
    defer gpa.free(in);
    var prng: std.Random.DefaultPrng = .init(0x0171);
    prng.random().bytes(in[0..period]);
    for (in[period..], period..) |*b, i| b.* = in[i - period];
    var options: xz.Compressor.Options = .{ .lzma = .preset(6, false) };
    options.lzma.dictionary = 4096;
    var c: xz.Compressor = try .init(gpa, options);
    defer c.deinit();
    const stream = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
    defer gpa.free(stream);
    const n = try c.compress(in, stream);
    const out = try gpa.alloc(u8, in.len + 1);
    defer gpa.free(out);
    for ([_][2]usize{ .{ 1, 0 }, .{ 7, 3 }, .{ 4096, 1000 }, .{ 0, 0 } }) |cuts| {
        const got = try streamedXz(gpa, .all, stream[0..n], out, cuts[0], cuts[1]);
        try testing.expectEqual(n, got.in_len);
        try testing.expectEqualSlices(u8, in, out[0..got.out_len]);
    }
    var source: std.Io.Reader = .fixed(stream[0..n]);
    var buffer: [4096]u8 = undefined;
    var reader: xz.Decompress.Reader = .init(gpa, &source, &buffer, xz.Decompress.windowLength(options.lzma.dictionary), .{});
    defer reader.deinit();
    const read = try reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(read);
    try testing.expectEqualSlices(u8, in, read);
}

test "xz.Decompress.Reader streams and discards with any buffer, and keeps every byte when more is asked than it holds" {
    const gpa = testing.allocator;
    var in: [5008]u8 = @splat('x');
    in[5000..].* = "\nsecond\n".*;
    const options: xz.Compressor.Options = .{ .lzma = .preset(0, false), .max_input = .fromRaw(in.len) };
    var c: xz.Compressor = try .init(gpa, options);
    defer c.deinit();
    const stream = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
    defer gpa.free(stream);
    const n = try c.compress(&in, stream);
    const window = xz.Decompress.windowLength(options.lzma.dictionary);
    var buffer: [4096]u8 = undefined;
    for ([_]usize{ 0, 1, 1000, 4096 }) |len| {
        errdefer std.debug.print("a buffer of {d} bytes\n", .{len});
        {
            var source: std.Io.Reader = .fixed(stream[0..n]);
            var reader: xz.Decompress.Reader = .init(gpa, &source, buffer[0..len], window, .{});
            defer reader.deinit();
            var got: [in.len]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&got);
            // A little read into a slice first, and again between.
            try reader.interface.readSliceAll(got[0..10]);
            writer.end = 10;
            try reader.interface.streamExact(&writer, 100);
            var one: [1]u8 = undefined;
            try reader.interface.readSliceAll(&one);
            try writer.writeAll(&one);
            try testing.expectEqual(in.len - 111, try reader.interface.streamRemaining(&writer));
            try testing.expectEqualSlices(u8, &in, writer.buffered());
        }
        var source: std.Io.Reader = .fixed(stream[0..n]);
        var reader: xz.Decompress.Reader = .init(gpa, &source, buffer[0..len], window, .{});
        defer reader.deinit();
        try testing.expectEqual(in.len, try reader.interface.discardRemaining());
    }
    var source: std.Io.Reader = .fixed(stream[0..n]);
    var reader: xz.Decompress.Reader = .init(gpa, &source, &buffer, window, .{});
    defer reader.deinit();
    try testing.expectError(error.StreamTooLong, reader.interface.takeDelimiter('\n'));
    try testing.expectEqual(buffer.len, reader.interface.bufferedLen());
    const back = try reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, &in, back);
}

test "liblzma's verdicts on .xz streams are the resumable decoder's too" {
    const gpa = testing.allocator;
    const out = try gpa.alloc(u8, 64 << 20);
    defer gpa.free(out);
    const c = try corpus.Corpus.parse(invalid_corpus);
    var it = c.records();
    while (it.next()) |r| {
        if (!std.mem.eql(u8, r.fields[1], "xz")) continue;
        errdefer std.debug.print("{s}: {s}\n", .{ r.fields[0], r.fields[3] });
        const got = streamedXz(gpa, .all, r.fields[2], out, 13, 0);
        try agrees(r.fields[3], if (got) |g| g else |err| switch (err) {
            error.WindowTooLarge, error.OutOfMemory => return err,
            else => |e| e,
        }, out);
    }
}

test "a fault between .xz streams or in their padding is refused at the same offset whole and at any cut" {
    const gpa = testing.allocator;
    var c: xz.Compressor = try .init(gpa, .{ .lzma = .preset(0, false), .check = .crc32 });
    defer c.deinit();
    var buf: [256]u8 = undefined;
    // A block whose data ends off a multiple of four, so that it has padding.
    const text = "a block with padding, a block";
    const whole, const padding_end = for (1..text.len) |n| {
        const s = buf[0..try c.compress(text[0..n], &buf)];
        // The index begins after the padding and the check of four bytes.
        const index = s.len - 12 - 4 * (@as(usize, std.mem.readInt(u32, s[s.len - 8 ..][0..4], .little)) + 1);
        if (s[index - 5] == 0 and s[index - 6] == 0 and s[index - 7] == 0) break .{ s, index - 4 };
    } else return error.NoPadding;
    var out: [256]u8 = undefined;
    for ([_][]const u8{ "not an xz stream", "\x00\x00\x00", "\x00\x00\x00\x00\x00", "\x00\x00\x00\x00not an xz stream" }, 0..) |after, i| {
        const in = try std.mem.concat(gpa, u8, &.{ whole, after, if (i == 1 or i == 2) whole else "" });
        defer gpa.free(in);
        try sameFault(in, &out);
    }
    // A byte of the block's padding.
    for (1..3) |back| {
        const in = try gpa.dupe(u8, whole);
        defer gpa.free(in);
        in[padding_end - back] = 1;
        try sameFault(in, &out);
    }
}

test "an .xz index field that breaks the format is InvalidStream where the input ends with it, whole and at any cut" {
    const gpa = testing.allocator;
    var c: xz.Compressor = try .init(gpa, .{ .lzma = .preset(0, false), .check = .crc32 });
    defer c.deinit();
    var buf: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    const whole = buf[0..try c.compress("a block of its own", &buf)];
    // The footer names the index's length, which begins with a zero and the
    // count of one block.
    const index = whole.len - 12 - 4 * (@as(usize, std.mem.readInt(u32, whole[whole.len - 8 ..][0..4], .little)) + 1);
    try testing.expectEqualSlices(u8, &.{ 0, 1 }, whole[index..][0..2]);
    // A zero byte last, and nine bytes that all say another follows.
    const malformed = [_][]const u8{ "\x80\x00", "\x80\x80\x80\x80\x80\x80\x80\x80\x80" };
    // Before it: no block's count, the count, and a block's first size.
    const before = [_][]const u8{ whole[0..12], whole[0 .. index + 2], whole[0 .. index + 2] };
    for (before, [_][]const u8{ "\x00", "", "\x05" }) |start, read| {
        for (malformed) |field_| {
            const in = try std.mem.concat(gpa, u8, &.{ start, read, field_ });
            defer gpa.free(in);
            try sameFault(in, &out);
        }
        // The same field, its last byte not there yet.
        const short = try std.mem.concat(gpa, u8, &.{ start, read, "\x80" });
        defer gpa.free(short);
        var d: xz.Decompressor = .init;
        try testing.expectError(error.Truncated, d.decompress(short, &out, .{}));
        try testing.expectError(error.Truncated, streamedXz(gpa, .all, short, &out, 1, 0));
    }
    // A first size no block has, and no second.
    const size = try std.mem.concat(gpa, u8, &.{ whole[0 .. index + 2], "\x04" });
    defer gpa.free(size);
    try sameFault(size, &out);
}

/// `in`, refused as invalid: the whole-buffer decoder's diagnostic is the
/// resumable one's, `in` given at once, in two pieces and in single bytes.
fn sameFault(in: []const u8, out: []u8) !void {
    var want: lzma.Diagnostic = .{};
    var d: xz.Decompressor = .init;
    try testing.expectError(error.InvalidStream, d.decompress(in, out, .{ .diagnostic = &want }));
    var window: [xz.Decompress.windowLength(1 << 18)]u8 = undefined;
    for (0..in.len + 1) |cut| {
        errdefer std.debug.print("cut at {d} of {d}\n", .{ cut, in.len });
        var got: lzma.Diagnostic = .{};
        var z: xz.Decompress = .init(&window, .{ .diagnostic = &got });
        var ip: usize = 0;
        const refusal = while (ip < in.len) {
            // The last round, a byte at a time.
            const end = if (cut == in.len) ip + 1 else if (ip < cut) cut else in.len;
            const step = z.decode(in[ip..end], out) catch |err| break err;
            ip += step.in_len;
        } else return error.StreamAccepted;
        try testing.expectEqual(error.InvalidStream, refusal);
        try testing.expectEqual(want, got);
    }
}

/// Arbitrary bytes, or a corpus stream mutated, as .xz and as .lzma: the
/// resumable decoders at any cuts answer as the whole-buffer ones.
fn anyStream(d: *Decoders, case: *shakedown.Case) !void {
    const s = case.source;
    const in = if (shakedown.gen.boolean(s)) try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 600, .average = 80 }) else blk: {
        const c = try corpus.Corpus.parse(streams_corpus);
        var it = c.records();
        var r = it.next().?;
        for (0..shakedown.gen.intRange(s, usize, 0, 130)) |_| r = it.next() orelse break;
        const bytes = try case.gpa.dupe(u8, r.fields[4][0..@min(r.fields[4].len, 3000)]);
        for (0..shakedown.gen.intRange(s, usize, 0, 4)) |_| bytes[shakedown.gen.intRange(s, usize, 0, bytes.len - 1)] ^= @as(u8, 1) << shakedown.gen.int(s, u3);
        break :blk bytes;
    };
    case.note("{d} bytes", .{in.len});
    const out = try case.gpa.alloc(u8, 1 << 20);
    const back = try case.gpa.alloc(u8, out.len);
    const cut = shakedown.gen.intRange(s, usize, 1, 200);
    const out_cut = shakedown.gen.intRange(s, usize, 0, 5000);
    {
        const whole = d.xz.decompress(in, out, .{});
        const got = streamedXz(case.gpa, .all, in, back, cut, out_cut);
        if (whole) |w| {
            const g = try got;
            try testing.expectEqual(w.in_len, g.in_len);
            try testing.expectEqualSlices(u8, out[0..w.out_len], back[0..g.out_len]);
        } else |err| try testing.expectError(err, got);
    }
    {
        const whole = d.lzma.decompressAlone(in, out, .{});
        const got = streamed(case.gpa, .alone, in, back, cut, out_cut);
        // A header naming a dictionary past the 64 MiB window the helper
        // gives is refused before its data.
        if (got) |_| {} else |err| if (err == error.WindowTooLarge) return;
        if (whole) |w| {
            const g = try got;
            try testing.expectEqual(w.in_len, g.in_len);
            try testing.expectEqualSlices(u8, out[0..w.out_len], back[0..g.out_len]);
        } else |err| switch (err) {
            // The resumable decoder's window is the 64 MiB the helper gives.
            error.Truncated, error.InvalidStream => try testing.expectError(err, got),
            else => {},
        }
    }
}

test "fuzz: any bytes into the resumable LZMA and .xz decoders at any cuts answer as the whole-buffer ones" {
    var d: Decoders = .{};
    try shakedown.check(testing.allocator, &d, anyStream, .{ .cases = 300 });
}

test "the reader adapters read what the decoders write, and leave what follows the stream" {
    const gpa = testing.allocator;
    const c = try corpus.Corpus.parse(streams_corpus);
    var it = c.records();
    const window = try gpa.alloc(u8, 16 << 20);
    defer gpa.free(window);
    var buffer: [4096]u8 = undefined;
    var seen: usize = 0;
    while (it.next()) |r| {
        const is_xz = std.mem.eql(u8, r.fields[1], "xz one");
        const format = try resumableFormat(r.fields[1]);
        if (!is_xz and format == null) continue;
        if (!std.mem.eql(u8, r.fields[3], "json 6 40000") and !is_xz) continue;
        seen += 1;
        const in = try input(gpa, r.fields[3]);
        defer gpa.free(in);
        const in_len = try std.fmt.parseInt(usize, r.fields[5], 10);
        var source: std.Io.Reader = .fixed(r.fields[4]);
        const got = if (is_xz) blk: {
            var reader: xz.Decompress.Reader = .init(gpa, &source, &buffer, 16 << 20, .{ .streams = .one });
            defer reader.deinit();
            break :blk try reader.interface.allocRemaining(gpa, .unlimited);
        } else blk: {
            var reader: lzma.Decompress.Reader = .init(&source, &buffer, window, format.?, .{});
            break :blk try reader.interface.allocRemaining(gpa, .unlimited);
        };
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, in, got);
        try testing.expectEqual(in_len, source.seek);
    }
    try testing.expect(seen >= 10);
}

test "the .lzma reader streams with a buffer of any length, none included, and refuses a longer line with every byte kept" {
    const gpa = testing.allocator;
    var text: [1008]u8 = @splat('x');
    text[1000..].* = "\nsecond\n".*;
    var options: lzma.Compressor.Options = .preset(6, false);
    options.dictionary = 4096;
    var c: lzma.Compressor = try .init(gpa, options, .fromRaw(text.len));
    defer c.deinit();
    var file: [1024]u8 = undefined;
    var window: [4096]u8 = undefined;
    var buffer: [64]u8 = undefined;
    var staging: [32]u8 = undefined;
    for ([_]bool{ true, false }) |known| {
        const n = try c.compress(&text, &file, .{ .alone = .{ .size_known = known } });
        for ([_]usize{ 0, 1, buffer.len }) |len| {
            errdefer std.debug.print("size known: {any}, a buffer of {d}\n", .{ known, len });
            // To a writer that grows, one of the exact length, and one
            // that holds nothing.
            var source: std.Io.Reader = .fixed(file[0..n]);
            var reader: lzma.Decompress.Reader = .init(&source, buffer[0..len], &window, .alone, .{});
            const back = try reader.interface.allocRemaining(gpa, .unlimited);
            defer gpa.free(back);
            try testing.expectEqualStrings(&text, back);
            source = .fixed(file[0..n]);
            reader = .init(&source, buffer[0..len], &window, .alone, .{});
            var exact: [text.len]u8 = undefined;
            var fixed: std.Io.Writer = .fixed(&exact);
            _ = try reader.interface.streamRemaining(&fixed);
            try testing.expectEqualStrings(&text, fixed.buffered());
            source = .fixed(file[0..n]);
            reader = .init(&source, buffer[0..len], &window, .alone, .{});
            try testing.expectEqual(text.len, try reader.interface.discardRemaining());
            // Into slices.
            source = .fixed(file[0..n]);
            reader = .init(&source, buffer[0..len], &window, .alone, .{});
            var at: usize = 0;
            while (true) {
                const got = try reader.interface.readSliceShort(&staging);
                try testing.expectEqualStrings(text[at..][0..got], staging[0..got]);
                at += got;
                if (got < staging.len) break;
            }
            try testing.expectEqual(text.len, at);
        }
        var source: std.Io.Reader = .fixed(file[0..n]);
        var reader: lzma.Decompress.Reader = .init(&source, &buffer, &window, .alone, .{});
        try testing.expectError(error.StreamTooLong, reader.interface.takeDelimiter('\n'));
        try testing.expectEqual(buffer.len, reader.interface.bufferedLen());
        const back = try reader.interface.allocRemaining(gpa, .unlimited);
        defer gpa.free(back);
        try testing.expectEqualStrings(&text, back);
        // A buffer's worth and the end: the line, whole.
        const last = text[0..buffer.len];
        const m = try c.compress(last, &file, .{ .alone = .{ .size_known = known } });
        source = .fixed(file[0..m]);
        reader = .init(&source, &buffer, &window, .alone, .{});
        try testing.expectEqualStrings(last, (try reader.interface.takeDelimiter('\n')).?);
        try testing.expect(try reader.interface.takeDelimiter('\n') == null);
    }
}

test "the parallel .xz decoder answers as the whole-buffer one, and decodes multi-block streams in workers" {
    const gpa = testing.allocator;
    var d: xz.Decompressor = .init;
    const out = try gpa.alloc(u8, 4 << 20);
    defer gpa.free(out);
    const back = try gpa.alloc(u8, out.len);
    defer gpa.free(back);
    var stats: xz.parallel.Decompressor.Statistics = .{};
    var p: xz.parallel.Decompressor = try .init(gpa, .{ .concurrency = 3, .statistics = &stats });
    defer p.deinit();
    var parallel_blocks: usize = 0;
    for ([_][]const u8{ streams_corpus, invalid_corpus }, [_]usize{ 4, 2 }, [_]usize{ 1, 3 }) |text, stream_field, format_field| {
        const c = try corpus.Corpus.parse(text);
        var it = c.records();
        while (it.next()) |r| {
            const one = std.mem.eql(u8, r.fields[format_field], "xz one");
            if (!one and !std.mem.eql(u8, r.fields[format_field], "xz")) continue;
            errdefer std.debug.print("{s}\n", .{r.fields[0]});
            const in = r.fields[stream_field];
            const options: xz.Decompressor.Options = .{ .streams = if (one) .one else .all };
            var want_diag: lzma.Diagnostic = .{};
            var got_diag: lzma.Diagnostic = .{};
            const want = d.decompress(in, out, .{ .streams = options.streams, .diagnostic = &want_diag });
            const got = p.decompress(testing.io, in, back, .{ .streams = options.streams, .diagnostic = &got_diag });
            if (want) |w| {
                const g = try got;
                try testing.expectEqual(w, g);
                try testing.expectEqualSlices(u8, out[0..w.out_len], back[0..g.out_len]);
                if (!stats.serial) parallel_blocks += stats.parallel;
            } else |err| {
                try testing.expectError(err, got);
                try testing.expectEqual(want_diag, got_diag);
            }
        }
    }
    // The two multi-block streams (10 and 4 blocks) and the single-block
    // ones with sizes.
    try testing.expect(parallel_blocks >= 14);
}

test "liblzma's filtered .xz streams: their LZMA2 through xz.FilterReader, one reader a filter, is the input" {
    const format = @import("../xz/format.zig");
    const gpa = testing.allocator;
    const c = try corpus.Corpus.parse(streams_corpus);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| {
        if (!std.mem.eql(u8, r.fields[1], "xz") or std.mem.find(u8, r.fields[2], "filters ") == null) continue;
        errdefer std.debug.print("{s} ({s}): {s}\n", .{ r.fields[1], r.fields[2], r.fields[3] });
        count += 1;
        const in = try input(gpa, r.fields[3]);
        defer gpa.free(in);
        const stream = r.fields[4];
        const check = switch (format.streamHeader(stream[0..format.header_len])) {
            .check => |k| k,
            .fault => return error.TestUnexpectedResult,
        };
        const block = stream[format.header_len..];
        var fault: format.Fault = undefined;
        const header = try format.blockHeader(.{ .check = check, .fault = &fault }, block[0 .. (@as(usize, block[0]) + 1) * 4]);
        // liblzma's filtered bytes: the block's LZMA2, decoded alone.
        var source: std.Io.Reader = .fixed(block[header.len..]);
        const window = try gpa.alloc(u8, lzma.Decompress.windowLength(header.dictionary));
        defer gpa.free(window);
        var lzma_buffer: [4096]u8 = undefined;
        var lzma2: lzma.Decompress.Reader = .init(&source, &lzma_buffer, window, .{ .lzma2 = .{ .dictionary = header.dictionary } }, .{});
        // Each filter undone, the last applied first.
        var readers: [3]xz.FilterReader = undefined;
        var buffers: [3][300]u8 = undefined;
        var top: *std.Io.Reader = &lzma2.interface;
        var i: usize = header.filter_count;
        while (i > 0) {
            i -= 1;
            readers[i] = .init(top, &buffers[i], header.filters[i]);
            top = &readers[i].interface;
        }
        const out = try gpa.alloc(u8, in.len + 1);
        defer gpa.free(out);
        const n = try top.readSliceShort(out);
        try testing.expectEqualSlices(u8, in, out[0..n]);
    }
    try testing.expectEqual(12, count);
}

/// `s` `n` times over.
fn repeated(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const text = comptime blk: {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        break :blk out;
    };
    return &text;
}

/// `in` as one .xz stream, compressed at liblzma's preset `level`.
/// `in` as one .xz stream from the streaming encoder: one block whose
/// header declares no sizes, or blocks of `block_size` whose headers do.
fn xzStream(gpa: std.mem.Allocator, in: []const u8, level: u4, block_size: ?u64) ![]u8 {
    var state: xz.Compress = try .init(gpa, .{ .lzma = .preset(level, false), .block_size = block_size });
    defer state.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var staging: [4096]u8 = undefined;
    var writer: xz.Compress.Writer = .init(&state, &out.writer, &staging);
    try writer.interface.writeAll(in);
    try writer.finish();
    return out.toOwnedSlice();
}

test "the .xz reader sizes its window from each block's header: grown for a larger dictionary, refused past its limit, no larger than a declared size" {
    const gpa = testing.allocator;
    const first = comptime repeated("a first stream, at preset 0: a 256 KiB dictionary. ", 40);
    const second = comptime repeated("a second stream, at preset 1: a 1 MiB dictionary. ", 40);
    const small = try xzStream(gpa, first, 0, null);
    defer gpa.free(small);
    const large = try xzStream(gpa, second, 1, null);
    defer gpa.free(large);
    const both = try std.mem.concat(gpa, u8, &.{ small, large });
    defer gpa.free(both);
    var buffer: [4096]u8 = undefined;

    // Room for both: the window grows at the second stream's block.
    {
        var source: std.Io.Reader = .fixed(both);
        var reader: xz.Decompress.Reader = .init(gpa, &source, &buffer, xz.Decompress.windowLength(1 << 20), .{});
        defer reader.deinit();
        const got = try reader.interface.allocRemaining(gpa, .unlimited);
        defer gpa.free(got);
        try testing.expectEqualStrings(first ++ second, got);
        try testing.expectEqual(xz.Decompress.windowLength(1 << 20), reader.state.window.len);
    }

    // Room for the first only: the second's block header is refused, where
    // it starts.
    {
        var diagnostic: lzma.Diagnostic = .{};
        var source: std.Io.Reader = .fixed(both);
        var reader: xz.Decompress.Reader = .init(gpa, &source, &buffer, xz.Decompress.windowLength(256 << 10), .{ .diagnostic = &diagnostic });
        defer reader.deinit();
        try testing.expectError(error.ReadFailed, reader.interface.allocRemaining(gpa, .unlimited));
        try testing.expectEqual(error.WindowTooLarge, reader.err().?);
        try testing.expectEqual(lzma.Diagnostic.Reason.memory_limit, diagnostic.reason);
        // The second stream's header, then its block's.
        try testing.expectEqual(small.len + 12, diagnostic.offset.raw());
    }

    // A block whose header declares its size keeps no more history than
    // it: the 1 MiB dictionary's block, sized, fits the smallest window.
    {
        const sized = try xzStream(gpa, second, 1, 1 << 20);
        defer gpa.free(sized);
        var source: std.Io.Reader = .fixed(sized);
        var reader: xz.Decompress.Reader = .init(gpa, &source, &buffer, xz.Decompress.windowLength(second.len), .{});
        defer reader.deinit();
        const got = try reader.interface.allocRemaining(gpa, .unlimited);
        defer gpa.free(got);
        try testing.expectEqualStrings(second, got);
        try testing.expectEqual(xz.Decompress.windowLength(second.len), reader.state.window.len);
    }
}

test "an .xz block naming the largest dictionary asks for a window no shorter, on every address space" {
    const format = @import("../xz/format.zig");
    const spec: format.BlockSpec = .{ .compressed = null, .uncompressed = null, .filters = &.{}, .dictionary = std.math.maxInt(u32) };
    var stream: [64]u8 = undefined;
    format.writeStreamHeader(stream[0..format.header_len], .crc32);
    format.writeBlockHeader(stream[format.header_len..], spec);
    var window: [4096]u8 = undefined;
    var state: xz.Decompress = .init(&window, .{});
    const step = try state.decode(stream[0 .. format.header_len + format.blockHeaderLen(spec)], &.{});
    try testing.expectEqual(xz.Decompress.Status.need_window, step.status);
    // 4 GiB, or all a 32-bit address space could name.
    try testing.expectEqual(@as(usize, @min(std.math.maxInt(usize), 1 << 32)), state.windowNeeded());
    try testing.expectEqual(error.WindowTooLarge, state.refuseWindow());
    try testing.expectError(error.WindowTooLarge, state.decode(&.{}, &.{}));
}

test "a writer that fails once is given every byte by an LZMA reader, neither with a buffer" {
    const gpa = testing.allocator;
    const in = comptime repeated("bytes for a writer that has no room of its own. ", 40);
    var c: lzma.Compressor = try .init(gpa, .preset(0, false), .fromRaw(in.len));
    defer c.deinit();
    const stream = try gpa.alloc(u8, lzma.Compressor.bound(.lzma2, in.len));
    defer gpa.free(stream);
    const len = try c.compress(in, stream, .lzma2);
    const dictionary = lzma.Compressor.Options.preset(0, false).dictionary;
    const window = try gpa.alloc(u8, lzma.Decompress.windowNeeded(dictionary));
    defer gpa.free(window);
    for (0..4) |left| {
        var source: std.Io.Reader = .fixed(stream[0..len]);
        var reader: lzma.Decompress.Reader = .init(&source, &.{}, window, .{ .lzma2 = .{ .dictionary = dictionary } }, .{});
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var output: FailsOnce = .init(&.{}, left);
        output.into = &out.writer;
        try testing.expectError(error.WriteFailed, reader.interface.streamRemaining(&output.writer));
        // What it did not take comes first, a slice asking for some of it.
        var some: [10]u8 = undefined;
        try reader.interface.readSliceAll(&some);
        try out.writer.writeAll(&some);
        _ = try reader.interface.streamRemaining(&output.writer);
        try testing.expectEqualStrings(in, out.written());
    }
}
