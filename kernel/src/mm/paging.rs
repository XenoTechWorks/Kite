//! Four-level x86-64 page tables. Each process gets its own lower half (user memory); the upper half
//! (kernel, heap, direct map) is shared by pointing every process at the kernel's upper-half tables.

use alloc::collections::BTreeMap;
use alloc::sync::Arc;
use alloc::vec::Vec;
use super::{PAGE_SIZE, frame, phys_to_virt};
use crate::arch::cpu;
use core::sync::atomic::{AtomicU64, Ordering};

pub const PRESENT: u64 = 1;
pub const WRITABLE: u64 = 1 << 1;
pub const USER: u64 = 1 << 2;
pub const HUGE: u64 = 1 << 7;
pub const NO_EXECUTE: u64 = 1 << 63;
/// One of the bits the processor leaves to us: the page is held by others too (mm/shared.rs), so
/// unmapping it lets go of it rather than freeing it.
pub const SHARED: u64 = 1 << 9;
/// Anonymous memory with an address but no physical page yet, in a not-present entry. Without USER
/// it's a PROT_NONE reservation; with USER (and the access flags it will have) the page is made,
/// zeroed, the first time it's touched (`materialize`): a program mapping a big region and using
/// a little of it doesn't pay for the rest.
pub const RESERVED: u64 = 1 << 10;
/// With RESERVED: the page comes from a file mapping (AddressSpace::files), read in when it's
/// first touched.
pub const FILE: u64 = 1 << 54;
/// How many pages a first touch of a file mapping reads in at once (the ones after it, if they're
/// waiting too): a library is read 64 KiB at a time, not 4.
const FILE_AROUND: u64 = 16;
/// A private page fork left in both parent and child (counted in mm/shared.rs, as SHARED pages
/// are) until one of them writes to it and gets a copy of its own: copy-on-write.
pub const COW: u64 = 1 << 11;
/// With COW: the program may write to the page. WRITABLE is off until it's copied, so the first
/// write faults; it comes back then.
pub const COW_WRITE: u64 = 1 << 52;
const ADDRESS_MASK: u64 = 0x000f_ffff_ffff_f000;

/// Programs may use addresses below this; everything above belongs to the kernel.
pub const USER_END: u64 = 0x0000_8000_0000_0000;

static KERNEL_PML4: AtomicU64 = AtomicU64::new(0);

/// Lets this CPU use the no-execute bit (each CPU, once).
pub fn init_cpu() {
    unsafe { cpu::wrmsr(cpu::MSR_EFER, cpu::rdmsr(cpu::MSR_EFER) | 1 << 11) };
}

/// The kernel's own top-level table (what the bootloader set up; every process shares its upper half).
pub fn kernel_pml4() -> u64 {
    KERNEL_PML4.load(Ordering::Relaxed)
}

/// Switches this CPU to the kernel's own tables (when it isn't running a task, so the tables of
/// one that ends can be freed).
pub fn activate_kernel() {
    crate::arch::percpu::this().cr3.store(0, Ordering::Release);
    unsafe { cpu::write_cr3(kernel_pml4()) }
}

pub fn init() {
    init_cpu(); // NX bit usable
    let pml4 = cpu::read_cr3() & ADDRESS_MASK;
    KERNEL_PML4.store(pml4, Ordering::Relaxed);
    // Make sure every upper-half slot has a table, so mappings the kernel adds later are seen by all
    // processes (they copy these slots once, when created).
    let table = table(pml4);
    for entry in &mut table[256..] {
        if *entry & PRESENT == 0 {
            *entry = frame::alloc().expect("out of memory") | PRESENT | WRITABLE;
        }
    }
}

/// Makes a page of device registers (memory-mapped I/O) reachable at phys_to_virt(phys), uncached.
pub fn map_mmio(phys: u64) -> *mut u8 {
    let va = super::phys_to_virt(phys) as u64;
    let kernel = AddressSpace { pml4: KERNEL_PML4.load(Ordering::Relaxed), files: BTreeMap::new() };
    // Already covered (possibly by a large page of the direct map)?
    if kernel.translate(va).is_none() && !kernel.is_huge_mapped(va) {
        const CACHE_DISABLE: u64 = 1 << 4;
        const WRITE_THROUGH: u64 = 1 << 3;
        let e = kernel.entry(va, true).expect("out of memory");
        *e = (phys & ADDRESS_MASK) | PRESENT | WRITABLE | CACHE_DISABLE | WRITE_THROUGH | NO_EXECUTE;
        unsafe { core::arch::asm!("invlpg [{}]", in(reg) va) };
    }
    core::mem::forget(kernel); // it's the kernel's own tables: never free them
    va as *mut u8
}

/// Gives back the page a (present) page-table entry maps: freed, or let go of if it's shared.
fn drop_page(entry: u64) {
    if entry & RESERVED != 0 {
        return;
    }
    if entry & (SHARED | COW) != 0 {
        super::shared::release(entry & ADDRESS_MASK);
    } else {
        frame::free(entry & ADDRESS_MASK);
    }
}

/// The flags a page of one's own would have instead of a copy-on-write one: writable again if the
/// program may write to it.
pub fn private_flags(flags: u64) -> u64 {
    let flags = flags & !COW;
    if flags & COW_WRITE != 0 { (flags & !COW_WRITE) | WRITABLE } else { flags }
}

fn table(phys: u64) -> &'static mut [u64; 512] {
    unsafe { &mut *(phys_to_virt(phys) as *mut [u64; 512]) }
}

fn index(va: u64, level: u32) -> usize {
    ((va >> (12 + 9 * level)) & 511) as usize
}

pub struct AddressSpace {
    pub pml4: u64,
    /// File mappings, by start address, for reading in their pages as they're first touched.
    /// Pages already read don't look here any more; the record stays until the range is unmapped,
    /// naming the file for /proc/<pid>/maps and map_files.
    files: BTreeMap<u64, FileMap>,
}

/// [start, end) of an address space shows `node` from `offset` on.
#[derive(Clone)]
struct FileMap {
    end: u64,
    node: Arc<crate::fs::Node>,
    offset: u64,
    /// The file's path when it was mapped.
    path: Arc<str>,
}

impl AddressSpace {
    pub fn new() -> Option<Self> {
        let pml4 = frame::alloc()?;
        let kernel = table(KERNEL_PML4.load(Ordering::Relaxed));
        table(pml4)[256..].copy_from_slice(&kernel[256..]);
        Some(AddressSpace { pml4, files: BTreeMap::new() })
    }

    pub fn activate(&self) {
        crate::arch::percpu::this().cr3.store(self.pml4, Ordering::Release);
        unsafe { cpu::write_cr3(self.pml4) }
    }

    /// The page table entry for `va`, creating the tables on the way when `create` is set.
    fn entry(&self, va: u64, create: bool) -> Option<&'static mut u64> {
        let mut t = table(self.pml4);
        for level in (1..4).rev() {
            let e = &mut t[index(va, level)];
            if *e & PRESENT == 0 {
                if !create {
                    return None;
                }
                *e = frame::alloc()? | PRESENT | WRITABLE | USER;
            }
            if *e & HUGE != 0 {
                return None;
            }
            t = table(*e & ADDRESS_MASK);
        }
        Some(&mut t[index(va, 0)])
    }

    /// Whether `va` sits inside a 2 MiB or 1 GiB page.
    fn is_huge_mapped(&self, va: u64) -> bool {
        let mut t = table(self.pml4);
        for level in (1..4).rev() {
            let e = t[index(va, level)];
            if e & PRESENT == 0 {
                return false;
            }
            if e & HUGE != 0 {
                return true;
            }
            t = table(e & ADDRESS_MASK);
        }
        false
    }

    /// Maps one page. Returns false when out of memory.
    pub fn map(&mut self, va: u64, phys: u64, flags: u64) -> bool {
        match self.entry(va, true) {
            Some(e) => {
                let old = *e;
                *e = phys | flags | PRESENT;
                if old & PRESENT != 0 {
                    // Forgotten everywhere before the old page goes.
                    self.flush_page(va);
                    drop_page(old);
                }
                true
            }
            None => false,
        }
    }

    /// Maps a fresh zeroed page at `va` if nothing is mapped there. Takes `&self` like `entry`: the
    /// page tables live outside this struct (for growing a stack while a system call reads it).
    pub fn map_new_page(&self, va: u64, flags: u64) -> bool {
        // A PROT_NONE reservation is occupied virtual space, not a free stack page.
        if self.is_reserved(va) {
            return false;
        }
        if self.translate(va).is_some() {
            return true;
        }
        let Some(page) = frame::alloc() else { return false };
        match self.entry(va & !(PAGE_SIZE - 1), true) {
            Some(e) => {
                *e = page | flags | PRESENT;
                true
            }
            None => {
                frame::free(page);
                false
            }
        }
    }

    /// Anonymous memory over [start, end), made page by page as it's first touched.
    pub fn map_lazy(&mut self, start: u64, end: u64, flags: u64) -> bool {
        let mut va = start & !(PAGE_SIZE - 1);
        while va < end {
            let Some(e) = self.entry(va, true) else { return false };
            if *e & PRESENT == 0 {
                *e = RESERVED | (flags & !PRESENT);
            }
            va += PAGE_SIZE;
        }
        true
    }

    /// The access flags of a page still waiting to be touched (see RESERVED), if `va` is one.
    pub fn lazy_flags(&self, va: u64) -> Option<u64> {
        self.entry(va & !(PAGE_SIZE - 1), false).map(|e| *e).filter(|e| e & (PRESENT | RESERVED | USER | FILE) == RESERVED | USER).map(|e| e & !RESERVED)
    }

    /// Whether `va` is a file mapping's page that hasn't been read in yet.
    fn is_untouched_file(&self, va: u64) -> bool {
        self.entry(va & !(PAGE_SIZE - 1), false).is_some_and(|e| *e & (PRESENT | RESERVED | USER | FILE) == RESERVED | USER | FILE)
    }

    /// Maps [start, end) to `node` from `offset`, each page read in when it's first touched
    /// (`materialize`), with access `flags`. The range must be unmapped.
    pub fn map_file(&mut self, start: u64, end: u64, flags: u64, node: Arc<crate::fs::Node>, offset: u64, path: Arc<str>) -> bool {
        self.forget_files(start, end);
        let mut va = start;
        while va < end {
            let Some(e) = self.entry(va, true) else { return false };
            *e = RESERVED | FILE | (flags & !PRESENT);
            va += PAGE_SIZE;
        }
        self.files.insert(start, FileMap { end, node, offset, path });
        true
    }

    /// Records that [start, end), already filled in (exec copies a program in), shows `node` from
    /// `offset`: only for its name in /proc/<pid>/maps and map_files (and for madvise, which
    /// reads such a page from the file again). The range must not overlap another file mapping.
    pub fn name_range(&mut self, start: u64, end: u64, node: Arc<crate::fs::Node>, offset: u64, path: Arc<str>) {
        self.forget_files(start, end);
        self.files.insert(start, FileMap { end, node, offset, path });
    }

    /// The file mappings: (start, end, offset in the file, path), in address order.
    pub fn file_maps(&self) -> Vec<(u64, u64, u64, Arc<str>)> {
        self.files.iter().map(|(&start, m)| (start, m.end, m.offset, m.path.clone())).collect()
    }

    /// Drops the file mappings' records for [start, end), keeping the parts outside it.
    fn forget_files(&mut self, start: u64, end: u64) {
        let hit: Vec<u64> = self.files.range(..end).filter(|(_, m)| m.end > start).map(|(&k, _)| k).collect();
        for k in hit {
            let m = self.files.remove(&k).unwrap();
            if k < start {
                self.files.insert(k, FileMap { end: start, node: m.node.clone(), offset: m.offset, path: m.path.clone() });
            }
            if m.end > end {
                self.files.insert(end, FileMap { end: m.end, offset: m.offset + (end - k), node: m.node, path: m.path });
            }
        }
    }

    /// Reads in the file pages of [start, end) still waiting to be touched (before moving them).
    pub fn materialize_files(&self, start: u64, end: u64) {
        let mut va = start & !(PAGE_SIZE - 1);
        while va < end {
            if self.is_untouched_file(va) {
                self.materialize(va);
            }
            va += PAGE_SIZE;
        }
    }

    /// Reads in the file page at `va`, and up to FILE_AROUND - 1 after it that are waiting too.
    fn materialize_file(&self, va: u64) -> bool {
        let Some((&start, map)) = self.files.range(..=va).next_back() else { return false };
        if va >= map.end {
            return false;
        }
        let mut n = 1;
        while n < FILE_AROUND && va + n * PAGE_SIZE < map.end && self.is_untouched_file(va + n * PAGE_SIZE) {
            n += 1;
        }
        let mut buf = alloc::vec![0u8; (n * PAGE_SIZE) as usize];
        let at = map.offset + (va - start);
        let mut got = 0;
        while got < buf.len() {
            match map.node.read_at(at + got as u64, &mut buf[got..]) {
                Ok(0) | Err(_) => break, // past the end: zeros
                Ok(k) => got += k,
            }
        }
        for i in 0..n {
            let page_va = va + i * PAGE_SIZE;
            let Some(e) = self.entry(page_va, false) else { return i > 0 };
            let flags = *e & !(RESERVED | FILE);
            let Some(page) = frame::alloc() else { return i > 0 };
            let from = (i * PAGE_SIZE) as usize;
            unsafe { core::ptr::copy_nonoverlapping(buf[from..].as_ptr(), phys_to_virt(page), PAGE_SIZE as usize) };
            *e = page | flags | PRESENT;
        }
        true
    }

    /// Makes the page at `va` if it's waiting to be touched: true if it did. (A page may be made
    /// for a read too; Linux would map its shared zero page.)
    pub fn materialize(&self, va: u64) -> bool {
        let va = va & !(PAGE_SIZE - 1);
        if self.is_untouched_file(va) {
            return self.materialize_file(va);
        }
        let Some(flags) = self.lazy_flags(va) else { return false };
        let Some(page) = frame::alloc() else { return false };
        match self.entry(va, false) {
            Some(e) => {
                *e = page | flags | PRESENT;
                true
            }
            None => {
                frame::free(page);
                false
            }
        }
    }

    /// Maps fresh zeroed pages over [start, end) that aren't mapped yet.
    pub fn map_zeroed(&mut self, start: u64, end: u64, flags: u64) -> bool {
        let mut va = start & !(PAGE_SIZE - 1);
        while va < end {
            if self.translate(va).is_none() {
                let Some(page) = frame::alloc() else { return false };
                if !self.map(va, page, flags) {
                    frame::free(page);
                    return false;
                }
            }
            va += PAGE_SIZE;
        }
        true
    }

    /// Reserve inaccessible anonymous memory without committing RAM. glibc reserves
    /// large aligned arenas this way, then mprotects only the portion it uses.
    pub fn reserve(&mut self, start: u64, end: u64) -> bool {
        self.forget_files(start, end);
        let mut va = start;
        let mut gone = Vec::new();
        let mut ok = true;
        while va < end {
            let Some(e) = self.entry(va, true) else {
                ok = false;
                break;
            };
            if *e & PRESENT != 0 {
                gone.push(*e);
            }
            *e = RESERVED;
            va += PAGE_SIZE;
        }
        if !gone.is_empty() {
            self.flush();
            gone.into_iter().for_each(drop_page);
        }
        ok
    }

    /// A PROT_NONE reservation (not memory waiting to be touched).
    pub fn is_reserved(&self, va: u64) -> bool {
        self.entry(va, false).is_some_and(|e| *e & (RESERVED | USER) == RESERVED)
    }

    pub fn is_mapped(&self, va: u64) -> bool {
        self.entry(va, false).is_some_and(|e| *e & (PRESENT | RESERVED) != 0)
    }

    /// Removes and frees the pages in [start, end). They're freed once no CPU can reach them.
    pub fn unmap_range(&mut self, start: u64, end: u64) {
        self.forget_files(start, end);
        let mut va = start & !(PAGE_SIZE - 1);
        let mut gone = Vec::new();
        while va < end {
            if let Some(e) = self.entry(va, false) {
                if *e & PRESENT != 0 {
                    gone.push(*e);
                }
                *e = 0;
            }
            va += PAGE_SIZE;
        }
        self.flush();
        gone.into_iter().for_each(drop_page);
    }

    /// madvise(MADV_DONTNEED): the private pages of [start, end) are given back and read as new
    /// when next touched: zeros, or the file's contents in a file mapping. Go counts on this: it
    /// hands memory back this way and takes it as zeroed when it uses it again, so pages that kept
    /// their old contents put stale data (old pixels) into objects it took to be cleared. Shared
    /// pages stay: their contents are the file's, or every sharer's.
    pub fn discard(&mut self, start: u64, end: u64) {
        let mut va = start & !(PAGE_SIZE - 1);
        let mut gone = Vec::new();
        while va < end {
            if let Some(e) = self.entry(va, false) {
                if *e & (PRESENT | USER) == PRESENT | USER && *e & SHARED == 0 {
                    let file = self.files.range(..=va).next_back().is_some_and(|(_, m)| m.end > va);
                    gone.push(*e);
                    // (Accessed and dirty go too: bits 5 and 6.)
                    let flags = private_flags(*e & !ADDRESS_MASK) & !(PRESENT | 1 << 5 | 1 << 6);
                    *e = RESERVED | flags | if file { FILE } else { 0 };
                }
            }
            va += PAGE_SIZE;
        }
        if !gone.is_empty() {
            self.flush();
            gone.into_iter().for_each(drop_page);
        }
    }

    pub fn protect_range(&mut self, start: u64, end: u64, flags: u64) -> bool {
        let mut va = start & !(PAGE_SIZE - 1);
        while va < end {
            if let Some(e) = self.entry(va, false) {
                if *e & (PRESENT | RESERVED) == RESERVED {
                    // Still untouched: it keeps waiting, with the new access (none: a reservation).
                    *e = (*e & FILE) | if flags & USER != 0 { RESERVED | (flags & !PRESENT) } else { RESERVED };
                }
                if *e & PRESENT != 0 {
                    // A copy-on-write page stays read-only until it's copied, writable or not.
                    let flags = if *e & COW != 0 && flags & WRITABLE != 0 { (flags & !WRITABLE) | COW_WRITE } else { flags };
                    *e = (*e & ADDRESS_MASK) | (*e & (SHARED | COW)) | flags | PRESENT;
                }
            }
            va += PAGE_SIZE;
        }
        self.flush();
        true
    }

    /// The page-table entries on the way to `va` (PML4, PDPT, PD, PT), 0 past a missing one: for
    /// saying what was there when a program faults where it shouldn't.
    pub fn entries(&self, va: u64) -> [u64; 4] {
        let mut out = [0; 4];
        let mut t = table(self.pml4);
        for (i, level) in (0..4).rev().enumerate() {
            let e = t[index(va, level)];
            out[i] = e;
            if e & PRESENT == 0 || (level > 0 && e & HUGE != 0) || level == 0 {
                break;
            }
            t = table(e & ADDRESS_MASK);
        }
        out
    }

    /// The mapped user memory as runs of pages with the same access, for /proc/<pid>/maps:
    /// (start, end, "rwxp"-style permissions). A reservation (PROT_NONE) is "---p".
    pub fn regions(&self) -> Vec<(u64, u64, [u8; 4])> {
        let mut out: Vec<(u64, u64, [u8; 4])> = Vec::new();
        self.walk(|va, e| {
            let perms = if e & USER == 0 {
                *b"---p"
            } else {
                [
                    b'r',
                    if e & (WRITABLE | COW_WRITE) != 0 { b'w' } else { b'-' },
                    if e & NO_EXECUTE == 0 { b'x' } else { b'-' },
                    if e & SHARED != 0 { b's' } else { b'p' },
                ]
            };
            match out.last_mut() {
                Some(last) if last.1 == va && last.2 == perms => last.1 = va + PAGE_SIZE,
                _ => out.push((va, va + PAGE_SIZE, perms)),
            }
        });
        out
    }

    /// (physical page, flags) for a mapped address.
    pub fn translate(&self, va: u64) -> Option<(u64, u64)> {
        let e = self.entry(va, false)?;
        if *e & PRESENT == 0 {
            return None;
        }
        Some((*e & ADDRESS_MASK, *e & !ADDRESS_MASK))
    }

    /// Brings every other CPU running on these tables into the kernel, where they wait for the
    /// kernel lock (held by this CPU) and so run none of the program until this system call is
    /// over: for changes that must not race with the program's other threads.
    pub fn hold_others(&self) {
        crate::arch::smp::shootdown(self.pml4);
    }

    /// Forgets every translation of these tables: here, if they're in use, and on every other
    /// CPU using them (other threads of the program may be running there).
    fn flush(&self) {
        if cpu::read_cr3() & ADDRESS_MASK == self.pml4 {
            unsafe { cpu::write_cr3(self.pml4) };
        }
        crate::arch::smp::shootdown(self.pml4);
    }

    /// Forgets the translation of one page (the other CPUs using these tables forget them all).
    fn flush_page(&self, va: u64) {
        if cpu::read_cr3() & ADDRESS_MASK == self.pml4 {
            unsafe { core::arch::asm!("invlpg [{}]", in(reg) va) };
        }
        crate::arch::smp::shootdown(self.pml4);
    }

    /// Makes the page at `va` this address space's own if fork left it copy-on-write: a copy, or
    /// the page itself when nobody else holds it any more. Writable again if the program may write
    /// to it. False only when there's no memory for the copy.
    pub fn unshare(&self, va: u64) -> bool {
        let va = va & !(PAGE_SIZE - 1);
        let Some(e) = self.entry(va, false) else { return true };
        if *e & PRESENT == 0 || *e & COW == 0 {
            return true;
        }
        let old = *e & ADDRESS_MASK;
        let flags = private_flags(*e & !ADDRESS_MASK);
        if super::shared::take_if_sole(old) {
            *e = old | flags;
            self.flush_page(va);
        } else {
            let Some(page) = frame::alloc() else { return false };
            unsafe { core::ptr::copy_nonoverlapping(phys_to_virt(old), phys_to_virt(page), PAGE_SIZE as usize) };
            *e = page | flags;
            self.flush_page(va);
            super::shared::release(old);
        }
        true
    }

    /// Whether the page tables now let a program make this access to `va`. Another thread, on
    /// another CPU, may have mapped or copied the page between the fault and the kernel looking
    /// at it: then the fault was spurious, and the program can just try again.
    pub fn allows(&self, va: u64, write: bool, exec: bool) -> bool {
        self.entry(va & !(PAGE_SIZE - 1), false).is_some_and(|e| {
            *e & (PRESENT | USER) == PRESENT | USER && (!write || *e & WRITABLE != 0) && (!exec || *e & NO_EXECUTE == 0)
        })
    }

    /// A write fault at `va`: if the page is copy-on-write and the program may write to it, it gets
    /// its own copy and the write can go ahead (true). False: it's a real fault.
    pub fn write_fault(&self, va: u64) -> bool {
        let is_cow_write = self.entry(va & !(PAGE_SIZE - 1), false)
            .is_some_and(|e| *e & PRESENT != 0 && *e & (COW | COW_WRITE) == COW | COW_WRITE);
        is_cow_write && self.unshare(va)
    }

    /// Calls `f(va, entry)` for every mapped user page.
    fn walk(&self, mut f: impl FnMut(u64, u64)) {
        let l4 = table(self.pml4);
        for i4 in 0..256 {
            if l4[i4] & PRESENT == 0 {
                continue;
            }
            let l3 = table(l4[i4] & ADDRESS_MASK);
            for i3 in 0..512 {
                if l3[i3] & PRESENT == 0 {
                    continue;
                }
                let l2 = table(l3[i3] & ADDRESS_MASK);
                for i2 in 0..512 {
                    if l2[i2] & PRESENT == 0 {
                        continue;
                    }
                    let l1 = table(l2[i2] & ADDRESS_MASK);
                    for i1 in 0..512 {
                        if l1[i1] & (PRESENT | RESERVED) != 0 {
                            let va = (i4 as u64) << 39 | (i3 as u64) << 30 | (i2 as u64) << 21 | (i1 as u64) << 12;
                            f(va, l1[i1]);
                        }
                    }
                }
            }
        }
    }

    /// The user half for a child (fork). Private pages aren't copied yet: parent and child share
    /// them read-only (COW) and whichever writes first gets its own copy (`write_fault`).
    pub fn duplicate(&self) -> Option<AddressSpace> {
        let mut copy = AddressSpace::new()?;
        copy.files = self.files.clone();
        // The program's other threads, running on other CPUs, would go on writing through their
        // old (writable) translations into pages the child now shares. Stopped first: they wait
        // for the kernel lock, which this CPU holds until the copy is done.
        self.hold_others();
        let mut ok = true;
        self.walk(|va, e| {
            if !ok {
                return;
            }
            if e & RESERVED != 0 {
                // Untouched (or a reservation): the child's is the same, and as untouched.
                match copy.entry(va, true) {
                    Some(entry) => *entry = e,
                    None => ok = false,
                }
                return;
            }
            let page = e & ADDRESS_MASK;
            // A shared page stays shared: the child maps the same one.
            if e & SHARED != 0 {
                super::shared::hold(page);
                ok = copy.map(va, page, e & !ADDRESS_MASK & !PRESENT);
                return;
            }
            let flags = e & !ADDRESS_MASK & !PRESENT;
            let flags = if e & COW != 0 {
                super::shared::hold(page); // already shared with others: one more
                flags
            } else {
                super::shared::fork_private(page); // the parent's and the child's
                if flags & WRITABLE != 0 { (flags & !WRITABLE) | COW | COW_WRITE } else { flags | COW }
            };
            if let Some(entry) = self.entry(va, false) {
                *entry = page | flags | PRESENT;
            }
            ok = copy.map(va, page, flags);
        });
        // The parent's writable pages are read-only now.
        self.flush();
        ok.then_some(copy)
    }

    /// Frees every user page and user page table.
    pub fn clear_user(&mut self) {
        self.files.clear();
        self.walk(|_, e| drop_page(e));
        let l4 = table(self.pml4);
        for i4 in 0..256 {
            if l4[i4] & PRESENT == 0 {
                continue;
            }
            let l3 = table(l4[i4] & ADDRESS_MASK);
            for i3 in 0..512 {
                if l3[i3] & PRESENT == 0 {
                    continue;
                }
                let l2 = table(l3[i3] & ADDRESS_MASK);
                for i2 in 0..512 {
                    if l2[i2] & PRESENT != 0 {
                        frame::free(l2[i2] & ADDRESS_MASK);
                    }
                }
                frame::free(l3[i3] & ADDRESS_MASK);
            }
            frame::free(l4[i4] & ADDRESS_MASK);
            l4[i4] = 0;
        }
        self.flush();
    }
}

impl Drop for AddressSpace {
    fn drop(&mut self) {
        if cpu::read_cr3() & ADDRESS_MASK == self.pml4 {
            activate_kernel();
        }
        self.clear_user();
        frame::free(self.pml4);
    }
}
