//! Resumable bzip2 compression: input and output in pieces of any size,
//! flushes, and its `std.Io.Writer`. The stream is the same however the
//! input arrives. All its memory is one block's, taken once; a block is
//! coded where it was sorted and handed out from there.
const Compress = @This();

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const encode = @import("encode.zig");
const compress_writer = @import("../compress_writer.zig");

pub const Options = struct {
    /// 1 to 9: the size of a block in units of 100,000 bytes, which is all
    /// a level is. A reader's memory follows it, 4 bytes for each.
    level: u4 = 9,

    pub fn valid(o: Options) bool {
        return o.level >= 1 and o.level <= 9;
    }
};

pub const InitError = Allocator.Error || error{
    /// A level that is none of 1 to 9.
    InvalidOptions,
};
pub const Step = struct { in_len: usize, out_len: usize };
pub const Drain = struct { out_len: usize, done: bool };
pub const Error = error{
    /// Input, or a flush, after `finish`.
    Finished,
};

/// Where the stream is, kept and moved only by `Compress`.
pub const Phase = enum { active, flushing, finishing, done };

options: Options,
/// Private: the block the input goes into, and the run it ends in.
block: encode.Block,
run: encode.Run = .{},
/// Private: the bytes of `block.words` made and not yet handed out.
pending: usize = 0,
pending_end: usize = 0,
/// Private: the bits after them, which the next block's follow.
prefix: encode.Prefix,
/// Private: the CRC of the blocks' CRCs.
combined: u32 = 0,
phase: Phase = .active,
owned: []align(64) u8 = &.{},
gpa: ?Allocator = null,

const Block = aegis.parts.Block(encode.Block.Parts);

fn plan(options: Options) Block.Plan {
    return Block.plan(encode.Block.counts(options.level));
}

/// The bytes `initBuffer` needs: nine for each of the block's.
/// maxInt(usize) for a level `init` refuses.
pub fn memory(options: Options) usize {
    if (!options.valid()) return std.math.maxInt(usize);
    return (plan(options).size() catch return std.math.maxInt(usize)).raw();
}

pub fn init(gpa: Allocator, options: Options) InitError!Compress {
    if (!options.valid()) return error.InvalidOptions;
    const held = try plan(options).alloc(gpa);
    var s = assemble(held, options);
    s.owned = held.bytes();
    s.gpa = gpa;
    return s;
}

/// A compressor in caller memory, refused when the level is not valid or
/// it is shorter than `memory(options)`.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{ InvalidOptions, BufferTooSmall }!Compress {
    if (!options.valid()) return error.InvalidOptions;
    return assemble(try plan(options).fit(buffer), options);
}

/// The one core of `init` and `initBuffer`: a block holds its parts.
fn assemble(held: Block, options: Options) Compress {
    return .{ .options = options, .block = .init(held.parts()), .prefix = .{ .header = encode.header(options.level) } };
}

pub fn deinit(s: *Compress) void {
    if (s.gpa) |gpa| gpa.free(s.owned);
    s.* = undefined;
}

/// Start a new stream with the same options.
pub fn reset(s: *Compress) void {
    s.block.clear();
    s.run = .{};
    s.pending = 0;
    s.pending_end = 0;
    s.prefix = .{ .header = encode.header(s.options.level) };
    s.combined = 0;
    s.phase = .active;
}

/// Take input, writing what complete blocks it makes. Returns how much
/// was taken and written; call again with what was not.
pub fn write(s: *Compress, in: []const u8, out: []u8) Error!Step {
    if (s.phase != .active) return error.Finished;
    var op = s.drain(out);
    var ip: usize = 0;
    while (s.pending == s.pending_end and ip < in.len) {
        if (s.block.full()) {
            s.code(.goes_on);
            op += s.drain(out[op..]);
        } else {
            ip += s.block.fill(&s.run, in[ip..]);
        }
    }
    return .{ .in_len = ip, .out_len = op };
}

/// End the block, so that what was given so far is no longer held back to
/// be sorted with more; call until `done`. A block ends inside a byte,
/// which waits for the bits after it: a reader has the whole block with
/// the next one, or with the stream's end.
pub fn flush(s: *Compress, out: []u8) Error!Drain {
    if (s.phase == .done or s.phase == .finishing) return error.Finished;
    var op: usize = 0;
    if (s.phase == .active) {
        op = s.drain(out);
        if (s.pending != s.pending_end) return .{ .out_len = op, .done = false };
        s.block.flush(&s.run);
        s.code(.goes_on);
        s.phase = .flushing;
    }
    op += s.drain(out[op..]);
    if (s.pending == s.pending_end) s.phase = .active;
    return .{ .out_len = op, .done = s.phase == .active };
}

/// End the stream; call until `done`.
pub fn finish(s: *Compress, out: []u8) Error!Drain {
    if (s.phase == .done) return .{ .out_len = 0, .done = true };
    var op = s.drain(out);
    if (s.pending != s.pending_end) return .{ .out_len = op, .done = false };
    if (s.phase != .finishing) {
        s.block.flush(&s.run);
        s.code(.ends);
        s.phase = .finishing;
        op += s.drain(out[op..]);
    }
    if (s.pending == s.pending_end) s.phase = .done;
    return .{ .out_len = op, .done = s.phase == .done };
}

/// The block's bits, where it has any input, after those of the byte
/// begun; then the stream's end, where it `ends`. The whole bytes of them
/// are what is pending.
fn code(s: *Compress, stream: enum { goes_on, ends }) void {
    const words = s.block.words;
    var count: u64 = undefined;
    if (s.block.len != 0) {
        count = s.block.code(s.prefix);
        s.combined = encode.combine(s.combined, s.block.check());
        s.block.clear();
    } else {
        var w: bits.Writer = .{ .words = words };
        s.prefix.write(&w);
        count = w.end();
    }
    if (stream == .ends) {
        // On from the last word begun, to a whole number of bytes.
        var w: bits.Writer = .resumed(words, count);
        for (encode.trailer(s.combined), [_]u32{ 32, 32, 16 }) |v, k| w.put(k, v >> @intCast(32 - k));
        count = std.mem.alignForward(u64, w.end(), 8);
    }
    const used = words[0..@intCast((count + 31) / 32)];
    for (used) |*w| w.* = std.mem.nativeToBig(u32, w.*);
    const bytes = std.mem.sliceAsBytes(used);
    s.pending = 0;
    s.pending_end = @intCast(count / 8);
    const held: u32 = @intCast(count % 8);
    s.prefix = .{ .held_bits = held, .held = if (held == 0) 0 else bytes[s.pending_end] >> @intCast(8 - held) };
}

fn made(s: *Compress) []const u8 {
    return std.mem.sliceAsBytes(s.block.words)[0..s.pending_end];
}

fn drain(s: *Compress, out: []u8) usize {
    const n = @min(out.len, s.pending_end - s.pending);
    @memcpy(out[0..n], s.made()[s.pending..][0..n]);
    s.pending += n;
    return n;
}

/// What is made and not yet out, given to `output` from where it lies.
fn handOn(s: *Compress, output: *Io.Writer) Io.Writer.Error!bool {
    return compress_writer.give(output, s.made(), &s.pending);
}

/// A `std.Io.Writer` that compresses into `output`; `finish` ends the
/// stream, `flush` ends the block.
///
/// A call that fails, by the output or by the codec, does not say how much it
/// took, so it ends the stream: every later flush, `finish` and write past
/// `buffer` is `error.WriteFailed`. `reset` the compressor and make another
/// `Writer` to start again.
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

    /// The error behind the first `error.WriteFailed`, when it was the
    /// codec's; null when it was the output's.
    pub fn err(w: *const Writer) ?Error {
        return w.failure;
    }

    /// The buffered input written and the stream ended.
    pub fn finish(w: *Writer) Io.Writer.Error!void {
        return shared.finish(w);
    }
};
