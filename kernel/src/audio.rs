//! Sound for programs: OSS's /dev/dsp (write samples to play them) and /dev/mixer (the volume),
//! the oldest and simplest Linux sound interface, which SDL and many programs can use.
//!
//! A program says how its samples are (8- or 16-bit, mono or stereo, any rate; OSS starts at
//! 8 kHz mono 8-bit); this turns them into what the sound card plays (drivers/virtio_snd.rs:
//! 16-bit stereo at 48 or 44.1 kHz), resampling linearly, and applies the volume.

use crate::drivers::virtio_snd as snd;
use crate::sys::errno::*;
use alloc::vec::Vec;
use spin::Mutex;

const AFMT_U8: u32 = 0x08;
const AFMT_S16_LE: u32 = 0x10;

struct State {
    rate: u32,
    channels: u32,
    format: u32,
    /// Left and right volume, 0..100.
    volume: (u32, u32),
    /// The resampler: how far between the previous input frame and the next (32.32 fixed point),
    /// and that previous frame.
    frac: u64,
    prev: (i32, i32),
}

static STATE: Mutex<State> = Mutex::new(State {
    rate: 8000,
    channels: 1,
    format: AFMT_U8,
    volume: (100, 100),
    frac: 0,
    prev: (0, 0),
});

fn frame_bytes(s: &State) -> usize {
    s.channels as usize * if s.format == AFMT_S16_LE { 2 } else { 1 }
}

/// Turns a program's samples into the card's (16-bit, the card's rate and channels).
fn convert(s: &mut State, data: &[u8], out: &mut Vec<u8>) {
    let (rate, channels) = snd::format();
    let fb = frame_bytes(s);
    let step = ((s.rate as u64) << 32) / rate.max(1) as u64;
    let (vl, vr) = (s.volume.0 as i32, s.volume.1 as i32);
    for frame in data.chunks_exact(fb) {
        let sample = |i: usize| -> i32 {
            if s.format == AFMT_S16_LE {
                i16::from_le_bytes([frame[2 * i], frame[2 * i + 1]]) as i32
            } else {
                (frame[i] as i32 - 128) << 8
            }
        };
        let (l, r) = if s.channels >= 2 { (sample(0), sample(1)) } else { (sample(0), sample(0)) };
        // Every output frame that falls between the previous input frame and this one.
        while s.frac < (1 << 32) {
            let t = s.frac as i64;
            let mix = |a: i32, b: i32| (a as i64 + (((b - a) as i64 * t) >> 32)) as i32;
            let ol = mix(s.prev.0, l) * vl / 100;
            let or = mix(s.prev.1, r) * vr / 100;
            if channels >= 2 {
                out.extend_from_slice(&(ol.clamp(-32768, 32767) as i16).to_le_bytes());
                out.extend_from_slice(&(or.clamp(-32768, 32767) as i16).to_le_bytes());
            } else {
                out.extend_from_slice(&(((ol + or) / 2).clamp(-32768, 32767) as i16).to_le_bytes());
            }
            s.frac += step;
        }
        s.frac -= 1 << 32;
        s.prev = (l, r);
    }
}

/// Plays what a program wrote. Waits for room (unless it opened the device non-blocking).
pub fn write(data: &[u8], nonblocking: bool) -> Result<u64, Errno> {
    if !snd::present() {
        return Err(ENODEV);
    }
    let (rate, channels) = snd::format();
    let out_frame = 2 * channels as usize;
    let mut done = 0;
    while done < data.len() {
        let free = snd::free_bytes();
        if free < snd::PERIOD {
            if nonblocking {
                return if done > 0 { Ok(done as u64) } else { Err(EAGAIN) };
            }
            crate::proc::sleep()?;
            continue;
        }
        // As much input as fits in the room there is (a frame to spare, for rounding).
        let mut s = STATE.lock();
        let fb = frame_bytes(&s);
        let out_frames = free / out_frame - 2;
        let in_frames = (out_frames as u64 * s.rate as u64 / rate.max(1) as u64).max(1) as usize;
        let take = (in_frames * fb).min(data.len() - done) / fb * fb;
        if take == 0 {
            break; // a partial frame at the end: dropped, as OSS does
        }
        let mut out = Vec::with_capacity(out_frames * out_frame + 16);
        convert(&mut s, &data[done..done + take], &mut out);
        drop(s);
        let mut sent = 0;
        while sent < out.len() {
            let n = snd::queue(&out[sent..]);
            sent += n;
            if n == 0 {
                crate::proc::sleep()?;
            }
        }
        done += take;
    }
    Ok(data.len() as u64)
}

/// Waits until everything written has been played.
fn drain() -> Result<(), Errno> {
    while snd::queued_bytes() > 0 {
        crate::proc::sleep()?;
    }
    Ok(())
}

/// OSS's /dev/dsp ioctls.
pub fn dsp_ioctl(request: u32, arg: u64) -> Result<u64, Errno> {
    const RESET: u32 = 0x5000;
    const SYNC: u32 = 0x5001;
    const SPEED: u32 = 0xC004_5002;
    const STEREO: u32 = 0xC004_5003;
    const GETBLKSIZE: u32 = 0xC004_5004;
    const SETFMT: u32 = 0xC004_5005;
    const CHANNELS: u32 = 0xC004_5006;
    const POST: u32 = 0x5008;
    const SETFRAGMENT: u32 = 0xC004_500A;
    const GETFMTS: u32 = 0x8004_500B;
    const GETOSPACE: u32 = 0x8010_500C;
    const NONBLOCK: u32 = 0x500E;
    const GETCAPS: u32 = 0x8004_500F;
    const GETTRIGGER: u32 = 0x8004_5010;
    const SETTRIGGER: u32 = 0x4004_5010;
    const GETODELAY: u32 = 0x8004_5017;
    const OSS_GETVERSION: u32 = 0x8004_4D76;

    let p = crate::proc::current();
    let get = |at: u64| crate::mm::user::read_u64(p.space(), at).map(|v| v as u32 as i32);
    let put = |at: u64, v: i32| crate::mm::user::write_struct(p.space(), at, &v);
    let mut s = STATE.lock();
    let fb = frame_bytes(&s) as u32;
    let (card_rate, card_channels) = snd::format();
    // The card's buffer sizes, said in the program's bytes.
    let per_card_byte = |n: usize, s: &State| -> i32 {
        (n as u64 * s.rate as u64 * fb as u64 / (card_rate as u64 * 2 * card_channels as u64)) as i32
    };
    match request {
        RESET | POST | NONBLOCK => Ok(0),
        SYNC => {
            drop(s);
            drain().map(|_| 0)
        }
        SPEED => {
            let want = get(arg)?;
            s.rate = want.clamp(4000, 192_000) as u32;
            s.frac = 0;
            put(arg, s.rate as i32)?;
            Ok(0)
        }
        STEREO => {
            s.channels = if get(arg)? != 0 { 2 } else { 1 };
            put(arg, (s.channels == 2) as i32)?;
            Ok(0)
        }
        CHANNELS => {
            s.channels = get(arg)?.clamp(1, 2) as u32;
            put(arg, s.channels as i32)?;
            Ok(0)
        }
        SETFMT => {
            let want = get(arg)? as u32;
            if want == AFMT_U8 || want == AFMT_S16_LE {
                s.format = want;
            }
            put(arg, s.format as i32)?;
            Ok(0)
        }
        GETFMTS => put(arg, (AFMT_U8 | AFMT_S16_LE) as i32).map(|_| 0),
        GETBLKSIZE => put(arg, per_card_byte(snd::PERIOD, &s)).map(|_| 0),
        SETFRAGMENT => Ok(0),
        GETOSPACE => {
            let frag = per_card_byte(snd::PERIOD, &s);
            let free = snd::free_bytes() / snd::PERIOD;
            let info: [i32; 4] = [free as i32, 16, frag, free as i32 * frag];
            crate::mm::user::write_struct(p.space(), arg, &info)?;
            Ok(0)
        }
        GETODELAY => put(arg, per_card_byte(snd::queued_bytes(), &s)).map(|_| 0),
        GETCAPS => put(arg, 0x1000 | 0x0400).map(|_| 0), // trigger, batch
        GETTRIGGER => put(arg, 2).map(|_| 0),            // output enabled
        SETTRIGGER => Ok(0),
        OSS_GETVERSION => put(arg, 0x040000).map(|_| 0),
        _ => Err(EINVAL),
    }
}

/// OSS's /dev/mixer ioctls: the volume ("vol" and "pcm" are the same here).
pub fn mixer_ioctl(request: u32, arg: u64) -> Result<u64, Errno> {
    const READ_VOLUME: u32 = 0x8004_4D00;
    const READ_PCM: u32 = 0x8004_4D04;
    const WRITE_VOLUME: u32 = 0xC004_4D00;
    const WRITE_PCM: u32 = 0xC004_4D04;
    const READ_DEVMASK: u32 = 0x8004_4DFE;
    const READ_STEREODEVS: u32 = 0x8004_4DFB;
    const READ_RECMASK: u32 = 0x8004_4DFD;
    const READ_CAPS: u32 = 0x8004_4DFC;
    const OSS_GETVERSION: u32 = 0x8004_4D76;
    let p = crate::proc::current();
    let put = |v: i32| crate::mm::user::write_struct(p.space(), arg, &v).map(|_| 0);
    let mut s = STATE.lock();
    let both = |s: &State| (s.volume.0 | s.volume.1 << 8) as i32;
    match request {
        READ_VOLUME | READ_PCM => put(both(&s)),
        WRITE_VOLUME | WRITE_PCM => {
            let v = crate::mm::user::read_u64(p.space(), arg)? as u32;
            s.volume = ((v & 0xff).min(100), (v >> 8 & 0xff).min(100));
            put(both(&s))
        }
        READ_DEVMASK | READ_STEREODEVS => put(1 << 0 | 1 << 4),
        READ_RECMASK | READ_CAPS => put(0),
        OSS_GETVERSION => put(0x040000),
        _ => Err(EINVAL),
    }
}

/// How full the queue is, for poll(): room to write?
pub fn writable() -> bool {
    snd::free_bytes() >= snd::PERIOD
}
