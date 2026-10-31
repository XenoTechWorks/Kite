//! printf: formatted output, as POSIX describes it.
//!
//!     printf 'Hello, %s!\n' world
//!     printf '%5d|%-5s|%05.1x\n' 42 ab 255
//!     printf '%s\n' a b c          (the format is used again while arguments are left)
//!
//! Escapes in the format: \\ \a \b \e \f \n \r \t \v \" \' \NNN (octal) \xHH. Conversions:
//! %s, %b (the argument with escapes; no width), %c, %d %i %u %o %x %X, and %%, with the flags
//! - + space 0 #, a width and a precision (either may be *, taken from the arguments). An argument that isn't
//! a number where one's wanted is counted as 0, and printf then ends with status 1.

const std = @import("std");
const rt = @import("lib/rt.zig");
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

var args_left: []const [*:0]const u8 = &.{};
var used_any = false;
var status: u8 = 0;

fn nextArg() []const u8 {
    if (args_left.len == 0) return "";
    const a = std.mem.span(args_left[0]);
    args_left = args_left[1..];
    used_any = true;
    return a;
}

/// A number argument: decimal, 0x hex, leading-0 octal, or 'c / "c for a character's code.
fn number(text: []const u8) i64 {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len == 0) return 0;
    if (t[0] == '\'' or t[0] == '"') return if (t.len > 1) t[1] else 0;
    var neg = false;
    var digits = t;
    if (digits[0] == '-' or digits[0] == '+') {
        neg = digits[0] == '-';
        digits = digits[1..];
    }
    const value: ?u64 = if (std.ascii.startsWithIgnoreCase(digits, "0x"))
        std.fmt.parseInt(u64, digits[2..], 16) catch null
    else if (digits.len > 1 and digits[0] == '0')
        std.fmt.parseInt(u64, digits[1..], 8) catch null
    else
        std.fmt.parseInt(u64, digits, 10) catch null;
    const v = value orelse {
        rt.err.print("printf: {s}: not a number\n", .{text});
        status = 1;
        return 0;
    };
    const signed: i64 = @bitCast(v);
    return if (neg) -%signed else signed;
}

/// One escape after a backslash at s[i]; writes it and returns how many bytes it took. `octal_0`
/// is %b's form of octal (\0NNN), rather than the format's (\NNN).
fn escape(s: []const u8, i: usize, octal_0: bool) usize {
    if (i + 1 >= s.len) {
        rt.out.write("\\");
        return 1;
    }
    const c = s[i + 1];
    const simple: ?u8 = switch (c) {
        '\\' => '\\',
        'a' => 7,
        'b' => 8,
        'e' => 27,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 11,
        '"' => '"',
        '\'' => '\'',
        else => null,
    };
    if (simple) |b| {
        rt.out.write(&.{b});
        return 2;
    }
    if (c == 'x') {
        var v: u8 = 0;
        var n: usize = 0;
        while (n < 2 and i + 2 + n < s.len and std.ascii.isHex(s[i + 2 + n])) : (n += 1) {
            v = v * 16 + (std.fmt.charToDigit(s[i + 2 + n], 16) catch 0);
        }
        if (n == 0) {
            rt.out.write("\\x");
            return 2;
        }
        rt.out.write(&.{v});
        return 2 + n;
    }
    const start = i + 1 + @intFromBool(octal_0 and c == '0');
    if (c >= '0' and c <= '7') {
        var v: u32 = 0;
        var n: usize = 0;
        while (n < 3 and start + n < s.len and s[start + n] >= '0' and s[start + n] <= '7') : (n += 1) {
            v = v * 8 + (s[start + n] - '0');
        }
        rt.out.write(&.{@truncate(v)});
        return start + n - i;
    }
    // Not an escape we know: kept as it is.
    rt.out.write(s[i .. i + 2]);
    return 2;
}

const Spec = struct {
    left: bool = false,
    plus: bool = false,
    space: bool = false,
    zero: bool = false,
    alt: bool = false,
    width: ?usize = null,
    precision: ?usize = null,
};

fn pad(n: usize, c: u8) void {
    for (0..n) |_| rt.out.write(&.{c});
}

/// Writes `body` (with `prefix` before it: a sign or 0x) padded to the width.
fn emit(spec: Spec, prefix: []const u8, body: []const u8, numeric: bool) void {
    const len = prefix.len + body.len;
    const fill = (spec.width orelse 0) -| len;
    if (spec.left) {
        rt.out.write(prefix);
        rt.out.write(body);
        pad(fill, ' ');
    } else if (spec.zero and numeric and spec.precision == null) {
        rt.out.write(prefix);
        pad(fill, '0');
        rt.out.write(body);
    } else {
        pad(fill, ' ');
        rt.out.write(prefix);
        rt.out.write(body);
    }
}

fn integer(spec: Spec, conv: u8, arg: []const u8) void {
    const v = number(arg);
    var prefix_buf: [3]u8 = undefined;
    var prefix: []const u8 = "";
    var magnitude: u64 = undefined;
    if (conv == 'd' or conv == 'i') {
        magnitude = @abs(v);
        if (v < 0) prefix = "-" else if (spec.plus) prefix = "+" else if (spec.space) prefix = " ";
    } else {
        magnitude = @bitCast(v);
    }
    var digits_buf: [72]u8 = undefined;
    const base: u64 = switch (conv) {
        'o' => 8,
        'x', 'X' => 16,
        else => 10,
    };
    const alphabet = if (conv == 'X') "0123456789ABCDEF" else "0123456789abcdef";
    var at: usize = digits_buf.len;
    var m = magnitude;
    while (true) {
        at -= 1;
        digits_buf[at] = alphabet[@intCast(m % base)];
        m /= base;
        if (m == 0) break;
    }
    var digits: []const u8 = digits_buf[at..];
    // Precision: at least that many digits ("%.0d" of 0 is nothing at all).
    var body_buf: [160]u8 = undefined;
    if (spec.precision) |p| {
        if (p == 0 and magnitude == 0) digits = "";
        if (digits.len < p) {
            const zeros = @min(p - digits.len, body_buf.len - digits.len);
            @memset(body_buf[0..zeros], '0');
            @memcpy(body_buf[zeros..][0..digits.len], digits);
            digits = body_buf[0 .. zeros + digits.len];
        }
    }
    if (spec.alt and magnitude != 0) {
        if (conv == 'x' or conv == 'X') {
            prefix_buf[0] = '0';
            prefix_buf[1] = conv;
            prefix = prefix_buf[0..2];
        } else if (conv == 'o' and (digits.len == 0 or digits[0] != '0')) {
            prefix = "0";
        }
    }
    emit(spec, prefix, digits, true);
}

/// One pass over the format. Returns false if it stopped early (a \c in %b).
fn format(f: []const u8) bool {
    var i: usize = 0;
    while (i < f.len) {
        const c = f[i];
        if (c == '\\') {
            i += escape(f, i, false);
            continue;
        }
        if (c != '%') {
            rt.out.write(&.{c});
            i += 1;
            continue;
        }
        i += 1;
        if (i >= f.len) {
            rt.out.write("%");
            break;
        }
        if (f[i] == '%') {
            rt.out.write("%");
            i += 1;
            continue;
        }
        var spec = Spec{};
        while (i < f.len) : (i += 1) {
            switch (f[i]) {
                '-' => spec.left = true,
                '+' => spec.plus = true,
                ' ' => spec.space = true,
                '0' => spec.zero = true,
                '#' => spec.alt = true,
                else => break,
            }
        }
        if (i < f.len and f[i] == '*') {
            const w = number(nextArg());
            if (w < 0) spec.left = true;
            spec.width = @intCast(@min(@abs(w), 4096));
            i += 1;
        } else {
            var w: usize = 0;
            var any = false;
            while (i < f.len and std.ascii.isDigit(f[i])) : (i += 1) {
                w = @min(w * 10 + (f[i] - '0'), 4096);
                any = true;
            }
            if (any) spec.width = w;
        }
        if (i < f.len and f[i] == '.') {
            i += 1;
            if (i < f.len and f[i] == '*') {
                const p = number(nextArg());
                spec.precision = if (p < 0) null else @intCast(@min(p, 4096));
                i += 1;
            } else {
                var p: usize = 0;
                while (i < f.len and std.ascii.isDigit(f[i])) : (i += 1) p = @min(p * 10 + (f[i] - '0'), 4096);
                spec.precision = p;
            }
        }
        // Length modifiers (l, h, ...) mean nothing here: skip them.
        while (i < f.len and std.mem.indexOfScalar(u8, "hlLqjzt", f[i]) != null) i += 1;
        if (i >= f.len) break;
        const conv = f[i];
        i += 1;
        switch (conv) {
            's' => {
                const a = nextArg();
                emit(spec, "", a[0..@min(a.len, spec.precision orelse a.len)], false);
            },
            'c' => {
                const a = nextArg();
                emit(spec, "", a[0..@min(a.len, 1)], false);
            },
            'b' => {
                // The argument with its escapes turned into bytes; \c stops all output there.
                const a = nextArg();
                var j: usize = 0;
                while (j < a.len) {
                    if (a[j] == '\\' and j + 1 < a.len and a[j + 1] == 'c') return false;
                    if (a[j] == '\\') {
                        j += escape(a, j, true);
                    } else {
                        rt.out.write(a[j .. j + 1]);
                        j += 1;
                    }
                }
            },
            'd', 'i', 'u', 'o', 'x', 'X' => integer(spec, conv, nextArg()),
            else => {
                rt.err.print("printf: %{c}: not a conversion this printf knows\n", .{conv});
                status = 1;
                return false;
            },
        }
    }
    return true;
}

pub fn main(args: rt.Args) u8 {
    if (args.argv.len < 2) {
        rt.err.write("usage: printf FORMAT [ARGUMENT...]\n");
        return 2;
    }
    const f = std.mem.span(args.argv[1]);
    args_left = args.argv[2..];
    while (true) {
        used_any = false;
        if (!format(f)) break;
        // Arguments left over: the format again, as long as it takes any.
        if (args_left.len == 0 or !used_any) break;
    }
    rt.out.flush();
    return status;
}
