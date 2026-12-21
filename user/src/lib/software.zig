//! Software's packages: the catalog a server offers, and the ones installed here.
//!
//! A server has an `index` (one paragraph of "Key: value" lines per package), NAME.tar.gz for each
//! package and icons.tar (NAME.png for each), all in one folder: Kite's is a release on GitHub (its files can't be
//! in folders). software/build.py makes one in out/software, which run.sh serves.
//!
//! An installed package is unpacked into /var/lib/software/NAME. Its .package/links names the
//! paths it puts on the system; each becomes a symlink into that folder. On an installed system
//! all of that is on the disk and stays. On the ISO the root filesystem is rebuilt from the boot
//! archive every boot: there /var/lib/software is a link to /root/.local/software, on the disk
//! when there is one (`prepareStore`), and init has the packages linked again each time
//! (`pkg activate`).

const std = @import("std");
const rt = @import("rt.zig");
const file = @import("file.zig");
const gzip = @import("gzip.zig");
const tar = @import("tar.zig");
const http = @import("http.zig");
const systembus = @import("systembus.zig");
const sys = rt.sys;

const gpa = std.heap.page_allocator;

pub const store = "/var/lib/software";
/// Where the store really is on the ISO: home, the part that lasts.
const store_in_home = "/root/.local/software";
/// The files of the release "software" on GitHub (.github/workflows/software.yml puts them there).
pub const default_server = "https://github.com/XenoTechWorks/Kite/releases/download/software/";
/// `server=URL` here points Software somewhere else. So does `software=URL` on the kernel's command
/// line: run.sh and the tests give the build machine's out/software that way.
pub const config = "/root/.config/software.conf";

pub const Package = struct {
    name: []const u8 = "",
    title: []const u8 = "",
    category: []const u8 = "",
    version: []const u8 = "",
    about: []const u8 = "",
    run: []const u8 = "",
    terminal: bool = false,
    /// Download, and unpacked, in bytes.
    size: usize = 0,
    installed_size: usize = 0,
    /// Other packages it needs, comma-separated ("mesa, neverball").
    depends: []const u8 = "",
    /// The download's SHA-256, in hexadecimal.
    sha256: []const u8 = "",
};

/// One paragraph of an index (or a package's .package/info).
pub fn parseOne(paragraph: []const u8) Package {
    var p = Package{};
    var lines = std.mem.splitScalar(u8, paragraph, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOf(u8, line, ": ") orelse continue;
        const key = line[0..colon];
        const value = std.mem.trimEnd(u8, line[colon + 2 ..], "\r ");
        if (std.mem.eql(u8, key, "Package")) p.name = value;
        if (std.mem.eql(u8, key, "Title")) p.title = value;
        if (std.mem.eql(u8, key, "SHA256")) p.sha256 = value;
        if (std.mem.eql(u8, key, "Category")) p.category = value;
        if (std.mem.eql(u8, key, "Version")) p.version = value;
        if (std.mem.eql(u8, key, "About")) p.about = value;
        if (std.mem.eql(u8, key, "Run")) p.run = value;
        if (std.mem.eql(u8, key, "Terminal")) p.terminal = std.mem.eql(u8, value, "yes");
        if (std.mem.eql(u8, key, "Size")) p.size = std.fmt.parseInt(usize, value, 10) catch 0;
        if (std.mem.eql(u8, key, "Installed-Size")) p.installed_size = std.fmt.parseInt(usize, value, 10) catch 0;
        if (std.mem.eql(u8, key, "Depends")) p.depends = value;
    }
    return p;
}

/// The packages in an index, into `out` (they point into `text`). Returns how many.
pub fn parseIndex(text: []const u8, out: []Package) usize {
    var n: usize = 0;
    var paragraphs = std.mem.splitSequence(u8, text, "\n\n");
    while (paragraphs.next()) |par| {
        if (n == out.len) break;
        const p = parseOne(par);
        if (validName(p.name)) {
            out[n] = p;
            n += 1;
        }
    }
    return n;
}

/// The names in a Depends list, one at a time.
pub fn dependencies(p: Package) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, p.depends, ", ");
}

/// An installed package that needs `name`, if there is one (its name into `buf`).
pub fn neededBy(name: []const u8, buf: []u8) ?[]const u8 {
    var names_buf: [8192]u8 = undefined;
    var names: [256][]const u8 = undefined;
    const n = installedNames(&names_buf, &names);
    for (names[0..n]) |other| {
        const info = installedInfo(other) orelse continue;
        defer std.heap.page_allocator.free(info);
        var deps = dependencies(parseOne(info));
        while (deps.next()) |d| {
            if (std.mem.eql(u8, d, name)) {
                const len = @min(other.len, buf.len);
                @memcpy(buf[0..len], other[0..len]);
                return buf[0..len];
            }
        }
    }
    return null;
}

/// Names go into paths: lowercase letters, digits and - . + only.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '.') return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '.' or c == '+')) return false;
    }
    return true;
}

// ---- the server ----

/// The server's address, ending in "/": the one set in `config`, or else the one the kernel's
/// command line gives, or else Kite's own.
pub fn server(buf: []u8) []const u8 {
    const url = setting(buf, config, "server=") orelse setting(buf, "/proc/cmdline", "software=") orelse return default_server;
    if (std.mem.endsWith(u8, url, "/")) return url;
    if (url.len == buf.len) return default_server;
    buf[url.len] = '/';
    return buf[0 .. url.len + 1];
}

/// What follows `key` in the file at `path`, copied into buf.
fn setting(buf: []u8, path: [*:0]const u8, key: []const u8) ?[]const u8 {
    const text = file.read(path) catch return null;
    defer gpa.free(text);
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |w| {
        if (!std.mem.startsWith(u8, w, key) or w.len == key.len) continue;
        return std.fmt.bufPrint(buf, "{s}", .{w[key.len..]}) catch null;
    }
    return null;
}

/// Something on the server: "index", "NAME.tar.gz", "icons.tar". The caller frees it.
pub fn fetch(what: []const u8, progress: ?http.Progress) http.Error![]u8 {
    var sbuf: [512]u8 = undefined;
    var ubuf: [700]u8 = undefined;
    const url = std.fmt.bufPrint(&ubuf, "{s}{s}", .{ server(&sbuf), what }) catch return error.BadUrl;
    return http.get(url, progress);
}

// ---- installed packages ----

fn storePath(buf: []u8, name: []const u8, rest: []const u8) ?[*:0]const u8 {
    return (std.fmt.bufPrintSentinel(buf, "{s}/{s}{s}", .{ store, name, rest }, 0) catch return null).ptr;
}

/// What an installed package's .package/info says (the caller frees it), or null when it isn't.
pub fn installedInfo(name: []const u8) ?[]u8 {
    if (!validName(name)) return null;
    var buf: [600]u8 = undefined;
    return file.read(storePath(&buf, name, "/.package/info") orelse return null) catch null;
}

pub fn isInstalled(name: []const u8) bool {
    const text = installedInfo(name) orelse return false;
    gpa.free(text);
    return true;
}

/// The names of the installed packages, one after another into `buf`; returns how many, each
/// in `names`.
pub fn installedNames(buf: []u8, names: [][]const u8) usize {
    const fd: i32 = switch (sys.open(store, sys.O_RDONLY | sys.O_DIRECTORY, 0)) {
        .ok => |fd| @intCast(fd),
        .err => return 0,
    };
    defer sys.close(fd);
    var count: usize = 0;
    var used: usize = 0;
    var dents: [8192]u8 align(8) = undefined;
    while (true) {
        const n = switch (sys.check(sys.syscall3(sys.nr.getdents64, @bitCast(@as(isize, fd)), @intFromPtr(&dents), dents.len))) {
            .ok => |n| n,
            .err => break,
        };
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            at += reclen;
            if (!validName(name) or count == names.len or used + name.len > buf.len) continue;
            if (!isInstalled(name)) continue; // half unpacked, or not a package
            @memcpy(buf[used..][0..name.len], name);
            names[count] = buf[used..][0..name.len];
            used += name.len;
            count += 1;
        }
    }
    std.mem.sort([]const u8, names[0..count], {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return count;
}

pub const Linked = struct { linked: usize = 0, taken: usize = 0, missing: usize = 0 };

/// Puts an installed package's links in place: each path it names becomes a symlink into its
/// folder, unless something is there already. That's fine when it's another package's copy of
/// a file both have (a library); anything else is counted in `taken`.
pub fn activate(name: []const u8) Linked {
    var result = Linked{};
    var buf: [600]u8 = undefined;
    const links = file.read(storePath(&buf, name, "/.package/links") orelse return result) catch return result;
    defer gpa.free(links);
    var lines = std.mem.splitScalar(u8, links, '\n');
    while (lines.next()) |rel| {
        if (!tar.safeName(rel)) continue;
        var dbuf: [1100]u8 = undefined;
        var tbuf: [1300]u8 = undefined;
        const dest = std.fmt.bufPrintSentinel(&dbuf, "/{s}", .{rel}, 0) catch continue;
        const target = std.fmt.bufPrintSentinel(&tbuf, "{s}/{s}/{s}", .{ store, name, rel }, 0) catch continue;
        var st: sys.Stat = undefined;
        // A file it says it has but hasn't (an install that was cut off): no link to nothing.
        if (sys.lstat(target, &st) != .ok) {
            result.missing += 1;
            continue;
        }
        if (sys.lstat(dest, &st) == .ok) {
            var lbuf: [1300]u8 = undefined;
            const there = readLink(dest, &lbuf) orelse "";
            if (std.mem.eql(u8, there, target)) {
                result.linked += 1;
                continue;
            }
            if (std.mem.startsWith(u8, there, store ++ "/")) {
                // Another package's copy: fine, unless that one's file isn't there. Then it's ours.
                if (sys.stat(dest, &st) == .ok) {
                    result.linked += 1;
                    continue;
                }
                file.remove(dest);
            } else {
                result.taken += 1;
                continue;
            }
        }
        file.makeParents(dest);
        if (sys.check(sys.syscall3(266, @intFromPtr(target.ptr), @bitCast(@as(isize, -100)), @intFromPtr(dest.ptr))) == .ok) // symlinkat
            result.linked += 1
        else
            result.taken += 1;
    }
    return result;
}

fn readLink(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    return switch (sys.check(sys.syscall3(sys.nr.readlink, @intFromPtr(path), @intFromPtr(buf.ptr), buf.len))) {
        .ok => |n| buf[0..n],
        .err => null,
    };
}

/// Links every installed package; returns how many there are. Ones with files missing (cut off
/// while being installed) are named in `damaged` (comma-separated), to be installed again.
/// Makes the store's folder: on the disk on an installed system; on the ISO a link to the one in
/// /root (init calls this before linking the packages in).
pub fn prepareStore() void {
    file.makePath("/var/lib");
    if (file.rootOnDisk()) {
        file.makeDir(store, 0o755);
        return;
    }
    file.makePath(store_in_home);
    var st: sys.Stat = undefined;
    if (sys.lstat(store, &st) != .ok) _ = sys.syscall2(88, @intFromPtr(store_in_home), @intFromPtr(store)); // symlink
}

pub fn activateAll() usize {
    var d: [512]u8 = undefined;
    return activateAllNoting(&d).count;
}

pub const Activated = struct { count: usize, damaged: []const u8 };

pub fn activateAllNoting(damaged: []u8) Activated {
    var buf: [8192]u8 = undefined;
    var names: [256][]const u8 = undefined;
    const n = installedNames(&buf, &names);
    var used: usize = 0;
    for (names[0..n]) |name| {
        if (activate(name).missing > 0 and used + name.len + 2 <= damaged.len) {
            if (used > 0) {
                @memcpy(damaged[used..][0..2], ", ");
                used += 2;
            }
            @memcpy(damaged[used..][0..name.len], name);
            used += name.len;
        }
    }
    return .{ .count = n, .damaged = damaged[0..used] };
}

pub const InstallError = error{ NotAPackage, CantWrite, OutOfMemory };

/// Downloads a package to the disk, beside the store (big ones needn't fit in memory). Returns
/// where it is; the caller removes it once it's installed. `sha256` is what the index says about
/// it ("" when it says nothing): anything else that comes is thrown away.
pub fn download(name: []const u8, sha256: []const u8, buf: []u8, progress: ?http.Progress) (http.Error || error{WrongFile})![:0]const u8 {
    file.makePath(store);
    const path = std.fmt.bufPrintSentinel(buf, "{s}/.download-{s}.tar.gz", .{ store, name }, 0) catch return error.BadUrl;
    var sbuf: [512]u8 = undefined;
    var ubuf: [700]u8 = undefined;
    const url = std.fmt.bufPrint(&ubuf, "{s}{s}.tar.gz", .{ server(&sbuf), name }) catch return error.BadUrl;
    _ = http.getToFile(url, path.ptr, progress) catch |e| {
        file.remove(path.ptr);
        return e;
    };
    if (sha256.len > 0 and !hasHash(path.ptr, sha256)) {
        file.remove(path.ptr);
        return error.WrongFile;
    }
    return path;
}

/// Whether the file at `path` has this SHA-256.
fn hasHash(path: [*:0]const u8, wanted: []const u8) bool {
    const fd: i32 = switch (sys.open(path, sys.O_RDONLY, 0)) {
        .ok => |fd| @intCast(fd),
        .err => return false,
    };
    defer sys.close(fd);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [64 * 1024]u8 = undefined;
    while (true) switch (sys.read(fd, &chunk)) {
        .ok => |n| if (n == 0) break else h.update(chunk[0..n]),
        .err => |e| if (e != sys.EINTR) return false,
    };
    const hex = std.fmt.bytesToHex(h.finalResult(), .lower);
    return std.ascii.eqlIgnoreCase(&hex, wanted);
}

/// Installs a downloaded NAME.tar.gz from the disk, unpacking it as it's read.
pub fn installFile(name: []const u8, path: [*:0]const u8) InstallError!Linked {
    if (!validName(name)) return error.NotAPackage;
    const fd: i32 = switch (sys.open(path, sys.O_RDONLY, 0)) {
        .ok => |fd| @intCast(fd),
        .err => return error.NotAPackage,
    };
    defer sys.close(fd);
    const inbuf = gpa.alloc(u8, 64 * 1024) catch return error.OutOfMemory;
    defer gpa.free(inbuf);
    var fr = tar.FdReader.init(fd, inbuf);
    const window = gpa.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory;
    defer gpa.free(window);
    var d = std.compress.flate.Decompress.init(&fr.interface, .gzip, window);
    return installFrom(name, &d.reader);
}

/// Unpacks a downloaded NAME.tar.gz (in memory) into the store and links it in.
pub fn install(name: []const u8, gz: []const u8) InstallError!Linked {
    if (!validName(name)) return error.NotAPackage;
    var in: std.Io.Reader = .fixed(gz);
    const window = gpa.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory;
    defer gpa.free(window);
    var d = std.compress.flate.Decompress.init(&in, .gzip, window);
    return installFrom(name, &d.reader);
}

/// Unpacks a package's tar into the store and links it in. One already installed under that
/// name is replaced.
fn installFrom(name: []const u8, data: *std.Io.Reader) InstallError!Linked {

    // Unpacked beside the store's packages under a name that isn't one (it starts with a dot),
    // and renamed into place only once every file is written: if it's cut off (a full disk, the
    // machine switched off), nothing is left that looks installed.
    var tbuf: [600]u8 = undefined;
    const tmp = (std.fmt.bufPrintSentinel(&tbuf, "{s}/.partial-{s}", .{ store, name }, 0) catch return error.CantWrite).ptr;
    _ = file.removeTree(tmp);
    file.makePath(std.mem.span(tmp));
    var here: [1024]u8 = undefined;
    const cwd = switch (sys.check(sys.syscall2(sys.nr.getcwd, @intFromPtr(&here), here.len))) {
        .ok => std.mem.sliceTo(&here, 0),
        .err => "/",
    };
    if (sys.check(sys.syscall1(sys.nr.chdir, @intFromPtr(tmp))) != .ok) return error.CantWrite;
    const failed = tar.extractFrom(data, null, false);
    var back: [1025]u8 = undefined;
    if (rt.cstr(&back, cwd)) |c| _ = sys.syscall1(sys.nr.chdir, @intFromPtr(c));
    // It must be one of ours (it has .package/info), and all there.
    var ibuf: [700]u8 = undefined;
    var st: sys.Stat = undefined;
    const info = (std.fmt.bufPrintSentinel(&ibuf, "{s}/.package/info", .{std.mem.span(tmp)}, 0) catch return error.CantWrite).ptr;
    if (sys.stat(info, &st) != .ok) {
        _ = file.removeTree(tmp);
        return error.NotAPackage;
    }
    if (failed > 0) {
        _ = file.removeTree(tmp);
        return error.CantWrite;
    }
    if (isInstalled(name)) _ = remove(name);
    var buf: [600]u8 = undefined;
    const dir = storePath(&buf, name, "") orelse return error.CantWrite;
    _ = file.removeTree(dir); // anything left there that wasn't a whole package
    if (sys.check(sys.syscall2(sys.nr.rename, @intFromPtr(tmp), @intFromPtr(dir))) != .ok) {
        _ = file.removeTree(tmp);
        return error.CantWrite;
    }
    const linked = activate(name);
    // D-Bus's system bus starts now, not at the next boot (Flatpak needs it to run apps).
    if (std.mem.eql(u8, name, "dbus")) _ = systembus.start();
    return linked;
}

/// Takes a package's links away and deletes its folder. Files it shared with other packages
/// are linked to theirs instead.
pub fn remove(name: []const u8) bool {
    if (!isInstalled(name)) return false;
    var buf: [600]u8 = undefined;
    if (file.read(storePath(&buf, name, "/.package/links") orelse return false)) |links| {
        defer gpa.free(links);
        var lines = std.mem.splitScalar(u8, links, '\n');
        while (lines.next()) |rel| {
            if (!tar.safeName(rel)) continue;
            var dbuf: [1100]u8 = undefined;
            var tbuf: [1300]u8 = undefined;
            var lbuf: [1300]u8 = undefined;
            const dest = std.fmt.bufPrintSentinel(&dbuf, "/{s}", .{rel}, 0) catch continue;
            const target = std.fmt.bufPrint(&tbuf, "{s}/{s}/{s}", .{ store, name, rel }) catch continue;
            if (std.mem.eql(u8, readLink(dest, &lbuf) orelse "", target)) file.remove(dest);
        }
    } else |_| {}
    const ok = file.removeTree(storePath(&buf, name, "") orelse return false);
    _ = activateAll();
    return ok;
}
