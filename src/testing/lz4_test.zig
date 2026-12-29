//! LZ4 against lz4 1.10.0 (testdata/lz4-*.corpus, captured in trials
//! warp/lz4): every block it wrote is the block warp writes at that level,
//! every frame it wrote decodes through every decoder entry, and every
//! mutated block and frame gets its verdict, but where the format lets the
//! two differ. Fuzzing checks the decoders against a plain one written here.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = @import("gen");
const corpus = @import("corpus.zig");
const lz4 = @import("../lz4.zig");
const whole_frames = @import("../lz4/frames.zig");
const sequence = @import("../lz4/sequence.zig");
const XxHash32 = @import("../checksum/xxhash.zig").XxHash32;

const blocks = @embedFile("lz4-blocks.corpus");
const frames = @embedFile("lz4-frames.corpus");
const invalid = @embedFile("lz4-invalid.corpus");

fn param(params: []const u8, name: []const u8) ?i64 {
    var it = std.mem.tokenizeScalar(u8, params, ' ');
    while (it.next()) |kv| {
        const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], name)) return std.fmt.parseInt(i64, kv[eq + 1 ..], 10) catch null;
    }
    return null;
}

test "lz4's blocks are warp's, at every level and destSize budget, and decode to their input" {
    const gpa = testing.allocator;
    var c: lz4.Compressor = try .init(gpa, .{ .level = 1, .max_level = 12 });
    defer c.deinit();
    const parsed = try corpus.Corpus.parse(blocks);
    var it = parsed.records();
    var count: usize = 0;
    while (it.next()) |r| : (count += 1) {
        errdefer std.debug.print("{s} {s}: {s}\n", .{ r.fields[0], r.fields[1], r.fields[2] });
        const in = try corpus.input(gpa, r.fields[2]);
        defer gpa.free(in);
        const block = r.fields[3];
        const consumed = try std.fmt.parseInt(usize, r.fields[4], 10);
        c.setLevel(@intCast(param(r.fields[1], "level").?));
        const out = try gpa.alloc(u8, lz4.blockBound(in.len));
        defer gpa.free(out);
        if (param(r.fields[1], "dest")) |budget| {
            const f = c.compressBlockDestSize(in, out[0..@intCast(budget)], .{});
            try testing.expectEqual(consumed, f.in_len);
            try testing.expectEqualSlices(u8, block, out[0..f.out_len]);
        } else {
            const n = try c.compressBlock(in, out, .{});
            try testing.expectEqualSlices(u8, block, out[0..n]);
            // A block one byte short of it is refused.
            if (n > 0) try testing.expectError(error.OutputTooSmall, c.compressBlock(in, out[0 .. n - 1], .{}));
        }
        const back = try gpa.alloc(u8, consumed + lz4.decompress_margin);
        defer gpa.free(back);
        for ([_]usize{ consumed, back.len }) |room| {
            const d = try lz4.decompressBlock(block, back[0..room], .{});
            try testing.expect(d.finished);
            try testing.expectEqualSlices(u8, in[0..consumed], back[0..d.out_len]);
        }
    }
    try testing.expect(count > 800);
}

/// How many of `bytes` are not `value`.
fn countOther(bytes: []const u8, value: u8) usize {
    return bytes.len - std.mem.countScalar(u8, bytes, value);
}

/// Decode `stream` through `Decompress`, `in_step` bytes of input and
/// `out_step` of output a call.
fn streamed(gpa: std.mem.Allocator, stream: []const u8, options: lz4.Decompress.Options, in_step: usize, out_step: usize) ![]u8 {
    const window = try gpa.alloc(u8, lz4.Decompress.memory(options.max_block_size));
    defer gpa.free(window);
    var d: lz4.Decompress = try .init(window, options);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const chunk = try gpa.alloc(u8, out_step);
    defer gpa.free(chunk);
    var at: usize = 0;
    while (true) {
        const step = try d.decode(stream[at..@min(stream.len, at + in_step)], chunk);
        at += step.in_len;
        try out.appendSlice(gpa, chunk[0..step.out_len]);
        if (step.status == .done) break;
        if (at == stream.len and step.status != .output_full) {
            try d.finish();
            break;
        }
    }
    return out.toOwnedSlice(gpa);
}

test "lz4's frames decode whole, streamed at any cut and through a reader, with their dictionary" {
    const gpa = testing.allocator;
    const parsed = try corpus.Corpus.parse(frames);
    var it = parsed.records();
    var count: usize = 0;
    while (it.next()) |r| : (count += 1) {
        errdefer std.debug.print("{s} {s}: {s}\n", .{ r.fields[0], r.fields[1], r.fields[2] });
        const in = try corpus.input(gpa, r.fields[2]);
        defer gpa.free(in);
        const dictionary = if (r.fields[3].len > 0) try corpus.input(gpa, r.fields[3]) else try gpa.alloc(u8, 0);
        defer gpa.free(dictionary);
        const frame = r.fields[4];
        const legacy = std.mem.startsWith(u8, r.fields[1], "-l");
        const max: @FieldType(lz4.Options, "max_block_size") = if (legacy) .literal("8MiB") else .literal("4MiB");
        const out = try gpa.alloc(u8, in.len + lz4.decompress_margin);
        defer gpa.free(out);
        const whole = try lz4.decompress(frame, out, .{ .dictionary = dictionary, .max_block_size = max });
        try testing.expect(whole.finished);
        try testing.expectEqual(frame.len, whole.in_len);
        try testing.expectEqualSlices(u8, in, out[0..whole.out_len]);
        // Exactly the content's room works too.
        const exact = try lz4.decompress(frame, out[0..in.len], .{ .dictionary = dictionary, .max_block_size = max });
        try testing.expectEqual(in.len, exact.out_len);
        for ([_][2]usize{ .{ 1, 4096 }, .{ 4096, 1 }, .{ 7, 300 }, .{ frame.len, 1 << 16 } }) |cut| {
            if ((cut[0] == 1 or cut[1] == 1) and in.len > 100_000) continue; // a byte at a time: the small ones say it
            const back = try streamed(gpa, frame, .{ .dictionary = dictionary, .max_block_size = max }, cut[0], cut[1]);
            defer gpa.free(back);
            try testing.expectEqualSlices(u8, in, back);
        }
        var input_buffer: [64]u8 = undefined;
        var input: std.testing.Reader = .init(&input_buffer, &.{.{ .buffer = frame }});
        const buffer = try gpa.alloc(u8, 4096 + lz4.Decompress.memory(max));
        defer gpa.free(buffer);
        var reader: lz4.Decompress.Reader = try .init(&input.interface, buffer, .{ .dictionary = dictionary, .max_block_size = max });
        const read = try reader.interface.allocRemaining(gpa, .unlimited);
        defer gpa.free(read);
        try testing.expectEqualSlices(u8, in, read);
    }
    try testing.expect(count > 140);
}

/// Whether a block breaks the encoder's end-of-block rules (its last five
/// bytes literals, its last match twelve before its end), which the format
/// lets a decoder refuse, and lz4's does relative to its output buffer.
fn endRulesBroken(block: []const u8) bool {
    var ip: usize = 0;
    var op: usize = 0;
    var last_match_start: ?usize = null;
    var last_lits: usize = 0;
    while (ip < block.len) {
        const token = block[ip];
        ip += 1;
        var lit: usize = token >> 4;
        if (lit == 15) while (ip < block.len) {
            lit += block[ip];
            ip += 1;
            if (block[ip - 1] != 255) break;
        };
        ip += lit;
        op += lit;
        last_lits = lit;
        if (ip >= block.len) break;
        ip += 2;
        var len: usize = token & 15;
        if (len == 15) while (ip < block.len) {
            len += block[ip];
            ip += 1;
            if (block[ip - 1] != 255) break;
        };
        last_match_start = op;
        op += len + 4;
        last_lits = 0;
    }
    if (last_match_start) |start| return last_lits < 5 or op - start < 12 or op < 13;
    return false;
}

/// The same for every compressed block of a frame.
fn frameEndRulesBroken(stream: []const u8) bool {
    var at: usize = 0;
    while (at < stream.len) {
        const f = lz4.frameHeader(stream[at..]) catch return false;
        switch (f) {
            .skippable => |s| at += 8 + s.len,
            .legacy => return false,
            .standard => |s| {
                at += s.header_len;
                while (at + 4 <= stream.len) {
                    const v = std.mem.readInt(u32, stream[at..][0..4], .little);
                    at += 4;
                    if (v == 0) break;
                    const len = v & 0x7fff_ffff;
                    if (at + len > stream.len) return false;
                    if (v & 0x8000_0000 == 0 and endRulesBroken(stream[at..][0..len])) return true;
                    at += len + @as(usize, if (s.header.block_checksum) 4 else 0);
                }
                if (s.header.content_checksum) at += 4;
            },
        }
    }
    return false;
}

test "mutated blocks and frames get lz4's verdict, where the format lets the two differ said why" {
    const gpa = testing.allocator;
    const parsed = try corpus.Corpus.parse(invalid);
    var it = parsed.records();
    const out = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(out);
    var count: usize = 0;
    var differ: usize = 0;
    while (it.next()) |r| : (count += 1) {
        errdefer std.debug.print("{s}: {s}\n", .{ r.fields[0], r.fields[4] });
        const dictionary = if (r.fields[2].len > 0) try corpus.input(gpa, r.fields[2]) else try gpa.alloc(u8, 0);
        defer gpa.free(dictionary);
        const stream = r.fields[3];
        const verdict = r.fields[4];
        const is_block = std.mem.eql(u8, r.fields[1], "block");
        var diagnostic: lz4.Diagnostic = .{};
        const ours: anyerror!usize = if (is_block)
            (if (lz4.decompressBlock(stream, out, .{ .history = dictionary, .diagnostic = &diagnostic })) |d| d.out_len else |e| e)
        else
            (if (lz4.decompress(stream, out, .{ .dictionary = dictionary, .diagnostic = &diagnostic })) |d| d.out_len else |e| e);
        // The streaming decoder answers as the whole-buffer one.
        if (!is_block) {
            const back = streamed(gpa, stream, .{ .dictionary = dictionary }, 13, 777);
            if (ours) |n| {
                const b = try back;
                defer gpa.free(b);
                try testing.expectEqualSlices(u8, out[0..n], b);
            } else |e| try testing.expectError(e, back);
        }
        if (std.mem.startsWith(u8, verdict, "ok ")) {
            var fields = std.mem.tokenizeScalar(u8, verdict[3..], ' ');
            const len = try std.fmt.parseInt(usize, fields.next().?, 10);
            const crc = try std.fmt.parseInt(u32, fields.next().?, 10);
            const n = ours catch |err| {
                // lz4 fills an offset of zero with zeros; the format calls it
                // invalid, and warp refuses it.
                try testing.expectEqual(error.InvalidStream, err);
                try testing.expectEqual(lz4.Diagnostic.Reason.zero_offset, diagnostic.reason);
                differ += 1;
                continue;
            };
            try testing.expectEqual(len, n);
            try testing.expectEqual(crc, std.hash.Crc32.hash(out[0..n]));
        } else {
            if (ours) |_| {
                // Decoded where lz4 refused: only a block the encoder's end
                // rules forbid, which the format lets a decoder take.
                try testing.expect(if (is_block) endRulesBroken(stream) else frameEndRulesBroken(stream));
                differ += 1;
            } else |_| {}
        }
    }
    try testing.expect(count > 700);
    // The differences are the exception.
    try testing.expect(differ * 20 < count);
}

test "skippable frames, concatenation, one frame at a time and the dictionary's ID" {
    const gpa = testing.allocator;
    var c: lz4.Compressor = try .init(gpa, .{ .dictionary = "a dictionary of words the input repeats" });
    defer c.deinit();
    const in = "the input repeats words of a dictionary, a dictionary of words";
    var buf: [4096]u8 = undefined;
    var at = try lz4.writeSkippable(&buf, 3, "skip me");
    at += try c.compress(in, buf[at..], .{ .dictionary_id = 7 });
    const first_end = at;
    at += try lz4.writeSkippable(buf[at..], 0, "");
    at += try c.compress(in, buf[at..], .{ .independent = false, .block_checksum = true });
    var out: [256]u8 = undefined;
    const all = try lz4.decompress(buf[0..at], &out, .{ .dictionary = "a dictionary of words the input repeats" });
    try testing.expectEqualStrings(in ++ in, out[0..all.out_len]);
    const one = try lz4.decompress(buf[0..at], &out, .{ .frames = .one, .dictionary = "a dictionary of words the input repeats" });
    try testing.expectEqual(first_end, one.in_len);
    try testing.expectEqualStrings(in, out[0..one.out_len]);
    var diagnostic: lz4.Diagnostic = .{};
    try testing.expectError(error.DictionaryMismatch, lz4.decompress(buf[0..at], &out, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(lz4.Diagnostic.Reason.dictionary_mismatch, diagnostic.reason);
    try testing.expectError(error.DictionaryMismatch, lz4.decompress(buf[0..at], &out, .{ .dictionary = "x", .dictionary_id = 8 }));
    // Trailing bytes that start no frame.
    try testing.expectError(error.InvalidStream, lz4.decompress(buf[0 .. at + 3], &out, .{ .dictionary = "a dictionary of words the input repeats", .diagnostic = &diagnostic }));
    try testing.expectEqual(lz4.Diagnostic.Reason.trailing_data, diagnostic.reason);
    // Partial output stops at a full buffer with a prefix.
    const partial = try lz4.decompress(buf[0..at], out[0..10], .{ .partial = true, .dictionary = "a dictionary of words the input repeats" });
    try testing.expect(!partial.finished);
    try testing.expectEqualStrings(in[0..10], out[0..10]);
    try testing.expectError(error.OutputTooSmall, lz4.decompress(buf[0..at], out[0..10], .{ .dictionary = "a dictionary of words the input repeats" }));
    // Every cut of the input is truncated, but where a frame ends.
    for (0..at) |n| {
        const complete = n == 15 or n == first_end or n == first_end + 8;
        if (lz4.decompress(buf[0..n], &out, .{ .dictionary = "a dictionary of words the input repeats" })) |_| {
            try testing.expect(complete);
        } else |err| {
            try testing.expect(!complete);
            try testing.expectEqual(error.Truncated, err);
        }
    }
}

test "a frame that decodes to more than the output is refused, stored or compressed, unless partial takes its prefix" {
    const gpa = testing.allocator;
    var c: lz4.Compressor = try .init(gpa, .{});
    defer c.deinit();
    var frame: [2048]u8 = undefined;
    var out: [1000]u8 = undefined;
    // Noise is stored, zeros compressed.
    for ([_]gen.Kind{ .noise, .zeros }) |kind| {
        const in = try gen.alloc(gpa, kind, 61, out.len);
        defer gpa.free(in);
        const n = try c.compress(in, &frame, .{});
        try testing.expectEqual(kind == .noise, n > in.len);
        for ([_]usize{ 0, 1, 100, 999 }) |room| {
            errdefer std.debug.print("{t}, {d} bytes of room\n", .{ kind, room });
            try testing.expectError(error.OutputTooSmall, lz4.decompress(frame[0..n], out[0..room], .{}));
            const partial = try lz4.decompress(frame[0..n], out[0..room], .{ .partial = true });
            try testing.expect(!partial.finished);
            try testing.expectEqualSlices(u8, in[0..room], out[0..partial.out_len]);
        }
        const whole = try lz4.decompress(frame[0..n], &out, .{});
        try testing.expect(whole.finished);
        try testing.expectEqualSlices(u8, in, out[0..whole.out_len]);
    }
}

test "skippable frames alone are a complete input, whole, streamed and through the reader, and cut short are not" {
    const gpa = testing.allocator;
    var buf: [64]u8 = undefined;
    const one = try lz4.writeSkippable(&buf, 3, "skip me");
    const both = one + try lz4.writeSkippable(buf[one..], 0, "");
    const window = try gpa.alloc(u8, 4096 + lz4.Decompress.memory(.literal("4MiB")));
    defer gpa.free(window);
    for ([_]lz4.Frames{ .all, .one }) |which| for (0..both + 1) |n| {
        errdefer std.debug.print("{t}, {d} bytes\n", .{ which, n });
        const complete = n == one or n == both;
        const whole = lz4.decompress(buf[0..n], &.{}, .{ .frames = which });
        const back = streamed(gpa, buf[0..n], .{ .frames = which }, 5, 16);
        var source: std.Io.Reader = .fixed(buf[0..n]);
        var reader: lz4.Decompress.Reader = try .init(&source, window, .{ .frames = which });
        if (complete) {
            const r = try whole;
            try testing.expect(r.finished);
            try testing.expectEqual(n, r.in_len);
            const b = try back;
            defer gpa.free(b);
            try testing.expectEqual(@as(usize, 0), b.len);
            try testing.expectError(error.EndOfStream, reader.interface.takeByte());
        } else {
            try testing.expectError(error.Truncated, whole);
            try testing.expectError(error.Truncated, back);
            try testing.expectError(error.ReadFailed, reader.interface.takeByte());
            try testing.expectEqual(@as(?lz4.Error, error.Truncated), reader.err());
        }
    };
}

test "a skippable frame refuses a payload its header cannot name, unread" {
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;
    // Lengths and no bytes behind them: the refusal touches none.
    var byte = [_]u8{'x'};
    var payload: []const u8 = &byte;
    payload.len = 1 << 32;
    var out: []u8 = &byte;
    out.len = payload.len + 8;
    try testing.expectError(error.OutputTooSmall, lz4.writeSkippable(out, 0, payload));
}

test "a skippable frame of the longest payload a header names is passed over whole" {
    if (@bitSizeOf(usize) < 64 or builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const page = std.heap.pageSize();
    const len: u32 = std.math.maxInt(u32);
    for ([_]u32{ len, len - 7 }) |payload| {
        var small: [64]u8 = undefined;
        var c: lz4.Compressor = try .init(testing.allocator, .{});
        defer c.deinit();
        const n = try c.compress("after it", &small, .{});
        // Pages that read as zeros and are never written but at the ends, so no memory holds them.
        const total = 8 + @as(usize, payload) + n;
        const mapping = std.posix.mmap(null, std.mem.alignForward(usize, total, page), .{ .READ = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return error.SkipZigTest;
        defer std.posix.munmap(mapping);
        const first = mapping[0..page];
        const last = mapping[std.mem.alignBackward(usize, total - n, page)..];
        try std.process.protectMemory(first, .{ .read = true, .write = true });
        try std.process.protectMemory(@alignCast(last), .{ .read = true, .write = true });
        _ = try lz4.writeSkippable(first, 3, "");
        std.mem.writeInt(u32, first[4..8], payload, .little);
        @memcpy(mapping[total - n .. total], small[0..n]);
        var out: [16]u8 = undefined;
        const r = try lz4.decompress(mapping[0..total], &out, .{});
        try testing.expectEqual(total, r.in_len);
        try testing.expectEqualStrings("after it", out[0..r.out_len]);
    }
}

test "a content checksum is computed where it is checked, and only there" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 16, 200_000);
    defer gpa.free(in);
    const options: lz4.Compressor.Frame = .{ .block_size = .@"64KiB", .content_checksum = true };
    var c: lz4.Compressor = try .init(gpa, .{});
    defer c.deinit();
    const frame = try gpa.alloc(u8, lz4.Compressor.bound(in.len, options));
    defer gpa.free(frame);
    const n = try c.compress(in, frame, options);
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    const window = try gpa.alloc(u8, lz4.Decompress.memory(.fromRaw(1 << 16)));
    defer gpa.free(window);
    for ([_]bool{ true, false }) |verify| {
        const hashed: usize = if (verify) in.len else 0;
        whole_frames.testing.hashed = 0;
        const r = try lz4.decompress(frame[0..n], out, .{ .verify_checksum = verify });
        try testing.expectEqualSlices(u8, in, out[0..r.out_len]);
        try testing.expectEqual(hashed, whole_frames.testing.hashed);
        // Blocks given straight to the output, and by way of the window.
        for ([_]usize{ in.len, 1000 }) |room| {
            var d: lz4.Decompress = try .init(window, .{ .max_block_size = .fromRaw(1 << 16), .verify_checksum = verify });
            var at: usize = 0;
            var got: usize = 0;
            while (got != in.len) {
                const step = try d.decode(frame[at..n], out[got..][0..@min(room, in.len - got)]);
                at += step.in_len;
                got += step.out_len;
            }
            try testing.expectEqualSlices(u8, in, out);
            try testing.expectEqual(hashed, d.hash.count);
        }
    }
}

test "lz4 resumable coders: a content checksum is written and checked past 4 GiB of content" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .runs, 3, 100_000);
    defer gpa.free(in);
    const options: lz4.Compress.Options = .{ .frame = .{ .block_size = .@"64KiB", .content_checksum = true } };
    const buffer = try gpa.alignedAlloc(u8, .@"64", lz4.Compress.memory(options));
    defer gpa.free(buffer);
    const frame = try gpa.alloc(u8, lz4.Compressor.bound(in.len, options.frame));
    defer gpa.free(frame);

    // As if 4 GiB went before that left the lanes as they started: the length
    // counts modulo 2^32, so the checksum is that of `in` alone.
    var c: lz4.Compress = try .initBuffer(buffer, options);
    c.hash.count = 1 << 32;
    var n: usize = 0;
    var taken: usize = 0;
    while (taken != in.len) {
        const step = try c.write(in[taken..], frame[n..]);
        taken += step.in_len;
        n += step.out_len;
    }
    const end = try c.finish(frame[n..]);
    try testing.expect(end.done);
    n += end.out_len;
    try testing.expectEqual(XxHash32.hash(0, in), std.mem.readInt(u32, frame[n - 4 ..][0..4], .little));

    const window = try gpa.alloc(u8, lz4.Decompress.memory(.fromRaw(1 << 16)));
    defer gpa.free(window);
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    var d: lz4.Decompress = try .init(window, .{ .max_block_size = .fromRaw(1 << 16) });
    // The descriptor starts the count.
    const descriptor = try d.decode(frame[0..7], out);
    try testing.expectEqual(@as(usize, 7), descriptor.in_len);
    d.hash.count = 1 << 32;
    const step = try d.decode(frame[7..n], out);
    try testing.expectEqual(n - 7, step.in_len);
    try testing.expectEqualSlices(u8, in, out[0..step.out_len]);
    try d.finish();
}

test "legacy frames round-trip, end at the input's end or at a frame, and need an 8 MiB window" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .runs, 3, 9 << 20);
    defer gpa.free(in);
    var c: lz4.Compressor = try .init(gpa, .{ .level = 2 });
    defer c.deinit();
    const f: lz4.Compressor.Frame = .{ .format = .legacy };
    const frame = try gpa.alloc(u8, lz4.Compressor.bound(in.len, f) + 64);
    defer gpa.free(frame);
    var n = try c.compress(in, frame, f);
    n += try c.compress("tail", frame[n..], .{});
    const out = try gpa.alloc(u8, in.len + 4);
    defer gpa.free(out);
    const r = try lz4.decompress(frame[0..n], out, .{ .max_block_size = .literal("8MiB") });
    try testing.expectEqualSlices(u8, in, out[0..in.len]);
    try testing.expectEqualStrings("tail", out[in.len..r.out_len]);
    const back = try streamed(gpa, frame[0..n], .{ .max_block_size = .literal("8MiB") }, 100_000, 1 << 20);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, out[0..r.out_len], back);
    try testing.expectError(error.InvalidStream, streamed(gpa, frame[0..n], .{}, 100_000, 1 << 20));
}

test "four bytes after a legacy frame, and no more, are what the whole-buffer decoder takes them for" {
    const gpa = testing.allocator;
    var c: lz4.Compressor = try .init(gpa, .{});
    defer c.deinit();
    var in: [128]u8 = undefined;
    const n = try c.compress("a legacy frame", &in, .{ .format = .legacy });
    const max: @FieldType(lz4.Options, "max_block_size") = .literal("8MiB");
    var out: [64]u8 = undefined;
    // Bytes that start no frame, and a frame's magic with nothing after it.
    for ([_][4]u8{ @splat(0xff), .{ 0x04, 0x22, 0x4d, 0x18 } }, [_]lz4.Error{ error.InvalidStream, error.Truncated }) |last, refusal| {
        in[n..][0..4].* = last;
        var whole: lz4.Diagnostic = .{};
        try testing.expectError(refusal, lz4.decompress(in[0 .. n + 4], &out, .{ .max_block_size = max, .diagnostic = &whole }));
        for ([_]usize{ 1, 3, n + 4 }) |step| {
            errdefer std.debug.print("{t}, {d} bytes a call\n", .{ refusal, step });
            var pieces: lz4.Diagnostic = .{};
            try testing.expectError(refusal, streamed(gpa, in[0 .. n + 4], .{ .max_block_size = max, .diagnostic = &pieces }, step, 64));
            try testing.expectEqual(whole.reason, pieces.reason);
        }
    }
    // A legacy frame's magic is a frame of nothing.
    in[n..][0..4].* = .{ 0x02, 0x21, 0x4c, 0x18 };
    const r = try lz4.decompress(in[0 .. n + 4], &out, .{ .max_block_size = max });
    try testing.expectEqualStrings("a legacy frame", out[0..r.out_len]);
    for ([_]usize{ 1, 3, n + 4 }) |step| {
        const back = try streamed(gpa, in[0 .. n + 4], .{ .max_block_size = max }, step, 64);
        defer gpa.free(back);
        try testing.expectEqualStrings("a legacy frame", back);
    }
}

/// Compress `in` through `Compress`, `step` bytes of input a call and
/// with a flush every `flush_every` calls (0: none).
fn compressStreamed(gpa: std.mem.Allocator, in: []const u8, options: lz4.Compress.Options, step: usize, flush_every: usize) ![]u8 {
    var s: lz4.Compress = try .init(gpa, options);
    defer s.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [1000]u8 = undefined;
    var at: usize = 0;
    var calls: usize = 0;
    while (at < in.len) : (calls += 1) {
        const w = try s.write(in[at..@min(in.len, at + step)], &chunk);
        at += w.in_len;
        try out.appendSlice(gpa, chunk[0..w.out_len]);
        if (flush_every != 0 and calls % flush_every == 0) while (true) {
            const d = try s.flush(&chunk);
            try out.appendSlice(gpa, chunk[0..d.out_len]);
            if (d.done) break;
        };
    }
    while (true) {
        const d = try s.finish(&chunk);
        try out.appendSlice(gpa, chunk[0..d.out_len]);
        if (d.done) break;
    }
    return out.toOwnedSlice(gpa);
}

test "a frame whose end is under way takes neither input nor a flush" {
    var s: lz4.Compress = try .init(testing.allocator, .{});
    defer s.deinit();
    var out: [64]u8 = undefined;
    var n = (try s.write("abc", &out)).out_len;
    while (s.phase != .finishing) {
        const step = try s.finish(out[n..][0..1]);
        n += step.out_len;
        try testing.expect(!step.done);
    }
    try testing.expectError(error.Finished, s.write("d", out[n..]));
    try testing.expectError(error.Finished, s.flush(out[n..]));
    const end = try s.finish(out[n..]);
    try testing.expect(end.done);
    n += end.out_len;
    var back: [3]u8 = undefined;
    const r = try lz4.decompress(out[0..n], &back, .{});
    try testing.expectEqual(n, r.in_len);
    try testing.expectEqualStrings("abc", back[0..r.out_len]);
}

test "streamed compression writes the whole-buffer frame however the input arrives, and flushes decode" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 4, 300_000);
    defer gpa.free(in);
    for ([_]i32{ 1, 2, 9, 10 }) |level| for ([_]bool{ true, false }) |independent| {
        const frame: lz4.Compressor.Frame = .{ .block_size = .@"64KiB", .independent = independent, .block_checksum = true };
        var c: lz4.Compressor = try .init(gpa, .{ .level = level });
        defer c.deinit();
        const whole = try gpa.alloc(u8, lz4.Compressor.bound(in.len, frame));
        defer gpa.free(whole);
        const n = try c.compress(in, whole, frame);
        for ([_]usize{ 1, 777, 65536, in.len }) |step| {
            if (step == 1 and level > 2) continue;
            const s = try compressStreamed(gpa, in, .{ .compressor = .{ .level = level }, .frame = frame, .pledged_size = .fromRaw(in.len) }, step, 0);
            defer gpa.free(s);
            try testing.expectEqualSlices(u8, whole[0..n], s);
        }
        const flushed = try compressStreamed(gpa, in, .{ .compressor = .{ .level = level }, .frame = frame }, 5000, 3);
        defer gpa.free(flushed);
        const out = try gpa.alloc(u8, in.len);
        defer gpa.free(out);
        const r = try lz4.decompress(flushed, out, .{});
        try testing.expectEqualSlices(u8, in, out[0..r.out_len]);
    };
    // A pledge the content does not keep is refused.
    var s: lz4.Compress = try .init(gpa, .{ .pledged_size = .fromRaw(10) });
    defer s.deinit();
    var chunk: [64]u8 = undefined;
    _ = try s.write("short", &chunk);
    try testing.expectError(error.SizeMismatch, s.finish(&chunk));
}

test "streamed compression of whole blocks given at once reads them from the input, and keeps what lies past its output" {
    const gpa = testing.allocator;
    const mark = 0xa5;
    const Case = struct { kind: gen.Kind, len: usize, frame: lz4.Compressor.Frame };
    for ([_]Case{
        .{ .kind = .noise, .len = 4 << 16, .frame = .{ .block_size = .@"64KiB" } },
        .{ .kind = .text, .len = 4 << 16, .frame = .{ .block_size = .@"64KiB", .block_checksum = true } },
        .{ .kind = .runs, .len = 8 << 20, .frame = .{ .format = .legacy } },
    }) |c| {
        const in = try gen.alloc(gpa, c.kind, 16, c.len);
        defer gpa.free(in);
        const bound = lz4.Compressor.bound(in.len, c.frame);
        var compressor: lz4.Compressor = try .init(gpa, .{});
        defer compressor.deinit();
        const whole = try gpa.alloc(u8, bound);
        defer gpa.free(whole);
        const n = try compressor.compress(in, whole, c.frame);

        const out = try gpa.alloc(u8, bound);
        defer gpa.free(out);
        var s: lz4.Compress = try .init(gpa, .{ .frame = c.frame, .pledged_size = .fromRaw(in.len) });
        defer s.deinit();
        @memset(s.input, mark);
        @memset(out, mark);
        const step = try s.write(in, out);
        try testing.expectEqual(in.len, step.in_len);
        try testing.expectEqual(@as(usize, 0), countOther(s.input, mark));
        try testing.expectEqual(@as(usize, 0), countOther(out[step.out_len..], mark));
        const end = try s.finish(out[step.out_len..]);
        try testing.expect(end.done);
        try testing.expectEqualSlices(u8, whole[0..n], out[0 .. step.out_len + end.out_len]);

        // Into an output a block does not fit; and an input that starts
        // inside a block, by way of the stage.
        for ([_]usize{ 0, 1 }) |before| {
            s.reset();
            var got: std.ArrayList(u8) = .empty;
            defer got.deinit(gpa);
            const some = out[0..5000];
            var at: usize = 0;
            while (at < in.len) {
                const w = try s.write(in[at..if (at < before) before else in.len], some);
                at += w.in_len;
                try got.appendSlice(gpa, some[0..w.out_len]);
            }
            while (true) {
                const d = try s.finish(some);
                try got.appendSlice(gpa, some[0..d.out_len]);
                if (d.done) break;
            }
            try testing.expectEqualSlices(u8, whole[0..n], got.items);
        }
    }
}

/// Give `s` the whole of `in`, then end its block or its frame, the output
/// after `out`.
fn give(gpa: std.mem.Allocator, s: *lz4.Compress, in: []const u8, end: enum { flush, finish }, out: *std.ArrayList(u8)) !void {
    var chunk: [1000]u8 = undefined;
    var at: usize = 0;
    while (at < in.len) {
        const w = try s.write(in[at..], &chunk);
        at += w.in_len;
        try out.appendSlice(gpa, chunk[0..w.out_len]);
    }
    while (true) {
        const d = switch (end) {
            .flush => try s.flush(&chunk),
            .finish => try s.finish(&chunk),
        };
        try out.appendSlice(gpa, chunk[0..d.out_len]);
        if (d.done) return;
    }
}

test "linked streams: a block refers into its own frame's blocks only, whatever their lengths and what came before a reset" {
    const gpa = testing.allocator;
    const before = try gen.alloc(gpa, .noise, 11, 40_000);
    defer gpa.free(before);
    const other = try gen.alloc(gpa, .noise, 12, 1000);
    defer gpa.free(other);
    // One 5,000-byte run of noise over and over, so every block but the
    // first finds itself in the ones before.
    const lens = [_]usize{ 30_000, 300, 20_000, 7, 1, 10_000 };
    const repeated = try gpa.alloc(u8, 60_308);
    defer gpa.free(repeated);
    for (repeated, 0..) |*b, i| b.* = before[i % 5000];
    const out = try gpa.alloc(u8, repeated.len);
    defer gpa.free(out);
    for ([_]i32{ 1, 2, 3, 9, 12 }) |level| {
        errdefer std.debug.print("level {d}\n", .{level});
        var s: lz4.Compress = try .init(gpa, .{ .compressor = .{ .level = level }, .frame = .{ .block_size = .@"64KiB", .independent = false } });
        defer s.deinit();
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(gpa);
        try give(gpa, &s, before, .finish, &frame);
        // The frame before ended with the bytes this one does.
        s.reset();
        frame.clearRetainingCapacity();
        try give(gpa, &s, other, .flush, &frame);
        try give(gpa, &s, before[39_000..], .finish, &frame);
        var r = try lz4.decompress(frame.items, out, .{});
        try testing.expectEqual(@as(usize, 2000), r.out_len);
        try testing.expectEqualSlices(u8, other, out[0..1000]);
        try testing.expectEqualSlices(u8, before[39_000..], out[1000..2000]);
        // Blocks that shrink and grow.
        s.reset();
        frame.clearRetainingCapacity();
        var at: usize = 0;
        for (lens) |len| {
            try give(gpa, &s, repeated[at..][0..len], .flush, &frame);
            at += len;
        }
        try give(gpa, &s, "", .finish, &frame);
        r = try lz4.decompress(frame.items, out, .{});
        try testing.expectEqualSlices(u8, repeated, out[0..r.out_len]);
        try testing.expect(frame.items.len < repeated.len / 4);
    }
}

test "linked blocks: the next refers into what the last block took, filled to a budget or written after a refusal" {
    const gpa = testing.allocator;
    const noise = try gen.alloc(gpa, .noise, 21, 6000);
    defer gpa.free(noise);
    var out: [4096]u8 = undefined;
    var back: [6000]u8 = undefined;
    for ([_]i32{ -3, 1, 2, 3, 9, 10, 12 }) |level| {
        errdefer std.debug.print("level {d}\n", .{level});
        var c: lz4.Compressor = try .init(gpa, .{ .level = level });
        defer c.deinit();
        // An input cut into blocks by a budget, each given all that is left.
        var at: usize = 0;
        while (at < noise.len) {
            const f = c.compressBlockDestSize(noise[at..], out[0..500], .{ .history = if (at == 0) .none else .previous });
            try testing.expect(f.in_len > 0);
            const d = try lz4.decompressBlock(out[0..f.out_len], &back, .{ .history = noise[0..at] });
            try testing.expectEqualSlices(u8, noise[at..][0..f.in_len], back[0..d.out_len]);
            at += f.in_len;
        }
        // A block refused and written again with room: half of it is the
        // block before, in another place.
        const first = noise[0..2000];
        var second: [2000]u8 = undefined;
        @memcpy(second[0..1000], first[1000..]);
        @memcpy(second[1000..], noise[2000..3000]);
        _ = try c.compressBlock(first, &out, .{});
        try testing.expectError(error.OutputTooSmall, c.compressBlock(&second, out[0..10], .{ .history = .previous }));
        const n = try c.compressBlock(&second, &out, .{ .history = .previous });
        try testing.expect(n < 1500);
        const d = try lz4.decompressBlock(out[0..n], &back, .{ .history = first });
        try testing.expectEqualSlices(u8, &second, back[0..d.out_len]);
    }
}

test "linked blocks: a block refused and stored as it is precedes the next, for its decoder" {
    const gpa = testing.allocator;
    const noise = try gen.alloc(gpa, .noise, 22, 9000);
    defer gpa.free(noise);
    // Four blocks: the second and the third do not compress, and the last is
    // most of the third again and some of the second.
    var in: [12_000]u8 = undefined;
    @memcpy(in[0..9000], noise);
    @memcpy(in[9000..11_000], in[6500..8500]);
    @memcpy(in[11_000..], in[3500..4500]);
    var out: [4096]u8 = undefined;
    var back: [in.len]u8 = undefined;
    for ([_]i32{ -3, 1, 2, 3, 9, 10, 12 }) |level| {
        errdefer std.debug.print("level {d}\n", .{level});
        var c: lz4.Compressor = try .init(gpa, .{ .level = level });
        defer c.deinit();
        var at: usize = 0;
        while (at < in.len) : (at += 3000) {
            const block = in[at..][0..3000];
            const history: lz4.Compressor.History = if (at == 0) .none else .previous;
            // Given less room than its length, as for a stored block.
            const n = c.compressBlock(block, out[0 .. block.len - 1], .{ .history = history }) catch |err| {
                try testing.expectEqual(error.OutputTooSmall, err);
                try testing.expect(at < 9000);
                @memcpy(back[at..][0..block.len], block);
                continue;
            };
            try testing.expect(at == 9000);
            // It refers into the block refused: 2,000 of its bytes are there.
            try testing.expect(n < 1200);
            var again: [3000]u8 = undefined;
            try testing.expectEqual(block.len, try reference(out[0..n], &again, back[0..at]));
            try testing.expectEqualSlices(u8, block, &again);
            const d = try lz4.decompressBlock(out[0..n], back[at..], .{ .history = back[0..at] });
            try testing.expectEqual(block.len, d.out_len);
        }
        try testing.expectEqualSlices(u8, &in, &back);
    }
}

test "linked blocks apart in memory: the next refers into the last 64 KiB of a longer one, however little of it was searched" {
    const gpa = testing.allocator;
    // One match takes all of the first block but its ends, so the parsers
    // index next to nothing of it. A byte apart, the two are not one prefix.
    const in = try gpa.alloc(u8, 200_000 + 1 + 3000);
    defer gpa.free(in);
    @memset(in, 0);
    const first = in[0..200_000];
    const second = in[200_001..];
    gen.fill(.noise, 41, second[1000..1100]);
    const out = try gpa.alloc(u8, lz4.blockBound(first.len));
    defer gpa.free(out);
    const back = try gpa.alloc(u8, first.len);
    defer gpa.free(back);
    for ([_]i32{ -3, 1, 2, 3, 6, 9, 10, 12 }) |level| {
        errdefer std.debug.print("level {d}\n", .{level});
        var c: lz4.Compressor = try .init(gpa, .{ .level = level });
        defer c.deinit();
        var n = try c.compressBlock(first, out, .{});
        var d = try lz4.decompressBlock(out[0..n], back, .{});
        try testing.expectEqualSlices(u8, first, back[0..d.out_len]);
        n = try c.compressBlock(second, out, .{ .history = .previous });
        d = try lz4.decompressBlock(out[0..n], back, .{ .history = first });
        try testing.expectEqualSlices(u8, second, back[0..d.out_len]);
    }
}

test "linked blocks go on over the point where a used compressor moves its positions down" {
    const gpa = testing.allocator;
    const noise = try gen.alloc(gpa, .noise, 73, 4096);
    defer gpa.free(noise);
    const twice = try std.mem.concat(gpa, u8, &.{ noise, noise });
    defer gpa.free(twice);
    var want: [2][8192]u8 = undefined;
    var got: [8192]u8 = undefined;
    for ([_]i32{ 2, 3, 9, 12 }) |level| {
        // Its input apart in memory from the block before, and right after it.
        var lens: [2]usize = undefined;
        for (0..2) |i| {
            var fresh: lz4.Compressor = try .init(gpa, .{ .level = level });
            defer fresh.deinit();
            _ = try fresh.compressBlock(twice[0..noise.len], &got, .{});
            lens[i] = try fresh.compressBlock(if (i == 0) noise else twice[noise.len..], &want[i], .{ .history = .previous });
            try testing.expect(lens[i] < 100);
        }
        // An unlinked block takes 64 KiB of positions and its length: one of
        // these pairs starts before 2^30 and ends after it.
        for (0..2) |i| {
            var c: lz4.Compressor = try .init(gpa, .{ .level = level });
            defer c.deinit();
            for (0..(1 << 14) - 20) |_| _ = try c.compressBlock("x", &got, .{});
            for (0..20) |pair| {
                errdefer std.debug.print("level {d}, input {d}, pair {d}\n", .{ level, i, pair });
                _ = try c.compressBlock(twice[0..noise.len], &got, .{});
                const n = try c.compressBlock(if (i == 0) noise else twice[noise.len..], &got, .{ .history = .previous });
                try testing.expectEqualSlices(u8, want[i][0..lens[i]], got[0..n]);
            }
        }
    }
}

test "a block over bytes elsewhere is the same whatever the compressor wrote before it" {
    const gpa = testing.allocator;
    const text = try gen.alloc(gpa, .runs, 71, 100_000);
    defer gpa.free(text);
    const out = try gpa.alloc(u8, lz4.blockBound(text.len));
    defer gpa.free(out);
    var prng: std.Random.DefaultPrng = .init(72);
    const random = prng.random();
    for ([_]i32{ 2, 3, 9, 10, 11, 12 }) |level| {
        var used: lz4.Compressor = try .init(gpa, .{ .level = level });
        defer used.deinit();
        _ = try used.compressBlock(text, out, .{});
        for (0..300) |i| {
            errdefer std.debug.print("level {d}, pair {d}\n", .{ level, i });
            // Few different bytes, so that matches run over the history's end
            // and have older candidates.
            var both: [600]u8 = undefined;
            const letters = random.intRangeAtMost(u8, 1, 3);
            for (&both) |*b| b.* = 'a' + random.uintAtMost(u8, letters);
            const cut = random.intRangeAtMost(usize, 4, 400);
            const again = random.uintLessThan(usize, cut);
            const n = @min(cut - again + random.intRangeAtMost(usize, 4, 60), both.len - cut - 20);
            const at = random.intRangeAtMost(usize, cut + 1, both.len - n);
            // Byte by byte: where the two overlap, the bytes written are read again.
            for (0..n) |k| both[at + k] = both[again + k];
            const past = try gpa.dupe(u8, both[0..cut]);
            defer gpa.free(past);
            const in = both[cut..];
            var fresh: lz4.Compressor = try .init(gpa, .{ .level = level });
            defer fresh.deinit();
            var want: [700]u8 = undefined;
            var got: [700]u8 = undefined;
            const w = try fresh.compressBlock(in, &want, .{ .history = .{ .bytes = past } });
            const g = try used.compressBlock(in, &got, .{ .history = .{ .bytes = past } });
            try testing.expectEqualSlices(u8, want[0..w], got[0..g]);
            var back: [600]u8 = undefined;
            const d = try lz4.decompressBlock(got[0..g], &back, .{ .history = past });
            try testing.expectEqualSlices(u8, in, back[0..d.out_len]);
        }
    }
}

test "an empty output takes nothing at any level, and the block before stays the last" {
    var out: [64]u8 = undefined;
    var back: [64]u8 = undefined;
    // No byte twice: a copy of it shrinks only by referring into the first.
    const first = "0123456789abcdefghijklmnopqrstuv";
    for ([_]i32{ -3, 1, 2, 3, 9, 10, 12 }) |level| {
        errdefer std.debug.print("level {d}\n", .{level});
        var c: lz4.Compressor = try .init(testing.allocator, .{ .level = level });
        defer c.deinit();
        _ = try c.compressBlock(first, &out, .{});
        for ([_][]const u8{ "", "abc", first }) |in| for ([_]lz4.Compressor.History{ .none, .previous }) |h| {
            const none: lz4.Compressor.Filled = .{ .in_len = 0, .out_len = 0 };
            try testing.expectEqual(none, c.compressBlockDestSize(in, &.{}, .{ .history = h }));
        };
        const n = try c.compressBlock(first, &out, .{ .history = .previous });
        try testing.expect(n < first.len);
        const d = try lz4.decompressBlock(out[0..n], &back, .{ .history = first });
        try testing.expectEqualStrings(first, back[0..d.out_len]);
    }
}

test "linked blocks across a change of level: the next refers into the last, whichever parser wrote it" {
    const gpa = testing.allocator;
    const noise = try gen.alloc(gpa, .noise, 51, 4096);
    defer gpa.free(noise);
    const zeros: [4096]u8 = @splat(0);
    // Zeros, "wx" and two zeros, and "wx" before a longer run of zeros: that
    // run is found by following the first one back into the block before.
    var tail: [80]u8 = undefined;
    @memset(&tail, 0);
    tail[10..12].* = "wx".*;
    tail[14] = 1;
    tail[15..17].* = "wx".*;
    @memset(tail[37..], 'y');
    for (tail[37..], 0..) |*b, i| b.* += @intCast(i);
    var out: [8192]u8 = undefined;
    var back: [4096]u8 = undefined;
    const levels = [_]i32{ 1, 2, 3, 9, 12 };
    for (levels) |from| for (levels) |to| {
        errdefer std.debug.print("level {d}, then {d}\n", .{ from, to });
        var c: lz4.Compressor = try .init(gpa, .{ .level = from, .max_level = 12 });
        defer c.deinit();
        for ([_][2][]const u8{ .{ &zeros, &tail }, .{ noise, noise[1000..3000] } }, 0..) |pair, i| {
            c.setLevel(from);
            _ = try c.compressBlock(pair[0], &out, .{});
            c.setLevel(to);
            const n = try c.compressBlock(pair[1], &out, .{ .history = .previous });
            // The second pair's block is a part of the one before.
            if (i == 1) try testing.expect(n < 100);
            const d = try lz4.decompressBlock(out[0..n], &back, .{ .history = pair[0] });
            try testing.expectEqualSlices(u8, pair[1], back[0..d.out_len]);
        }
    };
}

test "a dictionary serves every level a compressor changes to, as one made at that level" {
    const gpa = testing.allocator;
    const dictionary = try gen.alloc(gpa, .noise, 74, 8192);
    defer gpa.free(dictionary);
    // Out of the dictionary's middle, and a text of its own.
    const text = try gen.alloc(gpa, .text, 75, 3000);
    defer gpa.free(text);
    const in = try std.mem.concat(gpa, u8, &.{ dictionary[3000..5000], text });
    defer gpa.free(in);
    var want: [8192]u8 = undefined;
    var got: [8192]u8 = undefined;
    var back: [8192]u8 = undefined;
    const levels = [_]i32{ 1, 2, 3, 9, 12 };
    for (levels) |to| {
        var made: lz4.Compressor = try .init(gpa, .{ .level = to, .max_level = 12, .dictionary = dictionary });
        defer made.deinit();
        const w = try made.compressBlock(in, &want, .{ .history = .dictionary });
        try testing.expect(try made.compressBlock(in[0..2000], &got, .{ .history = .dictionary }) < 100);
        for (levels) |from| for (levels) |between| {
            errdefer std.debug.print("level {d}, {d}, then {d}\n", .{ from, between, to });
            var c: lz4.Compressor = try .init(gpa, .{ .level = from, .max_level = 12, .dictionary = dictionary });
            defer c.deinit();
            c.setLevel(between);
            _ = try c.compressBlock(in, &got, .{ .history = .dictionary });
            c.setLevel(to);
            const n = try c.compressBlock(in, &got, .{ .history = .dictionary });
            try testing.expectEqualSlices(u8, want[0..w], got[0..n]);
            const d = try lz4.decompressBlock(got[0..n], &back, .{ .history = dictionary });
            try testing.expectEqualSlices(u8, in, back[0..d.out_len]);
        };
    }
}

test "a block with a long literal run fits or is refused at every output length, and its frame fits its bound" {
    const gpa = testing.allocator;
    const noise = try gen.alloc(gpa, .noise, 31, 700);
    defer gpa.free(noise);
    var in: [700]u8 = undefined;
    var out: [1024]u8 = undefined;
    var back: [700]u8 = undefined;
    for ([_]i32{ 1, 2, 3, 9, 12 }) |level| {
        errdefer std.debug.print("level {d}\n", .{level});
        var c: lz4.Compressor = try .init(gpa, .{ .level = level });
        defer c.deinit();
        // `run` literals, their first 24 bytes again, and 12 literals more.
        for (15..300) |run| {
            @memcpy(in[0..run], noise[0..run]);
            for (in[run..][0..24], 0..) |*b, i| b.* = noise[i % run];
            @memcpy(in[run + 24 ..][0..12], noise[400..412]);
            const plain = in[0 .. run + 36];
            const whole = try c.compressBlock(plain, &out, .{});
            for (whole -| 24..whole + 1) |room| {
                const n = c.compressBlock(plain, out[0..room], .{}) catch |err| {
                    try testing.expectEqual(error.OutputTooSmall, err);
                    try testing.expect(room < whole);
                    continue;
                };
                const d = try lz4.decompressBlock(out[0..n], &back, .{});
                try testing.expectEqualSlices(u8, plain, back[0..d.out_len]);
            }
        }
        // A frame's block has one byte less than its input to fit in: here
        // that is all its one sequence needs.
        for (500..600) |run| {
            @memcpy(in[0..run], noise[0..run]);
            @memcpy(in[run..][0..5], noise[0..5]);
            @memcpy(in[run + 5 ..][0..7], noise[600..607]);
            const plain = in[0 .. run + 12];
            const n = try c.compress(plain, out[0..lz4.Compressor.bound(plain.len, .{})], .{});
            const r = try lz4.decompress(out[0..n], &back, .{});
            try testing.expectEqualSlices(u8, plain, back[0..r.out_len]);
        }
    }
}

test "the reader refuses a line longer than its buffer with every byte kept, and reads one the stream ends" {
    const gpa = testing.allocator;
    var c: lz4.Compressor = try .init(gpa, .{});
    defer c.deinit();
    const max: @FieldType(lz4.Options, "max_block_size") = .literal("64KiB");
    const buffer = try gpa.alloc(u8, 4096 + lz4.Decompress.memory(max));
    defer gpa.free(buffer);
    var frame: [512]u8 = undefined;
    var long: [5008]u8 = @splat('x');
    long[5000..].* = "\nsecond\n".*;
    var n = try c.compress(&long, &frame, .{ .block_size = .@"64KiB" });
    var source: std.Io.Reader = .fixed(frame[0..n]);
    var reader: lz4.Decompress.Reader = try .init(&source, buffer, .{ .max_block_size = max });
    try testing.expectError(error.StreamTooLong, reader.interface.takeDelimiter('\n'));
    try testing.expectEqual(@as(usize, 4096), reader.interface.bufferedLen());
    const back = try reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(back);
    try testing.expectEqualStrings(&long, back);
    // A buffer's worth and the end: the line, whole.
    const last = long[0..4096];
    n = try c.compress(last, &frame, .{ .block_size = .@"64KiB" });
    source = .fixed(frame[0..n]);
    reader = try .init(&source, buffer, .{ .max_block_size = max });
    try testing.expectEqualStrings(last, (try reader.interface.takeDelimiter('\n')).?);
    try testing.expect(try reader.interface.takeDelimiter('\n') == null);
}

test "the reader gives a writer each block in one write, and ends where a writer is full" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .noise, 5, 4 << 16);
    defer gpa.free(in);
    var c: lz4.Compressor = try .init(gpa, .{});
    defer c.deinit();
    const max: @FieldType(lz4.Options, "max_block_size") = .literal("64KiB");
    const buffer = try gpa.alloc(u8, 4096 + lz4.Decompress.memory(max));
    defer gpa.free(buffer);
    const got = try gpa.alloc(u8, in.len);
    defer gpa.free(got);
    for ([_]bool{ true, false }) |independent| {
        const options: lz4.Compressor.Frame = .{ .block_size = .@"64KiB", .independent = independent };
        const frame = try gpa.alloc(u8, lz4.Compressor.bound(in.len, options));
        defer gpa.free(frame);
        const n = try c.compress(in, frame, options);

        var source: std.Io.Reader = .fixed(frame[0..n]);
        var reader: lz4.Decompress.Reader = try .init(&source, buffer, .{ .max_block_size = max });
        var counting: shakedown.CountingWriter = .init(&.{}, .{ .keep = gpa });
        defer counting.deinit();
        try testing.expectEqual(in.len, try reader.interface.streamRemaining(&counting.writer));
        try testing.expectEqualSlices(u8, in, counting.written());
        try testing.expectEqual(@as(u64, 4), counting.drains);

        // Room for the output exactly: the end is the stream's, not the
        // writer's.
        source = .fixed(frame[0..n]);
        reader = try .init(&source, buffer, .{ .max_block_size = max });
        var exact: std.Io.Writer = .fixed(got);
        try testing.expectEqual(in.len, try reader.interface.streamRemaining(&exact));
        try testing.expectEqualSlices(u8, in, got);
    }
}

test "a block's bound is lz4's formula at any length, and one whose positions do not fit 32 bits is refused, unread" {
    for ([_]usize{ 0, 1, 254, 255, 65_536, 0x7E00_0000, 0x7E00_0001 }) |len| try testing.expectEqual(len + len / 255 + 16, lz4.blockBound(len));
    try testing.expectEqual(@as(usize, std.math.maxInt(usize)), lz4.blockBound(std.math.maxInt(usize)));
    // A length and no bytes behind it: the refusal reads none.
    var long: []const u8 = "x";
    long.len = std.math.maxInt(u32);
    var out: [64]u8 = undefined;
    for ([_]i32{ 1, 2, 9, 12 }) |level| {
        var c: lz4.Compressor = try .init(testing.allocator, .{ .level = level });
        defer c.deinit();
        const first = "a block, and a block after it";
        _ = try c.compressBlock(first, &out, .{});
        try testing.expectError(error.OutputTooSmall, c.compressBlock(long, &out, .{ .history = .previous }));
        // The block before it is still the last.
        const n = try c.compressBlock(first, &out, .{ .history = .previous });
        var back: [64]u8 = undefined;
        const d = try lz4.decompressBlock(out[0..n], &back, .{ .history = first });
        try testing.expectEqualStrings(first, back[0..d.out_len]);
    }
}

test "a match longer than a parser holds goes on as the next one, at every level and history" {
    const gpa = testing.allocator;
    defer sequence.testing.longest = sequence.max_length;
    const out = try gpa.alloc(u8, lz4.blockBound(30_000));
    defer gpa.free(out);
    const back = try gpa.alloc(u8, 30_000);
    defer gpa.free(back);
    for ([_]gen.Kind{ .runs, .json, .text }) |kind| {
        const in = try gen.alloc(gpa, kind, 26, 60_000);
        defer gpa.free(in);
        // A run over the end of the history, and a long repeat of it.
        @memset(in[29_000..33_000], 'r');
        @memcpy(in[40_000..45_000], in[20_000..25_000]);
        const first = in[0..30_000];
        const second = in[30_000..];
        for ([_]usize{ 20, 64, 1000 }) |longest| for ([_]i32{ 2, 3, 6, 9, 10, 11, 12 }) |level| {
            errdefer std.debug.print("{t} longest {d} level {d}\n", .{ kind, longest, level });
            sequence.testing.longest = longest;
            var c: lz4.Compressor = try .init(gpa, .{ .level = level, .dictionary = first });
            defer c.deinit();
            var n = try c.compressBlock(first, out, .{});
            var d = try lz4.decompressBlock(out[0..n], back, .{});
            try testing.expectEqualSlices(u8, first, back[0..d.out_len]);
            for ([_]lz4.Compressor.History{ .previous, .dictionary, .{ .bytes = first } }) |history| {
                n = try c.compressBlock(second, out, .{ .history = history });
                d = try lz4.decompressBlock(out[0..n], back, .{ .history = first });
                try testing.expectEqualSlices(u8, second, back[0..d.out_len]);
            }
            const f = c.compressBlockDestSize(second, out[0..777], .{ .history = .dictionary });
            try testing.expect(f.in_len > 0);
            d = try lz4.decompressBlock(out[0..f.out_len], back, .{ .history = first });
            try testing.expectEqualSlices(u8, second[0..f.in_len], back[0..d.out_len]);
        };
    }
}

test "a run past a parser's longest match is as many sequences as hold it" {
    defer sequence.testing.longest = sequence.max_length;
    sequence.testing.longest = 1000;
    const in: [30_000]u8 = @splat('r');
    var out: [1000]u8 = undefined;
    for ([_]i32{ 2, 3, 6, 9, 10, 12 }) |level| {
        errdefer std.debug.print("level {d}\n", .{level});
        var c: lz4.Compressor = try .init(testing.allocator, .{ .level = level });
        defer c.deinit();
        const n = try c.compressBlock(&in, &out, .{});
        // A sequence of 1,000 is its token, its offset and four bytes of length.
        try testing.expect(n >= 29 * 7);
        var back: [in.len]u8 = undefined;
        const d = try lz4.decompressBlock(out[0..n], &back, .{});
        try testing.expectEqualSlices(u8, &in, back[0..d.out_len]);
    }
}

test "a compressor in caller memory allocates nothing, and memory says what it needs" {
    for ([_]i32{ -5, 1, 2, 6, 12 }) |level| {
        const options: lz4.Compressor.Options = .{ .level = level, .dictionary = "a dictionary" };
        const buffer = try testing.allocator.alignedAlloc(u8, .@"64", lz4.Compressor.memory(options));
        defer testing.allocator.free(buffer);
        var c: lz4.Compressor = try .initBuffer(buffer, options);
        var out: [128]u8 = undefined;
        const n = try c.compressBlock("a dictionary, and a dictionary again", &out, .{ .history = .dictionary });
        var back: [64]u8 = undefined;
        const d = try lz4.decompressBlock(out[0..n], &back, .{ .history = "a dictionary" });
        try testing.expectEqualStrings("a dictionary, and a dictionary again", back[0..d.out_len]);
    }
}

test "a block over the dictionary of a compressor given none refers to nothing, as one over none" {
    const text = "no dictionary, and no dictionary again";
    for ([_]i32{ -5, 1, 2, 6, 12 }) |level| {
        var c: lz4.Compressor = try .init(testing.allocator, .{ .level = level });
        defer c.deinit();
        var over_none: [128]u8 = undefined;
        const n = try c.compressBlock(text, &over_none, .{});
        var over_dictionary: [128]u8 = undefined;
        const m = try c.compressBlock(text, &over_dictionary, .{ .history = .dictionary });
        try testing.expectEqualSlices(u8, over_none[0..n], over_dictionary[0..m]);
        var back: [64]u8 = undefined;
        const d = try lz4.decompressBlock(over_dictionary[0..m], &back, .{});
        try testing.expectEqualStrings(text, back[0..d.out_len]);
    }
}

// ---- Fuzzing ----

/// A plain decoder, one byte at a time: the oracle for the fast one.
fn reference(in: []const u8, out: []u8, history: []const u8) error{ Invalid, Truncated, Overflow }!usize {
    if (in.len == 0) return error.Truncated;
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        if (ip >= in.len) return error.Truncated;
        const token = in[ip];
        ip += 1;
        var lit: usize = token >> 4;
        if (lit == 15) while (true) {
            if (ip >= in.len) return error.Truncated;
            lit += in[ip];
            ip += 1;
            if (in[ip - 1] != 255) break;
        };
        if (lit > in.len - ip) return error.Truncated;
        if (lit > out.len - op) return error.Overflow;
        @memcpy(out[op..][0..lit], in[ip..][0..lit]);
        ip += lit;
        op += lit;
        if (ip == in.len) return op;
        if (in.len - ip < 2) return error.Truncated;
        const offset = std.mem.readInt(u16, in[ip..][0..2], .little);
        ip += 2;
        var len: usize = token & 15;
        if (len == 15) while (true) {
            if (ip >= in.len) return error.Truncated;
            len += in[ip];
            ip += 1;
            if (in[ip - 1] != 255) break;
        };
        len += 4;
        if (offset == 0 or offset > op + history.len) return error.Invalid;
        if (len > out.len - op) return error.Overflow;
        for (0..len) |_| {
            out[op] = if (offset > op) history[history.len - (offset - op)] else out[op - offset];
            op += 1;
        }
    }
}

/// Arbitrary bytes, and real blocks cut and mutated, into the block
/// decoder with and without history and spare output, and partial: the
/// plain decoder's answer.
fn blockAgrees(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var input: []u8 = undefined;
    if (shakedown.gen.boolean(s)) {
        input = try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 600, .average = 64 });
    } else {
        const plain = try gen.alloc(case.gpa, shakedown.gen.enumValue(s, gen.Kind), shakedown.gen.int(s, u16), shakedown.gen.intRange(s, usize, 0, 3000));
        var c: lz4.Compressor = try .init(case.gpa, .{ .level = shakedown.gen.intRange(s, i32, -3, 12) });
        const block = try case.gpa.alloc(u8, lz4.blockBound(plain.len));
        const n = try c.compressBlock(plain, block, .{});
        input = block[0..n];
        for (0..shakedown.gen.intRange(s, usize, 0, 3)) |_| {
            if (input.len == 0) break;
            input[shakedown.gen.intRange(s, usize, 0, input.len - 1)] ^= @as(u8, 1) << shakedown.gen.intRange(s, u3, 0, 7);
        }
        if (shakedown.gen.boolean(s)) input = input[0..shakedown.gen.intRange(s, usize, 0, input.len)];
    }
    const history = if (shakedown.gen.boolean(s)) try gen.alloc(case.gpa, .text, 9, shakedown.gen.intRange(s, usize, 0, 70000)) else &.{};
    const room = shakedown.gen.intRange(s, usize, 0, 8192);
    case.note("{d} bytes, {d} of history, {d} of output", .{ input.len, history.len, room });
    const want = try case.gpa.alloc(u8, room);
    const expected = reference(input, want, history[history.len -| 65535..]);
    for ([_]usize{ 0, 64 }) |spare| {
        const got = try case.gpa.alloc(u8, room + spare);
        const r = lz4.decompressBlock(input, got[0..room], .{ .history = history });
        if (expected) |n| {
            try testing.expectEqual(n, (try r).out_len);
            try testing.expectEqualSlices(u8, want[0..n], got[0..n]);
        } else |err| switch (err) {
            error.Invalid => try testing.expectError(error.InvalidStream, r),
            error.Truncated => try testing.expectError(error.Truncated, r),
            error.Overflow => try testing.expectError(error.OutputTooSmall, r),
        }
        // Spare output changes nothing.
        const wide = lz4.decompressBlock(input, got, .{ .history = history });
        if (expected) |n| try testing.expectEqual(n, (try wide).out_len) else |err| if (err != error.Overflow) try testing.expect(std.meta.isError(wide));
    }
    // Partial: a prefix of what a larger output gets.
    const p = try case.gpa.alloc(u8, room);
    if (lz4.decompressBlock(input, p, .{ .history = history, .partial = true })) |r| {
        const big = try case.gpa.alloc(u8, 1 << 20);
        if (reference(input, big, history[history.len -| 65535..])) |n| {
            try testing.expect(r.out_len <= n);
            try testing.expectEqualSlices(u8, big[0..r.out_len], p[0..r.out_len]);
            try testing.expectEqual(r.out_len == n, r.finished);
        } else |_| {}
    } else |_| {}
}

test "fuzz: any bytes into the block decoder, with any history and output, answer as the plain decoder" {
    try shakedown.check(testing.allocator, {}, blockAgrees, .{ .cases = 2000, .seed = 0x14b10c });
}

/// Arbitrary bytes, and real frames mutated: the streaming decoder at any
/// cut answers as the whole-buffer one.
fn framesAgree(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var input: []u8 = undefined;
    if (shakedown.gen.boolean(s)) {
        input = try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 600, .average = 64 });
        if (input.len >= 4 and shakedown.gen.boolean(s)) std.mem.writeInt(u32, input[0..4], 0x184D2204, .little);
    } else {
        const plain = try gen.alloc(case.gpa, shakedown.gen.enumValue(s, gen.Kind), shakedown.gen.int(s, u16), shakedown.gen.intRange(s, usize, 0, 100_000));
        var c: lz4.Compressor = try .init(case.gpa, .{ .level = shakedown.gen.intRange(s, i32, -3, 12) });
        const f: lz4.Compressor.Frame = .{
            .block_size = shakedown.gen.enumValue(s, lz4.BlockSize),
            .independent = shakedown.gen.boolean(s),
            .block_checksum = shakedown.gen.boolean(s),
            .content_checksum = shakedown.gen.boolean(s),
            .content_size = shakedown.gen.boolean(s),
        };
        const frame = try case.gpa.alloc(u8, lz4.Compressor.bound(plain.len, f));
        input = frame[0..try c.compress(plain, frame, f)];
        for (0..shakedown.gen.intRange(s, usize, 0, 3)) |_| input[shakedown.gen.intRange(s, usize, 0, input.len - 1)] ^= @as(u8, 1) << shakedown.gen.intRange(s, u3, 0, 7);
        if (shakedown.gen.boolean(s)) input = input[0..shakedown.gen.intRange(s, usize, 0, input.len)];
    }
    const in_step = shakedown.gen.intRange(s, usize, 1, 5000);
    // Past the smaller blocks' lengths too: those then skip the window.
    const out_step = if (shakedown.gen.boolean(s)) shakedown.gen.intRange(s, usize, 1, 5000) else shakedown.gen.intRange(s, usize, 60_000, 300_000);
    case.note("{d} bytes, {d} in, {d} out a step", .{ input.len, in_step, out_step });
    const out = try case.gpa.alloc(u8, 1 << 20);
    const whole = lz4.decompress(input, out, .{});
    const back = streamed(case.gpa, input, .{}, in_step, out_step);
    if (whole) |r| {
        try testing.expectEqualSlices(u8, out[0..r.out_len], try back);
        // Any less room than that is too small.
        if (r.out_len != 0) {
            const room = shakedown.gen.intRange(s, usize, 0, r.out_len - 1);
            try testing.expectError(error.OutputTooSmall, lz4.decompress(input, out[0..room], .{}));
        }
    } else |err| switch (err) {
        error.OutputTooSmall => {},
        else => try testing.expectError(err, back),
    }
}

test "fuzz: any bytes into the frame decoders, whole and streamed, get one answer" {
    try shakedown.check(testing.allocator, {}, framesAgree, .{ .cases = 500, .seed = 0x14f4a3 });
}

/// Any input at any level, history and frame comes back whole.
fn roundTrip(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const plain = if (shakedown.gen.boolean(s))
        try shakedown.gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 5000, .average = 300 })
    else
        try gen.alloc(case.gpa, shakedown.gen.enumValue(s, gen.Kind), shakedown.gen.int(s, u16), shakedown.gen.intRange(s, usize, 0, 200_000));
    const level = shakedown.gen.intRange(s, i32, -20, 13);
    const dictionary = try gen.alloc(case.gpa, .text, 5, shakedown.gen.intRange(s, usize, 0, 100_000));
    var c: lz4.Compressor = try .init(case.gpa, .{ .level = level, .max_level = 12, .dictionary = dictionary });
    case.note("{d} bytes, level {d}, {d} of dictionary", .{ plain.len, level, dictionary.len });
    // A block, with each history.
    const block = try case.gpa.alloc(u8, lz4.blockBound(plain.len));
    const back = try case.gpa.alloc(u8, plain.len);
    for ([_]lz4.Compressor.History{ .none, .dictionary, .{ .bytes = dictionary } }) |h| {
        const n = try c.compressBlock(plain, block, .{ .history = h });
        const history: []const u8 = if (h == .none) &.{} else dictionary;
        const d = try lz4.decompressBlock(block[0..n], back, .{ .history = history });
        try testing.expectEqualSlices(u8, plain, back[0..d.out_len]);
    }
    // Linked blocks in pieces, each history the last's input: some apart
    // from it in memory, some at another level, some filled to a budget,
    // some refused for want of room and written again.
    var at: usize = 0;
    var produced: std.ArrayList(u8) = .empty;
    while (at < plain.len) {
        const run = plain[at..@min(plain.len, at + shakedown.gen.intRange(s, usize, 1, 100_000))];
        const piece: []const u8 = if (shakedown.gen.boolean(s)) run else try case.gpa.dupe(u8, run);
        if (shakedown.gen.boolean(s)) c.setLevel(shakedown.gen.intRange(s, i32, -20, 13));
        const over: lz4.Compressor.BlockOptions = .{ .history = if (at == 0) .none else .previous };
        const f: lz4.Compressor.Filled = if (shakedown.gen.boolean(s))
            c.compressBlockDestSize(piece, block[0..@min(block.len, piece.len / 4 + 64)], over)
        else
            .{ .in_len = piece.len, .out_len = c.compressBlock(piece, block[0 .. piece.len / 2], over) catch try c.compressBlock(piece, block, over) };
        const out = try case.gpa.alloc(u8, f.in_len);
        const d = try lz4.decompressBlock(block[0..f.out_len], out, .{ .history = produced.items });
        try testing.expectEqualSlices(u8, piece[0..f.in_len], out[0..d.out_len]);
        try produced.appendSlice(case.gpa, piece[0..f.in_len]);
        at += f.in_len;
    }
    c.setLevel(level);
    // A frame.
    const f: lz4.Compressor.Frame = .{
        .block_size = shakedown.gen.enumValue(s, lz4.BlockSize),
        .independent = shakedown.gen.boolean(s),
        .block_checksum = shakedown.gen.boolean(s),
        .dictionary_id = if (dictionary.len > 0 and shakedown.gen.boolean(s)) 9 else null,
    };
    const frame = try case.gpa.alloc(u8, lz4.Compressor.bound(plain.len, f));
    const n = try c.compress(plain, frame, f);
    const d = try lz4.decompress(frame[0..n], back, .{ .dictionary = dictionary });
    try testing.expectEqualSlices(u8, plain, back[0..d.out_len]);
    // destSize: a prefix that decodes.
    const budget = shakedown.gen.intRange(s, usize, 0, lz4.blockBound(plain.len));
    const filled = c.compressBlockDestSize(plain, block[0..budget], .{});
    try testing.expect(filled.out_len <= budget);
    if (budget == 0) return testing.expectEqual(@as(usize, 0), filled.in_len);
    const fd = try lz4.decompressBlock(block[0..filled.out_len], back, .{});
    try testing.expectEqualSlices(u8, plain[0..filled.in_len], back[0..fd.out_len]);
}

test "fuzz: any input at any level, history, frame and budget comes back whole" {
    try shakedown.check(testing.allocator, {}, roundTrip, .{ .cases = 200, .seed = 0x140a7d });
}

test "lz4 resumable decoder: a short buffer is refused, a maximum past a legacy block sized as one" {
    const gpa = testing.allocator;
    const window = try gpa.alloc(u8, lz4.Decompress.memory(.literal("64KiB")));
    defer gpa.free(window);
    try testing.expectError(error.BufferTooSmall, lz4.Decompress.init(window[0 .. window.len - 1], .{ .max_block_size = .literal("64KiB") }));
    _ = try lz4.Decompress.init(window, .{ .max_block_size = .literal("64KiB") });
    var source: std.Io.Reader = .fixed("");
    try testing.expectError(error.BufferTooSmall, lz4.Decompress.Reader.init(&source, window[0..4095], .{}));
    // No block is longer than a legacy one: a larger maximum needs no more.
    try testing.expectEqual(lz4.Decompress.memory(.literal("8MiB")), lz4.Decompress.memory(.fromRaw(std.math.maxInt(usize))));
}

test "lz4 resumable decoder: a block no other refers to, with room for the largest, goes to the output and not to the window" {
    const gpa = testing.allocator;
    const mark = 0xa5;
    const Case = struct { kind: gen.Kind, len: usize, format: lz4.Compressor.Format, max: usize };
    // Stored blocks, compressed ones, and a legacy frame's, whose block of
    // 8 MiB is not full.
    for ([_]Case{
        .{ .kind = .noise, .len = 4 << 16, .format = .standard, .max = 1 << 16 },
        .{ .kind = .text, .len = 4 << 16, .format = .standard, .max = 1 << 16 },
        .{ .kind = .text, .len = 100_000, .format = .legacy, .max = 8 << 20 },
    }) |c| {
        const in = try gen.alloc(gpa, c.kind, 15, c.len);
        defer gpa.free(in);
        const options: lz4.Compressor.Frame = .{ .format = c.format, .block_size = .@"64KiB" };
        var compressor: lz4.Compressor = try .init(gpa, .{});
        defer compressor.deinit();
        const frame = try gpa.alloc(u8, lz4.Compressor.bound(in.len, options));
        defer gpa.free(frame);
        const n = try compressor.compress(in, frame, options);
        const window = try gpa.alloc(u8, lz4.Decompress.memory(.fromRaw(c.max)));
        defer gpa.free(window);
        const out = try gpa.alloc(u8, @max(in.len, c.max));
        defer gpa.free(out);
        var d: lz4.Decompress = try .init(window, .{ .max_block_size = .fromRaw(c.max) });
        @memset(d.window, mark);
        const step = try d.decode(frame[0..n], out);
        try testing.expectEqual(n, step.in_len);
        try testing.expectEqualSlices(u8, in, out[0..step.out_len]);
        try d.finish();
        try testing.expectEqual(@as(usize, 0), countOther(d.window, mark));
        // A byte less than the largest block's room: by the window, and the
        // same bytes.
        d.reset();
        var got: usize = 0;
        var at: usize = 0;
        while (got != in.len) {
            const part = try d.decode(frame[at..n], out[0 .. c.max - 1]);
            try testing.expectEqualSlices(u8, in[got..][0..part.out_len], out[0..part.out_len]);
            at += part.in_len;
            got += part.out_len;
        }
        try testing.expect(countOther(d.window, mark) != 0);
    }
}

/// A frame of `in`, the caller's.
fn frameOf(gpa: std.mem.Allocator, in: []const u8, level: i32, options: lz4.Compressor.Frame) ![]u8 {
    var c: lz4.Compressor = try .init(gpa, .{ .level = level });
    defer c.deinit();
    const out = try gpa.alloc(u8, lz4.Compressor.bound(in.len, options));
    defer gpa.free(out);
    return gpa.dupe(u8, out[0..try c.compress(in, out, options)]);
}

test "lz4 resumable decoder: the output past what it returns stays as it was, whatever the block's length and end" {
    const gpa = testing.allocator;
    const mark = 0xa5;
    const window = try gpa.alloc(u8, lz4.Decompress.memory(.literal("8MiB")));
    defer gpa.free(window);
    // Room for the largest block, and the last one far shorter.
    const out = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(out);
    var random: std.Random.DefaultPrng = .init(23);
    for ([_]gen.Kind{ .text, .runs, .noise, .json }) |kind| for ([_]lz4.Compressor.Frame{
        .{ .block_size = .@"64KiB" },
        .{ .block_size = .@"64KiB", .independent = false, .block_checksum = true },
        .{ .format = .legacy },
    }) |options| for ([_]i32{ 1, 12 }) |level| {
        for ([_]usize{ 1, 5, 12, 13, 17, 18, 19, 31, 32, 33, 40, 63, 64, 65, 100, 255, 300, 1000, 4097, 65_535, 65_536, 65_549, 70_000 }) |len| {
            errdefer std.debug.print("{t} {t} independent {} level {d} length {d}\n", .{ kind, options.format, options.independent, level, len });
            const in = try gen.alloc(gpa, kind, 24 + len, len);
            defer gpa.free(in);
            const frame = try frameOf(gpa, in, level, options);
            defer gpa.free(frame);
            const most: usize = if (options.format == .legacy) 8 << 20 else 1 << 16;
            for ([_]bool{ true, false }) |whole| {
                var d: lz4.Decompress = try .init(window[0..lz4.Decompress.memory(.fromRaw(most))], .{ .max_block_size = .fromRaw(most) });
                var at: usize = 0;
                var got: usize = 0;
                while (at < frame.len or got < len) {
                    const piece = if (whole) frame.len else random.random().uintAtMost(usize, 20_000);
                    // What a call can reach past its output is a few copies.
                    const room = out[0..@max(most, len)];
                    @memset(room[0..@min(room.len, len + 256)], mark);
                    const step = try d.decode(frame[at..][0..@min(piece, frame.len - at)], room);
                    try testing.expectEqualSlices(u8, in[got..][0..step.out_len], room[0..step.out_len]);
                    try testing.expectEqual(@as(usize, 0), countOther(room[step.out_len..@min(room.len, len + 256)], mark));
                    at += step.in_len;
                    got += step.out_len;
                }
                try d.finish();
            }
        }
    };
}

// A block of 14 literals, a match of 33 bytes four back and 15 last
// literals. The decoder's copies of that match reach further past it than
// the last literals do, so only a decoder that stops its long copies short
// of the block's end leaves the output after it alone.
test "lz4 resumable decoder: the output past a block stays as it was, though its last match is copied in steps" {
    const literals = "abcdefghijklmn";
    const tail = "opqrstuvwxyzABC";
    const block: [35]u8 = ("\xef" ++ literals ++ "\x04\x00\x0e\xf0\x00" ++ tail).*;
    var frame: [7 + 4 + block.len + 4]u8 = undefined;
    std.mem.writeInt(u32, frame[0..4], 0x184d2204, .little);
    frame[4] = 0x60;
    frame[5] = 0x40;
    frame[6] = @truncate(XxHash32.hash(0, frame[4..6]) >> 8);
    std.mem.writeInt(u32, frame[7..11], block.len, .little);
    frame[11..][0..block.len].* = block;
    frame[11 + block.len ..][0..4].* = @splat(0);
    const gpa = testing.allocator;
    const window = try gpa.alloc(u8, lz4.Decompress.memory(.fromRaw(1 << 16)));
    defer gpa.free(window);
    const out = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(out);
    @memset(out, 0xa5);
    var d: lz4.Decompress = try .init(window, .{ .max_block_size = .fromRaw(1 << 16) });
    const step = try d.decode(&frame, out);
    try testing.expectEqualStrings(literals ++ "klmnklmnklmnklmnklmnklmnklmnklmnk" ++ tail, out[0..step.out_len]);
    try testing.expectEqual(@as(usize, 0), countOther(out[step.out_len..], 0xa5));
}

test "lz4 resumable decoder: a frame decodes over itself, from the end of the output" {
    const gpa = testing.allocator;
    const window = try gpa.alloc(u8, lz4.Decompress.memory(.literal("64KiB")));
    defer gpa.free(window);
    for ([_]gen.Kind{ .text, .runs, .noise }) |kind| {
        const in = try gen.alloc(gpa, kind, 25, 200_000);
        defer gpa.free(in);
        const frame = try frameOf(gpa, in, 1, .{ .block_size = .@"64KiB" });
        defer gpa.free(frame);
        const both = try gpa.alloc(u8, in.len + 64);
        defer gpa.free(both);
        const stream = both[both.len - frame.len ..];
        @memcpy(stream, frame);
        var d: lz4.Decompress = try .init(window, .{ .max_block_size = .literal("64KiB") });
        const step = try d.decode(stream, both);
        try testing.expectEqual(in.len, step.out_len);
        try testing.expectEqualSlices(u8, in, both[0..in.len]);
        try d.finish();
    }
}

test "lz4 resumable decoder: reset starts a new frame in the same buffer, after one cut short or one refused" {
    const gpa = testing.allocator;
    const in = try gen.alloc(gpa, .text, 7, 200_000);
    defer gpa.free(in);
    const frame: lz4.Compressor.Frame = .{ .block_size = .@"64KiB" };
    var c: lz4.Compressor = try .init(gpa, .{});
    defer c.deinit();
    const whole = try gpa.alloc(u8, lz4.Compressor.bound(in.len, frame));
    defer gpa.free(whole);
    const n = try c.compress(in, whole, frame);
    const window = try gpa.alloc(u8, lz4.Decompress.memory(.literal("64KiB")));
    defer gpa.free(window);
    var d: lz4.Decompress = try .init(window, .{ .max_block_size = .literal("64KiB") });
    const out = try gpa.alloc(u8, in.len);
    defer gpa.free(out);
    // Cut short: half the frame, then reset.
    _ = try d.decode(whole[0 .. n / 2], out);
    d.reset();
    var r = try d.decode(whole[0..n], out);
    try testing.expectEqual(n, r.in_len);
    try testing.expectEqualSlices(u8, in, out[0..r.out_len]);
    try d.finish();
    // Refused: a frame that is not one, then reset.
    try testing.expectError(error.InvalidStream, d.decode("not a frame", out));
    d.reset();
    r = try d.decode(whole[0..n], out);
    try testing.expectEqualSlices(u8, in, out[0..r.out_len]);
    try d.finish();
}

test "lz4 resumable decoder: a maximum block shorter than any frame's refuses each at its header, within its buffer" {
    const gpa = testing.allocator;
    // The longest header: a content size and a dictionary ID.
    var stream: [64]u8 = undefined;
    var c: lz4.Compressor = try .init(gpa, .{});
    defer c.deinit();
    const n = try c.compress("a frame", &stream, .{ .block_size = .@"64KiB", .dictionary_id = 7 });
    for (0..21) |max| for ([_]usize{ 1, 5, n }) |cut| {
        errdefer std.debug.print("a maximum of {d}, {d} at a time\n", .{ max, cut });
        const buffer = try gpa.alloc(u8, lz4.Decompress.memory(.fromRaw(max)));
        defer gpa.free(buffer);
        var diagnostic: lz4.Diagnostic = .{};
        var d: lz4.Decompress = try .init(buffer, .{ .max_block_size = .fromRaw(max), .dictionary = "a dictionary", .diagnostic = &diagnostic });
        var out: [16]u8 = undefined;
        var at: usize = 0;
        const refusal = while (at < n) {
            const step = d.decode(stream[at..@min(n, at + cut)], &out) catch |err| break err;
            at += step.in_len;
        } else return error.FrameAccepted;
        try testing.expectEqual(error.InvalidStream, refusal);
        try testing.expectEqual(.block_too_large, diagnostic.reason);
    };
}
