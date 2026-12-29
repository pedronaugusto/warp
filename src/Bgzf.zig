//! BGZF gzip members: at most 64 KiB on disk and decoded, with the BC
//! extra field and the canonical empty EOF member. A full one decodes to
//! 65,280 bytes, as bgzip's do. No allocation per block.
//!
//! A call whose output fails does not say how much of its input it took or
//! how much of a member is out, so it ends the stream: every later call is
//! `error.WriteFailed`.
const Bgzf = @This();
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const Io = std.Io;
const Compressor = @import("Compressor.zig");

/// A full member's input: with its frame it fits 64 KiB even in stored blocks.
const member_len = 65280;

/// Test builds only: what members have cost on this thread.
const testing = if (builtin.is_test) struct {
    /// The compressor's runs.
    threadlocal var runs: usize = 0;
} else struct {};

compressor: Compressor,
input: []u8,
output: []u8,
filled: usize = 0,
owned: []align(64) u8,
gpa: std.mem.Allocator,
finished: bool = false,
/// Private: the output failed.
failed: bool = false,
compressed_offset: u64 = 0,

pub const Options = struct { level: u4 = 6, passes: ?u32 = null };
pub const eof = [_]u8{ 31, 139, 8, 4, 0, 0, 0, 0, 0, 255, 6, 0, 66, 67, 2, 0, 27, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0 };

/// The compressor's tables, a member's input and its output, one block.
const Parts = struct { compressor: Compressor.Parts, input: []u8, output: []u8 };
const Block = aegis.parts.Block(Parts);

fn compressorOptions(options: Options) Compressor.Options {
    return .{ .level = options.level, .max_input = .fromRaw(member_len), .passes = options.passes };
}

fn plan(options: Options) Block.Plan {
    return Block.plan(.{
        .compressor = Compressor.counts(compressorOptions(options)),
        .input = member_len,
        .output = Compressor.bound(member_len, .{ .container = .gzip, .gzip = .{ .extra = "BC\x02\x00\x00\x00" } }),
    });
}

pub fn memory(options: Options) usize {
    return (plan(options).size() catch return std.math.maxInt(usize)).raw();
}

pub fn init(gpa: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Bgzf {
    const block = try plan(options).alloc(gpa);
    var b = assemble(block, options);
    b.owned = block.bytes();
    b.gpa = gpa;
    return b;
}

/// Caller memory, aligned to 64 bytes, refused when shorter than
/// `memory(options)`; deinit frees nothing.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{BufferTooSmall}!Bgzf {
    return assemble(try plan(options).fit(buffer), options);
}

/// The one core of `init` and `initBuffer`: a block holds its parts.
fn assemble(block: Block, options: Options) Bgzf {
    const p = block.parts();
    return .{ .compressor = .fromParts(p.compressor, compressorOptions(options)), .input = p.input, .output = p.output, .owned = &.{}, .gpa = undefined };
}

pub fn deinit(b: *Bgzf) void {
    b.compressor.deinit();
    if (b.owned.len != 0) b.gpa.free(b.owned);
    b.* = undefined;
}

pub const WriteError = Io.Writer.Error;

pub fn write(b: *Bgzf, in: []const u8, out: *Io.Writer) WriteError!void {
    aegis.assert.invariant(!b.finished, "!b.finished");
    if (b.failed) return error.WriteFailed;
    var at: usize = 0;
    while (at < in.len) {
        const n = @min(in.len - at, b.input.len - b.filled);
        @memcpy(b.input[b.filled..][0..n], in[at..][0..n]);
        at += n;
        b.filled += n;
        if (b.filled == b.input.len) try b.emit(out);
    }
}

/// Flush a restart point. Writing can continue afterwards.
pub fn flush(b: *Bgzf, out: *Io.Writer) WriteError!void {
    if (b.failed) return error.WriteFailed;
    if (b.filled != 0) try b.emit(out);
}

pub fn finish(b: *Bgzf, out: *Io.Writer) WriteError!void {
    if (b.finished) return;
    try b.flush(out);
    errdefer b.failed = true;
    try out.writeAll(&eof);
    b.compressed_offset += eof.len;
    b.finished = true;
}

/// BGZF's virtual position: member byte offset above its 16-bit decoded
/// offset. Flush before recording a position that must be on disk.
pub fn virtualOffset(b: *const Bgzf) u64 {
    aegis.assert.invariant(b.compressed_offset < 1 << 48, "b.compressed_offset < 1 << 48");
    aegis.assert.invariant(b.filled < 65536, "b.filled < 65536");
    return (b.compressed_offset << 16) | @as(u64, @intCast(b.filled));
}

fn emit(b: *Bgzf, out: *Io.Writer) WriteError!void {
    var extra = [_]u8{ 'B', 'C', 2, 0, 0, 0 };
    const frame: Compressor.Frame = .{ .container = .gzip, .gzip = .{ .extra = &extra } };
    if (builtin.is_test) testing.runs += 1;
    const n = b.compressor.compress(b.input[0..b.filled], b.output, frame) catch aegis.assert.never("output is Compressor.bound(member_len, this frame) bytes (memory), and filled is at most member_len");
    aegis.assert.invariant(n <= 65536, "n <= 65536");
    std.mem.writeInt(u16, b.output[16..18], @intCast(n - 1), .little);
    errdefer b.failed = true;
    try out.writeAll(b.output[0..n]);
    b.compressed_offset += n;
    b.filled = 0;
}

test "a member is compressed once, whether its bytes shrink or not" {
    const gpa = std.testing.allocator;
    const in = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(in);
    var random: std.Random.DefaultPrng = .init(33);
    random.random().bytes(in);
    for ([_]u4{ 0, 1, 6 }) |level| {
        var b = try Bgzf.init(gpa, .{ .level = level });
        defer b.deinit();
        var sink: Io.Writer.Discarding = .init(&.{});
        testing.runs = 0;
        try b.write(in, &sink.writer);
        try b.finish(&sink.writer);
        // 16 full members and what is left.
        try std.testing.expectEqual(@as(usize, 17), testing.runs);
    }
}
