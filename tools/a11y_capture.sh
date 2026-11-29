#!/usr/bin/env bash
# Capture the accessibility bridge's signals off the bus.
#
# `dbus-monitor` on the accessibility bus, then `zig build a11y-probe`, then
# the capture, filtered to the lines that say what was sent. The bridge has no
# window, which is the point: the window demo's script runs inside its frame
# loop and needs a compositor that delivers frame callbacks.
#
# The accessibility bus is not the session bus. Its address is asked of
# `org.a11y.Bus`, which is what `atspi.zig` does from C.
set -euo pipefail
cd "$(dirname "$0")/.."

addr=$(dbus-send --session --print-reply=literal --dest=org.a11y.Bus \
    /org/a11y/bus org.a11y.Bus.GetAddress | tr -d '[:space:]')
if [ -z "$addr" ]; then
    echo "no accessibility bus: org.a11y.Bus did not answer GetAddress" >&2
    exit 1
fi
echo "accessibility bus: $addr"

out=$(mktemp)
trap 'rm -f "$out"' EXIT
dbus-monitor --address "$addr" "interface='org.a11y.atspi.Event.Object'" >"$out" 2>&1 &
mon=$!
trap 'kill $mon 2>/dev/null || true; rm -f "$out"' EXIT
sleep 1

zig build a11y-probe

sleep 1
kill $mon 2>/dev/null || true
wait $mon 2>/dev/null || true

echo
echo "--- on the wire ---"
# One line per signal: the member, the state it names, and whether it is on.
awk '
  /^signal/ { member=""; for (i=1;i<=NF;i++) if ($i ~ /^member=/) { sub("member=","",$i); member=$i } next }
  /^ *string "/ && member != "" { s=$0; sub(/^ *string "/,"",s); sub(/"$/,"",s); detail=s; next }
  /^ *int32 / && member != "" && detail != "" { print "member=" member "  detail=" detail "  detail1=" $2; member=""; detail=""; next }
' "$out"
