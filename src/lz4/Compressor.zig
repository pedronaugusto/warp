//! LZ4 compression: blocks and frames, with the match state of a level
//! band held in memory taken once. A call clears nothing and allocates
//! nothing; a dictionary given at `init` is indexed there, not by a call.
const Compressor = @This();

const std = @import("std");
const aegis = @import("aegis");
const seq = @import("sequence.zig");
const fast = @import("fast.zig");
const hc = @import("hc.zig");
const adjacent = @import("../adjacent.zig");
const frame = @import("frame.zig");
const XxHash32 = @import("../checksum/xxhash.zig").XxHash32;

/// Private: the fast parser's table.
table: *fast.Table,
/// Private: the chains, LZ4MID's tables and the optimal parser's costs,
/// when `max_level` reaches them.
chains: ?*hc.Chains,
/// Private: the bound dictionary's tables, when there is one.
dictionary: ?Bound,
level: i32,
/// Private: the highest level the state reaches.
top_level: i32,
favor_decompression_speed: bool,
/// Private: the input of the last block, for `history = .previous`.
previous: []const u8 = &.{},
/// Private: whether that block was refused, and then the one before it.
refused: bool = false,
before: []const u8 = &.{},
/// Private: the state that holds `previous`, its positions ending where that
/// block does, so a next one parsed over it goes on from there; for any
/// other, `previous` is indexed again first.
indexed: Indexed = .none,
/// Private: what `init` allocated, freed by `deinit`; null in caller memory.
gpa: ?std.mem.Allocator,
storage: []align(64) u8,

/// Which match state holds the last block written: the fast parser's table,
/// or the chains with LZ4MID's hashes or the chains' own.
pub const Indexed = enum { none, table, mid, chains };

/// A dictionary bound to the tables, made only by the compressor: its fields are internal.
pub const Bound = struct {
    bytes: []const u8,
    table: *fast.Table,
    chains: ?*hc.Chains,
};

/// The fastest level: acceleration 65537.
pub const min_level = -65536;
/// The highest level; higher ones mean this.
pub const max_level = 12;
pub const default_level = 1;

pub const Options = struct {
    /// -65536 to 12 on lz4frame's scale: 1 and below the fast parser
    /// (acceleration 1 - level below 0), 2 LZ4MID, 3-9 hash chains, 10-12
    /// optimal parsing; above 12 means 12.
    level: i32 = default_level,
    /// The highest level `setLevel` may choose: it sizes the state. null:
    /// `level`.
    max_level: ?i32 = null,
    /// Bytes every block may refer back into (`History.dictionary`) and
    /// that frames name; the last 64 KiB count. Borrowed, indexed at `init`
    /// and by a `setLevel` that needs other tables; it must outlive the
    /// compressor.
    dictionary: ?[]const u8 = null,
    /// At levels 10-12, prefer matches that decode faster over the
    /// smallest output (lz4's `favorDecSpeed`).
    favor_decompression_speed: bool = false,
};

/// What a block may refer back into.
pub const History = union(enum) {
    /// Nothing: the block alone.
    none,
    /// The dictionary given at `init`; with none, nothing (as `.none`).
    dictionary,
    /// The last block this compressor wrote, by any call, whose input is
    /// still in place and unchanged (lz4's `_continue`): a run of linked
    /// blocks starts with `.none` or `.dictionary` and goes on with this.
    /// It is the input the block took, which `compressBlockDestSize` says.
    /// A block refused is the last one too, for a caller that stores its
    /// input as it is; but one that gives that input again, from the same
    /// first byte, goes on from the block before it.
    previous,
    /// These bytes, which precede the block; the last 64 KiB count.
    bytes: []const u8,
};

pub const BlockOptions = struct {
    history: History = .none,
};

pub const Error = error{
    /// The output cannot hold the block; none holds one whose positions do
    /// not fit 32 bits, 256 KiB short of 4 GiB.
    OutputTooSmall,
};

/// What `compressBlockDestSize` took and wrote.
pub const Filled = seq.Written;

fn band(level: i32) enum { fast, mid, chains, optimal } {
    return if (level < 2) .fast else if (level == 2) .mid else if (level < 10) .chains else .optimal;
}

/// The state a level's parser searches and leaves its input in.
fn stateOf(level: i32) Indexed {
    return switch (band(level)) {
        .fast => .table,
        .mid => .mid,
        .chains, .optimal => .chains,
    };
}

/// The fast table, the chains a top level past the fast band needs, and a
/// dictionary's own table and chains with its bytes, as parts of one block
/// (`aegis.parts`), which the streaming compressor nests in its own.
pub const Parts = struct {
    table: *align(64) fast.Table,
    chains: ?hc.Chains.Parts,
    dictionary: ?struct { bytes: aegis.parts.Given([]const u8), table: *align(64) fast.Table, chains: ?hc.Chains.Parts },
};
const Block = aegis.parts.Block(Parts);

/// The highest level the compressor is sized for.
fn topLevel(options: Options) i32 {
    return @max(options.level, options.max_level orelse options.level);
}

/// The parts for `options`.
pub fn counts(options: Options) aegis.parts.Counts(Parts) {
    const top = topLevel(options);
    const chained = band(top) != .fast;
    return .{
        .chains = if (chained) hc.Chains.counts(top >= 10) else null,
        .dictionary = if (options.dictionary) |bytes| .{ .bytes = bytes, .chains = if (chained) hc.Chains.counts(false) else null } else null,
    };
}

fn plan(options: Options) Block.Plan {
    return Block.plan(counts(options));
}

/// The bytes `initBuffer` needs for `options`.
pub fn memory(options: Options) usize {
    return (plan(options).size() catch return std.math.maxInt(usize)).raw();
}

pub fn init(gpa: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Compressor {
    var c = assemble(try plan(options).alloc(gpa), options);
    c.gpa = gpa;
    return c;
}

/// A compressor in caller memory, refused when shorter than
/// `memory(options)`.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{BufferTooSmall}!Compressor {
    return assemble(try plan(options).fit(buffer), options);
}

/// The one core of `init` and `initBuffer`: a block holds its parts.
fn assemble(held: Block, options: Options) Compressor {
    var c = fromParts(held.parts(), options);
    c.storage = held.bytes();
    return c;
}

/// A compressor over its parts, placed for `counts(options)`; `deinit`
/// frees nothing.
pub fn fromParts(p: Parts, options: Options) Compressor {
    p.table.* = .empty;
    var attached: ?Bound = null;
    if (p.dictionary) |d| {
        const indexed = fast.load(d.table, d.bytes.value);
        var dict_chains: ?*hc.Chains = null;
        if (d.chains) |parts| {
            const chains = hc.Chains.fromParts(parts);
            chains.load(indexed, band(options.level) == .mid);
            dict_chains = chains;
        }
        attached = .{ .bytes = indexed, .table = d.table, .chains = dict_chains };
    }
    return .{
        .table = p.table,
        .chains = if (p.chains) |parts| hc.Chains.fromParts(parts) else null,
        .dictionary = attached,
        .level = @min(options.level, max_level),
        .top_level = @min(topLevel(options), max_level),
        .favor_decompression_speed = options.favor_decompression_speed,
        .gpa = null,
        .storage = &.{},
    };
}

pub fn deinit(c: *Compressor) void {
    if (c.gpa) |gpa| gpa.free(c.storage);
    c.* = undefined;
}

/// Change the level for the next call; at most `Options.max_level`'s band.
/// Between level 2 and those above it a bound dictionary is indexed again,
/// in the tables the new level searches: its blocks are those of a
/// compressor made at that level.
pub fn setLevel(c: *Compressor, level: i32) void {
    const l = @min(level, max_level);
    aegis.assert.invariant(band(l) == .fast or c.chains != null, "band(l) == .fast or c.chains != null");
    aegis.assert.invariant(band(l) != .optimal or c.top_level >= 10, "band(l) != .optimal or c.top_level >= 10");
    c.level = l;
    if (band(l) == .fast) return;
    const d = c.dictionary orelse return;
    const chains = d.chains orelse aegis.assert.never("plan gives a dictionary's chains with the compressor's, which are there past the fast band");
    if (chains.mid != (band(l) == .mid)) chains.load(d.bytes, band(l) == .mid);
}

/// The longest block `len` bytes compress to.
pub const blockBound = seq.bound;

/// The largest a frame's blocks decode to.
pub const BlockSize = frame.BlockSize;

/// A frame's kind.
pub const Format = enum {
    /// The LZ4 frame format.
    standard,
    /// The legacy format `lz4 -l` and the Linux kernel write: 8 MiB blocks,
    /// always compressed, no checksums, sizes or dictionary; levels below 3
    /// use the fast parser, as `lz4 -l` does.
    legacy,
};

/// What surrounds the compressed blocks. The defaults are the `lz4`
/// command's: 4 MiB independent blocks and a content checksum.
pub const Frame = struct {
    format: Format = .standard,
    block_size: BlockSize = .@"4MiB",
    /// Each block alone; otherwise each refers back into the one before
    /// (smaller, but decoded in order only).
    independent: bool = true,
    block_checksum: bool = false,
    content_checksum: bool = true,
    /// The content's length in the descriptor.
    content_size: bool = true,
    /// Written to the descriptor. The frame refers into the compressor's
    /// dictionary when it has one, named or not.
    dictionary_id: ?u32 = null,

    /// The bytes every block but the last holds.
    pub fn blockLen(f: Frame) usize {
        return switch (f.format) {
            .standard => f.block_size.bytes(),
            .legacy => frame.legacy_block_len,
        };
    }

    /// Whether blocks refer back into the ones before them; a legacy
    /// frame's never do.
    pub fn linked(f: Frame) bool {
        return f.format == .standard and !f.independent;
    }

    /// The descriptor of a frame of `len` bytes of content, null where they
    /// are not known.
    pub fn header(f: Frame, len: ?u64) frame.Header {
        return .{
            .block_size = f.block_size,
            .independent = f.independent,
            .block_checksum = f.block_checksum,
            .content_checksum = f.content_checksum,
            .content_size = if (f.content_size) len else null,
            .dictionary_id = f.dictionary_id,
        };
    }
};

/// The longest frame `compress` writes for `len` bytes: an `out` this long
/// never fails. maxInt(usize) where that is past the address space.
pub fn bound(len: usize, f: Frame) usize {
    switch (f.format) {
        .legacy => {
            const blocks = std.math.divCeil(usize, len, frame.legacy_block_len) catch aegis.assert.never("the divisor is a constant, not zero");
            return 4 +| blocks *| (4 + seq.bound(frame.legacy_block_len));
        },
        .standard => {
            const block_len = f.block_size.bytes();
            const blocks = std.math.divCeil(usize, len, block_len) catch aegis.assert.never("a block size is at least 64 KiB");
            const per_block: usize = 4 + @as(usize, if (f.block_checksum) 4 else 0);
            // A block that does not compress is stored: its own length.
            return frame.max_header_len +| len +| blocks *| per_block +| (4 + 4);
        },
    }
}

/// One complete frame of `in` into `out`; returns its length.
pub fn compress(c: *Compressor, in: []const u8, out: []u8, f: Frame) Error!usize {
    return switch (f.format) {
        .standard => c.standardFrame(in, out, f),
        .legacy => c.legacyFrame(in, out),
    };
}

/// What comes before a frame's first block; its length.
pub fn writeStart(f: Frame, content_len: usize, out: []u8) Error!usize {
    switch (f.format) {
        .standard => {
            const header = f.header(content_len);
            if (out.len < header.len()) return error.OutputTooSmall;
            return header.write(out);
        },
        .legacy => {
            if (out.len < 4) return error.OutputTooSmall;
            std.mem.writeInt(u32, out[0..4], frame.legacy_magic, .little);
            return 4;
        },
    }
}

fn standardFrame(c: *Compressor, in: []const u8, out: []u8, f: Frame) Error!usize {
    var at = try writeStart(f, in.len, out);
    const block_len = f.blockLen();
    var pos: usize = 0;
    while (pos < in.len) {
        const src = in[pos..][0..@min(block_len, in.len - pos)];
        at += try c.frameBlock(src, out[at..], f, pos == 0);
        pos += src.len;
    }
    return at + try frame.writeEnd(out[at..], if (f.content_checksum) XxHash32.hash(0, in) else null);
}

/// One block of a frame with its header and checksum: compressed if that
/// saves a byte, as lz4frame decides, else stored. `first` starts the
/// frame's history. Returns the bytes written.
pub fn frameBlock(c: *Compressor, src: []const u8, out: []u8, f: Frame, first: bool) Error!usize {
    // Linked blocks keep one match state through the frame, from an empty
    // history (lz4frame's `_continue` from a reset stream).
    const history: History = if (c.dictionary != null and (f.independent or first))
        .dictionary
    else if (f.independent) .none else if (first) .{ .bytes = &.{} } else .previous;
    const tail: usize = if (f.block_checksum) 4 else 0;
    if (out.len < 4 + tail) return error.OutputTooSmall;
    const room = out.len - 4 - tail;
    // Parsed whatever its length: the match state's positions go on through
    // every block of the frame, one too short to compress included.
    const n: usize = if (c.run(.limited, src, out[4..][0..@min(room, src.len -| 1)], history)) |w| w.out_len else 0;
    if (n == 0) {
        if (room < src.len) return error.OutputTooSmall;
        std.mem.writeInt(u32, out[0..4], @as(u32, @intCast(src.len)) | frame.uncompressed_flag, .little);
        @memcpy(out[4..][0..src.len], src);
        // Written as it is, it is the frame's history as any block is, and
        // the parse that gave it up left the positions at its end.
        c.previous = src;
        c.refused = false;
        c.indexed = stateOf(c.level);
    } else std.mem.writeInt(u32, out[0..4], @intCast(n), .little);
    const stored = if (n == 0) src.len else n;
    if (f.block_checksum) std.mem.writeInt(u32, out[4 + stored ..][0..4], XxHash32.hash(0, out[4..][0..stored]), .little);
    return 4 + stored + tail;
}

fn legacyFrame(c: *Compressor, in: []const u8, out: []u8) Error!usize {
    const f: Frame = .{ .format = .legacy };
    var at = try writeStart(f, in.len, out);
    var pos: usize = 0;
    while (pos < in.len) {
        const src = in[pos..][0..@min(f.blockLen(), in.len - pos)];
        at += try c.legacyBlock(src, out[at..]);
        pos += src.len;
    }
    return at;
}

/// One block of a legacy frame with its length, at the level `lz4 -l`
/// writes for the compressor's: below 3, the fast parser's. Returns the
/// bytes written.
pub fn legacyBlock(c: *Compressor, src: []const u8, out: []u8) Error!usize {
    const level = c.level;
    defer c.level = level;
    if (level < 3) c.level = @min(level, 1);
    if (out.len < 4) return error.OutputTooSmall;
    const n = try c.compressBlock(src, out[4..], .{});
    std.mem.writeInt(u32, out[0..4], @intCast(n), .little);
    return 4 + n;
}

/// One block of `in` into `out`; returns its length. An `out` of
/// `blockBound(in.len)` never fails.
pub fn compressBlock(c: *Compressor, in: []const u8, out: []u8, options: BlockOptions) Error!usize {
    // Refused before the tables see it: its positions would not fit them.
    if (in.len > seq.max_input) return error.OutputTooSmall;
    if (out.len >= seq.bound(in.len)) {
        const w = c.run(.unlimited, in, out, options.history);
        return w.?.out_len;
    }
    const w = c.run(.limited, in, out, options.history) orelse return error.OutputTooSmall;
    return w.out_len;
}

/// As much of `in` as one block of at most `out.len` bytes holds (lz4's
/// `destSize`): says how much input it took and the block's length. It
/// takes no more than `compressBlock` does. An empty `out`
/// holds no block: none is written, and `.previous` stays the one before.
pub fn compressBlockDestSize(c: *Compressor, in: []const u8, out: []u8, options: BlockOptions) Filled {
    if (out.len == 0) return .{ .in_len = 0, .out_len = 0 };
    return c.run(.fill, in[0..@min(in.len, seq.max_input)], out, options.history).?;
}

/// One block, and with it what `.previous` then names: the input the block
/// took, or all of it where the block was refused.
fn run(c: *Compressor, comptime directive: seq.Directive, in: []const u8, out: []u8, history: History) ?seq.Written {
    // A block given again is not its own history.
    if (c.refused and in.ptr == c.previous.ptr) c.previous = c.before;
    const w = c.parse(directive, in, out, history) orelse {
        c.before = c.previous;
        c.previous = in;
        c.refused = true;
        c.indexed = .none;
        return null;
    };
    c.previous = in[0..w.in_len];
    c.refused = false;
    // The parse gave the whole input positions, written or not.
    c.indexed = if (w.in_len == in.len) stateOf(c.level) else .none;
    return w;
}

fn parse(c: *Compressor, comptime directive: seq.Directive, in: []const u8, out: []u8, history: History) ?seq.Written {
    // The history with the dictionary it names, if the compressor has one.
    const from: union(enum) { none, dictionary: Bound, previous, bytes: []const u8 } = switch (history) {
        .none => .none,
        .dictionary => if (c.dictionary) |d| .{ .dictionary = d } else .none,
        .previous => if (c.indexed == stateOf(c.level)) .previous else .{ .bytes = c.previous },
        .bytes => |bytes| .{ .bytes = bytes },
    };
    const level = c.level;
    switch (band(level)) {
        .fast => {
            const accel: u32 = if (level < 0) @intCast(1 - @as(i64, level)) else 1;
            switch (from) {
                .none => {
                    if (in.len < fast.small_limit) {
                        const start = c.table.begin(in.len, .small, false);
                        return fast.compress(.small, .none, directive, c.table, .{ .src = in, .start = start, .acceleration = accel }, out);
                    }
                    const start = c.table.begin(in.len, .large, false);
                    return fast.compress(.large, .none, directive, c.table, .{ .src = in, .start = start, .acceleration = accel }, out);
                },
                .previous => {
                    const prev = c.previous[c.previous.len -| 65536..];
                    // A block after one in the small-input table: its bytes
                    // indexed again, in this table's hash.
                    const reindex = c.table.kind != .large;
                    const start = c.table.begin(in.len, .large, true);
                    if (reindex) fast.loadFast(c.table, start, prev);
                    const joined = if (prev.len > 0) adjacent.joined(prev, in) else null;
                    if (joined) |src| {
                        // Just before the input in memory: one prefix.
                        return fast.compress(.large, .table, directive, c.table, .{ .src = src, .begin = prev.len, .start = start - @as(u32, @intCast(prev.len)), .acceleration = accel }, out);
                    }
                    return fast.compress(.large, .table, directive, c.table, .{ .src = in, .start = start, .history = prev, .acceleration = accel }, out);
                },
                .bytes => |bytes| {
                    const prev = bytes[bytes.len -| 65536..];
                    // The bytes are new to the table: a fresh window for them.
                    _ = c.table.begin(prev.len, .large, false);
                    const start = c.table.begin(in.len, .large, false);
                    fast.loadFast(c.table, start, prev);
                    return fast.compress(.large, .table, directive, c.table, .{ .src = in, .start = start, .history = prev, .acceleration = accel }, out);
                },
                .dictionary => |d| {
                    const start = c.table.begin(in.len, .large, false);
                    return fast.compress(.large, .attached, directive, c.table, .{
                        .src = in,
                        .start = start,
                        .history = d.bytes,
                        .dictionary = d.table,
                        .dictionary_end = d.table.next,
                        .acceleration = accel,
                    }, out);
                },
            }
        },
        .mid, .chains, .optimal => {
            const chains = c.chains orelse aegis.assert.never("plan gives the chains when the top level's band is not fast, and setLevel asserts them for a level past the fast band");
            const prefix: hc.Prefix = switch (from) {
                .none => .none,
                .previous => .{ .previous = c.previous[c.previous.len -| 65536..] },
                .bytes => |bytes| .{ .bytes = bytes[bytes.len -| 65536..] },
                .dictionary => |d| .{ .attached = .{ .bytes = d.bytes, .chains = (d.chains orelse aegis.assert.never("plan gives a dictionary's chains with the compressor's, when the top level's band is not fast")) } },
            };
            return chains.compress(directive, level, c.favor_decompression_speed, in, out, prefix);
        },
    }
}
