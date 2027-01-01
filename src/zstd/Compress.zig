//! Resumable compression over the whole-buffer encoder's match and
//! entropy engines. Input chunk boundaries do not choose block boundaries.
const Compress = @This();
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const compress_writer = @import("../compress_writer.zig");
const Encoder = @import("Encoder.zig");
const window_ = @import("match/window.zig");
const encode = @import("encode.zig");
const params_ = @import("params.zig");
const Dictionary = @import("Dictionary.zig");
const XxHash64 = @import("../checksum/xxhash.zig").XxHash64;

pub const Options = struct {
    level: i32 = params_.default_level,
    tuning: Encoder.Tuning = .{},
    frame: Encoder.Frame = .{},
    pledged_size: ?aegis.units.Bytes(u64) = null,
    dictionary: ?*const Dictionary = null,
    /// Best-effort compressed block size, clamped to 1340..128 KiB.
    target_block_size: ?aegis.units.Bytes(u32) = null,

    /// `pledged_size`, as the frame header and the check count it.
    fn pledged(o: Options) ?u64 {
        return if (o.pledged_size) |n| n.raw() else null;
    }

    /// `target_block_size`, as the block writer takes it.
    fn targetBlock(o: Options) ?u32 {
        return if (o.target_block_size) |n| n.raw() else null;
    }
};
pub const Step = struct { in_len: usize, out_len: usize };
pub const Drain = struct { out_len: usize, done: bool };
pub const Error = error{ SizeMismatch, Finished };

/// Where the stream is, kept and moved only by `Compress`.
pub const Phase = enum { active, flushing, finishing, done, failed };
/// `flush`: the block staged is to go out. `flushed`: it is out. `finish`:
/// the input ends. `end`: the frame's last bytes are out. `fail`: the
/// pledged size was not met. `reset`: another frame begins.
const Event = enum { flush, flushed, finish, end, fail, reset };
const Machine = aegis.state.Machine(Phase, Event, .{ .initial = .active, .terminal = &.{}, .edges = &.{
    .{ .from = .active, .on = .reset, .to = .active },
    .{ .from = .flushing, .on = .reset, .to = .active },
    .{ .from = .finishing, .on = .reset, .to = .active },
    .{ .from = .done, .on = .reset, .to = .active },
    .{ .from = .failed, .on = .reset, .to = .active },
    .{ .from = .active, .on = .flush, .to = .flushing },
    .{ .from = .flushing, .on = .flushed, .to = .active },
    .{ .from = .active, .on = .finish, .to = .finishing },
    .{ .from = .flushing, .on = .finish, .to = .finishing },
    .{ .from = .finishing, .on = .end, .to = .done },
    .{ .from = .active, .on = .fail, .to = .failed },
    .{ .from = .flushing, .on = .fail, .to = .failed },
} });

options: Options,
encoder: Encoder,
params: Encoder.Params,
window: []u8,
output: []u8,
pending: usize = 0,
pending_end: usize = 0,
history: usize = 0,
have: usize = 0,
base: u32 = 2,
block_max: usize,
reps: [3]u32 = .{ 1, 4, 8 },
prev: usize = 0,
first: bool = true,
savings: i64 = 0,
total: u64 = 0,
hash: XxHash64 = .init(0),
phase: Phase = .active,
last_emitted: bool = false,
checksum_emitted: bool = false,
owned: []align(64) u8 = &.{},
gpa: std.mem.Allocator = undefined,

/// The encoder's options, a pledge past the address space its largest input.
fn encoderOptions(options: Options) Encoder.Options {
    return .{ .level = options.level, .tuning = options.tuning, .dictionary = options.dictionary, .max_input = if (options.pledged()) |n| .fromRaw(std.math.cast(usize, n) orelse std.math.maxInt(usize)) else null };
}

fn blockMax(p: Encoder.Params) usize {
    return @min(encode.block_max, @as(usize, 1) << p.window_log);
}

fn staging(p: Encoder.Params) usize {
    return @max(blockMax(p), @min(8 << 20, @as(usize, 1) << p.window_log));
}

/// The encoder's tables, the retained history with the staged input, and a
/// block's pending output, one block.
const Parts = struct { encoder: Encoder.Parts, window: []u8, output: []u8 };
const Block = aegis.parts.Block(Parts);

fn plan(options: Options) Block.Plan {
    const p = Encoder.resolve(encoderOptions(options), options.pledged());
    return Block.plan(.{
        .encoder = Encoder.counts(encoderOptions(options)),
        .window = (@as(usize, 1) << p.window_log) + staging(p),
        .output = blockMax(p) + 3 * 197 + 22,
    });
}

/// Exact storage for tables, the retained history, input and pending
/// output; maxInt(usize) when it does not fit the address space.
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

/// Tables and staging in aligned caller storage, refused when shorter than
/// `memory(options)`.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{BufferTooSmall}!Compress {
    return assemble(try plan(options).fit(buffer), options);
}

/// The one core of `init` and `initBuffer`: a block holds its parts.
fn assemble(held: Block, options: Options) Compress {
    const parts = held.parts();
    const enc_options = encoderOptions(options);
    const p = Encoder.resolve(enc_options, options.pledged());
    const block = blockMax(p);
    const s_block = @min(block, if (options.pledged()) |n| @max(1024, n) else block);
    var s: Compress = .{ .options = options, .encoder = .fromParts(parts.encoder, enc_options), .params = p, .block_max = @min(block, s_block), .window = parts.window, .output = parts.output };
    s.startFrame();
    return s;
}

pub fn deinit(s: *Compress) void {
    if (s.owned.len != 0) s.gpa.free(s.owned);
    s.* = undefined;
}

/// Start another frame, retaining the tables' allocation.
pub fn reset(s: *Compress) void {
    s.base += @intCast(s.history + s.have + 1);
    if (s.base > 1 << 29) {
        s.encoder.reduceIndices(s.base - 2);
        s.base = 2;
    }
    s.pending = 0;
    s.history = 0;
    s.have = 0;
    s.total = 0;
    s.reps = .{ 1, 4, 8 };
    s.prev = 0;
    s.first = true;
    s.savings = 0;
    s.hash = .init(0);
    switch (s.phase) {
        inline else => |p| s.go(p, .reset),
    }
    s.last_emitted = false;
    s.checksum_emitted = false;
    s.startFrame();
}

fn startFrame(s: *Compress) void {
    s.reps = s.encoder.initialReps();
    s.encoder.prepare(s.params, s.base);
    var frame = s.options.frame;
    frame.content_size = frame.content_size and s.options.pledged() != null;
    s.pending_end = s.encoder.header(s.output, s.params, s.options.pledged() orelse 0, frame) catch aegis.assert.never("output reserves the maximum 18-byte frame header");
}

/// Accept input and drain ready bytes. A full final block stays staged
/// until more input arrives or `finish` declares it final.
pub fn write(s: *Compress, in: []const u8, out: []u8) Error!Step {
    if (s.phase != .active) return error.Finished;
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        op += s.drain(out[op..]);
        if (s.pending != s.pending_end) break;
        if (ip == in.len) break;
        if (s.have == s.block_max) {
            s.emit(false);
            continue;
        }
        const n = @min(in.len - ip, s.block_max - s.have);
        @memcpy(s.window[s.history + s.have ..][0..n], in[ip..][0..n]);
        if (s.options.frame.checksum) s.hash.update(in[ip..][0..n]);
        s.have += n;
        ip += n;
        s.total += n;
    }
    return .{ .in_len = ip, .out_len = op };
}

/// End the current block and drain every byte accepted so far. Call until
/// `done`, then resume `write`. Repeated empty flushes emit no blocks.
pub fn flush(s: *Compress, out: []u8) Error!Drain {
    if (s.phase != .active and s.phase != .flushing) return error.Finished;
    if (s.phase == .active) s.go(.active, .flush);
    var op: usize = 0;
    while (true) {
        op += s.drain(out[op..]);
        if (s.pending != s.pending_end) return .{ .out_len = op, .done = false };
        if (s.have == 0) {
            s.go(.flushing, .flushed);
            return .{ .out_len = op, .done = true };
        }
        s.emit(false);
    }
}

/// End the frame, checking its pledged size. Call until `done`.
pub fn finish(s: *Compress, out: []u8) Error!Drain {
    switch (s.phase) {
        inline .active, .flushing => |p| {
            if (s.options.pledged()) |pledge| if (pledge != s.total) {
                s.go(p, .fail);
                return error.SizeMismatch;
            };
            s.go(p, .finish);
        },
        .finishing => {},
        .done => return .{ .out_len = 0, .done = true },
        .failed => return error.SizeMismatch,
    }
    var op: usize = 0;
    while (true) {
        op += s.drain(out[op..]);
        if (s.pending != s.pending_end) return .{ .out_len = op, .done = false };
        if (!s.last_emitted) {
            s.emit(true);
            continue;
        }
        if (s.options.frame.checksum and !s.checksum_emitted) {
            std.mem.writeInt(u32, s.output[0..4], @truncate(s.hash.final()), .little);
            s.pending = 0;
            s.pending_end = 4;
            s.checksum_emitted = true;
            continue;
        }
        s.go(.finishing, .end);
        return .{ .out_len = op, .done = true };
    }
}

fn go(s: *Compress, comptime from: Phase, comptime on: Event) void {
    aegis.assert.invariant(s.phase == from, "the phase is the edge's from");
    s.phase = comptime Machine.after(from, on);
}

fn drain(s: *Compress, out: []u8) usize {
    const n = @min(out.len, s.pending_end - s.pending);
    @memcpy(out[0..n], s.output[s.pending..][0..n]);
    s.pending += n;
    return n;
}

fn emit(s: *Compress, finishing: bool) void {
    const len = Encoder.blockSize(s.window[s.history..][0..s.have], s.block_max, s.params.strategy, s.savings);
    const last = finishing and len == s.have;
    const end = s.history + len;
    s.encoder.normalize(&s.base, s.params, s.history + s.have + s.block_max, std.math.maxInt(u32));
    s.encoder.store.reset();
    var next_reps = s.reps;
    if (len >= 7) {
        if (s.first and s.params.strategy == .btultra2 and len > 8) s.prime(end);
        var window: window_.Window = .{ .in = s.window[0 .. s.history + s.have], .start = s.base, .low = 0 };
        window.low = window.lowFor(end, s.params.window_log);
        const tail = s.encoder.search(s.params, window, &next_reps, s.history, end);
        s.encoder.store.storeLast(s.window[end - tail .. end]);
    } else s.encoder.store.storeLast(s.window[s.history..end]);
    s.encoder.mergeDictionary(s.window[0 .. s.history + s.have], s.history, end, s.total - s.have, s.params, s.reps, &next_reps);
    const raw = s.params.strategy == .fast and s.params.target_length > 0;
    const n = (if (s.options.targetBlock()) |target| s.encoder.writeTarget(s.params, s.window[s.history..end], s.output, raw, &s.reps, next_reps, &s.prev, s.first, last, target) else s.encoder.writeBlocks(s.params, s.window[s.history..end], s.output, raw, &s.reps, next_reps, &s.prev, s.first, last)) catch aegis.assert.never("output is blockMax(params) + 3 * 197 + 22 bytes (initBuffer): raw input plus headers for all 197 possible partitions");

    s.savings += @as(i64, @intCast(len)) - @as(i64, @intCast(n));
    s.pending = 0;
    s.pending_end = n;
    s.first = false;
    s.last_emitted = last;
    const keep = @min(end, @as(usize, 1) << s.params.window_log);
    const buffered = s.history + s.have;
    s.have -= len;
    s.history = end;
    // Keep positions contiguous until staging fills; moving a full window
    // once per staging interval avoids copying it for every small block.
    if (end + s.block_max > s.window.len) {
        const discard = end - keep;
        if (discard != 0) @memmove(s.window[0 .. buffered - discard], s.window[discard..buffered]);
        s.history = keep;
        s.base += @intCast(discard);
    }
}

fn prime(s: *Compress, end: usize) void {
    var reps = s.reps;
    _ = s.encoder.searchPrefix(s.params, .{ .in = s.window[0 .. s.history + s.have], .start = s.base, .low = s.base }, &reps, s.history, end);
    s.encoder.store.reset();
    s.base += @intCast(end);
    s.encoder.optimal.next = s.base;
    s.encoder.optimal.next3 = s.base;
}

/// What is written and not yet out, given to `output` from where it lies.
fn handOn(s: *Compress, output: *Io.Writer) Io.Writer.Error!bool {
    return compress_writer.give(output, s.output[0..s.pending_end], &s.pending);
}

/// An `Io.Writer` over an existing compressor. `buffer` stages input;
/// the compressor still owns its tables and is deinitialized separately.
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

    /// The buffered input written and the frame ended.
    pub fn finish(w: *Writer) Io.Writer.Error!void {
        return shared.finish(w);
    }
};
