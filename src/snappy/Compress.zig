//! Resumable stream compression: input and output in pieces of any size,
//! flushes, skippable chunks, and its `std.Io.Writer`. Input is staged a
//! block at a time, but for a whole block given at once, which is read from
//! the input itself, so the chunks are the same however it arrives: the
//! whole-buffer stream's, and S2's writer's for input given whole or
//! between flushes (S2's writer cuts a long write's own tail into a short
//! block at once, where warp stages it with what follows).
const Compress = @This();

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const compress_writer = @import("../compress_writer.zig");
const Compressor = @import("Compressor.zig");
const frame = @import("frame.zig");
const Index = @import("Index.zig");

pub const Options = struct {
    compressor: Compressor.Options = .{},
    stream: Compressor.Stream = .{},
};

pub const Step = struct { in_len: usize, out_len: usize };
pub const Drain = struct { out_len: usize, done: bool };
pub const Error = error{
    /// Input after `finish`.
    Finished,
    /// A skippable chunk's type outside 0x80-0xfe, or its data past a
    /// chunk's length.
    InvalidChunk,
};
pub const InitError = std.mem.Allocator.Error || error{InvalidOptions};

/// Where the stream is, kept and moved only by `Compress`.
pub const Phase = enum { active, flushing, finishing, done };
/// `flush`: the block staged is to go out. `flushed`: it is out. `finish`:
/// the input ends. `end`: the stream's last bytes are out. `reset`: another
/// stream begins.
const Event = enum { flush, flushed, finish, end, reset };
const Machine = aegis.state.Machine(Phase, Event, .{ .initial = .active, .terminal = &.{}, .edges = &.{
    .{ .from = .active, .on = .reset, .to = .active },
    .{ .from = .flushing, .on = .reset, .to = .active },
    .{ .from = .finishing, .on = .reset, .to = .active },
    .{ .from = .done, .on = .reset, .to = .active },
    .{ .from = .active, .on = .flush, .to = .flushing },
    .{ .from = .flushing, .on = .flushed, .to = .active },
    .{ .from = .active, .on = .finish, .to = .finishing },
    .{ .from = .flushing, .on = .finish, .to = .finishing },
    .{ .from = .finishing, .on = .end, .to = .done },
} });

options: Options,
compressor: Compressor,
/// Private: the block staged.
input: []u8,
staged: usize = 0,
/// Private: the chunk (or the index) written and not yet handed out, and
/// the padding's zeros before it.
output: []u8,
pending: usize = 0,
pending_end: usize = 0,
zeros: usize = 0,
/// Private: what is staged after the padding's zeros, and where the index
/// lies in `output`.
after: [2]usize = .{ 0, 0 },
index_at: [2]usize = .{ 0, 0 },
/// Private: the stream's bytes and output so far, for the index.
written: u64 = 0,
total: u64 = 0,
started: bool = false,
/// Private: the index's entries (with `index`), as S2's writer gathers
/// them. Past `Index.max_entries` (64 GiB of output at the least) blocks
/// are not recorded, and a seek past the last starts there and skips.
entries: []Index.Entry,
count: usize = 0,
gather: Index.Gather = .{},
phase: Phase = .active,
owned: []align(64) u8 = &.{},
gpa: ?std.mem.Allocator = null,

fn stageLen(options: Options) usize {
    const b = Compressor.blockSize(options.compressor, options.stream);
    const index_len = if (options.stream.index == .none) 0 else Index.bound(Index.max_entries);
    return @max(frame.identifier_len + Compressor.chunkBound(b), index_len);
}

fn entriesLen(options: Options) usize {
    return if (options.stream.index == .none) 0 else Index.max_entries;
}

/// The compressor's tables, the index's entries, a block's input and the
/// staged output, one block. Its alignment is 64, as `initBuffer` takes.
const Parts = struct { compressor: Compressor.Parts, entries: []Index.Entry, input: []align(64) u8, output: []u8 };
const Block = aegis.parts.Block(Parts);

fn valid(options: Options) bool {
    return options.compressor.valid() and Compressor.validStream(options.compressor, options.stream);
}

/// The parts for valid `options`.
fn plan(options: Options) Block.Plan {
    return Block.plan(.{
        .compressor = Compressor.counts(options.compressor),
        .entries = entriesLen(options),
        .input = Compressor.blockSize(options.compressor, options.stream),
        .output = stageLen(options),
    });
}

/// The bytes `initBuffer` needs.
pub fn memory(options: Options) usize {
    return (plan(options).size() catch return std.math.maxInt(usize)).raw();
}

pub fn init(gpa: std.mem.Allocator, options: Options) InitError!Compress {
    if (!valid(options)) return error.InvalidOptions;
    const held = try plan(options).alloc(gpa);
    var s = assemble(held, options);
    s.owned = held.bytes();
    s.gpa = gpa;
    return s;
}

/// A compressor in caller memory, refused when shorter than
/// `memory(options)`.
pub fn initBuffer(buffer: []align(64) u8, options: Options) error{ InvalidOptions, BufferTooSmall }!Compress {
    if (!valid(options)) return error.InvalidOptions;
    return assemble(try plan(options).fit(buffer), options);
}

/// The one core of `init` and `initBuffer`: valid options, and a block
/// holds its parts.
fn assemble(held: Block, options: Options) Compress {
    const p = held.parts();
    return .{
        .options = options,
        .compressor = .fromParts(p.compressor, options.compressor),
        .entries = p.entries,
        .input = p.input,
        .output = p.output,
    };
}

pub fn deinit(s: *Compress) void {
    if (s.gpa) |gpa| gpa.free(s.owned);
    s.* = undefined;
}

/// Start a new stream with the same options.
pub fn reset(s: *Compress) void {
    s.staged = 0;
    s.pending = 0;
    s.pending_end = 0;
    s.zeros = 0;
    s.after = .{ 0, 0 };
    s.index_at = .{ 0, 0 };
    s.written = 0;
    s.total = 0;
    s.started = false;
    s.count = 0;
    s.gather = .{};
    switch (s.phase) {
        inline else => |p| s.go(p, .reset),
    }
}

/// Take input, writing what complete blocks it makes. Returns how much
/// was taken and written; call again with what was not.
pub fn write(s: *Compress, in: []const u8, out: []u8) Error!Step {
    if (s.phase != .active) return error.Finished;
    var op = s.drain(out);
    var ip: usize = 0;
    while (s.pending == s.pending_end and ip < in.len) {
        if (s.staged == 0 and in.len - ip >= s.input.len) {
            op += s.blockGiven(in[ip..][0..s.input.len], out[op..]);
            ip += s.input.len;
            continue;
        }
        const n = @min(in.len - ip, s.input.len - s.staged);
        @memcpy(s.input[s.staged..][0..n], in[ip..][0..n]);
        s.staged += n;
        ip += n;
        if (s.staged == s.input.len) s.block();
        op += s.drain(out[op..]);
    }
    return .{ .in_len = ip, .out_len = op };
}

/// End the block staged, so the output so far decodes to every byte given
/// (S2's `Flush`); call until `done`.
pub fn flush(s: *Compress, out: []u8) Error!Drain {
    if (s.phase == .done or s.phase == .finishing) return error.Finished;
    if (s.phase == .active) {
        if (s.pending != s.pending_end) return .{ .out_len = s.drain(out), .done = false };
        if (s.staged != 0) s.block();
        s.go(.active, .flush);
    }
    const n = s.drain(out);
    if (s.pending == s.pending_end) s.go(.flushing, .flushed);
    return .{ .out_len = n, .done = s.phase == .active };
}

/// A skippable chunk of type `id` (0x80-0xfe) holding `data`, written
/// whole once what is pending is out and `out` has room for it, before the
/// block staged, as S2's `AddSkippableBlock`; call until `done`. Empty
/// data writes nothing.
pub fn skippable(s: *Compress, id: u8, data: []const u8, out: []u8) Error!Drain {
    if (s.phase != .active) return error.Finished;
    if (id < 0x80 or id == frame.Type.identifier or data.len > frame.max_chunk_len) return error.InvalidChunk;
    if (data.len == 0) return .{ .out_len = 0, .done = true };
    var op = s.drain(out);
    if (s.pending == s.pending_end and !s.started) {
        s.start();
        op += s.drain(out[op..]);
    }
    if (s.pending != s.pending_end or out.len - op < frame.header_len + data.len) return .{ .out_len = op, .done = false };
    s.record(s.written);
    frame.writeHeader(out[op..][0..frame.header_len], id, data.len);
    @memcpy(out[op + frame.header_len ..][0..data.len], data);
    s.written += frame.header_len + data.len;
    return .{ .out_len = op + frame.header_len + data.len, .done = true };
}

/// End the stream: the block staged, then the padding and index S2's
/// writer's `Close` writes; call until `done`.
pub fn finish(s: *Compress, out: []u8) Error!Drain {
    if (s.phase == .done) return .{ .out_len = 0, .done = true };
    var op: usize = 0;
    if (s.phase != .finishing) {
        op = s.drain(out);
        if (s.pending != s.pending_end) return .{ .out_len = op, .done = false };
        // An index appended to no block follows the identifier too.
        if (s.staged != 0) s.block() else if (s.options.stream.index == .append) s.start();
        op += s.drain(out[op..]);
        if (s.pending != s.pending_end) return .{ .out_len = op, .done = false };
        s.end();
        if (s.phase == .flushing) s.go(.flushing, .finish) else s.go(.active, .finish);
    }
    op += s.drain(out[op..]);
    if (s.pending == s.pending_end and s.zeros == 0) s.go(.finishing, .end);
    return .{ .out_len = op, .done = s.phase == .done };
}

fn go(s: *Compress, comptime from: Phase, comptime on: Event) void {
    aegis.assert.invariant(s.phase == from, "the phase is the edge's from");
    s.phase = comptime Machine.after(from, on);
}

/// The index and padding, staged: the padding's zeros first, its header
/// staged before the index.
fn end(s: *Compress) void {
    const stream = s.options.stream;
    const padded = stream.padding.compare(.fromRaw(1)) == .gt;
    var index_len: usize = 0;
    var at: usize = 0;
    if (stream.index != .none) {
        var source: Index.Slice = .{ .entries = s.entries[0..s.count] };
        const b = Compressor.blockSize(s.options.compressor, stream);
        // Room for the padding's header before it.
        index_len = Index.write(s.output[frame.header_len..], &source, s.count, b, if (padded) null else s.written, s.total);
        at = frame.header_len;
    }
    const appended = if (stream.index == .append) index_len else 0;
    const pad: usize = if (padded) @intCast(frame.paddingLen(s.written + appended, stream.padding.raw())) else 0;
    if (pad > 0) {
        frame.writeHeader(s.output[0..frame.header_len], frame.Type.padding, pad - frame.header_len);
        s.zeros = pad - frame.header_len;
        // The header goes out, then the zeros, then the index.
        s.pending = 0;
        s.pending_end = frame.header_len;
        s.after = .{ at, at + appended };
    } else {
        s.pending = at;
        s.pending_end = at + appended;
    }
    // An index kept apart is `index()`'s.
    s.index_at = .{ at, at + index_len };
}

/// The index kept apart (`index = .apart`), once `finish` is done.
pub fn index(s: *const Compress) []const u8 {
    aegis.assert.invariant(s.phase == .done, "s.phase == .done");
    aegis.assert.invariant(s.options.stream.index == .apart, "s.options.stream.index == .apart");
    return s.output[s.index_at[0]..s.index_at[1]];
}

/// The identifier, once, before the first chunk. No entry of the index: the
/// chunk after it is, where it has data.
fn start(s: *Compress) void {
    if (s.started) return;
    s.started = true;
    @memcpy(s.output[s.pending_end..][0..frame.identifier_len], frame.identifier(s.options.compressor.format));
    s.pending_end += frame.identifier_len;
    s.written += frame.identifier_len;
}

/// The staged block as a chunk, staged for output.
fn block(s: *Compress) void {
    s.start();
    s.pending_end += s.encode(s.input[0..s.staged], s.output[s.pending_end..]);
    s.staged = 0;
}

/// `src`, a whole block of the caller's, as a chunk, from where it lies. The
/// bytes of `out` written.
fn blockGiven(s: *Compress, src: []const u8, out: []u8) usize {
    s.start();
    s.pending_end += s.encode(src, s.output[s.pending_end..]);
    return s.drain(out);
}

/// Write the block `src` as a chunk into `out`, which holds its longest,
/// and count it into the stream; its length.
fn encode(s: *Compress, src: []const u8, out: []u8) usize {
    s.record(s.written);
    const n = s.compressor.chunk(src, out, s.options.stream.store);
    s.written += n;
    s.total += src.len;
    return n;
}

/// A chunk starting at `at` of the stream, for the index.
fn record(s: *Compress, at: u64) void {
    if (s.options.stream.index == .none) return;
    const e: Index.Entry = .{ .compressed = at, .uncompressed = s.total };
    switch (s.gather.add(e)) {
        .new => if (s.count < s.entries.len) {
            s.entries[s.count] = e;
            s.count += 1;
        },
        .moved => if (s.count > 0 and s.entries[s.count - 1].uncompressed == e.uncompressed) {
            s.entries[s.count - 1] = e;
        },
        .dropped => {},
    }
}

fn drain(s: *Compress, out: []u8) usize {
    var op: usize = 0;
    while (true) {
        const n = @min(out.len - op, s.pending_end - s.pending);
        @memcpy(out[op..][0..n], s.output[s.pending..][0..n]);
        s.pending += n;
        op += n;
        if (s.pending != s.pending_end) return op;
        if (s.zeros > 0) {
            const z = @min(out.len - op, s.zeros);
            @memset(out[op..][0..z], 0);
            s.zeros -= z;
            op += z;
            if (s.zeros > 0) return op;
        }
        // The index after the padding, whose chunk may hold no zeros.
        s.pending, s.pending_end = s.after;
        s.after = .{ 0, 0 };
        if (s.pending == s.pending_end) {
            s.pending = 0;
            s.pending_end = 0;
            return op;
        }
    }
}

/// What the writer gives the padding's zeros from. A single byte repeated
/// reaches a file in far smaller writes: std gives the system 64 bytes to a
/// vector of it, and on Windows the byte alone.
const zero_page: [4096]u8 = @splat(0);

/// What is written and not yet out, given to `output` from where it lies:
/// a chunk or the index in one slice, the padding's zeros as a page
/// repeated.
fn handOn(s: *Compress, output: *Io.Writer) Io.Writer.Error!bool {
    var any = false;
    while (s.pending != s.pending_end or s.zeros > 0) {
        any = true;
        if (s.pending != s.pending_end) {
            s.pending += try output.write(s.output[s.pending..s.pending_end]);
        } else {
            const pages = s.zeros / zero_page.len;
            s.zeros -= if (pages != 0) try output.writeSplat(&.{&zero_page}, pages) else try output.write(zero_page[0..s.zeros]);
        }
        // Once a part is out, what follows it is pending.
        _ = s.drain(&.{});
    }
    return any;
}

/// A `std.Io.Writer` that compresses into `output`; `finish` ends the
/// stream, `flush` ends the block staged.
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
