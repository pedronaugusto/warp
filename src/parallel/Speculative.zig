//! Searches and marker decodes happen before the predecessor's history is
//! known. Only the coordinator may accept a candidate, at an exact boundary
//! reached from the real stream header. No index or checksum guess establishes it.
const Speculative = @This();
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const engine = @import("../inflate.zig");
const marked = @import("../marked.zig");
const unwrap = @import("../unwrap.zig");
const Native = @import("../Decompressor.zig");

workers: []Worker,
options: Options,

pub const Statistics = struct {
    searched_bits: usize = 0,
    decoded_bytes: usize = 0,
    salvaged_blocks: usize = 0,
    candidates: usize = 0,
    rejected: usize = 0,
    speculative_bytes: usize = 0,
    serial_bytes: usize = 0,
    chunks: usize = 0,
    limited: usize = 0,
};

pub const Options = struct {
    /// Maximum decoded bytes retained per worker, in two-byte marker form.
    chunk_len: aegis.units.Bytes(u32) = .literal("4MiB"),
    /// Compressed bytes per search partition. Large ratios may need a
    /// larger chunk_len or smaller search_len; exhausted jobs fall back.
    search_len: aegis.units.Bytes(u32) = .literal("256KiB"),
    /// Work on false candidates is bounded by this multiple of chunk_len,
    /// in bytes decoded, each block counting for 256 more.
    work_limit: u8 = 4,
    /// Maximum block descriptors per worker, including empty blocks.
    max_blocks: u16 = 1024,
    statistics: ?*Statistics = null,

    /// The lengths, as the decoder's are kept.
    fn chunkLen(o: Options) usize {
        return o.chunk_len.raw();
    }
    fn searchLen(o: Options) usize {
        return o.search_len.raw();
    }
};

/// A block's header and tables, in bytes decoded: what a block costs
/// however little it decodes to.
const block_work = 256;

const Candidate = struct { count: usize };
const Block = struct {
    start: usize,
    end: usize,
    token: usize,
    len: usize,
    final: bool,
    required: usize,
    max_distance: u32,
};

const Worker = struct {
    group: Io.Group = .init,
    tokens: []u16,
    blocks: []Block,
    input: []const u8 = &.{},
    from: usize = 0,
    until: usize = 0,
    candidate: ?Candidate = null,
    stats: Statistics = .{},
    fixed_first: bool = false,
    canceled: bool = false,
};

/// The workers' records and each worker's tokens and blocks, as parts of one
/// block (`aegis.parts`), which the parallel decompressor nests in its own.
pub const Parts = struct { workers: []align(64) Worker, buffers: aegis.parts.Repeat(WorkerParts) };
const WorkerParts = struct { tokens: []align(64) u16, blocks: []align(64) Block };
const Memory = aegis.parts.Block(Parts);

/// The parts for `concurrency` workers.
pub fn counts(concurrency: u16, options: Options) aegis.parts.Counts(Parts) {
    aegis.assert.invariant(concurrency > 0, "concurrency > 0");
    aegis.assert.invariant(options.chunkLen() > 0, "options.chunkLen() > 0");
    aegis.assert.invariant(options.searchLen() > 0, "options.searchLen() > 0");
    aegis.assert.invariant(options.work_limit > 0, "options.work_limit > 0");
    aegis.assert.invariant(options.max_blocks > 0, "options.max_blocks > 0");
    return .{ .workers = concurrency, .buffers = .{ .len = concurrency, .each = .{ .tokens = options.chunkLen(), .blocks = options.max_blocks } } };
}

pub fn memory(concurrency: u16, options: Options) usize {
    return (Memory.plan(counts(concurrency, options)).size() catch return std.math.maxInt(usize)).raw();
}

/// Refused when `buffer` is shorter than `memory(concurrency, options)`.
pub fn initBuffer(buffer: []align(64) u8, concurrency: u16, options: Options) error{BufferTooSmall}!Speculative {
    return fromParts((try Memory.plan(counts(concurrency, options)).fit(buffer)).parts(), options);
}

/// The workers over their parts, placed for `counts(concurrency, options)`.
pub fn fromParts(p: Parts, options: Options) Speculative {
    for (p.workers, 0..) |*w, i| {
        const b = p.buffers.at(i);
        w.* = .{ .tokens = b.tokens, .blocks = b.blocks };
    }
    return .{ .workers = p.workers, .options = options };
}

pub fn inflate(p: *Speculative, io: Io, input: []const u8, output: []u8, options: Native.Options) (Native.InflateError || Io.Cancelable)!Native.Result {
    if (p.options.statistics) |stats| stats.* = .{};
    // Partial requests and small inputs retain the native decoder's exact
    // progress and diagnostics without launching speculative work.
    if (options.partial or input.len <= p.options.searchLen() or input.len > std.math.maxInt(usize) / 8) {
        var native: Native = .init;
        const result = try native.inflate(input, output, options);
        try io.checkCancel();
        if (p.options.statistics) |stats| stats.serial_bytes = result.out_len;
        return result;
    }
    var tables: engine.Tables = .{};
    var state: unwrap.State = .{};
    var stream: engine.Stream = .{ .in = input, .ip = 0, .out = output, .op = 0, .start = 0, .diagnostic = options.diagnostic };
    const machine: unwrap.Options = .{ .accept = options.accept, .dictionary = options.dictionary, .members = options.members };
    // Decode the first real block, then favor its coding kind during
    // discovery. This is the required prefix, not an index pass.
    const first_done = try advance(&tables, &state, &stream, machine);
    if (p.options.statistics) |stats| stats.serial_bytes += stream.op;
    if (first_done) {
        try io.checkCancel();
        return finish(&stream);
    }
    var next: usize = p.options.searchLen();
    for (p.workers) |*w| {
        w.fixed_first = state.engine.fixed;
        p.submit(io, w, input, &next);
    }
    defer for (p.workers) |*w| w.group.cancel(io);
    var slot: usize = 0;
    var active = @min(p.workers.len, (input.len - 1) / p.options.searchLen());
    while (true) {
        try io.checkCancel();
        const bit: usize = @intCast(stream.bitOffset());
        if (active > 0 and state.phase == .body and state.engine.phase == .header) {
            const w = &p.workers[slot];
            if (bit >= w.from) {
                try w.group.await(io);
                if (w.canceled) return error.Canceled;
                if (w.candidate) |candidate| {
                    var first: usize = 0;
                    while (first < candidate.count and w.blocks[first].start < bit) : (first += 1) {}
                    if (first < candidate.count and w.blocks[first].start > bit) {
                        // A true predecessor may reach a later boundary in
                        // this candidate after its false prefix is discarded.
                        const before = stream.op;
                        const ended = try advance(&tables, &state, &stream, machine);
                        if (p.options.statistics) |stats| stats.serial_bytes +|= stream.op -| before;
                        if (ended) return finish(&stream);
                        continue;
                    }
                    if (first < candidate.count) {
                        if (first > 0) w.stats.salvaged_blocks += candidate.count - first;
                        for (w.blocks[first..candidate.count]) |block| {
                            // The stream writes forward inside its output; a
                            // worker's blocks lie inside its tokens.
                            aegis.assert.invariant(stream.start <= stream.op, "stream.start <= stream.op");
                            aegis.assert.invariant(stream.op <= output.len, "stream.op <= output.len");
                            aegis.assert.invariant(block.token <= w.tokens.len, "block.token <= w.tokens.len");
                            aegis.assert.invariant(block.len <= w.tokens.len - block.token, "block.len <= w.tokens.len - block.token");
                            if (block.required > stream.op - stream.start + stream.history.len() or
                                block.max_distance > stream.window or block.len > output.len - stream.op) break;
                            resolve(w.tokens[block.token..][0..block.len], &stream, block.required);
                            state.checked = stream.op - block.len;
                            state.sum(&stream);
                            setBit(&stream, block.end);
                            state.engine = .{ .phase = if (block.final) .done else .header, .final = block.final };
                            w.stats.speculative_bytes += block.len;
                        }
                        if (w.stats.speculative_bytes > 0) w.stats.chunks += 1;
                    } else w.stats.rejected += 1;
                }
                p.collect(w);
                p.submit(io, w, input, &next);
                if (w.input.len == 0) active -= 1;
                slot = (slot + 1) % p.workers.len;
                continue;
            }
        }
        const before = stream.op;
        const ended = try advance(&tables, &state, &stream, machine);
        if (p.options.statistics) |stats| stats.serial_bytes +|= stream.op -| before;
        if (ended) return finish(&stream);
    }
}

fn advance(t: *engine.Tables, state: *unwrap.State, s: *engine.Stream, options: unwrap.Options) Native.InflateError!bool {
    switch (try unwrap.run(t, state, s, engine.no_more, options)) {
        .done => return true,
        .output_full => aegis.assert.never("inflate hands a partial request to the native decoder before this stream is made, so it is not partial, and its full output is OutputTooSmall"),
        .block_end => return false,
        .member_end => {
            s.need(engine.no_more, 8);
            return s.bitsleft < 8 * (s.virtual + 1);
        },
    }
}

fn finish(s: *const engine.Stream) Native.Result {
    return .{ .in_len = s.consumed(), .out_len = s.op, .finished = true };
}

fn setBit(s: *engine.Stream, bit: usize) void {
    s.ip = bit / 8;
    s.bitbuf = 0;
    s.bitsleft = 0;
    s.virtual = 0;
    if (bit % 8 != 0) {
        s.bitbuf = s.in[s.ip] >> @as(u3, @intCast(bit % 8)); // bit is a decoded block's end inside in, so ip = bit / 8 is the byte holding its 1-7 pending bits

        s.bitsleft = @intCast(8 - bit % 8); // safe: 1-7 pending bits
        s.ip += 1;
    }
}

fn resolve(tokens: []const u16, s: *engine.Stream, required: usize) void {
    // Both literal bytes and history markers index the same byte table.
    // Mixed vectors therefore need no unpredictable branch per element.
    var values: [256 + engine.max_distance]u8 = undefined;
    const history = values[256..];
    // The caller found room for the tokens after `op`, which is past `start`.
    aegis.assert.invariant(s.start <= s.op, "s.start <= s.op");
    aegis.assert.invariant(s.op <= s.out.len, "s.op <= s.out.len");
    aegis.assert.invariant(tokens.len <= s.out.len - s.op, "tokens.len <= s.out.len - s.op");
    const n = @min(engine.max_distance, s.op - s.start);
    const dict = @min(engine.max_distance - n, s.history.len());
    if (required > 0) {
        for (values[0..256], 0..) |*value, i| value.* = @intCast(i); // safe: identity entries are bytes
        if (dict > 0) s.history.copyOut(dict, history[engine.max_distance - n - dict ..][0..dict]);
        @memcpy(history[engine.max_distance - n ..], s.out[s.op - n .. s.op]);
    }
    const out = s.out[s.op..][0..tokens.len];
    var at: usize = 0;
    while (tokens.len - at >= 16) : (at += 16) {
        const symbols: @Vector(16, u16) = tokens[at..][0..16].*;
        if (required == 0 or !@reduce(.Or, symbols >= @as(@Vector(16, u16), @splat(256)))) {
            out[at..][0..16].* = @as(@Vector(16, u8), @truncate(symbols)); // safe: this vector has only byte symbols
        } else for (tokens[at..][0..16], out[at..][0..16]) |token, *byte| byte.* = values[token];
    }
    for (tokens[at..], out[at..]) |token, *byte| byte.* = if (required == 0) @truncate(token) else values[token]; // safe: no markers exist when no history is required
    s.op += tokens.len;
}

fn submit(p: *Speculative, io: Io, w: *Worker, input: []const u8, next: *usize) void {
    w.candidate = null;
    w.canceled = false;
    w.stats = .{};
    if (next.* >= input.len) {
        w.input = &.{};
        return;
    }
    w.input = input;
    w.from = next.* * 8;
    next.* += @min(p.options.searchLen(), input.len - next.*);
    w.until = next.* * 8;
    w.group.async(io, search, .{ w, io, p.options });
}

fn collect(p: *Speculative, w: *const Worker) void {
    if (p.options.statistics) |s| {
        s.searched_bits += w.stats.searched_bits;
        s.decoded_bytes += w.stats.decoded_bytes;
        s.salvaged_blocks += w.stats.salvaged_blocks;
        s.candidates += w.stats.candidates;
        s.rejected += w.stats.rejected;
        s.speculative_bytes += w.stats.speculative_bytes;
        s.chunks += w.stats.chunks;
        s.limited += w.stats.limited;
    }
}

fn search(w: *Worker, io: Io, options: Options) void {
    searchInner(w, io, options) catch {
        // An async job may run inline and consume its caller's request.
        // Keep that result until the coordinator joins this job.
        w.canceled = true;
        io.recancel();
    };
}

fn searchInner(w: *Worker, io: Io, options: Options) Io.Cancelable!void {
    var budget: usize = options.chunkLen() *| options.work_limit;
    for ([_]bool{ w.fixed_first, !w.fixed_first }) |fixed| {
        var bit = w.from;
        while (bit < w.until and budget > 0) : (bit += 1) {
            if (bit & 4095 == 0) try io.checkCancel();
            w.stats.searched_bits += 1;
            if (!marked.plausible(w.input, bit, fixed)) continue;
            w.stats.candidates += 1;
            var decoder = marked.Decoder.init(w.input, bit, w.tokens);
            var count: usize = 0;
            var written: usize = 0;
            while (count < w.blocks.len) {
                const begin: usize = @intCast(decoder.stream.bitOffset());
                const status = decoder.block(io) catch |err| {
                    if (err == error.Canceled) return error.Canceled;
                    if (err == error.OutputTooSmall) w.stats.limited += 1;
                    written += decoder.written;
                    break;
                };
                const end: usize = @intCast(decoder.stream.bitOffset());
                w.blocks[count] = .{ .start = begin, .end = end, .token = written, .len = decoder.written, .final = status == .done, .required = decoder.required, .max_distance = decoder.max_distance };
                written += decoder.written;
                decoder.written = 0;
                count += 1;
                if (end >= w.until or status == .done) {
                    if (status == .done and end < w.until and w.until < w.input.len * 8) break;
                    w.candidate = .{ .count = count };
                    w.stats.decoded_bytes += written;
                    return;
                }
                // Each block has its own symbolic predecessor window. That
                // lets a validated suffix survive a falsely decoded prefix.
                aegis.assert.invariant(written <= w.tokens.len, "written <= w.tokens.len");
                decoder.tokens = w.tokens[written..];
                decoder.written = 0;
                decoder.required = 0;
                decoder.max_distance = 0;
            }
            w.stats.decoded_bytes += written;
            if (count == w.blocks.len) w.stats.limited += 1;
            budget -|= written +| count *| block_work +| 1;
            w.stats.rejected += 1;
        }
    }
    if (budget == 0) w.stats.limited += 1;
}
