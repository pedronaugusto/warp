//! Stream ABI tests with caller allocation, short output and dictionary negotiation.
const std = @import("std");
const testing = std.testing;
const abi = @import("../c.zig");
const Decompressor = @import("../Decompressor.zig");
const shakedown = @import("shakedown");
const gen = @import("gen");

const Callbacks = struct {
    gpa: std.mem.Allocator,
    bytes: usize = 0,
    /// The last allocation, a stream's state with its window.
    memory: []const u8 = &.{},
    allocations: usize = 0,
    frees: usize = 0,
    fn allocate(context: ?*anyopaque, items: c_uint, size: c_uint) callconv(.c) ?*anyopaque {
        const c: *Callbacks = @ptrCast(@alignCast(context.?));
        const n = @as(usize, items) * size;
        const memory = c.gpa.rawAlloc(n, .@"64", @returnAddress()) orelse return null;
        c.bytes = n;
        c.memory = memory[0..n];
        c.allocations += 1;
        return memory;
    }
    fn release(context: ?*anyopaque, pointer: ?*anyopaque) callconv(.c) void {
        const c: *Callbacks = @ptrCast(@alignCast(context.?));
        const memory: [*]u8 = @ptrCast(pointer.?);
        c.gpa.rawFree(memory[0..c.bytes], .@"64", @returnAddress());
        c.frees += 1;
    }
    fn stream(c: *Callbacks) abi.Stream {
        return .{ .zalloc = allocate, .zfree = release, .@"opaque" = c };
    }
};

test "C ABI streaming with one-byte output and one allocation per stream" {
    const in = "the repeated words the repeated words the repeated words";
    for ([_]c_int{ -15, 15, 31 }) |window_bits| {
        var callbacks: Callbacks = .{ .gpa = testing.allocator };
        var z = callbacks.stream();
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, window_bits, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
        var output: [256]u8 = undefined;
        z.next_in = in;
        z.avail_in = in.len;
        var at: usize = 0;
        while (true) {
            z.next_out = output[at..].ptr;
            z.avail_out = 1;
            const status = abi.deflate(&z, 4);
            at += 1 - z.avail_out;
            if (status == 1) break;
            try testing.expectEqual(@as(c_int, 0), status);
        }
        try testing.expectEqual(@as(usize, 1), callbacks.allocations);
        try testing.expectEqual(@as(c_int, 0), abi.deflateEnd(&z));
        try testing.expectEqual(@as(usize, 1), callbacks.frees);
        var back: [in.len]u8 = undefined;
        var d: Decompressor = .init;
        _ = try d.inflate(output[0..at], &back, .{ .accept = if (window_bits < 0) .raw else if (window_bits == 31) .gzip else .zlib });
        try testing.expectEqualStrings(in, &back);
        var decoded_callbacks: Callbacks = .{ .gpa = testing.allocator };
        var dz = decoded_callbacks.stream();
        try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&dz, window_bits, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.inflateEnd(&dz);
        dz.next_in = &output;
        dz.avail_in = @intCast(at);
        var op: usize = 0;
        while (true) {
            dz.next_out = back[op..].ptr;
            dz.avail_out = @intFromBool(op < back.len);
            const status = abi.inflate(&dz, 0);
            op = @intCast(dz.total_out);
            if (status == 1) break;
            try testing.expectEqual(@as(c_int, 0), status);
        }
        try testing.expectEqualStrings(in, &back);
        try testing.expectEqual(@as(usize, 1), decoded_callbacks.allocations);
    }
}

test "C ABI dictionary negotiation, resets and convenience calls" {
    const dictionary = "dictionary words before the stream repeated";
    const in = "dictionary words before the stream repeated repeated";
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit(&z, 6, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    try testing.expectEqual(@as(c_int, 0), abi.deflateSetDictionary(&z, dictionary, dictionary.len));
    var output: [256]u8 = undefined;
    z.next_in = in;
    z.avail_in = in.len;
    z.next_out = &output;
    z.avail_out = output.len;
    try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
    var dz: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&dz, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&dz);
    var back: [256]u8 = undefined;
    dz.next_in = &output;
    dz.avail_in = @intCast(z.total_out);
    dz.next_out = &back;
    dz.avail_out = back.len;
    try testing.expectEqual(@as(c_int, 2), abi.inflate(&dz, 0));
    try testing.expectEqual(abi.adler32(1, dictionary, dictionary.len), dz.adler);
    try testing.expectEqual(@as(c_int, -3), abi.inflateSetDictionary(&dz, "wrong", 5));
    try testing.expectEqual(@as(c_int, 0), abi.inflateSetDictionary(&dz, dictionary, dictionary.len));
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&dz, 0));
    try testing.expectEqualStrings(in, back[0..dz.total_out]);
    try testing.expectEqual(@as(c_int, 0), abi.inflateReset(&dz));
    try testing.expectEqual(@as(c_int, 0), abi.deflateReset(&z));
    var n: c_ulong = output.len;
    try testing.expectEqual(@as(c_int, 0), abi.compress2(&output, &n, in, in.len, 9));
    var bn: c_ulong = back.len;
    try testing.expectEqual(@as(c_int, 0), abi.uncompress(&back, &bn, &output, n));
    try testing.expectEqualStrings(in, back[0..bn]);
    try testing.expectEqual(@as(c_int, -6), abi.inflateInit(&dz, "0", @sizeOf(abi.Stream)));
}

// zlib 1.3.1, deflate.c, `deflate`: with no input and a flush of no higher rank than the last,
// `ERR_RETURN(strm, Z_BUF_ERROR)`, but for `Z_FINISH`.
test "C ABI flush with nothing new since the last one makes no progress, unless it does more" {
    const in = "one block, then the next";
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit(&z, 6, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    var encoded: [256]u8 = undefined;
    z.next_in = in;
    z.avail_in = 9;
    z.next_out = &encoded;
    z.avail_out = encoded.len;
    try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 2));
    // No flush does more than the sync flush before it, but a full one.
    var total = z.total_out;
    for ([_]c_int{ 2, 1, 5, 2 }) |flush| {
        try testing.expectEqual(@as(c_int, -5), abi.deflate(&z, flush));
        try testing.expectEqual(total, z.total_out);
    }
    try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 3));
    try testing.expectEqual(total + 5, z.total_out);
    total = z.total_out;
    try testing.expectEqual(@as(c_int, -5), abi.deflate(&z, 3));
    try testing.expectEqual(total, z.total_out);
    // Input makes a flush new again.
    z.avail_in = in.len - 9;
    try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 2));
    try testing.expect(z.total_out > total);
    try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
    var back: [in.len]u8 = undefined;
    var d: Decompressor = .init;
    const r = try d.inflate(encoded[0..@intCast(z.total_out)], &back, .{ .accept = .zlib });
    try testing.expectEqual(in.len, r.out_len);
    try testing.expectEqualStrings(in, &back);
}

/// `encoded` is one whole zlib stream, of `in`.
fn expectInflates(encoded: []const u8, in: []const u8) !void {
    const back = try testing.allocator.alloc(u8, in.len);
    defer testing.allocator.free(back);
    var d: Decompressor = .init;
    const r = try d.inflate(encoded, back, .{ .accept = .zlib });
    try testing.expectEqual(encoded.len, r.in_len);
    try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
}

test "C ABI parameters change at once before any input, whatever the output" {
    const in = "words and words and words and words";
    var encoded: [256]u8 = undefined;
    // Before the output is given, and with none of it left.
    for ([_][*c]u8{ null, &encoded }) |next_out| {
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit(&z, 6, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        z.next_out = next_out;
        try testing.expectEqual(@as(c_int, 0), abi.deflateParams(&z, 1, 0));
        try testing.expectEqual(@as(c_ulong, 0), z.total_out);
        z.next_out = &encoded;
        z.avail_out = encoded.len;
        z.next_in = in;
        z.avail_in = in.len;
        try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 0));
        try testing.expectEqual(@as(c_uint, 0), z.avail_in);
        try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
        try expectInflates(encoded[0..@intCast(z.total_out)], in);
    }
}

// zlib 1.3.1, zlib.h, `deflateParams`: "in the case of a Z_BUF_ERROR, the parameters are not
// changed", and it "can be called again with the same parameters and more output space";
// deflate.c, `deflateParams`, returns before it sets them.
test "C ABI stream goes on after a parameter change had no room, with the parameters unchanged" {
    const in = "words and words and words and words";
    for ([_]bool{ false, true }) |retry| {
        var encoded: [256]u8 = undefined;
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit(&z, 6, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        z.next_in = in;
        z.avail_in = 20;
        z.next_out = &encoded;
        z.avail_out = 2;
        try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 0));
        try testing.expectEqual(@as(c_uint, 0), z.avail_in);
        try testing.expectEqual(@as(c_uint, 0), z.avail_out);
        try testing.expectEqual(@as(c_int, -5), abi.deflateParams(&z, 0, 0));
        z.avail_out = encoded.len - 2;
        if (retry) try testing.expectEqual(@as(c_int, 0), abi.deflateParams(&z, 0, 0));
        z.avail_in = in.len - 20;
        try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 0));
        try testing.expectEqual(@as(c_uint, 0), z.avail_in);
        try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
        const stream = encoded[0..@intCast(z.total_out)];
        try expectInflates(stream, in);
        // Level 0 stores what follows the change, where the level before it finds a match: the
        // last words stand in the stream only if the change was made.
        try testing.expectEqual(retry, std.mem.find(u8, stream, in[20..]) != null);
    }
}

test "C ABI flush cut short by the output is ended by whatever call follows" {
    const in = "words and words and words and words";
    for ([_]c_int{ 1, 2, 3, 5 }) |flush| for ([_]c_int{ 0, 1, 2, 3, 4, 5 }) |next| {
        var encoded: [256]u8 = undefined;
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit(&z, 6, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        z.next_in = in;
        z.avail_in = in.len;
        z.next_out = &encoded;
        z.avail_out = 5;
        try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, flush));
        try testing.expectEqual(@as(c_uint, 0), z.avail_out);
        z.avail_out = encoded.len - 5;
        try testing.expectEqual(@as(c_int, if (next == 4) 1 else 0), abi.deflate(&z, next));
        if (next != 4) try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
        try expectInflates(encoded[0..@intCast(z.total_out)], in);
    };
}

test "C ABI accepts nothing but the finish once it is under way" {
    const in = "words and words and words and words";
    var encoded: [256]u8 = undefined;
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit(&z, 6, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    z.next_in = in;
    z.avail_in = in.len;
    z.next_out = &encoded;
    z.avail_out = 5;
    try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 4));
    z.avail_out = encoded.len - 5;
    for ([_]c_int{ 0, 1, 2, 3, 5 }) |flush| try testing.expectEqual(@as(c_int, -2), abi.deflate(&z, flush));
    try testing.expectEqual(@as(c_int, -2), abi.deflateParams(&z, 1, 0));
    try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
    try expectInflates(encoded[0..@intCast(z.total_out)], in);
}

test "C ABI allocation failure leaves no stream state" {
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn once(gpa: std.mem.Allocator) !void {
            var callbacks: Callbacks = .{ .gpa = gpa };
            var z = callbacks.stream();
            if (abi.deflateInit(&z, 6, abi.zlibVersion(), @sizeOf(abi.Stream)) == -4) {
                try testing.expect(z.state == null);
                return error.OutOfMemory;
            }
            _ = abi.deflateEnd(&z);
        }
    }.once, .{});
}

test "C ABI accepts default gzip and automatic wrapper windows" {
    for ([_]c_int{ 16, 32 }) |bits| {
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&z, bits, abi.zlibVersion(), @sizeOf(abi.Stream)));
        try testing.expectEqual(@as(c_int, 0), abi.inflateEnd(&z));
    }
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, -2), abi.inflateInit2(&z, std.math.minInt(c_int), abi.zlibVersion(), @sizeOf(abi.Stream)));
    try testing.expectEqual(@as(c_int, -2), abi.deflateInit2(&z, 6, 8, std.math.minInt(c_int), 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
}

test "C ABI custom gzip headers are emitted and captured with one-byte output" {
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, 31, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    var name = [_:0]u8{ 'f', 'o', 'x' };
    var extra = [_]u8{ 1, 2, 3 };
    var h: abi.Header = .{ .name = &name, .extra = &extra, .extra_len = extra.len, .hcrc = 1, .time = 1234, .text = 1, .os = 3 };
    try testing.expectEqual(@as(c_int, 0), abi.deflateSetHeader(&z, &h));
    var compressed: [256]u8 = undefined;
    var at: usize = 0;
    z.next_in = "hello hello hello";
    z.avail_in = 17;
    while (true) {
        z.next_out = compressed[at..].ptr;
        z.avail_out = 1;
        const rc = abi.deflate(&z, 4);
        at += 1 - z.avail_out;
        if (rc == 1) break;
        try testing.expectEqual(@as(c_int, 0), rc);
    }
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, 47, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var capture_name: [32]u8 = undefined;
    var capture_extra: [32]u8 = undefined;
    var capture: abi.Header = .{ .name = &capture_name, .name_max = capture_name.len, .extra = &capture_extra, .extra_max = capture_extra.len };
    try testing.expectEqual(@as(c_int, 0), abi.inflateGetHeader(&d, &capture));
    var decoded: [32]u8 = undefined;
    d.next_in = &compressed;
    d.avail_in = @intCast(at);
    d.next_out = &decoded;
    d.avail_out = decoded.len;
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqualStrings("hello hello hello", decoded[0..d.total_out]);
    try testing.expectEqual(@as(c_int, 1), capture.done);
    try testing.expectEqual(@as(c_ulong, 1234), capture.time);
    try testing.expectEqualStrings("fox", std.mem.sliceTo(&capture_name, 0));
    try testing.expectEqualSlices(u8, &extra, capture_extra[0..capture.extra_len]);
    try testing.expectEqual(@as(c_int, 0), abi.inflateReset2(&d, -12));
    try testing.expectEqual(@as(c_ulong, 0), d.total_out);
}

test "C ABI gzip header is the caller's again once it is written" {
    const in = "hello hello hello";
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, 31, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    var short = [_]u8{ 1, 2, 3 };
    var long: [40]u8 = @splat(0xee);
    var h: abi.Header = .{ .extra = &short, .extra_len = short.len };
    try testing.expectEqual(@as(c_int, 0), abi.deflateSetHeader(&z, &h));
    var compressed: [256]u8 = undefined;
    z.next_in = in;
    z.avail_in = 5;
    z.next_out = &compressed;
    z.avail_out = compressed.len;
    try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 0));
    h = .{ .extra = &long, .extra_len = long.len };
    z.avail_in = in.len - 5;
    try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
    var d: Decompressor = .init;
    var back: [in.len]u8 = undefined;
    const r = try d.inflate(compressed[0..@intCast(z.total_out)], &back, .{ .accept = .gzip });
    try testing.expectEqualStrings(in, back[0..r.out_len]);
    // A reset stream writes the header as it is then.
    try testing.expectEqual(@as(c_int, 0), abi.deflateReset(&z));
    z.next_in = in;
    z.avail_in = in.len;
    var at: usize = 0;
    while (true) {
        z.next_out = compressed[at..].ptr;
        z.avail_out = 7;
        const rc = abi.deflate(&z, 4);
        at += 7 - z.avail_out;
        if (rc == 1) break;
        try testing.expectEqual(@as(c_int, 0), rc);
    }
    const again = try d.inflate(compressed[0..at], &back, .{ .accept = .gzip });
    try testing.expectEqual(at, again.in_len);
    try testing.expectEqualStrings(in, back[0..again.out_len]);
    try testing.expectEqualSlices(u8, &long, compressed[12..][0..long.len]);
}

test "C ABI gzip header without an extra field is written whatever its extra_len says" {
    const in = "hello hello hello";
    var name = [_:0]u8{ 'f', 'o', 'x' };
    for ([_]c_uint{ 0, 3, 65536, 0xdead_beef }) |unset| {
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, 31, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        var h: abi.Header = .{ .extra = null, .extra_len = unset, .name = &name };
        try testing.expectEqual(@as(c_int, 0), abi.deflateSetHeader(&z, &h));
        var compressed: [256]u8 = undefined;
        z.next_in = in;
        z.avail_in = in.len;
        z.next_out = &compressed;
        z.avail_out = compressed.len;
        try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
        // RFC 1952: FLG names the file name alone, which follows the ten bytes.
        try testing.expectEqual(@as(u8, 1 << 3), compressed[3]);
        try testing.expectEqualStrings("fox\x00", compressed[10..14]);
        var d: Decompressor = .init;
        var back: [in.len]u8 = undefined;
        const r = try d.inflate(compressed[0..@intCast(z.total_out)], &back, .{ .accept = .gzip });
        try testing.expectEqualStrings(in, back[0..r.out_len]);
    }
    // An extra field longer than its two length bytes hold is refused.
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, 31, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    var extra: [1]u8 = .{1};
    var h: abi.Header = .{ .extra = &extra, .extra_len = 65536 };
    try testing.expectEqual(@as(c_int, -2), abi.deflateSetHeader(&z, &h));
}

// zlib 1.3.1, inflate.c, `inflate`: the states EXLEN, NAME and COMMENT set `head->extra`,
// `head->name` and `head->comment` to `Z_NULL` where the header's flags have no such field.
test "C ABI captured gzip header names the fields a member does not have" {
    const bare = [_]u8{ 31, 139, 8, 0, 0, 0, 0, 0, 0, 255, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    // The same with an empty name.
    const named = [_]u8{ 31, 139, 8, 8, 0, 0, 0, 0, 0, 255, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    for ([_][]const u8{ &bare, &named }) |encoded| {
        var d: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, 31, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.inflateEnd(&d);
        var extra: [8]u8 = @splat(0xaa);
        var name: [8]u8 = @splat(0xaa);
        var comment: [8]u8 = @splat(0xaa);
        var h: abi.Header = .{ .extra = &extra, .extra_max = extra.len, .name = &name, .name_max = name.len, .comment = &comment, .comm_max = comment.len };
        try testing.expectEqual(@as(c_int, 0), abi.inflateGetHeader(&d, &h));
        var out: [1]u8 = undefined;
        d.next_in = encoded.ptr;
        d.avail_in = @intCast(encoded.len);
        d.next_out = &out;
        d.avail_out = out.len;
        try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
        try testing.expectEqual(@as(c_int, 1), h.done);
        try testing.expect(h.extra == null);
        try testing.expect(h.comment == null);
        try testing.expectEqual(encoded.len == bare.len, h.name == null);
        if (h.name != null) try testing.expectEqual(@as(u8, 0), name[0]);
    }
}

test "C ABI captured gzip header is the caller's again once it is done" {
    const encoded = [_]u8{ 31, 139, 8, 0, 0, 0, 0, 0, 0, 255, 1, 3, 0, 252, 255, 'a', 'b', 'c', 0xc2, 0x41, 0x24, 0x35, 3, 0, 0, 0 };
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, 31, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var h: abi.Header = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateGetHeader(&d, &h));
    var out: [8]u8 = undefined;
    d.next_in = &encoded;
    d.avail_in = 15;
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_int, 1), h.done);
    h = .{ .os = 3, .time = 77 };
    d.avail_in = encoded.len - 15;
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqualStrings("abc", out[0..d.total_out]);
    try testing.expectEqual(@as(c_int, 0), h.done);
    try testing.expectEqual(@as(c_int, 3), h.os);
    try testing.expectEqual(@as(c_ulong, 77), h.time);
}

test "C ABI copies keep independent encoder and decoder state" {
    const in = "repeated repeated repeated repeated repeated repeated";
    var encoded: [256]u8 = undefined;
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit(&z, 6, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    z.next_in = in[0..17].ptr;
    z.avail_in = 17;
    z.next_out = &encoded;
    z.avail_out = encoded.len;
    try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 2));
    const prefix: usize = @intCast(z.total_out);
    var copy: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateCopy(&copy, &z));
    defer _ = abi.deflateEnd(&copy);
    var copied: [256]u8 = undefined;
    @memcpy(copied[0..prefix], encoded[0..prefix]);
    z.next_in = in[17..].ptr;
    z.avail_in = in.len - 17;
    copy.next_in = z.next_in;
    copy.avail_in = z.avail_in;
    copy.next_out = copied[prefix..].ptr;
    copy.avail_out = @intCast(copied.len - prefix);
    try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
    try testing.expectEqual(@as(c_int, 1), abi.deflate(&copy, 4));
    try testing.expectEqualSlices(u8, encoded[0..z.total_out], copied[0..copy.total_out]);
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&d, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var back: [128]u8 = undefined;
    d.next_in = &encoded;
    d.avail_in = @intCast(z.total_out);
    d.next_out = &back;
    d.avail_out = 13;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
    var dc: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateCopy(&dc, &d));
    defer _ = abi.inflateEnd(&dc);
    var cb: [128]u8 = undefined;
    const written: usize = @intCast(d.total_out);
    @memcpy(cb[0..written], back[0..written]);
    dc.next_out = cb[written..].ptr;
    dc.avail_out = @intCast(cb.len - written);
    d.avail_out = @intCast(back.len - written);
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&dc, 0));
    try testing.expectEqualStrings(in, back[0..d.total_out]);
    try testing.expectEqualSlices(u8, back[0..d.total_out], cb[0..dc.total_out]);
}

test "C ABI convenience calls report progress on short buffers" {
    const input = "repeated repeated repeated repeated repeated repeated";
    var encoded: [256]u8 = undefined;
    var length: c_ulong = encoded.len;
    try testing.expectEqual(@as(c_int, 0), abi.compress2(&encoded, &length, input, input.len, 6));
    var decoded: [7]u8 = undefined;
    var capacity: c_ulong = decoded.len;
    var consumed: c_ulong = length;
    try testing.expectEqual(@as(c_int, -5), abi.uncompress2(&decoded, &capacity, &encoded, &consumed));
    try testing.expectEqual(@as(c_ulong, decoded.len), capacity);
    try testing.expect(consumed < length);
    try testing.expectEqualStrings(input[0..decoded.len], &decoded);
    capacity = 1;
    try testing.expectEqual(@as(c_int, -5), abi.compress2(&encoded, &capacity, input, input.len, 6));
    try testing.expectEqual(@as(c_ulong, 1), capacity);
}

test "C ABI promotes zlib's eight-bit encode window and rejects it for other wrappers" {
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, -2), abi.deflateInit2(&z, 6, 8, -8, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    try testing.expectEqual(@as(c_int, -2), abi.deflateInit2(&z, 6, 8, 24, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, 8, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    var encoded: [128]u8 = undefined;
    z.next_out = &encoded;
    z.avail_out = encoded.len;
    try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
    try testing.expectEqual(@as(u8, 1), encoded[0] >> 4);
}

test "C ABI tree flush stops after wrapper and block headers" {
    var encoded: [128]u8 = undefined;
    var length: c_ulong = encoded.len;
    try testing.expectEqual(@as(c_int, 0), abi.compress2(&encoded, &length, "abc", 3, 0));
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&d, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var out: [16]u8 = undefined;
    d.next_in = &encoded;
    d.avail_in = @intCast(length);
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 6));
    try testing.expectEqual(@as(c_ulong, 0), d.total_out);
    try testing.expect(d.data_type & 128 != 0);
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 6));
    try testing.expectEqual(@as(c_ulong, 0), d.total_out);
    try testing.expect(d.data_type & 256 != 0);
    try testing.expectEqual(@as(c_long, -65536), abi.inflateMark(&d));
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 4));
    try testing.expectEqualStrings("abc", out[0..d.total_out]);
}

test "C ABI compression bounds include custom gzip headers" {
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, 31, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    var name: [300:0]u8 = @splat('a');
    var header: abi.Header = .{ .name = &name };
    try testing.expectEqual(@as(c_int, 0), abi.deflateSetHeader(&z, &header));
    try testing.expect(abi.deflateBound(&z, 0) >= 10 + name.len + 1 + 8 + 2);
    // A reset stream's header is bounded as it is then, too.
    try testing.expectEqual(@as(c_int, 0), abi.deflateReset(&z));
    var comment: [300:0]u8 = @splat('b');
    header.comment = &comment;
    try testing.expect(abi.deflateBound(&z, 0) >= 10 + name.len + 1 + comment.len + 1 + 8 + 2);
}

test "C ABI compression bounds past what uLong holds are its largest" {
    const most = std.math.maxInt(c_ulong);
    for ([_]c_ulong{ most, most - 1, most - most / 5000 }) |len| {
        try testing.expectEqual(most, abi.compressBound(len));
        try testing.expectEqual(most, abi.deflateBound(null, len));
    }
    try testing.expect(abi.compressBound(1 << 20) < 2 << 20);
}

test "C ABI compression bounds hold in one call, for every window and data that does not compress" {
    const gpa = testing.allocator;
    const noise = try gen.alloc(gpa, .noise, 7, 1 << 16);
    defer gpa.free(noise);
    // Bytes whose fixed codes are nine bits.
    const high = try gpa.dupe(u8, noise);
    defer gpa.free(high);
    for (high) |*byte| byte.* = 144 + byte.* % 112;
    var window_bits: c_int = 9;
    while (window_bits <= 15) : (window_bits += 1) for ([_]c_int{ 0, 2, 4 }) |strategy| for ([_][]const u8{ noise, high }) |in| {
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, window_bits, 8, strategy, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        const bound = abi.deflateBound(&z, @intCast(in.len));
        try testing.expect(bound <= abi.deflateBound(null, @intCast(in.len)));
        const encoded = try gpa.alloc(u8, bound);
        defer gpa.free(encoded);
        z.next_in = in.ptr;
        z.avail_in = @intCast(in.len);
        z.next_out = encoded.ptr;
        z.avail_out = @intCast(encoded.len);
        try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
        try expectInflates(encoded[0..z.total_out], in);
    };
}

test "C ABI sync recovers after a full-flush marker split across calls" {
    const encoded = [_]u8{ 0x78, 0x9c, 7, 0, 0, 255, 255, 1, 3, 0, 252, 255, 'a', 'b', 'c', 0, 0, 0, 0 };
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&d, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var out: [16]u8 = undefined;
    d.next_in = &encoded;
    d.avail_in = 3;
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, -3), abi.inflate(&d, 0));
    d.avail_in = 2;
    try testing.expectEqual(@as(c_int, -3), abi.inflateSync(&d));
    d.avail_in = 3;
    try testing.expectEqual(@as(c_int, 0), abi.inflateSync(&d));
    d.avail_in = @intCast(encoded.len - d.total_in);
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqualStrings("abc", out[0..d.total_out]);
    try testing.expectEqual(@as(c_ulong, encoded.len), d.total_in);
}

// zlib.h: inflateSync "searches for a 00 00 FF FF pattern in the compressed data", in bytes that
// follow one another there.
test "C ABI sync after an error looks at no byte the failing call read" {
    // A stored block's length, 0, ends the first call; its complement, in the second, is wrong.
    // Then FF FF, an empty block, the marker and a stored block.
    const encoded = [_]u8{ 1, 0, 0, 0x12, 0x34, 0xff, 0xff, 3, 0, 0, 0xff, 0xff, 1, 3, 0, 252, 255, 'a', 'b', 'c' };
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, -15, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var out: [16]u8 = undefined;
    d.next_in = &encoded;
    d.avail_in = 3;
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
    d.avail_in = encoded.len - 3;
    try testing.expectEqual(@as(c_int, -3), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_ulong, 5), d.total_in);
    try testing.expectEqual(@as(c_int, 0), abi.inflateSync(&d));
    try testing.expectEqual(@as(c_ulong, 12), d.total_in);
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqualStrings("abc", out[0..d.total_out]);
}

test "C ABI decoding reports progress before a checksum error once" {
    const encoded = [_]u8{ 0x78, 0x9c, 1, 3, 0, 252, 255, 'a', 'b', 'c', 0, 0, 0, 0 };
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&d, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var out: [16]u8 = undefined;
    d.next_in = &encoded;
    d.avail_in = encoded.len;
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, -3), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_ulong, 3), d.total_out);
    try testing.expectEqual(@as(c_ulong, encoded.len), d.total_in);
    try testing.expectEqualStrings("abc", out[0..d.total_out]);
    try testing.expectEqual(@as(c_int, -3), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_ulong, 3), d.total_out);
    try testing.expectEqual(@as(c_ulong, encoded.len), d.total_in);
}

test "C ABI decoding copies into the window once a call, however many blocks the call decodes" {
    const gpa = testing.allocator;
    const block_len = 20_000;
    const blocks = 3;
    const in = try gen.alloc(gpa, .noise, 21, blocks * block_len);
    defer gpa.free(in);
    // Stored blocks, raw: nothing but the bytes and where each block ends.
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    for (0..blocks) |i| {
        var header = [_]u8{ @intFromBool(i == blocks - 1), 0, 0, 0, 0 };
        std.mem.writeInt(u16, header[1..3], block_len, .little);
        std.mem.writeInt(u16, header[3..5], ~@as(u16, block_len), .little);
        try encoded.appendSlice(gpa, &header);
        try encoded.appendSlice(gpa, in[i * block_len ..][0..block_len]);
    }
    var callbacks: Callbacks = .{ .gpa = gpa };
    var d = callbacks.stream();
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, -15, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    d.next_in = encoded.items.ptr;
    d.avail_in = @intCast(encoded.items.len);
    d.next_out = out.ptr;
    d.avail_out = @intCast(out.len);
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqualSlices(u8, in, out);
    // The window is a ring that starts empty: its bytes lie in order only
    // if exactly its length was copied into it.
    try testing.expect(std.mem.find(u8, callbacks.memory, in[in.len - 32768 ..]) != null);
}

test "C ABI decoding gives the same bytes and window in one call and in many" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 22, 400_000);
    defer gpa.free(in);
    const encoded = try gpa.alloc(u8, in.len);
    defer gpa.free(encoded);
    var length: c_ulong = @intCast(encoded.len);
    try testing.expectEqual(@as(c_int, 0), abi.compress2(encoded.ptr, &length, in.ptr, @intCast(in.len), 6));
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    const encoded_len: usize = @intCast(length);
    for ([_][2]usize{ .{ encoded.len, in.len }, .{ encoded.len, 70_001 }, .{ 30_011, in.len }, .{ 997, 1009 } }) |pieces| {
        @memset(out, 0);
        var d: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&d, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.inflateEnd(&d);
        var status: c_int = 0;
        while (status == 0) {
            const in_at: usize = @intCast(d.total_in);
            const out_at: usize = @intCast(d.total_out);
            d.next_in = encoded[in_at..].ptr;
            d.avail_in = @intCast(@min(pieces[0], encoded_len - in_at));
            d.next_out = out[out_at..].ptr;
            d.avail_out = @intCast(@min(pieces[1], out.len - out_at));
            status = abi.inflate(&d, 0);
        }
        try testing.expectEqual(@as(c_int, 1), status);
        try testing.expectEqual(length, d.total_in);
        try testing.expectEqualSlices(u8, in, out);
        var window: [32768]u8 = undefined;
        var window_len: c_uint = 0;
        try testing.expectEqual(@as(c_int, 0), abi.inflateGetDictionary(&d, &window, &window_len));
        try testing.expectEqualSlices(u8, in[in.len - window.len ..], window[0..window_len]);
    }
}

test "C ABI decoding reports the blocks before a refused one, their window and the gzip header" {
    const member = [_]u8{ 31, 139, 8, 0, 0, 0, 0, 0, 0, 3 };
    // A stored block, then a block of the type no block has.
    const encoded = member ++ [_]u8{ 0, 3, 0, 252, 255, 'a', 'b', 'c', 7 };
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, 31, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var header: abi.Header = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateGetHeader(&d, &header));
    var out: [16]u8 = undefined;
    d.next_in = &encoded;
    d.avail_in = encoded.len;
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, -3), abi.inflate(&d, 0));
    try testing.expectEqualStrings("abc", out[0..d.total_out]);
    try testing.expectEqual(@as(c_ulong, encoded.len), d.total_in);
    try testing.expectEqual(@as(c_int, 1), header.done);
    try testing.expectEqual(@as(c_int, 3), header.os);
    var window: [32768]u8 = undefined;
    var window_len: c_uint = 0;
    try testing.expectEqual(@as(c_int, 0), abi.inflateGetDictionary(&d, &window, &window_len));
    try testing.expectEqualStrings("abc", window[0..window_len]);
    // Refused once, refused ever after, with nothing more taken or written.
    try testing.expectEqual(@as(c_int, -3), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_ulong, 3), d.total_out);
}

test "C ABI reports stored sync points and remaining copied bytes" {
    const input = [_]u8{ 1, 3, 0, 252, 255, 'a', 'b', 'c' };
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, -15, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var out: [3]u8 = undefined;
    d.next_in = &input;
    d.avail_in = 1;
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_int, 1), abi.inflateSyncPoint(&d));
    d.avail_in = 4;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_int, 0), abi.inflateSyncPoint(&d));
    try testing.expectEqual(@as(c_long, -65533), abi.inflateMark(&d));
    d.avail_in = 3;
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqualStrings("abc", &out);
}

test "C ABI mark follows a match across short output calls" {
    const input = [_]u8{ 0x4b, 0x1c, 0x05, 0x00 };
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, -15, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var out: [259]u8 = undefined;
    d.next_in = &input;
    d.avail_in = input.len;
    d.next_out = &out;
    d.avail_out = 3;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_long, (13 << 16) + 2), abi.inflateMark(&d));
    try testing.expectEqual(@as(c_ulong, 0), abi.inflateCodesUsed(&d));
    d.avail_out = 2;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_long, (13 << 16) + 4), abi.inflateMark(&d));
    d.avail_out = 254;
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqual(@as(c_long, -65536), abi.inflateMark(&d));
    for (out) |byte| try testing.expectEqual(@as(u8, 'a'), byte);
}

test "C ABI retained-history resets start a new raw stream" {
    const input = "a vocabulary of repeated words, repeated words, repeated words";
    var z: abi.Stream = .{};
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, -15, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, -15, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var encoded: [256]u8 = undefined;
    var output: [input.len]u8 = undefined;
    var previous: usize = 0;
    for (0..2) |iteration| {
        z.next_in = input;
        z.avail_in = input.len;
        z.next_out = &encoded;
        z.avail_out = encoded.len;
        try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
        if (iteration == 1) try testing.expect(z.total_out < previous);
        previous = z.total_out;
        d.next_in = &encoded;
        d.avail_in = @intCast(z.total_out);
        d.next_out = &output;
        d.avail_out = output.len;
        try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
        try testing.expectEqualStrings(input, &output);
        try testing.expectEqual(@as(c_int, 0), abi.deflateResetKeep(&z));
        try testing.expectEqual(@as(c_int, 0), abi.inflateResetKeep(&d));
        try testing.expectEqual(@as(c_ulong, 0), z.total_in);
        try testing.expectEqual(@as(c_ulong, 0), d.total_out);
    }
}

// zlib.h, `inflateSetDictionary`: on a raw stream at any time, and a dictionary smaller than the
// window "will amend what's there".
test "C ABI dictionary given to a raw stream under way joins the output before it" {
    const gpa = testing.allocator;
    const noise = try gen.alloc(gpa, .noise, 62, 1000 + 300);
    defer gpa.free(noise);
    const before = 1000;
    // The output so far, then the dictionary; and a window that output wraps.
    for ([_]c_int{ -15, -9 }) |window_bits| {
        errdefer std.debug.print("window {d}\n", .{window_bits});
        const dictionary = noise[before..][0..10];
        // Reaches past the dictionary into the output, then into the dictionary.
        const message = noise[before - 200 .. before + 10];
        var encoded: [4096]u8 = undefined;
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, window_bits, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        z.next_in = noise.ptr;
        z.avail_in = @intCast(before);
        z.next_out = &encoded;
        z.avail_out = encoded.len;
        try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 2));
        const part = z.total_out;
        // The second part is written over the output and the dictionary as one history.
        try testing.expectEqual(@as(c_int, 0), abi.deflateReset(&z));
        try testing.expectEqual(@as(c_int, 0), abi.deflateSetDictionary(&z, noise.ptr, @intCast(before + dictionary.len)));
        z.next_in = message.ptr;
        z.avail_in = @intCast(message.len);
        try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
        try testing.expect(z.total_out < 50);
        var out: [2000]u8 = undefined;
        var d: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, window_bits, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.inflateEnd(&d);
        d.next_in = &encoded;
        d.avail_in = @intCast(part);
        d.next_out = &out;
        d.avail_out = out.len;
        try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
        try testing.expectEqual(before, d.total_out);
        try testing.expectEqual(@as(c_int, 0), abi.inflateSetDictionary(&d, dictionary.ptr, dictionary.len));
        d.avail_in = @intCast(z.total_out);
        try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
        try testing.expectEqualSlices(u8, message, out[before..d.total_out]);
    }
}

// zlib.h, `deflateSetDictionary`: to a raw stream "either before any call of deflate, or
// immediately after the completion of a deflate block", by any of its flushes.
test "C ABI dictionary given to a raw stream after a flush is what its next block reaches into" {
    const gpa = testing.allocator;
    const text = try gen.alloc(gpa, .text, 63, 1000);
    defer gpa.free(text);
    const noise = try gen.alloc(gpa, .noise, 64, 1000 + 200);
    defer gpa.free(noise);
    const dictionary = noise[1000..];
    // Z_PARTIAL_FLUSH, Z_SYNC_FLUSH and Z_FULL_FLUSH; and Z_BLOCK, which keeps the bits of a
    // last byte, after a stored block, which leaves none.
    for ([_]c_int{ 1, 2, 3, 5 }) |flush| {
        errdefer std.debug.print("flush {d}\n", .{flush});
        const before = if (flush == 5) noise[0..1000] else text;
        var encoded: [4096]u8 = undefined;
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, -15, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        z.next_in = before.ptr;
        z.avail_in = @intCast(before.len);
        z.next_out = &encoded;
        z.avail_out = encoded.len;
        try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, 0));
        // Its input is in no finished block yet.
        try testing.expectEqual(@as(c_int, -2), abi.deflateSetDictionary(&z, dictionary.ptr, @intCast(dictionary.len)));
        try testing.expectEqual(@as(c_int, 0), abi.deflate(&z, flush));
        const part = z.total_out;
        const adler = z.adler;
        try testing.expectEqual(@as(c_int, 0), abi.deflateSetDictionary(&z, dictionary.ptr, @intCast(dictionary.len)));
        try testing.expectEqual(adler, z.adler);
        z.next_in = dictionary.ptr;
        z.avail_in = @intCast(dictionary.len);
        try testing.expectEqual(@as(c_int, 1), abi.deflate(&z, 4));
        try testing.expect(z.total_out - part < 50);

        var out: [2000]u8 = undefined;
        var d: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, -15, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.inflateEnd(&d);
        d.next_in = &encoded;
        d.avail_in = @intCast(part);
        d.next_out = &out;
        d.avail_out = out.len;
        try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 0));
        try testing.expectEqualSlices(u8, before, out[0..d.total_out]);
        try testing.expectEqual(@as(c_int, 0), abi.inflateSetDictionary(&d, dictionary.ptr, @intCast(dictionary.len)));
        d.avail_in = @intCast(z.total_out - part);
        try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
        try testing.expectEqualSlices(u8, dictionary, out[before.len..d.total_out]);
    }
}

test "C ABI validation can be disabled and enabled without relaxing distances" {
    const input = [_]u8{ 0x78, 0x9c, 1, 3, 0, 252, 255, 'a', 'b', 'c', 0, 0, 0, 0 };
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&d, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var out: [3]u8 = undefined;
    try testing.expectEqual(@as(c_int, 0), abi.inflateValidate(&d, 0));
    d.next_in = &input;
    d.avail_in = input.len;
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expectEqualStrings("abc", &out);
    try testing.expectEqual(@as(c_int, -3), abi.inflateUndermine(&d, 0));
    try testing.expectEqual(@as(c_int, -3), abi.inflateUndermine(&d, 1));
    try testing.expectEqual(@as(c_int, 0), abi.inflateReset(&d));
    try testing.expectEqual(@as(c_int, 0), abi.inflateValidate(&d, 1));
    d.next_in = &input;
    d.avail_in = input.len;
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, -3), abi.inflate(&d, 0));
}

test "C ABI reusable CRC operators match checksum concatenation" {
    const a = "words before";
    const b = " and words after";
    const ca = abi.crc32(0, a, a.len);
    const cb = abi.crc32(0, b, b.len);
    const op = abi.crc32CombineGen(b.len);
    try testing.expectEqual(op, abi.crc32CombineGen64(b.len));
    try testing.expectEqual(abi.crc32(0, a ++ b, a.len + b.len), abi.crc32CombineOp(ca, cb, op));
    try testing.expectEqual(ca, abi.crc32CombineOp(ca, 0, abi.crc32CombineGen(0)));
    try testing.expectEqual(cb, abi.crc32CombineOp(ca, cb, 0));
}

test "C ABI validation also controls the gzip header CRC" {
    const input = [_]u8{ 31, 139, 8, 2, 0, 0, 0, 0, 0, 255, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    for ([_]c_int{ 0, 1 }) |check| {
        var d: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&d, 31, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.inflateEnd(&d);
        try testing.expectEqual(@as(c_int, 0), abi.inflateValidate(&d, check));
        var output: [1]u8 = undefined;
        d.next_in = &input;
        d.avail_in = input.len;
        d.next_out = &output;
        d.avail_out = output.len;
        try testing.expectEqual(@as(c_int, if (check == 0) 1 else -3), abi.inflate(&d, 0));
    }
}

test "C ABI table usage describes a dynamic block and resets" {
    const input = try gen.alloc(testing.allocator, .text, 19, 4096);
    defer testing.allocator.free(input);
    const encoded = try testing.allocator.alloc(u8, input.len);
    defer testing.allocator.free(encoded);
    var length: c_ulong = @intCast(encoded.len); // safe: this fixture contains 4096 bytes
    try testing.expectEqual(@as(c_int, 0), abi.compress2(encoded.ptr, &length, input.ptr, @intCast(input.len), 6)); // safe: the fixture contains 4096 bytes
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&d, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    const output = try testing.allocator.alloc(u8, input.len);
    defer testing.allocator.free(output);
    d.next_in = encoded.ptr;
    d.avail_in = @intCast(length);
    d.next_out = output.ptr;
    d.avail_out = @intCast(output.len);
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 0));
    try testing.expect(abi.inflateCodesUsed(&d) > 0);
    try testing.expectEqualSlices(u8, input, output);
    try testing.expectEqual(@as(c_int, 0), abi.inflateReset(&d));
    try testing.expectEqual(@as(c_ulong, 0), abi.inflateCodesUsed(&d));
}

test "C ABI block flush stops before a final wrapper trailer" {
    var encoded: [128]u8 = undefined;
    var length: c_ulong = encoded.len;
    try testing.expectEqual(@as(c_int, 0), abi.compress2(&encoded, &length, "abc", 3, 0));
    var d: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&d, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&d);
    var out: [3]u8 = undefined;
    d.next_in = &encoded;
    d.avail_in = @intCast(length);
    d.next_out = &out;
    d.avail_out = out.len;
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 5));
    try testing.expectEqual(@as(c_int, 0), abi.inflate(&d, 5));
    try testing.expectEqual(@as(c_uint, 4), d.avail_in);
    try testing.expectEqual(@as(c_int, 192), d.data_type);
    try testing.expectEqualStrings("abc", &out);
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&d, 4));
}

/// Compresses `in` raw in one call, after what `z` has been given.
fn rawRest(z: *abi.Stream, in: []const u8, out: []u8) !usize {
    z.next_in = in.ptr;
    z.avail_in = @intCast(in.len);
    z.next_out = out.ptr;
    z.avail_out = @intCast(out.len);
    try testing.expectEqual(@as(c_int, 1), abi.deflate(z, 4));
    return out.len - z.avail_out;
}

test "C ABI bits primed into an encoder come before its stream, and out of range are refused" {
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, -15, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    try testing.expectEqual(@as(c_int, -5), abi.deflatePrime(&z, -1, 0));
    try testing.expectEqual(@as(c_int, -5), abi.deflatePrime(&z, 17, 0));
    try testing.expectEqual(@as(c_int, 0), abi.deflatePrime(&z, 0, 0xff));
    // An empty fixed block (RFC 1951 3.2.6): not final, type 1, seven zeros. Bits of the value
    // past the count are not the stream's.
    try testing.expectEqual(@as(c_int, 0), abi.deflatePrime(&z, 3, -8 | 2));
    try testing.expectEqual(@as(c_int, 0), abi.deflatePrime(&z, 7, 0));
    var pending: c_uint = 0;
    var bits: c_int = 0;
    try testing.expectEqual(@as(c_int, 0), abi.deflatePending(&z, &pending, &bits));
    try testing.expectEqual(@as(c_uint, 1), pending);
    try testing.expectEqual(@as(c_int, 2), bits);
    const in = "after the primed block, after the primed block";
    var out: [128]u8 = undefined;
    const n = try rawRest(&z, in, &out);
    try testing.expectEqual(@as(u8, 2), out[0]);
    try testing.expectEqual(@as(u8, 0), out[1] & 3);
    var back: [in.len]u8 = undefined;
    var d: Decompressor = .init;
    _ = try d.inflate(out[0..n], &back, .{ .accept = .raw });
    try testing.expectEqualStrings(in, &back);
    // Bits nothing takes away fill the pending output, which then takes no more.
    try testing.expectEqual(@as(c_int, 0), abi.deflateReset(&z));
    const refused = for (0..1 << 20) |_| {
        const status = abi.deflatePrime(&z, 16, -1);
        if (status != 0) break status;
    } else 0;
    try testing.expectEqual(@as(c_int, -5), refused);
}

test "C ABI bits primed into a decoder let a stream start inside a byte" {
    const in = "a stream that starts at the sixth bit, a stream that starts";
    var z: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 9, 8, -15, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.deflateEnd(&z);
    var encoded: [128]u8 = undefined;
    // Five bits that are not the stream's.
    try testing.expectEqual(@as(c_int, 0), abi.deflatePrime(&z, 5, 0x1f));
    const n = try rawRest(&z, in, &encoded);

    var dz: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&dz, -15, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&dz);
    try testing.expectEqual(@as(c_int, 0), abi.inflatePrime(&dz, 16, 0x5555));
    try testing.expectEqual(@as(c_int, 0), abi.inflatePrime(&dz, 16, 0x5555));
    // More than 32 in hand, or 16 at once.
    try testing.expectEqual(@as(c_int, -2), abi.inflatePrime(&dz, 1, 0));
    try testing.expectEqual(@as(c_int, 0), abi.inflatePrime(&dz, -1, 0));
    try testing.expectEqual(@as(c_int, -2), abi.inflatePrime(&dz, 17, 0));
    try testing.expectEqual(@as(c_int, 0), abi.inflatePrime(&dz, 3, encoded[0] >> 5));
    var back: [in.len + 1]u8 = undefined;
    dz.next_in = encoded[1..].ptr;
    dz.avail_in = @intCast(n - 1);
    dz.next_out = &back;
    dz.avail_out = back.len;
    try testing.expectEqual(@as(c_int, 1), abi.inflate(&dz, 4));
    try testing.expectEqualStrings(in, back[0..@intCast(dz.total_out)]);

    // An RFC 1950 header is not read from bits.
    var wrapped: abi.Stream = .{};
    try testing.expectEqual(@as(c_int, 0), abi.inflateInit(&wrapped, abi.zlibVersion(), @sizeOf(abi.Stream)));
    defer _ = abi.inflateEnd(&wrapped);
    try testing.expectEqual(@as(c_int, -2), abi.inflatePrime(&wrapped, 8, 0x78));
}

test "C ABI tuning bounds the search until the stream or the level is set again" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 71, 100_000);
    defer gpa.free(in);
    const plain = try gpa.alloc(u8, 120_000);
    defer gpa.free(plain);
    const out = try gpa.alloc(u8, plain.len);
    defer gpa.free(out);
    const back = try gpa.alloc(u8, in.len);
    defer gpa.free(back);
    for ([_]c_int{ 0, 1, 3, 9 }) |level| {
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, level, 8, -15, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        const whole = try rawRest(&z, in, plain);
        // Any values are taken: the least, the greatest, and those of zlib's level 4.
        for ([_][4]c_int{ .{ 0, 0, 0, 0 }, .{ -1, -1, -1, -1 }, .{ 4, 4, 16, 16 } }) |t| {
            try testing.expectEqual(@as(c_int, 0), abi.deflateReset(&z));
            try testing.expectEqual(@as(c_int, 0), abi.deflateTune(&z, t[0], t[1], t[2], t[3]));
            // The same level with another strategy keeps them.
            if (t[0] == 0) try testing.expectEqual(@as(c_int, 0), abi.deflateParams(&z, level, 0));
            const n = try rawRest(&z, in, out);
            var d: Decompressor = .init;
            const r = try d.inflate(out[0..n], back, .{ .accept = .raw });
            try testing.expectEqualSlices(u8, in, back[0..r.out_len]);
            // One link a search finds less than 4,096.
            if (level == 9 and t[0] == 0) try testing.expect(n > whole);
            if (level < 2) try testing.expectEqualSlices(u8, plain[0..whole], out[0..n]);
        }
        try testing.expectEqual(@as(c_int, 0), abi.deflateReset(&z));
        try testing.expectEqualSlices(u8, plain[0..whole], out[0..try rawRest(&z, in, out)]);
    }
}

test "C ABI a dictionary leaves the bits primed and the search's bounds given before it" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 71, 60_000);
    defer gpa.free(in);
    const dictionary = in[0..1000];
    const out = try gpa.alloc(u8, 80_000);
    defer gpa.free(out);
    const back = try gpa.alloc(u8, in.len);
    defer gpa.free(back);
    var lens: [2]usize = undefined;
    for (&lens, [_]bool{ false, true }) |*len, bounded| {
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 9, 8, -15, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.deflateEnd(&z);
        // An empty fixed block, not final, in ten bits.
        try testing.expectEqual(@as(c_int, 0), abi.deflatePrime(&z, 3, 2));
        try testing.expectEqual(@as(c_int, 0), abi.deflatePrime(&z, 7, 0));
        if (bounded) try testing.expectEqual(@as(c_int, 0), abi.deflateTune(&z, 0, 0, 0, 0));
        try testing.expectEqual(@as(c_int, 0), abi.deflateSetDictionary(&z, dictionary.ptr, dictionary.len));
        len.* = try rawRest(&z, in, out);
        try testing.expectEqual(@as(u8, 2), out[0]);
        try testing.expectEqual(@as(u8, 0), out[1] & 3);

        var dz: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.inflateInit2(&dz, -15, abi.zlibVersion(), @sizeOf(abi.Stream)));
        defer _ = abi.inflateEnd(&dz);
        try testing.expectEqual(@as(c_int, 0), abi.inflateSetDictionary(&dz, dictionary.ptr, dictionary.len));
        dz.next_in = out.ptr;
        dz.avail_in = @intCast(len.*);
        dz.next_out = back.ptr;
        dz.avail_out = @intCast(back.len);
        try testing.expectEqual(@as(c_int, 1), abi.inflate(&dz, 4));
        try testing.expectEqualSlices(u8, in, back);
    }
    // One link a search finds less than 4,096.
    try testing.expect(lens[1] > lens[0]);
}

/// Input handed over in pieces, and output gathered, as `inflateBack` asks.
const Pipe = struct {
    in: []const u8,
    cut: usize,
    out: std.ArrayList(u8) = .empty,
    /// Calls of `take` answered before one is refused.
    room: usize = std.math.maxInt(usize),

    fn give(context: ?*anyopaque, buffer: *[*c]const u8) callconv(.c) c_uint {
        const p: *Pipe = @ptrCast(@alignCast(context.?));
        const n = @min(p.cut, p.in.len);
        buffer.* = p.in.ptr;
        p.in = p.in[n..];
        return @intCast(n);
    }

    fn take(context: ?*anyopaque, buffer: [*c]u8, len: c_uint) callconv(.c) c_int {
        const p: *Pipe = @ptrCast(@alignCast(context.?));
        if (p.room == 0) return 1;
        p.room -= 1;
        p.out.appendSlice(testing.allocator, buffer[0..len]) catch return 1;
        // The window is the caller's, to do with as it likes.
        @memset(buffer[0..len], 0xaa);
        return 0;
    }
};

test "C ABI callback decoding gives a raw stream's bytes a window at a time, and starts over at each call" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .json, 73, 150_000);
    defer gpa.free(in);
    const encoded = try gpa.alloc(u8, 160_000);
    defer gpa.free(encoded);
    var window: [32768]u8 = undefined;
    for ([_]c_int{ 9, 15 }) |window_bits| {
        var z: abi.Stream = .{};
        try testing.expectEqual(@as(c_int, 0), abi.deflateInit2(&z, 6, 8, -window_bits, 8, 0, abi.zlibVersion(), @sizeOf(abi.Stream)));
        const n = try rawRest(&z, in, encoded);
        try testing.expectEqual(@as(c_int, 0), abi.deflateEnd(&z));
        @memcpy(encoded[n..][0..4], "rest");

        var callbacks: Callbacks = .{ .gpa = gpa };
        var back = callbacks.stream();
        try testing.expectEqual(@as(c_int, 0), abi.inflateBackInit(&back, window_bits, &window, abi.zlibVersion(), @sizeOf(abi.Stream)));
        for ([_]usize{ 1, 7, 4096, n + 4 }) |cut| {
            var pipe: Pipe = .{ .in = encoded[0 .. n + 4], .cut = cut };
            defer pipe.out.deinit(gpa);
            // Its first bytes in the stream, the rest asked for.
            back.next_in = encoded.ptr;
            back.avail_in = 5;
            pipe.in = pipe.in[5..];
            try testing.expectEqual(@as(c_int, 1), abi.inflateBack(&back, Pipe.give, &pipe, Pipe.take, &pipe));
            try testing.expectEqualSlices(u8, in, pipe.out.items);
            // What follows the stream is not taken.
            try testing.expectEqual(@as(usize, 4), back.avail_in + pipe.in.len);
        }
        // Input that ends says so by no input left; output refused, by some pointer.
        var short: Pipe = .{ .in = encoded[0 .. n - 1], .cut = 1000 };
        defer short.out.deinit(gpa);
        back.next_in = null;
        try testing.expectEqual(@as(c_int, -5), abi.inflateBack(&back, Pipe.give, &short, Pipe.take, &short));
        try testing.expect(back.next_in == null);
        try testing.expect(std.mem.startsWith(u8, in, short.out.items));
        var full: Pipe = .{ .in = encoded[0..n], .cut = 1000, .room = 1 };
        defer full.out.deinit(gpa);
        back.next_in = null;
        try testing.expectEqual(@as(c_int, -5), abi.inflateBack(&back, Pipe.give, &full, Pipe.take, &full));
        try testing.expect(back.next_in != null);
        try testing.expectEqualSlices(u8, in[0 .. @as(usize, 1) << @intCast(window_bits)], full.out.items);
        // A block of the reserved type.
        var bad: Pipe = .{ .in = "\x07", .cut = 1 };
        back.next_in = null;
        try testing.expectEqual(@as(c_int, -3), abi.inflateBack(&back, Pipe.give, &bad, Pipe.take, &bad));
        try testing.expect(back.msg != null);
        // It is no stream for `inflate`.
        try testing.expectEqual(@as(c_int, -2), abi.inflate(&back, 0));
        try testing.expectEqual(@as(c_int, -2), abi.inflateEnd(&back));
        try testing.expectEqual(@as(c_int, 0), abi.inflateBackEnd(&back));
        try testing.expectEqual(callbacks.allocations, callbacks.frees);
        try testing.expectEqual(@as(c_int, -2), abi.inflateBackEnd(&back));
    }
    var z: abi.Stream = .{};
    const size = @sizeOf(abi.Stream);
    try testing.expectEqual(@as(c_int, -2), abi.inflateBackInit(&z, 7, &window, abi.zlibVersion(), size));
    try testing.expectEqual(@as(c_int, -2), abi.inflateBackInit(&z, 16, &window, abi.zlibVersion(), size));
    try testing.expectEqual(@as(c_int, -2), abi.inflateBackInit(&z, 15, null, abi.zlibVersion(), size));
    try testing.expectEqual(@as(c_int, -6), abi.inflateBackInit(&z, 15, &window, null, size));
}

const c_header = @import("zlib_h");

/// `Theirs`, a structure of the header, is `Ours` field for field.
fn expectSameLayout(comptime Ours: type, comptime Theirs: type) !void {
    const ours = @typeInfo(Ours).@"struct".field_names;
    const theirs = @typeInfo(Theirs).@"struct".field_names;
    try testing.expectEqual(ours.len, theirs.len);
    try testing.expectEqual(@sizeOf(Ours), @sizeOf(Theirs));
    inline for (ours, theirs) |a, b| try testing.expectEqual(@offsetOf(Ours, a), @offsetOf(Theirs, b));
}

/// The function the header declares as `name` takes and returns values as
/// long as `ours` does.
fn expectSameCall(comptime name: []const u8, comptime ours: anytype) !void {
    const a = @typeInfo(@TypeOf(ours)).@"fn";
    const b = @typeInfo(@TypeOf(@field(c_header, name))).@"fn";
    try testing.expectEqual(a.param_types.len, b.param_types.len);
    try testing.expectEqual(@sizeOf(a.return_type.?), @sizeOf(b.return_type.?));
    inline for (a.param_types, b.param_types) |x, y| try testing.expectEqual(@sizeOf(x.?), @sizeOf(y.?));
}

test "the C header declares what the library has" {
    try expectSameLayout(abi.Stream, c_header.z_stream);
    try expectSameLayout(abi.Header, c_header.gz_header);
    try testing.expectEqualStrings(std.mem.span(abi.zlibVersion()), c_header.ZLIB_VERSION);
    @setEvalBranchQuota(20_000);
    inline for (.{
        "zlibVersion",      "zlibCompileFlags",     "zError",               "deflate",          "deflateEnd",
        "deflateReset",     "deflateResetKeep",     "deflateCopy",          "deflateParams",    "deflateTune",
        "deflatePrime",     "deflatePending",       "deflateSetDictionary", "deflateSetHeader", "deflateGetDictionary",
        "deflateBound",     "inflate",              "inflateEnd",           "inflateReset",     "inflateReset2",
        "inflateResetKeep", "inflateCopy",          "inflatePrime",         "inflateMark",      "inflateSync",
        "inflateSyncPoint", "inflateSetDictionary", "inflateGetDictionary", "inflateGetHeader", "inflateValidate",
        "inflateUndermine", "inflateCodesUsed",     "inflateBack",          "inflateBackEnd",   "compress",
        "compress2",        "compressBound",        "uncompress",           "uncompress2",      "adler32",
        "crc32",
    }) |name| try expectSameCall(name, @field(abi, name));
    // Those the library exports under a name of its own.
    try expectSameCall("deflateInit_", abi.deflateInit);
    try expectSameCall("deflateInit2_", abi.deflateInit2);
    try expectSameCall("inflateInit_", abi.inflateInit);
    try expectSameCall("inflateInit2_", abi.inflateInit2);
    try expectSameCall("inflateBackInit_", abi.inflateBackInit);
    try expectSameCall("adler32_z", abi.adler32Z);
    try expectSameCall("crc32_z", abi.crc32Z);
    try expectSameCall("adler32_combine", abi.adler32Combine);
    try expectSameCall("adler32_combine64", abi.adler32Combine64);
    try expectSameCall("crc32_combine", abi.crc32Combine);
    try expectSameCall("crc32_combine64", abi.crc32Combine64);
    try expectSameCall("crc32_combine_gen", abi.crc32CombineGen);
    try expectSameCall("crc32_combine_gen64", abi.crc32CombineGen64);
    try expectSameCall("crc32_combine_op", abi.crc32CombineOp);
    try expectSameCall("get_crc_table", abi.getCrcTable);
}
