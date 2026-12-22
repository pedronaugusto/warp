//! Copying an LZ77 match into the output it reads from: 16- and 32-byte
//! stores for distances of 8 and more, and a period shorter than 8 spread
//! across a vector and stored a whole number of periods at a time. The
//! stores may reach past the match's end (see `copyMatch`), so a decoder
//! uses this where it has kept that much spare output. LZ4's and Snappy's
//! decoders share it. Where a match may end where the output does,
//! `copyExact` writes the match and nothing past it, for every decoder.

const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const instructions = @import("kernels_instructions");

/// `x`, as a value the optimizer cannot rewrite through: a sum built from
/// it stays the sum written, so `chainless(ip + 3) + lit` keeps the `+ 3`
/// off the path from `lit`, where reassociation would put it back.
pub inline fn chainless(x: usize) usize {
    return instructions.barrier(x);
}

/// Copy a match of `len` bytes to `out[at..]` from `offset` back, with
/// stores that may reach 31 bytes past its end.
pub inline fn copyMatch(out: []u8, at: usize, offset: usize, len: usize) void {
    // The caller keeps the match and the stores' reach inside `out`.
    aegis.assert.invariant(at <= out.len, "at <= out.len");
    aegis.assert.invariant(len <= out.len - at, "len <= out.len - at");
    aegis.assert.invariant(out.len - at - len >= 32, "out.len - at - len >= 32");
    // The decoders refuse a match with no distance, or one reaching before the output.
    aegis.assert.invariant(offset != 0 and offset <= at, "0 < offset <= at");
    const from = at - offset;
    if (offset >= 16) {
        // Each 16-byte store reads bytes already written.
        var i: usize = 0;
        while (i < len) : (i += 32) {
            out[at + i ..][0..16].* = out[from + i ..][0..16].*;
            out[at + i + 16 ..][0..16].* = out[from + i + 16 ..][0..16].*;
        }
        return;
    }
    if (offset >= 8) {
        var i: usize = 0;
        while (i < len) : (i += 16) {
            out[at + i ..][0..8].* = out[from + i ..][0..8].*;
            out[at + i + 8 ..][0..8].* = out[from + i + 8 ..][0..8].*;
        }
        return;
    }
    // A period shorter than 8: the period's bytes repeated across 16,
    // stored twice a step, each store a whole number of periods on.
    const v: @Vector(16, u8) = out[from..][0..16].*;
    switch (offset) {
        inline 1...7 => |period| {
            const pattern: @Vector(16, u8) = @shuffle(u8, v, undefined, periodMask(period));
            // A step the optimizer cannot see, or the period of one becomes
            // a call to `memset`, slower for a match's few stores.
            const step = chainless(16 - 16 % period);
            var i: usize = 0;
            while (i < len) : (i += 2 * step) {
                out[at + i ..][0..16].* = pattern;
                out[at + i + step ..][0..16].* = pattern;
            }
        },
        else => unreachable, // offsets of 8 and more returned above, and 0 is refused at the top
    }
}

/// Test builds only: what `copyExact` has cost on this thread.
pub const testing = if (builtin.is_test) struct {
    /// The copies made, a byte alone counted as one.
    pub threadlocal var steps: usize = 0;
} else struct {};

/// Copy a match of `len` bytes to `out[at..]` from `offset` back, and write
/// nothing past its end. A match longer than its offset repeats what it
/// writes: each copy takes all that is written of the repetition, which so
/// at least doubles.
pub fn copyExact(out: []u8, at: usize, offset: usize, len: usize) void {
    // The caller keeps the match inside `out`.
    aegis.assert.invariant(at <= out.len, "at <= out.len");
    aegis.assert.invariant(len <= out.len - at, "len <= out.len - at");
    // The decoders refuse a match with no distance, or one reaching before the output.
    aegis.assert.invariant(offset != 0 and offset <= at, "0 < offset <= at");
    const from = at - offset;
    if (len < 16) {
        if (builtin.is_test) testing.steps += len;
        for (out[at..][0..len], from..) |*byte, i| byte.* = out[i];
        return;
    }
    var done: usize = 0;
    while (done < len) {
        // Whole periods but for the last copy, so the source stays in step;
        // it ends where the copy starts, or before.
        const n = @min(len - done, offset + done);
        @memcpy(out[at + done ..][0..n], out[from..][0..n]);
        done += n;
        if (builtin.is_test) testing.steps += 1;
    }
}

fn periodMask(comptime period: usize) @Vector(16, i32) {
    var mask: [16]i32 = undefined;
    for (&mask, 0..) |*m, i| m.* = @intCast(i % period);
    return mask;
}

test "an exact copy writes a match as a byte loop would, nothing past it, in a few steps" {
    var got: [600]u8 = undefined;
    var want: [600]u8 = undefined;
    for ([_]usize{ 1, 2, 3, 5, 7, 8, 13, 16, 31, 100, 200 }) |offset| for ([_]usize{ 0, 1, 4, 15, 16, 17, 64, 255, 400 }) |len| {
        for (&got, 0..) |*b, i| b.* = @truncate(i *% 37 +% (i >> 3));
        want = got;
        const at = 200;
        for (at..at + len) |i| want[i] = want[i - offset];
        testing.steps = 0;
        // The output ends where the match does.
        copyExact(got[0 .. at + len], at, offset, len);
        try std.testing.expectEqualSlices(u8, &want, &got);
        // A match under 16 bytes goes a byte at a time.
        try std.testing.expect(testing.steps <= 15);
    };
}
