//! The system calls Wayland needs beyond lib/sys.zig (Lumen and the toolkit share them): Unix sockets with open files passed along
//! (SCM_RIGHTS), shared memory (memfd + mmap), poll, time, and starting programs.

const std = @import("std");
const sys = @import("../sys.zig");

pub const Result = sys.Result;
pub const check = sys.check;

pub const EAGAIN = 11;
pub const EINTR = 4;

pub const AF_UNIX = 1;
pub const SOCK_STREAM = 1;
pub const SOCK_NONBLOCK = 0o4000;
pub const SOCK_CLOEXEC = 0o2000000;
pub const SOL_SOCKET = 1;
pub const SCM_RIGHTS = 1;
pub const MSG_DONTWAIT = 0x40;
pub const MSG_NOSIGNAL = 0x4000;
pub const MSG_CMSG_CLOEXEC = 0x40000000;

pub const POLLIN: i16 = 1;
pub const POLLOUT: i16 = 4;
pub const POLLERR: i16 = 8;
pub const POLLHUP: i16 = 16;

pub const PollFd = extern struct { fd: i32, events: i16, revents: i16 = 0 };
pub const Iovec = extern struct { base: [*]u8, len: usize };
pub const Msghdr = extern struct {
    name: ?*anyopaque = null,
    namelen: u32 = 0,
    iov: [*]Iovec,
    iovlen: usize,
    control: ?[*]u8,
    controllen: usize,
    flags: i32 = 0,
};

pub fn socket(domain: usize, kind: usize, protocol: usize) Result {
    return check(sys.syscall3(41, domain, kind, protocol));
}

/// Binds `fd` to the Unix socket path and listens on it.
pub fn listenUnix(fd: i32, path: []const u8) bool {
    var addr = extern struct { family: u16, path: [108]u8 }{ .family = AF_UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return false;
    @memcpy(addr.path[0..path.len], path);
    if (check(sys.syscall3(49, @bitCast(@as(isize, fd)), @intFromPtr(&addr), @sizeOf(@TypeOf(addr)))) != .ok) return false; // bind
    return check(sys.syscall2(50, @bitCast(@as(isize, fd)), 16)) == .ok; // listen
}

pub fn accept(fd: i32) ?i32 {
    return switch (check(sys.syscall4(288, @bitCast(@as(isize, fd)), 0, 0, SOCK_NONBLOCK | SOCK_CLOEXEC))) {
        .ok => |n| @intCast(n),
        .err => null,
    };
}

pub fn recvmsg(fd: i32, msg: *Msghdr, flags: usize) Result {
    return check(sys.syscall3(47, @bitCast(@as(isize, fd)), @intFromPtr(msg), flags));
}

pub fn sendmsg(fd: i32, msg: *const Msghdr, flags: usize) Result {
    return check(sys.syscall3(46, @bitCast(@as(isize, fd)), @intFromPtr(msg), flags));
}

pub fn poll(fds: []PollFd, timeout_ms: i32) usize {
    return switch (check(sys.syscall3(7, @intFromPtr(fds.ptr), fds.len, @bitCast(@as(isize, timeout_ms))))) {
        .ok => |n| n,
        .err => 0,
    };
}

pub const PROT_READ = 1;
pub const PROT_WRITE = 2;
pub const MAP_SHARED = 1;

/// Maps `len` bytes of `fd` shared, or null.
pub fn mmap(len: usize, prot: usize, fd: i32) ?[*]u8 {
    const raw = sys.syscall6(9, 0, len, prot, MAP_SHARED, @bitCast(@as(isize, fd)), 0);
    return switch (check(raw)) {
        .ok => |addr| @ptrFromInt(addr),
        .err => null,
    };
}

pub fn munmap(ptr: [*]u8, len: usize) void {
    _ = sys.syscall2(11, @intFromPtr(ptr), len);
}

/// A file that is only memory, `size` bytes long, holding `data` at its start.
pub fn memfdWith(name: [*:0]const u8, data: []const u8) ?i32 {
    const fd: i32 = switch (check(sys.syscall2(319, @intFromPtr(name), 1))) { // MFD_CLOEXEC
        .ok => |n| @intCast(n),
        .err => return null,
    };
    if (check(sys.syscall2(77, @bitCast(@as(isize, fd)), data.len)) != .ok) { // ftruncate
        sys.close(fd);
        return null;
    }
    var done: usize = 0;
    while (done < data.len) {
        switch (sys.write(fd, data[done..])) {
            .ok => |n| done += n,
            .err => {
                sys.close(fd);
                return null;
            },
        }
    }
    return fd;
}

pub fn unlink(path: [*:0]const u8) void {
    _ = sys.syscall1(87, @intFromPtr(path));
}

/// Milliseconds on the monotonic clock.
pub fn nowMs() u32 {
    var ts: [2]i64 = .{ 0, 0 };
    _ = sys.syscall2(228, 1, @intFromPtr(&ts)); // CLOCK_MONOTONIC
    return @truncate(@as(u64, @bitCast(ts[0])) * 1000 + @as(u64, @bitCast(ts[1])) / 1_000_000);
}

/// Starts `argv` with `envp`, not waiting for it.
pub fn spawn(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) void {
    switch (check(sys.syscall0(57))) { // fork
        .ok => |pid| if (pid == 0) {
            _ = sys.syscall3(59, @intFromPtr(argv[0].?), @intFromPtr(argv), @intFromPtr(envp)); // execve
            sys.exit(127);
        },
        .err => {},
    }
}

/// Collects children that have finished.
pub fn reap() void {
    while (true) {
        switch (check(sys.syscall4(61, @bitCast(@as(isize, -1)), 0, 1, 0))) { // wait4(-1, WNOHANG)
            .ok => |pid| if (pid == 0) return,
            .err => return,
        }
    }
}

/// Connects to the Unix socket at `path`. The socket, or null.
pub fn connectUnix(path: []const u8) ?i32 {
    const fd: i32 = switch (socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0)) {
        .ok => |n| @intCast(n),
        .err => return null,
    };
    var addr = extern struct { family: u16, path: [108]u8 }{ .family = AF_UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) {
        sys.close(fd);
        return null;
    }
    @memcpy(addr.path[0..path.len], path);
    if (check(sys.syscall3(42, @bitCast(@as(isize, fd)), @intFromPtr(&addr), @sizeOf(@TypeOf(addr)))) != .ok) { // connect
        sys.close(fd);
        return null;
    }
    return fd;
}

/// A file that is only memory, `size` bytes of zeros.
pub fn memfd(name: [*:0]const u8, size: usize) ?i32 {
    const fd: i32 = switch (check(sys.syscall2(319, @intFromPtr(name), 1))) { // MFD_CLOEXEC
        .ok => |n| @intCast(n),
        .err => return null,
    };
    if (check(sys.syscall2(77, @bitCast(@as(isize, fd)), size)) != .ok) { // ftruncate
        sys.close(fd);
        return null;
    }
    return fd;
}

/// A pipe: read end, write end (both close-on-exec).
pub fn pipe() ?[2]i32 {
    var fds: [2]i32 = undefined;
    return switch (check(sys.syscall2(293, @intFromPtr(&fds), 0o2000000))) { // pipe2(O_CLOEXEC)
        .ok => fds,
        .err => null,
    };
}

/// Starts `argv` with `envp`, with `fd` as its file descriptor `target` (e.g. 3).
pub fn spawnWithFd(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, fd: i32, target: i32) void {
    switch (check(sys.syscall0(57))) { // fork
        .ok => |pid| if (pid == 0) {
            _ = sys.syscall2(33, @bitCast(@as(isize, fd)), @bitCast(@as(isize, target))); // dup2 (clears close-on-exec)
            _ = sys.syscall3(59, @intFromPtr(argv[0].?), @intFromPtr(argv), @intFromPtr(envp)); // execve
            sys.exit(127);
        },
        .err => {},
    }
}
