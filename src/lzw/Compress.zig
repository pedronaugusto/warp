//! Resumable LZW compression, every variant the decoder reads: input and
//! output in pieces of any size, in a fixed state of about 36 KiB and no
//! allocation. The stream begins with a clear code, takes the longest
//! string the table holds each time, clears the table once it is full, and
//! ends with the end code in a byte padded with zeros. The bytes do not
//! depend on how the input arrives.
//!
//! Where the table is full is the format's to say: TIFF 6.0 clears once
//! code 4094 is in it, so that no code is needed past the last the early
//! change leaves room for, and GIF's encoders one code later.
const Compress = @This();

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const compress_writer = @import("../compress_writer.zig");
const codes = @import("codes.zig");

pub const BitOrder = codes.BitOrder;

pub const Options = struct {
    /// The bits of a literal, 1 to 8: GIF's minimum code size (which a GIF
    /// names as 2 or more), 8 in TIFF and PDF.
    literal_width: u4 = 8,
    bit_order: BitOrder = .least,
    /// Codes widen one code before they must: TIFF's rule, and PDF's
    /// unless its `EarlyChange` is 0.
    early_change: bool = false,

    /// TIFF's compression 5, and PDF's LZWDecode as it is by default.
    pub const tiff: Options = .{ .bit_order = .most, .early_change = true };
};

pub const InitError = error{
    /// A `literal_width` of 0 or past 8: codes of one literal bit have no
    /// room for an end code.
    InvalidOptions,
};

pub const Error = error{
    /// A byte of the input is past what `literal_width` bits hold: a pixel
    /// past the palette. Every later call fails the same way.
    InvalidLiteral,
    /// Input, or a flush, after `finish`.
    Finished,
};

pub const Step = struct { in_len: usize, out_len: usize };
pub const Drain = struct { out_len: usize, done: bool };

/// Slots of the table: twice its codes, so that a probe is short.
const slots_log = codes.max_width + 1;
/// The most a byte of input or the stream's end finishes: the string's
/// code, a clear, the end code and seven bits before them.
const room_each = (7 + 3 * codes.max_width + 7) / 8;

/// Private: where the stream is.
pub const Phase = enum { active, finishing, done, failed };

options: Options,
clear_code: u16,
/// Private: the code the decoder has next once it reads those written.
next_code: u16,
/// Private: at this next code, the table is full and cleared.
clear_at: u16,
width: u4,
/// Private: at this next code, codes are a bit wider.
widen_at: u16,
/// Private: the string matched so far, a code of the table; null before
/// the first byte.
prefix: ?u16 = null,
/// Private: bits of codes written and not yet a byte, at the low end.
bits: u32 = 0,
n_bits: u5 = 0,
/// Private: a string's code by the code before it and its last byte, open
/// addressed: `(prefix << 8 | byte) << 12 | code`, 0 where empty (no code
/// added is 0).
table: [1 << slots_log]u32,
/// Private: bytes finished and not yet taken,
/// `pending[pending_start..pending_end]`.
pending: [4096]u8 = undefined,
pending_start: usize = 0,
pending_end: usize = 0,
phase: Phase = .active,

pub fn init(options: Options) InitError!Compress {
    if (options.literal_width == 0 or options.literal_width > codes.max_literal_width) return error.InvalidOptions;
    const clear_code = @as(u16, 1) << options.literal_width;
    const width = options.literal_width + 1;
    var s: Compress = .{
        .options = options,
        .clear_code = clear_code,
        .next_code = clear_code + 1,
        .clear_at = codes.table_len - 1 - @as(u16, @intFromBool(options.early_change)),
        .width = width,
        .widen_at = codes.widenAt(width, options.early_change),
        .table = @splat(0),
    };
    switch (options.bit_order) {
        inline else => |order| s.put(order, clear_code),
    }
    return s;
}

/// The longest stream of `len` bytes: a code for each, a clear for each
/// table, and the end, none wider than 12 bits.
pub fn bound(len: usize, options: Options) usize {
    // The fewest codes that fill a table.
    const literals = @as(usize, 1) << @min(options.literal_width, codes.max_literal_width);
    const most = len +| (len / (codes.table_len - 3 - literals) + 3);
    return most +| (most / 2 + 1);
}

/// Start a new stream with the same options.
pub fn reset(s: *Compress) void {
    s.* = init(s.options) catch aegis.assert.never("init took these options before");
}

/// Take input, writing what codes it makes. Returns how much was taken and
/// written; call again with what was not.
pub fn write(s: *Compress, in: []const u8, out: []u8) Error!Step {
    switch (s.phase) {
        .active => {},
        .failed => return error.InvalidLiteral,
        .finishing, .done => return error.Finished,
    }
    var ip: usize = 0;
    var op = s.drain(out);
    while (ip != in.len and s.pending_start == s.pending_end) {
        ip += switch (s.options.bit_order) {
            inline else => |order| try s.strings(order, in[ip..]),
        };
        op += s.drain(out[op..]);
    }
    return .{ .in_len = ip, .out_len = op };
}

/// Hand out every whole byte finished; call until `done`. The string in
/// the making stays: nothing in the format ends one early, so the output
/// so far may decode to less than the input given.
pub fn flush(s: *Compress, out: []u8) Error!Drain {
    switch (s.phase) {
        .active => {},
        .failed => return error.InvalidLiteral,
        .finishing, .done => return error.Finished,
    }
    const n = s.drain(out);
    return .{ .out_len = n, .done = s.pending_start == s.pending_end };
}

/// End the stream; call until `done`.
pub fn finish(s: *Compress, out: []u8) Error!Drain {
    var op: usize = 0;
    switch (s.phase) {
        .failed => return error.InvalidLiteral,
        .done => return .{ .out_len = 0, .done = true },
        .finishing => {},
        .active => {
            op = s.drain(out);
            if (s.pending_start != s.pending_end) return .{ .out_len = op, .done = false };
            switch (s.options.bit_order) {
                inline else => |order| s.end(order),
            }
            s.phase = .finishing;
        },
    }
    op += s.drain(out[op..]);
    if (s.pending_start == s.pending_end) s.phase = .done;
    return .{ .out_len = op, .done = s.phase == .done };
}

/// Take bytes into strings until the input ends or no more output fits;
/// how many.
fn strings(s: *Compress, comptime order: BitOrder, in: []const u8) error{InvalidLiteral}!usize {
    var at: usize = 0;
    var string: u16 = s.prefix orelse blk: {
        if (in[0] >= s.clear_code) return s.refuse();
        at = 1;
        break :blk in[0];
    };
    while (at < in.len and s.pending.len - s.pending_end >= room_each) : (at += 1) {
        const byte = in[at];
        if (byte >= s.clear_code) return s.refuse();
        const key = (@as(u32, string) << 8) | byte;
        const slot = s.find(key);
        const held = s.table[slot];
        if (held != 0) {
            string = @truncate(held & (codes.table_len - 1));
            continue;
        }
        s.put(order, string);
        if (!s.advance(order)) s.table[slot] = (key << codes.max_width) | s.next_code;
        string = byte;
    }
    s.prefix = string;
    return at;
}

fn refuse(s: *Compress) error{InvalidLiteral} {
    s.phase = .failed;
    return error.InvalidLiteral;
}

/// The slot that holds `key`, or the empty one it goes in.
fn find(s: *const Compress, key: u32) usize {
    var slot: usize = (key *% 0x9e37_79b1) >> (32 - slots_log);
    // Under half of the slots are ever taken: an empty one is met.
    while (s.table[slot] != 0 and s.table[slot] >> codes.max_width != key) slot = (slot + 1) & (s.table.len - 1);
    return slot;
}

/// Count the code just written as the decoder does, which adds a string
/// for each. Whether the table was full and is cleared.
fn advance(s: *Compress, comptime order: BitOrder) bool {
    s.next_code += 1;
    if (s.next_code >= s.widen_at and s.width < codes.max_width) {
        s.width += 1;
        s.widen_at = codes.widenAt(s.width, s.options.early_change);
    }
    if (s.next_code != s.clear_at) return false;
    s.put(order, s.clear_code);
    @memset(&s.table, 0);
    s.next_code = s.clear_code + 1;
    s.width = s.options.literal_width + 1;
    s.widen_at = codes.widenAt(s.width, s.options.early_change);
    return true;
}

/// The last string's code, the end code and the zeros that fill its byte.
fn end(s: *Compress, comptime order: BitOrder) void {
    if (s.prefix) |string| {
        s.put(order, string);
        _ = s.advance(order);
    }
    s.put(order, s.clear_code + 1);
    if (s.n_bits == 0) return;
    s.pending[s.pending_end] = @truncate(switch (order) {
        .least => s.bits,
        .most => s.bits << (8 - s.n_bits),
    });
    s.pending_end += 1;
    s.n_bits = 0;
}

/// Write a code of the present width. `pending` has room for it.
fn put(s: *Compress, comptime order: BitOrder, code: u16) void {
    switch (order) {
        .least => s.bits |= @as(u32, code) << s.n_bits,
        // Bits already in a byte are shifted out at the top, unread.
        .most => s.bits = (s.bits << s.width) | code,
    }
    s.n_bits += s.width;
    while (s.n_bits >= 8) {
        s.pending[s.pending_end] = @truncate(switch (order) {
            .least => s.bits,
            .most => s.bits >> (s.n_bits - 8),
        });
        s.pending_end += 1;
        s.n_bits -= 8;
        if (order == .least) s.bits >>= 8;
    }
}

fn drain(s: *Compress, out: []u8) usize {
    const n = @min(out.len, s.pending_end - s.pending_start);
    @memcpy(out[0..n], s.pending[s.pending_start..][0..n]);
    s.pending_start += n;
    s.rewind();
    return n;
}

/// Bytes finished go from the front again, once none waits.
fn rewind(s: *Compress) void {
    if (s.pending_start != s.pending_end) return;
    s.pending_start = 0;
    s.pending_end = 0;
}

/// What is finished and not yet out, given to `output` from where it lies.
fn handOn(s: *Compress, output: *Io.Writer) Io.Writer.Error!bool {
    const any = try compress_writer.give(output, s.pending[0..s.pending_end], &s.pending_start);
    s.rewind();
    return any;
}

/// A `std.Io.Writer` that compresses into `output`; `finish` ends the
/// stream, `flush` hands out the whole bytes finished.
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
