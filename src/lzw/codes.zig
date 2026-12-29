//! What LZW's variants share and where they differ: the order codes are
//! packed into bytes, and when a code grows a bit wider.

/// The widest literal: 8 bits, a byte.
pub const max_literal_width = 8;
/// The widest code, 12 bits; the table holds 4096 codes.
pub const max_width = 12;
pub const table_len = 1 << max_width;

/// How codes lie in bytes.
pub const BitOrder = enum {
    /// A code's least significant bit first, from each byte's least
    /// significant bit: GIF's.
    least,
    /// A code's most significant bit first, from each byte's most
    /// significant bit: TIFF's and PDF's.
    most,
};

/// The next code from which codes are wider than `width` bits: the first
/// that `width` bits do not hold, or, with an early change, the one before.
pub fn widenAt(width: u4, early_change: bool) u16 {
    return (@as(u16, 1) << width) - @intFromBool(early_change);
}
