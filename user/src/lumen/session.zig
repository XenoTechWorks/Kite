//! What Lumen and the login screen that started it say to each other: one word a line, from
//! Lumen, through a pipe whose writing end is the file descriptor $KITE_SESSION names. Lumen
//! ending is logging out.

const std = @import("std");
const sys = @import("../lib/sys.zig");

/// The file descriptor Lumen finds it at.
pub const fd = 4;
pub const variable = "KITE_SESSION=4";

pub const Word = enum {
    /// The desktop is on the screen.
    ready,
    /// Hide the session until its owner's password is given.
    lock,
    restart,
    shutdown,
};

pub fn say(word: Word) void {
    _ = sys.write(fd, switch (word) {
        inline else => |w| @tagName(w) ++ "\n",
    });
}

pub fn parse(line: []const u8) ?Word {
    return std.meta.stringToEnum(Word, line);
}
