//! The `.xz` container's parts, read as liblzma 5.8.4 reads them, each
//! check in its order: the stream header and footer, a block header and
//! its filter chain, variable-length integers, and the checks' sizes; and
//! written as liblzma writes them.

const std = @import("std");
const aegis = @import("aegis");
const filter_ = @import("filter.zig");
const Crc32 = @import("../checksum/crc32.zig").Crc32;
const Crc64Xz = @import("../checksum/crc64xz.zig").Crc64Xz;
const Sha256 = std.crypto.hash.sha2.Sha256;
const decode = @import("../lzma/decode.zig");
const Diagnostic = @import("../lzma/Diagnostic.zig");

pub const header_magic = [6]u8{ 0xfd, '7', 'z', 'X', 'Z', 0 };
pub const footer_magic = [2]u8{ 'Y', 'Z' };
pub const header_len = 12;
pub const footer_len = 12;
/// The longest index a stream footer names: its backward size, a 32-bit count of 4-byte units.
pub const max_index_len: u64 = 1 << 34;
/// The most index records a stream's index can hold: each takes two bytes or more (two
/// variable-length integers), after the indicator, the count and the CRC-32.
pub const max_records: u64 = (max_index_len - 1 - 10 - 4) / 2;

/// A block's check.
pub const Check = enum(u4) {
    none = 0x00,
    crc32 = 0x01,
    crc64 = 0x04,
    sha256 = 0x0a,
    _,

    /// The check's length; the ids xz reserves have lengths too, so a
    /// stream naming one is read with its checks skipped, as liblzma does.
    pub fn size(c: Check) usize {
        const id = @backingInt(c);
        if (id == 0) return 0;
        return @as(usize, 4) << @intCast((id - 1) / 3);
    }
};

/// A block's check over its output as it comes.
pub const Hasher = union(enum) {
    none,
    crc32: Crc32,
    crc64: Crc64Xz,
    sha256: Sha256,

    /// The check a stream naming `c` is read with: an id xz reserves is
    /// skipped, as liblzma skips it.
    pub fn init(c: Check) Hasher {
        return writer(c) orelse .none;
    }

    /// The check an encoder writes for `c`; null for an id xz reserves,
    /// which no encoder writes.
    pub fn writer(c: Check) ?Hasher {
        return switch (c) {
            .none => .none,
            .crc32 => .{ .crc32 = .init },
            .crc64 => .{ .crc64 = .init },
            .sha256 => .{ .sha256 = .init(.{}) },
            _ => null,
        };
    }

    /// How many bytes `final` writes.
    pub fn len(h: Hasher) usize {
        return switch (h) {
            .none => 0,
            .crc32 => 4,
            .crc64 => 8,
            .sha256 => 32,
        };
    }

    pub fn update(h: *Hasher, bytes: []const u8) void {
        switch (h.*) {
            .none => {},
            inline else => |*x| x.update(bytes),
        }
    }

    /// Whether the output's check is `stored`.
    pub fn matches(h: *Hasher, stored: []const u8) bool {
        return switch (h.*) {
            .none => true,
            .crc32 => |*x| x.final() == std.mem.readInt(u32, stored[0..4], .little),
            .crc64 => |*x| x.final() == std.mem.readInt(u64, stored[0..8], .little),
            .sha256 => |*x| std.mem.eql(u8, &x.finalResult(), stored[0..32]),
        };
    }

    /// The check, as a block stores it, into `out` (the check's size).
    pub fn final(h: *Hasher, out: []u8) void {
        switch (h.*) {
            .none => {},
            .crc32 => |*x| std.mem.writeInt(u32, out[0..4], x.final(), .little),
            .crc64 => |*x| std.mem.writeInt(u64, out[0..8], x.final(), .little),
            .sha256 => |*x| x.final(out[0..32]),
        }
    }
};

/// A part refused: why, and the byte it starts at.
pub const Fault = struct { reason: Diagnostic.Reason, at: usize };

/// A stream header's flags: the check. `in` is 12 bytes.
pub fn streamHeader(in: *const [header_len]u8) union(enum) { check: Check, fault: Diagnostic.Reason } {
    if (!std.mem.eql(u8, in[0..6], &header_magic)) return .{ .fault = .stream_magic };
    if (std.hash.Crc32.hash(in[6..8]) != std.mem.readInt(u32, in[8..12], .little)) return .{ .fault = .stream_header_crc };
    if (in[6] != 0 or in[7] & 0xf0 != 0) return .{ .fault = .stream_flags };
    return .{ .check = @fromBackingInt(@as(u4, @truncate(in[7]))) };
}

pub const Footer = struct { backward_size: u64, check: Check };

/// A stream footer: the index's size and the check. `in` is 12 bytes.
pub fn streamFooter(in: *const [footer_len]u8) union(enum) { footer: Footer, fault: Diagnostic.Reason } {
    if (!std.mem.eql(u8, in[10..12], &footer_magic)) return .{ .fault = .footer_magic };
    if (std.hash.Crc32.hash(in[4..10]) != std.mem.readInt(u32, in[0..4], .little)) return .{ .fault = .footer_crc };
    if (in[8] != 0 or in[9] & 0xf0 != 0) return .{ .fault = .stream_flags };
    return .{ .footer = .{
        .backward_size = (@as(u64, std.mem.readInt(u32, in[4..8], .little)) + 1) * 4,
        .check = @fromBackingInt(@as(u4, @truncate(in[9]))),
    } };
}

/// The largest variable-length integer, 2^63 - 1.
pub const vli_max = std.math.maxInt(u63);

/// Why no variable-length integer reads.
pub const VliError = error{
    /// The bytes end inside it.
    Truncated,
    /// It breaks its form, whatever follows it.
    InvalidStream,
};

/// A variable-length integer at the start of `rest.*`: seven bits a byte,
/// least significant first, at most nine bytes, no zero byte last but
/// alone. `rest.*` is cut past the bytes read, also where they are refused.
/// Nine bytes of seven bits hold 63.
pub fn vli(rest: *[]const u8) VliError!u63 {
    var v: u63 = 0;
    for (rest.*, 0..) |b, i| {
        v |= @as(u63, b & 0x7f) << @intCast(i * 7);
        if (b & 0x80 == 0) {
            rest.* = rest.*[i + 1 ..];
            if (b == 0 and i > 0) return error.InvalidStream;
            return v;
        }
        if (i == 8) {
            rest.* = rest.*[i + 1 ..];
            return error.InvalidStream;
        }
    }
    rest.* = rest.*[rest.len..];
    return error.Truncated;
}

pub const BlockHeader = struct {
    /// The header's length, 8 to 1024.
    len: u11,
    compressed: ?u63,
    uncompressed: ?u63,
    /// The filters before LZMA2, in the order they were applied when
    /// encoding.
    filters: [3]filter_.Filter,
    filter_count: u2,
    /// LZMA2's dictionary.
    dictionary: u32,
};

/// What a block header is read against: the check, whose size bounds the
/// unpadded size, and where a refusal says why and at which byte.
pub const HeaderContext = struct { check: Check, fault: *Fault };

pub const HeaderError = error{BlockHeader};

/// The block header `bytes` starts with, its first `(bytes[0] + 1) * 4`
/// bytes, read through `aegis.input.Untrusted`; a refusal is written to
/// `context.fault`.
pub fn blockHeader(context: HeaderContext, bytes: []const u8) HeaderError!BlockHeader {
    const fault = context.fault;
    // An index starts with 0; a block header never does.
    if (bytes.len == 0 or bytes[0] == 0) return refuse(fault, .block_header, 0);
    const len: u11 = (@as(u11, bytes[0]) + 1) * 4;
    if (len > bytes.len) return refuse(fault, .truncated, bytes.len);
    const in = bytes[0..len];
    const n = in.len - 4;
    if (std.hash.Crc32.hash(in[0..n]) != std.mem.readInt(u32, in[n..][0..4], .little)) return refuse(fault, .block_header_crc, n);
    const flags = in[1];
    if (flags & 0x3c != 0) return refuse(fault, .block_header, 1);
    // The fields, cut as they are read; `n - rest.len` is where one starts.
    var rest = in[2..n];
    var compressed: ?u63 = null;
    if (flags & 0x40 != 0) {
        const at = n - rest.len;
        const c = vli(&rest) catch return refuse(fault, .block_header, at);
        // The unpadded size (header, data, check) must be 5 to 2^63 - 4.
        if (c == 0 or c > (vli_max & ~@as(u64, 3)) - in.len - context.check.size()) return refuse(fault, .block_size, at);
        compressed = c;
    }
    var uncompressed: ?u63 = null;
    if (flags & 0x80 != 0) {
        const at = n - rest.len;
        uncompressed = vli(&rest) catch return refuse(fault, .block_header, at);
    }
    const count = (flags & 3) + 1;
    var filters: [3]filter_.Filter = undefined;
    var filter_count: u2 = 0;
    var lzma2: ?u32 = null;
    for (0..count) |i| {
        const at = n - rest.len;
        const id = vli(&rest) catch return refuse(fault, .block_header, at);
        if (id >= 1 << 62) return refuse(fault, .block_header, at);
        const props_len = vli(&rest) catch return refuse(fault, .block_header, at);
        if (props_len > rest.len) return refuse(fault, .block_header, at);
        const props = rest[0..@min(rest.len, props_len)];
        rest = rest[props.len..];
        const fid: filter_.Id = @fromBackingInt(id);
        if (fid == .lzma2) {
            // Last and only last; one property byte, the dictionary.
            if (i != count - 1 or props.len != 1) return refuse(fault, .filter_options, at);
            lzma2 = decode.lzma2Dictionary(props[0]) orelse return refuse(fault, .filter_options, at);
            continue;
        }
        const f = filter_.parse(fid, props) orelse return refuse(fault, switch (fid) {
            .delta, .x86, .powerpc, .ia64, .arm, .armthumb, .sparc, .arm64, .riscv => .filter_options,
            else => .unsupported_filter,
        }, at);
        if (i == count - 1) return refuse(fault, .filter_options, at);
        filters[i] = f;
        filter_count += 1;
    }
    const dictionary = lzma2 orelse return refuse(fault, .filter_options, 2);
    for (rest, n - rest.len..) |b, at| if (b != 0) return refuse(fault, .block_header, at);
    return .{ .len = len, .compressed = compressed, .uncompressed = uncompressed, .filters = filters, .filter_count = filter_count, .dictionary = dictionary };
}

fn refuse(fault: *Fault, reason: Diagnostic.Reason, at: usize) HeaderError {
    fault.* = .{ .reason = reason, .at = at };
    return error.BlockHeader;
}

/// A stream header for `check`.
pub fn writeStreamHeader(out: *[header_len]u8, check: Check) void {
    out[0..6].* = header_magic;
    out[6] = 0;
    out[7] = @backingInt(check);
    std.mem.writeInt(u32, out[8..12], std.hash.Crc32.hash(out[6..8]), .little);
}

/// A stream footer: the index's length (a multiple of 4) and the check.
pub fn writeStreamFooter(out: *[footer_len]u8, index_len: u64, check: Check) void {
    aegis.assert.invariant(index_len % 4 == 0 and index_len != 0 and index_len <= max_index_len, "an index a footer can name");
    std.mem.writeInt(u32, out[4..8], @intCast(index_len / 4 - 1), .little);
    out[8] = 0;
    out[9] = @backingInt(check);
    std.mem.writeInt(u32, out[0..4], std.hash.Crc32.hash(out[4..10]), .little);
    out[10..12].* = footer_magic;
}

/// `len` and its padding to four bytes, at most the last multiple of four a
/// `usize` holds.
pub fn padded(len: usize) usize {
    return std.mem.alignBackward(usize, len +| 3, 4);
}

/// The bytes `v` takes as a variable-length integer.
pub fn vliLen(v: u64) usize {
    // Seven bits a byte, and one byte for zero.
    return @max(1, (64 - @as(usize, @clz(v)) + 6) / 7);
}

/// `v` as a variable-length integer at `out[pos.*..]`.
pub fn putVli(out: []u8, pos: *usize, v: u64) void {
    const n = vliLen(v);
    for (out[pos.*..][0..n], 0..) |*b, i| {
        const more: u8 = if (i + 1 < n) 0x80 else 0;
        b.* = @as(u8, @as(u7, @truncate(v >> @intCast(7 * i)))) | more;
    }
    pos.* += n;
}

/// LZMA2's dictionary as its property byte: the smallest size it names
/// that holds `dictionary`, as liblzma rounds it.
pub fn lzma2DictionaryByte(dictionary: u32) u8 {
    var d = @max(dictionary, 4096) - 1;
    d |= d >> 2;
    d |= d >> 3;
    d |= d >> 4;
    d |= d >> 8;
    d |= d >> 16;
    if (d == std.math.maxInt(u32)) return 40;
    const v = d + 1;
    // The distance slot of `v`, less 24.
    const n: u5 = @intCast(31 - @clz(v));
    return @intCast(((@as(u32, n) << 1) | ((v >> (n - 1)) & 1)) - 24);
}

/// What a block header names: its sizes where known, the filters before
/// LZMA2, the dictionary.
pub const BlockSpec = struct {
    compressed: ?u64,
    uncompressed: ?u64,
    filters: []const filter_.Filter,
    dictionary: u32,
};

/// The length of `spec`'s block header, a multiple of 4.
pub fn blockHeaderLen(spec: BlockSpec) usize {
    var n: usize = 2;
    if (spec.compressed) |c| n += vliLen(c);
    if (spec.uncompressed) |u| n += vliLen(u);
    for (spec.filters) |f| n += filterFlagsLen(f);
    n += 3; // LZMA2: id, property length, the dictionary byte
    return std.mem.alignForward(usize, n, 4) + 4;
}

fn filterFlagsLen(f: filter_.Filter) usize {
    return switch (f) {
        .delta => 3,
        .bcj => |b| if (b.start == 0) 2 else 6,
    };
}

/// `spec`'s block header into `out` (`blockHeaderLen(spec)` bytes).
pub fn writeBlockHeader(out: []u8, spec: BlockSpec) void {
    const len = blockHeaderLen(spec);
    @memset(out[0..len], 0);
    out[0] = @intCast(len / 4 - 1);
    out[1] = @intCast(spec.filters.len);
    var pos: usize = 2;
    if (spec.compressed) |c| {
        out[1] |= 0x40;
        putVli(out, &pos, c);
    }
    if (spec.uncompressed) |u| {
        out[1] |= 0x80;
        putVli(out, &pos, u);
    }
    for (spec.filters) |f| switch (f) {
        .delta => |dist| {
            putVli(out, &pos, @backingInt(filter_.Id.delta));
            out[pos] = 1;
            out[pos + 1] = @intCast(dist - 1);
            pos += 2;
        },
        .bcj => |b| {
            putVli(out, &pos, @backingInt(bcjId(b.kind)));
            if (b.start == 0) {
                out[pos] = 0;
                pos += 1;
            } else {
                out[pos] = 4;
                std.mem.writeInt(u32, out[pos + 1 ..][0..4], b.start, .little);
                pos += 5;
            }
        },
    };
    out[pos] = @intCast(@backingInt(filter_.Id.lzma2));
    out[pos + 1] = 1;
    out[pos + 2] = lzma2DictionaryByte(spec.dictionary);
    std.mem.writeInt(u32, out[len - 4 ..][0..4], std.hash.Crc32.hash(out[0 .. len - 4]), .little);
}

fn bcjId(kind: filter_.Bcj) filter_.Id {
    return switch (kind) {
        .x86 => .x86,
        .powerpc => .powerpc,
        .ia64 => .ia64,
        .arm => .arm,
        .armthumb => .armthumb,
        .sparc => .sparc,
        .arm64 => .arm64,
        .riscv => .riscv,
    };
}

test "written parts read back" {
    var h: [header_len]u8 = undefined;
    writeStreamHeader(&h, .crc64);
    try std.testing.expectEqual(Check.crc64, streamHeader(&h).check);
    var f: [footer_len]u8 = undefined;
    writeStreamFooter(&f, 16, .sha256);
    try std.testing.expectEqual(@as(u64, 16), streamFooter(&f).footer.backward_size);
    var buf: [16]u8 = undefined;
    for ([_]u63{ 0, 127, 128, 300, vli_max }) |v| {
        var pos: usize = 0;
        putVli(&buf, &pos, v);
        try std.testing.expectEqual(vliLen(v), pos);
        var rest: []const u8 = buf[0..pos];
        try std.testing.expectEqual(v, try vli(&rest));
        try std.testing.expectEqual(0, rest.len);
    }
    for ([_]u32{ 4096, 1 << 20, 3 << 20, 8 << 20, (1 << 30) + (1 << 29), std.math.maxInt(u32) }) |d| {
        const named = decode.lzma2Dictionary(lzma2DictionaryByte(d)).?;
        try std.testing.expect(named >= d);
    }
    try std.testing.expectEqual(@as(u8, 16), lzma2DictionaryByte(1 << 20));
    const filters = [_]filter_.Filter{ .{ .delta = 4 }, .{ .bcj = .{ .kind = .arm64, .start = 64 } } };
    const spec: BlockSpec = .{ .compressed = 1000, .uncompressed = 70000, .filters = &filters, .dictionary = 1 << 20 };
    var block: [64]u8 = undefined;
    writeBlockHeader(&block, spec);
    var fault: Fault = undefined;
    const got = try blockHeader(.{ .check = .crc32, .fault = &fault }, block[0..blockHeaderLen(spec)]);
    try std.testing.expectEqual(@as(?u63, 1000), got.compressed);
    try std.testing.expectEqual(@as(?u63, 70000), got.uncompressed);
    try std.testing.expectEqual(@as(u2, 2), got.filter_count);
    try std.testing.expectEqual(@as(u32, 1 << 20), got.dictionary);
    const open: BlockSpec = .{ .compressed = null, .uncompressed = null, .filters = &.{}, .dictionary = 1 << 20 };
    writeBlockHeader(&block, open);
    const bare = try blockHeader(.{ .check = .crc32, .fault = &fault }, block[0..blockHeaderLen(open)]);
    try std.testing.expectEqual(@as(?u63, null), bare.compressed);
    try std.testing.expectEqual(@as(usize, 12), blockHeaderLen(open));
}

test "variable-length integers as liblzma reads them" {
    var rest: []const u8 = &.{0};
    try std.testing.expectEqual(0, try vli(&rest));
    rest = &.{ 0xac, 0x02 };
    try std.testing.expectEqual(300, try vli(&rest));
    rest = &.{ 0x80, 0x00 };
    try std.testing.expectError(error.InvalidStream, vli(&rest));
    const unended: [9]u8 = @splat(0x80);
    rest = &unended;
    try std.testing.expectError(error.InvalidStream, vli(&rest));
    try std.testing.expectEqual(0, rest.len);
    rest = &.{0x80};
    try std.testing.expectError(error.Truncated, vli(&rest));
    try std.testing.expectEqual(0, rest.len);
    try std.testing.expectError(error.Truncated, vli(&rest));
    try std.testing.expectEqual(@as(usize, 8), Check.crc64.size());
    try std.testing.expectEqual(@as(usize, 32), Check.sha256.size());
    try std.testing.expectEqual(@as(usize, 4), @as(Check, @fromBackingInt(@intCast(2))).size());
    try std.testing.expectEqual(@as(usize, 64), @as(Check, @fromBackingInt(@intCast(15))).size());
}
