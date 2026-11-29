//! lumen: KernelProject2's Wayland compositor. Programs that speak Wayland (our own, and Linux's:
//! GTK apps, ...) connect to it and show their windows; Lumen puts them on the screen, draws their
//! title bars, and sends them the pointer and keyboard. See lumen/server.zig.
//!
//!     lumen [program args...]    start Lumen and its panel (/bin/panel), then that program
//!     lumen --session            as init starts it: if Lumen can't take the screen, Vela (the
//!                                backup desktop) starts in its place
//!
//! On KernelProject2 Lumen is the desktop window under everything (like Vela; leave Vela first).
//! Anywhere else, or with LUMEN_HEADLESS=1, it draws into memory instead, and reads commands from
//! its standard input (for tests, on a Linux PC too):
//!
//!     motion X Y | press B | release B | scroll N | key C | type TEXT | shot FILE.ppm | quit
//!
//! It listens at $XDG_RUNTIME_DIR/wayland-1 (or /tmp/wayland-1), and starts programs with
//! WAYLAND_DISPLAY and XDG_RUNTIME_DIR set to match.

const std = @import("std");
const rt = @import("lib/rt.zig");
const gui = @import("lib/gui.zig");
const sys = rt.sys;
const os = @import("lib/wayland/os.zig");
const server = @import("lumen/server.zig");
const wallpaper = @import("vela/wallpaper.zig");
const settings = @import("vela/settings.zig");
const desktop = @import("lib/desktop.zig");
const lumenconf = @import("lib/lumenconf.zig");
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

var window: ?gui.Window = null;
var wall: gui.Canvas = undefined;
var panel_env: [130:null]?[*:0]const u8 = undefined;
/// What to do on leaving: back to the command line, or on to Vela.
var then: enum { exit, vela } = .exit;
var headless_canvas: gui.Canvas = undefined;

fn presentWindow(r: gui.Rect) void {
    if (window) |*w| w.presentRect(r);
}

fn presentNothing(_: gui.Rect) void {}

var path_buf: [128]u8 = undefined;
var program_buf: [256]u8 = undefined;
var panel_buf: [256]u8 = undefined;
var env_buf: [2][160]u8 = undefined;
var envp: [128:null]?[*:0]const u8 = undefined;

pub fn main(args: rt.Args) u8 {
    const runtime_dir = args.env("XDG_RUNTIME_DIR") orelse "/tmp";
    const session = args.argv.len > 1 and std.mem.eql(u8, std.mem.span(args.argv[1]), "--session");
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/wayland-1", .{runtime_dir}, 0) catch return 1;

    // The screen: the kernel's, or memory.
    const headless = args.env("LUMEN_HEADLESS") != null or blk: {
        var w = gui.Window.openKernel("Lumen", 64, 64) orelse break :blk true;
        const screen = w.screenSize();
        if (!w.setRole(.desktop, 0, 0, screen.w, screen.h, 0)) {
            w.close();
            break :blk true;
        }
        window = w;
        break :blk false;
    };
    if (headless and session and args.env("LUMEN_HEADLESS") == null) {
        rt.err.write("lumen: can't take the screen; starting Vela instead\n");
        rt.err.flush();
        desktop.run(.vela, args.envp);
        return 1;
    }
    if (headless) {
        headless_canvas = gui.Canvas.init(1280, 800) orelse return 1;
        server.canvas = &headless_canvas;
        server.present = presentNothing;
    } else {
        server.canvas = &window.?.canvas;
        server.present = presentWindow;
    }
    var clip_buf: [256]u8 = undefined;
    if (args.env("LUMEN_CLIPBOARD")) |cp| {
        if (std.fmt.bufPrintSentinel(&clip_buf, "{s}", .{cp}, 0)) |z| server.clipboard_path = z.ptr else |_| {}
    }
    const font_path: [*:0]const u8 = if (args.env("LUMEN_FONT")) |f| (std.fmt.bufPrintSentinel(&env_buf[0], "{s}", .{f}, 0) catch return 1).ptr else gui.theme.font_path;
    server.font = gui.Font.load(font_path);

    // The socket clients connect to.
    os.unlink(path.ptr);
    const listener: i32 = switch (os.socket(os.AF_UNIX, os.SOCK_STREAM | os.SOCK_CLOEXEC | os.SOCK_NONBLOCK, 0)) {
        .ok => |fd| @intCast(fd),
        .err => {
            rt.err.write("lumen: can't make a socket\n");
            return 1;
        },
    };
    if (!os.listenUnix(listener, path)) {
        rt.err.print("lumen: can't listen at {s}\n", .{path});
        return 1;
    }
    rt.err.print("lumen: listening at {s}{s}\n", .{ path, if (headless) " (headless)" else "" });
    rt.err.flush();

    // The wallpaper: Vela's choice (Personalize, or "Next Wallpaper" in the panel's menu).
    settings.load();
    wallpaper.init();
    if (gui.Canvas.init(server.canvas.w, server.canvas.h)) |c| {
        wall = c;
        wallpaper.paint(&wall);
        server.wallpaper = &wall;
    }

    lumenconf.load();
    applyTheme();
    server.damageAll();
    makeEnv(args, runtime_dir);
    // The panel tells Lumen what to do (next wallpaper, switch to Vela, log out) through a pipe:
    // its file descriptor 3.
    const control = os.pipe();
    // The panel (LUMEN_PANEL picks another; "none" for no panel), then the program asked for.
    const panel = args.env("LUMEN_PANEL") orelse "/bin/panel";
    if (!std.mem.eql(u8, panel, "none")) {
        var st: sys.Stat = undefined;
        const pz = std.fmt.bufPrintSentinel(&panel_buf, "{s}", .{panel}, 0) catch "";
        if (pz.len > 0 and sys.stat(pz.ptr, &st) == .ok) {
            var argv = [_:null]?[*:0]const u8{pz.ptr};
            if (control) |p| {
                var n: usize = 0;
                while (envp[n]) |e| : (n += 1) panel_env[n] = e;
                panel_env[n] = "LUMEN_CONTROL=3";
                panel_env[n + 1] = null;
                os.spawnWithFd(&argv, &panel_env, p[1], 3);
            } else os.spawn(&argv, &envp);
        }
    }
    if (args.argv.len > 1 and !session) startProgram(args);

    var stdin_buf: [512]u8 = undefined;
    var stdin_len: usize = 0;
    var last_frame: u32 = 0;
    var last_conf_check: u32 = 0;
    conf_stamp = confStamp();
    var running = true;
    while (running) {
        var fds: [72]os.PollFd = undefined;
        var n: usize = 0;
        fds[n] = .{ .fd = listener, .events = os.POLLIN };
        n += 1;
        const input_fd: i32 = if (window) |w| w.fd else 0;
        fds[n] = .{ .fd = input_fd, .events = os.POLLIN };
        n += 1;
        fds[n] = .{ .fd = if (control) |p| p[0] else -1, .events = os.POLLIN };
        n += 1;
        const first_client = n;
        const clients = server.clientList();
        for (clients) |c| {
            if (n == fds.len) break;
            fds[n] = .{ .fd = c.conn.fd, .events = os.POLLIN | (if (c.conn.out_len > 0) os.POLLOUT else 0) };
            n += 1;
        }

        // Draw at most about 60 times a second.
        const now = os.nowMs();
        var timeout: i32 = 1000;
        if (server.wantsFrame()) {
            const since = now -% last_frame;
            timeout = if (since >= 16) 0 else @intCast(16 - since);
        }
        _ = os.poll(fds[0..n], timeout);

        if (fds[0].revents & os.POLLIN != 0) {
            while (os.accept(listener)) |fd| server.addClient(fd);
        }
        if (fds[1].revents & (os.POLLIN | os.POLLHUP) != 0) {
            if (window) |*w| {
                while (w.pending()) {
                    const e = w.next(0) orelse {
                        running = false;
                        break;
                    };
                    handle(e);
                }
            } else {
                switch (sys.read(0, stdin_buf[stdin_len..])) {
                    .ok => |got| {
                        if (got == 0) running = false;
                        stdin_len += got;
                        while (std.mem.indexOfScalar(u8, stdin_buf[0..stdin_len], '\n')) |nl| {
                            if (!command(stdin_buf[0..nl])) running = false;
                            std.mem.copyForwards(u8, stdin_buf[0 .. stdin_len - nl - 1], stdin_buf[nl + 1 .. stdin_len]);
                            stdin_len -= nl + 1;
                        }
                        if (stdin_len == stdin_buf.len) stdin_len = 0;
                    },
                    .err => running = false,
                }
            }
        }
        if (fds[2].revents & os.POLLIN != 0) {
            var buf: [256]u8 = undefined;
            switch (sys.read(fds[2].fd, &buf)) {
                .ok => |got| {
                    var lines = std.mem.tokenizeScalar(u8, buf[0..got], '\n');
                    while (lines.next()) |line| {
                        if (std.mem.eql(u8, line, "wallpaper next")) nextWallpaper();
                        if (std.mem.eql(u8, line, "switch vela")) {
                            then = .vela;
                            running = false;
                        }
                        if (std.mem.eql(u8, line, "logout")) running = false;
                    }
                },
                .err => {},
            }
        }
        for (fds[first_client..n], 0..) |pfd, i| {
            if (pfd.revents == 0) continue;
            const c = clients[i];
            if (pfd.revents & os.POLLIN != 0) server.readClient(c) else if (pfd.revents & (os.POLLHUP | os.POLLERR) != 0) c.gone = true;
        }

        // Desktop Settings (or Vela's Personalize) changed something: show it.
        if (os.nowMs() -% last_conf_check >= 1000) {
            last_conf_check = os.nowMs();
            const stamp = confStamp();
            if (stamp != conf_stamp) {
                conf_stamp = stamp;
                settings.load();
                lumenconf.load();
                applyTheme();
                if (server.wallpaper != null) wallpaper.paint(&wall);
                server.damageAll();
            }
        }
        if (server.wantsFrame() and os.nowMs() -% last_frame >= 16) {
            last_frame = os.nowMs();
            server.draw();
        }
        server.flushAll();
        os.reap();
    }
    os.unlink(path.ptr);
    if (window) |*w| w.close();
    // Lumen's files close as Vela starts in its place: every client sees it go.
    if (then == .vela) desktop.become(.vela, args.envp);
    return 0;
}

var conf_stamp: i64 = 0;

/// When the settings files last changed (their modification times, added together).
fn confStamp() i64 {
    var total: i64 = 0;
    for ([_][*:0]const u8{ "/root/.config/vela.conf", lumenconf.path }) |p| {
        var st: sys.Stat = undefined;
        if (sys.stat(p, &st) == .ok) total +%= st.mtime *% 1000 +% @divTrunc(st.mtime_ns, 1_000_000);
    }
    return total;
}

fn applyTheme() void {
    server.setTheme(lumenconf.light_titles, settings.colors[settings.color].top);
}

/// Shows the next of the wallpapers (and remembers it, for Vela too).
fn nextWallpaper() void {
    if (wallpaper.choices.len == 0 or server.wallpaper == null) return;
    var i: usize = 0;
    for (wallpaper.choices, 0..) |ch, k| {
        if (std.mem.eql(u8, ch.slug, wallpaper.chosen())) i = k + 1;
    }
    wallpaper.choose(wallpaper.choices[i % wallpaper.choices.len].slug);
    wallpaper.paint(&wall);
    server.damageAll();
}

fn handle(e: gui.Event) void {
    switch (e) {
        .motion => |m| server.pointerMotion(m.x, m.y),
        .press => |p| {
            server.pointerMotion(p.x, p.y);
            server.pointerButton(p.button, true);
        },
        .release => |p| {
            server.pointerMotion(p.x, p.y);
            server.pointerButton(p.button, false);
        },
        .scroll => |s| {
            server.pointerMotion(s.x, s.y);
            server.pointerScroll(s.steps);
        },
        .key => |k| server.key(k.code, k.shift, k.ctrl),
        .resize => server.damageAll(),
        else => {},
    }
}

/// One test command from standard input (headless). False: quit.
fn command(line: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const verb = it.next() orelse return true;
    const a = it.next() orelse "";
    const b = it.next() orelse "";
    const num = struct {
        fn of(s: []const u8) i32 {
            return std.fmt.parseInt(i32, s, 10) catch 0;
        }
    }.of;
    if (std.mem.eql(u8, verb, "quit")) return false;
    if (std.mem.eql(u8, verb, "type") and line.len > 5) {
        for (line[5..]) |ch| server.key(ch, false, false);
        return true;
    }
    if (std.mem.eql(u8, verb, "motion")) server.pointerMotion(num(a), num(b));
    if (std.mem.eql(u8, verb, "press")) server.pointerButton(@intCast(num(a)), true);
    if (std.mem.eql(u8, verb, "release")) server.pointerButton(@intCast(num(a)), false);
    if (std.mem.eql(u8, verb, "scroll")) server.pointerScroll(num(a));
    if (std.mem.eql(u8, verb, "key") and a.len > 0) server.key(if (std.mem.eql(u8, a, "enter")) 13 else a[0], false, false);
    if (std.mem.eql(u8, verb, "shot")) {
        server.draw();
        shot(a);
    }
    return true;
}

/// Saves the screen as a PPM picture.
fn shot(path: []const u8) void {
    var name: [256]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&name, "{s}", .{if (path.len > 0) path else "lumen.ppm"}, 0) catch return;
    const fd: i32 = switch (sys.open(p.ptr, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0o644)) {
        .ok => |f| @intCast(f),
        .err => return,
    };
    defer sys.close(fd);
    const c = server.canvas;
    var head: [32]u8 = undefined;
    _ = sys.write(fd, std.fmt.bufPrint(&head, "P6\n{d} {d}\n255\n", .{ c.w, c.h }) catch return);
    var row: [3 * 4096]u8 = undefined;
    for (0..c.h) |y| {
        for (0..c.w) |x| {
            const px = c.pixels[y * c.w + x];
            row[3 * x] = @truncate(px >> 16);
            row[3 * x + 1] = @truncate(px >> 8);
            row[3 * x + 2] = @truncate(px);
        }
        _ = sys.write(fd, row[0 .. 3 * c.w]);
    }
}

/// The environment programs get: Lumen's own, pointing at Lumen's socket.
fn makeEnv(args: rt.Args, runtime_dir: []const u8) void {
    var n: usize = 0;
    var i: usize = 0;
    while (args.envp[i]) |entry| : (i += 1) {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, "WAYLAND_DISPLAY=") or std.mem.startsWith(u8, s, "XDG_RUNTIME_DIR=")) continue;
        if (n + 3 >= envp.len) break;
        envp[n] = entry;
        n += 1;
    }
    envp[n] = (std.fmt.bufPrintSentinel(&env_buf[0], "WAYLAND_DISPLAY=wayland-1", .{}, 0) catch return).ptr;
    envp[n + 1] = (std.fmt.bufPrintSentinel(&env_buf[1], "XDG_RUNTIME_DIR={s}", .{runtime_dir}, 0) catch return).ptr;
    envp[n + 2] = null;
}

/// Starts the program named on Lumen's command line, inside it.
fn startProgram(args: rt.Args) void {
    // A bare name is a program in /bin.
    var argv: [32:null]?[*:0]const u8 = @splat(null);
    for (args.argv[1..@min(args.argv.len, argv.len)], 0..) |arg, k| argv[k] = arg;
    if (std.mem.indexOfScalar(u8, std.mem.span(args.argv[1]), '/') == null) {
        argv[0] = (std.fmt.bufPrintSentinel(&program_buf, "/bin/{s}", .{std.mem.span(args.argv[1])}, 0) catch return).ptr;
    }
    os.spawn(&argv, &envp);
}
