# Troubleshooting

How to find out, on your own machine, why Horizon fails in this container. Each section is a symptom, the commands that confirm the cause, and the fix. The background for each fix is in [REPORT.md](REPORT.md).

## Running commands inside the container

Replace `NAME` with your container's name.

| Setup | Run as your user | Run as root |
| --- | --- | --- |
| distrobox | `distrobox enter --root NAME -- <cmd>` | `distrobox enter --root NAME -- sudo <cmd>` |
| `horizon-toolbox.sh` | `sudo podman exec --user "$USER" NAME <cmd>` | `sudo podman exec NAME <cmd>` (or `./horizon-toolbox.sh shell`) |

Commands below marked **(in container)** run inside it; the rest run on the host.

## Where to look first

1. **The terminal you started `horizon-client` from.** Fatal GTK/X errors and Horizon's `VERIFY` messages only go there.
2. **Horizon's logs (in container):** `ls -t /tmp/omnissa-$USER/`
   - `horizon-client-<pid>.log`: login, broker, certificate checks, launch.
   - `horizon-crtbora-<pid>.log`: the UI side of a session (window, connection state).
   - `horizon-protocol-<pid>.log`: the session process (display, X errors, disconnect reason). **Missing = the session process never started.**
3. **Kernel log (host):** crashes show up as traps.
   ```bash
   journalctl -k --since "-30min" | grep -E 'horizon.*(trap|segfault)'
   ```
   `trap int3 … in libglib-2.0.so` means glib hit a fatal error (an abort, not a memory bug).

## Symptom index

| Symptom | Section |
| --- | --- |
| `version 'GLIBCXX_3.4.30' not found` | [C++ runtime](#glibcxx_3430-not-found) |
| `Trace/breakpoint trap` after the certificate warning or on "View Certificate" | [OpenSSL](#crash-on-the-certificate-dialog) |
| Session window opens and closes at once; `BadShmSeg` in the session log | [IPC namespace](#badshmseg-session-closes-immediately) |
| Session closes; terminal shows `request_code 135 (XKEYBOARD) minor_code 8` | [Keymap error](#xkeyboard-badvalue-session-closes-immediately) |
| `VERIFY bora/lib/misc/hostinfoPosix.c:…`, "Signal received", no session (plain podman) | [iopl / seccomp](#verify-hostinfoposixc-plain-podman) |
| `cannot open display`, `Authorization required, but no authorization protocol specified` | [Display access](#cannot-open-display) |
| X apps in **other** containers can't reach the display any more | [Deleted X sockets](#the-hosts-x-sockets-disappeared) |
| No smart-card reader / card in Horizon | [Smart card](#smart-card-not-seen) |
| openfortivpn fails | [VPN](#vpn-does-not-come-up) |
| "Untrusted connection" warning on connect | [Certificate warning](#untrusted-connection-warning) |
| Browser mode: page doesn't load, black tab, or asks for a login you didn't expect | [Browser mode](#browser-mode) |
| Browser mode: page stops working when the VPN comes up | [Browser mode](#browser-mode) |
| Browser mode: a copy from the VDI arrives late, as a space, as the host's old text, or only in Windowed | [Browser-mode copies from the VDI](#browser-mode-copies-from-the-vdi-arrive-late-or-as-a-space) |
| Text copied in the VDI arrives as a single space, or the host clipboard stops updating | [Clipboard from the VDI](#text-copied-in-the-vdi-arrives-as-a-single-space) |

## `GLIBCXX_3.4.30 not found`

The base system's `libstdc++` is older than Horizon needs, and the client was started without Omnissa's bundled copy.

```bash
# (in container) must print the version, with an empty environment:
env -i /usr/lib/omnissa/horizon/bin/horizon-client --version
# (in container) the image registers the bundled copy for every process:
cat /etc/ld.so.conf.d/omnissa-gcc.conf      # expect /usr/lib/omnissa/gcc
ldd -r /usr/lib/omnissa/libcrtbora.so | grep -E 'GLIBCXX|libstdc'   # expect libstdc++ => /usr/lib/omnissa/gcc/...
```

**Fix:** use an image built from this Dockerfile. It fails its own build if any Horizon library still reports a GLIBCXX/CXXABI miss.

## Crash on the certificate dialog

Horizon must use its own OpenSSL 3.0; with the system OpenSSL 3.5 it aborts while reading the server certificate.

```bash
# (in container) both must be regular files (Omnissa's), not symlinks to /usr/lib64:
ls -l /usr/lib/omnissa/libcrypto.so.3 /usr/lib/omnissa/libssl.so.3
# (in container) the smart-card module must load against Omnissa's OpenSSL (no output = good):
LD_LIBRARY_PATH=/usr/lib/omnissa ldd -r /usr/lib64/pkcs11/opensc-pkcs11.so | grep -E 'OPENSSL_|undefined'
rpm -q opensc                                # expect opensc-0.23.0-6.el9
```

**Fix:** use this image; don't symlink the system OpenSSL into `/usr/lib/omnissa`, and don't upgrade `opensc` past `0.23.0-6` (`-7` needs OpenSSL 3.4).

## `BadShmSeg`: session closes immediately

The host's X server can't read the client's shared memory because the container has its own IPC namespace.

```bash
# (in container) count the errors in the newest session log:
grep -c BadShmSeg $(ls -t /tmp/omnissa-$USER/horizon-protocol-*.log | head -1)
# host: Xwayland's IPC namespace ...
sudo readlink /proc/$(pgrep -x Xwayland | head -1)/ns/ipc
# ... must equal the container's:
sudo readlink /proc/$(sudo podman inspect -f '{{.State.Pid}}' NAME)/ns/ipc
sudo podman inspect -f '{{.HostConfig.IpcMode}}' NAME   # expect host
```

**Fix:** recreate the distrobox **without** `--unshare-ipc`. `horizon-toolbox.sh` uses `--ipc=host`.

## `XKEYBOARD` `BadValue`: session closes immediately

Horizon changes the X modifier map at session start, Xwayland rejects GTK's follow-up keymap request, and GTK exits the client. The terminal shows:

```
Gdk-WARNING **: The program 'horizon-client' received an X Window System error.
  (Details: … error_code 2 request_code 135 (XKEYBOARD) minor_code 8)
```

```bash
# (in container) the wrapper with the shim must be what runs:
command -v horizon-client                    # expect /usr/local/bin/horizon-client
grep LD_PRELOAD /usr/local/bin/horizon-client
```

**Fix:** always start `horizon-client` (the wrapper), not `/usr/bin/horizon-client` or `/usr/lib/omnissa/horizon/bin/horizon-client` directly; they skip the shim.

## `VERIFY hostinfoPosix.c` (plain podman)

Before starting the session process Horizon calls `iopl(0)` and aborts if it fails. Podman's default seccomp filter blocks `iopl`.

```bash
# (in container, as your user) without the shim: expect "-1 Operation not permitted" under plain podman
python3 -c 'import ctypes,os;l=ctypes.CDLL(None,use_errno=True);r=l.iopl(0);print(r,os.strerror(ctypes.get_errno()) if r else "ok")'
# with the shim: expect "0 ok"
LD_PRELOAD=/usr/local/lib/libhorizon-compat.so python3 -c 'import ctypes,os;l=ctypes.CDLL(None,use_errno=True);r=l.iopl(0);print(r,os.strerror(ctypes.get_errno()) if r else "ok")'
```

**Fix:** start Horizon through the wrapper (`horizon-client`), which preloads the shim. Avoid `--cap-add SYS_RAWIO` as a workaround: it also lets root in the container raise I/O privilege on the host.

## Cannot open display

```bash
# (in container, as your user) the quickest display test:
python3 -c 'import ctypes;x=ctypes.CDLL("libX11.so.6");x.XOpenDisplay.restype=ctypes.c_void_p;print("ok" if x.XOpenDisplay(None) else "FAILED")'
echo "DISPLAY=$DISPLAY XAUTHORITY=$XAUTHORITY"   # (in container)
ls /tmp/.X11-unix                                # (in container) must list X0 etc.
```

| What you see | Cause | Fix |
| --- | --- | --- |
| `XAUTHORITY` empty, "Authorization required" | distrobox 1.8.x drops `XAUTHORITY` for `--root` containers | `horizon-client` (the wrapper) finds the auth file in `/run/user/<uid>/` by itself; for other programs: `env XAUTHORITY=/run/user/$(id -u)/.mutter-Xwaylandauth.* <cmd>` (GNOME) |
| `/tmp/.X11-unix` empty in the container | Something mounted over `/tmp` (podman systemd mode) | `horizon-toolbox.sh` uses its own `--tmpfs /tmp` plus a read-only `/tmp/.X11-unix` mount |
| Works on the host, fails in a plain podman container | The X cookie is tied to the host name | Run with `--hostname "$(hostname)"` (the script does) |

To see which host names your session's cookie accepts (host): `xauth -f "$XAUTHORITY" list` (entries starting with `#ffff#` are wildcards).

## The host's X sockets disappeared

X programs in containers with their own network namespace suddenly can't connect, while host apps still work.

```bash
ls /tmp/.X11-unix                          # host: empty?
sudo ss -xlp | grep X11-unix               # host: but Xwayland still listens on /tmp/.X11-unix/X0
```

**Cause:** a container from this image booted with the host's `/tmp/.X11-unix` mounted **read-write**. Its systemd-tmpfiles rule `D! /tmp/.X11-unix` emptied the directory.

**Fix:** log out and back in, or reboot, so Xwayland recreates its sockets. Mount `/tmp/.X11-unix` read-only, as `horizon-toolbox.sh` does.

## Smart card not seen

```bash
lsusb                                                   # host: is the reader there at all?
# (in container)
systemctl is-active pcscd.socket                        # expect active
id                                                      # your user must be in wheel (polkit rule)
opensc-tool -l                                          # as your user: lists reader and card
```

- **Only one container at a time:** if two containers from this image run, their pcscd instances compete for the reader. Stop the other one.
- **Plain podman:** the reader must be visible under `/dev/bus/usb` (the script mounts it and allows USB devices with a cgroup rule).

## VPN does not come up

```bash
ls -l /dev/ppp                               # host: must exist
# (in container) after starting openfortivpn:
ip -br addr | grep ppp
```

- The container must be **rootful** (`distrobox create --root`, or `sudo podman`): pppd needs `/dev/ppp`.
- With plain podman the container also needs `--cap-add NET_ADMIN` (the script adds it).
- The VPN lives in the container's own network namespace, so host programs don't see it. That's by design.

## "Untrusted connection" warning

Expected: it's Horizon's own certificate check (`view.sslVerificationMode` 2 = warn), and "Continue" is safe if the server is the one you expect. To check the chain yourself:

```bash
# (in container)
echo | openssl s_client -connect SERVER:443 -servername SERVER 2>/dev/null | grep 'Verify return'   # 0 (ok) = chain valid
```

## Browser mode

```bash
curl -sI http://127.0.0.1:6901 | head -1                          # host: 200 (no login) or 401 (login)
sudo podman exec NAME systemctl status horizon-browser@$USER       # Xvnc, openbox and the client loop
sudo podman exec NAME journalctl -u horizon-browser@$USER -n 50
ls -t /tmp/omnissa-$USER/                                          # (in container) Horizon's logs, as above
```

| What you see | Cause | Fix |
| --- | --- | --- |
| Connection refused | Container or unit not running, or another `HORIZON_PORT` | `./horizon-toolbox.sh stop`, then `browser` again; check the unit status |
| Login asked although you didn't want one, or the password is forgotten | The login follows `HORIZON_PASSWORD` of the current start | `stop`, then `browser` with or without `HORIZON_PASSWORD` |
| Black tab, a window flashes every 2 s | The client exits at once and the loop restarts it | Read the newest `horizon-client-*.log` and the journal above |
| The page dies right after `vpn` connects | The VPN routes cover podman's bridge network (`10.88.0.0/16`), so replies to the published port go into the tunnel | `sudo podman exec NAME ip route`: a VPN route over `10.88.*` confirms it; give podman another subnet (`network.default_subnet` in `containers.conf`) |

## Browser mode: copies from the VDI arrive late or as a space

Copy in the VDI, then paste on the host: the host gets the text if the tab stayed focused for about
a second after the copy. Two things stand between them, both measured on 2026-12-06 against a live
Windows VDI in Brave:

1. **Horizon hands the VDI's clipboard to X only when it loses its keyboard grab** - when the pointer
   leaves its window - not when you press Ctrl+C. Every handover followed a real grab release by
   0.04-0.33 s; a copy made while the grab was held produced no X event and no Horizon log line. In
   View > Full the window covers the display, so the pointer never left and copies stayed inside
   Horizon. `horizon-clipboard-nudge` fixes that: once your keys and buttons have been idle for 300 ms
   it moves the pointer onto a 1x1 window of its own for 50 ms and back, and Horizon publishes.
2. **The browser writes the host clipboard only while the tab is focused.** The text reaches the page
   ~0.8 s after the copy (0.3 s idle, ~0.1 s handover, ~0.3 s placeholder, ~0.1 s relay). Leave the
   tab sooner and Chromium refuses the write. The image patches KasmVNC's page so the refused value is
   kept and written when the tab regains focus, unless you copied something on the host meanwhile;
   before the patch the page dropped it and sent the host's clipboard into the VDI on your next
   click, so Windows lost the copy too.

**Check the pieces** (each should print exactly one process):

```bash
sudo podman exec NAME pgrep -af horizon-clipboard-nudge
sudo podman exec NAME pgrep -af horizon-clipboard-relay
```

**Watch the nudge** (it logs timestamps and yes/no only - never which key):

```bash
sudo podman exec NAME pkill -f horizon-clipboard-nudge
sudo podman exec NAME su - $USER -c 'DISPLAY=:1 horizon-clipboard-nudge --verbose'   # Ctrl-C to stop
```

After a copy you should see `nudged input-during-hold=no` about 0.3 s after you release the keys.
`skipped pointer-not-over-class` means the pointer was not over a Horizon window, so there was no grab
to release. No line at all after a copy means no key or button press was seen.

**Is the page patched?** The browser may still run the old page after an image update: reload the tab
with Ctrl+Shift+R. Then, in DevTools, a refused write still logs `Error writing to client clipboard:
NotAllowedError: ... Document is not focused` - that is expected when you leave quickly - but the copy
should now land on the host as soon as you click back into the tab.

## Text copied in the VDI arrives as a single space

Or the host clipboard stops updating from the VDI altogether, while host → VDI keeps working.

**Cause.** The Horizon client claims the X `CLIPBOARD` selection *before* it has the text, and for
roughly 300 ms answers requests with one byte, a space. It then fills in the real text **in place**,
which generates no second ownership event, so a reader that probes once when the owner changes is
never told to look again. Measured placeholder durations were 279–324 ms, over two sessions whose
ranges did not overlap — treat the figure as deployment- and session-specific. The two readers fail
differently:

| Reader | Behaviour | Result |
| --- | --- | --- |
| `Xvnc` (KasmVNC, browser mode) | probes ~1 ms after the ownership change, never re-reads | always sends the space |
| `xwayland-satellite` (client mode on Wayland) | offers the selection to Wayland *lazily*: it resolves the data from X at paste time rather than snapshotting it | the space only reaches you if you paste within ~320 ms of the copy. Client mode's real failure is the focus gate below, not the placeholder |

`horizon-clipboard-relay` is the fix: it waits for the content to settle and then claims the
selection itself, so both readers get a fresh ownership change that carries the real text. Browser
mode starts it from `horizon-session`; client mode starts it from `horizon-toolbox.sh client`.

**Confirm.** The relay must be running, and the selection's owner tells you the rest:

```bash
# browser mode
sudo podman exec NAME pgrep -af horizon-clipboard-relay            # expect exactly one process
sudo podman cp tests/clipboard-lib.py NAME:/tmp/
sudo podman cp tests/selinfo.py NAME:/tmp/
sudo podman exec NAME su - $USER -c 'DISPLAY=:1 python3 /tmp/selinfo.py'
# client mode: same, but against the host display the client was started with
sudo podman exec NAME su - $USER -c "DISPLAY=$DISPLAY python3 /tmp/selinfo.py"
```

`selinfo.py` prints the owner window, its `WM_NAME` and the current text — so it prints your
clipboard; don't paste its output anywhere. Read it as:

| What it prints after a VDI copy | Meaning |
| --- | --- |
| `name=horizon-clipboard-relay` and the real text | working as intended |
| `name=horizon-protocol len=1` | the relay isn't running, or isn't matching the owner name — check `pgrep`, then run it with `--verbose` (below) |
| `name=horizon-protocol` and the real text | the relay saw a non-text format and left the selection alone by design (`--verbose` says which) |

**Watch it work, and tune it if your farm is slower.** The relay logs sizes, counts and timings —
never contents — with `--verbose`:

```bash
sudo podman exec NAME pkill -f horizon-clipboard-relay
sudo podman exec NAME su - $USER -c 'DISPLAY=:1 horizon-clipboard-relay --verbose'   # Ctrl-C to stop
```

`settled on N bytes after R reads in T ms` is the line to read. The relay checks the selection every
`--poll-ms` (50 ms). A value that **changes** after the relay's first read is Horizon replacing its
placeholder, and is published as soon as it reads the same twice running, so the real text normally
follows the placeholder by about 100 ms. A value that **never changes** is published once it has held
for `--stable-ms`: 600 ms by default, against placeholders measured at 279–324 ms. That margin is
thinner than it looks: the two measurement sessions did not overlap (279–312 ms, then 320–324 ms on
the same deployment a day later), so the duration moves. **If the relay's first read already comes
after a placeholder that outlasts `--stable-ms`, it publishes the space**, and you will see
`settled on 1 bytes` in the log right after a copy that had real text. Raise the window and restart
the session:

```bash
sudo podman exec NAME su - $USER -c 'DISPLAY=:1 horizon-clipboard-relay --stable-ms 1200 --verbose'
```

`owner changed mid-round, abandoning` means another client took the clipboard while the relay was
waiting (in browser mode, the page sending the host's clipboard up). The relay leaves that value
alone rather than republishing it as if the VDI had copied it.

To make it permanent, add the flags to the `horizon-clipboard-relay &` line in
`/usr/local/bin/horizon-session` (via the `Dockerfile`, so it survives container recreation).
`--settle-cap-ms` (2 s) bounds the whole wait, so a hung owner degrades the relay rather than
wedging it.

### Client mode on Wayland: the host clipboard never updates, even with the relay running

If the relay is running and X holds the right text but the **host** clipboard still doesn't update,
this is not a latch and restarting the session will not fix it. It is X input focus. Two facts
combine, both measured on 2026-12-04 against a live VDI (niri 26.04, `xwayland-satellite` 0.8.3):

- The Horizon client publishes the guest clipboard to the X `CLIPBOARD` selection **when its window
  loses focus**, not when you press Ctrl+C. Measured across four runs: every publish landed within
  150 ms of focus leaving the VDI window, and nothing was published during ~4 minutes of cumulative
  focused time.
- `xwayland-satellite` can only hand the selection to Wayland while **an X11 window holds X input
  focus**. With no X window focused it ignores a perfectly good X owner, mapped or unmapped.

So clicking straight from the VDI into a native Wayland app publishes the text at the exact instant
no X window is focused, and the bridge drops it. The clipboard is simply never offered to Wayland.

**Confirm it** without any extra tooling, by changing only where focus goes:

| Click from the VDI into… | Host clipboard |
| --- | --- |
| a native Wayland app (terminal, browser) | does not update |
| another **X11** window — e.g. the Horizon client's own server-selector window | updates with the real text, and keeps working after focus moves on |

If the second row works and the first doesn't, you have this problem and nothing else.
Do not use `xprop -root _NET_ACTIVE_WINDOW` to check focus: under the satellite it goes stale and
keeps reporting the last X window that had focus.

**Fix: upgrade `xwayland-satellite` past 0.8.3.** This is a known upstream bug and it is already
fixed in satellite's `main`, but not in any release yet. [PR #431][sat431] replaces the
`wl_data_device` selection bridge with `ext-data-control-v1`, merged 2026-11-21; the newest release,
0.8.3, is from 2026-09-24 and predates it. Upstream's root cause matches what is measured above:
`wl_data_device.set_selection` requires a recent input-event serial, satellite's only serial comes
from keyboard events on X11 surfaces, and without one the compositor silently skips the
registration. `ext-data-control-v1` needs no serial and no focus — which is why `wl-copy`, which
uses data-control, sets the clipboard here regardless of focus, and why niri advertising both
`zwlr_data_control_manager_v1` and `ext_data_control_manager_v1` is enough for the fixed build.

So: build satellite from `main` or wait for the release after 0.8.3. Nothing in this image needs to
change. Until then, the X11-window route in the table above is the workaround.

[sat431]: https://github.com/Supreeeme/xwayland-satellite/pull/431

**Browser mode is unaffected** — there is no Wayland bridge in the container, and the relay is
exactly what fixes the placeholder there.

> **Never leave `-DLP_Log=verbose` on `Xvnc`.** It writes clipboard contents *and every keystroke*
> to the container journal — during diagnosis it captured a user name, a password and a full typing
> sequence. Use it only to debug, remove it immediately afterwards, and treat any journal captured
> while it was on as containing credentials: `journalctl --rotate --vacuum-time=1s`, or delete the
> container. The image ships without it, and `tests/image-check.sh` fails if it ever appears in
> `horizon-session`.

## Harmless messages

- `Failed to load module: /nix/store/…/gio/modules/…` or similar host paths: distrobox passes host GTK/GIO variables in; the container's glib can't use the host's modules.
- `Could not load a pixbuf from /org/gtk/libgtk/theme/Adwaita/…`: cosmetic.
- `Error in POSTIN scriptlet in rpm package omnissa-horizon-client` during the build: the install completes anyway.

## Going deeper with gdb

For a crash none of the above explains. Installing tools in a running container is temporary; recreating the container removes them.

```bash
# (in container, as root)
dnf install -y gdb
# (in container, as your user) run the client under gdb; reproduce the problem in the window:
GDK_BACKEND=x11 LD_PRELOAD=/usr/local/lib/libhorizon-compat.so \
  gdb -q -ex 'handle SIGPIPE nostop noprint' -ex run -ex 'bt 30' \
  --args /usr/lib/omnissa/horizon/bin/horizon-client
```

- **To find which X request fails:** add `GDK_SYNCHRONIZE=1` (errors are then reported at the call that caused them) and `-ex 'break _XError'`.
  - To stop only on one error kind, add `-ex 'set breakpoint pending on'` and use `break _XError if *(unsigned char*)($rsi+1) == 2 && *(unsigned char*)($rsi+10) == 135` (error code 2 = BadValue, major opcode 135).
  - Opcode numbers differ per X server; list them with `xdpyinfo -queryExtensions`.
- **For glib aborts (`trap int3`):** the backtrace after `run` stops at the trap; the frames below `g_log` / `g_malloc0` name the Horizon function that failed.
