#!/usr/bin/env python3
"""What Orca finds under a point of a running zig-uikit window, using Orca's
own code: `AXUtilities.get_descendant_at_point`, which is what its mouse
review asks when the pointer stops.

    ./zig-out/bin/window_demo --hold 20 &      # under a compositor
    sleep 3 && python3 tools/a11y_at_point.py

Orca asks `Component.GetAccessibleAtPoint` one level at a time, from the
window down, and where an object answers nothing but `Contains` the point,
it looks through that object's children with `Contains` itself. So a bridge
that answers nothing still gets an answer -- the first child whose bounds
hold the point, whatever is painted over it.

Every leaf's `showing` has to agree with whether any of it can be seen --
inside the window and inside every list or scroll pane around it -- except
a list's row, which says it is showing wherever it is. Then for every leaf
that can be seen this asks for the thing at the centre of the part that
can, as Orca would, and checks the answer three ways:

- it holds the point (`Contains`): whatever is named is really there;
- it is the leaf itself, unless something painted over the leaf answered;
- everything under the popover's own button answers as that button. That is
  the case a walk by bounds gets wrong: the popover belongs to a sidebar
  row and is outside that row's bounds, so the walk finds the paragraph the
  popover covers.

Every row of every list has to come out of Orca as "N of M", M the number
of rows: that is what the rows' `showing` is kept for.

Prints one line for each leaf that answered as something else, and a count.
Exits 1 when a check fails, 2 when the window is not on the bus. Needs `orca`
and `gir1.2-atspi-2.0`, as `a11y_oracle.py` does.
"""
import glob
import sys

if not any("orca" in p for p in sys.path):
    for d in sorted(glob.glob("/usr/lib/python3*/dist-packages")) + \
             sorted(glob.glob("/usr/lib/python3*/site-packages")):
        if glob.glob(d + "/orca/ax_utilities.py"):
            sys.path.insert(0, d)
            break

import os

# Orca's input-event module makes an Atspi device as it is imported, and
# with neither display set libatspi picks its X11 device and crashes in
# `XQueryPointer` (a headless runner, a container). Any Wayland display name
# sends it down its other path; nothing here uses the device.
if not os.environ.get("DISPLAY") and not os.environ.get("WAYLAND_DISPLAY"):
    os.environ["WAYLAND_DISPLAY"] = "wayland-0"

import gi
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi
import orca.input_event_manager  # noqa: F401  -- breaks the import cycle; must be first
from orca.ax_object import AXObject
from orca.ax_utilities import AXUtilities

WANT = sys.argv[1] if len(sys.argv) > 1 else "zig-uikit demo"
# The popover's button, as the demo names it.
POPOVER_BUTTON = sys.argv[2] if len(sys.argv) > 2 else "Đồng ý"

Atspi.init()
desktop = Atspi.get_desktop(0)
apps = [desktop.get_child_at_index(i) for i in range(desktop.get_child_count())]
apps = [a for a in apps if a and AXObject.get_name(a) == WANT]
if len(apps) != 1:
    print(f"{len(apps)} applications on the bus are called {WANT!r}; want one")
    sys.exit(2)
app = apps[0]
window = AXObject.get_child(app, 0)


def label(obj):
    return f"{AXObject.get_role_name(obj)} {AXObject.get_name(obj)!r}"


def extents(obj):
    return Atspi.Component.get_extents(obj, Atspi.CoordType.WINDOW)


def ancestors(obj):
    out = []
    p = AXObject.get_parent(obj)
    while p is not None and p != app:
        out.append(p)
        p = AXObject.get_parent(p)
    return out


leaves = []


def walk(obj):
    n = AXObject.get_child_count(obj)
    if n == 0:
        r = extents(obj)
        if r.width > 0 and r.height > 0:
            leaves.append(obj)
    for i in range(n):
        ch = AXObject.get_child(obj, i)
        if ch is not None:
            walk(ch)


walk(window)

buttons = [x for x in leaves if AXUtilities.is_button(x) and AXObject.get_name(x) == POPOVER_BUTTON
           and AXUtilities.is_showing(x)]
if len(buttons) != 1:
    print(f"{len(buttons)} showing buttons are called {POPOVER_BUTTON!r}; want one")
    sys.exit(2)
button = buttons[0]
br = extents(button)

# What clips its contents: the window, and the scrolled boxes. A popover
# escapes the row that owns it, so a plain ancestor is not a clip.
CLIPS = {Atspi.Role.FRAME, Atspi.Role.LIST, Atspi.Role.SCROLL_PANE, Atspi.Role.VIEWPORT}


def visible(leaf):
    """The part of the leaf that can be seen, as (x0, y0, x1, y1), or None."""
    r = extents(leaf)
    x0, y0, x1, y1 = r.x, r.y, r.x + r.width, r.y + r.height
    for a in ancestors(leaf):
        if AXObject.get_role(a) in CLIPS:
            c = extents(a)
            x0, y0 = max(x0, c.x), max(y0, c.y)
            x1, y1 = min(x1, c.x + c.width), min(y1, c.y + c.height)
    return (x0, y0, x1, y1) if x0 < x1 and y0 < y1 else None


wrong = 0
covered = 0
hidden = 0
showing = 0
for leaf in leaves:
    # `showing` has to say whether the leaf can be seen, except on a list's
    # row, which says it always (see "A lie the client requires").
    v = visible(leaf)
    says = AXUtilities.is_showing(leaf)
    showing += says
    if says and v is None and not AXUtilities.is_list_item(leaf):
        print(f"  {label(leaf)}: showing, and out of sight -- WRONG")
        wrong += 1
    if not says and v is not None:
        print(f"  {label(leaf)}: not showing, and in sight at {v} -- WRONG")
        wrong += 1
    # The centre of what can be seen: a leaf half scrolled out of its list,
    # or hanging past the window's edge, is asked about where it shows.
    if v is None or not says:
        hidden += 1
        continue
    x, y = (v[0] + v[2]) // 2, (v[1] + v[3]) // 2
    got = AXUtilities.get_descendant_at_point(window, x, y)
    under_button = br.x <= x < br.x + br.width and br.y <= y < br.y + br.height
    if got is None:
        print(f"  {label(leaf)} at ({x},{y}): nothing -- WRONG")
        wrong += 1
        continue
    if not Atspi.Component.contains(got, x, y, Atspi.CoordType.WINDOW):
        print(f"  {label(leaf)} at ({x},{y}): {label(got)}, which is not there -- WRONG")
        wrong += 1
        continue
    if under_button and got != button:
        print(f"  {label(leaf)} at ({x},{y}): {label(got)}, not the popover's button over it -- WRONG")
        wrong += 1
        continue
    if got != leaf:
        # Something painted over the leaf: its own ancestor is never an
        # answer, because the leaf holds the point and is deeper.
        if got in ancestors(leaf):
            print(f"  {label(leaf)} at ({x},{y}): {label(got)}, its own ancestor -- WRONG")
            wrong += 1
            continue
        print(f"  {label(leaf)} at ({x},{y}): {label(got)}, painted over it -- ok")
        covered += 1

# And the reason a row keeps `showing`: Orca counts a list's rows by it, so
# every row of every list has to come out as "N of M" with M the number of
# rows, scrolled out of sight or not.
rows = 0


def each(obj):
    for i in range(AXObject.get_child_count(obj)):
        ch = AXObject.get_child(obj, i)
        if ch is not None:
            yield ch
            yield from each(ch)


for lst in [x for x in each(window) if AXUtilities.is_list(x)]:
    items = [x for x in (AXObject.get_child(lst, i) for i in range(AXObject.get_child_count(lst)))
             if x is not None and AXUtilities.is_list_item(x)]
    for k, it in enumerate(items):
        rows += 1
        pos, size = AXUtilities.get_position_in_set(it), AXUtilities.get_set_size(it)
        if pos != k or size != len(items):
            print(f"  {label(it)}: Orca says {pos + 1} of {size}, want {k + 1} of {len(items)} -- WRONG")
            wrong += 1

print(f"{len(leaves)} leaves, {showing} showing, {hidden} out of sight;"
      f" {covered} covered by something else; {rows} list rows; {wrong} wrong")
sys.exit(1 if wrong else 0)
