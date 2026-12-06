#!/usr/bin/env bash
# Checks horizon-clipboard-nudge against a fake Horizon window (run on a podman host): ./tests/clipboard-nudge.sh [image]
# Horizon fetches the guest clipboard only when it loses its keyboard grab, i.e. when the pointer
# leaves its window. tests/fake-grab-window.py grabs and releases the same way and logs one `leave`
# per release, so the log counts the nudges. No VDI, no VPN and no smart card.
set -euo pipefail
IMAGE=${1:-localhost/horizon-client-toolbox}
NAME=horizon-nudgetest PORT=16904
P=(sudo podman)
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$HERE")

fail() {
    echo "--- nudge log (timestamps and yes/no only) ---" >&2
    "${P[@]}" exec "$NAME" cat /tmp/nudge.log >&2 2>/dev/null || true
    echo "FAIL: $*" >&2
    exit 1
}
trap '"${P[@]}" rm -f -t 2 "$NAME" >/dev/null 2>&1 || true' EXIT
cx() { "${P[@]}" exec "$NAME" "$@"; }
on_display() { cx su - test -c "DISPLAY=:1 $*"; }

"${P[@]}" run -d --rm --name "$NAME" -p "127.0.0.1:$PORT:6901" "$IMAGE" >/dev/null
sleep 3
cx useradd -m -G wheel test
cx systemctl start horizon-browser@test || fail "unit horizon-browser@test did not start"
for _ in $(seq 30); do on_display xprop -root >/dev/null 2>&1 && break; sleep 1; done
on_display xprop -root >/dev/null 2>&1 || fail "display :1 never came up"

"${P[@]}" cp "$HERE/fake-grab-window.py" "$NAME:/tmp/fake-grab-window.py"
cx chmod 644 /tmp/fake-grab-window.py

# the nudge under test is always the repo's copy, never the image's, and never two at once
cx pkill -f horizon-clipboard-nudge >/dev/null 2>&1 || true
"${P[@]}" cp "$ROOT/horizon-clipboard-nudge" "$NAME:/tmp/horizon-clipboard-nudge"
cx chmod 755 /tmp/horizon-clipboard-nudge
cx sh -c ': > /tmp/nudge.log; chmod 666 /tmp/nudge.log'
"${P[@]}" exec -d "$NAME" su - test -c 'DISPLAY=:1 /tmp/horizon-clipboard-nudge --verbose >>/tmp/nudge.log 2>&1' >/dev/null
sleep 2
cx pgrep -f 'horizon-clipboard-nudge --verbose' >/dev/null || fail "the nudge did not stay running"

# a keypress held 100 ms, as a person types (Ctrl+C holds Ctrl for the whole chord); xdotool's own
# `key` releases within ~12 ms, which no 30 ms poll is meant to catch
tap() { on_display "xdotool keydown a sleep 0.1 keyup a"; }
leaves() { cx sh -c 'grep -c ^leave /tmp/grab.log || true'; }
pos() { on_display "xdotool getmouselocation" | cut -d' ' -f1,2; }
start_fake() {  # $1 = WM_CLASS, $2 = extra flags
    cx sh -c ': > /tmp/grab.log; chmod 666 /tmp/grab.log'
    on_display "python3 /tmp/fake-grab-window.py --class $1 --log /tmp/grab.log --run-seconds 20 ${2:-}" &
    sleep 2
    on_display "xdotool mousemove 400 300"
    sleep 1
    cx sh -c ': > /tmp/grab.log'
}

# one nudge per input pause, pointer put back where it was, nothing more while idle
start_fake Horizon-client
before=$(pos)
tap
sleep 1
[[ $(leaves) == 1 ]] || fail "expected exactly one nudge after an input pause, got $(leaves)"
[[ $(pos) == "$before" ]] || fail "pointer not restored: $before -> $(pos)"
sleep 2
[[ $(leaves) == 1 ]] || fail "nudged again while idle: $(leaves)"

# a held key or button (a modifier, a drag) is never interrupted
on_display "xdotool keydown shift"
sleep 1.5
[[ $(leaves) == 1 ]] || fail "nudged while a key was held"
on_display "xdotool keyup shift"
sleep 1
[[ $(leaves) == 2 ]] || fail "no nudge after the held key was released: $(leaves)"
on_display "xdotool mousedown 1"
sleep 1.5
[[ $(leaves) == 2 ]] || fail "nudged during a mouse drag"
on_display "xdotool mouseup 1"
sleep 1
[[ $(leaves) == 3 ]] || fail "no nudge after the button was released: $(leaves)"
wait

# the real Horizon window is framed by openbox, so its WM_CLASS is not on the root's child
start_fake Horizon-client --managed
tap
sleep 1
[[ $(leaves) == 1 ]] || fail "no nudge over a window-manager-framed Horizon window: $(leaves)"
wait

# the pointer is never moved off anything that is not Horizon
start_fake Some-other-app
tap
sleep 1
[[ $(leaves) == 0 ]] || fail "warped the pointer over a non-Horizon window"
wait

# the pointer is only put back if it is still where the nudge put it: if the user moved the mouse
# during the hold, Xvnc already has the new absolute position, and warping back would jump the cursor
cx pkill -f 'horizon-clipboard-nudge --verbose' >/dev/null 2>&1 || true
"${P[@]}" exec -d "$NAME" su - test -c 'DISPLAY=:1 /tmp/horizon-clipboard-nudge --verbose --hold-ms 1500 >>/tmp/nudge.log 2>&1' >/dev/null
sleep 1
start_fake Horizon-client
tap
sleep 0.6
on_display "xdotool mousemove 600 400"
sleep 2
[[ $(pos) == "x:600 y:400" ]] || fail "pointer warped back over a move made during the hold: $(pos)"
wait

# the log carries timestamps and yes/no only - never which key, never clipboard content
! cx grep -vE '^[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3} (nudged input-during-hold=(yes|no)|skipped pointer-not-over-class|nudge: .*)$' /tmp/nudge.log ||
    fail "nudge log carries something other than timestamps and yes/no"
cx grep -q 'skipped pointer-not-over-class' /tmp/nudge.log || fail "the non-Horizon skip was never logged"

echo OK
