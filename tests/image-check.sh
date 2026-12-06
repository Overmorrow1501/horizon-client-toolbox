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

# the relay must not survive its display: it is restarted with the session, not left talking to a
# dead connection, and never left running twice over
[[ $(cx pgrep -c -f horizon-clipboard-relay) == 1 ]] || fail "relay duplicated or missing after Xvnc restart: $(cx pgrep -c -f horizon-clipboard-relay)"

# browser mode opens desktops full screen: only then does Horizon resize the remote desktop with the tab
cx pgrep -af /usr/lib/omnissa/horizon/bin/horizon-client | grep -q -- '--desktopSize=full' || fail "client not started with --desktopSize=full"

# the relaunch loop itself must still be running
[[ $(cx pgrep -c -f 'horizon-session') -ge 1 ]] || fail "horizon-session not running"

# the clipboard relay ships in the image and the session starts it. Note the `! ... || fail` shape:
# under `set -euo pipefail` a bare failing command as the last statement of a line aborts the
# script instead of reporting.
cx test -x /usr/local/bin/horizon-clipboard-relay || fail "relay not installed or not executable"
[[ $(cx pgrep -c -f horizon-clipboard-relay) -ge 1 ]] || fail "clipboard relay not running in the browser session"
cx test -x /usr/local/bin/horizon-clipboard-nudge || fail "nudge not installed or not executable"
# like the relay, the nudge dies with its display and comes back once with the session
[[ $(cx pgrep -c -f horizon-clipboard-nudge) == 1 ]] || fail "nudge duplicated or missing after Xvnc restart: $(cx pgrep -c -f horizon-clipboard-nudge)"
! cx grep -q 'DLP_Log' /usr/local/bin/horizon-session || fail "verbose DLP logging would ship"
# pins the decision to leave middle-click paste alone: the flag stays absent, keeping its default of 0
! cx grep -q 'SendPrimary' /usr/local/bin/horizon-session || fail "SendPrimary was changed"
[[ $(cx rpm -q opensc) == opensc-0.23.0-6.el9* ]] || fail "opensc pin lost"
cx grep -q -- '-publicIP' /usr/local/bin/horizon-session || fail "Xvnc would query the public IP"
# the page served to the browser is the patched one: a refused clipboard write is kept, not dropped
# (fetched into variables first: under pipefail, `curl | grep -q` fails when grep stops reading early)
index=$(curl -s "http://127.0.0.1:$PORT/")
bundle=$(grep -o 'assets/ui-[A-Za-z0-9_-]*\.js' <<< "$index" | head -1 || true)
[[ -n $bundle ]] || fail "no ui bundle referenced by the page"
js=$(curl -s "http://127.0.0.1:$PORT/$bundle")
grep -q '_htbResolve' <<< "$js" || fail "KasmVNC page is not patched ($bundle)"
# openbox rule: the server selector stays a normal window (only the VDI session window is maximized)
launcher=$(cx su - test -c 'DISPLAY=:1 xdotool search --name "^Omnissa Horizon Client$"' | head -1)
[[ -n $launcher ]] || fail "launcher window not found"
! cx su - test -c "DISPLAY=:1 xprop -id $launcher _NET_WM_STATE" | grep -q MAXIMIZED || fail "launcher is maximized"
echo OK
