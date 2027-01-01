//! The zstd decoder against the format's reference library (zstd 1.5.7):
//! every frame it wrote decodes to its input, every frame it judged gets
//! its judgment, every prefix of a frame is `Truncated`, and what frames
//! say about themselves agrees with what they decode to.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const gen = @import("gen");
const corpus = @import("corpus.zig");
const Decompressor = @import("../zstd/Decompressor.zig");
const Dictionary = @import("../zstd/Dictionary.zig");
const Diagnostic = @import("../zstd/Diagnostic.zig");
const frame = @import("../zstd/frame.zig");
const decode = @import("../zstd/decode.zig");
const zstd = @import("../zstd.zig");
const XxHash64 = @import("../checksum/xxhash.zig").XxHash64;

pub const frames = @embedFile("zstd-frames.corpus");
pub const invalid = @embedFile("zstd-invalid.corpus");
pub const dictionaries = @embedFile("zstd-dictionaries.corpus");

/// An input named by specs joined with " + ".
pub fn input(gpa: std.mem.Allocator, expr: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitSequence(u8, expr, " + ");
    while (it.next()) |part| {
        const s = try gen.Spec.parse(part);
        const at = out.items.len;
        try out.resize(gpa, at + s.len);
        gen.fill(s.kind, s.seed, out.items[at..]);
    }
    return out.toOwnedSlice(gpa);
}

/// The corpus's dictionaries, parsed, by name.
pub const Dictionaries = struct {
    names: [8][]const u8 = undefined,
    values: [8]*Dictionary = undefined,
    count: usize = 0,

    pub fn load(gpa: std.mem.Allocator) !Dictionaries {
        var d: Dictionaries = .{};
        const c = try corpus.Corpus.parse(dictionaries);
        var it = c.records();
        while (it.next()) |r| {
            const value = try gpa.create(Dictionary);
            value.* = try Dictionary.parse(r.fields[1]);
            d.names[d.count] = r.fields[0];
            d.values[d.count] = value;
            d.count += 1;
        }
        return d;
    }

    pub fn deinit(d: *Dictionaries, gpa: std.mem.Allocator) void {
        for (d.values[0..d.count]) |v| gpa.destroy(v);
        d.* = undefined;
    }

    /// The dictionaries a decoder is given for `name` ("" for none).
    pub fn get(d: *const Dictionaries, name: []const u8) []const *const Dictionary {
        if (name.len == 0) return &.{};
        for (d.names[0..d.count], 0..) |n, i| if (std.mem.eql(u8, n, name)) return @ptrCast(d.values[i .. i + 1]);
        std.debug.panic("no dictionary {s}", .{name});
    }
};

fn format(params: []const u8) frame.Format {
    return if (std.mem.find(u8, params, "magicless=true") != null) .magicless else .standard;
}

test "every frame the reference wrote decodes to its input, with an exact output and with the margin" {
    const gpa = testing.allocator;
    var dicts: Dictionaries = try .load(gpa);
    defer dicts.deinit(gpa);
    try testing.expect(@sizeOf(Decompressor) <= 96 << 10);
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    const c = try corpus.Corpus.parse(frames);
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| {
        const params = r.fields[1];
        const in = try input(gpa, r.fields[2]);
        defer gpa.free(in);
        const z = r.fields[4];
        const out = try gpa.alloc(u8, in.len + decode.margin);
        defer gpa.free(out);
        for ([_]usize{ in.len, in.len + decode.margin }) |out_len| {
            var diag: Diagnostic = .{};
            const result = d.decompress(z, out[0..out_len], .{ .dictionaries = dicts.get(r.fields[3]), .format = format(params), .diagnostic = &diag }) catch |err| {
                std.debug.print("{s} | {s} | {s}: {t} ({t} at {d})\n", .{ params, r.fields[2], r.fields[3], err, diag.reason, diag.offset.raw() });
                return err;
            };
            try testing.expectEqual(in.len, result.out_len);
            try testing.expectEqualSlices(u8, in, out[0..in.len]);
            try testing.expectEqual(z.len, result.in_len);
            try testing.expect(result.finished);
        }
        count += 1;
    }
    try testing.expect(count > 1500);
}

/// What a reference error means for warp: the errors that say it, and
/// for `InvalidStream` the reasons that may (empty: any).
const Expected = struct { errs: []const anyerror, reasons: []const Diagnostic.Reason = &.{} };

fn expected(code: []const u8) Expected {
    const Map = struct { []const u8, Expected };
    const table = [_]Map{
        .{ "prefix_unknown", .{ .errs = &.{error.InvalidStream}, .reasons = &.{ .bad_magic, .trailing_data } } },
        .{ "srcSize_wrong", .{ .errs = &.{ error.Truncated, error.InvalidStream }, .reasons = &.{ .trailing_data, .block_too_large, .bad_magic, .truncated } } },
        .{ "corruption_detected", .{ .errs = &.{error.InvalidStream} } },
        .{ "literals_headerWrong", .{ .errs = &.{error.InvalidStream}, .reasons = &.{.bad_literals_header} } },
        .{ "checksum_wrong", .{ .errs = &.{ error.ChecksumMismatch, error.Truncated } } },
        .{ "dictionary_wrong", .{ .errs = &.{error.DictionaryMismatch} } },
        .{ "dictionary_corrupted", .{ .errs = &.{error.InvalidStream}, .reasons = &.{ .treeless_first, .repeat_first } } },
        .{ "frameParameter_windowTooLarge", .{ .errs = &.{error.WindowTooLarge} } },
        .{ "frameParameter_unsupported", .{ .errs = &.{error.InvalidStream}, .reasons = &.{ .reserved_bit, .bad_magic } } },
        .{ "dstSize_tooSmall", .{ .errs = &.{error.OutputTooSmall} } },
        .{ "tableLog_tooLarge", .{ .errs = &.{error.InvalidStream} } },
        .{ "maxSymbolValue_tooSmall", .{ .errs = &.{error.InvalidStream} } },
        .{ "GENERIC", .{ .errs = &.{error.InvalidStream} } },
    };
    for (table) |m| if (std.mem.eql(u8, m[0], code)) return m[1];
    std.debug.panic("unmapped reference error: {s}", .{code});
}

test "every frame the reference judged gets its judgment, for the same reason" {
    const gpa = testing.allocator;
    var dicts: Dictionaries = try .load(gpa);
    defer dicts.deinit(gpa);
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    const c = try corpus.Corpus.parse(invalid);
    var it = c.records();
    var failures: usize = 0;
    var count: usize = 0;
    while (it.next()) |r| {
        const name = r.fields[0];
        const z = r.fields[2];
        const capacity = try std.fmt.parseInt(usize, r.fields[3], 10);
        const verdict = r.fields[4];
        const out = try gpa.alloc(u8, capacity);
        defer gpa.free(out);
        var diag: Diagnostic = .{};
        const got = d.decompress(z, out, .{ .dictionaries = dicts.get(r.fields[1]), .diagnostic = &diag, .max_window = .fromRaw(std.math.maxInt(u64)) });
        count += 1;
        if (std.mem.startsWith(u8, verdict, "ok ")) {
            var parts = std.mem.splitScalar(u8, verdict[3..], ' ');
            const len = try std.fmt.parseInt(usize, parts.next().?, 10);
            const hash = try std.fmt.parseInt(u64, parts.next().?, 16);
            const result = got catch |err| {
                std.debug.print("{s}: reference decodes {d} bytes, warp says {t} ({t} at {d})\n", .{ name, len, err, diag.reason, diag.offset.raw() });
                failures += 1;
                continue;
            };
            if (result.out_len != len or XxHash64.hash(0, out[0..result.out_len]) != hash) {
                std.debug.print("{s}: reference decodes {d} bytes, warp {d} bytes, other content\n", .{ name, len, result.out_len });
                failures += 1;
            }
            continue;
        }
        const want = expected(verdict[4..]);
        if (got) |result| {
            std.debug.print("{s}: reference says {s}, warp decodes {d} bytes\n", .{ name, verdict, result.out_len });
            failures += 1;
            continue;
        } else |err| {
            const err_ok = for (want.errs) |e| {
                if (e == err) break true;
            } else false;
            const reason_ok = err != error.InvalidStream or want.reasons.len == 0 or for (want.reasons) |reason| {
                if (reason == diag.reason) break true;
            } else false;
            if (!err_ok or !reason_ok) {
                std.debug.print("{s}: reference says {s}, warp says {t} ({t} at {d})\n", .{ name, verdict, err, diag.reason, diag.offset.raw() });
                failures += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
    try testing.expect(count > 1500);
}

test "every prefix of a frame is Truncated, and frames measure themselves as they decode" {
    const gpa = testing.allocator;
    var dicts: Dictionaries = try .load(gpa);
    defer dicts.deinit(gpa);
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    const c = try corpus.Corpus.parse(frames);
    var it = c.records();
    var checked: usize = 0;
    while (it.next()) |r| {
        const params = r.fields[1];
        if (format(params) != .standard or std.mem.startsWith(u8, params, "concatenated")) continue;
        const z = r.fields[4];
        const in = try input(gpa, r.fields[2]);
        defer gpa.free(in);
        // What the frame says about itself.
        var fault: frame.Fault = undefined;
        const extent = try frame.extent(z, .standard, &fault);
        try testing.expectEqual(z.len, extent.len);
        try testing.expect(extent.bound >= in.len);
        const header = (try frame.parse(z, .standard, &fault)).zstd;
        if (header.content_size) |size| try testing.expectEqual(@as(u64, in.len), size);
        if (z.len > 2000 or checked >= 200) continue;
        checked += 1;
        const out = try gpa.alloc(u8, in.len);
        defer gpa.free(out);
        for (1..z.len) |n| {
            var diag: Diagnostic = .{};
            if (d.decompress(z[0..n], out, .{ .dictionaries = dicts.get(r.fields[3]), .frames = .one, .diagnostic = &diag })) |_| {
                std.debug.print("{s} {s}: the first {d} of {d} bytes decode\n", .{ params, r.fields[2], n, z.len });
                return error.TestUnexpectedResult;
            } else |err| {
                if (err != error.Truncated) {
                    std.debug.print("{s} {s}: the first {d} of {d} bytes: {t} ({t} at {d})\n", .{ params, r.fields[2], n, z.len, err, diag.reason, diag.offset.raw() });
                    return err;
                }
            }
        }
    }
    try testing.expect(checked >= 200);
}

test "zstd frame inspection: public helpers count concatenated and skippable frames" {
    var c = try zstd.Compressor.init(testing.allocator, .{ .max_input = .fromRaw(1024) });
    defer c.deinit();
    var out: [256]u8 = undefined;
    const a = try c.compress("abcabcabcabc", &out, .{});
    const b = try zstd.writeSkippable(out[a..], 9, "padding");
    const d = try c.compress("hello hello", out[a + b ..], .{});
    try testing.expectEqual(@as(?u64, 23), try zstd.contentSize(out[0 .. a + b + d], .standard));
    try testing.expectEqual(@as(u64, 23), try zstd.decompressBound(out[0 .. a + b + d], .standard));
    try testing.expectEqual(a, try zstd.frameLength(out[0 .. a + b + d], .standard));
    try testing.expectEqual(@as(?u64, 12), (try zstd.frameHeader(out[0..a], .standard)).zstd.content_size);
    const e = try c.compress("no declared size", &out, .{ .content_size = false });
    try testing.expectEqual(@as(?u64, null), try zstd.contentSize(out[0..e], .standard));
    try testing.expect((try zstd.decompressBound(out[0..e], .standard)) >= 16);
    try testing.expectError(error.Truncated, zstd.frameLength(out[0 .. e - 1], .standard));
}

test "zstd decode: caller window limit is checked for memory and reader inputs" {
    const d = try testing.allocator.create(Decompressor);
    defer testing.allocator.destroy(d);
    d.* = .init;
    const in = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x10, 0x01, 0x00, 0x00 };
    var diag: Diagnostic = .{};
    try testing.expectError(error.WindowTooLarge, d.decompress(&in, &.{}, .{ .max_window = .fromRaw(1024), .diagnostic = &diag }));
    try testing.expectEqual(Diagnostic.Reason.window_too_large, diag.reason);
    var r: std.Io.Reader = .fixed(&in);
    try testing.expectError(error.WindowTooLarge, d.decompressReader(&r, &.{}, .{ .max_window = .fromRaw(1024) }));
    try testing.expect((try d.decompress(&in, &.{}, .{ .max_window = .fromRaw(4096) })).finished);
}

test "zstd decode: a reader is asked for no byte past the one frame read" {
    const gpa = testing.allocator;
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    var c = try zstd.Compressor.init(gpa, .{ .max_input = .fromRaw(64) });
    defer c.deinit();
    for ([_][]const u8{ "", "a", "four", "a frame longer than any header" }) |in| for ([_]frame.Format{ .standard, .magicless }) |f| for ([_]bool{ true, false }) |checksum| {
        errdefer std.debug.print("{d} bytes, {t}, checksum {}\n", .{ in.len, f, checksum });
        var buffer: [128]u8 = undefined;
        // A skippable frame before it is read past.
        const skipped = if (f == .standard) try zstd.writeSkippable(&buffer, 0, "x") else 0;
        const n = skipped + try c.compress(in, buffer[skipped..], .{ .format = f, .checksum = checksum });
        // The frame is all the reader ever gives: any more is ReadFailed.
        var r: std.Io.Reader = .failing;
        r.buffer = &buffer;
        r.end = n;
        var out: [64]u8 = undefined;
        const result = try d.decompressReader(&r, &out, .{ .frames = .one, .format = f });
        try testing.expectEqual(n, result.in_len);
        try testing.expectEqualStrings(in, out[0..result.out_len]);
        try testing.expectEqual(@as(usize, 0), r.bufferedLen());
    };
}

test "zstd decode: a reader that fails where a frame may follow is ReadFailed" {
    const gpa = testing.allocator;
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    var c = try zstd.Compressor.init(gpa, .{ .max_input = .fromRaw(64) });
    defer c.deinit();
    const in = "one frame, and perhaps another";
    var buffer: [128]u8 = undefined;
    const n = try c.compress(in, &buffer, .{});
    // The start of another frame's magic number.
    @memcpy(buffer[n..][0..3], buffer[0..3]);
    var out: [64]u8 = undefined;
    // Before anything, after a frame, and inside the next one's start.
    for ([_]usize{ 0, n, n + 3 }) |given| {
        var r: std.Io.Reader = .failing;
        r.buffer = &buffer;
        r.end = given;
        try testing.expectError(error.ReadFailed, d.decompressReader(&r, &out, .{}));
        // The same bytes from a reader that ends.
        r = .fixed(buffer[0..given]);
        const whole = d.decompressReader(&r, &out, .{});
        if (given == n + 3) try testing.expectError(error.Truncated, whole) else try testing.expectEqual(given, (try whole).in_len);
    }
}

test "zstd: a repeat offset of zero reaches past any output, and any other as far as it says" {
    for ([_]u64{ 0, 1, std.math.maxInt(u32) - 1, std.math.maxInt(u32), 1 << 32, 1 << 40 }) |written| {
        const output = std.math.cast(usize, written) orelse continue;
        if (output == std.math.maxInt(usize)) continue; // no output is as long
        try testing.expect(decode.reach(0) > output);
    }
    for ([_]u32{ 1, 2, 1 << 31, std.math.maxInt(u32) }) |repeat| try testing.expectEqual(@as(usize, repeat), decode.reach(repeat));

    // RFC 8878, 3.1.1.5: after no literals the third repeat code is the first
    // offset less one, and the first offset of a frame is 1. A window of
    // 128 KiB, 1 KiB of one byte, then a block of that one sequence.
    const broken = "\x28\xb5\x2f\xfd\x00\x38" ++ "\x02\x20\x00x" ++ "\x3d\x00\x00" ++ "\x00\x01\x54\x00\x01\x00\x03";
    const d = try testing.allocator.create(Decompressor);
    defer testing.allocator.destroy(d);
    d.* = .init;
    var out: [2048]u8 = undefined;
    var diagnostic: Diagnostic = .{};
    try testing.expectError(error.InvalidStream, d.decompress(broken, &out, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(Diagnostic.Reason.bad_offset, diagnostic.reason);
}

test "zstd partial decode: every output length ends at the right literal or match byte" {
    const gpa = testing.allocator;
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    const in = try gen.alloc(gpa, .json, 39, 2000);
    defer gpa.free(in);
    var c = try zstd.Compressor.init(gpa, .{ .level = 6, .max_input = .fromRaw(in.len) });
    defer c.deinit();
    const compressed = try gpa.alloc(u8, zstd.Compressor.bound(in.len));
    defer gpa.free(compressed);
    const n = try c.compress(in, compressed, .{});
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    for (0..in.len + 1) |len| {
        const r = try d.decompress(compressed[0..n], out[0..len], .{ .partial = true });
        try testing.expectEqual(len, r.out_len);
        try testing.expectEqualSlices(u8, in[0..len], out[0..len]);
        try testing.expectEqual(len == in.len, r.finished);
    }
}

test "zstd partial decode: captured frames give their prefixes, including dictionaries" {
    const gpa = testing.allocator;
    var dicts: Dictionaries = try .load(gpa);
    defer dicts.deinit(gpa);
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    const c = try corpus.Corpus.parse(frames);
    var it = c.records();
    var checked: usize = 0;
    while (it.next()) |r| {
        if (std.mem.startsWith(u8, r.fields[1], "concatenated")) continue;
        const in = try input(gpa, r.fields[2]);
        defer gpa.free(in);
        const out = try gpa.alloc(u8, in.len);
        defer gpa.free(out);
        for ([_]usize{ 0, 1, 2, 3, 7, 31, 64, 127, 257, in.len / 2, in.len }) |limit| {
            const len = @min(limit, in.len);
            const decoded = try d.decompress(r.fields[4], out[0..len], .{ .dictionaries = dicts.get(r.fields[3]), .format = format(r.fields[1]), .partial = true });
            try testing.expectEqual(len, decoded.out_len);
            try testing.expectEqualSlices(u8, in[0..len], out[0..len]);
            try testing.expectEqual(len == in.len, decoded.finished);
        }
        checked += 1;
    }
    try testing.expect(checked > 1500);
}

test "zstd: a literal section shorter than the margin, at the output's end, reads nothing past the output" {
    // An empty raw literal section too long for the block to hold in place goes to the end of a
    // roomy output; a sequence taking no literal then took the fast path, whose 32-byte literal
    // copy read 32 bytes past the output's end (v0.2.0 to v0.4.5). Here the page after the
    // output is unmapped, so such a read faults in every build.
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    // warp's encoder, a 32-byte raw dictionary, and its first 16 bytes: one block of an empty raw
    // literal section and one sequence, a 16-byte match into the dictionary.
    const dictionary = [_]u8{
        0xde, 0xa7, 0x27, 0x46, 0xf8, 0x99, 0x85, 0x29, 0x87, 0x08, 0x7d, 0xe9, 0x90, 0x14, 0x04, 0xb6,
        0xdc, 0xca, 0x30, 0xd7, 0xaa, 0x52, 0x9f, 0x21, 0x27, 0x18, 0xb4, 0xfb, 0x6e, 0x1e, 0x33, 0x51,
    };
    const compressed = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x10, 0x35, 0x00, 0x00, 0x00, 0x01, 0x00, 0x03, 0x51, 0x40, 0x21, 0xf0, 0x2f, 0x22 };
    const page = std.heap.pageSize();
    // Room past a block and its margins, so the literals are placed at the output's end.
    const len = std.mem.alignForward(usize, decode.block_max + 4 * decode.margin, page);
    const mapping = try std.posix.mmap(null, len + page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    std.posix.munmap(@alignCast(mapping[len..]));
    defer std.posix.munmap(@alignCast(mapping[0..len]));
    const out = mapping[0..len];
    const dict = Dictionary.raw(&dictionary);
    var d: Decompressor = .init;
    const result = try d.decompress(&compressed, out, .{ .dictionaries = &.{&dict} });
    try testing.expectEqualSlices(u8, dictionary[0..16], out[0..result.out_len]);
}

/// One block of 769 literals in four Huffman streams, decoded through a table of two symbols a
/// lookup: `damage` is byte 109, in the third stream.
fn fourStreams(damage: u8) ![147]u8 {
    var frame_: [147]u8 = undefined;
    _ = try std.fmt.hexToBytes(&frame_, "28b52ffd6001024d040016702182321020001f001f00ff371cd069ffbf38fefdebfb7fffe32feeffc7f3de8f88553f766cef7dfdf8577fbfc5f8bed8defebfde3dffd77e8c366fdfff5ffdfedf8fa1dfefbbf5f7effdf557abdff1ff1bfffefff7febf3d5b45fb5bf9bdc5ffdf37c477fffef578dfffe66fefefffdffefebefeef0ffd71fc8ffdf63f5f15518f0fafffffde00");
    frame_[109] = damage;
    return frame_;
}

test "zstd: a Huffman stream that ends short of its last literal is refused, whole, in pieces, by workers and for a prefix" {
    const gpa = testing.allocator;
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    const window = try gpa.alloc(u8, 1 << 18);
    defer gpa.free(window);
    var workers: zstd.parallel.Decompressor = try .init(gpa, .{});
    defer workers.deinit();
    for ([_]struct { u8, bool }{ .{ 0xef, true }, .{ 0x37, false } }) |case| {
        const damage, const good = case;
        const in = try fourStreams(damage);
        var out: [769]u8 = undefined;
        for ([_]bool{ false, true }) |partial| {
            var diag: Diagnostic = .{};
            const got = d.decompress(&in, &out, .{ .partial = partial, .diagnostic = &diag });
            if (good) try testing.expectEqual(out.len, (try got).out_len) else {
                try testing.expectError(error.InvalidStream, got);
                try testing.expectEqual(Diagnostic.Reason.literals_size, diag.reason);
            }
        }
        const whole = out;
        const by_workers = workers.decompress(testing.io, &in, &out, .{});
        if (good) try testing.expectEqual(out.len, (try by_workers).out_len) else try testing.expectError(error.InvalidStream, by_workers);
        var stream: zstd.Decompress = .init(window, .{});
        const step = stream.decode(&in, &out);
        if (good) {
            try testing.expectEqual(out.len, (try step).out_len);
            try testing.expectEqualSlices(u8, &whole, &out);
        } else try testing.expectError(error.InvalidStream, step);
    }
}

test "zstd: an input of no bytes has no frame: nothing for all of them, Truncated for one" {
    const gpa = testing.allocator;
    const d = try gpa.create(Decompressor);
    defer gpa.destroy(d);
    d.* = .init;
    var workers: zstd.parallel.Decompressor = try .init(gpa, .{});
    defer workers.deinit();
    var out: [1]u8 = undefined;
    const nothing: Decompressor.Result = .{ .in_len = 0, .out_len = 0, .finished = true };
    try testing.expectEqual(nothing, try d.decompress("", &out, .{}));
    try testing.expectEqual(nothing, try workers.decompress(testing.io, "", &out, .{}));
    try testing.expectError(error.Truncated, d.decompress("", &out, .{ .frames = .one }));
    try testing.expectError(error.Truncated, workers.decompress(testing.io, "", &out, .{ .frames = .one }));
    var all: zstd.Decompress = .init(&.{}, .{});
    try all.finish();
    var one: zstd.Decompress = .init(&.{}, .{ .frames = .one });
    try testing.expectError(error.Truncated, one.finish());
}
