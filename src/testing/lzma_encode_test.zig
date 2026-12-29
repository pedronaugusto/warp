//! LZMA, LZMA2 and `.lzma` encoding: warp's streams decode to their inputs
//! in warp's decoders at every preset and format.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const corpus = @import("corpus.zig");
const simulation = @import("simulation.zig");
const lzma = @import("../lzma.zig");
const xz = @import("../xz.zig");

const streams_corpus = @embedFile("xz-streams.corpus");

const Options = lzma.Compressor.Options;

/// The presets: 0-9, then 3, 6 and 9 extreme.
const presets = blk: {
    var p: [13]Options = undefined;
    for (0..10) |l| p[l] = .preset(l, false);
    p[10] = .preset(3, true);
    p[11] = .preset(6, true);
    p[12] = .preset(9, true);
    break :blk p;
};

/// `in` through each format at `options` (LZMA2 alone without `all`),
/// decoded back.
fn roundTrip(gpa: std.mem.Allocator, options: Options, in: []const u8, all: bool) !void {
    var c: lzma.Compressor = try .init(gpa, options, .fromRaw(in.len));
    defer c.deinit();
    const out = try gpa.alloc(u8, lzma.Compressor.bound(.{ .lzma1 = .{} }, in.len) + lzma.Compressor.alone_header_len);
    defer gpa.free(out);
    const back = try gpa.alloc(u8, in.len + 1);
    defer gpa.free(back);
    var d: lzma.Decompressor = .init;
    {
        const n = try c.compress(in, out, .lzma2);
        try testing.expect(n <= lzma.Compressor.bound(.lzma2, in.len));
        const r = try d.decompressLzma2(out[0..n], back, .{ .dictionary = options.dictionary });
        try testing.expectEqual(n, r.in_len);
        try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
    }
    if (!all) return;
    for ([_]bool{ false, true }) |marker| {
        const n = try c.compress(in, out, .{ .lzma1 = .{ .end_marker = marker } });
        const r = try d.decompressLzma1(out[0..n], back, .{
            .properties = options.properties,
            .dictionary = options.dictionary,
            .size = if (marker) null else in.len,
        });
        try testing.expectEqual(n, r.in_len);
        try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
    }
    for ([_]bool{ false, true }) |known| {
        const n = try c.compress(in, out, .{ .alone = .{ .size_known = known } });
        const r = try d.decompressAlone(out[0..n], back, .{});
        try testing.expectEqual(n, r.in_len);
        try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
    }
}

/// The corpus's inputs, each once, to `f`.
fn eachInput(gpa: std.mem.Allocator, f: anytype) !void {
    const c = try corpus.Corpus.parse(streams_corpus);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var it = c.records();
    while (it.next()) |r| {
        const spec = r.fields[3];
        if ((try seen.getOrPut(gpa, spec)).found_existing) continue;
        const in = if (spec.len == 0) try gpa.alloc(u8, 0) else try corpus.input(gpa, spec);
        defer gpa.free(in);
        errdefer std.debug.print("input {s}\n", .{spec});
        try f.run(gpa, in);
    }
}

/// The short inputs through every format at presets `first` to `last`, so
/// that each test of the three takes a part of the presets' work.
fn shortAtPresets(first: usize, last: usize) !void {
    try eachInput(testing.allocator, struct {
        first: usize,
        last: usize,
        fn run(s: @This(), gpa: std.mem.Allocator, in: []const u8) !void {
            if (in.len > 64 << 10) return;
            for (presets[s.first .. s.last + 1], s.first..) |o, i| {
                errdefer std.debug.print("preset {d}\n", .{i});
                try roundTrip(gpa, o, in, true);
            }
        }
    }{ .first = first, .last = last });
}

test "warp's LZMA, LZMA2 and .lzma streams of short inputs decode to them at presets 0-5" {
    try shortAtPresets(0, 5);
}

test "warp's LZMA, LZMA2 and .lzma streams of short inputs decode to them at presets 6-9" {
    try shortAtPresets(6, 9);
}

test "warp's LZMA, LZMA2 and .lzma streams of short inputs decode to them at presets 3e, 6e and 9e" {
    try shortAtPresets(10, 12);
}

test "warp's LZMA2 streams of long inputs decode to them at presets 0, 3, 6 and 9e" {
    try eachInput(testing.allocator, struct {
        fn run(_: @This(), gpa: std.mem.Allocator, in: []const u8) !void {
            if (in.len <= 64 << 10) return;
            for ([_]usize{ 0, 3, 6, 12 }) |i| {
                errdefer std.debug.print("preset {d}\n", .{i});
                try roundTrip(gpa, presets[i], in, false);
            }
        }
    }{});
}

test "warp's .xz streams decode to their inputs: each check, filter chain and block size" {
    try eachInput(testing.allocator, struct {
        fn run(_: @This(), gpa: std.mem.Allocator, in: []const u8) !void {
            if (in.len > 300_000) return;
            const filters = [_][]const xz.Filter{
                &.{},
                &.{.{ .delta = 4 }},
                &.{.{ .bcj = .{ .kind = .x86, .start = 0 } }},
                &.{ .{ .bcj = .{ .kind = .arm64, .start = 4096 } }, .{ .delta = 1 } },
                &.{ .{ .bcj = .{ .kind = .riscv, .start = 0 } }, .{ .bcj = .{ .kind = .armthumb, .start = 2 } }, .{ .delta = 256 } },
            };
            const checks = [_]xz.Check{ .none, .crc32, .crc64, .sha256 };
            for (filters, 0..) |chain, i| for ([_]?u64{ null, 1, 5000, 1 << 16 }) |block_size| {
                if (block_size == 1 and in.len > 2000) continue;
                const options: xz.Compressor.Options = .{
                    .lzma = .preset(@intCast(i % 4), false),
                    .check = checks[i % checks.len],
                    .filters = chain,
                    .block_size = block_size,
                    .max_input = .fromRaw(in.len),
                };
                errdefer std.debug.print("filters {d} block {?d}\n", .{ i, block_size });
                try xzRoundTrip(gpa, options, in);
            };
        }
    }{});
}

fn xzRoundTrip(gpa: std.mem.Allocator, options: xz.Compressor.Options, in: []const u8) !void {
    var c: xz.Compressor = try .init(gpa, options);
    defer c.deinit();
    const out = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
    defer gpa.free(out);
    const n = try c.compress(in, out);
    const back = try gpa.alloc(u8, in.len + 1);
    defer gpa.free(back);
    var d: xz.Decompressor = .init;
    const r = try d.decompress(out[0..n], back, .{});
    try testing.expectEqual(n, r.in_len);
    try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
    // The resumable decoder, given the stream and room for its output in
    // pieces, pairs each converter with its own filter as the whole-buffer
    // one does (a chain with a start offset once decoded wrong).
    const window = try gpa.alloc(u8, xz.Decompress.windowLength(options.lzma.dictionary));
    defer gpa.free(window);
    var z: xz.Decompress = .init(window, .{ .streams = .one });
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        const step = try z.decode(out[ip..n][0..@min(n - ip, 777)], back[op..][0..@min(back.len - op, 1001)]);
        ip += step.in_len;
        op += step.out_len;
        if (step.status == .done) break;
        try testing.expect(step.in_len != 0 or step.out_len != 0);
    }
    try testing.expectEqual(n, ip);
    try testing.expectEqualSlices(u8, in, back[0..op]);
    // Every block header names its sizes: the parallel decoder splits them.
    var stats: xz.parallel.Decompressor.Statistics = .{};
    var p: xz.parallel.Decompressor = try .init(gpa, .{ .concurrency = 2, .statistics = &stats });
    defer p.deinit();
    const r2 = try p.decompress(testing.io, out[0..n], back, .{});
    try testing.expectEqualSlices(u8, in, back[0..r2.out_len]);
    try testing.expect(!stats.serial);
}

/// `in` through the resumable encoder in pieces of `piece` bytes into
/// outputs of `room` bytes.
fn streamed(gpa: std.mem.Allocator, options: lzma.Compress.Options, in: []const u8, piece: usize, room: usize) ![]u8 {
    var s: lzma.Compress = try .init(gpa, options);
    defer s.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const buf = try gpa.alloc(u8, room);
    defer gpa.free(buf);
    var at: usize = 0;
    while (at < in.len) {
        const n = @min(piece, in.len - at);
        var part = in[at..][0..n];
        while (true) {
            const step = try s.write(part, buf);
            try out.appendSlice(gpa, buf[0..step.out_len]);
            part = part[step.in_len..];
            if (part.len == 0 and step.out_len < buf.len) break;
        }
        at += n;
    }
    while (true) {
        const d = try s.finish(buf);
        try out.appendSlice(gpa, buf[0..d.out_len]);
        if (d.done) break;
    }
    return out.toOwnedSlice(gpa);
}

test "resumable LZMA, LZMA2 and .lzma encoding writes the whole-buffer encoder's bytes, however the input arrives" {
    try eachInput(testing.allocator, struct {
        fn run(_: @This(), gpa: std.mem.Allocator, in: []const u8) !void {
            if (in.len > 300_000) return;
            const formats = [_]lzma.Compressor.Format{ .lzma2, .{ .lzma1 = .{ .end_marker = true } }, .{ .alone = .{ .size_known = false } }, .{ .alone = .{} } };
            const levels = [_]usize{ 6, 1, 0, 10 };
            for (formats, levels, 0..) |format, level, i| {
                const options: Options = presets[level];
                var c: lzma.Compressor = try .init(gpa, options, null);
                defer c.deinit();
                const whole = try gpa.alloc(u8, lzma.Compressor.bound(format, in.len));
                defer gpa.free(whole);
                const n = try c.compress(in, whole, format);
                for ([_][2]usize{ .{ 1 << 30, 1 << 20 }, .{ 7, 3 }, .{ 4096, 100 } }) |cut| {
                    if (cut[0] < 100 and in.len > 20_000) continue;
                    errdefer std.debug.print("format {d} pieces {d} room {d}\n", .{ i, cut[0], cut[1] });
                    const got = try streamed(gpa, .{ .lzma = options, .format = format, .pledged_size = .fromRaw(in.len) }, in, cut[0], cut[1]);
                    defer gpa.free(got);
                    try testing.expectEqualSlices(u8, whole[0..n], got);
                }
            }
        }
    }{});
}

test "resumable encoding slides its window: a small dictionary over a long input" {
    const gpa = testing.allocator;
    const in = try corpus.input(gpa, "text 11 950000 + zeros 8 300000 + png 10 250000 + text 11 950000");
    defer gpa.free(in);
    for ([_]usize{ 6, 1 }) |level| {
        var options = presets[level];
        options.dictionary = 1 << 16;
        var c: lzma.Compressor = try .init(gpa, options, null);
        defer c.deinit();
        const whole = try gpa.alloc(u8, lzma.Compressor.bound(.lzma2, in.len));
        defer gpa.free(whole);
        const n = try c.compress(in, whole, .lzma2);
        const got = try streamed(gpa, .{ .lzma = options }, in, 100_003, 1 << 16);
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, whole[0..n], got);
        const back = try gpa.alloc(u8, in.len);
        defer gpa.free(back);
        var d: lzma.Decompressor = .init;
        const r = try d.decompressLzma2(got, back, .{ .dictionary = options.dictionary });
        try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
    }
}

test "a stream of the fast mode goes on however many matches it has had" {
    const gpa = testing.allocator;
    const in = try corpus.input(gpa, "text 13 60000");
    defer gpa.free(in);
    for ([_]usize{ 0, 3 }) |level| {
        const options = presets[level];
        const whole = try streamed(gpa, .{ .lzma = options }, in, in.len, 1 << 16);
        defer gpa.free(whole);
        var s: lzma.Compress = try .init(gpa, .{ .lzma = options });
        defer s.deinit();
        // As after 2^31 matches of one stream.
        s.coder.match_price_count = std.math.maxInt(u32);
        s.coder.align_price_count = std.math.maxInt(u32);
        const out = try gpa.alloc(u8, lzma.Compressor.bound(.lzma2, in.len));
        defer gpa.free(out);
        const step = try s.write(in, out);
        try testing.expectEqual(in.len, step.in_len);
        const end = try s.finish(out[step.out_len..]);
        try testing.expect(end.done);
        try testing.expectEqualSlices(u8, whole, out[0 .. step.out_len + end.out_len]);
    }
}

test "a .lzma header names its dictionary rounded up as liblzma's does" {
    const gpa = testing.allocator;
    const in = "a dictionary, a dictionary and a dictionary";
    const format: lzma.Compressor.Format = .{ .alone = .{ .size_known = false } };
    for ([_][2]u32{ .{ 4096, 4096 }, .{ 4097, 6144 }, .{ 6145, 8192 }, .{ 70_000, 98_304 }, .{ 98_304, 98_304 }, .{ 100_000, 131_072 }, .{ 1 << 20, 1 << 20 } }) |case| {
        var options = presets[1];
        options.dictionary = case[0];
        var c: lzma.Compressor = try .init(gpa, options, .fromRaw(in.len));
        defer c.deinit();
        var whole: [256]u8 = undefined;
        const n = try c.compress(in, &whole, format);
        try testing.expectEqual(case[1], std.mem.readInt(u32, whole[1..5], .little));
        const got = try streamed(gpa, .{ .lzma = options, .format = format }, in, in.len, 256);
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, whole[0..n], got);
        var back: [in.len + 1]u8 = undefined;
        var d: lzma.Decompressor = .init;
        const r = try d.decompressAlone(got, &back, .{});
        try testing.expectEqualStrings(in, back[0..r.out_len]);
        // A window as long as `windowLength` says for the encoder's own dictionary reads it.
        try testing.expectEqual(@as(usize, case[1]), lzma.Decompress.windowLength(case[0]));
        const ring = try decodedInRing(gpa, options, format, in.len, got, &back, 5, 3);
        try testing.expectEqualStrings(in, back[0..ring]);
    }
}

test "a stream decodes in the window its named dictionary needs, and is refused in one 16 bytes shorter" {
    const windowNeeded = lzma.Decompress.windowNeeded;
    const gpa = testing.allocator;
    // Neither 2^n nor 2^n + 2^(n-1), nor a multiple of 16.
    const dictionary = 100_001;
    try testing.expectEqual(@as(usize, 100_016), windowNeeded(dictionary));
    try testing.expectEqual(@as(usize, 131_072), lzma.Decompress.windowLength(dictionary));
    // Noise that repeats at the dictionary's length: each match reaches as far back as one can.
    const in = try gpa.alloc(u8, 3 * dictionary);
    defer gpa.free(in);
    var prng: std.Random.DefaultPrng = .init(0x7a69);
    prng.random().bytes(in[0..dictionary]);
    for (in[dictionary..], 0..) |*b, i| b.* = in[i];
    var options = presets[1];
    options.dictionary = dictionary;
    var c: lzma.Compressor = try .init(gpa, options, .fromRaw(in.len));
    defer c.deinit();
    const stream = try gpa.alloc(u8, lzma.Compressor.bound(.{ .lzma1 = .{} }, in.len) + lzma.Compressor.alone_header_len);
    defer gpa.free(stream);
    const back = try gpa.alloc(u8, in.len);
    defer gpa.free(back);
    const window = try gpa.alloc(u8, windowNeeded(dictionary));
    defer gpa.free(window);
    const Case = struct { lzma.Compressor.Format, lzma.Decompress.Format };
    for ([_]Case{
        .{ .lzma2, .{ .lzma2 = .{ .dictionary = dictionary } } },
        .{ .{ .lzma1 = .{} }, .{ .lzma1 = .{ .properties = options.properties, .dictionary = dictionary, .size = in.len } } },
        .{ .{ .alone = .{} }, .alone },
    }) |case| {
        const n = try c.compress(in, stream, case[0]);
        // Stored noise, then matches: a stream that repeats nothing would be as long as its input.
        try testing.expect(n < dictionary + dictionary / 8);
        // A .lzma header that names the dictionary as it is, as encoders other than liblzma write it.
        if (case[1] == .alone) std.mem.writeInt(u32, stream[1..5], dictionary, .little);
        var z: lzma.Decompress = .init(window, case[1], .{});
        var ip: usize = 0;
        var op: usize = 0;
        while (op < in.len) {
            const step = try z.decode(stream[ip..@min(n, ip + 4099)], back[op..@min(in.len, op + 1009)]);
            try testing.expect(step.in_len != 0 or step.out_len != 0);
            ip += step.in_len;
            op += step.out_len;
        }
        try testing.expectEqualSlices(u8, in, back);
        var short: lzma.Decompress = .init(window[0 .. window.len - 16], case[1], .{});
        try testing.expectError(error.WindowTooLarge, short.decode(stream[0..n], back));
    }
}

test "the window a named dictionary needs is never longer than the one for an encoder's" {
    const Decompress = lzma.Decompress;
    var around: u64 = 1;
    while (around != 0) : (around <<= 1) {
        for ([_]u64{ around, around | (around >> 1) }) |size| for ([_]u64{ size - 1, size, size +| 1, size +| 15, size +| 16 }) |dictionary| {
            try testing.expect(Decompress.windowNeeded(dictionary) <= Decompress.windowLength(dictionary));
            try testing.expect(Decompress.windowNeeded(dictionary) >= @min(dictionary, std.math.maxInt(usize)));
        };
    }
}

/// `in` through the resumable .xz encoder in pieces of `piece` bytes into
/// outputs of `room` bytes, flushed after the first piece if `flush_first`.
fn streamedXz(gpa: std.mem.Allocator, options: xz.Compress.Options, in: []const u8, piece: usize, room: usize, flush_first: bool) ![]u8 {
    var s: xz.Compress = try .init(gpa, options);
    defer s.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const buf = try gpa.alloc(u8, room);
    defer gpa.free(buf);
    var at: usize = 0;
    var first = true;
    while (at < in.len) {
        const n = @min(piece, in.len - at);
        var part = in[at..][0..n];
        while (true) {
            const step = try s.write(part, buf);
            try out.appendSlice(gpa, buf[0..step.out_len]);
            part = part[step.in_len..];
            if (part.len == 0 and step.out_len < buf.len) break;
        }
        at += n;
        if (first and flush_first) while (true) {
            const d = try s.flush(buf);
            try out.appendSlice(gpa, buf[0..d.out_len]);
            if (d.done) break;
        };
        first = false;
    }
    while (true) {
        const d = try s.finish(buf);
        try out.appendSlice(gpa, buf[0..d.out_len]);
        if (d.done) break;
    }
    return out.toOwnedSlice(gpa);
}

test "resumable .xz encoding: streams decode to their inputs, with and without block sizes and filters" {
    try eachInput(testing.allocator, struct {
        fn run(_: @This(), gpa: std.mem.Allocator, in: []const u8) !void {
            if (in.len > 300_000) return;
            const chains = [_][]const xz.Filter{ &.{}, &.{ .{ .bcj = .{ .kind = .x86, .start = 0 } }, .{ .delta = 2 } } };
            for (chains, 0..) |chain, i| for ([_]?u64{ null, 7000 }) |block_size| for ([_][2]usize{ .{ 1 << 30, 1 << 20 }, .{ 999, 17 } }) |cut| {
                const options: xz.Compress.Options = .{ .lzma = presets[1 + 5 * i], .check = if (i == 0) .crc32 else .sha256, .filters = chain, .block_size = block_size, .pledged_size = .fromRaw(in.len) };
                errdefer std.debug.print("chain {d} block {?d} pieces {d}\n", .{ i, block_size, cut[0] });
                const got = try streamedXz(gpa, options, in, cut[0], cut[1], true);
                defer gpa.free(got);
                const back = try gpa.alloc(u8, in.len + 1);
                defer gpa.free(back);
                var d: xz.Decompressor = .init;
                const r = try d.decompress(got, back, .{});
                try testing.expectEqual(got.len, r.in_len);
                try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
                if (block_size != null and in.len != 0) {
                    var stats: xz.parallel.Decompressor.Statistics = .{};
                    var p: xz.parallel.Decompressor = try .init(gpa, .{ .concurrency = 2, .statistics = &stats });
                    defer p.deinit();
                    _ = try p.decompress(testing.io, got, back, .{});
                    try testing.expect(!stats.serial);
                }
            };
        }
    }{});
}

test "parallel .xz encoding writes the whole-buffer encoder's stream, at any concurrency" {
    try eachInput(testing.allocator, struct {
        fn run(_: @This(), gpa: std.mem.Allocator, in: []const u8) !void {
            if (in.len > 300_000) return;
            for ([_]u64{ 3000, 1 << 16 }) |block_size| {
                const options: xz.Compressor.Options = .{ .lzma = presets[2], .check = .crc64, .filters = &.{.{ .delta = 3 }}, .block_size = block_size, .max_input = .fromRaw(in.len) };
                var c: xz.Compressor = try .init(gpa, options);
                defer c.deinit();
                const whole = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
                defer gpa.free(whole);
                const n = try c.compress(in, whole);
                for ([_]u16{ 1, 3 }) |concurrency| {
                    var p: xz.parallel.Compressor = try .init(gpa, .{ .concurrency = concurrency, .xz = options });
                    defer p.deinit();
                    const out = try gpa.alloc(u8, xz.parallel.Compressor.bound(.{ .xz = options }, in.len));
                    defer gpa.free(out);
                    const m = try p.compress(testing.io, in, out);
                    try testing.expectEqualSlices(u8, whole[0..n], out[0..m]);
                }
            }
        }
    }{});
}

/// Any options liblzma's encoder takes, with a small dictionary.
fn anyOptions(s: *shakedown.Source) Options {
    const lc = shakedown.gen.intRange(s, u4, 0, 4);
    const finder = shakedown.gen.enumValue(s, lzma.Compressor.MatchFinder);
    return .{
        .dictionary = shakedown.gen.intRange(s, u32, 4096, 1 << 18),
        .properties = .{ .lc = lc, .lp = @intCast(shakedown.gen.intRange(s, u4, 0, 4 - lc)), .pb = shakedown.gen.intRange(s, u3, 0, 4) },
        .mode = shakedown.gen.enumValue(s, lzma.Compressor.Mode),
        .match_finder = finder,
        .nice_len = shakedown.gen.intRange(s, u32, 2, 273),
        .depth = shakedown.gen.intRange(s, u32, 0, 70),
    };
}

fn anyEncoding(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gpa = case.gpa;
    var options = anyOptions(s);
    const in = switch (shakedown.gen.intRange(s, u2, 0, 2)) {
        0 => try shakedown.gen.string(s, gpa, .{ .kind = .bytes, .max_len = 3000, .average = 300 }),
        1 => blk: {
            const whole = try corpus.input(gpa, shakedown.gen.oneOf(s, []const u8, &.{ "text 1 20000", "json 6 40000", "binary 5 5000", "runs 7 100000", "png 10 250000" }));
            break :blk whole[0..shakedown.gen.intRange(s, usize, 0, whole.len)];
        },
        else => blk: {
            // Past the dictionary, repeating at nearly its length: the
            // decoders' window fills and each match reaches back nearly
            // all of it (in the resumable decoder's ring, its source just
            // ahead of where it writes).
            options.dictionary = shakedown.gen.intRange(s, u32, 4096, 16 << 10);
            const window = std.mem.alignForward(u32, options.dictionary, 16);
            const period = shakedown.gen.intRange(s, u32, window - 300, window);
            const repeated = try gpa.alloc(u8, shakedown.gen.intRange(s, usize, window + 1, 3 * window));
            for (repeated[0..@min(period, repeated.len)]) |*b| b.* = shakedown.gen.int(s, u8);
            for (repeated[@min(period, repeated.len)..], period..) |*b, i| b.* = repeated[i - period];
            break :blk repeated;
        },
    };
    const format: lzma.Compressor.Format = switch (shakedown.gen.intRange(s, u2, 0, 2)) {
        0 => .lzma2,
        1 => .{ .lzma1 = .{ .end_marker = shakedown.gen.boolean(s) } },
        else => .{ .alone = .{ .size_known = shakedown.gen.boolean(s) } },
    };
    case.note("{d} bytes, {any}, {any}", .{ in.len, options, format });
    var c: lzma.Compressor = try .init(gpa, options, if (shakedown.gen.boolean(s)) .fromRaw(in.len) else null);
    defer c.deinit();
    const out = try gpa.alloc(u8, lzma.Compressor.bound(format, in.len));
    const n = try c.compress(in, out, format);
    const back = try gpa.alloc(u8, in.len + 1);
    var d: lzma.Decompressor = .init;
    const r = switch (format) {
        .lzma2 => try d.decompressLzma2(out[0..n], back, .{ .dictionary = options.dictionary }),
        .lzma1 => |o| try d.decompressLzma1(out[0..n], back, .{ .properties = options.properties, .dictionary = options.dictionary, .size = if (o.end_marker) null else in.len }),
        .alone => try d.decompressAlone(out[0..n], back, .{}),
    };
    try testing.expectEqual(n, r.in_len);
    try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
    // The resumable decoder too, its ring the window the dictionary asks
    // for and no larger, in pieces.
    const ring = try decodedInRing(gpa, options, format, in.len, out[0..n], back, shakedown.gen.intRange(s, usize, 1, 5000), shakedown.gen.intRange(s, usize, 1, 3000));
    try testing.expectEqualSlices(u8, in, back[0..ring]);
    // The same bytes from the resumable encoder, with tables for any input.
    var whole: lzma.Compressor = try .init(gpa, options, null);
    defer whole.deinit();
    const m = try whole.compress(in, out, format);
    const got = try streamed(gpa, .{ .lzma = options, .format = format, .pledged_size = .fromRaw(in.len) }, in, shakedown.gen.intRange(s, usize, 1, 5000), shakedown.gen.intRange(s, usize, 1, 3000));
    try testing.expectEqualSlices(u8, out[0..m], got);
}

/// What the resumable decoder makes of `stream` in pieces of `cut` bytes
/// into pieces of `out_cut`, its window the least that reads what an encoder
/// with `options` writes: how many bytes.
fn decodedInRing(gpa: std.mem.Allocator, options: Options, format: lzma.Compressor.Format, size: usize, stream: []const u8, out: []u8, cut: usize, out_cut: usize) !usize {
    // A raw stream needs its dictionary, up to 16 bytes, and no more.
    const window = try gpa.alloc(u8, if (format == .alone) lzma.Decompress.windowLength(options.dictionary) else lzma.Decompress.windowNeeded(options.dictionary));
    defer gpa.free(window);
    var z: lzma.Decompress = .init(window, switch (format) {
        .lzma2 => .{ .lzma2 = .{ .dictionary = options.dictionary } },
        .lzma1 => |o| .{ .lzma1 = .{ .properties = options.properties, .dictionary = options.dictionary, .size = if (o.end_marker) null else size } },
        .alone => .alone,
    }, .{});
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        const step = try z.decode(stream[ip..@min(stream.len, ip + cut)], out[op..@min(out.len, op + out_cut)]);
        ip += step.in_len;
        op += step.out_len;
        switch (step.status) {
            .end => return op,
            .output_full => if (op == out.len) return error.OutputTooSmall,
            .need_input => if (ip == stream.len) {
                try z.finish();
                return op;
            },
        }
    }
}

test "fuzz: any input at any options encodes to a stream that decodes to it, the same whole or resumable" {
    try shakedown.check(testing.allocator, {}, anyEncoding, .{ .cases = 150 });
}

test "std's .xz decoder reads warp's streams: one block or many, each check" {
    try eachInput(testing.allocator, struct {
        fn run(_: @This(), gpa: std.mem.Allocator, in: []const u8) !void {
            if (in.len > 300_000) return;
            const checks = [_]xz.Check{ .none, .crc32, .crc64, .sha256 };
            for (checks, 0..) |check, i| {
                const options: xz.Compressor.Options = .{ .lzma = presets[i * 2], .check = check, .block_size = if (i % 2 == 0) null else 40_000 };
                var c: xz.Compressor = try .init(gpa, options);
                defer c.deinit();
                const out = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
                defer gpa.free(out);
                const n = try c.compress(in, out);
                var source: std.Io.Reader = .fixed(out[0..n]);
                var d = try std.compress.xz.Decompress.init(&source, gpa, try gpa.alloc(u8, 1 << 16));
                defer d.deinit();
                const got = try d.reader.allocRemaining(gpa, .unlimited);
                defer gpa.free(got);
                try testing.expectEqualSlices(u8, in, got);
            }
        }
    }{});
}

/// A preset named in a record's parameters: "-6", "-6e", "-0".
fn presetIn(params: []const u8) !Options {
    const at = (std.mem.findScalar(u8, params, '-') orelse return error.BadCorpus) + 1;
    var end = at;
    while (end < params.len and std.ascii.isDigit(params[end])) end += 1;
    const level = try std.fmt.parseInt(u4, params[at..end], 10);
    return .preset(level, end < params.len and params[end] == 'e');
}

/// The filters a record's parameters name before "lzma2".
fn filtersIn(params: []const u8, buf: *[3]xz.Filter) ![]const xz.Filter {
    const at = (std.mem.find(u8, params, "filters ") orelse return &.{}) + "filters ".len;
    var n: usize = 0;
    var it = std.mem.splitSequence(u8, params[at..], ", ");
    while (it.next()) |f| {
        if (std.mem.eql(u8, f, "lzma2")) break;
        var words = std.mem.splitScalar(u8, f, ' ');
        const name = words.next().?;
        const arg = words.next();
        const value: u32 = if (arg) |a| try std.fmt.parseInt(u32, a[std.mem.findScalar(u8, a, '=').? + 1 ..], 10) else 0;
        buf[n] = if (std.mem.eql(u8, name, "delta")) .{ .delta = @intCast(value) } else .{ .bcj = .{ .kind = std.meta.stringToEnum(xz.Bcj, name) orelse return error.BadCorpus, .start = value } };
        n += 1;
    }
    return buf[0..n];
}

test "warp's encoder writes liblzma's streams byte for byte: .lzma, raw LZMA and LZMA2, and .xz" {
    const gpa = testing.allocator;
    const c = try corpus.Corpus.parse(streams_corpus);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| {
        const format = r.fields[1];
        const params = r.fields[2];
        const want = r.fields[4];
        errdefer std.debug.print("{s} ({s}): {s}\n", .{ format, params, r.fields[3] });
        const in = if (r.fields[3].len == 0) try gpa.alloc(u8, 0) else try corpus.input(gpa, r.fields[3]);
        defer gpa.free(in);
        var got: []u8 = undefined;
        if (std.mem.eql(u8, format, "xz")) {
            if (std.mem.startsWith(u8, params, "two streams")) continue;
            var filters: [3]xz.Filter = undefined;
            const check: xz.Check = if (std.mem.find(u8, params, "check ")) |at| std.meta.stringToEnum(xz.Check, params[at + 6 ..]).? else .crc64;
            const block: ?u64 = if (std.mem.find(u8, params, "block ")) |at| try std.fmt.parseInt(u64, params[at + 6 ..], 10) else null;
            got = try streamedXz(gpa, .{ .lzma = try presetIn(params), .check = check, .filters = try filtersIn(params, &filters), .block_size = block }, in, 1 << 30, 1 << 20, false);
        } else if (std.mem.eql(u8, format, "lzma")) {
            got = try streamed(gpa, .{ .lzma = try presetIn(params), .format = .{ .alone = .{ .size_known = false } } }, in, 1 << 30, 1 << 20);
        } else if (std.mem.startsWith(u8, format, "lzma2 ")) {
            got = try streamed(gpa, .{ .lzma = try presetIn(params) }, in, 1 << 30, 1 << 20);
        } else if (std.mem.startsWith(u8, format, "lzma1 ")) {
            var o: Options = .preset(6, false);
            o.dictionary = 1 << 20;
            o.properties = .{ .lc = @intCast(try number(format, "lc")), .lp = @intCast(try number(format, "lp")), .pb = @intCast(try number(format, "pb")) };
            got = try streamed(gpa, .{ .lzma = o, .format = .{ .lzma1 = .{ .end_marker = !std.mem.eql(u8, params, "known") } } }, in, 1 << 30, 1 << 20);
        } else continue;
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, want, got);
        count += 1;
    }
    try testing.expectEqual(129, count);
}

test "blocks shorter than the dictionary are liblzma's byte for byte, whole and in workers" {
    const gpa = testing.allocator;
    const c = try corpus.Corpus.parse(streams_corpus);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| {
        const params = r.fields[2];
        const at = std.mem.find(u8, params, "block ") orelse continue;
        if (!std.mem.eql(u8, r.fields[1], "xz")) continue;
        errdefer std.debug.print("{s}: {s}\n", .{ params, r.fields[3] });
        const in = try corpus.input(gpa, r.fields[3]);
        defer gpa.free(in);
        const options: xz.Compressor.Options = .{ .lzma = try presetIn(params), .block_size = try std.fmt.parseInt(u64, params[at + 6 ..], 10) };
        const out = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
        defer gpa.free(out);
        var whole: xz.Compressor = try .init(gpa, options);
        defer whole.deinit();
        try testing.expectEqualSlices(u8, r.fields[4], out[0..try whole.compress(in, out)]);
        var workers: xz.parallel.Compressor = try .init(gpa, .{ .concurrency = 2, .xz = options });
        defer workers.deinit();
        try testing.expectEqualSlices(u8, r.fields[4], out[0..try workers.compress(testing.io, in, out)]);
        count += 1;
    }
    try testing.expect(count >= 2);
}

fn number(format: []const u8, comptime key: []const u8) !u64 {
    const at = (std.mem.find(u8, format, " " ++ key ++ "=") orelse return error.BadCorpus) + key.len + 2;
    const end = std.mem.findScalarPos(u8, format, at, ' ') orelse format.len;
    return std.fmt.parseInt(u64, format[at..end], 10);
}

fn canceledStreams(io: std.Io, p: *xz.parallel.Decompressor, in: []const u8, out: []u8) !void {
    try testing.expectError(error.Canceled, p.decompress(io, in, out, .{}));
}

test "xz parallel decode: streams of no blocks are canceled between streams" {
    const gpa = testing.allocator;
    var c: xz.Compressor = try .init(gpa, .{});
    defer c.deinit();
    var empty: [64]u8 = undefined;
    const n = try c.compress("", &empty);
    // No block starts a job: only the stream loop's own point sees the cancel.
    const in = try gpa.alloc(u8, 64 * n);
    defer gpa.free(in);
    for (0..64) |i| @memcpy(in[i * n ..][0..n], empty[0..n]);
    var out: [16]u8 = undefined;
    var p: xz.parallel.Decompressor = try .init(gpa, .{ .concurrency = 2 });
    defer p.deinit();
    const sim = try shakedown.Sim.init(gpa, .{ .faults = &.{.{ .at = .{ .nth = .{ .call = .checkCancel, .n = 1 } }, .fault = .cancel }} });
    defer sim.deinit();
    try simulation.finished(sim.run(canceledStreams, .{ sim.io(), &p, in, &out }));
    try testing.expectEqual(@as(u64, 1), sim.faults().?.count(.checkCancel));
}

test "an .xz compressor refuses a check xz reserves, and its blocks end with the check init took" {
    const gpa = testing.allocator;
    const reserved: xz.Check = @fromBackingInt(@intCast(0x02));
    try testing.expectError(error.InvalidOptions, xz.Compressor.init(gpa, .{ .lzma = .preset(0, false), .check = reserved }));

    const options: xz.Compressor.Options = .{ .lzma = .preset(0, false), .check = .crc32 };
    var c: xz.Compressor = try .init(gpa, options);
    defer c.deinit();
    const in = "a block whose check init chose";
    const out = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
    defer gpa.free(out);
    const before = try c.block(in, out);
    c.options.check = reserved;
    const after = try c.block(in, out);
    try testing.expectEqual(before, after);
    try testing.expectEqual(std.hash.Crc32.hash(in), std.mem.readInt(u32, out[after - 4 ..][0..4], .little));
}

test "an .xz compressor refuses a filter no block header holds, and writes those at its limits" {
    const gpa = testing.allocator;
    const refused = [_]xz.Filter{
        .{ .delta = 0 },
        .{ .delta = 257 },
        .{ .delta = 65535 },
        .{ .bcj = .{ .kind = .arm64, .start = 2 } },
        .{ .bcj = .{ .kind = .ia64, .start = 8 } },
        .{ .bcj = .{ .kind = .riscv, .start = 1 } },
    };
    for (refused) |f| {
        errdefer std.debug.print("{any}\n", .{f});
        // Wherever it is in the chain.
        const filters = [_]xz.Filter{ .{ .delta = 1 }, f };
        try testing.expectError(error.InvalidOptions, xz.Compressor.init(gpa, .{ .lzma = .preset(0, false), .filters = &filters }));
        try testing.expectError(error.InvalidOptions, xz.Compress.init(gpa, .{ .lzma = .preset(0, false), .filters = &filters }));
        try testing.expectError(error.InvalidOptions, xz.parallel.Compressor.init(gpa, .{ .concurrency = 1, .xz = .{ .lzma = .preset(0, false), .filters = &filters } }));
    }
    const accepted = [_]xz.Filter{
        .{ .delta = 1 },
        .{ .delta = 256 },
        .{ .bcj = .{ .kind = .x86, .start = 3 } },
        .{ .bcj = .{ .kind = .arm64, .start = 4 } },
    };
    // Longer than the longest distance.
    var in: [700]u8 = undefined;
    for (&in, 0..) |*b, i| b.* = @truncate((i * i) >> 3);
    for (accepted) |f| {
        errdefer std.debug.print("{any}\n", .{f});
        const options: xz.Compressor.Options = .{ .lzma = .preset(0, false), .filters = &.{f}, .max_input = .fromRaw(in.len) };
        var c: xz.Compressor = try .init(gpa, options);
        defer c.deinit();
        const out = try gpa.alloc(u8, xz.Compressor.bound(options, in.len));
        defer gpa.free(out);
        const n = try c.compress(&in, out);
        var back: [in.len]u8 = undefined;
        var d: xz.Decompressor = .init;
        const r = try d.decompress(out[0..n], &back, .{});
        try testing.expectEqualSlices(u8, &in, back[0..r.out_len]);
    }
}

test "an .xz encoder of blocks no memory holds is refused as OutOfMemory, on every address space" {
    const gpa = testing.allocator;
    // Past a 32-bit address space, or the longest a wider one names.
    const past: u64 = if (@bitSizeOf(usize) == 32) 5 << 30 else std.math.maxInt(u64);
    for ([_]u64{ past, std.math.maxInt(usize) }) |block_size| {
        errdefer std.debug.print("blocks of {d} bytes\n", .{block_size});
        try testing.expectError(error.OutOfMemory, xz.Compress.init(gpa, .{ .lzma = .preset(0, false), .block_size = block_size }));
        try testing.expectError(error.OutOfMemory, xz.parallel.Compressor.init(gpa, .{ .concurrency = 1, .xz = .{ .lzma = .preset(0, false), .block_size = block_size } }));
        // The whole-buffer encoder's blocks are no longer than its input.
        const options: xz.Compressor.Options = .{ .lzma = .preset(0, false), .block_size = block_size, .max_input = .fromRaw(64) };
        var c: xz.Compressor = try .init(gpa, options);
        defer c.deinit();
        var out: [256]u8 = undefined;
        try testing.expect(try c.compress("a block of what there is", &out) <= xz.Compressor.bound(options, 24));
    }
    // Three of the largest dictionary by default, 4.5 GiB: refused before any memory is taken.
    if (@bitSizeOf(usize) == 32) {
        var largest: Options = .preset(0, false);
        largest.dictionary = lzma.Compressor.dictionary_max;
        try testing.expectError(error.OutOfMemory, xz.parallel.Compressor.init(testing.failing_allocator, .{ .xz = .{ .lzma = largest } }));
    }
}

test "an .xz stream's pledge is checked by finish wherever a flush left the block" {
    const gpa = testing.allocator;
    const in: [50]u8 = @splat('p');
    var out: [1024]u8 = undefined;
    // A flush a byte of output at a time, given up after each call it takes.
    var calls: usize = 0;
    var flushed = false;
    while (!flushed) : (calls += 1) {
        errdefer std.debug.print("{d} calls of flush\n", .{calls});
        var s: xz.Compress = try .init(gpa, .{ .lzma = .preset(0, false), .pledged_size = .fromRaw(100) });
        defer s.deinit();
        try testing.expectEqual(in.len, (try s.write(&in, &out)).in_len);
        for (0..calls) |_| flushed = (try s.flush(out[0..1])).done;
        try testing.expectError(error.SizeMismatch, s.finish(&out));
        try testing.expectError(error.Finished, s.write(&in, &out));
    }
    try testing.expect(calls > 2);
}

/// An allocator that refuses while told to.
const Refusing = struct {
    gpa: std.mem.Allocator,
    refuse: bool = false,

    fn allocator(r: *Refusing) std.mem.Allocator {
        return .{ .ptr = r, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const r: *Refusing = @ptrCast(@alignCast(context));
        return if (r.refuse) null else r.gpa.rawAlloc(len, alignment, address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const r: *Refusing = @ptrCast(@alignCast(context));
        r.gpa.rawFree(memory, alignment, address);
    }
};

test "an .xz stream refused memory loses no byte: the call made again goes on from what was given" {
    const gpa = testing.allocator;
    const in = "blocks of a few bytes, many of them, so that their records need room again and again";
    for ([_]?u64{ null, 1, 3 }) |block_size| for ([_]usize{ 1, 7, 1024 }) |room| {
        errdefer std.debug.print("block {?d}, room {d}\n", .{ block_size, room });
        const options: xz.Compress.Options = .{ .lzma = .preset(0, false), .block_size = block_size };
        const want = try streamedXz(gpa, options, in, in.len, 1024, false);
        defer gpa.free(want);
        var refusing: Refusing = .{ .gpa = gpa };
        var s: xz.Compress = try .init(refusing.allocator(), options);
        defer s.deinit();
        var got: [16384]u8 = undefined;
        var ip: usize = 0;
        var op: usize = 0;
        var refused: usize = 0;
        // Every call is made with no memory to be had, and again with some
        // where it says so.
        while (ip < in.len) {
            refusing.refuse = true;
            const step = s.write(in[ip..], got[op..][0..room]) catch |err| again: {
                try testing.expectEqual(error.OutOfMemory, err);
                refused += 1;
                refusing.refuse = false;
                break :again try s.write(in[ip..], got[op..][0..room]);
            };
            ip += step.in_len;
            op += step.out_len;
        }
        while (true) {
            refusing.refuse = true;
            const step = s.finish(got[op..][0..room]) catch |err| again: {
                try testing.expectEqual(error.OutOfMemory, err);
                refused += 1;
                refusing.refuse = false;
                break :again try s.finish(got[op..][0..room]);
            };
            op += step.out_len;
            if (step.done) break;
        }
        try testing.expect(refused >= 2);
        try testing.expectEqualSlices(u8, want, got[0..op]);
    };
}

/// A raw LZMA stream of `in` whose coder begins holding `held` bytes, 0x12
/// and then ones, with `low` before the first symbol; in pieces of `room`
/// bytes, or through a `Writer` where `room` is null.
fn holding(gpa: std.mem.Allocator, held: u64, low: u64, in: []const u8, room: ?usize) ![]u8 {
    var s: lzma.Compress = try .init(gpa, .{ .lzma = .preset(0, false), .format = .{ .lzma1 = .{ .end_marker = true } } });
    defer s.deinit();
    s.started = true;
    s.coder.rc = .{ .low = low, .cache = 0x12, .cache_size = held, .out = s.output };
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const piece = room orelse {
        var writer: lzma.Compress.Writer = .init(&s, &out.writer, &.{});
        try writer.interface.writeAll(in);
        try writer.finish();
        return out.toOwnedSlice();
    };
    const buf = try gpa.alloc(u8, piece);
    defer gpa.free(buf);
    var at: usize = 0;
    while (true) {
        const step = try s.write(in[at..], buf);
        at += step.in_len;
        try out.writer.writeAll(buf[0..step.out_len]);
        if (at == in.len and step.out_len < buf.len) break;
    }
    while (true) {
        const step = try s.finish(buf);
        try out.writer.writeAll(buf[0..step.out_len]);
        if (step.done) break;
    }
    return out.toOwnedSlice();
}

test "raw LZMA codes all its input however many bytes its coder holds for a carry" {
    const gpa = testing.allocator;
    const in = try corpus.input(gpa, "text 21 3000");
    defer gpa.free(in);
    // With `low` at its most and a first byte of 0x80 or more the held bytes
    // carry; from zero they do not.
    for ([_]u64{ 0, 0xffff_ffff }, [_]u8{ 0x10, 0xf0 }, [_]u8{ 0x12, 0x13 }, [_]u8{ 0xff, 0x00 }) |low, first, byte, repeated| {
        in[0] = first;
        const two = try holding(gpa, 2, low, in, 4096);
        defer gpa.free(two);
        try testing.expectEqualSlices(u8, &.{ byte, repeated }, two[0..2]);
        for ([_]usize{ 3, 126_971, 126_972, 131_072, 400_001 }) |held| for ([_]?usize{ 1, 1000, 1 << 20, null }) |room| {
            errdefer std.debug.print("{d} held, low {x}, room {?d}\n", .{ held, low, room });
            const got = try holding(gpa, held, low, in, room);
            defer gpa.free(got);
            try testing.expectEqual(two.len + held - 2, got.len);
            try testing.expectEqual(byte, got[0]);
            try testing.expect(std.mem.allEqual(u8, got[1..held], repeated));
            try testing.expectEqualSlices(u8, two[2..], got[held..]);
        };
    }
}
