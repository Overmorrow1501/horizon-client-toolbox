# Browser Mode (KasmVNC) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run Horizon on the container's own display (KasmVNC) and use it from a browser tab at `http://127.0.0.1:6901`, while keeping host-X11 modes (distrobox, `horizon-toolbox.sh start`/`client`).

**Architecture:** The OL9 image adds KasmVNC's `oracle_9` RPM and openbox. A systemd template unit `horizon-browser@<user>.service`, installed but not enabled, runs Xvnc on `:1`. Its X session starts openbox and keeps `horizon-client` running in a relaunch loop. `horizon-toolbox.sh browser` starts the same container as `start`, but with a localhost port and a settings directory mounted instead of the host X11 mounts.

**Tech Stack:** Oracle Linux 9, KasmVNC 1.5.2, openbox 3.6.1 (EPEL9), systemd, rootful podman 5.8, bash.

**Spec:** `docs/superpowers/specs/2026-11-30-browser-mode-design.md`

## Global Constraints

- Build and test only on `moro@artemis`: `ssh -i /workspace/DONOTCOMMIT/id_rsa moro@artemis`; work dir there `~/horizon-client-toolbox-dev` (rsync from `/workspace/horizon-client-toolbox`, excluding `.git`).
- KasmVNC RPM: `https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_oracle_9_1.5.2_x86_64.rpm`, pinned via `ENV KASMVNC_URL`.
- Container port `6901`; host publish `-p 127.0.0.1:${HORIZON_PORT:-6901}:6901`, never another address.
- Settings dir: `${HORIZON_HOME:-$HOME/.local/share/horizon-toolbox}` mounted at `$HOME` in browser mode.
- `HORIZON_PASSWORD` set → basic auth with user `$USER`; unset → no login + warning. Password never in argv or `podman run -e`.
- Unit `horizon-browser@.service` is not enabled in the image.
- Keep: opensc pin, Omnissa OpenSSL, ld.so.conf build checks, shim + `/usr/local/bin/horizon-client` wrapper, polkit rule.
- Same container name (`$NAME`) for both modes.
- Commits in the `horizon-client-toolbox` repo on branch `browser-mode`, author `Moro <moro@users.noreply.github.com>`, trailer `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

- VPN pushes a route covering podman's bridge subnet (10.88.0.0/16): the page dies once the VPN is up. Expected: documented in TROUBLESHOOTING, with the check `ip route` in the container (Task 4).
- `browser` run while a container (either mode) already exists: expected a clear error, not a half-started second container (Task 3 smoke test).
- Password with spaces, quotes or `$`: must work exactly as typed (Task 3 smoke test uses `'p a$s"w'`).
- Settings dir missing, or created root-owned by `sudo`: expected to be created as the user before podman runs (Task 3 smoke test checks the owner).
- `horizon-client` dying immediately in a loop: expected throttled relaunch (`sleep 2`), not a CPU spin (Task 2 check).

---

### Task 1: Spike (throwaway): how KasmVNC starts on OL9, and the window names

**Files:** none committed. Write the findings into the design doc's "Left to the builder" section.

- [ ] **Step 1:** Copy the repo to artemis. Start a throwaway container from `localhost/horizon-client-toolbox`, rootful, with `-p 127.0.0.1:6901:6901`. Inside it, `dnf install -y openbox $KASMVNC_URL`.
- [ ] **Step 2:** Find out whether `Xvnc :1 -interface 0.0.0.0 -websocketPort 6901 -disableBasicAuth …` (or the equivalent `kasmvnc.yaml` keys) starts with `require_ssl: false` when there is no snakeoil cert and no `.kasmpasswd`. Record the exact working command for both cases: with and without a password (password via `kasmvncpasswd -u USER -w` reading stdin).
- [ ] **Step 3:** `curl -sI http://127.0.0.1:6901` on the host. Expected: `200`, or `401` when a password is set.
- [ ] **Step 4:** Run `openbox` + `horizon-client` on `:1`. Open the page in a headless Chromium on artemis (or ask the user) and connect to a server until the session window appears. Record `xprop WM_CLASS WM_WINDOW_ROLE` for each window. Record whether Horizon already makes the session window full screen. Note: a real VDI login needs the user; if it isn't possible, record the launcher class names only and leave the session window rule to Task 5.
- [ ] **Step 5:** Remove the container. Update the spec's "Left to the builder" section with the findings and commit `docs: record KasmVNC spike findings`.

### Task 2: Image: KasmVNC, openbox, session and unit

**Files:** Modify `Dockerfile`. Add the following, inlined in the Dockerfile with printf/heredoc as the existing style does:
- `/etc/kasmvnc/kasmvnc.yaml`
- `/usr/local/bin/horizon-session`
- `/etc/systemd/system/horizon-browser@.service`
- `/etc/xdg/openbox/rc.xml` rule (only if Task 1 shows it is needed)

**Interfaces:**
- Produces:
  - `systemctl start horizon-browser@<user>` serves on container port 6901 on display `:1`.
  - Basic auth is on iff `/home path of user/.kasmpasswd` exists. The exact mechanism comes from Task 1: the unit's ExecStart picks the no-auth flag when the file is missing.
  - `/usr/local/bin/horizon-session` takes no args, starts openbox, then runs `while :; do horizon-client; sleep 2; done`.

- [ ] **Step 1:** Add `openbox` and `$KASMVNC_URL` to the existing `dnf install` layer, plus the three files and the rc.xml rule, using the Task 1 command and values.
- [ ] **Step 2:** Build: `sudo podman build -t localhost/horizon-client-toolbox .` on artemis. Expected: success, with the GLIBCXX/OpenSSL check step passing.
- [ ] **Step 3:** In-image checks. Run the container as in Task 1, `useradd` a test user in wheel, `systemctl start horizon-browser@test`. Expected:
  - `systemctl is-enabled horizon-browser@test` → `disabled`
  - `curl -sI 127.0.0.1:6901` → 200
  - after 5 s, `DISPLAY=:1 xdotool search --class horizon` (or `xprop -root _NET_CLIENT_LIST`) → at least 1 window
  - `pkill -f /usr/lib/omnissa/horizon/bin/horizon-client` → a window is back within 5 s
  - `rpm -q opensc` → `opensc-0.23.0-6.el9`
- [ ] **Step 4:** Commit `feat: KasmVNC browser session in the image`.

### Task 3: Script: `browser` mode, `vpn` copy-in, `client` guard

**Files:**
- Modify `horizon-toolbox.sh`
- Create `tests/browser-smoke.sh`: runs on artemis, exits non-zero on the first failure

**Interfaces:**
- Consumes: `horizon-browser@<user>` from Task 2.
- Produces: `./horizon-toolbox.sh browser` prints `http://127.0.0.1:${HORIZON_PORT:-6901}`. `vpn <cfg>` works in both modes. In browser mode, `client` exits 2 with a message.

- [ ] **Step 1: Write the smoke test.** `tests/browser-smoke.sh` asserts:
  - With `HORIZON_PASSWORD` unset, `browser` succeeds. `curl -so/dev/null -w '%{http_code}' 127.0.0.1:$PORT` → `200`. `sudo ss -ltnH "sport = :$PORT"` shows only `127.0.0.1`. `stat -c %U "$HORIZON_HOME"` → `$USER`.
  - Running `browser` again → non-zero exit, and still exactly one container.
  - `client` → exit 2.
  - `vpn` with a dummy config → `/run/horizon/vpn.config` exists, mode 600. Only check the copy, not the connection: run with `HORIZON_VPN_DRYRUN=1`, or check the file with `podman exec`, whichever the implementation exposes. Do not add a flag just for this; prefer checking the file after a failed openfortivpn run.
  - `stop`. Then with `HORIZON_PASSWORD='p a$s"w'`: no creds → `401`; `-u "$USER:p a\$s\"w"` → `200`. `sudo podman inspect` and `ps aux` do not contain the password.
  - Use `HORIZON_NAME=horizon-smoke`, `HORIZON_HOME=$(mktemp -d)`, `HORIZON_PORT=16901`. `trap` stop + cleanup.
- [ ] **Step 2:** Run it on artemis. Expected: FAIL at the first assertion (`browser` is an unknown command).
- [ ] **Step 3: Implement.** Factor the shared run args out of `start()` into a `common_args` array, reused by `start` and `browser`. Add `browser()`:
  - mkdir the settings dir as the user
  - `podman run` with common args + `-p 127.0.0.1:…` + `-v dir:$HOME`
  - create the user, the same way as `start`
  - if a password is set, pipe it into `podman exec -i … kasmvncpasswd`, run as the user
  - `systemctl start horizon-browser@$USER`
  - print the URL, or the warning when no password is set

  Mark the mode with the container label `horizon.mode=browser`. `client` checks it via `podman inspect`. In `vpn`, `podman cp` + `chmod 600` and then run openfortivpn on `/run/horizon/vpn.config`. Update the usage header (lines 2–8 are printed by `*)`).
- [ ] **Step 4:** Run the smoke test. Expected: `OK`, exit 0.
- [ ] **Step 5:** Commit `feat: horizon-toolbox.sh browser mode`.

### Task 4: Docs

**Files:** Modify `README.md`, `TROUBLESHOOTING.md`, and `REPORT.md` (only if Task 1 or 2 found new issues).

- [ ] **Step 1: README.** New "Run in a browser" section:
  - commands
  - `HORIZON_PORT`, `HORIZON_HOME`, `HORIZON_PASSWORD`
  - no password means anyone on this machine can use the session
  - settings are separate from host-X11 mode
  - limits: localhost only, clipboard only, one monitor, keyboard follows the browser
  - VPN config paths inside the file don't resolve after copy-in

  Update the intro, which currently says the host needs Wayland/X11 implicitly.
- [ ] **Step 2: TROUBLESHOOTING.** Symptom rows and sections for:
  - page doesn't load: `curl`, `systemctl status horizon-browser@$USER`, `journalctl -u`
  - 401 / forgot password: `stop` + `browser` with a new `HORIZON_PASSWORD`
  - blank tab / relaunch loop: Horizon logs in `/tmp/omnissa-$USER/`
  - page dies after the VPN comes up: `ip route` in the container, overlapping 10.88.0.0/16
- [ ] **Step 3:** Commit `docs: browser mode`.

### Task 5: Verification on artemis + hand-off of manual checks

- [ ] **Step 1:** `tests/browser-smoke.sh` passes on a fresh build.
- [ ] **Step 2:** Regression, host-X11 mode: the user, from a desktop session on artemis, runs `./horizon-toolbox.sh start && ./horizon-toolbox.sh client` and the Horizon window opens. Distrobox create/enter as in the README still opens Horizon.
- [ ] **Step 3:** Manual checks by the user, with a reader plugged into artemis:
  - `opensc-tool -l` in the container
  - smartcard login → VDI picker → session window maximized; other windows normal
  - clipboard both ways in Chromium and Firefox
  - symbols typed correctly in your keyboard layout
  - `vpn` + VDI connects with the page still reachable
- [ ] **Step 4:** Report the results. Fix failures through superpowers:systematic-debugging, not ad-hoc.
