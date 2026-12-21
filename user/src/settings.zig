//! settings: System Settings. About this computer (the system, processor, memory, up time), the
//! network (this computer's address, the gateway and DNS server it uses, as the kernel has them),
//! the computer's name, the date and time, your password, and (for root) who else has an account
//! and whether the computer starts with the login screen.

const std = @import("std");
const rt = @import("lib/rt.zig");
const gui = @import("lib/gui.zig");
const net = @import("lib/net.zig");
const lumenconf = @import("lib/lumenconf.zig");
const tz = @import("lib/tz.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

var up_label: *gui.Widget = undefined;
var clock_label: *gui.Widget = undefined;
var ip_entry: *gui.Widget = undefined;
var mask_entry: *gui.Widget = undefined;
var gw_entry: *gui.Widget = undefined;
var dns_entry: *gui.Widget = undefined;
var net_status: *gui.Widget = undefined;
var name_entry: *gui.Widget = undefined;
var name_status: *gui.Widget = undefined;
var old_entry: *gui.Widget = undefined;
var new_entry: *gui.Widget = undefined;
var again_entry: *gui.Widget = undefined;
var pass_status: *gui.Widget = undefined;
var person_entry: *gui.Widget = undefined;
var person_pass: *gui.Widget = undefined;
var person_status: *gui.Widget = undefined;
var start_toggle: *gui.Widget = undefined;
var am_root = false;
/// On a small screen: the parts, and where the one chosen is.
var pages: [4]*gui.Widget = undefined;
var page_box: *gui.Widget = undefined;

fn readFile(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd: i32 = switch (sys.open(path, sys.O_RDONLY, 0)) {
        .ok => |f| @intCast(f),
        .err => return "",
    };
    defer sys.close(fd);
    return switch (sys.read(fd, buf)) {
        .ok => |n| buf[0..n],
        .err => "",
    };
}

/// A "key : value" line of /proc/cpuinfo, or of /proc/meminfo with ':'.
fn infoField(text: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return "";
}

fn ipText(buf: []u8, ip: net.Ip) []const u8 {
    return net.format(buf, ip);
}

fn tick(_: *gui.App, _: ?*anyopaque) void {
    var buf: [64]u8 = undefined;
    const up = std.fmt.parseInt(u64, std.mem.sliceTo(readFile("/proc/uptime", &buf), '.'), 10) catch 0;
    var t: [96]u8 = undefined;
    gui.setText(up_label, std.fmt.bufPrint(&t, "Up for {d} h {d} min", .{ up / 3600, up % 3600 / 60 }) catch "");
    // The date and time, on the wall (the kernel's clock is UTC).
    var ts: [2]i64 = .{ 0, 0 };
    _ = sys.syscall2(228, 0, @intFromPtr(&ts)); // CLOCK_REALTIME
    const zone = tz.at(ts[0]);
    const now: u64 = @intCast(@max(ts[0] + zone.offset, 0));
    const days = now / 86400;
    const z = days + 719468;
    const era = z / 146097;
    const doe = z - era * 146097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const day = doy - (153 * mp + 2) / 5 + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    const year = yoe + era * 400 + @intFromBool(month <= 2);
    gui.setText(clock_label, std.fmt.bufPrint(&t, "{d}-{d:0>2}-{d:0>2}  {d:0>2}:{d:0>2}:{d:0>2} {s}", .{ year, month, day, now % 86400 / 3600, now % 3600 / 60, now % 60, zone.abbrev() }) catch "");
}

fn showNetwork() void {
    const s = net.settings() orelse {
        gui.setText(net_status, "The network isn't set up.");
        return;
    };
    var buf: [32]u8 = undefined;
    gui.setText(ip_entry, ipText(&buf, s.ip));
    gui.setText(mask_entry, ipText(&buf, s.netmask));
    gui.setText(gw_entry, ipText(&buf, s.gateway));
    gui.setText(dns_entry, ipText(&buf, s.dns));
    var m: [64]u8 = undefined;
    gui.setText(net_status, std.fmt.bufPrint(&m, "Card {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{ s.mac[0], s.mac[1], s.mac[2], s.mac[3], s.mac[4], s.mac[5] }) catch "");
}

fn applyNetwork(_: *gui.App, _: ?*anyopaque) void {
    var s = net.settings() orelse return;
    const fields = [_]struct { w: *gui.Widget, ip: *net.Ip, what: []const u8 }{
        .{ .w = ip_entry, .ip = &s.ip, .what = "address" },
        .{ .w = mask_entry, .ip = &s.netmask, .what = "netmask" },
        .{ .w = gw_entry, .ip = &s.gateway, .what = "gateway" },
        .{ .w = dns_entry, .ip = &s.dns, .what = "DNS server" },
    };
    for (fields) |f| {
        f.ip.* = net.parseIp(gui.getText(f.w)) orelse {
            var m: [64]u8 = undefined;
            gui.setText(net_status, std.fmt.bufPrint(&m, "That {s} isn't an address like 10.0.2.15.", .{f.what}) catch "");
            return;
        };
    }
    gui.setText(net_status, if (net.setSettings(s)) "Saved." else "The kernel didn't take those (only root can change them).");
}

fn applyName(_: *gui.App, _: ?*anyopaque) void {
    const name = std.mem.trim(u8, gui.getText(name_entry), " ");
    if (name.len == 0 or name.len > 64) {
        gui.setText(name_status, "A name is 1 to 64 letters.");
        return;
    }
    switch (sys.check(sys.syscall2(170, @intFromPtr(name.ptr), name.len))) { // sethostname
        .ok => gui.setText(name_status, "Saved."),
        .err => |e| gui.setText(name_status, sys.errorText(e)),
    }
}

/// Runs a program with `input` typed into it, and waits. Null when it worked, or else the last
/// line it said (in `said`). The account commands do the work here: they're the ones that may.
fn runWith(argv: [*:null]const ?[*:0]const u8, input: []const u8, said: []u8) ?[]const u8 {
    var to: [2]i32 = undefined;
    var from: [2]i32 = undefined;
    if (sys.check(sys.syscall1(sys.nr.pipe, @intFromPtr(&to))) != .ok) return "Out of pipes.";
    if (sys.check(sys.syscall1(sys.nr.pipe, @intFromPtr(&from))) != .ok) return "Out of pipes.";
    const pid = sys.syscall0(sys.nr.fork);
    if (pid == 0) {
        _ = sys.syscall2(sys.nr.dup2, @intCast(to[0]), 0);
        _ = sys.syscall2(sys.nr.dup2, @intCast(from[1]), 1);
        _ = sys.syscall2(sys.nr.dup2, @intCast(from[1]), 2);
        for (to ++ from) |fd| sys.close(fd);
        _ = sys.syscall3(sys.nr.execve, @intFromPtr(argv[0].?), @intFromPtr(argv), @intFromPtr(rt.environ));
        sys.exit(127);
    }
    sys.close(to[0]);
    sys.close(from[1]);
    rt.writeAll(to[1], input);
    sys.close(to[1]);
    var len: usize = 0;
    while (len < said.len) switch (sys.read(from[0], said[len..])) {
        .ok => |n| if (n == 0) break else {
            len += n;
        },
        .err => break,
    };
    sys.close(from[0]);
    var status: i32 = 0;
    _ = sys.syscall4(sys.nr.wait4, pid, @intFromPtr(&status), 0, 0);
    if (status == 0) return null;
    const all = std.mem.trimEnd(u8, said[0..len], "\r\n ");
    const last = all[if (std.mem.lastIndexOfScalar(u8, all, '\n')) |i| i + 1 else 0..];
    // "passwd: wrong password": without the program's name.
    return if (std.mem.indexOf(u8, last, ": ")) |i| last[i + 2 ..] else last;
}

fn changePassword(_: *gui.App, _: ?*anyopaque) void {
    const new = gui.getText(new_entry);
    if (!std.mem.eql(u8, new, gui.getText(again_entry))) return gui.setText(pass_status, "Those two aren't the same.");
    var input: [1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &input);
    // Root isn't asked for the current one; nor is someone who hasn't any, and passwd then takes
    // the next two lines, so leave it out when it's empty.
    const old = if (am_root) "" else gui.getText(old_entry);
    const typed = std.fmt.bufPrint(&input, "{s}{s}{s}\n{s}\n", .{ old, if (old.len > 0) "\n" else "", new, new }) catch return;
    var said: [512]u8 = undefined;
    // Unlocked (through sudo), "your" password is still the person's, not root's.
    var who_buf: [64]u8 = undefined;
    const who: ?[*:0]const u8 = if (!am_root) null else rt.cstr(&who_buf, rt.getenv("SUDO_USER") orelse "root");
    const argv = [_:null]?[*:0]const u8{ "/bin/passwd", who, null };
    gui.setText(pass_status, runWith(&argv, typed, &said) orelse if (new.len == 0) "Removed: anyone can log in as you." else "Changed.");
    for ([_]*gui.Widget{ old_entry, new_entry, again_entry }) |e| gui.setText(e, "");
}

fn addPerson(_: *gui.App, _: ?*anyopaque) void {
    var name_buf: [64]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{std.mem.trim(u8, gui.getText(person_entry), " ")}, 0) catch return;
    if (name.len == 0) return gui.setText(person_status, "They need a name.");
    var said: [512]u8 = undefined;
    const add = [_:null]?[*:0]const u8{ "/bin/useradd", name.ptr, null };
    if (runWith(&add, "", &said)) |why| return gui.setText(person_status, why);
    const pass = gui.getText(person_pass);
    if (pass.len > 0) {
        var input: [600]u8 = undefined;
        defer std.crypto.secureZero(u8, &input);
        const typed = std.fmt.bufPrint(&input, "{s}\n{s}\n", .{ pass, pass }) catch return;
        const set = [_:null]?[*:0]const u8{ "/bin/passwd", name.ptr, null };
        if (runWith(&set, typed, &said)) |why| return gui.setText(person_status, why);
    }
    var t: [128]u8 = undefined;
    gui.setText(person_status, std.fmt.bufPrint(&t, "{s} can log in now{s}.", .{ name, if (pass.len > 0) "" else " (no password)" }) catch "");
    gui.setText(person_entry, "");
    gui.setText(person_pass, "");
}

/// Settings again, as root, once the password is given, in place of this window.
fn unlock(app: *gui.App, _: ?*anyopaque) void {
    const pid = sys.syscall0(sys.nr.fork);
    if (pid == 0) {
        // (A child that ends straight away, so nobody has to wait for the new one.)
        if (sys.syscall0(sys.nr.fork) != 0) sys.exit(0);
        const argv = [_:null]?[*:0]const u8{ "admin", "settings", null };
        _ = sys.syscall3(sys.nr.execve, @intFromPtr("/bin/admin"), @intFromPtr(&argv), @intFromPtr(rt.environ));
        sys.exit(127);
    }
    if (sys.check(pid) == .err) return;
    var status: i32 = 0;
    _ = sys.syscall4(sys.nr.wait4, pid, @intFromPtr(&status), 0, 0);
    app.exit();
}

fn startChanged(_: *gui.App, _: ?*anyopaque) void {
    lumenconf.load();
    lumenconf.autostart = start_toggle.kind.toggle.on;
    lumenconf.save();
}

fn showPage(app: *gui.App, ctx: ?*anyopaque) void {
    const page: **gui.Widget = @ptrCast(@alignCast(ctx.?));
    app.setChildren(page_box, &.{page.*});
}

fn row(app: *gui.App, label: []const u8, w: *gui.Widget) *gui.Widget {
    const l = app.label(label, .{ .dim = true });
    w.expand = true;
    return app.hbox(.{ .spacing = 10 }, &.{ l, w });
}

pub fn main(_: rt.Args) u8 {
    const app = gui.App.init("Settings") orelse {
        rt.err.write("settings: can't open a window\n");
        return 1;
    };
    var buf: [65536]u8 = undefined;
    var t: [256]u8 = undefined;

    // About.
    var uts: [6][65]u8 = undefined;
    _ = sys.syscall1(sys.nr.uname, @intFromPtr(&uts));
    const system = app.label(std.fmt.bufPrint(&t, "{s} {s}", .{ std.mem.sliceTo(&uts[0], 0), std.mem.sliceTo(&uts[2], 0) }) catch "Kite", .{ .size = 18 });
    const cpuinfo = readFile("/proc/cpuinfo", &buf);
    var cpus: usize = 0;
    var lines = std.mem.splitScalar(u8, cpuinfo, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "processor")) cpus += 1;
    }
    var t2: [256]u8 = undefined;
    const cpu = app.label(std.fmt.bufPrint(&t2, "{s}, {d} CPU{s}", .{ infoField(cpuinfo, "model name"), cpus, if (cpus == 1) "" else "s" }) catch "", .{});
    var mbuf: [2048]u8 = undefined;
    const meminfo = readFile("/proc/meminfo", &mbuf);
    var t3: [96]u8 = undefined;
    const kib = std.fmt.parseInt(u64, std.mem.trimEnd(u8, infoField(meminfo, "MemTotal"), " kB"), 10) catch 0;
    const mem = app.label(std.fmt.bufPrint(&t3, "{d} MiB of memory", .{kib / 1024}) catch "", .{});
    up_label = app.label("", .{ .dim = true });
    clock_label = app.label("", .{ .dim = true });

    // Network.
    ip_entry = app.entry("10.0.2.15");
    mask_entry = app.entry("255.255.255.0");
    gw_entry = app.entry("10.0.2.2");
    dns_entry = app.entry("10.0.2.3");
    net_status = app.label("", .{ .dim = true });

    // Name.
    name_entry = app.entry("kite");
    var hbuf: [80]u8 = undefined;
    gui.setText(name_entry, std.mem.trim(u8, readFile("/proc/sys/kernel/hostname", &hbuf), " \n"));
    name_status = app.label("", .{ .dim = true });

    // Accounts.
    am_root = sys.syscall0(102) == 0;
    old_entry = app.secretEntry("");
    new_entry = app.secretEntry("");
    again_entry = app.secretEntry("");
    pass_status = app.label("", .{ .dim = true });
    person_entry = app.entry("a short name, like ada");
    person_pass = app.secretEntry("");
    person_status = app.label("", .{ .dim = true });
    lumenconf.load();
    start_toggle = app.toggle(lumenconf.autostart, .{ .f = startChanged });

    const about = app.vbox(.{ .spacing = 8, .expand = true }, &.{
        app.label("About this computer", .{ .size = 15, .dim = true }),
        system,
        cpu,
        mem,
        up_label,
        clock_label,
        app.separator(),
        app.label("Computer name", .{ .size = 15, .dim = true }),
        name_entry,
        app.hbox(.{ .spacing = 8 }, &.{ name_status, app.spacer(), app.button("Rename", .{ .f = applyName }) }),
    });
    const network = app.vbox(.{ .spacing = 8, .expand = true }, &.{
        app.label("Network", .{ .size = 15, .dim = true }),
        row(app, "Address", ip_entry),
        row(app, "Netmask", mask_entry),
        row(app, "Gateway", gw_entry),
        row(app, "DNS server", dns_entry),
        app.hbox(.{ .spacing = 8 }, &.{ net_status, app.spacer(), app.suggestedButton("Apply", .{ .f = applyNetwork }) }),
    });
    const password = app.vbox(.{ .spacing = 8, .expand = true }, &.{
        app.label("Your password", .{ .size = 15, .dim = true }),
        if (am_root) app.label("New password, twice (nothing: no password):", .{ .dim = true }) else row(app, "Current", old_entry),
        row(app, "New", new_entry),
        row(app, "Again", again_entry),
        app.hbox(.{ .spacing = 8 }, &.{ pass_status, app.spacer(), app.suggestedButton("Change", .{ .f = changePassword }) }),
    });
    const others = if (am_root) app.vbox(.{ .spacing = 8, .expand = true }, &.{
        app.separator(),
        app.label("Add someone", .{ .size = 15, .dim = true }),
        row(app, "Name", person_entry),
        row(app, "Password", person_pass),
        app.hbox(.{ .spacing = 8 }, &.{ person_status, app.spacer(), app.button("Add", .{ .f = addPerson }) }),
        app.separator(),
        app.hbox(.{ .spacing = 12 }, &.{ start_toggle, app.label("Start with the login screen", .{}) }),
    }) else app.vbox(.{ .spacing = 8, .expand = true }, &.{
        app.separator(),
        app.label("The network, the name and people's accounts", .{ .dim = true }),
        app.label("are for an administrator to change.", .{ .dim = true }),
        app.hbox(.{}, &.{ app.spacer(), app.button("Unlock…", .{ .f = unlock }) }),
    });
    const accounts = app.vbox(.{ .spacing = 8, .expand = true }, &.{ password, others });
    const root = app.vbox(.{ .padding = 22, .spacing = 14 }, &.{
        app.label("Settings", .{ .size = 22 }),
        app.hbox(.{ .spacing = 24 }, &.{ about, app.separator(), network, app.separator(), accounts }),
    });
    // On a screen too small for all of it, a page at a time.
    pages = .{ about, network, password, others };
    page_box = app.vbox(.{ .expand = true }, &.{about});
    var tabs: [pages.len]*gui.Widget = undefined;
    for (&tabs, [_][]const u8{ "Computer", "Network", "Password", if (am_root) "People" else "More" }, &pages) |*tab, name, *page|
        tab.* = app.button(name, .{ .f = showPage, .ctx = @ptrCast(page) });
    app.small = app.vbox(.{ .padding = 16, .spacing = 14 }, &.{ app.hbox(.{ .spacing = 8 }, &tabs), page_box });
    showNetwork();
    tick(app, null);
    app.every(1000, .{ .f = tick });
    return app.run(root, 1120, 0);
}
