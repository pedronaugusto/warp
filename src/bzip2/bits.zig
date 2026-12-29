//! bzip2's bits, most significant first. Read: a 64-bit buffer whose valid
//! bits sit at the top, refilled eight bytes at a time while eight remain
//! and a byte at a time after. Written: into 32-bit words, a block at a
//! time, and the blocks joined into bytes where each one before ended.

const std = @import("std");

pub const NeedInput = error{NeedInput};

pub const Reader = struct {
    in: []const u8,
    /// The next byte to load.
    pos: usize = 0,
    /// Valid bits at the top; below them, bits of bytes not yet counted
    /// (each where its byte will be counted) or zeros.
    buf: u64 = 0,
    /// Valid bits.
    n: u32 = 0,
    /// The bit offset of `in[0]` in the whole input.
    base: u64 = 0,

    pub const Mark = struct { pos: usize, buf: u64, n: u32 };

    /// A reader of `in`, from bit `skip` of its first byte. With no bytes it
    /// is at that bit all the same.
    pub fn init(in: []const u8, base: u64, skip: u3) Reader {
        if (in.len == 0) return .{ .in = in, .base = base + skip };
        var r: Reader = .{ .in = in, .base = base };
        if (skip != 0) {
            r.buf = (@as(u64, in[0]) << 56) << skip;
            r.n = 8 - @as(u32, skip);
            r.pos = 1;
        }
        return r;
    }

    pub inline fn mark(r: *const Reader) Mark {
        return .{ .pos = r.pos, .buf = r.buf, .n = r.n };
    }

    pub inline fn restore(r: *Reader, m: Mark) void {
        r.pos = m.pos;
        r.buf = m.buf;
        r.n = m.n;
    }

    /// Bits consumed, from the start of the whole input.
    pub inline fn bitOffset(r: *const Reader) u64 {
        return r.base + 8 * @as(u64, r.pos) - r.n;
    }

    /// Bytes left to load: the fast loops run while there are this many.
    pub inline fn left(r: *const Reader) usize {
        return r.in.len - r.pos;
    }

    /// At least 56 valid bits, or every byte loaded.
    pub inline fn refill(r: *Reader) void {
        if (r.in.len - r.pos >= 8) {
            r.buf |= std.mem.readInt(u64, r.in[r.pos..][0..8], .big) >> @intCast(r.n);
            r.pos += (63 - r.n) >> 3;
            r.n |= 56;
            return;
        }
        while (r.n <= 56 and r.pos < r.in.len) : (r.pos += 1) {
            r.buf |= @as(u64, r.in[r.pos]) << @intCast(56 - r.n);
            r.n += 8;
        }
    }

    /// `k` (1-32) bits valid, or `NeedInput`.
    pub inline fn need(r: *Reader, k: u32) NeedInput!void {
        if (r.n < k) {
            r.refill();
            if (r.n < k) return error.NeedInput;
        }
    }

    /// The next `k` (1-32) bits; valid ones only after `need(k)`.
    pub inline fn peek(r: *const Reader, k: u32) u32 {
        return @intCast(r.buf >> @intCast(64 - k));
    }

    pub inline fn drop(r: *Reader, k: u32) void {
        r.buf <<= @intCast(k);
        r.n -= k;
    }

    /// The next `k` (1-32) bits.
    pub inline fn bits(r: *Reader, k: u32) NeedInput!u32 {
        try r.need(k);
        const v = r.peek(k);
        r.drop(k);
        return v;
    }

    /// The bits to the next byte boundary.
    pub inline fn alignByte(r: *Reader) void {
        r.drop(r.n & 7);
    }
};

/// Bits written into words, the first at the top of the first. The owner
/// gives as many words as it writes.
pub const Writer = struct {
    words: []u32,
    /// Words written.
    at: usize = 0,
    /// The bits after them, the last at the bottom; above them, bits
    /// written already.
    buf: u64 = 0,
    /// How many: fewer than 32.
    n: u32 = 0,

    /// A writer going on after `words`' first `count` bits.
    pub fn resumed(words: []u32, count: u64) Writer {
        const at: usize = @intCast(count / 32);
        const n: u32 = @intCast(count % 32);
        return .{ .words = words, .at = at, .n = n, .buf = if (n == 0) 0 else words[at] >> @intCast(32 - n) };
    }

    /// The `k` (0-32) bits of `v`, which has no others.
    pub inline fn put(w: *Writer, k: u32, v: u32) void {
        w.buf = (w.buf << @intCast(k)) | v;
        w.n += k;
        if (w.n < 32) return;
        w.n -= 32;
        w.words[w.at] = @truncate(w.buf >> @intCast(w.n));
        w.at += 1;
    }

    /// The bits written, the last word's rest zeros. What follows is a
    /// writer's `resumed` here.
    pub fn end(w: *Writer) u64 {
        if (w.n != 0) w.words[w.at] = @truncate(w.buf << @intCast(32 - w.n));
        return 32 * @as(u64, w.at) + w.n;
    }
};

/// Strings of bits joined into bytes, each from the bit where the one
/// before it ended.
pub const Joiner = struct {
    out: []u8,
    /// Bytes written.
    pos: usize = 0,
    /// The bits after them, the last at the bottom.
    held: u64 = 0,
    /// How many: fewer than 8.
    n: u32 = 0,

    /// The first `count` bits of `words`; nothing of them where `out` has
    /// no room for all, the last byte's padding included.
    pub fn append(j: *Joiner, words: []const u32, count: u64) error{OutputTooSmall}!void {
        if ((j.n + count + 7) / 8 > j.out.len - j.pos) return error.OutputTooSmall;
        const whole: usize = @intCast(count / 32);
        for (words[0..whole]) |w| {
            j.held = (j.held << 32) | w;
            std.mem.writeInt(u32, j.out[j.pos..][0..4], @truncate(j.held >> @intCast(j.n)), .big);
            j.pos += 4;
        }
        const rest: u32 = @intCast(count % 32);
        if (rest == 0) return;
        j.held = (j.held << @intCast(rest)) | (words[whole] >> @intCast(32 - rest));
        j.n += rest;
        while (j.n >= 8) {
            j.n -= 8;
            j.out[j.pos] = @truncate(j.held >> @intCast(j.n));
            j.pos += 1;
        }
    }

    /// The bytes written, the last one's rest zeros.
    pub fn finish(j: *Joiner) usize {
        if (j.n != 0) {
            // `append` left room for this byte.
            j.out[j.pos] = @truncate(j.held << @intCast(8 - j.n));
            j.pos += 1;
            j.n = 0;
        }
        return j.pos;
    }
};

test "bits come most significant first, across refills and from a bit inside the first byte" {
    const in = [_]u8{ 0b1011_0010, 0xff, 0x00, 0x5a, 1, 2, 3, 4, 5, 6, 7, 8 };
    var r: Reader = .{ .in = &in };
    try std.testing.expectEqual(@as(u32, 0b101), try r.bits(3));
    try std.testing.expectEqual(@as(u32, 0b1_0010_1111), try r.bits(9));
    try std.testing.expectEqual(@as(u32, 0xf00), try r.bits(12));
    try std.testing.expectEqual(@as(u64, 24), r.bitOffset());
    var s: Reader = .init(&in, 0, 3);
    try std.testing.expectEqual(@as(u32, 0b10010), try s.bits(5));
    try std.testing.expectEqual(@as(u64, 8), s.bitOffset());
    const none: Reader = .init(&.{}, 16, 3);
    try std.testing.expectEqual(@as(u64, 19), none.bitOffset());
    var t: Reader = .{ .in = in[0..2] };
    try std.testing.expectError(error.NeedInput, t.bits(17));
}

test "bits written into words and joined at any bit read back in order" {
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    var lens: [300]u32 = undefined;
    var values: [300]u32 = undefined;
    var out: [1300]u8 = undefined;
    for (0..20) |_| {
        var j: Joiner = .{ .out = &out };
        for (0..3) |part| {
            var words: [101]u32 = undefined;
            var w: Writer = .{ .words = &words };
            for (part * 100..(part + 1) * 100) |i| {
                lens[i] = random.uintAtMost(u32, 32);
                values[i] = @truncate(random.int(u32) & ((@as(u64, 1) << @intCast(lens[i])) - 1));
                w.put(lens[i], values[i]);
            }
            try j.append(&words, w.end());
        }
        var r: Reader = .{ .in = out[0..j.finish()] };
        for (lens, values) |len, v| if (len != 0) try std.testing.expectEqual(v, try r.bits(len));
        // Only the padding is left.
        try std.testing.expect(r.left() == 0 and r.n < 8);
        try std.testing.expectEqual(@as(u32, 0), r.peek(8));
    }
}

test "a string of bits longer than the room is refused before any of it is written" {
    var out: [5]u8 = @splat(0xaa);
    var j: Joiner = .{ .out = &out };
    try j.append(&.{0xc000_0000}, 3);
    try std.testing.expectError(error.OutputTooSmall, j.append(&.{ 1, 2 }, 38));
    try std.testing.expectEqual(@as([5]u8, @splat(0xaa)), out);
    try j.append(&.{ 0xffff_ffff, 0xffff_ffff }, 37);
    try std.testing.expectEqual(@as(usize, 5), j.finish());
    try std.testing.expectEqualSlices(u8, &.{ 0xdf, 0xff, 0xff, 0xff, 0xff }, &out);
}
