const std = @import("std");
const builtin = @import("builtin");
const dsp = @import("dsp.zig");

/// Generic CPU capability probe. The desktop engine chain is plain CPU SIMD;
/// there is no accelerator device to detect.
pub const Probe = struct {
    simd: []const u8,
    cpu_model: []const u8,
};

pub fn probe() Probe {
    return .{
        .simd = dsp.compiledSimd(),
        .cpu_model = dsp.cpuModelName(),
    };
}

pub fn write(writer: anytype, item: Probe) !void {
    try writer.print("simd={s} cpu_model={s}\n", .{ item.simd, item.cpu_model });
}

test "accel probe reports the compiled simd width" {
    const item = probe();
    try std.testing.expect(item.simd.len != 0);
    try std.testing.expect(item.cpu_model.len != 0);
    try std.testing.expect(builtin.cpu.arch == .x86_64);
}
