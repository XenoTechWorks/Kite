//! Which desktop starts: Lumen (the Wayland desktop) or Vela (the backup), as /root/.config/desktop
//! says ("lumen" or "vela"; Lumen when there's no such file). init reads it at boot; switching from
//! one desktop to the other writes it. Lumen started by init (`lumen --session`) hands over to Vela
//! when it can't take the screen.

const std = @import("std");
const sys = @import("sys.zig");

pub const path = "/root/.config/desktop";

pub const Desktop = enum {
    vela,
    lumen,

    /// What init runs for it.
    pub fn argv(d: Desktop) [*:null]const ?[*:0]const u8 {
        return switch (d) {
            .vela => &[_:null]?[*:0]const u8{"/bin/vela"},
            .lumen => &[_:null]?[*:0]const u8{ "/bin/lumen", "--session" },
        };
    }

    pub fn program(d: Desktop) [*:0]const u8 {
        return switch (d) {
            .vela => "/bin/vela",
            .lumen => "/bin/lumen",
        };
    }

    pub fn name(d: Desktop) []const u8 {
        return switch (d) {
            .vela => "Vela",
            .lumen => "Lumen",
        };
    }
};

/// The chosen desktop.
pub fn chosen() Desktop {
    var buf: [32]u8 = undefined;
    const fd: i32 = switch (sys.open(path, sys.O_RDONLY, 0)) {
        .ok => |f| @intCast(f),
        .err => return .lumen,
    };
    defer sys.close(fd);
    const n = switch (sys.read(fd, &buf)) {
        .ok => |n| n,
        .err => return .lumen,
    };
    const word = std.mem.trim(u8, buf[0..n], " \r\n\t");
    return if (std.mem.eql(u8, word, "vela")) .vela else .lumen;
}

/// Remembers the desktop to start from now on.
pub fn choose(d: Desktop) void {
    _ = sys.syscall2(sys.nr.mkdir, @intFromPtr("/root/.config"), 0o755);
    const fd: i32 = switch (sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0o644)) {
        .ok => |f| @intCast(f),
        .err => return,
    };
    defer sys.close(fd);
    _ = sys.write(fd, if (d == .lumen) "lumen\n" else "vela\n");
}

/// Replaces this program with the other desktop (same process: there's never two at once), and
/// remembers it as the one to start.
pub fn become(d: Desktop, envp: [*:null]const ?[*:0]const u8) void {
    choose(d);
    run(d, envp);
}

/// Replaces this program with a desktop, without changing which one starts at boot.
pub fn run(d: Desktop, envp: [*:null]const ?[*:0]const u8) void {
    const prog = d.program();
    const argv = [_:null]?[*:0]const u8{prog};
    _ = sys.syscall3(sys.nr.execve, @intFromPtr(prog), @intFromPtr(&argv), @intFromPtr(envp));
}
