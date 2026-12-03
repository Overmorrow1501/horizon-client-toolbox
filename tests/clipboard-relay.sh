#!/usr/bin/env bash
# Checks the clipboard relay against a fake Horizon owner (run on a podman host): ./tests/clipboard-relay.sh [image]
# No VDI, no VPN and no smart card: tests/fake-horizon-owner.py reproduces the race on the container's :1.
set -euo pipefail
IMAGE=${1:-localhost/horizon-client-toolbox}
NAME=horizon-cliptest PORT=16903
P=(sudo podman)
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$HERE")

fail() {
    echo "--- relay log (sizes and timings only; it must never contain clipboard text) ---" >&2
    "${P[@]}" exec "$NAME" cat /tmp/relay.log >&2 2>/dev/null || true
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

for f in clipboard-lib.py fake-horizon-owner.py selinfo.py; do
    "${P[@]}" cp "$HERE/$f" "$NAME:/tmp/$f"
done
cx chmod 644 /tmp/clipboard-lib.py /tmp/fake-horizon-owner.py /tmp/selinfo.py

# The relay under test is always the repo's copy, never whatever the image happens to ship, and
# never two at once: the image starts its own from horizon-session once Task 4 wires it in.
cx pkill -f horizon-clipboard-relay >/dev/null 2>&1 || true
cx touch /tmp/relay.log
cx chmod 666 /tmp/relay.log
if [[ -f $ROOT/horizon-clipboard-relay ]]; then
    "${P[@]}" cp "$ROOT/horizon-clipboard-relay" "$NAME:/tmp/horizon-clipboard-relay"
    cx chmod 755 /tmp/horizon-clipboard-relay
    "${P[@]}" exec -d "$NAME" su - test -c 'DISPLAY=:1 /tmp/horizon-clipboard-relay --verbose >>/tmp/relay.log 2>&1' >/dev/null
    sleep 2
    [[ $(cx pgrep -c -f 'horizon-clipboard-relay --verbose') -ge 1 ]] || fail "the relay did not stay running"
else
    echo "note: no ./horizon-clipboard-relay in the repo - this run only reproduces the race" >&2
fi

# the harness itself still reproduces the race, or nothing below proves anything: the placeholder
# is served first and replaced in place, with no second ownership event for a reader to notice.
# --name keeps the relay out of this one, so the placeholder stays observable long enough to read.
on_display "python3 /tmp/fake-horizon-owner.py --text LATEVALUE --placeholder-ms 2500 --run-seconds 10 --name race-probe" &
sleep 2
early=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=race-probe len=1' <<< "$early" || fail "the fake owner no longer serves a placeholder first: $early"
sleep 3
late=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=race-probe len=9' <<< "$late" || fail "the fake owner never replaced the placeholder: $late"
[[ $(sed 's/ .*//' <<< "$early") == $(sed 's/ .*//' <<< "$late") ]] ||
    fail "the fake owner re-announced ownership instead of updating in place: $early then $late"
wait

# the relay replaces Horizon's placeholder with the settled text
on_display "python3 /tmp/fake-horizon-owner.py --text RELAYTEST1 --placeholder-ms 300 --run-seconds 15" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'text=RELAYTEST1' <<< "$info" || fail "clipboard text not settled: $info"
grep -q 'name=horizon-clipboard-relay' <<< "$info" || fail "relay did not take ownership: $info"
wait

# a payload too large for one X request arrives whole, via INCR
on_display "python3 -c 'open(\"/tmp/big.txt\",\"wb\").write(b\"L\"*300000)'"
on_display "python3 /tmp/fake-horizon-owner.py --text-file /tmp/big.txt --placeholder-ms 300 --run-seconds 20" &
sleep 7
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'len=300000' <<< "$info" || fail "large clipboard truncated or INCR mishandled: ${info:0:120}"
wait

# a real single-space copy is published, not discarded as a placeholder
on_display "python3 /tmp/fake-horizon-owner.py --text ' ' --placeholder-ms 0 --run-seconds 12" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'len=1' <<< "$info" || fail "a genuine single space was not published: $info"
grep -q 'name=horizon-clipboard-relay' <<< "$info" || fail "a genuine single space was not republished by the relay: $info"
wait

# an owner advertising non-text formats is left completely alone
on_display "python3 /tmp/fake-horizon-owner.py --text RICHTEST --placeholder-ms 300 --run-seconds 12 \
            --targets TARGETS,TIMESTAMP,UTF8_STRING,STRING,image/png" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=horizon-protocol' <<< "$info" || fail "relay hijacked a rich clipboard: $info"
wait

echo OK
