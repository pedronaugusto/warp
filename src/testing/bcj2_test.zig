//! BCJ2 read through `warp.Bcj2`: every set of four streams 7-Zip 26.05
//! writes (testdata/bcj2.corpus) decodes to its input, its streams given
//! in pieces of any size and read out in pieces of any size, with its
//! length known or not; and any four streams read the same in pieces as
//! whole, a length cutting them short giving their start.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const Bcj2 = @import("../Bcj2.zig");
const corpus = @import("corpus.zig");
const FailsAt = @import("FailsAt.zig");
const FailsOnce = @import("FailsOnce.zig");

const captured = @embedFile("bcj2.corpus");

const Pieces = struct {
    source: std.Io.Reader,
    small: [97]u8 = undefined,
    limited: std.Io.Reader.Limited = undefined,

    fn init(p: *Pieces, bytes: []const u8, step: usize) *std.Io.Reader {
        p.source = .fixed(bytes);
        p.limited = p.source.limited(.unlimited, p.small[0..step]);
        return &p.limited.interface;
    }
};

/// The four streams decoded, each given `step` bytes at a time and read
/// `piece` at a time; null where the streams are refused.
fn decode(gpa: std.mem.Allocator, streams: [4][]const u8, size: ?u64, step: usize, piece: usize) !?[]u8 {
    var pieces: [4]Pieces = undefined;
    var buffer: [131]u8 = undefined;
    var r: Bcj2 = .init(.{
        .main = pieces[0].init(streams[0], step),
        .call = pieces[1].init(streams[1], step),
        .jump = pieces[2].init(streams[2], step),
        .range = pieces[3].init(streams[3], step),
    }, &buffer, size);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [300]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(chunk[0..piece]) catch {
            try testing.expectEqual(@as(?Bcj2.Error, error.Truncated), r.err());
            out.deinit(gpa);
            return null;
        };
        try out.appendSlice(gpa, chunk[0..n]);
        if (n < piece) break;
    }
    return try out.toOwnedSlice(gpa);
}

test "7-Zip's BCJ2 streams decode to their inputs, whole and in pieces" {
    const gpa = testing.allocator;
    const c = try corpus.Corpus.parse(captured);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| : (count += 1) {
        const plain = try corpus.input(gpa, r.fields[2]);
        defer gpa.free(plain);
        const streams: [4][]const u8 = .{ r.fields[3], r.fields[4], r.fields[5], r.fields[6] };
        for ([_]?u64{ null, plain.len }) |size| {
            for ([_][2]usize{ .{ 97, 300 }, .{ 1, 1 }, .{ 3, 7 }, .{ 64, 5 } }) |sizes| {
                const got = (try decode(gpa, streams, size, sizes[0], sizes[1])) orelse return error.Refused;
                defer gpa.free(got);
                testing.expectEqualSlices(u8, plain, got) catch |e| {
                    std.debug.print("record {d} ({s}), size {?d}, in {d} out {d}\n", .{ r.index, r.fields[2], size, sizes[0], sizes[1] });
                    return e;
                };
            }
        }
    }
    try testing.expect(count >= 10);
}

fn anyBytes(case: *shakedown.Case, max: usize, code: bool) ![]u8 {
    const s = case.source;
    const out = try case.gpa.alloc(u8, shakedown.gen.intRange(s, usize, 0, max));
    for (out) |*b| b.* = if (code and shakedown.gen.intRange(s, u8, 0, 2) == 0)
        ([_]u8{ 0xe8, 0xe9, 0x0f, 0x80, 0x85, 0x8f })[shakedown.gen.intRange(s, usize, 0, 5)]
    else
        shakedown.gen.int(s, u8);
    return out;
}

fn readsAsWhole(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const streams: [4][]const u8 = .{
        try anyBytes(case, 3000, shakedown.gen.boolean(s)),
        try anyBytes(case, 400, false),
        try anyBytes(case, 400, false),
        try anyBytes(case, 300, false),
    };
    const step = shakedown.gen.intRange(s, usize, 1, 97);
    const piece = shakedown.gen.intRange(s, usize, 1, 300);
    case.note("streams of {d}, {d}, {d}, {d} bytes; in {d} out {d}", .{ streams[0].len, streams[1].len, streams[2].len, streams[3].len, step, piece });
    const whole = try decode(case.gpa, streams, null, 97, 300);
    const got = try decode(case.gpa, streams, null, step, piece);
    if (whole) |w| {
        try testing.expectEqualSlices(u8, w, got orelse return error.RefusedInPieces);
        // A length cuts the output short: its start, never more.
        const size = shakedown.gen.intRange(s, usize, 0, w.len);
        const cut = (try decode(case.gpa, streams, size, step, piece)) orelse return error.RefusedWhenCut;
        try testing.expectEqualSlices(u8, w[0..size], cut);
    } else try testing.expect(got == null);
}

test "fuzz: any four streams read through warp.Bcj2 in any pieces as they read whole" {
    try shakedown.check(testing.allocator, {}, readsAsWhole, .{ .cases = 3000, .seed = 0xbc72 });
}

/// Four streams whose main one asks every other many times over and ends
/// before any of them does.
const Asking = struct {
    main: [300]u8,
    call: [240]u8,
    jump: [320]u8,
    range: [200]u8,

    fn init() Asking {
        var a: Asking = undefined;
        var prng: std.Random.DefaultPrng = .init(0xbc2);
        const random = prng.random();
        const opcodes = [_]u8{ 0xe8, 0xe9, 0x0f, 0x80, 0x8f };
        for (&a.main, 0..) |*b, i| b.* = if (i % 3 == 0) opcodes[random.uintLessThan(usize, opcodes.len)] else random.int(u8);
        // One conditional jump at least: 0F, then 85.
        a.main[10..12].* = .{ 0x0f, 0x85 };
        random.bytes(&a.call);
        random.bytes(&a.jump);
        random.bytes(&a.range);
        return a;
    }

    fn streams(a: *const Asking) [4][]const u8 {
        return .{ &a.main, &a.call, &a.jump, &a.range };
    }
};

/// How the bytes are read: into a slice, straight to a writer, or to a
/// writer through the reader's own buffer.
const Way = enum { slice, writer, buffered };

/// One read of at most `piece` bytes, which `out` is given.
fn readOnce(r: *Bcj2, way: Way, piece: usize, out: *std.Io.Writer) std.Io.Reader.StreamError!void {
    if (way != .slice) {
        _ = try r.interface.stream(out, .limited(piece));
        return;
    }
    var chunk: [4096]u8 = undefined;
    var data = [_][]u8{chunk[0..piece]};
    const n = try r.interface.readVec(&data);
    try out.writeAll(chunk[0..n]);
}

/// Everything `r` gives to the end, or to its refusal; how many reads failed
/// for another reason on the way.
fn readThrough(r: *Bcj2, way: Way, piece: usize, out: *std.Io.Writer) !usize {
    var failures: usize = 0;
    while (true) readOnce(r, way, piece, out) catch |err| switch (err) {
        error.EndOfStream => return failures,
        error.ReadFailed, error.WriteFailed => {
            if (r.err() != null) return failures;
            failures += 1;
            // Each input and output here fails once.
            try testing.expect(failures <= 4);
        },
    };
}

/// The four streams, whole, and what they decode to.
fn decodeWhole(streams: [4][]const u8, size: ?u64, out: *std.Io.Writer) !?Bcj2.Error {
    var in: [4]std.Io.Reader = undefined;
    for (&in, streams) |*reader, bytes| reader.* = .fixed(bytes);
    var r: Bcj2 = .init(.{ .main = &in[0], .call = &in[1], .jump = &in[2], .range = &in[3] }, &.{}, size);
    try testing.expectEqual(0, try readThrough(&r, .slice, 4096, out));
    return r.err();
}

test "an input that fails once, any of the four at any offset, loses no byte and gives none twice" {
    const gpa = testing.allocator;
    const asking: Asking = .init();
    const streams = asking.streams();
    var whole: std.Io.Writer.Allocating = .init(gpa);
    defer whole.deinit();
    try testing.expectEqual(null, try decodeWhole(streams, null, &whole.writer));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var met: [4]usize = @splat(0);
    for ([_]?u64{ null, whole.written().len }) |size| for (0..4) |which| for (0..streams[which].len + 1) |at| {
        for ([_]usize{ 1, 7, 4096 }, [_]usize{ 1, 5, 64 }) |piece, input_len| for (std.enums.values(Way)) |way| {
            errdefer std.debug.print("stream {d} failing at {d}, {t}, in {d} out {d}, size {?d}\n", .{ which, at, way, input_len, piece, size });
            var buffers: [4][64]u8 = undefined;
            var in: [4]FailsAt = undefined;
            for (&in, streams, &buffers, 0..) |*reader, bytes, *buffer, i| {
                reader.* = .init(bytes, at, buffer[0..input_len]);
                // The other three never fail: it is behind them.
                reader.failed = i != which;
            }
            var own: [13]u8 = undefined;
            var r: Bcj2 = .init(.{ .main = &in[0].interface, .call = &in[1].interface, .jump = &in[2].interface, .range = &in[3].interface }, if (way == .buffered) &own else &.{}, size);
            out.clearRetainingCapacity();
            const failures = try readThrough(&r, way, piece, &out.writer);
            try testing.expectEqual(null, r.err());
            // It is said once, where the failure is met.
            try testing.expectEqual(@intFromBool(in[which].failed), failures);
            met[which] += failures;
            try testing.expectEqualSlices(u8, whole.written(), out.written());
        };
    };
    for (met) |n| try testing.expect(n != 0);
}

test "a writer that fails once is given every byte by a reader without a buffer" {
    const gpa = testing.allocator;
    const asking: Asking = .init();
    const streams = asking.streams();
    var whole: std.Io.Writer.Allocating = .init(gpa);
    defer whole.deinit();
    try testing.expectEqual(null, try decodeWhole(streams, null, &whole.writer));
    for (0..3) |left| {
        var in: [4]std.Io.Reader = undefined;
        for (&in, streams) |*reader, bytes| reader.* = .fixed(bytes);
        var r: Bcj2 = .init(.{ .main = &in[0], .call = &in[1], .jump = &in[2], .range = &in[3] }, &.{}, null);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var output: FailsOnce = .init(&.{}, left);
        output.into = &out.writer;
        const failures = try readThrough(&r, .writer, if (left == 0) 4096 else 100, &output.writer);
        try testing.expect(output.met);
        try testing.expectEqual(1, failures);
        try testing.expectEqualSlices(u8, whole.written(), out.written());
    }
}

test "a call or jump stream cut inside its last target gives every byte before that target, then Truncated" {
    const gpa = testing.allocator;
    const asking: Asking = .init();
    const streams = asking.streams();
    var whole: std.Io.Writer.Allocating = .init(gpa);
    defer whole.deinit();
    try testing.expectEqual(null, try decodeWhole(streams, null, &whole.writer));
    for ([_]usize{ 1, 2 }) |which| {
        // What the stream has given once each byte is out: its last target
        // is taken as the first byte of it is asked for.
        var in: [4]std.Io.Reader = undefined;
        for (&in, streams) |*reader, bytes| reader.* = .fixed(bytes);
        var r: Bcj2 = .init(.{ .main = &in[0], .call = &in[1], .jump = &in[2], .range = &in[3] }, &.{}, null);
        var before: usize = 0;
        var taken: usize = 0;
        for (0..whole.written().len) |n| {
            var byte: [1]u8 = undefined;
            try testing.expectEqual(1, try r.interface.readSliceShort(&byte));
            if (in[which].seek != taken) {
                taken = in[which].seek;
                before = n;
            }
        }
        try testing.expect(before != 0);
        for (1..5) |missing| {
            var cut = streams;
            cut[which] = streams[which][0 .. taken - missing];
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            try testing.expectEqual(error.Truncated, (try decodeWhole(cut, null, &out.writer)).?);
            try testing.expectEqualSlices(u8, whole.written()[0..before], out.written());
        }
    }
}
