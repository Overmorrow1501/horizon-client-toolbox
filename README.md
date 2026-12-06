# horizon-client-toolbox

A container for working on a remote Omnissa Horizon desktop from any Linux host. It bundles the Horizon client, a FortiGate SSL VPN client and smart-card support, so the host needs nothing but podman, and distrobox if you use that. Horizon can draw on your desktop, or run on the container's own display and be used from a browser tab, so the host's desktop (GNOME, KDE, Wayland, X11, or none) doesn't matter.

Based on Oracle Linux 9. Desktop mode was tested on GNOME on Wayland (Xwayland) on two hosts: NixOS with podman 5.8, and Fedora-based Bazzite with podman 6.1 and SELinux enforcing. Browser mode was tested on the NixOS host; [Good to know](#good-to-know) lists what is confirmed.

## What's inside

| Tool | Package | Notes |
| --- | --- | --- |
| Omnissa Horizon Client 2512 (8.17.1) | Omnissa RPM | Blast sessions, USB redirection, smart-card login |
| FortiGate SSL VPN | `openfortivpn` | Needs a rootful container (pppd) |
| WireGuard tools | `wireguard-tools` | Installed, not tested |
| Smart card | `opensc` 0.23.0-6 (pinned), `pcsc-lite`, `ccid` | pcscd runs under the container's systemd |
| Browser display | KasmVNC 1.5.2 (`oracle_9` RPM), openbox | Only used by `horizon-toolbox.sh browser` |
| Clipboard relay | `horizon-clipboard-relay` (python3 + libX11, no new packages) | Republishes Horizon's X selection as soon as its placeholder is replaced, so VDI → host copies carry the text instead of a placeholder space |
| Clipboard nudge | `horizon-clipboard-nudge` (python3 + libX11) | Browser mode: moves the pointer off Horizon's window for 50 ms once input pauses, because Horizon only hands the VDI's clipboard to X when it loses its keyboard grab |
| KasmVNC page patch | `kasmvnc-clipboard-patch.py`, applied at build | Browser mode: a clipboard write the browser refused is kept and delivered when the tab regains focus, instead of being dropped and overwritten in the VDI |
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

After a build, `tests/image-check.sh` (the browser session inside the image), `tests/browser-smoke.sh` (`horizon-toolbox.sh browser` end to end) `tests/clipboard-relay.sh` (the VDI → host clipboard, against a fake Horizon owner, so it needs no VDI, VPN or smart card) and `tests/clipboard-nudge.sh` (the grab nudge, against a fake window that grabs the keyboard like Horizon) check browser mode. `tests/kasmvnc-patch.sh` checks the page patch on synthetic bundles and needs only python3. All use `sudo podman` and the image in the rootful store.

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
| Files | your home directory at the same path (Horizon settings in `~/.omnissa`) |
| Your user | created in the container at start, in `wheel` (needed for smart-card access) |

Environment overrides: `HORIZON_NAME` (container name, default `horizon-toolbox`), `HORIZON_IMAGE` (default `localhost/horizon-client-toolbox`), `PODMAN` (default `sudo podman`).

Docker is not supported as written: the script relies on podman's systemd mode.

## Run in a browser

`horizon-toolbox.sh browser` starts the same container, but with its own display (KasmVNC). You use Horizon from a browser tab on the same machine, so nothing in the container needs the host's Wayland or X11.

```bash
./horizon-toolbox.sh browser                            # prints http://127.0.0.1:6901
HORIZON_PASSWORD='secret' ./horizon-toolbox.sh browser  # same, with a login (user: your user name)
./horizon-toolbox.sh vpn ~/path/to/vpn.config           # in a terminal: interactive, keep it open
./horizon-toolbox.sh stop
```

- **Login is up to you.** With `HORIZON_PASSWORD` set, the page asks for your user name and that password. Without it there is no login, and anyone on this machine who can reach `127.0.0.1` can use the session, including your unlocked smart card. The script warns when it starts that way. The password is given to the container on stdin, so it shows neither in `ps` nor in `podman inspect`; set it again on every start.
- **Only this machine.** The page is published on `127.0.0.1:${HORIZON_PORT:-6901}`. Inside the container a firewall rule (nftables) accepts the port only from the host, so other containers on the podman network, or anything routed to it, can't reach the page directly.
- **Settings** live in `HORIZON_HOME` (default `~/.local/share/horizon-toolbox`), mounted as your home in the container. They are separate from the settings `start` uses (your real home).
- **In the tab:** the server selector and other windows are normal windows. Remote desktops open full screen (`horizon-client --desktopSize=full`), so the remote desktop resizes with the browser tab. In a window mode ("Window - Large" etc.) Horizon keeps the remote desktop at its starting size. If the Horizon client exits, it starts again after 2 seconds; if the display server dies, the whole session restarts.
- **Clipboard, both ways.** Copy in the VDI (Full or Windowed), **stay in the tab for about a second**, then paste on the host. The browser can only write the host clipboard while the tab is focused (Chromium refuses `navigator.clipboard.write()` from an unfocused document), and a copy needs ~0.8 s to get there: Horizon only hands the VDI's clipboard over when it loses its keyboard grab, so `horizon-clipboard-nudge` triggers that once your input pauses (0.3 s), then Horizon serves a placeholder for ~0.3 s that `horizon-clipboard-relay` replaces. Leave sooner and the host keeps its old content (or a single space) until you **return to the tab**, when the patched page delivers the copy; the VDI keeps your copy either way. If it still goes wrong, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#browser-mode-copies-from-the-vdi-arrive-late-or-as-a-space).
- **Works:** resizing with the browser window. **Doesn't:** audio, microphone, webcam, multiple monitors, other devices.
- **Keyboard:** keys follow the browser's layout.
- **Smart card:** the reader is plugged into this machine, as in the other modes.
- **VPN config:** `vpn` copies the file into the container (root-only). Paths inside it, such as certificate files, must exist in the container.
- `browser` and `start` use the same container name: stop one before starting the other. `client` refuses to run in browser mode.

## Run with podman directly (no script)

What `horizon-toolbox.sh` does, as plain commands, for when you want to see or change each step. Rootful podman throughout (pppd needs `/dev/ppp`), and the image must be in the rootful store (see [Build](#build)). Run these in **bash** (zsh treats the `#` comments inside the array as arguments unless `interactivecomments` is set), as your own user, not in a root shell: `$HOME`, `id` and `$(hostname)` must be yours.

**1. Start the container.** These options are the same for both modes:

```bash
COMMON=(
  --cap-add NET_ADMIN --device /dev/ppp                # VPN (pppd), in the container's own network namespace
  --device-cgroup-rule 'c 189:* rmw'                   # USB devices, incl. a reader plugged in later
  -v /dev/bus/usb:/dev/bus/usb -v /run/udev:/run/udev:ro
  --security-opt label=disable                         # SELinux hosts
)
```

Then add the options for one of the two modes.

Browser mode:

```bash
mkdir -p ~/.local/share/horizon-toolbox                # settings; create it as you, not via sudo
sudo podman run -d --rm --name horizon-toolbox "${COMMON[@]}" \
  --label horizon.mode=browser \
  -p 127.0.0.1:6901:6901 \
  -v ~/.local/share/horizon-toolbox:"$HOME" \
  localhost/horizon-client-toolbox
```

Desktop mode (Horizon draws on your display; run this from a terminal in your desktop session):

```bash
sudo podman run -d --rm --name horizon-toolbox "${COMMON[@]}" \
  --hostname "$(hostname)" --ipc=host \
  --tmpfs /tmp -v /tmp/.X11-unix:/tmp/.X11-unix:ro \
  -v "$XAUTHORITY":/run/horizon/Xauthority:ro \
  -v "$HOME:$HOME" \
  localhost/horizon-client-toolbox
```

The X socket directory **must** be mounted `:ro`; see [Good to know](#good-to-know). On GNOME, `XAUTHORITY` is usually `/run/user/$(id -u)/.mutter-Xwaylandauth.*`. If `XAUTHORITY` is empty (for example niri with xwayland-satellite, which needs no cookie), leave out the `-v "$XAUTHORITY"…` line here and `-e XAUTHORITY=…` in step 3b.

**2. Create your user in the container** (both modes). It has your UID, and it goes in `wheel`, because the image's polkit rule gives `wheel` smart-card access:

```bash
sudo podman exec horizon-toolbox sh -c "
  getent group $(id -g) >/dev/null || groupadd -g $(id -g) $(id -un)
  useradd -M -u $(id -u) -g $(id -g) -G wheel -d '$HOME' $(id -un)"
```

**3a. Browser mode: firewall, login, start.**

```bash
# Accept port 6901 only from the host (podman's gateway), not from other containers on the bridge:
GW=$(sudo podman inspect -f '{{.NetworkSettings.Gateway}}' horizon-toolbox)
sudo podman exec -i horizon-toolbox nft -f - <<EOF
table inet horizon {
    chain input {
        type filter hook input priority 0
        tcp dport 6901 ip saddr $GW accept
        tcp dport 6901 drop
    }
}
EOF

# Optional login (user: your user name). Skip these three lines for no login, and delete an old
# ~/.local/share/horizon-toolbox/.kasmpasswd, or the old password stays in force.
read -rsp 'Page password: ' PW; echo
printf '%s\n%s\n' "$PW" "$PW" | sudo podman exec -i --user "$(id -un)" -e HOME="$HOME" horizon-toolbox kasmvncpasswd -u "$(id -un)" -w
unset PW

sudo podman exec horizon-toolbox systemctl start "horizon-browser@$(id -un)"
```

Then open `http://127.0.0.1:6901`.

**3b. Desktop mode: run Horizon** (in the foreground; closing it ends the command):

```bash
sudo podman exec -it --user "$(id -un)" -w "$HOME" \
  -e DISPLAY="$DISPLAY" -e HOME="$HOME" -e XAUTHORITY=/run/horizon/Xauthority \
  horizon-toolbox horizon-client
```

Always run `horizon-client`, not `/usr/bin/horizon-client`: the wrapper preloads the compatibility shim.

**4. VPN** (both modes; interactive, keep the terminal open):

```bash
sudo podman exec -i horizon-toolbox sh -c 'umask 077; cat > /run/vpn.config' < ~/path/to/vpn.config
sudo podman exec -it horizon-toolbox openfortivpn -c /run/vpn.config
```

**5. Stop:** `sudo podman stop horizon-toolbox`. `--rm` removes the container; your settings stay on the host.

## Good to know

- **Use one container at a time** if both use the smart card: each runs its own pcscd against the same reader.
- **The "untrusted connection" warning on connect is expected.** It's Horizon's own certificate check; the server's chain is valid. Click "Continue".
- **Harmless console noise under distrobox:** `/nix/store/… failed to load` (or similar host paths) and `Could not load a pixbuf` come from host GTK settings distrobox passes in.
- **Modifier keys:** the shim stops Horizon from changing the X modifier map. If Caps Lock or Num Lock behave oddly in a remote session, this is the first suspect.
- **Not yet confirmed:** a full VPN and remote-session run through `horizon-toolbox.sh`, and any session on the Bazzite host (only start-up and display access were checked there). Distrobox on NixOS is confirmed end to end, smart card included.
- **Browser mode, confirmed by hand:** smart-card login to a remote desktop, and the remote desktop resizing with the tab in full screen. **Clipboard confirmed by hand on 2026-12-06** in Brave (Chromium) on niri, against a Windows VDI, in Full and Windowed: VDI → host for text from a few bytes to 64 kB, a copy left behind delivered on return to the tab, and host → VDI. **Not yet confirmed:** clipboard in Firefox (KasmVNC documents seamless clipboard as Chromium-only), copying with the pointer parked outside Horizon's window in Windowed, typing symbols in a non-US layout, and the VPN with the page open. The clipboard's X11 half is covered by `tests/clipboard-relay.sh` and `tests/clipboard-nudge.sh` without a VDI; what they cannot reach is the browser writing the result to the host clipboard. Confirmed on NixOS (podman 5.8): the image check and the browser smoke test pass, the page connects in Firefox, and the session's user sees the smart-card reader and card. The commands in [Run with podman directly](#run-with-podman-directly-no-script) were run as written: browser mode end to end, and desktop mode up to an X connection on niri (xwayland-satellite).
- **Client mode on a Wayland host: VDI → host clipboard does not reach the host clipboard**, even
  with the relay running, and this is a host-side limit rather than an image one. Horizon publishes
  the clipboard to X only when its window loses focus, and `xwayland-satellite` only hands the
  selection to Wayland while an X11 window holds focus — so clicking from the VDI straight into a
  Wayland app drops the text. Measured against a live VDI on 2026-12-04 (niri 26.04, satellite
  0.8.3). Clicking from the VDI into another **X11** window instead does deliver it. Details, the
  confirmation table and the fix (upgrade `xwayland-satellite` past 0.8.3 — fixed upstream in
  satellite's `main`, unreleased as of 0.8.3) are in
  [TROUBLESHOOTING.md](TROUBLESHOOTING.md#client-mode-on-wayland-the-host-clipboard-never-updates-even-with-the-relay-running).
  Browser mode is unaffected.
- **Never mount the host's `/tmp/.X11-unix` read-write into this image.** Its systemd clears that directory at boot, which deletes the host's X sockets until you log in again.

## Troubleshooting

[TROUBLESHOOTING.md](TROUBLESHOOTING.md) maps each known symptom to the commands that confirm its cause on your machine, and the fix. [REPORT.md](REPORT.md) has the background: how each problem was found and why the image works around it the way it does.

## Updating Horizon

Change `ENV URL` in the `Dockerfile` to the new RPM from Omnissa's download page, then rebuild. If the new version needs different library versions, the build check fails and names the problem files.
