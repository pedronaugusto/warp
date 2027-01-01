//! The LZ4 block format decoded: sequences of literals and a match, into
//! the caller's output, which is its own history, after an optional
//! history slice (a dictionary, or the blocks before this one).
//!
//! The fast loop decodes whole sequences while each one's literals and
//! match, copied in 16- and 32-byte stores, stay inside both buffers; any
//! sequence it cannot take so is decoded by the careful loop, one at a
//! time with every bound checked, after which the fast loop goes on. So an
//! output of exactly the decoded size works, and `margin` more bytes only
//! let the fast loop run to the end. What a block decodes to, and whether
//! it is refused, never depends on the spare output.

const std = @import("std");
const aegis = @import("aegis");
const Diagnostic = @import("Diagnostic.zig");
const copy = @import("../match/copy.zig");
const chainless = copy.chainless;
const copyMatch = copy.copyMatch;

/// The shortest match.
pub const min_match = 4;
/// Spare output past a block's decoded size that lets the fast loop run to
/// its last sequence: the farthest a literal's 32-byte stores reach.
pub const margin = 32;
/// The farthest a match reaches back.
pub const max_offset = 65535;

pub const Error = error{
    /// A sequence the format does not define, or a match before the history.
    InvalidStream,
    /// The input ends inside a sequence, or before the last one.
    Truncated,
    /// The block decodes to more than the output holds.
    OutputTooSmall,
};

pub const Result = struct {
    /// What this call wrote: `out` from `start` to where the output ends.
    written: []u8,
    /// The whole block was decoded (always, unless `partial` stopped it at a
    /// full output).
    finished: bool,
};

pub const Options = struct {
    /// Bytes before `out[0]` that matches may reach into.
    history: []const u8 = &.{},
    /// Stop without error when the output is full.
    partial: bool = false,
    /// Write nothing past what the block decodes to; a block refused may
    /// have written anywhere in `out` even so.
    exact: bool = false,
    diagnostic: ?*Diagnostic = null,
    /// Where `in` starts in the caller's input, for the diagnostic.
    in_base: u64 = 0,
};

/// Decode the block `in` into `out[start..]`; matches reach back through
/// `out[0..start]` and then into `options.history`. Bytes of `out` past
/// `Result.written` may have been written, but with `options.exact`.
pub noinline fn decode(in: []const u8, out: []u8, start: usize, options: Options) Error!Result {
    var d: Decoder = .{ .in = in, .out = out, .op = start, .history = options.history, .options = options };
    while (true) {
        d.fast();
        const next = try d.careful();
        if (next == .more) continue;
        // The output cursor only moves forward, inside `out`.
        aegis.assert.invariant(start <= d.op, "start <= d.op");
        aegis.assert.invariant(d.op <= d.out.len, "d.op <= d.out.len");
        return .{ .written = d.out[start..d.op], .finished = next == .done };
    }
}

/// How much more input the fast loop leaves to the careful one where nothing
/// may be written past the block. Its stores reach at most 31 bytes past a
/// sequence, and it leaves at least 15 bytes and these unread: 33. Sequences
/// that take 33 bytes write 31 or more, so all it wrote too far is written
/// again. For one gives at least as many bytes as it takes (four or more for
/// its offset and token, 15 or more for a length's first byte, 255 for each
/// after it), but the last, which has no match, two fewer; and a literal
/// length of two bytes or more is 270 literals.
const exact_margin = 18;

/// From how many literals on `@memcpy` copies them: a call, which a shorter
/// run would not repay.
const long_literals = 256;

const Decoder = struct {
    in: []const u8,
    out: []u8,
    ip: usize = 0,
    op: usize,
    history: []const u8,
    options: Options,

    const Next = enum { more, done, full };

    /// Decode whole sequences while each fits with the fast loop's stores
    /// inside both buffers; return at the first that does not, before it.
    inline fn fast(d: *Decoder) void {
        const in = d.in[0..d.in.len -| @as(usize, if (d.options.exact) exact_margin else 0)];
        const out = d.out;
        if (in.len < 32 or out.len < 64) return;
        // A sequence starts with `ip <= in_end` and `op <= out_end`, so its
        // token, up to 14 literals in one 16-byte store and its offset are
        // inside `in`, and the literals and a short match's 18 bytes inside
        // `out`; each match keeps `op <= out_end` for the next.
        const in_end = in.len - 32;
        const out_end = out.len - 64;
        var ip = d.ip;
        var op = d.op;
        defer {
            d.ip = ip;
            d.op = op;
        }
        if (op > out_end) return;
        while (ip <= in_end) {
            const seq_ip = ip;
            const token = in[ip];
            if (token < 0xf0) {
                // The common sequence, whole: up to 14 literals, then up to
                // 18 bytes from 8 or more back. The next token is `ip + 3`
                // plus the literals, the `+ 3` added off the token-to-token
                // chain, which then holds a load, a shift and one add; the
                // literals and offset are found from that sum too, so that no
                // address shared with the token's load lengthens it.
                const past_offset = chainless(ip + 3);
                const lit: usize = token >> 4;
                out[op..][0..16].* = in[past_offset - 2 ..][0..16].*;
                const offset: usize = read16(in, past_offset - 2 + lit);
                const at = op + lit;
                const len = (token & 15) + min_match;
                // `at` may be past `out_end` by the literals: compared as a
                // sum. An offset from 1 to `at`, as one wrapping comparison.
                if (token & 15 != 15 and offset -% 1 < at and at + len <= out_end) {
                    if (offset >= 8) {
                        // Three stores, each from bytes already written.
                        const from = at - offset;
                        // Behind `at`, which the guard keeps 64 short of the end.
                        aegis.assert.invariant(from + 18 <= out.len, "from + 18 <= out.len");
                        out[at..][0..8].* = out[from..][0..8].*;
                        out[at + 8 ..][0..8].* = out[from + 8 ..][0..8].*;
                        out[at + 16 ..][0..2].* = out[from + 16 ..][0..2].*;
                    } else copyMatch(out, at, offset, len);
                    op = at + len;
                    ip = past_offset + lit;
                    continue;
                }
            }
            // Any other sequence: long literals or match, a short period,
            // the fast region's end or the history. Every sequence before
            // it ended inside the fast region.
            aegis.assert.invariant(op <= out_end, "op <= out_end");
            ip += 1;
            var lit: usize = token >> 4;
            if (lit != 15) {
                // One past a token at or before `in_end`.
                aegis.assert.invariant(ip + 16 <= in.len, "ip + 16 <= in.len");
                out[op..][0..16].* = in[ip..][0..16].*;
            } else {
                lit = extra(in[0..in_end], &ip, lit) orelse {
                    ip = seq_ip;
                    return;
                };
                // `extra` reads no further than the input it is given.
                aegis.assert.invariant(ip <= in_end, "ip <= in_end");
                if (lit > in_end - ip or lit > out_end - op) {
                    ip = seq_ip;
                    return;
                }
                // A C library's copy has the stores of the processor it runs
                // on, this loop those of the one it was built for.
                if (lit >= long_literals) @memcpy(out[op..][0..lit], in[ip..][0..lit]) else {
                    var i: usize = 0;
                    while (i < lit) : (i += 32) {
                        // Inside the literals, which the guard keeps in the fast region.
                        aegis.assert.invariant(ip + i <= in_end, "ip + i <= in_end");
                        aegis.assert.invariant(op + i <= out_end, "op + i <= out_end");
                        out[op + i ..][0..32].* = in[ip + i ..][0..32].*;
                    }
                }
            }
            ip += lit;
            const at = op + lit;
            const offset: usize = read16(in, ip);
            ip += 2;
            const code: usize = token & 15;
            if (!d.longMatch(&ip, &op, at, seq_ip, offset, code)) return;
        }
    }

    /// The fast loop's other matches: long, short-period, near the end of
    /// the fast region or into the history. False, with `ip` back at the
    /// sequence's start, where the careful loop is to take it; true, with
    /// `op` past the match, where it is taken.
    inline fn longMatch(d: *Decoder, ip: *usize, op: *usize, at: usize, seq_ip: usize, offset: usize, code: usize) bool {
        const in = d.in[0..d.in.len -| @as(usize, if (d.options.exact) exact_margin else 0)];
        const out = d.out;
        var len = code + min_match;
        if (code == 15) {
            len = extra(in[0 .. in.len - 16], ip, len) orelse {
                ip.* = seq_ip;
                return false;
            };
        }
        // `at` may be past the fast region's end by the literals, and `len`
        // be any `usize`: each compared with what is left, never added.
        const out_end = out.len - 64;
        if (offset == 0 or offset > at or at > out_end or len > out_end - at) {
            ip.* = seq_ip;
            return false;
        }
        copyMatch(out, at, offset, len);
        op.* = at + len;
        return true;
    }

    /// Decode one sequence with every bound checked.
    fn careful(d: *Decoder) Error!Next {
        const in = d.in;
        const out = d.out;
        // The loops leave both cursors inside their buffers.
        aegis.assert.invariant(d.ip <= in.len, "d.ip <= in.len");
        aegis.assert.invariant(d.op <= out.len, "d.op <= out.len");
        const seq_ip = d.ip;
        // What is left of the input, cut as the sequence is read.
        var rest = in[seq_ip..];
        if (rest.len == 0) return d.fail(seq_ip, .truncated, error.Truncated);
        const token = rest[0];
        rest = rest[1..];
        var lit: usize = token >> 4;
        if (lit == 15) lit = try d.long(seq_ip, &rest, lit);
        if (lit > rest.len) return d.fail(seq_ip, .truncated, error.Truncated);
        // What is left of the output, cut as it is written.
        var room = out[d.op..];
        if (lit > room.len) {
            if (!d.options.partial) return error.OutputTooSmall;
            @memcpy(room, rest[0..room.len]);
            d.op = out.len;
            return .full;
        }
        @memcpy(room[0..lit], rest[0..lit]);
        room = room[lit..];
        d.op = out.len - room.len;
        rest = rest[lit..];
        d.ip = in.len - rest.len;
        // The last sequence ends the block after its literals.
        if (rest.len == 0) return .done;
        if (rest.len < 2) return d.fail(seq_ip, .truncated, error.Truncated);
        const offset: usize = std.mem.readInt(u16, rest[0..2], .little);
        rest = rest[2..];
        var len: usize = token & 15;
        if (len == 15) len = try d.long(seq_ip, &rest, len);
        len = std.math.add(usize, len, min_match) catch return d.fail(seq_ip, .length_overflow, error.InvalidStream);
        if (offset == 0) return d.fail(seq_ip, .zero_offset, error.InvalidStream);
        // How far before the output the match starts: 0 where it starts in it.
        const back = if (offset > d.op) offset - d.op else 0;
        if (back > d.history.len) return d.fail(seq_ip, .offset_too_far, error.InvalidStream);
        if (len > room.len and !d.options.partial) return error.OutputTooSmall;
        const target = room[0..@min(len, room.len)];
        const n = target.len;
        if (offset > d.op) {
            // The match starts in the history and may run on into the output.
            const history = d.history[d.history.len - back ..];
            const from_history = @min(target.len, history.len);
            @memcpy(target[0..from_history], history[0..from_history]);
            if (from_history < n) copy.copyExact(out, d.op + from_history, offset, n - from_history);
        } else copy.copyExact(out, d.op, offset, n);
        d.op += n;
        d.ip = in.len - rest.len;
        return if (n < len) .full else .more;
    }

    /// A length's bytes after its token field's 15, added to `base`, cut
    /// from `rest`.
    fn long(d: *Decoder, seq_ip: usize, rest: *[]const u8, base: usize) Error!usize {
        var total = base;
        while (true) {
            if (rest.len == 0) return d.fail(seq_ip, .truncated, error.Truncated);
            const byte = rest.*[0];
            rest.* = rest.*[1..];
            total = std.math.add(usize, total, byte) catch return d.fail(seq_ip, .length_overflow, error.InvalidStream);
            if (byte != 255) return total;
        }
    }

    fn fail(d: *Decoder, at: usize, reason: Diagnostic.Reason, err: Error) Error {
        if (d.options.diagnostic) |diag| diag.* = .{ .offset = .fromRaw(d.options.in_base +| at), .reason = reason };
        return err;
    }
};

/// The little-endian offset at `in[at..]`, in one unaligned load.
inline fn read16(in: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, in[at..][0..2], .little);
}

/// A length's bytes after its token field's 15, added to `base`, read
/// while `ip` stays inside `in` (the input cut where the fast loop stops);
/// null where it would not, or where the whole length would not fit a
/// `usize` (the careful loop then refuses it).
inline fn extra(in: []const u8, ip: *usize, base: usize) ?usize {
    var total = base;
    while (true) {
        if (ip.* >= in.len) return null;
        const byte = in[ip.*];
        ip.* += 1;
        total = std.math.add(usize, total, byte) catch return null;
        if (byte != 255) return total;
    }
}

test "a block's literals, an overlapping match and its last literals" {
    // "abcabcabcabc" + "xyzzy": three literals, a match of 9 at offset 3,
    // then five literals.
    const block = [_]u8{ 0x35, 'a', 'b', 'c', 3, 0, 0x50, 'x', 'y', 'z', 'z', 'y' };
    var out: [64]u8 = undefined;
    const r = try decode(&block, &out, 0, .{});
    try std.testing.expect(r.finished);
    try std.testing.expectEqualStrings("abcabcabcabcxyzzy", r.written);
    var exact: [17]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 17), (try decode(&block, &exact, 0, .{})).written.len);
    var short: [16]u8 = undefined;
    try std.testing.expectError(error.OutputTooSmall, decode(&block, &short, 0, .{}));
    const partial = try decode(&block, &short, 0, .{ .partial = true });
    try std.testing.expect(!partial.finished);
    try std.testing.expectEqualStrings("abcabcabcabcxyzz", partial.written);
    // Every prefix is cut inside a sequence, but the one that ends after
    // the first literals: a block whose last sequence is "abc".
    for (0..block.len) |n| {
        if (n == 4) {
            try std.testing.expectEqualStrings("abc", (try decode(block[0..n], &out, 0, .{})).written);
        } else try std.testing.expectError(error.Truncated, decode(block[0..n], &out, 0, .{}));
    }
}

test "an offset of zero and one before the history are refused, one into the history decoded" {
    var out: [32]u8 = undefined;
    var diagnostic: Diagnostic = .{};
    const zero = [_]u8{ 0x10, 'a', 0, 0, 0x00 };
    try std.testing.expectError(error.InvalidStream, decode(&zero, &out, 0, .{ .diagnostic = &diagnostic }));
    try std.testing.expectEqual(Diagnostic.Reason.zero_offset, diagnostic.reason);
    const far = [_]u8{ 0x10, 'a', 2, 0, 0x00 };
    try std.testing.expectError(error.InvalidStream, decode(&far, &out, 0, .{ .diagnostic = &diagnostic }));
    try std.testing.expectEqual(Diagnostic.Reason.offset_too_far, diagnostic.reason);
    const r = try decode(&far, &out, 0, .{ .history = "xy" });
    try std.testing.expectEqualStrings("ayaya", r.written);
}

test "a length is its base and its bytes, or none where the sum is past a usize" {
    const bytes = [_]u8{ 255, 255, 3, 0 };
    var ip: usize = 0;
    try std.testing.expectEqual(@as(?usize, 15 + 513), extra(&bytes, &ip, 15));
    try std.testing.expectEqual(@as(usize, 3), ip);
    ip = 0;
    try std.testing.expectEqual(@as(?usize, std.math.maxInt(usize)), extra(&bytes, &ip, std.math.maxInt(usize) - 513));
    ip = 0;
    try std.testing.expectEqual(@as(?usize, null), extra(&bytes, &ip, std.math.maxInt(usize) - 512));
    ip = 0;
    try std.testing.expectEqual(@as(?usize, null), extra(bytes[0..2], &ip, 15));
}

test "a match length at the end of 32 bits is refused as any longer than the output" {
    // One literal, then a match at offset 1 whose length bytes end at
    // 2^32 - 1, the last a 32-bit `usize` holds, or 18 past it.
    const gpa = std.testing.allocator;
    const run = 16_843_008;
    const block = try gpa.alloc(u8, 4 + run + 1 + 32);
    defer gpa.free(block);
    @memset(block, 255);
    block[0..4].* = .{ 0x1f, 'a', 1, 0 };
    @memset(block[4 + run + 1 ..], 0);
    for ([_]u8{ 236, 254 }) |closing| {
        block[4 + run] = closing;
        var out: [128]u8 = undefined;
        const past = @as(u64, run) * 255 + closing + 19 > std.math.maxInt(usize);
        try std.testing.expectError(if (past) error.InvalidStream else error.OutputTooSmall, decode(block, &out, 0, .{}));
    }
}

test "every period from one to fifteen repeats as a byte loop would" {
    var out: [512]u8 = undefined;
    var expect: [512]u8 = undefined;
    for (1..16) |period| for ([_]usize{ 4, 17, 64, 200 }) |len| {
        for (out[0..period], 0..) |*b, i| b.* = @intCast('a' + i);
        @memcpy(expect[0..period], out[0..period]);
        for (period..period + len) |i| expect[i] = expect[i - period];
        copyMatch(&out, period, period, len);
        try std.testing.expectEqualSlices(u8, expect[0 .. period + len], out[0 .. period + len]);
    };
}
