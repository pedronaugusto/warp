const std = @import("std");
const warp = @import("warp");

/// Two assets of one name, each from a file of one name, installed as compressed. `--fuzz` needs a fuzz test to run.
pub fn build(b: *std.Build) void {
    const dependency = b.dependency("warp", .{});
    for ([_][]const u8{ "here", "there" }) |of| {
        const asset = warp.addCompressedAsset(b, dependency, .{ .source = b.path(b.fmt("{s}/words.txt", .{of})), .name = "words.gz" });
        b.getInstallStep().dependOn(&b.addInstallFile(asset, b.fmt("{s}.gz", .{of})).step);
    }
    // Zig's own backend, which builds a Debug program for x86_64 Linux, records no coverage, and `--fuzz` fails on that.
    const fuzz = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("fuzz.zig"), .target = b.graph.host }),
        .use_llvm = true,
    });
    b.getInstallStep().dependOn(&b.addRunArtifact(fuzz).step);
}
