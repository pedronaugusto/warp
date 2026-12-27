const std = @import("std");

test "fuzz" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            _ = smith.value(u8);
        }
    }.one, .{});
}
