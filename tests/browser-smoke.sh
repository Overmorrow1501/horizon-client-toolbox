#!/usr/bin/env bash
# Browser mode end to end, on a podman host with the image built: ./tests/browser-smoke.sh
set -euo pipefail
cd "$(dirname "$0")/.."
T=./horizon-toolbox.sh
TMP=$(mktemp -d)
export HORIZON_NAME=horizon-smoke HORIZON_PORT=16901 HORIZON_HOME=$TMP/settings   # settings dir must get created
unset HORIZON_PASSWORD
fail() { echo "FAIL: $*" >&2; exit 1; }
gone() { for _ in $(seq 20); do sudo podman container exists "$HORIZON_NAME" || return 0; sleep 1; done; fail "container not removed"; }
trap 'sudo podman rm -f -t 2 "$HORIZON_NAME" >/dev/null 2>&1 || true; rm -rf "$TMP"' EXIT
code() { curl -s -o /dev/null -w '%{http_code}' "$@" "http://127.0.0.1:$HORIZON_PORT/" || true; }
wait_code() { for _ in $(seq 30); do [[ $(code "${@:2}") == "$1" ]] && return 0; sleep 1; done; fail "page: expected $1, got $(code "${@:2}")"; }

# no password: page open, warning printed, bound to localhost only
$T browser > "$TMP/out" 2>&1 || { cat "$TMP/out"; fail "browser failed"; }
grep -qF "http://127.0.0.1:$HORIZON_PORT" "$TMP/out" || fail "URL not printed"
grep -qi 'no password' "$TMP/out" || fail "no-password warning not printed"
wait_code 200
binds=$(sudo ss -ltnH "sport = :$HORIZON_PORT" | awk '{print $4}')
[[ -n $binds ]] && ! grep -qv '^127\.0\.0\.1:' <<< "$binds" || fail "bound to: $binds"
[[ $(stat -c %U "$HORIZON_HOME") == "$(id -un)" ]] || fail "settings dir not owned by $(id -un)"

# other containers on the podman bridge can't reach the page directly
ip=$(sudo podman inspect -f '{{.NetworkSettings.IPAddress}}' "$HORIZON_NAME")
peer=$(sudo podman run --rm "${HORIZON_IMAGE:-localhost/horizon-client-toolbox}" curl -s -m 3 -o /dev/null -w '%{http_code}' "http://$ip:6901/" || true)
[[ $peer != 200 ]] || fail "page reachable from another container at $ip"

# a second start fails cleanly
! $T browser > "$TMP/out2" 2>&1 || fail "second browser start succeeded"
grep -q 'already running' "$TMP/out2" || fail "second start: no clear error: $(cat "$TMP/out2")"
[[ $(sudo podman ps -a --filter "name=^$HORIZON_NAME\$" -q | wc -l) == 1 ]] || fail "not exactly one container"

# client refuses in browser mode
rc=0; $T client < /dev/null > /dev/null 2>&1 || rc=$?
[[ $rc == 2 ]] || fail "client: expected exit 2, got $rc"

# vpn copies the config in, root-only (openfortivpn itself fails on the dummy config)
echo 'host = vpn.example.invalid' > "$TMP/vpn.cfg"
$T vpn "$TMP/vpn.cfg" < /dev/null > /dev/null 2>&1 || true
[[ $(sudo podman exec "$HORIZON_NAME" stat -c %a /run/horizon/vpn.config) == 600 ]] || fail "vpn config not copied with mode 600"

$T stop > /dev/null; gone

# with a password: basic auth, password never visible in podman inspect / ps
pw='p a$s"w'
HORIZON_PASSWORD=$pw $T browser > "$TMP/out" 2>&1 || { cat "$TMP/out"; fail "browser with password failed"; }
! grep -qi 'no password' "$TMP/out" || fail "warned although a password is set"
wait_code 401
[[ $(code -u "$(id -un):$pw") == 200 ]] || fail "password rejected"
! sudo podman inspect "$HORIZON_NAME" | grep -qF "$pw" || fail "password in podman inspect"
ps -eo args > "$TMP/ps"; ! grep -qF "$pw" "$TMP/ps" || fail "password in ps"
# a failed second start leaves the running session's login alone
! $T browser > /dev/null 2>&1 || fail "second browser start succeeded"
[[ -f $HORIZON_HOME/.kasmpasswd ]] || fail "second start deleted the running session's password file"
[[ $(code) == 401 && $(code -u "$(id -un):$pw") == 200 ]] || fail "login changed by a failed second start"
$T stop > /dev/null; gone

# password unset again: the saved password file must not keep the login on
$T browser > /dev/null 2>&1 || fail "browser restart without password failed"
wait_code 200
echo OK
