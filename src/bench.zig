const std = @import("std");
const dsp = @import("dsp.zig");
const engines = @import("engines.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Deterministic engine benchmark (`nearmic bench`).
///
/// Contract: the same binary on the same machine prints byte-identical output
/// on every run. Everything that feeds a printed number is either a fixed
/// fixture, bit-exact float arithmetic on that fixture, or a wide bucket:
///
/// - fixtures come from the fixed-seed PRNG (makeFarMic, seed 42) and the
///   deterministic impulse (makeImpulse); no wall clock, no /proc/cpuinfo,
///   no core count, no hostname anywhere in the output;
/// - every quality float is rounded exactly once, to centi-dB or per-mille,
///   and the pass gates and points read only those integers;
/// - latency is the engine-table algorithmic delay in samples
///   (Slot.delaySamples: adapter pad + algo_delay + the voice post 256-sample
///   look-ahead when the engine ships one), never a measurement;
/// - the only timed quantity is the realtime factor, and only its median-of-5
///   bucket (edges 0.50 and 2.00) is printed. The engine row SET is
///   linkage-dependent (qa-style availability); each row is deterministic.
///
/// Engines are processed single-threaded with the shipped configuration:
/// DF_THREADS=1 (the vendored parallel ERB decoder is bit-identical, but one
/// thread is the fixed count), gain 0, voice post as linked.

pub const fixture_seed: u32 = 42;
const warmup_reps: usize = 1;
const measured_reps: usize = 5;
pub const rtf_edge_fast: f64 = 0.50;
pub const rtf_edge_slow: f64 = 2.00;

pub const Fixture = struct {
    samples: []f32,
    speech: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Fixture) void {
        self.allocator.free(self.samples);
        self.allocator.free(self.speech);
    }
};

pub fn makeFarMic(allocator: std.mem.Allocator) !Fixture {
    const n: usize = 48000 * 4;
    const samples = try allocator.alloc(f32, n);
    const speech = try allocator.alloc(u8, n);
    @memset(samples, 0);
    @memset(speech, 0);
    var rng = std.Random.DefaultPrng.init(42);
    const rand = rng.random();
    var t: usize = 0;
    while (t < n) : (t += 1) {
        const noise: f32 = (rand.float(f32) * 2 - 1) * 0.004;
        samples[t] = noise;
        const sec = @as(f32, @floatFromInt(t)) / 48000;
        if (sec < 0.35 or sec > 3.6) continue;
        const cycle = (sec - 0.35) / 0.32;
        const frac = cycle - @floor(cycle);
        if (frac < 0.62) {
            const env = @sin(std.math.pi * frac / 0.62);
            var tone: f32 = 0;
            const harmonics = [_]f32{ 170, 340, 510, 760, 1200 };
            for (harmonics, 0..) |f, i| {
                const amp: f32 = 0.045 / @as(f32, @floatFromInt(i + 1));
                tone += amp * @sin(2 * std.math.pi * f * @as(f32, @floatFromInt(t)) / 48000);
            }
            samples[t] += tone * env;
            speech[t] = 1;
        }
    }
    const dry = try allocator.dupe(f32, samples);
    defer allocator.free(dry);
    const echoes = [_]struct { delay: usize, gain: f32 }{
        .{ .delay = 1200, .gain = 0.55 },
        .{ .delay = 2600, .gain = 0.35 },
        .{ .delay = 4800, .gain = 0.22 },
    };
    for (echoes) |echo| {
        var i = echo.delay;
        while (i < n) : (i += 1) samples[i] += echo.gain * dry[i - echo.delay];
    }
    return .{ .samples = samples, .speech = speech, .allocator = allocator };
}

pub fn makeImpulse(allocator: std.mem.Allocator) ![]f32 {
    const n: usize = dsp.hop * 48;
    const samples = try allocator.alloc(f32, n);
    @memset(samples, 0);
    samples[0] = 1;
    samples[2400] = 0.7;
    samples[4800] = 0.45;
    return samples;
}

fn maskedRms(samples: []const f32, mask: []const u8, want: u8, skip: usize, delay: usize) f32 {
    var acc: f32 = 0;
    var n: usize = 0;
    for (samples, 0..) |s, i| {
        if (i < skip + delay or i < delay) continue;
        const src = i - delay;
        if (src >= mask.len or mask[src] != want) continue;
        acc += s * s;
        n += 1;
    }
    if (n == 0) return 0;
    return @sqrt(acc / @as(f32, @floatFromInt(n)));
}

fn dbOf(lin: f32) f32 {
    if (lin < 1e-10) return -120;
    return 20 * std.math.log10(lin);
}

pub const Loudness = struct {
    speech_db: f32,
    speech_in_db: f32,
    pause_out_db: f32,
    pause_in_db: f32,
    ok: bool,
};

pub fn loudnessGate(far: Fixture, output: []const f32, delay: usize) Loudness {
    const skip: usize = 48000 / 2;
    const speech_db = dbOf(maskedRms(output, far.speech, 1, skip, delay));
    const pause_out_db = dbOf(maskedRms(output, far.speech, 0, skip, delay));
    const speech_in_db = dbOf(maskedRms(far.samples, far.speech, 1, skip, 0));
    const pause_in_db = dbOf(maskedRms(far.samples, far.speech, 0, skip, 0));
    const loud_err = @abs(speech_db - dsp.target_db);
    const pauses_ok = pause_out_db < -42 or pause_out_db <= pause_in_db + 6;
    return .{
        .speech_db = speech_db,
        .speech_in_db = speech_in_db,
        .pause_out_db = pause_out_db,
        .pause_in_db = pause_in_db,
        .ok = speech_db > -36 and loud_err <= 8 and pauses_ok,
    };
}

fn tailRatio(samples: []const f32, delay: usize) f32 {
    if (delay >= samples.len) return 1;
    const peak_at = delay;
    const early_end = @min(samples.len, peak_at + 800);
    const late_start = peak_at + 2000;
    const late_end = @min(samples.len, peak_at + 7000);
    if (late_end <= late_start or early_end <= peak_at) return 1;
    const early = dsp.rms(samples[peak_at..early_end]);
    const late = dsp.rms(samples[late_start..late_end]);
    if (early < 1e-8) return 1;
    return late / early;
}

/// Round a dB float exactly once to centi-dB.
fn centiOf(db: f32) i32 {
    return @intFromFloat(@round(db * 100.0));
}

/// Round a ratio float exactly once to per-mille.
fn pmilleOf(ratio: f32) i32 {
    return @intFromFloat(@round(ratio * 1000.0));
}

pub const Row = struct {
    /// JSON and table field order is this declaration order.
    engine: []const u8,
    speech_dbfs_centi: i32,
    pause_dbfs_centi: i32,
    tail_ratio_pmille: i32,
    latency_samples: u32,
    rtf_bucket: u8,
    pass: bool,
    points: i32,

    not_chopped: bool,
    loud_enough: bool,
    pauses_ok: bool,
    tail_ok: bool,
};

pub const Report = struct {
    rows: []Row,
    winner: []const u8,
    overall_total: i32,
    speech_in_centi: i32,
    pause_in_centi: i32,
    raw_tail_pmille: i32,
};

const JsonRow = struct {
    engine: []const u8,
    speech_dbfs_centi: i32,
    pause_dbfs_centi: i32,
    tail_ratio_pmille: i32,
    latency_samples: u32,
    rtf_bucket: u8,
    pass: bool,
    /// The engine's integer point total. Key must stay literally "total":
    /// scripts/bench-consistency.sh and the refactor gate key the runs off
    /// "total":<int> matches in print order (one per engine row).
    total: i32,
};

const JsonReport = struct {
    fixture_seed: u32,
    engines: []const JsonRow,
    winner: []const u8,
    overall_total: i32,
};

fn rtfBucket(rtf: f64) u8 {
    if (rtf <= rtf_edge_fast) return 0;
    if (rtf < rtf_edge_slow) return 1;
    return 2;
}

fn latencyPoints(samples: u32) i32 {
    if (samples <= 512) return 3;
    if (samples <= 1024) return 2;
    if (samples <= 2048) return 1;
    return 0;
}

fn pointsOf(row: Row) i32 {
    var points: i32 = 0;
    if (row.not_chopped) points += 1;
    if (row.loud_enough) points += 2;
    if (row.pauses_ok) points += 2;
    if (row.tail_ok) points += 2;
    points += latencyPoints(row.latency_samples);
    points += @as(i32, 2) - @as(i32, row.rtf_bucket);
    return points;
}

/// Fix the environment to the shipped single-threaded configuration so a
/// user's shell cannot change what bench measures. Every NEARMIC_* knob
/// read on the engine-open path must be unset here: voice.Post.init
/// (voice.zig) reads the EQ/leveler/gate overrides, engines.zig reads
/// NEARMIC_NO_POST and NEARMIC_DF_ATTEN_DB, and localvqe.zig lets
/// NEARMIC_LOCALVQE_LIB flip engine availability (and so the row set).
fn pinEnv() void {
    _ = setenv("DF_THREADS", "1", 1);
    _ = setenv("REUSE_THREADS", "4", 1);
    _ = unsetenv("NEARMIC_REUSE_LAYERS");
    _ = unsetenv("NEARMIC_NO_POST");
    _ = unsetenv("NEARMIC_DF_ATTEN_DB");
    _ = unsetenv("NEARMIC_EQ");
    _ = unsetenv("NEARMIC_TRIM_DB");
    _ = unsetenv("NEARMIC_LIFT_DB");
    _ = unsetenv("NEARMIC_LVL_SLOW_S");
    _ = unsetenv("NEARMIC_LVL_TARGET_DB");
    _ = unsetenv("NEARMIC_NO_GATE");
    _ = unsetenv("NEARMIC_NO_COMP");
    _ = unsetenv("NEARMIC_NO_DEESS");
    _ = unsetenv("NEARMIC_GATE_HOLD_MS");
    _ = unsetenv("NEARMIC_GATE_RELEASE_MS");
    _ = unsetenv("NEARMIC_GATE_DB");
    _ = unsetenv("NEARMIC_LOCALVQE_LIB");
}

fn processAll(slot: *engines.Slot, input: []const f32, output: []f32) void {
    var offset: usize = 0;
    while (offset + dsp.hop <= input.len) : (offset += dsp.hop) {
        slot.process(input[offset..][0..dsp.hop], output[offset..][0..dsp.hop]);
    }
}

fn measureEngine(allocator: std.mem.Allocator, name: []const u8, far: Fixture, impulse: []const f32, fixture: FixtureLevels) !Row {
    // Tail first, on a fresh engine instance, so the speech pass and the RTF
    // reps cannot leave state in the decay-tail measurement.
    var imp_slot = try engines.open(allocator, name, .{});
    defer imp_slot.deinit();
    imp_slot.setGainDb(0);
    const imp_out = try allocator.alloc(f32, impulse.len);
    defer allocator.free(imp_out);
    processAll(&imp_slot, impulse, imp_out);
    const tail_pmille = pmilleOf(tailRatio(imp_out, imp_slot.delaySamples()));

    var slot = try engines.open(allocator, name, .{});
    defer slot.deinit();
    slot.setGainDb(0);
    const n = far.samples.len - (far.samples.len % dsp.hop);
    const output = try allocator.alloc(f32, n);
    defer allocator.free(output);

    // Quality pass: the scored output.
    processAll(&slot, far.samples[0..n], output);
    const skip: usize = 48000 / 2;
    const delay = slot.delaySamples();
    const speech_centi = centiOf(dbOf(maskedRms(output, far.speech, 1, skip, delay)));
    const pause_centi = centiOf(dbOf(maskedRms(output, far.speech, 0, skip, delay)));

    // RTF: one warm-up pass discarded, median of five measured passes.
    // Only the bucket of the median is printed.
    var rep: usize = 0;
    while (rep < warmup_reps) : (rep += 1) processAll(&slot, far.samples[0..n], output);
    var rtfs: [measured_reps]f64 = undefined;
    const audio_seconds = @as(f64, @floatFromInt(n)) / 48000.0;
    rep = 0;
    while (rep < measured_reps) : (rep += 1) {
        var timer = try std.time.Timer.start();
        processAll(&slot, far.samples[0..n], output);
        const seconds = @as(f64, @floatFromInt(timer.read())) / 1e9;
        rtfs[rep] = seconds / audio_seconds;
    }
    std.mem.sort(f64, &rtfs, {}, std.sort.asc(f64));
    const bucket = rtfBucket(rtfs[measured_reps / 2]);

    var row = Row{
        .engine = slot.name,
        .speech_dbfs_centi = speech_centi,
        .pause_dbfs_centi = pause_centi,
        .tail_ratio_pmille = tail_pmille,
        .latency_samples = @intCast(delay),
        .rtf_bucket = bucket,
        .pass = false,
        .points = 0,
        .not_chopped = speech_centi > -3600,
        .loud_enough = @abs(speech_centi - target_centi) <= 800,
        .pauses_ok = pause_centi < -4200 or pause_centi <= fixture.pause_in_centi + 600,
        .tail_ok = tail_pmille * 10 <= fixture.raw_tail_pmille * 9,
    };
    row.pass = row.not_chopped and row.loud_enough and row.pauses_ok;
    row.points = pointsOf(row);
    return row;
}

const target_centi: i32 = -1800;

const FixtureLevels = struct {
    speech_in_centi: i32,
    pause_in_centi: i32,
    raw_tail_pmille: i32,
};

pub fn run(allocator: std.mem.Allocator, writer: anytype, json: bool) !void {
    pinEnv();
    var far = try makeFarMic(allocator);
    defer far.deinit();
    const impulse = try makeImpulse(allocator);
    defer allocator.free(impulse);

    const skip: usize = 48000 / 2;
    const fixture = FixtureLevels{
        .speech_in_centi = centiOf(dbOf(maskedRms(far.samples, far.speech, 1, skip, 0))),
        .pause_in_centi = centiOf(dbOf(maskedRms(far.samples, far.speech, 0, skip, 0))),
        .raw_tail_pmille = pmilleOf(tailRatio(impulse, 0)),
    };

    var rows = std.ArrayList(Row).init(allocator);
    defer rows.deinit();
    for (engines.catalog) |spec| {
        const avail = engines.availability(spec.name);
        if (!avail.ok) continue;
        try rows.append(try measureEngine(allocator, spec.name, far, impulse, fixture));
    }

    var winner: []const u8 = "";
    var best: i32 = -1;
    var total: i32 = 0;
    for (rows.items) |row| {
        total += row.points;
        // Strictly greater keeps the first (catalog-order) row on a tie.
        if (row.points > best) {
            best = row.points;
            winner = row.engine;
        }
    }

    if (json) {
        var json_rows = std.ArrayList(JsonRow).init(allocator);
        defer json_rows.deinit();
        for (rows.items) |row| {
            try json_rows.append(.{
                .engine = row.engine,
                .speech_dbfs_centi = row.speech_dbfs_centi,
                .pause_dbfs_centi = row.pause_dbfs_centi,
                .tail_ratio_pmille = row.tail_ratio_pmille,
                .latency_samples = row.latency_samples,
                .rtf_bucket = row.rtf_bucket,
                .pass = row.pass,
                .total = row.points,
            });
        }
        const report = JsonReport{
            .fixture_seed = fixture_seed,
            .engines = json_rows.items,
            .winner = winner,
            .overall_total = total,
        };
        try std.json.stringify(report, .{}, writer);
        try writer.writeAll("\n");
        return;
    }

    try writer.print("# NearMic bench\n\n", .{});
    try writer.print("Deterministic integer points for every engine linked into this binary. Fixtures are generated in-process from seed {d}: 4.0 s at 48 kHz (stationary noise at amplitude 0.004, five harmonics in 170 ms bursts, three echoes at 25, 54 and 100 ms) and a deterministic impulse. Nothing here is a recording.\n\n", .{fixture_seed});
    try writer.print("Every scored number is bit-exact or bucketed: speech and pause levels are rounded once to centi-dB, the decay-tail ratio once to per-mille, latency is the engine-table algorithmic delay in samples (frame buffering + model delay + the 256-sample voice-post look-ahead when the engine ships one), and the realtime factor is the median of {d} passes (after {d} warm-up) mapped into buckets at {d:.2} and {d:.2}. No clock, core count, hostname or timing gate feeds a point.\n\n", .{ measured_reps, warmup_reps, rtf_edge_fast, rtf_edge_slow });
    try writer.print("points = quality (not chopped +1, speech within 8 dB of -18 dBFS +2, pause floor held +2, tail under 90% of the raw tail +2) + latency bucket (<=512 samples +3, <=1024 +2, <=2048 +1) + headroom bucket (2 - rtf bucket). pass is the quality gates only.\n\n", .{});
    try writer.print("Fixture reference: speech in {d} cB, pause in {d} cB, raw impulse tail {d} pmille.\n\n", .{ fixture.speech_in_centi, fixture.pause_in_centi, fixture.raw_tail_pmille });
    try writer.print("| engine | pass | points | speech cB | pause cB | tail pmille | latency smp | rtf bucket |\n", .{});
    try writer.print("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |\n", .{});
    for (rows.items) |row| {
        try writer.print("| {s} | {s} | {d} | {d} | {d} | {d} | {d} | {d} |\n", .{
            row.engine,
            if (row.pass) "yes" else "no",
            row.points,
            row.speech_dbfs_centi,
            row.pause_dbfs_centi,
            row.tail_ratio_pmille,
            row.latency_samples,
            row.rtf_bucket,
        });
    }
    if (winner.len == 0) {
        try writer.print("\nwinner: none (no engine was available)\n", .{});
    } else {
        try writer.print("\nwinner: {s} (informational; catalog order breaks ties)\n", .{winner});
    }
    try writer.print("total points: {d}\n", .{total});
}

fn writeF32(path: []const u8, samples: []const f32) !void {
    const file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    var bytes = std.ArrayList(u8).init(std.heap.page_allocator);
    defer bytes.deinit();
    try bytes.resize(samples.len * 4);
    for (samples, 0..) |s, i| {
        std.mem.writeInt(u32, bytes.items[i * 4 ..][0..4], @bitCast(s), .little);
    }
    try file.writeAll(bytes.items);
}

fn readF32(allocator: std.mem.Allocator, path: []const u8) ![]f32 {
    const data = try std.fs.cwd().readFileAlloc(allocator, path, 64 * 1024 * 1024);
    defer allocator.free(data);
    if (data.len % 4 != 0) return error.BadPcm;
    const out = try allocator.alloc(f32, data.len / 4);
    for (out, 0..) |*s, i| s.* = @bitCast(std.mem.readInt(u32, data[i * 4 ..][0..4], .little));
    return out;
}

pub fn writeFixture(allocator: std.mem.Allocator, dir: []const u8) !void {
    try std.fs.cwd().makePath(dir);
    var far = try makeFarMic(allocator);
    defer far.deinit();
    const impulse = try makeImpulse(allocator);
    defer allocator.free(impulse);
    var path_buf: [512]u8 = undefined;
    try writeF32(try std.fmt.bufPrint(&path_buf, "{s}/far48.f32", .{dir}), far.samples);
    try writeF32(try std.fmt.bufPrint(&path_buf, "{s}/impulse48.f32", .{dir}), impulse);

    var rs = dsp.Resampler3.init();
    const far16 = try allocator.alloc(f32, far.samples.len / 3 + 8);
    defer allocator.free(far16);
    const nfar = rs.decimate(far.samples, far16);
    try writeF32(try std.fmt.bufPrint(&path_buf, "{s}/far16.f32", .{dir}), far16[0..nfar]);
    rs = dsp.Resampler3.init();
    const imp16 = try allocator.alloc(f32, impulse.len / 3 + 8);
    defer allocator.free(imp16);
    const nimp = rs.decimate(impulse, imp16);
    try writeF32(try std.fmt.bufPrint(&path_buf, "{s}/impulse16.f32", .{dir}), imp16[0..nimp]);
}

fn upsample3(allocator: std.mem.Allocator, input: []const f32) ![]f32 {
    var rs = dsp.Resampler3.init();
    const out = try allocator.alloc(f32, input.len * 3 + 16);
    const n = rs.interpolate(input, out);
    return allocator.realloc(out, n);
}

fn peakDelay(samples: []const f32) usize {
    var best: usize = 0;
    var mag: f32 = 0;
    for (samples, 0..) |s, i| {
        const a = @abs(s);
        if (a > mag) {
            mag = a;
            best = i;
        }
    }
    return best;
}

pub fn scoreExternal(
    allocator: std.mem.Allocator,
    writer: anytype,
    name: []const u8,
    cpu_seconds: f64,
    p99_ns: u64,
    block: usize,
    rate: f64,
    audio_samples: usize,
    level: bool,
    far_path: []const u8,
    impulse_path: []const u8,
) !void {
    var far = try makeFarMic(allocator);
    defer far.deinit();
    const raw_impulse = try makeImpulse(allocator);
    defer allocator.free(raw_impulse);
    const raw_tail = tailRatio(raw_impulse, 0);

    var far_out = try readF32(allocator, far_path);
    defer allocator.free(far_out);
    var impulse_out = try readF32(allocator, impulse_path);
    defer allocator.free(impulse_out);
    if (rate < 20000) {
        const up_far = try upsample3(allocator, far_out);
        allocator.free(far_out);
        far_out = up_far;
        const up_imp = try upsample3(allocator, impulse_out);
        allocator.free(impulse_out);
        impulse_out = up_imp;
    }
    const delay = peakDelay(impulse_out);
    const tail = tailRatio(impulse_out, delay);

    var leveled: []f32 = far_out;
    var owned_level = false;
    if (level) {
        const n = far_out.len - (far_out.len % dsp.hop);
        leveled = try allocator.alloc(f32, n);
        owned_level = true;
        var chain = dsp.Chain.init(false, false);
        chain.process(far_out[0..n], leveled);
    }
    defer if (owned_level) allocator.free(leveled);

    const skip: usize = 48000 / 2;
    const speech_db = dbOf(maskedRms(leveled, far.speech, 1, skip, delay));
    const pause_out_db = dbOf(maskedRms(leveled, far.speech, 0, skip, delay));
    const speech_in_db = dbOf(maskedRms(far.samples, far.speech, 1, skip, 0));
    const pause_in_db = dbOf(maskedRms(far.samples, far.speech, 0, skip, 0));
    const audio_seconds = @as(f64, @floatFromInt(audio_samples)) / rate;
    const cores: f64 = @floatFromInt(try std.Thread.getCpuCount());
    const cpu = cpu_seconds / audio_seconds / cores;
    const p99_ms = @as(f64, @floatFromInt(p99_ns)) / 1e6;
    const block_ms = @as(f64, @floatFromInt(block)) / rate * 1000.0;
    const loud_err = @abs(speech_db - dsp.target_db);
    const pass = p99_ms < block_ms and cpu <= 0.05 and speech_db > -36 and loud_err <= 8 and (pause_out_db < -42 or pause_out_db <= pause_in_db + 6);
    const times = if (p99_ms > 0) block_ms / p99_ms else 0;
    try writer.print("| {s} | {s} | {d:.4} | {d:.0} | {d:.3} | {d:.3} | {d:.2} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.3} |\n", .{
        name,
        if (pass) "yes" else "no",
        cpu,
        times,
        p99_ms,
        block_ms,
        @as(f64, @floatFromInt(delay)) / 48.0,
        speech_in_db,
        speech_db,
        loud_err,
        pause_in_db,
        pause_out_db,
        tail,
    });
    try writer.print("raw_tail={d:.3} measured_delay_samples={d}\n", .{ raw_tail, delay });
}
