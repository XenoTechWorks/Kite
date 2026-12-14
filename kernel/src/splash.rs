//! The boot splash: while the system starts on its way to the desktop, the mark (a paper kite,
//! kite.svg), the name, a slim progress bar, and the step the boot is on (the same lines as the
//! "[  OK  ]" messages, which are still written underneath: any key shows them). The bootloader
//! draws the same picture (boot/screen.zig), so one turns into the other.
//! console.rs decides when it's up; this draws it into a picture of the screen.

use crate::console::mix;
use crate::title_font::{SPLASH, TITLE};

const BACKGROUND: u32 = 0x14171d;
const CREAM: u32 = 0xf2e7d5;

/// The mark, rendered by tools/mark.py (which says how the file is laid out).
static MARK: &[u8] = include_bytes!("kite.bin");

/// Where the parts go, for a w x h screen: the mark's center, and the bar's left, top and width.
struct Layout {
    cx: i32,
    cy: i32,
    bar_x: i32,
    bar_y: i32,
    bar_w: i32,
}

fn layout(w: i32, h: i32) -> Layout {
    // (Higher up on a low screen, where the bootloader's menu needs the room.)
    let (cx, cy) = (w / 2, h / 2 - 80 - ((720 - h) / 5).clamp(0, 50));
    let bar_w = 280;
    Layout { cx, cy, bar_x: (w - bar_w) / 2, bar_y: cy + 200, bar_w }
}

/// The whole splash.
pub fn draw(pixels: &mut [u32], w: usize, h: usize, status: &str, done: u32, total: u32) {
    let (wi, hi) = (w as i32, h as i32);
    let l = layout(wi, hi);
    pixels.fill(BACKGROUND);
    mark(pixels, w, wi, hi, l.cx, l.cy - 10);
    let name = "Kite";
    SPLASH.draw(pixels, w, (wi - SPLASH.width(name)) / 2, l.cy + 124, name, CREAM, 255);
    progress(pixels, w, h, status, done, total);
}

/// Just the bar and the line under it (each step of the boot).
pub fn progress(pixels: &mut [u32], w: usize, h: usize, status: &str, done: u32, total: u32) {
    let (wi, hi) = (w as i32, h as i32);
    let l = layout(wi, hi);
    for y in l.bar_y - 8..l.bar_y + 46 {
        for x in l.bar_x - 220..l.bar_x + l.bar_w + 220 {
            if x >= 0 && x < wi && y >= 0 && y < hi {
                pixels[y as usize * w + x as usize] = BACKGROUND;
            }
        }
    }
    let filled = if total == 0 { 0 } else { l.bar_w * done.min(total) as i32 / total as i32 };
    let bh = 4;
    for y in 0..bh {
        for x in 0..l.bar_w {
            let d = rounded(x, y, l.bar_w, bh, 2);
            let cover = (8 - d).clamp(0, 16) as u32 * 255 / 16;
            let color = if x < filled { CREAM } else { 0x2c313a };
            let at = (l.bar_y + y) as usize * w + (l.bar_x + x) as usize;
            pixels[at] = mix(color, pixels[at], cover);
        }
    }
    let mut text: alloc::string::String = status.chars().take(90).collect();
    if status.chars().count() > 90 {
        text.push('…');
    }
    let tx = (wi - TITLE.width(&text)) / 2;
    TITLE.draw(pixels, w, tx, l.bar_y + 32, &text, 0x8b929e, 255);
}

/// The kite, centered on (cx, cy).
fn mark(pixels: &mut [u32], w: usize, wi: i32, hi: i32, cx: i32, cy: i32) {
    let side = |at: usize| u16::from_le_bytes([MARK[at], MARK[at + 1]]) as usize;
    let (mw, mh) = (side(4), side(6));
    for (i, p) in MARK[8..].chunks_exact(4).enumerate() {
        let x = cx - mw as i32 / 2 + (i % mw) as i32;
        let y = cy - mh as i32 / 2 + (i / mw) as i32;
        if x >= 0 && x < wi && y >= 0 && y < hi {
            let at = y as usize * w + x as usize;
            pixels[at] = mix((p[0] as u32) << 16 | (p[1] as u32) << 8 | p[2] as u32, pixels[at], p[3] as u32);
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
