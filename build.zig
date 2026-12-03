const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const shipped = b.option([]const u8, "engine", "Shipped default engine. The runtime engine comes from config.toml") orelse "deepfilter";
    const bundle = b.option(bool, "bundle", "Statically link RNNoise and DeepFilterNet") orelse false;

    // `nearmic install` is self-contained: the dashboard, the config template
    // and both user units are compiled into the binary, so a single copy of it
    // can install the whole desktop stack without the repository.
    const assets = b.addWriteFiles();
    _ = assets.addCopyFile(b.path("dash/index.html"), "index.html");
    _ = assets.addCopyFile(b.path("dash/nearmic-dash.py"), "nearmic-dash.py");
    _ = assets.addCopyFile(b.path("config/nearmic-config.toml"), "nearmic-config.toml");
    _ = assets.addCopyFile(b.path("systemd/nearmic.service"), "nearmic.service");
    _ = assets.addCopyFile(b.path("systemd/nearmic-dash.service"), "nearmic-dash.service");
    _ = assets.add("assets.zig",
        \\pub const dash_index_html = @embedFile("index.html");
        \\pub const dash_nearmic_dash_py = @embedFile("nearmic-dash.py");
        \\pub const config_template = @embedFile("nearmic-config.toml");
        \\pub const unit_nearmic = @embedFile("nearmic.service");
        \\pub const unit_nearmic_dash = @embedFile("nearmic-dash.service");
        \\
    );
    const assets_mod = b.createModule(.{
        .root_source_file = assets.getDirectory().path(b, "assets.zig"),
    });

    const libs = if (bundle) findBundle(b) else Bundle{};
    const exe = addExe(b, target, optimize, "nearmic", shipped, libs);
    exe.root_module.addImport("nearmic_assets", assets_mod);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run NearMic").dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_source_file = b.path("src/test_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    tests.root_module.addImport("nearmic_assets", assets_mod);
    linkRuntime(b, tests, shipped, libs);
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    // The helper exe keeps the historical nearmic-bakeoff name (bench/EXTERNAL.md
    // references it); it now runs the deterministic bench in table mode.
    const bake = addExe(b, target, optimize, "nearmic-bakeoff", shipped, libs);
    bake.root_module.addImport("nearmic_assets", assets_mod);
    const bake_run = b.addRunArtifact(bake);
    bake_run.addArgs(&.{ "bench", "--write", "bench/RESULTS.md" });
    bake_run.setCwd(.{ .cwd_relative = b.build_root.path orelse "." });
    b.step("bench", "Run nearmic bench and write bench/RESULTS.md").dependOn(&bake_run.step);

    const ldd = b.addSystemCommand(&.{ "sh", "-c", "ldd zig-out/bin/nearmic | awk 'NR>0 {print}'" });
    ldd.step.dependOn(b.getInstallStep());
    b.step("ldd", "Show dynamic libraries of the release binary").dependOn(&ldd.step);
}

const Bundle = struct {
    rnnoise_a: ?[]const u8 = null,
    rnnoise_inc: ?[]const u8 = null,
    dpdf_a: ?[]const u8 = null,
    dpdf_inc: ?[]const u8 = null,
    fftw_a: ?[]const u8 = null,
    cpuinfo_o: ?[]const u8 = null,
    deepfilter_a: ?[]const u8 = null,
    reuse_a: ?[]const u8 = null,
    fastenhancer_a: ?[]const u8 = null,
    fastenhancer_inc: ?[]const u8 = null,
    fastenhancer_weights: ?[]const u8 = null,
};

fn fileExists(path: []const u8) bool {
    std.fs.accessAbsolute(path, .{}) catch return false;
    return true;
}

fn firstExisting(paths: []const []const u8) ?[]const u8 {
    for (paths) |path| {
        std.fs.accessAbsolute(path, .{}) catch {
            std.fs.cwd().access(path, .{}) catch continue;
            return path;
        };
        return path;
    }
    return null;
}

fn findBundle(b: *std.Build) Bundle {
    const rnnoise_a = firstExisting(&.{
        b.pathFromRoot("third_party/rnnoise/librnnoise.a"),
        "/tmp/librnnoise.a",
    });
    const rnnoise_inc = firstExisting(&.{
        b.pathFromRoot("third_party/rnnoise/include"),
        "/tmp/rnnoise/include",
    });
    const dpdf_a = firstExisting(&.{
        b.pathFromRoot("third_party/dpdfnet/libdpdfnet.a"),
        "/tmp/dpdf-build/libdpdfnet.a",
    });
    const dpdf_inc = firstExisting(&.{
        b.pathFromRoot("third_party/dpdfnet/include"),
        "/tmp/hushmic/crates/hushmic-denoiser/native/include",
    });
    const fftw_a = firstExisting(&.{
        b.pathFromRoot("third_party/fftw/libfftw3f.a"),
        "/usr/lib/x86_64-linux-gnu/libfftw3f.a",
        "/usr/lib/libfftw3f.a",
    });
    const deepfilter_a = firstExisting(&.{
        b.pathFromRoot("third_party/deepfilter/libdf.a"),
    });
    const reuse_a = firstExisting(&.{
        b.pathFromRoot("third_party/reuse/libreuse.a"),
    });
    const fastenhancer_a = firstExisting(&.{
        b.pathFromRoot("third_party/fastenhancer/libfe.a"),
    });
    const fastenhancer_inc = firstExisting(&.{
        b.pathFromRoot("third_party/fastenhancer/include"),
    });
    const fastenhancer_weights = firstExisting(&.{
        b.pathFromRoot("third_party/fastenhancer/fe.q8"),
    });
    // Any one neural backend is enough for a bundle.
    if (rnnoise_a == null and dpdf_a == null and deepfilter_a == null and reuse_a == null and fastenhancer_a == null) {
        std.debug.print(
            \\-Dbundle=true found no staged engine (RNNoise, DeepFilterNet, DPDFNet, faster-enhancer.c).
            \\Looked in third_party/ and /tmp. Run scripts/bundle.sh first.
            \\
        , .{});
        std.process.exit(1);
    }
    if (fastenhancer_a != null and (fastenhancer_inc == null or fastenhancer_weights == null)) {
        std.debug.print("-Dbundle=true: libfe.a found without include/fe.h or fe.q8; run scripts/build-fastenhancer.sh\n", .{});
        std.process.exit(1);
    }
    if (rnnoise_a != null and rnnoise_inc == null) {
        std.debug.print("-Dbundle=true: librnnoise.a found without include/rnnoise.h\n", .{});
        std.process.exit(1);
    }
    if (dpdf_a != null and (dpdf_inc == null or fftw_a == null)) {
        std.debug.print("-Dbundle=true: libdpdfnet.a found without its header or libfftw3f.a\n", .{});
        std.process.exit(1);
    }
    return .{
        .rnnoise_a = rnnoise_a,
        .rnnoise_inc = rnnoise_inc,
        .dpdf_a = dpdf_a,
        .dpdf_inc = dpdf_inc,
        .fftw_a = fftw_a,
        .cpuinfo_o = if (dpdf_a != null) ensureCpuinfo(b) else null,
        .deepfilter_a = deepfilter_a,
        .reuse_a = reuse_a,
        .fastenhancer_a = fastenhancer_a,
        .fastenhancer_inc = fastenhancer_inc,
        .fastenhancer_weights = fastenhancer_weights,
    };
}

fn ensureCpuinfo(b: *std.Build) []const u8 {
    const cached = firstExisting(&.{
        b.pathFromRoot("third_party/dpdfnet/cpuinfo.o"),
    });
    if (cached) |path| return path;
    const dest = std.fs.path.join(b.allocator, &.{ b.cache_root.path orelse ".", "nearmic-cpuinfo.o" }) catch @panic("oom");
    const script = std.fmt.allocPrint(b.allocator,
        \\set -eu
        \\src=$(gcc -print-file-name=libgcc.a)
        \\tmp=$(mktemp -d)
        \\(cd "$tmp" && ar x "$src" cpuinfo.o)
        \\mv "$tmp/cpuinfo.o" "{s}"
        \\rm -rf "$tmp"
    , .{dest}) catch @panic("oom");
    const result = std.process.Child.run(.{
        .allocator = b.allocator,
        .argv = &.{ "sh", "-c", script },
    }) catch {
        std.debug.print("failed to extract cpuinfo.o from libgcc.a (gcc and ar are required for -Dbundle)\n", .{});
        std.process.exit(1);
    };
    if (result.stderr.len != 0) std.debug.print("{s}\n", .{result.stderr});
    switch (result.term) {
        .Exited => |code| if (code != 0) {
            std.debug.print("cpuinfo extract failed\n", .{});
            std.process.exit(1);
        },
        else => std.process.exit(1),
    }
    return dest;
}

fn addExe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    shipped: []const u8,
    bundle: Bundle,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    linkRuntime(b, exe, shipped, bundle);
    return exe;
}

fn linkRuntime(
    b: *std.Build,
    step: *std.Build.Step.Compile,
    shipped: []const u8,
    bundle: Bundle,
) void {
    const target = step.root_module.resolved_target orelse @panic("missing target");
    const host_speex = target.result.cpu.arch == .x86_64 and fileExists("/usr/lib/x86_64-linux-gnu/libspeexdsp.a");
    const opts = b.addOptions();
    opts.addOption([]const u8, "shipped", shipped);
    opts.addOption(bool, "with_speex", host_speex);
    opts.addOption(bool, "with_rnnoise", bundle.rnnoise_a != null);
    opts.addOption(bool, "with_dpdfnet", bundle.dpdf_a != null);
    opts.addOption(bool, "with_deepfilter", bundle.deepfilter_a != null);
    opts.addOption(bool, "with_reuse", bundle.reuse_a != null);
    opts.addOption(bool, "with_fastenhancer", bundle.fastenhancer_a != null);
    step.root_module.addOptions("build_options", opts);
    // The FastEnhancer weights travel inside the binary, like the DeepFilterNet3
    // model inside libdf.a. Without a staged fe.q8 the module is an empty slice.
    const fe_files = b.addWriteFiles();
    const fe_root = if (bundle.fastenhancer_weights) |weights| blk: {
        _ = fe_files.addCopyFile(.{ .cwd_relative = weights }, "fe.q8");
        break :blk fe_files.add("fastenhancer_weights.zig", "pub const data: []const u8 = @embedFile(\"fe.q8\");\n");
    } else fe_files.add("fastenhancer_weights.zig", "pub const data: []const u8 = \"\";\n");
    step.root_module.addAnonymousImport("fastenhancer_weights", .{ .root_source_file = fe_root });
    step.linkLibC();
    if (target.result.abi != .musl) {
        step.linkSystemLibrary("m");
        step.linkSystemLibrary("dl");
    }
    step.addIncludePath(.{ .cwd_relative = "/usr/include/pipewire-0.3" });
    step.addIncludePath(.{ .cwd_relative = "/usr/include/spa-0.2" });
    step.addCSourceFile(.{
        .file = b.path("src/c/pw_glue.c"),
        .flags = &.{ "-std=c11", "-D_GNU_SOURCE", "-Wall" },
    });
    if (host_speex) {
        step.addCSourceFile(.{
            .file = b.path("src/c/speex_eng.c"),
            .flags = &.{"-std=c11"},
        });
        step.addObjectFile(.{ .cwd_relative = "/usr/lib/x86_64-linux-gnu/libspeexdsp.a" });
    }
    if (bundle.rnnoise_a) |lib| {
        step.addIncludePath(.{ .cwd_relative = bundle.rnnoise_inc.? });
        step.addCSourceFile(.{
            .file = b.path("src/c/rnnoise_eng.c"),
            .flags = &.{"-std=c11"},
        });
        step.addObjectFile(.{ .cwd_relative = lib });
    }
    if (bundle.deepfilter_a) |lib| {
        // Rust staticlib (DeepFilterNet3 + tract): needs pthread, dl, m and
        // the unwinder from libgcc_s, all present in Debian's glibc.
        step.addObjectFile(.{ .cwd_relative = lib });
        step.linkSystemLibrary("pthread");
        step.linkSystemLibrary("gcc_s");
    }
    if (bundle.reuse_a) |lib| {
        // Localized Rust staticlib (NVIDIA Real-time RE-USE Mamba, 24 kHz + FIR resampler).
        step.addObjectFile(.{ .cwd_relative = lib });
        step.linkSystemLibrary("pthread");
        step.linkSystemLibrary("gcc_s");
    }
    if (bundle.fastenhancer_a) |lib| {
        step.addIncludePath(.{ .cwd_relative = bundle.fastenhancer_inc.? });
        step.addCSourceFile(.{
            .file = b.path("src/c/fe_eng.c"),
            .flags = &.{"-std=c11"},
        });
        step.addObjectFile(.{ .cwd_relative = lib });
    }
    if (bundle.dpdf_a) |lib| {
        step.addIncludePath(.{ .cwd_relative = bundle.dpdf_inc.? });
        step.addIncludePath(.{ .cwd_relative = "/usr/include" });
        step.addCSourceFile(.{
            .file = b.path("src/c/dpdf_eng.c"),
            .flags = &.{ "-std=c11", "-D_GNU_SOURCE" },
        });
        step.addObjectFile(.{ .cwd_relative = lib });
        step.addObjectFile(.{ .cwd_relative = bundle.fftw_a.? });
        step.addObjectFile(.{ .cwd_relative = bundle.cpuinfo_o.? });
    }
}
