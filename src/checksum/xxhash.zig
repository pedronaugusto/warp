//! XXH32 and XXH64 (the xxHash specification): the checksums of LZ4's and
//! zstd's frames. Four lanes each take a word of every stripe; the lanes, the
//! length and the bytes after the last whole stripe make the value. The length
//! is counted in 64 bits on every target, so a stream may be of any length.

const std = @import("std");
const rotl = std.math.rotl;

/// A running XXH32, LZ4's checksum of descriptors, blocks and contents.
pub const XxHash32 = Hasher(Xxh32);

/// A running XXH64, whose low 32 bits are zstd's checksum of a content.
pub const XxHash64 = Hasher(Xxh64);

/// What the two share: the lanes, the stripe a call leaves short, the count.
fn Hasher(comptime Algorithm: type) type {
    return struct {
        const Self = @This();
        const Word = Algorithm.Word;
        const primes = Algorithm.primes;

        /// The bytes of a stripe, a word for each lane.
        pub const stripe_len = 4 * @sizeOf(Word);

        seed: Word,
        lanes: [4]Word,
        /// The last `count % stripe_len` bytes given: a stripe not yet whole.
        partial: [stripe_len]u8 = undefined,
        /// Every byte given so far.
        count: u64 = 0,

        pub fn init(seed: Word) Self {
            return .{ .seed = seed, .lanes = begin(seed) };
        }

        pub fn update(h: *Self, bytes: []const u8) void {
            const held = h.partialLen();
            h.count +%= bytes.len;
            var rest = bytes;
            if (held != 0) {
                const n = @min(rest.len, stripe_len - held);
                @memcpy(h.partial[held..][0..n], rest[0..n]);
                if (held + n < stripe_len) return;
                _ = stripes(&h.lanes, &h.partial, 1);
                rest = rest[n..];
            }
            rest = stripes(&h.lanes, rest, 32);
            @memcpy(h.partial[0..rest.len], rest);
        }

        /// The value of what was given so far; more may follow.
        pub fn final(h: *const Self) Word {
            return finish(h.seed, h.lanes, h.count, h.partial[0..h.partialLen()]);
        }

        /// The value of `bytes`.
        pub fn hash(seed: Word, bytes: []const u8) Word {
            var lanes = begin(seed);
            const rest = stripes(&lanes, bytes, 1);
            return finish(seed, lanes, bytes.len, rest);
        }

        fn partialLen(h: *const Self) usize {
            return @intCast(h.count % stripe_len); // safe: under stripe_len
        }

        fn begin(seed: Word) [4]Word {
            return .{ seed +% primes[0] +% primes[1], seed +% primes[1], seed, seed -% primes[0] };
        }

        /// Every whole stripe of `bytes` taken into `lanes`, `unroll` a step
        /// while there are as many; what is left of `bytes`.
        fn stripes(lanes: *[4]Word, bytes: []const u8, comptime unroll: usize) []const u8 {
            // In registers: `bytes` could lie over `lanes`, for all the compiler knows.
            var l = lanes.*;
            var rest = bytes;
            if (unroll > 1) {
                while (rest.len >= unroll * stripe_len) : (rest = rest[unroll * stripe_len ..]) {
                    inline for (0..unroll) |i| stripe(&l, rest[i * stripe_len ..][0..stripe_len]);
                }
            }
            while (rest.len >= stripe_len) : (rest = rest[stripe_len..]) stripe(&l, rest[0..stripe_len]);
            lanes.* = l;
            return rest;
        }

        inline fn stripe(lanes: *[4]Word, bytes: *const [stripe_len]u8) void {
            inline for (lanes, 0..) |*lane, i| {
                lane.* = Algorithm.round(lane.*, std.mem.readInt(Word, bytes[i * @sizeOf(Word) ..][0..@sizeOf(Word)], .little));
            }
        }

        /// The value of `count` bytes: `lanes` after their whole stripes, and
        /// `rest`, the bytes past those.
        fn finish(seed: Word, lanes: [4]Word, count: u64, rest: []const u8) Word {
            const joined = if (count < stripe_len) seed +% primes[4] else Algorithm.merge(lanes);
            // The length counts modulo the word.
            return Algorithm.finish(joined +% @as(Word, @truncate(count)), rest);
        }
    };
}

const Xxh32 = struct {
    const Word = u32;
    const primes: [5]u32 = .{ 0x9e3779b1, 0x85ebca77, 0xc2b2ae3d, 0x27d4eb2f, 0x165667b1 };

    inline fn round(lane: u32, word: u32) u32 {
        return rotl(u32, lane +% (word *% primes[1]), 13) *% primes[0];
    }

    fn merge(lanes: [4]u32) u32 {
        return rotl(u32, lanes[0], 1) +% rotl(u32, lanes[1], 7) +% rotl(u32, lanes[2], 12) +% rotl(u32, lanes[3], 18);
    }

    fn finish(joined: u32, bytes: []const u8) u32 {
        var h = joined;
        var rest = bytes;
        while (rest.len >= 4) : (rest = rest[4..]) {
            h = rotl(u32, h +% (std.mem.readInt(u32, rest[0..4], .little) *% primes[2]), 17) *% primes[3];
        }
        for (rest) |b| h = rotl(u32, h +% (@as(u32, b) *% primes[4]), 11) *% primes[0];
        h = (h ^ (h >> 15)) *% primes[1];
        h = (h ^ (h >> 13)) *% primes[2];
        return h ^ (h >> 16);
    }
};

const Xxh64 = struct {
    const Word = u64;
    const primes: [5]u64 = .{ 0x9e3779b185ebca87, 0xc2b2ae3d27d4eb4f, 0x165667b19e3779f9, 0x85ebca77c2b2ae63, 0x27d4eb2f165667c5 };

    inline fn round(lane: u64, word: u64) u64 {
        return rotl(u64, lane +% (word *% primes[1]), 31) *% primes[0];
    }

    fn merge(lanes: [4]u64) u64 {
        var h = rotl(u64, lanes[0], 1) +% rotl(u64, lanes[1], 7) +% rotl(u64, lanes[2], 12) +% rotl(u64, lanes[3], 18);
        inline for (lanes) |lane| h = ((h ^ round(0, lane)) *% primes[0]) +% primes[3];
        return h;
    }

    fn finish(joined: u64, bytes: []const u8) u64 {
        var h = joined;
        var rest = bytes;
        while (rest.len >= 8) : (rest = rest[8..]) {
            h = (rotl(u64, h ^ round(0, std.mem.readInt(u64, rest[0..8], .little)), 27) *% primes[0]) +% primes[3];
        }
        if (rest.len >= 4) {
            h = (rotl(u64, h ^ (std.mem.readInt(u32, rest[0..4], .little) *% primes[0]), 23) *% primes[1]) +% primes[2];
            rest = rest[4..];
        }
        for (rest) |b| h = rotl(u64, h ^ (@as(u64, b) *% primes[4]), 11) *% primes[0];
        h = (h ^ (h >> 33)) *% primes[1];
        h = (h ^ (h >> 29)) *% primes[2];
        return h ^ (h >> 32);
    }
};

const testing = std.testing;

/// The specification's steps one by one, of `bytes` after `before` others that
/// left the lanes as they started; `before` is whole stripes.
fn reference(comptime Word: type, seed: Word, before: u64, bytes: []const u8) Word {
    // The primes in decimal, as the specification also gives them.
    const p: [5]Word = if (Word == u32)
        .{ 2654435761, 2246822519, 3266489917, 668265263, 374761393 }
    else
        .{ 11400714785074694791, 14029467366897019727, 1609587929392839161, 9650029242287828579, 2870177450012600261 };
    const spin = if (Word == u32) 13 else 31;
    const total = before + bytes.len;
    var rest = bytes;
    var lanes: [4]Word = .{ seed +% p[0] +% p[1], seed +% p[1], seed, seed -% p[0] };
    while (rest.len >= 4 * @sizeOf(Word)) {
        for (&lanes) |*lane| lane.* = turned(Word, lane.* +% taken(Word, &rest) *% p[1], spin) *% p[0];
    }
    var h = seed +% p[4];
    if (total >= 4 * @sizeOf(Word)) {
        h = turned(Word, lanes[0], 1) +% turned(Word, lanes[1], 7) +% turned(Word, lanes[2], 12) +% turned(Word, lanes[3], 18);
        if (Word == u64) for (lanes) |lane| {
            h ^= turned(Word, lane *% p[1], spin) *% p[0];
            h = (h *% p[0]) +% p[3];
        };
    }
    h +%= @truncate(total);
    if (Word == u32) {
        while (rest.len >= 4) h = turned(Word, h +% taken(u32, &rest) *% p[2], 17) *% p[3];
        while (rest.len != 0) h = turned(Word, h +% @as(Word, taken(u8, &rest)) *% p[4], 11) *% p[0];
    } else {
        while (rest.len >= 8) {
            h ^= turned(Word, taken(u64, &rest) *% p[1], spin) *% p[0];
            h = (turned(Word, h, 27) *% p[0]) +% p[3];
        }
        if (rest.len >= 4) {
            h ^= @as(Word, taken(u32, &rest)) *% p[0];
            h = (turned(Word, h, 23) *% p[1]) +% p[2];
        }
        while (rest.len != 0) h = turned(Word, h ^ (@as(Word, taken(u8, &rest)) *% p[4]), 11) *% p[0];
    }
    h ^= h >> if (Word == u32) 15 else 33;
    h *%= p[1];
    h ^= h >> if (Word == u32) 13 else 29;
    h *%= p[2];
    return h ^ (h >> if (Word == u32) 16 else 32);
}

/// `x` turned left by `n` bits.
fn turned(comptime Word: type, x: Word, comptime n: comptime_int) Word {
    return (x << n) | (x >> (@bitSizeOf(Word) - n));
}

/// The first `Int` of `rest`, the least significant byte first, taken off it.
fn taken(comptime Int: type, rest: *[]const u8) Int {
    var value: Int = 0;
    var i: usize = @sizeOf(Int);
    while (i != 0) {
        i -= 1;
        value = if (Int == u8) rest.*[i] else (value << 8) | rest.*[i];
    }
    rest.* = rest.*[@sizeOf(Int)..];
    return value;
}

fn testBytes(buf: []u8) void {
    for (buf, 0..) |*b, i| b.* = @truncate((i *% 2654435761) >> 7);
}

test "XXH32 and XXH64 are xxHash's: known values" {
    const known = [_]struct { []const u8, u32, u64 }{
        .{ "", 0x02cc5d05, 0xef46db3751d8e999 },
        .{ "a", 0x550d7456, 0xd24ec4f1a98c6e5b },
        .{ "abc", 0x32d153ff, 0x44bc2cf5ad770999 },
        .{ "message digest", 0x7c948494, 0x066ed728fceeb3be },
        .{ "abcdefghijklmnopqrstuvwxyz", 0x63a14d5f, 0xcfe1f278fa89835c },
        .{ "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", 0x9c285e64, 0xaaa46907d3047814 },
        .{ "12345678901234567890123456789012345678901234567890123456789012345678901234567890", 0x9c05f475, 0xe04a477f19ee145d },
    };
    for (known) |k| {
        try testing.expectEqual(k[1], XxHash32.hash(0, k[0]));
        try testing.expectEqual(k[2], XxHash64.hash(0, k[0]));
        try testing.expectEqual(k[1], reference(u32, 0, 0, k[0]));
        try testing.expectEqual(k[2], reference(u64, 0, 0, k[0]));
    }
}

test "XXH32 and XXH64 are the specification's, and std's, at every length through five stripes, split at every byte" {
    var buf: [5 * 32 + 1]u8 = undefined;
    testBytes(&buf);
    inline for (.{ .{ u32, XxHash32, std.hash.XxHash32 }, .{ u64, XxHash64, std.hash.XxHash64 } }) |kind| {
        const Word = kind[0];
        const Ours = kind[1];
        const Theirs = kind[2];
        for ([_]Word{ 0, 0x9e37_79b1 }) |seed| {
            var want: [buf.len + 1]Word = undefined;
            for (&want, 0..) |*w, len| {
                w.* = reference(Word, seed, 0, buf[0..len]);
                try testing.expectEqual(w.*, Ours.hash(seed, buf[0..len]));
                try testing.expectEqual(w.*, Theirs.hash(seed, buf[0..len]));
            }
            for (want, 0..) |whole, len| for (0..len + 1) |cut| {
                var h: Ours = .init(seed);
                h.update(buf[0..cut]);
                try testing.expectEqual(want[cut], h.final());
                h.update(buf[cut..len]);
                try testing.expectEqual(whole, h.final());
            };
        }
    }
}

test "XXH32 and XXH64 are the specification's on either side of an unrolled step, whatever was held before it" {
    var buf: [3 * 1024 + 40]u8 = undefined;
    testBytes(&buf);
    inline for (.{ .{ u32, XxHash32 }, .{ u64, XxHash64 } }) |kind| {
        const Word = kind[0];
        const Ours = kind[1];
        for ([_]usize{ 511, 512, 513, 527, 528, 1023, 1024, 1025, 1055, 1056, 2048, 3 * 1024 + 40 }) |len| {
            const want = reference(Word, 7, 0, buf[0..len]);
            try testing.expectEqual(want, Ours.hash(7, buf[0..len]));
            for (0..40) |cut| {
                var h: Ours = .init(7);
                h.update(buf[0..cut]);
                h.update(buf[cut..len]);
                try testing.expectEqual(want, h.final());
            }
        }
    }
}

test "XXH32 and XXH64 count past 4 GiB" {
    var buf: [3 * 32]u8 = undefined;
    testBytes(&buf);
    inline for (.{ .{ u32, XxHash32 }, .{ u64, XxHash64 } }) |kind| {
        const Word = kind[0];
        const Ours = kind[1];
        const edge: u64 = 1 << 32;
        // The count alone is set forward: the lanes are those of a start.
        for ([_]u64{ edge - 2 * Ours.stripe_len, edge - Ours.stripe_len, edge, 5 * edge }) |before| {
            for (0..buf.len + 1) |len| {
                var h: Ours = .init(3);
                h.count = before;
                h.update(buf[0 .. len / 2]);
                h.update(buf[len / 2 .. len]);
                try testing.expectEqual(before + len, h.count);
                try testing.expectEqual(reference(Word, 3, before, buf[0..len]), h.final());
            }
        }
    }
}
