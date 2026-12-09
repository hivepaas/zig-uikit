//! The demo interface in a real window, on the GPU.
//!
//! The point of this program is a counter. Move the pointer over the list and
//! the row under it highlights; resize the window and the layout recomputes.
//! When it exits it reports how many frames did any layout work at all, which
//! is the claim the whole toolkit is built on, observed on a running
//! application rather than in a benchmark harness:
//!
//!   - hovering changes `Paint`, so it does no layout work and no allocation
//!   - resizing changes the viewport, so it does a full layout
//!   - a frame where the pointer did not move does nothing on the CPU at all,
//!     and the scene build returns after one integer comparison
//!
//! The third text field is typeable, by the keyboard and by an input method.
//! Keystrokes arrive as `ui.KeyEvent`s in the window's queue and
//! `ui.editing.apply` turns them into edits on a `Document`; a composition
//! arrives as `zwp_text_input_v3` events that the window applies to the same
//! document. Either way `demo.refreshEditable` reshapes the line, underlines
//! whatever is provisional and moves the caret. That path is the one thing in this program that is NOT free on an
//! unchanged frame, and the counters say what it costs.
//!
//! Frame pacing comes from FIFO present, so the loop runs at the display's
//! refresh rate without a sleep anywhere in it.

const std = @import("std");
const ui = @import("zig-uikit");
const vk = @import("zig-uikit-vulkan");
const wl = @import("zig-uikit-wayland");
const atspi = @import("zig-uikit-atspi");
const rfb = @import("rfb.zig");
const mutter = @import("mutter.zig");
const screencopy = @import("screencopy.zig");
const virtual_input = @import("virtual_input.zig");
const VirtualInput = virtual_input.VirtualInput;
const demo = @import("demo.zig");

const bg = ui.Color.hex(0x1E1F22);
const hover_tint = demo.hover_tint;

/// Compares the frame the compositor was actually given against the software
/// reference, and writes it out.
///
/// The offscreen comparison in `gpu_demo.zig` cannot do this: it never touches
/// a swapchain, so it says nothing about the surface format, the extent or the
/// channel order. Those are exactly the things that go wrong once a window is
/// involved, and they go wrong in ways that look like a palette mistake rather
/// than a crash.
fn checkPresentedFrame(
    gpa: std.mem.Allocator,
    swapchain: *vk.Swapchain,
    scene: *const ui.Scene,
    atlas: ui.AtlasView,
    t: *const ui.Tree,
    /// Where to write the magnified crop of the editable field, or null for
    /// none. Only under `--type`, so that the committed images are of a field
    /// something actually happened to and a plain `--capture` does not quietly
    /// replace them with untouched ones.
    crop: ?[]const u8,
) !void {
    const w = swapchain.extent.width;
    const h = swapchain.extent.height;

    const rgba = try swapchain.captureRgba(gpa);
    defer gpa.free(rgba);

    var reference = try ui.Framebuffer.init(gpa, w, h);
    defer reference.deinit();
    reference.clear(bg);
    // The same scene scaled the way the vertex shader scales it. `scaled`
    // checks that every glyph sits on the device grid at its texel size,
    // which shaping at the buffer scale guarantees.
    for (scene.items()) |q| ui.raster.drawQuad(&reference, q.scaled(swapchain.scale), atlas);

    var worst: u32 = 0;
    for (0..@as(usize, w) * h) |i| {
        for (0..3) |ch| {
            const a = rgba[i * 4 + ch];
            const b = reference.px[i * 4 + ch];
            const d: u32 = if (a > b) a - b else b - a;
            worst = @max(worst, d);
        }
    }

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var fb: ui.Framebuffer = .{ .gpa = gpa, .w = w, .h = h, .px = rgba };
    try fb.writePng(io, "docs/demo-window.png");

    // And a magnified crop of the editable field, out of the same frame the
    // compositor was handed. The caret is one pixel wide; in a 900x560
    // screenshot it is a claim nobody can check.
    if (crop) |path| if (demo.editable) |ed| {
        // In layout units, and the frame is in pixels. At a scale of two
        // the frame is already twice the size, so it is magnified less.
        const s = swapchain.scale;
        const b = t.bounds(ed.box);
        try demo.writeCrop(gpa, io, &fb, .{
            .x = b.x * s,
            .y = (b.y - 30) * s,
            .w = @min(b.w, 420) * s,
            .h = (b.h + 30) * s,
        }, @max(1, 3 / @as(u32, @intFromFloat(s))), path);
        std.debug.print("wrote {s}\n", .{path});
    };
    std.debug.print(
        "presented frame vs software reference, {d}x{d} pixels at scale {d}: largest channel difference {d}\nwrote docs/demo-window.png\n\n",
        .{ w, h, swapchain.scale, worst },
    );
    if (max_difference) |most| if (worst > most) {
        std.debug.print("that is more than --max-difference {d}\n", .{most});
        return error.PresentedFrameDiffers;
    };
}

/// `--max-difference`: the most a presented frame may differ from the
/// software reference, or null to report the difference without judging it.
var max_difference: ?u32 = null;

/// The compositor's own picture, read back over VNC, against the frame this
/// window presented: what the compositor did with the buffer -- at which
/// scale it took it, where it put it -- rather than what was in it.
fn compareWithCompositor(gpa: std.mem.Allocator, swapchain: *const vk.Swapchain, v: *rfb.Client) !void {
    // The frame was just presented; give the compositor a repaint to show it.
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 200 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&ts, &ts);
    const ours = try swapchain.captureRgba(gpa);
    defer gpa.free(ours);
    const theirs = try v.readFrame(gpa);
    defer gpa.free(theirs);

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var fb: ui.Framebuffer = .{ .gpa = gpa, .w = v.width, .h = v.height, .px = theirs };
    try fb.writePng(io, "compositor-frame.png");

    const w = swapchain.extent.width;
    const h = swapchain.extent.height;
    // Weston 14.0.2's VNC backend makes its picture the output's size in
    // surface units, not pixels: at scale 2 a 900x560 picture of an
    // 1800x1120 output, which is its top-left quarter, pixel for pixel. That
    // quarter is still a fair test of what the compositor did with the
    // buffer -- taken at scale 1 it would show a quarter of that, doubled --
    // so it is compared with the same quarter of the frame.
    const s: u32 = @intFromFloat(swapchain.scale);
    const whole = v.width == w and v.height == h;
    const quarter = s > 1 and v.width * s == w and v.height * s == h;
    if (!whole and !quarter) {
        std.debug.print("the compositor's picture is {d}x{d} and the presented frame {d}x{d}\n", .{ v.width, v.height, w, h });
        return error.CompositorPictureDiffers;
    }
    const worst, const differ = diffTopLeft(ours, w, theirs, v.width, v.height);
    std.debug.print("the compositor's picture over VNC, {d}x{d}{s}: largest channel difference {d} from the presented frame, {d} pixels differ\n", .{
        v.width,                                                                                        v.height,
        if (quarter) ", the top-left of the output (Weston's VNC picture is in surface units)" else "", worst,
        differ,
    });
    if (worst > 0) return error.CompositorPictureDiffers;
}

/// The largest channel difference, and the number of pixels with any, over
/// the `tw` x `th` top-left of `ours` (rows `ow` wide) against `theirs`.
fn diffTopLeft(ours: []const u8, ow: usize, theirs: []const u8, tw: usize, th: usize) struct { u32, usize } {
    var worst: u32 = 0;
    var differ: usize = 0;
    for (0..th) |y| for (0..tw) |x| {
        const at_ours = (y * ow + x) * 4;
        const at_theirs = (y * tw + x) * 4;
        var px_worst: u32 = 0;
        for (0..3) |ch| {
            const a = ours[at_ours + ch];
            const b = theirs[at_theirs + ch];
            px_worst = @max(px_worst, if (a > b) a - b else b - a);
        }
        worst = @max(worst, px_worst);
        if (px_worst > 0) differ += 1;
    };
    return .{ worst, differ };
}

/// The compositor's picture of the output, through ext-image-copy-capture,
/// against the frame presented. The window is the only one on the output and
/// fills it, so the two are the same size exactly when the buffer is the
/// output's pixels -- and the same picture exactly when the compositor
/// copied the buffer rather than resampling it. At 1.5 with a fractional
/// scale both hold; drawn at 2 instead (`--no-fractional`), the buffer is a
/// third larger than the output and what is shown is a shrunk copy.
///
/// Returns false, having failed nothing, when the scale changed while the two
/// pictures were taken: the compositor then shows the old buffer at the new
/// scale until the window draws one, and the two cannot be compared. The
/// window is checked again at the new scale, as after any change.
fn compareWithScreencopy(gpa: std.mem.Allocator, swapchain: *const vk.Swapchain, win: *wl.Window) !bool {
    const changes = win.scale_changes;
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 200 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&ts, &ts);
    const ours = try swapchain.captureRgba(gpa);
    defer gpa.free(ours);
    const pic = try screencopy.captureFirstOutput(gpa);
    defer gpa.free(pic.rgba);
    // Anything the compositor sent the window up to the capture is in by the
    // end of this round trip: a new scale goes out with the output's change.
    _ = @import("vk").wl_display_roundtrip(win.display);
    if (win.scale_changes != changes) {
        std.debug.print("the scale changed to {d} while the compositor's picture was taken; checked again at it\n", .{win.scale});
        return false;
    }

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var fb: ui.Framebuffer = .{ .gpa = gpa, .w = pic.width, .h = pic.height, .px = pic.rgba };
    try fb.writePng(io, "compositor-frame.png");

    const w = swapchain.extent.width;
    const h = swapchain.extent.height;
    std.debug.print("the compositor's picture of the output, {d}x{d}; the frame presented at scale {d} ({s}), {d}x{d}", .{
        pic.width, pic.height, win.scale, @tagName(win.scale_source), w, h,
    });
    if (pic.width != w or pic.height != h) {
        std.debug.print(" -- not the same size, so the compositor resampled it\n", .{});
        return error.CompositorPictureDiffers;
    }
    const worst, const differ = diffTopLeft(ours, w, pic.rgba, w, h);
    std.debug.print(": largest channel difference {d}, {d} pixels differ\n", .{ worst, differ });
    if (worst > 0) return error.CompositorPictureDiffers;
    return true;
}

/// The pointer brought onto the window, at the window's scale, and the image
/// the compositor shows for it against the one the window attached: read at
/// the theme's size times the scale and attached at that buffer scale. A
/// point near the top left, which Weston's VNC picture covers at any scale.
fn cursorAtScale(win: *wl.Window, driver: *Driver, v: *rfb.Client) !void {
    try driver.move(.{ .x = 100, .y = 40 });
    // The window attaches on `enter`, from the listener, so pumping it is
    // all it takes; then a moment for the compositor to repaint.
    for (0..100) |_| {
        win.pump();
        if (win.cursor_shown != null) break;
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&ts, &ts);
    }
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 200 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&ts, &ts);
    const img = win.cursor_image;
    const shown = try v.pollCursor();
    // `set_cursor` takes the hot spot in surface units -- the image's, in
    // pixels, divided by the buffer scale -- and Weston's VNC backend passes
    // it on as it was given, beside an image it sends in pixels. So that is
    // what it is compared with: at scale 2, a 48-pixel image hot at (3,1).
    const hx = img.hotspot_x / img.scale;
    const hy = img.hotspot_y / img.scale;
    const ok = if (shown) |sh|
        sh.width == img.width and sh.height == img.height and sh.hotspot_x == hx and sh.hotspot_y == hy
    else
        false;
    std.debug.print("the cursor at scale {d}: \"{s}\" {d}x{d} pixels, attached at buffer scale {d}, hot at ({d},{d}) in surface units; the compositor shows ", .{
        win.scale, img.name, img.width, img.height, img.scale, hx, hy,
    });
    if (shown) |sh|
        std.debug.print("{d}x{d} hot at ({d},{d})", .{ sh.width, sh.height, sh.hotspot_x, sh.hotspot_y })
    else
        std.debug.print("no cursor", .{});
    std.debug.print(" -- {s}\n", .{if (ok) "ok" else "WRONG"});
    if (!ok) return error.CursorDiffers;
}

/// A scripted sequence of keystrokes, for `--type`.
///
/// It exists for the same reason `--sweep` does: the per-keystroke cost is the
/// claim this field is making, and a human typing is not a measurement. What
/// it covers is chosen rather than arbitrary -- multi-byte insertion, deletion
/// of a character whose bytes are not one, word movement across a Vietnamese
/// syllable, and typing over a selection -- so a pass means those four things
/// work and not just that the queue drains.
fn typeScript(gpa: std.mem.Allocator) ![]ui.KeyEvent {
    var list: std.ArrayList(ui.KeyEvent) = .empty;
    const ctrl: ui.Mods = .{ .ctrl = true };
    const shift: ui.Mods = .{ .shift = true };

    // Typed one character at a time, as a keyboard delivers it.
    var it = (std.unicode.Utf8View.init(" — thử xoá và chọn") catch unreachable).iterator();
    while (it.nextCodepointSlice()) |ch| try list.append(gpa, ui.KeyEvent.typed(ch));

    // Four characters back off the end; the last of them is multi-byte.
    for (0..4) |_| try list.append(gpa, ui.KeyEvent.named(.backspace));
    // Down and back up: the field wraps, so these have a second line to move
    // between, and the column has to survive the round trip.
    try list.append(gpa, ui.KeyEvent.named(.down));
    try list.append(gpa, ui.KeyEvent.named(.up));

    // To the start, one word in, then select to the end and type over it.
    try list.append(gpa, ui.KeyEvent.named(.home));
    try list.append(gpa, ui.KeyEvent.named(.right).withMods(ctrl));
    try list.append(gpa, ui.KeyEvent.named(.right).withMods(ctrl));
    try list.append(gpa, ui.KeyEvent.named(.end).withMods(shift));
    try list.append(gpa, ui.KeyEvent.typed("X"));
    try list.append(gpa, ui.KeyEvent.named(.backspace).withMods(ctrl));
    // And the vertical pair again from the end, which is where the lines are
    // uneven and a caret without a goal column would drift.
    try list.append(gpa, ui.KeyEvent.named(.end).withMods(ctrl));
    try list.append(gpa, ui.KeyEvent.named(.up));
    try list.append(gpa, ui.KeyEvent.named(.down));
    return list.toOwnedSlice(gpa);
}

/// A composition, as ibus-bamboo sends one in its default input mode: the
/// whole syllable lives in the preedit and only the finished result is
/// committed.
///
/// Fed through `ui.input_method.apply` -- the same function `tiDone` calls --
/// so everything above the socket runs: the document keeps the preedit out of
/// its buffer, `displayText` splices it in at the caret, and the field
/// underlines the provisional range. What this cannot exercise is the
/// compositor and the input method themselves; those need a person typing.
const ime_script = [_]ui.input_method.Change{
    .{ .preedit = "V", .preedit_cursor = .{ .start = 1, .end = 1 } },
    .{ .preedit = "Vi", .preedit_cursor = .{ .start = 2, .end = 2 } },
    .{ .preedit = "Vie", .preedit_cursor = .{ .start = 3, .end = 3 } },
    .{ .preedit = "Viee", .preedit_cursor = .{ .start = 4, .end = 4 } },
    .{ .preedit = "Việ", .preedit_cursor = .{ .start = 4, .end = 4 } },
    .{ .preedit = "Việt", .preedit_cursor = .{ .start = 5, .end = 5 } },
    .{ .commit = "Việt", .preedit = "" },
};

/// What has keyboard focus -- the field or the button -- and the button the
/// pointer is pressing. The rules are `ui.focus`'s, with its default options,
/// which are GTK's: Tab stops at buttons, and a click focuses what it
/// presses. This is the demo carrying them out: the input method attached or
/// let go, the accessibility tree and the bus told, the ring painted.
const Focus = struct {
    win: *wl.Window,
    t: *ui.Tree,
    at: *ui.access.Tree,
    doc: *ui.Document,
    bridge: ?*atspi.Bridge,
    node: ui.access.NodeId,
    press: ui.focus.Press = .{},
    /// Control activations -- a button fired or a check box toggled -- by
    /// the pointer or by Space.
    activated: u32 = 0,

    const options: ui.focus.Options = .{};

    fn set(self: *Focus, n: ui.access.NodeId) void {
        if (n == self.node) return;
        self.node = n;
        self.at.setFocus(n);
        // The input method goes with the field. With the button focused there
        // is no text for it to compose into, and an input method left enabled
        // keeps composing from the keys it is sent -- the Mac version of this
        // found Telex holding state from keys meant for a button and later
        // eating a click. Disabled, so the compositor stops routing keys
        // through it at all.
        self.win.focusTextInput(if (n == demo.editable_node) self.doc else null);
        if (self.bridge) |b| b.focusChanged(n);
        self.paint();
    }

    fn paint(self: *Focus) void {
        demo.paintFocus(self.t, self.node, self.press);
    }

    /// A control was pressed -- by the pointer letting go over it, or by
    /// Space. What that *means* is the interface's: `demo.activate` toggles
    /// the check box and enables or disables the button it governs, and
    /// answers with the states those nodes had, which is exactly what the
    /// bridge turns into signals.
    ///
    /// Both are passed on without being filtered. `stateChanged` sends
    /// nothing when the difference between the two state sets is empty, so
    /// pressing the button -- which changes no state at all -- emits
    /// nothing here, and that gap is visible in a capture.
    fn activate(self: *Focus, n: ui.access.NodeId) void {
        self.activated += 1;
        const moved = demo.activate(self.t, n);
        if (self.bridge) |b| {
            if (moved.check_box) |was| b.stateChanged(demo.agree.?.node, was);
            if (moved.button) |was| b.stateChanged(demo.ok_button.?.node, was);
            // Two nodes again: the one that lost the choice and the one
            // that gained it. An empty difference sends nothing, so
            // choosing the one already chosen is silent without a check.
            if (moved.radio) |pair| for (pair) |m| b.stateChanged(m.node, m.state);
            // And the sidebar's pair, whose bit is `selected`.
            if (moved.list) |pair| for (pair) |m| b.stateChanged(m.node, m.state);
        }
        std.debug.print("pressed: \"{s}\"{s}\n", .{
            if (self.at.get(n)) |node| node.name else "?",
            if (moved.check_box) |_|
                (if (demo.agree.?.checked) " -- checked, the button is enabled" else " -- unchecked, the button is disabled")
            else
                "",
        });
        // The ring, the fill and the mark all follow from state this just
        // changed, and nothing else in the loop recomputes them.
        self.paint();
    }
};

/// `--focus`, in order: the Mac's script with GTK's rules, plus the click
/// counting Wayland leaves to the client. Each step's events go in through
/// `feedMotion`, `feedButton` and the key queue -- the functions the
/// listeners call -- so everything is exercised except the compositor
/// delivering them, which a headless Weston with no seat cannot do.
const focus_steps = [_][]const u8{
    "Tab moves focus into the sidebar, at the place that is selected",
    "Down moves to the next place and selects it, and types nothing",
    "Up goes back, and the place before it is selected again",
    "Tab leaves the sidebar in one go: nine places are one stop",
    "Space unchecks it, types no space, and disables the button it governs",
    "Tab skips the button it just disabled and reaches the radio group",
    "Tab leaves the group in one go: three choices are one stop",
    "a letter types into the field Tab reached that way",
    "Shift-Tab goes back into the radio group",
    "Shift-Tab again reaches the check box, past the button Tab skipped",
    "Space checks it again, and the button takes Tab once more",
    "Tab moves focus to the button, and the input method lets go of the field",
    "Space presses it, and types no space",
    "a letter with the button focused types nothing",
    "Tab moves into the radio group, at the one that is chosen",
    "Down chooses the next one and takes focus with it, and types nothing",
    "Up goes back to the one before it",
    "Shift-Tab goes back to the button",
    "Shift-Tab again to the check box",
    "Shift-Tab once more reaches the sidebar, at the place Up left selected",
    "Shift-Tab past the sidebar wraps to the field, and the input method has it again",
    "a letter types into it again",
    "a click on the button presses it and focuses it, as GTK does",
    "a press on the button let go off it presses nothing",
    "a click on a label leaves focus where it was",
    "a click on the check box's caption toggles it: the caption is the control",
    "a click on the button it disabled presses nothing and moves no focus",
    "a click on the check box enables the button again",
    "a click in the field focuses it and places the caret, in one click",
    "a click on the popover where it covers the field leaves the caret alone",
    "two clicks 100 ms apart select a word: counted here, not by the compositor",
    "a click 600 ms later is one click again",
    "a drag onto the next line selects across the break",
    "a click on a place selects it and focuses it, both at once",
    "a click on the place already selected moves nothing",
    "a click on a file row selects nothing and leaves focus where it was",
    "the pointer lights the place it is on, and the window tints nothing",
};

/// A point inside the character at byte `b` of the field, `frac` of the way
/// across it.
fn charPoint(t: *const ui.Tree, s: []const u8, b: usize, frac: f32) ui.Point {
    const n = std.unicode.utf8ByteSequenceLength(s[b]) catch 1;
    const r = demo.editableRangeRect(t, .{ .start = b, .end = b + n });
    return .{ .x = r.x + r.w * frac, .y = r.y + r.h / 2 };
}

/// The middle of a sidebar row, over its caption rather than its swatch. A
/// press there lands on what the caller put in the row, so it reaches the row
/// only by the walk `focus.choosesOnPress` does -- which is the half of a
/// click on a row that a unit test cannot tell apart from the easy case.
fn placePoint(t: *const ui.Tree, i: usize) ui.Point {
    const r = t.bounds(demo.nav_list.?.items[i].box);
    return .{ .x = r.x + r.w * 0.6, .y = r.y + r.h / 2 };
}

/// The middle of a file row, whose parts are each a node of their own.
fn filePoint(t: *const ui.Tree, i: usize) ui.Point {
    const r = t.bounds(demo.file_list.?.items[i].box);
    return .{ .x = r.x + r.w * 0.2, .y = r.y + r.h / 2 };
}

/// Where `--focus` puts its input: straight into the window's queues, as the
/// listeners would, or into the compositor, which decides where it goes and
/// sends it back as `wl_pointer` and `wl_keyboard` events -- with `--vnc`
/// through Weston's VNC backend, with `--virtual` through a virtual pointer
/// and keyboard (sway).
const Driver = struct {
    win: *wl.Window,
    vnc: ?*rfb.Client = null,
    virt: ?*VirtualInput = null,
    /// `--mutter`: the keys go through the compositor over its
    /// remote-desktop interface, and the pointer does not. Not a smaller
    /// `--virtual` -- a different compositor, and the only path with a real
    /// input method behind the keys. See `tools/mutter.zig`.
    rd: ?*mutter.Session = null,

    fn move(self: *Driver, p: ui.Point) !void {
        // VNC is in the output's pixels and layout is in surface units; the
        // compositor divides by the scale on the way back. The virtual
        // pointer is mapped onto the output layout, which is in surface
        // units already, so a point goes as it is at any scale.
        const s = self.win.scale;
        if (self.virt) |v| return v.moveTo(p.x, p.y, self.win.width, self.win.height);
        if (self.vnc) |v| {
            try v.move(p.x * s, p.y * s);
        } else {
            // The enter a compositor sends before any motion. Without it the
            // window holds `pointer_inside` false and the hover highlight
            // never asks what is under the pointer, so a hover step passes
            // under sway and fails fed straight into the queues -- which is
            // how this was found.
            self.win.feedPointerIn(p.x, p.y);
            self.win.feedMotion(p.x, p.y);
        }
    }

    /// `ms` is the time the window is given: by the direct path, and by the
    /// virtual pointer, whose events the client stamps. Through VNC the
    /// compositor stamps the event itself.
    fn button(self: *Driver, down: bool, ms: u32) !void {
        if (self.virt) |v| return v.button(down, ms);
        if (self.vnc) |v| try v.button(down) else self.win.feedButton(ms, down);
    }

    fn click(self: *Driver, p: ui.Point, ms: u32) !void {
        try self.move(p);
        try self.button(true, ms);
        try self.button(false, ms + 40);
    }

    /// A key, as the window's event or as what a VNC viewer sends: the
    /// keysym, or with Shift held the key codes, since Weston drops a Shift
    /// sent as a keysym (see `rfb.Client.key`).
    fn key(self: *Driver, ev: ui.KeyEvent, sym: u32) !void {
        if (self.virt) |vi| {
            const code: u32 = switch (sym) {
                rfb.keysym.tab => virtual_input.key.tab,
                rfb.keysym.up => virtual_input.key.up,
                rfb.keysym.down => virtual_input.key.down,
                ' ' => virtual_input.key.space,
                'x' => virtual_input.key.x,
                else => return error.NoKeyCodeForKey,
            };
            return vi.tap(code, ev.mods.shift);
        }
        if (self.rd) |rd| {
            // Mutter takes a keysym and finds the key itself, so no table
            // here. It injects into the session, which means the key goes to
            // whatever has keyboard focus -- not necessarily this window. A
            // script that typed into someone else's window would be a bug
            // with consequences outside this process, so it stops instead.
            // The virtual keyboard above needs no such check: it is the
            // window's own connection and sway sends it nowhere else.
            if (!self.win.focused) return error.WindowNotFocusedForInjection;
            if (ev.mods.shift) try rd.keysym(rfb.keysym.shift_l, true);
            try rd.keysym(sym, true);
            try rd.keysym(sym, false);
            if (ev.mods.shift) try rd.keysym(rfb.keysym.shift_l, false);
            return;
        }
        const v = self.vnc orelse return self.win.keys.push(ev);
        if (!ev.mods.shift) return v.tap(sym);
        const code = rfb.codeFor(sym) orelse return error.NoKeyCodeForShiftedKey;
        try v.keyCode(rfb.keycode.left_shift, rfb.keysym.shift_l, true);
        try v.keyCode(code, sym, true);
        try v.keyCode(code, sym, false);
        try v.keyCode(rfb.keycode.left_shift, rfb.keysym.shift_l, false);
    }

    /// Lets `ms` go by -- for real through the compositor, whose clock is
    /// the one the clicks are counted on. The direct path carries its times
    /// in the events and has nothing to wait for.
    fn wait(self: *Driver, ms: u64) void {
        if (self.vnc == null) return;
        var ts: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
        _ = std.c.nanosleep(&ts, &ts);
    }
};

/// `--scroll --virtual`: the wheel and a touchpad through the compositor,
/// each step checked by where the list is afterwards, by what the window was
/// sent, and by which box the wheel found under the pointer. The distances
/// are surface units at every scale, as the protocol says, so the expected
/// offsets are the same at 1.5 as at 1.
const WheelStep = struct {
    what: []const u8,
    over: enum { list, button } = .list,
    act: union(enum) {
        /// Notches down, 15 units each: libinput's figure for a mouse, and
        /// what sway passes on for one.
        wheel: i32,
        /// Notches to the right.
        sideways: i32,
        /// A touchpad's distances, `every_ms` apart, then its fingers
        /// lifted `rest_ms` after the last -- and, with `click`, a press
        /// straight after, which stops whatever fling the lift began.
        swipe: struct { d: []const f32, every_ms: u32 = 1, rest_ms: u32 = 1, click: bool = false },
    },
    /// The list's offset after the step, or null for the end of it.
    expect: ?f32,
    /// Its offset on the other axis.
    expect_x: f32 = 0,
    /// How near: a fling is summed over a frame-dependent number of steps
    /// in f32, so it arrives within a hundredth rather than exactly.
    within: f32 = 1e-4,
    /// The demo stopped a fling that had reached the end of the list.
    ends_fling: bool = false,
};

const notch: f32 = 15;
const wheel_steps = [_]WheelStep{
    .{ .what = "a notch of the wheel down, over the list", .act = .{ .wheel = 1 }, .expect = 15 },
    .{ .what = "three notches between two frames, added up", .act = .{ .wheel = 3 }, .expect = 60 },
    .{ .what = "a notch back up", .act = .{ .wheel = -1 }, .expect = 45 },
    // Down to a 256th of a unit, the smallest a wl_fixed holds; a
    // millisecond apart, which is fast, and held still before lifting, so
    // there is no fling.
    .{ .what = "two fingers on a touchpad, in fractions of a unit, held still, then lifted", .act = .{ .swipe = .{ .d = &.{ 2.5, 3.75, 0.25, 1.0 / 256.0 }, .rest_ms = 200 } }, .expect = 51.5 + 1.0 / 256.0 },
    .{ .what = "the wheel over the OK button, where nothing scrolls", .over = .button, .act = .{ .wheel = 2 }, .expect = 51.5 + 1.0 / 256.0 },
    // The list's rows are wider than it now, with a bar on the other axis.
    .{ .what = "sideways over the list, which scrolls it on the other axis", .act = .{ .sideways = 2 }, .expect = 51.5 + 1.0 / 256.0, .expect_x = 30 },
    .{ .what = "and sideways back", .act = .{ .sideways = -2 }, .expect = 51.5 + 1.0 / 256.0 },
    // 5 units every 10 ms is 500 a second at the lift, which carries on for
    // 0.325 s * (500 - 10): 159.25 units past the fingers' 25.
    .{ .what = "a flick, lifted while moving, which carries on", .act = .{ .swipe = .{ .d = &.{ 5, 5, 5, 5, 5 }, .every_ms = 10, .rest_ms = 5 } }, .expect = 51.5 + 1.0 / 256.0 + 25 + 159.25, .within = 0.01 },
    .{ .what = "a flick up, longer than the way back, which stops at the top", .act = .{ .swipe = .{ .d = &.{ -20, -20, -20, -20, -20 }, .every_ms = 10, .rest_ms = 5 } }, .expect = 0, .ends_fling = true },
    .{ .what = "the same flick down, fingers resting 80 ms before they lift: no fling", .act = .{ .swipe = .{ .d = &.{ 5, 5, 5, 5, 5 }, .every_ms = 10, .rest_ms = 80 } }, .expect = 25 },
    .{ .what = "a flick caught by a click before it could move", .act = .{ .swipe = .{ .d = &.{ 5, 5, 5, 5, 5 }, .every_ms = 10, .rest_ms = 5, .click = true } }, .expect = 50 },
    .{ .what = "far past the end", .act = .{ .wheel = 300 }, .expect = null },
    .{ .what = "and far back past the top", .act = .{ .wheel = -400 }, .expect = 0 },
};

/// `--cursor`, through the compositor: the Mac's script, less the step that
/// sets a cursor behind the window's back -- on Wayland nothing can, the image
/// is the client's while it has the pointer. Each step is checked three ways:
/// what the window decided, what it attached, and what the compositor shows,
/// read back over VNC with the cursor pseudo-encoding.
const CursorStep = struct {
    what: []const u8,
    expect: ui.Cursor,
    /// The element that must be highlighted, or contain the one that is.
    hover_in: ?enum { field, popover } = null,
};

const cursor_steps = [_]CursorStep{
    .{ .what = "the pointer over the field", .expect = .text, .hover_in = .field },
    .{ .what = "the pointer off it", .expect = .arrow },
    // Inside the field's rectangle, and on the popover painted over it.
    .{ .what = "the pointer on the popover, over the field", .expect = .arrow, .hover_in = .popover },
    // Pressed in the field and dragged onto the label above it: still
    // selecting, so still an I-beam.
    .{ .what = "a drag that began in the field, off it", .expect = .text },
    .{ .what = "the drag released", .expect = .arrow },
    .{ .what = "back over the field", .expect = .text, .hover_in = .field },
};

/// The cursor as the compositor paints it: the output captured with the
/// pointer and without, back to back, and the pixels that differ. `box` is
/// their bounding box in output pixels and `px` the picture with the pointer
/// inside it, so two footprints are the same cursor at the same place when
/// both are equal.
const Footprint = struct {
    x0: u32 = 0,
    y0: u32 = 0,
    x1: u32 = 0,
    y1: u32 = 0,
    differ: u32 = 0,
    px: []u8 = &.{},

    fn take(gpa: std.mem.Allocator) !Footprint {
        const a = try screencopy.captureFirstOutputWith(gpa, .{});
        defer gpa.free(a.rgba);
        const b = try screencopy.captureFirstOutputWith(gpa, .{ .cursor = true });
        defer gpa.free(b.rgba);
        if (a.width != b.width or a.height != b.height) return error.OutputChangedSize;
        var f: Footprint = .{ .x0 = a.width, .y0 = a.height };
        for (0..a.height) |y| for (0..a.width) |x| {
            const at = (y * a.width + x) * 4;
            if (std.mem.eql(u8, a.rgba[at..][0..3], b.rgba[at..][0..3])) continue;
            f.differ += 1;
            f.x0 = @min(f.x0, @as(u32, @intCast(x)));
            f.y0 = @min(f.y0, @as(u32, @intCast(y)));
            f.x1 = @max(f.x1, @as(u32, @intCast(x)) + 1);
            f.y1 = @max(f.y1, @as(u32, @intCast(y)) + 1);
        };
        if (f.differ == 0) return f;
        const w = f.x1 - f.x0;
        const h = f.y1 - f.y0;
        f.px = try gpa.alloc(u8, @as(usize, w) * h * 4);
        for (0..h) |dy| {
            const from = ((f.y0 + dy) * a.width + f.x0) * 4;
            @memcpy(f.px[dy * w * 4 ..][0 .. w * 4], b.rgba[from..][0 .. w * 4]);
        }
        return f;
    }

    fn deinit(self: *Footprint, gpa: std.mem.Allocator) void {
        gpa.free(self.px);
        self.* = .{};
    }

    fn same(self: Footprint, other: Footprint) bool {
        return self.differ > 0 and self.x0 == other.x0 and self.y0 == other.y0 and
            self.x1 == other.x1 and self.y1 == other.y1 and std.mem.eql(u8, self.px, other.px);
    }

    fn print(self: Footprint) void {
        if (self.differ == 0) return std.debug.print("no cursor", .{});
        std.debug.print("{d}x{d} at ({d},{d}), {d} pixels", .{ self.x1 - self.x0, self.y1 - self.y0, self.x0, self.y0, self.differ });
    }
};

/// Through the compositor, the pointer's position is the output's, so the
/// window has to be where layout is: at the origin, filling it, which is
/// what kiosk-shell does.
fn fillsTheOutput(win: *const wl.Window, v: *const rfb.Client) !void {
    if (v.width == win.pixelWidth() and v.height == win.pixelHeight()) return;
    std.debug.print("the window is {d}x{d} pixels and the output {d}x{d}: run Weston with kiosk-shell\n", .{ win.pixelWidth(), win.pixelHeight(), v.width, v.height });
    return error.WindowDoesNotFillTheOutput;
}

/// What the tree is laid out in: the surface's size, in surface units,
/// whatever the scale. Not the swapchain's size divided by the scale: at 1.5
/// a buffer is the surface size times the scale *rounded*, and dividing back
/// would lay a 747-unit window out at 747.33.
fn viewport(win: *const wl.Window) ui.Size {
    return .{ .w = @floatFromInt(win.width), .h = @floatFromInt(win.height) };
}

fn nowNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;

    // `--capture` presents a few frames, copies the one that was actually put
    // on the screen out of the swapchain, writes it and exits. It is how the
    // window path gets checked at all: the offscreen comparison says nothing
    // about the swapchain's format, extent or channel order.
    //
    // `--sweep` drives a synthetic pointer down the list for a fixed number of
    // frames and exits with the counters. It exists because the counters are
    // the point of this program and a human moving a mouse is not a
    // measurement.
    var capture = false;
    var sweep: u64 = 0;
    var type_test = false;
    var scroll_test: u64 = 0;
    var a11y_events = false;
    var focus_test = false;
    var cursor_test = false;
    var vnc = false;
    var use_mutter = false;
    var screencopy_check = false;
    var virtual = false;
    var cursor_shape_test = false;
    var cursor_shape = true;
    var fractional = true;
    var settle = true;
    var hold_ns: u64 = 0;
    const started_ns = nowNs();
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--capture")) capture = true;
        if (std.mem.eql(u8, a, "--sweep")) sweep = 180;
        // Scrolls the list a fixed number of steps, no pointer involved, and
        // reports what a step cost. `--sweep` is to hovering what this is to
        // the wheel: a human turning one is not a measurement.
        if (std.mem.eql(u8, a, "--scroll")) scroll_test = 200;
        // Feeds `typeScript` into the key queue, a keystroke every few frames,
        // and reports what each one cost.
        if (std.mem.eql(u8, a, "--type")) type_test = true;
        // Emits accessibility signals even with nothing listening, so they can
        // be captured with `dbus-monitor` on a machine with no screen reader.
        if (std.mem.eql(u8, a, "--a11y-events")) a11y_events = true;
        // Tab, Space and clicks, a step every few frames, each checked.
        if (std.mem.eql(u8, a, "--focus")) focus_test = true;
        // The pointer over the field and off it, and what the compositor
        // shows for each. Through VNC only: see `cursor_steps`.
        if (std.mem.eql(u8, a, "--cursor")) cursor_test = true;
        // With `--focus` or `--cursor`: the input goes through the
        // compositor, over VNC. Needs Weston's VNC backend and its user's
        // password; see README.
        if (std.mem.eql(u8, a, "--vnc")) vnc = true;
        // With `--focus`: the keys go through the compositor, over mutter's
        // remote-desktop interface -- a GNOME session instead of the VNC
        // path's Weston. The pointer stays direct; `tools/mutter.zig` says
        // why.
        if (std.mem.eql(u8, a, "--mutter")) use_mutter = true;
        // With `--capture`: the compositor's picture of the output, read
        // back through ext-image-copy-capture (sway has it), against the
        // frame presented.
        if (std.mem.eql(u8, a, "--screencopy")) screencopy_check = true;
        // Declines a fractional scale, so a 1.5 display is drawn at 2 and
        // shrunk by the compositor, which `--screencopy` then sees.
        if (std.mem.eql(u8, a, "--no-fractional")) fractional = false;
        // The pointer over the field and off it, on a compositor with
        // `wp_cursor_shape_v1`, a virtual pointer and screen capture (sway):
        // the cursor the compositor draws for the shape named, against the
        // theme's image attached by the window, as the compositor shows each.
        if (std.mem.eql(u8, a, "--cursor-shape")) cursor_shape_test = true;
        // With `--focus` or `--scroll`: the input goes through the
        // compositor from a virtual pointer and keyboard (wlroots'
        // protocols; sway has them).
        if (std.mem.eql(u8, a, "--virtual")) virtual = true;
        // Attach the theme's images even where the shape could be named.
        if (std.mem.eql(u8, a, "--no-cursor-shape")) cursor_shape = false;
        // Draws the first frame at the scale the outputs suggest, as before
        // `Window.settleScale`, and rebuilds when the fractional one comes.
        if (std.mem.eql(u8, a, "--no-settle")) settle = false;
        // `--atlas N`: start the glyph atlas N texels a side, so that it
        // grows while the interface is built and again while `--type` types.
        if (std.mem.eql(u8, a, "--atlas")) demo.atlas_side = try std.fmt.parseInt(u16, args.next() orelse return error.AtlasNeedsASide, 10);
        // `--max-difference N`: with `--capture`, fail when a presented
        // frame differs from the software reference by more than N in any
        // channel, rather than only saying by how much. Off by default: the
        // bound depends on the driver's rounding, and a machine that has
        // not measured its own has no number to hold it to.
        // `--hold N`: keep the window up N seconds and then close it, so
        // that a client in another process (`tools/a11y_at_point.py`) has
        // something to ask and the run still ends on its own.
        if (std.mem.eql(u8, a, "--hold")) hold_ns = std.time.ns_per_s * (try std.fmt.parseInt(u64, args.next() orelse return error.HoldNeedsSeconds, 10));
        if (std.mem.eql(u8, a, "--max-difference")) max_difference = try std.fmt.parseInt(u32, args.next() orelse return error.MaxDifferenceNeedsANumber, 10);
    }
    // With `--virtual`, `--scroll` is a script through the compositor, each
    // step checked, rather than a count of steps fed to the window.
    const wheel_test = scroll_test > 0 and virtual;
    if (wheel_test) scroll_test = 0;
    // Three ways of putting input somewhere other than the window's own
    // queue, each one a different compositor's. Two at once would be two
    // sources for one step.
    var input_paths: u8 = 0;
    if (vnc) input_paths += 1;
    if (virtual) input_paths += 1;
    if (use_mutter) input_paths += 1;
    if (input_paths > 1) {
        std.debug.print("--vnc, --virtual and --mutter are three compositors' ways of doing the same thing; pick one\n", .{});
        return error.TwoInputPaths;
    }
    if (use_mutter and !focus_test) {
        std.debug.print("--mutter is for --focus: nothing else here sends keys\n", .{});
        return error.MutterNeedsFocus;
    }
    if (cursor_test and !vnc) {
        std.debug.print("--cursor needs --vnc: without a compositor's seat there is no pointer to have an image\n", .{});
        return error.CursorNeedsVnc;
    }

    var win = try wl.Window.openWith(gpa, "zig-uikit", 900, 560, .{ .fractional_scale = fractional, .cursor_shape = cursor_shape, .settle_scale = settle });
    defer win.close();

    var gpu = try vk.Gpu.init(gpa, .{ .present_to = win.display });
    defer gpu.deinit();

    const surface = try vk.createWaylandSurface(&gpu, win.display, win.surface.?);
    var swapchain = try vk.Swapchain.init(gpa, &gpu, surface, win.pixelWidth(), win.pixelHeight(), win.scale);
    defer swapchain.deinit();

    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();

    // Shaped and rasterised at the buffer scale, so that a 13-unit label is 26
    // pixels of glyph at scale two rather than 13 stretched.
    var fonts = try demo.Fonts.initScaled(gpa, win.scale);
    defer fonts.deinit();
    var fonts_scale = win.scale;

    var t = try ui.Tree.init(gpa);
    defer t.deinit();

    // Registered while the interface is built, because that is when the
    // structure is known. 71 of the demo's 201 layout elements are things a
    // person would name; the rest are rows, spacers and the three elements
    // each overlay needs for want of absolute positioning, and a screen reader
    // walking layout would announce every one.
    var ax = try ui.access.Tree.init(gpa, "zig-uikit demo");
    defer ax.deinit();
    demo.access_tree = &ax;
    defer demo.access_tree = null;

    try demo.buildUi(&t, &fonts);
    // Uploaded once, after the interface is built, because that is when every
    // glyph it uses is in the atlas. Nothing in the loop adds text, so nothing
    // in the loop touches the atlas; an application that did would call this
    // again when the shaper reported new glyphs.
    try renderer.setAtlas(fonts.atlas.view());
    t.layout(viewport(win));

    // The field's document, the field's layout buffers and the field's
    // scratch for the spliced preedit all belong to the field now. What used
    // to be twenty lines of them here is a pointer: the widget was built by
    // `buildUi` with the same initial string, and this is the document that
    // string went into.
    //
    // There is a `defer` missing on purpose -- `demo.editable.?.deinit()`
    // frees all of it, and it is next to the tree's own teardown below.
    const field = &(demo.editable orelse return error.NoFonts);
    defer field.deinit();
    const doc = &field.doc;

    // Wrap the field once before anything reads its geometry: `init` set the
    // text unwrapped, and the bridge and the input method below both ask
    // where the caret is.
    try field.refresh(&t);
    _ = t.flush();

    // Where the candidate window should go. Surface coordinates, which is
    // what `set_cursor_rectangle` takes -- so this needs the text layout and
    // nothing from the compositor about where the window is. All four spikes
    // reported a fixed box here and had their candidate windows appear at the
    // window's origin; this is the first time the real rectangle is available
    // to send.
    win.setCaretRect(field.caretRect(&t));

    // The field's node already exists; this is what gives it a value. The
    // document is the same one the keyboard and the input method write to, so
    // a screen reader reads what is actually there rather than a copy.
    if (demo.editable_node != ui.access.no_node) {
        ax.setDocument(demo.editable_node, doc);
        ax.setFocus(demo.editable_node);
    }

    // Hands the document to the input method. From here the compositor may
    // write into it from inside `win.pump`.
    win.focusTextInput(doc);

    // --- the accessibility tree ---
    //
    // The tree itself is `demo.access_tree`, registered while the interface
    // was built and shared with the macOS adapter. What is created here is the
    // Linux half: a DBus bridge that reads it.
    //
    // Optional in the strongest sense: on a machine with no accessibility bus
    // this fails and the demo runs without it. A toolkit that refused to start
    // because `org.a11y.Bus` was absent would be unusable on most systems.
    const bridge: ?*atspi.Bridge = atspi.Bridge.init(gpa, &ax, &t, .{
        .app_name = "zig-uikit demo",
        .toolkit_version = "0.0.0",
        .locale = "vi_VN.UTF-8",
        .always_emit = a11y_events,
    }) catch |e| blk: {
        std.debug.print("no accessibility bridge: {s}\n", .{@errorName(e)});
        break :blk null;
    };
    defer if (bridge) |b| b.deinit();

    if (bridge) |b| {
        b.windowActivated(true);
        if (demo.editable_node != ui.access.no_node) b.focusChanged(demo.editable_node);
        std.debug.print(
            "accessibility: registered as {s}, {d} nodes, {d} event listeners\n" ++
                "  (zero listeners means nothing is listening, and nothing is emitted)\n\n",
            .{ b.busName(), ax.count(), b.listeners() },
        );
    }

    // The GPU's copy of the atlas is current as of here. Typing a character
    // the font has not rasterised yet changes the atlas, and this is how that
    // is noticed without re-uploading a texture every frame.
    var atlas_gen = fonts.atlas.generation;

    var scene = ui.Scene.init(gpa);
    defer scene.deinit();
    // Which box is on top at a point, for `GetAccessibleAtPoint`.
    if (bridge) |b| b.scene = &scene;
    // Glyphs snap to the device grid, which at scale two is every half unit.
    scene.setPixelScale(win.scale);
    // Trees thrown away for a new scale. See the resize below.
    var rebuilds: u32 = 0;
    // The frame `--capture` checks: the ninth, and nine after each change of
    // scale, so that the frame drawn at the new scale is checked too.
    const capture_asked = capture;
    var capture_at: u64 = 9;
    var scale_changes_seen: u32 = 0;

    std.debug.print(
        \\{s}
        \\{d}x{d} pixels at scale {d} (from {s}{s}), {s}{s}
        \\the scale before the first frame: {s}, {d} ms
        \\
        \\keyboard: {s}{s}
        \\input method: {s}
        \\
        \\move the pointer over the list, type into the third field, Escape to
        \\close; the counters are printed on the way out.
        \\
        \\
    , .{
        gpu.name(),
        swapchain.extent.width,
        swapchain.extent.height,
        win.scale,
        @tagName(win.scale_source),
        if (win.viewport != null) ", through a viewport" else "",
        if (swapchain.bgra) "B8G8R8A8_UNORM" else "R8G8B8A8_UNORM",
        if (swapchain.bgra) " (BGRA in memory; only the capture reorders)" else "",
        switch (win.settled) {
            .not_needed => "not waited for",
            .fractional => "waited for, and sent",
            .frame => "waited for; the compositor showed the window and sent none",
            .timeout => "waited for in vain",
        },
        win.settle_ns / std.time.ns_per_ms,
        if (win.keyboard == null) "none on this seat" else win.layoutName(),
        if (win.keyboard == null) "" else " layout, repeating after the compositor's delay",
        if (win.hasInputMethod())
            "zwp_text_input_v3 available"
        else
            "no zwp_text_input_manager_v3: this compositor offers no input method to any client",
    });

    var hovered: ui.Index = 0;
    var hovered_was: ui.Paint = .{};

    var focus: Focus = .{
        .win = win,
        .t = &t,
        .at = &ax,
        .doc = doc,
        .bridge = bridge,
        .node = if (demo.editable_node != ui.access.no_node) demo.editable_node else ui.access.no_node,
    };
    // Logged in before the first frame, so a wrong password or a compositor
    // without VNC is an error at once rather than a score of wrong steps.
    var vnc_client: ?rfb.Client = null;
    defer if (vnc_client) |*v| v.deinit();
    if (vnc) {
        var pass_buf: [128]u8 = undefined;
        const pass_path = rfb.env("ZUK_VNC_PASSWORD_FILE") orelse return error.NoVncPasswordFile;
        const pass = try rfb.readSmall(pass_path, &pass_buf);
        const user = rfb.env("ZUK_VNC_USER") orelse rfb.env("USER") orelse return error.NoVncUser;
        const port = if (rfb.env("ZUK_VNC_PORT")) |p| try std.fmt.parseInt(u16, p, 10) else 5900;
        vnc_client = try rfb.Client.open(port, user, pass);
        @memset(&pass_buf, 0);
        // Before the pointer moves, so that the compositor puts the pointer
        // on a plane of its own from the first frame, rather than into the
        // picture this client never asks for.
        // With `--capture` too, so that the pointer is not painted into the
        // picture that is compared.
        if (cursor_test or capture) try vnc_client.?.watchCursor();
        std.debug.print("input through VNC: logged in as {s}, the compositor's output is {d}x{d}\n", .{ user, vnc_client.?.width, vnc_client.?.height });
    }
    // A virtual pointer and keyboard, made before the first frame for the
    // same reason. The seat gains both, and the window is sent them.
    var virt: ?*VirtualInput = null;
    defer if (virt) |v| v.close(gpa);
    if (virtual) {
        virt = try VirtualInput.open(gpa, .{ .keyboard = true });
        // The capabilities, the keyboard's enter and its keymap.
        _ = @import("vk").wl_display_roundtrip(win.display);
        std.debug.print("input through a virtual pointer and keyboard: the window has {s} and {s}\n", .{
            if (win.pointer != null) "a pointer" else "NO pointer", if (win.keyboard != null) "a keyboard" else "NO keyboard",
        });
        if (win.pointer == null or win.keyboard == null) return error.NoVirtualInput;
    }
    // Opened before the first frame for the same reason, and mutter ends the
    // session when this connection goes.
    var rd_session: ?mutter.Session = null;
    defer if (rd_session) |*r| r.close();
    if (use_mutter) {
        rd_session = try mutter.Session.open(gpa);
        std.debug.print("keys through the compositor: mutter's remote-desktop session {s}\n", .{rd_session.?.path});
    }
    var driver: Driver = .{
        .win = win,
        .vnc = if (vnc_client) |*v| v else null,
        .virt = virt,
        .rd = if (rd_session) |*r| r else null,
    };
    var focus_at: usize = 0;
    var focus_wrong: u32 = 0;
    // Tabs handled with Shift held. Counted because a Shift that never
    // arrives can still land focus in the right place: from the last control
    // in the order, a plain Tab wraps round to where Shift-Tab goes. Through
    // VNC that is what happened, and the step passed.
    var back_tabs: u32 = 0;
    // The text before a step that must not change it, and the selection
    // before one that must not move it.
    var focus_before: std.ArrayList(u8) = .empty;
    defer focus_before.deinit(gpa);
    var focus_sel: [2]usize = .{ 0, 0 };
    var wheel_at: usize = 0;
    var wheel_wrong: u32 = 0;
    // The box the last wheel event was given to, 0 for none; `unset` until
    // one arrives.
    const unset = std.math.maxInt(ui.Index) - 1;
    var wheel_target: ui.Index = unset;
    var wheel_sent: @TypeOf(win.from_compositor) = .{};
    // Flings the wheel code below stopped because the box was at its end.
    var fling_stops: u32 = 0;
    var fling_stops_before: u32 = 0;
    var cursor_at: usize = 0;
    var cursor_wrong: u32 = 0;
    // The image the compositor showed for each shape the first time, which
    // every later time has to match.
    var cursor_seen = std.EnumArray(ui.Cursor, ?u64).initFill(null);
    // `--cursor-shape`: the pointer, the step, and for each shape the cursor
    // as the compositor drew it named and as the window attached it.
    var vp: ?*VirtualInput = null;
    defer if (vp) |p| p.close(gpa);
    if (cursor_shape_test) {
        if (win.cursor_shape_manager == null) {
            std.debug.print("--cursor-shape: this compositor offers no wp_cursor_shape_manager_v1\n", .{});
            return error.NoCursorShape;
        }
        vp = try VirtualInput.open(gpa, .{});
    }
    var shape_at: usize = 0;
    var shape_wrong: u32 = 0;
    var named = std.EnumArray(ui.Cursor, Footprint).initFill(.{});
    defer for (&named.values) |*f| f.deinit(gpa);

    var frames: u64 = 0;
    var frames_with_layout: u64 = 0;
    var frames_with_scene: u64 = 0;
    var relayouts: u64 = 0;
    var cpu_total_ns: u64 = 0;
    var cpu_worst_ns: u64 = 0;
    var idle_frames: u64 = 0;
    var idle_cpu_ns: u64 = 0;
    var keystrokes: u64 = 0;
    var unhandled: u64 = 0;
    var edit_ns_total: u64 = 0;
    // Counted apart from the reshapes, because they are two different costs
    // now: a reshape is the text and the lines, a reposition is eleven
    // out-of-flow elements. One mean over both would be a number that
    // describes neither, and would move when the script's mix of keys moved.
    var places: u64 = 0;
    var place_ns_total: u64 = 0;
    var place_worst_ns: u64 = 0;
    var edits: u64 = 0;
    var edit_worst_ns: u64 = 0;
    var atlas_uploads: u64 = 0;
    var upload_ns_total: u64 = 0;
    var hot_ns_total: u64 = 0;
    var hot_shapes: u64 = 0;

    const script: []ui.KeyEvent = if (type_test) try typeScript(gpa) else &.{};
    defer if (type_test) gpa.free(script);
    var script_at: usize = 0;
    var ime_at: usize = 0;
    // A resize changes the width the text wraps to, so the field has to be
    // laid out again -- the one thing about this field that a frame which
    // changed no text still has to do.
    var rewrap = false;
    var scrolls: u64 = 0;
    var scroll_sent: u64 = 0;
    var scroll_ns_total: u64 = 0;

    while (!win.closed) {
        win.pump();
        if (bridge) |b| b.pump();
        if (win.closed) break;

        if (win.resized) {
            win.resized = false;
            swapchain.recreate(win.pixelWidth(), win.pixelHeight(), win.scale) catch |e| {
                if (e == vk.Error.SurfaceHasNoArea) continue;
                return e;
            };
            // Checked again at the new scale, whatever was or was not
            // rebuilt for it.
            if (capture_asked and win.scale_changes != scale_changes_seen) {
                capture = true;
                capture_at = frames + 9;
            }
            scale_changes_seen = win.scale_changes;
            // Where the list was scrolled to, in layout units, put back after
            // a rebuild: a new tree starts at the top, and a list that jumps
            // there when the window moves to another display is a bug a
            // person sees. Units and not pixels, because units are what the
            // content is laid out in at either scale -- give or take the
            // rounding of a font's metrics to the pixel, which the clamp in
            // `scrollBy` absorbs.
            var kept_scroll: ?ui.Point = null;
            if (win.scale != fonts_scale) {
                const ls = t.style(demo.list_panel);
                kept_scroll = .{ .x = ls.scroll_x, .y = ls.scroll_y };
                // Onto an output of another scale. The runs in the tree were
                // shaped for the old one and their bitmaps are the wrong
                // size, so the fonts, the atlas and the tree all go, as on a
                // Mac moved to another display. The field keeps its document:
                // `buildUi` attaches the same field to the new tree.
                fonts.deinit();
                fonts = try demo.Fonts.initScaled(gpa, win.scale);
                fonts_scale = win.scale;
                t.deinit();
                t = try ui.Tree.init(gpa);
                // Its boxes name elements of the tree just freed.
                scene.invalidate();
                // Rebuilt in place, so the bridge's pointers to both trees
                // stay good, and registered in the same order, so the node
                // ids a screen reader holds name the same things.
                ax.deinit();
                ax = try ui.access.Tree.init(gpa, "zig-uikit demo");
                try demo.buildUi(&t, &fonts);
                if (demo.editable_node != ui.access.no_node) ax.setDocument(demo.editable_node, doc);
                ax.setFocus(focus.node);
                focus.paint();
                try renderer.setAtlas(fonts.atlas.view());
                atlas_gen = fonts.atlas.generation;
                scene.setPixelScale(win.scale);
                rebuilds += 1;
            }
            t.layout(viewport(win));
            if (kept_scroll) |k| _ = try t.scrollBy(demo.list_panel, k.x, k.y);
            relayouts += 1;
            rewrap = true;
            // The hover highlight belongs to an element that may no longer be
            // under the pointer, and its saved paint was captured before the
            // relayout; forget it rather than restore it to the wrong element.
            hovered = 0;
        }

        const t0 = nowNs();

        // --- the keyboard: an edit, a reshape, and a caret that moves ---
        //
        // Drained in a loop rather than one per frame. A frame at 60 Hz is
        // 16 ms, and a fast typist with key repeat on can put several
        // keystrokes in one; taking one and leaving the rest would make the
        // field lag behind the keyboard by a frame per character.
        // A composition the compositor applied to the document from inside
        // `pump`, above. Kept apart from `app_changed` because only an
        // application edit has to be told back to the input method -- the
        // input method's own edit is not news to it, and `tiDone` has already
        // answered it.
        const ime_changed = win.takeImeDirty();
        // The compositor and the resize both change the field from outside,
        // so the field is told rather than asked: an input method's preedit
        // and a narrower box are both reasons to reshape, and neither of them
        // went through `field.key`. Keys do tell it themselves, which is how
        // a caret move ends up costing a tenth of a microsecond instead of
        // eight -- `refreshIfNeeded` does only what the field says it owes.
        // The compositor and the resize both change the field from outside,
        // so the field is told rather than asked: an input method's preedit
        // and a narrower box are both reasons to reshape, and neither of them
        // went through `field.key`. Keys tell it themselves, which is how a
        // caret move costs a tenth of a microsecond instead of eight --
        // `refreshIfNeeded` does only what the field says it owes, and
        // `field.need` is the only thing this loop consults. A source of
        // change that forgets to say so here is a field that stops updating,
        // which is the cost of letting the widget decide.
        if (ime_changed or rewrap) field.invalidate();
        rewrap = false;
        var app_changed = false;
        // The input method's edit happened inside `pump` and produced no
        // `Edit` here, so the bridge recovers it by comparison.
        if (ime_changed) {
            if (bridge) |b| b.textChanged(demo.editable_node, null);
        }

        if (type_test and frames % 4 == 0) {
            if (ime_at < ime_script.len) {
                // Applied to the document directly, through the same function
                // `tiDone` calls. Only the socket is missing.
                const r = try ui.input_method.apply(doc, ime_script[ime_at]);
                ime_at += 1;
                if (r.document_changed or r.preedit_changed) field.invalidate();
                if (r.document_changed) {
                    if (bridge) |b| b.textChanged(demo.editable_node, null);
                }
                // Counted as an application change, which is what it is from
                // the real input method's point of view: ibus is attached to
                // this document and did not cause this, so the change cause it
                // is told is `other` and not `input_method`.
                if (r.document_changed) app_changed = true;
            } else if (script_at < script.len) {
                win.keys.push(script[script_at]);
                script_at += 1;
            }
        }

        // `--focus`: one step every eight frames from the twentieth, each
        // checked when the next is due.
        if (focus_test and frames >= 20 and frames % 8 == 4) {
            const s = doc.text();
            if (focus_at > 0) {
                const i = focus_at - 1;
                const on_field = focus.node == demo.editable_node and win.ime_doc == doc and ax.focus == demo.editable_node;
                const on_button = focus.node == demo.ok_button.?.node and win.ime_doc == null and ax.focus == demo.ok_button.?.node;
                const on_check = focus.node == demo.agree.?.node and win.ime_doc == null and ax.focus == demo.agree.?.node;
                const g = &demo.sort_by.?;
                // Focus on the group member that is chosen, with the widget
                // and the accessibility tree agreeing about which that is.
                const onRadio = struct {
                    fn f(grp: *const ui.RadioGroup, tree: *const ui.access.Tree, node: ui.access.NodeId, want: usize) bool {
                        if (node != grp.items[want].node or grp.chosen != want) return false;
                        for (grp.items, 0..) |it, k| {
                            if (it.chosen != (k == want)) return false;
                            if ((tree.get(it.node) orelse return false).state.checked != (k == want)) return false;
                        }
                        return true;
                    }
                }.f;
                const l = &demo.nav_list.?;
                // The same question for the sidebar, where the bit is
                // `selected`. Also asked of the row's *focusable* bit: a
                // selection that wrote the whole state set and left that out
                // would un-focus the row it just moved to, and the next arrow
                // would have had nowhere to come from.
                const onPlace = struct {
                    fn f(lst: *const ui.List, tree: *const ui.access.Tree, node: ui.access.NodeId, want: usize) bool {
                        if (node != lst.items[want].node or lst.current() != want) return false;
                        for (lst.items, 0..) |it, k| {
                            const st = (tree.get(it.node) orelse return false).state;
                            if (it.selected != (k == want)) return false;
                            if (st.selected != (k == want)) return false;
                            if (!st.focusable) return false;
                        }
                        return tree.focus == node;
                    }
                }.f;
                const checked = demo.agree.?.checked;
                // Asked of the widget *and* of the accessibility tree, since
                // the whole point of `setDisabled` is that the two cannot
                // drift apart; a check of only one would pass if they did.
                const btn_off = demo.ok_button.?.state.disabled and
                    ax.get(demo.ok_button.?.node).?.state.disabled;
                // The letter reached the field -- which is the only thing
                // the step is about, since what it proves is that the key was
                // routed there and not to the focus layer or the button.
                // *Where* it lands is the input method's business: with none
                // attached it goes into the document, and with one that
                // composes it goes into the preedit instead and the document
                // is deliberately left alone until the commit. ibus-bamboo
                // does the second, which is how the disjunction got here --
                // `--mutter` is the first run with a real input method on the
                // other end of the keys.
                const typed_one = (s.len == focus_before.items.len + 1 and
                    doc.focus > 0 and s[doc.focus - 1] == 'x') or
                    std.mem.eql(u8, doc.preedit.items, "x");
                const no_preedit = doc.preedit.items.len == 0;
                const same_text = std.mem.eql(u8, s, focus_before.items);
                const same_sel = doc.focus == focus_sel[0] and doc.anchor == focus_sel[1];
                const nay = std.mem.indexOf(u8, s, "này").?;
                const sel = doc.selection();
                const ok = switch (i) {
                    // Tab arrives at the row that is *selected*, not the
                    // first row: the rule that puts Tab on the chosen radio,
                    // with `selected` in place of `checked`.
                    0 => onPlace(l, &ax, focus.node, 2),
                    // An arrow moves and selects, and the key never reaches
                    // the field -- the same four keys move its caret.
                    1 => onPlace(l, &ax, focus.node, 3) and same_text,
                    2 => onPlace(l, &ax, focus.node, 2) and same_text,
                    3 => on_check and checked,
                    4 => on_check and !checked and btn_off and focus.activated == 3 and same_text,
                    5 => onRadio(g, &ax, focus.node, 1),
                    6 => on_field,
                    7 => on_field and typed_one,
                    8 => onRadio(g, &ax, focus.node, 1) and back_tabs == 1,
                    9 => on_check and back_tabs == 2,
                    10 => on_check and checked and !btn_off and focus.activated == 4 and same_text,
                    11 => on_button,
                    12 => focus.activated == 5 and same_text,
                    // "Nothing" has to mean nothing anywhere, preedit
                    // included: the bug this run found was a preedit left
                    // behind, and the document alone would not have seen it.
                    13 => same_text and no_preedit,
                    14 => onRadio(g, &ax, focus.node, 1),
                    // An arrow moves *and* chooses, and the key never
                    // reaches the field: the same four keys move its caret.
                    15 => onRadio(g, &ax, focus.node, 2) and focus.activated == 6 and same_text,
                    16 => onRadio(g, &ax, focus.node, 1) and focus.activated == 7 and same_text,
                    17 => on_button and back_tabs == 3,
                    18 => on_check and back_tabs == 4,
                    // Backwards into the sidebar, which is a stop in both
                    // directions and still on the row the arrows left.
                    19 => onPlace(l, &ax, focus.node, 2) and back_tabs == 5,
                    20 => on_field and back_tabs == 6,
                    21 => on_field and typed_one,
                    22 => focus.activated == 8 and on_button,
                    23 => focus.activated == 8 and on_button,
                    24 => on_button,
                    25 => on_check and !checked and btn_off and focus.activated == 9,
                    // Nothing armed, nothing fired, and focus left where the
                    // previous step put it: a disabled control is not a hole
                    // that focus falls through.
                    26 => on_check and focus.activated == 9 and btn_off,
                    27 => on_check and checked and !btn_off and focus.activated == 10,
                    28 => on_field and std.mem.startsWith(u8, s[doc.focus..], "ngang"),
                    29 => on_field and same_sel,
                    30 => on_field and std.mem.eql(u8, s[sel.start..sel.end], "này"),
                    31 => on_field and sel.start == sel.end and sel.start >= nay and sel.start <= nay + "này".len,
                    32 => on_field and sel.start == nay and sel.end == std.mem.indexOf(u8, s, "dòng.").?,
                    // A click chooses the row and focuses it in one press.
                    // Before `focus.choosesOnPress`, focus moved here and the
                    // selection stayed on the third place, which left the
                    // group's one Tab stop behind on a row nobody had
                    // touched. `onPlace` asks both questions, so this step
                    // fails either way round.
                    33 => onPlace(l, &ax, focus.node, 0) and focus.activated == 11,
                    // Choosing the row that is already chosen is a call that
                    // moves nothing: `select` returns the states both rows
                    // still have, and `stateChanged` sends nothing for a
                    // difference that is empty.
                    34 => onPlace(l, &ax, focus.node, 0) and focus.activated == 12,
                    // A list you cannot pick from takes no clicks: no
                    // selection, no activation, and focus left on the place
                    // the last click put it. The row is not focusable, so
                    // `onPress` walks past it and finds nothing above it that
                    // is either.
                    35 => onPlace(l, &ax, focus.node, 0) and focus.activated == 12 and
                        demo.file_list.?.current() == null,
                    // The list owns the highlight on its rows, so the
                    // window's generic tint is on nothing at all -- the
                    // second-owner bug `src/button.zig` measured, not
                    // repeated for a sixth widget. The file row the pointer
                    // left is dark again, and the one it sat on never lit.
                    36 => demo.nav_rows[1].state.hovered and !demo.nav_rows[0].state.hovered and
                        hovered == 0 and !demo.file_rows[1].state.hovered,
                    else => unreachable,
                };
                if (!ok) focus_wrong += 1;
                std.debug.print("  {s} -- {s}\n", .{ focus_steps[i], if (ok) "ok" else "WRONG" });
            }
            if (focus_at < focus_steps.len) {
                focus_before.clearRetainingCapacity();
                try focus_before.appendSlice(gpa, s);
                focus_sel = .{ doc.focus, doc.anchor };
                const bb = t.bounds(demo.ok_button.?.box);
                const button_mid: ui.Point = .{ .x = bb.x + bb.w / 2, .y = bb.y + bb.h / 2 };
                // The middle of the whole control, which lands on the
                // caption and not on the square: a press there has to walk
                // up to the check box, because the caption is not a node.
                const cb = t.bounds(demo.agree.?.box);
                const check_mid: ui.Point = .{ .x = cb.x + cb.w * 0.8, .y = cb.y + cb.h / 2 };
                const label = demo.labelAboveField(&t);
                // The compositor's clock, a second a step: far enough apart
                // that no two steps' clicks run together.
                const ms: u32 = @intCast(10_000 + focus_at * 1000);
                const nay = std.mem.indexOf(u8, s, "này").?;
                if (focus_at == 0) if (driver.vnc) |v| try fillsTheOutput(win, v);
                // Clicks of consecutive steps are far enough apart on the
                // compositor's clock not to count as one run: the direct path
                // stamps a second a step, and through VNC this waits.
                if (focus_at >= 22 and focus_at != 31) driver.wait(450);
                const tab = ui.KeyEvent.named(.tab);
                const shift_tab = ui.KeyEvent.named(.tab).withMods(.{ .shift = true });
                switch (focus_at) {
                    0 => try driver.key(tab, rfb.keysym.tab),
                    1 => try driver.key(ui.KeyEvent.named(.down), rfb.keysym.down),
                    2 => try driver.key(ui.KeyEvent.named(.up), rfb.keysym.up),
                    3 => try driver.key(tab, rfb.keysym.tab),
                    4 => try driver.key(ui.KeyEvent.typed(" "), ' '),
                    5 => try driver.key(tab, rfb.keysym.tab),
                    6 => try driver.key(tab, rfb.keysym.tab),
                    7 => try driver.key(ui.KeyEvent.typed("x"), 'x'),
                    8 => try driver.key(shift_tab, rfb.keysym.tab),
                    9 => try driver.key(shift_tab, rfb.keysym.tab),
                    10 => try driver.key(ui.KeyEvent.typed(" "), ' '),
                    11 => try driver.key(tab, rfb.keysym.tab),
                    12 => try driver.key(ui.KeyEvent.typed(" "), ' '),
                    13 => try driver.key(ui.KeyEvent.typed("x"), 'x'),
                    14 => try driver.key(tab, rfb.keysym.tab),
                    15 => try driver.key(ui.KeyEvent.named(.down), rfb.keysym.down),
                    16 => try driver.key(ui.KeyEvent.named(.up), rfb.keysym.up),
                    17 => try driver.key(shift_tab, rfb.keysym.tab),
                    18 => try driver.key(shift_tab, rfb.keysym.tab),
                    19 => try driver.key(shift_tab, rfb.keysym.tab),
                    20 => try driver.key(shift_tab, rfb.keysym.tab),
                    21 => try driver.key(ui.KeyEvent.typed("x"), 'x'),
                    22 => try driver.click(button_mid, ms),
                    23 => {
                        try driver.move(button_mid);
                        try driver.button(true, ms);
                        try driver.move(label);
                        try driver.button(false, ms + 40);
                    },
                    24 => try driver.click(label, ms),
                    25 => try driver.click(check_mid, ms),
                    // On a button that is disabled, which arms nothing,
                    // fires nothing and takes no focus.
                    26 => try driver.click(button_mid, ms),
                    27 => try driver.click(check_mid, ms),
                    // A word the popover does not cover; the next step is
                    // the part it does.
                    28 => try driver.click(charPoint(&t, s, std.mem.indexOf(u8, s, "ngang").?, 0.1), ms),
                    29 => try driver.click(demo.popoverOverField(&t) orelse return error.PopoverNoLongerCoversTheField, ms),
                    30 => {
                        const p = charPoint(&t, s, nay + 1, 0.5);
                        try driver.click(p, ms);
                        driver.wait(100);
                        try driver.click(p, ms + 100);
                    },
                    // 600 ms after the last press of the previous step, at
                    // the same place.
                    31 => {
                        driver.wait(600);
                        try driver.click(charPoint(&t, s, nay + 1, 0.5), ms - 1000 + 100 + 600);
                    },
                    32 => {
                        const from = charPoint(&t, s, nay, 0.25);
                        const to = charPoint(&t, s, std.mem.indexOf(u8, s, "dòng.").?, 0.25);
                        try driver.move(from);
                        try driver.button(true, ms);
                        try driver.move(.{ .x = (from.x + to.x) / 2, .y = to.y });
                        try driver.move(to);
                        try driver.button(false, ms + 300);
                    },
                    // The sidebar's first place, which the keyboard left
                    // unselected: step 19 left the selection on the third.
                    33 => try driver.click(placePoint(&t, 0), ms),
                    34 => try driver.click(placePoint(&t, 0), ms),
                    // A row of the file list, which is `.none`.
                    35 => try driver.click(filePoint(&t, 1), ms),
                    36 => try driver.move(placePoint(&t, 1)),
                    else => unreachable,
                }
                focus_at += 1;
            } else {
                std.debug.print("{d} steps, {d} wrong; {d} control presses, {d} pointer events dropped\n" ++
                    "from the compositor: {d} button events, {d} key events\n", .{
                    focus_steps.len,             focus_wrong,              focus.activated, win.buttons.dropped,
                    win.from_compositor.buttons, win.from_compositor.keys,
                });
                // Sent beside received, because the two can differ and the
                // difference is the whole point: a `NotifyKeyboardKeysym`
                // that mutter answers without the window hearing anything is
                // a silent pass otherwise.
                if (rd_session) |r| std.debug.print(
                    "sent to the compositor: {d} key presses and releases\n",
                    .{r.keys_sent},
                );
                if (focus_wrong > 0) return error.FocusScriptDiverged;
                break;
            }
        }

        // `--scroll --virtual`: a step every eight frames from the
        // twentieth, each checked when the next is due.
        if (wheel_test and frames >= 20 and frames % 8 == 4 and !win.flinging()) {
            const lb = t.bounds(demo.list_panel);
            const list_style = t.style(demo.list_panel);
            if (wheel_at == 0 and t.scrollTargetAt(.{ .x = lb.x + lb.w * 0.4, .y = lb.y + lb.h / 2 }) != demo.list_panel) {
                // A window as big as a 1080p output has room for the whole
                // list: there is nothing to scroll and nothing to test.
                std.debug.print("--scroll: the list fits in a {d}x{d} window; give the output fewer units (900x560 is the demo's size)\n", .{ win.width, win.height });
                return error.ListFitsTheWindow;
            }
            if (wheel_at > 0) {
                const st = wheel_steps[wheel_at - 1];
                const got = win.from_compositor;
                const want_axes: u32, const want_notches: u32, const want_stops: u32 = switch (st.act) {
                    .wheel, .sideways => |n| .{ @abs(n), @abs(n), 0 },
                    .swipe => |sw| .{ @intCast(sw.d.len), 0, 1 },
                };
                const pad = list_style.padding;
                const end = t.scrollExtent(demo.list_panel).h - (lb.h - pad * 2);
                const want_y = st.expect orelse end;
                const want_target: ui.Index = if (st.over == .list) demo.list_panel else 0;
                const ok = @abs(list_style.scroll_y - want_y) < st.within and list_style.scroll_x == st.expect_x and
                    fling_stops - fling_stops_before == @intFromBool(st.ends_fling) and
                    got.axes - wheel_sent.axes == want_axes and
                    got.notches - wheel_sent.notches == want_notches and
                    got.stops - wheel_sent.stops == want_stops and
                    wheel_target == want_target;
                if (!ok) wheel_wrong += 1;
                std.debug.print("  {s} -- {s}: at {d}, want {d}; across {d}, want {d}; {d} axis, {d} discrete, {d} stop events; given to {s}\n", .{
                    st.what,                      if (ok) "ok" else "WRONG",
                    list_style.scroll_y,          want_y,
                    list_style.scroll_x,          st.expect_x,
                    got.axes - wheel_sent.axes,   got.notches - wheel_sent.notches,
                    got.stops - wheel_sent.stops, if (wheel_target == demo.list_panel) "the list" else if (wheel_target == 0) "nothing" else if (wheel_target == unset) "(no wheel arrived)" else "another box",
                });
            }
            if (wheel_at < wheel_steps.len) {
                const st = wheel_steps[wheel_at];
                const vi = driver.virt.?;
                const bb = t.bounds(demo.ok_button.?.box);
                // Left of the middle, clear of the scroll bar on the right.
                const at: ui.Point = switch (st.over) {
                    .list => .{ .x = lb.x + lb.w * 0.4, .y = lb.y + lb.h / 2 },
                    .button => .{ .x = bb.x + bb.w / 2, .y = bb.y + bb.h / 2 },
                };
                try driver.move(at);
                wheel_sent = win.from_compositor;
                fling_stops_before = fling_stops;
                wheel_target = unset;
                switch (st.act) {
                    .wheel => |n| vi.wheel(.vertical, n, notch),
                    .sideways => |n| vi.wheel(.horizontal, n, notch),
                    .swipe => |sw| {
                        vi.swipe(.vertical, sw.d, sw.every_ms, sw.rest_ms);
                        if (sw.click) {
                            vi.button(true, vi.ms + 1);
                            vi.button(false, vi.ms + 40);
                        }
                    },
                }
                wheel_at += 1;
            } else {
                std.debug.print("{d} steps, {d} wrong; from the compositor: {d} axis, {d} discrete, {d} stop events\n", .{
                    wheel_steps.len, wheel_wrong, win.from_compositor.axes, win.from_compositor.notches, win.from_compositor.stops,
                });
                if (wheel_wrong > 0) return error.WheelScriptDiverged;
                break;
            }
        }

        // `--cursor`: one step every eight frames from the twentieth, each
        // checked when the next is due -- by then the compositor has sent the
        // motion, the frame below has decided, and the window has attached.
        if (cursor_test and frames >= 20 and frames % 8 == 4) {
            const v = driver.vnc.?;
            if (cursor_at > 0) {
                const st = cursor_steps[cursor_at - 1];
                const shown = try v.pollCursor();
                const img = win.cursor_image;
                const hover_ok = if (st.hover_in) |in| switch (in) {
                    .field => hovered != 0 and t.isWithin(hovered, field.box),
                    .popover => hovered != 0 and t.isWithin(hovered, demo.popover_el),
                } else true;
                const attached = if (win.cursor_shown) |c| c == st.expect else false;
                // What the compositor shows is the image the window attached,
                // and the same image each time the shape comes round again.
                const seen = cursor_seen.getPtr(st.expect);
                const same_image = if (shown) |sh|
                    sh.hotspot_x == img.hotspot_x and sh.hotspot_y == img.hotspot_y and
                        sh.width == img.width and sh.height == img.height and
                        (seen.* == null or seen.*.? == sh.hash)
                else
                    false;
                if (shown) |sh| if (seen.* == null) {
                    seen.* = sh.hash;
                };
                const ok = win.cursor == st.expect and attached and hover_ok and same_image;
                if (!ok) cursor_wrong += 1;
                std.debug.print("  {s}: {s}, \"{s}\" {d}x{d} hot at ({d},{d}){s}; the compositor shows ", .{
                    st.what,       @tagName(win.cursor),
                    img.name,      img.width,
                    img.height,    img.hotspot_x,
                    img.hotspot_y, if (st.hover_in == null) "" else if (hover_ok) ", highlighted" else ", the wrong thing highlighted",
                });
                if (shown) |sh|
                    std.debug.print("{d}x{d} hot at ({d},{d}), {d} pixels drawn", .{ sh.width, sh.height, sh.hotspot_x, sh.hotspot_y, sh.drawn })
                else
                    std.debug.print("no cursor", .{});
                std.debug.print(" -- {s}\n", .{if (ok) "ok" else "WRONG"});
            } else try fillsTheOutput(win, v);
            if (cursor_at < cursor_steps.len) {
                const f = t.bounds(field.box);
                const in_field: ui.Point = .{ .x = f.x + f.w / 2, .y = f.y + f.h / 2 };
                const label = demo.labelAboveField(&t);
                switch (cursor_at) {
                    0, 5 => try driver.move(in_field),
                    1 => try driver.move(label),
                    2 => try driver.move(demo.popoverOverField(&t) orelse return error.PopoverNoLongerCoversTheField),
                    3 => {
                        try driver.move(in_field);
                        try driver.button(true, 0);
                        try driver.move(label);
                    },
                    4 => try driver.button(false, 0),
                    else => unreachable,
                }
                cursor_at += 1;
            } else {
                const arrow = cursor_seen.get(.arrow);
                const text = cursor_seen.get(.text);
                const two = arrow != null and text != null and arrow.? != text.?;
                if (!two) cursor_wrong += 1;
                std.debug.print("{d} steps, {d} wrong; the cursor was attached {d} times, the compositor sent {d} images, {s}\n", .{
                    cursor_steps.len,                                            cursor_wrong, win.cursor_sets, v.cursors,
                    if (two) "one for each shape" else "NOT one for each shape",
                });
                if (cursor_wrong > 0) return error.CursorScriptDiverged;
                break;
            }
        }

        // `--cursor-shape`: a step every twelve frames from the twentieth.
        // Over the field, then off it; at each, the footprint of the cursor
        // the compositor drew for the shape named, then the window switched
        // to attaching the theme's image and the footprint again. On one
        // compositor with one theme the two have to be the same cursor.
        if (cursor_shape_test and frames >= 20 and frames % 12 == 8) {
            const p = vp.?;
            const f = t.bounds(field.box);
            const in_field: ui.Point = .{ .x = f.x + f.w / 2, .y = f.y + f.h / 2 };
            const label = demo.labelAboveField(&t);
            const want: ui.Cursor = if (shape_at < 3) .text else .arrow;
            switch (shape_at) {
                0 => p.moveTo(in_field.x, in_field.y, win.width, win.height),
                3 => {
                    // Back to what the window was opened with, so that
                    // `--no-cursor-shape` is seen to fail both named steps.
                    win.useCursorShape(cursor_shape);
                    p.moveTo(label.x, label.y, win.width, win.height);
                },
                1, 4 => {
                    // Named.
                    const ok = win.cursor == want and win.cursor_shown == want and win.cursor_by_shape;
                    named.getPtr(want).* = try Footprint.take(gpa);
                    const fp = named.get(want);
                    std.debug.print("  {s}: {s}, {s} \"{s}\"; the compositor draws ", .{
                        if (want == .text) "over the field" else "off it",                                      @tagName(win.cursor),
                        if (win.cursor_by_shape) "named through wp_cursor_shape_v1" else "NOT named, attached", win.cursor_image.name,
                    });
                    fp.print();
                    std.debug.print(" -- {s}\n", .{if (ok and fp.differ > 0) "ok" else "WRONG"});
                    if (!(ok and fp.differ > 0)) shape_wrong += 1;
                    win.useCursorShape(false);
                },
                2, 5 => {
                    // Attached, and the same as named.
                    var fp = try Footprint.take(gpa);
                    defer fp.deinit(gpa);
                    const img = win.cursor_image;
                    const n = named.get(want);
                    const attached = win.cursor_shown == want and !win.cursor_by_shape and fp.differ > 0;
                    // At a whole-number scale the theme's image at that scale
                    // is what the compositor draws for the name, so the two
                    // are one cursor. At 1.5 they cannot be: the window can
                    // only attach at a whole buffer scale, so its 2x image is
                    // shrunk, and its hot spot, in whole surface units, lands
                    // up to a unit off. That difference is the reason to name
                    // the shape, and it is reported rather than failed.
                    const whole = win.scale == @round(win.scale);
                    const ok = attached and (!whole or fp.same(n));
                    std.debug.print("  the same, attached: \"{s}\" {d}x{d} at buffer scale {d}; the compositor draws ", .{
                        img.name, img.width, img.height, img.scale,
                    });
                    fp.print();
                    if (whole) {
                        std.debug.print(" -- {s}\n", .{if (ok) "the same cursor, ok" else "WRONG"});
                    } else {
                        const dx = @as(i64, fp.x0) - n.x0;
                        const dy = @as(i64, fp.y0) - n.y0;
                        std.debug.print(" -- at scale {d} not the named one: moved ({d},{d}), {s}{s}\n", .{
                            win.scale, dx, dy, if (fp.same(n)) "the same pixels" else "resampled", if (attached) "" else " -- WRONG",
                        });
                    }
                    if (!ok) shape_wrong += 1;
                },
                else => {},
            }
            shape_at += 1;
            if (shape_at == 6) {
                const two = !named.get(.text).same(named.get(.arrow));
                if (!two) shape_wrong += 1;
                std.debug.print("6 steps, {d} wrong; the text and arrow cursors are {s}\n", .{
                    shape_wrong, if (two) "different" else "THE SAME",
                });
                if (shape_wrong > 0) return error.CursorShapeDiverged;
                break;
            }
        }

        // --- the pointer: focus first, then the field ---
        //
        // Hit against the scene on screen, so a press on the popover is the
        // popover's and not the field's under it. Drained before the keys,
        // which loses their order within a frame: a click and a key in the
        // same eight milliseconds happen click first. A person cannot do both
        // that fast; the script gives each its own step.
        while (win.buttons.pop()) |ev| {
            // The scroll bar first, and if it took the event nothing else
            // sees it. A drag belongs to the bar once the thumb is held,
            // wherever the pointer has got to, which is why this is asked
            // before the hit test below and not decided by it.
            if (try demo.pointerToBar(&t, &scene, switch (ev.kind) {
                .down => .down,
                .dragged => .dragged,
                .up => .up,
            }, ev.p)) continue;
            const el = scene.hitTest(ev.p) orelse t.root();
            const node = ui.focus.nodeAt(&ax, &t, el);
            switch (ev.kind) {
                .down => {
                    if (ui.focus.onPress(&ax, node, Focus.options)) |n| focus.set(n);
                    // A row is chosen by the press, not armed by it, and
                    // `activate` is the same path an arrow takes: moving
                    // inside a group is choosing, and so is pressing inside
                    // one. `press.down` below arms nothing here, because a
                    // row is not pressable -- which is exactly why this line
                    // has to exist for a click on a row to do anything.
                    if (ui.focus.choosesOnPress(&ax, node)) |row| focus.activate(row);
                    _ = focus.press.down(&ax, node);
                },
                .dragged => focus.press.moved(&ax, node),
                .up => if (focus.press.up(&ax, node)) |b| focus.activate(b),
            }
            focus.paint();
            // The field's half. A press starts a gesture only on the field's
            // own text, on top, with the field focused -- which the press
            // above has just made it if it was going to be; a drag and the
            // release go wherever the gesture went.
            const in_field = focus.node == demo.editable_node and t.isWithin(el, field.box);
            const r = switch (ev.kind) {
                .down => if (in_field) field.press(&t, ev.p, ev.clicks, ev.shift) else ui.editing.Result{},
                .dragged => field.drag(&t, ev.p),
                .up => blk: {
                    field.release();
                    break :blk ui.editing.Result{};
                },
            } catch |e| switch (e) {
                // A click during a composition. text-input-v3 gives the client
                // no way to commit the preedit itself, so the click is refused
                // rather than moving the caret out from under it.
                error.Locked => {
                    std.debug.print("click refused: a composition is in progress\n", .{});
                    continue;
                },
                else => return e,
            };
            if (r.edited or r.moved) {
                app_changed = true;
                if (bridge) |b| b.caretMoved(demo.editable_node);
            }
        }

        while (win.keys.pop()) |ev| {
            if (ev.key == .escape) {
                win.closed = true;
                break;
            }
            if (ev.key == .tab and !ev.mods.anyAccel()) {
                if (ev.mods.shift) back_tabs += 1;
                if (ui.focus.next(&ax, focus.node, ev.mods.shift, Focus.options)) |n| focus.set(n);
                continue;
            }
            // The arrows, asked *before* the field gets them. Inside a
            // radio group they move between the members and choose the one
            // they land on; anywhere else `arrow` answers null and the key
            // falls through to the field, which uses the same four for its
            // caret.
            if ((ev.key == .down or ev.key == .right or ev.key == .up or ev.key == .left) and
                !ev.mods.anyAccel())
            {
                if (ui.focus.arrow(&ax, focus.node, ev.key == .up or ev.key == .left)) |n| {
                    focus.set(n);
                    focus.activate(n);
                    continue;
                }
            }
            if (ui.focus.activates(&ax, focus.node, ev)) {
                focus.activate(focus.node);
                continue;
            }
            // Nothing else has keys to take: with the button focused, a
            // letter types nothing.
            if (focus.node != demo.editable_node) {
                unhandled += 1;
                continue;
            }
            // The field keeps its own goal column, so a run of Up and Down
            // aims at the x the caret had before the first of them without
            // this loop having to carry it.
            const r = field.key(ev) catch |e| switch (e) {
                // No input method is attached to this document yet, so there
                // is nothing to hold a lock or to be composing. Reported
                // rather than ignored, because if it ever happens it means the
                // text-input path landed and this loop needs to decide what to
                // do about it.
                // Reachable now that an input method is attached: a key the
                // input method did not consume, arriving while its preedit is
                // live. Spike B's "two writers to one document". Refused
                // rather than interleaved, and said out loud rather than
                // swallowed, because the right recovery depends on which key
                // it was.
                error.Locked => {
                    std.debug.print("key refused: a composition is in progress\n", .{});
                    continue;
                },
                else => return e,
            };
            if (r.handled) keystrokes += 1 else unhandled += 1;
            if (r.edited or r.moved) app_changed = true;
            // Told to the screen reader per edit rather than per frame,
            // because the events carry offsets into the text as it was at
            // each step. Collapsing two edits into one frame's worth of
            // signals would describe neither.
            if (bridge) |b| {
                if (r.edited) b.textChanged(demo.editable_node, r.edit) else if (r.moved) b.caretMoved(demo.editable_node);
            }
        }
        if (field.need != .none) {
            const shaping = field.need == .shape;
            const e0 = nowNs();
            field.refreshIfNeeded(&t) catch |e| switch (e) {
                // 512x512 holds thousands of glyphs at this size, so this
                // needs a lot of distinct characters to reach. It is caught
                // rather than propagated because losing the window over it
                // would be a worse answer than a field that stops updating,
                // and because growing the atlas is a decision for whatever
                // owns the tree -- every cached texel coordinate moves.
                error.AtlasFull => std.debug.print("atlas full at {d:.0}% -- text stopped updating\n", .{fonts.atlas.fillRatio() * 100}),
                else => return e,
            };
            const spent = nowNs() - e0;
            // Shaped once more, and timed, only under `--type`.
            //
            // This is here because the first measurement of this field was
            // misleading in a way worth keeping a number against. A keystroke
            // reshapes a fifty-byte line in 12-60 us, and the benchmark says
            // the same shaping costs 2 us. Both are true: the benchmark runs
            // in a tight loop with the font tables, the glyph cache and the
            // scratch buffer all in L1, and a keystroke arrives tens of
            // milliseconds after the last one with all of that evicted. The
            // second shape below is the hot number, measured in the same
            // process on the same line a microsecond after the cold one, so
            // the report carries its own explanation instead of a figure that
            // disagrees with the benchmark for no stated reason.
            if (type_test and shaping) {
                const h0 = nowNs();
                _ = try fonts.ui.shape(&fonts.atlas, doc.text());
                hot_ns_total += nowNs() - h0;
                hot_shapes += 1;
            }
            if (shaping) {
                edit_ns_total += spent;
                edit_worst_ns = @max(edit_worst_ns, spent);
                edits += 1;
            } else {
                place_ns_total += spent;
                place_worst_ns = @max(place_worst_ns, spent);
                places += 1;
            }

            // Timed separately, because it is a different cost with a
            // different fix, and folding the two into one number would have
            // hidden which of them to work on.
            //
            // It used to cost 1.7-2.5 ms, and measuring where that went
            // changed the answer: staging the whole 256 KB image was 11-80 us
            // and the rest was `vkQueueSubmit` plus a fence wait, serialised
            // behind a swapchain presenting at 60 Hz. So uploading only the
            // new glyph's rectangle -- the obvious fix -- would have saved
            // nothing. `setAtlas` now stages and returns, and the copy is
            // recorded into the frame that was being submitted anyway, so
            // what is left here is the memcpy: 16-25 us.
            if (fonts.atlas.generation != atlas_gen) {
                const up0 = nowNs();
                try renderer.setAtlas(fonts.atlas.view());
                atlas_gen = fonts.atlas.generation;
                atlas_uploads += 1;
                upload_ns_total += nowNs() - up0;
            }
        }
        // A window without keyboard focus draws no caret. A paint change, so
        // it costs no layout -- which is the whole point of `Paint` being
        // separate from `Style`, demonstrated on the smallest possible case.
        field.setCaretVisible(&t, win.focused and focus.node == demo.editable_node);

        // --- the wheel ---
        //
        // A wheel event names a position and not an element, so the tree is
        // asked which box under the pointer has anything to scroll. The
        // amount is the distance the compositor reported, in surface units:
        // a touchpad's smooth scrolling arrives as a distance and a wheel's
        // notch as whatever that compositor calls a notch, and neither is
        // this program's business to reinterpret.
        //
        // Twenty steps down and twenty up, counted as sent and not as moved:
        // counted as moved, a step that met the top was never counted, the
        // direction never turned, and the test ran until it was killed --
        // which is what a tree rebuilt at another scale, and so put back at
        // the top, did to it under sway.
        if (scroll_test > 0 and frames % 2 == 0 and scroll_sent < scroll_test) {
            win.scroll_y += if ((scroll_sent / 20) % 2 == 0) @as(f32, 12) else @as(f32, -12);
            scroll_sent += 1;
        }
        const wheel = win.takeScroll();
        if (wheel.x != 0 or wheel.y != 0) {
            const target = if (scroll_test > 0)
                demo.list_panel
            else
                t.scrollTargetAt(.{ .x = win.pointer_x, .y = win.pointer_y });
            wheel_target = target;
            var moved: ui.Point = .{ .x = 0, .y = 0 };
            if (target != 0 and target != std.math.maxInt(ui.Index)) {
                const s0 = nowNs();
                moved = try t.scrollBy(target, wheel.x, wheel.y);
                if (moved.x != 0 or moved.y != 0) {
                    scrolls += 1;
                    scroll_ns_total += nowNs() - s0;
                }
            }
            // A fling that moves nothing is over: the box is at its end, or
            // there is no box. Left to run, it would ask for frames for a
            // second and a half and draw nothing new in any of them.
            if (moved.x == 0 and moved.y == 0 and win.flinging()) {
                win.stopFling();
                fling_stops += 1;
            }
        }

        // --- hover: a paint change and nothing else ---
        var px = win.pointer_x;
        var py = win.pointer_y;
        var inside = win.pointer_inside;
        if (sweep > 0) {
            // Down the middle of the list panel, one row every few frames.
            inside = true;
            px = viewport(win).w * 0.6;
            py = 180 + @as(f32, @floatFromInt(frames % 300));
        }
        // What is on top in the scene on screen: over the popover, the
        // popover, and not the card beneath it that the tree's descent finds.
        const want: ui.Index = if (inside)
            scene.hitTest(.{ .x = px, .y = py }) orelse 0
        else
            0;
        // A widget's paint has one owner, which is the widget. Asking the
        // controls first and then leaving whatever answers yes out of the
        // generic save-and-tint below is the whole fix for a highlight that
        // stopped working after the first click and a focus ring that
        // vanished when the pointer left; both were measured, and
        // `src/button.zig` has the probe's output. There are two controls
        // now, which is why the question is no longer "is it the button".
        const tint: ui.Index = if (demo.hoverControl(&t, want)) 0 else want;
        if (tint != hovered) {
            if (hovered != 0) t.setPaint(hovered, hovered_was);
            hovered = tint;
            if (hovered != 0) {
                hovered_was = t.paint(hovered);
                var p = hovered_was;
                p.background = hover_tint;
                t.setPaint(hovered, p);
            }
        }

        // The thumb follows whatever scrolled the list -- a wheel, a key,
        // or nothing -- because the bar keeps no copy of the offset. It
        // writes only when the thumb would land somewhere else, so this
        // costs an unchanged frame nothing.
        try demo.refreshBars(&t);
        const layout = t.flush();
        const built = try scene.build(&t);
        // What a scroll or a new size moved on screen or off it.
        if (built.rebuilt) if (bridge) |b| b.sceneBuilt();
        const cpu = nowNs() - t0;

        // The I-beam over the field where it is on top, and for the whole of
        // a drag that began in it -- the Mac's rule, from the same function.
        // After the timed region, because a change of shape is a write to
        // the socket.
        if (sweep == 0) {
            const over_text = inside and want != 0 and t.isWithin(want, field.box);
            win.setCursor(ui.cursor.forPointer(over_text, field.gesture != null));
        }

        // Outside the timed region on purpose: this writes to the Wayland
        // socket, and the CPU figure is about layout and scene building.
        //
        // Only for an application edit. An edit the input method made has
        // already been answered inside `tiDone`, and answering it again here
        // would be the second half of the resync loop.
        if (app_changed) {
            win.setCaretRect(field.caretRect(&t));
            win.notifyTextChanged();
        }

        cpu_total_ns += cpu;
        cpu_worst_ns = @max(cpu_worst_ns, cpu);
        frames += 1;
        if (layout.total() > 0) frames_with_layout += 1;
        if (built.rebuilt) frames_with_scene += 1;
        if (layout.total() == 0 and !built.rebuilt) {
            idle_frames += 1;
            idle_cpu_ns += cpu;
        }

        // A few frames in, so the compositor has settled on a size and the
        // window is actually mapped. Requested and checked in the SAME
        // iteration: requesting it one frame earlier compares the image that
        // was presented against the scene as it is a frame later, which under
        // `--sweep` is a different scene and shows up as a difference of 21
        // rather than of 1.
        // Two of them under `--type`: one while a composition is live, and
        // one after the keyboard has typed into the same field. Both are
        // diffed against the software reference, so each is also a check that
        // the GPU and the reference agree on the frame.
        if (capture and (frames == capture_at or (type_test and frames == 60))) {
            swapchain.capture_request = true;
        }

        const ok = swapchain.drawAndPresent(&renderer, &scene, bg) catch |e| {
            if (e == vk.Error.SurfaceHasNoArea) continue;
            return e;
        };
        if (!ok) {
            swapchain.recreate(win.pixelWidth(), win.pixelHeight(), win.scale) catch |e| {
                if (e == vk.Error.SurfaceHasNoArea) continue;
                return e;
            };
            t.layout(viewport(win));
            relayouts += 1;
            rewrap = true;
            hovered = 0;
            continue;
        }

        if (capture and (frames == capture_at or (type_test and frames == 60))) {
            try checkPresentedFrame(
                gpa,
                &swapchain,
                &scene,
                fonts.atlas.view(),
                &t,
                if (!type_test) null else if (frames == capture_at)
                    "docs/demo-preedit.png"
                else
                    "docs/demo-typing.png",
            );
            if (driver.vnc) |v| {
                try compareWithCompositor(gpa, &swapchain, v);
                try cursorAtScale(win, &driver, v);
            }
            const compared = !screencopy_check or try compareWithScreencopy(gpa, &swapchain, win);
            if (compared and (!type_test or frames == 60)) {
                capture = false;
                if (sweep == 0 and !type_test) break;
            }
        }
        if (sweep > 0 and frames >= sweep) break;
        if (scroll_test > 0 and scroll_sent >= scroll_test) break;
        if (hold_ns > 0 and nowNs() - started_ns > hold_ns) break;
        // Long enough after the last scripted keystroke for the frame it
        // produced to have been presented.
        if (type_test and script_at >= script.len and win.keys.len() == 0 and frames >= script.len * 4 + 20) break;
    }

    if (frames == 0) return;
    if (fonts.atlas.grown > 0) std.debug.print(
        "\nthe glyph atlas grew {d} times, to {d}x{d}, {d:.0}% full\n",
        .{ fonts.atlas.grown, fonts.atlas.w, fonts.atlas.h, fonts.atlas.fillRatio() * 100 },
    );
    if (win.scale_changes > 0 or rebuilds > 0) std.debug.print(
        "\nthe scale changed {d} times, to {d} last (from {s}); the tree was rebuilt for it {d} times\n",
        .{ win.scale_changes, win.scale, @tagName(win.scale_source), rebuilds },
    );
    std.debug.print(
        \\
        \\{d} frames
        \\  frames that did any layout work   {d} ({d:.1}%) -- {d} were window resizes
        \\  frames that rebuilt the scene     {d} ({d:.1}%)
        \\  mean CPU per frame                {d} ns
        \\  worst CPU in one frame            {d} ns
        \\  mean CPU on the {d} frames that changed nothing   {d} ns
        \\
        \\{d} keystrokes handled, {d} left for the application
        \\  keys dropped because the queue filled   {d}
        \\  {d} edits: mean {d} ns each, worst {d} ns
        \\  {d} caret moves with no reshape: mean {d} ns each, worst {d} ns
        \\  the same line shaped again, hot         {d} ns ({d} samples)
        \\  atlas re-uploads                        {d}, mean {d} ns each
        \\  text-input focus gained {d} times, {d} resyncs sent, {d} stale `done` events
        \\  input-method events: {d} done, {d} preedit, {d} commit, {d} delete_surrounding
        \\  {d} scrolls, mean {d} ns each
        \\
        \\The CPU figure is everything between the pointer moving and the quads
        \\being ready to upload: hit test, layout flush, scene build. Timing the
        \\three separately costs more than the work does -- two more clock reads
        \\per frame moved the mean by 70% -- so the split is measured in
        \\`zig build bench` instead, where it can be amortised.
        \\
    , .{
        frames,
        frames_with_layout,
        100 * @as(f64, @floatFromInt(frames_with_layout)) / @as(f64, @floatFromInt(frames)),
        relayouts,
        frames_with_scene,
        100 * @as(f64, @floatFromInt(frames_with_scene)) / @as(f64, @floatFromInt(frames)),
        cpu_total_ns / frames,
        cpu_worst_ns,
        idle_frames,
        if (idle_frames == 0) 0 else idle_cpu_ns / idle_frames,
        keystrokes,
        unhandled,
        win.keys.dropped,
        edits,
        if (edits == 0) 0 else edit_ns_total / edits,
        edit_worst_ns,
        places,
        if (places == 0) 0 else place_ns_total / places,
        place_worst_ns,
        if (hot_shapes == 0) 0 else hot_ns_total / hot_shapes,
        hot_shapes,
        atlas_uploads,
        if (atlas_uploads == 0) 0 else upload_ns_total / atlas_uploads,
        win.ime_enters,
        win.ime_resyncs,
        win.stale_dones,
        win.ime_events.done,
        win.ime_events.preedit,
        win.ime_events.commit,
        win.ime_events.delete,
        scrolls,
        if (scrolls == 0) 0 else scroll_ns_total / scrolls,
    });
    if (win.ime_error) |e| std.debug.print("the input-method path reported {s}\n", .{@errorName(e)});
    if (bridge) |b| std.debug.print(
        "\naccessibility: {d} dbus calls served, {d} events emitted, {d} listeners\n",
        .{ b.calls_served, b.events_emitted, b.listeners() },
    );
}
