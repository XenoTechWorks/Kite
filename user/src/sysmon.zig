//! sysmon: System Monitor. How busy the processors are, how much memory is in use, how long the
//! system has been up, and every process (with its share of a processor), from /proc, once a
//! second. Select one to end it (SIGTERM) or force it to quit (SIGKILL).

const std = @import("std");
const rt = @import("lib/rt.zig");
const gui = @import("lib/gui.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

var cpu_label: *gui.Widget = undefined;
var cpu_bar: *gui.Widget = undefined;
var mem_label: *gui.Widget = undefined;
var mem_bar: *gui.Widget = undefined;
var up_label: *gui.Widget = undefined;
var procs: *gui.Widget = undefined;
var status: *gui.Widget = undefined;

const max_procs = 256;
const Proc = struct { pid: u32, ticks: u64 };
/// Last time's figures, to work out how much happened in between.
var last_total: u64 = 0;
var last_busy: u64 = 0;
var last: [max_procs]Proc = undefined;
var last_n: usize = 0;
var pids: [max_procs]u32 = undefined;
var shown_n: usize = 0;
var ncpu: u64 = 1;

fn readFile(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd: i32 = switch (sys.open(path, sys.O_RDONLY, 0)) {
        .ok => |f| @intCast(f),
        .err => return "",
    };
    defer sys.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        switch (sys.read(fd, buf[n..])) {
            .ok => |got| {
                if (got == 0) break;
                n += got;
            },
            .err => break,
        }
    }
    return buf[0..n];
}

fn num(s: []const u8) u64 {
    return std.fmt.parseInt(u64, std.mem.trim(u8, s, " \t\r\n"), 10) catch 0;
}

/// "MemTotal:   1024 kB" -> 1024.
fn memField(text: []const u8, key: []const u8) u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var words = std.mem.tokenizeAny(u8, line[key.len..], ": \tkB");
        return num(words.next() orelse "0");
    }
    return 0;
}

fn mib(kib: u64) f64 {
    return @as(f64, @floatFromInt(kib)) / 1024.0;
}

fn refresh(_: *gui.App, _: ?*anyopaque) void {
    var buf: [8192]u8 = undefined;
    var text: [256]u8 = undefined;

    // Processors: the "cpu" line of /proc/stat (user nice system idle ...).
    const stat = readFile("/proc/stat", &buf);
    var total: u64 = 0;
    var busy: u64 = 0;
    ncpu = 0;
    var lines = std.mem.splitScalar(u8, stat, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "cpu ")) {
            var f = std.mem.tokenizeScalar(u8, line[4..], ' ');
            var i: usize = 0;
            while (f.next()) |v| : (i += 1) {
                const n = num(v);
                total += n;
                if (i != 3 and i != 4) busy += n; // all but idle and iowait
            }
        } else if (std.mem.startsWith(u8, line, "cpu")) ncpu += 1;
    }
    ncpu = @max(ncpu, 1);
    const dt = total -| last_total;
    const used: f64 = if (dt > 0) @as(f64, @floatFromInt(busy -| last_busy)) / @as(f64, @floatFromInt(dt)) else 0;
    last_total = total;
    last_busy = busy;
    gui.setProgress(cpu_bar, @floatCast(used));
    gui.setText(cpu_label, std.fmt.bufPrint(&text, "Processors: {d:.0}% busy ({d} CPU{s})", .{ used * 100, ncpu, if (ncpu == 1) "" else "s" }) catch "Processors");

    // Memory.
    const mem = readFile("/proc/meminfo", &buf);
    const mtotal = memField(mem, "MemTotal");
    const avail = memField(mem, "MemAvailable");
    const inuse = mtotal -| avail;
    gui.setProgress(mem_bar, if (mtotal > 0) @floatCast(@as(f64, @floatFromInt(inuse)) / @as(f64, @floatFromInt(mtotal))) else 0);
    gui.setText(mem_label, std.fmt.bufPrint(&text, "Memory: {d:.0} MiB of {d:.0} MiB in use", .{ mib(inuse), mib(mtotal) }) catch "Memory");

    // Up time and load.
    const up = num(std.mem.sliceTo(readFile("/proc/uptime", &buf), '.'));
    var lbuf: [128]u8 = undefined;
    const load = std.mem.trim(u8, readFile("/proc/loadavg", &lbuf), "\n");
    var lw = std.mem.tokenizeScalar(u8, load, ' ');
    gui.setText(up_label, std.fmt.bufPrint(&text, "Up {d}:{d:0>2}:{d:0>2}   Load {s}", .{ up / 3600, up % 3600 / 60, up % 60, lw.next() orelse "0" }) catch "");

    listProcesses(dt);
}

/// Every process: pid, name, state and its share of a processor since last time.
fn listProcesses(dt: u64) void {
    const fd: i32 = switch (sys.open("/proc", sys.O_RDONLY | sys.O_DIRECTORY, 0)) {
        .ok => |f| @intCast(f),
        .err => return,
    };
    defer sys.close(fd);
    var now: [max_procs]Proc = undefined;
    var now_n: usize = 0;
    var rows: [max_procs][]const u8 = undefined;
    var store: [max_procs * 96]u8 = undefined;
    var used: usize = 0;
    var dents: [8192]u8 align(8) = undefined;
    while (true) {
        const n = switch (sys.check(sys.syscall3(sys.nr.getdents64, @bitCast(@as(isize, fd)), @intFromPtr(&dents), dents.len))) {
            .ok => |n| n,
            .err => break,
        };
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            at += reclen;
            const pid = std.fmt.parseInt(u32, name, 10) catch continue;
            if (now_n == max_procs) continue;
            var pbuf: [64]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&pbuf, "/proc/{d}/stat", .{pid}, 0) catch continue;
            var sbuf: [512]u8 = undefined;
            const s = readFile(path, &sbuf);
            // "pid (name) S ppid ...": the name can hold spaces, so it ends at the last ')'.
            const open_at = std.mem.indexOfScalar(u8, s, '(') orelse continue;
            const close_at = std.mem.lastIndexOfScalar(u8, s, ')') orelse continue;
            const pname = s[open_at + 1 .. close_at];
            var f = std.mem.tokenizeScalar(u8, s[close_at + 1 ..], ' ');
            var fields: [16][]const u8 = undefined;
            var k: usize = 0;
            while (f.next()) |v| : (k += 1) {
                if (k < fields.len) fields[k] = v;
            }
            if (k < 13) continue;
            const ticks = num(fields[11]) + num(fields[12]);
            var before: u64 = ticks;
            for (last[0..last_n]) |p| if (p.pid == pid) {
                before = p.ticks;
            };
            // Of one processor: its ticks against the ticks one CPU had.
            const per_cpu = dt / ncpu;
            const share: f64 = if (per_cpu > 0) @as(f64, @floatFromInt(ticks -| before)) * 100 / @as(f64, @floatFromInt(per_cpu)) else 0;
            const state = switch (fields[0][0]) {
                'R' => "running",
                'S' => "sleeping",
                'D' => "waiting",
                'T', 't' => "stopped",
                'Z' => "zombie",
                else => "",
            };
            const row = std.fmt.bufPrint(store[used..], "{d: >5}   {s: <18} {s: <9} {d: >5.1}%", .{ pid, pname[0..@min(pname.len, 18)], state, share }) catch continue;
            used += row.len;
            rows[now_n] = row;
            now[now_n] = .{ .pid = pid, .ticks = ticks };
            now_n += 1;
        }
    }
    // Keep the selection on the same process, and the list where it was scrolled.
    const keep: ?u32 = if (gui.selected(procs)) |i| (if (i < shown_n) pids[i] else null) else null;
    const scroll = procs.kind.list.scroll;
    gui.setItems(procs, rows[0..now_n]);
    procs.kind.list.scroll = scroll;
    for (now[0..now_n], 0..) |p, i| {
        pids[i] = p.pid;
        if (keep) |k| if (k == p.pid) {
            procs.kind.list.selected = i;
        };
    }
    shown_n = now_n;
    @memcpy(last[0..now_n], now[0..now_n]);
    last_n = now_n;
    var t: [64]u8 = undefined;
    gui.setText(status, std.fmt.bufPrint(&t, "{d} processes", .{now_n}) catch "");
}

fn signalSelected(sig: usize) void {
    const i = gui.selected(procs) orelse {
        gui.setText(status, "Select a process first.");
        return;
    };
    if (i >= shown_n) return;
    const pid = pids[i];
    var t: [96]u8 = undefined;
    switch (sys.check(sys.syscall2(sys.nr.kill, pid, sig))) {
        .ok => gui.setText(status, std.fmt.bufPrint(&t, "Sent {s} to process {d}.", .{ if (sig == 9) "SIGKILL" else "SIGTERM", pid }) catch ""),
        .err => |e| gui.setText(status, std.fmt.bufPrint(&t, "Couldn't: {s}", .{sys.errorText(e)}) catch ""),
    }
}

fn endProcess(_: *gui.App, _: ?*anyopaque) void {
    signalSelected(15);
}

fn forceQuit(_: *gui.App, _: ?*anyopaque) void {
    signalSelected(9);
}

pub fn main(_: rt.Args) u8 {
    const app = gui.App.init("System Monitor") orelse {
        rt.err.write("sysmon: can't open a window\n");
        return 1;
    };
    cpu_label = app.label("Processors", .{});
    cpu_bar = app.progress(0);
    cpu_bar.expand = true;
    mem_label = app.label("Memory", .{});
    mem_bar = app.progress(0);
    mem_bar.expand = true;
    up_label = app.label("", .{ .dim = true });
    procs = app.list();
    procs.expand = true;
    status = app.label("", .{ .dim = true });
    const root = app.vbox(.{ .padding = 20, .spacing = 10 }, &.{
        app.label("System Monitor", .{ .size = 22 }),
        cpu_label,
        cpu_bar,
        mem_label,
        mem_bar,
        up_label,
        app.separator(),
        app.label("  PID   Name               State      CPU", .{ .dim = true }),
        procs,
        app.hbox(.{ .spacing = 8 }, &.{ status, app.spacer(), app.button("End process", .{ .f = endProcess }), app.button("Force quit", .{ .f = forceQuit }) }),
    });
    refresh(app, null);
    app.every(1000, .{ .f = refresh });
    return app.run(root, 560, 600);
}
