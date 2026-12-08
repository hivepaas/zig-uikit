//! Shaping and rasterisation: the only module that knows what a font is.
//!
//! Three C libraries, each doing one thing that cannot sensibly be done
//! without it:
//!
//!   - **fontconfig** answers "what file is `sans`". Hardcoding a path works on
//!     exactly one machine, and the answer differs between distributions, user
//!     configuration and language.
//!   - **FreeType** turns an outline into antialiased coverage, with hinting.
//!   - **HarfBuzz** turns a string into positioned glyph ids.
//!
//! **Why HarfBuzz is in the first slice of text rather than a later one.** The
//! tempting shortcut is a glyph per codepoint via `FT_Get_Char_Index`, which
//! renders English correctly and is maybe thirty lines. It renders `tiếng
//! việt` wrongly. Vietnamese stacks a tone mark over a vowel that may already
//! carry a diacritic, and whether that is one precomposed glyph or two glyphs
//! with the second positioned by the font's `GPOS` table is a property of the
//! font, not of the text. Only the shaper knows. A toolkit written in Vietnam
//! that cannot set Vietnamese is not a toolkit with a missing feature; it is
//! one built on a model that has to be thrown away.
//!
//! What this module does NOT do yet: line breaking, bidirectional text, font
//! fallback for a glyph the chosen family lacks, and the document model that
//! `docs/text-and-accessibility.md` specifies. One shaped line is the unit
//! here, and the first three of those are each a separate piece of work on top
//! of it rather than something to half-do inside it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("c");
const ui = @import("zig-uikit");
pub const atlas_mod = @import("atlas.zig");

pub const Atlas = atlas_mod.Atlas;
pub const Slot = atlas_mod.Slot;

pub const Error = error{
    OutOfMemory,
    AtlasFull,
    /// fontconfig or FreeType could not be started.
    InitFailed,
    /// fontconfig matched nothing, which on a system with no fonts at all is
    /// the honest answer.
    NoSuchFont,
    /// The file fontconfig named could not be loaded as a face.
    BadFont,
    /// FreeType refused the requested pixel size.
    BadSize,
    /// FreeType loaded the glyph but produced something other than an 8-bit
    /// grey bitmap -- a colour emoji font, or a bitmap-only font in a mode
    /// this does not handle.
    UnsupportedGlyphFormat,
};

/// FreeType and fontconfig, initialised once.
///
/// Both are process-global in effect -- fontconfig keeps a default config,
/// FreeType an allocator and module list -- so this is a handle to that rather
/// than an object there would be any point in having two of.
pub const Library = struct {
    ft: c.FT_Library,

    pub fn init() Error!Library {
        if (c.FcInit() == 0) return Error.InitFailed;
        var ft: c.FT_Library = undefined;
        if (c.FT_Init_FreeType(&ft) != 0) return Error.InitFailed;
        // The filter that spreads a subpixel's coverage over its neighbours,
        // so that LCD text has no colour fringes: fontconfig's `lcddefault`.
        // A FreeType built without ClearType-style filtering renders LCD
        // with its own method instead and says the call is unimplemented,
        // which is not a reason to stop.
        _ = c.FT_Library_SetLcdFilter(ft, c.FT_LCD_FILTER_DEFAULT);
        return .{ .ft = ft };
    }

    pub fn deinit(self: *Library) void {
        _ = c.FT_Done_FreeType(self.ft);
        // `FcFini` is deliberately not called. It invalidates every pattern
        // and config fontconfig ever handed out, including any still held by
        // another library in the process, and the documentation says as much.
        self.* = undefined;
    }

    /// Opens the font fontconfig matches for `family`, at `px` pixels.
    ///
    /// `family` is a fontconfig name, so the generic aliases work: `sans`,
    /// `serif`, `monospace`, as well as a real family name. Matching never
    /// fails on a system with any font installed, which means asking for a
    /// family that does not exist silently gives a different one -- that is
    /// fontconfig's entire purpose and not something to defeat here.
    pub fn open(self: *Library, gpa: Allocator, family: [:0]const u8, px: u16) Error!Font {
        return self.openScaled(gpa, family, px, 1);
    }

    /// Opens a font for a display with `scale` pixels per layout unit: `size`
    /// is in layout units, the face is rasterised at `size * scale` device
    /// pixels, and every number a shaped run carries comes back in layout
    /// units again.
    ///
    /// This is the answer `Quad.scaled` points at. A 13-point label on a 2x
    /// display is a 26-pixel font, hinted and rasterised at 26 pixels, not a
    /// 13-pixel bitmap stretched over twice the area -- which could not be
    /// sampled one texel per pixel and would be blurry if it could.
    ///
    /// **Layout sees the 13-pixel font at every scale**, which is what makes a
    /// tree laid out for one display the same shape on another. The run is
    /// shaped, and the ascent, descent and line height are read, from a second
    /// face of the same file at `size` pixels -- exactly what scale 1 uses --
    /// and only the bitmaps come from the face at `size * scale`. It used to
    /// be all one face at `round(size * scale)` pixels, and a face at 20
    /// pixels is not a face at 19.5: the demo's list was 423 units long at 1
    /// and 436 at 2, a line of text 2.6% wider at 1.5 than at 1, and the line
    /// height (read in device pixels and used as units) twice what it should
    /// have been at 2.
    ///
    /// Glyph positions in the run are whole device pixels divided by `scale`,
    /// so they are exact in binary for a scale of 2 but not, say, 1.5. The
    /// scene builder therefore snaps to the device grid itself
    /// (`Scene.pixel_scale`) rather than trusting the division to round-trip.
    pub fn openScaled(self: *Library, gpa: Allocator, family: [:0]const u8, size: u16, scale: f32) Error!Font {
        std.debug.assert(scale > 0);
        const pat = c.FcNameParse(family.ptr) orelse return Error.NoSuchFont;
        defer c.FcPatternDestroy(pat);
        // The layout size, which is what the configuration's rules about
        // size -- "no hinting for DejaVu below 7.5 pixels" -- are written
        // against, and the same at every scale, so a display does not change
        // which rules apply.
        _ = c.FcPatternAddDouble(pat, "pixelsize", @floatFromInt(size));
        _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
        c.FcDefaultSubstitute(pat);

        var res: c.FcResult = undefined;
        const matched = c.FcFontMatch(null, pat, &res) orelse return Error.NoSuchFont;
        defer c.FcPatternDestroy(matched);
        if (res != c.FcResultMatch) return Error.NoSuchFont;

        var file: [*c]c.FcChar8 = undefined;
        if (c.FcPatternGetString(matched, "file", 0, &file) != c.FcResultMatch) {
            return Error.NoSuchFont;
        }

        return build(gpa, self.ft, @ptrCast(file), size, scale, Rendering.of(matched));
    }
};

/// The byte after the character starting at `b`. A local copy of
/// `offsets.nextChar`, because this module takes core as `ui` and reaching
/// into its internals for three lines would be worse than three lines.
fn offsets_nextChar(s: []const u8, b: usize) usize {
    if (b >= s.len) return s.len;
    const n = std.unicode.utf8ByteSequenceLength(s[b]) catch 1;
    return @min(b + n, s.len);
}

fn f26dot6(v: c_long) f32 {
    return @as(f32, @floatFromInt(v)) / 64.0;
}

/// How the desktop wants glyphs drawn, as fontconfig says for a matched font:
/// the user's `~/.config/fontconfig`, the distribution's `conf.d`, and rules
/// about particular fonts at particular sizes. GTK and Qt read the same
/// answer, and a toolkit that does not draws its text unlike every other
/// window on the screen.
///
/// The defaults are FreeType's own, for a pattern that says nothing.
pub const Rendering = struct {
    hinting: bool = true,
    style: Style = .full,
    antialias: bool = true,
    autohint: bool = false,
    embedded_bitmap: bool = true,
    /// The order of the screen's subpixels, for LCD antialiasing.
    subpixel: Subpixel = .none,

    /// fontconfig's `hintstyle`, in its numbering.
    pub const Style = enum(c_int) { none = 0, slight = 1, medium = 2, full = 3 };

    /// fontconfig's `rgba`, the horizontal orders of it: a glyph is drawn
    /// three texels a pixel, a coverage for each colour channel. The
    /// vertical orders (`vrgb`, `vbgr`) are rare and drawn grey; so is
    /// `unknown`.
    pub const Subpixel = enum { none, rgb, bgr };

    /// Whether glyphs are drawn with subpixel coverage: asked for, and
    /// antialiased at all.
    pub fn lcd(self: Rendering) bool {
        return self.subpixel != .none and self.antialias;
    }

    /// Read from a pattern `FcFontMatch` returned, which is the one the
    /// configuration's `match target="font"` rules have been applied to.
    ///
    /// `rgba` -- subpixel order -- is read by nobody: the atlas is one
    /// channel of coverage, and drawing a glyph per colour channel needs
    /// three channels and blending per channel in the shaders.
    pub fn of(pat: *c.FcPattern) Rendering {
        var r: Rendering = .{};
        var b: c.FcBool = 0;
        var i: c_int = 0;
        if (c.FcPatternGetBool(pat, "hinting", 0, &b) == c.FcResultMatch) r.hinting = b != 0;
        if (c.FcPatternGetBool(pat, "antialias", 0, &b) == c.FcResultMatch) r.antialias = b != 0;
        if (c.FcPatternGetBool(pat, "autohint", 0, &b) == c.FcResultMatch) r.autohint = b != 0;
        if (c.FcPatternGetBool(pat, "embeddedbitmap", 0, &b) == c.FcResultMatch) r.embedded_bitmap = b != 0;
        if (c.FcPatternGetInteger(pat, "hintstyle", 0, &i) == c.FcResultMatch) {
            r.style = std.enums.fromInt(Style, i) orelse .full;
        }
        if (c.FcPatternGetInteger(pat, "rgba", 0, &i) == c.FcResultMatch) {
            r.subpixel = switch (i) {
                c.FC_RGBA_RGB => .rgb,
                c.FC_RGBA_BGR => .bgr,
                else => .none,
            };
        }
        return r;
    }

    /// How many horizontal positions a pixel a glyph is drawn at: four,
    /// where the outline is hinted only vertically or not at all and drawn
    /// antialiased, so that a quarter pixel's move is a quarter pixel's
    /// difference on screen. One with full hinting, which fits horizontal
    /// stems to the pixel grid and would be undone by the move; and one in
    /// mono, which has no fraction of a pixel to show.
    pub fn xSteps(self: Rendering, whole: bool) u8 {
        if (!self.antialias) return 1;
        if (!self.hinting) return 4;
        return switch (self.style) {
            .none, .slight => 4,
            .medium, .full => if (whole) 1 else 4,
        };
    }

    /// The flags `FT_Load_Glyph` is called with, the way cairo maps the same
    /// settings, with one difference. At a fractional scale, a medium or full
    /// style is drawn with light hinting: TrueType hinting runs at whole
    /// sizes only -- 19.5 pixels gives byte for byte the bitmaps of 20 -- so
    /// it would draw the glyph for a size layout did not space it at.
    pub fn loadFlags(self: Rendering, whole: bool) i32 {
        var f: i32 = c.FT_LOAD_RENDER;
        if (!self.embedded_bitmap) f |= c.FT_LOAD_NO_BITMAP;
        if (!self.hinting or self.style == .none) {
            f |= c.FT_LOAD_NO_HINTING;
            if (!self.antialias) f |= c.FT_LOAD_TARGET_MONO;
            return f;
        }
        if (self.autohint) f |= c.FT_LOAD_FORCE_AUTOHINT;
        if (!self.antialias) return f | c.FT_LOAD_TARGET_MONO;
        return switch (self.style) {
            .none => unreachable,
            .slight => f | c.FT_LOAD_TARGET_LIGHT,
            .medium, .full => if (whole)
                f | (if (self.lcd()) c.FT_LOAD_TARGET_LCD else c.FT_LOAD_TARGET_NORMAL)
            else
                f | c.FT_LOAD_TARGET_LIGHT,
        };
    }
};

/// A font from the file at `file`: rasterised at `size * scale` pixels, and
/// shaped and measured at `size`, which is layout units. What `openScaled`
/// and a fallback both open.
fn build(gpa: Allocator, ft: c.FT_Library, file: [*:0]const u8, size: u16, scale: f32, rendering: Rendering) Error!Font {
    const px_f = @round(@as(f32, @floatFromInt(size)) * scale);
    if (size < 1 or px_f < 1 or px_f > std.math.maxInt(u16)) return Error.BadSize;
    const px: u16 = @intFromFloat(px_f);

    // The device size in 26.6, which is whole pixels only at a whole scale.
    //
    // At a fractional one the bitmaps are made at that exact size, and with
    // light hinting whatever the configuration asks (`Rendering.loadFlags`):
    // full TrueType hinting runs at whole sizes only, so with it a glyph at
    // 1.5 is the 20-pixel glyph, 2.6% wider than the place layout gave it.
    // The README has the numbers.
    const want_26_6: c_long = @intFromFloat(@round(@as(f32, @floatFromInt(size)) * scale * 64));
    const whole = @mod(want_26_6, 64) == 0;

    var face: c.FT_Face = undefined;
    if (c.FT_New_Face(ft, file, 0, &face) != 0) return Error.BadFont;
    errdefer _ = c.FT_Done_Face(face);
    if (whole) {
        if (c.FT_Set_Pixel_Sizes(face, 0, px) != 0) return Error.BadSize;
    } else {
        // 72 dpi makes points pixels, so this is 19.5 pixels at 1.5 -- not
        // `px`, which is what a whole-pixel size would round it to.
        if (c.FT_Set_Char_Size(face, 0, want_26_6, 72, 72) != 0) return Error.BadSize;
    }

    // The same file again at the layout size, unless that is the size the
    // bitmaps are already at. One `FT_Face` has one active size, and hb-ft
    // reads it at every call, so two sizes are two faces.
    var layout: ?c.FT_Face = null;
    errdefer if (layout) |l| {
        _ = c.FT_Done_Face(l);
    };
    if (want_26_6 != @as(c_long, size) * 64) {
        var lf: c.FT_Face = undefined;
        if (c.FT_New_Face(ft, file, 0, &lf) != 0) return Error.BadFont;
        layout = lf;
        if (c.FT_Set_Pixel_Sizes(lf, 0, size) != 0) return Error.BadSize;
    }
    const lf = layout orelse face;

    // Created after the size is set: hb-ft reads the face's current size,
    // and a font created before would report metrics for the wrong one.
    const hb = c.hb_ft_font_create_referenced(lf) orelse return Error.BadFont;
    errdefer c.hb_font_destroy(hb);
    const buf = c.hb_buffer_create() orelse return Error.OutOfMemory;
    errdefer c.hb_buffer_destroy(buf);
    const owned_path = try gpa.dupe(u8, std.mem.span(file));

    // 26.6 fixed point, at `size` pixels, so layout units. Descender is
    // negative, pointing below the baseline, and is stored positive here
    // because every caller wants a magnitude.
    const m = lf.*.size.*.metrics;
    return .{
        .gpa = gpa,
        .ft = ft,
        .face = face,
        .layout_face = layout,
        .hb = hb,
        .buf = buf,
        .px = px,
        .size = size,
        .scale = scale,
        .load_flags = rendering.loadFlags(whole),
        .rendering = rendering,
        .x_steps = rendering.xSteps(whole),
        .path = owned_path,
        .ascent = f26dot6(m.ascender),
        .descent = -f26dot6(m.descender),
        .line_height = f26dot6(m.height),
    };
}

/// One font at one pixel size, with its rasterised glyphs cached.
///
/// Size is part of the identity rather than an argument, because the glyph
/// cache, the atlas slots and the metrics are all per size. Two sizes of the
/// same family are two `Font`s sharing one file on disk, which FreeType is
/// happy to do.
pub const Font = struct {
    gpa: Allocator,
    /// FreeType's handle, so a font can open the fallbacks it needs without a
    /// reference to the `Library` struct -- which is returned by value and
    /// therefore moves, where this pointer does not.
    ft: c.FT_Library,
    /// The face the bitmaps come from, at `px`.
    face: c.FT_Face,
    /// The face at `size` that the run is shaped with and the metrics are read
    /// from, or null where that is `face`: at scale 1, or a scale that rounds
    /// to the same size.
    layout_face: ?c.FT_Face = null,
    /// HarfBuzz over the layout face.
    hb: *c.hb_font_t,
    /// Reused across calls. A HarfBuzz buffer holds the scratch arrays shaping
    /// needs, and recreating it per string would allocate on every keystroke.
    buf: *c.hb_buffer_t,
    /// The size the face is rasterised at, in device pixels.
    px: u16,
    /// The size it is laid out at, in layout units.
    size: u16,
    /// Device pixels per layout unit; 1 unless opened with `openScaled`.
    scale: f32 = 1,
    /// How glyphs are loaded and rasterised: `rendering.loadFlags`.
    load_flags: i32 = c.FT_LOAD_RENDER,
    /// What fontconfig asked for this font.
    rendering: Rendering = .{},
    path: []u8,

    /// These three are in layout units, as FreeType reports them for the face
    /// at `size`: the same numbers at every scale.
    ascent: f32,
    descent: f32,
    /// The font's own preferred line spacing. Not used by a single-line run,
    /// and the number a line breaker will want.
    line_height: f32,

    /// Glyph id and step to its place in the atlas: `gid << 2 | step`.
    /// Keyed by glyph id and not by codepoint, because that is what shaping
    /// returns and because the relation between the two is not one to one in
    /// either direction.
    cache: std.AutoHashMapUnmanaged(u32, Cached) = .empty,
    /// Positions a pixel a glyph can be drawn at horizontally: 4, a quarter
    /// pixel apart, or 1, whole pixels. See `Rendering.xSteps`.
    x_steps: u8 = 1,

    /// Scratch for the run being built, reused between calls.
    scratch: std.ArrayList(ui.Glyph) = .empty,

    /// The paragraph's direction runs, reused between calls.
    bidi_runs: std.ArrayList(ui.bidi.Run) = .empty,
    /// The same runs as the shaped run carries them: glyph ranges rather than
    /// byte ranges. Left empty for text that is all one direction, which is
    /// what `TextRun.spans` takes to mean a single left-to-right stretch.
    spans: std.ArrayList(ui.glyph.Span) = .empty,

    /// Fonts opened to cover characters this one does not have.
    ///
    /// Owned, and kept per font rather than per library because the glyph
    /// cache is keyed by glyph id: the same id means different glyphs in two
    /// faces, so two faces cannot share a cache and a fallback is simply
    /// another `Font`.
    fallbacks: std.ArrayList(Font) = .empty,

    /// Characters that had no glyph in this font and none in any fallback
    /// either, since this font was opened.
    ///
    /// Reported rather than hidden: a missing glyph draws the font's `.notdef`
    /// box, and a toolkit that silently draws boxes is one you find out about
    /// from a screenshot.
    missing: u32 = 0,

    const Cached = struct {
        slot: Slot,
        /// Three texels a pixel; see `ui.Glyph.subpixel`.
        subpixel: bool = false,
        /// FreeType's bitmap offsets from the pen position, in whole pixels.
        left: i16,
        top: i16,
    };

    pub fn deinit(self: *Font) void {
        for (self.fallbacks.items) |*f| f.deinit();
        self.fallbacks.deinit(self.gpa);
        self.cache.deinit(self.gpa);
        self.scratch.deinit(self.gpa);
        self.bidi_runs.deinit(self.gpa);
        self.spans.deinit(self.gpa);
        self.gpa.free(self.path);
        c.hb_buffer_destroy(self.buf);
        c.hb_font_destroy(self.hb);
        if (self.layout_face) |l| _ = c.FT_Done_Face(l);
        _ = c.FT_Done_Face(self.face);
        self.* = undefined;
    }

    /// Ascent plus descent, in layout units.
    pub fn height(self: *const Font) f32 {
        return self.ascent + self.descent;
    }

    /// Shapes one line of UTF-8 and rasterises whatever is not already cached.
    ///
    /// The returned run borrows this font's scratch buffer, so it is valid
    /// until the next call on the same font. `Tree.setText` copies it, which is
    /// why that is the intended destination.
    /// Shapes one line of UTF-8 and rasterises whatever is not already cached.
    ///
    /// The returned run borrows this font's scratch buffer, so it is valid
    /// until the next call on the same font. `Tree.setText` copies it, which is
    /// why that is the intended destination.
    ///
    /// Characters this font lacks are shaped again with a font that has them;
    /// see `fallbackFor`. The baseline stays this font's, so a line that mixes
    /// families still sits on one.
    pub fn shape(self: *Font, atlas: *Atlas, s: []const u8) Error!ui.TextRun {
        self.scratch.clearRetainingCapacity();
        try self.scratch.ensureTotalCapacity(self.gpa, s.len);

        var pen_x: f32 = 0;
        var max_ascent = self.ascent;
        var max_descent = self.descent;

        // One buffer per direction run, in visual order. HarfBuzz does not do
        // bidi: handed a right-to-left buffer it reverses everything in it,
        // including an English word, so `"אבג abc דהו"` came out with `abc`
        // as `cba`. See `src/bidi.zig`.
        //
        // Text with no right-to-left character in it -- nearly all of it --
        // takes the single-run path and never touches the algorithm.
        self.spans.clearRetainingCapacity();
        var base_level: u8 = 0;
        if (ui.bidi.hasRtl(s)) {
            const para = try ui.bidi.runs(self.gpa, s, null, &self.bidi_runs);
            base_level = if (para == .rtl) 1 else 0;
            for (self.bidi_runs.items) |r| {
                const first = self.scratch.items.len;
                try self.shapeRange(
                    atlas,
                    s,
                    r.start,
                    r.end - r.start,
                    &pen_x,
                    &max_ascent,
                    &max_descent,
                    true,
                    r.direction(),
                );
                // The glyphs a direction run produced are contiguous, fallback
                // included: a fallback appends into the same list in place.
                try self.spans.append(self.gpa, .{
                    .first = @intCast(first),
                    .count = @intCast(self.scratch.items.len - first),
                    .start = @intCast(r.start),
                    .end = @intCast(r.end),
                    .level = r.level,
                });
            }
            // One run is one direction, which is what an empty table already
            // means. Keeping it empty is what lets every caller skip the
            // general case without a flag to check.
            if (self.spans.items.len == 1 and !self.spans.items[0].rtl()) {
                self.spans.clearRetainingCapacity();
            }
        } else {
            try self.shapeRange(atlas, s, 0, s.len, &pen_x, &max_ascent, &max_descent, true, .ltr);
        }

        // A fallback with a taller ascent needs the whole line pushed down,
        // because the baseline was placed at this font's ascent before the
        // taller one was known. One pass over the glyphs rather than two over
        // the text: the alternative is shaping everything twice to find the
        // maximum first, and fallbacks are rare.
        if (max_ascent > self.ascent) {
            const d = max_ascent - self.ascent;
            for (self.scratch.items) |*g| g.dy += d;
        }

        return .{
            .glyphs = self.scratch.items,
            .spans = self.spans.items,
            .base_level = base_level,
            .width = pen_x,
            .ascent = max_ascent,
            .descent = max_descent,
        };
    }

    /// Shapes `s[off..][0..len]` with this font and appends to `self.scratch`.
    ///
    /// `pen_x` is carried in and out, so a caller can shape a range, hand the
    /// next one to another font, and come back. `baseline` is the y every
    /// glyph is placed against -- the *outer* font's ascent, not this one's,
    /// which is what keeps a mixed line on one baseline.
    fn shapeRange(
        self: *Font,
        atlas: *Atlas,
        s: []const u8,
        off: usize,
        len: usize,
        pen_x: *f32,
        max_ascent: *f32,
        max_descent: *f32,
        allow_fallback: bool,
        dir: ui.bidi.Direction,
    ) Error!void {
        try self.shapeInto(atlas, s, off, len, pen_x, self.ascent, max_ascent, max_descent, allow_fallback, self, dir);
    }

    fn shapeInto(
        self: *Font,
        atlas: *Atlas,
        s: []const u8,
        off: usize,
        len: usize,
        pen_x: *f32,
        baseline: f32,
        max_ascent: *f32,
        max_descent: *f32,
        allow_fallback: bool,
        out_owner: *Font,
        dir: ui.bidi.Direction,
    ) Error!void {
        if (len == 0) return;
        c.hb_buffer_reset(self.buf);
        // The WHOLE string with an offset, not the substring: HarfBuzz then
        // reports clusters as byte offsets into `s`, so a fallback's glyphs
        // carry the same offsets everything else does and a caret can still
        // be placed by byte.
        c.hb_buffer_add_utf8(self.buf, s.ptr, @intCast(s.len), @intCast(off), @intCast(len));
        // The direction is decided, not guessed: `bidi.runs` resolved it for
        // the whole paragraph and this is one of its runs. Set before
        // guessing, because `hb_buffer_guess_segment_properties` only fills
        // in what is still unset -- so script and language are still inferred
        // from the text, which is right for them and was never right for
        // direction.
        c.hb_buffer_set_direction(self.buf, if (dir == .rtl)
            c.HB_DIRECTION_RTL
        else
            c.HB_DIRECTION_LTR);
        c.hb_buffer_guess_segment_properties(self.buf);
        c.hb_shape(self.hb, self.buf, null, 0);

        var n: c_uint = 0;
        const infos = c.hb_buffer_get_glyph_infos(self.buf, &n);
        const positions = c.hb_buffer_get_glyph_positions(self.buf, &n);
        const count: usize = @intCast(n);

        var pen_y: f32 = 0;
        var i: usize = 0;
        while (i < count) {
            // Glyph zero is `.notdef`: the font has no glyph for this
            // character and would draw its empty box. A run of them is one
            // stretch of text to hand to another font.
            if (allow_fallback and infos[i].codepoint == 0) {
                var j = i;
                while (j < count and infos[j].codepoint == 0) j += 1;

                // The byte range the run covers, which is NOT simply the
                // first and last clusters. HarfBuzz emits glyphs in visual
                // order, so in a right-to-left run the clusters **descend**
                // along the array: the run starts at the last of them and
                // ends where the glyph before it began.
                //
                // Getting this wrong does not produce a missing glyph, it
                // produces a duplicated line. Shaping `"אבג abc דהו"` took
                // the end of the string as the end of the run and shaped
                // thirteen bytes of it a second time, so the text appeared
                // twice -- found by printing the clusters, not by reading the
                // code.
                const rtl = c.hb_buffer_get_direction(self.buf) == c.HB_DIRECTION_RTL;
                const c0: usize = if (rtl)
                    @intCast(infos[j - 1].cluster)
                else
                    @intCast(infos[i].cluster);
                const c1: usize = if (rtl)
                    (if (i > 0) @intCast(infos[i - 1].cluster) else off + len)
                else
                    (if (j < count) @intCast(infos[j].cluster) else off + len);

                if (c1 > c0) {
                    const cp = std.unicode.utf8Decode(s[c0..offsets_nextChar(s, c0)]) catch 0;
                    if (self.fallbackFor(cp)) |fb| {
                        try fb.shapeInto(
                            atlas,
                            s,
                            c0,
                            c1 - c0,
                            pen_x,
                            baseline,
                            max_ascent,
                            max_descent,
                            // One level only. A fallback that still has no
                            // glyph has nothing better to offer, and the
                            // search has to terminate.
                            false,
                            out_owner,
                            // The same direction: this is a stretch of one
                            // bidi run, not a run of its own.
                            dir,
                        );
                        max_ascent.* = @max(max_ascent.*, fb.ascent);
                        max_descent.* = @max(max_descent.*, fb.descent);
                        i = j;
                        continue;
                    }
                    self.missing += 1;
                }
            }

            const gid = infos[i].codepoint;
            const pos = positions[i];
            // Where the pen is on the device, in `x_steps`ths of a pixel: a
            // whole pixel to put the quad at, and how far past it the outline
            // is drawn. With one step, the glyph's position is rounded to the
            // pixel and the bitmap is the same wherever it goes.
            const sc = self.scale;
            const steps: f32 = @floatFromInt(self.x_steps);
            const at = @round((pen_x.* + f26dot6(pos.x_offset)) * sc * steps);
            const gx = @floor(at / steps);
            const step: u8 = @intFromFloat(at - gx * steps);
            const entry = try self.glyph(atlas, gid, step);

            // The pen is fractional -- kerning and mark positioning are not
            // whole pixels -- and the quad's position is whole pixels, because
            // the bitmap was rasterised on the pixel grid and sampling it
            // anywhere else is what makes text blurry. The pen itself is NOT
            // rounded: accumulating rounded advances drifts, and over a long
            // line the drift is visible as uneven spacing. What is left of the
            // pen's fraction goes into the bitmap: drawn a quarter pixel to the
            // right, a glyph lands within an eighth of where its pen says
            // rather than within a half.
            //
            // The pen is in layout units, from the face at `size`; the bitmap
            // is in device pixels, from the face at `px`. So the glyph is
            // placed on the device grid -- the whole pixel above plus
            // FreeType's whole-pixel bearing -- and the result is divided
            // back into units, as are the quad's extents: the scene builder
            // relies on `w * scale` recovering the texel extent.
            const gy = @round((pen_y - f26dot6(pos.y_offset)) * sc);
            const base = @round(baseline * sc);

            // Every shaped glyph goes in the run, including the ones with no
            // ink. A space advances the pen and draws nothing, and dropping it
            // would leave a hole in the cluster sequence exactly where a caret
            // has to be able to sit. The scene builder skips the ones with no
            // ink, so this costs entries in the run and no quads in the scene.
            try out_owner.scratch.append(out_owner.gpa, .{
                .dx = (gx + @as(f32, @floatFromInt(entry.left))) / sc,
                .dy = (base + gy - @as(f32, @floatFromInt(entry.top))) / sc,
                .w = @as(f32, @floatFromInt(if (entry.subpixel) entry.slot.width() / 3 else entry.slot.width())) / sc,
                .subpixel = entry.subpixel,
                .h = @as(f32, @floatFromInt(entry.slot.height())) / sc,
                .u0 = entry.slot.u0,
                .v0 = entry.slot.v0,
                .u1 = entry.slot.u1,
                .v1 = entry.slot.v1,
                .cluster = infos[i].cluster,
                .pen_x = pen_x.*,
            });

            pen_x.* += f26dot6(pos.x_advance);
            pen_y -= f26dot6(pos.y_advance);
            i += 1;
        }
    }

    /// A font that has `cp`, at this font's size, or null.
    ///
    /// Asked of fontconfig, which is the only thing on a Linux desktop that
    /// knows what is installed and in what order the user wants it tried --
    /// the same mechanism that put Noto Sans in front of this request in the
    /// first place. The result is verified with `FT_Get_Char_Index` rather
    /// than trusted: matching never fails on a system with any font at all,
    /// so a character nothing covers comes back as some font that does not
    /// have it either.
    fn fallbackFor(self: *Font, cp: u21) ?*Font {
        if (cp == 0) return null;
        for (self.fallbacks.items) |*f| {
            if (c.FT_Get_Char_Index(f.face, cp) != 0) return f;
        }

        const cs = c.FcCharSetCreate() orelse return null;
        defer c.FcCharSetDestroy(cs);
        if (c.FcCharSetAddChar(cs, cp) == 0) return null;

        const pat = c.FcPatternCreate() orelse return null;
        defer c.FcPatternDestroy(pat);
        if (c.FcPatternAddCharSet(pat, "charset", cs) == 0) return null;
        // The layout size, so that which font fills in does not depend on
        // the display either.
        _ = c.FcPatternAddDouble(pat, "pixelsize", @floatFromInt(self.size));
        _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
        c.FcDefaultSubstitute(pat);

        var res: c.FcResult = undefined;
        const matched = c.FcFontMatch(null, pat, &res) orelse return null;
        defer c.FcPatternDestroy(matched);
        if (res != c.FcResultMatch) return null;

        // macOS ships a font with a glyph for every codepoint, and fontconfig
        // finds it: Apple's last resort, whose glyphs are pictures of "no
        // glyph here", one per Unicode block. Taking it as a fallback would
        // draw a box all the same and stop counting the character as
        // missing, so it is not one.
        if (isLastResort(matched)) return null;

        var file: [*c]c.FcChar8 = undefined;
        if (c.FcPatternGetString(matched, "file", 0, &file) != c.FcResultMatch) return null;

        // At this font's size and scale: a fallback converts its own glyphs
        // to layout units, as this one does, so a mixed line is one run in
        // one coordinate space.
        var fb = build(self.gpa, self.ft, @ptrCast(file), self.size, self.scale, Rendering.of(matched)) catch return null;
        if (c.FT_Get_Char_Index(fb.face, cp) == 0) {
            fb.deinit();
            return null;
        }
        self.fallbacks.append(self.gpa, fb) catch {
            fb.deinit();
            return null;
        };
        return &self.fallbacks.items[self.fallbacks.items.len - 1];
    }

    /// Apple's last-resort font, by family: `.LastResort` as fontconfig
    /// reads `/System/Library/Fonts/LastResort.otf`, or `LastResort`.
    fn isLastResort(pat: *c.FcPattern) bool {
        var family: [*c]c.FcChar8 = undefined;
        var i: c_int = 0;
        while (c.FcPatternGetString(pat, "family", i, &family) == c.FcResultMatch) : (i += 1) {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(family)));
            if (std.mem.eql(u8, std.mem.trimStart(u8, name, "."), "LastResort")) return true;
        }
        return false;
    }

    /// The number of glyphs shaping produces for a string. Separate from
    /// `shape` so a test can ask the question without an atlas.
    pub fn glyphCount(self: *Font, s: []const u8) usize {
        c.hb_buffer_reset(self.buf);
        c.hb_buffer_add_utf8(self.buf, s.ptr, @intCast(s.len), 0, @intCast(s.len));
        c.hb_buffer_guess_segment_properties(self.buf);
        c.hb_shape(self.hb, self.buf, null, 0);
        var n: c_uint = 0;
        _ = c.hb_buffer_get_glyph_infos(self.buf, &n);
        return @intCast(n);
    }

    /// Shapes one paragraph and breaks it into lines no wider than `max_width`.
    ///
    /// The paragraph is shaped **once** and then sliced: the shaper already gave
    /// every glyph a pen position and a cluster, so the width of any prefix is a
    /// lookup. See `text_layout.zig` for when that is and is not the right trade.
    ///
    /// `buf` is the caller's, and the returned run borrows its glyphs --
    /// `Tree.setText` copies them, which is the intended destination.
    pub fn shapeWrapped(
        self: *Font,
        atlas: *Atlas,
        s: []const u8,
        buf: *ui.text_layout.Buffers,
        opts: ui.text_layout.Options,
    ) (Error || Allocator.Error)!ui.text_layout.Wrapped {
        const one = try self.shape(atlas, s);
        // The font's line spacing unless the caller asked for one of its own,
        // which is the only field of the options it is better placed to fill.
        var o = opts;
        if (o.line_height <= 0) o.line_height = self.line_height;
        return ui.text_layout.wrap(self.gpa, one, s, buf, o);
    }

    /// Glyph `gid`, drawn `step` `x_steps`ths of a pixel right of the pixel
    /// grid, from the cache or rasterised into the atlas.
    fn glyph(self: *Font, atlas: *Atlas, gid: u32, step: u8) Error!Cached {
        const key = (gid << 2) | step;
        if (self.cache.get(key)) |e| return e;

        // `FT_LOAD_RENDER` loads and rasterises in one call. Default hinting
        // and default (horizontal, 8-bit) antialiasing: matching what a desktop
        // expects matters more here than any of the alternatives.
        const lcd = self.rendering.lcd();
        if (lcd or step > 0) {
            // Loaded hinted for the target, moved, and rendered: as three
            // coverages a pixel for LCD (`FT_LOAD_RENDER` would render for
            // the target, which for a light target is grey), and moved right
            // by the step for a position between pixels. Hinting is done by
            // then, and a light target hints only vertically, so the move
            // does not undo it.
            if (c.FT_Load_Glyph(self.face, gid, self.load_flags & ~@as(i32, c.FT_LOAD_RENDER)) != 0) {
                return Error.UnsupportedGlyphFormat;
            }
            const slot = self.face.*.glyph;
            if (step > 0 and slot.*.format == c.FT_GLYPH_FORMAT_OUTLINE) {
                const by: c.FT_Pos = @divExact(@as(c.FT_Pos, 64) * step, self.x_steps);
                c.FT_Outline_Translate(&slot.*.outline, by, 0);
            }
            if (c.FT_Render_Glyph(slot, if (lcd) c.FT_RENDER_MODE_LCD else c.FT_RENDER_MODE_NORMAL) != 0) {
                return Error.UnsupportedGlyphFormat;
            }
        } else if (c.FT_Load_Glyph(self.face, gid, self.load_flags) != 0) {
            return Error.UnsupportedGlyphFormat;
        }
        const g = self.face.*.glyph;
        const bm = g.*.bitmap;
        const mono = bm.pixel_mode == c.FT_PIXEL_MODE_MONO;
        // An outline asked for LCD comes back LCD; an embedded bitmap comes
        // back as it is, which is grey or mono and drawn as such.
        const subpixel = bm.pixel_mode == c.FT_PIXEL_MODE_LCD;
        if (bm.pixel_mode != c.FT_PIXEL_MODE_GRAY and !mono and !subpixel and bm.rows != 0) {
            return Error.UnsupportedGlyphFormat;
        }

        // A bitmap with no coverage in it is no ink, whatever its size:
        // FreeType renders a space as nothing in grey and as one empty pixel
        // in mono, and an empty pixel in the atlas is a quad drawn for
        // nothing and a glyph that claims ink it does not have.
        const blank = bm.rows == 0 or bm.width == 0 or bm.pitch <= 0 or
            std.mem.allEqual(u8, bm.buffer[0 .. @as(usize, @intCast(bm.pitch)) * bm.rows], 0);
        const slot = if (blank) try atlas.reserve(0, 0) else try atlas.reserve(@intCast(bm.width), @intCast(bm.rows));
        if (slot.width() > 0) {
            // A negative pitch means the rows are stored bottom-up. FreeType
            // does not produce that for `FT_PIXEL_MODE_GRAY`, so rather than
            // write an untested flipping path, say so.
            const pitch = bm.pitch;
            if (pitch < 0) return Error.UnsupportedGlyphFormat;
            const stride: usize = @intCast(pitch);
            const src = bm.buffer[0 .. stride * bm.rows];
            if (mono) {
                // Antialiasing off: a bit a pixel, most significant first,
                // spread to the atlas's coverage bytes as 0 or 255.
                const w: usize = bm.width;
                const gray = try self.gpa.alloc(u8, w * bm.rows);
                defer self.gpa.free(gray);
                for (0..bm.rows) |y| for (0..w) |x| {
                    const byte = src[y * stride + x / 8];
                    gray[y * w + x] = if (byte & (@as(u8, 0x80) >> @intCast(x % 8)) != 0) 255 else 0;
                };
                atlas.blit(slot, gray, w);
            } else if (subpixel and self.rendering.subpixel == .bgr) {
                // FreeType writes red, green, blue; a BGR screen has them the
                // other way round, so each pixel's outer two swap.
                const w: usize = bm.width;
                const swapped = try self.gpa.alloc(u8, w * bm.rows);
                defer self.gpa.free(swapped);
                for (0..bm.rows) |y| {
                    var x: usize = 0;
                    while (x + 2 < w) : (x += 3) {
                        swapped[y * w + x] = src[y * stride + x + 2];
                        swapped[y * w + x + 1] = src[y * stride + x + 1];
                        swapped[y * w + x + 2] = src[y * stride + x];
                    }
                }
                atlas.blit(slot, swapped, w);
            } else atlas.blit(slot, src, stride);
        }

        const entry: Cached = .{
            .slot = slot,
            .subpixel = subpixel and !blank,
            .left = @intCast(g.*.bitmap_left),
            .top = @intCast(g.*.bitmap_top),
        };
        try self.cache.put(self.gpa, key, entry);
        return entry;
    }
};

/// Shapes `s` and installs it on `el`.
///
/// The whole point of the module in one function: the caller names an element
/// and a string, and the font engine, the atlas and the tree are the three
/// things it has to have already decided about.
/// Shapes `s`, wraps it to `max_width`, and installs it on `el`.
/// A `ui.text_field.Shaper` over a font and the atlas it caches into.
///
/// The one place the two halves of this toolkit are joined. `text_field.zig`
/// lives in the core, which links nothing -- no FreeType, no HarfBuzz, no
/// fontconfig -- so a widget there cannot call `Font.shape`. It takes a
/// function pointer instead, and this is the function. Four lines, and they
/// are the reason `zig build test` still runs on a machine with no fonts.
///
/// Both pointers are captured, so this struct has to outlive every field
/// built from it, and it has to stay where it was made: `shaper` hands out a
/// pointer to it.
pub const FontShaper = struct {
    font: *Font,
    atlas: *Atlas,

    pub fn shaper(self: *FontShaper) ui.text_field.Shaper {
        return .{ .ctx = self, .shapeFn = shapeFn, .line_height = self.font.line_height };
    }

    fn shapeFn(ctx: *anyopaque, s: []const u8) anyerror!ui.TextRun {
        const self: *FontShaper = @ptrCast(@alignCast(ctx));
        return self.font.shape(self.atlas, s);
    }
};

pub fn setWrappedText(
    t: *ui.Tree,
    el: ui.Index,
    font: *Font,
    atlas: *Atlas,
    s: []const u8,
    buf: *ui.text_layout.Buffers,
    opts: ui.text_layout.Options,
) (Error || ui.Error)!ui.text_layout.Wrapped {
    const w = try font.shapeWrapped(atlas, s, buf, opts);
    try t.setText(el, w.run);
    return w;
}

pub fn setText(
    t: *ui.Tree,
    el: ui.Index,
    font: *Font,
    atlas: *Atlas,
    s: []const u8,
) (Error || ui.Error)!void {
    const run = try font.shape(atlas, s);
    try t.setText(el, run);
}

// ---------------------------------------------------------------------- tests
//
// These need a font installed, which is why they are behind `zig build
// test-text` and not `zig build test`. They avoid asserting exact pixel
// metrics, because those are properties of whichever font fontconfig matched
// and of the FreeType version doing the hinting, and a test that breaks when
// the distribution updates a font is a test nobody keeps. What they assert is
// the things that must hold for ANY font: the relations between the numbers,
// and the shaping behaviour the module exists for.

const testing = std.testing;

fn openSans(lib: *Library, gpa: Allocator) !Font {
    return lib.open(gpa, "sans", 15) catch |err| switch (err) {
        Error.NoSuchFont => return error.SkipZigTest,
        else => return err,
    };
}

test "a matched font has sane metrics" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();

    try testing.expect(font.ascent > 0);
    try testing.expect(font.descent > 0);
    // At 15 pixels, ascent plus descent is within a factor of two of 15 for
    // anything that is actually a text font.
    try testing.expect(font.height() >= 10 and font.height() <= 30);
    // Line height includes the gap the font asks for, so it is never less than
    // the glyphs it has to hold.
    // `line_height` is NOT `ascent + descent`, and it is not necessarily
    // larger. Noto Sans at 15 pixels reports ascent 17, descent 5 and line
    // height 20: the font's preferred line spacing is two pixels LESS than the
    // extent it claims for its glyphs, because ascent and descent are maxima
    // over every glyph in the font -- including accents almost no line
    // contains -- while line height is what the designer wants lines set at.
    //
    // So the two numbers answer different questions and a line breaker must use
    // `line_height`, not the sum. This assertion exists to record the
    // relationship rather than to check it: it is not a bug in the font.
    try testing.expect(font.line_height > 0);
    try testing.expect(font.line_height >= font.ascent);
    try testing.expect(font.path.len > 0);
}

test "shaping produces glyphs, an advance, and an atlas that fills up" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 256, 256);
    defer atlas.deinit();

    const run = try font.shape(&atlas, "Hello");
    try testing.expectEqual(@as(usize, 5), run.glyphs.len);
    try testing.expect(run.width > 0);
    try testing.expectEqual(font.ascent, run.ascent);

    // Glyphs advance rightwards and do not all sit on top of each other.
    try testing.expect(run.glyphs[4].dx > run.glyphs[0].dx);
    // Every glyph got a non-empty atlas rectangle, and its quad is the size of
    // that rectangle -- the invariant the exact-texel sampling depends on.
    for (run.glyphs) |g| {
        try testing.expect(g.u1 > g.u0 and g.v1 > g.v0);
        // Three texels a pixel where the desktop asks for subpixel text.
        const per: f32 = if (g.subpixel) 3 else 1;
        try testing.expectEqual(@as(f32, @floatFromInt(g.u1 - g.u0)), g.w * per);
        try testing.expectEqual(@as(f32, @floatFromInt(g.v1 - g.v0)), g.h);
    }
    try testing.expect(atlas.used > 0);
}

test "a font opened for a 2x display draws the 26-pixel bitmaps where the 13-pixel font lays them out" {
    var lib = try Library.init();
    defer lib.deinit();
    var device = try lib.open(testing.allocator, "sans", 26);
    defer device.deinit();
    var nominal = try lib.open(testing.allocator, "sans", 13);
    defer nominal.deinit();
    var scaled = try lib.openScaled(testing.allocator, "sans", 13, 2);
    defer scaled.deinit();
    try testing.expectEqual(@as(u16, 26), scaled.px);
    try testing.expectEqual(@as(u16, 13), scaled.size);
    // Measured as the 13-pixel font is, not as the 26-pixel one halved:
    // FreeType rounds each size's metrics to its own whole pixels.
    try testing.expectEqual(nominal.height(), scaled.height());
    try testing.expectEqual(nominal.line_height, scaled.line_height);

    var a1 = try Atlas.init(testing.allocator, 512, 512);
    defer a1.deinit();
    var a2 = try Atlas.init(testing.allocator, 512, 512);
    defer a2.deinit();
    var a3 = try Atlas.init(testing.allocator, 512, 512);
    defer a3.deinit();

    const s = "tiếng Việt";
    // Three fonts, three scratch buffers, so the runs stay valid together.
    const big = try device.shape(&a1, s);
    const got = try scaled.shape(&a2, s);
    const lay = try nominal.shape(&a3, s);
    try testing.expectEqual(big.glyphs.len, got.glyphs.len);
    try testing.expectEqual(lay.width, got.width);
    try testing.expectEqual(lay.ascent, got.ascent);
    try testing.expectEqual(lay.descent, got.descent);
    for (big.glyphs, got.glyphs, lay.glyphs) |w, g, l| {
        try testing.expectEqual(w.cluster, g.cluster);
        // The same bitmap, hinted at 26 pixels: the same height exactly, and
        // the same width to within one device pixel.
        //
        // It was the same bitmap in the same atlas place, byte for byte, and
        // the quarter-pixel step took that away without taking anything
        // real. A glyph's outline is translated by up to three quarters of a
        // pixel before it is rendered, so its bitmap now depends on where
        // its pen falls *between* pixels. These two pens round to the same
        // whole pixel -- `l.pen_x == g.pen_x` below -- and their fractions
        // differ, because hb-ft's advances are unhinted and a 13-pixel
        // advance doubled is not a 26-pixel advance. So the two fonts can
        // choose different steps, and at one of them the `ệ` of "tiếng Việt"
        // spills into one more column: 15 device pixels where the 26-pixel
        // pen gives 14. Asserting equality asserted that no glyph ever lands
        // between pixels, which is exactly what stopped being true.
        try testing.expectEqual(w.v1 - w.v0, g.v1 - g.v0);
        try testing.expect(@abs(w.w - g.w * 2) <= 1);
        try testing.expectEqual(w.h / 2, g.h);
        // And 26-pixel bitmaps rather than 13-pixel ones stretched, which is
        // what this test is for. A font that reused the layout size's
        // bitmaps would match `lay`'s atlas box here instead of being half
        // again as tall; the step is horizontal, so a height cannot drift.
        if (w.hasInk()) try testing.expect(g.v1 - g.v0 > l.v1 - l.v0);
        // ...on the device grid, where the 13-pixel pen puts it, which is
        // within a device pixel of where the 26-pixel pen did: hb-ft's
        // advances are unhinted, so the two pens differ only by 26.6
        // rounding.
        try testing.expectEqual(l.pen_x, g.pen_x);
        try testing.expectEqual(@round(g.dx * 2), g.dx * 2);
        try testing.expect(@abs(w.dx - g.dx * 2) <= 1);
        // And on the 13-pixel font's baseline, doubled, which need not be
        // the 26-pixel font's: each size rounds its ascent on its own.
        try testing.expectEqual(w.dy + (@round(scaled.ascent * 2) - device.ascent), g.dy * 2);
    }
    // Byte for byte wherever the two fonts did choose the same step, which
    // is nine of these ten glyphs. Rect by rect and not atlas by atlas: one
    // glyph a pixel wider slides every glyph after it along the shelf
    // without changing a texel of its own bitmap, so comparing the images
    // whole would report nine false differences for one real one.
    var compared: usize = 0;
    for (big.glyphs, got.glyphs) |w, g| {
        if (!w.hasInk() or w.u1 - w.u0 != g.u1 - g.u0) continue;
        compared += 1;
        const bw = w.u1 - w.u0;
        for (0..g.v1 - g.v0) |row| {
            const a = (@as(usize, w.v0) + row) * a1.w + w.u0;
            const b = (@as(usize, g.v0) + row) * a2.w + g.u0;
            try testing.expectEqualSlices(u8, a1.pixels[a..][0..bw], a2.pixels[b..][0..bw]);
        }
    }
    // And the loop above has to have done something: a comparison that
    // skipped every glyph would pass while proving nothing.
    try testing.expect(compared >= 8);
}

test "clusters are byte offsets into the string that was shaped" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "tiếng Việt";
    const run = try font.shape(&atlas, s);

    // Every cluster is a real byte offset and a character boundary. A cluster
    // pointing into the middle of a multi-byte character would place a caret
    // somewhere the document cannot be split.
    for (run.glyphs) |g| {
        try testing.expect(g.cluster < s.len);
        try testing.expectEqual(
            @as(usize, g.cluster),
            ui.offsets.alignToChar(s, g.cluster),
        );
    }

    // Left to right, so clusters do not go backwards.
    var last: u32 = 0;
    for (run.glyphs) |g| {
        try testing.expect(g.cluster >= last);
        last = g.cluster;
    }

    // The first glyph starts at byte zero and the pen starts at zero.
    try testing.expectEqual(@as(u32, 0), run.glyphs[0].cluster);
    try testing.expectEqual(@as(f32, 0), run.glyphs[0].pen_x);
}

test "a caret can be placed at every character boundary" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "tiếng Việt";
    const run = try font.shape(&atlas, s);

    // Walking the string forwards, the caret must never go backwards and must
    // reach the full width at the end. `ế` is three bytes and `Việt` has a
    // mark, so this is the case where a per-codepoint model drifts.
    var prev: f32 = -1;
    var b: usize = 0;
    while (b <= s.len) : (b += 1) {
        if (b != ui.offsets.alignToChar(s, b)) continue;
        const x = run.caretX(b);
        try testing.expect(x >= prev);
        prev = x;
    }
    try testing.expectEqual(run.width, run.caretX(s.len));

    // And a click on each caret comes back to the byte it was made from.
    b = 0;
    while (b <= s.len) : (b += 1) {
        if (b != ui.offsets.alignToChar(s, b)) continue;
        const back = run.byteAt(run.caretX(b), s.len);
        try testing.expectEqual(b, back);
    }
}

test "a space advances the pen and emits no glyph" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 256, 256);
    defer atlas.deinit();

    const one = try font.shape(&atlas, "ab");
    const w_one = one.width;

    const two = try font.shape(&atlas, "a b");
    // Shaping saw three characters, and all three are in the run: the space is
    // kept because a caret has to be able to sit on either side of it.
    try testing.expectEqual(@as(usize, 3), font.glyphCount("a b"));
    try testing.expectEqual(@as(usize, 3), two.glyphs.len);
    // Exactly one of them has nothing to draw.
    var inked: usize = 0;
    for (two.glyphs) |g| {
        if (g.hasInk()) inked += 1;
    }
    try testing.expectEqual(@as(usize, 2), inked);
    // The space still took width, and the caret after it is past the gap.
    try testing.expect(two.width > w_one);
    try testing.expect(two.caretX(2) > two.caretX(1));
}

test "glyphs are cached, so the atlas does not grow on a repeat" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 256, 256);
    defer atlas.deinit();

    _ = try font.shape(&atlas, "caching");
    const after_first = atlas.used;
    _ = try font.shape(&atlas, "caching");
    try testing.expectEqual(after_first, atlas.used);
    // A new letter does cost space.
    _ = try font.shape(&atlas, "z");
    try testing.expect(atlas.used > after_first);
}

test "Vietnamese is shaped, not mapped codepoint by codepoint" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    // Decomposed: `e` + combining circumflex + combining acute. Three
    // codepoints, and what a font should draw is one `ế`. `ệ` is `e` + dot
    // below + circumflex, in canonical order (the dot below has the lower
    // combining class). It used to be spelled `e` + dot below alone, which is
    // `ẹ` -- a different letter that happens to be as wide as `ệ` in every
    // font this ran on, so the width assertion below still passed.
    const decomposed = "ti\u{0065}\u{0302}\u{0301}ng vi\u{0065}\u{0323}\u{0302}t";
    const precomposed = "tiếng việt";

    const a = try font.shape(&atlas, precomposed);
    const a_width = a.width;
    const a_glyphs = a.glyphs.len;

    const b = try font.shape(&atlas, decomposed);

    // The two spellings are the same text and must set to the same width. This
    // is the assertion a per-codepoint renderer fails: it would draw the
    // combining marks as separate advancing characters and come out wider.
    try testing.expectApproxEqAbs(a_width, b.width, 0.5);
    try testing.expectEqual(a_glyphs, b.glyphs.len);

    // `tiếng việt` is 10 codepoints and sets as 9 drawable glyphs plus a
    // space. Stated as a bound rather than an equality because whether the
    // tone mark is a separate positioned glyph is a property of the font.
    try testing.expect(b.glyphs.len >= 9);

    // The stacked marks put ink above the bare letter: `ế` must start higher
    // than `e` does. This used to compare `tiếng` against `ting`, which asks
    // whether the marks rise above the `i`'s dot -- a property of the font,
    // not of shaping. Verdana, which fontconfig matches for "sans" on a Mac,
    // sets `ế` at 15 px with its top exactly level with the dot.
    // Read before shaping again: a run borrows the font's scratch buffer.
    const plain = try font.shape(&atlas, "e");
    try testing.expectEqual(@as(usize, 1), plain.glyphs.len);
    const dy_plain = plain.glyphs[0].dy;
    const marked = try font.shape(&atlas, "ế");
    try testing.expect(marked.glyphs.len >= 1);
    var min_dy_marked: f32 = 1e9;
    for (marked.glyphs) |g| min_dy_marked = @min(min_dy_marked, g.dy);
    try testing.expect(min_dy_marked < dy_plain);
}

test "a run installs on a tree and sizes the element" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 256, 256);
    defer atlas.deinit();

    var t = try ui.Tree.init(testing.allocator);
    defer t.deinit();
    const label = try t.appendChild(t.root(), .{});

    try setText(&t, label, &font, &atlas, "Xin chào");
    t.layout(.{ .w = 400, .h = 300 });

    const b = t.bounds(label);
    try testing.expect(b.w > 0);
    try testing.expectApproxEqAbs(font.height(), b.h, 0.01);
    try testing.expectApproxEqAbs(t.text(label).width, b.w, 0.01);

    // Re-setting shorter text shrinks it, which is the whole reason `setText`
    // dirties layout where `setPaint` does not.
    try setText(&t, label, &font, &atlas, "X");
    _ = t.flush();
    try testing.expect(t.bounds(label).w < b.w);
}

test "recolouring text runs no layout" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 256, 256);
    defer atlas.deinit();

    var t = try ui.Tree.init(testing.allocator);
    defer t.deinit();
    const label = try t.appendChild(t.root(), .{});
    try setText(&t, label, &font, &atlas, "theme me");
    t.layout(.{ .w = 400, .h = 300 });

    const before = t.revision;
    t.setPaint(label, .{ .text_color = ui.Color.hex(0xFF0000) });
    const stats = t.flush();
    // The scene must be rebuilt...
    try testing.expect(t.revision > before);
    // ...and the flexbox engine must not have run at all.
    try testing.expectEqual(@as(u32, 0), stats.total());
    try testing.expectEqual(@as(u32, 0), stats.full_layouts);
}

test "a paragraph wraps between Vietnamese syllables, with a real font" {
    // The core's line-breaking tests use hand-built runs where every glyph is
    // the same width. This one uses a font, so it is the test that the two
    // halves fit together: HarfBuzz's clusters are byte offsets into the same
    // string the breaker looks at, and `ế` is three bytes in both.
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 256, 256);
    defer atlas.deinit();

    var buf: ui.text_layout.Buffers = .{};
    defer buf.deinit(testing.allocator);

    const s = "tiếng Việt rất hay và rất khó sắp chữ cho đúng";
    const one = try font.shape(&atlas, s);
    const full_width = one.width;

    // A third of the natural width, so it has to break several times.
    const w = try font.shapeWrapped(&atlas, s, &buf, .{ .width = full_width / 3 });
    try testing.expect(w.lines.len >= 3);
    try testing.expectEqual(@as(u32, @intCast(w.lines.len)), w.run.lines);

    // Every line is whole syllables and valid UTF-8, and none of them is
    // wider than the limit unless it is a single word that cannot fit.
    for (w.lines) |ln| {
        const text = s[ln.start..ln.end];
        try testing.expect(std.unicode.utf8ValidateSlice(text));
        try testing.expect(text.len == 0 or text[0] != ' ');
        try testing.expect(ln.width <= full_width / 3 + 0.01);
    }

    // The lines reassemble into the original, give or take the spaces the
    // breaks consumed.
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(testing.allocator);
    for (w.lines, 0..) |ln, i| {
        if (i > 0) try joined.append(testing.allocator, ' ');
        try joined.appendSlice(testing.allocator, s[ln.start..ln.end]);
    }
    try testing.expectEqualStrings(s, joined.items);

    // And the box is the stack, which is what makes an element sized for it.
    try testing.expect(w.run.height() > one.height());
    try testing.expectEqual(font.line_height, w.run.line_height);
}

test "a mixed-direction paragraph wraps, with a real font" {
    // The hand-built runs in `text_layout.zig` say what each line should hold;
    // this says the two halves fit together on real text. Hebrew comes from a
    // fallback font, so the line's glyphs were produced by two faces and have
    // to end up in one order.
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    var buf: ui.text_layout.Buffers = .{};
    defer buf.deinit(testing.allocator);

    const s = "shalom אבג and גדה again אבג end";
    const one = try font.shape(&atlas, s);
    try testing.expect(one.spans.len > 1);

    const w = try font.shapeWrapped(&atlas, s, &buf, .{ .width = one.width / 3 });
    try testing.expect(w.lines.len >= 3);
    try testing.expectEqual(@as(u32, @intCast(w.lines.len)), w.run.lines);

    var seen: usize = 0;
    for (w.lines) |ln| {
        // Valid UTF-8 and whole characters, which a breaker that split a
        // Hebrew letter in half would not produce.
        try testing.expect(std.unicode.utf8ValidateSlice(s[ln.start..ln.end]));

        // **Each line is in visual order**: its glyph indices run left to
        // right. This is the assertion the old code could not have passed --
        // slicing the paragraph's visual order gave lines whose glyphs jumped
        // back and forth across the line, and it is invisible in a count.
        const gs = w.run.glyphs[ln.first..][0..ln.count];
        for (gs, 0..) |g, k| {
            if (k > 0) try testing.expect(g.pen_x >= gs[k - 1].pen_x - 0.01);
            // The line's offset is folded into `dy`, which is a bitmap top
            // and not a baseline: the glyph's own bearing is in there too, so
            // what can be said is that it is somewhere in this line's band.
            try testing.expect(g.dy > ln.y - one.ascent - 0.01);
            try testing.expect(g.dy < ln.y + w.run.line_height + one.descent);
        }

        // Its spans tile its glyphs, in that order.
        var next = ln.first;
        for (w.spans[ln.span_first..][0..ln.span_count]) |sp| {
            try testing.expectEqual(next, sp.first);
            next += sp.count;
        }
        try testing.expectEqual(ln.first + ln.count, next);
        seen += ln.count;
    }
    // Nothing lost and nothing drawn twice -- the shape of the bug that
    // duplicated a line when fallback and direction first met.
    try testing.expectEqual(w.run.glyphs.len, seen);

    // Every byte has a caret on the line that owns it, inside that line.
    for (0..s.len) |b| {
        const r = w.caret(b);
        try testing.expect(r.x >= -0.01);
        try testing.expect(r.x <= w.lines[w.lineOf(b)].width + 0.01);
    }

    // And a caret inside a Hebrew word still moves right to left: the second
    // letter is to the left of the first.
    const heb = std.mem.indexOf(u8, s, "אבג").?;
    try testing.expect(w.caret(heb).x > w.caret(heb + 2).x);

    // Two Hebrew words in one direction run go right to left as *words*
    // too, which is the half of it a per-word reversal would get wrong --
    // and the half that is hard to read off a 15-pixel screenshot, which is
    // why it is asserted here instead.
    const two = "abc אבג דהו xyz";
    // Its own buffers: wrapping into `buf` again would leave `w` above
    // pointing at glyphs that had been overwritten.
    var pair_buf: ui.text_layout.Buffers = .{};
    defer pair_buf.deinit(testing.allocator);
    const pair = try font.shapeWrapped(&atlas, two, &pair_buf, .{ .width = 1000 });
    const first_word = std.mem.indexOf(u8, two, "אבג").?;
    const second_word = std.mem.indexOf(u8, two, "דהו").?;
    try testing.expect(pair.caret(first_word).x > pair.caret(second_word).x);
    // The Latin on either side is in logical order around them.
    try testing.expect(pair.caret(0).x < pair.caret(second_word).x);
    try testing.expect(pair.caret(two.len).x > pair.caret(first_word).x);
}

test "a selection across a direction boundary is two rectangles, with a real font" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "abc אבג def";
    const run = try font.shape(&atlas, s);
    const heb = std.mem.indexOf(u8, s, "אבג").?;

    // From the middle of the Latin to the middle of the Hebrew: the letters
    // the range does not cover are drawn *between* the two it does, because
    // the second word runs the other way.
    var rects: [8]ui.Rect = undefined;
    const n = run.rangeRects(1, heb + 2, &rects);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(rects[0].x + rects[0].w <= rects[1].x + 0.01);
    try testing.expect(rects[0].w > 0 and rects[1].w > 0);

    // The gap is real: the two rectangles cover less than the box around
    // them, and what is in between is the rest of the Hebrew word.
    const bounds = run.rangeRect(1, heb + 2);
    try testing.expect(rects[0].w + rects[1].w < bounds.w - 0.01);
    const gap_mid = rects[0].x + rects[0].w + (rects[1].x - rects[0].x - rects[0].w) / 2;
    const under = run.clusterAt(gap_mid, s.len);
    try testing.expect(under >= heb + 2 and under < heb + 6);

    // A range inside one direction is one rectangle, and an empty one is
    // none.
    try testing.expectEqual(@as(usize, 1), run.rangeRects(0, 3, &rects));
    try testing.expectEqual(@as(usize, 0), run.rangeRects(2, 2, &rects));
}

test "a character the family lacks is shaped by a font that has it" {
    // Noto Sans has no CJK, no Hebrew and no arrows; before this, all three
    // came out as the font's `.notdef` box and nothing said so.
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "tiếng 日本語 việt";
    const run = try font.shape(&atlas, s);
    try testing.expect(run.glyphs.len > 0);

    // A fallback was opened, and it is not the font we started with.
    try testing.expect(font.fallbacks.items.len >= 1);
    try testing.expect(!std.mem.eql(u8, font.path, font.fallbacks.items[0].path));

    // Every CJK character got ink. Without a fallback they are `.notdef`,
    // which is a box with ink too -- so the test is that each one has a
    // DIFFERENT atlas rectangle, which three copies of one box would not.
    const cjk_start = "tiếng ".len;
    var seen: [3]ui.Glyph = undefined;
    var found: usize = 0;
    for (run.glyphs) |g| {
        if (g.cluster >= cjk_start and g.cluster < cjk_start + 9 and g.hasInk()) {
            if (found < 3) seen[found] = g;
            found += 1;
        }
    }
    try testing.expectEqual(@as(usize, 3), found);
    try testing.expect(seen[0].u0 != seen[1].u0 or seen[0].v0 != seen[1].v0);
    try testing.expect(seen[1].u0 != seen[2].u0 or seen[1].v0 != seen[2].v0);

    // And nothing was left without a glyph.
    try testing.expectEqual(@as(u32, 0), font.missing);
}

test "a fallback keeps the baseline and the byte offsets" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "a日b";
    const run = try font.shape(&atlas, s);
    try testing.expectEqual(@as(usize, 3), run.glyphs.len);

    // Clusters are byte offsets into the whole string, not into the piece
    // the fallback was handed: 0, 1, 4.
    try testing.expectEqual(@as(u32, 0), run.glyphs[0].cluster);
    try testing.expectEqual(@as(u32, 1), run.glyphs[1].cluster);
    try testing.expectEqual(@as(u32, 4), run.glyphs[2].cluster);

    // The pen only moves forward, and the fallback glyph is between its
    // neighbours rather than back at the origin.
    try testing.expect(run.glyphs[0].pen_x < run.glyphs[1].pen_x);
    try testing.expect(run.glyphs[1].pen_x < run.glyphs[2].pen_x);
    try testing.expectEqual(@as(f32, 0), run.glyphs[0].pen_x);

    // And a caret can still be placed by byte, which is the whole reason the
    // clusters have to be absolute.
    try testing.expectEqual(run.glyphs[1].pen_x, run.caretX(1));
    try testing.expectEqual(run.glyphs[2].pen_x, run.caretX(4));

    // The box grew to hold the taller face rather than clipping it.
    try testing.expect(run.ascent >= font.ascent);
    try testing.expect(run.height() >= font.height());
}

test "a run is the same in layout units at every scale, and only its bitmaps differ" {
    var lib = try Library.init();
    defer lib.deinit();
    var atlas = try Atlas.init(testing.allocator, 1024, 1024);
    defer atlas.deinit();
    const s = "Pack my box with five dozen liquor jugs, tiếng Việt 0123";

    var one = lib.openScaled(testing.allocator, "sans", 13, 1) catch |err| switch (err) {
        Error.NoSuchFont => return error.SkipZigTest,
        else => return err,
    };
    defer one.deinit();
    const want = try one.shape(&atlas, s);
    const pens = try testing.allocator.alloc(f32, want.glyphs.len);
    defer testing.allocator.free(pens);
    for (want.glyphs, pens) |g, *p| p.* = g.pen_x;
    const width = want.width;
    const ascent = want.ascent;
    const descent = want.descent;

    // 1.5 is where the face at `round(13 * 1.5)` = 20 pixels made a line 2.6%
    // wider than at 1, and 2 is where the line height came out doubled.
    for ([_]f32{ 1.25, 1.5, 1.75, 2 }) |sc| {
        var f = try lib.openScaled(testing.allocator, "sans", 13, sc);
        defer f.deinit();
        try testing.expectEqual(one.ascent, f.ascent);
        try testing.expectEqual(one.descent, f.descent);
        try testing.expectEqual(one.line_height, f.line_height);
        var fs: FontShaper = .{ .font = &f, .atlas = &atlas };
        try testing.expectEqual(one.line_height, fs.shaper().line_height);

        const run = try f.shape(&atlas, s);
        try testing.expectEqual(width, run.width);
        try testing.expectEqual(ascent, run.ascent);
        try testing.expectEqual(descent, run.descent);
        try testing.expectEqual(pens.len, run.glyphs.len);
        for (run.glyphs, pens) |g, p| {
            try testing.expectEqual(p, g.pen_x);
            // The bitmap is the scaled face's, a whole number of pixels, and
            // three texels a pixel for subpixel text.
            const per: f32 = if (g.subpixel) 3 else 1;
            try testing.expectEqual(@round(g.w * sc), g.w * sc);
            try testing.expectEqual(@as(f32, @floatFromInt(g.u1 - g.u0)), @round(g.w * sc) * per);
        }
    }
}

/// A line's ink, column by column: each glyph's texels summed down its
/// columns and added at the device column the glyph was placed at.
fn columnInk(run: ui.TextRun, atlas: *const Atlas, scale: f32, out: []f64) void {
    @memset(out, 0);
    for (run.glyphs) |g| {
        const x0: i32 = @intFromFloat(@round(g.dx * scale));
        // A subpixel glyph's three coverages a pixel count as their mean.
        const per: usize = if (g.subpixel) 3 else 1;
        var v: usize = g.v0;
        while (v < g.v1) : (v += 1) {
            var u: usize = g.u0;
            while (u < g.u1) : (u += 1) {
                const col = x0 + @as(i32, @intCast((u - g.u0) / per)) + 8;
                if (col < 0 or col >= out.len) continue;
                out[@intCast(col)] += @as(f64, @floatFromInt(atlas.pixels[v * atlas.w + u])) / 255 / @as(f64, @floatFromInt(per));
            }
        }
    }
}

test "at a fractional scale a glyph is drawn at its true size, where layout spaces it" {
    var lib = try Library.init();
    defer lib.deinit();
    const s = "Hàng thứ 1 — tiếng Việt đã được tạo hình, minimum illumination";
    var buf: [1400]f64 = undefined;
    var ideal: [1400]f64 = undefined;
    for ([_]f32{ 1.25, 1.5, 1.75 }) |sc| {
        var f = lib.openScaled(testing.allocator, "sans", 13, sc) catch |err| switch (err) {
            Error.NoSuchFont => return error.SkipZigTest,
            else => return err,
        };
        defer f.deinit();
        var atlas = try Atlas.init(testing.allocator, 1024, 1024);
        defer atlas.deinit();
        const run = try f.shape(&atlas, s);
        columnInk(run, &atlas, sc, &buf);

        // What the glyph would be with no hinting at exactly 13 * scale
        // pixels, placed by the same pens: the shape layout assumed.
        var want = try lib.openScaled(testing.allocator, "sans", 13, sc);
        defer want.deinit();
        // Sized here and not by `openScaled`, so that the reference does
        // not depend on the code it checks.
        const ideal_26_6: c_long = @intFromFloat(@round(13 * sc * 64));
        try testing.expectEqual(@as(c_int, 0), c.FT_Set_Char_Size(want.face, 0, ideal_26_6, 72, 72));
        want.load_flags = c.FT_LOAD_RENDER | c.FT_LOAD_NO_HINTING;
        var a2 = try Atlas.init(testing.allocator, 1024, 1024);
        defer a2.deinit();
        const ref = try want.shape(&a2, s);
        columnInk(ref, &a2, sc, &ideal);

        var l1: f64 = 0;
        var total: f64 = 0;
        for (buf, ideal) |a, b| {
            l1 += @abs(a - b);
            total += b;
        }
        // 16-18% with the bitmaps of the next whole size, full hinting, and
        // about 1.5% now; the rest is the light hinting's snapping of
        // horizontal edges to the pixel rows.
        if (std.c.getenv("ZUK_PRINT_INK") != null or l1 / total >= 0.05) std.debug.print("at {d}: {d:.1}% of the ink is in other columns\n", .{ sc, 100 * l1 / total });
        try testing.expect(l1 / total < 0.05);
    }
}

test "fontconfig's rendering settings become FreeType's load flags as cairo maps them" {
    const R = c.FT_LOAD_RENDER;
    try testing.expectEqual(R | c.FT_LOAD_TARGET_NORMAL, (Rendering{}).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_TARGET_LIGHT, (Rendering{ .style = .slight }).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_TARGET_NORMAL, (Rendering{ .style = .medium }).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_NO_HINTING, (Rendering{ .style = .none }).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_NO_HINTING, (Rendering{ .hinting = false, .style = .full }).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_TARGET_MONO, (Rendering{ .antialias = false }).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_NO_HINTING | c.FT_LOAD_TARGET_MONO, (Rendering{ .antialias = false, .hinting = false }).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_FORCE_AUTOHINT | c.FT_LOAD_TARGET_LIGHT, (Rendering{ .autohint = true, .style = .slight }).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_NO_BITMAP | c.FT_LOAD_TARGET_NORMAL, (Rendering{ .embedded_bitmap = false }).loadFlags(true));
    // LCD: full hinting targets the LCD grid; slight stays light; and with
    // antialiasing off there are no subpixels to speak of.
    try testing.expectEqual(R | c.FT_LOAD_TARGET_LCD, (Rendering{ .subpixel = .rgb }).loadFlags(true));
    try testing.expectEqual(R | c.FT_LOAD_TARGET_LIGHT, (Rendering{ .subpixel = .bgr, .style = .slight }).loadFlags(true));
    try testing.expect(!(Rendering{ .subpixel = .rgb, .antialias = false }).lcd());
    // Full hinting cannot draw a fractional size, so a fractional scale
    // gets light hinting; slight and none are what they were.
    try testing.expectEqual(R | c.FT_LOAD_TARGET_LIGHT, (Rendering{}).loadFlags(false));
    try testing.expectEqual(R | c.FT_LOAD_TARGET_LIGHT, (Rendering{ .style = .slight }).loadFlags(false));
    try testing.expectEqual(R | c.FT_LOAD_NO_HINTING, (Rendering{ .style = .none }).loadFlags(false));
}

test "the settings are read from the matched pattern, and FreeType's defaults stand for what it leaves out" {
    _ = c.FcInit();
    const pat = c.FcPatternCreate().?;
    defer c.FcPatternDestroy(pat);
    try testing.expectEqual(Rendering{}, Rendering.of(pat));
    _ = c.FcPatternAddInteger(pat, "hintstyle", 1);
    _ = c.FcPatternAddInteger(pat, "rgba", c.FC_RGBA_BGR);
    _ = c.FcPatternAddBool(pat, "antialias", 0);
    _ = c.FcPatternAddBool(pat, "embeddedbitmap", 0);
    try testing.expectEqual(Rendering{ .style = .slight, .antialias = false, .embedded_bitmap = false, .subpixel = .bgr }, Rendering.of(pat));
    // A vertical order is drawn grey.
    _ = c.FcPatternDel(pat, "rgba");
    _ = c.FcPatternAddInteger(pat, "rgba", c.FC_RGBA_VRGB);
    try testing.expectEqual(Rendering.Subpixel.none, Rendering.of(pat).subpixel);
}

test "with antialiasing off a glyph is all or nothing, in the same atlas" {
    var lib = try Library.init();
    defer lib.deinit();
    var sans = try openSans(&lib, testing.allocator);
    defer sans.deinit();
    const path = try testing.allocator.dupeSentinel(u8, sans.path, 0);
    defer testing.allocator.free(path);
    var mono = try build(testing.allocator, lib.ft, path, 15, 1, .{ .antialias = false });
    defer mono.deinit();
    var atlas = try Atlas.init(testing.allocator, 256, 256);
    defer atlas.deinit();
    const run = try mono.shape(&atlas, "Mo no");
    // The space has no ink, though FreeType draws it as one empty pixel.
    try testing.expect(!run.glyphs[2].hasInk());
    var ink: usize = 0;
    for (run.glyphs) |g| {
        var v: usize = g.v0;
        while (v < g.v1) : (v += 1) {
            for (atlas.pixels[v * atlas.w + g.u0 .. v * atlas.w + g.u1]) |px| {
                try testing.expect(px == 0 or px == 255);
                if (px == 255) ink += 1;
            }
        }
    }
    try testing.expect(ink > 0);
}

test "an LCD screen gets three coverages a pixel, in its own order" {
    var lib = try Library.init();
    defer lib.deinit();
    var sans = try openSans(&lib, testing.allocator);
    defer sans.deinit();
    const path = try testing.allocator.dupeSentinel(u8, sans.path, 0);
    defer testing.allocator.free(path);

    var runs: [2]struct { font: Font, atlas: Atlas } = undefined;
    for (&runs, [_]Rendering.Subpixel{ .rgb, .bgr }) |*r, order| {
        r.font = try build(testing.allocator, lib.ft, path, 15, 1, .{ .style = .slight, .subpixel = order });
        r.atlas = try Atlas.init(testing.allocator, 512, 256);
    }
    defer for (&runs) |*r| {
        r.font.deinit();
        r.atlas.deinit();
    };
    const rgb = try runs[0].font.shape(&runs[0].atlas, "Wave o");
    const bgr = try runs[1].font.shape(&runs[1].atlas, "Wave o");

    var fringed: usize = 0;
    for (rgb.glyphs, bgr.glyphs) |g, h| {
        if (!g.hasInk()) {
            // A space is no ink in either order.
            try testing.expect(!g.subpixel and !h.hasInk());
            continue;
        }
        try testing.expect(g.subpixel and h.subpixel);
        // Three texels for every pixel the quad covers.
        try testing.expectEqual(@as(f32, @floatFromInt(g.u1 - g.u0)), g.w * 3);
        var v: usize = 0;
        while (v < g.v1 - g.v0) : (v += 1) {
            var x: usize = 0;
            while (x < g.u1 - g.u0) : (x += 3) {
                const a = runs[0].atlas.pixels[(g.v0 + v) * runs[0].atlas.w + g.u0 + x ..][0..3];
                const b = runs[1].atlas.pixels[(h.v0 + v) * runs[1].atlas.w + h.u0 + x ..][0..3];
                // The same coverages, the outer two swapped.
                try testing.expectEqual(a[0], b[2]);
                try testing.expectEqual(a[1], b[1]);
                try testing.expectEqual(a[2], b[0]);
                if (a[0] != a[2]) fringed += 1;
            }
        }
    }
    // An edge covers its subpixels unequally, which is the whole point.
    try testing.expect(fringed > 0);

    // And which way: on an RGB screen red is the left third of a pixel, so
    // the left edge of an `l`'s stem lights blue more than red, and the
    // right edge red more than blue. Seen in the demo too: (91, 130, 162)
    // left of an `H`'s stem, (141, 114, 85) right of it.
    const l = (try runs[0].font.shape(&runs[0].atlas, "l")).glyphs[0];
    const row = (l.v0 + (l.v1 - l.v0) / 2) * runs[0].atlas.w;
    const px = runs[0].atlas.pixels[row + l.u0 .. row + l.u1];
    var first: ?usize = null;
    var last: usize = 0;
    var x: usize = 0;
    while (x < px.len) : (x += 3) {
        if (px[x] == 0 and px[x + 1] == 0 and px[x + 2] == 0) continue;
        if (first == null) first = x;
        last = x;
    }
    try testing.expect(px[first.? + 2] > px[first.?]);
    try testing.expect(px[last] > px[last + 2]);
}

test "subpixel glyphs keep their texels whole at a fractional scale" {
    var lib = try Library.init();
    defer lib.deinit();
    var sans = try openSans(&lib, testing.allocator);
    defer sans.deinit();
    const path = try testing.allocator.dupeSentinel(u8, sans.path, 0);
    defer testing.allocator.free(path);
    var f = try build(testing.allocator, lib.ft, path, 13, 1.5, .{ .style = .full, .subpixel = .rgb });
    defer f.deinit();
    // Full hinting cannot draw 19.5 pixels; light hinting, LCD rendering.
    try testing.expectEqual(@as(i32, c.FT_LOAD_RENDER | c.FT_LOAD_TARGET_LIGHT), f.load_flags);
    var atlas = try Atlas.init(testing.allocator, 512, 256);
    defer atlas.deinit();
    const run = try f.shape(&atlas, "Mo");
    for (run.glyphs) |g| {
        try testing.expect(g.subpixel);
        try testing.expectEqual(@as(f32, @floatFromInt(g.u1 - g.u0)), @round(g.w * 1.5) * 3);
    }
}

/// Where a glyph's ink is, horizontally: the coverage-weighted mean of its
/// columns, in device pixels from the quad's left edge.
fn inkCentre(atlas: *const Atlas, g: ui.Glyph) f64 {
    var sum: f64 = 0;
    var moment: f64 = 0;
    const per: u16 = if (g.subpixel) 3 else 1;
    var v: usize = g.v0;
    while (v < g.v1) : (v += 1) {
        var u: usize = g.u0;
        while (u < g.u1) : (u += 1) {
            const ink: f64 = @floatFromInt(atlas.pixels[v * atlas.w + u]);
            const col: f64 = @as(f64, @floatFromInt((u - g.u0) / per)) + 0.5;
            sum += ink;
            moment += ink * col;
        }
    }
    return if (sum == 0) 0 else moment / sum;
}

/// Where the eye would see a glyph's ink if it were drawn exactly at its pen,
/// in device pixels from the pixel the pen is in: the outline moved by the
/// pen's whole fraction of a pixel, to FreeType's 64th, and rasterised.
///
/// This and not "the bitmap at a whole pixel, plus the fraction" is the
/// yardstick, because the ink's centre on a grid of pixels does not move in
/// step with the outline: an `l`'s 1.2-pixel stem moved a quarter pixel moves
/// its ink's centre by 0.21 of one. That is what any position looks like on a
/// pixel grid, so it is not an error of the step.
fn exactCentre(f: *Font, gid: u32, frac: f64) !f64 {
    if (c.FT_Load_Glyph(f.face, gid, f.load_flags & ~@as(i32, c.FT_LOAD_RENDER)) != 0) return error.LoadFailed;
    const slot = f.face.*.glyph;
    c.FT_Outline_Translate(&slot.*.outline, @intFromFloat(@round(frac * 64)), 0);
    if (c.FT_Render_Glyph(slot, c.FT_RENDER_MODE_NORMAL) != 0) return error.RenderFailed;
    const bm = slot.*.bitmap;
    var sum: f64 = 0;
    var moment: f64 = 0;
    for (0..bm.rows) |y| for (0..bm.width) |x| {
        const ink: f64 = @floatFromInt(bm.buffer[y * @as(usize, @intCast(bm.pitch)) + x]);
        sum += ink;
        moment += ink * (@as(f64, @floatFromInt(x)) + 0.5);
    };
    return @as(f64, @floatFromInt(slot.*.bitmap_left)) + moment / sum;
}

/// The mean and the worst distance, in device pixels, between where a
/// glyph's ink is drawn and where it would be drawn exactly at its pen, over
/// a line.
fn placement(f: *Font, atlas: *Atlas, s: []const u8) !struct { mean: f64, worst: f64 } {
    const run = try f.shape(atlas, s);
    c.hb_buffer_reset(f.buf);
    c.hb_buffer_add_utf8(f.buf, s.ptr, @intCast(s.len), 0, @intCast(s.len));
    c.hb_buffer_guess_segment_properties(f.buf);
    c.hb_shape(f.hb, f.buf, null, 0);
    var n: c_uint = 0;
    const infos = c.hb_buffer_get_glyph_infos(f.buf, &n);
    var worst: f64 = 0;
    var total: f64 = 0;
    var count: f64 = 0;
    for (run.glyphs, 0..) |g, i| {
        if (!g.hasInk()) continue;
        const sc: f64 = f.scale;
        const x = @as(f64, g.pen_x) * sc;
        const want = @floor(x) + try exactCentre(f, infos[i].codepoint, x - @floor(x));
        // Where it is: the quad's left edge plus the centre of the bitmap
        // the run points at -- what is drawn, read from the atlas.
        const got = @as(f64, g.dx) * sc + inkCentre(atlas, g);
        worst = @max(worst, @abs(got - want));
        total += @abs(got - want);
        count += 1;
    }
    return .{ .mean = total / count, .worst = worst };
}

test "a glyph is drawn within an eighth of a pixel of its pen, not a half" {
    var lib = try Library.init();
    defer lib.deinit();
    var sans = try openSans(&lib, testing.allocator);
    defer sans.deinit();
    const path = try testing.allocator.dupeSentinel(u8, sans.path, 0);
    defer testing.allocator.free(path);
    const s = "illuminating minimum, lilliputian millinery; 1111 llll";
    for ([_]f32{ 1, 1.5, 2 }) |sc| {
        var quarter = try build(testing.allocator, lib.ft, path, 13, sc, .{ .style = .slight });
        defer quarter.deinit();
        try testing.expectEqual(@as(u8, 4), quarter.x_steps);
        var whole = try build(testing.allocator, lib.ft, path, 13, sc, .{ .style = .slight });
        defer whole.deinit();
        whole.x_steps = 1;
        var a1 = try Atlas.init(testing.allocator, 1024, 512);
        defer a1.deinit();
        var a2 = try Atlas.init(testing.allocator, 1024, 512);
        defer a2.deinit();
        const q = try placement(&quarter, &a1, s);
        const w = try placement(&whole, &a2, s);
        if (std.c.getenv("ZUK_PRINT_PLACEMENT") != null) std.debug.print(
            "at {d}: a quarter apart, mean {d:.3} px, worst {d:.3}; whole pixels, mean {d:.3}, worst {d:.3}\n",
            .{ sc, q.mean, q.worst, w.mean, w.worst },
        );
        // Positions an eighth of a pixel off at most, against half a pixel:
        // a mean of about a sixteenth against a quarter. The worst is not an
        // eighth, because on a grid of pixels the ink of a thin stem moves
        // faster than its outline at some phases -- but it is under half of
        // what whole pixels give.
        try testing.expect(q.mean < 0.08);
        try testing.expect(w.mean > 0.18);
        try testing.expect(q.worst < w.worst / 2);
    }
}

test "an atlas that grows under a run leaves the run pointing at its own glyphs" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var small = try Atlas.init(testing.allocator, 32, 32);
    defer small.deinit();
    var big = try Atlas.init(testing.allocator, 2048, 512);
    defer big.deinit();

    // Shaped into a 32x32 atlas and kept, as `Tree.setText` keeps a run.
    const first = try font.shape(&small, "Hello");
    const kept = try testing.allocator.dupe(ui.Glyph, first.glyphs);
    defer testing.allocator.free(kept);
    const w0 = small.w;
    const h0 = small.h;
    // Enough new glyphs, at four steps each, to outgrow it several times.
    _ = try font.shape(&small, "The quick brown fox jumps over the lazy dog, 0123456789 ÀÁÂÃÈÉÊÌÍÒÓÔÕÙÚÝàáâãèéêìíòóôõùúýĂăĐđƠơƯư");
    try testing.expect(small.grown > 0);
    try testing.expect(@as(u32, small.w) * small.h > @as(u32, w0) * h0);

    // The same five glyphs drawn into an atlas that never had to grow.
    var fresh = try lib.open(testing.allocator, "sans", 15);
    defer fresh.deinit();
    const want = try fresh.shape(&big, "Hello");
    for (kept, want.glyphs) |g, h| {
        try testing.expectEqual(h.u1 - h.u0, g.u1 - g.u0);
        try testing.expectEqual(h.v1 - h.v0, g.v1 - g.v0);
        for (0..g.v1 - g.v0) |y| for (0..g.u1 - g.u0) |x| {
            try testing.expectEqual(
                big.view().at(@intCast(h.u0 + x), @intCast(h.v0 + y)),
                small.view().at(@intCast(g.u0 + x), @intCast(g.v0 + y)),
            );
        };
    }
}

test "a character no font has is counted, not hidden" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 256, 256);
    defer atlas.deinit();

    // A private-use codepoint: nothing on any system has a glyph for it.
    _ = try font.shape(&atlas, "a\u{F0000}b");
    try testing.expect(font.missing >= 1);
}

test "an English word in a Hebrew line is not reversed" {
    // The bug this fixes, end to end: HarfBuzz handed the whole line as one
    // right-to-left buffer shapes `abc` as `cba`. Split into direction runs,
    // it does not. Checked on the glyphs, because that is where it was wrong.
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "אבג abc דהו";
    const run = try font.shape(&atlas, s);
    // Eleven characters, eleven glyphs: no duplication, which is what the
    // right-to-left cluster range used to produce.
    try testing.expectEqual(@as(usize, 11), run.glyphs.len);

    // `a`, `b`, `c` are at bytes 7, 8, 9 and must appear in that order from
    // left to right.
    var xa: f32 = -1;
    var xb: f32 = -1;
    var xc: f32 = -1;
    for (run.glyphs) |g| switch (g.cluster) {
        7 => xa = g.pen_x,
        8 => xb = g.pen_x,
        9 => xc = g.pen_x,
        else => {},
    };
    try testing.expect(xa >= 0 and xb >= 0 and xc >= 0);
    try testing.expect(xa < xb);
    try testing.expect(xb < xc);

    // And the Hebrew still runs the other way: the first logical word is on
    // the right of the line, the last on the left.
    var first_hebrew: f32 = -1;
    var last_hebrew: f32 = -1;
    for (run.glyphs) |g| {
        if (g.cluster == 0) first_hebrew = g.pen_x;
        if (g.cluster == 15) last_hebrew = g.pen_x;
    }
    try testing.expect(last_hebrew < first_hebrew);
}

test "a right-to-left run inside English keeps its own order" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "abc אבג def";
    const run = try font.shape(&atlas, s);
    try testing.expectEqual(@as(usize, 11), run.glyphs.len);

    // Latin before and after, in order; Hebrew between them, reversed.
    var x0: f32 = -1;
    var x4: f32 = -1;
    var x8: f32 = -1;
    var x10: f32 = -1;
    for (run.glyphs) |g| switch (g.cluster) {
        0 => x0 = g.pen_x,
        4 => x4 = g.pen_x,
        8 => x8 = g.pen_x,
        10 => x10 = g.pen_x,
        else => {},
    };
    try testing.expect(x0 < x8);
    try testing.expect(x8 < x4);
    try testing.expect(x4 < x10);
}

test "Latin and Vietnamese take the path that never runs the algorithm" {
    // The fast path has to produce the same answer, not merely be faster.
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "tiếng Việt";
    try testing.expect(!ui.bidi.hasRtl(s));
    const run = try font.shape(&atlas, s);
    var prev: f32 = -1;
    for (run.glyphs) |g| {
        try testing.expect(g.pen_x >= prev);
        prev = g.pen_x;
    }
    // Clusters ascend too, which is what "one left-to-right run" means.
    var last: u32 = 0;
    for (run.glyphs) |g| {
        try testing.expect(g.cluster >= last);
        last = g.cluster;
    }
}

test "the caret goes on the other side of right-to-left text" {
    // Rendering mixed text correctly made the caret over it visibly wrong:
    // before the first character of a right-to-left word is to its RIGHT,
    // and the old arithmetic walked the glyphs assuming clusters ascend.
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    // "abc " then three Hebrew letters at bytes 4, 6, 8, then " def".
    const s = "abc אבג def";
    const run = try font.shape(&atlas, s);
    try testing.expectEqual(@as(usize, 3), run.spans.len);
    try testing.expect(!run.spans[0].rtl());
    try testing.expect(run.spans[1].rtl());
    try testing.expect(!run.spans[2].rtl());

    // The Latin before it still reads left to right.
    try testing.expect(run.caretX(0) < run.caretX(1));
    try testing.expect(run.caretX(1) < run.caretX(4));

    // Inside the Hebrew the caret moves LEFT as the offset grows, which is
    // the whole point: byte 4 is the first Hebrew letter and sits rightmost.
    try testing.expect(run.caretX(4) > run.caretX(6));
    try testing.expect(run.caretX(6) > run.caretX(8));

    // The caret before byte 4 is the right edge of the Hebrew stretch, and
    // the caret at its end is the left edge -- so the whole stretch lies
    // between the Latin on either side.
    try testing.expect(run.caretX(3) <= run.caretX(10));
    try testing.expect(run.caretX(10) < run.caretX(11));
}

test "a click in right-to-left text rounds to the right byte" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "abc אבג def";
    const run = try font.shape(&atlas, s);

    // Click on the middle of each Hebrew glyph: the character under the
    // pointer is the one drawn there, whichever way the text runs. The x
    // comes from the glyph and not from two carets, because at the edge of a
    // direction run two carets are two different places.
    for ([_]usize{ 4, 6, 8 }) |b| {
        var mid: f32 = -1;
        for (run.glyphs, 0..) |g, i| {
            if (g.cluster != b) continue;
            const right = if (i + 1 < run.glyphs.len) run.glyphs[i + 1].pen_x else run.width;
            mid = (g.pen_x + right) * 0.5;
        }
        try testing.expect(mid >= 0);
        try testing.expectEqual(b, run.clusterAt(mid, s.len));
    }

    // And they really are drawn in the opposite order from the bytes.
    var x4: f32 = 0;
    var x8: f32 = 0;
    for (run.glyphs) |g| {
        if (g.cluster == 4) x4 = g.pen_x;
        if (g.cluster == 8) x8 = g.pen_x;
    }
    try testing.expect(x8 < x4);

    // And a click rounds to a caret position that is a real character
    // boundary, never into the middle of a letter.
    var x: f32 = 0;
    while (x < run.width) : (x += 1) {
        const at = run.byteAt(x, s.len);
        try testing.expect(at <= s.len);
        try testing.expect(at == s.len or (s[at] & 0xC0) != 0x80);
    }
}

test "a caret round-trips through its own x in mixed text" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    const s = "abc אבג def";
    const run = try font.shape(&atlas, s);
    // Every character boundary that is not a direction boundary -- those are
    // two places on the screen for one offset, and the round trip can land on
    // either.
    for ([_]usize{ 0, 1, 2, 6, 8, 11, 12 }) |b| {
        const x = run.caretX(b);
        try testing.expectEqual(b, run.byteAt(x, s.len));
    }
}

test "text all one direction carries no table at all" {
    var lib = try Library.init();
    defer lib.deinit();
    var font = try openSans(&lib, testing.allocator);
    defer font.deinit();
    var atlas = try Atlas.init(testing.allocator, 512, 512);
    defer atlas.deinit();

    // The common case pays nothing: an empty table means one left-to-right
    // stretch, and every caret function reads it that way.
    const run = try font.shape(&atlas, "tiếng Việt");
    try testing.expectEqual(@as(usize, 0), run.spans.len);
    try testing.expect(run.caretX(0) < run.caretX(6));

    // A line that is nothing but Hebrew does carry one, because it is not
    // left to right.
    const heb = try font.shape(&atlas, "אבג");
    try testing.expectEqual(@as(usize, 1), heb.spans.len);
    try testing.expect(heb.spans[0].rtl());
    try testing.expect(heb.caretX(0) > heb.caretX(6));
}
