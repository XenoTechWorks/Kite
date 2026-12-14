//! A line editor for fresh at a terminal: the arrow keys move along the line and go back through
//! what was typed before (kept in ~/.fresh_history, so it's still there after a restart).
//!
//!     Up, Down (Ctrl+P, Ctrl+N)       earlier and later lines
//!     Left, Right (Ctrl+B, Ctrl+F)    along the line; with Ctrl, a word at a time
//!     Home, End (Ctrl+A, Ctrl+E)      to the start or the end
//!     Backspace, Delete               the character before or under the cursor
//!     Ctrl+U, Ctrl+K, Ctrl+W          take away up to the cursor, from it, the word before it
//!     Ctrl+L                          clear the screen
//!     Ctrl+C                          start the line again;  Ctrl+D on an empty line: exit
//!
//! While a line is typed the terminal is in raw mode (no echo, keys one at a time); it's put back
//! the way it was before the line is handed over, so programs start with the terminal as usual.
//! The line is taken to fit on one row of the screen.

const std = @import("std");
const rt = @import("rt.zig");
const sys = rt.sys;

const gpa = std.heap.page_allocator;

const TCGETS: usize = 0x5401;
const TCSETS: usize = 0x5402;
const ICANON: u32 = 0o2;
const ECHO: u32 = 0o10;
const ISIG: u32 = 0o1;
const IEXTEN: u32 = 0o100000;
const VTIME: usize = 5;
const VMIN: usize = 6;

/// Lines kept (in memory, and in the file when it's tidied at start).
const keep = 1000;

var text: std.ArrayList(u8) = .empty; // every line, one after another
var starts: std.ArrayList(usize) = .empty; // where each starts in `text`
var path_buf: [600]u8 = undefined;
var path: ?[:0]const u8 = null;

/// Bytes read past the end of a line (typed ahead, or pasted), for the next one.
var pending: [512]u8 = undefined;
var pending_at: usize = 0;
var pending_len: usize = 0;

fn entry(i: usize) []const u8 {
    const end = if (i + 1 < starts.items.len) starts.items[i + 1] else text.items.len;
    return text.items[starts.items[i]..end];
}

fn add(line: []const u8) void {
    starts.append(gpa, text.items.len) catch return;
    text.appendSlice(gpa, line) catch {
        _ = starts.pop();
    };
}

/// Loads the history kept in `file` (under $HOME), and keeps new lines there.
pub fn init(home: ?[]const u8, file: []const u8) void {
    const h = home orelse return;
    path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ h, file }, 0) catch return;
    const fd: i32 = switch (sys.open(path.?, sys.O_RDONLY, 0)) {
        .ok => |fd| @intCast(fd),
        .err => return,
    };
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) switch (sys.read(fd, &chunk)) {
        .ok => |n| {
            if (n == 0) break;
            data.appendSlice(gpa, chunk[0..n]) catch break;
        },
        .err => break,
    };
    sys.close(fd);
    var lines = std.mem.splitScalar(u8, data.items, '\n');
    var count: usize = 0;
    while (lines.next()) |l| if (l.len > 0) {
        count += 1;
    };
    var skip = if (count > keep) count - keep else 0;
    lines.reset();
    while (lines.next()) |l| {
        if (l.len == 0) continue;
        if (skip > 0) {
            skip -= 1;
            continue;
        }
        add(l);
    }
    // Grown long: write back only what's kept.
    if (count > keep * 2) {
        const out: i32 = switch (sys.open(path.?, sys.O_WRONLY | sys.O_TRUNC | sys.O_CREAT, 0o600)) {
            .ok => |out| @intCast(out),
            .err => return,
        };
        for (0..starts.items.len) |i| {
            rt.writeAll(out, entry(i));
            rt.writeAll(out, "\n");
        }
        sys.close(out);
    }
}

fn remember(line: []const u8) void {
    if (line.len == 0) return;
    if (starts.items.len > 0 and std.mem.eql(u8, entry(starts.items.len - 1), line)) return;
    add(line);
    const p = path orelse return;
    const fd: i32 = switch (sys.open(p, sys.O_WRONLY | sys.O_APPEND | sys.O_CREAT, 0o600)) {
        .ok => |fd| @intCast(fd),
        .err => return,
    };
    rt.writeAll(fd, line);
    rt.writeAll(fd, "\n");
    sys.close(fd);
}

// ---- the terminal ----

fn getTermios(t: *[60]u8) bool {
    return sys.Result.of(sys.syscall3(sys.nr.ioctl, 0, TCGETS, @intFromPtr(t))) == .ok;
}

fn setTermios(t: *const [60]u8) void {
    _ = sys.syscall3(sys.nr.ioctl, 0, TCSETS, @intFromPtr(t));
}

/// The next byte typed; null at the end of input or an error.
fn nextByte() ?u8 {
    while (pending_at == pending_len) {
        switch (sys.read(0, &pending)) {
            .ok => |n| {
                if (n == 0) return null;
                pending_at = 0;
                pending_len = n;
            },
            .err => |e| if (e != sys.EINTR) return null,
        }
    }
    const b = pending[pending_at];
    pending_at += 1;
    return b;
}

fn isCont(b: u8) bool {
    return b & 0xC0 == 0x80;
}

/// How many columns `s` takes: one per character (UTF-8 continuation bytes take none).
fn columns(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (!isCont(b)) n += 1;
    }
    return n;
}

fn left(n: usize) void {
    if (n > 0) rt.out.print("\x1b[{d}D", .{n});
}

const Line = struct {
    buf: []u8,
    len: usize = 0,
    cur: usize = 0,

    fn slice(l: *const Line) []const u8 {
        return l.buf[0..l.len];
    }

    /// Draws the line again from byte `from` (at or before both the cursor the screen has, `was`,
    /// and the new one), clearing what's after it, and puts the cursor where it is now.
    fn redraw(l: *Line, was: usize, from: usize) void {
        left(columns(l.buf[from..was]));
        rt.out.write(l.buf[from..l.len]);
        rt.out.write("\x1b[K");
        left(columns(l.buf[l.cur..l.len]));
    }

    fn set(l: *Line, s: []const u8) void {
        const was = l.cur;
        const n = @min(s.len, l.buf.len);
        @memcpy(l.buf[0..n], s[0..n]);
        l.len = n;
        l.cur = n;
        l.redraw(was, 0);
    }

    fn insert(l: *Line, b: u8) void {
        if (l.len == l.buf.len) return;
        std.mem.copyBackwards(u8, l.buf[l.cur + 1 .. l.len + 1], l.buf[l.cur..l.len]);
        l.buf[l.cur] = b;
        l.len += 1;
        l.cur += 1;
        if (l.cur == l.len) return rt.out.write(l.buf[l.cur - 1 .. l.cur]);
        // Mid-line: draw the rest again once the whole character is in (a UTF-8 one comes a
        // byte at a time).
        const start = charStart(l.buf, l.cur - 1);
        const lead = l.buf[start];
        const size: usize = if (lead < 0xC0) 1 else if (lead < 0xE0) 2 else if (lead < 0xF0) 3 else 4;
        if (l.cur - start < size) return;
        rt.out.write(l.buf[start..l.len]);
        left(columns(l.buf[l.cur..l.len]));
    }

    /// Takes away bytes [a, b) (a is at or before the cursor) and puts the cursor at a.
    fn cut(l: *Line, a: usize, b: usize) void {
        if (a >= b) return;
        const was = l.cur;
        std.mem.copyForwards(u8, l.buf[a .. l.len - (b - a)], l.buf[b..l.len]);
        l.len -= b - a;
        l.cur = a;
        l.redraw(was, a);
    }

    fn moveTo(l: *Line, to: usize) void {
        if (to < l.cur) left(columns(l.buf[to..l.cur]));
        if (to > l.cur) rt.out.print("\x1b[{d}C", .{columns(l.buf[l.cur..to])});
        l.cur = to;
    }

    fn prevChar(l: *const Line, at: usize) usize {
        if (at == 0) return 0;
        return charStart(l.buf, at - 1);
    }

    fn nextChar(l: *const Line, at: usize) usize {
        if (at >= l.len) return l.len;
        var i = at + 1;
        while (i < l.len and isCont(l.buf[i])) i += 1;
        return i;
    }

    fn prevWord(l: *const Line, at: usize) usize {
        var i = at;
        while (i > 0 and l.buf[i - 1] == ' ') i -= 1;
        while (i > 0 and l.buf[i - 1] != ' ') i -= 1;
        return i;
    }

    fn nextWord(l: *const Line, at: usize) usize {
        var i = at;
        while (i < l.len and l.buf[i] == ' ') i += 1;
        while (i < l.len and l.buf[i] != ' ') i += 1;
        return i;
    }
};

fn charStart(buf: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and isCont(buf[i])) i -= 1;
    return i;
}

/// Reads one line into `buf`, ending it with '\n'; returns its length with the '\n', or null at
/// the end of input (Ctrl+D on an empty line). `prompt` draws the prompt again (after Ctrl+L
/// or Ctrl+C); it's already on the screen when this is called.
pub fn readLine(buf: []u8, prompt: *const fn () void) ?usize {
    var saved: [60]u8 = undefined;
    if (!getTermios(&saved)) return null;
    var raw = saved;
    const lflag = std.mem.readInt(u32, raw[12..16], .little) & ~(ICANON | ECHO | ISIG | IEXTEN);
    std.mem.writeInt(u32, raw[12..16], lflag, .little);
    raw[17 + VMIN] = 1;
    raw[17 + VTIME] = 0;
    setTermios(&raw);
    defer setTermios(&saved);

    var line = Line{ .buf = buf[0 .. buf.len - 1] };
    // Where in the history we are: starts.len is the line being typed (kept in `draft`).
    var at = starts.items.len;
    var draft: std.ArrayList(u8) = .empty;
    defer draft.deinit(gpa);

    while (true) {
        rt.out.flush();
        const b = nextByte() orelse {
            if (line.len == 0) return null;
            break;
        };
        switch (b) {
            '\r', '\n' => break,
            0x7f, 0x08 => line.cut(line.prevChar(line.cur), line.cur),
            0x01 => line.moveTo(0),
            0x05 => line.moveTo(line.len),
            0x02 => line.moveTo(line.prevChar(line.cur)),
            0x06 => line.moveTo(line.nextChar(line.cur)),
            0x10 => history(&line, &at, &draft, true),
            0x0e => history(&line, &at, &draft, false),
            0x15 => line.cut(0, line.cur),
            0x0b => line.cut(line.cur, line.len),
            0x17 => line.cut(line.prevWord(line.cur), line.cur),
            0x04 => {
                if (line.len == 0) {
                    return null;
                }
                line.cut(line.cur, line.nextChar(line.cur));
            },
            0x03 => {
                rt.out.write("^C\n");
                prompt();
                line.len = 0;
                line.cur = 0;
                at = starts.items.len;
            },
            0x0c => {
                rt.out.write("\x1b[H\x1b[2J");
                prompt();
                const cur = line.cur;
                line.cur = line.len;
                rt.out.write(line.slice());
                line.moveTo(cur);
            },
            0x1b => escape(&line, &at, &draft),
            else => if (b >= 0x20) line.insert(b),
        }
    }
    rt.out.write("\n");
    rt.out.flush();
    remember(line.slice());
    buf[line.len] = '\n';
    return line.len + 1;
}

fn history(line: *Line, at: *usize, draft: *std.ArrayList(u8), back: bool) void {
    const count = starts.items.len;
    if (back) {
        if (at.* == 0) return;
        if (at.* == count) {
            draft.clearRetainingCapacity();
            draft.appendSlice(gpa, line.slice()) catch {};
        }
        at.* -= 1;
        line.set(entry(at.*));
    } else {
        if (at.* >= count) return;
        at.* += 1;
        line.set(if (at.* == count) draft.items else entry(at.*));
    }
}

/// After ESC: CSI (ESC [ params final) or SS3 (ESC O final) keys.
fn escape(line: *Line, at: *usize, draft: *std.ArrayList(u8)) void {
    const kind = nextByte() orelse return;
    if (kind != '[' and kind != 'O') return;
    var params: [4]u32 = .{ 0, 0, 0, 0 };
    var count: usize = 0;
    var final: u8 = 0;
    while (nextByte()) |c| {
        if (c >= '0' and c <= '9') {
            if (count == 0) count = 1;
            params[count - 1] = params[count - 1] *| 10 +| (c - '0');
        } else if (c == ';') {
            if (count == 0) count = 1;
            if (count < params.len) count += 1;
        } else {
            final = c;
            break;
        }
    }
    // Ctrl (modifier 5) with an arrow: a word at a time.
    const ctrl = count >= 2 and params[1] == 5;
    switch (final) {
        'A' => history(line, at, draft, true),
        'B' => history(line, at, draft, false),
        'C' => line.moveTo(if (ctrl) line.nextWord(line.cur) else line.nextChar(line.cur)),
        'D' => line.moveTo(if (ctrl) line.prevWord(line.cur) else line.prevChar(line.cur)),
        'H' => line.moveTo(0),
        'F' => line.moveTo(line.len),
        '~' => switch (params[0]) {
            1, 7 => line.moveTo(0),
            4, 8 => line.moveTo(line.len),
            3 => line.cut(line.cur, line.nextChar(line.cur)),
            else => {},
        },
        else => {},
    }
}
