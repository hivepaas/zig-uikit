//! Builds a window's worth of interface, rasterises it with the software
//! reference rasteriser, and writes a PPM.
//!
//! There is no window and no GPU involved. The point is that the scene layer
//! can be looked at before either of those exists, and that the image shows
//! the three things that are hard to get right and easy to assert wrongly
//! about: a clipped scrolling list whose overflowing rows are culled, a popover
//! that escapes the clip of the panel that owns it, and borders that meet their
//! fills without a seam.
//!
//! The text is real: shaped by HarfBuzz, rasterised by FreeType, and set in
//! Vietnamese on purpose. Vietnamese stacks a tone mark over a vowel that may
//! already carry a diacritic, so `tiếng Việt` is the shortest string that
//! tells you whether the text stack actually shapes or merely maps codepoints
//! to glyphs. An earlier version of this file drew labels as grey bars, which
//! was honest about there being no text and useless for finding out whether
//! the text was right.

const std = @import("std");
const ui = @import("zig-uikit");
const text = @import("zig-uikit-text");

const Tree = ui.Tree;
const Color = ui.Color;
const Index = ui.Index;

const bg = Color.hex(0x1E1F22);
const chrome = Color.hex(0x2B2D30);
const panel = Color.hex(0x26282C);
const card = Color.hex(0x2F3135);
const line = Color.hex(0x3C3F44);
const accent = Color.hex(0x4C7EF3);
/// The highlight a window writes over whatever is under the pointer, and the
/// colour the button's own hovered state uses, so that the one thing with a
/// widget behind it lights up the same as the things without.
pub const hover_tint = Color.hex(0x3D4450);
const dim = Color.hex(0x6E7177);
const bright = Color.hex(0x9AA0A6);
const row_alt = Color.hex(0x33363B);

const width = 900;
const height = 560;

/// The field holding a composition in progress, so `main` can write a
/// magnified crop of it. A module-level variable because this is a demo tool
/// and threading a return value through three callers to carry one index would
/// be worse than saying so here.
pub var composition_field: Index = std.math.maxInt(Index);
/// The width of that field's text, so the crop can show its end rather than a
/// guessed offset that moves whenever the string does.
pub var composition_text_w: f32 = 0;

/// The field `window_demo.zig` types into.
///
/// A `ui.TextField` and nothing else: it owns the document, the lines, the
/// caret, the selection and the underline, and the two hundred lines that
/// used to be here -- reshaping on a keystroke, placing the overlays, finding
/// the byte under a click -- are in `src/text_field.zig` now. What is left in
/// this file is the box the field is drawn in, which is the part that is
/// genuinely an application's business.
///
/// Null when `buildUi` was given no fonts: there is nothing to type into when
/// there is no shaper. See `label`.
pub var editable: ?ui.TextField = null;

/// The font and atlas the widgets shape through, in a place that does not
/// move: a `Shaper` holds a pointer to this. Module-level because the widgets
/// outlive `buildUi`, and a widget whose shaper pointed at a dead stack frame
/// is a bug this file is not going to reintroduce. One for both of them,
/// because both set their text in the interface font.
pub var ui_shaper: text.FontShaper = undefined;

/// The clipped list, for the demo tools that scroll it without a pointer.
/// The side the atlas starts at, when not the default: the window demos'
/// `--atlas`, which starts it small so that it has to grow -- while the
/// interface is built, and again in the middle of a run when typing brings
/// glyphs it has not drawn yet.
pub var atlas_side: ?u16 = null;

pub var list_panel: Index = std.math.maxInt(Index);
/// Its scroll bar. It keeps no scroll position of its own -- it is a view of
/// `list_panel`'s -- so the tools that scroll with the wheel or with a key
/// need only call `refresh` and the thumb follows.
pub var list_bar: ?ui.ScrollBar = null;
/// The same box, scrolled the other way. Two bars over one element is the
/// case AT-SPI's orientation states exist for: the roles and the names are
/// identical and only `horizontal`/`vertical` tells a client them apart.
pub var list_hbar: ?ui.ScrollBar = null;
/// The sidebar's radio group, and the storage for its members.
///
/// The widget allocates nothing: the caller owns the members, which is why
/// this is an array here rather than something with a `deinit` to forget.
/// It drives nothing else in this interface on purpose -- the check box
/// already shows one control changing another's state, and what this is
/// here to show is exclusivity, one Tab stop for three choices, and the
/// arrow keys inside it.
pub var sort_items: [3]ui.radio.Radio = .{ .{}, .{}, .{} };
pub var sort_by: ?ui.RadioGroup = null;

/// The two lists, and the caller-owned storage for their rows. Both were
/// hand-rolled here until a measurement said the shape was wrong in a way
/// nothing on screen could show; `src/list.zig` has the sentence Orca read
/// out. The widget owns the box, the rows and the rule that the box holds
/// nothing but rows. What is *in* a row is still this file's, which is why
/// these two lists can be the same widget at all: one row is a swatch and a
/// caption, the other is a dot, a name, a size and a date.
pub var nav_rows: [9]ui.list.Item = @splat(.{});
pub var nav_list: ?ui.List = null;
/// Not selectable, unlike the sidebar: there is no current file, and twenty
/// rows each reporting "not selected" would be saying something untrue
/// twenty times. `list.Selection` is a union so that this is a choice of
/// shape rather than a flag left unset.
pub var file_rows: [row_total]ui.list.Item = @splat(.{});
pub var file_list: ?ui.List = null;

/// The accessibility tree `buildUi` registers its nodes in, when the caller
/// wants one: a screen reader's view of the same interface. Null for the
/// software and GPU demos, which have no screen reader to talk to.
///
/// What is registered is what a person would name: each label as static
/// text, each card as a group, the button, and the typeable field as a text
/// field. The layout elements in between -- rows, spacers, the three elements
/// of each overlay -- are not, which is the reason the accessibility tree is a
/// separate tree; see `access.zig`.
pub var access_tree: ?*ui.access.Tree = null;
/// The typeable field's node, for the window to attach the document to.
pub var editable_node: ui.access.NodeId = ui.access.no_node;
/// The popover's button, for a window that gives it focus and lets it be
/// pressed. The widget owns its paint: see `src/button.zig` for what having
/// two owners of it did.
pub var ok_button: ?ui.Button = null;
/// The popover's check box, which governs whether the button is enabled.
///
/// **Registered before the button, because it is drawn above it.** Focus
/// order is the accessibility tree's registration order, which `focus.zig`
/// says is reading order -- so a control registered out of visual order is a
/// Tab order that disagrees with the screen, and that is the bug this kind of
/// wiring invites. The window demos' `--focus` scripts and `tabOrder` in this
/// file both depend on where this sits in that order -- ~~the first thing Tab
/// stops at~~ the second, since the sidebar became one stop of its own and
/// the sidebar is registered first because it is drawn first.
pub var agree: ?ui.CheckBox = null;
/// The popover itself, for a window that tests what is hit where it covers
/// other things.
pub var popover_el: Index = std.math.maxInt(Index);
fn register(t: *Tree, el: Index, info: ui.access.Info) !ui.access.NodeId {
    const at = access_tree orelse return ui.access.no_node;
    return at.add(t, el, info);
}

/// What the editable field starts out holding.
///
/// Chosen so that the field is interesting before anyone types: multi-byte
/// characters, word boundaries an ASCII word-scan would get wrong, and enough
/// of it to wrap, so that the arrow keys have more than one line to move
/// between. It ends on a space so that a composition started at the caret
/// reads as a new word rather than running into the last one.
pub const editable_initial =
    "Gõ vào đây: ô này tự xuống dòng khi chữ dài hơn bề ngang của nó, " ++
    "và mũi tên lên xuống đi được giữa các dòng. Gõ thử: tiếng ";

pub const caret_color = Color.white;
pub const selection_color = Color.hex(0x2F4B8F);

/// The demo's accessors onto the field the three tools share.
///
/// Every one of them is a line over `ui.TextField`, and that is the point:
/// what used to be here was a reshape function, a hit test and a rectangle
/// lookup, about a hundred and fifty lines of it, and all three are now in
/// `src/text_field.zig` where something other than a demo can use them.
/// These exist so that the tools do not each unwrap the same optional.
pub fn editableLines() ?*const ui.text_layout.Wrapped {
    if (editable) |*e| return e.lines();
    return null;
}

/// Selects a range in the typeable field, so the published screenshots show
/// the widget drawing a selection rather than a bare caret.
///
/// Only the two still renderers call it. The window demos type into this
/// field, and starting them with a selection would make the first keystroke
/// replace it -- a different test from the one they run.
///
/// The range crosses the line break on purpose: that is two rectangles, which
/// is the shape a selection actually has and the thing a single rectangle
/// around the range would get wrong.
pub fn selectForPicture() !void {
    const e = if (editable) |*p| p else return;
    const s = e.doc.text();
    const a = std.mem.indexOf(u8, s, "tự xuống dòng") orelse return;
    const tail = "các dòng";
    const b = std.mem.indexOf(u8, s, tail) orelse return;
    try e.doc.setSelection(a, b + tail.len);
    e.invalidate();
}

/// Reshapes the field if a keystroke, a click or a relayout has made it stale.
pub fn refreshEditable(t: *Tree) !void {
    if (editable) |*e| try e.refreshIfNeeded(t);
}

/// Moves the scroll bar's thumb to wherever the list is scrolled to now.
///
/// Called after layout and after anything that scrolls, by every tool that
/// builds this interface. Its own call and not folded into
/// `refreshEditable`, because the two are not the same thing: that one
/// reshapes text, this one reads a scroll offset, and a function that did
/// both would be named after neither.
///
/// Cheap to call every frame: `ScrollBar.refresh` writes only when the thumb
/// would actually land somewhere else.
/// The bars this interface has, in the order a pointer should be offered
/// them. One list, so that hovering, pressing, dragging, refreshing and the
/// windowless walk cannot disagree about how many there are -- which is the
/// bug a second `if (list_hbar) |*b|` beside every `if (list_bar) |*b|`
/// would be waiting to become.
pub fn bars() []const *ui.ScrollBar {
    const S = struct {
        var buf: [2]*ui.ScrollBar = undefined;
    };
    var n: usize = 0;
    if (list_bar) |*b| {
        S.buf[n] = b;
        n += 1;
    }
    if (list_hbar) |*b| {
        S.buf[n] = b;
        n += 1;
    }
    return S.buf[0..n];
}

pub fn refreshBars(t: *Tree) !void {
    for (bars()) |b| _ = try b.refresh(t);
}

pub fn editableWrapWidth(t: *const Tree) f32 {
    if (editable) |*e| return e.wrapWidth(t);
    return 0;
}

pub fn editableRangeRect(t: *const Tree, r: ui.Range) ui.Rect {
    if (editable) |*e| return e.rangeRect(t, r);
    return .{};
}

pub fn editableHit(t: *const Tree, p: ui.Point, clamp: bool) ?ui.editing.Hit {
    if (editable) |*e| return e.hit(t, p, clamp);
    return null;
}

/// Paints what focus changes, for both windows: the button's two focus bits,
/// and the field's selection grey when the field does not have focus, as an
/// inactive selection is drawn. The caret is the window's, because it also
/// depends on the window having the keyboard.
///
/// Called when focus or the press changes, which is why the button's hover
/// bit is set elsewhere and *not* reset here: this function used to recompute
/// the whole paint, and so wiped a hover highlight that was still true.
pub fn paintFocus(t: *Tree, focused: ui.access.NodeId, press: ui.focus.Press) void {
    if (ok_button) |*b| {
        b.setFocus(focused, press);
        _ = b.refresh(t);
    }
    if (agree) |*c| {
        c.setFocus(focused, press);
        _ = c.refresh(t);
    }
    if (sort_by) |*g| {
        g.setFocus(focused, press);
        _ = g.refresh(t);
    }
    if (editable) |*ed| ed.setSelectionColor(
        t,
        if (focused == editable_node) selection_color else Color.hex(0x464A52),
    );
}

/// Tells each control whether the pointer is on it, and says whether any of
/// them took it.
///
/// A window's generic hover highlight saves the `Paint` it finds under the
/// pointer and writes a tint over it. On a widget that is a second owner of a
/// value the widget owns, which produced a highlight that stopped working
/// after the first click and a focus ring that vanished when the pointer left
/// -- both measured; see `src/button.zig`. So the window asks here first, and
/// where the answer is yes it leaves the paint alone.
///
/// Every control is told, not just the one under the pointer: the pointer
/// leaving a control is as much a change as arriving on one, and a version
/// that returned early on the first hit would leave the other one lit.
pub fn hoverControl(t: *Tree, el: Index) bool {
    var on = false;
    if (ok_button) |*b| {
        const in = b.contains(t, el);
        b.setHovered(in);
        _ = b.refresh(t);
        on = on or in;
    }
    if (agree) |*c| {
        const in = c.contains(t, el);
        c.setHovered(in);
        _ = c.refresh(t);
        on = on or in;
    }
    if (sort_by) |*g| {
        g.setHovered(t, el);
        _ = g.refresh(t);
        on = on or g.indexOf(t, el) != null;
    }
    // Both lists, and the whole of each list's box rather than only its rows.
    // The sidebar lights the row under the pointer; the file list is `.none`
    // and lights nothing, and answers yes anyway -- the rows and the gaps
    // between them are the list's paint either way, and a generic tint over
    // them would be the second owner `src/button.zig` measured.
    if (nav_list) |*l| {
        l.setHovered(t, el);
        _ = l.refresh(t);
        on = on or l.contains(t, el);
    }
    if (file_list) |*l| {
        l.setHovered(t, el);
        _ = l.refresh(t);
        on = on or l.contains(t, el);
    }
    for (bars()) |b| {
        // The *thumb*, not the bar: pointing at the groove is not pointing
        // at the thing you can drag, and lighting the thumb for it would
        // say it was. A drag keeps it lit wherever the pointer has got to,
        // which is the widget's own rule and not this one's.
        b.setHovered(b.onThumb(t, el));
        _ = b.refresh(t) catch {};
        // The whole bar, though: the groove is painted by the widget too,
        // so the generic tint must keep off all of it.
        on = on or b.contains(t, el);
    }
    return on;
}

/// What a pointer event is: the three the window demos pop off their queues.
pub const PointerKind = enum { down, dragged, up };

/// Offers a pointer event to the scroll bar, and says whether it took it.
///
/// **This is the capture.** Once the thumb is held, every move and the
/// release belong to the bar even when the pointer has wandered off it, out
/// of the list, and over the text field. A `.dragged` is routed by asking
/// the bar whether it is holding something -- not by asking the scene what
/// is under the pointer, which is the version that drops the drag the moment
/// the pointer leaves the thumb.
///
/// It is the shape `TextField` already uses: the widget keeps the gesture and
/// the loop offers it everything, rather than the loop keeping a capture
/// target and routing to it. Two widgets can then be mid-gesture without the
/// loop arbitrating, and neither of them has to be told it lost.
///
/// A `true` means the caller does nothing else with the event: no focus
/// change, no press arming, no selection. It lives here rather than in the
/// window demos so that both of them and the walk in `main` drive the same
/// code, which is the thing the `--focus` scripts cannot say of themselves.
pub fn pointerToBar(t: *Tree, sc: *const ui.Scene, kind: PointerKind, p: ui.Point) !bool {
    switch (kind) {
        .down => {
            // A press *is* routed by the scene, because a press is how a
            // gesture starts and there is nothing yet to belong to. With two
            // bars the scene is also what decides *which*: they do not
            // overlap -- the corner between them is left blank for exactly
            // this reason -- so at most one of them contains the element
            // under the pointer and the order of this loop never matters.
            const el = sc.hitTest(p) orelse return false;
            for (bars()) |bar| {
                if (!bar.contains(t, el)) continue;
                if (bar.press(t, p)) return true;
                // On the groove: a page towards the pointer, on that bar's
                // own axis. Which of a page and a jump to the point a
                // platform does by default is a real disagreement and one
                // this repository has not measured, so the widget offers
                // both and this picks the conservative one.
                _ = try bar.page(t, p);
                // Taken either way: a press on the groove is not a press on
                // whatever the bar happens to be drawn over.
                return true;
            }
            return false;
        },
        // A drag and a release are routed by *holding*, not by the scene, so
        // two bars need no arbitration here either: only one can be holding,
        // because only one could have been pressed.
        .dragged => {
            for (bars()) |bar| {
                if (!bar.dragging()) continue;
                _ = try bar.drag(t, p);
                return true;
            }
            return false;
        },
        .up => {
            for (bars()) |bar| {
                if (!bar.dragging()) continue;
                bar.release();
                return true;
            }
            return false;
        },
    }
}

/// The accessibility states the nodes a press changed had **before** it, for
/// the bridge to turn into signals.
pub const Activated = struct {
    check_box: ?ui.access.State = null,
    button: ?ui.access.State = null,
    /// The member that lost the choice and the one that gained it, in that
    /// order. One press moves two nodes, as the check box moves two.
    radio: ?[2]ui.radio.Group.Moved = null,
    /// The same pair for the sidebar, where the bit is `selected` and not
    /// `checked`. Two roles, two states, one shape.
    list: ?[2]ui.list.List.Moved = null,
};

/// What a press on `node` *means* here, carried out.
///
/// `focus.Press` and `focus.activates` decide only *that* something was
/// activated; neither knows what a check box is. A button fires, and there is
/// nothing in a demo for it to do. The check box toggles, and enables or
/// disables the button it governs -- one control's value changing another
/// control's state, which is why it is worth having here at all: it is the
/// case `access.Tree.setState` and `atspi.Bridge.stateChanged` were written
/// for, driven by a person rather than by a probe.
///
/// Both states come back unfiltered. `stateChanged` sends nothing when the
/// difference between the two state sets is empty, so a toggle that left the
/// button alone needs no check here; see the gap in the capture in the
/// README.
pub fn activate(t: *Tree, node: ui.access.NodeId) Activated {
    // A radio button: choosing it unchooses whichever was chosen. This is
    // also what an *arrow* does, because on every desktop platform an arrow
    // inside a radio group chooses the one it moves to -- so the window
    // demos move focus with `focus.arrow` and then call this, rather than
    // having a second path that means the same thing.
    if (sort_by) |*g| if (g.indexOfNode(node)) |i| {
        return .{ .radio = g.choose(t, access_tree, i) };
    };
    // A row of the sidebar, which an arrow reached the same way it reaches a
    // radio: moving inside a group *is* choosing, on every desktop platform.
    // The file list is `.none` and has no node here to match, so this cannot
    // reach it.
    if (nav_list) |*l| if (l.indexOfNode(node)) |i| {
        return .{ .list = l.select(t, access_tree, i) };
    };
    const cb = if (agree) |*c| c else return .{};
    if (node != cb.node) return .{};
    var r: Activated = .{ .check_box = cb.toggle(t, access_tree) };
    if (ok_button) |*b| r.button = b.setDisabled(t, access_tree, !cb.checked);
    return r;
}

/// A point where the popover is painted over the field, in layout units: the
/// middle of where the two overlap. The popover is there on purpose; null if
/// a change to it no longer puts it there, which fails the test step that
/// needs it rather than testing nothing.
pub fn popoverOverField(t: *const Tree) ?ui.Point {
    const r = t.bounds(popover_el).intersect(t.bounds(editable.?.box));
    if (r.w < 8 or r.h < 8) return null;
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

/// A point on the label above the field, clear of the popover: content that
/// is not text and not a control, for the test steps that click or point off
/// the field. Clear of the popover because over it the step would be testing
/// the popover instead.
pub fn labelAboveField(t: *const Tree) ui.Point {
    const pop = t.bounds(popover_el);
    return .{ .x = pop.x + pop.w + 40, .y = t.bounds(editable.?.box).y - 40 };
}

/// The order Tab moves focus in, as the nodes it stops at, by asking
/// `ui.focus.next` from nothing until it comes back round. At most `out.len`
/// of them.
///
/// Here, in the shared interface, and not in a window, because it needs no
/// window: focus order is the accessibility tree's registration order and
/// `ui.focus` is a pure function over that tree. The window demos' `--focus`
/// scripts assert this order a step at a time, and on a machine whose
/// compositor delivers no frame callbacks they cannot run at all -- so the
/// order they assume is checked here, where it does run, by `main`.
pub fn tabOrder(
    at: *const ui.access.Tree,
    opt: ui.focus.Options,
    backward: bool,
    out: []ui.access.NodeId,
) []ui.access.NodeId {
    var n: usize = 0;
    var from = ui.access.no_node;
    while (n < out.len) {
        // `next` answers `from` itself when `from` is the only thing that
        // takes focus, so the wrap is detected by arriving back at the first
        // stop rather than by counting.
        const stop = ui.focus.next(at, from, backward, opt) orelse break;
        if (n > 0 and stop == out[0]) break;
        out[n] = stop;
        n += 1;
        from = stop;
    }
    return out[0..n];
}

/// More rows than the panel can show, so the clip and the culling both have
/// something to do.
const row_total = 20;

/// The fonts and the one atlas they share.
///
/// One atlas for every size and weight, not one per font. A glyph's cache key
/// is its glyph id in a particular `Font`, and a `Font` is a family at a size,
/// so three fonts filling one atlas is three disjoint sets of slots -- and one
/// atlas means one texture, which means the renderer still issues one draw
/// call for the whole window no matter how many fonts the interface uses.
pub const Fonts = struct {
    lib: text.Library,
    ui: text.Font,
    strong: text.Font,
    big: text.Font,
    atlas: text.Atlas,

    pub fn init(gpa: std.mem.Allocator) !Fonts {
        return initScaled(gpa, 1);
    }

    /// The same three fonts for a display with `scale` pixels per point: the
    /// sizes stay 13, 13 and 22 points and the bitmaps are rasterised at the
    /// device size, so the atlas grows with the square of the scale.
    pub fn initScaled(gpa: std.mem.Allocator, scale: f32) !Fonts {
        var lib = try text.Library.init();
        const side: u16 = atlas_side orelse @intFromFloat(512 * @ceil(scale));
        return .{
            .lib = lib,
            .ui = try lib.openScaled(gpa, "sans", 13, scale),
            .strong = try lib.openScaled(gpa, "sans:bold", 13, scale),
            .big = try lib.openScaled(gpa, "sans:bold", 22, scale),
            .atlas = try text.Atlas.init(gpa, side, side),
        };
    }

    pub fn deinit(self: *Fonts) void {
        self.atlas.deinit();
        self.big.deinit();
        self.strong.deinit();
        self.ui.deinit();
        self.lib.deinit();
        self.* = undefined;
    }
};

/// A line of text as its own element, sized by the text.
///
/// `flex_shrink = 0` because a label has no sensible smaller size: shrinking it
/// does not reflow it -- there is no line breaker yet -- it just overlaps
/// whatever is beside it. Saying so is also what keeps the layout fast path
/// alive on a row that overflows; see `Style.flex_shrink`.
///
/// With no fonts, it draws the grey bar a design tool uses where text will go.
/// Both backends draw text now, so nothing in the repository asks for that;
/// it stays because `buildUi(t, null)` is the interface with no font
/// dependency at all, which is a useful thing to be able to lay out.
/// The grey bar a design tool draws where text will go, on an element that
/// already exists. Six units a codepoint and seven tall are a stand-in for
/// metrics, not metrics: with no font there are none to have.
fn placeholder(t: *Tree, el: Index, s: []const u8, c: Color) !void {
    const w = @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(s) catch s.len)) * 6;
    try t.setStyle(el, .{
        .width = .{ .fixed = w },
        .height = .{ .fixed = 7 },
        .flex_shrink = 0,
    });
    t.setPaint(el, .{ .background = c, .corner_radius = 3.5 });
}

fn label(t: *Tree, parent: Index, f: ?*text.Font, atlas: ?*text.Atlas, s: []const u8, c: Color) !Index {
    if (f == null or atlas == null) {
        const e = try t.appendChild(parent, .{});
        try placeholder(t, e, s, c);
        return e;
    }
    const e = try t.appendChild(parent, .{ .flex_shrink = 0 });
    t.setPaint(e, .{ .text_color = c });
    try text.setText(t, e, f.?, atlas.?, s);
    _ = try register(t, e, .{ .role = .static_text, .name = s });
    return e;
}

/// A paragraph broken into lines no wider than `max_width`.
///
/// One element and one `TextRun`, like a single-line label: the lines are
/// folded into the glyphs' `dy`, so nothing downstream knows the difference
/// and the element's box grows because `TextRun.height` counts them.
///
/// The width has to be given rather than discovered, and that is a real
/// limitation rather than a simplification for the demo: the width a paragraph
/// may use comes from layout, and layout needs the paragraph's size. A toolkit
/// that wraps text inside a content-sized box needs a measure pass that this
/// engine does not have. A fixed-width container has no such problem, which is
/// why the popover below is given one.
fn paragraph(
    t: *Tree,
    parent: Index,
    f: ?*text.Font,
    atlas: ?*text.Atlas,
    s: []const u8,
    max_width: f32,
    c: Color,
    alignment: ui.text_layout.Align,
) !Index {
    if (f == null or atlas == null) {
        const e = try t.appendChild(parent, .{
            .width = .{ .fixed = max_width },
            .height = .{ .fixed = 16 },
            .flex_shrink = 0,
        });
        t.setPaint(e, .{ .background = c, .corner_radius = 3.5 });
        return e;
    }
    // The run is copied onto the element, so these live no longer than the
    // call.
    var wbuf: ui.text_layout.Buffers = .{};
    defer wbuf.deinit(t.gpa);

    const e = try t.appendChild(parent, .{ .flex_shrink = 0 });
    t.setPaint(e, .{ .text_color = c });
    _ = try text.setWrappedText(t, e, f.?, atlas.?, s, &wbuf, .{ .width = max_width, .alignment = alignment });
    // One accessible node for the paragraph, not one per line: the lines are
    // a typesetting decision and a screen reader should not hear them.
    _ = try register(t, e, .{ .role = .static_text, .name = s });
    return e;
}

/// A bordered box that holds one line of text and whatever is drawn over it.
fn textField(t: *Tree, parent: Index) !Index {
    const field = try t.appendChild(parent, .{
        .axis = .row,
        // Content height with a floor, so a field whose text wraps grows
        // instead of clipping it. One line still comes out at `field_height`,
        // which is what the overlays' vertical centring assumes.
        .height = .content,
        .min_height = field_height,
        .flex_shrink = 0,
        .padding = field_padding,
        .align_items = .center,
    });
    t.setPaint(field, .{
        .background = card,
        .border_color = line,
        .border_width = 1,
        .corner_radius = 8,
    });
    return field;
}

/// The height of a text field's content box: everything the overlays below
/// measure from.
const popover_width = 250;
const popover_padding = 12;

const field_padding = 8;
const field_height = 34;
const field_inner_h = field_height - field_padding * 2;

/// A box at `(x, y)` in the coordinates of the run the field's label holds.
///
/// **One element.** It used to be four -- a zero-width anchor, a spacer whose
/// width was `x`, a column, and a spacer whose height was `y` -- with a
/// comment at every site naming the missing feature. `position: .absolute` is
/// that feature, and this is what it deleted.
///
/// The vertical offset is computed rather than inherited, because an
/// out-of-flow element is not centred by its parent's `align_items`. That is
/// the one thing a caller has to know, and it is the price of the element not
/// being pushed around by its siblings either.
fn overlay(t: *Tree, field: Index, x: f32, y: f32, w: f32, h: f32, run_h: f32, c: Color) !Overlay {
    const box = try t.appendChild(field, .{
        .position = .absolute,
        .left = @max(0, x),
        .top = @max(0, (field_inner_h - run_h) / 2) + y,
        .width = .{ .fixed = @max(0, w) },
        .height = .{ .fixed = h },
    });
    t.setPaint(box, .{ .background = c, .corner_radius = if (h > 4) 2 else 0 });
    return .{ .box = box };
}

/// An overlay whose geometry can be changed afterwards.
pub const Overlay = struct {
    box: Index,
};

/// Moves an overlay to `x` and resizes it to `w`, both in run coordinates.
///
/// A width of zero leaves nothing visible: the scene builder culls a
/// zero-width quad, so an empty selection needs no special case here.
///
/// One `setStyle` on one out-of-flow element, so the flush that follows
/// recomputes that element and places it, and touches nothing else. Moving the
/// spacer that used to stand for `x` was a size change that climbed to the row
/// and re-ran it.
pub fn moveOverlay(t: *Tree, o: Overlay, x: f32, y: f32, w: f32) !void {
    var st = t.style(o.box);
    st.left = @max(0, x);
    st.top = @max(0, y);
    st.width = .{ .fixed = @max(0, w) };
    try t.setStyle(o.box, st);
}

/// `moveOverlay` with a height: a selection block that covers several lines.
pub fn placeOverlay(t: *Tree, o: Overlay, x: f32, y: f32, w: f32, h: f32) !void {
    var st = t.style(o.box);
    st.left = @max(0, x);
    st.top = @max(0, y);
    st.width = .{ .fixed = @max(0, w) };
    st.height = .{ .fixed = @max(0, h) };
    try t.setStyle(o.box, st);
}

fn spacer(t: *Tree, parent: Index) !Index {
    return t.appendChild(parent, .{ .width = .{ .grow = 1 }, .height = .{ .fixed = 1 } });
}

/// The interface itself, shared with `gpu_demo.zig` so that the GPU and the
/// software rasteriser are compared on the same scene rather than on two
/// things that look alike.
/// `fonts` may be null, which draws placeholder bars instead of text; see
/// `label`.
pub fn buildUi(t: *Tree, fonts: ?*Fonts) !void {
    const atlas: ?*text.Atlas = if (fonts) |f| &f.atlas else null;
    const ui_font: ?*text.Font = if (fonts) |f| &f.ui else null;
    const strong_font: ?*text.Font = if (fonts) |f| &f.strong else null;
    const big_font: ?*text.Font = if (fonts) |f| &f.big else null;
    // Set before anything is built, because both widgets take a `Shaper`
    // pointing at it and the button is built before the field.
    if (ui_font) |f| ui_shaper = .{ .font = f, .atlas = atlas.? };
    t.setPaint(t.root(), .{ .background = bg });
    // `align_items` defaults to `.start` here, where CSS defaults it to
    // `stretch`. Every container that should fill its parent across its axis
    // therefore has to say so. Whether the default is the right one is a
    // separate question from this demo; it is called out in the README.
    try t.setStyle(t.root(), .{ .axis = .col, .align_items = .stretch });

    // --- title bar ---
    const title = try t.appendChild(t.root(), .{
        .axis = .row,
        .height = .{ .fixed = 36 },
        .flex_shrink = 0,
        .padding = 12,
        .gap = 8,
        .align_items = .center,
    });
    t.setPaint(title, .{ .background = chrome });
    for ([_]u32{ 0xFF5F57, 0xFEBC2E, 0x28C840 }) |rgb| {
        const dot = try t.appendChild(title, .{
            .width = .{ .fixed = 12 },
            .height = .{ .fixed = 12 },
            .flex_shrink = 0,
        });
        t.setPaint(dot, .{ .background = Color.hex(rgb), .corner_radius = 6 });
    }
    _ = try spacer(t, title);
    _ = try label(t, title, ui_font, atlas, "zig-uikit — bản thử nghiệm", bright);
    _ = try spacer(t, title);
    // Not decoration: none of these characters is in the family fontconfig
    // matched for `sans`, so before font fallback existed every one of them
    // was that font's empty `.notdef` box -- and nothing said so. They are in
    // the title bar because that is where a wrong one would be obvious.
    _ = try label(t, title, ui_font, atlas, "日本語 한국어 Ελληνικά →", dim);
    // A right-to-left line with a Latin word inside it. Shaped as one
    // right-to-left buffer, `zig` comes out `giz` -- which is the point of
    // putting a word here that anyone can check rather than a line of Hebrew
    // that only some readers can.
    _ = try label(t, title, ui_font, atlas, "אבג zig דהו", dim);

    // --- body ---
    const body = try t.appendChild(t.root(), .{
        .axis = .row,
        .height = .{ .grow = 1 },
        .align_items = .stretch,
    });

    // --- sidebar, with the selected row owning a popover ---
    const sidebar = try t.appendChild(body, .{
        .axis = .col,
        .width = .{ .fixed = 200 },
        .flex_shrink = 0,
        .padding = 10,
        .gap = 4,
        .align_items = .stretch,
    });
    t.setPaint(sidebar, .{ .background = panel });
    // A list of places to go, with a current one. The box holding the rows is
    // the widget's and not this file's, which is the point: the `list` role
    // used to sit on `sidebar`, which also holds a heading and the radio
    // group, so a client walking up from a radio button passed through a
    // nine-item list and Orca said "Điều hướng, List with 9 items" before
    // mentioning the radio. A box the caller owns is a box the caller can put
    // a heading in.
    const nav_names = [_][]const u8{
        "Trang chủ",
        "Dự án",
        "Tài liệu",
        "Hình ảnh",
        "Âm nhạc",
        "Tải về",
        "Đã lưu",
        "Thùng rác",
        "Cài đặt",
    };
    // `.one` and not `.none`: every row reports `selectable` and one reports
    // `selected`, and the highlight on screen is exactly what that bit means.
    nav_list = try ui.List.init(t, access_tree, sidebar, "Điều hướng", &nav_rows, &nav_names, .{ .one = 2 }, .{
        .row_height = 28,
        .padding = 7,
        .gap = 8,
        .spacing = 4,
        .corner_radius = 6,
        .row_selected = accent,
    }, .{ .flex_shrink = 0, .align_items = .stretch });
    for (nav_list.?.items, nav_names) |it, name| {
        const selected = it.selected;
        const row = it.box;
        const row_node = it.node;
        const icon = try t.appendChild(row, .{
            .width = .{ .fixed = 14 },
            .height = .{ .fixed = 14 },
            .flex_shrink = 0,
        });
        t.setPaint(icon, .{
            .background = if (selected) Color.white else dim,
            .corner_radius = 4,
        });
        _ = try label(t, row, ui_font, atlas, name, if (selected) Color.white else bright);

        if (!selected) continue;

        // Out of flow, so it neither pushes the row's contents around nor is
        // pushed by them. This used to be a zero-width anchor with the popover
        // hanging off it, and the comment here used to say what feature was
        // missing.
        const pop = try t.appendChild(row, .{
            .axis = .col,
            .position = .absolute,
            // A definite width now, because the paragraph inside it has to be
            // broken to something and the width a content-sized box would end
            // up with is not known until after the text is laid out. See
            // `paragraph`.
            .width = .{ .fixed = popover_width },
            .flex_shrink = 0,
            .padding = popover_padding,
            .gap = 8,
        });
        t.setPaint(pop, .{
            .background = Color.hex(0x3A3D42),
            .border_color = Color.hex(0x51555C),
            .border_width = 1,
            .corner_radius = 10,
            .layer = ui.layers.popover,
        });
        popover_el = pop;
        // The popover is a group, so its heading and its two paragraphs hang
        // under it. They were children of the window, which put a popover's
        // contents in the same flat run as the sidebar it covers -- and a
        // popover is the one thing on screen whose contents a screen reader
        // most needs to hear as a unit, because sighted users are told it is
        // one by its shadow.
        // Hung on the window rather than on the row, which is the one place
        // in this interface where the accessibility tree is *not* the layout
        // tree. In layout the popover is a child of this row, because that
        // is what makes it follow the row; in AT-SPI a popup is a sibling
        // near the top with a relation back to its anchor. Without the
        // override, tabbing into the check box inside it made Orca say
        // "Điều hướng, List with 9 items" and then read the popover's whole
        // body, because the check box was nine-items deep in the navigation.
        //
        // `popup_for` is the other half, and it is sent for conformance
        // rather than for effect: Orca reads that relation only in its GTK
        // script. The thing that changes what it says is the line above.
        _ = try register(t, pop, .{
            .role = .group,
            .name = "Tài liệu",
            .parent = ui.access.Tree.root,
            .popup_for = row_node,
        });
        _ = try label(t, pop, strong_font, atlas, "Tài liệu", Color.white);
        // One paragraph, broken by the line breaker. It used to be two labels
        // with the break typed in by hand, which is what a toolkit with no
        // line breaking makes you do.
        _ = try paragraph(
            t,
            pop,
            ui_font,
            atlas,
            "Thư mục này nằm trong hộp cuộn nhưng vẫn vẽ được ra ngoài.",
            popover_width - 2 * popover_padding,
            bright,
            .start,
        );
        // And one that mixes directions, because a line of it is not a slice
        // of the paragraph: it is broken in logical order and then reordered
        // per line. On screen the Hebrew reads right to left inside a
        // Vietnamese sentence that reads left to right, across a break.
        _ = try paragraph(
            t,
            pop,
            ui_font,
            atlas,
            "Trộn hướng: אבג דהו וזח טיכ ở giữa câu.",
            popover_width - 2 * popover_padding,
            bright,
            .start,
        );
        // A paragraph that *starts* right-to-left, so `.start` is its right
        // edge: it is set against the right of the popover, it wraps, and the
        // space the break consumed hangs off the left of the second line
        // rather than indenting it. All three were wrong a commit ago -- the
        // last two did not exist and the first put every line on the left.
        _ = try paragraph(
            t,
            pop,
            ui_font,
            atlas,
            "אבג דהו וזח טיכ zig למנ סעפ צקר שת אבג דהו",
            popover_width - 2 * popover_padding,
            bright,
            .start,
        );
        // Above the button and registered before it, so that Tab stops at
        // it first and reading order and focus order are the same thing. It
        // starts checked, which is also the more informative thing to draw:
        // an unchecked box is an empty square, a checked one is the indicator
        // and the mark inside it.
        agree = try ui.CheckBox.init(
            t,
            access_tree,
            pop,
            if (ui_font != null) ui_shaper.shaper() else null,
            "Tôi đồng ý",
            true,
            .{
                .box_checked = accent,
                .box_hovered = hover_tint,
                .box_armed = Color.hex(0x3A62C0),
                .border = Color.hex(0x5A6070),
                .ring = Color.hex(0xBFD3FF),
                .text = bright,
            },
            .{ .flex_shrink = 0 },
        );
        if (ui_font == null) try placeholder(t, agree.?.label, "Tôi đồng ý", bright);

        // A widget, not a box with a label and a ring painted by hand. The
        // look is the demo's; the rule for which state wins is the widget's.
        // Rebuilt rather than kept on a second `buildUi`, unlike the field:
        // a button has no document, so there is nothing in it to lose.
        ok_button = try ui.Button.init(
            t,
            access_tree,
            pop,
            if (ui_font != null) ui_shaper.shaper() else null,
            "Đồng ý",
            .{
                .background = accent,
                .hovered = hover_tint,
                .armed = Color.hex(0x3A62C0),
                .ring = Color.hex(0xBFD3FF),
                .text = Color.white,
            },
            .{ .flex_shrink = 0 },
        );
        // With no font the widget leaves its label empty, so the grey bar a
        // design tool draws where text will go is put there by hand, which is
        // what keeps `buildUi(t, null)` a picture of a button.
        if (ui_font == null) try placeholder(t, ok_button.?.label, "Đồng ý", Color.white);
    }

    // --- the radio group, at the foot of the sidebar ---
    //
    // After the popover in the tree, which is after it in reading order too:
    // the popover floats at the top of the sidebar and this sits at the
    // bottom. Registration order is focus order, so the two have to agree,
    // and here they do without anything being arranged for it.
    _ = try t.appendChild(sidebar, .{ .height = .{ .grow = 1 } });
    _ = try label(t, sidebar, strong_font, atlas, "Sắp xếp", bright);
    const sort_captions = [_][]const u8{ "theo tên", "theo cỡ", "theo ngày" };
    sort_by = try ui.RadioGroup.init(
        t,
        access_tree,
        sidebar,
        if (ui_font != null) ui_shaper.shaper() else null,
        "Sắp xếp",
        &sort_items,
        &sort_captions,
        1,
        .{
            .circle_chosen = accent,
            .circle_hovered = hover_tint,
            .circle_armed = Color.hex(0x3A62C0),
            .ring = Color.hex(0xBFD3FF),
            .text = bright,
        },
        .{},
    );
    if (ui_font == null) for (sort_by.?.items, sort_captions) |it, c| {
        try placeholder(t, it.label, c, bright);
    };

    // --- content ---
    const content = try t.appendChild(body, .{
        .axis = .col,
        .width = .{ .grow = 1 },
        .padding = 16,
        .gap = 14,
        .align_items = .stretch,
    });

    const cards = try t.appendChild(content, .{
        .axis = .row,
        .height = .{ .fixed = 100 },
        .flex_shrink = 0,
        .gap = 14,
        .align_items = .stretch,
    });
    const stats = [_][3][]const u8{
        .{ "Phần tử", "1 641", "trong một cây" },
        .{ "Dựng scene", "8,1 µs", "toàn bộ, mỗi khung" },
        .{ "Khung không đổi", "15 ns", "không cấp phát" },
    };
    for (stats) |cell| {
        const c = try t.appendChild(cards, .{
            .axis = .col,
            .width = .{ .grow = 1 },
            .padding = 12,
            .gap = 6,
        });
        t.setPaint(c, .{
            .background = card,
            .border_color = line,
            .border_width = 1,
            .corner_radius = 10,
        });
        _ = try register(t, c, .{ .role = .group, .name = cell[0] });
        _ = try label(t, c, ui_font, atlas, cell[0], bright);
        _ = try label(t, c, big_font, atlas, cell[1], Color.white);
        _ = try label(t, c, ui_font, atlas, cell[2], dim);
    }

    // --- what a text field looks like, drawn from the run and the document ---
    //
    // Two rows. The first is run-level: a selection and a caret, positioned by
    // `TextRun.rangeRect` and `caretX`. The second is document-level: a
    // `Document` holding a composition in progress, which is what
    // `docs/text-and-accessibility.md` §2 is about -- and the first picture
    // this project has produced of it.
    //
    // The positioning here is a workaround and says something true about the
    // toolkit. The scene builder paints an element's box, then its glyphs,
    // then its children, so there is no way to put a rectangle behind an
    // element's OWN text. Every overlay below is therefore a preceding
    // sibling, positioned by a zero-width anchor and a spacer -- the same
    // trick the popover uses, for the same missing feature: absolute
    // positioning. The spacer is also why an overlay cannot start left of the
    // label: a negative fixed width clamps to zero.
    {
        // The selection runs from the start of `tiếng` to the middle of the
        // Hebrew word, which is **two** rectangles with a gap between them:
        // the two Hebrew letters that are not selected are drawn to the LEFT
        // of the one that is, because that word runs the other way. One
        // rectangle around the whole range would highlight them, and so say
        // that the next keystroke deletes letters it will not touch.
        const field_text = "Nháy chuột vào đây: tiếng אבג Việt";
        const sel_start = std.mem.indexOf(u8, field_text, "tiếng").?;
        // Two bytes into the Hebrew: one letter of it, the rightmost.
        const sel_end = std.mem.indexOf(u8, field_text, "אבג").? + 2;

        const field = try textField(t, content);
        if (ui_font) |f| {
            // Shaped once up here because the overlays have to be created
            // before the label they sit behind, and their positions come from
            // the shaped run. `setText` below shapes again -- 2 us, with every
            // glyph already in the atlas -- rather than the demo reaching into
            // the element's run after the fact.
            const run = try f.shape(atlas.?, field_text);
            var rects: [4]ui.Rect = undefined;
            const n = run.rangeRects(sel_start, sel_end, &rects);
            for (rects[0..@min(n, rects.len)]) |r| {
                _ = try overlay(t, field, r.x, 0, r.w, r.h, run.height(), Color.hex(0x2F4B8F));
            }
            // The focus of the selection, which is inside the Hebrew word and
            // so on the left-hand side of the letter it is before.
            const cx = run.caretX(sel_end);
            _ = try overlay(t, field, cx, 0, 1, run.height(), run.height(), Color.white);
        }
        _ = try label(t, field, ui_font, atlas, field_text, bright);
    }
    {
        // A Telex composition caught mid-word: the document ends in "Vi" and
        // the input method is offering "ệt". On Wayland that offer is a
        // preedit string that never enters the document; on Windows the
        // processor would have written it in and marked the range provisional.
        // `displayText` returns the same two values either way -- the string
        // to lay out, and the byte range that is provisional -- so what
        // follows never learns which protocol it is talking to.
        var doc = ui.Document.init(t.gpa);
        defer doc.deinit();
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(t.gpa);

        _ = try doc.insert(.application, "Bộ gõ đang soạn dở chữ: tiếng Vi");
        try doc.setPreedit("ệt");
        const shown = try doc.displayText(&scratch);

        const field = try textField(t, content);
        composition_field = field;
        if (ui_font) |f| {
            const run = try f.shape(atlas.?, shown.text);
            composition_text_w = run.width;
            const c = shown.composing.?;
            const r = run.rangeRect(c.start, c.end);
            // Underlined, not highlighted: §2 says provisional text is drawn
            // differently and is part of the laid-out text, which is exactly
            // what a byte range over one run buys.
            _ = try overlay(t, field, r.x, run.ascent + 2, r.w, 1, run.height(), accent);
            _ = try overlay(t, field, r.x + r.w, 0, 1, r.h, run.height(), Color.white);
        }
        _ = try label(t, field, ui_font, atlas, shown.text, bright);
    }
    {
        // --- the field that is actually typed into ---
        //
        // The two rows above are pictures of a text field. This one is a text
        // field, and as of `ui.TextField` that sentence is a construction
        // call and not an essay: this file builds the box, the widget builds
        // everything inside it, and the window drains its key queue into
        // `field.key`.
        //
        // An input method is attached on both platforms, through
        // `NSTextInputClient` on a Mac and `zwp_text_input_v3` on Wayland,
        // and provisional text in it is underlined by the widget. The two
        // protocols disagree about where that text lives and neither this
        // file nor the widget ever finds out which one it is drawing.
        _ = try label(t, content, ui_font, atlas, "Gõ được thật — bàn phím, bộ gõ, và Document:", dim);

        const field = try textField(t, content);
        if (ui_font != null) {
            // Named by the label above it, as a form would be; its value is
            // the document, which the widget owns and the window attaches.
            // Registered before the field is built so that the node names the
            // box rather than the glyphs inside it.
            editable_node = try register(t, field, .{
                .role = .text_field,
                .name = "Gõ được thật",
                .state = .{ .focusable = true, .editable = true },
            });
            // Called a second time when a display change throws the whole
            // tree away: the elements are rebuilt and the document -- the
            // text somebody typed -- is kept, which is what `attach` is for.
            // Rebuilding the field instead would lose it.
            if (editable) |*e| {
                try e.attach(t, field, ui_shaper.shaper());
            } else {
                editable = try ui.TextField.init(t.gpa, t, field, ui_shaper.shaper(), editable_initial, .{
                    // The arrow keys have more than one line to move between,
                    // which is why the initial text is long enough to wrap.
                    .multiline = true,
                    .colors = .{
                        .caret = caret_color,
                        .selection = selection_color,
                        // The same colour and thickness as the composition
                        // row above, because it is the same thing drawn by
                        // the same rule.
                        .composition = accent,
                        .text = Color.white,
                    },
                });
            }
        } else {
            _ = try label(t, field, ui_font, atlas, editable_initial, Color.white);
        }
    }

    // --- the scrolling list: more rows than fit, clipped and culled ---
    //
    // The box and its bar in a row. The bar is a *sibling* and not a child:
    // `tree.zig` scrolls an out-of-flow child along with the content, as CSS
    // does, so a bar parented to the box would slide away as the list moved.
    // `.align_items = .stretch` because this engine defaults it to `.start`,
    // and without it the bar has no height to be a track in.
    // Two bars now, so two containers: a column holding the row, and the row
    // holding the box and the vertical bar. The horizontal one goes under
    // both, where a horizontal bar belongs.
    const list_col = try t.appendChild(content, .{
        .axis = .col,
        .height = .{ .grow = 1 },
        .gap = 6,
        .align_items = .stretch,
    });
    // The column holding the box and *both* bars is the `scroll pane`, which
    // is AT-SPI's shape for a scrolled view. Registered here rather than on
    // the box that clips, because this is the element that has all three
    // under it -- without it a bar's accessibility parent is whatever
    // happened to be registered above, and a bar that belongs to nothing is
    // what a screen reader was getting. It moved up one level when the
    // second bar arrived, because the row no longer holds both.
    _ = try register(t, list_col, .{ .role = .scroll_pane });
    const list_row = try t.appendChild(list_col, .{
        .axis = .row,
        .height = .{ .grow = 1 },
        .gap = 6,
        .align_items = .stretch,
    });
    // Every row's three cells, and the one name the row has, built before the
    // widget because it takes them all at once. `access.Tree.add` copies a
    // name, so these buffers only have to outlive the call.
    var name_store: [row_total][64]u8 = undefined;
    var size_store: [row_total][32]u8 = undefined;
    var when_store: [row_total][40]u8 = undefined;
    var full_store: [row_total][176]u8 = undefined;
    var names: [row_total][]const u8 = undefined;
    var sizes: [row_total][]const u8 = undefined;
    var whens: [row_total][]const u8 = undefined;
    var fulls: [row_total][]const u8 = undefined;
    for (0..row_total) |i| {
        names[i] = try std.fmt.bufPrint(&name_store[i], "Hàng thứ {d} — tiếng Việt đã được tạo hình", .{i + 1});
        sizes[i] = try std.fmt.bufPrint(&size_store[i], "{d} KB", .{(i + 1) * 37});
        whens[i] = try std.fmt.bufPrint(&when_store[i], "12 tháng 11, {d:0>2}:{d:0>2}", .{
            7 + (i % 12), (i * 7) % 60,
        });
        // The item's name is the whole row, all three cells, because that is
        // what the row says. The cells stay nodes of their own underneath it
        // -- as a GTK row's do -- so that flat review can still reach any one
        // of them; what the item adds is something saying they are one row of
        // twenty.
        fulls[i] = try std.fmt.bufPrint(&full_store[i], "{s}, {s}, {s}", .{ names[i], sizes[i], whens[i] });
    }
    // Rows wider than the box, which is what gives the horizontal bar
    // something to be. 844 against a 636-unit viewport, chosen so that the
    // name and the size still end exactly at the right edge and the column
    // after them is the part you scroll to -- a file list's shape, and the
    // reason a horizontal bar exists at all.
    //
    // `.none`: no row is current and none can be. The sidebar's `.one` is
    // the other half of the pair.
    file_list = try ui.List.init(t, access_tree, list_row, "Danh sách", &file_rows, &fulls, .none, .{
        .row_width = .{ .fixed = 844 },
        .row_height = 26,
        .padding = 8,
        .gap = 10,
        .spacing = 4,
        .corner_radius = 5,
        // Striped, which the widget works out from each row's own position
        // rather than from a colour written in here per row.
        .row_alt = row_alt,
    }, .{
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .padding = 8,
        .align_items = .stretch,
    });
    const list = file_list.?.box;
    list_panel = list;
    t.setPaint(list, .{
        .background = card,
        .border_color = line,
        .border_width = 1,
        .corner_radius = 10,
        .clip_children = true,
    });
    for (file_list.?.items, 0..) |it, i| {
        const row = it.box;
        const name = names[i];
        const size = sizes[i];
        const when = whens[i];
        const d = try t.appendChild(row, .{
            .width = .{ .fixed = 8 },
            .height = .{ .fixed = 8 },
            .flex_shrink = 0,
        });
        t.setPaint(d, .{
            .background = if (i % 3 == 0) accent else dim,
            .corner_radius = 4,
        });
        _ = try label(t, row, ui_font, atlas, name, bright);
        _ = try spacer(t, row);
        _ = try label(t, row, ui_font, atlas, size, dim);
        // The column that starts exactly at the right edge of the box. It is
        // in the row's accessible name above, because the row says it --
        // a screen reader reads what is there, not what happens to be on
        // screen, and this is the half of the row the bar exists to reach.
        const when_cell = try t.appendChild(row, .{
            .width = .{ .fixed = 200 },
            .flex_shrink = 0,
        });
        _ = try label(t, when_cell, ui_font, atlas, when, dim);
    }

    // Built after the rows, because its thumb is worked out from how much
    // content there is -- though not *read* until something lays out, which
    // is why `init` is happy before that and `refresh` is what writes.
    // Named, because the role alone would have a screen reader say only
    // "scroll bar 40%" with nothing to say what of.
    const bar_look: ui.scroll_bar.Look = .{
        .track = Color.hex(0x24262B),
        .thumb = Color.hex(0x4A4F58),
        .thumb_hovered = hover_tint,
        .thumb_dragged = Color.hex(0x7A818E),
    };
    list_bar = try ui.ScrollBar.init(t, access_tree, list_row, list, .vertical, "Danh sách", bar_look, .{});
    // The same box, the same name, the other axis. In a row of its own with
    // an empty square after it, because `attach` gives a horizontal bar
    // `grow = 1` and it would otherwise run the full width of the column --
    // under the vertical bar's track, where the two would overlap. The
    // corner where two bars meet belongs to neither of them, which is what
    // every toolkit that draws both leaves blank.
    const hbar_row = try t.appendChild(list_col, .{ .axis = .row, .gap = 6 });
    list_hbar = try ui.ScrollBar.init(t, access_tree, hbar_row, list, .horizontal, "Danh sách", bar_look, .{});
    _ = try t.appendChild(hbar_row, .{
        .width = .{ .fixed = bar_look.thickness },
        .height = .{ .fixed = bar_look.thickness },
        .flex_shrink = 0,
    });
}

pub const viewport: ui.Size = .{ .w = width, .h = height };

pub fn main() !void {
    const gpa = std.heap.smp_allocator;

    var fonts = try Fonts.init(gpa);
    defer fonts.deinit();

    var t = try Tree.init(gpa);
    defer t.deinit();
    // The still demo registers accessibility nodes too, although it draws no
    // frame and takes no key. Nothing in the picture depends on it -- `add`
    // records a node and touches neither layout nor paint, and the image this
    // writes is byte-identical with and without it -- and having the tree
    // here is what lets the Tab order below be checked on a machine that
    // cannot open a window.
    var at = try ui.access.Tree.init(gpa, "zig-uikit demo");
    defer at.deinit();
    access_tree = &at;
    try buildUi(&t, &fonts);
    t.layout(.{ .w = width, .h = height });

    // Lay out, wrap the editable field to the width layout gave it, lay out
    // again. The measure pass this engine does not have, done by hand at the
    // one call site that needs it: `buildUi` sets the field's text on one
    // line because it has no width to wrap to until this has happened.
    defer if (editable) |*e| e.deinit();
    try selectForPicture();
    try refreshEditable(&t);
    try refreshBars(&t);
    _ = t.flush();

    var sc = ui.Scene.init(gpa);
    defer sc.deinit();
    const s = try sc.build(&t);

    var fb = try ui.Framebuffer.init(gpa, width, height);
    defer fb.deinit();
    fb.clear(bg);
    ui.raster.drawScene(&fb, &sc, fonts.atlas.view());

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    // Written into docs/ rather than the working directory on purpose: it is
    // the screenshot in the README, so regenerating it is `zig build demo` and
    // the image in the repository cannot drift from the code that made it.
    const path = "docs/demo.png";
    try fb.writePng(io, path);

    // The underline under provisional text is one pixel tall in a 900x560
    // image, which is to say invisible in the screenshot. The README makes a
    // claim about it, so the README gets a picture it can be checked against.
    if (composition_field != std.math.maxInt(Index)) {
        const b = t.bounds(composition_field);
        // Just the end of the line: enough to show the committed text, the
        // provisional text under it, and the caret, without the popover that
        // overlaps the start of this field.
        const tail = 100;
        try writeCrop(gpa, io, &fb, .{
            .x = b.x + 8 + @max(0, composition_text_w - tail),
            .y = b.y,
            .w = tail + 14,
            .h = b.h,
        }, 3, "docs/demo-composition.png");
    }

    // The list scrolled right, which is the half of the horizontal bar's
    // story a still of the default state cannot tell: `docs/demo.png` shows
    // the bar with its thumb at the left, and this shows the column that was
    // off the right edge and the thumb that moved to reach it. A claim about
    // pixels, so it gets a picture, like the one-pixel underline above.
    if (list_hbar) |*h| {
        _ = try t.scrollBy(list_panel, 10_000, 0);
        try refreshBars(&t);
        _ = t.flush();
        _ = try sc.build(&t);
        fb.clear(bg);
        ui.raster.drawScene(&fb, &sc, fonts.atlas.view());
        const lb = t.bounds(list_panel);
        const hb = t.bounds(h.track);
        try writeCrop(gpa, io, &fb, .{
            .x = lb.x,
            .y = lb.y,
            .w = lb.w,
            .h = hb.y + hb.h - lb.y,
        }, 1, "docs/demo-scrolled.png");
        // Put it back, so nothing after this sees a list someone scrolled
        // for a photograph.
        _ = try t.scrollBy(list_panel, -10_000, 0);
        try refreshBars(&t);
        _ = t.flush();
        _ = try sc.build(&t);
    }

    // The Tab order, which no window is needed to decide. Printed as names
    // and roles because that is what it is asserted about: the `--focus`
    // scripts name the control each of their first steps expects, and a
    // control added to this interface in the wrong place would move them
    // without failing anything else here.
    var stops: [8]ui.access.NodeId = undefined;
    const order = tabOrder(&at, .{}, false, &stops);
    std.debug.print("Tab order:", .{});
    for (order, 0..) |id, i| {
        const n = at.get(id).?;
        std.debug.print("{s} {t} \"{s}\"", .{ if (i == 0) "" else " ->", n.role, n.name });
    }
    std.debug.print("\n", .{});
    // Shift-Tab is the same walk in reverse, which is a property of
    // `focus.next` and not of this interface -- but it is the step the
    // scripts take to get back to the field, so it is checked here and not
    // assumed.
    var back_stops: [8]ui.access.NodeId = undefined;
    const back = tabOrder(&at, .{}, true, &back_stops);
    var reversed = back.len == order.len;
    if (reversed) for (back, 0..) |id, i| {
        if (id != order[order.len - 1 - i]) reversed = false;
    };
    std.debug.print("Shift-Tab walks {s}\n", .{
        if (reversed) "the same stops in reverse" else "a DIFFERENT order, which is a bug",
    });
    if (!reversed) return error.FocusOrderDiverged;

    try writeCheckBoxStates(gpa, io, &fonts);

    std.debug.print(
        \\{d} elements, {d} visited, {d} quads emitted ({d} of them glyphs)
        \\{d} culled as entirely outside their clip, of {d} list rows and their contents
        \\{d} painting layers
        \\atlas {d}x{d}, {d:.1}% full
        \\{d} fallback faces opened ({s}), {d} characters with no glyph in any font
        \\wrote {s} ({d}x{d})
        \\
    , .{
        t.count(),
        s.visited,
        s.emitted,
        s.glyphs,
        s.culled,
        row_total,
        s.layers_used,
        fonts.atlas.w,
        fonts.atlas.h,
        fonts.atlas.fillRatio() * 100,
        fonts.ui.fallbacks.items.len + fonts.strong.fallbacks.items.len + fonts.big.fallbacks.items.len,
        if (fonts.ui.fallbacks.items.len > 0)
            std.fs.path.basename(fonts.ui.fallbacks.items[0].path)
        else
            "none",
        fonts.ui.missing + fonts.strong.missing + fonts.big.missing,
        path,
        width,
        height,
    });

    // Last, because it leaves the interface in whatever state the walk ends
    // in and both images are already written.
    std.debug.print("the keyboard half of `--focus`, with no window:\n", .{});
    var wrong = walkKeyboard(&t, &at);

    // The scene is rebuilt because the walk above wrote paint. Nothing it
    // wrote moves anything -- a colour is not a layout input -- so this is
    // belt and braces rather than a correction, and `hitTest` reads the
    // scene and not the tree.
    _ = t.flush();
    _ = try sc.build(&t);

    // The walk ends with focus in the field and the box checked, which is
    // where both passes below start. The second pass needs no reset for the
    // same reason: its last step puts it back there too.
    std.debug.print("the pointer half, GTK's rules (a click focuses what it presses):\n", .{});
    wrong += walkPointer(&t, &at, &sc, .{}, editable_node);
    std.debug.print("the pointer half, a Mac's rules (a click presses without focusing):\n", .{});
    wrong += walkPointer(&t, &at, &sc, ui.focus.Options.mac, editable_node);

    std.debug.print("who owns the paint under the pointer:\n", .{});
    wrong += walkHoverOwnership(&t);

    std.debug.print("the scroll bar, over the list this interface has:\n", .{});
    wrong += walkScroll(&t, &sc);

    std.debug.print("the accessibility tree's shape around the list:\n", .{});
    wrong += walkTreeShape(&at);

    std.debug.print("the same interface built for displays of other scales:\n", .{});
    wrong += try sameLayoutAtEveryScale(gpa);

    if (wrong > 0) {
        std.debug.print("{d} steps diverged\n", .{wrong});
        return error.FocusOrderDiverged;
    }
}

/// The interface built from scratch at 1, 1.25, 1.5, 1.75 and 2, laid out at
/// the same size in layout units, and every element's bounds compared with
/// scale 1's.
///
/// A display's scale changes the bitmaps and nothing else: a window moved to
/// another display keeps its shape, line breaks and all. It did not, before
/// the fonts were shaped at the layout size -- the list was 13 units longer
/// at 2 than at 1, and wrapped text was double-spaced at 2 because a line
/// height in device pixels was used as units -- and nothing here could say
/// so, because everything here ran at 1.
///
/// Last, because each build reattaches the editable field to a tree this
/// frees on return; the document, which is all it keeps, is the same for
/// every build.
fn sameLayoutAtEveryScale(gpa: std.mem.Allocator) !u32 {
    var want: std.ArrayList(ui.Rect) = .empty;
    defer want.deinit(gpa);
    var got: std.ArrayList(ui.Rect) = .empty;
    defer got.deinit(gpa);
    try layoutAt(gpa, 1, &want);
    var wrong: u32 = 0;
    for ([_]f32{ 1.25, 1.5, 1.75, 2 }) |scale| {
        got.clearRetainingCapacity();
        try layoutAt(gpa, scale, &got);
        var differ: usize = 0;
        var first: ?usize = null;
        if (got.items.len == want.items.len) {
            for (want.items, got.items, 0..) |a, b, i| {
                if (a.x != b.x or a.y != b.y or a.w != b.w or a.h != b.h) {
                    differ += 1;
                    if (first == null) first = i;
                }
            }
        }
        const ok = got.items.len == want.items.len and differ == 0;
        if (!ok) wrong += 1;
        std.debug.print("  at {d}: {d} elements, {d} placed differently from scale 1 -- {s}\n", .{
            scale, got.items.len, differ, if (ok) "ok" else "WRONG",
        });
        if (first) |i| std.debug.print("    the first is element {d}: {any} at 1, {any} here\n", .{ i, want.items[i], got.items[i] });
    }
    return wrong;
}

fn layoutAt(gpa: std.mem.Allocator, scale: f32, out: *std.ArrayList(ui.Rect)) !void {
    var fonts = try Fonts.initScaled(gpa, scale);
    defer fonts.deinit();
    var t = try Tree.init(gpa);
    defer t.deinit();
    var at = try ui.access.Tree.init(gpa, "zig-uikit demo");
    defer at.deinit();
    const was = access_tree;
    access_tree = &at;
    defer access_tree = was;
    try buildUi(&t, &fonts);
    t.layout(.{ .w = width, .h = height });
    try refreshEditable(&t);
    try refreshBars(&t);
    _ = t.flush();
    var i: Index = 0;
    while (i < t.count()) : (i += 1) try out.append(gpa, t.bounds(i));
}

/// The keyboard half of what the window demos' `--focus` scripts assert,
/// over this same interface and with no window.
///
/// Those scripts need a compositor that delivers frame callbacks; on a
/// machine without one they cannot run at all, which is how a Tab order that
/// a newly added control moved would go unnoticed until somebody else ran
/// them. Everything they say about Tab, Shift-Tab and Space is a pure
/// function of the accessibility tree and `ui.focus`, so it can be checked
/// here. What is left to them is the half this cannot do: the compositor,
/// the pointer, the input method, and the pixels.
///
/// It runs last because it leaves the interface in whatever state the walk
/// ends in, and both images are written before it.
fn walkKeyboard(t: *Tree, at: *ui.access.Tree) u32 {
    const Key = enum { tab, shift_tab, space, down, up };
    const Stop = enum { check_box, button, field, radio, place };
    const Step = struct {
        key: Key,
        stop: Stop,
        checked: bool,
        off: bool,
        /// Which member of the radio group is chosen -- and, whenever the
        /// stop is `radio`, which one has focus, because Tab arrives at the
        /// chosen one and an arrow chooses the one it moves to.
        chosen: usize,
        /// The same thing for the sidebar: which row is selected, and where
        /// focus is whenever the stop is `place`. It starts at 2, which is
        /// the row the interface is built with selected.
        place: usize = 2,
    };
    const steps = [_]Step{
        // The sidebar is the first stop now, because it is the first thing
        // registered and registration order is reading order. Tab arrives at
        // the row that is *selected*, not at the first row: the same rule
        // that puts Tab on the chosen radio, with `selected` in place of
        // `checked`.
        .{ .key = .tab, .stop = .place, .checked = true, .off = false, .chosen = 1, .place = 2 },
        // Inside it the arrows move, and moving selects -- which is what
        // every desktop list does, and the reason a row has no separate
        // press: a Space that selected would be a second owner of what the
        // arrows already move.
        .{ .key = .down, .stop = .place, .checked = true, .off = false, .chosen = 1, .place = 3 },
        .{ .key = .up, .stop = .place, .checked = true, .off = false, .chosen = 1, .place = 2 },
        // And out the other side: nine places are **one** Tab stop.
        .{ .key = .tab, .stop = .check_box, .checked = true, .off = false, .chosen = 1 },
        .{ .key = .space, .stop = .check_box, .checked = false, .off = true, .chosen = 1 },
        // The button is disabled now, so Tab goes straight past it -- into
        // the radio group, at the one that is chosen.
        .{ .key = .tab, .stop = .radio, .checked = false, .off = true, .chosen = 1 },
        // And out the other side: three choices are **one** Tab stop.
        .{ .key = .tab, .stop = .field, .checked = false, .off = true, .chosen = 1 },
        .{ .key = .shift_tab, .stop = .radio, .checked = false, .off = true, .chosen = 1 },
        .{ .key = .shift_tab, .stop = .check_box, .checked = false, .off = true, .chosen = 1 },
        .{ .key = .space, .stop = .check_box, .checked = true, .off = false, .chosen = 1 },
        .{ .key = .tab, .stop = .button, .checked = true, .off = false, .chosen = 1 },
        // Space on the button fires it and changes nothing.
        .{ .key = .space, .stop = .button, .checked = true, .off = false, .chosen = 1 },
        .{ .key = .tab, .stop = .radio, .checked = true, .off = false, .chosen = 1 },
        // Inside the group the arrows move, and moving chooses.
        .{ .key = .down, .stop = .radio, .checked = true, .off = false, .chosen = 2 },
        .{ .key = .down, .stop = .radio, .checked = true, .off = false, .chosen = 0 },
        .{ .key = .up, .stop = .radio, .checked = true, .off = false, .chosen = 2 },
        .{ .key = .tab, .stop = .field, .checked = true, .off = false, .chosen = 2 },
        // Back into the group at the one the user left it on, which is what
        // the Tab stop following the choice is for.
        .{ .key = .shift_tab, .stop = .radio, .checked = true, .off = false, .chosen = 2 },
        .{ .key = .shift_tab, .stop = .button, .checked = true, .off = false, .chosen = 2 },
    };

    var focused = ui.access.no_node;
    var wrong: u32 = 0;
    for (steps) |st| {
        switch (st.key) {
            .tab, .shift_tab => focused = ui.focus.next(at, focused, st.key == .shift_tab, .{}) orelse focused,
            .space => if (ui.focus.activates(at, focused, ui.KeyEvent.typed(" "))) {
                _ = activate(t, focused);
            },
            // Asked before anything else is given the key, which is what
            // lets a text field keep the same four keys for its caret: off a
            // group member this answers null and the field gets them.
            .down, .up => if (ui.focus.arrow(at, focused, st.key == .up)) |n| {
                focused = n;
                // What an arrow *means* is `activate`'s, the same function a
                // press goes through: one place that knows a row is selected
                // by arriving at it, rather than two.
                _ = activate(t, n);
            },
        }
        const want: ui.access.NodeId = switch (st.stop) {
            .check_box => agree.?.node,
            .button => ok_button.?.node,
            .field => editable_node,
            .radio => sort_by.?.items[st.chosen].node,
            .place => nav_list.?.items[st.place].node,
        };
        const node_off = at.get(ok_button.?.node).?.state.disabled;
        const node_checked = at.get(agree.?.node).?.state.checked;
        // The widget and the accessibility tree are asked separately. They
        // are kept in step by `setDisabled`, `setChecked` and `choose`, and
        // a check of only one of them would pass if that stopped being true.
        var radio_ok = sort_by.?.chosen == st.chosen;
        for (sort_by.?.items, 0..) |it, i| {
            if (it.chosen != (i == st.chosen)) radio_ok = false;
            if (at.get(it.node).?.state.checked != (i == st.chosen)) radio_ok = false;
        }
        // The same pair of questions for the sidebar, and the same reason
        // for asking both: the widget's own idea of what is selected and the
        // tree's are kept in step by `select`, and a check of one of them
        // would pass if that stopped being true. Every row, not just the
        // one: a second row left selected is exactly what exclusivity is.
        var place_ok = nav_list.?.current() == st.place;
        for (nav_list.?.items, 0..) |it, i| {
            if (it.selected != (i == st.place)) place_ok = false;
            if (at.get(it.node).?.state.selected != (i == st.place)) place_ok = false;
        }
        const ok = focused == want and radio_ok and place_ok and
            agree.?.checked == st.checked and node_checked == st.checked and
            ok_button.?.state.disabled == st.off and node_off == st.off;
        if (!ok) wrong += 1;
        std.debug.print("  {t:<9} -> {t:<9} checked={} button_off={} chosen={d} place={d} -- {s}\n", .{
            st.key, st.stop, st.checked, st.off, st.chosen, st.place, if (ok) "ok" else "WRONG",
        });
    }
    return wrong;
}

/// The pointer half of what the window demos' `--focus` scripts assert, over
/// this same interface and with no window.
///
/// `scene.hitTest` answers from the scene that was built to draw the picture,
/// and `focus.nodeAt`, `focus.onPress` and `focus.Press` are pure over the
/// two trees, so every step the scripts take with the pointer can be taken
/// here -- except the three things that genuinely need one: the compositor
/// deciding which surface a click belongs to, the timing that turns two
/// clicks into a double-click, and the pixels that come out.
///
/// `opt` is why this is worth running twice. The scripts disagree on purpose:
/// in GTK a click on a control focuses it, and on a Mac it presses it and
/// leaves the keyboard where it was. That is one boolean in `focus.Options`
/// and two scripts that cannot both be run on one machine -- but both can be
/// *checked* on either.
fn walkPointer(
    t: *Tree,
    at: *ui.access.Tree,
    sc: *const ui.Scene,
    opt: ui.focus.Options,
    start: ui.access.NodeId,
) u32 {
    const Where = enum { button, check_box, label, popover_over_field, field_text };
    const Stop = enum { button, check_box, field };
    const Step = struct {
        where: Where,
        /// Let go somewhere else: the gesture a person uses to back out of a
        /// click they have started.
        release_on_label: bool = false,
        /// The element the point must actually land on. The scripts compute
        /// the same points this does, so a formula that missed would miss in
        /// both -- but what the point is *for* is written down in a comment
        /// beside it, and this is that comment as an assertion.
        hits: enum { anything, check_box_caption } = .anything,
        focus: Stop,
        fired: bool,
        checked: bool,
        off: bool,
    };
    // Whichever way `opt` has it, a press on a label or on the popover's own
    // body focuses nothing, and a press in the field focuses the field: those
    // are not controls, so `click_focuses_controls` does not reach them.
    const focuses_controls = opt.click_focuses_controls;
    const steps = [_]Step{
        .{ .where = .button, .focus = if (focuses_controls) .button else .field, .fired = true, .checked = true, .off = false },
        // Pressed on the button and let go off it: nothing fires, and focus
        // is wherever the press already put it.
        .{ .where = .button, .release_on_label = true, .focus = if (focuses_controls) .button else .field, .fired = false, .checked = true, .off = false },
        .{ .where = .label, .focus = if (focuses_controls) .button else .field, .fired = false, .checked = true, .off = false },
        // On the caption, not on the square: the press has to walk up to the
        // control, because the caption is not a node of its own.
        .{ .where = .check_box, .hits = .check_box_caption, .focus = if (focuses_controls) .check_box else .field, .fired = true, .checked = false, .off = true },
        // On the button the step before it disabled: nothing arms, nothing
        // fires, and focus does not fall through it.
        .{ .where = .button, .focus = if (focuses_controls) .check_box else .field, .fired = false, .checked = false, .off = true },
        .{ .where = .check_box, .focus = if (focuses_controls) .check_box else .field, .fired = true, .checked = true, .off = false },
        // Through the popover's own body onto the field underneath it. The
        // press is the popover's, so the field does not take focus -- which
        // is the step that would silently stop testing anything if the
        // popover ever stopped covering the field, hence the `orelse`.
        .{ .where = .popover_over_field, .focus = if (focuses_controls) .check_box else .field, .fired = false, .checked = true, .off = false },
        .{ .where = .field_text, .focus = .field, .fired = false, .checked = true, .off = false },
    };

    var focused = start;
    var press: ui.focus.Press = .{};
    var wrong: u32 = 0;
    const label_point = labelAboveField(t);
    for (steps) |st| {
        const p: ui.Point = switch (st.where) {
            .button => mid(t.bounds(ok_button.?.box)),
            .check_box => blk: {
                const b = t.bounds(agree.?.box);
                break :blk .{ .x = b.x + b.w * 0.8, .y = b.y + b.h / 2 };
            },
            .label => label_point,
            .popover_over_field => popoverOverField(t) orelse {
                std.debug.print("  the popover no longer covers the field\n", .{});
                wrong += 1;
                continue;
            },
            .field_text => blk: {
                const i = std.mem.indexOf(u8, editable.?.doc.text(), "ngang").?;
                break :blk mid(editableRangeRect(t, .{ .start = i, .end = i + 1 }));
            },
        };

        const el = sc.hitTest(p) orelse t.root();
        const landed = switch (st.hits) {
            .anything => true,
            .check_box_caption => t.isWithin(el, agree.?.label),
        };
        const node = ui.focus.nodeAt(at, t, el);
        if (ui.focus.onPress(at, node, opt)) |n| focused = n;
        _ = press.down(at, node);
        var released = node;
        if (st.release_on_label) {
            released = ui.focus.nodeAt(at, t, sc.hitTest(label_point) orelse t.root());
            press.moved(at, released);
        }
        var fired = false;
        if (press.up(at, released)) |b| {
            fired = true;
            _ = activate(t, b);
        }

        const want: ui.access.NodeId = switch (st.focus) {
            .button => ok_button.?.node,
            .check_box => agree.?.node,
            .field => editable_node,
        };
        const ok = landed and focused == want and fired == st.fired and
            agree.?.checked == st.checked and
            at.get(agree.?.node).?.state.checked == st.checked and
            ok_button.?.state.disabled == st.off and
            at.get(ok_button.?.node).?.state.disabled == st.off;
        if (!ok) wrong += 1;
        std.debug.print("  {s:<11}{t:<19} -> focus {t:<9} fired={} checked={} button_off={} -- {s}\n", .{
            if (st.release_on_label) "let go off" else "click",
            st.where,
            st.focus,
            st.fired,
            st.checked,
            st.off,
            if (ok) "ok" else "WRONG",
        });
    }

    return wrong;
}

/// Who owns the *paint* under the pointer, which is not who owns the node and
/// had a different answer for one commit.
///
/// A widget that answers yes to `hoverControl` takes the window's generic
/// highlight off that element. The popover is a layout child of the selected
/// sidebar row, so a list asking `isWithin` rather than `isWithinSameLayer`
/// claimed it, and the highlight went missing on a popover the list does not
/// draw.
///
/// Caught on a Mac in CI by a check this walk did not have: the Linux script
/// that asserts what is highlighted needs `--vnc`, so nothing a plain
/// `zig build demo` runs had ever asked. It asks now, once -- the answer does
/// not depend on whose focus rules are in force.
fn walkHoverOwnership(t: *Tree) u32 {
    var wrong: u32 = 0;
    const cases = [_]struct { el: ui.Index, mine: bool, what: []const u8 }{
        .{ .el = popover_el, .mine = false, .what = "the popover's paint is not the list's" },
        .{ .el = nav_list.?.items[1].box, .mine = true, .what = "a row's paint is the list's" },
        .{ .el = nav_list.?.box, .mine = true, .what = "and so is the gap between two rows" },
    };
    for (cases) |c| {
        const owned = hoverControl(t, c.el);
        if (owned != c.mine) wrong += 1;
        std.debug.print("  {s} -- {s}\n", .{ c.what, if (owned == c.mine) "ok" else "WRONG" });
    }
    // And the row *under* a popover does not light because the pointer is on
    // the popover above it.
    _ = hoverControl(t, popover_el);
    var lit = false;
    for (nav_rows) |it| lit = lit or it.state.hovered;
    if (lit) wrong += 1;
    std.debug.print("  no row lights up under a popover over it -- {s}\n", .{if (lit) "WRONG" else "ok"});
    // Left as it was found: nothing hovered, so what follows sees the paint
    // this walk was handed.
    _ = hoverControl(t, 0);
    return wrong;
}

fn mid(r: ui.Rect) ui.Point {
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

/// That the list is a list to a screen reader, and not forty loose labels.
///
/// Registration *order* is the accessibility tree's shape -- a node's parent
/// is its nearest already-registered ancestor -- so moving one `register`
/// call in `build` silently reparents a subtree, with nothing failing and
/// nothing drawn differently. That is what this is for. Before the scroll
/// pane, the list and the items existed, every one of those forty labels was
/// a direct child of the window, and a screen reader read them in a row with
/// nothing saying which two were one row of twenty.
fn walkTreeShape(at: *const ui.access.Tree) u32 {
    var wrong: u32 = 0;
    const check = struct {
        fn is(ok: bool, what: []const u8, w: *u32) void {
            if (!ok) w.* += 1;
            std.debug.print("  {s:<54} -- {s}\n", .{ what, if (ok) "ok" else "WRONG" });
        }
    };

    const list_node = at.nodeFor(list_panel) orelse {
        check.is(false, "the list is a node at all", &wrong);
        return wrong;
    };
    const list = at.get(list_node).?;
    check.is(list.role == .list, "the clipped box is a `list`", &wrong);

    const pane_id = at.parent(list_node) orelse ui.access.no_node;
    const pane = at.get(pane_id);
    check.is(pane != null and pane.?.role == .scroll_pane, "whose parent is a `scroll pane`", &wrong);

    // The bars are the pane's *other* children. AT-SPI's shape for a
    // scrolled view is the pane holding the content and the bars, and each
    // bar being a layout sibling of the box is what makes that fall out
    // rather than having to be arranged. The pane moved up a level when the
    // second bar arrived, and this is the line that would have caught it if
    // it had not.
    var under_pane: u32 = 0;
    for (bars()) |b| {
        if (b.node != ui.access.no_node and at.parent(b.node) == pane_id) under_pane += 1;
    }
    check.is(bars().len == 2, "with two scroll bars over the one box", &wrong);
    check.is(under_pane == bars().len, "both of them children of that pane", &wrong);

    // And each says which way it runs -- one of each, which is the whole
    // point. AT-SPI has one `scroll bar` role and two states beside it, and
    // these two have the same role *and the same name*, so the states are
    // the only thing that tells a client them apart: Orca's spoken role name
    // for anything with a value is a dispatch on exactly these two. Checked
    // through `statesOf` rather than the nodes' bits, because there are no
    // bits: the axis is read off where each bar reads its value.
    var vertical: u32 = 0;
    var horizontal: u32 = 0;
    var same_name = true;
    for (bars()) |b| {
        const n = at.get(b.node) orelse continue;
        const st = ui.a11y.statesOf(n, false);
        if (st.has(.vertical) and !st.has(.horizontal)) vertical += 1;
        if (st.has(.horizontal) and !st.has(.vertical)) horizontal += 1;
        if (!std.mem.eql(u8, n.name, "Danh sách")) same_name = false;
    }
    check.is(vertical == 1 and horizontal == 1, "one saying vertical and one horizontal", &wrong);
    check.is(same_name, "both named for the list, so only the axis tells them apart", &wrong);

    var items: u32 = 0;
    var named: u32 = 0;
    for (at.children(list_node)) |c| {
        const n = at.get(c) orelse continue;
        if (n.role != .list_item) continue;
        items += 1;
        // The name is the whole row, both labels: "Hàng thứ 3 ..., 111 KB".
        // A row whose name were one of its two labels would read as half a
        // row, and this is how that stays caught.
        if (std.mem.indexOf(u8, n.name, "KB") != null) named += 1;
    }
    check.is(items == row_total, "with one `list item` per row", &wrong);
    check.is(named == items, "each named with everything the row says", &wrong);

    // And the labels inside a row are that row's children now, not the
    // window's.
    const first = at.children(list_node);
    const kids = if (first.len > 0) at.children(first[0]).len else 0;
    check.is(kids >= 2, "whose own labels hang under it, not under the window", &wrong);

    // Not selectable, which is the half of the pair that is easy to get
    // wrong by being generous: there is no current file, and a row that
    // claimed to be selectable would have a screen reader say "not
    // selected" on all twenty of them.
    var file_selectable: u32 = 0;
    for (at.children(list_node)) |c| {
        const n = at.get(c) orelse continue;
        if (n.state.selectable) file_selectable += 1;
    }
    check.is(file_selectable == 0, "and no row of it claims to be selectable", &wrong);

    // The sidebar: the same shape, with a selection.
    var nav_items: u32 = 0;
    var nav_selected: u32 = 0;
    var nav_selectable: u32 = 0;
    var nav: ui.access.NodeId = ui.access.no_node;
    for (at.children(ui.access.Tree.root)) |c| {
        const n = at.get(c) orelse continue;
        if (n.role == .list and !std.mem.eql(u8, n.name, "Danh sách")) nav = c;
    }
    if (at.get(nav)) |_| {
        for (at.children(nav)) |c| {
            const n = at.get(c) orelse continue;
            if (n.role != .list_item) continue;
            nav_items += 1;
            if (n.state.selectable) nav_selectable += 1;
            if (n.state.selected) nav_selected += 1;
        }
    }
    check.is(nav_items == 9, "the sidebar is a `list` of its nine places", &wrong);
    check.is(nav_selectable == nav_items, "every one of them selectable", &wrong);
    // Exactly one. Two would be a lie a screen reader has no way to resolve,
    // and none would leave the highlight on screen unexplained.
    check.is(nav_selected == 1, "and exactly one selected", &wrong);

    // Each radio is labelled by its group, and the group is an ancestor of
    // it. Both halves matter and only one of them is obvious: a relation
    // pointing at the drawn "Sắp xếp" beside the group would be read out as
    // the group's label *and* as part of each button's name, which a screen
    // reader says twice. Measured with `tools/a11y_speech.py`, not reasoned.
    if (sort_by) |*g| {
        var labelled: u32 = 0;
        var ancestor: u32 = 0;
        for (g.items) |it| {
            const n = at.get(it.node) orelse continue;
            const by = n.labelled_by orelse continue;
            labelled += 1;
            var up = at.parent(it.node);
            while (up) |id| : (up = at.parent(id)) {
                if (id == by) ancestor += 1;
            }
        }
        check.is(labelled == g.items.len, "every radio says what labels it", &wrong);
        check.is(ancestor == labelled, "and what labels it is the group above it", &wrong);
    }

    // The popover's contents hang under the popover.
    const pop = at.nodeFor(popover_el) orelse ui.access.no_node;
    const pop_node = at.get(pop);
    check.is(pop_node != null and pop_node.?.role == .group, "the popover is a group of its own", &wrong);

    // Hung at the window and not inside the row it is anchored to. Tabbing
    // into it used to make Orca read "Điều hướng, List with 9 items" and the
    // popover's whole body before reaching the control, because the control
    // was nine items deep in the navigation list.
    check.is(at.parent(pop) == ui.access.Tree.root, "hung at the window, not inside the row", &wrong);
    // And the relation back to the anchor, which is the half AT-SPI asks for
    // and Orca reads only in its GTK script.
    const anchored = if (pop_node) |n| n.popup_for else null;
    check.is(
        anchored != null and at.get(anchored.?) != null and at.get(anchored.?).?.role == .list_item,
        "with `popup-for` back to the row it belongs to",
        &wrong,
    );
    check.is(
        anchored != null and at.get(anchored.?).?.state.selected,
        "which is the selected one",
        &wrong,
    );

    check.is(
        pop_node != null and at.children(pop).len >= 4,
        "with its heading, paragraphs and controls inside it",
        &wrong,
    );

    // Every `list` holds nothing but its items. Not a style rule: Orca names
    // an ancestor list and counts its children every time it reads anything
    // inside one, and a `list` has no way out of that -- `is_layout_only`
    // excuses an unnamed panel ("lacks name, description, and relations") and
    // nothing excuses a list. So a `list` that also held a heading and a
    // radio group made every radio read "Điều hướng, List with 9 items"
    // first, and the count it said was wrong by the same two.
    var lists: u32 = 0;
    var impure: u32 = 0;
    for (0..at.len()) |i| {
        const id: ui.access.NodeId = @intCast(i);
        const n = at.get(id) orelse continue;
        if (n.role != .list) continue;
        lists += 1;
        for (at.children(id)) |child| {
            const c = at.get(child) orelse continue;
            if (c.role != .list_item) impure += 1;
        }
    }
    check.is(lists >= 2, "both lists are registered", &wrong);
    check.is(impure == 0, "and neither holds anything but its items", &wrong);
    return wrong;
}

/// The scroll bar over the list this interface actually has, rather than
/// over a tree built for a test.
///
/// The unit tests in `scroll_bar.zig` check the arithmetic on numbers chosen
/// to make it come out round. This checks the same properties where the
/// track's length, the row heights and the viewport are whatever layout
/// happened to produce -- which is the situation an off-by-a-thumb-length
/// bug survives in, because it is only visible at the very end of the
/// scroll.
fn walkScroll(t: *Tree, sc: *const ui.Scene) u32 {
    const bar = if (list_bar) |*b| b else return 0;
    var wrong: u32 = 0;
    const check = struct {
        fn is(ok: bool, what: []const u8, w: *u32) void {
            if (!ok) w.* += 1;
            std.debug.print("  {s:<54} -- {s}\n", .{ what, if (ok) "ok" else "WRONG" });
        }
    };

    const top = bar.metrics(t);
    check.is(top.needed() and top.pos == 0, "at the top: there is range, and the thumb is at 0", &wrong);
    check.is(top.thumb >= bar.look.min_thumb and top.thumb < top.track, "the thumb is shorter than its track and not tiny", &wrong);

    // A point in the middle of the thumb must hit the thumb, so that a
    // window asking the scene what is under the pointer gets this widget.
    const tb = t.bounds(bar.thumb);
    check.is(bar.onThumb(t, sc.hitTest(.{ .x = tb.x + tb.w / 2, .y = tb.y + tb.h / 2 }) orelse 0), "a point in the thumb hit-tests to the thumb", &wrong);

    // Scrolled to the end by something that is not the bar, as a wheel
    // would. The bar keeps no copy, so it simply knows.
    _ = t.scrollBy(list_panel, 0, 10_000) catch return wrong + 1;
    _ = t.flush();
    _ = bar.refresh(t) catch return wrong + 1;
    _ = t.flush();
    const end = bar.metrics(t);
    // The property the whole widget is about: at the bottom of the content
    // the thumb's far edge is the track's far edge and not a thumb-length
    // past it, which is what `offset / content * track` would give.
    check.is(@abs(end.pos + end.thumb - end.track) < 0.01, "at the end: the thumb's far edge is the track's far edge", &wrong);
    check.is(@abs(t.bounds(bar.thumb).y + t.bounds(bar.thumb).h - (t.bounds(bar.track).y + t.bounds(bar.track).h - bar.look.padding)) < 0.01, "and the element layout put it there too, not just the metrics", &wrong);

    // Grabbed at its far end and dragged all the way back: the content
    // follows, and the grabbed point stays under the pointer.
    const track = t.bounds(bar.track);
    const grab_at: ui.Point = .{ .x = track.x + track.w / 2, .y = track.y + bar.look.padding + end.pos + end.thumb - 2 };
    check.is(bar.press(t, grab_at), "the thumb can be taken hold of at its far end", &wrong);
    const moved = bar.drag(t, .{ .x = grab_at.x, .y = grab_at.y - end.travel() }) catch return wrong + 1;
    _ = t.flush();
    _ = bar.refresh(t) catch return wrong + 1;
    _ = t.flush();
    const back = bar.metrics(t);
    check.is(@abs(moved + end.range) < 0.01, "dragging it the length of the travel scrolls the whole range", &wrong);
    check.is(back.pos < 0.01 and t.style(list_panel).scroll_y < 0.01, "which puts the list back at the top", &wrong);

    bar.release();
    const after = bar.drag(t, .{ .x = grab_at.x, .y = grab_at.y }) catch return wrong + 1;
    check.is(after == 0 and t.style(list_panel).scroll_y < 0.01, "and a pointer that keeps moving after release scrolls nothing", &wrong);

    // --- the same drag, routed the way a window routes it ---
    //
    // Everything above called `press`, `drag` and `release` directly, which
    // checks the arithmetic and leaves out what an event loop has to get
    // right. These go through `pointerToBar`, which is the function both
    // window demos call, so this is the routing itself and not a second
    // copy of it.
    const sel_before = if (editable) |*e| e.doc.selection() else ui.Range{ .start = 0, .end = 0 };
    // Put the list at the end first. The only thing far from the bar and
    // still inside the window is the text field, which is *above* the list,
    // so the drag below goes up -- and a list already at the top has nowhere
    // to go. This cost one WRONG line before it was noticed, which is the
    // walk being worth having.
    _ = t.scrollBy(list_panel, 0, 10_000) catch return wrong + 1;
    _ = t.flush();
    _ = bar.refresh(t) catch return wrong + 1;
    _ = t.flush();
    const scroll_before = t.style(list_panel).scroll_y;
    const m0 = bar.metrics(t);
    const thumb_mid: ui.Point = .{ .x = track.x + track.w / 2, .y = track.y + bar.look.padding + m0.pos + m0.thumb / 2 };
    check.is(pointerToBar(t, sc, .down, thumb_mid) catch false, "a press on the thumb is taken by the bar", &wrong);
    check.is(bar.dragging(), "and the bar is now holding it", &wrong);

    // Dragged onto the text field, which is nowhere near the bar: the scene
    // under this point is the field's text, and the bar must get it anyway.
    const away: ui.Point = .{ .x = t.bounds(editable.?.box).x + 30, .y = t.bounds(editable.?.box).y + 10 };
    check.is(!bar.contains(t, sc.hitTest(away) orelse 0), "the point dragged to is not on the bar at all", &wrong);
    check.is(pointerToBar(t, sc, .dragged, away) catch false, "but the drag still belongs to the bar", &wrong);
    _ = t.flush();
    _ = bar.refresh(t) catch {};
    _ = t.flush();
    check.is(t.style(list_panel).scroll_y < scroll_before - 0.01, "the list scrolled while the pointer was off the bar", &wrong);
    const sel_now = if (editable) |*e| e.doc.selection() else ui.Range{ .start = 0, .end = 0 };
    check.is(sel_now.start == sel_before.start and sel_now.end == sel_before.end, "and the field under the pointer selected nothing", &wrong);

    check.is(pointerToBar(t, sc, .up, away) catch false, "the release off the bar is the bar's too", &wrong);
    check.is(!bar.dragging(), "which lets go", &wrong);
    check.is(!(pointerToBar(t, sc, .dragged, away) catch true), "and the next move is no longer the bar's", &wrong);

    // A press on the groove below the thumb pages down by a viewport.
    const was = t.style(list_panel).scroll_y;
    const m1 = bar.metrics(t);
    const groove: ui.Point = .{ .x = track.x + track.w / 2, .y = track.y + bar.look.padding + m1.pos + m1.thumb + 4 };
    check.is(pointerToBar(t, sc, .down, groove) catch false, "a press on the groove is the bar's as well", &wrong);
    _ = t.flush();
    check.is(!bar.dragging(), "it grabs nothing", &wrong);
    const page = t.bounds(list_panel).h - t.style(list_panel).padding * 2;
    check.is(@abs(t.style(list_panel).scroll_y - @min(m1.range, was + page)) < 0.01, "and pages down by one viewport, clamped to the end", &wrong);

    check.is(!(pointerToBar(t, sc, .down, away) catch true), "a press nowhere near it is not the bar's", &wrong);

    // The same track, with content long enough to push the thumb down onto
    // `min_thumb`, because **this list cannot tell two formulas apart**.
    //
    // Twenty rows give a thumb about a third of the track, well clear of the
    // minimum -- and while the minimum is not binding, `travel * offset /
    // range` and the naive `track * offset / content` are algebraically the
    // same number. Writing the naive one changes nothing above: every line
    // of this walk still says ok, which I checked rather than assumed. The
    // two part company only once the thumb has been held up at its minimum,
    // and then the naive one runs out of the bottom of its own groove.
    const long = ui.scroll_bar.metricsOf(bar.look, top.track, t.bounds(list_panel).h, 20_000, 19_000);
    check.is(long.thumb == bar.look.min_thumb, "a 20 000-unit list holds the thumb at its minimum", &wrong);
    check.is(@abs(long.offsetAt(long.pos) - 19_000) < 0.01, "and the position still round-trips to the offset", &wrong);
    check.is(long.pos + long.thumb <= long.track + 0.01, "and the thumb still fits inside the track", &wrong);

    // --- the second bar, and the routing that now has to choose ---
    //
    // The arithmetic along either axis is one coordinate's and the unit
    // tests run every assertion transposed. What is new here is that
    // `pointerToBar` has two bars to offer a press to, so these are the
    // lines about *choosing*: the wrong bar taking a press would scroll the
    // list the wrong way with nothing else looking broken.
    const hbar = if (list_hbar) |*h| h else return wrong;
    _ = t.scrollBy(list_panel, -10_000, -10_000) catch return wrong + 1;
    _ = t.flush();
    for (bars()) |b| _ = b.refresh(t) catch {};
    _ = t.flush();

    const hm = hbar.metrics(t);
    check.is(hm.needed(), "the list overflows sideways too, so the second bar has range", &wrong);
    const ht = t.bounds(hbar.track);
    const h_thumb: ui.Point = .{ .x = ht.x + hbar.look.padding + hm.pos + hm.thumb / 2, .y = ht.y + ht.h / 2 };
    check.is(pointerToBar(t, sc, .down, h_thumb) catch false, "a press on its thumb is taken", &wrong);
    check.is(hbar.dragging() and !bar.dragging(), "by *it*, and not by the vertical bar", &wrong);

    const y_before = t.style(list_panel).scroll_y;
    _ = pointerToBar(t, sc, .dragged, .{ .x = h_thumb.x + hm.travel(), .y = h_thumb.y }) catch false;
    _ = t.flush();
    check.is(t.style(list_panel).scroll_x > 0.01, "dragging it sideways scrolls the list sideways", &wrong);
    // The assertion the whole axis business is for: one box, two offsets,
    // and moving one must not move the other.
    check.is(@abs(t.style(list_panel).scroll_y - y_before) < 0.01, "and does not move it up or down at all", &wrong);
    _ = pointerToBar(t, sc, .up, h_thumb) catch false;
    check.is(!hbar.dragging(), "and the release lets go", &wrong);

    // A press on its groove pages by one viewport *width*, which is the
    // number `ScrollBar.page` picks from its own axis. Paging the height
    // here would be wrong by the difference between the two and pass any
    // check that only asked whether something moved.
    _ = t.scrollBy(list_panel, -10_000, 0) catch return wrong + 1;
    _ = t.flush();
    for (bars()) |b| _ = b.refresh(t) catch {};
    _ = t.flush();
    const hm1 = hbar.metrics(t);
    const h_groove: ui.Point = .{ .x = ht.x + hbar.look.padding + hm1.pos + hm1.thumb + 4, .y = ht.y + ht.h / 2 };
    check.is(pointerToBar(t, sc, .down, h_groove) catch false, "a press on its groove is taken as well", &wrong);
    _ = t.flush();
    const page_w = t.bounds(list_panel).w - t.style(list_panel).padding * 2;
    check.is(
        @abs(t.style(list_panel).scroll_x - @min(hm1.range, page_w)) < 0.01,
        "and pages sideways by one viewport width, not one height",
        &wrong,
    );

    // The blank square where the two bars meet belongs to neither, which is
    // why the horizontal one is given a row of its own rather than the
    // column's full width.
    const corner: ui.Point = .{ .x = t.bounds(bar.track).x + 5, .y = ht.y + ht.h / 2 };
    check.is(!(pointerToBar(t, sc, .down, corner) catch true), "the corner between them is neither bar's", &wrong);
    return wrong;
}

/// A picture of the check box in the four states `docs/demo.png` cannot
/// show, since a still shows exactly one of them.
///
/// The README says what an unchecked box, a hovered one, a focused one and a
/// disabled one look like. Those are claims about pixels, so they get a
/// picture to be checked against -- the same reason `demo-composition.png`
/// exists for a one-pixel underline. It is built from `ui.CheckBox` with the
/// demo's own `Look`, so it cannot drift from the control in the window
/// above it.
fn writeCheckBoxStates(gpa: std.mem.Allocator, io: std.Io, fonts: *Fonts) !void {
    const look: ui.check_box.Look = .{
        .box_checked = accent,
        .box_hovered = hover_tint,
        .box_armed = Color.hex(0x3A62C0),
        .border = Color.hex(0x5A6070),
        .ring = Color.hex(0xBFD3FF),
        .text = bright,
    };
    var fs: text.FontShaper = .{ .font = &fonts.ui, .atlas = &fonts.atlas };
    const shaper = fs.shaper();

    var t = try Tree.init(gpa);
    defer t.deinit();
    t.setPaint(t.root(), .{ .background = Color.hex(0x3A3D42) });
    try t.setStyle(t.root(), .{ .axis = .col, .padding = 12, .gap = 10, .align_items = .start });

    const States = struct { caption: []const u8, checked: bool, state: ui.control.State };
    const rows = [_]States{
        .{ .caption = "ch\u{01b0}a ch\u{1ecd}n", .checked = false, .state = .{} },
        .{ .caption = "\u{0111}\u{00e3} ch\u{1ecd}n", .checked = true, .state = .{} },
        .{ .caption = "con tr\u{1ecf} \u{1edf} tr\u{00ea}n", .checked = false, .state = .{ .hovered = true } },
        .{ .caption = "gi\u{1eef} chu\u{1ed9}t", .checked = false, .state = .{ .hovered = true, .armed = true } },
        .{ .caption = "c\u{00f3} focus", .checked = true, .state = .{ .focused = true } },
        .{ .caption = "b\u{1ecb} t\u{1eaf}t", .checked = true, .state = .{ .disabled = true } },
    };
    var boxes: [rows.len]ui.CheckBox = undefined;
    for (rows, 0..) |r, i| {
        boxes[i] = try ui.CheckBox.init(&t, null, t.root(), shaper, r.caption, r.checked, look, .{});
        // `setDisabled` and not the bit, because being disabled also dims the
        // caption, and that is the widget's to do rather than this file's.
        if (r.state.disabled) _ = boxes[i].setDisabled(&t, null, true);
        boxes[i].state.hovered = r.state.hovered;
        boxes[i].state.armed = r.state.armed;
        boxes[i].state.focused = r.state.focused;
        _ = boxes[i].refresh(&t);
    }

    const w = 190;
    const h = 12 * 2 + rows.len * 20 + (rows.len - 1) * 10;
    t.layout(.{ .w = w, .h = h });
    _ = t.flush();

    var sc = ui.Scene.init(gpa);
    defer sc.deinit();
    _ = try sc.build(&t);
    var fb = try ui.Framebuffer.init(gpa, w, h);
    defer fb.deinit();
    fb.clear(bg);
    ui.raster.drawScene(&fb, &sc, fonts.atlas.view());
    try writeCrop(gpa, io, &fb, .{ .x = 0, .y = 0, .w = w, .h = h }, 3, "docs/demo-check-box.png");
}

/// Writes a magnified crop of a framebuffer.
///
/// Nearest-neighbour, because the point of magnifying a UI screenshot is to
/// see the pixels as they are. Smoothing them would hide exactly the thing
/// being looked at.
/// A magnified crop of a framebuffer, for the details a 900x560 screenshot
/// cannot carry: a one-pixel underline, a one-pixel caret.
pub fn writeCrop(
    gpa: std.mem.Allocator,
    io: std.Io,
    src: *const ui.Framebuffer,
    r: ui.Rect,
    scale: u32,
    path: []const u8,
) !void {
    const x0: u32 = @intFromFloat(@max(0, r.x));
    const y0: u32 = @intFromFloat(@max(0, r.y));
    const w = @min(@as(u32, @intFromFloat(r.w)), src.w - x0);
    const h = @min(@as(u32, @intFromFloat(r.h)), src.h - y0);

    var out = try ui.Framebuffer.init(gpa, w * scale, h * scale);
    defer out.deinit();
    for (0..h * scale) |dy| {
        for (0..w * scale) |dx| {
            const sx = x0 + @as(u32, @intCast(dx)) / scale;
            const sy = y0 + @as(u32, @intCast(dy)) / scale;
            const from = (@as(usize, sy) * src.w + sx) * 4;
            const to = (dy * w * scale + dx) * 4;
            @memcpy(out.px[to..][0..4], src.px[from..][0..4]);
        }
    }
    try out.writePng(io, path);
}
