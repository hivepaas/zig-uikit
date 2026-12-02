//! Just enough of `org.gnome.Mutter.RemoteDesktop` to put keys into the
//! compositor, so that a script's keystrokes reach the window the way a
//! keyboard's do.
//!
//! Why this exists next to `tools/rfb.zig`, which already does the same job
//! through VNC: the VNC path needs Weston, kiosk-shell and a VNC login, which
//! is a test VM rather than a desktop. Mutter has an interface for it on the
//! session bus, and a GNOME session is a thing a developer already has. The
//! two are not interchangeable -- see "the pointer" below -- but for keys they
//! answer the same question, and they answer it about *different*
//! compositors, which is the better reason to have both.
//!
//! **The connection owns the session.** Mutter destroys a session when the
//! D-Bus connection that created it goes away, so this keeps a private
//! connection and `close` ends both. A one-shot `gdbus call` creates a session
//! that is already gone by the time anything can be sent to it, which is how
//! that was found.
//!
//! **The pointer is not here.** `NotifyPointerMotionAbsolute` takes a
//! ScreenCast stream, and `NotifyPointerMotionRelative` takes a delta from
//! wherever the pointer happens to be. Either way the caller has to know where
//! its window is on screen, and a Wayland client cannot know that: the surface
//! has no position. On the test VM kiosk-shell makes the window the output, so
//! layout units *are* output pixels; on a desktop the window is wherever the
//! shell put it. Making the window fullscreen would answer it, and that is
//! its own piece of work.
//!
//! Keys need no position at all. They go to whatever surface has keyboard
//! focus, which is why this is useful without solving the above.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("dbus");

pub const Error = error{
    NoSessionBus,
    CreateFailed,
    /// The reply to `CreateSession` was not an object path.
    BadSessionPath,
    StartFailed,
    NotifyFailed,
    OutOfMemory,
};

const service = "org.gnome.Mutter.RemoteDesktop";
const path_root = "/org/gnome/Mutter/RemoteDesktop";
const iface_root = "org.gnome.Mutter.RemoteDesktop";
const iface_session = "org.gnome.Mutter.RemoteDesktop.Session";

/// `DBusError` has C bitfields, which translate-c renders opaque; the layout
/// is redeclared here for the same reason and in the same shape as
/// `src/platform/atspi.zig` does it. Kept a copy rather than exported from
/// there because that module is the library's accessibility bridge and this is
/// a test tool: a tool reaching into the library's private shims is a
/// dependency the library would then have to keep.
const DBusError = extern struct {
    name: ?[*:0]const u8 = null,
    message: ?[*:0]const u8 = null,
    bits: c_uint = 0,
    _pad: c_uint = 0,
    padding1: ?*anyopaque = null,

    fn ptr(self: *DBusError) *c.DBusError {
        return @ptrCast(self);
    }

    fn msg(self: *const DBusError) []const u8 {
        return if (self.message) |m| std.mem.span(m) else "unknown";
    }
};

comptime {
    std.debug.assert(@sizeOf(DBusError) == 32);
    std.debug.assert(@offsetOf(DBusError, "message") == 8);
}

pub const Session = struct {
    gpa: Allocator,
    conn: *c.DBusConnection,
    /// The session object mutter made for this connection.
    path: [:0]u8,
    /// Keys sent, pressed and released counted separately, so that a run can
    /// say how much went through the compositor.
    keys_sent: u32 = 0,

    /// Creates a session and starts it. The caller holds it open; `close`
    /// stops it.
    pub fn open(gpa: Allocator) Error!Session {
        var err: DBusError = .{};
        c.dbus_error_init(err.ptr());
        // Private, not shared: the session dies with the connection, so the
        // connection must not be one that something else can close, and
        // closing this one is how the session is ended for certain.
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SESSION, err.ptr()) orelse {
            std.debug.print("no session bus: {s}\n", .{err.msg()});
            return Error.NoSessionBus;
        };
        // A private connection whose peer goes away would otherwise take the
        // process down with it, inside libdbus, with no chance to report.
        c.dbus_connection_set_exit_on_disconnect(conn, 0);

        const path = createSession(gpa, conn, &err) catch |e| {
            c.dbus_connection_close(conn);
            c.dbus_connection_unref(conn);
            return e;
        };

        var self: Session = .{ .gpa = gpa, .conn = conn, .path = path };
        self.call(iface_session, "Start", null) catch {
            self.close();
            return Error.StartFailed;
        };
        return self;
    }

    fn createSession(gpa: Allocator, conn: *c.DBusConnection, err: *DBusError) Error![:0]u8 {
        const msg = c.dbus_message_new_method_call(service, path_root, iface_root, "CreateSession") orelse
            return Error.OutOfMemory;
        defer c.dbus_message_unref(msg);
        const reply = c.dbus_connection_send_with_reply_and_block(conn, msg, 3000, err.ptr()) orelse {
            std.debug.print("CreateSession: {s}\n", .{err.msg()});
            return Error.CreateFailed;
        };
        defer c.dbus_message_unref(reply);
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &it) == 0) return Error.BadSessionPath;
        if (c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_OBJECT_PATH) return Error.BadSessionPath;
        var p: [*:0]const u8 = undefined;
        c.dbus_message_iter_get_basic(&it, @ptrCast(&p));
        return gpa.dupeSentinel(u8, std.mem.span(p), 0) catch Error.OutOfMemory;
    }

    /// Stops the session and closes the connection that owns it. Safe to call
    /// after a failed `Start`.
    pub fn close(self: *Session) void {
        self.call(iface_session, "Stop", null) catch {};
        c.dbus_connection_close(self.conn);
        c.dbus_connection_unref(self.conn);
        self.gpa.free(self.path);
    }

    /// A key by X keysym: `NotifyKeyboardKeysym`.
    ///
    /// Mutter takes the keysym and presses the key its layout maps it to, with
    /// the modifier state that implies. Weston's VNC backend does not -- it
    /// drops the Shift keysyms outright (see `tools/rfb.zig`), which is why
    /// that path had to move to key codes. Whether this one holds Shift is the
    /// thing `--mutter` measures rather than assumes.
    pub fn keysym(self: *Session, sym: u32, down: bool) Error!void {
        var a: Args = .{ .u32s = .{sym}, .bools = .{down} };
        try self.call(iface_session, "NotifyKeyboardKeysym", &a);
        self.keys_sent += 1;
    }

    /// One `u32` then one boolean, which is every call this tool makes.
    const Args = struct {
        u32s: [1]u32,
        bools: [1]bool,
    };

    fn call(self: *Session, iface: [*:0]const u8, method: [*:0]const u8, args: ?*Args) Error!void {
        var err: DBusError = .{};
        c.dbus_error_init(err.ptr());
        const msg = c.dbus_message_new_method_call(service, self.path.ptr, iface, method) orelse
            return Error.OutOfMemory;
        defer c.dbus_message_unref(msg);
        if (args) |a| {
            var it: c.DBusMessageIter = undefined;
            c.dbus_message_iter_init_append(msg, &it);
            var u = a.u32s[0];
            _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_UINT32, @ptrCast(&u));
            // `dbus_bool_t` is four bytes, not Zig's one-byte bool: appending
            // a `bool` would have libdbus read three bytes of whatever is next.
            var b: c.dbus_bool_t = @intFromBool(a.bools[0]);
            _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_BOOLEAN, @ptrCast(&b));
        }
        const reply = c.dbus_connection_send_with_reply_and_block(self.conn, msg, 3000, err.ptr()) orelse {
            std.debug.print("{s}: {s}\n", .{ method, err.msg() });
            return Error.NotifyFailed;
        };
        c.dbus_message_unref(reply);
    }
};
