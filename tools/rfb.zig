//! Just enough of an RFB (VNC) client to send a compositor input: the
//! handshake, Apple Diffie-Hellman authentication, and pointer and key
//! events. No framebuffer: nothing here ever asks for a picture.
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

const AF_INET = 2;
const SOCK_STREAM = 1;

const SockaddrIn = extern struct {
    family: u16 = AF_INET,
    port_be: u16,
    addr_be: u32,
    zero: [8]u8 = @splat(0),
};

pub const Error = error{
    Connect,
    Closed,
    NotRfb,
    NoAppleDh,
    BadKey,
    AuthFailed,
    Random,
};

/// X keysyms for the keys a test presses.
pub const keysym = struct {
    pub const tab: u32 = 0xff09;
    pub const shift_l: u32 = 0xffe1;
    pub const escape: u32 = 0xff1b;
};

pub const Client = struct {
    fd: c_int,
    width: u16 = 0,
    height: u16 = 0,
    /// Buttons held, as RFB's mask: bit 0 is the left button.
    mask: u8 = 0,
    x: u16 = 0,
    y: u16 = 0,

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
        var name_left = std.mem.readInt(u32, init[20..24], .big);
        var skip: [64]u8 = undefined;
        while (name_left > 0) {
            const k = @min(name_left, skip.len);
            try c.recv(skip[0..k]);
            name_left -= @intCast(k);
        }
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

    pub fn key(self: *Client, sym: u32, down: bool) !void {
        var msg: [8]u8 = .{ 4, @intFromBool(down), 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u32, msg[4..8], sym, .big);
        try self.send(&msg);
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
