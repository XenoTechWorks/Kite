//! init: the first program the kernel starts (pid 1). Like Linux's init + getty, it shows the welcome
//! text, starts a shell on the terminal, starts a new one when it exits, and collects orphaned
//! processes so they don't linger as zombies. When root has a password, the terminal asks who you
//! are first (login). It also starts the login screen (greeter.zig), which starts Lumen, the
//! desktop, for whoever logs in, unless the kernel command line says `text` or Settings says not to
//! (`autostart=no` in /root/.config/lumen.conf). Each step it reports like the kernel does:
//! "[  OK  ] Started ...". Before all that, it puts back the accounts kept on the disk
//! (lib/accounts.zig) and links in what Software installed (lib/software.zig).

const std = @import("std");
const rt = @import("lib/rt.zig");
const software = @import("lib/software.zig");
const accounts = @import("lib/accounts.zig");
const lumenconf = @import("lib/lumenconf.zig");
const file = @import("lib/file.zig");
const systembus = @import("lib/systembus.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const shell = "/bin/fresh";
const greeter = "/bin/greeter";

const env = [_:null]?[*:0]const u8{
    rt.library_path,
    "PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/games",
    "HOME=/root",
    "USER=root",
    "LOGNAME=root",
    "SHELL=/bin/fresh",
    "TERM=linux",
    "LANG=C.UTF-8",
    null,
};

fn report(ok: bool, comptime fmt: []const u8, args: anytype) void {
    rt.out.write(if (ok) "[\x1b[1;32m  OK  \x1b[0m] " else "[\x1b[1;33m WARN \x1b[0m] ");
    rt.out.print(fmt ++ "\n", args);
}

/// A small file's contents (into buf), or "" if it can't be read.
fn readSmall(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd: i32 = switch (sys.open(path, sys.O_RDONLY, 0)) {
        .ok => |fd| @intCast(fd),
        .err => return "",
    };
    defer sys.close(fd);
    return switch (sys.read(fd, buf)) {
        .ok => |n| buf[0..n],
        .err => "",
    };
}

/// Why not to start the login screen, or null to start it.
fn whyNoDesktop() ?[]const u8 {
    var cmd_buf: [512]u8 = undefined;
    var words = std.mem.tokenizeAny(u8, readSmall("/proc/cmdline", &cmd_buf), " \n");
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, "text")) return "\"text\" is on the kernel command line";
    }
    lumenconf.loadFrom("/root");
    if (!lumenconf.autostart) return "it's switched off in Settings";
    return null;
}

/// The login screen's pid, while it's running, and how often it has been started.
var greeter_pid: usize = 0;
var greeter_starts: usize = 0;

/// Starts the login screen (it doesn't take the terminal; the shell keeps it underneath).
fn startGreeter() void {
    greeter_pid = 0;
    if (whyNoDesktop()) |why| {
        report(true, "Not starting the login screen and Lumen, the desktop: {s}", .{why});
        return;
    }
    var st: sys.Stat = undefined;
    if (sys.stat(greeter, &st) != .ok) {
        report(false, "The login screen isn't installed", .{});
        return;
    }
    const pid = sys.syscall0(sys.nr.fork);
    if (pid == 0) {
        _ = sys.syscall0(112); // setsid
        const argv = [_:null]?[*:0]const u8{ greeter, null };
        _ = sys.syscall3(sys.nr.chdir, @intFromPtr("/root"), 0, 0);
        _ = sys.syscall3(sys.nr.execve, @intFromPtr(greeter), @intFromPtr(&argv), @intFromPtr(&env));
        sys.exit(127);
    }
    greeter_pid = pid;
    greeter_starts += 1;
    report(true, "Started the login screen (pid {d})", .{pid});
}

/// D-Bus's system bus, when Software's "dbus" package is installed (lib/systembus.zig).
fn startSystemBus() void {
    switch (systembus.start()) {
        .started => |pid| report(true, "Started D-Bus's system bus (pid {d})", .{pid}),
        .failed => report(false, "Couldn't start D-Bus's system bus", .{}),
        .running, .unavailable => {},
    }
}

fn showFile(path: [*:0]const u8) void {
    switch (sys.open(path, sys.O_RDONLY, 0)) {
        .ok => |fd| {
            var buf: [4096]u8 = undefined;
            while (true) switch (sys.read(@intCast(fd), &buf)) {
                .ok => |n| {
                    if (n == 0) break;
                    rt.writeAll(1, buf[0..n]);
                },
                .err => break,
            };
            sys.close(@intCast(fd));
        },
        .err => {},
    }
}

fn startShell() usize {
    const pid = sys.syscall0(sys.nr.fork);
    if (pid == 0) {
        const open = [_:null]?[*:0]const u8{ "-fresh", null };
        const ask = [_:null]?[*:0]const u8{ "login", null };
        const asks = accounts.lock("root") != .open;
        const argv: [*:null]const ?[*:0]const u8 = if (asks) &ask else &open;
        const program: [*:0]const u8 = if (asks) "/bin/login" else shell;
        _ = sys.syscall3(sys.nr.chdir, @intFromPtr("/root"), 0, 0);
        const r = sys.check(sys.syscall3(sys.nr.execve, @intFromPtr(program), @intFromPtr(argv), @intFromPtr(&env)));
        rt.complain("init", std.mem.span(program), r.err);
        sys.exit(127);
    }
    return pid;
}

/// What Software installed is kept on the disk. On the ISO the links that put it in place are on
/// the root filesystem, which starts afresh every boot; on an installed system they're there
/// already, and this just mends any that are missing.
fn linkSoftware() void {
    software.prepareStore();
    var dbuf: [512]u8 = undefined;
    const a = software.activateAllNoting(&dbuf);
    const n = a.count;
    if (n > 0) report(true, "Linked {d} app{s} installed with Software", .{ n, if (n == 1) "" else "s" });
    if (a.damaged.len > 0) report(false, "Some installed apps are missing files (install them again): {s}", .{a.damaged});
}

/// /etc/machine-id: 32 hex digits naming this computer, which D-Bus and programs built for systemd
/// read. Made once, from random bytes (on the ISO /etc starts afresh, so it's new every boot).
fn ensureMachineId() void {
    var st: sys.Stat = undefined;
    if (sys.stat("/etc/machine-id", &st) == .ok) return;
    var bytes: [16]u8 = undefined;
    if (sys.check(sys.syscall3(318, @intFromPtr(&bytes), bytes.len, 0)) != .ok) return; // getrandom
    const text: [33]u8 = std.fmt.bytesToHex(bytes, .lower) ++ "\n".*;
    file.write("/etc/machine-id", &text, 0o444) catch report(false, "Couldn't write /etc/machine-id", .{});
}

pub fn main(_: rt.Args) u8 {
    ensureMachineId();
    const people = accounts.restore();
    report(true, "Accounts: {d} can log in", .{people});
    linkSoftware();
    startSystemBus();
    var first = true;
    while (true) {
        if (first) showFile("/etc/motd");
        const shell_pid = startShell();
        if (first) {
            report(true, "Started fresh, the shell, on the console (pid {d})", .{shell_pid});
            startGreeter();
            first = false;
        }
        // Wait for the shell, collecting any other ended processes along the way.
        while (true) {
            var status: i32 = 0;
            const pid = sys.syscall4(sys.nr.wait4, @bitCast(@as(isize, -1)), @intFromPtr(&status), 0, 0);
            if (pid == shell_pid) break;
            // The login screen should never end. If it does, start it again (but if it can't
            // stay up, leave the command line be).
            if (pid == greeter_pid and greeter_pid != 0) {
                greeter_pid = 0;
                if (greeter_starts < 5) startGreeter() else report(false, "The login screen keeps stopping; leaving it off", .{});
            }
            if (sys.Result.of(pid) == .err) {
                // No children at all: wait a moment before starting a new shell.
                const ts = [2]usize{ 1, 0 };
                _ = sys.syscall2(sys.nr.nanosleep, @intFromPtr(&ts), 0);
                break;
            }
        }
        rt.writeAll(1, "\n[init] the shell ended; starting a new one\n\n");
    }
}
