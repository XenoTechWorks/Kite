//! Kite: a kernel that runs Linux programs as they are, by speaking Linux's system call
//! language. This file brings the machine up and starts the first program.

#![no_std]
#![no_main]

extern crate alloc;

mod arch;
mod mm;

#[cfg(target_arch = "x86_64")]
mod boot;
#[cfg(target_arch = "x86_64")]
mod audio;
#[cfg(target_arch = "x86_64")]
mod console;
#[cfg(target_arch = "x86_64")]
mod drivers;
#[cfg(target_arch = "x86_64")]
mod font;
#[cfg(target_arch = "x86_64")]
mod fs;
#[cfg(target_arch = "x86_64")]
mod keyboard;
#[cfg(target_arch = "x86_64")]
mod mouse;
#[cfg(target_arch = "x86_64")]
mod net;
#[cfg(target_arch = "x86_64")]
mod proc;
#[cfg(target_arch = "x86_64")]
mod pty;
#[cfg(target_arch = "x86_64")]
mod smbios;
#[cfg(target_arch = "x86_64")]
mod splash;
#[cfg(target_arch = "x86_64")]
mod sys;
#[cfg(target_arch = "x86_64")]
mod term;
#[cfg(target_arch = "x86_64")]
mod time;
#[cfg(target_arch = "x86_64")]
mod title_font;
#[cfg(target_arch = "x86_64")]
mod tty;

#[cfg(target_arch = "x86_64")]
use arch::{gdt, idt, irq};
use arch::serial;
use core::fmt::Write;
use limine::{BaseRevision, RequestsEndMarker, RequestsStartMarker};
use limine::request::{ExecutableCmdlineRequest, ExecutableFileRequest, FramebufferRequest, HhdmRequest, MemmapRequest, ModulesRequest, MpRequest, RsdpRequest, SmbiosRequest};

// What we ask Limine for. It fills in the responses before jumping to kmain.
#[used]
#[unsafe(link_section = ".limine_requests_start")]
static REQUESTS_START: RequestsStartMarker = RequestsStartMarker::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static BASE_REVISION: BaseRevision = BaseRevision::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static HHDM: HhdmRequest = HhdmRequest::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static MEMMAP: MemmapRequest = MemmapRequest::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static FRAMEBUFFER: FramebufferRequest = FramebufferRequest::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static MODULES: ModulesRequest = ModulesRequest::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static SMBIOS: SmbiosRequest = SmbiosRequest::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static RSDP: RsdpRequest = RsdpRequest::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static CMDLINE: ExecutableCmdlineRequest = ExecutableCmdlineRequest::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static KERNEL_FILE: ExecutableFileRequest = ExecutableFileRequest::new();
#[used]
#[unsafe(link_section = ".limine_requests")]
static MP: MpRequest = MpRequest::new(0);
// On aarch64 the kernel maps device MMIO itself, and 4-level paging means a 4 KiB granule.
#[cfg(target_arch = "aarch64")]
#[used]
#[unsafe(link_section = ".limine_requests")]
static PAGING_MODE: limine::request::PagingModeRequest =
    limine::request::PagingModeRequest::new_exact(limine::paging::PagingMode::AARCH64_4LVL);
#[used]
#[unsafe(link_section = ".limine_requests_end")]
static REQUESTS_END: RequestsEndMarker = RequestsEndMarker::new();

pub const VERSION: &str = "0.2.1";

struct SerialWriter;

impl Write for SerialWriter {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        serial::write_str(s);
        Ok(())
    }
}

/// Kernel log line, on the serial port only (the screen belongs to programs).
#[macro_export]
macro_rules! log {
    ($($arg:tt)*) => {{
        use core::fmt::Write as _;
        let _ = write!($crate::LogWriter, "[kernel] ");
        let _ = writeln!($crate::LogWriter, $($arg)*);
    }};
}

pub struct LogWriter;

impl Write for LogWriter {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        SerialWriter.write_str(s)
    }
}

/// Message for both the serial port and the screen.
#[cfg(target_arch = "x86_64")]
fn announce(text: &str) {
    serial::write_str(text);
    console::write(text.as_bytes());
}

#[cfg(target_arch = "x86_64")]
#[unsafe(no_mangle)]
extern "C" fn kmain() -> ! {
    serial::init();
    log!("Kite {VERSION} starting");
    if !BASE_REVISION.is_supported() {
        log!("the bootloader doesn't support Limine base revision {}", BaseRevision::MAX_SUPPORTED);
        arch::cpu::halt_forever();
    }

    gdt::init(0);
    arch::percpu::init(0);
    idt::init();
    // The first CPU is in the kernel from here on (the big kernel lock, arch/smp.rs).
    arch::smp::kernel_enter();

    let hhdm = HHDM.response().expect("no HHDM response").offset;
    let memmap = MEMMAP.response().expect("no memory map").entries();
    mm::init(hhdm, memmap);
    boot::set_cmdline(CMDLINE.response().map_or("", |r| r.cmdline()));
    let screen = FRAMEBUFFER.response().and_then(|r| r.framebuffers().first().copied());
    if let Some(fb) = screen {
        console::init(fb);
    }
    announce(&alloc::format!("\x1b[1;36mKite\x1b[0m {VERSION}\n\n"));
    // On the way to the desktop, the splash (the messages are written under it); with `text`,
    // just the messages.
    if !boot::option("text") {
        console::splash_begin(15);
    }
    // From here on, each step says how it went, the way Linux distributions do.
    if !boot::cmdline().is_empty() {
        boot::ok(&alloc::format!("Kernel command line: {}", boot::cmdline()));
    }
    let (free, total) = mm::frame::stats();
    boot::ok(&alloc::format!("Memory: {} MiB free of {} MiB, kernel heap 256 MiB", free * 4 / 1024, total * 4 / 1024));
    match screen {
        Some(fb) => boot::ok(&alloc::format!("Screen: {}x{}, {}-bit framebuffer from the bootloader", fb.width, fb.height, fb.bpp)),
        None => boot::warn("No screen: only the serial port works"),
    }

    time::init();
    arch::cpuid::mark_boot();
    boot::ok("Started the clock (CMOS real-time clock, PIT timer)");
    tty::init();
    proc::init();
    boot::ok("Started the scheduler (processes, threads, signals)");
    fs::init_devices();
    let dmi = match SMBIOS.response() {
        Some(r) => smbios::read(r.entry_32 as *const u8, r.entry_64 as *const u8),
        None => smbios::Dmi::default(),
    };
    match dmi.fields.iter().find(|(n, _)| *n == "product_name") {
        Some((_, name)) => boot::ok(&alloc::format!("Machine: {name} (SMBIOS)")),
        None => boot::warn("Machine: unknown (no SMBIOS tables)"),
    }
    fs::sysfs::init(&dmi);
    // (The bootloader gives the RSDP's address in the direct map.)
    match RSDP.response().is_some_and(|r| arch::power::init((r.address as u64).wrapping_sub(hhdm))) {
        true => boot::ok("Power: ACPI (restart and shut down)"),
        false => boot::warn("Power: no usable ACPI tables; the machine can't switch itself off"),
    }
    let disks = drivers::virtio_blk::init();
    for (i, mib) in disks.iter().enumerate() {
        boot::ok(&alloc::format!("Disk: /dev/{}, virtio-blk, {mib} MiB", drivers::virtio_blk::name(i)));
    }
    fs::install_disk_devices();
    // The ISO (and the build's own runs) bring the system in a boot archive and run it from
    // memory, with home on a disk when there is one. An installed system has no archive: it's on
    // the disk, in the partition the installer called "Kite system".
    match MODULES.response().and_then(|r| r.modules().iter().find(|m| m.cmdline() == "initramfs").copied()) {
        Some(module) => {
            let count = fs::cpio::unpack(module.data());
            boot::ok(&alloc::format!("Unpacked the root file system: {count} files (cpio initramfs)"));
            // What the bootloader loaded, for the installer to copy onto a disk.
            fs::install_static("/boot/initramfs.cpio", module.data());
        }
        None => match fs::mount_root() {
            Some(Ok(device)) => boot::ok(&alloc::format!("Mounted / (ext2 on /dev/{device})")),
            Some(Err(why)) => boot::report(boot::Status::Failed, &alloc::format!("Couldn't mount the system partition: {why}")),
            None => boot::report(boot::Status::Failed, "No root file system (no initramfs module and no Kite system partition)"),
        },
    }
    if let Some(kernel) = KERNEL_FILE.response() {
        fs::install_static("/boot/kernel", kernel.executable_file().data());
    }
    let tablet = drivers::virtio_input::init();
    match drivers::virtio_net::init() {
        Some(mac) => {
            let c = net::config();
            let ip = |a: [u8; 4]| alloc::format!("{}.{}.{}.{}", a[0], a[1], a[2], a[3]);
            boot::ok(&alloc::format!(
                "Network: virtio-net {:02x}:{:02x}:{:02x}:{:02x}:{:02x}:{:02x}, IPv4 {} (gateway {}, DNS {}), TCP and UDP",
                mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], ip(c.ip), ip(c.gateway), ip(c.dns)
            ));
        }
        None => boot::warn("No network card: networking is off"),
    }
    match drivers::virtio_snd::init() {
        Some((rate, channels)) => boot::ok(&alloc::format!("Sound: virtio-snd, {rate} Hz, {channels} channel{} (/dev/dsp)", if channels == 1 { "" } else { "s" })),
        None => boot::warn("No sound card: no sound"),
    }
    if !fs::root_on_disk() {
        if disks.is_empty() {
            boot::warn("No disk: files in /root last only until a reboot");
        }
        match fs::mount_disk("/root") {
            Some(Ok(device)) => boot::ok(&alloc::format!("Mounted /root (ext2 on /dev/{device})")),
            Some(Err(why)) => boot::warn(&alloc::format!("Couldn't mount the disk at /root: {why}")),
            None => {}
        }
    }
    match (mouse::init(), tablet) {
        (_, true) => boot::ok("Pointer: virtio tablet (absolute), PS/2 keyboard"),
        (Some(wheel), false) => boot::ok(if wheel { "Pointer: PS/2 mouse with a wheel, PS/2 keyboard" } else { "Pointer: PS/2 mouse, PS/2 keyboard" }),
        (None, false) => boot::warn("No mouse found; PS/2 keyboard"),
    }
    irq::init();
    boot::ok("Interrupts on: 8259 PIC through the local APIC, timer at 100 Hz");
    let cpus = arch::smp::start(MP.response());
    fs::sysfs::cpus(cpus);
    boot::ok(&if cpus == 1 {
        alloc::string::String::from("CPUs: 1")
    } else {
        alloc::format!("CPUs: {cpus}, the others started (local APIC timers, one big kernel lock)")
    });

    // The same order Linux tries.
    let started = ["/sbin/init", "/etc/init", "/bin/init", "/bin/sh"].iter().find(|path| match proc::spawn_init(path) {
        Ok(()) => {
            log!("started {path} as pid 1");
            boot::ok(&alloc::format!("Started {path} (pid 1)"));
            true
        }
        Err(e) => {
            if e != sys::errno::ENOENT {
                log!("{path}: error {e}");
            }
            false
        }
    });
    if started.is_none() {
        announce("No init program found (tried /sbin/init, /etc/init, /bin/init, /bin/sh).\n");
        arch::cpu::halt_forever();
    }
    proc::run();
}

/// ARM's first steps: no GDT/IDT and no userspace yet, so this brings up the heap and the page
/// table for the serial port, says what the bootloader gave us, and stops. It is the beachhead the
/// rest of the port grows from.
#[cfg(target_arch = "aarch64")]
#[unsafe(no_mangle)]
extern "C" fn kmain() -> ! {
    arch::cpu::init();
    if !BASE_REVISION.is_supported() {
        arch::cpu::halt_forever();
    }

    let hhdm = HHDM.response().expect("no HHDM response").offset;
    let memmap = MEMMAP.response().expect("no memory map").entries();
    mm::init(hhdm, memmap);
    // Limine leaves device memory unmapped (base revision 6), so map the low 1 GiB identity as
    // Device memory before touching the UART.
    arch::mmu::init_early();
    serial::init();

    log!("Kite {VERSION} starting on aarch64 at EL{}", arch::cpu::current_el());
    let (free, total) = mm::frame::stats();
    ok(&alloc::format!("Memory: {} MiB free of {} MiB", free * 4 / 1024, total * 4 / 1024));
    ok(&alloc::format!("HHDM: physical memory at {:#x}", hhdm));
    match FRAMEBUFFER.response().and_then(|r| r.framebuffers().first().copied()) {
        Some(fb) => ok(&alloc::format!("Screen: {}x{}, {}-bit framebuffer", fb.width, fb.height, fb.bpp)),
        None => warn("No screen"),
    }
    match CMDLINE.response() {
        Some(r) if !r.cmdline().is_empty() => ok(&alloc::format!("Kernel command line: {}", r.cmdline())),
        _ => {}
    }
    log!("aarch64 bring-up complete; halting");
    arch::cpu::halt_forever();
}

#[cfg(target_arch = "aarch64")]
fn report(tag: &str, text: &str) {
    serial::write_str(&alloc::format!("[{tag}] {text}\n"));
}

#[cfg(target_arch = "aarch64")]
fn ok(text: &str) {
    report("\x1b[1;32m  OK  \x1b[0m", text);
}

#[cfg(target_arch = "aarch64")]
fn warn(text: &str) {
    report("\x1b[1;33m WARN \x1b[0m", text);
}

#[panic_handler]
fn panic(info: &core::panic::PanicInfo) -> ! {
    let message = alloc::format!("\n\x1b[1;31mkernel panic:\x1b[0m {info}\n");
    serial::write_str(&message);
    #[cfg(target_arch = "x86_64")]
    {
        // The console lock might be held by the code that panicked; don't wait for it.
        console::try_write(message.as_bytes());
    }
    arch::cpu::halt_forever();
}
