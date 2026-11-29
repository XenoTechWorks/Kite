//! play: plays sound through /dev/dsp (the kernel's OSS sound device).
//!
//!     play FILE.wav           a WAV file (PCM, 8- or 16-bit, mono or stereo, any rate)
//!     play --tone [HZ] [MS]   a tone (440 Hz for a second), to try the sound
//!     play --volume [0-100]   show or set the volume (/dev/mixer)

const std = @import("std");
const rt = @import("lib/rt.zig");
const file = @import("lib/file.zig");
const sys = rt.sys;
pub const _start = rt._start;
comptime {
    _ = _start;
}
pub const panic = std.debug.FullPanic(rt.panicHandler);

const SNDCTL_DSP_SPEED: usize = 0xC0045002;
const SNDCTL_DSP_SETFMT: usize = 0xC0045005;
const SNDCTL_DSP_CHANNELS: usize = 0xC0045006;
const SNDCTL_DSP_SYNC: usize = 0x5001;
const SOUND_MIXER_READ_VOLUME: usize = 0x80044D00;
const SOUND_MIXER_WRITE_VOLUME: usize = 0xC0044D00;
const AFMT_U8: i32 = 0x08;
const AFMT_S16_LE: i32 = 0x10;

fn ioctl(fd: i32, request: usize, value: *i32) bool {
    return sys.check(sys.syscall3(sys.nr.ioctl, @bitCast(@as(isize, fd)), request, @intFromPtr(value))) == .ok;
}

fn openDsp() ?i32 {
    return switch (sys.open("/dev/dsp", sys.O_WRONLY, 0)) {
        .ok => |fd| @intCast(fd),
        .err => |e| {
            rt.err.print("play: can't open /dev/dsp: {s}{s}\n", .{ sys.errorText(e), if (e == 19) " (no sound card: start QEMU with one, see run.sh)" else "" });
            return null;
        },
    };
}

/// Sets the format, writes all the samples, and waits for them to finish playing.
fn playSamples(data: []const u8, rate: u32, channels: u32, bits: u32) u8 {
    const fd = openDsp() orelse return 1;
    defer sys.close(fd);
    var fmt: i32 = if (bits == 16) AFMT_S16_LE else AFMT_U8;
    var ch: i32 = @intCast(channels);
    var speed: i32 = @intCast(rate);
    if (!ioctl(fd, SNDCTL_DSP_SETFMT, &fmt) or !ioctl(fd, SNDCTL_DSP_CHANNELS, &ch) or !ioctl(fd, SNDCTL_DSP_SPEED, &speed)) {
        rt.err.write("play: the sound device didn't take the format\n");
        return 1;
    }
    rt.writeAll(fd, data);
    var zero: i32 = 0;
    _ = ioctl(fd, SNDCTL_DSP_SYNC, &zero);
    return 0;
}

fn playWav(path: []const u8) u8 {
    var buf: [1100]u8 = undefined;
    const z = rt.cstr(&buf, path) orelse return 1;
    const data = file.read(z) catch |e| {
        rt.err.print("play: can't read {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    defer std.heap.page_allocator.free(data);
    if (data.len < 12 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) {
        rt.err.print("play: {s} isn't a WAV file\n", .{path});
        return 1;
    }
    // The chunks: "fmt " says how the samples are, "data" holds them.
    var at: usize = 12;
    var rate: u32 = 0;
    var channels: u32 = 0;
    var bits: u32 = 0;
    while (at + 8 <= data.len) {
        const id = data[at..][0..4];
        const size = std.mem.readInt(u32, data[at + 4 ..][0..4], .little);
        const body = data[at + 8 .. @min(data.len, at + 8 + size)];
        if (std.mem.eql(u8, id, "fmt ") and body.len >= 16) {
            const format = std.mem.readInt(u16, body[0..2], .little);
            channels = std.mem.readInt(u16, body[2..4], .little);
            rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
            if (format != 1 and format != 0xFFFE) {
                rt.err.print("play: {s} is compressed (format {d}); only plain PCM plays\n", .{ path, format });
                return 1;
            }
        } else if (std.mem.eql(u8, id, "data")) {
            if (rate == 0) break;
            if ((bits != 8 and bits != 16) or channels == 0 or channels > 2) {
                rt.err.print("play: {s} is {d}-bit with {d} channels; this plays 8 or 16 bits, 1 or 2 channels\n", .{ path, bits, channels });
                return 1;
            }
            rt.out.print("Playing {s}: {d} Hz, {d}-bit, {s}\n", .{ path, rate, bits, if (channels == 1) "mono" else "stereo" });
            rt.out.flush();
            return playSamples(body, rate, channels, bits);
        }
        at += 8 + size + (size & 1);
    }
    rt.err.print("play: {s} has no sound in it\n", .{path});
    return 1;
}

fn playTone(hz: u32, ms: u32) u8 {
    const rate: u32 = 48000;
    const frames = rate * ms / 1000;
    const samples = std.heap.page_allocator.alloc(u8, frames * 4) catch return 1;
    defer std.heap.page_allocator.free(samples);
    for (0..frames) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(rate));
        // Soft at both ends, so it doesn't click.
        const edge = @min(@as(f32, @floatFromInt(i)), @as(f32, @floatFromInt(frames - i))) / 2400.0;
        const v: i16 = @intFromFloat(@sin(t * @as(f32, @floatFromInt(hz)) * 2 * std.math.pi) * 9000 * @min(1.0, edge));
        std.mem.writeInt(i16, samples[i * 4 ..][0..2], v, .little);
        std.mem.writeInt(i16, samples[i * 4 + 2 ..][0..2], v, .little);
    }
    return playSamples(samples, rate, 2, 16);
}

fn volume(arg: ?[]const u8) u8 {
    const fd: i32 = switch (sys.open("/dev/mixer", sys.O_RDWR, 0)) {
        .ok => |f| @intCast(f),
        .err => |e| {
            rt.err.print("play: can't open /dev/mixer: {s}\n", .{sys.errorText(e)});
            return 1;
        },
    };
    defer sys.close(fd);
    var v: i32 = 0;
    if (arg) |a| {
        const n = std.fmt.parseInt(i32, a, 10) catch {
            rt.err.write("play: the volume is a number from 0 to 100\n");
            return 2;
        };
        v = std.math.clamp(n, 0, 100) * 0x101;
        if (!ioctl(fd, SOUND_MIXER_WRITE_VOLUME, &v)) return 1;
    } else if (!ioctl(fd, SOUND_MIXER_READ_VOLUME, &v)) return 1;
    rt.out.print("Volume: {d}%\n", .{v & 0xff});
    return 0;
}

pub fn main(args: rt.Args) u8 {
    const first = args.get(1) orelse {
        rt.err.write("usage: play FILE.wav | play --tone [HZ] [MS] | play --volume [0-100]\n");
        return 2;
    };
    if (std.mem.eql(u8, first, "--tone")) {
        const hz = std.fmt.parseInt(u32, args.get(2) orelse "440", 10) catch 440;
        const ms = std.fmt.parseInt(u32, args.get(3) orelse "1000", 10) catch 1000;
        return playTone(@max(20, @min(hz, 20000)), @max(10, @min(ms, 60000)));
    }
    if (std.mem.eql(u8, first, "--volume")) return volume(args.get(2));
    var status: u8 = 0;
    for (args.argv[1..]) |a| {
        if (playWav(std.mem.span(a)) != 0) status = 1;
    }
    return status;
}
