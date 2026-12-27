//! Pages that more than one owner holds: a memory file (memfd_create) and every place it's mapped,
//! a MAP_SHARED mapping and the copies of it fork gives children, or a private page fork left in
//! parent and child until one of them writes (copy-on-write, paging::COW). Each such page is counted, and
//! goes back to the free pages when the last owner lets go. Their page-table entries carry
//! paging::SHARED (or COW), so unmapping one lets go instead of freeing it.

use super::frame;
use alloc::collections::BTreeMap;
use spin::Mutex;

static COUNTS: Mutex<BTreeMap<u64, u32>> = Mutex::new(BTreeMap::new());

/// A new zeroed page with one owner (the caller).
pub fn alloc() -> Option<u64> {
    let page = frame::alloc()?;
    COUNTS.lock().insert(page, 1);
    Some(page)
}

/// One more owner.
pub fn hold(page: u64) {
    *COUNTS.lock().entry(page).or_insert(0) += 1;
}

/// fork: a private page becomes the parent's and the child's (copy-on-write, paging::COW).
pub fn fork_private(page: u64) {
    COUNTS.lock().insert(page, 2);
}

/// If the caller is the page's only owner, it stops being counted and is theirs alone (true).
pub fn take_if_sole(page: u64) -> bool {
    let mut counts = COUNTS.lock();
    match counts.get(&page) {
        Some(1) | None => {
            counts.remove(&page);
            true
        }
        Some(_) => false,
    }
}

/// One owner fewer; the last one frees it.
pub fn release(page: u64) {
    let mut counts = COUNTS.lock();
    let Some(n) = counts.get_mut(&page) else { return };
    *n -= 1;
    if *n == 0 {
        counts.remove(&page);
        drop(counts);
        frame::free(page);
    }
}
