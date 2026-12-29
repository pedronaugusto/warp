//! Parsers: what each level chooses at each position (a literal, or a
//! match of some length and distance), gathered into blocks.
//!
//!   level 1     two candidates per position from a hash table, greedy
//!   levels 2-3  hash chains, greedy: the longest match found is taken
//!   levels 4-9  hash chains, lazy: a match is taken unless the next
//!               position has a better one
//!
//! and the strategies: Huffman-only (literals), RLE (distance one only),
//! filtered (matches shorter than six are literals).
//!
//! Every parser stops and resumes at any position: where it is and a lazy
//! parser's held match are the builder's. A position is searched only when
//! every byte a match there may read is at hand (`lookahead` of them), or
//! the bytes end there: so a stream comes out the same however its input
//! arrives.

const std = @import("std");
const aegis = @import("aegis");
const bits = @import("../bits.zig");
const match = @import("../match.zig");
const block = @import("block.zig");
const split = @import("split.zig");
const Splitter = split.Splitter;

/// The bytes past a position that searching it may read: the longest
/// match, the four bytes a hash of the last position inside it reads, and
/// the next position, which a lazy parser searches before deciding.
pub const lookahead = match.max_match + 4;

/// Literals a parser may add between two checks of a full block: the most
/// a run reaches before its check, and the most a lazy parser adds while it
/// holds a match.
const literal_slack = 1024;

/// A block in the making, and where the parse is: its sequences, its
/// literals when they are kept apart, its counts and split observations.
pub const Builder = struct {
    seqs: []block.Sequence,
    /// The sequences a block ends at, at most `seqs.len`: what the writer's
    /// room was counted for.
    seqs_max: usize,
    n: usize = 0,
    /// The block's literals as they are parsed, when the bytes will not
    /// stay at hand until the block is written (streaming).
    lits: []u8 = &.{},
    n_lits: usize = 0,
    counts: block.Counts = .{},
    split: Splitter = .{},
    kinds: block.Kinds = .any,
    /// The longest stored block (level 0).
    stored_max: usize = 65535,
    /// Where the block starts in the bytes; negative once a streaming
    /// window has moved past it.
    start: isize = 0,
    /// Literals since the last match, and symbols since the last split
    /// check.
    run: u32 = 0,
    pending: u32 = 0,
    /// The next position to parse.
    p: usize = 0,
    /// A lazy parser's match at `p`, held while the next position waits
    /// for its bytes; 0 for none.
    held_len: u32 = 0,
    held_dist: u32 = 0,
    /// A block was written since the parser started.
    ended: bool = false,

    /// Nor shorter than this, unless the input ends.
    const min_len = 5000;
    /// A block ends once it is this long, when nothing else has ended it: its
    /// symbols are counted in 32 bits.
    const max_len = 1 << 30;

    /// Start over at `p`, with nothing in the block.
    pub fn restart(b: *Builder, p: usize) void {
        b.n = 0;
        b.n_lits = 0;
        b.counts = .{};
        b.split.startBlock();
        b.start = @intCast(p);
        b.run = 0;
        b.pending = 0;
        b.p = p;
        b.held_len = 0;
        b.held_dist = 0;
    }

    /// The positions moved back `n`: the bytes slid by `n`.
    pub fn slide(b: *Builder, n: usize) void {
        b.p -= n;
        b.start -= @intCast(n);
    }
};

/// What a parser carries from symbol to symbol, in registers, over the
/// bytes `in`: `final` when they end there (the input's end, or a flush).
/// With `keep_literals` the literals are kept in the builder, as a
/// streaming window moves on before a block is written. Blocks go to a
/// `Writer`: DEFLATE's bit writer, or a writer of a format that deals
/// DEFLATE's bits elsewhere (GDeflate's lanes), which takes each block as
/// `block.write` does through its `writeBlock`.
pub fn Cursor(comptime keep_literals: bool, comptime Writer: type) type {
    return struct {
        b: *Builder,
        w: *Writer,
        in: []const u8,
        final: bool,
        run: u32,
        pending: u32,

        const Self = @This();
        pub const keeps_literals = keep_literals;

        pub fn init(b: *Builder, w: *Writer, in: []const u8, final: bool) Self {
            return .{ .b = b, .w = w, .in = in, .final = final, .run = b.run, .pending = b.pending };
        }

        /// Put the per-symbol state back in the builder.
        pub fn save(c: *const Self) void {
            c.b.run = c.run;
            c.b.pending = c.pending;
        }

        /// Positions before this may be searched.
        pub inline fn stop(c: *const Self) usize {
            return if (!keep_literals or c.final) c.in.len else c.in.len -| (lookahead - 1);
        }

        pub inline fn literal(c: *Self, byte: u8) void {
            c.b.counts.literal(byte);
            c.keep(byte);
            c.run += 1;
            c.pending += 1;
        }

        /// A literal for the fastest parser, which does not split blocks
        /// by their statistics.
        pub inline fn literalUnobserved(c: *Self, byte: u8) void {
            c.b.counts.literal(byte);
            c.keep(byte);
            c.run += 1;
        }

        inline fn keep(c: *Self, byte: u8) void {
            if (!keep_literals) return;
            c.b.lits[c.b.n_lits] = byte;
            c.b.n_lits += 1;
        }

        pub inline fn matchUnobserved(c: *Self, length: u32, distance: u32) void {
            const b = c.b;
            b.counts.match(length, distance);
            b.seqs[b.n] = .{ .literals = c.run, .length = @intCast(length), .distance = @intCast(distance) };
            b.n += 1;
            c.run = 0;
        }

        pub inline fn addMatch(c: *Self, length: u32, distance: u32) void {
            const b = c.b;
            b.counts.match(length, distance);
            b.seqs[b.n] = .{ .literals = c.run, .length = @intCast(length), .distance = @intCast(distance) };
            b.n += 1;
            c.run = 0;
            c.pending += 1;
        }

        /// Whether the literals kept are near their room.
        pub inline fn literalsFull(c: *const Self) bool {
            return keep_literals and c.b.n_lits + literal_slack > c.b.lits.len;
        }

        /// The fastest parser's blocks: at most 64 KiB of input, or as many
        /// matches as the buffer holds, whichever comes first. Whether the
        /// streaming parser must yield at `p`. Whole inputs keep their cursor
        /// in the loop across block boundaries.
        pub inline fn maybeEndFast(c: *Self, p: usize) bool {
            const b = c.b;
            if (b.n >= b.seqs_max or @as(isize, @intCast(p)) - b.start >= 65535 or c.literalsFull()) {
                c.endBlock(p);
                return keep_literals;
            }
            return false;
        }

        /// End the block at `p` if it is full, too long, or changing; whether
        /// the streaming parser must yield. Called after every match, and
        /// between matches every so many literals.
        pub inline fn maybeEnd(c: *Self, p: usize) bool {
            const b = c.b;
            if (b.n >= b.seqs_max or c.literalsFull()) {
                c.endBlock(p);
                return keep_literals;
            }
            if (c.pending < split.check_every) return false;
            c.pending = 0;
            const len: usize = @intCast(@as(isize, @intCast(p)) - b.start);
            if (len >= Builder.max_len or (len >= Builder.min_len and c.remaining(p) >= Builder.min_len and c.differs())) {
                c.endBlock(p);
                return keep_literals;
            }
            return false;
        }

        /// Whether the symbols since the last comparison differ from the
        /// block's before them.
        inline fn differs(c: *Self) bool {
            c.b.split.observeCounts(&c.b.counts.litlen);
            return c.b.split.differs();
        }

        /// `maybeEnd` after a literal: only once enough symbols are pending.
        pub inline fn maybeEndLiteral(c: *Self, p: usize) bool {
            if (c.pending >= split.check_every) return c.maybeEnd(p);
            return false;
        }

        /// The bytes after `p`, as far as is known: unknown, so many,
        /// until the input ends.
        inline fn remaining(c: *const Self, p: usize) usize {
            return if (!keep_literals or c.final) c.in.len - p else std.math.maxInt(usize);
        }

        fn endBlock(c: *Self, p: usize) void {
            c.write(p, false);
            c.b.ended = keep_literals;
        }

        /// Write the block ending at `p`, and start the next there.
        pub fn write(c: *Self, p: usize, final: bool) void {
            c.emit(p, final);
            c.b.restart(p);
        }

        /// Write the block from its start to `end` with what the builder
        /// holds (its sequences, counts and literals, and `run` literals
        /// after the last match); the next block starts at `end`, and the
        /// parse position and statistics are the parser's.
        pub fn emit(c: *Self, end: usize, final: bool) void {
            const b = c.b;
            const raw: ?[]const u8 = if (b.start >= 0) c.in[@intCast(b.start)..end] else null;
            const data: block.Data = .{ .bytes = if (keep_literals) b.lits[0..b.n_lits] else (raw orelse aegis.assert.never("a parse that keeps no literals runs over a whole input (Deflate's whole compress, parallel.zig's workers), where every block starts inside it")), .raw = raw };
            if (Writer == bits.Writer) {
                block.write(!keep_literals, c.w, data, b.seqs[0..b.n], c.run, &b.counts, final, b.kinds);
            } else c.w.writeBlock(!keep_literals, data, b.seqs[0..b.n], c.run, &b.counts, final, b.kinds);
            b.n = 0;
            b.n_lits = 0;
            b.counts = .{};
            b.start = @intCast(end);
            c.run = 0;
            c.pending = 0;
        }
    };
}

/// How a level searches.
pub const Params = struct {
    depth: u32,
    nice: u32,
    lazy: u32,
};

/// The longest match a position can have: 258, or what is left.
inline fn maxLen(n: usize, p: usize) u32 {
    return @intCast(@min(match.max_match, n - p));
}

/// zlib's rule: a three-byte match further than this costs more than its
/// literals.
const too_far = 4096;

inline fn worthIt(len: u32, distance: u32, min_len: u32) bool {
    return len >= min_len and (len > 3 or distance <= too_far);
}

/// Level 1.
pub fn fastest(comptime dictionary: bool, comptime full_window: bool, c: anytype, ht: anytype, h: match.History) void {
    const n = h.in.len;
    const stop = if (@TypeOf(c.*).keeps_literals) c.stop() else n;
    var p = c.b.p;
    defer c.b.p = p;
    while (p < stop) {
        const max = maxLen(n, p);
        if (max >= 5) {
            var distance: u32 = 0;
            const len = ht.longestMatch(dictionary, full_window, h, @intCast(p), max, &distance);
            if (len >= 3) {
                c.matchUnobserved(len, distance);
                ht.skip(h, @intCast(p + 1), @intCast(@min(len - 1, n - 4 - p - 1 + 1)));
                p += len;
                if (c.maybeEndFast(p)) return;
                continue;
            }
        }
        const step = literalStep(@TypeOf(c.*).keeps_literals, c, c.run, p, n) orelse return;
        for (h.in[p..][0..step]) |byte| c.literalUnobserved(byte);
        p += step;
        if (c.maybeEndFast(p)) return;
    }
}

/// After this many literals in a row a parser starts to search less often.
const skip_start = 128;
const skip_shift = 7;
const skip_cap = 8;

/// How many positions a parser takes as literals from `p`, where a search
/// found no match, `run` literals in a row having found none before: one,
/// until the run is long; then more as it lengthens, to a limit. Null where a
/// streaming parser must wait for the bytes. The step depends on the run and
/// the end of the input, never on how much of it has arrived.
inline fn literalStep(comptime keeps: bool, c: anytype, run: u32, p: usize, n: usize) ?usize {
    if (run < skip_start) return 1;
    const step = @min(1 + (run >> skip_shift), skip_cap);
    if (keeps and !c.final and p + step > n) return null;
    return @min(step, n - p);
}

/// A literal into the block's counts, and its byte kept when the literals
/// are kept apart.
inline fn literal(comptime keeps: bool, b: *Builder, byte: u8) void {
    b.counts.literal(byte);
    if (keeps) {
        b.lits[b.n_lits] = byte;
        b.n_lits += 1;
    }
}

/// Take `step` literals from `p` (`step <= n - p`): the byte at `p`, and the
/// rest where a long run is being skipped through.
inline fn literals(comptime keeps: bool, b: *Builder, in: []const u8, p: usize, step: usize) void {
    literal(keeps, b, in[p]);
    if (step > 1) {
        @branchHint(.unlikely);
        for (in[p + 1 ..][0 .. step - 1]) |byte| literal(keeps, b, byte);
    }
}

/// Levels 2-3 (and any level's parse under `filtered`, with `min_len` 6).
/// The block in the making is held in locals between the points that look at
/// it; the builder and cursor are brought up to date there.
pub fn greedy(comptime dictionary: bool, comptime full_window: bool, c: anytype, hc: anytype, h: match.History, params: Params, min_len: u32) void {
    const keeps = @TypeOf(c.*).keeps_literals;
    const n = h.in.len;
    const stop = if (keeps) c.stop() else n;
    const b = c.b;
    var p = b.p;
    var count = b.n;
    var run = c.run;
    var pending = c.pending;
    defer {
        b.p = p;
        b.n = count;
        c.run = run;
        c.pending = pending;
    }
    while (p < stop) {
        const max = maxLen(n, p);
        if (max >= 4) {
            var distance: u32 = 0;
            const len = hc.longestMatch(dictionary, full_window, h, @intCast(p), 2, max, params.nice, params.depth, &distance);
            if (worthIt(len, distance, min_len)) {
                b.counts.match(len, distance);
                b.seqs[count] = .{ .literals = run, .length = @intCast(len), .distance = @intCast(distance) };
                count += 1;
                run = 0;
                pending += 1;
                skipInside(full_window, hc, h, p, len);
                p += len;
                if (count >= b.seqs_max or pending >= split.check_every or (keeps and c.literalsFull())) {
                    b.n = count;
                    c.run = run;
                    c.pending = pending;
                    const ended = c.maybeEnd(p);
                    count = b.n;
                    run = c.run;
                    pending = c.pending;
                    if (ended) return;
                }
                continue;
            }
        }
        const step = literalStep(keeps, c, run, p, n) orelse return;
        literals(keeps, b, h.in, p, step);
        run += @intCast(step);
        pending += @intCast(step);
        p += step;
        if (pending >= split.check_every) {
            b.n = count;
            c.run = run;
            c.pending = pending;
            const ended = c.maybeEnd(p);
            count = b.n;
            run = c.run;
            pending = c.pending;
            if (ended) return;
        }
    }
}

/// Insert the positions inside a match taken at `p`, as far as four bytes
/// remain to hash.
inline fn skipInside(comptime full_window: bool, hc: anytype, h: match.History, p: usize, len: u32) void {
    const n = h.in.len;
    if (n < 4) return;
    const last = n - 4;
    if (p + 1 > last) return;
    hc.skip(full_window, h, @intCast(p + 1), @intCast(@min(len - 1, last - p)));
}

/// How much better a match is than another: four per byte of length, less
/// one per doubling of distance (its extra bits), as libraries of this
/// family weigh them.
inline fn score(len: u32, distance: u32) i32 {
    return 4 * @as(i32, @intCast(len)) - std.math.log2_int(u32, distance);
}

/// Levels 4-9: a match is held while the next position is searched, with
/// half the depth; a clearly better match there makes the held position a
/// literal. A match of `nice` bytes is taken at once. The block in the making
/// is held in locals between the points that look at it, as `greedy` does.
pub fn lazy(comptime dictionary: bool, comptime full_window: bool, c: anytype, hc: anytype, h: match.History, params: Params, min_len: u32) void {
    const keeps = @TypeOf(c.*).keeps_literals;
    const n = h.in.len;
    const stop = if (keeps) c.stop() else n;
    const look = @max(1, params.depth / 2);
    const b = c.b;
    var p = b.p;
    var count = b.n;
    var run = c.run;
    var pending = c.pending;
    var cur_len: u32 = if (keeps) b.held_len else 0;
    var cur_dist: u32 = if (keeps) b.held_dist else 0;
    defer {
        b.p = p;
        b.n = count;
        c.run = run;
        c.pending = pending;
        if (keeps) {
            b.held_len = cur_len;
            b.held_dist = cur_dist;
        }
    }
    while (p < stop or cur_len != 0) {
        if (cur_len == 0) {
            if (maxLen(n, p) < 4) {
                literals(keeps, b, h.in, p, 1);
                run += 1;
                pending += 1;
                p += 1;
                if (pending >= split.check_every) {
                    b.n = count;
                    c.run = run;
                    c.pending = pending;
                    const ended = c.maybeEnd(p);
                    count = b.n;
                    run = c.run;
                    pending = c.pending;
                    if (ended) return;
                }
                continue;
            }
            cur_len = hc.longestMatch(dictionary, full_window, h, @intCast(p), min_len - 1, maxLen(n, p), params.nice, params.depth, &cur_dist);
            if (!worthIt(cur_len, cur_dist, min_len)) {
                cur_len = 0;
                const step = literalStep(keeps, c, run, p, n) orelse return;
                literals(keeps, b, h.in, p, step);
                run += @intCast(step);
                pending += @intCast(step);
                p += step;
                if (pending >= split.check_every) {
                    b.n = count;
                    c.run = run;
                    c.pending = pending;
                    const ended = c.maybeEnd(p);
                    count = b.n;
                    run = c.run;
                    pending = c.pending;
                    if (ended) return;
                }
                continue;
            }
        }
        // Keep a lazy match's lookahead together. Streaming alone may hold
        // it until the next input arrives; whole inputs always finish it.
        while (cur_len < params.lazy and p + 1 < n and maxLen(n, p + 1) >= 4) {
            if (keeps and p + 1 >= stop and !c.final) return;
            var next_dist: u32 = 0;
            const next_len = hc.longestMatch(dictionary, full_window, h, @intCast(p + 1), cur_len - 1, maxLen(n, p + 1), params.nice, look, &next_dist);
            if (next_len < cur_len or score(next_len, next_dist) - score(cur_len, cur_dist) <= 2) {
                b.counts.match(cur_len, cur_dist);
                b.seqs[count] = .{ .literals = run, .length = @intCast(cur_len), .distance = @intCast(cur_dist) };
                count += 1;
                run = 0;
                pending += 1;
                skipInside(full_window, hc, h, p + 1, cur_len - 1);
                p += cur_len;
                cur_len = 0;
                break;
            }
            literals(keeps, b, h.in, p, 1);
            run += 1;
            pending += 1;
            p += 1;
            cur_len = next_len;
            cur_dist = next_dist;
        } else {
            b.counts.match(cur_len, cur_dist);
            b.seqs[count] = .{ .literals = run, .length = @intCast(cur_len), .distance = @intCast(cur_dist) };
            count += 1;
            run = 0;
            pending += 1;
            skipInside(full_window, hc, h, p, cur_len);
            p += cur_len;
            cur_len = 0;
        }
        if (count >= b.seqs_max or pending >= split.check_every or (keeps and c.literalsFull())) {
            b.n = count;
            c.run = run;
            c.pending = pending;
            const ended = c.maybeEnd(p);
            count = b.n;
            run = c.run;
            pending = c.pending;
            if (ended) return;
        }
    }
}

/// Literals only.
pub fn huffmanOnly(c: anytype, h: match.History) void {
    const stop = if (@TypeOf(c.*).keeps_literals) c.stop() else h.in.len;
    var p = c.b.p;
    defer c.b.p = p;
    while (p < stop) {
        c.literal(h.in[p]);
        p += 1;
        if (c.maybeEndLiteral(p)) return;
    }
}

/// Runs: matches at distance one only, never reaching before `first`
/// (the stream's first byte).
pub fn rle(c: anytype, h: match.History, first: usize) void {
    const in = h.in;
    const stop = if (@TypeOf(c.*).keeps_literals) c.stop() else in.len;
    var p = c.b.p;
    defer c.b.p = p;
    while (p < stop) {
        if (p > first and in.len - p >= 3) {
            const max = maxLen(in.len, p);
            var len: u32 = 0;
            while (len < max and in[p + len] == in[p - 1]) len += 1;
            if (len >= 3) {
                c.addMatch(len, 1);
                p += len;
                if (c.maybeEnd(p)) return;
                continue;
            }
        }
        c.literal(in[p]);
        p += 1;
        if (c.maybeEndLiteral(p)) return;
    }
}

/// Stored blocks only (level 0): the bytes as they are, a block every
/// 65,535.
pub fn stored(c: anytype) void {
    const stop = c.stop();
    var p = c.b.p;
    defer c.b.p = p;
    while (p < stop) {
        const start: usize = @intCast(c.b.start);
        p = @min(stop, start + c.b.stored_max);
        // The last block is the final one, however long.
        if (p - start == c.b.stored_max and p < c.in.len) {
            c.endBlock(p);
            if (@TypeOf(c.*).keeps_literals) return;
        }
    }
}
