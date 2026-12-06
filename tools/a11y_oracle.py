#!/usr/bin/env python3
"""What Orca computes about a running zig-uikit tree, using Orca's own code.

`tools/a11y_capture.sh` watches the bridge's *signals* with `dbus-monitor`,
which is the right tool for a state change and the wrong one for everything
else: a role, a name, a relation is only visible to a client that asks. This
asks, and it asks with the screen reader's own implementation rather than a
reimplementation of it -- `AXUtilities` out of Orca's installed package,
called against the live AT-SPI tree.

Nothing here is a guess about what Orca would do. It is what Orca does.
Speech is never started; the generators and utilities are pure functions of
the tree, so no sound comes out and no settings are read.

    zig build && ./zig-out/bin/a11y_probe --hold 20 &
    sleep 3 && python3 tools/a11y_oracle.py

What it prints, per node: the role and name as a client sees them, how many
objects the node's `member-of` relation holds, and for each radio button the
position and set size Orca would speak -- "2 of 3". A position of -1 is Orca
saying nothing, which is a real failure mode and not an absence of news: see
the README chapter on `member-of`.

For anything carrying a value it also prints what Orca would *call* it, which
is not the role name: `get_localized_role_name` dispatches on the HORIZONTAL
and VERTICAL states, so a scroll bar that sends neither is one Orca calls
"scroll bar" like the other bar on screen.

Needs `orca` and `gir1.2-atspi-2.0` installed. Orca's package has an import
cycle through `ax_utilities`, so one unrelated module is imported first to
break it; that is not optional and not cosmetic.
"""
import glob
import sys

if not any("orca" in p for p in sys.path):
    for d in sorted(glob.glob("/usr/lib/python3*/dist-packages")) + \
             sorted(glob.glob("/usr/lib/python3*/site-packages")):
        if glob.glob(d + "/orca/ax_utilities.py"):
            sys.path.insert(0, d)
            break

import gi
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi
import orca.input_event_manager  # noqa: F401  -- breaks the import cycle; must be first
from orca.ax_object import AXObject
from orca.ax_utilities import AXUtilities
from orca.ax_utilities_relation import AXUtilitiesRelation
from orca.ax_utilities_role import AXUtilitiesRole
from orca.ax_utilities_state import AXUtilitiesState
from orca.ax_value import AXValue

WANT = sys.argv[1] if len(sys.argv) > 1 else "zig-uikit a11y probe"

Atspi.init()
desktop = Atspi.get_desktop(0)

matches = [
    ch for ch in (desktop.get_child_at_index(i) for i in range(desktop.get_child_count()))
    if ch and AXObject.get_name(ch) == WANT
]
if len(matches) > 1:
    # A left-over process from an earlier run answers just as well as the one
    # under test, and silently. This is how a falsification first came back
    # "confirmed": the old binary was still on the bus under the same name.
    print(f"REFUSING: {len(matches)} applications on the bus are called {WANT!r}")
    sys.exit(2)
if not matches:
    print("not on the bus:", WANT)
    print("the desktop has:", [AXObject.get_name(desktop.get_child_at_index(i))
                               for i in range(desktop.get_child_count())])
    sys.exit(1)

app = matches[0]
print("application:", AXObject.get_name(app), AXObject.get_role_name(app))

radios = []
valued = []
items = []


def walk(obj, depth=0):
    for i in range(AXObject.get_child_count(obj)):
        ch = AXObject.get_child(obj, i)
        if ch is None:
            continue
        rel = AXUtilitiesRelation.get_is_member_of(ch)
        tag = f"   member-of {len(rel)}" if rel else ""
        # `False`: ancestors included. The default drops them, and an
        # ancestor is exactly what a radio button's group label is, so the
        # default would print nothing for the relation this tree sends.
        lab = AXUtilitiesRelation.get_is_labelled_by(ch, False)
        if lab:
            tag += f"   labelled-by {[AXObject.get_name(x) for x in lab]}"
        print("  " * (depth + 1) + f"{AXObject.get_role_name(ch)}: {AXObject.get_name(ch)!r}{tag}")
        if AXUtilities.is_radio_button(ch):
            radios.append(ch)
        if AXObject.supports_value(ch):
            valued.append(ch)
        if AXUtilities.is_list_item(ch):
            items.append(ch)
        walk(ch, depth + 1)


walk(app)

print()
print(f"{len(radios)} radio buttons; what Orca would say of each:")
for r in radios:
    members = [AXObject.get_name(m) for m in AXUtilitiesRelation.get_is_member_of(r)]
    pos = AXUtilities.get_position_in_set(r)
    size = AXUtilities.get_set_size(r)
    says = f"{pos + 1} of {size}" if pos >= 0 else f"nothing (position {pos})"
    print(f"  {AXObject.get_name(r)!r:16} checked={AXUtilities.is_checked(r)!s:5}"
          f" member-of={sorted(members)} -> {says}")

print()
print(f"{len(valued)} objects carry the value interface; what Orca reads:")
for v in valued:
    print(f"  {AXObject.get_role_name(v)} {AXObject.get_name(v)!r}:"
          f" min={AXValue.get_minimum_value(v)} max={AXValue.get_maximum_value(v)}"
          f" cur={AXValue.get_current_value(v)}"
          f" step={Atspi.Value.get_minimum_increment(v)}")
    print(f"      value text={AXValue.get_current_value_text(v)!r}"
          f"  percent={AXValue.get_value_as_percent(v)}")
    # What Orca would *call* it. For anything with a value this goes through
    # `_get_value_role_name`, which is a dispatch on the HORIZONTAL and
    # VERTICAL states: without one of them a scroll bar is just "scroll bar"
    # and two bars on screen are indistinguishable to a client.
    print(f"      Orca calls it {AXUtilitiesRole.get_localized_role_name(v)!r}"
          f"  horizontal={AXUtilitiesState.is_horizontal(v)!s:5}"
          f" vertical={AXUtilitiesState.is_vertical(v)}")

print()
print(f"{len(items)} list items; what Orca would say of each:")
for it in items:
    pos = AXUtilities.get_position_in_set(it)
    size = AXUtilities.get_set_size(it)
    says = f"{pos + 1} of {size}" if pos >= 0 else f"nothing (position {pos})"
    sel = ""
    if AXUtilitiesState.is_selectable(it):
        # Orca announces a selection by its absence: "not selected" on a
        # selectable item that is not selected, nothing on the one that is.
        sel = "  SELECTED" if AXUtilitiesState.is_selected(it) else "  (Orca: not selected)"
    print(f"  {AXObject.get_name(it)!r:10} showing={AXUtilitiesState.is_showing(it)!s:5}"
          f" visible={AXUtilitiesState.is_visible(it)!s:5} -> {says}{sel}")
