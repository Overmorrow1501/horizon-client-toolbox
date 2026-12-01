# Investigation notes: Horizon Client 2512 in a container

Why the image is built the way it is. For checks you can run on your own machine, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

Omnissa Horizon Client 2512 runs from this image and a remote session stays open under distrobox. With plain podman (`horizon-toolbox.sh`) the client starts and reaches the display; a full session there is not yet confirmed.
Getting there meant fixing five separate problems. Four were stacked on top of each other under distrobox, and a fifth only shows up with plain podman. Each was traced to its root cause and fixed in the `Dockerfile`.

Test hosts: NixOS with GNOME 50 on Wayland, rootful podman 5.8, distrobox; and Bazzite (Fedora-based) with GNOME on Wayland, podman 6.1, distrobox 1.8.2.5, SELinux enforcing.

A later addition, [browser mode](#browser-mode-kasmvnc), runs Horizon on the container's own X server (KasmVNC) and shows it in a browser tab, so the host's display stack no longer matters. It was tested on the NixOS host (niri, podman 5.8.9).

## At a glance

| # | Symptom | Root cause | Fix in the image | Evidence |
| --- | --- | --- | --- | --- |
| 1 | Client won't start: `GLIBCXX_3.4.30 not found (required by /lib/omnissa/libcrtbora.so)` | Oracle Linux 9's `libstdc++` stops at GLIBCXX 3.4.29 (GCC 11). Horizon 2512 needs 3.4.30 (GCC 12). Omnissa bundles a newer copy, but only the `/usr/bin/horizon-client` shell launcher uses it | Register `/usr/lib/omnissa/gcc` in `/etc/ld.so.conf.d` so every process gets the bundled `libstdc++`; a build check fails on any GLIBCXX/CXXABI miss | Exact error reproduced by starting the binary without the launcher; 96/96 Horizon libraries and 152 system C++ programs resolve afterwards |
| 2 | Client aborts (`Trace/breakpoint trap`) when "View Certificate" is clicked | An earlier Dockerfile replaced Omnissa's OpenSSL 3.0.19 with symlinks to the system OpenSSL 3.5; `CdkSsl_GetPublicKey` then passes a pointer as an allocation size and glib aborts | Keep Omnissa's OpenSSL; pin `opensc` to `0.23.0-6.el9` (last EL9 build needing only `OPENSSL_3.0.0`); build check that `opensc` resolves against Omnissa's OpenSSL | gdb backtrace; bad size `0x55555571b0a0`; the click works with Omnissa's OpenSSL and crashes with the system one |
| 3 | Remote session closes right after launch; session log full of `BadShmSeg` | `distrobox create --unshare-ipc` puts the container in its own IPC namespace, so the host's Xwayland can't attach the client's MIT-SHM segments | Don't use `--unshare-ipc` (plain podman: `--ipc=host`) | Xwayland's and the container's IPC namespace ids differed, then matched; `BadShmSeg` count went to 0 |
| 4 | Session still closes ~1.5 s in: `X Window System error … request_code 135 (XKEYBOARD) minor_code 8` | `horizon-protocol` calls `XSetModifierMapping`; the mapping change makes GTK call `XkbGetMapChanges`, Xwayland answers `BadValue`, and GTK's default X error handler exits | An `LD_PRELOAD` shim (`libhorizon-compat.so`) that makes `XSetModifierMapping` a no-op, preloaded only into Horizon by a wrapper at `/usr/local/bin/horizon-client` | gdb backtrace with `GDK_SYNCHRONIZE=1`; with the shim, 5 calls blocked, 0 X errors, session stays open |
| 5 | Plain podman only: session never starts, `VERIFY bora/lib/misc/hostinfoPosix.c:2842` | The forked child that starts `horizon-protocol` calls `iopl(0)` and aborts if it fails; podman's default seccomp filter blocks `iopl` unless the container has `CAP_SYS_RAWIO` | The same shim answers `iopl(0)` with success and refuses every other level, so no capability is added | `iopl(0)` fails with EPERM in the container and returns 0 with the shim; a full session with the fix is not yet confirmed |

Two smaller portability fixes came out of testing on a second host and without distrobox (see [Portability findings](#portability-findings)).

## How the failures were stacked

Each problem hid the next one: fixing one let the client get further and hit the next.

1. **Start-up:** the client died before showing a window (`GLIBCXX_3.4.30`).
2. **Certificate warning:** the client reached the server, showed the "untrusted connection" warning, and crashed on "View Certificate".
3. **Session start:** login and app launch worked, then the session closed within a second. The first cause found was `BadShmSeg`.
4. **Session start, again:** with `BadShmSeg` gone the session still closed. The real cause was an X keyboard error that GTK treats as fatal.
5. **Plain podman:** running the same image without distrobox, the session process failed to start, because podman's default seccomp filter applies there and distrobox's privileged container skips it.

Method throughout: reproduce the symptom, find the exact failing call (logs, `ldd -r`, gdb), test one change in the running container, and only then put it in the Dockerfile and rebuild.

## Issue 1: `GLIBCXX_3.4.30 not found`

The base image's C++ runtime is one GCC release too old for Horizon 2512, and the vendor's built-in workaround only applies in one launch path.

- **What the system provides:** `/usr/lib64/libstdc++.so.6.0.29` (GCC 11), highest version tag `GLIBCXX_3.4.29`.
- **What Horizon needs:** `readelf -V` over the RPM's files: 11 of them require `GLIBCXX_3.4.30`, including `libcrtbora.so`.
- **Omnissa's own workaround:** the RPM ships `/usr/lib/omnissa/gcc/libstdc++.so.6` (has 3.4.30). The `/usr/bin/horizon-client` shell script runs `ldd -r` on its libraries and, if anything is missing, prepends that directory to `LD_LIBRARY_PATH`. Through the script, the client starts.
- **Why it still fails:** starting `/usr/lib/omnissa/horizon/bin/horizon-client` without the script's environment reproduces the exact message, including the `/lib/omnissa/` path. That path comes from `/lib/libclientSdkCPrimitive.so`, whose RUNPATH `$ORIGIN/omnissa` resolves to `/lib/omnissa`. The binary also contains "Pop the LD_LIBRARY_PATH" / "Clear LD_LIBRARY_PATH" strings, so any process that doesn't inherit the script's environment fails.

| Option tested | Result | Decision |
| --- | --- | --- |
| Symlink `/usr/lib/omnissa/libstdc++.so.6` → bundled copy | 11 of 14 failing files fixed; 3 still fail | Rejected |
| `/etc/ld.so.conf.d/omnissa-gcc.conf` with `/usr/lib/omnissa/gcc` + `ldconfig` | 0 of 96 Horizon files fail; direct start works; all 152 system C++ programs still resolve (the newer runtime is backward compatible) | Chosen |

A build step fails if any Horizon file reports a GLIBCXX/CXXABI miss, so a future base-image or Horizon bump can't ship broken. The check was shown to fail on the old image and pass on the new one.

## Issue 2: crash on "View Certificate"

An earlier Dockerfile swapped Horizon's own OpenSSL for the system one, and Horizon's certificate code breaks on the newer OpenSSL.

- **Where it dies:** the kernel log shows `trap int3 … in libglib-2.0.so.0` (the container's glib). An `int3` in glib means a fatal glib error.
- **Which error:** gdb: `g_malloc0` ← `CdkSsl_GetPublicKey` ← `ServerErrorHandler::OnSslError`. A breakpoint on huge `g_malloc0` sizes caught `0x55555571b0a0`, a memory address, not a length.
- **Why:** gdb showed `/usr/lib/omnissa/libcrypto.so.3` loaded, which that Dockerfile made a symlink to the system OpenSSL 3.5. Horizon is built against, and ships, OpenSSL 3.0.19 (its log says "Built using OpenSSL 3.0.19").
- **Test:** with Omnissa's own 3.0.19 libraries, "View Certificate" works; with the system 3.5 it crashes.

**Why the symlinks were there, and how both now work**

- The smart-card module is loaded into the Horizon process. EL9's current `opensc-0.23.0-7` needs `OPENSSL_3.4.0` symbols (`EVP_MD_CTX_get_size_ex`), which 3.0.19 lacks, so with Omnissa's OpenSSL it can't load. That is the likely reason the system OpenSSL was symlinked in.
- A process can load only one `libcrypto.so.3`, so it was "smart card or certificate dialog". Every `opensc` build in Oracle's repos up to `0.23.0-6.el9` needs only `OPENSSL_3.0.0`; only `-7` needs 3.4.
- `-7`'s only change is "Avoid using mlock()/munlock() to unbreak opensc in chromium browsers", no security fix. So `opensc` is pinned to `-6` and excluded from dnf updates.
- All Horizon libraries resolve against 3.0.19. A build check fails if `opensc` stops resolving against Omnissa's OpenSSL.

Smart-card login was tested and works with this setup.

## Issue 3: `BadShmSeg` and the container's IPC namespace

`--unshare-ipc` hides the client's shared-memory segments from the host's X server.

- **Evidence:** the session log (`horizon-protocol-*.log`) showed repeated `XErrorEvent: request 130.x … BadShmSeg` and `BadAccess`. Request 130 is MIT-SHM: the client puts image data in System V shared memory and the X server reads it directly.
- **Why:** that only works if both sides share an IPC namespace. `/proc/<pid>/ns/ipc` differed between Xwayland and the container.
- **Fix:** create the distrobox without `--unshare-ipc` (`--root --unshare-netns --unshare-process --init` still isolates the VPN). Podman then reports `IpcMode=host`. The plain-podman script uses `--ipc=host`.
- **Result:** 0 `BadShmSeg` lines, but the session still closed, which led to issue 4.

## Issue 4: session closes on `XKEYBOARD` `BadValue`

GTK exits the Horizon client when Xwayland rejects a keymap request that a Horizon call indirectly triggers.

- **Who closed the session:** the session log says `ViewControl Remote Disconnect: socket closed` → `ViewControlResponse: Error: (906)`. ViewControl is the local link between `horizon-protocol` and the client UI; the UI process was gone, with no crash logged.
- **Why it exited:** its stderr: `Gdk-WARNING: … received an X Window System error … BadValue … request_code 135 (XKEYBOARD) minor_code 8`. GTK 3's default X error handler prints this and exits. Opcode 135 = XKEYBOARD (`xdpyinfo -queryExtensions`); minor 8 = `X_kbGetMap` (`XKB.h` in xorgproto).
- **Which call:** gdb with `GDK_SYNCHRONIZE=1` and a breakpoint on `_XError` for major 135 / code 2: `gtk_main` → `gdk_x11_display_translate_event` → `XRefreshKeyboardMapping` → `XkbGetMapChanges` → `BadValue`. GTK was handling a "keyboard mapping changed" event.
- **What changes the mapping:** `objdump -T`: `horizon-protocol` imports `XSetModifierMapping`. Library versions were current (libX11 1.8.12, Xwayland 24.1), so this is not an outdated library.
- **Fix:** a shim that turns `XSetModifierMapping` into a no-op, via `LD_PRELOAD`. Result: 5 calls blocked, 0 X errors, session stays open.

The shim is compiled in a separate build stage, so the final image has no compiler. The wrapper `/usr/local/bin/horizon-client` preloads it and runs the vendor launcher. `/usr/local/bin` comes before `/usr/bin` in `PATH`, so only Horizon processes get the shim.

## Issue 5: `VERIFY hostinfoPosix.c:2842` under plain podman

Horizon checks that it can drop I/O-port privilege before starting the session process, and podman's default seccomp filter makes that call fail.

- **Symptom:** launching an app prints "Signal received" several times and `Omnissa Horizon Client unrecoverable error: (crtbora) VERIFY bora/lib/misc/hostinfoPosix.c:2842`. The UI gives up connecting to the session's control socket, and no `horizon-protocol` log is created: the session process never started.
- **Reasoning:** the message appears twice, between "Signal received" lines, which fits a child the UI forks to exec `horizon-protocol`. `hostinfoPosix.c` is VMware code also published in open-vm-tools, where `Hostinfo_ResetProcessState` runs in such a child: it resets signal handlers, then `VERIFY`s that `iopl(0)` returned 0. (The line number was not checked against Omnissa's build.)
- **Test:** `iopl(0)` in the container: `-1 Operation not permitted`. With `--cap-add SYS_RAWIO`, even as a non-root user: `0`. Podman's default seccomp profile allows `iopl` only with `CAP_SYS_RAWIO`. distrobox runs privileged, with no seccomp filter, so it never hits this.
- **Options:** `--cap-add SYS_RAWIO` works but lets root in the container call `iopl(3)` and get raw access to the host's I/O ports. A custom seccomp profile would mean maintaining a copy of podman's built-in default.
- **Fix:** the shim also defines `iopl()`: level 0 returns 0, any other level fails with `EPERM`. Lowering to level 0 is a no-op in a container where nothing can raise it, so nothing is granted.

## Portability findings

Found while running the image without distrobox and on a second host.

| Finding | Effect | Fix |
| --- | --- | --- |
| The session's X cookie is bound to the host name, and podman gives a container its own | `XOpenDisplay` fails under plain podman | `horizon-toolbox.sh` passes `--hostname "$(hostname)"` |
| In systemd mode podman mounts its own tmpfs on `/tmp`, over a bind mount of `/tmp/.X11-unix` | The X socket is invisible in the container | The script gives the container its own `--tmpfs /tmp`; the nested X socket mount then lands on top |
| The image's `/usr/lib/tmpfiles.d/x11.conf` has `D! /tmp/.X11-unix` | With a read-write bind mount, the container's boot **deletes the host's X sockets**. Host apps keep working via abstract sockets, but containers with their own network namespace lose the display until the next login | The script mounts `/tmp/.X11-unix` read-only. Connecting to a socket on a read-only mount still works; deletion doesn't |
| distrobox 1.8.2.5 does not pass `XAUTHORITY` into `--root` containers (host `sudo` keeps it) | "Authorization required, but no authorization protocol specified" | The wrapper sets `XAUTHORITY` from `/run/user/<uid>/.mutter-Xwaylandauth.*` (GNOME, tested) or `xauth_*` (KDE, untested) when missing |
| The container's host name under distrobox differs from the host's | None: the session's cookie file also has a wildcard entry | — |
| SELinux enforcing (Fedora-based host) | No denials seen | The script uses `--security-opt label=disable`; distrobox does the same |

## Dead ends

| Hypothesis | Test | Outcome |
| --- | --- | --- |
| Host GTK/GIO variables passed in by distrobox (`GIO_EXTRA_MODULES`, `GTK_PATH`, `XDG_DATA_DIRS` pointing at host-only paths) cause the crash | Same run with and without them | Crash in both: not the cause. The "failed to load module" lines are harmless |
| The "untrusted connection" warning comes from a CA missing in the container | `openssl verify` of the server chain; the chain ends in a new root that is only cross-signed by an older trusted root; that new root added to the container's trust store | OpenSSL already accepts the chain; Horizon still warns with the root trusted. Reverted. The warning is Horizon's own check (`sslVerificationMode 2` = warn); "Continue" is fine |
| `--cap-add SYS_RAWIO` for issue 5 | Works | Not used: it also allows `iopl(3)` |
| A real X server avoids Xwayland's keymap handling | Xephyr nested in a GNOME Wayland session | No input reached the Xephyr window: unusable. GNOME 50 ships no Xorg session |
| Horizon's keyboard-sync options trigger the keymap error | `~/.omnissa/config` with `mks.keyboard.sync*AtGrab`, `RemoteDisplay.enableKeyboardLEDStateSync` and `mks.keyboard.enableVDPLocaleSync` set to `FALSE` | Same error |

## Browser mode (KasmVNC)

Goal: one image that works on any Linux host, whatever its desktop. Horizon draws on an X server inside the container, and you use it from a browser tab on the same machine, as linuxserver.io images do. Desktop mode and distrobox keep working unchanged.

### Choices

| Option | Outcome |
| --- | --- |
| KasmVNC's own EL9 RPM (`kasmvncserver_oracle_9_1.5.2_x86_64.rpm`) on the existing Oracle Linux 9 image, plus openbox from EPEL | Chosen: every fix above stays as it is; one X server that is also the web server; clipboard sync built in |
| linuxserver.io `baseimage-selkies` | Rejected: no EL9 flavour (Alpine, Arch, Debian, Fedora 44, Kali, Ubuntu); s6 instead of systemd; the OpenSSL/opensc problem (issue 2) would have to be solved again on another distro |
| Xvfb + x11vnc + noVNC | Rejected: three parts instead of one, clipboard only through a side panel |
| Smart-card reader on the device with the browser | Not possible from a web page: WebUSB blocks USB class 0x0B (smart card) on purpose. The reader stays on the host, as in desktop mode |

### Findings

| # | Finding | Effect | Fix |
| --- | --- | --- | --- |
| B1 | KasmVNC's RPM needs `perl-DateTime-TimeZone`, `perl-Switch`, `perl-YAML-Tiny`, which Oracle ships only in CodeReady Builder | `dnf install` fails: `nothing provides perl-…` | Install it with `--enablerepo=ol9_codeready_builder`, for that command only. It adds about 340 packages (+330 MB) |
| B2 | Without `-publicIP`, Xvnc asks internet services for the host's public IP at every start (for its optional UDP/WebRTC transport): log line `ICE: Querying public IP…` | Every start contacts outside servers | `-publicIP 127.0.0.1`; the log then says `Using public IP 127.0.0.1 from args` |
| B3 | `vncserver` (KasmVNC's Perl wrapper) and `kasmvnc.yaml` aren't needed | — | The session script calls `Xvnc` directly with explicit flags. No TLS (`-sslOnly 0`): `http://127.0.0.1` counts as a secure origin for the browser |
| B4 | No login is `-DisableBasicAuth`; with `~/.kasmpasswd` present, basic auth is on | — | The session script picks the flag from the file. The script writes the file only when `HORIZON_PASSWORD` is set, and deletes it at every start, so the login follows the current start |
| B5 | Xvnc listens on the container's bridge address, and the 127.0.0.1 publish only limits the host side | Other containers on the podman network (and anything the host routes to it) could open the page; with no login, that gives a session with an unlocked smart card | An nftables rule in the container accepts port 6901 only from podman's gateway (where the host's published port arrives from). Tested: another container gets no answer |
| B6 | If Xvnc died, the client relaunch loop kept failing every 2 s while the unit stayed active | The page stayed dead until `stop` | The session script exits when Xvnc is gone, systemd restarts the unit (`Restart=on-failure`), and stale `/tmp/.X1-lock` files are removed at start |
| B7 | Horizon's server selector window: `WM_CLASS "horizon-client", "Horizon-client"`, title "Omnissa Horizon Client" | — | The openbox rule maximizes and undecorates normal `Horizon-client` windows, except the one with that title. The remote-desktop window's class couldn't be seen without a VDI, so the rule is unconfirmed |
| B9 | In window modes ("Window - Large" was saved for the desktop), Horizon sizes the remote desktop once at start (902×510 here) and never again: neither openbox maximizing the window to 1920×963 nor a manual resize to 1200 px produced a topology change in `horizon-protocol-*.log` (`SetGuestSize: This is not full screen`) | The remote desktop doesn't follow the browser tab | The session starts `horizon-client --desktopSize=full` (= `view.defaultDesktopSize` 2, full screen on one monitor). Full screen follows the display, which KasmVNC resizes with the tab. Confirmed by hand. Only browser mode: `/etc/omnissa/horizon-default-config` would change desktop mode too |
| B8 | The page's user is not in a login session (systemd unit, `User=`) | Could have blocked pcsc access through polkit | It doesn't: the polkit rule only checks `wheel`. `opensc-tool -l` as that user lists the reader and card |

The `XSetModifierMapping` shim (issue 4) stays in the wrapper. Whether Xvnc would reject the keymap change the way Xwayland does wasn't tested.

## Dockerfile changes

| Change | Why |
| --- | --- |
| Build stage `FROM oraclelinux:9 AS shim` compiling `libhorizon-compat.so` (`XSetModifierMapping` no-op, `iopl(0)` success) | Issues 4 and 5; keeps the compiler out of the final image |
| `opensc` → `opensc-0.23.0-6.el9`, plus `excludepkgs=opensc` in `/etc/dnf/dnf.conf` | Issue 2 |
| Removed the `ln -sf` of `libcrypto.so.3` / `libssl.so.3` into `/usr/lib/omnissa` | Issue 2 |
| `/etc/ld.so.conf.d/omnissa-gcc.conf` + `ldconfig` | Issue 1 |
| Build check: no GLIBCXX/CXXABI miss in Horizon files; `opensc` resolves against Omnissa's OpenSSL | Issues 1 and 2 can't come back silently on a base image, Horizon or `opensc` bump |
| Wrapper `/usr/local/bin/horizon-client`: sets `LD_PRELOAD`, and `XAUTHORITY` when missing | Issues 4 and 5; distrobox `XAUTHORITY` finding |
| Example `distrobox create` without `--unshare-ipc` | Issue 3 |
| `kasmvncserver` (KasmVNC 1.5.2, `ENV KASMVNC_URL`), `openbox`, `xorg-x11-utils`, `xdotool`, `nftables`; CodeReady Builder enabled for that install | Browser mode; B1 |
| `/usr/local/bin/horizon-session` (Xvnc + openbox + client relaunch loop), `horizon-browser@.service` (installed, not enabled), openbox rule in `/etc/xdg/openbox/rc.xml` | Browser mode; B2–B7. Not enabled, so distrobox `--init` and desktop mode never start it |

The `%post` scriptlet warning during the Horizon RPM install (`update-desktop-database` missing, `sed` can't rename in `/etc`) is harmless: the install completes and the client runs.

## Known limitations

- **Modifier keys:** the shim stops Horizon from changing the X modifier map. If Caps Lock or Num Lock behave oddly inside a remote session, this is the first suspect.
- **Certificate warning:** Horizon warns on connect even though the server's chain is valid; click "Continue".
- **Pinned `opensc`:** if Oracle removes `0.23.0-6.el9` from its repos, the build fails at install. That's deliberate: a loud failure, not a silent regression.
- **One container at a time** when both use the smart card: each runs its own pcscd against the same reader.
- **Browser mode:** clipboard only (no audio, microphone or webcam), one monitor, used from this machine only. Remote desktops open full screen. Not verified: clipboard in Chromium and Firefox, non-US keyboard symbols, the VPN with the page open (a VPN route over `10.88.0.0/16` would cut the published port).
- **Not verified:** a full VPN + remote-session run with plain podman (which also proves Horizon calls `iopl` through the C library, where the shim can catch it), a session on the Fedora-based host (only start-up and display access were checked there), KDE's auth-file name, WireGuard, Docker.
