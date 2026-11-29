#!/usr/bin/env bash
# Run horizon-client-toolbox with plain (rootful) podman instead of distrobox.
#   ./horizon-toolbox.sh start            start the container (systemd inside: pcscd, polkit)
#   ./horizon-toolbox.sh vpn <config>     run openfortivpn in the container (interactive, keep the terminal open)
#   ./horizon-toolbox.sh client [args]    run the Horizon client as you, on your display
#   ./horizon-toolbox.sh shell            root shell in the container
#   ./horizon-toolbox.sh stop             stop and remove the container
set -euo pipefail

NAME=${HORIZON_NAME:-horizon-toolbox}
IMAGE=${HORIZON_IMAGE:-localhost/horizon-client-toolbox}
read -r -a PODMAN <<< "${PODMAN:-sudo podman}"   # rootful: pppd needs /dev/ppp
USER_NAME=$(id -un) USER_ID=$(id -u) GROUP_ID=$(id -g)

start() {
    : "${DISPLAY:?DISPLAY is not set: run this from your desktop session}"
    local args=(
        run -d --rm --name "$NAME"
        --hostname "$(hostname)"                     # the session's X cookie is bound to the host name
        --ipc=host                                   # X server must see the client's MIT-SHM segments
        --cap-add NET_ADMIN --device /dev/ppp        # openfortivpn / pppd; the VPN stays in the container's own netns
        --device-cgroup-rule 'c 189:* rmw'           # USB char devices, incl. readers plugged in after start
        -v /dev/bus/usb:/dev/bus/usb -v /run/udev:/run/udev:ro
        # Own /tmp (else systemd mode's /tmp tmpfs hides the X socket). The X socket dir MUST be :ro: the image's
        # systemd-tmpfiles has `D! /tmp/.X11-unix` and would delete the host's X sockets. Connecting still works on :ro.
        --tmpfs /tmp -v /tmp/.X11-unix:/tmp/.X11-unix:ro
        -v "$HOME:$HOME"                             # ~/.omnissa settings and the VPN config
        --security-opt label=disable                 # SELinux hosts: allow the X socket, USB and home mounts
    )
    [[ -n ${XAUTHORITY:-} && -r $XAUTHORITY ]] && args+=(-v "$XAUTHORITY:/run/horizon/Xauthority:ro")
    [[ -S ${XDG_RUNTIME_DIR:-/nonexistent}/pulse/native ]] && args+=(-v "$XDG_RUNTIME_DIR/pulse:/run/horizon/pulse")
    "${PODMAN[@]}" "${args[@]}" "$IMAGE" >/dev/null
    # Same user as on the host, in wheel: the image's polkit rule grants pcsc access to wheel.
    "${PODMAN[@]}" exec "$NAME" sh -c "
        getent group $GROUP_ID >/dev/null || groupadd -g $GROUP_ID $USER_NAME
        id -u $USER_NAME >/dev/null 2>&1 || useradd -M -u $USER_ID -g $GROUP_ID -G wheel -d '$HOME' $USER_NAME"
    echo "started $NAME"
}

client() {
    local env=(-e "DISPLAY=$DISPLAY" -e "HOME=$HOME")
    "${PODMAN[@]}" exec "$NAME" test -e /run/horizon/Xauthority && env+=(-e XAUTHORITY=/run/horizon/Xauthority)
    "${PODMAN[@]}" exec "$NAME" test -S /run/horizon/pulse/native && env+=(-e PULSE_SERVER=unix:/run/horizon/pulse/native)
    exec "${PODMAN[@]}" exec -it --user "$USER_NAME" -w "$HOME" "${env[@]}" "$NAME" /usr/local/bin/horizon-client "$@"
}

case "${1:-}" in
    start)  start ;;
    vpn)    [[ -n ${2:-} ]] || { echo "usage: $0 vpn <openfortivpn config>" >&2; exit 2; }
            exec "${PODMAN[@]}" exec -it "$NAME" openfortivpn -c "$(realpath "$2")" ;;
    client) shift; client "$@" ;;
    shell)  exec "${PODMAN[@]}" exec -it "$NAME" bash ;;
    stop)   "${PODMAN[@]}" stop "$NAME" ;;
    *)      sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
