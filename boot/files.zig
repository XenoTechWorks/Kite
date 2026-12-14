//! Where the kernel and the boot archive are read from: the FAT partition the firmware started us
//! from (an installed system), or, on the ISO (as a disc or written to a USB stick), the ISO 9660
//! file system around it, which firmware can't read itself. Its Joliet names are used: they're
//! the files' own.

const std = @import("std");
const uefi = std.os.uefi;
const File = uefi.protocol.File;
const BlockIo = uefi.protocol.BlockIo;

pub const Buffer = []align(4096) u8;
pub const Error = error{ NotFound, ReadFailed, OutOfMemory };
/// Called as a file is read: how much so far.
pub const Progress = ?*const fn (done: usize) void;

const chunk = 1 << 20;

pub const Volume = union(enum) {
    fat: *File,
    iso: Iso,

    pub fn size(self: Volume, path: []const u8) Error!usize {
        switch (self) {
            .fat => |root| {
                const f = try openFat(root, path);
                defer f.close() catch {};
                return fatSize(f);
            },
            .iso => |iso| return (try iso.find(path)).size,
        }
    }

    /// A whole file, in pages of its own (of loader data).
    pub fn read(self: Volume, path: []const u8, progress: Progress) Error!Buffer {
        switch (self) {
            .fat => |root| {
                const f = try openFat(root, path);
                defer f.close() catch {};
                const total = try fatSize(f);
                const buf = try pages(total);
                var done: usize = 0;
                while (done < total) {
                    const n = f.read(buf[done..@min(done + chunk, total)]) catch return error.ReadFailed;
                    if (n == 0) return error.ReadFailed;
                    done += n;
                    if (progress) |p| p(done);
                }
                return buf[0..total];
            },
            .iso => |iso| {
                const found = try iso.find(path);
                // (Read in whole sectors.)
                const buf = try pages(std.mem.alignForward(usize, found.size, Iso.sector));
                var done: usize = 0;
                while (done < found.size) {
                    const n = @min(chunk, buf.len - done);
                    try iso.sectors(found.at + done / Iso.sector, buf[done..][0..n]);
                    done += n;
                    if (progress) |p| p(@min(done, found.size));
                }
                return buf[0..found.size];
            },
        }
    }
};

/// The volume with `wanted` on it: the one we came from if it has it, or an ISO, or any other.
pub fn find(wanted: []const u8) ?Volume {
    const bs = uefi.system_table.boot_services.?;
    if (bs.handleProtocol(uefi.protocol.LoadedImage, uefi.handle) catch null) |image| {
        if (image.device_handle) |device| {
            if (fatWith(device, wanted)) |v| return v;
        }
    }
    const disks = (bs.locateHandleBuffer(.{ .by_protocol = &BlockIo.guid }) catch null) orelse &.{};
    for (disks) |handle| {
        const io = (bs.handleProtocol(BlockIo, handle) catch null) orelse continue;
        const iso = Iso.open(io) orelse continue;
        _ = iso.find(wanted) catch continue;
        return .{ .iso = iso };
    }
    const volumes = (bs.locateHandleBuffer(.{ .by_protocol = &uefi.protocol.SimpleFileSystem.guid }) catch null) orelse &.{};
    for (volumes) |handle| {
        if (fatWith(handle, wanted)) |v| return v;
    }
    return null;
}

/// Pages for `n` bytes, anywhere.
pub fn pages(n: usize) Error!Buffer {
    const bs = uefi.system_table.boot_services.?;
    const got = bs.allocatePages(.any, .loader_data, @max(1, (n + 4095) / 4096)) catch return error.OutOfMemory;
    return @as([*]align(4096) u8, @ptrCast(got.ptr))[0 .. got.len * 4096];
}

fn fatWith(handle: uefi.Handle, wanted: []const u8) ?Volume {
    const bs = uefi.system_table.boot_services.?;
    const fs = (bs.handleProtocol(uefi.protocol.SimpleFileSystem, handle) catch null) orelse return null;
    const root = fs.openVolume() catch return null;
    const f = openFat(root, wanted) catch {
        root.close() catch {};
        return null;
    };
    f.close() catch {};
    return .{ .fat = root };
}

fn openFat(root: *File, path: []const u8) Error!*File {
    var name: [256:0]u16 = undefined;
    if (path.len >= name.len) return error.NotFound;
    for (path, 0..) |c, i| name[i] = if (c == '/') '\\' else c;
    name[path.len] = 0;
    return root.open(name[0..path.len :0], .read, .{}) catch |e| switch (e) {
        error.NotFound => error.NotFound,
        else => error.ReadFailed,
    };
}

fn fatSize(f: *File) Error!usize {
    f.setPosition(std.math.maxInt(u64)) catch return error.ReadFailed; // the end
    const n = f.getPosition() catch return error.ReadFailed;
    f.setPosition(0) catch return error.ReadFailed;
    return @intCast(n);
}

pub const Iso = struct {
    io: *BlockIo,
    root_at: u64,
    root_size: usize,

    const sector = 2048;
    const Found = struct { at: u64, size: usize, dir: bool };

    var scratch: [sector]u8 align(4096) = undefined;

    fn open(io: *BlockIo) ?Iso {
        const media = io.media;
        if (!media.media_present or media.block_size == 0 or sector % media.block_size != 0) return null;
        var self: Iso = .{ .io = io, .root_at = 0, .root_size = 0 };
        // The volume descriptors start at sector 16. A "supplementary" one with a Unicode escape
        // sequence is Joliet's.
        for (16..32) |at| {
            self.sectors(at, &scratch) catch return null;
            if (!std.mem.eql(u8, scratch[1..6], "CD001") or scratch[0] == 255) return null;
            if (scratch[0] == 2 and scratch[88] == '%' and scratch[89] == '/') {
                self.root_at = std.mem.readInt(u32, scratch[156 + 2 ..][0..4], .little);
                self.root_size = std.mem.readInt(u32, scratch[156 + 10 ..][0..4], .little);
                return self;
            }
        }
        return null;
    }

    fn sectors(self: Iso, at: u64, buf: []u8) Error!void {
        const per = sector / self.io.media.block_size;
        self.io.readBlocks(self.io.media.media_id, at * per, buf) catch return error.ReadFailed;
    }

    fn find(self: Iso, path: []const u8) Error!Found {
        var here: Found = .{ .at = self.root_at, .size = self.root_size, .dir = true };
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (!here.dir) return error.NotFound;
            here = try self.entry(here, part) orelse return error.NotFound;
        }
        return here;
    }

    fn entry(self: Iso, dir: Found, name: []const u8) Error!?Found {
        for (0..(dir.size + sector - 1) / sector) |i| {
            try self.sectors(dir.at + i, &scratch);
            var at: usize = 0;
            // Entries don't cross sectors; a length of 0 ends this one's.
            while (at + 33 < sector and scratch[at] != 0) : (at += scratch[at]) {
                const record = scratch[at..@min(at + scratch[at], sector)];
                if (record.len < 34 or 33 + @as(usize, record[32]) > record.len) break;
                if (!sameName(record[33..][0..record[32]], name)) continue;
                return .{
                    .at = std.mem.readInt(u32, record[2..6], .little),
                    .size = std.mem.readInt(u32, record[10..14], .little),
                    .dir = record[25] & 2 != 0,
                };
            }
        }
        return null;
    }

    /// Joliet names are big-endian UTF-16, and may end in a version (";1").
    fn sameName(raw: []const u8, name: []const u8) bool {
        if (raw.len < name.len * 2) return false;
        for (name, 0..) |c, i| {
            if (raw[i * 2] != 0 or raw[i * 2 + 1] != c) return false;
        }
        return raw.len == name.len * 2 or raw[name.len * 2 + 1] == ';';
    }
};
