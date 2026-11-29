//! Lumen's own settings (Desktop Settings changes them), in /root/.config/lumen.conf:
//!
//!     clock=24              the panel's clock: 24 or 12 hours
//!     titles=dark           title bars: dark or light
//!
//! The wallpaper and the accent color are Vela's (/root/.config/vela.conf), shared by both.

const std = @import("std");
const file = @import("file.zig");

pub const path = "/root/.config/lumen.conf";

pub var clock24 = true;
pub var light_titles = false;

pub fn load() void {
    clock24 = true;
    light_titles = false;
    const text = file.read(path) catch return;
    defer std.heap.page_allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const l = std.mem.trim(u8, line, " \r\t");
        if (std.mem.eql(u8, l, "clock=12")) clock24 = false;
        if (std.mem.eql(u8, l, "titles=light")) light_titles = true;
    }
}

pub fn save() void {
    var buf: [128]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "clock={s}\ntitles={s}\n", .{ if (clock24) "24" else "12", if (light_titles) "light" else "dark" }) catch return;
    file.makeParents(path);
    file.write(path, text, 0o644) catch {};
}
