#!/usr/bin/env bash
# Run horizon-client-toolbox with plain (rootful) podman instead of distrobox.
#   ./horizon-toolbox.sh start            start the container for your display (systemd inside: pcscd, polkit)
#   ./horizon-toolbox.sh browser          start the container with its own display, used from a browser on this machine
#   ./horizon-toolbox.sh vpn <config>     run openfortivpn in the container (interactive, keep the terminal open)
#   ./horizon-toolbox.sh client [args]    run the Horizon client as you, on your display (not in browser mode)
#   ./horizon-toolbox.sh shell            root shell in the container
#   ./horizon-toolbox.sh stop             stop and remove the container
# browser: HORIZON_PORT (6901), HORIZON_HOME (~/.local/share/horizon-toolbox), HORIZON_PASSWORD (unset = no login)
set -euo pipefail

NAME=${HORIZON_NAME:-horizon-toolbox}
IMAGE=${HORIZON_IMAGE:-localhost/horizon-client-toolbox}
read -r -a PODMAN <<< "${PODMAN:-sudo podman}"   # rootful: pppd needs /dev/ppp
USER_NAME=$(id -un) USER_ID=$(id -u) GROUP_ID=$(id -g)

# What both modes need: VPN, smart card, systemd
COMMON=(
    run -d --rm --name "$NAME"
    --cap-add NET_ADMIN --device /dev/ppp        # openfortivpn / pppd; the VPN stays in the container's own netns
    --device-cgroup-rule 'c 189:* rmw'           # USB char devices, incl. readers plugged in after start
    -v /dev/bus/usb:/dev/bus/usb -v /run/udev:/run/udev:ro
    --security-opt label=disable                 # SELinux hosts: allow the X socket, USB and home mounts
)

# Same user as on the host, in wheel: the image's polkit rule grants pcsc access to wheel.
add_user() {
    "${PODMAN[@]}" exec "$NAME" sh -c "
        getent group $GROUP_ID >/dev/null || groupadd -g $GROUP_ID $USER_NAME
        id -u $USER_NAME >/dev/null 2>&1 || useradd -M -u $USER_ID -g $GROUP_ID -G wheel -d '$HOME' $USER_NAME"
}

start() {
    : "${DISPLAY:?DISPLAY is not set: run this from your desktop session}"
    local args=(
        "${COMMON[@]}"
        --hostname "$(hostname)"                     # the session's X cookie is bound to the host name
        --ipc=host                                   # X server must see the client's MIT-SHM segments
        # Own /tmp (else systemd mode's /tmp tmpfs hides the X socket). The X socket dir MUST be :ro: the image's
        # systemd-tmpfiles has `D! /tmp/.X11-unix` and would delete the host's X sockets. Connecting still works on :ro.
        --tmpfs /tmp -v /tmp/.X11-unix:/tmp/.X11-unix:ro
        -v "$HOME:$HOME"                             # ~/.omnissa settings
    )
    [[ -n ${XAUTHORITY:-} && -r $XAUTHORITY ]] && args+=(-v "$XAUTHORITY:/run/horizon/Xauthority:ro")
    [[ -S ${XDG_RUNTIME_DIR:-/nonexistent}/pulse/native ]] && args+=(-v "$XDG_RUNTIME_DIR/pulse:/run/horizon/pulse")
    "${PODMAN[@]}" "${args[@]}" "$IMAGE" >/dev/null
    add_user
    echo "started $NAME"
}

browser() {
    local dir=${HORIZON_HOME:-$HOME/.local/share/horizon-toolbox} port=${HORIZON_PORT:-6901}
    local password=${HORIZON_PASSWORD:-}            # read here: sudo drops it from the environment
    if "${PODMAN[@]}" container exists "$NAME"; then
        local mode; mode=$("${PODMAN[@]}" inspect -f '{{index .Config.Labels "horizon.mode"}}' "$NAME")
        echo "$NAME is already running (${mode:-display} mode): ./horizon-toolbox.sh stop first" >&2; exit 1
    fi
    mkdir -p "$dir"                                 # as you, so sudo podman doesn't create it root-owned
    rm -f "$dir/.kasmpasswd"                        # login follows HORIZON_PASSWORD of this run, not an old one
    "${PODMAN[@]}" "${COMMON[@]}" --label horizon.mode=browser \
        -p "127.0.0.1:$port:6901" -v "$dir:$HOME" "$IMAGE" >/dev/null
    add_user
    # Xvnc listens on the container's bridge address too: accept only the host (podman's gateway, which the
    # 127.0.0.1 publish comes from), not other containers or anything routed to the bridge.
    local gw; gw=$("${PODMAN[@]}" inspect -f '{{.NetworkSettings.Gateway}}' "$NAME")
    [[ -n $gw ]] || { echo "no podman gateway for $NAME: refusing to open the page" >&2; "${PODMAN[@]}" stop "$NAME" >/dev/null; exit 1; }
    "${PODMAN[@]}" exec -i "$NAME" nft -f - <<EOF
table inet horizon {
    chain input {
        type filter hook input priority 0
        tcp dport 6901 ip saddr $gw accept
        tcp dport 6901 drop
    }
}
EOF
    if [[ -n $password ]]; then
        # stdin only: never in argv (ps) or the container's env (podman inspect)
        printf '%s\n%s\n' "$password" "$password" |
            "${PODMAN[@]}" exec -i --user "$USER_NAME" -e HOME="$HOME" "$NAME" kasmvncpasswd -u "$USER_NAME" -w >/dev/null
    fi
    "${PODMAN[@]}" exec "$NAME" systemctl start "horizon-browser@$USER_NAME"
    echo "started $NAME: open http://127.0.0.1:$port"
    [[ -n $password ]] && echo "login: user $USER_NAME, password from HORIZON_PASSWORD" ||
        echo "warning: no password (HORIZON_PASSWORD unset): anyone on this machine can open the session" >&2
}

client() {
    [[ $("${PODMAN[@]}" inspect -f '{{index .Config.Labels "horizon.mode"}}' "$NAME") != browser ]] ||
        { echo "$NAME runs in browser mode: use the browser tab" >&2; exit 2; }
    local env=(-e "DISPLAY=$DISPLAY" -e "HOME=$HOME")
    "${PODMAN[@]}" exec "$NAME" test -e /run/horizon/Xauthority && env+=(-e XAUTHORITY=/run/horizon/Xauthority)
    "${PODMAN[@]}" exec "$NAME" test -S /run/horizon/pulse/native && env+=(-e PULSE_SERVER=unix:/run/horizon/pulse/native)
    # VDI -> host clipboard. Browser mode gets this from horizon-session; client mode execs the
    # client directly, so there is no session script to hook and the relay is started here, on the
    # host display, with the same env the client gets. One per container: a second would fight the
    # first for the selection.
    "${PODMAN[@]}" exec "$NAME" pgrep -f horizon-clipboard-relay >/dev/null ||
        "${PODMAN[@]}" exec -d --user "$USER_NAME" "${env[@]}" "$NAME" /usr/local/bin/horizon-clipboard-relay
    exec "${PODMAN[@]}" exec -it --user "$USER_NAME" -w "$HOME" "${env[@]}" "$NAME" /usr/local/bin/horizon-client "$@"
}

# Copied in, so it works in both modes; root-only, it may hold the VPN password. Paths inside it must exist in the container.
vpn() {
    "${PODMAN[@]}" exec -i "$NAME" sh -c 'umask 077 && mkdir -p /run/horizon && cat > /run/horizon/vpn.config' < "$1"
    exec "${PODMAN[@]}" exec -it "$NAME" openfortivpn -c /run/horizon/vpn.config
}

case "${1:-}" in
    start)   start ;;
    browser) browser ;;
    vpn)     [[ -n ${2:-} ]] || { echo "usage: $0 vpn <openfortivpn config>" >&2; exit 2; }
             vpn "$2" ;;
    client)  shift; client "$@" ;;
    shell)   exec "${PODMAN[@]}" exec -it "$NAME" bash ;;
    stop)    "${PODMAN[@]}" stop "$NAME" ;;
    *)       sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
