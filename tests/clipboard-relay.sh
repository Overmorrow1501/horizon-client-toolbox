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

# client mode starts exactly one relay against the host display. No X server needed for this part,
# so it runs before the container is up.
grep -q 'horizon-clipboard-relay' "$ROOT/horizon-toolbox.sh" || fail "client mode does not start the relay"
grep -A3 'horizon-clipboard-relay' "$ROOT/horizon-toolbox.sh" | grep -q 'pgrep' ||
    fail "no guard against starting a second relay"

"${P[@]}" run -d --rm --name "$NAME" -p "127.0.0.1:$PORT:6901" "$IMAGE" >/dev/null
sleep 3
cx useradd -m -G wheel test
cx systemctl start horizon-browser@test || fail "unit horizon-browser@test did not start"

for _ in $(seq 30); do on_display xprop -root >/dev/null 2>&1 && break; sleep 1; done
on_display xprop -root >/dev/null 2>&1 || fail "display :1 never came up"

for f in clipboard-lib.py fake-horizon-owner.py selinfo.py abandon-incr-reader.py time-to-owner.py; do
    "${P[@]}" cp "$HERE/$f" "$NAME:/tmp/$f"
    cx chmod 644 "/tmp/$f"
done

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

# once published, ownership is stable: the relay must not re-take its own selection. The host's
# X -> Wayland bridge appears to degrade after repeated claim-and-drop cycles, so churn is a bug.
on_display "python3 /tmp/fake-horizon-owner.py --text STABLE1 --placeholder-ms 300 --run-seconds 20" &
sleep 4
first=$(on_display "python3 /tmp/selinfo.py" | sed 's/ .*//')
sleep 5
second=$(on_display "python3 /tmp/selinfo.py" | sed 's/ .*//')
[[ $first == "$second" ]] || fail "selection ownership is flapping: $first then $second"
wait

# an owner that is not horizon-protocol is never hijacked, and stays readable. This is the
# testable half of "host -> VDI keeps working": browser-origin text is owned by Xvnc, and if the
# relay took it, Horizon would read the relay's copy back instead of the host's.
on_display "python3 /tmp/fake-horizon-owner.py --text BROWSERORIGIN --placeholder-ms 0 \
            --run-seconds 12 --name some-other-client" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=some-other-client' <<< "$info" || fail "relay hijacked a non-Horizon owner: $info"
grep -q 'text=BROWSERORIGIN' <<< "$info" || fail "non-Horizon content no longer readable: $info"
wait

# PRIMARY is never touched
pinfo=$(on_display "python3 /tmp/selinfo.py --selection PRIMARY")
! grep -q 'name=horizon-clipboard-relay' <<< "$pinfo" || fail "relay took PRIMARY: $pinfo"

# the owner dying while the relay is settling must not kill or wedge the relay
on_display "python3 /tmp/fake-horizon-owner.py --text VANISH1 --placeholder-ms 5000 --run-seconds 1" &
sleep 4
on_display "python3 /tmp/fake-horizon-owner.py --text AFTERVANISH --placeholder-ms 300 --run-seconds 12" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'text=AFTERVANISH' <<< "$info" || fail "relay did not recover after the owner vanished: $info"
cx pgrep -f horizon-clipboard-relay > /dev/null || fail "relay died when the owner vanished"
wait

# owners appearing and vanishing in rapid succession: the window between reading the selection
# owner and asking it anything is where a BadWindow lands, and Xlib's default handler exits
for _ in $(seq 12); do
    on_display "python3 /tmp/fake-horizon-owner.py --text CHURN --placeholder-ms 400 --run-seconds 0.15" || true
done
cx pgrep -f horizon-clipboard-relay > /dev/null || fail "relay died when owners vanished in quick succession"

# a reader that abandons an INCR transfer leaves the relay writing to a destroyed window, which
# is a BadWindow, which Xlib answers by terminating the process unless an error handler says not to
on_display "python3 /tmp/fake-horizon-owner.py --text-file /tmp/big.txt --placeholder-ms 300 --run-seconds 20" &
sleep 5
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'len=300000' <<< "$info" || fail "relay is not serving the large value to abandon: ${info:0:120}"
for _ in $(seq 5); do on_display "python3 /tmp/abandon-incr-reader.py" || true; done
cx pgrep -f horizon-clipboard-relay > /dev/null || fail "relay died when a reader abandoned an INCR transfer"
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'len=300000' <<< "$info" || fail "relay stopped serving after an abandoned INCR transfer: ${info:0:120}"
wait

# a second copy during the settle window wins; the older value must not be published
on_display "python3 /tmp/fake-horizon-owner.py --text OLDVALUE --placeholder-ms 300 --run-seconds 3" &
sleep 1
on_display "python3 /tmp/fake-horizon-owner.py --text NEWVALUE --placeholder-ms 300 --run-seconds 12" &
sleep 5
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'text=NEWVALUE' <<< "$info" || fail "stale value published after a rapid second copy: $info"
wait

# copying the same text again, after something else has owned the clipboard in between, must be
# relayed again: "already published" stops being true the moment another owner takes the selection
on_display "python3 /tmp/fake-horizon-owner.py --text REPEATME --placeholder-ms 300 --run-seconds 7" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=horizon-clipboard-relay' <<< "$info" || fail "setup for the repeat-copy test: first copy was not relayed: $info"
wait
on_display "python3 /tmp/fake-horizon-owner.py --text HOSTSIDE --placeholder-ms 0 --run-seconds 5 --name some-other-client" &
wait
on_display "python3 /tmp/fake-horizon-owner.py --text REPEATME --placeholder-ms 300 --run-seconds 12" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=horizon-clipboard-relay' <<< "$info" ||
    fail "a repeat copy was suppressed after another owner held the clipboard, so it never reached the host: $info"
grep -q 'text=REPEATME' <<< "$info" || fail "the repeat copy did not carry the text: $info"
wait

# the relay publishes soon after the placeholder is replaced, not after a fixed stability window:
# the browser can only write the text while its tab is focused, so every 100 ms here is a copy lost
# by a user who leaves the tab a little sooner. Measured before this rule: ~900-1300 ms.
t2o=$(mktemp)
on_display "python3 /tmp/time-to-owner.py --from-name horizon-protocol --to-name horizon-clipboard-relay --timeout-s 5" > "$t2o" &
t2o_pid=$!
sleep 0.3
on_display "python3 /tmp/fake-horizon-owner.py --text FASTSETTLE --placeholder-ms 300 --run-seconds 8" &
wait $t2o_pid || fail "relay never took ownership: $(cat "$t2o")"
ms=$(sed -n 's/^ms=//p' "$t2o")
rm -f "$t2o"
(( ms <= 650 )) || fail "relay too slow after the placeholder: ${ms} ms (want <= 650)"
wait

# another client taking CLIPBOARD mid-round (in browser mode: the page uploading the host's
# clipboard) is never republished as Horizon's - that would hand the host its own text back as if
# the VDI had copied it, and overwrite the VDI's copy too
on_display "python3 /tmp/fake-horizon-owner.py --text VDIVALUE --placeholder-ms 1500 --run-seconds 10" &
sleep 0.2
on_display "python3 /tmp/fake-horizon-owner.py --text HOSTVALUE --placeholder-ms 0 --run-seconds 10 --name some-other-client" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=some-other-client' <<< "$info" || fail "relay republished another owner's value mid-round: $info"
cx grep -q 'owner changed mid-round' /tmp/relay.log || fail "relay did not log abandoning the round"
wait

# Horizon claiming CLIPBOARD again with the value the relay already published (it does, after a grab
# release, with no new copy) is republished too: Xvnc has just forwarded Horizon's placeholder to the
# browser, so staying silent leaves a single space on the host. Seen live on 2026-12-06.
on_display "python3 /tmp/fake-horizon-owner.py --text SAMEAGAIN --placeholder-ms 300 --run-seconds 4" &
sleep 3
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=horizon-clipboard-relay' <<< "$info" || fail "setup for the same-value reclaim test: first copy was not relayed: $info"
wait
on_display "python3 /tmp/fake-horizon-owner.py --text SAMEAGAIN --placeholder-ms 300 --run-seconds 8" &
sleep 3
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=horizon-clipboard-relay' <<< "$info" ||
    fail "Horizon re-claimed the published value and the relay stayed silent, leaving the placeholder on the host: $info"
wait

# ...but only when Horizon served a placeholder first. If it re-claims and serves the real value at
# once, Xvnc already forwarded the right text, and re-claiming would only be churn: relay claim,
# Horizon claim, relay claim, each a clipboard flip on the host.
on_display "python3 /tmp/fake-horizon-owner.py --text SAMEAGAIN --placeholder-ms 0 --run-seconds 8" &
sleep 3
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=horizon-protocol' <<< "$info" ||
    fail "the relay re-claimed a value Horizon already served correctly (ownership churn): $info"
wait

# Shipping anything that writes clipboard text to a log fails the whole task, so assert it rather
# than trust it: --verbose was on for every section above, and every value relayed appears below.
log=$(cx cat /tmp/relay.log)
for leaked in RELAYTEST1 STABLE1 AFTERVANISH NEWVALUE OLDVALUE BROWSERORIGIN RICHTEST LATEVALUE FASTSETTLE VDIVALUE HOSTVALUE SAMEAGAIN; do
    ! grep -q "$leaked" <<< "$log" || fail "the relay logged clipboard text ($leaked)"
done

# and the error handler really is what kept the relay alive above, not luck
grep -q 'ignored .* X error' <<< "$log" ||
    fail "the relay never reported ignoring an X error, so the handler went unexercised"

echo OK
