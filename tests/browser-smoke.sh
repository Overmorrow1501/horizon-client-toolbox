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

# a second start fails cleanly
! $T browser > /dev/null 2>&1 || fail "second browser start succeeded"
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
$T stop > /dev/null; gone

# password unset again: the saved password file must not keep the login on
$T browser > /dev/null 2>&1 || fail "browser restart without password failed"
wait_code 200
echo OK
