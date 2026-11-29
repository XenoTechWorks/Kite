//! PL011 UART at the address QEMU's `virt` machine gives it (0x0900_0000), used as the kernel log.

use core::ptr::{read_volatile, write_volatile};

const UART: usize = 0x0900_0000;

const DR: usize = 0x00;
const FR: usize = 0x18;
const IBRD: usize = 0x24;
const FBRD: usize = 0x28;
const LCR_H: usize = 0x2c;
const CR: usize = 0x30;
const IMSC: usize = 0x38;
const ICR: usize = 0x44;

const FR_TXFF: u32 = 1 << 5;

fn read(offset: usize) -> u32 {
    unsafe { read_volatile((UART + offset) as *const u32) }
}

fn write(offset: usize, value: u32) {
    unsafe { write_volatile((UART + offset) as *mut u32, value) };
}

pub fn init() {
    write(CR, 0);
    // 115200 baud from QEMU's 24 MHz UART clock: 24e6 / (16 * 115200) = 13.02 -> 13, 1/64.
    write(IBRD, 13);
    write(FBRD, 1);
    // 8 bits, no parity, one stop bit, FIFOs on.
    write(LCR_H, (3 << 5) | (1 << 4));
    write(IMSC, 0);
    write(ICR, 0x7ff);
    write(CR, (1 << 0) | (1 << 8) | (1 << 9));
}

pub fn write_byte(byte: u8) {
    while read(FR) & FR_TXFF != 0 {
        core::hint::spin_loop();
    }
    write(DR, byte as u32);
}

pub fn write_str(text: &str) {
    for byte in text.bytes() {
        write_byte(byte);
    }
}
