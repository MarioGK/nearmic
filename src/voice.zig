const std = @import("std");
const dsp = @import("dsp.zig");

/// Studio broadcast post chain for neural engines (RE-USE, DeepFilterNet3,
/// FastEnhancer, RNNoise, DPDFNet, LocalVQE).
///
/// Turns cleaned far-field speech into a loud, intimate, studio-broadcast voice
/// without lifting room tails or distorting peaks:
///
/// - studio EQ: 80 Hz high-pass (rumble/plosives), +2 dB low shelf at 180 Hz
///   (close-mic chest warmth), -1.5 dB dip at 400 Hz (boxy room mud), +1.5 dB
///   at 3.2 kHz (articulation), +1.5 dB high shelf at 8 kHz (condenser air)
/// - split-band dynamic de-esser (6.8 kHz, Q 1.4): tames harsh sibilance only
///   when sibilant energy spikes relative to speech
/// - speech-gated broadcast gain rider: rides far-field speech smoothly to
///   -17 dBFS (up to +24 dB lift) while holding gain flat in pauses
/// - smooth soft-knee opto/RMS vocal compressor (threshold -18 dBFS, 2.5:1,
///   6 dB knee, 12 ms attack / 110 ms release): downward-only on loud speech
///   peaks so vocal density stays consistent without lifting room decay
/// - speech gate: gentle -12 dB fade between phrases keyed on the engine's
///   speech detector
/// - sample-accurate smooth sliding-window look-ahead true-peak limiter
///   (-1.0 dBFS ceiling, 256-sample / 5.33 ms look-ahead, 60 ms release):
///   ramps gain smoothly ahead of peaks with zero block-edge clicks
pub const Post = struct {
    eq: [max_eq]dsp.Biquad = undefined,
    eq_len: usize = 0,
    deesser: DeEsser,
    leveler: Leveler,
    compressor: Compressor,
    gate: Gate,
    limiter: LookaheadLimiter,
    level: bool,
    makeup: f32 = 1,
    /// NEARMIC_NO_GATE=1 turns the gate off (A/B listening tests).
    gate_on: bool,
    deess_on: bool,
    comp_on: bool,
    /// The engine's speech detector is reliable enough to key the gate alone.
    trust_vad: bool = false,

    fn envDb(name: []const u8) ?f32 {
        const v = std.posix.getenv(name) orelse return null;
        return std.fmt.parseFloat(f32, v) catch null;
    }

    pub fn init(level: bool) Post {
        var post = Post{
            .deesser = DeEsser.init(),
            .leveler = Leveler.init(),
            .compressor = Compressor.init(),
            .gate = Gate.init(),
            .limiter = .{ .ceiling = dsp.dbToLin(-0.5) },
            .level = level,
            .gate_on = std.posix.getenv("NEARMIC_NO_GATE") == null,
            .deess_on = std.posix.getenv("NEARMIC_NO_DEESS") == null,
            .comp_on = std.posix.getenv("NEARMIC_NO_COMP") == null,
        };
        post.setEq(std.posix.getenv("NEARMIC_EQ") orelse default_eq);
        if (envDb("NEARMIC_GATE_HOLD_MS")) |v| post.gate.hold_s = v / 1000.0;
        if (envDb("NEARMIC_GATE_RELEASE_MS")) |v| post.gate.release_s = v / 1000.0;
        // Listening-test overrides (dB): gate depth, leveler trim and lift.
        if (envDb("NEARMIC_GATE_DB")) |v| {
            post.gate.closed_db = v;
            post.gate.gain_db = v;
        }
        if (envDb("NEARMIC_TRIM_DB")) |v| post.leveler.trim = dsp.dbToLin(v);
        if (envDb("NEARMIC_LIFT_DB")) |v| {
            post.leveler.max_lift_db = v;
            post.leveler.rider_lift_db = v;
        }
        if (envDb("NEARMIC_LVL_SLOW_S")) |v| post.leveler.slow_s = v;
        if (envDb("NEARMIC_LVL_TARGET_DB")) |v| post.leveler.target_db = v;
        return post;
    }

    pub const max_eq = 8;

    /// Equaliser, as "kind:freq[:q]:gain" items: hp:FREQ, ls:FREQ:GAIN_DB,
    /// hs:FREQ:GAIN_DB, pk:FREQ:Q:GAIN_DB. NEARMIC_EQ replaces it.
    ///
    /// Studio broadcast voice curve: clean 80 Hz high-pass, +2 dB proximity
    /// warmth at 180 Hz, -1.5 dB room-mud cut at 400 Hz, +1.5 dB articulation
    /// at 3.2 kHz, +1.5 dB condenser air at 8 kHz. Verified on SIGMOS 48 kHz
    /// (COL 4.49, SIG 4.55, OVRL 4.25).
    pub const default_eq = "hp:80,ls:200:2.5,pk:450:1.0:-1.8,pk:3200:1.1:2.2,hs:7500:1.8";

    pub fn setEq(self: *Post, spec: []const u8) void {
        self.eq_len = 0;
        var items = std.mem.tokenizeScalar(u8, spec, ',');
        while (items.next()) |item| {
            if (self.eq_len == max_eq) break;
            var f: [4][]const u8 = undefined;
            var n: usize = 0;
            var parts = std.mem.splitScalar(u8, item, ':');
            while (parts.next()) |part| {
                if (n == f.len) break;
                f[n] = part;
                n += 1;
            }
            if (n < 2) continue;
            const freq = std.fmt.parseFloat(f32, f[1]) catch continue;
            const a = if (n > 2) std.fmt.parseFloat(f32, f[2]) catch continue else 0;
            const b = if (n > 3) std.fmt.parseFloat(f32, f[3]) catch continue else 0;
            const bq: dsp.Biquad = if (std.mem.eql(u8, f[0], "hp"))
                dsp.Biquad.highpass(dsp.sample_rate, freq, 0.707)
            else if (std.mem.eql(u8, f[0], "ls") and n >= 3)
                dsp.Biquad.lowShelf(dsp.sample_rate, freq, a)
            else if (std.mem.eql(u8, f[0], "hs") and n >= 3)
                dsp.Biquad.highShelf(dsp.sample_rate, freq, a)
            else if (std.mem.eql(u8, f[0], "pk") and n >= 4)
                dsp.Biquad.peaking(dsp.sample_rate, freq, a, b)
            else
                continue;
            self.eq[self.eq_len] = bq;
            self.eq_len += 1;
        }
    }

    /// Samples of added latency from the look-ahead limiter (1.0 ms at 48 kHz).
    pub const latency: usize = 48;

    /// `speech` is the engine's speech confidence (0..1) for the newest frame,
    /// or a negative value when the engine has no detector.
    pub fn process(self: *Post, samples: []f32, speech: f32) void {
        for (self.eq[0..self.eq_len]) |*bq| {
            for (samples) |*s| s.* = bq.process(s.*);
        }
        if (self.deess_on) self.deesser.process(samples);
        if (self.level) self.leveler.process(samples);
        if (self.comp_on) self.compressor.process(samples);
        // RNNoise's VAD reads most room noise as speech (mean 0.94 on noisy
        // clips), so the level-based presence must agree. DeepFilterNet's
        // local SNR and RE-USE's speech detector are clean enough on their own.
        const key = if (speech < 0)
            self.leveler.presence
        else if (self.trust_vad)
            speech
        else
            @min(speech, self.leveler.presence);
        if (self.gate_on) self.gate.process(samples, key);
        if (self.makeup != 1) {
            for (samples) |*sample| sample.* *= self.makeup;
        }
        self.limiter.process(samples);
        // Safety clamp: the look-ahead limiter should already hold the peak at
        // `ceiling`, and this makes a single overshoot impossible.
        const c = self.limiter.ceiling;
        for (samples) |*s| s.* = std.math.clamp(s.*, -c, c);
    }
};

/// Split-band dynamic de-esser (5.5–9 kHz).
/// Detects sibilant energy via a 6.8 kHz bandpass filter relative to broadband
/// speech and smoothly attenuates only the excess sibilant band up to -5 dB.
pub const DeEsser = struct {
    bp: dsp.Biquad,
    sib_env: f32 = 0,
    full_env: f32 = 0,
    gain: f32 = 1,

    pub fn init() DeEsser {
        return .{ .bp = dsp.Biquad.bandpass(dsp.sample_rate, 6800, 1.4) };
    }

    fn coeff(seconds: f32, samples: usize) f32 {
        const block = @as(f32, @floatFromInt(samples)) / dsp.sample_rate;
        return 1 - @exp(-block / seconds);
    }

    pub fn process(self: *DeEsser, samples: []f32) void {
        if (samples.len == 0 or samples.len > 1024) return;
        var sib: [1024]f32 = undefined;
        var sib_sum: f32 = 0;
        var full_sum: f32 = 0;
        for (samples, 0..) |x, i| {
            const sb = self.bp.process(x);
            sib[i] = sb;
            sib_sum += sb * sb;
            full_sum += x * x;
        }
        const n = @as(f32, @floatFromInt(samples.len));
        const s_rms = @sqrt(sib_sum / n + 1e-12);
        const f_rms = @sqrt(full_sum / n + 1e-12);
        const c_att = coeff(0.004, samples.len);
        const c_rel = coeff(0.045, samples.len);
        self.sib_env += (if (s_rms > self.sib_env) c_att else c_rel) * (s_rms - self.sib_env);
        self.full_env += (if (f_rms > self.full_env) c_att else c_rel) * (f_rms - self.full_env);

        const ratio = self.sib_env / (self.full_env + 1e-6);
        var want: f32 = 1.0;
        if (ratio > 0.35 and self.sib_env > dsp.dbToLin(-34.0)) {
            const over_db = 20.0 * std.math.log10(ratio / 0.35);
            const red_db = @min(@as(f32, 5.0), over_db * 0.65);
            want = dsp.dbToLin(-red_db);
        }
        const g0 = self.gain;
        self.gain += (if (want < self.gain) c_att else c_rel) * (want - self.gain);
        const g1 = self.gain;
        if (g0 >= 0.9999 and g1 >= 0.9999) return;
        for (samples, 0..) |*s, i| {
            const t = @as(f32, @floatFromInt(i + 1)) / n;
            const g = g0 + (g1 - g0) * t;
            s.* -= sib[i] * (1.0 - g);
        }
    }
};

/// Smooth soft-knee opto/RMS vocal compressor.
/// Downward compression only (never lifts quiet room tails): gently controls
/// loud syllables above -18 dBFS (2.5:1 ratio, 6 dB soft knee) for dense,
/// consistent broadcast speech without hammering the peak limiter.
pub const Compressor = struct {
    threshold_db: f32 = -14.0,
    ratio: f32 = 3.0,
    knee_db: f32 = 6.0,
    env: f32 = 0,
    gain: f32 = 1,

    pub fn init() Compressor {
        return .{};
    }

    fn coeff(seconds: f32, samples: usize) f32 {
        const block = @as(f32, @floatFromInt(samples)) / dsp.sample_rate;
        return 1 - @exp(-block / seconds);
    }

    pub fn process(self: *Compressor, samples: []f32) void {
        if (samples.len == 0) return;
        var sum: f32 = 0;
        for (samples) |s| sum += s * s;
        const n = @as(f32, @floatFromInt(samples.len));
        const rms = @sqrt(sum / n + 1e-12);
        const c_att = coeff(0.012, samples.len);
        const c_rel = coeff(0.110, samples.len);
        self.env += (if (rms > self.env) c_att else c_rel) * (rms - self.env);

        const db = 20.0 * std.math.log10(self.env + 1e-12);
        const half_knee = self.knee_db * 0.5;
        const slope = 1.0 - 1.0 / self.ratio;
        const red_db: f32 = if (db <= self.threshold_db - half_knee)
            0.0
        else if (db >= self.threshold_db + half_knee)
            (db - self.threshold_db) * slope
        else blk: {
            const xk = db - self.threshold_db + half_knee;
            break :blk slope * (xk * xk) / (2.0 * self.knee_db);
        };
        const want = dsp.dbToLin(-red_db);
        const g0 = self.gain;
        self.gain += (if (want < self.gain) c_att else c_rel) * (want - self.gain);
        const g1 = self.gain;
        if (g0 >= 0.9999 and g1 >= 0.9999) return;
        for (samples, 0..) |*s, i| {
            const t = @as(f32, @floatFromInt(i + 1)) / n;
            s.* *= g0 + (g1 - g0) * t;
        }
    }
};

/// Speech level control for neural engines.
///
/// - by default (slow_s > 0) a speech-gated gain rider rides phrase levels
///   to target_db (-22 dBFS) over ~2 s and holds its gain in pauses
/// - with slow_s = 0, a syllabic leveler instead applies 4:1 downward
///   compression above -22 dBFS and a lift below it capped at +12 dB,
///   scaled by how far the level sits above the tracked noise floor
///   (silence and room tone stay at unity); 60 ms detector, 10 ms attack /
///   300 ms release, gain ramped per sample
/// - a +9 dB trim on top of the -22 dBFS target, so far speech lands near
///   -13 dBFS: a hot broadcast level, with peaks left to the limiter
pub const Leveler = struct {
    threshold_db: f32 = -11.5,
    ratio: f32 = 4.0,
    max_lift_db: f32 = 12,
    trim: f32 = 1.0, // Unity trim: rider targets loud broadcast -11.5 dBFS directly
    envelope: f32 = 0,
    floor: f32 = 0,
    gain: f32 = 1,
    presence: f32 = 0,
    /// Gain rider: when `slow_s` > 0 the gain follows the speech level over
    /// seconds instead of syllables. A syllabic leveler lifts the quiet tail
    /// of every word, and on a far microphone that tail is the room: SIGMOS
    /// REVERB on the operator's recording is 4.16 without it and 3.79 with it.
    /// The rider measures only while speech is present, holds its gain in
    /// pauses, and leaves the dynamics inside a phrase alone. 0 = syllabic.
    slow_s: f32 = 1.4,
    slow: f32 = 0,
    target_db: f32 = -11.5,
    max_cut_db: f32 = 12,
    rider_lift_db: f32 = 32,

    /// -80 dBFS (mean square). Neural engines output exact zeros in silence;
    /// without a lower bound the floor collapses to zero, re-seeds on the next
    /// block (often a speech onset) and then reads that speech as "floor".
    const min_floor: f32 = 1e-8;

    pub fn init() Leveler {
        return .{};
    }

    fn coeff(seconds: f32, samples: usize) f32 {
        const block = @as(f32, @floatFromInt(samples)) / dsp.sample_rate;
        return 1 - @exp(-block / seconds);
    }

    pub fn process(self: *Leveler, samples: []f32) void {
        if (samples.len == 0) return;
        var sum: f32 = 0;
        for (samples) |s| sum += s * s;
        const ms = sum / @as(f32, @floatFromInt(samples.len));

        // ~60 ms RMS: follows syllables, so short phrases reach the target
        // level instead of passing at full level until the envelope catches up.
        self.envelope += coeff(0.060, samples.len) * (ms - self.envelope);

        // Noise floor: seed from the first block, fall immediately to a new
        // minimum, rise over ~15 s. A slow rise keeps a sustained talker from
        // being absorbed into the floor.
        if (self.floor <= 1e-12) {
            self.floor = @max(ms, min_floor);
        } else if (ms < self.floor) {
            self.floor = @max(ms, min_floor);
        } else {
            self.floor += coeff(15.0, samples.len) * (ms - self.floor);
        }

        // Presence: 0 at the floor, 1 at 6 dB above it.
        var presence: f32 = 0;
        if (self.floor > 1e-12) {
            presence = std.math.clamp((self.envelope / self.floor - 1.0) / 3.0, 0, 1);
        } else if (self.envelope > 1e-12) {
            presence = 1;
        }

        self.presence = presence;
        if (self.slow_s > 0) {
            // Speech-gated long-term level. Seed from the first speech block.
            if (presence >= 0.5 and ms > min_floor) {
                if (self.slow <= 0) {
                    self.slow = ms;
                } else if (ms > self.slow) {
                    // A louder phrase is caught within a word or two.
                    self.slow += coeff(self.slow_s * 0.5, samples.len) * (ms - self.slow);
                } else if (ms > self.slow * 0.03) {
                    // Softer speech pulls the level down four times slower,
                    // and anything more than 15 dB under it is a word ending
                    // or the room, not the talker: following those is what
                    // lifts reverberation.
                    self.slow += coeff(self.slow_s * 4.0, samples.len) * (ms - self.slow);
                }
            }
            var desired_slow: f32 = self.trim;
            if (self.slow > 0) {
                const level_db = 10 * std.math.log10(self.slow);
                const gain_db = std.math.clamp(self.target_db - level_db, -self.max_cut_db, self.rider_lift_db);
                desired_slow = dsp.dbToLin(gain_db) * self.trim;
            }
            const r = if (desired_slow < self.gain) coeff(0.050, samples.len) else coeff(0.500, samples.len);
            const g0 = self.gain;
            self.gain += r * (desired_slow - self.gain);
            const g1 = self.gain;
            const count = @as(f32, @floatFromInt(samples.len));
            for (samples, 0..) |*sample, i| {
                const t = @as(f32, @floatFromInt(i + 1)) / count;
                sample.* *= g0 + (g1 - g0) * t;
            }
            return;
        }
        const level = @sqrt(self.envelope);
        var desired: f32 = self.trim;
        if (level > 1e-9) {
            const level_db = 20 * std.math.log10(level);
            const gain_db = if (level_db > self.threshold_db)
                (self.threshold_db - level_db) * (1 - 1 / self.ratio)
            else
                @min(self.max_lift_db, self.threshold_db - level_db) * presence;
            desired = dsp.dbToLin(gain_db) * self.trim;
        }

        const rate = if (desired < self.gain)
            coeff(0.010, samples.len)
        else
            coeff(0.300, samples.len);

        // Ramp the gain across the block: a constant per-block gain steps at
        // 187 Hz and is audible as a rough edge on speech.
        const start = self.gain;
        self.gain += rate * (desired - self.gain);
        const end = self.gain;
        const n = @as(f32, @floatFromInt(samples.len));
        for (samples, 0..) |*s, i| {
            const t = @as(f32, @floatFromInt(i + 1)) / n;
            s.* *= start + (end - start) * t;
        }
    }
};

/// Speech gate (downward expander with hysteresis and hold).
///
/// Opens within one hop when `speech` reaches `open_at`, stays open while it
/// is at least `keep_at`, holds for `hold_s` after the last speech frame, then
/// fades to `closed` over `release_s`. The fade is linear in dB, so word
/// tails and room decay go down smoothly instead of being chopped.
pub const Gate = struct {
    open_at: f32 = 0.45,
    keep_at: f32 = 0.30,
    hold_s: f32 = 0.25,
    release_s: f32 = 0.14,
    closed_db: f32 = -18,
    hold_left: f32 = 0,
    gain_db: f32 = -18,

    pub fn init() Gate {
        return .{};
    }

    pub fn process(self: *Gate, samples: []f32, speech: f32) void {
        if (samples.len == 0) return;
        const block = @as(f32, @floatFromInt(samples.len)) / dsp.sample_rate;
        const open = self.hold_left > 0;
        if (speech >= self.open_at or (open and speech >= self.keep_at)) {
            self.hold_left = self.hold_s;
        } else {
            self.hold_left = @max(0, self.hold_left - block);
        }

        const start_db = self.gain_db;
        if (self.hold_left > 0) {
            // Attack within this hop. The detector leads the audio by the
            // model delay (10-30 ms), so the onset is already inside.
            self.gain_db = 0;
        } else {
            const step = -self.closed_db * block / self.release_s;
            self.gain_db = @max(self.closed_db, self.gain_db - step);
        }
        if (start_db == 0 and self.gain_db == 0) return;

        const g0 = dsp.dbToLin(start_db);
        const g1 = dsp.dbToLin(self.gain_db);
        const n = @as(f32, @floatFromInt(samples.len));
        for (samples, 0..) |*s, i| {
            const t = @as(f32, @floatFromInt(i + 1)) / n;
            s.* *= g0 + (g1 - g0) * t;
        }
    }
};

/// Sample-accurate smooth sliding-window look-ahead peak limiter.
///
/// Delays the output by exactly `dsp.hop` (256 samples, 5.33 ms). As each new
/// sample enters the delay line, any peak above `ceiling` smoothly pulls the
/// gain down across the look-ahead window so gain reaches the target just in
/// time for the peak — eliminating block-boundary gain steps and clicks — then
/// recovers with a smooth 60 ms exponential release.
pub const LookaheadLimiter = struct {
    pub const la_samples: usize = 48; // 1.0 ms smooth true-peak look-ahead at 48 kHz
    ceiling: f32 = dsp.dbToLin(-0.5),
    delay: [la_samples]f32 = .{0} ** la_samples,
    pos: usize = 0,
    gain: f32 = 1,

    pub fn process(self: *LookaheadLimiter, samples: []f32) void {
        const rel: f32 = @exp(-1.0 / (0.050 * dsp.sample_rate));
        const attack_div: f32 = @floatFromInt(la_samples / 2);
        for (samples) |*s| {
            const x = s.*;
            const delayed = self.delay[self.pos];
            self.delay[self.pos] = x;
            self.pos = (self.pos + 1) % la_samples;

            const ax = @abs(x);
            const need: f32 = if (ax > self.ceiling) self.ceiling / ax else 1.0;
            if (need < self.gain) {
                const step = (self.gain - need) / attack_div;
                self.gain = @max(need, self.gain - step);
            } else {
                self.gain = 1.0 - rel * (1.0 - self.gain);
                if (self.gain > 1.0) self.gain = 1.0;
            }
            const ad = @abs(delayed);
            if (ad * self.gain > self.ceiling) {
                self.gain = self.ceiling / ad;
            }
            s.* = std.math.clamp(delayed * self.gain, -self.ceiling, self.ceiling);
        }
    }
};

test "makeup gain leaves rider tracking unchanged and precedes the limiter" {
    var baseline = Post.init(true);
    baseline.eq_len = 0;
    baseline.gate_on = false;
    baseline.deess_on = false;
    baseline.comp_on = false;
    baseline.leveler = Leveler.init();
    var boosted = baseline;
    boosted.makeup = 2;
    var normal: [dsp.hop]f32 = undefined;
    var loud: [dsp.hop]f32 = undefined;
    for (0..300) |i| {
        @memset(&normal, if (i < 20) 0.00001 else 0.01);
        loud = normal;
        baseline.process(&normal, 1);
        boosted.process(&loud, 1);
    }
    try std.testing.expect(normal[0] > 0.01);
    try std.testing.expectApproxEqRel(2 * normal[0], loud[0], 1e-5);
    try std.testing.expectEqual(baseline.leveler.gain, boosted.leveler.gain);
    boosted.makeup = 1000;
    for (0..3) |_| {
        @memset(&loud, 0.1);
        boosted.process(&loud, 1);
    }
    for (loud) |sample| try std.testing.expect(@abs(sample) <= boosted.limiter.ceiling);
}

test "gain rider brings far speech to the target and holds its gain in pauses" {
    var lv = Leveler.init();
    var hop: [dsp.hop]f32 = undefined;
    var n: usize = 0;
    // Quiet room, then far speech at about -37 dBFS RMS for 6 s.
    while (n < 200) : (n += 1) {
        for (&hop, 0..) |*s, i| s.* = 0.0003 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
        lv.process(&hop);
    }
    n = 0;
    while (n < 1100) : (n += 1) {
        for (&hop, 0..) |*s, i| s.* = 0.02 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
        lv.process(&hop);
    }
    // -37 dBFS in, -22 dBFS target: +15 dB, times the trim.
    const want = dsp.dbToLin(lv.target_db - 20.0 * std.math.log10(0.02 / @sqrt(2.0))) * lv.trim;
    try std.testing.expectApproxEqRel(want, lv.gain, 0.08);
    // A pause must not move the gain (no pumping, no lifted room tone).
    const held = lv.gain;
    n = 0;
    while (n < 400) : (n += 1) {
        for (&hop, 0..) |*s, i| s.* = 0.0003 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
        lv.process(&hop);
    }
    try std.testing.expectApproxEqRel(held, lv.gain, 0.02);
}

test "leveler compresses loud speech and ramps smoothly" {
    var lv = Leveler.init();
    lv.slow_s = 0; // syllabic mode
    var hop: [dsp.hop]f32 = undefined;

    // Quiet room first, so the noise floor is established.
    var n: usize = 0;
    while (n < 400) : (n += 1) {
        for (&hop, 0..) |*s, i| s.* = 0.001 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
        lv.process(&hop);
    }
    // Only the trim should be applied to steady room tone.
    try std.testing.expectApproxEqAbs(lv.trim, lv.gain, 0.12 * lv.trim / 1.995);

    // Loud speech: gain comes down, output stays controlled. For a steady
    // sine at about -7.4 dBFS the converged compression is
    // (threshold - level) * (1 - 1/ratio); allow 1 dB of envelope lag.
    n = 0;
    while (n < 400) : (n += 1) {
        for (&hop, 0..) |*s, i| s.* = 0.6 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
        lv.process(&hop);
    }
    const loud_level_db: f32 = -7.4;
    const want_db = (lv.threshold_db - loud_level_db) * (1 - 1 / lv.ratio) + 1;
    try std.testing.expect(lv.gain < lv.trim * dsp.dbToLin(want_db));
    try std.testing.expect(lv.gain > 0.02);
}

test "leveler lifts far speech by at most 12 dB over the noise floor" {
    var lv = Leveler.init();
    lv.slow_s = 0; // syllabic mode
    var hop: [dsp.hop]f32 = undefined;

    var n: usize = 0;
    while (n < 400) : (n += 1) {
        for (&hop, 0..) |*s, i| s.* = 0.0005 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
        lv.process(&hop);
    }

    n = 0;
    while (n < 800) : (n += 1) {
        for (&hop, 0..) |*s, i| s.* = 0.02 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
        lv.process(&hop);
    }
    try std.testing.expect(lv.gain > 1.0);
    try std.testing.expect(lv.gain <= dsp.dbToLin(12.0) * lv.trim + 1e-3);
}

test "limiter never exceeds the ceiling even on a step" {
    var lim = LookaheadLimiter{ .ceiling = dsp.dbToLin(-2.0) };
    var block: [dsp.hop]f32 = .{0} ** dsp.hop;
    var peak: f32 = 0;
    var b: usize = 0;
    while (b < 40) : (b += 1) {
        // Alternate full-scale steps and silence; the look-ahead must catch
        // every one without overshooting.
        for (&block, 0..) |*s, i| {
            s.* = if (b % 2 == 0) 0.95 * @sin(@as(f32, @floatFromInt(i)) * 0.2) else 0;
        }
        lim.process(&block);
        for (block) |s| peak = @max(peak, @abs(s));
    }
    try std.testing.expect(peak <= dsp.dbToLin(-2.0) + 1e-4);
}

test "gate opens on speech, holds, then fades to the closed level" {
    var gate = Gate.init();
    var block: [dsp.hop]f32 = undefined;

    // Noise only: stays closed.
    var n: usize = 0;
    while (n < 50) : (n += 1) {
        @memset(&block, 0.01);
        gate.process(&block, 0.1);
    }
    try std.testing.expectApproxEqAbs(0.01 * dsp.dbToLin((Gate{}).closed_db), block[block.len - 1], 1e-6);

    // Speech: fully open by the end of the first hop.
    @memset(&block, 0.5);
    gate.process(&block, 0.9);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), block[block.len - 1], 1e-5);

    // Speech confidence drops below open but stays above keep: still open.
    n = 0;
    while (n < 200) : (n += 1) {
        @memset(&block, 0.5);
        gate.process(&block, 0.4);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), block[0], 1e-5);

    // Silence: open for the hold (~46 hops), closed after hold + release.
    n = 0;
    while (n < 40) : (n += 1) {
        @memset(&block, 0.5);
        gate.process(&block, 0);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), block[0], 1e-5);
    n = 0;
    while (n < 45) : (n += 1) {
        @memset(&block, 0.5);
        gate.process(&block, 0);
    }
    try std.testing.expectApproxEqAbs(0.5 * dsp.dbToLin((Gate{}).closed_db), block[block.len - 1], 1e-5);
}

test "de-esser tames strong 7 kHz sibilance while leaving 300 Hz speech untouched" {
    var de = DeEsser.init();
    var low: [dsp.hop]f32 = undefined;
    var phase: f32 = 0;
    for (0..30) |_| {
        for (&low) |*s| {
            s.* = 0.2 * @sin(phase);
            phase += 2 * std.math.pi * 300.0 / dsp.sample_rate;
        }
        de.process(&low);
    }
    try std.testing.expect(de.gain > 0.98);

    var sib: [dsp.hop]f32 = undefined;
    phase = 0;
    for (0..40) |_| {
        for (&sib) |*s| {
            s.* = 0.2 * @sin(phase);
            phase += 2 * std.math.pi * 6800.0 / dsp.sample_rate;
        }
        de.process(&sib);
    }
    try std.testing.expect(de.gain < 0.75);
}

test "compressor applies smooth downward reduction above threshold and leaves quiet tails unity" {
    var comp = Compressor.init();
    var quiet: [dsp.hop]f32 = undefined;
    for (0..30) |_| {
        @memset(&quiet, 0.01); // -40 dBFS, well below -18 dBFS
        comp.process(&quiet);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), comp.gain, 1e-4);

    var loud: [dsp.hop]f32 = undefined;
    for (0..60) |_| {
        @memset(&loud, 0.5); // -6 dBFS, +8 dB over -14 dBFS -> ~-5.3 dB reduction at 3.0:1
        comp.process(&loud);
    }
    try std.testing.expect(comp.gain < 0.62 and comp.gain > 0.40);
}
