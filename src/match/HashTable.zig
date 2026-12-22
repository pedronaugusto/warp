//! A hash table of two-entry buckets (level 1): the two latest positions
//! for each hash of four bytes, and nothing older. It finds no match of
//! three bytes: for the fastest level they cost a table, a lookup at every
//! position that has no longer match, and little output (0.45% of
//! Silesia's), and the level is for speed.

const std = @import("std");
const aegis = @import("aegis");
const match = @import("history.zig");

/// The table over a window of `window` bytes.
pub fn HashTableFor(comptime window: u32) type {
    return struct {
        const HashTable = @This();
        const Pos = match.Position(window);
        const none = match.none(Pos);

        pub const bucket = 2;

        /// Private: the latest positions per four-byte hash, newest first.
        table: [][bucket]Pos,
        /// Private: the table's size in use, in bits.
        bits: u5 = 0,
        /// Private: positions are stored relative to this.
        base: isize = 0,
        /// Private: the farthest a match reaches back.
        window: u32 = window,

        /// The table, as a part of one block (`aegis.parts`), which the
        /// engine that searches with it nests in its own.
        /// It starts on a cache line.
        pub const Parts = struct { table: []align(64) [bucket]Pos };

        /// A table of `bits`.
        pub fn counts(bits: u5) aegis.parts.Counts(Parts) {
            return .{ .table = @as(usize, 1) << bits };
        }

        /// The table over its part, placed.
        pub fn fromParts(p: Parts) HashTable {
            return .{ .table = p.table };
        }

        pub fn reset(ht: *HashTable, first: isize, bits: u5) void {
            aegis.assert.invariant(first >= -@as(isize, window), "first >= -@as(isize, window)");
            ht.bits = bits;
            ht.forget();
            ht.restart(first);
        }

        /// As `reset`, for a table that holds no position.
        pub fn restart(ht: *HashTable, first: isize) void {
            ht.base = @divFloor(first, @as(isize, window)) * @as(isize, window);
        }

        /// Moved back `n` positions: the buffer the positions index slid by `n`.
        pub fn slide(ht: *HashTable, n: usize) void {
            ht.base -= @intCast(n);
        }

        /// Forget every position: a later match reaches none before this.
        pub fn forget(ht: *HashTable) void {
            match.clear([bucket]Pos, ht.table[0 .. @as(usize, 1) << ht.bits], .{ none, none });
        }

        /// As `forget`, for a table that holds only positions of `bytes`,
        /// where they are few; whether they were.
        pub fn takeOut(ht: *HashTable, bytes: []const u8) bool {
            if (!match.fewIn(bytes.len, ht.bits)) return false;
            var at: usize = 0;
            while (at + 4 <= bytes.len) : (at += 1) {
                const word = std.mem.readInt(u32, bytes[at..][0..4], .little);
                ht.table[match.hash(word, ht.bits)] = .{ none, none };
            }
            return true;
        }

        inline fn advance(ht: *HashTable, p: isize) void {
            if (p - ht.base >= window) {
                @branchHint(.unlikely);
                const n = @as(usize, 1) << ht.bits;
                match.rebasePairs(window, ht.table[0..n]);
                ht.base += window;
            }
        }

        /// The longer of the matches at the two positions with `p`'s hash, if
        /// either is four bytes or more; at most `max_len` (`max_len >= 5`).
        /// Inserts `p`. Returns the length (0 for none) and sets `distance`.
        pub inline fn longestMatch(ht: *HashTable, comptime dictionary: bool, comptime full_window: bool, h: match.History, p: isize, max_len: u32, distance: *u32) u32 {
            ht.advance(p);
            const base = ht.base;
            const cur: Pos = @intCast(p - base);
            const reach: i32 = if (full_window) window else @intCast(ht.window);
            const cutoff: i32 = @as(i32, cur) - reach;
            const word = h.load32Of(false, p);
            const table = ht.table;
            const bits = ht.bits;
            const e = &table[match.hash(word, bits)];
            const cands = e.*;
            e.* = .{ cur, cands[0] };
            // The next position's bucket, fetched while this one is compared.
            @prefetch(&table[match.hash(h.load32Of(false, p + 1), bits)], .{ .rw = .write });
            var best: u32 = 0;
            var best_dist: u32 = 0;
            inline for (0..bucket) |i| {
                if (cands[i] > cutoff) {
                    const c = base + cands[i];
                    if (h.load32Of(dictionary, c) == word) {
                        const len = h.matchLengthOf(dictionary, c, p, 4, max_len);
                        if (len > best) {
                            best = len;
                            best_dist = @intCast(p - c);
                        }
                    }
                }
            }
            distance.* = best_dist;
            return best;
        }

        /// Insert `count` positions from `p` (`p >= 0`) without searching.
        pub inline fn skip(ht: *HashTable, h: match.History, p: isize, count: u32) void {
            ht.insert(false, h, p, count);
        }

        /// Insert a dictionary's positions, which lie before the input.
        pub fn prime(ht: *HashTable, h: match.History, p: isize, count: u32) void {
            ht.insert(true, h, p, count);
        }

        inline fn insert(ht: *HashTable, comptime dictionary: bool, h: match.History, p: isize, count: u32) void {
            var q = p;
            const end = p + match.offset(count);
            while (q < end) {
                ht.advance(q);
                // Up to the next window boundary, with the table in locals: no
                // store into it makes the compiler reload them.
                const base = ht.base;
                const stop = base + @min(end - base, window);
                const table = ht.table;
                const bits = ht.bits;
                // Four positions a step: their hashes before any store, then the
                // stores in order.
                while (q + 4 <= stop) : (q += 4) {
                    const h0 = match.hash(h.load32Of(dictionary, q), bits);
                    const h1 = match.hash(h.load32Of(dictionary, q + 1), bits);
                    const h2 = match.hash(h.load32Of(dictionary, q + 2), bits);
                    const h3 = match.hash(h.load32Of(dictionary, q + 3), bits);
                    const cur: Pos = @intCast(q - base);
                    const o0 = table[h0][0];
                    table[h0] = .{ cur, o0 };
                    const o1 = table[h1][0];
                    table[h1] = .{ cur + 1, o1 };
                    const o2 = table[h2][0];
                    table[h2] = .{ cur + 2, o2 };
                    const o3 = table[h3][0];
                    table[h3] = .{ cur + 3, o3 };
                }
                while (q < stop) : (q += 1) {
                    const e = &table[match.hash(h.load32Of(dictionary, q), bits)];
                    // The old entry first: `e.* = .{ new, e[0] }` would write the
                    // first field before reading it.
                    const older = e[0];
                    e.* = .{ @intCast(q - base), older };
                }
            }
        }
    };
}

test "both positions of a bucket are candidates, the older one too" {
    // "wxyz" at 0, 10 and 20; from 0 it runs on longer than from 10.
    const in = "wxyz12345_wxyz9999__wxyz1234567890";
    const HashTable = HashTableFor(match.window);
    var table: [1 << 10][HashTable.bucket]i16 = undefined;
    var ht: HashTable = .{ .table = &table };
    ht.reset(0, 10);
    const h: match.History = .{ .in = in };
    ht.skip(h, 0, 20);
    var distance: u32 = 0;
    const len = ht.longestMatch(false, true, h, 20, @intCast(in.len - 20), &distance);
    try std.testing.expectEqual(@as(u32, 9), len);
    try std.testing.expectEqual(@as(u32, 20), distance);
}

test "a whole window of dictionary is inserted with a load for each position but its last three" {
    const gpa = std.testing.allocator;
    const HashTable = HashTableFor(match.window);
    const bytes = try gpa.alloc(u8, match.window + 16);
    defer gpa.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @truncate(i *% 37 +% (i >> 8));
    const h: match.History = .{ .in = bytes[match.window..], .dict = bytes[0..match.window] };
    const table = try gpa.alloc([HashTable.bucket]i16, 1 << 10);
    defer gpa.free(table);
    var ht: HashTable = .{ .table = table };
    ht.reset(-match.window, 10);
    match.testing.split_loads = 0;
    ht.prime(h, -match.window, match.window);
    try std.testing.expectEqual(@as(usize, 3), match.testing.split_loads);
}
