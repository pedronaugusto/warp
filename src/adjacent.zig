//! Two slices that lie end to end in one buffer, joined into one: an lz4 stream's previous
//! block and the input that follows it, and a decoder's window and stage. No checked slice
//! spans both, so the join is made here from their pointers, and only once `b` is known to
//! start where `a` ends. Beside it, whether two of a caller's slices share a byte.

const std = @import("std");

/// `a` and `b` as one slice when `b` starts where `a` ends in memory, else null.
pub fn joined(a: anytype, b: @TypeOf(a)) ?@TypeOf(a) {
    if (a.ptr + a.len != b.ptr) return null;
    return a.ptr[0 .. a.len + b.len];
}

/// Whether `a` and `b` share no byte.
pub fn apart(a: []const u8, b: []const u8) bool {
    const from = @intFromPtr(a.ptr);
    const other = @intFromPtr(b.ptr);
    return from + a.len <= other or other + b.len <= from;
}

test "slices end to end are apart, and two that share a byte are not" {
    var buffer: [8]u8 = undefined;
    const middle = buffer[3..5];
    try std.testing.expect(apart(buffer[0..3], middle) and apart(middle, buffer[0..3]));
    try std.testing.expect(apart(middle, buffer[5..]));
    try std.testing.expect(!apart(buffer[0..4], middle) and !apart(middle, buffer[0..4]));
    try std.testing.expect(!apart(middle, &buffer) and !apart(&buffer, middle));
}

test "two halves of one buffer join, and slices apart do not" {
    var buffer: [8]u8 = "abcdefgh".*;
    const whole: []u8 = &buffer;
    const front: []u8 = whole[0..3];
    const back: []u8 = whole[3..];
    const empty: []u8 = whole[3..3];
    const later: []u8 = whole[4..];
    try std.testing.expectEqualStrings("abcdefgh", joined(front, back).?);
    try std.testing.expectEqualStrings("abc", joined(front, empty).?);
    try std.testing.expect(joined(front, later) == null);
    try std.testing.expect(joined(back, front) == null);
}
