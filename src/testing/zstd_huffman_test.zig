//! zstd's Huffman streams decoded on their own: `decode1` and `decode4` on
//! tables read back from the encoder's own descriptions, both kinds of
//! table, and `Symbols`, the partial decoder, read in pieces. The encoder's
//! streams round-trip; cut, extended and flipped ones, and sections with one
//! byte changed, are refused by every path or decode to the same bytes by
//! every path. What a table accepts is a stream that ends with the last
//! symbol's last bit, whichever kind of table it is.

const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const huffman = @import("../zstd/huffman.zig");

/// Bytes over a skewed alphabet of two or more symbols.
fn literals(case: *shakedown.Case, min_len: usize) ![]u8 {
    const s = case.source;
    var alphabet: [256]u8 = undefined;
    const size = shakedown.gen.intRange(s, usize, 2, 256);
    for (alphabet[0..size]) |*a| a.* = shakedown.gen.int(s, u8);
    const out = try case.gpa.alloc(u8, shakedown.gen.intRange(s, usize, min_len, 3000));
    for (out) |*b| {
        // The smallest of a few draws: early symbols are common.
        var k = shakedown.gen.intRange(s, usize, 0, size - 1);
        for (0..shakedown.gen.intRange(s, usize, 0, 3)) |_| k = @min(k, shakedown.gen.intRange(s, usize, 0, size - 1));
        b.* = alphabet[k];
    }
    // Two symbols at least, as a Huffman literals block has.
    out[0] = alphabet[0];
    out[out.len - 1] = alphabet[1] +% @intFromBool(alphabet[1] == alphabet[0]);
    return out;
}

const Tables = struct { single: huffman.Table, double: huffman.Table };

/// The decoder's tables for `data`, from the encoder's description; null
/// when the encoder writes none.
fn tablesFor(case: *shakedown.Case, data: []const u8, code: *huffman.EncodeTable) !?*Tables {
    var counts: [huffman.max_symbols]u32 = undefined;
    const h = huffman.histogram(data, &counts);
    code.build(counts[0 .. @as(usize, h.max_symbol) + 1], huffman.optimalLog(huffman.encode_log, data.len, h.max_symbol));
    var description: [256]u8 = undefined;
    const n = code.writeDescription(&description) orelse return null;
    const weights = try huffman.readWeights({}, description[0..n]);
    const t = try case.gpa.create(Tables);
    t.single.buildSingle(&weights);
    t.double.buildDouble(&weights);
    return t;
}

/// `stream` cut, extended or with bits flipped.
fn damaged(case: *shakedown.Case, stream: []const u8) ![]u8 {
    const s = case.source;
    var out = try case.gpa.alloc(u8, stream.len + 4);
    @memcpy(out[0..stream.len], stream);
    for (out[stream.len..]) |*b| b.* = shakedown.gen.int(s, u8);
    var len = stream.len;
    switch (shakedown.gen.intRange(s, u8, 0, 2)) {
        0 => len = shakedown.gen.intRange(s, usize, 0, stream.len),
        1 => len = stream.len + shakedown.gen.intRange(s, usize, 1, 4),
        else => {},
    }
    for (0..shakedown.gen.intRange(s, usize, 0, 3)) |_| {
        if (len > 0) out[shakedown.gen.intRange(s, usize, 0, len - 1)] ^= @as(u8, 1) << shakedown.gen.intRange(s, u3, 0, 7);
    }
    return out[0..len];
}

/// What one path made of a stream: refused, or these bytes.
fn decoded(gpa: std.mem.Allocator, t: *const huffman.Table, four: bool, stream: []const u8, len: usize) !?[]u8 {
    const out = try gpa.alloc(u8, len);
    const result = if (four) huffman.decode4(t, stream, out) else huffman.decode1(t, stream, out);
    result catch return null;
    return out;
}

/// `Symbols` read in pieces whose sizes the case draws.
fn inPieces(case: *shakedown.Case, t: *const huffman.Table, four: bool, stream: []const u8, len: usize) !?[]u8 {
    const out = try case.gpa.alloc(u8, len);
    var symbols = huffman.Symbols.init(t, stream, len, !four) catch return null;
    var at: usize = 0;
    while (at < len) {
        const n = shakedown.gen.intRange(case.source, usize, 1, len - at);
        symbols.read(out[at..][0..n]) catch return null;
        at += n;
    }
    return out;
}

fn expectSame(a: ?[]const u8, b: ?[]const u8) !void {
    try testing.expectEqual(a == null, b == null);
    if (a) |x| try testing.expectEqualSlices(u8, x, b.?);
}

fn decodesAlike(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const four = shakedown.gen.boolean(s);
    const data = try literals(case, if (four) 12 else 2);
    const code = try case.gpa.create(huffman.EncodeTable);
    const tables = try tablesFor(case, data, code) orelse return;
    const room = try case.gpa.alloc(u8, data.len * 2 + 64);
    const n = if (four) huffman.compress4(code, data, room) else huffman.compress1(code, data, room);
    if (n == 0) return;
    const stream = room[0..n];
    case.note("{d} symbols, {s}, stream of {d}", .{ data.len, if (four) "four streams" else "one stream", n });

    // The encoder's stream, back by every path.
    for ([_]*const huffman.Table{ &tables.single, &tables.double }) |t| {
        try expectSame(data, try decoded(case.gpa, t, four, stream, data.len));
        try expectSame(data, try inPieces(case, t, four, stream, data.len));
    }

    // Damaged, and asked for a length near the real one: both tables and
    // their partial decoders refuse it, or all give the same bytes.
    const bad = try damaged(case, stream);
    const min_len: usize = if (four) 6 else 1;
    const len = @max(min_len, data.len -| 2 + shakedown.gen.intRange(s, usize, 0, 4));
    try expectAlike(case, tables, four, bad, len);
}

/// One answer for `stream` by both kinds of table, whole and in pieces.
fn expectAlike(case: *shakedown.Case, tables: *const Tables, four: bool, stream: []const u8, len: usize) !void {
    const answer = try decoded(case.gpa, &tables.single, four, stream, len);
    try expectSame(answer, try decoded(case.gpa, &tables.double, four, stream, len));
    try expectSame(answer, try inPieces(case, &tables.single, four, stream, len));
    try expectSame(answer, try inPieces(case, &tables.double, four, stream, len));
}

/// A literals section as a frame has it, the code's description and then the
/// streams, with each byte in turn changed to another value.
fn oneByteChanged(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const four = shakedown.gen.boolean(s);
    const all = try literals(case, if (four) 12 else 2);
    const data = all[0..@min(all.len, 400)];
    const code = try case.gpa.create(huffman.EncodeTable);
    var counts: [huffman.max_symbols]u32 = undefined;
    const h = huffman.histogram(data, &counts);
    if (h.largest == data.len) return;
    code.build(counts[0 .. @as(usize, h.max_symbol) + 1], huffman.optimalLog(huffman.encode_log, data.len, h.max_symbol));
    const room = try case.gpa.alloc(u8, 256 + data.len * 2 + 64);
    const described = code.writeDescription(room[0..256]) orelse return;
    const n = if (four) huffman.compress4(code, data, room[described..]) else huffman.compress1(code, data, room[described..]);
    if (n == 0) return;
    const section = room[0 .. described + n];
    case.note("{d} symbols, {s}, description of {d}, streams of {d}", .{ data.len, if (four) "four streams" else "one stream", described, n });
    const tables = try case.gpa.create(Tables);
    for (section, 0..) |*byte, at| {
        const was = byte.*;
        defer byte.* = was;
        byte.* = was ^ shakedown.gen.intRange(s, u8, 1, 255);
        // A description that says no code is refused before any table is.
        const weights = huffman.readWeights({}, section) catch continue;
        tables.single.buildSingle(&weights);
        tables.double.buildDouble(&weights);
        errdefer std.debug.print("byte {d} of {d}, {x:0>2} to {x:0>2}\n", .{ at, section.len, was, byte.* });
        try expectAlike(case, tables, four, section[weights.len..], data.len);
    }
}

test "fuzz: a literals section with one byte changed is refused by both kinds of table, or decodes to the same bytes by both" {
    try shakedown.check(testing.allocator, {}, oneByteChanged, .{ .cases = 60, .seed = 0x93 });
}

test "fuzz: Huffman streams round-trip through decode1/decode4, and damaged ones decode alike by every path or are refused" {
    try shakedown.check(testing.allocator, {}, decodesAlike, .{ .cases = 3000, .seed = 0x4f7 });
}

/// A code of 13 symbols, one of each length from 1 to 11 and two of 12: the longest the
/// format's reference decoder takes, which the encoder never writes.
const deep: huffman.Weights = blk: {
    var w: huffman.Weights = .{ .weights = @splat(0), .count = 13, .log = 12, .rank = @splat(0), .len = 0 };
    for (0..13) |s| {
        const weight = if (s < 12) 12 - s else 1;
        w.weights[s] = weight;
        w.rank[weight] += 1;
    }
    break :blk w;
};

/// `data` in the code of `deep`, as one stream: a closing bit, then the last symbol's code
/// first. Symbol s is the value 1 in s + 1 bits; of the two of 12 bits, the first is 0.
fn deepStream(data: []const u8, out: []u8) []const u8 {
    @memset(out, 0);
    var at: usize = 0;
    var i = data.len;
    while (i > 0) {
        i -= 1;
        const s = data[i];
        const len: usize = if (s < 12) s + 1 else 12;
        if (s != 11) out[at / 8] |= @as(u8, 1) << @intCast(at % 8);
        at += len;
    }
    out[at / 8] |= @as(u8, 1) << @intCast(at % 8);
    return out[0 .. at / 8 + 1];
}

test "codes of 12 bits decode up to a stream's last symbol, whatever it is and whatever came before" {
    // Two lookups of 12 bits for one symbol each, or one for a pair; and symbols of 12 bits.
    const groups = [_][]const u8{ &.{ 0, 10, 0, 10, 0, 10, 11 }, &.{ 11, 12, 12, 11 }, &.{ 10, 1, 10, 1 }, &.{ 12, 0, 0, 0, 5 }, &.{0} };
    var single: huffman.Table = undefined;
    var double: huffman.Table = undefined;
    single.buildSingle(&deep);
    double.buildDouble(&deep);
    var data: [40]u8 = undefined;
    var room: [64]u8 = undefined;
    var out: [40]u8 = undefined;
    for (groups) |group| for (1..data.len + 1) |len| for (0..13) |last| {
        for (data[0..len], 0..) |*d, i| d.* = group[i % group.len];
        data[len - 1] = @intCast(last);
        const stream = deepStream(data[0..len], &room);
        for ([_]*const huffman.Table{ &single, &double }) |t| {
            errdefer std.debug.print("{t}, {any}\n", .{ t.kind, data[0..len] });
            try huffman.decode1(t, stream, out[0..len]);
            try testing.expectEqualSlices(u8, data[0..len], out[0..len]);
        }
    };
}
