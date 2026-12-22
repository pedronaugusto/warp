//! COVER segment selection. Exact d-mers use an open-addressed dictionary;
//! fast selection counts hashed d-mers instead. Sliding windows count each
//! d-mer once, and selected d-mers leave the scoring distribution.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// Test builds only: what selection has cost on this thread.
pub const testing = if (builtin.is_test) struct {
    /// The d-mers scored.
    pub threadlocal var visited: usize = 0;
} else struct {};

/// The fewest window starts a stretch of a longer sample has.
const stretch_min = 4096;

pub const Model = struct {
    ids: []u32,
    frequencies: []u32,
    original: []u32,
    occurrences: []u32,
    keys: []u64,
    /// `select`'s, at most one per `stretch_min` d-mers of a sample.
    stretches: []Stretch,
    samples: []const []const u8,
    d: usize,
    mask: usize,

    pub fn init(gpa: Allocator, samples: []const []const u8, d: usize, exact: bool) Allocator.Error!Model {
        var total: usize = 0;
        var stretch_count: usize = 0;
        for (samples) |sample| {
            total += sample.len;
            if (sample.len >= d) stretch_count += (sample.len - d) / stretch_min + 1;
        }
        const slots = if (exact) std.math.ceilPowerOfTwo(usize, @max(64, total * 2)) catch return error.OutOfMemory else 1 << 20;
        const ids = try gpa.alloc(u32, total);
        errdefer gpa.free(ids);
        const frequencies = try gpa.alloc(u32, slots);
        errdefer gpa.free(frequencies);
        const original = try gpa.alloc(u32, slots);
        errdefer gpa.free(original);
        const occurrences = try gpa.alloc(u32, slots);
        errdefer gpa.free(occurrences);
        const keys = try gpa.alloc(u64, if (exact) slots else 0);
        errdefer gpa.free(keys);
        const stretches = try gpa.alloc(Stretch, stretch_count);
        errdefer gpa.free(stretches);
        @memset(frequencies, 0);
        @memset(ids, std.math.maxInt(u32));
        const m: Model = .{ .ids = ids, .frequencies = frequencies, .original = original, .occurrences = occurrences, .keys = keys, .stretches = stretches, .samples = samples, .d = d, .mask = slots - 1 };
        var base: usize = 0;
        for (samples) |sample| {
            if (sample.len >= d) for (0..sample.len - d + 1) |at| {
                const key = dmer(sample[at..][0..d]);
                var slot = @as(usize, @intCast((key *% 0xcf1bbcdc_b7a56463) >> 32)) & m.mask;
                if (exact) {
                    while (frequencies[slot] != 0 and keys[slot] != key) slot = (slot + 1) & m.mask;
                    keys[slot] = key;
                }
                ids[base + at] = @intCast(slot);
                frequencies[slot] +|= 1;
            };
            base += sample.len;
        }
        @memcpy(original, frequencies);
        return m;
    }

    pub fn deinit(m: *Model, gpa: Allocator) void {
        gpa.free(m.stretches);
        gpa.free(m.keys);
        gpa.free(m.occurrences);
        gpa.free(m.original);
        gpa.free(m.frequencies);
        gpa.free(m.ids);
        m.* = undefined;
    }

    /// The windows that start in one stretch of a sample. No selection raises
    /// a window's score, so the best one a stretch had bounds what it has.
    const Stretch = struct {
        /// The best score when last looked at; more than any before that.
        bound: u64 = std.math.maxInt(u64),
        /// Where in the sample the window of that score starts.
        at: u32 = 0,
        /// The segment, counted from 1, it was last looked at for.
        round: u32 = 0,
        sample: u32,
        /// The sample's place in `ids`, and there the window starts, `first`
        /// to before `end`.
        base: u32,
        first: u32,
        end: u32,

        /// The order segments are taken in: by score, then as they stand.
        fn before(a: Stretch, b: Stretch) bool {
            return if (a.bound != b.bound) a.bound > b.bound else a.first < b.first;
        }

        /// Move the stretch at `start` down a heap, where the first comes
        /// before every other, to its place.
        fn sink(heap: []Stretch, start: usize) void {
            const moved = heap[start];
            var at = start;
            while (2 * at + 1 < heap.len) {
                var child = 2 * at + 1;
                if (child + 1 < heap.len and heap[child + 1].before(heap[child])) child += 1;
                if (!heap[child].before(moved)) break;
                heap[at] = heap[child];
                at = child;
            }
            heap[at] = moved;
        }
    };

    /// The samples cut into stretches of `len` window starts, none looked at:
    /// in their order, which is a heap's.
    fn cut(m: *Model, len: usize) []Stretch {
        var count: usize = 0;
        var base: usize = 0;
        for (m.samples, 0..) |sample, s| {
            defer base += sample.len;
            if (sample.len < m.d) continue;
            const end = base + sample.len - m.d + 1;
            var first = base;
            while (first < end) : (count += 1) {
                const next = first + @min(len, end - first);
                m.stretches[count] = .{ .sample = @intCast(s), .base = @intCast(base), .first = @intCast(first), .end = @intCast(next) };
                first = next;
            }
        }
        return m.stretches[0..count];
    }

    /// The best window of `k` bytes, or of its whole sample, that starts in
    /// the stretch; the first of equal ones.
    fn look(m: *Model, stretch: *Stretch, k: usize) void {
        stretch.bound = 0;
        const sample = m.samples[stretch.sample];
        const dmers = @min(sample.len, k) - m.d + 1;
        const first = stretch.first - stretch.base;
        const all = m.ids[stretch.base..][0 .. sample.len - m.d + 1];
        const end = @min(stretch.end - stretch.base, all.len - dmers + 1);
        if (first >= end) return;
        const ids = all[first .. end - 1 + dmers];
        if (builtin.is_test) testing.visited += ids.len;
        var score: u64 = 0;
        for (ids, 0..) |id, at| {
            if (m.occurrences[id] == 0) score += m.frequencies[id];
            m.occurrences[id] += 1;
            if (at >= dmers) {
                const old = ids[at - dmers];
                m.occurrences[old] -= 1;
                if (m.occurrences[old] == 0) score -= m.frequencies[old];
            }
            if (at + 1 >= dmers and score > stretch.bound) {
                stretch.bound = score;
                stretch.at = @intCast(first + at + 1 - dmers);
            }
        }
        for (ids[ids.len - dmers ..]) |id| m.occurrences[id] -= 1;
    }

    /// Greedy coverage into `out`, strongest segments at the end, where
    /// dictionary matches find them first. Returns the selected byte count.
    /// Only a stretch whose bound comes first is looked at again: once it
    /// still does, it has the best segment there is.
    pub fn select(m: *Model, out: []u8, k: usize) usize {
        @memcpy(m.frequencies, m.original);
        @memset(m.occurrences, 0);
        // Long enough that the window reaching past a stretch adds a quarter.
        const heap = m.cut(@max(stretch_min, 4 *| k));
        var cursor = out.len;
        var width = k;
        var round: u32 = 0;
        while (cursor >= m.d and heap.len != 0) {
            round += 1;
            if (cursor < width) {
                // Other windows, but where one holds its whole sample still.
                width = cursor;
                for (heap) |*stretch| if (m.samples[stretch.sample].len > width) {
                    stretch.bound = std.math.maxInt(u64);
                };
                var at = heap.len / 2;
                while (at > 0) {
                    at -= 1;
                    Stretch.sink(heap, at);
                }
            }
            while (heap[0].round != round) {
                m.look(&heap[0], width);
                heap[0].round = round;
                Stretch.sink(heap, 0);
            }
            const best = heap[0];
            if (best.bound == 0) break;
            const sample = m.samples[best.sample];
            const len = @min(sample.len, width);
            cursor -= len;
            @memcpy(out[cursor..][0..len], sample[best.at..][0..len]);
            for (m.ids[best.base + best.at ..][0 .. len - m.d + 1]) |id| m.frequencies[id] = 0;
        }
        const len = out.len - cursor;
        @memmove(out[0..len], out[cursor..]);
        return len;
    }
};

fn dmer(bytes: []const u8) u64 {
    var value: u64 = 0;
    for (bytes, 0..) |b, i| value |= @as(u64, b) << @intCast(8 * i);
    return value;
}
