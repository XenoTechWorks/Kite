//! mkesp: makes the small FAT disk image UEFI firmware looks in to start from a CD, holding just
//! the bootloader as EFI/BOOT/BOOTX64.EFI. (Firmware can't read the ISO's own file system; the
//! bootloader can, and finds the rest there.) A build-machine tool, like mkatlas:
//!
//!     mkesp BOOTX64.EFI efi.img

const std = @import("std");
const rt = @import("lib/rt.zig");
const file = @import("lib/file.zig");
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const sector = 512;
const root_entries = 16; // one sector

pub fn main(args: rt.Args) u8 {
    if (args.argv.len != 3) {
        rt.err.write("usage: mkesp BOOTX64.EFI efi.img\n");
        return 2;
    }
    const program = file.read(args.argv[1]) catch {
        rt.err.write("mkesp: can't read the bootloader\n");
        return 1;
    };
    // FAT12, a sector to a cluster: the two folders, then the program. Rounded up, with some room.
    const program_clusters = (program.len + sector - 1) / sector;
    const clusters = (2 + program_clusters + 64 + 63) / 64 * 64;
    if (clusters > 4084) {
        rt.err.write("mkesp: the bootloader is too large for FAT12\n");
        return 1;
    }
    const fat_sectors = ((clusters + 2) * 3 / 2 + sector) / sector;
    const root_at = 1 + 2 * fat_sectors;
    const data_at = root_at + root_entries * 32 / sector;
    const total = data_at + clusters;
    const image = std.heap.page_allocator.alloc(u8, total * sector) catch return 1;
    @memset(image, 0);

    // The boot sector, with the file system's measurements.
    @memcpy(image[0..11], "\xeb\x3c\x90KITE    ");
    put(u16, image, 11, sector);
    image[13] = 1; // sectors per cluster
    put(u16, image, 14, 1); // before the first FAT
    image[16] = 2; // FATs
    put(u16, image, 17, root_entries);
    put(u16, image, 19, @intCast(total));
    image[21] = 0xf8;
    put(u16, image, 22, @intCast(fat_sectors));
    put(u16, image, 24, 32); // sectors per track and heads: for nobody
    put(u16, image, 26, 2);
    image[38] = 0x29;
    put(u32, image, 39, 0x4b495445);
    @memcpy(image[43..62], "KITE BOOT  FAT12   ");
    image[510] = 0x55;
    image[511] = 0xaa;

    // Clusters: 2 is EFI, 3 is EFI/BOOT, the program from 4 on.
    for (0..2) |copy| {
        const fat = image[(1 + copy * fat_sectors) * sector ..][0 .. fat_sectors * sector];
        link(fat, 0, 0xff8);
        link(fat, 1, 0xfff);
        link(fat, 2, 0xfff);
        link(fat, 3, 0xfff);
        for (0..program_clusters) |i| link(fat, 4 + i, if (i + 1 == program_clusters) 0xfff else @intCast(5 + i));
    }
    const efi = image[data_at * sector ..][0..sector];
    const boot = image[(data_at + 1) * sector ..][0..sector];
    entry(image[root_at * sector ..], 0, "KITE BOOT  ", 0x08, 0, 0);
    entry(image[root_at * sector ..], 1, "EFI        ", 0x10, 2, 0);
    entry(efi, 0, ".          ", 0x10, 2, 0);
    entry(efi, 1, "..         ", 0x10, 0, 0);
    entry(efi, 2, "BOOT       ", 0x10, 3, 0);
    entry(boot, 0, ".          ", 0x10, 3, 0);
    entry(boot, 1, "..         ", 0x10, 2, 0);
    entry(boot, 2, "BOOTX64 EFI", 0x20, 4, @intCast(program.len));
    @memcpy(image[(data_at + 2) * sector ..][0..program.len], program);

    file.write(args.argv[2], image, 0o644) catch {
        rt.err.write("mkesp: can't write the image\n");
        return 1;
    };
    return 0;
}

fn put(T: type, image: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, image[at..][0..@sizeOf(T)], value, .little);
}

/// FAT12 entries are a byte and a half each.
fn link(fat: []u8, cluster: usize, next: u16) void {
    const at = cluster * 3 / 2;
    const old = std.mem.readInt(u16, fat[at..][0..2], .little);
    put(u16, fat, at, if (cluster % 2 == 1) old & 0xf | next << 4 else old & 0xf000 | next);
}

fn entry(dir: []u8, index: usize, name: *const [11]u8, attributes: u8, cluster: u16, size: u32) void {
    const e = dir[index * 32 ..][0..32];
    e[0..11].* = name.*;
    e[11] = attributes;
    put(u16, e, 22, 0); // midnight,
    put(u16, e, 24, 1 << 5 | 1); // January 1st, 1980
    put(u16, e, 26, cluster);
    put(u32, e, 28, size);
}
