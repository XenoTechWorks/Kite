//! aarch64 CPU state at entry.

use core::arch::asm;

/// Whether we were entered at EL1 or, with VHE, at EL2.
pub fn current_el() -> u64 {
    let el: u64;
    unsafe { asm!("mrs {}, currentel", out(reg) el) };
    (el >> 2) & 3
}

/// The Limine protocol enters with FP/SIMD disabled (`CPACR_EL1 = 0`). Rust may use it freely, so
/// enable it before anything else, and keep interrupts masked until vectors exist.
pub fn init() {
    unsafe {
        let mut cpacr: u64;
        asm!("mrs {}, cpacr_el1", out(reg) cpacr);
        cpacr |= 3 << 20;
        asm!("msr cpacr_el1, {}", in(reg) cpacr);
        asm!("isb");
        asm!("msr daifset, #0xf");
    }
}

/// Stop this CPU for good.
pub fn halt_forever() -> ! {
    loop {
        unsafe { asm!("wfi") };
    }
}
