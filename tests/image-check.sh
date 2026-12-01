#!/usr/bin/env bash
# Checks the image's browser session (run on a podman host): ./tests/image-check.sh [image]
set -euo pipefail
IMAGE=${1:-localhost/horizon-client-toolbox}
NAME=horizon-imgcheck PORT=16902
P=(sudo podman)
fail() { echo "FAIL: $*" >&2; exit 1; }
trap '"${P[@]}" rm -f -t 2 "$NAME" >/dev/null 2>&1 || true' EXIT
cx() { "${P[@]}" exec "$NAME" "$@"; }

"${P[@]}" run -d --rm --name "$NAME" -p "127.0.0.1:$PORT:6901" "$IMAGE" >/dev/null
sleep 3
cx useradd -m -G wheel test
cx systemctl start horizon-browser@test || fail "unit horizon-browser@test did not start"

[[ $(cx systemctl is-enabled horizon-browser@test 2>/dev/null || true) != enabled ]] || fail "unit is enabled in the image"
code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" || true)
[[ $code == 200 ]] || fail "page: expected 200, got $code"

wins() { cx su - test -c 'DISPLAY=:1 xdotool search --class horizon-client' 2>/dev/null | wc -l; }
for _ in $(seq 20); do [[ $(wins) -gt 0 ]] && break; sleep 1; done
[[ $(wins) -gt 0 ]] || fail "no horizon-client window on :1"

cx pkill -f /usr/lib/omnissa/horizon/bin/horizon-client
sleep 1
for _ in $(seq 15); do [[ $(wins) -gt 0 ]] && break; sleep 1; done
[[ $(wins) -gt 0 ]] || fail "horizon-client not relaunched"

# if Xvnc dies the unit restarts, instead of the loop spinning on a dead display
cx pkill -x Xvnc
sleep 3
for _ in $(seq 20); do [[ $(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" || true) == 200 ]] && break; sleep 1; done
[[ $(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" || true) == 200 ]] || fail "page not back after Xvnc died"
for _ in $(seq 20); do [[ $(wins) -gt 0 ]] && break; sleep 1; done
[[ $(wins) -gt 0 ]] || fail "no horizon-client window after Xvnc restart"

# browser mode opens desktops full screen: only then does Horizon resize the remote desktop with the tab
cx pgrep -af /usr/lib/omnissa/horizon/bin/horizon-client | grep -q -- '--desktopSize=full' || fail "client not started with --desktopSize=full"

# the relaunch loop itself must still be running
[[ $(cx pgrep -c -f 'horizon-session') -ge 1 ]] || fail "horizon-session not running"
[[ $(cx rpm -q opensc) == opensc-0.23.0-6.el9* ]] || fail "opensc pin lost"
cx grep -q -- '-publicIP' /usr/local/bin/horizon-session || fail "Xvnc would query the public IP"
# openbox rule: the server selector stays a normal window (only the VDI session window is maximized)
launcher=$(cx su - test -c 'DISPLAY=:1 xdotool search --name "^Omnissa Horizon Client$"' | head -1)
[[ -n $launcher ]] || fail "launcher window not found"
! cx su - test -c "DISPLAY=:1 xprop -id $launcher _NET_WM_STATE" | grep -q MAXIMIZED || fail "launcher is maximized"
echo OK
