//! The boot splash: while the system starts on its way to the desktop, deep space with a soft
//! nebula and scattered stars, a ring of light around a bright four-pointed north star (Lumen's
//! light, Polaris's star), the name, a slim progress bar, and the step the boot is on (the same
//! lines as the "[  OK  ]" messages, which are still written underneath: any key shows them).
//! console.rs decides when it's up; this draws it into a picture of the screen.

use crate::console::mix;
use crate::title_font::{SPLASH, TITLE};

/// Where the parts go, for a w x h screen: the emblem's center and ring radius, and the bar's
/// left, top and width.
struct Layout {
    cx: i32,
    cy: i32,
    r: i32,
    bar_x: i32,
    bar_y: i32,
    bar_w: i32,
}

fn layout(w: i32, h: i32) -> Layout {
    let (cx, cy) = (w / 2, h / 2 - 80);
    let bar_w = 280;
    Layout { cx, cy, r: 50, bar_x: (w - bar_w) / 2, bar_y: cy + 50 + 150, bar_w }
}

/// The background at a pixel: a dark gradient with a blue-violet glow behind the emblem.
fn sky(x: i32, y: i32, h: i32, l: &Layout) -> u32 {
    let base = mix(0x0d1428, 0x04060c, (y * 255 / h.max(1)) as u32);
    let (dx, dy) = ((x - l.cx) as i64, ((y - l.cy) * 3 / 2) as i64);
    let d = isqrt((dx * dx + dy * dy) as u64) as i32;
    let near = (420 - d).max(0) as u32;
    let glow = mix(0x2a3f8f, 0x3a2470, ((x - l.cx + 420).clamp(0, 840) * 255 / 840) as u32);
    mix(glow, base, near * near / (420 * 420 / 120))
}

/// Is (x, y) where the bar and the line under it are (repainted at every step)?
fn in_progress_band(x: i32, y: i32, l: &Layout) -> bool {
    y >= l.bar_y - 8 && y < l.bar_y + 46 && x >= l.bar_x - 220 && x < l.bar_x + l.bar_w + 220
}

/// The whole splash.
pub fn draw(pixels: &mut [u32], w: usize, h: usize, status: &str, done: u32, total: u32) {
    let (wi, hi) = (w as i32, h as i32);
    let l = layout(wi, hi);
    for y in 0..hi {
        for x in 0..wi {
            pixels[y as usize * w + x as usize] = sky(x, y, hi, &l);
        }
    }
    stars(pixels, w, wi, hi, &l);
    emblem(pixels, w, &l);
    let name = "KernelProject2";
    let tx = (wi - SPLASH.width(name)) / 2;
    let ty = l.cy + l.r + 74;
    SPLASH.draw(pixels, w, tx, ty + 2, name, 0x000000, 150);
    SPLASH.draw(pixels, w, tx, ty, name, 0xf4f7fd, 255);
    let sub = "Lumen";
    TITLE.draw(pixels, w, (wi - TITLE.width(sub)) / 2, ty + 28, sub, 0x8fa3c8, 255);
    progress(pixels, w, h, status, done, total);
}

/// Just the bar and the line under it (each step of the boot).
pub fn progress(pixels: &mut [u32], w: usize, h: usize, status: &str, done: u32, total: u32) {
    let (wi, hi) = (w as i32, h as i32);
    let l = layout(wi, hi);
    for y in l.bar_y - 8..l.bar_y + 46 {
        for x in l.bar_x - 220..l.bar_x + l.bar_w + 220 {
            if x >= 0 && x < wi && y >= 0 && y < hi {
                pixels[y as usize * w + x as usize] = sky(x, y, hi, &l);
            }
        }
    }
    let filled = if total == 0 { 0 } else { l.bar_w * done.min(total) as i32 / total as i32 };
    let bh = 4;
    for y in 0..bh {
        for x in 0..l.bar_w {
            let d = rounded(x, y, l.bar_w, bh, 2);
            let cover = (8 - d).clamp(0, 16) as u32 * 255 / 16;
            let color = if x < filled { mix(0x8b7bff, 0x5ee7ff, (x * 255 / l.bar_w.max(1)) as u32) } else { 0x1c2436 };
            let at = (l.bar_y + y) as usize * w + (l.bar_x + x) as usize;
            pixels[at] = mix(color, pixels[at], cover);
        }
    }
    let mut text: alloc::string::String = status.chars().take(90).collect();
    if status.chars().count() > 90 {
        text.push('…');
    }
    let tx = (wi - TITLE.width(&text)) / 2;
    TITLE.draw(pixels, w, tx, l.bar_y + 32, &text, 0x8f9bb3, 255);
}

/// Scattered stars, the same every boot (a fixed sequence of pseudo-random numbers), kept clear of
/// the emblem, the name and the bar.
fn stars(pixels: &mut [u32], w: usize, wi: i32, hi: i32, l: &Layout) {
    let mut seed: u32 = 0x2545_f491;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        seed
    };
    let count = (wi * hi / 4200).clamp(80, 600);
    for _ in 0..count {
        let x = (next() % wi as u32) as i32;
        let y = (next() % hi as u32) as i32;
        let bright = 60 + next() % 196;
        let big = next() % 9 == 0;
        let (dx, dy) = (x - l.cx, y - l.cy);
        if dx * dx + dy * dy < (l.r + 70) * (l.r + 70) || in_progress_band(x, y, l) {
            continue;
        }
        if (x - l.cx).abs() < 200 && y > l.cy + l.r + 30 && y < l.cy + l.r + 120 {
            continue; // the name
        }
        let tint = if next() % 4 == 0 { 0xcfd8ff } else { 0xffffff };
        plot(pixels, w, wi, hi, x, y, tint, bright);
        if big {
            for (ox, oy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                plot(pixels, w, wi, hi, x + ox, y + oy, tint, bright / 3);
            }
        }
    }
}

fn plot(pixels: &mut [u32], w: usize, wi: i32, hi: i32, x: i32, y: i32, color: u32, alpha: u32) {
    if x >= 0 && x < wi && y >= 0 && y < hi {
        let at = y as usize * w + x as usize;
        pixels[at] = mix(color, pixels[at], alpha.min(255));
    }
}

/// The emblem: a glowing ring of light, cyan to violet, and a four-pointed star at its heart.
fn emblem(pixels: &mut [u32], w: usize, l: &Layout) {
    let r = l.r;
    let reach = r + 34;
    for y in -reach..=reach {
        for x in -reach..=reach {
            let at = (l.cy + y) as usize * w + (l.cx + x) as usize;
            let d16 = isqrt(((x * 16 + 8) * (x * 16 + 8) + (y * 16 + 8) * (y * 16 + 8)) as u64) as i32;
            let off = (d16 - r * 16).abs(); // from the ring's middle, in 1/16 pixels
            // The ring's color goes round it: cyan at the top left, violet at the bottom right.
            let t = ((x - y + 2 * reach) * 255 / (4 * reach)).clamp(0, 255) as u32;
            let color = mix(0x8b7bff, 0x5ee7ff, t);
            // A soft halo either side of the ring, then the bright line itself.
            let halo = (30 * 16 - off).max(0) as u32;
            pixels[at] = mix(color, pixels[at], halo * halo / (30 * 16 * 30 * 16 / 110));
            let line = (40 - off).clamp(0, 32) as u32 * 255 / 32;
            pixels[at] = mix(mix(0xffffff, color, 90), pixels[at], line);
        }
    }
    // The star: a bright core and four long, thin rays fading outward.
    let core = 9;
    for y in -core * 2..=core * 2 {
        for x in -core * 2..=core * 2 {
            let d = isqrt(((x * x + y * y) * 256) as u64) as i32; // 1/16 pixels
            let a = (core * 32 - d).max(0) as u32 * 255 / (core as u32 * 32);
            let at = (l.cy + y) as usize * w + (l.cx + x) as usize;
            pixels[at] = mix(0xffffff, pixels[at], (a * a / 255).min(255));
        }
    }
    let ray = r - 6;
    for i in -ray..=ray {
        let fade = ((ray - i.abs()) * 255 / ray) as u32;
        let width = 1 + (ray - i.abs()) / 18;
        for k in -width..=width {
            let edge = if k.abs() == width { fade / 3 } else { fade };
            for (x, y) in [(i, k), (k, i)] {
                let at = (l.cy + y) as usize * w + (l.cx + x) as usize;
                pixels[at] = mix(0xffffff, pixels[at], edge * edge / 255);
            }
        }
    }
}

/// Signed distance (1/16 pixels) from a pixel's center to a rounded rectangle's edge.
fn rounded(px: i32, py: i32, w: i32, h: i32, r: i32) -> i32 {
    let (x, y) = (px * 16 + 8, py * 16 + 8);
    let (hw, hh, r) = (w * 8, h * 8, r * 16);
    let qx = (x - hw).abs() - (hw - r);
    let qy = (y - hh).abs() - (hh - r);
    let outside = if qx > 0 && qy > 0 { isqrt((qx as u64).pow(2) + (qy as u64).pow(2)) as i32 } else { qx.max(qy).max(0) };
    outside + qx.max(qy).min(0) - r
}

fn isqrt(n: u64) -> u64 {
    if n < 2 {
        return n;
    }
    let mut x = n;
    let mut y = (x + 1) / 2;
    while y < x {
        x = y;
        y = (x + n / x) / 2;
    }
    x
}
