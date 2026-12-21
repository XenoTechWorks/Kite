//! seccomp: a process gives the kernel small programs (classic BPF, as libseccomp writes them) that
//! look at each system call it makes, its number and arguments, and say what happens: let it
//! through, fail it with an error, or end the process. Sandboxes (bubblewrap, for Flatpak) use it
//! to keep apps from system calls they've no need of. Filters are inherited by children and kept
//! across exec, and can only be added to, never taken away.

use crate::sys::errno::*;
use alloc::sync::Arc;
use alloc::vec::Vec;

/// One BPF instruction (`struct sock_filter`).
#[derive(Clone, Copy)]
#[repr(C)]
pub struct Insn {
    pub code: u16,
    pub jt: u8,
    pub jf: u8,
    pub k: u32,
}

/// A process's filters: the newest, and the ones before it.
pub struct Filters {
    prog: Vec<Insn>,
    older: Option<Arc<Filters>>,
}

/// What a filter decides (its return value's top 16 bits; the low 16 are the action's data).
pub const RET_KILL_PROCESS: u32 = 0x8000_0000;
pub const RET_KILL_THREAD: u32 = 0x0000_0000;
pub const RET_TRAP: u32 = 0x0003_0000;
pub const RET_ERRNO: u32 = 0x0005_0000;
pub const RET_USER_NOTIF: u32 = 0x7fc0_0000;
pub const RET_TRACE: u32 = 0x7ff0_0000;
pub const RET_LOG: u32 = 0x7ffc_0000;
pub const RET_ALLOW: u32 = 0x7fff_0000;
const ACTION: u32 = 0xffff_0000;

/// The system call as a filter sees it (`struct seccomp_data`).
pub struct Data {
    pub nr: u32,
    pub ip: u64,
    pub args: [u64; 6],
}

/// AUDIT_ARCH_X86_64: which kind of system call it is, so a filter can refuse others.
const ARCH_X86_64: u32 = 0xc000_003e;

/// The most instructions a filter may have, and the most in a process's filters altogether
/// (Linux's BPF_MAXINSNS and MAX_INSNS_PER_PATH).
const MAX_INSNS: usize = 4096;
const MAX_TOTAL: usize = 32768;

impl Filters {
    /// Checks a program and puts it in front of `older`. Programs must end, not jump backwards or
    /// out of themselves, and only use the instructions seccomp allows.
    pub fn add(prog: Vec<Insn>, older: Option<Arc<Filters>>) -> Result<Arc<Filters>, Errno> {
        if prog.is_empty() || prog.len() > MAX_INSNS {
            return Err(EINVAL);
        }
        let total = prog.len() + older.as_ref().map_or(0, |o| o.total());
        if total > MAX_TOTAL {
            return Err(ENOMEM);
        }
        for (i, insn) in prog.iter().enumerate() {
            let rest = prog.len() - i - 1;
            match insn.code & 0x07 {
                // Loads: words of the data, constants, scratch memory, the data's length.
                0x00 | 0x01 => match insn.code {
                    0x20 => {
                        if insn.k as usize % 4 != 0 || insn.k as usize + 4 > 64 {
                            return Err(EINVAL);
                        }
                    }
                    0x80 | 0x81 | 0x00 | 0x01 => {}
                    0x60 | 0x61 => {
                        if insn.k >= 16 {
                            return Err(EINVAL);
                        }
                    }
                    _ => return Err(EINVAL),
                },
                0x02 | 0x03 => {
                    if insn.code & !0x07 != 0 || insn.k >= 16 {
                        return Err(EINVAL);
                    }
                }
                0x04 => {
                    // Division by a constant zero would fail every time.
                    if matches!(insn.code, 0x34 | 0x94) && insn.k == 0 {
                        return Err(EINVAL);
                    }
                    if !matches!(insn.code & 0xf0, 0x00 | 0x10 | 0x20 | 0x30 | 0x40 | 0x50 | 0x60 | 0x70 | 0x80 | 0x90 | 0xa0) {
                        return Err(EINVAL);
                    }
                }
                0x05 => {
                    let ok = match insn.code & 0xf0 {
                        0x00 => (insn.k as usize) <= rest,
                        0x10 | 0x20 | 0x30 | 0x40 => (insn.jt as usize) <= rest && (insn.jf as usize) <= rest,
                        _ => false,
                    };
                    if !ok {
                        return Err(EINVAL);
                    }
                }
                0x06 => {}
                0x07 => {
                    if !matches!(insn.code, 0x07 | 0x87) {
                        return Err(EINVAL);
                    }
                }
                _ => return Err(EINVAL),
            }
        }
        if prog.last().is_none_or(|i| i.code & 0x07 != 0x06) {
            return Err(EINVAL); // has to end with a return
        }
        Ok(Arc::new(Filters { prog, older }))
    }

    fn total(&self) -> usize {
        self.prog.len() + self.older.as_ref().map_or(0, |o| o.total())
    }

    /// What all the filters together say about this call: the most severe of their answers.
    pub fn check(&self, data: &Data) -> u32 {
        let mut verdict = run(&self.prog, data);
        let mut next = self.older.as_deref();
        while let Some(f) = next {
            let v = run(&f.prog, data);
            if severity(v) < severity(verdict) {
                verdict = v;
            }
            next = f.older.as_deref();
        }
        verdict
    }
}

/// Lower is more severe, as Linux ranks them.
fn severity(ret: u32) -> u32 {
    match ret & ACTION {
        RET_KILL_PROCESS => 0,
        RET_KILL_THREAD => 1,
        RET_TRAP => 2,
        RET_ERRNO => 3,
        RET_USER_NOTIF => 4,
        RET_TRACE => 5,
        RET_LOG => 6,
        RET_ALLOW => 7,
        _ => 0, // anything else ends the process, as on Linux
    }
}

/// The 32-bit word at `offset` of `struct seccomp_data`.
fn word(data: &Data, offset: u32) -> u32 {
    match offset {
        0 => data.nr,
        4 => ARCH_X86_64,
        8 => data.ip as u32,
        12 => (data.ip >> 32) as u32,
        o => {
            let arg = data.args[(o as usize - 16) / 8];
            if (o - 16) % 8 == 0 { arg as u32 } else { (arg >> 32) as u32 }
        }
    }
}

/// Runs one checked program.
fn run(prog: &[Insn], data: &Data) -> u32 {
    let (mut a, mut x) = (0u32, 0u32);
    let mut mem = [0u32; 16];
    let mut pc = 0usize;
    while let Some(insn) = prog.get(pc) {
        pc += 1;
        let k = insn.k;
        let src = if insn.code & 0x08 != 0 { x } else { k };
        match insn.code & 0x07 {
            0x00 => match insn.code {
                0x20 => a = word(data, k),
                0x80 => a = 64, // the data's length
                0x00 => a = k,
                0x60 => a = mem[k as usize],
                _ => {}
            },
            0x01 => match insn.code {
                0x81 => x = 64,
                0x01 => x = k,
                0x61 => x = mem[k as usize],
                _ => {}
            },
            0x02 => mem[k as usize] = a,
            0x03 => mem[k as usize] = x,
            0x04 => {
                a = match insn.code & 0xf0 {
                    0x00 => a.wrapping_add(src),
                    0x10 => a.wrapping_sub(src),
                    0x20 => a.wrapping_mul(src),
                    0x30 => a.checked_div(src).unwrap_or(0),
                    0x40 => a | src,
                    0x50 => a & src,
                    0x60 => a.checked_shl(src).unwrap_or(0),
                    0x70 => a.checked_shr(src).unwrap_or(0),
                    0x80 => a.wrapping_neg(),
                    0x90 => a.checked_rem(src).unwrap_or(0),
                    _ => a ^ src,
                }
            }
            0x05 => {
                let taken = match insn.code & 0xf0 {
                    0x00 => {
                        pc += k as usize;
                        continue;
                    }
                    0x10 => a == src,
                    0x20 => a > src,
                    0x30 => a >= src,
                    _ => a & src != 0,
                };
                pc += if taken { insn.jt } else { insn.jf } as usize;
            }
            0x06 => return if insn.code & 0x18 == 0x10 { a } else { k },
            _ => {
                if insn.code == 0x07 { x = a } else { a = x }
            }
        }
    }
    RET_KILL_PROCESS // checked programs always return; this can't happen
}
