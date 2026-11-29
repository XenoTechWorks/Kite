//! desktop-settings: Desktop Settings, for Lumen. The wallpaper (shared with Vela), the accent
//! color the window in front's title bar takes (also Vela's), light or dark title bars, and a 24-
//! or 12-hour clock in the panel, and the sound's volume (/dev/mixer). Lumen and the panel pick
//! changes up within a second or so.

const std = @import("std");
const rt = @import("lib/rt.zig");
const gui = @import("lib/gui.zig");
const wallpaper = @import("vela/wallpaper.zig");
const settings = @import("vela/settings.zig");
const lumenconf = @import("lib/lumenconf.zig");
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

var walls: *gui.Widget = undefined;
var accents: *gui.Widget = undefined;
var clock24: *gui.Widget = undefined;
var light: *gui.Widget = undefined;
var status: *gui.Widget = undefined;
var volume: *gui.Widget = undefined;
var volume_label: *gui.Widget = undefined;

const SOUND_MIXER_READ_VOLUME: usize = 0x80044D00;
const SOUND_MIXER_WRITE_VOLUME: usize = 0xC0044D00;

/// The volume through /dev/mixer: read it (set = null), or set it. Null without a sound card.
fn mixer(set: ?u32) ?u32 {
    const fd: i32 = switch (rt.sys.open("/dev/mixer", rt.sys.O_RDWR, 0)) {
        .ok => |f| @intCast(f),
        .err => return null,
    };
    defer rt.sys.close(fd);
    var v: i32 = if (set) |p| @intCast(p * 0x101) else 0;
    const req = if (set != null) SOUND_MIXER_WRITE_VOLUME else SOUND_MIXER_READ_VOLUME;
    if (rt.sys.check(rt.sys.syscall3(rt.sys.nr.ioctl, @bitCast(@as(isize, fd)), req, @intFromPtr(&v))) != .ok) return null;
    return @intCast(v & 0xff);
}

fn volumeChanged(_: *gui.App, _: ?*anyopaque) void {
    const v: u32 = @intFromFloat(volume.kind.slider.value);
    var t: [32]u8 = undefined;
    gui.setText(volume_label, if (mixer(v)) |got| std.fmt.bufPrint(&t, "{d}%", .{got}) catch "" else "no sound card");
}

fn pickedWallpaper(_: *gui.App, _: ?*anyopaque) void {
    const i = gui.selected(walls) orelse return;
    if (i >= wallpaper.choices.len) return;
    wallpaper.choose(wallpaper.choices[i].slug);
    var t: [96]u8 = undefined;
    gui.setText(status, std.fmt.bufPrint(&t, "Wallpaper: {s}", .{wallpaper.choices[i].title}) catch "");
}

fn pickedAccent(_: *gui.App, _: ?*anyopaque) void {
    const i = gui.selected(accents) orelse return;
    if (i >= settings.colors.len) return;
    settings.color = i;
    settings.save();
    var t: [64]u8 = undefined;
    gui.setText(status, std.fmt.bufPrint(&t, "Accent color: {s}", .{settings.colors[i].label}) catch "");
}

fn switched(_: *gui.App, _: ?*anyopaque) void {
    lumenconf.clock24 = clock24.kind.toggle.on;
    lumenconf.light_titles = light.kind.toggle.on;
    lumenconf.save();
    gui.setText(status, "Saved.");
}

pub fn main(_: rt.Args) u8 {
    const app = gui.App.init("Desktop Settings") orelse {
        rt.err.write("desktop-settings: can't open a window\n");
        return 1;
    };
    settings.load();
    wallpaper.init();
    lumenconf.load();

    walls = app.list();
    walls.expand = true;
    var names: [48][]const u8 = undefined;
    for (wallpaper.choices, 0..) |c, i| names[i] = c.title;
    gui.setItems(walls, names[0..wallpaper.choices.len]);
    for (wallpaper.choices, 0..) |c, i| {
        if (std.mem.eql(u8, c.slug, wallpaper.chosen())) walls.kind.list.selected = i;
    }
    walls.kind.list.on_select = .{ .f = pickedWallpaper };

    accents = app.list();
    var labels: [settings.colors.len][]const u8 = undefined;
    for (settings.colors, 0..) |c, i| labels[i] = c.label;
    gui.setItems(accents, &labels);
    accents.kind.list.selected = settings.color;
    accents.kind.list.on_select = .{ .f = pickedAccent };

    clock24 = app.toggle(lumenconf.clock24, .{ .f = switched });
    light = app.toggle(lumenconf.light_titles, .{ .f = switched });
    status = app.label("", .{ .dim = true });
    const vol = mixer(null);
    volume = app.slider(.{ .value = @floatFromInt(vol orelse 100), .step = 1, .on_change = .{ .f = volumeChanged } });
    volume.expand = true;
    var vt: [32]u8 = undefined;
    volume_label = app.label(if (vol) |v| std.fmt.bufPrint(&vt, "{d}%", .{v}) catch "" else "no sound card", .{ .dim = true });

    const left = app.vbox(.{ .spacing = 8, .expand = true }, &.{
        app.label("Wallpaper", .{ .size = 15, .dim = true }),
        if (wallpaper.choices.len == 0) app.label("No wallpapers in /usr/share/backgrounds: the drawn sky it is.", .{ .dim = true }) else walls,
    });
    const right = app.vbox(.{ .spacing = 10, .expand = true }, &.{
        app.label("Accent color", .{ .size = 15, .dim = true }),
        accents,
        app.separator(),
        app.hbox(.{ .spacing = 12 }, &.{ clock24, app.label("24-hour clock", .{}) }),
        app.hbox(.{ .spacing = 12 }, &.{ light, app.label("Light title bars", .{}) }),
        app.separator(),
        app.label("Volume", .{ .size = 15, .dim = true }),
        app.hbox(.{ .spacing = 12 }, &.{ volume, volume_label }),
    });
    const root = app.vbox(.{ .padding = 22, .spacing = 14 }, &.{
        app.label("Desktop Settings", .{ .size = 22 }),
        app.hbox(.{ .spacing = 24, .expand = true }, &.{ left, app.separator(), right }),
        status,
    });
    return app.run(root, 720, 520);
}
