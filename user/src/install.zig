//! install: puts Kite on a disk, so it boots from it without the ISO (UEFI).
//!
//! The disk gets a GPT partition table with two partitions: an EFI system partition (FAT32) with
//! Kite's bootloader (boot/), its configuration and the kernel; and "Kite system", an ext2 file
//! system with every file of the system in it, which the kernel mounts as / (it finds no boot
//! archive, so it looks for that partition). What's copied comes from the running system: /boot
//! holds what the bootloader loaded, and the system's files are the boot archive's, as the ISO
//! started (not as they've been changed since). Everything on the disk is erased. Then the new
//! system gets its first account (a person's, uid 1000, with a password and a home, an
//! administrator) and its time zone (/etc/localtime); with that account, root is locked.
//!
//!     install                 a window that goes through it step by step (in Lumen)
//!     install --update /dev/vdb   put this ISO's Kite in place of the one there, keeping files,
//!                             accounts, apps and settings
//!     install --list          the disks
//!     install /dev/vdb        install there (asks you to type "yes" first)
//!     install --yes /dev/vdb  without asking
//!
//!     --user NAME --password WORDS [--full-name "Your Name"]   the first account
//!     --time-zone Europe/Paris                                 the time zone (else UTC)

const std = @import("std");
const rt = @import("lib/rt.zig");
const gui = @import("lib/gui.zig");
const disk = @import("installer/disk.zig");
const gpt = @import("installer/gpt.zig");
const fat32 = @import("installer/fat32.zig");
const ext2 = @import("installer/ext2.zig");
const copy = @import("installer/copy.zig");
const accounts = @import("lib/accounts.zig");
const file = @import("lib/file.zig");
const tz = @import("lib/tz.zig");
const power = @import("lib/power.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const limine_conf =
    \\timeout: 2
    \\
    \\/Kite
    \\    protocol: limine
    \\    kernel_path: boot():/boot/kernel
    \\
    \\/Kite (command line only)
    \\    protocol: limine
    \\    kernel_path: boot():/boot/kernel
    \\    cmdline: text
    \\
;

/// What goes on the EFI system partition.
const boot_files = [_]fat32.Item{
    .{ .path = "EFI", .dir = true },
    .{ .path = "EFI/BOOT", .dir = true },
    .{ .path = "EFI/BOOT/BOOTX64.EFI", .source = "/usr/share/kite/BOOTX64.EFI" },
    .{ .path = "boot", .dir = true },
    .{ .path = "boot/limine", .dir = true },
    .{ .path = "boot/limine/limine.conf", .contents = limine_conf },
    .{ .path = "boot/kernel", .source = "/boot/kernel" },
};

/// The system's files, and where the new system partition is mounted while they're copied.
const archive = "/boot/initramfs.cpio";
const target_dir = "/mnt/install";

const mib = 1024 * 1024;

/// Reports how far the install has got: a fraction 0..1 and what it's doing.
pub const Report = struct {
    ctx: ?*anyopaque = null,
    f: *const fn (?*anyopaque, fraction: f32, what: []const u8) void,
};

var copy_report: Report = undefined;
var copy_total: u64 = 1;

fn bootCopied(_: ?*anyopaque, bytes: u64) void {
    const f = 0.10 + 0.05 * @as(f32, @floatFromInt(bytes)) / @as(f32, @floatFromInt(copy_total));
    copy_report.f(copy_report.ctx, f, "Making the boot partition (FAT32)");
}

fn systemCopied(_: ?*anyopaque, bytes: u64, total: u64) void {
    const f = 0.15 + 0.82 * @as(f32, @floatFromInt(bytes)) / @as(f32, @floatFromInt(@max(total, 1)));
    var buf: [64]u8 = undefined;
    const what = std.fmt.bufPrint(&buf, "Copying the system: {d} of {d} MiB", .{ bytes / mib, total / mib }) catch "Copying the system";
    copy_report.f(copy_report.ctx, f, what);
}

fn sizeOf(path: [*:0]const u8) u64 {
    var st: sys.Stat = undefined;
    return if (sys.stat(path, &st) == .ok) @intCast(st.size) else 0;
}

pub const Failure = error{ NoDisk, NoKite, InUse, Full, TooSmall, Io, Source, NoArchive, Mount, BadName, Taken, BadZone, OutOfMemory };

const nr_mount = 165;
const nr_umount2 = 166;
const nr_symlink = 88;
const nr_chown = 92;

/// The person whose computer it is: their first account.
pub const Person = struct {
    /// "Ana Lima" (may be empty).
    full_name: []const u8 = "",
    /// "ana"
    name: []const u8,
    password: []const u8,
};

/// What the new system is set up with, besides its files.
pub const Setup = struct {
    person: ?Person = null,
    /// A name in /usr/share/zoneinfo ("Europe/Paris").
    zone: []const u8 = "UTC",
};

/// Whether `zone` is one of the time zones there are here (a file in /usr/share/zoneinfo, by a
/// name that stays inside it).
pub fn validZone(zone: []const u8) bool {
    if (zone.len == 0 or zone.len > 64 or !std.ascii.isAlphabetic(zone[0])) return false;
    if (std.mem.indexOf(u8, zone, "..") != null) return false;
    for (zone) |c| if (!(std.ascii.isAlphanumeric(c) or c == '/' or c == '_' or c == '-' or c == '+')) return false;
    var buf: [128]u8 = undefined;
    const path = std.mem.printSentinel(&buf, "/usr/share/zoneinfo/{s}", .{zone}, 0) catch return false;
    var st: sys.Stat = undefined;
    return sys.stat(path, &st) == .ok and st.mode & sys.S_IFMT == sys.S_IFREG;
}

/// What's wrong with an account the person asked for, or null.
pub fn checkPerson(p: Person) ?[]const u8 {
    if (!accounts.validName(p.name)) return "A user name is 1 to 32 lowercase letters, digits, - and _, starting with a letter.";
    if (std.mem.eql(u8, p.name, "root")) return "root is the system's own account: choose another user name.";
    if (p.password.len == 0) return "Choose a password.";
    for (p.full_name) |c| if (c == ':' or c == ',' or c < 32) return "A name can't have : , or line breaks in it.";
    return null;
}

/// Installs onto `path` (a whole disk, e.g. /dev/vdb).
pub fn install(path: [*:0]const u8, setup: Setup, report: Report) Failure!void {
    if (setup.person) |p| if (checkPerson(p) != null) return error.BadName;
    if (!std.mem.eql(u8, setup.zone, "UTC") and !validZone(setup.zone)) return error.BadZone;
    var mounted_buf: [16]u8 = undefined;
    if (disk.mountedDisk(&mounted_buf)) |m| {
        if (std.mem.eql(u8, std.mem.span(path)[5..@min(8, std.mem.span(path).len)], m)) return error.InUse;
    }
    var d = disk.Disk.open(path) orelse return error.NoDisk;
    defer d.close();

    const system_size = sizeOf(archive);
    if (system_size == 0) return error.NoArchive;

    // The boot partition: what it holds, with room to spare, from 1 MiB in. The system: the rest.
    var payload: u64 = 0;
    for (boot_files) |it| payload += if (it.source) |s| sizeOf(s) else it.contents.len;
    copy_total = sizeOf("/boot/kernel") + sizeOf("/usr/share/kite/BOOTX64.EFI");
    const esp_bytes = @max(64 * mib, (payload + payload / 8 + 16 * mib + mib - 1) / mib * mib);
    const span = gpt.usable(d.sectors());
    const esp_first: u64 = 2048;
    const esp_last = esp_first + esp_bytes / 512 - 1;
    const system_first = (esp_last + 1 + 2047) / 2048 * 2048;
    // The system's files, ext2's bookkeeping, and at least 128 MiB to spare.
    const system_least = system_size + system_size / 4 + 128 * mib;
    if (system_first + system_least / 512 > span.last) return error.TooSmall;
    // Whole 4 KiB blocks for ext2.
    const system_last = system_first + (span.last - system_first + 1) / 8 * 8 - 1;

    report.f(report.ctx, 0.02, "Writing the partition table");
    gpt.write(d, &.{
        .{ .type_id = gpt.esp_type, .first = esp_first, .last = esp_last, .name = "EFI system partition" },
        .{ .type_id = gpt.linux_type, .first = system_first, .last = system_last, .name = "Kite system" },
    }) catch return error.Io;

    report.f(report.ctx, 0.05, "Making the system's file system (ext2)");
    ext2.make(d, system_first * 512, (system_last - system_first + 1) * 512, "Kite") catch |e| return switch (e) {
        error.TooSmall => error.TooSmall,
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
    };

    report.f(report.ctx, 0.10, "Making the boot partition (FAT32)");
    copy_report = report;
    fat32.make(d, esp_first, esp_last - esp_first + 1, &boot_files, .{ .f = bootCopied }) catch |e| return switch (e) {
        error.TooSmall => error.TooSmall,
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
        error.Source => error.Source,
    };

    // The system's files go in through the kernel's own ext2, mounted for the while.
    var dir_buf = target_dir.*;
    copy.makeDir(&dir_buf, 0o755) catch return error.Mount;
    var source_buf: [16]u8 = undefined;
    const source = std.mem.printSentinel(&source_buf, "{s}2", .{std.mem.span(path)}, 0) catch return error.NoDisk;
    if (sys.check(sys.syscall5(nr_mount, @intFromPtr(source.ptr), @intFromPtr(target_dir), @intFromPtr("ext2"), 0, 0)) == .err) return error.Mount;
    defer _ = sys.syscall2(nr_umount2, @intFromPtr(target_dir), 0);
    copy.archive(archive, target_dir, false, .{ .f = systemCopied }) catch |e| return switch (e) {
        error.Source => error.Source,
        error.Io => error.Io,
        error.NoSpace => error.TooSmall,
        error.OutOfMemory => error.OutOfMemory,
    };
    // Where the kernel mounts what stays in memory, and the usual folders the archive may lack.
    for ([_]struct { []const u8, u32 }{
        .{ "dev", 0o755 }, .{ "proc", 0o755 }, .{ "sys", 0o755 }, .{ "run", 0o755 },  .{ "boot", 0o755 },
        .{ "tmp", 0o1777 }, .{ "mnt", 0o755 },  .{ "home", 0o755 }, .{ "root", 0o700 },
    }) |it| {
        var buf: [64]u8 = undefined;
        const p = std.mem.printSentinel(&buf, "{s}/{s}", .{ target_dir, it[0] }, 0) catch unreachable;
        copy.makeDir(p, it[1]) catch return error.Io;
    }
    report.f(report.ctx, 0.98, "Setting up your account and time zone");
    try setZone(setup.zone);
    if (setup.person) |p| try addPerson(p);
    _ = sys.syscall1(74, @bitCast(@as(isize, d.fd))); // fsync
    report.f(report.ctx, 1.0, "Done");
}

/// Puts this ISO's system in place of the one on `path`, which keeps everything that's the
/// person's: files, accounts, apps, and settings they changed (installer/copy.zig tells). The
/// boot partition comes last. Stopped halfway, doing it again finishes it.
pub fn update(path: [*:0]const u8, report: Report) Failure!void {
    var mounted_buf: [16]u8 = undefined;
    if (disk.mountedDisk(&mounted_buf)) |m| {
        if (std.mem.eql(u8, std.mem.span(path)[5..@min(8, std.mem.span(path).len)], m)) return error.InUse;
    }
    var d = disk.Disk.open(path) orelse return error.NoDisk;
    defer d.close();
    const kite = gpt.findKite(d) orelse return error.NoKite;
    if (sizeOf(archive) == 0) return error.NoArchive;
    var payload: u64 = 0;
    for (boot_files) |it| payload += if (it.source) |s| sizeOf(s) else it.contents.len;
    if (payload + payload / 8 > (kite.esp.last - kite.esp.first + 1) * 512) return error.TooSmall;

    report.f(report.ctx, 0.02, "Looking at the Kite that's there");
    var dir_buf = target_dir.*;
    copy.makeDir(&dir_buf, 0o755) catch return error.Mount;
    {
        var source_buf: [16]u8 = undefined;
        const source = std.mem.printSentinel(&source_buf, "{s}2", .{std.mem.span(path)}, 0) catch return error.NoDisk;
        if (sys.check(sys.syscall5(nr_mount, @intFromPtr(source.ptr), @intFromPtr(target_dir), @intFromPtr("ext2"), 0, 0)) == .err) return error.Mount;
        defer _ = sys.syscall2(nr_umount2, @intFromPtr(target_dir), 0);
        var fs_numbers: [15]u64 = undefined; // struct statfs: [1] the block size, [4] free blocks
        if (sys.check(sys.syscall2(137, @intFromPtr(target_dir), @intFromPtr(&fs_numbers))) == .err) return error.Io;
        const needs = copy.updateNeeds(archive, target_dir) catch return error.Source;
        if (fs_numbers[1] * fs_numbers[4] < needs + 8 * mib) return error.Full;

        copy_report = report;
        copy.archive(archive, target_dir, true, .{ .f = systemCopied }) catch |e| return switch (e) {
            error.Source => error.Source,
            error.Io => error.Io,
            error.NoSpace => error.Full,
            error.OutOfMemory => error.OutOfMemory,
        };
        // The account files are the person's; accounts a newer system has for itself are added.
        for ([_]struct { []const u8, usize }{ .{ "etc/passwd", 0o644 }, .{ "etc/group", 0o644 }, .{ "etc/shadow", 0o600 } }) |it| {
            const shipped = (copy.one(archive, it[0]) catch return error.Source) orelse continue;
            defer std.heap.page_allocator.free(shipped);
            var buf: [96]u8 = undefined;
            const there = std.mem.printSentinel(&buf, "{s}/{s}", .{ target_dir, it[0] }, 0) catch unreachable;
            accounts.addMissing(there, shipped, it[1]) catch return error.Io;
        }
    }

    report.f(report.ctx, 0.97, "Replacing the kernel and the bootloader");
    copy_total = sizeOf("/boot/kernel") + sizeOf("/usr/share/kite/BOOTX64.EFI");
    fat32.make(d, kite.esp.first, kite.esp.last - kite.esp.first + 1, &boot_files, .{ .f = quietly }) catch |e| return switch (e) {
        error.TooSmall => error.TooSmall,
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
        error.Source => error.Source,
    };
    _ = sys.syscall1(74, @bitCast(@as(isize, d.fd))); // fsync
    report.f(report.ctx, 1.0, "Done");
}

fn quietly(_: ?*anyopaque, _: u64) void {}

/// Whether there's an installed Kite on a disk.
fn hasKite(path: [*:0]const u8) bool {
    var d = disk.Disk.open(path) orelse return false;
    defer d.close();
    return gpt.findKite(d) != null;
}

/// A path in the new system ("/etc/passwd" to "/mnt/install/etc/passwd").
fn inside(buf: []u8, path: []const u8) [:0]u8 {
    return std.mem.printSentinel(buf, "{s}{s}", .{ target_dir, path }, 0) catch unreachable;
}

/// /etc/localtime, a link into /usr/share/zoneinfo as on Linux, and /etc/timezone, its name.
fn setZone(zone: []const u8) Failure!void {
    var lbuf: [96]u8 = undefined;
    const link = inside(&lbuf, "/etc/localtime");
    file.remove(link);
    var tbuf: [128]u8 = undefined;
    const to = std.mem.printSentinel(&tbuf, "/usr/share/zoneinfo/{s}", .{zone}, 0) catch return error.BadZone;
    var st: sys.Stat = undefined;
    // (UTC needs no file: without /etc/localtime it's UTC anyway.)
    if (sys.stat(to, &st) == .ok) {
        if (sys.check(sys.syscall2(nr_symlink, @intFromPtr(to.ptr), @intFromPtr(link.ptr))) == .err) return error.Io;
    }
    var nbuf: [96]u8 = undefined;
    var text: [80]u8 = undefined;
    file.write(inside(&nbuf, "/etc/timezone"), std.fmt.bufPrint(&text, "{s}\n", .{zone}) catch return error.BadZone, 0o644) catch return error.Io;
}

/// Adds a line to one of the new system's account files.
fn appendTo(path: []const u8, line: []const u8, mode: usize) Failure!void {
    var buf: [96]u8 = undefined;
    const full = inside(&buf, path);
    const old = accounts.readOrEmpty(full);
    defer std.heap.page_allocator.free(old);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.heap.page_allocator);
    try out.appendSlice(std.heap.page_allocator, old);
    if (old.len > 0 and old[old.len - 1] != '\n') try out.append(std.heap.page_allocator, '\n');
    try out.appendSlice(std.heap.page_allocator, line);
    file.write(full, out.items, mode) catch return error.Io;
    _ = sys.syscall2(90, @intFromPtr(full.ptr), mode); // chmod (it may have been there with others)
}

/// The person's account: /etc/passwd, /etc/group and /etc/shadow, and their home.
fn addPerson(p: Person) Failure!void {
    var pbuf: [96]u8 = undefined;
    const passwd = accounts.readOrEmpty(inside(&pbuf, "/etc/passwd"));
    defer std.heap.page_allocator.free(passwd);
    if (accounts.find(passwd, p.name, null) != null) return error.Taken;
    var uid: u32 = 1000;
    while (accounts.find(passwd, null, uid) != null) uid += 1;

    var line: [512]u8 = undefined;
    try appendTo("/etc/passwd", std.fmt.bufPrint(&line, "{s}:x:{d}:{d}:{s}:/home/{s}:/bin/fresh\n", .{ p.name, uid, uid, p.full_name, p.name }) catch return error.BadName, 0o644);
    try appendTo("/etc/group", std.fmt.bufPrint(&line, "{s}:x:{d}:\n", .{ p.name, uid }) catch return error.BadName, 0o644);
    var hash: [128]u8 = undefined;
    try appendTo("/etc/shadow", std.fmt.bufPrint(&line, "{s}:{s}:::::::\n", .{ p.name, accounts.hashPassword(&hash, p.password) }) catch return error.BadName, 0o600);

    // They look after the computer, with their own password (sudo); nobody logs in as root, which
    // on the ISO has no password at all.
    var gbuf: [96]u8 = undefined;
    accounts.makeAdmin(inside(&gbuf, "/etc/group"), p.name) catch return error.Io;
    try lockRoot();

    var hbuf: [96]u8 = undefined;
    const home = std.mem.printSentinel(&hbuf, "{s}/home/{s}", .{ target_dir, p.name }, 0) catch return error.BadName;
    copy.makeDir(home, 0o700) catch return error.Io;
    _ = sys.syscall3(nr_chown, @intFromPtr(home.ptr), uid, uid);
}

/// "!" for root's password in the new system's /etc/shadow: nothing typed matches it.
fn lockRoot() Failure!void {
    const gpa = std.heap.page_allocator;
    var buf: [96]u8 = undefined;
    const path = inside(&buf, "/etc/shadow");
    const old = accounts.readOrEmpty(path);
    defer gpa.free(old);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "root:!:::::::\n");
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, "root:")) continue;
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    file.write(path, out.items, 0o600) catch return error.Io;
}

fn explain(e: Failure) []const u8 {
    return switch (e) {
        error.NoDisk => "there's no such disk",
        error.NoKite => "there's no Kite on that disk to update",
        error.Full => "there isn't enough free room on the disk for the new system",
        error.InUse => "that's a disk this system is using (it holds / or /root)",
        error.TooSmall => "the disk is too small (it needs room for the system and at least 128 MiB more)",
        error.Io => "writing to the disk failed",
        error.Source => "the system's own files (/boot) couldn't be read",
        error.NoArchive => "this system has no boot archive to copy (install from the Kite ISO)",
        error.Mount => "the new system partition couldn't be mounted",
        error.BadName => "that account can't be made (check the user name and password)",
        error.Taken => "that user name is one the system has already",
        error.BadZone => "there's no such time zone",
        error.OutOfMemory => "out of memory",
    };
}

/// The time zones to choose from: UTC, then those in zone1970.tab (one per region of the world
/// whose clocks have agreed since 1970), sorted.
fn loadZones(out: *std.ArrayList([]const u8)) void {
    const gpa = std.heap.page_allocator;
    out.append(gpa, "UTC") catch return;
    const text = file.read("/usr/share/zoneinfo/zone1970.tab") catch return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        _ = fields.next();
        _ = fields.next();
        const zone = fields.next() orelse continue;
        out.append(gpa, zone) catch return;
    }
    std.mem.sort([]const u8, out.items[1..], {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
}

// ---- the command line ----

fn printReport(_: ?*anyopaque, fraction: f32, what: []const u8) void {
    rt.out.print("\r[{d:>3}%] {s}\x1b[K", .{ @as(u32, @intFromFloat(fraction * 100)), what });
    rt.out.flush();
}

fn listDisks() void {
    var found: [8]disk.Info = undefined;
    const n = disk.list(&found);
    if (n == 0) rt.out.write("No disks.\n");
    for (found[0..n]) |inf| {
        rt.out.print("/dev/{s}  {d} MiB{s}\n", .{ inf.name[0..3], inf.size / mib, if (inf.in_use) "  (in use: can't install here)" else "" });
    }
}

pub fn main(args: rt.Args) u8 {
    var yes = false;
    var updating = false;
    var target: ?[*:0]const u8 = null;
    var setup = Setup{};
    var user: ?[]const u8 = null;
    var password: ?[]const u8 = null;
    var full_name: []const u8 = "";
    var i: usize = 1;
    while (i < args.argv.len) : (i += 1) {
        const a = args.argv[i];
        const s = std.mem.span(a);
        const value = if (i + 1 < args.argv.len) std.mem.span(args.argv[i + 1]) else null;
        if (std.mem.eql(u8, s, "--list")) {
            listDisks();
            return 0;
        } else if (std.mem.eql(u8, s, "--yes")) {
            yes = true;
        } else if (std.mem.eql(u8, s, "--user") and value != null) {
            user = value;
            i += 1;
        } else if (std.mem.eql(u8, s, "--update")) {
            updating = true;
        } else if (std.mem.eql(u8, s, "--password") and value != null) {
            password = value;
            i += 1;
        } else if (std.mem.eql(u8, s, "--full-name") and value != null) {
            full_name = value.?;
            i += 1;
        } else if (std.mem.eql(u8, s, "--time-zone") and value != null) {
            setup.zone = value.?;
            i += 1;
        } else if (std.mem.startsWith(u8, s, "/dev/")) {
            target = a;
        } else {
            rt.err.write("usage: install [--list] [--update /dev/vdX] [--yes] [--user NAME --password WORDS [--full-name NAME]] [--time-zone ZONE] [/dev/vdX]\n");
            return 2;
        }
    }
    if (user) |name| {
        setup.person = .{ .name = name, .password = password orelse {
            rt.err.write("install: --user needs --password\n");
            return 2;
        }, .full_name = full_name };
        if (checkPerson(setup.person.?)) |why| {
            rt.err.print("install: {s}\n", .{why});
            return 2;
        }
    }
    if (!std.mem.eql(u8, setup.zone, "UTC") and !validZone(setup.zone)) {
        rt.err.print("install: there's no time zone called {s} (see /usr/share/zoneinfo/zone1970.tab)\n", .{setup.zone});
        return 2;
    }
    const path = target orelse return window();
    if (updating) {
        update(path, .{ .f = printReport }) catch |e| {
            rt.out.write("\n");
            rt.err.print("install: {s}\n", .{explain(e)});
            return 1;
        };
        rt.out.print("\nKite on {s} is updated. Files, accounts and apps are as they were.\n", .{std.mem.span(path)});
        return 0;
    }
    if (!yes) {
        rt.out.print("Everything on {s} will be erased. Type yes to install Kite there: ", .{std.mem.span(path)});
        rt.out.flush();
        var answer: [16]u8 = undefined;
        const n = switch (sys.read(0, &answer)) {
            .ok => |n| n,
            .err => 0,
        };
        if (!std.mem.eql(u8, std.mem.trim(u8, answer[0..n], " \r\n"), "yes")) {
            rt.out.write("Not installed.\n");
            return 1;
        }
    }
    install(path, setup, .{ .f = printReport }) catch |e| {
        rt.out.write("\n");
        rt.err.print("install: {s}\n", .{explain(e)});
        return 1;
    };
    rt.out.print("\nKite is installed on {s}. Start the computer from that disk (UEFI) to use it.\n", .{std.mem.span(path)});
    return 0;
}

// ---- the window: one step at a time ----

const Step = enum { welcome, disk, you, zone, summary, working, done, kite };

var app: *gui.App = undefined;
var step: Step = .welcome;
var page_box: *gui.Widget = undefined;
var buttons_box: *gui.Widget = undefined;
var pages: std.EnumArray(Step, *gui.Widget) = undefined;
var step_label: *gui.Widget = undefined;

// The disk step.
var disk_list: *gui.Widget = undefined;
var disk_note: *gui.Widget = undefined;
var infos: [8]disk.Info = undefined;
var choices: [8]usize = undefined; // which infos the list shows (the ones that can be targets)
var shown: usize = 0;
var item_text: [8][64]u8 = undefined;

// The account step.
var full_entry: *gui.Widget = undefined;
var user_entry: *gui.Widget = undefined;
var pass_entry: *gui.Widget = undefined;
var again_entry: *gui.Widget = undefined;
var you_note: *gui.Widget = undefined;
/// The user name as it was last made from the full name: while it's still that, typing the full
/// name keeps it up to date.
var made_name: [33]u8 = undefined;
var made_len: usize = 0;

// The time zone step.
var zones = std.ArrayList([]const u8).empty;
var zone_search: *gui.Widget = undefined;
var zone_list: *gui.Widget = undefined;
var zone_note: *gui.Widget = undefined;
var zone_shown = std.ArrayList([]const u8).empty;
var zone_chosen: []const u8 = "UTC";

// The summary, progress and the end.
var summary_lines: [4]*gui.Widget = undefined;
var erase_check: *gui.Widget = undefined;
var summary_note: *gui.Widget = undefined;
var bar: *gui.Widget = undefined;
var status: *gui.Widget = undefined;
var done_title: *gui.Widget = undefined;
var done_text: *gui.Widget = undefined;
var installed_ok = false;

fn chosenDisk() ?disk.Info {
    const pick = gui.selected(disk_list) orelse return null;
    return infos[choices[pick]];
}

fn diskPath(buf: *[9]u8, inf: disk.Info) [*:0]const u8 {
    buf.* = "/dev/vda\x00".*;
    @memcpy(buf[5..8], inf.name[0..3]);
    return @ptrCast(buf);
}

/// What's on the chosen disk now, in words.
fn whatsOn(inf: disk.Info, buf: []u8) []const u8 {
    var pbuf: [9]u8 = undefined;
    var d = disk.Disk.open(diskPath(&pbuf, inf)) orelse return "something that couldn't be read";
    defer d.close();
    return gpt.describe(d, buf);
}

fn person() Person {
    return .{ .full_name = gui.getText(full_entry), .name = gui.getText(user_entry), .password = gui.getText(pass_entry) };
}

/// Whether the window is open (before, pages are put in place without laying anything out).
var running = false;

fn setKids(w: *gui.Widget, kids: []const *gui.Widget) void {
    if (running) app.setChildren(w, kids) else w.kind.box.children = app.arena.allocator().dupe(*gui.Widget, kids) catch return;
}

fn show(to: Step) void {
    step = to;
    setKids(page_box, &.{pages.get(to)});
    const back = app.button("Back", .{ .f = goBack });
    const next = app.suggestedButton(switch (to) {
        .summary => "Install",
        .done => if (installed_ok) "Restart Now" else "Close",
        else => "Next",
    }, .{ .f = goNext });
    const row: []const *gui.Widget = switch (to) {
        .welcome => &.{next},
        .kite => &.{ back, app.button("Erase and Start Over", .{ .f = startOver }), app.suggestedButton("Update Kite", .{ .f = runUpdate }) },
        .working => &.{},
        .done => if (installed_ok) &.{ app.button("Later", .{ .f = quit }), next } else &.{ back, next },
        else => &.{ back, next },
    };
    // (The label's text first: laying out the row measures it.)
    const n: usize = @intFromEnum(to);
    var buf: [32]u8 = undefined;
    gui.setText(step_label, if (n >= 1 and n <= 4) std.fmt.bufPrint(&buf, "Step {d} of 4", .{n}) catch "" else "");
    setKids(buttons_box, row);
    switch (to) {
        .you => app.setFocus(if (gui.getText(full_entry).len == 0) full_entry else user_entry),
        .zone => app.setFocus(zone_search),
        .summary => fillSummary(),
        else => {},
    }
    if (running) app.redraw();
}

fn quit(a: *gui.App, _: ?*anyopaque) void {
    a.exit();
}

fn goBack(_: *gui.App, _: ?*anyopaque) void {
    show(switch (step) {
        .disk => .welcome,
        .you, .kite => .disk,
        .zone => .you,
        .summary => .zone,
        .done => if (was_update) .kite else .zone,
        else => step,
    });
}

fn goNext(a: *gui.App, _: ?*anyopaque) void {
    switch (step) {
        .welcome => show(.disk),
        .disk => if (chosenDisk() == null) gui.setText(disk_note, "Choose the disk to put Kite on.") else {
            var pbuf: [9]u8 = undefined;
            show(if (hasKite(diskPath(&pbuf, chosenDisk().?))) .kite else .you);
        },
        .you => {
            const p = person();
            if (checkPerson(p)) |why| {
                gui.setText(you_note, why);
            } else if (!std.mem.eql(u8, p.password, gui.getText(again_entry))) {
                gui.setText(you_note, "The two passwords aren't the same.");
            } else {
                gui.setText(you_note, "");
                show(.zone);
            }
        },
        .zone => show(.summary),
        .summary => {
            if (!erase_check.kind.check.on) {
                gui.setText(summary_note, "Tick the box to say it's all right to erase the disk.");
                a.redraw();
                return;
            }
            runInstall();
        },
        .working, .kite => {},
        .done => if (installed_ok) power.now(.restart) else a.exit(),
    }
}

// The account step: the user name follows the full name until it's typed itself.
fn fullNameChanged(_: *gui.App, _: ?*anyopaque) void {
    const current = gui.getText(user_entry);
    if (!std.mem.eql(u8, current, made_name[0..made_len])) return;
    made_len = 0;
    const full = gui.getText(full_entry);
    // The first word, in lowercase letters and digits.
    for (full) |c| {
        if (c == ' ') {
            if (made_len > 0) break else continue;
        }
        const l = std.ascii.toLower(c);
        if (made_len < 32 and (std.ascii.isLower(l) or (made_len > 0 and std.ascii.isDigit(l)))) {
            made_name[made_len] = l;
            made_len += 1;
        }
    }
    gui.setText(user_entry, made_name[0..made_len]);
}

// The time zone step.
fn zoneLabel(buf: []u8, zone: []const u8) []const u8 {
    // "America/Argentina/Buenos_Aires" as "America / Argentina / Buenos Aires".
    var n: usize = 0;
    for (zone) |c| {
        const piece: []const u8 = switch (c) {
            '_' => " ",
            '/' => " / ",
            else => &.{c},
        };
        if (n + piece.len > buf.len) break;
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
    }
    return buf[0..n];
}

var zone_label_buf: [600][48]u8 = undefined;

fn filterZones(_: *gui.App, _: ?*anyopaque) void {
    const gpa = std.heap.page_allocator;
    const words = gui.getText(zone_search);
    zone_shown.clearRetainingCapacity();
    var labels = std.ArrayList([]const u8).empty;
    defer labels.deinit(gpa);
    for (zones.items) |z| {
        if (zone_shown.items.len == zone_label_buf.len) break;
        const label = zoneLabel(&zone_label_buf[zone_shown.items.len], z);
        if (words.len > 0 and std.ascii.findIgnoreCase(label, words) == null and std.ascii.findIgnoreCase(z, words) == null) continue;
        zone_shown.append(gpa, z) catch break;
        labels.append(gpa, label) catch break;
    }
    gui.setItems(zone_list, labels.items);
    // One left: that's the one meant.
    if (zone_shown.items.len == 1) zone_chosen = zone_shown.items[0];
    for (zone_shown.items, 0..) |z, k| {
        if (std.mem.eql(u8, z, zone_chosen)) gui.setSelected(zone_list, k);
    }
    zoneNote();
}

/// Enter in the search: the first zone found.
fn searchEntered(_: *gui.App, _: ?*anyopaque) void {
    if (zone_shown.items.len == 0) return;
    zone_chosen = zone_shown.items[0];
    gui.setSelected(zone_list, 0);
    zoneNote();
}

fn zonePicked(_: *gui.App, _: ?*anyopaque) void {
    if (gui.selected(zone_list)) |k| zone_chosen = zone_shown.items[k];
    zoneNote();
}

/// "It's 14:05 on Monday there now (CET)."
fn zoneNote() void {
    var ts: [2]i64 = .{ 0, 0 };
    _ = sys.syscall2(sys.nr.clock_gettime, 0, @intFromPtr(&ts));
    var local = tz.Local{};
    var pbuf: [128]u8 = undefined;
    if (std.mem.printSentinel(&pbuf, "/usr/share/zoneinfo/{s}", .{zone_chosen}, 0)) |path| {
        if (file.read(path)) |data| {
            defer std.heap.page_allocator.free(data);
            if (tz.Zone.parse(data)) |z| local = z.at(ts[0]);
        } else |_| {}
    } else |_| {}
    const wall = ts[0] + local.offset;
    const minutes = @divFloor(wall, 60);
    const days = @divFloor(wall, 86400);
    const names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    var lbuf: [64]u8 = undefined;
    var buf: [160]u8 = undefined;
    gui.setText(zone_note, std.fmt.bufPrint(&buf, "{s}: it's {d:0>2}:{d:0>2} on {s} there now ({s}).", .{
        zoneLabel(&lbuf, zone_chosen), @as(u32, @intCast(@mod(minutes, 1440))) / 60, @as(u32, @intCast(@mod(minutes, 60))), names[tz.weekday(days)], local.abbrev(),
    }) catch "");
}

fn fillSummary() void {
    const inf = chosenDisk() orelse return;
    var buf: [200]u8 = undefined;
    var what: [160]u8 = undefined;
    gui.setText(summary_lines[0], std.fmt.bufPrint(&buf, "Disk: /dev/{s}, {d} MiB. Everything on it will be erased.", .{ inf.name[0..3], inf.size / mib }) catch "");
    gui.setText(summary_lines[1], std.fmt.bufPrint(&buf, "On it now: {s}.", .{whatsOn(inf, &what)}) catch "");
    const p = person();
    gui.setText(summary_lines[2], if (p.full_name.len > 0)
        std.fmt.bufPrint(&buf, "Your account: {s} ({s}), with the password you chose.", .{ p.full_name, p.name }) catch ""
    else
        std.fmt.bufPrint(&buf, "Your account: {s}, with the password you chose.", .{p.name}) catch "");
    var zbuf: [64]u8 = undefined;
    gui.setText(summary_lines[3], std.fmt.bufPrint(&buf, "Time zone: {s}.", .{zoneLabel(&zbuf, zone_chosen)}) catch "");
    var cbuf: [64]u8 = undefined;
    erase_check.kind.check.label = app.arena.allocator().dupe(u8, std.fmt.bufPrint(&cbuf, "Erase everything on /dev/{s}", .{inf.name[0..3]}) catch "Erase everything on this disk") catch "Erase everything on this disk";
    erase_check.kind.check.on = false;
    gui.setText(summary_note, "");
}

fn windowReport(_: ?*anyopaque, fraction: f32, what: []const u8) void {
    gui.setProgress(bar, fraction);
    gui.setText(status, what);
    app.redraw();
}

fn runInstall() void {
    const inf = chosenDisk() orelse return;
    was_update = false;
    show(.working);
    var pbuf: [9]u8 = undefined;
    const setup = Setup{ .person = person(), .zone = zone_chosen };
    if (install(diskPath(&pbuf, inf), setup, .{ .f = windowReport })) {
        installed_ok = true;
        gui.setText(done_title, "Kite is installed");
        gui.setText(done_text, "Take out the Kite ISO or USB stick, then restart: the computer starts from the disk.");
    } else |e| {
        installed_ok = false;
        var buf: [200]u8 = undefined;
        gui.setText(done_title, "Kite wasn't installed");
        gui.setText(done_text, std.fmt.bufPrint(&buf, "Something went wrong: {s}.", .{explain(e)}) catch "Something went wrong.");
    }
    show(.done);
}

fn startOver(_: *gui.App, _: ?*anyopaque) void {
    show(.you);
}

/// The last thing tried was an update (for Back, when it failed).
var was_update = false;

fn runUpdate(_: *gui.App, _: ?*anyopaque) void {
    const inf = chosenDisk() orelse return;
    was_update = true;
    show(.working);
    var pbuf: [9]u8 = undefined;
    if (update(diskPath(&pbuf, inf), .{ .f = windowReport })) {
        installed_ok = true;
        gui.setText(done_title, "Kite is updated");
        gui.setText(done_text, "Take out the Kite ISO or USB stick, then restart. Everything of yours is as it was.");
    } else |e| {
        installed_ok = false;
        var buf: [200]u8 = undefined;
        gui.setText(done_title, "Kite wasn't updated");
        gui.setText(done_text, std.fmt.bufPrint(&buf, "Something went wrong: {s}.", .{explain(e)}) catch "Something went wrong.");
    }
    show(.done);
}

fn page(title: []const u8, children: []const *gui.Widget) *gui.Widget {
    var all: [12]*gui.Widget = undefined;
    all[0] = app.label(title, .{ .size = 22 });
    @memcpy(all[1..][0..children.len], children);
    return app.vbox(.{ .spacing = 10, .expand = true }, all[0 .. children.len + 1]);
}

fn window() u8 {
    app = gui.App.init("Install Kite") orelse {
        rt.err.write("install: no window (try install --list, install /dev/vdX)\n");
        return 1;
    };

    pages.set(.welcome, page("Welcome to Kite", &.{
        app.label("This puts Kite on a disk of this computer, so it starts", .{}),
        app.label("without the ISO or USB stick (with UEFI).", .{}),
        app.label("It takes four steps: the disk, your account, your time zone,", .{ .dim = true }),
        app.label("and a last look before anything is changed.", .{ .dim = true }),
    }));

    const n = disk.list(&infos);
    var labels: [8][]const u8 = undefined;
    for (infos[0..n], 0..) |inf, k| {
        if (inf.in_use) continue;
        choices[shown] = k;
        labels[shown] = std.fmt.bufPrint(&item_text[shown], "/dev/{s}  ({d} MiB)", .{ inf.name[0..3], inf.size / mib }) catch "disk";
        shown += 1;
    }
    disk_list = app.list();
    disk_list.expand = true;
    gui.setItems(disk_list, labels[0..shown]);
    if (shown == 1) gui.setSelected(disk_list, 0);
    disk_note = app.label(if (shown == 0) "There's no other disk to install on (one this system is using can't be)." else "", .{ .dim = true });
    pages.set(.disk, page("Where should Kite go?", &.{
        app.label("Everything on the disk you choose will be erased.", .{ .dim = true }),
        disk_list,
        disk_note,
    }));

    pages.set(.kite, page("Kite is on this disk already", &.{
        app.label("Update it, and everything of yours stays: files, accounts,", .{}),
        app.label("apps, and the settings you changed.", .{}),
        app.label("Or erase the whole disk and install Kite again from nothing.", .{ .dim = true }),
    }));

    full_entry = app.entry("Your full name (if you like)");
    full_entry.kind.entry.on_change = .{ .f = fullNameChanged };
    user_entry = app.entry("A user name: lowercase, like ana");
    pass_entry = app.secretEntry("Password");
    again_entry = app.secretEntry("The password again");
    again_entry.kind.entry.on_activate = .{ .f = goNext };
    you_note = app.label("", .{ .dim = true });
    pages.set(.you, page("Who are you?", &.{
        app.label("Your account on this computer.", .{ .dim = true }),
        full_entry,
        user_entry,
        pass_entry,
        again_entry,
        you_note,
    }));

    loadZones(&zones);
    zone_search = app.entry("Search: a city or a region");
    zone_search.kind.entry.on_change = .{ .f = filterZones };
    zone_search.kind.entry.on_activate = .{ .f = searchEntered };
    zone_list = app.list();
    zone_list.expand = true;
    zone_list.kind.list.on_select = .{ .f = zonePicked };
    zone_note = app.label("", .{ .dim = true });
    pages.set(.zone, page("Where are you?", &.{ zone_search, zone_list, zone_note }));
    filterZones(app, null);

    for (&summary_lines) |*l| l.* = app.label("", .{});
    erase_check = app.check("Erase everything on this disk", false, null);
    summary_note = app.label("", .{ .dim = true });
    pages.set(.summary, page("Ready to install", &.{
        summary_lines[0], summary_lines[1], summary_lines[2], summary_lines[3],
        app.spacer(),     erase_check,      summary_note,
    }));

    bar = app.progress(0);
    status = app.label("Starting", .{ .dim = true });
    pages.set(.working, page("Putting Kite on the disk", &.{ app.label("This takes a minute or so. Leave the computer on.", .{ .dim = true }), bar, status }));

    done_title = app.label("", .{ .size = 22 });
    done_text = app.label("", .{});
    pages.set(.done, app.vbox(.{ .spacing = 10, .expand = true }, &.{ done_title, done_text }));

    page_box = app.vbox(.{ .expand = true }, &.{pages.get(.welcome)});
    buttons_box = app.hbox(.{ .alignment = .end }, &.{});
    step_label = app.label("", .{ .dim = true });
    const root = app.vbox(.{ .padding = 24, .spacing = 16 }, &.{
        page_box,
        app.hbox(.{}, &.{ step_label, app.spacer(), buttons_box }),
    });
    show(.welcome);
    running = true;
    return app.run(root, 600, 500);
}
