# horizon-client-toolbox: browser mode (KasmVNC) — design + plan

## Context

`/workspace/horizon-client-toolbox` (own git repo, branch main) builds an Oracle Linux 9 image with Omnissa Horizon
Client 2512, openfortivpn and smartcard support (pinned opensc 0.23.0-6, pcscd under container systemd, polkit rule for
`wheel`). Today Horizon draws on the **host's** X11/Xwayland (distrobox, or `horizon-toolbox.sh start` + `client`),
which needs `--ipc=host`, the host X socket, Xauthority, `--hostname`, and the XSetModifierMapping shim.

Goal: the container brings its **own display** and shows Horizon in a **browser tab on the same machine**, like
linuxserver.io images, so the image runs on any Linux host regardless of its desktop (GNOME/KDE, Wayland/X11).

### Decisions (user)
- Smartcard reader is plugged into the **container host** (browser can't forward it: WebUSB blocks class 0x0B).
- Page reached from the **same machine only** → publish on `127.0.0.1`.
- Media: **clipboard only** (no audio, mic, webcam). **One monitor**, **one VDI** at a time.
- VPN: stays as today, interactive in a **host terminal** (`horizon-toolbox.sh vpn`). Container stays rootful.
- **Keep both modes**: distrobox host-X11 stays; `horizon-toolbox.sh` does **both** host-X11 (`start`/`client`, as
  today) and the new browser mode.
- Settings persist in a **host directory** (my call for the default: `~/.local/share/horizon-toolbox`).
- Page login: **user decides** — `HORIZON_PASSWORD` set → basic auth; unset → no login.
- Tab behaviour: Horizon flow is selector → login (PIN) → VDI picker → separate session window. **Session window
  maximized, other windows normal.** If the client exits, **relaunch it** at the selector.
- Approach **A** chosen: keep OL9 + KasmVNC's own `oracle_9` RPM + openbox, under the existing systemd.

### Approaches considered
- **A (chosen)** OL9 + KasmVNC `kasmvncserver_oracle_9_1.5.2_x86_64.rpm` (verified in the v1.5.2 release, 2026-10-24)
  + openbox (EPEL9 `openbox-3.6.1-18.el9`, verified). Keeps every REPORT.md fix and distrobox mode. Xvnc is the X
  server and serves the web client with clipboard sync.
- B linuxserver `baseimage-selkies`: no EL9 flavour (alpine/arch/debian/fedora44/kali/ubuntu, verified); s6 not
  systemd; OpenSSL/opensc pin must be re-solved; host-X11 mode much harder. Rejected.
- C Xvfb + x11vnc + noVNC: more parts, clipboard only via side panel. Rejected.

### Non-goals / anti-goals
- No access from other devices, no reverse proxy/TLS hardening, no audio/mic/webcam, no multi-monitor.
- Must not regress: smartcard login, VPN, distrobox mode, the build-time library checks.
- Anti-goal: binding the page on anything but 127.0.0.1 (it is an unlocked smartcard session).

## Design

### Image (`Dockerfile`)
- `ENV KASMVNC_URL=https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_oracle_9_1.5.2_x86_64.rpm`;
  `dnf install -y openbox $KASMVNC_URL` in the existing install layer (EPEL already enabled).
- `/etc/kasmvnc/kasmvnc.yaml` (printf/heredoc like the polkit rule): `network.interface: 0.0.0.0` (inside the
  container's netns; exposure is controlled by the host-side `-p 127.0.0.1:…`), fixed `network.websocket_port: 6901`,
  `network.ssl.require_ssl: false` (http://localhost is a browser secure context, so clipboard works — verify),
  `desktop.allow_resize: true`, `command_line.prompt: false`.
- `/usr/local/bin/horizon-session` (X session script): start `openbox`, then
  `while :; do horizon-client; sleep 2; done` (the existing wrapper, so the shim stays; harmless on Xvnc).
- openbox `rc.xml` application rule: maximize + undecorate **only** the VDI session window, matched by its WM_CLASS /
  role (to be read with `xprop` during the spike; not yet known).
- `horizon-browser.service` (systemd unit, **installed but not enabled**, so distrobox `--init` never starts it):
  runs as the user named in `/run/horizon/browser.env`, starts KasmVNC on `:1` with `horizon-session` as xstartup.
  Auth: if `HORIZON_PASSWORD` given → `kasmvncpasswd -u $USER -w` from it; else start with basic auth disabled
  (`Xvnc -disableBasicAuth` — **verify the flag exists in 1.5.2** during the spike).

### Script (`horizon-toolbox.sh`)
- `start` (unchanged, host X11) and new `browser`:
  - same USB/udev/ppp/NET_ADMIN/systemd args as `start`; **no** X socket, Xauthority, `--ipc=host`, `--hostname`.
  - `-p 127.0.0.1:${HORIZON_PORT:-6901}:6901`
  - `-v ${HORIZON_HOME:-~/.local/share/horizon-toolbox}:$HOME` (mkdir -p first), same user/uid creation as `start`.
  - writes user + optional password into the container, `systemctl start horizon-browser`, prints
    `http://127.0.0.1:6901`.
- `vpn <config>`: works in both modes by copying the config in (`podman cp` → `/run/horizon/vpn.config`) instead of
  relying on `$HOME` being mounted at the same path.
- `client`/`shell`/`stop` unchanged. Usage header updated.

### Docs
- README: new "Run in a browser" section (commands, port/env vars, password behaviour, settings dir, limits: clipboard
  only, single monitor, localhost only). TROUBLESHOOTING: page not loading, login, relaunch loop, VPN route covering
  the podman bridge subnet breaks the published port. REPORT.md untouched unless the spike finds new issues.
- Design doc committed in the repo at `docs/superpowers/specs/2026-11-30-browser-mode-design.md`.

### Settled after builder check
- User: settings are **separate per mode** (fine); keyboard **follows the browser** (KasmVNC default, verify with
  symbols in testing).
- My calls:
  - Unit is a template `horizon-browser@.service` (`User=%i`), started as `systemctl start horizon-browser@$USER`.
  - Password never in `podman run -e`/argv (visible in `podman inspect`/`ps`): script reads `HORIZON_PASSWORD` before
    `sudo` and pipes it via `podman exec -i … kasmvncpasswd`. Unset → no login + printed warning.
  - Same container name for both modes (can't run both); `client` refuses in browser mode.
  - openbox rule in `/etc/xdg/openbox/rc.xml`; skip it if Horizon already fullscreens the session.
  - `vpn` copy-in: file mode 600; README notes that relative/host paths inside the VPN config (certs) won't resolve.
  - Settings dir created as the user before `sudo podman`; keep `--security-opt label=disable`.
  - If `vncserver` refuses with no users / missing snakeoil certs, call `Xvnc` directly from the unit.
  - Test clipboard in both Chromium and Firefox.

### Left to the builder (verify in the spike before finalizing)
- `-disableBasicAuth` (or equivalent) in KasmVNC 1.5.2; exact `vncserver` vs direct `Xvnc` invocation under systemd.
- WM_CLASS of the Horizon session window for the openbox rule.
- Whether the XSetModifierMapping/keymap issue occurs on Xvnc (shim stays regardless, for distrobox mode).
- Whether openfortivpn's routes break the `127.0.0.1` port publish (host→bridge→container path).

### Spike findings (2026-12-01, artemis, throwaway container)
- KasmVNC 1.5.2 needs perl deps from CodeReady Builder: `dnf install --enablerepo=ol9_codeready_builder openbox $KASMVNC_URL`
  (342 packages, +329 MB). Without it: `nothing provides perl-DateTime-TimeZone / perl-Switch / perl-YAML-Tiny`.
- Direct `Xvnc` works (no `vncserver`, no yaml, no certs needed):
  `Xvnc :1 -interface 0.0.0.0 -websocketPort 6901 -httpd /usr/share/kasmvnc/www -sslOnly 0 -SecurityTypes None -rfbport 0 -publicIP 127.0.0.1`
  plus `-DisableBasicAuth` for no login → `curl` 200. Without it and with `~/.kasmpasswd`: 401 no creds, 200 with
  `test:p a$s"w` (password piped on stdin: `printf '%s\n%s\n' "$pw" "$pw" | kasmvncpasswd -u USER -w`).
- Without `-publicIP` Xvnc queries the internet for the host's public IP at start (ICE/UDP): always pass `-publicIP 127.0.0.1`.
- Launcher window: `WM_CLASS "horizon-client", "Horizon-client"`, title "Omnissa Horizon Client", normal, not maximized;
  renders fine (screenshot). Session window class not observable without a VDI → openbox rule by class + type, verified
  manually in Task 5.
- `xprop` comes from `xorg-x11-utils`, `xdotool` from EPEL.

## Implementation steps
1. Copy repo to artemis (`rsync -e "ssh -i /workspace/DONOTCOMMIT/id_rsa" … moro@artemis:~/horizon-client-toolbox-dev/`).
2. Spike in a throwaway container from the current image: install KasmVNC + openbox, run Xvnc, check auth flag,
   read session WM_CLASS. Bring findings back.
3. Dockerfile changes; `sudo podman build` on artemis (build checks must still pass).
4. Script `browser` mode + `vpn` copy-in.
5. Docs + design doc; commit in the horizon-client-toolbox repo (on a branch).

## Verification (all on `moro@artemis` via `-i /workspace/DONOTCOMMIT/id_rsa`)
- Build succeeds, existing GLIBCXX/OpenSSL checks pass.
- `./horizon-toolbox.sh browser`: `curl -sI http://127.0.0.1:6901` → 200; `ss -ltnp` shows host bind on 127.0.0.1
  only; with `HORIZON_PASSWORD` → 401 without creds, 200 with.
- `DISPLAY=:1 xdotool search --class horizon` (in container) finds the client; `pkill -f horizon-client` → back within
  a few seconds.
- Headless browser screenshot (or user's browser on artemis) shows the selector.
- Smartcard (needs reader plugged into artemis — none attached now): `opensc-tool -l` as the user in the container;
  smartcard login to a VDI and session window maximized — **manual, by user**.
- VPN: `./horizon-toolbox.sh vpn <cfg>` then page still reachable and VDI connects — manual, by user.
- Regression: `start` + `client` on the host desktop still opens Horizon; distrobox create/enter still works.
