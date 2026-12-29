//! The zlib stream ABI. A stream owns one allocation through the caller's
//! callbacks; all subsequent encode and decode calls use that memory.
const std = @import("std");
const aegis = @import("aegis");
const Deflate = @import("stream/Deflate.zig");
const Inflate = @import("stream/Inflate.zig");
const Compressor = @import("Compressor.zig");
const checksum = @import("checksum.zig");
const container = @import("container.zig");
const Diagnostic = @import("Diagnostic.zig");
const gzip = @import("gzip.zig");
const crc = @import("checksum/crc.zig");
const huffman = @import("huffman/decode.zig");
const bits_ = @import("bits.zig");

pub const Stream = extern struct {
    next_in: [*c]const u8 = null,
    avail_in: c_uint = 0,
    total_in: c_ulong = 0,
    next_out: [*c]u8 = null,
    avail_out: c_uint = 0,
    total_out: c_ulong = 0,
    msg: [*c]const u8 = null,
    state: ?*anyopaque = null,
    zalloc: ?*const fn (?*anyopaque, c_uint, c_uint) callconv(.c) ?*anyopaque = null,
    zfree: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    @"opaque": ?*anyopaque = null,
    data_type: c_int = 2,
    adler: c_ulong = 1,
    reserved: c_ulong = 0,
};

const ok = 0;
const stream_end = 1;
const need_dict = 2;
const stream_error = -2;
const data_error = -3;
const mem_error = -4;
const buf_error = -5;
const version_error = -6;
const signature: u64 = 0x574152505354524d;

const State = struct {
    magic: u64 = signature,
    original: [*]u8,
    allocation_len: usize,
    free: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void,
    @"opaque": ?*anyopaque,
    direction: enum { encode, decode, back },
    encoder: Deflate = undefined,
    decoder: Inflate = undefined,
    window: [32768]u8 = undefined,
    dictionary: [32768]u8 = undefined,
    diagnostic: Diagnostic = .{},
    header: [6]u8 = undefined,
    header_len: usize = 0,
    header_ready: bool = false,
    dictionary_id: ?u32 = null,
    accept: container.Accept = .zlib,
    /// The encoder's tables, after State in the same allocation.
    engine: []align(64) u8 = &.{},
    /// The caller's gzip header, to write or to fill. It is the caller's again once it is
    /// written whole (until a reset has it written again) or `done` is set, and is not read or
    /// written after.
    gzip_header: ?*Header = null,
    header_at: usize = 0,
    header_check: u32 = 0,
    header_length: usize = 0,
    name_length: usize = 0,
    comment_length: usize = 0,
    /// The rank of the strongest flush ended since input was last taken; 0 for none.
    flushed: u3 = 0,
    gzip_fields: gzip.Fields = .{},
    sync_match: u3 = 0,
    syncing: bool = false,
    /// `inflateBack`'s output on its way to the caller: the window it gave.
    back: []u8 = &.{},
};

fn state(z: *Stream, direction: @TypeOf(@as(State, undefined).direction)) ?*State {
    const pointer = z.state orelse return null;
    const s: *State = @ptrCast(@alignCast(pointer)); // the C caller's opaque state, which only initialization assigns; its magic is checked next
    if (s.magic != signature or s.direction != direction) return null;
    return s;
}

fn create(z: *Stream, bytes: usize) ?*State {
    if ((z.zalloc == null) != (z.zfree == null)) return null;
    const n = std.mem.alignForward(usize, @sizeOf(State), 64) + bytes + 63;
    if (n > std.math.maxInt(c_uint)) return null;
    const original: [*]u8 = if (z.zalloc) |allocate|
        @ptrCast(allocate(z.@"opaque", 1, @intCast(n)) orelse return null) // zlib's contract: zalloc returns at least n writable bytes or null
    else
        std.heap.page_allocator.rawAlloc(n, .@"64", @returnAddress()) orelse return null;
    // the aligned address and State's size lie within the allocation (63 bytes reserved for the offset)
    const aligned: [*]align(64) u8 = @alignCast(original + (std.mem.alignPointerOffset(original, 64) orelse return null));
    const s: *State = @ptrCast(aligned);
    const engine: [*]align(64) u8 = @alignCast(aligned + std.mem.alignForward(usize, @sizeOf(State), 64)); // n reserves `bytes` after State's padded size, past the aligned address
    s.* = .{ .original = original, .allocation_len = n, .free = z.zfree, .@"opaque" = z.@"opaque", .direction = .encode, .engine = engine[0..bytes] };
    z.state = s;
    z.total_in = 0;
    z.total_out = 0;
    z.msg = null;
    z.data_type = 2;
    z.adler = 1;
    return s;
}

fn destroy(z: *Stream, s: *State) void {
    const original = s.original;
    const n = s.allocation_len;
    const release = s.free;
    const userdata = s.@"opaque";
    s.magic = 0;
    z.state = null;
    if (release) |free| free(userdata, original) else std.heap.page_allocator.rawFree(original[0..n], .@"64", @returnAddress());
}

fn compatible(version: [*c]const u8, size: c_int) bool {
    return version != null and version[0] == '1' and size == @sizeOf(Stream);
}

fn strategy(value: c_int) ?Deflate.Strategy {
    return switch (value) {
        0 => .default,
        1 => .filtered,
        2 => .huffman_only,
        3 => .rle,
        4 => .fixed,
        else => null,
    };
}

fn level(value: c_int) ?u4 {
    if (value == -1) return 6;
    if (value < 0 or value > 9) return null;
    return @intCast(value);
}

/// The caller's input, as zlib's contract gives it: `avail_in` bytes at `next_in`.
fn input(z: *const Stream) []const u8 {
    return if (z.avail_in == 0) &.{} else z.next_in[0..z.avail_in]; // zlib's contract: next_in holds avail_in readable bytes
}

/// The caller's output, as zlib's contract gives it: `avail_out` bytes at `next_out`, none
/// where it is null.
fn output(z: *const Stream) []u8 {
    return if (z.next_out == null) &.{} else z.next_out[0..z.avail_out]; // zlib's contract: next_out holds avail_out writable bytes
}

/// Moves the stream past what a step took from `input(z)` and wrote to `output(z)`.
fn advance(z: *Stream, in_len: usize, out_len: usize) void {
    // A step takes and writes inside the slices it was given.
    aegis.assert.invariant(in_len <= z.avail_in, "in_len <= z.avail_in");
    z.avail_in -= @intCast(in_len);
    aegis.assert.invariant(out_len <= z.avail_out, "out_len <= z.avail_out");
    z.avail_out -= @intCast(out_len);
    if (in_len != 0) z.next_in += in_len;
    if (out_len != 0) z.next_out += out_len;
    // The totals wrap as zlib's uLong does: they are reported, never read back to index.
    z.total_in +%= @truncate(in_len);
    z.total_out +%= @truncate(out_len);
}

pub export fn zlibVersion() [*:0]const u8 {
    return "1.3.1";
}

pub fn deflateInit(z: ?*Stream, value: c_int, version: [*c]const u8, size: c_int) callconv(.c) c_int {
    return deflateInit2(z, value, 8, 15, 8, 0, version, size);
}

pub fn deflateInit2(stream: ?*Stream, value: c_int, method: c_int, window_bits: c_int, mem_level: c_int, strategy_value: c_int, version: [*c]const u8, size: c_int) callconv(.c) c_int {
    const z = stream orelse return stream_error;
    if (!compatible(version, size)) return version_error;
    const lv = level(value) orelse return stream_error;
    const st = strategy(strategy_value) orelse return stream_error;
    if (window_bits < -15 or window_bits > 31) return stream_error;
    const kind: container.Container = if (window_bits < 0) .raw else if (window_bits > 15) .gzip else .zlib;
    var bits = if (window_bits < 0) -window_bits else if (kind == .gzip) window_bits - 16 else window_bits;
    if (method != 8 or bits < 8 or bits > 15 or mem_level < 1 or mem_level > 9 or (bits == 8 and kind != .zlib)) return stream_error;
    if (bits == 8) bits = 9;
    const options: Deflate.Options = .{ .level = lv, .strategy = st, .container = kind, .window_bits = @intCast(bits), .hash_bits = @intCast(mem_level + 7) };
    const s = create(z, Deflate.memory(options)) orelse return mem_error;
    s.encoder = Deflate.initBuffer(s.engine, options) catch {
        destroy(z, s);
        return mem_error;
    };
    z.adler = if (kind == .gzip) 0 else 1;
    return ok;
}

/// The flush zlib's value asks for: null for Z_NO_FLUSH, and for Z_FINISH, which ends the stream.
fn flushOf(value: c_int) ?Deflate.Flush {
    return switch (value) {
        1 => .partial,
        2 => .sync,
        3 => .full,
        5 => .block,
        else => null,
    };
}

/// Flushes in zlib's order, each doing what the ones before it do.
fn rank(mode: Deflate.Flush) u3 {
    return switch (mode) {
        .block => 1,
        .partial => 2,
        .sync => 3,
        .full => 4,
    };
}

/// Flushes as `mode` says, as far as the output has room; whether the flush ended.
fn flushEncoder(z: *Stream, s: *State, mode: Deflate.Flush) bool {
    const drained = s.encoder.flush(mode, output(z));
    advance(z, 0, drained.out_len);
    // As in zlib, a flush that ends just as the output fills does not count: its caller asks
    // again, to learn whether more is to come, and is answered with Z_OK.
    if (drained.done and z.avail_out != 0) s.flushed = @max(s.flushed, rank(mode));
    return drained.done;
}

/// Ends the flush an earlier call began and had no output left for, as that call asked, before
/// anything else is done; whether none is left. A finish under way is not one: only the
/// calls that ask for it go on with it (`finishing`).
fn settle(z: *Stream, s: *State) bool {
    const closing = s.encoder.closing orelse return true;
    return flushEncoder(z, s, switch (closing.mode) {
        .partial => .partial,
        .sync => .sync,
        .full => .full,
        .block => .block,
        .finish => return true,
    });
}

/// Whether the stream's end is under way: nothing but Z_FINISH may follow.
fn finishing(s: *const State) bool {
    const closing = s.encoder.closing orelse return s.encoder.finished;
    return closing.mode == .finish;
}

pub export fn deflate(stream: ?*Stream, flush: c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    if (flush < 0 or flush > 5 or z.next_out == null or (z.avail_in != 0 and z.next_in == null)) return stream_error;
    if (finishing(s) and flush != 4) return stream_error;
    if (z.avail_out == 0) return buf_error;
    if (s.encoder.finished) return stream_end;
    const before_in = z.total_in;
    const before_out = z.total_out;
    if (s.header_at < s.header_length) if (s.gzip_header) |header| {
        // Its fields may have changed since it was given, until its first byte is written.
        if (s.header_at == 0 and !measureHeader(s, header)) return stream_error;
        const n = emitHeader(s, header, output(z));
        advance(z, 0, n);
        if (s.header_at < s.header_length or z.avail_out == 0) return ok;
    };
    if (!settle(z, s)) return ok;
    if (s.encoder.closing == null) {
        const step = s.encoder.write(input(z), output(z));
        advance(z, step.in_len, step.out_len);
        if (step.in_len != 0) s.flushed = 0;
    }
    if (z.avail_in == 0 and z.avail_out != 0) {
        if (flush == 4) {
            const drained = s.encoder.finish(output(z));
            advance(z, 0, drained.out_len);
            z.adler = s.encoder.check;
            if (drained.done) return stream_end;
        } else if (flushOf(flush)) |mode| {
            // Only what the last flush did not already do since input was taken.
            if (rank(mode) > s.flushed) _ = flushEncoder(z, s, mode);
        }
    }
    z.adler = s.encoder.check;
    return if (z.total_in == before_in and z.total_out == before_out) buf_error else ok;
}

pub export fn deflateEnd(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    const incomplete = !s.encoder.finished and z.total_in != 0;
    s.encoder.deinit();
    destroy(z, s);
    return if (incomplete) data_error else ok;
}

pub export fn deflateReset(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    return resetDeflate(z, s, false);
}

pub export fn deflateResetKeep(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    return resetDeflate(z, s, true);
}

fn resetDeflate(z: *Stream, s: *State, keep: bool) c_int {
    const n = if (keep) @min(s.encoder.filled, s.dictionary.len) else 0;
    if (n != 0) @memcpy(s.dictionary[0..n], s.encoder.window[s.encoder.filled - n .. s.encoder.filled]);
    s.encoder.options.dictionary = s.dictionary[0..n];
    s.encoder.reset(if (keep) .history else .nothing);
    s.flushed = 0;
    // ResetKeep starts a new checksum while preserving the LZ history.
    if (n != 0 and s.encoder.options.container == .zlib) std.mem.writeInt(u32, s.encoder.pending[2..6], 1, .big);
    if (s.gzip_header != null) {
        s.encoder.pending_start = 0;
        s.encoder.pending_end = 0;
        s.header_at = 0;
        s.header_check = 0;
    }
    z.total_in = 0;
    z.total_out = 0;
    z.msg = null;
    z.data_type = 2;
    z.adler = s.encoder.check;
    return ok;
}

pub export fn deflateParams(stream: ?*Stream, value: c_int, strategy_value: c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    const lv = level(value) orelse return stream_error;
    const st = strategy(strategy_value) orelse return stream_error;
    if (finishing(s)) return stream_error;
    // With no room to end the block in, the parameters stay what they were, and the block
    // ends when a later call gives the output room.
    const no_room: c_int = if (z.next_out == null) stream_error else buf_error;
    if (!settle(z, s)) return no_room;
    // With no byte taken since the last block there is none to end: they change, and nothing
    // is written, whatever the output.
    if (s.encoder.engine.b.start == @as(isize, @intCast(s.encoder.filled))) {
        _ = s.encoder.setLevel(lv, st, &.{});
        return ok;
    }
    const drained = s.encoder.setLevel(lv, st, output(z));
    advance(z, 0, drained.out_len);
    if (!drained.done) {
        s.encoder.change = null;
        return no_room;
    }
    return ok;
}

/// zlib's bounds, on the search the level has. There the search at the next position is
/// always shortened, so `good_length` changes nothing.
pub export fn deflateTune(stream: ?*Stream, good_length: c_int, max_lazy: c_int, nice_length: c_int, max_chain: c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    _ = good_length;
    // No match is longer, and no chain either: a bound past them is none.
    s.encoder.engine.tune(tuned(max_chain, 32768), tuned(nice_length, 258), tuned(max_lazy, 259));
    return ok;
}

/// A bound a C caller gives, as zlib's unsigned fields hold it, `most` at most.
fn tuned(value: c_int, most: u32) u32 {
    return @intCast(@min(@as(c_uint, @bitCast(value)), most));
}

/// The low `n` (1 to 16) bits of `value`.
fn low(value: c_int, n: u5) u16 {
    const all: u16 = @truncate(@as(c_uint, @bitCast(value)));
    return all & (@as(u16, std.math.maxInt(u16)) >> @intCast(16 - n));
}

pub export fn deflatePrime(stream: ?*Stream, count: c_int, value: c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    if (count < 0 or count > 16) return buf_error;
    // A flush or the finish that had no room for all of its output has bits to write first.
    if (s.encoder.closing != null) return buf_error;
    if (count == 0) return ok;
    const e = &s.encoder;
    var w: bits_.Writer = .{ .out = e.pending, .at = e.pending_end, .bitbuf = e.bitbuf, .count = e.bitcount };
    const n: u5 = @intCast(count);
    w.add(low(value, n), n);
    w.flush();
    if (w.overflow) return buf_error;
    e.pending_end = w.at;
    e.bitbuf = w.bitbuf;
    e.bitcount = w.count;
    return ok;
}

/// Whether a dictionary may be given now: before anything was taken or written, and to a raw
/// stream also between two blocks, all input in the blocks before.
fn takesDictionary(z: *const Stream, s: *const State) bool {
    if (s.encoder.options.container == .gzip) return false;
    if (z.total_in == 0 and z.total_out == 0) return true;
    return s.encoder.options.container == .raw and !finishing(s) and s.encoder.closing == null and
        s.encoder.engine.b.start == @as(isize, @intCast(s.encoder.filled));
}

pub export fn deflateSetDictionary(stream: ?*Stream, dictionary: [*c]const u8, len: c_uint) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    if ((dictionary == null and len != 0) or !takesDictionary(z, s)) return stream_error;
    const bytes = if (len == 0) &.{} else dictionary[0..len];
    const n = @min(bytes.len, s.dictionary.len);
    @memcpy(s.dictionary[0..n], bytes[bytes.len - n ..]);
    const e = &s.encoder;
    e.options.dictionary = s.dictionary[0..n];
    // The stream starts over its dictionary with the search bounds it was given, and a raw one
    // behind what was written before it and not handed out.
    const search = e.engine.level;
    const primed: bits_.Writer = .{ .out = e.pending, .at = e.pending_end, .bitbuf = e.bitbuf, .count = e.bitcount };
    const handed_out = e.pending_start;
    e.reset(.nothing);
    e.engine.level = search;
    if (e.options.container == .raw) {
        e.pending_start = handed_out;
        e.pending_end = primed.at;
        e.bitbuf = primed.bitbuf;
        e.bitcount = primed.count;
        // No checksum names it: `adler` stays as it is.
        return ok;
    }
    const id = checksum.adler32(1, bytes);
    if (n != 0) std.mem.writeInt(u32, e.pending[2..6], id, .big);
    z.adler = id;
    return ok;
}

pub export fn deflateBound(stream: ?*Stream, len: c_ulong) c_ulong {
    const s = if (stream) |z| state(z, .encode) else null;
    // Without a stream to say, the smallest window's: the largest bound.
    const options: Deflate.Options = if (s) |known| known.encoder.options else .{ .window_bits = 9 };
    const frame: Compressor.Frame = .{ .container = options.container, .dictionary = options.dictionary, .gzip = options.gzip };
    const window: usize = @as(usize, 1) << options.window_bits;
    const short_blocks = len / @min(window, 5000) - len / 5000;
    // A block outgrows a window under 32 KiB, and is not stored once its first bytes are gone:
    // fixed codes then, nine bits a byte at most.
    const coded = if (options.window_bits < 15) len / 8 else 0;
    // What a header of the caller's adds past the encoder's own, with the fields it has now
    // where it is still to be written.
    const custom: usize = if (s) |known| added: {
        const header = known.gzip_header orelse break :added 0;
        if (known.header_at == 0) _ = measureHeader(known, header);
        break :added known.header_length -| gzip.headerLen(frame.gzip);
    } else 0;
    return reported(Compressor.bound(len, frame) +| 5 *| short_blocks +| coded +| custom);
}

/// A bound only reported, for the caller to size a buffer by: past what uLong holds, it is
/// uLong's largest, as no buffer that large can be.
fn reported(bound: usize) c_ulong {
    return std.math.cast(c_ulong, bound) orelse std.math.maxInt(c_ulong);
}

pub fn inflateInit(z: ?*Stream, version: [*c]const u8, size: c_int) callconv(.c) c_int {
    return inflateInit2(z, 15, version, size);
}

pub fn inflateInit2(stream: ?*Stream, window_bits: c_int, version: [*c]const u8, size: c_int) callconv(.c) c_int {
    const z = stream orelse return stream_error;
    if (!compatible(version, size)) return version_error;
    if (window_bits < -15 or window_bits > 47) return stream_error;
    const accept: container.Accept = if (window_bits < 0) .raw else if (window_bits >= 32) .gzip_or_zlib else if (window_bits >= 16) .gzip else .zlib;
    const n = if (window_bits >= 0 and window_bits & 15 == 0) 15 else if (window_bits < 0) -window_bits else window_bits & 15;
    if (n < 8 or n > 15 or window_bits > 47) return stream_error;
    const s = create(z, 0) orelse return mem_error;
    s.direction = .decode;
    s.accept = accept;
    s.header_ready = accept == .raw or accept == .gzip;
    s.decoder = Inflate.init(&s.window, .{ .accept = accept, .window_bits = @intCast(n), .members = .one, .diagnostic = &s.diagnostic }) catch return stream_error;
    z.adler = if (accept == .gzip) 0 else 1;
    return ok;
}

fn decodeHeader(z: *Stream, s: *State) c_int {
    if (s.dictionary_id != null) return need_dict;
    while (s.header_len < 2 and z.avail_in != 0) {
        s.header[s.header_len] = z.next_in[0];
        s.header_len += 1;
        advance(z, 1, 0);
    }
    if (s.header_len < 2) return ok;
    if (s.accept == .gzip_or_zlib and s.header[0] == 31 and s.header[1] == 139) {
        _ = s.decoder.decode(s.header[0..2], &.{}) catch return data_error;
        s.header_ready = true;
        return ok;
    }
    const cmf = s.header[0];
    const flg = s.header[1];
    if (cmf & 15 != 8 or cmf >> 4 > 7 or (cmf >> 4) + 8 > s.decoder.options.window_bits or (@as(u16, cmf) * 256 + flg) % 31 != 0) return data_error;
    if (flg & 32 != 0) {
        while (s.header_len < 6 and z.avail_in != 0) {
            s.header[s.header_len] = z.next_in[0];
            s.header_len += 1;
            advance(z, 1, 0);
        }
        if (s.header_len < 6) return ok;
        s.dictionary_id = std.mem.readInt(u32, s.header[2..6], .big);
        z.adler = s.dictionary_id.?;
        return need_dict;
    }
    _ = s.decoder.decode(s.header[0..2], &.{}) catch return data_error;
    s.header_ready = true;
    return ok;
}

pub export fn inflate(stream: ?*Stream, flush: c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    if (flush < 0 or flush > 6 or z.next_out == null or (z.avail_in != 0 and z.next_in == null)) return stream_error;
    const before_in = z.total_in;
    const before_out = z.total_out;
    s.decoder.stop = if (flush == 6) .trees else if (flush == 5) .block else .none;
    s.decoder.through = s.decoder.stop == .none;
    if (!s.header_ready) {
        const status = decodeHeader(z, s);
        if (status != ok) return status;
        if (!s.header_ready) return if (before_in == z.total_in) buf_error else ok;
        if (s.decoder.stop != .none and s.decoder.state.phase == .body and s.decoder.state.engine.phase == .header) {
            z.data_type = 128;
            return ok;
        }
    }
    while (true) {
        const step = s.decoder.decode(input(z), output(z)) catch |err| {
            advance(z, s.decoder.error_in_len, s.decoder.error_out_len);
            s.decoder.error_in_len = 0;
            s.decoder.error_out_len = 0;
            z.adler = s.decoder.state.check;
            z.msg = @errorName(err).ptr;
            return data_error;
        };
        advance(z, step.in_len, step.out_len);
        z.adler = s.decoder.state.check;
        updateHeader(s);
        // The bit buffer holds 64 bits at most.
        aegis.assert.invariant(s.decoder.bitsleft <= 64, "s.decoder.bitsleft <= 64");
        z.data_type = @as(c_int, @intCast(s.decoder.bitsleft));
        if (s.decoder.state.engine.final) z.data_type += 64;
        if (step.status == .block_end) {
            z.data_type += if (s.decoder.state.engine.phase == .header or s.decoder.state.engine.phase == .done) @as(c_int, 128) else if (flush == 6) @as(c_int, 256) else 0;
        }
        switch (step.status) {
            .done, .member_end => return stream_end,
            .block_end => if (flush == 5 or flush == 6) return ok,
            .output_full, .need_input => break,
        }
    }
    if (before_in == z.total_in and before_out == z.total_out) return buf_error;
    return if (flush == 4) buf_error else ok;
}

pub export fn inflatePrime(stream: ?*Stream, count: c_int, value: c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    if (count == 0) return ok;
    // An RFC 1950 header is read by the byte, not from the bits in hand.
    if (!s.header_ready) return stream_error;
    const d = &s.decoder;
    if (count < 0) {
        d.bitbuf = 0;
        d.bitsleft = 0;
        return ok;
    }
    if (count > 16 or d.bitsleft + @as(u32, @intCast(count)) > 32) return stream_error;
    const n: u5 = @intCast(count);
    d.bitbuf |= @as(u64, low(value, n)) << @intCast(d.bitsleft);
    d.bitsleft += n;
    return ok;
}

/// zlib's `in_func`: input at `buffer`, its length returned; 0 for none.
pub const InFunc = *const fn (context: ?*anyopaque, buffer: *[*c]const u8) callconv(.c) c_uint;
/// zlib's `out_func`: `len` bytes of output taken; not 0 where they are not.
pub const OutFunc = *const fn (context: ?*anyopaque, buffer: [*c]u8, len: c_uint) callconv(.c) c_int;

pub fn inflateBackInit(stream: ?*Stream, window_bits: c_int, window: [*c]u8, version: [*c]const u8, size: c_int) callconv(.c) c_int {
    if (!compatible(version, size)) return version_error;
    const z = stream orelse return stream_error;
    if (window == null or window_bits < 8 or window_bits > 15) return stream_error;
    const s = create(z, 0) orelse return mem_error;
    s.direction = .back;
    s.accept = .raw;
    s.decoder = Inflate.init(&s.window, .{ .accept = .raw, .window_bits = @intCast(window_bits), .members = .one, .diagnostic = &s.diagnostic }) catch
        aegis.assert.never("the window has 32 KiB, and the options are checked above");
    s.decoder.through = true;
    s.back = window[0..s.decoder.window.len]; // zlib's contract: window holds 2^window_bits writable bytes
    return ok;
}

/// One raw stream, its input asked of `in` once what `z` has of it is used, its output given to
/// `out` a window at a time and at the end.
pub export fn inflateBack(stream: ?*Stream, in: ?InFunc, in_context: ?*anyopaque, out: ?OutFunc, out_context: ?*anyopaque) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .back) orelse return stream_error;
    const ask = in orelse return stream_error;
    const give = out orelse return stream_error;
    z.msg = null;
    if (z.next_in == null) z.avail_in = 0;
    s.decoder.reset(.nothing);
    // The bytes of `back` not yet given.
    var held: usize = 0;
    while (true) {
        const step = s.decoder.decode(input(z), s.back[held..]) catch |err| {
            advance(z, s.decoder.error_in_len, 0);
            held += s.decoder.error_out_len;
            z.msg = @errorName(err).ptr;
            // The stream is refused, whatever becomes of what came before.
            if (held != 0) _ = give(out_context, s.back.ptr, @intCast(held));
            return data_error;
        };
        advance(z, step.in_len, 0);
        held += step.out_len;
        switch (step.status) {
            .done, .member_end => return if (held != 0 and give(out_context, s.back.ptr, @intCast(held)) != 0) buf_error else stream_end,
            .block_end => {},
            .output_full => {
                if (give(out_context, s.back.ptr, @intCast(held)) != 0) return buf_error;
                held = 0;
            },
            .need_input => {
                var next: [*c]const u8 = null;
                const n = ask(in_context, &next);
                if (n == 0 or next == null) {
                    if (held != 0) _ = give(out_context, s.back.ptr, @intCast(held));
                    // No input at all is how zlib tells this from an output refused.
                    z.next_in = null;
                    z.avail_in = 0;
                    return buf_error;
                }
                z.next_in = next;
                z.avail_in = n;
            },
        }
    }
}

pub export fn inflateBackEnd(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .back) orelse return stream_error;
    destroy(z, s);
    return ok;
}

pub export fn inflateSetDictionary(stream: ?*Stream, dictionary: [*c]const u8, len: c_uint) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    if (dictionary == null and len != 0) return stream_error;
    const bytes = if (len == 0) &.{} else dictionary[0..len];
    if (s.dictionary_id) |id| {
        if (checksum.adler32(1, bytes) != id) return data_error;
        s.decoder.state = .{ .phase = .body, .wrapper = .zlib, .check = 1, .verify = s.decoder.state.verify };
        s.decoder.in_total = s.header_len;
        s.header_ready = true;
        s.dictionary_id = null;
        // The stream's history is the dictionary it names.
        s.decoder.head = 0;
        s.decoder.filled = 0;
    } else if (s.accept != .raw) return stream_error;
    // Onto the end of what the window holds: a raw stream may have output there already.
    const window = s.decoder.window;
    const kept = bytes[bytes.len -| window.len..];
    const first = @min(kept.len, window.len - s.decoder.head);
    @memcpy(window[s.decoder.head..][0..first], kept[0..first]);
    @memcpy(window[0 .. kept.len - first], kept[first..]);
    s.decoder.head = (s.decoder.head + kept.len) & (window.len - 1);
    s.decoder.filled = @min(window.len, s.decoder.filled + kept.len);
    if (s.accept == .raw) s.decoder.keep_history = true;
    z.adler = 1;
    return ok;
}

pub export fn inflateReset(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    return resetInflate(z, s, false);
}

pub export fn inflateResetKeep(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    return resetInflate(z, s, true);
}

fn resetInflate(z: *Stream, s: *State, keep: bool) c_int {
    const verify = s.decoder.state.verify;
    s.decoder.reset(if (keep) .history else .nothing);
    s.decoder.state.verify = verify;
    s.syncing = false;
    s.sync_match = 0;
    s.gzip_header = null;
    s.decoder.options.gzip_fields = null;
    s.header_len = 0;
    s.header_ready = s.accept == .raw or s.accept == .gzip;
    s.dictionary_id = null;
    z.total_in = 0;
    z.total_out = 0;
    z.msg = null;
    z.adler = if (s.accept == .gzip) 0 else 1;
    return ok;
}

pub export fn inflateEnd(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    destroy(z, s);
    return ok;
}

pub export fn inflateSyncPoint(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    return @intFromBool(s.decoder.state.phase == .body and s.decoder.state.engine.phase == .stored_lengths and s.decoder.bitsleft == 0);
}

pub export fn inflateValidate(stream: ?*Stream, check: c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    s.decoder.state.verify = check != 0;
    return ok;
}

pub export fn inflateUndermine(stream: ?*Stream, subvert: c_int) c_int {
    const z = stream orelse return stream_error;
    _ = state(z, .decode) orelse return stream_error;
    _ = subvert;
    // The reference's default build never permits an invalid distance.
    return data_error;
}

pub export fn inflateMark(stream: ?*Stream) c_long {
    const z = stream orelse return -65536;
    const s = state(z, .decode) orelse return -65536;
    const engine = &s.decoder.state.engine;
    if (s.decoder.state.phase != .body or z.data_type & 256 != 0) return -65536;
    return switch (engine.phase) {
        .stored => -65536 + @as(c_long, engine.stored_left),
        .codes => if (engine.copy_left != 0)
            (@as(c_long, engine.copy_bits) << 16) + @as(c_long, @intCast(engine.copy_length - engine.copy_left))
        else
            0,
        else => -65536,
    };
}

fn tableUsed(table: []const u32, bits: u5) usize {
    if (bits == 0) return 0;
    const main = @as(usize, 1) << bits;
    var used = main;
    for (table[0..main]) |entry| if (entry & huffman.subtable_flag != 0 and entry & huffman.exceptional != 0 and entry & huffman.literal_flag == 0) {
        const sub_bits: std.math.Log2Int(usize) = @intCast(huffman.codeword(entry)); // safe: a subtable uses at most 15 bits
        used = @max(used, huffman.value(entry) + (@as(usize, 1) << sub_bits));
    };
    return used;
}

pub export fn inflateCodesUsed(stream: ?*Stream) c_ulong {
    const z = stream orelse return std.math.maxInt(c_ulong);
    const s = state(z, .decode) orelse return std.math.maxInt(c_ulong);
    const engine = &s.decoder.state.engine;
    if (engine.phase == .lengths) return @intCast(tableUsed(&s.decoder.tables.deflate.precode, engine.pre_bits));
    return @intCast(tableUsed(&s.decoder.tables.deflate.litlen, engine.lbits) + tableUsed(&s.decoder.tables.deflate.dist, engine.dbits));
}

fn syncByte(s: *State, byte: u8) void {
    if (byte == (if (s.sync_match < 2) @as(u8, 0) else 255)) s.sync_match += 1 else if (byte != 0) s.sync_match = 0 else s.sync_match = 4 - s.sync_match;
}

pub export fn inflateSync(stream: ?*Stream) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    if (z.avail_in != 0 and z.next_in == null) return stream_error;
    if (z.avail_in == 0 and s.decoder.bitsleft < 8) return buf_error;
    if (!s.syncing) {
        s.syncing = true;
        s.sync_match = 0;
        const discard: u3 = @truncate(s.decoder.bitsleft);
        s.decoder.bitbuf >>= discard;
        // The bits past the last whole byte, gone.
        s.decoder.bitsleft &= ~@as(u32, 7);
        while (s.decoder.bitsleft >= 8 and s.sync_match < 4) {
            syncByte(s, @truncate(s.decoder.bitbuf));
            s.decoder.bitbuf >>= 8;
            s.decoder.bitsleft -= 8;
        }
    }
    var taken: usize = 0;
    while (taken < z.avail_in and s.sync_match < 4) : (taken += 1) syncByte(s, z.next_in[taken]);
    advance(z, taken, 0);
    if (s.sync_match != 4) return data_error;
    const wrapper = if (s.header_ready) s.decoder.state.wrapper else .raw;
    s.decoder.reset(.nothing);
    s.decoder.state = .{ .phase = .body, .wrapper = wrapper, .verify = false };
    s.decoder.in_total = z.total_in;
    s.decoder.out_total = z.total_out;
    s.header_ready = true;
    s.syncing = false;
    z.msg = null;
    return ok;
}

pub fn getCrcTable() callconv(.c) [*]const u32 {
    return &crc.Crc(0xedb8_8320).tables[0];
}

/// zlib's gzip header layout; variable fields borrow the caller's buffers.
pub const Header = extern struct {
    text: c_int = 0,
    time: c_ulong = 0,
    xflags: c_int = 0,
    os: c_int = 255,
    extra: [*c]u8 = null,
    extra_len: c_uint = 0,
    extra_max: c_uint = 0,
    name: [*c]u8 = null,
    name_max: c_uint = 0,
    comment: [*c]u8 = null,
    comm_max: c_uint = 0,
    hcrc: c_int = 0,
    done: c_int = 0,
};

/// The length of the gzip header `h` describes, its fields' lengths given; null past what
/// memory holds.
fn headerLength(h: *const Header, extra_len: u16, name_length: usize, comment_length: usize) ?usize {
    const extra: usize = if (h.extra != null) 2 + @as(usize, extra_len) else 0;
    const header_crc: usize = if (h.hcrc != 0) 2 else 0;
    // A name and a comment are each terminated by a zero.
    const name: usize = if (h.name != null) name_length + 1 else 0;
    const comment: usize = if (h.comment != null) comment_length + 1 else 0;
    const fields = std.math.add(usize, name, comment) catch return null;
    return std.math.add(usize, 10 + extra + header_crc, fields) catch null;
}

/// The header's first ten bytes: magic, method, flags, time, extra flags and system.
fn headerFixed(s: *const State, h: *const Header) [10]u8 {
    const level_ = s.encoder.options.level;
    var fixed = [_]u8{ 31, 139, 8, 0, 0, 0, 0, 0, 0, @truncate(@as(c_uint, @bitCast(h.os))) };
    fixed[3] = @as(u8, @intFromBool(h.text != 0)) | (@as(u8, @intFromBool(h.hcrc != 0)) << 1) |
        (@as(u8, @intFromBool(h.extra != null)) << 2) | (@as(u8, @intFromBool(h.name != null)) << 3) | (@as(u8, @intFromBool(h.comment != null)) << 4);
    std.mem.writeInt(u32, fixed[4..8], @truncate(h.time), .little);
    fixed[8] = if (level_ >= 9) 2 else if (level_ == 1) 4 else 0;
    return fixed;
}

/// Writes what of the header `out` takes, after the `s.header_at` bytes written before; how
/// many it wrote. The header's CRC covers every byte before it.
fn emitHeader(s: *State, h: *const Header, out: []u8) usize {
    const fixed = headerFixed(s, h);
    var extra_len: [2]u8 = undefined;
    std.mem.writeInt(u16, &extra_len, @truncate(h.extra_len), .little);
    const none: []const u8 = &.{};
    // The header's fields in order, the name and comment with their terminating zeros.
    const fields = [_][]const u8{
        &fixed,
        if (h.extra != null) &extra_len else none,
        if (h.extra != null) h.extra[0..h.extra_len] else none, // zlib's contract: extra holds extra_len bytes

        if (h.name != null) h.name[0 .. s.name_length + 1] else none,
        if (h.comment != null) h.comment[0 .. s.comment_length + 1] else none,
    };
    var cursor: HeaderCursor = .{ .skip = s.header_at, .room = out };
    for (fields) |field| {
        if (!cursor.take(field, if (h.hcrc != 0) &s.header_check else null)) break;
    } else if (h.hcrc != 0) {
        var header_crc: [2]u8 = undefined;
        std.mem.writeInt(u16, &header_crc, @truncate(s.header_check), .little);
        _ = cursor.take(&header_crc, null);
    }
    const written = out.len - cursor.room.len;
    s.header_at += written;
    return written;
}

/// Where a header's emission is: the bytes of it written before still to skip, and what is
/// left of the output, cut as it fills.
const HeaderCursor = struct {
    skip: usize,
    room: []u8,

    /// Writes what of `field` the output takes, past what was written before, and adds it to
    /// `check` when given; whether the field is written whole.
    fn take(cursor: *HeaderCursor, field: []const u8, check: ?*u32) bool {
        if (cursor.skip >= field.len) {
            cursor.skip -= field.len;
            return true;
        }
        const left = field[cursor.skip..];
        cursor.skip = 0;
        const n = @min(cursor.room.len, left.len);
        @memcpy(cursor.room[0..n], left[0..n]);
        if (check) |sum| sum.* = checksum.crc32(sum.*, left[0..n]);
        cursor.room = cursor.room[n..];
        return n == left.len;
    }
};

/// Takes the lengths of `h` and its fields into `s`; whether a member can hold them.
fn measureHeader(s: *State, h: *const Header) bool {
    // `extra_len` says something only where `extra` is there.
    const extra_len: u16 = if (h.extra != null) std.math.cast(u16, h.extra_len) orelse return false else 0;
    const name_length = if (h.name != null) std.mem.span(h.name).len else 0;
    const comment_length = if (h.comment != null) std.mem.span(h.comment).len else 0;
    s.header_length = headerLength(h, extra_len, name_length, comment_length) orelse return false;
    s.name_length = name_length;
    s.comment_length = comment_length;
    return true;
}

pub export fn deflateSetHeader(stream: ?*Stream, header: ?*Header) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    const h = header orelse return stream_error;
    if (s.encoder.options.container != .gzip or z.total_in != 0 or z.total_out != 0) return stream_error;
    if (!measureHeader(s, h)) return stream_error;
    s.gzip_header = h;
    s.header_at = 0;
    s.header_check = 0;
    s.encoder.pending_start = 0;
    s.encoder.pending_end = 0;
    return ok;
}

pub export fn inflateGetHeader(stream: ?*Stream, header: ?*Header) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    const h = header orelse return stream_error;
    if (s.accept != .gzip and s.accept != .gzip_or_zlib) return stream_error;
    h.done = 0;
    s.gzip_header = h;
    s.gzip_fields = .{
        .extra_buffer = if (h.extra == null) &.{} else h.extra[0..h.extra_max],
        .name_buffer = if (h.name == null) &.{} else h.name[0..h.name_max],
        .comment_buffer = if (h.comment == null) &.{} else h.comment[0..h.comm_max],
    };
    s.decoder.options.gzip_fields = &s.gzip_fields;
    return ok;
}

fn updateHeader(s: *State) void {
    const h = s.gzip_header orelse return;
    if (s.decoder.state.phase == .detect or s.decoder.state.phase == .gzip_header) return;
    s.gzip_header = null;
    if (s.decoder.state.wrapper != .gzip) {
        h.done = -1;
        return;
    }
    const fields = s.gzip_fields.header;
    h.text = @intFromBool(fields.text);
    h.time = fields.mtime;
    h.xflags = fields.xfl orelse 0;
    h.os = fields.os;
    h.hcrc = @intFromBool(fields.header_crc);
    h.extra_len = s.decoder.state.header.extra_len;
    for ([_]struct { bytes: ?[]const u8, buffer: []u8 }{
        .{ .bytes = fields.name, .buffer = s.gzip_fields.name_buffer },
        .{ .bytes = fields.comment, .buffer = s.gzip_fields.comment_buffer },
    }) |field| if (field.bytes) |bytes| {
        if (bytes.len < field.buffer.len) field.buffer[bytes.len] = 0;
    };
    // A field the header has not: its pointer says so.
    if (fields.extra == null) h.extra = null;
    if (fields.name == null) h.name = null;
    if (fields.comment == null) h.comment = null;
    h.done = 1;
}

pub export fn inflateReset2(stream: ?*Stream, bits: c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    if (bits < -15 or bits > 47) return stream_error;
    const accept: container.Accept = if (bits < 0) .raw else if (bits >= 32) .gzip_or_zlib else if (bits >= 16) .gzip else .zlib;
    const n = if (bits >= 0 and bits & 15 == 0) 15 else if (bits < 0) -bits else bits & 15;
    if (n < 8 or n > 15) return stream_error;
    s.accept = accept;
    s.decoder.options.accept = accept;
    s.decoder.options.window_bits = @intCast(n);
    s.decoder.window = s.window[0 .. @as(usize, 1) << @intCast(n)];
    return inflateReset(z);
}

pub export fn inflateGetDictionary(stream: ?*Stream, dictionary: [*c]u8, len: ?*c_uint) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .decode) orelse return stream_error;
    const n = s.decoder.filled;
    if (len) |p| p.* = @intCast(n);
    if (dictionary != null) {
        const start = (s.decoder.head + s.decoder.window.len - n) & (s.decoder.window.len - 1);
        const first = @min(n, s.decoder.window.len - start);
        @memcpy(dictionary[0..first], s.decoder.window[start..][0..first]);
        @memcpy(dictionary[first..][0 .. n - first], s.decoder.window[0 .. n - first]);
    }
    return ok;
}

pub export fn deflateGetDictionary(stream: ?*Stream, dictionary: [*c]u8, len: ?*c_uint) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    const n = @min(s.encoder.filled, @as(usize, 1) << s.encoder.options.window_bits);
    if (len) |p| p.* = @intCast(n);
    if (dictionary != null) @memcpy(dictionary[0..n], s.encoder.window[s.encoder.filled - n .. s.encoder.filled]);
    return ok;
}

pub export fn deflatePending(stream: ?*Stream, pending: ?*c_uint, bit_count: ?*c_int) c_int {
    const z = stream orelse return stream_error;
    const s = state(z, .encode) orelse return stream_error;
    if (pending) |p| {
        aegis.assert.invariant(s.encoder.pending_start <= s.encoder.pending_end, "s.encoder.pending_start <= s.encoder.pending_end");
        // Reported only: a count past what uInt holds is uInt's largest.
        p.* = std.math.cast(c_uint, s.encoder.pending_end - s.encoder.pending_start) orelse std.math.maxInt(c_uint);
    }
    if (bit_count) |p| p.* = s.encoder.bitcount;
    return ok;
}

fn copiedState(dest: *Stream, source: *const Stream, old: *const State) ?*State {
    dest.* = source.*;
    dest.state = null;
    const fresh = create(dest, old.engine.len) orelse return null;
    const original = fresh.original;
    const allocation_len = fresh.allocation_len;
    const engine = fresh.engine;
    const release = fresh.free;
    const userdata = fresh.@"opaque";
    fresh.* = old.*;
    fresh.original = original;
    fresh.allocation_len = allocation_len;
    fresh.engine = engine;
    fresh.free = release;
    fresh.@"opaque" = userdata;
    dest.* = source.*;
    dest.state = fresh;
    return fresh;
}

fn moved(slice: anytype, old: *const State, fresh: *State) @TypeOf(slice) {
    if (slice.len == 0) return slice;
    const offset = @intFromPtr(slice.ptr) - @intFromPtr(old); // safe: an address difference, a number for the offset
    // the identical copied layout preserves the slice's alignment and length
    const pointer: @TypeOf(slice.ptr) = @ptrCast(@alignCast(@as([*]u8, @ptrCast(fresh)) + offset));
    return pointer[0..slice.len];
}

pub export fn inflateCopy(destination: ?*Stream, source: ?*Stream) c_int {
    const dest = destination orelse return stream_error;
    const src = source orelse return stream_error;
    if (dest == src) return stream_error;
    const old = state(src, .decode) orelse return stream_error;
    const fresh = copiedState(dest, src, old) orelse return mem_error;
    fresh.decoder.window = moved(old.decoder.window, old, fresh);
    fresh.decoder.options.diagnostic = &fresh.diagnostic;
    if (old.decoder.options.gzip_fields != null) fresh.decoder.options.gzip_fields = &fresh.gzip_fields;
    return ok;
}

pub export fn deflateCopy(destination: ?*Stream, source: ?*Stream) c_int {
    const dest = destination orelse return stream_error;
    const src = source orelse return stream_error;
    if (dest == src) return stream_error;
    const old = state(src, .encode) orelse return stream_error;
    const fresh = copiedState(dest, src, old) orelse return mem_error;
    @memcpy(fresh.engine, old.engine);

    fresh.encoder.window = moved(old.encoder.window, old, fresh);
    fresh.encoder.pending = moved(old.encoder.pending, old, fresh);
    fresh.encoder.options.dictionary = moved(old.encoder.options.dictionary, old, fresh);
    fresh.encoder.engine.b.seqs = moved(old.encoder.engine.b.seqs, old, fresh);
    fresh.encoder.engine.b.lits = moved(old.encoder.engine.b.lits, old, fresh);
    fresh.encoder.engine.hc.hash3 = moved(old.encoder.engine.hc.hash3, old, fresh);
    fresh.encoder.engine.hc.hash4 = moved(old.encoder.engine.hc.hash4, old, fresh);
    fresh.encoder.engine.hc.prev = moved(old.encoder.engine.hc.prev, old, fresh);
    fresh.encoder.engine.ht.table = moved(old.encoder.engine.ht.table, old, fresh);
    return ok;
}

pub export fn zError(code: c_int) [*:0]const u8 {
    return switch (code) {
        0 => "",
        1 => "stream end",
        2 => "need dictionary",
        -1 => "file error",
        -2 => "stream error",
        -3 => "data error",
        -4 => "insufficient memory",
        -5 => "buffer error",
        -6 => "incompatible version",
        else => "",
    };
}

pub export fn zlibCompileFlags() c_ulong {
    return (if (@sizeOf(c_uint) == 4) @as(c_ulong, 1) else 2) | ((if (@sizeOf(c_ulong) == 4) @as(c_ulong, 1) else 2) << 2) |
        ((if (@sizeOf(usize) == 4) @as(c_ulong, 1) else 2) << 4) | ((if (@sizeOf(c_long) == 4) @as(c_ulong, 1) else 2) << 6) | (@as(c_ulong, 1) << 16);
}

pub export fn compressBound(len: c_ulong) c_ulong {
    return reported(Compressor.bound(len, .{}));
}

pub export fn compress2(out: [*c]u8, out_len: ?*c_ulong, in: [*c]const u8, in_len: c_ulong, value: c_int) c_int {
    const n = out_len orelse return stream_error;
    if (out == null or (in == null and in_len != 0)) return stream_error;
    var z: Stream = .{ .next_in = in, .next_out = out };
    const initialized = deflateInit(&z, value, zlibVersion(), @sizeOf(Stream));
    if (initialized != ok) return initialized;
    defer _ = deflateEnd(&z);
    const capacity = n.*;
    n.* = 0;
    while (true) {
        // deflate takes and writes no more than it is offered.
        aegis.assert.invariant(z.total_in <= in_len, "z.total_in <= in_len");
        aegis.assert.invariant(z.total_out <= capacity, "z.total_out <= capacity");
        const in_left = in_len - z.total_in;
        if (z.avail_in == 0) z.avail_in = @intCast(@min(in_left, std.math.maxInt(c_uint)));
        if (z.avail_out == 0) z.avail_out = @intCast(@min(capacity - z.total_out, std.math.maxInt(c_uint)));
        const rc = deflate(&z, if (in_left > z.avail_in) 0 else 4);
        n.* = z.total_out;
        if (rc == stream_end) return ok;
        if (rc != ok) return rc;
    }
}

pub export fn compress(out: [*c]u8, out_len: ?*c_ulong, in: [*c]const u8, in_len: c_ulong) c_int {
    return compress2(out, out_len, in, in_len, -1);
}

pub export fn uncompress2(out: [*c]u8, out_len: ?*c_ulong, in: [*c]const u8, in_len: ?*c_ulong) c_int {
    const n = out_len orelse return stream_error;
    const count = in_len orelse return stream_error;
    if (out == null or (in == null and count.* != 0)) return stream_error;
    const capacity = n.*;
    const input_length = count.*;
    var scratch: [1]u8 = undefined;
    var z: Stream = .{ .next_in = in, .next_out = if (capacity == 0) &scratch else out };
    const initialized = inflateInit(&z, zlibVersion(), @sizeOf(Stream));
    if (initialized != ok) return initialized;
    defer _ = inflateEnd(&z);
    const output_length = if (capacity == 0) 1 else capacity;
    while (true) {
        // inflate takes and writes no more than it is offered.
        aegis.assert.invariant(z.total_in <= input_length, "z.total_in <= input_length");
        aegis.assert.invariant(z.total_out <= output_length, "z.total_out <= output_length");
        if (z.avail_in == 0) z.avail_in = @intCast(@min(input_length - z.total_in, std.math.maxInt(c_uint)));
        if (z.avail_out == 0) z.avail_out = @intCast(@min(output_length - z.total_out, std.math.maxInt(c_uint)));
        const rc = inflate(&z, 0);
        n.* = if (capacity == 0) 0 else z.total_out;
        count.* = z.total_in;
        if (rc == stream_end) return if (capacity == 0 and z.total_out != 0) buf_error else ok;
        if (rc == need_dict) return data_error;
        if (rc == buf_error) return if (z.total_out == output_length) buf_error else data_error;
        if (rc != ok) return rc;
    }
}

pub export fn uncompress(out: [*c]u8, out_len: ?*c_ulong, in: [*c]const u8, in_len: c_ulong) c_int {
    var n = in_len;
    return uncompress2(out, out_len, in, &n);
}

pub export fn crc32(value: c_ulong, in: [*c]const u8, len: c_uint) c_ulong {
    return if (in == null) 0 else checksum.crc32(@truncate(value), in[0..len]);
}
pub fn crc32Z(value: c_ulong, in: [*c]const u8, len: usize) callconv(.c) c_ulong {
    return if (in == null) 0 else checksum.crc32(@truncate(value), in[0..len]);
}
pub export fn adler32(value: c_ulong, in: [*c]const u8, len: c_uint) c_ulong {
    return if (in == null) 1 else checksum.adler32(@truncate(value), in[0..len]);
}
pub fn adler32Z(value: c_ulong, in: [*c]const u8, len: usize) callconv(.c) c_ulong {
    return if (in == null) 1 else checksum.adler32(@truncate(value), in[0..len]);
}
pub fn crc32Combine(a: c_ulong, b: c_ulong, len: c_long) callconv(.c) c_ulong {
    return if (len < 0) 0 else checksum.crc32Combine(@truncate(a), @truncate(b), @intCast(len));
}
pub fn crc32Combine64(a: c_ulong, b: c_ulong, len: i64) callconv(.c) c_ulong {
    return if (len < 0) 0 else checksum.crc32Combine(@truncate(a), @truncate(b), @intCast(len));
}
pub fn crc32CombineGen(len: c_long) callconv(.c) c_ulong {
    return crc32CombineGen64(len);
}
pub fn crc32CombineGen64(len: i64) callconv(.c) c_ulong {
    return crc.Crc(0xedb8_8320).xPow8nModP(@bitCast(len));
}
pub fn crc32CombineOp(a: c_ulong, b: c_ulong, op: c_ulong) callconv(.c) c_ulong {
    return crc.Crc(0xedb8_8320).multiplyModP(@truncate(op), @truncate(a)) ^ @as(u32, @truncate(b));
}
pub fn adler32Combine(a: c_ulong, b: c_ulong, len: c_long) callconv(.c) c_ulong {
    return if (len < 0) 0xffffffff else checksum.adler32Combine(@truncate(a), @truncate(b), @intCast(len));
}
pub fn adler32Combine64(a: c_ulong, b: c_ulong, len: i64) callconv(.c) c_ulong {
    return if (len < 0) 0xffffffff else checksum.adler32Combine(@truncate(a), @truncate(b), @intCast(len));
}

comptime {
    @export(&getCrcTable, .{ .name = "get_crc_table" });
    @export(&deflateInit, .{ .name = "deflateInit_" });
    @export(&deflateInit2, .{ .name = "deflateInit2_" });
    @export(&inflateInit, .{ .name = "inflateInit_" });
    @export(&inflateInit2, .{ .name = "inflateInit2_" });
    @export(&inflateBackInit, .{ .name = "inflateBackInit_" });
    @export(&crc32Z, .{ .name = "crc32_z" });
    @export(&adler32Z, .{ .name = "adler32_z" });
    @export(&crc32Combine, .{ .name = "crc32_combine" });
    @export(&crc32Combine64, .{ .name = "crc32_combine64" });
    @export(&crc32CombineGen, .{ .name = "crc32_combine_gen" });
    @export(&crc32CombineGen64, .{ .name = "crc32_combine_gen64" });
    @export(&crc32CombineOp, .{ .name = "crc32_combine_op" });
    @export(&adler32Combine, .{ .name = "adler32_combine" });
    @export(&adler32Combine64, .{ .name = "adler32_combine64" });
}
