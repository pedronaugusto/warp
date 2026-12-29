//! Which codec wrote a stream, told from its first bytes. Only the formats
//! that start with a signature are told: gzip, zstd, LZ4 frames, bzip2,
//! .xz, and Snappy and S2 streams. A zlib header is two bytes that begin
//! ordinary text too, and raw DEFLATE, `.lzma`, Brotli, LZW, GDeflate and
//! bare blocks have no signature, so none of them is ever answered.

const std = @import("std");
const aegis = @import("aegis");
const zstd_frame = @import("zstd/frame.zig");
const lz4_frame = @import("lz4/frame.zig");
const xz_format = @import("xz/format.zig");
const snappy_frame = @import("snappy/frame.zig");

/// The codecs a stream's first bytes tell.
pub const Codec = enum {
    gzip,
    zstd,
    /// LZ4 frames, the legacy format's among them.
    lz4,
    bzip2,
    xz,
    /// A Snappy stream (its framing format), not a bare block.
    snappy,
    /// An S2 stream, not a bare block.
    s2,
};

/// What `detect` says of a stream's first bytes.
pub const Detected = union(enum) {
    codec: Codec,
    /// The bytes end before the answer: ask again with at least this many
    /// from the stream's start. A stream that has no more is none of the
    /// codecs'.
    more: aegis.units.Bytes(u64),
    /// No codec's: as far as the bytes go, nothing told here begins so.
    none,
};

/// The codec of the stream `bytes` begins, from at most ten bytes. The
/// skippable frames zstd and LZ4 share say nothing of which it is: `bytes`
/// is read past them, and `more` counts them.
pub fn detect(bytes: []const u8) Detected {
    var at: usize = 0;
    while (true) switch (start(bytes[at..], at != 0)) {
        .codec => |c| return .{ .codec = c },
        .none => return .none,
        .more => |n| return .{ .more = .fromRaw(@as(u64, at) + n) },
        .skippable => |len| {
            if (len > bytes.len - at) return .{ .more = .fromRaw(@as(u64, at) + len + shortest(true)) };
            at += @intCast(len);
        },
    };
}

/// What the bytes at one frame's start are.
pub const Start = union(enum) {
    codec: Codec,
    /// Bytes needed from the start, more than were given and at most
    /// `longest`.
    more: usize,
    /// A skippable frame of this many bytes, header and payload.
    skippable: u64,
    none,
};

/// Stands in a signature for any digit from 1 to 9, bzip2's level; no
/// signature holds the byte itself.
const level_digit = '?';

/// A signature, and what reads it.
const Signature = struct {
    bytes: []const u8,
    codec: Codec,
};

const signatures = [_]Signature{
    // RFC 1952's magic and its one method, DEFLATE.
    .{ .bytes = "\x1f\x8b\x08", .codec = .gzip },
    .{ .bytes = &little(zstd_frame.magic), .codec = .zstd },
    .{ .bytes = &little(lz4_frame.magic), .codec = .lz4 },
    .{ .bytes = &little(lz4_frame.legacy_magic), .codec = .lz4 },
    // The header, then a block's magic or, of an empty stream, its end's.
    .{ .bytes = "BZh?\x31\x41\x59\x26\x53\x59", .codec = .bzip2 },
    .{ .bytes = "BZh?\x17\x72\x45\x38\x50\x90", .codec = .bzip2 },
    .{ .bytes = &xz_format.header_magic, .codec = .xz },
    .{ .bytes = snappy_frame.identifier_snappy, .codec = .snappy },
    .{ .bytes = snappy_frame.identifier_s2, .codec = .s2 },
};

/// The bytes that tell any signature, and a skippable frame's length.
pub const longest = blk: {
    var n: usize = 8;
    for (signatures) |s| n = @max(n, s.bytes.len);
    break :blk n;
};

fn little(comptime magic: u32) [4]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u32, magic));
}

/// Whether a codec's streams may begin with skippable frames.
fn skips(codec: Codec) bool {
    return codec == .zstd or codec == .lz4;
}

/// The length of the shortest signature; of those that may follow a
/// skippable frame, where `skipped`.
fn shortest(skipped: bool) usize {
    var n: usize = longest;
    for (signatures) |s| if (!skipped or skips(s.codec)) {
        n = @min(n, s.bytes.len);
    };
    return n;
}

/// What `bytes` begins; with `skipped`, after a skippable frame, which only
/// zstd's and LZ4's streams hold.
pub fn start(bytes: []const u8, skipped: bool) Start {
    var more: ?usize = null;
    for (signatures) |s| {
        if (skipped and !skips(s.codec)) continue;
        if (!agrees(s.bytes, bytes)) continue;
        if (bytes.len >= s.bytes.len) return .{ .codec = s.codec };
        more = @min(more orelse longest, s.bytes.len);
    }
    if (skippableStart(bytes)) {
        if (bytes.len >= 8) return .{ .skippable = 8 + @as(u64, std.mem.readInt(u32, bytes[4..8], .little)) };
        // The magic alone needs its length; less of it may be another's.
        more = @min(more orelse longest, @as(usize, if (bytes.len < 4) 4 else 8));
    }
    return if (more) |n| .{ .more = n } else .none;
}

/// Whether `signature` and `bytes` are the same as far as both go.
fn agrees(signature: []const u8, bytes: []const u8) bool {
    const n = @min(signature.len, bytes.len);
    for (signature[0..n], bytes[0..n]) |want, got| {
        const same = if (want == level_digit) got >= '1' and got <= '9' else got == want;
        if (!same) return false;
    }
    return true;
}

/// Whether `bytes` is a skippable frame's magic, as far as it goes: its
/// first byte is any of sixteen.
fn skippableStart(bytes: []const u8) bool {
    const magic = little(lz4_frame.skippable_magic);
    for (bytes[0..@min(bytes.len, magic.len)], 0..) |got, i| {
        const same = if (i == 0) (got & 0xf0) == magic[0] else got == magic[i];
        if (!same) return false;
    }
    return true;
}
