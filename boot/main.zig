//! Kite's bootloader: the UEFI program the firmware starts (EFI/BOOT/BOOTX64.EFI). It shows what
//! can be started, reads the kernel and the boot archive, puts memory and the processors in order,
//! and hands over. Computers without UEFI boot with Limine instead, from the same configuration;
//! the kernel can't tell which of the two started it (limine.zig is how they talk).

const std = @import("std");
const uefi = std.os.uefi;
const limine = @import("limine.zig");
const memory = @import("memory.zig");
const files = @import("files.zig");
const cpus = @import("cpus.zig");
const serial = @import("serial.zig");
const config = @import("config.zig");
const screens = @import("screen.zig");
const Screen = screens.Screen;

const version = "0.2.1";
const config_path = "/boot/limine/limine.conf";

pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, _: ?usize) noreturn {
        serial.print("the bootloader failed: {s}", .{message});
        while (true) asm volatile ("cli; hlt");
    }
}.panic);

var screen: ?Screen = null;
var settings: config.Config = .{};
/// What went wrong, for the person at the screen.
var problem: [160]u8 = undefined;

const Failed = error{Failed};

fn fail(comptime fmt: []const u8, args: anytype) Failed {
    const said = std.fmt.bufPrint(&problem, fmt, args) catch problem[0..];
    @memset(problem[said.len..], 0);
    serial.print("{s}", .{said});
    return error.Failed;
}

fn firmware() *uefi.tables.BootServices {
    return uefi.system_table.boot_services.?;
}

pub fn main() uefi.Status {
    firmware().setWatchdogTimer(0, 0, null) catch {};
    serial.print("Kite's bootloader {s}", .{version});
    screen = Screen.init(null);
    var chosen: usize = 0;
    var waiting = true; // the countdown, until somebody touches a key
    while (true) {
        start(&chosen, waiting) catch {};
        waiting = false;
        showProblem();
        _ = waitKey();
    }
}

/// The menu, and starting what's chosen from it. Returns only if that fails.
fn start(chosen: *usize, waiting: bool) Failed!void {
    const volume = files.find(config_path) orelse return fail("Can't find {s} on any disk.", .{config_path});
    const text = volume.read(config_path, null) catch return fail("Can't read {s}.", .{config_path});
    settings = config.parse(text);
    if (settings.resolution) |r| if (Screen.init(.{ .w = r[0], .h = r[1] })) |s| {
        screen = s;
    };
    if (settings.count == 0) return fail("{s} has nothing to start.", .{config_path});
    try choose(chosen, if (waiting) settings.timeout else null);
    try boot(volume, &settings.entries[chosen.*]);
}

// The menu.

const firmware_settings = "Firmware Settings";
const shut_down = "Shut Down";
const row_height = 36;

/// Lets the person pick an entry. Firmware Settings and Shut Down don't come back.
fn choose(chosen: *usize, timeout: ?u32) Failed!void {
    var names: [settings.entries.len + 2][]const u8 = undefined;
    for (settings.entries[0..settings.count], 0..) |*e, i| names[i] = e.name;
    var count = settings.count;
    if (hasSettings()) {
        names[count] = firmware_settings;
        count += 1;
    }
    names[count] = shut_down;
    count += 1;

    const tick = firmware().createEvent(.{ .timer = true }, .{}) catch return fail("The firmware has no timer.", .{});
    defer firmware().closeEvent(tick) catch {};
    firmware().setTimer(tick, .periodic, 10_000_000) catch {}; // every second (in 100 ns)
    const keys = uefi.system_table.con_in;
    var left = timeout;
    while (true) {
        if (left == 0) return;
        drawMenu(names[0..count], chosen.*, left);
        var events = [_]uefi.Event{ tick, if (keys) |k| k.wait_for_key else tick };
        const which = firmware().waitForEvent(events[0..if (keys == null) 1 else 2]) catch continue;
        if (which[1] == 0) {
            if (left) |*l| l.* -= 1;
            continue;
        }
        const key = keys.?.readKeyStroke() catch continue;
        left = null;
        switch (key.scan_code) {
            1 => chosen.* = (chosen.* + count - 1) % count, // up
            2 => chosen.* = (chosen.* + 1) % count, // down
            5 => chosen.* = 0, // home
            6 => chosen.* = count - 1, // end
            else => if (key.unicode_char == '\r') {
                if (chosen.* < settings.count) return;
                if (names[chosen.*].ptr == firmware_settings.ptr) openSettings();
                uefi.system_table.runtime_services.resetSystem(.shutdown, .success, null);
            },
        }
    }
}

fn drawMenu(names: []const []const u8, chosen: usize, left: ?u32) void {
    const s = if (screen) |*s| s else return;
    s.clear();
    const top = s.below() - 24;
    // As many as fit, keeping the chosen one among them.
    const room: usize = @intCast(@max(1, @divTrunc(s.h - 60 - top, row_height)));
    const first = if (names.len <= room) 0 else @min(chosen -| room / 2, names.len - room);
    const w = 360;
    const x = @divTrunc(s.w - w, 2);
    for (names[first..@min(names.len, first + room)], first..) |name, i| {
        const y = top + @as(i32, @intCast(i - first)) * row_height;
        if (i == chosen) {
            s.box(x, y, w, row_height - 4, 6, 0x2c313a, 255);
        }
        s.centered(screens.menu, y + 22, name, if (i == chosen) screens.cream else screens.quiet);
    }
    var buf: [128]u8 = undefined;
    const hint = if (left) |n|
        std.fmt.bufPrint(&buf, "Starting {s} in {d}. Press any key to choose.", .{ names[chosen], n }) catch ""
    else
        "Up and Down to choose, Enter to start.";
    s.centered(screens.small, s.h - 28, hint, screens.quiet);
    s.show();
}

fn showProblem() void {
    const said = std.mem.sliceTo(&problem, 0);
    if (screen) |*s| {
        s.clear();
        s.centered(screens.menu, s.below(), "Kite couldn't be started", 0xe2573f);
        s.centered(screens.small, s.below() + 30, said, screens.cream);
        s.centered(screens.small, s.h - 28, "Press a key to go back.", screens.quiet);
        s.show();
        return;
    }
    const out = uefi.system_table.con_out orelse return;
    for ([_][]const u8{ "Kite couldn't be started: ", said, "\r\nPress a key to try again.\r\n" }) |part| {
        for (part) |c| _ = out.outputString(&[_:0]u16{c}) catch {};
    }
}

fn waitKey() void {
    const keys = uefi.system_table.con_in orelse while (true) asm volatile ("hlt");
    while (true) {
        _ = firmware().waitForEvent(&.{keys.wait_for_key}) catch continue;
        _ = keys.readKeyStroke() catch continue;
        return;
    }
}

const os_indications = std.unicode.utf8ToUtf16LeStringLiteral("OsIndications");
const os_indications_supported = std.unicode.utf8ToUtf16LeStringLiteral("OsIndicationsSupported");

fn readIndications(name: [*:0]const u16) u64 {
    var value: [8]u8 = @splat(0);
    _ = uefi.system_table.runtime_services.getVariable(name, &uefi.tables.global_variable, &value) catch return 0;
    return std.mem.readInt(u64, &value, .little);
}

/// Can the firmware be asked to open its own settings at the next start?
fn hasSettings() bool {
    return readIndications(os_indications_supported) & 1 != 0;
}

fn openSettings() noreturn {
    var value: [8]u8 = undefined;
    std.mem.writeInt(u64, &value, readIndications(os_indications) | 1, .little);
    const rs = uefi.system_table.runtime_services;
    rs.setVariable(os_indications, &uefi.tables.global_variable, .{ .non_volatile = true, .bootservice_access = true, .runtime_access = true }, &value) catch {};
    rs.resetSystem(.cold, .success, null);
}

// Starting the kernel.

var loading: struct { done: usize = 0, total: usize = 0, name: []const u8 = "" } = .{};

fn loaded(done: usize) void {
    if (screen) |*s| s.progress("Reading the system", loading.done + done, loading.total);
}

fn read(volume: files.Volume, path: []const u8) Failed!files.Buffer {
    const data = volume.read(path, loaded) catch |e| return switch (e) {
        error.NotFound => fail("{s} isn't there.", .{path}),
        error.ReadFailed => fail("{s} can't be read.", .{path}),
        error.OutOfMemory => fail("There isn't enough memory for {s}.", .{path}),
    };
    loading.done += data.len;
    return data;
}

fn pages(n: usize) Failed!files.Buffer {
    return files.pages(n) catch fail("There isn't enough memory.", .{});
}

/// Memory for what the kernel is told, which it can keep.
const Notes = struct {
    room: files.Buffer,
    used: usize = 0,

    fn many(self: *Notes, T: type, n: usize) []T {
        const at = std.mem.alignForward(usize, self.used, 16);
        self.used = at + n * @sizeOf(T);
        if (self.used > self.room.len) @panic("too much to tell the kernel");
        return @as([*]T, @ptrCast(@alignCast(self.room.ptr + at)))[0..n];
    }

    /// Keeps a value; returns its address as the kernel will see it.
    fn keep(self: *Notes, value: anytype) u64 {
        const p = &self.many(@TypeOf(value), 1)[0];
        p.* = value;
        return limine.virt(@intFromPtr(p));
    }

    fn text(self: *Notes, s: []const u8) u64 {
        const p = self.many(u8, s.len + 1);
        @memcpy(p[0..s.len], s);
        p[s.len] = 0;
        return limine.virt(@intFromPtr(p.ptr));
    }

    /// A list of pointers to the items, as the protocol has them.
    fn pointers(self: *Notes, T: type, items: []T) u64 {
        const list = self.many(u64, items.len);
        for (list, items) |*p, *item| p.* = limine.virt(@intFromPtr(item));
        return limine.virt(@intFromPtr(list.ptr));
    }
};

fn boot(volume: files.Volume, entry: *const config.Entry) Failed!void {
    serial.print("starting {s}", .{entry.name});
    if (screen) |*s| {
        s.clear();
        s.show();
    }
    loading = .{};
    const modules = entry.modules[0..entry.module_count];
    loading.total = volume.size(entry.kernel) catch return fail("{s} isn't there.", .{entry.kernel});
    for (modules) |m| loading.total += volume.size(m.path) catch return fail("{s} isn't there.", .{m.path});

    const kernel_file = try read(volume, entry.kernel);
    const kernel = try Kernel.load(kernel_file);
    var notes: Notes = .{ .room = try pages(1 << 18) };
    const module_files = notes.many(limine.File, modules.len);
    for (module_files, modules) |*f, m| {
        const data = try read(volume, m.path);
        f.* = .{ .address = limine.virt(@intFromPtr(data.ptr)), .size = data.len, .path = notes.text(m.path), .string = notes.text(m.string) };
    }

    // Answers that can be given now. (The memory map and the processors come last.)
    try kernel.checkRevision();
    const cmdline = notes.text(entry.cmdline);
    kernel.answer(limine.Id.loader_info, notes.keep(limine.LoaderInfo{ .name = notes.text("Kite"), .version = notes.text(version) }));
    kernel.answer(limine.Id.cmdline, notes.keep(limine.Value{ .value = cmdline }));
    kernel.answer(limine.Id.firmware_type, notes.keep(limine.Value{ .value = 2 })); // 64-bit UEFI
    kernel.answer(limine.Id.hhdm, notes.keep(limine.Value{ .value = limine.hhdm }));
    kernel.answer(limine.Id.paging_mode, notes.keep(limine.Value{ .value = 0 })); // four levels
    kernel.answer(limine.Id.executable_address, notes.keep(limine.Address{ .physical = kernel.physical(), .virtual = kernel.base }));
    kernel.answer(limine.Id.executable_file, notes.keep(limine.Value{ .value = notes.keep(limine.File{
        .address = limine.virt(@intFromPtr(kernel_file.ptr)),
        .size = kernel_file.len,
        .path = notes.text(entry.kernel),
        .string = cmdline,
    }) }));
    if (modules.len > 0) {
        kernel.answer(limine.Id.modules, notes.keep(limine.List{ .count = modules.len, .items = notes.pointers(limine.File, module_files) }));
    }
    const fb = framebuffer();
    if (fb) |f| {
        const one = notes.many(limine.Framebuffer, 1);
        one[0] = f;
        one[0].address = limine.virt(f.address);
        kernel.answer(limine.Id.framebuffer, notes.keep(limine.List{ .count = 1, .items = notes.pointers(limine.Framebuffer, one) }));
    }
    const rsdp = table(uefi.tables.ConfigurationTable.acpi_20_table_guid) orelse table(uefi.tables.ConfigurationTable.acpi_10_table_guid);
    if (rsdp) |at| kernel.answer(limine.Id.rsdp, notes.keep(limine.Value{ .value = limine.virt(at) }));
    const smbios_32 = table(uefi.tables.ConfigurationTable.smbios_table_guid);
    const smbios_64 = table(uefi.tables.ConfigurationTable.smbios3_table_guid);
    if (smbios_32 != null or smbios_64 != null) kernel.answer(limine.Id.smbios, notes.keep(limine.Smbios{
        .entry_32 = if (smbios_32) |at| limine.virt(at) else 0,
        .entry_64 = if (smbios_64) |at| limine.virt(at) else 0,
    }));
    kernel.answer(limine.Id.efi_system_table, notes.keep(limine.Value{ .value = limine.virt(@intFromPtr(uefi.system_table)) }));

    var stack: usize = 64 << 10;
    if (kernel.request(limine.Id.stack_size)) |r| {
        stack = std.mem.alignForward(usize, @max(stack, r.extra[0]), 4096);
        r.response = notes.keep(limine.Value{ .value = 0 });
    }
    var start_at = kernel.entry;
    if (kernel.request(limine.Id.entry_point)) |r| {
        start_at = r.extra[0];
        r.response = notes.keep(limine.Value{ .value = 0 });
    }

    // The processors, and a stack for each.
    const acpi: Acpi = .{ .rsdp = rsdp orelse 0 };
    const others = kernel.request(limine.Id.mp) != null;
    const apic = cpus.Apic.init();
    const infos = notes.many(limine.Cpu, 256);
    infos[0] = .{ .processor_id = 0, .lapic_id = apic.id() };
    const found = if (others) acpi.processors(infos, apic.x2) else 1;
    const stacks = try pages(stack * found);
    const clock = cpus.Clock.init(firmware());

    // What's needed once the firmware can't be asked for memory: page tables (the top one below
    // 4 GiB, and the road below 1 MiB, see cpus.zig) and room for the memory map.
    const info = firmware().getMemoryMapInfo() catch return fail("The firmware won't say what memory there is.", .{});
    const descriptors = info.len + 32;
    const raw = try pages(descriptors * info.descriptor_size);
    const map_room = notes.many(limine.Memory, descriptors + 96);
    const map_pointers = notes.many(u64, map_room.len);
    const table_pool = tables: {
        const n = 64 + descriptors * 6 + (highest(raw) >> 30) * 2;
        const limit: [*]align(4096) uefi.Page = @ptrFromInt(0xffff_f000);
        break :tables firmware().allocatePages(.{ .max_address = limit }, .loader_data, n) catch return fail("There isn't enough memory.", .{});
    };
    const road_page = road: {
        const limit: [*]align(4096) uefi.Page = @ptrFromInt(0xff000);
        break :road firmware().allocatePages(.{ .max_address = limit }, .loader_code, 1) catch return fail("There's no free memory below 1 MiB.", .{});
    };
    if (screen) |*s| s.progress("Starting Kite", 1, 1);

    // From here there's no way back: the firmware lets go of the machine.
    const memory_map = leaveFirmware(raw);
    asm volatile ("cli");
    var map: memory.Map = .{ .items = map_room };
    var it = memory_map.iterator();
    while (it.next()) |d| map.set(d.physical_start, d.number_of_pages * 4096, switch (d.type) {
        .conventional_memory => .usable,
        .loader_code, .loader_data, .boot_services_code, .boot_services_data => .reclaimable,
        .runtime_services_code, .runtime_services_data => .reserved_mapped,
        .acpi_reclaim_memory => .acpi_reclaimable,
        .acpi_memory_nvs => .acpi_nvs,
        .unusable_memory => .bad,
        else => .reserved,
    });
    map.set(kernel.physical(), kernel.image.len, .executable);
    map.set(@intFromPtr(kernel_file.ptr), std.mem.alignForward(usize, kernel_file.len, 4096), .executable);
    for (module_files) |f| map.set(f.address - limine.hhdm, std.mem.alignForward(u64, f.size, 4096), .executable);
    if (fb) |f| map.set(f.address, std.mem.alignForward(u64, f.pitch * f.height, 4096), .framebuffer);
    acpi.reach(&map);
    if (smbios_64) |at| {
        map.reach(at, 24);
        map.reach(peek(u64, at + 16), peek(u32, at + 12));
    }
    if (smbios_32) |at| {
        map.reach(at, 31);
        map.reach(peek(u32, at + 24), peek(u16, at + 22));
    }
    const st = uefi.system_table;
    map.reach(@intFromPtr(st), @sizeOf(uefi.tables.SystemTable));
    map.reach(@intFromPtr(st.configuration_table), st.number_of_table_entries * @sizeOf(uefi.tables.ConfigurationTable));
    map.join();
    const list = map.items[0..map.len];
    for (map_pointers[0..map.len], list) |*p, *item| p.* = limine.virt(@intFromPtr(item));
    kernel.answer(limine.Id.memmap, notes.keep(limine.List{ .count = map.len, .items = limine.virt(@intFromPtr(map_pointers.ptr)) }));

    var tables = memory.Tables.init(@as([*]align(4096) [512]u64, @ptrCast(table_pool.ptr))[0..table_pool.len]);
    for (list) |m| {
        if (m.kind.mapped()) tables.map(limine.virt(m.base), m.base, m.length, memory.present | memory.writable, m.kind == .framebuffer);
    }
    kernel.map(&tables);
    const root = tables.root();
    // The road runs at its own low address for a moment: the lower half is a copy of the direct
    // map till the first CPU is past it.
    @memcpy(root[0..255], root[256..511]);
    const root_at = @intFromPtr(root);

    const road = cpus.Road.init(@ptrCast(road_page.ptr), root_at);
    cpus.quietPic();
    acpi.quietIoApics();
    apic.quiet();
    var running: usize = 1;
    for (infos[1..found]) |info_found| {
        // (One that doesn't start isn't mentioned to the kernel.)
        infos[running] = info_found;
        const top = @intFromPtr(stacks.ptr) + stack * (running + 1);
        if (road.wake(apic, clock, &infos[running], top)) running += 1;
    }
    if (others) kernel.answer(limine.Id.mp, notes.keep(limine.Mp{ .bsp = infos[0].lapic_id, .count = running, .cpus = notes.pointers(limine.Cpu, infos[0..running]) }));
    serial.print("{d} of {d} processors up, {d} pieces of memory; to the kernel", .{ running, found, map.len });
    road.go(root_at, @intFromPtr(stacks.ptr) + stack, start_at);
}

/// The last address memory reaches to, for how many page tables it takes.
fn highest(buffer: files.Buffer) u64 {
    const map = firmware().getMemoryMap(buffer) catch return 1 << 40;
    var end: u64 = 0;
    var it = map.iterator();
    while (it.next()) |d| switch (d.type) {
        .reserved_memory_type, .memory_mapped_io, .memory_mapped_io_port_space => {},
        else => end = @max(end, d.physical_start + d.number_of_pages * 4096),
    };
    return end;
}

/// Takes the machine over from the firmware. It wants to see its latest memory map first, which
/// may change under our feet, so a few tries.
fn leaveFirmware(buffer: files.Buffer) uefi.tables.MemoryMapSlice {
    for (0..8) |_| {
        const map = firmware().getMemoryMap(buffer) catch @panic("the firmware's memory map grew too much");
        firmware().exitBootServices(uefi.handle, map.info.key) catch continue;
        return map;
    }
    @panic("the firmware won't let go");
}

/// The screen, its address still physical.
fn framebuffer() ?limine.Framebuffer {
    const s = if (screen) |*s| s else return null;
    const mode = s.gop.mode;
    const shifts = s.shifts();
    return .{
        .address = mode.frame_buffer_base,
        .width = mode.info.horizontal_resolution,
        .height = mode.info.vertical_resolution,
        .pitch = mode.info.pixels_per_scan_line * 4,
        .red_shift = shifts.red,
        .green_shift = shifts.green,
        .blue_shift = shifts.blue,
    };
}

/// One of the firmware's tables.
fn table(guid: uefi.Guid) ?u64 {
    const st = uefi.system_table;
    for (st.configuration_table[0..st.number_of_table_entries]) |t| {
        if (std.meta.eql(t.vendor_guid, guid)) return @intFromPtr(t.vendor_table);
    }
    return null;
}

fn peek(T: type, at: u64) T {
    return @as(*align(1) const T, @ptrFromInt(at)).*;
}

/// The kernel, loaded where its ELF file says.
const Kernel = struct {
    file: files.Buffer,
    image: files.Buffer,
    /// The address it's linked at.
    base: u64,
    entry: u64,

    const Header = extern struct {
        ident: [16]u8,
        kind: u16,
        machine: u16,
        version: u32,
        entry: u64,
        segments_at: u64,
        sections_at: u64,
        flags: u32,
        header_size: u16,
        segment_size: u16,
        segments: u16,
        rest: [3]u16,
    };
    const Segment = extern struct {
        kind: u32,
        flags: u32,
        offset: u64,
        address: u64,
        physical: u64,
        file_size: u64,
        size: u64,
        alignment: u64,
    };

    fn segments(file: files.Buffer) []align(1) const Segment {
        const header: *const Header = @ptrCast(file.ptr);
        return @as([*]align(1) const Segment, @ptrCast(file.ptr + header.segments_at))[0..header.segments];
    }

    fn load(file: files.Buffer) Failed!Kernel {
        const bad = "The kernel isn't a program this can start.";
        if (file.len < @sizeOf(Header) or !std.mem.eql(u8, file[0..4], "\x7fELF")) return fail(bad, .{});
        const header: *const Header = @ptrCast(file.ptr);
        if (file[4] != 2 or header.machine != 62 or header.segment_size != @sizeOf(Segment)) return fail(bad, .{});
        if (header.segments_at > file.len or header.segments * @sizeOf(Segment) > file.len - header.segments_at) return fail(bad, .{});
        var low: u64 = std.math.maxInt(u64);
        var high: u64 = 0;
        for (segments(file)) |p| {
            if (!isLoad(p)) continue;
            // (It must be in the top 2 GiB, and not run past the end.)
            if (p.address < 0xffff_ffff_8000_0000 or p.size > 1 << 30 or p.address > std.math.maxInt(u64) - (1 << 30) - 4096) return fail(bad, .{});
            if (p.offset > file.len or p.file_size > file.len - p.offset or p.file_size > p.size) return fail(bad, .{});
            low = @min(low, p.address & ~@as(u64, 0xfff));
            high = @max(high, p.address + p.size);
        }
        if (low >= high) return fail(bad, .{});
        const image = try pages(high - low);
        @memset(image, 0);
        for (segments(file)) |p| {
            if (isLoad(p)) @memcpy(image[p.address - low ..][0..p.file_size], file[p.offset..][0..p.file_size]);
        }
        return .{ .file = file, .image = image, .base = low, .entry = header.entry };
    }

    fn isLoad(p: Segment) bool {
        return p.kind == 1 and p.size > 0;
    }

    fn physical(self: Kernel) u64 {
        return @intFromPtr(self.image.ptr);
    }

    /// Maps each part as the file asks: code can't be written, data can't be run.
    fn map(self: Kernel, tables: *memory.Tables) void {
        for (segments(self.file)) |p| {
            if (!isLoad(p)) continue;
            var flags: u64 = memory.present;
            if (p.flags & 2 != 0) flags |= memory.writable;
            if (p.flags & 1 == 0) flags |= memory.no_execute;
            tables.map(p.address, self.physical() + (p.address - self.base), p.size, flags, false);
        }
    }

    /// The words of the image requests are looked for in: between the markers, if it has them.
    fn words(self: Kernel) []u64 {
        const all = @as([*]u64, @ptrCast(self.image.ptr))[0 .. self.image.len / 8];
        const from = std.mem.indexOf(u64, all, &limine.start_marker) orelse 0;
        const to = std.mem.indexOfPos(u64, all, from, &limine.end_marker) orelse all.len;
        return all[from..to];
    }

    fn request(self: Kernel, id: [2]u64) ?*limine.Request {
        const w = self.words();
        const at = std.mem.indexOf(u64, w, &(limine.common ++ id)) orelse return null;
        return @ptrCast(&w[at]);
    }

    fn answer(self: Kernel, id: [2]u64, response: u64) void {
        if (self.request(id)) |r| r.response = response;
    }

    fn checkRevision(self: Kernel) Failed!void {
        const w = self.words();
        const at = std.mem.indexOf(u64, w, &limine.base_revision) orelse return fail("The kernel asks for a boot protocol that's too old.", .{});
        const wanted = w[at + 2];
        if (wanted < limine.oldest_revision) return fail("The kernel asks for a boot protocol that's too old.", .{});
        if (wanted > limine.newest_revision) return fail("The kernel needs a newer bootloader.", .{});
        w[at + 1] = wanted;
        w[at + 2] = 0;
    }
};

/// The firmware's description of the hardware.
const Acpi = struct {
    rsdp: u64,

    /// Calls `found` with the address of each table.
    fn each(self: Acpi, context: anytype, found: fn (@TypeOf(context), at: u64) void) void {
        if (self.rsdp == 0) return;
        const wide = peek(u8, self.rsdp + 15) >= 2 and peek(u64, self.rsdp + 24) != 0;
        const root: u64 = if (wide) peek(u64, self.rsdp + 24) else peek(u32, self.rsdp + 16);
        if (root == 0) return;
        const size: u64 = if (wide) 8 else 4;
        const length = peek(u32, root + 4);
        found(context, root);
        var at = root + 36;
        while (at + size <= root + length) : (at += size) {
            const t: u64 = if (wide) peek(u64, at) else peek(u32, at);
            if (t != 0) found(context, t);
        }
    }

    /// Every table must be somewhere the kernel can read.
    fn reach(self: Acpi, map: *memory.Map) void {
        map.reach(self.rsdp, 36);
        self.each(map, struct {
            fn one(m: *memory.Map, at: u64) void {
                const length = peek(u32, at + 4);
                m.reach(at, length);
                if (peek(u32, at) != signature("FACP")) return;
                // This one names two more: the firmware control structure and the DSDT, each by
                // a 32-bit address and, in newer ones, a 64-bit one.
                for ([_]struct { u64, bool }{ .{ 36, false }, .{ 40, false }, .{ 132, true }, .{ 140, true } }) |field| {
                    if (length < field[0] + 8) continue;
                    const t: u64 = if (field[1]) peek(u64, at + field[0]) else peek(u32, at + field[0]);
                    if (t != 0) m.reach(t, peek(u32, t + 4));
                }
            }
        }.one);
    }

    const Madt = struct { at: u64 = 0 };

    fn madt(self: Acpi) u64 {
        var found: Madt = .{};
        self.each(&found, struct {
            fn one(f: *Madt, at: u64) void {
                if (peek(u32, at) == signature("APIC")) f.at = at;
            }
        }.one);
        return found.at;
    }

    /// Fills in the processors there are, this one (already in `infos[0]`) first. Returns how many.
    fn processors(self: Acpi, infos: []limine.Cpu, x2: bool) usize {
        const at = self.madt();
        if (at == 0) return 1;
        var count: usize = 1;
        var entry = at + 44;
        const end = at + peek(u32, at + 4);
        while (entry + 2 <= end and peek(u8, entry + 1) >= 2) : (entry += peek(u8, entry + 1)) {
            const cpu: limine.Cpu, const flags: u32 = switch (peek(u8, entry)) {
                0 => .{ .{ .processor_id = peek(u8, entry + 2), .lapic_id = peek(u8, entry + 3) }, peek(u32, entry + 4) },
                9 => .{ .{ .processor_id = peek(u32, entry + 12), .lapic_id = peek(u32, entry + 4) }, peek(u32, entry + 8) },
                else => continue,
            };
            if (flags & 1 == 0) continue; // not there, or not to be used
            if (cpu.lapic_id == infos[0].lapic_id) {
                infos[0].processor_id = cpu.processor_id;
                continue;
            }
            if (cpu.lapic_id > 254 and !x2) continue;
            for (infos[1..count]) |known| {
                if (known.lapic_id == cpu.lapic_id) break;
            } else if (count < infos.len) {
                infos[count] = cpu;
                count += 1;
            }
        }
        return count;
    }

    fn quietIoApics(self: Acpi) void {
        const at = self.madt();
        if (at == 0) return;
        var entry = at + 44;
        const end = at + peek(u32, at + 4);
        while (entry + 2 <= end and peek(u8, entry + 1) >= 2) : (entry += peek(u8, entry + 1)) {
            if (peek(u8, entry) == 1) cpus.quietIoApic(peek(u32, entry + 4));
        }
    }

    fn signature(comptime s: *const [4]u8) u32 {
        return std.mem.readInt(u32, s, .little);
    }
};

test {
    _ = memory;
    _ = config;
}
