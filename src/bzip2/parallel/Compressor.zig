//! Parallel stream encoding: the caller's thread takes the input through
//! the run-length stage into a worker's block, the worker sorts and codes
//! it where it lies, and the caller's thread joins the blocks' bits in
//! order. A block's end is known only once the run-length stage reaches it,
//! so that stage, a small part of the work, is not shared out. The stream
//! is the bytes the whole-buffer encoder writes at the same level, whatever
//! the concurrency.

const Compressor = @This();

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const bits = @import("../bits.zig");
const encode = @import("../encode.zig");
const Serial = @import("../Compressor.zig");

pub const Options = struct {
    /// Workers, each sorting and coding one block at a time.
    concurrency: u16 = 4,
    compressor: Serial.Options = .{},

    fn valid(o: Options) bool {
        return o.concurrency != 0 and o.compressor.valid();
    }
};

pub const InitError = Allocator.Error || error{
    /// No workers, or a level that is none of 1 to 9.
    InvalidOptions,
};
pub const Error = Serial.Error || Io.Cancelable;

/// A worker's block, made and run only by the parallel compressor: its fields are internal.
pub const Worker = struct {
    group: Io.Group = .init,
    block: encode.Block,
    /// The bits made, at the start of the block's words.
    bits: u64 = 0,

    fn run(w: *Worker) void {
        w.bits = w.block.code(.{});
    }
};

options: Options,
workers: []Worker,
/// Private: the memory `init` allocated; empty after `initBuffer`.
owned: []align(64) u8 = &.{},
gpa: Allocator = undefined,

/// The workers' records and each worker's block, one block.
const Parts = struct { workers: []align(64) Worker, blocks: aegis.parts.Repeat(encode.Block.Parts) };
const Block = aegis.parts.Block(Parts);

/// The parts for valid `options`.
fn plan(options: Options) Block.Plan {
    return Block.plan(.{
        .workers = options.concurrency,
        .blocks = .{ .len = options.concurrency, .each = encode.Block.counts(options.compressor.level) },
    });
}

/// The workers' records and a block's memory for each; maxInt(usize) for
/// options `initBuffer` refuses.
pub fn memory(options: Options) usize {
    if (!options.valid()) return std.math.maxInt(usize);
    return (plan(options).size() catch return std.math.maxInt(usize)).raw();
}

pub fn init(gpa: Allocator, options: Options) InitError!Compressor {
    if (!options.valid()) return error.InvalidOptions;
    const held = try plan(options).alloc(gpa);
    var c = assemble(held, options);
    c.owned = held.bytes();
    c.gpa = gpa;
    return c;
}

/// Aligned storage, refused when the options are not valid or it is
/// shorter than `memory(options)`.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{ InvalidOptions, BufferTooSmall }!Compressor {
    if (!options.valid()) return error.InvalidOptions;
    return assemble(try plan(options).fit(buffer), options);
}

/// The one core of `init` and `initBuffer`: valid options, and a block
/// holds its parts.
fn assemble(held: Block, options: Options) Compressor {
    const p = held.parts();
    for (p.workers, 0..) |*w, i| w.* = .{ .block = .init(p.blocks.at(i)) };
    return .{ .options = options, .workers = p.workers };
}

pub fn deinit(c: *Compressor) void {
    if (c.owned.len != 0) c.gpa.free(c.owned);
    c.* = undefined;
}

/// The longest stream of `len` bytes.
pub fn bound(len: usize) usize {
    return Serial.bound(len);
}

/// One stream of `in` into `out`; its length.
pub fn compress(c: *Compressor, io: Io, in: []const u8, out: []u8) Error!usize {
    defer for (c.workers) |*w| w.group.cancel(io);
    var joined: bits.Joiner = .{ .out = out };
    try joined.append(&.{encode.header(c.options.compressor.level)}, 32);
    var combined: u32 = 0;
    var run: encode.Run = .{};
    var at: usize = 0;
    var next: usize = 0;
    var busy: usize = 0;
    while (at < in.len) {
        // The oldest block out first, when its worker is wanted again.
        const w = &c.workers[next];
        if (busy == c.workers.len) {
            try w.group.await(io);
            try place(w, &joined, &combined);
            busy -= 1;
        }
        w.block.clear();
        at += w.block.fill(&run, in[at..]);
        // The last block takes the run the input ends in.
        if (at == in.len) w.block.flush(&run);
        w.group.async(io, Worker.run, .{w});
        busy += 1;
        next = (next + 1) % c.workers.len;
    }
    // The rest, oldest first.
    var i = (next + c.workers.len - busy) % c.workers.len;
    while (busy != 0) : (busy -= 1) {
        const w = &c.workers[i];
        try w.group.await(io);
        try place(w, &joined, &combined);
        i = (i + 1) % c.workers.len;
    }
    try joined.append(&encode.trailer(combined), encode.trailer_bits);
    return joined.finish();
}

/// A worker's block after the ones before it.
fn place(w: *Worker, joined: *bits.Joiner, combined: *u32) Serial.Error!void {
    try joined.append(w.block.words, w.bits);
    combined.* = encode.combine(combined.*, w.block.check());
}
