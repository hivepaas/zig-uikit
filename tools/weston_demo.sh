#!/bin/sh
# Runs `window_demo` under a headless Weston of its own, on one output of
# 900x560 surface units at the scale asked for:
#
#   VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json \
#   ZUK_WESTON_SCALE=2 sh tools/weston_demo.sh ./zig-out/bin/window_demo --capture
#
# Weston's headless backend has no seat, so nothing here reaches the window
# as input: `--focus` and `--scroll` feed the window's own queues, and a
# compositor's input is `tools/vnc_demo.sh` (Weston) or `tools/sway_demo.sh`
# with `--virtual`. Weston 14 has no fractional scale; $ZUK_WESTON_SCALE (1
# if unset) is a whole number.
#
# `--idle-time=0` because by default the output goes to sleep after five
# minutes, and a window presenting with FIFO then waits forever for a frame.
# The demo runs in the current directory, as with `sway_demo.sh`.
# $ZUK_TIMEOUT (120 if unset) is how many seconds the demo gets; the exit
# status is the demo's, or 124 when it ran out of time.

set -eu

demo=${1:?"usage: weston_demo.sh path/to/window_demo [arguments...]"}
shift
scale=${ZUK_WESTON_SCALE:-1}
case "$demo" in
/*) ;;
*) demo="$(pwd)/$demo" ;;
esac

run=$(mktemp -d)
chmod 700 "$run"
export XDG_RUNTIME_DIR="$run"

weston --backend=headless --scale="$scale" --width=900 --height=560 \
    --socket=wayland-zuk --idle-time=0 >"$run/weston.log" 2>&1 </dev/null &
weston_pid=$!
trap 'kill "$weston_pid" 2>/dev/null || true; wait "$weston_pid" 2>/dev/null || true; rm -rf "$run"' EXIT

i=0
while [ ! -S "$run/wayland-zuk" ]; do
    i=$((i + 1))
    if [ "$i" -gt 100 ] || ! kill -0 "$weston_pid" 2>/dev/null; then
        echo "Weston did not start:" >&2
        cat "$run/weston.log" >&2
        exit 1
    fi
    sleep 0.1
done

status=0
WAYLAND_DISPLAY=wayland-zuk timeout "${ZUK_TIMEOUT:-120}" "$demo" "$@" || status=$?
exit "$status"
