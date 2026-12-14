//! Just enough PCI to ask QEMU's graphics card about its monitor. Firmware on real computers passes
//! on what the monitor says (see screen.zig); QEMU's doesn't.

/// The monitor's EDID, from QEMU's "VGA" card. Null when there's no such card.
pub fn qemuEdid() ?[512]u8 {
    for (0..32) |slot| {
        const at: u32 = @intCast(slot << 11); // bus 0, where QEMU puts it
        if (read(at) != 0x1111_1234) continue;
        if (read(at + 4) & 2 == 0) continue; // its memory isn't switched on
        // Its third region holds its registers, the EDID first.
        const bar = read(at + 0x18);
        if (bar & 1 != 0 or bar & ~@as(u32, 15) == 0) continue;
        var base: u64 = bar & ~@as(u32, 15);
        if (bar & 6 == 4) base |= @as(u64, read(at + 0x1c)) << 32;
        const from: [*]const volatile u8 = @ptrFromInt(base);
        var edid: [512]u8 = undefined;
        for (&edid, 0..) |*b, i| b.* = from[i];
        return edid;
    }
    return null;
}

/// A register of a device's configuration space.
fn read(at: u32) u32 {
    asm volatile ("outl %[v], %[port]"
        :
        : [v] "{eax}" (0x8000_0000 | at),
          [port] "{dx}" (@as(u16, 0xcf8)),
    );
    return asm volatile ("inl %[port], %[v]"
        : [v] "={eax}" (-> u32),
        : [port] "{dx}" (@as(u16, 0xcfc)),
    );
}
