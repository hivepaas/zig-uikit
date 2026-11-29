//! A text field.
//!
//! The first widget in this toolkit, and the reason that word is finally
//! worth using: nothing in here is new. `Document` holds the text,
//! `editing` turns a keystroke into an edit on it, `text_layout` breaks the
//! result into lines, `Tree` draws them. What did not exist was anything
//! that held those four together -- so every program that wanted a field
//! held them itself, and the three demo programs in `tools/` each kept a
//! slightly different copy of the same two hundred lines.
//!
//! ## It does not shape its own text
//!
//! This module is in the core, and the core links nothing: no FreeType, no
//! HarfBuzz, no fontconfig. A field that called a shaper directly would drag
//! all three in and `zig build test` would stop running on a machine with no
//! fonts installed. So shaping arrives as a `Shaper`: a context pointer, one
//! function, and the line height that function's font has. The text module
//! has a three-line adapter for its `Font`; the tests at the bottom of this
//! file have a fake that measures every byte as four units, which is how a
//! widget gets tested with no font at all.
//!
//! ## What it owns, and what it refuses to
//!
//! It owns the document, the scratch buffer a Wayland preedit is spliced
//! into, the line breaker's buffers, the goal column a run of vertical
//! arrows aims for, the mouse gesture a drag is extending, and the elements
//! that draw the caret, the selection and the provisional underline.
//!
//! It does not own the box. The bordered, padded, coloured rectangle around
//! the text is the application's, built and styled by whatever is building
//! the rest of the window, and handed over. A toolkit that insists on
//! drawing that rectangle is a toolkit you spend your time fighting; this one
//! reads the box's padding to find the text's origin and otherwise leaves it
//! alone.
//!
//! It also does not decide when to redraw. `key`, `press` and `drag` change
//! the document and raise `need`; `refreshIfNeeded` does as little as that
//! allows, and a frame loop calls it once however many keys arrived.
//! Reshaping per keystroke would be the expensive way to get the same pixels,
//! and reshaping for a caret move is the expensive way to move a rectangle:
//! 8.4 us against 112 ns, measured by `zig build bench`.
//!
//! **Only the Wayland demo takes the cheap path.** On macOS the text system
//! applies the command itself and the demo is told `win.text_changed`, a
//! single bit, so every key there reshapes. The platform layer does have the
//! distinction -- `text_stale` is set only on an edit -- but `textGeometry`
//! consumes it, so the demo cannot read it, and giving the demo its own flag
//! is a change to `platform/macos.zig` written blind from Linux. Not done, and
//! named rather than guessed at.

const std = @import("std");
const Allocator = std.mem.Allocator;

const document = @import("document.zig");
const editing = @import("editing.zig");
const geometry = @import("geometry.zig");
const glyph = @import("glyph.zig");
const keys = @import("keys.zig");
const paint = @import("paint.zig");
const text_layout = @import("text_layout.zig");
const tree = @import("tree.zig");

const Color = paint.Color;
const Document = document.Document;
const Index = tree.Index;
const Point = geometry.Point;
const Range = document.Range;
const Rect = geometry.Rect;
const TextRun = glyph.TextRun;
const Tree = tree.Tree;
const Wrapped = text_layout.Wrapped;

/// Everything the field needs from a text stack it is not allowed to link.
///
/// `shapeFn` returns `anyerror` because the context is type-erased: the real
/// one can fail with a full glyph atlas, a FreeType error or an allocation
/// failure, and narrowing that to one error set here would either lose which
/// it was or make this module name errors from a module it cannot import.
pub const Shaper = struct {
    ctx: *anyopaque,
    shapeFn: *const fn (ctx: *anyopaque, s: []const u8) anyerror!TextRun,
    /// The baseline-to-baseline distance of the font behind `shapeFn`. Used
    /// for the line height a wrap is laid out with and for the pitch that
    /// makes a selection's consecutive lines abut.
    line_height: f32 = 0,

    pub fn shape(self: Shaper, s: []const u8) anyerror!TextRun {
        return self.shapeFn(self.ctx, s);
    }
};

/// The three colours a field draws that are not the text's own.
pub const Colors = struct {
    /// The caret. Swapped for a transparent one when the field does not have
    /// keyboard focus; see `setCaretVisible`.
    caret: Color = Color.white,
    /// Behind the selected text. Dark enough that the text over it is still
    /// legible, because the field draws the highlight *under* the glyphs
    /// rather than redrawing them in another colour.
    selection: Color = Color.hex(0x2F4B8F),
    /// The underline under text an input method has not committed yet.
    /// `docs/text-and-accessibility.md` §2: provisional text is drawn
    /// differently and is part of the laid-out line.
    composition: Color = Color.hex(0x4C7EF3),
    /// The glyphs.
    text: Color = Color.white,
};

/// How much of the drawn field is out of date.
///
/// `editing.Result` separates `moved` from `edited` because "a caret move
/// repositions one rectangle, an edit reshapes a line", and for two commits
/// this field reshaped either way, so that sentence was not true of anything.
/// These are the two amounts of work it was promising.
pub const Need = enum {
    /// Nothing. A frame that changed nothing does nothing.
    none,
    /// The caret or the selection moved, and the lines are still right: no
    /// shaping, no breaking, no new run on the label.
    place,
    /// The text changed, or the box it is wrapped to did.
    shape,
};

pub const Options = struct {
    /// Whether Enter inserts a newline or is left for the caller to read as
    /// "submit". Passed straight through to `editing.Options`.
    multiline: bool = false,
    /// Which edge the lines are set against. `.start` is the paragraph's own
    /// leading edge, which is the only safe default: an application usually
    /// does not know which direction the text it was handed runs in.
    alignment: text_layout.Align = .start,
    colors: Colors = .{},
    /// How many selection rectangles the field starts with.
    ///
    /// A selection is one rectangle per direction stretch per line, so eight
    /// covers a few lines of mostly one direction. It is not a cap: the field
    /// makes more when a selection needs more, with `Tree.insertBefore` so
    /// they land *behind* the label rather than over it. This number is only
    /// how many it has before any of that happens, so a field that routinely
    /// needs more can avoid the first few inserts by saying so.
    selection_rects: usize = 8,
};

/// A text field: the elements that draw it and the state behind them.
///
/// `init` returns one by value and that one move is safe, because `wrapped`
/// is null until the first `refresh`. After that it points into `buf`, which
/// this struct owns, so a copy and the original both believe they own the
/// same lines. Keep it where it was made and pass pointers to it -- and note
/// that a `Shaper`'s `ctx` has the same rule from the other direction: the
/// test harness in this file returned one by value once and left every field
/// shaping through a pointer into a dead stack frame.
pub const Field = struct {
    gpa: Allocator,
    shaper: Shaper,
    opts: Options,

    /// The caller's box. Its content box is the field's coordinate system and
    /// its padding is where the text starts.
    box: Index,
    /// The element the shaped run is set on.
    label: Index,
    /// One per selection rectangle, created before the label so they paint
    /// behind the glyphs.
    rects: []Index,
    /// Under provisional text, zero-width otherwise.
    underline: Index,
    caret_el: Index,

    doc: Document,
    /// Where `displayText` splices a Wayland preedit in. Owned here because
    /// the splice has to live as long as the layout that was made from it.
    scratch: std.ArrayList(u8) = .empty,
    buf: text_layout.Buffers = .{},
    /// A scratch of exactly `rects.len`, so `refresh` can ask `rangeRects`
    /// for what it needs without a stack array whose size would be a second
    /// place the pool size is written down.
    rect_buf: []Rect,

    /// The lines as of the last `refresh`, or null before the first one.
    /// `editing.Options.lines` wants exactly this, and null is the honest
    /// answer for a field that has not been laid out: the vertical arrows
    /// then report themselves unhandled rather than guessing.
    wrapped: ?Wrapped = null,
    /// The length of the text the last `refresh` actually shaped, which is
    /// the document's unless a Wayland preedit was spliced into it. Every
    /// offset the geometry below clamps to clamps to *this*, because that is
    /// what the laid-out lines are indexed by.
    shaped_len: usize,
    /// The run height the overlays were sized to. A field whose font does not
    /// change never changes this.
    run_h: f32,
    /// The column a run of vertical movements is aiming for.
    goal_x: ?f32 = null,
    /// The drag in progress, if the pointer is down in the field.
    gesture: ?editing.Gesture = null,
    /// How much of the drawn field is out of date. `.shape` at `init`: a
    /// field that has never been refreshed is not showing its own text yet.
    ///
    /// Only ever raised, never lowered, by `want`: two keystrokes in one frame
    /// where the first edits and the second only moves still need a reshape.
    need: Need = .shape,
    /// How many selection rectangles the last placement needed.
    ///
    /// Equal to how many were drawn, because the pool grows to meet it. It
    /// stays public because it is the number that says whether growing
    /// happened, and because a highlight quietly missing a piece -- which is
    /// what this used to be able to report -- tells the reader the text under
    /// it will survive the next keystroke.
    rects_needed: usize = 0,
    caret_visible: bool = true,
    /// The colour the selection rectangles are painted, which is not always
    /// `opts.colors.selection`: a Mac draws an unfocused selection duller.
    /// Kept so that a rectangle the pool grows comes out the colour the
    /// others currently are, rather than the colour they started as.
    sel_color: Color,

    /// Creates the field's elements inside `box` and puts `initial` in its
    /// document. See `attach`, which does the element half and is also what a
    /// rebuilt tree calls.
    pub fn init(
        gpa: Allocator,
        t: *Tree,
        box: Index,
        shaper: Shaper,
        initial: []const u8,
        opts: Options,
    ) !Field {
        const rects = try gpa.alloc(Index, opts.selection_rects);
        errdefer gpa.free(rects);
        const rect_buf = try gpa.alloc(Rect, opts.selection_rects);
        errdefer gpa.free(rect_buf);

        var self: Field = .{
            .gpa = gpa,
            .shaper = shaper,
            .opts = opts,
            .box = box,
            .label = box,
            .rects = rects,
            .underline = box,
            .caret_el = box,
            .doc = Document.init(gpa),
            .rect_buf = rect_buf,
            .shaped_len = initial.len,
            .run_h = 0,
            .sel_color = opts.colors.selection,
        };
        errdefer self.doc.deinit();
        if (initial.len > 0) _ = try self.doc.insert(.application, initial);
        try self.attach(t, box, shaper);
        return self;
    }

    /// Builds the field's elements in `box`, keeping everything else.
    ///
    /// Called by `init`, and again when the element tree has been thrown away
    /// under the field. The macOS demo does that on a display change: the runs
    /// in the tree were shaped for the old backing scale and their bitmaps are
    /// the wrong size, so the fonts, the atlas and the whole tree go. The text
    /// somebody typed is not a property of the display and has to survive
    /// that, which is why this replaces the elements and nothing else.
    ///
    /// The old elements are not freed, because the tree they were in is gone.
    /// Calling this on a tree that is still alive leaks them there.
    pub fn attach(self: *Field, t: *Tree, box: Index, shaper: Shaper) !void {
        self.shaper = shaper;
        self.box = box;
        const run = try shaper.shape(self.doc.text());
        self.run_h = run.height();

        // Created in paint order: the selection rectangles, then the
        // underline, then the caret, then the text over all of them.
        for (self.rects) |*el| el.* = try overlay(t, box, 0, self.run_h, self.sel_color);
        self.underline = try overlay(t, box, 0, 1, self.opts.colors.composition);
        self.caret_el = try overlay(t, box, 1, self.run_h, self.opts.colors.caret);
        self.label = try t.appendChild(box, .{ .flex_shrink = 0 });
        t.setPaint(self.label, .{ .text_color = self.opts.colors.text });
        try t.setText(self.label, run);

        // Nothing is positioned usefully yet: the box has not been laid out,
        // so there is no width to wrap to and no height to centre in. And the
        // old lines described glyphs that no longer exist, so they go rather
        // than being handed to the editing layer, which is what `lines`
        // returning null is for.
        self.wrapped = null;
        self.shaped_len = self.doc.len();
        self.caret_visible = true;
        self.need = .shape;
    }

    pub fn deinit(self: *Field) void {
        self.doc.deinit();
        self.scratch.deinit(self.gpa);
        self.buf.deinit(self.gpa);
        self.gpa.free(self.rects);
        self.gpa.free(self.rect_buf);
        self.wrapped = null;
    }

    /// The lines, for `editing.Options` and for anyone else who needs to know
    /// how the text was set.
    pub fn lines(self: *const Field) ?*const Wrapped {
        return if (self.wrapped) |*w| w else null;
    }

    /// The options the editing layer is driven with. One function so that the
    /// goal column and the line table cannot get out of step with each other
    /// across the three entry points below.
    pub fn editOptions(self: *const Field) editing.Options {
        return .{ .multiline = self.opts.multiline, .lines = self.lines(), .goal_x = self.goal_x };
    }

    /// Marks the field as needing a reshape.
    ///
    /// For the input-method paths, which write into `doc` directly: a preedit
    /// arriving over the protocol is a change to the text that no call on
    /// this type made.
    pub fn invalidate(self: *Field) void {
        self.need = .shape;
    }

    /// Raises `need` to `n`, never lowers it.
    ///
    /// A `.place` during a composition is raised to `.shape`. Nothing known
    /// needs that -- the provisional range does not change when the caret
    /// moves inside it -- but the underline is the one thing the cheap path
    /// does not touch, and being conservative here costs a reshape on a key
    /// nobody presses while composing, against having to re-derive that
    /// argument every time either side changes.
    fn want(self: *Field, n: Need) void {
        var level = n;
        if (level == .place and (self.doc.composition_active or self.doc.preedit.items.len > 0))
            level = .shape;
        if (@intFromEnum(level) > @intFromEnum(self.need)) self.need = level;
    }

    // ------------------------------------------------------------- the input

    /// A keystroke. Returns what the editing layer made of it, including
    /// whether it was handled at all -- an unhandled key is the caller's, and
    /// saying so is how a field coexists with the window around it.
    pub fn key(self: *Field, ev: keys.KeyEvent) document.Error!editing.Result {
        return self.afterEdit(try editing.apply(&self.doc, ev, self.editOptions()));
    }

    /// A key whose *meaning* the platform worked out: AppKit runs the key
    /// through the user's bindings and calls `moveWordLeft:`, so a Mac
    /// arrives with a command rather than a chord. See `editing.Command`.
    ///
    /// **Not yet on the path the macOS demo takes.** There, `TextTarget`
    /// hands the platform layer the document and the platform applies
    /// commands to it directly, keeping its own goal column; the field is
    /// told afterwards, through `sync`. So that road reaches the same
    /// document without reaching this function, and the field's `goal_x` is
    /// unused on it. Closing that seam means `TextTarget` holding a field
    /// instead of a document, which is a change to the platform layer and
    /// not to this one.
    pub fn command(self: *Field, cmd: editing.Command) document.Error!editing.Result {
        return self.afterEdit(try editing.applyCommand(&self.doc, cmd, self.editOptions()));
    }

    fn afterEdit(self: *Field, r: editing.Result) editing.Result {
        self.goal_x = r.goal_x;
        if (r.edited) self.want(.shape) else if (r.moved) self.want(.place);
        return r;
    }

    /// A press at a point in layout units. `count` is the click count, so two
    /// selects a word and three the lot; `extend` leaves the anchor where it
    /// is, which is Shift-click.
    ///
    /// A press outside the field reports itself unhandled and starts no
    /// gesture, which is what lets the same call be made for every press in
    /// the window without first asking where it landed.
    pub fn press(self: *Field, t: *const Tree, p: Point, count: u32, extend: bool) document.Error!editing.Result {
        const at = self.hit(t, p, false) orelse return .{};
        const got = try editing.press(&self.doc, at, count, extend);
        self.gesture = got.gesture;
        return self.afterEdit(got.result);
    }

    /// The pointer moving with the button down. Clamped, so a drag that
    /// leaves the field above or below extends the selection to the first or
    /// the last line instead of stopping dead at the border.
    ///
    /// Does nothing without a `press` first: a drag that began somewhere else
    /// in the window is not this field's.
    pub fn drag(self: *Field, t: *const Tree, p: Point) document.Error!editing.Result {
        const g = self.gesture orelse return .{};
        const at = self.hit(t, p, true) orelse return .{};
        return self.afterEdit(try editing.drag(&self.doc, g, at));
    }

    /// The button coming up. Keeps the selection and forgets the drag.
    pub fn release(self: *Field) void {
        self.gesture = null;
    }

    /// Where a point in layout units is in the field's text, or null outside
    /// it; with `clamp`, the nearer end of the nearest line instead.
    ///
    /// Offsets are into the shaped run, which is the document's text unless a
    /// Wayland preedit has been spliced into it -- and a press during one is
    /// refused by `editing.press` with `error.Locked` before that matters.
    pub fn hit(self: *const Field, t: *const Tree, p: Point, clamp: bool) ?editing.Hit {
        const f = t.bounds(self.box);
        if (!clamp and (p.x < f.x or p.y < f.y or p.x >= f.x + f.w or p.y >= f.y + f.h)) return null;
        const o = self.textOrigin(t);
        const x = p.x - o.x;
        const len = self.shaped_len;
        // The line comes from y, so a click on the second line lands on it.
        if (self.lines()) |w| {
            const y = p.y - o.y;
            return .{ .caret = w.byteAt(x, y, len), .char = w.clusterAt(x, y, len) };
        }
        const run = t.text(self.label);
        return .{ .caret = run.byteAt(x, len), .char = run.clusterAt(x, len) };
    }

    // ------------------------------------------------------------ the output

    /// Where the caret is drawn, in layout units from the top-left of the
    /// window: what a compositor is told so that it keeps the field out from
    /// under an on-screen keyboard or a candidate list.
    pub fn caretRect(self: *const Field, t: *const Tree) Rect {
        return t.bounds(self.caret_el);
    }

    /// Where a byte range of the text is drawn, in layout units from the
    /// top-left of the window: what an input method asks so that its
    /// candidate window opens beside the text.
    ///
    /// A range crossing a line break answers with the part on its first line,
    /// which is what `firstRectForCharacterRange:` is named for -- the
    /// candidate window opens beside where the composition *starts*. It is a
    /// bounding box over that part, not the highlight; draw `rangeRects`, send
    /// this.
    pub fn rangeRect(self: *const Field, t: *const Tree, r: Range) Rect {
        const o = self.textOrigin(t);
        const rr = if (self.lines()) |w|
            w.rangeRect(r.start, r.end, self.shaped_len)
        else
            t.text(self.label).rangeRect(r.start, r.end);
        return .{ .x = o.x + rr.x, .y = o.y + rr.y, .w = rr.w, .h = rr.h };
    }

    /// The width the text wraps to: the box's content box as it was last laid
    /// out.
    ///
    /// There is no better answer available. The width comes from layout and
    /// layout needs the text's size, so on the frame a resize happens the
    /// wrap is one frame behind; the next layout pass calls `refresh` again
    /// and it catches up. That is a frame of staleness, not a wrong answer
    /// that stays wrong.
    pub fn wrapWidth(self: *const Field, t: *const Tree) f32 {
        const pad = t.style(self.box).padding;
        return @max(0, t.bounds(self.box).w - pad * 2);
    }

    /// Shows or hides the caret without touching layout.
    ///
    /// A window without keyboard focus draws no caret. This is a paint change
    /// on one element, so it costs no layout at all -- which is the smallest
    /// possible demonstration of why `Paint` is separate from `Style`.
    /// Repaints only on a change, so calling it every frame is free.
    pub fn setCaretVisible(self: *Field, t: *Tree, visible: bool) void {
        if (visible == self.caret_visible) return;
        self.caret_visible = visible;
        var p = t.paint(self.caret_el);
        p.background = if (visible) self.opts.colors.caret else Color.rgba(0, 0, 0, 0);
        t.setPaint(self.caret_el, p);
    }

    /// Repaints the selection, for a platform that draws an unfocused
    /// selection in a duller colour -- which a Mac does.
    pub fn setSelectionColor(self: *Field, t: *Tree, c: Color) void {
        self.sel_color = c;
        for (self.rects) |el| {
            var p = t.paint(el);
            p.background = c;
            t.setPaint(el, p);
        }
    }

    /// Brings the drawn field up to date, doing as little as `need` allows.
    /// What a frame loop calls.
    pub fn refreshIfNeeded(self: *Field, t: *Tree) !void {
        switch (self.need) {
            .none => {},
            .place => try self.reposition(t),
            .shape => try self.refresh(t),
        }
    }

    /// Moves the caret and the selection over lines that are still correct.
    ///
    /// The cheap half of `refresh`: no shaping, no line breaking, and no new
    /// run installed on the label. A caret move is this; an edit is the other
    /// one. Falls back to a full reshape when there are no lines yet, because
    /// a field that has never been laid out has nothing to reposition over.
    pub fn reposition(self: *Field, t: *Tree) !void {
        const w = self.wrapped orelse return self.refresh(t);
        try self.placeCaretAndSelection(t, w);
        self.need = .none;
    }

    /// Reshapes the text and repositions the caret, the selection and the
    /// underline, whether or not anything changed.
    ///
    /// Everything a keystroke costs is in here: one shaping pass over the
    /// text, one wrap, a handful of style changes on out-of-flow elements,
    /// and a copy of the run into the label. The box's size is read rather
    /// than passed, so a relayout is a reason to call this and not a reason
    /// to tell it anything.
    pub fn refresh(self: *Field, t: *Tree) !void {
        const shown = try self.doc.displayText(&self.scratch);
        const one = try self.shaper.shape(shown.text);

        const avail = self.wrapWidth(t);
        const w = try text_layout.wrap(self.gpa, one, shown.text, &self.buf, .{
            .width = avail,
            .line_height = self.shaper.line_height,
            .alignment = self.opts.alignment,
        });
        self.wrapped = w;
        self.shaped_len = shown.text.len;
        self.need = .none;

        try self.placeCaretAndSelection(t, w);

        if (shown.composing) |cmp| {
            const top = self.textTop(t, w);
            const a = w.caret(cmp.start);
            const b = w.caret(cmp.end);
            // A composition broken across a line would want one underline per
            // line, which is `rangeRects` again; it is not drawn rather than
            // drawn in the wrong place.
            if (a.y == b.y)
                try move(t, self.underline, a.x, top + a.y + one.ascent + 2, b.x - a.x)
            else
                try move(t, self.underline, 0, 0, 0);
        } else {
            try move(t, self.underline, 0, 0, 0);
        }

        // Last, because it copies the run out of the wrap above and every
        // call before it reads that wrap.
        try t.setText(self.label, w.run);
    }

    /// Puts the selection rectangles and the caret where `w` says they go.
    ///
    /// The whole of what a caret move costs, and a part of what an edit
    /// costs. Every call in it is one `setStyle` on one out-of-flow element,
    /// which can still fail: `setStyle` appends to the tree's dirty list.
    fn placeCaretAndSelection(self: *Field, t: *Tree, w: Wrapped) !void {
        const top = self.textTop(t, w);

        // One rectangle per direction stretch per line, which is the shape a
        // selection actually has: across a line break it is one per line, and
        // across a direction boundary it is two on the same line with the
        // text between them left alone. `fill_to` highlights the break itself
        // on a line the selection runs past, and the pitch makes consecutive
        // lines abut instead of showing the leading between them as stripes.
        //
        // The offsets index the document. When a Wayland preedit has been
        // spliced into the laid-out text they no longer index *it*, so the
        // highlight is dropped rather than drawn over the wrong bytes.
        // Nothing is spliced on macOS or Windows -- the provisional text is in
        // the document already -- so there the selection stays.
        for (self.rects) |el| try place(t, el, 0, 0, 0, self.run_h);
        self.rects_needed = 0;
        if (self.doc.preedit.items.len == 0) {
            const sel = self.doc.selection();
            const opts: text_layout.Wrapped.RectOptions = .{
                .fill_to = self.wrapWidth(t),
                .pitch = w.run.line_height,
            };
            var n = w.rangeRects(sel.start, sel.end, self.shaped_len, opts, self.rect_buf);
            // Asked once to find out how many there are, grown if that is
            // more than there is room for, and asked again to get the ones
            // that did not fit the first time. Twice rather than once because
            // `rangeRects` reports the count even when it cannot write them
            // all, which is what makes growing possible without a guess.
            if (n > self.rects.len) {
                try self.growRects(t, n);
                n = w.rangeRects(sel.start, sel.end, self.shaped_len, opts, self.rect_buf);
            }
            self.rects_needed = n;
            for (self.rect_buf[0..@min(n, self.rect_buf.len)], 0..) |r, i| {
                try place(t, self.rects[i], r.x, top + r.y, r.w, r.h);
            }
        }

        // Null when the input method asked for no caret while its candidate
        // list is up. A zero-width quad is culled, so that needs no other
        // special case.
        if (self.doc.displayCaret()) |at| {
            const c = w.caret(at);
            try move(t, self.caret_el, c.x, top + c.y, 1);
        } else {
            try move(t, self.caret_el, 0, 0, 0);
        }
    }

    /// Makes the selection pool at least `n` rectangles.
    ///
    /// The new ones go in with `Tree.insertBefore(self.label, ...)`, because
    /// paint order is child order and a rectangle appended after the label
    /// would cover the glyphs it is supposed to sit behind. That is the whole
    /// reason `insertBefore` exists; for two commits this function was a
    /// comment explaining why the pool could not grow.
    ///
    /// Grows and never shrinks. A selection that needed twelve rectangles once
    /// will probably need them again, and twelve elements that a zero width
    /// culls cost nothing to keep.
    fn growRects(self: *Field, t: *Tree, n: usize) !void {
        const old = self.rects.len;
        const rects = try self.gpa.realloc(self.rects, n);
        self.rects = rects;
        // Before the buffer, so a failure here leaves `rects` longer than
        // `rect_buf` rather than the other way round: the placement loop is
        // bounded by `rect_buf`, so the short one must never be `rects`.
        self.rect_buf = try self.gpa.realloc(self.rect_buf, n);
        for (self.rects[old..]) |*el|
            el.* = try t.insertBefore(self.label, .{
                .position = .absolute,
                .width = .{ .fixed = 0 },
                .height = .{ .fixed = self.run_h },
            });
        for (self.rects[old..]) |el|
            t.setPaint(el, .{ .background = self.sel_color, .corner_radius = if (self.run_h > 4) 2 else 0 });
    }

    /// Where the text sits inside the box's content box.
    ///
    /// A field of one line centres its text; a field of several fills the
    /// content box, so the offset is zero. One expression covers both.
    fn textTop(self: *const Field, t: *const Tree, w: Wrapped) f32 {
        const pad = t.style(self.box).padding;
        return @max(0, (t.bounds(self.box).h - pad * 2 - w.run.height()) / 2);
    }

    /// Where the text's own origin is, in window coordinates.
    fn textOrigin(self: *const Field, t: *const Tree) Point {
        const b = t.bounds(self.label);
        const pad = t.style(self.label).padding;
        return .{ .x = b.x + pad, .y = b.y + pad };
    }
};

/// A box at `(x, y)` in the coordinates of the run the label holds.
///
/// **One element.** It used to be four in the demo this came from -- a
/// zero-width anchor, a spacer standing for `x`, a column, and a spacer
/// standing for `y` -- with a comment at every site naming the missing
/// feature. `position: .absolute` is that feature.
fn overlay(t: *Tree, box: Index, w: f32, h: f32, c: Color) !Index {
    const el = try t.appendChild(box, .{
        .position = .absolute,
        .width = .{ .fixed = w },
        .height = .{ .fixed = h },
    });
    t.setPaint(el, .{ .background = c, .corner_radius = if (h > 4) 2 else 0 });
    return el;
}

/// Moves an overlay and resizes it across, in run coordinates.
///
/// A width of zero leaves nothing visible: the scene builder culls a
/// zero-width quad, so an empty selection and an absent caret need no special
/// case anywhere above.
///
/// One `setStyle` on one out-of-flow element, so the flush that follows
/// recomputes that element and places it and touches nothing else.
fn move(t: *Tree, el: Index, x: f32, y: f32, w: f32) !void {
    var st = t.style(el);
    st.left = @max(0, x);
    st.top = @max(0, y);
    st.width = .{ .fixed = @max(0, w) };
    try t.setStyle(el, st);
}

/// `move` with a height: a selection block that covers a whole line.
fn place(t: *Tree, el: Index, x: f32, y: f32, w: f32, h: f32) !void {
    var st = t.style(el);
    st.left = @max(0, x);
    st.top = @max(0, y);
    st.width = .{ .fixed = @max(0, w) };
    st.height = .{ .fixed = @max(0, h) };
    try t.setStyle(el, st);
}

// ---------------------------------------------------------------------- tests
//
// Every test here runs with no font, no window and no GPU. That is the point
// of `Shaper` being an injection rather than an import: a widget whose tests
// need a font installed is a widget that stops being tested the first time
// somebody builds in a container.

const testing = std.testing;

const adv = 10;
const asc = 8;
const desc = 2;

/// A shaper with no font behind it: one glyph per character, every one `adv`
/// wide, so that every expectation below is an integer somebody worked out by
/// hand rather than whatever the distribution's `sans` happened to be.
const Fake = struct {
    glyphs: std.ArrayList(glyph.Glyph) = .empty,
    /// How many times the field asked for text to be shaped. The only way to
    /// prove the cheap path is cheap: a test that measured nanoseconds would
    /// be a test that fails on a loaded machine.
    shapes: u32 = 0,

    fn deinit(self: *Fake) void {
        self.glyphs.deinit(testing.allocator);
    }

    fn shaper(self: *Fake) Shaper {
        return .{ .ctx = self, .shapeFn = shapeFn, .line_height = asc + desc + 2 };
    }

    fn shapeFn(ctx: *anyopaque, s: []const u8) anyerror!TextRun {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.shapes += 1;
        self.glyphs.clearRetainingCapacity();
        var i: usize = 0;
        var k: f32 = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            try self.glyphs.append(testing.allocator, .{
                .dx = k * adv,
                .dy = 0,
                .w = adv,
                .h = asc,
                .u0 = 0,
                .v0 = 0,
                .u1 = 1,
                .v1 = 1,
                .cluster = @intCast(i),
                .pen_x = k * adv,
            });
            i += n;
            k += 1;
        }
        return .{ .glyphs = self.glyphs.items, .width = k * adv, .ascent = asc, .descent = desc };
    }
};

/// A tree with one padded box and a field in it, laid out and refreshed once,
/// which is the state a field is in on the first frame a window draws.
///
/// Built in place and never returned by value, because `shaper.ctx` points at
/// the `Fake` inside it: a version of this that returned a `Harness` left
/// every field in the file shaping through a pointer into a dead stack frame.
/// Most of the tests below passed anyway, which is the kind of thing that
/// makes a dangling pointer worth a comment.
const Harness = struct {
    t: Tree,
    fake: Fake = .{},
    field: Field = undefined,
    box: Index = 0,

    const pad = 8;

    fn init(h: *Harness, initial: []const u8, chars: f32, opts: Options) !void {
        h.* = .{ .t = try Tree.init(testing.allocator) };
        h.box = try h.t.appendChild(h.t.root(), .{
            .axis = .row,
            .width = .{ .fixed = chars * adv + pad * 2 },
            .height = .content,
            .min_height = 34,
            .padding = pad,
            .align_items = .center,
        });
        h.field = try Field.init(testing.allocator, &h.t, h.box, h.fake.shaper(), initial, opts);
        h.t.layout(.{ .w = 400, .h = 200 });
        try h.field.refresh(&h.t);
        _ = h.t.flush();
    }

    fn deinit(h: *Harness) void {
        h.field.deinit();
        h.t.deinit();
        h.fake.deinit();
    }

    /// What a frame loop does: reshape if anything changed, then apply the
    /// style changes that reshape made.
    fn settle(h: *Harness) !void {
        try h.field.refreshIfNeeded(&h.t);
        _ = h.t.flush();
    }

    /// The text's own origin, so an expectation can be written in run
    /// coordinates and compared against the window coordinates the tree holds.
    fn origin(h: *const Harness) Point {
        const b = h.t.bounds(h.field.label);
        return .{ .x = b.x, .y = b.y };
    }

    fn rect(h: *const Harness, el: Index) Rect {
        return h.t.bounds(el);
    }
};

test "a field starts out showing its own text with a caret after it" {
    var h: Harness = undefined;
    try h.init("abc", 20, .{});
    defer h.deinit();

    try testing.expectEqualStrings("abc", h.field.doc.text());
    // Shaped by the field, not by the caller: the label is carrying the run
    // the field made, which is how `refresh` got the width it wrapped to.
    try testing.expectEqual(@as(f32, 3 * adv), h.t.text(h.field.label).width);
    // Three characters in, which is where `insert` left the caret.
    const caret = h.rect(h.field.caret_el);
    try testing.expectEqual(h.origin().x + 3 * adv, caret.x);
    try testing.expectEqual(@as(f32, 1), caret.w);
    // Nothing is selected, so every selection rectangle is zero-width and
    // every one of them is culled by the scene builder.
    for (h.field.rects) |el| try testing.expectEqual(@as(f32, 0), h.rect(el).w);
    try testing.expectEqual(@as(usize, 0), h.field.rects_needed);
    // And it does not think it owes any work at all.
    try testing.expectEqual(Need.none, h.field.need);
}

test "a keystroke edits the document, and the field redraws once for all of them" {
    var h: Harness = undefined;
    try h.init("ab", 20, .{});
    defer h.deinit();

    // Three keys, and the field is dirty once rather than reshaped three
    // times. A frame loop drains a queue; reshaping per key would be the
    // expensive way to the same pixels.
    for ([_][]const u8{ "c", "d", "e" }) |s| {
        const r = try h.field.key(.typed(s));
        try testing.expect(r.handled and r.edited);
        try testing.expectEqual(Need.shape, h.field.need);
    }
    try testing.expectEqualStrings("abcde", h.field.doc.text());
    // Still the old run until something asks for the new one.
    try testing.expectEqual(@as(f32, 2 * adv), h.t.text(h.field.label).width);

    try h.settle();
    try testing.expectEqual(@as(f32, 5 * adv), h.t.text(h.field.label).width);
    try testing.expectEqual(h.origin().x + 5 * adv, h.rect(h.field.caret_el).x);
    try testing.expectEqual(Need.none, h.field.need);
}

test "moving the caret reshapes nothing" {
    // The promise `editing.Result` makes in writing -- "a caret move
    // repositions one rectangle, an edit reshapes a line" -- which the first
    // two versions of this widget did not keep: `refresh` shaped and broke the
    // text whether the text had changed or not.
    var h: Harness = undefined;
    try h.init("one two three", 8, .{ .multiline = true });
    defer h.deinit();
    try testing.expectEqual(@as(usize, 2), h.field.lines().?.lines.len);

    const before = h.fake.shapes;
    const lines_before = h.field.lines().?.lines.ptr;

    // Right, three times, from the start of the text.
    try h.field.doc.setCaret(0);
    h.field.invalidate();
    try h.settle();
    const after_shape = h.fake.shapes;

    for (0..3) |_| {
        const r = try h.field.key(.{ .key = .right });
        try testing.expect(r.handled and r.moved and !r.edited);
        try testing.expectEqual(Need.place, h.field.need);
        try h.settle();
        try testing.expectEqual(Need.none, h.field.need);
    }
    // Not one shaping pass for the three of them, and the line table is the
    // one that was there: not rebuilt, not reallocated.
    try testing.expectEqual(after_shape, h.fake.shapes);
    try testing.expectEqual(lines_before, h.field.lines().?.lines.ptr);
    try testing.expect(after_shape > before);

    // The caret did move, which is the other half of the claim: a cheap path
    // that drew nothing would also shape nothing.
    try testing.expectEqual(h.origin().x + 3 * adv, h.rect(h.field.caret_el).x);

    // Selecting with Shift is a move too, so the highlight appears without a
    // reshape either.
    _ = try h.field.key(.{ .key = .right, .mods = .{ .shift = true } });
    try testing.expectEqual(Need.place, h.field.need);
    try h.settle();
    try testing.expectEqual(after_shape, h.fake.shapes);
    try testing.expectEqual(@as(usize, 1), h.field.rects_needed);
    try testing.expectEqual(h.origin().x + 3 * adv, h.rect(h.field.rects[0]).x);
    try testing.expectEqual(@as(f32, adv), h.rect(h.field.rects[0]).w);

    // And typing still does reshape, so the two levels are actually two.
    _ = try h.field.key(.typed("x"));
    try testing.expectEqual(Need.shape, h.field.need);
    try h.settle();
    try testing.expect(h.fake.shapes > after_shape);
}

test "a caret move while composing is not taken cheaply" {
    // The cheap path does not touch the underline. Nothing known needs it to
    // -- the provisional range does not move when the caret moves inside it --
    // but the argument is subtle and the cost of being wrong is an underline
    // under the wrong letters, so a composition raises every `.place` to a
    // `.shape`. This test is what stops that being quietly undone.
    var h: Harness = undefined;
    try h.init("ab", 20, .{});
    defer h.deinit();

    try h.field.doc.setPreedit("xyz");
    h.field.invalidate();
    try h.settle();
    const after = h.fake.shapes;

    // `editing` refuses a key outright while a Wayland preedit is live, so the
    // request is made the way the input method's own code path would.
    h.field.want(.place);
    try testing.expectEqual(Need.shape, h.field.need);
    try h.settle();
    try testing.expect(h.fake.shapes > after);
}

test "a command arrives at the same place a chord does" {
    // The second road in. A Mac never says "Option and Left were pressed": it
    // runs the key through the user's bindings and calls `moveWordLeft:`, so
    // the meaning is the interface and the chord is one way of reaching it.
    // Both roads have to leave the document in the same state, which is the
    // only thing worth asserting about having two.
    var h: Harness = undefined;
    try h.init("one two three", 20, .{});
    defer h.deinit();
    var m: Harness = undefined;
    try m.init("one two three", 20, .{});
    defer m.deinit();

    try h.field.doc.setCaret(13);
    try m.field.doc.setCaret(13);

    const chord = try h.field.key(.{ .key = .left, .mods = .{ .ctrl = true } });
    const cmd = try m.field.command(.{ .op = .word_left });
    try testing.expect(chord.handled and cmd.handled);
    try testing.expectEqual(@as(usize, 8), h.field.doc.focus);
    try testing.expectEqual(h.field.doc.focus, m.field.doc.focus);

    // And both leave the field needing the same work -- `.place` and not
    // `.shape`, because moving by a word changes no text.
    try testing.expectEqual(Need.place, h.field.need);
    try testing.expectEqual(Need.place, m.field.need);
    try h.settle();
    try m.settle();
    try testing.expectEqual(
        h.rect(h.field.caret_el).x,
        m.rect(m.field.caret_el).x,
    );
}

test "a key the field does not want is reported unhandled and changes nothing" {
    var h: Harness = undefined;
    try h.init("ab", 20, .{});
    defer h.deinit();

    // Enter in a single-line field: left alone so that whatever owns the
    // field can read it as "submit" instead of having to undo an insertion.
    const r = try h.field.key(.{ .key = .enter });
    try testing.expect(!r.handled);
    try testing.expectEqual(Need.none, h.field.need);
    try testing.expectEqualStrings("ab", h.field.doc.text());

    // And with `multiline`, the same key is a newline.
    var m: Harness = undefined;
    try m.init("ab", 20, .{ .multiline = true });
    defer m.deinit();
    try testing.expect((try m.field.key(.{ .key = .enter })).edited);
    try testing.expectEqualStrings("ab\n", m.field.doc.text());
}

test "a click places the caret and a drag selects, in window coordinates" {
    var h: Harness = undefined;
    try h.init("one two three", 20, .{});
    defer h.deinit();

    const o = h.origin();
    // A press outside the box is not this field's, and starts no drag -- which
    // is what lets a window hand every press to every field.
    try testing.expect(!(try h.field.press(&h.t, .{ .x = -5, .y = o.y }, 1, false)).handled);
    try testing.expectEqual(@as(?editing.Gesture, null), h.field.gesture);

    // A click in the fourth character's left half puts the caret before it.
    const r = try h.field.press(&h.t, .{ .x = o.x + 3 * adv + 1, .y = o.y + asc / 2 }, 1, false);
    try testing.expect(r.handled);
    try testing.expectEqual(@as(usize, 3), h.field.doc.focus);
    try testing.expect(h.field.gesture != null);

    // Dragging right selects; the drag is clamped, so leaving the box to the
    // right runs the selection to the end of the line rather than stopping.
    _ = try h.field.drag(&h.t, .{ .x = o.x + 7 * adv, .y = o.y + asc / 2 });
    const sel = h.field.doc.selection();
    try testing.expectEqual(@as(usize, 3), sel.start);
    try testing.expectEqual(@as(usize, 7), sel.end);

    try h.settle();
    // One stretch on one line, so one rectangle, and it is where the letters
    // are rather than where the box is.
    try testing.expectEqual(@as(usize, 1), h.field.rects_needed);
    const hl = h.rect(h.field.rects[0]);
    try testing.expectEqual(o.x + 3 * adv, hl.x);
    try testing.expectEqual(@as(f32, 4 * adv), hl.w);

    h.field.release();
    try testing.expectEqual(@as(?editing.Gesture, null), h.field.gesture);
    // The release kept the selection: only the drag was forgotten.
    try testing.expectEqual(@as(usize, 7), h.field.doc.selection().end);
}

test "a selection down the field is one rectangle per line, and they abut" {
    // Eight characters of room, so "one two three" is two lines.
    var h: Harness = undefined;
    try h.init("one two three", 8, .{ .multiline = true });
    defer h.deinit();
    try testing.expectEqual(@as(usize, 2), h.field.lines().?.lines.len);

    try h.field.doc.setSelection(4, 11);
    h.field.invalidate();
    try h.settle();

    try testing.expectEqual(@as(usize, 2), h.field.rects_needed);
    const o = h.origin();
    const a = h.rect(h.field.rects[0]);
    const b = h.rect(h.field.rects[1]);
    // The first line from the fifth character to the field's own right edge,
    // because the line break itself is inside the selection and a gap there
    // would read as a character that is not selected.
    try testing.expectEqual(o.x + 4 * adv, a.x);
    try testing.expectEqual(@as(f32, 4 * adv), a.w);
    // The second from its start to the focus, under the first with no stripe
    // of unhighlighted leading between them.
    try testing.expectEqual(o.x, b.x);
    try testing.expectEqual(@as(f32, 3 * adv), b.w);
    try testing.expectEqual(a.y + a.h, b.y);

    // And the rest of the pool is still invisible.
    for (h.field.rects[2..]) |el| try testing.expectEqual(@as(f32, 0), h.rect(el).w);
}

test "a selection that needs more rectangles than the field has gets them" {
    // One rectangle of room and a selection that needs two. For two commits
    // the field reported the shortfall and drew one, because paint order is
    // child order and a rectangle appended after the label would have covered
    // the glyphs. `Tree.insertBefore` is what that comment was waiting for.
    var h: Harness = undefined;
    try h.init("one two three", 8, .{ .multiline = true, .selection_rects = 1 });
    defer h.deinit();
    try testing.expectEqual(@as(usize, 1), h.field.rects.len);

    try h.field.doc.setSelection(4, 11);
    h.field.invalidate();
    try h.settle();

    // Grown, and both pieces drawn: no shortfall left to report.
    try testing.expectEqual(@as(usize, 2), h.field.rects_needed);
    try testing.expectEqual(@as(usize, 2), h.field.rects.len);
    const o = h.origin();
    try testing.expectEqual(o.x + 4 * adv, h.rect(h.field.rects[0]).x);
    try testing.expectEqual(o.x, h.rect(h.field.rects[1]).x);
    try testing.expectEqual(@as(f32, 3 * adv), h.rect(h.field.rects[1]).w);

    // And it is *behind* the label, which is the only reason this could not be
    // an append. Checked on the links, because that is what `Scene.build`
    // paints in -- the index would say the opposite, since the new rectangle
    // was created last.
    try testing.expect(h.field.rects[1] > h.field.label);
    var seen_new = false;
    var c = h.t.firstChild(h.box);
    while (c != tree.none) : (c = h.t.nextSibling(c)) {
        if (c == h.field.rects[1]) seen_new = true;
        if (c == h.field.label) break;
    }
    try testing.expect(seen_new);

    // It is the colour the others are, and not the colour they started as:
    // a Mac dulls an unfocused selection, and a rectangle grown after that
    // must not come out bright.
    const dull = Color.hex(0x464A52);
    h.field.setSelectionColor(&h.t, dull);
    try h.field.doc.setSelection(0, 13);
    h.field.invalidate();
    try h.settle();
    try testing.expect(h.field.rects.len >= 2);
    for (h.field.rects) |el|
        try testing.expectEqual(dull.pack(), h.t.paint(el).background.pack());

    // Grown and never shrunk: a selection that needed two once will need them
    // again, and an element a zero width culls costs nothing to keep.
    const grown = h.field.rects.len;
    try h.field.doc.setCaret(0);
    h.field.invalidate();
    try h.settle();
    try testing.expectEqual(@as(usize, 0), h.field.rects_needed);
    try testing.expectEqual(grown, h.field.rects.len);
    for (h.field.rects) |el| try testing.expectEqual(@as(f32, 0), h.rect(el).w);
}
test "hiding the caret costs no layout" {
    var h: Harness = undefined;
    try h.init("abc", 20, .{});
    defer h.deinit();

    const before = h.rect(h.field.caret_el);
    h.field.setCaretVisible(&h.t, false);
    const cost = h.t.flush();
    try testing.expectEqual(@as(u32, 0), cost.total());
    // The caret is still where it was and still a pixel wide: it is the paint
    // that changed, which is the whole reason `Paint` is not in `Style`.
    try testing.expect(Rect.eql(before, h.rect(h.field.caret_el)));
    try testing.expectEqual(@as(u8, 0), h.t.paint(h.field.caret_el).background.a);

    h.field.setCaretVisible(&h.t, true);
    try testing.expectEqual(@as(u32, 0), h.t.flush().total());
    try testing.expectEqual(@as(u8, 255), h.t.paint(h.field.caret_el).background.a);
    // Idempotent, so a frame loop can call it every frame for nothing.
    h.field.setCaretVisible(&h.t, true);
    try testing.expectEqual(@as(u32, 0), h.t.flush().total());
}

test "the caret and a byte range are reported where the window sees them" {
    // What a compositor and an input method ask for. Both answers are in
    // layout units from the top-left of the window, so both have to carry the
    // box's own offset -- an input method that opened its candidate list at
    // the run's x would open it at the left edge of the screen.
    var h: Harness = undefined;
    try h.init("one two three", 8, .{ .multiline = true });
    defer h.deinit();

    const o = h.origin();
    try testing.expect(o.x >= Harness.pad);
    try testing.expectEqual(h.rect(h.field.caret_el), h.field.caretRect(&h.t));

    // A range inside the first line.
    const r = h.field.rangeRect(&h.t, .{ .start = 4, .end = 7 });
    try testing.expectEqual(o.x + 4 * adv, r.x);
    try testing.expectEqual(@as(f32, 3 * adv), r.w);

    // A range crossing the break answers with the part on its first line,
    // which is what `firstRectForCharacterRange:` is named for: the candidate
    // window opens beside where the composition started.
    const across = h.field.rangeRect(&h.t, .{ .start = 4, .end = 11 });
    try testing.expectEqual(o.x + 4 * adv, across.x);
    try testing.expectEqual(@as(f32, 3 * adv), across.w);
    try testing.expectEqual(r.y, across.y);
}

test "a field that has not been laid out has no lines, and says so" {
    // `editing.Options.lines` being null is what makes the vertical arrows
    // report themselves unhandled instead of guessing which line a byte is
    // on. A field built but not yet refreshed is exactly that state, and the
    // honest answer is null rather than an empty wrap.
    var t = try Tree.init(testing.allocator);
    defer t.deinit();
    var fake: Fake = .{};
    defer fake.deinit();

    const box = try t.appendChild(t.root(), .{ .padding = 8, .width = .{ .fixed = 200 } });
    var f = try Field.init(testing.allocator, &t, box, fake.shaper(), "one\ntwo", .{ .multiline = true });
    defer f.deinit();

    try testing.expectEqual(@as(?*const Wrapped, null), f.lines());
    try testing.expectEqual(@as(?*const Wrapped, null), f.editOptions().lines);
    try testing.expectEqual(Need.shape, f.need);
    // Down with no lines is not handled, and does not move the caret.
    const r = try f.key(.{ .key = .down });
    try testing.expect(!r.handled);

    // After a layout and a refresh it has them, and the same key works.
    t.layout(.{ .w = 400, .h = 200 });
    try f.refresh(&t);
    try testing.expect(f.lines() != null);
    try testing.expectEqual(@as(usize, 2), f.lines().?.lines.len);
    try f.doc.setCaret(0);
    try testing.expect((try f.key(.{ .key = .down })).handled);
    try testing.expectEqual(@as(usize, 4), f.doc.focus);
}

test "a rebuilt tree keeps the text somebody typed" {
    // The regression this test was written for: the macOS demo throws the
    // whole element tree away when the backing scale changes, and rebuilds the
    // interface. Building a *new* field there put the initial string back and
    // silently discarded everything typed since -- which the old hand-wired
    // version did not do, because its document lived outside the tree.
    var h: Harness = undefined;
    try h.init("ab", 20, .{});
    defer h.deinit();

    _ = try h.field.key(.typed("c"));
    try h.field.doc.setSelection(1, 3);
    try h.settle();
    try testing.expectEqualStrings("abc", h.field.doc.text());

    // The tree goes, elements and all. A new one, a new box, a new shaper --
    // a different font at a different scale, in the demo's case.
    h.t.deinit();
    h.t = try Tree.init(testing.allocator);
    h.box = try h.t.appendChild(h.t.root(), .{
        .axis = .row,
        .width = .{ .fixed = 20 * adv + Harness.pad * 2 },
        .height = .content,
        .min_height = 34,
        .padding = Harness.pad,
        .align_items = .center,
    });
    try h.field.attach(&h.t, h.box, h.fake.shaper());

    // The text and the selection are still there; only the elements are new.
    try testing.expectEqualStrings("abc", h.field.doc.text());
    try testing.expectEqual(@as(usize, 1), h.field.doc.selection().start);
    try testing.expectEqual(@as(usize, 3), h.field.doc.selection().end);
    // And the lines are not: they described glyphs that no longer exist, so
    // they are dropped rather than handed to the editing layer.
    try testing.expectEqual(@as(?*const Wrapped, null), h.field.lines());
    try testing.expectEqual(Need.shape, h.field.need);

    h.t.layout(.{ .w = 400, .h = 200 });
    try h.settle();
    try testing.expectEqual(@as(f32, 3 * adv), h.t.text(h.field.label).width);
    try testing.expectEqual(@as(usize, 1), h.field.rects_needed);
    try testing.expectEqual(h.origin().x + adv, h.rect(h.field.rects[0]).x);
    try testing.expectEqual(@as(f32, 2 * adv), h.rect(h.field.rects[0]).w);
}

test "a preedit is underlined, and the selection is not drawn over the wrong bytes" {
    // The Wayland shape: the provisional text is not in the document, so
    // `displayText` splices it in at the caret and the laid-out text is longer
    // than the document. Selection offsets index the document and so no
    // longer index the text; the highlight is dropped rather than drawn
    // somewhere wrong.
    var h: Harness = undefined;
    try h.init("ab", 20, .{});
    defer h.deinit();

    try h.field.doc.setSelection(0, 2);
    h.field.invalidate();
    try h.settle();
    try testing.expectEqual(@as(usize, 1), h.field.rects_needed);

    try h.field.doc.setPreedit("xyz");
    h.field.invalidate();
    try h.settle();

    // Five characters laid out where the document holds two.
    try testing.expectEqual(@as(usize, 5), h.field.shaped_len);
    try testing.expectEqual(@as(f32, 5 * adv), h.t.text(h.field.label).width);
    try testing.expectEqual(@as(usize, 0), h.field.rects_needed);
    for (h.field.rects) |el| try testing.expectEqual(@as(f32, 0), h.rect(el).w);

    // The underline is under the provisional text, which went in at the
    // *start* of the selection and not at its focus -- a composition replaces
    // what was selected, so the text it replaces begins where the selection
    // does. Three characters of it, one pixel thick.
    const u = h.rect(h.field.underline);
    try testing.expectEqual(h.origin().x, u.x);
    try testing.expectEqual(@as(f32, 3 * adv), u.w);
    try testing.expectEqual(@as(f32, 1), u.h);

    // And no caret, because this input method asked for none: it sends one in
    // the same event when it wants one, and a zero-width quad is culled, so
    // "no caret" needs no special case above this line.
    try testing.expectEqual(@as(?usize, null), h.field.doc.displayCaret());
    try testing.expectEqual(@as(f32, 0), h.rect(h.field.caret_el).w);

    // Committing puts the text in the document, ends the splice, and gives
    // the caret and the highlight back.
    h.field.doc.endComposition();
    h.field.invalidate();
    try h.settle();
    try testing.expectEqual(@as(usize, 2), h.field.shaped_len);
    try testing.expectEqual(@as(f32, 0), h.rect(h.field.underline).w);
    try testing.expectEqual(@as(f32, 1), h.rect(h.field.caret_el).w);
    try testing.expectEqual(@as(usize, 1), h.field.rects_needed);
}
