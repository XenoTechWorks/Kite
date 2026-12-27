//! More than one CPU.
//!
//! Programs run on every CPU at once; the kernel itself runs on one at a time, under one lock (the
//! "big kernel lock", as Linux had at first). A CPU takes it on the way into the kernel (a system
//! call, an interrupt, an exception) and lets go on the way back out to a program, or when it has
//! nothing to run and waits for an interrupt. So all the kernel's code, written for one CPU, stays
//! right. The lock belongs to the CPU, not the task: a task that sleeps in the kernel and wakes on
//! another CPU just carries on there.
//!
//! The other CPUs ("application processors") are started through the bootloader (Limine's MP
//! request). Each gets its own GDT and TSS, the shared IDT, and its local APIC's timer at 100 Hz to
//! take turns between programs; device interrupts all go to the first CPU.
//!
//! Threads of one program run on several CPUs at once, so a change to their page tables must
//! reach every CPU using them before a page is freed (shootdown); and an idle CPU is woken with
//! an interrupt when something becomes runnable (kick). Both use the local APICs' IPIs.

use super::{cpu, gdt, idt, percpu};
use alloc::boxed::Box;
use core::arch::global_asm;
use core::sync::atomic::{AtomicU32, AtomicU64, AtomicUsize, Ordering};
use limine::mp::MpInfo;

/// The big kernel lock: a ticket lock (fair: CPUs get it in the order they asked).
static NEXT_TICKET: AtomicU32 = AtomicU32::new(0);
static SERVING: AtomicU32 = AtomicU32::new(0);

/// How many CPUs are running (1 until the others start).
static ONLINE: AtomicUsize = AtomicUsize::new(1);

pub fn count() -> usize {
    ONLINE.load(Ordering::Acquire)
}

/// On the way into the kernel: take the lock, unless this CPU is already in the kernel.
#[unsafe(no_mangle)]
pub extern "C" fn kernel_enter() {
    let c = percpu::this();
    if c.depth == 0 {
        let ticket = NEXT_TICKET.fetch_add(1, Ordering::Relaxed);
        while SERVING.load(Ordering::Acquire) != ticket {
            // The CPU holding the lock may be waiting for this one to forget stale translations.
            if FLUSH[c.id as usize].load(Ordering::Acquire) {
                flush_here();
            }
            core::hint::spin_loop();
        }
    }
    c.depth += 1;
}

/// On the way out: let go when leaving the kernel altogether.
#[unsafe(no_mangle)]
pub extern "C" fn kernel_exit() {
    let c = percpu::this();
    c.depth -= 1;
    if c.depth == 0 {
        SERVING.fetch_add(1, Ordering::Release);
    }
}

/// Which CPUs are halted in idle(), one bit each: a task becoming runnable wakes one of them with
/// an interrupt (kick) instead of leaving it asleep until its next timer tick, 10 ms away.
static IDLE: AtomicU32 = AtomicU32::new(0);
/// Each CPU's local APIC id, by CPU number, for sending it interrupts.
static APIC_IDS: [AtomicU32; percpu::MAX_CPUS] = [const { AtomicU32::new(0) }; percpu::MAX_CPUS];
/// Set once every CPU's local APIC can take a wakeup.
static KICKS: core::sync::atomic::AtomicBool = core::sync::atomic::AtomicBool::new(false);

/// The interrupt that wakes an idle CPU: it does nothing but end the CPU's `hlt`.
pub const WAKE_VECTOR: u64 = 49;

/// Nothing to run: let others into the kernel while this CPU waits for an interrupt. (A kick sent
/// between letting go of the lock and `hlt` isn't lost: it waits, interrupts being off, until
/// `sti; hlt` lets it in.)
pub fn idle() {
    let bit = 1 << percpu::this().id;
    IDLE.fetch_or(bit, Ordering::AcqRel);
    kernel_exit();
    cpu::wait_for_interrupt();
    kernel_enter();
    IDLE.fetch_and(!bit, Ordering::AcqRel);
}

/// Something became runnable: wake one idle CPU (not this one) to look for it.
pub fn kick() {
    if !KICKS.load(Ordering::Acquire) {
        return;
    }
    let me = 1u32 << percpu::this().id;
    let mut idle = IDLE.load(Ordering::Acquire) & !me;
    while idle != 0 {
        let cpu = idle.trailing_zeros() as usize;
        let bit = 1u32 << cpu;
        // Take it out of the idle set so a second kick goes to another CPU.
        if IDLE.fetch_and(!bit, Ordering::AcqRel) & bit != 0 {
            send_ipi(APIC_IDS[cpu].load(Ordering::Relaxed), WAKE_VECTOR as u32);
            return;
        }
        idle &= !bit;
    }
}

/// CPUs asked to forget their address translations (shootdown), by CPU number.
static FLUSH: [core::sync::atomic::AtomicBool; percpu::MAX_CPUS] = [const { core::sync::atomic::AtomicBool::new(false) }; percpu::MAX_CPUS];

fn flush_here() {
    unsafe { cpu::write_cr3(cpu::read_cr3()) };
    FLUSH[percpu::this().id as usize].store(false, Ordering::Release);
}

/// The page tables at `pml4` changed (a page unmapped, made read-only, replaced): every other CPU
/// using them forgets its translations before this returns, so a page taken away can be freed.
/// Threads of one program run on several CPUs at once, so another CPU may be running that
/// program's code right now. Called holding the kernel lock: the CPUs asked are running a program
/// (the interrupt brings them into the kernel) or waiting for the lock, and either way they flush
/// in kernel_enter's loop, without needing the lock.
pub fn shootdown(pml4: u64) {
    if !KICKS.load(Ordering::Acquire) {
        return;
    }
    let me = percpu::this().id as usize;
    let mut waiting = 0u32;
    for cpu in 0..count() {
        if cpu != me && percpu::get(cpu).cr3.load(Ordering::Acquire) == pml4 {
            FLUSH[cpu].store(true, Ordering::Release);
            send_ipi(APIC_IDS[cpu].load(Ordering::Relaxed), WAKE_VECTOR as u32);
            waiting |= 1 << cpu;
        }
    }
    while waiting != 0 {
        let cpu = waiting.trailing_zeros() as usize;
        if !FLUSH[cpu].load(Ordering::Acquire) {
            waiting &= !(1 << cpu);
        }
        core::hint::spin_loop();
    }
}

/// Interrupts another CPU (so a program running there comes into the kernel and notices it has
/// been stopped or ended).
pub fn interrupt(cpu: usize) {
    if KICKS.load(Ordering::Acquire) && cpu != percpu::this().id as usize {
        send_ipi(APIC_IDS[cpu].load(Ordering::Relaxed), WAKE_VECTOR as u32);
    }
}

fn send_ipi(apic_id: u32, vector: u32) {
    if x2apic() {
        unsafe { cpu::wrmsr(0x830, ((apic_id as u64) << 32) | vector as u64) }
    } else {
        apic_write(0x310, apic_id << 24);
        apic_write(0x300, vector);
    }
}

// ---- the local APIC (each CPU's own interrupt controller) ----

pub const TIMER_VECTOR: u64 = 48;
static APIC_MMIO: AtomicU64 = AtomicU64::new(0);

fn x2apic() -> bool {
    unsafe { cpu::rdmsr(0x1B) & (1 << 10) != 0 }
}

fn apic_write(reg: u32, value: u32) {
    if x2apic() {
        unsafe { cpu::wrmsr(0x800 + reg / 16, value as u64) }
    } else {
        unsafe { ((APIC_MMIO.load(Ordering::Relaxed) + reg as u64) as *mut u32).write_volatile(value) }
    }
}

fn apic_read(reg: u32) -> u32 {
    if x2apic() {
        unsafe { cpu::rdmsr(0x800 + reg / 16) as u32 }
    } else {
        unsafe { ((APIC_MMIO.load(Ordering::Relaxed) + reg as u64) as *const u32).read_volatile() }
    }
}

/// Tells this CPU's local APIC the interrupt it raised is handled.
pub fn eoi() {
    apic_write(0xB0, 0);
}

/// Turns on this (application) CPU's local APIC: the PIC's line stays masked here (devices
/// interrupt the first CPU only), and the timer ticks at the PIT's rate, measured against it.
fn start_local_apic() {
    apic_write(0xF0, 0x1FF); // enabled, spurious vector 0xFF
    apic_write(0x350, 1 << 16); // LINT0 masked
    apic_write(0x360, 0x400); // LINT1: NMI
    apic_write(0x3E0, 0x3); // timer: divide by 16
    // Count down from the top for 5 PIT ticks (50 ms) to learn the timer's speed.
    apic_write(0x320, 1 << 16); // masked, one-shot
    let start = super::irq::ticks();
    while super::irq::ticks() == start {
        core::hint::spin_loop();
    }
    apic_write(0x380, u32::MAX);
    let from = super::irq::ticks();
    while super::irq::ticks() < from + 5 {
        core::hint::spin_loop();
    }
    let per_tick = (u32::MAX - apic_read(0x390)) / 5;
    apic_write(0x320, (1 << 17) | TIMER_VECTOR as u32); // periodic
    apic_write(0x380, per_tick.max(1000));
}

// ---- starting the other CPUs ----

const AP_STACK: usize = 64 * 1024;
/// Each application processor's boot stack (its scheduler runs on it), by CPU number.
#[unsafe(no_mangle)]
static mut AP_STACK_TOPS: [u64; percpu::MAX_CPUS] = [0; percpu::MAX_CPUS];

// The bootloader starts an application processor here, in 64-bit mode on a stack of its own,
// with rdi = its MpInfo (whose extra argument, at 24, is our CPU number). Switch to our stack.
global_asm!(
    ".global ap_trampoline",
    "ap_trampoline:",
    "mov rax, [rdi + 24]",
    "lea rcx, [rip + AP_STACK_TOPS]",
    "mov rsp, [rcx + rax * 8]",
    "xor rbp, rbp",
    "call {main}",
    "ud2",
    main = sym ap_main,
);

unsafe extern "C" {
    fn ap_trampoline(info: &MpInfo) -> !;
}

/// Starts the other CPUs the bootloader found. Returns how many there are in all.
pub fn start(response: Option<&limine::request::MpResponse>) -> usize {
    let Some(response) = response else { return 1 };
    // The local APIC's registers, for the CPUs to share (each sees its own at the same address).
    let base = unsafe { cpu::rdmsr(0x1B) } & 0xffff_f000;
    if !x2apic() {
        APIC_MMIO.store(crate::mm::paging::map_mmio(base) as u64, Ordering::Relaxed);
    }
    // The first CPU's local APIC takes wakeups too; the PIC's interrupts keep coming through
    // LINT0 as before (ExtINT, "virtual wire" mode).
    APIC_IDS[0].store(response.bsp_lapic_id, Ordering::Relaxed);
    apic_write(0xF0, 0x1FF); // enabled, spurious vector 0xFF
    apic_write(0x350, 0x700); // LINT0: ExtINT (the PIC)
    apic_write(0x360, 0x400); // LINT1: NMI
    let mut next = 1;
    for info in response.cpus() {
        if info.lapic_id == response.bsp_lapic_id || next == percpu::MAX_CPUS {
            continue;
        }
        APIC_IDS[next].store(info.lapic_id, Ordering::Relaxed);
        let stack = Box::leak(alloc::vec![0u8; AP_STACK].into_boxed_slice());
        unsafe { AP_STACK_TOPS[next] = (stack.as_ptr() as u64 + AP_STACK as u64) & !15 };
        let expected = ONLINE.load(Ordering::Acquire) + 1;
        info.bootstrap(ap_trampoline, next as u64);
        // Wait for it to come up (it needs the PIT ticking, which the first CPU's interrupts do).
        let deadline = super::irq::ticks() + 200;
        while ONLINE.load(Ordering::Acquire) < expected && super::irq::ticks() < deadline {
            // Interrupts nest inside the lock this CPU holds (smp depth), so the PIT keeps ticking.
            cpu::wait_for_interrupt();
        }
        next += 1;
    }
    KICKS.store(true, Ordering::Release);
    count()
}

extern "C" fn ap_main(info: &MpInfo) -> ! {
    let id = info.extra_argument() as usize;
    unsafe { cpu::write_cr3(crate::mm::paging::kernel_pml4()) };
    crate::mm::paging::init_cpu();
    gdt::init(id);
    percpu::init(id);
    idt::load();
    cpu::enable_sse();
    start_local_apic();
    crate::log!("cpu {id} (local APIC {}) running", info.lapic_id);
    ONLINE.fetch_add(1, Ordering::Release);
    kernel_enter();
    crate::proc::run();
}
