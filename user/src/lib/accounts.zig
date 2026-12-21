//! Accounts: /etc/passwd (who there is), /etc/shadow (their passwords, hashed; only root reads
//! it), checking a password and changing one. The account commands (users.zig) and the login
//! screen (greeter.zig) share this.
//!
//! On an installed system /etc and /home are on the disk, and that's all there is to it. On the ISO
//! the root filesystem starts afresh from the boot archive every time, so the account files are
//! kept on the disk as well, in /root/.accounts: keep() copies them there after a change, and init
//! calls restore() before anybody can log in. People's homes are there too: /home is a link to
//! /root/home.

const std = @import("std");
const rt = @import("rt.zig");
const file = @import("file.zig");
const sha = @import("sha256.zig");
const sys = rt.sys;

const gpa = std.heap.page_allocator;
pub const passwd_path = "/etc/passwd";
pub const shadow_path = "/etc/shadow";
const kept = "/root/.accounts";
const kept_files = [_]struct { live: [:0]const u8, kept: [:0]const u8, mode: usize }{
    .{ .live = passwd_path, .kept = kept ++ "/passwd", .mode = 0o644 },
    .{ .live = "/etc/group", .kept = kept ++ "/group", .mode = 0o644 },
    .{ .live = shadow_path, .kept = kept ++ "/shadow", .mode = 0o600 },
};

pub const Account = struct {
    name: []const u8,
    uid: u32,
    gid: u32,
    /// The person's full name, if one is given, else the account's.
    title: []const u8,
    home: []const u8,
    shell: []const u8,

    /// Whether a person logs in with it (the system's own accounts have no shell).
    pub fn forPeople(a: Account) bool {
        return !std.mem.endsWith(u8, a.shell, "/false") and !std.mem.endsWith(u8, a.shell, "/nologin");
    }
};

/// The accounts in /etc/passwd's text, one at a time.
pub const Iterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn next(it: *Iterator) ?Account {
        while (it.lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.splitScalar(u8, line, ':');
            const name = fields.next() orelse continue;
            _ = fields.next() orelse continue; // the password field, always "x" these days
            const uid = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch continue;
            const gid = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch continue;
            const full = std.mem.sliceTo(fields.next() orelse "", ',');
            const home = fields.next() orelse "/";
            const shell = std.mem.trimEnd(u8, fields.next() orelse "/bin/fresh", "\r");
            return .{ .name = name, .uid = uid, .gid = gid, .title = if (full.len > 0) full else name, .home = home, .shell = shell };
        }
        return null;
    }
};

pub fn iterate(text: []const u8) Iterator {
    return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
}

/// An account by name or by number. `text` (/etc/passwd's) must stay alive as long as it's used.
pub fn find(text: []const u8, wanted_name: ?[]const u8, wanted_uid: ?u32) ?Account {
    var it = iterate(text);
    while (it.next()) |a| {
        if (wanted_name) |w| {
            if (!std.mem.eql(u8, a.name, w)) continue;
        }
        if (wanted_uid) |w| {
            if (a.uid != w) continue;
        }
        return a;
    }
    return null;
}

pub fn readOrEmpty(path: [*:0]const u8) []u8 {
    return file.read(path) catch gpa.alloc(u8, 0) catch unreachable;
}

/// Who may act as root with their own password (sudo): the members of this group, as on many
/// Linux systems.
pub const admin_group = "wheel";

/// The members in a line of /etc/group ("wheel:x:10:ana,ben") if it's the administrators'.
fn adminMembers(line: []const u8) ?[]const u8 {
    var fields = std.mem.splitScalar(u8, line, ':');
    if (!std.mem.eql(u8, fields.next() orelse "", admin_group)) return null;
    _ = fields.next();
    _ = fields.next();
    return std.mem.trim(u8, fields.next() orelse "", " \r");
}

pub fn isAdmin(name: []const u8) bool {
    const text = readOrEmpty("/etc/group");
    defer gpa.free(text);
    return isAdminIn(text, name);
}

fn isAdminIn(text: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var members = std.mem.splitScalar(u8, adminMembers(line) orelse continue, ',');
        while (members.next()) |m| if (m.len > 0 and std.mem.eql(u8, m, name)) return true;
    }
    return false;
}

/// Adds `name` to the administrators in the group file at `path` (/etc/group, or a new system's).
pub fn makeAdmin(path: [*:0]const u8, name: []const u8) !void {
    const text = readOrEmpty(path);
    defer gpa.free(text);
    if (isAdminIn(text, name)) return;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    var found = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try out.appendSlice(gpa, std.mem.trimEnd(u8, line, "\r"));
        if (adminMembers(line)) |members| if (!found) {
            found = true;
            if (members.len > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, name);
        };
        try out.append(gpa, '\n');
    }
    if (!found) {
        try out.appendSlice(gpa, admin_group ++ ":x:10:");
        try out.appendSlice(gpa, name);
        try out.append(gpa, '\n');
    }
    try file.write(path, out.items, 0o644);
}

/// Somebody's hashed password, or null when there's no /etc/shadow line for them.
fn storedHash(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const who = fields.next() orelse continue;
        if (!std.mem.eql(u8, who, name)) continue;
        return std.mem.trimEnd(u8, fields.next() orelse "", "\r");
    }
    return null;
}

pub const Lock = enum {
    /// No password: anyone may come in as them.
    open,
    /// A password.
    password,
    /// Nobody may log in as them ("!" or "*", or no /etc/shadow line, or it can't be read).
    shut,
};

/// How an account is locked. (Only root can tell.)
pub fn lock(name: []const u8) Lock {
    const shadow = file.read(shadow_path) catch return .shut;
    defer gpa.free(shadow);
    const stored = storedHash(shadow, name) orelse return .shut;
    if (stored.len == 0) return .open;
    return if (stored[0] == '!' or stored[0] == '*') .shut else .password;
}

/// Whether `password` lets someone in as `name`.
pub fn check(name: []const u8, password: []const u8) bool {
    const shadow = file.read(shadow_path) catch return false;
    defer gpa.free(shadow);
    const stored = storedHash(shadow, name) orelse return false;
    if (stored.len == 0) return true;
    if (stored[0] == '!' or stored[0] == '*') return false;
    return sha.verify(password, stored);
}

/// A salt: it has to differ each time, and nobody should be able to guess it ahead.
fn makeSalt(buf: *[16]u8) []const u8 {
    var ts: [2]u64 = .{ 0, 0 };
    if (sys.check(sys.syscall3(318, @intFromPtr(buf), buf.len, 0)) != .ok) { // getrandom
        _ = sys.syscall2(sys.nr.clock_gettime, 0, @intFromPtr(&ts));
        std.mem.writeInt(u64, buf[0..8], ts[1] ^ ts[0] << 20, .little);
        std.mem.writeInt(u64, buf[8..16], ts[1] *% 6364136223846793005 ^ sys.syscall0(39), .little);
    }
    const alphabet = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    for (buf) |*c| c.* = alphabet[c.* & 63];
    return buf[0..];
}

/// A user name Linux would take: 1 to 32 lowercase letters, digits, - and _, starting with a letter.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or !std.ascii.isLower(name[0])) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

/// A password as /etc/shadow keeps it (sha256crypt, with a new salt); "" for none.
pub fn hashPassword(out: *[128]u8, password: []const u8) []const u8 {
    var salt: [16]u8 = undefined;
    return if (password.len == 0) "" else sha.crypt(out, password, makeSalt(&salt), sha.default_rounds);
}

/// Sets somebody's password (an empty one: none). Root only.
pub fn setPassword(name: []const u8, password: []const u8) !void {
    var hash: [128]u8 = undefined;
    const hashed = hashPassword(&hash, password);
    var entry_buf: [256]u8 = undefined;
    const entry = try std.fmt.bufPrint(&entry_buf, "{s}:{s}:::::::\n", .{ name, hashed });

    // /etc/shadow again, with this person's line changed.
    const shadow = readOrEmpty(shadow_path);
    defer gpa.free(shadow);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    var replaced = false;
    var lines = std.mem.splitScalar(u8, shadow, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.eql(u8, std.mem.sliceTo(line, ':'), name)) {
            try out.appendSlice(gpa, entry);
            replaced = true;
        } else {
            try out.appendSlice(gpa, line);
            try out.append(gpa, '\n');
        }
    }
    if (!replaced) try out.appendSlice(gpa, entry);
    try file.write(shadow_path, out.items, 0o600);
    keep();
}

/// Copies the account files to the disk. Each is written beside the old one and then takes its
/// place, so a power cut leaves one or the other, whole.
pub fn keep() void {
    if (file.rootOnDisk()) return; // (they're on the disk already)
    file.makeDir(kept, 0o700);
    for (kept_files) |f| {
        const text = file.read(f.live) catch continue;
        defer gpa.free(text);
        var buf: [64]u8 = undefined;
        const new = std.fmt.bufPrintSentinel(&buf, "{s}.new", .{f.kept}, 0) catch continue;
        file.write(new, text, 0o600) catch continue;
        _ = sys.syscall2(sys.nr.rename, @intFromPtr(new.ptr), @intFromPtr(f.kept.ptr));
    }
}

/// Puts the kept account files back in /etc, and /home in place. What the boot archive has and
/// the kept files don't (a new system account) stays. How many people have an account.
pub fn restore() usize {
    if (file.rootOnDisk()) {
        file.makeDir("/home", 0o755);
        return countPeople();
    }
    for (kept_files) |f| {
        const as_kept = file.read(f.kept) catch continue;
        defer gpa.free(as_kept);
        // (Accounts from before the shell was renamed, in December 2026.)
        const saved = std.mem.replaceOwned(u8, gpa, as_kept, ":/bin/kpsh\n", ":/bin/fresh\n") catch continue;
        defer gpa.free(saved);
        if (saved.len == 0) continue;
        const shipped = readOrEmpty(f.live);
        defer gpa.free(shipped);
        var out = std.ArrayList(u8).empty;
        defer out.deinit(gpa);
        out.appendSlice(gpa, std.mem.trimEnd(u8, saved, "\n")) catch continue;
        out.append(gpa, '\n') catch continue;
        var lines = std.mem.splitScalar(u8, shipped, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or hasLine(saved, std.mem.sliceTo(line, ':'))) continue;
            out.appendSlice(gpa, line) catch continue;
            out.append(gpa, '\n') catch continue;
        }
        file.write(f.live, out.items, f.mode) catch {};
    }
    // Homes on the disk. Others have to get through /root to theirs: let them pass, not look.
    _ = sys.syscall2(90, @intFromPtr("/root"), 0o711); // chmod
    file.makeDir("/root/home", 0o755);
    var st: sys.Stat = undefined;
    if (sys.lstat("/home", &st) != .ok) _ = sys.syscall2(88, @intFromPtr("/root/home"), @intFromPtr("/home")); // symlink
    return countPeople();
}

/// Adds to an account file what `shipped` (the same file, as a newer system comes with it) has and
/// it doesn't: new accounts of the system's own.
pub fn addMissing(path: [*:0]const u8, shipped: []const u8, mode: usize) !void {
    const text = try file.read(path);
    defer gpa.free(text);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, text);
    if (text.len > 0 and text[text.len - 1] != '\n') try out.append(gpa, '\n');
    const before = out.items.len;
    var lines = std.mem.splitScalar(u8, shipped, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or hasLine(text, std.mem.sliceTo(line, ':'))) continue;
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    if (out.items.len == before) return;
    var buf: [256]u8 = undefined;
    const new = try std.fmt.bufPrintSentinel(&buf, "{s}.new", .{path}, 0);
    try file.write(new, out.items, mode);
    _ = sys.syscall2(sys.nr.rename, @intFromPtr(new.ptr), @intFromPtr(path));
}

/// How many people have an account.
fn countPeople() usize {
    const text = readOrEmpty(passwd_path);
    defer gpa.free(text);
    var people: usize = 0;
    var it = iterate(text);
    while (it.next()) |a| people += @intFromBool(a.forPeople());
    return people;
}

fn hasLine(text: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.sliceTo(line, ':'), name)) return true;
    }
    return false;
}

/// Becomes `a` for good: their group, then their user id (after that, changing the group isn't
/// allowed any more).
pub fn become(a: Account) bool {
    _ = sys.syscall2(116, 0, 0); // setgroups: none of root's
    if (sys.check(sys.syscall1(106, a.gid)) == .err) return false;
    return sys.check(sys.syscall1(105, a.uid)) == .ok;
}

/// The environment of somebody who just logged in. The strings are kept in `buf`.
pub const Env = struct {
    buf: [4][320]u8 = undefined,
    vars: [16:null]?[*:0]const u8 = @splat(null),
    len: usize = 0,

    pub fn init(e: *Env, a: Account) void {
        e.* = .{};
        e.add(rt.library_path);
        e.add("PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/games");
        e.add("TERM=linux");
        e.add("LANG=C.UTF-8");
        for ([_][2][]const u8{ .{ "HOME", a.home }, .{ "USER", a.name }, .{ "LOGNAME", a.name }, .{ "SHELL", a.shell } }, &e.buf) |v, *b| {
            e.add(std.fmt.bufPrintSentinel(b, "{s}={s}", .{ v[0], v[1] }, 0) catch continue);
        }
    }

    pub fn add(e: *Env, v: [*:0]const u8) void {
        if (e.len == e.vars.len) return;
        e.vars[e.len] = v;
        e.len += 1;
    }
};
