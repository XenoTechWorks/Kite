//! Terminal inside a Wayland compositor (Lumen): Terminal draws the text itself. lib/vt.zig keeps
//! the grid the shell's output is written into; this draws it with the monospaced font, turns keys
//! into what terminals send, and does selection, copy (Ctrl+Shift+C, or selecting) and paste
//! (Ctrl+Shift+V or the middle button) through the shared clipboard, and scrolling back
//! (the wheel, Shift+Page Up/Down).

const std = @import("std");
const rt = @import("../lib/rt.zig");
const sys = rt.sys;
const gui = @import("../lib/gui.zig");
const wayland = @import("../lib/gui/wayland.zig");
const vt = @import("../lib/vt.zig");
const textbuf = @import("../lib/textbuf.zig");

const TIOCSWINSZ = 0x5414;
const SIGHUP = 1;
const pad = 6;
const font_size: f32 = 14;
const selection_bg = 0x3e4f6e;

/// Starts a shell on a pseudo-terminal: `spawn(master_path_inside, command)` gives its pid.
pub const Spawn = *const fn (inside: [*:0]const u8, command: ?[*:0]const u8) usize;

var cell_w: i32 = 8;
var line_h: i32 = 17;
var ascent: i32 = 13;

var font: *gui.Font = undefined;
var win: gui.Window = undefined;
var term: vt.Term = undefined;
var master: i32 = -1;
/// How many lines the view is scrolled back into the history.
var back: usize = 0;
var sel: ?struct { a: [2]usize, b: [2]usize } = null;
var selecting = false;

fn monoPath() [*:0]const u8 {
    const S = struct {
        var buf: [256]u8 = undefined;
    };
    const f = rt.getenv("GUI_MONO_FONT") orelse return gui.theme.mono_path;
    return (std.fmt.bufPrintSentinel(&S.buf, "{s}", .{f}, 0) catch return gui.theme.mono_path).ptr;
}

/// Runs the terminal in a Wayland window. Null when there's no compositor to run in (the caller
/// then uses a text window).
pub fn run(title: [:0]const u8, command: ?[*:0]const u8, open_pty: *const fn () ?[2]i32, inside_path: *const fn (number: i32) [*:0]const u8, spawn: Spawn) ?u8 {
    if (!wayland.wanted()) return null;
    font = gui.Font.load(monoPath()) orelse gui.Font.load(gui.fontPath()) orelse return null;
    cell_w = @intFromFloat(@round(font.advance(font.glyphIndex('M'), font_size)));
    line_h = @intFromFloat(@round(font.lineHeight(font_size)));
    ascent = @intFromFloat(@round(font.ascender(font_size)));
    cell_w = @max(cell_w, 4);
    line_h = @max(line_h, 8);

    win = gui.Window.open(title, @intCast(90 * cell_w + 2 * pad), @intCast(26 * line_h + 2 * pad)) orelse return null;
    if (win.wl == null) {
        win.close(); // a text window after all
        return null;
    }
    const size = gridSize(win.canvas.w, win.canvas.h);
    term = vt.Term.init(size[0], size[1]) orelse return 1;

    @import("root").term_name = "TERM=xterm-256color";
    const p = open_pty() orelse return 1;
    master = p[0];
    setPtySize();
    const pid = spawn(inside_path(p[1]), command);
    redraw(true);

    var buf: [8192]u8 = undefined;
    var shell_done = false;
    while (!shell_done) {
        var fds = [2]extern struct { fd: i32, events: i16 = 1, revents: i16 = 0 }{ .{ .fd = master }, .{ .fd = win.fd } };
        const timeout: usize = if (win.pending()) 0 else 1000;
        _ = sys.syscall3(7, @intFromPtr(&fds), 2, timeout); // poll

        if (fds[0].revents != 0) {
            switch (sys.read(master, &buf)) {
                .ok => |n| if (n == 0) {
                    shell_done = true;
                } else {
                    // New output: an old selection no longer matches what's shown.
                    if (sel != null and !selecting) {
                        sel = null;
                        term.markAll();
                    }
                    term.feed(buf[0..n]);
                    const reply = term.takeReply();
                    if (reply.len > 0) rt.writeAll(master, reply);
                    if (term.title_changed) {
                        term.title_changed = false;
                        var t: [130]u8 = undefined;
                        win.setTitle(std.fmt.bufPrintSentinel(&t, "{s}", .{term.titleText()}, 0) catch title);
                    }
                },
                // EIO: the shell (and everything it started) has gone.
                .err => |e| if (e != sys.EINTR) {
                    shell_done = true;
                },
            }
        }
        while (win.pending()) {
            const e = win.next(0) orelse {
                // The user closed the window: hang up on the shell's whole process group.
                _ = sys.syscall2(sys.nr.kill, @bitCast(-@as(isize, @intCast(pid))), SIGHUP);
                return 0;
            };
            event(e);
        }
        redraw(false);
    }
    // A command that failed leaves its window open, so what it said can be read.
    if (command != null) {
        var status: i32 = 0;
        _ = sys.syscall4(sys.nr.wait4, pid, @intFromPtr(&status), 0, 0);
        const code = (status >> 8) & 0xff;
        if (status & 0x7f != 0 or code != 0) {
            var msg: [96]u8 = undefined;
            term.feed(std.fmt.bufPrint(&msg, "\r\n[it stopped with status {d}: press a key to close this window]", .{if (status & 0x7f != 0) 128 + (status & 0x7f) else code}) catch "");
            redraw(false);
            while (win.next(null)) |e| if (e == .key) break;
        }
    }
    win.close();
    return 0;
}

fn gridSize(w: u32, h: u32) [2]u16 {
    const cols = @max(10, @divTrunc(@as(i32, @intCast(w)) - 2 * pad, cell_w));
    const rows = @max(3, @divTrunc(@as(i32, @intCast(h)) - 2 * pad, line_h));
    return .{ @intCast(@min(cols, 500)), @intCast(@min(rows, 300)) };
}

fn setPtySize() void {
    var ws = [4]u16{ term.rows, term.cols, @intCast(term.cols * @as(u16, @intCast(cell_w))), @intCast(term.rows * @as(u16, @intCast(line_h))) };
    _ = sys.syscall3(sys.nr.ioctl, @bitCast(@as(isize, master)), TIOCSWINSZ, @intFromPtr(&ws));
}

// ---- input ----

fn event(e: gui.Event) void {
    switch (e) {
        .key => |k| key(k),
        .resize => |r| {
            const size = gridSize(r.w, r.h);
            term.resize(size[0], size[1]);
            setPtySize();
            back = 0;
            sel = null;
            redraw(true);
        },
        .scroll => |s| {
            const lines: isize = -@as(isize, s.steps) * 3;
            scrollBy(lines);
        },
        .press => |p| switch (p.button) {
            1 => {
                const at = cellAt(p.x, p.y);
                sel = .{ .a = at, .b = at };
                selecting = true;
                term.markAll();
            },
            3 => paste(),
            else => {},
        },
        .motion => |m| if (selecting) {
            if (sel) |*s| {
                const at = cellAt(m.x, m.y);
                if (at[0] != s.b[0] or at[1] != s.b[1]) {
                    s.b = at;
                    term.markAll();
                }
            }
        },
        .release => |r| if (r.button == 1 and selecting) {
            selecting = false;
            if (sel) |s| {
                if (s.a[0] == s.b[0] and s.a[1] == s.b[1]) {
                    sel = null;
                    term.markAll();
                } else copy(); // selecting copies, as terminals do
            }
        },
        else => {},
    }
}

fn scrollBy(lines: isize) void {
    const most: isize = @intCast(term.history.items.len);
    const now: isize = @intCast(back);
    const to: usize = @intCast(std.math.clamp(now + lines, 0, if (term.using_alt) 0 else most));
    if (to != back) {
        back = to;
        term.markAll();
    }
}

fn cellAt(x: i32, y: i32) [2]usize {
    const col = std.math.clamp(@divFloor(x - pad, cell_w), 0, @as(i32, term.cols) - 1);
    const row = std.math.clamp(@divFloor(y - pad, line_h), 0, @as(i32, term.rows) - 1);
    return .{ @intCast(row), @intCast(col) };
}

fn key(k: gui.Key) void {
    // Ctrl+Shift+C and V: copy and paste (Ctrl+C alone still interrupts).
    if (k.ctrl and k.shift and k.code == 3) return copy();
    if (k.ctrl and k.shift and k.code == 22) return paste();
    if (k.shift and k.code == gui.Key.page_up) return scrollBy(@intCast(term.rows - 1));
    if (k.shift and k.code == gui.Key.page_down) return scrollBy(-@as(isize, term.rows - 1));
    const app = term.app_cursor;
    const seq: []const u8 = switch (k.code) {
        8 => "\x7f",
        127 => "\x1b[3~",
        gui.Key.up => if (app) "\x1bOA" else "\x1b[A",
        gui.Key.down => if (app) "\x1bOB" else "\x1b[B",
        gui.Key.right => if (app) "\x1bOC" else "\x1b[C",
        gui.Key.left => if (app) "\x1bOD" else "\x1b[D",
        gui.Key.home => "\x1b[H",
        gui.Key.end => "\x1b[F",
        gui.Key.page_up => "\x1b[5~",
        gui.Key.page_down => "\x1b[6~",
        0x110...0x11A => ([_][]const u8{ "\x1bOP", "\x1bOQ", "\x1bOR", "\x1bOS", "\x1b[15~", "\x1b[17~", "\x1b[18~", "\x1b[19~", "\x1b[20~", "\x1b[21~", "\x1b[23~" })[k.code - 0x110],
        else => blk: {
            if (k.code >= 0x100) return;
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(k.code), &b) catch return;
            rt.writeAll(master, b[0..n]);
            break :blk "";
        },
    };
    if (seq.len > 0) rt.writeAll(master, seq);
    if (back != 0) {
        back = 0;
        term.markAll();
    }
}

fn ordered() ?[2][2]usize {
    const s = sel orelse return null;
    const a_first = s.a[0] < s.b[0] or (s.a[0] == s.b[0] and s.a[1] <= s.b[1]);
    return if (a_first) .{ s.a, s.b } else .{ s.b, s.a };
}

fn selected(row: usize, col: usize) bool {
    const o = ordered() orelse return false;
    const after_start = row > o[0][0] or (row == o[0][0] and col >= o[0][1]);
    const before_end = row < o[1][0] or (row == o[1][0] and col <= o[1][1]);
    return after_start and before_end;
}

fn copy() void {
    const o = ordered() orelse return;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    var row = o[0][0];
    while (row <= o[1][0]) : (row += 1) {
        const cells = term.viewRow(row, back);
        const from = if (row == o[0][0]) o[0][1] else 0;
        const to = if (row == o[1][0]) @min(o[1][1] + 1, cells.len) else cells.len;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(std.heap.page_allocator);
        for (cells[@min(from, to)..to]) |c| {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c.ch, &b) catch 1;
            line.appendSlice(std.heap.page_allocator, b[0..n]) catch return;
        }
        out.appendSlice(std.heap.page_allocator, std.mem.trimEnd(u8, line.items, " ")) catch return;
        if (row != o[1][0]) out.append(std.heap.page_allocator, '\n') catch return;
    }
    textbuf.copyToClipboard(out.items);
}

fn paste() void {
    var buf: [65536]u8 = undefined;
    const text = textbuf.readClipboard(&buf);
    for (buf[0..text.len]) |*c| if (c.* == '\n') {
        c.* = '\r';
    };
    rt.writeAll(master, buf[0..text.len]);
    if (back != 0) {
        back = 0;
        term.markAll();
    }
}

// ---- drawing ----

/// Draws the rows that changed and shows them.
fn redraw(all: bool) void {
    if (all) term.markAll();
    const c = &win.canvas;
    var first: ?usize = null;
    var last: usize = 0;
    if (all) {
        c.fill(vt.default_bg);
    }
    // The cursor moved: the row it left and the row it's on.
    if (term.y != last_cursor_row) {
        if (last_cursor_row < term.rows) term.dirty[last_cursor_row] = true;
        term.dirty[term.y] = true;
        last_cursor_row = term.y;
    }
    for (0..term.rows) |y| {
        if (!term.dirty[y]) continue;
        term.dirty[y] = false;
        drawRow(y);
        if (first == null) first = y;
        last = y;
    }
    if (all) {
        win.present();
    } else if (first) |f| {
        const top = pad + @as(i32, @intCast(f)) * line_h;
        win.presentRect(.{ .x = 0, .y = top, .w = @intCast(c.w), .h = @as(i32, @intCast(last - f + 1)) * line_h });
    }
}

var last_cursor_row: usize = 0;

fn drawRow(y: usize) void {
    const c = &win.canvas;
    const top = pad + @as(i32, @intCast(y)) * line_h;
    c.rect(.{ .x = 0, .y = top, .w = @intCast(c.w), .h = line_h }, vt.default_bg);
    const cells = term.viewRow(y, back);
    const cursor_here = term.cursor_visible and back == 0 and y == term.y;
    for (cells, 0..) |cell, x| {
        var fg = cell.fg;
        var bg = cell.bg;
        var paint_bg = cell.flags & vt.plain_bg == 0;
        if (cell.flags & vt.bold != 0) fg = brighten(fg);
        if (cell.flags & vt.dim != 0) fg = gui.mix(fg, vt.default_bg, 100);
        if (cell.flags & vt.reverse != 0) {
            const t = fg;
            fg = bg;
            bg = t;
            paint_bg = true;
        }
        if (selected(y, x)) {
            bg = selection_bg;
            paint_bg = true;
        }
        if (cursor_here and x == term.x) {
            bg = vt.default_fg;
            fg = vt.default_bg;
            paint_bg = true;
        }
        const left = pad + @as(i32, @intCast(x)) * cell_w;
        if (paint_bg) c.rect(.{ .x = left, .y = top, .w = cell_w, .h = line_h }, bg);
        if (cell.ch != ' ') {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cell.ch, &b) catch continue;
            _ = c.text(font, font_size, @floatFromInt(left), top + ascent + @divTrunc(line_h - ascent, 4), b[0..n], fg);
        }
        if (cell.flags & vt.underline != 0) c.rect(.{ .x = left, .y = top + line_h - 2, .w = cell_w, .h = 1 }, fg);
    }
}

/// Bold text: the bright version of the 8 basic colors.
fn brighten(color: u32) u32 {
    for (vt.palette[0..8], 0..) |p, i| if (p == color) return vt.palette[i + 8];
    if (color == vt.default_fg) return 0xffffff;
    return color;
}
