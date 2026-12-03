const std = @import("std");
const accel = @import("accel.zig");
const dsp = @import("dsp.zig");
const wav = @import("wav.zig");
const config = @import("config.zig");
const rt = @import("rt.zig");
const asrc = @import("asrc.zig");
const engines = @import("engines.zig");
const options = @import("build_options");

pub const version = "0.2.0";
pub const Mode = config.Mode;

extern fn nm_pw_open(target: [*:0]const u8) c_int;
extern fn nm_pw_retarget(target: [*:0]const u8) c_int;
extern fn nm_pw_close() void;
extern fn nm_pw_disconnected() c_int;
extern fn nm_pw_wait(timeout_ms: u32) void;
extern fn nm_pw_wake() void;
extern fn nm_pw_last_error() [*:0]const u8;
extern fn nm_pw_node_id() u32;
extern fn nm_in_read(dst: [*]f32, n: u32) u32;
extern fn nm_out_write(src: [*]const f32, n: u32) u32;
extern fn nm_listen_write(src: [*]const f32, n: u32) u32;
extern fn nm_source_streaming() c_int;
extern fn nm_capture_streaming() c_int;
extern fn nm_capture_error() c_int;
extern fn nm_capture_total() u64;
extern fn nm_set_listen(enabled: c_int) void;
extern fn nm_underruns() u64;
extern fn nm_max_request() u32;
extern fn nm_missing() u64;
extern fn nm_out_take_refill() u32;
extern fn nm_out_level() u32;
extern fn nm_out_drop(n: u32) u32;
extern fn nm_in_level() u32;
extern fn nm_in_drop(n: u32) u32;
extern fn nm_in_total() u64;
extern fn nm_out_total() u64;
extern fn nm_played_total() u64;
extern fn nm_pw_set_low_latency(low: c_int) void;
extern fn nm_pw_sync_latency(out_level: u32) void;
extern fn nm_pw_reserve() u32;
extern fn nm_pw_cycle() u32;
extern fn nm_last_request() u32;
extern fn nm_served_level() u32;
extern fn nm_served_reads() u32;
extern fn nm_listen_streaming() c_int;
extern fn nm_listen_level() u32;
extern fn nm_listen_drop(n: u32) u32;
extern fn nm_pw_latency(in_delay: *i64, out_delay: *i64, listen_delay: *i64) void;

extern "c" fn dlopen(path: [*:0]const u8, flags: c_int) ?*anyopaque;
extern "c" fn dlclose(handle: *anyopaque) c_int;

pub fn engineName() []const u8 {
    return options.shipped;
}

const App = struct {
    allocator: std.mem.Allocator,
    alive: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    mode: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(Mode.suppress)),
    listen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mu: std.Thread.Mutex = .{},
    slot: engines.Slot,
    gain_db: f32 = 0,
    delay_buf: [16384]f32 = .{0} ** 16384,
    delay_pos: usize = 0,
    source_name: [128]u8 = .{0} ** 128,
    source_len: usize = 0,
    /// PipeWire node id of the currently captured source (detects USB replugs
    /// that reuse the same node.name while idle).
    source_pw_id: [16]u8 = .{0} ** 16,
    source_pw_id_len: usize = 0,
    /// Preferred real microphone to reconnect to automatically whenever it
    /// returns after a disconnect (USB unplug/replug, hub reset, boot race).
    preferred_name: [128]u8 = .{0} ** 128,
    preferred_len: usize = 0,
    source_absent: bool = false,
    using_fallback: bool = false,
    /// True while no explicit source is pinned: NearMic captures whatever
    /// microphone PipeWire stars as the default and follows it when it moves.
    source_follow: bool = false,
    config_path: []u8,
    config_mtime: i128 = 0,
    noted_source: [128]u8 = .{0} ** 128,
    noted_len: usize = 0,
    /// The real microphone that held the PipeWire default before NearMic took
    /// the star: what "the default microphone" means while NearMic runs.
    default_name: [128]u8 = .{0} ** 128,
    default_len: usize = 0,
    default_claimed: bool = false,
    failed_engine: [64]u8 = .{0} ** 64,
    failed_len: usize = 0,
    profile: config.Profile = .desktop,
    thread_request: u32 = 1,
    cpu_budget: f32 = 0.05,
    threads_explicit: bool = false,
    budget_explicit: bool = false,
    latency: config.Latency = .low,
};

var global_app: ?*App = null;
var exit_signal: c_int = 0;

fn onSignal(sig: c_int) callconv(.C) void {
    exit_signal = sig;
    if (global_app) |app| app.alive.store(false, .release);
}

pub fn socketPath(buf: []u8) ![]const u8 {
    const uid = std.os.linux.getuid();
    return std.fmt.bufPrintZ(buf, "/tmp/nearmic-{d}.sock", .{uid});
}

fn copyName(dst: []u8, src: []const u8) usize {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

fn applyBypass(app: *App, input: []const f32, output: []f32) void {
    const d = app.slot.liveDelaySamples();
    if (d == 0) {
        @memcpy(output, input);
        return;
    }
    for (input, 0..) |x, i| {
        const at = (app.delay_pos + i) % app.delay_buf.len;
        const from = (at + app.delay_buf.len - d) % app.delay_buf.len;
        output[i] = app.delay_buf[from];
        app.delay_buf[at] = x;
    }
    app.delay_pos = (app.delay_pos + input.len) % app.delay_buf.len;
}

fn openOpts(app: *const App) engines.OpenOptions {
    return .{
        .profile = app.profile,
        .threads = app.thread_request,
        .cpu_budget = app.cpu_budget,
    };
}

fn rememberRuntime(app: *App, cfg: config.Config) void {
    app.profile = cfg.profile;
    app.thread_request = cfg.effectiveThreads();
    app.cpu_budget = cfg.effectiveBudget();
    app.threads_explicit = cfg.threads_explicit;
    app.budget_explicit = cfg.budget_explicit;
}

fn runtimeChanged(app: *const App, cfg: config.Config) bool {
    if (app.profile != cfg.profile) return true;
    if (app.thread_request != cfg.effectiveThreads()) return true;
    if (app.threads_explicit != cfg.threads_explicit) return true;
    if (app.budget_explicit != cfg.budget_explicit) return true;
    if (@abs(app.cpu_budget - cfg.effectiveBudget()) > 0.0001) return true;
    return false;
}

/// DSP runs here, on this worker thread. The PipeWire callback only copies
/// samples into the ring.
fn worker(app: *App) void {
    if (rt.promote(rt.worker_priority)) |why| {
        const reason = switch (why) {
            .errno => |err| @tagName(err),
            .rttime_zero => "RLIMIT_RTTIME is 0",
        };
        if (rt.lowerNice()) |nice| {
            std.debug.print("nearmic: SCHED_FIFO {d} not granted ({s}); running on CFS nice {d}\n", .{ rt.worker_priority, reason, nice });
        } else {
            std.debug.print("nearmic: SCHED_FIFO {d} not granted ({s}); running on CFS\n", .{ rt.worker_priority, reason });
        }
    }
    var input_buf: [1024]f32 = undefined;
    var output_buf: [1024]f32 = undefined;
    var raw_buf: [1024]f32 = undefined;
    var capture: [1024]f32 = undefined;
    var resample = asrc.Asrc{};
    var silence: [512]f32 = .{0} ** 512;
    // Captured audio that waits in front of the DSP is latency too, and the
    // servo can only work it off at 1.5 % (15 ms per second). Whatever queues
    // beyond one extra frame is stale: drop it instead of playing it late.
    var monitor_on = false;
    while (app.alive.load(.acquire)) {
        app.mu.lock();
        const block: usize = app.slot.nativeFrame();
        app.mu.unlock();
        // Drift servo: the ring fill is the integral of the clock difference,
        // so a proportional ratio correction is a first-order loop with no
        // overshoot. The reserve is latency; it follows the latency mode,
        // which can change while the daemon runs.
        const reserve: u32 = nm_pw_reserve();
        const target: f64 = @floatFromInt(reserve);
        const out_cap: u32 = @max(2 * reserve, @as(u32, @intCast(block)) + reserve);
        const max_backlog: u32 = @max(@as(u32, 960), @as(u32, @intCast(block)) * 2);
        const refill = nm_out_take_refill();
        if (refill > 0) {
            var left = refill;
            while (left > 0) {
                const n = @min(left, silence.len);
                _ = nm_out_write(&silence, @intCast(n));
                left -= n;
            }
        }
        const source_live = nm_source_streaming() != 0;
        // The monitor runs the chain on its own: hearing yourself needs no
        // application recording the source.
        const listening = app.listen.load(.acquire) and nm_listen_streaming() != 0;
        if (!source_live and !listening) {
            // Keep the virtual mic fed with silence while the capture side is
            // absent (boot, replug, host not capturing). Otherwise the source
            // callback drains the reserve and every gap becomes an underrun.
            _ = nm_in_drop(nm_in_level());
            resample = asrc.Asrc{};
            const idle_target = @max(reserve, @as(u32, @intCast(block)));
            var level = nm_out_level();
            while (level < idle_target) {
                const n = @min(silence.len, idle_target - level);
                _ = nm_out_write(&silence, @intCast(n));
                level += n;
            }
            if (level > idle_target) _ = nm_out_drop(level - idle_target);
            nm_pw_sync_latency(if (level > idle_target) idle_target else level);
            monitor_on = false;
            nm_pw_wait(250);
            continue;
        }
        if (listening and !monitor_on) {
            // The monitor gets the same jitter margin as the source: drop
            // anything stale and pad its ring to the reserve with silence.
            _ = nm_listen_drop(nm_listen_level());
            const mon_target = @max(reserve, @as(u32, @intCast(block)));
            var level: u32 = 0;
            while (level < mon_target) {
                const n = @min(silence.len, mon_target - level);
                _ = nm_listen_write(&silence, @intCast(n));
                level += n;
            }
            monitor_on = true;
        } else if (!listening) {
            monitor_on = false;
        }
        // A latency change moves the PipeWire cycle once the ring can take it.
        nm_pw_sync_latency(if (source_live) nm_out_level() else nm_listen_level());
        const backlog = nm_in_level();
        if (backlog > max_backlog) _ = nm_in_drop(backlog - @as(u32, @intCast(block)));
        // Hold just enough input in the resampler to feed one native engine frame.
        const pull_target = @max(@as(usize, 512), block + 64);
        if (resample.pending() < pull_target and resample.space() >= 512) {
            const want = @min(pull_target - resample.pending(), capture.len);
            const got = nm_in_read(capture[0..].ptr, @intCast(want));
            resample.write(capture[0..got]);
        }
        var produced: usize = 0;
        while (resample.canRead(block) and produced < 8) {
            // The ring an application reads carries the latency and takes the
            // cap. While only the monitor listens, its ring does instead.
            const held: f64 = @floatFromInt(if (source_live) nm_out_level() else nm_listen_level());
            if (held >= @as(f64, @floatFromInt(out_cap))) break;
            // Drive the level the consumer's last read found. Sampling the ring
            // from here instead lands either side of that read, which parked
            // the reserve a whole cycle above its target.
            const level: f64 = if (nm_served_reads() != 0)
                @floatFromInt(nm_served_level())
            else
                held;
            const err = (level - target) / target;
            resample.ratio = std.math.clamp(1.0 + 0.02 * err, 0.985, 1.015);
            const input = input_buf[0..block];
            const output = output_buf[0..block];
            const raw = raw_buf[0..block];
            resample.read(input);
            const mode: Mode = @enumFromInt(app.mode.load(.acquire));
            app.mu.lock();
            if (app.slot.nativeFrame() == block) {
                // Keep both timelines current so a live mode switch cannot replay
                // old speech. Sanitize non-finite samples so a USB drop can never
                // poison IIR filters or neural state with NaN.
                if (mode == .mute) {
                    @memset(input, 0);
                } else {
                    for (input) |*s| if (!std.math.isFinite(s.*)) {
                        s.* = 0;
                    };
                }
                applyBypass(app, input, raw);
                app.slot.processFrame(input, output);
                switch (mode) {
                    .mute => @memset(output, 0),
                    .bypass => @memcpy(output, raw),
                    .suppress => {
                        for (output) |*s| if (!std.math.isFinite(s.*)) {
                            s.* = 0;
                        };
                    },
                }
            } else {
                // Engine swapped mid-iteration to a different frame size: pass silence
                // for this block and pick up the new frame size on the next loop.
                @memset(output, 0);
            }
            app.mu.unlock();
            if (source_live) _ = nm_out_write(output.ptr, @intCast(block));
            if (listening) {
                if (source_live) {
                    // Bound monitor ring drift when mic and playback clocks differ.
                    const mon_max = out_cap + 256;
                    const mon_lv = nm_listen_level();
                    if (mon_lv > mon_max) _ = nm_listen_drop(mon_lv - @max(reserve, @as(u32, @intCast(block))));
                }
                _ = nm_listen_write(output.ptr, @intCast(block));
            }
            produced += 1;
        }
        if (!source_live) {
            // Nothing reads the source ring while only the monitor listens.
            // Hold it at its reserve, as the idle path does, so an application
            // that starts recording steps into the same steady latency as
            // after startup.
            const mon_idle = @max(reserve, @as(u32, @intCast(block)));
            var level = nm_out_level();
            while (level < mon_idle) {
                const n = @min(silence.len, mon_idle - level);
                _ = nm_out_write(&silence, @intCast(n));
                level += n;
            }
        }
        if (produced == 0) nm_pw_wait(20);
    }
}

/// NearMic's share of the delay an application hears, in milliseconds: the
/// engine's algorithmic delay, the reserve held in the output ring, and one
/// PipeWire cycle (the capture side waits for half of it, the playback side
/// for the other half). The path between PipeWire and the devices is not
/// included; `nearmic status` reports PipeWire's own figures for that.
const Latency = struct { total: f32, engine: f32, reserve: f32, cycle: f32 };

fn latencyMs(delay_samples: usize, reserve: u32, cycle: u32) Latency {
    const engine: f32 = @as(f32, @floatFromInt(delay_samples)) / 48.0;
    const held: f32 = @as(f32, @floatFromInt(reserve)) / 48.0;
    const cyc: f32 = @as(f32, @floatFromInt(cycle)) / 48.0;
    return .{ .total = engine + held + cyc, .engine = engine, .reserve = held, .cycle = cyc };
}

test "latency estimate is the engine delay, the reserve and one cycle" {
    // fastenhancer in low mode: 1280 + 512 + 256 samples = 2048, 42.7 ms.
    const low = latencyMs(1280, 512, 256);
    try std.testing.expectApproxEqAbs(@as(f32, 26.7), low.engine, 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 42.7), low.total, 0.05);
    // deepfilter in normal mode: 2176 + 768 + 512 samples = 72.0 ms.
    const normal = latencyMs(2176, 768, 512);
    try std.testing.expectApproxEqAbs(@as(f32, 72.0), normal.total, 0.05);
}

fn statusText(allocator: std.mem.Allocator, app: *App) ![]u8 {
    const mode: Mode = @enumFromInt(app.mode.load(.acquire));
    var in_delay: i64 = -1;
    var out_delay: i64 = -1;
    var listen_delay: i64 = -1;
    nm_pw_latency(&in_delay, &out_delay, &listen_delay);
    // The cycle an application is actually served, or the one asked for
    // before anything has read from NearMic.
    var cycle = nm_last_request();
    if (cycle == 0 or cycle > 8192) cycle = nm_pw_cycle();
    const live_delay = app.slot.liveDelaySamples();
    const lat = latencyMs(live_delay, nm_pw_reserve(), cycle);
    const src_state: []const u8 = if (app.using_fallback) "fallback" else if (app.source_absent) "waiting" else "connected";
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.print(
        "engine={s}\ngain_db={d}\nmode={s}\nlisten={s}\nlistening={d}\nstreaming={d}\ncapture_streaming={d}\ndelay_samples={d}\nunderruns={d}\ngraph_max_request={d}\nunderrun_missing={d}\nout_fill={d}\nin_fill={d}\nin_total={d}\nout_total={d}\nplayed_total={d}\n",
        .{
            app.slot.name,
            app.gain_db,
            @tagName(mode),
            if (app.listen.load(.acquire)) "on" else "off",
            @intFromBool(app.listen.load(.acquire) and nm_listen_streaming() != 0),
            nm_source_streaming(),
            nm_capture_streaming(),
            live_delay,
            nm_underruns(),
            nm_max_request(),
            nm_missing(),
            nm_out_level(),
            nm_in_level(),
            nm_in_total(),
            nm_out_total(),
            nm_played_total(),
        },
    );
    try w.print(
        "source={s}\npreferred_source={s}\nsource_state={s}\nsource_mode={s}\nshipped={s}\nprofile={s}\nthreads={d}\ncpu_budget={d:.2}\nsimd={s}\nlatency={s}\nreserve={d}\ncycle={d}\nlatency_ms={d:.1}\nengine_ms={d:.1}\nbuffer_ms={d:.1}\ncycle_ms={d:.1}\npw_in_delay={d}\npw_out_delay={d}\npw_listen_delay={d}\n",
        .{
            app.source_name[0..app.source_len],
            app.preferred_name[0..app.preferred_len],
            src_state,
            if (app.source_follow) "follow" else "pinned",
            engineName(),
            config.profileName(app.profile),
            app.slot.threadsUsed(),
            app.cpu_budget,
            dsp.compiledSimd(),
            config.latencyName(app.latency),
            nm_pw_reserve(),
            cycle,
            lat.total,
            lat.engine,
            lat.reserve,
            lat.cycle,
            in_delay,
            out_delay,
            listen_delay,
        },
    );
    return out.toOwnedSlice();
}

fn persist(app: *App, key: []const u8, rendered: []const u8) void {
    config.patchFile(app.allocator, app.config_path, key, rendered) catch |err| {
        std.debug.print("config write failed: {s}\n", .{@errorName(err)});
        return;
    };
    if (std.fs.cwd().statFile(app.config_path)) |st| app.config_mtime = st.mtime else |_| {}
}

fn swapEngine(app: *App, name: []const u8) bool {
    const avail = engines.availability(name);
    if (!avail.ok) {
        std.debug.print("engine {s}: {s}\n", .{ name, avail.reason });
        return false;
    }
    const opened = engines.open(app.allocator, name, openOpts(app)) catch |err| {
        std.debug.print("engine {s}: {s}\n", .{ name, @errorName(err) });
        return false;
    };
    var fresh = opened;
    fresh.setGainDb(app.gain_db);
    app.mu.lock();
    app.slot.deinit();
    app.slot = fresh;
    app.delay_pos = 0;
    @memset(&app.delay_buf, 0);
    app.mu.unlock();
    app.failed_len = 0;
    return true;
}

fn handleCommand(allocator: std.mem.Allocator, app: *App, line: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, line, " \r\n\t");
    if (std.mem.eql(u8, trimmed, "status") or std.mem.eql(u8, trimmed, "doctor")) {
        return statusText(allocator, app);
    }
    if (std.mem.eql(u8, trimmed, "quit")) {
        app.alive.store(false, .release);
        return allocator.dupe(u8, "stopping\n");
    }
    if (std.mem.startsWith(u8, trimmed, "mode ")) {
        const name = trimmed["mode ".len..];
        const mode = std.meta.stringToEnum(Mode, name) orelse return allocator.dupe(u8, "unknown mode\n");
        app.mode.store(@intFromEnum(mode), .release);
        const rendered = try config.quote(allocator, name);
        defer allocator.free(rendered);
        persist(app, "mode", rendered);
        return std.fmt.allocPrint(allocator, "mode={s}\n", .{name});
    }
    if (std.mem.startsWith(u8, trimmed, "listen ")) {
        const name = trimmed["listen ".len..];
        const on = std.mem.eql(u8, name, "on");
        if (!on and !std.mem.eql(u8, name, "off")) return allocator.dupe(u8, "use listen on or listen off\n");
        app.listen.store(on, .release);
        nm_set_listen(if (on) 1 else 0);
        persist(app, "listen", if (on) "true" else "false");
        if (on) return allocator.dupe(u8, "listen=on\nHeadphones only. Speakers will feed the microphone.\n");
        return allocator.dupe(u8, "listen=off\n");
    }
    if (std.mem.startsWith(u8, trimmed, "latency ")) {
        const name = trimmed["latency ".len..];
        const latency = config.parseLatency(name) orelse return allocator.dupe(u8, "use latency low or latency normal\n");
        app.latency = latency;
        nm_pw_set_low_latency(if (latency == .low) 1 else 0);
        const rendered = try config.quote(allocator, config.latencyName(latency));
        defer allocator.free(rendered);
        persist(app, "latency", rendered);
        return std.fmt.allocPrint(allocator, "latency={s}\n", .{config.latencyName(latency)});
    }
    if (std.mem.startsWith(u8, trimmed, "engine ")) {
        const name = std.mem.trim(u8, trimmed["engine ".len..], " ");
        if (!swapEngine(app, name)) return allocator.dupe(u8, "engine unchanged\n");
        const rendered = try config.quote(allocator, app.slot.name);
        defer allocator.free(rendered);
        persist(app, "engine", rendered);
        return std.fmt.allocPrint(allocator, "engine={s}\ndelay_samples={d}\n", .{ app.slot.name, app.slot.liveDelaySamples() });
    }
    if (std.mem.startsWith(u8, trimmed, "source ")) {
        const name = std.mem.trim(u8, trimmed["source ".len..], " ");
        if (name.len == 0 or name.len >= app.source_name.len) return allocator.dupe(u8, "source needs a PipeWire node.name\n");
        if (std.mem.eql(u8, name, "default")) {
            // Reserved word: clear the override and go back to following the
            // system default microphone (config `source = ""`).
            var was: [128]u8 = undefined;
            const was_len = @min(app.source_len, was.len);
            @memcpy(was[0..was_len], app.source_name[0..was_len]);
            app.source_follow = true;
            app.source_len = 0;
            app.source_pw_id_len = 0;
            app.preferred_len = 0;
            app.source_absent = false;
            app.using_fallback = false;
            app.noted_len = 0;
            chooseCaptureTarget(allocator, app);
            rememberPreferred(app, app.source_name[0..app.source_len]);
            persist(app, "source", "\"\"");
            const now = app.source_name[0..app.source_len];
            if (!std.mem.eql(u8, was[0..was_len], now)) {
                var buf: [128:0]u8 = .{0} ** 128;
                @memcpy(buf[0..now.len], now);
                if (nm_pw_retarget(&buf) != 0) {
                    return std.fmt.allocPrint(allocator, "source default: {s}\n", .{std.mem.span(nm_pw_last_error())});
                }
            }
            refreshSourceId(allocator, app);
            return std.fmt.allocPrint(allocator, "source={s}\nsource_mode=follow\n", .{now});
        }
        if (std.mem.eql(u8, name, "nearmic") or !sourceKnown(allocator, name)) {
            return std.fmt.allocPrint(allocator, "unknown source {s}; wpctl status lists the microphones\n", .{name});
        }
        // Rebuild the capture stream on the new node without touching the
        // published source, so every app already recording NearMic keeps
        // running through the switch.
        var buf: [128:0]u8 = .{0} ** 128;
        @memcpy(buf[0..name.len], name);
        if (nm_pw_retarget(&buf) != 0) {
            return std.fmt.allocPrint(allocator, "source {s}: {s}\n", .{ name, std.mem.span(nm_pw_last_error()) });
        }
        app.source_follow = false;
        app.source_absent = false;
        app.using_fallback = false;
        rememberSource(app, name);
        rememberPreferred(app, name);
        refreshSourceId(allocator, app);
        const rendered = try config.quote(allocator, name);
        defer allocator.free(rendered);
        persist(app, "source", rendered);
        return std.fmt.allocPrint(allocator, "source={s}\nsource_mode=pinned\n", .{name});
    }
    if (std.mem.startsWith(u8, trimmed, "gain ")) {
        const text = std.mem.trim(u8, trimmed["gain ".len..], " ");
        const value = std.fmt.parseFloat(f32, text) catch return allocator.dupe(u8, "gain must be a number of dB\n");
        if (!std.math.isFinite(value)) return allocator.dupe(u8, "gain must be finite\n");
        app.mu.lock();
        app.gain_db = value;
        app.slot.setGainDb(value);
        app.mu.unlock();
        var buf: [64]u8 = undefined;
        const rendered = std.fmt.bufPrint(&buf, "{d}", .{value}) catch "0";
        persist(app, "gain_db", rendered);
        return std.fmt.allocPrint(allocator, "gain_db={d}\n", .{value});
    }
    return allocator.dupe(u8, "commands: status, mode suppress|bypass|mute, listen on|off, latency low|normal, engine NAME, source NAME|default, gain DB, quit\n");
}

fn rememberFailure(app: *App, name: []const u8) bool {
    if (std.mem.eql(u8, name, app.failed_engine[0..app.failed_len])) return false;
    app.failed_len = copyName(&app.failed_engine, name);
    return true;
}

fn applyHot(app: *App, cfg: config.Config) void {
    app.mode.store(@intFromEnum(cfg.mode), .release);
    if (cfg.latency != app.latency) {
        app.latency = cfg.latency;
        nm_pw_set_low_latency(if (cfg.latency == .low) 1 else 0);
    }
    const listen = cfg.listen;
    if (app.listen.load(.acquire) != listen) {
        app.listen.store(listen, .release);
        nm_set_listen(if (listen) 1 else 0);
    }
    if (cfg.gain_db != app.gain_db) {
        app.mu.lock();
        app.gain_db = cfg.gain_db;
        app.slot.setGainDb(cfg.gain_db);
        app.mu.unlock();
    }
    const runtime = runtimeChanged(app, cfg);
    const engine_changed = !std.mem.eql(u8, cfg.engine, app.slot.name);
    const saved_profile = app.profile;
    const saved_threads = app.thread_request;
    const saved_budget = app.cpu_budget;
    const saved_threads_explicit = app.threads_explicit;
    const saved_budget_explicit = app.budget_explicit;
    if (runtime) rememberRuntime(app, cfg);
    if (engine_changed or runtime) {
        const avail = engines.availability(cfg.engine);
        const started = avail.ok and swapEngine(app, cfg.engine);
        if (!started) {
            app.profile = saved_profile;
            app.thread_request = saved_threads;
            app.cpu_budget = saved_budget;
            app.threads_explicit = saved_threads_explicit;
            app.budget_explicit = saved_budget_explicit;
            if (rememberFailure(app, cfg.engine)) {
                if (!avail.ok) {
                    std.debug.print("engine {s}: {s}\n", .{ cfg.engine, avail.reason });
                } else {
                    std.debug.print("engine {s} failed to start\n", .{cfg.engine});
                }
            }
        } else {
            std.debug.print("engine={s} profile={s} threads={d} cpu_budget={d:.2} delay_samples={d}\n", .{
                app.slot.name,
                config.profileName(app.profile),
                app.slot.threadsUsed(),
                app.cpu_budget,
                app.slot.delaySamples(),
            });
        }
    }
    const running = app.source_name[0..app.source_len];
    // In follow mode the config stays empty while the running source is the
    // resolved default; that difference is the mode, not a pending change.
    const source_same = std.mem.eql(u8, cfg.source, running) or
        std.mem.eql(u8, cfg.source, app.noted_source[0..app.noted_len]);
    const following = app.source_follow and cfg.source.len == 0;
    if (!source_same and !following) {
        std.debug.print("source change applies on restart\n", .{});
        app.noted_len = copyName(&app.noted_source, cfg.source);
    }
}

fn maybeReload(app: *App) void {
    const st = std.fs.cwd().statFile(app.config_path) catch return;
    if (st.mtime == app.config_mtime) return;
    app.config_mtime = st.mtime;
    const text = std.fs.cwd().readFileAlloc(app.allocator, app.config_path, 64 * 1024) catch |err| {
        std.debug.print("config.toml: {s}\n", .{@errorName(err)});
        return;
    };
    defer app.allocator.free(text);
    const source_copy = app.allocator.dupe(u8, app.source_name[0..app.source_len]) catch return;
    const engine_copy = app.allocator.dupe(u8, app.slot.name) catch {
        app.allocator.free(source_copy);
        return;
    };
    var prev = config.Config{
        .source = source_copy,
        .mode = @enumFromInt(app.mode.load(.acquire)),
        .listen = app.listen.load(.acquire),
        .engine = engine_copy,
        .gain_db = app.gain_db,
        .profile = app.profile,
        .threads = app.thread_request,
        .cpu_budget = app.cpu_budget,
        .threads_explicit = app.threads_explicit,
        .budget_explicit = app.budget_explicit,
        .latency = app.latency,
        .allocator = app.allocator,
    };
    const loaded = config.loadKeeping(app.allocator, &prev, text) catch |err| {
        prev.deinit();
        std.debug.print("config.toml: {s}\nkeeping the previous config\n", .{@errorName(err)});
        return;
    };
    switch (loaded) {
        .err => |msg| {
            prev.deinit();
            std.debug.print("{s}\nkeeping the previous config\n", .{msg});
            app.allocator.free(msg);
        },
        .ok => |cfg| {
            var live = cfg;
            defer live.deinit();
            applyHot(app, live);
        },
    }
}

fn serve(app: *App, server: std.posix.socket_t) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var next_source_check = std.time.Timer.start() catch unreachable;
    var last_cap_total: u64 = nm_capture_total();
    var prev_active_want = false;
    while (app.alive.load(.acquire)) {
        if (nm_pw_disconnected() != 0) {
            app.alive.store(false, .release);
            break;
        }
        var fds = [_]std.posix.pollfd{.{
            .fd = server,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const n = std.posix.poll(&fds, 200) catch continue;
        maybeReload(app);
        if (next_source_check.read() >= 2 * std.time.ns_per_s) {
            next_source_check.reset();
            const active_want = nm_source_streaming() != 0 or (app.listen.load(.acquire) and nm_listen_streaming() != 0);
            const cur_cap = nm_capture_total();
            const active_stalled = (prev_active_want and active_want and (cur_cap == last_cap_total or nm_capture_streaming() == 0)) or nm_capture_error() != 0;
            prev_active_want = active_want;
            last_cap_total = cur_cap;
            reconcileSources(app, active_stalled);
            claimDefault(app);
        }
        if (n == 0) continue;
        const client = std.posix.accept(server, null, null, 0) catch continue;
        defer std.posix.close(client);
        var buf: [256]u8 = undefined;
        const got = std.posix.read(client, &buf) catch continue;
        _ = arena.reset(.retain_capacity);
        const reply = handleCommand(arena.allocator(), app, buf[0..got]) catch continue;
        _ = std.posix.write(client, reply) catch {};
    }
}

fn runWpctl(allocator: std.mem.Allocator, argv: []const []const u8) ?[]u8 {
    const res = std.process.Child.run(.{
        .allocator = allocator,
        .argv = argv,
    }) catch return null;
    allocator.free(res.stderr);
    switch (res.term) {
        .Exited => |code| if (code != 0) {
            allocator.free(res.stdout);
            return null;
        },
        else => {
            allocator.free(res.stdout);
            return null;
        },
    }
    return res.stdout;
}

fn nodeName(allocator: std.mem.Allocator, id: []const u8) ?[]u8 {
    const text = runWpctl(allocator, &.{ "wpctl", "inspect", id }) orelse return null;
    defer allocator.free(text);
    const key = "node.name = \"";
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    const rest = text[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    if (end == 0) return null;
    return allocator.dupe(u8, rest[0..end]) catch null;
}

const SourcePick = struct { id: []const u8, starred: bool };

fn sourcePicks(text: []const u8, out: []SourcePick) usize {
    var in_sources = false;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "Sources:")) |_| {
            in_sources = true;
            continue;
        }
        if (!in_sources) continue;
        if (std.mem.indexOf(u8, line, "Source endpoints:") != null or
            std.mem.indexOf(u8, line, "Filters:") != null or
            std.mem.indexOf(u8, line, "Streams:") != null) break;
        var i: usize = 0;
        while (i < line.len and !std.ascii.isDigit(line[i])) : (i += 1) {}
        if (i == line.len) continue;
        const start = i;
        while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
        if (i == line.len or line[i] != '.') continue;
        if (n < out.len) {
            out[n] = .{ .id = line[start..i], .starred = std.mem.indexOfScalar(u8, line, '*') != null };
            n += 1;
        }
    }
    return n;
}

fn rememberSource(app: *App, name: []const u8) void {
    if (name.len == 0 or std.mem.eql(u8, name, "nearmic")) return;
    const n = @min(name.len, app.source_name.len - 1);
    @memcpy(app.source_name[0..n], name[0..n]);
    app.source_len = n;
    app.source_name[n] = 0;
}

fn rememberPreferred(app: *App, name: []const u8) void {
    if (name.len == 0 or std.mem.eql(u8, name, "nearmic")) return;
    const n = @min(name.len, app.preferred_name.len - 1);
    @memcpy(app.preferred_name[0..n], name[0..n]);
    app.preferred_len = n;
    app.preferred_name[n] = 0;
}

fn rememberSourceId(app: *App, id: []const u8) void {
    const n = @min(id.len, app.source_pw_id.len - 1);
    @memcpy(app.source_pw_id[0..n], id[0..n]);
    app.source_pw_id_len = n;
    app.source_pw_id[n] = 0;
}

fn rememberDefault(app: *App, name: []const u8) void {
    if (name.len == 0 or std.mem.eql(u8, name, "nearmic")) return;
    const n = @min(name.len, app.default_name.len - 1);
    @memcpy(app.default_name[0..n], name[0..n]);
    app.default_len = n;
    app.default_name[n] = 0;
}

const LiveSource = struct {
    id: []const u8,
    name: []const u8,
    starred: bool,
};

/// Strip PipeWire's trailing numeric deduplication suffix (e.g. `.2`, `.3`)
/// appended when a USB device re-enumerates before its old node clears.
/// Only strips when the dot is preceded by an ASCII letter (like
/// `analog-stereo.2`), never touching PCI addresses like `pci-0000_0d_00.4`.
fn baseMicName(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    if (dot == 0 or dot + 1 >= name.len) return name;
    if (!std.ascii.isAlphabetic(name[dot - 1])) return name;
    for (name[dot + 1 ..]) |c| {
        if (!std.ascii.isDigit(c)) return name;
    }
    return name[0..dot];
}

fn sameMicIdentity(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    if (std.mem.eql(u8, a, b)) return true;
    return std.mem.eql(u8, baseMicName(a), baseMicName(b));
}

fn findLiveMic(live: []const LiveSource, want: []const u8) ?LiveSource {
    if (want.len == 0) return null;
    for (live) |s| if (std.mem.eql(u8, s.name, want)) return s;
    for (live) |s| if (sameMicIdentity(s.name, want)) return s;
    return null;
}

const ReconcileInput = struct {
    source_follow: bool,
    preferred: []const u8,
    current_name: []const u8,
    current_id: []const u8,
    was_absent: bool,
    was_fallback: bool,
    active_stalled: bool,
    own_starred: bool,
    default_claimed: bool,
    live: []const LiveSource,
    history: []const []const u8,
};

const ReconcileAction = struct {
    retarget_name: ?[]const u8 = null,
    retarget_id: ?[]const u8 = null,
    new_preferred: ?[]const u8 = null,
    absent: bool = false,
    fallback: bool = false,
    reclaim_default: bool = false,
};

fn planSourceReconcile(in: ReconcileInput) ReconcileAction {
    var action = ReconcileAction{};
    var starred_real: ?LiveSource = null;
    for (in.live) |s| {
        if (s.starred) {
            starred_real = s;
            break;
        }
    }

    var pref = in.preferred;
    if (in.source_follow) {
        if (pref.len == 0) {
            if (starred_real) |s| {
                pref = s.name;
                action.new_preferred = pref;
            } else {
                for (in.history) |h| {
                    if (findLiveMic(in.live, h)) |m| {
                        pref = m.name;
                        action.new_preferred = pref;
                        break;
                    }
                }
                if (pref.len == 0 and in.live.len != 0) {
                    pref = in.live[0].name;
                    action.new_preferred = pref;
                }
            }
        } else if (starred_real) |s| {
            // Only replace the preferred mic when the user (or WirePlumber on a
            // newly plugged device) stars a different mic while the current
            // preferred mic is still connected. If the preferred mic is gone,
            // WirePlumber starring another mic is just a fallback.
            if (findLiveMic(in.live, pref) != null and !sameMicIdentity(s.name, pref)) {
                pref = s.name;
                action.new_preferred = pref;
            }
        }
    }

    if (findLiveMic(in.live, pref)) |m| {
        action.absent = false;
        action.fallback = false;
        const name_changed = !std.mem.eql(u8, m.name, in.current_name);
        const id_changed = in.current_id.len != 0 and !std.mem.eql(u8, m.id, in.current_id);
        if (in.was_absent or in.was_fallback or name_changed or id_changed or in.active_stalled) {
            action.retarget_name = m.name;
        }
        action.retarget_id = m.id;
        if (!in.own_starred) {
            if (!in.default_claimed) {
                action.reclaim_default = true;
            } else if (starred_real) |s| {
                if (sameMicIdentity(s.name, m.name)) action.reclaim_default = true;
            }
        }
        return action;
    }

    // Preferred microphone is currently disconnected / absent.
    action.absent = true;
    if (in.source_follow) {
        var fb: ?LiveSource = starred_real;
        if (fb == null) {
            for (in.history) |h| {
                if (findLiveMic(in.live, h)) |m| {
                    fb = m;
                    break;
                }
            }
        }
        if (fb == null and in.live.len != 0) fb = in.live[0];
        if (fb) |f| {
            action.fallback = true;
            const fb_changed = !std.mem.eql(u8, f.name, in.current_name) or
                (in.current_id.len != 0 and !std.mem.eql(u8, f.id, in.current_id));
            if (fb_changed or in.active_stalled) {
                action.retarget_name = f.name;
            }
            action.retarget_id = f.id;
            if (!in.own_starred) {
                if (!in.default_claimed) {
                    action.reclaim_default = true;
                } else if (starred_real) |s| {
                    if (sameMicIdentity(s.name, f.name)) action.reclaim_default = true;
                }
            }
        }
    }
    return action;
}

fn refreshSourceId(allocator: std.mem.Allocator, app: *App) void {
    app.source_pw_id_len = 0;
    const want = app.source_name[0..app.source_len];
    if (want.len == 0) return;
    const status = runWpctl(allocator, &.{ "wpctl", "status" }) orelse return;
    defer allocator.free(status);
    var picks: [16]SourcePick = undefined;
    const n = sourcePicks(status, &picks);
    for (picks[0..n]) |pick| {
        const name = nodeName(allocator, pick.id) orelse continue;
        defer allocator.free(name);
        if (std.mem.eql(u8, name, want)) {
            rememberSourceId(app, pick.id);
            return;
        }
    }
}

/// True when `want` is the node.name of a source currently in the PipeWire
/// graph. A live retarget to a name PipeWire cannot match would fall back to
/// the default source - which is NearMic itself while it runs - so unknown
/// names are rejected instead of silently self-capturing.
fn sourceKnown(allocator: std.mem.Allocator, want: []const u8) bool {
    const status = runWpctl(allocator, &.{ "wpctl", "status" }) orelse return false;
    defer allocator.free(status);
    var picks: [16]SourcePick = undefined;
    const n = sourcePicks(status, &picks);
    for (picks[0..n]) |pick| {
        const name = nodeName(allocator, pick.id) orelse continue;
        defer allocator.free(name);
        if (std.mem.eql(u8, name, want)) return true;
    }
    return false;
}

/// Indexed `default.configured.audio.source.N` lines from WirePlumber's
/// default-nodes file, oldest first. The unindexed key is the current default
/// and is "nearmic" for the whole time NearMic holds the star, so it is not a
/// capture target. Slices point into `text`.
fn historySources(text: []const u8, out: [][]const u8) usize {
    var slots: [32]?[]const u8 = .{null} ** 32;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        const prefix = "default.configured.audio.source.";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const rest = line[prefix.len..];
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse continue;
        const idx = std.fmt.parseInt(usize, rest[0..eq], 10) catch continue;
        if (idx >= slots.len) continue;
        const name = std.mem.trim(u8, rest[eq + 1 ..], " \"");
        if (name.len == 0 or std.mem.eql(u8, name, "nearmic")) continue;
        slots[idx] = name;
    }
    var n: usize = 0;
    for (slots) |slot| {
        if (slot) |name| {
            if (n >= out.len) break;
            out[n] = name;
            n += 1;
        }
    }
    return n;
}

fn nameListed(names: []const []const u8, want: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, want)) return true;
    return false;
}

/// Real microphone to capture while the live default is NearMic. A history
/// entry that is in the graph wins; otherwise the oldest entry, so the
/// capture stream can wait for that device to appear.
fn pickRememberedSource(history: []const []const u8, live: []const []const u8) ?[]const u8 {
    for (history) |name| if (nameListed(live, name)) return name;
    if (history.len != 0) return history[0];
    return null;
}

fn adoptRemembered(allocator: std.mem.Allocator, app: *App, live: []const []const u8) bool {
    if (app.default_len != 0) {
        const def = app.default_name[0..app.default_len];
        if (live.len == 0 or nameListed(live, def)) {
            rememberSource(app, def);
            return true;
        }
    }
    const home = std.posix.getenv("HOME") orelse return false;
    const path = std.fmt.allocPrint(allocator, "{s}/.local/state/wireplumber/default-nodes", .{home}) catch return false;
    defer allocator.free(path);
    const text = std.fs.cwd().readFileAlloc(allocator, path, 64 * 1024) catch return false;
    defer allocator.free(text);
    var hist: [32][]const u8 = undefined;
    const hn = historySources(text, &hist);
    const pick = pickRememberedSource(hist[0..hn], live) orelse return false;
    rememberDefault(app, pick);
    rememberSource(app, pick);
    return true;
}

fn chooseCaptureTarget(allocator: std.mem.Allocator, app: *App) void {
    if (app.source_len != 0) return;
    const status = runWpctl(allocator, &.{ "wpctl", "status" }) orelse {
        // PipeWire not up yet. The remembered real mic, not a blind guess.
        _ = adoptRemembered(allocator, app, &.{});
        return;
    };
    defer allocator.free(status);
    var picks: [16]SourcePick = undefined;
    const n = sourcePicks(status, &picks);
    var live_store: [16][128]u8 = undefined;
    var live: [16][]const u8 = undefined;
    var live_n: usize = 0;
    var starred_name: ?[]u8 = null;
    defer if (starred_name) |name| allocator.free(name);
    for (picks[0..n]) |pick| {
        const name = nodeName(allocator, pick.id) orelse continue;
        if (std.mem.eql(u8, name, "nearmic")) {
            allocator.free(name);
            continue;
        }
        if (pick.starred and starred_name == null) {
            starred_name = name;
            continue;
        }
        if (live_n < live.len and name.len < live_store[live_n].len) {
            @memcpy(live_store[live_n][0..name.len], name);
            live[live_n] = live_store[live_n][0..name.len];
            live_n += 1;
        }
        allocator.free(name);
    }
    if (starred_name) |name| {
        rememberDefault(app, name);
        rememberSource(app, name);
        return;
    }
    // NearMic itself holds the star. WirePlumber's previous configured
    // source is the microphone that held it before this process started.
    if (adoptRemembered(allocator, app, live[0..live_n])) return;
    if (live_n != 0) rememberSource(app, live[0]);
}

test "source history skips nearmic and prefers a microphone that is live" {
    const text =
        \\[default-nodes]
        \\default.configured.audio.source=nearmic
        \\default.configured.audio.source.1=alsa_input.usb-G522
        \\default.configured.audio.source.0=alsa_input.usb-Maono
        \\default.configured.audio.source.2=nearmic
        \\
    ;
    var hist: [8][]const u8 = undefined;
    const hn = historySources(text, &hist);
    try std.testing.expectEqual(@as(usize, 2), hn);
    try std.testing.expectEqualStrings("alsa_input.usb-Maono", hist[0]);
    const both = [_][]const u8{ "alsa_input.usb-G522", "alsa_input.usb-Maono" };
    try std.testing.expectEqualStrings("alsa_input.usb-Maono", pickRememberedSource(hist[0..hn], &both).?);
    const only_headset = [_][]const u8{"alsa_input.usb-G522"};
    try std.testing.expectEqualStrings("alsa_input.usb-G522", pickRememberedSource(hist[0..hn], &only_headset).?);
    // Nothing enumerated yet: still name the last real mic so capture can wait.
    const none: []const []const u8 = &.{};
    try std.testing.expectEqualStrings("alsa_input.usb-Maono", pickRememberedSource(hist[0..hn], none).?);
}

test "sourcePicks stops before Filters and Streams" {
    const text =
        \\Audio
        \\ ├─ Sources:
        \\ │  *   63. NearMic
        \\ │      67. Maono ProStudio 2x2 Lite
        \\ ├─ Filters:
        \\ │      88. RNNoise Filter
        \\ └─ Streams:
        \\        94. nearmic-capture
        \\
    ;
    var picks: [8]SourcePick = undefined;
    const n = sourcePicks(text, &picks);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("63", picks[0].id);
    try std.testing.expect(picks[0].starred);
    try std.testing.expectEqualStrings("67", picks[1].id);
    try std.testing.expect(!picks[1].starred);
}

test "sameMicIdentity matches PipeWire numeric suffixes without breaking PCI ids" {
    try std.testing.expect(sameMicIdentity(
        "alsa_input.usb-Maono-00.analog-stereo",
        "alsa_input.usb-Maono-00.analog-stereo.2",
    ));
    try std.testing.expect(sameMicIdentity(
        "alsa_input.usb-Maono-00.analog-stereo.2",
        "alsa_input.usb-Maono-00.analog-stereo.3",
    ));
    try std.testing.expect(!sameMicIdentity(
        "alsa_input.pci-0000_0d_00.4",
        "alsa_input.pci-0000_0d_00.5",
    ));
    try std.testing.expect(!sameMicIdentity(
        "alsa_input.usb-Maono-00.analog-stereo",
        "alsa_input.usb-Logitech-00.mono-fallback",
    ));
}

test "USB disconnect falls back to internal mic and reconnects to USB mic on return" {
    const usb = "alsa_input.usb-Maono-00.analog-stereo";
    const internal = "alsa_input.pci-0000_00_1f.3.HiFi__Mic__source";
    // 1. USB unplugged: falls back to internal mic while keeping preferred = usb.
    const unplug = planSourceReconcile(.{
        .source_follow = true,
        .preferred = usb,
        .current_name = usb,
        .current_id = "80",
        .was_absent = false,
        .was_fallback = false,
        .active_stalled = false,
        .own_starred = true,
        .default_claimed = true,
        .live = &.{.{ .id = "69", .name = internal, .starred = false }},
        .history = &.{usb},
    });
    try std.testing.expect(unplug.absent);
    try std.testing.expect(unplug.fallback);
    try std.testing.expect(unplug.new_preferred == null);
    try std.testing.expectEqualStrings(internal, unplug.retarget_name.?);
    try std.testing.expectEqualStrings("69", unplug.retarget_id.?);

    // 2. USB plugged back in (even without getting starred): switches back to usb!
    const replug = planSourceReconcile(.{
        .source_follow = true,
        .preferred = usb,
        .current_name = internal,
        .current_id = "69",
        .was_absent = true,
        .was_fallback = true,
        .active_stalled = false,
        .own_starred = true,
        .default_claimed = true,
        .live = &.{
            .{ .id = "69", .name = internal, .starred = false },
            .{ .id = "120", .name = usb, .starred = false },
        },
        .history = &.{usb},
    });
    try std.testing.expect(!replug.absent);
    try std.testing.expect(!replug.fallback);
    try std.testing.expectEqualStrings(usb, replug.retarget_name.?);
    try std.testing.expectEqualStrings("120", replug.retarget_id.?);
}

test "USB replug with .2 suffix, node id change while idle, and star reclaim" {
    const usb = "alsa_input.usb-Maono-00.analog-stereo";
    const usb2 = "alsa_input.usb-Maono-00.analog-stereo.2";
    // Replug returns with .2 suffix and WirePlumber starred it -> retarget and reclaim star.
    const suffix = planSourceReconcile(.{
        .source_follow = true,
        .preferred = usb,
        .current_name = usb,
        .current_id = "",
        .was_absent = true,
        .was_fallback = false,
        .active_stalled = false,
        .own_starred = false,
        .default_claimed = true,
        .live = &.{.{ .id = "131", .name = usb2, .starred = true }},
        .history = &.{},
    });
    try std.testing.expect(!suffix.absent);
    try std.testing.expectEqualStrings(usb2, suffix.retarget_name.?);
    try std.testing.expect(suffix.reclaim_default);

    // Rapid USB reset while idle: same name, new PipeWire node id -> must retarget!
    const idle_reset = planSourceReconcile(.{
        .source_follow = true,
        .preferred = usb,
        .current_name = usb,
        .current_id = "67",
        .was_absent = false,
        .was_fallback = false,
        .active_stalled = false,
        .own_starred = true,
        .default_claimed = true,
        .live = &.{.{ .id = "144", .name = usb, .starred = false }},
        .history = &.{},
    });
    try std.testing.expectEqualStrings(usb, idle_reset.retarget_name.?);
    try std.testing.expectEqualStrings("144", idle_reset.retarget_id.?);

    // Pinned mode: waits when disconnected, reconnects immediately when back.
    const pinned_gone = planSourceReconcile(.{
        .source_follow = false,
        .preferred = usb,
        .current_name = usb,
        .current_id = "67",
        .was_absent = false,
        .was_fallback = false,
        .active_stalled = false,
        .own_starred = true,
        .default_claimed = true,
        .live = &.{.{ .id = "69", .name = "alsa_input.internal", .starred = false }},
        .history = &.{},
    });
    try std.testing.expect(pinned_gone.absent);
    try std.testing.expect(!pinned_gone.fallback);
    try std.testing.expect(pinned_gone.retarget_name == null);

    const pinned_back = planSourceReconcile(.{
        .source_follow = false,
        .preferred = usb,
        .current_name = usb,
        .current_id = "",
        .was_absent = true,
        .was_fallback = false,
        .active_stalled = false,
        .own_starred = true,
        .default_claimed = true,
        .live = &.{
            .{ .id = "69", .name = "alsa_input.internal", .starred = false },
            .{ .id = "155", .name = usb, .starred = false },
        },
        .history = &.{},
    });
    try std.testing.expect(!pinned_back.absent);
    try std.testing.expectEqualStrings(usb, pinned_back.retarget_name.?);
    try std.testing.expectEqualStrings("155", pinned_back.retarget_id.?);
}

/// The starred (default) source that is not NearMic itself, or null when the
/// default is NearMic or nothing is starred. Allocated; caller frees.
fn starredSourceName(allocator: std.mem.Allocator) ?[]u8 {
    const status = runWpctl(allocator, &.{ "wpctl", "status" }) orelse return null;
    defer allocator.free(status);
    var picks: [16]SourcePick = undefined;
    const n = sourcePicks(status, &picks);
    for (picks[0..n]) |pick| {
        if (!pick.starred) continue;
        const name = nodeName(allocator, pick.id) orelse return null;
        if (std.mem.eql(u8, name, "nearmic")) {
            allocator.free(name);
            return null;
        }
        return name;
    }
    return null;
}

/// Reconcile the live PipeWire sources against our preferred microphone.
/// Handles USB disconnect/reconnect (including PipeWire node ID changes while
/// idle, `.2` deduplication suffixes, temporary fallback to another mic, and
/// WirePlumber moving the default star on replug), as well as active capture
/// stalls. Steady state uses a single `wpctl status` call with zero inspects.
fn reconcileSources(app: *App, active_stalled: bool) void {
    const status = runWpctl(app.allocator, &.{ "wpctl", "status" }) orelse return;
    defer app.allocator.free(status);
    var picks: [16]SourcePick = undefined;
    const n = sourcePicks(status, &picks);

    var own_id_buf: [16]u8 = undefined;
    const own_node = nm_pw_node_id();
    const own_id: []const u8 = if (own_node != 0 and own_node != std.math.maxInt(u32))
        (std.fmt.bufPrint(&own_id_buf, "{d}", .{own_node}) catch "")
    else
        "";

    var own_starred = false;
    var other_starred = false;
    var current_id_seen = false;
    const cur_id = app.source_pw_id[0..app.source_pw_id_len];
    for (picks[0..n]) |pick| {
        if (cur_id.len != 0 and std.mem.eql(u8, pick.id, cur_id)) current_id_seen = true;
        if (pick.starred) {
            if (own_id.len != 0 and std.mem.eql(u8, pick.id, own_id)) {
                own_starred = true;
            } else {
                other_starred = true;
            }
        }
    }

    const no_default = std.posix.getenv("NEARMIC_NO_DEFAULT") != null;
    if (!active_stalled and !app.source_absent and !app.using_fallback and
        current_id_seen and app.preferred_len != 0 and !other_starred and
        (own_starred or no_default))
    {
        return;
    }

    var live_names: [16]?[]u8 = .{null} ** 16;
    defer for (live_names) |opt| if (opt) |s| app.allocator.free(s);
    var live: [16]LiveSource = undefined;
    var live_n: usize = 0;
    for (picks[0..n]) |pick| {
        if (own_id.len != 0 and std.mem.eql(u8, pick.id, own_id)) continue;
        const name = nodeName(app.allocator, pick.id) orelse continue;
        if (std.mem.eql(u8, name, "nearmic")) {
            app.allocator.free(name);
            continue;
        }
        if (live_n < live.len) {
            live_names[live_n] = name;
            live[live_n] = .{ .id = pick.id, .name = name, .starred = pick.starred };
            live_n += 1;
        } else {
            app.allocator.free(name);
        }
    }

    var hist_text: ?[]u8 = null;
    defer if (hist_text) |t| app.allocator.free(t);
    var hist: [32][]const u8 = undefined;
    var hn: usize = 0;
    if (std.posix.getenv("HOME")) |home| {
        if (std.fmt.allocPrint(app.allocator, "{s}/.local/state/wireplumber/default-nodes", .{home})) |p| {
            defer app.allocator.free(p);
            if (std.fs.cwd().readFileAlloc(app.allocator, p, 64 * 1024)) |t| {
                hist_text = t;
                hn = historySources(t, &hist);
            } else |_| {}
        } else |_| {}
    }

    const action = planSourceReconcile(.{
        .source_follow = app.source_follow,
        .preferred = app.preferred_name[0..app.preferred_len],
        .current_name = app.source_name[0..app.source_len],
        .current_id = cur_id,
        .was_absent = app.source_absent,
        .was_fallback = app.using_fallback,
        .active_stalled = active_stalled,
        .own_starred = own_starred,
        .default_claimed = app.default_claimed,
        .live = live[0..live_n],
        .history = hist[0..hn],
    });

    if (action.new_preferred) |np| {
        rememberPreferred(app, np);
        rememberDefault(app, np);
    }

    if (action.retarget_name) |target| {
        if (target.len < 128) {
            var buf: [128:0]u8 = .{0} ** 128;
            @memcpy(buf[0..target.len], target);
            if (nm_pw_retarget(&buf) == 0) {
                const was_recovering = app.source_absent or app.using_fallback or active_stalled;
                rememberSource(app, target);
                if (action.retarget_id) |rid| rememberSourceId(app, rid) else app.source_pw_id_len = 0;
                app.source_absent = action.absent;
                app.using_fallback = action.fallback;
                if (action.fallback) {
                    std.debug.print("source={s} (temporary fallback; waiting for {s})\n", .{
                        target,
                        app.preferred_name[0..app.preferred_len],
                    });
                } else if (was_recovering) {
                    std.debug.print("source={s} (reconnected)\n", .{target});
                } else {
                    std.debug.print("source={s} (following the default)\n", .{target});
                }
            } else {
                app.source_absent = true;
            }
        }
    } else {
        if (action.retarget_id) |rid| {
            rememberSourceId(app, rid);
        } else if (action.absent and !action.fallback) {
            if (!app.source_absent and app.preferred_len != 0) {
                std.debug.print("source={s} disconnected; waiting for reconnect\n", .{
                    app.preferred_name[0..app.preferred_len],
                });
            }
            app.source_pw_id_len = 0;
        }
        app.source_absent = action.absent;
        app.using_fallback = action.fallback;
    }

    if (action.reclaim_default and !no_default and own_id.len != 0 and app.source_len != 0) {
        if (app.default_len == 0) rememberDefault(app, app.source_name[0..app.source_len]);
        if (setDefault(app.allocator, own_id)) app.default_claimed = true;
    }
}

fn setDefault(allocator: std.mem.Allocator, id: []const u8) bool {
    const result = runWpctl(allocator, &.{ "wpctl", "set-default", id }) orelse return false;
    allocator.free(result);
    return true;
}

fn claimDefault(app: *App) void {
    if (app.default_claimed or app.source_len == 0 or std.posix.getenv("NEARMIC_NO_DEFAULT") != null) return;
    const node = nm_pw_node_id();
    if (node == 0 or node == std.math.maxInt(u32)) return;

    // PipeWire can publish our node before WirePlumber discovers the real
    // sources and restores its default. Wait for that default before replacing it.
    // Once WirePlumber has saved "nearmic" as the configured default, the next
    // boot already has the star on us and there is no real mic to wait for.
    if (starredSourceName(app.allocator)) |name| {
        defer app.allocator.free(name);
        if (app.source_follow and !std.mem.eql(u8, name, app.source_name[0..app.source_len])) return;
        rememberDefault(app, name);
    } else if (app.default_len == 0) {
        rememberDefault(app, app.source_name[0..app.source_len]);
    }
    var id_buf: [16]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "{d}", .{node}) catch unreachable;
    if (setDefault(app.allocator, id)) app.default_claimed = true;
}

fn restoreDefault(app: *App) void {
    if (!app.default_claimed or app.default_len == 0) return;
    const status = runWpctl(app.allocator, &.{ "wpctl", "status" }) orelse return;
    defer app.allocator.free(status);
    var id_buf: [16]u8 = undefined;
    const own_id = std.fmt.bufPrint(&id_buf, "{d}", .{nm_pw_node_id()}) catch unreachable;
    var picks: [16]SourcePick = undefined;
    const n = sourcePicks(status, &picks);
    // Honor a different default selected by the user while NearMic was running.
    for (picks[0..n]) |pick| {
        if (pick.starred and std.mem.eql(u8, pick.id, own_id)) break;
    } else return;
    for (picks[0..n]) |pick| {
        const name = nodeName(app.allocator, pick.id) orelse continue;
        defer app.allocator.free(name);
        if (std.mem.eql(u8, name, app.default_name[0..app.default_len])) {
            _ = setDefault(app.allocator, pick.id);
            return;
        }
    }
}

pub fn runDaemon(allocator: std.mem.Allocator) !void {
    var cfg = try config.loadUser(allocator);
    defer cfg.deinit();
    const home = std.posix.getenv("HOME") orelse "/tmp";
    const config_path = try config.configPath(allocator, home);
    var app = App{
        .allocator = allocator,
        .slot = undefined,
        .gain_db = cfg.gain_db,
        .config_path = config_path,
    };
    rememberRuntime(&app, cfg);
    // The streams are created with this mode's PipeWire cycle.
    app.latency = cfg.latency;
    nm_pw_set_low_latency(if (cfg.latency == .low) 1 else 0);
    var slot = engines.open(allocator, cfg.engine, openOpts(&app)) catch |err| blk: {
        std.debug.print("engine {s}: {s}\n", .{ cfg.engine, @errorName(err) });
        if (!std.mem.eql(u8, cfg.engine, "rnnoise")) {
            if (engines.open(allocator, "rnnoise", openOpts(&app))) |fallback| {
                std.debug.print("falling back to rnnoise\n", .{});
                break :blk fallback;
            } else |_| {}
        }
        std.debug.print("falling back to dsp-dereverb\n", .{});
        break :blk try engines.open(allocator, "dsp-dereverb", openOpts(&app));
    };
    slot.setGainDb(cfg.gain_db);
    app.slot = slot;
    app.mode.store(@intFromEnum(cfg.mode), .release);
    app.listen.store(cfg.listen, .release);
    // `source = "default"` reads the same as empty: follow the system default
    // microphone. "default" is the reserved clear word of `nearmic source`.
    if (cfg.source.len != 0 and !std.mem.eql(u8, cfg.source, "default")) {
        rememberSource(&app, cfg.source);
        rememberPreferred(&app, cfg.source);
    } else {
        app.source_follow = true;
    }
    if (std.fs.cwd().statFile(config_path)) |st| app.config_mtime = st.mtime else |_| {}
    defer {
        app.slot.deinit();
        allocator.free(app.config_path);
    }

    chooseCaptureTarget(allocator, &app);
    if (app.preferred_len == 0 and app.source_len != 0) {
        rememberPreferred(&app, app.source_name[0..app.source_len]);
    }
    refreshSourceId(allocator, &app);
    if (app.source_len != 0 and app.source_pw_id_len == 0) {
        app.source_absent = true;
    }
    global_app = &app;
    defer global_app = null;
    var act = std.posix.Sigaction{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);

    var path_buf: [128]u8 = undefined;
    const path = try socketPath(&path_buf);
    if (daemonListening(path)) {
        std.debug.print("NearMic is already running\n", .{});
        return;
    }
    std.posix.unlink(path) catch {};
    const server = try std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(server);
    var addr = std.mem.zeroes(std.posix.sockaddr.un);
    addr.family = std.posix.AF.UNIX;
    @memcpy(addr.path[0..path.len], path);
    std.posix.bind(server, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)) catch |err| {
        if (err == error.AddressInUse) {
            std.debug.print("NearMic is already running\n", .{});
            return;
        }
        return err;
    };
    try std.posix.listen(server, 4);
    defer std.posix.unlink(path) catch {};

    var target_buf: [128:0]u8 = .{0} ** 128;
    @memcpy(target_buf[0..app.source_len], app.source_name[0..app.source_len]);
    if (nm_pw_open(&target_buf) != 0) {
        std.debug.print("{s}\n", .{std.mem.span(nm_pw_last_error())});
        return error.PipeWire;
    }
    defer nm_pw_close();
    if (app.listen.load(.acquire)) nm_set_listen(1);

    const thread = try std.Thread.spawn(.{}, worker, .{&app});
    defer {
        app.alive.store(false, .release);
        nm_pw_wake();
        thread.join();
    }

    claimDefault(&app);
    defer restoreDefault(&app);

    const hw = accel.probe();
    std.debug.print("NearMic {s} is running ({s}, {d} sample delay, profile {s}, {d} dsp threads, cpu budget {d:.2}, simd {s}). Pick NearMic as the microphone.\n", .{
        version,
        app.slot.name,
        app.slot.liveDelaySamples(),
        config.profileName(app.profile),
        app.slot.threadsUsed(),
        app.cpu_budget,
        hw.simd,
    });
    serve(&app, server);
    if (nm_pw_disconnected() != 0) {
        std.debug.print("NearMic stopping: PipeWire disconnected\n", .{});
        return error.PipeWire;
    }
    if (exit_signal != 0) {
        std.debug.print("NearMic stopping on signal {d}\n", .{exit_signal});
    } else {
        std.debug.print("NearMic stopping: quit command\n", .{});
    }
}

fn daemonListening(path: []const u8) bool {
    const sock = std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0) catch return false;
    defer std.posix.close(sock);
    var addr = std.mem.zeroes(std.posix.sockaddr.un);
    addr.family = std.posix.AF.UNIX;
    @memcpy(addr.path[0..path.len], path);
    std.posix.connect(sock, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)) catch return false;
    return true;
}

pub fn sendCommand(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    var path_buf: [128]u8 = undefined;
    const path = try socketPath(&path_buf);
    const sock = try std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(sock);
    var addr = std.mem.zeroes(std.posix.sockaddr.un);
    addr.family = std.posix.AF.UNIX;
    @memcpy(addr.path[0..path.len], path);
    std.posix.connect(sock, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)) catch {
        return error.NotRunning;
    };
    _ = try std.posix.write(sock, line);
    _ = try std.posix.write(sock, "\n");
    var list = std.ArrayList(u8).init(allocator);
    errdefer list.deinit();
    var buf: [512]u8 = undefined;
    while (list.items.len < 4096) {
        const n = std.posix.read(sock, &buf) catch return error.NotRunning;
        if (n == 0) break;
        try list.appendSlice(buf[0..n]);
    }
    return list.toOwnedSlice();
}

pub fn enhance(allocator: std.mem.Allocator, in_path: []const u8, out_path: []const u8) !void {
    var cfg = try config.loadUser(allocator);
    defer cfg.deinit();
    var pcm = try wav.readWav(allocator, in_path);
    defer pcm.deinit();
    const n = pcm.samples.len - (pcm.samples.len % dsp.hop);
    if (n == 0) return error.TooShort;
    var slot = engines.open(allocator, cfg.engine, .{
        .profile = cfg.profile,
        .threads = cfg.effectiveThreads(),
        .cpu_budget = cfg.effectiveBudget(),
    }) catch {
        const avail = engines.availability(cfg.engine);
        std.debug.print("engine {s}: {s}\n", .{ cfg.engine, avail.reason });
        return error.Unavailable;
    };
    defer slot.deinit();
    slot.setGainDb(cfg.gain_db);
    const output = try allocator.alloc(f32, n);
    defer allocator.free(output);
    var offset: usize = 0;
    while (offset < n) : (offset += dsp.hop) {
        slot.process(pcm.samples[offset..][0..dsp.hop], output[offset..][0..dsp.hop]);
    }
    try wav.writeWav(out_path, output);
    std.debug.print("wrote {s} ({d} samples, engine {s})\n", .{ out_path, n, slot.name });
}

pub fn pipewireLibraryPresent() bool {
    const names = [_][:0]const u8{ "libpipewire-0.3.so.0", "libpipewire-0.3.so.2", "libpipewire-0.3.so" };
    for (names) |name| {
        const handle = dlopen(name, 2) orelse continue;
        _ = dlclose(handle);
        return true;
    }
    return false;
}
