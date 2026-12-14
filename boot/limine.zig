//! The boot protocol between the bootloader and the kernel: Limine's, the part Kite's kernel (and
//! most others) ask for. The kernel holds "requests" in its image, each with a number to find it
//! by; the loader answers by writing a pointer into each one it understands.
//! https://github.com/Limine-Bootloader/limine-protocol (base revisions 5 and 6).

const std = @import("std");

/// Where all of memory is mapped for the kernel ("higher half direct map").
pub const hhdm: u64 = 0xffff_8000_0000_0000;

/// A physical address as the kernel will see it.
pub fn virt(phys: u64) u64 {
    return phys + hhdm;
}

pub const common = [2]u64{ 0xc7b1dd30df4c8b88, 0x0a82e883a194f07b };
pub const base_revision = [2]u64{ 0xf9562b2d5c95a6c8, 0x6a7b384944536bdc };
pub const start_marker = [4]u64{ 0xf6b8f4b39de7d1ae, 0xfab91a6940fcb9cf, 0x785c6ed015d3e316, 0x181e920a7852b9d9 };
pub const end_marker = [2]u64{ 0xadc0e0531bb10d03, 0x9572709f31764c62 };
pub const oldest_revision = 5;
pub const newest_revision = 6;

pub const Id = struct {
    pub const loader_info = [2]u64{ 0xf55038d8e2a1202f, 0x279426fcf5f59740 };
    pub const cmdline = [2]u64{ 0x4b161536e598651e, 0xb390ad4a2f1f303a };
    pub const firmware_type = [2]u64{ 0x8c2f75d90bef28a8, 0x7045a4688eac00c3 };
    pub const stack_size = [2]u64{ 0x224ef0460a8e8926, 0xe1cb0fc25f46ea3d };
    pub const hhdm = [2]u64{ 0x48dcf1cb8ad2b852, 0x63984e959a98244b };
    pub const framebuffer = [2]u64{ 0x9d5827dcd881dd75, 0xa3148604f6fab11b };
    pub const paging_mode = [2]u64{ 0x95c1a0edab0944cb, 0xa4e5cb3842f7488a };
    pub const mp = [2]u64{ 0x95a67b819a1b857e, 0xa0b61b723b6a73e0 };
    pub const memmap = [2]u64{ 0x67cf3d9d378a806f, 0xe304acdfc50c3c62 };
    pub const entry_point = [2]u64{ 0x13d86c035a1cd3e1, 0x2b0caa89d8f3026a };
    pub const executable_file = [2]u64{ 0xad97e90e83f1ed67, 0x31eb5d1c5ff23b69 };
    pub const modules = [2]u64{ 0x3e7e279702be32af, 0xca1c4f3bd1280cee };
    pub const rsdp = [2]u64{ 0xc5e77b6b397e7b43, 0x27637845accdcf3c };
    pub const smbios = [2]u64{ 0x9e9046f11e095391, 0xaa4a520fefbde5ee };
    pub const efi_system_table = [2]u64{ 0x5ceba5163eaaf6d6, 0x0a6981610cf65fcc };
    pub const executable_address = [2]u64{ 0x71ba76863cc55f63, 0xb2644a48c516a487 };
};

/// The start of every request; what some have after it is at `extra`.
pub const Request = extern struct {
    id: [4]u64,
    revision: u64,
    response: u64,
    extra: [1]u64,
};

// The answers. Pointers are u64s holding the address the kernel will see.

pub const LoaderInfo = extern struct { revision: u64 = 0, name: u64, version: u64 };
pub const Value = extern struct { revision: u64 = 0, value: u64 };
pub const List = extern struct { revision: u64 = 0, count: u64, items: u64 };
pub const Smbios = extern struct { revision: u64 = 0, entry_32: u64, entry_64: u64 };
pub const Address = extern struct { revision: u64 = 0, physical: u64, virtual: u64 };

pub const Framebuffer = extern struct {
    address: u64,
    width: u64,
    height: u64,
    pitch: u64,
    bpp: u16 = 32,
    memory_model: u8 = 1, // RGB
    red_size: u8 = 8,
    red_shift: u8,
    green_size: u8 = 8,
    green_shift: u8 = 8,
    blue_size: u8 = 8,
    blue_shift: u8,
    unused: [7]u8 = @splat(0),
    edid_size: u64 = 0,
    edid: u64 = 0,
    mode_count: u64 = 0,
    modes: u64 = 0,
};

pub const File = extern struct {
    revision: u64 = 0,
    address: u64,
    size: u64,
    path: u64,
    string: u64,
    media_type: u32 = 0,
    unused: u32 = 0,
    tftp: [2]u32 = @splat(0),
    partition_index: u32 = 0,
    mbr_disk_id: u32 = 0,
    uuids: [3][16]u8 = @splat(@splat(0)),
};

pub const Mp = extern struct { revision: u64 = 0, flags: u32 = 0, bsp: u32, count: u64, cpus: u64 };

pub const Cpu = extern struct {
    processor_id: u32,
    lapic_id: u32,
    reserved: u64 = 0,
    /// The kernel writes a function's address here, and the CPU goes there (cpus.zig).
    goto_address: u64 = 0,
    extra_argument: u64 = 0,
};

pub const Kind = enum(u64) {
    usable,
    reserved,
    acpi_reclaimable,
    acpi_nvs,
    bad,
    reclaimable,
    executable,
    framebuffer,
    reserved_mapped,

    /// Is memory of this kind in the direct map?
    pub fn mapped(self: Kind) bool {
        return self != .reserved and self != .bad;
    }
};

pub const Memory = extern struct {
    base: u64,
    length: u64,
    kind: Kind,

    pub fn end(self: Memory) u64 {
        return self.base + self.length;
    }
};

comptime {
    std.debug.assert(@sizeOf(Framebuffer) == 80);
    std.debug.assert(@sizeOf(File) == 112);
    std.debug.assert(@sizeOf(Cpu) == 32);
}
