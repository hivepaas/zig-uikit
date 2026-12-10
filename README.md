# zig-uikit

A declarative GPU UI toolkit for Zig.

> **Status: pre-alpha.** The layout core, the scene layer, a Vulkan renderer
> with a Wayland window, a Metal renderer with a macOS window, a shaped-text
> stack, a keyboard and input methods on both platforms that type into one
> document, and an AT-SPI accessibility tree, exist and are tested. Both
> backends draw text; accessibility is Linux-only so far.
> There are **six** widgets — a text field, a push button, a check box, a
> scroll bar, a radio group and a list — and nothing else: no menu, no combo
> box. The list picks one row or none: no ranges, no Shift-click, no drag
> across rows. Expect the API to change without notice.

```sh
zig build test                           # 345 tests, no platform dependencies
zig build demo                           # renders docs/demo.png, and checks the focus layer
zig build bench -Doptimize=ReleaseFast   # what it costs
zig build test-text                      # 40 tests, needs a font installed
zig build test-input                     # 24 tests, needs xkbcommon and a layout
zig build check-macos                    # type-checks the macOS sources, from Linux
zig build test-gpu                       # Vulkan: 12 tests; Metal: 12 tests
zig build gpu-demo                       # renders on the GPU, diffs against the reference
zig build window                         # opens a window and renders into it
zig build a11y-probe                     # drives the accessibility bridge with no window
python3 tools/a11y_oracle.py             # asks Orca what it makes of a held-open tree
python3 tools/a11y_speech.py             # asks Orca's generator what it would say out loud
python3 tools/a11y_at_point.py           # asks Orca's mouse review what is under each label
sh tools/compositor_checks.sh zig-out/bin/window_demo   # 31 window checks under sway and Weston
```

`window` takes `--capture`, `--sweep`, `--type`, `--scroll` and
`--a11y-events`; `--type` scripts a sequence of keystrokes through the editable
field and `--scroll` a run of wheel steps through the list, each reporting what
it cost (with `--virtual`, under sway, a checked script through the
compositor instead: see "The wheel through sway"). The last two steps follow the target: Vulkan and Wayland on
Linux, Metal and AppKit on macOS. `test-input` is Linux-only, and so is the
AT-SPI bridge, which the window starts if an accessibility bus is there and
runs without if it is not.
`zig build test` needs nothing. Everything else links fontconfig,
FreeType and HarfBuzz, because the demos share one source file and that file
can set text — on macOS that means Homebrew:
`brew install harfbuzz freetype fontconfig pkgconf`.

![a window's worth of interface, rendered by the software rasteriser](docs/demo.png)

Everything above is drawn by this repository: layout, clipping, culling, the
popover escaping the panel that owns it, the text, and the pixels themselves.
There is no window and no GPU involved — that image is the software reference
rasteriser. The text is shaped by HarfBuzz and rasterised by FreeType, and it is
in Vietnamese because `tiếng Việt` stacks a tone mark over a vowel that already
carries a diacritic, which is the shortest string that tells you whether a text
stack actually shapes or merely maps codepoints to glyphs.

```zig
var t = try ui.Tree.init(gpa);
defer t.deinit();

try t.setStyle(t.root(), .{ .axis = .col, .padding = 8, .gap = 4 });
const row = try t.appendChild(t.root(), .{ .axis = .row, .height = .{ .fixed = 32 } });
const label = try t.appendChild(row, .{ .width = .{ .grow = 1 } });

t.setPaint(row, .{ .background = ui.Color.hex(0x2F3135), .corner_radius = 6 });

t.layout(.{ .w = 1280, .h = 720 });

// Later. Only what changed is recomputed; an unchanged frame does nothing.
try t.setStyle(label, .{ .width = .{ .grow = 2 } });
const cost = t.flush();   // .intrinsic, .position, .fast_path, .slow_path

var scene = ui.Scene.init(gpa);
_ = try scene.build(&t);  // a flat list of 60-byte quads, ready to upload
```

Text is installed on an element, not drawn by a call:

```zig
var lib = try text.Library.init();
var font = try lib.open(gpa, "sans", 13);     // fontconfig matches the family
var atlas = try text.Atlas.init(gpa, 512, 512);

try text.setText(&t, label, &font, &atlas, "Xin chào");
t.setPaint(label, .{ .text_color = ui.Color.white });
```

`setText` shapes and dirties layout, because text is a size input. `setPaint`
does not, because colour is not. That split is the whole design in one line.

The tree is **retained and mutated**, not rebuilt per frame. That is the whole
point: a frame arena reset wholesale cannot reuse last frame's subtrees, which
is where the saving comes from. A declarative layer belongs on top of this, and
`setStyle` compares before marking dirty so that re-setting an unchanged style
every frame costs nothing.

## The scene layer

`Paint` is a separate struct from `Style`, reached by a separate setter, and
that separation is the point rather than tidiness. `Style.eql` is what decides
whether an element is dirty for layout, so a background colour living in `Style`
would mean that recolouring a button runs the flexbox engine over its container.
Measured on this library, 1 641 elements:

| | cost | for comparison |
| --- | --- | --- |
| `flush()`, nothing changed | **1.3 ns** | GPUI unchanged frame: 2.32 ms of CPU |
| `setPaint` a leaf + `flush()` | **1.9 ns** | GPUI leaf style: 3.9 ms |
| `setStyle` a leaf's *size* + `flush()` | 142 ns | propagates; no GPUI equivalent |
| full `layout()` | 24 us | GPUI full refresh: 3.50 ms |
| `Scene.build`, nothing changed | 3.8 ns | one integer comparison |
| `Scene.build`, full rebuild | 8.4 us | 0.36% of GPUI's unchanged frame |
| `Scene.build`, full rebuild **with text** | 24 us | 8 985 quads, 7 344 of them glyphs |

This is the first time the shipped library has been measured rather than the
prototype in the benchmark repository, and the point of running it was that it
could have failed. It did not.

The scene is **rebuilt whole, never patched**. A full rebuild is 8.4 us against
the 2.32 ms it is competing with, so a second dirty-tracking system would be
maintaining bugs in exchange for microseconds. What keeps the headline claim
true end to end is instead a revision counter: `Scene.build` returns after one
integer comparison when nothing has changed.

There is one primitive, a 60-byte clipped rectangle, and it carries its own
absolute clip rectangle rather than relying on push/pop state — so the list
survives being bucketed by painting layer, the GPU gets one draw call, and a
subtree outside its clip is skipped in a single test.

**A glyph is that same primitive**, with its coverage read from an atlas instead
of from a distance field. The alternative — a second list and a second pipeline
for text — would mean interleaving draw calls to keep a label painting over its
own background, which is to say reconstructing by hand the ordering that one
sorted list gives for free. The cost of not doing that is twelve bytes on every
box quad in the scene: 48 became 60, and a full rebuild of the 1 641-element
grid went from 8.1 us to 8.4 us. The struct is deliberately *not* padded out to
a 64-byte cache line, because 6% more bandwidth to buy an aligned instance fetch
is not something any measurement here asks for.

`src/raster.zig` is a software rasteriser. It is **not** the renderer: it exists
because paint is the one part of a toolkit that cannot be checked by asserting
on numbers, and `coverage` in it is the signed distance field the GPU shader
was written from, so the two cannot quietly disagree.

### Two bugs the picture found that the tests did not

Rendering the demo immediately falsified something the test suite had been happy
with for 46 tests. A single non-wrapping flex line was taking its cross size as
the *largest child*, where CSS 9.4 step 8 says it is the *container's inner
cross size*. An invisible 116-pixel popover anchor inside a 28-pixel toolbar row
was therefore pushing that row's icon and label 51 pixels down. Fixing it also
deleted a per-element cache: the correct rule needs no maximum over siblings, so
the fast path got smaller as well as right.

The second: `clip_children` was clipping at the element's outer edge, so the
first overflowing child painted straight over the border meant to contain it.
CSS clips to the padding box. Both now have regression tests, but neither was
going to be found by writing more assertions.

### Paint order is child order, so a tree has to be able to insert

`Scene.build` walks `first_child` and `next_sibling`, so an element added
later paints over the ones already there. That makes `appendChild` alone
insufficient the first time something has to go *behind* something that
already exists — a text field's selection rectangles, which sit under the
glyphs, and which it has to be able to make more of at the moment a selection
turns out to need more.

`insertBefore(sibling, style)` is the rest of it. The children are a singly
linked list, so it walks from `first_child` to find the link to rewrite:
O(children) on a list that appending is O(1) into. That is the trade the list
was chosen for, `child_list` exists for the searches that could not live with
it, and inserting is the rarer operation. `last_child` never changes, because
there is always a sibling after the new element — the one it went before.

The thing to be careful of is that **index order and child order now
disagree**. Indices are handed out in creation order; the links are what every
traversal reads — the pre-order walk, the flex pass, the scene builder, and
`childrenOf`, which is rebuilt from them. A test inserts three children into a
row and checks the one with the highest index is laid out first.

### Out of flow

`position: .absolute` takes an element out of its parent's flow and places it
at `left`/`top` from the parent's content origin. It contributes nothing to its
parent's content size and nothing to its siblings' arithmetic, and they
contribute nothing to it.

It exists because the alternative was being written over and over. A caret, a
selection highlight, a preedit underline and a popover were each **four layout
elements** — a zero-width anchor, a spacer whose *width* was the x coordinate,
a column, and a spacer whose *height* was the y — with a comment at every site
naming the feature that was missing. Five such sites, and the demo was 201
layout elements for 71 things a person would name. It is 172 now.

And it changes what a caret costs, which matters because a caret moves on
every keystroke. Measured on the same 1 649-element tree, both shapes built
side by side so the comparison is a ratio and not two sessions:

| moving a caret by one pixel | | |
| --- | --- | --- |
| a spacer's width | 71.7 ns | 8.0 units of layout work |
| an out-of-flow element | **22.8 ns** | **2.0 units** |

A spacer's width is a size change, so it climbs: the anchor's content size
changes, then the row's, and the row re-runs. An out-of-flow element cannot
change anything above it, so `flushElement` recomputes it, places it, and
stops — which is the one special case the feature adds to the layout engine.

Two deliberate differences from CSS. The offsets are relative to the **parent**
and not to a "nearest positioned ancestor": that rule is for documents, where
the thing you position against is often far up the tree, and here the parent is
the thing the overlay belongs to. And `grow` out of flow means "fill what is
left after the offset" rather than "take a share of the free space", because
there are no siblings to share with — a backdrop behind a popover wants exactly
that.

One thing a caller has to know: an out-of-flow child is **not** centred by its
parent's `align_items`, so whatever places it says where it goes. The demo's
overlays compute their vertical offset from the field's content height for
that reason, and a test pins it.

### Scrolling is layout, not a transform

The demo's list has always had more rows than fit, and the wheel has always
done nothing: `wl_pointer`'s `axis` handler was an empty function. It is not
any more.

`Style.scroll_x` and `scroll_y` sit on the element that **clips**, not on its
children, and are subtracted from where the children are placed. So a scroll
box is one element whose content is longer than it is, and the rows inside it
never learn they are in one.

**It is in layout and not in the scene builder**, which is the decision worth
stating. Offsetting the quads at draw time would be cheaper and would make the
bounds lie: hit testing, `Component.GetExtents` and a caret rectangle all read
what layout produced, and two answers to "where is this row" is the kind of
disagreement that shows up as a screen reader pointing at the wrong thing. A
test scrolls a list and checks the hit test follows.

What it costs, measured on the 172-element demo over 200 wheel steps:

| | |
| --- | --- |
| applying one scroll — clamp, extent, `setStyle` | **285-408 ns** |
| the frame it lands in, end to end | ~8.7 us |
| a frame that scrolled nothing | 156-366 ns |

The frame figure is the hit test, the layout flush and a full scene rebuild of
649 quads, because everything inside the box really did move. The scroll
itself does not climb: the box's own size did not change, so `flushElement`
repositions its subtree and stops — the same property `position: .absolute`
has, and a test asserts the elements above and after the box do not move.

A wheel event names a position and not an element, so `Tree.scrollTargetAt`
walks up from the hit until it finds a box with content past its edge: a list
inside a panel scrolls the list, and the same wheel over the panel's margin
scrolls the panel. `scrollBy` clamps and returns how far it really went, which
is how a caller knows the box is at its end and the wheel should pass to
whatever is behind it — a decision this layer reports rather than makes.

Only `axis` is handled and not `axis_discrete`, deliberately: the protocol
always sends `axis` and sends `axis_discrete` as extra information about the
same movement, so acting on both scrolls twice.

### A known divergence from CSS

`align_items` defaults to `start` here, where CSS defaults it to `stretch`. Every
container that should fill its parent across its axis has to say so. Whether
that is the right default is still open; it is written down rather than
discovered later.

## Text

`zig build test-text` — 40 tests, and they need a font installed, which is why
they are not in `zig build test`.

**HarfBuzz is in the first slice of text, not a later one.** The tempting
shortcut is one glyph per codepoint through `FT_Get_Char_Index`: about thirty
lines, and it renders English correctly. It renders `tiếng Việt` wrongly.
Vietnamese stacks a tone mark over a vowel that may already carry a diacritic,
and whether that is one precomposed glyph or two glyphs positioned by the
font's `GPOS` table is a property of the font, not of the text. Only the shaper
knows. A toolkit written in Vietnam that cannot set Vietnamese is not a toolkit
with a missing feature; it is one built on a model that has to be thrown away.

A test asserts the consequence directly: `tiếng việt` written with precomposed
characters and written with combining marks must shape to the same width and
the same glyph count. A per-codepoint renderer fails that.

Running it on a Mac, where fontconfig matches Verdana rather than DejaVu, found
two faults in the test itself. The combining spelling of `việt` was `e` + dot
below, which is `ẹ` — a different letter that happens to be as wide as `ệ` — so
the test compared two different words and passed. And it checked that the
marks on `ế` rise above the dot of the `i` in `ting`, which is a property of
the font: Verdana at 15 px sets them exactly level. It now checks that `ế`
starts higher than a bare `e`, which holds for any font with marks at all.

### The core does not link a font engine

`zig build test` still runs on a machine with no fonts, no GPU and no
compositor, and that property was worth keeping. So the split is:

- `src/text/` is a separate module. It links fontconfig, FreeType and
  HarfBuzz, and it is the only thing that knows what a font is.
- `src/glyph.zig` is in the core and is plain numbers: where each glyph sits,
  which atlas texels it reads, the run's width and the font's ascent and
  descent. The core lays out around that and emits primitives for it without
  being able to produce any of it.

The direction matters. Had `Tree.setText` taken a string and a font, the layout
core would link three C libraries. Taking an already-shaped run instead also
puts shaping where it belongs: it happens when the text changes, not once per
frame — and the measurement says why.

### Shaping costs 2.1 us, which is the argument for not doing it per frame

| | cost |
| --- | --- |
| shape a 40-character Vietnamese line, warm glyph cache | **2.1 us** |
| shape it *and* install it on an element | 2.1 us (+40 ns for the copy) |
| rebuild a scene of 8 985 quads, 7 344 of them glyphs | 24 us |
| recolour text and flush | **1.4 ns** |

Shaping one line costs a quarter of what rebuilding the entire 1 641-element
scene costs. A window with 1 224 labels in it, re-shaped every frame, would be
**2.6 ms** — which is, to within rounding, the 2.32 ms that this project exists
to argue against. Element-level reactivity is not an optimisation here; it is
the only thing that makes a text-heavy window affordable at all.

**That 2.1 us is a hot-cache number, and a keystroke is not.** The figure above
comes from a tight loop with the font tables, the glyph cache and the scratch
buffer all in L1. A keystroke arrives tens of milliseconds after the last one
with every one of those evicted, and the same line then shapes in **12-60 us**.
Measured in the running window, not inferred: `zig build window` with `--type`
reshapes after each scripted keystroke and then shapes the identical line a
second time, so the report carries both numbers side by side and the
disagreement explains itself.

| | cost |
| --- | --- |
| reshape after a keystroke, cold | 15-27 us mean, 57-64 us worst |
| the same line shaped again, immediately | **2.9-3.2 us** |

Neither number changes the conclusion above — 1 224 labels shaped back to back
are 1 224 hot shapes, so 2.6 ms stands — but a per-keystroke claim quoting
2.1 us would have been wrong by an order of magnitude. A benchmark in a tight
loop cannot tell you what a keystroke costs.

Which is also why the text colour lives in `Paint` and not in the run. A theme
switch recolours every label in the window. If colour were part of the shaped
run, recolouring would mean re-shaping, and the table above says what that
costs.

### One destination pixel, one atlas texel

A glyph quad is snapped to the pixel grid by the scene builder, and its
coverage is read with `texelFetch` — integer addressing, no filtering, on the
GPU and in the software reference alike. Both sides compute the same integer
offset from the quad's origin, so they agree on coverage *exactly*; what they
still round independently is the eight-bit blend into the framebuffer, worth
one unit. So `zig build gpu-demo` reports text separately from everything else:

```
of which 40760 pixels are covered by a glyph:
  largest channel difference   1
  glyph pixels differing by > 1 0
```

A glyph pixel differing by more than one would mean the two sides are
addressing different texels, which is a bug and not a rounding difference. A
test in `zig build test-gpu` makes the bound exact where it can be: an opaque
glyph over a known background must come back **bit-identical**, and it is drawn
from a 4×4 atlas with coverage only on the diagonal — because a uniform atlas
would pass with the coordinates transposed, off by one, or ignored.

The atlas itself is shelf-packed, single channel, and has **no gutter between
glyphs**. A gutter exists to stop a filtered sampler reading a neighbour's
texels; nothing here filters, so there is nothing for it to prevent. Exact
texel addressing pays for itself twice: crisp text, and a denser atlas.

Running out of atlas used to be `error.AtlasFull`, on the grounds that
growing would move every glyph and so need a re-shape pass over the whole
tree. That was true of an atlas addressed in fractions of its size, not of
this one. Now it grows, and nothing moves: see "An atlas that grows".

### A font's line height is not its ascent plus its descent

Noto Sans at 15 pixels reports ascent 17, descent 5, and a preferred line
spacing of **20** — two pixels *less* than the extent it claims for its own
glyphs. They answer different questions: ascent and descent are maxima over
every glyph in the font, including accents almost no line contains, while line
height is what the designer wants lines set at.

So a single label's box is ascent plus descent, the bound that cannot clip ink,
which matters most for exactly the text this project has to set correctly. A
wrapped paragraph stacks its lines at `line_height` and then gives the last one
a full ascent and descent, because the bottom of the box still has to clear the
deepest descender on it and `line_height` does not promise that.

### Line breaking, and the part of it that is not UAX #14

`src/linebreak.zig` answers where a line may break, and it is **not** the
Unicode line breaking algorithm: that is a pair table over forty-odd classes
plus a dozen tailorings, and most of it exists for cases this toolkit does not
meet yet. What is here is the subset that is *correct* for the text this
project has to set — after a run of spaces, between two ideographs, after a
hyphen, and at a newline — and the subset that is *not wrong* where it
declines: no break before a closing bracket or a trailing comma, none after an
opening one. Where no opportunity exists the line overflows, which is visible,
rather than breaking somewhere a reader would notice.

Vietnamese is the case worth saying out loud: its syllables are
space-separated, so space breaking **is** correct Vietnamese line breaking.
Thai and Khmer are not, and need a dictionary; their text will overflow rather
than break mid-word, and that is stated rather than discovered.

`src/text_layout.zig` turns a shaped run into lines. **The paragraph is shaped
once and then sliced, not shaped per line.** The shaper already gave every
glyph a pen position and a cluster, so the width of any prefix is a lookup and
a line is a range of clusters. Re-shaping after choosing the breaks costs a
pass per line and buys something only where a letter's form depends on a
neighbour across the break — which is true for Arabic and not for Latin or
Vietnamese. Which is which is better said than paid for.

The result is still **one `TextRun`**, with each line's offset folded into its
glyphs' `dy`. Nothing downstream changed: the scene builder emits the same
quads, the renderer uploads the same instances, and the GPU still agrees with
the software reference to within one unit of 255. The element's box grows
because `TextRun.height` counts the lines.

![a popover whose body is one paragraph broken into two lines](docs/demo.png)

The demo's popover used to be two labels with the break typed in by hand, which
is what a toolkit with no line breaking makes you do. It is one paragraph now,
and one accessible node instead of two fragments — a screen reader should hear
a sentence, not a typesetting decision.

**A bug the picture found, and a class of bug the fix closes.** The first
render put the button on top of the paragraph's second line. `Tree.setText`
rebuilt the run field by field, so the two fields a wrapped paragraph carries —
`lines` and `line_height` — were silently dropped, and a two-line paragraph was
given a one-line box. It copies the struct and replaces only the glyph slice
now, which makes adding a field to `TextRun` safe by default rather than safe
if someone remembers. A layout test pins it.

### The caret, and the three units four protocols count in

A shaped run now carries, per glyph, the **byte offset it came from** and the
**pen position before it**. The first version of this file carried neither,
and that was a bug rather than a missing feature: shaping is not a one-to-one
map — a ligature is one glyph for several bytes, a decomposed `ế` is two glyphs
for one character — so the shaper is the only thing that knows which bytes
produced which glyph, and throwing the answer away means it cannot be recovered
afterwards. The same version dropped glyphs with no ink from the run, which
left a hole in the cluster sequence exactly where a caret has to be able to
sit: after a space.

The pen position is separate from the bitmap position for a reason that is
visible the moment you draw it. `dx` is the left edge of the *ink*, which sits
wherever the outline does and is often to the left of the pen; a caret drawn
there lands inside the letter.

From those two numbers the run answers the three questions a text field asks:

```zig
run.caretX(byte)                 // where a caret before this byte goes
run.byteAt(x, text.len)          // what a click at x selects
run.rangeRect(start, end)        // the selection highlight, or the caret
```

`docs/text-and-accessibility.md` §7 is why: `set_cursor_rectangle` on Wayland,
`GetTextExt` in TSF and `get_BoundingRectangle` in UIA are the same question
three times, and all four spikes answer it with a fixed rectangle — which is
why their candidate windows appear in the wrong part of the screen. These are
the functions that answer it properly.

They work in **mixed-direction text too**, and the rule that makes them is
worth stating: in a right-to-left stretch the caret goes on the *other side*
of the glyph. The caret before the first character of `אבג` is to the **right**
of `א`, because that is where the text starts. A shaped run carries the
direction stretches it was built from — `TextRun.spans`, empty for the text
almost every element holds, which is taken to mean one left-to-right stretch —
and the arithmetic reads them:

| in `abc אבג def`, the caret before byte | x |
| --- | --- |
| 3, the space before the Hebrew | 25 |
| 4, the first Hebrew letter | **54** |
| 6 | 44 |
| 8 | 35 |
| 10, past the last Hebrew letter | 29, then 54 as the Latin starts |

The clusters in such a run **descend** along the glyph array, so finding "the
glyph whose cluster is the smallest at or after `b`" means scanning backwards.
Scanning forwards finds the leftmost glyph instead and puts the caret at the
far end of the word, which is what the first version did and what the table
above was written down to catch.

A click rounds the other way too: the left half of a letter means "after it"
in right-to-left text, because the next letter is to its left.

**A selection is a list of rectangles, not one.** The bytes between two
offsets are one run of text and are not one run on the screen: a selection
from the middle of an English word to the middle of a Hebrew one covers two
pieces, and what lies *between* them on screen is the rest of the Hebrew word,
which is not selected. `rangeRects` returns one rectangle per direction
stretch per line, in reading order; `rangeRect` is the box around them, which
is the right answer to a different question — `firstRectForCharacterRange:`
and its two cousins each want one rectangle to put a candidate window beside.
Draw the first; send the second. Drawing the second says the next keystroke
will delete letters it will not touch.

![a selection that stops inside a Hebrew word, in two pieces](docs/demo.png)

The demo's first field selects from `tiếng` to the middle of `אבג`: two
highlights with the two unselected letters showing between them, and the
caret on the left-hand side of the letter it is before.

It returns **how many rectangles there are**, which can be more than the
caller had room for, and writes the ones that fit. A highlight quietly
missing a piece is worse than one that is not drawn at all, because it says
the text under it will survive.

One thing is still a convention rather than an answer: a byte at a boundary
has **two** valid caret positions, the end of one stretch and the start of the
next. `caretX` takes the stretch that contains the offset, which keeps a caret
moving forward as the offset grows and is one convention of several.

`src/offsets.zig` is the other half, and it is §1 of the spec made executable:

```
zwp_text_input_v3   UTF-8 bytes
AT-SPI              codepoints
Windows BSTR (UIA)  UTF-16 code units
TSF "ACP"           UTF-16 code units
```

`tiếng việt 🇻🇳` is **23 bytes, 13 codepoints, 15 UTF-16 code units**, and that
string is in the tests because it is the shortest one that separates all three.
ASCII collapses them to one number, Vietnamese separates bytes from codepoints,
and only a non-BMP character separates codepoints from UTF-16 units — so a
toolkit tested in English passes everything it has and then edits the wrong
characters on one platform. Windows is internally consistent; **Linux is not**,
because `text-input-v3` counts bytes while AT-SPI counts codepoints.

Writing those four functions took two tries, and the tests are why that is
knowable. `utf16ToByte` stopped once the running count had *passed* the
requested offset, which steps over the character an offset inside a surrogate
pair belongs to and answers with the byte after it. `alignToChar` asked whether
the *previous* byte was a continuation, which is a different question and true
at a boundary that follows a multi-byte character. Both are the kind of bug
that does not crash: it silently reads or edits the wrong characters, on one
platform, in one language.

The demo draws a selection and a caret from those functions, and the first
render of it was wrong in a way worth keeping here. The highlight has to be a
preceding sibling of the label — the scene builder paints a box, then its
glyphs, then its children, so there is no way to put a rectangle behind an
element's *own* text — and back when an overlay was a stack of four layout
elements, the anchor holding it was given zero height. Under
`align_items: .center` a zero-height element is centred as a point, so its
children hung down from the middle of the row instead of sitting behind the
text. That the demo is a picture is the only reason it was noticed. The whole
stack is one out-of-flow element now; see "Out of flow".

### The document, and the trap in designing it Wayland-first

`src/document.zig` is §2 and §6 of the spec made executable: a byte buffer, a
selection, a provisional composition range, and a `canEditNow()` guard. It
links nothing and needs no window.

The shape is **Windows-first on purpose**, and the spec is blunt about why.
The same three keystrokes, `a` `w` `s` producing `ă`, arrive two ways:

```
Wayland:  preedit is a SEPARATE STRING. It never enters the document.
Windows:  the processor WRITES INTO THE DOCUMENT and marks it provisional.
```

The Windows shape can represent Wayland — leave the range unused — and the
Wayland shape cannot represent Windows at all. Spike B designed Wayland-first
and produced a model spike E could not use. So the document carries the
provisional range, the preedit sits beside it, and one function returns what
both paths need:

```zig
const shown = try doc.displayText(&scratch);
// shown.text      the string to lay out
// shown.composing the byte range that is provisional, or null
```

On Windows that is the document unchanged with the range it was given; on
Wayland the preedit is spliced in at the caret and the range says where it
landed. Nothing downstream learns which protocol it is talking to. Both spikes'
logged event sequences are transcribed into tests, and they are the test this
file exists to pass.

An edit reports its extent in **all three units at once**, computed where both
the old text and the new one exist:

```zig
pub const Edit = struct { bytes: Extent, chars: Extent, utf16: Extent };
```

That is not belt and braces. `old_end` can only be converted against the text
as it was, so a caller that kept bytes and converted later would convert it
against the wrong string — a bug that does not crash and surfaces as a screen
reader reading the wrong span. TSF's `(acpStart, acpOldEnd, acpNewEnd)` is
`utf16`; AT-SPI's `(start, length)` is `chars`.

The edits refuse what §6 says they must: the application cannot edit while a
processor holds a lock or a composition is active, and a processor cannot write
under a read-only lock. The lock *queue* — a request arriving while a lock is
held has to be deferred, and the drain has to be a loop because a request can
be queued from inside a deferred grant — belongs to the TSF adapter, which is
the only thing with a `RequestLock` to answer.

Two things are in bytes and aligned anyway rather than trusted:
`delete_surrounding_text`'s counts, because a compositor is another process and
a count that splits a character leaves the buffer holding invalid UTF-8; and
backspace, which deletes a character rather than a byte for the same reason.

![a Telex composition in progress: tiếng Vi committed, ệt provisional and underlined](docs/demo-composition.png)

The second field in the demo is that document, with a Telex composition caught
mid-word: `tiếng Vi` committed, `ệt` provisional and underlined, the caret after
it. All four spikes could compose text and none could draw it; this was the
first picture of it. The image is a 3× nearest-neighbour crop written by
`zig build demo` from the same framebuffer as the screenshot above, because a
one-pixel underline in a 900×560 image is a claim nobody can check.

That row is a still life: the document is built by hand and nothing drives it.
The third field is the same thing with `zwp_text_input_v3` attached, and it is
further down.

### Text on Metal

The Metal backend has the glyph atlas now: an `R8Unorm` texture, `setAtlas`,
and the textured branch transcribed into `quad.metal` against
`texture2d<float>::read`, Metal's `texelFetch`. `gpu-demo` therefore draws the
same interface on both backends, and on an Apple M1 Pro:

```
610 quads, 36600 bytes uploaded with no repacking
569 of those quads are glyphs, from a 512x512 atlas

GPU vs software reference, 504000 pixels:
  largest channel difference   1
of which 36389 pixels are covered by a glyph:
  largest channel difference   1
  glyph pixels differing by > 1 0
```

`test-gpu` carries the same bit-exactness test as Vulkan's — a diagonal atlas,
so transposed or off-by-one texel addressing cannot pass — and it passes.

Getting the text stack to build on a Mac at all found a fault in `build.zig`.
It asks `pkg-config` where FreeType and HarfBuzz keep their headers, but
`runAllowFail` does not search `PATH` for the program it runs, so the question
had never once been asked: the Linux fallback paths answered it everywhere,
correctly on Debian by coincidence. The program is now resolved first.

### Text on a Retina display

**A glyph cannot be scaled**: its atlas rectangle is a fixed number of texels
and one destination pixel reads one texel, so doubling the destination would
leave half the glyph outside its own range — and a bitmap stretched to cover
it would be blurry anyway. So a 2× display gets a font shaped at the device
size: a 13-point label is a 26-pixel font, hinted and rasterised at 26 pixels,
not a 13-pixel one drawn twice as large.

`text.Library.openScaled(gpa, family, 13, 2)` opens exactly that, and its runs
come back in **layout units**: every offset, size and advance is divided by
the scale, while the texel coordinates stay in the atlas's own pixels. Layout
therefore sees the same 13-point label on any display, and only the bitmaps
differ. That was the intent. It was not quite what happened: see "The same
layout at every scale" below.

The other half is the grid. The scene builder snaps a glyph to whole pixels
so that pixel and texel line up, and on a 2× display a whole pixel is half a
point, so `Scene.setPixelScale(2)` makes it snap to halves. Nothing else
changes: the Metal vertex shader already scaled every quad to device pixels,
and a glyph quad that is `texels / 2` points wide on a half-point boundary
scales to whole pixels at its texel size. `Quad.scaled` checks exactly that
and asserts on anything else, so the reference cannot quietly draw a glyph
the GPU would discard.

The macOS window now has text, against the reference drawn at the same scale:

```
presented frame vs software reference, 1800x1120 pixels at scale 2, 569 glyphs:
  largest channel difference   1
  pixels differing by > 1      0
```

Snapping to the device grid instead of the layout grid costs nothing that can
be measured: a full rebuild of the bench's 7 344-glyph scene is 38.5 µs before
and after.

### The same layout at every scale

"Layout sees the same 13-point label on any display" was true only at
whole-number scales, and not exactly even there. Opening the font at
`size * scale` pixels and dividing by the scale is not the same as opening it
at `size`:

- At 1.5 the face was `round(19.5)` = 20 pixels, so a line of text came out
  2.6% wider than at 1.
- FreeType rounds a size's ascent, descent and line height to its own whole
  pixels. At 2, the ascent came out 13.5 units instead of 14.
- `line_height` was kept in device pixels and handed to the line breaker as
  units, so wrapped text was **double-spaced at 2**. Retina captures showed
  it: the popover's paragraphs had a blank line between lines, the field's two
  lines sat a line apart, and the taller popover pushed "Tôi đồng ý" out of
  sight.

Measured on one 13-pixel `sans` and one line of text:

| scale | face | width | ascent | descent | line height used |
|---|---|---|---|---|---|
| 1 | 13 px | 351.77 | 14 | 3 | 16 |
| 1.25 | 16 px | 346.35 | 13.6 | 3.2 | 19 |
| 1.5 | 20 px | 360.83 | 14 | 3.33 | 24 |
| 1.75 | 23 px | 355.63 | 13.71 | 2.86 | 28 |
| 2 | 26 px | 351.73 | 13.5 | 3 | 32 |

A font now has two faces of the same file whenever the scale changes the
size:

- One at `size` pixels, exactly what scale 1 uses. HarfBuzz shapes with it,
  and the ascent, descent and line height are read from it. All of these are
  layout units.
- One at `round(size * scale)` pixels, which only rasterises.

Each glyph is placed on the device grid at the layout pen times the scale,
rounded, plus FreeType's whole-pixel bearing. The result is divided back into
units, so the scene builder's snapping finds it already on the grid. A
fallback font is opened the same way, at the same size and scale.
Fontconfig is asked for it at the layout size, so which font fills in no
longer depends on the display either.

At 2 the bitmaps are the 26-pixel font's, byte for byte, as before. They are
placed where the 13-pixel font lays them out, which is within a device pixel
of where the 26-pixel pen put them: hb-ft's advances are unhinted, so the two
pens differ only in 26.6 rounding. The baseline is the 13-pixel font's ascent
doubled (28 px), where the 26-pixel font rounds its own ascent to 27.

Checked three ways:

- `zig build test-text` shapes a line at 1.25, 1.5, 1.75 and 2. It requires
  the width, ascent, descent, line height and every glyph's pen to be equal
  to scale 1's, and every quad to be a whole number of texels.
- `zig build demo` builds the whole interface from scratch at each scale and
  compares every element's bounds with scale 1's: 205 elements, none placed
  differently, on the Mac and on Linux. Against the old `text.zig` the same
  check finds 176 to 178 of the 205 out of place at each scale.
- `--scroll --virtual` under sway finds the end of the list at 423 units at
  all five scales, where it was 423, 423.4, 429, 433 and 436.

Scale 1 does not change at all. On both machines, every image `zig build
demo` and `zig build gpu-demo` write is byte-identical before and after. The
Retina capture (`docs/demo-window-macos.png`) now has the same layout as
`docs/demo.png`, and still differs from the reference by 1.

### Glyphs at their true size, at fractional scales

After the change above, layout at 1.5 spaced glyphs as a 19.5-pixel font,
but the bitmaps were still those of a 20-pixel one. Asking FreeType for
19.5 pixels did not help by itself. Both fonts in use here set bit 3 of
their `head` table ("whole sizes only"): Verdana, which fontconfig gives
for `sans` on the Mac, and DejaVu Sans on Linux. Measured on a capital M:

- **Full hinting** (what was used): 19.5 and 20 give byte-identical bitmaps,
  and 16.25 gives the same as 16. The TrueType hinter runs at whole sizes.
- **No hinting, or light hinting** (`FT_LOAD_TARGET_LIGHT`, which snaps only
  vertical positions): the outline really is 19.5 pixels. The flag does not
  stop that.

So a fractional scale now rasterises at the exact size (`FT_Set_Char_Size`
in 26.6) with light hinting. Whole scales kept full hinting at whole sizes
(until "Hinting as the desktop asks", below), and their images were
byte-identical: `demo`, `gpu-demo`, the Weston
capture at 2 and the Retina capture on the Mac.

The yardstick is an unhinted outline at exactly `13 x scale` pixels, placed
at the same pens. One line of text is drawn each way, and the share of its
ink that lands in different device columns is measured at 1.5:

| Bitmaps at 1.5 | Verdana | DejaVu Sans | ink vs. yardstick | right edges, net, 62 glyphs |
|---|---|---|---|---|
| full hinting at 20 px (before) | 16.4% | 17.7% | +10%, +12% | +8 px, +5 px |
| light hinting at 20 px | 11.1% | 11.5% | +4%, +3% | +8 px, +5 px |
| light hinting at 19.5 px (now) | 1.5% | 1.4% | +1%, +1% | -1 px, +1 px |

The middle row is there to separate the two causes. The size accounts for
most of the difference, and for all of the glyphs that overran their
advance. The yardstick is unhinted, so it favours light hinting over full
hinting in a way that is partly built in. The size difference is not.

`zig build test-text` runs the same measurement through `openScaled` and
`shape`, reading the bitmaps back from the atlas, at 1.25, 1.5 and 1.75.
It requires less than 5% of the ink out of place; now it is 2.8%, 1.5% and
2.8% with Verdana, and 2.2%, 1.4% and 2.8% with DejaVu. With the old
rasterising the test fails at 1.25 with 11.5% out of place. There the old
size was 16 pixels, rounded *down*, so the glyphs were smaller than their
places rather than larger. Seen at twice the size, a 1.5 capture under sway
looks no different either way. This is a difference that can be measured,
not one that is obvious on screen.

### Hinting as the desktop asks

FreeType's default is full TrueType hinting, and that is what every glyph
got, while GTK and Qt draw what fontconfig says. fontconfig answers for the
font it matched, after the distribution's `conf.d`, the user's own
configuration and rules about particular fonts at particular sizes have been
applied. On both machines here it says the same thing:

| | Mac (Homebrew fontconfig, Verdana) | Linux (Ubuntu, DejaVu Sans) |
|---|---|---|
| `hinting` | true | true |
| `hintstyle` | 1, slight | 1, slight (`10-hinting-slight.conf`) |
| `antialias` | true | true |
| `autohint` | false | false |
| `rgba` | 5, none | 1, RGB |

`text.Rendering.of` reads these from the matched pattern, and the fallbacks
read their own. `Rendering.loadFlags` maps them as cairo does:

- `none`, or `hinting` false, gives `NO_HINTING`;
- `slight` gives `TARGET_LIGHT`;
- `medium` and `full` give `TARGET_NORMAL`;
- `antialias` false gives `TARGET_MONO`, and the 1-bit bitmap is spread to
  0 or 255 in the atlas;
- `autohint` gives `FORCE_AUTOHINT`, and `embeddedbitmap` false gives
  `NO_BITMAP`.

There is one exception. At a fractional scale, `medium` and `full` are drawn
with light hinting, because full hinting cannot draw a fractional size (see
"Glyphs at their true size, at fractional scales"). The pattern is asked at
the layout size in pixels, so rules written against size apply the same way
at every scale. DejaVu has one: `20-unhint-small-dejavu-sans.conf` turns
hinting off below 7.5 pixels.

Both machines therefore draw with light hinting at every scale now, where
before it was full hinting at whole scales and light at fractional ones. At
scale 1 under Weston, 13 366 pixels change (2.65% of the window, all of them
text). In the Retina capture, 68 003 change (3.37%). Seen at three times
the size, the difference is hard to make out. Nothing else moves: every
check against the software reference is still within 1 (2 at 1.5), sway's
copy of the output still matches to the pixel, and `--focus` passes 29 of 29.

To show that this follows the configuration and is not a coincidence, the
Linux text tests were run with a `FONTCONFIG_FILE` that includes the system's
configuration and then sets `hintfull` and turns antialiasing off. The fonts
then load with `TARGET_MONO`, and the glyphs are all-or-nothing. That run
also found a bug. FreeType renders a space in mono as one empty pixel, not
as nothing, so the space claimed ink and a quad was drawn for it. A bitmap
with no coverage in it is now no ink, whatever its size, and the mono test
checks that a space has none. Under that configuration, the only test that
fails beyond the usual fallback one is the fractional-scale ink measurement,
which a 1-bit bitmap cannot meet.

### Subpixel text, as an LCD screen asks for it

fontconfig says `rgba` 1 on the Linux machine: an RGB screen. GTK draws
subpixel text there, and each glyph is three coverages a pixel, one per
colour channel. The Mac says 5 (none), like Apple's own text since 10.14.

**The atlas is still one channel.** FreeType renders an LCD glyph three
texels a pixel, red, green and blue coverage side by side, and that is
stored as it comes, a rectangle three times as wide. `Glyph.subpixel` and
`Quad.Flags.subpixel` say so, and `Quad.texelsWide` is the width in pixels.
The shaders and `drawGlyph` read three texels a pixel. A BGR screen gets its
triples swapped when they are copied in. A vertical order is drawn grey.

**Every quad now blends dual-source.** A pixel of subpixel text has a
different coverage in each channel, so the destination has to be multiplied
by a different alpha in each, and one alpha cannot express that. The
fragment shader's second output is the per-channel alpha, and the blend is
`ONE, ONE_MINUS_SRC1_COLOR` (alpha: `ONE_MINUS_SRC1_ALPHA`). For everything
else its three channels are equal, which is the old premultiplied "over"
exactly. Vulkan needs the `dualSrcBlend` feature: lavapipe has it, so does
every desktop driver, and a device without it is refused when it is opened.
On Metal it is `[[color(0), index(1)]]`. The reference blends each channel
by its own coverage and the destination's alpha by the largest.

How it was checked:

- **Nothing else changed.** With fontconfig told `rgba` none, every image
  `demo` and `gpu-demo` write, and the Weston captures at 1 and 2, are byte
  for byte what HEAD draws on Vulkan. On Metal the Retina capture is too.
- **Both GPUs agree with the reference, channel by channel.** `test-gpu`
  has a new test on each backend: a 12x4 atlas whose first row is red
  only, green only, blue only and all three, at full coverage. GPU and
  reference must agree exactly there, and within one where coverage is
  partial. Red coverage must colour the red channel alone. Back on a single
  alpha, Metal fails it: green came out 0 where the reference keeps the
  background's 48.
- **The fringes point the right way.** On an RGB screen red is the left
  third of a pixel, so the left edge of a stem should lean blue and the
  right edge orange. Across an `H` in the demo the pixels are
  (91, 130, 162) and then (141, 114, 85). `test-text` checks the same on an
  `l`, and that BGR is RGB with its triples swapped. Swapping the wrong order
  fails it.
- `zig build test` blends a subpixel quad in the reference with no GPU and
  no font.

`gpu-demo` needed one correction. It said that a glyph pixel differing by
more than one meant the two sides read different texels. With subpixel text
on, five pixels differed by two. Four were under two overlapping glyphs, which
LCD filtering makes more common because it widens each glyph by a pixel. The
fifth was a glyph over the composition underline, which is half a pixel
tall. Each of those is two fractional blends, and each blend may round by
one on either side. `gpu-demo` now counts the fractional blends at every
pixel and fails when a glyph pixel differs by more than that count. It
reports 0 such pixels on both machines. Reading the reference one texel to
the right makes it 32 745, and the run fails with `GlyphTexelsDiffer`.

Everything else under subpixel text on Linux behaves as before. `--focus` and
the wheel script pass, sway's copy of the output matches the presented frame
to the pixel at 1, 1.5 and 2, and the captures differ from the reference by
at most 2, in pixels like the five above.

### Glyphs between pixels

A glyph's quad sits on a whole pixel, so that one pixel reads one texel and
the GPU and the reference agree texel for texel. Its pen does not: it was
rounded to the nearest pixel, so each glyph landed up to half a pixel from
where its advance put it, and the gaps between letters varied by up to a
pixel.

Now a pixel has four horizontal positions. The pen's position on the device
is rounded to a quarter of a pixel and split into a whole pixel, where the
quad goes, and a step from 0 to 3. For a step above 0, the glyph is loaded
without rendering, its outline is moved right by `step / 4` of a pixel
(`FT_Outline_Translate`), and then it is rendered. The cache key is the glyph
and the step, so a glyph can take up to four places in the atlas. The demo's
atlas goes from 4.5% to 7.7% full. Quads and texel addressing are unchanged,
so the GPU and the reference still agree as before.

`Rendering.xSteps` turns it on only where it means something:

- with slight hinting or none, where the outline is hinted only vertically
  or not at all;
- with full hinting at a fractional scale, which is drawn with light hinting
  anyway.

Full hinting at a whole scale fits stems to the pixel grid, and moving the
outline would undo that. Mono has no fraction of a pixel to show, and an
embedded bitmap cannot be moved. Those keep whole pixels.

**Measured as the eye would see it.** The yardstick is each glyph's ink
centre on the device, against the same glyph drawn with its outline moved by
the pen's exact fraction, to FreeType's 64th of a pixel. It is not "the
glyph at a whole pixel plus the fraction". On a grid of pixels a thin stem's
ink does not move in step with its outline: an `l`'s 1.2-pixel stem moved a
quarter pixel moves its ink by 0.21 of one. The first version of the test
measured that as error. It is not error; it is how any position looks on a
pixel grid. Over one line of 13-pixel text:

| | Verdana (Mac) | DejaVu Sans (Linux) |
|---|---|---|
| whole pixels, mean / worst | 0.24-0.26 / 0.48-0.53 px | 0.22-0.27 / 0.47-0.57 px |
| quarter pixels, mean / worst | 0.06-0.07 / 0.14-0.15 px | 0.05-0.07 / 0.14-0.21 px |

These are ranges over scales 1, 1.5 and 2. The means are about a sixteenth
against a quarter, which is what positions an eighth off at most and half a
pixel off at most give. The worst is not an eighth, for the reason above.
`test-text` measures the bitmap each glyph in the run actually points at,
and requires a mean under 0.08 px, a whole-pixel mean over 0.18 (so the
measure can tell the two apart), and a worst under half of what whole pixels
give. Working out the step but drawing step 0 gives a mean of 0.378 px, and
the test fails.

`demo` and `gpu-demo` images change by about 4% of their pixels, all of them
text. Layout does not change at all: the 205-element check passes at every
scale.

#### One thing did not pass as before

The paragraph above used to end "everything else passes as before", and that
was wrong: `test-text` went from 35 of 35 to **35 of 36**. The step broke a
test written two commits earlier, `a font opened for a 2x display draws the
26-pixel bitmaps where the 13-pixel font lays them out`, which asserted that
a font opened at 13 pixels for a 2x display and a font opened at 26 pixels
fill their atlases **byte for byte alike**.

They no longer do, and they should not. A glyph's bitmap now depends on where
its pen falls between pixels. These two pens round to the same whole pixel —
the test checks that, and it still holds — but their fractions differ,
because hb-ft's advances are unhinted and a 13-pixel advance doubled is not a
26-pixel advance. So the two fonts can pick different quarter-steps. Measured
glyph by glyph over `tiếng Việt`, nine of ten bitmaps are identical and the
`ệ` is one device pixel wider:

```
  dev texels=42x23 | scaled texels=45x23 | nominal texels=24x14
```

The old assertion said no glyph ever lands between pixels, which is exactly
what stopped being true. What it was *for* survives and is asserted more
directly now: the same bitmap height exactly, the same width to within one
device pixel, a box bigger than the 13-pixel font's for every glyph with ink
— that is the one that catches a font reusing the layout size's bitmaps —
and the texels compared rect by rect rather than atlas by atlas, so that one
glyph a pixel wider does not report nine false differences for one real one.
A count guards the comparison itself, because a loop that skipped every glyph
would pass while proving nothing. All four of those fail when broken on
purpose.

Not a defect of the step, and the step is unchanged. It is a claim that
needed rewriting, found by running the suite rather than by reading it.

### An atlas that grows

Subpixel text and quarter-pixel steps made glyphs cost more atlas space. An
LCD glyph is three texels a pixel, and each glyph can be drawn at four steps.
On Linux the demo filled 27.4% of its 512x512 atlas at scale 1, against
7.8% for the same text in grey. A full atlas used to mean `AtlasFull` and
text that stopped updating.

**It grows now, and no glyph moves.** A glyph is addressed in texels, not in
fractions of the atlas, so a run shaped before the atlas grew, and copied
into the tree, still points at its own coverage afterwards. Nothing is
re-shaped and nothing is repacked:

- Rows are added below first, by doubling the height. The buffer gets longer
  with the same stride, and every shelf keeps its width.
- At the largest height (`max_side`, 8192), a **new column** is added on the
  right, twice the width or wide enough for the glyph, and shelves start
  again at its top.
- A glyph wider than the column gets a column of its own.

The GPU learns of the change from `generation`, like any other change, and
both renderers already make a texture of the new size. Only at 8192 on both
sides is the atlas full.

Columns were the second attempt. The first doubled whichever side was
shorter, to keep the atlas square, and carried on along the current shelf
when it widened. That left the right of every shelf above empty: the demo,
started at 64 texels, ended 14% full at 512x1024. With columns it ends 57%
full at 64x2048, as full as it was before growing.

The demos take `--atlas N` to start the atlas at N texels a side.

- **Linux, under sway.** `--atlas 64 --type --capture` grows it five times
  at 1 and seven times at 1.5, including while `--type` types, with five
  or six re-uploads mid-run. The presented frame still matches the reference
  within 2, and sway's copy of the output matches it to the pixel.
- **Mac.** The Retina window grows it five times, to 64x2048, and matches
  the reference within 1.

`test-text` adds four atlas tests: rows added below with every texel kept, a
column for a glyph wider than the atlas with every row copied across, a new
column at full height, and full only at the largest side. It also has one
with a real font: "Hello" is shaped into a 32x32 atlas and kept, a
paragraph is shaped after it and the atlas grows several times, and the
five glyphs are then compared texel for texel with the same word drawn into
an atlas that never grew. Copying rows with the new stride fails the column
test, and never growing fails all five.

One thing found along the way, not caused by this. The wheel script's
"sideways over the list, which has nothing to the side" had been failing
since the list began scrolling on both axes (`02b4eff`, `074d263`): 7 of 12
steps were wrong at HEAD, all after that step, because the list was 30 units
along. The step now expects 30 across, and a step back brings it to 0.
Thirteen steps pass at all five scales.

### Font fallback, and what a missing glyph looked like before it

A font matched for `sans` has Latin and Vietnamese and not much else. Asked to
shape `日本語`, Noto Sans returned three copies of glyph zero — the font's
`.notdef` box — and nothing anywhere said so. Checked rather than assumed:

```
"tiếng": 5 glyphs, 0 notdef      "🇻🇳": 2 glyphs, 2 notdef
"日本語": 3 glyphs, 3 notdef      "→":  1 glyphs, 1 notdef
"אב":    2 glyphs, 2 notdef
```

So a run of `.notdef` is now shaped again by a font that has those characters.
Fontconfig is asked, because it is the only thing that knows what is installed
and in what order this user wants it tried — the same mechanism that put Noto
Sans in front of the original request. Its answer is then **verified** with
`FT_Get_Char_Index` rather than trusted: matching never fails on a system with
any font at all, so a character nothing covers comes back as some font that
does not have it either. When that happens the character is counted in
`Font.missing` instead of quietly drawing a box.

On macOS, matching found a font that does have every character: Apple's
`LastResort.otf`, whose glyphs are pictures of "no glyph here", one for each
Unicode block. Taken as a fallback, it drew a box anyway and counted nothing
as missing, and "a character no font has is counted, not hidden" failed on
every Mac. It is not taken as a fallback now, so the character is missing
there too.

Three things the implementation has to get right, each of which is a test:

- **The clusters stay absolute.** The fallback is handed the whole string with
  an offset, not the substring, so HarfBuzz reports byte offsets into the
  original and a caret can still be placed by byte across the join.
- **The baseline stays the first font's.** A fallback's glyphs are placed
  against the outer font's ascent, so a mixed line sits on one baseline; if
  the fallback is taller, the finished run is pushed down once rather than
  shaped twice to find the maximum first.
- **The caches stay separate.** A glyph cache is keyed by glyph id, and the
  same id means a different glyph in another face, so a fallback is simply
  another `Font` with its own cache. Sharing one would draw the wrong letters.

![a title bar reading 日本語 한국어 Ελληνικά and an arrow](docs/demo.png)

Those four scripts are in the demo's title bar because a wrong one would be
obvious there. `zig build demo` reports what it took: **one** fallback face,
`NotoSansCJK-Regular.ttc`, which carries Greek and arrows as well as CJK, and
zero characters left without a glyph.

### Bidirectional text

HarfBuzz does not do bidi. Handed a buffer it shapes it in one direction, so
`"אבג abc דהו"` — a Hebrew line with an English word in it — came out with
`abc` reversed to `cba`. Measured first, by printing the clusters:

```
"abc אבג def":  c0@0 c1@8 c2@18 c3@25 c8@29 c6@35 c4@44 c10@54 …   correct
"אבג abc דהו":  … c9@31 c8@38 c7@47 …                              c, b, a
```

The same print found a worse one. **Font fallback, committed two days before,
was duplicating text.** In a right-to-left run HarfBuzz emits glyphs in visual
order, so the clusters *descend* along the array — and the code that worked
out which bytes a `.notdef` run covered took the first and last clusters as
start and end. For the last run in the line it took the end of the string as
the end of the run and shaped thirteen bytes a second time: eleven characters
came out as seventeen glyphs. Not a missing glyph, a duplicated line, and
invisible in any left-to-right test.

`src/bidi.zig` is UAX #9 — enough of it to set a line of text. It resolves the
paragraph's embedding levels and returns the runs in visual order; `shape`
then uses one HarfBuzz buffer per run, with the direction **set** rather than
guessed, and `hb_buffer_guess_segment_properties` left to infer script and
language, which it was always right about.

Three things are left out, each stated rather than discovered. The **explicit
formatting codes** (`LRE`, `RLE`, the isolates): rules X1–X8 are a third of
the algorithm and exist for documents that embed direction by hand, which a
label and a text field do not. **N0, paired brackets**: without it a bracket
between two runs takes the surrounding direction instead of matching its
partner. And **mirroring the glyphs** — `(` drawn as `)` in a right-to-left
run — which is the font's business through `rtlm`.

The character table is a subset too, and the subset is the point: Latin,
Greek, Cyrillic, Vietnamese and CJK as left-to-right, Hebrew and Arabic as
right-to-left, both kinds of digits, the combining marks, and ASCII
punctuation as neutral. That is every script this toolkit can draw; anything
else defaults to left-to-right, which is what the standard does for unassigned
codepoints anyway.

![a title bar whose last line reads והד zig גבא](docs/demo.png)

The demo's title bar ends with `אבג zig דהו`, chosen so the check does not
need a reader of Hebrew: if `zig` appears as `giz`, it is wrong.

**It costs nothing when it is not needed.** `bidi.hasRtl` is a byte scan over
UTF-8 lead bytes — conservative, so a false positive costs one pass that
produces one run and a false negative is impossible — and text without any
right-to-left character never reaches the algorithm:

| | |
| --- | --- |
| shape a 40-character Vietnamese line | **2.09 us**, unchanged |
| shape a mixed-direction line of the same length | 3.96 us |

The second is three HarfBuzz buffers, the algorithm, and two fallback faces.

**Breaking a line of it** is the other half, and it has to be done in the order
the standard gives rather than the order that is convenient: resolve the
paragraph, break it into lines, then reorder **each line**. A paragraph's
visual order is not the concatenation of its lines' visual orders, so a line
cannot be a slice of the shaped paragraph — assembling one from the glyphs
whose clusters fall before the break takes glyphs from all over it.

So `text_layout.wrap` has a second path. It measures a candidate line by
summing advances in logical order, because the x of a byte is not monotonic in
the byte and the distance between two carets is therefore not the width of the
text between them — it can come out negative. Then it clips each of the
paragraph's direction runs to the chosen line, reorders the clipped pieces by
rule **L2**, and copies each one's glyphs in at the pen the pieces before it
left. The glyphs *within* a piece keep their relative positions, so this is a
reorder and not a reshape: breaking inside a direction run does not change the
shaping of either side for the scripts this draws. A `Line` carries its own
stretches, so the caret arithmetic on a wrapped line is the same arithmetic as
on a run — one `glyph.View` over a range of the paragraph's glyph array,
written once and used by both.

It also fixed a bug nobody had reported, because the old guard was narrower
than the problem. A paragraph that is **entirely** right-to-left has one
direction run, so it was not "mixed" and took the slicing path — where the
clusters descend, no glyph's cluster is below the first break, every line came
out empty, and the leftover clause put the whole paragraph on the last one.

| | |
| --- | --- |
| break an already-shaped paragraph into lines | **11.3–11.8 us** |
| break a mixed-direction paragraph of the same length | 11.9–12.1 us |

Those two were measured together on a machine with a virtual machine using a
core, so they are high against every other number here, which was measured
idle; what the pair says is the part that is not sensitive to that. The mixed
path costs about 4% more than the plain one, not a multiple of it: the sum
over the glyphs it does per candidate break is small beside the breaking that
both of them do.

### Setting a paragraph against an edge

Everything above puts a line's glyphs in the right order; this is where the
line goes. `text_layout.Align` is `start`, `end`, `left`, `right`, `center`,
and **`start` is the default because it is the only one an application can
choose without knowing which direction the text it was handed runs in**: the
start of a right-to-left paragraph is its right-hand edge. A toolkit that made
`left` the default would be asking every caller to answer a question about
text it has never looked at.

The offsets are added into the glyphs, in a second pass over the line, rather
than carried beside them. A line's `y` was already baked in; had `x` not been,
the scene builder, the caret, the hit test and the accessibility rectangles
would each have had to add it, and one of them would have forgotten.

Three decisions worth stating:

- A line **wider than its box** starts at the box's left edge and overflows to
  the right, whatever the alignment. Centring it would push its beginning off
  the left, where nobody can read it; overflowing one way is visible.
- Aligned text is **as wide as the box it was aligned in**, not as wide as its
  widest line, because that is where its glyphs now are. Left-aligned text
  keeps the ink width it always had, so nothing that was laid out before this
  moved.
- A width of zero still means "do not wrap", and then there is no box to align
  in; the alignment is ignored rather than measured against nothing.

And it finishes rule **L1**. The trailing whitespace of a wrapped line goes at
the paragraph's *trailing* end, which for a right-to-left paragraph is its
left — in front of the line's first character, hanging off the ink instead of
indenting it. Until the line had a right edge to be set against, there was no
honest place to put it: the previous commit put it on the right and said so.
Now the caret before it is at the left end of the ink, which is where it
belongs after every character on the line, and the caret before the line's
first character is at the right end. Those two were the same x before.

![a popover whose last paragraph is set against its right edge](docs/demo.png)

The demo's popover ends with a Hebrew paragraph at `start`: it is set against
the right, it wraps, and `zig` inside it still reads `zig`.

### What text does not do yet

**Justifying a paragraph.** Alignment exists (below); justification does not.
Stretching a line to reach both edges means deciding where the slack goes —
between the words, inside them, or by stretching the glyphs themselves — and
in a script with joined letters that is a shaping decision rather than a
spacing one. It is a different piece of work, not a fifth value of the
alignment enum, which is why it is not one.

Wrapping needs a width given to it rather than discovered, and that is a
real limitation and not a simplification for the demo. The width a paragraph
may use comes from layout, and layout needs the paragraph's size; resolving
that needs a measure pass this engine does not have. A fixed-width container
has no such problem, which is why the demo's popover is given one — and the
editable field, whose width comes from its row, is handled by laying out,
wrapping to the width layout gave it, and laying out again. That is the
measure pass, written at the one call site that needs it instead of hidden
inside the engine. In the window it costs a frame of staleness on a resize and
nothing otherwise.

A selection grows its own rectangles. `rangeRects` says how many it needs,
and a field that needs more than it has makes them with `Tree.insertBefore`,
which exists because of this: paint order is child order, so a rectangle
appended after the label would paint *over* the glyphs instead of behind
them. For two commits that was a comment explaining why the pool could not
grow.

Of the eight requirements in
[docs/text-and-accessibility.md](docs/text-and-accessibility.md), §1 (unit
conversion), §2 (the provisional range), §6 (the edit guard) and §7 (cursor
geometry) now exist; §3 exists on Wayland and macOS, and §4 and §5 exist on
Linux through AT-SPI. What does not: §8, UI Automation, and the Windows half
of everything.

**One thing §7 said that turned out to be wrong.** This README claimed the
caret rectangle still needed converting to *screen* coordinates, and that this
needed the window to say where it is. Not for Wayland:
`set_cursor_rectangle` is **surface-local**, so the rectangle the element tree
already produces is the one to send. Screen coordinates are what UIA and AT-SPI
want, and that is a statement about those two protocols rather than about the
caret.

## The keyboard

Wayland hands a client an evdev scancode and a keymap, and stops there.
Everything between that and a character in a document belongs to the client:
which key the scancode is, what Shift does to it, whether it should repeat and
when. `xkbcommon` compiles the keymap; the rest is `src/platform/wayland.zig`.

So the split is the same one the rest of the toolkit uses. The window produces
**plain-data key events** and knows nothing else:

```zig
pub const KeyEvent = struct {
    key: Key = .none,          // .backspace, .left, .enter -- named keys only
    mods: Mods = .{},
    repeat: bool = false,
    text_buf: [16]u8, text_len: u8,   // what the key typed, UTF-8
    base: u21 = 0,             // which key it was, no modifiers applied
};
```

`src/keys.zig` and `src/editing.zig` are both in core, link nothing, and are
tested against a document in memory. `zig build test` covers word movement,
selection collapse, deletion of a multi-byte character and the refusals below,
on a machine with no compositor and no seat.

### `base` is separate from `text`, and that is the bug everyone writes once

They answer different questions. `text` is what the key typed; `base` is which
key it was. Pressing Ctrl with the A key produces the text `\x01` — so a field
matching Ctrl+A against the typed text matches nothing at all, and one matching
against `text == "a"` fails the moment Shift is also held. `base` is level 0 of
the current layout, so it is `a` for the A key under every modifier
combination, and it is what an accelerator compares against.

The other half of the same problem is that `\x01` is not text. xkb translates
Enter to `\r`, Tab to `\t` and Escape to `\x1b`, and a field that inserted
whatever arrived would write control bytes into the document. The window drops
control characters before the event leaves it, and `editing.apply` refuses them
again — once in the layer that has a keyboard, once in the layer that has
tests.

And the scancode offset: evdev numbers keys from 0 and xkb from 8. Getting it
wrong does not break the keyboard, it *shifts* it — the A key types `u`,
because xkb keycode 30 is evdev 22. Every key types a different letter,
consistently, which is the kind of wrong that gets blamed on the layout.
`zig build test-input` pins both halves of that, the right answer and the wrong
one, because a test asserting only "some character came out" passes with the
offset missing.

### Repeat is the client's job, and the bug is the key that never stops

The protocol sends one press and one release. A client that does nothing has a
keyboard where holding Backspace deletes one character, so the repeat is
synthesised from `repeat_info`'s rate and delay, driven from the frame loop
rather than a timer thread.

Two cancellations matter more than the timing. Only keys the keymap says repeat
are repeated, so a held Shift does not. And a repeat is cancelled on **focus
loss**, because a key released while another window has focus sends this window
no release event at all — without that cancellation it types forever. The
modifier state is cleared on focus loss for the same reason: a Shift released
elsewhere would stay held.

A frame can hold several keystrokes, so the window carries a queue rather than
a "last key pressed" field, and the queue **counts** what it had no room for.
A text field that silently loses a keystroke is the hardest class of bug to get
a believable report of; `keys dropped because the queue filled 0` in the
counters is a claim that can be falsified.

### What the editing layer refuses to do

`.up` and `.down` work now, and how they get geometry is the interesting part.
`editing.Options` carries a borrowed `text_layout.Wrapped` — **the one place
geometry enters the editing layer** — because which line a byte is on is a fact
about how the text was *set*, not about the document. With none, the vertical
movements still report themselves unhandled rather than guessing, and Home and
End still mean the document's ends. Home is the line and Ctrl+Home the
document, which is what both platforms do.

**The column is the x, and it survives a short line.** Up and down aim for the
x the caret had before the *first* of them, not the one it has now; without
that, a caret that passes through a short line drifts left and never comes
back, which is the single most noticeable thing a text field can get wrong
about arrow keys. `Options.goal_x` carries it in, `Result.goal_x` carries it
out, and every other movement reports null, which is how the caller knows to
forget it. A test walks a caret down through a two-character line and back out
onto a long one and checks it returns to the column it left. The clipboard
keys are not handled either: Ctrl+C needs `wl_data_device` and a round trip
through the compositor, which is a protocol dependency and not an editing
operation with a key attached.

Word movement is three classes — space, word, punctuation — and not UAX #29.
The one thing it gets right that the obvious version does not is that **every
codepoint above U+007F that is not a listed space is a word character**. An
ASCII `isAlphanumeric` test makes `tiếng` three words, because `ế` is not
ASCII, and Ctrl+Left then stops the caret inside a syllable. It still treats a
run of Han characters as one word, which UAX #29 does not; a real segmenter
replaces that one function.

Typing during a composition returns `error.Locked` rather than interleaving.
Spike B hit this and printed a warning about "two writers to one document";
here §6 makes it an error the caller has to answer, because the right recovery
— commit the composition, or cancel it — depends on which key it was.

### What a keystroke costs, measured in the window

The third field in the demo is a real text field: a `ui.TextField`, with the
window's key queue drained into `field.key` and one reshape per frame
(see [The first widget](#the-first-widget), below).
`zig build window` with `--type` scripts a sequence through it — multi-byte
insertion, deletion of a character whose bytes are not one, word movement
across a Vietnamese syllable, and typing over a selection — and reports what
each one cost. ReleaseFast, on an AMD Ryzen 9 9950X with RADV:

| | cost |
| --- | --- |
| one keystroke: shape, move the caret, install the run | **19 us** mean, 58-63 us worst |
| of which the shaping, measured hot immediately after | 2.9-3.2 us |
| a frame that changed nothing | **272-289 ns** |
| worst CPU in any one frame | **105-123 us** |
| stage the atlas after a never-seen character | **16-25 us** |

Measured before `TextField` split a reshape from a reposition, so the first
row is a reshape's cost and still stands. The run now reports caret moves
separately — a line not in this table because it has not been run since.

The atlas gained a `generation` counter so that last row happens only when it
has to: typing a character the font has already rasterised changes no texels
and stages nothing. Across 28 scripted keystrokes, three.

### Uploading the atlas without stopping the frame

That row used to read **1.7-2.5 ms**, and it was the worst number in this
project: a keystroke that happened to be the first of its character stalled for
longer than a frame, and the worst CPU in any one frame was 2.2-3.0 ms because
of it.

**Measuring it decided how to fix it, and the obvious guess was wrong.** 256 KB
does look like too much to push for one new glyph — but staging the whole image
was only 11-80 us. The other 1.8-4.9 ms was `vkQueueSubmit` plus a fence wait,
serialised behind a swapchain presenting at 60 Hz. A partial upload would have
saved nothing at all.

So `setAtlas` now stages and returns, and the copy is recorded into the command
buffer of whichever frame draws next — by `recordPass`, which both the
swapchain path and the offscreen path go through, so neither has to remember.
The frame was being submitted anyway.

It stages into **two buffers, alternating**, because one frame is in flight. A
single buffer would be overwritten by the next `setAtlas` while the GPU might
still be reading it for a copy already submitted; alternating is enough,
because the slot being written was last read by a frame the fence at the top of
`drawAndPresent` has already waited for. `zig build test-gpu` changes the atlas
twice in a row and checks that both land, which a single buffer would fail.

| | before | after |
| --- | --- | --- |
| stage and upload an atlas | 1.7-2.5 ms | **16-25 us** |
| worst CPU in any one frame | 2.2-3.0 ms | **105-123 us** |

![the editable field three keystrokes in: "Gõ vào đây: tiếng Việt — " with the caret after it](docs/demo-typing.png)

That is a 3x nearest-neighbour crop of the frame the compositor was handed,
three scripted keystrokes in: a space, an em dash and a space, typed into a
field that started out holding `Gõ vào đây: tiếng Việt`. Both the typed frame
and the untouched one were captured out of the swapchain and diffed against the
software rasteriser: **largest channel difference 1**, including the em dash
that had just been rasterised into the atlas. The caret is a one-pixel
out-of-flow box; moving it costs one element's worth of layout work and does
not touch the line it sits over.

### What the keyboard does not do yet

On macOS the platform half is written again, as this section predicted, and
`keys.zig` and `editing.zig` were reused — with one change to `editing.zig`
that the Mac forced; see "The keyboard and an input method on macOS". Both
platforms now also have an input method attached to the same document; the
Wayland one is below and the Mac one is further down still.

## The input method

`zwp_text_input_v3` is how a Wayland client talks to an input method, and it is
the protocol `docs/native-vs-drawn.md` says the whole argument for drawing our
own widgets stands or falls on. Spike B wrote it against ibus-bamboo first,
precisely so that this could be written from a log rather than from the
specification.

![a composition in progress in the editable field: "Vie" underlined at the caret](docs/demo-preedit.png)

That is the frame the compositor was handed, magnified 3×, with a composition
live in the field: `Gõ vào đây: tiếng ` is the document, `Vie` is a preedit
that **is not in it**, underlined because §2 says provisional text is drawn
differently, and the caret is inside the preedit where the input method asked
for it. A few frames later the composition commits and the keyboard types into
the same document:

![the same field after the composition committed and the keyboard typed into it](docs/demo-typing.png)

### Double-buffered in both directions, and the trap is in one predicate

Requests do nothing until `commit`; events do nothing until `done`. Five of the
six events only accumulate pending state, and applying each one as it arrives
is the bug that produces flicker and doubled characters during composition —
an input method rewrites its preedit several times per keystroke, and the user
never asked to see the intermediate states.

The order on `done` is fixed by the protocol and is not arbitrary:

1. drop the old preedit
2. delete the surrounding text
3. insert the commit string
4. recompute the surrounding text
5. install the new preedit

Doing the delete *after* the insert is what makes Telex eat the wrong
character, because ibus-bamboo asks to delete what is already committed before
committing its replacement. `a` + `delete(1)` + `commit("ă")` has to leave `ă`
and nothing else, and `ă` is two bytes where `a` is one.

**And then there is the resync.** The natural reading of "the document changed,
so tell the input method" is to call `set_surrounding_text` from the `done`
handler. Our commit makes the compositor emit another `done`, which resyncs
again: spike B's first version spun at full speed on an empty document. So the
whole rule is one predicate, which exists as a named function because it is the
thing that must not be got wrong:

```zig
pub fn shouldResync(r: ui.input_method.Result, stale: bool) bool {
    return r.document_changed and !stale;
}
```

A preedit is not part of surrounding text, so a preedit change has nothing new
to say. A stale `done` — one whose serial is not our commit count — describes a
state we have already moved past, and answering it races a commit already in
flight that will produce its own `done`. It terminates because the `done` our
own resync provokes carries no changes, and a test asserts exactly that rather
than leaving it to reasoning.

That rule lives in the window, not in the application, which is the one place
the usual split is broken on purpose. Everything else here produces plain data
for core to act on; this does not, because a rule each application has to
re-derive is a rule each application gets wrong once.

### Bytes, and the half of this that typing cannot reach

`delete_surrounding_text` counts **bytes**. An implementation that treats them
as characters passes every ASCII test and corrupts text the moment a diacritic
appears. The counts come from another process, so they are aligned to character
boundaries rather than trusted — a buffer holding half of `ế` is not UTF-8, and
everything downstream, shaping included, is then decoding garbage.

This project snaps **outward**, to the whole character, where spike B snapped
inward and deleted nothing. An input method sending a split count has miscounted
bytes for characters, so it believes a character is gone; deleting nothing
leaves its idea of the document permanently ahead of the real one and every
later offset it sends is wrong. Deleting the character it meant costs at most
two bytes more than it asked for and keeps the two in step.

None of that is reachable by typing. ibus-bamboo's default input mode keeps the
whole syllable in the preedit and commits only the finished result, so it sends
`delete_surrounding_text` **zero** times — spike B typed an entire session and
never reached the more dangerous of its two hazards. So the protocol's state
machine is split from the socket: `Pending` and `shouldResync` hold it, with no
Wayland objects in them, and `zig build test-input` drives them the way a
compositor would. Fourteen tests, no compositor, no seat.

### Surrounding text never carries the preedit

Sending it back is what produces doubled characters that only appear
mid-composition: the input method sees its own uncommitted text returned as
context. `ui.input_method.surrounding` reads the document and only the
document, and windows it to 2 000 bytes around the cursor because a Wayland
message cannot exceed 4 096 — snapped outward to character boundaries, with
the anchor clamped into the window when a long selection is open, since an
offset past the end of the text that was sent is not representable at all.

### What ran, and what did not

| | |
| --- | --- |
| `zwp_text_input_manager_v3` present | yes |
| text-input focus gained | 1 |
| `done` events received | 29 |
| stale serials | 0 |
| `preedit_string` / `commit_string` from a real input method | **0** |

The first four say the request path is live: `enable`, `set_surrounding_text`,
`set_cursor_rectangle` and `commit` all went out, the compositor answered
twenty-nine times, and every serial matched. The last row is the limit. Driving
a real composition needs a person typing — `--type` pushes its keystrokes
straight into the client's own queue, so they never reach the compositor and
never reach ibus — and this session had no way to do that. What the composition
in the picture above exercises is `ui.input_method.apply` and everything above
it, which is the same function `done` calls; what it does not exercise is the
compositor and ibus-bamboo themselves.

`ibus engine` reports `Bamboo` on this machine, so trying it is one command:
`zig build window`, click into the third field, and type `tieengs`.

## Accessibility

The other half of tier A, and the half nobody in the Zig ecosystem has: dvui
has no accessibility, and `ddalcu/zigui` has no accessibility files at all.
`docs/native-vs-drawn.md` is blunt about why it matters — a widget that looks
native but is invisible to a screen reader is strictly worse than the native
widget it imitates.

**There is no shortcut.** Three routes exist and two are closed. ATK plus the
at-spi2-atk bridge requires being a GTK application. `libatspi` is the *client*
library, for screen readers and inspection tools, not for applications exposing
a tree. So an application that draws its own widgets implements the AT-SPI DBus
interfaces directly, which is what AccessKit's Linux backend does.

### The finding, and it is a trap rather than a difficulty

```
AT-SPI text offsets are in CHARACTERS.
zwp_text_input_v3 offsets are in BYTES.
```

The same text field speaks bytes to the input method and characters to the
screen reader. `Document` is byte-indexed throughout, deliberately, because
that is what the input method needs — so every offset crossing into
accessibility has to be converted. Getting it backwards does not crash and is
invisible in ASCII: the screen reader simply reads the wrong characters.

So the split is the same one the keyboard and the input method use. `src/a11y.zig`
is in core, links nothing, and holds everything about *meaning* — roles,
states, and every offset conversion. `src/platform/atspi.zig` is the wire:
DBus, registration, and the signals. The role and state numbers come from
`/usr/include/at-spi-2.0/atspi/atspi-constants.h`, not from memory; `entry` is
79 and `frame` is 23, and a wrong one is a widget described as the wrong kind
of thing.

### Read back off the running registry

`zig build window` registers with the AT-SPI registry and the desktop tree
includes it. Every line below was asked of the running demo over DBus with
`gdbus`, not asserted here:

| query | answer |
| --- | --- |
| the registry's `GetChildren` on the desktop | includes our bus name |
| `GetRoleName` / `GetRole` on the field | `entry` / 79 |
| `GetState` | `[1191188864, 0]` |
| `GetInterfaces` | Accessible, Component, Text |
| `GetExtents` on the frame | `(0, 0, 900, 560)` |
| `GetExtents` on the field | `(216, 294, 668, 34)` |
| `Text.GetCharacterCount` | **18**, for a string of 24 bytes |
| `Text.GetText(0, 5)` | `Gõ và` — five characters, seven bytes |
| `Text.GetText(12, 18)` | `tiếng ` — starting at byte 16 |
| `Cache.GetItems` | the whole tree in one call |
| `GetApplicationBusAddress` | `""` |

`1191188864` is the bit-exact state set for EDITABLE, ENABLED, FOCUSABLE,
FOCUSED, SENSITIVE, SHOWING, SINGLE_LINE and VISIBLE, and it is asserted in
`zig build test` as well — the same number from both ends.

The extents and the text are **not snapshots**. A node points at its element
and at its document, and every query reads them live, which is why resizing the
window changes what `GetExtents` answers without anything having to remember to
tell the bridge.

Two of those rows exist because spike C ran Orca and not because it read the
specification. `Cache.GetItems` is Orca's *first* move on a new application —
it pulls the whole tree in one call rather than walking node by node, and
without it an application is listed by name and then unreadable. Its path is a
*sibling* of the accessible subtree, so the DBus fallback has to be registered
one level higher or the call never reaches the handler at all.
`GetApplicationBusAddress` is asked before Orca reads anything; an error there
makes a client believe the application has a private bus it cannot reach.

### The events, captured on the wire

```
member=TextChanged   string "insert"  int32 18  int32 4  variant string "Việt"
member=TextCaretMoved                 int32 22
member=TextChanged   string "insert"  int32 23  int32 1  variant string "—"
member=TextChanged   string "delete"  int32 38  int32 1  variant string "ọ"
```

Captured with `dbus-monitor` from a real run. The first is an input method
committing `Việt` into a document of 18 characters and **24 bytes**: the offset
is 18. The caret then moves to 22, not to 30. The em dash is three bytes and
one character, and the insert after it is at 24. The deleted `ọ` is three bytes
and length 1. Byte offsets anywhere in that list would put a screen reader
silently in the wrong place.

An application's own edit carries a `Document.Edit`, which is exact — its
extent was computed where both the old text and the new one existed. **An input
method's edit does not**: it is applied inside the platform layer and the
application never sees one. So the bridge keeps a mirror of what it last
reported and recovers the change by comparing against it, which it needs the
mirror for anyway, because `text-changed:delete` carries the text that was
removed and after the edit it is gone.

### Nothing is emitted when nothing is listening

With no assistive technology running, `GetRegisteredEvents` returns an empty
array and every signal goes to nobody. A toolkit that emits unconditionally
puts traffic on the accessibility bus for the great majority of users, so the
bridge asks and then stays quiet: **0 listeners, 0 events**, which is what the
demo reports on a machine with no screen reader. `--a11y-events` overrides the
gate so the signals can be captured with `dbus-monitor` anyway, which is how
the table above was produced.

The registry also broadcast our arrival to the desktop on registration and
withdrew it on exit — `ChildrenChanged add` then `remove`, from the registry's
own bus name, visible in the same capture. That is third-party confirmation
that the registration is real and not just exported objects nobody looks at.

### A state that can change, and the signals that have to agree with it

Everything above describes a node whose state was fixed when it was
registered. `access.Tree` had `setName` and `setDocument` and no way to change
`State`, so a button could be *born* disabled — the paint was right, `Tab`
skipped it, a screen reader was told — and could never become enabled. The
second widget is what made that visible: `State.disabled` existed, was
honoured everywhere, and was unreachable.

`Tree.setState` replaces it and returns **the state it had**:

```zig
bridge.stateChanged(node, at.setState(node, .{ .focusable = true }));
```

### The mistake, which a test of mine papered over

The first version returned a mask of which bits moved, and the bridge sent one
signal per moved bit. That is wrong, and the way it is wrong is worth keeping.

`a11y.statesOf` does not derive an AT-SPI state set from these bits alone. It
adds states from the **role**: a node whose role is `button` is `focusable`
whatever its own flag says, and a `text_field` is `single_line`. So disabling a
button moved the `focusable` bit, the bridge announced `focusable` going off,
and a fresh `GetState` on that same node went on reporting it. A screen reader
applying those signals would hold a state set this toolkit would never
describe.

I wrote the test that catches this — apply the signals to the set described
before the change, require the result to equal the set described after — and
then made it pass by patching `focusable` back in before comparing. The test
was green and the code was wrong. The patched line is the evidence that the
bit-wise design could not satisfy its own contract.

So the contract became the implementation. The signals are the difference of
two `StateSet`s:

```zig
pub fn stateChangesBetween(before: StateSet, after: StateSet, out: *…) []StateChange
```

which cannot drift from `statesOf`, because it is made of nothing else. The
test is now a bare equality over two nodes and five state transitions each,
with nothing patched, and a second one states the case that caused it: a
disabled button is still focusable to AT-SPI, so that is not one of the
signals.

**One toolkit bit is still two AT-SPI states.** `disabled` moves `enabled` and
`sensitive` together, which the header says accompany each other for a
user-actionable control — but that now falls out of `statesOf` rather than
being restated. The detail strings were read out of `libatspi.so.0` rather than
from memory: all five this toolkit sends appear in it verbatim, and a state of
more than one word is hyphenated there (`multi-line`, `single-line`) and not
underscored, which is the thing that would have been guessed wrong.

### The bridge, driven with no window

None of that could have been captured here. The only way to make the bridge
emit anything was `window_demo --a11y-events`, whose script runs inside the
frame loop — and on this machine the compositor delivers no frame callbacks,
so the window demo hangs and `--focus` with it. A new signal could have been
claimed and not measured.

`atspi.Bridge.init` takes two trees and no window, which is what makes
`tools/a11y_probe.zig` a hundred lines rather than a second demo. It builds a
field and two buttons by hand, registers them, and then does what a widget
does. `tools/a11y_capture.sh` puts `dbus-monitor` on the accessibility bus
around it — asked of `org.a11y.Bus` for its address, because the accessibility
bus is not the session bus:

```
bridge on :1.44, 0 registered listeners (emitting anyway)
focused the button
enabled "Để sau"
disabled "Đồng ý", tree focus now nothing
disabled it again: nothing moved
made the field read-only
6 signals emitted

--- on the wire ---
member=ChildrenChanged  detail=add  detail1=11
member=StateChanged  detail=focused  detail1=1
member=StateChanged  detail=enabled  detail1=1
member=StateChanged  detail=sensitive  detail1=1
member=StateChanged  detail=enabled  detail1=0
member=StateChanged  detail=sensitive  detail1=0
member=StateChanged  detail=editable  detail1=0
member=ChildrenChanged  detail=remove  detail1=11
```

Two signals for each `setDisabled`, in the two directions, and **no**
`focusable` — which is the fix, measured rather than argued. The bit-wise
version emitted eight signals here instead of six, and the two extra were the
wrong ones.

The fourth call set `disabled` to what it already was and sent nothing: the gap
between `disabled it again` and `editable` in that list is the evidence, not an
assurance. And `ChildrenChanged add` and `remove` are the registry's own
broadcast of our arrival and departure, which is third-party confirmation that
the registration is real.

`always_emit` is on in the probe, for the reason that option exists: this
machine has no screen reader, the registry reports **0 listeners**, and a
correct bridge is therefore silent. The count is printed so the override is
visible rather than hidden.

Nothing in the demos disables anything yet, so no picture in this repository
shows a disabled button. The widget's paint for it is unit-tested, the signals
are captured above, and that is all that is claimed. The macOS adapter is not
told about a state change at all: `macos_access.zig` posts `AXValueChanged`,
`AXSelectedTextChanged` and `AXFocusedUIElementChanged`, and what AppKit
expects for an enabled change is something to read off a Mac rather than
guess at from here.

### One thing that is wrong, and is reported rather than hidden

`Component.GetExtents` is specified in **screen** coordinates. On Wayland a
client is not told where its own window is, so the bridge reports surface
coordinates and the origin stays at zero. The error is the window's position:
a constant per window, not per element. It is the half of §7 that Wayland did
not need — `set_cursor_rectangle` is surface-local — and the half it cannot
supply.

Also absent: `EditableText`, so a screen reader can read the field and not
change it. (`GetAccessibleAtPoint` was absent too, until "What is under the
pointer, as Orca asks" below.) UI Automation on Windows is its own piece of
work; `NSAccessibility` on macOS is done, against the same internal tree,
which is the argument for that tree being where it is.

### What is under the pointer, as Orca asks

When the pointer stops, Orca's mouse review asks the window
`Component.GetAccessibleAtPoint`, takes the child it gets, and asks that
child the same question, down to a leaf. If an object answers nothing but
`Contains` the point, Orca looks through that object's children with
`Contains`. The bridge did not implement the method, so every question came
back as an error. Asked with Orca's own `get_descendant_at_point` at the
centre of each label that shows, the answer was the window itself every
time, and mouse review had nothing to read.

The bridge answers it now, one level at a time as ATK does. The object's
child is the one on the way down to whatever is on top at the point:

- `Scene.hitTest` gives the box on top, which is the question clicks
  already ask;
- `access.Tree.nodeAbove` gives the node that box belongs to (see the Mac's
  hit test in "Every window check, on a Mac and in CI");
- `access.Tree.childToward` gives the step from the object toward that node.

A point in screen, window or parent coordinates becomes layout units through
`a11y.pointToLocal`, with the same window origin `GetExtents` uses. Before
the window sets `Bridge.scene`, the bridge answers by bounds instead: the last
child holding the point, at each level.

`tools/a11y_at_point.py` asks Orca, using Orca's own code, for every leaf
that shows. It asks at the centre of the part that can be seen: inside the
window, and inside every list and scroll pane around the leaf. It checks
three things:

- the answer holds the point;
- the answer is the leaf, or something painted over it, never the leaf's
  own ancestor;
- everything under the popover's button answers as that button.

```
97 leaves showing, 42 of them clipped out of sight; 7 covered by something else, 0 wrong
```

(Since "`showing`, told where it costs nothing", the line reads
`97 leaves, 55 showing, 42 out of sight; 7 covered by something else; 29 list rows; 0 wrong`.)

The seven covered leaves are the sidebar's labels under the popover. They
answer as the popover's heading, its paragraphs, its check box and its
button, which is what the picture shows there. With the method switched off,
every leaf asked answered as the window: 37 of them before the demo's
90-second hold ran out, because Orca's fallback asks `Contains` of child after
child, which took 4,263 calls in that run. With `Bridge.scene` left unset, the
check still passes, for a reason that is worth knowing: since "A popup where
AT-SPI wants it", the popover is the window's last child, so the last child
holding a point is the popover's. The walk by bounds goes wrong once a
layer's paint order and the tree's child order disagree. The unit test for
`nodeAbove` builds that case. This demo does not.

`compositor_checks.sh` runs this as `sway-at-point`: it holds the demo's
window up under sway with `--hold`, asks, and then stops it. The check
needs an accessibility bus, Orca and gir1.2-atspi-2.0, and is skipped where
they are missing. CI installs them and runs the checks under
`dbus-run-session`. With a bus, every other check registers its tree too,
and all 31 checks pass.

Two things the check turned up. Of the 97 leaves the bridge called
`showing`, 42 could not be seen: the text of fourteen file rows scrolled
below the list's edge. `showing` was sent for every node, on
purpose; see "A lie the client requires" for what telling the truth would
cost the list. That was changed next, in "`showing`, told where it costs
nothing". And importing Orca's input event module with no display crashes in
`XQueryPointer`: libatspi picks its X11 device. The script sets
`WAYLAND_DISPLAY` to a placeholder when neither display is set.

### `showing`, told where it costs nothing

"A lie the client requires" found the cost of a truthful `showing` in one
place. Orca counts a set's members by it, so a `list` whose scrolled-out rows
said so would be read as "1 of 2". It concluded that the whole state set had
to keep lying. It does not: the lie is needed on a list's *rows* and nowhere
else. Everything else now says where it is:

- `Scene.onScreen(el)` says whether any part of an element was on screen in
  the last build. That means inside the window and inside every clip around
  it; a cover painted over it still counts, as AT-SPI's `showing` does.
  `Scene.build` already kept a box for every such element, and the bitset
  makes the question a lookup.
- `a11y.showing(node, on_screen)` is that answer, except that a `list_item`
  is `showing` wherever it is.
- `Bridge.sceneBuilt()` is called after each build that rebuilt. It sends
  `object:state-changed:showing` for every node whose answer moved, and
  remembers the answer when nobody is listening.

`a11y_at_point.py` now asks every leaf two more questions, and asks Orca for
every list row's position:

```
97 leaves, 55 showing, 42 out of sight; 7 covered by something else; 29 list rows; 0 wrong
```

- A leaf that says `showing` must be visible, and a visible leaf must say
  it. The 42 leaves that cannot be seen are the name, size and date of each
  of the fourteen file rows below the list's edge. (The dates that hang past
  the window's right edge still show in part, so they are visible.) With
  the old unconditional `showing`, those are 42 wrong.
- Every row of both lists must come out of Orca as "N of M", where M is the
  number of rows: nine places and twenty files, 29 rows. With the rows
  telling the truth as well, the twenty files become "1 of 6" to "6 of 6",
  which is the cost the old chapter measured, measured again. A unit test
  fails first.

`window_demo --scroll --a11y-events` scrolls the list 200 steps. Watched with
`dbus-monitor`, it sends 492 `showing` changes, 225 on and 267 off, as rows
come into the list and leave it.

The first run of that panicked. `State.changeName` names only the states the
bridge announces, and `showing` had never been one. It is now, and has a
test. The panic happened only with a listener, so the at-point check never
reached it: under `dbus-run-session` the bus counts no listeners, and the
bridge sends nothing. Only `--a11y-events`, which sends regardless, found it.

A note for anyone reading the code: `DBusError` carries five one-bit bitfields,
and Zig has no C bitfield support, so `translate-c` renders the whole struct as
`opaque`. It is redeclared by hand with `comptime` assertions on its size and
field offsets. It is the only thing in this project that `translate-c` could
not handle at all, and it is a layout no compiler will check against the real
header.

## The first widget

Everything above this line is a layer. A `Document` holds text, `editing`
turns a keystroke into an edit on it, `text_layout` breaks the result into
lines, `Tree` draws them, `access` tells a screen reader about them. Nothing
held those five together, so every program that wanted a text field held them
itself — and `tools/demo.zig` carried about a hundred and fifty lines of
exactly that, which the three demo programs shared and each surrounded with
its own document, scratch buffer and line-breaker buffers.

`ui.TextField` is that code, moved into `src/text_field.zig` where something
other than a demo can use it:

```zig
// The application builds and styles the box. The widget builds what is in it.
const box = try t.appendChild(parent, .{
    .height = .content, .min_height = 34, .padding = 8, .align_items = .center,
});
t.setPaint(box, .{ .background = card, .border_color = line, .border_width = 1 });

var shaper: text.FontShaper = .{ .font = &font, .atlas = &atlas };
var field = try ui.TextField.init(gpa, &t, box, shaper.shaper(), "Gõ vào đây", .{
    .multiline = true,
});
defer field.deinit();

// Per key, from the window's queue. An unhandled one is the application's.
const r = try field.key(ev);
// Once per frame, however many keys arrived.
try field.refreshIfNeeded(&t);
```

### It cannot shape its own text, and that is the point

`src/text_field.zig` is in the core, and the core links nothing: no FreeType,
no HarfBuzz, no fontconfig. A widget that called a shaper directly would drag
all three in, and `zig build test` would stop running on a machine with no
fonts installed. So shaping arrives as a `Shaper` — a context pointer, one
function, and the line height that function's font has:

```zig
pub const Shaper = struct {
    ctx: *anyopaque,
    shapeFn: *const fn (ctx: *anyopaque, s: []const u8) anyerror!TextRun,
    line_height: f32 = 0,
};
```

`text.FontShaper` is the whole adapter, four lines of it, and it is the one
place the two halves of this toolkit are joined. `shapeFn` returns `anyerror`
because the context is type-erased: the real one fails with a full glyph
atlas, and narrowing that here would mean this module naming errors from a
module it is not allowed to import.

The field's tests then run with a fake shaper that measures every character as
ten units, so every expectation in them is an integer somebody worked out by
hand rather than whatever the distribution's `sans` happened to be — and they
run under `zig build test`, with no font, no window and no GPU.

### What it owns, and the one thing it refuses to

It owns the document, the scratch `displayText` splices a Wayland preedit
into, the line breaker's buffers, the goal column a run of vertical arrows
aims for, the mouse gesture a drag is extending, and the elements that draw
the caret, the selection and the provisional underline.

It does not own the box. The bordered, padded, coloured rectangle around the
text belongs to whatever is building the rest of the window; the field reads
its padding to find where the text starts and otherwise leaves it alone. A
toolkit that insists on drawing that rectangle is a toolkit you spend your
time fighting.

It also does not decide when to redraw. `key`, `press` and `drag` change the
document and set a flag; `refreshIfNeeded` is what reshapes. A frame loop
drains a queue of keys and reshapes once, because reshaping per keystroke is
the expensive way to the same pixels.

### What a keystroke through it costs

ReleaseFast, on an AMD Ryzen 9 9950X, `zig build bench` — a sixty-character
Vietnamese field in a 420-unit box, two lines:

| | cost |
| --- | --- |
| a keystroke: edit, reshape, wrap, place the overlays, lay out | **8.4-8.5 us** |
| a caret move: place the overlays, lay out | **109-115 ns** |

Those were **the same number**, 8.4 microseconds each, for the first two
versions of this widget, and that was the bug. `editing.Result` separates
`moved` from `edited` precisely because "a caret move repositions one
rectangle, an edit reshapes a line", and `refresh` reshaped either way, so
that sentence was not true of anything. `need` is now three-valued — nothing,
place, shape — and `refreshIfNeeded` does as little as it allows. An arrow key
costs a seventy-fifth of what it did.

The test for it counts shaping calls rather than nanoseconds:
`Shaper` is a function pointer, so the fake one in the tests can count how
often it was asked, and three arrow keys asking zero times is a claim that
holds on a loaded machine. It also checks the line table is the same
allocation afterwards — not rebuilt, not reallocated — and that typing still
does reshape, so that the two levels are actually two.

A composition raises every `place` to a `shape`. Nothing known needs that —
the provisional range does not move when the caret moves inside it — but the
underline is the one thing the cheap path does not touch, and being
conservative there costs a reshape on a key nobody presses while composing
against having to re-derive that argument every time either side changes.

**Only the Wayland demo takes the cheap path.** On macOS the text system
applies the command itself and the demo is told `win.text_changed`, one bit,
so every key there reshapes. The platform layer does have the distinction —
`text_stale` is set only on an edit — but `textGeometry` consumes it before the
frame loop sees it, so the demo cannot read it. Giving the demo a flag of its
own is three lines in `platform/macos.zig` written blind from Linux, and that
is why it is not written.

The window's `--type` run reports **19 us** for a keystroke against this
benchmark's 8.4, and both are true for the same reason the shaping numbers
differ by a factor of six: a benchmark runs in a tight loop with the font
tables, the glyph cache and the scratch buffer in L1, and a keystroke arrives
tens of milliseconds after the last one with all of that evicted.

That 19 us is from before the cheap path existed, and it is still a reshape's
number so it still stands. `--type` now reports a second line — caret moves
with no reshape — which **has never been printed**, because `zig build window`
cannot be run on the machine this was written on: it opens a window and gets
no frame callbacks, and it times out identically on the commit before this
work, so that is the machine and not the change.

**The first version of this benchmark was wrong, and wrong in a way worth
writing down.** It typed two thousand characters into the field and then
measured caret moves across all of them, and reported 89 and 168
microseconds. Nothing in it was broken; it was a true measurement of a field
nobody has. The loop now types and deletes in pairs, and asserts the field is
the length it started at, so that cannot come back quietly.

### The evidence that it is the same field

When the widget first landed, `docs/demo.png` was **byte-identical** to the
version committed before it existed: 183 elements, 740 quads, 700 of them
glyphs. A hundred and fifty lines moved out of a demo and no pixel changed.

The picture has moved on since, because the field now carries a selection in
it — two rectangles across a line break, which is the widget drawing its own
highlight rather than the hand-placed overlays in the row above it. Only the
two still renderers select; the window demos type into that field, and
starting them with a selection would make the first keystroke replace it,
which is a different test from the one they run.

That selection is also how the growing pool was checked **in pixels**. The
field's pool starts at eight and the selection needs two, so nothing grows in
the published image. Setting the pool to one and rendering again gives an
image that is byte-identical to the eight-rectangle one, from a tree with six
fewer elements: the rectangle the field made at refresh time lands in the
right place, in the right colour, and *behind* the glyphs — if it had been
appended rather than inserted it would have covered them, and the glyph
pixels would differ.

`gpu-demo` agrees with the software reference to within one channel step, with
zero glyph pixels differing by more than one, as it did before.

**A three-pixel gap that was not there.** Scanning the rendered image for the
selection colour reported the first line's block ending at y 319 and the
second starting at 323, which would have meant `pitch` was not making
consecutive lines abut. The rectangles are at y 302 height 18 and y 320 height
18: they abut exactly, and the three rows are behind the popover, which
overlaps that corner of the field and paints on a higher layer. Reading it off
a colour histogram was the mistake; the magnified crop shows the popover
sitting there.

### The regression it caused, and the test that holds it shut

The macOS demo throws the whole element tree away when the backing scale
changes: the runs in it were shaped for the old display and their bitmaps are
the wrong size, so the fonts, the atlas, the tree and the accessibility tree
all go and `buildUi` runs again. Under the hand-wired version the document
lived in `main` and survived that. Under the first draft of this widget it did
not — `buildUi` built a *new* field, which put the initial string back and
silently discarded everything typed since.

`attach` is the fix: it replaces the elements and keeps the document, the
selection and the goal column, because the text somebody typed is not a
property of the display. `init` is now `attach` plus the allocations. There is
a test that rebuilds the tree under a field and checks the text, the selection
and then the redrawn highlight — and it is a test and not a note because this
path cannot be run on the machine the work was done on.

### What one widget is not

A widget set. There is a button and a check box now, below; there is still no
list, no radio group, and no scroll view with a bar you can drag — the demo's
scrolling list is a clipped column.

And one road into the field does not go through it yet. On macOS the text
system does not say "Option and Left were pressed"; it runs the key through
the user's bindings and calls `moveWordLeft:`, and `src/platform/macos.zig`
applies that command to the document it was handed by `TextTarget`, keeping
its own goal column. `TextField.command` exists and is tested, and that path
does not call it — so on a Mac the field's own goal column is unused. Closing
that seam means `TextTarget` holding a field instead of a document, which is a
change to the platform layer rather than to this one.

## The second widget, and two owners of one `Paint`

A text field does not own its box. The application builds the bordered,
padded rectangle around the text and hands it over, because a toolkit that
insists on drawing that rectangle is one you spend your time fighting. A
button *is* its box — the fill, the rounding, the focus ring and the label
inside are the whole widget — so `ui.Button` builds its own, and that turns
out to be the point rather than a detail.

```zig
demo.ok_button = try ui.Button.init(
    t,                      // the tree
    access_tree,            // optional: a still renderer has no screen reader
    popover,                // the parent
    ui_shaper.shaper(),     // the same injection the field takes
    "Đồng ý",
    .{ .background = accent, .hovered = hover_tint, .armed = ... },
    .{ .flex_shrink = 0 },  // the caller's layout, kept
);
```

It replaced fourteen lines in `buildUi`, three module-level globals, a
`paintFocus` that recomputed a `Paint` from a captured original, and an
`access_mute` flag that existed to stop the caption registering a second
accessibility node under the button that already named it.

`tools/demo.zig` did not get shorter — it gained 33 lines net, because
routing the window's hover highlight around the widget and saying why is more
code than poking a colour into an element. The file that got shorter is the
one that would have had to grow next.

### What having two owners of a `Paint` actually looked like

The demo's button had two. The window's generic hover highlight saved
whatever `Paint` it found on the element under the pointer and wrote a tinted
copy back. `paintFocus` recomputed the fill and the focus ring from a
captured original whenever focus or the press changed. Neither knew about the
other, and both were right in isolation.

That is the sort of claim worth driving rather than reasoning about, so a
temporary probe in `demo`'s `main` ran one press through both pieces of code
and printed the element's paint at each step:

```
probe start            bg 4c7ef3  ring 000000 w 0
probe hovered          bg 3d4450  ring 000000 w 0
probe armed            bg 3a62c0  ring bfd3ff w 2
probe released         bg 4c7ef3  ring bfd3ff w 2
probe left (focused)   bg 4c7ef3  ring 000000 w 0
```

Line four: the press is over, the pointer has **not** moved, and the hover
tint is gone — `paintFocus` wrote the plain fill over it, and the hover code
only re-tints when the element under the pointer *changes*. So after one
click the button stops lighting up until you move away and come back.

Line five: the pointer leaves, hover restores the paint it saved back on line
one, and the focus ring goes with it. The button still has the keyboard.
Nothing repairs it, because `paintFocus` runs on a focus or a press change
and a pointer leaving is neither.

Neither of those is a mistake in either piece of code. They are what two
owners of one value produce. The fix is not a careful ordering — it is that
`State` is four bits in one place and `paintFor` is the only function that
turns them into a colour:

```zig
pub fn paintFor(look: Look, st: State) Paint   // disabled > armed > hovered > resting
```

A hover highlight that wants to light this button now asks it to, and the
window leaves the button out of its generic save-and-tint:

```zig
const tint: ui.Index = if (demo.hoverButton(&t, want)) 0 else want;
```

Both bad lines are tests in `src/button.zig` now, driven as the probe drove
them and checked rather than printed.

### The same shaper, and one place that still has none

The caption arrives shaped by somebody else, through the same `Shaper` the
field takes: the core links no font engine, and two widgets wanting the same
four bytes of indirection is the argument for it being one type rather than
two. The button's shaper is optional where the field's is not, because
`tools/gpu_demo.zig` builds the whole interface with no fonts at all on a
backend with no glyph atlas — `docs/demo-gpu-metal.png` is that picture. With
no shaper the widget leaves its label element empty and the caller fills it,
which is what keeps `buildUi(t, null)` a picture of a button.

That matters because the Metal reference is rendered on a Mac and could not
be regenerated here. So the fontless interface was dumped element by element
— bounds, fill, text colour, corner radius, border width — before and after
the change, and the two files are identical across all 168 elements.

### Where it is verified, and where it is not

When the button landed, `docs/demo.png` was **byte-identical** to the
hand-painted version, from the same 183 elements and 742 quads. That is the
evidence that the widget paints what the fourteen lines painted: a widget that
was merely close would move a glyph.

The picture has moved on since — the check box below the paragraphs pushes the
button down, and it is 187 elements and 752 quads now — so that comparison is
a thing this repository did once and not a property of the file today.

What is not verified is the thing the probe was about. Both bugs are in the
resting, hovered, armed and focused paint of a button in a running window,
and `zig build window` does not run on this machine — no frame callbacks,
`--capture` times out, and a worktree at an older commit times out
identically. The rule is unit-tested, the wiring compiles for both platforms
(`zig build` and `zig build check-macos`), and the sequence that was wrong is
checked in core. Nobody has watched the fixed button with a mouse.

### What the button refuses to do

It does not decide that it was pressed. Arming on the press and firing on a
release over the same button is `focus.Press`, over the accessibility tree,
shared with the keyboard path and with every other button a window has; a
widget that re-implemented it would be a second answer to the question of
what a click means.

It also does not move focus when it is disabled under the keyboard.
`access.Tree.setState` drops focus from a node that can no longer hold it,
because that is the tree's own invariant, but where focus should go instead is
policy — GTK moves it to the next stop, a dialog may keep it nowhere — so
`focus.next` from the disabled node is what a caller that wants GTK's
behaviour calls.

## The third widget, and where "one widget" was hiding

A check box is the first widget here that carries a *value*. A button has
nothing to remember between presses; this has one bit, and that bit is why it
is a different accessibility role rather than a button that looks odd — a
screen reader says "check box, checked", and the two AT-SPI states behind
that, `checkable` and `checked`, did not exist in this toolkit until
`access.State.checked` did.

### `focus.zig` asked `role == .button` four times, and meant four things

With one pressable role, "a button" and "a control you press" are the same
sentence. With two they are not, and the four places turned out to be four
separate questions:

| site | the question |
| --- | --- |
| `takesTab` | does Tab stop here? |
| `onPress` | does a click focus it as well as pressing it? |
| `activates` | does Space activate it? |
| `pressableOf` | is this what the press armed? |

Every one of them meant the second sentence. They are now
`access.isPressable(role)`, which is the one place that list lives — and the
macOS adapter's `performPress` asks the same function, so VO-Space reaches a
check box without that file knowing one exists.

Two `focus.Options` were named for buttons and are now named for controls:
`tab_to_controls` and `click_focuses_controls`. It is one System Settings
switch on a Mac and AppKit applies it per control, so the two roles are
treated alike — but **only the button half of that was ever watched on a
Mac**. A check box following it is an assumption, written down as one.

### What the four interaction bits are, and why they are shared

`control.zig` holds `State` — hovered, focused, armed, disabled — and the
order they win in: disabled, then armed, then hovered, then resting. Both
widgets use it, and not for tidiness. The precedence is a *policy*. Two
widgets that each wrote it out would be two places it could diverge, and a
disabled check box that still lit up under the pointer beside a disabled
button that correctly did not is a visible inconsistency that **neither
widget's own tests would catch**, because each would be self-consistent.

`checked` is deliberately not in there. It is a value, not an interaction, and
it belongs to the widget that has one.

### It cannot draw a tick, and does not pretend to

The renderer has two primitives: a rounded rectangle and a glyph. No paths, no
rotation, so the two strokes of a tick cannot be drawn.

The obvious way out is to set U+2713 through the `Shaper`, and it is a trap.
On this machine `NotoSans-Regular` has no glyph for it. `fc-list
:charset=2713` finds DejaVu, Inter, `NotoSansSymbols2` and `NotoSansCJK` —
that last one *is* a face the demo already opens as a fallback, so the tick
would in fact appear here, at CJK metrics, which is the part that makes this
tempting. It would arrive from whichever of those happened to be installed,
and on a machine with none of them the check box would have no mark at all. A core
control that renders differently depending on a user's installed fonts is
worse than a plainer one that always renders.

So the mark is an inner filled square. That is a limitation of the renderer
stated plainly, and the thing that fixes it is path rendering, which is a
renderer change and not a widget.

### A toggle is a colour

The mark is hidden by being painted transparent, not by being resized, so
flipping the value writes three `Paint`s and runs no layout — the test asserts
`Stats.total() == 0` across a toggle and back, and that the mark's size never
moved. The same trick the field uses for its caret, for the same reason.

The hover colour is one colour for both values, not two. A highlight that
changed with the value would read as the value changing; the mark is what
tells the two apart, and a test holds the indicator's hovered fill equal
across a `setChecked`.

### Two measurements that corrected what was written here

**`checked` is state 4 and `checkable` is 41**, counted as enum ordinals from
`ATSPI_STATE_INVALID = 0` in `atspi-constants.h`. Counting rather than
trusting: the derivation reproduces every value already in the file —
`editable` 7, `enabled` 8, `focusable` 11, `single_line` 26, `read_only` 43 —
which is what makes two new ones believable from the same source. The role
number came out the same way and then from the library itself:
`Atspi.Role.CHECK_BOX` is 7.

**And a role name in that table was wrong.** It said `button` is
`"push button"`. Asked directly, both `Atk.role_get_name(PUSH_BUTTON)` and
`Atspi.role_get_name(PUSH_BUTTON)` answer `"button"` on this machine, from two
independent tables, and six other entries in the switch match them exactly. So
the one that did not match was the one that was wrong. ATK did return
"push button" once; it does not now. The role *number* is unchanged at 43 and
is what a client switches on — `GetRoleName` is answered by the application,
so matching what GTK answers is the whole of its job.

### The signals, on the wire

`tools/a11y_probe.zig` gained a check box, so the capture covers its bit in
both directions:

```
member=StateChanged  detail=checked    detail1=1
member=StateChanged  detail=checked    detail1=0
member=StateChanged  detail=checked    detail1=1
member=StateChanged  detail=enabled    detail1=0
member=StateChanged  detail=sensitive  detail1=0
```

One signal per toggle and **no `checkable`**, because `checkable` is reported
once in the state set and never moves. Then the box is disabled while checked
and only the two enabled states go: `checked` stays, which is exactly what a
screen reader has to be able to say about it. A toggle on the disabled one
sent nothing, which the absence of a fourth `checked` line is the evidence
for.

Once the demo wired the check box to the button, the probe gained the case
neither widget is on its own — **one control's value changing another
control's state**, which is one press and two nodes:

```
member=StateChanged  detail=checked    detail1=0
member=StateChanged  detail=enabled    detail1=0
member=StateChanged  detail=sensitive  detail1=0
member=StateChanged  detail=checked    detail1=1
member=StateChanged  detail=enabled    detail1=1
member=StateChanged  detail=sensitive  detail1=1
```

Both controls are put back the right way up before those two presses, on
purpose: the first version of this left the button already disabled, so the
first press emitted `checked 0` and nothing else, and the pair could not be
read off the capture at all. Correct — nothing moved, so nothing was sent —
and useless as a demonstration. The no-op is shown twice elsewhere in the same
run instead.

## The check box in the demo, and a Tab order checked with no window

The commit above ended by saying no rendered image in this repository showed a
check box, and that wiring one in touched the hover routing and the press
handling of both window demos and the Tab order the `--focus` scripts walk.
This is that.

![a popover with a checked check box above an OK button](docs/demo.png)

It sits in the popover above the button, and it governs it: unchecked, the
button is disabled. That is the point of putting it there rather than leaving
it inert — it is one control's value changing another control's state, which
is the case `access.Tree.setState` and `atspi.Bridge.stateChanged` were
written for and the one neither widget exercises alone.

### Registered before the button, because it is drawn above it

`focus.zig` says focus order is the accessibility tree's registration order,
which is reading order. A control registered out of visual order is a Tab
order that disagrees with the screen — and that is the bug this kind of wiring
invites, because the easy way to keep the existing scripts passing is to
register the new control *after* the button and draw it *above*. Nothing would
have failed. So the check box is registered first and drawn first, and the
scripts changed instead.

The alternative considered and dropped was a one-row `[check box] [OK]`
layout, which keeps the old order by making Tab agree with the screen for a
different reason. It reads as a form control sitting on a dialog's button row,
which is not what it is.

### What a press *means* is the interface's

`focus.Press` arms on a press and fires on a release over the same control;
`focus.activates` says a Space did it. Neither knows what a check box is. The
window demos ask `demo.activate`, which toggles the box, sets the button's
`disabled` from the new value, and hands back the accessibility states both
nodes had — which is exactly what `stateChanged` takes. The two states are
passed on unfiltered, because a difference of two empty state sets is no
signals; the capture above is what that looks like.

### Six states, one picture, and the bug in it

A still shows a control in exactly one state, so the other five got a picture
of their own, built from `ui.CheckBox` with the demo's own `Look` so it cannot
drift from the control in the window:

![a check box unchecked, checked, hovered, held, focused and disabled](docs/demo-check-box.png)

**Looking at it found a bug that no number had.** The disabled check box had a
full-strength white mark: `markPaint` dimmed nothing, so the box dimmed, the
caption dimmed, and the mark stayed the brightest thing in a control that was
switched off. It is `mark_disabled` now. The test for a disabled check box had
a comment reading "with the value still there and the mark back" and asserted
the box colour and the caption colour and never the mark; it does now.

Two other things were measured off that picture rather than judged by eye:

- The focus ring looks as though it cuts the caption. It does not. The same
  caption rendered focused and unfocused ends on **the same pixel** (x = 263
  at 3×) in both, with the ring beyond it.
- But the gap is exactly zero, because `padding` equals `ring_width`, so the
  clip edge and the caption's box coincide. Glyph ink is not bounded by the
  advance width it is laid out in, so a caption whose last glyph overhangs
  **would** have that overhang cut when focused and not when unfocused — a
  focus ring that changes the glyphs. The fix is per-side padding, and `Style`
  has one number; in the meantime `padding` is a public field. Said here
  because it is a real limit, not because it bites this caption.

A third was left alone: the indicator sits 2 units right of the button's left
edge below it, which is the check box's frame padding. Removing it would make
the contents jump when the ring appeared, which is worse than a 2-unit
indent.

### The Tab order, checked where the window cannot open

The `--focus` scripts assert this order a step at a time, and they need a
compositor that delivers frame callbacks — which this machine does not have.
That is how a Tab order moved by a new control goes unnoticed until somebody
else runs them. But everything those scripts say about Tab, Shift-Tab and
Space is a pure function of the accessibility tree and `ui.focus`, so `zig
build demo` now walks it over the same interface and with no window at all:

```
Tab order: check_box "Tôi đồng ý" -> button "Đồng ý" -> text_field "Gõ được thật"
Shift-Tab walks the same stops in reverse
the keyboard half of `--focus`, with no window:
  tab       -> check_box checked=true  button_off=false -- ok
  space     -> check_box checked=false button_off=true  -- ok
  tab       -> field     checked=false button_off=true  -- ok
  shift_tab -> check_box checked=false button_off=true  -- ok
  space     -> check_box checked=true  button_off=false -- ok
  tab       -> button    checked=true  button_off=false -- ok
  space     -> button    checked=true  button_off=false -- ok
  shift_tab -> check_box checked=true  button_off=false -- ok
  shift_tab -> field     checked=true  button_off=false -- ok
```

The third and fourth lines are the ones worth having: Tab goes **past** the
button the press before it disabled, and Shift-Tab comes back past it. Each
step asks the widget and the accessibility tree separately, since what
`setDisabled` is for is that the two cannot drift apart, and a check of one of
them would pass if they did.

Adding the accessibility tree to the still demo changes no pixel — `add`
records a node and touches neither layout nor paint — and that was measured
before the check box went in: the same `docs/demo.png`, byte for byte.

### The pointer half, and both platforms' rules, also with no window

`scene.hitTest` answers from the scene that was built to draw the picture
above, and `focus.nodeAt`, `focus.onPress` and `focus.Press` are pure over the
two trees. So the pointer steps can be taken here too — and taken **twice**,
because the two scripts disagree on purpose: in GTK a click on a control
focuses it, and on a Mac it presses it and leaves the keyboard where it was.
That is one boolean in `focus.Options`, and two scripts that cannot both run
on one machine, but both can be checked on either:

```
the pointer half, GTK's rules (a click focuses what it presses):
  click      button              -> focus button    fired=true  checked=true  button_off=false -- ok
  let go off button              -> focus button    fired=false checked=true  button_off=false -- ok
  click      label               -> focus button    fired=false checked=true  button_off=false -- ok
  click      check_box           -> focus check_box fired=true  checked=false button_off=true  -- ok
  click      button              -> focus check_box fired=false checked=false button_off=true  -- ok
  click      check_box           -> focus check_box fired=true  checked=true  button_off=false -- ok
  click      popover_over_field  -> focus check_box fired=false checked=true  button_off=false -- ok
  click      field_text          -> focus field     fired=false checked=true  button_off=false -- ok
the pointer half, a Mac's rules (a click presses without focusing):
  click      button              -> focus field     fired=true  checked=true  button_off=false -- ok
  ...
  click      check_box           -> focus field     fired=true  checked=false button_off=true  -- ok
```

The fifth line of each is a click on the button the line before it disabled:
nothing arms, nothing fires, and **focus does not fall through it** onto
whatever is behind. The seventh goes through the popover's own body onto the
field underneath, and the field does not take focus, because the press is the
popover's.

One honest limit, and one thing done about it. This checks that the interface
and the focus layer behave as the scripts claim; it does not check the
scripts' own driving code, so a step that clicked the wrong point would still
be wrong. The point most likely to be wrong is the one on the check box, whose
comment in both scripts says it lands on the *caption* and not on the square —
so the walk asserts that, with the same formula the scripts use. Moving it
from 0.8 of the width to 0.1 makes two steps report `WRONG` and
`zig build demo` fail, which is how I know the assertion is not vacuous.

### What is still not verified

Four things, all of which need a window: the compositor deciding which surface
a click belongs to and delivering it, the input method attaching to the field
and letting go of it, the timing that turns two clicks into a double-click and
a third into a single one, and the pixels. `zig build window --focus` grew
from 13 steps to 23 and the macOS one from 11 to 20, and neither has been run;
what the two walks above cover is every step of both that is a question about
the trees rather than about the compositor.

## A scroll bar, and the arithmetic scroll bars get wrong

The fourth widget, and the first one that is a **view of something else**. A
button has no value, a check box has its own bit, a text field owns its
document. This owns nothing: where the content is scrolled to lives in
`Style.scroll_y` of the element that clips, because that is what layout reads
when it places the children, and a bar that kept a second copy would be the
two-owners bug this repository already has a scar from. So `metrics` is read
out of the tree every time it is asked, and dragging the thumb calls
`Tree.scrollBy`. A wheel, a key and the bar all move the same number, and
only one of them is the bar.

![the demo's list with a scroll bar down its right edge](docs/demo.png)

### A sibling of the box it scrolls, never a child

`tree.zig` places an out-of-flow child of a scroll box *with* the content, as
CSS does, so that a popover anchored to a row follows the row — and it says
so in a comment that ends "an overlay that should stay put is a sibling of the
scroll box, not a child of it". A bar parented to the box it scrolls would
slide away as the list moved. So `attach` takes the element it scrolls as a
separate argument, and the demo puts the box and the bar in a row together.

That row needs `.align_items = .stretch`, because this engine defaults it to
`.start` where CSS defaults it to `stretch`. Without it the bar comes out with
no length at all, and a track of zero makes every number downstream of it
zero. It was the first thing that went wrong when the tests were written, so
it is in the widget's own doc comment.

### The thumb is not `offset / content` of the way down

It is `offset / range` of the way down **the travel**, where the travel is the
track minus the thumb's own length. Getting that wrong gives a thumb that runs
out of the bottom of its own groove at the end of the document — the classic
version of this bug, and one that only shows at the very end of a scroll,
where a casual test does not look. `Metrics.offsetAt` is the exact inverse, so
a drag and the redraw after it agree.

A minimum thumb length is what stops those two being simple proportions of
each other, and in the limit it eats the whole track. `travel == 0` is then a
drag that must do *nothing* — not one that divides by zero, and not one that
reads `offsetAt(0)` and throws the content to the top.

### The check that did not check, and what fixed it

`zig build demo` walks the bar over the list this interface actually has,
including that at the bottom of the list the thumb's far edge is the track's
far edge, in the metrics *and* in the element bounds layout produced.

Then I wrote the naive formula into `metricsOf` to see the walk fail, and
**every line still said ok**. The reason is worth keeping: twenty rows give a
thumb about a third of the track, well clear of the minimum — and while the
minimum is not binding, `travel * offset / range` and `track * offset /
content` are algebraically the same number. The walk was not wrong, it just
could not tell them apart on this list. The unit tests caught it, because one
of them scrolls a 5 000-unit document.

So the walk gained a last step that uses the real track length from layout
with content long enough to hold the thumb at its minimum. With that, the
naive formula makes two lines say `WRONG` and `zig build demo` exit with an
error. That is checked, not assumed, and it is the second time in this
repository that an assertion needed to be watched failing before it was worth
anything.

### Deliberately not an accessibility node, until there was something behind it

AT-SPI's `scroll bar` role is only useful with the value interface behind it:
a screen reader asks a scroll bar for its minimum, maximum and current value.
For as long as this toolkit had no value interface the bar was deliberately
not a node, because one announced as a scroll bar and then silent when asked
anything is worse than none. There is one now — see the chapter on it below.

### Pointer capture, which turned out to be a shape this code already had

Once the thumb is taken hold of, every move and the release belong to the bar
even when the pointer has wandered off it, out of the list and over the text
field. The obvious design is a capture target the event loop owns and routes
to. This codebase already answers it differently and better: **the widget
keeps the gesture and the loop offers it everything.** `TextField.drag`
returns an empty result when it holds no gesture; `ScrollBar.drag` returns
zero when it holds no grab. Two widgets can be mid-gesture without the loop
arbitrating, and neither has to be told it lost.

So a `.dragged` is routed by asking the bar whether it is holding something,
and only a `.down` is routed by asking the scene what is underneath. Routing
drags by the hit test is the bug this prevents, and it is the one-line change
that makes three steps of the walk say `WRONG`.

The routing itself is in `demo.zig`, not in the two window demos, so that both
of them and the walk drive the *same function*. That is the gap named in
[the focus chapter](#the-pointer-half-and-both-platforms-rules-also-with-no-window)
— that a walk checks the behaviour a script claims but not the script's own
driving code — closed for this piece at least:

```
  a press on the thumb is taken by the bar               -- ok
  and the bar is now holding it                          -- ok
  the point dragged to is not on the bar at all          -- ok
  but the drag still belongs to the bar                  -- ok
  the list scrolled while the pointer was off the bar    -- ok
  and the field under the pointer selected nothing       -- ok
  the release off the bar is the bar's too               -- ok
  which lets go                                          -- ok
  and the next move is no longer the bar's               -- ok
  a press on the groove is the bar's as well             -- ok
  it grabs nothing                                       -- ok
  and pages down by one viewport, clamped to the end     -- ok
  a press nowhere near it is not the bar's               -- ok
```

The fifth and sixth lines are the pair worth having: the pointer is over the
text field, the list scrolls anyway, and the field selects nothing. Getting
the first of those needed the list scrolled to the end first — the only thing
far from the bar and still in the window is the field, which is *above* the
list, so the drag goes up and a list already at the top has nowhere to go.
That cost one `WRONG` line before it was noticed, which is the walk earning
its place.

### And on a Mac, no platform change was needed

The macOS pointer hook returns nothing, so the text target still sees a press
after the application has. That looked like a reason to give the hook a
"consumed" return — an API change written blind for a platform this machine
cannot run. Reading what already happens says otherwise: `mouseDown` asks the
field where the point is **unclamped** and returns early when it is outside,
so a press on the bar sets no gesture, and `mouseDragged` does nothing without
one. The field declines it by itself. The hook stays as it is.

## A radio group, and the thing the focus layer did not know

The fifth widget, and the first one that is *several controls that only make
sense together*. A check box is a bit; this is a bit that unsets its siblings.
That difference is the whole widget — and it is also why `focus.zig` had to
learn something new.

![the sidebar's radio group: three choices with the middle one chosen](docs/demo.png)

### A run of them is one Tab stop, with the arrows inside it

Tabbing through five choices to get past them is what every desktop platform
avoids, and this did not. So `takesTab` grew a case: a radio button is a stop
only if it is **the chosen one**, or the first that can take focus when none
is. Tab arrives at the choice the user made, Tab again leaves the group, and
`focus.arrow` moves between the members.

That makes Tab come back to where the user left the group, which falls out of
the same rule rather than being arranged for:

```
  tab       -> radio     chosen=1 -- ok
  down      -> radio     chosen=2 -- ok
  down      -> radio     chosen=0 -- ok     (wraps)
  up        -> radio     chosen=2 -- ok     (wraps back)
  tab       -> field     chosen=2 -- ok
  shift_tab -> radio     chosen=2 -- ok     (the one it was left on)
```

**A group is the nodes of one role under one accessibility parent.** The
alternative is an explicit grouping — HTML's shared `name`, AT-SPI's
`member-of` relations — and this tree already has a parent that means the
same thing, because a node's parent is its nearest registered ancestor in
layout. It does mean an unregistered container makes one group of everything
under it, which is why `radio.Group` registers itself.

`focus.arrow` answers null off a group member, and that is load-bearing: the
window demos ask it *before* giving the key to anything else, and a text field
moves its caret with the same four keys. Null is how the two avoid fighting
over them.

What an arrow *means* is the caller's, as with `activates`. On every desktop
platform an arrow inside a radio group also chooses, so the demos move focus
and then call the same `demo.activate` a press calls, rather than having a
second path that means the same thing.

### It can draw its indicator, unlike the check box

`check_box.zig` carries a long note about not being able to draw a tick: the
renderer has a rounded rectangle and a glyph, and two strokes at an angle are
neither. A radio button is luckier. **A circle is a rounded rectangle** with
the radius at half the side, so the ring and the dot inside it are exactly
what the primitives already draw. Nothing is approximated and nothing depends
on which fonts happen to be installed.

The dot dims when the member is disabled. That one was not found by looking:
it is the same bug a picture found in the check box one commit earlier, and
the lesson travelled.

### Exclusivity has one owner

`Group` holds the members and is the only thing that may change which is
chosen, because "exactly one" is an invariant over all of them and an
invariant with two owners is not an invariant. It allocates nothing — the
caller hands it the storage for its members — so there is no `deinit` to
forget.

`choose` answers with the accessibility states of **both** nodes: the one that
lost it and the one that gained it. On the wire that is one press and two
signals, with a gap where choosing the already-chosen one would have been:

```
member=StateChanged  detail=checked  detail1=0
member=StateChanged  detail=checked  detail1=1
member=StateChanged  detail=checked  detail1=0
member=StateChanged  detail=checked  detail1=1
```

### What a screen reader is told, measured rather than assumed

There is no radio *group* role to send — that was read off the library rather
than recalled: `Atspi.Role` offers `RADIO_BUTTON` (44, "radio button") and
`RADIO_MENU_ITEM`, and nothing else with RADIO or GROUP in the name. A group
is a `panel` of radio buttons, tied together by `member-of` relations.

This chapter used to end by saying that Orca would therefore not say "2 of 3",
because that comes from the relations and none were sent. **That was wrong,
and the next chapter is how it was found out.**

## Asking the screen reader instead of guessing at it

`tools/a11y_capture.sh` watches the bridge's signals with `dbus-monitor`, and
every accessibility claim in this README until now rested on it. That is the
right tool for a state change and the wrong one for everything else: a
signal is all it can see, and a role, a name or a relation is only visible to
a client that **asks**. Nothing had ever asked.

`a11y_probe --hold` keeps the bridge on the bus after its signals instead of
exiting, and `tools/a11y_oracle.py` is the client. It is not a model of what
a screen reader would do — it imports `AXUtilities` out of Orca's installed
package and calls Orca's own code against the live tree. No speech is
started: the utilities are pure functions of what is on the bus.

```
    frame: 'zig-uikit a11y probe'
      entry: 'Gõ được thật'
      button: 'Đồng ý'
      button: 'Để sau'
      check box: 'Tôi đồng ý'
      panel: 'Sắp xếp'
        radio button: 'theo tên'   member-of 3
        radio button: 'theo cỡ'   member-of 3
        radio button: 'theo ngày'   member-of 3

  'theo tên'   checked=True  -> 1 of 3
  'theo cỡ'    checked=False -> 2 of 3
  'theo ngày'  checked=False -> 3 of 3
```

### Orca did not need the relations

The first run of this was against the bridge **before** `member-of` existed,
and it already said "1 of 3", "2 of 3", "3 of 3". Reading
`ax_utilities.py:_get_set_members` says why: the relation is only the first
thing it tries, and the last thing it tries is *all children of the parent
that share this node's role* — which is this toolkit's definition of a group,
arrived at independently and written down two chapters above. Orca was right
about the group because its fallback and this rule happen to be the same
sentence.

So the relations are not what makes "2 of 3" work here. What they change is
who is guessing: a client that reads `member-of` is **told** the grouping,
and a client that infers it from roles is right by agreement. AT-SPI says
group membership goes in that relation, and a toolkit that leaves it out is
relying on one screen reader's last-resort heuristic. It is sent now.

### A set that leaves out its own member is worse than no set

`member-of` includes the node itself. The header's wording — "a grouping
relationship to one or more **other** objects" — says otherwise, and the
clients require it; Orca names this relation as the single exception to its
rule against self-reference, in `ax_utilities_relation.py`:

```python
# We want to avoid self-referential relationships.
type_includes_object = [Atspi.RelationType.MEMBER_OF]
```

That is not a matter of taste, which the oracle shows by sending it the other
way. Orca answers "which of the set is this" with `members.index(obj)`, so a
set without the object is a set the object is not in:

| what the bridge sent | what Orca says |
| --- | --- |
| the set, node included | `1 of 3`  `2 of 3`  `3 of 3` |
| the set, node excluded | **nothing**, then `1 of 2`, `2 of 2` |

The first radio drops out of the count entirely — position −1, and Orca says
nothing at all. The other two are worse than silent: they are confidently
wrong, and wrong in a way that depends on query order, because Orca caches
the member list per *container* and whichever member was asked about first
decides what the rest are told. Sending no relation at all was better than
sending that one.

### Not a group: two buttons

`isOneOfAGroup` is what keeps "Đồng ý" and "Để sau" out of this. They are two
nodes of one role under one parent, which is the whole of the group rule, and
they are not a group — there is nothing to be 1 of 2 of. The oracle checks it
from the outside (only the three radios report a relation) and a unit test
checks it from the inside, because the role gate is one `if` and removing it
is a silent two-line diff.

Nothing is stored for any of this. The relation is read off the tree on every
`GetRelationSet`, like the names and the bounds: a relation cached through a
rebuild would tie a node to a sibling that no longer exists.

### Membership is not navigation

A disabled member stays in the set. `focus.arrow` steps over it, because an
arrow should not land on a choice nobody can take; the set keeps it, because
"2 of 3" has to stay 3 when the middle choice is greyed out. The choice still
exists. Orca's own fallback counts the same way, so the two agree whichever
path a client takes.

That is one rule with the filter on for one question and off for the other,
which is exactly the kind of difference that survives review and fails in
use, so it has a test of its own.

## The value interface, and a scroll past the end that it found

A value is the one thing a screen reader cannot infer: a role can be guessed
at from a shape, a group from siblings, but how far down a list is scrolled
exists nowhere but in the application. `scroll_bar.zig` had said for four
widgets' worth of history that the bar was *deliberately* not an
accessibility node, because a node announced as a scroll bar and then silent
when asked its value is worse than none. It is a node now.

`org.a11y.atspi.Value` is five properties and no methods — `MinimumValue`,
`MaximumValue`, `MinimumIncrement`, `Text` and a `readwrite` `CurrentValue`
— read off at-spi2-core's `Value.xml` rather than recalled, and answered in
`handleProps` with the rest of the properties rather than in a handler of its
own. What the oracle reads back:

```
  scroll bar 'Danh sách': min=0.0 max=300.0 cur=120.0 step=1.0
      value text='120'  percent=40
```

### The value is an element, not a number

`access.ValueSource` holds the *scrolled element*, and `valueOf` reads the
offset out of layout on every call. That is the same decision as the bounds
and the names, and for a sharper reason here: a number copied into the
accessibility tree is a screen reader told where the list used to be, and
there is no `setValue` anyone can forget to call because there is nothing to
set.

`min` is zero, and that is not only because a scroll offset starts there.
Orca computes a percentage as `value / (max - min)` and **never subtracts the
minimum** (`ax_value.py`), so a value interface with a non-zero minimum is
one a screen reader reads wrong. Sent with `min = 50` on a bar at 120 of 300,
Orca answers 48% — where the honest fraction is 28% and the right answer is
40%. A slider that needs a real minimum will have to live with that; a scroll
bar does not.

`MinimumIncrement` is one layout unit, because the offset is a float and the
bar's arithmetic has no quantum. How far a wheel notch scrolls is the
application's business, and a bar whose increment claimed otherwise would be
telling a screen reader something only the caller knows.

`Text` is empty on purpose. Orca speaks a scroll bar's `Text` *and* a
percentage it works out itself, so anything there is said twice — and the
only thing worth saying about a scroll bar is that percentage. Empty leaves
Orca formatting the raw offset, which is what GTK does too: gnome-shell's
volume slider came back as `'0.2195281982421875'`, which is Orca's own
fallback formatting of a value with no text.

### Two falsifications, and a signal Orca throws away

Not advertising the interface in `GetInterfaces` makes the whole thing
invisible — the properties are still answered and nothing ever asks, because
`AXObject.supports_value` is a lookup in that list. The oracle says
`0 objects carry the value interface`, which is what the bug would look like.

`valueChanged` emits `PropertyChange` with the detail `accessible-value`,
ATK's spelling, carrying the new value as a double:

```
member=PropertyChange
   string "accessible-value"
   int32 0
   int32 0
   variant       double 120
```

**Orca will throw that away**, and that is measured rather than feared:
`scripts/default.py:_on_value_changed` drops a value change whose source is
not the locus of focus, and a scroll bar is not a Tab stop on any desktop.
It is sent anyway because it is what the interface specifies and Orca is not
the only client — and because it is the *interface* and not the signal that
makes the position readable: Orca re-reads the value every time it presents
the object.

What a client cannot do is scroll. `CurrentValue` is `readwrite` in the
interface and this answers `PropertyReadOnly`, because the bridge holds the
layout tree as `*const` by design, and a client writing through it would be
the application's own tree mutated from inside a libdbus callback, possibly
mid-layout. An error is the honest answer; a screen reader told the scroll
worked while nothing moved is not.

### What it found: two scrolls in one frame could pass the end

Asking the same question twice is how this got interesting. The probe printed
the bar's range as 300 and the oracle read 420 back off the bus, and only one
of them could be right.

`scrollExtent` reconstructs the content's length from where the children
*are*, so it adds back the scroll offset they were placed with. It was
reading `style.scroll_y` — the offset that has been *asked for*. A scroll
writes that and marks layout dirty; the children do not move until layout
runs. So between a scroll and the next layout the content measured one scroll
too long, and the clamp in `scrollBy` was against a maximum that did not
exist:

```
true range after layout: 300
first scroll moved 50, scroll_y 50
second scroll moved 300, scroll_y 350  (range says 650)
after a layout: scroll_y 350, range 300
```

350 of 300. The box sits 50 units past the end of its own content and stays
there until something scrolls it again. Two pointer events in one frame are
enough, and a drag delivers several — so this was reachable by dragging a
thumb quickly, which is exactly the kind of thing a test that scrolls once
per layout will never see.

The fix is to record the offset the children were actually placed with,
`placed_scroll_x`/`placed_scroll_y`, written where layout places them and
read by `scrollExtent`. The second scroll then moves 250 and stops at 300.

It is a pre-existing bug, and the accessibility work found it only because
the value interface was the first thing that ever asked the layout engine for
a scroll range it had already answered elsewhere. That is also why
`Tree.scrollRange` now exists: the arithmetic was written twice, in
`scrollBy` and in `metricsOf`, and a third copy was about to be written here.
A test asserts the two surviving computations give the same number, with
padding on the box, where an off-by-padding would show.

## The other axis, and the two bits that tell two bars apart

`ValueSource` was written with both axes in it and only one of them was ever
constructed. `.scroll_x` and the `.horizontal` arm of `ScrollBar.attach`
compiled, were covered by no run, and said nothing about whether they
worked — which is the kind of code that is a claim rather than a feature.
The probe's list is wider than its box now as well as taller, with a bar on
each side of it, and the two of them have the same role and the same name on
purpose:

```
scroll bar: 0 of 0..300, step 1
horizontal bar: 0 of 0..120
scrolled sideways to 60; the vertical bar still says 120
```

One scroll position, two bars, two different numbers. A copy of the offset
anywhere would have let them agree wrongly; neither holds one, so neither
can.

### A client could not tell them apart

Asking the oracle what Orca makes of the pair found the hole that matters.
AT-SPI has **one** `scroll bar` role. Which way a bar runs is a *state* —
`horizontal` at 14 and `vertical` at 29, read off `Atspi.StateType`, both
names verbatim in `libatspi.so.0` like the six already sent. Nothing here
sent either, so:

```
  scroll bar 'Danh sách': min=0.0 max=300.0 cur=120.0
      Orca calls it 'scroll bar'  horizontal=False vertical=False
```

That is not a cosmetic gap. Orca's spoken role name for anything carrying a
value is a dispatch on exactly those two states
(`ax_utilities_role.py:_get_value_role_name`), and with neither it falls
through to the plain role name. Two bars on screen, both announced "scroll
bar", both with a percentage, and nothing in the tree saying which is which.

With the states sent, the same two objects, through the same code:

```
  scroll bar 'Danh sách': min=0.0 max=300.0 cur=120.0
      Orca calls it 'vertical scroll bar'    horizontal=False vertical=True
  scroll bar 'Danh sách': min=0.0 max=120.0 cur=60.0
      Orca calls it 'horizontal scroll bar'  horizontal=True  vertical=False
```

### The axis is not a field

There is no new bit in `access.State` for this. A bar reading `scroll_y` is
vertical *by construction*, so `statesOf` reads the axis off the value
source:

```zig
    if (node.role == .scroll_bar) if (node.value) |v| switch (v) {
        .scroll_y => s = s.with(.vertical),
        .scroll_x => s = s.with(.horizontal),
    };
```

A field saying which way the bar runs would be a second owner of a fact the
value source already holds, and the two could disagree — which is the bug
`src/scroll_bar.zig` is written around twice over already, once for the
offset and once for the thumb. Here it would be a bar that scrolls sideways
and announces itself as vertical, and nothing on screen would look wrong.

Gated on the role for the reason `checked` is: AT-SPI's header names scroll
bars, sliders, separators and vertically-flowing text as what this state is
about, and a `scroll pane` holds both axes at once, so a pane claiming to
run one way would be a claim neither of its bars made.

Swapping the two arms was tried, and Orca duly called the 300-unit bar
horizontal. Gating on the wrong role was tried, and both bars went back to
"scroll bar". The unit test fails all three ways — swapped, ungated, and
with `vertical` added to `announced`, which it must not be: a bar does not
change axis, so the two states are reported inside a `StateSet` and never as
a signal, and `changeName` has no case for either. The demo's windowless
walk gained a line asserting the real window's bar says vertical and not
horizontal; wiring it to the wrong axis turns that line `WRONG`.

### What this did not do

**macOS gets nothing.** AppKit's equivalent is `accessibilityOrientation`,
which returns an `NSAccessibilityOrientation` — an *integer*, and the
integer is not readable from this machine. `check-macos` compiles the macOS
sources without an SDK, so there is no header here to read it out of, and
the role names already written (`AXScrollBar`, `AXRow`) are strings that can
be checked by name in a way an enum value cannot. Guessing it would put a
number on the wire that nothing here can falsify, which is the one thing
this file is not for. It stays unwritten and named.

## Asking what Orca would *say*, and a relation that is right for the wrong reason

`tools/a11y_oracle.py` asks Orca's utilities what they **compute**: a role, a
position in a set, a value, a state. There is one more step after that, and
it is the one a blind user actually meets — the `SpeechGenerator`, which
turns all of it into a sentence, in an order. A tree whose every part is
right can still be read out wrongly, and nothing short of running that
generator says so.

`tools/a11y_speech.py` runs it. Orca's own `SpeechGenerator`, against the
live tree; the only thing built by hand is the `SpeechGeneratorContext` a
running Orca would have supplied, and it is built from the dataclass's own
field list so that a field added by a future Orca is a missing-argument error
here rather than a quietly different answer. Voices and pauses are dropped,
because they are not words.

Everything the last several chapters built, in sentences, off the running
window:

```
  Tôi đồng ý check box checked
  Đồng ý button
  Trang chủ not selected 1 of 9
  Tài liệu 3 of 9
  Sắp xếp theo tên not selected radio button
  Hàng thứ 1 — tiếng Việt đã được tạo hình, 37 KB, 12 tháng 11, 07:00 1 of 20
  Danh sách vertical scroll bar 0 0 percent.
  Danh sách horizontal scroll bar 0 0 percent.
```

`Tài liệu 3 of 9` with no word about selection, where the eight others say
"not selected", is the `selectable` chapter arriving as sound. So is each
bar's axis, and the row's third column, and the list's twenty.

The radio button with no `1 of 3` after it is not the relation failing: Orca
speaks a radio's position only for the **focused** one, and nothing here is
focused. Measured later; see "A radio button's position" below.

### The claim that was read and not run

The chapter above ended: *the group's label goes unsent as a relation —
reading `_generate_radio_button_group` says Orca falls back to walking up for
the nearest named panel, but that is reading the code, not running it.*

Run, it is true. Orca's generator walks up from each radio button, finds a
`panel` named "Sắp xếp", and says `Sắp xếp theo tên selected radio button`.
The fallback works, and it has always worked.

### So the relation is sent for a different reason, and points somewhere surprising

The walk works here by agreement rather than by being told, which is the same
argument `member-of` was sent under. It also works only by a coincidence this
tree is one edit away from losing: Orca's walk **stops at a `list`**
(`generator.py`, `if AXUtilities.is_list(parent): break`), and the sidebar
that holds this group is a `list`. The group's panel is found because it is
the first ancestor; give the group no name and the next step up ends the
search with nothing.

The obvious target is wrong, and only running the generator shows it. Pointed
at a label beside the buttons — the drawn "Sắp xếp" a sighted user reads —
Orca says:

```
  Gõ được thật Gõ được thật theo tên selected radio button
```

The label twice. Orca reads this relation **twice with different rules**:
`get_is_labelled_by` drops targets that are ancestors of the object *by
default*, and that default is what the button's own name is built from;
`_generate_radio_button_group` asks again with `exclude_ancestors=False` to
find the group's. So a target beside the button is both its name and its
group's label, and a target *above* it is only the group's.

The relation therefore points at the **group**, which is an ancestor:

```
  Sắp xếp theo tên selected radio button
      group label ['Sắp xếp']  labelled-by all=['Sắp xếp'] not-ancestors=[]
```

`all` and `not-ancestors` are both printed for exactly this reason. A tool
that printed one of them would have hidden the thing worth knowing — and the
first version of it printed the default, which says `nothing` about a
relation that is there.

Three ways of getting it wrong fail the unit test: no relation, a relation
pointing at the button itself, and a group whose name is one of the captions
(which Orca discards, `if name and name != AXObject.get_name(obj)`). The
demo's windowless walk checks both halves — that every button says what
labels it, and that what labels it is above it — because the second half is
the one that is invisible in a tree dump.

## A bar you can see and drag, on the other axis

The chapter above ended by saying no rendered image here showed a horizontal
bar, and that giving the window demo real horizontal overflow would move
every pixel the `--focus` scripts and the GPU diff are written against. This
is that.

![the demo's file list, scrolled to its right edge, showing a date column and
the thumb at the end of its track](docs/demo-scrolled.png)

The list's rows are 844 units wide in a 636-unit viewport, and the width is
not arbitrary: the name and the size end exactly at the right edge, and the
date after them is the part you scroll to. That is a file list's shape, and
it is the reason a horizontal bar exists at all — not an empty gutter added
so a widget would have something to do.

The row's accessible name is all three: `'Hàng thứ 1 — tiếng Việt đã được
tạo hình, 37 KB, 12 tháng 11, 07:00'`. A screen reader reads what the row
says, not what happens to be on screen, so the column the bar exists to
reach is in the name whether or not anything has scrolled.

### Two bars over one box, which is what the states were for

The previous commit sent `horizontal` and `vertical` because AT-SPI has one
`scroll bar` role and a client could not otherwise tell two bars apart. There
were not two bars. There are now, over the same element, with the same role
**and the same name**, so the states are the only thing between them.
Measured on the running window through Orca's own code:

```
2 objects carry the value interface; what Orca reads:
  scroll bar 'Danh sách': min=0.0 max=436.86 cur=0.0
      Orca calls it 'vertical scroll bar'    horizontal=False vertical=True
  scroll bar 'Danh sách': min=0.0 max=208.0 cur=0.0
      Orca calls it 'horizontal scroll bar'  horizontal=True  vertical=False
```

208 is 844 − 636, which is the arithmetic in the paragraph above arriving on
a bus. The tree is 135 nodes, up from 114, and the `scroll pane` now holds
three children rather than two:

```
    scroll pane: ''
      list: 'Danh sách'
      scroll bar: 'Danh sách'
      scroll bar: 'Danh sách'
```

The pane moved up a level for that — it was registered on the row holding the
box and the vertical bar, and the horizontal one is not in that row. The
windowless walk has a line for it, because registration order *is* the tree
and nothing else would have failed.

### The corner belongs to neither of them

`attach` gives a horizontal bar `grow = 1`, so dropped straight into the
column it ran the full width — under the vertical bar's track, where the two
overlap. Measured rather than noticed by eye: the track came out 668 wide
against the list's 652.

It gets a row of its own with an empty square after it. That is what every
toolkit that draws both bars does, and here it also makes the routing
trivial: the two never overlap, so at most one of them contains the element
under the pointer and the order the loop offers them in cannot matter. A
check presses the corner and requires that neither bar takes it.

### The axis is decided once, where it is a field

`pointerToBar` used to end a press on the groove with `t.scrollBy(list_panel,
0, page)`. With two bars that line has to ask which of `scrollBy`'s two
arguments to move, and a caller that got it the wrong way round would page
the list sideways with nothing looking broken until it did. So `ScrollBar`
grew `page`, beside `drag`, which does the scroll on its own axis; the demo
calls it and decides nothing.

`pageFrom` stays, because it is the same question without the scroll and four
tests read it. That is also how `page` was found to be covered by nothing:
breaking its horizontal arm passed all 323 tests. It has its own test now,
and breaking the arm fails it.

### Both directions through the same assertions

`ScrollBar`'s test harness built a vertical bar and nothing else, which is
what left the horizontal arm compiled and unrun for four widgets' worth of
history. It is built transposed now and every test runs over both axes, so a
horizontal bar is not a weaker copy of those tests but those tests.

Three of the four ways to break the horizontal arm were already caught by
that change alone — `drag` moving `y`, `metrics` reading the wrong extent,
`along` taking the wrong coordinate. The fourth was `page`, which nothing
called.

The demo's walk gains the part the unit tests cannot have: the routing with
two bars to choose between. A press on the horizontal thumb is taken *by it*
and not by the vertical one; dragging it moves `scroll_x` and leaves
`scroll_y` alone to within a hundredth; a press on its groove pages by one
viewport **width**, which is not the same number as the height and would pass
any check that only asked whether something moved.

### What this cost, and what it did not

The images in `docs/` are drawn again. A line in the list of what is not done
said they still showed full hinting and were deliberately left alone, because
they are drawn differently on each machine anyway — that was a reasoned call
about a *rendering* change, and a layout change is a different matter: an
interface that no longer exists is not a screenshot of anything. So they are
current, and they now carry this machine's fontconfig (slight hinting, RGB
subpixel) along with the bar. That line is corrected where it stands.

The Tab order did not move: neither bar is a stop, and the twenty date labels
are static text. `--focus` walks the same four controls in the same order,
and the GPU still agrees with the software reference to within one unit of
255 over all 504 000 pixels.

## Forty labels in a row, and the shape that makes them a list

Pointing the oracle at the window demo rather than the probe answered a
question nobody had asked: **the accessibility tree was flat.** Eighty nodes,
and almost every one of them a direct child of the window.

```
    frame: 'zig-uikit demo'
      label: 'Trang chủ'
      ...
      label: 'Hàng thứ 1 — tiếng Việt đã được tạo hình'
      label: '37 KB'
      label: 'Hàng thứ 2 — tiếng Việt đã được tạo hình'
      label: '74 KB'
```

Every row's text was there — `label()` registers each one, so nothing was
*missing*. What was missing was any statement that two of those forty labels
are one row, that there are twenty rows, or that they scroll. A screen reader
read forty labels in a row.

### The shape AT-SPI asks for

A scrolled view is a `scroll pane` holding the content and its bars; the
content is a `list` of `list item`s. Three roles, read off the library with
the rest — `scroll pane` is 49, `list` 31, `list item` 32 — and the shape
falls out of the layout that was already there:

```
    scroll pane: ''
      list: 'Danh sách'
        list item: 'Hàng thứ 1 — tiếng Việt đã được tạo hình, 37 KB'
          label: 'Hàng thứ 1 — tiếng Việt đã được tạo hình'
          label: '37 KB'
        ...
      scroll bar: 'Danh sách'
```

The pane is registered on the **row** that holds the box and the bar, not on
the box that clips — that is the element with both of them under it, and it
is why the bar stops belonging to nothing. Last commit's chapter left the
bar's accessibility parent as "whatever registered ancestor it happens to
have"; the pane is the answer.

An item's name is the whole row, both labels: `"Hàng thứ 3 …, 111 KB"`. The
labels stay nodes underneath it, as a GTK row's children do, so flat review
can still reach either half — what changed is that there is now something
above them that can be counted. Orca, asked through its own code:

```
  'Hàng thứ 3 — tiếng Việt đã được tạo hình, 111 KB'  -> 3 of 20
```

### Registration order *is* the tree

A node's parent is its nearest already-registered ancestor. That makes the
order of the `register` calls in `demo.build` the shape of the tree — and
moving one of them silently reparents a subtree, with nothing failing, no
test going red and not a pixel different.

So `zig build demo` now checks the shape, with no bus and no window:

```
  the clipped box is a `list`                             -- ok
  whose parent is a `scroll pane`                         -- ok
  and whose other child is the scroll bar                 -- ok
  with one `list item` per row                            -- ok
  each named with everything the row says                 -- ok
  whose own labels hang under it, not under the window    -- ok
  and no row of it claims to be selectable                -- ok
  the sidebar is a `list` of its nine places              -- ok
  every one of them selectable                            -- ok
  and exactly one selected                                -- ok
  the popover is a group of its own                       -- ok
  with its heading, paragraphs and controls inside it     -- ok
```

Registering the list *after* its rows — one line moved — turns two of those
`WRONG`: the rows end up as the window's children again and the list ends up
empty. Dropping the pane turns one `WRONG`, and the interesting part is
which one: "whose other child is the scroll bar" stays `ok`, because the list
and the bar land under the same wrong parent and the *relationship* survives
while the *role* does not. Two checks that look redundant are not.

### The other half of the flat tree, and a bit for being chosen

The same measurement that found the list indicted the rest of the tree, and
the last commit fixed only the list. Nine sidebar labels were still direct
children of the window, with nothing saying that one of them is where you
are — and the popover's heading, two paragraphs, check box and button were in
that same flat run, beside the sidebar they cover.

The sidebar is a `list` of nine places. What it needed that the file list did
not is a way to say which one is current, and `access.State` had no bit for
it. It has two now, and the pair is the point:

```zig
    selectable: bool = false,
    selected: bool = false,
```

Not derived from the role. A list of files to read and a list of places to go
are both `list_item`, and only the second has a selection — and the cost of
being generous is measurable, because of how AT-SPI says this. Orca announces
a selection **by its absence**: `_generate_state_unselected` says "not
selected" for a selectable item that is not selected, and says *nothing* for
the one that is. So the state that speaks is `selectable`, and marking the
twenty file rows selectable would have a screen reader say "not selected"
twenty times about a list with no current file.

Through Orca's own code, the contrast those two bits buy:

```
  'Trang chủ'  -> 1 of 9  (Orca: not selected)
  'Dự án'      -> 2 of 9  (Orca: not selected)
  'Tài liệu'   -> 3 of 9  SELECTED
  ...
  'Hàng thứ 1 — tiếng Việt đã được tạo hình, 37 KB'  -> 1 of 20
```

Twenty rows and not a word about selection, nine rows where exactly one is
the answer. `selected = 23` and `selectable = 22` were read off the library,
and `"selected"` appears verbatim in `libatspi.so.0`, like the six state
names that were already sent.

`statesOf` reports the pair only for `list_item`, and only when `selectable`
is set — the same discipline `checkable`/`checked` has, so a stray bit on a
label cannot reach the bus. Each half of that is a test, and each test fails
when its half is removed: reporting `selectable` for any role, reporting
`selected` without it, or leaving `selected` out of the announced list.

Moving a selection is then one signal on each of two rows — the one that lost
it and the one that gained it — which is the shape `radio.Group.choose`
already had.

### Where the tree's shape is layout's, and AT-SPI wants another

The popover is a group now, so its contents hang under it rather than beside
the sidebar. That matters more for a popover than for anything else on
screen: a sighted user is told it is one thing by its shadow, and a screen
reader was being told nothing at all.

But it is a child of the **selected row**, because that is where it is in
layout — out of flow, anchored to the row, so the row is its nearest
registered ancestor. AT-SPI wants a popup to be a sibling with a `popup-for`
relation (15) to what it belongs to. Those are different shapes, and this
tree can only express the first: a node's parent *is* its nearest registered
ancestor, which is what makes registration order the tree and what makes the
whole thing impossible to get subtly out of step with the layout. A popover
is the first thing that wants out of that, and it is named here rather than
worked around.

~~named here rather than worked around~~ Worked around since, with one
documented escape hatch and a rewritten Tab walk — see "A popup where AT-SPI
wants it" below. The sibling shape is what bought back the nine words this
one was costing; the relation, which was already being sent, bought none.

### A lie the client requires

Six of the probe's eight rows are scrolled out of sight, and all eight tell a
client they are `showing`. The bridge does not know what is clipped: that
state is unconditional. It is worth knowing what the truth would cost, so the
truth was sent, and it costs the list:

| role sent | `showing` on a clipped row | what Orca says |
| --- | --- | --- |
| `list` (31) | true for all — what is sent | `1 of 8` … `8 of 8` |
| `list` (31) | truthful | `1 of 2`, `2 of 2`, then **nothing** |
| `list box` (98) | truthful | `1 of 8` … `8 of 8` |

Orca filters a set's members by `showing` unless they are inside a combo box
or a **list box**, which AT-SPI numbers separately at 98. So a twenty-row
list that told the truth about what is on screen would become a two-row list,
and six rows would get no position at all — not a wrong number, no number.

Two ways to be right, then, and the second one is honest about both the state
and the count. It is not taken, because `list box` means a list you *select*
from in AT-SPI and this list is not one: it would be lying about the role to
tell the truth about the state. What is written down instead is the
consequence — if clipping ever does reach the state set, the role has to
become `list box` in the same commit, or the list shrinks to what fits.

The cost is real and was measured again later. It is, however, the rows'
cost alone: "`showing`, told where it costs nothing" tells the truth
everywhere else and keeps a list's rows `showing`. The count stays whole.

### What a screen reader is still not told

~~The group's *label* goes unsent as a relation… it is not measured.~~
Measured, and sent — see "Asking what Orca would *say*" below. The fallback
turned out to work, and the relation is sent for a different reason than the
one that was guessed at.

~~`popup-for` on the popover, for the reason two chapters up: the relation and
the shape it implies are one piece of work, not two.~~ Both done — and they
were one piece of work, in that the relation alone measured as changing
nothing.

Neither list takes focus, so their items are not a Tab stop and the arrow
keys do not move between them — the sidebar's selection is something a screen
reader can read and not something a keyboard can change. `isOneOfAGroup`
says `false` for `list_item` for that reason and names it: a role claiming to
be one Tab stop while being none would be a Tab order that disagrees with
itself. The radio group is the shape this will take when something does focus
a list.

### What is not verified

The macOS `--focus` script, now 26 steps and still never run. The Linux one,
now 29, has since been run every way there is here: direct, over VNC, through
sway's virtual pointer and keyboard at five scales, and with its keys through
a GNOME session's input method. Adding a Tab stop moved both scripts, and the
windowless walk is what noticed — one line said `WRONG` the moment the group
was built, before anything else had been touched, which is the whole reason
that walk exists.

One macOS-specific doubt worth writing down: with a radio focused the field is
not the text target, so an arrow should arrive as an ordinary key the way
Space already does with the button focused. That is reasoning from the code,
not a measurement, and the macOS script has never been run.

## A popup where AT-SPI wants it, and the nine words that cost

Two chapters ago the popover's shape was named as wrong and left that way:
its accessibility parent was the row it is anchored to, because that is
where layout puts it, and AT-SPI wants a popup to be a **sibling** with a
`popup-for` relation back to its anchor. This is that piece of work. It is
one piece and not two, because the relation on its own turns out to change
nothing at all.

### The nine words a Tab was costing

What a blind user hears when Tab leaves the text field for the check box is
`generate_context` plus `generate_speech`, in that order, and the first of
those reads the new object's ancestors. Run against the real window, with
the popover under the row:

```
context: ['Điều hướng', 'List with 9 items', 'Tài liệu',
          'Thư mục này nằm trong hộp cuộn nhưng vẫn vẽ được ra ngoài.', …, 'panel']
```

`Điều hướng` is the navigation sidebar and `List with 9 items` is its size.
Neither has anything to do with the check box; they are there because the
check box was, transitively, inside a list item. Hung at the window instead:

```
context: ['Tài liệu',
          'Thư mục này nằm trong hộp cuộn nhưng vẫn vẽ được ra ngoài.', …, 'panel']
```

The sidebar and its count are gone and the popover's own name is first. Both
readings are `orca.speech_generator.SpeechGenerator.generate_context` on the
running window, not a model of it — the measurement is in
`tools/a11y_speech.py`'s generator, with the `priorObj` a Tab from the field
would supply.

### The relation was already there, and changed nothing

The honest version of the before/after above is that `popup-for` was sent in
*both* runs. Only the parent differed:

```
before   parent : list item 'Tài liệu'     relations: 1  type 15 -> [('list item', 'Tài liệu')]
after    parent : frame 'zig-uikit demo'   relations: 1  type 15 -> [('list item', 'Tài liệu')]
```

So the relation is not what bought those nine words back. Orca reads
`popup-for` in exactly one place — `scripts/toolkits/gtk/script.py`'s
`_on_showing_changed` — and that is a *GTK* script, which a toolkit answering
to its own name does not get. The relation is sent because it is what the
protocol asks for and because a client that is not Orca may read it, and it
is documented in `src/a11y.zig` as read by nobody here. What changed what
Orca says is the popup's **place in the tree**.

### One escape hatch, and what it may be used for

A node's parent is its nearest registered ancestor in layout. That rule is
what makes registration order the tree and what makes the tree impossible to
get quietly out of step with the thing on screen, so breaking it needed a
reason rather than a convenience. `access.Info.parent` is the one way out,
it asserts the node it names exists, and its doc comment says what it is
for: a popup is anchored to the control that opened it and belongs beside it,
not beneath it. Nothing else in the demo uses it.

### Registration order *is* the Tab order — now literally

`focus.next` walked the accessibility tree depth-first. That equals
registration order only while the tree's shape is layout's, which is exactly
the invariant the escape hatch breaks, and the demo's windowless walk said so
before anything else did: the popover was reparented, nothing else was
touched, and the line that checks the Tab order said `WRONG` on the next run.
The check box and the button live inside the popover, so moving it moved them
in the walk and not on screen.

`next` iterates node ids instead, `0..at.len()`, skipping the dead ones. The
README has claimed registration order is focus order since the second widget;
it is now true by construction rather than by the two orders happening to
agree. Two tests hold it: one puts a popup at the root and checks it keeps its
place between its neighbours, and one builds a tree whose shape and whose id
order disagree. Restoring the depth-first walk fails the second — `326/327`
— which is the only reason to believe it is a test.

### What this did not do

~~Nothing was done about the sidebar itself, and tabbing into the radio group
still says `Điều hướng List with 9 items Sắp xếp panel …`~~ Done in the next
chapter, which is also where the reason an *unnamed* ancestor costs nothing is
measured. The sidebar was registered as a `list` and also held a label and the
radio group, which is a shape no screen reader should be asked to read.

`popup-for` has no macOS counterpart here. AppKit does not model a popup that
way at all, and the adapter is still never told about a state change, which is
a bigger hole than this one.

## A list that holds only its items, and the excuse a panel has

The chapter above ends by naming a demo bug: the sidebar was registered as a
`list` called "Điều hướng" and it also held a heading and the radio group, so
tabbing into a radio read the list out first. Measured, with Orca's generator
and the `priorObj` a Tab from the button supplies:

```
before:  Điều hướng List with 9 items Sắp xếp panel Sắp xếp theo tên not selected radio button
after:   Sắp xếp panel Sắp xếp theo tên not selected radio button
```

The fix is one element: a column that holds nothing but the nine rows, with
the `list` on that instead of on the sidebar. 250 elements became 251 and
`docs/demo.png` is byte-identical — same md5 before and after — because an
unstyled column with the gap its parent already had lays out to nothing.

### Why a list and not the sidebar, in Orca's words

An ancestor is not always spoken. `speech_generator.py`'s
`_generate_ancestors` walks up from the new object and skips a parent when
`AXUtilities.is_layout_only(parent)`, and for a panel that predicate's own
reason string is `"lacks name, description, and relations"`. So an unnamed
panel in the chain is free.

Falsified rather than assumed: the sidebar was registered as an unnamed
`group` — a real node, on the bus, in the chain between the radio and the
frame — and Orca said the *same sentence*, to the word. It is left
unregistered anyway, because a node nobody reads is still a node the bridge
serialises.

A `list` has no such excuse. It is not a panel, it is not in `skip_roles`, and
it is in `present_once = [BLOCK_QUOTE, LIST]`, which is the list of roles
Orca announces *with their size* on the way past. A `list` is therefore read
out every time anything inside it is read, and the count it gives is the
number of its children — which, before this, was nine rows plus a heading
plus a radio group, counted as nine items because the heading and the group
had no `list_item` role to be counted as. Wrong by two in a number nobody
could see.

### A check for the class, not the instance

The demo's windowless walk gained the invariant instead of the instance:
every node with `role == .list` has nothing but `list_item` children,
across the whole tree, both lists. Falsified by putting the `list` back on
the sidebar — one line said `WRONG`, which is the only reason to believe the
other 91 mean anything.

~~The toolkit does not enforce it, and that is deliberate for now: there is no
list widget yet, so there is no single place that could.~~ There is one in the
next chapter, and it owns the rule by owning the box: `list.List.init` makes
its own container and hands back rows, so a caller has nothing to put a
heading in. The check stays in the walk anyway, because a rule true by
construction is exactly the rule worth watching for a way around.

### What is still said twice

`Sắp xếp panel Sắp xếp theo tên` says the group's label twice: once as the
panel being entered, once as the group label Orca prefixes to each button's
name. Both come from the same node, by two paths that do not know about each
other — `_generate_new_ancestors` and `_generate_radio_button_group`. Taking
the name off the panel would silence the first and ruin the second, which
would leave the buttons called "theo tên" with nothing saying what of. It is
measured, it is Orca's, and it is left alone.

## The sixth widget, written because a measurement asked for it

Every widget before this one existed because the interface needed a control.
This one exists because the chapter above found that a hand-rolled list had
been wrong twice in a way nothing on screen could show, and that the fix
belonged somewhere a demo cannot put it. `src/list.zig` is that place.

### What it owns, and the one thing that is the point

The container, the rows, and the fact that those are the **only** children of
the container. `init` makes its own box and hands back rows; the caller never
gets the box the role sits on, which is the difference between a rule written
in a comment and a rule a caller cannot break. The `list` that read out nine
items when it had eleven children was a box this file had made and then put a
heading in.

What it does not own is what goes *in* a row. The sidebar's rows are a swatch
and a caption; the file list's are a dot, a name, a size and a date in a
column of its own. A widget that owned both would be a layout engine wearing
a list's name, so a row is an element the caller fills — and both lists in
the demo are now the same widget, which is the only evidence that it is not
shaped around one caller.

### Selection is a union, because the wrong default is a lie twenty times over

```zig
pub const Selection = union(enum) {
    none,
    one: ?usize,
};
```

`.none` is a list of things and its rows do not report `selectable` at all;
`.one` is a list you pick from, and `null` inside it is a list nothing has
been picked from yet. Not a `bool` plus an index: twenty file rows reporting
`selectable` would have a screen reader say "not selected" twenty times about
a list that has no current item, which is the mistake the demo had got right
by hand and which the type now makes hard. `radio.zig` deliberately refuses
the `null` case — a radio group always has a choice — and the two widgets
disagreeing about that is the correct outcome, not an inconsistency.

### The same picture, to the byte

Both lists were rebuilt on the widget and `docs/demo.png` has the same md5 it
had before — `e383282…` — at 251 elements, which is the count the previous
chapter's extra column box brought it to. That is the whole claim worth
making about the rewrite: a widget that changed one pixel of a picture this
careful would have changed something nobody asked it to.

### `selected`, on the wire

The probe's list is `.one` and a selection is driven through the bridge, so
the state has a capture of its own:

```
member=StateChanged  detail=selected  detail1=0     -- row 1 lost it
member=StateChanged  detail=selected  detail1=1     -- row 4 gained it
                                                    -- selecting row 4 again: nothing
member=StateChanged  detail=selected  detail1=0     -- selecting nothing: one node moves
```

The shape is the radio group's — two nodes moving in opposite directions, the
one that lost it first — and the gap where a re-selection would be is the
bridge sending nothing for an empty difference, which the caller never has to
check for.

### Five tests, and what each one fails for

The tests are only worth their lines if they fail for the thing they are
about, so each was made to:

| what was broken | what failed |
| --- | --- |
| the stripe painted after selection | `selection beats the stripe` |
| a row not told its own position | `selection beats the stripe` |
| `selectable` set on every list | `a list you pick from…` |
| the losing row's state not written | `selecting moves two rows` |
| the role put on the caller's box | all five, 327/332 |
| the row gap not the list's spacing | `a row's geometry is the list's` |

The fourth line is the one worth keeping: putting the role back on a box the
caller owns breaks every test in the file, which is what a widget's central
claim should do.

### A radio button's position, and why a listing looked like it disagreed

A side finding, from checking a claim rather than from the widget. Two
chapters disagree on their face: one has a table where Orca answers `1 of 3`,
`2 of 3`, `3 of 3` for the radio group, and the next prints a listing where
every radio reads `Sắp xếp theo tên not selected radio button` with no
position at all.

Both are right. `_generate_radio_button` returns before it reaches
`_generate_position_in_list` unless `AXUtilities.is_focused(obj)`, so the
position is spoken for the focused button and no other. Measured by leaving
one focused and asking again:

```
  Sắp xếp theo tên  selected      radio button
  Sắp xếp theo cỡ   not selected  radio button 2 of 3     <- the focused one
  Sắp xếp theo ngày not selected  radio button
```

The oracle never showed this because it asks `get_position_in_set` directly,
which has no opinion about focus. It is written down because a missing
position in a listing reads like a missing relation, and it is not one.

### What this does not do

~~No keyboard. Neither list takes focus, so neither is a Tab stop and the
arrows do not move inside one; `focus.isOneOfAGroup` still says `false` for
`list_item` on purpose, and changing that moves both platforms' focus scripts
and wants the shape `radio.zig` already has.~~ Done in the next chapter, where
turning it on found the rule it turns on was unreachable. No pointer: the widget
has `setHovered` and the four interaction bits, and nothing in the demo calls
them, so hovering a row still gets the window's generic tint. A file list
that lit up under the pointer and could not be clicked would be a lie, and
which of those two lists should answer a click is a decision nothing has
measured yet.

The demo's windowless check that every `list` holds only `list_item` children
stays where it is. It is now true by construction for both lists, which is
exactly when a check is worth keeping: it is the thing that would notice the
construction being got around.

## Nine places, one Tab stop, and a rule that was unreachable

The chapter above ends by saying the list has no keyboard and that
`isOneOfAGroup` says `false` for `list_item` on purpose. It says `true` now.
The interesting part is not the switch: it is that turning it on changed
nothing, because the rule it turns on could not be reached.

### The comment that predicted it, two years of code earlier

`access.isOneOfAGroup`'s own doc said it:

> Separate from `isPressable` because they are different questions that
> happen to have the same answer for every role written so far: a check box
> is pressed and is its own Tab stop, a radio button is pressed and is not.
> **Menu items and list rows would be the other way round.**

And `focus.takesTab` asked them in this order:

```zig
if (!n.state.focusable or n.state.disabled) return false;
if (!access.isPressable(n.role)) return true;      // <- a list row leaves here
if (!opt.tab_to_controls) return false;
return !access.isOneOfAGroup(n.role) or isGroupStop(at, id);
```

A list row is not pressed, so it returned `true` on the second line and never
met the group rule. Nine rows were nine Tab stops — the exact thing the role
exists to avoid — and the only reason nothing had noticed is that no row was
focusable until this chapter. The two questions are now asked the way they
are actually meant: the `tab_to_controls` gate applies to pressed controls,
and the group rule applies to everything.

That gate reads better for it. The macOS setting it models is the one whose
own wording is **"text boxes and lists only"**, so a text field and a list row
taking Tab with it off is the platform's rule rather than a convenience here.

### Two states, two roles, one question

Tab arrives at the current member of a group. For a radio that is `checked`;
for a row it is `selected`, and `isGroupStop` asked only the first. The
question is now asked once, in `access.isCurrentInGroup`:

```zig
return n.state.checked or (n.state.selectable and n.state.selected);
```

`selectable` is required alongside `selected` for the same reason it is on the
bus: a `selected` bit on a row of a list that has no current row is a bit
nothing set. And because the Tab stop *is* the selection, a list the user
left on its third row is a list Tab comes back to on its third row, with no
state kept anywhere for it.

### Focusable exactly where selectable

A `.one` list's rows are focusable; a `.none` list's are not. One rule, both
halves of the same sentence: there is nothing for an arrow to do in a list
with nothing to pick, and twenty file rows that each took focus would be
twenty Tabs to get past. The file list stays out of the Tab order entirely,
which a test asserts by asking for `focus.next` and expecting **null** —
not one stop, not twenty.

### The bit that would have been dropped on the floor

`access.Tree.setState` replaces a node's whole state set. `List.stateOf`
returns every bit and not the ones that changed, and that is not tidiness: a
`stateOf` that left `focusable` out would un-focus the row it had just
selected, and the tree drops its focus when the focused node stops being
focusable — so the next arrow would have had nowhere to come from. Falsified
by removing that one field: two tests fail, and the script's `onPlace` asks
for it on every row of the list rather than on the one that moved.

### The scripts, 29 steps to 33, and the counter that caught the renumbering

A Tab stop added at the top of the order moves every step of both `--focus`
scripts. The Linux one gained four — enter the sidebar, Down, Up, leave it —
plus one more Shift-Tab, because walking back from the check box now reaches
the sidebar and it takes another to wrap round to the field.

The first run after renumbering said **10 wrong of 33**, and every one of
them was an `activated` count: the two new arrows select, selecting goes
through the same `activate` the presses go through, so every later assertion
about how many activations had happened was short by two. That is the
renumbering being checked by something other than my reading of it, which is
the entire reason those counts are in the assertions. With them shifted:

```
33 steps, 0 wrong; 10 control presses, 0 pointer events dropped
```

Run here, on this machine's compositor. Falsified too: with
`isCurrentInGroup` forgetting `selected`, Tab enters the sidebar at the first
row instead of the selected one and the script says **4 wrong of 33**.

And run the other way, which is the half that matters for a step sent as a
key rather than fed to a queue. `tools/compositor_checks.sh` is **31 of 31**
with this change, the five `sway-*-focus` among them — the same script
through a headless sway's *virtual pointer and keyboard*, at 1, 1.25, 1.5,
1.75 and 2. Falsified there as well, since passing under one path says
nothing about the other: the same broken `isCurrentInGroup` gives

```
FAIL  sway-1-focus    exit 1: error: FocusScriptDiverged; 33 steps, 4 wrong
```

One thing about running the suite by hand, learned by leaving a stray demo
up: no check gets a bus of its own. `sway-at-point` uses whatever
accessibility bus is there — CI hands the whole run a private one with
`dbus-run-session`, a run here gets the session's — and it is the only check
that asks that bus anything, so it is the only one another copy of the demo
can break. It refuses rather than guess: `2 applications on the bus are
called 'zig-uikit demo'; want one`, which the suite counts as a failure and
which is not one. The window each check drives is sealed inside a compositor
of its own; the bus it registers on is not.

The macOS script went from 26 steps to 30 and has still never been run. One
thing in it is worth writing down because it changed meaning: its last Tab
leaves the field, which is the last stop, so it wraps to the first — and the
first is the sidebar now, not the check box. That assertion is reasoning from
the code, like the rest of that file.

### What this still does not do

~~The pointer. A row cannot be clicked, and `setHovered` is still called by
nothing.~~ Done in the next chapter. What stands is the rest: arrows select,
which is what every desktop list does, and a row has no press of its own on
purpose — a Space that selected would be a second owner of what the arrows
already move, and this repository has one rule about two owners of one value.

## A press that chooses, and a highlight with one owner

The list had no pointer. What that meant exactly, measured before anything
was written, pressing the fourth row of a four-row list:

```
onPress on row 3 -> node 5            (focus does move to the row)
selection after that press: 0         (the selection does not)
Press.down on row 3 armed anything: false
Press.up  on row 3 activates: null    (so activate() never runs)
the list's Tab stop is row 0 while focus sits on row 3
row 3 hovered bit: false, armed bit: false
```

Three separate things in six lines. Focus moved and the selection did not,
which in a list is not a small discrepancy: the group's one Tab stop **is**
the selection, so tabbing out and back threw away the row that had just been
clicked. `focus.Press` armed nothing, because a row is not pressable, so the
click never reached `activate` at all. And no row ever had its `hovered` bit
set by anything but a unit test, which made `Look.row_hovered` a colour the
widget could not produce.

### A press chooses, where a press on a button only arms

`focus.choosesOnPress` is the whole rule: the member of a group at or above
the pressed node that is **not** a pressable control. A list row is the only
one today.

The asymmetry with `Press` is the point. A radio button is a member of a
group too, and it is pressable, so it goes the other way — armed on the
press, chosen on a release over it, which is how a person backs out of a
click they have started. A row has nothing to back out of, because the
selection is where the keyboard is: a press that moved focus and left the
selection behind is the measurement above.

It takes no `Options`. The Mac's `click_focuses_controls` is about a
*control* not taking focus from a click, and a row is not one — clicking a
row of a Mac table selects it, as it does everywhere.

Four clauses, four falsifications, because a clause with no failing case is
decoration:

| what was broken | what the test said |
| --- | --- |
| grouped, without "not pressable" | the radio button gets chosen *and* armed |
| no `selectable` guard | `expected null, found 8` |
| no `disabled` guard | `expected null, found 7` |
| no walk up from a leaf in a row | `expected 9, found null` |

The first of those needed the test changed before it would fail at all. The
radio button in the fixture carried `checked`, which is the bit the radio
widget writes, and the `selectable` guard excluded it for that reason alone —
so the role clause was doing nothing a test could see. The fixture now marks
the radio `selectable` on purpose, a state no widget here writes, so that
what keeps the press off it is the *role* and not the state.

### Selection beats hover, which it did not

A test written to check that selection still wins under the pointer failed:
`expected 76, found 42`. `rowPaintFor` folds selection into `fillFor`'s
**resting** colour, and hover sits above resting, so pointing at the selected
row wiped its selection colour off. The widget's own doc had said selection
and hover both beat the stripe and had never said which of the two wins.

Selection wins now. A press still beats both: a press on the row that is
already selected is the one gesture that has something new to say about it.

### Lit exactly where pickable

A `.none` list lights nothing under the pointer. That is the same rule as
`focusable` and for the same reason — a row that a click cannot choose and an
arrow cannot reach has no business looking like it is about to be chosen, and
twenty file rows lighting under the pointer would promise twenty times that
something was about to happen.

`List.contains` is the other half, and it is not `indexOf`. The window tints
whatever is under the pointer unless a widget says it owns the paint there,
and the gap *between* two rows is the list's paint while `indexOf` says null
there. Both lists answer yes to `contains` — the file list lights nothing and
claims its paint anyway — which is the second-owner bug `src/button.zig`
measured, not repeated for a sixth widget.

### An enter the direct path never sent

The `--focus` script gained four steps, and the fourth of them failed:

```
DEBUG place1=false place0=false hovered_el=0 file1=false
DEBUG row1 box=(10,78,180,28) point=(118,92) pointer=(118,92) inside=false
```

The pointer was in the row. `pointer_inside` was false, and that bit is what
the hover highlight asks before it asks what is under the pointer. The path
fed motion and never fed an **enter**, which is a sequence no compositor
sends: a real one sends `wl_pointer.enter` first. `Window.feedPointerIn` is
that event, and the script sends it before a motion now.

Which half of that was a guess, so it was measured — the call taken back out
and both paths run:

```
ok    sway-1-focus       37 steps, 0 wrong
FAIL  weston-1-focus     exit 1: error: FocusScriptDiverged; 37 steps, 1 wrong
```

sway passes because its compositor's own pointer enters the surface; Weston's
checks feed the window's queues, and there the window never hears that the
pointer arrived. The bug was never in the hover code.

That is the second time in this repository that a step failing on one path
and passing on another was the honest finding rather than the nuisance. The
first was `isCurrentInGroup`, a chapter up.

### Where it runs

```
37 steps, 0 wrong; 12 control presses, 0 pointer events dropped
```

and under a headless sway, through a virtual pointer and keyboard that the
compositor delivers — the only path where a click on a row is a *click* and
not a queue entry:

```
ok    sway-1-focus        37 steps, 0 wrong
ok    sway-1.25-focus     37 steps, 0 wrong
ok    sway-1.5-focus      37 steps, 0 wrong
ok    sway-1.75-focus     37 steps, 0 wrong
ok    sway-2-focus        37 steps, 0 wrong
```

### What this still does not do

A row does not **arm**. `Look.row_armed` is painted when a caller sets the
bit and nothing sets it, because selection happens on the press and there is
no press-and-hold to show. Tracking one would make the list a second owner of
a gesture, which is the rule this widget was written under; it is left
undone and said so rather than half-wired.

No drag across rows, no rubber band, no Shift-click range and no
Control-click toggle — `Selection` is `one` or `none`, and a range would be a
third shape in that union rather than a flag on this one.

The macOS script got **three** of the four steps, and not the hover one. Its
`sendMouse` takes `ui.pointer.Kind` — `down`, `dragged`, `up` — so there is
no way to send a bare mouse-move through it at all; a hover step there needs
an `NSMouseMoved` path that `src/platform/macos.zig` does not have.

Those three steps are reasoning from the code, and something else checked
that reasoning: since "Every window check, on a Mac and in CI" the Mac's
`--focus` runs on a macOS runner with real `CGEventPost` events. It ran:

```
ok    focus      8s  33 steps, 0 wrong
```

The reasoning held. The run failed anyway, on a different check, and that is
the next section.

### What CI caught that nothing here could

```
FAIL  cursor     3s  exit 1: error: CursorScriptDiverged; 7 steps, 1 wrong
```

```
the pointer on the popover, over the field: arrow, the wrong thing highlighted -- WRONG
```

The cursor was right. The *highlight* was wrong, and the highlight is what
this chapter changed.

`List.contains` asked `Tree.isWithin`, and the demo's popover is a layout
child of the selected sidebar row — `appendChild(row, .{ .position =
.absolute })`, in the popover layer. So by the tree the popover is inside the
list, the list claimed its paint, the window's generic tint stayed off it,
and a popover the list does not draw lost its highlight. `Paint.layer`
already says what the mistake was: *the tree decides layout and ownership,
layer decides what covers what*. `isWithin` answers the first question, and
"is what is under the pointer mine to paint" is the second.

`Tree.isWithinSameLayer` is that second question — inside by the tree, and in
the same layer, where an element's layer is the nearest one set above it
because `Paint.layer` moves a whole subtree. Both of the list's `contains`
ask it now.

Two things worth keeping about how this was found:

- **Nothing runnable here would have caught it.** The Linux script that
  asserts what is highlighted is `--cursor`, which needs `--vnc`, which needs
  a user with a password this repository will not create. The compositor
  suite's 31 checks never ask. The Mac's `cursor` check asks, and it is the
  only one that does. So the walk asks now too, in `walkHoverOwnership`,
  which runs in a plain `zig build demo` with no compositor at all — four
  more checks, 95 to 99, and with the old `isWithin` two of them diverge.
- **The other widgets still ask the ownership question.** `button`,
  `check_box`, `radio` and `scroll_bar` all call `isWithin` in their
  `contains`. That is latent, not a bug today, and only because nothing
  anchors a popover inside any of them. It is written on `isWithin` itself
  rather than fixed in four widgets without a test each.

## The Vulkan backend

Separate module, separate test step. The library above links nothing and runs
its tests anywhere; a toolkit whose unit tests need a GPU is a toolkit nobody
runs the tests of.

The scene's `Quad` is uploaded **with no repacking at all** — it is the
per-instance vertex attribute layout, and the pipeline's attribute offsets are
`@offsetOf` on the struct's own fields, asserted at compile time. That is what
the 48-byte `extern struct` was for.

Verified by `zig build test-gpu` on an AMD RADV device: device and queue
selection, offscreen `R8G8B8A8_UNORM` target, dynamic rendering, both image
layout transitions, image-to-buffer copy and host readback, and the quad
pipeline itself.

**The renderer agrees with the software reference to within one unit of 255.**
`zig build gpu-demo` renders the demo above through both paths and diffs every
pixel:

```
GPU vs software reference, 504000 pixels:
  largest channel difference   1
  mean channel difference      0.0034
  pixels differing by > 1      0 (0.000%)
```

That matters because the signed distance field exists twice — once as
`coverage` and `roundedBoxSdf` in `src/raster.zig`, once in GLSL — and two
implementations of one formula are exactly the thing that drifts. They are not
expected to be bit-identical: the reference blends fill and border as two
eight-bit steps where the shader folds them into one premultiplied source. So
the comparison bounds the disagreement rather than forbidding it, and
`docs/demo-diff.png` (amplified 64x) shows where it lives — antialiased edges
and rounded corners, nothing on flat fills.

`UNORM` and not `SRGB` deliberately: the software reference blends eight-bit
sRGB values directly, which is what every shipping UI toolkit does, and an sRGB
format would make the GPU blend in linear space so the two disagreed by
construction. Gamma-correct compositing is one decision to make for both, not a
difference to discover.

The glyph atlas is a single-channel sampled image, and the renderer always has
one: a one-texel transparent atlas exists from `Renderer.init` so the fragment
shader's descriptor is valid before any text does. The alternative — two
pipelines, one with a sampler and one without — would mean switching pipeline
mid-frame to save a descriptor write that happens when glyphs are added, not
per frame. `setAtlas` uploads the whole atlas rather than a dirty rectangle,
and measuring is what decided that: the volume was never the cost. See
"Uploading the atlas without stopping the frame".

The compiled SPIR-V is committed and embedded in the binary, so building the
toolkit needs no shader compiler; only changing a shader does.
[src/gpu/shaders/README.md](src/gpu/shaders/README.md) records why they are
GLSL and not Zig — Zig 0.17's SPIR-V backend decorates builtins correctly but
emits no `Location` decoration for user-declared interface variables, so the
module it produces cannot be used in a graphics pipeline at all. Worth
establishing rather than assuming, because sharing one source with
`src/raster.zig` would have removed the duplication described above.

## The window

`zig build window` opens a Wayland window and renders the same interface into
it through a swapchain, at the display's refresh rate with no sleep anywhere in
the loop — FIFO present is the pacing. Move the pointer and the row under it
highlights; resize and the layout recomputes.

The highlight is the thesis made visible: hovering changes `Paint`, so it
cannot do layout work, and the program counts how often it does. One run of
`./zig-out/bin/window_demo --sweep`, which drives a synthetic pointer down the
list for 180 frames so that the counters are a measurement rather than a
person moving a mouse:

```
180 frames
  frames that did any layout work   0 (0.0%)
  frames that rebuilt the scene     25 (13.9%)
  mean CPU per frame                9.9 us
  mean CPU on the 155 frames that changed nothing   920 ns
```

The pointer moves on every one of those frames. Layout work happens on none of
them, and the scene is rebuilt only when the highlighted row actually changes.

Two notes on those numbers, because both are easy to misread. This binary is a
**debug build** — `zig build window` does not force `ReleaseFast`, and the
release figures are in `zig build bench`. And the mean per frame is dominated
by the 14% of frames that rebuild a 726-quad scene with 685 glyphs in it, not
by anything the other 86% do.

> **A correction.** An earlier version of this file quoted 787 ns and 256 ns
> here. Those do not reproduce. Re-running the same commit on the same machine
> today gives 965–1 246 ns for the unchanged-frame figure, and the current code
> gives 815–1 168 ns over seven runs — the same range, so adding text cost
> nothing on an idle frame. The 256 ns was one lucky sample reported as if it
> were the number. A single run of a sub-microsecond figure under a compositor
> is not a measurement; the range above is.

### The bottleneck moved, and measuring it properly changed the answer

Once layout and scene build cost nanoseconds, the most expensive thing on an
idle frame was *hit testing*: 73 ns against 1.3 ns for the layout flush. The
obvious reading was that 73 ns does not matter. The obvious reading was wrong,
because 73 ns was measured on the wrong shape.

`hitTest` scanned every child of each element on the path, so its cost is the
**widest sibling list**, not the element count — and a long list is one parent
with ten thousand children. On a tree of the same size shaped that way:

| | before | after |
| --- | --- | --- |
| 8 columns of 51 rows | 73.2 ns | **12.7 ns** |
| 10 000 rows under one parent | 16 910 ns | **10.7 ns** |

The fix is a binary search, and what makes it correct is an invariant the
layout engine already guarantees: a non-wrapping container places its children
by prefix scan along its main axis, so their ranges increase and never overlap
and at most one can contain the point. A wrapping container breaks that — its
lines share a main range — and is scanned.

That invariant is a property of `positionChildren`, not of the type system, so
a randomised test compares the binary search against the scan it replaced over
16 000 points on trees containing wrapping containers, overflowing lines,
zero-sized children and every alignment. The test also asserts that the search
path was actually taken, since containers under eight children are scanned and
the comparison would otherwise pass by proving nothing.

The 10 000-row case is now *faster* than the grid, because it is one binary
search at depth one instead of four levels of descent.

`--capture` copies the frame the compositor was actually handed out of the
swapchain and compares it to the software reference. **Largest channel
difference: 1**, the same as the offscreen path. That check is not redundant
with the offscreen one: a swapchain brings its own format, extent and channel
order, and none of those exist offscreen.

It also caught a bug this README used to describe as a feature. This machine's
surface offers `R8G8B8A8_UNORM`; where only `B8G8R8A8_UNORM` was available,
the vertex shader swapped red and blue "so the channels would not be crossed".
That swap *was* the crossing: a format names channels, it does not reorder what
the shader writes. The branch never ran here, and it took the Mac, where every
layer is BGRA, to make it suspect. Run under lavapipe with a headless weston,
which offers only `B8G8R8A8_UNORM`, `--capture` reported **208**; with the swap
removed, **1**. The byte order now matters only to the capture, which reorders
when it copies the frame out.

![the frame the compositor was handed](docs/demo-window.png)

### Focus and the pointer

The Wayland window had no pointer beyond hover: `wl_pointer.button` set a flag
nobody read, the keyboard went to the field whatever was clicked, and a click
in the field did not place the caret. It now does what the Mac window does,
with GTK's rules instead of AppKit's — `ui.focus`'s default options: Tab stops
at the button, Space presses it, and a click on it focuses it as well as
pressing it, so a letter typed after clicking "Đồng ý" goes nowhere, as in a
GTK dialog. Focus on the button lets the input method go
(`focusTextInput(null)`, which disables `zwp_text_input_v3`), and Shift+Tab
gives it back. Presses are hit against the scene, so the popover covering the
field is the popover's here too.

The platform half is a queue. `wl_pointer.button` and `motion` become
`ui.PointerEvent`s — press, drag, release, each at the point it happened —
because a press and its release can arrive in one frame and a flag read once a
frame misses the click. A run of drags is merged into its newest, since a drag
is a position. The event type is in core (`src/pointer.zig`) and the Mac's is
now the same type.

And the count: AppKit says which click of a run a press is, and Wayland sends
a press and a millisecond timestamp and leaves the counting to the client.
`ui.pointer.Clicks` counts with GTK's defaults, 400 ms and 5 units, and
subtracts the compositor's 32-bit clock wrapping, so a double-click across its
wrap every 49 days is still one.

`./zig-out/bin/window_demo --focus` feeds each step through `feedMotion`,
`feedButton` and the key queue — the functions the listeners call:

> **These two captures are of the thirteen-step script**, run when this
> repository had one control in that popover. Adding a check box took it to
> twenty-three steps, and that version has not been run in a window — every
> step of it that is a question about the trees rather than about the
> compositor is checked by
> [the two walks](#the-pointer-half-and-both-platforms-rules-also-with-no-window)
> that `zig build demo` runs instead.

```
  Tab moves focus to the button, and the input method lets go of the field -- ok
  Space presses it, and types no space -- ok
  a letter with the button focused types nothing -- ok
  Shift-Tab goes back to the field, and the input method has it again -- ok
  a letter types into it again -- ok
  a click on the button presses it and focuses it, as GTK does -- ok
  a press on the button let go off it presses nothing -- ok
  a click on a label leaves focus where it was -- ok
  a click in the field focuses it and places the caret, in one click -- ok
  a click on the popover where it covers the field leaves the caret alone -- ok
  two clicks 100 ms apart select a word: counted here, not by the compositor -- ok
  a click 600 ms later is one click again -- ok
  a drag onto the next line selects across the break -- ok
13 steps, 0 wrong; 2 button presses, 0 pointer events dropped
```

Every rule was switched off and the script run again, and each time the step
that names it failed: the input method left attached (four steps, every one
that checks the button has focus), keys reaching the field with the button
focused, presses not asking whether the field is on top, and a double-click
interval of 0 or of 1000 ms — those two also fail `Clicks`' own tests.

**And through the compositor.** The steps above start at the functions the
listeners call, so they skip the part where a compositor decides which
surface a click belongs to and sends it. A headless Weston cannot send
anything — it has no seat — and its test plugin, which can, is not in
Ubuntu's package. Its VNC backend can: a VNC viewer's pointer and keys become
a seat's `wl_pointer` and `wl_keyboard` events. So `--vnc` sends each step's
input over VNC instead, from inside the demo (`tools/rfb.zig`, the handshake,
login and input messages of RFB and nothing else), and checks the same
thirteen things:

```
input through VNC: logged in as zukvnc, the compositor's output is 900x560
  ...
13 steps, 0 wrong; 2 button presses, 0 pointer events dropped
from the compositor: 18 button events, 10 key events
```

The last line is how the run shows it went through the compositor: the
listeners count what they receive, and the same script without `--vnc`
reports 0 and 0. Nine clicks are eighteen button events; five keystrokes are
ten key events. That count was read here as Weston sending Shift as modifier
state rather than as a key of its own. It was not: Weston dropped the Shift,
and Shift+Tab arrived as a plain Tab (see "Shift never arrived", below). The double-click step
now waits 100 ms for real and is counted on the compositor's timestamps, and
with the interval set to 0 it fails, as the direct run does.

Getting there:

- **A login.** With TLS off, Weston offers RSA-AES and Apple Diffie-Hellman
  and no plain-text login, and checks the name and password with PAM against
  the user it runs as. `rfb.zig` does type 30, Apple Diffie-Hellman: the
  exchange over the server's 2048-bit prime with `std.crypto.ff`, MD5 of the
  shared secret as an AES-128 key, the credentials as one encrypted block. A
  wrong password ends the run at once with `AuthFailed`. On the test VM a
  user that exists only for this, `zukvnc`, has a random password in a file
  only it can read, and Weston and the demo run as that user.
- **Coordinates.** Layout units have to be the output's pixels, so Weston
  runs kiosk-shell, which puts the window at the origin and makes it the
  output's size; the demo stops if the two sizes differ.
- **A fresh compositor each run.** Weston 14.0.2's kiosk-shell crashes
  (SIGSEGV inside `kiosk-shell.so`, handling a client request) when a VNC
  client and a new window follow a VNC client that drove a window and
  disconnected. A plain window after a VNC session does not crash it, nor a
  VNC login without a window; the third combination does, every time.
  `tools/vnc_demo.sh` starts a Weston of its own, runs the script against it
  and stops it.

```
sudo -u zukvnc env ZUK_VNC_PASSWORD_FILE=/home/zukvnc/.vncpass \
    VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json \
    sh tools/vnc_demo.sh ./window_demo --focus
```

The VNC port is open on every interface for the length of the run; Weston
has no option to bind it to loopback, which is why the login is not optional.
Still not tested: an input method. This Weston offers none to any client, so
"lets go of the field" is the window's own state rather than something an
input method was seen to notice.

A click during a composition is refused, as a key is: text-input-v3 gives a
client no request that commits the preedit, so moving the caret out from under
it would split the composition, and the honest options are to refuse or to
disable and re-enable the input method and see what it does. Nothing here has
an input method to try the second against.

### Shift never arrived

When the script grew to 23 steps, three of them failed through VNC and
passed without it. They were the two Shift-Tabs after the button had focus,
and the letter typed after them. Logging every `wl_keyboard` event showed
why: the window never received Shift at all. There was no key 50 and no
`modifiers` event after the first. Weston 14.0.2's VNC backend drops the
Shift keysyms on purpose:

```c
/* Generally ignore shift state as per RFC6143 Section 7.5.4 */
if (keysym == XKB_KEY_Shift_L || keysym == XKB_KEY_Shift_R)
        return;
```

It presses Shift itself only for keysyms its table marks as shifted, which
are capitals and punctuation, and Tab is not one. So no keysym sequence makes
Shift-Tab. The first Shift-Tab step had always passed by coincidence. The
field is the last control in Tab order, and from the last control a plain
Tab wraps round to the check box, which is where Shift-Tab goes. From the
button, it does not.

The way in is the QEMU extended key event, which carries a key code. neatvnc
turns its code into an evdev number, and Weston gives it to the seat with
the modifier state updated, as a keyboard's key would be. `rfb.zig` announces
the encoding (-258), and `keyCode` sends keys that way. A client may send
one only after the server has confirmed it. neatvnc 0.9.1 confirms with an
empty rectangle of that encoding in its first update, so `open` asks for and
reads that update. When it was left to the first `pollCursor`, the
confirmation took the update that call was waiting for, and `--cursor`
reported "no cursor" for its first step. The driver sends a key held with
Shift as key codes, Shift included:

```
  Shift-Tab goes back to the check box, past the button Tab skipped -- ok
  Shift-Tab goes back to the check box -- ok
  Shift-Tab again reaches the field, and the input method has it again -- ok
23 steps, 0 wrong; 6 control presses, 0 pointer events dropped
from the compositor: 24 button events, 30 key events
```

The six extra key events are three Shifts, each pressed and released. The
steps now also count Tabs handled with Shift held, so a Tab that wraps round
can no longer pass for Shift-Tab. With the keysyms put back, four steps
fail, including the one that used to pass by coincidence.

### Both captures above are of shorter scripts

They were measured on the test VM when `--focus` had 13 steps and then 23.
The check box and the radio group made it 29. The 29-step script is measured
under sway below, at five scales and through a virtual pointer and keyboard,
and on a GNOME session in "`--mutter`" after that.

### The cursor, on Wayland

A Wayland client draws its own pointer. There is no "I-beam, please": the
client puts an image in a buffer, on a surface of its own, and hands that to
the compositor with `wl_pointer.set_cursor` and a hot spot.
`wp_cursor_shape_v1` names a shape instead and lets the compositor draw it,
but Weston 14 does not have it. So the window reads the user's Xcursor theme
with libwayland-cursor (`XCURSOR_THEME` and `XCURSOR_SIZE`, which a
compositor sets for the clients it starts, or the "default" theme at 24
pixels) and attaches the theme's image: `default` or `left_ptr` for the
arrow, `text` or `xterm` for the I-beam. The demo decides with the Mac's
rule, from the same function in `src/cursor.zig`, against the scene on
screen, so over the popover the cursor is the popover's.

**An edge, kept as a level for the next `enter`.** On a Mac other things
change the cursor behind a view's back, which is why the Mac compares every
frame. Here nothing can: while the pointer is over the window, the image is
the window's. What a Wayland client has to remember is the other end. Each
`enter` starts with no image at all — the compositor shows whatever the
surface the pointer came from left — and `set_cursor` has to carry that
`enter`'s serial. So the window keeps the application's answer, attaches it
whenever the answer changes, and attaches it again on every `enter`, from
the listener, before the application has seen the pointer arrive.

`--cursor` runs through the compositor, since without a seat there is no
pointer to have an image. The VNC client asks for the cursor pseudo-encoding,
with which Weston sends the pointer's image to the viewer, not into the
picture. So each step is checked three ways: what the window decided, what it
attached, and what the compositor shows, read back over VNC:

```
sudo -u zukvnc env ZUK_VNC_PASSWORD_FILE=/home/zukvnc/.vncpass \
    VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json \
    sh tools/vnc_demo.sh ./window_demo --cursor

  the pointer over the field: text, "text" 24x24 hot at (11,12), highlighted; the compositor shows 24x24 hot at (11,12), 95 pixels drawn -- ok
  the pointer off it: arrow, "default" 24x24 hot at (3,1); the compositor shows 24x24 hot at (3,1), 130 pixels drawn -- ok
  the pointer on the popover, over the field: arrow, "default" 24x24 hot at (3,1), highlighted; the compositor shows 24x24 hot at (3,1), 130 pixels drawn -- ok
  a drag that began in the field, off it: text, "text" 24x24 hot at (11,12); the compositor shows 24x24 hot at (11,12), 95 pixels drawn -- ok
  the drag released: arrow, "default" 24x24 hot at (3,1); the compositor shows 24x24 hot at (3,1), 130 pixels drawn -- ok
  back over the field: text, "text" 24x24 hot at (11,12), highlighted; the compositor shows 24x24 hot at (11,12), 95 pixels drawn -- ok
6 steps, 0 wrong; the cursor was attached 6 times, the compositor sent 5 images, one for each shape
```

Each image the compositor sends is hashed, pixels and mask, so a step passes
only if the compositor's image has the hot spot and size the window attached
and is the same image as the last time that shape came round. The two shapes
must come out as two different images. Six attachments and five images: on
the way in the window attaches the arrow it had been asked for, then the
I-beam a frame later, before the first check asks. With `XCURSOR_SIZE=48`
the same run passes with 48-pixel images, hot at (22,24) and (6,2), as the
compositor reports them too. With `XCURSOR_THEME=nope` libwayland-cursor
falls back to the default theme and the images do not change.

The script has the Mac's steps, less one: a cursor set behind the window's
back. On Wayland nothing can do that. Three things were broken on purpose,
and each makes the run fail:
- A hot spot of (0,0) passed to `set_cursor` comes back from the compositor
  as (0,0), six wrong. This is what shows the last column is the
  compositor's and not the window's own record.
- The cursor's surface never committed: "no cursor", every step.
- The drag rule switched off: the drag step shows an arrow.

### Scale, on Wayland

The Wayland window used to draw at one pixel per surface unit whatever the
monitor, and a compositor showing it on a scale-2 output doubled every pixel.
It now draws at the output's scale, the way the Mac draws at the backing
scale: the tree is laid out in surface units, the swapchain is that size
times the scale, the fonts are shaped and rasterised at the scale, and the
Vulkan vertex shader multiplies every length in a quad -- rectangle, border,
radius, clip -- as the Metal one does. `wl_surface.set_buffer_scale` tells the
compositor.

**Which scale.** Weston 14 has neither `preferred_buffer_scale`
(`wl_surface` version 6) nor fractional scaling, so there the window works it
out the older way that every compositor supports. sway has both; see the next
section. Each `wl_output` sends its
scale, and the surface's `enter` and `leave` say which outputs it is on. The
buffer scale is the largest of those, as in GTK: the sharpest monitor gets
every pixel and the others scale down. `enter` comes only after the first
frame is up, so until then the window guesses the largest scale of all the
outputs. One HiDPI monitor then gets a sharp first frame, not a blurry one
followed by a resize. A change of scale is a resize to the application: a
new pixel size for the same layout. In the demo it also throws the tree, the
fonts and the atlas away and builds them again, as the Mac does on a move to
another display; the field keeps what was typed, because `buildUi` attaches
the same field to the new tree. The cursor is read from the theme at its size
times the scale and attached at that buffer scale, with its hot spot in
surface units.

**Checked three ways.**

- *The renderer.* `zig build test-gpu` has the Metal suite's two scaled
  tests: the shader's branches at scale 2 against the reference drawn from
  `Quad.scaled` (within 2), and a glyph shaped for scale 2 bit-exact. With
  the clip left unscaled in the shader, the first differs by 202.
- *The frame.* A headless Weston with `--scale=2`: the window starts at 2,
  with no rebuild, and the presented 1800x1120 frame is within 1 of the
  reference at that scale. `--focus` is 13 of 13 there too.
- *What the compositor did with it.* `--capture --vnc` reads the
  compositor's own picture back over VNC and compares it with the frame that
  was presented. At scale 1 every pixel matches: 0 differ. At scale 2 the
  same holds for the part VNC can see. Weston 14.0.2's VNC backend makes its
  picture the output's size in surface units, not pixels, so a scale-2
  output arrives as its top-left quarter, pixel for pixel. That quarter
  matches the frame exactly, which a buffer the compositor took at scale 1
  could not: with `set_buffer_scale` removed, kiosk-shell disconnects the
  window for a buffer larger than the screen. The same run brings the
  pointer onto the window, and the compositor's cursor is the 48-pixel image
  the window attached. Its hot spot comes back as (3,1), in surface units as
  `set_cursor` gave it, beside an image in pixels: Weston's VNC backend mixes
  the two there as well.

```
ZUK_VNC_SCALE=2 sh tools/vnc_demo.sh ./window_demo --capture   # as zukvnc, as above

1800x1120 pixels at scale 2, R8G8B8A8_UNORM
presented frame vs software reference, 1800x1120 pixels at scale 2: largest channel difference 1
the compositor's picture over VNC, 900x560, the top-left of the output (Weston's VNC picture is in surface units): largest channel difference 0 from the presented frame, 0 pixels differ
the cursor at scale 2: "default" 48x48 pixels, attached at buffer scale 2, hot at (3,1) in surface units; the compositor shows 48x48 hot at (3,1) -- ok
```

**A scale that changes while the window is up.** That path cannot be reached
with Weston here. Its headless backend has one output, and two of its
Wayland-backend outputs with different scales stall: `weston-simple-shm`
stops after three frames there, with any shell. So the VM has sway now,
headless. The window starts on a 1800x1120 output at scale 1, and a second
later `swaymsg output HEADLESS-1 scale 2` changes it. `--capture` checks a
frame again nine frames after every change of scale:

```
presented frame vs software reference, 1800x1120 pixels at scale 1: largest channel difference 1
presented frame vs software reference, 1800x1120 pixels at scale 2: largest channel difference 1
the scale changed 1 times, to 2 last; the tree was rebuilt for it 1 times
```

From 2 to 1 it is the same the other way round. With the rebuild switched
off, the second check stops with a panic: `Quad.scaled` finds glyphs shaped
for scale 1 that are not on the scale-2 pixel grid. `zig build test-input`
covers the choice itself, with made-up outputs driven through the listeners:
the guess, a wrong guess put right by `enter`, a window across two outputs,
and an output unplugged.

### Fractional scale, on Wayland

A 1.5 display used to get a buffer drawn at 2, which the compositor then
shrank: every pixel of text resampled. Now, when the compositor offers
`wp_fractional_scale_v1` and `wp_viewporter`, the window takes the scale it
says, in 120ths, and draws at exactly that many pixels. The buffer is the
surface size times the scale, rounded half away from zero as the protocol
says (`pixelsAt`, in integers). The viewport's destination tells the
compositor the surface's size in surface units, and the buffer scale stays 1.
The renderer needed nothing new. The vertex shader already multiplied by a
float. The fonts already took one: a 13-unit label at 1.5 is a 20-pixel face.
The scene builder already snapped glyphs to the device grid rather than
trusting `n / 1.5` to round-trip.

The scale comes from three places, each believed over the one before
(`ScaleSource`): the outputs the surface is on, then
`wl_surface.preferred_buffer_scale` (the window now binds `wl_compositor` at
version 6), then the fractional scale. sway sends the fractional scale only
once the surface is on an output. So the first frame is drawn at the integer
guess, through the viewport, and the window then rebuilds once at the real
scale. `Options.fractional_scale = false` declines the protocol, which is the
way to see what it fixes. The cursor is read at the scale rounded up and
attached at that buffer scale, so at 1.5 the compositor shrinks a 2x image.

**Checked against the compositor's own picture.** Weston has no
fractional scale and its VNC picture is in surface units, so this check uses
sway and `ext-image-copy-capture-v1`, which reads an output back from the
compositor. `tools/screencopy.zig` is a client for it, on a connection of
its own. With `--capture --screencopy`, the demo compares the output with the
frame it presented. The window is the only one and fills the output. So the
two are the same size only if the buffer is exactly the output's pixels, and
the same picture only if the compositor copied the buffer and did not
resample it. On a 1920x1080 headless output:

```
1800x1120 pixels at scale 2 (from outputs, through a viewport), R8G8B8A8_UNORM
presented frame vs software reference, 1920x1080 pixels at scale 1.5: largest channel difference 2
the compositor's picture of the output, 1920x1080; the frame presented at scale 1.5 (fractional), 1920x1080: largest channel difference 0, 0 pixels differ
the scale changed 1 times, to 1.5 last (from fractional); the tree was rebuilt for it 1 times
```

1.25 and 1.75 give the same result: 0 pixels differ. At 1.75 the window is
1097x617 units, which is 1919.75x1079.75 pixels and rounds to the output's
1920x1080. Changing the scale while the window is up also checks out:
1 to 1.5, 1.5 to 2, 2 to 1.25 and 1.75 to 1 each match the compositor exactly
before the change and after it. The check has one trap. Between
`swaymsg ... scale` and the window's next frame, the compositor shows the old
buffer at the new scale, so a picture taken then differs, and correctly so.
The script used to change the scale after the first check rather than
during it. The check now notices instead (see "The first frame at the
fractional scale").

Three ways of breaking it, and what each does:

- `--no-fractional`: the window takes `preferred_buffer_scale` 2 and draws
  2560x1440. The compositor's picture is 1920x1080, so the buffer was
  resampled, and the check stops.
- No viewport destination: the compositor takes the 1920x1080 buffer as
  1920x1080 surface units, enlarges it by 1.5 and crops it. 1.35 million
  pixels differ, by up to 225.
- The pixel size truncated instead of rounded: at 1.75 the buffer is
  1919x1079, one short in each direction, and the check stops.

`zig build test-gpu` now draws the shader's branches at 1.5, 1.25 and 1.75
as well as 2 (each within 2 of the reference). It also has a glyph at 1.5 on a
row that f32 cannot hold exactly (1.3333334 units, device row 2), and that
glyph is bit-exact. `zig build test-input` covers which source wins, the
rounding, and a fractional scale arriving through the listener.

### The cursor shape, by name

Where the compositor offers `wp_cursor_shape_v1`, the window now names the
shape (`default`, `text`) and the compositor draws it from the user's theme,
at the user's size and at the output's scale. The window reads no theme, and
nothing it attaches can be the wrong size. Weston 14 does not offer the
protocol, so the window there still attaches the theme's image, as before.
`Options.cursor_shape = false` makes it attach everywhere, and
`useCursorShape` switches between the two while the window is up.

Checking it needed two things this VM did not have. A headless sway has no
input devices, so its seat has no capabilities at all, and a window there
never gets a `wl_pointer`. `tools/virtual_input.zig` creates one with
wlroots' `zwlr_virtual_pointer_v1`. Its XML is not in wayland-protocols, so
the file is in `tools/protocols/` (MIT, from wlr-protocols). The seat gains a
pointer, the window gets one, and the compositor delivers the motion this
sends as it would a mouse's. Seeing the cursor uses `screencopy.zig` again,
capturing the output twice back to back: once as is, and once with the
pointer painted in. The pixels that differ are the cursor as the compositor
drew it.

`--cursor-shape` puts the pointer over the field and then off it. At each
place it takes the cursor named, then switches the window to attaching the
theme's image and takes the cursor again. On one compositor with one theme,
at a whole-number scale, the two have to be the same cursor, pixel for pixel
and at the same place:

```
  over the field: text, named through wp_cursor_shape_v1 "text"; the compositor draws 13x23 at (1053,299), 219 pixels -- ok
  the same, attached: "text" 24x24 at buffer scale 1; the compositor draws 13x23 at (1053,299), 219 pixels -- the same cursor, ok
  off it: arrow, named through wp_cursor_shape_v1 "default"; the compositor draws 16x23 at (305,253), 251 pixels -- ok
  the same, attached: "default" 24x24 at buffer scale 1; the compositor draws 16x23 at (305,253), 251 pixels -- the same cursor, ok
6 steps, 0 wrong; the text and arrow cursors are different
```

At scale 2 the result is the same, with a 26x47 I-beam. At a fractional
scale the two cannot match, and the difference is the reason to name the
shape. The window can only attach at a whole buffer scale, so at 1.5 its 2x
image is shrunk by the compositor, and its hot spot, given in whole surface
units, lands off:

```
  over the field: text, named through wp_cursor_shape_v1 "text"; the compositor draws 19x34 at (1101,447), 472 pixels -- ok
  the same, attached: "text" 48x48 at buffer scale 2; the compositor draws 19x34 at (1099,447), 467 pixels -- at scale 1.5 not the named one: moved (-2,0), resampled
  off it: arrow, named through wp_cursor_shape_v1 "default"; the compositor draws 23x35 at (459,378), 550 pixels -- ok
  the same, attached: "default" 48x48 at buffer scale 2; the compositor draws 23x35 at (457,376), 523 pixels -- at scale 1.5 not the named one: moved (-2,-2), resampled
```

At 1.25 the attached cursor is a pixel off in one direction or the other.
That is reported, not failed.

Three ways of breaking it:

- `text` mapped to the protocol's `default`: over the field the compositor
  draws the arrow, which is not the theme's I-beam, and that step fails.
- `set_shape` never sent: the compositor keeps the arrow it showed on entry,
  and three steps fail.
- `--no-cursor-shape`: the two named steps fail, because nothing was named.

`zig build test-input` checks the protocol's numbers for the two shapes
against the theme names the window tries first. Weston is unchanged: under
it, `--cursor --vnc` is 6 of 6 with the attached images, as before.

### `--focus` under sway, at any scale

Weston's VNC backend was the only way to put input into a window through a
compositor, and it brought two limits. Its picture covers only a quarter of
a scale-2 output, so `--focus` ran at scale 1 only. It drops Shift, so
Shift-Tab needed QEMU key codes. `--virtual` sends the same 29 steps through
a virtual pointer and a virtual keyboard instead, from a connection of the
demo's own (`tools/virtual_input.zig`). sway has both protocols. The
keyboard's XML is not in wayland-protocols either, so it sits in
`tools/protocols/` beside the pointer's (MIT, from wlroots).

Three things differ from VNC:

- The virtual pointer is mapped onto the output layout, which is already in
  surface units. A point goes as it is at any scale, with no multiplying by
  the scale and no quarter picture to stay inside.
- The client stamps the events, and sway passes the times on to the window.
  So "two clicks 100 ms apart" and "a click 600 ms later" are the script's
  own times, as on the direct path, and the run waits for nothing.
- The keyboard protocol does not work modifiers out from keys. The client
  sends the keymap (a US layout compiled by xkbcommon, in shared memory) and
  then the modifier state after the Shift key, as a keyboard driver would.

```
input through a virtual pointer and keyboard: the window has a pointer and a keyboard
  ...
29 steps, 0 wrong; 8 control presses, 0 pointer events dropped
from the compositor: 24 button events, 46 key events
```

All 29 steps pass at 1, 1.25, 1.5, 1.75 and 2. Three ways of breaking it:

- The Shift key sent without the modifier state: 19 steps fail. Shift-Tab
  becomes Tab, and focus is lost from there on.
- The script's times ignored, with the pointer's own clock ticking a
  millisecond a click: only "a click 600 ms later is one click again"
  fails, as it should.
- The point multiplied by the scale, as VNC needs, at 1.5: all ten steps
  that click fail.

### The wheel through sway

`--scroll` fed the window's scroll total directly and named the list as the
target, so neither the compositor's events nor the question "what is under
the pointer" was ever tested. With `--virtual` it is an eight-step script
through the same virtual pointer, each step checked three ways (eight steps
then; twelve since "A fling, after the fingers lift"):

- where the list ended up;
- how many `axis`, `axis_discrete` and `axis_stop` events the window was sent;
- which box `Tree.scrollTargetAt` found under the pointer.

A wheel's notch is sent the way a mouse sends it, as 15 units with
`axis_discrete`, one frame per notch. The compositor then passes on both the
distance and the notch, and the window must act on only one of them. A
touchpad sends distances with no notches, down to a 256th of a unit (the
smallest step a `wl_fixed` holds), and then `axis_stop`. The distances are in
surface units at every scale, so the expected offsets are the same at 1.5 as
at 1.

```
  a notch of the wheel down, over the list -- ok: at 15, want 15; 1 axis, 1 discrete, 0 stop events; given to the list
  three notches between two frames, added up -- ok: at 60, want 60; 3 axis, 3 discrete, 0 stop events; given to the list
  a notch back up -- ok: at 45, want 45; 1 axis, 1 discrete, 0 stop events; given to the list
  two fingers on a touchpad, in fractions of a unit -- ok: at 51.503906, want 51.503906; 4 axis, 0 discrete, 1 stop events; given to the list
  the wheel over the OK button, where nothing scrolls -- ok: at 51.503906, want 51.503906; 2 axis, 2 discrete, 0 stop events; given to nothing
  sideways over the list, which has nothing to the side -- ok: at 51.503906, want 51.503906; 2 axis, 2 discrete, 0 stop events; given to the list
  (since the list scrolls on both axes: "sideways ... scrolls it on the other axis", across 30, and "and sideways back")
  far past the end -- ok: at 429, want 429; 300 axis, 300 discrete, 0 stop events; given to the list
  and far back past the top -- ok: at 0, want 0; 400 axis, 400 discrete, 0 stop events; given to the list
8 steps, 0 wrong; from the compositor: 713 axis, 709 discrete, 1 stop events
```

The output above is from scale 1.5. All eight steps pass at 1, 1.25, 1.5,
1.75 and 2. The output has to be 900x560 surface units (`resolution
1350x840 scale 1.5`, and so on): at 1080p the whole list fits, there is
nothing to scroll, and the script says so and stops. Each of these ways of
breaking it fails where it should:

| Broken how | Steps that fail |
|---|---|
| `axis_discrete` acted on as well, so a notch counts twice | 6 of 8 (the two that hit the ends still pass) |
| The distance rounded to whole units | 3: the touchpad step, and the two after it that check the same offset |
| The distance multiplied by the scale | none at 1; 6 at 1.5 |
| The list named as the target, as the old `--scroll` did | 2: over the button, the list scrolls anyway |

**Two bugs in the old `--scroll` came out of this.** Run directly under sway
at 1.5, it never finished:

1. The demo rebuilds the tree when the scale changes, and a new tree starts at
   the top. The list jumped from 228 to 0 when the window went from the
   integer guess to the fractional scale.
2. The script turned its direction every twenty steps that *moved* the list.
   A step that met the top did not move it, so the count stopped and the
   script kept scrolling up forever.

The rebuild now puts the list's offset back, in layout units and clamped by
`scrollBy`. The script counts the steps it sends. To show that the offset is
kept, the wheel script was run with the scale changed live, from 1.5 to 2,
with the resolution changed as well so the window stays 900x560 units. All
eight steps pass. With the offset not put back, 5, 3 or 1 steps fail,
depending on which step the change landed in. The Mac window rebuilds its
tree in the same way when it moves to another display, and now keeps the
offset in the same way. That change compiles, but has not been run: the Mac
here has only one display.

When this script was written, the list's end was not the same at every
scale: 423 units at 1, 429 at 1.5 and 436 at 2, in the same 900x560 window.
The script works out the end from the tree, so it passed anyway. The fonts
were the cause, and the end is now 423 at every scale (see "The same layout
at every scale").

### `--mutter`: a real input method behind the keys

The paths above put input into the window through a compositor; this one is
not a smaller version of them. `--virtual` does keys *and* pointer, at five
scales, and is the way to check the script. What `--mutter` has that nothing
else here does is **a real input method on the other end of the keys** — and
on its first run it found a bug none of the other paths can reach.

It is `org.gnome.Mutter.RemoteDesktop`, mutter's own interface on the session
bus, with `NotifyKeyboardKeysym`. `tools/mutter.zig` is that and nothing else.
The compositor is a GNOME session the developer is already logged into, with
whatever input method they actually use attached — here ibus-bamboo 0.8.5,
Vietnamese Telex.

Two things it is worth being exact about.

**The connection owns the session.** Mutter destroys a session when the D-Bus
connection that created it goes away, so a `gdbus call` creates one that is
already gone before anything can be sent to it — found by introspecting the
returned object and getting an empty interface back. The tool keeps a private
connection and ends the session by closing it.

**The pointer is not on this path.** `NotifyPointerMotionAbsolute` wants
screen coordinates and a ScreenCast stream; `NotifyPointerMotionRelative`
wants a delta from wherever the pointer is. Both need to know where the window
is, and a Wayland client cannot know that — a surface has no position. That is
the same fact from the other side as sway's virtual pointer being *mapped onto
the output layout*: there, the compositor is told how to place the points, so
the client never has to know. Mutter's interface has no equivalent. So
`--mutter` sends keys and leaves the clicks direct, and the counters say which
is which:

```
keys through the compositor: mutter's remote-desktop session /org/gnome/Mutter/RemoteDesktop/Session/u3
...
29 steps, 0 wrong; 8 control presses, 0 pointer events dropped
from the compositor: 0 button events, 44 key events
sent to the compositor: 46 key presses and releases
```

Sent is printed beside received because the two differ, and the difference is
information rather than a fault: **46 sent, 44 arrived.** The two that did not
are the presses of the letter typed while the field had focus. An input method
that takes a key does not forward it — the client is told about the preedit
instead — so a swallowed press is the input method working. Mutter also holds
a Shift sent as a keysym, which Weston's VNC backend drops: the five Shift-Tab
steps pass here with no key codes and no modifier state sent by hand.

**The bug.** Three steps failed on the first run, and all three were about the
letter `x`:

```
  a letter types into the field Tab reached that way -- WRONG
  a letter types into it again -- WRONG
click refused: a composition is in progress
  a click in the field focuses it and places the caret, in one click -- WRONG
```

The first two were the *script* being wrong, and wrong in a way no run without
an input method could show. ibus-bamboo turns the first letter of a syllable
into a preedit, so the document does not grow and `s.len == before + 1` is
false. What the step is about is that the key was routed to the field rather
than to the focus layer or the button — and with an input method attached, the
preedit is the proof of exactly that. The check is now "the document grew by
the letter, or the preedit holds it", which reduces to the old one when
nothing composes. Step 10 gained the mirror of it: "a letter with the button
focused types nothing" now has to mean nothing anywhere, preedit included.

The third was a real bug. `Window.focusTextInput` disabled text input when
focus left the field but left the document's preedit standing — provisional
text that no input method owned any more. The field refuses the pointer while
a composition is open, so a click back into the field was refused for the rest
of the run: **the field had become permanently unclickable.** `tiLeave` had
this right for the case where the *surface* loses text-input focus, with a
comment saying why; the case where the surface keeps focus and the widget does
not was missed. Both now call one `dropOrphanedPreedit`, which is where the
rule is written down. Taking that one call back out brings the refusal
straight back — so the call site is measured, and the unit test beside it
covers the function.

What a real engine did, once the keys went through it:

```
0 keystrokes handled, 6 left for the application
  text-input focus gained 1 times, 1 resyncs sent, 1 stale `done` events
  input-method events: 12 done, 6 preedit, 2 commit, 0 delete_surrounding
```

**6 preedits and 2 commits**, where every run before this one had zero of
each: composition had only ever been driven through `ui.input_method.apply`.
The stale-`done` path fired too — one arrived, one resync was sent — and until
now that had a unit test and no measurement.

Over four runs the steps, the key counts, the preedits, the commits, the
resync and the stale `done` were the same every time. `done` was not: 10, 12,
12 and 13. That is the input method deciding how many times to commit its
state, which is its business and not something to assert on — the numbers
beside it are the ones that mean anything. The same script on the same
machine without `--mutter` reports `0 preedit, 0 commit`: the input method is
advertised and gains focus, but no key reaches the compositor, so ibus sees
none.

Not on this path: the pointer, and so mutter's own routing of a click to a
surface. sway's is measured above; mutter's is not.

### The first frame at the fractional scale

sway sends `preferred_scale` when a surface enters an output, and a surface
enters an output only once it has a buffer. So the window drew its first
frame at the outputs' whole-number guess, 1800x1120 at 2 on a 1.5 display.
A frame later the real scale arrived, and the fonts, the atlas and the tree
were thrown away and built again.

`Window.openWith` now maps the window first with one transparent pixel,
which the viewport stretches over the whole window, and waits for the
scale. It stops waiting at whichever comes first:

- the scale arrives;
- the compositor has shown the empty window, and one more round trip brings
  nothing;
- half a second passes.

The application then creates its swapchain and its fonts once, at the right
scale. `Window.settled` says which of the three happened and `settle_ns` how
long it took. `Options.settle_scale` turns it off, and the demo's
`--no-settle` is the old way.

| sway at | first swapchain, waiting | first swapchain, `--no-settle` | rebuilds, waiting / not |
|---|---|---|---|
| 1 | 900x560 at 1 | 900x560 at 1 | 0 / 0 |
| 1.25 | 1125x700 at 1.25 | 1800x1120 at 2 | 0 / 1 |
| 1.5 | 1350x840 at 1.5 | 1800x1120 at 2 | 0 / 1 |
| 1.75 | 1575x980 at 1.75 | 1800x1120 at 2 | 0 / 1 |
| 2 | 1800x1120 at 2 | 1800x1120 at 2 | 0 / 0 |

sway answered within the same millisecond every time, even for a window
opened on a workspace nobody was looking at. Weston 14 offers no fractional
scaling, so nothing is waited for there, and its runs are unchanged.
`--capture --screencopy` still finds 0 pixels different at every scale.

This exposed a gap in the live-change check, now that the demo opens
faster. The check presents a frame, captures it, then has the compositor
capture the output. A `swaymsg ... scale` that lands between those steps
makes the compositor show the old buffer at the new scale, and 1.8 million
pixels differed. At HEAD this failed whenever the change came within a
second of starting, and a later change came after the demo had already
exited, so no live change was being checked at all. Now the check does one
round trip with the window after the compositor's capture. If the scale
changed meanwhile, it says so, fails nothing, and checks again at the new
scale, as after any change:

```
the scale changed to 1.25 while the compositor's picture was taken; checked again at it
the compositor's picture of the output, 1800x1120; the frame presented at scale 1.25 (fractional), 1800x1120: largest channel difference 0, 0 pixels differ
```

2 to 1.25, 1.5 to 2, 1.25 to 1.75 and 1.75 to 1, each at 0.3 and 0.6
seconds, all pass. 1.25 to 1.75 needs an output whose size is whole in
units at both scales (1260x700). At 1125x700 the window at 1.75 is 642
units, which is 1124 pixels against the output's 1125, and the check
rightly says the two differ.

### A fling, after the fingers lift

On a Mac, AppKit sends a touchpad's momentum as scroll events of its own. On
Wayland the compositor sends the fingers' distances (`axis` with source
`finger`) and then `axis_stop` when they lift, and what follows is up to the
client. GTK and Qt each have a kinetic scroller. Without one, the list stopped
dead the moment the fingers left the pad.

`ui.kinetic.Kinetic` is in the core and has no platform in it:

- **The velocity comes from the events' times, not from when they arrived.**
  The compositor stamps each event, and the stamps record what the fingers
  did, where arrival records what the scheduler did. It is the movement over
  the last 100 ms before the last sample. Fingers that rested more than 50 ms
  before lifting meant to stop, and anything slower than 100 units a second
  does not fling.
- **The fling is a function of time, not a sequence of steps.** The offset
  `t` after the lift is `v0 * tau * (1 - e^(-t/tau))`, and it ends when the
  speed falls below 10 units a second. Each step returns the distance from
  the previous one, so the whole fling is exactly `tau * (|v0| - 10)` along
  `v0`, however the frames fall. A test therefore knows where it ends, and a
  dropped frame does not shorten it. `tau` is 325 ms, the time constant
  iOS-like scrollers use. That is a choice, not a measurement.
- The fingers back on the pad, a wheel, or any button press stops it. So
  does the application, when the box it scrolls is at its end
  (`Window.stopFling`); otherwise it would ask for frames for a second and a
  half and draw nothing new in them.

The Wayland window samples `finger` axis events with their stamps, starts the
fling on `axis_stop`, and adds it to `takeScroll`.

`--scroll --virtual` has four more steps. The virtual pointer now spaces
finger events as asked and lifts after a chosen rest. The old step whose
fractions came a millisecond apart (2000 units a second) now holds still for
200 ms before lifting, so that it means what it did before.

```
  a flick, lifted while moving, which carries on -- ok: at 235.75392, want 235.7539; 5 axis, 0 discrete, 1 stop events; given to the list
  a flick up, longer than the way back, which stops at the top -- ok: at 0, want 0; 5 axis, 0 discrete, 1 stop events; given to the list
  the same flick down, fingers resting 80 ms before they lift: no fling -- ok: at 25, want 25; 5 axis, 0 discrete, 1 stop events; given to the list
  a flick caught by a click before it could move -- ok: at 50, want 50; 5 axis, 0 discrete, 1 stop events; given to the list
```

The flick is 5 units every 10 ms, which is 500 a second, so it should carry
on for 0.325 * 490 = 159.25 units past the fingers' 25. It lands within
10^-4 of that at 1, 1.25, 1.5, 1.75 and 2, and the script waits for each
fling to end before checking. All twelve steps (thirteen now, see "An atlas
that grows") pass at all five scales, and
with the scale changed from 1.5 to 2 during the run. Breaking it:

| Broken how | Steps that fail |
|---|---|
| The lift starts nothing | 2: the flick stops under the fingers, and nothing reaches the top to be stopped |
| Velocity from arrival times, not stamps | 2: the five events arrive together, so there is no velocity |
| The demo never stops a fling at the end | 1: the fling at the top is never stopped |
| A click does not stop it | 1: the caught flick goes on to 209.25 |
| Resting fingers fling anyway | 6, and the core's own test |

`zig build test` covers the core's six tests:

- the total distance, and that the same total comes out of regular and of
  irregular frames;
- resting fingers, slow fingers and a single movement;
- the 100 ms window, in two axes sent as two events with one stamp;
- a stop by the fingers or a cancel;
- stamps that wrap the 32-bit millisecond clock.

`test-input` drives the listeners.

### Every compositor check, in one command

The checks above that need a compositor lived in shell scripts outside the
repository, run by hand. Two things went wrong with that:

- When the demo's list began to scroll on both axes, the wheel script's
  sideways step started expecting the wrong thing, and 7 of its 12 steps
  failed at HEAD. Nothing reported it until the script was next run by hand.
- Later, the scripts themselves were deleted with the scratch directory they
  lived in.

They are in `tools/` now, beside `vnc_demo.sh`:

- `sway_demo.sh` runs the demo under a headless sway of its own.
- `weston_demo.sh` runs it under a headless Weston.
- `compositor_checks.sh` runs every check, each under a fresh compositor:

```sh
zig build install
VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json \
    sh tools/compositor_checks.sh ./zig-out/bin/window_demo
```

```
ok    sway-1-focus                 5s  29 steps, 0 wrong
ok    sway-1-wheel                 4s  13 steps, 0 wrong
ok    sway-1-capture               1s  reference within 2; compositor: 0 pixels differ
ok    sway-1-cursor-shape          2s  6 steps, 0 wrong
  ... the same four at 1.25, 1.5, 1.75 and 2 ...
ok    sway-rescale                 5s  reference within 2; compositor: 0 pixels differ; the scale changed 1 times, to 1.75 last (from fractional)
ok    sway-atlas                   6s  reference within 2; compositor: 0 pixels differ; the glyph atlas grew 7 times, to 130x4096, 30% full
ok    weston-1-capture             0s  reference within 2
ok    weston-1-focus               8s  29 steps, 0 wrong
ok    weston-1-scroll             14s  200 scrolls
ok    weston-1-sweep               6s  180 frames
  ... the same four at 2 ...

30 passed, 0 failed, 0 skipped; logs and images in /tmp/zuk-checks-b
```

It takes about two minutes on the Linux VM, under lavapipe. Each check runs
in a directory of its own, so the repository's `docs/` is never written. The
directory keeps the check's log and the images it wrote. A pattern picks
checks by name, so `'wheel|rescale'` runs six.

A check passes when the demo exits with 0. Two checks also need something to
have happened, and they fail if the demo does not say it did:

- `sway-rescale` needs the scale to change while the window is up.
- `sway-atlas` needs the atlas to grow.

`--capture` used to report its difference from the software reference
without judging it. `--max-difference N` now makes it fail above `N`. The
checks pass 2, which is what lavapipe gives here at every scale with LCD
text. The flag is off by default, because the bound belongs to a driver, and
a machine that has not measured its own has no number to hold it to.

To compare two builds, run the checks once with each and diff the images:

```sh
ZUK_CHECK_DIR=/tmp/before sh tools/compositor_checks.sh ./before/window_demo
ZUK_CHECK_DIR=/tmp/after  sh tools/compositor_checks.sh ./zig-out/bin/window_demo
python3 tools/png_diff.py /tmp/before /tmp/after
```

`png_diff.py` needs only the standard library, because neither machine here
has PIL. It exits with 1 if any pair differs or has different sizes, and with
2 if a file is missing. The committed images make a poor baseline: fonts, the
driver and where a real pointer rests all change them from one machine to
another. Two runs of one build, compared this way, give 18 identical
images. sway and Weston at scale 1 also draw the same frame, to the pixel.

Breaking it:

| Broken how | What the script says |
|---|---|
| `axis_discrete` acted on as well as `axis`, so a notch counts twice | all five `wheel` checks fail: `WheelScriptDiverged; 13 steps, 8 wrong`; exit 1 |
| The scale changed ten seconds in, after the window has closed | `sway-rescale` fails: `never printed /the scale changed [1-9]/` |
| `--max-difference 1` | `PresentedFrameDiffers`, from a frame within 2 |
| `ZUK_TIMEOUT=2` on a 14-second check | `timed out` |
| `/bin/false` as the demo | every check fails with `exit 1` |
| No `sway` on the `PATH` | sway's checks are skipped; with nothing else run, exit 2 |
| A pattern that matches no check | `nothing was checked`, exit 2 |

The script leaves out three things:

- the VNC checks, which need Weston's VNC backend and a user with a password
  (`tools/vnc_demo.sh`);
- `--mutter`, which needs a GNOME session;
- anything on the Mac.

### On every push

The script found nothing new on its first run, and it still depends on
someone remembering to run it. `.github/workflows/ci.yml` runs it on every
push to `main` and on every pull request.

**Linux** runs on x86_64 and aarch64, in an Ubuntu 26.04 container. The
container is there for sway: the runners' Ubuntu 24.04 ships sway 1.9, which
has no `ext-image-copy-capture-v1`, so the capture and cursor checks could
not read the compositor's picture. The job runs:

- `test`, `demo`, `test-text`, `test-input`, `test-gpu`, `gpu-demo` and
  `check-macos`;
- all the compositor checks (31 since "What is under the pointer, as Orca asks").

The GPU is lavapipe and the compositors are headless, so the runner needs no
GPU and no display. If a check fails, the job keeps its logs and images as an
artifact.

The container installs `fonts-droid-fallback`, because a system with only
DejaVu has no font for `日本語`. Without it, "a character the family lacks is
shaped by a font that has it" has nothing to fall back to. That missing font
is also why the Linux VM here has always failed that one test.

**macOS** runs `test`, `demo`, `test-text`, `test-gpu` and `gpu-demo`, then
every Mac window check (see "Every window check, on a Mac and in CI").

Before the workflow was committed, its aarch64 steps were run in the same
container on an Apple-silicon Mac, and every step and all 30 checks passed.
The x86_64 steps could not be tried there. Rosetta will not run the x86_64
binaries Zig builds (`rosetta error: bss_size overflow`), and under it the
image's own `tar` cannot extract Zig either (`Function not implemented`). So
the x86_64 job, like the macOS one, ran for the first time on GitHub, and
all three jobs passed on that first run.

## A check that was not checking

Commits from the Linux machine kept saying "every Zig source compiles; only
the SDK is missing at link time", on the strength of
`zig build -Dtarget=aarch64-macos` reporting nothing but
`unable to find dynamic system library "freetype"`.

**That was wrong, and had been for several commits.** Linking a system library
the host does not have fails during library *resolution*, which happens before
semantic analysis runs — so a genuine type error in a macOS source produces no
diagnostic at all. Tested by putting one there on purpose:

```zig
const deliberate: u8 = "nope";
```

and watching the build report only the missing libraries. A real arity break
had already slipped through: `demo.refreshEditable` grew two parameters and
the macOS demo still called it with four.

`zig build check-macos` is the check that does run. It is
`build-exe -fno-emit-bin` with the link inputs dropped, which skips linking and
does analyse, and it fails on the line above. It knows the macOS module graph
by hand, which is duplication of the kind that fails loudly: a module renamed
on the other side makes the step error rather than quietly check less.

The first version of it reported success without running. A `Run` step with no
declared file inputs is cached on its argv, and the argv does not change when a
source does — the same failure in a new place, caught only because the negative
test was run as well as the positive one. `has_side_effects` makes it run every
time, which is what a check should do.

## macOS

Metal and AppKit, both reached through the Objective-C runtime: Zig cannot read
Objective-C headers, so every call is `objc_msgSend` cast to the method's C
signature, in [src/platform/objc.zig](src/platform/objc.zig). The window
delegate is a class **defined at run time** with Zig functions as its methods,
which is the mechanism `NSTextInputClient` and `NSAccessibility` need; it was
done first where it was two methods long, and the text view now uses it for
fourteen.

Metal rather than MoltenVK: MoltenVK would have reused the Vulkan backend
unchanged, at the price of a dependency not on a stock Mac and a translation
layer in front of the only GPU API Apple supports. The `CAMetalLayer` Metal
presents into is also the layer tier C composes native views beside, so it had
to be understood directly either way.

The Metal backend exposes the same offscreen surface as the Vulkan one, so
`tools/gpu_demo.zig` is one program for both. On an Apple M1 Pro:

```
GPU vs software reference, 504000 pixels:
  largest channel difference   1
  mean channel difference      0.0008
  pixels differing by > 1      0 (0.000%)
```

The same figures as RADV, to four decimal places. The shader is a third
transcription of the distance field, in Metal Shading Language, and **fast math
is turned off** for it: Metal enables it by default, and it licenses the
compiler to disagree with IEEE 754 in exactly the way a reference comparison
exists to catch.

The window is Retina, which Wayland's was not until later (see "Scale, on
Wayland"): the tree is laid out in
**points**, the drawables are two pixels per point, and the vertex shader scales
every length in the quad so the distance field is evaluated in pixels.
`--capture` compares the presented 1800x1120 frame against the reference drawn
at the same scale: **largest channel difference 1**, and still 1 after the
window is resized. That was measured before the window had text; with text it
is still 1, because the text is shaped for the scale rather than scaled (see
"Text on a Retina display").

![the frame the window server was handed, at two pixels per point](docs/demo-window-macos.png)

`./zig-out/bin/window_demo --sweep` built with `-Doptimize=ReleaseFast`:

```
180 frames in 1.50 s (119.9 per second; pacing is the display's, there is no sleep)
  frames that did any layout work   0 (0.0%)
  frames that rebuilt the scene     10 (5.6%)
  mean CPU on the 170 frames that changed nothing   1141 ns
```

That is with 569 glyphs in the scene; over eight runs the unchanged frame was
1.1-1.5 us, the same as before the window had any text, because a frame
where nothing changed does not look at a glyph.

Pacing is the 120 Hz display's: `nextDrawable` blocks when every drawable is
queued, which is FIFO present by another name. The layout counter is the same
zero as on Linux.

### Three things the Mac measured that were not expected

**The idle frame is cold cache, not work.** 1.3 us is five times the Linux
figure, so it was taken apart. Not the clock: macOS's `clock_gettime(MONOTONIC)`
turned out to have microsecond resolution, which is why the demos use
`CLOCK_UPTIME_RAW`. Not the scheduler: the thread is already at
user-interactive QoS. Running the same hit test, flush and scene build a
*second* time inside the same frame costs **130-153 ns**, against 1 500-2 000 ns
for the first pass. About 90% of the idle frame is the caches and branch
predictors the event pump and the Metal calls left behind. The toolkit's own
work is the 130 ns.

**Channel order is a name, not a reordering.** A `CAMetalLayer` offers
`BGRA8Unorm` and no eight-bit RGBA format, so every Mac meets the case the
Vulkan backend used to handle by swapping red and blue in the shader. Doing the
same here made the presented frame differ from the reference by **208 of 255 on
98.5% of its pixels**: a format names channels, and the shader's red lands in
the red channel wherever the format stores it. Only the copy out to RGBA swaps.
The Vulkan swap was the same bug, confirmed and removed; see the window section
above.

**Not needing a shader compiler moves the cost to start-up.** The Metal source
is compiled by `newLibraryWithSource:` at run time, because the build should
need nothing beyond the SDK, and in Xcode 26 the Metal compiler is a separate
download. A cold compile is **43-47 ms** (238 ms the first time the compiler
service itself starts); once the system's shader cache has it, **0.6 ms**.
Shipping a precompiled `.metallib` is the fix when it matters, and is not done
yet.

### The keyboard and an input method on macOS

A Mac text view never decodes a key. `keyDown:` hands the event straight back
to AppKit with `interpretKeyEvents:`, and AppKit runs the input method and the
user's key bindings and calls one of three methods: `insertText:` for text,
`setMarkedText:` for an input method's provisional text, or
`doCommandBySelector:` with what the key *means* — `moveWordLeft:` for
Option+Left, `moveToLeftEndOfLine:` for Cmd+Left, and whatever the user put in
`DefaultKeyBinding.dict`. So the window does not produce `KeyEvent`s for
editing at all. Its view, `ZigUIKitView`, is a class defined at run time that
conforms to `NSTextInputClient`, and the window edits the `Document` the
application attaches with `setTextTarget`.

That is why `editing.zig` changed. It took key events and decided that Ctrl
meant "by word", which is right on Linux and Windows and meaningless on a Mac,
where the meaning arrives already decided. Inventing a Ctrl so that
`moveWordLeft:` would come out right would have written Linux's chord into
the Mac path. So `editing` now has a `Command` — `word_left`, `select_all`,
`delete_to_doc_start` and the rest — and two ways in: `apply` maps a key event
with Linux chords onto one, and `input_client.commandForSelector` maps a
Cocoa selector onto one. Everything both platforms share is in `applyCommand`.

`src/input_client.zig` is the protocol itself, in core with no AppKit in it:
`setMarkedText`, `insertText`, `markedRange`, `selectedRange` and `substring`
over a `Document`, in UTF-16 `NSRange`s. `zig build test` covers it, including
the one rule every implementation has to get right: with no explicit
replacement range, new text replaces **the marked text, or else the
selection**, not the caret. The AppKit view only converts `NSString`s.

**macOS has the Windows shape**, and the document model took it without a
change. `setMarkedText:` puts provisional text into the client's storage and
asks for its range back, as TSF's `SetText` does; Wayland's preedit never
enters the document. `docs/text-and-accessibility.md` chose the model that can
hold both, and this is the first time a second platform tested that choice.

Two scripted runs drive the whole path with real `NSEvent`s:

```
./zig-out/bin/window_demo --type     # Mac chords, with the ABC layout selected
28 scripted keystrokes through AppKit: mean 117839 ns, worst 264375 ns
  insertText            19
  editing commands      9, refused 0
document: "Gõ "
the same edits with Linux chords through editing.apply: "Gõ " -- identical, selection included

./zig-out/bin/window_demo --telex    # Apple's Vietnamese Simple Telex
16 scripted keystrokes through AppKit: mean 4837138 ns, worst 13444625 ns
  insertText            15 (11 of them replacing text already there)
  setMarkedText         0 (and 0 cancelling)
  substring queries     72, rectangle queries 0
document: "Gõ vào đây: tiếng tiếng Việt "
expected "Gõ vào đây: tiếng tiếng Việt " -- composed
```

`--type` is the Wayland demo's script in Mac chords — Cmd+Left, Option+Right
twice, Shift+Cmd+Right, `X`, Option+Backspace — and the document it leaves,
selection included, is the one the same edits with Linux chords leave through
`editing.apply` with no window at all. `--telex` selects the input source, types
`tieengs Vieetj` as key codes, and puts the user's input source back.

![Simple Telex mid-word: the input method has already rewritten Vieet to Viêt in the document](docs/demo-typing-macos.png)

What the Mac measured that nobody had written down:

**Apple's Simple Telex never marks text.** Every spike so far composed Telex
as provisional text — a Wayland preedit, a TSF composing range — and this
input method has neither. Each key is an `insertText:` with an explicit
replacement range that rewrites the syllable in place: with `tiêng` in the
document, `s` is `insertText("tiếng", replacementRange: 23..28)`. No underline is ever shown
because nothing is ever provisional, and the replacement range is not an edge
case to be clamped but the entire mechanism — in UTF-16 units. The field already
held `Gõ vào đây: tiếng Việt ` when this was measured, which is 23 units and
31 bytes, so a client that read the range as bytes would have rewritten the
middle of `Việt` instead. This is a third shape, beside "outside
the document" and "inside it, marked": inside it and final, rewritten.

**The input method reads the document about five times per key** — 72
`attributedSubstringForProposedRange:` calls for 16 keys — to see the syllable
it is about to rewrite. A keystroke through it costs **4.8 ms on average,
13 ms at worst** (5.4 and 24 in an earlier run), against 0.12 ms for one that
goes only through the key bindings. Almost all of that is the round trip to the input method's process;
it is why `substring` returns a borrowed slice and allocates nothing.

**A synthesised key event does not reach an input method unless Core
Graphics made it.** An `NSEvent` from `keyEventWithType:...characters:` goes
through the key bindings normally, and Apple's Vietnamese input method ignores
it: every key arrives as a plain `insertText:` of its own character, with 5
context queries in the whole run instead of 72. Made with
`CGEventCreateKeyboardEvent` and wrapped by `eventWithCGEvent:`, the same key
codes compose. Hence two calls on the window: `sendKey` for text a layout
cannot type and for the key bindings, `sendKeyCode` for input methods. Neither
needs accessibility permission, because both are delivered to this window
rather than posted to the system.

**Two spaces are not two spaces.** When the field's initial text gained a
trailing space and the script still typed a leading one, the document came
out as `tiếng. tiếng Việt`: Simple Telex turned the pair into ". ", as the
macOS double-space shortcut does, with one more replacing `insertText:`. A
toolkit sees this only as an input method rewriting text it already
committed — which it is — so nothing in it needs to know the rule exists, but
a test that types two spaces has to.

**The line the input method logs once per key is macOS's, not the
window's.** Every key through Simple Telex prints `ERROR:
getApplicationProperty: called with invalid property` to stderr, and the
first also prints `error messaging the mach port for
IMKCFRunLoopWakeUpReliable`. It had been put down to the demo not being an
application bundle; it is not that. The line comes from AppKit's
`-[NSTextInputContext _valueForTIProperty:]`, called when the input method's
process asks the application for a property over XPC. That method handles
properties 1 to 17, and Simple Telex asks for 18 on every key, so AppKit logs
and answers nil before it looks at the client or the bundle. The demo run from
inside an `.app` with an `Info.plist` logs the same 15 lines, and so does an
`NSTextView` of Apple's own, in a bundled Swift application typing `tiếng `
the same way: 8 keys, 8 lines. Nothing a client does changes it, and nothing
is lost by it -- the 18 is answered nil to every application.

Cmd+A is not a key binding on a Mac but the Select All menu item's key
equivalent, so the application menu gained an Edit menu with that one item.
Cut, Copy and Paste need the pasteboard and are left out rather than added
inert.

### Live resize

While the user drags a window's edge, AppKit runs its own event loop inside
`sendEvent:` and does not return until the button comes up. A program that
draws after `pump` therefore draws nothing for the whole drag, and the window
shows its last frame stretched to each new size. Measured, with the corner
dragged 240 by 140 points in 30 steps:

```
./zig-out/bin/window_demo --resize --no-live
live resize: 900x560 -> 1140x700 points in 691 ms
  live resizes 1, size changes during them 30, frames drawn during them 0
```

AppKit does call the view's `setFrameSize:` at every step, so that is where
the window calls back (`Window.setLiveFrame`), with the new size already in
`width`, `height` and `scale`. The demo's callback does what its main loop
does on a resize — new drawables, a full layout, a scene, a present — with
the main loop's state reached by pointer, since the loop is suspended
underneath the call and its locals are where it left them. For the drag only,
the layer presents with the Core Animation transaction, and the swapchain
then commits, waits until the work is scheduled and presents on the calling
thread, which is Apple's documented sequence for keeping a frame and the
window's new size on screen together. In a release build:

```
./zig-out/bin/window_demo --resize
live resize: 900x560 -> 1140x700 points in 703 ms
  live resizes 1, size changes during them 29, frames drawn during them 29
  frame 15 of the drag, 2040x1260 pixels, against the reference at that size: largest difference 1, 0 pixels over 1
  drawing a frame inside the drag: mean 1583 us, worst 6101 us
```

A frame for every step, the drag no slower, and the frame captured halfway
through the drag is the software reference at that size, not a stretched
copy of an older one.

**A drag made inside the process does not resize the window.** The first
version of `--resize` posted mouse events to the application's own queue and
pressed on the corner, at three positions on and around it: zero live
resizes. The window server runs the drag, so the test posts Core Graphics
events where a mouse would — which moves the user's pointer for under a
second, and puts it back — from a thread, so that the main loop is pumping
when the press arrives, as it would be for a person.

Whether the transaction removes the wobble a drawn edge can show during a
resize is something a person sees and a capture does not; the capture shows
the frame is right, not when it reached the screen.

### The pointer in the field

What a click does is decided in core, like what a key does: `editing.press`
and `editing.drag` take a position in the text and a click count, and carry the
rules every desktop text field shares — one click places the caret, Shift-click
extends from the anchor, two clicks select a word, three select the line (all
of it: the field is one paragraph), and a drag that began with two clicks extends a
whole word at a time and keeps the word it started on. Eight tests, no pointer.
The Mac view adds `mouseDown:`/`mouseDragged:`, offering each event to the
input method first, which is where a click inside a composition belongs; if
the input method declines, the composition is committed before the caret
moves, which is what `canEditNow` would otherwise refuse.

A position in the text is **two numbers, and the first version used one.**
`TextRun.byteAt` rounds to the nearer caret boundary, which is right for a
click; a double-click on the right half of a word's last letter then rounds to
the boundary *after* the word, and selects the space. `--click` found it on the
first run. So a hit is `Hit{ caret, char }`, with `TextRun.clusterAt` giving the
character under the pointer, unrounded, and the word gestures use that.

`--click` sends real mouse events at positions read from the layout — found by
substring, so the script follows the text rather than pixels:

```
  a double-click selects the word: "này" -- ok
  Shift-click extends it: "này tự xuống" -- ok
  a click places the caret: "" -- ok
  a drag selects: "ô này tự xuống dòng" -- ok
  a double-click dragged back extends by words: "này tự xuống dòng" -- ok
  a drag off the right of the first line: "này tự xuống dòng … đi được" -- ok
  a drag onto the next line selects across the break: "này tự xuống dòng … đi được giữa các " -- ok
  a drag out of the bottom of the field: "này tự xuống dòng … Gõ thử: tiếng " -- ok
  a triple-click selects it all: "Gõ vào đây: … Gõ thử: tiếng " -- ok
  a click outside the field changes nothing: "Gõ vào đây: … Gõ thử: tiếng " -- ok
10 gestures, 0 wrong; 13 presses reached the field, 0 the input method
```

(Elided here; the run prints the whole selection.) The words are past the
popover, which covers the start of both lines: the script used `vào` until the
popover grew a paragraph, and a press there is now the popover's — see
[What is on top](#what-is-on-top).

The same hit test answers `characterIndexForPoint:`, which an input method
asks when the user clicks into its marked text, and VoiceOver can now move the
caret: `setAccessibilitySelectedTextRange:` is the one write the accessibility
tree accepts, going to the window's document through the same refusal as every
other caret move. `ax_probe` sets the range to `tiếng` and reads it back.

### Lines on the Mac

The field wraps, and three things on the Mac had assumed it did not.

**The pointer reads y.** `editableHit` asked the run for the byte at an x, and
on a wrapped run every line starts at x zero: a click on the second line landed
on the first. It now finds the line from y and the byte on it
(`Wrapped.byteAt`), and the character under the pointer the same way
(`Wrapped.clusterAt`, the per-line version of `TextRun.clusterAt`). A drag
that leaves the field to the right stops at that line's end; one that leaves it
below goes to the document's end, which is how a selection is dragged to
either end.

**The key bindings mean lines now.** `moveUp:` and `moveDown:` were keys passed
on to the application; they are `line_up` and `line_down`, and the window
keeps the column between them (`editing.Options.goal_x`), forgetting it on any
edit, click or other movement. A field with no lines to move between still
reports them unhandled, and the view then passes them on as keys, as before.
Cmd+Left and Cmd+Right are `moveToLeftEndOfLine:` and `moveToRightEndOfLine:`
and go to the line's ends; Cmd+Up and Cmd+Down stay the document's; Cmd+Backspace
is `deleteToBeginningOfLine:` and deletes to the start of the line, through two
new commands, `delete_to_line_start` and `delete_to_line_end`. Ctrl+A and
Ctrl+E are paragraph commands on a Mac and stay at the document's ends, since a
field is one paragraph until it takes a newline. `--type` now sends Down, Up,
and Cmd+Down then Up and Down — the vertical keys the Wayland script gained —
and the Linux side of the comparison wraps the text before every keystroke,
with the same font to the same width, so that both sides are asking about the
same lines:

```
33 scripted keystrokes through AppKit
  editing commands      14, refused 0; 3 moved between lines
  layout on demand      1 (geometry asked for before the frame laid the text out)
the same edits with Linux chords through editing.apply: … -- identical, selection included
```

**A line table can be one keystroke old.** The window lays the field out once
per frame, and AppKit can deliver several events in one turn of the event
loop: a letter and then a Down arrow, or an input method that inserts and then
asks where the caret is. The second asks about lines that describe text which
is not there any more. So `TextTarget` has a `sync` callback, and the window
calls it before any geometry is read — by the pointer, by the line commands,
by `firstRectForCharacterRange:`, by an accessibility client — when the bytes
changed since the application last said the geometry was current
(`textGeometryChanged`). `--type` sends its first Down in the same turn as the
last Backspace, and the counter shows the one layout that caused. That case
does not *need* it — four characters off the end move no line break, and the
run with the callback disabled ends identically — so it shows the path runs,
not that it is necessary; a test that needs it is one where the edit moves a
break above the caret, and the script does not have one yet.

Two rules about the ends of lines changed in core on the way, both pinned by
tests. **Past the end of the last line is the end of the paragraph, trailing
space included.** A click there used to land before the field's final space,
so the next word typed ran into the last; on a line that is not the last, the
caret still stops where the ink does, before the space that wrapped it. End
and Cmd+Right follow the same rule. And **a line's span, for a screen reader,
includes its trailing space**, while the caret after that space is drawn on the
next line: `Wrapped.lineOwning` and `Wrapped.lineOf` answer those two
different questions.

Accessibility reads the lines too. `AXRangeForLine`, `AXLineForIndex` and
`AXInsertionPointLineNumber` were stubs that said everything is line 0; they
read the same line table now, which is how VoiceOver reads a field line by
line. `ax_probe` walks the lines until it is told there are none left and
checks they read back as the whole text:

```
  line 0: "Gõ vào đây: ô này tự xuống dòng khi chữ dài hơn bề ngang của nó, và mũi tên lên xuống đi được "
  line 1: "giữa các dòng. Gõ thử: tiếng "
  AXRangeForLine: 2 lines that read back as the whole text -- ok
  AXInsertionPointLineNumber 1 is the last line, where the caret is -- ok
  AXLineForIndex(117) puts "tiếng" on line 1 -- ok
  the second line's bounds are below the first's -- ok
```

The window also wraps again when it is resized, and on every step of a live
resize, since the field is as wide as the window lets it be. The selection
across the break, as presented, against the software reference (largest
channel difference 1):

![A selection across a line break](docs/demo-selection-macos.png)

### The cursor

An I-beam over the field, an arrow elsewhere, and an I-beam for the whole of
a drag that began in the field, wherever the pointer goes — the drag is still
selecting, and AppKit's text view and GTK's entry both keep it.
`src/cursor.zig` has the vocabulary (`arrow` and `text`, the two shapes every
platform has and agrees on, with their AppKit, Wayland and Win32 names) and
that one rule, with a test. Which shape is under the pointer is the
application's to say, since only it has hit-tested the tree; the window shows
it (`Window.setCursor`).

**The cursor is a level, not an edge.** The cursor is the whole screen's,
and other things set it behind a view's back: AppKit at the window's resize
edge, the window the pointer came from. Setting it only when the
application's answer changes would leave the wrong one up until the pointer
crossed into the field and out again — the last step below, run with the
check removed, is exactly that. So every `pump` compares AppKit's current cursor with the wanted one,
and sets it again if they differ — while the pointer is over the content and
the application is active, so that a window in the background does not fight
the one in front. Cursor rectangles are AppKit's own answer, and they are the
wrong shape for this toolkit: areas registered in advance, where the
application hit-tests a laid-out tree every frame and already knows.

`--cursor` moves the real pointer for about a second — over the field, off
it, a press in the field held while the pointer is off it, the release, back
over the field, and then a crosshair set the way another application would —
and puts it back. Each step is checked against `NSCursor.currentSystemCursor`,
which is what the screen shows, not what this program last asked for:

```
  the pointer over the field: text, highlighted -- ok
  the pointer off it: arrow -- ok
  the pointer on the popover, over the field: arrow, highlighted -- ok
  a drag that began in the field, off it: text -- ok
  the drag released: arrow -- ok
  back over the field: text -- ok
  a crosshair set behind the window's back: text -- ok
7 steps, 0 wrong; the cursor was set 6 times
```

Both rules were run with themselves switched off, and each test fails then:
without the check in `pump` the last step shows "another shape"; without the
drag rule the third shows an arrow. `currentSystemCursor` returns a new object
each time, so it is matched to an arrow or an I-beam by hot spot and image
size.

### Focus

Two things take focus in the demo, the field and the popover's button, and
`src/focus.zig` has the rules in core: where Tab goes, what a click does to
focus, Space on a button, and a button pressed with the pointer. Six tests,
no window.

It runs **over the accessibility tree, not the layout tree.** What can take
focus is exactly what a screen reader is told is focusable, so the two cannot
disagree; the layout elements that are not things — a caret's boxes, a row's
gap — are candidates for neither; and focus order is the accessibility tree's
order, which is reading order. A press lands on the nearest registered node,
so a click on the field's text is a click on the field.

**The platforms disagree twice, and both are options.** On a Mac, Tab stops at
buttons only when keyboard navigation is on (System Settings, Keyboard), and a
click on a button presses it without taking focus from the field — a Mac user
who clicks OK and goes on typing expects the text to land where it did. GTK and
Windows do the opposite on both counts. `focus.Options.mac` is the first;
the defaults are the second; the window asks AppKit for the setting at each
Tab. A press on something that cannot take focus — a label, the background —
leaves focus where it is, which every desktop platform does and a web page
does not.

A button **fires on a release over itself**, and a release anywhere else backs
out of the click; while held it looks pressed only while letting go would
press it. Space presses a focused button. Enter does not: in a dialog it means
the default button wherever focus is, and that is the dialog's to decide.

The window side is two hooks:

- `Window.setPointerHook` tells the application about every press, drag and
  release in the content **before the text target sees it**. A press is where
  focus moves, so a click on the unfocused field has to focus it and place the
  caret in one event: the application attaches the field from inside the hook
  and the press reaches it. Run with the hook called afterwards, `--focus`'s
  last step fails — the first click only focuses.
- With nothing editable focused, the view has **no input context**. AppKit
  sends keys through the first responder's input context, and the view is the
  first responder whatever has focus inside it. Run with the context left
  attached, Telex kept state from the keys it was given while the button had
  focus, and later took a mouse press for itself — the click on the button
  never arrived, and two steps fail. Without an input context, AppKit's key
  bindings call `NSResponder`'s one-argument `insertText:` rather than
  `insertText:replacementRange:`, and a view that implements only the second
  loses Space: that was the first failure of the first run.

**A click needs a hit test that knows about layers, and the tree's does not.**
The button is in the popover, which hangs out of the sidebar row that owns it.
`Tree.hitTest` descends by containment and never enters the popover, and
ignores layers anyway, so the first run's clicks on the button landed on what
was underneath. `Scene.hitTest` walks the primitives back to front in drawing
order, inside each one's clip, and answers with the element painted frontmost —
the hit test the tree's own comment had said belonged to the scene. (It walks
boxes now rather than primitives, and hover uses it too: see
[What is on top](#what-is-on-top).)

`--focus` runs with Telex as the input source, so that a letter typed with the
button focused would compose if the input method were still attached, and so
that composing again after Shift+Tab shows it came back:

> **This capture is of the eleven-step script**, from before the popover had a
> check box in it. It is twenty steps now, and that version has not been run
> on a Mac — though its distinctive rule, that a click presses a control
> without focusing it, is checked on Linux by
> [the pointer walk](#the-pointer-half-and-both-platforms-rules-also-with-no-window),
> which runs `focus.Options.mac` over the same interface.

```
  Tab moves focus to the button -- ok
  Space presses it, and types no space -- ok
  a letter with the button focused types nothing -- ok
  Shift-Tab goes back to the field -- ok
  Telex composes in it again: aa is â -- ok
  a click on the button presses it and leaves focus in the field -- ok
  a press on the button let go off it presses nothing -- ok
  a click on a label leaves focus where it was -- ok
  Tab away to the button -- ok
  a click in the field focuses it and places the caret, in one click -- ok
  a click on the popover where it covers the field leaves the caret alone -- ok
11 steps, 0 wrong; 2 button presses, 0 mouse presses taken by the input method
```

It forces Tab to stop at buttons whatever the setting, because it tests the
order rather than this Mac's preferences. One ordering it found: keys are
queued for the frame and a press is handled as it arrives, so a Tab and a
click sent in the same frame happen click first. A person cannot do both in
eight milliseconds; a script can, and the script now gives each its own step.

Focus moves are also accessibility focus: the tree's focus follows, and
`AXFocusedUIElementChanged` is posted.

### Scrolling on the Mac

`scrollWheel:` adds up what AppKit reports, as the Wayland window adds up
`axis` events, and the frame loop asks the same question of both:
`takeScroll`, then `Tree.scrollTargetAt` at the event's position and
`Tree.scrollBy`. A trackpad or a Magic Mouse reports **points**
(`hasPreciseScrollingDeltas`); a wheel reports **lines**, which are multiplied
by `NSScrollView`'s line — 10 points, measured rather than guessed. AppKit's
deltas are positive when the content should move down, which is the opposite
of the tree's, and natural scrolling is already folded into them.

It found **a bug in core that both platforms had**: `scrollTargetAt` took any
box with content past its edge for a scroll box, and every row of the demo's
list is one — 26 high with 8 of padding leaves 10 inside, and its label is 17.
The wheel over a row scrolled the row by seven points and the list not at all.
The Wayland demo's scroll test names its target, so it could not see this.
Now only a box that clips its children is a scroll box, as in CSS, where
`overflow: visible` is not a scroll container: content past the edge of a box
that does not clip is drawn there and seen, and there is nothing hidden to
scroll to. A test builds the row and fails without the rule; the existing
wheel test's panel and list now say they clip, which is what made them scroll
boxes all along.

`--scroll` puts the pointer over the list — the window server sends a scroll
to the window under the pointer, and an `NSEvent` made from a Core Graphics
scroll event has window number 0 and was not delivered by
`NSWindow.sendEvent:` at all — posts real events, and puts the pointer back:

```
  a trackpad's 30 points down, over the list: scrolled 30 -- ok
  a wheel's one line down, which is 10 points: scrolled 40 -- ok
  1000 points up stops at the top: scrolled 0 -- ok
  a wheel over the field scrolls the list not at all: scrolled 0 -- ok
  100000 points down stops at the end: scrolled 439 -- ok
5 checks, 0 wrong
205 scroll events through AppKit, 203 of them precise
  applying one scroll          357-1354 ns mean
  the frame it lands in        20-44 us mean, over 180 frames
```

Each check also asks that the first row moved by exactly what the list
scrolled, so it is the rows and not a number. The frame figure is from the
event to the finished scene, on this M1 Pro and varying run to run; one run
broken down was 4 us of hover and cursor, 7 us of layout flush and 26 us of
scene build for 680 quads. The Wayland figure above is a different machine
and is not comparable.

### What is on top

The popover grew a right-to-left paragraph, grew taller, and now covers the
start of the multi-line field. Nothing in the field knew. A press on the
popover's text, with the field focused, moved the field's caret to the letter
underneath, and the pointer over the popover was an I-beam: both asked whether
the point was inside the field's rectangle, and it was. Hover was wrong there
too, as this README already said — it highlighted the field under the popover
— and `--focus` found the rest, when its click on `vào` landed on the popover
and focus stayed on the button.

The question all three should ask is what is on top at the point, which is the
scene's to answer: it knows what was painted, in what order, under which clip.
`Scene.hitTest` answered it for clicks already, by walking primitives back to
front. It walks **boxes** now. While building, the scene records every element
with any part on screen, cut to its clip and sorted by layer like the
primitives; the hit is the last box containing the point. Paint order is a
parent before its children and a sibling before the next, so that is the
deepest element of the topmost subtree — the tree's own answer wherever
nothing overlaps.

Boxes rather than ink, because a label has no ink between its letters. Hit by
its glyphs, a point between two letters was on the row under the label, and
hover would have flickered between the two as the pointer crossed a word. And
because boxes are counted whether or not they paint, a popover whose container
paints nothing is still on top: the boxes are sorted by layer even on a frame
where every primitive is in one layer, and a test holds that.

`Tree.hitTest` stays — it needs no scene, so layout tests and anything before
the first frame can use it — and a randomised test holds the two to the same
answer at 400 points on each of 40 trees in which every element clips, which
is the condition for there being one answer: no layers, nothing showing
outside its parent. Without the clipping, seed 1 already disagrees, at a child
overflowing a parent the tree's descent never leaves.

Linear, but in what is on screen, because culled elements are never boxes.
`zig build bench -Doptimize=ReleaseFast`, M1 Pro:

```
  hitTest, 8 columns of 51 rows          42.05 ns   depth 4, widest sibling list 51
  Scene.hitTest, the same tree          526.86 ns   1641 boxes on screen
  hitTest, 10 000 rows under one parent     36.56 ns   widest sibling list 10 000
  Scene.hitTest, 10 000 rows of width     50.11 ns   51 boxes on screen of 10 001
```

Ten times the tree's descent on a screen that is all boxes, half a
microsecond, once a frame. The recording costs the scene build about a
nanosecond a box: the full rebuild of that grid went from 12.1 to 13.2 us, and
the one with 7 344 glyphs from 38.9 to 39.1–39.5 us, run to run.

The answer is the last scene built, which is what the user is looking at. A
program that throws its tree away calls `Scene.invalidate`, and until the next
build nothing is hit rather than an index into a tree that no longer exists.
`Tree.isWithin(el, box)` is what the application asks of the answer: whether
the deepest element is part of a widget.

In the Mac window, hover, the I-beam and the press that would start a
selection all ask the scene; a drag already under way still follows the
pointer anywhere, over the popover included. The Wayland window's hover asks
it too, and under `--sweep` highlights the same eleven elements in the same
frames as before, but the first, which comes a frame later: before the first
frame there is no scene to ask. `--cursor` and `--focus` each gained a step on the popover where it
covers the field, and each of the three changes was switched off and run: with
hover back on the tree, the cursor step says "the wrong thing highlighted";
with presses back on the rectangle, the focus step fails; with the I-beam back
on the rectangle, the cursor step shows `text`.

### Accessibility on macOS

`src/access.zig` is the internal accessibility tree that
`docs/text-and-accessibility.md` §3 asks for — role, name, bounds, state, text,
parent, children, index, stable id — in core, with no platform in it, and
`src/platform/macos_access.zig` describes it to AppKit as
`NSAccessibilityElement`s defined at run time.

It is **a separate tree from layout**, by registration rather than by
derivation. A row of cards has a container whose only job is a gap, and a
field has a caret and a selection highlight that are boxes and not things; a
screen reader walking layout would announce all of them. So the builder registers the elements a person would
name — labels as static text, cards as groups, the button, the typeable field
as a text field backed by its `Document` — and a node's parent is its nearest
registered layout ancestor. The demo has 171 layout elements and 70
accessible nodes. Bounds are not stored: a node names its element and
reads layout when asked, so a relayout cannot leave it describing where things
were. Ids are slots and are never reused.

`tools/ax_probe.zig` is a client in another process, using the `AXUIElement`
API that VoiceOver and Accessibility Inspector use:

```
./zig-out/bin/window_demo --ax &     # ten seconds; types `xin chào` at 3 s,
sleep 1; ./zig-out/bin/ax_probe $!   # removes the button's node at 5 s

76 nodes: 66 static text, 4 groups, 457 queries, 17.4 ms to walk
text field "Gõ vào đây: ô này tự xuống dòng … Gõ thử: tiếng "
  AXValue is the document -- ok
  AXNumberOfCharacters 123 is UTF-16 units, not 163 bytes -- ok
  AXSelectedTextRange is the caret at the end -- ok
  AXStringForRange(117, 5) is "tiếng" -- ok
  setting AXSelectedTextRange(117, 5) selects "tiếng" -- ok
  AXBoundsForRange puts the word inside the field, in screen coordinates -- ok
  (the four line checks, under "Lines on the Mac")
  AXFocusedUIElement is the text field -- ok
  the element at the button's centre is the button -- ok
  AXPress on the button -- ok
listening while the demo types...
  8 AXValueChanged, 9 AXSelectedTextChanged
  one value change per character of "xin chào" -- ok
  AXValue afterwards is "… Gõ thử: tiếng xin chào" -- ok
  AXUIElementDestroyed for the removed button, 1 of them -- ok
  asking the removed button its role is error -25202 -- ok
485 queries in all, 0 wrong
```

And what the demo counted coming in, in the run this was first measured on (473 queries, before the field wrapped):

| method | calls |
| --- | --- |
| `accessibilityParent` | 1292 |
| `accessibilityFrame` | 216 |
| `accessibilityRole` | 72 |
| `accessibilityLabel` | 70 |
| `accessibilityChildren` | 70 |
| `accessibilityValue` | 67 |
| the view's children, focus, hit test | 9 |
| the text field's text methods | 4 |
| `accessibilityPerformPress` | 1 |

**1,801 calls into the tree for 473 client queries**, 1,292 of them asking
for a parent — AppKit's server walking up from each element it is asked
about. It is the Mac's version of spike D's surprise, where Narrator called
`Navigate(Parent)` 18 times and `get_HostRawElementProvider` 26 times on a
two-node tree: a pull model is chatty in a direction no reading of the
protocol predicts, and the accessor it hammers has to be O(1). Here it is a
slot lookup.

Five things this measured:

**A pull model also needs the main thread to be there.** The first walk took
**3.9 seconds**: 457 queries at one per frame. AppKit answers a client on the
main run loop, one request at a time, and the frame loop was blocked in
`nextDrawable` until vsync, turning the run loop once per frame. The loop now
waits in the run loop instead (`Window.pumpFor`) until about 2 ms before the
next frame is due, and the same walk takes **20-24 ms**. The frame rate does not
change — measured with the wait on and off in one build. §3 said a UIA backend
needs every accessor to be cheap; this says the loop must also be idle where a
query can reach it, and that is true of any in-process pull protocol, UIA
included.

**"Is anyone listening" has a precise answer here, by asking whether anyone
has asked.** AppKit exposes no such query — VoiceOver's flag says nothing about
Accessibility Inspector or automation — but with no client attached, ten
seconds of the demo made **zero** calls into the tree. AppKit does not touch it
on its own. So the window posts nothing and makes no objects until the first
call arrives (16 notifications held back in that run), which is the gate
Chromium uses, and on this evidence it is as exact as Linux's
`GetRegisteredEvents` and better than Windows' `UiaClientsAreListening`.

**§5's lifetime problem does not exist on a Mac, and the obvious extra care
breaks it.** A client in another process holds an `AXUIElementRef` token, not
a pointer: when the button's node is removed and the window releases its
object, the object is freed at once — its `dealloc` runs and frees the Zig
state — while the probe still holds the token, and the probe's next question
gets `kAXErrorInvalidUIElement`. AppKit also posts `AXUIElementDestroyed`
itself when the object is deallocated. Posting it by hand as well, which is
what the first version did, was measured three ways:

```
release only                         client told once
post, then release a second later    client told twice
post, then release at once           client told never
```

So removing a node is releasing an object, nothing more. There is no
`UiaDisconnectProvider` to call because there is nothing to disconnect.

**A notification's name is the constant's value, not its name.**
`NSAccessibilityValueChangedNotification` is `@"AXValueChanged"`. Posting the
string `"NSAccessibilityValueChangedNotification"` is accepted, counted and
delivered to nobody — sixteen of them, in the first run.

**The text field reads its own document, in UTF-16.** Value, length,
selection, substring and bounds all come from the live `Document` through
`input_client.zig`, the same conversions the input method uses, and
`AXBoundsForRange` asks the same geometry callback the input method's
`firstRectForCharacterRange:` does: one answer to §7's question for both
clients.

### Every window check, on a Mac and in CI

`tools/macos_window_checks.sh` is the Mac's `compositor_checks.sh`. It runs
ten checks, each in a directory of its own, one line a check:

```sh
zig build install
sh tools/macos_window_checks.sh ./zig-out/bin/window_demo
```

```
ok    capture    2s  reference within 1
ok    type       4s  reference within 1
ok    telex      3s  reference within 1; composed
ok    atlas      4s  reference within 1; the glyph atlas grew 3 times, to 64x512, 68% full
ok    click      3s  10 gestures, 0 wrong; reference within 1
ok    focus      5s  30 steps, 0 wrong
ok    cursor     2s  7 steps, 0 wrong
ok    scroll    17s  5 checks, 0 wrong
ok    resize     4s  live resizes 1, size changes during them 15, frames drawn during them 15
ok    ax        10s  694 queries in all, 0 wrong
10 passed, 0 failed; logs and images in /Users/runner/work/_temp/window-checks
```

That is the CI runner, at scale 1. On a Retina Mac the atlas starts the
same and grows more (five times, to 64x2048), because the glyphs are twice
the size.

The script uses the machine it runs on. `cursor`, `scroll` and `resize`
move the real pointer, and four checks switch the input source; each puts
back what it changed. A check stopped by the time limit does not put it
back. On a Mac someone is using, keep the keyboard and mouse still while it
runs.

The CI runner turned out to allow all ten checks. Asking it first, from a
branch that existed only for the question:

- It has a logged-in session, a display at scale 1 and Metal
  (`Apple Paravirtual device`). `--capture` is within 1 of the reference
  there, as it is on an Apple-silicon Mac.
- Its TCC database gives `/bin/bash` Accessibility. Events posted with
  `CGEventPost` arrive, and `ax_probe` may read another process's tree.
- It starts with only the U.S. input source. ABC and Simple Telex are
  installed but off, and `--type`, `--telex` and `--focus` stopped with
  `InputSourceUnavailable`. `tools/enable_input_sources.swift` turns them on
  with `TISEnableInputSource`, which takes effect at once. It is for a
  machine that is thrown away afterwards.

The first run found two bugs. Both were in checks nobody had been running,
and both were on this Mac too.

**The accessibility hit test had not found the button since 3 December.**
At the OK button's centre, `AXUIElementCopyElementAtPosition` answered
`AXStaticText`, the paragraph under the popover. `viewHitTest` walked down
from the root, at each level into the *first* child whose bounds hold the
point. Bisected, the first bad commit is cb91f7e, which made the popover a
child of the selected sidebar row. A popover sits out of flow, outside the
bounds of that row, so the walk never reached it. Since "A popup where
AT-SPI wants it", the popover is a child of the window, after the content,
and the walk took the first child holding the point: the content under the
popover. Either way it stopped at what lay underneath. The hit test now asks the scene which box is on top at that
point, which is the question `Scene.hitTest` already answers for clicks.
`access.Tree.nodeAbove` then gives the node that box belongs to: its own,
or its nearest registered ancestor's. `ax.Target` takes the scene as
`.scene`, and without one the hit test walks the tree as before. A
`zig build test` case lays out a popover over a label that is not its
ancestor: the scene finds the button where the label is the box underneath
in layout. `ax_probe` also says now what it found instead, which is how the
`AXStaticText` showed up.

**Shift-Tab went forwards, so 12 of the 30 `--focus` steps failed.** The
Mac's `--focus` script had grown with each widget and, as its own commit
said, had never been run. Shift-Tab was a hand-made `NSEvent` whose
`characters` were U+0019 (back-tab) and whose `charactersIgnoringModifiers`
was a plain Tab. AppKit's key bindings matched the plain Tab and sent
`insertTab:`. A Shift-Tab that Core Graphics makes from the key code has
U+0019 in both fields and binds to `insertBacktab:`. The script now sends it
by key code (`sendKeyCode`), as `--telex` already sent its letters, and
passes 30 of 30. The toolkit had no bug here. The test was the one sending
the wrong key.

Both demos also take `--max-difference N` now (see "Every compositor
check"). The Mac checks pass 1, because on both the Mac and the runner every
capture is within 1.

### Not done on macOS

- A window moved to a display with a different scale reopens its fonts and
  rebuilds its tree; that path is written and has not been exercised, because
  this Mac has one display.
- Animation during a live resize. Frames are drawn when the size changes;
  something that moves on its own would stop while the edge is held still.
  A display link on the tracking run loop mode is the fix when there is
  something that animates.
- VoiceOver itself. `ax_probe` uses the API VoiceOver uses and checks what it
  reads; nobody has listened to it yet, which is the test spikes C and D
  passed with Orca and Narrator.
- Editing text through accessibility: `AXValue` is read only, so VoiceOver
  can move the caret but not replace the text. The tree is also flat where the
  interface is not — the list's rows are static text, not list items.
- The accessibility tree on Windows. It is in core and shaped for UIA too
  (§3); the Mac and AT-SPI on Linux read it.
- An input method that uses marked text. Apple's Simple Telex does not, and
  the other Vietnamese input methods are not enabled on this Mac; the marked
  path is covered by `zig build test` and not by a live input method. Japanese
  or Chinese input would exercise it, and the candidate window would then be
  the first real test of `firstRectForCharacterRange:`.
- Cursor shapes beyond the two the toolkit asks for. Attaching again on a
  second `enter` is written and not exercised: the window fills the output
  under both compositors here, so the pointer never leaves it.
- The wheel through VNC (buttons 4 and 5) is not scripted.
- A fling on a real touchpad. The fling has been driven only by sway's
  virtual pointer, with times this program chose. libinput's own timing,
  and whether 325 ms feels right under a hand, have not been tried.
- Subpixel text on a vertical screen (`vrgb`, `vbgr`) is drawn grey. So is
  `unknown`. fontconfig's `lcdfilter` is not read per font: the library
  sets FreeType's default filter, which is what both machines here ask for.
- Subpixel text on a translucent background. The dual-source blend gives
  the destination's alpha the largest of the three coverages, which is
  right over an opaque window and a guess over anything else.
- ~~The images in `docs/` other than the Retina capture still show full
  hinting and grey text.~~ They were drawn again two commits later, because
  the demo's layout changed and a screenshot of an interface that no longer
  exists is not a screenshot of anything. The reason they had been left — a
  rendering change alone is not worth the churn, since they come out
  differently on each machine — still holds, and is now a property of the
  files in the repository: they carry this machine's fontconfig, slight
  hinting and RGB subpixel. The Retina capture is still from the Mac, and
  also shows whatever the real pointer hovers over when it is taken.
- `Window.settleScale`'s two other endings. A compositor that offers
  fractional scaling but sends no scale once the window is shown, and one
  that shows nothing within half a second, were never met here. sway sends
  the scale at once, even for a window opened on a workspace nobody is
  looking at, and Weston 14 has no fractional scaling at all.
- `--cursor` through VNC at a scale above 1. Weston 14's VNC picture covers
  a quarter of a scale-2 output (see "Scale, on Wayland"). `--focus` gets
  around this with `--virtual` under sway, and `--cursor-shape` checks the
  cursor at every scale there.
- Intel Macs. The `objc_msgSend_stret` path for large struct returns compiles
  and has never run.
- `tools/window_demo_macos.zig` duplicates the loop in `window_demo.zig`. They
  should become one program over a platform interface once there is a third
  platform to tell what that interface is.

## What it is meant to be

A retained element tree with **element-level** reactivity, a real text stack
(shaping, bidi, font fallback, IME), and accessibility treated as a first-class
concern rather than an afterthought. Shaping and glyph rendering exist; bidi,
fallback, line breaking, IME and accessibility do not yet, though four spikes
have established what they require.

## Why

The design targets specific, measured gaps rather than a hunch that a new
toolkit would be nicer.

The toolkit this is most informed by is [GPUI](https://github.com/zed-industries/zed),
which is excellent and well engineered. One thing is structural, though: its
reactive granularity is the **view**, not the element. A frame where *nothing
changed* under a notified view costs the same as a full refresh — benchmarked at
~2.3 ms of CPU, ~34 M instructions and ~8 400 heap allocations for a
1 649-element tree. The cost is flat in the amount changed.

A prototype with per-element dirty tracking takes that same unchanged frame to
tens of nanoseconds and zero allocations. That is the one architectural bet
behind this project. Everything else here is ordinary engineering.

The bet was re-tested against real flexbox — flex-shrink, the CSS 9.7 min/max
freeze loop, wrap, justify-content, baseline alignment — because the first
prototype's layout model was too simple to trust. It survives unchanged, for a
reason worth being precise about: it is not a claim about layout cost. A frame
that changes nothing does no layout work, however complicated the layout model
is. What does degrade is size-change propagation, by about 2.35x on pathological
trees, to 20 us — a quarter of one percent of a 120 fps budget.

To be clear about what that is *not*: GPUI misses **zero** frame budget
overruns at 120 fps on that tree. The 2.3 ms is lost headroom and battery, not
dropped frames.

Those numbers, the machine they came from, the method, and — importantly — the
runs that contradicted the original plan are all in
**[zig-uikit-bench](https://github.com/hivepaas/zig-uikit-bench)**. It also
states per run what may *not* be concluded from it. If you intend to disagree
with the premise of this project, that repo is where to start.

## Non-goals

- Beating GPUI, iced or egui on microbenchmarks. Architecture is worth 10–100x;
  language choice is worth roughly ±20%, and that is not the point.
- Immediate mode. [dvui](https://github.com/david-vanderson/dvui) already does
  that well and is actively maintained.
- Being a thin wrapper over a single platform. Multi-backend from the start.

## Design notes

- [Native components vs. self-drawn components](docs/native-vs-drawn.md) — why
  there is one widget set and not two, and the three tiers "native" actually
  decomposes into.

- [Text and accessibility: constraints from four working spikes](docs/text-and-accessibility.md)
  — the specification the spikes produced. Eight numbered requirements, each one
  measured rather than read out of a protocol document, plus what they do not
  settle.

Tier A of that note is load-bearing, so it was tested before any widget code
exists. Four spikes implement it twice over, on Linux and Windows, far enough
that a screen reader reads the tree and an input method composes text:

- [spikes/ime-wayland](spikes/ime-wayland/) — `zwp_text_input_v3`. Vietnamese
  Telex composes correctly and byte-exactly; `delete_surrounding_text` is still
  untested.
- [spikes/a11y-atspi](spikes/a11y-atspi/) — AT-SPI implemented directly over
  DBus. **Orca reads it**: it lists the application, pulls the tree through
  `Cache.GetItems`, and decodes the text events correctly, including the
  character offsets on multi-byte Vietnamese.

- [spikes/uia-windows](spikes/uia-windows/) — Windows UI Automation, a provider
  implemented directly in COM and **cross-compiled from Linux** with no MSVC or
  Windows SDK. **Narrator reads it**: 93 calls into the process, ending in
  `get_Value`.
- [spikes/tsf-windows](spikes/tsf-windows/) — Windows IME via `ITextStoreACP`,
  29 methods plus a lock protocol. **Telex composes correctly** through
  Windows 11's own Vietnamese TSF IME: 173 calls, 23 `SetText`, 5 compositions.

Together they surfaced the constraint that shapes the text field. **The same
widget has to speak three different offset units:**

| protocol | unit |
| --- | --- |
| `zwp_text_input_v3` | UTF-8 bytes |
| AT-SPI | codepoints |
| Windows `BSTR` | UTF-16 code units |
| TSF "ACP" | UTF-16 code units |

`tiếng việt 🇻🇳` is 23 bytes, 13 codepoints and 15 UTF-16 units. ASCII hides all
three mismatches, which is why none of this is testable in English.

Windows turns out to be internally **consistent** — its accessibility and its
input method both count UTF-16 code units. Linux is not: `text-input-v3` counts
bytes while AT-SPI counts codepoints, so a Linux text field must convert between
its own two platform protocols.

And composition itself differs in kind, not just in units: on Wayland the
preedit is a separate string that never enters the document, while under TSF the
input processor writes the composing text *into* the buffer and marks it
provisional. The document model has to support the Windows shape, because the
Wayland shape cannot represent it.

They also showed that the two accessibility backends have almost nothing in
common, and the gap is measurable. Reading the same two-node tree costs:

```
AT-SPI:   1 call   -- Cache.GetItems, whole tree, serialised
UIA:     93 calls  -- no snapshot exists; the client re-walks what it needs
```

AT-SPI is push, out of process, over a bus. UIA is pull, in process, straight
into COM vtables. One internal tree can feed both, but the adapters want
opposite things: a cheap tree *serialisation* on Linux, a cheap *individual
accessor* on Windows.

Decisions and the measurements behind them will be published here as they are
made, including the ones that went against the original plan — a frame arena
wins jitter and memory but not mean frame time; persistently-mapped quad
buffers are a micro-optimisation (0.05% of a frame), not a requirement; and
text was never the blocker it was assumed to be.

## Licence

[MIT](LICENSE). Deliberately permissive: a UI toolkit is only useful if it can
be linked into anything, including closed-source applications.
