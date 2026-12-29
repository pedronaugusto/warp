//! LZ4 frames over workers: independent blocks encoded each on its own and
//! written out in order, and blocks decoded each on its own, straight into
//! its range of the output.

/// Whole-buffer frame encoding with blocks encoded in parallel.
pub const Compressor = @import("parallel/Compressor.zig");
/// Whole-buffer frame decoding with blocks decoded in parallel.
pub const Decompressor = @import("parallel/Decompressor.zig");
