#!/usr/bin/env python3
"""What Orca would **say** about a running zig-uikit tree, in words.

`tools/a11y_oracle.py` asks Orca's utilities what they compute: a role, a
position in a set, a value, a state. This asks the thing after that -- the
`SpeechGenerator`, which is what turns all of it into the sentence a blind
user hears, in the order they hear it. The difference matters: a tree whose
every part is right can still be read out wrongly, and nothing short of
running the generator says so.

It is Orca's generator and not a model of one. The only thing built by hand
is the `SpeechGeneratorContext` a running Orca would have supplied, because
there is no running Orca here; every field of it is a settings flag, and the
one the paths below branch on is `focus`.

    zig build && ./zig-out/bin/a11y_probe --hold 20 &
    sleep 3 && python3 tools/a11y_speech.py

Takes the application name as its one argument, like the oracle, so it can be
pointed at `zig-uikit demo` -- a real window -- as well as the probe.

Voices are dropped from the output. The generator interleaves ACSS voice
dictionaries with the strings, which is how it says *which voice* says each
part; they are not words and a reader does not hear them.
"""
import dataclasses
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
import orca.script_manager as script_manager
from orca.ax_object import AXObject
from orca.ax_utilities import AXUtilities
from orca.ax_utilities_relation import AXUtilitiesRelation
from orca.speech_generator import SpeechGeneratorContext

WANT = sys.argv[1] if len(sys.argv) > 1 else "zig-uikit a11y probe"

Atspi.init()
desktop = Atspi.get_desktop(0)
matches = [
    ch for ch in (desktop.get_child_at_index(i) for i in range(desktop.get_child_count()))
    if ch and AXObject.get_name(ch) == WANT
]
if len(matches) > 1:
    # The same refusal the oracle makes, for the same reason: a left-over
    # process from an earlier run answers just as well, and silently.
    print(f"REFUSING: {len(matches)} applications on the bus are called {WANT!r}")
    sys.exit(2)
if not matches:
    print("not on the bus:", WANT)
    sys.exit(1)
app = matches[0]

generator = script_manager.get_manager().get_script(app).get_speech_generator()


def context(focus):
    """The settings a running Orca would hand the generator.

    Built from the dataclass's own field list rather than from a literal, so
    that a field added by a future Orca is a missing-argument error here
    instead of a silently different answer.
    """
    values = {}
    for field in dataclasses.fields(SpeechGeneratorContext):
        values[field.name] = {
            "enabled": True,
            "verbose": True,
            "focus": focus,
            "in_say_all": False,
            "in_focus_mode": False,
            "active_mode": None,
            "where_am_i_type": None,
        }.get(field.name, field.name.startswith(("speak_", "announce_")))
    return SpeechGeneratorContext(**values)


def says(obj):
    """The words, in order, with the voices and the pauses taken out."""
    return [p for p in generator.generate_speech(obj, context(obj)) if isinstance(p, str)]


found = []


def walk(obj):
    for i in range(AXObject.get_child_count(obj)):
        child = AXObject.get_child(obj, i)
        if child is None:
            continue
        if AXUtilities.is_radio_button(child) or AXUtilities.is_check_box(child) \
                or AXUtilities.is_push_button(child) or AXUtilities.is_scroll_bar(child) \
                or AXUtilities.is_list_item(child):
            found.append(child)
        walk(child)


walk(app)
print(f"{AXObject.get_name(app)}: {len(found)} controls, and what Orca says of each")
for obj in found:
    print(f"  {' '.join(says(obj))}")
    if AXUtilities.is_radio_button(obj):
        # Both readings of the same relation, because Orca makes exactly this
        # distinction and a tool that printed one of them would hide the
        # thing worth knowing. `get_is_labelled_by` drops targets that are
        # ancestors of the object *by default*, and that default is what the
        # object's own displayed label is built from; the group-label path
        # asks again with `exclude_ancestors=False`.
        #
        # So a `labelled-by` pointing at the group names the group and does
        # not touch the button's name, and one pointing at a label beside it
        # does both -- which is the label said twice.
        named = [AXObject.get_name(x) for x in AXUtilitiesRelation.get_is_labelled_by(obj)]
        allt = [AXObject.get_name(x) for x in AXUtilitiesRelation.get_is_labelled_by(obj, False)]
        print(f"      group label {generator._generate_radio_button_group(obj)[:1]}"
              f"  labelled-by all={allt or []}"
              f" not-ancestors={named or []} (the ones that reach its name)")
