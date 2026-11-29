//! Ubuntu's packages, for `pkg update`, `pkg search` and `pkg install NAME`: Ubuntu 24.04's lists
//! (main and universe, from archive.ubuntu.com over plain HTTP), what a package needs, and its
//! .deb unpacked into Software's store (lib/software.zig), so it stays installed after a restart.
//!
//! What the system has itself (its C library, our SDL 2, Debian's own tools) is never fetched. A
//! package's libraries are linked into /usr/lib only when nothing of that name is there, so a
//! system library always wins over an older one of Ubuntu's.

const std = @import("std");
const rt = @import("rt.zig");
const file = @import("file.zig");
const tar = @import("tar.zig");
const http = @import("http.zig");
const software = @import("software.zig");
const sys = rt.sys;

const gpa = std.heap.page_allocator;

pub const mirror = "http://archive.ubuntu.com/ubuntu/";
const release = "noble";
const components = [_][]const u8{ "main", "universe" };
/// The lists, boiled down to one line per package: name, version, file, size, needs, provides,
/// description (tab-separated). On the disk, with the packages.
pub const index_path = software.store ++ "/.ubuntu-index";

/// Packages the system stands in for: never downloaded.
const provided = [_][]const u8{
    "libc6",               "libc-bin",       "libgcc-s1",       "libsdl2-2.0-0",  "dpkg",
    "debconf",             "debconf-2.0",    "perl-base",       "init-system-helpers",
    "adduser",             "lsb-base",       "sensible-utils",  "debianutils",    "ucf",
    "passwd",              "base-files",     "coreutils",       "tar",            "bash",
    "dash",                "login",          "util-linux",      "mount",          "libpam-runtime",
    "install-info",        "systemd",        "systemd-sysv",    "tzdata",         "netbase",
    "gpgv",                "dpkg-dev",       "cdebconf",        "libpam-modules", "lsb-release",
    "python3-minimal",     "menu",           "readline-common", "media-types",    "mime-support",
    "default-dbus-session-bus", "dbus-session-bus", "dbus",     "systemd-timesyncd",
};

fn isProvided(name: []const u8) bool {
    for (provided) |p| if (std.mem.eql(u8, p, name)) return true;
    return false;
}

// ---- the lists ----

fn printProgress(_: *anyopaque, got: usize, total: ?usize) void {
    if (total) |t| {
        if (t > 0) rt.out.print("\r  {d: >3}%  {d} / {d} KiB", .{ got * 100 / t, got / 1024, t / 1024 });
    } else rt.out.print("\r  {d} KiB", .{got / 1024});
    rt.out.flush();
}

var dummy: u8 = 0;
pub const progress = http.Progress{ .context = &dummy, .report = printProgress };

fn field(paragraph: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, paragraph, '\n');
    while (lines.next()) |line| {
        if (line.len > key.len + 1 and std.mem.eql(u8, line[0..key.len], key) and line[key.len] == ':') {
            return std.mem.trim(u8, line[key.len + 1 ..], " \r\t");
        }
    }
    return "";
}

/// Downloads Ubuntu's lists and writes the index. False if it couldn't.
pub fn update() bool {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var total: usize = 0;
    for (components) |comp| {
        var ubuf: [256]u8 = undefined;
        const url = std.fmt.bufPrint(&ubuf, mirror ++ "dists/" ++ release ++ "/{s}/binary-amd64/Packages.gz", .{comp}) catch return false;
        rt.out.print("Getting Ubuntu {s}'s {s} list\n", .{ release, comp });
        const gz = http.get(url, progress) catch |e| {
            rt.out.write("\n");
            rt.err.print("pkg: can't get {s}: {s}\n", .{ url, http.errorText(e) });
            return false;
        };
        rt.out.write("\n");
        const text = decompress(".gz", gz) orelse {
            gpa.free(gz);
            rt.err.print("pkg: the {s} list is damaged\n", .{comp});
            return false;
        };
        gpa.free(gz);
        defer gpa.free(text);
        var paragraphs = std.mem.splitSequence(u8, text, "\n\n");
        while (paragraphs.next()) |p| {
            const name = field(p, "Package");
            if (name.len == 0 or !software.validName(name)) continue;
            const pre = field(p, "Pre-Depends");
            const deps = field(p, "Depends");
            var desc = field(p, "Description");
            if (std.mem.indexOfScalar(u8, desc, '\n')) |nl| desc = desc[0..nl];
            out.print(gpa, "{s}\t{s}\t{s}\t{s}\t{s}{s}{s}\t{s}\t{s}\n", .{
                name,                field(p, "Version"),  field(p, "Filename"), field(p, "Size"),
                pre,                 if (pre.len > 0 and deps.len > 0) ", " else "", deps,
                field(p, "Provides"), desc,
            }) catch return false;
            total += 1;
        }
    }
    file.makePath(software.store);
    file.write(index_path, out.items, 0o644) catch {
        rt.err.print("pkg: can't write {s}\n", .{index_path});
        return false;
    };
    rt.out.print("{d} packages available. Install one with: pkg install NAME\n", .{total});
    return true;
}

pub const Entry = struct {
    name: []const u8,
    version: []const u8,
    filename: []const u8,
    size: usize,
    depends: []const u8,
    provides: []const u8,
    about: []const u8,
};

fn parseLine(line: []const u8) ?Entry {
    var it = std.mem.splitScalar(u8, line, '\t');
    const name = it.next() orelse return null;
    const version = it.next() orelse return null;
    const filename = it.next() orelse return null;
    const size = it.next() orelse return null;
    const depends = it.next() orelse return null;
    const provides = it.next() orelse return null;
    const about = it.next() orelse "";
    return .{ .name = name, .version = version, .filename = filename, .size = std.fmt.parseInt(usize, size, 10) catch 0, .depends = depends, .provides = provides, .about = about };
}

pub const Index = struct {
    text: []u8,
    by_name: std.StringHashMapUnmanaged(Entry) = .empty,
    /// Virtual names ("doom-wad") and the first package that provides each.
    by_provides: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn load() ?Index {
        const text = file.read(index_path) catch {
            rt.err.write("pkg: no list of Ubuntu's packages yet: run `pkg update` first\n");
            return null;
        };
        var ix = Index{ .text = text };
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const e = parseLine(line) orelse continue;
            ix.by_name.put(gpa, e.name, e) catch return null;
            var provs = std.mem.splitScalar(u8, e.provides, ',');
            while (provs.next()) |raw| {
                const v = bareName(raw);
                if (v.len > 0 and !ix.by_provides.contains(v)) ix.by_provides.put(gpa, v, e.name) catch {};
            }
        }
        return ix;
    }

    /// The package for a name: itself, or what provides it.
    pub fn find(ix: *const Index, name: []const u8) ?Entry {
        if (ix.by_name.get(name)) |e| return e;
        if (ix.by_provides.get(name)) |real| return ix.by_name.get(real);
        return null;
    }
};

/// "libfoo (>= 1.2)" or "python3:any" -> "libfoo", "python3".
fn bareName(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " ");
    if (std.mem.indexOfAny(u8, s, " (")) |i| s = s[0..i];
    if (std.mem.indexOfScalar(u8, s, ':')) |i| s = s[0..i];
    return s;
}

// ---- searching ----

pub fn search(words: []const []const u8) u8 {
    const ix = Index.load() orelse return 1;
    var lines = std.mem.splitScalar(u8, ix.text, '\n');
    var shown: usize = 0;
    while (lines.next()) |line| {
        const e = parseLine(line) orelse continue;
        var all = true;
        for (words) |w| {
            if (std.ascii.findIgnoreCase(e.name, w) == null and std.ascii.findIgnoreCase(e.about, w) == null) all = false;
        }
        if (!all) continue;
        const mark: []const u8 = if (software.isInstalled(e.name)) " [installed]" else "";
        rt.out.print("{s}{s}\n    {s}\n", .{ e.name, mark, e.about });
        shown += 1;
        if (shown == 60) {
            rt.out.write("(more: add words to narrow it down)\n");
            break;
        }
    }
    if (shown == 0) rt.out.write("Nothing found.\n");
    return 0;
}

// ---- installing ----

/// Works out what installing `names` takes, and installs it all.
pub fn install(names: []const []const u8) u8 {
    var ix = Index.load() orelse return 1;
    var plan: std.ArrayList(Entry) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    for (names) |n| queue.append(gpa, n) catch return 1;
    var status: u8 = 0;
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const want = queue.items[i];
        if (seen.contains(want)) continue;
        seen.put(gpa, want, {}) catch return 1;
        if (isProvided(want)) continue;
        const e = ix.find(want) orelse {
            rt.err.print("pkg: Ubuntu has no package {s}\n", .{want});
            if (i < names.len) status = 1;
            continue;
        };
        if (seen.contains(e.name) and !std.mem.eql(u8, e.name, want)) continue;
        seen.put(gpa, e.name, {}) catch return 1;
        if (software.isInstalled(e.name)) {
            if (i < names.len) rt.out.print("{s} is already installed.\n", .{e.name});
            continue;
        }
        plan.append(gpa, e) catch return 1;
        // What it stands in for counts as there too ("doom-engine" once chocolate-doom is coming).
        var provs = std.mem.splitScalar(u8, e.provides, ',');
        while (provs.next()) |raw| {
            const v = bareName(raw);
            if (v.len > 0) seen.put(gpa, v, {}) catch {};
        }
        // What it needs: of each "a | b" choice, the first that's here or available.
        var groups = std.mem.splitScalar(u8, e.depends, ',');
        while (groups.next()) |group| {
            // Nothing to fetch when any choice is here already (or coming).
            var satisfied = false;
            var alts = std.mem.splitScalar(u8, group, '|');
            while (alts.next()) |alt| {
                const n = bareName(alt);
                if (n.len > 0 and (isProvided(n) or software.isInstalled(n) or seen.contains(n))) satisfied = true;
            }
            if (satisfied) continue;
            alts = std.mem.splitScalar(u8, group, '|');
            while (alts.next()) |alt| {
                const n = bareName(alt);
                if (n.len > 0 and ix.find(n) != null) {
                    queue.append(gpa, n) catch return 1;
                    break;
                }
            }
        }
    }
    if (plan.items.len == 0) return status;

    var total: usize = 0;
    for (plan.items) |e| total += e.size;
    rt.out.print("Installing {d} package{s} ({d} KiB to download):\n ", .{ plan.items.len, if (plan.items.len == 1) "" else "s", total / 1024 });
    for (plan.items) |e| rt.out.print(" {s}", .{e.name});
    rt.out.write("\n");
    // Dependencies first (they were found last). A download that fails gets a second try.
    var failed: std.ArrayList(Entry) = .empty;
    var k = plan.items.len;
    while (k > 0) {
        k -= 1;
        if (!installOne(plan.items[k])) failed.append(gpa, plan.items[k]) catch {};
    }
    for (failed.items) |e| {
        rt.out.print("Trying {s} again\n", .{e.name});
        if (!installOne(e)) status = 1;
    }
    // Doom engines need game data, which Ubuntu only recommends.
    for (names) |n| {
        if (std.mem.indexOf(u8, n, "doom") != null and !software.isInstalled("freedoom")) {
            rt.out.write("Doom engines need a game to play: `pkg install freedoom` gets a free one.\n");
            break;
        }
    }
    return status;
}

fn installOne(e: Entry) bool {
    var ubuf: [600]u8 = undefined;
    const url = std.fmt.bufPrint(&ubuf, "{s}{s}", .{ mirror, e.filename }) catch return false;
    rt.out.print("{s} {s}\n", .{ e.name, e.version });
    const deb = http.get(url, progress) catch |err| {
        rt.out.write("\n");
        rt.err.print("pkg: can't download {s}: {s}\n", .{ e.name, http.errorText(err) });
        return false;
    };
    rt.out.write("\n");
    defer gpa.free(deb);
    const data_tar = debData(deb) orelse {
        rt.err.print("pkg: {s}: not a .deb this can unpack\n", .{e.name});
        return false;
    };
    defer gpa.free(data_tar);

    var dbuf: [600]u8 = undefined;
    const dir = std.fmt.bufPrint(&dbuf, "{s}/{s}", .{ software.store, e.name }) catch return false;
    file.makePath(dir);
    var here: [1024]u8 = undefined;
    const cwd = switch (sys.check(sys.syscall2(sys.nr.getcwd, @intFromPtr(&here), here.len))) {
        .ok => std.mem.sliceTo(&here, 0),
        .err => "/",
    };
    var dz: [601]u8 = undefined;
    if (sys.check(sys.syscall1(sys.nr.chdir, @intFromPtr((rt.cstr(&dz, dir) orelse return false)))) != .ok) return false;
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(gpa);
    const failed = tar.extract(data_tar, &record, false);

    // Its links: every file, and its libraries' names in /usr/lib too.
    var links: std.ArrayList(u8) = .empty;
    defer links.deinit(gpa);
    var lines = std.mem.splitScalar(u8, record.items, '\n');
    while (lines.next()) |raw| {
        var rel = raw;
        if (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
        if (rel.len == 0 or rel[rel.len - 1] == '/') continue;
        links.print(gpa, "{s}\n", .{rel}) catch return false;
        const libdirs = [_][]const u8{ "usr/lib/x86_64-linux-gnu/", "lib/x86_64-linux-gnu/" };
        for (libdirs) |libdir| {
            if (std.mem.startsWith(u8, rel, libdir)) {
                const base = rel[libdir.len..];
                if (std.mem.indexOfScalar(u8, base, '/') == null and std.mem.indexOf(u8, base, ".so") != null) {
                    var lbuf: [700]u8 = undefined;
                    var tbuf: [700]u8 = undefined;
                    const alias = std.fmt.bufPrintSentinel(&lbuf, "usr/lib/{s}", .{base}, 0) catch continue;
                    const target = std.fmt.bufPrintSentinel(&tbuf, "{s}{s}", .{ if (libdir[0] == 'u') "x86_64-linux-gnu/" else "../../lib/x86_64-linux-gnu/", base }, 0) catch continue;
                    var st: sys.Stat = undefined;
                    if (sys.lstat(alias, &st) != .ok) {
                        file.makeParents(alias);
                        _ = sys.syscall3(266, @intFromPtr(target.ptr), @bitCast(@as(isize, -100)), @intFromPtr(alias.ptr)); // symlinkat
                    }
                    links.print(gpa, "usr/lib/{s}\n", .{base}) catch return false;
                }
            }
        }
    }
    file.makePath(".package");
    file.write(".package/links", links.items, 0o644) catch return false;
    var info: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&info, "Package: {s}\nVersion: {s}\nAbout: {s}\nCategory: Ubuntu\nSize: {d}\n", .{ e.name, e.version, e.about, e.size }) catch return false;
    file.write(".package/info", text, 0o644) catch return false;
    var back: [1025]u8 = undefined;
    if (rt.cstr(&back, cwd)) |c| _ = sys.syscall1(sys.nr.chdir, @intFromPtr(c));
    if (failed > 0) rt.err.print("pkg: {d} of {s}'s files couldn't be written\n", .{ failed, e.name });
    const linked = software.activate(e.name);
    _ = linked;
    return failed == 0;
}

/// A .deb's data part, unpacked (Ubuntu compresses it with zstd; older ones with xz or gzip).
pub fn debData(deb: []const u8) ?[]u8 {
    if (!std.mem.startsWith(u8, deb, "!<arch>\n")) return null;
    var at: usize = 8;
    while (at + 60 <= deb.len) {
        const name = std.mem.trimEnd(u8, deb[at..][0..16], " /");
        var size: usize = 0;
        for (std.mem.trim(u8, deb[at + 48 ..][0..10], " ")) |c| {
            if (c < '0' or c > '9') break;
            size = size * 10 + (c - '0');
        }
        at += 60;
        if (at + size > deb.len) return null;
        if (std.mem.startsWith(u8, name, "data.tar")) return decompress(name, deb[at..][0..size]);
        at += size + (size & 1);
    }
    return null;
}

/// Unpacks `data` by the compression its name ends with.
pub fn decompress(name: []const u8, data: []const u8) ?[]u8 {
    if (std.mem.endsWith(u8, name, ".tar")) return gpa.dupe(u8, data) catch null;
    var in: std.Io.Reader = .fixed(data);
    if (std.mem.endsWith(u8, name, ".gz")) {
        // Member after member (Ubuntu's lists end with an empty one).
        const window = gpa.alloc(u8, std.compress.flate.max_window_len) catch return null;
        defer gpa.free(window);
        var out: std.ArrayList(u8) = .empty;
        while (in.seek + 18 <= data.len and data[in.seek] == 0x1f and data[in.seek + 1] == 0x8b) {
            var d = std.compress.flate.Decompress.init(&in, .gzip, window);
            const part = d.reader.allocRemaining(gpa, .unlimited) catch {
                out.deinit(gpa);
                return null;
            };
            defer gpa.free(part);
            out.appendSlice(gpa, part) catch return null;
        }
        return out.toOwnedSlice(gpa) catch null;
    }
    if (std.mem.endsWith(u8, name, ".zst")) {
        const window = gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max) catch return null;
        defer gpa.free(window);
        var z = std.compress.zstd.Decompress.init(&in, window, .{});
        return z.reader.allocRemaining(gpa, .unlimited) catch null;
    }
    if (std.mem.endsWith(u8, name, ".xz")) {
        var x = std.compress.xz.Decompress.init(&in, gpa, &.{}) catch return null;
        defer x.deinit();
        return x.reader.allocRemaining(gpa, .unlimited) catch null;
    }
    return null;
}
