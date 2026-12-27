//! The kernel heap: free lists by size in front of a linked-list allocator.
//!
//! The linked-list allocator alone keeps one list of free holes, sorted by address, and walks it on
//! every allocation and every free. Once a web browser had run for a while that list held
//! thousands of holes, and the walks took a fifth of all CPU time, holding the kernel lock while
//! the other CPUs waited for it. So blocks of up to 4 KiB (nearly everything the kernel allocates)
//! come from a free list per size class instead: taking one or giving one back is a pointer swap.
//! A class's list is refilled 64 KiB at a time from the linked-list heap, and its blocks stay in
//! that class once freed. Bigger blocks go to the linked-list heap as before.

use core::alloc::{GlobalAlloc, Layout};
use core::ptr::{NonNull, null_mut};
use linked_list_allocator::Heap;
use spin::Mutex;

/// Block sizes. Each is a multiple of 16, so every block is 16-byte aligned; the powers of two
/// are also aligned to their own size (refills are 4 KiB aligned), for callers asking for more.
const CLASSES: [usize; 16] = [16, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096];
const SMALL_MAX: usize = 4096;
const REFILL: usize = 64 * 1024;

struct Inner {
    big: Heap,
    /// The first free block of each class; each free block holds the address of the next.
    free: [*mut u8; CLASSES.len()],
}

unsafe impl Send for Inner {}

pub struct KernelHeap(Mutex<Inner>);

impl KernelHeap {
    pub const fn empty() -> Self {
        KernelHeap(Mutex::new(Inner { big: Heap::empty(), free: [null_mut(); CLASSES.len()] }))
    }

    /// # Safety
    /// `start..start + size` must be unused memory, given to the heap for good.
    pub unsafe fn init(&self, start: *mut u8, size: usize) {
        unsafe { self.0.lock().big.init(start, size) };
    }
}

/// The class a block of this layout comes from, if it's small.
fn class_of(layout: Layout) -> Option<usize> {
    let size = layout.size().max(layout.align());
    if size > SMALL_MAX {
        return None;
    }
    if layout.align() <= 16 {
        return CLASSES.iter().position(|&c| c >= size);
    }
    // More alignment than 16: a power-of-two class is aligned to its size.
    CLASSES.iter().position(|&c| c >= size && c.is_power_of_two())
}

impl Inner {
    /// Carves a fresh REFILL-sized piece of the big heap into blocks of class `c`.
    fn refill(&mut self, c: usize) -> bool {
        let size = CLASSES[c];
        let Ok(chunk) = self.big.allocate_first_fit(Layout::from_size_align(REFILL, 4096).unwrap()) else {
            return false;
        };
        let base = chunk.as_ptr();
        let count = REFILL / size;
        for i in (0..count).rev() {
            let block = unsafe { base.add(i * size) };
            unsafe { (block as *mut *mut u8).write(self.free[c]) };
            self.free[c] = block;
        }
        true
    }
}

unsafe impl GlobalAlloc for KernelHeap {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let mut h = self.0.lock();
        match class_of(layout) {
            Some(c) => {
                if h.free[c].is_null() && !h.refill(c) {
                    return null_mut();
                }
                let block = h.free[c];
                h.free[c] = unsafe { *(block as *mut *mut u8) };
                block
            }
            None => h.big.allocate_first_fit(layout).map_or(null_mut(), |p| p.as_ptr()),
        }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        let mut h = self.0.lock();
        match class_of(layout) {
            Some(c) => {
                unsafe { (ptr as *mut *mut u8).write(h.free[c]) };
                h.free[c] = ptr;
            }
            None => unsafe { h.big.deallocate(NonNull::new_unchecked(ptr), layout) },
        }
    }

    /// A block that still fits its class stays where it is (a growing Vec or String often does).
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let new = unsafe { Layout::from_size_align_unchecked(new_size, layout.align()) };
        if let Some(c) = class_of(layout) {
            if class_of(new) == Some(c) {
                return ptr;
            }
        }
        let fresh = unsafe { self.alloc(new) };
        if !fresh.is_null() {
            unsafe {
                core::ptr::copy_nonoverlapping(ptr, fresh, layout.size().min(new_size));
                self.dealloc(ptr, layout);
            }
        }
        fresh
    }
}
