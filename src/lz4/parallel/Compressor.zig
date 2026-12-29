//! Parallel frame encoding: the input cut into the frame's blocks, each
//! encoded by a worker into its own buffer, the blocks written out in
//! order. The content's checksum is taken on the caller's thread while the
//! workers run. The frame is the bytes the whole-buffer encoder writes with
//! the same options, whatever the concurrency.

const Compressor = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Serial = @import("../Compressor.zig");
const frame = @import("../frame.zig");
const XxHash32 = @import("../../checksum/xxhash.zig").XxHash32;

pub const Options = struct {
    /// Workers, each encoding one block at a time.
    concurrency: u16 = 4,
    compressor: Serial.Options = .{},
    /// Independent blocks: a linked one refers into the block before it,
    /// so no two of them are encoded at once.
    frame: Serial.Frame = .{},
};

pub const InitError = Allocator.Error || error{
    /// No workers, or linked blocks.
    InvalidOptions,
};
pub const Error = Serial.Error || Io.Cancelable;

/// A worker's compressor and output, made and run only by the parallel compressor: its fields are internal.
pub const Worker = struct {
    group: Io.Group = .init,
    compressor: Serial,
    /// The block made, with its header and checksum, and its length.
    out: []u8,
    len: usize = 0,
    failure: ?Serial.Error = null,

    fn run(w: *Worker, in: []const u8, f: Serial.Frame) void {
        const made = switch (f.format) {
            .standard => w.compressor.frameBlock(in, w.out, f, false),
            .legacy => w.compressor.legacyBlock(in, w.out),
        };
        w.len = made catch |err| {
            w.failure = err;
            return;
        };
    }
};

options: Options,
workers: []Worker,
gpa: Allocator,

pub fn init(gpa: Allocator, options: Options) InitError!Compressor {
    if (options.concurrency == 0 or options.frame.linked()) return error.InvalidOptions;
    const workers = try gpa.alloc(Worker, options.concurrency);
    var made: usize = 0;
    errdefer {
        for (workers[0..made]) |*w| {
            w.compressor.deinit();
            gpa.free(w.out);
        }
        gpa.free(workers);
    }
    for (workers) |*w| {
        var c: Serial = try .init(gpa, options.compressor);
        errdefer c.deinit();
        w.* = .{ .compressor = c, .out = try gpa.alloc(u8, Serial.bound(options.frame.blockLen(), options.frame)) };
        made += 1;
    }
    return .{ .options = options, .workers = workers, .gpa = gpa };
}

pub fn deinit(c: *Compressor) void {
    for (c.workers) |*w| {
        w.compressor.deinit();
        c.gpa.free(w.out);
    }
    c.gpa.free(c.workers);
    c.* = undefined;
}

/// The longest frame of `len` bytes; maxInt(usize) where that is past the
/// address space.
pub fn bound(options: Options, len: usize) usize {
    return Serial.bound(len, options.frame);
}

/// One frame of `in` into `out`; its length.
pub fn compress(c: *Compressor, io: Io, in: []const u8, out: []u8) Error!usize {
    const f = c.options.frame;
    defer for (c.workers) |*w| w.group.cancel(io);
    var pos = try Serial.writeStart(f, in.len, out);
    const hashed = f.format == .standard and f.content_checksum;
    var content: XxHash32 = .init(0);
    const block = f.blockLen();
    var at: usize = 0;
    var next: usize = 0;
    var busy: usize = 0;
    while (at < in.len) {
        // The oldest block out first, when its worker is wanted again.
        const w = &c.workers[next];
        if (busy == c.workers.len) {
            try w.group.await(io);
            pos = try place(w, out, pos);
            busy -= 1;
        }
        const src = in[at..][0..@min(block, in.len - at)];
        w.failure = null;
        w.group.async(io, Worker.run, .{ w, src, f });
        busy += 1;
        at += src.len;
        next = (next + 1) % c.workers.len;
        if (hashed) content.update(src);
    }
    // The rest, oldest first.
    var i = (next + c.workers.len - busy) % c.workers.len;
    while (busy != 0) : (busy -= 1) {
        const w = &c.workers[i];
        try w.group.await(io);
        pos = try place(w, out, pos);
        i = (i + 1) % c.workers.len;
    }
    if (f.format == .legacy) return pos;
    return pos + try frame.writeEnd(out[pos..], if (hashed) content.final() else null);
}

/// A worker's block after the ones before it.
fn place(w: *Worker, out: []u8, pos: usize) Serial.Error!usize {
    if (w.failure) |err| return err;
    if (out.len - pos < w.len) return error.OutputTooSmall;
    @memcpy(out[pos..][0..w.len], w.out[0..w.len]);
    return pos + w.len;
}
