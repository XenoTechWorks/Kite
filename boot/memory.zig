//! The map of memory handed to the kernel, and the page tables it starts on.

const std = @import("std");
const limine = @import("limine.zig");
const Kind = limine.Kind;
const Memory = limine.Memory;

/// The memory map: ranges sorted by address, none overlapping.
pub const Map = struct {
    items: []Memory,
    len: usize = 0,

    /// Says what a range is, whatever the map said about it before.
    pub fn set(self: *Map, base: u64, length: u64, kind: Kind) void {
        if (length == 0) return;
        const end = base + length;
        var i: usize = 0;
        while (i < self.len) {
            const e = self.items[i];
            if (e.end() <= base or e.base >= end) {
                i += 1;
                continue;
            }
            self.remove(i);
            // What sticks out on either side stays what it was.
            if (end < e.end()) self.insert(i, .{ .base = end, .length = e.end() - end, .kind = e.kind });
            if (e.base < base) {
                self.insert(i, .{ .base = e.base, .length = base - e.base, .kind = e.kind });
                i += 1;
            }
        }
        i = 0;
        while (i < self.len and self.items[i].base < base) i += 1;
        self.insert(i, .{ .base = base, .length = length, .kind = kind });
    }

    /// Makes sure the kernel can reach a table of the firmware's: pages of it that wouldn't be
    /// mapped become "reserved, mapped".
    pub fn reach(self: *Map, base: u64, length: u64) void {
        if (base == 0 or length == 0) return;
        var page = base & ~@as(u64, 0xfff);
        while (page < base + length) : (page += 4096) {
            for (self.items[0..self.len]) |e| {
                if (e.kind.mapped() and e.base <= page and e.end() >= page + 4096) break;
            } else self.set(page, 4096, .reserved_mapped);
        }
    }

    /// Joins neighbours of the same kind.
    pub fn join(self: *Map) void {
        var i: usize = 1;
        while (i < self.len) {
            const last = &self.items[i - 1];
            if (last.kind == self.items[i].kind and last.end() == self.items[i].base) {
                last.length += self.items[i].length;
                self.remove(i);
            } else i += 1;
        }
    }

    fn insert(self: *Map, at: usize, m: Memory) void {
        if (self.len == self.items.len) @panic("the memory map has too many pieces");
        std.mem.copyBackwards(Memory, self.items[at + 1 .. self.len + 1], self.items[at..self.len]);
        self.items[at] = m;
        self.len += 1;
    }

    fn remove(self: *Map, at: usize) void {
        std.mem.copyForwards(Memory, self.items[at .. self.len - 1], self.items[at + 1 .. self.len]);
        self.len -= 1;
    }
};

pub const present = 1;
pub const writable = 1 << 1;
pub const no_execute = 1 << 63;
const huge = 1 << 7;
const write_through = 1 << 3;
const small_page = 4096;
const huge_page = 2 << 20;

/// Four-level page tables, made from pages set aside beforehand. Physical addresses are used as
/// they are: the firmware's own tables map everything at its own address.
pub const Tables = struct {
    pool: []align(4096) [512]u64,
    used: usize = 1,

    pub fn init(pool: []align(4096) [512]u64) Tables {
        for (pool) |*t| t.* = @splat(0);
        return .{ .pool = pool };
    }

    pub fn root(self: *Tables) *[512]u64 {
        return &self.pool[0];
    }

    fn next(self: *Tables, entry: *u64) *[512]u64 {
        if (entry.* & present == 0) {
            if (self.used == self.pool.len) @panic("out of page tables");
            entry.* = @intFromPtr(&self.pool[self.used]) | present | writable;
            self.used += 1;
        }
        return @ptrFromInt(entry.* & 0x000f_ffff_ffff_f000);
    }

    /// Maps a range. `combining` is for the screen: writes are gathered up (PAT entry 5).
    pub fn map(self: *Tables, va_start: u64, pa_start: u64, length: u64, flags: u64, combining: bool) void {
        const skew = pa_start & 0xfff;
        var va = va_start - skew;
        var pa = pa_start - skew;
        const end = std.mem.alignForward(u64, pa_start + length, small_page);
        while (pa < end) {
            const l3 = self.next(&self.root()[va >> 39 & 511]);
            const l2 = self.next(&l3[va >> 30 & 511]);
            const entry = &l2[va >> 21 & 511];
            if (entry.* & huge != 0) {
                // A neighbour's large page covers this already.
                const step = huge_page - (va & (huge_page - 1));
                va += step;
                pa += step;
            } else if (entry.* == 0 and (va | pa) & (huge_page - 1) == 0 and end - pa >= huge_page) {
                entry.* = pa | flags | huge | if (combining) @as(u64, 1 << 12 | write_through) else 0;
                va += huge_page;
                pa += huge_page;
            } else {
                const l1 = self.next(entry);
                const page = &l1[va >> 12 & 511];
                if (page.* == 0) page.* = pa | flags | if (combining) @as(u64, 1 << 7 | write_through) else 0;
                va += small_page;
                pa += small_page;
            }
        }
    }
};

test "set cuts what was there" {
    var room: [16]Memory = undefined;
    var m: Map = .{ .items = &room };
    m.set(0, 0x10000, .usable);
    m.set(0x20000, 0x10000, .reserved);
    m.set(0x4000, 0x1000, .executable); // out of the middle
    m.set(0xf000, 0x12000, .framebuffer); // over an end, a gap and a start
    const want = [_]Memory{
        .{ .base = 0, .length = 0x4000, .kind = .usable },
        .{ .base = 0x4000, .length = 0x1000, .kind = .executable },
        .{ .base = 0x5000, .length = 0xa000, .kind = .usable },
        .{ .base = 0xf000, .length = 0x12000, .kind = .framebuffer },
        .{ .base = 0x21000, .length = 0xf000, .kind = .reserved },
    };
    try std.testing.expectEqualSlices(Memory, &want, m.items[0..m.len]);
}

test "reach and join" {
    var room: [16]Memory = undefined;
    var m: Map = .{ .items = &room };
    m.set(0, 0x2000, .acpi_nvs);
    m.set(0x2000, 0x4000, .reserved);
    m.reach(0x1800, 0x1000); // half in mapped memory, half not
    m.reach(0x3010, 8);
    m.join();
    const want = [_]Memory{
        .{ .base = 0, .length = 0x2000, .kind = .acpi_nvs },
        .{ .base = 0x2000, .length = 0x2000, .kind = .reserved_mapped },
        .{ .base = 0x4000, .length = 0x2000, .kind = .reserved },
    };
    try std.testing.expectEqualSlices(Memory, &want, m.items[0..m.len]);
}

test "tables" {
    const pool = try std.testing.allocator.alignedAlloc([512]u64, .fromByteUnits(4096), 12);
    defer std.testing.allocator.free(pool);
    var t = Tables.init(pool);
    t.map(limine.virt(0x1ff000), 0x1ff000, 0x402000, present | writable, false);
    const l3: *[512]u64 = @ptrFromInt(t.root()[256] & 0x000f_ffff_ffff_f000);
    const l2: *[512]u64 = @ptrFromInt(l3[0] & 0x000f_ffff_ffff_f000);
    const l1: *[512]u64 = @ptrFromInt(l2[0] & 0x000f_ffff_ffff_f000);
    try std.testing.expectEqual(0x1ff000 | 3, l1[511]);
    try std.testing.expectEqual(0x200000 | 3 | huge, l2[1]);
    try std.testing.expectEqual(0x400000 | 3 | huge, l2[2]);
    const last: *[512]u64 = @ptrFromInt(l2[3] & 0x000f_ffff_ffff_f000);
    try std.testing.expectEqual(0x600000 | 3, last[0]);
    try std.testing.expectEqual(0, last[1]);
}
