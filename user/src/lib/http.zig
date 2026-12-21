//! Fetching a file over HTTP or HTTPS: what Software and `pkg get` download packages with. HTTPS
//! is the standard library's TLS client, with the certificate authorities in /etc/ssl/certs; a
//! server that can't prove its name is refused.
//!
//!     const data = try http.get("http://10.0.2.2:8086/index", null);

const std = @import("std");
const rt = @import("rt.zig");
const net = @import("net.zig");
const sys = rt.sys;

const gpa = std.heap.page_allocator;

pub const Error = error{ BadUrl, NoNetwork, NoSuchHost, Refused, TimedOut, Failed, BadResponse, NotFound, NotTrusted, OutOfMemory };

/// Told how far a download has got: bytes so far, and the total when the server says.
pub const Progress = struct {
    context: *anyopaque,
    report: *const fn (context: *anyopaque, got: usize, total: ?usize) void,
};

pub const Url = struct { secure: bool, host: []const u8, port: u16, path: []const u8 };

/// "http://host[:port]/path", or https.
pub fn parseUrl(url: []const u8) ?Url {
    const secure = std.mem.startsWith(u8, url, "https://");
    if (!secure and !std.mem.startsWith(u8, url, "http://")) return null;
    // (Nothing in it may end the request's line and start another.)
    for (url) |ch| if (ch <= ' ' or ch == 127) return null;
    const rest = url[if (secure) "https://".len else "http://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const path = if (slash < rest.len) rest[slash..] else "/";
    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        const port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return null;
        return .{ .secure = secure, .host = authority[0..colon], .port = port, .path = path };
    }
    return if (authority.len > 0) .{ .secure = secure, .host = authority, .port = if (secure) 443 else 80, .path = path } else null;
}

/// The "https://host[:port]" a URL starts with.
fn origin(url: []const u8) []const u8 {
    const host = (std.mem.indexOf(u8, url, "://") orelse return url) + 3;
    return url[0 .. std.mem.indexOfScalarPos(u8, url, host, '/') orelse url.len];
}

/// How long to wait for the server to say anything before giving up.
const timeout_ms = 20_000;

fn waitReadable(fd: i32) bool {
    var pfd = [1]extern struct { fd: i32, events: i16 = 1, revents: i16 = 0 }{.{ .fd = fd }};
    while (true) {
        const r = sys.check(sys.syscall3(7, @intFromPtr(&pfd), 1, timeout_ms)); // poll
        switch (r) {
            .ok => |n| return n > 0,
            .err => |e| if (e != sys.EINTR) return false,
        }
    }
}

/// The network as a std.Io reader and writer, which is what the TLS client works on.
const Socket = struct {
    fd: i32,
    in: std.Io.Reader,
    out: std.Io.Writer,
    timed_out: bool = false,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const s: *Socket = @alignCast(@fieldParentPtr("in", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        while (true) {
            if (!waitReadable(s.fd)) {
                s.timed_out = true;
                return error.ReadFailed;
            }
            switch (sys.read(s.fd, dest)) {
                .ok => |n| {
                    if (n == 0) return error.EndOfStream;
                    w.advance(n);
                    return n;
                },
                .err => |e| if (e != sys.EINTR) return error.ReadFailed,
            }
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const s: *Socket = @alignCast(@fieldParentPtr("out", w));
        if (!writeFull(s.fd, w.buffered())) return error.WriteFailed;
        w.end = 0;
        var n: usize = 0;
        for (data, 0..) |piece, k| {
            for (0..if (k == data.len - 1) splat else 1) |_| {
                if (!writeFull(s.fd, piece)) return error.WriteFailed;
                n += piece.len;
            }
        }
        return n;
    }
};

const tls = std.crypto.tls;
const Bundle = std.crypto.Certificate.Bundle;

/// The authorities whose certificates are trusted, read when first needed.
const authorities_path = "/etc/ssl/certs/ca-certificates.crt";
var authorities: ?Bundle = null;
var authorities_lock: std.Io.RwLock = .init;

fn loadAuthorities(now: i64) ?*Bundle {
    if (authorities) |*a| return a;
    const text = @import("file.zig").read(authorities_path) catch return null;
    defer gpa.free(text);
    var bundle: Bundle = .empty;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, begin)) |b| {
        const from = b + begin.len;
        const to = std.mem.indexOfPos(u8, text, from, end) orelse break;
        at = to + end.len;
        const start: u32 = @intCast(bundle.bytes.items.len);
        bundle.bytes.ensureUnusedCapacity(gpa, to - from) catch return null;
        const n = decoder.decode(bundle.bytes.allocatedSlice()[start..], text[from..to]) catch continue;
        bundle.bytes.items.len += n;
        // One that can't be read isn't trusted; the others are.
        bundle.parseCert(gpa, start, now) catch {
            bundle.bytes.items.len = start;
        };
    }
    authorities = bundle;
    return &authorities.?;
}

/// A request sent, with its answer coming in. It stays where it was made: its parts point at
/// each other.
const Connection = struct {
    socket: Socket,
    client: tls.Client,
    secure: bool,
    /// How long the body is, when the server says.
    total: ?usize = null,
    /// Where it says to look instead (a redirect).
    location: ?[]u8 = null,
    buffers: [4][tls.Client.min_buffer_len]u8,

    fn start(c: *Connection, url: Url) Error!void {
        const ip = net.lookup(url.host) orelse return error.NoSuchHost;
        const fd = net.tcpConnect(ip, url.port) catch |e| return switch (e) {
            error.NoNetwork => error.NoNetwork,
            error.Refused => error.Refused,
            error.TimedOut => error.TimedOut,
            error.Failed => error.Failed,
        };
        c.total = null;
        c.location = null;
        c.secure = url.secure;
        c.socket = .{
            .fd = fd,
            .in = .{ .vtable = &.{ .stream = Socket.stream }, .buffer = &c.buffers[0], .seek = 0, .end = 0 },
            .out = .{ .vtable = &.{ .drain = Socket.drain }, .buffer = &c.buffers[1] },
        };
        errdefer c.stop();
        if (c.secure) try c.handshake(url.host);
        const out = if (c.secure) &c.client.writer else &c.socket.out;
        // (1.0, so that nobody answers in chunks.)
        out.print("GET {s} HTTP/1.0\r\nHost: {s}\r\nUser-Agent: Kite\r\nAccept: */*\r\nConnection: close\r\n\r\n", .{ url.path, url.host }) catch return error.Failed;
        out.flush() catch return error.Failed;
        c.socket.out.flush() catch return error.Failed;
        try c.readHead();
    }

    fn stop(c: *Connection) void {
        if (c.location) |l| gpa.free(l);
        c.location = null;
        sys.close(c.socket.fd);
    }

    fn handshake(c: *Connection, host: []const u8) Error!void {
        // Without real randomness there's no secret to keep: better not to connect.
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        switch (sys.check(sys.syscall3(318, @intFromPtr(&entropy), entropy.len, 0))) { // getrandom
            .ok => |n| if (n != entropy.len) return error.Failed,
            .err => return error.Failed,
        }
        defer std.crypto.secureZero(u8, &entropy);
        var ts: [2]i64 = .{ 0, 0 };
        _ = sys.syscall2(sys.nr.clock_gettime, 0, @intFromPtr(&ts));
        const bundle = loadAuthorities(ts[0]) orelse return error.NotTrusted;
        c.client = tls.Client.init(&c.socket.in, &c.socket.out, .{
            .host = .{ .explicit = host },
            // (The lock is never waited for, with one thread, so it needs no real Io.)
            .ca = .{ .bundle = .{ .gpa = gpa, .io = std.Io.failing, .lock = &authorities_lock, .bundle = bundle } },
            .write_buffer = &c.buffers[2],
            .read_buffer = &c.buffers[3],
            .entropy = &entropy,
            .realtime_now = .{ .nanoseconds = @as(i96, ts[0]) * std.time.ns_per_s },
            // The length in the answer tells whether all of it came.
            .allow_truncation_attacks = true,
        }) catch |e| return switch (e) {
            error.ReadFailed, error.WriteFailed, error.TlsConnectionTruncated => if (c.socket.timed_out) error.TimedOut else error.Failed,
            else => error.NotTrusted,
        };
    }

    /// What has come of the answer, as much as there is (the caller tosses what it used); null at
    /// its end.
    fn some(c: *Connection) Error!?[]const u8 {
        const in = c.reader();
        return in.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => null,
            error.ReadFailed => if (c.socket.timed_out) error.TimedOut else error.Failed,
        };
    }

    fn reader(c: *Connection) *std.Io.Reader {
        return if (c.secure) &c.client.reader else &c.socket.in;
    }

    fn readHead(c: *Connection) Error!void {
        var head = std.ArrayList(u8).empty;
        defer head.deinit(gpa);
        while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) {
            if (head.items.len > 64 * 1024) return error.BadResponse;
            const got = (try c.some()) orelse return error.BadResponse;
            try head.append(gpa, got[0]);
            c.reader().toss(1);
        }
        var lines = std.mem.splitSequence(u8, head.items, "\r\n");
        var words = std.mem.tokenizeScalar(u8, lines.next() orelse "", ' ');
        _ = words.next(); // HTTP/1.1
        const status = std.fmt.parseInt(u16, words.next() orelse "", 10) catch return error.BadResponse;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) c.total = std.fmt.parseInt(usize, value, 10) catch null;
            if (std.ascii.eqlIgnoreCase(line[0..colon], "location") and c.location == null) c.location = try gpa.dupe(u8, value);
            // (In chunks, which nobody should send to a 1.0 request.)
            if (std.ascii.eqlIgnoreCase(line[0..colon], "transfer-encoding") and status == 200) return error.BadResponse;
        }
        switch (status) {
            200 => {
                if (c.location) |l| gpa.free(l);
                c.location = null;
                // Over TLS a connection that's cut can't be told from one that ended.
                if (c.secure and c.total == null) return error.BadResponse;
            },
            301, 302, 303, 307, 308 => if (c.location == null) return error.BadResponse,
            404 => return error.NotFound,
            else => return error.BadResponse,
        }
    }
};

/// Where a download goes.
const Sink = union(enum) {
    file: i32,
    memory: *std.ArrayList(u8),

    fn put(s: Sink, bytes: []const u8) Error!void {
        switch (s) {
            .file => |fd| if (!writeFull(fd, bytes)) return error.Failed, // the disk is full
            .memory => |list| try list.appendSlice(gpa, bytes),
        }
    }
};

/// Fetches `url` into `sink`, following redirects (never from https to http). How much it was.
fn fetch(url: []const u8, sink: Sink, progress: ?Progress) Error!usize {
    const c = try gpa.create(Connection);
    defer gpa.destroy(c);
    var address = try gpa.dupe(u8, url);
    defer gpa.free(address);
    for (0..6) |_| {
        const u = parseUrl(address) orelse return error.BadUrl;
        try c.start(u);
        defer c.stop();
        if (c.location) |to| {
            const next = if (std.mem.startsWith(u8, to, "/"))
                try std.fmt.allocPrint(gpa, "{s}{s}", .{ origin(address), to })
            else
                try gpa.dupe(u8, to);
            const safe = if (parseUrl(next)) |n| n.secure or !u.secure else false;
            gpa.free(address);
            address = next;
            if (!safe) return error.BadUrl;
            continue;
        }
        var got: usize = 0;
        while (c.total == null or got < c.total.?) {
            var bytes = (try c.some()) orelse break;
            if (c.total) |t| bytes = bytes[0..@min(bytes.len, t - got)];
            try sink.put(bytes);
            c.reader().toss(bytes.len);
            got += bytes.len;
            if (progress) |p| p.report(p.context, got, c.total);
        }
        if (c.total) |t| if (got < t) return error.Failed; // cut off
        return got;
    }
    return error.BadResponse; // round in circles
}

/// Like get, but the body goes into the file at `path` (made, or emptied) as it comes rather
/// than into memory: for downloads bigger than the memory there is. Returns its size.
pub fn getToFile(url: []const u8, path: [*:0]const u8, progress: ?Progress) Error!usize {
    const out: i32 = switch (sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0o644)) {
        .ok => |o| @intCast(o),
        .err => return error.Failed,
    };
    defer sys.close(out);
    return fetch(url, .{ .file = out }, progress);
}

/// The body of `url`, which the caller frees.
pub fn get(url: []const u8, progress: ?Progress) Error![]u8 {
    var data = std.ArrayList(u8).empty;
    errdefer data.deinit(gpa);
    _ = try fetch(url, .{ .memory = &data }, progress);
    return data.toOwnedSlice(gpa);
}

pub fn errorText(e: Error) []const u8 {
    return switch (e) {
        error.BadUrl => "the address isn't an http:// or https:// one",
        error.NoNetwork => "there's no network",
        error.NoSuchHost => "the server's name can't be found",
        error.Refused => "the server isn't running (connection refused)",
        error.TimedOut => "the server didn't answer",
        error.Failed => "the connection failed",
        error.BadResponse => "the server sent something unexpected",
        error.NotTrusted => "the server couldn't prove who it is (is this computer's clock right?)",
        error.NotFound => "the server doesn't have it",
        error.OutOfMemory => "out of memory",
    };
}

/// Writes all of bytes; false if it can't (the disk is full).
fn writeFull(fd: i32, bytes: []const u8) bool {
    var at: usize = 0;
    while (at < bytes.len) {
        switch (sys.write(fd, bytes[at..])) {
            .ok => |n| {
                if (n == 0) return false;
                at += n;
            },
            .err => |e| if (e != sys.EINTR) return false,
        }
    }
    return true;
}
