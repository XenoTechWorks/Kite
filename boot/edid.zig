//! What a monitor says about itself (its EDID): here, only the size that's its own.

const std = @import("std");

const block = 128;

/// {width, height}: the first timing listed, or a larger one from a DisplayID extension, which is
/// where sizes and speeds too big for the first block are. Null when it makes no sense.
pub fn size(e: []const u8) ?[2]u32 {
    if (e.len < block or !std.mem.eql(u8, e[0..8], &.{ 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0 })) return null;
    var best: ?[2]u32 = null;
    const t = e[54..72];
    // (Without a pixel clock it's not a timing but some text.)
    if (t[0] != 0 or t[1] != 0) larger(&best, t[2] | @as(u32, t[4] & 0xf0) << 4, t[5] | @as(u32, t[7] & 0xf0) << 4);
    for (1..@as(usize, e[126]) + 1) |n| {
        if ((n + 1) * block > e.len) break;
        const x = e[n * block ..][0..block];
        if (x[0] == 0x70) displayId(x[1..], &best);
    }
    return best;
}

fn displayId(section: []const u8, best: *?[2]u32) void {
    const end = @min(4 + @as(usize, section[1]), section.len);
    var at: usize = 4;
    while (at + 3 <= end) {
        const tag = section[at];
        const len = section[at + 2];
        at += 3;
        if (at + len > end or (tag == 0 and len == 0)) return;
        // Detailed timings, as DisplayID 1 and 2 have them.
        if (tag == 0x03 or tag == 0x22) {
            var i = at;
            while (i + 20 <= at + len) : (i += 20) {
                larger(best, @as(u32, std.mem.readInt(u16, section[i + 4 ..][0..2], .little)) + 1, @as(u32, std.mem.readInt(u16, section[i + 12 ..][0..2], .little)) + 1);
            }
        }
        at += len;
    }
}

fn larger(best: *?[2]u32, w: u32, h: u32) void {
    if (w < 640 or h < 480) return;
    if (best.*) |b| if (w * h <= b[0] * b[1]) return;
    best.* = .{ w, h };
}

fn sample(comptime blocks: usize) [blocks * block]u8 {
    var e: [blocks * block]u8 = @splat(0);
    e[0..8].* = .{ 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0 };
    e[126] = blocks - 1;
    return e;
}

test "the first timing" {
    var e = sample(1);
    try std.testing.expectEqual(null, size(&e));
    e[54..62].* = .{ 0x02, 0x3a, 0x80, 0x18, 0x71, 0x38, 0x2d, 0x40 }; // 1920x1080, as nearly every monitor has it
    try std.testing.expectEqual([2]u32{ 1920, 1080 }, size(&e).?);
    e[1] = 0;
    try std.testing.expectEqual(null, size(&e));
}

test "a larger one in DisplayID" {
    var e = sample(2);
    e[54..62].* = .{ 0x02, 0x3a, 0x80, 0x18, 0x71, 0x38, 0x2d, 0x40 };
    e[128..136].* = .{ 0x70, 0x13, 23, 0, 0, 0x03, 0, 20 };
    std.mem.writeInt(u16, e[136 + 4 ..][0..2], 5119, .little);
    std.mem.writeInt(u16, e[136 + 12 ..][0..2], 1439, .little);
    try std.testing.expectEqual([2]u32{ 5120, 1440 }, size(&e).?);
    e[135] = 200; // longer than the block
    try std.testing.expectEqual([2]u32{ 1920, 1080 }, size(&e).?);
}
