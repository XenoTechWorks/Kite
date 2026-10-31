//! tail: the last lines (or bytes) of files, or of standard input.
//!
//!     tail FILE           the last 10 lines
//!     tail -n 3 FILE      the last 3 (also -3)
//!     tail -n +5 FILE     everything from line 5 on
//!     tail -c 100 FILE    the last 100 bytes
//!
//! With more than one file, each starts with a "==> name <==" line, as on Linux.

const std = @import("std");
const rt = @import("lib/rt.zig");
const file = @import("lib/file.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const gpa = std.heap.page_allocator;
const usage = "usage: tail [-n [+]LINES | -c [+]BYTES] [FILE...]\n";

const Spec = struct {
    count: u64 = 10,
    bytes: bool = false,
    /// "+N": from the Nth line (or byte) on, rather than the last N.
    from_start: bool = false,
};

/// The part of `data` to print.
fn pick(data: []const u8, spec: Spec) []const u8 {
    if (spec.bytes) {
        if (spec.from_start) {
            const skip = @min(data.len, spec.count -| 1);
            return data[skip..];
        }
        return data[data.len - @min(data.len, spec.count) ..];
    }
    if (spec.from_start) {
        // Skip count - 1 lines.
        var lines: u64 = 1;
        var at: usize = 0;
        while (lines < spec.count and at < data.len) : (at += 1) {
            if (data[at] == '\n') lines += 1;
        }
        return data[at..];
    }
    if (spec.count == 0) return data[data.len..];
    // From the end, past the final newline (if any), find the count-th newline back.
    var end = data.len;
    if (end > 0 and data[end - 1] == '\n') end -= 1;
    var seen: u64 = 0;
    var at = end;
    while (at > 0) {
        at -= 1;
        if (data[at] == '\n') {
            seen += 1;
            if (seen == spec.count) return data[at + 1 ..];
        }
    }
    return data;
}

fn show(name: []const u8, spec: Spec) bool {
    var buf: [1024]u8 = undefined;
    const path = rt.cstr(&buf, name) orelse return false;
    const data = file.read(path) catch {
        rt.err.print("tail: {s}: can't read it\n", .{name});
        return false;
    };
    defer gpa.free(data);
    rt.writeAll(1, pick(data, spec));
    return true;
}

pub fn main(args: rt.Args) u8 {
    var spec = Spec{};
    var files: [64][]const u8 = undefined;
    var nfiles: usize = 0;
    var i: usize = 1;
    while (args.get(i)) |a| : (i += 1) {
        if ((std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "-c")) and args.get(i + 1) != null) {
            spec.bytes = a[1] == 'c';
            var value = args.get(i + 1).?;
            spec.from_start = value.len > 0 and value[0] == '+';
            if (value.len > 0 and (value[0] == '+' or value[0] == '-')) value = value[1..];
            spec.count = std.fmt.parseInt(u64, value, 10) catch {
                rt.err.write(usage);
                return 2;
            };
            i += 1;
        } else if (a.len > 1 and a[0] == '-' and std.ascii.isDigit(a[1])) {
            spec.count = std.fmt.parseInt(u64, a[1..], 10) catch {
                rt.err.write(usage);
                return 2;
            };
        } else if (nfiles < files.len) {
            files[nfiles] = a;
            nfiles += 1;
        }
    }
    if (nfiles == 0) return if (show("-", spec)) 0 else 1;
    var ok = true;
    for (files[0..nfiles], 0..) |name, k| {
        if (nfiles > 1) {
            if (k > 0) rt.out.write("\n");
            rt.out.print("==> {s} <==\n", .{name});
            rt.out.flush();
        }
        ok = show(name, spec) and ok;
    }
    return if (ok) 0 else 1;
}
