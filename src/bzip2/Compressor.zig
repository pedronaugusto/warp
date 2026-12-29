//! Whole-buffer bzip2 compression: one stream, of the bytes libbz2 1.0.8
//! writes at the same level, but for the start it names of a block that is
//! one string said more than once (`encode.zig`).
//!
//! A `Compressor` is one block's memory, taken once; a call allocates
//! nothing. The time a stream takes follows its length: the block sort is
//! linear, whatever repeats in the input.

const Compressor = @This();

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Compress = @import("Compress.zig");

/// Private: the stream, compressed by one call.
stream: Compress,

pub const Options = Compress.Options;
pub const InitError = Compress.InitError;
pub const Error = error{
    /// The stream is longer than `out`; `bound` bytes always hold it.
    OutputTooSmall,
};

/// The bytes `initBuffer` needs: nine for each of a block's, so 8.1 MB at
/// level 9; maxInt(usize) for a level `init` refuses.
pub fn memory(options: Options) usize {
    return Compress.memory(options);
}

pub fn init(gpa: Allocator, options: Options) InitError!Compressor {
    return .{ .stream = try .init(gpa, options) };
}

/// A compressor in caller memory, refused when the level is not valid or
/// it is shorter than `memory(options)`.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{ InvalidOptions, BufferTooSmall }!Compressor {
    return .{ .stream = try .initBuffer(buffer, options) };
}

pub fn deinit(c: *Compressor) void {
    c.stream.deinit();
    c.* = undefined;
}

/// The longest stream of `len` bytes: a hundredth more and 600 bytes, the
/// room bzip2 1.0.8's manual asks for the same stream. maxInt(usize) where
/// that is past the address space.
pub fn bound(len: usize) usize {
    return len +| (len / 100 + 600);
}

/// One stream of `in` into `out`; its length.
pub fn compress(c: *Compressor, in: []const u8, out: []u8) Error!usize {
    c.stream.reset();
    const step = c.stream.write(in, out) catch aegis.assert.never("a stream just reset takes input");
    if (step.in_len != in.len) return error.OutputTooSmall;
    const end = c.stream.finish(out[step.out_len..]) catch aegis.assert.never("a stream not ended ends");
    if (!end.done) return error.OutputTooSmall;
    return step.out_len + end.out_len;
}
