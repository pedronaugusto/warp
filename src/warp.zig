//! DEFLATE, zlib, gzip, zstd, LZ4, Snappy, S2, Brotli, bzip2, xz and LZMA: compression and
//! decompression; LZW as GIF, TIFF and PDF have it; GDeflate
//! compression and decompression on the CPU; CRC-32, CRC-32C, Adler-32, bzip2's CRC-32 and xz's CRC-64.

const std = @import("std");
const checksum = @import("checksum.zig");
const flate = @import("flate.zig");

/// Zstandard frames, dictionaries, compression and decompression.
pub const zstd = @import("zstd.zig");

/// LZ4 blocks and frames, compression at lz4's levels and decompression.
pub const lz4 = @import("lz4.zig");
/// Brotli streams, compression and decompression.
pub const brotli = @import("brotli.zig");
/// bzip2 streams, compression and decompression.
pub const bzip2 = @import("bzip2.zig");
/// LZMA and LZMA2 raw streams and `.lzma` files.
pub const lzma = @import("lzma.zig");
/// `.xz` streams.
pub const xz = @import("xz.zig");
/// 7-Zip's BCJ2, x86 code from its four streams, as a reader.
pub const Bcj2 = @import("Bcj2.zig");
/// Snappy and S2 blocks.
pub const snappy = @import("snappy.zig");
/// LZW, compression and decompression, in GIF's, TIFF's and PDF's variants.
pub const lzw = @import("lzw.zig");
/// GDeflate pages and DirectStorage tile streams, compressed at DEFLATE's levels
/// and decoded on the CPU.
pub const gdeflate = @import("gdeflate.zig");

/// The wrapper a compressor writes: raw DEFLATE, zlib or gzip.
pub const Container = flate.Container;
/// What a decoder accepts, detection of zlib-or-raw and gzip-or-zlib included.
pub const Accept = flate.Accept;
/// How many gzip members a decoder reads.
pub const Members = flate.Members;
/// Where a stream was refused, and why.
pub const Diagnostic = flate.Diagnostic;

/// A running CRC-32 (gzip's, zip's and PNG's).
pub const Crc32 = checksum.Crc32;
/// zlib's `crc32(crc, buf, len)`: `crc` continued over the bytes.
pub const crc32 = checksum.crc32;
/// The CRC-32 of A ++ B from those of A and B and B's length.
pub const crc32Combine = checksum.crc32Combine;
/// A running CRC-32C (iSCSI's, ext4's and many storage formats').
pub const Crc32c = checksum.Crc32c;
/// `crc` continued over the bytes, as `crc32` continues a CRC-32.
pub const crc32c = checksum.crc32c;
/// The CRC-32C of A ++ B from those of A and B and B's length.
pub const crc32cCombine = checksum.crc32cCombine;
/// A running Adler-32 (zlib's).
pub const Adler32 = checksum.Adler32;
/// zlib's `adler32(adler, buf, len)`: `adler` continued over the bytes.
pub const adler32 = checksum.adler32;
/// The Adler-32 of A ++ B from those of A and B and B's length.
pub const adler32Combine = checksum.adler32Combine;
/// bzip2's CRC-32 (MSB first), the check of its blocks.
pub const Crc32Bzip2 = checksum.Crc32Bzip2;
/// `crc` continued over the bytes; 0 starts one.
pub const crc32Bzip2 = checksum.crc32Bzip2;
/// xz's CRC-64 (ECMA-182, reflected), the check its streams name 0x04.
pub const Crc64Xz = checksum.Crc64Xz;
/// `crc` continued over the bytes; 0 starts one.
pub const crc64Xz = checksum.crc64Xz;
/// Which kernel each checksum runs on this CPU.
pub const kernels = checksum.kernels;
/// The kernel of each checksum.
pub const Kernels = checksum.Kernels;
/// A checksum kernel.
pub const Kernel = checksum.Kernel;

/// Whole-buffer decoding of raw DEFLATE, zlib and gzip.
pub const Decompressor = flate.Decompressor;
/// Whole-buffer compression to raw DEFLATE, zlib or gzip.
pub const Compressor = flate.Compressor;
/// Streaming decoding of raw DEFLATE, zlib and gzip, and its
/// `std.Io.Reader`.
pub const Inflate = flate.Inflate;
/// Streaming compression to raw DEFLATE, zlib or gzip, with flushes, and
/// its `std.Io.Writer`.
pub const Deflate = flate.Deflate;
/// How a streaming compressor's flush ends what is written so far.
pub const Flush = flate.Flush;
/// How matches are chosen, beside the level: zlib's strategies.
pub const Strategy = flate.Strategy;
/// Spare output room past the expected length that lets the decoder's fast
/// loop run to the end of a stream: the longest match plus one vector store.
pub const inflate_margin = flate.inflate_margin;

/// The codec of a stream from its first bytes, for the formats that begin
/// with a signature.
pub const detect = @import("detect.zig").detect;
/// The codecs `detect` tells.
pub const Codec = @import("detect.zig").Codec;
/// What `detect` says: a codec, more bytes needed, or none.
pub const Detected = @import("detect.zig").Detected;
/// A `std.Io.Reader` over a stream of any codec `detect` tells.
pub const AnyReader = @import("AnyReader.zig");

/// gzip member headers.
pub const gzip = flate.gzip;

/// Compression and decompression over ordered chunks.
pub const parallel = flate.parallel;

/// Zip method 9 decoding with the extended alphabet and 64 KiB window.
pub const deflate64 = flate.deflate64;

/// What glint replaces in a program that imports warp: std's codecs for the formats warp reads
/// and writes, and std's hashes for the checksums warp has.
pub const lint_rules = .{
    .version = 2,
    .rules = .{
        .{ .id = .WP001, .name = "std's codecs", .kind = .ban, .reads = .replaces, .default = true, .purpose = "std's DEFLATE, zstd and .xz decoders compare no stream's checksum: warp's codecs check what they read, and work in memory the caller sizes" },
        .{ .id = .WP002, .name = "std's checksums", .kind = .ban, .reads = .replaces, .default = true, .purpose = "std's checksums take a byte at a time unless the build names an instruction for them: warp's give the same values in wider steps, with the fastest kernel the CPU they run on has" },
    },
    .replaces = .{
        .{ .rule = .WP001, .decl = std.compress.flate.Compress, .with = .{ Deflate, Compressor }, .why = "std's compressor holds about 224 KiB whatever its level; Deflate's memory follows its options, in the caller's buffer or an allocator's, and Compressor takes a whole input at once" },
        .{ .rule = .WP001, .decl = std.compress.flate.Decompress, .with = .{ Inflate, Decompressor }, .why = "std's reader stores a stream's checksum and leaves comparing it to the caller; warp's decoders compare it, and say at which bit a stream was refused" },
        .{ .rule = .WP001, .decl = std.compress.flate.Container, .with = .{ Container, Accept }, .why = "std's container goes only with std's coders; warp's compressors take Container, and its decoders Accept, which can also tell zlib from raw and gzip from zlib" },
        .{ .rule = .WP001, .decl = std.compress.zstd.Decompress, .with = .{ zstd.Decompress, zstd.GrowingReader, zstd.Decompressor }, .why = "std's decoder panics when asked to verify a checksum and refuses a frame that names a dictionary; warp's verifies by default and takes dictionaries" },
        .{ .rule = .WP001, .decl = std.compress.xz.Decompress, .with = .{ xz.Decompress, xz.Decompressor }, .why = "std's reader reads a block's check and does not compare it; warp's decoders do, and refuse a stream whose output does not match" },
        .{ .rule = .WP001, .decl = std.compress.lzma.Decompress, .with = .{ lzma.Decompress, lzma.Decompressor }, .why = "std's reader allocates its window as the stream runs; warp's is the caller's buffer, and a stream that needs a longer one is refused" },
        .{ .rule = .WP001, .decl = std.compress.lzma.Decode, .with = .{ lzma.Decompress, lzma.Decompressor }, .why = "std's raw decoder is driven by hand with a window and a range decoder beside it; warp's take raw LZMA with its properties, whole or in pieces" },
        .{ .rule = .WP001, .decl = std.compress.lzma2.Decode, .with = .{ lzma.Decompress, lzma.Decompressor }, .why = "std's LZMA2 decoder writes the whole stream to an allocation with no limit; warp's write to the caller's output, whole or in pieces" },
        .{ .rule = .WP002, .decl = std.hash.Crc32, .with = Crc32, .why = "the same value: std's takes a byte at a time through a table, warp's eight or more, with the fastest kernel this CPU has" },
        .{ .rule = .WP002, .decl = std.hash.Adler32, .with = Adler32, .why = "the same value: std's adds the bytes one by one, warp's a vector at a time, with the fastest kernel this CPU has" },
        .{ .rule = .WP002, .decl = std.hash.crc.@"CRC-32/ISCSI", .with = Crc32c, .why = "the same value: std's uses the CRC instruction only where an x86-64 build names it, warp's wherever the CPU it runs on has one" },
        .{ .rule = .WP002, .decl = std.hash.crc.@"CRC-64/XZ", .with = Crc64Xz, .why = "the same value: std's takes a byte at a time through a table, warp's eight" },
    },
};

test "lint_rules names declarations that are there" {
    _ = lint_rules;
}
