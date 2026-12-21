//! The time zone: what the clock on the wall says, from the time the kernel keeps (UTC).
//!
//! The zone is /etc/localtime, as on Linux: a link to one of the files in /usr/share/zoneinfo
//! (TZif, the format `zic` writes), which the installer sets. Without one it's UTC. A TZif file
//! lists the moments the offset changed, and ends with a POSIX TZ rule ("CET-1CEST,M3.5.0,M10.5.0/3")
//! for the times after its list: today's files leave the list short and lean on the rule, so both
//! are read here.

const std = @import("std");
const sys = @import("sys.zig");

/// What the clock says at some moment: seconds east of UTC, whether it's summer time, and the
/// zone's short name ("CET", "EDT", "UTC").
pub const Local = struct {
    offset: i32 = 0,
    dst: bool = false,
    abbrev_buf: [16]u8 = "UTC".* ++ @as([13]u8, @splat(0)),
    abbrev_len: u8 = 3,

    pub fn abbrev(l: *const Local) []const u8 {
        return l.abbrev_buf[0..l.abbrev_len];
    }

    fn named(offset: i32, dst: bool, name: []const u8) Local {
        var l = Local{ .offset = offset, .dst = dst, .abbrev_len = @intCast(@min(name.len, 16)) };
        @memcpy(l.abbrev_buf[0..l.abbrev_len], name[0..l.abbrev_len]);
        return l;
    }
};

// ---- the zone file, read once ----

var loaded = false;
var data_buf: [256 * 1024]u8 = undefined;
var zone: ?Zone = null;

/// /etc/localtime, read the first time it's needed. (A program that runs for long, like the
/// clock, calls `reload` now and then to notice a change.)
fn current() ?*const Zone {
    if (!loaded) reload();
    return if (zone) |*z| z else null;
}

pub fn reload() void {
    loaded = true;
    zone = null;
    const fd: i32 = switch (sys.open("/etc/localtime", sys.O_RDONLY | sys.O_CLOEXEC, 0)) {
        .ok => |fd| @intCast(fd),
        .err => return,
    };
    defer sys.close(fd);
    var n: usize = 0;
    while (n < data_buf.len) switch (sys.read(fd, data_buf[n..])) {
        .ok => |got| {
            if (got == 0) break;
            n += got;
        },
        .err => |e| if (e != sys.EINTR) return,
    };
    zone = Zone.parse(data_buf[0..n]);
}

/// What the clock says at `utc` (seconds since 1970), in the zone this system is set to.
pub fn at(utc: i64) Local {
    const z = current() orelse return .{};
    return z.at(utc);
}

/// `utc` moved to the wall clock: the seconds since 1970 whose UTC reading is the local one.
pub fn local(utc: i64) i64 {
    return utc + at(utc).offset;
}

/// The zone's name, from where /etc/localtime points ("Europe/Paris"), or "UTC".
pub fn zoneName(buf: []u8) []const u8 {
    const n = switch (sys.check(sys.syscall3(sys.nr.readlink, @intFromPtr("/etc/localtime"), @intFromPtr(buf.ptr), buf.len))) {
        .ok => |n| n,
        .err => return "UTC",
    };
    const target = buf[0..n];
    const marker = "zoneinfo/";
    const i = std.mem.indexOf(u8, target, marker) orelse return target;
    return target[i + marker.len ..];
}

// ---- TZif ----

pub const Zone = struct {
    data: []const u8,
    /// Where the 64-bit list starts, and its counts.
    times: []const u8,
    indexes: []const u8,
    types: []const u8,
    chars: []const u8,
    /// The rule for after the list ("" if there's none).
    footer: []const u8,

    pub fn parse(data: []const u8) ?Zone {
        if (data.len < 44 or !std.mem.eql(u8, data[0..4], "TZif")) return null;
        const version = data[4];
        var h = Header.read(data[0..44]);
        var at_: usize = 44;
        var time_size: usize = 4;
        if (version >= '2') {
            // Past the 32-bit block to the 64-bit one, which has its own header.
            at_ += h.blockSize(4);
            if (data.len < at_ + 44 or !std.mem.eql(u8, data[at_..][0..4], "TZif")) return null;
            h = Header.read(data[at_..][0..44]);
            at_ += 44;
            time_size = 8;
        }
        if (data.len < at_ + h.blockSize(time_size)) return null;
        const times = data[at_..][0 .. h.timecnt * time_size];
        const indexes = data[at_ + times.len ..][0..h.timecnt];
        const types = data[at_ + times.len + indexes.len ..][0 .. h.typecnt * 6];
        const chars = data[at_ + times.len + indexes.len + types.len ..][0..h.charcnt];
        var footer: []const u8 = "";
        const end = at_ + h.blockSize(time_size);
        if (version >= '2' and end < data.len and data[end] == '\n') {
            const rest = data[end + 1 ..];
            footer = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
        }
        if (h.typecnt == 0) return null;
        for (indexes) |i| if (i >= h.typecnt) return null;
        return .{ .data = data, .times = times, .indexes = indexes, .types = types, .chars = chars, .footer = footer };
    }

    fn time(z: *const Zone, i: usize) i64 {
        if (z.times.len == z.indexes.len * 8) return std.mem.readInt(i64, z.times[i * 8 ..][0..8], .big);
        return std.mem.readInt(i32, z.times[i * 4 ..][0..4], .big);
    }

    fn kind(z: *const Zone, t: usize) Local {
        const e = z.types[t * 6 ..][0..6];
        const offset = std.mem.readInt(i32, e[0..4], .big);
        const abbr_at = @min(e[5], z.chars.len);
        const rest = z.chars[abbr_at..];
        return Local.named(offset, e[4] != 0, rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse rest.len]);
    }

    pub fn at(z: *const Zone, utc: i64) Local {
        const n = z.indexes.len;
        if (n == 0 or utc >= z.time(n - 1)) {
            if (z.footer.len > 0) if (Rule.parse(z.footer)) |r| return r.at(utc);
            if (n == 0) return z.kind(0);
            return z.kind(z.indexes[n - 1]);
        }
        if (utc < z.time(0)) {
            // Before the first change: the first type that isn't summer time.
            for (0..z.types.len / 6) |t| if (z.types[t * 6 + 4] == 0) return z.kind(t);
            return z.kind(0);
        }
        // The last change at or before `utc`.
        var lo: usize = 0;
        var hi: usize = n - 1;
        while (lo < hi) {
            const mid = (lo + hi + 1) / 2;
            if (z.time(mid) <= utc) lo = mid else hi = mid - 1;
        }
        return z.kind(z.indexes[lo]);
    }
};

const Header = struct {
    isutcnt: usize,
    isstdcnt: usize,
    leapcnt: usize,
    timecnt: usize,
    typecnt: usize,
    charcnt: usize,

    fn read(h: *const [44]u8) Header {
        const n = struct {
            fn f(b: *const [44]u8, i: usize) usize {
                return std.mem.readInt(u32, b[20 + i * 4 ..][0..4], .big);
            }
        }.f;
        return .{ .isutcnt = n(h, 0), .isstdcnt = n(h, 1), .leapcnt = n(h, 2), .timecnt = n(h, 3), .typecnt = n(h, 4), .charcnt = n(h, 5) };
    }

    fn blockSize(h: Header, time_size: usize) usize {
        return h.timecnt * time_size + h.timecnt + h.typecnt * 6 + h.charcnt + h.leapcnt * (time_size + 4) + h.isstdcnt + h.isutcnt;
    }
};

// ---- POSIX TZ rules ----

/// "STDoffset[DST[offset][,start[/time],end[/time]]]", e.g. "EST5EDT,M3.2.0,M11.1.0".
pub const Rule = struct {
    std_name: []const u8,
    /// Seconds east of UTC (the string says west: "EST5" is UTC-5).
    std_offset: i32,
    dst_name: []const u8 = "",
    dst_offset: i32 = 0,
    start: When = .{},
    end: When = .{},

    const When = struct {
        kind: enum { month, julian, zero_based } = .month,
        month: u8 = 0,
        week: u8 = 0,
        weekday: u8 = 0,
        day: u16 = 0,
        /// Seconds after midnight, local time (may be negative or past 24 hours).
        time: i32 = 2 * 3600,

        fn dayOfYear(w: When, year: i64) i64 {
            return dayOfYearImpl(w, year);
        }
    };

    pub fn parse(s: []const u8) ?Rule {
        var p = Parser{ .s = s };
        var r = Rule{ .std_name = p.name() orelse return null, .std_offset = -(p.offset() orelse return null) };
        if (p.done()) return r;
        r.dst_name = p.name() orelse return null;
        r.dst_offset = r.std_offset + 3600;
        if (!p.done() and p.peek() != ',') r.dst_offset = -(p.offset() orelse return null);
        if (p.done()) {
            // Summer time with no rule given: the US rule POSIX falls back on.
            r.start = .{ .month = 3, .week = 2, .weekday = 0 };
            r.end = .{ .month = 11, .week = 1, .weekday = 0 };
            return r;
        }
        if (!p.eat(',')) return null;
        r.start = p.when() orelse return null;
        if (!p.eat(',')) return null;
        r.end = p.when() orelse return null;
        return r;
    }

    pub fn at(r: Rule, utc: i64) Local {
        if (r.dst_name.len == 0) return Local.named(r.std_offset, false, r.std_name);
        const year = civilFromDays(@divFloor(utc + r.std_offset, 86400)).year;
        // Summer time starts at a time given in standard time, and ends at one in summer time.
        const start = daysFromCivil(year, 1, 1) * 86400 + r.start.dayOfYear(year) * 86400 + r.start.time - r.std_offset;
        const end = daysFromCivil(year, 1, 1) * 86400 + r.end.dayOfYear(year) * 86400 + r.end.time - r.dst_offset;
        // (Southern summers span the new year: then it's summer outside end..start.)
        const summer = if (start < end) utc >= start and utc < end else !(utc >= end and utc < start);
        return if (summer) Local.named(r.dst_offset, true, r.dst_name) else Local.named(r.std_offset, false, r.std_name);
    }
};

fn leap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

const month_days = [_]i64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

/// Days from the start of `year` to the day `w` names (0 for 1 January).
fn dayOfYearImpl(w: Rule.When, year: i64) i64 {
    switch (w.kind) {
        // Jn: 1..365, never counting 29 February.
        .julian => return @as(i64, w.day) - 1 + @intFromBool(leap(year) and w.day >= 60),
        .zero_based => return w.day,
        .month => {
            const first = daysFromCivil(year, w.month, 1);
            // 1 January 1970 was a Thursday (4).
            const first_weekday = @mod(first + 4, 7);
            var day = @mod(@as(i64, w.weekday) - first_weekday + 7, 7) + (@as(i64, w.week) - 1) * 7;
            var length = month_days[w.month - 1];
            if (w.month == 2 and leap(year)) length += 1;
            while (day >= length) day -= 7; // week 5: the last one
            return first + day - daysFromCivil(year, 1, 1);
        },
    }
}

const Parser = struct {
    s: []const u8,
    i: usize = 0,

    fn done(p: *const Parser) bool {
        return p.i >= p.s.len;
    }

    fn peek(p: *const Parser) u8 {
        return if (p.done()) 0 else p.s[p.i];
    }

    fn eat(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.i += 1;
        return true;
    }

    /// "CET", or "<+03>" for a name that isn't letters.
    fn name(p: *Parser) ?[]const u8 {
        if (p.eat('<')) {
            const from = p.i;
            while (!p.done() and p.peek() != '>') p.i += 1;
            const n = p.s[from..p.i];
            if (!p.eat('>')) return null;
            return n;
        }
        const from = p.i;
        while (std.ascii.isAlphabetic(p.peek())) p.i += 1;
        return if (p.i - from >= 3) p.s[from..p.i] else null;
    }

    fn number(p: *Parser) ?i32 {
        const from = p.i;
        var n: i32 = 0;
        while (std.ascii.isDigit(p.peek())) : (p.i += 1) n = n * 10 + (p.s[p.i] - '0');
        return if (p.i == from) null else n;
    }

    /// [+-]hh[:mm[:ss]] in seconds.
    fn offset(p: *Parser) ?i32 {
        var sign: i32 = 1;
        if (p.eat('-')) sign = -1 else _ = p.eat('+');
        var t = (p.number() orelse return null) * 3600;
        if (p.eat(':')) {
            t += (p.number() orelse return null) * 60;
            if (p.eat(':')) t += p.number() orelse return null;
        }
        return sign * t;
    }

    fn when(p: *Parser) ?Rule.When {
        var w = Rule.When{};
        if (p.eat('M')) {
            w.month = @intCast(p.number() orelse return null);
            if (!p.eat('.')) return null;
            w.week = @intCast(p.number() orelse return null);
            if (!p.eat('.')) return null;
            w.weekday = @intCast(p.number() orelse return null);
            if (w.month < 1 or w.month > 12 or w.week < 1 or w.week > 5 or w.weekday > 6) return null;
        } else if (p.eat('J')) {
            w.kind = .julian;
            w.day = @intCast(p.number() orelse return null);
            if (w.day < 1 or w.day > 365) return null;
        } else {
            w.kind = .zero_based;
            w.day = @intCast(p.number() orelse return null);
            if (w.day > 365) return null;
        }
        if (p.eat('/')) w.time = p.offset() orelse return null;
        return w;
    }
};

// ---- dates (Howard Hinnant's algorithms) ----

pub const Civil = struct { year: i64, month: u8, day: u8 };

/// The date `days` after 1 January 1970.
pub fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = yoe + era * 400 + @intFromBool(month <= 2), .month = @intCast(month), .day = @intCast(day) };
}

/// Days from 1 January 1970 to the date.
pub fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// The day of the week, 0 for Sunday.
pub fn weekday(days: i64) u8 {
    return @intCast(@mod(days + 4, 7));
}

test "rules" {
    const r = Rule.parse("EST5EDT,M3.2.0,M11.1.0").?;
    // 2026-07-01 12:00 UTC: summer, UTC-4.
    try std.testing.expectEqual(@as(i32, -4 * 3600), r.at(daysFromCivil(2026, 7, 1) * 86400 + 12 * 3600).offset);
    try std.testing.expectEqual(@as(i32, -5 * 3600), r.at(daysFromCivil(2026, 1, 1) * 86400).offset);
}
