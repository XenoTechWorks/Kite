//! The first page table: an identity map of the low 1 GiB as Device memory.
//!
//! Limine's base revision 6 (the only one aarch64 supports) maps the kernel, the HHDM and the
//! framebuffer, but no device MMIO. The UART lives at physical 0x0900_0000, so map it before
//! touching it. This uses the unused TTBR0 (lower half) for devices; userspace will take TTBR0
//! over later.

use core::arch::asm;

/// Linux puts its UARTs and other MMIO in the low 1 GiB on arm64; one block entry covers it.
const LOW_1G: u64 = 1 << 30;
/// Descriptor bits.
const TABLE: u64 = 0b11;
const VALID_BLOCK: u64 = 0b01;
const AF: u64 = 1 << 10;
const ATTR_DEVICE: u64 = 2 << 2; // MAIR_EL1.Attr2
const PXN: u64 = 1 << 53;
const UXN: u64 = 1 << 54;

unsafe fn read_mair() -> u64 {
    let v: u64;
    unsafe { asm!("mrs {}, mair_el1", out(reg) v) };
    v
}

unsafe fn write_mair(v: u64) {
    unsafe { asm!("msr mair_el1, {}", in(reg) v) };
}

unsafe fn read_tcr() -> u64 {
    let v: u64;
    unsafe { asm!("mrs {}, tcr_el1", out(reg) v) };
    v
}

unsafe fn write_tcr(v: u64) {
    unsafe { asm!("msr tcr_el1, {}", in(reg) v) };
}

/// Map physical 0..1 GiB at the same virtual addresses, then point TTBR0_EL1 at the result.
pub fn init_early() {
    let l1 = crate::mm::frame::alloc().expect("no page for the level-1 table");
    let l0 = crate::mm::frame::alloc().expect("no page for the level-0 table");

    unsafe {
        // One 1 GiB block: read/write at EL1, Device-nGnRnE (MAIR attr 2), never executable.
        let block = (0 & !(LOW_1G - 1)) | ATTR_DEVICE | AF | PXN | UXN | VALID_BLOCK;
        *(crate::mm::phys_to_virt(l1) as *mut u64) = block;
        // Level 0 entry 0 points at the level-1 table.
        *(crate::mm::phys_to_virt(l0) as *mut u64) = l1 | TABLE;

        // MAIR attr 2 = Device-nGnRnE (0x00); leave Limine's attr 0 (normal) and 1 (framebuffer).
        let mair = read_mair() & !(0xff << 16);
        write_mair(mair);

        // 4 KiB granule, 48-bit lower-half addresses: T0SZ = 16, TG0 = 0, walks enabled.
        let mut tcr = read_tcr();
        tcr = (tcr & !0x3f) | 16;
        tcr &= !(0b11 << 14);
        tcr &= !(1 << 7);
        write_tcr(tcr);

        asm!("dsb ishst");
        asm!("msr ttbr0_el1, {}", in(reg) l0);
        asm!("tlbi vmalle1");
        asm!("dsb ish");
        asm!("isb");
    }
}
