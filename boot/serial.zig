//! Messages on the first serial port, where the kernel writes its own.

const std = @import("std");

pub fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[v], %[p]"
        :
        : [v] "{al}" (value),
          [p] "{dx}" (port),
    );
}

pub fn inb(port: u16) u8 {
    return asm volatile ("inb %[p], %[v]"
        : [v] "={al}" (-> u8),
        : [p] "{dx}" (port),
    );
}

pub fn write(text: []const u8) void {
    for (text) |c| {
        // (Not for long: there may be no port.)
        for (0..100_000) |_| {
            if (inb(0x3fd) & 0x20 != 0) break;
        }
        outb(0x3f8, c);
    }
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    write("[boot] ");
    write(std.fmt.bufPrint(&buf, fmt, args) catch buf[0..]);
    write("\r\n");
}
