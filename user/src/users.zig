//! Accounts: who you are, and becoming somebody else. One program under several names, the way
//! BusyBox does it.
//!
//!     whoami              the name you're running as
//!     id [NAME]           the numbers behind it
//!     login               ask for a name and password, then start that person's shell
//!     su [NAME]           become them in a new shell (root is the default)
//!     sudo COMMAND...     run one command as root, for administrators (those in the group
//!                         "wheel", like the account the installer makes), with their own password
//!     useradd NAME        make an account (useradd -G wheel NAME: an administrator's)
//!     passwd [NAME]       set a password
//!
//! Accounts live in /etc/passwd, and their passwords, hashed, in /etc/shadow, which only root can
//! read. The hashing is sha256crypt ("$5$"), the same as Linux, so the files can be carried over.
//! lib/accounts.zig does that part, and keeps both files on the disk across restarts.

const std = @import("std");
const rt = @import("lib/rt.zig");
const file = @import("lib/file.zig");
const accounts = @import("lib/accounts.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const gpa = std.heap.page_allocator;
const passwd_path = accounts.passwd_path;
const shadow_path = accounts.shadow_path;
const readFileOrEmpty = accounts.readOrEmpty;
const findAccount = accounts.find;

/// Who started this program. The program is set-user-id root, so the effective id is root
/// whoever runs it: every "are you allowed to" question has to ask this one instead.
fn realUid() u32 {
    return @intCast(sys.syscall0(102));
}

fn realGid() u32 {
    return @intCast(sys.syscall0(104));
}

pub fn main(args: rt.Args) u8 {
    const me = args.get(0) orelse "id";
    const name = me[if (std.mem.lastIndexOfScalar(u8, me, '/')) |i| i + 1 else 0..];
    // Only su, login and passwd need the root this program was given; the rest hand it straight
    // back, so they run as whoever typed the command.
    const needs_root = std.mem.startsWith(u8, name, "su") or
        std.mem.startsWith(u8, name, "login") or
        std.mem.startsWith(u8, name, "passwd");
    if (!needs_root) {
        _ = sys.syscall1(106, realGid());
        _ = sys.syscall1(105, realUid());
    }
    if (std.mem.startsWith(u8, name, "whoami")) return whoami();
    if (std.mem.startsWith(u8, name, "login")) return login();
    if (std.mem.startsWith(u8, name, "sudo")) return sudo(args);
    if (std.mem.startsWith(u8, name, "su")) return su(args.get(1) orelse "root");
    if (std.mem.startsWith(u8, name, "useradd")) return useradd(args);
    if (std.mem.startsWith(u8, name, "passwd")) return passwd(args.get(1));
    return id(args.get(1));
}

// ---- asking ----

const Termios = extern struct { iflag: u32, oflag: u32, cflag: u32, lflag: u32, line: u8, cc: [19]u8 };

/// Reads a line with nothing shown, for a password.
fn askSecret(prompt: []const u8, buf: []u8) ?[]const u8 {
    rt.out.write(prompt);
    rt.out.flush();
    var saved: Termios = undefined;
    const have_tty = sys.check(sys.syscall3(16, 0, 0x5401, @intFromPtr(&saved))) == .ok;
    if (have_tty) {
        var quiet = saved;
        quiet.lflag &= ~@as(u32, 0o10); // ECHO off
        _ = sys.syscall3(16, 0, 0x5402, @intFromPtr(&quiet));
    }
    defer {
        // (The Enter that ended it wasn't shown either. From a pipe there was none to show.)
        if (have_tty) {
            _ = sys.syscall3(16, 0, 0x5402, @intFromPtr(&saved));
            rt.out.write("\n");
            rt.out.flush();
        }
    }
    return readLine(buf);
}

fn ask(prompt: []const u8, buf: []u8) ?[]const u8 {
    rt.out.write(prompt);
    rt.out.flush();
    return readLine(buf);
}

fn readLine(buf: []u8) ?[]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        var one: [1]u8 = undefined;
        switch (sys.read(0, &one)) {
            .ok => |got| {
                if (got == 0) return if (n == 0) null else buf[0..n];
                if (one[0] == '\n' or one[0] == '\r') return buf[0..n];
                buf[n] = one[0];
                n += 1;
            },
            .err => |e| if (e == sys.EINTR) continue else return null,
        }
    }
    return buf[0..n];
}

// ---- the commands ----

fn currentName(text: []const u8, uid: u32, buf: []u8) []const u8 {
    if (findAccount(text, null, uid)) |a| return a.name;
    return std.fmt.bufPrint(buf, "{d}", .{uid}) catch "?";
}

fn whoami() u8 {
    const text = readFileOrEmpty(passwd_path);
    defer gpa.free(text);
    var buf: [16]u8 = undefined;
    rt.out.print("{s}\n", .{currentName(text, realUid(), &buf)});
    return 0;
}

fn id(who: ?[]const u8) u8 {
    const text = readFileOrEmpty(passwd_path);
    defer gpa.free(text);
    var uid: u32 = realUid();
    var gid: u32 = realGid();
    if (who) |w| {
        const a = findAccount(text, w, null) orelse {
            rt.err.print("id: no such user: {s}\n", .{w});
            return 1;
        };
        uid = a.uid;
        gid = a.gid;
    }
    var ubuf: [16]u8 = undefined;
    var gbuf: [16]u8 = undefined;
    rt.out.print("uid={d}({s}) gid={d}({s})\n", .{ uid, currentName(text, uid, &ubuf), gid, currentName(text, gid, &gbuf) });
    return 0;
}

/// Asks for `name`'s password, if they have one. Whether it was right (or there was none to ask).
fn provePassword(name: []const u8, prompt: []const u8) bool {
    switch (accounts.lock(name)) {
        .open => return true,
        .shut => return false,
        .password => {},
    }
    var buf: [256]u8 = undefined;
    const given = askSecret(prompt, &buf) orelse return false;
    return accounts.check(name, given);
}

fn become(a: accounts.Account, login_shell: bool) u8 {
    if (!accounts.become(a)) {
        rt.err.write("can't change user\n");
        return 1;
    }
    var home: [512]u8 = undefined;
    if (rt.cstr(&home, a.home)) |h| _ = sys.syscall1(sys.nr.chdir, @intFromPtr(h));

    var shell_buf: [512]u8 = undefined;
    const shell = rt.cstr(&shell_buf, a.shell) orelse return 1;
    // A "-" in front of its name tells a shell that it's the first one after logging in.
    var name_buf: [512]u8 = undefined;
    const base = a.shell[if (std.mem.lastIndexOfScalar(u8, a.shell, '/')) |i| i + 1 else 0..];
    const dashed = std.fmt.bufPrintSentinel(&name_buf, "-{s}", .{base}, 0) catch return 1;
    const argv = [_:null]?[*:0]const u8{ if (login_shell) dashed.ptr else shell, null };
    var env: accounts.Env = undefined;
    env.init(a);
    _ = sys.syscall3(sys.nr.execve, @intFromPtr(shell), @intFromPtr(&argv), @intFromPtr(&env.vars));
    rt.err.print("can't run {s}\n", .{a.shell});
    return 1;
}

fn su(who: []const u8) u8 {
    const text = readFileOrEmpty(passwd_path);
    defer gpa.free(text);
    const a = findAccount(text, who, null) orelse {
        rt.err.print("su: no such user: {s}\n", .{who});
        return 1;
    };
    // Root never has to prove anything.
    if (realUid() != 0 and !provePassword(who, "Password: ")) {
        rt.err.write("su: wrong password\n");
        return 1;
    }
    return become(a, false);
}

/// Runs one command as root for an administrator, who proves with their own password that it's
/// them. -S takes the password from the input without asking (for programs that ask themselves:
/// admin.zig), and -v only checks it.
fn sudo(args: rt.Args) u8 {
    var first: usize = 1;
    var quiet = false;
    var only_check = false;
    while (args.get(first)) |arg| : (first += 1) {
        if (std.mem.eql(u8, arg, "-S")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "-v")) {
            only_check = true;
        } else if (std.mem.eql(u8, arg, "--")) {
            first += 1;
            break;
        } else if (arg.len > 0 and arg[0] == '-') {
            rt.err.write("usage: sudo [-S] COMMAND [ARGUMENTS]\n");
            return 2;
        } else break;
    }
    const command = args.get(first) orelse if (only_check) "" else {
        rt.err.write("usage: sudo [-S] COMMAND [ARGUMENTS]\n");
        return 2;
    };
    const text = readFileOrEmpty(passwd_path);
    defer gpa.free(text);
    const root = findAccount(text, null, 0) orelse return 1;
    const uid = realUid();
    var caller: []const u8 = "root";
    if (uid != 0) {
        const me = findAccount(text, null, uid) orelse {
            rt.err.write("sudo: you have no account here\n");
            return 1;
        };
        if (!accounts.isAdmin(me.name)) {
            rt.err.print("sudo: {s} isn't an administrator of this computer\n", .{me.name});
            return 1;
        }
        caller = me.name;
        var prompt_buf: [96]u8 = undefined;
        const prompt = if (quiet) "" else std.fmt.bufPrint(&prompt_buf, "Password for {s}: ", .{me.name}) catch "Password: ";
        var tries: usize = if (quiet) 1 else 3;
        while (!provePassword(me.name, prompt)) {
            const ts = [2]usize{ 1, 0 }; // guessing should take long
            _ = sys.syscall2(sys.nr.nanosleep, @intFromPtr(&ts), 0);
            rt.err.write("sudo: wrong password\n");
            tries -= 1;
            if (tries == 0) return 1;
        }
    }
    if (only_check) return 0;
    if (!accounts.become(root)) {
        rt.err.write("sudo: can't become root\n");
        return 1;
    }

    // Root's own environment, not the caller's (which could lead a program astray), except for
    // where the desktop is, so the command can open a window.
    var env: accounts.Env = undefined;
    env.init(root);
    var kept: [2][320]u8 = undefined;
    for ([_][]const u8{ "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR" }, &kept) |key, *b| {
        const value = rt.getenv(key) orelse continue;
        env.add(std.fmt.bufPrintSentinel(b, "{s}={s}", .{ key, value }, 0) catch continue);
    }

    // Who it is really, for programs that care (Settings: whose password "Your password" is).
    var who_buf: [64]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&who_buf, "SUDO_USER={s}", .{caller}, 0)) |v| env.add(v) else |_| {}

    var argv: [256:null]?[*:0]const u8 = @splat(null);
    var n: usize = 0;
    while (args.get(first + n)) |arg| : (n += 1) {
        if (n == argv.len) {
            rt.err.write("sudo: too many arguments\n");
            return 1;
        }
        argv[n] = (gpa.dupeSentinel(u8, arg, 0) catch return 1).ptr;
    }
    var buf: [512]u8 = undefined;
    if (std.mem.indexOfScalar(u8, command, '/') != null) {
        if (rt.cstr(&buf, command)) |p| _ = sys.syscall3(sys.nr.execve, @intFromPtr(p), @intFromPtr(&argv), @intFromPtr(&env.vars));
    } else for ([_][]const u8{ "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/games" }) |dir| {
        const p = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, command }, 0) catch break;
        _ = sys.syscall3(sys.nr.execve, @intFromPtr(p.ptr), @intFromPtr(&argv), @intFromPtr(&env.vars));
    }
    rt.err.print("sudo: can't run {s}\n", .{command});
    return 127;
}

fn login() u8 {
    while (true) {
        var namebuf: [64]u8 = undefined;
        const who = ask("login: ", &namebuf) orelse return 0;
        if (who.len == 0) continue;
        const text = readFileOrEmpty(passwd_path);
        defer gpa.free(text);
        const found = findAccount(text, who, null);
        // Always ask, even though it's root that runs this: whoever is typing is a stranger. And
        // ask for a password whether or not there is such an account, so a wrong name looks the
        // same as a wrong password.
        var ok = false;
        if (found != null and accounts.lock(who) != .shut) {
            ok = provePassword(who, "Password: ");
        } else {
            var buf: [256]u8 = undefined;
            _ = askSecret("Password: ", &buf);
        }
        if (!ok) {
            const ts = [2]usize{ 1, 0 };
            _ = sys.syscall2(sys.nr.nanosleep, @intFromPtr(&ts), 0);
            rt.out.write("Login incorrect\n\n");
            continue;
        }
        return become(found.?, true);
    }
}

/// Names go into /etc/passwd, where ":" means something, and into paths.
const validName = accounts.validName;

fn useradd(args: rt.Args) u8 {
    if (realUid() != 0) {
        rt.err.write("useradd: only root can add users\n");
        return 1;
    }
    var who: ?[]const u8 = null;
    var want_uid: ?u32 = null;
    var admin = false;
    var i: usize = 1;
    while (args.get(i)) |arg| : (i += 1) {
        if (std.mem.eql(u8, arg, "-u")) {
            i += 1;
            want_uid = std.fmt.parseInt(u32, args.get(i) orelse "", 10) catch null;
        } else if (std.mem.eql(u8, arg, "-G")) {
            i += 1;
            if (!std.mem.eql(u8, args.get(i) orelse "", accounts.admin_group)) {
                rt.err.write("useradd: the only group to add people to is wheel (administrators)\n");
                return 2;
            }
            admin = true;
        } else who = arg;
    }
    const name = who orelse {
        rt.err.write("usage: useradd [-u UID] [-G wheel] NAME\n");
        return 2;
    };
    if (!validName(name)) {
        rt.err.write("useradd: a name is 1 to 32 lowercase letters, digits, - and _, starting with a letter\n");
        return 1;
    }
    const text = readFileOrEmpty(passwd_path);
    defer gpa.free(text);
    if (findAccount(text, name, null) != null) {
        rt.err.print("useradd: {s} already exists\n", .{name});
        return 1;
    }
    // The next free id from 1000 up, as Linux numbers ordinary people.
    var uid: u32 = want_uid orelse 1000;
    while (want_uid == null and findAccount(text, null, uid) != null) uid += 1;

    var line: [512]u8 = undefined;
    const entry = std.fmt.bufPrint(&line, "{s}{s}:x:{d}:{d}::/home/{s}:/bin/fresh\n", .{
        if (text.len > 0 and text[text.len - 1] != '\n') "\n" else "",
        name,
        uid,
        uid,
        name,
    }) catch return 1;
    if (!append(passwd_path, entry)) return 1;

    // And a group of their own, with the same number.
    var group_line: [128]u8 = undefined;
    _ = append("/etc/group", std.fmt.bufPrint(&group_line, "{s}:x:{d}:\n", .{ name, uid }) catch return 1);

    if (admin) accounts.makeAdmin("/etc/group", name) catch {
        rt.err.write("useradd: can't write /etc/group\n");
        return 1;
    };

    var shadow_line: [128]u8 = undefined;
    const shadow_entry = std.fmt.bufPrint(&shadow_line, "{s}::::::::\n", .{name}) catch return 1;
    _ = append(shadow_path, shadow_entry);
    accounts.keep();

    var home: [256]u8 = undefined;
    const home_dir = std.fmt.bufPrint(&home, "/home/{s}", .{name}) catch return 1;
    file.makePath(home_dir);
    var hbuf: [256]u8 = undefined;
    if (rt.cstr(&hbuf, home_dir)) |h| {
        _ = sys.syscall3(92, @intFromPtr(h), uid, uid); // chown
        _ = sys.syscall2(90, @intFromPtr(h), 0o700); // chmod
    }
    rt.out.print("Added {s} (uid {d}). Give them a password with: passwd {s}\n", .{ name, uid, name });
    return 0;
}

fn append(path: [*:0]const u8, line: []const u8) bool {
    const old = readFileOrEmpty(path);
    defer gpa.free(old);
    var both = std.ArrayList(u8).empty;
    defer both.deinit(gpa);
    both.appendSlice(gpa, old) catch return false;
    both.appendSlice(gpa, line) catch return false;
    file.write(path, both.items, 0o600) catch {
        rt.err.print("can't write {s}\n", .{path});
        return false;
    };
    return true;
}

fn passwd(who: ?[]const u8) u8 {
    const text = readFileOrEmpty(passwd_path);
    defer gpa.free(text);
    const uid = realUid();
    var namebuf: [16]u8 = undefined;
    const name = who orelse currentName(text, uid, &namebuf);
    if (uid != 0 and !std.mem.eql(u8, name, currentName(text, uid, &namebuf))) {
        rt.err.write("passwd: only root can change someone else's password\n");
        return 1;
    }
    if (findAccount(text, name, null) == null) {
        rt.err.print("passwd: no such user: {s}\n", .{name});
        return 1;
    }
    // Whoever walks up to a computer somebody left logged in shouldn't be able to take it over.
    if (uid != 0 and !provePassword(name, "Current password: ")) {
        rt.err.write("passwd: wrong password\n");
        return 1;
    }
    var first: [256]u8 = undefined;
    var again: [256]u8 = undefined;
    const a = askSecret("New password: ", &first) orelse return 1;
    const b = askSecret("Again: ", &again) orelse return 1;
    if (!std.mem.eql(u8, a, b)) {
        rt.err.write("passwd: they don't match\n");
        return 1;
    }
    accounts.setPassword(name, a) catch {
        rt.err.write("passwd: can't write /etc/shadow\n");
        return 1;
    };
    if (a.len == 0) {
        rt.out.print("{s} has no password now: anyone can log in as them.\n", .{name});
        return 0;
    }
    rt.out.print("Password set for {s}.\n", .{name});
    return 0;
}
