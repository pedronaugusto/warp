//! One deterministic size gate: totals per level and standard corpus, each at
//! or below its captured limit. The captured inputs also say, per level, how
//! each input compares with the size recorded for it: the median, the 99th
//! percentile and the worst.
const std = @import("std");
const aegis = @import("aegis");
const warp = @import("warp");
const captured = @import("captured");

const File = struct { parts: []const []const u8, length: usize, sha256: []const u8 };
const Corpus = struct { name: []const u8, files: []const File, limits: [13]u64 };

/// The most the gate reads of one file: the manifest or a corpus part.
const file_limit: aegis.units.Bytes(u64) = .fromRaw(1 << 30);

/// A corpus read whole: its inputs, and for the captured one each input's
/// recorded sizes and name.
const Loaded = struct {
    definition: Corpus,
    inputs: []const []const u8,
    reference: []const [levels]u64,
    specs: []const []const u8,
    largest: usize,
};

/// One level's total on one corpus, and the per-input summary where sizes
/// are recorded.
const Outcome = struct { total: u64, summary: ?Summary };

/// A level of a corpus: the gate's unit of work.
const Job = struct { corpus: u16, level: u4 };

/// What every job reads, and a slot per corpus and level for its outcome.
/// Each total is independent of every other: jobs share nothing else.
const Work = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    corpora: []const Loaded,
    outcomes: []anyerror!Outcome,
    /// The jobs that may run at once, each holding one until it ends.
    running: std.Io.Semaphore,

    fn run(w: *Work, job: Job) void {
        defer w.running.post(w.io);
        w.outcomes[slot(job.corpus, job.level)] = w.measure(job);
    }

    fn measure(w: *Work, job: Job) !Outcome {
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const corpus = w.corpora[job.corpus];
        const output = try a.alloc(u8, warp.Compressor.bound(corpus.largest, .{}));
        var encoder = try warp.Compressor.init(a, .{ .level = job.level });
        defer encoder.deinit();
        var total: u64 = 0;
        const ratios = try a.alloc(f64, corpus.reference.len);
        for (corpus.inputs, 0..) |input, i| {
            const size = try encoder.compress(input, output, .{});
            total += size;
            if (job.level != 0 and ratios.len != 0) ratios[i] = @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(corpus.reference[i][job.level - 1]));
        }
        return .{ .total = total, .summary = if (job.level != 0 and ratios.len != 0) summarize(ratios) else null };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const manifest = try aegis.own.readFile(init.io, std.Io.Dir.cwd(), "testdata/standard.json", arena, file_limit);
    const parsed = try std.json.parseFromSlice([]const Corpus, arena, manifest, .{});
    const corpora = try arena.alloc(Loaded, parsed.value.len);
    for (parsed.value, corpora) |definition, *corpus| corpus.* = try load(arena, init.io, definition);

    // Every level of every corpus is a job, run concurrently on the tool's Io
    // as many at a time as the job may use cores, the costliest started first
    // (a level's cost grows with the level and with the corpus's bytes): the
    // last to end is then a short one, and no core waits on a long total begun
    // late.
    const queue = try arena.alloc(Job, corpora.len * per_corpus);
    for (corpora, 0..) |_, c| for (0..per_corpus) |level| {
        queue[slot(c, level)] = .{ .corpus = @intCast(c), .level = @intCast(level) };
    };
    std.mem.sort(Job, queue, corpora, costlier);
    const outcomes = try arena.alloc(anyerror!Outcome, queue.len);
    // A level no job wrote fails the gate, never reads as a total.
    @memset(outcomes, error.NotMeasured);
    var work: Work = .{ .gpa = init.gpa, .io = init.io, .corpora = corpora, .outcomes = outcomes, .running = .{ .permits = try running(init.environ_map) } };
    var group: std.Io.Group = .init;
    defer group.cancel(init.io);
    for (queue) |job| {
        try work.running.wait(init.io);
        try group.concurrent(init.io, Work.run, .{ &work, job });
    }
    try group.await(init.io);

    var progress_buffer: [4096]u8 = undefined;
    var progress = std.Io.File.stderr().writerStreaming(init.io, &progress_buffer);
    var failed = false;
    for (corpora, 0..) |corpus, c| for (corpus.definition.limits, 0..) |limit, level| {
        const outcome = try outcomes[slot(c, level)];
        try progress.interface.print("size {s} L{d}: {d} <= {d} {s}\n", .{ corpus.definition.name, level, outcome.total, limit, if (outcome.total <= limit) "pass" else "FAIL" });
        if (outcome.summary) |summary| try progress.interface.print("  per input against the recorded size: median {d:.4} p99 {d:.4} worst {d:.4} ({s})\n", .{ summary.median, summary.p99, summary.worst, corpus.specs[summary.worst_index] });
        failed = failed or outcome.total > limit;
    };
    try progress.interface.flush();
    if (failed) return error.SizeRegression;
}

/// The levels each corpus is held to: 0 through 12.
const per_corpus = @typeInfo(@FieldType(Corpus, "limits")).array.len;

/// Where the outcome of a corpus's level goes.
fn slot(corpus: usize, level: usize) usize {
    return corpus * per_corpus + level;
}

/// Whether `a` is the longer job: its level's cost on its corpus's bytes.
fn costlier(corpora: []const Loaded, a: Job, b: Job) bool {
    return cost(corpora, a) > cost(corpora, b);
}

fn cost(corpora: []const Loaded, job: Job) u64 {
    return (@as(u64, job.level) + 1) * bytesOf(corpora[job.corpus]);
}

/// The jobs to run at once: as many as `PREFLIGHT_JOBS` allows, where the build
/// that runs the gate is held to fewer than the machine's cores, or one per core.
fn running(environ: *const std.process.Environ.Map) !usize {
    if (environ.get("PREFLIGHT_JOBS")) |text| if (text.len != 0) {
        const count = std.fmt.parseUnsigned(usize, text, 10) catch return error.InvalidJobs;
        if (count == 0) return error.InvalidJobs;
        return count;
    };
    return std.Thread.getCpuCount() catch 1;
}

fn bytesOf(corpus: Loaded) usize {
    var total: usize = 0;
    for (corpus.inputs) |input| total += input.len;
    return total;
}

fn load(a: std.mem.Allocator, io: std.Io, definition: Corpus) !Loaded {
    var inputs: std.ArrayList([]const u8) = .empty;
    var reference: std.ArrayList([levels]u64) = .empty;
    var specs: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, definition.name, "captured")) {
        var records = (try captured.Corpus.parse(captured.sizes)).records();
        while (records.next()) |record| {
            try inputs.append(a, try captured.input(a, record.fields[0]));
            try specs.append(a, record.fields[0]);
            try reference.append(a, try recordedSizes(record.fields[1]));
        }
    } else for (definition.files) |file| {
        const bytes = try read(a, io, file);
        if (std.mem.eql(u8, definition.name, "loose-git")) {
            try objects(a, bytes, &inputs);
        } else try inputs.append(a, bytes);
    }
    var largest: usize = 0;
    for (inputs.items) |input| largest = @max(largest, input.len);
    return .{ .definition = definition, .inputs = inputs.items, .reference = reference.items, .specs = specs.items, .largest = largest };
}

/// The levels the recorded sizes cover: 1 through 12.
const levels = 12;

fn recordedSizes(text: []const u8) ![levels]u64 {
    var sizes: [levels]u64 = undefined;
    var fields = std.mem.tokenizeScalar(u8, text, ' ');
    for (&sizes) |*size| size.* = try std.fmt.parseInt(u64, fields.next() orelse return error.BadCorpus, 10);
    return sizes;
}

/// Each input's size over the recorded one: the median, the 99th percentile
/// and the worst case, and which input that is.
const Summary = struct { median: f64, p99: f64, worst: f64, worst_index: usize };

fn summarize(ratios: []const f64) Summary {
    var order: [4096]u16 = undefined;
    const sorted = order[0..ratios.len];
    for (sorted, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u16, sorted, ratios, struct {
        fn less(r: []const f64, a: u16, b: u16) bool {
            return r[a] < r[b];
        }
    }.less);
    const worst = sorted[sorted.len - 1];
    return .{ .median = ratios[sorted[sorted.len / 2]], .p99 = ratios[sorted[sorted.len * 99 / 100]], .worst = ratios[worst], .worst_index = worst };
}

/// Transport compression changes no input: every decoded byte is hashed.
fn read(a: std.mem.Allocator, io: std.Io, file: File) ![]u8 {
    var compressed: std.ArrayList(u8) = .empty;
    for (file.parts) |part| {
        const piece = try aegis.own.readFile(io, std.Io.Dir.cwd(), part, a, file_limit);
        try compressed.appendSlice(a, piece);
    }
    const output = try a.alloc(u8, file.length);
    const decoder = try a.create(warp.zstd.Decompressor);
    decoder.* = .init;
    const result = try decoder.decompress(compressed.items, output, .{});
    if (result.in_len != compressed.items.len or result.out_len != output.len) return error.BadCorpus;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(output, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, file.sha256)) return error.CorpusMismatch;
    return output;
}

/// The snapshot's objects retain their loose-object header and NUL.
fn objects(a: std.mem.Allocator, bytes: []const u8, inputs: *std.ArrayList([]const u8)) !void {
    var at: usize = 0;
    while (at < bytes.len) {
        const end = std.mem.findScalarPos(u8, bytes, at, '\n') orelse return error.BadCorpus;
        var fields = std.mem.splitScalar(u8, bytes[at..end], ' ');
        _ = fields.next() orelse return error.BadCorpus;
        const kind = fields.next() orelse return error.BadCorpus;
        const length = try std.fmt.parseInt(usize, fields.next() orelse return error.BadCorpus, 10);
        at = end + 1;
        if (length >= bytes.len - at or bytes[at + length] != '\n') return error.BadCorpus;
        try inputs.append(a, try a.print("{s} {d}\x00{s}", .{ kind, length, bytes[at..][0..length] }));
        at += length + 1;
    }
}
