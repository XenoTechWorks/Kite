//! ext2, Linux's classic file system, read and write, on the virtio disk.
//!
//! The disk is made by the real `mkfs.ext2`, so this follows the on-disk format exactly: a
//! superblock, block groups (each with a block bitmap, an inode bitmap and an inode table), inodes
//! with 12 direct and three levels of indirect block pointers, and directories as lists of
//! variable-length entries. Every change is written to the disk straight away, so nothing is lost
//! if the machine stops.

use crate::drivers::virtio_blk::{self, SECTOR};
use crate::sys::errno::*;
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use spin::Mutex;

pub const ROOT_INO: u32 = 2;

// Inode mode types.
const S_IFMT: u16 = 0o170000;
const S_IFDIR: u16 = 0o040000;
const S_IFREG: u16 = 0o100000;
const S_IFLNK: u16 = 0o120000;
const S_IFSOCK: u16 = 0o140000;

const INDEX_FL: u32 = 0x1000; // hashed directory index (we keep directories linear and clear it)
const INCOMPAT_FILETYPE: u32 = 0x2;

pub struct Ext2 {
    inner: Mutex<Inner>,
    /// The device number stat reports for its files: 253:0 for the first one mounted, then 253:1...
    pub dev: u64,
}

static MOUNTED: core::sync::atomic::AtomicU64 = core::sync::atomic::AtomicU64::new(0);

struct Group {
    block_bitmap: u32,
    inode_bitmap: u32,
    inode_table: u32,
    free_blocks: u16,
    free_inodes: u16,
    used_dirs: u16,
}

struct Inner {
    /// Where the file system is.
    at: Place,
    sb: Vec<u8>,
    block_size: usize,
    inode_size: usize,
    inodes_per_group: u32,
    blocks_per_group: u32,
    first_data_block: u32,
    blocks_count: u32,
    filetype: bool,
    groups: Vec<Group>,
    cache: BTreeMap<u32, Vec<u8>>,
    /// Metadata changed in `cache`/`sb` but not the disk yet (block bitmaps, group descriptor
    /// table blocks): flushed once at the end of each top-level operation (see `with_flush`),
    /// rather than after every single bit flipped, which an allocation-heavy write (a 100+ MB
    /// file) would otherwise do thousands of times over.
    meta_dirty: alloc::collections::BTreeSet<u32>,
    sb_dirty: bool,
    /// How many open files each inode has (open() to the last close, as fork and dup share one).
    open: BTreeMap<u32, usize>,
    /// Inodes with no names left that were still open when the last name went: their blocks
    /// stay theirs until the last close, as on Linux (a program can keep using a file it has
    /// deleted, and nothing else may be given its blocks in the meantime).
    orphans: alloc::collections::BTreeSet<u32>,
}

/// What `stat` needs from an inode.
pub struct Info {
    pub mode: u16,
    pub size: u64,
    pub mtime: u32,
    pub links: u16,
    pub blocks: u32,
}

/// The type of a new entry.
pub enum New<'a> {
    File(u16),
    Dir(u16),
    Symlink(&'a str),
    Socket(u16),
}

fn get16(b: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([b[at], b[at + 1]])
}
fn get32(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}
fn put16(b: &mut [u8], at: usize, v: u16) {
    b[at..at + 2].copy_from_slice(&v.to_le_bytes());
}
fn put32(b: &mut [u8], at: usize, v: u32) {
    b[at..at + 4].copy_from_slice(&v.to_le_bytes());
}

/// Where a file system is: a disk, and the byte its partition starts at (0: the whole disk).
#[derive(Clone, Copy)]
pub struct Place {
    pub disk: usize,
    pub base: u64,
}

fn disk_read(at: Place, byte: u64, buf: &mut [u8]) -> Result<(), Errno> {
    virtio_blk::read(at.disk, (at.base + byte) / SECTOR as u64, buf).map_err(|_| EIO)
}

fn disk_write(at: Place, byte: u64, buf: &[u8]) -> Result<(), Errno> {
    virtio_blk::write(at.disk, (at.base + byte) / SECTOR as u64, buf).map_err(|_| EIO)
}

fn now() -> u32 {
    crate::time::realtime().0 as u32
}

impl Ext2 {
    /// Reads the superblock and group descriptors. Fails if it isn't an ext2 we can handle.
    pub fn mount(at: Place) -> Result<Arc<Ext2>, &'static str> {
        let mut sb = vec![0u8; 1024];
        disk_read(at, 1024, &mut sb).map_err(|_| "can't read the disk")?;
        if get16(&sb, 56) != 0xEF53 {
            return Err("not an ext2 file system");
        }
        let incompat = get32(&sb, 96);
        if incompat & !INCOMPAT_FILETYPE != 0 {
            return Err("uses features this ext2 driver doesn't have (ext3/ext4?)");
        }
        let block_size = 1024usize << get32(&sb, 24);
        let rev = get32(&sb, 76);
        let inode_size = if rev >= 1 { get16(&sb, 88) as usize } else { 128 };
        let blocks_count = get32(&sb, 4);
        let first_data_block = get32(&sb, 20);
        let blocks_per_group = get32(&sb, 32);
        let group_count = (blocks_count - first_data_block).div_ceil(blocks_per_group) as usize;
        let mut inner = Inner {
            at,
            block_size,
            inode_size,
            inodes_per_group: get32(&sb, 40),
            blocks_per_group,
            first_data_block,
            blocks_count,
            filetype: incompat & INCOMPAT_FILETYPE != 0,
            sb,
            groups: Vec::new(),
            cache: BTreeMap::new(),
            meta_dirty: alloc::collections::BTreeSet::new(),
            sb_dirty: false,
            open: BTreeMap::new(),
            orphans: alloc::collections::BTreeSet::new(),
        };
        let table_bytes = group_count * 32;
        let mut table = vec![0u8; table_bytes.next_multiple_of(block_size)];
        let table_block = first_data_block + 1;
        disk_read(at, table_block as u64 * block_size as u64, &mut table).map_err(|_| "can't read the group table")?;
        for g in 0..group_count {
            let d = &table[g * 32..g * 32 + 32];
            inner.groups.push(Group {
                block_bitmap: get32(d, 0),
                inode_bitmap: get32(d, 4),
                inode_table: get32(d, 8),
                free_blocks: get16(d, 12),
                free_inodes: get16(d, 14),
                used_dirs: get16(d, 16),
            });
        }
        // Bit 0 of s_state is set while nobody has it mounted. Not set now: the power went, or the
        // computer stopped, before it was unmounted.
        let clean = get16(&inner.sb, 58) & 1 != 0;
        if !clean {
            match inner.mend() {
                Ok(0) => crate::log!("ext2: not unmounted last time; checked, nothing to mend"),
                Ok(n) => crate::log!("ext2: not unmounted last time; checked, mended: {n}"),
                Err(_) => crate::log!("ext2: not unmounted last time, and checking it failed"),
            }
        }
        inner.set_clean(false).map_err(|_| "can't write to the disk")?;
        let minor = MOUNTED.fetch_add(1, core::sync::atomic::Ordering::Relaxed);
        Ok(Arc::new(Ext2 { inner: Mutex::new(inner), dev: (253 << 8) | minor }))
    }

    /// Runs `f` under the lock, then flushes whatever free-space metadata it changed (see
    /// `flush_meta`) before returning — on every exit path, success or error, so a call that
    /// changes the disk is exactly as durable when it returns as it was before deferred metadata
    /// writes existed, just without a disk write for every single block or inode allocated.
    fn with_flush<T>(&self, f: impl FnOnce(&mut Inner) -> Result<T, Errno>) -> Result<T, Errno> {
        let mut fs = self.inner.lock();
        let result = f(&mut fs);
        match (result, fs.flush_meta()) {
            (Ok(v), Ok(())) => Ok(v),
            (Err(e), _) => Err(e),
            (Ok(_), Err(e)) => Err(e),
        }
    }

    /// It's about to go away (unmounting, switching off), with everything written.
    pub fn leave(&self) {
        let _ = self.inner.lock().set_clean(true);
    }

    pub fn info(&self, ino: u32) -> Result<Info, Errno> {
        let mut fs = self.inner.lock();
        let raw = fs.read_inode(ino)?;
        Ok(Info {
            mode: get16(&raw, 0),
            size: get32(&raw, 4) as u64 | if get16(&raw, 0) & S_IFMT == S_IFREG { (get32(&raw, 108) as u64) << 32 } else { 0 },
            mtime: get32(&raw, 16),
            links: get16(&raw, 26),
            blocks: get32(&raw, 28),
        })
    }

    /// (total blocks, free blocks, block size) for statfs.
    pub fn usage(&self) -> (u64, u64, u64) {
        let fs = self.inner.lock();
        (fs.blocks_count as u64, get32(&fs.sb, 12) as u64, fs.block_size as u64)
    }

    pub fn read_at(&self, ino: u32, offset: u64, buf: &mut [u8]) -> Result<usize, Errno> {
        let mut fs = self.inner.lock();
        let mut raw = fs.read_inode(ino)?;
        let size = get32(&raw, 4) as u64 | (get32(&raw, 108) as u64) << 32;
        if offset >= size {
            return Ok(0);
        }
        let len = buf.len().min((size - offset) as usize);
        let bs = fs.block_size;
        let mut done = 0;
        while done < len {
            let pos = offset as usize + done;
            let index = (pos / bs) as u32;
            let within = pos % bs;
            let n = (bs - within).min(len - done);
            let Some(block) = fs.block_of(&mut raw, index, false, true)? else {
                buf[done..done + n].fill(0); // a hole
                done += n;
                continue;
            };
            if within != 0 || n < bs {
                // Part of a block (the ends of the range): through the cache.
                let data = fs.read_block(block)?;
                buf[done..done + n].copy_from_slice(&data[within..within + n]);
                done += n;
                continue;
            }
            // Whole blocks: as many as lie one after another on the disk, read straight into
            // `buf` in one go (and not cached: big reads are programs and libraries being loaded,
            // and would only push out the file system's own blocks).
            let mut run = 1;
            while done + (run + 1) * bs <= len {
                match fs.block_of(&mut raw, index + run as u32, false, true)? {
                    Some(b) if b == block + run as u32 => run += 1,
                    _ => break,
                }
            }
            disk_read(fs.at, block as u64 * bs as u64, &mut buf[done..done + run * bs])?;
            done += run * bs;
        }
        Ok(len)
    }

    pub fn write_at(&self, ino: u32, offset: u64, data: &[u8]) -> Result<usize, Errno> {
        self.with_flush(|fs| {
        let mut raw = fs.read_inode(ino)?;
        let before = raw.clone();
        let bs = fs.block_size;
        let mut done = 0;
        while done < data.len() {
            let pos = offset as usize + done;
            let index = (pos / bs) as u32;
            let within = pos % bs;
            let n = (bs - within).min(data.len() - done);
            let block = fs.block_of(&mut raw, index, true, n < bs)?.ok_or(ENOSPC)?;
            if n < bs {
                // Part of a block: what's around it stays.
                let mut contents = fs.read_block(block)?;
                contents[within..within + n].copy_from_slice(&data[done..done + n]);
                fs.write_block(block, &contents)?;
                done += n;
                continue;
            }
            // Whole blocks: as many as the allocator put one after another (up to 256 KiB),
            // written in one go, straight from `data`.
            let mut run = 1;
            while run * bs < 256 << 10 && done + (run + 1) * bs <= data.len() {
                match fs.block_of(&mut raw, index + run as u32, true, false)? {
                    Some(b) if b == block + run as u32 => run += 1,
                    Some(_) => {
                        // Not next to the others: the next round of the loop writes it.
                        break;
                    }
                    None => return Err(ENOSPC),
                }
            }
            let bytes = &data[done..done + run * bs];
            disk_write(fs.at, block as u64 * bs as u64, bytes)?;
            for k in 0..run {
                if let Some(cached) = fs.cache.get_mut(&(block + k as u32)) {
                    cached.copy_from_slice(&bytes[k * bs..(k + 1) * bs]);
                }
            }
            done += run * bs;
        }
        let end = offset + data.len() as u64;
        let size = get32(&raw, 4) as u64 | (get32(&raw, 108) as u64) << 32;
        if end > size {
            put32(&mut raw, 4, end as u32);
            put32(&mut raw, 108, (end >> 32) as u32);
        }
        put32(&mut raw, 16, now());
        // The inode only goes back to the disk if it changed: an overwrite inside the file in the
        // same second as the last one (times are in seconds; a database writes many times a
        // second) leaves it exactly as it is on the disk, so that write would change nothing.
        if raw != before {
            fs.write_inode(ino, &raw)?;
        }
        Ok(data.len())
        })
    }

    pub fn truncate(&self, ino: u32, len: u64) -> Result<(), Errno> {
        self.with_flush(|fs| {
        let mut raw = fs.read_inode(ino)?;
        let bs = fs.block_size as u64;
        let keep = len.div_ceil(bs) as u32;
        fs.free_blocks_from(&mut raw, keep)?;
        // Zero the tail of the last kept block so later growth reads zeros.
        if len % bs != 0 {
            if let Some(block) = fs.block_of(&mut raw, (len / bs) as u32, false, true)? {
                let mut data = fs.read_block(block)?;
                data[(len % bs) as usize..].fill(0);
                fs.write_block(block, &data)?;
            }
        }
        put32(&mut raw, 4, len as u32);
        put32(&mut raw, 108, (len >> 32) as u32);
        put32(&mut raw, 16, now());
        fs.write_inode(ino, &raw)
        })
    }

    /// The owner and group recorded in an inode.
    pub fn owner(&self, ino: u32) -> (u32, u32) {
        let mut fs = self.inner.lock();
        match fs.read_inode(ino) {
            Ok(raw) => (get16(&raw, 2) as u32, get16(&raw, 24) as u32),
            Err(_) => (0, 0),
        }
    }

    pub fn set_owner(&self, ino: u32, uid: u32, gid: u32) -> Result<(), Errno> {
        let mut fs = self.inner.lock();
        let mut raw = fs.read_inode(ino)?;
        put16(&mut raw, 2, uid as u16);
        put16(&mut raw, 24, gid as u16);
        fs.write_inode(ino, &raw)
    }

    pub fn set_mode(&self, ino: u32, mode: u32) -> Result<(), Errno> {
        let mut fs = self.inner.lock();
        let mut raw = fs.read_inode(ino)?;
        let kind = get16(&raw, 0) & S_IFMT;
        put16(&mut raw, 0, kind | (mode as u16 & 0o7777));
        fs.write_inode(ino, &raw)
    }

    pub fn readlink(&self, ino: u32) -> Result<String, Errno> {
        let info = self.info(ino)?;
        if info.mode & S_IFMT != S_IFLNK {
            return Err(EINVAL);
        }
        // Short targets are stored right in the block pointers ("fast symlinks").
        let raw = self.inner.lock().read_inode(ino)?;
        let bytes = if info.blocks == 0 {
            raw[40..40 + info.size as usize].to_vec()
        } else {
            let mut buf = vec![0; info.size as usize];
            self.read_at(ino, 0, &mut buf)?;
            buf
        };
        Ok(String::from_utf8_lossy(&bytes).into_owned())
    }

    /// The entries of a directory: (name, inode, Linux d_type).
    pub fn list(&self, dir: u32) -> Result<Vec<(String, u32, u8)>, Errno> {
        let mut fs = self.inner.lock();
        Ok(fs.entries(dir)?.into_iter().map(|e| (e.name, e.ino, e.dtype)).collect())
    }

    pub fn lookup(&self, dir: u32, name: &str) -> Result<u32, Errno> {
        let mut fs = self.inner.lock();
        fs.entries(dir)?.into_iter().find(|e| e.name == name).map(|e| e.ino).ok_or(ENOENT)
    }

    /// Creates a file, directory, symlink or socket in `dir`. Returns its inode number.
    pub fn create(&self, dir: u32, name: &str, new: New) -> Result<u32, Errno> {
        let result = self.create_impl(dir, name, new);
        self.flush_after(result)
    }

    /// Writes back whatever free-space metadata (bitmaps, group descriptors, the superblock)
    /// changed in memory during a call, before handing back its result — on every exit path,
    /// success or error, so the call is exactly as durable once it returns as it would be
    /// without this deferral, just without a disk write for every single bit flipped along the
    /// way. For methods whose body drops and re-takes the lock partway (a long symlink's content
    /// goes through a nested `write_at`, which flushes its own share already); this covers
    /// whatever is left.
    fn flush_after<T>(&self, result: Result<T, Errno>) -> Result<T, Errno> {
        match (result, self.inner.lock().flush_meta()) {
            (Ok(v), Ok(())) => Ok(v),
            (Err(e), _) => Err(e),
            (Ok(_), Err(e)) => Err(e),
        }
    }

    fn create_impl(&self, dir: u32, name: &str, new: New) -> Result<u32, Errno> {
        let mut fs = self.inner.lock();
        if fs.entries(dir)?.iter().any(|e| e.name == name) {
            return Err(EEXIST);
        }
        let is_dir = matches!(new, New::Dir(_));
        let ino = fs.alloc_inode(is_dir)?;
        let mut raw = vec![0u8; fs.inode_size];
        let t = now();
        let (mode, links) = match new {
            New::File(m) => (S_IFREG | (m & 0o7777), 1),
            New::Dir(m) => (S_IFDIR | (m & 0o7777), 2),
            New::Symlink(_) => (S_IFLNK | 0o777, 1),
            New::Socket(m) => (S_IFSOCK | (m & 0o7777), 1),
        };
        put16(&mut raw, 0, mode);
        put32(&mut raw, 8, t);
        put32(&mut raw, 12, t);
        put32(&mut raw, 16, t);
        put16(&mut raw, 26, links);
        if fs.inode_size > 128 {
            put16(&mut raw, 128, 32); // i_extra_isize
        }
        match new {
            New::Symlink(target) if target.len() < 60 => {
                raw[40..40 + target.len()].copy_from_slice(target.as_bytes());
                put32(&mut raw, 4, target.len() as u32);
                fs.write_inode(ino, &raw)?;
            }
            New::Symlink(target) => {
                fs.write_inode(ino, &raw)?;
                drop(fs);
                self.write_at(ino, 0, target.as_bytes())?;
                fs = self.inner.lock();
            }
            New::Dir(_) => {
                fs.write_inode(ino, &raw)?;
                let bs = fs.block_size;
                let mut block = vec![0u8; bs];
                let dtype = if fs.filetype { 2 } else { 0 };
                write_entry(&mut block, 0, ino, 12, ".", dtype);
                write_entry(&mut block, 12, dir, (bs - 12) as u16, "..", dtype);
                let mut raw = fs.read_inode(ino)?;
                let b = fs.block_of(&mut raw, 0, true, false)?.ok_or(ENOSPC)?;
                fs.write_block(b, &block)?;
                put32(&mut raw, 4, bs as u32);
                fs.write_inode(ino, &raw)?;
                let mut parent = fs.read_inode(dir)?;
                let links = get16(&parent, 26) + 1;
                put16(&mut parent, 26, links);
                fs.write_inode(dir, &parent)?;
            }
            New::File(_) | New::Socket(_) => fs.write_inode(ino, &raw)?,
        }
        let dtype = match mode & S_IFMT {
            S_IFDIR => 2,
            S_IFLNK => 7,
            S_IFSOCK => 6,
            _ => 1,
        };
        fs.add_entry(dir, name, ino, dtype)?;
        Ok(ino)
    }

    /// A hard link: another name in `dir` for inode `ino`.
    pub fn link(&self, dir: u32, name: &str, ino: u32) -> Result<(), Errno> {
        self.with_flush(|fs| {
        if fs.entries(dir)?.iter().any(|e| e.name == name) {
            return Err(EEXIST);
        }
        let mut raw = fs.read_inode(ino)?;
        if get16(&raw, 0) & S_IFMT == S_IFDIR {
            return Err(EPERM);
        }
        let links = get16(&raw, 26) + 1;
                put16(&mut raw, 26, links);
        fs.write_inode(ino, &raw)?;
        let dtype = if get16(&raw, 0) & S_IFMT == S_IFLNK { 7 } else { 1 };
        fs.add_entry(dir, name, ino, dtype)
        })
    }

    /// Removes a name. The inode is freed when no names (links) are left.
    pub fn unlink(&self, dir: u32, name: &str, want_dir: bool) -> Result<(), Errno> {
        self.with_flush(|fs| {
        let entry = fs.entries(dir)?.into_iter().find(|e| e.name == name).ok_or(ENOENT)?;
        if name == "." || name == ".." {
            return Err(EINVAL);
        }
        let raw = fs.read_inode(entry.ino)?;
        let is_dir = get16(&raw, 0) & S_IFMT == S_IFDIR;
        match (is_dir, want_dir) {
            (true, false) => return Err(EISDIR),
            (false, true) => return Err(ENOTDIR),
            (true, true) => {
                if fs.entries(entry.ino)?.iter().any(|e| e.name != "." && e.name != "..") {
                    return Err(ENOTEMPTY);
                }
            }
            _ => {}
        }
        fs.remove_entry(dir, name)?;
        fs.drop_link(entry.ino, dir)
        })
    }

    /// An open file of inode `ino` was made (open(); fork and dup share one).
    pub fn opened(&self, ino: u32) {
        *self.inner.lock().open.entry(ino).or_insert(0) += 1;
    }

    /// An open file of inode `ino` closed. The last close of a file whose names are all gone
    /// frees it.
    pub fn closed(&self, ino: u32) {
        let _ = self.with_flush(|fs| {
            let Some(count) = fs.open.get_mut(&ino) else { return Ok(()) };
            *count -= 1;
            if *count == 0 {
                fs.open.remove(&ino);
                if fs.orphans.remove(&ino) {
                    fs.release_inode(ino)?;
                }
            }
            Ok(())
        });
    }

    /// Moves a name, possibly to another directory, replacing a file already there. That name is
    /// never missing: one write turns it from the old file into the new one, so programs that
    /// save by writing beside the old file and renaming have one or the other, whole, if the
    /// power goes. (Between that and the next write the file has both names.)
    pub fn rename(&self, from_dir: u32, from: &str, to_dir: u32, to: &str) -> Result<(), Errno> {
        let result = self.rename_impl(from_dir, from, to_dir, to);
        self.flush_after(result)
    }

    fn rename_impl(&self, from_dir: u32, from: &str, to_dir: u32, to: &str) -> Result<(), Errno> {
        let mut fs = self.inner.lock();
        let moved = fs.entries(from_dir)?.into_iter().find(|e| e.name == from).ok_or(ENOENT)?;
        let ino = moved.ino;
        let is_dir = get16(&fs.read_inode(ino)?, 0) & S_IFMT == S_IFDIR;
        let replaced = fs.entries(to_dir)?.into_iter().find(|e| e.name == to).map(|e| e.ino);
        if let Some(old) = replaced {
            if old == ino {
                return Ok(());
            }
            let old_is_dir = get16(&fs.read_inode(old)?, 0) & S_IFMT == S_IFDIR;
            match (is_dir, old_is_dir) {
                (false, true) => return Err(EISDIR),
                (true, false) => return Err(ENOTDIR),
                (true, true) if fs.entries(old)?.iter().any(|e| e.name != "." && e.name != "..") => return Err(ENOTEMPTY),
                _ => {}
            }
            fs.point_entry(to_dir, to, ino, moved.dtype)?;
        } else {
            fs.add_entry(to_dir, to, ino, moved.dtype)?;
        }
        fs.remove_entry(from_dir, from)?;
        if let Some(old) = replaced {
            fs.drop_link(old, to_dir)?;
        }
        if is_dir && from_dir != to_dir {
            // Point the moved directory's ".." at its new parent and fix both parents' link counts.
            fs.set_dotdot(ino, to_dir)?;
            for (d, delta) in [(from_dir, -1i32), (to_dir, 1)] {
                let mut raw = fs.read_inode(d)?;
                let links = (get16(&raw, 26) as i32 + delta) as u16;
                put16(&mut raw, 26, links);
                fs.write_inode(d, &raw)?;
            }
        }
        Ok(())
    }
}

struct Entry {
    name: String,
    ino: u32,
    dtype: u8,
}

fn write_entry(block: &mut [u8], at: usize, ino: u32, rec_len: u16, name: &str, dtype: u8) {
    put32(block, at, ino);
    put16(block, at + 4, rec_len);
    block[at + 6] = name.len() as u8;
    block[at + 7] = dtype;
    block[at + 8..at + 8 + name.len()].copy_from_slice(name.as_bytes());
}

fn entry_size(name_len: usize) -> usize {
    (8 + name_len).next_multiple_of(4)
}

impl Inner {
    fn read_block(&mut self, block: u32) -> Result<Vec<u8>, Errno> {
        if let Some(data) = self.cache.get(&block) {
            return Ok(data.clone());
        }
        let mut data = vec![0u8; self.block_size];
        disk_read(self.at, block as u64 * self.block_size as u64, &mut data)?;
        if self.cache.len() > 4096 {
            // Metadata (bitmaps, group descriptors) only lives in `cache` until `flush_meta`
            // writes it back (see `write_block_deferred`); clearing the cache out from under it
            // would silently lose those changes (and, since the bitmap bit would then read back
            // as "free" from disk, hand out an already-used block a second time). Flush first.
            self.flush_meta()?;
            self.cache.clear();
        }
        self.cache.insert(block, data.clone());
        Ok(data)
    }

    /// Writes a block, keeping the cache's copy (if it has one) the same. Blocks only go into
    /// the cache when read: writing a big file would otherwise fill the kernel's heap with it.
    fn write_block(&mut self, block: u32, data: &[u8]) -> Result<(), Errno> {
        disk_write(self.at, block as u64 * self.block_size as u64, data)?;
        if let Some(cached) = self.cache.get_mut(&block) {
            cached.copy_from_slice(data);
        }
        Ok(())
    }

    fn inode_location(&self, ino: u32) -> Result<(u32, usize), Errno> {
        if ino == 0 {
            return Err(EIO);
        }
        let group = ((ino - 1) / self.inodes_per_group) as usize;
        let index = ((ino - 1) % self.inodes_per_group) as usize;
        let table = self.groups.get(group).ok_or(EIO)?.inode_table;
        let byte = index * self.inode_size;
        Ok((table + (byte / self.block_size) as u32, byte % self.block_size))
    }

    fn read_inode(&mut self, ino: u32) -> Result<Vec<u8>, Errno> {
        let (block, at) = self.inode_location(ino)?;
        Ok(self.read_block(block)?[at..at + self.inode_size].to_vec())
    }

    fn write_inode(&mut self, ino: u32, raw: &[u8]) -> Result<(), Errno> {
        let (block, at) = self.inode_location(ino)?;
        let mut data = self.read_block(block)?;
        data[at..at + self.inode_size].copy_from_slice(raw);
        self.write_block(block, &data)
    }

    fn pointers_per_block(&self) -> u32 {
        (self.block_size / 4) as u32
    }

    /// The disk block holding block `index` of a file, allocating it (and any indirect blocks on
    /// the way) when `allocate` is set. Indirect (pointer-table) blocks are always zeroed when
    /// allocated, since their unset entries have to read as "no block"; the leaf itself (the
    /// block that holds the file's own bytes) is zeroed too unless `zero_leaf` is false, which a
    /// caller about to overwrite the whole block with real data passes, to skip a disk write
    /// that would just be replaced. Changes to the inode's own pointers are made in `raw`; the
    /// caller writes the inode back.
    fn block_of(&mut self, raw: &mut [u8], index: u32, allocate: bool, zero_leaf: bool) -> Result<Option<u32>, Errno> {
        let ppb = self.pointers_per_block();
        // The path through the tree: (slot in i_block, then indexes in indirect blocks).
        let (slot, path): (usize, Vec<u32>) = if index < 12 {
            (index as usize, vec![])
        } else if index < 12 + ppb {
            (12, vec![index - 12])
        } else if index < 12 + ppb + ppb * ppb {
            let i = index - 12 - ppb;
            (13, vec![i / ppb, i % ppb])
        } else {
            let i = index - 12 - ppb - ppb * ppb;
            (14, vec![i / (ppb * ppb), i / ppb % ppb, i % ppb])
        };
        // Direct blocks (no indirection) are the leaf themselves; otherwise the leaf is the last
        // step down the path, and everything before it is a pointer table.
        let mut block = get32(raw, 40 + slot * 4);
        if block == 0 {
            if !allocate {
                return Ok(None);
            }
            block = self.alloc_block(raw, if path.is_empty() { zero_leaf } else { true })?;
            put32(raw, 40 + slot * 4, block);
        }
        let last = path.len();
        for (step, i) in path.into_iter().enumerate() {
            let mut table = self.read_block(block)?;
            let mut next = get32(&table, i as usize * 4);
            if next == 0 {
                if !allocate {
                    return Ok(None);
                }
                next = self.alloc_block(raw, step + 1 < last || zero_leaf)?;
                put32(&mut table, i as usize * 4, next);
                self.write_block(block, &table)?;
            }
            block = next;
        }
        Ok(Some(block))
    }

    /// Frees every block of the file from block `keep` on (and indirect blocks no longer needed).
    fn free_blocks_from(&mut self, raw: &mut [u8], keep: u32) -> Result<(), Errno> {
        let ppb = self.pointers_per_block();
        for slot in 0..12u32 {
            let b = get32(raw, 40 + slot as usize * 4);
            if slot >= keep && b != 0 {
                self.free_block(raw, b)?;
                put32(raw, 40 + slot as usize * 4, 0);
            }
        }
        // Indirect trees: (slot, first file block index it covers, depth).
        let trees = [(12usize, 12u32, 1u32), (13, 12 + ppb, 2), (14, 12 + ppb + ppb * ppb, 3)];
        for (slot, first, depth) in trees {
            let b = get32(raw, 40 + slot * 4);
            if b != 0 && self.free_tree(raw, b, first, depth, keep)? {
                put32(raw, 40 + slot * 4, 0);
            }
        }
        Ok(())
    }

    /// Frees the part of an indirect tree at or after file block `keep`. Returns true when the whole
    /// tree (including `block` itself) was freed.
    fn free_tree(&mut self, raw: &mut [u8], block: u32, first: u32, depth: u32, keep: u32) -> Result<bool, Errno> {
        let ppb = self.pointers_per_block();
        let span = ppb.pow(depth - 1);
        let mut table = self.read_block(block)?;
        let mut all_free = true;
        let mut changed = false;
        for i in 0..ppb {
            let child = get32(&table, i as usize * 4);
            let start = first + i * span;
            if child == 0 {
                continue;
            }
            let freed = if depth == 1 {
                if start >= keep {
                    self.free_block(raw, child)?;
                    true
                } else {
                    false
                }
            } else if start + span <= keep {
                false
            } else {
                self.free_tree(raw, child, start, depth - 1, keep)?
            };
            if freed {
                put32(&mut table, i as usize * 4, 0);
                changed = true;
            } else {
                all_free = false;
            }
        }
        if all_free {
            self.free_block(raw, block)?;
        } else if changed {
            self.write_block(block, &table)?;
        }
        Ok(all_free)
    }

    /// Updates the cache's copy of the superblock and this group's descriptor, and marks both
    /// dirty: `flush_meta` writes them to disk, once, at the end of the top-level operation.
    fn save_metadata(&mut self, group: usize) -> Result<(), Errno> {
        self.sb_dirty = true;
        let g = &self.groups[group];
        let table_block = self.first_data_block + 1 + (group * 32 / self.block_size) as u32;
        let at = group * 32 % self.block_size;
        let (bb, ib, it, fb, fi, ud) = (g.block_bitmap, g.inode_bitmap, g.inode_table, g.free_blocks, g.free_inodes, g.used_dirs);
        let mut data = self.read_block(table_block)?;
        put32(&mut data, at, bb);
        put32(&mut data, at + 4, ib);
        put32(&mut data, at + 8, it);
        put16(&mut data, at + 12, fb);
        put16(&mut data, at + 14, fi);
        put16(&mut data, at + 16, ud);
        self.write_block_deferred(table_block, data);
        Ok(())
    }

    /// Finds a clear bit in a bitmap block, sets it, and returns its index.
    fn take_bit(&mut self, bitmap: u32, limit: u32) -> Result<Option<u32>, Errno> {
        let mut data = self.read_block(bitmap)?;
        for i in 0..limit {
            let (byte, bit) = ((i / 8) as usize, i % 8);
            if data[byte] & (1 << bit) == 0 {
                data[byte] |= 1 << bit;
                self.write_block_deferred(bitmap, data);
                return Ok(Some(i));
            }
        }
        Ok(None)
    }

    fn clear_bit(&mut self, bitmap: u32, i: u32) -> Result<(), Errno> {
        let mut data = self.read_block(bitmap)?;
        data[(i / 8) as usize] &= !(1 << (i % 8));
        self.write_block_deferred(bitmap, data);
        Ok(())
    }

    /// Like `write_block`, but doesn't touch the disk: only the cache, which `flush_meta` writes
    /// back later. Only for the free-space bookkeeping (bitmaps, group descriptors, the
    /// superblock), which changes by one bit or one count at a time and would otherwise mean a
    /// disk write per block allocated — thousands of them for one big file.
    fn write_block_deferred(&mut self, block: u32, data: Vec<u8>) {
        self.cache.insert(block, data);
        self.meta_dirty.insert(block);
    }

    /// Writes whatever `save_metadata`/`take_bit`/`clear_bit` have only changed in memory so
    /// far. Every public, mutating `Ext2` method calls this once, right before it returns (via
    /// `with_flush`), so changes are as durable as before once the call returns — just not
    /// after every single bit along the way.
    fn flush_meta(&mut self) -> Result<(), Errno> {
        if self.sb_dirty {
            disk_write(self.at, 1024, &self.sb)?;
            self.sb_dirty = false;
        }
        let (at, bs) = (self.at, self.block_size as u64);
        for block in core::mem::take(&mut self.meta_dirty) {
            if let Some(data) = self.cache.get(&block) {
                disk_write(at, block as u64 * bs, data)?;
            }
        }
        Ok(())
    }

    /// A zeroed new block. Counts it in the inode's i_blocks (512-byte units).
    /// Allocates a free block. `zero` writes zeros to it now (needed when it's a pointer table,
    /// or when a caller might read part of it before writing); skipped when the caller is about
    /// to overwrite the whole thing anyway, which saves a disk write that would just be thrown
    /// away. Either way the cache remembers it as zeroed, so a read of it (through the cache)
    /// before it's written is correct regardless.
    fn alloc_block(&mut self, raw: &mut [u8], zero: bool) -> Result<u32, Errno> {
        for g in 0..self.groups.len() {
            if self.groups[g].free_blocks == 0 {
                continue;
            }
            let in_group = self.blocks_per_group.min(self.blocks_count - self.first_data_block - g as u32 * self.blocks_per_group);
            if let Some(bit) = self.take_bit(self.groups[g].block_bitmap, in_group)? {
                let block = self.first_data_block + g as u32 * self.blocks_per_group + bit;
                self.groups[g].free_blocks -= 1;
                let free = get32(&self.sb, 12) - 1;
                put32(&mut self.sb, 12, free);
                self.save_metadata(g)?;
                let zeros = vec![0u8; self.block_size];
                if zero {
                    self.write_block(block, &zeros)?;
                } else {
                    self.cache.insert(block, zeros);
                }
                put32(raw, 28, get32(raw, 28) + (self.block_size / 512) as u32);
                return Ok(block);
            }
        }
        Err(ENOSPC)
    }

    fn free_block(&mut self, raw: &mut [u8], block: u32) -> Result<(), Errno> {
        // A pointer outside the disk means a damaged inode: refuse rather than free something random.
        if block < self.first_data_block || block >= self.blocks_count {
            crate::log!("ext2: bad block pointer {block} (i_block {:?})", &raw[40..100]);
            return Err(EIO);
        }
        let rel = block - self.first_data_block;
        let g = (rel / self.blocks_per_group) as usize;
        self.clear_bit(self.groups[g].block_bitmap, rel % self.blocks_per_group)?;
        self.groups[g].free_blocks += 1;
        let free = get32(&self.sb, 12) + 1;
        put32(&mut self.sb, 12, free);
        self.save_metadata(g)?;
        self.cache.remove(&block);
        put32(raw, 28, get32(raw, 28).saturating_sub((self.block_size / 512) as u32));
        Ok(())
    }

    fn alloc_inode(&mut self, dir: bool) -> Result<u32, Errno> {
        let first_ino = if get32(&self.sb, 76) >= 1 { get32(&self.sb, 84) } else { 11 };
        for g in 0..self.groups.len() {
            if self.groups[g].free_inodes == 0 {
                continue;
            }
            let mut data = self.read_block(self.groups[g].inode_bitmap)?;
            for i in 0..self.inodes_per_group {
                let ino = g as u32 * self.inodes_per_group + i + 1;
                let (byte, bit) = ((i / 8) as usize, i % 8);
                if ino < first_ino || data[byte] & (1 << bit) != 0 {
                    continue;
                }
                data[byte] |= 1 << bit;
                let bitmap = self.groups[g].inode_bitmap;
                self.write_block(bitmap, &data)?;
                self.groups[g].free_inodes -= 1;
                if dir {
                    self.groups[g].used_dirs += 1;
                }
                let free = get32(&self.sb, 16) - 1;
                put32(&mut self.sb, 16, free);
                self.save_metadata(g)?;
                return Ok(ino);
            }
        }
        Err(ENOSPC)
    }

    /// Frees an inode with no names left: its blocks, then the inode itself.
    fn release_inode(&mut self, ino: u32) -> Result<(), Errno> {
        let mut raw = self.read_inode(ino)?;
        let is_dir = get16(&raw, 0) & S_IFMT == S_IFDIR;
        // A short symlink keeps its target text where block pointers would be: nothing to free.
        let fast_symlink = get16(&raw, 0) & S_IFMT == S_IFLNK && get32(&raw, 28) == 0;
        if !fast_symlink {
            self.free_blocks_from(&mut raw, 0)?;
        }
        put32(&mut raw, 20, now()); // i_dtime
        put32(&mut raw, 4, 0);
        self.write_inode(ino, &raw)?;
        self.free_inode(ino, is_dir)
    }

    fn free_inode(&mut self, ino: u32, dir: bool) -> Result<(), Errno> {
        let g = ((ino - 1) / self.inodes_per_group) as usize;
        self.clear_bit(self.groups[g].inode_bitmap, (ino - 1) % self.inodes_per_group)?;
        self.groups[g].free_inodes += 1;
        if dir {
            self.groups[g].used_dirs = self.groups[g].used_dirs.saturating_sub(1);
        }
        let free = get32(&self.sb, 16) + 1;
        put32(&mut self.sb, 16, free);
        self.save_metadata(g)
    }

    fn dir_blocks(&mut self, dir: u32) -> Result<(Vec<u8>, u32), Errno> {
        let raw = self.read_inode(dir)?;
        if get16(&raw, 0) & S_IFMT != S_IFDIR {
            return Err(ENOTDIR);
        }
        let blocks = get32(&raw, 4) / self.block_size as u32;
        Ok((raw, blocks))
    }

    fn entries(&mut self, dir: u32) -> Result<Vec<Entry>, Errno> {
        let (mut raw, count) = self.dir_blocks(dir)?;
        let mut out = Vec::new();
        for index in 0..count {
            let Some(block) = self.block_of(&mut raw, index, false, true)? else { continue };
            let data = self.read_block(block)?;
            let mut at = 0;
            while at + 8 <= data.len() {
                let ino = get32(&data, at);
                let rec_len = get16(&data, at + 4) as usize;
                if rec_len < 8 || at + rec_len > data.len() {
                    break;
                }
                let name_len = data[at + 6] as usize;
                if ino != 0 && at + 8 + name_len <= data.len() {
                    let name = String::from_utf8_lossy(&data[at + 8..at + 8 + name_len]).into_owned();
                    let dtype = if self.filetype { data[at + 7] } else { 0 };
                    out.push(Entry { name, ino, dtype });
                }
                at += rec_len;
            }
        }
        Ok(out)
    }

    fn add_entry(&mut self, dir: u32, name: &str, ino: u32, dtype: u8) -> Result<(), Errno> {
        if name.is_empty() || name.len() > 255 {
            return Err(ENAMETOOLONG);
        }
        let dtype = if self.filetype { dtype } else { 0 };
        let need = entry_size(name.len());
        let (mut raw, count) = self.dir_blocks(dir)?;
        // Writing to a directory makes any hashed index stale; Linux's ext2 clears the flag too.
        if get32(&raw, 32) & INDEX_FL != 0 {
            let flags = get32(&raw, 32) & !INDEX_FL;
            put32(&mut raw, 32, flags);
        }
        for index in 0..count {
            let Some(block) = self.block_of(&mut raw, index, false, true)? else { continue };
            let mut data = self.read_block(block)?;
            let mut at = 0;
            while at + 8 <= data.len() {
                let entry_ino = get32(&data, at);
                let rec_len = get16(&data, at + 4) as usize;
                if rec_len < 8 {
                    break;
                }
                let used = if entry_ino == 0 { 0 } else { entry_size(data[at + 6] as usize) };
                if rec_len - used >= need {
                    if entry_ino == 0 {
                        write_entry(&mut data, at, ino, rec_len as u16, name, dtype);
                    } else {
                        put16(&mut data, at + 4, used as u16);
                        write_entry(&mut data, at + used, ino, (rec_len - used) as u16, name, dtype);
                    }
                    self.write_block(block, &data)?;
                    put32(&mut raw, 16, now());
                    return self.write_inode(dir, &raw);
                }
                at += rec_len;
            }
        }
        // No room: a new block for the directory.
        let bs = self.block_size;
        let block = self.block_of(&mut raw, count, true, false)?.ok_or(ENOSPC)?;
        let mut data = vec![0u8; bs];
        write_entry(&mut data, 0, ino, bs as u16, name, dtype);
        self.write_block(block, &data)?;
        put32(&mut raw, 4, (count + 1) * bs as u32);
        put32(&mut raw, 16, now());
        self.write_inode(dir, &raw)
    }

    fn remove_entry(&mut self, dir: u32, name: &str) -> Result<(), Errno> {
        let (mut raw, count) = self.dir_blocks(dir)?;
        for index in 0..count {
            let Some(block) = self.block_of(&mut raw, index, false, true)? else { continue };
            let mut data = self.read_block(block)?;
            let (mut at, mut prev) = (0usize, None::<usize>);
            while at + 8 <= data.len() {
                let rec_len = get16(&data, at + 4) as usize;
                if rec_len < 8 {
                    break;
                }
                let name_len = data[at + 6] as usize;
                if get32(&data, at) != 0 && &data[at + 8..at + 8 + name_len] == name.as_bytes() {
                    match prev {
                        // Fold the space into the previous entry, or mark the first entry unused.
                        Some(p) => {
                            let merged = get16(&data, p + 4) as usize + rec_len;
                            put16(&mut data, p + 4, merged as u16);
                        }
                        None => put32(&mut data, at, 0),
                    }
                    self.write_block(block, &data)?;
                    put32(&mut raw, 16, now());
                    return self.write_inode(dir, &raw);
                }
                prev = Some(at);
                at += rec_len;
            }
        }
        Err(ENOENT)
    }

    /// Makes the name `name`, which is in `dir` already, mean another inode.
    fn point_entry(&mut self, dir: u32, name: &str, ino: u32, dtype: u8) -> Result<(), Errno> {
        let (mut raw, count) = self.dir_blocks(dir)?;
        for index in 0..count {
            let Some(block) = self.block_of(&mut raw, index, false, true)? else { continue };
            let mut data = self.read_block(block)?;
            let mut at = 0;
            while at + 8 <= data.len() {
                let rec_len = get16(&data, at + 4) as usize;
                if rec_len < 8 {
                    break;
                }
                let name_len = data[at + 6] as usize;
                if get32(&data, at) != 0 && &data[at + 8..at + 8 + name_len] == name.as_bytes() {
                    put32(&mut data, at, ino);
                    data[at + 7] = if self.filetype { dtype } else { 0 };
                    self.write_block(block, &data)?;
                    put32(&mut raw, 16, now());
                    return self.write_inode(dir, &raw);
                }
                at += rec_len;
            }
        }
        Err(ENOENT)
    }

    /// One name fewer for inode `ino` (it was in `dir`): without any it's freed, or when the last
    /// open file of it closes. A directory has only the one.
    fn drop_link(&mut self, ino: u32, dir: u32) -> Result<(), Errno> {
        let mut raw = self.read_inode(ino)?;
        let is_dir = get16(&raw, 0) & S_IFMT == S_IFDIR;
        let links = if is_dir { 0 } else { get16(&raw, 26).saturating_sub(1) };
        put16(&mut raw, 26, links);
        self.write_inode(ino, &raw)?;
        if links > 0 {
            return Ok(());
        }
        if self.open.contains_key(&ino) {
            // Still open: it goes when the last open file of it closes (see `closed`).
            self.orphans.insert(ino);
        } else {
            self.release_inode(ino)?;
        }
        if is_dir {
            let mut parent = self.read_inode(dir)?;
            let links = get16(&parent, 26).saturating_sub(1);
            put16(&mut parent, 26, links);
            self.write_inode(dir, &parent)?;
        }
        Ok(())
    }

    fn set_dotdot(&mut self, dir: u32, parent: u32) -> Result<(), Errno> {
        let (mut raw, _) = self.dir_blocks(dir)?;
        let block = self.block_of(&mut raw, 0, false, true)?.ok_or(EIO)?;
        let mut data = self.read_block(block)?;
        let first = get16(&data, 4) as usize;
        put32(&mut data, first, parent);
        self.write_block(block, &data)
    }
}

// ---- checking after a power cut ----
//
// Operations write inodes and directory entries as they go and the free-space records at their end,
// so one that was cut short leaves at worst: blocks past a file's size, an inode without a name, a
// file with both its old and its new name, or records that don't agree with the files. The files
// and folders are right, so everything else is made to agree with them, as `e2fsck` does.

/// What the walk through the folders has found.
struct Found {
    /// A bit for each block that's something's.
    blocks: Vec<u8>,
    /// How many names each inode has; for a folder, with its "." and its children's "..".
    links: BTreeMap<u32, u16>,
    folders: alloc::collections::BTreeSet<u32>,
    mended: usize,
}

impl Inner {
    fn set_clean(&mut self, clean: bool) -> Result<(), Errno> {
        let state = get16(&self.sb, 58);
        put16(&mut self.sb, 58, if clean { state | 1 } else { state & !1 });
        self.sb_dirty = true;
        self.flush_meta()
    }

    fn first_free_inode(&self) -> u32 {
        if get32(&self.sb, 76) >= 1 { get32(&self.sb, 84) } else { 11 }
    }

    /// Makes the file system agree with itself. How many things had to be changed.
    fn mend(&mut self) -> Result<usize, Errno> {
        let mut found = Found {
            blocks: vec![0u8; self.blocks_count as usize / 8 + 1],
            links: BTreeMap::new(),
            folders: alloc::collections::BTreeSet::new(),
            mended: 0,
        };
        self.mark_own_blocks(&mut found)?;

        found.links.insert(ROOT_INO, 2);
        found.folders.insert(ROOT_INO);
        self.mend_blocks(ROOT_INO, &mut found)?;
        let mut folders = vec![ROOT_INO];
        let inodes = self.groups.len() as u32 * self.inodes_per_group;
        while let Some(dir) = folders.pop() {
            for e in self.entries(dir)? {
                if e.name == "." || e.name == ".." {
                    continue;
                }
                let known = found.links.contains_key(&e.ino);
                let raw = if e.ino >= self.first_free_inode() && e.ino <= inodes { self.read_inode(e.ino)? } else { Vec::new() };
                // A name for nothing, or a folder's second name (it was being moved).
                let is_dir = raw.len() > 0 && get16(&raw, 0) & S_IFMT == S_IFDIR;
                if raw.is_empty() || get16(&raw, 0) == 0 || (is_dir && known) {
                    self.remove_entry(dir, &e.name)?;
                    found.mended += 1;
                    continue;
                }
                if !known {
                    self.mend_blocks(e.ino, &mut found)?;
                }
                if is_dir {
                    found.links.insert(e.ino, 2);
                    found.folders.insert(e.ino);
                    *found.links.entry(dir).or_insert(0) += 1;
                    if self.entries(e.ino)?.iter().any(|up| up.name == ".." && up.ino != dir) {
                        self.set_dotdot(e.ino, dir)?;
                        found.mended += 1;
                    }
                    folders.push(e.ino);
                } else {
                    *found.links.entry(e.ino).or_insert(0) += 1;
                }
            }
        }

        let links: Vec<(u32, u16)> = found.links.iter().map(|(&ino, &n)| (ino, n)).collect();
        for (ino, n) in links {
            let mut raw = self.read_inode(ino)?;
            if get16(&raw, 26) != n || get32(&raw, 20) != 0 {
                put16(&mut raw, 26, n);
                put32(&mut raw, 20, 0); // (not deleted)
                self.write_inode(ino, &raw)?;
                found.mended += 1;
            }
        }
        self.mend_records(&mut found)?;
        self.flush_meta()?;
        Ok(found.mended)
    }

    /// The blocks the file system keeps for itself: in each group its bitmaps and inode table, and
    /// in some a copy of the superblock and the group table (with room for it to grow).
    fn mark_own_blocks(&mut self, found: &mut Found) -> Result<(), Errno> {
        let sparse = get32(&self.sb, 100) & 1 != 0;
        let resize = get32(&self.sb, 92) & 0x10 != 0;
        let table = (self.groups.len() * 32).div_ceil(self.block_size) as u32;
        let head = 1 + table + if resize { get16(&self.sb, 206) as u32 } else { 0 };
        let inode_blocks = (self.inodes_per_group as usize * self.inode_size).div_ceil(self.block_size) as u32;
        let power_of = |n: usize, base: usize| {
            let mut p = base;
            while p < n {
                p *= base;
            }
            p == n
        };
        for b in 0..self.first_data_block {
            set_bit(&mut found.blocks, b);
        }
        for g in 0..self.groups.len() {
            let start = self.first_data_block + g as u32 * self.blocks_per_group;
            if !sparse || g <= 1 || [3, 5, 7].iter().any(|&p| power_of(g, p)) {
                for b in start..(start + head).min(self.blocks_count) {
                    set_bit(&mut found.blocks, b);
                }
            }
            let (blocks, inodes, first) = (self.groups[g].block_bitmap, self.groups[g].inode_bitmap, self.groups[g].inode_table);
            set_bit(&mut found.blocks, blocks);
            set_bit(&mut found.blocks, inodes);
            for b in first..first + inode_blocks {
                set_bit(&mut found.blocks, b);
            }
        }
        // Inodes with a purpose and no name: 7 keeps the room for the group table to grow.
        for ino in 1..self.first_free_inode() {
            if ino != ROOT_INO {
                let mut raw = self.read_inode(ino)?;
                self.mark_blocks(&mut raw, u32::MAX, found)?;
            }
        }
        Ok(())
    }

    /// One file's blocks: none past its size, each marked as used, and i_blocks their number.
    fn mend_blocks(&mut self, ino: u32, found: &mut Found) -> Result<(), Errno> {
        let mut raw = self.read_inode(ino)?;
        let kind = get16(&raw, 0) & S_IFMT;
        // A short symlink keeps its target where the block numbers would be.
        if !matches!(kind, S_IFREG | S_IFDIR) && !(kind == S_IFLNK && get32(&raw, 28) != 0) {
            return Ok(());
        }
        let size = get32(&raw, 4) as u64 | if kind == S_IFREG { (get32(&raw, 108) as u64) << 32 } else { 0 };
        let keep = if kind == S_IFDIR { u32::MAX } else { size.div_ceil(self.block_size as u64).min(u32::MAX as u64) as u32 };
        let before = raw.clone();
        let count = self.mark_blocks(&mut raw, keep, found)?;
        put32(&mut raw, 28, count * (self.block_size / 512) as u32);
        if raw != before {
            self.write_inode(ino, &raw)?;
            found.mended += 1;
        }
        Ok(())
    }

    /// Marks the blocks an inode points to, and takes away pointers to blocks of the file from
    /// `keep` on or outside the disk. How many are left, with the pointer tables.
    fn mark_blocks(&mut self, raw: &mut [u8], keep: u32, found: &mut Found) -> Result<u32, Errno> {
        let ppb = self.pointers_per_block();
        let mut count = 0;
        for slot in 0..15u32 {
            let (first, depth) = match slot {
                0..12 => (slot, 0),
                12 => (12, 1),
                13 => (12 + ppb, 2),
                _ => (12 + ppb + ppb * ppb, 3),
            };
            let at = 40 + slot as usize * 4;
            let block = get32(raw, at);
            if block != 0 {
                let n = self.mark_tree(block, first, depth, keep, found)?;
                if n == 0 {
                    put32(raw, at, 0);
                }
                count += n;
            }
        }
        let attributes = get32(raw, 104);
        if attributes != 0 && attributes < self.blocks_count {
            set_bit(&mut found.blocks, attributes);
            count += 1;
        }
        Ok(count)
    }

    /// The same for a block and, when it's a table of pointers (`depth` deep), what's under it.
    /// `first` is where in the file it starts. 0 when it isn't to be kept.
    fn mark_tree(&mut self, block: u32, first: u32, depth: u32, keep: u32, found: &mut Found) -> Result<u32, Errno> {
        if block < self.first_data_block || block >= self.blocks_count || first >= keep {
            return Ok(0);
        }
        set_bit(&mut found.blocks, block);
        let mut count = 1;
        if depth > 0 {
            let ppb = self.pointers_per_block();
            let span = ppb.pow(depth - 1);
            let mut table = self.read_block(block)?;
            let mut changed = false;
            for i in 0..ppb {
                let child = get32(&table, i as usize * 4);
                if child == 0 {
                    continue;
                }
                let n = self.mark_tree(child, first.saturating_add(i * span), depth - 1, keep, found)?;
                if n == 0 {
                    put32(&mut table, i as usize * 4, 0);
                    changed = true;
                }
                count += n;
            }
            if changed {
                self.write_block(block, &table)?;
                found.mended += 1;
            }
        }
        Ok(count)
    }

    /// The records of what's free: the bitmaps and counts as the walk found things, and inodes
    /// without a name emptied.
    fn mend_records(&mut self, found: &mut Found) -> Result<(), Errno> {
        let (mut all_blocks, mut all_inodes) = (0u32, 0u32);
        for g in 0..self.groups.len() {
            // Blocks: what doesn't exist (past the end, in the last group) counts as used.
            let start = self.first_data_block + g as u32 * self.blocks_per_group;
            let mut map = vec![0u8; self.block_size];
            let mut free_blocks = 0;
            for i in 0..self.block_size as u32 * 8 {
                let block = start as u64 + i as u64;
                if i >= self.blocks_per_group || block >= self.blocks_count as u64 || has_bit(&found.blocks, block as u32) {
                    set_bit(&mut map, i);
                } else {
                    free_blocks += 1;
                }
            }
            self.replace_map(self.groups[g].block_bitmap, map, found)?;

            let old = self.read_block(self.groups[g].inode_bitmap)?;
            let mut map = vec![0u8; self.block_size];
            let (mut free_inodes, mut last) = (0, 0);
            for i in 0..self.block_size as u32 * 8 {
                let ino = g as u32 * self.inodes_per_group + i + 1;
                if i >= self.inodes_per_group {
                    set_bit(&mut map, i);
                } else {
                    if ino < self.first_free_inode() || found.links.contains_key(&ino) {
                        set_bit(&mut map, i);
                    } else {
                        free_inodes += 1;
                    }
                    if has_bit(&map, i) || has_bit(&old, i) {
                        last = i + 1;
                    }
                }
            }
            // Inodes are given out from the first free one on, so one made just before the end is
            // among those known to be used or close after them.
            for i in 0..(last + 64).min(self.inodes_per_group) {
                let ino = g as u32 * self.inodes_per_group + i + 1;
                if has_bit(&map, i) {
                    continue;
                }
                let raw = self.read_inode(ino)?;
                if get16(&raw, 26) != 0 || (get16(&raw, 0) != 0 && get32(&raw, 20) == 0) {
                    self.write_inode(ino, &vec![0u8; self.inode_size])?;
                    found.mended += 1;
                }
            }
            self.replace_map(self.groups[g].inode_bitmap, map, found)?;

            let first = g as u32 * self.inodes_per_group + 1;
            let used_dirs = found.folders.range(first..first + self.inodes_per_group).count();
            let group = &mut self.groups[g];
            let counts = (free_blocks as u16, free_inodes as u16, used_dirs as u16);
            if (group.free_blocks, group.free_inodes, group.used_dirs) != counts {
                (group.free_blocks, group.free_inodes, group.used_dirs) = counts;
                self.save_metadata(g)?;
                found.mended += 1;
            }
            all_blocks += free_blocks;
            all_inodes += free_inodes;
        }
        if (get32(&self.sb, 12), get32(&self.sb, 16)) != (all_blocks, all_inodes) {
            put32(&mut self.sb, 12, all_blocks);
            put32(&mut self.sb, 16, all_inodes);
            self.sb_dirty = true;
            found.mended += 1;
        }
        Ok(())
    }

    fn replace_map(&mut self, block: u32, map: Vec<u8>, found: &mut Found) -> Result<(), Errno> {
        if self.read_block(block)? != map {
            self.write_block_deferred(block, map);
            found.mended += 1;
        }
        Ok(())
    }
}

fn set_bit(map: &mut [u8], i: u32) {
    map[(i / 8) as usize] |= 1 << (i % 8);
}

fn has_bit(map: &[u8], i: u32) -> bool {
    map[(i / 8) as usize] & (1 << (i % 8)) != 0
}
