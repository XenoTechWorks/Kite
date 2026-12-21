//! greeter: the login screen, and what looks after the desktop once somebody is in.
//!
//! init starts it, as root. It shows who can log in, checks the password (lib/accounts.zig), and
//! starts Lumen as that person, with their own environment and runtime folder (/run/user/UID).
//! Its own window stays where it is, under Lumen's, so when Lumen ends (logging out) the login
//! screen is simply there again; whatever the session left running is ended first.
//!
//! On the ISO, as long as there's only root without a password, there's nobody to log in as: the
//! card asks instead whether to try Kite (Lumen, as root) or to install it (install.zig, in a window
//! over this screen).
//!
//! While somebody is logged in it listens to Lumen (lumen/session.zig): to lock the screen, which
//! puts this same screen over everything until their password is given, and to restart or switch
//! off the computer, which takes root.

const std = @import("std");
const rt = @import("lib/rt.zig");
const gui = @import("lib/gui.zig");
const accounts = @import("lib/accounts.zig");
const file = @import("lib/file.zig");
const lumenconf = @import("lib/lumenconf.zig");
const power = @import("lib/power.zig");
const tz = @import("lib/tz.zig");
const os = @import("lib/wayland/os.zig");
const wallpaper = @import("lumen/wallpaper.zig");
const glass = @import("lumen/glass.zig");
const session = @import("lumen/session.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const Rect = gui.Rect;
const gpa = std.heap.page_allocator;

const text = 0xf4f6fa;
const dim = 0xb4bdcc;
const faint = 0x8994a6;
const bad = 0xff9a9a;

const card_w = 340;
const card_h = 296;

var font: *gui.Font = undefined;

// ---- who can log in ----

const max_people = 16;
var passwd: []u8 = &.{};
var people_buf: [max_people]accounts.Account = undefined;
var people: []accounts.Account = people_buf[0..0];
/// Which of them is chosen.
var chosen: usize = 0;
var last_name: [32]u8 = undefined;
var last_len: usize = 0;
/// Started from the ISO, with nobody but root (and no password): offer to try or install.
var welcoming = false;

/// Reads the accounts again (there may be new ones), keeping the chosen one chosen. People come
/// first, root last.
fn readPeople() void {
    gpa.free(passwd);
    passwd = accounts.readOrEmpty(accounts.passwd_path);
    var n: usize = 0;
    for ([_]bool{ false, true }) |roots| {
        var it = accounts.iterate(passwd);
        while (it.next()) |a| {
            if (n == max_people or (a.uid == 0) != roots or !a.forPeople() or accounts.lock(a.name) == .shut) continue;
            people_buf[n] = a;
            n += 1;
        }
    }
    people = people_buf[0..n];
    chosen = 0;
    for (people, 0..) |a, i| {
        if (std.mem.eql(u8, a.name, last_name[0..last_len])) chosen = i;
    }
    welcoming = people.len == 1 and people[0].uid == 0 and accounts.lock(people[0].name) == .open and !file.rootOnDisk();
}

/// Remembers who is chosen, by name (the list may change).
fn remember() void {
    const name = people[chosen].name;
    last_len = @min(name.len, last_name.len);
    @memcpy(last_name[0..last_len], name[0..last_len]);
}

/// A number that changes when the accounts or their passwords do.
fn accountsMark() u64 {
    var h = std.hash.Wyhash.init(0);
    for ([_][*:0]const u8{ accounts.passwd_path, accounts.shadow_path }) |p| {
        const t = accounts.readOrEmpty(p);
        defer gpa.free(t);
        h.update(t);
    }
    return h.final();
}

// ---- a screen: the login screen, or (over everything) the locked one ----

const Screen = struct {
    win: gui.Window,
    /// What doesn't change while typing: the wallpaper and the glass card on it.
    back: gui.Canvas,
    locked: bool,
    /// The name of whose wallpaper `back` has.
    back_of: [32]u8 = undefined,
    back_len: usize = 0,
    password: [128]u8 = undefined,
    len: usize = 0,
    message: []const u8 = "",
    /// Waiting for the password to be checked, or for the desktop.
    busy: bool = false,
    hover: Hit = .none,
    /// Restart or shut down, clicked once: it happens on the second click.
    armed: Hit = .none,
    minute: i64 = -1,
    /// Which of Try Kite and Install Kite Enter would press.
    picked: Hit = .go,

    const Hit = union(enum) { none, go, install, restart, off, person: usize };

    /// Whether it asks "try or install?" instead of for a password.
    fn welcomes(s: *const Screen) bool {
        return welcoming and !s.locked;
    }

    fn open(locked: bool) ?Screen {
        var w = gui.Window.openKernel("Login", 64, 64) orelse return null;
        const size = w.screenSize();
        if (!w.setRole(if (locked) .lock else .desktop, 0, 0, size.w, size.h, 0)) {
            w.close();
            return null;
        }
        const back = gui.Canvas.init(w.canvas.w, w.canvas.h) orelse return null;
        return .{ .win = w, .back = back, .locked = locked };
    }

    fn close(s: *Screen) void {
        std.crypto.secureZero(u8, &s.password);
        s.back.deinit();
        s.win.canvas.deinit();
        s.win.close();
    }

    /// A low screen (640x480, 800x600): a smaller clock, and everything closer together.
    fn low(s: *const Screen) bool {
        return s.win.canvas.h < 660;
    }

    fn cardRect(s: *const Screen) Rect {
        const w: i32 = @intCast(s.win.canvas.w);
        const h: i32 = @intCast(s.win.canvas.h);
        return .{ .x = @divTrunc(w - card_w, 2), .y = @divTrunc(h - card_h, 2) + @as(i32, if (s.low()) -8 else 40), .w = card_w, .h = card_h };
    }

    fn fieldRect(s: *const Screen) Rect {
        const c = s.cardRect();
        return .{ .x = c.x + 36, .y = c.y + 164, .w = c.w - 72, .h = 38 };
    }

    fn goRect(s: *const Screen) Rect {
        const c = s.cardRect();
        if (s.welcomes()) return .{ .x = c.x + 36, .y = c.y + 104, .w = c.w - 72, .h = 44 };
        return .{ .x = c.x + 36, .y = c.y + 214, .w = c.w - 72, .h = 38 };
    }

    fn installRect(s: *const Screen) Rect {
        const c = s.cardRect();
        return .{ .x = c.x + 36, .y = c.y + 194, .w = c.w - 72, .h = 44 };
    }

    fn powerRect(s: *const Screen, which: Hit) Rect {
        const w: i32 = @intCast(s.win.canvas.w);
        const h: i32 = @intCast(s.win.canvas.h);
        return .{ .x = w - (if (which == .off) @as(i32, 140) else 276), .y = h - @as(i32, if (s.low()) 44 else 56), .w = 124, .h = 34 };
    }

    /// Where the others who can log in are: a row of names under the card.
    fn personRect(s: *const Screen, i: usize) Rect {
        const each = 132;
        const n: i32 = @intCast(people.len);
        const c = s.cardRect();
        const x0 = @divTrunc(@as(i32, @intCast(s.win.canvas.w)) - n * each + 12, 2);
        return .{ .x = x0 + @as(i32, @intCast(i)) * each, .y = c.bottom() + @as(i32, if (s.low()) 8 else 22), .w = each - 12, .h = 40 };
    }

    fn hitAt(s: *const Screen, x: i32, y: i32) Hit {
        if (s.goRect().contains(x, y)) return .go;
        if (s.welcomes() and s.installRect().contains(x, y)) return .install;
        if (s.locked) return .none;
        if (s.powerRect(.restart).contains(x, y)) return .restart;
        if (s.powerRect(.off).contains(x, y)) return .off;
        if (people.len > 1) {
            for (0..people.len) |i| {
                if (s.personRect(i).contains(x, y)) return .{ .person = i };
            }
        }
        return .none;
    }

    fn centered(s: *Screen, size: f32, y: i32, str: []const u8, color: u32) void {
        const c = &s.win.canvas;
        const x = (@as(f32, @floatFromInt(c.w)) - gui.measure(font, size, str)) / 2;
        _ = c.text(font, size, x + 1, y + 1, str, 0x0a0d14);
        _ = c.text(font, size, x, y, str, color);
    }

    fn label(s: *Screen, size: f32, r: Rect, str: []const u8, color: u32) void {
        const c = &s.win.canvas;
        const x = @as(f32, @floatFromInt(r.x)) + (@as(f32, @floatFromInt(r.w)) - gui.measure(font, size, str)) / 2;
        _ = c.text(font, size, x, r.y + @divTrunc(r.h, 2) + @as(i32, @intFromFloat(size * 0.36)), str, color);
    }

    /// The wallpaper of the person chosen, with the card's glass on it.
    fn paintBack(s: *Screen) void {
        const who = if (people.len > 0) people[chosen] else null;
        const name = if (who) |a| a.name else "";
        if (s.back_len != 0 and std.mem.eql(u8, name, s.back_of[0..s.back_len])) return;
        s.back_len = @min(name.len, s.back_of.len);
        @memcpy(s.back_of[0..s.back_len], name[0..s.back_len]);
        lumenconf.loadFrom(if (who) |a| a.home else "/root");
        // (Windows over this screen, such as the installer's, get frames like Lumen's.)
        s.win.setTheme(gui.FrameColors.of(lumenconf.light_titles, lumenconf.colors[lumenconf.color].top));
        wallpaper.paint(&s.back);
        const r = s.cardRect();
        var card = gui.Canvas.init(card_w, card_h) orelse return;
        defer card.deinit();
        glass.frost(&card, s.back.pixels, s.back.w, r.x, r.y, .{ .tint = 0x10151f, .strength = 140, .radius = 12 });
        var y: i32 = 0;
        while (y < card_h) : (y += 1) {
            var x: i32 = 0;
            while (x < card_w) : (x += 1) {
                const cover = glass.coverage(.{ .x = 0, .y = 0, .w = card_w, .h = card_h }, 18, x, y);
                if (cover > 0) s.back.blend(r.x + x, r.y + y, card.pixels[@intCast(y * card_w + x)], @intFromFloat(cover * 255));
            }
        }
        glass.outline(&s.back, r, 18, 0xffffff, 46);
    }

    fn draw(s: *Screen) void {
        s.paintBack();
        const c = &s.win.canvas;
        @memcpy(c.pixels, s.back.pixels);
        const card = s.cardRect();

        // The time and the date, on the wall (the kernel's clock is UTC; tz.zig).
        var ts: [2]i64 = .{ 0, 0 };
        _ = sys.syscall2(sys.nr.clock_gettime, 0, @intFromPtr(&ts));
        s.minute = @divTrunc(ts[0], 60);
        const wall_minute = @divTrunc(tz.local(ts[0]), 60);
        var buf: [96]u8 = undefined;
        const day_minutes: u32 = @intCast(@mod(wall_minute, 1440));
        const hour = day_minutes / 60;
        const clock = if (lumenconf.clock24)
            std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}", .{ hour, day_minutes % 60 }) catch ""
        else
            std.fmt.bufPrint(&buf, "{d}:{d:0>2} {s}", .{ (hour + 11) % 12 + 1, day_minutes % 60, if (hour < 12) "AM" else "PM" }) catch "";
        const date_up: i32 = if (s.low()) 16 else 48;
        s.centered(if (s.low()) 40 else 76, card.y - date_up - @as(i32, if (s.low()) 26 else 36), clock, text);
        s.centered(if (s.low()) 15 else 18, card.y - date_up, dateText(&buf, @intCast(@divTrunc(wall_minute, 1440))), dim);

        if (people.len == 0) {
            s.label(15, card, "Nobody can log in here.", text);
            return s.win.present();
        }
        if (s.welcomes()) {
            s.drawWelcome(card);
            s.drawPower();
            return s.win.present();
        }
        const who = people[chosen];
        const accent = lumenconf.colors[lumenconf.color];

        // Who: the first letter of their name in a circle, and the name.
        const cx: f32 = @floatFromInt(card.x + card_w / 2);
        c.circle(cx, @floatFromInt(card.y + 70), 37, gui.mix(0xffffff, accent.bottom, 90));
        c.circle(cx, @floatFromInt(card.y + 70), 35, accent.top);
        const letter = [1]u8{std.ascii.toUpper(who.title[0])};
        s.label(34, .{ .x = card.x, .y = card.y + 48, .w = card_w, .h = 44 }, &letter, 0xffffff);
        s.label(20, .{ .x = card.x, .y = card.y + 116, .w = card_w, .h = 30 }, who.title, text);

        const field = s.fieldRect();
        const needs = accounts.lock(who.name) == .password;
        if (needs) {
            glass.tint(c, field, 9, 0x05070c, 150);
            glass.outline(c, field, 9, if (s.message.len > 0) bad else 0xffffff, 80);
            if (s.len == 0) {
                _ = c.text(font, 14, @floatFromInt(field.x + 14), field.y + 24, "Password", faint);
            }
            // A dot for each letter (the last ones, when there are more than fit).
            const fits: usize = @intCast(@divTrunc(field.w - 30, 12));
            const dots = @min(s.len, fits);
            for (0..dots) |i| c.circle(@floatFromInt(field.x + 19 + @as(i32, @intCast(i)) * 12), @floatFromInt(field.y + 19), 3.4, text);
            if (!s.busy) c.rect(.{ .x = field.x + 14 + @as(i32, @intCast(dots)) * 12, .y = field.y + 10, .w = 1, .h = 18 }, text);
        } else {
            s.label(13, field, "No password is set for this account.", dim);
        }

        const go = s.goRect();
        c.roundRect(go, 9, gui.mix(0xffffff, accent.top, if (s.hover == .go) 50 else 22));
        s.label(15, go, if (s.busy) "One moment…" else if (s.locked) "Unlock" else "Log In", 0xffffff);
        if (s.message.len > 0) s.label(13, .{ .x = card.x, .y = card.bottom() - 40, .w = card_w, .h = 30 }, s.message, bad);

        if (!s.locked) {
            if (people.len > 1) {
                for (people, 0..) |a, i| {
                    const r = s.personRect(i);
                    const here = s.hover == .person and s.hover.person == i;
                    glass.tint(c, r, 10, if (i == chosen) accent.top else 0x0c1018, if (i == chosen) 220 else if (here) 170 else 120);
                    if (i == chosen) glass.outline(c, r, 10, 0xffffff, 150);
                    var nb: [64]u8 = undefined;
                    s.label(14, r, fit(&nb, a.title, 14, r.w - 16), text);
                }
            }
            s.drawPower();
        } else {
            s.centered(13, card.bottom() + 34, "Locked", dim);
        }
        s.win.present();
    }

    /// Restart and Shut Down, in the corner.
    fn drawPower(s: *Screen) void {
        const c = &s.win.canvas;
        for ([_]Hit{ .restart, .off }, [_][]const u8{ "Restart", "Shut Down" }) |h, name| {
            const r = s.powerRect(h);
            const sure = std.meta.activeTag(s.armed) == std.meta.activeTag(h);
            const here = std.meta.activeTag(s.hover) == std.meta.activeTag(h);
            glass.tint(c, r, 10, if (sure) 0xb04040 else 0x0c1018, if (sure) 230 else if (here) 190 else 130);
            s.label(14, r, if (sure) "Click again" else name, text);
        }
    }

    /// "Try Kite" and "Install Kite", each with what it does.
    fn drawWelcome(s: *Screen, card: Rect) void {
        const c = &s.win.canvas;
        const accent = lumenconf.colors[lumenconf.color];
        s.label(24, .{ .x = card.x, .y = card.y + 22, .w = card_w, .h = 34 }, "Welcome to Kite", text);
        s.label(13, .{ .x = card.x, .y = card.y + 60, .w = card_w, .h = 24 }, if (s.message.len > 0) s.message else "Try it first, or put it on this computer.", if (s.message.len > 0) bad else dim);
        const installing = installer_pid != 0;
        for (
            [_]Hit{ .go, .install },
            [_]Rect{ s.goRect(), s.installRect() },
            [_][]const u8{ if (s.busy) "One moment…" else "Try Kite", if (installing) "The installer is open" else "Install Kite" },
            [_][]const u8{ "Runs from memory. Nothing is installed.", "Goes on a disk, with an account for you." },
        ) |h, r, name, about| {
            const here = std.meta.eql(s.hover, h);
            if (h == .go) {
                c.roundRect(r, 9, gui.mix(0xffffff, accent.top, if (here) 50 else 22));
            } else {
                glass.tint(c, r, 9, 0x05070c, if (here) 190 else 130);
            }
            glass.outline(c, r, 9, 0xffffff, if (std.meta.eql(s.picked, h)) 200 else 60);
            s.label(16, r, name, if (installing) dim else 0xffffff);
            s.label(12, .{ .x = card.x, .y = r.bottom() + 4, .w = card_w, .h = 22 }, about, dim);
        }
    }

    /// One event. True when the password (if there is one) was given and is right.
    fn handle(s: *Screen, e: gui.Event) bool {
        if (installer_pid != 0 and !s.locked) {
            // The installer has the floor: a click beside its window only brings it forward.
            if (e == .press) showInstaller(&s.win);
            return false;
        }
        switch (e) {
            .motion => |m| {
                const h = s.hitAt(m.x, m.y);
                if (!std.meta.eql(h, s.hover)) {
                    s.hover = h;
                    if (h == .none) s.armed = .none;
                    s.draw();
                }
            },
            .press => |p| if (p.button == 1) return s.click(s.hitAt(p.x, p.y)),
            .key => |k| return s.key(k),
            else => {},
        }
        return false;
    }

    fn click(s: *Screen, h: Hit) bool {
        const was = s.armed;
        s.armed = .none;
        switch (h) {
            .go => return s.submit(),
            .install => s.install(),
            .person => |i| s.choose(i),
            .restart, .off => {
                if (std.meta.activeTag(was) == std.meta.activeTag(h)) leave(if (h == .off) .off else .restart);
                s.armed = h;
                s.draw();
            },
            .none => if (was != .none) s.draw(),
        }
        return false;
    }

    fn choose(s: *Screen, i: usize) void {
        if (s.locked or i >= people.len) return;
        chosen = i;
        remember();
        s.len = 0;
        s.message = "";
        s.draw();
    }

    fn key(s: *Screen, k: gui.Key) bool {
        if (people.len == 0) return false;
        if (s.welcomes()) {
            switch (k.code) {
                13 => if (s.picked == .install) s.install() else return s.submit(),
                9, gui.Key.up, gui.Key.down, gui.Key.left, gui.Key.right => {
                    s.picked = if (s.picked == .install) .go else .install;
                    s.draw();
                },
                else => {},
            }
            return false;
        }
        switch (k.code) {
            13 => return s.submit(),
            8, 127 => s.len -|= 1,
            27 => s.len = 0,
            21 => s.len = 0, // Ctrl+U
            9, gui.Key.right, gui.Key.down => return s.step(1),
            gui.Key.left, gui.Key.up => return s.step(people.len - 1),
            else => {
                if (k.ctrl or k.code < 32 or k.code > 126 or s.len == s.password.len) return false;
                s.password[s.len] = @intCast(k.code);
                s.len += 1;
            },
        }
        s.message = "";
        s.draw();
        return false;
    }

    fn step(s: *Screen, by: usize) bool {
        if (people.len > 1) s.choose((chosen + by) % people.len);
        return false;
    }

    fn submit(s: *Screen) bool {
        if (people.len == 0) return false;
        const who = people[chosen];
        s.busy = true;
        s.draw();
        const ok = accounts.check(who.name, s.password[0..s.len]);
        std.crypto.secureZero(u8, &s.password);
        s.len = 0;
        if (ok) return true;
        sleep(1000); // guessing should take long
        while (s.win.pending()) _ = s.win.next(0); // what was typed meanwhile
        s.busy = false;
        s.message = "That isn't the right password.";
        s.draw();
        return false;
    }

    fn install(s: *Screen) void {
        s.message = if (startInstaller()) "" else "The installer couldn't start.";
        s.hover = .none;
        s.draw();
    }

    /// Redraws when the clock's minute has turned.
    fn tick(s: *Screen) void {
        var ts: [2]i64 = .{ 0, 0 };
        _ = sys.syscall2(sys.nr.clock_gettime, 0, @intFromPtr(&ts));
        if (@divTrunc(ts[0], 60) != s.minute) s.draw();
    }
};

fn sleep(ms: usize) void {
    const ts = [2]usize{ ms / 1000, ms % 1000 * 1_000_000 };
    _ = sys.syscall2(sys.nr.nanosleep, @intFromPtr(&ts), 0);
}

/// `str` cut to `width` pixels, with "…" when it had to be.
fn fit(buf: []u8, str: []const u8, size: f32, width: i32) []const u8 {
    const room: f32 = @floatFromInt(width);
    if (gui.measure(font, size, str) <= room) return str;
    var n = @min(str.len, buf.len - 3);
    while (n > 0) : (n -= 1) {
        const t = std.fmt.bufPrint(buf, "{s}…", .{str[0..n]}) catch return "";
        if (gui.measure(font, size, t) <= room) return t;
    }
    return "";
}

/// "Monday 14 December", for a day counted from 1970.
fn dateText(buf: []u8, days: u64) []const u8 {
    const weekdays = [_][]const u8{ "Thursday", "Friday", "Saturday", "Sunday", "Monday", "Tuesday", "Wednesday" };
    const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
    const year_day = (std.time.epoch.EpochDay{ .day = @intCast(days) }).calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{s} {d} {s}", .{
        weekdays[days % 7],
        @as(u32, month_day.day_index) + 1,
        months[month_day.month.numeric() - 1],
    }) catch "";
}

// ---- the session ----

/// Ends everything and restarts or switches off.
fn leave(action: power.Action) void {
    power.endChildren();
    power.now(action);
}

/// The installer's pid, while it's open over the login screen.
var installer_pid: u32 = 0;

/// Opens the installer's window. (It runs as root, as this does; Restart Now in it restarts.)
fn startInstaller() bool {
    if (installer_pid != 0) return true;
    const pid = sys.syscall0(sys.nr.fork);
    if (pid == 0) {
        _ = sys.syscall0(112); // setsid
        var env: accounts.Env = undefined;
        env.init(people[chosen]);
        const argv = [_:null]?[*:0]const u8{ "/bin/install", null };
        _ = sys.syscall3(sys.nr.execve, @intFromPtr(argv[0].?), @intFromPtr(&argv), @intFromPtr(&env.vars));
        sys.exit(127);
    }
    switch (sys.check(pid)) {
        .ok => |p| installer_pid = @intCast(p),
        .err => return false,
    }
    return true;
}

/// Brings the installer's window to the front, also when it was minimized (there's no taskbar
/// here to bring it back with).
fn showInstaller(w: *gui.Window) void {
    var windows: [8]gui.Listed = undefined;
    const n = w.list(&windows);
    if (n > 0) w.activate(windows[n - 1].id);
}

/// Starts Lumen as `a`. Its pid, and the pipe it talks to us through.
fn start(a: accounts.Account) ?struct { pid: u32, from: i32 } {
    // A folder for the session's sockets that nobody else can look into.
    var dir_buf: [64]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "/run/user/{d}", .{a.uid}, 0) catch return null;
    file.makePath(dir);
    _ = sys.syscall3(92, @intFromPtr(dir.ptr), a.uid, a.gid); // chown
    _ = sys.syscall2(90, @intFromPtr(dir.ptr), 0o700); // chmod
    const pipe = os.pipe() orelse return null;
    const pid = sys.syscall0(sys.nr.fork);
    if (pid == 0) {
        _ = sys.syscall0(112); // setsid
        _ = sys.syscall2(sys.nr.dup2, @intCast(pipe[1]), session.fd);
        _ = sys.syscall3(72, session.fd, 2, 0); // fcntl(F_SETFD): stays open in Lumen
        if (!accounts.become(a)) sys.exit(126);
        var home: [300]u8 = undefined;
        if (rt.cstr(&home, a.home)) |h| _ = sys.syscall1(sys.nr.chdir, @intFromPtr(h));
        var env: accounts.Env = undefined;
        env.init(a);
        var run_buf: [96]u8 = undefined;
        env.add(std.fmt.bufPrintSentinel(&run_buf, "XDG_RUNTIME_DIR={s}", .{dir}, 0) catch sys.exit(126));
        env.add(session.variable);
        const argv = [_:null]?[*:0]const u8{ "/bin/lumen", null };
        _ = sys.syscall3(sys.nr.execve, @intFromPtr(argv[0].?), @intFromPtr(&argv), @intFromPtr(&env.vars));
        sys.exit(127);
    }
    sys.close(pipe[1]);
    switch (sys.check(pid)) {
        .ok => |p| return .{ .pid = @intCast(p), .from = pipe[0] },
        .err => {
            sys.close(pipe[0]);
            return null;
        },
    }
}

/// Runs a session from start to finish. Whether the desktop ever came up.
fn run(a: accounts.Account) bool {
    const s = start(a) orelse return false;
    defer sys.close(s.from);
    var ready = false;
    var lock: ?Screen = null;
    defer if (lock) |*l| l.close();
    var line: [64]u8 = undefined;
    var len: usize = 0;
    var ended = false;
    while (!ended) {
        var fds = [2]os.PollFd{
            .{ .fd = s.from, .events = os.POLLIN },
            .{ .fd = if (lock) |l| l.win.fd else -1, .events = os.POLLIN },
        };
        _ = os.poll(&fds, 1000);
        while (power.reap()) |pid| ended = ended or pid == s.pid;

        if (fds[0].revents & os.POLLIN != 0) switch (sys.read(s.from, line[len..])) {
            .ok => |got| {
                len += got;
                while (std.mem.indexOfScalar(u8, line[0..len], '\n')) |nl| {
                    const word = session.parse(line[0..nl]);
                    std.mem.copyForwards(u8, line[0 .. len - nl - 1], line[nl + 1 .. len]);
                    len -= nl + 1;
                    switch (word orelse continue) {
                        .ready => ready = true,
                        .lock => if (lock == null) {
                            lock = Screen.open(true);
                            if (lock) |*l| l.draw();
                        },
                        .restart => leave(.restart),
                        .shutdown => leave(.off),
                    }
                }
                if (len == line.len) len = 0; // not something Lumen says
            },
            .err => {},
        };
        if (lock) |*l| {
            var open = false;
            while (!open and l.win.pending()) open = l.handle(l.win.next(0) orelse break);
            if (open) {
                l.close();
                lock = null;
            } else l.tick();
        }
    }
    power.endChildren();
    return ready;
}

pub fn main(_: rt.Args) u8 {
    if (sys.syscall0(107) != 0) {
        rt.err.write("greeter: the login screen is for init (root) to start\n");
        return 1;
    }
    power.adoptOrphans();
    font = gui.Font.load(gui.theme.font_path) orelse {
        rt.err.write("greeter: can't load the font\n");
        return 1;
    };
    wallpaper.init();
    readPeople();
    var screen = Screen.open(false) orelse {
        rt.err.write("greeter: can't take the screen\n");
        return 1;
    };
    screen.draw();
    var mark = accountsMark();
    while (true) {
        const e = screen.win.next(if (installer_pid != 0) 500 else 5000) orelse return 1;
        while (power.reap()) |pid| {
            if (pid != installer_pid) continue;
            installer_pid = 0; // closed, or "Later"
            screen.draw();
        }
        if (e == .tick) {
            // Somebody new, or a password set, from the command line?
            const now = accountsMark();
            if (now != mark) {
                mark = now;
                readPeople();
                screen.draw();
            } else screen.tick();
            continue;
        }
        if (!screen.handle(e)) continue;

        // In.
        const who = people[chosen];
        remember();
        const worked = run(who);
        // And out again.
        readPeople();
        screen.back_len = 0; // they may have picked another wallpaper
        screen.busy = false;
        screen.hover = .none;
        screen.message = if (worked) "" else "The desktop couldn't start.";
        while (screen.win.pending()) _ = screen.win.next(0);
        screen.draw();
    }
}
