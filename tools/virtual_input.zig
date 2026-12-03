//! A pointer and a keyboard for a compositor that has no input devices,
//! through wlroots' `zwlr_virtual_pointer_v1` and `zwp_virtual_keyboard_v1`.
//!
//! A headless sway's seat has no capabilities at all, so a window there never
//! gets a `wl_pointer` or a `wl_keyboard` and nothing about input can be
//! tested through the compositor. Creating the two devices gives the seat
//! both: the window is sent the capabilities, makes its objects, and from
//! then on is entered, moved over, clicked, scrolled and typed into by whatever this
//! sends -- delivered by the compositor, as a mouse's and a keyboard's events
//! would be.
//!
//! Neither protocol is in wayland-protocols; both XML files are in
//! `tools/protocols/` (MIT, from wlr-protocols and wlroots).
//!
//! Unlike VNC, the client stamps the events: the times given here are the
//! times the window is sent, so a script can say "100 ms later" without
//! waiting 100 ms. And unlike Weston's VNC backend, nothing is dropped: Shift
//! is a key and a modifier state like any other.
//!
//! A connection of its own, like `screencopy.zig`. Kept open for as long as
//! the devices are wanted: closing it removes them, and with them the seat's
//! capabilities.

const std = @import("std");
const c = @import("vk");

pub const Error = error{
    NoWaylandDisplay,
    /// No virtual pointer or keyboard manager (Weston has neither), or no seat.
    Unsupported,
    NoKeymap,
    SharedMemory,
};

/// evdev numbers, from `linux/input-event-codes.h`.
pub const key = struct {
    pub const tab: u32 = 15;
    pub const x: u32 = 45;
    pub const space: u32 = 57;
    pub const left_shift: u32 = 42;
    pub const up: u32 = 103;
    pub const down: u32 = 108;
};
const btn_left: u32 = 0x110;

/// `wl_pointer.axis`'s numbers.
pub const Axis = enum(u32) { vertical = 0, horizontal = 1 };

/// A wl_fixed_t: 24.8, to the nearest 256th.
fn fixed(v: f32) i32 {
    return @intFromFloat(@round(v * 256));
}

pub const Options = struct {
    keyboard: bool = false,
};

pub const VirtualInput = struct {
    display: *c.struct_wl_display,
    registry: ?*c.struct_wl_registry = null,
    seat: ?*c.struct_wl_seat = null,
    pointer_manager: ?*c.struct_zwlr_virtual_pointer_manager_v1 = null,
    keyboard_manager: ?*c.struct_zwp_virtual_keyboard_manager_v1 = null,
    pointer: ?*c.struct_zwlr_virtual_pointer_v1 = null,
    keyboard: ?*c.struct_zwp_virtual_keyboard_v1 = null,
    /// The modifier mask Shift is in the keymap sent, which the keyboard
    /// protocol makes the client say along with every change.
    shift_mask: u32 = 0,
    /// Milliseconds on a clock of the caller's: the protocols take a time
    /// and pass it on to the window as the event's.
    ms: u32 = 0,

    /// Heap-allocated because the registry listener keeps its address.
    pub fn open(gpa: std.mem.Allocator, opts: Options) !*VirtualInput {
        const display = c.wl_display_connect(null) orelse return Error.NoWaylandDisplay;
        errdefer c.wl_display_disconnect(display);
        const self = try gpa.create(VirtualInput);
        errdefer gpa.destroy(self);
        self.* = .{ .display = display };
        self.registry = c.wl_display_get_registry(display);
        _ = c.wl_registry_add_listener(self.registry, &registry_listener, self);
        _ = c.wl_display_roundtrip(display);
        const seat = self.seat orelse return Error.Unsupported;
        const pm = self.pointer_manager orelse return Error.Unsupported;
        self.pointer = c.zwlr_virtual_pointer_manager_v1_create_virtual_pointer(pm, seat);
        if (opts.keyboard) {
            const km = self.keyboard_manager orelse return Error.Unsupported;
            self.keyboard = c.zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(km, seat);
            try self.sendKeymap();
        }
        // The devices exist, and the seat's new capabilities have gone out to
        // every client, once the compositor has answered.
        _ = c.wl_display_roundtrip(display);
        return self;
    }

    pub fn close(self: *VirtualInput, gpa: std.mem.Allocator) void {
        if (self.keyboard) |k| c.zwp_virtual_keyboard_v1_destroy(k);
        if (self.pointer) |p| c.zwlr_virtual_pointer_v1_destroy(p);
        if (self.keyboard_manager) |m| c.zwp_virtual_keyboard_manager_v1_destroy(m);
        if (self.pointer_manager) |m| c.zwlr_virtual_pointer_manager_v1_destroy(m);
        if (self.seat) |s| c.wl_seat_destroy(s);
        if (self.registry) |r| c.wl_registry_destroy(r);
        c.wl_display_disconnect(self.display);
        gpa.destroy(self);
    }

    /// A keyboard has to say what its keys are before it sends one: a US
    /// layout, compiled by xkbcommon and handed over as the text of the
    /// keymap in shared memory, which is also what the window will be sent.
    fn sendKeymap(self: *VirtualInput) !void {
        const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return Error.NoKeymap;
        defer c.xkb_context_unref(ctx);
        const names: c.struct_xkb_rule_names = .{ .layout = "us" };
        const km = c.xkb_keymap_new_from_names(ctx, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return Error.NoKeymap;
        defer c.xkb_keymap_unref(km);
        const idx = c.xkb_keymap_mod_get_index(km, c.XKB_MOD_NAME_SHIFT);
        if (idx == c.XKB_MOD_INVALID) return Error.NoKeymap;
        self.shift_mask = @as(u32, 1) << @intCast(idx);

        const text = c.xkb_keymap_get_as_string(km, c.XKB_KEYMAP_FORMAT_TEXT_V1) orelse return Error.NoKeymap;
        defer std.c.free(text);
        // With its NUL, as `wl_keyboard.keymap` sizes it.
        const bytes = std.mem.span(text);
        const size = bytes.len + 1;
        const fd = std.c.memfd_create("zuk-keymap", 0);
        if (fd < 0) return Error.SharedMemory;
        defer _ = std.c.close(fd);
        if (std.c.ftruncate(fd, @intCast(size)) != 0) return Error.SharedMemory;
        const mapped = std.c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (mapped == std.c.MAP_FAILED) return Error.SharedMemory;
        defer _ = std.c.munmap(@alignCast(mapped), size);
        const dst: [*]u8 = @ptrCast(mapped);
        @memcpy(dst[0..bytes.len], bytes);
        dst[bytes.len] = 0;
        c.zwp_virtual_keyboard_v1_keymap(self.keyboard, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, @intCast(size));
    }

    /// To (`x`, `y`) of a `w` x `h` space mapped onto the output layout --
    /// surface units of a window that fills the only output, here, whatever
    /// the output's scale. Sent in hundredths, so a point need not be whole.
    pub fn moveTo(self: *VirtualInput, x: f32, y: f32, w: u32, h: u32) void {
        const p = self.pointer orelse return;
        const fx: u32 = @intFromFloat(@round(@max(0, x) * 100));
        const fy: u32 = @intFromFloat(@round(@max(0, y) * 100));
        c.zwlr_virtual_pointer_v1_motion_absolute(p, self.ms, fx, fy, w * 100, h * 100);
        c.zwlr_virtual_pointer_v1_frame(p);
        _ = c.wl_display_roundtrip(self.display);
    }

    /// The left button, at `ms`, which is the time the window is given.
    pub fn button(self: *VirtualInput, down: bool, ms: u32) void {
        const p = self.pointer orelse return;
        self.ms = ms;
        c.zwlr_virtual_pointer_v1_button(p, ms, btn_left, if (down) c.WL_POINTER_BUTTON_STATE_PRESSED else c.WL_POINTER_BUTTON_STATE_RELEASED);
        c.zwlr_virtual_pointer_v1_frame(p);
        _ = c.wl_display_roundtrip(self.display);
    }

    /// `notches` turns of a wheel, `step` surface units each, a frame per
    /// notch as a mouse sends them; negative is up, or left. Sent with
    /// `axis_discrete`, so the compositor passes on the notch as well as the
    /// distance -- which is the pair a window must not count twice.
    pub fn wheel(self: *VirtualInput, axis: Axis, notches: i32, step: f32) void {
        const p = self.pointer orelse return;
        const dir: i32 = if (notches < 0) -1 else 1;
        var n = @abs(notches);
        while (n > 0) : (n -= 1) {
            self.ms += 1;
            c.zwlr_virtual_pointer_v1_axis_source(p, c.WL_POINTER_AXIS_SOURCE_WHEEL);
            c.zwlr_virtual_pointer_v1_axis_discrete(p, self.ms, @backingInt(axis), fixed(step * @as(f32, @floatFromInt(dir))), dir);
            c.zwlr_virtual_pointer_v1_frame(p);
        }
        _ = c.wl_display_roundtrip(self.display);
    }

    /// Two fingers on a touchpad: `distances` in surface units, a frame each
    /// `every_ms` apart, then the fingers lifted `rest_ms` after the last.
    /// No notches: a touchpad has none. The times are the ones the window is
    /// given, so they are what a fling's velocity is worked out from.
    pub fn swipe(self: *VirtualInput, axis: Axis, distances: []const f32, every_ms: u32, rest_ms: u32) void {
        const p = self.pointer orelse return;
        for (distances, 0..) |d, i| {
            self.ms += if (i == 0) 1 else every_ms;
            c.zwlr_virtual_pointer_v1_axis_source(p, c.WL_POINTER_AXIS_SOURCE_FINGER);
            c.zwlr_virtual_pointer_v1_axis(p, self.ms, @backingInt(axis), fixed(d));
            c.zwlr_virtual_pointer_v1_frame(p);
        }
        self.ms += rest_ms;
        c.zwlr_virtual_pointer_v1_axis_source(p, c.WL_POINTER_AXIS_SOURCE_FINGER);
        c.zwlr_virtual_pointer_v1_axis_stop(p, self.ms, @backingInt(axis));
        c.zwlr_virtual_pointer_v1_frame(p);
        _ = c.wl_display_roundtrip(self.display);
    }

    /// A key pressed and let go, with Shift held around it if asked. The
    /// keyboard protocol does not work modifiers out from keys: the client
    /// sends the state, as a keyboard driver would, after the key that
    /// changed it.
    pub fn tap(self: *VirtualInput, code: u32, shift: bool) void {
        const k = self.keyboard orelse return;
        const pressed = c.WL_KEYBOARD_KEY_STATE_PRESSED;
        const released = c.WL_KEYBOARD_KEY_STATE_RELEASED;
        self.ms += 1;
        if (shift) {
            c.zwp_virtual_keyboard_v1_key(k, self.ms, key.left_shift, pressed);
            c.zwp_virtual_keyboard_v1_modifiers(k, self.shift_mask, 0, 0, 0);
        }
        c.zwp_virtual_keyboard_v1_key(k, self.ms, code, pressed);
        c.zwp_virtual_keyboard_v1_key(k, self.ms + 1, code, released);
        if (shift) {
            c.zwp_virtual_keyboard_v1_key(k, self.ms + 1, key.left_shift, released);
            c.zwp_virtual_keyboard_v1_modifiers(k, 0, 0, 0, 0);
        }
        self.ms += 1;
        _ = c.wl_display_roundtrip(self.display);
    }
};

fn regGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface: [*c]const u8, _: u32) callconv(.c) void {
    const self: *VirtualInput = @ptrCast(@alignCast(data.?));
    const s = std.mem.span(iface);
    if (std.mem.eql(u8, s, "wl_seat")) {
        if (self.seat == null) self.seat = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_seat_interface, 1));
    } else if (std.mem.eql(u8, s, "zwlr_virtual_pointer_manager_v1")) {
        self.pointer_manager = @ptrCast(c.wl_registry_bind(reg, name, &c.zwlr_virtual_pointer_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, s, "zwp_virtual_keyboard_manager_v1")) {
        self.keyboard_manager = @ptrCast(c.wl_registry_bind(reg, name, &c.zwp_virtual_keyboard_manager_v1_interface, 1));
    }
}
fn regRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}
const registry_listener: c.struct_wl_registry_listener = .{ .global = regGlobal, .global_remove = regRemove };
