//! A bzip2 block written: input through the run-length stage into the
//! block, the block's rotations sorted, their last column moved to front
//! and its zeros counted, up to six code tables chosen for groups of 50
//! symbols, and the block's bits.
//!
//! Every choice is libbz2 1.0.8's: how much a block takes, how many tables,
//! how they start and how often they are fitted, and which of several best
//! codes is taken, so a stream is byte for byte 1.0.8's. One field is free:
//! where a block is a string said more than once, several of its equal
//! rotations may be named as the one it started at, and which of them 1.0.8
//! names follows from the way it sorts, which is not repeated here. This
//! names the last, as 1.0.8 most often does; no other bit differs.
//!
//! The table choice (`choose`) and the code lengths (`codeLengths`) follow
//! compress.c and huffman.c of bzip2 1.0.8, whose licence is in
//! LICENSES/bzip2.txt.

const std = @import("std");
const aegis = @import("aegis");
const bits = @import("bits.zig");
const sort = @import("sort.zig");
const huffman = @import("huffman.zig");
const decode = @import("decode.zig");
const crc_ = @import("../checksum/crc32bzip2.zig");

/// Symbols a selector speaks for.
const group_size = 50;
const max_groups = 6;
const max_alpha = huffman.max_alpha;
/// The longest codeword 1.0.8 writes; it reads up to 20 bits.
const max_code_len = 17;
/// What a table starts out charging for a symbol outside its part of the
/// alphabet.
const far = 15;
/// Times the tables are fitted to the groups that chose them.
const fittings = 4;
/// Selectors of a full block, its end symbol counted.
const max_selectors = decode.block_max / group_size + 1;

/// A stream's first word: "BZh" and the level's digit.
pub fn header(level: u4) u32 {
    return 0x425a_6830 + @as(u32, level);
}

/// A stream's end, 80 bits: its magic, the square root of pi in BCD, and
/// the CRC of its blocks' CRCs.
pub fn trailer(combined: u32) [3]u32 {
    return .{ 0x1772_4538, 0x5090_0000 | (combined >> 16), combined << 16 };
}
pub const trailer_bits = 80;

/// The stream's CRC with one more block's.
pub fn combine(combined: u32, block_crc: u32) u32 {
    return std.math.rotl(u32, combined, 1) ^ block_crc;
}

/// The run of equal bytes the input ends in: not in a block yet, since the
/// next byte may lengthen it, and in the next one where the block is full.
pub const Run = struct {
    byte: u8 = 0,
    /// 0 to 255.
    len: u32 = 0,
};

/// One block of a level's size, in memory its owner holds.
pub const Block = struct {
    /// The input through the run-length stage.
    text: []u8,
    /// The suffix array, and then the block's bits.
    words: []u32,
    /// The sorter's buckets, and then the symbols.
    symbols: []u32,
    /// `text`'s bytes in use.
    len: usize = 0,
    /// The CRC register of the input in `text`.
    crc: u32 = std.math.maxInt(u32),

    /// The memory of a block of `level`.
    pub const Parts = struct { words: []align(64) u32, symbols: []u32, text: []u8 };

    pub fn counts(level: u4) aegis.parts.Block(Parts).Counts {
        const size = 100_000 * @as(usize, level);
        // One symbol a byte at most, and the end.
        return .{ .words = size, .symbols = size + 1, .text = size };
    }

    pub fn init(p: Parts) Block {
        return .{ .text = p.text, .words = p.words, .symbols = p.symbols };
    }

    pub fn clear(b: *Block) void {
        b.len = 0;
        b.crc = std.math.maxInt(u32);
    }

    /// Whether the block takes no more input. 1.0.8 stops 19 bytes short of
    /// the level's size; two runs of five bytes may still follow.
    pub fn full(b: *const Block) bool {
        return b.len >= b.text.len - 19;
    }

    /// The CRC of the input in the block.
    pub fn check(b: *const Block) u32 {
        return ~b.crc;
    }

    /// Take from `in` until the block is full; how much was taken. The run
    /// it ends in is left in `run`.
    pub fn fill(b: *Block, run: *Run, in: []const u8) usize {
        const before = run.*;
        const limit = b.text.len - 19;
        var byte = before.byte;
        var len = before.len;
        var n = b.len;
        var ip: usize = 0;
        while (ip < in.len and n < limit) : (ip += 1) {
            const c = in[ip];
            if (c == byte and len != 0 and len < 255) {
                len += 1;
                continue;
            }
            n += put(b.text[n..][0..5], byte, len);
            byte = c;
            len = 1;
        }
        b.len = n;
        run.* = .{ .byte = byte, .len = len };
        // In the block: all that was held or taken but the run it ends in.
        if (before.len + ip != len) {
            b.sum(before);
            b.crc = crc_.slicing8(b.crc, in[0 .. ip - len]);
        }
        return ip;
    }

    /// The run held, into the block: nothing lengthens it.
    pub fn flush(b: *Block, run: *Run) void {
        b.len += put(b.text[b.len..][0..5], run.byte, run.len);
        b.sum(run.*);
        run.* = .{};
    }

    /// A run of 4 to 255 bytes is four and the count of the rest.
    inline fn put(to: *[5]u8, byte: u8, len: u32) usize {
        to[0..4].* = @splat(byte);
        if (len < 4) return len;
        to[4] = @intCast(len - 4);
        return 5;
    }

    fn sum(b: *Block, run: Run) void {
        const bytes: [255]u8 = @splat(run.byte);
        b.crc = crc_.slicing8(b.crc, bytes[0..run.len]);
    }

    /// Sort the block, which is not empty, and write its bits after
    /// `prefix`, fewer than 32, into `words`; the bits there are.
    pub fn code(b: *Block, prefix: Prefix) u64 {
        aegis.assert.invariant(b.len != 0, "a block coded has a byte or more");
        const text = b.text[0..b.len];
        const column = lastColumn(text, b.words, b.symbols);
        var coding: Coding = undefined;
        coding.choose(b.symbols[0..column.len], &column.freqs, column.kinds + 2);
        // `words` holds a word a byte of the level's size, 100,000 or more,
        // and these are 17 bits a symbol at most and few thousand words beside.
        var w: bits.Writer = .{ .words = b.words };
        prefix.write(&w);
        w.put(24, 0x31_4159);
        w.put(24, 0x26_5359);
        w.put(32, b.check());
        // Not randomised, which 1.0.8 never writes.
        w.put(1, 0);
        w.put(24, column.origin);
        writeUsed(&w, &column.used);
        coding.write(&w, b.symbols[0..column.len]);
        return w.end();
    }
};

/// What a block's bits come after in its words: the bits of a byte begun,
/// and a stream's header.
pub const Prefix = struct {
    held: u8 = 0,
    /// Fewer than 8.
    held_bits: u32 = 0,
    header: ?u32 = null,

    pub fn write(p: Prefix, w: *bits.Writer) void {
        w.put(p.held_bits, p.held);
        if (p.header) |h| w.put(32, h);
    }
};

const Column = struct {
    /// Symbols, the end counted.
    len: usize,
    /// The block's own rotation among the sorted ones.
    origin: u32,
    /// The byte values the block has, and how many.
    used: [256]bool,
    kinds: usize,
    freqs: [max_alpha]u32,
};

/// The symbols of a block's last column, into `symbols`: move-to-front
/// positions with their zeros in runs. `text` is turned, `words` holds its
/// suffix array on the way.
fn lastColumn(text: []u8, words: []u32, symbols: []u32) Column {
    const turn = sort.least(text);
    std.mem.rotate(u8, text, turn.start);
    // The rotations of a string said `repeats` times are its own, each as
    // many times over.
    const period = text[0..turn.period];
    const repeats: u32 = @intCast(text.len / period.len);
    const sa = words[0..period.len];
    sort.sort(period, sa, symbols);

    var c: Column = .{ .len = 0, .origin = 0, .used = @splat(false), .kinds = 0, .freqs = @splat(0) };
    for (period) |byte| c.used[byte] = true;
    var front: Front = .{ .symbols = symbols };
    for (c.used, 0..) |in_use, byte| {
        if (!in_use) continue;
        front.order[c.kinds] = @intCast(byte);
        c.kinds += 1;
    }

    const started = (text.len - turn.start) % period.len;
    for (sa, 0..) |p, rank| {
        if (p == started) c.origin = @as(u32, @intCast(rank)) * repeats + (repeats - 1);
        front.take(period[(if (p == 0) period.len else p) - 1], repeats);
    }
    front.zerosOut();
    symbols[front.len] = @intCast(c.kinds + 1);
    c.len = front.len + 1;
    for (symbols[0..c.len]) |s| c.freqs[s] += 1;
    return c;
}

/// The move-to-front stage and the runs of its zeros.
const Front = struct {
    symbols: []u32,
    len: usize = 0,
    /// Zeros not yet written.
    zeros: u32 = 0,
    order: [256]u8 = undefined,

    /// `byte`, `repeats` times.
    inline fn take(f: *Front, byte: u8, repeats: u32) void {
        if (f.order[0] == byte) {
            f.zeros += repeats;
            return;
        }
        if (f.zeros != 0) f.zerosOut();
        // Each byte before it one place on, until its own place.
        var moved = f.order[0];
        var i: usize = 0;
        while (moved != byte) {
            i += 1;
            const here = f.order[i];
            f.order[i] = moved;
            moved = here;
        }
        f.order[0] = byte;
        f.symbols[f.len] = @intCast(i + 1);
        f.len += 1;
        f.zeros = repeats - 1;
    }

    /// The run of zeros in bijective base 2, the least digit first: RUNA is
    /// 1, RUNB 2.
    fn zerosOut(f: *Front) void {
        var left = f.zeros;
        while (left != 0) {
            left -= 1;
            f.symbols[f.len] = left & 1;
            f.len += 1;
            left >>= 1;
        }
        f.zeros = 0;
    }
};

/// The byte values in use: which sixteens have any, then each such
/// sixteen's.
fn writeUsed(w: *bits.Writer, used: *const [256]bool) void {
    const top: u32 = 0x8000;
    var sixteens: u32 = 0;
    var maps: [16]u32 = @splat(0);
    for (used, 0..) |in_use, byte| {
        if (!in_use) continue;
        sixteens |= top >> @intCast(byte / 16);
        maps[byte / 16] |= top >> @intCast(byte % 16);
    }
    w.put(16, sixteens);
    for (maps) |m| if (m != 0) w.put(16, m);
}

/// A block's code tables and the table each group of symbols is coded by.
const Coding = struct {
    /// Symbols in the alphabet: RUNA, RUNB, the positions and the end.
    alpha: usize,
    groups: usize,
    lens: [max_groups][max_alpha]u8,
    selectors: [max_selectors]u8,
    selected: usize,

    /// A symbol's length in each table.
    const Row = @Vector(8, u16);

    /// Choose the tables for `symbols`, which count up to `freqs`.
    fn choose(c: *Coding, symbols: []const u32, freqs: *const [max_alpha]u32, alpha: usize) void {
        c.alpha = alpha;
        c.groups = if (symbols.len < 200) 2 else if (symbols.len < 600) 3 else if (symbols.len < 1200) 4 else if (symbols.len < 2400) 5 else 6;
        c.start(freqs[0..alpha], symbols.len);
        for (0..fittings) |_| {
            var rows: [max_alpha]Row = @splat(@splat(0));
            for (c.lens[0..c.groups], 0..) |*lens, g| {
                for (rows[0..alpha], lens[0..alpha]) |*row, len| setLane(row, g, len);
            }
            var taken: [max_groups][max_alpha]u32 = @splat(@splat(0));
            c.selected = 0;
            var at: usize = 0;
            while (at < symbols.len) : (at += group_size) {
                const group = symbols[at..@min(symbols.len, at + group_size)];
                // At most 50 times 17: a lane holds it.
                var costs: Row = @splat(0);
                for (group) |s| costs += rows[s];
                const cost: [8]u16 = costs;
                var best: usize = 0;
                for (1..c.groups) |g| if (cost[g] < cost[best]) {
                    best = g;
                };
                c.selectors[c.selected] = @intCast(best);
                c.selected += 1;
                for (group) |s| taken[best][s] += 1;
            }
            for (c.lens[0..c.groups], taken[0..c.groups]) |*lens, *f| codeLengths(f[0..alpha], lens[0..alpha]);
        }
    }

    inline fn setLane(row: *Row, g: usize, len: u8) void {
        var lanes: [8]u16 = row.*;
        lanes[g] = len;
        row.* = lanes;
    }

    /// The tables to start from: each is cheap for its part of the
    /// alphabet, and the parts share the symbols out about evenly, the last
    /// table's first.
    fn start(c: *Coding, freqs: []const u32, total: usize) void {
        var left = total;
        var from: usize = 0;
        var part = c.groups;
        while (part > 0) : (part -= 1) {
            const share = left / part;
            var to = from;
            var sum: usize = 0;
            while (sum < share and to < freqs.len) : (to += 1) sum += freqs[to];
            // Every other part gives its last symbol to the next one, so
            // that not every part runs over its share.
            if (to > from + 1 and part != c.groups and part != 1 and (c.groups - part) % 2 == 1) {
                to -= 1;
                sum -= freqs[to];
            }
            for (c.lens[part - 1][0..freqs.len], 0..) |*len, s| len.* = if (s >= from and s < to) 0 else far;
            from = to;
            left -= sum;
        }
    }

    fn write(c: *const Coding, w: *bits.Writer, symbols: []const u32) void {
        w.put(3, @intCast(c.groups));
        w.put(15, @intCast(c.selected));
        // Each selector by its place in the list of the last ones used.
        var order: [max_groups]u8 = .{ 0, 1, 2, 3, 4, 5 };
        for (c.selectors[0..c.selected]) |s| {
            var j: usize = 0;
            while (order[j] != s) j += 1;
            @memmove(order[1 .. j + 1], order[0..j]);
            order[0] = s;
            w.put(@intCast(j + 1), (@as(u32, 1) << @intCast(j + 1)) - 2);
        }
        // Each length by steps from the one before it.
        for (c.lens[0..c.groups]) |*lens| {
            var now = lens[0];
            w.put(5, now);
            for (lens[0..c.alpha]) |len| {
                while (now < len) : (now += 1) w.put(2, 0b10);
                while (now > len) : (now -= 1) w.put(2, 0b11);
                w.put(1, 0);
            }
        }
        var codes: [max_groups][max_alpha]Code = undefined;
        for (c.lens[0..c.groups], codes[0..c.groups]) |*lens, *t| assign(lens[0..c.alpha], t[0..c.alpha]);
        var at: usize = 0;
        for (c.selectors[0..c.selected]) |s| {
            const table = &codes[s];
            const end = @min(symbols.len, at + group_size);
            for (symbols[at..end]) |symbol| w.put(table[symbol].len, table[symbol].bits);
            at = end;
        }
    }
};

const Code = struct { bits: u32, len: u32 };

/// Codewords in the order of their lengths, and of the symbols within one.
fn assign(lens: []const u8, codes: []Code) void {
    var of_len: [max_code_len + 2]u32 = @splat(0);
    for (lens) |len| of_len[len + 1] += 1;
    // `next[len]`: the next codeword of that length.
    var next: [max_code_len + 1]u32 = undefined;
    var code: u32 = 0;
    for (&next, 0..) |*n, len| {
        code = (code + of_len[len]) << 1;
        n.* = code;
    }
    for (lens, codes) |len, *c| {
        c.* = .{ .bits = next[len], .len = len };
        next[len] += 1;
    }
}

/// Code lengths of 1 to 17 for `freqs` (two symbols or more), a symbol that
/// does not occur counted once. Huffman's method over a heap: which of two
/// equal weights comes first decides the lengths, so the heap's steps are
/// 1.0.8's. A weight is the count above, the depth of its subtree in the
/// low byte. Where a codeword comes out too long the counts are halved,
/// which flattens the tree, and it is made again.
fn codeLengths(freqs: []const u32, lens: []u8) void {
    const n = freqs.len;
    // Nodes from 1: the symbols, then the subtrees joined.
    var heap: Heap = .{};
    heap.weights[0] = 0;
    for (freqs, heap.weights[1..][0..n]) |f, *w| w.* = @max(f, 1) << 8;
    while (true) {
        var parents: [2 * max_alpha]u16 = undefined;
        heap.len = 0;
        for (1..n + 1) |node| heap.push(@intCast(node));
        var made: u16 = @intCast(n);
        while (heap.len > 1) {
            const a = heap.pop();
            const b = heap.pop();
            made += 1;
            const wa = heap.weights[a];
            const wb = heap.weights[b];
            parents[a] = made;
            parents[b] = made;
            heap.weights[made] = ((wa & ~@as(u32, 0xff)) + (wb & ~@as(u32, 0xff))) | (1 + @max(wa & 0xff, wb & 0xff));
            heap.push(made);
        }
        // Depths from the root, which was made last, down.
        var depths: [2 * max_alpha]u16 = undefined;
        depths[made] = 0;
        var node = made;
        while (node > 1) {
            node -= 1;
            depths[node] = depths[parents[node]] + 1;
        }
        var longest: u16 = 0;
        for (depths[1..][0..n]) |d| longest = @max(longest, d);
        if (longest <= max_code_len) {
            for (lens, depths[1..][0..n]) |*len, d| len.* = @intCast(d);
            return;
        }
        for (heap.weights[1..][0..n]) |*w| w.* = (1 + (w.* >> 8) / 2) << 8;
    }
}

/// The lightest node first. Place 0 holds node 0, which weighs nothing, so
/// a node on its way up stops at the top.
const Heap = struct {
    weights: [2 * max_alpha]u32 = undefined,
    nodes: [max_alpha + 1]u16 = @splat(0),
    len: usize = 0,

    fn push(h: *Heap, node: u16) void {
        h.len += 1;
        var z = h.len;
        const weight = h.weights[node];
        while (weight < h.weights[h.nodes[z >> 1]]) : (z >>= 1) h.nodes[z] = h.nodes[z >> 1];
        h.nodes[z] = node;
    }

    fn pop(h: *Heap) u16 {
        const top = h.nodes[1];
        const node = h.nodes[h.len];
        h.len -= 1;
        const weight = h.weights[node];
        var z: usize = 1;
        while (2 * z <= h.len) {
            var y = 2 * z;
            if (y < h.len and h.weights[h.nodes[y + 1]] < h.weights[h.nodes[y]]) y += 1;
            if (weight < h.weights[h.nodes[y]]) break;
            h.nodes[z] = h.nodes[y];
            z = y;
        }
        h.nodes[z] = node;
        return top;
    }
};

const testing = std.testing;

test "code lengths are complete, 17 bits at most, and no longer for the more frequent" {
    // Counts that grow as Fibonacci's make the deepest tree there is.
    var freqs: [28]u32 = undefined;
    freqs[0] = 1;
    freqs[1] = 1;
    for (2..freqs.len) |i| freqs[i] = freqs[i - 1] + freqs[i - 2];
    var lens: [28]u8 = undefined;
    codeLengths(&freqs, &lens);
    var sum: u32 = 0;
    for (lens) |len| sum += @as(u32, 1) << @intCast(max_code_len - len);
    try testing.expectEqual(@as(u32, 1) << max_code_len, sum);
    for (lens[0 .. lens.len - 1], lens[1..]) |rare, common| try testing.expect(common <= rare);
    // A code of three, two of them absent.
    codeLengths(&.{ 0, 9, 0 }, lens[0..3]);
    try testing.expectEqualSlices(u8, &.{ 2, 1, 2 }, lens[0..3]);
}

test "a run is four bytes and a count, a longer one is cut at 255, and the CRC is the input's" {
    var text: [400]u8 = undefined;
    var words: [1]u32 = undefined;
    var b: Block = .{ .text = &text, .words = &words, .symbols = &words };
    var run: Run = .{};
    const in: [300]u8 = @splat('x');
    // Cut anywhere, the run goes on.
    for ([_][2]usize{ .{ 0, 100 }, .{ 100, 101 }, .{ 101, 300 } }) |cut| {
        try testing.expectEqual(cut[1] - cut[0], b.fill(&run, in[cut[0]..cut[1]]));
    }
    try testing.expectEqualStrings("xxxx\xfb", b.text[0..b.len]);
    try testing.expectEqual(@as(usize, 3), b.fill(&run, "aab"));
    b.flush(&run);
    try testing.expectEqualStrings("xxxx\xfbxxxx\x29" ++ "aab", b.text[0..b.len]);
    try testing.expectEqual(crc_.Crc32Bzip2.hash(&in ++ "aab"), b.check());
}
