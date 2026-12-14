//! The desktop's settings (Settings and Desktop Settings change them), each person's own, in
//! ~/.config/lumen.conf, one `name=value` per line:
//!
//!     wallpaper=lake-tahoe  a picture in /usr/share/backgrounds, without ".jpg"
//!     color=sky             the accent color (see colors): the title bar of the window in front
//!     clock=24              the panel's clock: 24 or 12 hours
//!     titles=dark           title bars: dark or light
//!     autostart=yes         (root's only) whether the computer starts with the login screen, or
//!                           at the command line
//!
//! Before Lumen there was another desktop, Vela, which kept the wallpaper and the color in
//! ~/.config/vela.conf. They're taken over from there until lumen.conf has its own.

const std = @import("std");
const file = @import("file.zig");
const rt = @import("rt.zig");

pub const Color = struct { name: []const u8, label: []const u8, top: u32, bottom: u32 };

pub const colors = [_]Color{
    .{ .name = "sky", .label = "Sky", .top = 0x4d6488, .bottom = 0x253247 },
    .{ .name = "graphite", .label = "Graphite", .top = 0x5a5f69, .bottom = 0x2a2d33 },
    .{ .name = "teal", .label = "Teal", .top = 0x3f7f86, .bottom = 0x1d3d43 },
    .{ .name = "leaf", .label = "Leaf", .top = 0x4f7d4c, .bottom = 0x24391f },
    .{ .name = "violet", .label = "Violet", .top = 0x6b5a92, .bottom = 0x2f2547 },
    .{ .name = "rose", .label = "Rose", .top = 0x93566e, .bottom = 0x45212f },
    .{ .name = "amber", .label = "Amber", .top = 0x9a7342, .bottom = 0x46301a },
    .{ .name = "ruby", .label = "Ruby", .top = 0x9a4a46, .bottom = 0x46201d },
};

pub var color: usize = 0;
pub var clock24 = true;
pub var light_titles = false;
pub var autostart = true;
var wallpaper_buf: [64]u8 = undefined;
var wallpaper_len: usize = 0;

pub fn wallpaper() []const u8 {
    return if (wallpaper_len == 0) "lake-tahoe" else wallpaper_buf[0..wallpaper_len];
}

pub fn setWallpaper(slug: []const u8) void {
    const n = @min(slug.len, wallpaper_buf.len);
    std.mem.copyForwards(u8, wallpaper_buf[0..n], slug[0..n]);
    wallpaper_len = n;
}

var path_buf: [300]u8 = undefined;

/// ~/.config/lumen.conf of whoever runs this program.
pub fn path() [:0]const u8 {
    return pathIn(&path_buf, rt.getenv("HOME") orelse "/root", "lumen.conf");
}

fn pathIn(buf: []u8, home: []const u8, name: []const u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/{s}", .{ home, name }, 0) catch "/root/.config/lumen.conf";
}

pub fn load() void {
    loadFrom(rt.getenv("HOME") orelse "/root");
}

/// Loads the settings of the person whose home this is (the login screen shows their wallpaper).
pub fn loadFrom(home: []const u8) void {
    color = 0;
    clock24 = true;
    light_titles = false;
    autostart = true;
    wallpaper_len = 0;
    var buf: [300]u8 = undefined;
    apply(pathIn(&buf, home, "vela.conf"));
    apply(pathIn(&buf, home, "lumen.conf"));
}

fn apply(from: [:0]const u8) void {
    const text = file.read(from) catch return;
    defer std.heap.page_allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        const value = line[eq + 1 ..];
        if (std.mem.eql(u8, key, "wallpaper") and value.len > 0) setWallpaper(value);
        if (std.mem.eql(u8, key, "color")) {
            for (colors, 0..) |c, i| {
                if (std.mem.eql(u8, c.name, value)) color = i;
            }
        }
        if (std.mem.eql(u8, key, "clock")) clock24 = !std.mem.eql(u8, value, "12");
        if (std.mem.eql(u8, key, "titles")) light_titles = std.mem.eql(u8, value, "light");
        if (std.mem.eql(u8, key, "autostart")) autostart = !std.mem.eql(u8, value, "no");
    }
}

pub fn save() void {
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "wallpaper={s}\ncolor={s}\nclock={s}\ntitles={s}\nautostart={s}\n", .{
        wallpaper(),
        colors[color].name,
        if (clock24) "24" else "12",
        if (light_titles) "light" else "dark",
        if (autostart) "yes" else "no",
    }) catch return;
    file.makeParents(path());
    file.write(path(), text, 0o644) catch {};
}
