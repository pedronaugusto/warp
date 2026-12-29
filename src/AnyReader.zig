//! A stream of any codec `detect` tells, read decoded: the codec found from
//! the first bytes, its reader made, with the memory that codec needs and
//! no other. The decoded bytes come from the codec's own reader, with
//! nothing between it and the caller.
const AnyReader = @This();

const std = @import("std");
const aegis = @import("aegis");
const detect = @import("detect.zig");
const Inflate = @import("stream/Inflate.zig");
const ZstdReader = @import("zstd/GrowingReader.zig");
const Lz4 = @import("lz4/Decompress.zig");
const Bzip2 = @import("bzip2/Decompress.zig");
const Xz = @import("xz/Decompress.zig");
const Snappy = @import("snappy/Decompress.zig");
const snappy_frame = @import("snappy/frame.zig");
const lz4_frame = @import("lz4/frame.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// The most history a stream may ask memory for, where the stream says
    /// how much: the window of a zstd frame, the dictionary of an .xz
    /// block, the longest block of an LZ4 frame. The other codecs' memory is
    /// their formats', under 9 MiB.
    max_window: aegis.units.Bytes(usize) = .literal("128MiB"),
};

pub const InitError = error{
    /// The input begins with no codec's signature, or ends before one: it
    /// is all still there to be read, but for the skippable frames it began
    /// with.
    UnknownFormat,
    /// The input could not be read. Among the skippable frames it began with,
    /// where it then stands is not known; before a codec's signature, it is
    /// where it was, and `init` may be called again.
    ReadFailed,
    OutOfMemory,
};

/// Why a stream was refused, whatever its codec.
pub const Error = error{
    /// The stream breaks its format.
    InvalidStream,
    /// A checksum is not the data's.
    ChecksumMismatch,
    /// A zstd or LZ4 frame names a dictionary; none is given.
    DictionaryMismatch,
    /// The input ends inside the stream.
    Truncated,
    /// The stream asks for more history than `Options.max_window`. An LZ4
    /// frame of longer blocks than that is `InvalidStream`.
    WindowTooLarge,
    /// A Snappy or S2 chunk of a type the format reserves.
    Unsupported,
    /// The memory for a window named inside the stream.
    OutOfMemory,
};

/// The bytes `input`'s buffer holds at least: what the codecs' readers look
/// at before they take it.
pub const input_buffer_min = @max(detect.longest, ZstdReader.input_buffer_min);

/// A reader's own buffer, before a codec's window.
const read_len = 4096;

gpa: Allocator,
/// The codec found.
codec: detect.Codec,
/// Private: the codec's reader.
state: State,
/// Private: the reader's buffer, and its window where the codec's is fixed.
memory: []align(4) u8,

/// Each codec's reader, of which `state` holds the one found: `AnyReader`'s
/// own.
pub const State = union(enum) {
    gzip: Inflate.Reader,
    zstd: ZstdReader,
    lz4: Lz4.Reader,
    bzip2: Bzip2.Reader,
    xz: Xz.Reader,
    snappy: Snappy.Reader,
};

/// Find the codec of the stream `input` gives and make its reader, in
/// place: the value must not move while `reader()` is used. `input`'s
/// buffer holds `input_buffer_min` bytes or more. Every member, frame or
/// stream the codec's reader finds after the first is read too, until the
/// input ends.
pub fn init(r: *AnyReader, gpa: Allocator, input: *Io.Reader, options: Options) InitError!void {
    const codec = try find(input);
    const lz4_block = longestBlock(options.max_window);
    const len = read_len + switch (codec) {
        .gzip => (Inflate.Options{}).windowLen(),
        .lz4 => Lz4.memory(lz4_block),
        .bzip2 => Bzip2.memory,
        .snappy, .s2 => Snappy.memory(.fromRaw(snappy_frame.max_block_size)),
        // Their windows are the streams' to name, once they are read.
        .zstd, .xz => 0,
    };
    const memory = try gpa.alignedAlloc(u8, .@"4", len);
    r.* = .{ .gpa = gpa, .codec = codec, .memory = memory, .state = undefined };
    switch (codec) {
        .gzip => r.state = .{ .gzip = Inflate.Reader.init(input, memory, .{ .accept = .gzip }) catch aegis.assert.never("the options are gzip's, and the memory holds the window and a read") },
        .zstd => r.state = .{ .zstd = ZstdReader.init(gpa, input, memory, .{ .max_window = options.max_window }) catch aegis.assert.never("the frames read have their magic number") },
        .lz4 => r.state = .{ .lz4 = Lz4.Reader.init(input, memory, .{ .max_block_size = lz4_block }) catch aegis.assert.never("the memory is a read and what the blocks need") },
        .bzip2 => r.state = .{ .bzip2 = Bzip2.Reader.init(input, memory, .{}) catch aegis.assert.never("the memory is a read and a block") },
        .xz => r.state = .{ .xz = .init(gpa, input, memory, options.max_window.raw(), .{}) },
        .snappy, .s2 => r.state = .{ .snappy = Snappy.Reader.init(input, memory, .{ .max_block_size = .fromRaw(snappy_frame.max_block_size) }) catch aegis.assert.never("the block size is the format's most, and the memory a read and what it needs") },
    }
}

pub fn deinit(r: *AnyReader) void {
    switch (r.state) {
        .zstd => |*z| z.deinit(),
        .xz => |*x| x.deinit(),
        .gzip, .lz4, .bzip2, .snappy => {},
    }
    r.gpa.free(r.memory);
    r.* = undefined;
}

/// The decoded bytes.
pub fn reader(r: *AnyReader) *Io.Reader {
    return switch (r.state) {
        inline else => |*state| &state.interface,
    };
}

/// The error behind an `error.ReadFailed`, when it was the stream's or its
/// window's memory; null when the input's.
pub fn err(r: *const AnyReader) ?Error {
    switch (r.state) {
        inline else => |*state| {
            const failure = state.err() orelse return null;
            return named(failure);
        },
    }
}

/// A codec's error by this reader's names.
fn named(failure: anytype) Error {
    return switch (@as(Failure, failure)) {
        // The streaming decoders' output is their window; no limit is set
        // on all of it.
        error.OutputTooSmall, error.OutputTooLarge => aegis.assert.never("a reader's output is as long as its stream's"),
        else => |e| e,
    };
}

/// Every error a codec's reader keeps.
const Failure = Inflate.Reader.ReadError || ZstdReader.Error || Lz4.Error || Bzip2.Error || Xz.Reader.ReadError || Snappy.Error;

/// The longest LZ4 block taken: any there is, a legacy frame's too, within
/// the limit.
fn longestBlock(max_window: aegis.units.Bytes(usize)) aegis.units.Bytes(usize) {
    const legacy: aegis.units.Bytes(usize) = .fromRaw(lz4_frame.legacy_block_len);
    return if (max_window.compare(legacy) == .lt) max_window else legacy;
}

/// The codec of what `input` gives next, from its buffer alone; the
/// skippable frames before it are read past.
fn find(input: *Io.Reader) InitError!detect.Codec {
    var skipped = false;
    var wanted: usize = 1;
    while (true) {
        const head = input.peekGreedy(wanted) catch |failure| switch (failure) {
            error.ReadFailed => return error.ReadFailed,
            error.EndOfStream => return error.UnknownFormat,
        };
        switch (detect.start(head, skipped)) {
            .codec => |codec| return codec,
            .none => return error.UnknownFormat,
            .more => |n| wanted = n,
            .skippable => |len| {
                // By pieces a reader's position can be added to whatever a
                // `usize` holds: a frame says up to 4 GiB of itself.
                var left = len;
                while (left != 0) left -= input.discard(.limited64(@min(left, 1 << 30))) catch |failure| switch (failure) {
                    error.ReadFailed => return error.ReadFailed,
                    error.EndOfStream => return error.UnknownFormat,
                };
                skipped = true;
                wanted = 1;
            },
        }
    }
}
