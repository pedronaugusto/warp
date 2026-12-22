//! Resumable LZ4 frame compression: input and output in pieces of any
//! size, flushes, and its `std.Io.Writer`. Input is staged a block at a
//! time behind the 64 KiB a linked block refers back into, so the blocks
//! and their bytes are the same however the input arrives. A whole block
//! given at once, where blocks refer to no other, is compressed from the
//! input itself, and into the caller's output when that has room for it.
const Compress = @This();

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const compress_writer = @import("../compress_writer.zig");
const Compressor = @import("Compressor.zig");
const frame = @import("frame.zig");

pub const Options = struct {
    compressor: Compressor.Options = .{},
    frame: Compressor.Frame = .{},
    /// The content's length: written to the descriptor when the frame
    /// carries one, and checked at `finish`.
    pledged_size: ?aegis.units.Bytes(u64) = null,

    /// `pledged_size`, as the descriptor and the check count it.
    fn pledged(o: Options) ?u64 {
        return if (o.pledged_size) |n| n.raw() else null;
    }
};

pub const Step = struct { in_len: usize, out_len: usize };
pub const Drain = struct { out_len: usize, done: bool };
pub const Error = error{
    /// The content was not `pledged_size` long.
    SizeMismatch,
    /// Input after `finish`.
    Finished,
};

const history_len = 65536;

/// Where the stream is, kept and moved only by `Compress`.
pub const Phase = enum { active, flushing, finishing, done };

options: Options,
compressor: Compressor,
/// Private: the history linked blocks reach into, then the block staged.
input: []u8,
staged: usize = 0,
/// Private: how much of the history, at its end, is this frame's.
history: usize = 0,
/// Private: the frame written and not yet handed out.
output: []u8,
pending: usize = 0,
pending_end: usize = 0,
/// Private: whether the descriptor and a first block were written.
started: bool = false,
first: bool = true,
total: u64 = 0,
hash: std.hash.XxHash32 = .init(0),
phase: Phase = .active,
owned: []align(64) u8 = &.{},
gpa: ?std.mem.Allocator = null,

fn blockLen(options: Options) usize {
    return if (options.frame.format == .legacy) frame.legacy_block_len else options.frame.block_size.bytes();
}

/// The compressor's tables, the history with a block's input, and a
/// frame's output, one block.
const Parts = struct { compressor: Compressor.Parts, input: []u8, output: []u8 };
const Block = aegis.parts.Block(Parts);

fn plan(options: Options) Block.Plan {
    const b = blockLen(options);
    return Block.plan(.{
        .compressor = Compressor.counts(options.compressor),
        .input = history_len + b,
        .output = Compressor.bound(b, options.frame) + frame.max_header_len,
    });
}

/// The longest a whole block is in the frame, with its header and checksum.
fn blockRoom(options: Options) usize {
    const b = blockLen(options);
    return switch (options.frame.format) {
        .legacy => 4 + Compressor.blockBound(b),
        // Stored where it does not shrink.
        .standard => 4 + b + @as(usize, if (options.frame.block_checksum) 4 else 0),
    };
}

/// The bytes `initBuffer` needs.
pub fn memory(options: Options) usize {
    return (plan(options).size() catch return std.math.maxInt(usize)).raw();
}

pub fn init(gpa: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Compress {
    const held = try plan(options).alloc(gpa);
    var s = assemble(held, options);
    s.owned = held.bytes();
    s.gpa = gpa;
    return s;
}

/// A compressor in caller memory, refused when shorter than
/// `memory(options)`.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{BufferTooSmall}!Compress {
    return assemble(try plan(options).fit(buffer), options);
}

/// The one core of `init` and `initBuffer`: a block holds its parts.
fn assemble(held: Block, options: Options) Compress {
    const p = held.parts();
    return .{ .options = options, .compressor = .fromParts(p.compressor, options.compressor), .input = p.input, .output = p.output };
}

pub fn deinit(s: *Compress) void {
    if (s.gpa) |gpa| gpa.free(s.owned);
    s.* = undefined;
}

/// Start a new frame with the same options; the next frame refers into
/// none of this one.
pub fn reset(s: *Compress) void {
    s.staged = 0;
    s.history = 0;
    s.pending = 0;
    s.pending_end = 0;
    s.started = false;
    s.first = true;
    s.total = 0;
    s.hash = .init(0);
    s.phase = .active;
}

/// Take input, writing what complete blocks it makes. Returns how much
/// was taken and written; call again with what was not. Bytes of `out` past
/// `out_len` may have been written.
pub fn write(s: *Compress, in: []const u8, out: []u8) Error!Step {
    if (s.phase != .active) return error.Finished;
    var op = s.drain(out);
    var ip: usize = 0;
    const b = blockLen(s.options);
    while (s.pending == s.pending_end) {
        s.start();
        if (ip == in.len) break;
        if (s.staged == 0 and in.len - ip >= b and !linked(s.options)) {
            op += s.blockGiven(in[ip..][0..b], out[op..]);
            ip += b;
            continue;
        }
        const n = @min(in.len - ip, b - s.staged);
        @memcpy(s.input[history_len + s.staged ..][0..n], in[ip..][0..n]);
        s.staged += n;
        ip += n;
        if (s.staged == b) try s.block();
        op += s.drain(out[op..]);
    }
    return .{ .in_len = ip, .out_len = op };
}

/// End the block staged, so the output so far decodes to every byte given;
/// call until `done`. A legacy frame's blocks are whole: there, only what
/// is written already is handed out.
pub fn flush(s: *Compress, out: []u8) Error!Drain {
    if (s.phase == .done) return error.Finished;
    if (s.phase == .active) {
        if (s.pending != s.pending_end) return .{ .out_len = s.drain(out), .done = false };
        s.start();
        if (s.staged != 0 and s.options.frame.format == .standard) try s.block();
        s.phase = .flushing;
    }
    const n = s.drain(out);
    if (s.pending == s.pending_end) s.phase = .active;
    return .{ .out_len = n, .done = s.phase == .active };
}

/// End the frame; call until `done`.
pub fn finish(s: *Compress, out: []u8) Error!Drain {
    if (s.phase == .done) return .{ .out_len = 0, .done = true };
    if (s.phase != .finishing) {
        var op = s.drain(out);
        if (s.pending != s.pending_end) return .{ .out_len = op, .done = false };
        s.start();
        if (s.staged != 0) try s.block();
        if (s.pending != s.pending_end) {
            op += s.drain(out[op..]);
            if (s.pending != s.pending_end) return .{ .out_len = op, .done = false };
        }
        if (s.options.pledged()) |want| if (want != s.total) return error.SizeMismatch;
        if (s.options.frame.format == .standard) {
            std.mem.writeInt(u32, s.output[0..4], 0, .little);
            var len: usize = 4;
            if (s.options.frame.content_checksum) {
                std.mem.writeInt(u32, s.output[4..8], s.hash.final(), .little);
                len += 4;
            }
            s.pending = 0;
            s.pending_end = len;
        }
        s.phase = .finishing;
        const n = s.drain(out[op..]);
        if (s.pending == s.pending_end) s.phase = .done;
        return .{ .out_len = op + n, .done = s.phase == .done };
    }
    const n = s.drain(out);
    if (s.pending == s.pending_end) s.phase = .done;
    return .{ .out_len = n, .done = s.phase == .done };
}

/// The descriptor, once, before the first block.
fn start(s: *Compress) void {
    if (s.started) return;
    s.started = true;
    const f = s.options.frame;
    if (f.format == .legacy) {
        std.mem.writeInt(u32, s.output[0..4], frame.legacy_magic, .little);
        s.pending = 0;
        s.pending_end = 4;
        return;
    }
    const header: frame.Header = .{
        .block_size = f.block_size,
        .independent = f.independent,
        .block_checksum = f.block_checksum,
        .content_checksum = f.content_checksum,
        .content_size = if (f.content_size) s.options.pledged() else null,
        .dictionary_id = f.dictionary_id,
    };
    s.pending = 0;
    s.pending_end = header.write(s.output);
}

/// Whether a block refers back into the one before it.
fn linked(options: Options) bool {
    return options.frame.format == .standard and !options.frame.independent;
}

/// Compress the staged block into the output, then keep the window's last
/// 64 KiB before the next block's place.
fn block(s: *Compress) Error!void {
    const src = s.input[history_len..][0..s.staged];
    s.pending_end += s.encode(src, s.output[s.pending_end..]);
    if (linked(s.options)) {
        // The last 64 KiB of the frame, the earlier blocks' tail included,
        // just before the next block, which then continues from it.
        const keep = @min(history_len, s.history + src.len);
        const end = history_len + src.len;
        @memmove(s.input[history_len - keep .. history_len], s.input[end - keep .. end]);
        s.history = keep;
        s.compressor.previous = s.input[history_len - keep .. history_len];
    }
    s.staged = 0;
}

/// Compress `src`, a whole block of the caller's: into `out` where what goes
/// before it is out and its longest fits, else into the output and from
/// there. The bytes of `out` written.
fn blockGiven(s: *Compress, src: []const u8, out: []u8) usize {
    var op = s.drain(out);
    const room = blockRoom(s.options);
    if (s.pending == s.pending_end and out.len - op >= room) {
        op += s.encode(src, out[op..][0..room]);
    } else {
        s.pending_end += s.encode(src, s.output[s.pending_end..]);
        op += s.drain(out[op..]);
    }
    // The input is the caller's again: no block refers into it.
    s.compressor.previous = &.{};
    s.compressor.indexed = .none;
    return op;
}

/// Write the block of `src` into `out`, which holds its longest, and count
/// it into the frame; its length.
fn encode(s: *Compress, src: []const u8, out: []u8) usize {
    const f = s.options.frame;
    s.total += src.len;
    if (f.content_checksum) s.hash.update(src);
    defer s.first = false;
    if (f.format == .legacy) {
        const level = s.compressor.level;
        defer s.compressor.level = level;
        if (level < 3) s.compressor.level = @min(level, 1);
        const n = s.compressor.compressBlock(src, out[4..], .{}) catch aegis.assert.never("the output holds a block's bound");
        std.mem.writeInt(u32, out[0..4], @intCast(n), .little);
        return 4 + n;
    }
    return s.compressor.frameBlock(src, out, f, s.first) catch aegis.assert.never("the output holds a block's bound");
}

fn drain(s: *Compress, out: []u8) usize {
    const n = @min(out.len, s.pending_end - s.pending);
    @memcpy(out[0..n], s.output[s.pending..][0..n]);
    s.pending += n;
    if (s.pending == s.pending_end) {
        s.pending = 0;
        s.pending_end = 0;
    }
    return n;
}

/// What is written and not yet out, given to `output` from where it lies.
fn handOn(s: *Compress, output: *Io.Writer) Io.Writer.Error!bool {
    const any = try compress_writer.give(output, s.output[0..s.pending_end], &s.pending);
    s.pending = 0;
    s.pending_end = 0;
    return any;
}

/// A `std.Io.Writer` that compresses into `output`; `finish` ends the
/// frame, `flush` ends the block staged.
pub const Writer = struct {
    interface: Io.Writer,
    state: *Compress,
    output: *Io.Writer,
    failure: ?Error = null,

    const shared = compress_writer.Shared(Writer, Compress, .{ .handOn = handOn });

    /// `buffer` stages input, and may be empty.
    pub fn init(state: *Compress, output: *Io.Writer, buffer: []u8) Writer {
        return .{ .state = state, .output = output, .interface = shared.staged(buffer) };
    }

    /// The error behind an `error.WriteFailed`, when it was the codec's.
    pub fn err(w: *const Writer) ?Error {
        return w.failure;
    }

    /// The buffered input written and the frame ended.
    pub fn finish(w: *Writer) Io.Writer.Error!void {
        return shared.finish(w);
    }
};
