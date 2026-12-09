#!/bin/sh
# Every check `window_demo` has that needs a compositor, each under a fresh
# one, with one line a check and a non-zero exit when any fails:
#
#   VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json \
#   sh tools/compositor_checks.sh ./zig-out/bin/window_demo [pattern]
#
# Under sway (`tools/sway_demo.sh`), at 1, 1.25, 1.5, 1.75 and 2:
#   focus        `--focus --virtual`: Tab, Space and clicks, through a
#                virtual pointer and keyboard
#   wheel        `--scroll --virtual`: the wheel and two fingers
#   capture      `--capture --screencopy`: the frame against the software
#                reference, and the compositor's picture against the frame
#   cursor-shape `--cursor-shape`: the cursor named against the one attached
# and then once each:
#   rescale      the output going from 1.25 to 1.75 while the window is up
#   atlas        a 64-texel atlas that has to grow while the window types
#   at-point     Orca's mouse review asking what is under each leaf
#                (`tools/a11y_at_point.py`), once, at 1
# Under a headless Weston (`tools/weston_demo.sh`), at 1 and 2: `--capture`,
# and `--focus`, `--scroll` and `--sweep` fed to the window's own queues.
#
# The pattern (an extended regular expression) picks checks by name, as
# `sway-1.5-wheel` or `weston-2-capture`: `'wheel|rescale'` runs six.
# Each check runs in a directory of its own under $ZUK_CHECK_DIR (a new one
# under /tmp if unset), where its output (`log`) and the images it wrote
# (`docs/demo-window.png`, `compositor-frame.png`) are kept: two runs, one
# from each of two builds, are compared with `tools/png_diff.py DIR1 DIR2`.
# The repository's own `docs/` is not touched.
#
# A check passes when the demo exits with 0 and, for the two that need a
# thing to have happened, prints it: a change of scale, and an atlas that
# grew. Weston's checks are skipped when there is no `weston`, and sway's
# when there is no `sway`; a run in which nothing passed or failed, because
# everything was skipped or the pattern matched no check, exits with 2.
#
# Not here: the VNC checks, which need Weston's VNC backend and a user with a
# password (`tools/vnc_demo.sh`), and anything on the Mac.

set -eu

demo=${1:?"usage: compositor_checks.sh path/to/window_demo [pattern]"}
only=${2:-}
case "$demo" in
/*) ;;
*) demo="$(pwd)/$demo" ;;
esac
tools=$(cd "$(dirname "$0")" && pwd)
out=${ZUK_CHECK_DIR:-$(mktemp -d /tmp/zuk-checks.XXXXXX)}
mkdir -p "$out"

passed=0
failed=0
skipped=0
failures=

# What a check found, in a line: the error it stopped with, its count of
# wrong steps, the largest difference from the software reference over its
# captures and the compositor's picture against the last, what it had to
# print, or how many frames it ran.
summary() {
    log=$1
    expect=$2
    error=$(grep -E '^error:' "$log" | tail -n 1)
    steps=$(grep -E '^[0-9]+ steps, [0-9]+ wrong' "$log" | tail -n 1 | cut -d ';' -f 1)
    reference=$(grep -E 'vs software reference.*largest channel difference' "$log" |
        sed 's/.*largest channel difference //' | sort -n | tail -n 1)
    picture=$(grep -E "compositor's picture.*pixels differ" "$log" | tail -n 1 | sed 's/.*, \([0-9]* pixels differ\)/\1/')
    scrolls=$(grep -E '^ *[1-9][0-9]* scrolls, mean' "$log" | tail -n 1 | sed 's/^ *//; s/, mean.*//')
    said=
    add() { said="${said:+$said; }$1"; }
    [ -n "$error" ] && add "$error"
    [ -n "$steps" ] && add "$steps"
    [ -n "$reference" ] && add "reference within $reference"
    [ -n "$picture" ] && add "compositor: $picture"
    if [ "$expect" != - ]; then
        found=$(grep -E -- "$expect" "$log" | tail -n 1 | cut -d ';' -f 1)
        [ -n "$found" ] && add "$found"
    fi
    [ -n "$scrolls" ] && [ -z "$steps" ] && add "$scrolls"
    [ -z "$said" ] && add "$(grep -E '^[0-9]+ frames$' "$log" | tail -n 1)"
    printf '%s\n' "$said"
}

# check NAME COMPOSITOR ENV EXPECT ARGS...
#   ENV is the compositor's settings, as VAR=value words, or - for none;
#   EXPECT is an extended regular expression the output has to match, or -.
check() {
    name=$1
    compositor=$2
    settings=$3
    expect=$4
    shift 4
    if [ -n "$only" ] && ! printf '%s\n' "$name" | grep -Eq -- "$only"; then
        return 0
    fi
    if ! command -v "$compositor" >/dev/null 2>&1; then
        printf '%-5s %-26s %6sno %s here\n' skip "$name" "" "$compositor"
        skipped=$((skipped + 1))
        return 0
    fi
    [ "$settings" = - ] && settings=
    dir="$out/$name"
    mkdir -p "$dir/docs"
    start=$(date +%s)
    status=0
    # shellcheck disable=SC2086 # the settings are words on purpose
    (cd "$dir" && env $settings sh "$tools/${compositor}_demo.sh" "$demo" "$@") >"$dir/log" 2>&1 || status=$?
    took=$(($(date +%s) - start))
    why=
    if [ "$status" -ne 0 ]; then
        why="exit $status"
        [ "$status" -eq 124 ] && why="timed out"
    elif [ "$expect" != - ] && ! grep -Eq -- "$expect" "$dir/log"; then
        why="never printed /$expect/"
    fi
    said=$(summary "$dir/log" "$expect" | cut -c 1-120)
    if [ -z "$why" ]; then
        printf '%-5s %-26s %3ss  %s\n' ok "$name" "$took" "$said"
        passed=$((passed + 1))
    else
        printf '%-5s %-26s %3ss  %s%s\n' FAIL "$name" "$took" "$why" "${said:+: $said}"
        failed=$((failed + 1))
        failures="$failures $name"
    fi
}

for s in 1 1.25 1.5 1.75 2; do
    check "sway-$s-focus" sway "ZUK_SWAY_SCALE=$s" - --focus --virtual
    check "sway-$s-wheel" sway "ZUK_SWAY_SCALE=$s" - --scroll --virtual
    check "sway-$s-capture" sway "ZUK_SWAY_SCALE=$s" - --capture --screencopy --max-difference 2
    check "sway-$s-cursor-shape" sway "ZUK_SWAY_SCALE=$s" - --cursor-shape
done
# 1260x700 is 1008x560 units at 1.25 and 720x400 at 1.75: whole at both, so
# the compositor's picture and the frame are the same size after the change.
# `--sweep` keeps the window up for three seconds, past the change.
check sway-rescale sway \
    "ZUK_SWAY_RESOLUTION=1260x700 ZUK_SWAY_SCALE=1.25 ZUK_SWAY_RESCALE=1.75 ZUK_SWAY_RESCALE_AFTER=1" \
    'the scale changed [1-9]' --sweep --capture --screencopy --max-difference 2
check sway-atlas sway "ZUK_SWAY_SCALE=1.5" 'atlas grew' \
    --atlas 64 --type --capture --screencopy --max-difference 2
# Orca's mouse review against the demo: `tools/a11y_at_point.py` asks what
# is under the centre of every leaf that shows, while the demo holds its
# window up. Needs an accessibility bus (`dbus-run-session` gives one), Orca
# and gir1.2-atspi-2.0; skipped without them.
at_point() {
    name=sway-at-point
    if [ -n "$only" ] && ! printf '%s\n' "$name" | grep -Eq -- "$only"; then
        return 0
    fi
    missing=
    command -v sway >/dev/null 2>&1 || missing=sway
    ls /usr/lib/python3*/dist-packages/orca/ax_utilities.py >/dev/null 2>&1 || missing="${missing:+$missing, }Orca"
    python3 -c 'import gi; gi.require_version("Atspi", "2.0")' 2>/dev/null || missing="${missing:+$missing, }gir1.2-atspi-2.0"
    if [ -n "$missing" ]; then
        printf '%-5s %-26s %6sno %s here\n' skip "$name" "" "$missing"
        skipped=$((skipped + 1))
        return 0
    fi
    dir="$out/$name"
    mkdir -p "$dir/docs"
    start=$(date +%s)
    (cd "$dir" && exec env ZUK_TIMEOUT=200 sh "$tools/sway_demo.sh" "$demo" --hold 180) >"$dir/demo.log" 2>&1 &
    held=$!
    i=0
    while ! grep -Eq '^(accessibility: registered|no accessibility bridge)' "$dir/demo.log" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -gt 300 ] || ! kill -0 "$held" 2>/dev/null; then break; fi
        sleep 0.1
    done
    if ! grep -q '^accessibility: registered' "$dir/demo.log"; then
        kill "$held" 2>/dev/null || true
        wait "$held" 2>/dev/null || true
        printf '%-5s %-26s %6sno accessibility bus here\n' skip "$name" ""
        skipped=$((skipped + 1))
        return 0
    fi
    status=0
    timeout 170 python3 "$tools/a11y_at_point.py" >"$dir/log" 2>&1 || status=$?
    kill "$held" 2>/dev/null || true
    wait "$held" 2>/dev/null || true
    took=$(($(date +%s) - start))
    said=$(grep -E '^[0-9]+ leaves' "$dir/log" | tail -n 1 | cut -c 1-110)
    if [ "$status" -eq 0 ]; then
        printf '%-5s %-26s %3ss  %s\n' ok "$name" "$took" "$said"
        passed=$((passed + 1))
    else
        why="exit $status"
        [ "$status" -eq 124 ] && why="timed out"
        printf '%-5s %-26s %3ss  %s%s\n' FAIL "$name" "$took" "$why" "${said:+: $said}"
        failed=$((failed + 1))
        failures="$failures $name"
    fi
}
at_point

for s in 1 2; do
    check "weston-$s-capture" weston "ZUK_WESTON_SCALE=$s" - --capture --max-difference 2
    check "weston-$s-focus" weston "ZUK_WESTON_SCALE=$s" - --focus
    check "weston-$s-scroll" weston "ZUK_WESTON_SCALE=$s" - --scroll
    check "weston-$s-sweep" weston "ZUK_WESTON_SCALE=$s" - --sweep
done

echo
echo "$passed passed, $failed failed, $skipped skipped; logs and images in $out"
if [ "$failed" -gt 0 ]; then
    echo "failed:$failures"
    exit 1
fi
if [ "$passed" -eq 0 ]; then
    echo "nothing was checked"
    exit 2
fi
