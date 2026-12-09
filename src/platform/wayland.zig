//! A Wayland window: `xdg_shell` surface, configure handling, the pointer, the
//! keyboard and the input method.
//!
//! Heap-allocated and returned by pointer, which is not a style choice. Every
//! Wayland listener is given a `void *` that it keeps for the life of the
//! object, so a `Window` returned by value would hand the compositor the
//! address of a temporary.
//!
//! There is no drawing here. The window owns the surface; `src/gpu/swapchain.zig`
//! wraps that surface in a `VkSurfaceKHR` and everything visible happens
//! through Vulkan.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("vk");
const ui = @import("zig-uikit");

pub const Error = error{
    NoWaylandDisplay,
    MissingGlobal,
    SurfaceFailed,
    /// `xkb_context_new` failed, which in practice means the system has no
    /// keymap data installed. Fatal rather than degraded: a window that cannot
    /// translate a scancode cannot be typed into, and finding that out at the
    /// first keystroke is worse than finding it out at start-up.
    NoKeymapSupport,
} || Allocator.Error;

/// A cursor image, as `set_cursor` described it to the compositor.
pub const CursorImage = struct {
    /// The theme's name for it: the first of `cursorNames` the theme has.
    name: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    hotspot_x: u32 = 0,
    hotspot_y: u32 = 0,
    /// The buffer scale it was attached at. Sizes and hot spot above are
    /// the image's own, in pixels.
    scale: u32 = 1,
};

pub const CursorError = enum {
    /// The compositor offers no `wl_shm`, so there is nowhere to put an image.
    no_shm,
    no_surface,
    no_theme,
    /// The theme has none of the names for this shape.
    not_in_theme,
};

/// The `wp_cursor_shape_v1` shape for a cursor: the CSS cursor names, which
/// are the names `cursorNames` tries first.
pub fn shapeOf(shape: ui.Cursor) u32 {
    return switch (shape) {
        .arrow => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT,
        .text => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT,
    };
}

/// The names a theme may know a shape by, most current first: the CSS name
/// that `wp_cursor_shape_v1` and freedesktop themes use, then the X11 core
/// font name that older themes have instead.
pub fn cursorNames(shape: ui.Cursor) []const [*:0]const u8 {
    return switch (shape) {
        .arrow => &.{ "default", "left_ptr" },
        .text => &.{ "text", "xterm" },
    };
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// A monitor, as far as scale goes: its integer scale, and whether the
/// window's surface is on it.
pub const Output = struct {
    proxy: ?*c.struct_wl_output,
    /// The registry's name for the global, which is how its removal is told.
    global: u32,
    scale: u32 = 1,
    /// `scale` events apply at `done`, like the rest of `wl_output`'s state.
    pending_scale: u32 = 1,
    entered: bool = false,
};

/// The buffer scale for a surface: the largest scale of the outputs it is
/// on, so that the sharpest of them gets every pixel it has and the others
/// scale down, which is what GTK does. Before the surface is on any -- its
/// first frame, before the compositor has said where it put it -- the
/// largest of them all, so that a single HiDPI monitor gets a sharp first
/// frame instead of a blurry one and a resize. No outputs at all is one.
pub fn bufferScale(outputs: []const Output) u32 {
    var on: u32 = 0;
    var any: u32 = 0;
    for (outputs) |o| {
        any = @max(any, o.scale);
        if (o.entered) on = @max(on, o.scale);
    }
    return if (on > 0) on else if (any > 0) any else 1;
}

/// Where a surface's scale came from. Each is a better answer than the one
/// before it, and a compositor that sends a later one is believed over the
/// earlier.
pub const ScaleSource = enum {
    /// The largest scale of the outputs the surface is on (`bufferScale`):
    /// the client's own reckoning, and all Weston 14 gives.
    outputs,
    /// `wl_surface.preferred_buffer_scale`, from version 6: the compositor's
    /// answer, still a whole number.
    preferred,
    /// `wp_fractional_scale_v1.preferred_scale`: the compositor's answer, in
    /// 120ths.
    fractional,
};

/// A scale, and how a buffer is drawn at it.
pub const SurfaceScale = struct {
    /// Pixels per surface unit, in 120ths. The protocol's own unit, so 1.5 is
    /// exactly 180 and a buffer's size is worked out in integers.
    n120: u32,
    /// What `wl_surface.set_buffer_scale` says: the scale itself when the
    /// buffer is scaled that way, and one when a viewport sizes it instead.
    buffer: u32,
    source: ScaleSource,
};

/// The scale to draw a surface at, from what the compositor has said so far:
/// `preferred` and `fractional` are zero until their events arrive.
///
/// With a viewport, the buffer is drawn at the scale and the viewport tells
/// the compositor its size in surface units, so any scale will do and the
/// buffer scale stays one. Without one, a buffer can only be scaled by a
/// whole number. Before the fractional answer arrives -- and sway sends it
/// only once the surface is on an output -- the whole-number answers are the
/// guess, drawn through the viewport all the same.
pub fn surfaceScale(outputs: []const Output, preferred: u32, fractional: u32, viewport: bool) SurfaceScale {
    if (viewport and fractional > 0) return .{ .n120 = fractional, .buffer = 1, .source = .fractional };
    const whole = if (preferred > 0) preferred else bufferScale(outputs);
    return .{
        .n120 = whole * 120,
        .buffer = if (viewport) 1 else whole,
        .source = if (preferred > 0) .preferred else .outputs,
    };
}

/// How many pixels `units` surface units are at a scale of `n120` 120ths:
/// rounded half away from zero, which is how fractional-scale-v1 says a
/// toplevel's buffer is sized. At a whole-number scale it is exact.
pub fn pixelsAt(units: u32, n120: u32) u32 {
    return @intCast((@as(u64, units) * n120 + 60) / 120);
}

/// What a window is opened with.
pub const Options = struct {
    /// Whether to take a scale that is not a whole number when the
    /// compositor offers one. Off, a 1.5 display gets a buffer drawn at 2 and
    /// scaled down by the compositor -- what every client did before the
    /// protocol, and the way to see the difference.
    fractional_scale: bool = true,
    /// Whether to name the pointer's shape and let the compositor draw it,
    /// when it offers `wp_cursor_shape_v1`. Off, the window reads the theme
    /// itself and attaches the image, as on a compositor without it.
    cursor_shape: bool = true,
    /// Whether to wait for the compositor's fractional scale before
    /// returning, by mapping the window with nothing in it. See `settleScale`.
    settle_scale: bool = true,
};

/// What `openWith` waited for before it returned. See `settleScale`.
pub const Settled = enum {
    /// Nothing to wait for: no fractional scale on offer, or not asked to.
    not_needed,
    /// The compositor sent the fractional scale.
    fractional,
    /// The compositor showed the empty window and sent no fractional scale.
    frame,
    /// Neither arrived in time; the window opened at the guess.
    timeout,
};

pub const Window = struct {
    gpa: Allocator,

    display: *c.struct_wl_display,
    registry: ?*c.struct_wl_registry = null,
    compositor: ?*c.struct_wl_compositor = null,
    wm_base: ?*c.struct_xdg_wm_base = null,
    seat: ?*c.struct_wl_seat = null,
    pointer: ?*c.struct_wl_pointer = null,
    keyboard: ?*c.struct_wl_keyboard = null,

    // --- the keyboard ---
    //
    // The compositor sends evdev scancodes and a keymap, and nothing else.
    // Everything from scancode to text happens in this process, through xkb:
    // which character a key produces, whether Shift was held, and -- because
    // the protocol does not repeat keys for you -- when a held key should
    // produce another one.
    xkb_ctx: ?*c.struct_xkb_context = null,
    xkb_keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,

    /// Keystrokes waiting to be drained, oldest first.
    ///
    /// A queue and not a "last key pressed" field, because a frame can contain
    /// several keystrokes and a text field that keeps only the newest loses
    /// characters at exactly the moment someone is typing fast enough to care.
    keys: ui.KeyQueue = .{},
    /// Whether this surface has keyboard focus. A window without it must draw
    /// no caret, and must not repeat a key.
    focused: bool = false,

    /// What `repeat_info` asked for: keys per second, and the delay in
    /// milliseconds before repeating starts. Defaults match what compositors
    /// send when they send anything at all, because the event is optional and
    /// a keyboard that does not repeat feels broken.
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,
    /// The scancode being held, or zero. Only one: a second key going down
    /// takes over, which is what every other toolkit does and what typing
    /// `aaa` then holding `b` feels like.
    repeat_code: u32 = 0,
    repeat_event: ui.KeyEvent = .{},
    repeat_at_ns: u64 = 0,

    /// The name of the active layout, for reporting. Copied rather than
    /// borrowed: the keymap it belongs to is replaced whenever the layout
    /// changes.
    layout_buf: [64]u8 = @splat(0),
    layout_len: u8 = 0,

    // --- the input method ---
    //
    // `zwp_text_input_v3` is double-buffered in both directions. Requests do
    // nothing until `commit`; events do nothing until `done`. Everything
    // below with `pend_` in its name is state the compositor has sent that
    // must not be applied yet, and applying each event as it arrives is the
    // bug that produces flicker and doubled characters mid-composition.
    ti_manager: ?*c.struct_zwp_text_input_manager_v3 = null,
    text_input: ?*c.struct_zwp_text_input_v3 = null,

    /// The document that has text-input focus.
    ///
    /// A pointer and not a queue of events, unlike the keyboard, because this
    /// is what the protocol itself models: `zwp_text_input_v3` is per-seat and
    /// refers to whichever field is focused. It also puts the resync rule
    /// below somewhere it cannot be got wrong once per application.
    ime_doc: ?*ui.Document = null,
    /// Whether the compositor has given this surface text-input focus.
    ti_entered: bool = false,
    ime_enabled: bool = false,

    /// Commits issued so far. `done` carries the one the compositor saw, and a
    /// mismatch means a commit of ours is still in flight.
    ime_serial: u32 = 0,
    stale_dones: u32 = 0,

    pending: Pending = .{},

    /// Resyncs this window decided to send. Counted because the decision is
    /// the protocol trap: too many is an infinite loop, too few is an input
    /// method working from a document that no longer exists.
    ime_resyncs: u32 = 0,
    /// How many times this surface was given text-input focus. Zero at exit
    /// means the input method never saw the field at all, which looks exactly
    /// like a broken implementation and is usually a window that was never
    /// focused.
    ime_enters: u32 = 0,

    /// One counter per event the input method sends, in the same shape spike B
    /// printed on exit. They are how a session that produced nothing is told
    /// apart from one the protocol never reached: `done` arriving at all means
    /// the requests went out and the compositor answered, and a preedit count
    /// of zero after typing means the input method is not engaged.
    ime_events: Counters = .{},

    /// Set when a `done` changed the document or the preedit; the application
    /// clears it with `takeImeDirty`.
    ime_dirty: bool = false,
    /// The first failure applying a `done`. A libwayland callback has nowhere
    /// to return an error to, so it is kept here instead of swallowed.
    ime_error: ?anyerror = null,

    /// The caret, in **surface** coordinates.
    ///
    /// Surface and not screen, which is worth saying because the other three
    /// protocols this toolkit has to answer want screen coordinates and this
    /// one does not. `set_cursor_rectangle` is surface-local, so placing a
    /// candidate window correctly needs the text layout and nothing from the
    /// compositor about where the window is.
    ime_caret: ui.Rect = .{},
    /// A NUL-terminated copy of the surrounding text, because the protocol
    /// takes a C string and the document is a slice.
    surround_z: std.ArrayList(u8) = .empty,

    surface: ?*c.struct_wl_surface = null,
    xdg_surface: ?*c.struct_xdg_surface = null,
    toplevel: ?*c.struct_xdg_toplevel = null,

    width: u32,
    height: u32,
    /// What the compositor last asked for, applied when the matching
    /// `xdg_surface.configure` arrives. A toplevel configure on its own is not
    /// permission to resize; the surface configure that follows it is.
    pending_w: u32 = 0,
    pending_h: u32 = 0,

    configured: bool = false,
    closed: bool = false,
    /// Set when the size changed and cleared by the caller once it has acted.
    resized: bool = false,

    pointer_x: f32 = -1,
    pointer_y: f32 = -1,
    pointer_inside: bool = false,

    /// Left-button presses, drags and releases waiting to be drained, oldest
    /// first, each at the point it happened -- not wherever the pointer is
    /// by the time the frame reads it.
    buttons: ui.PointerQueue = .{},
    /// The compositor sends a press and a time and nothing else: which click
    /// of a run it is, is counted here.
    clicks: ui.pointer.Clicks = .{},
    /// Whether the left button is down, so that motion is a drag. While it
    /// is, the compositor keeps sending this surface the pointer even
    /// outside it (an implicit grab), so a drag that leaves the window
    /// still ends here.
    button_down: bool = false,
    /// Left-button and key events the compositor itself sent, as against the
    /// ones a test fed in: how a test that goes through the compositor shows
    /// that it did.
    /// `axes` are the scroll distances, `notches` the `axis_discrete` events
    /// sent alongside a wheel's (counted and not acted on: see `ptrAxis`),
    /// and `stops` a touchpad's fingers lifted.
    from_compositor: struct { buttons: u32 = 0, keys: u32 = 0, axes: u32 = 0, notches: u32 = 0, stops: u32 = 0 } = .{},

    // --- the cursor ---
    //
    // On Wayland the client draws its own pointer: an image in a buffer, on
    // a surface of its own, handed to the compositor with `set_cursor`. The
    // images come from the user's Xcursor theme, through libwayland-cursor,
    // which needs shared memory to put them in.
    shm: ?*c.struct_wl_shm = null,
    cursor_theme: ?*c.struct_wl_cursor_theme = null,
    cursor_surface: ?*c.struct_wl_surface = null,
    /// The serial of the pointer's last `enter`. `set_cursor` has to carry
    /// it: a compositor ignores a cursor from a client the pointer has left
    /// since.
    enter_serial: u32 = 0,
    /// The cursor the application wants over this window. See `setCursor`.
    cursor: ui.Cursor = .arrow,
    /// What is attached since the pointer last entered, or null for nothing
    /// yet: after an `enter` the pointer's image is undefined until the
    /// client sets one.
    cursor_shown: ?ui.Cursor = null,
    /// Times a cursor was attached: because the application changed its
    /// mind, or because the pointer came in.
    cursor_sets: u32 = 0,
    /// The image attached last, as the compositor was told it.
    cursor_image: CursorImage = .{},
    /// Why the last cursor could not be shown, if it could not.
    cursor_error: ?CursorError = null,
    /// `wp_cursor_shape_v1`: the compositor draws a named shape at the
    /// user's theme, size and scale, which the window then never reads.
    cursor_shape_manager: ?*c.struct_wp_cursor_shape_manager_v1 = null,
    cursor_shape_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
    /// Whether to use it when it is there. See `useCursorShape`.
    cursor_shape_enabled: bool = true,
    /// Whether what is showing was named rather than attached.
    cursor_by_shape: bool = false,

    // --- scale ---
    //
    // Three ways of being told, newest last (`ScaleSource`). Every compositor
    // supports the oldest: each `wl_output` says its scale, and the surface's
    // `enter` and `leave` say which outputs it is on. Weston 14 has only that.
    // sway also sends `preferred_buffer_scale` and the fractional scale.
    outputs: [8]Output = undefined,
    output_count: usize = 0,
    viewporter: ?*c.struct_wp_viewporter = null,
    fractional_manager: ?*c.struct_wp_fractional_scale_manager_v1 = null,
    /// Present when the window takes fractional scales: the buffer's size in
    /// surface units, told to the compositor whatever its size in pixels.
    viewport: ?*c.struct_wp_viewport = null,
    fractional: ?*c.struct_wp_fractional_scale_v1 = null,
    /// The last `preferred_buffer_scale`, or zero before one.
    preferred_scale: u32 = 0,
    /// The last fractional `preferred_scale`, in 120ths, or zero before one.
    fractional_scale: u32 = 0,
    /// Pixels per surface unit, which is what the buffer is drawn at.
    /// `width` and `height` stay in surface units, which are layout units,
    /// and so does the pointer. A change sets `resized`, because to the
    /// application it is one: a new pixel size for the same layout.
    scale: f32 = 1,
    /// The same, in 120ths, which is what pixel sizes are worked out from.
    scale_120: u32 = 120,
    /// What `wl_surface.set_buffer_scale` last said.
    buffer_scale: u32 = 1,
    scale_source: ScaleSource = .outputs,
    /// Times the scale changed after the window opened.
    scale_changes: u32 = 0,
    /// How `openWith` came by the scale it returned with, and how long that
    /// took.
    settled: Settled = .not_needed,
    settle_ns: u64 = 0,
    /// The empty first buffer `settleScale` maps the window with. Kept until
    /// close, because the compositor may read an attached buffer until it is
    /// replaced, and freeing it sooner is a protocol error waiting to happen.
    settle_buffer: ?*c.struct_wl_buffer = null,
    settle_frame_done: bool = false,

    /// Scroll accumulated since the application last took it, in surface
    /// units -- the same space pointer motion is in, which is what the
    /// protocol says and what makes a touchpad's smooth scrolling come out as
    /// a distance rather than as notches.
    ///
    /// Accumulated rather than delivered one event at a time because a
    /// compositor sends several axis events per frame and a scroll is a
    /// distance: adding them up loses nothing, where a queue would make the
    /// caller add them up itself.
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    /// A touchpad's scroll carried on after the fingers lift; `takeScroll`
    /// adds it in. See `ui.kinetic`.
    kinetic: ui.kinetic.Kinetic = .{},
    /// The source of the axis events in the current pointer frame, when the
    /// compositor said: `wl_pointer.axis_source` comes before them, at most
    /// once a frame.
    axis_source: ?u32 = null,

    pub fn open(gpa: Allocator, title: [*:0]const u8, w: u32, h: u32) Error!*Window {
        return openWith(gpa, title, w, h, .{});
    }

    pub fn openWith(gpa: Allocator, title: [*:0]const u8, w: u32, h: u32, opts: Options) Error!*Window {
        const display = c.wl_display_connect(null) orelse return Error.NoWaylandDisplay;
        const self = try gpa.create(Window);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .display = display, .width = w, .height = h, .cursor_shape_enabled = opts.cursor_shape };

        // Before the roundtrip, because the keymap arrives as a consequence of
        // binding the seat and the handler for it needs somewhere to compile
        // into.
        self.xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse
            return Error.NoKeymapSupport;

        self.registry = c.wl_display_get_registry(display);
        _ = c.wl_registry_add_listener(self.registry, &registry_listener, self);
        _ = c.wl_display_roundtrip(display);

        if (self.compositor == null or self.wm_base == null) return Error.MissingGlobal;
        // The outputs' scales are sent in answer to binding them, so they
        // arrive in a second roundtrip -- before the surface exists, so that
        // the scale it starts at is already the guess.
        _ = c.wl_display_roundtrip(display);

        // Both globals are known by now, which is why this is here and not in
        // the registry handler: a text input is created from the manager *and*
        // the seat, and the two arrive in whichever order the compositor
        // chooses to advertise them.
        if (self.ti_manager) |mgr| {
            if (self.seat) |seat| {
                self.text_input = c.zwp_text_input_manager_v3_get_text_input(mgr, seat);
                _ = c.zwp_text_input_v3_add_listener(self.text_input, &text_input_listener, self);
            }
        }

        self.surface = c.wl_compositor_create_surface(self.compositor) orelse return Error.SurfaceFailed;
        _ = c.wl_surface_add_listener(self.surface, &surface_listener, self);
        // Fractional scales need both: the scale from one, and the other to
        // say the buffer's size in surface units.
        if (opts.fractional_scale) if (self.viewporter) |vpr| if (self.fractional_manager) |fm| {
            self.viewport = c.wp_viewporter_get_viewport(vpr, self.surface);
            self.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(fm, self.surface);
            _ = c.wp_fractional_scale_v1_add_listener(self.fractional, &fractional_listener, self);
            c.wp_viewport_set_destination(self.viewport, @intCast(w), @intCast(h));
        };
        // The guess, with the first commit. The outputs' scales arrived
        // before there was a surface to set one on.
        const first = surfaceScale(self.outputs[0..self.output_count], 0, 0, self.viewport != null);
        self.scale_120 = first.n120;
        self.scale = @as(f32, @floatFromInt(first.n120)) / 120;
        self.buffer_scale = first.buffer;
        self.scale_source = first.source;
        if (first.buffer != 1) c.wl_surface_set_buffer_scale(self.surface, @intCast(first.buffer));
        self.xdg_surface = c.xdg_wm_base_get_xdg_surface(self.wm_base, self.surface) orelse
            return Error.SurfaceFailed;
        _ = c.xdg_surface_add_listener(self.xdg_surface, &xdg_surface_listener, self);
        self.toplevel = c.xdg_surface_get_toplevel(self.xdg_surface) orelse return Error.SurfaceFailed;
        _ = c.xdg_toplevel_add_listener(self.toplevel, &toplevel_listener, self);
        c.xdg_toplevel_set_title(self.toplevel, title);
        c.xdg_toplevel_set_app_id(self.toplevel, "dev.zig-uikit.demo");

        // A surface has to be committed with no buffer before the compositor
        // will send the first configure, and nothing may be drawn until it has.
        c.wl_surface_commit(self.surface);
        while (!self.configured) {
            if (c.wl_display_dispatch(display) < 0) return Error.SurfaceFailed;
        }
        // One more round trip so the keymap and the repeat rate have arrived.
        // They are sent as a consequence of binding the keyboard, not of the
        // surface being configured, so without this `layoutName` is empty
        // until the first frame and a key pressed in the first few
        // milliseconds would be dropped for want of a keymap.
        _ = c.wl_display_roundtrip(display);
        if (opts.settle_scale and self.fractional != null and self.fractional_scale == 0) self.settleScale();
        return self;
    }

    /// Maps the window with one transparent pixel, stretched over it by the
    /// viewport, and waits for the fractional scale.
    ///
    /// sway sends `preferred_scale` when the surface enters an output, and a
    /// surface enters an output only once it has a buffer -- so a window that
    /// drew its first frame at the scale it was told before then drew it at
    /// the outputs' whole-number guess, 2 on a 1.5 display, and threw away its
    /// fonts, its atlas and its tree when the real scale came a frame later.
    /// Mapped with nothing in it, it is told the scale before anything is
    /// drawn, and the application builds once, at the right scale.
    ///
    /// Waits for the scale, or for the compositor to have shown the empty
    /// window and sent nothing more (a compositor may offer the protocol and
    /// send the scale only when it differs), or for half a second (a surface
    /// on a workspace nobody is looking at gets no frame callback).
    fn settleScale(self: *Window) void {
        const t0 = nowNs();
        const shm = self.shm orelse return;
        const fd = std.c.memfd_create("zuk-settle", 0);
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        if (std.c.ftruncate(fd, 4) != 0) return;
        const mapped = std.c.mmap(null, 4, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (mapped == std.c.MAP_FAILED) return;
        // ARGB8888 zero: transparent, so nothing is seen for the frame it
        // is shown, whatever the window will be painted.
        @memset(@as([*]u8, @ptrCast(mapped))[0..4], 0);
        _ = std.c.munmap(@alignCast(mapped), 4);
        const pool = c.wl_shm_create_pool(shm, fd, 4) orelse return;
        defer c.wl_shm_pool_destroy(pool);
        self.settle_buffer = c.wl_shm_pool_create_buffer(pool, 0, 1, 1, 4, c.WL_SHM_FORMAT_ARGB8888);
        const buffer = self.settle_buffer orelse return;

        // One pixel is not a multiple of a buffer scale above one; the
        // viewport says the size, and the swapchain's buffers will too.
        c.wl_surface_set_buffer_scale(self.surface, 1);
        c.wl_surface_attach(self.surface, buffer, 0, 0);
        c.wl_surface_damage_buffer(self.surface, 0, 0, 1, 1);
        const cb = c.wl_surface_frame(self.surface);
        _ = c.wl_callback_add_listener(cb, &settle_frame_listener, self);
        c.wl_surface_commit(self.surface);

        var after_frame = false;
        while (true) {
            if (self.scale_source == .fractional) {
                self.settled = .fractional;
                break;
            }
            if (self.settle_frame_done) {
                // Whatever the frame's showing sent is in the queue behind
                // the callback, or will be by the end of one more round trip.
                if (after_frame) {
                    self.settled = .frame;
                    break;
                }
                _ = c.wl_display_roundtrip(self.display);
                after_frame = true;
                continue;
            }
            const left_ms: i64 = 500 - @as(i64, @intCast((nowNs() - t0) / std.time.ns_per_ms));
            if (left_ms <= 0) {
                self.settled = .timeout;
                break;
            }
            _ = c.wl_display_flush(self.display);
            var fds = [_]std.posix.pollfd{.{ .fd = c.wl_display_get_fd(self.display), .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, @intCast(left_ms)) catch 0;
            if (n > 0 and c.wl_display_dispatch(self.display) < 0) break;
        }
        if (!self.settle_frame_done) c.wl_callback_destroy(cb);
        // The scale it opens at is not a change, and nothing has been drawn
        // for a resize to redraw.
        self.scale_changes = 0;
        self.resized = false;
        self.settle_ns = nowNs() - t0;
    }

    pub fn close(self: *Window) void {
        if (self.toplevel) |t| c.xdg_toplevel_destroy(t);
        if (self.xdg_surface) |x| c.xdg_surface_destroy(x);
        if (self.fractional) |f| c.wp_fractional_scale_v1_destroy(f);
        if (self.viewport) |v| c.wp_viewport_destroy(v);
        if (self.surface) |s| c.wl_surface_destroy(s);
        if (self.fractional_manager) |m| c.wp_fractional_scale_manager_v1_destroy(m);
        if (self.viewporter) |v| c.wp_viewporter_destroy(v);
        if (self.cursor_surface) |s| c.wl_surface_destroy(s);
        if (self.cursor_theme) |t| c.wl_cursor_theme_destroy(t);
        if (self.settle_buffer) |b| c.wl_buffer_destroy(b);
        if (self.shm) |s| c.wl_shm_destroy(s);
        if (self.cursor_shape_device) |d| c.wp_cursor_shape_device_v1_destroy(d);
        if (self.cursor_shape_manager) |m| c.wp_cursor_shape_manager_v1_destroy(m);
        if (self.pointer) |p| c.wl_pointer_destroy(p);
        if (self.keyboard) |k| c.wl_keyboard_release(k);
        if (self.text_input) |t| c.zwp_text_input_v3_destroy(t);
        if (self.ti_manager) |m| c.zwp_text_input_manager_v3_destroy(m);
        self.pending.deinit(self.gpa);
        self.surround_z.deinit(self.gpa);
        if (self.xkb_state) |x| c.xkb_state_unref(x);
        if (self.xkb_keymap) |k| c.xkb_keymap_unref(k);
        if (self.xkb_ctx) |x| c.xkb_context_unref(x);
        for (self.outputs[0..self.output_count]) |o| if (o.proxy) |px| c.wl_output_destroy(px);
        if (self.seat) |s| c.wl_seat_destroy(s);
        if (self.wm_base) |b| c.xdg_wm_base_destroy(b);
        if (self.compositor) |cp| c.wl_compositor_destroy(cp);
        if (self.registry) |r| c.wl_registry_destroy(r);
        c.wl_display_disconnect(self.display);
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Processes whatever the compositor has sent, without blocking.
    ///
    /// `wl_display_dispatch` blocks when the socket is empty, so the socket is
    /// polled first with a zero timeout. Frame pacing is the swapchain's job --
    /// FIFO present blocks until vblank -- and doing it here as well would mean
    /// two things waiting on each other.
    pub fn pump(self: *Window) void {
        _ = c.wl_display_dispatch_pending(self.display);
        _ = c.wl_display_flush(self.display);
        var fds = [_]std.posix.pollfd{.{
            .fd = c.wl_display_get_fd(self.display),
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const n = std.posix.poll(&fds, 0) catch 0;
        if (n > 0) {
            if (c.wl_display_dispatch(self.display) < 0) self.closed = true;
        }
        self.pumpRepeat();
    }

    /// Synthesises the repeats of a held key.
    ///
    /// Wayland does not repeat keys. The compositor sends one press and one
    /// release and tells the client the rate it should repeat at, so a client
    /// that does not do this has a keyboard where holding Backspace deletes
    /// one character. Driven from `pump` rather than from a timer thread:
    /// there is already a loop running once per frame, and 60 Hz is finer
    /// granularity than the fastest repeat rate any compositor offers.
    fn pumpRepeat(self: *Window) void {
        if (self.repeat_code == 0 or self.repeat_rate <= 0) return;
        const interval: u64 = 1_000_000_000 / @as(u64, @intCast(self.repeat_rate));
        const now = nowNs();
        var emitted: u32 = 0;
        while (now >= self.repeat_at_ns) {
            self.keys.push(self.repeat_event);
            self.repeat_at_ns += interval;
            emitted += 1;
            // After a stall -- a slow frame, a swapchain recreation, the
            // process descheduled -- the accumulated deadline can be a long
            // way behind, and paying off the whole debt would insert a burst
            // of keystrokes nobody typed. Resync to now instead and say so
            // here, because the alternative looks like a dropped keystroke and
            // is actually a deliberate one.
            if (emitted >= 4) {
                self.repeat_at_ns = now + interval;
                break;
            }
        }
    }

    /// Stops a held key from repeating. Called on release and on focus loss;
    /// the second is the one that matters, because a key released while
    /// another window has focus sends this window no release event at all, and
    /// a repeat that is never cancelled types forever.
    fn stopRepeat(self: *Window) void {
        self.repeat_code = 0;
        self.repeat_at_ns = 0;
    }

    /// How far the pointer has scrolled since this was last asked, and clears
    /// it. Zero when nothing scrolled.
    ///
    /// Includes a touchpad's fling, which goes on after the fingers lift and
    /// is worked out here at the time of asking -- so asking once a frame is
    /// what moves it, and the caller has to keep drawing while `flinging`.
    pub fn takeScroll(self: *Window) ui.Point {
        defer {
            self.scroll_x = 0;
            self.scroll_y = 0;
        }
        const k = self.kinetic.step(nowNs());
        return .{ .x = self.scroll_x + k.x, .y = self.scroll_y + k.y };
    }

    /// Whether a fling is still going.
    pub fn flinging(self: *const Window) bool {
        return self.kinetic.active();
    }

    /// Ends a fling. For the caller whose scroll box has reached its end: a
    /// fling that moves nothing is still a reason to draw every frame.
    pub fn stopFling(self: *Window) void {
        self.kinetic.cancel();
    }

    /// The pointer arrived in the window at `x`, `y`, in surface units. What
    /// `wl_pointer.enter` calls, less the cursor work that needs the
    /// compositor's serial.
    ///
    /// A test that feeds motion without this one first is feeding a sequence
    /// no compositor sends, and the window believes the pointer is still
    /// outside: `pointer_inside` is the bit the hover highlight asks before
    /// it asks what is under the pointer.
    ///
    /// Measured, by taking this call back out and running both paths: a
    /// `--focus` whose hover step passes under sway, where the compositor's
    /// own pointer enters the surface, and fails under Weston, whose checks
    /// feed the window's queues directly -- `sway-1-focus 37 steps, 0 wrong`
    /// against `weston-1-focus ... 37 steps, 1 wrong`.
    pub fn feedPointerIn(self: *Window, x: f32, y: f32) void {
        self.pointer_inside = true;
        self.pointer_x = x;
        self.pointer_y = y;
    }

    /// The pointer moved to `x`, `y` in surface units: a drag, with the
    /// button down. What `wl_pointer.motion` calls, and what a test calls to
    /// move a pointer the compositor has not got.
    pub fn feedMotion(self: *Window, x: f32, y: f32) void {
        self.pointer_x = x;
        self.pointer_y = y;
        if (self.button_down) self.buttons.push(.{
            .kind = .dragged,
            .p = .{ .x = x, .y = y },
            .clicks = self.clicks.count,
        });
    }

    /// The left button went down or came up at the pointer, at `ms` on the
    /// compositor's clock. What `wl_pointer.button` calls for the left
    /// button, and a test for a press nobody made.
    pub fn feedButton(self: *Window, ms: u32, pressed: bool) void {
        const p: ui.Point = .{ .x = self.pointer_x, .y = self.pointer_y };
        if (pressed) {
            self.button_down = true;
            const shift = if (self.xkb_state) |st| readMods(st).shift else false;
            self.buttons.push(.{ .kind = .down, .p = p, .clicks = self.clicks.press(ms, p), .shift = shift });
        } else if (self.button_down) {
            self.button_down = false;
            self.buttons.push(.{ .kind = .up, .p = p, .clicks = self.clicks.count });
        }
    }

    /// The active keyboard layout's name, or an empty string before the keymap
    /// has arrived.
    // ------------------------------------------------------------ the cursor

    /// The cursor to show while the pointer is over this window.
    ///
    /// The application decides, because only it knows what is under the
    /// pointer (`ui.cursor.forPointer` has the text-field rule), and says so
    /// whenever its answer changes, as on a Mac. Unlike a Mac, nothing else
    /// changes it while the pointer stays: the image is the client's for as
    /// long as it has the pointer. What a client has to remember is the
    /// other end -- each `enter` starts with no image at all, so the window
    /// keeps the application's answer and attaches it again on the way in.
    pub fn setCursor(self: *Window, shape: ui.Cursor) void {
        self.cursor = shape;
        self.applyCursor();
    }

    /// Names the shape when the compositor can draw it (`wp_cursor_shape_v1`),
    /// and attaches the theme's image otherwise. Switchable while the window
    /// is up, which is how a test compares the two on one compositor; the
    /// two requests replace each other's cursor, so nothing has to be undone.
    pub fn useCursorShape(self: *Window, on: bool) void {
        self.cursor_shape_enabled = on;
        self.cursor_shown = null;
        self.applyCursor();
    }

    fn applyCursor(self: *Window) void {
        const ptr = self.pointer orelse return;
        if (!self.pointer_inside) return;
        if (self.cursor_shown == self.cursor) return;
        if (self.cursor_shape_enabled) if (self.cursor_shape_manager) |m| {
            // Made on first use rather than with the pointer: the seat's
            // pointer can arrive before the manager is bound, or later than
            // the window opened (a device plugged in).
            const dev = self.cursor_shape_device orelse blk: {
                const d = c.wp_cursor_shape_manager_v1_get_pointer(m, ptr) orelse break :blk null;
                self.cursor_shape_device = d;
                break :blk d;
            };
            if (dev) |d| {
                c.wp_cursor_shape_device_v1_set_shape(d, self.enter_serial, shapeOf(self.cursor));
                _ = c.wl_display_flush(self.display);
                self.cursor_shown = self.cursor;
                self.cursor_sets += 1;
                self.cursor_error = null;
                self.cursor_by_shape = true;
                // The name the compositor will look up; the image is its own.
                self.cursor_image = .{ .name = std.mem.span(cursorNames(self.cursor)[0]) };
                return;
            }
        };
        const found = self.themeCursor(self.cursor) orelse return;
        const img = found.image;
        const buf = c.wl_cursor_image_get_buffer(img) orelse return;
        const surf = self.cursor_surface orelse return;
        // The image was read at the window's scale, rounded up to a whole
        // number, and is attached at that: at 1.5 the compositor shrinks a
        // 2x image rather than enlarging a 1x one. A theme without an image
        // that size may hand back one whose sides do not divide by the
        // scale, which as a scaled buffer is a protocol error; that one goes
        // up unscaled, the size of its pixels.
        const cs = self.cursorScale();
        const fits = img.*.width % cs == 0 and img.*.height % cs == 0;
        const s: u32 = if (fits) cs else 1;
        c.wl_surface_set_buffer_scale(surf, @intCast(s));
        // The hot spot is in surface units, the image's in pixels.
        c.wl_pointer_set_cursor(ptr, self.enter_serial, surf, @intCast(img.*.hotspot_x / s), @intCast(img.*.hotspot_y / s));
        c.wl_surface_attach(surf, buf, 0, 0);
        c.wl_surface_damage_buffer(surf, 0, 0, @intCast(img.*.width), @intCast(img.*.height));
        c.wl_surface_commit(surf);
        _ = c.wl_display_flush(self.display);
        self.cursor_shown = self.cursor;
        self.cursor_sets += 1;
        self.cursor_error = null;
        self.cursor_by_shape = false;
        self.cursor_image = .{
            .name = found.name,
            .width = img.*.width,
            .height = img.*.height,
            .hotspot_x = img.*.hotspot_x,
            .hotspot_y = img.*.hotspot_y,
            .scale = s,
        };
    }

    /// The theme's first image for a shape, loading the theme the first time.
    ///
    /// `XCURSOR_THEME` and `XCURSOR_SIZE` are what libXcursor reads, what
    /// GTK falls back to without its settings and what a compositor sets for
    /// the clients it starts; without them, the theme called "default" at
    /// 24 pixels, which is Xcursor's own default.
    ///
    /// Asked every frame the answer differs from what is showing, so a theme
    /// that could not be loaded is not tried again: the compositor's own
    /// pointer stays up instead.
    fn themeCursor(self: *Window, shape: ui.Cursor) ?struct { image: *c.struct_wl_cursor_image, name: []const u8 } {
        if (self.cursor_error) |e| switch (e) {
            .no_shm, .no_surface, .no_theme => return null,
            .not_in_theme => {},
        };
        if (self.cursor_theme == null) {
            const shm = self.shm orelse {
                self.cursor_error = .no_shm;
                return null;
            };
            if (self.cursor_surface == null) self.cursor_surface = c.wl_compositor_create_surface(self.compositor) orelse {
                self.cursor_error = .no_surface;
                return null;
            };
            const size: c_int = blk: {
                const s = getenv("XCURSOR_SIZE") orelse break :blk 24;
                const n = std.fmt.parseInt(c_int, std.mem.span(s), 10) catch break :blk 24;
                break :blk if (n > 0 and n <= 256) n else 24;
            };
            // The size is in surface units, so the images are read at that
            // many pixels per unit.
            self.cursor_theme = c.wl_cursor_theme_load(getenv("XCURSOR_THEME"), size * @as(c_int, @intCast(self.cursorScale())), shm) orelse {
                self.cursor_error = .no_theme;
                return null;
            };
        }
        for (cursorNames(shape)) |name| {
            const cur = c.wl_cursor_theme_get_cursor(self.cursor_theme, name) orelse continue;
            if (cur.*.image_count == 0) continue;
            // The first frame: neither shape here is animated, and one that
            // is would be a timer this window does not have.
            return .{ .image = cur.*.images[0], .name = std.mem.span(name) };
        }
        self.cursor_error = .not_in_theme;
        return null;
    }

    /// The buffer's size, which is what the swapchain has to be.
    pub fn pixelWidth(self: *const Window) u32 {
        return pixelsAt(self.width, self.scale_120);
    }
    pub fn pixelHeight(self: *const Window) u32 {
        return pixelsAt(self.height, self.scale_120);
    }

    /// The scale cursor images are read and attached at: a buffer scale,
    /// so a whole number.
    fn cursorScale(self: *const Window) u32 {
        return (self.scale_120 + 119) / 120;
    }

    /// Takes up a new scale, if what the compositor has said comes to one.
    ///
    /// `set_buffer_scale` is double-buffered: it applies with the next
    /// commit, which is the next frame presented, and the application
    /// recreates its swapchain at the new pixel size before that because
    /// `resized` is set. Without a viewport, a buffer whose size is not a
    /// multiple of the scale is a protocol error, and `pixelWidth` is one by
    /// construction. With one, the viewport's destination is the surface's
    /// size whatever the buffer's.
    fn rescale(self: *Window) void {
        const want = surfaceScale(self.outputs[0..self.output_count], self.preferred_scale, self.fractional_scale, self.viewport != null);
        self.scale_source = want.source;
        if (want.buffer != self.buffer_scale) {
            self.buffer_scale = want.buffer;
            if (self.surface) |surf| c.wl_surface_set_buffer_scale(surf, @intCast(want.buffer));
        }
        if (want.n120 == self.scale_120) return;
        const old_cursor = self.cursorScale();
        self.scale_120 = want.n120;
        self.scale = @as(f32, @floatFromInt(want.n120)) / 120;
        if (self.configured) {
            self.resized = true;
            self.scale_changes += 1;
        }
        if (self.cursorScale() == old_cursor) return;
        // The theme was read at the old size. The new one is read and its
        // image attached before the old one goes, so the compositor is never
        // left showing a buffer that has been destroyed.
        const old = self.cursor_theme;
        self.cursor_theme = null;
        self.cursor_shown = null;
        self.applyCursor();
        if (old) |th| c.wl_cursor_theme_destroy(th);
    }

    pub fn layoutName(self: *const Window) []const u8 {
        return self.layout_buf[0..self.layout_len];
    }

    // ------------------------------------------------------- input method

    /// Whether the compositor offers `zwp_text_input_manager_v3` at all.
    ///
    /// Worth asking before anything else: when it is absent, no client on that
    /// compositor can talk to an input method, and a text field that silently
    /// took raw keystrokes instead would look like a bug in this toolkit.
    pub fn hasInputMethod(self: *const Window) bool {
        return self.text_input != null;
    }

    /// Gives a document text-input focus, or takes it away.
    ///
    /// The document is borrowed for as long as it is focused, and the
    /// compositor may write into it from inside `pump`.
    pub fn focusTextInput(self: *Window, doc: ?*ui.Document) void {
        if (self.ime_doc == doc) return;
        // The document being let go of may still be composing. Found by
        // running a real input method: ibus-bamboo turns a letter into a
        // preedit, and when focus then moved to a button the preedit stayed
        // in the document -- so a click back into the field was refused for
        // the rest of the run, because the field refuses the pointer while a
        // composition is open. `tiLeave` had this right for the case where
        // the *surface* loses focus; this is the case where the surface keeps
        // it and the widget does not.
        if (dropOrphanedPreedit(self.ime_doc)) self.ime_dirty = true;
        self.ime_doc = doc;
        if (doc == null) self.disableTextInput() else self.enableTextInput();
    }

    /// Where the caret is, in surface coordinates, so the input method can put
    /// its candidate window beside it instead of at the window's origin --
    /// which is what all four spikes did, because none of them had a text
    /// layout to ask.
    ///
    /// Stored rather than sent: it goes out with the next state update, and
    /// every edit sends one.
    pub fn setCaretRect(self: *Window, r: ui.Rect) void {
        self.ime_caret = r;
    }

    /// Called after the *application* changed the focused document -- a
    /// keystroke, a click that moved the caret, a paste.
    ///
    /// The input method has to be told, because its next offsets are relative
    /// to text it believes is there. The change cause distinguishes this from
    /// the input method's own edits, which are not news to it.
    pub fn notifyTextChanged(self: *Window) void {
        self.sendState(.other);
    }

    /// Whether a `done` changed the focused document since this was last
    /// asked, and clears the flag.
    pub fn takeImeDirty(self: *Window) bool {
        defer self.ime_dirty = false;
        return self.ime_dirty;
    }

    fn enableTextInput(self: *Window) void {
        const ti = self.text_input orelse return;
        if (self.ime_enabled or !self.ti_entered or self.ime_doc == null) return;
        c.zwp_text_input_v3_enable(ti);
        c.zwp_text_input_v3_set_content_type(
            ti,
            c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_NONE,
            c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_NORMAL,
        );
        self.ime_enabled = true;
        // `enable` does nothing until a commit, and `sendState` ends with one.
        self.sendState(.other);
    }

    fn disableTextInput(self: *Window) void {
        const ti = self.text_input orelse return;
        if (!self.ime_enabled) return;
        c.zwp_text_input_v3_disable(ti);
        c.zwp_text_input_v3_commit(ti);
        self.ime_serial += 1;
        self.ime_enabled = false;
    }

    /// Sends the whole state the protocol wants and commits it.
    ///
    /// All of it every time, because the requests are a double-buffered set
    /// rather than a stream of deltas: a commit replaces the pending state
    /// with what was sent since the last one, so a request left out is a
    /// request that reverts.
    fn sendState(self: *Window, cause: ui.input_method.ChangeCause) void {
        const ti = self.text_input orelse return;
        if (!self.ime_enabled) return;
        const doc = self.ime_doc orelse return;

        const s = ui.input_method.surrounding(doc, ui.input_method.max_surrounding);
        self.surround_z.clearRetainingCapacity();
        self.surround_z.appendSlice(self.gpa, s.text) catch {
            self.ime_error = error.OutOfMemory;
            return;
        };
        self.surround_z.append(self.gpa, 0) catch {
            self.ime_error = error.OutOfMemory;
            return;
        };

        c.zwp_text_input_v3_set_surrounding_text(
            ti,
            @ptrCast(self.surround_z.items.ptr),
            @intCast(s.cursor),
            @intCast(s.anchor),
        );
        c.zwp_text_input_v3_set_text_change_cause(ti, switch (cause) {
            .input_method => c.ZWP_TEXT_INPUT_V3_CHANGE_CAUSE_INPUT_METHOD,
            .other => c.ZWP_TEXT_INPUT_V3_CHANGE_CAUSE_OTHER,
        });
        c.zwp_text_input_v3_set_cursor_rectangle(
            ti,
            @intFromFloat(self.ime_caret.x),
            @intFromFloat(self.ime_caret.y),
            @intFromFloat(@max(1, self.ime_caret.w)),
            @intFromFloat(@max(1, self.ime_caret.h)),
        );
        c.zwp_text_input_v3_commit(ti);
        self.ime_serial += 1;
    }
};

/// The double-buffered half of `zwp_text_input_v3`, with no Wayland objects in
/// it.
///
/// Separate from `Window` so the protocol's state machine can be driven by a
/// test: the five events below do nothing but fill this in, and `done` turns
/// it into one `Change`. What is left in the listeners is the part that calls
/// libwayland, which a test could not reach anyway.
pub const Pending = struct {
    commit: std.ArrayList(u8) = .empty,
    preedit: std.ArrayList(u8) = .empty,
    has_commit: bool = false,
    has_preedit: bool = false,
    cursor: ?ui.Range = null,
    delete_before: u32 = 0,
    delete_after: u32 = 0,
    /// An allocation that failed inside a callback with nowhere to return to.
    failed: bool = false,

    pub fn deinit(self: *Pending, gpa: Allocator) void {
        self.commit.deinit(gpa);
        self.preedit.deinit(gpa);
    }

    pub fn setCommit(self: *Pending, gpa: Allocator, text: []const u8) void {
        self.has_commit = true;
        self.commit.clearRetainingCapacity();
        self.commit.appendSlice(gpa, text) catch {
            self.failed = true;
        };
    }

    pub fn setPreedit(self: *Pending, gpa: Allocator, text: []const u8, begin: i32, end: i32) void {
        self.has_preedit = true;
        self.preedit.clearRetainingCapacity();
        self.preedit.appendSlice(gpa, text) catch {
            self.failed = true;
        };
        // -1 is the protocol's "draw no cursor", which is a request and not an
        // absence: an input method showing a candidate list often wants the
        // caret hidden while the list is up.
        self.cursor = if (begin < 0) null else .{
            .start = @intCast(begin),
            .end = @intCast(@max(end, begin)),
        };
    }

    pub fn change(self: *const Pending) ui.input_method.Change {
        return .{
            .delete_before = self.delete_before,
            .delete_after = self.delete_after,
            .commit = if (self.has_commit) self.commit.items else null,
            .preedit = if (self.has_preedit) self.preedit.items else null,
            .preedit_cursor = self.cursor,
        };
    }

    pub fn reset(self: *Pending) void {
        self.commit.clearRetainingCapacity();
        self.preedit.clearRetainingCapacity();
        self.has_commit = false;
        self.has_preedit = false;
        self.cursor = null;
        self.delete_before = 0;
        self.delete_after = 0;
    }
};

pub const Counters = struct {
    done: u32 = 0,
    preedit: u32 = 0,
    commit: u32 = 0,
    delete: u32 = 0,
};

/// Whether a `done` should be answered with fresh state.
///
/// **This one predicate is the protocol trap.** Returning true for a preedit
/// change is an infinite loop: the resync is a commit, the commit makes the
/// compositor send another `done`, and that `done` would resync again. Spike B
/// spun at full speed on an empty document before this rule existed. Returning
/// true for a stale `done` races a commit that is already in flight and will
/// produce its own `done` with the current serial.
pub fn shouldResync(r: ui.input_method.Result, stale: bool) bool {
    return r.document_changed and !stale;
}

fn nowNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

// ------------------------------------------------------------------ listeners

fn regGlobal(
    data: ?*anyopaque,
    reg: ?*c.struct_wl_registry,
    name: u32,
    iface: [*c]const u8,
    version: u32,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    const s = std.mem.span(iface);
    if (std.mem.eql(u8, s, "wl_compositor")) {
        // Version 6 for `preferred_buffer_scale`. Nothing else past 4 changes
        // what this window sends: version 5 makes a nonzero offset in
        // `attach` an error, and neither the cursor nor Vulkan gives one.
        self.compositor = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_compositor_interface, @min(version, 6)));
    } else if (std.mem.eql(u8, s, "xdg_wm_base")) {
        self.wm_base = @ptrCast(c.wl_registry_bind(reg, name, &c.xdg_wm_base_interface, 1));
        _ = c.xdg_wm_base_add_listener(self.wm_base, &wm_base_listener, self);
    } else if (std.mem.eql(u8, s, "zwp_text_input_manager_v3")) {
        // Absent on a compositor with no input-method support, which is worth
        // reporting rather than crashing on: it means Wayland IME is
        // impossible for *any* client there, not just this one.
        self.ti_manager = @ptrCast(c.wl_registry_bind(reg, name, &c.zwp_text_input_manager_v3_interface, 1));
    } else if (std.mem.eql(u8, s, "wl_output")) {
        // Version 2 has `scale` and `done`, which is all this needs. One
        // beyond the array is ignored: its scale is not counted, which can
        // only leave a window on it drawn at a smaller scale than it could be.
        if (self.output_count == self.outputs.len) return;
        const o: *c.struct_wl_output = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_output_interface, @min(version, 2)) orelse return);
        self.outputs[self.output_count] = .{ .proxy = o, .global = name };
        _ = c.wl_output_add_listener(o, &output_listener, self);
        self.output_count += 1;
    } else if (std.mem.eql(u8, s, "wp_cursor_shape_manager_v1")) {
        // Version 1: the shapes this window names are all in it.
        self.cursor_shape_manager = @ptrCast(c.wl_registry_bind(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, s, "wp_viewporter")) {
        self.viewporter = @ptrCast(c.wl_registry_bind(reg, name, &c.wp_viewporter_interface, 1));
    } else if (std.mem.eql(u8, s, "wp_fractional_scale_manager_v1")) {
        self.fractional_manager = @ptrCast(c.wl_registry_bind(reg, name, &c.wp_fractional_scale_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, s, "wl_shm")) {
        self.shm = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_shm_interface, 1));
    } else if (std.mem.eql(u8, s, "wl_seat")) {
        // Version 5: enough for scroll frames, and short of the events that
        // only exist from version 8, which this listener does not handle.
        self.seat = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_seat_interface, 5));
        _ = c.wl_seat_add_listener(self.seat, &seat_listener, self);
    }
}

/// A monitor unplugged. Only outputs are looked for: the other globals this
/// window binds do not go away while it runs.
fn regRemove(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    for (self.outputs[0..self.output_count], 0..) |o, i| {
        if (o.global != name) continue;
        if (o.proxy) |px| c.wl_output_destroy(px);
        self.outputs[i] = self.outputs[self.output_count - 1];
        self.output_count -= 1;
        self.rescale();
        return;
    }
}

// --------------------------------------------------------------------- outputs

fn outputOf(self: *Window, o: ?*c.struct_wl_output) ?*Output {
    for (self.outputs[0..self.output_count]) |*out| if (out.proxy == o) return out;
    return null;
}

fn outGeometry(_: ?*anyopaque, _: ?*c.struct_wl_output, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*c]const u8, _: [*c]const u8, _: i32) callconv(.c) void {}
fn outMode(_: ?*anyopaque, _: ?*c.struct_wl_output, _: u32, _: i32, _: i32, _: i32) callconv(.c) void {}
fn outDone(data: ?*anyopaque, o: ?*c.struct_wl_output) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    const out = outputOf(self, o) orelse return;
    out.scale = out.pending_scale;
    self.rescale();
}
fn outScale(data: ?*anyopaque, o: ?*c.struct_wl_output, factor: i32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    const out = outputOf(self, o) orelse return;
    out.pending_scale = if (factor > 0) @intCast(factor) else 1;
}
fn outName(_: ?*anyopaque, _: ?*c.struct_wl_output, _: [*c]const u8) callconv(.c) void {}
fn outDescription(_: ?*anyopaque, _: ?*c.struct_wl_output, _: [*c]const u8) callconv(.c) void {}

const output_listener: c.struct_wl_output_listener = .{
    .geometry = outGeometry,
    .mode = outMode,
    .done = outDone,
    .scale = outScale,
    .name = outName,
    .description = outDescription,
};

fn surfEnter(data: ?*anyopaque, _: ?*c.struct_wl_surface, o: ?*c.struct_wl_output) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    const out = outputOf(self, o) orelse return;
    out.entered = true;
    self.rescale();
}
fn surfLeave(data: ?*anyopaque, _: ?*c.struct_wl_surface, o: ?*c.struct_wl_output) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    const out = outputOf(self, o) orelse return;
    out.entered = false;
    self.rescale();
}
fn surfPreferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.preferred_scale = if (factor > 0) @intCast(factor) else 0;
    self.rescale();
}
fn surfPreferredTransform(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: u32) callconv(.c) void {}

const surface_listener: c.struct_wl_surface_listener = .{
    .enter = surfEnter,
    .leave = surfLeave,
    .preferred_buffer_scale = surfPreferredScale,
    .preferred_buffer_transform = surfPreferredTransform,
};

fn fracPreferred(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, n120: u32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.fractional_scale = n120;
    self.rescale();
}
const fractional_listener: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = fracPreferred };

fn settleFrameDone(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.settle_frame_done = true;
    c.wl_callback_destroy(cb);
}
const settle_frame_listener: c.struct_wl_callback_listener = .{ .done = settleFrameDone };

const registry_listener: c.struct_wl_registry_listener = .{
    .global = regGlobal,
    .global_remove = regRemove,
};

fn wmPing(_: ?*anyopaque, base: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(base, serial);
}
const wm_base_listener: c.struct_xdg_wm_base_listener = .{ .ping = wmPing };

fn xdgConfigure(data: ?*anyopaque, surf: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    c.xdg_surface_ack_configure(surf, serial);
    if (self.pending_w > 0 and self.pending_h > 0) {
        if (self.pending_w != self.width or self.pending_h != self.height) {
            self.width = self.pending_w;
            self.height = self.pending_h;
            self.resized = true;
            // The surface's size in surface units, for the buffer that is
            // about to be drawn at this size times the scale.
            if (self.viewport) |v| c.wp_viewport_set_destination(v, @intCast(self.width), @intCast(self.height));
        }
    }
    self.configured = true;
}
const xdg_surface_listener: c.struct_xdg_surface_listener = .{ .configure = xdgConfigure };

fn tlConfigure(
    data: ?*anyopaque,
    _: ?*c.struct_xdg_toplevel,
    w: i32,
    h: i32,
    _: [*c]c.struct_wl_array,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    // Zero means "you choose", which is what arrives for a floating window the
    // compositor has no opinion about.
    if (w > 0 and h > 0) {
        self.pending_w = @intCast(w);
        self.pending_h = @intCast(h);
    }
}
fn tlClose(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.closed = true;
}
fn tlBounds(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel, _: i32, _: i32) callconv(.c) void {}
fn tlCaps(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel, _: [*c]c.struct_wl_array) callconv(.c) void {}

const toplevel_listener: c.struct_xdg_toplevel_listener = .{
    .configure = tlConfigure,
    .close = tlClose,
    .configure_bounds = tlBounds,
    .wm_capabilities = tlCaps,
};

// -------------------------------------------------------------------- pointer

fn ptrEnter(
    data: ?*anyopaque,
    _: ?*c.struct_wl_pointer,
    serial: u32,
    _: ?*c.struct_wl_surface,
    x: c.wl_fixed_t,
    y: c.wl_fixed_t,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.pointer_inside = true;
    self.pointer_x = fixedToFloat(x);
    self.pointer_y = fixedToFloat(y);
    // The image is undefined from here until one is set, so the cursor the
    // application last asked for goes up now, before the application has
    // even seen the pointer arrive: the compositor shows whatever the window
    // it came from left until then.
    self.enter_serial = serial;
    self.cursor_shown = null;
    self.applyCursor();
}

fn ptrLeave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.pointer_inside = false;
    self.cursor_shown = null;
    self.pointer_x = -1;
    self.pointer_y = -1;
}

fn ptrMotion(
    data: ?*anyopaque,
    _: ?*c.struct_wl_pointer,
    _: u32,
    x: c.wl_fixed_t,
    y: c.wl_fixed_t,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.feedMotion(fixedToFloat(x), fixedToFloat(y));
}

/// `BTN_LEFT` from `linux/input-event-codes.h`: the protocol sends evdev
/// button codes, like the keyboard's scancodes.
const btn_left = 0x110;

fn ptrButton(
    data: ?*anyopaque,
    _: ?*c.struct_wl_pointer,
    _: u32,
    time: u32,
    button: u32,
    state: u32,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    // The others are for a context menu and the middle-click paste, neither
    // of which exists yet; a right-click that placed the caret would be
    // wrong in a way that is hard to take back.
    // Any button stops a fling, as a hand on a moving page would.
    if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) self.kinetic.cancel();
    if (button != btn_left) return;
    self.from_compositor.buttons += 1;
    self.feedButton(time, state == c.WL_POINTER_BUTTON_STATE_PRESSED);
}

/// The wheel, or two fingers on a touchpad.
///
/// Only `axis` is handled and not `axis_discrete`, which is deliberate: the
/// protocol always sends `axis` and sends `axis_discrete` as extra information
/// about the same movement, so acting on both scrolls twice.
///
/// A finger's distance is also a sample for the fling its lift may start,
/// stamped with the compositor's time; anything else -- a wheel, a tilt, a
/// knob -- stops a fling. A frame that does not say its source does neither.
fn ptrAxis(
    data: ?*anyopaque,
    _: ?*c.struct_wl_pointer,
    time: u32,
    axis: u32,
    value: c.wl_fixed_t,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.from_compositor.axes += 1;
    const v = fixedToFloat(value);
    const d: ui.Point = switch (axis) {
        c.WL_POINTER_AXIS_VERTICAL_SCROLL => .{ .x = 0, .y = v },
        c.WL_POINTER_AXIS_HORIZONTAL_SCROLL => .{ .x = v, .y = 0 },
        else => return,
    };
    self.scroll_x += d.x;
    self.scroll_y += d.y;
    if (self.axis_source) |src| {
        if (src == c.WL_POINTER_AXIS_SOURCE_FINGER) self.kinetic.sample(time, d) else self.kinetic.cancel();
    }
}
fn ptrFrame(data: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.axis_source = null;
}
fn ptrAxisSource(data: ?*anyopaque, _: ?*c.struct_wl_pointer, source: u32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.axis_source = source;
}
/// Fingers lifted from a touchpad: where a fling starts, if they were
/// moving fast enough as they lifted. One `axis_stop` comes for each axis;
/// the first starts the fling and the second finds it started.
fn ptrAxisStop(data: ?*anyopaque, _: ?*c.struct_wl_pointer, time: u32, _: u32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.from_compositor.stops += 1;
    _ = self.kinetic.release(time, nowNs());
}
fn ptrAxisDiscrete(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: i32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.from_compositor.notches += 1;
}

/// Every member is filled, including the ones this window has no use for.
/// libwayland calls whatever pointer is in the slot when the event arrives, so
/// a null for an event the compositor does send is a crash rather than a
/// no-op.
const pointer_listener: c.struct_wl_pointer_listener = .{
    .enter = ptrEnter,
    .leave = ptrLeave,
    .motion = ptrMotion,
    .button = ptrButton,
    .axis = ptrAxis,
    .frame = ptrFrame,
    .axis_source = ptrAxisSource,
    .axis_stop = ptrAxisStop,
    .axis_discrete = ptrAxisDiscrete,
};

fn seatCaps(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and self.pointer == null) {
        self.pointer = c.wl_seat_get_pointer(seat);
        _ = c.wl_pointer_add_listener(self.pointer, &pointer_listener, self);
    }
    if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and self.keyboard == null) {
        self.keyboard = c.wl_seat_get_keyboard(seat);
        _ = c.wl_keyboard_add_listener(self.keyboard, &keyboard_listener, self);
    }
}
fn seatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}
const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = seatCaps, .name = seatName };

/// Wayland sends coordinates as 24.8 fixed point.
fn fixedToFloat(v: c.wl_fixed_t) f32 {
    return @as(f32, @floatFromInt(v)) / 256.0;
}

// ------------------------------------------------------------------- keyboard
//
// The protocol's share of keyboard input is small and the client's share is
// large. What arrives is: a keymap, as a file descriptor holding xkb's text
// format; focus in and out; evdev scancodes with a pressed/released flag; the
// modifier masks, already resolved by the compositor; and the repeat rate the
// user configured. Everything else -- which character that scancode is, what
// Shift does to it, whether it should repeat, and when -- is this file's.

fn kbKeymap(
    data: ?*anyopaque,
    _: ?*c.struct_wl_keyboard,
    format: u32,
    fd: i32,
    size: u32,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    // The fd is ours to close whatever happens next, including the paths that
    // give up on it. Leaking one per layout change is a slow leak that only
    // shows up on a machine where someone switches layouts all day.
    // `std.posix.close` was removed in Zig 0.17, so this is the raw syscall.
    defer _ = std.os.linux.close(fd);
    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;

    // MAP_PRIVATE, not MAP_SHARED: the compositor may hand over a read-only
    // descriptor, and a shared mapping of one fails.
    const map = std.posix.mmap(
        null,
        size,
        .{ .READ = true },
        .{ .TYPE = .PRIVATE },
        fd,
        0,
    ) catch return;
    defer std.posix.munmap(map);

    const km = c.xkb_keymap_new_from_string(
        self.xkb_ctx,
        @ptrCast(map.ptr),
        c.XKB_KEYMAP_FORMAT_TEXT_V1,
        c.XKB_KEYMAP_COMPILE_NO_FLAGS,
    ) orelse return;
    const st = c.xkb_state_new(km) orelse {
        c.xkb_keymap_unref(km);
        return;
    };

    // Replaced only once the new pair is built. A failure above leaves the old
    // keymap in place, which is a keyboard that still works rather than one
    // that silently stops producing characters.
    if (self.xkb_state) |old| c.xkb_state_unref(old);
    if (self.xkb_keymap) |old| c.xkb_keymap_unref(old);
    self.xkb_keymap = km;
    self.xkb_state = st;

    // The layout can change under a running window, so the name is copied
    // every time rather than read once at start-up.
    self.layout_len = 0;
    if (c.xkb_keymap_layout_get_name(km, 0)) |name| {
        const s = std.mem.span(name);
        const n = @min(s.len, self.layout_buf.len);
        @memcpy(self.layout_buf[0..n], s[0..n]);
        self.layout_len = @intCast(n);
    }

    // A keymap arriving while a key is held leaves the held scancode meaning
    // something else, so the repeat is dropped rather than continued with a
    // stale character.
    self.stopRepeat();
}

fn kbEnter(
    data: ?*anyopaque,
    _: ?*c.struct_wl_keyboard,
    _: u32,
    _: ?*c.struct_wl_surface,
    _: [*c]c.struct_wl_array,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.focused = true;
    // The event carries the keys that were already down. They are deliberately
    // ignored: they were pressed at whatever had focus before, and delivering
    // them as presses here types a character into this window that was aimed
    // somewhere else.
    self.stopRepeat();
}

fn kbLeave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.focused = false;
    self.stopRepeat();
    // The modifier state is also stale now: a Shift released while another
    // window had focus is a Shift this window is never told about, and it
    // would stay held forever.
    if (self.xkb_state) |st| _ = c.xkb_state_update_mask(st, 0, 0, 0, 0, 0, 0);
}

fn kbKey(
    data: ?*anyopaque,
    _: ?*c.struct_wl_keyboard,
    _: u32,
    _: u32,
    key: u32,
    state: u32,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.from_compositor.keys += 1;
    const st = self.xkb_state orelse return;
    const km = self.xkb_keymap orelse return;

    // evdev numbers keys from 0; xkb numbers them from 8. The offset is not a
    // detail of either library, it is XKB's historical origin, and it is the
    // single most common mistake in a first Wayland keyboard implementation --
    // it produces a keyboard where every key is a few keys off.
    const code = key + 8;

    if (state != c.WL_KEYBOARD_KEY_STATE_PRESSED) {
        if (self.repeat_code == code) self.stopRepeat();
        return;
    }

    const ev = buildEvent(st, km, code);
    self.keys.push(ev);

    // Only keys the keymap says repeat. Without this check a held Shift
    // repeats, which does nothing visible, and a held Escape repeats, which
    // closes things more than once.
    if (c.xkb_keymap_key_repeats(km, code) != 0 and self.repeat_rate > 0) {
        self.repeat_code = code;
        var r = ev;
        r.repeat = true;
        self.repeat_event = r;
        self.repeat_at_ns = nowNs() + @as(u64, @intCast(self.repeat_delay)) * 1_000_000;
    } else {
        self.stopRepeat();
    }
}

fn buildEvent(
    st: *c.struct_xkb_state,
    km: *c.struct_xkb_keymap,
    code: u32,
) ui.KeyEvent {
    var ev: ui.KeyEvent = .{};
    ev.mods = readMods(st);
    ev.key = keyFromSym(c.xkb_state_key_get_one_sym(st, code));

    // What the key typed. `xkb_state_key_get_utf8` writes a NUL terminator, so
    // the returned length is what to take and the buffer has to have room for
    // one more byte than that.
    var buf: [ui.keys.text_capacity + 1]u8 = undefined;
    const n = c.xkb_state_key_get_utf8(st, code, &buf, buf.len);
    if (n > 0 and n <= ui.keys.text_capacity) {
        const s = buf[0..@intCast(n)];
        // Control characters are not text. xkb translates Ctrl+A to `\x01`,
        // Enter to `\r` and Tab to `\t`, all of which would be written into a
        // document by a field that inserted whatever arrived. The named key is
        // already set above, so nothing is lost by dropping these.
        if (ui.editing.isInsertable(s)) _ = ev.setText(s);
    }

    // And which key it was, independent of the modifiers: level 0 of the
    // current layout. This is what an accelerator matches against, and it
    // cannot be recovered from the text -- with Ctrl held the text is a
    // control character, and with Shift held it is the wrong case.
    const layout = c.xkb_state_key_get_layout(st, code);
    var syms: [*c]const c.xkb_keysym_t = undefined;
    const count = c.xkb_keymap_key_get_syms_by_level(km, code, layout, 0, &syms);
    if (count > 0) {
        const cp = c.xkb_keysym_to_utf32(syms[0]);
        if (cp != 0 and cp <= 0x10FFFF) ev.base = @intCast(cp);
    }

    return ev;
}

/// The modifiers as xkb has already resolved them.
///
/// Asked by name rather than decoded from the masks the `modifiers` event
/// carries: the mask bit for Alt is `Mod1` on one keymap and something else on
/// another, and the whole point of letting xkb compile the keymap is not
/// having to know which.
fn readMods(st: *c.struct_xkb_state) ui.Mods {
    const eff = c.XKB_STATE_MODS_EFFECTIVE;
    const on = struct {
        fn f(s: *c.struct_xkb_state, name: [*:0]const u8, which: c_uint) bool {
            return c.xkb_state_mod_name_is_active(s, name, which) > 0;
        }
    }.f;
    return .{
        .shift = on(st, "Shift", eff),
        .ctrl = on(st, "Control", eff),
        .alt = on(st, "Mod1", eff),
        .logo = on(st, "Mod4", eff),
        .caps_lock = on(st, "Lock", eff),
        .num_lock = on(st, "Mod2", eff),
    };
}

fn keyFromSym(sym: c.xkb_keysym_t) ui.Key {
    return switch (sym) {
        c.XKB_KEY_Escape => .escape,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => .tab,
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => .delete,
        c.XKB_KEY_Insert, c.XKB_KEY_KP_Insert => .insert,
        c.XKB_KEY_Left, c.XKB_KEY_KP_Left => .left,
        c.XKB_KEY_Right, c.XKB_KEY_KP_Right => .right,
        c.XKB_KEY_Up, c.XKB_KEY_KP_Up => .up,
        c.XKB_KEY_Down, c.XKB_KEY_KP_Down => .down,
        c.XKB_KEY_Home, c.XKB_KEY_KP_Home => .home,
        c.XKB_KEY_End, c.XKB_KEY_KP_End => .end,
        c.XKB_KEY_Page_Up, c.XKB_KEY_KP_Page_Up => .page_up,
        c.XKB_KEY_Page_Down, c.XKB_KEY_KP_Page_Down => .page_down,
        // Everything else arrives as text, if it produces any. A full keysym
        // table here would be a table to keep in step with three platforms for
        // the benefit of nothing that currently asks.
        else => .none,
    };
}

fn kbModifiers(
    data: ?*anyopaque,
    _: ?*c.struct_wl_keyboard,
    _: u32,
    depressed: u32,
    latched: u32,
    locked: u32,
    group: u32,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    if (self.xkb_state) |st| {
        _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
    }
}

fn kbRepeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.repeat_rate = rate;
    self.repeat_delay = delay;
    // A rate of zero means the user turned repeat off. Honour it immediately
    // rather than at the next press, in case a key is down right now.
    if (rate <= 0) self.stopRepeat();
}

const keyboard_listener: c.struct_wl_keyboard_listener = .{
    .keymap = kbKeymap,
    .enter = kbEnter,
    .leave = kbLeave,
    .key = kbKey,
    .modifiers = kbModifiers,
    .repeat_info = kbRepeatInfo,
};

// -------------------------------------------------------------- input method
//
// Six events, and only one of them does anything: `done`. The other five
// accumulate pending state. That is the protocol's own shape, and the reason
// it has that shape is composition -- an input method rewrites its preedit
// several times per keystroke, and a client that redrew on each event would
// flicker through states the user never asked to see.

fn tiEnter(
    data: ?*anyopaque,
    _: ?*c.struct_zwp_text_input_v3,
    surface: ?*c.struct_wl_surface,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    if (surface != self.surface) return;
    self.ti_entered = true;
    self.ime_enters += 1;
    self.enableTextInput();
}

fn tiLeave(
    data: ?*anyopaque,
    _: ?*c.struct_zwp_text_input_v3,
    _: ?*c.struct_wl_surface,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.ti_entered = false;
    self.ime_enabled = false;
    self.pending.reset();
    if (dropOrphanedPreedit(self.ime_doc)) self.ime_dirty = true;
}

/// Ends a composition whose input method is no longer attached to the
/// document, and says whether there was one.
///
/// A preedit never enters the document, so one left behind is text on screen
/// that nothing can commit, that the next keystroke would have to interleave
/// with, and -- because the field refuses the pointer while a composition is
/// open -- that makes the field unclickable. Two things orphan one: the
/// surface losing text-input focus (`tiLeave`) and the focused widget
/// changing (`focusTextInput`). Both are the same rule, so it is written
/// once.
fn dropOrphanedPreedit(doc: ?*ui.Document) bool {
    const d = doc orelse return false;
    if (!d.composition_active) return false;
    d.endComposition();
    return true;
}

fn tiPreedit(
    data: ?*anyopaque,
    _: ?*c.struct_zwp_text_input_v3,
    text: [*c]const u8,
    cursor_begin: i32,
    cursor_end: i32,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    // A null string is the protocol's way of saying "no preedit", which is not
    // the same as not sending the event at all.
    const t: []const u8 = if (text) |p| std.mem.span(p) else "";
    self.ime_events.preedit += 1;
    self.pending.setPreedit(self.gpa, t, cursor_begin, cursor_end);
}

fn tiCommit(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    const t: []const u8 = if (text) |p| std.mem.span(p) else "";
    self.ime_events.commit += 1;
    self.pending.setCommit(self.gpa, t);
}

fn tiDelete(
    data: ?*anyopaque,
    _: ?*c.struct_zwp_text_input_v3,
    before: u32,
    after: u32,
) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    self.ime_events.delete += 1;
    self.pending.delete_before = before;
    self.pending.delete_after = after;
}

fn tiDone(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, serial: u32) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data.?));
    defer self.pending.reset();
    self.ime_events.done += 1;

    // A `done` whose serial is not our commit count describes a state we have
    // already moved past: a commit of ours is still in flight.
    const stale = serial != self.ime_serial;
    if (stale) self.stale_dones += 1;
    if (self.pending.failed) {
        self.ime_error = error.OutOfMemory;
        self.pending.failed = false;
        return;
    }

    const doc = self.ime_doc orelse return;
    const r = ui.input_method.apply(doc, self.pending.change()) catch |e| {
        self.ime_error = e;
        return;
    };
    if (r.document_changed or r.preedit_changed) self.ime_dirty = true;

    // The resync rule, which is in `shouldResync` so that a test can drive it
    // without a compositor.
    if (shouldResync(r, stale)) {
        self.ime_resyncs += 1;
        self.sendState(.input_method);
    }
}

const text_input_listener: c.struct_zwp_text_input_v3_listener = .{
    .enter = tiEnter,
    .leave = tiLeave,
    .preedit_string = tiPreedit,
    .commit_string = tiCommit,
    .delete_surrounding_text = tiDelete,
    .done = tiDone,
};

// ---------------------------------------------------------------------- tests
//
// These need no compositor, no seat and no window. `xkbcommon` will compile a
// keymap from layout names alone, which is enough to drive the one piece of
// this file that is real logic rather than plumbing: turning an evdev scancode
// plus a modifier state into a `KeyEvent`.
//
// That is worth testing here and not only through the window, because the
// window's `--type` mode pushes events straight into the queue and therefore
// proves nothing about this translation. What is checked below is exactly the
// part a synthetic keystroke skips.
//
// They are behind `zig build test-input` rather than `zig build test`, because
// they need xkbcommon and an installed keyboard layout, and the core test
// suite is the one that has to run on a machine with neither.

const testing = std.testing;

const Keymap = struct {
    ctx: *c.struct_xkb_context,
    map: *c.struct_xkb_keymap,
    state: *c.struct_xkb_state,

    fn open() !Keymap {
        const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.SkipZigTest;
        const names: c.struct_xkb_rule_names = .{ .layout = "us" };
        const map = c.xkb_keymap_new_from_names(ctx, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse {
            c.xkb_context_unref(ctx);
            return error.SkipZigTest;
        };
        const state = c.xkb_state_new(map) orelse {
            c.xkb_keymap_unref(map);
            c.xkb_context_unref(ctx);
            return error.SkipZigTest;
        };
        return .{ .ctx = ctx, .map = map, .state = state };
    }

    fn close(self: *Keymap) void {
        c.xkb_state_unref(self.state);
        c.xkb_keymap_unref(self.map);
        c.xkb_context_unref(self.ctx);
    }

    /// `scan` is an evdev code, as the protocol delivers it.
    fn press(self: *Keymap, scan: u32) ui.KeyEvent {
        return buildEvent(self.state, self.map, scan + 8);
    }

    fn hold(self: *Keymap, scan: u32) void {
        _ = c.xkb_state_update_key(self.state, scan + 8, c.XKB_KEY_DOWN);
    }

    fn release(self: *Keymap, scan: u32) void {
        _ = c.xkb_state_update_key(self.state, scan + 8, c.XKB_KEY_UP);
    }
};

// evdev scancodes, from `linux/input-event-codes.h`. Written out rather than
// read from a header because they are part of the protocol's contract and not
// of any library's.
const KEY_ESC = 1;
const KEY_A = 30;
const KEY_S = 31;
const KEY_BACKSPACE = 14;
const KEY_ENTER = 28;
const KEY_TAB = 15;
const KEY_LEFTCTRL = 29;
const KEY_LEFTSHIFT = 42;
const KEY_LEFTALT = 56;
const KEY_LEFT = 105;
const KEY_HOME = 102;
const KEY_DELETE = 111;

test "a double-click arrives counted, and a drag between press and release" {
    // Nothing here touches the display: the listeners are the only callers of
    // these that a compositor drives, and this is everything they do.
    var w: Window = .{ .gpa = testing.allocator, .display = undefined, .width = 100, .height = 100 };
    w.feedMotion(10, 10);
    // Motion with no button down is hover, not a drag.
    try testing.expectEqual(@as(usize, 0), w.buttons.len());
    w.feedButton(1000, true);
    w.feedMotion(11, 10);
    w.feedMotion(12, 10);
    w.feedButton(1050, false);
    w.feedButton(1200, true);
    w.feedButton(1250, false);
    // A release with nothing pressed -- the press went to another surface.
    w.feedButton(1300, false);

    const down = w.buttons.pop().?;
    try testing.expectEqual(ui.pointer.Kind.down, down.kind);
    try testing.expectEqual(@as(u32, 1), down.clicks);
    try testing.expectEqual(@as(f32, 10), down.p.x);
    const drag = w.buttons.pop().?;
    try testing.expectEqual(ui.pointer.Kind.dragged, drag.kind);
    try testing.expectEqual(@as(f32, 12), drag.p.x);
    try testing.expectEqual(ui.pointer.Kind.up, w.buttons.pop().?.kind);
    const second = w.buttons.pop().?;
    try testing.expectEqual(ui.pointer.Kind.down, second.kind);
    // Two pixels from the first press and 200 ms after it.
    try testing.expectEqual(@as(u32, 2), second.clicks);
    try testing.expectEqual(ui.pointer.Kind.up, w.buttons.pop().?.kind);
    try testing.expectEqual(@as(?ui.PointerEvent, null), w.buttons.pop());
}

test "a wheel's notch scrolls by its distance once, and a touchpad's fractions are kept" {
    var w: Window = .{ .gpa = testing.allocator, .display = undefined, .width = 100, .height = 100 };
    const v = c.WL_POINTER_AXIS_VERTICAL_SCROLL;
    // What a compositor sends for a notch to a version 5 pointer: the source,
    // the notch counted, and the distance.
    ptrAxisSource(&w, null, c.WL_POINTER_AXIS_SOURCE_WHEEL);
    ptrAxisDiscrete(&w, null, v, 1);
    ptrAxis(&w, null, 0, v, 15 * 256);
    ptrFrame(&w, null);
    ptrAxisDiscrete(&w, null, v, -1);
    ptrAxis(&w, null, 0, v, -15 * 256);
    ptrAxisDiscrete(&w, null, v, 1);
    ptrAxis(&w, null, 0, v, 15 * 256);
    try testing.expectEqual(ui.Point{ .x = 0, .y = 15 }, w.takeScroll());
    try testing.expectEqual(ui.Point{ .x = 0, .y = 0 }, w.takeScroll());
    // Two fingers: 2.5, then a 256th of a unit -- the smallest a wl_fixed
    // holds -- sideways, then lifted.
    ptrAxisSource(&w, null, c.WL_POINTER_AXIS_SOURCE_FINGER);
    ptrAxis(&w, null, 0, v, 640);
    ptrAxis(&w, null, 0, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, 1);
    ptrAxisStop(&w, null, 0, v);
    try testing.expectEqual(ui.Point{ .x = 1.0 / 256.0, .y = 2.5 }, w.takeScroll());
    try testing.expectEqual(@as(u32, 5), w.from_compositor.axes);
    try testing.expectEqual(@as(u32, 3), w.from_compositor.notches);
    try testing.expectEqual(@as(u32, 1), w.from_compositor.stops);
}

test "a flick on a touchpad carries on after the lift, and a wheel or a click stops it" {
    var w: Window = .{ .gpa = testing.allocator, .display = undefined, .width = 100, .height = 100 };
    const v = c.WL_POINTER_AXIS_VERTICAL_SCROLL;
    // Five frames of two fingers, 10 units 10 ms apart, as sway sends them.
    for (0..5) |i| {
        ptrAxisSource(&w, null, c.WL_POINTER_AXIS_SOURCE_FINGER);
        ptrAxis(&w, null, 1000 + @as(u32, @intCast(i)) * 10, v, 10 * 256);
        ptrFrame(&w, null);
    }
    ptrAxisSource(&w, null, c.WL_POINTER_AXIS_SOURCE_FINGER);
    ptrAxisStop(&w, null, 1045, v);
    ptrFrame(&w, null);
    try testing.expect(w.flinging());
    // The fingers' own distance first, then more as time passes.
    try testing.expect(w.takeScroll().y >= 50);
    // A wheel's notch stops it.
    ptrAxisSource(&w, null, c.WL_POINTER_AXIS_SOURCE_WHEEL);
    ptrAxis(&w, null, 2000, v, 15 * 256);
    ptrFrame(&w, null);
    try testing.expect(!w.flinging());
    _ = w.takeScroll();

    for (0..5) |i| {
        ptrAxisSource(&w, null, c.WL_POINTER_AXIS_SOURCE_FINGER);
        ptrAxis(&w, null, 3000 + @as(u32, @intCast(i)) * 10, v, 10 * 256);
        ptrFrame(&w, null);
    }
    ptrAxisStop(&w, null, 3045, v);
    try testing.expect(w.flinging());
    // So does a press of any button; only the left one is a click.
    ptrButton(&w, null, 0, 4000, 0x111, c.WL_POINTER_BUTTON_STATE_PRESSED);
    try testing.expect(!w.flinging());
    // A frame with no source neither samples nor stops anything.
    ptrAxis(&w, null, 5000, v, 10 * 256);
    try testing.expectEqual(@as(usize, 0), w.kinetic.count);
}

test "a cursor is named by the CSS name a theme is asked for first" {
    // The protocol's numbers, from cursor-shape-v1.xml, and the names it
    // gives them: what the compositor looks up for a named shape is what
    // the window reads from the theme when it attaches the image instead.
    try testing.expectEqual(@as(u32, 1), shapeOf(.arrow));
    try testing.expectEqualStrings("default", std.mem.span(cursorNames(.arrow)[0]));
    try testing.expectEqual(@as(u32, 9), shapeOf(.text));
    try testing.expectEqualStrings("text", std.mem.span(cursorNames(.text)[0]));
}

test "the buffer scale is the largest of the outputs the surface is on" {
    const o = struct {
        fn at(scale: u32, entered: bool) Output {
            return .{ .proxy = null, .global = 0, .scale = scale, .entered = entered };
        }
    }.at;
    try testing.expectEqual(@as(u32, 1), bufferScale(&.{}));
    // On none yet: the largest there is, as the guess for the first frame.
    try testing.expectEqual(@as(u32, 2), bufferScale(&.{ o(1, false), o(2, false) }));
    // On the scale-1 monitor only: one, though a scale-2 monitor exists.
    try testing.expectEqual(@as(u32, 1), bufferScale(&.{ o(1, true), o(2, false) }));
    // Across both: the sharper.
    try testing.expectEqual(@as(u32, 2), bufferScale(&.{ o(1, true), o(2, true) }));
}

test "a scale arrives at done, and moving between outputs is a resize" {
    // The listeners as a compositor drives them, with made-up proxies: they
    // are compared and never called through, and with no surface and no
    // pointer nothing is sent.
    var w: Window = .{ .gpa = testing.allocator, .display = undefined, .width = 100, .height = 80 };
    const a: *c.struct_wl_output = @ptrFromInt(0x1000);
    const b: *c.struct_wl_output = @ptrFromInt(0x2000);
    w.outputs[0] = .{ .proxy = a, .global = 7 };
    w.outputs[1] = .{ .proxy = b, .global = 8 };
    w.output_count = 2;

    outScale(&w, b, 2);
    // Not yet: `scale` waits for `done`.
    try testing.expectEqual(@as(f32, 1), w.scale);
    outDone(&w, a);
    outDone(&w, b);
    // Before the window is configured the guess is taken quietly.
    try testing.expectEqual(@as(f32, 2), w.scale);
    try testing.expect(!w.resized);
    try testing.expectEqual(@as(u32, 200), w.pixelWidth());

    w.configured = true;
    // The compositor puts it on the scale-1 monitor: the guess was wrong.
    surfEnter(&w, null, a);
    try testing.expectEqual(@as(f32, 1), w.scale);
    try testing.expect(w.resized);
    w.resized = false;
    // Dragged until it spans both, then onto the second alone.
    surfEnter(&w, null, b);
    try testing.expectEqual(@as(f32, 2), w.scale);
    surfLeave(&w, null, a);
    try testing.expectEqual(@as(f32, 2), w.scale);
    try testing.expectEqual(@as(u32, 2), w.scale_changes);
    // And that monitor unplugged: back to the guess over what is left. Its
    // made-up proxy is taken away first, since removal destroys it.
    w.outputs[1].proxy = null;
    regRemove(&w, null, 8);
    try testing.expectEqual(@as(usize, 1), w.output_count);
    try testing.expectEqual(@as(f32, 1), w.scale);
    try testing.expectEqual(@as(u32, 80), w.pixelHeight());
}

test "a fractional scale is believed over the whole numbers, and only with a viewport" {
    const outs = [_]Output{.{ .proxy = null, .global = 0, .scale = 2, .entered = true }};
    // sway at 1.5: the outputs and preferred_buffer_scale both say 2, the
    // fractional scale 180.
    const frac = surfaceScale(&outs, 2, 180, true);
    try testing.expectEqual(@as(u32, 180), frac.n120);
    try testing.expectEqual(@as(u32, 1), frac.buffer);
    try testing.expectEqual(ScaleSource.fractional, frac.source);
    // No viewport, so no way to draw 1.5: the whole number, as a buffer scale.
    const whole = surfaceScale(&outs, 2, 180, false);
    try testing.expectEqual(@as(u32, 240), whole.n120);
    try testing.expectEqual(@as(u32, 2), whole.buffer);
    try testing.expectEqual(ScaleSource.preferred, whole.source);
    // Before the fractional scale arrives: the guess, through the viewport.
    const guess = surfaceScale(&outs, 0, 0, true);
    try testing.expectEqual(@as(u32, 240), guess.n120);
    try testing.expectEqual(@as(u32, 1), guess.buffer);
    try testing.expectEqual(ScaleSource.outputs, guess.source);
    // preferred_buffer_scale over the outputs, where they disagree.
    try testing.expectEqual(@as(u32, 120), surfaceScale(&outs, 1, 0, false).n120);
}

test "a buffer is the surface size times the scale, rounded half away from zero" {
    try testing.expectEqual(@as(u32, 1920), pixelsAt(1280, 180));
    // 747 * 1.5 = 1120.5
    try testing.expectEqual(@as(u32, 1121), pixelsAt(747, 180));
    // 1097 * 1.75 = 1919.75
    try testing.expectEqual(@as(u32, 1920), pixelsAt(1097, 210));
    try testing.expectEqual(@as(u32, 1800), pixelsAt(900, 240));
    try testing.expectEqual(@as(u32, 900), pixelsAt(900, 120));
}

test "a fractional scale through the listener is a resize, and a viewport keeps the buffer scale at one" {
    var w: Window = .{ .gpa = testing.allocator, .display = undefined, .width = 1280, .height = 720 };
    // A made-up viewport: with no surface, nothing is sent through it.
    w.viewport = @ptrFromInt(0x3000);
    w.scale_120 = 240;
    w.scale = 2;
    w.configured = true;
    fracPreferred(&w, null, 180);
    try testing.expectEqual(@as(f32, 1.5), w.scale);
    try testing.expectEqual(@as(u32, 1), w.buffer_scale);
    try testing.expectEqual(ScaleSource.fractional, w.scale_source);
    try testing.expect(w.resized);
    try testing.expectEqual(@as(u32, 1), w.scale_changes);
    try testing.expectEqual(@as(u32, 1920), w.pixelWidth());
    try testing.expectEqual(@as(u32, 1080), w.pixelHeight());
    // The same scale again changes nothing.
    w.resized = false;
    fracPreferred(&w, null, 180);
    try testing.expect(!w.resized);
}

test "a letter key produces text and a base character" {
    var km = try Keymap.open();
    defer km.close();

    const ev = km.press(KEY_A);
    try testing.expectEqual(ui.Key.none, ev.key);
    try testing.expectEqualStrings("a", ev.text());
    try testing.expectEqual(@as(u21, 'a'), ev.base);
    try testing.expect(!ev.mods.shift);
}

test "shift changes the text but not the base character" {
    var km = try Keymap.open();
    defer km.close();

    km.hold(KEY_LEFTSHIFT);
    const ev = km.press(KEY_A);
    try testing.expectEqualStrings("A", ev.text());
    // The accelerator table has to still see this as the A key.
    try testing.expectEqual(@as(u21, 'a'), ev.base);
    try testing.expect(ev.mods.shift);

    km.release(KEY_LEFTSHIFT);
    try testing.expect(!km.press(KEY_A).mods.shift);
}

test "ctrl produces no text and still identifies the key" {
    var km = try Keymap.open();
    defer km.close();

    km.hold(KEY_LEFTCTRL);
    const ev = km.press(KEY_S);
    // This is the whole reason `base` exists: xkb's text for Ctrl+S is the
    // control character 0x13, which is dropped, and without `base` there
    // would be nothing left to match an accelerator against.
    try testing.expectEqualStrings("", ev.text());
    try testing.expectEqual(@as(u21, 's'), ev.base);
    try testing.expect(ev.mods.ctrl);
    try testing.expect(ev.mods.anyAccel());
}

test "named keys arrive named and carry no text" {
    var km = try Keymap.open();
    defer km.close();

    // Each of these has a control character as its xkb text -- `\x08`, `\r`,
    // `\t`, `\x1b` -- and every one of them would end up in the document if
    // the control-character filter were not there.
    const cases = [_]struct { scan: u32, key: ui.Key }{
        .{ .scan = KEY_BACKSPACE, .key = .backspace },
        .{ .scan = KEY_ENTER, .key = .enter },
        .{ .scan = KEY_TAB, .key = .tab },
        .{ .scan = KEY_ESC, .key = .escape },
        .{ .scan = KEY_LEFT, .key = .left },
        .{ .scan = KEY_HOME, .key = .home },
        .{ .scan = KEY_DELETE, .key = .delete },
    };
    for (cases) |case| {
        const ev = km.press(case.scan);
        try testing.expectEqual(case.key, ev.key);
        try testing.expectEqualStrings("", ev.text());
    }
}

test "the evdev-to-xkb offset is the one being applied" {
    var km = try Keymap.open();
    defer km.close();

    // If the offset were missing this would still produce *some* character,
    // which is why the test names the expected one rather than checking that
    // the text is non-empty.
    try testing.expectEqualStrings("a", km.press(KEY_A).text());
    try testing.expectEqualStrings("s", km.press(KEY_S).text());

    // And here is what missing it actually does, pinned rather than asserted
    // in prose: xkb keycode 30 is evdev 22, which is the U key. A keyboard
    // without the offset is not broken, it is shifted -- every key types a
    // different letter, consistently, which is the kind of wrong that gets
    // blamed on the layout.
    const no_offset = buildEvent(km.state, km.map, KEY_A);
    try testing.expectEqualStrings("u", no_offset.text());
}

test "alt is reported and is an accelerator modifier" {
    var km = try Keymap.open();
    defer km.close();

    km.hold(KEY_LEFTALT);
    const ev = km.press(KEY_A);
    try testing.expect(ev.mods.alt);
    try testing.expect(ev.mods.anyAccel());
    km.release(KEY_LEFTALT);
}

test "a keystroke goes through editing into a document" {
    // The two halves joined: a scancode in, a document with text in it out.
    // Neither module can be asked this question alone, and it is the question
    // the whole slice exists to answer.
    var km = try Keymap.open();
    defer km.close();

    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();

    km.hold(KEY_LEFTSHIFT);
    _ = try ui.editing.apply(&doc, km.press(KEY_A), .{});
    km.release(KEY_LEFTSHIFT);
    _ = try ui.editing.apply(&doc, km.press(KEY_S), .{});
    try testing.expectEqualStrings("As", doc.text());

    _ = try ui.editing.apply(&doc, km.press(KEY_BACKSPACE), .{});
    try testing.expectEqualStrings("A", doc.text());

    // And Ctrl+S, which a text field must not type.
    km.hold(KEY_LEFTCTRL);
    const saved = try ui.editing.apply(&doc, km.press(KEY_S), .{});
    km.release(KEY_LEFTCTRL);
    try testing.expect(!saved.handled);
    try testing.expectEqualStrings("A", doc.text());
}

// --------------------------------------------------- the input-method events
//
// `Pending` plus `shouldResync` is the whole protocol state machine with the
// libwayland calls taken out, so these drive it the way a compositor would and
// assert on the document that comes out. This is spike B's self test, which
// exists because ibus-bamboo in its default input mode keeps a whole syllable
// in the preedit and never sends `delete_surrounding_text` at all -- so no
// amount of typing reaches the half of this that corrupts text when it is
// wrong.

/// One `done`: the pending state as the five events left it, applied.
fn deliver(p: *Pending, doc: *ui.Document, stale: bool) !struct {
    result: ui.input_method.Result,
    resync: bool,
} {
    defer p.reset();
    const r = try ui.input_method.apply(doc, p.change());
    return .{ .result = r, .resync = shouldResync(r, stale) };
}

test "a preedit is accumulated and applied only on done" {
    var p: Pending = .{};
    defer p.deinit(testing.allocator);
    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();

    // Three preedit events before a done, which is what an input method sends
    // while a syllable is being built. Only the last survives.
    p.setPreedit(testing.allocator, "a", 1, 1);
    p.setPreedit(testing.allocator, "ă", 2, 2);
    p.setPreedit(testing.allocator, "ắ", 3, 3);
    try testing.expectEqualStrings("", doc.text());

    const d = try deliver(&p, &doc, false);
    try testing.expectEqualStrings("", doc.text());
    try testing.expectEqualStrings("ắ", doc.preedit.items);
    try testing.expect(d.result.preedit_changed);
    try testing.expect(!d.resync);
}

test "a preedit change asks for no resync and a commit asks for exactly one" {
    var p: Pending = .{};
    defer p.deinit(testing.allocator);
    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();

    p.setPreedit(testing.allocator, "tieengs", 7, 7);
    try testing.expect(!(try deliver(&p, &doc, false)).resync);

    p.setCommit(testing.allocator, "tiếng");
    p.setPreedit(testing.allocator, "", -1, -1);
    const d = try deliver(&p, &doc, false);
    try testing.expect(d.resync);
    try testing.expectEqualStrings("tiếng", doc.text());

    // And the `done` that the resync's own commit provokes carries nothing,
    // so it does not resync again. That is what makes the rule terminate
    // rather than merely slow the loop down.
    try testing.expect(!(try deliver(&p, &doc, false)).resync);
}

test "a stale done is applied but not answered" {
    var p: Pending = .{};
    defer p.deinit(testing.allocator);
    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();

    p.setCommit(testing.allocator, "ắ");
    const d = try deliver(&p, &doc, true);
    try testing.expectEqualStrings("ắ", doc.text());
    try testing.expect(d.result.document_changed);
    // Applied, because the text is real; unanswered, because a commit of ours
    // is already in flight and will produce its own `done`.
    try testing.expect(!d.resync);
}

test "delete_surrounding_text and commit_string in one done are the Telex case" {
    var p: Pending = .{};
    defer p.deinit(testing.allocator);
    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();
    _ = try doc.insert(.application, "a");

    // bamboo input mode 2: delete what is already committed, then commit the
    // replacement, in one `done`. One byte out, two bytes in.
    p.delete_before = 1;
    p.setCommit(testing.allocator, "ă");
    _ = try deliver(&p, &doc, false);
    try testing.expectEqualStrings("ă", doc.text());
}

test "a null string is an event that arrived carrying nothing" {
    var p: Pending = .{};
    defer p.deinit(testing.allocator);
    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();
    _ = try doc.insert(.application, "x");

    // `tiPreedit` turns a null pointer into an empty slice, which still means
    // "there is a preedit event and it is empty" -- different from no event,
    // and the difference is whether a live preedit gets cleared.
    p.setPreedit(testing.allocator, "abc", 3, 3);
    _ = try deliver(&p, &doc, false);
    try testing.expectEqualStrings("abc", doc.preedit.items);

    p.setPreedit(testing.allocator, "", -1, -1);
    _ = try deliver(&p, &doc, false);
    try testing.expectEqualStrings("", doc.preedit.items);
    try testing.expect(!doc.composition_active);
    try testing.expectEqualStrings("x", doc.text());
}

test "the preedit caret survives the round trip from the protocol's -1" {
    var p: Pending = .{};
    defer p.deinit(testing.allocator);
    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();

    p.setPreedit(testing.allocator, "ếng", -1, -1);
    _ = try deliver(&p, &doc, false);
    try testing.expectEqual(@as(?usize, null), doc.displayCaret());

    p.setPreedit(testing.allocator, "ếng", 3, 3);
    _ = try deliver(&p, &doc, false);
    try testing.expectEqual(@as(?usize, 3), doc.displayCaret());
}

test "surrounding text follows the document and never carries the preedit" {
    var p: Pending = .{};
    defer p.deinit(testing.allocator);
    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();
    _ = try doc.insert(.application, "tiếng ");

    p.setPreedit(testing.allocator, "Vieejt", 6, 6);
    _ = try deliver(&p, &doc, false);
    const before = ui.input_method.surrounding(&doc, ui.input_method.max_surrounding);
    try testing.expectEqualStrings("tiếng ", before.text);

    p.setCommit(testing.allocator, "Việt");
    p.setPreedit(testing.allocator, "", -1, -1);
    _ = try deliver(&p, &doc, false);
    const after = ui.input_method.surrounding(&doc, ui.input_method.max_surrounding);
    try testing.expectEqualStrings("tiếng Việt", after.text);
    try testing.expectEqual(@as(u32, "tiếng Việt".len), after.cursor);
}

test "a preedit the widget focus left behind is dropped, not kept" {
    var p: Pending = .{};
    defer p.deinit(testing.allocator);
    var doc = ui.Document.init(testing.allocator);
    defer doc.deinit();

    // A composition in progress, as ibus-bamboo opens on the first letter of
    // a syllable: the document is still empty and the preedit holds it.
    p.setPreedit(testing.allocator, "x", 1, 1);
    _ = try deliver(&p, &doc, false);
    try testing.expectEqualStrings("", doc.text());
    try testing.expectEqualStrings("x", doc.preedit.items);
    try testing.expect(doc.composition_active);

    // Focus moves to something that is not a text field. The input method is
    // no longer attached to this document, so the preedit it owned goes with
    // it -- otherwise the field draws provisional text nothing can commit and
    // refuses every click for as long as it is there.
    try testing.expect(dropOrphanedPreedit(&doc));
    try testing.expectEqualStrings("", doc.preedit.items);
    try testing.expect(!doc.composition_active);
    // The document itself is untouched: a preedit was never in it, so
    // dropping one commits nothing and deletes nothing.
    try testing.expectEqualStrings("", doc.text());

    // And it is only news once: a second call has nothing to drop, so the
    // caller is not told to reshape a field that did not change.
    try testing.expect(!dropOrphanedPreedit(&doc));
    try testing.expect(!dropOrphanedPreedit(null));
}
