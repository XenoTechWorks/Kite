//! admin: runs a program as root from the desktop, after asking for your password in a window. The
//! graphical face of sudo (users.zig), which does the checking; this runs as whoever started it.
//!
//!     admin settings
//!     admin pkg get frozen-bubble
//!
//! Software uses it to install, and Settings to unlock what's root's. Root isn't asked. When it's
//! closed without the password it says so on stderr and ends with 1.

const std = @import("std");
const rt = @import("lib/rt.zig");
const gui = @import("lib/gui.zig");
const accounts = @import("lib/accounts.zig");
const os = @import("lib/wayland/os.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const sudo_path = "/bin/sudo";

var entry: *gui.Widget = undefined;
var note: *gui.Widget = undefined;
var password: [256]u8 = undefined;
var password_len: usize = 0;
var proven = false;

/// Puts the password (and a line break) in a pipe, as sudo's input. (A pipe holds far more.)
fn giveInput() bool {
    const pipe = os.pipe() orelse return false;
    _ = sys.write(pipe[1], password[0..password_len]);
    _ = sys.write(pipe[1], "\n");
    sys.close(pipe[1]);
    _ = sys.syscall2(sys.nr.dup2, @bitCast(@as(isize, pipe[0])), 0);
    sys.close(pipe[0]);
    return true;
}

/// Whether sudo takes the password.
fn prove() bool {
    const pid = sys.syscall0(sys.nr.fork);
    if (pid == 0) {
        if (!giveInput()) sys.exit(1);
        sys.close(2); // it's said in the window
        const argv = [_:null]?[*:0]const u8{ "sudo", "-S", "-v", null };
        _ = sys.syscall3(sys.nr.execve, @intFromPtr(sudo_path), @intFromPtr(&argv), @intFromPtr(rt.environ));
        sys.exit(127);
    }
    if (sys.check(pid) == .err) return false;
    var status: i32 = -1;
    _ = sys.syscall4(sys.nr.wait4, pid, @intFromPtr(&status), 0, 0);
    return status == 0;
}

fn accept(app: *gui.App, _: ?*anyopaque) void {
    const typed = gui.getText(entry);
    password_len = @min(typed.len, password.len);
    @memcpy(password[0..password_len], typed[0..password_len]);
    gui.setText(entry, "");
    if (prove()) {
        proven = true;
        return app.exit();
    }
    gui.setText(note, "That isn't the right password.");
    app.setFocus(entry);
}

fn cancel(app: *gui.App, _: ?*anyopaque) void {
    app.exit();
}

fn onKey(app: *gui.App, k: gui.Key) bool {
    if (k.code != 27) return false;
    app.exit();
    return true;
}

pub fn main(args: rt.Args) u8 {
    const program = args.get(1) orelse {
        rt.err.write("usage: admin PROGRAM [ARGUMENTS]\n");
        return 2;
    };
    const passwd = accounts.readOrEmpty(accounts.passwd_path);
    const uid: u32 = @intCast(sys.syscall0(102));
    if (uid != 0) {
        const me = accounts.find(passwd, null, uid) orelse return 1;
        const app = gui.App.init("Password needed") orelse return 1;
        var buf: [160]u8 = undefined;
        const what = std.fmt.bufPrint(&buf, "\"{s}\" makes changes to the whole computer.", .{program[0..@min(program.len, 60)]}) catch "";
        if (!accounts.isAdmin(me.name)) {
            _ = app.run(app.vbox(.{ .padding = 22, .spacing = 12 }, &.{
                app.label("Only an administrator can do this", .{ .size = 18 }),
                app.label(what, .{ .dim = true }),
                app.hbox(.{}, &.{ app.spacer(), app.suggestedButton("Close", .{ .f = cancel }) }),
            }), 420, 0);
            rt.err.write("admin: only an administrator can do this\n");
            return 1;
        }
        var ask_buf: [160]u8 = undefined;
        entry = app.secretEntry("Password");
        entry.kind.entry.on_activate = .{ .f = accept };
        note = app.label("", .{ .dim = true });
        app.on_key = onKey;
        app.setFocus(entry);
        _ = app.run(app.vbox(.{ .padding = 22, .spacing = 12 }, &.{
            app.label(std.fmt.bufPrint(&ask_buf, "Password for {s}", .{me.title[0..@min(me.title.len, 60)]}) catch "Your password", .{ .size = 18 }),
            app.label(what, .{ .dim = true }),
            entry,
            note,
            app.hbox(.{ .spacing = 8 }, &.{ app.spacer(), app.button("Cancel", .{ .f = cancel }), app.suggestedButton("Continue", .{ .f = accept }) }),
        }), 420, 0);
        if (!proven) {
            rt.err.write("admin: cancelled\n");
            return 1;
        }
        if (!giveInput()) return 1;
        std.crypto.secureZero(u8, &password);
    }

    var argv: [64:null]?[*:0]const u8 = @splat(null);
    for ([_][*:0]const u8{ "sudo", "-S", "--" }, 0..) |a, i| argv[i] = a;
    var n: usize = 3;
    while (args.get(n - 2)) |arg| : (n += 1) {
        if (n == argv.len) return 1;
        argv[n] = (std.heap.page_allocator.dupeSentinel(u8, arg, 0) catch return 1).ptr;
    }
    _ = sys.syscall3(sys.nr.execve, @intFromPtr(sudo_path), @intFromPtr(&argv), @intFromPtr(rt.environ));
    rt.err.write("admin: can't run sudo\n");
    return 127;
}
