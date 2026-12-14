//! Ending programs, and restarting or switching off the machine. Root only.

const std = @import("std");
const sys = @import("sys.zig");

pub const Action = enum(u32) { restart = 0x0123_4567, off = 0x4321_FEDC };

fn sleep(ms: usize) void {
    const ts = [2]usize{ ms / 1000, ms % 1000 * 1_000_000 };
    _ = sys.syscall2(sys.nr.nanosleep, @intFromPtr(&ts), 0);
}

pub const SIGHUP = 1;
pub const SIGKILL = 9;
pub const SIGTERM = 15;

/// Asks every program to end, gives them a moment, ends the rest, and then restarts the machine
/// or switches it off. Returns only if it can't (not root).
pub fn now(action: Action) void {
    if (sys.syscall0(107) != 0) return; // geteuid
    const everyone: usize = @bitCast(@as(isize, -1));
    _ = sys.syscall2(sys.nr.kill, everyone, SIGTERM);
    sleep(700);
    _ = sys.syscall2(sys.nr.kill, everyone, SIGKILL);
    sleep(150);
    _ = sys.syscall0(162); // sync
    _ = sys.syscall3(169, 0xfee1_dead, 672274793, @intFromEnum(action));
}

/// Sends `sig` to every descendant of `top`. How many there were.
pub fn signalBelow(top: u32, sig: usize) usize {
    const Proc = struct { pid: u32, ppid: u32, below: bool = false };
    var procs: [512]Proc = undefined;
    var n: usize = 0;
    const dir: i32 = switch (sys.open("/proc", sys.O_RDONLY | sys.O_DIRECTORY, 0)) {
        .ok => |fd| @intCast(fd),
        .err => return 0,
    };
    defer sys.close(dir);
    var dents: [4096]u8 align(8) = undefined;
    while (true) {
        const got = switch (sys.check(sys.syscall3(sys.nr.getdents64, @bitCast(@as(isize, dir)), @intFromPtr(&dents), dents.len))) {
            .ok => |k| k,
            .err => break,
        };
        if (got == 0) break;
        var at: usize = 0;
        while (at < got) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            at += reclen;
            const pid = std.fmt.parseInt(u32, name, 10) catch continue;
            if (n == procs.len) break;
            procs[n] = .{ .pid = pid, .ppid = parentOf(pid) orelse continue };
            n += 1;
        }
    }
    // Mark what's below, a generation at a time, until no more turn up.
    var more = true;
    while (more) {
        more = false;
        for (procs[0..n]) |*p| {
            if (p.below) continue;
            p.below = p.ppid == top or for (procs[0..n]) |q| {
                if (q.below and q.pid == p.ppid) break true;
            } else false;
            more = more or p.below;
        }
    }
    var count: usize = 0;
    for (procs[0..n]) |p| {
        if (!p.below) continue;
        count += 1;
        _ = sys.syscall2(sys.nr.kill, p.pid, sig);
    }
    return count;
}

/// A process's parent, from /proc/PID/stat: "PID (NAME) STATE PPID ...".
fn parentOf(pid: u32) ?u32 {
    var path: [32]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/stat", .{pid}, 0) catch return null;
    const fd: i32 = switch (sys.open(p, sys.O_RDONLY, 0)) {
        .ok => |f| @intCast(f),
        .err => return null,
    };
    defer sys.close(fd);
    var buf: [512]u8 = undefined;
    const text = switch (sys.read(fd, &buf)) {
        .ok => |k| buf[0..k],
        .err => return null,
    };
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    _ = fields.next(); // the state
    return std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch null;
}

/// Ends every descendant of this process (which must adopt orphans: see adoptOrphans), and waits
/// until they're gone: a word first, then no more asking.
pub fn endChildren() void {
    const me: u32 = @intCast(sys.syscall0(sys.nr.getpid));
    var round: usize = 0;
    while (round < 100) : (round += 1) {
        if (signalBelow(me, if (round == 0) SIGTERM else if (round < 10) 0 else SIGKILL) == 0) return;
        sleep(50);
        while (reap() != null) {}
    }
}

/// Collects one child that has ended, if any has: its pid.
pub fn reap() ?u32 {
    return switch (sys.check(sys.syscall4(sys.nr.wait4, @bitCast(@as(isize, -1)), 0, 1, 0))) { // WNOHANG
        .ok => |pid| if (pid == 0) null else @intCast(pid),
        .err => null,
    };
}

/// From now on this process is the parent of what its descendants leave behind.
pub fn adoptOrphans() void {
    _ = sys.syscall2(157, 36, 1); // prctl(PR_SET_CHILD_SUBREAPER)
}
