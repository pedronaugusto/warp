//! bzip2 over workers: blocks sorted and coded each on its own, or found
//! by their magic and decoded each on its own, and joined in order where
//! each one before ended.

/// Whole-buffer encoding with blocks encoded in parallel.
pub const Compressor = @import("parallel/Compressor.zig");

/// Whole-buffer decoding with blocks decoded in parallel.
pub const Decompressor = @import("parallel/Decompressor.zig");
