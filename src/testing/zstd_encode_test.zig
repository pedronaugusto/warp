//! Whole-buffer zstd encoding: independent decoding, bounded output,
//! continued positions, exact memory and allocation failures.
const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const inputs = @import("gen");
const zstd = @import("../zstd.zig");
const post = @import("../zstd/post.zig");
const Compressor = zstd.Compressor;

test "zstd encoder: long-distance anchors recover distant random content at every strategy" {
    const gpa = testing.allocator;
    const in = try inputs.alloc(gpa, .noise, 92, 600_000);
    defer gpa.free(in);
    @memcpy(in[400_000..], in[0..200_000]);
    var c = try Compressor.init(gpa, .{ .level = 1, .max_input = .fromRaw(in.len), .tuning = .{ .hash_log = 6, .chain_log = 6, .window_log = 20 } });
    defer c.deinit();
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    const baseline = try c.compress(in, out, .{});
    for (std.enums.values(Compressor.Strategy)) |strategy| {
        var long = try Compressor.init(gpa, .{ .level = 1, .max_input = .fromRaw(in.len), .tuning = .{ .strategy = strategy, .long_distance = true, .window_log = 20, .hash_log = 6, .chain_log = 6 } });
        defer long.deinit();
        const n = try long.compress(in, out, .{});
        if (n + 150_000 >= baseline) std.debug.print("long {t}: {d} bytes; baseline {d}\n", .{ strategy, n, baseline });
        try testing.expect(n + 150_000 < baseline);
        try roundTrip(gpa, &long, in, .{});
    }
}

test "zstd encoder: long-distance warm state stays usable at the byte counter limit" {
    const long_match = @import("../zstd/match/long.zig");
    const gpa = testing.allocator;
    const in = try inputs.alloc(gpa, .noise, 49, 128);
    defer gpa.free(in);
    var entries: [64]long_match.Entry = undefined;
    var heads: [4]u8 = undefined;
    var matches: [3]long_match.Match = undefined;
    var actual = long_match.State.init(&entries, &heads, &matches);
    var expected_entries: [64]long_match.Entry = undefined;
    var expected_heads: [4]u8 = undefined;
    var expected_matches: [3]long_match.Match = undefined;
    var expected = long_match.State.init(&expected_entries, &expected_heads, &expected_matches);
    // The counter only establishes that 64 preceding bytes warmed the hash.
    // A long-running stream must remain equivalent to that bounded state.
    actual.bytes = std.math.maxInt(usize);
    expected.bytes = 64;
    _ = actual.generate(.{ .in = in, .start = 2, .low = 2 }, 0, in.len);
    _ = expected.generate(.{ .in = in, .start = 2, .low = 2 }, 0, in.len);
    try testing.expectEqual(expected.hash, actual.hash);
    try testing.expectEqual(expected.bytes, actual.bytes);
}

test "zstd encoder: long-distance matches fit storage beyond a small size hint" {
    const gpa = testing.allocator;
    const in = try inputs.alloc(gpa, .noise, 7, 20_000);
    defer gpa.free(in);
    for (1..in.len / 512) |i| @memcpy(in[i * 512 ..][0..512], in[0..512]);
    var no_resize = shakedown.alloc.NoResize.init(gpa);
    var counter: testing.FailingAllocator = .init(no_resize.allocator(), .{});
    const options: Compressor.Options = .{ .max_input = .fromRaw(37), .tuning = .{ .long_distance = true, .window_log = 10 } };
    var c = try Compressor.init(counter.allocator(), options);
    defer c.deinit();
    try testing.expectEqual(Compressor.memory(options), counter.allocated_bytes);
    const allocations = counter.allocations;
    try roundTrip(gpa, &c, in, .{});
    try testing.expectEqual(allocations, counter.allocations);
}

test "zstd encoder: long-distance bucket wrap is deterministic across frames" {
    const gpa = testing.allocator;
    for ([_]inputs.Kind{ .text, .json, .periodic }) |kind| {
        const in = try inputs.alloc(gpa, kind, 2, 600_000);
        defer gpa.free(in);
        var c = try Compressor.init(gpa, .{ .max_input = .fromRaw(in.len), .tuning = .{ .long_distance = true } });
        defer c.deinit();
        try roundTrip(gpa, &c, in, .{});
    }
    const mixed = try inputs.alloc(gpa, .noise, 91, 1025 * 1024);
    defer gpa.free(mixed);
    for (1..1025) |packet| @memcpy(mixed[packet * 1024 ..][0..512], mixed[0..512]);
    var c = try Compressor.init(gpa, .{ .max_input = .fromRaw(mixed.len), .tuning = .{ .long_distance = true } });
    defer c.deinit();
    try roundTrip(gpa, &c, mixed, .{});
}

test "zstd encoder: attached dictionaries, repeat histories and suppressed IDs" {
    const gpa = testing.allocator;
    const captured = @import("zstd_decode_test.zig");
    var dictionaries = try captured.Dictionaries.load(gpa);
    defer dictionaries.deinit(gpa);
    const plain = try inputs.alloc(gpa, .json, 4, 4096);
    defer gpa.free(plain);
    var raw = zstd.Dictionary.raw(plain);
    const all = try gpa.alloc(*const zstd.Dictionary, dictionaries.count + 1);
    defer gpa.free(all);
    for (dictionaries.values[0..dictionaries.count], all[0..dictionaries.count]) |d, *slot| slot.* = d;
    all[dictionaries.count] = &raw;
    const d = try gpa.create(zstd.Decompressor);
    defer gpa.destroy(d);
    var out: [8192]u8 = undefined;
    var back: [4096]u8 = undefined;
    for (all) |dictionary| for (std.enums.values(Compressor.Strategy)) |strategy| {
        const options: Compressor.Options = .{ .max_input = .fromRaw(plain.len), .dictionary = dictionary, .tuning = .{ .strategy = strategy } };
        var counter: testing.FailingAllocator = .init(gpa, .{});
        var c = try Compressor.init(counter.allocator(), options);
        defer c.deinit();
        try testing.expectEqual(Compressor.memory(options), counter.allocated_bytes);
        const allocations = counter.allocations;
        for ([_]bool{ true, false }) |id| {
            const n = try c.compress(plain, &out, .{ .dictionary_id = id });
            const header = (try zstd.frameHeader(out[0..n], .standard)).zstd;
            try testing.expectEqual(if (id) dictionary.id else 0, header.dictionary_id);
            d.* = .init;
            const result = try d.decompress(out[0..n], &back, .{ .dictionaries = &.{dictionary} });
            try testing.expectEqual(plain.len, result.out_len);
            try testing.expectEqualSlices(u8, plain, &back);
            if (dictionary == &raw) try testing.expect(n < 100);
        }
        try testing.expectEqual(allocations, counter.allocations);
    };
}

test "zstd encoder: dictionary matches continue into the frame's prefix" {
    const gpa = testing.allocator;
    const dictionary = zstd.Dictionary.raw("abcdefgh");
    var c = try Compressor.init(gpa, .{ .dictionary = &dictionary, .max_input = .fromRaw(48) });
    defer c.deinit();
    const plain = "abcdefghabcdefghabcdefghabcdefghabcdefghabcdefgh";
    var out: [128]u8 = undefined;
    var back: [48]u8 = undefined;
    const n = try c.compress(plain, &out, .{});
    var d: zstd.Decompressor = .init;
    _ = try d.decompress(out[0..n], &back, .{ .dictionaries = &.{&dictionary} });
    try testing.expectEqualSlices(u8, plain, &back);
    try testing.expect(n < 30);
}

test "zstd encoder: an unrelated dictionary preserves three-byte prefix matches" {
    const gpa = testing.allocator;
    var input: [2000]u8 = undefined;
    // Repeated three-byte markers with a changing fourth byte: matches
    // of length three must survive the dictionary candidate pass.
    for (&input, 0..) |*byte, i| byte.* = if (i % 4 < 3) @intCast(i % 4 + 'A') else @truncate(i / 4);
    const dictionary = zstd.Dictionary.raw("unrelated dictionary content for this input");
    const tuning: Compressor.Tuning = .{ .min_match = 3, .strategy = .btultra2 };
    var plain = try Compressor.init(gpa, .{ .level = 19, .max_input = .fromRaw(input.len), .tuning = tuning });
    defer plain.deinit();
    var attached = try Compressor.init(gpa, .{ .level = 19, .dictionary = &dictionary, .max_input = .fromRaw(input.len), .tuning = tuning });
    defer attached.deinit();
    var encoded: [3000]u8 = undefined;
    const baseline = try plain.compress(&input, &encoded, .{ .checksum = false });
    const len = try attached.compress(&input, &encoded, .{ .checksum = false });
    try testing.expect(len <= baseline);
    var decoded: [input.len]u8 = undefined;
    const decoder = try gpa.create(zstd.Decompressor);
    defer gpa.destroy(decoder);
    decoder.* = .init;
    _ = try decoder.decompress(encoded[0..len], &decoded, .{ .dictionaries = &.{&dictionary} });
    try testing.expectEqualSlices(u8, &input, &decoded);
}

test "zstd encoder: tuning extremes normalize before sizing or searching" {
    const gpa = testing.allocator;
    const in = try inputs.alloc(gpa, .json, 4, 2048);
    defer gpa.free(in);
    for (std.enums.values(Compressor.Strategy)) |strategy| {
        var c = try Compressor.init(gpa, .{ .max_input = .fromRaw(in.len), .tuning = .{ .strategy = strategy, .window_log = 0, .hash_log = 0, .chain_log = 0, .search_log = 0, .min_match = 0 } });
        defer c.deinit();
        try roundTrip(gpa, &c, in, .{});
    }
}

test "zstd encoder: bounds saturate at the address space limit" {
    try testing.expectEqual(std.math.maxInt(usize), Compressor.bound(std.math.maxInt(usize)));
}

test "zstd encoder: unrepresentable table storage fails before allocation on 32-bit targets" {
    if (@sizeOf(usize) != 4) return;
    const tuning: zstd.Tuning = .{ .hash_log = 30, .chain_log = 29 };
    try testing.expectEqual(std.math.maxInt(usize), Compressor.memory(.{ .tuning = tuning }));
    try testing.expectError(error.OutOfMemory, Compressor.init(testing.failing_allocator, .{ .tuning = tuning }));
    try testing.expectEqual(std.math.maxInt(usize), zstd.Compress.memory(.{ .tuning = tuning }));
    try testing.expectError(error.OutOfMemory, zstd.Compress.init(testing.failing_allocator, .{ .tuning = tuning }));
}

test "zstd encoder: a pledge past a 32-bit address space keeps the tables its parameters name" {
    if (@sizeOf(usize) != 4) return;
    const gpa = testing.allocator;
    const dictionary = zstd.Dictionary.raw("a short dictionary");
    var s = try zstd.Compress.init(gpa, .{ .level = 3, .dictionary = &dictionary, .pledged_size = .fromRaw(1 << 33) });
    defer s.deinit();
    try testing.expect(s.encoder.hash_table.len >= @as(usize, 1) << s.params.hash_log);
    try testing.expect(s.encoder.chain_table.len >= @as(usize, 1) << s.params.chain_log);
}

fn roundTrip(gpa: std.mem.Allocator, c: *Compressor, in: []const u8, f: Compressor.Frame) !void {
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    const n = try c.compress(in, out, f);
    const back = try gpa.alloc(u8, in.len);
    defer gpa.free(back);
    const d = try gpa.create(zstd.Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    const r = try d.decompress(out[0..n], back, .{ .format = f.format });
    try testing.expectEqual(n, r.in_len);
    try testing.expectEqual(in.len, r.out_len);
    try testing.expectEqualSlices(u8, in, back);
    if (f.format == .standard) {
        var reader: std.Io.Reader = .fixed(out[0..n]);
        const window = try gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
        defer gpa.free(window);
        var oracle: std.compress.zstd.Decompress = .init(&reader, window, .{});
        try oracle.reader.readSliceAll(back);
        try testing.expectEqualSlices(u8, in, back);
    }
    // Reuse after another frame, into the exact compressed capacity.
    const again = try gpa.alloc(u8, n);
    defer gpa.free(again);
    try testing.expectEqual(n, try c.compress(in, again, f));
    try testing.expectEqualSlices(u8, out[0..n], again);
}

test "zstd encoder: implemented strategies round-trip boundary lengths and frame options" {
    const gpa = testing.allocator;
    const strategies = [_]Compressor.Strategy{ .fast, .dfast, .greedy, .lazy, .lazy2, .btlazy2, .btopt, .btultra, .btultra2 };
    for (strategies) |strategy| {
        var c = try Compressor.init(gpa, .{ .level = 6, .tuning = .{ .strategy = strategy }, .max_input = .fromRaw(300_000) });
        defer c.deinit();
        for (std.enums.values(inputs.Kind)) |kind| for ([_]usize{ 0, 1, 6, 7, 16, 37, 255, 256, 1024, 16384, 65535, 131072, 300_000 }) |len| {
            const in = try inputs.alloc(gpa, kind, 4, len);
            defer gpa.free(in);
            try roundTrip(gpa, &c, in, .{ .checksum = len & 1 == 0, .content_size = len % 3 == 0, .format = if (len % 5 == 0) .magicless else .standard });
        };
    }
}

test "zstd encoder: input beyond max_input stays inside caller memory" {
    const gpa = testing.allocator;
    const in = try inputs.alloc(gpa, .json, 22, 20_000);
    defer gpa.free(in);
    for (1..23) |level| {
        var c = try Compressor.init(gpa, .{ .level = @intCast(level), .max_input = .fromRaw(37) });
        defer c.deinit();
        try roundTrip(gpa, &c, in, .{});
    }
}

test "zstd encoder: input beyond max_input round-trips where its size class has another strategy" {
    const gpa = testing.allocator;
    const in = try inputs.alloc(gpa, .json, 22, 300_000);
    defer gpa.free(in);
    // Level 2 is `fast` but between 128 and 256 KiB, and levels 11 and 12
    // search rows only above 256 KiB.
    const Case = struct { level: i32, max: usize, len: usize };
    for ([_]Case{
        .{ .level = 2, .max = 1000, .len = 200_000 },
        .{ .level = 2, .max = 100_000, .len = 200_000 },
        .{ .level = 11, .max = 1000, .len = 300_000 },
        .{ .level = 11, .max = 200_000, .len = 300_000 },
        .{ .level = 12, .max = 100_000, .len = 300_000 },
        .{ .level = 12, .max = 200_000, .len = 300_000 },
    }) |case| {
        errdefer std.debug.print("level {d}, max_input {d}, {d} bytes\n", .{ case.level, case.max, case.len });
        var c = try Compressor.init(gpa, .{ .level = case.level, .max_input = .fromRaw(case.max) });
        defer c.deinit();
        try roundTrip(gpa, &c, in[0..case.len], .{});
        // A smaller input, then the larger again.
        try roundTrip(gpa, &c, in[0..500], .{});
        try roundTrip(gpa, &c, in[0..case.len], .{});
    }
}

test "zstd encoder: every input size below max_input has its tables with a dictionary attached" {
    const gpa = testing.allocator;
    const in = try inputs.alloc(gpa, .json, 23, 125_000);
    defer gpa.free(in);
    const content = try inputs.alloc(gpa, .json, 24, 1000);
    defer gpa.free(content);
    const dictionary = zstd.Dictionary.raw(content);
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    const back = try gpa.alloc(u8, in.len);
    defer gpa.free(back);
    const d = try gpa.create(zstd.Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    // Levels 12 and 13 search three-byte matches only in the smallest class.
    for ([_]i32{ 2, 6, 11, 12, 13, 14 }) |level| {
        var c = try Compressor.init(gpa, .{ .level = level, .dictionary = &dictionary, .max_input = .fromRaw(1_000_000) });
        defer c.deinit();
        for ([_]usize{ 0, 100, 15_000, 15_384, 15_385, in.len }) |len| {
            errdefer std.debug.print("level {d}, {d} bytes\n", .{ level, len });
            const n = try c.compress(in[0..len], out, .{});
            const r = try d.decompress(out[0..n], back, .{ .dictionaries = &.{&dictionary} });
            try testing.expectEqualSlices(u8, in[0..len], back[0..r.out_len]);
        }
    }
}

test "zstd encoder: any input size has its tables with a dictionary attached and a larger hash" {
    const gpa = testing.allocator;
    const in = try inputs.alloc(gpa, .text, 25, 900_000);
    defer gpa.free(in);
    const content = try inputs.alloc(gpa, .text, 26, 200_000);
    defer gpa.free(content);
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    const back = try gpa.alloc(u8, in.len);
    defer gpa.free(back);
    const d = try gpa.create(zstd.Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    // The dictionary's size class searches trees at these levels, and the
    // input's searches rows.
    for ([_]i32{ 11, 12 }) |level| for ([_]usize{ 20_000, content.len }) |dictionary_len| {
        const dictionary = zstd.Dictionary.raw(content[0..dictionary_len]);
        var c = try Compressor.init(gpa, .{ .level = level, .tuning = .{ .hash_log = 22 }, .dictionary = &dictionary });
        defer c.deinit();
        for ([_]usize{ in.len, 1000, 300_000 }) |len| {
            const n = try c.compress(in[0..len], out, .{});
            const r = try d.decompress(out[0..n], back, .{ .dictionaries = &.{&dictionary} });
            try testing.expectEqualSlices(u8, in[0..len], back[0..r.out_len]);
        }
    };
}

test "zstd encoder: the memory of every level is what a caller of 0.5 has sized its buffers by" {
    if (@bitSizeOf(usize) != 64) return error.SkipZigTest; // the counts of a 64-bit target
    const dictionary = zstd.Dictionary.raw(&@as([20_000]u8, @splat(0)));
    // Levels 1 to 22: any input; one of 100,000 bytes at most; any input with the dictionary.
    const held = [22][3]usize{
        .{ 557_099, 407_811, 1_139_577 },
        .{ 753_707, 506_115, 1_237_881 },
        .{ 1_277_995, 768_259, 1_631_097 },
        .{ 2_719_787, 1_423_619, 2_810_745 },
        .{ 3_113_003, 1_030_403, 1_762_169 },
        .{ 3_113_003, 1_030_403, 1_762_169 },
        .{ 5_734_443, 1_030_403, 1_762_169 },
        .{ 5_734_443, 1_030_403, 1_762_169 },
        .{ 10_977_323, 1_030_403, 1_762_169 },
        .{ 21_463_083, 1_030_403, 1_762_169 },
        .{ 21_612_191, 1_572_727, 2_810_745 },
        .{ 42_649_247, 2_162_551, 3_859_321 },
        .{ 34_260_639, 2_162_551, 5_974_509 },
        .{ 51_616_749, 2_712_966, 6_498_797 },
        .{ 68_393_965, 2_712_966, 6_498_797 },
        .{ 34_839_533, 2_712_966, 6_498_797 },
        .{ 51_616_749, 2_712_966, 6_498_797 },
        .{ 51_616_749, 2_712_966, 6_498_797 },
        .{ 85_171_181, 2_712_966, 6_498_797 },
        .{ 169_057_261, 2_712_966, 6_498_797 },
        .{ 336_829_421, 2_712_966, 6_498_797 },
        .{ 672_373_741, 2_712_966, 6_498_797 },
    };
    for (held, 1..) |sizes, level| {
        const settings = [3]Compressor.Options{
            .{ .level = @intCast(level) },
            .{ .level = @intCast(level), .max_input = .fromRaw(100_000) },
            .{ .level = @intCast(level), .dictionary = &dictionary },
        };
        for (sizes, settings) |size, options| try testing.expectEqual(size, Compressor.memory(options));
    }
}

test "zstd encoder: small and large calls can change the level's strategy" {
    const gpa = testing.allocator;
    for ([_]i32{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22 }) |level| {
        var c = try Compressor.init(gpa, .{ .level = level, .max_input = .fromRaw(300_000) });
        defer c.deinit();
        for ([_]usize{ 300_000, 200, 100_000, 4096, 300_000 }) |len| {
            const in = try inputs.alloc(gpa, .text, 9, len);
            defer gpa.free(in);
            try roundTrip(gpa, &c, in, .{});
        }
    }
}

test "zstd encoder: every output prefix fails cleanly and a retry is deterministic" {
    const gpa = testing.allocator;
    var c = try Compressor.init(gpa, .{ .max_input = .fromRaw(1024) });
    defer c.deinit();
    var out: [1024]u8 = undefined;
    const in = "abcabcabcabcabcabcabcabcabcabcabcabcabcabc";
    const n = try c.compress(in, &out, .{});
    const expected = try gpa.dupe(u8, out[0..n]);
    defer gpa.free(expected);
    for (0..n) |len| try testing.expectError(error.OutputTooSmall, c.compress(in, out[0..len], .{}));
    try testing.expectEqual(n, try c.compress(in, &out, .{}));
    try testing.expectEqualSlices(u8, expected, out[0..n]);
}

fn allocation(gpa: std.mem.Allocator) !void {
    var c = try Compressor.init(gpa, .{ .level = 3, .max_input = .fromRaw(1024) });
    defer c.deinit();
    var out: [128]u8 = undefined;
    _ = try c.compress("abcabcabcabcabcabc", &out, .{});
}

test "zstd encoder: allocation failure and exact memory with no allocations per call" {
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), allocation, .{});
    for ([_]i32{ -131072, -5, 1, 3, 6, 9, 13, 15, 16, 19, 22 }) |level| {
        const options: Compressor.Options = .{ .level = level, .max_input = .fromRaw(1024) };
        var counter: testing.FailingAllocator = .init(testing.allocator, .{});
        var c = try Compressor.init(counter.allocator(), options);
        defer c.deinit();
        try testing.expectEqual(Compressor.memory(options), counter.allocated_bytes);
        const n = counter.allocations;
        var out: [128]u8 = undefined;
        _ = try c.compress("abcabcabcabcabcabc", &out, .{});
        try testing.expectEqual(n, counter.allocations);
    }
}

fn property(_: void, case: *shakedown.Case) !void {
    const level = shakedown.gen.intRange(case.source, i32, -10, 22);
    const len = shakedown.gen.intRange(case.source, usize, 0, 8192);
    const in = try case.gpa.alloc(u8, len);
    const pattern = try shakedown.gen.string(case.source, case.gpa, .{ .kind = .bytes, .min_len = 1, .max_len = 100, .average = 30 });
    for (in, 0..) |*b, i| b.* = pattern[i % pattern.len];
    var c = try Compressor.init(case.gpa, .{ .level = level, .max_input = .fromRaw(len) });
    defer c.deinit();
    try roundTrip(case.gpa, &c, in, .{ .checksum = shakedown.gen.boolean(case.source), .content_size = shakedown.gen.boolean(case.source) });
}

test "zstd encoder: generated round trips shrink through shakedown" {
    try shakedown.check(testing.allocator, {}, property, .{ .cases = 100, .seed = 0x893402, .regressions = &.{"1a:8"} });
}

// One test a band of levels: the whole corpus at every level is more work
// than one test may take under the watchdog on a loaded machine.
test "zstd encoder: levels -7 to 2 meet captured size bounds" {
    try sizeBounds(&.{ -7, -6, -5, -4, -3, -2, -1, 1, 2 });
}

test "zstd encoder: levels 3 to 12 meet captured size bounds" {
    try sizeBounds(&.{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 });
}

test "zstd encoder: levels 13 to 17 meet captured size bounds" {
    try sizeBounds(&.{ 13, 14, 15, 16, 17 });
}

test "zstd encoder: levels 18 and 19 meet captured size bounds" {
    try sizeBounds(&.{ 18, 19 });
}

test "zstd encoder: levels 20 to 22 meet captured size bounds" {
    try sizeBounds(&.{ 20, 21, 22 });
}

/// Each level's output on every input of the captured corpus within 2% and
/// 800 bytes of the reference's, and each kind's total within 0.5%.
fn sizeBounds(levels: []const i32) !void {
    const gpa = testing.allocator;
    const corpus = @import("corpus.zig");
    const sizes = try corpus.Corpus.parse(@embedFile("zstd-sizes.corpus"));
    const kinds = std.enums.values(inputs.Kind);
    for (levels) |level| {
        var c = try Compressor.init(gpa, .{ .level = level });
        defer c.deinit();
        var totals: [kinds.len][2]u64 = std.mem.zeroes([kinds.len][2]u64);
        var records = sizes.records();
        while (records.next()) |r| {
            const spec = try inputs.Spec.parse(r.fields[0]);
            const in = try inputs.alloc(gpa, spec.kind, spec.seed, spec.len);
            defer gpa.free(in);
            const out = try gpa.alloc(u8, Compressor.bound(in.len));
            defer gpa.free(out);
            var values = std.mem.tokenizeScalar(u8, r.fields[1], ' ');
            const index: usize = @intCast(if (level < 0) level + 7 else level + 6);
            for (0..index) |_| _ = values.next();
            const reference = try std.fmt.parseInt(u64, values.next().?, 10);
            const n = try c.compress(in, out, .{ .checksum = false });
            const total = &totals[@backingInt(spec.kind)];
            total[0] += n;
            total[1] += reference;
            if (n * 100 > reference * 102 + 800) {
                std.debug.print("zstd level {d} {s}: {d} bytes, captured {d}\n", .{ level, r.fields[0], n, reference });
                return error.SizeContract;
            }
        }
        for (totals, kinds) |t, kind| if (t[0] * 1000 > t[1] * 1005) {
            std.debug.print("zstd level {d} {t}: total {d} bytes, captured {d}\n", .{ level, kind, t[0], t[1] });
            return error.SizeContract;
        };
    }
}

test "zstd encoder: level-six storage fits three MiB across row and chain size classes" {
    const large = try inputs.alloc(testing.allocator, .json, 91, 200_000);
    defer testing.allocator.free(large);
    const small = large[0..8192];
    var c = try zstd.Compressor.init(testing.allocator, .{ .level = 6, .max_input = .fromRaw(large.len) });
    defer c.deinit();
    const encoder = &c.encoder;
    try testing.expect(zstd.Compressor.memory(.{ .level = 6, .max_input = .fromRaw(large.len) }) <= 3 << 20);
    const output = try testing.allocator.alloc(u8, zstd.Compressor.bound(large.len));
    defer testing.allocator.free(output);
    const expected = try testing.allocator.alloc(u8, output.len);
    defer testing.allocator.free(expected);
    for ([_][]const u8{ large, small, large, small }) |input| {
        var fresh = try zstd.Compressor.init(testing.allocator, .{ .level = 6, .max_input = .fromRaw(input.len) });
        defer fresh.deinit();
        const n = try c.compress(input, output, .{});
        const m = try fresh.compress(input, expected, .{});
        try testing.expectEqualSlices(u8, expected[0..m], output[0..n]);
        encoder.reduceIndices(encoder.next_index - 2);
    }
}

test "zstd encoder: a block's partitions are each estimated once as it is cut" {
    const gpa = testing.allocator;
    const text = try inputs.alloc(gpa, .text, 51, 60_000);
    defer gpa.free(text);
    const records = try inputs.alloc(gpa, .json, 52, 60_000);
    defer gpa.free(records);
    const in = try std.mem.concat(gpa, u8, &.{ text, records });
    defer gpa.free(in);
    var c = try Compressor.init(gpa, .{ .level = 1, .max_input = .fromRaw(in.len), .tuning = .{ .strategy = .btopt, .window_log = 17 } });
    defer c.deinit();
    post.testing.estimates = 0;
    post.testing.visited = 0;
    post.testing.blocks = 0;
    try roundTrip(gpa, &c, in, .{});
    try testing.expect(post.testing.visited > post.testing.blocks);
    try testing.expectEqual(2 * post.testing.visited + post.testing.blocks, post.testing.estimates);
}
