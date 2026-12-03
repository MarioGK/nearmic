const std = @import("std");
const app = @import("app.zig");
const bench = @import("bench.zig");
const config = @import("config.zig");
const engines = @import("engines.zig");
const install = @import("install.zig");
const qa = @import("qa.zig");
const weights = @import("weights.zig");

fn usage() void {
    std.debug.print(
        \\NearMic {s}
        \\Live virtual microphone: the real mic, cleaned, as a PipeWire source.
        \\
        \\  nearmic install             install everything and start it:
        \\                              ~/.local/bin/nearmic, the systemd --user
        \\                              units (nearmic + dashboard), the console
        \\                              on http://127.0.0.1:8080/, a seeded config
        \\  nearmic setup               same as install
        \\  nearmic run                 the daemon (what the service runs)
        \\  nearmic engines
        \\  nearmic engine NAME
        \\  nearmic source NODE        switch the captured microphone live
        \\  nearmic source default     stop overriding; follow the default mic
        \\  nearmic gain DB
        \\  nearmic qa
        \\  nearmic fetch [dpdfnet2|dpdfnet8]
        \\  nearmic enhance in.wav out.wav
        \\  nearmic bench [--json]      deterministic engine points table
        \\  nearmic fixture DIR         write the shared far-mic files
        \\  nearmic score NAME CPU_S P99_NS BLOCK RATE AUDIO_SAMPLES far.f32 impulse.f32 [--level]
        \\  nearmic doctor
        \\  nearmic status
        \\  nearmic mode suppress|bypass|mute
        \\  nearmic listen on|off
        \\  nearmic latency low|normal  PipeWire cycle and jitter buffer, live
        \\  nearmic quit
        \\
        \\Config is $HOME/.config/nearmic/config.toml. The default engine is deepfilter.
        \\Turn off the noise suppressor inside Discord or the browser. Two denoisers fight.
        \\listen plays the processed voice to the default speakers. Use headphones.
        \\
    , .{app.version});
}

fn installCmd(allocator: std.mem.Allocator) !void {
    const exe = try std.fs.selfExePathAlloc(allocator);
    defer allocator.free(exe);
    const home = std.posix.getenv("HOME") orelse return error.NoHome;
    install.installUser(allocator, .{
        .home = home,
        .exe_path = exe,
        .start_service = true,
    }) catch |err| switch (err) {
        error.Systemd => {
            std.debug.print("systemd --user is unavailable; running in the foreground\n", .{});
            try app.runDaemon(allocator);
            return;
        },
        else => return err,
    };
    std.debug.print(
        \\NearMic {s} is installed and running.
        \\  microphone:  systemctl --user status nearmic
        \\  console:     http://127.0.0.1:8080/
        \\  check:       nearmic status && wpctl status
        \\Pick "NearMic" as the microphone in Discord / OBS / the browser.
        \\
    , .{app.version});
}

fn liveOrSave(allocator: std.mem.Allocator, command: []const u8, key: []const u8, rendered: []const u8) !void {
    const reply = app.sendCommand(allocator, command) catch |err| switch (err) {
        error.NotRunning => {
            const home = std.posix.getenv("HOME") orelse return error.NoHome;
            const path = try config.configPath(allocator, home);
            defer allocator.free(path);
            try config.patchFile(allocator, path, key, rendered);
            std.debug.print("{s} saved in {s}. NearMic is not running.\n", .{ key, path });
            return;
        },
        else => return err,
    };
    defer allocator.free(reply);
    std.debug.print("{s}", .{reply});
}

fn fetchOne(allocator: std.mem.Allocator, which: u8) !void {
    const path = weights.fetchDpdf(allocator, which) catch |err| {
        const name = if (which == 2) "dpdfnet2" else "dpdfnet8";
        std.debug.print("fetch {s} failed ({s}). QA skips it until the weights are present.\n", .{ name, @errorName(err) });
        return err;
    };
    defer allocator.free(path);
    std.debug.print("weights {s}\n", .{path});
}

fn fetchCmd(allocator: std.mem.Allocator, name: ?[]const u8) !void {
    if (name == null or std.mem.eql(u8, name.?, "dpdfnet8")) try fetchOne(allocator, 8);
    if (name == null or std.mem.eql(u8, name.?, "dpdfnet2")) try fetchOne(allocator, 2);
    if (name) |engine| {
        if (std.mem.eql(u8, engine, "localvqe-v1.2") or std.mem.eql(u8, engine, "localvqe-v1.3")) {
            const avail = engines.availability(engine);
            if (avail.ok) {
                std.debug.print("{s} is already available via dlopen\n", .{engine});
            } else {
                std.debug.print("{s}: {s}\n", .{ engine, avail.reason });
                std.debug.print("Put liblocalvqe.so and the matching gguf in ~/.local/share/nearmic/. GGML is a shared library, so it is not inside this binary. QA skips the engine when either file is missing.\n", .{});
            }
            return;
        }
        if (std.mem.eql(u8, engine, "mossformer2-48k") or std.mem.eql(u8, engine, "frcrn-16k") or std.mem.eql(u8, engine, "mossformer-gan-16k")) {
            std.debug.print("{s}: {s}\nQA skips it.\n", .{ engine, engines.availability(engine).reason });
            return;
        }
        if (!std.mem.eql(u8, engine, "dpdfnet2") and !std.mem.eql(u8, engine, "dpdfnet8")) {
            std.debug.print("fetch knows dpdfnet2 and dpdfnet8\n", .{});
            return error.UnknownEngine;
        }
    }
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len >= 2 and (std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help"))) {
        usage();
        return;
    }
    if (std.mem.eql(u8, args[1], "install") or std.mem.eql(u8, args[1], "setup")) {
        try installCmd(allocator);
        return;
    }
    if (std.mem.eql(u8, args[1], "run")) {
        try app.runDaemon(allocator);
        return;
    }
    if (std.mem.eql(u8, args[1], "engines")) {
        try engines.printList(std.io.getStdOut().writer());
        return;
    }
    if (std.mem.eql(u8, args[1], "qa")) {
        const code = try qa.run(allocator);
        if (code != 0) std.process.exit(code);
        return;
    }
    if (std.mem.eql(u8, args[1], "fetch")) {
        if (args.len > 3) return usage();
        const name = if (args.len == 3) args[2] else null;
        try fetchCmd(allocator, name);
        return;
    }
    if (std.mem.eql(u8, args[1], "engine")) {
        if (args.len != 3) return usage();
        const avail = engines.availability(args[2]);
        const weights_later = std.mem.indexOf(u8, avail.reason, "weights missing") != null;
        if (!avail.ok and !weights_later) {
            std.debug.print("{s}: {s}\n", .{ args[2], avail.reason });
            std.process.exit(1);
        }
        const line = try std.fmt.allocPrint(allocator, "engine {s}", .{args[2]});
        defer allocator.free(line);
        const rendered = try config.quote(allocator, args[2]);
        defer allocator.free(rendered);
        try liveOrSave(allocator, line, "engine", rendered);
        return;
    }
    if (std.mem.eql(u8, args[1], "gain")) {
        if (args.len != 3) return usage();
        const value = std.fmt.parseFloat(f32, args[2]) catch {
            std.debug.print("gain must be a number of dB\n", .{});
            std.process.exit(2);
        };
        if (!std.math.isFinite(value)) {
            std.debug.print("gain must be finite\n", .{});
            std.process.exit(2);
        }
        const line = try std.fmt.allocPrint(allocator, "gain {d}", .{value});
        defer allocator.free(line);
        var buf: [64]u8 = undefined;
        const rendered = std.fmt.bufPrint(&buf, "{d}", .{value}) catch "0";
        try liveOrSave(allocator, line, "gain_db", rendered);
        return;
    }
    if (std.mem.eql(u8, args[1], "source")) {
        if (args.len != 3) return usage();
        const line = try std.fmt.allocPrint(allocator, "source {s}", .{args[2]});
        defer allocator.free(line);
        // "default" is the reserved clear word: the daemon switches to
        // following the system default, and the offline path saves an empty
        // source, not the literal word.
        const rendered = if (std.mem.eql(u8, args[2], "default"))
            try allocator.dupe(u8, "\"\"")
        else
            try config.quote(allocator, args[2]);
        defer allocator.free(rendered);
        try liveOrSave(allocator, line, "source", rendered);
        return;
    }
    if (std.mem.eql(u8, args[1], "enhance")) {
        if (args.len != 4) return usage();
        try app.enhance(allocator, args[2], args[3]);
        return;
    }
    if (std.mem.eql(u8, args[1], "bench")) {
        var json = false;
        var write_path: ?[]const u8 = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--json")) {
                json = true;
            } else if (std.mem.eql(u8, args[i], "--write") and i + 1 < args.len) {
                write_path = args[i + 1];
                i += 1;
            } else {
                std.debug.print("usage: nearmic bench [--json] [--write FILE]\n", .{});
                std.process.exit(2);
            }
        }
        var body = std.ArrayList(u8).init(allocator);
        defer body.deinit();
        try bench.run(allocator, body.writer(), json);
        const stdout = std.io.getStdOut();
        try stdout.writeAll(body.items);
        if (write_path) |path| {
            if (std.fs.path.dirname(path)) |dir| try std.fs.cwd().makePath(dir);
            try std.fs.cwd().writeFile(.{ .sub_path = path, .data = body.items });
        }
        return;
    }
    if (std.mem.eql(u8, args[1], "fixture")) {
        if (args.len != 3) return usage();
        try bench.writeFixture(allocator, args[2]);
        std.debug.print("wrote fixture in {s}\n", .{args[2]});
        return;
    }
    if (std.mem.eql(u8, args[1], "score")) {
        if (args.len != 10 and args.len != 11) return usage();
        const level = args.len == 11 and std.mem.eql(u8, args[10], "--level");
        const cpu_s = try std.fmt.parseFloat(f64, args[3]);
        const p99_ns = try std.fmt.parseInt(u64, args[4], 10);
        const block = try std.fmt.parseInt(usize, args[5], 10);
        const rate = try std.fmt.parseFloat(f64, args[6]);
        const audio_samples = try std.fmt.parseInt(usize, args[7], 10);
        try bench.scoreExternal(allocator, std.io.getStdOut().writer(), args[2], cpu_s, p99_ns, block, rate, audio_samples, level, args[8], args[9]);
        return;
    }
    if (std.mem.eql(u8, args[1], "doctor")) {
        const home = std.posix.getenv("HOME") orelse "/tmp";
        const cfg_path = try config.configPath(allocator, home);
        defer allocator.free(cfg_path);
        std.debug.print("NearMic {s}\nshipped={s}\nconfig={s}\npipewire_library={s}\n", .{
            app.version,
            app.engineName(),
            cfg_path,
            if (app.pipewireLibraryPresent()) "present" else "missing",
        });
        const accel = @import("accel.zig");
        accel.write(std.io.getStdOut().writer(), accel.probe()) catch {};
        const reply = app.sendCommand(allocator, "status") catch |err| switch (err) {
            error.NotRunning => {
                std.debug.print("daemon=not running\n", .{});
                return;
            },
            else => return err,
        };
        defer allocator.free(reply);
        std.debug.print("daemon=running\n{s}", .{reply});
        return;
    }
    if (std.mem.eql(u8, args[1], "status") or std.mem.eql(u8, args[1], "quit")) {
        const reply = app.sendCommand(allocator, args[1]) catch |err| switch (err) {
            error.NotRunning => {
                std.debug.print("NearMic is not running\n", .{});
                std.process.exit(1);
            },
            else => return err,
        };
        defer allocator.free(reply);
        std.debug.print("{s}", .{reply});
        return;
    }
    if (std.mem.eql(u8, args[1], "mode") or std.mem.eql(u8, args[1], "listen") or std.mem.eql(u8, args[1], "latency")) {
        if (args.len != 3) return usage();
        const line = try std.fmt.allocPrint(allocator, "{s} {s}", .{ args[1], args[2] });
        defer allocator.free(line);
        if (std.mem.eql(u8, args[1], "listen")) {
            const rendered = if (std.mem.eql(u8, args[2], "on")) "true" else "false";
            try liveOrSave(allocator, line, "listen", rendered);
        } else {
            // mode and latency are quoted words in config.toml.
            const quoted = try config.quote(allocator, args[2]);
            defer allocator.free(quoted);
            try liveOrSave(allocator, line, args[1], quoted);
        }
        return;
    }
    usage();
    std.process.exit(2);
}
