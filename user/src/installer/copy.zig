//! Copying the system onto the disk: every folder, file and symlink in the boot archive (a "newc"
//! cpio, /boot/initramfs.cpio, what the ISO runs from memory) written under a folder where the new
//! system partition is mounted, with the archive's permissions. The archive is read as it goes,
//! never whole: it's about 100 MB.
//!
//! The same for an update, onto a system that's been used. Each file is written beside the old one
//! and then takes its name, so whenever it stops, every file is either the old or the new one. What
//! the person made their own stays: with the system goes a list of what it came with (`list_path`:
//! each file's checksum), and a settings file (in /etc or /root) that isn't as the list says was
//! changed by somebody and is left alone. Files the old system came with and the new one doesn't
//! are removed, unless they were changed.

const std = @import("std");
const sys = @import("../lib/sys.zig");
const file = @import("../lib/file.zig");

pub const Error = error{ Source, Io, NoSpace, OutOfMemory };

/// Told how many bytes of the archive are done, of how many.
pub const Progress = struct {
    ctx: ?*anyopaque = null,
    f: *const fn (?*anyopaque, done: u64, total: u64) void,
};

const nr_pread64 = 17;
const nr_symlink = 88;
const nr_readlink = 89;
const nr_chmod = 90;
const nr_fchmod = 91;
const ENOSPC = 28;

const S_IFMT = 0o170000;
const S_IFDIR = 0o040000;
const S_IFREG = 0o100000;
const S_IFLNK = 0o120000;

const chunk = 1024 * 1024;

/// What the system came with: a line for each file or symlink, "f 1a2b3c4d bin/ls" (the CRC-32 of
/// what's in it, or of where the link points) or "l ...".
pub const list_path = "/var/lib/kite/files";
/// A file being written, until it takes its name.
const unfinished = ".kite-new";

const Known = struct { link: bool, crc: u32 };
const List = std.StringHashMapUnmanaged(Known);
const gpa = std.heap.page_allocator;

fn loadList(into: []const u8, out: *List) void {
    var buf: [256]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ into, list_path }, 0) catch return;
    const text = file.read(path) catch return; // (kept: the names point into it)
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len < 12 or line[1] != ' ' or line[10] != ' ') continue;
        const crc = std.fmt.parseInt(u32, line[2..10], 16) catch continue;
        out.put(gpa, line[11..], .{ .link = line[0] == 'l', .crc = crc }) catch return;
    }
}

/// The checksum of what's at `path` now, as the list has it; null when there's no such thing (or
/// it's a folder).
fn now(path: [:0]const u8) ?Known {
    var st: sys.Stat = undefined;
    if (sys.lstat(path, &st) != .ok) return null;
    switch (st.mode & S_IFMT) {
        S_IFLNK => {
            var target: [4096]u8 = undefined;
            return switch (sys.check(sys.syscall3(nr_readlink, @intFromPtr(path.ptr), @intFromPtr(&target), target.len))) {
                .ok => |n| .{ .link = true, .crc = std.hash.Crc32.hash(target[0..n]) },
                .err => null,
            };
        },
        S_IFREG => {
            const data = file.read(path) catch return null;
            defer gpa.free(data);
            return .{ .link = false, .crc = std.hash.Crc32.hash(data) };
        },
        else => return null,
    }
}

/// Settings: what's here may be somebody's own work.
fn isSettings(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "etc/") or std.mem.startsWith(u8, name, "root/");
}

/// Whether an update leaves what's at `path` as it is: a settings file that isn't what the old
/// system came with. (Without a list, from before there was one, any that's there.)
fn keeps(old: *const List, name: []const u8, path: [:0]const u8) bool {
    if (!isSettings(name)) return false;
    const here = now(path) orelse return false;
    const was = old.get(name) orelse return true;
    return !std.meta.eql(here, was);
}

fn rename(from: [:0]const u8, to: [:0]const u8) Error!void {
    if (sys.check(sys.syscall2(sys.nr.rename, @intFromPtr(from.ptr), @intFromPtr(to.ptr))) == .err) return error.Io;
}

fn hex(field: []const u8) u64 {
    var n: u64 = 0;
    for (field) |c| n = n * 16 + (std.fmt.charToDigit(c, 16) catch 0);
    return n;
}

/// Reads exactly `buf.len` bytes of the archive at `at`.
fn readAt(fd: i32, at: u64, buf: []u8) Error!void {
    var done: usize = 0;
    while (done < buf.len) {
        switch (sys.check(sys.syscall4(nr_pread64, @bitCast(@as(isize, fd)), @intFromPtr(buf[done..].ptr), buf.len - done, at + done))) {
            .ok => |n| {
                if (n == 0) return error.Source;
                done += n;
            },
            .err => |e| if (e != sys.EINTR) return error.Source,
        }
    }
}

fn writeAll(fd: i32, data: []const u8) Error!void {
    var done: usize = 0;
    while (done < data.len) {
        switch (sys.write(fd, data[done..])) {
            .ok => |n| done += n,
            .err => |e| if (e == ENOSPC) return error.NoSpace else if (e != sys.EINTR) return error.Io,
        }
    }
}

fn failure(e: u16) Error {
    return if (e == ENOSPC) error.NoSpace else error.Io;
}

/// Makes the folder `path` (and any missing above it) with permissions `mode`; one that's there
/// already just gets the permissions.
pub fn makeDir(path: [:0]u8, mode: u32) Error!void {
    switch (sys.check(sys.syscall2(sys.nr.mkdir, @intFromPtr(path.ptr), mode))) {
        .ok => {},
        .err => |e| switch (e) {
            sys.EEXIST => {},
            sys.ENOENT => {
                try makeParent(path);
                switch (sys.check(sys.syscall2(sys.nr.mkdir, @intFromPtr(path.ptr), mode))) {
                    .ok => {},
                    .err => |again| if (again != sys.EEXIST) return failure(again),
                }
            },
            else => return failure(e),
        },
    }
    if (sys.check(sys.syscall2(nr_chmod, @intFromPtr(path.ptr), mode)) == .err) return error.Io;
}

/// Makes the folders above `path` (a missing parent: archives usually list folders first, but
/// needn't).
fn makeParent(path: [:0]u8) Error!void {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.Io;
    if (slash == 0) return error.Io;
    path[slash] = 0;
    defer path[slash] = '/';
    try makeDir(path[0..slash :0], 0o755);
}

/// Going through the archive, an entry at a time.
const Archive = struct {
    fd: i32,
    total: u64,
    pos: u64 = 0,
    name_buf: [4096]u8 = undefined,

    const Entry = struct { name: []const u8, mode: u32, size: u64, data_at: u64 };

    fn open(path: [*:0]const u8) Error!Archive {
        var st: sys.Stat = undefined;
        if (sys.stat(path, &st) != .ok) return error.Source;
        return switch (sys.open(path, sys.O_RDONLY | sys.O_CLOEXEC, 0)) {
            .ok => |fd| .{ .fd = @intCast(fd), .total = @intCast(st.size) },
            .err => error.Source,
        };
    }

    fn close(a: *Archive) void {
        sys.close(a.fd);
    }

    /// The next entry (its name is good until the one after), or null at the end.
    fn next(a: *Archive) Error!?Entry {
        while (a.pos + 110 <= a.total) {
            var header: [110]u8 = undefined;
            try readAt(a.fd, a.pos, &header);
            if (!std.mem.eql(u8, header[0..6], "070701")) return error.Source;
            const size = hex(header[54..62]);
            const name_len = hex(header[94..102]);
            if (name_len == 0 or name_len > a.name_buf.len) return error.Source;
            try readAt(a.fd, a.pos + 110, a.name_buf[0..name_len]);
            const data_at = std.mem.alignForward(u64, a.pos + 110 + name_len, 4);
            a.pos = std.mem.alignForward(u64, data_at + size, 4);
            var name: []const u8 = a.name_buf[0 .. name_len - 1]; // (without its 0)
            if (std.mem.eql(u8, name, "TRAILER!!!")) return null;
            while (std.mem.startsWith(u8, name, "./")) name = name[2..];
            name = std.mem.trimStart(u8, name, "/");
            if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
            return .{ .name = name, .mode = @intCast(hex(header[14..22])), .size = size, .data_at = data_at };
        }
        return null;
    }
};

/// One small file of the archive, or null when it hasn't got it. The caller frees it.
pub fn one(archive_path: [*:0]const u8, name: []const u8) Error!?[]u8 {
    var from = try Archive.open(archive_path);
    defer from.close();
    while (try from.next()) |e| {
        if (e.mode & S_IFMT != S_IFREG or !std.mem.eql(u8, e.name, name)) continue;
        const data = try gpa.alloc(u8, @intCast(e.size));
        errdefer gpa.free(data);
        try readAt(from.fd, e.data_at, data);
        return data;
    }
    return null;
}

/// How many free bytes an update of the system in `into` takes: what the new files are bigger
/// than the old ones, and the biggest of them once more (old and new are there together).
pub fn updateNeeds(archive_path: [*:0]const u8, into: []const u8) Error!u64 {
    var from = try Archive.open(archive_path);
    defer from.close();
    var grows: u64 = 0;
    var biggest: u64 = 0;
    var buf: [4096 + 256]u8 = undefined;
    while (try from.next()) |e| {
        if (e.mode & S_IFMT != S_IFREG) continue;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ into, e.name }, 0) catch return error.Source;
        var st: sys.Stat = undefined;
        const had: u64 = if (sys.lstat(path, &st) == .ok and st.mode & S_IFMT == S_IFREG) @intCast(st.size) else 0;
        const blocks = std.mem.alignForward(u64, e.size, 4096);
        grows += blocks -| std.mem.alignForward(u64, had, 4096);
        biggest = @max(biggest, blocks);
    }
    return grows + biggest;
}

/// Copies every entry of the archive at `archive` into the folder `into`, which is empty, or with
/// `updating` has an older system in it.
pub fn archive(archive_path: [*:0]const u8, into: []const u8, updating: bool, progress: Progress) Error!void {
    var old = List.empty;
    if (updating) loadList(into, &old);
    var list = std.ArrayList(u8).empty;
    defer list.deinit(gpa);
    var new_names = std.StringHashMapUnmanaged(void).empty;
    var new_buf: [4096 + 300]u8 = undefined;

    var from = try Archive.open(archive_path);
    defer from.close();
    const fd = from.fd;
    const total = from.total;

    const buf = gpa.alloc(u8, chunk) catch return error.OutOfMemory;
    defer gpa.free(buf);
    var path_buf: [4096 + 256]u8 = undefined;
    var reported: u64 = 0;
    while (try from.next()) |entry| {
        const name = entry.name;
        const mode = entry.mode;
        const size = entry.size;
        const data_at = entry.data_at;
        const path = std.mem.printSentinel(&path_buf, "{s}/{s}", .{ into, name }, 0) catch return error.Source;
        const perms = mode & 0o7777;

        switch (mode & S_IFMT) {
            S_IFDIR => try makeDir(path, perms),
            S_IFREG => {
                const skip = updating and keeps(&old, name, path);
                const beside = std.fmt.bufPrintSentinel(&new_buf, "{s}{s}", .{ path, if (updating) unfinished else "" }, 0) catch return error.Source;
                var crc = std.hash.Crc32.init();
                const flags = sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC;
                const out: i32 = if (skip) -1 else switch (sys.open(beside, flags, perms)) {
                    .ok => |o| @intCast(o),
                    .err => |e| if (e != sys.ENOENT) return failure(e) else blk: {
                        try makeParent(path);
                        break :blk switch (sys.open(beside, flags, perms)) {
                            .ok => |o| @intCast(o),
                            .err => |again| return failure(again),
                        };
                    },
                };
                defer if (!skip) sys.close(out);
                errdefer if (updating and !skip) file.remove(beside);
                var done: u64 = 0;
                while (done < size) {
                    const n: usize = @intCast(@min(size - done, chunk));
                    try readAt(fd, data_at + done, buf[0..n]);
                    crc.update(buf[0..n]);
                    if (!skip) try writeAll(out, buf[0..n]);
                    done += n;
                    if (data_at + done - reported >= 4 * chunk) {
                        reported = data_at + done;
                        progress.f(progress.ctx, reported, total);
                    }
                }
                // (Set-user-id and the like aren't left to the file's creation.)
                if (!skip) {
                    if (sys.check(sys.syscall2(nr_fchmod, @bitCast(@as(isize, out)), perms)) == .err) return error.Io;
                    if (updating) try rename(beside, path);
                }
                try note(&list, &new_names, 'f', crc.final(), name);
            },
            S_IFLNK => {
                if (size == 0 or size >= 4096) return error.Source;
                var target: [4096]u8 = undefined;
                try readAt(fd, data_at, target[0..size]);
                target[size] = 0;
                const crc = std.hash.Crc32.hash(target[0..size]);
                try note(&list, &new_names, 'l', crc, name);
                if (updating) {
                    const here = now(path);
                    if (here != null and here.?.link and here.?.crc == crc) continue;
                    if (keeps(&old, name, path)) continue;
                    const beside = std.fmt.bufPrintSentinel(&new_buf, "{s}{s}", .{ path, unfinished }, 0) catch return error.Source;
                    file.remove(beside);
                    var made = sys.check(sys.syscall2(nr_symlink, @intFromPtr(&target), @intFromPtr(beside.ptr)));
                    if (made == .err and made.err == sys.ENOENT) {
                        try makeParent(path);
                        made = sys.check(sys.syscall2(nr_symlink, @intFromPtr(&target), @intFromPtr(beside.ptr)));
                    }
                    if (made == .err) return failure(made.err);
                    errdefer file.remove(beside);
                    try rename(beside, path);
                    continue;
                }
                var r = sys.check(sys.syscall2(nr_symlink, @intFromPtr(&target), @intFromPtr(path.ptr)));
                if (r == .err and r.err == sys.ENOENT) {
                    try makeParent(path);
                    r = sys.check(sys.syscall2(nr_symlink, @intFromPtr(&target), @intFromPtr(path.ptr)));
                }
                if (r == .err and r.err != sys.EEXIST) return failure(r.err);
            },
            else => {}, // (devices and the like: the kernel makes its own)
        }
    }
    // What the old system came with and this one doesn't goes, if nobody changed it.
    var it = old.iterator();
    while (it.next()) |e| {
        if (new_names.contains(e.key_ptr.*) or std.mem.indexOf(u8, e.key_ptr.*, "..") != null) continue;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ into, e.key_ptr.* }, 0) catch continue;
        const here = now(path) orelse continue;
        if (std.meta.eql(here, e.value_ptr.*)) file.remove(path);
    }
    // The new list last: stopped before here, the next update goes by the old one again.
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}{s}", .{ into, list_path }, 0) catch return error.Source;
    const beside = std.fmt.bufPrintSentinel(&new_buf, "{s}{s}", .{ path, unfinished }, 0) catch return error.Source;
    file.makeParents(path);
    file.write(beside, list.items, 0o644) catch return error.Io;
    try rename(beside, path);
    progress.f(progress.ctx, total, total);
}

/// A line of the list, and the name among the new system's.
fn note(list: *std.ArrayList(u8), names: *std.StringHashMapUnmanaged(void), kind: u8, crc: u32, name: []const u8) Error!void {
    var buf: [16]u8 = undefined;
    try list.appendSlice(gpa, std.fmt.bufPrint(&buf, "{c} {x:0>8} ", .{ kind, crc }) catch unreachable);
    try list.appendSlice(gpa, name);
    try list.append(gpa, '\n');
    try names.put(gpa, try gpa.dupe(u8, name), {});
}
