//! BCJ2: 7-Zip's x86 branch converter of four streams, decoded as a
//! `std.Io.Reader` over them. The main stream holds the code with every
//! call (E8), jump (E9) and conditional jump (0F 8x) opcode in place; a
//! range-coded bit after each says whether its target was moved out, and a
//! moved target comes back from the call or the jump stream, big-endian
//! and absolute, made relative to the byte after it again. Read as 7-Zip
//! 9.20's `Bcj2_Decode` and libarchive's reader read it: one bit model per
//! byte before an E8, one for E9 and one for the conditional jumps.
//!
//! A read whose input failed may be made again, and goes on where that
//! input does: what is decoded is given before a stream is waited for, and
//! a value is taken from one only as it changes the state.

const Bcj2 = @This();

const std = @import("std");
const Io = std.Io;

pub const Error = error{
    /// The call, jump or range-coded stream ended before a value the main
    /// stream asks of it, or the main stream before the length given.
    Truncated,
};

/// The four streams in 7z's order (the coder's in-streams 0 to 3).
pub const Streams = struct {
    main: *Io.Reader,
    call: *Io.Reader,
    jump: *Io.Reader,
    range: *Io.Reader,
};

const top: u32 = 1 << 24;
const model_bits = 11;
const model_total: u16 = 1 << model_bits;
const move_bits = 5;

interface: Io.Reader,
streams: Streams,
/// The decoded length when the folder declares it: the output stops
/// there, as 7-Zip's does, before a bit the last opcode would ask for.
left: ?u64,
/// Bit models: one per byte before an E8, then E9's, then the
/// conditional jumps'.
models: [256 + 2]u16 = @splat(model_total >> 1),
range: u32 = 0xffff_ffff,
code: u32 = 0,
/// Private: what comes before the next byte of the main stream.
due: Due = .start,
/// Private: the bytes of what is due that are taken, or, of a target moved
/// back, given.
at: u8 = 0,
/// Private: the bit model of the last opcode met.
model: u16 = 0,
/// Private: the target after that opcode: big-endian and absolute as it is
/// taken, then little-endian and relative as it is given.
target: [4]u8 = undefined,
/// The byte before the next one in the output, which with it makes an
/// opcode.
prev: u8 = 0,
/// Bytes given so far, the position a moved target is relative to; it
/// wraps as 7-Zip's 32-bit position does.
pos: u32 = 0,
/// Private: output decoded for a writer that has not taken it yet, where
/// the reader has no buffer.
waiting: [256]u8 = undefined,
waiting_from: usize = 0,
waiting_to: usize = 0,
failure: ?Error = null,

/// What `due` says: the range coder's first five bytes, nothing, the bit of
/// an opcode given, its target's bytes from the call or the jump stream, or
/// that target, moved back, to be given.
pub const Due = enum { start, nothing, bit, target, moved };

/// Decode `streams`; `buffer` is the reader's own buffering, and `size`
/// the decoded length where it is known.
pub fn init(streams: Streams, buffer: []u8, size: ?u64) Bcj2 {
    return .{
        .interface = .{ .vtable = &.{ .stream = stream, .readVec = readVec }, .buffer = buffer, .seek = 0, .end = 0 },
        .streams = streams,
        .left = size,
    };
}

/// The error behind an `error.ReadFailed`, when it was the streams' own.
pub fn err(r: *const Bcj2) ?Error {
    return r.failure;
}

fn fail(r: *Bcj2, e: Error) error{ReadFailed} {
    r.failure = e;
    return error.ReadFailed;
}

/// The next byte of `from`, waited for and not taken; the end of it is
/// `Truncated`.
fn peek(r: *Bcj2, from: *Io.Reader) error{ReadFailed}!u8 {
    return from.peekByte() catch |e| switch (e) {
        error.EndOfStream => r.fail(error.Truncated),
        error.ReadFailed => error.ReadFailed,
    };
}

/// The range coder's first five bytes.
fn start(r: *Bcj2) error{ReadFailed}!void {
    while (r.at < 5) : (r.at += 1) {
        r.code = (r.code << 8) | try r.peek(r.streams.range);
        r.streams.range.toss(1);
    }
    r.due = .nothing;
}

/// The bit of the opcode given last: whether it is known. It is not where
/// the range stream has no byte at hand and `wait` is false; the coder is
/// then as it was, as it is after a failure.
fn bit(r: *Bcj2, wait: bool) error{ReadFailed}!bool {
    const model = &r.models[r.model];
    const bound = (r.range >> model_bits) * model.*;
    const one = r.code >= bound;
    var range = if (one) r.range - bound else bound;
    var code = if (one) r.code - bound else r.code;
    if (range < top) {
        const from = r.streams.range;
        if (!wait and from.bufferedLen() == 0) return false;
        const low = try r.peek(from);
        from.toss(1);
        range <<= 8;
        code = (code << 8) | low;
    }
    r.range = range;
    r.code = code;
    if (one) model.* -= model.* >> move_bits else model.* += (model_total - model.*) >> move_bits;
    r.due = if (one) .target else .nothing;
    r.at = 0;
    return true;
}

/// The target of the opcode given last, moved back: whether it is whole. It
/// is not where its stream has no byte at hand and `wait` is false.
fn take(r: *Bcj2, wait: bool) error{ReadFailed}!bool {
    const from = if (r.model < 256) r.streams.call else r.streams.jump;
    while (r.at < 4) : (r.at += 1) {
        if (!wait and from.bufferedLen() == 0) return false;
        r.target[r.at] = try r.peek(from);
        from.toss(1);
    }
    const dest = std.mem.readInt(u32, &r.target, .big) -% (r.pos +% 4);
    std.mem.writeInt(u32, &r.target, dest, .little);
    r.prev = @truncate(dest >> 24);
    r.due = .moved;
    r.at = 0;
    return true;
}

fn isJump(prev: u8, b: u8) bool {
    return b & 0xfe == 0xe8 or (prev == 0x0f and b & 0xf0 == 0x80);
}

fn readInto(r: *Bcj2, out: []u8) Io.Reader.Error!usize {
    const left = r.waiting[r.waiting_from..r.waiting_to];
    if (left.len == 0) return r.decodeInto(out);
    const n = @min(left.len, out.len);
    @memcpy(out[0..n], left[0..n]);
    r.waiting_from += n;
    return n;
}

/// Decode into `out` until it is full or a stream has no byte at hand. One
/// is waited for only while `out` holds none, so a failure loses none.
fn decodeInto(r: *Bcj2, out: []u8) Io.Reader.Error!usize {
    if (r.failure != null) return error.ReadFailed;
    if (out.len == 0) return 0;
    if (r.due == .start) try r.start();
    const main = r.streams.main;
    const room = if (r.left) |left| @min(out.len, left) else out.len;
    var n: usize = 0;
    while (n < room) {
        if (r.due != .nothing) {
            if (r.due == .bit and !try r.bit(n == 0)) break;
            if (r.due == .target and !try r.take(n == 0)) break;
            if (r.due != .moved) continue;
            out[n] = r.target[r.at];
            r.at += 1;
            if (r.at == 4) r.due = .nothing;
            n += 1;
            r.pos +%= 1;
            continue;
        }
        if (main.seek == main.end) {
            if (n != 0) break;
            _ = main.peekByte() catch |e| return switch (e) {
                error.EndOfStream => r.ended(),
                error.ReadFailed => error.ReadFailed,
            };
        }
        const b = main.buffer[main.seek];
        main.seek += 1;
        out[n] = b;
        n += 1;
        r.pos +%= 1;
        if (isJump(r.prev, b)) {
            // Its bit is read once a byte after it is asked for: 7-Zip reads
            // none for an opcode the output ends at.
            r.model = if (b == 0xe8) r.prev else if (b == 0xe9) 256 else 257;
            r.due = .bit;
        }
        r.prev = b;
    }
    if (r.left) |*left| left.* -= n;
    if (n == 0) return r.ended();
    return n;
}

/// The main stream has no more: the end, or `Truncated` where the length
/// given is not reached.
fn ended(r: *Bcj2) error{ EndOfStream, ReadFailed } {
    if (r.left) |left| if (left != 0) return r.fail(error.Truncated);
    return error.EndOfStream;
}

fn stream(interface: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
    const r: *Bcj2 = @alignCast(@fieldParentPtr("interface", interface));
    if (limit == .nothing) return 0;
    if (interface.seek == interface.end) {
        interface.seek = 0;
        interface.end = 0;
    }
    // After what is still unread, while there is room.
    if (interface.end < interface.buffer.len) {
        const n = try r.readInto(limit.slice(interface.buffer[interface.end..]));
        interface.end += n;
        return 0;
    }
    if (interface.buffer.len == 0) {
        if (r.waiting_from == r.waiting_to) {
            r.waiting_to = try r.decodeInto(limit.slice(&r.waiting));
            r.waiting_from = 0;
        }
        const n = try writer.write(limit.sliceConst(r.waiting[r.waiting_from..r.waiting_to]));
        r.waiting_from += n;
        return n;
    }
    // The buffer is full: only the writer can make room, unless nothing
    // more comes.
    try r.expectMore();
    const n = try writer.write(limit.slice(interface.buffered()));
    interface.seek += n;
    return n;
}

/// `EndOfStream` when every byte has been given.
fn expectMore(r: *Bcj2) Io.Reader.Error!void {
    if (r.left) |left| if (left == 0) return error.EndOfStream;
    if (r.due == .bit) _ = try r.bit(true);
    if (r.due == .nothing) _ = r.streams.main.peekByte() catch |e| return switch (e) {
        error.EndOfStream => r.ended(),
        error.ReadFailed => error.ReadFailed,
    };
}

fn readVec(interface: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
    const r: *Bcj2 = @alignCast(@fieldParentPtr("interface", interface));
    if (data[0].len != 0) return r.readInto(data[0]);
    const n = try r.readInto(interface.buffer[interface.end..]);
    interface.end += n;
    return 0;
}

const testing = std.testing;

test "code with no jumps is the main stream as it is" {
    var main: Io.Reader = .fixed("plain bytes, no opcode");
    var none: Io.Reader = .fixed("");
    var range: Io.Reader = .fixed("\x00\x00\x00\x00\x00");
    var buffer: [16]u8 = undefined;
    var r: Bcj2 = .init(.{ .main = &main, .call = &none, .jump = &none, .range = &range }, &buffer, null);
    var out: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    _ = try r.interface.streamRemaining(&w);
    try testing.expectEqualStrings("plain bytes, no opcode", w.buffered());
}

test "a line longer than the buffer is refused unread, and one that fills it is given" {
    const code = "a hundred bytes with no line's end among them, none an opcode either, more than the buffer has room for";
    var buffer: [16]u8 = undefined;
    for ([_]usize{ code.len, buffer.len }) |len| for ([_]?u64{ null, len }) |size| {
        var main: Io.Reader = .fixed(code[0..len]);
        var none: Io.Reader = .fixed("");
        var range: Io.Reader = .fixed("\x00\x00\x00\x00\x00");
        var r: Bcj2 = .init(.{ .main = &main, .call = &none, .jump = &none, .range = &range }, &buffer, size);
        if (len > buffer.len) try testing.expectError(error.StreamTooLong, r.interface.takeDelimiter('\n')) else {
            try testing.expectEqualStrings(code[0..len], (try r.interface.takeDelimiter('\n')).?);
            continue;
        }
        var out: [128]u8 = undefined;
        const n = try r.interface.readSliceShort(&out);
        try testing.expectEqualStrings(code, out[0..n]);
    };
}

test "a reader without a buffer streams to a writer" {
    var main: Io.Reader = .fixed("plain bytes, no opcode");
    var none: Io.Reader = .fixed("");
    var range: Io.Reader = .fixed("\x00\x00\x00\x00\x00");
    var r: Bcj2 = .init(.{ .main = &main, .call = &none, .jump = &none, .range = &range }, &.{}, null);
    var out: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    _ = try r.interface.streamRemaining(&w);
    try testing.expectEqualStrings("plain bytes, no opcode", w.buffered());
}

test "a range coder shorter than its first five bytes is truncated" {
    var main: Io.Reader = .fixed("x");
    var none: Io.Reader = .fixed("");
    var range: Io.Reader = .fixed("\x00\x00");
    var buffer: [16]u8 = undefined;
    var r: Bcj2 = .init(.{ .main = &main, .call = &none, .jump = &none, .range = &range }, &buffer, null);
    var out: [4]u8 = undefined;
    try testing.expectError(error.ReadFailed, r.interface.readSliceShort(&out));
    try testing.expectEqual(@as(?Error, error.Truncated), r.err());
}

test "a main stream shorter than the length given is truncated, once its bytes are given" {
    const code = "plain bytes, no opcode";
    var buffer: [16]u8 = undefined;
    for ([_]usize{ 0, 5, buffer.len }) |len| {
        var main: Io.Reader = .fixed(code);
        var none: Io.Reader = .fixed("");
        var range: Io.Reader = .fixed("\x00\x00\x00\x00\x00");
        var r: Bcj2 = .init(.{ .main = &main, .call = &none, .jump = &none, .range = &range }, buffer[0..len], code.len + 1);
        var out: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&out);
        try testing.expectError(error.ReadFailed, r.interface.streamRemaining(&w));
        try testing.expectEqualStrings(code, w.buffered());
        try testing.expectEqual(@as(?Error, error.Truncated), r.err());
    }
}
