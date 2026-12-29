//! bzip2 encoding against libbz2 1.0.8: its streams written again byte for
//! byte, whole, by the stream at every cut and in parallel, inputs that
//! repeat, and round trips through the decoder fuzzed.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = @import("gen");
const corpus = @import("corpus.zig");
const bzip2 = @import("../bzip2.zig");

const Compress = bzip2.Compress;
const Compressor = bzip2.Compressor;

/// `in` given in pieces of `cut` bytes (0: whole) into pieces of output of
/// `out_cut` bytes; the stream's length.
fn streamed(s: *Compress, in: []const u8, out: []u8, cut: usize, out_cut: usize) !usize {
    var ip: usize = 0;
    var op: usize = 0;
    while (ip < in.len) {
        const piece = in[ip..@min(in.len, ip + if (cut == 0) in.len else cut)];
        const step = try s.write(piece, out[op..@min(out.len, op + out_cut)]);
        if (step.in_len == 0 and step.out_len == 0) return error.OutputTooSmall;
        ip += step.in_len;
        op += step.out_len;
    }
    while (true) {
        const end = try s.finish(out[op..@min(out.len, op + out_cut)]);
        op += end.out_len;
        if (end.done) return op;
        if (end.out_len == 0) return error.OutputTooSmall;
    }
}

test "libbz2's streams are written again byte for byte, whole, in pieces and by workers" {
    const gpa = testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    for ([_]u4{ 1, 5, 9 }) |level| {
        var c: Compressor = try .init(gpa, .{ .level = level });
        defer c.deinit();
        var s: Compress = try .init(gpa, .{ .level = level });
        defer s.deinit();
        var p: bzip2.parallel.Compressor = try .init(gpa, .{ .concurrency = 3, .compressor = .{ .level = level } });
        defer p.deinit();
        const streams = try corpus.Corpus.parse(@embedFile("bzip2-streams.corpus"));
        var it = streams.records();
        var count: usize = 0;
        while (it.next()) |r| {
            if (!std.mem.eql(u8, r.fields[0], "libbz2 1.0.8") or r.fields[1][0] != '0' + @as(u8, level)) continue;
            errdefer std.debug.print("level {d}: {s}\n", .{ level, r.fields[2] });
            count += 1;
            const in = if (r.fields[2].len == 0) try gpa.alloc(u8, 0) else try corpus.input(gpa, r.fields[2]);
            defer gpa.free(in);
            const want = r.fields[3];
            try testing.expect(want.len <= Compressor.bound(in.len));
            const out = try gpa.alloc(u8, want.len);
            defer gpa.free(out);
            try testing.expectEqual(want.len, try c.compress(in, out));
            try testing.expectEqualSlices(u8, want, out);
            @memset(out, 0);
            try testing.expectEqual(want.len, try p.compress(threaded.io(), in, out));
            try testing.expectEqualSlices(u8, want, out);
            for ([_][2]usize{ .{ 1, 1 }, .{ 7, 3 }, .{ 4096, 1000 }, .{ 0, 65536 } }) |cuts| {
                if (cuts[0] == 1 and in.len > 50_000) continue;
                @memset(out, 0);
                s.reset();
                try testing.expectEqual(want.len, try streamed(&s, in, out, cuts[0], cuts[1]));
                try testing.expectEqualSlices(u8, want, out);
            }
            // A byte less is refused.
            try testing.expectError(error.OutputTooSmall, c.compress(in, out[0 .. want.len - 1]));
            try testing.expectError(error.OutputTooSmall, p.compress(threaded.io(), in, out[0 .. want.len - 1]));
        }
        try testing.expectEqual(@as(usize, 14), count);
    }
}

test "a word's stream is libbz2's" {
    // Made by bzip2 1.0.8 (Python's bz2 over it) at level 9.
    const word = "\x42\x5a\x68\x39\x31\x41\x59\x26\x53\x59\x23\x6d\x4b\xd8\x00\x00\x01\x01\x80\x3c\x00\x10\x00\x20\x00\x30\xcd\x00\x94\x7a\x9e\xa5\x2c\x84\x78\xbb\x92\x29\xc2\x84\x81\x1b\x6a\x5e\xc0";
    var c: Compressor = try .init(testing.allocator, .{});
    defer c.deinit();
    var out: [word.len]u8 = undefined;
    try testing.expectEqualSlices(u8, word, out[0..try c.compress("abracadabra", &out)]);
}

test "inputs that repeat, whole blocks of them, come back" {
    // What a sorter that compares strings is slowest at: one string said
    // over and over, exactly and with a last byte off, and Fibonacci's.
    const gpa = testing.allocator;
    const in = try gpa.alloc(u8, 250_000);
    defer gpa.free(in);
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    const again = try gpa.alloc(u8, out.len);
    defer gpa.free(again);
    const back = try gpa.alloc(u8, in.len);
    defer gpa.free(back);
    var c: Compressor = try .init(gpa, .{ .level = 1 });
    defer c.deinit();
    var p: bzip2.parallel.Compressor = try .init(gpa, .{ .concurrency = 2, .compressor = .{ .level = 1 } });
    defer p.deinit();
    var d: bzip2.Decompressor = try .init(gpa);
    defer d.deinit();
    for ([_]usize{ 1, 2, 3, 255, 256, 5000, 49_990 }) |period| {
        for (in, 0..) |*b, i| b.* = if (i < period) @truncate((i *% 0x9e37_79b1) >> 13) else in[i - period];
        for ([_]usize{ in.len, 2 * period, 40 * period }) |want_len| {
            const len = @min(in.len, want_len);
            const n = try c.compress(in[0..len], out);
            try testing.expectEqualSlices(u8, out[0..n], again[0..try p.compress(testing.io, in[0..len], again)]);
            const r = try d.decompress(out[0..n], back, .{});
            try testing.expectEqualSlices(u8, in[0..len], back[0..r.out_len]);
        }
        in[in.len - 1] ^= 1;
        const r = try d.decompress(out[0..try c.compress(in, out)], back, .{});
        try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
    }
    in[0] = 'a';
    in[1] = 'b';
    var before: usize = 1;
    var len: usize = 2;
    while (len < in.len) {
        const n = @min(before, in.len - len);
        @memcpy(in[len..][0..n], in[0..n]);
        before = len;
        len += n;
    }
    const r = try d.decompress(out[0..try c.compress(in, out)], back, .{});
    try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
}

test "a flush ends the block, and the writer's stream reads back" {
    const gpa = testing.allocator;
    var s: Compress = try .init(gpa, .{ .level = 1 });
    defer s.deinit();
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    var w: Compress.Writer = .init(&s, &sink.writer, &.{});
    // Nothing given: the header alone, once.
    try w.interface.flush();
    try w.interface.flush();
    try testing.expectEqualStrings("BZh1", sink.written());
    try w.interface.writeAll("first ");
    try w.interface.flush();
    const first = sink.written().len;
    // Only the block's last bits wait: its magic and CRC are out.
    try testing.expect(first > 14);
    try w.interface.writeAll("second");
    try testing.expectEqual(first, sink.written().len);
    try w.finish();
    try testing.expectError(error.WriteFailed, w.interface.writeAll("late"));
    try testing.expectEqual(@as(?Compress.Error, error.Finished), w.err());

    var d: bzip2.Decompressor = try .init(gpa);
    defer d.deinit();
    var back: [20]u8 = undefined;
    const r = try d.decompress(sink.written(), &back, .{});
    try testing.expectEqualStrings("first second", back[0..r.out_len]);
    // Two blocks: two block magics' worth more than one stream of both.
    var c: Compressor = try .init(gpa, .{ .level = 1 });
    defer c.deinit();
    var out: [700]u8 = undefined;
    try testing.expect(try c.compress("first second", &out) < sink.written().len);

    // A byte at a time, straight through, is the whole input's stream.
    s.reset();
    sink.clearRetainingCapacity();
    w = .init(&s, &sink.writer, &.{});
    for ("a byte at a time, aaaaaaaa") |byte| try w.interface.writeByte(byte);
    try w.finish();
    try testing.expectEqualSlices(u8, out[0..try c.compress("a byte at a time, aaaaaaaa", &out)], sink.written());
}

test "a stream whose end is under way takes neither input nor a flush" {
    const gpa = testing.allocator;
    var s: Compress = try .init(gpa, .{ .level = 1 });
    defer s.deinit();
    var out: [100]u8 = undefined;
    _ = try s.write("abc", &.{});
    var end = try s.finish(out[0..1]);
    try testing.expect(!end.done);
    try testing.expectError(error.Finished, s.write("d", &out));
    try testing.expectError(error.Finished, s.flush(&out));
    end = try s.finish(out[1..]);
    try testing.expect(end.done);
    var d: bzip2.Decompressor = try .init(gpa);
    defer d.deinit();
    var back: [3]u8 = undefined;
    const r = try d.decompress(out[0 .. 1 + end.out_len], &back, .{});
    try testing.expectEqualStrings("abc", back[0..r.out_len]);
}

test "levels but 1 to 9, no workers and short memory are refused, and memory refused leaves nothing taken" {
    const gpa = testing.allocator;
    for ([_]u4{ 0, 10, 15 }) |level| {
        try testing.expectError(error.InvalidOptions, Compress.init(gpa, .{ .level = level }));
        try testing.expectError(error.InvalidOptions, Compressor.init(gpa, .{ .level = level }));
        try testing.expectError(error.InvalidOptions, bzip2.parallel.Compressor.init(gpa, .{ .compressor = .{ .level = level } }));
        try testing.expectEqual(std.math.maxInt(usize), Compressor.memory(.{ .level = level }));
    }
    try testing.expectError(error.InvalidOptions, bzip2.parallel.Compressor.init(gpa, .{ .concurrency = 0 }));
    const memory = try gpa.alignedAlloc(u8, .@"64", Compressor.memory(.{ .level = 1 }));
    defer gpa.free(memory);
    try testing.expectError(error.BufferTooSmall, Compressor.initBuffer(memory[0 .. memory.len - 1], .{ .level = 1 }));
    var c: Compressor = try .initBuffer(memory, .{ .level = 1 });
    defer c.deinit();
    var out: [14]u8 = undefined;
    try testing.expectEqualSlices(u8, "BZh1\x17\x72\x45\x38\x50\x90\x00\x00\x00\x00", out[0..try c.compress("", &out)]);
    try testing.checkAllAllocationFailures(gpa, struct {
        fn once(failing: std.mem.Allocator) !void {
            var whole: Compressor = try .init(failing, .{ .level = 1 });
            defer whole.deinit();
            var p: bzip2.parallel.Compressor = try .init(failing, .{ .concurrency = 2, .compressor = .{ .level = 1 } });
            defer p.deinit();
        }
    }.once, .{});
}

fn canceled(io: std.Io, p: *bzip2.parallel.Compressor, in: []const u8, out: []u8) !void {
    try testing.expectError(error.Canceled, p.compress(io, in, out));
}

test "a canceled call joins its workers, and the compressor serves the next" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 61, 420_000);
    defer gpa.free(in);
    const out = try gpa.alloc(u8, Compressor.bound(in.len));
    defer gpa.free(out);
    const want = try gpa.alloc(u8, out.len);
    defer gpa.free(want);
    var c: Compressor = try .init(gpa, .{ .level = 1 });
    defer c.deinit();
    const n = try c.compress(in, want);
    var p: bzip2.parallel.Compressor = try .init(gpa, .{ .concurrency = 2, .compressor = .{ .level = 1 } });
    defer p.deinit();
    // Deferred starts leave the blocks outstanding at the cancel.
    const sim = try shakedown.Sim.init(gpa, .{
        .async_start = .deferred,
        .faults = &.{.{ .at = .{ .nth = .{ .call = .groupAwait, .n = 1 } }, .fault = .cancel }},
    });
    defer sim.deinit();
    switch (sim.run(canceled, .{ sim.io(), &p, in, out })) {
        .finished => {},
        .failed => |err| return err,
        else => return error.UnfinishedCancellation,
    }
    try testing.expectEqual(@as(u64, 1), sim.faults().?.count(.groupAwait));
    try testing.expectEqualSlices(u8, want[0..n], out[0..try p.compress(testing.io, in, out)]);
}

const Coders = struct { c: *Compressor, s: *Compress, p: *bzip2.parallel.Compressor, d: *bzip2.Decompressor };

/// Any input, its parts repeated: one stream from the three encoders, which
/// reads back; with flushes, a stream that reads back.
fn roundTrips(coders: Coders, case: *shakedown.Case) !void {
    const s = case.source;
    var in: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(s, usize, 1, 4)) |_| {
        const part = try gen.alloc(case.gpa, shakedown.gen.enumValue(s, gen.Kind), shakedown.gen.int(s, u16), shakedown.gen.intRange(s, usize, 0, 25_000));
        for (0..shakedown.gen.intRange(s, usize, 1, 3)) |_| try in.appendSlice(case.gpa, part);
    }
    case.note("{d} bytes", .{in.items.len});
    const out = try case.gpa.alloc(u8, Compressor.bound(in.items.len));
    const n = try coders.c.compress(in.items, out);
    const again = try case.gpa.alloc(u8, 2 * out.len);
    try testing.expectEqualSlices(u8, out[0..n], again[0..try coders.p.compress(testing.io, in.items, again)]);
    coders.s.reset();
    const cut = shakedown.gen.intRange(s, usize, 1, 100_000);
    try testing.expectEqualSlices(u8, out[0..n], again[0..try streamed(coders.s, in.items, again, cut, shakedown.gen.intRange(s, usize, 1, 5000))]);
    const back = try case.gpa.alloc(u8, in.items.len);
    const whole = try coders.d.decompress(out[0..n], back, .{});
    try testing.expectEqual(n, whole.in_len);
    try testing.expectEqualSlices(u8, in.items, back[0..whole.out_len]);

    coders.s.reset();
    const at = shakedown.gen.intRange(s, usize, 0, in.items.len);
    var sink: std.Io.Writer.Allocating = .init(case.gpa);
    var w: Compress.Writer = .init(coders.s, &sink.writer, &.{});
    try w.interface.writeAll(in.items[0..at]);
    try w.interface.flush();
    try w.interface.writeAll(in.items[at..]);
    try w.finish();
    const flushed = try coders.d.decompress(sink.written(), back, .{});
    try testing.expectEqualSlices(u8, in.items, back[0..flushed.out_len]);
}

test "fuzz: any input through the three encoders is one stream that reads back" {
    const gpa = testing.allocator;
    var c: Compressor = try .init(gpa, .{ .level = 1 });
    defer c.deinit();
    var s: Compress = try .init(gpa, .{ .level = 1 });
    defer s.deinit();
    var p: bzip2.parallel.Compressor = try .init(gpa, .{ .concurrency = 3, .compressor = .{ .level = 1 } });
    defer p.deinit();
    var d: bzip2.Decompressor = try .init(gpa);
    defer d.deinit();
    try shakedown.check(gpa, Coders{ .c = &c, .s = &s, .p = &p, .d = &d }, roundTrips, .{ .cases = 60, .seed = 0xb21b2 });
}
