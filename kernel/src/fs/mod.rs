//! The file tree. Like Linux's VFS, every file, whatever file system it lives on, answers the same
//! questions (read, write, list, look up a name, create, remove), so the system calls don't care
//! where a file is. File systems:
//!
//! - an in-memory one (like tmpfs) for `/`, filled from the boot archive;
//! - ext2 on a disk: on an installed system the whole of `/` (`mount_root`), with `/dev`, `/sys`,
//!   `/tmp`, `/run` and `/boot` still in memory; on the ISO, `/root` when a disk is attached
//!   (`mount_disk`); and anywhere a program mounts one (`mount`);
//! - `/proc`, made up on each lookup; device files; and pipes (in `pipe`).
//!
//! What's mounted where is a table of paths (`MountTable`) that `lookup` checks as it walks; the
//! in-memory tree (`root`) is what's left where nothing is mounted.
//!
//! Paths are resolved as text: the current directory is an absolute path, and "." / ".." / symlinks
//! are worked out before walking the tree.
//!
//! A process may have a root of its own (chroot): the paths it gives are inside it ("/" is its
//! root, and ".." stops there), and the kernel keeps every path as it is in the whole tree,
//! turning them around at the edges (`rooted`, `unrooted`).

pub mod cpio;
pub mod eventfd;
pub mod ext2;
pub mod lock;
pub mod memfile;
pub mod gpt;
pub mod notify;
pub mod pipe;
pub mod procfs;
pub mod sysfs;

use crate::sys::errno::*;
use alloc::collections::BTreeMap;
use alloc::string::{String, ToString};
use alloc::sync::Arc;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicU64, Ordering};
use ext2::Ext2;
use spin::{Mutex, Once};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Device {
    /// /dev/console and /dev/tty0: the screen and keyboard (and serial port).
    Console,
    /// /dev/tty: whichever terminal controls the process opening it.
    Tty,
    /// /dev/ptmx: each open makes a new pseudo-terminal (pty.rs) and is its outside end.
    Ptmx,
    /// /dev/pts/N: the inside of pseudo-terminal N.
    Pts(u32),
    Null,
    Zero,
    /// /dev/full: zeros to read, and always full to write to (ENOSPC).
    Full,
    Random,
    /// /dev/window: each open makes a new window on the screen (console.rs).
    Window,
    /// /dev/clipboard: what was copied, shared by every program. Writing replaces it (from the
    /// start of the file), reading returns it.
    Clipboard,
    /// /dev/vda, /dev/vdb...: a whole disk, read and written in whole sectors (the installer).
    Disk(u32),
    /// /dev/dsp: write samples to play them (OSS; audio.rs).
    Dsp,
    /// /dev/mixer: the volume (OSS).
    Mixer,
}

pub static CLIPBOARD: Mutex<Vec<u8>> = Mutex::new(Vec::new());

pub enum Kind {
    Dir(Mutex<BTreeMap<String, Arc<Node>>>),
    File(Mutex<Vec<u8>>),
    Symlink(String),
    Device(Device),
    /// A Unix socket's name: what a program bound connects to it (net/unix.rs).
    Socket,
    /// /proc/<pid>/mem: that process's memory, by address.
    ProcMem(u32),
    /// An inode on an ext2 disk (a file, directory, symlink or socket).
    Ext2(Arc<Ext2>, u32),
    /// A read-only file whose contents are in memory for good: /boot/kernel and
    /// /boot/initramfs.cpio, what the bootloader loaded (the installer copies them).
    Static(&'static [u8]),
    /// A file in memory pages (memfd_create; fs/memfile.rs).
    Memory(Mutex<memfile::MemFile>),
    /// /proc itself: what's in it is made up afresh each time something looks, so a program that
    /// holds it open (bubblewrap does, across pivot_root) sees processes and files as they are now.
    ProcRoot,
    /// /proc/<pid>: made up entry by entry, when one is looked at (a process with sixty threads
    /// has sixty task folders, each with a link per open file: building them all for every look at
    /// /proc/self/maps took most of the time the kernel lock was held while Firefox started).
    ProcProcess(u32),
    /// /proc/<pid>/task, the same way.
    ProcTasks(u32),
    /// /proc/<pid>/maps: made from that process's page tables each time it's read (glibc reads it
    /// to find the main thread's stack: pthread_getattr_np).
    ProcMaps(u32),
}

/// What kind of thing a node is, whatever file system it's on.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Type {
    Dir,
    File,
    Symlink,
    Device(Device),
    Socket,
}

/// What to create in a directory.
pub enum New<'a> {
    File(u32),
    Dir(u32),
    Symlink(&'a str),
    Socket(u32),
}

pub struct Node {
    ino: u64,
    mode: Mutex<u32>, // permission bits, for in-memory nodes
    /// Who owns it, for in-memory nodes (an ext2 file keeps this in its inode).
    owner: Mutex<(u32, u32)>,
    pub kind: Kind,
    mtime: AtomicU64,
    /// How many names an in-memory node has (hard links); 0 once removed while still open. (An
    /// ext2 inode counts its own.)
    links: AtomicU64,
}

pub const S_IFDIR: u32 = 0o040000;
pub const S_IFREG: u32 = 0o100000;
pub const S_IFLNK: u32 = 0o120000;
pub const S_IFCHR: u32 = 0o020000;
pub const S_IFIFO: u32 = 0o010000;
pub const S_IFSOCK: u32 = 0o140000;
pub const S_IFMT_MASK: u32 = 0o170000;
/// Set-user-id and set-group-id: running the file takes on its owner's identity.
pub const S_ISUID: u32 = 0o4000;
pub const S_ISGID: u32 = 0o2000;

/// The device number stat reports for the in-memory file system (each ext2 has its own).
const DEV_MEMORY: u64 = 1;

static NEXT_INO: AtomicU64 = AtomicU64::new(1);

impl Node {
    pub fn new(kind: Kind, mode: u32) -> Arc<Node> {
        Arc::new(Node {
            ino: NEXT_INO.fetch_add(1, Ordering::Relaxed),
            mode: Mutex::new(mode & 0o7777),
            owner: Mutex::new((0, 0)),
            kind,
            mtime: AtomicU64::new(crate::time::realtime().0),
            links: AtomicU64::new(1),
        })
    }

    pub fn dir() -> Arc<Node> {
        Node::new(Kind::Dir(Mutex::new(BTreeMap::new())), 0o755)
    }

    /// What a /proc/<pid>/ns link ("mnt:[4026531841]") leads to: the namespace, as a read-only
    /// object whose inode number is its id (so two processes in one compare equal).
    fn namespace(id: u64) -> Arc<Node> {
        Arc::new(Node {
            ino: id,
            mode: Mutex::new(0o444),
            owner: Mutex::new((0, 0)),
            kind: Kind::File(Mutex::new(Vec::new())),
            mtime: AtomicU64::new(0),
            links: AtomicU64::new(1),
        })
    }

    pub fn file(data: Vec<u8>, mode: u32) -> Arc<Node> {
        Node::new(Kind::File(Mutex::new(data)), mode)
    }

    pub fn ext2(fs: Arc<Ext2>, ino: u32) -> Arc<Node> {
        Arc::new(Node {
            ino: ino as u64,
            mode: Mutex::new(0),
            owner: Mutex::new((0, 0)),
            kind: Kind::Ext2(fs, ino),
            mtime: AtomicU64::new(0),
            links: AtomicU64::new(1),
        })
    }

    /// An open file of this node was made: an ext2 inode then outlives its last name until the
    /// matching `closed` (proc/fd.rs's OpenFile calls both).
    pub fn opened(&self) {
        if let Kind::Ext2(fs, ino) = &self.kind {
            fs.opened(*ino);
        }
    }

    pub fn closed(&self) {
        if let Kind::Ext2(fs, ino) = &self.kind {
            fs.closed(*ino);
        }
    }

    fn ext2_info(&self) -> Option<ext2::Info> {
        match &self.kind {
            Kind::Ext2(fs, ino) => fs.info(*ino).ok(),
            _ => None,
        }
    }

    pub fn kind_of(&self) -> Type {
        match &self.kind {
            Kind::Dir(_) | Kind::ProcRoot | Kind::ProcProcess(_) | Kind::ProcTasks(_) => Type::Dir,
            Kind::File(_) => Type::File,
            Kind::Symlink(_) => Type::Symlink,
            Kind::Device(d) => Type::Device(*d),
            Kind::Socket => Type::Socket,
            Kind::ProcMem(_) | Kind::Static(_) | Kind::Memory(_) | Kind::ProcMaps(_) => Type::File,
            Kind::Ext2(..) => match self.ext2_info().map_or(0, |i| i.mode as u32 & S_IFMT_MASK) {
                S_IFDIR => Type::Dir,
                S_IFLNK => Type::Symlink,
                S_IFSOCK => Type::Socket,
                _ => Type::File,
            },
        }
    }

    pub fn is_dir(&self) -> bool {
        self.kind_of() == Type::Dir
    }

    pub fn inode_number(&self) -> u64 {
        self.ino
    }

    pub fn dev(&self) -> u64 {
        match &self.kind {
            Kind::Ext2(fs, _) => fs.dev,
            _ => DEV_MEMORY,
        }
    }

    /// Permission bits.
    pub fn mode_bits(&self) -> u32 {
        match self.ext2_info() {
            Some(info) => info.mode as u32 & 0o7777,
            None => *self.mode.lock(),
        }
    }

    /// May the running program touch it that way? `want` is 4 to read, 2 to write, 1 to run (or,
    /// for a folder, to go through it).
    pub fn allows(&self, want: u32) -> bool {
        let who = crate::proc::asking();
        // (Root goes through any folder.)
        if who.is_root() && self.is_dir() {
            return true;
        }
        let (uid, gid) = self.owner();
        who.allows(self.mode_bits(), uid, gid, want)
    }

    /// Who owns it: (user, group).
    pub fn owner(&self) -> (u32, u32) {
        match &self.kind {
            Kind::Ext2(fs, ino) => fs.owner(*ino),
            _ => *self.owner.lock(),
        }
    }

    pub fn set_owner(&self, uid: u32, gid: u32) -> Result<(), Errno> {
        match &self.kind {
            Kind::Ext2(fs, ino) => fs.set_owner(*ino, uid, gid),
            _ => {
                *self.owner.lock() = (uid, gid);
                Ok(())
            }
        }
    }

    pub fn set_mode(&self, mode: u32) -> Result<(), Errno> {
        match &self.kind {
            Kind::Ext2(fs, ino) => fs.set_mode(*ino, mode),
            _ => {
                *self.mode.lock() = mode & 0o7777;
                Ok(())
            }
        }
    }

    /// The full st_mode: file type and permissions.
    pub fn st_mode(&self) -> u32 {
        let kind = match self.kind_of() {
            Type::Dir => S_IFDIR,
            Type::File => S_IFREG,
            Type::Symlink => S_IFLNK,
            Type::Device(_) => S_IFCHR,
            Type::Socket => S_IFSOCK,
        };
        kind | self.mode_bits()
    }

    pub fn size(&self) -> u64 {
        match &self.kind {
            Kind::File(data) => data.lock().len() as u64,
            Kind::Memory(m) => m.lock().size(),
            Kind::Symlink(target) => target.len() as u64,
            Kind::Dir(entries) => entries.lock().len() as u64 * 32,
            Kind::Device(_) | Kind::Socket | Kind::ProcMem(_) | Kind::ProcRoot | Kind::ProcProcess(_) | Kind::ProcTasks(_) | Kind::ProcMaps(_) => 0,
            Kind::Static(data) => data.len() as u64,
            Kind::Ext2(..) => self.ext2_info().map_or(0, |i| i.size),
        }
    }

    pub fn nlink(&self) -> u64 {
        match self.ext2_info() {
            Some(info) => info.links as u64,
            None if self.is_dir() => 2,
            None => self.links.load(Ordering::Relaxed),
        }
    }

    /// Seconds since 1970 of the last change.
    pub fn mtime(&self) -> u64 {
        match self.ext2_info() {
            Some(info) => info.mtime as u64,
            None => self.mtime.load(Ordering::Relaxed),
        }
    }

    pub fn touch(&self) {
        self.mtime.store(crate::time::realtime().0, Ordering::Relaxed);
    }

    pub fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize, Errno> {
        match &self.kind {
            Kind::File(data) => {
                let data = data.lock();
                let pos = (offset as usize).min(data.len());
                let n = (data.len() - pos).min(buf.len());
                buf[..n].copy_from_slice(&data[pos..pos + n]);
                Ok(n)
            }
            Kind::Ext2(fs, ino) if self.kind_of() == Type::File => fs.read_at(*ino, offset, buf),
            Kind::Memory(m) => Ok(m.lock().read_at(offset, buf)),
            Kind::ProcMem(pid) => crate::proc::ptrace::mem_read(*pid, offset, buf),
            Kind::ProcMaps(pid) => {
                let data = procfs::maps(*pid);
                let pos = (offset as usize).min(data.len());
                let n = (data.len() - pos).min(buf.len());
                buf[..n].copy_from_slice(&data[pos..pos + n]);
                Ok(n)
            }
            Kind::Static(data) => {
                let pos = (offset as usize).min(data.len());
                let n = (data.len() - pos).min(buf.len());
                buf[..n].copy_from_slice(&data[pos..pos + n]);
                Ok(n)
            }
            _ if self.is_dir() => Err(EISDIR),
            _ => Err(EINVAL),
        }
    }

    pub fn write_at(&self, offset: u64, data: &[u8]) -> Result<usize, Errno> {
        match &self.kind {
            Kind::ProcMem(pid) => crate::proc::ptrace::mem_write(*pid, offset, data),
            Kind::File(contents) => {
                let mut contents = contents.lock();
                let pos = offset as usize;
                if contents.len() < pos + data.len() {
                    contents.resize(pos + data.len(), 0);
                }
                contents[pos..pos + data.len()].copy_from_slice(data);
                drop(contents);
                self.touch();
                Ok(data.len())
            }
            Kind::Ext2(fs, ino) if self.kind_of() == Type::File => fs.write_at(*ino, offset, data),
            Kind::Memory(m) => m.lock().write_at(offset, data),
            _ if self.is_dir() => Err(EISDIR),
            _ => Err(EINVAL),
        }
    }

    pub fn truncate(&self, len: u64) -> Result<(), Errno> {
        match &self.kind {
            Kind::File(data) => {
                data.lock().resize(len as usize, 0);
                self.touch();
                Ok(())
            }
            Kind::Memory(m) => m.lock().truncate(len),
            Kind::Ext2(fs, ino) if self.kind_of() == Type::File => fs.truncate(*ino, len),
            _ if self.is_dir() => Err(EISDIR),
            _ => Err(EINVAL),
        }
    }

    /// The whole contents of a file (loading programs, mapping files).
    pub fn read_all(&self) -> Result<Vec<u8>, Errno> {
        let mut data = alloc::vec![0u8; self.size() as usize];
        let n = self.read_at(0, &mut data)?;
        data.truncate(n);
        Ok(data)
    }

    pub fn readlink(&self) -> Result<String, Errno> {
        match &self.kind {
            Kind::Symlink(target) => Ok(target.clone()),
            Kind::Ext2(fs, ino) => fs.readlink(*ino),
            _ => Err(EINVAL),
        }
    }

    /// The entry `name` in this directory.
    pub fn child(&self, name: &str) -> Result<Arc<Node>, Errno> {
        match &self.kind {
            Kind::Dir(entries) => entries.lock().get(name).cloned().ok_or(ENOENT),
            Kind::Ext2(fs, ino) => Ok(Node::ext2(fs.clone(), fs.lookup(*ino, name)?)),
            Kind::ProcRoot => procfs::root_child(name),
            Kind::ProcProcess(pid) => procfs::process_child(*pid, name),
            Kind::ProcTasks(tgid) => procfs::task_child(*tgid, name),
            _ => Err(ENOTDIR),
        }
    }

    /// (name, inode number, Linux d_type) for every entry, "." and ".." included.
    pub fn list(&self) -> Result<Vec<(String, u64, u8)>, Errno> {
        match &self.kind {
            Kind::ProcRoot => procfs::build().list(),
            Kind::ProcProcess(pid) => procfs::process_dir_of(*pid)?.list(),
            Kind::ProcTasks(tgid) => procfs::tasks_dir(*tgid).list(),
            Kind::Dir(entries) => {
                let mut out: Vec<(String, u64, u8)> = alloc::vec![(".".into(), self.ino, 4), ("..".into(), self.ino, 4)];
                for (name, child) in entries.lock().iter() {
                    let dtype = match child.kind_of() {
                        Type::Dir => 4,
                        Type::File => 8,
                        Type::Symlink => 10,
                        Type::Device(_) => 2,
                        Type::Socket => 12,
                    };
                    out.push((name.clone(), child.ino, dtype));
                }
                Ok(out)
            }
            Kind::Ext2(fs, ino) => {
                // ext2's file type codes differ from d_type's.
                let to_dtype = |t: u8| match t {
                    1 => 8,
                    2 => 4,
                    3 => 2,
                    4 => 6,
                    5 => 1,
                    6 => 12,
                    7 => 10,
                    _ => 0,
                };
                Ok(fs.list(*ino)?.into_iter().map(|(n, i, t)| (n, i as u64, to_dtype(t))).collect())
            }
            _ => Err(ENOTDIR),
        }
    }

    /// Creates a file, directory, symlink or socket called `name` here.
    pub fn create(&self, name: &str, new: New) -> Result<Arc<Node>, Errno> {
        check_name(name)?;
        match &self.kind {
            Kind::Dir(entries) => {
                let node = match new {
                    // In memory pages, not the kernel's heap (a fixed 256 MiB, much of it the boot
                    // archive): /tmp can hold big files, and mapping one shared shares its pages.
                    New::File(mode) => Node::new(Kind::Memory(Mutex::new(memfile::MemFile::new())), mode),
                    New::Dir(mode) => {
                        let d = Node::dir();
                        *d.mode.lock() = mode & 0o7777;
                        d
                    }
                    New::Symlink(target) => Node::new(Kind::Symlink(target.to_string()), 0o777),
                    New::Socket(mode) => Node::new(Kind::Socket, mode),
                };
                let mut entries = entries.lock();
                if entries.contains_key(name) {
                    return Err(EEXIST);
                }
                entries.insert(name.to_string(), node.clone());
                self.touch();
                Ok(node)
            }
            Kind::Ext2(fs, ino) => {
                let new = match new {
                    New::File(mode) => ext2::New::File(mode as u16),
                    New::Dir(mode) => ext2::New::Dir(mode as u16),
                    New::Symlink(target) => ext2::New::Symlink(target),
                    New::Socket(mode) => ext2::New::Socket(mode as u16),
                };
                Ok(Node::ext2(fs.clone(), fs.create(*ino, name, new)?))
            }
            _ => Err(ENOTDIR),
        }
    }

    /// A hard link: `node` gets the additional name `name` here.
    pub fn add_link(&self, name: &str, node: &Arc<Node>) -> Result<(), Errno> {
        check_name(name)?;
        match (&self.kind, &node.kind) {
            (Kind::Ext2(fs, dir), Kind::Ext2(other, ino)) if Arc::ptr_eq(fs, other) => fs.link(*dir, name, *ino),
            // Hard links can't cross file systems.
            (Kind::Ext2(..), _) | (Kind::Dir(_), Kind::Ext2(..)) => Err(EXDEV),
            (Kind::Dir(entries), _) => {
                let mut entries = entries.lock();
                if entries.contains_key(name) {
                    return Err(EEXIST);
                }
                entries.insert(name.to_string(), node.clone());
                node.links.fetch_add(1, Ordering::Relaxed);
                self.touch();
                Ok(())
            }
            _ => Err(ENOTDIR),
        }
    }

    /// Removes the entry `name`. `dir` says whether a directory (rmdir) or anything else (unlink) is
    /// expected.
    pub fn remove(&self, name: &str, dir: bool) -> Result<(), Errno> {
        match &self.kind {
            Kind::Dir(entries) => {
                let mut entries = entries.lock();
                let node = entries.get(name).ok_or(ENOENT)?;
                match (node.is_dir(), dir) {
                    (true, true) => {
                        if node.list()?.len() > 2 {
                            return Err(ENOTEMPTY);
                        }
                    }
                    (true, false) => return Err(EISDIR),
                    (false, true) => return Err(ENOTDIR),
                    _ => {}
                }
                if let Some(node) = entries.remove(name) {
                    node.links.fetch_sub(1, Ordering::Relaxed);
                }
                self.touch();
                Ok(())
            }
            Kind::Ext2(fs, ino) => fs.unlink(*ino, name, dir),
            _ => Err(ENOTDIR),
        }
    }
}

/// Moves `from_dir/from` to `to_dir/to`, on the same file system.
pub fn rename(from_dir: &Node, from: &str, to_dir: &Node, to: &str) -> Result<(), Errno> {
    check_name(to)?;
    match (&from_dir.kind, &to_dir.kind) {
        (Kind::Dir(a), Kind::Dir(b)) => {
            let node = a.lock().remove(from).ok_or(ENOENT)?;
            if let Some(existing) = b.lock().get(to) {
                if existing.is_dir() && existing.list().map_or(0, |l| l.len()) > 2 {
                    a.lock().insert(from.to_string(), node);
                    return Err(ENOTEMPTY);
                }
            }
            // A file it replaces loses that name.
            if let Some(replaced) = b.lock().insert(to.to_string(), node) {
                replaced.links.fetch_sub(1, Ordering::Relaxed);
            }
            from_dir.touch();
            to_dir.touch();
            Ok(())
        }
        (Kind::Ext2(fs, a), Kind::Ext2(other, b)) if Arc::ptr_eq(fs, other) => fs.rename(*a, from, *b, to),
        _ => Err(EXDEV),
    }
}

static ROOT: Once<Arc<Node>> = Once::new();

pub fn root() -> &'static Arc<Node> {
    ROOT.call_once(Node::dir)
}

/// Joins `path` onto `base` (an absolute directory) and removes "." and "..".
/// The root directory of the process running now: "/", or where it was chroot()ed.
pub fn current_root() -> String {
    crate::proc::current_root()
}

/// A path as a process with root `root` sees it, to the path in the whole tree.
pub fn rooted(root: &str, path: &str) -> String {
    let inside = normalize("/", path);
    match (root, inside.as_str()) {
        ("/", _) => inside,
        (_, "/") => String::from(root),
        _ => String::from(root) + &inside,
    }
}

/// A path in the whole tree, as a process with root `root` sees it; None if it's outside.
pub fn unrooted(root: &str, path: &str) -> Option<String> {
    if root == "/" {
        return Some(String::from(path));
    }
    if path == root {
        return Some(String::from("/"));
    }
    path.strip_prefix(root).filter(|rest| rest.starts_with('/')).map(String::from)
}

pub fn normalize(base: &str, path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    let base = if path.starts_with('/') { "" } else { base };
    for part in base.split('/').chain(path.split('/')) {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            p => parts.push(p),
        }
    }
    let mut out = String::from("/");
    out.push_str(&parts.join("/"));
    out
}

/// Finds the node at an absolute path. Symlinks along the way are followed; the last one only when
/// `follow` is set.
pub fn lookup(path: &str, follow: bool) -> Result<Arc<Node>, Errno> {
    lookup_depth(&mounts(), path, follow, 0)
}

/// Finds a node as the system sees it, whatever mount namespace the caller is in (what a sandbox
/// mounts "devpts" or "sysfs" from).
pub fn lookup_system(path: &str) -> Result<Arc<Node>, Errno> {
    let table = system_mounts().table.lock().clone();
    lookup_depth(&table, path, true, 0)
}

/// Names in a directory are at most 255 bytes, as on Linux (ext2 keeps a name's length in one
/// byte, so a longer one would also spoil the directory it went into).
pub fn check_name(name: &str) -> Result<(), Errno> {
    if name.len() > 255 { Err(ENAMETOOLONG) } else { Ok(()) }
}

fn lookup_depth(mounts: &BTreeMap<String, Mount>, path: &str, follow: bool, depth: u32) -> Result<Arc<Node>, Errno> {
    if depth > 16 {
        return Err(ELOOP);
    }
    let path = normalize("/", path);
    let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
    // Only the folders past the top need checking, and only if something's mounted there.
    let below_root = mounts.len() > usize::from(mounts.contains_key("/"));
    let mut node = mounts.get("/").map_or_else(|| root().clone(), |m| m.node.clone());
    for (i, part) in parts.iter().enumerate() {
        // /proc is made up fresh each time it's looked at. (A sandbox's table says where its own
        // /proc is, if it has one, like any other mount.)
        if i == 0 && *part == "proc" && !mounts.values().any(|m| m.fstype == "proc") {
            let fresh = procfs::live();
            if parts.len() == 1 {
                return Ok(fresh);
            }
            node = fresh;
            continue;
        }
        check_name(part)?;
        // Going through a folder takes its search permission ("x").
        if node.is_dir() && !node.allows(1) {
            return Err(EACCES);
        }
        let mounted = if below_root { mounts.get(&(String::from("/") + &parts[..=i].join("/"))) } else { None };
        let next = match mounted {
            // A proc mounted somewhere (in a sandbox) is made up fresh too.
            Some(m) => m.node.clone(),
            None => node.child(part)?,
        };
        let last = i + 1 == parts.len();
        if next.kind_of() == Type::Symlink && (!last || follow) {
            let target = next.readlink()?;
            // A namespace's link, in /proc/<pid>/ns, leads to the namespace itself.
            if let Some(id) = target.split_once(":[").and_then(|(_, rest)| rest.strip_suffix(']')).and_then(|n| n.parse::<u64>().ok()) {
                return if last { Ok(Node::namespace(id)) } else { Err(ENOTDIR) };
            }
            let here = String::from("/") + &parts[..i].join("/");
            // Inside a chroot, a link is followed as it would be from in there: an absolute
            // target starts at the root, and ".." stops at it.
            let root = current_root();
            let mut rest = match unrooted(&root, &here) {
                Some(inside) => rooted(&root, &normalize(&inside, &target)),
                None => normalize(&here, &target),
            };
            for p in &parts[i + 1..] {
                rest.push('/');
                rest.push_str(p);
            }
            return lookup_depth(mounts, &rest, follow, depth + 1);
        }
        node = next;
    }
    Ok(node)
}

/// Splits an absolute path into (parent directory node, final name).
pub fn parent_of(path: &str) -> Result<(Arc<Node>, String), Errno> {
    let path = normalize("/", path);
    let (dir, name) = path.rsplit_once('/').ok_or(EINVAL)?;
    if name.is_empty() {
        return Err(EEXIST); // the root
    }
    let parent = lookup(if dir.is_empty() { "/" } else { dir }, true)?;
    if !parent.is_dir() {
        return Err(ENOTDIR);
    }
    Ok((parent, name.to_string()))
}

/// Creates every directory along an absolute path (used while building the tree at boot).
pub fn mkdir_p(path: &str) -> Arc<Node> {
    let mut node = root().clone();
    for part in path.split('/').filter(|p| !p.is_empty()) {
        let next = match &node.kind {
            Kind::Dir(entries) => entries.lock().entry(part.to_string()).or_insert_with(Node::dir).clone(),
            _ => panic!("{path}: not a directory"),
        };
        node = next;
    }
    node
}

/// Puts a node at an absolute path, replacing what was there (boot-time setup, mounting).
pub fn install(path: &str, node: Arc<Node>) {
    let (dir, name) = path.rsplit_once('/').unwrap();
    let parent = mkdir_p(dir);
    if let Kind::Dir(entries) = &parent.kind {
        entries.lock().insert(name.to_string(), node);
    }
}

/// Takes a node the kernel put in the in-memory tree away again (a pseudo-terminal's /dev/pts/N).
pub fn uninstall(path: &str) {
    let Some((dir, name)) = path.rsplit_once('/') else { return };
    if let Ok(parent) = lookup(dir, true) {
        if let Kind::Dir(entries) = &parent.kind {
            entries.lock().remove(name);
        }
    }
}

/// Something mounted: what's there, and for /proc/mounts the device and file system.
#[derive(Clone)]
pub struct Mount {
    pub node: Arc<Node>,
    /// "/dev/vda2", or "tmpfs" and the like for the in-memory ones.
    pub source: String,
    pub fstype: &'static str,
}

/// What's mounted where, by absolute path (see `lookup_depth`). Changed by copying (mounting is
/// rare), so a lookup only takes a reference to the table as it is.
///
/// The system has one; a sandbox (a process that called unshare(CLONE_NEWNS), and its children)
/// has its own copy, which it can change without the rest of the system seeing: that's a mount
/// namespace. Each process says which it uses (`proc::Sandbox::mounts`).
pub struct MountTable {
    table: Mutex<Arc<BTreeMap<String, Mount>>>,
    /// After pivot_root(".", "."), the old root sits on top of the new one until it's unmounted
    /// (bubblewrap does this). We keep only the new one; the unmount that follows is let through.
    old_root_on_top: core::sync::atomic::AtomicBool,
}

impl MountTable {
    fn new(table: Arc<BTreeMap<String, Mount>>) -> Arc<MountTable> {
        Arc::new(MountTable { table: Mutex::new(table), old_root_on_top: core::sync::atomic::AtomicBool::new(false) })
    }

    /// A copy of this table, for a new mount namespace. The system's /proc, which isn't in its table
    /// (it's at /proc whatever is mounted), is in the copy, so it moves with pivot_root like the rest.
    pub fn copy(&self) -> Arc<MountTable> {
        let mut table = self.table.lock().clone();
        if !table.values().any(|m| m.fstype == "proc") {
            Arc::make_mut(&mut table).insert(String::from("/proc"), Mount { node: procfs::live(), source: String::from("proc"), fstype: "proc" });
        }
        MountTable::new(table)
    }
}

static SYSTEM_MOUNTS: Once<Arc<MountTable>> = Once::new();

/// The system's mount table.
pub fn system_mounts() -> &'static Arc<MountTable> {
    SYSTEM_MOUNTS.call_once(|| MountTable::new(Arc::new(BTreeMap::new())))
}

/// The mount table the running process uses (the system's at boot).
pub fn current_mounts() -> Arc<MountTable> {
    crate::proc::current_mount_table().unwrap_or_else(|| system_mounts().clone())
}

/// The mount table as it is now, as the running process sees it.
pub fn mounts() -> Arc<BTreeMap<String, Mount>> {
    current_mounts().table.lock().clone()
}

/// The mount table a process sees.
pub fn mounts_of(p: &crate::proc::Process) -> Arc<BTreeMap<String, Mount>> {
    p.sandbox.mounts.as_ref().unwrap_or_else(|| system_mounts()).table.lock().clone()
}

/// Changes the running process's mount table.
fn change_mounts<T>(f: impl FnOnce(&mut BTreeMap<String, Mount>) -> T) -> T {
    let mounts = current_mounts();
    let mut table = mounts.table.lock();
    f(Arc::make_mut(&mut table))
}

/// Changes the system's mount table, whoever is running (at boot, and for disks).
fn change_system_mounts<T>(f: impl FnOnce(&mut BTreeMap<String, Mount>) -> T) -> T {
    let mut table = system_mounts().table.lock();
    f(Arc::make_mut(&mut table))
}

/// Whether the running process has a mount table of its own (is in a mount namespace).
pub fn in_mount_namespace() -> bool {
    crate::proc::current_mount_table().is_some()
}

/// What stays in memory when `/` is on a disk, and the file system /proc/mounts calls it.
const MEMORY_MOUNTS: [(&str, &str); 5] = [("/dev", "devtmpfs"), ("/sys", "sysfs"), ("/tmp", "tmpfs"), ("/run", "tmpfs"), ("/boot", "tmpfs")];

fn ext2_mount(path: &str, fs: Arc<Ext2>, device: &str) {
    let node = Node::ext2(fs, ext2::ROOT_INO);
    let mount = Mount { node, source: alloc::format!("/dev/{device}"), fstype: "ext2" };
    if in_mount_namespace() { change_mounts(|m| m.insert(path.to_string(), mount)) } else { change_system_mounts(|m| m.insert(path.to_string(), mount)) };
    crate::log!("ext2 on {device} mounted at {path}");
}

/// Is `/` on a disk?
pub fn root_on_disk() -> bool {
    mounts().contains_key("/")
}

/// Mounts the partition named "Kite system" (what the installer makes) as `/`, keeping /dev,
/// /sys, /tmp, /run and /boot in memory and making their folders on the disk if they aren't there
/// yet (so a listing of `/` shows them). None if no disk has one. Says which device it was.
pub fn mount_root() -> Option<Result<String, String>> {
    let (disk, number, first) = (0..crate::drivers::virtio_blk::count())
        .find_map(|disk| gpt::find(disk, "Kite system").map(|(number, first)| (disk, number, first)))?;
    let device = alloc::format!("{}{}", crate::drivers::virtio_blk::name(disk), number);
    let fs = match Ext2::mount(ext2::Place { disk, base: first * 512 }) {
        Ok(fs) => fs,
        Err(why) => return Some(Err(why.to_string())),
    };
    let top = Node::ext2(fs.clone(), ext2::ROOT_INO);
    for (path, fstype) in MEMORY_MOUNTS.iter().copied().chain([("/proc", "proc")]) {
        if top.child(&path[1..]).is_err() {
            let _ = top.create(&path[1..], New::Dir(if path == "/tmp" { 0o1777 } else { 0o755 }));
        }
        if fstype != "proc" {
            let node = mkdir_p(path);
            if path == "/tmp" {
                *node.mode.lock() = 0o1777;
            }
            change_system_mounts(|m| m.insert(path.to_string(), Mount { node, source: fstype.to_string(), fstype }));
        }
    }
    ext2_mount("/", fs, &device);
    Some(Ok(device))
}

/// Mounts an ext2 file system at `path`, if there's one (None when there are no disks):
/// the partition named "Kite home" on a GPT disk (what the installer used to make), or else a
/// disk that's ext2 as a whole (what build.sh makes). Programs' files there survive a reboot.
/// Says where it found it.
pub fn mount_disk(path: &str) -> Option<Result<String, String>> {
    let disks = crate::drivers::virtio_blk::count();
    if disks == 0 {
        return None;
    }
    let mut places: Vec<(ext2::Place, String)> = Vec::new();
    for disk in 0..disks {
        // Disks installed before the rename to Kite still have the old partition name.
        let home = gpt::find(disk, "Kite home").or_else(|| gpt::find(disk, "KernelProject2 home"));
        if let Some((number, first)) = home {
            let name = alloc::format!("{}{}", crate::drivers::virtio_blk::name(disk), number);
            places.push((ext2::Place { disk, base: first * 512 }, name));
        }
    }
    for disk in 0..disks {
        places.push((ext2::Place { disk, base: 0 }, crate::drivers::virtio_blk::name(disk)));
    }
    let mut why = "not an ext2 file system";
    for (at, name) in places {
        match Ext2::mount(at) {
            Ok(fs) => {
                ext2_mount(path, fs, &name);
                return Some(Ok(name));
            }
            Err(e) => why = e,
        }
    }
    crate::log!("disk not mounted: {why}");
    Some(Err(why.to_string()))
}

/// mount(2): `source` ("/dev/vdb2", a partition, or "/dev/vdb", a whole disk) as `fstype` ("ext2",
/// or "tmpfs" for a new empty folder in memory) at the folder `path`.
pub fn mount(source: &str, path: &str, fstype: &str) -> Result<(), Errno> {
    if !lookup(path, true)?.is_dir() {
        return Err(ENOTDIR);
    }
    let mounts = mounts();
    // In a sandbox, mounting over what's there is how it's built (tmpfs on /tmp, and the like).
    if mounts.contains_key(path) && !in_mount_namespace() {
        return Err(EBUSY);
    }
    let special = |node: Arc<Node>, fstype: &'static str| {
        change_mounts(|m| m.insert(path.to_string(), Mount { node, source: source.to_string(), fstype }));
        Ok(())
    };
    match fstype {
        // These are the system's own, seen from a sandbox: /proc made up fresh for whoever looks,
        // the terminals' folder, /sys, and an empty folder for POSIX message queues (there are none).
        "proc" => special(procfs::live(), "proc"),
        "devpts" => special(lookup_system("/dev/pts")?, "devpts"),
        "sysfs" => special(lookup_system("/sys")?, "sysfs"),
        "mqueue" => special(Node::dir(), "mqueue"),
        "tmpfs" => {
            // Its owner is whoever mounted it (as for a sandbox's tmpfs on Linux).
            let node = Node::dir();
            let creds = crate::proc::current().creds;
            let _ = node.set_owner(creds.euid, creds.egid);
            change_mounts(|m| m.insert(path.to_string(), Mount { node, source: source.to_string(), fstype: "tmpfs" }));
            Ok(())
        }
        "ext2" => {
            // Two mounts of one file system would each keep their own idea of what's free.
            if mounts.values().any(|m| m.source == source) {
                return Err(EBUSY);
            }
            let name = source.strip_prefix("/dev/").ok_or(ENOTBLK)?;
            let disk = (0..crate::drivers::virtio_blk::count())
                .find(|&d| name.starts_with(crate::drivers::virtio_blk::name(d).as_str()))
                .ok_or(ENXIO)?;
            let base = match &name[3..] {
                "" => 0,
                number => {
                    let number: usize = number.parse().map_err(|_| ENXIO)?;
                    gpt::first_sector(disk, number).ok_or(ENXIO)? * 512
                }
            };
            let fs = Ext2::mount(ext2::Place { disk, base }).map_err(|_| EINVAL)?;
            ext2_mount(path, fs, name);
            Ok(())
        }
        _ => Err(ENODEV),
    }
}

/// A bind mount: what's at `source` (a folder or a file) appears at `path` too; with `recursive`,
/// so does everything mounted inside it. (Only in a sandbox: that's what they're for here.)
pub fn bind(source: &str, path: &str, recursive: bool) -> Result<(), Errno> {
    let node = lookup(source, true)?;
    let target = lookup(path, true)?;
    if node.is_dir() != target.is_dir() {
        return Err(if node.is_dir() { ENOTDIR } else { EISDIR });
    }
    let source = normalize("/", source);
    let path = normalize("/", path);
    change_mounts(|m| {
        let inside: Vec<(String, Mount)> = if recursive {
            let prefix = if source == "/" { String::from("/") } else { source.clone() + "/" };
            m.iter().filter(|(k, _)| k.starts_with(&prefix) && **k != source).map(|(k, v)| (k.clone(), v.clone())).collect()
        } else {
            Vec::new()
        };
        let source_name = m.get(&source).map_or_else(|| source.clone(), |s| s.source.clone());
        m.insert(path.clone(), Mount { node, source: source_name, fstype: "bind" });
        for (k, v) in inside {
            let rest = if source == "/" { &k[..] } else { &k[source.len()..] };
            let at = if path == "/" { rest.to_string() } else { path.clone() + rest };
            m.insert(at, v);
        }
    });
    Ok(())
}

/// pivot_root(2), in a sandbox: `new_root` (a mount point) becomes `/`, and the old root goes to
/// `put_old`, which is inside it. With put_old the same as new_root, the old root would sit on top
/// of the new one until unmounted; it's left out, and the unmount that follows is let through.
pub fn pivot_root(new_root: &str, put_old: &str) -> Result<(), Errno> {
    if !in_mount_namespace() {
        return Err(EPERM); // the system's own root stays put
    }
    let new_root = normalize("/", new_root);
    let put_old = normalize("/", put_old);
    if !lookup(&new_root, true)?.is_dir() || !lookup(&put_old, true)?.is_dir() {
        return Err(ENOTDIR);
    }
    let under = |k: &str, top: &str| top == "/" || k == top || k.starts_with(&(String::from(top) + "/"));
    if !under(&put_old, &new_root) || new_root == "/" {
        return Err(EINVAL);
    }
    let table = current_mounts();
    let mut current = table.table.lock();
    if !current.contains_key(&new_root) {
        return Err(EINVAL); // as on Linux: it has to be a mount point
    }
    let strip = |k: &str, top: &str| -> String { if k == top { String::from("/") } else { String::from(&k[top.len()..]) } };
    let mut next: BTreeMap<String, Mount> = BTreeMap::new();
    for (k, m) in current.iter() {
        if is_detached(k) {
            next.insert(k.clone(), m.clone());
        } else if under(k, &new_root) {
            next.insert(strip(k, &new_root), m.clone());
        }
    }
    if put_old == new_root {
        table.old_root_on_top.store(true, Ordering::Relaxed);
    } else {
        let old_at = strip(&put_old, &new_root);
        let old_root = current.get("/").map_or_else(|| Mount { node: root().clone(), source: String::from("rootfs"), fstype: "rootfs" }, |m| m.clone());
        next.insert(old_at.clone(), old_root);
        for (k, m) in current.iter() {
            if k != "/" && !under(k, &new_root) && !is_detached(k) {
                next.insert(old_at.clone() + k, m.clone());
            }
        }
    }
    *current = Arc::new(next);
    drop(current);
    // What its processes have open, and where they are, moves with it: a path inside the new root
    // loses that part, one outside it is now under put_old (or, with put_old the same, is the old
    // root's, which stays at its old path until it's unmounted).
    let old_at = if put_old == new_root { None } else { Some(strip(&put_old, &new_root)) };
    let moved = |path: &str| -> String {
        if !path.starts_with('/') || is_detached(path) {
            return String::from(path); // a pipe or socket, not a path; or somewhere detached
        }
        if under(path, &new_root) {
            strip(path, &new_root)
        } else {
            match &old_at {
                Some(at) if path == "/" => at.clone(),
                Some(at) => at.clone() + path,
                None => String::from(path),
            }
        }
    };
    // (A root or working directory that was the old root becomes the new one, as on Linux.)
    move_paths(&table, |path, is_place| if is_place && path == "/" { String::from("/") } else { moved(path) });
    Ok(())
}

/// Changes the paths the processes using `table` have open, and their working and root
/// directories (`is_place`), with `moved`.
fn move_paths(table: &Arc<MountTable>, mut moved: impl FnMut(&str, bool) -> String) {
    let mut seen: Vec<*const ()> = Vec::new();
    for p in crate::proc::all() {
        if !p.sandbox.mounts.as_ref().is_some_and(|t| Arc::ptr_eq(t, table)) {
            continue;
        }
        let files = p.files();
        let key = files as *const _ as *const ();
        if seen.contains(&key) {
            continue; // threads share one
        }
        seen.push(key);
        files.cwd = moved(&files.cwd, true);
        files.root = moved(&files.root, true);
        for (_, file) in files.fds.iter() {
            file.set_path(moved(&file.path(), false));
        }
    }
}

/// Is this where a detached mount is kept (see `unmount_with`)? No path a program gives can be.
pub fn is_detached(path: &str) -> bool {
    path.starts_with("/\0")
}

static DETACHED: AtomicU64 = AtomicU64::new(1);

/// umount2(2): takes away what's mounted at `path` (but never `/` or what stays in memory). With
/// `detach` (MNT_DETACH), everything mounted inside it goes too.
///
/// In a sandbox, what's detached stays usable through what was open in it, as on Linux
/// (bubblewrap keeps /proc open across unmounting the old root): if anything is, the mounts move
/// to a name no path can spell ("/\0detached-N"), and what was open moves with them.
pub fn unmount_with(path: &str, detach: bool) -> Result<(), Errno> {
    if in_mount_namespace() {
        let table = current_mounts();
        if path == "/" && table.old_root_on_top.swap(false, Ordering::Relaxed) {
            return Ok(()); // the old root, after pivot_root(".", "."): already gone
        }
        let prefix = String::from(path) + "/";
        let gone: Vec<(String, Mount)> = change_mounts(|mounts| {
            if path == "/" || !mounts.contains_key(path) {
                return Err(EINVAL);
            }
            let mut gone = alloc::vec![(String::from(path), mounts.remove(path).unwrap())];
            if detach {
                let inside: Vec<String> = mounts.keys().filter(|k| k.starts_with(&prefix)).cloned().collect();
                for k in inside {
                    let m = mounts.remove(&k).unwrap();
                    gone.push((k, m));
                }
            }
            Ok(gone)
        })?;
        if !detach {
            return Ok(());
        }
        let inside = |p: &str| p == path || p.starts_with(&prefix);
        let mut in_use = false;
        move_paths(&table, |p, _| {
            in_use |= inside(p);
            String::from(p)
        });
        if in_use {
            let hidden = alloc::format!("/\0detached-{}", DETACHED.fetch_add(1, Ordering::Relaxed));
            let rename = |p: &str| hidden.clone() + &p[path.len()..];
            change_mounts(|mounts| {
                for (k, m) in gone {
                    mounts.insert(rename(&k), m);
                }
            });
            move_paths(&table, |p, _| if inside(p) { rename(p) } else { String::from(p) });
        }
        return Ok(());
    }
    unmount(path)
}

/// umount2(2): takes away what's mounted at `path` (but never `/` or what stays in memory).
pub fn unmount(path: &str) -> Result<(), Errno> {
    change_mounts(|mounts| {
        let protected = path == "/" || (mounts.contains_key("/") && MEMORY_MOUNTS.iter().any(|(p, _)| *p == path));
        match mounts.get(path) {
            None => Err(EINVAL),
            Some(_) if protected => Err(EBUSY),
            Some(mount) => {
                if let Kind::Ext2(fs, _) = &mount.node.kind {
                    fs.leave();
                }
                mounts.remove(path);
                Ok(())
            }
        }
    })
}

/// Before restarting or switching off: the disks are left in order, so the next start needn't
/// check them.
pub fn leave_disks() {
    let system = system_mounts().table.lock().clone();
    for mount in system.values() {
        if let Kind::Ext2(fs, _) = &mount.node.kind {
            fs.leave();
        }
    }
}

/// Makes /dev/vda, /dev/vdb... for the disks found (root's to read and write).
pub fn install_disk_devices() {
    for disk in 0..crate::drivers::virtio_blk::count() {
        let node = Node::new(Kind::Device(Device::Disk(disk as u32)), 0o660);
        install(&alloc::format!("/dev/{}", crate::drivers::virtio_blk::name(disk)), node);
    }
}

/// Puts a read-only file whose contents stay in memory (what the bootloader loaded) at `path`.
pub fn install_static(path: &str, data: &'static [u8]) {
    install(path, Node::new(Kind::Static(data), 0o444));
}

pub fn init_devices() {
    for (name, device, mode) in [
        ("console", Device::Console, 0o620),
        ("tty", Device::Tty, 0o666),
        ("tty0", Device::Console, 0o620),
        ("ptmx", Device::Ptmx, 0o666),
        ("null", Device::Null, 0o666),
        ("zero", Device::Zero, 0o666),
        ("full", Device::Full, 0o666),
        ("random", Device::Random, 0o666),
        ("urandom", Device::Random, 0o666),
        ("window", Device::Window, 0o666),
        ("clipboard", Device::Clipboard, 0o666),
        ("dsp", Device::Dsp, 0o666),
        ("mixer", Device::Mixer, 0o666),
    ] {
        install(&alloc::format!("/dev/{name}"), Node::new(Kind::Device(device), mode));
    }
    mkdir_p("/dev/pts");
    // Shared memory by name (shm_open): files in memory pages, anyone's to make, as /tmp.
    *mkdir_p("/dev/shm").mode.lock() = 0o1777;
    install("/dev/stdin", Node::new(Kind::Symlink("/proc/self/fd/0".into()), 0o777));
    install("/dev/stdout", Node::new(Kind::Symlink("/proc/self/fd/1".into()), 0o777));
    install("/dev/stderr", Node::new(Kind::Symlink("/proc/self/fd/2".into()), 0o777));
    *mkdir_p("/tmp").mode.lock() = 0o1777;
    mkdir_p("/proc");
}
