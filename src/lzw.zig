//! LZW, compression and decompression, in the variants image and document
//! formats use: codes from a literal width to at most 12 bits, with clear
//! and end codes. GIF's codes lie least significant bit first; TIFF's and
//! PDF's most significant bit first, and widen one code early. Acceptance
//! is Wuffs's (`std/lzw`, 0.4.0-alpha.12). compress(1)'s `.Z` files, whose
//! codes are padded in groups and have no end code, are not among them.
//!
//! A GIF's image data is its minimum code size, then the LZW stream in
//! sub-blocks of at most 255 bytes; the caller takes the sub-blocks apart,
//! or makes them, and hands their bytes over in any pieces.

const aegis = @import("aegis");

/// Where a stream was refused, and why.
pub const Diagnostic = @import("lzw/Diagnostic.zig");
/// Resumable decoding: input and output in pieces of any size.
pub const Decompress = @import("lzw/Decompress.zig");
/// Resumable compression: input and output in pieces of any size, and its
/// `std.Io.Writer`.
pub const Compress = @import("lzw/Compress.zig");

pub const Options = Decompress.Options;
/// How codes lie in bytes, on both sides.
pub const BitOrder = Decompress.BitOrder;
/// The widest literal width, GIF's largest minimum code size.
pub const max_literal_width = Decompress.max_literal_width;

pub const Error = Decompress.Error || Decompress.InitError || error{
    /// The stream decodes to more than the output holds.
    OutputTooSmall,
};

/// What `decompress` read and wrote.
pub const Result = struct {
    /// The input through the byte holding the end code's last bit.
    in_len: usize,
    out_len: usize,
};

/// Decode the stream at the start of `in`, through its end code, into `out`.
/// Bytes after the end code are not read. A stream that decodes to more
/// than `out` holds is `OutputTooSmall`, with `out` full of its first bytes.
pub fn decompress(in: []const u8, out: []u8, options: Options) Error!Result {
    var d: Decompress = try .init(options);
    const step = try d.decode(in, out);
    switch (step.status) {
        .end => return .{ .in_len = step.in_len, .out_len = step.out_len },
        .output_full => return error.OutputTooSmall,
        .need_input => {
            try d.finish();
            return error.Truncated;
        },
    }
}

pub const CompressError = Compress.InitError || error{
    /// A byte of the input is past what `literal_width` bits hold.
    InvalidLiteral,
    /// The stream is longer than the output: `Compress.bound` never is.
    OutputTooSmall,
};

/// All of `in` as one stream into `out`; returns its length.
pub fn compress(in: []const u8, out: []u8, options: Compress.Options) CompressError!usize {
    var c: Compress = try .init(options);
    const step = c.write(in, out) catch |err| return began(err);
    if (step.in_len != in.len) return error.OutputTooSmall;
    const end = c.finish(out[step.out_len..]) catch |err| return began(err);
    if (!end.done) return error.OutputTooSmall;
    return step.out_len + end.out_len;
}

/// What a stream not finished before can fail with.
fn began(err: Compress.Error) error{InvalidLiteral} {
    return switch (err) {
        error.InvalidLiteral => error.InvalidLiteral,
        error.Finished => aegis.assert.never("the stream is ended once, after its input"),
    };
}

test {
    _ = Decompress;
    _ = Compress;
}
