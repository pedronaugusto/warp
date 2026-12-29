//! bzip2: streams decoded as libbz2 1.0.8 reads them, and written as it
//! writes them, but for one field of a block that is one string said more
//! than once.

/// Where a stream was refused, and why.
pub const Diagnostic = @import("bzip2/Diagnostic.zig");
/// Whole-buffer compression.
pub const Compressor = @import("bzip2/Compressor.zig");
/// Resumable compression and its writer adapter.
pub const Compress = @import("bzip2/Compress.zig");
/// Whole-buffer decoding.
pub const Decompressor = @import("bzip2/Decompressor.zig");
/// Resumable decoding and its reader adapter.
pub const Decompress = @import("bzip2/Decompress.zig");
/// Whole-buffer coding with blocks coded in parallel.
pub const parallel = @import("bzip2/parallel.zig");
/// How many streams a decoder reads.
pub const Streams = Decompressor.Streams;

test {
    _ = @import("bzip2/bits.zig");
    _ = @import("bzip2/huffman.zig");
    _ = @import("bzip2/decode.zig");
    _ = @import("bzip2/sort.zig");
    _ = @import("bzip2/encode.zig");
    _ = @import("bzip2/parallel/Compressor.zig");
    _ = @import("bzip2/parallel/Decompressor.zig");
}
