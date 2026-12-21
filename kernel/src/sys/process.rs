//! Process system calls: clone/fork, execve, wait4, kill, signals, process groups.

use super::SysResult;
use super::errno::*;
use crate::arch::idt::TrapFrame;
use crate::mm::user;
use crate::proc::{self, SigAction};

/// Changing who we are. Only root may become somebody else; anyone may go back to their real id
/// (which is how a set-user-id program drops the privilege it was given).
pub fn set_uid(uid: u32) -> SysResult {
    let p = proc::current();
    if !p.creds.is_root() && uid != p.creds.uid {
        return Err(EPERM);
    }
    set_all(proc::Credentials { uid, euid: uid, ..p.creds });
    Ok(0)
}

pub fn set_gid(gid: u32) -> SysResult {
    let p = proc::current();
    if !p.creds.is_root() && gid != p.creds.gid {
        return Err(EPERM);
    }
    set_all(proc::Credentials { gid, egid: gid, ..p.creds });
    Ok(0)
}

/// setreuid and setresuid: -1 (as an unsigned number) means "leave this one alone".
pub fn set_reuid(real: u32, effective: u32) -> SysResult {
    let p = proc::current();
    let mut creds = p.creds;
    if real != u32::MAX {
        creds.uid = real;
    }
    if effective != u32::MAX {
        creds.euid = effective;
    }
    if !p.creds.is_root() && (creds.uid != p.creds.uid || (creds.euid != p.creds.uid && creds.euid != p.creds.euid)) {
        return Err(EPERM);
    }
    set_all(creds);
    Ok(0)
}

pub fn set_regid(real: u32, effective: u32) -> SysResult {
    let p = proc::current();
    let mut creds = p.creds;
    if real != u32::MAX {
        creds.gid = real;
    }
    if effective != u32::MAX {
        creds.egid = effective;
    }
    if !p.creds.is_root() && (creds.gid != p.creds.gid || (creds.egid != p.creds.gid && creds.egid != p.creds.egid)) {
        return Err(EPERM);
    }
    set_all(creds);
    Ok(0)
}

/// getresuid and getresgid: the real, effective and saved ids (we keep no separate saved one).
pub fn get_res(n: u64, real: u64, effective: u64, saved: u64) -> SysResult {
    let p = proc::current();
    let (r, e) = if n == 118 { (p.creds.uid, p.creds.euid) } else { (p.creds.gid, p.creds.egid) };
    for (at, value) in [(real, r), (effective, e), (saved, e)] {
        user::write_struct(p.space(), at, &value)?;
    }
    Ok(0)
}

/// Credentials belong to the whole process, so every thread of it moves together.
fn set_all(creds: proc::Credentials) {
    let tgid = proc::current().tgid;
    for t in proc::threads(tgid) {
        t.creds = creds;
    }
}

pub fn clone(frame: &TrapFrame, flags: u64, new_sp: u64, parent_tid: u64, child_tid: u64, tls: u64) -> SysResult {
    Ok(proc::fork(frame, flags, new_sp, parent_tid, child_tid, tls)? as u64)
}

pub fn execve(frame: &mut TrapFrame, dirfd: i32, path_ptr: u64, argv: u64, envp: u64) -> SysResult {
    let path = super::fs::resolve(dirfd, path_ptr)?;
    let p = proc::current();
    let args = user::read_cstr_array(p.space(), argv)?;
    let env = user::read_cstr_array(p.space(), envp)?;
    proc::exec(frame, &path, &args, &env)?;
    proc::ptrace::after_exec(proc::current().pid);
    Ok(0)
}

pub fn wait4(pid: i64, status_ptr: u64, options: u32) -> SysResult {
    const WNOHANG: u32 = 1;
    const WUNTRACED: u32 = 2;
    const WCONTINUED: u32 = 8;
    let want = proc::WaitFor {
        exited: true,
        stopped: options & WUNTRACED != 0,
        continued: options & WCONTINUED != 0,
        nohang: options & WNOHANG != 0,
        keep: false,
    };
    match proc::wait(pid, want)? {
        Some((pid, status, _)) => {
            if status_ptr != 0 {
                user::write_struct(proc::current().space(), status_ptr, &status)?;
            }
            Ok(pid as u64)
        }
        None => Ok(0),
    }
}

/// waitid: wait4 with the answer as a siginfo (who, how it ended), and a choice of whom: any
/// child, one by pid, a group, or the process a pidfd stands for. WNOWAIT leaves it waitable.
pub fn waitid(idtype: u32, id: u64, info_at: u64, options: u32) -> SysResult {
    const P_ALL: u32 = 0;
    const P_PID: u32 = 1;
    const P_PGID: u32 = 2;
    const P_PIDFD: u32 = 3;
    const WNOHANG: u32 = 1;
    const WSTOPPED: u32 = 2;
    const WEXITED: u32 = 4;
    const WCONTINUED: u32 = 8;
    const WNOWAIT: u32 = 0x0100_0000;
    if options & (WEXITED | WSTOPPED | WCONTINUED) == 0 {
        return Err(EINVAL);
    }
    let target = match idtype {
        P_ALL => -1,
        P_PID => id as u32 as i64,
        P_PGID if id == 0 => 0,
        P_PGID => -(id as u32 as i64),
        P_PIDFD => super::pidfd::pid_of(id as i32)? as i64,
        _ => return Err(EINVAL),
    };
    let want = proc::WaitFor {
        exited: options & WEXITED != 0,
        stopped: options & WSTOPPED != 0,
        continued: options & WCONTINUED != 0,
        nohang: options & WNOHANG != 0,
        keep: options & WNOWAIT != 0,
    };
    let found = proc::wait(target, want)?;
    if info_at != 0 {
        // Nothing yet (WNOHANG): a zeroed siginfo, as Linux leaves it.
        let info = match found {
            Some((pid, status, uid)) => proc::signal::Info::child_ended(pid, uid, status).siginfo(proc::signal::SIGCHLD),
            None => [0u8; 128],
        };
        user::write(proc::current().space(), info_at, &info)?;
    }
    Ok(0)
}

/// personality: always Linux's own, but the flags a program sets (debuggers ask for no address
/// randomisation, which there isn't here anyway) are kept and read back. 0xffffffff only asks.
pub fn personality(persona: u32) -> SysResult {
    let p = proc::current();
    let old = p.personality;
    if persona != u32::MAX {
        for t in proc::threads(p.tgid) {
            t.personality = persona;
        }
    }
    Ok(old as u64)
}

pub fn kill(pid: i64, sig: usize) -> SysResult {
    if sig > 64 {
        return Err(EINVAL);
    }
    let me = proc::current();
    let info = proc::signal::Info::from_caller(proc::signal::SI_USER);
    if pid > 0 {
        let target = proc::get(pid as u32).ok_or(ESRCH)?;
        if !may_signal(target, sig) {
            return Err(EPERM);
        }
        proc::signal_process_info(pid as u32, sig, info)?;
        return Ok(0);
    }
    // A group, or (-1) everyone but init and the caller: those of them it may signal.
    let group = if pid == 0 { me.pgid } else { pid.unsigned_abs() as u32 };
    let chosen: alloc::vec::Vec<(u32, bool)> = proc::processes()
        .filter(|t| if pid == -1 { t.tgid != 1 && t.tgid != me.tgid } else { t.pgid == group })
        .map(|t| (t.tgid, may_signal(t, sig)))
        .collect();
    if chosen.is_empty() {
        return Err(ESRCH);
    }
    if !chosen.iter().any(|c| c.1) {
        return Err(EPERM);
    }
    for (tgid, _) in chosen.into_iter().filter(|c| c.1) {
        let _ = proc::signal_process_info(tgid, sig, info);
    }
    Ok(0)
}

/// Whether the caller may send `sig` to `target`, by Linux's rule: root may, and so may whoever
/// the program runs as; and SIGCONT may go anywhere in one's own session (a shell's `fg`).
fn may_signal(target: &proc::Process, sig: usize) -> bool {
    const SIGCONT: usize = 18;
    let me = proc::current();
    let (a, b) = (&me.creds, &target.creds);
    a.is_root() || a.uid == b.uid || a.euid == b.uid || (sig == SIGCONT && me.sid == target.sid)
}

/// prctl: PR_SET_CHILD_SUBREAPER (the login screen adopts what a session leaves behind, so it
/// can end it when the user logs out) and PR_GET_CHILD_SUBREAPER. The rest (PR_SET_NAME and so
/// on) is accepted and ignored.
pub fn prctl(option: u32, arg: u64, arg3: u64) -> SysResult {
    const PR_SET_PDEATHSIG: u32 = 1;
    const PR_GET_DUMPABLE: u32 = 3;
    const PR_GET_KEEPCAPS: u32 = 7;
    const PR_GET_SECCOMP: u32 = 21;
    const PR_SET_SECCOMP: u32 = 22;
    const PR_CAPBSET_READ: u32 = 23;
    const PR_SET_NO_NEW_PRIVS: u32 = 38;
    const PR_GET_NO_NEW_PRIVS: u32 = 39;
    let p = proc::current();
    match option {
        36 => proc::get(p.tgid).ok_or(ESRCH)?.subreaper = arg != 0,
        37 => user::write_struct(p.space(), arg, &(proc::get(p.tgid).is_some_and(|l| l.subreaper) as u32))?,
        // (Signals on the parent's death aren't sent yet; saying yes lets sandboxes start.)
        PR_SET_PDEATHSIG => {
            if arg > 64 {
                return Err(EINVAL);
            }
        }
        PR_GET_DUMPABLE => return Ok(1),
        PR_GET_KEEPCAPS => return Ok(0),
        PR_SET_NO_NEW_PRIVS => {
            if arg != 1 {
                return Err(EINVAL);
            }
            p.sandbox.no_new_privs = true;
        }
        PR_GET_NO_NEW_PRIVS => return Ok(p.sandbox.no_new_privs as u64),
        PR_GET_SECCOMP => return Ok(if p.sandbox.seccomp.is_some() { 2 } else { 0 }),
        PR_SET_SECCOMP => {
            const SECCOMP_MODE_FILTER: u64 = 2;
            if arg != SECCOMP_MODE_FILTER {
                return Err(EINVAL); // strict mode (1) isn't kept
            }
            return add_seccomp_filter(arg3);
        }
        // Each capability is in the bounding set for root, as on Linux at the start.
        PR_CAPBSET_READ => return if arg <= 40 { Ok(1) } else { Err(EINVAL) },
        _ => {}
    }
    Ok(0)
}

/// unshare(2): this process takes on new namespaces (a mount table of its own, and so on: see
/// `proc::Sandbox::unshare`). Sharing flags for what it already has alone are accepted.
pub fn unshare(flags: u64) -> SysResult {
    let p = proc::current();
    let creds = p.creds;
    p.sandbox.unshare(&creds, flags)?;
    Ok(0)
}

/// Sets a seccomp filter (`struct sock_fprog` at `prog`): root may, and anyone once
/// PR_SET_NO_NEW_PRIVS is on (so a filter can't fool a set-user-id program).
fn add_seccomp_filter(prog: u64) -> SysResult {
    let p = proc::current();
    if !p.sandbox.no_new_privs && !p.creds.is_root() {
        return Err(EACCES);
    }
    let [len, _, at]: [u64; 3] = {
        let raw: [u8; 16] = user::read_struct(p.space(), prog)?;
        [u16::from_le_bytes([raw[0], raw[1]]) as u64, 0, u64::from_le_bytes(raw[8..16].try_into().unwrap())]
    };
    let mut bytes = alloc::vec![0u8; len as usize * 8];
    user::read(p.space(), at, &mut bytes)?;
    let insns = bytes
        .chunks_exact(8)
        .map(|b| proc::seccomp::Insn { code: u16::from_le_bytes([b[0], b[1]]), jt: b[2], jf: b[3], k: u32::from_le_bytes([b[4], b[5], b[6], b[7]]) })
        .collect();
    let filters = proc::seccomp::Filters::add(insns, p.sandbox.seccomp.take())?;
    // Every thread of the process gets it (as with SECCOMP_FILTER_FLAG_TSYNC; bubblewrap has one).
    for t in proc::threads(p.tgid) {
        t.sandbox.seccomp = Some(filters.clone());
    }
    Ok(0)
}

/// seccomp(2): SET_MODE_FILTER (as prctl's), GET_ACTION_AVAIL (which answers a filter may give).
pub fn seccomp(op: u32, flags: u32, args: u64) -> SysResult {
    const SET_MODE_STRICT: u32 = 0;
    const SET_MODE_FILTER: u32 = 1;
    const GET_ACTION_AVAIL: u32 = 2;
    const GET_NOTIF_SIZES: u32 = 3;
    const FLAG_TSYNC: u32 = 1;
    const FLAG_LOG: u32 = 2;
    const FLAG_SPEC_ALLOW: u32 = 4;
    match op {
        SET_MODE_FILTER => {
            if flags & !(FLAG_TSYNC | FLAG_LOG | FLAG_SPEC_ALLOW) != 0 {
                return Err(EINVAL);
            }
            add_seccomp_filter(args)
        }
        GET_ACTION_AVAIL => {
            let action: u32 = user::read_struct(proc::current().space(), args)?;
            use proc::seccomp::*;
            match action {
                RET_KILL_PROCESS | RET_KILL_THREAD | RET_TRAP | RET_ERRNO | RET_LOG | RET_ALLOW => Ok(0),
                _ => Err(EOPNOTSUPP),
            }
        }
        SET_MODE_STRICT | GET_NOTIF_SIZES => Err(EINVAL),
        _ => Err(EINVAL),
    }
}

/// tkill / tgkill: a signal for one thread.
pub fn tkill(tid: u32, sig: usize) -> SysResult {
    if sig > 64 {
        return Err(EINVAL);
    }
    let info = proc::signal::Info::from_caller(proc::signal::SI_TKILL);
    let target = proc::get(tid).ok_or(ESRCH)?;
    if !may_signal(target, sig) {
        return Err(EPERM);
    }
    proc::signal::send_info(target, sig, info);
    Ok(0)
}

pub fn rt_sigaction(sig: usize, act: u64, old: u64) -> SysResult {
    if sig == 0 || sig > 64 {
        return Err(EINVAL);
    }
    let p = proc::current();
    if old != 0 {
        user::write_struct(p.space(), old, &p.handlers()[sig])?;
    }
    if act != 0 {
        if sig == proc::SIGKILL || sig == proc::SIGSTOP {
            return Err(EINVAL);
        }
        let action: SigAction = user::read_struct(p.space(), act)?;
        p.handlers()[sig] = action;
    }
    Ok(0)
}

pub fn rt_sigprocmask(how: u32, set: u64, old: u64) -> SysResult {
    let p = proc::current();
    if old != 0 {
        user::write_struct(p.space(), old, &p.sigmask)?;
    }
    if set != 0 {
        let mask = user::read_u64(p.space(), set)?;
        p.sigmask = match how {
            0 => p.sigmask | mask,
            1 => p.sigmask & !mask,
            2 => mask,
            _ => return Err(EINVAL),
        };
    }
    Ok(0)
}

pub fn rt_sigpending(out: u64) -> SysResult {
    let p = proc::current();
    user::write_struct(p.space(), out, &(p.pending & p.sigmask))?;
    Ok(0)
}

pub fn sched_yield() -> SysResult {
    proc::yield_now();
    Ok(0)
}

pub fn umask(mask: u32) -> SysResult {
    let p = proc::current();
    let old = p.files().umask;
    p.files().umask = mask & 0o777;
    Ok(old as u64)
}

// Process groups and sessions belong to the whole process, so every thread is updated.

pub fn setpgid(pid: u32, pgid: u32) -> SysResult {
    let pid = if pid == 0 { proc::current().tgid } else { pid };
    proc::get(pid).ok_or(ESRCH)?;
    let pgid = if pgid == 0 { pid } else { pgid };
    for t in proc::threads(pid) {
        t.pgid = pgid;
    }
    Ok(0)
}

pub fn getpgid(pid: u32) -> SysResult {
    let pid = if pid == 0 { proc::current().tgid } else { pid };
    Ok(proc::get(pid).ok_or(ESRCH)?.pgid as u64)
}

pub fn getsid(pid: u32) -> SysResult {
    let pid = if pid == 0 { proc::current().tgid } else { pid };
    Ok(proc::get(pid).ok_or(ESRCH)?.sid as u64)
}

/// A new session, led by the caller, with no controlling terminal yet.
pub fn setsid() -> SysResult {
    let tgid = proc::current().tgid;
    for t in proc::threads(tgid) {
        t.sid = tgid;
        t.pgid = tgid;
        t.ctty = None;
    }
    Ok(tgid as u64)
}


pub fn arch_prctl(code: u32, addr: u64) -> SysResult {
    const ARCH_SET_GS: u32 = 0x1001;
    const ARCH_SET_FS: u32 = 0x1002;
    const ARCH_GET_FS: u32 = 0x1003;
    const ARCH_GET_GS: u32 = 0x1004;
    let p = proc::current();
    match code {
        ARCH_SET_FS => {
            p.fs_base = addr;
            unsafe { crate::arch::cpu::wrmsr(crate::arch::cpu::MSR_FS_BASE, addr) };
            Ok(0)
        }
        ARCH_GET_FS => {
            user::write_struct(p.space(), addr, &p.fs_base)?;
            Ok(0)
        }
        ARCH_SET_GS => {
            if addr >= crate::mm::paging::USER_END {
                return Err(EPERM);
            }
            p.gs_base = addr;
            // In the kernel the program's GS base waits in KERNEL_GS_BASE (swapped back on return).
            unsafe { crate::arch::cpu::wrmsr(crate::arch::cpu::MSR_KERNEL_GS_BASE, addr) };
            Ok(0)
        }
        ARCH_GET_GS => {
            user::write_struct(p.space(), addr, &p.gs_base)?;
            Ok(0)
        }
        _ => Err(EINVAL),
    }
}
