//! Just enough of an RFB (VNC) client to send a compositor input and see what
//! it shows: the handshake, Apple Diffie-Hellman authentication, pointer and
//! key events (by keysym, and by key code for Shift), the cursor
//! pseudo-encoding, and the picture in raw encoding (`readFrame`).
//!
//! It exists so that a test can put input into a Wayland window the way a
//! person does -- through the compositor, which decides which surface it
//! goes to and turns it into `wl_pointer` and `wl_keyboard` events. Weston's
//! VNC backend is the one way to do that to a compositor with no hardware:
//! the headless backend has no seat, and the test plugin that can inject
//! input is not in the distributions' packages.
//!
//! Weston offers RSA-AES and Apple Diffie-Hellman (security type 30), and
//! checks the user name and password with PAM; with TLS turned off there is
//! no plain-text option. Type 30 is the smaller of the two: a Diffie-Hellman
//! exchange over the server's prime, MD5 of the shared secret as an AES-128
//! key, and the credentials as one ECB-encrypted 128-byte block.
//!
//! Linux, libc sockets, blocking. A test tool, not part of the toolkit.

const std = @import("std");

const Modulus = std.crypto.ff.Modulus(4096);
const Aes128 = std.crypto.core.aes.Aes128;
const Md5 = std.crypto.hash.Md5;

extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn getrandom(buf: [*]u8, n: usize, flags: c_uint) isize;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn setsockopt(fd: c_int, level: c_int, name: c_int, value: *const anyopaque, len: u32) c_int;

const AF_INET = 2;
const SOCK_STREAM = 1;
const SOL_SOCKET = 1;
const SO_RCVTIMEO = 20;

const SockaddrIn = extern struct {
    family: u16 = AF_INET,
    port_be: u16,
    addr_be: u32,
    zero: [8]u8 = @splat(0),
};

pub const Error = error{
    Connect,
    /// The server closed the connection, or said nothing for five seconds.
    Closed,
    NotRfb,
    NoAppleDh,
    BadKey,
    AuthFailed,
    Random,
    /// A server message this client does not read, which leaves the rest of
    /// the stream unreadable.
    Unexpected,
    /// `keyCode` on a server that has not said it takes key codes.
    NoKeyCodes,
};

/// X keysyms for the keys a test presses.
pub const keysym = struct {
    pub const tab: u32 = 0xff09;
    pub const shift_l: u32 = 0xffe1;
    pub const escape: u32 = 0xff1b;
    // Read out of `/usr/include/X11/keysymdef.h`, where the two above it
    // also are -- which is what makes these two believable rather than
    // recalled.
    pub const up: u32 = 0xff52;
    pub const down: u32 = 0xff54;
};

/// Key codes, for `keyCode`. The QEMU extended key event carries a "qnum",
/// which is the PC's XT scan code; below 0x54 that is also the Linux evdev
/// number, which is what neatvnc turns it into on the way to Weston.
pub const keycode = struct {
    pub const tab: u32 = 15;
    pub const left_shift: u32 = 42;
};

/// The key code for a keysym, for the keysyms `keycode` has.
pub fn codeFor(sym: u32) ?u32 {
    return switch (sym) {
        keysym.tab => keycode.tab,
        keysym.shift_l => keycode.left_shift,
        else => null,
    };
}

const encoding_raw: i32 = 0;
const encoding_cursor: i32 = -239;
/// The QEMU extended key event: the client may send key codes as well as
/// keysyms. See `keyCode`.
const encoding_qemu_key: i32 = -258;

/// How the server packs a pixel: from the handshake, and kept, since this
/// client never asks for another.
pub const PixelFormat = struct {
    bpp: u8 = 32,
    big_endian: bool = false,
    max: [3]u16 = .{ 255, 255, 255 },
    shift: [3]u8 = .{ 16, 8, 0 },

    fn parse(b: *const [16]u8) PixelFormat {
        return .{
            .bpp = b[0],
            .big_endian = b[2] != 0,
            .max = .{
                std.mem.readInt(u16, b[4..6], .big),
                std.mem.readInt(u16, b[6..8], .big),
                std.mem.readInt(u16, b[8..10], .big),
            },
            .shift = .{ b[10], b[11], b[12] },
        };
    }

    fn rgb(self: PixelFormat, p: []const u8) [3]u8 {
        var v: u32 = 0;
        for (0..p.len) |i| {
            const byte: u32 = if (self.big_endian) p[i] else p[p.len - 1 - i];
            v = (v << 8) | byte;
        }
        var out: [3]u8 = undefined;
        for (0..3) |ch| {
            const m: u32 = self.max[ch];
            const c = (v >> @intCast(self.shift[ch])) & m;
            out[ch] = if (m == 255) @intCast(c) else if (m == 0) 0 else @intCast(c * 255 / m);
        }
        return out;
    }
};

/// A pointer image as the server sent it.
pub const Cursor = struct {
    hotspot_x: u16,
    hotspot_y: u16,
    width: u16,
    height: u16,
    /// Pixels the mask draws: a shape's outline, roughly, in one number.
    drawn: u32,
    /// Of the pixels and the mask, to tell one image from another.
    hash: u64,
};

pub const Client = struct {
    fd: c_int,
    width: u16 = 0,
    height: u16 = 0,
    /// Buttons held, as RFB's mask: bit 0 is the left button.
    mask: u8 = 0,
    x: u16 = 0,
    y: u16 = 0,
    /// Bits per pixel of the server's pixel format, which cursor images
    /// and the picture arrive in.
    bpp: u8 = 32,
    format: PixelFormat = .{},
    /// Where raw rectangles go while `readFrame` is reading one, as RGBA;
    /// otherwise they are read and dropped.
    frame: ?[]u8 = null,
    /// Pixels of `frame` written so far.
    covered: usize = 0,
    /// The cursor as the server last sent it, once `watchCursor` has asked.
    cursor: ?Cursor = null,
    /// Cursor images received.
    cursors: u32 = 0,
    /// Whether `watchCursor` asked for the cursor, so that announcing the
    /// encodings again keeps it.
    cursor_watched: bool = false,
    /// Whether the server confirmed the QEMU key event, which a client may
    /// send only once it has.
    key_codes: bool = false,

    /// Connects to `127.0.0.1:port` and logs in.
    pub fn open(port: u16, user: []const u8, password: []const u8) !Client {
        const fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return error.Connect;
        errdefer _ = close(fd);
        const sa: SockaddrIn = .{
            .port_be = std.mem.nativeToBig(u16, port),
            .addr_be = std.mem.nativeToBig(u32, 0x7f000001),
        };
        if (connect(fd, &sa, @sizeOf(SockaddrIn)) != 0) return error.Connect;
        // A server that never answers is a test that hangs; five seconds is
        // a server that is not going to.
        const timeout: extern struct { sec: i64, usec: i64 } = .{ .sec = 5, .usec = 0 };
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, @sizeOf(@TypeOf(timeout)));

        var c: Client = .{ .fd = fd };
        var version: [12]u8 = undefined;
        try c.recv(&version);
        if (!std.mem.startsWith(u8, &version, "RFB 003.")) return error.NotRfb;
        try c.send("RFB 003.008\n");

        var n: [1]u8 = undefined;
        try c.recv(&n);
        var types: [255]u8 = undefined;
        try c.recv(types[0..n[0]]);
        if (std.mem.indexOfScalar(u8, types[0..n[0]], 30) == null) return error.NoAppleDh;
        try c.send(&.{30});
        try c.appleDh(user, password);

        var result: [4]u8 = undefined;
        try c.recv(&result);
        if (std.mem.readInt(u32, &result, .big) != 0) return error.AuthFailed;

        // ClientInit, shared: other viewers may stay connected.
        try c.send(&.{1});
        var init: [24]u8 = undefined;
        try c.recv(&init);
        c.width = std.mem.readInt(u16, init[0..2], .big);
        c.height = std.mem.readInt(u16, init[2..4], .big);
        c.bpp = init[4];
        c.format = PixelFormat.parse(init[4..20]);
        var name_left = std.mem.readInt(u32, init[20..24], .big);
        var skip: [64]u8 = undefined;
        while (name_left > 0) {
            const k = @min(name_left, skip.len);
            try c.recv(skip[0..k]);
            name_left -= @intCast(k);
        }
        // The server confirms the QEMU key event with an empty rectangle of
        // that encoding, in the first update it sends -- so one is asked
        // for and read here, where nothing else is waiting on it. Left to
        // the first `pollCursor`, it was the update that call read, and the
        // cursor it was asking about came one update late.
        try c.setEncodings();
        try c.request(0, 0, 1, 1);
        try c.readUpdate();
        return c;
    }

    pub fn deinit(self: *Client) void {
        _ = close(self.fd);
        self.fd = -1;
    }

    fn appleDh(self: *Client, user: []const u8, password: []const u8) !void {
        var head: [4]u8 = undefined;
        try self.recv(&head);
        const g = std.mem.readInt(u16, head[0..2], .big);
        const len = std.mem.readInt(u16, head[2..4], .big);
        if (len == 0 or len > 512) return error.BadKey;

        var prime_buf: [512]u8 = undefined;
        var server_pub_buf: [512]u8 = undefined;
        const prime = prime_buf[0..len];
        const server_pub = server_pub_buf[0..len];
        try self.recv(prime);
        try self.recv(server_pub);

        const m = try Modulus.fromBytes(prime, .big);
        const Fe = Modulus.Fe;
        // A 256-bit secret exponent: the exchange's strength is the prime's,
        // and this is a test login on loopback.
        var secret: [32]u8 = undefined;
        try random(&secret);
        const ours = try m.powWithEncodedExponent(try Fe.fromPrimitive(u16, m, g), &secret, .big);
        const shared = try m.powWithEncodedExponent(try Fe.fromBytes(m, server_pub, .big), &secret, .big);

        var our_pub_buf: [512]u8 = undefined;
        var shared_buf: [512]u8 = undefined;
        try ours.toBytes(our_pub_buf[0..len], .big);
        try shared.toBytes(shared_buf[0..len], .big);

        var aes_key: [16]u8 = undefined;
        Md5.hash(shared_buf[0..len], &aes_key, .{});

        // User name in the first 64 bytes and password in the second, each
        // NUL-terminated, the rest random so the block says nothing about
        // their lengths.
        var creds: [128]u8 = undefined;
        try random(&creds);
        if (user.len > 63 or password.len > 63) return error.AuthFailed;
        @memcpy(creds[0..user.len], user);
        creds[user.len] = 0;
        @memcpy(creds[64..][0..password.len], password);
        creds[64 + password.len] = 0;

        const aes = Aes128.initEnc(aes_key);
        var sealed: [128]u8 = undefined;
        var i: usize = 0;
        while (i < 128) : (i += 16) aes.encrypt(sealed[i..][0..16], creds[i..][0..16]);
        try self.send(&sealed);
        try self.send(our_pub_buf[0..len]);
        @memset(&creds, 0);
    }

    /// Moves the pointer, buttons as they are.
    pub fn move(self: *Client, x: f32, y: f32) !void {
        self.x = @intFromFloat(std.math.clamp(@round(x), 0, 65535));
        self.y = @intFromFloat(std.math.clamp(@round(y), 0, 65535));
        try self.pointer();
    }

    /// The left button down or up, where the pointer is.
    pub fn button(self: *Client, down: bool) !void {
        self.mask = if (down) self.mask | 1 else self.mask & ~@as(u8, 1);
        try self.pointer();
    }

    fn pointer(self: *Client) !void {
        var msg: [6]u8 = .{ 5, self.mask, 0, 0, 0, 0 };
        std.mem.writeInt(u16, msg[2..4], self.x, .big);
        std.mem.writeInt(u16, msg[4..6], self.y, .big);
        try self.send(&msg);
    }

    /// A key by keysym, the standard RFB key event.
    ///
    /// **Shift cannot be sent this way to Weston.** Its VNC backend drops the
    /// Shift keysyms outright, citing RFC 6143 7.5.4, and presses Shift
    /// itself only for keysyms its table marks as shifted -- capitals and
    /// punctuation, not Tab. So Shift-Tab by keysym arrives as Tab. Use
    /// `keyCode` for anything that has to be held with Shift.
    pub fn key(self: *Client, sym: u32, down: bool) !void {
        var msg: [8]u8 = .{ 4, @intFromBool(down), 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u32, msg[4..8], sym, .big);
        try self.send(&msg);
    }

    /// A key by key code, as the QEMU extended key event (message 255,
    /// subtype 0). Weston passes it to the seat as a key with its modifier
    /// state updated, as a keyboard's would be, so a Shift sent this way is
    /// held. `code` is from `keycode`; `sym` is informational.
    pub fn keyCode(self: *Client, code: u32, sym: u32, down: bool) !void {
        if (!self.key_codes) return error.NoKeyCodes;
        var msg: [12]u8 = .{ 255, 0, 0, @intFromBool(down), 0, 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u32, msg[4..8], sym, .big);
        std.mem.writeInt(u32, msg[8..12], code, .big);
        try self.send(&msg);
    }

    /// Asks the server to send the pointer's image whenever it changes,
    /// instead of drawing it into a framebuffer: the cursor pseudo-encoding,
    /// with raw as the one real encoding there has to be.
    pub fn watchCursor(self: *Client) !void {
        self.cursor_watched = true;
        try self.setEncodings();
    }

    /// SetEncodings replaces the list, so it is always sent whole: raw, the
    /// QEMU key event (the client is to send one only once it has said it
    /// may), and the cursor if it was asked for.
    fn setEncodings(self: *Client) !void {
        var msg: [16]u8 = .{ 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        const list = [_]i32{ encoding_raw, encoding_qemu_key, encoding_cursor };
        const n: usize = if (self.cursor_watched) 3 else 2;
        std.mem.writeInt(u16, msg[2..4], @intCast(n), .big);
        for (list[0..n], 0..) |e, i| std.mem.writeInt(i32, msg[4 + i * 4 ..][0..4], e, .big);
        try self.send(msg[0 .. 4 + n * 4]);
    }

    /// The cursor the server shows now.
    ///
    /// The server sends a cursor only in a framebuffer update, and only when
    /// it changed since the last one it sent this client, so this asks for
    /// an update of one pixel and reads it; `cursor` keeps the last image
    /// received, which is the one showing if none came.
    pub fn pollCursor(self: *Client) !?Cursor {
        try self.request(0, 0, 1, 1);
        try self.readUpdate();
        return self.cursor;
    }

    /// The whole picture, as RGBA, the size the server said at the
    /// handshake. The caller owns it.
    pub fn readFrame(self: *Client, gpa: std.mem.Allocator) ![]u8 {
        const px = try gpa.alloc(u8, @as(usize, self.width) * self.height * 4);
        errdefer gpa.free(px);
        @memset(px, 0);
        self.frame = px;
        defer self.frame = null;
        self.covered = 0;
        try self.request(0, 0, self.width, self.height);
        // An update may carry only part of it -- or only a new cursor, owed
        // from before -- so updates are read until every pixel has come.
        const all = @as(usize, self.width) * self.height;
        var updates: u32 = 0;
        while (self.covered < all) : (updates += 1) {
            if (updates == 8) return error.Unexpected;
            if (updates > 0) try self.request(0, 0, self.width, self.height);
            try self.readUpdate();
        }
        return px;
    }

    /// A framebuffer update request, not incremental: the server sends the
    /// area whether or not it changed.
    fn request(self: *Client, x: u16, y: u16, w: u16, h: u16) !void {
        var req: [10]u8 = .{ 3, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u16, req[2..4], x, .big);
        std.mem.writeInt(u16, req[4..6], y, .big);
        std.mem.writeInt(u16, req[6..8], w, .big);
        std.mem.writeInt(u16, req[8..10], h, .big);
        try self.send(&req);
    }

    /// Reads server messages up to and including one framebuffer update.
    fn readUpdate(self: *Client) !void {
        while (true) {
            var kind: [1]u8 = undefined;
            try self.recv(&kind);
            switch (kind[0]) {
                0 => {
                    var head: [3]u8 = undefined;
                    try self.recv(&head);
                    const rects = std.mem.readInt(u16, head[1..3], .big);
                    for (0..rects) |_| try self.rect();
                    return;
                },
                2 => {}, // a bell
                3 => {
                    var head: [7]u8 = undefined;
                    try self.recv(&head);
                    try self.drain(std.mem.readInt(u32, head[3..7], .big), null, null);
                },
                else => return error.Unexpected,
            }
        }
    }

    fn rect(self: *Client) !void {
        var head: [12]u8 = undefined;
        try self.recv(&head);
        const x = std.mem.readInt(u16, head[0..2], .big);
        const y = std.mem.readInt(u16, head[2..4], .big);
        const w = std.mem.readInt(u16, head[4..6], .big);
        const h = std.mem.readInt(u16, head[6..8], .big);
        const enc = std.mem.readInt(i32, head[8..12], .big);
        const pixels = @as(u32, w) * h * (self.bpp / 8);
        switch (enc) {
            encoding_raw => if (self.frame) |f| try self.rawInto(f, x, y, w, h) else try self.drain(pixels, null, null),
            encoding_cursor => {
                // The hot spot travels as the rectangle's position; then the
                // pixels, then a bit mask of which of them are drawn.
                var hash = std.hash.Wyhash.init(0);
                var drawn: u32 = 0;
                try self.drain(pixels, &hash, null);
                try self.drain((@as(u32, w) + 7) / 8 * h, &hash, &drawn);
                self.cursor = .{ .hotspot_x = x, .hotspot_y = y, .width = w, .height = h, .drawn = drawn, .hash = hash.final() };
                self.cursors += 1;
            },
            // The server's yes to the QEMU key event: an empty rectangle.
            encoding_qemu_key => self.key_codes = true,
            else => return error.Unexpected,
        }
    }

    fn rawInto(self: *Client, f: []u8, x: u16, y: u16, w: u16, h: u16) !void {
        const bytes: usize = self.bpp / 8;
        var row: [4 * 4096]u8 = undefined;
        if (@as(usize, w) * bytes > row.len) return error.Unexpected;
        for (0..h) |dy| {
            const line = row[0 .. @as(usize, w) * bytes];
            try self.recv(line);
            const fy = @as(usize, y) + dy;
            if (fy >= self.height) continue;
            for (0..w) |dx| {
                const fx = @as(usize, x) + dx;
                if (fx >= self.width) continue;
                const rgb = self.format.rgb(line[dx * bytes ..][0..bytes]);
                const at = (fy * self.width + fx) * 4;
                if (f[at + 3] == 0) self.covered += 1;
                f[at..][0..4].* = .{ rgb[0], rgb[1], rgb[2], 255 };
            }
        }
    }

    /// Reads `n` bytes and keeps nothing of them but, if asked, a hash and a
    /// count of the bits set.
    fn drain(self: *Client, n: u32, hash: ?*std.hash.Wyhash, bits: ?*u32) !void {
        var buf: [4096]u8 = undefined;
        var left = n;
        while (left > 0) {
            const k = @min(left, buf.len);
            try self.recv(buf[0..k]);
            if (hash) |hh| hh.update(buf[0..k]);
            if (bits) |b| for (buf[0..k]) |byte| {
                b.* += @popCount(byte);
            };
            left -= k;
        }
    }

    /// A key pressed and let go.
    pub fn tap(self: *Client, sym: u32) !void {
        try self.key(sym, true);
        try self.key(sym, false);
    }

    fn send(self: *Client, bytes: []const u8) !void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = write(self.fd, bytes[done..].ptr, bytes.len - done);
            if (n <= 0) return error.Closed;
            done += @intCast(n);
        }
    }

    fn recv(self: *Client, buf: []u8) !void {
        var done: usize = 0;
        while (done < buf.len) {
            const n = read(self.fd, buf[done..].ptr, buf.len - done);
            if (n <= 0) return error.Closed;
            done += @intCast(n);
        }
    }
};

fn random(buf: []u8) !void {
    if (getrandom(buf.ptr, buf.len, 0) != @as(isize, @intCast(buf.len))) return error.Random;
}

/// An environment variable, or null.
pub fn env(name: [*:0]const u8) ?[]const u8 {
    const v = getenv(name) orelse return null;
    return std.mem.span(v);
}

/// The contents of a small file, such as the password the compositor's user
/// logs in with, without a trailing newline.
pub fn readSmall(path: []const u8, buf: []u8) ![]const u8 {
    var z: [256:0]u8 = undefined;
    if (path.len > 255) return error.NameTooLong;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    const fd = open(&z, 0);
    if (fd < 0) return error.Open;
    defer _ = close(fd);
    var done: usize = 0;
    while (done < buf.len) {
        const n = read(fd, buf[done..].ptr, buf.len - done);
        if (n < 0) return error.Read;
        if (n == 0) break;
        done += @intCast(n);
    }
    return std.mem.trimEnd(u8, buf[0..done], "\n");
}
