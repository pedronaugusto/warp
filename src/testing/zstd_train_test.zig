//! Trained dictionaries: held-out size, interoperability of their tables,
//! deterministic search, finalization and temporary allocation failures.
const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const zstd = @import("../zstd.zig");
const cover = @import("../zstd/cover.zig");
const gen = @import("gen");

fn samples(gpa: std.mem.Allocator, count: usize) ![][]const u8 {
    const values = try gpa.alloc([]const u8, count);
    errdefer gpa.free(values);
    var done: usize = 0;
    errdefer for (values[0..done]) |value| gpa.free(value);
    for (values, 0..) |*value, seed| {
        value.* = try gen.alloc(gpa, .json, @intCast(seed), 256 + seed % 300);
        done += 1;
    }
    return values;
}

fn freeSamples(gpa: std.mem.Allocator, values: [][]const u8) void {
    for (values) |value| gpa.free(value);
    gpa.free(values);
}

fn roundTrip(gpa: std.mem.Allocator, dictionary: *const zstd.Dictionary, values: []const []const u8) !usize {
    var c = try zstd.Compressor.init(gpa, .{ .max_input = .fromRaw(1024), .dictionary = dictionary });
    defer c.deinit();
    var d: zstd.Decompressor = .init;
    var out: [2048]u8 = undefined;
    var back: [1024]u8 = undefined;
    var total: usize = 0;
    for (values) |value| {
        const n = try c.compress(value, &out, .{});
        const result = try d.decompress(out[0..n], back[0..value.len], .{ .dictionaries = &.{dictionary} });
        try testing.expectEqual(value.len, result.out_len);
        try testing.expectEqualSlices(u8, value, back[0..value.len]);
        total += n;
    }
    return total;
}

test "zstd training: both coverage algorithms search deterministically and improve held-out samples" {
    const gpa = testing.allocator;
    const values = try samples(gpa, 24);
    defer freeSamples(gpa, values);
    var out: [2048]u8 = undefined;
    var again: [2048]u8 = undefined;
    const d = try gpa.create(zstd.Dictionary);
    defer gpa.destroy(d);
    var plain = try zstd.Compressor.init(gpa, .{ .max_input = .fromRaw(1024) });
    defer plain.deinit();
    var encoded: [2048]u8 = undefined;
    var baseline: usize = 0;
    for (values[20..]) |value| baseline += try plain.compress(value, &encoded, .{});
    for ([_]zstd.train.Options{ .{ .steps = 3, .id = 1234 }, .{ .algorithm = .cover, .steps = 3, .id = 1234 } }) |options| {
        const n = try zstd.train.train(gpa, values[0..20], &out, options);
        const m = try zstd.train.train(gpa, values[0..20], &again, options);
        try testing.expectEqual(n, m);
        try testing.expectEqualSlices(u8, out[0..n], again[0..m]);
        d.* = try zstd.Dictionary.parse(out[0..n]);
        try testing.expectEqual(@as(u32, 1234), d.id);
        try testing.expect(try roundTrip(gpa, d, values[20..]) < baseline);
    }
}

/// `Model.select` by its definition: for each segment, every window of every
/// sample scored, and the first of the best taken.
fn selectPlainly(m: *cover.Model, out: []u8, k: usize) usize {
    @memcpy(m.frequencies, m.original);
    @memset(m.occurrences, 0);
    var cursor = out.len;
    while (cursor >= m.d) {
        var best_score: u64 = 0;
        var best: []const u8 = &.{};
        var best_ids: []const u32 = &.{};
        var base: usize = 0;
        for (m.samples) |sample| {
            defer base += sample.len;
            if (sample.len < m.d) continue;
            const len = @min(sample.len, k, cursor);
            for (0..sample.len - len + 1) |at| {
                const ids = m.ids[base + at ..][0 .. len - m.d + 1];
                var score: u64 = 0;
                for (ids) |id| {
                    if (m.occurrences[id] == 0) score += m.frequencies[id];
                    m.occurrences[id] = 1;
                }
                for (ids) |id| m.occurrences[id] = 0;
                if (score > best_score) {
                    best_score = score;
                    best = sample[at..][0..len];
                    best_ids = ids;
                }
            }
        }
        if (best_score == 0) break;
        cursor -= best.len;
        @memcpy(out[cursor..][0..best.len], best);
        for (best_ids) |id| m.frequencies[id] = 0;
    }
    const len = out.len - cursor;
    @memmove(out[0..len], out[cursor..]);
    return len;
}

test "zstd training: the segments selected are the best of all samples, one after another" {
    const gpa = testing.allocator;
    // Samples that share much, one of several stretches, and some too short.
    const values = try samples(gpa, 12);
    defer freeSamples(gpa, values);
    const long = try gen.alloc(gpa, .json, 5, 5000);
    defer gpa.free(long);
    const short = try gen.alloc(gpa, .periodic, 6, 40);
    defer gpa.free(short);
    var all: [16][]const u8 = undefined;
    @memcpy(all[0..values.len], values);
    all[12..].* = .{ long, short, short[0..5], "" };
    var out: [1000]u8 = undefined;
    var want: [1000]u8 = undefined;
    for ([_]usize{ 6, 8 }) |d| {
        var model = try cover.Model.init(gpa, &all, d, true);
        defer model.deinit(gpa);
        for ([_]usize{ 50, 300, 1000 }) |k| for ([_]usize{ 5, 256, 1000 }) |len| {
            const n = model.select(out[0..len], k);
            try testing.expectEqual(selectPlainly(&model, want[0..len], k), n);
            try testing.expectEqualSlices(u8, want[0..n], out[0..n]);
        };
    }
}

test "zstd training: a selection scores the samples a few times over, however many segments it takes" {
    const gpa = testing.allocator;
    const total = 1 << 17;
    const in = try gen.alloc(gpa, .noise, 84, total);
    defer gpa.free(in);
    var out: [8192]u8 = undefined;
    // 128 segments, from many samples and from one.
    for ([_]usize{ 1024, total }) |sample_len| {
        const values = try gpa.alloc([]const u8, total / sample_len);
        defer gpa.free(values);
        for (values, 0..) |*value, i| value.* = in[i * sample_len ..][0..sample_len];
        var model = try cover.Model.init(gpa, values, 8, true);
        defer model.deinit(gpa);
        cover.testing.visited = 0;
        try testing.expectEqual(out.len, model.select(&out, 64));
        try testing.expect(cover.testing.visited >= total - 7 * values.len);
        try testing.expect(cover.testing.visited <= 8 * total);
    }
}

test "zstd training: finalization supports overlapping content and defaults to a stable nonzero ID" {
    const gpa = testing.allocator;
    const values = try samples(gpa, 8);
    defer freeSamples(gpa, values);
    var out: [1024]u8 = undefined;
    @memcpy(out[0..values[0].len], values[0]);
    const n = try zstd.train.finalize(gpa, out[0..values[0].len], values, &out, .{});
    const d = try gpa.create(zstd.Dictionary);
    defer gpa.destroy(d);
    d.* = try zstd.Dictionary.parse(out[0..n]);
    try testing.expect(d.id != 0);
    try testing.expectEqualSlices(u8, values[0], d.content);
    _ = try roundTrip(gpa, d, values);
}

fn allocation(gpa: std.mem.Allocator) !void {
    const values: []const []const u8 = &.{ "dictionary samples repeat dictionary samples", "dictionary samples vary dictionary samples" };
    var out: [1024]u8 = undefined;
    _ = try zstd.train.train(gpa, values, &out, .{ .algorithm = .cover, .k = 16, .d = 6 });
}

test "zstd training: every temporary allocation failure is cleaned up without resize" {
    var allocator: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(allocator.allocator(), allocation, .{});
}

test "zstd training: impossible options and insufficient samples fail before allocation" {
    var out: [1024]u8 = undefined;
    try testing.expectError(error.NotEnoughSamples, zstd.train.train(testing.failing_allocator, &.{}, &out, .{}));
    try testing.expectError(error.InvalidParameters, zstd.train.train(testing.failing_allocator, &.{"enough sample bytes"}, &out, .{ .d = 3 }));
    try testing.expectError(error.InvalidParameters, zstd.train.train(testing.failing_allocator, &.{"enough sample bytes"}, &out, .{ .id = 0 }));
}

test "zstd training: finalization learns repeat offsets from sample matches" {
    const values: []const []const u8 = &.{
        "abcdefghijklmnopq!abcdefghijklmnopq?",
        "abcdefghijklmnopq@abcdefghijklmnopq#",
        "abcdefghijklmnopq$abcdefghijklmnopq%",
        "abcdefghijklmnopq^abcdefghijklmnopq&",
    };
    var out: [1024]u8 = undefined;
    const n = try zstd.train.finalize(testing.allocator, "abcdefghijklmnopq", values, &out, .{});
    const dictionary = try testing.allocator.create(zstd.Dictionary);
    defer testing.allocator.destroy(dictionary);
    dictionary.* = try .parse(out[0..n]);
    try testing.expectEqual(@as(u32, 17), dictionary.entropy.reps[0]);
    _ = try roundTrip(testing.allocator, dictionary, values);
}

test "zstd training: samples whose literals are equally common have a dictionary" {
    const gpa = testing.allocator;
    // Records of one header and a body no byte value stands out in.
    const header_len = 40;
    const record_len = 200;
    const bytes = try gen.alloc(gpa, .noise, 71, 400 * record_len);
    defer gpa.free(bytes);
    const values = try gpa.alloc([]const u8, 400);
    defer gpa.free(values);
    for (values, 0..) |*value, i| {
        const record = bytes[i * record_len ..][0..record_len];
        if (i != 0) @memcpy(record[0..header_len], bytes[0..header_len]);
        value.* = record;
    }
    var out: [1024]u8 = undefined;
    const dictionary = try gpa.create(zstd.Dictionary);
    defer gpa.destroy(dictionary);
    const n = try zstd.train.finalize(gpa, bytes[0..header_len], values, &out, .{});
    dictionary.* = try .parse(out[0..n]);
    try testing.expectEqualSlices(u8, bytes[0..header_len], dictionary.content);
    try testing.expect(try roundTrip(gpa, dictionary, values) < bytes.len);
    const m = try zstd.train.train(gpa, values, &out, .{ .k = header_len, .d = 8 });
    dictionary.* = try .parse(out[0..m]);
    _ = try roundTrip(gpa, dictionary, values);
}

test "zstd training: 256-byte dictionary buffers support training and finalization" {
    const values = try samples(testing.allocator, 24);
    defer freeSamples(testing.allocator, values);
    var out: [256]u8 = undefined;
    const dictionary = try testing.allocator.create(zstd.Dictionary);
    defer testing.allocator.destroy(dictionary);
    for ([_]zstd.train.Options{ .{ .k = 64, .d = 6 }, .{ .algorithm = .cover, .k = 64, .d = 6 } }) |options| {
        const n = try zstd.train.train(testing.allocator, values[0..20], &out, options);
        dictionary.* = try .parse(out[0..n]);
        _ = try roundTrip(testing.allocator, dictionary, values[20..]);
    }
    const n = try zstd.train.finalize(testing.allocator, values[0], values[0..20], &out, .{});
    dictionary.* = try .parse(out[0..n]);
    try testing.expectEqualSlices(u8, values[0][values[0].len - dictionary.content.len ..], dictionary.content);
    _ = try roundTrip(testing.allocator, dictionary, values[20..]);
}
