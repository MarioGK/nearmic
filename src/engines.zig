const std = @import("std");
const config = @import("config.zig");
const dsp = @import("dsp.zig");
const fifo = @import("fifo.zig");
const weights = @import("weights.zig");
const voice = @import("voice.zig");
const options = @import("build_options");

pub const OpenOptions = struct {
    profile: config.Profile = .desktop,
    threads: u32 = 2,
    cpu_budget: f32 = 0.25,
};

pub const Spec = struct {
    name: []const u8,
    frame: usize,
    algo_delay: usize,
};

pub const catalog = [_]Spec{
    .{ .name = "leveler", .frame = dsp.hop, .algo_delay = 0 },
    .{ .name = "dsp", .frame = dsp.hop, .algo_delay = dsp.hop },
    .{ .name = "dsp-dereverb", .frame = dsp.hop, .algo_delay = dsp.hop },
    .{ .name = "speex-dereverb", .frame = 480, .algo_delay = 480 },
    // RNNoise and DeepFilterNet both use a 960-sample window with a 480-sample
    // hop, so the overlap-add alone delays the output by 480 samples.
    // DeepFilterNet3 adds two hops (960 samples) of model look-ahead.
    .{ .name = "rnnoise", .frame = 480, .algo_delay = 480 },
    .{ .name = "deepfilter", .frame = 480, .algo_delay = 1440 },
    // DeepFilterNet3 Low-Latency (zero look-ahead: df_lookahead=0, conv_lookahead=0):
    // 48 kHz fullband, 480-sample frame, 480-sample (10.0 ms) STFT algorithmic delay.
    .{ .name = "deepfilter-ll", .frame = 480, .algo_delay = 480 },
    // NVIDIA Real-time RE-USE (Mamba, 24 kHz internal + 31-tap half-band FIR
    // 48 kHz <-> 24 kHz resampler): 960-sample (20 ms) frame, 960-sample STFT
    // delay + 30-sample FIR group delay = 990 samples (20.6 ms).
    .{ .name = "reuse", .frame = 960, .algo_delay = 990 },
    .{ .name = "dpdfnet2", .frame = 480, .algo_delay = 2400 },
    .{ .name = "dpdfnet8", .frame = 480, .algo_delay = 2400 },
    // faster-enhancer.c: 320-sample frames at 48 kHz, no look-ahead. Its causal
    // STFT delays the signal by a fixed 704 samples (measured: an impulse at
    // 4800 comes out peaking at 5504).
    .{ .name = "fastenhancer", .frame = 320, .algo_delay = 704 },
    .{ .name = "localvqe-v1.2", .frame = 768, .algo_delay = 814 },
    .{ .name = "localvqe-v1.3", .frame = 768, .algo_delay = 814 },
    .{ .name = "mossformer2-48k", .frame = 256, .algo_delay = 0 },
    .{ .name = "frcrn-16k", .frame = 256, .algo_delay = 0 },
    .{ .name = "mossformer-gan-16k", .frame = 256, .algo_delay = 0 },
};

pub const Availability = struct {
    ok: bool,
    reason: []const u8,
};

const localvqe_mod = @import("localvqe.zig");

pub fn findSpec(name: []const u8) ?Spec {
    for (catalog) |spec| if (std.mem.eql(u8, spec.name, name)) return spec;
    return null;
}

const SpeexEng = opaque {};
extern fn speex_eng_new(dereverb: c_int) ?*SpeexEng;
extern fn speex_eng_free(eng: ?*SpeexEng) void;
extern fn speex_eng_process(eng: *SpeexEng, in: [*]const f32, out: [*]f32) void;

const RnnoiseEng = opaque {};
extern fn rnnoise_eng_new() ?*RnnoiseEng;
extern fn rnnoise_eng_free(eng: ?*RnnoiseEng) void;
extern fn rnnoise_eng_process(eng: *RnnoiseEng, in: [*]const f32, out: [*]f32) void;
extern fn rnnoise_eng_vad(eng: *const RnnoiseEng) f32;

const DfState = opaque {};
extern fn df_create(path: ?[*:0]const u8, atten_lim: f32, log_level: ?[*:0]const u8) ?*DfState;
extern fn df_free(st: ?*DfState) void;
extern fn df_process_frame(st: *DfState, input: [*]f32, output: [*]f32) f32;
extern fn df_get_frame_length(st: *DfState) usize;
extern fn df_set_post_filter_beta(st: *DfState, beta: f32) void;

fn findDfLlModel(allocator: std.mem.Allocator) ?[:0]u8 {
    if (std.posix.getenv("NEARMIC_DF_LL_MODEL")) |p| {
        if (std.fs.cwd().access(p, .{})) |_| return allocator.dupeZ(u8, p) catch null else |_| {}
    }
    const home = std.posix.getenv("HOME") orelse return null;
    const suffixes = [_][]const u8{
        ".local/share/nearmic/DeepFilterNet3_ll_onnx.tar.gz",
        ".local/share/nearmic-tools/DeepFilterNet/models/DeepFilterNet3_ll_onnx.tar.gz",
    };
    for (suffixes) |suffix| {
        const path = std.fmt.allocPrintZ(allocator, "{s}/{s}", .{ home, suffix }) catch continue;
        if (std.fs.cwd().access(path, .{})) |_| return path else |_| allocator.free(path);
    }
    return null;
}

/// DeepFilterNet state plus the local SNR of the last frame, which the post
/// chain uses as its speech detector.
const DfEngine = struct {
    st: *DfState,
    lsnr: f32 = -15,
};

/// Map DeepFilterNet's local SNR (dB, about -15..35) to a speech confidence.
/// Room tone and residual noise sit below 0 dB; speech, even far speech in a
/// quiet room, is well above 5 dB.
fn lsnrToSpeech(lsnr: f32) f32 {
    return std.math.clamp((lsnr - df_lsnr_floor) / (df_lsnr_full - df_lsnr_floor), 0, 1);
}
pub const df_lsnr_floor: f32 = -5;
pub const df_lsnr_full: f32 = 10;

const DpdfEng = opaque {};
extern fn dpdf_eng_cpu_ok() c_int;
extern fn dpdf_eng_new(model_id: c_int, w: [*]const f32, count: usize) ?*DpdfEng;
extern fn dpdf_eng_free(eng: ?*DpdfEng) void;
extern fn dpdf_eng_process(eng: *DpdfEng, in: [*]const f32, out: [*]f32) void;

/// FastEnhancer-Medium weights, embedded by build.zig when
/// scripts/build-fastenhancer.sh staged them; an empty slice otherwise.
const fe_weights = @import("fastenhancer_weights");
const FeEng = opaque {};
extern fn fe_eng_cpu_ok() c_int;
extern fn fe_eng_new(weights: [*]const u8, size: c_int) ?*FeEng;
extern fn fe_eng_free(eng: ?*FeEng) void;
extern fn fe_eng_process(eng: *FeEng, in: [*]const f32, out: [*]f32) void;

const ReuseEng = opaque {};
extern fn reuse_eng_new(model_path: [*:0]const u8, layers: c_int, threads: c_int) ?*ReuseEng;
extern fn reuse_eng_free(eng: ?*ReuseEng) void;
extern fn reuse_eng_process(eng: *ReuseEng, in: [*]const f32, out: [*]f32) void;
extern fn reuse_eng_vad(eng: *const ReuseEng) f32;

fn findReuseModel(allocator: std.mem.Allocator) ?[:0]u8 {
    if (std.posix.getenv("NEARMIC_REUSE_MODEL")) |p| {
        if (std.fs.cwd().access(p, .{})) |_| {
            return allocator.dupeZ(u8, p) catch null;
        } else |_| {}
    }
    const home = std.posix.getenv("HOME") orelse return null;
    const suffixes = [_][]const u8{
        ".local/share/nearmic/realtime-reuse.safetensors",
        ".local/share/nearmic-tools/realtime-reuse/model.safetensors",
    };
    for (suffixes) |suffix| {
        const path = std.fmt.allocPrintZ(allocator, "{s}/{s}", .{ home, suffix }) catch continue;
        if (std.fs.cwd().access(path, .{})) |_| return path else |_| allocator.free(path);
    }
    return null;
}

var clearer_state: ?[]const u8 = null;

fn clearerReason() []const u8 {
    if (clearer_state) |reason| return reason;
    const res = std.process.Child.run(.{
        .allocator = std.heap.page_allocator,
        .argv = &.{ "python3", "-c", "import clearvoice" },
        .max_output_bytes = 16 * 1024,
    }) catch {
        clearer_state = "ClearerVoice-Studio is not installed (python3 could not start)";
        return clearer_state.?;
    };
    std.heap.page_allocator.free(res.stdout);
    std.heap.page_allocator.free(res.stderr);
    const ok = switch (res.term) {
        .Exited => |code| code == 0,
        else => false,
    };
    clearer_state = if (ok)
        "ClearerVoice-Studio imports, but it is non-realtime PyTorch and is not run in this binary"
    else
        "ClearerVoice-Studio is not installed (python3: import clearvoice failed)";
    return clearer_state.?;
}

pub fn availability(name: []const u8) Availability {
    const spec = findSpec(name) orelse return .{ .ok = false, .reason = "unknown engine" };
    if (std.mem.eql(u8, spec.name, "localvqe-v1.2") or std.mem.eql(u8, spec.name, "localvqe-v1.3")) {
        const found = localvqe_mod.probe(spec.name);
        return .{ .ok = found.ok, .reason = found.reason };
    }
    if (std.mem.eql(u8, spec.name, "mossformer2-48k") or std.mem.eql(u8, spec.name, "frcrn-16k") or std.mem.eql(u8, spec.name, "mossformer-gan-16k")) {
        return .{ .ok = false, .reason = clearerReason() };
    }
    if (std.mem.eql(u8, spec.name, "speex-dereverb")) {
        if (comptime !options.with_speex) return .{ .ok = false, .reason = "not linked in this build" };
        return .{ .ok = true, .reason = "" };
    }
    if (std.mem.eql(u8, spec.name, "rnnoise")) {
        if (!options.with_rnnoise) return .{ .ok = false, .reason = "not linked in this build" };
        return .{ .ok = true, .reason = "" };
    }
    if (std.mem.eql(u8, spec.name, "deepfilter")) {
        if (!options.with_deepfilter) return .{ .ok = false, .reason = "not linked in this build (scripts/build-deepfilter.sh)" };
        return .{ .ok = true, .reason = "" };
    }
    if (std.mem.eql(u8, spec.name, "deepfilter-ll")) {
        if (!options.with_deepfilter) return .{ .ok = false, .reason = "not linked in this build (scripts/build-deepfilter.sh)" };
        if (findDfLlModel(std.heap.page_allocator)) |p| {
            std.heap.page_allocator.free(p);
            return .{ .ok = true, .reason = "" };
        }
        return .{ .ok = false, .reason = "weights missing (~/.local/share/nearmic/DeepFilterNet3_ll_onnx.tar.gz)" };
    }
    if (std.mem.eql(u8, spec.name, "reuse")) {
        if (comptime !options.with_reuse) return .{ .ok = false, .reason = "not linked in this build (scripts/build-reuse.sh)" };
        if (findReuseModel(std.heap.page_allocator)) |p| {
            std.heap.page_allocator.free(p);
            return .{ .ok = true, .reason = "" };
        }
        return .{ .ok = false, .reason = "weights missing (~/.local/share/nearmic/realtime-reuse.safetensors)" };
    }
    if (std.mem.eql(u8, spec.name, "dpdfnet2") or std.mem.eql(u8, spec.name, "dpdfnet8")) {
        if (comptime !options.with_dpdfnet) return .{ .ok = false, .reason = "not linked in this build" };
        if (dpdf_eng_cpu_ok() == 0) return .{ .ok = false, .reason = "this CPU does not support AVX2 and FMA" };
        const file = if (std.mem.eql(u8, spec.name, "dpdfnet2")) weights.dpdfnet2_file else weights.dpdfnet8_file;
        const sha = if (std.mem.eql(u8, spec.name, "dpdfnet2")) weights.dpdfnet2_sha256 else weights.dpdfnet8_sha256;
        const hint = if (std.mem.eql(u8, spec.name, "dpdfnet2"))
            "weights missing (nearmic fetch dpdfnet2)"
        else
            "weights missing (nearmic fetch dpdfnet8)";
        if (weights.find(std.heap.page_allocator, file, sha)) |path| {
            std.heap.page_allocator.free(path);
            return .{ .ok = true, .reason = "" };
        }
        return .{ .ok = false, .reason = hint };
    }
    if (std.mem.eql(u8, spec.name, "fastenhancer")) {
        if (comptime options.with_fastenhancer) {
            if (fe_eng_cpu_ok() == 0) return .{ .ok = false, .reason = "this CPU does not support AVX2, FMA and F16C" };
            if (fe_weights.data.len == 0) return .{ .ok = false, .reason = "weights missing (restage scripts/build-fastenhancer.sh)" };
            return .{ .ok = true, .reason = "" };
        }
        return .{ .ok = false, .reason = "not linked in this build (scripts/build-fastenhancer.sh)" };
    }
    return .{ .ok = true, .reason = "" };
}

pub fn printList(writer: anytype) !void {
    for (catalog) |spec| {
        const avail = availability(spec.name);
        if (avail.ok) {
            try writer.print("{s:<22} yes\n", .{spec.name});
        } else {
            try writer.print("{s:<22} no   {s}\n", .{ spec.name, avail.reason });
        }
    }
}

const Kind = union(enum) {
    chain: *dsp.Chain,
    speex: *SpeexEng,
    rnnoise: *RnnoiseEng,
    deepfilter: *DfEngine,
    reuse: *ReuseEng,
    dpdf: *DpdfEng,
    fastenhancer: *FeEng,
    localvqe: *localvqe_mod.Engine,
};

pub const Slot = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    adapter: fifo.Adapter,
    kind: Kind,
    post: ?*voice.Post = null,
    profile: config.Profile = .desktop,
    thread_request: u32 = 1,
    threads_used: usize = 1,
    cpu_budget: f32 = 0.05,

    pub fn threadsUsed(self: *const Slot) usize {
        return self.threads_used;
    }

    pub fn nativeFrame(self: *const Slot) usize {
        return self.adapter.frame;
    }

    pub fn process(self: *Slot, input: []const f32, output: []f32) void {
        self.adapter.pushHop(input, output);
        if (self.post) |post| post.process(output, self.adapter.vad);
    }

    /// Process one engine-native frame directly with zero FIFO padding delay.
    /// Used by the live PipeWire worker to save a full frame (6.7–20 ms) of latency.
    pub fn processFrame(self: *Slot, input: []const f32, output: []f32) void {
        std.debug.assert(input.len == self.adapter.frame and output.len == self.adapter.frame);
        self.adapter.process_frame(self.adapter.ctx, input, output);
        const vad: f32 = if (self.adapter.vad_fn) |vf| vf(self.adapter.ctx) else -1;
        if (self.post) |post| {
            post.process(output, vad);
        } else if (self.adapter.gain_lin != 1) {
            for (output) |*s| s.* *= self.adapter.gain_lin;
        }
    }

    pub fn delaySamples(self: *const Slot) usize {
        // Offline / 256-hop path includes the adapter pad plus look-ahead limiter.
        const post_delay = if (self.post != null) voice.Post.latency else 0;
        return self.adapter.delaySamples() + post_delay;
    }

    /// True algorithmic delay of the live worker path (direct native-frame
    /// processing: model delay + look-ahead limiter, no FIFO pad).
    pub fn liveDelaySamples(self: *const Slot) usize {
        const post_delay = if (self.post != null) voice.Post.latency else 0;
        return self.adapter.algo_delay + post_delay;
    }

    pub fn setGainDb(self: *Slot, db: f32) void {
        if (self.post) |post| {
            post.makeup = dsp.dbToLin(db);
        } else {
            self.adapter.setGainDb(db);
        }
    }

    pub fn deinit(self: *Slot) void {
        if (self.post) |post| {
            self.allocator.destroy(post);
            self.post = null;
        }
        switch (self.kind) {
            .chain => |chain| self.allocator.destroy(chain),
            .speex => |eng| if (comptime options.with_speex) speex_eng_free(eng),
            .rnnoise => |eng| if (comptime options.with_rnnoise) rnnoise_eng_free(eng),
            .deepfilter => |eng| {
                if (comptime options.with_deepfilter) df_free(eng.st);
                self.allocator.destroy(eng);
            },
            .reuse => |eng| if (comptime options.with_reuse) reuse_eng_free(eng),
            .dpdf => |eng| if (comptime options.with_dpdfnet) dpdf_eng_free(eng),
            .fastenhancer => |eng| if (comptime options.with_fastenhancer) fe_eng_free(eng),
            .localvqe => |eng| {
                eng.deinit();
                self.allocator.destroy(eng);
            },
        }
    }
};

fn processChain(ctx: *anyopaque, input: []const f32, output: []f32) void {
    const chain: *dsp.Chain = @ptrCast(@alignCast(ctx));
    chain.process(input, output);
}

fn processSpeex(ctx: *anyopaque, input: []const f32, output: []f32) void {
    if (comptime !options.with_speex) {
        @memset(output, 0);
        return;
    }
    const eng: *SpeexEng = @ptrCast(@alignCast(ctx));
    speex_eng_process(eng, input.ptr, output.ptr);
}

fn processRnnoise(ctx: *anyopaque, input: []const f32, output: []f32) void {
    if (comptime !options.with_rnnoise) {
        @memset(output, 0);
        return;
    }
    const eng: *RnnoiseEng = @ptrCast(@alignCast(ctx));
    rnnoise_eng_process(eng, input.ptr, output.ptr);
}

fn processDeepfilter(ctx: *anyopaque, input: []const f32, output: []f32) void {
    if (comptime !options.with_deepfilter) {
        @memset(output, 0);
        return;
    }
    const eng: *DfEngine = @ptrCast(@alignCast(ctx));
    // libDF takes a mutable input pointer but does not write to it; copy so
    // the adapter's buffer stays const.
    var x: [480]f32 = undefined;
    @memcpy(&x, input[0..480]);
    eng.lsnr = df_process_frame(eng.st, &x, output.ptr);
}

fn vadDeepfilter(ctx: *anyopaque) f32 {
    const eng: *DfEngine = @ptrCast(@alignCast(ctx));
    return lsnrToSpeech(eng.lsnr);
}

fn vadRnnoise(ctx: *anyopaque) f32 {
    if (comptime !options.with_rnnoise) return -1;
    const eng: *RnnoiseEng = @ptrCast(@alignCast(ctx));
    return rnnoise_eng_vad(eng);
}

fn processDpdf(ctx: *anyopaque, input: []const f32, output: []f32) void {
    if (comptime !options.with_dpdfnet) {
        @memset(output, 0);
        return;
    }
    const eng: *DpdfEng = @ptrCast(@alignCast(ctx));
    dpdf_eng_process(eng, input.ptr, output.ptr);
}

fn processFastenhancer(ctx: *anyopaque, input: []const f32, output: []f32) void {
    if (comptime !options.with_fastenhancer) {
        @memset(output, 0);
        return;
    }
    const eng: *FeEng = @ptrCast(@alignCast(ctx));
    fe_eng_process(eng, input.ptr, output.ptr);
}

fn processReuse(ctx: *anyopaque, input: []const f32, output: []f32) void {
    if (comptime !options.with_reuse) {
        @memset(output, 0);
        return;
    }
    const eng: *ReuseEng = @ptrCast(@alignCast(ctx));
    reuse_eng_process(eng, input.ptr, output.ptr);
}

fn vadReuse(ctx: *anyopaque) f32 {
    if (comptime !options.with_reuse) return -1;
    const eng: *ReuseEng = @ptrCast(@alignCast(ctx));
    return reuse_eng_vad(eng);
}

pub fn open(allocator: std.mem.Allocator, name: []const u8, opts: OpenOptions) !Slot {
    const spec = findSpec(name) orelse return error.UnknownEngine;
    const avail = availability(spec.name);
    const dpdf_can_fetch = options.with_dpdfnet and (std.mem.eql(u8, spec.name, "dpdfnet2") or std.mem.eql(u8, spec.name, "dpdfnet8"));
    if (!avail.ok and !dpdf_can_fetch) return error.Unavailable;
    var slot = Slot{
        .allocator = allocator,
        .name = spec.name,
        .adapter = .{ .frame = spec.frame, .algo_delay = spec.algo_delay },
        .kind = undefined,
        .profile = opts.profile,
        .thread_request = opts.threads,
        .threads_used = 1,
        .cpu_budget = opts.cpu_budget,
    };
    if ((comptime options.with_speex) and std.mem.eql(u8, spec.name, "speex-dereverb")) {
        const eng = speex_eng_new(1) orelse return error.Unavailable;
        slot.kind = .{ .speex = eng };
        slot.adapter.ctx = eng;
        slot.adapter.process_frame = processSpeex;
    } else if (std.mem.eql(u8, spec.name, "rnnoise")) {
        if (comptime !options.with_rnnoise) return error.Unavailable;
        const eng = rnnoise_eng_new() orelse return error.Unavailable;
        slot.kind = .{ .rnnoise = eng };
        slot.adapter.ctx = eng;
        slot.adapter.process_frame = processRnnoise;
        slot.adapter.vad_fn = vadRnnoise;
    } else if (std.mem.eql(u8, spec.name, "deepfilter") or std.mem.eql(u8, spec.name, "deepfilter-ll")) {
        if (comptime !options.with_deepfilter) return error.Unavailable;
        const is_ll = std.mem.eql(u8, spec.name, "deepfilter-ll");
        const ll_path = if (is_ll) (findDfLlModel(allocator) orelse return error.Unavailable) else null;
        defer if (ll_path) |p| allocator.free(p);
        // Full suppression (100 dB): the model's own mask decides what is
        // speech. NEARMIC_DF_ATTEN_DB caps it, e.g. 30 keeps a trace of room.
        const atten: f32 = if (std.posix.getenv("NEARMIC_DF_ATTEN_DB")) |v|
            std.fmt.parseFloat(f32, v) catch 100
        else
            100;
        // Null path loads embedded DeepFilterNet3; non-null loads DeepFilterNet3_ll.
        const st = df_create(if (ll_path) |p| p.ptr else null, atten, null) orelse return error.Unavailable;
        if (df_get_frame_length(st) != spec.frame) {
            df_free(st);
            return error.Unavailable;
        }
        // Subtle post-filter (beta=0.02) improves residual noise & dereverb clarity.
        const pf_beta: f32 = if (std.posix.getenv("DF_POST_BETA")) |v|
            std.fmt.parseFloat(f32, v) catch 0.02
        else
            0.02;
        if (pf_beta > 0) df_set_post_filter_beta(st, pf_beta);
        const eng = allocator.create(DfEngine) catch |err| {
            df_free(st);
            return err;
        };
        eng.* = .{ .st = st };
        slot.kind = .{ .deepfilter = eng };
        slot.adapter.ctx = eng;
        slot.adapter.process_frame = processDeepfilter;
        slot.adapter.vad_fn = vadDeepfilter;
    } else if (std.mem.eql(u8, spec.name, "dpdfnet2") or std.mem.eql(u8, spec.name, "dpdfnet8")) {
        if (comptime !options.with_dpdfnet) return error.Unavailable;
        const which: u8 = if (std.mem.eql(u8, spec.name, "dpdfnet2")) 2 else 8;
        const file = if (which == 2) weights.dpdfnet2_file else weights.dpdfnet8_file;
        const sha = if (which == 2) weights.dpdfnet2_sha256 else weights.dpdfnet8_sha256;
        const path = weights.find(allocator, file, sha) orelse blk: {
            const fetched = weights.fetchDpdf(allocator, which) catch return error.Unavailable;
            break :blk fetched;
        };
        defer allocator.free(path);
        const samples = try weights.readF32(allocator, path);
        defer allocator.free(samples);
        const eng = dpdf_eng_new(which, samples.ptr, samples.len) orelse return error.Unavailable;
        slot.kind = .{ .dpdf = eng };
        slot.adapter.ctx = eng;
        slot.adapter.process_frame = processDpdf;
    } else if (std.mem.eql(u8, spec.name, "reuse")) {
        if (comptime !options.with_reuse) return error.Unavailable;
        const path = findReuseModel(allocator) orelse return error.Unavailable;
        defer allocator.free(path);
        const layers: c_int = if (std.posix.getenv("NEARMIC_REUSE_LAYERS")) |v|
            std.fmt.parseInt(c_int, v, 10) catch 4
        else
            4;
        const threads: c_int = if (std.posix.getenv("REUSE_THREADS")) |v|
            std.fmt.parseInt(c_int, v, 10) catch 4
        else
            4;
        const eng = reuse_eng_new(path.ptr, layers, threads) orelse return error.Unavailable;
        slot.kind = .{ .reuse = eng };
        slot.threads_used = @intCast(@max(1, threads));
        slot.adapter.ctx = eng;
        slot.adapter.process_frame = processReuse;
        slot.adapter.vad_fn = vadReuse;
    } else if (std.mem.eql(u8, spec.name, "fastenhancer")) {
        if (comptime !options.with_fastenhancer) return error.Unavailable;
        // Weights come from the binary itself, so there is nothing to fetch.
        const eng = fe_eng_new(fe_weights.data.ptr, @intCast(fe_weights.data.len)) orelse return error.Unavailable;
        slot.kind = .{ .fastenhancer = eng };
        slot.adapter.ctx = eng;
        slot.adapter.process_frame = processFastenhancer;
    } else if (std.mem.eql(u8, spec.name, "localvqe-v1.2") or std.mem.eql(u8, spec.name, "localvqe-v1.3")) {
        const eng = try allocator.create(localvqe_mod.Engine);
        errdefer allocator.destroy(eng);
        eng.* = localvqe_mod.Engine.open(allocator, spec.name) catch |err| return err;
        slot.kind = .{ .localvqe = eng };
        slot.adapter.ctx = eng;
        slot.adapter.process_frame = localvqe_mod.process;
    } else {
        const chain = try allocator.create(dsp.Chain);
        chain.* = if (std.mem.eql(u8, spec.name, "leveler"))
            dsp.Chain.init(false, false)
        else if (std.mem.eql(u8, spec.name, "dsp"))
            dsp.Chain.init(true, false)
        else
            dsp.Chain.init(true, true);
        slot.kind = .{ .chain = chain };
        slot.adapter.ctx = chain;
        slot.adapter.process_frame = processChain;
    }
    switch (slot.kind) {
        .rnnoise, .deepfilter, .reuse, .dpdf, .fastenhancer, .localvqe => {
            if (std.posix.getenv("NEARMIC_NO_POST") == null) {
                const post = try allocator.create(voice.Post);
                post.* = voice.Post.init(true);
                post.trust_vad = slot.kind == .deepfilter or slot.kind == .reuse;
                slot.post = post;
            }
        },
        else => {},
    }
    slot.adapter.begin();
    return slot;
}

test "fastenhancer, when linked, passes an impulse at its catalog delay" {
    if (comptime !options.with_fastenhancer) return error.SkipZigTest;
    if (!availability("fastenhancer").ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var slot = try open(allocator, "fastenhancer", .{});
    defer slot.deinit();
    const n = dsp.hop * 60;
    const input = try allocator.alloc(f32, n);
    defer allocator.free(input);
    const output = try allocator.alloc(f32, n);
    defer allocator.free(output);
    @memset(input, 0);
    input[4800] = 0.5;
    var offset: usize = 0;
    while (offset < n) : (offset += dsp.hop) {
        slot.process(input[offset..][0..dsp.hop], output[offset..][0..dsp.hop]);
    }
    // 4800 (the impulse) + 320 (adapter pad) + 704 (STFT) + 256 (voice post
    // look-ahead) = 26.7 ms. The EQ spreads an impulse by a sample or two, so
    // the peak only has to land within 0.1 ms of the delay the catalog reports.
    const want: isize = 4800 + @as(isize, @intCast(slot.delaySamples()));
    var best: isize = 0;
    var mag: f32 = 0;
    for (output, 0..) |s, i| {
        try std.testing.expect(std.math.isFinite(s));
        if (@abs(s) > mag) {
            mag = @abs(s);
            best = @intCast(i);
        }
    }
    try std.testing.expect(@abs(best - want) <= 4);
}

test "a second fastenhancer slot takes over the shared engine without freeing it" {
    if (comptime !options.with_fastenhancer) return error.SkipZigTest;
    if (!availability("fastenhancer").ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var first = try open(allocator, "fastenhancer", .{});
    var input: [dsp.hop]f32 = .{0} ** dsp.hop;
    var output: [dsp.hop]f32 = undefined;
    input[0] = 0.5;
    first.process(&input, &output);
    // swapEngine order: the new engine opens before the old one is freed.
    var second = try open(allocator, "fastenhancer", .{});
    first.deinit();
    defer second.deinit();
    input[0] = 0;
    var offset: usize = 0;
    while (offset < dsp.hop * 40) : (offset += dsp.hop) second.process(&input, &output);
    try std.testing.expect(std.math.isFinite(output[0]));
    try std.testing.expect(second.delaySamples() == 320 + 704 + voice.Post.latency);
}

test "reuse, when linked and weights exist, runs finite speech enhancement" {
    if (comptime !options.with_reuse) return error.SkipZigTest;
    if (!availability("reuse").ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var slot = try open(allocator, "reuse", .{});
    defer slot.deinit();
    const n = dsp.hop * 20;
    const input = try allocator.alloc(f32, n);
    defer allocator.free(input);
    const output = try allocator.alloc(f32, n);
    defer allocator.free(output);
    for (input, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / dsp.sample_rate;
        s.* = 0.05 * (@sin(2 * std.math.pi * 180 * t) + 0.5 * @sin(2 * std.math.pi * 360 * t));
    }
    var offset: usize = 0;
    var peak: f32 = 0;
    while (offset < n) : (offset += dsp.hop) {
        slot.process(input[offset..][0..dsp.hop], output[offset..][0..dsp.hop]);
        for (output[offset..][0..dsp.hop]) |s| {
            try std.testing.expect(std.math.isFinite(s));
            peak = @max(peak, @abs(s));
        }
    }
    try std.testing.expect(peak > 0.01);
}
