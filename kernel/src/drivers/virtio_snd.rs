//! A virtio sound card (QEMU's `-device virtio-sound-pci`): playing sound.
//!
//! The card has a control queue (questions and commands: what streams there are, set one up,
//! start, stop) and a queue of sound to play: each buffer is a header naming the stream, the
//! samples, and a status the card fills in once it has played them. The card runs one output
//! stream at 48 kHz (or 44.1), two channels, 16-bit samples; audio.rs turns what programs write
//! into that. Played buffers are collected on each timer tick, like the network card's.

use super::virtio::{self, Descriptor, Device, NEXT, Queue, WRITE, r32};
use crate::mm::{PAGE_SIZE, frame, phys_to_virt};
use spin::Mutex;

const CTL_QUEUE: u16 = 0;
const EVENT_QUEUE: u16 = 1;
const TX_QUEUE: u16 = 2;

// Control requests and their answer.
const PCM_INFO: u32 = 0x0100;
const PCM_SET_PARAMS: u32 = 0x0101;
const PCM_PREPARE: u32 = 0x0102;
const PCM_START: u32 = 0x0104;
const PCM_STOP: u32 = 0x0105;
const S_OK: u32 = 0x8000;

const FMT_S16: u8 = 5;
const RATE_44100: u8 = 6;
const RATE_48000: u8 = 7;

/// Buffers of sound in flight, each one page: header at 0, status at 8, samples from 16.
const SLOTS: usize = 16;
const DATA_AT: usize = 16;
/// Samples per buffer: about 21 ms at 48 kHz (a whole number of 4-byte frames).
pub const PERIOD: usize = 4032;

struct Snd {
    dev: Device,
    ctl: Queue,
    tx: Queue,
    /// One page for control requests (at 0) and answers (at 2048).
    ctl_page: u64,
    slots: [u64; SLOTS],
    busy: [bool; SLOTS],
    in_flight: usize,
    tx_seen: u16,
    next: usize,
    stream: u32,
    pub rate: u32,
    pub channels: u8,
    running: bool,
    /// Timer ticks with nothing to play (it stops after a while).
    idle_ticks: u32,
}

unsafe impl Send for Snd {}

static SND: Mutex<Option<Snd>> = Mutex::new(None);

impl Snd {
    /// Sends a control request (`req`, at most 2048 bytes) and waits for the answer (`answer`
    /// bytes, the first four being the status). The answer's bytes come back.
    fn control(&mut self, req: &[u8], answer: usize) -> Option<&[u8]> {
        let base = phys_to_virt(self.ctl_page);
        unsafe {
            core::ptr::copy_nonoverlapping(req.as_ptr(), base, req.len());
            core::ptr::write_bytes(base.add(2048), 0, answer);
            self.ctl.desc.write(Descriptor { addr: self.ctl_page, len: req.len() as u32, flags: NEXT, next: 1 });
            self.ctl.desc.add(1).write(Descriptor { addr: self.ctl_page + 2048, len: answer as u32, flags: WRITE, next: 0 });
        }
        let before = self.ctl.used_idx();
        self.ctl.offer(0);
        self.ctl.notify();
        // The card answers control requests at once; give up after a while all the same.
        let mut spins = 0u64;
        while self.ctl.used_idx() == before {
            core::hint::spin_loop();
            spins += 1;
            if spins > 200_000_000 {
                crate::log!("virtio-snd: no answer to request {:#x}", u32::from_le_bytes(req[0..4].try_into().unwrap()));
                return None;
            }
        }
        let out = unsafe { core::slice::from_raw_parts(base.add(2048), answer) };
        let status = u32::from_le_bytes(out[0..4].try_into().unwrap());
        if status != S_OK {
            crate::log!("virtio-snd: request {:#x} failed ({status:#x})", u32::from_le_bytes(req[0..4].try_into().unwrap()));
            return None;
        }
        Some(out)
    }

    fn simple(&mut self, code: u32) -> bool {
        let mut req = [0u8; 8];
        req[0..4].copy_from_slice(&code.to_le_bytes());
        req[4..8].copy_from_slice(&self.stream.to_le_bytes());
        self.control(&req, 4).is_some()
    }

    /// Takes back the buffers the card has played.
    fn reclaim(&mut self) -> bool {
        let mut any = false;
        let used = self.tx.used_idx();
        while self.tx_seen != used {
            let (head, _) = self.tx.used_entry(self.tx_seen);
            let slot = head as usize / 3;
            if slot < SLOTS && self.busy[slot] {
                self.busy[slot] = false;
                self.in_flight -= 1;
                any = true;
            }
            self.tx_seen = self.tx_seen.wrapping_add(1);
        }
        any
    }
}

/// Sets up the sound card, if there is one: returns its rate and channels.
pub fn init() -> Option<(u32, u8)> {
    let mut dev = virtio::start(&[0x1059], "virtio-snd", 0)?;
    let (Some(ctl), Some(_events), Some(tx)) = (dev.queue(CTL_QUEUE, 8), dev.queue(EVENT_QUEUE, 8), dev.queue(TX_QUEUE, (SLOTS * 3) as u16)) else {
        crate::log!("virtio-snd: out of memory");
        return None;
    };
    if (tx.size as usize) < SLOTS * 3 {
        crate::log!("virtio-snd: its queue is too small ({})", tx.size);
        return None;
    }
    let ctl_page = frame::alloc()?;
    let mut slots = [0u64; SLOTS];
    for s in slots.iter_mut() {
        *s = frame::alloc()?;
    }
    let streams = r32(dev.config, 4);
    dev.ready();
    let mut snd = Snd {
        dev,
        ctl,
        tx,
        ctl_page,
        slots,
        busy: [false; SLOTS],
        in_flight: 0,
        tx_seen: 0,
        next: 0,
        stream: 0,
        rate: 48000,
        channels: 2,
        running: false,
        idle_ticks: 0,
    };
    let _ = &snd.dev;

    // The streams: find one that plays (direction 0) 16-bit samples.
    let count = streams.min(16);
    let mut req = [0u8; 16];
    req[0..4].copy_from_slice(&PCM_INFO.to_le_bytes());
    req[8..12].copy_from_slice(&count.to_le_bytes());
    req[12..16].copy_from_slice(&32u32.to_le_bytes());
    let info: alloc::vec::Vec<u8> = snd.control(&req, 4 + 32 * count as usize)?.to_vec();
    let mut chosen = None;
    for i in 0..count as usize {
        let at = 4 + 32 * i;
        let formats = u64::from_le_bytes(info[at + 8..at + 16].try_into().unwrap());
        let rates = u64::from_le_bytes(info[at + 16..at + 24].try_into().unwrap());
        let (direction, max_channels) = (info[at + 24], info[at + 26]);
        if direction == 0 && formats & (1 << FMT_S16) != 0 && rates & ((1 << RATE_48000) | (1 << RATE_44100)) != 0 {
            let rate = if rates & (1 << RATE_48000) != 0 { RATE_48000 } else { RATE_44100 };
            chosen = Some((i as u32, rate, max_channels.min(2).max(1)));
            break;
        }
    }
    let Some((stream, rate_code, channels)) = chosen else {
        crate::log!("virtio-snd: no stream that plays 16-bit sound at 44.1 or 48 kHz");
        return None;
    };
    snd.stream = stream;
    snd.rate = if rate_code == RATE_48000 { 48000 } else { 44100 };
    snd.channels = channels;
    let mut params = [0u8; 24];
    params[0..4].copy_from_slice(&PCM_SET_PARAMS.to_le_bytes());
    params[4..8].copy_from_slice(&stream.to_le_bytes());
    params[8..12].copy_from_slice(&((PERIOD * SLOTS) as u32).to_le_bytes());
    params[12..16].copy_from_slice(&(PERIOD as u32).to_le_bytes());
    params[20] = channels;
    params[21] = FMT_S16;
    params[22] = rate_code;
    snd.control(&params, 4)?;
    if !snd.simple(PCM_PREPARE) {
        return None;
    }
    let result = (snd.rate, snd.channels);
    *SND.lock() = Some(snd);
    Some(result)
}

pub fn present() -> bool {
    SND.lock().is_some()
}

/// The card's rate and channels.
pub fn format() -> (u32, u8) {
    SND.lock().as_ref().map_or((48000, 2), |s| (s.rate, s.channels))
}

/// Room for this many bytes of the card's samples right now.
pub fn free_bytes() -> usize {
    let mut guard = SND.lock();
    let Some(s) = guard.as_mut() else { return 0 };
    s.reclaim();
    (SLOTS - s.in_flight) * PERIOD
}

/// Bytes waiting to be played.
pub fn queued_bytes() -> usize {
    let mut guard = SND.lock();
    let Some(s) = guard.as_mut() else { return 0 };
    s.reclaim();
    s.in_flight * PERIOD
}

/// Queues the card's samples (whole frames) for playing, as much as there's room for. Returns
/// how many bytes it took. Starts the stream when it isn't running.
pub fn queue(samples: &[u8]) -> usize {
    let mut guard = SND.lock();
    let Some(s) = guard.as_mut() else { return 0 };
    s.reclaim();
    let mut taken = 0;
    while taken < samples.len() && s.in_flight < SLOTS {
        // The next free buffer.
        let mut slot = s.next;
        while s.busy[slot] {
            slot = (slot + 1) % SLOTS;
        }
        s.next = (slot + 1) % SLOTS;
        let n = (samples.len() - taken).min(PERIOD);
        let page = s.slots[slot];
        let base = phys_to_virt(page);
        unsafe {
            (base as *mut u32).write_volatile(s.stream.to_le());
            core::ptr::copy_nonoverlapping(samples[taken..].as_ptr(), base.add(DATA_AT), n);
            let d = slot * 3;
            s.tx.desc.add(d).write(Descriptor { addr: page, len: 4, flags: NEXT, next: (d + 1) as u16 });
            s.tx.desc.add(d + 1).write(Descriptor { addr: page + DATA_AT as u64, len: n as u32, flags: NEXT, next: (d + 2) as u16 });
            s.tx.desc.add(d + 2).write(Descriptor { addr: page + 8, len: 8, flags: WRITE, next: 0 });
        }
        s.busy[slot] = true;
        s.in_flight += 1;
        s.tx.offer((slot * 3) as u16);
        taken += n;
    }
    if taken > 0 {
        s.tx.notify();
        s.idle_ticks = 0;
        if !s.running && s.simple(PCM_START) {
            s.running = true;
        }
    }
    let _ = PAGE_SIZE;
    taken
}

/// On each timer tick: takes back played buffers (waking writers waiting for room), and stops
/// the stream once there has been nothing to play for half a second.
pub fn poll() {
    let mut guard = SND.lock();
    let Some(s) = guard.as_mut() else { return };
    let freed = s.reclaim();
    if s.running && s.in_flight == 0 {
        s.idle_ticks += 1;
        if s.idle_ticks > 50 && s.simple(PCM_STOP) {
            s.running = false;
        }
    }
    drop(guard);
    if freed {
        crate::proc::wake_all();
    }
}
