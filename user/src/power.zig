//! Restarting and switching off the computer, from the command line. One program, two names:
//!
//!     reboot        restart
//!     poweroff      switch off (shutdown is the same)
//!
//! Only root can. In the desktop it's in the menu at the right of the panel.

const std = @import("std");
const rt = @import("lib/rt.zig");
const power = @import("lib/power.zig");
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

pub fn main(args: rt.Args) u8 {
    const me = args.get(0) orelse "poweroff";
    const name = me[if (std.mem.lastIndexOfScalar(u8, me, '/')) |i| i + 1 else 0..];
    const restart = std.mem.eql(u8, name, "reboot") or (args.get(1) != null and std.mem.eql(u8, args.get(1).?, "-r"));
    if (rt.sys.syscall0(rt.sys.nr.geteuid) != 0) {
        rt.err.print("{s}: only root can do that\n", .{name});
        return 1;
    }
    // Programs are about to be told to end, the terminal this runs in among them.
    for ([_]usize{ power.SIGHUP, power.SIGTERM }) |sig| {
        const ignore = [4]usize{ 1, 0, 0, 0 }; // SIG_IGN
        _ = rt.sys.syscall4(rt.sys.nr.rt_sigaction, sig, @intFromPtr(&ignore), 0, 8);
    }
    rt.out.write(if (restart) "Restarting.\n" else "Shutting down.\n");
    power.now(if (restart) .restart else .off);
    rt.err.print("{s}: the computer didn't\n", .{name});
    return 1;
}
