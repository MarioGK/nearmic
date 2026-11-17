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

pub fn promote(priority: i32) ?std.os.linux.E {
    if (builtin.os.tag != .linux) return null;
    const param = std.os.linux.sched_param{ .priority = priority };
    const policy = std.os.linux.SCHED{ .mode = .FIFO };
    const rc = std.os.linux.sched_setscheduler(0, policy, &param);
    const err = std.os.linux.E.init(rc);
    return if (err == .SUCCESS) null else err;
}
