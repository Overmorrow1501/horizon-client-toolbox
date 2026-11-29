# horizon-client-toolbox

A container for working on a remote Omnissa Horizon desktop from any Linux host. It bundles the Horizon client, a FortiGate SSL VPN client and smart-card support, so the host needs nothing but podman, and distrobox if you use that.

Based on Oracle Linux 9. Tested on GNOME on Wayland (Xwayland) on two hosts: NixOS with podman 5.8, and Fedora-based Bazzite with podman 6.1 and SELinux enforcing.

## What's inside

| Tool | Package | Notes |
| --- | --- | --- |
| Omnissa Horizon Client 2512 (8.17.1) | Omnissa RPM | Blast sessions, USB redirection, smart-card login |
| FortiGate SSL VPN | `openfortivpn` | Needs a rootful container (pppd) |
| WireGuard tools | `wireguard-tools` | Installed, not tested |
| Smart card | `opensc` 0.23.0-6 (pinned), `pcsc-lite`, `ccid` | pcscd runs under the container's systemd |
| Misc | `openssh-clients`, `usbutils`, `bash-completion`, `sudo` | |

The VPN runs in the container's own network namespace. It routes only the container's traffic, not the host's.

The image carries several fixes so that Horizon 2512 works in a container. They are explained in [REPORT.md](REPORT.md):
- Horizon's bundled `libstdc++` and OpenSSL 3.0 are used.
- `opensc` is pinned to a build that works with that OpenSSL.
- A small preloaded shim (`libhorizon-compat.so`) works around two things: GTK crashing on Xwayland's keymap error, and podman's seccomp filter blocking `iopl`.

## Build

```bash
git clone https://github.com/Overmorrow1501/horizon-client-toolbox.git
cd horizon-client-toolbox
podman build -t horizon-client-toolbox .
podman save localhost/horizon-client-toolbox | sudo podman load   # rootful podman has its own image store
```

The build fails if Horizon's C++ or OpenSSL libraries stop resolving, so a broken image is never produced silently. Pushes to `main` also build and publish `overmorrow1501/horizon-client-toolbox:latest` via GitHub Actions.

## Run with distrobox

```bash
distrobox create --root --unshare-netns --unshare-process --init \
  --image localhost/horizon-client-toolbox --name horizon
distrobox enter --root horizon                                  # then, inside:
sudo openfortivpn -c ~/path/to/vpn.config                       # keep this terminal open
distrobox enter --root horizon -- horizon-client                # in a second terminal
```

- `--root` is required: openfortivpn's pppd needs `/dev/ppp`.
- `--unshare-netns` keeps the VPN inside the container.
- **Do not add `--unshare-ipc`.** The host's X server must see Horizon's shared-memory segments; without that, sessions close right after they open (`BadShmSeg`).
- distrobox 1.8.x does not pass `XAUTHORITY` into a `--root` container. The image's `horizon-client` wrapper then uses the session's auth file from `/run/user/<uid>/` (`.mutter-Xwaylandauth.*` on GNOME, `xauth_*` on KDE), so nothing extra is needed. Other X programs in the container need `XAUTHORITY` set by hand.
- Depending on the host's distrobox setup, `sudo` inside a rootful container may ask for a password (on Bazzite it does; on NixOS it didn't).

## Run with plain podman (no distrobox)

`horizon-toolbox.sh` runs the same image with rootful podman. The container is not privileged: it gets only the devices, mounts and capabilities Horizon, the VPN and the smart card need. Run it from a terminal inside your desktop session, so `DISPLAY` and `XAUTHORITY` are set.

```bash
./horizon-toolbox.sh start                              # start the container
./horizon-toolbox.sh vpn ~/path/to/vpn.config           # terminal 1: interactive, keep it open
./horizon-toolbox.sh client                             # terminal 2: Horizon, as your user
./horizon-toolbox.sh shell                              # root shell, if needed
./horizon-toolbox.sh stop                               # stop and remove the container
```

What it sets up:

| Need | How |
| --- | --- |
| VPN | `--device /dev/ppp`, `--cap-add NET_ADMIN`, own network namespace |
| X11 shared memory | `--ipc=host` |
| Display | `/tmp/.X11-unix` mounted **read-only**, your Xauthority file, `--hostname` = host name (the X cookie is tied to it) |
| Smart card | `/dev/bus/usb`, a cgroup rule for USB devices (readers plugged in later work too), `/run/udev` |
| Audio | your PipeWire-Pulse socket, if present |
| Files | your home directory at the same path (Horizon settings in `~/.omnissa`, the VPN config) |
| Your user | created in the container at start, in `wheel` (needed for smart-card access) |

Environment overrides: `HORIZON_NAME` (container name, default `horizon-toolbox`), `HORIZON_IMAGE` (default `localhost/horizon-client-toolbox`), `PODMAN` (default `sudo podman`).

Docker is not supported as written: the script relies on podman's systemd mode.

## Good to know

- **Use one container at a time** if both use the smart card: each runs its own pcscd against the same reader.
- **The "untrusted connection" warning on connect is expected.** It's Horizon's own certificate check; the server's chain is valid. Click "Continue".
- **Harmless console noise under distrobox:** `/nix/store/… failed to load` (or similar host paths) and `Could not load a pixbuf` come from host GTK settings distrobox passes in.
- **Modifier keys:** the shim stops Horizon from changing the X modifier map. If Caps Lock or Num Lock behave oddly in a remote session, this is the first suspect.
- **Not yet confirmed:** a full VPN and remote-session run through `horizon-toolbox.sh`, and any session on the Bazzite host (only start-up and display access were checked there). Distrobox on NixOS is confirmed end to end, smart card included.
- **Never mount the host's `/tmp/.X11-unix` read-write into this image.** Its systemd clears that directory at boot, which deletes the host's X sockets until you log in again.

## Troubleshooting

[TROUBLESHOOTING.md](TROUBLESHOOTING.md) maps each known symptom to the commands that confirm its cause on your machine, and the fix. [REPORT.md](REPORT.md) has the background: how each problem was found and why the image works around it the way it does.

## Updating Horizon

Change `ENV URL` in the `Dockerfile` to the new RPM from Omnissa's download page, then rebuild. If the new version needs different library versions, the build check fails and names the problem files.
