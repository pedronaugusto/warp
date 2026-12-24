//! Whole-buffer compression to raw DEFLATE, zlib or gzip: one complete
//! stream per call, from memory taken once.
//!
//! The tables are sized when the compressor is made, and each call clears
//! only the part its input uses: a 37-byte input clears about 2 KiB.
//! Nothing is allocated per call.

const Compressor = @This();

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const deflate = @import("deflate.zig");
const container = @import("container.zig");
const checksum = @import("checksum.zig");
const gzip = @import("gzip.zig");

/// Private: the engine's tables.
engine: deflate.Engine,
/// Private: the options the tables were sized for.
options: Options,
/// Private: the memory `init` allocated, freed by `deinit`; empty after
/// `initBuffer`.
owned: []align(64) u8,
/// Private: the allocator of `owned`.
gpa: Allocator,

pub const Strategy = deflate.Strategy;

pub const Options = struct {
    /// 0 stored, 1-9 zlib's scale (aggregate size on the standard corpora
    /// no larger than zlib's), 10-12 the most compression; 13-15 mean 12.
    level: u4 = 6,
    strategy: Strategy = .default,
    /// The largest input `compress` will see: it sizes the tables. A larger
    /// input still compresses, with tables sized for this one. null sizes
    /// them for any input.
    max_input: ?aegis.units.Bytes(usize) = null,
    /// Cost-model passes at levels 10-12; null uses the level default.
    passes: ?u32 = null,

    /// `max_input`, as the tables are sized by.
    fn maxInput(o: Options) ?usize {
        return if (o.max_input) |n| n.raw() else null;
    }
};

/// The engine's tables, as parts of one block (`aegis.parts`), which a
/// type holding a compressor nests in its own.
pub const Parts = deflate.Engine.Parts;
const Block = aegis.parts.Block(Parts);

fn sizes(options: Options) deflate.Engine.Sizes {
    return .of(options.level, options.strategy, options.maxInput());
}

/// The parts for `options`.
pub fn counts(options: Options) aegis.parts.Counts(Parts) {
    return sizes(options).counts();
}

fn plan(options: Options) Block.Plan {
    return Block.plan(counts(options));
}

/// The bytes `initBuffer` needs for `options`.
pub fn memory(options: Options) usize {
    return (plan(options).size() catch return std.math.maxInt(usize)).raw();
}

pub fn init(gpa: Allocator, options: Options) Allocator.Error!Compressor {
    const block = try plan(options).alloc(gpa);
    var c = assemble(block, options);
    c.owned = block.bytes();
    c.gpa = gpa;
    return c;
}

/// A compressor in caller memory, refused when shorter than
/// `memory(options)`; `deinit` then frees nothing.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{BufferTooSmall}!Compressor {
    return assemble(try plan(options).fit(buffer), options);
}

/// The one core of `init` and `initBuffer`: a block holds its parts.
fn assemble(block: Block, options: Options) Compressor {
    return fromParts(block.parts(), options);
}

/// A compressor over its parts, placed for `counts(options)`; `deinit`
/// frees nothing.
pub fn fromParts(p: Parts, options: Options) Compressor {
    return .{ .engine = .fromParts(p, sizes(options)), .options = options, .owned = &.{}, .gpa = undefined };
}

pub fn deinit(c: *Compressor) void {
    if (c.owned.len != 0) c.gpa.free(c.owned);
    c.* = undefined;
}

/// What surrounds the stream.
pub const Frame = struct {
    container: container.Container = .zlib,
    /// Bytes the stream may refer back into. A zlib stream names its
    /// Adler-32 (FDICT); a decoder needs the same bytes. A gzip member has
    /// no field to name one, so none of its decoders takes one: with
    /// `.gzip` it is not used.
    dictionary: []const u8 = &.{},
    /// The gzip member header.
    gzip: gzip.Header = .{},
};

pub const CompressError = error{
    /// `out` is shorter than the stream; with `out.len >= bound(...)` this
    /// never happens.
    OutputTooSmall,
};

/// One complete stream of `in` into `out`; returns its length.
pub fn compress(c: *Compressor, in: []const u8, out: []u8, frame: Frame) CompressError!usize {
    var w: bits.Writer = .init(out, 0);
    const level = c.options.level;
    switch (frame.container) {
        .raw => {},
        .zlib => {
            var header: [6]u8 = undefined;
            const id: ?u32 = if (frame.dictionary.len != 0) checksum.adler32(1, frame.dictionary) else null;
            const n = container.zlibHeader(15, level, c.options.strategy == .huffman_only, id, &header);
            w.writeBytes(header[0..n]);
        },
        .gzip => {
            const header_len = gzip.headerLen(frame.gzip);
            if (out.len < header_len) return error.OutputTooSmall;
            var fixed: Writer = .fixed(out);
            gzip.writeHeader(&fixed, withXfl(frame.gzip, level)) catch return error.OutputTooSmall;
            w.at = header_len;
        },
    }
    const dictionary = if (frame.container == .gzip) &.{} else frame.dictionary;
    c.engine.compressPasses(in, dictionary, &w, level, c.options.strategy, c.options.passes);
    w.alignToByte();
    switch (frame.container) {
        .raw => {},
        .zlib => {
            var trailer: [4]u8 = undefined;
            std.mem.writeInt(u32, &trailer, checksum.adler32(1, in), .big);
            w.writeBytes(&trailer);
        },
        .gzip => {
            var trailer: [8]u8 = undefined;
            std.mem.writeInt(u32, trailer[0..4], checksum.crc32(0, in), .little);
            std.mem.writeInt(u32, trailer[4..8], @truncate(in.len), .little);
            w.writeBytes(&trailer);
        },
    }
    if (w.overflow) return error.OutputTooSmall;
    return w.at;
}

const Writer = std.Io.Writer;

/// gzip's extra flags as gzip(1) sets them, unless given.
fn withXfl(header: gzip.Header, level: u4) gzip.Header {
    var h = header;
    if (h.xfl == null) h.xfl = if (level >= 9) 2 else if (level == 1) 4 else 0;
    return h;
}

/// The longest stream `compress` writes for `in_len` bytes in `frame`;
/// maxInt(usize) where that is past the address space.
pub fn bound(in_len: usize, frame: Frame) usize {
    // Stored blocks at worst: five bytes per 65,535 and per block the
    // parser may end early (at least every 5,000 bytes, once the input is
    // that long), and the bit writer's eight bytes of room.
    const blocks = in_len / 5000 + in_len / 65535 + 2;
    const wrapper: usize = switch (frame.container) {
        .raw => 0,
        .zlib => if (frame.dictionary.len != 0) 10 else 6,
        .gzip => gzip.headerLen(frame.gzip) + 8,
    };
    return in_len +| 5 * blocks +| 8 +| wrapper;
}
