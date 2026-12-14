//! What the bootloader draws: the same kite and name as the kernel's boot splash
//! (kernel/src/splash.rs, kept in step with it), so starting up is one picture from the menu to
//! the login screen, with the menu where the splash has its progress bar.

const std = @import("std");
const uefi = std.os.uefi;
const edid = @import("edid.zig");
const pci = @import("pci.zig");
const Gop = uefi.protocol.GraphicsOutput;

pub const Atlas = struct {
    data: []const u8,

    const header = 10;
    const entry = 18;
    const Glyph = struct { left: i32, top: i32, w: i32, h: i32, advance: i32, alpha: []const u8 };

    fn glyph(self: Atlas, c: u32) ?Glyph {
        const n = std.mem.readInt(u16, self.data[8..10], .little);
        for (0..n) |i| {
            const e = self.data[header + i * entry ..][0..entry];
            if (std.mem.readInt(u32, e[0..4], .little) != c) continue;
            const w: usize = std.mem.readInt(u16, e[8..10], .little);
            const h: usize = std.mem.readInt(u16, e[10..12], .little);
            const at = header + n * @as(usize, entry) + std.mem.readInt(u32, e[14..18], .little);
            return .{
                .left = std.mem.readInt(i16, e[4..6], .little),
                .top = std.mem.readInt(i16, e[6..8], .little),
                .w = @intCast(w),
                .h = @intCast(h),
                .advance = std.mem.readInt(u16, e[12..14], .little),
                .alpha = self.data[at..][0 .. w * h],
            };
        }
        return if (c == '?') null else self.glyph('?');
    }

    pub fn width(self: Atlas, text: []const u8) i32 {
        var total: i32 = 0;
        var chars = (std.unicode.Utf8View.init(text) catch return 0).iterator();
        while (chars.nextCodepoint()) |c| total += if (self.glyph(c)) |g| g.advance else 0;
        return @divTrunc(total, 64);
    }
};

pub const small: Atlas = .{ .data = @embedFile("title-font") };
pub const menu: Atlas = .{ .data = @embedFile("menu-font") };
pub const large: Atlas = .{ .data = @embedFile("splash-font") };

pub const background = 0x14171d;
pub const cream = 0xf2e7d5;
pub const quiet = 0x8b929e;
/// The mark: see tools/mark.py.
const mark = @embedFile("mark");

pub const Size = struct { w: u32, h: u32 };

/// How many of the screen's pixels make one of Kite's, each way: 2 on a 4K screen, where
/// everything would be tiny otherwise. The kernel does the same (console.rs).
pub fn scaleFor(w: u32, h: u32) u32 {
    return @max(1, @min(w / 1920, h / 1080));
}

/// Where red and blue are in a pixel.
pub const Shifts = struct { red: u8, green: u8, blue: u8 };

pub const Screen = struct {
    gop: *Gop,
    /// The size things are drawn at: the mode's, divided by the scale.
    w: i32,
    h: i32,
    scale: u32,
    /// A few rows at the mode's own size, when the scale isn't 1.
    wide: []u32,
    /// The picture being made, 0xRRGGBB, and the scene behind the menu.
    back: []u32,
    scene: []u32,
    cx: i32,
    cy: i32,

    pub const bar_w = 280;

    const wide_rows = 64;

    /// Finds the screen, in a mode the kernel can use: the size `asked` for (limine.conf's
    /// `resolution`), or else the monitor's own. Null without one.
    pub fn init(asked: ?Size) ?Screen {
        const bs = uefi.system_table.boot_services.?;
        const gop = (bs.locateProtocol(Gop, null) catch null) orelse return null;
        chooseMode(gop, asked);
        const info = gop.mode.info;
        if (!usable(info)) return null;
        const scale = scaleFor(info.horizontal_resolution, info.vertical_resolution);
        const w = info.horizontal_resolution / scale;
        const h = info.vertical_resolution / scale;
        const n = @as(usize, w) * h;
        const extra: usize = if (scale > 1) @as(usize, w) * scale * wide_rows else 0;
        const room = bs.allocatePool(.loader_data, (n * 2 + extra) * 4) catch return null;
        const pixels: [*]u32 = @ptrCast(@alignCast(room.ptr));
        var self: Screen = .{
            .gop = gop,
            .w = @intCast(w),
            .h = @intCast(h),
            .scale = scale,
            .wide = pixels[n * 2 ..][0..extra],
            .back = pixels[0..n],
            .scene = pixels[n .. n * 2],
            .cx = 0,
            .cy = 0,
        };
        self.cx = @divTrunc(self.w, 2);
        // (Higher up on a low screen, so the menu has room.)
        self.cy = @divTrunc(self.h, 2) - 80 - std.math.clamp(@divTrunc(720 - self.h, 5), 0, 50);
        self.drawScene();
        return self;
    }

    fn usable(info: *const Gop.Mode.Info) bool {
        return shiftsOf(info) != null and info.horizontal_resolution >= 640 and info.vertical_resolution >= 480;
    }

    /// Where a mode keeps its colors. Null when it isn't 8 bits each in 32, or can't be drawn on.
    fn shiftsOf(info: *const Gop.Mode.Info) ?Shifts {
        return switch (info.pixel_format) {
            .blue_green_red_reserved_8_bit_per_color => .{ .red = 16, .green = 8, .blue = 0 },
            .red_green_blue_reserved_8_bit_per_color => .{ .red = 0, .green = 8, .blue = 16 },
            .bit_mask => .{
                .red = shiftOf(info.pixel_information.red_mask) orelse return null,
                .green = shiftOf(info.pixel_information.green_mask) orelse return null,
                .blue = shiftOf(info.pixel_information.blue_mask) orelse return null,
            },
            else => null,
        };
    }

    fn shiftOf(mask: u32) ?u8 {
        if (mask == 0) return null;
        const shift: u5 = @intCast(@ctz(mask));
        return if (mask >> shift == 0xff) shift else null;
    }

    pub fn shifts(self: *const Screen) Shifts {
        return shiftsOf(self.gop.mode.info).?; // (init checked)
    }

    /// The size asked for, else the monitor's own, else the largest that fits in it. When nobody
    /// knows the monitor's, the mode the firmware picked, unless that's tiny or of no use to the
    /// kernel: then the largest up to 1920x1200.
    fn chooseMode(gop: *Gop, asked: ?Size) void {
        const now = gop.mode.info;
        const known = asked orelse monitorSize();
        if (known == null and usable(now) and now.horizontal_resolution >= 1024) return;
        const most: Size = known orelse .{ .w = 1920, .h = 1200 };
        var best: ?u32 = null;
        var area: u64 = 0;
        for (0..gop.mode.max_mode) |i| {
            const info = gop.queryMode(@intCast(i)) catch continue;
            if (!usable(info) or info.horizontal_resolution > most.w or info.vertical_resolution > most.h) continue;
            // Graphics cards keep rows at round lengths. QEMU's firmware says 1366 for a row the card
            // makes 1360 long, and the picture would come out slanted.
            if (info.pixels_per_scan_line % 8 != 0) continue;
            const a = @as(u64, info.horizontal_resolution) * info.vertical_resolution;
            // (Of two as large, the one that's on already.)
            if (a > area or (a == area and i == gop.mode.mode)) {
                area = a;
                best = @intCast(i);
            }
        }
        if (best) |i| if (i != gop.mode.mode) gop.setMode(i) catch {};
    }

    /// The size the monitor says is its own.
    fn monitorSize() ?Size {
        const bs = uefi.system_table.boot_services.?;
        inline for (.{ uefi.protocol.edid.Active, uefi.protocol.edid.Discovered }) |Edid| {
            if (bs.locateProtocol(Edid, null) catch null) |found| {
                if (found.edid) |bytes| {
                    if (edid.size(bytes[0..found.size_of_edid])) |s| return .{ .w = s[0], .h = s[1] };
                }
            }
        }
        const bytes = pci.qemuEdid() orelse return null;
        const s = edid.size(&bytes) orelse return null;
        return .{ .w = s[0], .h = s[1] };
    }

    /// Puts the scene back, to draw on afresh.
    pub fn clear(self: *Screen) void {
        @memcpy(self.back, self.scene);
    }

    pub fn show(self: *Screen) void {
        self.showRows(0, self.h);
    }

    /// Shows only some rows.
    fn showRows(self: *Screen, top: i32, rows: i32) void {
        const w: usize = @intCast(self.w);
        const y: usize = @intCast(std.math.clamp(top, 0, self.h));
        const n: usize = @intCast(std.math.clamp(rows, 0, self.h - @as(i32, @intCast(y))));
        if (self.scale == 1) {
            self.gop.blt(@ptrCast(self.back.ptr), .blt_buffer_to_video, 0, y, 0, y, w, n, w * 4) catch {};
            return;
        }
        // Enlarged, a band at a time.
        const s: usize = self.scale;
        const band = @max(1, wide_rows / s);
        const out = w * s;
        var done: usize = 0;
        while (done < n) {
            const count = @min(band, n - done);
            for (0..count) |row| {
                const line = self.wide[row * s * out ..][0..out];
                for (self.back[(y + done + row) * w ..][0..w], 0..) |p, x| @memset(line[x * s ..][0..s], p);
                for (1..s) |again| @memcpy(self.wide[(row * s + again) * out ..][0..out], line);
            }
            self.gop.blt(@ptrCast(self.wide.ptr), .blt_buffer_to_video, 0, 0, 0, (y + done) * s, out, count * s, out * 4) catch {};
            done += count;
        }
    }

    fn plot(self: *Screen, x: i32, y: i32, color: u32, alpha: u32) void {
        if (x < 0 or y < 0 or x >= self.w or y >= self.h) return;
        const p = &self.back[@intCast(y * self.w + x)];
        p.* = mix(color, p.*, @min(alpha, 255));
    }

    pub fn text(self: *Screen, font: Atlas, x: i32, y: i32, words: []const u8, color: u32, strength: u32) void {
        var pen = x * 64;
        var chars = (std.unicode.Utf8View.init(words) catch return).iterator();
        while (chars.nextCodepoint()) |c| {
            const g = font.glyph(c) orelse continue;
            for (0..@intCast(g.h)) |row| {
                for (0..@intCast(g.w)) |col| {
                    const a = g.alpha[row * @as(usize, @intCast(g.w)) + col];
                    self.plot(@divTrunc(pen, 64) + g.left + @as(i32, @intCast(col)), y - g.top + @as(i32, @intCast(row)), color, a * strength / 255);
                }
            }
            pen += g.advance;
        }
    }

    pub fn centered(self: *Screen, font: Atlas, y: i32, words: []const u8, color: u32) void {
        self.text(font, @divTrunc(self.w - font.width(words), 2), y, words, color, 255);
    }

    pub fn box(self: *Screen, x: i32, y: i32, w: i32, h: i32, radius: i32, color: u32, strength: u32) void {
        var py: i32 = 0;
        while (py < h) : (py += 1) {
            var px: i32 = 0;
            while (px < w) : (px += 1) {
                const cover: u32 = @intCast(@divTrunc(std.math.clamp(8 - rounded(px, py, w, h, radius), 0, 16) * 255, 16));
                self.plot(x + px, y + py, color, cover * strength / 255);
            }
        }
    }

    /// Where the menu (or the progress bar) starts.
    pub fn below(self: *const Screen) i32 {
        return self.cy + 200;
    }

    /// The splash's progress bar and the line under it.
    pub fn progress(self: *Screen, status: []const u8, done: usize, total: usize) void {
        const y = self.below();
        const from: usize = @intCast((y - 8) * self.w);
        const to: usize = @intCast(@min(y + 46, self.h) * self.w);
        @memcpy(self.back[from..to], self.scene[from..to]);
        const x = @divTrunc(self.w - bar_w, 2);
        const filled: i32 = @intCast(if (total == 0) 0 else bar_w * @min(done, total) / total);
        for (0..4) |py| {
            for (0..bar_w) |px| {
                const cover: u32 = @intCast(@divTrunc(std.math.clamp(8 - rounded(@intCast(px), @intCast(py), bar_w, 4, 2), 0, 16) * 255, 16));
                const color: u32 = if (px < filled) cream else 0x2c313a;
                self.plot(x + @as(i32, @intCast(px)), y + @as(i32, @intCast(py)), color, cover);
            }
        }
        self.centered(small, y + 32, status, quiet);
        self.showRows(y - 8, 54);
    }

    fn drawScene(self: *Screen) void {
        @memset(self.back, background);
        const w = std.mem.readInt(u16, mark[4..6], .little);
        const h = std.mem.readInt(u16, mark[6..8], .little);
        for (0..@as(usize, w) * h) |i| {
            const p = mark[8 + i * 4 ..][0..4];
            const x = self.cx - w / 2 + @as(i32, @intCast(i % w));
            const y = self.cy - 10 - h / 2 + @as(i32, @intCast(i / w));
            self.plot(x, y, @as(u32, p[0]) << 16 | @as(u32, p[1]) << 8 | p[2], p[3]);
        }
        self.centered(large, self.cy + 124, "Kite", cream);
        @memcpy(self.scene, self.back);
    }
};

pub fn mix(a: u32, b: u32, amount: u32) u32 {
    var out: u32 = 0;
    inline for (.{ 16, 8, 0 }) |shift| out |= ((a >> shift & 0xff) * amount + (b >> shift & 0xff) * (255 - amount)) / 255 << shift;
    return out;
}

/// How long (x, y) is.
fn root(x: i32, y: i32) i32 {
    const n = @as(i64, x) * x + @as(i64, y) * y;
    return @intFromFloat(@sqrt(@as(f64, @floatFromInt(n))));
}

/// Signed distance (1/16 pixels) from a pixel's center to a rounded rectangle's edge.
fn rounded(px: i32, py: i32, w: i32, h: i32, radius: i32) i32 {
    const hw = w * 8;
    const hh = h * 8;
    const rr = radius * 16;
    const qx = @as(i32, @intCast(@abs(px * 16 + 8 - hw))) - (hw - rr);
    const qy = @as(i32, @intCast(@abs(py * 16 + 8 - hh))) - (hh - rr);
    const outside = if (qx > 0 and qy > 0) root(qx, qy) else @max(qx, qy, 0);
    return outside + @min(@max(qx, qy), 0) - rr;
}
