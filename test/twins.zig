//! `twins <zig> <project> <out>`: the project, which compresses two assets of one name, built under `--fuzz` twice over
//! one cache. Zig then compresses each again in each build, asking no cache. Each must have an output of its own, and a
//! file a reader still has open from the first build must not be written to by the second.

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    try Io.Dir.cwd().deleteTree(io, args[3]);
    var out = try Io.Dir.cwd().createDirPathOpen(io, args[3], .{});
    defer out.close(io);
    const cache = try Io.Dir.path.join(arena, &.{ args[3], "cache" });
    const prefix = try Io.Dir.path.join(arena, &.{ args[3], "prefix" });
    const argv = [_][]const u8{ args[1], "build", "--fuzz=100", "--cache-dir", cache, "--prefix", prefix };
    try build(io, arena, &argv, args[2]);

    const files = try assets(io, arena, out);
    defer for (files) |file| file.handle.close(io);
    if (files.len != 2) {
        for (files) |file| std.debug.print("{s}\n", .{file.path});
        return error.AssetsShareAnOutput;
    }
    var project = try Io.Dir.cwd().openDir(io, args[2], .{});
    defer project.close(io);
    for ([_][]const u8{ "here", "there" }) |of| {
        const source = try project.readFileAlloc(io, try arena.print("{s}/words.txt", .{of}), arena, .limited(1 << 20));
        const asset = try out.readFileAlloc(io, try arena.print("prefix/{s}.gz", .{of}), arena, .limited(1 << 20));
        // A gzip member ends with its content's CRC-32 and its length.
        var end: [8]u8 = undefined;
        std.mem.writeInt(u32, end[0..4], std.hash.Crc32.hash(source), .little);
        std.mem.writeInt(u32, end[4..8], @intCast(source.len), .little);
        if (std.mem.endsWith(u8, asset, &end)) continue;
        std.debug.print("{s}.gz is not of {s}/words.txt\n", .{ of, of });
        return error.AnotherAsset;
    }

    try build(io, arena, &argv, args[2]);
    for (files) |file| {
        const now = try file.handle.stat(io);
        if (now.mtime.nanoseconds == file.stat.mtime.nanoseconds and now.size == file.stat.size) continue;
        std.debug.print("{s} was written to while it was open\n", .{file.path});
        return error.WrittenInPlace;
    }
}

fn build(io: Io, arena: std.mem.Allocator, argv: []const []const u8, project: []const u8) !void {
    const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .path = project } });
    if (result.term.success()) return;
    std.debug.print("the build failed:\n{s}\n", .{result.stderr});
    return error.BuildFailed;
}

const Asset = struct { path: []const u8, handle: Io.File, stat: Io.File.Stat };

/// Every asset in the cache's outputs, open.
fn assets(io: Io, arena: std.mem.Allocator, out: Io.Dir) ![]const Asset {
    var files: std.ArrayList(Asset) = .empty;
    var dir = try out.openDir(io, "cache/o", .{ .iterate = true });
    defer dir.close(io);
    var outputs = dir.iterate();
    while (try outputs.next(io)) |output| {
        if (output.kind != .directory) continue;
        const path = try Io.Dir.path.join(arena, &.{ output.name, "words.gz" });
        const handle = dir.openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        try files.append(arena, .{ .path = path, .handle = handle, .stat = try handle.stat(io) });
    }
    return files.items;
}
