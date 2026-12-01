//! A pointer for a compositor that has no input devices, through wlroots'
//! `zwlr_virtual_pointer_v1`.
//!
//! A headless sway's seat has no capabilities at all, so a window there never
//! gets a `wl_pointer` and nothing about the pointer can be tested. Creating
//! a virtual pointer gives the seat one: the window is sent the capability,
//! makes its `wl_pointer`, and from then on is entered, moved over and left
//! by whatever this sends -- delivered by the compositor, as a mouse's
//! motion would be.
//!
//! A connection of its own, like `screencopy.zig`. Kept open for as long as
//! the pointer is wanted: closing it removes the device, and with it the
//! seat's pointer.

const std = @import("std");
const c = @import("vk");

pub const Error = error{
    NoWaylandDisplay,
    /// No `zwlr_virtual_pointer_manager_v1` (Weston has none) or no seat.
    Unsupported,
};

pub const VirtualPointer = struct {
    display: *c.struct_wl_display,
    registry: ?*c.struct_wl_registry = null,
    seat: ?*c.struct_wl_seat = null,
    manager: ?*c.struct_zwlr_virtual_pointer_manager_v1 = null,
    pointer: ?*c.struct_zwlr_virtual_pointer_v1 = null,
    /// Milliseconds on a clock of its own: the protocol asks for a time and
    /// does not say against what.
    ms: u32 = 0,

    /// Heap-allocated because the registry listener keeps its address.
    pub fn open(gpa: std.mem.Allocator) !*VirtualPointer {
        const display = c.wl_display_connect(null) orelse return Error.NoWaylandDisplay;
        errdefer c.wl_display_disconnect(display);
        const self = try gpa.create(VirtualPointer);
        errdefer gpa.destroy(self);
        self.* = .{ .display = display };
        self.registry = c.wl_display_get_registry(display);
        _ = c.wl_registry_add_listener(self.registry, &registry_listener, self);
        _ = c.wl_display_roundtrip(display);
        const m = self.manager orelse return Error.Unsupported;
        const seat = self.seat orelse return Error.Unsupported;
        self.pointer = c.zwlr_virtual_pointer_manager_v1_create_virtual_pointer(m, seat);
        // The device exists, and the seat's new capability has gone out to
        // every client, once the compositor has answered.
        _ = c.wl_display_roundtrip(display);
        return self;
    }

    pub fn close(self: *VirtualPointer, gpa: std.mem.Allocator) void {
        if (self.pointer) |p| c.zwlr_virtual_pointer_v1_destroy(p);
        if (self.manager) |m| c.zwlr_virtual_pointer_manager_v1_destroy(m);
        if (self.seat) |s| c.wl_seat_destroy(s);
        if (self.registry) |r| c.wl_registry_destroy(r);
        c.wl_display_disconnect(self.display);
        gpa.destroy(self);
    }

    /// To (`x`, `y`) of a `w` x `h` space mapped onto the output layout --
    /// surface units of a window that fills the only output, here. Sent in
    /// hundredths, so a point need not be whole.
    pub fn moveTo(self: *VirtualPointer, x: f32, y: f32, w: u32, h: u32) void {
        const p = self.pointer orelse return;
        self.ms += 16;
        const fx: u32 = @intFromFloat(@round(@max(0, x) * 100));
        const fy: u32 = @intFromFloat(@round(@max(0, y) * 100));
        c.zwlr_virtual_pointer_v1_motion_absolute(p, self.ms, fx, fy, w * 100, h * 100);
        c.zwlr_virtual_pointer_v1_frame(p);
        _ = c.wl_display_roundtrip(self.display);
    }
};

fn regGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface: [*c]const u8, _: u32) callconv(.c) void {
    const self: *VirtualPointer = @ptrCast(@alignCast(data.?));
    const s = std.mem.span(iface);
    if (std.mem.eql(u8, s, "wl_seat")) {
        if (self.seat == null) self.seat = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_seat_interface, 1));
    } else if (std.mem.eql(u8, s, "zwlr_virtual_pointer_manager_v1")) {
        self.manager = @ptrCast(c.wl_registry_bind(reg, name, &c.zwlr_virtual_pointer_manager_v1_interface, 1));
    }
}
fn regRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}
const registry_listener: c.struct_wl_registry_listener = .{ .global = regGlobal, .global_remove = regRemove };
