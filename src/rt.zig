const std = @import("std");
const builtin = @import("builtin");

/// Realtime scheduling for the DSP threads.
///
/// PipeWire's data loop runs at a realtime priority around 20. The NearMic
/// worker sits one step below it (10), so the graph callback always preempts
/// the DSP and the DSP still beats every SCHED_OTHER task. Without an
/// RLIMIT_RTPRIO the kernel returns EPERM and this is a no-op, so NearMic
/// keeps working under a stock user unit.
pub const worker_priority: i32 = 10;

/// Why realtime scheduling was not granted.
pub const Failure = union(enum) {
    errno: std.os.linux.E,
    /// RLIMIT_RTTIME is 0. The kernel kills the whole process, with SIGKILL
    /// and no journal line, as soon as a realtime thread is caught running.
    rttime_zero,
};

pub fn promote(priority: i32) ?Failure {
    if (builtin.os.tag != .linux) return null;
    // PipeWire lowers RLIMIT_RTTIME to 0 in every client while RTKit is
    // running, so check before asking for a realtime policy.
    const unlimited = std.posix.rlimit{ .cur = std.math.maxInt(std.posix.rlim_t), .max = std.math.maxInt(std.posix.rlim_t) };
    const limit = std.posix.getrlimit(.RTTIME) catch unlimited;
    if (limit.cur == 0 or limit.max == 0) return .rttime_zero;
    const param = std.os.linux.sched_param{ .priority = priority };
    const policy = std.os.linux.SCHED{ .mode = .FIFO };
    const rc = std.os.linux.sched_setscheduler(0, policy, &param);
    const err = std.os.linux.E.init(rc);
    return if (err == .SUCCESS) null else .{ .errno = err };
}

/// Raise the calling thread's scheduling priority within CFS when SCHED_FIFO
/// is unavailable (e.g. sessions granting RLIMIT_NICE like @gamemode -10).
/// Returns the nice value applied, or null if the kernel refused.
pub fn lowerNice() ?i32 {
    if (builtin.os.tag != .linux) return null;
    const targets = [_]i32{ -10, -5, -1 };
    for (targets) |prio| {
        const rc = std.os.linux.syscall3(.setpriority, 0, 0, @as(usize, @bitCast(@as(isize, prio))));
        if (std.os.linux.E.init(rc) == .SUCCESS) return prio;
    }
    return null;
}
