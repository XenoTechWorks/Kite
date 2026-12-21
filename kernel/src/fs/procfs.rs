//! /proc: files whose contents are made up when they're opened, describing the system and every
//! process in the formats Linux uses (programs like fastfetch, ps and top parse them).

use super::{Kind, Node};
use crate::proc::{self, State};
use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::sync::Arc;
use alloc::vec::Vec;
use spin::Mutex;

fn file(text: impl Into<Vec<u8>>) -> Arc<Node> {
    Node::file(text.into(), 0o444)
}

fn link(target: impl Into<String>) -> Arc<Node> {
    Node::new(Kind::Symlink(target.into()), 0o777)
}

/// A link to a file, by its path as the process looking sees it (inside its chroot).
fn path_link(path: &str) -> Arc<Node> {
    let root = super::current_root();
    link(super::unrooted(&root, path).unwrap_or_else(|| String::from(path)))
}

fn dir(entries: Vec<(String, Arc<Node>)>) -> Arc<Node> {
    let node = Node::new(Kind::Dir(Mutex::new(BTreeMap::new())), 0o555);
    if let Kind::Dir(map) = &node.kind {
        map.lock().extend(entries);
    }
    node
}

fn meminfo() -> String {
    let (free, total) = crate::mm::frame::stats();
    let (free, total) = (free * 4, total * 4);
    let mut s = String::new();
    for (name, kb) in [
        ("MemTotal", total),
        ("MemFree", free),
        ("MemAvailable", free),
        ("Buffers", 0),
        ("Cached", 0),
        ("SwapCached", 0),
        ("Active", total - free),
        ("Inactive", 0),
        ("SwapTotal", 0),
        ("SwapFree", 0),
        ("Shmem", 0),
        ("SReclaimable", 0),
    ] {
        s += &format!("{:<16}{:>8} kB\n", format!("{name}:"), kb);
    }
    s
}

fn cpuinfo() -> String {
    let cpu = crate::arch::cpuid::info();
    let mhz = crate::arch::cpuid::tsc_mhz();
    let n = crate::arch::smp::count();
    let mut s = String::new();
    for i in 0..n {
        s += &format!(
            "processor\t: {i}\nvendor_id\t: {}\ncpu family\t: {}\nmodel\t\t: {}\nmodel name\t: {}\nstepping\t: {}\n\
             cpu MHz\t\t: {mhz}.000\nphysical id\t: 0\nsiblings\t: {n}\ncore id\t\t: {i}\ncpu cores\t: {n}\n\
             apicid\t\t: {i}\nflags\t\t: {}\nbogomips\t: {}.00\naddress sizes\t: 48 bits physical, 48 bits virtual\n\n",
            cpu.vendor,
            cpu.family,
            cpu.model,
            cpu.brand,
            cpu.stepping,
            cpu.flags.join(" "),
            mhz * 2,
        );
    }
    s
}

fn uptime() -> String {
    let (secs, nanos) = crate::time::monotonic();
    format!("{secs}.{:02} {secs}.{:02}\n", nanos / 10_000_000, nanos / 10_000_000)
}

fn stat() -> String {
    let ticks = crate::arch::irq::ticks();
    let boot = crate::time::realtime().0 - crate::time::monotonic().0;
    let count = proc::all().count();
    let n = crate::arch::smp::count() as u64;
    let _ = ticks;
    use core::sync::atomic::Ordering::Relaxed;
    let (user, system, idle) = (proc::CPU_USER.load(Relaxed), proc::CPU_SYSTEM.load(Relaxed), proc::CPU_IDLE.load(Relaxed));
    let mut cpus = format!("cpu  {user} 0 {system} {idle} 0 0 0 0 0 0\n");
    // Each CPU's share (counted all together).
    for i in 0..n {
        cpus += &format!("cpu{i} {} 0 {} {} 0 0 0 0 0 0\n", user / n, system / n, idle / n);
    }
    format!("{cpus}intr 0\nctxt 0\nbtime {boot}\nprocesses {count}\nprocs_running 1\nprocs_blocked 0\n")
}

/// What's mounted, as (source, path, file system type): `/` first, then /proc, then the rest by
/// path (a folder before what's in it).
fn mount_list(table: &BTreeMap<String, super::Mount>) -> Vec<(String, String, &'static str)> {
    let mut list = alloc::vec![match table.get("/") {
        Some(m) => (m.source.clone(), String::from("/"), m.fstype),
        None => (String::from("rootfs"), String::from("/"), "tmpfs"),
    }];
    if !table.values().any(|m| m.fstype == "proc") {
        list.push((String::from("proc"), String::from("/proc"), "proc"));
    }
    if !table.contains_key("/") {
        // The in-memory root holds these itself.
        list.push((String::from("sysfs"), String::from("/sys"), "sysfs"));
        list.push((String::from("devtmpfs"), String::from("/dev"), "devtmpfs"));
    }
    for (path, m) in table.iter().filter(|(path, _)| *path != "/" && !super::is_detached(path)) {
        list.push((m.source.clone(), path.clone(), m.fstype));
    }
    list
}

fn mount_options(fstype: &str) -> &'static str {
    match fstype {
        "ext2" => "rw,relatime",
        "proc" | "sysfs" => "rw,nosuid,nodev,noexec",
        _ => "rw",
    }
}

/// Spaces and the like in a path, as the kernel writes them in mount lists ("\040").
fn escape(path: &str) -> String {
    let mut out = String::new();
    for c in path.chars() {
        match c {
            ' ' | '\t' | '\n' | '\\' => out += &format!("\\{:03o}", c as u32),
            c => out.push(c),
        }
    }
    out
}

/// /proc/mounts.
fn mounts(table: &BTreeMap<String, super::Mount>) -> String {
    let mut s = String::new();
    for (source, path, fstype) in mount_list(table) {
        s += &format!("{} {} {fstype} {} 0 0\n", escape(&source), escape(&path), mount_options(fstype));
    }
    s
}

/// /proc/<pid>/mountinfo: each mount with a number, the number of the one it's inside, and more
/// (what bubblewrap reads to find the mounts inside one it makes read-only).
fn mountinfo(table: &BTreeMap<String, super::Mount>) -> String {
    let list = mount_list(table);
    let inside = |path: &str, top: &str| top == "/" || path.starts_with(&(String::from(top) + "/"));
    let mut s = String::new();
    for (i, (source, path, fstype)) in list.iter().enumerate() {
        let parent = list
            .iter()
            .enumerate()
            .filter(|(j, (_, top, _))| *j != i && path != "/" && inside(path, top))
            .max_by_key(|(_, (_, top, _))| top.len())
            .map_or(1, |(j, _)| 21 + j);
        s += &format!(
            "{} {parent} 0:{} / {} {} - {fstype} {} {}\n",
            21 + i,
            30 + i,
            escape(path),
            mount_options(fstype),
            escape(source),
            mount_options(fstype)
        );
    }
    s
}

/// The state as /proc/<pid>/status spells it out (debuggers compare these words).
fn state_name(state: State) -> &'static str {
    match state {
        State::Runnable => "R (running)",
        State::Sleeping => "S (sleeping)",
        State::Zombie(_) | State::Lingering => "Z (zombie)",
        State::Dead => "X (dead)",
        State::Stopped => "T (stopped)",
        State::Traced => "t (tracing stop)",
    }
}

fn state_letter(state: State) -> char {
    match state {
        State::Runnable => 'R',
        State::Sleeping => 'S',
        State::Zombie(_) | State::Lingering => 'Z',
        State::Dead => 'X',
        State::Stopped => 'T',
        State::Traced => 't',
    }
}

/// /proc/<pid>: a process; and inside it, task/<tid> for each of its threads, which looks the same
/// (without task/ of its own).
fn process_dir(p: &proc::Process) -> Arc<Node> {
    let tasks: Vec<(String, Arc<Node>)> = proc::threads(p.tgid).map(|t| (t.pid.to_string(), thread_dir(t))).collect();
    let me = thread_dir(p);
    if let Kind::Dir(entries) = &me.kind {
        entries.lock().insert(String::from("task"), dir(tasks));
    }
    me
}

fn thread_dir(p: &proc::Process) -> Arc<Node> {
    let state = state_letter(p.state);
    // The controlling terminal's device number (/dev/console is 5,1; /dev/pts/N is 136,N), and
    // its foreground process group.
    let (tty, tpgid) = match &p.ctty {
        Some(t) if t.is_console() => (0x501, t.foreground() as i64),
        Some(t) => (crate::sys::fs::makedev(136, crate::pty::index(t) as u64), t.foreground() as i64),
        None => (0, -1),
    };
    let stat = format!(
        "{} ({}) {state} {} {} {} {tty} {} 0 0 0 0 0 {} {} 0 0 20 0 1 0 {} 0 0\n",
        p.pid,
        p.name,
        p.ppid,
        p.pgid,
        p.sid,
        tpgid,
        p.utime,
        p.stime,
        p.start_ticks,
    );
    let c = &p.creds;
    let tracer = p.trace.as_ref().map_or(0, |t| t.tracer);
    let status = format!(
        "Name:\t{}\nState:\t{}\nTgid:\t{}\nPid:\t{}\nPPid:\t{}\nTracerPid:\t{tracer}\nUid:\t{}\t{}\t{}\t{}\nGid:\t{}\t{}\t{}\t{}\nThreads:\t{}\n",
        p.name,
        state_name(p.state),
        p.tgid,
        p.pid,
        p.ppid,
        c.uid,
        c.euid,
        c.euid,
        c.euid,
        c.gid,
        c.egid,
        c.egid,
        c.egid,
        proc::threads(p.tgid).count(),
    );
    let fds = p
        .files().fds.iter()
        .map(|(n, file)| {
            let path = file.path();
            (n.to_string(), if path.starts_with('/') { path_link(&path) } else { link(path) })
        })
        .collect();
    dir(alloc::vec![
        ("stat".into(), file(stat)),
        ("status".into(), file(status)),
        ("comm".into(), file(format!("{}\n", p.name))),
        ("cmdline".into(), file(p.cmdline.clone())),
        ("environ".into(), file(Vec::new())),
        ("maps".into(), file(Vec::new())),
        ("auxv".into(), file(p.auxv.clone())),
        ("mem".into(), {
            // Its own user's, like the process (the kernel checks who may trace it, too).
            let mem = Node::new(Kind::ProcMem(p.pid), 0o600);
            let _ = mem.set_owner(p.creds.euid, p.creds.egid);
            mem
        }),
        ("mounts".into(), file(mounts(&super::mounts_of(p)))),
        ("mountinfo".into(), file(mountinfo(&super::mounts_of(p)))),
        ("exe".into(), path_link(&p.exe)),
        ("cwd".into(), path_link(&p.files().cwd)),
        ("root".into(), path_link(&p.files().root)),
        ("fd".into(), dir(fds)),
        // Its user namespace's id maps: each id is itself (Kite keeps no others), and a sandbox
        // may write its own (bubblewrap writes "uid uid 1"), which changes nothing.
        ("uid_map".into(), own_file(p, "         0          0 4294967295\n")),
        ("gid_map".into(), own_file(p, "         0          0 4294967295\n")),
        ("setgroups".into(), own_file(p, "allow\n")),
        ("ns".into(), namespaces(p)),
    ])
}

/// A file of the process's own user that it may write (and the write is forgotten).
fn own_file(p: &proc::Process, text: &str) -> Arc<Node> {
    let node = Node::file(text.into(), 0o644);
    let _ = node.set_owner(p.creds.euid, p.creds.egid);
    node
}

/// /proc/<pid>/ns: a link per namespace, named after it, as Linux has ("mnt:[4026531841]"). Two
/// processes in the same one have the same; a sandbox's mount namespace is its own.
fn namespaces(p: &proc::Process) -> Arc<Node> {
    const SYSTEM: u64 = 4026531835;
    let mnt = p.sandbox.mounts.as_ref().map_or(SYSTEM + 5, |t| SYSTEM + 0x1000 + (Arc::as_ptr(t) as u64 >> 4 & 0xff_ffff));
    let user = if p.sandbox.userns { SYSTEM + 0x2000 + p.tgid as u64 } else { SYSTEM + 2 };
    dir(["cgroup", "ipc", "mnt", "net", "pid", "pid_for_children", "time", "time_for_children", "user", "uts"]
        .iter()
        .enumerate()
        .map(|(i, name)| {
            let id = match *name {
                "mnt" => mnt,
                "user" => user,
                _ => SYSTEM + 10 + i as u64,
            };
            let kind = name.trim_end_matches("_for_children");
            (String::from(*name), link(format!("{kind}:[{id}]")))
        })
        .collect())
}

/// The whole /proc tree as it is right now.
/// A random (version 4) UUID, as Linux writes them.
fn uuid() -> String {
    let mut b = [0u8; 16];
    crate::sys::misc::fill_random(&mut b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
    format!("{}-{}-{}-{}-{}\n", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

/// This boot's id: a UUID made once (OSTree, so Flatpak, keeps it with what it caches).
fn boot_id() -> String {
    static ID: spin::Once<String> = spin::Once::new();
    ID.call_once(uuid).clone()
}

/// /proc, as a folder whose contents are made up each time they're looked at.
pub fn live() -> Arc<Node> {
    Node::new(Kind::ProcRoot, 0o555)
}

pub fn build() -> Arc<Node> {
    let mut entries: Vec<(String, Arc<Node>)> = alloc::vec![
        ("meminfo".into(), file(meminfo())),
        ("cpuinfo".into(), file(cpuinfo())),
        ("uptime".into(), file(uptime())),
        ("stat".into(), file(stat())),
        ("loadavg".into(), file(format!("0.00 0.00 0.00 1/{} 0\n", proc::all().count()))),
        ("version".into(), file(format!("Linux version 6.12.0-kite (Kite {}) #1\n", crate::VERSION))),
        ("mounts".into(), file(mounts(&super::mounts()))),
        ("swaps".into(), file("Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n")),
        ("filesystems".into(), file("nodev\ttmpfs\nnodev\tproc\nnodev\tsysfs\nnodev\tdevtmpfs\n")),
        ("cmdline".into(), file(format!("{}\n", crate::boot::cmdline()))),
        (
            "sys".into(),
            dir(alloc::vec![
                (
                    "kernel".into(),
                    dir(alloc::vec![
                        ("hostname".into(), file("kite\n")),
                        ("ostype".into(), file("Linux\n")),
                        ("osrelease".into(), file("6.12.0-kite\n")),
                        // The ids a sandbox's files show for owners it has no id for (nobody).
                        ("overflowuid".into(), file("65534\n")),
                        ("overflowgid".into(), file("65534\n")),
                        ("unprivileged_userns_clone".into(), file("1\n")),
                        (
                            "random".into(),
                            dir(alloc::vec![
                                ("boot_id".into(), file(boot_id())),
                                ("uuid".into(), file(uuid())),
                                ("entropy_avail".into(), file("256\n")),
                                ("poolsize".into(), file("256\n")),
                            ])
                        ),
                    ])
                ),
                ("user".into(), dir(alloc::vec![("max_user_namespaces".into(), file("15000\n")), ("max_mnt_namespaces".into(), file("15000\n"))])),
                (
                    "vm".into(),
                    dir(alloc::vec![("overcommit_memory".into(), file("0\n")), ("nr_hugepages".into(), file("0\n"))])
                ),
            ])
        ),
    ];
    if let Some(pid) = proc::current_pid() {
        entries.push(("self".into(), link(pid.to_string())));
        entries.push(("thread-self".into(), link(format!("{pid}/task/{pid}"))));
    }
    for p in proc::processes() {
        entries.push((p.pid.to_string(), process_dir(p)));
    }
    dir(entries)
}
