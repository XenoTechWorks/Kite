//! D-Bus's system bus, for programs that serve the whole computer (Flatpak asks it about parental
//! controls before running an app, for one), at /run/dbus/system_bus_socket. init starts it at
//! boot when Software's "dbus" package is installed, and installing that package starts it at
//! once. It starts as root and becomes messagebus, an account of its own (added here for systems
//! installed before there was one).

const std = @import("std");
const rt = @import("rt.zig");
const file = @import("file.zig");
const sys = rt.sys;

const daemon = "/usr/bin/dbus-daemon";
const socket_path = "/run/dbus/system_bus_socket";

pub const Started = union(enum) {
    /// It's running now: its process.
    started: usize,
    /// It was running already.
    running,
    /// It can't be: D-Bus isn't installed, or this isn't root.
    unavailable,
    failed,
};

/// Starts the system bus unless it's running already.
pub fn start() Started {
    var st: sys.Stat = undefined;
    if (sys.stat(daemon, &st) != .ok) return .unavailable;
    if (sys.syscall0(sys.nr.geteuid) != 0) return .unavailable;
    if (listening()) return .running;
    ensureEntry("/etc/passwd", "messagebus:x:101:101:D-Bus system bus:/nonexistent:/bin/false\n");
    ensureEntry("/etc/group", "messagebus:x:101:\n");
    file.makePath("/run/dbus");
    file.remove(socket_path); // (from before a restart, on a disk)
    const env = [_:null]?[*:0]const u8{ rt.library_path, "PATH=/bin:/sbin:/usr/bin:/usr/sbin" };
    const pid = sys.syscall0(sys.nr.fork);
    if (pid == 0) {
        _ = sys.syscall0(112); // setsid: it outlives whoever started it
        const argv = [_:null]?[*:0]const u8{ daemon, "--system", "--nofork", "--nopidfile", null };
        _ = sys.syscall3(sys.nr.execve, @intFromPtr(daemon), @intFromPtr(&argv), @intFromPtr(&env));
        sys.exit(127);
    }
    return if (sys.Result.of(pid) == .err) .failed else .{ .started = pid };
}

/// Whether a bus is answering at the socket.
fn listening() bool {
    const fd: i32 = switch (sys.check(sys.syscall3(41, 1, 1 | 0o2000000, 0))) { // socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC)
        .ok => |n| @intCast(n),
        .err => return false,
    };
    defer sys.close(fd);
    var addr = extern struct { family: u16, path: [108]u8 }{ .family = 1, .path = @splat(0) };
    @memcpy(addr.path[0..socket_path.len], socket_path);
    return sys.check(sys.syscall3(42, @bitCast(@as(isize, fd)), @intFromPtr(&addr), @sizeOf(@TypeOf(addr)))) == .ok; // connect
}

/// Adds `line` to a file like /etc/passwd unless an entry by its name (what's before the first ':')
/// is there already.
fn ensureEntry(path: [*:0]const u8, line: []const u8) void {
    const text = file.read(path) catch return;
    defer std.heap.page_allocator.free(text);
    const name = line[0 .. std.mem.indexOfScalar(u8, line, ':').? + 1];
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, name)) return;
    const fd: i32 = switch (sys.open(path, sys.O_WRONLY | sys.O_APPEND, 0)) {
        .ok => |fd| @intCast(fd),
        .err => return,
    };
    defer sys.close(fd);
    if (text.len > 0 and text[text.len - 1] != '\n') rt.writeAll(fd, "\n");
    rt.writeAll(fd, line);
}
