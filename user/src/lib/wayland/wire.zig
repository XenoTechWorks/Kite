//! The Wayland wire format: messages over a Unix stream socket, each a header (object id; size in
//! the top 16 bits and opcode in the bottom 16 of the second word) and arguments of 32-bit words,
//! strings and arrays padded to 4 bytes. Open files travel beside them as SCM_RIGHTS, in order.

const std = @import("std");
const sys = @import("../sys.zig");
const os = @import("os.zig");

const max_fds_per_msg = 28;

pub const Message = struct { object: u32, opcode: u16, body: []const u8 };

pub const Conn = struct {
    fd: i32,
    in: [1 << 16]u8 = undefined,
    in_start: usize = 0,
    in_end: usize = 0,
    /// Files that arrived and no request has taken yet, oldest first.
    fds: [64]i32 = undefined,
    fd_count: usize = 0,
    out: [1 << 18]u8 = undefined,
    out_len: usize = 0,
    out_fds: [max_fds_per_msg]i32 = undefined,
    out_fd_count: usize = 0,
    msg_start: usize = 0,
    msg_opcode: u16 = 0,
    /// Something went wrong (the buffer filled, a bad message): drop this client.
    broken: bool = false,

    /// Reads what's waiting. False when the client hung up or broke.
    pub fn receive(c: *Conn) bool {
        if (c.in_start > 0) {
            const n = c.in_end - c.in_start;
            std.mem.copyForwards(u8, c.in[0..n], c.in[c.in_start..c.in_end]);
            c.in_end = n;
            c.in_start = 0;
        }
        if (c.in_end == c.in.len) return false; // a message bigger than the buffer
        var iov = os.Iovec{ .base = c.in[c.in_end..].ptr, .len = c.in.len - c.in_end };
        var control: [16 + 4 * max_fds_per_msg + 8]u8 align(8) = undefined;
        var msg = os.Msghdr{ .iov = @ptrCast(&iov), .iovlen = 1, .control = &control, .controllen = control.len };
        switch (os.recvmsg(c.fd, &msg, os.MSG_DONTWAIT | os.MSG_CMSG_CLOEXEC)) {
            .err => |e| return e == os.EAGAIN or e == os.EINTR,
            .ok => |n| {
                if (n == 0) return false;
                c.in_end += n;
            },
        }
        var off: usize = 0;
        while (off + 16 <= msg.controllen) {
            const len: usize = @intCast(std.mem.readInt(u64, control[off..][0..8], .little));
            const level = std.mem.readInt(i32, control[off + 8 ..][0..4], .little);
            const kind = std.mem.readInt(i32, control[off + 12 ..][0..4], .little);
            if (len < 16 or off + len > msg.controllen) break;
            if (level == os.SOL_SOCKET and kind == os.SCM_RIGHTS) {
                var p = off + 16;
                while (p + 4 <= off + len) : (p += 4) {
                    const fd = std.mem.readInt(i32, control[p..][0..4], .little);
                    if (c.fd_count < c.fds.len) {
                        c.fds[c.fd_count] = fd;
                        c.fd_count += 1;
                    } else sys.close(fd);
                }
            }
            off += (len + 7) & ~@as(usize, 7);
        }
        return true;
    }

    /// The next whole message received, if there is one.
    pub fn next(c: *Conn) ?Message {
        const avail = c.in_end - c.in_start;
        if (avail < 8) return null;
        const head = c.in[c.in_start..];
        const object = std.mem.readInt(u32, head[0..4], .little);
        const word = std.mem.readInt(u32, head[4..8], .little);
        const size: usize = word >> 16;
        if (size < 8 or size % 4 != 0) {
            c.broken = true;
            return null;
        }
        if (avail < size) return null;
        c.in_start += size;
        return .{ .object = object, .opcode = @truncate(word), .body = head[8..size] };
    }

    /// The oldest file received and not yet taken, or -1.
    pub fn takeFd(c: *Conn) i32 {
        if (c.fd_count == 0) return -1;
        const fd = c.fds[0];
        std.mem.copyForwards(i32, c.fds[0 .. c.fd_count - 1], c.fds[1..c.fd_count]);
        c.fd_count -= 1;
        return fd;
    }

    // ---- writing events ----

    pub fn begin(c: *Conn, object: u32, opcode: u16) void {
        c.msg_start = c.out_len;
        c.msg_opcode = opcode;
        c.put(object);
        c.put(0);
    }

    pub fn end(c: *Conn) void {
        if (c.broken) return;
        const size: u32 = @intCast(c.out_len - c.msg_start);
        std.mem.writeInt(u32, c.out[c.msg_start + 4 ..][0..4], size << 16 | c.msg_opcode, .little);
        // Keep room: flush early rather than overflow.
        if (c.out_len > c.out.len / 2) c.flush();
    }

    pub fn put(c: *Conn, v: u32) void {
        if (c.out_len + 4 > c.out.len) {
            c.broken = true;
            return;
        }
        std.mem.writeInt(u32, c.out[c.out_len..][0..4], v, .little);
        c.out_len += 4;
    }

    pub fn putInt(c: *Conn, v: i32) void {
        c.put(@bitCast(v));
    }

    /// A wl_fixed: 24.8 fixed point.
    pub fn putFixed(c: *Conn, v: i32) void {
        c.putInt(v * 256);
    }

    pub fn putString(c: *Conn, s: []const u8) void {
        c.put(@intCast(s.len + 1));
        c.putBytes(s, 1);
    }

    pub fn putArray(c: *Conn, bytes: []const u8) void {
        c.put(@intCast(bytes.len));
        c.putBytes(bytes, 0);
    }

    fn putBytes(c: *Conn, bytes: []const u8, extra_zeros: usize) void {
        const total = bytes.len + extra_zeros;
        const padded = (total + 3) & ~@as(usize, 3);
        if (c.out_len + padded > c.out.len) {
            c.broken = true;
            return;
        }
        @memcpy(c.out[c.out_len..][0..bytes.len], bytes);
        @memset(c.out[c.out_len + bytes.len ..][0 .. padded - bytes.len], 0);
        c.out_len += padded;
    }

    /// Sends a file along with the message being written. Lumen closes it once sent.
    pub fn putFd(c: *Conn, fd: i32) void {
        if (c.out_fd_count == c.out_fds.len) {
            sys.close(fd);
            c.broken = true;
            return;
        }
        c.out_fds[c.out_fd_count] = fd;
        c.out_fd_count += 1;
    }

    /// Sends what's been written, as much as the socket takes.
    pub fn flush(c: *Conn) void {
        while (c.out_len > 0 and !c.broken) {
            var iov = os.Iovec{ .base = &c.out, .len = c.out_len };
            var control: [16 + 4 * max_fds_per_msg + 8]u8 align(8) = @splat(0);
            var msg = os.Msghdr{ .iov = @ptrCast(&iov), .iovlen = 1, .control = null, .controllen = 0 };
            if (c.out_fd_count > 0) {
                const len = 16 + 4 * c.out_fd_count;
                std.mem.writeInt(u64, control[0..8], len, .little);
                std.mem.writeInt(i32, control[8..12], os.SOL_SOCKET, .little);
                std.mem.writeInt(i32, control[12..16], os.SCM_RIGHTS, .little);
                for (c.out_fds[0..c.out_fd_count], 0..) |fd, i| std.mem.writeInt(i32, control[16 + 4 * i ..][0..4], fd, .little);
                msg.control = &control;
                msg.controllen = (len + 7) & ~@as(usize, 7);
            }
            switch (os.sendmsg(c.fd, &msg, os.MSG_DONTWAIT | os.MSG_NOSIGNAL)) {
                .ok => |n| {
                    for (c.out_fds[0..c.out_fd_count]) |fd| sys.close(fd);
                    c.out_fd_count = 0;
                    std.mem.copyForwards(u8, c.out[0 .. c.out_len - n], c.out[n..c.out_len]);
                    c.out_len -= n;
                },
                .err => |e| {
                    if (e != os.EAGAIN and e != os.EINTR) c.broken = true;
                    return;
                },
            }
        }
    }
};

/// Reads a request's arguments in order.
pub const Args = struct {
    body: []const u8,
    pos: usize = 0,
    conn: *Conn,
    bad: bool = false,

    pub fn uint(a: *Args) u32 {
        if (a.pos + 4 > a.body.len) {
            a.bad = true;
            return 0;
        }
        const v = std.mem.readInt(u32, a.body[a.pos..][0..4], .little);
        a.pos += 4;
        return v;
    }

    pub fn int(a: *Args) i32 {
        return @bitCast(a.uint());
    }

    pub fn string(a: *Args) []const u8 {
        const len = a.uint();
        if (len == 0) return "";
        const padded = (@as(usize, len) + 3) & ~@as(usize, 3);
        if (a.pos + padded > a.body.len) {
            a.bad = true;
            return "";
        }
        const s = a.body[a.pos .. a.pos + len - 1];
        a.pos += padded;
        return s;
    }

    pub fn array(a: *Args) []const u8 {
        const len = a.uint();
        const padded = (@as(usize, len) + 3) & ~@as(usize, 3);
        if (a.pos + padded > a.body.len) {
            a.bad = true;
            return "";
        }
        const s = a.body[a.pos .. a.pos + len];
        a.pos += padded;
        return s;
    }

    pub fn fd(a: *Args) i32 {
        const f = a.conn.takeFd();
        if (f < 0) a.bad = true;
        return f;
    }
};
