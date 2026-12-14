//! The toolkit's windows on Wayland: inside Lumen (or any compositor), a gui.Window is an
//! xdg-shell window drawn in shared memory, and the compositor's pointer and keyboard events come
//! back as the toolkit's own Events. window.zig picks this when $WAYLAND_DISPLAY is set.
//!
//! Each window is its own connection (simple, and allowed): its socket is the window's fd, so
//! programs that poll it alongside other files keep working.

const std = @import("std");
const sys = @import("../sys.zig");
const rt = @import("../rt.zig");
const os = @import("../wayland/os.zig");
const wire = @import("../wayland/wire.zig");
const window = @import("window.zig");
const Canvas = @import("canvas.zig").Canvas;
const Rect = @import("canvas.zig").Rect;
const Event = window.Event;
const Key = window.Key;

const gpa = std.heap.page_allocator;

/// Whether windows should be Wayland windows.
pub fn wanted() bool {
    if (rt.getenv("GUI_BACKEND")) |b| if (std.mem.eql(u8, b, "window")) return false;
    return rt.getenv("WAYLAND_DISPLAY") != null;
}

pub const Wl = struct {
    conn: wire.Conn,
    next_id: u32 = 2,
    registry: u32 = 0,
    compositor: u32 = 0,
    shm: u32 = 0,
    wm_base: u32 = 0,
    seat: u32 = 0,
    output: u32 = 0,
    deco_mgr: u32 = 0,
    pointer_id: u32 = 0,
    keyboard_id: u32 = 0,
    surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    sync_id: u32 = 0,
    sync_done: bool = false,

    pool: u32 = 0,
    buffer: u32 = 0,
    mem: ?[*]u8 = null,
    mem_fd: i32 = -1,
    buf_w: u32 = 0,
    buf_h: u32 = 0,

    configured: bool = false,
    want_w: i32 = 0,
    want_h: i32 = 0,
    screen_w: u32 = 1280,
    screen_h: u32 = 800,
    px: i32 = 0,
    py: i32 = 0,
    shift: bool = false,
    ctrl: bool = false,
    closed: bool = false,

    events: [64]Event = undefined,
    head: usize = 0,
    count: usize = 0,

    fn newId(w: *Wl) u32 {
        const id = w.next_id;
        w.next_id += 1;
        return id;
    }

    /// Opens a window. Null if there's no compositor, or it lacks what windows need.
    pub fn open(title: []const u8, w: u32, h: u32) ?*Wl {
        const dir = rt.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
        const name = rt.getenv("WAYLAND_DISPLAY") orelse return null;
        var path_buf: [128]u8 = undefined;
        const path = if (name.len > 0 and name[0] == '/') name else std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name }) catch return null;
        const fd = os.connectUnix(path) orelse return null;
        const self = gpa.create(Wl) catch {
            sys.close(fd);
            return null;
        };
        self.* = .{ .conn = .{ .fd = fd } };
        const c = &self.conn;

        self.registry = self.newId();
        c.begin(1, 1); // get_registry
        c.put(self.registry);
        c.end();
        if (!self.roundtrip()) return self.fail();
        if (self.compositor == 0 or self.shm == 0 or self.wm_base == 0) return self.fail();
        if (!self.roundtrip()) return self.fail(); // seat capabilities, output mode

        self.surface = self.newId();
        c.begin(self.compositor, 0);
        c.put(self.surface);
        c.end();
        self.xdg_surface = self.newId();
        c.begin(self.wm_base, 2);
        c.put(self.xdg_surface);
        c.put(self.surface);
        c.end();
        self.toplevel = self.newId();
        c.begin(self.xdg_surface, 1);
        c.put(self.toplevel);
        c.end();
        self.setTitle(title);
        c.begin(self.toplevel, 3); // set_app_id
        var app_id: [96]u8 = undefined;
        c.putString(std.fmt.bufPrint(&app_id, "kite.{s}", .{title}) catch "kite");
        c.end();
        if (self.deco_mgr != 0) {
            const deco = self.newId();
            c.begin(self.deco_mgr, 1);
            c.put(deco);
            c.put(self.toplevel);
            c.end();
            c.begin(deco, 1); // set_mode: server side (Lumen draws the title bar)
            c.put(2);
            c.end();
        }
        // No larger than the screen, with room for the panel and the title bar.
        self.want_w = @intCast(@min(w, @max(200, self.screen_w -| 8)));
        self.want_h = @intCast(@min(h, @max(200, self.screen_h -| 76)));
        c.begin(self.surface, 6); // commit: asks for the first configure
        c.end();
        // Wait (up to two seconds) for it.
        var waited: u32 = 0;
        while (!self.configured and !self.closed and waited < 20) : (waited += 1) {
            if (!self.pump(100)) return self.fail();
        }
        if (!self.configured) return self.fail();
        // The opening configure isn't news to the program.
        self.count = 0;
        return self;
    }

    fn fail(self: *Wl) ?*Wl {
        sys.close(self.conn.fd);
        gpa.destroy(self);
        return null;
    }

    /// The size the compositor asked for, or the program's own.
    pub fn size(self: *const Wl, w: u32, h: u32) [2]u32 {
        return .{ if (self.want_w > 0) @intCast(self.want_w) else w, if (self.want_h > 0) @intCast(self.want_h) else h };
    }

    fn roundtrip(self: *Wl) bool {
        self.sync_id = self.newId();
        self.sync_done = false;
        self.conn.begin(1, 0);
        self.conn.put(self.sync_id);
        self.conn.end();
        var waited: u32 = 0;
        while (!self.sync_done and waited < 50) : (waited += 1) {
            if (!self.pump(100)) return false;
        }
        return self.sync_done;
    }

    /// Sends what's queued, waits up to `timeout_ms` (-1: forever) for events and handles them.
    /// False if the compositor went away.
    pub fn pump(self: *Wl, timeout_ms: i32) bool {
        self.conn.flush();
        if (self.conn.broken) return false;
        var pfd = [1]os.PollFd{.{ .fd = self.conn.fd, .events = os.POLLIN }};
        if (os.poll(&pfd, timeout_ms) == 0) return true;
        if (!self.conn.receive()) return false;
        while (self.conn.next()) |m| self.handle(m);
        self.conn.flush();
        return !self.conn.broken;
    }

    fn push(self: *Wl, e: Event) void {
        if (self.count == self.events.len) return;
        self.events[(self.head + self.count) % self.events.len] = e;
        self.count += 1;
    }

    pub fn take(self: *Wl) ?Event {
        if (self.count == 0) return null;
        const e = self.events[self.head];
        self.head = (self.head + 1) % self.events.len;
        self.count -= 1;
        return e;
    }

    fn handle(self: *Wl, m: wire.Message) void {
        var a = wire.Args{ .body = m.body, .conn = &self.conn };
        const c = &self.conn;
        const obj = m.object;
        if (obj == 1) {
            if (m.opcode == 0) { // error
                _ = a.uint();
                _ = a.uint();
                rt.err.print("gui: Wayland error: {s}\n", .{a.string()});
                rt.err.flush();
                self.closed = true;
            }
        } else if (obj == self.registry) {
            if (m.opcode != 0) return;
            const name = a.uint();
            const iface = a.string();
            const version = a.uint();
            const binds = [_]struct { iface: []const u8, version: u32, field: *u32 }{
                .{ .iface = "wl_compositor", .version = 4, .field = &self.compositor },
                .{ .iface = "wl_shm", .version = 1, .field = &self.shm },
                .{ .iface = "xdg_wm_base", .version = 2, .field = &self.wm_base },
                .{ .iface = "wl_seat", .version = 5, .field = &self.seat },
                .{ .iface = "wl_output", .version = 2, .field = &self.output },
                .{ .iface = "zxdg_decoration_manager_v1", .version = 1, .field = &self.deco_mgr },
            };
            for (binds) |b| {
                if (!std.mem.eql(u8, iface, b.iface) or b.field.* != 0) continue;
                b.field.* = self.newId();
                c.begin(self.registry, 0);
                c.put(name);
                c.putString(b.iface);
                c.put(@min(version, b.version));
                c.put(b.field.*);
                c.end();
            }
        } else if (obj == self.sync_id) {
            self.sync_done = true;
        } else if (obj == self.wm_base) {
            if (m.opcode == 0) { // ping
                const serial = a.uint();
                c.begin(self.wm_base, 3);
                c.put(serial);
                c.end();
            }
        } else if (obj == self.seat) {
            if (m.opcode != 0) return;
            const caps = a.uint();
            if (caps & 1 != 0 and self.pointer_id == 0) {
                self.pointer_id = self.newId();
                c.begin(self.seat, 0);
                c.put(self.pointer_id);
                c.end();
            }
            if (caps & 2 != 0 and self.keyboard_id == 0) {
                self.keyboard_id = self.newId();
                c.begin(self.seat, 1);
                c.put(self.keyboard_id);
                c.end();
            }
        } else if (obj == self.output) {
            if (m.opcode == 1) { // mode
                const flags = a.uint();
                const w = a.int();
                const h = a.int();
                if (flags & 1 != 0 and w > 0 and h > 0) {
                    self.screen_w = @intCast(w);
                    self.screen_h = @intCast(h);
                }
            }
        } else if (obj == self.xdg_surface) {
            if (m.opcode == 0) { // configure
                const serial = a.uint();
                c.begin(self.xdg_surface, 4); // ack_configure
                c.put(serial);
                c.end();
                self.configured = true;
                if (self.want_w > 0 and self.want_h > 0) self.push(.{ .resize = .{ .w = @intCast(self.want_w), .h = @intCast(self.want_h) } });
            }
        } else if (obj == self.toplevel) {
            switch (m.opcode) {
                0 => { // configure
                    const w = a.int();
                    const h = a.int();
                    if (w > 0 and h > 0) {
                        self.want_w = w;
                        self.want_h = h;
                    }
                },
                1 => self.closed = true, // close
                else => {},
            }
        } else if (obj == self.pointer_id) {
            self.pointerEvent(m.opcode, &a);
        } else if (obj == self.keyboard_id) {
            self.keyboardEvent(m.opcode, &a);
        }
    }

    fn pointerEvent(self: *Wl, opcode: u16, a: *wire.Args) void {
        switch (opcode) {
            0 => { // enter
                _ = a.uint();
                _ = a.uint();
                self.px = a.int() >> 8;
                self.py = a.int() >> 8;
                self.push(.{ .motion = .{ .x = self.px, .y = self.py } });
            },
            1 => self.push(.leave),
            2 => { // motion
                _ = a.uint();
                self.px = a.int() >> 8;
                self.py = a.int() >> 8;
                self.push(.{ .motion = .{ .x = self.px, .y = self.py } });
            },
            3 => { // button
                _ = a.uint();
                _ = a.uint();
                const button: u8 = switch (a.uint()) {
                    0x110 => 1,
                    0x111 => 2,
                    0x112 => 3,
                    else => return,
                };
                const pressed = a.uint() == 1;
                if (pressed) {
                    self.push(.{ .press = .{ .x = self.px, .y = self.py, .button = button } });
                } else {
                    self.push(.{ .release = .{ .x = self.px, .y = self.py, .button = button } });
                }
            },
            4 => { // axis
                _ = a.uint();
                if (a.uint() != 0) return; // horizontal
                const v = @divTrunc(a.int(), 256);
                const steps: i32 = if (v > 0) @max(1, @divTrunc(v, 10)) else @min(-1, @divTrunc(v, 10));
                self.push(.{ .scroll = .{ .x = self.px, .y = self.py, .steps = steps } });
            },
            else => {}, // frame, axis source/stop/discrete
        }
    }

    fn keyboardEvent(self: *Wl, opcode: u16, a: *wire.Args) void {
        switch (opcode) {
            0 => { // keymap: the toolkit reads a US keyboard itself
                _ = a.uint();
                const fd = a.fd();
                if (fd >= 0) sys.close(fd);
            },
            1 => self.push(.{ .focus = true }),
            2 => self.push(.{ .focus = false }),
            3 => { // key
                _ = a.uint();
                _ = a.uint();
                const key = a.uint();
                if (a.uint() != 1) return; // only presses, as the kernel reports them
                const code = translate(key, self.shift, self.ctrl) orelse return;
                self.push(.{ .key = .{ .code = code, .shift = self.shift, .ctrl = self.ctrl } });
            },
            4 => { // modifiers
                _ = a.uint();
                const mods = a.uint();
                self.shift = mods & 1 != 0;
                self.ctrl = mods & 4 != 0;
            },
            else => {},
        }
    }

    pub fn setTitle(self: *Wl, title: []const u8) void {
        self.conn.begin(self.toplevel, 2);
        self.conn.putString(title);
        self.conn.end();
        self.conn.flush();
    }

    /// Shows part of the canvas.
    pub fn present(self: *Wl, canvas: *const Canvas, r: Rect) void {
        if (!self.configured or self.closed) return;
        if (self.buf_w != canvas.w or self.buf_h != canvas.h) {
            if (!self.makeBuffer(canvas.w, canvas.h)) return;
        }
        const mem = self.mem orelse return;
        const dst: [*]u32 = @ptrCast(@alignCast(mem));
        var y = r.y;
        while (y < r.bottom()) : (y += 1) {
            const at = @as(usize, @intCast(y)) * canvas.w + @as(usize, @intCast(r.x));
            @memcpy(dst[at..][0..@intCast(r.w)], canvas.pixels[at..][0..@intCast(r.w)]);
        }
        const c = &self.conn;
        c.begin(self.surface, 1); // attach
        c.put(self.buffer);
        c.putInt(0);
        c.putInt(0);
        c.end();
        c.begin(self.surface, 9); // damage_buffer
        c.putInt(r.x);
        c.putInt(r.y);
        c.putInt(r.w);
        c.putInt(r.h);
        c.end();
        c.begin(self.surface, 6); // commit
        c.end();
        c.flush();
    }

    fn makeBuffer(self: *Wl, w: u32, h: u32) bool {
        self.dropBuffer();
        const len = @as(usize, w) * h * 4;
        const fd = os.memfd("gui-window", len) orelse return false;
        self.mem = os.mmap(len, os.PROT_READ | os.PROT_WRITE, fd) orelse {
            sys.close(fd);
            return false;
        };
        self.mem_fd = fd;
        self.buf_w = w;
        self.buf_h = h;
        const c = &self.conn;
        self.pool = self.newId();
        c.begin(self.shm, 0); // create_pool
        c.put(self.pool);
        // The compositor gets its own copy of the file; this one stays for mapping.
        const dup = sys.check(sys.syscall1(32, @bitCast(@as(isize, fd)))); // dup
        c.putFd(switch (dup) {
            .ok => |n| @intCast(n),
            .err => return false,
        });
        c.putInt(@intCast(len));
        c.end();
        self.buffer = self.newId();
        c.begin(self.pool, 0); // create_buffer: XRGB8888, which is the canvas's own format
        c.put(self.buffer);
        c.putInt(0);
        c.putInt(@intCast(w));
        c.putInt(@intCast(h));
        c.putInt(@intCast(w * 4));
        c.put(1);
        c.end();
        return true;
    }

    fn dropBuffer(self: *Wl) void {
        if (self.mem == null) return;
        const c = &self.conn;
        c.begin(self.buffer, 0);
        c.end();
        c.begin(self.pool, 1);
        c.end();
        os.munmap(self.mem.?, @as(usize, self.buf_w) * self.buf_h * 4);
        sys.close(self.mem_fd);
        self.mem = null;
        self.buf_w = 0;
        self.buf_h = 0;
    }

    pub fn close(self: *Wl) void {
        self.dropBuffer();
        const c = &self.conn;
        c.begin(self.toplevel, 0);
        c.end();
        c.begin(self.xdg_surface, 0);
        c.end();
        c.begin(self.surface, 0);
        c.end();
        c.flush();
        sys.close(c.fd);
        gpa.destroy(self);
    }
};

/// A Linux key code as the toolkit's key (a character, or one of Key's codes), as the kernel's
/// keyboard driver would report it: Ctrl+letter as 1..26.
fn translate(key: u32, shift: bool, ctrl: bool) ?u32 {
    const lower = "\x00\x1b1234567890-=\x08\tqwertyuiop[]\r\x00asdfghjkl;'`\x00\\zxcvbnm,./\x00*\x00 ";
    const upper = "\x00\x1b!@#$%^&*()_+\x08\tQWERTYUIOP{}\r\x00ASDFGHJKL:\"~\x00|ZXCVBNM<>?\x00*\x00 ";
    return switch (key) {
        0...57 => {
            const ch: u32 = if (shift) upper[key] else lower[key];
            if (ch == 0) return null;
            if (ctrl and ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z'))) return (ch | 0x20) - 'a' + 1;
            return ch;
        },
        96 => 13, // keypad Enter
        111 => 127,
        103 => Key.up,
        108 => Key.down,
        106 => Key.right,
        105 => Key.left,
        102 => Key.home,
        107 => Key.end,
        104 => Key.page_up,
        109 => Key.page_down,
        59...68 => Key.f1 + key - 59,
        87 => Key.f1 + 10,
        else => null,
    };
}
