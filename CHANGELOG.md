# Changelog

All notable changes to warp are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.8.1] - 2027-01-01

### Added

- `lint_rules`: what glint holds a program importing warp to. WP001 ("std's codecs") bans `std.compress.flate.Compress`, `std.compress.flate.Decompress`, `std.compress.flate.Container`, `std.compress.zstd.Decompress`, `std.compress.xz.Decompress`, `std.compress.lzma.Decompress`, `std.compress.lzma.Decode` and `std.compress.lzma2.Decode`, and WP002 ("std's checksums") `std.hash.Crc32`, `std.hash.Adler32`, and `std.hash.crc`'s CRC-32C and CRC-64/XZ, each naming warp's own in its place. Both are on by default, so a lint that reads them can find more.

### Changed

- Developed on preflight 0.28.1.

### Fixed

- zstd: a Huffman stream that ends short of its literals is refused, as `InvalidStream`, whichever table decodes it; so is one that goes on past them.

## [0.8.0] - 2026-12-29

### Breaking

- `lzw.Decompress` has a private field `widen_at` without a default: `lzw.Decompress.init` makes one, as before.
- `gzip.Bgzf` has one more private field, `gzip.Bgzf.failed`.
- `Bcj2` keeps its state in other fields, of `Bcj2.init` alone to make: `Bcj2.started`, `Bcj2.pending` and `Bcj2.pending_at` are gone, and `Bcj2.due` with its type `Bcj2.Due`, `Bcj2.at`, `Bcj2.model`, `Bcj2.target`, `Bcj2.waiting`, `Bcj2.waiting_from` and `Bcj2.waiting_to` are there.
- `lzma.Decompress.Reader` has three more private fields, `lzma.Decompress.Reader.waiting`, `lzma.Decompress.Reader.waiting_from` and `lzma.Decompress.Reader.waiting_to`.
- `lzma.Compress` has one more private field, `lzma.Compress.apart`.
- `gdeflate.Decompressor.decompressPage` answers `InvalidStream`, with the reason `tile_length`, for a page that goes past 64 KiB, the most the format gives one, where `out` holds that many bytes or more. It was decoded where `out` had the room, and `OutputTooSmall` where it had not. Migration: an `out` of 64 KiB takes every page there is.
- The private fields `lz4.Compress.hash`, `lz4.Decompress.hash`, `zstd.Compress.hash` and `zstd.Decompress.hash` are warp's own XXH32 and XXH64, not std's.

### Added

- `detect`, with `Codec` and `Detected`: the codec of a stream from its first bytes, for gzip, zstd, LZ4 frames, bzip2, .xz and Snappy and S2 streams, or how many bytes it needs to tell.
- `AnyReader`: a `std.Io.Reader` over a stream of any codec `detect` tells, with the memory of the codec found and a limit on the history a stream may ask for.
- `bzip2.Compressor`, `bzip2.Compress` and `bzip2.parallel.Compressor`: bzip2 written, whole, resumable with a `Writer`, and by workers, with libbz2 1.0.8's bytes at every level and a block sort linear in the block's length for every input. In a block that is one string said more than once, the 24-bit field that names its start may differ from 1.0.8's.
- `libz`: `deflatePrime`, `inflatePrime`, `deflateTune` and `inflateBack` with `inflateBackInit` and `inflateBackEnd`, and its header, `zlib.h` with `zconf.h`, installed with the library and on the include path of a C program that links the artifact.
- `lz4.parallel.Compressor` and `lz4.parallel.Decompressor`: LZ4 frames encoded and decoded by workers, a block each, with the whole-buffer coders' bytes and answers.
- `lz4.Compressor.legacyBlock`, `lz4.Compressor.writeStart` and `lz4.Compressor.Frame`'s `blockLen`, `linked` and `header`: the pieces of a frame beside `frameBlock`, for a caller that writes one a block at a time.
- `lzw.Compress` and `lzw.compress`, with `lzw.CompressError`: LZW written in GIF's, TIFF's and PDF's variants, resumable with a `Writer`, or whole.
- `lzw.Options.bit_order` and `lzw.Options.early_change` (`lzw.Decompress.Options`'s): TIFF's and PDF's LZW decoded, `lzw.Options.tiff` naming both. The defaults stay GIF's. `lzw.BitOrder` is also `lzw.Decompress.BitOrder` and `lzw.Compress.BitOrder`.
- `zstd.GrowingReader`: a reader of frames whose headers name different windows, over memory that grows to the widest, within a limit.

### Changed

- Pins aegis 0.7.0 and ladar 0.2.0.

### Fixed

- Every `bound` is `maxInt(usize)` where what it counts is past the address space: `lz4.Compressor.bound`, `lz4.parallel.Compressor.bound`, `brotli.Compressor.bound`, `lzma.Compressor.bound`, `xz.Compressor.bound`, `xz.parallel.Compressor.bound`, `snappy.blockBound`, `snappy.Compressor.chunkBound`, `snappy.Index.bound`, `snappy.concatBound`, `gdeflate.bound` and `gdeflate.pageBound`, as the others were.
- On a 32-bit target, `xz.Compress.init` and `xz.parallel.Compressor.init` with blocks past the address space are `OutOfMemory`, and so is `parallel.Compressor.init` with a `chunk_len` of nearly 4 GiB, whose `memory` is `maxInt(usize)`. `parallel.Decompressor`'s speculative search takes any `chunk_len` and `work_limit` there.
- `xz.Decompressor` and `xz.parallel.Decompressor` refuse an index field that breaks the format as `InvalidStream` where the input ends with it, as `xz.Decompress` does.
- `lz4.Compress.flush` once `finish` has begun to write the frame's end is `Finished`, as after it. It could go back to taking input, and a second end mark follow the first.
- The compressing writers, `Deflate.Writer` and the `Compress.Writer` of zstd, LZ4, Brotli, LZMA, .xz, Snappy, bzip2 and LZW, stay failed once a call of theirs has failed: every later flush, `finish` and write past the buffer is `WriteFailed`, no byte is taken twice, and `err` keeps the first cause.
- `lzma.Compress.Writer.finish` and `xz.Compress.Writer.finish` on a stream they have ended do nothing, as the other codecs' do.
- `zstd.seekable.Writer`: a flush after a failed `finish` is `WriteFailed`, as a write is, where no input is staged too.
- `gzip.Bgzf`: once its output has failed, every later `write`, `flush` and `finish` is `WriteFailed`: no input is taken twice, and no member follows part of another.
- `Bcj2` reads on after any of its four inputs has failed, at whatever byte, from where that input stands: every byte is given, and once. A writer that fails is given again what it did not take.
- `Bcj2` gives every byte it has decoded before a call, jump or range stream that is cut short is `Truncated`.
- `lzma.Decompress.Reader` without a buffer keeps what a writer without one did not take, and gives it first to the next read.
- `xz.Decompress.Reader.err` is null again once a window's memory, refused before, is there: an input that fails later is not `OutOfMemory`.
- `lzma.Compress` codes raw LZMA and `.lzma` streams to the end of their input however many bytes its range coder holds until it knows whether they carry.
- LZ4 frames with a content checksum are written and read at any length, 4 GiB of content and more included, by `lz4.Compress`, `lz4.Compressor`, `lz4.Decompress`, `lz4.decompress` and the parallel coders; zstd's content checksum is right past 4 GiB on 32-bit targets too.
- `zstd.Decompressor` and `zstd.parallel.Decompressor` refuse a repeat offset of zero as `InvalidStream`, `bad_offset`, however much the output already holds, 4 GiB and more included.
- Snappy and S2 streams of no input with an index appended begin with the identifier, as `snappy.decompress` and every other reader wants: `snappy.Compressor.compress`, `snappy.Compress` and `snappy.parallel.Compressor`.
- `snappy.indexStream` (`snappy.Index.ofStream`) and `snappy.Index.streamEntries` take skippable chunks of any length, the shortest padding `snappy.Stream.padding` writes included.
- `libz`: `deflateSetHeader` reads a `gz_header`'s `extra_len` only where its `extra` is not null.
- `crc32cCombine` is right for a second length of 2^61 bytes and more.
- `libz`: `deflateSetDictionary` takes a dictionary for a raw stream after a flush too, and leaves a raw stream's `adler` as it is.
- `libz`: `inflateSync` after a data error looks for its marker only in bytes that follow one another in the stream, however the input was cut.
- `lz4.Decompress.finish` takes four bytes after a legacy frame for what `lz4.decompress` does: a legacy frame of nothing, or `InvalidStream` where they start no frame.
- `Deflate.Writer` refuses a flush, and bytes past its buffer, after `finish` with `WriteFailed`, as every other codec's writer does.
- `Inflate.Reader.err` is null again once an input that had ended gives more: one that fails later is not `Truncated`.
- `Inflate.Reader` gives every byte it has decoded before a stream is refused, however its input comes.

## [0.7.0] - 2026-12-27

### Breaking

- `zstd.Decompress.Error` gains `OutputTooLarge`, and with it what `zstd.Decompress.decode`, `zstd.Decompress.finish` and `zstd.Decompress.Reader.err` return and `zstd.Decompress.failure` and `zstd.Decompress.Reader.failure` hold; `zstd.Diagnostic.Reason` gains `output_too_large`. Only a decoder with `max_output` gives them. Migration: add the names to a switch without an `else`.

### Added

- `zstd.Decompress.Options.max_output`: the most the caller takes, over all the frames. The decoder then needs a window of no more history than that, however wide a window a frame declares, and refuses content past it.

### Fixed

- `zstd.parallel.Decompressor` refuses a block that holds more than the format's largest, by the rule and with the diagnostic of `zstd.Decompressor` and the reference decoder. It wrote on as far as the output went, so it could take a frame the others refuse, or name a later block.
- `addCompressedAsset`: two assets of one name, container and level in one build under `--fuzz` are each made in a folder of their own: they shared one file, and a program could embed the other's asset.
- An asset made again while a program that embeds it is compiled, as a build under `--fuzz` does where a package is a dependency more than once, is never read cut short.

## [0.6.0] - 2026-12-25

### Breaking

- A `.lzma` header names its dictionary rounded up to 2^n or 2^n + 2^(n-1) bytes, as liblzma's does, so that `xz` and `lzma_auto_decoder` read a file of any `dictionary`; for one of those sizes, every preset's among them, the file is the same. `lzma.Decompress.windowLength` answers for that size: size the window with it, given the dictionary the encoder was. A window of the dictionary's own bytes, or of what an earlier version answered, is `WindowTooLarge` for such a file where the dictionary is of another size. Files written before are read as before. For a dictionary read from a header, a `.lzma` file's or a container's, `lzma.Decompress.windowNeeded` gives the window, which is never longer.
- `zstd.seekable.Writer.initBuffer` returns `error{ InvalidOptions, BufferTooSmall }`: it refuses the `frame_len` and `max_frames` that `init` refuses, both by `Writer.Options.valid`, and `Writer.memory` is `maxInt(usize)` for them. An exhaustive switch on its error takes one more prong.

### Added

- `lzma.Decompress.windowNeeded`: the window a stream whose header or container (zip, 7z) names a dictionary of that many bytes needs, where `windowLength` answers for the dictionary an encoder was given.

### Fixed

- `bzip2.Decompress.finish` names the bit where the unit cut short starts, as `bzip2.Decompressor` does, however the input came: `Diagnostic.bit_offset` is never past the input.
- Brotli's quality 11 keeps its list of matches from block to block and call to call, and takes a longer one only where that is too short.
- A gzip member of `Compressor` or `Deflate` refers into no `dictionary` given with it: it has no field to name one, and no decoder, warp's included, takes one for it.
- `Bcj2` given a decoded length refuses a main stream that ends before it (`Truncated`), once the bytes it has are given.
- `Deflate.reset(.history)` on a stream whose input is not all parsed, its output left behind, keeps all the window took as history. It stopped on a check, or in the fast build read before the window.
- `Compressor.bound` of a length near the address space's end is `maxInt(usize)`, and `libz`'s `compressBound` and `deflateBound` of one near `uLong`'s are its largest.
- `libz`'s `inflateSetDictionary` on a raw stream under way adds the dictionary to the window's end, as zlib does, and keeps the output before it.
- `lz4.Decompress` with a `max_block_size` under 15 bytes refuses a frame at its header (`block_too_large`), and gathers that header within its buffer. `Decompress.memory` answers up to 15 more bytes for such a size, and the same for every other.
- `lz4.decompress` passes over a skippable frame of any payload its header can name, those within 8 bytes of 4 GiB too.
- `lz4.writeSkippable` refuses a payload of 4 GiB or more (`OutputTooSmall`), as `zstd.writeSkippable` does.
- An LZ4 block at levels 10 to 12 whose history lies elsewhere in memory is the same whatever its compressor wrote before.
- A linked LZ4 block at levels 2 to 12 refers into the block before it wherever the compressor's positions start again, after about 1 GiB of input or 16,384 blocks, and is the same as from a new compressor.
- `lz4.Compressor.setLevel` between level 2 and a higher one keeps a bound dictionary's matches: it indexes the dictionary again for the new level, and blocks are those of a compressor made at that level.
- `parallel.Compressor.compressReader` takes a reader without a buffer, whatever the input's length.
- `Inflate.Reader` gives the bytes it has decoded before it reads more input: a gzip member that is all there is read without waiting for the next, and the bytes before a stream's cut are given before `Truncated`.
- `xz.Decompress` names the offset `xz.Decompressor` does for a stream header after another stream, for stream padding and for block padding, wherever the input is cut.
- `xz.Compress.write` and `finish` return the bytes taken and given before memory is refused, and `OutOfMemory` from the next call: one made again goes on with the stream whole.

### Changed

- Pins aegis 0.6.0 and ladar 0.1.3.
- `xz.Compressor` and `xz.parallel.Compressor` with a `block_size` shorter than the dictionary and no `max_input` size their tables for the dictionary, and write liblzma's bytes and `xz.Compress`'s. They take the memory `xz.Compress` takes; a `max_input` sizes them for a block, as before.
- DEFLATE at levels 10 to 12 compares an input with its shortest period once, where a long periodic start was compared for each multiple of it. The streams are the same.
- A DEFLATE block's literals after its last match are written three at a store, as those before a match are.
- The parallel bzip2 decoder's scan for blocks looks at two bytes a position, and compares a whole magic only where both belong to one.
- The resumable LZMA2 and .xz decoders copy a stored chunk into their window whole, not byte by byte.
- Brotli's qualities 10 and 11 look for UTF-8 once a meta-block, not again over all of it at each input block. The streams are the same.
- A Brotli copy that goes on into the next input block is measured eight bytes at a time.
- Brotli's qualities 10 and 11 keep their match tree from call to call, and take a longer one only for a longer input.
- Brotli's qualities 10 and 11 empty no more of their match table than an input of up to 2 KiB can reach, where they cleared 512 KiB for each.
- Brotli's qualities 10 and 11 search the static dictionary only where a word of it could be longer than the match found.
- Seekable zstd writers and `seekable.Reader` take a frame's checksum for the seek table's, the same 32 bits, and hash its content again only where the frame has none. `seekable.Writer` hashes nothing where neither is asked for.
- zstd's strongest strategies estimate each partition of a block once while they look for its cuts, where each inner one was estimated twice, and count a partition's literals from its own start. The frames are the same.
- `zstd.parallel.Compressor.compressReader` reads each job straight into its worker's input, in one read where the reader gives it, not in pieces of 4 KiB; with `rsyncable` as before.
- A parallel zstd job starts before the calling thread hashes its input, not after.

## [0.5.4] - 2026-12-24

### Fixed

- A DEFLATE match that starts in the history writes no byte past the output, however little room is left.
- `parallel.Decompressor` writes nothing past a worker's chunk for a match that starts in the bytes before the chunk.
- Streaming zstd at levels 18 to 22 indexes three-byte sequences from its window's first byte on, whatever came before: a run longer than the window, then other content.
- Streaming zstd at levels 16 to 22 indexes its window from the first byte on also after blocks it did not search: many flushes of a few bytes each, or `long_distance` matches that cover whole blocks.
- `zstd.Compressor` with a dictionary, no `max_input` and a `hash_log` past the level's has the row tables an input of any size takes. `memory(options)` answers more for such options, and the same for every other.
- `inflateReader` reads on where the reader gives no bytes and has not ended, as `std.Io.Reader` allows.
- `inflateReader` returns `error.ReadFailed` when the reader fails where another gzip member may follow, not the members before it as the whole.
- `zstd.Decompressor.decompressReader` returns `error.ReadFailed` when the reader fails where another frame may follow, not the frames before it as the whole.
- `bzip2.Decompress.Reader` keeps its unread bytes when asked for a line longer than its 4 KiB buffer: `takeDelimiter` and its like return `error.StreamTooLong` with nothing read.
- `Deflate` with a `max_level` of 10 or more ends a block of levels 1 to 9 at the matches its buffer has room for: many short matches among literals.
- Whole-buffer DEFLATE with `.huffman_only`, `.rle` or `.filtered` ends a block at 1 GiB at the latest, so an input of 4 GiB or more that never changes compresses too. The blocks of shorter inputs are the same.
- LZMA, LZMA2 and `.xz` streams in the fast mode (presets 0 to 3) take any number of matches in one block.

## [0.5.3] - 2026-12-22

### Changed

- The `Compress.Writer` of zstd, LZ4, Snappy and S2, Brotli, LZMA and xz gives its output each finished block, chunk or meta-block in one write, from where it was compressed, as soon as it is finished; a Snappy or S2 stream's padding goes as a page repeated, and an xz block of `block_size` goes with its header.
- `brotli.Decompress.Reader` and `lz4.Decompress.Reader` stream to a writer from their window, all that is decoded, or a block, in one write.
- `libz`'s `inflate` and `uncompress` copy into the window once a call, at most its 32 KiB, however many blocks the call decodes: a block's matches into the call's earlier output are copied from there.
- `lz4.Decompress` decodes a block straight into `out`, and not by way of its window, where the frame's blocks are independent (or legacy) and `out` has room for its largest and lies apart from the input. Bytes of `out` past `out_len` stay as they were; after an error all of `out` is scratch.
- `lz4.Compress` compresses a whole block given in one `write` from the input itself where the frame's blocks are independent (or legacy), and not by way of its stage.
- `snappy.Compress` compresses a whole block given in one `write` from the input itself, and `snappy.Decompress` decodes a block straight into `out` where all of it fits and `out` lies apart from the input: bytes of `out` past `out_len` stay as they were, and after `error.ChecksumMismatch` all of `out` is scratch.
- A long match over itself (a run of one byte, a repeated record) that ends near the output's end is decoded in a few copies that double, not a byte at a time: LZ4, S2 and zstd blocks, Brotli streams, GDeflate pages, Deflate64. The same holds where Brotli's window ends.
- Brotli decodes a long run of literals as one run where the output, the window or an input piece ends inside it, not a literal at a time.
- `zstd.Decompress` goes on from its window's front when a block does not fit after the history, which stays where it is: a window of the least length moves its history at most once per window of output, whatever the window's size, and one with room for a second block never does.
- DEFLATE with a preset dictionary, and `parallel.Compressor`'s chunks with the 32 KiB before them, read words and compare matches in the dictionary eight bytes at a time.
- `zstd.seekable.Reader.read` decodes a frame that lies whole in the range straight into `out`, and not by way of the buffer; after an error all of `out` is scratch.
- `zstd.train.train` scores the samples a few times over for each segment size it tries, however many segments a dictionary takes, and selects the same content.
- `lz4.decompress` and `lz4.Decompress` with `verify_checksum = false` compute no content checksum.
- `gzip.Bgzf`'s full members decode to 65,280 bytes each, as bgzip's do, whatever they hold, and are compressed once: the bytes it writes differ, and every BGZF reader reads them. An offset `virtualOffset` gave names a place in the file written then: a file written again with this version needs its index made again too.
- `snappy.Compressor` at `.best` goes on over its tables from one block to the next and clears none of their 4.5 MiB; the blocks it writes are the same.
- `Deflate.reset(.nothing)` after a stream of up to about 1 KiB, and a full flush after as many bytes, take out of the match tables what those bytes put there and clear nothing whole (80 to 128 KiB at the default sizes).
- `memory(options)` answers more for some options, as the fixes below need: ask it, and keep no number it gave an earlier version. `Compressor` with a `max_input` under about 5,000 bytes: up to 13 KiB more at levels 1 to 9 (4,112 bytes become 17,440 at level 1 for the least input) and up to 140 KiB more at 10 to 12. `zstd.Compressor` with both a dictionary and a `max_input`, at some levels: up to 512 KiB more at level 4 (1.6 MiB becomes 2.1), about 60 KiB at 12 and 13. `parallel.Compressor`: under 1 KiB more. `snappy.Compressor` at `.best`: 8 bytes more.
- Development on shakedown 0.8.2 and ensign 0.4.2.

### Fixed

- A linked `lz4.Compress` frame decodes whatever its flushes and its compressor's earlier frames: the history a block refers back into is exactly the last 64 KiB of the blocks its own frame has written, counted from the frame's start, `reset` included. A block shorter than two bytes keeps its place in that history, so the blocks after it still match what came before.
- `lz4.Compressor.History.previous` after `compressBlockDestSize` is the input it says it took, as a decoder has it. A block `compressBlock` refused with `OutputTooSmall` can be given again with `.previous` and more room: it goes on from the block before it, not from itself. Stored as it is by the caller, it still is what the next block's `.previous` names.
- LZ4 compression into a limited output writes the block or refuses it with `OutputTooSmall` at every output length, at every level, and a frame of any input fits `lz4.Compressor.bound(len, frame)` bytes. A sequence that fits to the byte is written, as lz4 writes it.
- `lz4.Decompress.Reader` and `brotli.Decompress.Reader` keep every unread byte when a caller asks for more than their 4 KiB buffer holds: `takeDelimiter` and its kin return `error.StreamTooLong` for a longer line, the stream where it was, and the line itself where the stream ends with it.
- The LZ4 block decoder answers a match length of any size on a 32-bit target as on a 64-bit one, with `OutputTooSmall`, or `InvalidStream` where the length itself is past 32 bits.
- `lz4.Decompress.finish` and `lz4.Decompress.Reader` take an input of skippable frames alone as complete, as `lz4.decompress` does.
- `lz4.Compressor.compressBlock` at levels 2 to 12 writes a match longer than 2 GiB as more than one, where the length did not fit. A block of 4 GiB or more, less 256 KiB, whose positions no table holds, is refused with `OutputTooSmall` before it is read, and `compressBlockDestSize` takes no more than that of its input.
- LZ4 levels 3 to 12 compress a linked block (`.previous`, and frames of linked blocks) after one of any length and content, where the two lie apart in memory as where they lie end to end: the history indexed for it is the last 64 KiB of the block before.
- An `lz4.Compressor` block with `.previous` after `setLevel` refers into the block before whichever level wrote it, and decodes: the history a parser goes on from is the last one its own tables hold, and any other block's bytes are indexed for it first.
- `lz4.Compressor.compressBlockDestSize` into an empty output takes and writes nothing at every level, and leaves `.previous` as it was.
- `lz4.decompress` refuses a frame that decodes to more than `out` holds with `OutputTooSmall` where a stored block does not fit, as it does for a compressed one; only `partial` returns a prefix.
- `lzma.Decompress` and `xz.Decompress` calls without room for output take no input past the symbol they hold: a stream decodes, to its exact end, whichever calls had room.
- LZMA and `.lzma` streams that an end marker ends decode into an output of exactly their length, whole and resumable: with the output full, the marker is still read. A stream cut inside it is `Truncated`; `OutputTooSmall` is a stream that goes on.
- `lzma.Decompress` refuses a dictionary of any size past its window with `WindowTooLarge` on 32-bit targets as on 64-bit ones: `lzma.Decompress.windowLength` is `maxInt(usize)` for a dictionary past the address space.
- `lzma.Decompress.Reader` streams with an empty buffer, straight into the caller's slice or writer, and keeps every unread byte when a caller asks for more than its buffer holds: `takeDelimiter` and its kin return `error.StreamTooLong` for a longer line, the stream where it was.
- `xz.Decompress.windowLength` is `maxInt(usize)` for a dictionary the address space does not hold, so on 32-bit targets as everywhere such a block is answered with `need_window`, and `Decompress.Reader` refuses it with `error.WindowTooLarge`.
- `zstd.Compressor` compresses an input past `max_input` with the parameters of `max_input`, whose tables it holds, at every level. With a dictionary, the tables reserved for each size class count the dictionary in. `zstd.Compress` on 32-bit targets sizes its tables for a pledge past the address space as for the largest input.
- `zstd.Compressor.compress` may be called again after `error.OutputTooSmall` whatever the input's length: the next call starts past every index the last one left in the tables.
- `parallel.Decompressor`'s speculative search counts every block it decodes against `work_limit`, 256 bytes each beside their output.
- `snappy.Compress` writes the appended index of every padded stream: a padding chunk that is its header alone is followed by the index, as from `snappy.Compressor`.
- The xz compressors refuse a filter no block header holds, a Delta distance outside 1 to 256 or a branch converter's start off its alignment, with `error.InvalidOptions`; `xz.Filter.valid` tells.
- `snappy.Compressor` at `.best` with a dictionary compresses inputs past 64 KiB on 32-bit targets as on 64-bit ones.
- `snappy.Decompress` reads a stream given in any pieces at every `max_block_size`, 0 included: `Decompress.memory` counts the stream identifier's chunk.
- `xz.Compress.finish` checks `pledged_size` also where a `flush` left the block still going out.
- `zstd.Decompressor.decompressReader` asks its reader for a frame's bytes and no more: with `frames = .one` it returns once a frame shorter than 18 bytes has arrived, where it waited for bytes after it.
- `xz.Decompress.Reader` and `xz.FilterReader` stream and discard with any buffer, an empty one included, and keep every unread byte when a caller asks for more than the buffer holds: `takeDelimiter` and its kin return `error.StreamTooLong`.
- `zstd.Decompress.Reader` and `snappy.Decompress.Reader` keep every unread byte when a caller asks for more than their 4 KiB buffer holds: `takeDelimiter` and its kin return `error.StreamTooLong` for a longer line, the stream where it was.
- `zstd.parallel.Compressor` compresses any amount of input: a worker starts again with empty match tables where its positions pass 1 GiB, as `zstd.Compressor` does.
- `zstd.parallel.Compressor` at levels 16 and up writes a repeat offset its job's history does not hold as the distance itself, whatever the blocks before it.
- `zstd.train.train` and `finalize` make a dictionary from samples whose literals are equally common, records of keys, hashes or compressed bodies behind a shared header, with a literal table a little off equal. A dictionary from other samples can differ by a few bytes from the one 0.5.2 made.
- A zstd `Tuning.hash_log` past 27 works with the `greedy`, `lazy` and `lazy2` strategies, up to the reference encoder's limit for them: 28 to 30, by `search_log`.
- `libz`'s `deflate` answers a flush with nothing new since the last one, and no stronger, with `Z_BUF_ERROR` and writes nothing, as zlib does; it wrote another marker and returned `Z_OK` each time, so a caller that flushes until it stops was never stopped.
- `libz`'s `deflate` goes on after a `deflateParams` that had no output room, with the parameters unchanged as zlib documents, and a flush the output cut short is ended by the next call whatever flush it asks for. `deflateParams` (and `Deflate.setLevel`) changes the parameters at once where no input was taken since the last block, as before the first `deflate`, whether or not there is output room. Once a `Z_FINISH` is under way, any other flush is `Z_STREAM_ERROR`, as in zlib.
- `libz` reads the `gz_header` given to `deflateSetHeader` until the header is written, and writes the one given to `inflateGetHeader` until its `done` is set, and touches neither nor what they point to after that: the caller may free or reuse them. A stream reset with `deflateReset` writes the header with the fields it has when it is written.
- `libz`'s `inflateGetHeader` sets `extra`, `name` and `comment` to null where the member has no such field, as zlib documents; they were left pointing at the caller's unwritten buffers.
- `gdeflate.Decompressor.decompress` and `parallel.Decompressor.inflate` compile for 32-bit targets, wasm32 included, where each used a 64-bit number as a `usize`. The freestanding, 32-bit and big-endian builds in CI reach GDeflate, streaming DEFLATE, the gzip index and the parallel codec.
- `gzip.Index.read` checks every record before it takes memory for the points, so an index that is not one is refused as `InvalidIndex` in the memory it came in.
- `Bcj2`'s reader keeps its unread bytes when asked for more with its buffer full: a search for a delimiter the buffer does not hold is `error.StreamTooLong`, where it lost the bytes and gave the stream's last one. It streams with no buffer too.
- `Decompressor.inflateReader` finishes a raw stream when its last byte is read; it asked the reader for a byte more, and waited for one on a connection kept open.
- `libz`'s `deflateBound` covers a stream whose window is under 32 KiB: a block that outgrows the window is written in codes, up to an eighth longer than its bytes with `Z_FIXED`, and the bound counted stored blocks only. Without a stream it is the smallest window's. A `gz_header` still to be written, as after a `deflateReset`, is counted with the fields it has at the call.
- A `Compressor` given an input longer than its `max_input` cuts it into blocks its tables hold, of 5,000 bytes or more (fewer at levels 10-12 where the data is dense with matches, and compresses), at every level: an output of `bound(in.len)` bytes is always enough.
- `parallel.Decompressor.decompress` decodes each region up to its index point: an index of a stream with a member that starts with an empty block, as one flushed before its first byte does, was refused with `InvalidIndex`.
- `Inflate.Reader` answers a search for a delimiter that its whole buffer does not hold with `error.StreamTooLong`, the bytes unread.
- An `Inflate` with `gzip_fields` gives each stream after a `reset` its own header's fields; a name, comment or extra field was appended to the last stream's, and stayed where the new header had none, or the stream, zlib's, had no gzip header.
- A `Deflate` stream's full flush stays a restart point when `setLevel` changes the matchfinder after it; the new one learned the bytes before the flush and matched into them.
- `gdeflate.Compressor.compress` refuses with `InputTooLarge` an input whose last page would start past the 4 GiB a tile stream's offsets reach (just under 4 GiB of incompressible bytes), where it wrote the offset without its high bits, or stopped a safe build.
- `lzma.Compressor`, `xz.Compressor` and `xz.Decompressor` compile for 32-bit targets, where the encoder's window and the xz index's count were past a `usize`. A dictionary whose tables the address space does not hold is `OutOfMemory` there.
- `brotli.Decompressor` and `brotli.Decompress` compile for 32-bit targets, where a dictionary's address was a 64-bit number used as a `usize`. The freestanding, 32-bit and big-endian builds in CI reach Brotli, bzip2, LZW, BCJ2, Snappy and S2, LZMA and xz.
- `brotli.Compress` without a `size_hint` chooses its match finder at the first block, by what has arrived then, as its option says and the reference does. It chose one before any input, so a stream of 1 MiB or more given in one write at qualities 4-9 decoded, but was not the reference's nor `Compressor`'s.
- A `brotli.Compress` stream that is refused memory is over: every later call returns `OutOfMemory` until `reset`. A call made again went on from a half-taken step, and the stream could end with bytes that were not its input.
- `bzip2.parallel.Decompressor` scans its input for blocks once, whatever streams it holds, and gives its workers none that starts behind what it has read.
- `bzip2.parallel.Decompressor` drops at most four blocks that turn out to be block data, and those already in flight, then decodes the rest on the caller's thread.
- `bzip2.Decompress` and its `Reader` give a block refused at its end the bit `bzip2.Decompressor` gives, however its output is read; read in pieces, the diagnostic named the byte it is in.

## [0.5.2] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it.
- Pins aegis 0.5.1 and ladar 0.1.2.

### Fixed

- The Snappy and S2 stream fuzz property holds the whole-buffer and parallel decoders' `OutputTooSmall` to its cause: their output is the test's 1 MiB, the resumable decoder's window holds any block, and a block declaring more than 1 MiB (under the stream's 4 MiB) was compared as if `OutputTooSmall` were the stream's answer. The stream's answer is the one S2's reader gives, which decodes such a block and refuses it if it is corrupt; given room for what the resumable decoder wrote and one block more, the whole-buffer decoder now must give that answer, and the case the nightly's hardened fuzz found is kept as a regression. The decoders are unchanged.

## [0.5.1] - 2026-12-18

### Changed

- A program that holds the DEFLATE encoder compiles faster: the near-optimal parser's table of distance symbols is set in rows of 128 entries, where each of its 65,536 was set alone, about six seconds of analysis in every such compile. The streams are the same.
- Pins aegis 0.5.0 and ladar 0.1.1.
- Development on preflight 0a1f5b9 and shakedown 0.8.0, and the workflow generated for its ci, release and nightly tiers: a fuzzed property's body runs on `std.testing.io`, the input's own, as shakedown's `Case.io` is gone.
- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.

### Fixed

- `check-sizes` measures each level of each corpus as its own concurrent task on the tool's `std.Io`, as many at a time as the job has cores (`PREFLIGHT_JOBS` where it is held to fewer), the costliest started first, and prints the totals in the order it always has. It measured the 52 totals one after another on one core, about six minutes after its build, and ran out of the ci job's time while every total passed (run 46899732754).
- `lz4.Decompress.reset` and `snappy.Decompress.reset` compile: each assigned `init`'s error union to the decoder, where the buffer and options `init` already took cannot be refused again; neither was called, so neither was compiled. A test resets each after a frame cut short and after one refused.
- `deflate.EngineFor`'s `Parts` writes the types of its `finders` and its near-optimal parser's `path` in place, where they were private types no caller could name (glint Z012); the engine's layout and behaviour are unchanged.
- lz4's literal copy and the hash chains' insertion index slices, where they indexed and sliced a many-item pointer whose bounds no build checks (glint P007): a safe build checks each 8-byte step of the copy, its overrun included, and each chain slot; ReleaseFast compiles as before.

## [0.5.0] - 2026-11-22

### Breaking

- `-Dc-abi` is gone: `libz` (the zlib C stream ABI) is an artifact warp always declares, built only when a step asks for it (`dependency.artifact("z")`). Zig makes a second instance of a package for every distinct set of arguments it is given, so an option that changes what a consumer compiles splits warp in two once two packages depend on it.
- The lz4 HC finder's positions (`lz4.Compressor`'s chains, private) are named for what they are, places on lz4's one virtual axis: `prefix_idx` is `prefix_start`, `end_idx` `indexed_end`, and a view's `dict_idx` `dict_start`.
- `bzip2.Decompress.init` and `bzip2.Decompress.Reader.init` refuse a buffer shorter than `memory` (a reader's also than its 4 KiB) with `error.BufferTooSmall`, as `bzip2.Decompressor.initBuffer` does: the BWT vector comes from the same plan, typed, where the buffer was reinterpreted as `u32`s.
- `xz.Compressor.Error` and `xz.Compress.Error` name `LimitExceeded`: a stream whose index would pass the 16 GiB its footer can name is refused (see Fixed).
- `snappy.Compressor.initBuffer` takes a buffer aligned to its block's alignment (8), where it named 16; its tables are typed parts of one block (`aegis.parts`), each parser's laid over the others', where they were one byte buffer reinterpreted per parser.
- `xz.Compressor.writeIndex(out, end, records, check)` writes the index of the records it is given, which `xz.Compressor.blockRecord` returns for each block as it writes it (`xz.Compressor.Record`), where it read each block's header back from `out[first..end]` and stopped at an assertion on bytes warp had not written. `block` still returns the block's length.
- `lz4.Decompress.init` and `snappy.Decompress.init`, and their `Reader.init` (`lz4.Decompress.Reader.init`, `snappy.Decompress.Reader.init`), refuse a buffer shorter than `memory(...)` (a reader's also than its 4 KiB) with `error.BufferTooSmall` (`InitError`), where it stopped a safe build at an assertion and was undefined behaviour in ReleaseFast, as every `initBuffer` does; snappy's refuses a `max_block_size` past 4 MiB with `InvalidOptions`, and `snappy.decompress` (`DecompressError`) and `snappy.parallel.Decompressor.decompress` do too. `lz4.Decompress.memory` sizes a maximum past a legacy block as one, and `snappy.Decompress.memory` one past 4 MiB as 4 MiB, where a larger value wrapped. The same for DEFLATE's streams: `Inflate.init` refuses a window shorter than `windowLen()` and `Inflate.Reader.init` a buffer shorter than `windowLen() + 4096` (`Inflate.InitError`), both refusing a `window_bits` below 8 or Deflate64 in a container with `InvalidOptions`; `Deflate.Writer.init` refuses a buffer under 4096 bytes; `Deflate.init` and `initBuffer` refuse a `window_bits` below 8 or `hash_bits` outside 8-16 with `InvalidOptions` (`Deflate.InitError`), and `Deflate.memory` is `maxInt(usize)` for them.
- `gdeflate.Compressor.compressPage` refuses a page longer than `tile_size`, and `compress` a stream of more than `max_tiles` tiles, with `error.InputTooLarge`, where a safe build stopped at an assertion and ReleaseFast was undefined behaviour.
- `snappy.streamBound` is `maxInt(usize)` for a stream `validStream` refuses (a zero block size reached `unreachable`) or one past the address space.
- Every `initBuffer` that lays a type out in caller memory refuses a buffer shorter than its `memory(...)` with `error.BufferTooSmall`, where a short buffer stopped a safe build at an assertion and was undefined behaviour in ReleaseFast: `Compressor`, `Deflate`, `gzip.Bgzf`, `parallel.Compressor` and `parallel.Decompressor`, `gdeflate.Compressor`, `lz4.Compressor` and `lz4.Compress`, `snappy.Compressor` and `snappy.Compress`, `zstd.Compressor`, `zstd.Compress`, `zstd.seekable.Writer`, `zstd.parallel.Compressor` and `zstd.parallel.Decompressor`, `lzma.Compressor` and `lzma.Compress`, `bzip2.Decompressor` and `bzip2.parallel.Decompressor`. Each now returns an error union (with `InvalidOptions` beside it where the options are checked, now also for `zstd.parallel` and `bzip2.parallel`, whose options were a precondition); a caller adds `try`. The regions are carved with `std.heap.FixedBufferAllocator`, so a layout that disagreed with `memory` would be refused too; a test gives each type exactly its `memory` and one byte less. They are `Compressor.initBuffer`, `Deflate.initBuffer`, `gzip.Bgzf.initBuffer`, `lz4.Compress.initBuffer`, `lz4.Compressor.initBuffer`, `parallel.Compressor.initBuffer`, `parallel.Decompressor.initBuffer`, `zstd.Compress.initBuffer`, `zstd.Compressor.initBuffer`, `zstd.parallel.Compressor.initBuffer`, `zstd.parallel.Decompressor.initBuffer` and `zstd.seekable.Writer.initBuffer`, each returning `error{BufferTooSmall}!` its type.
- `Compressor.engine` and `Deflate.engine`, private, are `deflate.Engine` as `deflate.EngineFor` makes it for DEFLATE's 32 KiB window: the engine and its matchfinders are generic over the window (GDeflate's reaches 64 KiB, under Added), where `deflate.Engine` was the one engine.
- The type each public field holds is public, where it was private and a caller could not name what the field holds (glint Z012): `Deflate.change` (`Deflate.Change`), `Deflate.closing` (`Deflate.Closing`, with `Deflate.Closing.Stage` and `Deflate.Mode`), `Inflate.tables` (`Inflate.Tables`), `lz4.Compress.phase`, `lz4.Decompress.phase`, `zstd.Compress.phase` and `zstd.Decompress.phase` (each its `Phase`), `lz4.Compressor.dictionary` (`lz4.Compressor.Bound`), `parallel.Compressor.workers` (`parallel.Worker`), `parallel.Decompressor.workers` (`parallel.DecodeWorker`), `zstd.parallel.Compressor.cfg`, `zstd.parallel.Compressor.jobs` and `zstd.parallel.Compressor.workers` (`zstd.parallel.Config`, `Job` and `Worker`) and `zstd.parallel.Decompressor.slots` (`zstd.parallel.Decompressor.Slot`); the same for lzma's, snappy's and xz's `Compress` and `Decompress`, `snappy.Compressor`'s tables (`Work`, `DictTables`, `Pair`) and the bzip2, snappy and xz parallel codecs' workers. Each says in its doc comment that it is the owner's internal state; no field or behaviour changed.

### Added

- `Inflate.Contiguous`, DEFLATE, zlib and gzip decoded into one output the caller owns, which is the stream's own history: no window is kept (the history is the output written so far) and nothing is copied out of the output. `decode(in, limit)` writes at most `limit` more bytes and returns, resumable at any input byte, so a stream of any length decodes in bounded steps with a cancel checked between them (aperture's PNG decoder, in place of a whole-buffer decode for small images and a windowed `Inflate` in bands for large ones). `written()` is the output so far; a stream longer than the output stops at its end with `output_full`. The corpus decodes through it whole and in small steps and pieces.
- GIF's LZW decoding (`warp.lzw`), for aperture's GIF decoder: codes least significant bit first from a literal width of 0 to 8, with clear and end codes, to 12 bits, a full table kept until a clear. `lzw.decompress` decodes a stream whole into the caller's output and returns the bytes read (through the end code's byte, so a GIF's sub-block bytes after it are the caller's) and written; `lzw.Decompress` is resumable in pieces of any size (`decode`, `finish`, `reset`, `ended`) in a fixed state of about 28 KiB, allocating nothing. Acceptance is Wuffs 0.4.0-alpha.12's (`std/lzw`), each refusal with its reason in `lzw.Diagnostic` (`bad_code`, `truncated`, the byte and the output written before), pinned by a captured corpus of 5,622 verdicts (`testdata/lzw-streams.corpus`, trials `warp/lzw`: encoded streams at every literal width and shape, constructed codes, mutated and arbitrary bytes, and Wuffs's own `test/data` vectors), each matched in bytes read, bytes written and output, whole and in pieces; fuzzed against a plain decoder written from Wuffs's rules. TIFF's and compress(1)'s variants wait for a consumer.
- Snappy and S2 blocks (`warp.snappy`) both ways: google/snappy 1.3.1's levels 1 and 2 and klauspost/compress s2 v1.20.3's default, better and best parsers, in the Snappy and the S2 format, with S2 dictionaries (`Dict.parse`, `Dict.make` as `MakeDict`) and `concatBlocks` as `ConcatBlocks`. Every parse is the reference's byte for byte: google's level 1 as its portable build hashes, S2's as its amd64 and arm64 assembly encoders write, each size class included. One stateless decoder for both formats, whose acceptance is google's (Snappy) or S2's (S2), each refusal with its reason in `Diagnostic`. Tested on a captured corpus of 1,511 records (blocks, dictionaries and joins) and 1,595 judged cases (`testdata/snappy-*.corpus`, trials `warp/snappy`): every block written byte for byte and decoded, every verdict matched; fuzzed against a plain decoder in both formats and with a dictionary, and round trips at every parser, format and dictionary. LZ4's match copy moves to `match/copy` and serves both. `snappy-bench` measures it.
- Snappy and S2 streams (the framing format, `sNaPpY` and `S2sTwO`) both ways: `Compressor.compress` writes S2's writer's streams byte for byte at any block size, mode and format, with padding (zeros where S2's are random), uncompressed blocks, and S2's seek index appended or apart; `Compress` (resumable, flushes, skippable chunks, a `Writer`) and `parallel.Compressor` write the same bytes. `decompress`, `Decompress` (resumable at every byte, a `Reader`, `skip`) and `parallel.Decompressor` read both identifiers as S2's reader does. `Index` loads, finds and writes S2's index, and `indexStream` indexes a stream as S2's `IndexStream`; a seek starts at the entry found and skips. Tested on a captured corpus (`testdata/snappy-stream*.corpus`, trials `warp/snappy`): 118 streams of S2's writer at each setting written byte for byte by all three encoders (in pieces and flushed where S2's writer was), their indexes and S2's `IndexStream` and `Find` answers, golang/snappy v1.0.0's and snap 1.1.2's streams decoded, and 337 verdicts of S2's reader matched by all three decoders at every cut; fuzzed (the decoders against each other on any bytes, round trips at any setting through every encoder, the index loader).
- GDeflate (`warp.gdeflate`), the DEFLATE variant DirectStorage 1.1+ and nvCOMP decode on the GPU: tile streams and single pages, compressed by warp's DEFLATE engine at its levels 0-12 (runs of matches at one distance written as one Deflate64 match) and decoded on the CPU (`Decompressor`, about 12 KiB of tables, with a `Diagnostic` naming the tile, byte and reason of a refusal). The engine's parsers hand blocks to any writer, and `deflate/block.zig` chooses a block apart from writing it, so GDeflate's lane writer serializes the same choice DEFLATE's bit writer does. Tested on Microsoft's reference codec's tile streams at levels 1-12 (`testdata/gdeflate.corpus`, built from DirectStorage 32f9411 and NVIDIA's libdeflate 8ba9502 in trials): every one decodes, and every page is what warp's lane writer writes for its blocks and symbols, byte for byte; warp's streams at every level decode through a plain decoder written in the tests, and the reference decodes them; fuzzed against that decoder on arbitrary and mutated pages and streams. `gdeflate-bench` measures it.
- Brotli (RFC 7932) decoding, `warp.brotli`: `Decompressor` (whole-buffer, into the caller's output, no allocation) and `Decompress` (resumable at every byte, with a `Reader`), the large-window extension, raw prefix dictionaries (RFC 9842) and concatenated streams. Acceptance is the reference's (google/brotli 1.2.1), each refusal with its reason in `Diagnostic`, pinned by a captured corpus of 500 streams and 1,475 judged cases. A block switch with one block type, the CVE-2026-111497 class, is refused. `brotli-bench` measures it.
- Brotli encoding (`warp.brotli.Compressor`, `Compress` with a `Writer`, `PreparedDictionary`), warp-dense's port of google/brotli 1.2.1: qualities 0-11, windows 10-24 bits and the large window, modes, block size, size hints, raw prefix dictionaries, flushes and metadata meta-blocks; for the same input and parameters the stream is the reference's byte for byte, whole and streamed, checked over every stream of the captured corpus. The static dictionary's lookup is static data pinned to the reference's. Fuzzed (any input, options, dictionary, flushes and metadata decode to the input) and checked under allocation failure. `brotli-bench` has encoding rows. Encoding allocates per stream, as the reference does.
- GDeflate's matches reach across a page's whole 64 KiB (Deflate64's distance codes 30 and 31): the DEFLATE engine and its matchfinders are generic over the window (`deflate.EngineFor`), DEFLATE's instance unchanged (the same bytes for every level, strategy, dictionary and streamed input checked), GDeflate's compressor owning the 64 KiB one. On the reference's corpus warp's tile streams are no larger than the reference's at levels 4-6 and 10-12 (up to 0.3% smaller), within 0.5% at 2, 3 and 7, and 1.3-2.5% larger at 1, 8 and 9, where warp's levels follow zlib's scale (they were 4.9-7.5% larger).
- xz and LZMA decoding (`warp.xz`, `warp.lzma`): `.xz` streams (blocks of LZMA2 with Delta and the eight branch converters before it, CRC-32, CRC-64 and SHA-256 checks, indexes, padding, concatenated streams), raw LZMA with its properties given apart (a known size with or without an end marker, or the marker alone, as 7z and zip store it), raw LZMA2 and `.lzma` files. Whole-buffer decoders into the caller's output; resumable decoders (`Decompress`, with `Reader`s) over the caller's window, reading input in place so a stream's end is exact; `xz.parallel.Decompressor` decodes blocks with their sizes in workers, straight into their output ranges. Acceptance is liblzma 5.8.4's, each refusal with its reason in `Diagnostic`, pinned by a captured corpus of 131 streams and 1,539 verdicts (`testdata/xz-*.corpus`, captured in trials `warp/xz` from the signed release tarball built with Zig); the resumable and whole-buffer decoders fuzzed against each other. `Crc64Xz` (CRC-64/XZ, slicing-by-8) joins the checksums. `xz-bench` measures it.
- xz and LZMA encoding (`warp.xz.Compressor`, `warp.lzma.Compressor`): `.xz` streams (LZMA2 with the filters before it applied forward, any check, blocks of `block_size`, every block header naming both sizes), raw LZMA with or without an end marker, raw LZMA2 and `.lzma` files, at liblzma's presets 0-9 and `-e` or any setting apart (dictionary, lc/lp/pb, mode, matchfinder, nice length, depth). The encoder is warp's own on warp's matchfinders, which gain a configuration for LZMA (32-bit distances over a window up to 2 GiB, matches from two bytes, with liblzma's hashes and as far back as its window of the dictionary and one more position, as its bt4, hc4 and hc3 find them; DEFLATE's are unchanged), with liblzma 5.8.4's optimal and fast parsers and its LZMA2 chunking. The streams are liblzma's byte for byte: every single stream of the captured corpus (129: `.xz`, `.lzma`, raw LZMA and LZMA2, at each preset, filter chain, check, block size and lc/lp/pb) is written as liblzma wrote it, and on nine Silesia files (86 MB) warp's LZMA2 is liblzma's at every preset 0-9, -6e and -9e (trials `warp/xz`, `zig build trial`). With a `max_input` under 64 KiB the hash table is smaller than liblzma's, and a stream may differ by a few bytes. Resumable encoders (`lzma.Compress`, `xz.Compress`, each with a `Writer`) write the whole-buffer encoder's bytes however the input arrives; `xz.Compress` writes one block without sizes, as `xz` does, or staged blocks with them. `xz.parallel.Compressor` encodes blocks of three dictionaries in workers, as `xz -T` cuts them, writing the whole-buffer encoder's stream. Tested: every corpus input at every preset and format decodes in warp's decoders, std's `.xz` decoder reads warp's streams, the resumable and parallel encoders write the whole-buffer one's bytes (with the window sliding), and a fuzz property over any input and options; liblzma decodes warp's streams (trials `warp/xz`). `xz-bench` has encoding rows.
- The resumable `.xz` decoder sizes its window from each block's header, not before: a block whose dictionary does not fit stops it with `need_window` (`windowNeeded`), and the caller gives a larger window (`setWindow`) or refuses it (`refuseWindow`, `WindowTooLarge` at the block's header). `xz.Decompress.Reader.init(gpa, input, buffer, max_window, options)` allocates the window so, growing it when a later block asks more, up to `max_window`; `deinit` frees it. A block whose header declares its uncompressed size keeps no more history than that, where it is less than the dictionary. A stream whose dictionary is known only from its blocks (xz in zip, method 95) is read without guessing one.
- `xz.FilterReader`: one of xz's filters before LZMA2 (Delta, or a branch converter from its start offset) decoded as a `std.Io.Reader` over another reader, for formats that chain them as coders of their own (7z's Delta and BCJ coders). It runs xz's own converters through the pipe the resumable `.xz` decoder uses (`filter.Pipe`), so a converter's held-back tail stays in one place. Tested on liblzma's filtered streams of the corpus (their LZMA2 decoded alone and read through one reader a filter is the input, each branch converter, a start offset, Delta and a chain of three) and fuzzed (any filter over any bytes, in any pieces, reads as the converter over the whole).
- BCJ2 (`warp.Bcj2`), 7-Zip's x86 branch converter of four streams (main, call, jump and the range-coded bits), decoded as a `std.Io.Reader` over four readers in the shape of `xz.FilterReader`, as 7-Zip 9.20's `Bcj2_Decode` and libarchive read it, its decoded length optional (7-Zip reads no bit for an opcode the output ends at). Tested on a captured corpus of 7-Zip 26.05's streams around generated inputs (`testdata/bcj2.corpus`, trials `warp/src/bcj2_capture.zig`): each decodes to its input whole and in pieces of any size, its length known or not; libarchive 3.8.1's `7zip_bcj2_copy_1.7z` decodes to libarchive's bytes; fuzzed (any four streams read the same in pieces as whole, and a length gives their start).
- bzip2 decoding (`warp.bzip2`): `Decompressor` (whole-buffer, into the caller's output, the largest block's BWT vector taken once), `Decompress` (resumable at every byte in caller memory, with a `Reader`; it reads input in place, so the streams' end is exact at any cut) and `parallel.Decompressor` (blocks found by their magic and decoded in workers, joined in order where each one before ended, with the whole-buffer decoder's output, errors and diagnostics). Concatenated streams as `bzip2 -d` reads them. Acceptance is libbz2 1.0.8's, randomised blocks and its selector limit included, each refusal with its reason in `Diagnostic`, pinned by a captured corpus of 62 streams (libbz2 1.0.8's and 7-Zip 26.05's) and 2,359 verdicts (`testdata/bzip2-*.corpus`, captured in trials `warp/bzip2`); fuzzed across the three decoders. `Crc32Bzip2` (CRC-32/BZIP2, slicing-by-8) joins the checksums. `bzip2-bench` measures it.
- A fuzz property for `gzip.parseHeader`: arbitrary bytes and written headers cut, changed or followed by more are parsed whole, as the parser reads them in pieces, and written back byte for byte, or refused.

### Changed

- warp's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json already declares; the hardened and hardened-tsan legs pass.
- The development build pins preflight ci-standard 9c18016 and shakedown b99b768, the family's target, where it pinned preflight 158c176 and shakedown b168f3a; ci.yml regenerated (`bay dev generate`). Its ensign is raised to 1e6ff3c, where it pinned 9689f8e: the ensign preflight 9c18016 selects.
- The riscv64 suite under QEMU is sized by its recorded durations (`ci/durations.json`, from the release tier's record), where `shards.riscv64` fixed it at four jobs that ran out of their time.
- No `glint-ignore` is left in warp: the kernels' machine instructions (carry-less multiplies, CRC32, the AVX2 byte sums, UDOT) and the LZ copy's optimizer barrier are one seam of their own, `src/kernels/instructions.zig` (glint.json's P007), each one instruction on registers that touches no memory; every error the code holds impossible is an `aegis.assert.never` with its reason, checked in every build; the benchmark generator prints its numbers with `std.fmt.printInt`, which cannot fail.
- The family move: pins aegis f52eabe, ladar ee89780 and ensign 9689f8e (each on that one aegis), and in the development build preflight ci-standard f991816 and shakedown b168f3a; ci.yml regenerated.
- glint 0.8's adoption: the codecs' unchecked code is three seams (glint.json's P007: `src/c.zig`, the zlib C ABI, whole; `src/zstd/copy.zig`, the wild and overlap copies; `src/zstd/match/probe.zig`, the match finders' raw probe), each primitive's precondition (the slack its caller keeps, what may overlap) checked in safe builds. Every other site is on slices and typed parts: brotli's decoder and encoder, the match finders, the shared LZ copy, inflate's copies, lz4, snappy, bzip2 and deflate's sequences over its graph's nodes. A contract property per codec holds it: any bytes decode reading nothing outside the input and writing nothing outside the output, each against an unmapped page, and what each encoder writes decodes back into every output length up to 40 bytes past it; a fast path's slack made one short of what its copies need fails it (zstd's 32, inflate's 273, lz4's and snappy's 32 past a match, brotli's 8 of input). The benchmark pass compares the restructured kernels against v0.4.5 before the next release.
- Pins aegis c8982a8, still 0.2.4: six additive commits after 3c0b13e (the role declarations a linter reads, `lint_rules`), the aegis the development build's preflight selects. Nothing warp calls changed.
- The CPU feature detection the checksum kernels dispatch on is [ladar](https://github.com/pedronaugusto/ladar)'s, a dependency beside aegis; warp's own `cpu.zig` is gone. Which kernel runs is unchanged.
- The README states warp's stability policy (0.x, tracking Zig 0.17.x; a breaking change only in a minor release, with its CHANGELOG entry; a patch release never breaks), names aegis as its one dependency where it said it had none, lists xz, LZMA and GDeflate encoding, and drops the stale W5 line.
- The README states warp's stability policy (0.x, tracking Zig 0.17.x; a breaking change only in a minor release, with its CHANGELOG entry; a patch release never breaks), names its dependencies (aegis, ladar) where it said it had none, lists xz, LZMA and GDeflate encoding, and drops the stale W5 line.
- The table checks left on `std.debug.assert` (brotli's dictionary and lookup, the fixed Huffman table, zstd's state and cell widths, the match finders' configurations) are `aegis.assert.invariant`, as every other contract in warp is.
- aegis 0.3: its contracts are `assert.invariant`, the one always-on assertion, where `assert.pre` and `assert.post` were its other names. Pins aegis breaking-0.3 (7bdb587) and shakedown's port to it.
- Claims that held only in a safe build are checked in every build with aegis's contracts (`invariant`, `never`), where they were `std.debug.assert` or `unreachable` and undefined behaviour in ReleaseFast: the documented preconditions of `snappy.Compressor.chunk` and `snappy.Index.Gather.add`, the encoders' internal preconditions and table invariants (brotli, zstd's FSE, the matchfinders' `reset`), and each `catch unreachable` a caller's sizing or a stream's state rules out. A broken claim stops the program with its message. The asserts in per-byte and per-sequence loops stay as they were.
- Brotli encoding keeps its buffers between streams: a `brotli.Compressor` keeps its encoder between calls, and `brotli.Compress.reset(options)` starts a new stream on the one it has. The ring, the hasher's tables (for the same hasher), the meta-block buffers and the fragment coders' arenas are kept when large enough and grown when not, so a stream the size of one before allocates nothing at qualities 0-3, and from quality 4 only the block splitter's working sets, taken in each meta-block as the reference takes them; its bytes are the reference's, as a fresh encoder's. `Compressor.deinit` now frees them: a `Compressor` that is not deinitialized leaks.
- Adler-32's portable and AArch64 DotProd kernels take the last bytes as one zero-padded block (k·s1 and the block's weighted sums, as a full block's), not byte by byte, and reduce each vector sum before weighting it, so every term of the per-run reduction is bounded; the per-block loops are unchanged. The marked decoder's copy states its contract: the match fits the tokens, and past the window's markers its distance is within what is written.
- An xz block header is read by one parser through `aegis.input.Untrusted`: it takes the bytes the header starts with, reads its length from the first, and returns the header with each number in a type that holds its range (the length in 11 bits, the sizes in 63, as a variable-length integer's nine bytes carry them); a refusal names its reason and byte as before. The decoders and the encoder's index, which reads back the headers it wrote, go through it.
- Re-pinned onto preflight 0.18.0, aegis 0.1.18, shakedown 0.4.18 and ensign 0.3.0, with aegis's safety rules at gate but A009 and A010 (reported). The decoders' states are `aegis.state.Machine`s (DEFLATE's blocks and wrappers, the gzip header, LZ4 and zstd frames, Brotli), each phase changed in one place along an edge checked at compile time; LZ4's and zstd's streaming decoders keep a refusal in `failure` alone. CPU detection keeps its cell in `aegis.Atomic`, contracts on input are `aegis.assert.invariant`, and the benchmarks and the size gate read files through `aegis.own.readFile` with a limit.
- Pins aegis 0.4.0 and ladar 0.1.0.

### Fixed

- `Inflate.decode` (and `Inflate.Reader`) no longer stops a safe build at an assertion, or miscounts the input taken, when a call ends on a full output before reading past bits its buffer carries from an earlier call's input: it handed back every whole byte its bit buffer held, though those bytes were the earlier call's and already counted taken. A call hands back only its own input now and keeps the rest in hand. Found by `Inflate.Contiguous`'s bounded steps; a test feeds a stream a byte at a time with no room, then one byte of it.
- A program that compresses Brotli compiles in about a third of the memory: the encoder's index of the static dictionary (qualities 2-9) is static data, `src/brotli/dictionary_hash.bin`, as the quality 10-11 lookup is, where it was built at comptime and cost each such compile some 2 GiB (uplink's usage example in ReleaseSmall: 3 GiB, 1 GiB now; parley's release compiles of several such programs ran out of memory or time). The tests build the index as the reference does and pin both against the reference's digests.
- The resumable brotli decoder (`brotli.Decompress`, and its `Reader`) carried whole bytes its reader had loaded and not taken from one input to the next: at a byte-aligned meta-block (stored, metadata, or the stream's end) it gave them back to an input that never held them, which stopped a safe build (`r.count >> 3 <= r.pos`, found by the release tier's fuzzing on Windows) and could give back the new input's bytes in their place. Each feed now gives back the whole bytes it loaded before keeping the reader's bits, so a feed carries only a partial byte's. A stream of metadata and stored blocks decoded at every pair of cuts holds it. 0.4.6 and earlier have no brotli decoder.
- An xz stream whose index would pass the 16 GiB its footer can name (more blocks than one stream holds) is refused with `error.LimitExceeded`, where writing its footer was an `@intCast` past 32 bits: a stop in a safe build, undefined behaviour in ReleaseFast. The index's records are an `aegis.bounded.Buffer` held to that limit, as are a DEFLATE index's points (`Index.build`), which its input's length bounds.
- zstd: a block whose literal section is shorter than 32 bytes and placed at the end of a roomy output (an empty or short raw section the block cannot hold in place, or an RLE or Huffman one) no longer takes the fast path for a sequence of no literals, whose 32-byte literal copy read up to 32 bytes past the end of the output buffer: a crafted frame could fault a decode where the output ends at an unmapped page (v0.2.0 to v0.4.5). The bytes read landed past the decoded length, never in what a decode returns. Regression test: a 19-byte frame decoded into an output followed by an unmapped page. 0.4.6 shipped this fix first, released from a line beside main (tag v0.4.6, 2e5e05d, on 0.4.5); main has the same fix and test (79a4611), and 0.4.5's two FSE fixes with their tests (639aed9), so 0.5.0 holds everything 0.4.5 and 0.4.6 shipped.
- `lz4.Compressor.compressBlock` and `compressBlockDestSize` with `.history = .dictionary` on a compressor given no dictionary at `init` write the block over nothing, as `.none` does, where they unwrapped the missing dictionary (a safe build stopped, ReleaseFast was undefined).
- `xz.Compressor` writes each block's check from what `init` accepted: a check id xz reserves set in `options.check` after `init` reached `unreachable` in `block` (a safe build stopped, ReleaseFast was undefined behaviour); `init` still refuses one with `InvalidOptions`.
- The resumable LZMA, LZMA2, `.lzma` and `.xz` decoders given more output room than their window decode a run of at most the window and go on while the room lasts: a run as long as the room wrote past what the window holds before it was copied out, and panicked on the overflow (in safe builds; wrong output in unsafe ones). Found by the resumable decoders' fuzz test.
- `zstd.parallel.Decompressor` and `xz.parallel.Decompressor` are canceled between frames and streams: a run of skippable frames, or of streams with no blocks, reached no cancellation point.
- The asset build tool reads its source through `aegis.own.readFile` with a 1 GiB limit, where std's whole-file read lost a cancel that landed on the file's length.

## [0.4.5] - 2026-10-27

### Security

- zstd: two table descriptions stopped the program in a safe build and were undefined behaviour in ReleaseFast, reachable from any frame, compressed dictionary or Huffman literals section a peer sends. (1) An FSE description whose zero-count repeat codes run into its last seven bytes (eight bytes suffice: `10 fe ff ff ff ff ff ff`): the distance zstd subtracts there is negative, and warp took it unsigned, an integer overflow. (2) A description of log 15 whose one count fills the table (`fa ff 0f`): the count, 32768, was narrowed into 16 bits. The first now reads as zstd 1.5.7's `FSE_readNCount` reads it; the second is refused, the answer zstd's callers give it. Both have tests, and a fuzz target now reads FSE and Huffman descriptions that end their input, the shape the frame-level targets missed.

## [0.4.4] - 2026-10-25

### Added

- Streaming Deflate64 (zip method 9) decoding: `Inflate.Options.format = .deflate64` decodes the extended length and distance codes with a 64 KiB window, through `Inflate.decode` and `Inflate.Reader` on the same engine and state machine as DEFLATE, so a zip entry need not fit in memory. Raw streams only; checkpoints stay DEFLATE's. `Options.windowLen()` gives the window (and, for `Reader`, the buffer less 4096) either format needs. Tested on 48 streams 7-Zip 26.05 writes (`testdata/deflate64.corpus`, captured in trials), whole, streamed at every cut and through the reader, and by a property that the streaming decoder answers as the whole-buffer one on arbitrary and mutated input.
- LZ4 (`warp.lz4`): the block and frame formats both ways at lz4's levels, -65536 to 12 on lz4frame's scale (the fast parser with acceleration, LZ4MID, hash chains with pattern analysis, optimal parsing, `favor_decompression_speed`); the parses are lz4 1.10's, so a block without history is byte for byte `LZ4_compress_fast`'s or `LZ4_compress_HC`'s on every target. Blocks with a bound dictionary, the previous block (as a prefix when contiguous) or given history, and `destSize` filling. Frames with 64 KiB to 4 MiB linked or independent blocks, block and content checksums, content size, dictionary ID, skippable and concatenated frames, and legacy frames both ways. Stateless decoding (`decompressBlock`, `decompress`), resumable `Compress` and `Decompress` with `std.Io` adapters, frame inspection. Tested on lz4 1.10's own blocks (byte identity at every level and budget), frames (every decoder entry) and verdicts on mutated input (`testdata/lz4-*.corpus`, captured in trials), and fuzzed against a plain decoder.
### Fixed

- The zstd decoder places a block's trailing literals that overrun the output (`error.OutputTooSmall`) at its sequence bitstream, as its other faults while executing sequences and the parallel decoder do; it named the sequences header, so the two decoders' diagnostics disagreed (`zstd_parallel_test`'s mutations, found by the release gate's fuzzing).
- The zstd encoder writes a frame into exactly the room the same frame took before. A block of one repeated byte, given less room than a Huffman literals header needs, was stored raw and refused (`error.OutputTooSmall`) where its run of one byte fits: the literals now settle a run before asking for that header (`zstd_encode_test`'s generated round trips, found by the release gate's fuzzing).
- The same in a split block's literals: a sub-block carrying a new Huffman description longer than its literals, given the room its raw literals took, refused the block where the raw section fits; it is stored raw, as when the Huffman body does not fit.
- Development: two tests that ran past the 120 s watchdog on a loaded machine (the 0.4.4 release gate, and on f60f33d alike) do the same checks in bounded pieces: the speculative decoder's truncation test decodes every cut of a 5,000-byte input, not a 20,000-byte one (its work grows with the square of the input), and the zstd encoder's captured size bounds are five tests, a band of levels each, not one over all 29 levels.
- Development: every test runs once. `concurrent`'s root of its own (`src/concurrent_test.zig`, 0.4.3) compiled in the tests of every source file its tests import, as Zig does for each file of a root's module, so `test` ran the codecs' tests twice, and the riscv64 leg's shards, splitting the two roots apart, ran the copies on different shards (the profile's `TestOnTwoShards`, the 2026-10-23 nightly). `src/tests.zig` is the one root; `concurrent`, what ThreadSanitizer runs, builds it with only the tests of the five files whose work is shared between threads.

## [0.4.3] - 2026-10-21

### Fixed

- zstd's parallel decoder refused a block wrong in both its literals and its sequences header for its sequences, where the core refuses it for its literals, which come first: the parallel side read the sequences header before its worker decoded the literals. It now decodes them first where that header is refused, with the table the core decodes them with. Found by the release tier's fuzzing (the 2026-10-21 nightly's campaign, run to its end); both inputs are regressions of the property.

### Changed

- The release tier's ThreadSanitizer run takes `concurrent`, the tests whose work is shared between threads (a root of their own, `src/concurrent_test.zig`; `test` runs both roots), and its fuzz campaign 3,000 inputs a target: with the whole suite and 10,000 they ran past the hosted job's twenty minutes every night since 2026-10-18. The riscv64 leg runs in four shards. The 64 KiB stack test skips under ThreadSanitizer, whose frames are larger.

## [0.4.2] - 2026-10-20

### Changed

- Development: the suite runs under the release tier's hardened profile (`bay hardened`, `bay hardened-fuzz`, `bay hardened-tsan`). shakedown 0.4.12 for development: 0.4.1's simulation watchdog asked for a 64 KiB thread stack, below what libc takes on aarch64 Linux under ThreadSanitizer (`pthread_attr_setstacksize` refused it, an assertion in std), which aborted the parallel zstd tests there.
- Pins aegis 0.1.12, the line's version shakedown 0.4.12 takes.
- Development: the speculative and parallel zstd properties start their decoders' work on the case's own `Io` (shakedown 0.4.13's `Case.io`). Under the fuzzer, `std.testing.io` outlives each input's `std.testing.allocator`, and a group's task freed after its group's await reached the next input's allocator ("corrupted footer metadata"); the decoders were right.

## [0.4.1] - 2026-10-17

### Fixed

- The AVX2 checksum kernels (Adler-32, and CRC-32 and CRC-32C folded with VPCLMULQDQ) faulted in a Debug build on x86-64 Linux: Zig's own x86-64 backend, Debug's default there, keeps 32-byte vectors on a stack it assumes 32-byte aligned and does not realign it, and a kernel picked at run time is entered from code built for the baseline, which aligns it to 16. Under that backend the kernels run only where the target guarantees AVX2; under LLVM, as before, wherever the CPU has it.

## [0.4.0] - 2026-10-14

### Breaking

- Sizes and limits in options are aegis sizes: `Compressor.Options.max_input`, `parallel.Options.chunk_len`, the speculative decoder's `chunk_len` and `search_len`, `zstd.Compressor.Options.max_input`, `zstd.Compress.Options.pledged_size` and `target_block_size`, `zstd.Decompressor.Options.max_window`, `zstd.seekable.Writer.Options.frame_len`, `zstd.parallel.Options.job_len` and `writeSeekable`'s frame length. Defaults read as text (`.literal("128KiB")`).
- `Diagnostic.bit_offset` is an aegis count of bits and `zstd.Diagnostic.offset` one of bytes.
- aegis is a dependency every build fetches, no longer lazy.

### Changed

- glint's aegis rules A001-A005 gated. Pins preflight 0.5.5 for development.

## [0.3.1] - 2026-10-14

### Changed

- Pins aegis 0.1.6.

## [0.3.0] - 2026-10-13

### Breaking

- warp is one module, `warp`: the separate `checksums`, `deflate` and `zstd` modules are gone, and what they held is in `warp` (`warp.Crc32`, `warp.Compressor`, `warp.zstd`). A program compiles only what it calls, so one that only checksums carries no codec. The CPU-feature checksum kernels stay modules of their own inside, since Zig sets CPU features per module.

### Changed

- The benchmarks compare warp with std only: the copies of relic's inflate and CRC-32 and chronicle's CRC-32C they measured against are gone, since both now use warp.

## [0.2.4] - 2026-10-13

### Changed

- The benchmarks run the parallel and speculative rows at 1, 2, 4 and 8 workers on every machine. A test runs the parallel codecs with sixteen workers on an `Io` with no thread, one and two, and checks the same bytes: the tasks the `Io` has no thread for run in place, and no worker waits for another to be scheduled.

## [0.2.3] - 2026-10-13

### Changed

- The benchmarks are `shakedown.bench` programs declared through preflight's `.bench`: `bay bench` and `bay bench-ab` run them, and every measured thing is a row (`family/workload/variant`) in JSONL instead of a printed table. `--runs` is gone (shakedown takes the samples); `--row <prefix>` selects rows. The zstd program keeps its modes as options. Output sizes and the per-connection memory figures are no longer printed; `check-sizes` keeps the sizes.
- Pins aegis 0.1.4, preflight 0.4.3 and shakedown 0.4.0; ensign 0.1.1 reads the benchmarks' arguments.

## [0.2.2] - 2026-10-13

### Removed

- The hosted indicative measurements (`hosted-bench`, `hosted-single-build`, `-Dhosted-*`, the `Indicative x86 measurements` workflow) and the `previous_main` and `integrated_main` pins of warp itself. Under bay every revision of warp builds from the working tree, so the previous-main arm measured the candidate against itself; `bench/main.zig` measures the same rows against std and the code warp replaced.

### Changed

- Pins aegis 0.1.2 and shakedown 0.3.1.

## [0.2.1] - 2026-10-12

### Changed

- Pins aegis 0.1.1, preflight 0.3.4, shakedown 0.2.6 and previous_main 0.1.0.

## [0.2.0] - 2026-10-12

### Breaking

- warp is developed with [bay](https://github.com/pedronaugusto/bay): preflight and shakedown are dev dependencies, and the tests, checks, examples and benchmarks are the development build's (`bay test`, `bay bench`, `bay check-sizes`), and the two pinned earlier revisions of warp that the manual measurements compare against are dev dependencies too. What a project that depends on warp builds is unchanged: the modules, the library, `-Dc-abi` and `addCompressedAsset`.

### Changed

- Level 1 inserts the positions inside a match four at a time, hashing all four before the
  first store; 1 to 2% faster, the bytes unchanged.
- Levels 1 to 9 search every second position after 128 literals in a row without a
  match, every third after 256, and so on to every eighth, and take the positions between
  as literals; a match ends it. The literal run is the builder's, so a stream comes out
  the same however its input arrives. Random bytes are encoded 7 to 9 times as fast (100
  to 110 MB/s become 740 to 960 at levels 1, 3, 6 and 9); the git source tar, Silesia and the captured corpus come out 0.01 to 0.04%
  larger, the tar and Silesia 1 to 3% faster at levels 2 to 9, and the captured corpus,
  which has random and already compressed kinds, 25 to 40% faster at levels 1 to 3.
- The Zstandard row matchfinder (levels 5 to 12 over windows of 2^17 bytes or more) is
  built for each row length it uses, as it is for each minimum match, instead of
  branching on the row length in the search of every position. The output is unchanged;
  levels 6, 7 and 9 encode 4 to 5% faster on Silesia.
- The inflate fast loop makes no call: where a stream is refused, or a match reaches
  into the history, it leaves, and that is dealt with after it with the state written
  back. On x86-64 the state it held across those calls was spilled to the stack in every
  round; the loop's two instances now have 42 and 39 stack operands, from 47 and 62, and
  decode 3% faster. AArch64 is unchanged.
- Level 1 finds no match of three bytes and keeps no table for them: the lookup at every
  position without a longer match cost 5 to 8% of the level's speed (more on data that
  mostly has no matches) for 0.45% of Silesia's output, 0.37% of the captured corpus's
  and 0.002% of the git source tar's. The size gate is unchanged.
- Read the block splitter's observations from the symbol counts the parse keeps, when
  a check is due, instead of making them one literal and match at a time. The blocks,
  and so the bytes, are unchanged at every level; levels 2 to 9 run 1 to 3% faster.
- The greedy and lazy parsers hold the sequence count, the literal run and the check
  counter in locals between checks, and the matchfinder's descriptors beside them.
  The bytes are unchanged.
- Prime the overlap of a parallel Zstandard job at levels 1 to 4 by indexing every third
  position, as a dictionary is indexed, instead of searching it. A few
  hundredths of a percent more output, and about 3% more speed.
- Find the cheapest run items of a dynamic header in one pass, with a sliding window
  over the 11 to 138 zeros an item may cover, rather than trying every count at
  every position, and end empty input at levels 10 to 12 without a path search. The
  bytes are unchanged; small blocks at those levels take a third of the time.
- `zig build check-sizes` reports, per level, the median, 99th percentile and worst
  of each captured input's size over the size recorded for it. The gate is unchanged.
- Choose a long-distance anchor's bucket from the whole 64-byte window, not its
  last bytes, and index the end of every long match in the `fast` and `dfast`
  tables. On Silesia at level 3 with a 128 MiB window the
  output is 0.18% smaller.
- Write an empty DEFLATE block without weighing dynamic codes, and refine a
  dynamic header only when it could still win the block. The bytes are unchanged.
- Select row candidates in 16-entry Zstandard rows with a narrowed compare
  on AArch64; the candidates and their order are unchanged.
- Fill Zstandard Huffman decoding tables weight by weight from symbols sorted by
  weight, and count a description's weights in four histograms.
- Decode Zstandard sequences from whole 8-byte table cells held in registers
  instead of field by field, load the code tables' addresses once per block,
  copy short literal runs and matches in two 16-byte moves whatever their length,
  and build each FSE table in one pass over its states. Decoded bytes are unchanged.
- Prove tiny optimal Zstandard inputs without repeated three-byte sequences
  before preparing match and price tables. The existing entropy and block
  writer still decide their encoded form; dictionaries keep normal search.
- Keep whole-input level-1 matchfinder descriptors local across probes; table
  stores do not reload their hash sizes or pointers. Match selection is unchanged.
- Keep whole-input DEFLATE parsing in its cursor across block boundaries and
  specialize full-window search and decoding bounds. Keep whole-input counts
  and one input bound local to dispatch, and group lazy lookahead. Streaming
  retains its resumable boundaries and smaller-window validation. Decode
  header progress stays local within a call and is saved on every return.
  Optimal-parser scratch stays outside lower-level dispatch; byte and marker
  outputs share the fast loop’s existing stream argument.
- Pins aegis 0.1.0.

### Added

- Independently selectable `checksums`, `deflate` and `zstd` build modules.
  Aggregate and standalone imports share public types and checksum dispatch.
- A deterministic per-level size gate over fixed, hashed standard input snapshots.
- Shared fast Huffman decoding for symbolic history and branchless history resolution.
- `zstd`: whole-buffer compression at levels −131072 through 22, with all
  nine search strategies, adaptive optimal parsing, and block splitting.
  Decoder support includes dictionaries, checksums, concatenated, skippable
  and magicless frames, reader input, partial output and diagnostics.
  Frame inspection and caller-provided compressor storage are available.
- `zstd.Compress` and `zstd.Decompress`: resumable encoding and decoding,
  flush and end-of-input checks, pledged sizes, and `std.Io` writer and
  reader adapters over the same codec engines.
- Bound raw and formatted dictionaries on both encoders, with immutable match
  indexes and encoding entropy; dictionary IDs can be suppressed for prefixes.
  `zstd.train` selects dictionary content by hashed or exact coverage, searches
  segment parameters and finalizes supplied content into a formatted dictionary
  with entropy tables and repeat offsets learned from the samples.
- Sparse long-distance matching on whole-buffer and streaming encoders,
  with a configurable window and deterministic bucket selection across frames.
- `zstd.Compress.Options.target_block_size`: partitions parsed superblocks by
  encoded cost, cuts long literal runs and preserves match and repeat histories.
- `zstd.parallel.Decompressor`: entropy workers with ordered match execution
  and checksums, caller storage and cancellation.
- `zstd.parallel`: ordered compression jobs in one frame, overlap priming,
  rsyncable cuts, reader input and output independent of concurrency;
  parallel independent-frame writers with a bounded seek table.
- `zstd.seekable`: independent-frame output, seek-table validation, frame
  indexing and range reads, with caller storage and checksum verification.
- `Decompressor`: whole-buffer decoding of raw DEFLATE, zlib and gzip (every
  member, or one), from memory or a `std.Io.Reader`, with dictionaries, partial
  output, and the reason and bit offset of every refusal.
- `Compressor`: whole-buffer compression at levels 0 to 12, with
  literal-only, run-length, filtered and fixed-code strategies, dictionaries and gzip headers, in allocated or given memory.
- CRC-32, CRC-32C and Adler-32, running and combined, on folding, CRC32, UDOT
  and AVX2 kernels chosen at run time.
- `gzip.parseHeader` and `gzip.writeHeader` for every header field.
- Near-optimal parsing at levels 10-12, with a configurable pass budget.
- Streaming `Inflate` and `Deflate`, Reader/Writer adapters, every flush mode,
  8-15 bit windows, level changes and retained-history resets.
- Deterministic parallel compression, validated portable seek indexes and
  parallel indexed decompression.
- Unindexed parallel decoding by speculative block discovery and symbolic
  history, with bounded caller storage and wrapper checksum validation.
- Raw Deflate64 decoding and the BGZF writer with virtual offsets.
- Optional zlib C stream ABI, a host build helper for compressed assets,
  and a compression CLI example.
- C retained-history resets, sync points, validation control, decode marks,
  table-use introspection and reusable CRC combine operators.
- Streaming zstd command example under `bench/cli/`.

### Fixed

- Streaming close parses accepted buffered input before the final or flush tail,
  keeping block boundaries stable when pending output fills the caller buffer.
- DEFLATE compressors keep optimal-parser state in their initialization buffer
  only when the configured levels can use it, reducing low-level value size.
- Captured header verdicts retain static reason storage across later calls.
- Explicitly disabling CRC in the target CPU no longer prevents checksum
  kernel modules from assembling; an AArch64 cross-build checks this.
- Near-optimal streaming blocks retain their source bytes across small-window
  slides, and changing level preserves the requested optimization passes.
- Short near-optimal flushes verify prefixes again when more input follows;
  Huffman-only and RLE streams at high levels need no optimal-parser storage.
- C compression bounds include custom gzip headers and small windows, and
  convenience calls report the bytes consumed on short output buffers.
- The parallel compressor refills completed slots while later chunks run.
- C decoding reports progress before an error and supports full-flush recovery.
- Refined dynamic headers use their final item count when choosing a block's code.
- Level 10 considers a fixed-code parse for short blocks.
- C block flushes stop before the final wrapper trailer; C ABI exports are
  compiled for 32-bit targets and CPUs with CRC disabled.
- Bound zstd long-distance warm-up state, avoiding counter overflow on long
  streams, and size its match storage to the physical block capacity.
- Refill parallel zstd compression workers as their ordered output is written,
  retaining the shared wait for input that fits in one batch.
- Zstd compressed block targets prepare entropy once and reuse it across
  partitions. Repeat history is replayed only when a raw partition or a literal
  cut requires it.
- Zstd handles whole-buffer inputs beyond the virtual index range and preserves
  match history and lazy-tree markers when streaming indices normalize.

[Unreleased]: https://github.com/pedronaugusto/warp/compare/v0.8.1...HEAD
[0.8.1]: https://github.com/pedronaugusto/warp/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/pedronaugusto/warp/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/pedronaugusto/warp/compare/v0.6.0...v0.7.0
