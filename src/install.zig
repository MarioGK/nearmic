const std = @import("std");
const assets = @import("nearmic_assets");
const config = @import("config.zig");

pub const Options = struct {
    home: []const u8,
    exe_path: []const u8,
    start_service: bool,
};

pub fn binPath(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/.local/bin/nearmic", .{home});
}

pub fn unitPath(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/.config/systemd/user/nearmic.service", .{home});
}

pub fn dashUnitPath(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/.config/systemd/user/nearmic-dash.service", .{home});
}

pub fn dashPath(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/.local/share/nearmic/dash", .{home});
}

pub fn desktopPath(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/.local/share/applications/nearmic.desktop", .{home});
}

pub fn desktopText(allocator: std.mem.Allocator, exe: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\[Desktop Entry]
        \\Type=Application
        \\Name=NearMic
        \\Comment=Virtual microphone
        \\Exec={s}
        \\Terminal=false
        \\Categories=Audio;
        \\
    , .{exe});
}

fn sameFile(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var ba: [std.fs.max_path_bytes]u8 = undefined;
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const ra = std.fs.cwd().realpath(a, &ba) catch return false;
    const rb = std.fs.cwd().realpath(b, &bb) catch return false;
    return std.mem.eql(u8, ra, rb);
}

fn writeFresh(path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| try std.fs.cwd().makePath(dir);
    const file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    try file.writeAll(data);
}

fn writeFreshMode(path: []const u8, data: []const u8, mode: std.fs.File.Mode) !void {
    try writeFresh(path, data);
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    try file.chmod(mode);
}

/// node.name of the current default source, so a fresh config can pin the
/// real microphone instead of racing PipeWire on the next start. Returns null
/// when wpctl is missing, fails, or the default is NearMic itself.
fn defaultSourceNode(allocator: std.mem.Allocator) ?[]u8 {
    const res = std.process.Child.run(.{
        .allocator = allocator,
        .argv = &.{ "wpctl", "inspect", "@DEFAULT-SOURCE@" },
    }) catch return null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    const text = res.stdout;
    const marker = "node.name = \"";
    const at = std.mem.indexOf(u8, text, marker) orelse return null;
    const rest = text[at + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    const name = rest[0..end];
    if (name.len == 0 or std.mem.eql(u8, name, "nearmic")) return null;
    return allocator.dupe(u8, name) catch null;
}

fn seedConfigText(allocator: std.mem.Allocator, template: []const u8) ![]u8 {
    const node = defaultSourceNode(allocator);
    defer if (node) |n| allocator.free(n);
    if (node == null) return allocator.dupe(u8, template);
    const rendered = std.fmt.allocPrint(allocator, "source = \"{s}\"", .{node.?}) catch
        return allocator.dupe(u8, template);
    defer allocator.free(rendered);
    return std.mem.replaceOwned(u8, allocator, template, "source = \"\"", rendered);
}

pub fn installUser(allocator: std.mem.Allocator, opts: Options) !void {
    const dest = try binPath(allocator, opts.home);
    defer allocator.free(dest);
    if (std.fs.path.dirname(dest)) |dir| try std.fs.cwd().makePath(dir);
    if (!sameFile(opts.exe_path, dest)) {
        const tmp = try std.fmt.allocPrint(allocator, "{s}.new", .{dest});
        defer allocator.free(tmp);
        try std.fs.copyFileAbsolute(opts.exe_path, tmp, .{});
        try std.posix.rename(tmp, dest);
        const file = try std.fs.cwd().openFile(dest, .{});
        defer file.close();
        try file.chmod(0o755);
    }

    // The full desktop units (Restart=always, LimitRTPRIO, %h ExecStart),
    // byte-identical to systemd/*.service in the repository.
    const unit = try unitPath(allocator, opts.home);
    defer allocator.free(unit);
    try writeFresh(unit, assets.unit_nearmic);
    const dash_unit = try dashUnitPath(allocator, opts.home);
    defer allocator.free(dash_unit);
    try writeFresh(dash_unit, assets.unit_nearmic_dash);

    // Dashboard, compiled into this binary: no repository needed to install.
    const dash_dir = try dashPath(allocator, opts.home);
    defer allocator.free(dash_dir);
    const dash_py = try std.fmt.allocPrint(allocator, "{s}/nearmic-dash.py", .{dash_dir});
    defer allocator.free(dash_py);
    try writeFreshMode(dash_py, assets.dash_nearmic_dash_py, 0o755);
    const dash_html = try std.fmt.allocPrint(allocator, "{s}/index.html", .{dash_dir});
    defer allocator.free(dash_html);
    try writeFresh(dash_html, assets.dash_index_html);

    const desktop = try desktopPath(allocator, opts.home);
    defer allocator.free(desktop);
    const desktop_body = try desktopText(allocator, dest);
    defer allocator.free(desktop_body);
    try writeFresh(desktop, desktop_body);

    const cfg = try config.configPath(allocator, opts.home);
    defer allocator.free(cfg);
    if (std.fs.path.dirname(cfg)) |dir| try std.fs.cwd().makePath(dir);
    if (std.fs.cwd().openFile(cfg, .{})) |file| {
        file.close();
    } else |err| switch (err) {
        error.FileNotFound => {
            const seeded = try seedConfigText(allocator, assets.config_template);
            defer allocator.free(seeded);
            try writeFresh(cfg, seeded);
        },
        else => return err,
    }

    if (!opts.start_service) return;
    try systemctl(allocator, &.{ "systemctl", "--user", "daemon-reload" });
    try systemctl(allocator, &.{ "systemctl", "--user", "enable", "--now", "nearmic.service", "nearmic-dash.service" });
}

fn systemctl(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    const res = std.process.Child.run(.{ .allocator = allocator, .argv = argv }) catch return error.Systemd;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    switch (res.term) {
        .Exited => |code| if (code != 0) {
            if (res.stderr.len != 0) std.debug.print("{s}\n", .{res.stderr});
            return error.Systemd;
        },
        else => return error.Systemd,
    }
}

test "installer writes the full desktop stack and never reseeds config" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &buf);
    const exe = try std.fmt.allocPrint(std.testing.allocator, "{s}/nearmic-src", .{root});
    defer std.testing.allocator.free(exe);
    try writeFresh(exe, "near-mic-binary");

    try installUser(std.testing.allocator, .{ .home = root, .exe_path = exe, .start_service = false });

    const dest = try binPath(std.testing.allocator, root);
    defer std.testing.allocator.free(dest);
    const copied = try std.fs.cwd().readFileAlloc(std.testing.allocator, dest, 64);
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings("near-mic-binary", copied);

    const unit = try unitPath(std.testing.allocator, root);
    defer std.testing.allocator.free(unit);
    const unit_body = try std.fs.cwd().readFileAlloc(std.testing.allocator, unit, 8192);
    defer std.testing.allocator.free(unit_body);
    try std.testing.expectEqualStrings(assets.unit_nearmic, unit_body);
    try std.testing.expect(std.mem.indexOf(u8, unit_body, "Restart=always") != null);
    try std.testing.expect(std.mem.indexOf(u8, unit_body, "LimitRTPRIO=95") != null);
    try std.testing.expect(std.mem.indexOf(u8, unit_body, "WantedBy=default.target") != null);

    const dash_unit = try dashUnitPath(std.testing.allocator, root);
    defer std.testing.allocator.free(dash_unit);
    const dash_unit_body = try std.fs.cwd().readFileAlloc(std.testing.allocator, dash_unit, 8192);
    defer std.testing.allocator.free(dash_unit_body);
    try std.testing.expectEqualStrings(assets.unit_nearmic_dash, dash_unit_body);

    const dash_dir = try dashPath(std.testing.allocator, root);
    defer std.testing.allocator.free(dash_dir);
    const dash_html = try std.fmt.allocPrint(std.testing.allocator, "{s}/index.html", .{dash_dir});
    defer std.testing.allocator.free(dash_html);
    const dash_html_body = try std.fs.cwd().readFileAlloc(std.testing.allocator, dash_html, 1 << 20);
    defer std.testing.allocator.free(dash_html_body);
    try std.testing.expect(std.mem.indexOf(u8, dash_html_body, "<!doctype html>") != null);

    const cfg = try config.configPath(std.testing.allocator, root);
    defer std.testing.allocator.free(cfg);
    try std.testing.expect(std.mem.endsWith(u8, cfg, "/.config/nearmic/config.toml"));
    const cfg_body = try std.fs.cwd().readFileAlloc(std.testing.allocator, cfg, 16384);
    defer std.testing.allocator.free(cfg_body);
    try std.testing.expect(std.mem.indexOf(u8, cfg_body, "engine = \"deepfilter\"") != null);

    try std.fs.cwd().writeFile(.{ .sub_path = cfg, .data = "engine = \"leveler\"\n# mine\n" });
    try writeFresh(dest, "STAY");
    try installUser(std.testing.allocator, .{ .home = root, .exe_path = dest, .start_service = false });
    const stayed = try std.fs.cwd().readFileAlloc(std.testing.allocator, dest, 64);
    defer std.testing.allocator.free(stayed);
    try std.testing.expectEqualStrings("STAY", stayed);
    const cfg_again = try std.fs.cwd().readFileAlloc(std.testing.allocator, cfg, 8192);
    defer std.testing.allocator.free(cfg_again);
    try std.testing.expectEqualStrings("engine = \"leveler\"\n# mine\n", cfg_again);
}
