//! What can be started: limine.conf, the same file Limine reads on computers without UEFI.
//!
//!     timeout: 2
//!
//!     /Kite
//!         kernel_path: boot():/boot/kernel
//!         cmdline: text
//!         module_path: boot():/boot/initramfs.cpio
//!         module_cmdline: initramfs

const std = @import("std");

pub const Module = struct { path: []const u8, string: []const u8 = "" };

pub const Entry = struct {
    name: []const u8,
    kernel: []const u8 = "",
    cmdline: []const u8 = "",
    modules: [8]Module = undefined,
    module_count: usize = 0,
};

pub const Config = struct {
    /// Seconds before the first entry starts by itself; null waits for a key.
    timeout: ?u32 = 5,
    /// `resolution: 1920x1080`, instead of the monitor's own size.
    resolution: ?[2]u32 = null,
    entries: [16]Entry = undefined,
    count: usize = 0,
};

pub fn parse(text: []const u8) Config {
    var config: Config = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '/') {
            if (config.count == config.entries.len) break;
            config.entries[config.count] = .{ .name = std.mem.trim(u8, line, "/+ ") };
            config.count += 1;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        // (Limine has it in each entry. Here the first one counts, for the menu too.)
        if (is(key, "resolution")) {
            if (config.resolution == null) config.resolution = size(value);
            continue;
        }
        if (config.count == 0) {
            if (is(key, "timeout")) config.timeout = std.fmt.parseInt(u32, value, 10) catch null;
            continue;
        }
        const e = &config.entries[config.count - 1];
        if (is(key, "kernel_path") or is(key, "path")) {
            e.kernel = local(value);
        } else if (is(key, "cmdline") or is(key, "kernel_cmdline")) {
            e.cmdline = value;
        } else if (is(key, "module_path")) {
            if (e.module_count == e.modules.len) continue;
            e.modules[e.module_count] = .{ .path = local(value) };
            e.module_count += 1;
        } else if (is(key, "module_cmdline") or is(key, "module_string")) {
            if (e.module_count > 0) e.modules[e.module_count - 1].string = value;
        }
    }
    return config;
}

/// "1920x1080", or with the bits per pixel after it as Limine allows ("1920x1080x32").
fn size(text: []const u8) ?[2]u32 {
    var parts = std.mem.splitScalar(u8, text, 'x');
    const w = std.fmt.parseInt(u32, parts.first(), 10) catch return null;
    const h = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    return .{ w, h };
}

test "resolution" {
    try std.testing.expectEqual([2]u32{ 1920, 1080 }, parse("/Kite\n resolution: 1920x1080x32\n").resolution.?);
    try std.testing.expectEqual(null, parse("/Kite\n resolution: big\n").resolution);
}

fn is(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// "boot():/boot/kernel" without the volume: there's only the one.
fn local(path: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, path, "):")) |at| path[at + 2 ..] else path;
}

test "limine.conf" {
    const c = parse(
        \\timeout: 2
        \\
        \\/Kite
        \\    protocol: limine
        \\    kernel_path: boot():/boot/kernel
        \\    module_path: boot():/boot/initramfs.cpio
        \\    module_cmdline: initramfs
        \\/Kite (command line only)
        \\    path: /k
        \\    cmdline: text
    );
    try std.testing.expectEqual(2, c.timeout.?);
    try std.testing.expectEqual(2, c.count);
    try std.testing.expectEqualStrings("Kite", c.entries[0].name);
    try std.testing.expectEqualStrings("/boot/kernel", c.entries[0].kernel);
    try std.testing.expectEqualStrings("/boot/initramfs.cpio", c.entries[0].modules[0].path);
    try std.testing.expectEqualStrings("initramfs", c.entries[0].modules[0].string);
    try std.testing.expectEqualStrings("text", c.entries[1].cmdline);
    try std.testing.expectEqualStrings("/k", c.entries[1].kernel);
    try std.testing.expectEqual(null, parse("timeout: no").timeout);
}
