//! head: the first lines (or bytes) of files, or of standard input.
//!
//!     head FILE           the first 10 lines
//!     head -n 3 FILE      the first 3 (also -3)
//!     head -c 100 FILE    the first 100 bytes
//!
//! With more than one file, each starts with a "==> name <==" line, as on Linux.

const std = @import("std");
const rt = @import("lib/rt.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const usage = "usage: head [-n LINES | -c BYTES] [FILE...]\n";

/// Copies from `fd` until `count` lines (or bytes) have gone out. Reads no further than it needs
/// to, so `head` on an endless pipe still ends.
fn copy(fd: i32, name: []const u8, count: u64, bytes: bool) bool {
    var left = count;
    var buf: [16384]u8 = undefined;
    while (left > 0) {
        const n = switch (sys.read(fd, &buf)) {
            .ok => |n| n,
            .err => |e| {
                if (e == sys.EINTR) continue;
                rt.complain("head", name, e);
                return false;
            },
        };
        if (n == 0) break;
        var take: usize = n;
        if (bytes) {
            take = @intCast(@min(left, n));
            left -= take;
        } else {
            for (buf[0..n], 0..) |c, i| {
                if (c == '\n') {
                    left -= 1;
                    if (left == 0) {
                        take = i + 1;
                        break;
                    }
                }
            }
        }
        rt.writeAll(1, buf[0..take]);
    }
    return true;
}

pub fn main(args: rt.Args) u8 {
    var count: u64 = 10;
    var bytes = false;
    var files: [64][]const u8 = undefined;
    var nfiles: usize = 0;
    var i: usize = 1;
    while (args.get(i)) |a| : (i += 1) {
        if ((std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "-c")) and args.get(i + 1) != null) {
            bytes = a[1] == 'c';
            count = std.fmt.parseInt(u64, args.get(i + 1).?, 10) catch {
                rt.err.write(usage);
                return 2;
            };
            i += 1;
        } else if (a.len > 1 and a[0] == '-' and std.ascii.isDigit(a[1])) {
            count = std.fmt.parseInt(u64, a[1..], 10) catch {
                rt.err.write(usage);
                return 2;
            };
        } else if (nfiles < files.len) {
            files[nfiles] = a;
            nfiles += 1;
        }
    }
    if (nfiles == 0) return if (copy(0, "-", count, bytes)) 0 else 1;

    var ok = true;
    for (files[0..nfiles], 0..) |name, k| {
        if (nfiles > 1) {
            if (k > 0) rt.out.write("\n");
            rt.out.print("==> {s} <==\n", .{name});
            rt.out.flush();
        }
        if (std.mem.eql(u8, name, "-")) {
            ok = copy(0, "-", count, bytes) and ok;
            continue;
        }
        var buf: [1024]u8 = undefined;
        const path = rt.cstr(&buf, name) orelse continue;
        switch (sys.open(path, sys.O_RDONLY, 0)) {
            .ok => |fd| {
                ok = copy(@intCast(fd), name, count, bytes) and ok;
                sys.close(@intCast(fd));
            },
            .err => |e| {
                rt.complain("head", name, e);
                ok = false;
            },
        }
    }
    return if (ok) 0 else 1;
}
