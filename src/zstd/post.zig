//! Splits a parsed block where separate entropy tables cost less. The
//! search is bounded by 300 sequences per partition and 196 cuts.
const builtin = @import("builtin");
const encode = @import("encode.zig");

pub const Plan = struct {
    ends: [197]u32 = undefined,
    count: usize = 0,
};

/// Test builds only: what planning has cost on this thread.
pub const testing = if (builtin.is_test) struct {
    /// Partitions estimated.
    pub threadlocal var estimates: usize = 0;
    /// Partitions looked at for a cut, and the blocks among them.
    pub threadlocal var visited: usize = 0;
    pub threadlocal var blocks: usize = 0;
} else struct {};

/// A partition of 300 sequences or more: where its literals start, and its
/// estimated size.
const Part = struct { from: usize, to: usize, first_lit: usize, size: usize };

const Search = struct {
    p: Plan = .{},
    store: *const encode.SeqStore,
    prev: *const encode.Entropy,
    scratch: *encode.Entropy,
    strategy: encode.Strategy,

    fn estimate(s: *Search, part: *encode.SeqStore) usize {
        if (builtin.is_test) testing.estimates += 1;
        return encode.estimateBlock(part, s.prev, s.scratch, s.strategy);
    }

    fn divide(s: *Search, part: Part) void {
        if (part.to - part.from < least or s.p.count >= 196) return;
        if (builtin.is_test) testing.visited += 1;
        const middle = (part.from + part.to) / 2;
        var left = s.store.chunk(part.first_lit, part.from, middle);
        const middle_lit = part.first_lit + left.lit_len;
        var right = s.store.chunk(middle_lit, middle, part.to);
        const first = s.estimate(&left);
        const second = s.estimate(&right);
        if (first + second >= part.size) return;
        s.divide(.{ .from = part.from, .to = middle, .first_lit = part.first_lit, .size = first });
        if (s.p.count >= 196) return;
        s.p.ends[s.p.count] = @intCast(middle);
        s.p.count += 1;
        s.divide(.{ .from = middle, .to = part.to, .first_lit = middle_lit, .size = second });
    }
};

/// Sequences a partition has at least before it is cut.
const least = 300;

/// Partition ends in sequence indices, including the whole block's end.
pub fn plan(store: *const encode.SeqStore, prev: *const encode.Entropy, scratch: *encode.Entropy, strategy: encode.Strategy) Plan {
    var s: Search = .{ .store = store, .prev = prev, .scratch = scratch, .strategy = strategy };
    if (store.count >= least) {
        if (builtin.is_test) testing.blocks += 1;
        var whole = store.chunk(0, 0, store.count);
        s.divide(.{ .from = 0, .to = store.count, .first_lit = 0, .size = s.estimate(&whole) });
    }
    s.p.ends[s.p.count] = @intCast(store.count);
    s.p.count += 1;
    return s.p;
}
