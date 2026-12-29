//! LZ4 frames over workers against the whole-buffer coders: the same bytes
//! written and the same answer given, whatever the concurrency.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = @import("gen");
const corpus = @import("corpus.zig");
const lz4 = @import("../lz4.zig");

const Compressor = lz4.parallel.Compressor;
const Decompressor = lz4.parallel.Decompressor;

/// The whole-buffer encoder's frame of `in`, in memory `gpa` owns.
fn whole(gpa: std.mem.Allocator, in: []const u8, options: lz4.Compressor.Options, f: lz4.Compressor.Frame) ![]u8 {
    var c: lz4.Compressor = try .init(gpa, options);
    defer c.deinit();
    const out = try gpa.alloc(u8, lz4.Compressor.bound(in.len, f));
    errdefer gpa.free(out);
    return gpa.realloc(out, try c.compress(in, out, f));
}

test "the parallel encoder writes the whole-buffer encoder's frame, whatever the workers" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 41, 5 * 65536 + 100);
    defer gpa.free(in);
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const dictionary = in[1000..9000];
    for ([_]lz4.Compressor.Options{ .{}, .{ .level = -5 }, .{ .level = 9 }, .{ .level = 12, .dictionary = dictionary } }) |options| {
        // The slow parsers are asked once: a block short, whole and begun.
        const slow = options.level >= 9;
        const lens: []const usize = if (slow) &.{ 1, 3 * 65536 + 1 } else &.{ 0, 1, 65535, 65536, 65537, 3 * 65536, in.len };
        for ([_]lz4.Compressor.Frame{
            .{ .block_size = .@"64KiB" },
            .{ .block_size = .@"64KiB", .block_checksum = true, .content_size = false, .dictionary_id = 5 },
            .{ .block_size = .@"256KiB", .content_checksum = false },
            .{ .format = .legacy },
        }) |f| for ([_]u16{ 1, 3, 7 }) |concurrency| {
            if (slow and concurrency != 3) continue;
            var p: Compressor = try .init(gpa, .{ .concurrency = concurrency, .compressor = options, .frame = f });
            defer p.deinit();
            for (lens) |len| {
                const want = try whole(gpa, in[0..len], options, f);
                defer gpa.free(want);
                const out = try gpa.alloc(u8, Compressor.bound(p.options, len));
                defer gpa.free(out);
                const n = try p.compress(threaded.io(), in[0..len], out);
                try testing.expectEqualSlices(u8, want, out[0..n]);
                // The frame's own length is room enough, one byte less none.
                try testing.expectEqual(n, try p.compress(threaded.io(), in[0..len], out[0..n]));
                try testing.expectError(error.OutputTooSmall, p.compress(threaded.io(), in[0..len], out[0 .. n - 1]));
            }
        };
    }
}

/// The parallel decoder's answer is the whole-buffer one's, with the same
/// diagnostic.
fn agrees(d: *Decompressor, io: std.Io, in: []const u8, out: []u8, back: []u8, options: lz4.Options) !void {
    var want_diagnostic: lz4.Diagnostic = .{};
    var got_diagnostic: lz4.Diagnostic = .{};
    var told = options;
    told.diagnostic = &want_diagnostic;
    const want = lz4.decompress(in, out, told);
    told.diagnostic = &got_diagnostic;
    const got = d.decompress(io, in, back[0..out.len], told);
    if (want) |w| {
        try testing.expectEqual(w, try got);
        try testing.expectEqualSlices(u8, out[0..w.out_len], back[0..w.out_len]);
    } else |err| {
        try testing.expectError(err, got);
        try testing.expectEqual(want_diagnostic, got_diagnostic);
    }
}

test "lz4's frames and mutated ones get the whole-buffer decoder's answer from the parallel one" {
    const gpa = testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const out = try gpa.alloc(u8, 9 << 20);
    defer gpa.free(out);
    const back = try gpa.alloc(u8, out.len);
    defer gpa.free(back);
    for ([_]u16{ 1, 4 }) |concurrency| {
        var d: Decompressor = try .init(gpa, .{ .concurrency = concurrency });
        defer d.deinit();
        const good = try corpus.Corpus.parse(@embedFile("lz4-frames.corpus"));
        var it = good.records();
        while (it.next()) |r| {
            errdefer std.debug.print("{s} {s}: {s}\n", .{ r.fields[0], r.fields[1], r.fields[2] });
            const dictionary = if (r.fields[3].len > 0) try corpus.input(gpa, r.fields[3]) else try gpa.alloc(u8, 0);
            defer gpa.free(dictionary);
            const frame = r.fields[4];
            try agrees(&d, threaded.io(), frame, out, back, .{ .dictionary = dictionary });
            try agrees(&d, threaded.io(), frame, out[0..700], back, .{ .dictionary = dictionary });
            try agrees(&d, threaded.io(), frame, out[0..700], back, .{ .dictionary = dictionary, .partial = true });
            try agrees(&d, threaded.io(), frame[0 .. frame.len - 1], out, back, .{ .dictionary = dictionary });
            try agrees(&d, threaded.io(), frame, out, back, .{ .max_block_size = .literal("64KiB") });
        }
        const bad = try corpus.Corpus.parse(@embedFile("lz4-invalid.corpus"));
        var bad_it = bad.records();
        while (bad_it.next()) |r| {
            if (std.mem.eql(u8, r.fields[1], "block")) continue;
            errdefer std.debug.print("{s}: {s}\n", .{ r.fields[0], r.fields[4] });
            const dictionary = if (r.fields[2].len > 0) try corpus.input(gpa, r.fields[2]) else try gpa.alloc(u8, 0);
            defer gpa.free(dictionary);
            try agrees(&d, threaded.io(), r.fields[3], out[0 .. 1 << 20], back, .{ .dictionary = dictionary });
        }
    }
}

test "whole blocks are the workers', and a block cut short by a flush or linked is the whole-buffer decoder's" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 43, 5 * 65536 + 9);
    defer gpa.free(in);
    const twice = try std.mem.concat(gpa, u8, &.{ in, in });
    defer gpa.free(twice);
    const back = try gpa.alloc(u8, twice.len);
    defer gpa.free(back);
    var statistics: Decompressor.Statistics = .{};
    var d: Decompressor = try .init(gpa, .{ .concurrency = 3, .statistics = &statistics });
    defer d.deinit();

    // Two frames, six blocks in each.
    const f: lz4.Compressor.Frame = .{ .block_size = .@"64KiB", .block_checksum = true };
    const frame = try whole(gpa, in, .{}, f);
    defer gpa.free(frame);
    const frames = try std.mem.concat(gpa, u8, &.{ frame, frame });
    defer gpa.free(frames);
    const r = try d.decompress(testing.io, frames, back, .{});
    try testing.expectEqual(lz4.Result{ .in_len = frames.len, .out_len = twice.len, .finished = true }, r);
    try testing.expectEqualSlices(u8, twice, back);
    try testing.expectEqual(Decompressor.Statistics{ .parallel = 12 }, statistics);
    // The first alone, what follows it unread.
    const one = try d.decompress(testing.io, frames, back, .{ .frames = .one });
    try testing.expectEqual(lz4.Result{ .in_len = frame.len, .out_len = in.len, .finished = true }, one);
    try testing.expectEqual(Decompressor.Statistics{ .parallel = 6 }, statistics);

    // A flush ends a block inside the frame.
    var c: lz4.Compress = try .init(gpa, .{ .frame = f });
    defer c.deinit();
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    var w: lz4.Compress.Writer = .init(&c, &sink.writer, &.{});
    try w.interface.writeAll(in[0..100]);
    try w.interface.flush();
    try w.interface.writeAll(in[100..]);
    try w.finish();
    const flushed = try d.decompress(testing.io, sink.written(), back, .{});
    try testing.expectEqualSlices(u8, in, back[0..flushed.out_len]);
    try testing.expectEqual(Decompressor.Statistics{ .serial = true }, statistics);

    const chained = try whole(gpa, in, .{}, .{ .block_size = .@"64KiB", .independent = false });
    defer gpa.free(chained);
    const after = try d.decompress(testing.io, chained, back, .{});
    try testing.expectEqualSlices(u8, in, back[0..after.out_len]);
    try testing.expectEqual(Decompressor.Statistics{ .serial = true }, statistics);
}

test "no workers and linked blocks are refused, and memory refused leaves nothing taken" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidOptions, Compressor.init(gpa, .{ .concurrency = 0 }));
    try testing.expectError(error.InvalidOptions, Compressor.init(gpa, .{ .frame = .{ .independent = false } }));
    try testing.expectError(error.InvalidOptions, Decompressor.init(gpa, .{ .concurrency = 0 }));
    try testing.checkAllAllocationFailures(gpa, struct {
        fn once(failing: std.mem.Allocator) !void {
            var c: Compressor = try .init(failing, .{ .concurrency = 3, .compressor = .{ .dictionary = "words" }, .frame = .{ .block_size = .@"64KiB" } });
            defer c.deinit();
            var d: Decompressor = try .init(failing, .{ .concurrency = 3 });
            defer d.deinit();
        }
    }.once, .{});
}

const Job = enum { compress, decompress };

fn canceled(io: std.Io, job: Job, c: *Compressor, d: *Decompressor, in: []const u8, frame: []const u8, out: []u8) !void {
    switch (job) {
        .compress => try testing.expectError(error.Canceled, c.compress(io, in, out)),
        .decompress => try testing.expectError(error.Canceled, d.decompress(io, frame, out, .{})),
    }
}

test "a canceled call joins its workers, and both coders serve the next" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 47, 4 * 65536);
    defer gpa.free(in);
    const f: lz4.Compressor.Frame = .{ .block_size = .@"64KiB" };
    const frame = try whole(gpa, in, .{}, f);
    defer gpa.free(frame);
    const out = try gpa.alloc(u8, lz4.Compressor.bound(in.len, f));
    defer gpa.free(out);
    var c: Compressor = try .init(gpa, .{ .concurrency = 2, .frame = f });
    defer c.deinit();
    var d: Decompressor = try .init(gpa, .{ .concurrency = 2 });
    defer d.deinit();
    for ([_]Job{ .compress, .decompress }) |job| {
        // Deferred starts leave the blocks outstanding at the cancel.
        const sim = try shakedown.Sim.init(gpa, .{
            .async_start = .deferred,
            .faults = &.{.{ .at = .{ .nth = .{ .call = .groupAwait, .n = 1 } }, .fault = .cancel }},
        });
        defer sim.deinit();
        switch (sim.run(canceled, .{ sim.io(), job, &c, &d, in, frame, out })) {
            .finished => {},
            .failed => |err| return err,
            else => return error.UnfinishedCancellation,
        }
        try testing.expectEqual(@as(u64, 1), sim.faults().?.count(.groupAwait));
        try testing.expectEqualSlices(u8, frame, out[0..try c.compress(testing.io, in, out)]);
        const r = try d.decompress(testing.io, frame, out, .{});
        try testing.expectEqualSlices(u8, in, out[0..r.out_len]);
    }
}

/// Real frames, one or two, mutated and cut: one answer from both decoders.
fn framesAgree(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var frames: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 1, 2)) |_| {
        const plain = try gen.alloc(case.gpa, shakedown.gen.enumValue(s, gen.Kind), shakedown.gen.int(s, u16), shakedown.gen.intRange(s, usize, 0, 200_000));
        try frames.appendSlice(case.gpa, try whole(case.gpa, plain, .{ .level = shakedown.gen.intRange(s, i32, -3, 12) }, .{
            .format = if (shakedown.gen.intRange(s, u8, 0, 5) == 0) .legacy else .standard,
            .block_size = .@"64KiB",
            .independent = shakedown.gen.intRange(s, u8, 0, 5) != 0,
            .block_checksum = shakedown.gen.boolean(s),
            .content_checksum = shakedown.gen.boolean(s),
            .content_size = shakedown.gen.boolean(s),
        }));
    }
    var in = frames.items;
    for (0..shakedown.gen.intRange(s, usize, 0, 2)) |_| in[shakedown.gen.intRange(s, usize, 0, in.len - 1)] ^= @as(u8, 1) << shakedown.gen.intRange(s, u3, 0, 7);
    if (shakedown.gen.boolean(s)) in = in[0..shakedown.gen.intRange(s, usize, 0, in.len)];
    const out = try case.gpa.alloc(u8, shakedown.gen.intRange(s, usize, 0, 450_000));
    case.note("{d} bytes into {d}", .{ in.len, out.len });
    var d: Decompressor = try .init(case.gpa, .{ .concurrency = shakedown.gen.intRange(s, u16, 1, 5) });
    defer d.deinit();
    try agrees(&d, testing.io, in, out, try case.gpa.alloc(u8, out.len), .{
        .frames = if (shakedown.gen.boolean(s)) .one else .all,
        .partial = shakedown.gen.boolean(s),
        .verify_checksum = shakedown.gen.boolean(s),
    });
}

test "fuzz: frames mutated and cut get one answer from the whole-buffer and the parallel decoder" {
    try shakedown.check(testing.allocator, {}, framesAgree, .{ .cases = 400, .seed = 0x14aa31 });
}
