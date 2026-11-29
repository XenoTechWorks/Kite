//! The keyboard, Wayland's way. The kernel tells Lumen which character a key made (with shift and
//! ctrl); Wayland clients want the key itself, as a Linux evdev key code, plus a keymap (XKB) to
//! turn codes into characters. So this turns characters back into keys of a US keyboard, and hands
//! clients the matching US keymap.

/// A US layout, which libxkbcommon fills in from its own data (/usr/share/X11/xkb).
pub const keymap =
    \\xkb_keymap {
    \\  xkb_keycodes { include "evdev+aliases(qwerty)" };
    \\  xkb_types { include "complete" };
    \\  xkb_compat { include "complete" };
    \\  xkb_symbols { include "pc+us+inet(evdev)" };
    \\  xkb_geometry { include "pc(pc105)" };
    \\};
    \\
;

/// XKB modifier masks in that keymap.
pub const mod_shift: u32 = 1;
pub const mod_ctrl: u32 = 4;

pub const Key = struct { code: u32, shift: bool };

/// The evdev key for a character or one of gui.Key's special codes.
pub fn fromChar(ch: u32) ?Key {
    const plain = struct {
        fn k(code: u32) ?Key {
            return .{ .code = code, .shift = false };
        }
        fn s(code: u32) ?Key {
            return .{ .code = code, .shift = true };
        }
    };
    const k = plain.k;
    const s = plain.s;
    return switch (ch) {
        'a'...'z' => k(letters[ch - 'a']),
        'A'...'Z' => s(letters[ch - 'A']),
        '1'...'9' => k(2 + ch - '1'),
        '0' => k(11),
        '!' => s(2),
        '@' => s(3),
        '#' => s(4),
        '$' => s(5),
        '%' => s(6),
        '^' => s(7),
        '&' => s(8),
        '*' => s(9),
        '(' => s(10),
        ')' => s(11),
        '-' => k(12),
        '_' => s(12),
        '=' => k(13),
        '+' => s(13),
        '[' => k(26),
        '{' => s(26),
        ']' => k(27),
        '}' => s(27),
        ';' => k(39),
        ':' => s(39),
        '\'' => k(40),
        '"' => s(40),
        '`' => k(41),
        '~' => s(41),
        '\\' => k(43),
        '|' => s(43),
        ',' => k(51),
        '<' => s(51),
        '.' => k(52),
        '>' => s(52),
        '/' => k(53),
        '?' => s(53),
        ' ' => k(57),
        13 => k(28), // Enter
        8 => k(14), // Backspace
        9 => k(15), // Tab
        27 => k(1), // Escape
        127 => k(111), // Delete
        0x100 => k(103), // up
        0x101 => k(108), // down
        0x102 => k(106), // right
        0x103 => k(105), // left
        0x104 => k(102), // home
        0x105 => k(107), // end
        0x106 => k(104), // page up
        0x107 => k(109), // page down
        0x110...0x119 => k(59 + ch - 0x110), // F1..F10
        0x11A => k(87), // F11
        else => null,
    };
}

const letters = [26]u32{ 30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44 };

/// The kernel turns Ctrl+letter into 1..26 (as terminals do); this undoes that.
pub fn unctrl(ch: u32) u32 {
    return switch (ch) {
        8, 9, 13 => ch,
        1...7, 10...12, 14...26 => 'a' + ch - 1,
        else => ch,
    };
}
