//! The rotations of a block in order, in time and memory that grow with the
//! block's length and nothing else: no input is worse than another, so
//! there is no work limit to reach and no second sorter to fall back on.
//!
//! The rotations of a string that starts at its least rotation, and does
//! not repeat itself, stand in the order of its suffixes. So the block is
//! turned to start there (`least`), one period of it is taken, and its
//! suffixes are sorted by induction (SA-IS: Nong, Zhang and Chan, "Two
//! Efficient Algorithms for Linear Time Suffix Array Construction", 2011).
//! A suffix whose next one is greater is an S, else an L; an S after an L
//! is an LMS suffix. With the LMS suffixes in order one pass places every
//! L and a second every S. The LMS suffixes are ordered by the same two
//! passes over the substrings between them, which are given names in
//! order, and by sorting the string of the names, half the length at most,
//! where two of the names are the same.
//!
//! The types are not kept: the passes read them from two neighbouring
//! symbols and the side of a bucket an entry lies on. The strings of names
//! lie in the suffix array itself, and the levels go down and up in a loop.

const std = @import("std");
const aegis = @import("aegis");

/// No suffix here yet.
const empty = std.math.maxInt(u32);
/// Levels: each is at most half the one above, and a block is under 2^20.
const max_levels = 20;
const max_len = 1 << max_levels;

/// The words `sort` works in beside the suffix array, for `len` bytes.
pub fn workLen(len: usize) usize {
    return @max(len, 2 * 256);
}

pub const Turn = struct {
    /// Where the least rotation starts.
    start: usize,
    /// The length of the string whose repeats the block is; the block's
    /// own where it is none.
    period: usize,
};

/// The least rotation of `s`, found by two candidates run against each
/// other: every step moves one of them or their common length on, so there
/// are fewer than three steps a byte.
pub fn least(s: []const u8) Turn {
    var i: usize = 0;
    var j: usize = 1;
    var k: usize = 0;
    while (i < s.len and j < s.len and k < s.len) {
        const a = at(s, i + k);
        const b = at(s, j + k);
        if (a == b) {
            k += 1;
            continue;
        }
        if (a > b) i += k + 1 else j += k + 1;
        if (i == j) j += 1;
        k = 0;
    }
    return .{ .start = @min(i, j), .period = if (k == s.len and s.len > 1) @max(i, j) - @min(i, j) else s.len };
}

/// Byte `i` of `s` said twice.
inline fn at(s: []const u8, i: usize) u8 {
    return s[if (i < s.len) i else i - s.len];
}

/// How many of each symbol a string has, and where the next one goes.
const Buckets = struct {
    count: []u32,
    next: []u32,

    fn of(work: []u32, symbols: usize) Buckets {
        const half = work.len / 2;
        return .{ .count = work[0..symbols], .next = work[half..][0..symbols] };
    }

    fn tally(b: Buckets, comptime T: type, s: []const T) void {
        @memset(b.count, 0);
        for (s) |c| b.count[c] += 1;
    }

    fn toHeads(b: Buckets) void {
        var sum: u32 = 0;
        for (b.count, b.next) |n, *next| {
            next.* = sum;
            sum += n;
        }
    }

    fn toEnds(b: Buckets) void {
        var sum: u32 = 0;
        for (b.count, b.next) |n, *next| {
            sum += n;
            next.* = sum;
        }
    }
};

/// The LMS suffixes of a string, last to first.
fn Walk(comptime T: type) type {
    return struct {
        s: []const T,
        /// The suffix looked at, and whether it is an S.
        i: usize,
        rising: bool = false,

        fn init(s: []const T) @This() {
            return .{ .s = s, .i = s.len - 1 };
        }

        fn next(w: *@This()) ?u32 {
            while (w.i > 0) {
                const i = w.i;
                const was = w.rising;
                const a = w.s[i - 1];
                const b = w.s[i];
                w.rising = a < b or (a == b and was);
                w.i = i - 1;
                if (was and !w.rising) return @intCast(i);
            }
            return null;
        }
    };
}

/// With the LMS suffixes at their buckets' ends and `empty` elsewhere,
/// place every L from the left and every S from the right. Afterwards
/// `b.next` is where each bucket's S suffixes start.
fn induce(comptime T: type, s: []const T, sa: []u32, b: Buckets) void {
    b.toHeads();
    const last = s[s.len - 1];
    sa[b.next[last]] = @intCast(s.len - 1);
    b.next[last] += 1;
    for (0..sa.len) |i| {
        const j = sa[i];
        if (j == empty or j == 0) continue;
        // Only L and LMS suffixes are here: before either, a symbol not
        // less than its own starts an L.
        const c = s[j - 1];
        if (c < s[j]) continue;
        sa[b.next[c]] = j - 1;
        b.next[c] += 1;
    }
    b.toEnds();
    var i = sa.len;
    while (i > 0) {
        i -= 1;
        const j = sa[i];
        if (j == 0) continue;
        // Every S to the right is placed, so what lies below the next
        // place of its bucket is an L.
        const c = s[j - 1];
        const d = s[j];
        if (c > d or (c == d and i < b.next[d])) continue;
        b.next[c] -= 1;
        sa[b.next[c]] = j - 1;
    }
}

const Named = struct {
    /// LMS suffixes.
    len: usize,
    /// Names given: as many where no two substrings are the same.
    names: usize,
};

/// Order the substrings between the LMS suffixes of `s` and leave their
/// names, in the order of the text, at the end of `sa`.
fn name(comptime T: type, s: []const T, sa: []u32, b: Buckets) Named {
    @memset(sa, empty);
    b.tally(T, s);
    b.toEnds();
    var seeds: Walk(T) = .init(s);
    while (seeds.next()) |p| {
        const c = s[p];
        b.next[c] -= 1;
        sa[b.next[c]] = p;
    }
    induce(T, s, sa, b);
    var m: usize = 0;
    for (0..sa.len) |i| {
        const j = sa[i];
        if (j == 0 or s[j - 1] <= s[j] or i < b.next[s[j]]) continue;
        sa[m] = j;
        m += 1;
    }
    // Two LMS suffixes are two apart or more, so half its position is a
    // suffix's own place in what is left. First its substring's length,
    // up to and with the next one's first symbol; none for the last, which
    // is the same as no other.
    const slots = sa[m..];
    @memset(slots, empty);
    var walk: Walk(T) = .init(s);
    var after: u32 = 0;
    while (walk.next()) |p| {
        slots[p / 2] = if (after == 0) 0 else after - p + 1;
        after = p;
    }
    var names: u32 = 0;
    var before: []const T = &.{};
    for (sa[0..m]) |p| {
        const substring = s[p..][0..slots[p / 2]];
        if (substring.len == 0 or !std.mem.eql(T, before, substring)) names += 1;
        before = substring;
        slots[p / 2] = names - 1;
    }
    var end = sa.len;
    var i = sa.len;
    while (i > m) {
        i -= 1;
        if (sa[i] == empty) continue;
        end -= 1;
        sa[end] = sa[i];
    }
    return .{ .len = m, .names = names };
}

/// The suffix array of `s` from the order of its `m` LMS suffixes, given
/// at the start of `sa` by their number in the text.
fn place(comptime T: type, s: []const T, sa: []u32, m: usize, b: Buckets) void {
    const positions = sa[sa.len - m ..];
    var k = m;
    var walk: Walk(T) = .init(s);
    while (walk.next()) |p| {
        k -= 1;
        positions[k] = p;
    }
    for (sa[0..m]) |*v| v.* = positions[v.*];
    @memset(sa[m..], empty);
    b.tally(T, s);
    b.toEnds();
    var i = m;
    while (i > 0) {
        i -= 1;
        const p = sa[i];
        sa[i] = empty;
        const c = s[p];
        b.next[c] -= 1;
        sa[b.next[c]] = p;
    }
    induce(T, s, sa, b);
}

/// The suffixes of `s` (1 to 2^20 bytes) in order into `sa`, as long as
/// `s`, in `work`, `workLen(s.len)` words.
pub fn sort(s: []const u8, sa: []u32, work: []u32) void {
    aegis.assert.invariant(s.len != 0 and s.len <= max_len, "a string to sort has 1 to 2^20 bytes");
    aegis.assert.invariant(sa.len == s.len, "sa.len == s.len");
    aegis.assert.invariant(work.len >= workLen(s.len), "work.len >= workLen(s.len)");
    // Each level's length and symbols, the text's first.
    var lens: [max_levels + 1]usize = undefined;
    var symbols: [max_levels + 1]usize = undefined;
    lens[0] = s.len;
    symbols[0] = 256;
    var k: usize = 0;
    var named = name(u8, s, sa, .of(work, 256));
    while (named.names < named.len) {
        const names = sa[lens[k] - named.len .. lens[k]];
        k += 1;
        lens[k] = named.len;
        symbols[k] = named.names;
        named = name(u32, names, sa[0..names.len], .of(work, named.names));
    }
    // Every name its own: they are the order.
    const order = sa[lens[k] - named.len .. lens[k]];
    for (order, 0..) |v, i| sa[v] = @intCast(i);
    var m = named.len;
    while (k > 0) : (k -= 1) {
        const names = sa[lens[k - 1] - lens[k] .. lens[k - 1]];
        place(u32, names, sa[0..lens[k]], m, .of(work, symbols[k]));
        m = lens[k];
    }
    place(u8, s, sa, m, .of(work, 256));
}

const testing = std.testing;

fn expectSorted(gpa: std.mem.Allocator, s: []const u8) !void {
    const sa = try gpa.alloc(u32, s.len);
    defer gpa.free(sa);
    const work = try gpa.alloc(u32, workLen(s.len));
    defer gpa.free(work);
    sort(s, sa, work);
    const seen = try gpa.alloc(bool, s.len);
    defer gpa.free(seen);
    @memset(seen, false);
    for (sa) |p| {
        try testing.expect(!seen[p]);
        seen[p] = true;
    }
    for (sa[0 .. sa.len - 1], sa[1..]) |a, b| try testing.expect(std.mem.lessThan(u8, s[a..], s[b..]));
}

test "suffixes stand in order: a word, the paper's string, one byte, one symbol, and few symbols at random" {
    const gpa = testing.allocator;
    var sa: [14]u32 = undefined;
    var work: [512]u32 = undefined;
    // By hand: the suffixes from i, m, p and s.
    const word = "mississippi";
    sort(word, sa[0..word.len], &work);
    try testing.expectEqualSlices(u32, &.{ 10, 7, 4, 1, 0, 9, 8, 6, 3, 5, 2 }, sa[0..word.len]);
    try expectSorted(gpa, "a");
    try expectSorted(gpa, "mmiissiissiippii");
    const same: [300]u8 = @splat(7);
    try expectSorted(gpa, &same);
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var bytes: [400]u8 = undefined;
    for (0..400) |round| {
        const s = bytes[0 .. 1 + random.uintLessThan(usize, bytes.len)];
        const kinds: u16 = ([_]u16{ 1, 2, 3, 256 })[round % 4];
        for (s) |*c| c.* = @intCast(random.uintLessThan(u16, kinds + 1) % 256);
        try expectSorted(gpa, s);
    }
}

test "a Fibonacci string, whose names repeat at every level, is sorted" {
    const gpa = testing.allocator;
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    try a.appendSlice(gpa, "ab");
    var before: usize = 1;
    // Each is the last followed by the one before it, which it starts with.
    while (a.items.len < 10_000) {
        const len = a.items.len;
        try a.ensureUnusedCapacity(gpa, before);
        a.appendSliceAssumeCapacity(a.items[0..before]);
        before = len;
    }
    try expectSorted(gpa, a.items);
}

test "the least rotation and the period, against every rotation compared" {
    var prng: std.Random.DefaultPrng = .init(8);
    const random = prng.random();
    var twice: [48]u8 = undefined;
    for (0..3000) |_| {
        const n = 1 + random.uintLessThan(usize, 24);
        const period = 1 + random.uintLessThan(usize, n);
        for (0..n) |i| twice[i] = if (i < period) random.uintLessThan(u8, 3) else twice[i - period];
        @memcpy(twice[n..][0..n], twice[0..n]);
        const got = least(twice[0..n]);
        var repeat: usize = 1;
        while (!std.mem.eql(u8, twice[repeat..][0..n], twice[0..n])) repeat += 1;
        try testing.expectEqual(repeat, got.period);
        for (0..n) |r| try testing.expect(!std.mem.lessThan(u8, twice[r..][0..n], twice[got.start..][0..n]));
    }
}
