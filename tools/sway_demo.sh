#!/bin/sh
# Runs `window_demo` under a sway of its own: headless, with no input devices
# and no other window, on one output at the scale asked for. The window is
# the only one there and has no border, so it fills the output, and layout
# units are the output's surface units.
#
#   VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json \
#   ZUK_SWAY_SCALE=1.5 sh tools/sway_demo.sh ./zig-out/bin/window_demo --focus --virtual
#
# The demo runs in the current directory, so the images it writes
# (`docs/demo-window.png`, `compositor-frame.png`) land there:
# `tools/compositor_checks.sh` runs each check in a directory of its own.
#
# $ZUK_SWAY_SCALE (1 if unset) is the output's scale. The output is 900x560
# surface units at any scale -- the demo's own size, which `--scroll
# --virtual` needs, since at 1080p the whole list fits and there is nothing
# to scroll -- unless $ZUK_SWAY_RESOLUTION gives it in pixels (1920x1080).
#
# $ZUK_SWAY_RESCALE changes the scale while the window is up, through
# `swaymsg`, $ZUK_SWAY_RESCALE_AFTER seconds (1 if unset) after the demo
# starts. For a picture that is whole in units at both scales, give a
# resolution that divides by both (1260x700 for 1.25 and 1.75).
#
# $ZUK_TIMEOUT (120 if unset) is how many seconds the demo gets; the exit
# status is the demo's, or 124 when it ran out of time. sway's log is
# printed if sway does not start, and kept nowhere otherwise.

set -eu

demo=${1:?"usage: sway_demo.sh path/to/window_demo [arguments...]"}
shift
scale=${ZUK_SWAY_SCALE:-1}
case "$demo" in
/*) ;;
*) demo="$(pwd)/$demo" ;;
esac
if [ -n "${ZUK_SWAY_RESOLUTION:-}" ]; then
    resolution=$ZUK_SWAY_RESOLUTION
else
    # Rounded the way the protocol rounds a fractional size.
    resolution=$(awk -v s="$scale" 'BEGIN { printf "%dx%d", int(900 * s + 0.5), int(560 * s + 0.5) }')
fi

run=$(mktemp -d)
chmod 700 "$run"
export XDG_RUNTIME_DIR="$run"
cat >"$run/config" <<EOF
output HEADLESS-1 resolution $resolution scale $scale
default_border none
EOF

# pixman, so that the compositor's picture does not depend on a GPU, and no
# libinput devices, so that it starts without a seat of real ones.
WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 \
    sway -c "$run/config" >"$run/sway.log" 2>&1 </dev/null &
sway_pid=$!
rescale_pid=
trap 'kill $rescale_pid "$sway_pid" 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "$run"' EXIT
# Stopped from outside (`compositor_checks.sh` stops a held window that way),
# the EXIT trap still runs, so sway does not outlive the script.
# The demo runs in the background so that `wait` is what the shell sits in:
# a signal interrupts a `wait` at once, and a foreground command not until it
# ends.
demo_pid=
trap 'kill $demo_pid 2>/dev/null; exit 143' INT TERM

# Both sockets: the Wayland one for the window and the IPC one for swaymsg.
i=0
while ! ls "$run" | grep -q '^wayland-[0-9]*$' || ! ls "$run" | grep -q '^sway-ipc\..*\.sock$'; do
    i=$((i + 1))
    if [ "$i" -gt 100 ] || ! kill -0 "$sway_pid" 2>/dev/null; then
        echo "sway did not start:" >&2
        cat "$run/sway.log" >&2
        exit 1
    fi
    sleep 0.1
done
WAYLAND_DISPLAY=$(ls "$run" | grep '^wayland-[0-9]*$' | head -n 1)
SWAYSOCK="$run/$(ls "$run" | grep '^sway-ipc\..*\.sock$' | head -n 1)"
export WAYLAND_DISPLAY SWAYSOCK

if [ -n "${ZUK_SWAY_RESCALE:-}" ]; then
    (
        sleep "${ZUK_SWAY_RESCALE_AFTER:-1}"
        swaymsg output HEADLESS-1 scale "$ZUK_SWAY_RESCALE" >/dev/null
    ) &
    rescale_pid=$!
fi

status=0
timeout "${ZUK_TIMEOUT:-120}" "$demo" "$@" &
demo_pid=$!
wait "$demo_pid" || status=$?
exit "$status"
