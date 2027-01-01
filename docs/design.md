# Design

warp owns DEFLATE, zlib, gzip, Zstandard, LZ4, Snappy and S2 blocks, Brotli, GDeflate, xz/LZMA, bzip2 and LZW, and the family's checksums. Production depends
on std, aegis and ladar (CPU features). Callers provide memory and, for parallel calls,
`std.Io`. Initialization reserves bounded storage; codec calls allocate nothing (Brotli's encoder excepted, below).

## Ownership and layers

`ci/layers.zig` declares the production graph from lowest layer to public root.
The build exports one module, `warp`, and declares two artifacts, `libwarp` and
`libz` (the zlib-compatible C stream interface, `src/c.zig`), built only when a step
asks for them. DEFLATE and Zstandard share one bit writer; every codec shares one
checksum module and its CPU dispatch. Private CRC polynomial operations serve that
module and the C interface.
Bits, checksum kernels and CPU detection support entropy and match search.
DEFLATE encoding and decoding are independent engines. Container owners wrap
those engines; whole-buffer and streaming values share them. Adapters handle
`std.Io.Reader` and `std.Io.Writer`. The compressors that keep their finished
output until it is taken each declare their `Writer`, over one body
(`compress_writer.zig`), which gives it to the output from where it lies, a block or
chunk in one slice. A compressing writer whose call failed, `Deflate.Writer` among
them, fails every later one: the call does not say how much of the input is in the
compressor, and a byte taken again would be in the stream twice. Its interface is
given other calls at the failure, so one that goes on asks nothing. A decoding reader
asks its input through the input's buffer, which says what was taken: a read whose
input failed may be made again and goes on from there, no byte lost or given twice,
and `err` is null, for the stream has not failed. Indexes, BGZF and parallel jobs sit above the
codec values. The optional C interface translates stream operations at that
boundary. `src/warp.zig` exposes supported calls, rather than engine namespaces.
Archive formats (tar, zip, 7z) are hold's, on warp's codecs; HTTP content coding and
WebSocket framing are uplink's; git's object and pack formats are relic's.

The C interface is for a program written for zlib, so its header, `include/zlib.h`, is
part of the `z` artifact: warp's own text over zlib's names, held to the functions by a
test that reads it as Zig. Bits primed into a stream are the encoder's own pending bits,
or the decoder's bits in hand. `inflateBack` decodes into the caller's window as it would
into any output and keeps its own history, one copy of each window: zlib decodes there
in place, over history the output callback must then leave alone. `deflateTune` sets the
bounds the level's parser has (links, a length that ends a search, a length not held
back), and invents none for the one it has not.

Zstandard has independent bits, entropy, match search, block engines and frame
owners beneath `warp.zstd`. It imports no DEFLATE engine. Dictionaries own parsed
entropy tables and borrow their content bytes; compressors index that content
once. Training is an allocation-taking operation outside codec calls.

Brotli has its own bit reader, prefix-code tables, static dictionary and
transforms, and context modes beneath `warp.brotli`; it imports no other codec.
One engine decodes a meta-block's header and commands, generic at comptime over
its reader (unchecked while a 32-byte margin of input remains, checked byte by
byte after it) and its history (the caller's output, or the caller's window
copied out). Units are small enough to restart: one that runs out of input
rolls back to its start with its bytes kept in a 64-byte carry, so streaming
resumes at any byte with no second decoder. The command loop keeps its state in
locals and copies 16 bytes at a time; a long literal block's trees are looked
up by the two bytes before each literal in one table.

Brotli's encoder is the reference's (google/brotli 1.2.1), stage for stage, so
its streams are the reference's byte for byte: the fragment coders of
qualities 0-1, the hashers and lazy parsing of 2-9, the binary-tree finder,
Zopfli parsing and block splitting and clustering of 10-11, each stage a file
beneath `warp.brotli` and layered in `ci/layers.zig`. The static dictionary's
lookup for 10-11 is static data (`dictionary_lut.bin`, pinned against the
reference's and rebuilt in the tests), so no encoder builds it at run time.
Unlike warp's other codecs, an encoder allocates its ring buffer, hashers
and block storage per stream, as the reference does; moving them into memory
taken once is open.

Each whole-buffer decoder owns its tables; its output supplies history. Each
streaming decoder owns progress and borrows its caller window. Encoders own
match tables, sequences, entropy and virtual positions in initialization memory.
DEFLATE optimal-parser state occupies that memory only when the configured levels
can use it; lower levels retain no unused optimal costs or observations.
Whole-input parsers retain their cursor across block boundaries, keep counts
in a local builder, and use one input bound; the greedy and lazy parsers hold
the sequence count, the literal run and the check counter in locals between
checks. The block splitter's observations are read from the counts when a check
is due, not made symbol by symbol. After 128 literals in a row without a match a
parser searches every second position, and so on to every eighth, and takes the
positions between as literals; the run belongs to the builder, so a stream
comes out the same however its input arrives. Dispatch stays beside the builder
so its stores do not alias matchfinder tables. Lazy
lookahead stays in one loop; streaming alone retains a held match between calls
and yields at block boundaries to drain output. Both use the same match
selection and block writer. The optimal parser stays out of ordinary dispatch
so its larger scratch lifetime does not extend into lower-level hot loops.
Whole-input level-1 search also keeps its table descriptors and relative base
local beside the builder, and copies back the base when parsing returns.
Full-window chain searches compile the window bound as a constant.
The decoder selects full-window or bounded-window match checks before entering
the fast loop; ordinary DEFLATE distances are already bounded to 32 KiB by
the alphabet. The register-heavy loop stays out of its resumable phase caller. Header
length decoding keeps its index local and saves progress on every return,
including a truncated unit. Source commits independently preserve input bits.
The fast loop makes no call: a refused stream or a match into the history ends
it with what is left to do, which follows with the state written back, so
nothing the loop holds is kept alive across a call (on x86-64 it would be spilled
to the stack every round). The output adapter says whether a match reaches the
output, copies it, or copies it from the history out of line. Smaller streaming
windows retain explicit distance checks.
Parallel values own worker storage and ordered job state. ladar holds the process's
one detected feature set. There is no shared mutable codec state.

Each resumable decoder's phase is an `aegis.state.Machine`, and so is the phase
of the LZ4, Snappy, zstd, LZMA and .xz compressors: the edges are declared
beside the phases, and one function per coder changes the phase, along an edge
named by its phase and event, checked as it compiles and a plain store at run
time. LZ4's and zstd's frame decoders keep a refusal apart from the phase, and
answer it to every later call.

`detect` tells a stream's codec from the signature its format begins with, and
answers for no format without one: one pair of bytes in a thousand passes for a zlib header,
text among them, and a wrong answer would be a stream refused as corrupt. Where the
bytes end before the answer it says how many it needs, so a caller peeks no more than
that. zstd and LZ4 share their skippable frames, so those are read past, and only the
two are looked for after one. `AnyReader` is that answer and a union of the codecs' own
readers: it hands out the one it made, so a byte passes through nothing more than it
would had the caller named the codec, and only the memory of the codec found is taken.
The input is looked at through its own buffer and not consumed, so what is no codec's is
still the caller's to read. A zstd stream's frames each name a window, and only
their headers say which, so its reader there is `zstd.GrowingReader`: it reads each
header before the resumable decoder does and swaps the window between frames, where
no history is kept.

GDeflate is DEFLATE's engine with another bit layout beneath `warp.gdeflate`.
The engine is generic over its window (`deflate.EngineFor`): DEFLATE's 32 KiB
keeps its matchfinders' positions in 16 bits, and GDeflate's compressor owns
the 64 KiB instance, whose positions are 32 bits, so its matches reach across
a whole page. Both share one distance alphabet, Deflate64's 32 codes, and one
block writer; DEFLATE never counts codes 30 and 31, so its codes, costs and
bytes are what they were.
The parsers hand each finished block to a writer: DEFLATE's bit writer, or
GDeflate's lane writer, which serializes the block the engine chose
(`deflate/block.zig`'s `choose`: kind, code and header, with the format's own
stored cost) into 32 lanes, playing the decoder's reader to reserve each lane's
next word. The page decoder uses DEFLATE's table builder at Deflate64's sizes;
its round loop, with a pending match per lane, is GDeflate's own. A pending
match's source always lies before its place, and every other pending match's
place after it, so a copy reads only written output. The tile stream and its
offsets are checked before any page is decoded.

bzip2 has its own MSB-first bit reader, code tables and engine beneath
`warp.bzip2`, and imports only its CRC from the checksum layer. The code
tables are libbz2 1.0.8's limits, bases and permutation, built as it builds
them, with a 10-bit root table that replays its decode loop, so a code
decodes or is refused as there whatever its lengths. The engine is an
`aegis.state.Machine` of small units (a header field, a selector, a step of
a code length, one symbol); a unit that runs out of input rolls back, so the
whole-buffer, resumable and parallel decoders run one engine. The resumable
decoder reads its input in place and stages only a unit cut short (at most
57 bits), so it never takes a byte past the streams. A block depends on
nothing before it but where it starts, so the parallel decoder's workers
decode candidates found by the block magic, and the caller's thread joins a
block only where the previous one ended, checking the bounds of the stream's
level the worker could not know; headers, ends and refused blocks are
decoded there by the same engine. The block's CRC is a slicing-by-8 pass
over its output, not folded per byte.

bzip2 has no specification but libbz2 1.0.8, so the encoder's streams are
1.0.8's: where a block ends, how many code tables it has, how they are fitted
and which of several best codes is taken all change the bytes, and are its
choices. The sort does not change them, and is not its. 1.0.8 compares
rotations and, past a work limit, starts again with a sorter that doubles; warp
sorts by induction, linear in time and in memory for every block, so there is
no limit to set and no input to fear. Sorting suffixes orders rotations only
where the string starts at its least rotation and does not repeat; the encoder
finds that rotation, turns the block to it and, where the block is one string
said over and over, sorts that string alone. One thing follows from the sort:
which of several equal rotations is named as the block's own. The last is
named here, and 1.0.8 names whichever its sort left there, most often the last
too: to name the same always would be to run its sort. The field is 24 bits,
and no other bit of the stream follows from it.

A block takes three arrays. The sort needs all of them; afterwards its buckets
hold the symbols and the suffix array the coded bits, so a block is coded where
it was sorted. Blocks end inside a byte: the resumable encoder starts the next
block's words with the bits left over, and the parallel one, whose workers
cannot know them, shifts each block's words into place. The run-length stage
decides where a block ends, so it stays on the calling thread, which fills a
worker's block and hands it over; the whole-buffer encoder is the resumable one
given everything at once.

LZMA has its range decoder, engine and streaming core beneath `warp.lzma`, and
`warp.xz` the container, its filters and its parallel decoder above it; both
import only CRC-32 and CRC-64 from the checksum layer. The engine is generic
over its window: the whole-buffer decoders write into the caller's output,
which is the dictionary, and the resumable ones into a ring of the dictionary
in the caller's memory. A symbol runs unchecked while 20 input bytes remain
(the most one reads) and the window has room for the longest match; past
either it runs careful, logging the probabilities it changes so a symbol the
input cuts short is undone whole, and a match the output cuts short waits.
The resumable decoders read input in place and stage only such a symbol, so
a stream's end is exact. Filters undo blocks in place in the whole-buffer
decoder and through a pipe in the resumable one, where each converter holds
back the tail it cannot convert yet, as liblzma's do. Every check is
liblzma's, in its order, including its dictionary (at least 4 KiB, rounded
to 16 bytes), which decides which distances are valid.

The LZMA encoder has no matchfinder of its own: warp's binary trees and hash
chains take a configuration (a window up to 2 GiB with 32-bit distances, and
matches from two bytes found through a table of the latest position per two
bytes, as liblzma's bt4, hc4 and hc3 find them), and DEFLATE's instances are
unchanged. The LZMA configuration hashes as liblzma does, reaches as its
window of the dictionary and one more position does (to a match exactly the
dictionary back, whose slot is the searched position's: the chain or tree
ends there), and hc3 searches the input's last three bytes; so the matches
are liblzma's. Over them run liblzma's price-based optimal parser and its
fast parser, line for line, with its price tables refreshed as it refreshes
them (a length's before its bits are coded), so the streams are its streams;
a path position no path has reached reads as on liblzma's first stream, so
the output never depends on an earlier one. The range coder writes the
caller's output in place and counts what does not fit, so an LZMA2 chunk is
coded where it will stand, its header written once its sizes are known (or
the chunk stored where coding does not shrink it), and a `.xz` block's
LZMA2 is written after room for its header, moved up if the header is
shorter; the index is read back from the headers. The resumable encoders
keep a window of the dictionary and a stage, run the parser only while its
lookahead is in the window, and count a chunk by the coder's position, not
the window's, so a slide never moves what the chunk header says; they write
the whole-buffer encoder's bytes. The parallel encoder gives each worker a
block and its own buffer and writes the blocks in order.

LZW is one decoder and one encoder over the variants that have a clear and an end
code. They differ in how codes lie in bytes and in whether codes widen one code
early, so those are options with GIF's as defaults, not codecs apart. The bit order is
chosen once a call and compiled into the loop; the early change is where the next
widening is, a number both loops compare the next code with anyway. The encoder counts
codes as the decoder does, by the same function, and finds a string by the code before
it and its last byte in a table twice as long as the codes, cleared with the codes: at
most eight bytes cleared for each code written. It clears as soon as the table is full,
so no code is ever written that a decoder could size differently.

LZ4 has its own block engine, parsers and frame owners beneath `warp.lz4`, and
no entropy stage: it imports neither the bit layer nor the Huffman builders.
The block decoder holds no state, so the whole-buffer frame decoder is a
function over the caller's output. One `Compressor` owns the match state of its
level band (the fast table, LZ4MID's two tables, the hash chains and the
optimal parser's costs share one `Chains`), a bound dictionary's tables, and
the last block's input for linked blocks. Positions are virtual and continue
across calls: an entry older than the call stands for its first byte, as a
cleared table's zero does for lz4, so the parses are lz4's and a call clears
nothing. The fast loop of the block decoder takes a sequence whole only while
its 16- and 32-byte stores stay inside both buffers, and otherwise leaves it
to a careful loop that checks every bound, one sequence at a time.

A frame's independent blocks are coded by workers, as Snappy's and xz's are. The
parallel encoder is the frame's own pieces (`writeStart`, `frameBlock`, `writeEnd`) in
order, so its bytes are the whole-buffer encoder's; linked blocks are refused, since
each is parsed over the one before. The parallel decoder has no lengths to place a
block by, as Snappy's has: it takes every block but a frame's last for a whole one and
checks that when the block comes in, so a frame flushed midway costs at most a block for
each worker before the whole-buffer decoder takes over. The content checksum has one
order, so the calling thread keeps it, over blocks it has already received.

Snappy and S2 share one block decoder and one set of element writers beneath
`warp.snappy`; S2 is Snappy with more elements, so the format is an option of
each, not a codec apart. The parsers are one file each: google's two levels
(`reference`) and S2's three modes (`fast`, `better`, `best`), each S2 mode
with its dictionary parse beside its plain one. google and S2 split long
copies and choose copy forms differently, and S2's assembly encoders differ by
block size class, so `emit` keeps each reference's writers, the class a
comptime parameter. One `Compressor` owns its parser's tables and a
dictionary's, made once. The decoder is one checked loop: literals stored 16
bytes at once and copies through LZ4's `copyMatch` (shared in `match/copy`)
where the output has room, every element's bounds checked before it is
written. A match that may end where the output does is copied by
`match/copy`'s `copyExact` in every codec whose careful path meets long ones:
it writes nothing past the match, and a match over itself doubles with each
copy.

Streams sit above blocks: `frame` (chunks, identifiers, masked CRC-32C,
S2's bounds) and `Index` (S2's seek index: gathered as S2's writer gathers
it, written, loaded, searched) beneath the `Compressor`'s whole-buffer
stream, `streams` (the chunk reading of S2's reader, in S2's order of
checks, shared by every decoder) and the resumable and parallel coders. A
stream's blocks are independent, so the resumable encoder stages one block
at most (a whole one given at once is compressed from where it lies) and the
parallel one hands blocks to workers, both writing the whole-buffer stream;
the parallel decoder reads the chunks on the caller's thread and
decodes each block into its range of the output, falling back to the
whole-buffer decoder for any refusal so the answer is always its own. The
index of a whole-buffer stream is gathered by reading back its own chunks,
so no entry storage is held; the resumable encoder keeps its entries.

## Decisions

Scope is set by the best implementation of each format in any language: what its reference library does, warp
does, and what it refuses or leaves experimental, warp leaves out. Speed targets are measured against the fastest
implementations in private trials, never in this repository; they steer work and do not block a landing.

- **Acceptance is the reference's.** Each decoder accepts exactly what its format's reference accepts and refuses
  what it refuses, for the same reason, pinned by a captured differential corpus: zlib 1.3.1's inflate (header and
  trailer checks always on), zstd 1.5.7, lz4 1.10, google/brotli 1.2.1, libbz2 1.0.8, liblzma 5.8.4, google's
  Snappy decoder and S2's. One deliberate difference: LZ4 blocks that break only the encoder's end-of-block rules are
  accepted, because the reference's answer there depends on the caller's spare output and warp's never does. Another:
  a zstd Huffman stream that does not end with its last literal's last bit is refused under every table, where the
  reference's two-symbol table does not ask.
- **Output sizes.** DEFLATE: per level, each standard corpus's total no larger than zlib's, the one size gate in CI.
  zstd: within 0.5% of the reference per level. LZ4, Brotli, xz/LZMA, Snappy and S2 write their reference's bytes, so
  their ratio is the reference's by construction and the captured streams pin the encoders. GDeflate's lane writer
  re-serializes the reference's decoded symbols to its exact bytes, so the layout is the format and not only what
  one decoder reads; its parser is DEFLATE's own.
- **One engine per direction**, whole-buffer calls on the caller's slices and streaming values around the same
  engine; sans-I/O engines with `std.Io.Reader`/`Writer` adapters on top, and only parallel calls take an `Io`.
- **Safe at the buffer's end.** A fast loop never reads outside its input or writes outside its output; a careful
  loop takes the tail. Margins (`inflate_margin`) are speed hints, never conditions of safety.
- **Zero allocations per call.** State is caller-held; `memory(options)` is exact; `init(gpa, …)` allocates once and
  `initBuffer` takes the caller's memory. A call clears nothing: positions are virtual and continue across calls,
  so setup is O(input), never O(table). Brotli's encoder alone keeps the reference's per-stream buffers (its q10–11
  buffers depend on the input), reused across streams by `reset`.
- **Determinism.** Output depends on input, options, dictionary and flush points only; never on chunking, CPU,
  kernel or worker count (parallel zstd writes the same frame for any worker count). One exception is the reference's:
  a Brotli stream given no `size_hint` takes what has arrived at its first block for one. gzip headers default to
  MTIME 0 and OS 255.
- **Levels are numbers** on each format's own scale: DEFLATE 0 stored, 1–9 zlib's, 10–12 the near-optimal band
  (13–15 mean 12), default 6, compared with others at equal output size, not equal level number; zstd −131072..22
  (default 3); LZ4 −65536..12 on lz4frame's scale (default 1); Brotli 0–11 (default 11); xz presets 0–9 and extreme;
  Snappy's levels 1–2 and S2's fast, better and best.
- **Checksums** CRC-32, CRC-32C, Adler-32, CRC-32/BZIP2 and CRC-64/XZ, behind one CPU dispatch with folding kernels
  per feature module; XXH32 and XXH64, LZ4's and zstd's, beside them, counting in 64 bits on every target.
- **DEFLATE for RFC 7692:** raw streams, `sync` flush, window bits 8–15 on both sides, `reset(.keep_history)` for
  context takeover, and dictionary priming so a connection keeps only its 2^w history.
- **Defaults that follow the format's tools:** every gzip member decoded (`members = .one` stops after the first);
  zstd's `max_window` 128 MiB, the reference's decode limit; LZ4 frames as the `lz4` command writes them (4 MiB
  independent blocks, content checksum); Brotli and bzip2 read one stream or all concatenated ones (`streams`).
- **Out of scope:** archive containers; zstd's pre-1.0 legacy formats, its
  C ABI and sequence-level API; Brotli's serialized shared dictionaries (experimental in the reference) and several
  prefix dictionaries in one stream; S2's LZ4 converters and self-extracting archives; GPU decoding of GDeflate;
  lzip and 7z's BCJ2 (a 7z coder over several inputs, hold's); raw token APIs; zlib's `gz` functions (files, through
  the C library); compression at comptime (the build step runs a host program).

## Invariants

- Fast loops run only with checked input and output margins. Tail loops check
  each access. Spare caller output improves speed without changing acceptance.
- Headers, dictionaries, checksum trailers, offsets and declared lengths are
  validated. Diagnostics identify the failed structure and its position, in bits
  for DEFLATE and in bytes for zstd, each an aegis unit so the two never mix.
- Sizes and limits a caller sets are aegis sizes at the API; the engines keep
  their lengths as `usize` inside, where a typed value would cost the measured
  loops and buy nothing a slice bound does not already check.
- Output depends on input, options, dictionary and flush boundaries. Chunking,
  CPU dispatch and configured worker counts do not change its bytes.
- Search depth, windows, blocks, descriptors and queues are bounded. Jobs are
  joined on cancellation and failures before the value can be reused.
- `memory(options)` describes caller-storage requirements. Values initialized
  in a supplied buffer free nothing; allocated values retain their allocator.
- Kernel modules enable their required instructions independently of the
  consumer baseline. Dispatch selects them only when runtime detection permits;
  portable CRC and Adler kernels remain available. They are the only modules
  beside `warp`, which is one module for every codec: Zig sets CPU features per
  module, not per function, so code built with extra instructions needs a module
  of its own. They fold into `warp` when Zig can enable features per function.

## Extended operations

Checkpoints capture owned history, bit position and wrapper progress. Index
construction validates the stream; indexed parallel decoding checks each region
against its next checkpoint. Unindexed parallel decoding discovers candidate
block boundaries and emits symbolic history references. Marker and byte output
share the fast Huffman loop and match copies. Bounded batches retain cancellation
points. The coordinator accepts only boundaries
connected to the actual stream, resolves literals and history markers through
one byte table, and checks trailers. Exhausted search bounds and partial output use the core decoder.

Deflate64 parameterizes the shared decoder's alphabet and window, whole-buffer
and streamed: the streaming value holds the tables of its format's alphabet and
runs the same wrapper machine. BGZF writes
bounded complete gzip members with virtual offsets. Additional optimal parsing
passes reuse discovered matches. Compressed build assets use a host executable
and return a build `LazyPath`.

Zstandard sequence tables keep each cell as one 8-byte word. The sequence loop
holds the three cells of a sequence whole in registers and takes their fields
apart by shifts, reads the tables' addresses once per block, resolves repeat
offsets in its decode step, and copies the literals and the match of a short
sequence in two 16-byte moves whatever their length. FSE tables are built in a
single pass over their states. Single-symbol Huffman tables are filled weight by
weight from symbols sorted by weight, so that every weight's cells take one kind
of store. Where no Huffman code is longer than 11 bits, four streams are decoded in
batches of five lookups each to a reload: one comparison of what is left of the
input and the output, before a batch, stands for every bound in it, and the bits
taken from a stream's word are counted by the zeros below a 1 set under its last
byte. Long-distance anchors choose their bucket from the whole window's hash,
not its last bytes, and the ends of long matches are indexed in the `fast` and
`dfast` tables, which index only what they scan.

DEFLATE writes a block with nothing in it as the fixed code's end of block. A
dynamic header is refined only where it could still win the block, and its run
items are priced in one pass with a sliding window over the zeros an item may
cover.

Tiny optimal whole-buffer Zstandard inputs without a dictionary first receive
a bounded exact repeat check. When no three-byte sequence repeats, no match is
possible: the same entropy and block writer consume a literal-only sequence
store without preparing search tables or prices. Hash collisions only cause
exact comparisons; the proof includes overlapping repeats and the final triple.

Zstandard long matching samples a bounded retained window. Parallel compression
writes ordered overlapping jobs in one frame; rsyncable mode chooses stable job
cuts. Seekable output writes independent frames and a validated seek table.
Pipelined decoding prepares block entropy in workers and executes history in
order. Superblock targets partition encoded cost with shared entropy tables.

## Validation

Captured frames and malformed inputs provide differential format checks.
The standard library supplies independent decoding and DEFLATE encoding oracles.
Properties cover round trips, chunk boundaries, dictionaries, resets, concurrency,
partial output, determinism and allocation failures using shakedown. Cross-build
fixtures exercise freestanding, big-endian, 32-bit, CRC-disabled and C-interface
calls. Size gates compare aggregate totals; single-input tails are reported.
Benchmarks compile in CI; timing evidence is measured separately.

A package cannot pin itself as a baseline: bay builds every revision of the package
under development from its working tree. A candidate is measured against an earlier commit
with preflight's `bench-ab`, which builds the base from its own checkout; the programs
are `shakedown.bench` rows declared through `.bench`, one row per measured thing, so
`bay bench` and `bay bench-ab` run them. Output sizes are `check-sizes`', not rows.
