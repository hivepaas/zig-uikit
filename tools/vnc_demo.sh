#!/bin/sh
# Runs `window_demo --focus --vnc` or `--cursor --vnc` against a Weston of
# its own, so that the script's clicks and keys go through a compositor:
# Weston turns VNC input into `wl_pointer` and `wl_keyboard` events for
# whichever surface it decides they belong to, exactly as it would a mouse
# and a keyboard. With `--cursor` it also sends back the pointer's image.
#
# A fresh Weston every run. Weston 14.0.2's kiosk-shell crashes (SIGSEGV in
# kiosk-shell.so, from a client request) when a second VNC client and a new
# window follow a VNC client that has disconnected, so one compositor is not
# reused across runs.
#
# Weston checks a VNC login against PAM, as the user it runs as, and with TLS
# off offers no plain-text login; so this runs as a user that has a password,
# and reads it from $ZUK_VNC_PASSWORD_FILE. kiosk-shell puts the window at the
# output's origin and makes it the output's size, which is what lets layout
# coordinates be sent as VNC coordinates.
#
#   ZUK_VNC_PASSWORD_FILE=~/.vncpass \
#   VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json \
#   sh tools/vnc_demo.sh ./zig-out/bin/window_demo --focus
#
# The VNC port (5900, or $ZUK_VNC_PORT) is open on every interface while it
# runs; Weston has no option to bind it to loopback.
#
# $ZUK_VNC_SCALE (1 if unset) is the output's scale, set the one way the VNC
# backend takes it, in weston.ini. The output is 900x560 surface units at any
# scale, so its pixels are that times the scale.

set -eu

demo=${1:?"usage: vnc_demo.sh path/to/window_demo --focus|--cursor|--capture"}
mode=${2:---focus}
case "$mode" in
--focus | --cursor | --capture) ;;
*)
    echo "vnc_demo.sh: $mode is not --focus, --cursor or --capture" >&2
    exit 2
    ;;
esac
: "${ZUK_VNC_PASSWORD_FILE:?set ZUK_VNC_PASSWORD_FILE to a file holding the password of this user}"
port=${ZUK_VNC_PORT:-5900}
scale=${ZUK_VNC_SCALE:-1}

run=$(mktemp -d)
chmod 700 "$run"
export XDG_RUNTIME_DIR="$run"
printf '[output]\nname=vnc\nscale=%s\n' "$scale" >"$run/weston.ini"

weston -c "$run/weston.ini" --backend=vnc --disable-transport-layer-security \
    --shell=kiosk-shell.so --socket=wayland-zuk --port="$port" --idle-time=0 \
    --width=$((900 * scale)) --height=$((560 * scale)) \
    >"$run/weston.log" 2>&1 </dev/null &
weston_pid=$!
trap 'kill "$weston_pid" 2>/dev/null || true; wait "$weston_pid" 2>/dev/null || true; rm -rf "$run"' EXIT

# The socket exists once Weston is listening for clients, and the VNC server
# is started before it.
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

WAYLAND_DISPLAY=wayland-zuk ZUK_VNC_PORT="$port" "$demo" "$mode" --vnc
