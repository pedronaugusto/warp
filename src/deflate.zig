//! The DEFLATE (RFC 1951) encode engine: levels 0-12 and zlib's
//! strategies, into a bit writer, over a whole input at once or over a
//! streaming window that moves on.
//!
//! The engine parses positions into blocks and writes each block when it
//! ends. It stops wherever its caller asks (after a block, or where the
//! bytes at hand end) and resumes there, so the same input gives the same
//! bytes however it arrives.

const std = @import("std");
const aegis = @import("aegis");
const match = @import("match.zig");
const block = @import("deflate/block.zig");
const parse_ = @import("deflate/parse.zig");
const optimal = @import("deflate/optimal.zig");

/// How matches are chosen, beside the level (zlib's strategies).
pub const Strategy = enum {
    default,
    /// Matches shorter than six bytes are not taken: for data that is
    /// mostly small, noisy values with some repetition, like PNG rows.
    filtered,
    /// No matches: Huffman codes over literals only.
    huffman_only,
    /// Matches at distance one only: runs.
    rle,
    /// No dynamic codes: blocks are fixed-code or stored.
    fixed,
};

/// The bytes past a position that searching it may read.
pub const lookahead = parse_.lookahead;

const Parser = enum { stored, fastest, greedy, lazy, optimal };

const Level = struct {
    parser: Parser,
    /// Chain links followed per search; a lazy parser's look at the next
    /// position follows half as many.
    depth: u32 = 0,
    /// A match this long ends a search, and is taken without looking past
    /// it.
    nice: u32 = 0,
    /// A shorter match is held back while a lazy parser looks at the next
    /// position; null: `nice`.
    lazy: ?u32 = null,
    /// The near-optimal parser's search and passes.
    optimal: optimal.Params = undefined,
};

/// Each level's parser and search bounds. Levels 1-9: the least search
/// that keeps every level's output no larger than zlib's at that level, on
/// every kind of input in the size corpus and on the benchmark corpora.
/// Levels 10-12: the reference's near-optimal parse and its parameters.
const levels = [13]Level{
    .{ .parser = .stored },
    .{ .parser = .fastest },
    .{ .parser = .greedy, .depth = 6, .nice = 10 },
    .{ .parser = .greedy, .depth = 12, .nice = 14 },
    .{ .parser = .lazy, .depth = 8, .nice = 16 },
    .{ .parser = .lazy, .depth = 32, .nice = 64 },
    .{ .parser = .lazy, .depth = 96, .nice = 192 },
    .{ .parser = .lazy, .depth = 192, .nice = 258 },
    .{ .parser = .lazy, .depth = 1024, .nice = 258 },
    .{ .parser = .lazy, .depth = 4096, .nice = 258 },
    .{ .parser = .optimal, .optimal = .{ .depth = 35, .nice = 75, .passes = 2, .min_improvement = 32, .min_bits_earlier = 32, .fixed_max = 1000 } },
    .{ .parser = .optimal, .optimal = .{ .depth = 100, .nice = 150, .passes = 4, .min_improvement = 16, .min_bits_earlier = 16, .fixed_max = 1000 } },
    .{ .parser = .optimal, .optimal = .{ .depth = 300, .nice = 258, .passes = 10, .min_improvement = 1, .min_bits_earlier = 0, .fixed_max = 10000 } },
};

/// The near-optimal parser's blocks: the reference's length for a whole input,
/// a shorter one for a stream (its memory is per stream).
const optimal_block = 300_000;
const optimal_stream_block = 65536;
const min_block = 5000;

/// The table sizes' upper bounds, in bits.
const hash4_bits_max = 16;
const hash3_bits_max = 15;
const ht_bits_max = 15;
/// Sequences per block at most: blocks end when the buffer fills.
const sequences_max = 16384;
/// Level 1 ends a block at this many: its blocks are short, and so its
/// buffer.
const fast_sequences_max = 8192;

/// Which matchfinder a level uses.
pub const Finder = enum { none, table, chains, trees };

fn finder(level: u4, strategy: Strategy) Finder {
    if (levels[@min(level, 12)].parser == .stored) return .none;
    switch (strategy) {
        .huffman_only, .rle => return .none,
        else => {},
    }
    return switch (levels[@min(level, 12)].parser) {
        .stored => .none,
        .fastest => .table,
        .greedy, .lazy => .chains,
        .optimal => .trees,
    };
}

/// What a parse call is to do with the end of the bytes at hand.
pub const End = enum {
    /// More bytes follow: search only positions whose bytes are all here.
    more,
    /// Parse to the end and write the block there, not final (a flush).
    flush,
    /// Parse to the end and write the final block.
    final,
};

/// Whether a parse call wrote a block and should be called again, or
/// parsed everything it could.
pub const Progress = enum { block, done };

/// The engine over DEFLATE's 32 KiB window.
pub const Engine = EngineFor(match.window);

/// The engine's tables, in memory the caller gives, and the parse, over a
/// window of `window` bytes, a power of two: DEFLATE's 32 KiB, or
/// GDeflate's 64 KiB, which its distance codes reach.
pub fn EngineFor(comptime window: u32) type {
    return struct {
        const Self = @This();
        const HashChains = match.HashChainsFor(window);
        const HashTable = match.HashTableFor(window);
        const BinaryTrees = match.BinaryTreesFor(window);

        /// What the engine needs, in table sizes and buffer lengths.
        pub const Sizes = struct {
            hash4_bits: u5 = 0,
            hash3_bits: u5 = 0,
            ht_bits: u5 = 0,
            tree_bits: u5 = 0,
            /// The farthest a match reaches, a power of two.
            window: usize = window,
            sequences: usize = 0,
            /// Literals kept apart from the input (streaming), at most.
            literals: usize = 0,
            table: bool = false,
            chains: bool = false,
            trees: bool = false,
            /// The near-optimal parser's matches kept and graph nodes (whose
            /// memory the sequences reuse), its block's length, and the bytes its
            /// statistics scan at a block's start.
            cache: usize = 0,
            nodes: usize = 0,
            block_max: usize = 0,
            scan: usize = 0,

            /// For whole inputs of at most `max_input` bytes (null: any) at `level`
            /// and `strategy`. A longer input is cut into blocks of `min_block`
            /// bytes or more, as `Compressor.bound` counts them; the near-optimal
            /// parser's may be shorter where they keep over five matches a
            /// position, and those compress.
            pub fn of(level: u4, strategy: Strategy, max_input: ?usize) Sizes {
                const lv = levels[@min(level, 12)];
                const n = max_input orelse std.math.maxInt(usize);
                // Tables twice the input's size in entries, and at least 1 KiB.
                const fit: u5 = @intCast(@min(31, std.math.log2_int_ceil(usize, @max(n, 2)) + 1));
                var s: Sizes = .{};
                if (lv.parser == .stored) return s;
                const most: usize = if (lv.parser == .fastest) fast_sequences_max else sequences_max;
                s.sequences = @min(most, @max(n, min_block) / 3 + 2);
                switch (finder(level, strategy)) {
                    .none => {},
                    .table => {
                        s.table = true;
                        s.ht_bits = @max(10, @min(ht_bits_max, fit));
                    },
                    .chains => {
                        s.chains = true;
                        s.hash4_bits = @max(10, @min(hash4_bits_max, fit));
                        s.hash3_bits = @max(10, @min(hash3_bits_max, fit));
                    },
                    .trees => {
                        s.trees = true;
                        s.tree_bits = @intCast(@max(10, @min(16, @as(u6, fit) + 2)));
                        const longest_block = optimal_block + min_block + match.max_match;
                        const longest = @min(@max(n, min_block + match.max_match), longest_block);
                        // A block past `max_input` may run over by a long match.
                        s.optimalSizes(@min(optimal_block, longest - match.max_match), longest, @max(5 * min_block, matchesMax(optimal_block, @min(n, longest_block))), 4096);
                    },
                }
                return s;
            }

            /// The near-optimal matches a block of `block_max` keeps, at most
            /// `longest` bytes long: five a position on average, or every one
            /// a short block has.
            fn matchesMax(block_max: usize, longest: usize) usize {
                return @min(5 * block_max, longest * (BinaryTrees.max_matches + 1));
            }

            /// The near-optimal parser's: blocks of `block_max`, at most `longest`
            /// bytes long, keeping `matches`.
            fn optimalSizes(s: *Sizes, block_max: usize, longest: usize, matches: usize, scan: usize) void {
                s.block_max = block_max;
                s.scan = scan;
                s.nodes = longest + match.max_match + 1;
                // A block ends when its matches are kept. Past that, room for
                // one position's matches and a long match's skipped positions.
                s.cache = matches + BinaryTrees.max_matches + match.max_match;
                s.sequences = 0;
            }

            /// The matches a near-optimal block keeps before it ends.
            pub fn cacheLimit(s: Sizes) usize {
                return s.cache - BinaryTrees.max_matches - match.max_match;
            }

            /// For a stream over a window of 2^`window_bits` with hash tables of
            /// 2^`hash_bits` entries, whose level may change to any of 1-9, or of
            /// 1-12 with `optimal`: every matchfinder those levels use, in one
            /// region.
            pub fn stream(window_bits: u4, hash_bits: u5, with_optimal: bool) Sizes {
                const span = @as(usize, 1) << window_bits;
                var s: Sizes = .{
                    .hash4_bits = hash_bits,
                    .hash3_bits = hash_bits - 2,
                    .ht_bits = hash_bits,
                    .window = span,
                    // Blocks of up to 4,096 matches and 16 KiB of literals (zlib's
                    // 16,384 symbols at its default memLevel), less in a small
                    // window.
                    .sequences = @min(4096, @max(512, span / 2)),
                    .literals = @min(16384, @max(4096, span * 4)),
                    .table = true,
                    .chains = true,
                };
                if (with_optimal) {
                    const sequences = s.sequences;
                    s.trees = true;
                    s.tree_bits = hash_bits;
                    const block_max = @min(optimal_stream_block, span);
                    const longest = @min(2 * span + lookahead, block_max + min_block + match.max_match);
                    s.optimalSizes(block_max, longest, matchesMax(block_max, longest), lookahead - 1);
                    s.literals = @max(s.literals, longest);
                    // The other levels' sequences lie over the nodes too.
                    aegis.assert.invariant(s.nodes >= sequences, "s.nodes >= sequences");
                }
                return s;
            }

            /// The engine's parts for these sizes.
            pub fn counts(s: Sizes) aegis.parts.Counts(Parts) {
                return .{
                    .finders = .{
                        .chains = if (s.chains) HashChains.counts(s.hash4_bits, s.hash3_bits, s.window) else null,
                        .table = if (s.table) HashTable.counts(s.ht_bits) else null,
                        .trees = if (s.trees) BinaryTrees.counts(s.tree_bits, s.tree_bits, s.window) else null,
                    },
                    .optimal = if (s.nodes != 0) .{ .path = .{ .nodes = s.nodes, .seqs = s.nodes }, .cache = s.cache } else null,
                    .seqs = s.sequences,
                    .lits = s.literals,
                };
            }
        };

        /// The engine's tables, as parts of one block (`aegis.parts`), which
        /// the compressors nest in theirs.
        pub const Parts = struct {
            /// The matchfinders overlap: one of them is in use at a time.
            finders: struct {
                pub const arrangement: aegis.parts.Arrangement = .overlap;
                chains: ?HashChains.Parts,
                table: ?HashTable.Parts,
                trees: ?BinaryTrees.Parts,
            },
            /// The near-optimal parser's state, nodes and matches; its
            /// blocks' sequences lie over the nodes.
            optimal: ?struct {
                state: *optimal.State,
                /// A block's graph and, over its memory, the sequences made
                /// from its path (`optimal.emitPath`) or by the other parsers.
                path: struct {
                    pub const arrangement: aegis.parts.Arrangement = .overlap;
                    nodes: []optimal.Node,
                    seqs: []block.Sequence,
                },
                cache: []optimal.Match,
            },
            /// The other parsers' sequences.
            seqs: []block.Sequence,
            lits: []u8,
        };

        sizes: Sizes,
        hc: HashChains,
        ht: HashTable,
        bt: BinaryTrees,
        /// Present in caller storage only when near-optimal parsing is available.
        opt: *optimal.State,
        b: parse_.Builder,
        level: Level = levels[6],
        strategy: Strategy = .default,
        /// The matchfinder in use.
        finder: Finder = .none,
        /// The stream's first byte: a run never reaches before it.
        first: usize = 0,
        /// Where the bytes a match may reach begin: the history's first, or
        /// the last `forget`'s position.
        floor: isize = 0,
        /// The history's positions before this are in the matchfinder; the
        /// last few wait for the input's first bytes, which their hashes read.
        primed: isize = 0,
        /// Where the positions in the matchfinder begin; null once the bytes
        /// of some slid away, and before its tables are first cleared.
        since: ?usize = null,
        /// The matchfinder `empty` left without a position.
        emptied: Finder = .none,

        /// The engine over its parts, placed for `sizes.counts()`.
        pub fn fromParts(p: Parts, sizes: Sizes) Self {
            var e: Self = .{ .sizes = sizes, .hc = undefined, .ht = undefined, .bt = undefined, .opt = undefined, .b = .{ .seqs = p.seqs, .seqs_max = p.seqs.len, .lits = p.lits } };
            if (p.finders.chains) |c| e.hc = .fromParts(c);
            if (p.finders.table) |t| {
                e.ht = .fromParts(t);
                e.ht.window = @intCast(sizes.window);
            }
            if (p.finders.trees) |t| {
                e.bt = .fromParts(t);
                e.bt.window = @intCast(sizes.window);
            }
            if (p.optimal) |o| {
                e.opt = o.state;
                e.opt.* = .{
                    .nodes = o.path.nodes,
                    .cache = o.cache,
                    .cache_limit = sizes.cacheLimit(),
                    .block_max = sizes.block_max,
                    .scan = sizes.scan,
                };
                // A block's sequences are made from its path, over the nodes'
                // memory (see `optimal.emitPath`); the other parsers' fit too.
                e.b.seqs = o.path.seqs;
                e.b.seqs_max = e.b.seqs.len;
            }
            return e;
        }

        /// Start a stream at position `first` of `h` (a whole input, its
        /// dictionary before it at negative positions; or a streaming window,
        /// the history before `first`), at `level` and `strategy`. The tables
        /// in use are cleared as far as `fit` positions need.
        pub fn start(e: *Self, h: match.History, first: usize, fit: usize, level: u4, strategy: Strategy) void {
            e.setLevel(level, strategy);
            e.first = first;
            e.floor = -@as(isize, @intCast(h.dict.len));
            e.learn(h, first, fit);
        }

        /// Start a stream at position `first` of `h`, the bytes' end, whose
        /// matches reach into the window before it. The matchfinder is kept
        /// where it has every position before `first`; where the last stream
        /// was left with bytes not parsed, it learns the window again.
        pub fn goOn(e: *Self, h: match.History, first: usize) void {
            e.first = first;
            if (e.b.p < first) {
                e.floor = @max(e.floor, @as(isize, @intCast(first -| e.sizes.window)));
                return e.learn(h, first, std.math.maxInt(usize));
            }
            e.b.restart(first);
            if (e.sizes.nodes != 0) e.opt.restart(first);
            e.primed = @intCast(first);
        }

        /// The level and strategy from position `b.p` of `h` on, where no
        /// block is in the making: a new matchfinder learns the positions
        /// before it that a match may reach.
        pub fn changeLevel(e: *Self, h: match.History, level: u4, strategy: Strategy) void {
            const before = e.finder;
            e.setLevel(level, strategy);
            if (e.finder == before) return;
            // `prime` goes as far as `first`.
            const first = e.first;
            defer e.first = first;
            e.first = e.b.p;
            e.learn(h, e.b.p, std.math.maxInt(usize));
        }

        /// Before a stream that starts over: where the matchfinder holds few
        /// positions, take each out by its bytes in `in`, the window as the
        /// last stream left it, so that `start` need not clear the tables.
        /// The next call is `start`, with the same `fit`.
        pub fn empty(e: *Self, in: []const u8) void {
            if (e.takeOut(in)) e.emptied = e.finder;
        }

        /// Every position out of the matchfinder, where they are few; whether
        /// they were.
        fn takeOut(e: *Self, in: []const u8) bool {
            const since = e.since orelse return false;
            const bytes = in[since..];
            return switch (e.finder) {
                .none => false,
                .table => e.ht.takeOut(bytes),
                .chains => e.hc.takeOut(bytes),
                .trees => e.bt.takeOut(bytes),
            };
        }

        /// The matchfinder in use cleared and primed from `floor` to `first`,
        /// and the parsers at `p`.
        fn learn(e: *Self, h: match.History, p: usize, fit: usize) void {
            e.b.restart(p);
            const lowest = e.floor;
            const emptied = e.finder == e.emptied;
            e.emptied = .none;
            e.since = std.math.cast(usize, lowest);
            // Tables twice the positions' count in entries, at least 1 KiB,
            // at most what was laid out.
            const fit_bits: u5 = @intCast(@max(10, @min(31, std.math.log2_int_ceil(usize, @max(fit, 2)) + 1)));
            switch (e.finder) {
                .none => {},
                .table => {
                    const bits_ = @min(e.sizes.ht_bits, fit_bits);
                    if (emptied) e.ht.restart(lowest) else e.ht.reset(lowest, bits_);
                },
                .chains => if (emptied) e.hc.restart(lowest) else e.hc.reset(lowest, @min(e.sizes.hash4_bits, fit_bits), @min(e.sizes.hash3_bits, fit_bits)),
                .trees => {
                    // Four times the positions in entries: the trees keep
                    // the reference's sizes on whole inputs, a small input clears
                    // little.
                    const bits_: u5 = @intCast(@min(e.sizes.tree_bits, @as(u6, fit_bits) + 2));
                    if (emptied) e.bt.restart(lowest) else e.bt.reset(lowest, bits_, bits_);
                },
            }
            if (e.sizes.nodes != 0) e.opt.restart(p);
            e.primed = lowest;
            e.prime(h, true);
        }

        /// The level and strategy from the next block on.
        pub fn setLevel(e: *Self, level_in: u4, strategy: Strategy) void {
            aegis.assert.invariant(finder(level_in, strategy) != .trees or e.sizes.nodes != 0, "finder(level_in, strategy) != .trees or e.sizes.nodes != 0");
            const level = level_in;
            e.level = levels[@min(level, 12)];
            e.strategy = strategy;
            e.finder = finder(level, strategy);
            e.b.kinds = if (e.level.parser == .stored) .stored_only else if (strategy == .fixed) .no_dynamic else if (e.level.parser == .optimal) .optimal else .any;
            if (e.finder == .trees) {
                e.opt.min_take = if (strategy == .filtered) 6 else match.min_match;
                e.opt.fixed_only = strategy == .fixed;
            }
        }

        /// More cost-model iterations, without changing the level's search.
        pub fn setPasses(e: *Self, passes: u32) void {
            aegis.assert.invariant(passes > 0, "passes > 0");
            if (e.level.parser != .optimal) return;
            e.level.optimal.passes = passes;
            e.level.optimal.min_improvement = 0;
            e.level.optimal.min_bits_earlier = 0;
        }

        /// The search's bounds (`Level`'s) in place of the level's own, for
        /// the C stream ABI: until the level changes or a stream starts.
        pub fn tune(e: *Self, depth: u32, nice: u32, lazy: u32) void {
            // A search follows a link before it counts it.
            e.level.depth = @max(1, depth);
            e.level.nice = nice;
            e.level.lazy = lazy;
        }

        /// Insert the history's positions not yet in the matchfinder, those
        /// with four bytes at hand to hash.
        fn prime(e: *Self, h: match.History, final: bool) void {
            // The last positions before the stream hash bytes of it too; a tree
            // also compares the bytes after a position, which must all be here
            // (or the input end there) for the tree to come out the same.
            const reach: isize = if (e.finder != .trees) 4 else if (final) BinaryTrees.required else lookahead;
            const last: isize = @min(@as(isize, @intCast(e.first)) - 1, @as(isize, @intCast(h.in.len)) - reach);
            if (last < e.primed) return;
            const count: u32 = @intCast(last - e.primed + 1);
            switch (e.finder) {
                .none => {},
                .table => e.ht.prime(h, e.primed, count),
                .chains => e.hc.prime(h, e.primed, count),
                .trees => e.bt.prime(h, e.primed, count, e.level.optimal.depth),
            }
            e.primed = last + 1;
        }

        /// Forget the history, whose bytes and those since are in `in`: no
        /// match reaches before the next position.
        pub fn forget(e: *Self, in: []const u8) void {
            if (!e.takeOut(in)) switch (e.finder) {
                .none => {},
                .table => e.ht.forget(),
                .chains => e.hc.forget(),
                .trees => e.bt.forget(),
            };
            e.first = e.b.p;
            e.floor = @intCast(e.b.p);
            e.primed = e.floor;
            e.since = e.b.p;
        }

        /// The bytes moved back `n`: a streaming window slid.
        pub fn slide(e: *Self, n: usize) void {
            e.b.slide(n);
            e.first -|= n;
            if (e.since) |since| e.since = if (since >= n) since - n else null;
            e.floor = @max(0, e.floor - @as(isize, @intCast(n)));
            // Positions that slide out unprimed are gone.
            e.primed = @max(0, e.primed - @as(isize, @intCast(n)));
            if (e.sizes.nodes != 0) e.opt.slide(n);
            switch (e.finder) {
                .none => {},
                .table => e.ht.slide(n),
                .chains => e.hc.slide(n),
                .trees => e.bt.slide(n),
            }
        }

        /// Parse from where the last call stopped, writing blocks to `w`; stop
        /// after a block, or where `end` says. With `keep_literals` the
        /// literals are kept apart (the bytes will move on before a block is
        /// written).
        pub fn parse(e: *Self, comptime keep_literals: bool, h: match.History, w: anytype, end: End) Progress {
            if (e.primed < e.first) e.prime(h, end != .more);
            // Whole inputs keep hot counts and split state in a local builder;
            // a stream keeps the same state in its resumable engine.
            var whole: parse_.Builder = if (!keep_literals) e.b else undefined;
            const b = if (keep_literals) &e.b else &whole;
            defer if (!keep_literals) {
                e.b = whole;
            };
            var c: parse_.Cursor(keep_literals, @TypeOf(w.*)) = .init(b, w, h.in, end != .more);
            defer c.save();
            b.ended = false;
            // Without a dictionary every position is in the input, and its
            // loads need no check; over the full window the chains' mask is a
            // constant.
            const full = e.sizes.window == window;
            // The whole-input builder is local to this call: keep dispatch in
            // the same function so its hot stores cannot alias finder tables.
            const modifier: std.lang.CallModifier = if (keep_literals) .auto else .always_inline;
            if (h.dict.len != 0) {
                @call(modifier, run, .{ e, true, true, &c, h });
            } else if (full) @call(modifier, run, .{ e, false, true, &c, h }) else @call(modifier, run, .{ e, false, false, &c, h });
            if (b.ended) return .block;
            if (e.level.parser == .optimal and e.strategy != .huffman_only and e.strategy != .rle) {
                if (end != .more) optimal.finish(&c, e.opt, h, end == .final, e.level.optimal);
                return .done;
            }
            switch (end) {
                .more => {},
                .flush => if (@as(isize, @intCast(b.p)) > b.start) c.write(b.p, false),
                .final => c.write(b.p, true),
            }
            return .done;
        }

        /// Write the block in the making at the parse position, not final.
        pub fn endBlock(e: *Self, w: anytype, h: match.History) void {
            var c: parse_.Cursor(true, @TypeOf(w.*)) = .init(&e.b, w, h.in, false);
            defer c.save();
            if (e.level.parser == .optimal and e.strategy != .huffman_only and e.strategy != .rle) {
                optimal.finish(&c, e.opt, h, false, e.level.optimal);
            } else if (@as(isize, @intCast(e.b.p)) > e.b.start) c.write(e.b.p, false);
        }

        fn run(e: *Self, comptime dictionary: bool, comptime full_window: bool, c: anytype, h: match.History) void {
            const lv = e.level;
            const params: parse_.Params = .{ .depth = lv.depth, .nice = lv.nice, .lazy = lv.lazy orelse lv.nice };
            const min_len: u32 = if (e.strategy == .filtered) 6 else 3;
            // Level 0 stores, whatever the strategy.
            if (lv.parser == .stored) return parse_.stored(c);
            switch (e.strategy) {
                .huffman_only => return parse_.huffmanOnly(c, h),
                .rle => return parse_.rle(c, h, e.first),
                .default, .filtered, .fixed => {},
            }
            switch (lv.parser) {
                .stored => unreachable,
                .fastest => {
                    // A whole-input finder owns only its table descriptors and base.
                    // Keep those beside the local builder so table writes cannot
                    // alias the engine and reload its descriptors on each probe.
                    var local: HashTable = if (!@TypeOf(c.*).keeps_literals) e.ht else undefined;
                    const ht = if (@TypeOf(c.*).keeps_literals) &e.ht else &local;
                    parse_.fastest(dictionary, full_window, c, ht, h);
                    if (!@TypeOf(c.*).keeps_literals) e.ht = local;
                },
                .greedy => {
                    var local: HashChains = if (!@TypeOf(c.*).keeps_literals) e.hc else undefined;
                    const hc = if (@TypeOf(c.*).keeps_literals) &e.hc else &local;
                    parse_.greedy(dictionary, full_window, c, hc, h, params, min_len);
                    if (!@TypeOf(c.*).keeps_literals) e.hc = local;
                },
                .lazy => {
                    var local: HashChains = if (!@TypeOf(c.*).keeps_literals) e.hc else undefined;
                    const hc = if (@TypeOf(c.*).keeps_literals) &e.hc else &local;
                    parse_.lazy(dictionary, full_window, c, hc, h, params, min_len);
                    if (!@TypeOf(c.*).keeps_literals) e.hc = local;
                },
                .optimal => @call(.never_inline, optimal.parse, .{ dictionary, full_window, c, e.opt, &e.bt, h, lv.optimal }),
            }
        }

        /// One complete raw DEFLATE stream of `in` into `w`, whose matches may
        /// reach into the last 32 KiB of `dictionary`. `w` is DEFLATE's bit
        /// writer, or a writer of DEFLATE's blocks in another layout
        /// (`parse.Cursor`).
        pub fn compressPasses(e: *Self, in: []const u8, dictionary: []const u8, w: anytype, level: u4, strategy: Strategy, passes: ?u32) void {
            const h: match.History = .{ .in = in, .dict = dictionary[dictionary.len -| window..] };
            // Small inputs use the tables' first entries only.
            e.start(h, 0, in.len + h.dict.len, level, strategy);
            if (passes) |n| e.setPasses(n);
            if (dictionary.len == 0 and e.level.parser == .optimal and
                strategy != .rle and strategy != .huffman_only and e.periodic(in, w)) return;
            while (e.parse(false, h, w, .final) == .block) {}
        }

        /// A verified short period needs no graph search. Keep its identical
        /// matches in one block rather than adding headers at graph boundaries.
        fn periodic(e: *Self, in: []const u8, w: anytype) bool {
            if (in.len < 512) return false;
            const sample = in[0..@min(in.len, 1024)];
            var period: usize = 0;
            for (1..301) |n| {
                if (!std.mem.eql(u8, sample[n..], sample[0 .. sample.len - n])) continue;
                // The sample holds two of any period tried, so each later one it
                // has is a multiple of its first, and ends at the same byte.
                if (std.mem.eql(u8, in[n..], in[0 .. in.len - n])) period = n;
                break;
            }
            if (period == 0) return false;
            var c: parse_.Cursor(false, @TypeOf(w.*)) = .init(&e.b, w, in, true);
            for (in[0..period]) |byte| c.literalUnobserved(byte);
            var at = period;
            const min_len: usize = if (e.strategy == .filtered) 6 else 3;
            while (in.len - at >= min_len) {
                const length = @min(match.max_match, in.len - at);
                c.matchUnobserved(@intCast(length), @intCast(period));
                at += length;
                if (e.b.n == e.b.seqs_max and at < in.len) c.write(at, false);
            }
            for (in[at..]) |byte| c.literalUnobserved(byte);
            c.write(in.len, true);
            return true;
        }
    };
}
