//! Frosted glass: what's behind shows through, blurred and tinted (the login screen's card).

const std = @import("std");
const gui = @import("../lib/gui.zig");
const Canvas = gui.Canvas;
const Rect = gui.Rect;

pub const Style = struct {
    /// The glass's own color, and how much of it (0..255) over the blurred background.
    tint: u32 = 0x0c1018,
    strength: u32 = 150,
    /// How far the blur reaches (pixels, each of three passes).
    radius: u32 = 9,
};

/// Fills `c` with glass over the part of `sky` (sky_w pixels wide) at (x, y) on the screen.
pub fn frost(c: *Canvas, sky: []const u32, sky_w: u32, x: i32, y: i32, style: Style) void {
    const sky_h: u32 = @intCast(sky.len / sky_w);
    // The background, a little bigger than the glass so the blur at its edges sees what's beyond.
    const m: i32 = @intCast(style.radius * 3);
    const bw: u32 = c.w + @as(u32, @intCast(2 * m));
    const bh: u32 = c.h + @as(u32, @intCast(2 * m));
    const buf = std.heap.page_allocator.alloc(u32, bw * bh) catch return;
    defer std.heap.page_allocator.free(buf);
    const tmp = std.heap.page_allocator.alloc(u32, bw * bh) catch return;
    defer std.heap.page_allocator.free(tmp);
    for (0..bh) |by| {
        const sy: u32 = @intCast(std.math.clamp(y - m + @as(i32, @intCast(by)), 0, @as(i32, @intCast(sky_h)) - 1));
        for (0..bw) |bx| {
            const sx: u32 = @intCast(std.math.clamp(x - m + @as(i32, @intCast(bx)), 0, @as(i32, @intCast(sky_w)) - 1));
            buf[by * bw + bx] = sky[sy * sky_w + sx];
        }
    }
    // Three box blurs each way come close to a Gaussian blur.
    for (0..3) |_| {
        boxBlur(buf, tmp, bw, bh, style.radius, true);
        boxBlur(tmp, buf, bw, bh, style.radius, false);
    }
    for (0..c.h) |cy| {
        for (0..c.w) |cx| {
            const behind = buf[(cy + @as(usize, @intCast(m))) * bw + cx + @as(usize, @intCast(m))];
            c.pixels[cy * c.w + cx] = gui.mix(style.tint, behind, style.strength);
        }
    }
}

/// Averages each pixel with its neighbors `r` to either side (horizontally or vertically).
fn boxBlur(src: []const u32, dst: []u32, w: u32, h: u32, r: u32, horizontal: bool) void {
    const n: u32 = if (horizontal) w else h;
    const lines: u32 = if (horizontal) h else w;
    const div = 2 * r + 1;
    for (0..lines) |line| {
        const at = struct {
            fn f(l: usize, i: i64, nn: u32, ww: u32, horiz: bool) usize {
                const k: usize = @intCast(std.math.clamp(i, 0, @as(i64, nn) - 1));
                return if (horiz) l * ww + k else k * ww + l;
            }
        }.f;
        var sum: [3]u32 = @splat(0);
        var i: i64 = -@as(i64, r);
        while (i <= r) : (i += 1) add(&sum, src[at(line, i, n, w, horizontal)], 1);
        for (0..n) |k| {
            dst[at(line, @intCast(k), n, w, horizontal)] = (sum[0] / div) << 16 | (sum[1] / div) << 8 | sum[2] / div;
            add(&sum, src[at(line, @as(i64, @intCast(k)) + r + 1, n, w, horizontal)], 1);
            add(&sum, src[at(line, @as(i64, @intCast(k)) - r, n, w, horizontal)], -1);
        }
    }
}

fn add(sum: *[3]u32, p: u32, sign: i32) void {
    const ch = [3]u32{ p >> 16 & 0xff, p >> 8 & 0xff, p & 0xff };
    for (0..3) |k| {
        if (sign > 0) sum[k] += ch[k] else sum[k] -= ch[k];
    }
}

/// Lays `color` over a rounded rectangle, `alpha` of 255 strong (hover and pressed glows).
pub fn tint(c: *Canvas, r: Rect, radius: f32, color: u32, alpha: u32) void {
    var y = r.y;
    while (y < r.bottom()) : (y += 1) {
        var x = r.x;
        while (x < r.right()) : (x += 1) {
            const cover = coverage(r, radius, x, y);
            if (cover > 0) c.blend(x, y, color, @intFromFloat(cover * @as(f32, @floatFromInt(alpha))));
        }
    }
}

/// A rounded rectangle's outline, 1 pixel, `alpha` strong.
pub fn outline(c: *Canvas, r: Rect, radius: f32, color: u32, alpha: u32) void {
    var y = r.y;
    while (y < r.bottom()) : (y += 1) {
        var x = r.x;
        while (x < r.right()) : (x += 1) {
            const inner = Rect{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = r.h - 2 };
            const cover = coverage(r, radius, x, y) - coverage(inner, @max(0, radius - 1), x, y);
            if (cover > 0) c.blend(x, y, color, @intFromFloat(cover * @as(f32, @floatFromInt(alpha))));
        }
    }
}

/// How much of pixel (x, y) a rounded rectangle covers (0..1).
pub fn coverage(r: Rect, radius: f32, x: i32, y: i32) f32 {
    const hw = @as(f32, @floatFromInt(r.w)) / 2;
    const hh = @as(f32, @floatFromInt(r.h)) / 2;
    const qx = @abs(@as(f32, @floatFromInt(x - r.x)) + 0.5 - hw) - (hw - radius);
    const qy = @abs(@as(f32, @floatFromInt(y - r.y)) + 0.5 - hh) - (hh - radius);
    const d = @sqrt(@max(qx, 0) * @max(qx, 0) + @max(qy, 0) * @max(qy, 0)) + @min(@max(qx, qy), 0) - radius;
    return std.math.clamp(0.5 - d, 0, 1);
}
