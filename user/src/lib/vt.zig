//! A terminal emulator's inside: a grid of cells that a program's output (text and xterm/VT100
//! escape codes) is written into. The graphical Terminal (terminal/view.zig) draws the grid; the
//! kernel's console does the same job for text windows, and this follows what it understands.
//!
//! It handles UTF-8, the cursor and erasing codes, scrolling regions, insert/delete of lines and
//! characters, colors (16, 256 and 24-bit), bold/underline/reverse, the alternate screen (full
//! screen programs), DEC line drawing, titles (OSC 0/2), and answers cursor-position and "what
//! are you" queries. Lines scrolled off the top are kept for scrolling back.

const std = @import("std");

const gpa = std.heap.page_allocator;

/// The 16 colors, the kernel console's palette.
pub const palette = [16]u32{
    0x1d2129, 0xe06c75, 0x98c379, 0xe5c07b, 0x61afef, 0xc678dd, 0x56b6c2, 0xdcdfe4,
    0x5c6370, 0xff7b86, 0xb5e890, 0xffd68a, 0x82c4ff, 0xde9bf0, 0x7fd8e2, 0xffffff,
};
pub const default_fg: u32 = 0xdcdfe4;
pub const default_bg: u32 = 0x262b35;

pub const bold: u8 = 1;
pub const underline: u8 = 2;
pub const reverse: u8 = 4;
pub const dim: u8 = 8;
/// The cell's background is the window's own (so it isn't painted as a block).
pub const plain_bg: u8 = 16;

pub const Cell = struct {
    ch: u21 = ' ',
    fg: u32 = default_fg,
    bg: u32 = default_bg,
    flags: u8 = plain_bg,
};

const blank = Cell{};
const max_params = 16;
const scrollback_max = 1000;

pub const Term = struct {
    cols: u16,
    rows: u16,
    main: []Cell,
    alt: []Cell,
    using_alt: bool = false,
    /// Lines that scrolled off the top of the main screen, oldest first (each `cols` wide when kept).
    history: std.ArrayList([]Cell) = .empty,

    x: u16 = 0,
    y: u16 = 0,
    wrap_next: bool = false,
    saved: struct { x: u16 = 0, y: u16 = 0, pen: Cell = .{} } = .{},
    pen: Cell = .{},
    top: u16 = 0,
    bottom: u16 = 0,
    cursor_visible: bool = true,
    autowrap: bool = true,
    line_drawing: bool = false,
    /// Programs asking for the arrow keys as ESC O A (DECCKM).
    app_cursor: bool = false,
    /// Rows changed since the last draw.
    dirty: []bool,

    state: enum { ground, esc, csi, osc, osc_esc, charset } = .ground,
    params: [max_params]u32 = @splat(0),
    nparams: usize = 0,
    private: u8 = 0,
    osc: [256]u8 = undefined,
    osc_len: usize = 0,
    utf8: [4]u8 = undefined,
    utf8_len: u3 = 0,
    utf8_need: u3 = 0,

    /// What the terminal answers the program (to write back to it).
    reply: [64]u8 = undefined,
    reply_len: usize = 0,
    title: [128]u8 = undefined,
    title_len: usize = 0,
    title_changed: bool = false,

    pub fn init(cols: u16, rows: u16) ?Term {
        const main_cells = gpa.alloc(Cell, @as(usize, cols) * rows) catch return null;
        const alt_cells = gpa.alloc(Cell, @as(usize, cols) * rows) catch return null;
        const dirty = gpa.alloc(bool, rows) catch return null;
        @memset(main_cells, blank);
        @memset(alt_cells, blank);
        @memset(dirty, true);
        return .{ .cols = cols, .rows = rows, .main = main_cells, .alt = alt_cells, .dirty = dirty, .bottom = rows - 1 };
    }

    pub fn screen(t: *Term) []Cell {
        return if (t.using_alt) t.alt else t.main;
    }

    pub fn cell(t: *Term, x: usize, y: usize) *Cell {
        return &t.screen()[y * t.cols + x];
    }

    /// A row of what's shown, `back` lines scrolled back into the history.
    pub fn viewRow(t: *Term, y: usize, back: usize) []const Cell {
        if (back > y) {
            const h = t.history.items;
            const i = h.len - (back - y);
            const line = h[i];
            return line[0..@min(line.len, t.cols)];
        }
        const row = y - back;
        return t.screen()[row * t.cols ..][0..t.cols];
    }

    pub fn markAll(t: *Term) void {
        @memset(t.dirty, true);
    }

    /// Changes the size, keeping the text at the top left (and the cursor on it).
    pub fn resize(t: *Term, cols: u16, rows: u16) void {
        if (cols == t.cols and rows == t.rows) return;
        if (cols == 0 or rows == 0) return;
        const main_cells = gpa.alloc(Cell, @as(usize, cols) * rows) catch return;
        const alt_cells = gpa.alloc(Cell, @as(usize, cols) * rows) catch return;
        const dirty = gpa.alloc(bool, rows) catch return;
        @memset(main_cells, blank);
        @memset(alt_cells, blank);
        // Keep the bottom of the main screen when it shrinks (where the prompt is).
        const drop: u16 = if (t.y >= rows) t.y - rows + 1 else 0;
        for (0..@min(rows, t.rows - drop)) |y| {
            const n = @min(cols, t.cols);
            @memcpy(main_cells[y * cols ..][0..n], t.main[(y + drop) * t.cols ..][0..n]);
            @memcpy(alt_cells[y * cols ..][0..n], t.alt[(y + drop) * t.cols ..][0..n]);
        }
        for (0..drop) |y| t.keep(t.main[y * t.cols ..][0..t.cols]);
        gpa.free(t.main);
        gpa.free(t.alt);
        gpa.free(t.dirty);
        t.main = main_cells;
        t.alt = alt_cells;
        t.dirty = dirty;
        t.cols = cols;
        t.rows = rows;
        t.y -= drop;
        t.x = @min(t.x, cols - 1);
        t.y = @min(t.y, rows - 1);
        t.top = 0;
        t.bottom = rows - 1;
        t.wrap_next = false;
        t.markAll();
    }

    fn keep(t: *Term, row: []const Cell) void {
        const line = gpa.dupe(Cell, row) catch return;
        if (t.history.items.len >= scrollback_max) {
            gpa.free(t.history.orderedRemove(0));
        }
        t.history.append(gpa, line) catch gpa.free(line);
    }

    fn answer(t: *Term, s: []const u8) void {
        if (t.reply_len + s.len > t.reply.len) return;
        @memcpy(t.reply[t.reply_len..][0..s.len], s);
        t.reply_len += s.len;
    }

    /// Takes what the terminal has to say back to the program.
    pub fn takeReply(t: *Term) []const u8 {
        const r = t.reply[0..t.reply_len];
        t.reply_len = 0;
        return r;
    }

    pub fn titleText(t: *const Term) []const u8 {
        return t.title[0..t.title_len];
    }

    /// Writes the program's output into the grid.
    pub fn feed(t: *Term, bytes: []const u8) void {
        for (bytes) |b| t.byte(b);
    }

    fn byte(t: *Term, b: u8) void {
        switch (t.state) {
            .ground => t.ground(b),
            .esc => t.escape(b),
            .csi => t.csiByte(b),
            .osc => switch (b) {
                7 => t.endOsc(),
                0x1b => t.state = .osc_esc,
                else => if (t.osc_len < t.osc.len) {
                    t.osc[t.osc_len] = b;
                    t.osc_len += 1;
                },
            },
            .osc_esc => {
                t.endOsc(); // ESC \ ends it
                if (b != '\\') t.byte(b);
            },
            .charset => {
                t.line_drawing = b == '0';
                t.state = .ground;
            },
        }
    }

    fn ground(t: *Term, b: u8) void {
        if (t.utf8_need > 0) {
            if (b & 0xc0 == 0x80) {
                t.utf8[t.utf8_len] = b;
                t.utf8_len += 1;
                if (t.utf8_len == t.utf8_need) {
                    t.utf8_need = 0;
                    const cp = std.unicode.utf8Decode(t.utf8[0..t.utf8_len]) catch 0xfffd;
                    t.put(cp);
                }
                return;
            }
            t.utf8_need = 0;
            t.put(0xfffd);
        }
        switch (b) {
            0x1b => {
                t.state = .esc;
            },
            '\r' => {
                t.x = 0;
                t.wrap_next = false;
            },
            '\n', 0x0b, 0x0c => t.lineFeed(),
            8 => {
                if (t.x > 0) t.x -= 1;
                t.wrap_next = false;
            },
            '\t' => {
                t.x = @min(t.cols - 1, (t.x / 8 + 1) * 8);
                t.wrap_next = false;
            },
            7, 0, 0x0e, 0x0f => {}, // bell, shifts
            0x20...0x7e => t.put(if (t.line_drawing) lineDrawing(b) else b),
            0x7f => {},
            0xc0...0xdf => t.startUtf8(b, 2),
            0xe0...0xef => t.startUtf8(b, 3),
            0xf0...0xf7 => t.startUtf8(b, 4),
            else => {},
        }
    }

    fn startUtf8(t: *Term, b: u8, need: u3) void {
        t.utf8[0] = b;
        t.utf8_len = 1;
        t.utf8_need = need;
    }

    fn put(t: *Term, ch: u21) void {
        if (t.wrap_next) {
            if (t.autowrap) {
                t.x = 0;
                t.lineFeed();
            }
            t.wrap_next = false;
        }
        const c = t.cell(t.x, t.y);
        c.* = t.pen;
        c.ch = ch;
        t.dirty[t.y] = true;
        if (t.x + 1 >= t.cols) t.wrap_next = true else t.x += 1;
    }

    fn lineFeed(t: *Term) void {
        t.wrap_next = false;
        if (t.y == t.bottom) {
            t.scrollUp(t.top, t.bottom, 1);
        } else if (t.y + 1 < t.rows) {
            t.y += 1;
        }
    }

    /// Moves rows top+n..bottom up by n; blank rows come in at the bottom.
    fn scrollUp(t: *Term, top: u16, bottom: u16, n_in: u16) void {
        const s = t.screen();
        const n = @min(n_in, bottom - top + 1);
        if (!t.using_alt and top == 0) {
            for (0..n) |i| t.keep(s[i * t.cols ..][0..t.cols]);
        }
        var y: usize = top;
        while (y + n <= bottom) : (y += 1) {
            @memcpy(s[y * t.cols ..][0..t.cols], s[(y + n) * t.cols ..][0..t.cols]);
        }
        while (y <= bottom) : (y += 1) t.clearRow(y, 0, t.cols);
        for (top..bottom + 1) |r| t.dirty[r] = true;
    }

    fn scrollDown(t: *Term, top: u16, bottom: u16, n_in: u16) void {
        const s = t.screen();
        const n = @min(n_in, bottom - top + 1);
        var y: usize = bottom;
        while (y >= top + n) : (y -= 1) {
            @memcpy(s[y * t.cols ..][0..t.cols], s[(y - n) * t.cols ..][0..t.cols]);
            if (y == 0) break;
        }
        for (top..top + n) |r| t.clearRow(r, 0, t.cols);
        for (top..bottom + 1) |r| t.dirty[r] = true;
    }

    fn clearRow(t: *Term, y: usize, from: usize, to: usize) void {
        var c = blank;
        c.bg = t.pen.bg;
        c.flags = t.pen.flags & plain_bg;
        @memset(t.screen()[y * t.cols + from .. y * t.cols + to], c);
        t.dirty[y] = true;
    }

    fn escape(t: *Term, b: u8) void {
        t.state = .ground;
        switch (b) {
            '[' => {
                t.state = .csi;
                t.nparams = 0;
                t.params = @splat(0);
                t.private = 0;
            },
            ']' => {
                t.state = .osc;
                t.osc_len = 0;
            },
            '(' => t.state = .charset,
            ')', '*', '+' => t.state = .charset, // other sets: read and ignore
            '7' => t.saveCursor(),
            '8' => t.restoreCursor(),
            'D' => t.lineFeed(),
            'E' => {
                t.x = 0;
                t.lineFeed();
            },
            'M' => { // reverse index
                if (t.y == t.top) t.scrollDown(t.top, t.bottom, 1) else if (t.y > 0) t.y -= 1;
            },
            'c' => t.reset(),
            else => {}, // keypad modes and the like
        }
    }

    fn reset(t: *Term) void {
        t.using_alt = false;
        @memset(t.main, blank);
        @memset(t.alt, blank);
        t.x = 0;
        t.y = 0;
        t.pen = .{};
        t.top = 0;
        t.bottom = t.rows - 1;
        t.cursor_visible = true;
        t.autowrap = true;
        t.line_drawing = false;
        t.app_cursor = false;
        t.markAll();
    }

    fn saveCursor(t: *Term) void {
        t.saved = .{ .x = t.x, .y = t.y, .pen = t.pen };
    }

    fn restoreCursor(t: *Term) void {
        t.x = @min(t.saved.x, t.cols - 1);
        t.y = @min(t.saved.y, t.rows - 1);
        t.pen = t.saved.pen;
        t.wrap_next = false;
    }

    fn endOsc(t: *Term) void {
        t.state = .ground;
        const s = t.osc[0..t.osc_len];
        // 0 or 2: the title.
        if (s.len >= 2 and (s[0] == '0' or s[0] == '2') and s[1] == ';') {
            const title = s[2..];
            const n = @min(title.len, t.title.len);
            @memcpy(t.title[0..n], title[0..n]);
            t.title_len = n;
            t.title_changed = true;
        }
    }

    fn param(t: *Term, i: usize, default: u32) u32 {
        if (i >= t.nparams or t.params[i] == 0) return default;
        return t.params[i];
    }

    fn csiByte(t: *Term, b: u8) void {
        switch (b) {
            '0'...'9' => {
                if (t.nparams == 0) t.nparams = 1;
                const p = &t.params[t.nparams - 1];
                p.* = p.* *| 10 +| (b - '0');
            },
            ';', ':' => {
                if (t.nparams == 0) t.nparams = 1;
                if (t.nparams < max_params) t.nparams += 1;
            },
            '?', '>', '=', '<' => t.private = b,
            ' ', '!', '"', '$', '\'' => {}, // intermediates
            0x40...0x7e => {
                t.state = .ground;
                t.csi(b);
            },
            0x1b => t.state = .esc,
            else => {},
        }
    }

    fn csi(t: *Term, final: u8) void {
        const n: u16 = @intCast(@min(t.param(0, 1), 9999));
        const last_col = t.cols - 1;
        const last_row = t.rows - 1;
        if (t.private == '?') {
            if (final == 'h' or final == 'l') t.modes(final == 'h');
            return;
        }
        if (t.private != 0) {
            if (final == 'c' and t.private == '>') t.answer("\x1b[>0;0;0c");
            return;
        }
        switch (final) {
            'A' => t.y = if (t.y >= t.top and t.y - t.top >= n) t.y - n else if (t.y >= t.top) t.top else t.y -| n,
            'B', 'e' => t.y = if (t.y <= t.bottom) @min(t.bottom, t.y + n) else @min(last_row, t.y + n),
            'C', 'a' => t.x = @min(last_col, t.x + n),
            'D' => t.x -|= n,
            'E' => {
                t.y = @min(t.bottom, t.y + n);
                t.x = 0;
            },
            'F' => {
                t.y = @max(t.top, t.y -| n);
                t.x = 0;
            },
            'G', '`' => t.x = @min(last_col, n - 1),
            'd' => t.y = @min(last_row, n - 1),
            'H', 'f' => {
                t.y = @intCast(@min(last_row, t.param(0, 1) - 1));
                t.x = @intCast(@min(last_col, t.param(1, 1) - 1));
            },
            'J' => {
                const mode = t.param(0, 0);
                if (mode == 0) {
                    t.clearRow(t.y, t.x, t.cols);
                    for (t.y + 1..t.rows) |y| t.clearRow(y, 0, t.cols);
                } else if (mode == 1) {
                    for (0..t.y) |y| t.clearRow(y, 0, t.cols);
                    t.clearRow(t.y, 0, @as(usize, t.x) + 1);
                } else {
                    for (0..t.rows) |y| t.clearRow(y, 0, t.cols);
                    if (mode == 3) {
                        for (t.history.items) |line| gpa.free(line);
                        t.history.clearRetainingCapacity();
                    }
                }
            },
            'K' => switch (t.param(0, 0)) {
                0 => t.clearRow(t.y, t.x, t.cols),
                1 => t.clearRow(t.y, 0, @as(usize, t.x) + 1),
                else => t.clearRow(t.y, 0, t.cols),
            },
            'X' => t.clearRow(t.y, t.x, @min(t.cols, @as(usize, t.x) + n)),
            'L' => if (t.y >= t.top and t.y <= t.bottom) t.scrollDown(t.y, t.bottom, n),
            'M' => if (t.y >= t.top and t.y <= t.bottom) t.scrollUp(t.y, t.bottom, n),
            'S' => t.scrollUp(t.top, t.bottom, n),
            'T' => t.scrollDown(t.top, t.bottom, n),
            'P' => { // delete characters
                const row = t.screen()[@as(usize, t.y) * t.cols ..][0..t.cols];
                const k = @min(n, t.cols - t.x);
                std.mem.copyForwards(Cell, row[t.x .. t.cols - k], row[t.x + k ..]);
                t.clearRow(t.y, t.cols - k, t.cols);
            },
            '@' => { // insert blanks
                const row = t.screen()[@as(usize, t.y) * t.cols ..][0..t.cols];
                const k = @min(n, t.cols - t.x);
                std.mem.copyBackwards(Cell, row[t.x + k ..], row[t.x .. t.cols - k]);
                t.clearRow(t.y, t.x, @as(usize, t.x) + k);
            },
            'm' => t.sgr(),
            'r' => {
                const top: u16 = @intCast(@min(last_row, t.param(0, 1) - 1));
                const bottom: u16 = @intCast(@min(last_row, t.param(1, t.rows) - 1));
                if (top < bottom) {
                    t.top = top;
                    t.bottom = bottom;
                }
                t.x = 0;
                t.y = 0;
            },
            's' => t.saveCursor(),
            'u' => t.restoreCursor(),
            'n' => if (t.param(0, 0) == 6) {
                var buf: [24]u8 = undefined;
                t.answer(std.fmt.bufPrint(&buf, "\x1b[{d};{d}R", .{ t.y + 1, t.x + 1 }) catch "");
            } else if (t.param(0, 0) == 5) t.answer("\x1b[0n"),
            'c' => t.answer("\x1b[?1;2c"),
            't' => {}, // window operations
            else => {},
        }
        t.wrap_next = false;
    }

    fn modes(t: *Term, on: bool) void {
        for (t.params[0..@max(t.nparams, 1)]) |p| switch (p) {
            1 => t.app_cursor = on,
            7 => t.autowrap = on,
            25 => {
                t.cursor_visible = on;
                t.dirty[t.y] = true;
            },
            47, 1047, 1049 => if (on != t.using_alt) {
                if (on) {
                    if (p == 1049) t.saveCursor();
                    t.using_alt = true;
                    @memset(t.alt, blank);
                } else {
                    t.using_alt = false;
                    if (p == 1049) t.restoreCursor();
                }
                t.markAll();
            },
            else => {},
        };
    }

    fn sgr(t: *Term) void {
        if (t.nparams == 0) {
            t.pen = .{};
            return;
        }
        var i: usize = 0;
        while (i < t.nparams) : (i += 1) {
            const p = t.params[i];
            switch (p) {
                0 => t.pen = .{},
                1 => t.pen.flags |= bold,
                2 => t.pen.flags |= dim,
                4 => t.pen.flags |= underline,
                7 => t.pen.flags |= reverse,
                22 => t.pen.flags &= ~(bold | dim),
                24 => t.pen.flags &= ~underline,
                27 => t.pen.flags &= ~reverse,
                30...37 => t.pen.fg = palette[p - 30],
                39 => t.pen.fg = default_fg,
                40...47 => {
                    t.pen.bg = palette[p - 40];
                    t.pen.flags &= ~plain_bg;
                },
                49 => {
                    t.pen.bg = default_bg;
                    t.pen.flags |= plain_bg;
                },
                90...97 => t.pen.fg = palette[p - 90 + 8],
                100...107 => {
                    t.pen.bg = palette[p - 100 + 8];
                    t.pen.flags &= ~plain_bg;
                },
                38, 48 => {
                    // 38;5;N (256 colors) or 38;2;R;G;B; 48 for the background.
                    var color: ?u32 = null;
                    if (i + 2 < t.nparams and t.params[i + 1] == 5) {
                        color = color256(t.params[i + 2]);
                        i += 2;
                    } else if (i + 4 < t.nparams and t.params[i + 1] == 2) {
                        color = @as(u32, @min(t.params[i + 2], 255)) << 16 | @as(u32, @min(t.params[i + 3], 255)) << 8 | @min(t.params[i + 4], 255);
                        i += 4;
                    }
                    if (color) |c| {
                        if (p == 38) t.pen.fg = c else {
                            t.pen.bg = c;
                            t.pen.flags &= ~plain_bg;
                        }
                    }
                },
                else => {},
            }
        }
    }
};

fn color256(n: u32) u32 {
    if (n < 16) return palette[n];
    if (n < 232) {
        const i = n - 16;
        const levels = [6]u32{ 0, 95, 135, 175, 215, 255 };
        return levels[i / 36] << 16 | levels[(i / 6) % 6] << 8 | levels[i % 6];
    }
    if (n < 256) {
        const v = 8 + (n - 232) * 10;
        return v << 16 | v << 8 | v;
    }
    return default_fg;
}

/// DEC special graphics: what `ESC ( 0` turns letters into (boxes and lines).
fn lineDrawing(b: u8) u21 {
    return switch (b) {
        'j' => 0x2518,
        'k' => 0x2510,
        'l' => 0x250c,
        'm' => 0x2514,
        'n' => 0x253c,
        'q' => 0x2500,
        't' => 0x251c,
        'u' => 0x2524,
        'v' => 0x2534,
        'w' => 0x252c,
        'x' => 0x2502,
        'a' => 0x2592,
        '`' => 0x25c6,
        'f' => 0x00b0,
        'g' => 0x00b1,
        '~' => 0x00b7,
        'o' => 0x23ba,
        's' => 0x23bd,
        'y' => 0x2264,
        'z' => 0x2265,
        '{' => 0x03c0,
        '|' => 0x2260,
        '}' => 0x00a3,
        else => b,
    };
}

test "text, wrapping and scrolling" {
    var t = Term.init(4, 2).?;
    t.feed("abcdefgh");
    try std.testing.expectEqual(@as(u21, 'e'), t.cell(0, 1).ch);
    t.feed("\r\nxy");
    try std.testing.expectEqual(@as(u21, 'x'), t.cell(0, 1).ch);
    try std.testing.expectEqual(@as(usize, 1), t.history.items.len);
    try std.testing.expectEqual(@as(u21, 'e'), t.cell(0, 0).ch);
    t.feed("\x1b[H\x1b[2J");
    try std.testing.expectEqual(@as(u21, ' '), t.cell(0, 0).ch);
    t.feed("\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;1R", t.takeReply());
    t.feed("\x1b[1;31mR\x1b[0m\x1b[38;5;196mS\x1b[38;2;1;2;3mT");
    try std.testing.expectEqual(palette[1], t.cell(0, 0).fg);
    try std.testing.expectEqual(@as(u32, 0xff0000), t.cell(1, 0).fg);
    try std.testing.expectEqual(@as(u32, 0x010203), t.cell(2, 0).fg);
    t.feed("\x1b[?1049h");
    try std.testing.expect(t.using_alt);
    t.feed("\x1b[H\x1b(0q\x1b(B");
    try std.testing.expectEqual(@as(u21, 0x2500), t.cell(0, 0).ch);
    t.feed("\x1b[?1049l\xc3\xa9");
    try std.testing.expect(!t.using_alt);
    try std.testing.expectEqual(@as(u21, 0xe9), t.cell(3, 0).ch);
    t.resize(6, 3);
    try std.testing.expectEqual(@as(u16, 6), t.cols);
}
