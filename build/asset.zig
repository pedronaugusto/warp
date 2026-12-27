//! The host tool behind addCompressedAsset.
const std = @import("std");
const aegis = @import("aegis");
const warp = @import("warp");

/// The most a source may hold: an asset is embedded in a program.
const max_source: aegis.units.Bytes(u64) = .literal("1GiB");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return error.InvalidArguments;
    const kind = std.meta.stringToEnum(warp.Container, args[3]) orelse return error.InvalidArguments;
    const level = try std.fmt.parseInt(u4, args[4], 10);
    const in = try aegis.own.readFile(init.io, std.Io.Dir.cwd(), args[1], init.gpa, max_source);
    defer init.gpa.free(in);
    var c = try warp.Compressor.init(init.gpa, .{ .level = level, .max_input = .fromRaw(in.len) });
    defer c.deinit();
    const out = try init.gpa.alloc(u8, warp.Compressor.bound(in.len, .{ .container = kind }));
    defer init.gpa.free(out);
    const n = try c.compress(in, out, .{ .container = kind });
    try replaceFile(init.io, std.Io.Dir.cwd(), args[2], out[0..n]);
}

/// Puts a file in place whole. A build under `--fuzz` makes one asset several times at once where a package that has it
/// is a dependency more than once, and a compile may be reading the file while another is written. Nothing is synced: a
/// file a crash takes from the build's cache is made again.
fn replaceFile(io: std.Io, dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    var random: [8]u8 = undefined;
    io.random(&random);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const aside = std.mem.print(&buffer, "{s}.{s}", .{ path, &std.fmt.bytesToHex(random, .lower) }) catch return error.NameTooLong;
    errdefer dir.deleteFile(io, aside) catch |err| switch (err) {
        error.FileNotFound => {}, // it was never made
        else => std.log.warn("{s} is left behind, where nothing reads it: {t}", .{ aside, err }),
    };
    try dir.writeFile(io, .{ .sub_path = aside, .data = bytes });
    try dir.rename(aside, dir, path, io);
}
