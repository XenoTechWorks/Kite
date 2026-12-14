//! Restarting and switching off, through ACPI.
//!
//! The firmware leaves tables in memory: the RSDP (the bootloader says where) points at the
//! RSDT/XSDT, a list of tables; the FADT in it has the power-management registers and points at
//! the DSDT. Switching off is writing "sleep state 5" to the PM1 control registers; the numbers
//! that mean S5 on this machine are in the DSDT's \_S5 object. The DSDT is bytecode (AML), but
//! \_S5 is a package of constants, so finding its name and reading those is enough.

use super::cpu::{halt_forever, inb, outb};
use crate::smbios::read_phys;
use alloc::vec::Vec;
use core::arch::asm;
use spin::Once;

struct Power {
    /// The PM1 control registers (b may be 0: there's only one).
    pm1a: u16,
    pm1b: u16,
    /// What to write to SMI_CMD to switch from the firmware's power management to ACPI's.
    smi_cmd: u16,
    acpi_enable: u8,
    /// \_S5's sleep types.
    sleep: Option<(u16, u16)>,
    /// The reset register (address space, address) and what to write to it.
    reset: Option<(u8, u64, u8)>,
}

static POWER: Once<Power> = Once::new();

const SCI_EN: u16 = 1;
const SLP_EN: u16 = 1 << 13;

fn le(b: &[u8], at: usize, n: usize) -> u64 {
    (0..n).fold(0, |v, i| v | (b.get(at + i).copied().unwrap_or(0) as u64) << (8 * i))
}

/// The ACPI table at `phys`, whole, if its length and checksum make sense.
fn table(phys: u64) -> Option<Vec<u8>> {
    if phys == 0 {
        return None;
    }
    let len = le(&read_phys(phys, 36), 4, 4) as usize;
    if !(36..=4 << 20).contains(&len) {
        return None;
    }
    let t = read_phys(phys, len);
    (t.iter().fold(0u8, |a, &b| a.wrapping_add(b)) == 0).then_some(t)
}

/// Reads \_S5's first two numbers out of the DSDT (or an SSDT).
fn find_s5(aml: &[u8]) -> Option<(u16, u16)> {
    const PACKAGE: u8 = 0x12;
    let at = aml.windows(5).position(|w| &w[..4] == b"_S5_" && w[4] == PACKAGE)? + 5;
    // PkgLength: its first byte's top two bits say how many more bytes it has. Then the count of
    // elements.
    let mut i = at + (*aml.get(at)? >> 6) as usize + 2;
    let mut number = || -> Option<u16> {
        let (value, size) = match *aml.get(i)? {
            0x0A => (*aml.get(i + 1)? as u16, 2),                 // a byte follows
            0x0B => (le(aml, i + 1, 2) as u16, 3),                // a word follows
            v @ (0 | 1) => (v as u16, 1),                         // Zero, One
            _ => return None,
        };
        i += size;
        Some(value)
    };
    Some((number()?, number()?))
}

/// Finds the tables. `rsdp` is the RSDP's physical address. Whether the machine can be switched off.
pub fn init(rsdp: u64) -> bool {
    let root = read_phys(rsdp, 36);
    if &root[..8] != b"RSD PTR " {
        return false;
    }
    let wide = root[15] >= 2 && le(&root, 24, 8) != 0;
    let Some(list) = table(if wide { le(&root, 24, 8) } else { le(&root, 16, 4) }) else { return false };
    let step = if wide { 8 } else { 4 };
    let tables = || list[36..].chunks_exact(step).filter_map(|e| table(le(e, 0, step)));
    let Some(fadt) = tables().find(|t| &t[..4] == b"FACP") else { return false };

    let dsdt = match le(&fadt, 140, 8) {
        0 => le(&fadt, 40, 4),
        x => x,
    };
    let sleep = table(dsdt).and_then(|t| find_s5(&t)).or_else(|| tables().filter(|t| &t[..4] == b"SSDT").find_map(|t| find_s5(&t)));
    const RESET_REG_SUP: u64 = 1 << 10;
    let power = Power {
        pm1a: le(&fadt, 64, 4) as u16,
        pm1b: le(&fadt, 68, 4) as u16,
        smi_cmd: le(&fadt, 48, 4) as u16,
        acpi_enable: fadt[52],
        sleep,
        reset: (fadt.len() > 128 && le(&fadt, 112, 4) & RESET_REG_SUP != 0).then(|| (fadt[116], le(&fadt, 120, 8), fadt[128])),
    };
    let can = power.pm1a != 0 && power.sleep.is_some();
    POWER.call_once(|| power);
    can
}

unsafe fn inw(port: u16) -> u16 {
    let value: u16;
    unsafe { asm!("in ax, dx", out("ax") value, in("dx") port, options(nomem, nostack, preserves_flags)) }
    value
}

unsafe fn outw(port: u16, value: u16) {
    unsafe { asm!("out dx, ax", in("dx") port, in("ax") value, options(nomem, nostack, preserves_flags)) }
}

/// A short wait that needs no interrupts (reading port 0x80 takes about a microsecond).
fn pause(ms: u32) {
    for _ in 0..ms * 1000 {
        unsafe { inb(0x80) };
    }
}

/// Switches the machine off. Files are already safe: every write to the disk is finished before
/// its system call returns. Stops here if the machine won't go off.
pub fn off() -> ! {
    crate::log!("switching off");
    if let Some(p) = POWER.get()
        && let (Some((a, b)), true) = (p.sleep, p.pm1a != 0)
    {
        unsafe {
            if inw(p.pm1a) & SCI_EN == 0 && p.smi_cmd != 0 && p.acpi_enable != 0 {
                outb(p.smi_cmd, p.acpi_enable);
                for _ in 0..300 {
                    if inw(p.pm1a) & SCI_EN != 0 {
                        break;
                    }
                    pause(10);
                }
            }
            // Keep the other bits, but for the sleep type (10..12) and SLP_EN.
            let with = |port: u16, kind: u16| (inw(port) & !0x3C00) | kind << 10 | SLP_EN;
            outw(p.pm1a, with(p.pm1a, a));
            if p.pm1b != 0 {
                outw(p.pm1b, with(p.pm1b, b));
            }
        }
        pause(1000);
    }
    crate::log!("the machine didn't switch off: it's safe to do it by hand");
    crate::console::write(b"\r\nIt's now safe to turn off your computer.\r\n");
    halt_forever();
}

/// Restarts the machine: ACPI's way, then the chipset's reset port, then the keyboard
/// controller's reset line.
pub fn restart() -> ! {
    crate::log!("restarting");
    unsafe {
        if let Some((space, address, value)) = POWER.get().and_then(|p| p.reset) {
            match space {
                0 => crate::mm::paging::map_mmio(address & !0xfff).add((address & 0xfff) as usize).write_volatile(value),
                1 => outb(address as u16, value),
                _ => {}
            }
            pause(100);
        }
        outb(0xCF9, 0x02);
        outb(0xCF9, 0x06);
        pause(100);
        for _ in 0..1000 {
            if inb(0x64) & 2 == 0 {
                break;
            }
            pause(1);
        }
        outb(0x64, 0xFE);
        pause(100);
    }
    halt_forever();
}
