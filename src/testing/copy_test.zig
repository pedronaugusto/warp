//! A long match that ends where the output does, in every decoder that
//! copies it exactly: a run of one byte costs a few copies, not one a byte.

const std = @import("std");
const testing = std.testing;
const brotli = @import("../brotli.zig");
const copy = @import("../match/copy.zig");
const gdeflate = @import("../gdeflate.zig");
const lz4 = @import("../lz4.zig");
const snappy = @import("../snappy.zig");
const zstd = @import("../zstd.zig");

const run_len = 65536;
/// More than a doubling run and the bytes copied alone around it, and far
/// less than a copy a byte.
const most_steps = 100;

/// The run, its room compressed, and an output of its length exactly.
const Run = struct {
    in: []u8,
    stream: []u8,
    out: []u8,

    fn init() !Run {
        const gpa = testing.allocator;
        const in = try gpa.alloc(u8, run_len);
        errdefer gpa.free(in);
        @memset(in, 'z');
        const stream = try gpa.alloc(u8, 2 * run_len);
        errdefer gpa.free(stream);
        const out = try gpa.alloc(u8, run_len);
        copy.testing.steps = 0;
        return .{ .in = in, .stream = stream, .out = out };
    }

    fn deinit(r: *Run) void {
        testing.allocator.free(r.out);
        testing.allocator.free(r.stream);
        testing.allocator.free(r.in);
    }

    /// The run came back whole, some of it copied exactly, in few steps.
    fn expectBack(r: *const Run, len: usize) !void {
        const steps = copy.testing.steps;
        try testing.expectEqualSlices(u8, r.in, r.out[0..len]);
        testing.expect(steps > 0 and steps <= most_steps) catch |err| {
            std.debug.print("{d} copies, {d} at most\n", .{ steps, most_steps });
            return err;
        };
    }
};

test "lz4: a run to the end of the output takes a few copies" {
    var r: Run = try .init();
    defer r.deinit();
    var c: lz4.Compressor = try .init(testing.allocator, .{});
    defer c.deinit();
    const n = try c.compress(r.in, r.stream, .{});
    try r.expectBack((try lz4.decompress(r.stream[0..n], r.out, .{})).out_len);
}

test "s2: a run to the end of the output takes a few copies" {
    var r: Run = try .init();
    defer r.deinit();
    var c: snappy.Compressor = try .init(testing.allocator, .{ .format = .s2 });
    defer c.deinit();
    const n = try c.compressBlock(r.in, r.stream);
    try r.expectBack(try snappy.decompressBlock(r.stream[0..n], r.out, .{ .format = .s2 }));
}

test "zstd: a run to the end of the output takes a few copies" {
    var r: Run = try .init();
    defer r.deinit();
    var c: zstd.Compressor = try .init(testing.allocator, .{});
    defer c.deinit();
    const n = try c.compress(r.in, r.stream, .{});
    const d = try testing.allocator.create(zstd.Decompressor);
    defer testing.allocator.destroy(d);
    d.* = .init;
    try r.expectBack((try d.decompress(r.stream[0..n], r.out, .{})).out_len);
}

test "gdeflate: a page of one run takes a few copies" {
    var r: Run = try .init();
    defer r.deinit();
    var c: gdeflate.Compressor = try .init(testing.allocator, .{});
    defer c.deinit();
    const n = try c.compressPage(r.in, r.stream);
    var d: gdeflate.Decompressor = .init;
    try r.expectBack(try d.decompressPage(r.stream[0..n], r.out, .{}));
}

test "brotli: a run to the end of the output, or of the window, takes a few copies" {
    var r: Run = try .init();
    defer r.deinit();
    var c: brotli.Compressor = .init(testing.allocator, .{ .quality = 5, .window_bits = 16 });
    defer c.deinit();
    const n = try c.compress(r.in, r.stream);
    const d = try testing.allocator.create(brotli.Decompressor);
    defer testing.allocator.destroy(d);
    d.* = .init;
    try r.expectBack((try d.decompress(r.stream[0..n], r.out, .{})).out_len);

    // The window is the run's length: one lap, to its end.
    const window = try testing.allocator.alloc(u8, brotli.Decompress.windowLength(16));
    defer testing.allocator.free(window);
    const z = try testing.allocator.create(brotli.Decompress);
    defer testing.allocator.destroy(z);
    z.* = .init(window, .{ .streams = .one });
    @memset(r.out, 0);
    copy.testing.steps = 0;
    try r.expectBack((try z.decode(r.stream[0..n], r.out)).out_len);
}
