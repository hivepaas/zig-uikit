#!/bin/sh
# Every check the macOS `window_demo` has, one line a check, and a non-zero
# exit when any fails -- what `compositor_checks.sh` is to Linux:
#
#   zig build install
#   sh tools/macos_window_checks.sh ./zig-out/bin/window_demo [pattern]
#
#   capture   `--capture`: the frame against the software reference
#   type      `--type --capture`: keys through AppKit, ABC as the input source
#   telex     `--telex`: Vietnamese Simple Telex composing, mid-word
#   atlas     `--atlas 64 --type --capture`: an atlas that has to grow
#   click     `--click`: presses, drags and double clicks in the field
#   focus     `--focus`: Tab, Shift-Tab, arrows, Space and clicks
#   cursor    `--cursor`: the cursor over the field and off it
#   scroll    `--scroll`: wheel and trackpad events through AppKit
#   resize    `--resize`: the window's corner dragged, drawing inside the drag
#   ax        `--ax` with `ax_probe` beside it: the accessibility tree as
#             another process sees it
#
# **It uses the machine.** `cursor`, `scroll` and `resize` move the real
# pointer for a second or two each and put it back; `type`, `telex`, `atlas`
# and `focus` switch the input source and switch it back. Keep your hands off
# the mouse and keyboard while it runs, or a check will fail -- or run it
# where nobody is using the screen, as CI does. `cursor`, `scroll` and
# `resize` post events, and `ax_probe` asks another process's tree, so the
# terminal needs Accessibility permission (System Settings > Privacy &
# Security); `type`, `atlas` and `focus` need ABC enabled, and `telex` and
# `focus` Vietnamese Simple Telex (`tools/enable_input_sources.swift` enables
# both, on a machine that is thrown away afterwards).
#
# The pattern (an extended regular expression) picks checks by name. Each
# runs in a directory of its own under $ZUK_CHECK_DIR (a new one under
# $TMPDIR if unset), which keeps its log and the images it wrote; the
# repository's `docs/` is not touched. A check gets $ZUK_TIMEOUT seconds (90
# if unset). The captures must be within 1 of the reference, which is what
# Metal gives on both an Apple-silicon Mac and the CI runner.

set -eu

demo=${1:?"usage: macos_window_checks.sh path/to/window_demo [pattern]"}
only=${2:-}
case "$demo" in
/*) ;;
*) demo="$(pwd)/$demo" ;;
esac
probe="$(dirname "$demo")/ax_probe"
out=${ZUK_CHECK_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/zuk-checks.XXXXXX")}
mkdir -p "$out"
limit=${ZUK_TIMEOUT:-90}

passed=0
failed=0
failures=

# Runs a command with a time limit: macOS has no `timeout`.
limited() {
    perl -e 'alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' "$limit" "$@"
}

# What a check found, in a line: the error it stopped with, its count of
# wrong steps, its difference from the reference, what it had to print.
summary() {
    log=$1
    expect=$2
    error=$(grep -E '^error:' "$log" | tail -n 1)
    steps=$(grep -E '^[0-9]+ (steps|checks|gestures|queries in all), [0-9]+ wrong' "$log" | tail -n 1 | cut -d ';' -f 1)
    reference=$(grep -E '^  largest channel difference' "$log" | awk '{ print $4 }' | sort -n | tail -n 1)
    said=
    add() { said="${said:+$said; }$1"; }
    [ -n "$error" ] && add "$error"
    [ -n "$steps" ] && add "$steps"
    [ -n "$reference" ] && add "reference within $reference"
    if [ "$expect" != - ]; then
        # The verdict at the end of a long line, `... -- composed`, or
        # the line.
        found=$(grep -E -- "$expect" "$log" | tail -n 1 | sed 's/^ *//; s/.* -- //' | cut -d ';' -f 1)
        [ -n "$found" ] && add "$found"
    fi
    printf '%s\n' "$said"
}

report() {
    name=$1
    took=$2
    why=$3
    said=$(summary "$4" "$5" | cut -c 1-110)
    if [ -z "$why" ]; then
        printf '%-5s %-8s %3ss  %s\n' ok "$name" "$took" "$said"
        passed=$((passed + 1))
    else
        printf '%-5s %-8s %3ss  %s%s\n' FAIL "$name" "$took" "$why" "${said:+: $said}"
        failed=$((failed + 1))
        failures="$failures $name"
    fi
}

wanted() {
    [ -z "$only" ] || printf '%s\n' "$1" | grep -Eq -- "$only"
}

# check NAME EXPECT ARGS...
#   EXPECT is an extended regular expression the output has to match, or -.
check() {
    name=$1
    expect=$2
    shift 2
    wanted "$name" || return 0
    dir="$out/$name"
    mkdir -p "$dir/docs"
    start=$(date +%s)
    status=0
    (cd "$dir" && limited "$demo" "$@") >"$dir/log" 2>&1 || status=$?
    why=
    if [ "$status" -eq 142 ]; then
        why="timed out"
    elif [ "$status" -ne 0 ]; then
        why="exit $status"
    elif [ "$expect" != - ] && ! grep -Eq -- "$expect" "$dir/log"; then
        why="never printed /$expect/"
    fi
    report "$name" $(($(date +%s) - start)) "$why" "$dir/log" "$expect"
}

check capture - --capture --max-difference 1
check type - --type --capture --max-difference 1
check telex ' -- composed$' --telex --max-difference 1
check atlas 'atlas grew' --atlas 64 --type --capture --max-difference 1
check click - --click
check focus - --focus
check cursor - --cursor
check scroll - --scroll
check resize 'frames drawn during them [1-9]' --resize

# The demo holds the window open and types into it while the probe asks;
# the probe's exit is the check's.
if wanted ax; then
    dir="$out/ax"
    mkdir -p "$dir/docs"
    start=$(date +%s)
    (cd "$dir" && exec "$demo" --ax) >"$dir/demo.log" 2>&1 &
    pid=$!
    sleep 2
    status=0
    limited "$probe" "$pid" >"$dir/log" 2>&1 || status=$?
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    why=
    [ "$status" -eq 142 ] && why="timed out"
    [ "$status" -ne 0 ] && [ -z "$why" ] && why="exit $status"
    report ax $(($(date +%s) - start)) "$why" "$dir/log" -
fi

echo
echo "$passed passed, $failed failed; logs and images in $out"
if [ "$failed" -gt 0 ]; then
    echo "failed:$failures"
    exit 1
fi
if [ "$passed" -eq 0 ]; then
    echo "nothing was checked"
    exit 2
fi
