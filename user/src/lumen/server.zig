//! Lumen's Wayland server: the clients and their objects, surfaces and windows, putting them all
//! on the screen, and sending them the pointer and keyboard.
//!
//! Interfaces: wl_display, wl_registry, wl_callback, wl_compositor, wl_surface, wl_region,
//! wl_subcompositor/wl_subsurface, wl_shm/wl_shm_pool/wl_buffer, wl_output, wl_seat, wl_pointer,
//! wl_keyboard, wl_data_device_manager (copy and paste, through the kernel's /dev/clipboard, so
//! Wayland apps share it with everything else), xdg_wm_base, xdg_positioner,
//! xdg_surface, xdg_toplevel, xdg_popup, zxdg_decoration_manager_v1 (Lumen draws the title bar
//! of any window that asks; others draw their own), zwlr_layer_shell_v1 (panels, docks, menus
//! fixed to an edge of the screen) and zwlr_foreign_toplevel_manager_v1 (a panel's list of windows,
//! which it can bring forward, minimize, maximize and close).
//!
//! Pixels are copied out of the client's buffer when it commits, and the buffer is released at
//! once, so a client can't change what's on screen behind Lumen's back.

const std = @import("std");
const sys = @import("../lib/sys.zig");
const gui = @import("../lib/gui.zig");
const os = @import("../lib/wayland/os.zig");
const wire = @import("../lib/wayland/wire.zig");
const keys = @import("keys.zig");

const gpa = std.heap.page_allocator;
const Rect = gui.Rect;

// ---- the screen, set up by main ----

pub var canvas: *gui.Canvas = undefined;
pub var present: *const fn (Rect) void = undefined;
pub var font: ?*gui.Font = null;

pub const title_h = 30;
const border = 1;
/// How far outside a decorated window's frame the pointer can grab an edge to resize it.
const grip = 5;

const background_top = 0x24324f;
const background_bottom = 0x0e1220;
var frame_colors = gui.FrameColors.of(false, 0x4d6488);

/// The title bars' colors: dark or light, the window in front tinted with the accent color.
pub fn setTheme(light: bool, accent: u32) void {
    frame_colors = gui.FrameColors.of(light, accent);
    damageAll();
}

// ---- globals ----

const Kind = enum {
    display,
    registry,
    callback,
    compositor,
    surface,
    region,
    subcompositor,
    subsurface,
    shm,
    pool,
    buffer,
    output,
    seat,
    pointer,
    keyboard,
    touch,
    data_device_manager,
    data_device,
    data_source,
    wm_base,
    positioner,
    xdg_surface,
    toplevel,
    popup,
    deco_manager,
    decoration,
    layer_shell,
    layer_surface,
    toplevel_manager,
    toplevel_handle,
    data_offer,
};

const Global = struct { kind: Kind, name: []const u8, version: u32 };
const globals = [_]Global{
    .{ .kind = .compositor, .name = "wl_compositor", .version = 4 },
    .{ .kind = .subcompositor, .name = "wl_subcompositor", .version = 1 },
    .{ .kind = .shm, .name = "wl_shm", .version = 1 },
    .{ .kind = .output, .name = "wl_output", .version = 3 },
    .{ .kind = .seat, .name = "wl_seat", .version = 5 },
    .{ .kind = .data_device_manager, .name = "wl_data_device_manager", .version = 3 },
    .{ .kind = .wm_base, .name = "xdg_wm_base", .version = 2 },
    .{ .kind = .deco_manager, .name = "zxdg_decoration_manager_v1", .version = 1 },
    .{ .kind = .layer_shell, .name = "zwlr_layer_shell_v1", .version = 3 },
    .{ .kind = .toplevel_manager, .name = "zwlr_foreign_toplevel_manager_v1", .version = 3 },
};

// ---- clients and their objects ----

const Obj = struct { kind: Kind, version: u32, data: usize = 0 };
const server_id_start: u32 = 0xff000000;

pub const Client = struct {
    conn: wire.Conn,
    objects: std.ArrayList(?Obj) = .empty,
    /// Objects Lumen made for the client (ids from server_id_start up).
    server_objects: std.ArrayList(?Obj) = .empty,
    pointers: [8]u32 = @splat(0),
    keyboards: [8]u32 = @splat(0),
    data_devices: [8]u32 = @splat(0),
    gone: bool = false,

    fn get(c: *Client, id: u32) ?*Obj {
        if (id >= server_id_start) {
            const i = id - server_id_start;
            if (i >= c.server_objects.items.len) return null;
            if (c.server_objects.items[i]) |*o| return o;
            return null;
        }
        if (id >= c.objects.items.len) return null;
        if (c.objects.items[id]) |*o| return o;
        return null;
    }

    fn add(c: *Client, id: u32, obj: Obj) bool {
        if (id == 0 or id >= 0xff000000) return false;
        if (id >= c.objects.items.len) {
            if (id > c.objects.items.len + 4096) return false;
            c.objects.appendNTimes(gpa, null, id + 1 - c.objects.items.len) catch return false;
        }
        if (c.objects.items[id] != null) return false;
        c.objects.items[id] = obj;
        return true;
    }

    /// An object Lumen makes for the client. Its id, or null.
    fn addServer(c: *Client, obj: Obj) ?u32 {
        for (c.server_objects.items, 0..) |slot, i| if (slot == null) {
            c.server_objects.items[i] = obj;
            return server_id_start + @as(u32, @intCast(i));
        };
        c.server_objects.append(gpa, obj) catch return null;
        return server_id_start + @as(u32, @intCast(c.server_objects.items.len - 1));
    }

    /// Forgets an object the client destroyed, and tells it the id is free again (only the
    /// client's own ids: Lumen's are simply forgotten).
    fn remove(c: *Client, id: u32) void {
        if (id >= server_id_start) {
            const i = id - server_id_start;
            if (i < c.server_objects.items.len) c.server_objects.items[i] = null;
            return;
        }
        if (id < c.objects.items.len) c.objects.items[id] = null;
        c.conn.begin(1, 1); // wl_display.delete_id
        c.conn.put(id);
        c.conn.end();
    }
};

fn listAdd(list: *[8]u32, id: u32) void {
    for (list) |*slot| if (slot.* == 0) {
        slot.* = id;
        return;
    };
}

fn listRemove(list: *[8]u32, id: u32) void {
    for (list) |*slot| if (slot.* == id) {
        slot.* = 0;
    };
}

// ---- surfaces, buffers, windows ----

const Pool = struct { fd: i32, map: ?[*]u8, size: usize, refs: u32 };

const Buffer = struct { pool: *Pool, offset: u32, w: u32, h: u32, stride: u32, format: u32 };

const Surface = struct {
    client: *Client,
    id: u32,
    pending_buffer: u32 = 0,
    attached: bool = false,
    pending_frames: [32]u32 = undefined,
    pending_frame_count: usize = 0,
    frames: [32]u32 = undefined,
    frame_count: usize = 0,
    pixels: []u32 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    has_content: bool = false,
    xdg: ?*Xdg = null,
    layer: ?*Layer = null,
    sub: ?*Sub = null,
    children: std.ArrayList(*Sub) = .empty,
    /// Where it takes the pointer (wl_surface.set_input_region): null is everywhere. Clicks
    /// elsewhere go to what's under it (Firefox draws into a subsurface that takes none, so its
    /// window's own surface gets them).
    input: ?[]RegionOp = null,
    pending_input: ?[]RegionOp = null,
    input_changed: bool = false,
};

/// One step of a wl_region: a rectangle added to it or taken out of it, in order.
const RegionOp = struct { r: Rect, add: bool };

const Region = struct { ops: std.ArrayList(RegionOp) = .empty };

fn regionContains(ops: []const RegionOp, x: i32, y: i32) bool {
    var inside = false;
    for (ops) |op| {
        if (op.r.contains(x, y)) inside = op.add;
    }
    return inside;
}

fn freeOps(ops: ?[]RegionOp) void {
    if (ops) |o| gpa.free(o);
}

const Sub = struct { surface: ?*Surface, parent: ?*Surface, x: i32 = 0, y: i32 = 0 };

const Positioner = struct {
    w: i32 = 1,
    h: i32 = 1,
    anchor: Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
    anchor_edge: u32 = 0,
    gravity: u32 = 0,
    dx: i32 = 0,
    dy: i32 = 0,
};

const Role = enum { none, toplevel, popup };

const Xdg = struct {
    surface: ?*Surface,
    client: *Client,
    id: u32,
    role: Role = .none,
    role_id: u32 = 0,
    /// The window's own part of its surface (without the shadows it may draw).
    geom: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    has_geom: bool = false,
    pending_geom: ?Rect = null,
    sent_initial: bool = false,
    acked: bool = false,
    mapped: bool = false,
    placed: bool = false,
    /// Toplevel: where the window's part is on the screen. Popup: relative to its parent's part.
    x: i32 = 0,
    y: i32 = 0,
    /// The size Lumen asked for (0: the client picks).
    want_w: i32 = 0,
    want_h: i32 = 0,
    title: [96]u8 = undefined,
    title_len: usize = 0,
    app_id: [64]u8 = undefined,
    app_id_len: usize = 0,
    minimized: bool = false,
    /// Panels have been told about it (zwlr_foreign_toplevel).
    announced: bool = false,
    ssd: bool = false,
    deco_id: u32 = 0,
    activated: bool = false,
    maximized: bool = false,
    resizing: bool = false,
    restore: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    min_w: i32 = 0,
    min_h: i32 = 0,
    parent: ?*Xdg = null,
    grab: bool = false,

    fn titleText(x: *const Xdg) []const u8 {
        return x.title[0..x.title_len];
    }

    /// The window's part as it is now: the geometry it set, or its whole surface.
    fn part(x: *const Xdg) Rect {
        if (x.has_geom) return x.geom;
        const s = x.surface orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        return .{ .x = 0, .y = 0, .w = @intCast(s.w), .h = @intCast(s.h) };
    }
};

// ---- server state ----

var clients: std.ArrayList(*Client) = .empty;
/// Mapped windows and popups, bottom to top.
var stack: std.ArrayList(*Xdg) = .empty;
var damage: ?Rect = null;
var frames_waiting = false;
var serial_counter: u32 = 1;
var windows_placed: i32 = 0;

var pointer_x: i32 = 0;
var pointer_y: i32 = 0;
var pointer_focus: ?*Surface = null;
var buttons_down: u32 = 0;
var kb_focus: ?*Surface = null;

const Drag = union(enum) {
    none,
    move: struct { x: *Xdg, dx: i32, dy: i32 },
    resize: struct { x: *Xdg, edges: u32, px: i32, py: i32, w: i32, h: i32, right: i32, bottom: i32 },
};
var drag: Drag = .none;

/// A layer surface (zwlr_layer_shell_v1): a panel, dock or menu fixed to edges of the screen.
const Layer = struct {
    surface: ?*Surface,
    client: *Client,
    id: u32,
    /// 0 background, 1 bottom (both under windows), 2 top, 3 overlay (over them).
    layer: u32,
    /// Edges it's fixed to: 1 top, 2 bottom, 4 left, 8 right.
    anchor: u32 = 0,
    /// How much of the screen edge it keeps windows out of.
    exclusive: i32 = 0,
    /// Top, right, bottom, left.
    margin: [4]i32 = .{ 0, 0, 0, 0 },
    /// 0 never takes the keyboard, 1 takes it while shown, 2 when clicked.
    keyboard: u32 = 0,
    want_w: u32 = 0,
    want_h: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    sent_w: i32 = -1,
    sent_h: i32 = -1,
    sent_initial: bool = false,
    acked: bool = false,
    mapped: bool = false,
};
/// Shown layer surfaces, in the order they appeared.
var layers: std.ArrayList(*Layer) = .empty;

/// A panel's handle on one window (zwlr_foreign_toplevel_handle_v1).
const Handle = struct { client: *Client, id: u32, xdg: ?*Xdg };
var handles: std.ArrayList(*Handle) = .empty;
const Manager = struct { client: *Client, id: u32 };
var managers: std.ArrayList(Manager) = .empty;

fn nextSerial() u32 {
    serial_counter +%= 1;
    return serial_counter;
}

fn addDamage(r: Rect) void {
    const a = r.intersect(canvas.bounds());
    if (a.w <= 0 or a.h <= 0) return;
    if (damage) |d| {
        const x0 = @min(d.x, a.x);
        const y0 = @min(d.y, a.y);
        const x1 = @max(d.right(), a.right());
        const y1 = @max(d.bottom(), a.bottom());
        damage = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    } else damage = a;
}

pub fn damageAll() void {
    addDamage(canvas.bounds());
}

// ---- connecting and disconnecting ----

pub fn addClient(fd: i32) void {
    const c = gpa.create(Client) catch {
        sys.close(fd);
        return;
    };
    c.* = .{ .conn = .{ .fd = fd } };
    _ = c.add(1, .{ .kind = .display, .version = 1 });
    clients.append(gpa, c) catch {
        gpa.destroy(c);
        sys.close(fd);
    };
}

pub fn clientList() []*Client {
    return clients.items;
}

/// Reads and handles what a client sent.
pub fn readClient(c: *Client) void {
    if (!c.conn.receive()) {
        c.gone = true;
        return;
    }
    while (!c.gone) {
        const m = c.conn.next() orelse break;
        dispatch(c, m);
    }
    if (c.conn.broken) c.gone = true;
}

/// Sends what's waiting for every client, and drops those that went away.
pub fn flushAll() void {
    var i: usize = 0;
    while (i < clients.items.len) {
        const c = clients.items[i];
        if (!c.gone) c.conn.flush();
        if (c.gone or c.conn.broken) {
            dropClient(c);
            _ = clients.orderedRemove(i);
        } else i += 1;
    }
}

fn dropClient(c: *Client) void {
    // Surfaces first (they reference the rest), then everything else.
    for (c.objects.items) |maybe| {
        const o = maybe orelse continue;
        if (o.kind == .surface) destroySurface(@ptrFromInt(o.data));
    }
    for (c.objects.items) |maybe| {
        const o = maybe orelse continue;
        switch (o.kind) {
            .layer_surface => gpa.destroy(@as(*Layer, @ptrFromInt(o.data))),
            .xdg_surface => destroyXdg(@ptrFromInt(o.data)),
            .pool => unrefPool(@ptrFromInt(o.data)),
            .buffer => {
                const b: *Buffer = @ptrFromInt(o.data);
                unrefPool(b.pool);
                gpa.destroy(b);
            },
            .positioner => gpa.destroy(@as(*Positioner, @ptrFromInt(o.data))),
            .data_source => gpa.destroy(@as(*Source, @ptrFromInt(o.data))),
            .subsurface => gpa.destroy(@as(*Sub, @ptrFromInt(o.data))),
            .region => freeRegion(@ptrFromInt(o.data)),
            else => {},
        }
    }
    for (c.server_objects.items) |maybe| {
        const o = maybe orelse continue;
        if (o.kind == .toplevel_handle) freeHandle(@ptrFromInt(o.data));
    }
    var mi: usize = managers.items.len;
    while (mi > 0) {
        mi -= 1;
        if (managers.items[mi].client == c) _ = managers.orderedRemove(mi);
    }
    for (c.conn.fds[0..c.conn.fd_count]) |fd| sys.close(fd);
    sys.close(c.conn.fd);
    c.objects.deinit(gpa);
    c.server_objects.deinit(gpa);
    gpa.destroy(c);
}

fn protocolError(c: *Client, object: u32, code: u32, message: []const u8) void {
    c.conn.begin(1, 0);
    c.conn.put(object);
    c.conn.put(code);
    c.conn.putString(message);
    c.conn.end();
    c.conn.flush();
    c.gone = true;
}

// ---- requests ----

fn dispatch(c: *Client, m: wire.Message) void {
    // Requests to objects Lumen already destroyed are ignored, as the protocol allows.
    const obj = c.get(m.object) orelse return;
    var a = wire.Args{ .body = m.body, .conn = &c.conn };
    switch (obj.kind) {
        .display => display(c, m.opcode, &a),
        .registry => if (m.opcode == 0) bind(c, &a),
        .compositor => compositor(c, m.opcode, &a),
        .surface => surfaceRequest(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .region => regionRequest(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .subcompositor => subcompositor(c, m.object, m.opcode, &a),
        .subsurface => subsurfaceRequest(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .shm => if (m.opcode == 0) createPool(c, &a),
        .pool => poolRequest(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .buffer => if (m.opcode == 0) {
            const b: *Buffer = @ptrFromInt(obj.data);
            unrefPool(b.pool);
            gpa.destroy(b);
            c.remove(m.object);
        },
        .output => if (m.opcode == 0) c.remove(m.object),
        .seat => seatRequest(c, m.object, m.opcode, &a),
        .pointer => if (m.opcode == 1) {
            listRemove(&c.pointers, m.object);
            c.remove(m.object);
        },
        .keyboard => if (m.opcode == 0) {
            listRemove(&c.keyboards, m.object);
            c.remove(m.object);
        },
        .touch => if (m.opcode == 0) c.remove(m.object),
        .data_device_manager => switch (m.opcode) {
            0 => {
                const sid = a.uint();
                const src = gpa.create(Source) catch return;
                src.* = .{};
                if (!c.add(sid, .{ .kind = .data_source, .version = obj.version, .data = @intFromPtr(src) })) gpa.destroy(src);
            },
            1 => {
                const did = a.uint();
                if (!c.add(did, .{ .kind = .data_device, .version = obj.version })) return;
                listAdd(&c.data_devices, did);
                if (kb_focus) |f| if (f.client == c) offerSelection(c);
            },
            else => {},
        },
        .data_device => switch (m.opcode) {
            1 => { // set_selection
                const sid = a.uint();
                if (sid == 0) return;
                const so = c.get(sid) orelse return;
                if (so.kind == .data_source) takeSelection(c, sid, @ptrFromInt(so.data));
            },
            2 => {
                listRemove(&c.data_devices, m.object);
                c.remove(m.object);
            },
            else => {},
        },
        .data_source => switch (m.opcode) {
            0 => {
                const src: *Source = @ptrFromInt(obj.data);
                const mime = a.string();
                // The first text type offered, preferring UTF-8.
                const text = std.mem.startsWith(u8, mime, "text/plain") or std.mem.eql(u8, mime, "UTF8_STRING") or std.mem.eql(u8, mime, "STRING") or std.mem.eql(u8, mime, "TEXT");
                const better = src.mime_len == 0 or std.mem.eql(u8, mime, "text/plain;charset=utf-8");
                if (text and better and mime.len <= src.mime.len) {
                    @memcpy(src.mime[0..mime.len], mime);
                    src.mime_len = mime.len;
                }
            },
            1 => {
                gpa.destroy(@as(*Source, @ptrFromInt(obj.data)));
                c.remove(m.object);
            },
            else => {},
        },
        .data_offer => switch (m.opcode) {
            1 => { // receive(mime, fd): Lumen writes the clipboard into it
                _ = a.string();
                const fd = a.fd();
                if (fd >= 0) {
                    const text = readClipboard();
                    defer if (text.len > 0) gpa.free(text);
                    var done: usize = 0;
                    while (done < text.len) switch (sys.write(fd, text[done..])) {
                        .ok => |n| done += n,
                        .err => break,
                    };
                    sys.close(fd);
                }
            },
            2 => c.remove(m.object),
            else => {},
        },
        .wm_base => wmBase(c, m.object, m.opcode, &a),
        .positioner => positionerRequest(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .xdg_surface => xdgSurface(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .toplevel => toplevel(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .popup => popupRequest(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .deco_manager => decoManager(c, m.object, m.opcode, &a),
        .decoration => decoration(c, obj, m.object, m.opcode),
        .layer_shell => layerShell(c, m.object, m.opcode, &a),
        .layer_surface => layerSurface(c, @ptrFromInt(obj.data), m.object, m.opcode, &a),
        .toplevel_manager => if (m.opcode == 0) stopManager(c, m.object),
        .toplevel_handle => handleRequest(c, @ptrFromInt(obj.data), m.object, m.opcode),
        .callback => {},
    }
    if (a.bad) protocolError(c, m.object, 1, "bad request arguments");
}

fn display(c: *Client, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => { // sync
            const id = a.uint();
            c.conn.begin(id, 0);
            c.conn.put(nextSerial());
            c.conn.end();
            c.remove(id);
        },
        1 => { // get_registry
            const id = a.uint();
            if (!c.add(id, .{ .kind = .registry, .version = 1 })) return protocolError(c, 1, 0, "bad registry id");
            for (globals, 0..) |g, i| {
                c.conn.begin(id, 0);
                c.conn.put(@intCast(i + 1));
                c.conn.putString(g.name);
                c.conn.put(g.version);
                c.conn.end();
            }
        },
        else => {},
    }
}

fn bind(c: *Client, a: *wire.Args) void {
    const name = a.uint();
    _ = a.string();
    const version = a.uint();
    const id = a.uint();
    if (a.bad) return;
    if (name == 0 or name > globals.len) return protocolError(c, 1, 0, "no such global");
    const g = globals[name - 1];
    const v = @max(1, @min(version, g.version));
    if (!c.add(id, .{ .kind = g.kind, .version = v })) return protocolError(c, 1, 0, "bad bind id");
    switch (g.kind) {
        .shm => for ([_]u32{ 0, 1 }) |format| {
            c.conn.begin(id, 0);
            c.conn.put(format);
            c.conn.end();
        },
        .output => {
            c.conn.begin(id, 0); // geometry
            c.conn.putInt(0);
            c.conn.putInt(0);
            c.conn.putInt(@intCast(canvas.w / 4));
            c.conn.putInt(@intCast(canvas.h / 4));
            c.conn.putInt(0);
            c.conn.putString("Kite");
            c.conn.putString("Screen");
            c.conn.putInt(0);
            c.conn.end();
            c.conn.begin(id, 1); // mode: current and preferred
            c.conn.put(3);
            c.conn.putInt(@intCast(canvas.w));
            c.conn.putInt(@intCast(canvas.h));
            c.conn.putInt(60000);
            c.conn.end();
            if (v >= 2) {
                c.conn.begin(id, 3); // scale
                c.conn.putInt(1);
                c.conn.end();
                c.conn.begin(id, 2); // done
                c.conn.end();
            }
        },
        .seat => {
            c.conn.begin(id, 0); // capabilities: pointer and keyboard
            c.conn.put(3);
            c.conn.end();
            if (v >= 2) {
                c.conn.begin(id, 1);
                c.conn.putString("seat0");
                c.conn.end();
            }
        },
        .toplevel_manager => {
            const m = Manager{ .client = c, .id = id };
            managers.append(gpa, m) catch return;
            for (allToplevels()) |x| if (x) |w| announce(m, w);
        },
        else => {},
    }
}

fn compositor(c: *Client, opcode: u16, a: *wire.Args) void {
    const id = a.uint();
    switch (opcode) {
        0 => {
            const s = gpa.create(Surface) catch return;
            s.* = .{ .client = c, .id = id };
            if (!c.add(id, .{ .kind = .surface, .version = 4, .data = @intFromPtr(s) })) {
                gpa.destroy(s);
                return protocolError(c, 1, 0, "bad surface id");
            }
        },
        1 => {
            const r = gpa.create(Region) catch return;
            r.* = .{};
            if (!c.add(id, .{ .kind = .region, .version = 1, .data = @intFromPtr(r) })) {
                gpa.destroy(r);
                return protocolError(c, 1, 0, "bad region id");
            }
        },
        else => {},
    }
}

fn surfaceRequest(c: *Client, s: *Surface, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            destroySurface(s);
            c.remove(id);
        },
        1 => { // attach
            s.pending_buffer = a.uint();
            s.attached = true;
        },
        3 => { // frame
            const cb = a.uint();
            if (!c.add(cb, .{ .kind = .callback, .version = 1 })) return;
            if (s.pending_frame_count < s.pending_frames.len) {
                s.pending_frames[s.pending_frame_count] = cb;
                s.pending_frame_count += 1;
            } else doneCallback(c, cb);
        },
        5 => { // set_input_region (applied at the next commit)
            const rid = a.uint();
            freeOps(s.pending_input);
            s.pending_input = null;
            if (rid != 0) {
                const ro = c.get(rid) orelse return;
                if (ro.kind != .region) return;
                const r: *Region = @ptrFromInt(ro.data);
                // A copy: the client may destroy the region right after.
                s.pending_input = gpa.dupe(RegionOp, r.ops.items) catch null;
            }
            s.input_changed = true;
        },
        6 => commit(s),
        else => {}, // damage, opaque region, transform, scale, offset
    }
}

fn regionRequest(c: *Client, r: *Region, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            freeRegion(r);
            c.remove(id);
        },
        1, 2 => { // add, subtract
            const x = a.int();
            const y = a.int();
            const w = a.int();
            const h = a.int();
            if (a.bad or w <= 0 or h <= 0) return;
            r.ops.append(gpa, .{ .r = .{ .x = x, .y = y, .w = w, .h = h }, .add = opcode == 1 }) catch {};
        },
        else => {},
    }
}

fn freeRegion(r: *Region) void {
    r.ops.deinit(gpa);
    gpa.destroy(r);
}

fn doneCallback(c: *Client, cb: u32) void {
    c.conn.begin(cb, 0);
    c.conn.put(os.nowMs());
    c.conn.end();
    c.remove(cb);
}

/// Where a surface's top-left corner is on the screen, if it's showing.
fn surfaceOrigin(s: *Surface) ?[2]i32 {
    if (s.layer) |l| return if (l.mapped) .{ l.x, l.y } else null;
    if (s.xdg) |x| {
        if (!x.mapped) return null;
        const o = partOrigin(x);
        const p = x.part();
        return .{ o[0] - p.x, o[1] - p.y };
    }
    if (s.sub) |sub| {
        const parent = sub.parent orelse return null;
        const o = surfaceOrigin(parent) orelse return null;
        return .{ o[0] + sub.x, o[1] + sub.y };
    }
    return null;
}

/// Where a window's part is on the screen.
fn partOrigin(x: *Xdg) [2]i32 {
    if (x.role == .popup) {
        if (x.parent) |p| {
            const o = partOrigin(p);
            return .{ o[0] + x.x, o[1] + x.y };
        }
    }
    return .{ x.x, x.y };
}

/// All the screen a window covers, with its title bar and its subsurfaces.
fn windowBounds(x: *Xdg) Rect {
    const s = x.surface orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const o = surfaceOrigin(s) orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    var r = Rect{ .x = o[0], .y = o[1], .w = @intCast(s.w), .h = @intCast(s.h) };
    if (x.role == .toplevel and x.ssd) {
        const po = partOrigin(x);
        const p = x.part();
        r = unite(r, .{ .x = po[0] - border, .y = po[1] - title_h, .w = p.w + 2 * border, .h = p.h + title_h + border });
    }
    for (s.children.items) |sub| {
        const cs = sub.surface orelse continue;
        r = unite(r, .{ .x = o[0] + sub.x, .y = o[1] + sub.y, .w = @intCast(cs.w), .h = @intCast(cs.h) });
    }
    return r;
}

fn unite(a: Rect, b: Rect) Rect {
    if (b.w <= 0 or b.h <= 0) return a;
    if (a.w <= 0 or a.h <= 0) return b;
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    return .{ .x = x0, .y = y0, .w = @max(a.right(), b.right()) - x0, .h = @max(a.bottom(), b.bottom()) - y0 };
}

/// The window a surface belongs to (through its parents, for subsurfaces).
fn windowOf(s: *Surface) ?*Xdg {
    var cur = s;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        if (cur.xdg) |x| return x;
        const sub = cur.sub orelse return null;
        cur = sub.parent orelse return null;
    }
    return null;
}

fn commit(s: *Surface) void {
    const win = windowOf(s);
    if (win) |x| if (x.mapped) addDamage(windowBounds(x));
    if (s.layer) |l| if (l.mapped) addDamage(layerBounds(l));

    if (s.input_changed) {
        s.input_changed = false;
        freeOps(s.input);
        s.input = s.pending_input;
        s.pending_input = null;
    }
    if (s.attached) {
        s.attached = false;
        const buf_obj = if (s.pending_buffer != 0) s.client.get(s.pending_buffer) else null;
        if (buf_obj != null and buf_obj.?.kind == .buffer) {
            copyBuffer(s, @ptrFromInt(buf_obj.?.data));
            s.client.conn.begin(s.pending_buffer, 0); // wl_buffer.release
            s.client.conn.end();
        } else {
            s.has_content = false;
        }
    }
    for (s.pending_frames[0..s.pending_frame_count]) |cb| {
        if (s.frame_count < s.frames.len) {
            s.frames[s.frame_count] = cb;
            s.frame_count += 1;
        } else doneCallback(s.client, cb);
    }
    s.pending_frame_count = 0;
    frames_waiting = true;

    if (s.xdg) |x| xdgCommit(x);
    if (s.layer) |l| layerCommit(l);
    if (win) |x| if (x.mapped) addDamage(windowBounds(x));
    if (s.layer) |l| if (l.mapped) addDamage(layerBounds(l));
}

fn copyBuffer(s: *Surface, b: *Buffer) void {
    const mem = b.pool.map orelse return;
    const need = @as(usize, b.offset) + @as(usize, b.stride) * b.h;
    if (need > b.pool.size or b.stride < b.w * 4) return;
    if (s.w != b.w or s.h != b.h) {
        const pixels = gpa.alloc(u32, @as(usize, b.w) * b.h) catch return;
        if (s.pixels.len > 0) gpa.free(s.pixels);
        s.pixels = pixels;
        s.w = b.w;
        s.h = b.h;
    }
    const opaque_mask: u32 = if (b.format == 1) 0xff000000 else 0;
    for (0..b.h) |row| {
        const src: [*]align(1) const u32 = @ptrCast(mem + b.offset + row * b.stride);
        const dst = s.pixels[row * b.w ..][0..b.w];
        for (dst, 0..) |*d, i| d.* = src[i] | opaque_mask;
    }
    s.has_content = true;
}

fn destroySurface(s: *Surface) void {
    if (s.layer) |l| {
        unmapLayer(l);
        l.surface = null;
    }
    if (s.xdg) |x| {
        unmap(x);
        x.surface = null;
    }
    if (s.sub) |sub| {
        if (sub.parent) |p| removeChild(p, sub);
        sub.surface = null;
        sub.parent = null;
    }
    for (s.children.items) |sub| sub.parent = null;
    s.children.deinit(gpa);
    for (s.frames[0..s.frame_count]) |cb| doneCallback(s.client, cb);
    for (s.pending_frames[0..s.pending_frame_count]) |cb| doneCallback(s.client, cb);
    if (pointer_focus == s) pointer_focus = null;
    if (kb_focus == s) kb_focus = null;
    if (s.pixels.len > 0) gpa.free(s.pixels);
    freeOps(s.input);
    freeOps(s.pending_input);
    gpa.destroy(s);
}

fn removeChild(p: *Surface, sub: *Sub) void {
    for (p.children.items, 0..) |item, i| if (item == sub) {
        _ = p.children.orderedRemove(i);
        if (windowOf(p)) |x| if (x.mapped) damageAll();
        return;
    };
}

fn subcompositor(c: *Client, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => c.remove(id),
        1 => {
            const new_id = a.uint();
            const so = c.get(a.uint());
            const po = c.get(a.uint());
            if (so == null or po == null or so.?.kind != .surface or po.?.kind != .surface) return protocolError(c, id, 0, "bad subsurface");
            const s: *Surface = @ptrFromInt(so.?.data);
            const p: *Surface = @ptrFromInt(po.?.data);
            const sub = gpa.create(Sub) catch return;
            sub.* = .{ .surface = s, .parent = p };
            if (!c.add(new_id, .{ .kind = .subsurface, .version = 1, .data = @intFromPtr(sub) })) {
                gpa.destroy(sub);
                return protocolError(c, id, 0, "bad subsurface id");
            }
            s.sub = sub;
            p.children.append(gpa, sub) catch {};
        },
        else => {},
    }
}

fn subsurfaceRequest(c: *Client, sub: *Sub, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            if (sub.parent) |p| removeChild(p, sub);
            if (sub.surface) |s| s.sub = null;
            gpa.destroy(sub);
            c.remove(id);
        },
        1 => {
            sub.x = a.int();
            sub.y = a.int();
            damageAll();
        },
        else => {}, // place_above/below, sync/desync: every commit shows at once
    }
}

fn createPool(c: *Client, a: *wire.Args) void {
    const id = a.uint();
    const fd = a.fd();
    const size = a.int();
    if (a.bad) return;
    if (size <= 0) {
        sys.close(fd);
        return protocolError(c, id, 2, "bad pool size");
    }
    const pool = gpa.create(Pool) catch {
        sys.close(fd);
        return;
    };
    pool.* = .{ .fd = fd, .map = os.mmap(@intCast(size), os.PROT_READ, fd), .size = @intCast(size), .refs = 1 };
    if (!c.add(id, .{ .kind = .pool, .version = 1, .data = @intFromPtr(pool) })) {
        unrefPool(pool);
        return protocolError(c, 1, 0, "bad pool id");
    }
}

fn poolRequest(c: *Client, pool: *Pool, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            const new_id = a.uint();
            const offset = a.int();
            const w = a.int();
            const h = a.int();
            const stride = a.int();
            const format = a.uint();
            if (a.bad) return;
            if (offset < 0 or w <= 0 or h <= 0 or stride < w * 4 or format > 1) return protocolError(c, id, 1, "bad buffer");
            const b = gpa.create(Buffer) catch return;
            b.* = .{ .pool = pool, .offset = @intCast(offset), .w = @intCast(w), .h = @intCast(h), .stride = @intCast(stride), .format = format };
            if (!c.add(new_id, .{ .kind = .buffer, .version = 1, .data = @intFromPtr(b) })) {
                gpa.destroy(b);
                return protocolError(c, 1, 0, "bad buffer id");
            }
            pool.refs += 1;
        },
        1 => {
            unrefPool(pool);
            c.remove(id);
        },
        2 => {
            const size = a.int();
            if (size <= 0 or @as(usize, @intCast(size)) < pool.size) return;
            if (pool.map) |m| os.munmap(m, pool.size);
            pool.size = @intCast(size);
            pool.map = os.mmap(pool.size, os.PROT_READ, pool.fd);
        },
        else => {},
    }
}

fn unrefPool(pool: *Pool) void {
    pool.refs -= 1;
    if (pool.refs > 0) return;
    if (pool.map) |m| os.munmap(m, pool.size);
    sys.close(pool.fd);
    gpa.destroy(pool);
}

// ---- the seat ----

fn seatRequest(c: *Client, id: u32, opcode: u16, a: *wire.Args) void {
    const version = c.get(id).?.version;
    switch (opcode) {
        0 => {
            const pid = a.uint();
            if (!c.add(pid, .{ .kind = .pointer, .version = version })) return;
            listAdd(&c.pointers, pid);
        },
        1 => {
            const kid = a.uint();
            if (!c.add(kid, .{ .kind = .keyboard, .version = version })) return;
            listAdd(&c.keyboards, kid);
            if (os.memfdWith("keymap", keys.keymap ++ "\x00")) |fd| {
                c.conn.begin(kid, 0); // keymap: XKB v1
                c.conn.put(1);
                c.conn.putFd(fd);
                c.conn.put(keys.keymap.len + 1);
                c.conn.end();
            }
            if (version >= 4) {
                c.conn.begin(kid, 5); // repeat_info: Lumen sends each key once, already repeated
                c.conn.putInt(0);
                c.conn.putInt(0);
                c.conn.end();
            }
            if (kb_focus) |f| if (f.client == c) keyboardEnter(c, kid, f);
        },
        2 => _ = c.add(a.uint(), .{ .kind = .touch, .version = version }),
        3 => c.remove(id),
        else => {},
    }
}

fn keyboardEnter(c: *Client, kid: u32, s: *Surface) void {
    c.conn.begin(kid, 1);
    c.conn.put(nextSerial());
    c.conn.put(s.id);
    c.conn.putArray(&.{});
    c.conn.end();
    c.conn.begin(kid, 4);
    c.conn.put(nextSerial());
    for (0..4) |_| c.conn.put(0);
    c.conn.end();
}

fn setKeyboardFocus(s: ?*Surface) void {
    if (kb_focus == s) return;
    if (kb_focus) |old| {
        const c = old.client;
        for (c.keyboards) |kid| if (kid != 0) {
            c.conn.begin(kid, 2);
            c.conn.put(nextSerial());
            c.conn.put(old.id);
            c.conn.end();
        };
    }
    kb_focus = s;
    if (s) |new| {
        // What's on the clipboard, before the keyboard (as the protocol asks).
        offerSelection(new.client);
        for (new.client.keyboards) |kid| if (kid != 0) keyboardEnter(new.client, kid, new);
    }
}

// ---- xdg-shell ----

fn wmBase(c: *Client, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => c.remove(id),
        1 => {
            const pid = a.uint();
            const p = gpa.create(Positioner) catch return;
            p.* = .{};
            if (!c.add(pid, .{ .kind = .positioner, .version = 1, .data = @intFromPtr(p) })) gpa.destroy(p);
        },
        2 => {
            const xid = a.uint();
            const so = c.get(a.uint()) orelse return protocolError(c, id, 2, "no surface");
            if (so.kind != .surface) return protocolError(c, id, 2, "not a surface");
            const s: *Surface = @ptrFromInt(so.data);
            if (s.xdg != null) return protocolError(c, id, 2, "surface already has a role");
            const x = gpa.create(Xdg) catch return;
            x.* = .{ .surface = s, .client = c, .id = xid };
            if (!c.add(xid, .{ .kind = .xdg_surface, .version = c.get(id).?.version, .data = @intFromPtr(x) })) {
                gpa.destroy(x);
                return protocolError(c, 1, 0, "bad xdg_surface id");
            }
            s.xdg = x;
        },
        else => {}, // pong
    }
}

fn positionerRequest(c: *Client, p: *Positioner, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            gpa.destroy(p);
            c.remove(id);
        },
        1 => {
            p.w = @max(1, a.int());
            p.h = @max(1, a.int());
        },
        2 => p.anchor = .{ .x = a.int(), .y = a.int(), .w = a.int(), .h = a.int() },
        3 => p.anchor_edge = a.uint(),
        4 => p.gravity = a.uint(),
        6 => {
            p.dx = a.int();
            p.dy = a.int();
        },
        else => {},
    }
}

fn xdgSurface(c: *Client, x: *Xdg, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            destroyXdg(x);
            c.remove(id);
        },
        1 => {
            const tid = a.uint();
            if (x.role != .none) return protocolError(c, id, 1, "already has a role");
            if (!c.add(tid, .{ .kind = .toplevel, .version = c.get(id).?.version, .data = @intFromPtr(x) })) return protocolError(c, 1, 0, "bad toplevel id");
            x.role = .toplevel;
            x.role_id = tid;
        },
        2 => {
            const pid = a.uint();
            const parent_id = a.uint();
            const pos_obj = c.get(a.uint());
            if (x.role != .none) return protocolError(c, id, 1, "already has a role");
            if (pos_obj == null or pos_obj.?.kind != .positioner) return protocolError(c, id, 1, "bad positioner");
            if (!c.add(pid, .{ .kind = .popup, .version = c.get(id).?.version, .data = @intFromPtr(x) })) return protocolError(c, 1, 0, "bad popup id");
            x.role = .popup;
            x.role_id = pid;
            if (c.get(parent_id)) |po| {
                if (po.kind == .xdg_surface) x.parent = @ptrFromInt(po.data);
            }
            place(x, @ptrFromInt(pos_obj.?.data));
        },
        3 => {
            const r = Rect{ .x = a.int(), .y = a.int(), .w = a.int(), .h = a.int() };
            if (r.w > 0 and r.h > 0) x.pending_geom = r;
        },
        4 => x.acked = true,
        else => {},
    }
}

/// Puts a popup where its positioner says, kept on the screen.
fn place(x: *Xdg, p: *const Positioner) void {
    const ax = switch (p.anchor_edge) {
        3, 5, 6 => p.anchor.x,
        4, 7, 8 => p.anchor.x + p.anchor.w,
        else => p.anchor.x + @divTrunc(p.anchor.w, 2),
    };
    const ay = switch (p.anchor_edge) {
        1, 5, 7 => p.anchor.y,
        2, 6, 8 => p.anchor.y + p.anchor.h,
        else => p.anchor.y + @divTrunc(p.anchor.h, 2),
    };
    var px = switch (p.gravity) {
        3, 5, 6 => ax - p.w,
        4, 7, 8 => ax,
        else => ax - @divTrunc(p.w, 2),
    } + p.dx;
    var py = switch (p.gravity) {
        1, 5, 7 => ay - p.h,
        2, 6, 8 => ay,
        else => ay - @divTrunc(p.h, 2),
    } + p.dy;
    if (x.parent) |parent| {
        const o = partOrigin(parent);
        const sw: i32 = @intCast(canvas.w);
        const sh: i32 = @intCast(canvas.h);
        const sx = std.math.clamp(o[0] + px, 0, @max(0, sw - p.w));
        const sy = std.math.clamp(o[1] + py, 0, @max(0, sh - p.h));
        px = sx - o[0];
        py = sy - o[1];
    }
    x.x = px;
    x.y = py;
    x.want_w = p.w;
    x.want_h = p.h;
}

fn sendConfigure(x: *Xdg) void {
    const c = x.client;
    switch (x.role) {
        .toplevel => {
            var states: [3]u32 = undefined;
            var n: usize = 0;
            if (x.maximized) {
                states[n] = 1;
                n += 1;
            }
            if (x.resizing) {
                states[n] = 3;
                n += 1;
            }
            if (x.activated) {
                states[n] = 4;
                n += 1;
            }
            c.conn.begin(x.role_id, 0);
            c.conn.putInt(x.want_w);
            c.conn.putInt(x.want_h);
            c.conn.putArray(std.mem.sliceAsBytes(states[0..n]));
            c.conn.end();
        },
        .popup => {
            c.conn.begin(x.role_id, 0);
            c.conn.putInt(x.x);
            c.conn.putInt(x.y);
            c.conn.putInt(x.want_w);
            c.conn.putInt(x.want_h);
            c.conn.end();
        },
        .none => return,
    }
    c.conn.begin(x.id, 0);
    c.conn.put(nextSerial());
    c.conn.end();
}

fn xdgCommit(x: *Xdg) void {
    if (x.pending_geom) |g| {
        x.geom = g;
        x.has_geom = true;
        x.pending_geom = null;
    }
    if (x.role == .none) return;
    const s = x.surface orelse return;
    if (!x.sent_initial) {
        x.sent_initial = true;
        if (x.role == .toplevel) x.activated = true;
        sendConfigure(x);
        return;
    }
    if (s.has_content and !x.mapped and x.acked) map(x);
    if (!s.has_content and x.mapped) unmap(x);
    switch (drag) {
        .resize => |r| if (r.x == x) {
            const p = x.part();
            if (r.edges & 4 != 0) x.x = r.right - p.w;
            if (r.edges & 1 != 0) x.y = r.bottom - p.h;
        },
        else => {},
    }
}

fn map(x: *Xdg) void {
    x.mapped = true;
    if (x.role == .toplevel and !x.placed) {
        x.placed = true;
        const p = x.part();
        const step = @mod(windows_placed, 8);
        windows_placed += 1;
        const wa = workArea();
        const top: i32 = if (x.ssd) title_h else 0;
        x.x = @max(wa.x, @min(wa.x + @divTrunc(wa.w - p.w, 2) - 96 + step * 32, wa.right() - p.w));
        x.y = @max(wa.y + top, @min(wa.y + @divTrunc(wa.h - p.h, 2) - 64 + step * 32, wa.bottom() - p.h));
    }
    stack.append(gpa, x) catch {};
    addDamage(windowBounds(x));
    if (x.role == .toplevel) {
        if (!x.announced) {
            x.announced = true;
            for (managers.items) |m| announce(m, x);
        }
        focus(x);
    } else if (x.grab) setKeyboardFocus(x.surface);
}

fn unmap(x: *Xdg) void {
    if (!x.mapped) return;
    if (x.role == .toplevel) closeHandles(x);
    hide(x);
    x.mapped = false;
    x.minimized = false;
}

/// Takes a window off the screen (it was unmapped, or minimized), with its popups, and passes the
/// pointer and keyboard on.
fn hide(x: *Xdg) void {
    if (!x.minimized) addDamage(windowBounds(x));
    for (stack.items, 0..) |item, i| if (item == x) {
        _ = stack.orderedRemove(i);
        break;
    };
    // Its popups go with it.
    var i: usize = stack.items.len;
    while (i > 0) {
        i -= 1;
        if (i < stack.items.len and stack.items[i].parent == x) dismiss(stack.items[i]);
    }
    switch (drag) {
        .move => |m| if (m.x == x) {
            drag = .none;
        },
        .resize => |r| if (r.x == x) {
            drag = .none;
        },
        .none => {},
    }
    if (pointer_focus) |pf| if (windowOf(pf) == x) {
        pointer_focus = null;
    };
    if (x.surface != null and kb_focus == x.surface) {
        kb_focus = null;
        // The keyboard goes to the window under it: a popup's parent, or the top window.
        if (x.parent) |p| {
            if (p.mapped) setKeyboardFocus(p.surface) else focusTop();
        } else focusTop();
    }
}

fn focusTop() void {
    var i = stack.items.len;
    while (i > 0) {
        i -= 1;
        if (stack.items[i].role == .toplevel) return focus(stack.items[i]);
    }
    setKeyboardFocus(null);
}

/// A popup goes away (the user clicked elsewhere, or its parent went).
fn dismiss(x: *Xdg) void {
    if (x.role != .popup) return;
    unmap(x);
    x.client.conn.begin(x.role_id, 1); // popup_done
    x.client.conn.end();
}

fn destroyXdg(x: *Xdg) void {
    unmap(x);
    if (x.surface) |s| s.xdg = null;
    if (x.deco_id != 0) {
        if (x.client.get(x.deco_id)) |o| o.data = 0;
    }
    // Popups of this one lose their parent.
    for (x.client.objects.items) |*maybe| {
        if (maybe.*) |*o| if (o.kind == .xdg_surface) {
            const child: *Xdg = @ptrFromInt(o.data);
            if (child.parent == x) {
                child.parent = null;
                if (child.role == .popup) dismiss(child);
            }
        };
    }
    gpa.destroy(x);
}

/// Brings a window to the top and gives it the keyboard.
fn focus(x: *Xdg) void {
    for (stack.items, 0..) |item, i| if (item == x) {
        _ = stack.orderedRemove(i);
        stack.append(gpa, x) catch {};
        addDamage(windowBounds(x));
        break;
    };
    for (stack.items) |other| {
        if (other != x and other.role == .toplevel and other.activated) {
            other.activated = false;
            sendConfigure(other);
            addDamage(windowBounds(other));
            notifyHandles(other, .state);
        }
    }
    if (!x.activated) {
        x.activated = true;
        sendConfigure(x);
        notifyHandles(x, .state);
    }
    setKeyboardFocus(x.surface);
}

/// Minimizing: the window leaves the screen until a panel brings it back.
fn minimize(x: *Xdg) void {
    if (x.role != .toplevel or !x.mapped or x.minimized) return;
    // It's still alive, so it hears that it lost the keyboard.
    const had_keyboard = x.surface != null and kb_focus == x.surface;
    if (had_keyboard) setKeyboardFocus(null);
    hide(x);
    x.minimized = true;
    if (had_keyboard) focusTop();
    if (x.activated) {
        x.activated = false;
        sendConfigure(x);
    }
    notifyHandles(x, .state);
}

fn unminimize(x: *Xdg) void {
    if (!x.minimized) return;
    x.minimized = false;
    stack.append(gpa, x) catch {};
    addDamage(windowBounds(x));
    focus(x);
    notifyHandles(x, .state);
}

fn toplevel(c: *Client, x: *Xdg, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            unmap(x);
            x.role = .none;
            x.role_id = 0;
            c.remove(id);
        },
        2 => {
            const t = a.string();
            const n = @min(t.len, x.title.len);
            @memcpy(x.title[0..n], t[0..n]);
            x.title_len = n;
            if (x.mapped and x.ssd and !x.minimized) addDamage(windowBounds(x));
            notifyHandles(x, .title);
        },
        3 => {
            const t = a.string();
            const n = @min(t.len, x.app_id.len);
            @memcpy(x.app_id[0..n], t[0..n]);
            x.app_id_len = n;
            notifyHandles(x, .title);
        },
        5 => if (buttons_down > 0 and x.mapped) startMove(x),
        6 => {
            _ = a.uint();
            _ = a.uint();
            const edges = a.uint();
            if (buttons_down > 0 and x.mapped) startResize(x, edges);
        },
        8 => {
            x.min_w = a.int();
            x.min_h = a.int();
        },
        9, 11 => setMaximized(x, true),
        10, 12 => setMaximized(x, false),
        13 => minimize(x),
        else => {},
    }
}

fn setMaximized(x: *Xdg, on: bool) void {
    if (x.maximized == on) return;
    x.maximized = on;
    const top: i32 = if (x.ssd) title_h else 0;
    if (on) {
        const p = x.part();
        x.restore = .{ .x = x.x, .y = x.y, .w = p.w, .h = p.h };
        if (x.mapped and !x.minimized) addDamage(windowBounds(x));
        const wa = workArea();
        x.x = wa.x;
        x.y = wa.y + top;
        x.want_w = wa.w;
        x.want_h = wa.h - top;
    } else {
        if (x.mapped) addDamage(windowBounds(x));
        x.x = x.restore.x;
        x.y = x.restore.y;
        x.want_w = x.restore.w;
        x.want_h = x.restore.h;
    }
    if (x.sent_initial) sendConfigure(x);
    notifyHandles(x, .state);
}

fn popupRequest(c: *Client, x: *Xdg, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            unmap(x);
            x.role = .none;
            x.role_id = 0;
            c.remove(id);
        },
        1 => {
            _ = a.uint();
            _ = a.uint();
            x.grab = true;
            if (x.mapped) setKeyboardFocus(x.surface);
        },
        else => {},
    }
}

fn decoManager(c: *Client, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => c.remove(id),
        1 => {
            const did = a.uint();
            const to = c.get(a.uint()) orelse return;
            if (to.kind != .toplevel) return;
            const x: *Xdg = @ptrFromInt(to.data);
            if (!c.add(did, .{ .kind = .decoration, .version = 1, .data = @intFromPtr(x) })) return;
            x.deco_id = did;
            setServerSide(x, did);
        },
        else => {},
    }
}

/// Lumen always draws the title bar for windows that ask about it.
fn setServerSide(x: *Xdg, did: u32) void {
    x.client.conn.begin(did, 0);
    x.client.conn.put(2); // server_side
    x.client.conn.end();
    if (!x.ssd) {
        x.ssd = true;
        if (x.mapped) {
            x.y = @max(x.y, workArea().y + title_h);
            addDamage(windowBounds(x));
        }
        if (x.sent_initial) sendConfigure(x);
    }
}

fn decoration(c: *Client, obj: *Obj, id: u32, opcode: u16) void {
    const x: ?*Xdg = if (obj.data != 0) @ptrFromInt(obj.data) else null;
    switch (opcode) {
        0 => {
            if (x) |w| {
                if (w.mapped) addDamage(windowBounds(w));
                w.ssd = false;
                w.deco_id = 0;
            }
            c.remove(id);
        },
        1, 2 => if (x) |w| setServerSide(w, id),
        else => {},
    }
}

// ---- moving and resizing ----

fn startMove(x: *Xdg) void {
    if (x.role != .toplevel) return;
    if (x.maximized) setMaximized(x, false);
    drag = .{ .move = .{ .x = x, .dx = pointer_x - x.x, .dy = pointer_y - x.y } };
    leavePointer();
}

fn startResize(x: *Xdg, edges: u32) void {
    if (x.role != .toplevel or edges == 0) return;
    const p = x.part();
    drag = .{ .resize = .{ .x = x, .edges = edges, .px = pointer_x, .py = pointer_y, .w = p.w, .h = p.h, .right = x.x + p.w, .bottom = x.y + p.h } };
    x.resizing = true;
    leavePointer();
}

fn dragMotion() void {
    switch (drag) {
        .move => |m| {
            addDamage(windowBounds(m.x));
            m.x.x = pointer_x - m.dx;
            m.x.y = @max(workArea().y + @as(i32, if (m.x.ssd) title_h else 0), pointer_y - m.dy);
            addDamage(windowBounds(m.x));
        },
        .resize => |r| {
            var w = r.w;
            var h = r.h;
            if (r.edges & 8 != 0) w += pointer_x - r.px;
            if (r.edges & 4 != 0) w -= pointer_x - r.px;
            if (r.edges & 2 != 0) h += pointer_y - r.py;
            if (r.edges & 1 != 0) h -= pointer_y - r.py;
            w = @max(@max(r.x.min_w, 120), w);
            h = @max(@max(r.x.min_h, 60), h);
            if (w != r.x.want_w or h != r.x.want_h) {
                r.x.want_w = w;
                r.x.want_h = h;
                sendConfigure(r.x);
            }
        },
        .none => {},
    }
}

fn endDrag() void {
    switch (drag) {
        .resize => |r| {
            r.x.resizing = false;
            sendConfigure(r.x);
        },
        else => {},
    }
    drag = .none;
}

// ---- the pointer ----

const Hit = union(enum) {
    none,
    surface: struct { s: *Surface, lx: i32, ly: i32 },
    title: *Xdg,
    close: *Xdg,
    maximize: *Xdg,
    minimize: *Xdg,
    edge: struct { x: *Xdg, edges: u32 },
};

fn closeButton(x: *Xdg) Rect {
    const o = partOrigin(x);
    const p = x.part();
    return .{ .x = o[0] + p.w - 30, .y = o[1] - title_h + 3, .w = 26, .h = title_h - 6 };
}

fn maximizeButton(x: *Xdg) Rect {
    const r = closeButton(x);
    return .{ .x = r.x - 30, .y = r.y, .w = r.w, .h = r.h };
}

fn minimizeButton(x: *Xdg) Rect {
    const r = closeButton(x);
    return .{ .x = r.x - 60, .y = r.y, .w = r.w, .h = r.h };
}

fn hitSurface(s: *Surface, px: i32, py: i32) ?Hit {
    const o = surfaceOrigin(s) orelse return null;
    var i = s.children.items.len;
    while (i > 0) {
        i -= 1;
        if (s.children.items[i].surface) |cs| {
            if (cs.has_content) if (hitSurface(cs, px, py)) |h| return h;
        }
    }
    if (!s.has_content) return null;
    const r = Rect{ .x = o[0], .y = o[1], .w = @intCast(s.w), .h = @intCast(s.h) };
    if (!r.contains(px, py)) return null;
    if (s.input) |ops| if (!regionContains(ops, px - o[0], py - o[1])) return null;
    // Fully clear pixels (the shadows clients draw around themselves) let clicks through.
    const pixel = s.pixels[@as(usize, @intCast(py - o[1])) * s.w + @as(usize, @intCast(px - o[0]))];
    if (pixel >> 24 == 0 and windowOf(s) != null and windowOf(s).?.has_geom) {
        const x = windowOf(s).?;
        const po = partOrigin(x);
        const p = x.part();
        // ...except near the window's edge, where the client lets you resize.
        const near = Rect{ .x = po[0] - 12, .y = po[1] - 12, .w = p.w + 24, .h = p.h + 24 };
        if (!near.contains(px, py)) return null;
    }
    return .{ .surface = .{ .s = s, .lx = px - o[0], .ly = py - o[1] } };
}

fn hitTest(px: i32, py: i32) Hit {
    if (hitLayers(3, px, py)) |h| return h;
    if (hitLayers(2, px, py)) |h| return h;
    if (hitWindows(px, py)) |h| return h;
    if (hitLayers(1, px, py)) |h| return h;
    if (hitLayers(0, px, py)) |h| return h;
    return .none;
}

fn hitLayers(layer: u32, px: i32, py: i32) ?Hit {
    var i = layers.items.len;
    while (i > 0) {
        i -= 1;
        const l = layers.items[i];
        if (l.layer != layer) continue;
        if (l.surface) |s| if (hitSurface(s, px, py)) |h| return h;
    }
    return null;
}

fn hitWindows(px: i32, py: i32) ?Hit {
    var i = stack.items.len;
    while (i > 0) {
        i -= 1;
        const x = stack.items[i];
        const s = x.surface orelse continue;
        if (x.role == .toplevel and x.ssd) {
            const o = partOrigin(x);
            const p = x.part();
            const frame = Rect{ .x = o[0] - border, .y = o[1] - title_h, .w = p.w + 2 * border, .h = p.h + title_h + border };
            if (closeButton(x).contains(px, py)) return .{ .close = x };
            if (maximizeButton(x).contains(px, py)) return .{ .maximize = x };
            if (minimizeButton(x).contains(px, py)) return .{ .minimize = x };
            if ((Rect{ .x = frame.x, .y = frame.y, .w = frame.w, .h = title_h }).contains(px, py)) {
                if (py < frame.y + 3 and !x.maximized) return .{ .edge = .{ .x = x, .edges = 1 } };
                return .{ .title = x };
            }
            if (hitSurface(s, px, py)) |h| return h;
            if (!x.maximized and frame.inset(-grip).contains(px, py)) {
                var edges: u32 = 0;
                if (py < frame.y + grip) edges |= 1;
                if (py >= frame.bottom() - grip) edges |= 2;
                if (px < frame.x + grip) edges |= 4;
                if (px >= frame.right() - grip) edges |= 8;
                if (edges != 0) return .{ .edge = .{ .x = x, .edges = edges } };
            }
            continue;
        }
        if (hitSurface(s, px, py)) |h| return h;
    }
    return null;
}

fn leavePointer() void {
    const old = pointer_focus orelse return;
    const c = old.client;
    for (c.pointers) |pid| if (pid != 0) {
        c.conn.begin(pid, 1);
        c.conn.put(nextSerial());
        c.conn.put(old.id);
        c.conn.end();
        pointerFrame(c, pid);
    };
    pointer_focus = null;
}

fn pointerFrame(c: *Client, pid: u32) void {
    const o = c.get(pid) orelse return;
    if (o.version >= 5) {
        c.conn.begin(pid, 5);
        c.conn.end();
    }
}

fn localPoint(s: *Surface) [2]i32 {
    const o = surfaceOrigin(s) orelse return .{ 0, 0 };
    return .{ pointer_x - o[0], pointer_y - o[1] };
}

pub fn pointerMotion(px: i32, py: i32) void {
    pointer_x = px;
    pointer_y = py;
    if (drag != .none) return dragMotion();
    if (buttons_down > 0 and pointer_focus != null) return sendMotion(pointer_focus.?);
    const target: ?*Surface = switch (hitTest(px, py)) {
        .surface => |h| h.s,
        else => null,
    };
    if (target != pointer_focus) {
        leavePointer();
        if (target) |s| {
            pointer_focus = s;
            const l = localPoint(s);
            const c = s.client;
            for (c.pointers) |pid| if (pid != 0) {
                c.conn.begin(pid, 0);
                c.conn.put(nextSerial());
                c.conn.put(s.id);
                c.conn.putFixed(l[0]);
                c.conn.putFixed(l[1]);
                c.conn.end();
                pointerFrame(c, pid);
            };
        }
        return;
    }
    if (pointer_focus) |s| sendMotion(s);
}

fn sendMotion(s: *Surface) void {
    const l = localPoint(s);
    const c = s.client;
    for (c.pointers) |pid| if (pid != 0) {
        c.conn.begin(pid, 2);
        c.conn.put(os.nowMs());
        c.conn.putFixed(l[0]);
        c.conn.putFixed(l[1]);
        c.conn.end();
        pointerFrame(c, pid);
    };
}

/// A button went down or up (1 left, 2 right, 3 middle, as the kernel numbers them).
pub fn pointerButton(button: u8, pressed: bool) void {
    if (!pressed and drag != .none) {
        endDrag();
        pointerMotion(pointer_x, pointer_y);
        return;
    }
    if (pressed and buttons_down == 0) {
        const hit = hitTest(pointer_x, pointer_y);
        // A click outside the open menus closes them.
        const hit_window: ?*Xdg = switch (hit) {
            .surface => |h| windowOf(h.s),
            .title, .close, .maximize, .minimize => |x| x,
            .edge => |e| e.x,
            .none => null,
        };
        var i = stack.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= stack.items.len) continue;
            const x = stack.items[i];
            if (x.role == .popup and x.grab and x != hit_window and !isAncestor(x, hit_window)) dismiss(x);
        }
        // Clicking a window brings it forward with the keyboard (clicks inside menus don't).
        if (hit_window) |x| if (x.role == .toplevel) {
            const on_top = stack.items.len > 0 and stack.items[stack.items.len - 1] == x;
            if (!on_top or !x.activated or kb_focus != x.surface) focus(x);
        };
        switch (hit) {
            // A panel or menu that wants the keyboard gets it when clicked.
            .surface => |h| if (h.s.layer) |l| if (l.keyboard != 0) setKeyboardFocus(h.s),
            // Clicking the bare desktop takes the keyboard back from panel menus.
            .none => if (kb_focus) |f| if (f.layer != null) focusTop(),
            else => {},
        }
        switch (hit) {
            .title => |x| if (button == 1) return startMove(x),
            .close => |x| if (button == 1) {
                x.client.conn.begin(x.role_id, 1); // xdg_toplevel.close
                x.client.conn.end();
                return;
            },
            .maximize => |x| if (button == 1) return setMaximized(x, !x.maximized),
            .minimize => |x| if (button == 1) return minimize(x),
            .edge => |e| if (button == 1) return startResize(e.x, e.edges),
            .surface, .none => {},
        }
        pointerMotion(pointer_x, pointer_y);
    }
    if (pressed) buttons_down += 1 else if (buttons_down > 0) buttons_down -= 1;
    const s = pointer_focus orelse return;
    const c = s.client;
    const code: u32 = switch (button) {
        1 => 0x110,
        2 => 0x111,
        3 => 0x112,
        else => 0x110 + @as(u32, button),
    };
    for (c.pointers) |pid| if (pid != 0) {
        c.conn.begin(pid, 3);
        c.conn.put(nextSerial());
        c.conn.put(os.nowMs());
        c.conn.put(code);
        c.conn.put(@intFromBool(pressed));
        c.conn.end();
        pointerFrame(c, pid);
    };
    if (!pressed and buttons_down == 0) pointerMotion(pointer_x, pointer_y);
}

/// Is `a` a popup opened (directly or not) from `w`'s window, or the other way round?
fn isAncestor(a: *Xdg, w: ?*Xdg) bool {
    const target = w orelse return false;
    var cur: ?*Xdg = target.parent;
    while (cur) |p| : (cur = p.parent) if (p == a) return true;
    return false;
}

/// The wheel turned `steps` (down is positive).
pub fn pointerScroll(steps: i32) void {
    const s = pointer_focus orelse return;
    const c = s.client;
    for (c.pointers) |pid| if (pid != 0) {
        const v = c.get(pid).?.version;
        if (v >= 5) {
            c.conn.begin(pid, 6); // axis_source: wheel
            c.conn.put(0);
            c.conn.end();
            c.conn.begin(pid, 8); // axis_discrete
            c.conn.put(0);
            c.conn.putInt(steps);
            c.conn.end();
        }
        c.conn.begin(pid, 4);
        c.conn.put(os.nowMs());
        c.conn.put(0); // vertical
        c.conn.putFixed(steps * 10);
        c.conn.end();
        pointerFrame(c, pid);
    };
}

// ---- the keyboard ----

pub fn key(code: u32, shift: bool, ctrl: bool) void {
    const s = kb_focus orelse return;
    const ch = if (ctrl) keys.unctrl(code) else code;
    const k = keys.fromChar(ch) orelse return;
    var mods: u32 = 0;
    if (shift or k.shift) mods |= keys.mod_shift;
    if (ctrl) mods |= keys.mod_ctrl;
    const c = s.client;
    for (c.keyboards) |kid| if (kid != 0) {
        if (mods != 0) sendModifiers(c, kid, mods);
        for ([_]u32{ 1, 0 }) |state| {
            c.conn.begin(kid, 3);
            c.conn.put(nextSerial());
            c.conn.put(os.nowMs());
            c.conn.put(k.code);
            c.conn.put(state);
            c.conn.end();
        }
        if (mods != 0) sendModifiers(c, kid, 0);
    };
}

fn sendModifiers(c: *Client, kid: u32, mods: u32) void {
    c.conn.begin(kid, 4);
    c.conn.put(nextSerial());
    c.conn.put(mods);
    c.conn.put(0);
    c.conn.put(0);
    c.conn.put(0);
    c.conn.end();
}

// ---- drawing ----

/// Whether there's something to draw or frame callbacks to answer.
pub fn wantsFrame() bool {
    return damage != null or frames_waiting;
}

/// Redraws what changed, shows it, and tells clients it's a good time to draw their next frame.
pub fn draw() void {
    if (damage) |d| {
        canvas.clip = d;
        drawBackground(d);
        drawLayers(0);
        drawLayers(1);
        for (stack.items) |x| drawWindow(x);
        drawLayers(2);
        drawLayers(3);
        canvas.clip = canvas.bounds();
        present(d);
        damage = null;
    }
    if (frames_waiting) {
        frames_waiting = false;
        for (clients.items) |c| {
            for (c.objects.items) |maybe| {
                const o = maybe orelse continue;
                if (o.kind != .surface) continue;
                const s: *Surface = @ptrFromInt(o.data);
                for (s.frames[0..s.frame_count]) |cb| doneCallback(c, cb);
                s.frame_count = 0;
            }
        }
    }
}

/// The wallpaper, as big as the screen (set by main), or null for the plain gradient.
pub var wallpaper: ?*gui.Canvas = null;

fn drawBackground(d: Rect) void {
    if (wallpaper) |w| if (w.w == canvas.w and w.h == canvas.h) {
        var y = d.y;
        while (y < d.bottom()) : (y += 1) {
            const at = @as(usize, @intCast(y)) * canvas.w + @as(usize, @intCast(d.x));
            @memcpy(canvas.pixels[at..][0..@intCast(d.w)], w.pixels[at..][0..@intCast(d.w)]);
        }
        return;
    };
    const h: u32 = @max(1, canvas.h);
    var y = d.y;
    while (y < d.bottom()) : (y += 1) {
        const color = gui.mix(background_top, background_bottom, @intCast(@as(u32, @intCast(y)) * 255 / h));
        @memset(canvas.pixels[@as(usize, @intCast(y)) * canvas.w + @as(usize, @intCast(d.x)) ..][0..@intCast(d.w)], color);
    }
}

fn drawWindow(x: *Xdg) void {
    const s = x.surface orelse return;
    if (x.role == .toplevel and x.ssd) drawFrame(x);
    drawSurface(s);
}

fn drawSurface(s: *Surface) void {
    const o = surfaceOrigin(s) orelse return;
    if (s.has_content) blit(s, o[0], o[1]);
    for (s.children.items) |sub| {
        if (sub.surface) |cs| drawSurface(cs);
    }
}

/// Copies a surface's pixels onto the screen at (ox, oy), blending the see-through ones.
fn blit(s: *Surface, ox: i32, oy: i32) void {
    const r = (Rect{ .x = ox, .y = oy, .w = @intCast(s.w), .h = @intCast(s.h) }).intersect(canvas.clip);
    if (r.w <= 0 or r.h <= 0) return;
    var y = r.y;
    while (y < r.bottom()) : (y += 1) {
        const src = s.pixels[@as(usize, @intCast(y - oy)) * s.w + @as(usize, @intCast(r.x - ox)) ..][0..@intCast(r.w)];
        const dst = canvas.pixels[@as(usize, @intCast(y)) * canvas.w + @as(usize, @intCast(r.x)) ..][0..@intCast(r.w)];
        for (src, dst) |p, *d| {
            const alpha = p >> 24;
            if (alpha == 255) {
                d.* = p & 0xffffff;
            } else if (alpha != 0) {
                d.* = over(p, d.*, alpha);
            } else if (p & 0xffffff != 0) {
                // Premultiplied: fully clear but still adding light.
                d.* = over(p, d.*, 0);
            }
        }
    }
}

/// Premultiplied `src` over `dst`.
fn over(src: u32, dst: u32, alpha: u32) u32 {
    const inv = 255 - alpha;
    const r: u32 = @min(255, ((src >> 16) & 0xff) + ((dst >> 16) & 0xff) * inv / 255);
    const g: u32 = @min(255, ((src >> 8) & 0xff) + ((dst >> 8) & 0xff) * inv / 255);
    const b: u32 = @min(255, (src & 0xff) + (dst & 0xff) * inv / 255);
    return r << 16 | g << 8 | b;
}

fn drawFrame(x: *Xdg) void {
    const o = partOrigin(x);
    const p = x.part();
    const active = x.activated;
    const color: u32 = if (active) frame_colors.active else frame_colors.inactive;
    const frame = Rect{ .x = o[0] - border, .y = o[1] - title_h, .w = p.w + 2 * border, .h = p.h + title_h + border };
    canvas.roundRect(frame, 8, color);
    // Square corners at the bottom, where the window's own content meets the frame.
    canvas.rect(.{ .x = frame.x, .y = o[1], .w = frame.w, .h = p.h + border }, color);
    if (font) |f| {
        var buf: [96]u8 = undefined;
        const room: f32 = @floatFromInt(@max(0, p.w - 90));
        const t = fitText(f, &buf, x.titleText(), 13, room);
        const tw = gui.measure(f, 13, t);
        const tx = @as(f32, @floatFromInt(o[0])) + (@as(f32, @floatFromInt(p.w)) - tw) / 2;
        _ = canvas.text(f, 13, tx, o[1] - 10, t, if (active) frame_colors.title_active else frame_colors.title_inactive);
    }
    const close = closeButton(x);
    const cx: f32 = @floatFromInt(close.x + @divTrunc(close.w, 2));
    const cy: f32 = @floatFromInt(close.y + @divTrunc(close.h, 2));
    canvas.circle(cx, cy, 8, if (active) 0xe5534b else 0x5a606c);
    canvas.line(cx - 3.5, cy - 3.5, cx + 3.5, cy + 3.5, 1.6, 0xffffff);
    canvas.line(cx - 3.5, cy + 3.5, cx + 3.5, cy - 3.5, 1.6, 0xffffff);
    const max = maximizeButton(x);
    const mx: f32 = @floatFromInt(max.x + @divTrunc(max.w, 2));
    canvas.circle(mx, cy, 8, if (active) 0x4b5262 else 0x4a4f5a);
    canvas.roundRectOutline(.{ .x = @as(i32, @intFromFloat(mx)) - 4, .y = @as(i32, @intFromFloat(cy)) - 4, .w = 8, .h = 8 }, 1, 1.4, 0xe6e9ef);
    const min = minimizeButton(x);
    const nx: f32 = @floatFromInt(min.x + @divTrunc(min.w, 2));
    canvas.circle(nx, cy, 8, if (active) 0x4b5262 else 0x4a4f5a);
    canvas.line(nx - 4, cy + 2.5, nx + 4, cy + 2.5, 1.6, 0xe6e9ef);
}

fn drawLayers(layer: u32) void {
    for (layers.items) |l| {
        if (l.layer != layer) continue;
        if (l.surface) |s| drawSurface(s);
    }
}

fn fitText(f: *gui.Font, buf: []u8, s: []const u8, size: f32, width: f32) []const u8 {
    if (gui.measure(f, size, s) <= width) return s;
    var n = @min(s.len, buf.len - 3);
    while (n > 0) : (n -= 1) {
        // Don't cut a character in half.
        if (n < s.len and s[n] & 0xc0 == 0x80) continue;
        @memcpy(buf[0..n], s[0..n]);
        @memcpy(buf[n .. n + 3], "...");
        if (gui.measure(f, size, buf[0 .. n + 3]) <= width) return buf[0 .. n + 3];
    }
    return "";
}

// ---- the work area: the screen without the strips panels keep ----

pub fn workArea() Rect {
    var r = canvas.bounds();
    for (layers.items) |l| {
        if (l.exclusive <= 0) continue;
        const a = l.anchor;
        if (a & 1 != 0 and a & 2 == 0) {
            const e = l.exclusive + l.margin[0];
            r.y += e;
            r.h -= e;
        } else if (a & 2 != 0 and a & 1 == 0) {
            r.h -= l.exclusive + l.margin[2];
        } else if (a & 4 != 0 and a & 8 == 0) {
            const e = l.exclusive + l.margin[3];
            r.x += e;
            r.w -= e;
        } else if (a & 8 != 0 and a & 4 == 0) {
            r.w -= l.exclusive + l.margin[1];
        }
    }
    return r;
}

// ---- layer shell: panels, docks and their menus ----

fn layerShell(c: *Client, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            const lid = a.uint();
            const so = c.get(a.uint());
            _ = a.uint(); // output: there's one
            const layer = a.uint();
            _ = a.string(); // namespace
            if (a.bad) return;
            if (so == null or so.?.kind != .surface) return protocolError(c, id, 0, "not a surface");
            const s: *Surface = @ptrFromInt(so.?.data);
            if (s.xdg != null or s.layer != null) return protocolError(c, id, 0, "surface already has a role");
            const l = gpa.create(Layer) catch return;
            l.* = .{ .surface = s, .client = c, .id = lid, .layer = @min(layer, 3) };
            if (!c.add(lid, .{ .kind = .layer_surface, .version = c.get(id).?.version, .data = @intFromPtr(l) })) {
                gpa.destroy(l);
                return protocolError(c, 1, 0, "bad layer surface id");
            }
            s.layer = l;
        },
        1 => c.remove(id),
        else => {},
    }
}

fn layerSurface(c: *Client, l: *Layer, id: u32, opcode: u16, a: *wire.Args) void {
    switch (opcode) {
        0 => {
            l.want_w = a.uint();
            l.want_h = a.uint();
        },
        1 => l.anchor = a.uint(),
        2 => l.exclusive = a.int(),
        3 => for (&l.margin) |*m| {
            m.* = a.int();
        },
        4 => l.keyboard = a.uint(),
        6 => l.acked = true,
        7 => {
            unmapLayer(l);
            if (l.surface) |s| s.layer = null;
            gpa.destroy(l);
            c.remove(id);
        },
        8 => {
            l.layer = @min(a.uint(), 3);
            if (l.mapped) addDamage(layerBounds(l));
        },
        else => {}, // get_popup, exclusive edge
    }
}

/// The size a layer surface gets: what it asked for, or the screen's width or height between its
/// margins when it's fixed to both opposite edges.
fn layerSize(l: *const Layer) [2]i32 {
    const sw: i32 = @intCast(canvas.w);
    const sh: i32 = @intCast(canvas.h);
    var w: i32 = @intCast(l.want_w);
    var h: i32 = @intCast(l.want_h);
    if (w == 0) w = if (l.anchor & 12 == 12) sw - l.margin[1] - l.margin[3] else 1;
    if (h == 0) h = if (l.anchor & 3 == 3) sh - l.margin[0] - l.margin[2] else 1;
    return .{ @max(1, w), @max(1, h) };
}

fn sendLayerConfigure(l: *Layer) void {
    const size = layerSize(l);
    l.sent_w = size[0];
    l.sent_h = size[1];
    l.client.conn.begin(l.id, 0);
    l.client.conn.put(nextSerial());
    l.client.conn.put(@intCast(size[0]));
    l.client.conn.put(@intCast(size[1]));
    l.client.conn.end();
}

fn layerCommit(l: *Layer) void {
    const s = l.surface orelse return;
    if (!l.sent_initial) {
        l.sent_initial = true;
        sendLayerConfigure(l);
        return;
    }
    const size = layerSize(l);
    if (size[0] != l.sent_w or size[1] != l.sent_h) sendLayerConfigure(l);
    if (s.has_content and l.acked and !l.mapped) {
        l.mapped = true;
        layers.append(gpa, l) catch {};
        if (l.keyboard == 1) setKeyboardFocus(s);
    } else if (!s.has_content and l.mapped) {
        unmapLayer(l);
        return;
    }
    if (l.mapped) placeLayer(l);
}

/// Puts a layer surface against the edges it's fixed to (centered along the others).
fn placeLayer(l: *Layer) void {
    const s = l.surface orelse return;
    const sw: i32 = @intCast(canvas.w);
    const sh: i32 = @intCast(canvas.h);
    const w: i32 = @intCast(s.w);
    const h: i32 = @intCast(s.h);
    const a = l.anchor;
    l.x = if (a & 4 != 0 and a & 8 == 0)
        l.margin[3]
    else if (a & 8 != 0 and a & 4 == 0)
        sw - w - l.margin[1]
    else
        l.margin[3] + @divTrunc(sw - l.margin[1] - l.margin[3] - w, 2);
    l.y = if (a & 1 != 0 and a & 2 == 0)
        l.margin[0]
    else if (a & 2 != 0 and a & 1 == 0)
        sh - h - l.margin[2]
    else
        l.margin[0] + @divTrunc(sh - l.margin[0] - l.margin[2] - h, 2);
}

fn layerBounds(l: *Layer) Rect {
    const s = l.surface orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{ .x = l.x, .y = l.y, .w = @intCast(s.w), .h = @intCast(s.h) };
}

fn unmapLayer(l: *Layer) void {
    if (!l.mapped) return;
    addDamage(layerBounds(l));
    l.mapped = false;
    for (layers.items, 0..) |item, i| if (item == l) {
        _ = layers.orderedRemove(i);
        break;
    };
    if (l.surface) |s| {
        if (pointer_focus == s) pointer_focus = null;
        if (kb_focus == s) focusTop();
    }
}

// ---- foreign toplevels: panels' list of windows ----

/// The windows a panel should know of: shown or minimized toplevels, in the order they opened.
fn allToplevels() []?*Xdg {
    const S = struct {
        var buf: [64]?*Xdg = undefined;
    };
    var n: usize = 0;
    for (clients.items) |c| {
        for (c.objects.items) |maybe| {
            const o = maybe orelse continue;
            if (o.kind != .xdg_surface) continue;
            const x: *Xdg = @ptrFromInt(o.data);
            if (x.role == .toplevel and x.mapped and x.announced and n < S.buf.len) {
                S.buf[n] = x;
                n += 1;
            }
        }
    }
    return S.buf[0..n];
}

fn announce(m: Manager, x: *Xdg) void {
    const c = m.client;
    const h = gpa.create(Handle) catch return;
    h.* = .{ .client = c, .id = 0, .xdg = x };
    h.id = c.addServer(.{ .kind = .toplevel_handle, .version = 3, .data = @intFromPtr(h) }) orelse {
        gpa.destroy(h);
        return;
    };
    handles.append(gpa, h) catch {};
    c.conn.begin(m.id, 0); // toplevel(new handle)
    c.conn.put(h.id);
    c.conn.end();
    sendHandle(h, .title);
    sendHandle(h, .state);
}

const HandleNews = enum { title, state };

fn sendHandle(h: *Handle, what: HandleNews) void {
    const x = h.xdg orelse return;
    const c = h.client;
    switch (what) {
        .title => {
            c.conn.begin(h.id, 0);
            c.conn.putString(x.titleText());
            c.conn.end();
            c.conn.begin(h.id, 1);
            c.conn.putString(x.app_id[0..x.app_id_len]);
            c.conn.end();
        },
        .state => {
            var states: [3]u32 = undefined;
            var n: usize = 0;
            if (x.maximized) {
                states[n] = 0;
                n += 1;
            }
            if (x.minimized) {
                states[n] = 1;
                n += 1;
            }
            if (x.activated) {
                states[n] = 2;
                n += 1;
            }
            c.conn.begin(h.id, 4);
            c.conn.putArray(std.mem.sliceAsBytes(states[0..n]));
            c.conn.end();
        },
    }
    c.conn.begin(h.id, 5); // done
    c.conn.end();
}

fn notifyHandles(x: *Xdg, what: HandleNews) void {
    if (!x.announced) return;
    for (handles.items) |h| if (h.xdg == x) sendHandle(h, what);
}

/// The window is gone: panels drop it.
fn closeHandles(x: *Xdg) void {
    x.announced = false;
    var i = handles.items.len;
    while (i > 0) {
        i -= 1;
        const h = handles.items[i];
        if (h.xdg != x) continue;
        h.client.conn.begin(h.id, 6); // closed
        h.client.conn.end();
        h.xdg = null;
        _ = handles.orderedRemove(i);
    }
}

fn freeHandle(h: *Handle) void {
    for (handles.items, 0..) |item, i| if (item == h) {
        _ = handles.orderedRemove(i);
        break;
    };
    gpa.destroy(h);
}

fn handleRequest(c: *Client, h: *Handle, id: u32, opcode: u16) void {
    if (opcode == 7) { // destroy
        freeHandle(h);
        c.remove(id);
        return;
    }
    const x = h.xdg orelse return;
    switch (opcode) {
        0 => setMaximized(x, true),
        1 => setMaximized(x, false),
        2 => minimize(x),
        3 => unminimize(x),
        4 => if (x.minimized) unminimize(x) else focus(x), // activate
        5 => { // close
            x.client.conn.begin(x.role_id, 1);
            x.client.conn.end();
        },
        else => {},
    }
}

fn stopManager(c: *Client, id: u32) void {
    for (managers.items, 0..) |m, i| if (m.client == c and m.id == id) {
        _ = managers.orderedRemove(i);
        break;
    };
    c.conn.begin(id, 1); // finished
    c.conn.end();
    c.remove(id);
}

// ---- copy and paste: Wayland's selection, kept in the kernel's clipboard ----

/// The clipboard file (LUMEN_CLIPBOARD can point elsewhere, for testing on a Linux PC).
pub var clipboard_path: [*:0]const u8 = "/dev/clipboard";

const Source = struct { mime: [64]u8 = undefined, mime_len: usize = 0 };

/// What's on the clipboard (the caller frees it when it isn't empty).
fn readClipboard() []u8 {
    const fd: i32 = switch (sys.open(clipboard_path, sys.O_RDONLY, 0)) {
        .ok => |f| @intCast(f),
        .err => return &.{},
    };
    defer sys.close(fd);
    var list: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (list.items.len < 1 << 20) {
        switch (sys.read(fd, &buf)) {
            .ok => |n| {
                if (n == 0) break;
                list.appendSlice(gpa, buf[0..n]) catch break;
            },
            .err => break,
        }
    }
    return list.toOwnedSlice(gpa) catch &.{};
}

/// A client copied something: Lumen asks it for the text, and puts it on the clipboard. The
/// client's source is then cancelled: from now on the clipboard holds it.
fn takeSelection(c: *Client, sid: u32, src: *Source) void {
    if (src.mime_len == 0) return;
    const p = os.pipe() orelse return;
    c.conn.begin(sid, 1); // send(mime, fd)
    c.conn.putString(src.mime[0..src.mime_len]);
    c.conn.putFd(p[1]);
    c.conn.end();
    c.conn.flush();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var buf: [4096]u8 = undefined;
    var waited: u32 = 0;
    while (waited < 20 and text.items.len < 1 << 20) {
        var pfd = [1]os.PollFd{.{ .fd = p[0], .events = os.POLLIN }};
        if (os.poll(&pfd, 50) == 0) {
            waited += 1;
            continue;
        }
        switch (sys.read(p[0], &buf)) {
            .ok => |n| {
                if (n == 0) break;
                text.appendSlice(gpa, buf[0..n]) catch break;
            },
            .err => break,
        }
    }
    sys.close(p[0]);
    const fd: i32 = switch (sys.open(clipboard_path, sys.O_WRONLY | sys.O_TRUNC | sys.O_CREAT, 0o600)) {
        .ok => |f| @intCast(f),
        .err => return,
    };
    _ = sys.write(fd, text.items);
    sys.close(fd);
    c.conn.begin(sid, 2); // cancelled
    c.conn.end();
    if (kb_focus) |f| offerSelection(f.client);
}

/// Tells a client what the clipboard holds (as an offer it can receive), or that it's empty.
fn offerSelection(c: *Client) void {
    const text = readClipboard();
    defer if (text.len > 0) gpa.free(text);
    for (c.data_devices) |did| if (did != 0) {
        if (text.len == 0) {
            c.conn.begin(did, 5);
            c.conn.put(0);
            c.conn.end();
            continue;
        }
        const oid = c.addServer(.{ .kind = .data_offer, .version = 3 }) orelse continue;
        c.conn.begin(did, 0); // data_offer(new offer)
        c.conn.put(oid);
        c.conn.end();
        for ([_][]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT" }) |mime| {
            c.conn.begin(oid, 0);
            c.conn.putString(mime);
            c.conn.end();
        }
        c.conn.begin(did, 5); // selection
        c.conn.put(oid);
        c.conn.end();
    };
}
