//! What every matchfinder shares: the window, the bytes searched, match
//! lengths, hashing, and moving stored positions.
//!
//! Positions count from the input's first byte; a dictionary's bytes come
//! before it, at negative positions. Tables hold positions as offsets from
//! a base that moves a window at a time (every entry moved with it,
//! saturating at "none"): 16 bits over DEFLATE's 32 KiB, which halves their
//! cache footprint against 32-bit positions, and 32 over a larger window
//! (GDeflate's 64 KiB).

const std = @import("std");
const builtin = @import("builtin");

/// Test builds only: what the finders have cost on this thread.
pub const testing = if (builtin.is_test) struct {
    /// The bytes of tables cleared whole.
    pub threadlocal var cleared: usize = 0;
    /// Loads put together from single bytes.
    pub threadlocal var split_loads: usize = 0;
    /// The compares match lengths took, of eight bytes or one.
    pub threadlocal var compares: usize = 0;
} else struct {};

/// DEFLATE's window.
pub const window = 32768;
pub const min_match = 3;
pub const max_match = 258;

/// A match: its length (3-258) and distance.
pub const Match = struct { length: u16, offset: u16 };

/// A match over a window past 64 KiB (LZMA's): its distance in 32 bits.
pub const WideMatch = struct { length: u16, offset: u32 };

/// The match a finder over a window of `window_` bytes gives.
pub fn MatchFor(comptime window_: u32) type {
    return if (window_ <= 65536) Match else WideMatch;
}

/// The most matches one search finds: one per length.
pub const max_matches = max_match - min_match + 1;

/// A stored position over a window of `window_` bytes.
pub fn Position(comptime window_: u32) type {
    return if (window_ <= 32768) i16 else i32;
}

/// The empty entry: older than anything in the window.
pub fn none(comptime P: type) P {
    return std.math.minInt(P);
}

/// A table's `entries` all `empty`.
pub fn clear(comptime Entry: type, entries: []Entry, empty: Entry) void {
    if (builtin.is_test) testing.cleared += entries.len * @sizeOf(Entry);
    @memset(entries, empty);
}

/// Whether to take `positions` out of tables hashed by `bits` one by one,
/// each found by its hash, sooner than clear them whole: far fewer than the
/// table's entries, as clearing stores many of those at once.
pub fn fewIn(positions: usize, bits: u5) bool {
    return positions <= (@as(usize, 1) << bits) / 32;
}

/// What a matchfinder searches: the input, and the last bytes of a
/// dictionary before it.
pub const History = struct {
    in: []const u8,
    /// At most `window` bytes, ending just before `in`.
    dict: []const u8 = &.{},

    /// The byte at `p`, which may be in the dictionary.
    pub inline fn at(h: History, p: isize) u8 {
        return if (p >= 0) h.in[@intCast(p)] else h.dict[@intCast(@as(isize, @intCast(h.dict.len)) + p)];
    }

    /// Four bytes from `p` (`p + 4 <= in.len`), little-endian.
    pub inline fn load32(h: History, p: isize) u32 {
        if (p >= 0) return std.mem.readInt(u32, h.in[@intCast(p)..][0..4], .little);
        return h.load32Before(p);
    }

    /// Four bytes that start in the dictionary: at once, but for the three
    /// positions whose bytes run on into the input.
    fn load32Before(h: History, p: isize) u32 {
        const tail = h.from(p);
        if (tail.len >= 4) return std.mem.readInt(u32, tail[0..4], .little);
        if (builtin.is_test) testing.split_loads += 1;
        var v: u32 = 0;
        for (0..4) |i| v |= @as(u32, h.at(p + @as(isize, @intCast(i)))) << @intCast(8 * i);
        return v;
    }

    /// What follows from `p` in the dictionary, for a position in it, or in
    /// the input.
    inline fn from(h: History, p: isize) []const u8 {
        return if (p >= 0) h.in[@intCast(p)..] else h.dict[@intCast(@as(isize, @intCast(h.dict.len)) + p)..];
    }

    /// Three bytes from `p` (`p + 3 <= in.len`), little-endian, in the
    /// low bits.
    pub inline fn load24(h: History, p: isize) u32 {
        const i: usize = @intCast(p);
        return @as(u32, h.in[i]) | (@as(u32, h.in[i + 1]) << 8) | (@as(u32, h.in[i + 2]) << 16);
    }

    /// `load32`, straight from the input when there is no dictionary.
    pub inline fn load32Of(h: History, comptime dictionary: bool, p: isize) u32 {
        if (!dictionary) return std.mem.readInt(u32, h.in[@intCast(p)..][0..4], .little);
        return h.load32(p);
    }

    /// `matchLength`, straight from the input when there is no dictionary.
    pub inline fn matchLengthOf(h: History, comptime dictionary: bool, cand: isize, p: isize, start: u32, max: u32) u32 {
        if (!dictionary) return matchLengthIn(h.in, @intCast(cand), @intCast(p), start, max);
        return h.matchLength(cand, p, start, max);
    }

    /// The length of the match between `cand` and `p` (`cand < p`), from
    /// `start` bytes already known equal, up to `max`.
    pub inline fn matchLength(h: History, cand: isize, p: isize, start: u32, max: u32) u32 {
        if (cand >= 0) return matchLengthIn(h.in, @intCast(cand), @intCast(p), start, max);
        return h.matchLengthBefore(cand, p, start, max);
    }

    /// A match that starts in the dictionary, possibly running into the
    /// input: as far as neither side crosses from one to the other, then on
    /// from there, which each side does once at most.
    fn matchLengthBefore(h: History, cand: isize, p: isize, start: u32, max: u32) u32 {
        var len = start;
        while (len < max) {
            const a = h.from(cand + offset(len));
            const b = h.from(p + offset(len));
            const n = @min(a.len, b.len, max - len);
            const same = equalPrefix(a[0..n], b[0..n]);
            len += @intCast(same);
            if (same < n) break;
        }
        return len;
    }
};

/// How many bytes `a` and `b`, of one length, share from their start: eight
/// bytes a compare.
fn equalPrefix(a: []const u8, b: []const u8) usize {
    var n: usize = 0;
    while (a.len - n >= 8) : (n += 8) {
        if (builtin.is_test) testing.compares += 1;
        const x = std.mem.readInt(u64, a[n..][0..8], .little) ^ std.mem.readInt(u64, b[n..][0..8], .little);
        if (x != 0) return n + @ctz(x) / 8;
    }
    while (n < a.len and a[n] == b[n]) : (n += 1) {
        if (builtin.is_test) testing.compares += 1;
    }
    return n;
}

/// The length of the match between `in[a..]` and `in[b..]` (`a < b`), from
/// `start` equal bytes, at most `max` (`b + max <= in.len`): eight bytes a
/// compare, the first difference found from the exclusive or.
pub inline fn matchLengthIn(in: []const u8, a: usize, b: usize, start: u32, max: u32) u32 {
    var len = start;
    while (len + 8 <= max) {
        const x = std.mem.readInt(u64, in[a + len ..][0..8], .little) ^ std.mem.readInt(u64, in[b + len ..][0..8], .little);
        if (x != 0) return len + @ctz(x) / 8;
        len += 8;
    }
    while (len < max and in[a + len] == in[b + len]) len += 1;
    return len;
}

/// A length as a position offset: lengths are u32, positions isize, which
/// on a 32-bit target is not wider.
pub inline fn offset(n: u32) isize {
    return @intCast(n);
}

/// Multiplicative hashing: the top `bits` bits of the product.
pub inline fn hash(word: u32, bits: u5) u32 {
    return (word *% 0x1e35a7bd) >> @intCast(@as(u6, 32) - bits);
}

/// liblzma's hashes of a position's first bytes (`word`, little-endian),
/// from the CRC-32 table: of two bytes into 1024 entries and of three into
/// 65536, each exact for a given first byte, and of four into `mask + 1`.
/// LZMA's finders use them, so they meet the candidates liblzma's meet.
pub const LzmaHashes = struct {
    two: u32,
    three: u32,
    four: u32,

    pub inline fn of(word: u32, mask: u32) LzmaHashes {
        const t = crc_table[word & 0xff] ^ ((word >> 8) & 0xff);
        const t3 = t ^ (((word >> 16) & 0xff) << 8);
        return .{ .two = t & 0x3ff, .three = t3 & 0xffff, .four = (t3 ^ (crc_table[word >> 24] << 5)) & mask };
    }

    /// The hash of three bytes into `mask + 1` (liblzma's hc3 chains).
    pub inline fn threeOf(word: u32, mask: u32) u32 {
        return (crc_table[word & 0xff] ^ ((word >> 8) & 0xff) ^ (((word >> 16) & 0xff) << 8)) & mask;
    }
};

const crc_table: [256]u32 = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| {
        var r: u32 = i;
        for (0..8) |_| r = if (r & 1 != 0) (r >> 1) ^ 0xedb8_8320 else r >> 1;
        e.* = r;
    }
    break :blk t;
};

/// Every entry moved back `window_` positions, saturating at `none`.
pub fn rebase(comptime window_: u32, table: []Position(window_)) void {
    const P = Position(window_);
    const lanes = 16;
    const Pxn = @Vector(lanes, P);
    // In two steps: `window_ - 1` and one, each a value of the entry type.
    const shift: Pxn = @splat(window_ - 1);
    var i: usize = 0;
    // `-|` saturates; an entry at `none` + anything stays `none`.
    while (i + lanes <= table.len) : (i += lanes) {
        const v: Pxn = table[i..][0..lanes].*;
        table[i..][0..lanes].* = (v -| shift) -| @as(Pxn, @splat(1));
    }
    for (table[i..]) |*e| e.* = (e.* -| @as(P, window_ - 1)) -| 1;
}

/// `rebase` over a table of pairs: both entries of each.
pub fn rebasePairs(comptime window_: u32, table: [][2]Position(window_)) void {
    const P = Position(window_);
    for (table) |*pair| {
        for (pair) |*e| e.* = (e.* -| @as(P, window_ - 1)) -| 1;
    }
}

test "match lengths: across eight-byte steps, at the limit, and into the input from a dictionary" {
    const in = "abcdefghij-abcdefghij-abcdefghijX";
    try std.testing.expectEqual(@as(u32, 21), matchLengthIn(in, 0, 11, 0, 22));
    try std.testing.expectEqual(@as(u32, 20), matchLengthIn(in, 0, 11, 0, 20));
    try std.testing.expectEqual(@as(u32, 10), matchLengthIn(in, 0, 22, 3, 11));
    const h: History = .{ .in = "xyzxyz-tail", .dict = "abcxyz" };
    // At -3 the dictionary holds "xyz", then the input continues "xyz-".
    try std.testing.expectEqual(@as(u32, 6), h.matchLength(-3, 0, 0, 11));
    try std.testing.expectEqual(@as(u32, 'c'), h.at(-4));
    try std.testing.expectEqual(std.mem.readInt(u32, "bcxy", .little), h.load32(-5));
}

test "a dictionary's words and match lengths are those of one buffer that holds both" {
    // Few different bytes, so that matches run on, across the input's start too.
    var both: [96]u8 = undefined;
    for (&both, 0..) |*b, i| b.* = if (i % 29 == 28) 'x' else "abab"[i % 4];
    const dict_len = 48;
    const h: History = .{ .in = both[dict_len..], .dict = both[0..dict_len] };
    for (0..both.len - 1) |a| for (a + 1..both.len) |b| {
        const cand = @as(isize, @intCast(a)) - dict_len;
        const p = @as(isize, @intCast(b)) - dict_len;
        if (a + 4 <= both.len) try std.testing.expectEqual(std.mem.readInt(u32, both[a..][0..4], .little), h.load32(cand));
        const max: u32 = @intCast(both.len - b);
        const whole = matchLengthIn(&both, a, b, 0, max);
        for ([_]u32{ 0, 1, 4 }) |start| if (start <= whole) {
            for ([_]u32{ start, @max(start, max / 2), max }) |most| {
                try std.testing.expectEqual(@min(whole, most), h.matchLength(cand, p, start, most));
            }
        };
    };
}

test "a longest match in a dictionary takes a compare for eight bytes" {
    const run: [600]u8 = @splat('z');
    const h: History = .{ .in = run[0..300], .dict = &run };
    // In the dictionary, up to its end, and across it.
    for ([_]isize{ -600, -258, -100 }) |cand| {
        testing.compares = 0;
        try std.testing.expectEqual(@as(u32, max_match), h.matchLength(cand, 0, 0, max_match));
        // Fewer than eight bytes are left on each side of the crossing.
        try std.testing.expect(testing.compares <= max_match / 8 + 2 * 7);
    }
}

test "rebase moves entries back a window, and old ones become none" {
    const n = none(i16);
    var t = [_]i16{ n, -1, 0, 1, 32767, -32767, 100, 30000, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 };
    rebase(window, &t);
    const want = [_]i16{ n, n, n, -32767, -1, n, -32668, -2768, -32763, -32762, -32761, -32760, -32759, -32758, -32757, -32756, -32755, -32754 };
    try std.testing.expectEqualSlices(i16, &want, &t);
    // Over 64 KiB, in 32 bits.
    const n32 = none(i32);
    var w = [_]i32{ n32, -1, 0, 1, 65535, 65536, 100_000 };
    rebase(65536, &w);
    try std.testing.expectEqualSlices(i32, &.{ n32, -65537, -65536, -65535, -1, 0, 34464 }, &w);
}
