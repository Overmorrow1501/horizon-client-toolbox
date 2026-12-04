# Clipboard Relay Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make text copied inside the VDI arrive on the host clipboard, in browser mode and client mode, by republishing Horizon's X selection once its content has settled.

**Architecture:** A single Python script (`ctypes` against `libX11`, no new packages) runs on the same X display as the Horizon client. It polls the `CLIPBOARD` selection; when `horizon-protocol` owns it with changed plain-text content, it re-reads until the value is stable, then claims the selection itself and serves that value. Both eager readers — Xvnc in browser mode, `xwayland-satellite` in client mode — then see a fresh `SelectionSetOwner` carrying the real text instead of Horizon's 280–310 ms placeholder.

**Tech Stack:** Python 3 + `ctypes` + `libX11.so.6` (all already in the image), bash test scripts in the existing `tests/` style, Dockerfile `COPY`.

**Spec:** `docs/superpowers/specs/2026-12-03-kasmvnc-clipboard-design.md`

## Global Constraints

- **Never log clipboard contents.** Sizes and counts only. Shipping anything that writes clipboard text or keystrokes to a log is a failure of the whole task.
- **Never ship `-DLP_Log=verbose`** in `horizon-session` or anywhere else.
- No new packages in the image. `python3` and `libX11.so.6` are present; confirm with `rpm -q python3` and `ldconfig -p | grep libX11` before assuming anything else.
- Act only on selections owned by a window whose `WM_NAME` matches `--owner-name` (default `horizon-protocol`). Never act on a selection the relay itself owns, and never on one owned by anything else. This is the loop-avoidance mechanism and the farm-agnostic mechanism at once — no broker hostname appears anywhere.
- `PRIMARY` is untouched. `SendPrimary` stays 0 in the `Xvnc` invocation.
- No hard-coded sleep tuned to 300 ms. Settling waits for stability with a cap. Measured placeholder durations were 279, 280, 285, 286, 296, 304 and 312 ms on one farm; treat the figure as unknown.
- The relay must exit, not spin, when its X display goes away.
- **Minimise selection ownership changes.** The host bridge appears to degrade
  after repeated claim-and-drop cycles — an hour of test owners taking and
  releasing `CLIPBOARD` preceded a state where no X client could publish to the
  Wayland clipboard at all. So: claim only when the settled value differs from
  what is already published, never re-claim the same value, and never release
  ownership voluntarily. One claim per genuinely new clipboard value, no churn.
  Task 3's no-churn test is the guard for this.

## Review Focus

Five things the spec implies, that the happy-path tests would not catch, most likely first. Each has a test assigned to the task that owns the code.

1. **A clipboard larger than one X request uses `INCR`.** Pasting a long document is ordinary use. A reader that ignores `INCR` gets the size integer instead of the text and would publish garbage. Covered in Task 1, Step 6.
2. **The owner vanishes mid-settle** — the VDI session closes while the relay is re-reading. Must not crash or hang the loop. Covered in Task 3, Step 3.
3. **The X display disappears** (Xvnc restarts; `horizon-session` restarts the session). The relay must exit so it is restarted with the display, not linger against a dead connection. Covered in Task 4, Step 5.
4. **A genuine single-space copy.** The placeholder and a real `" "` are indistinguishable at the instant they appear; the settle rule must publish a stable `" "` rather than discard it. No space-specific logic. Covered in Task 1, Step 8.
5. **Rapid successive copies during the settle window.** The user copies again before the previous value settles; the relay must publish the newest value and not an older one. Covered in Task 3, Step 5.

---

## File Structure

| File | Responsibility |
|---|---|
| `horizon-clipboard-relay` (create, repo root) | The relay. Python 3, `#!/usr/bin/env python3`, installed to `/usr/local/bin/horizon-clipboard-relay`. |
| `tests/clipboard-lib.py` (create) | Shared `ctypes`/`libX11` helpers for the test harness: open display, read selection owner and name, read selection text with `INCR`, enumerate `TARGETS`. |
| `tests/fake-horizon-owner.py` (create) | Imitates `horizon-protocol`: claims `CLIPBOARD`, serves a placeholder then the real text in place with no re-announce. |
| `tests/selinfo.py` (create) | One-shot query: prints the `CLIPBOARD` owner id, its `WM_NAME`, and the text. Used by every assertion. |
| `tests/clipboard-relay.sh` (create) | The test script, in the style of `tests/image-check.sh`. |
| `Dockerfile` (modify) | `COPY` the relay in, make it executable, start it from `horizon-session`. |
| `horizon-toolbox.sh` (modify) | Start the relay in `client()` against the host `$DISPLAY`. |
| `tests/image-check.sh` (modify) | Assert the relay runs in a browser session. |
| `README.md`, `TROUBLESHOOTING.md` (modify) | Symptom-to-cause, focus requirement, `DLP_Log` warning. |
| `docs/upstream/kasmvnc-clipboard-race.md` (create) | The upstream report, for the user to file. |

The relay does not import `tests/clipboard-lib.py`: it ships in the image and must stand alone as one file. The duplication between them is deliberate and small; the test library exists so three test scripts share one implementation.

---

### Task 1: Relay core — settle and republish

**Files:**
- Create: `horizon-clipboard-relay`
- Create: `tests/clipboard-lib.py`, `tests/fake-horizon-owner.py`, `tests/selinfo.py`
- Test: `tests/clipboard-relay.sh`

**Interfaces:**
- Consumes: nothing.
- Produces, in `tests/clipboard-lib.py`:
  - `open_display(name: str) -> ctypes.c_void_p`
  - `atom(d, name: str) -> int`
  - `selection_owner(d, sel: str = "CLIPBOARD") -> tuple[int, str | None]` — window id (0 if none) and `WM_NAME`
  - `selection_targets(d, win: int, sel: str = "CLIPBOARD", timeout: float = 1.0) -> list[str]` — atom names
  - `selection_text(d, win: int, sel: str = "CLIPBOARD", timeout: float = 2.0) -> str | None` — `UTF8_STRING`, following `INCR`
- Produces, in `horizon-clipboard-relay`: a CLI with `--display` (default `$DISPLAY`), `--owner-name` (default `horizon-protocol`), `--poll-ms` (default `200`), `--settle-reads` (default `2`), `--settle-cap-ms` (default `2000`), `--max-bytes` (default `1048576`), `--verbose`.
- Produces, in `tests/fake-horizon-owner.py`: a CLI with `--display`, `--text`, `--placeholder` (default `" "`), `--placeholder-ms` (default `300`), `--run-seconds`, `--name` (default `horizon-protocol`), `--targets` (comma-separated, default `TIMESTAMP,TARGETS,MULTIPLE,TEXT,STRING,UTF8_STRING,COMPOUND_TEXT` — the list the real client advertises).
- Produces, in `tests/selinfo.py`: prints exactly `owner=0x%x name=%s len=%d text=%s`.

- [ ] **Step 1: Write the failing test**

In `tests/clipboard-relay.sh`, following `tests/image-check.sh`: start the image in browser mode on `PORT=16903`, `NAME=horizon-cliptest`, `useradd -m -G wheel test`, `systemctl start horizon-browser@test`, `trap` to `podman rm -f`. Add `fail()` and a `cx()` exec helper. `podman cp` the three test files to `/tmp` in the container. Then:

```bash
# the relay replaces Horizon's placeholder with the settled text
on_display() { cx su - test -c "DISPLAY=:1 $*"; }
on_display "python3 /tmp/fake-horizon-owner.py --text RELAYTEST1 --placeholder-ms 300 --run-seconds 15" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'text=RELAYTEST1' <<< "$info" || fail "clipboard text not settled: $info"
grep -q 'name=horizon-clipboard-relay' <<< "$info" || fail "relay did not take ownership: $info"
wait
```

- [ ] **Step 2: Run test to verify it fails**

Run: `./tests/clipboard-relay.sh` (needs the image built: `sudo podman build -t localhost/horizon-client-toolbox .`)
Expected: FAIL — `relay did not take ownership`, and `text=` showing `" "`, because no relay exists yet. If it reports `text=RELAYTEST1` at this point, the fake owner is not reproducing the race; fix the harness before going on.

- [ ] **Step 3: Implement the test harness**

`tests/clipboard-lib.py` with the signatures in Interfaces. `selection_text` must handle `INCR`: when the property type is the `INCR` atom, delete the property to start the transfer, then accumulate successive `PropertyNotify` chunks until a zero-length one arrives. Select `PropertyChangeMask` on the requestor window before converting, or the chunks are never seen.

`tests/fake-horizon-owner.py` claims `CLIPBOARD` and serves `SelectionRequest` events in a loop: `TARGETS` returns the `--targets` atoms; `TIMESTAMP` returns an `INTEGER`; `TEXT`/`STRING`/`UTF8_STRING`/`COMPOUND_TEXT` return the placeholder before `--placeholder-ms` have elapsed and `--text` after; anything else sets `property` to `None` to refuse. The value changes **in place** — exactly one `XSetSelectionOwner` call for the whole run, no re-announce. Set `WM_NAME` from `--name`.

`tests/selinfo.py` prints the one line in Interfaces, with `name=-` when the owner has no `WM_NAME`.

- [ ] **Step 4: Implement the relay**

`horizon-clipboard-relay`, single-threaded:

- Create an unmapped 1×1 window; own nothing initially.
- Loop forever: drain X events, then every `--poll-ms` evaluate the selection.
- **Serve** `SelectionRequest` for the stored value when the relay owns the selection: `TARGETS` → `TIMESTAMP, TARGETS, TEXT, STRING, UTF8_STRING`; the text targets → the stored value; anything else refused. On `SelectionClear`, forget the stored value and stop claiming to own it.
- **Evaluate:** read the owner. Skip unless `WM_NAME == --owner-name`. Read the text; skip if it equals the last value published or the last value seen from this owner.
- **Settle:** re-read every `--poll-ms` until the value repeats `--settle-reads` times consecutively, or `--settle-cap-ms` elapses, in which case use the newest value read.
- **Republish:** store the settled text and `XSetSelectionOwner` to the relay's window.
- Refuse to publish more than `--max-bytes`; count it and move on.
- `--verbose` logs byte counts and timings only — never text.

- [ ] **Step 5: Run test to verify it passes**

Run: `./tests/clipboard-relay.sh`
Expected: PASS — `text=RELAYTEST1`, `name=horizon-clipboard-relay`.

- [ ] **Step 6: Add the `INCR` test** (Review Focus 1)

```bash
# a payload too large for one X request arrives whole, via INCR
big=$(on_display "python3 -c 'print(\"L\"*300000, end=\"\")'")
on_display "python3 /tmp/fake-horizon-owner.py --text $(printf 'L%.0s' $(seq 1 300000)) --placeholder-ms 300 --run-seconds 15" &
sleep 5
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'len=300000' <<< "$info" || fail "large clipboard truncated or INCR mishandled: ${info:0:120}"
wait
```

Pass the text via a file rather than argv if 300 kB exceeds the argument limit — add `--text-file` to the fake owner and use it here.

- [ ] **Step 7: Run the `INCR` test**

Run: `./tests/clipboard-relay.sh`
Expected: PASS. If it reports a small `len=`, the relay read the `INCR` size integer instead of the data; fix `selection_text` and the relay's equivalent.

- [ ] **Step 8: Add the genuine-single-space test** (Review Focus 4)

```bash
# a real single-space copy is published, not discarded as a placeholder
on_display "python3 /tmp/fake-horizon-owner.py --text ' ' --placeholder-ms 0 --run-seconds 12" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'len=1' <<< "$info" || fail "a genuine single space was not published: $info"
wait
```

- [ ] **Step 9: Run it, then commit**

Run: `./tests/clipboard-relay.sh`
Expected: PASS, `echo OK`.

```bash
git add horizon-clipboard-relay tests/clipboard-lib.py tests/fake-horizon-owner.py tests/selinfo.py tests/clipboard-relay.sh
git commit -m "feat: clipboard relay that republishes Horizon's settled X selection"
```

---

### Task 2: Text-only guard

**Files:**
- Modify: `horizon-clipboard-relay`
- Modify: `tests/fake-horizon-owner.py` (exercise `--targets`), `tests/clipboard-relay.sh`

**Interfaces:**
- Consumes: Task 1's relay and harness.
- Produces: no signature changes. Adds the constant `TEXT_TARGETS = {"TIMESTAMP", "TARGETS", "MULTIPLE", "TEXT", "STRING", "UTF8_STRING", "COMPOUND_TEXT", "text/plain", "text/plain;charset=utf-8"}` to the relay.

- [ ] **Step 1: Write the failing test**

```bash
# an owner advertising non-text formats is left completely alone
on_display "python3 /tmp/fake-horizon-owner.py --text RICHTEST --placeholder-ms 300 --run-seconds 12 \
            --targets TARGETS,TIMESTAMP,UTF8_STRING,STRING,image/png" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=horizon-protocol' <<< "$info" || fail "relay hijacked a rich clipboard: $info"
wait
```

- [ ] **Step 2: Run test to verify it fails**

Run: `./tests/clipboard-relay.sh`
Expected: FAIL — `relay hijacked a rich clipboard`, because Task 1's relay ignores `TARGETS`.

- [ ] **Step 3: Implement the guard in `horizon-clipboard-relay`**

Before settling, call the relay's `TARGETS` read for the owner. Act only if the list contains `UTF8_STRING` or `STRING` **and** every entry is in `TEXT_TARGETS`. Otherwise skip this owner entirely and record nothing about it, so a later plain-text selection from the same owner is still handled.

- [ ] **Step 4: Run test to verify it passes**

Run: `./tests/clipboard-relay.sh`
Expected: PASS — all tests including Task 1's.

- [ ] **Step 5: Commit**

```bash
git add horizon-clipboard-relay tests/fake-horizon-owner.py tests/clipboard-relay.sh
git commit -m "feat: leave non-text clipboard content untouched"
```

---

### Task 3: Loop-avoidance and robustness

**Files:**
- Modify: `horizon-clipboard-relay`, `tests/clipboard-relay.sh`

**Interfaces:**
- Consumes: Task 1 and Task 2.
- Produces: no signature changes.

- [ ] **Step 1: Write the no-churn test**

```bash
# once published, ownership is stable: the relay must not re-take its own selection
on_display "python3 /tmp/fake-horizon-owner.py --text STABLE1 --placeholder-ms 300 --run-seconds 20" &
sleep 4
first=$(on_display "python3 /tmp/selinfo.py" | sed 's/ .*//')
sleep 5
second=$(on_display "python3 /tmp/selinfo.py" | sed 's/ .*//')
[[ $first == "$second" ]] || fail "selection ownership is flapping: $first then $second"
wait
```

- [ ] **Step 2: Run it**

Run: `./tests/clipboard-relay.sh`
Expected: PASS if Task 1 already skips selections the relay owns; FAIL with flapping ids otherwise. Either way, keep the test.

- [ ] **Step 2b: Write the leave-other-owners-alone test**

This is the testable half of the spec's "host → VDI must keep working" goal: text
that originates in the browser is owned by Xvnc, not by `horizon-protocol`, and
the relay must not touch it or Horizon would read the relay's copy instead.

```bash
# an owner that is not horizon-protocol is never hijacked, and stays readable
on_display "python3 /tmp/fake-horizon-owner.py --text BROWSERORIGIN --placeholder-ms 0 \
            --run-seconds 12 --name some-other-client" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=some-other-client' <<< "$info" || fail "relay hijacked a non-Horizon owner: $info"
grep -q 'text=BROWSERORIGIN' <<< "$info" || fail "non-Horizon content no longer readable: $info"
wait

# PRIMARY is never touched
pinfo=$(on_display "python3 /tmp/selinfo.py --selection PRIMARY")
! grep -q 'name=horizon-clipboard-relay' <<< "$pinfo" || fail "relay took PRIMARY: $pinfo"
```

Add `--selection` to `tests/selinfo.py` (default `CLIPBOARD`) for the second assertion.

- [ ] **Step 3: Add the owner-vanishes-mid-settle test** (Review Focus 2)

```bash
# the owner dying while the relay is settling must not kill or wedge the relay
on_display "python3 /tmp/fake-horizon-owner.py --text VANISH1 --placeholder-ms 5000 --run-seconds 1" &
sleep 4
on_display "python3 /tmp/fake-horizon-owner.py --text AFTERVANISH --placeholder-ms 300 --run-seconds 12" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'text=AFTERVANISH' <<< "$info" || fail "relay did not recover after the owner vanished: $info"
cx pgrep -f horizon-clipboard-relay > /dev/null || fail "relay died when the owner vanished"
wait
```

- [ ] **Step 4: Implement the fixes in `horizon-clipboard-relay`**

Treat a conversion timeout, a refusal, or a `BadWindow` from the owner as "no value this round": abandon the settle, publish nothing, and continue the loop. Install an `XSetErrorHandler` that records and ignores errors rather than letting Xlib exit the process — Xlib's default handler terminates on an I/O error, which would kill the relay whenever a selection owner disappears.

- [ ] **Step 5: Add the rapid-successive-copies test** (Review Focus 5)

```bash
# a second copy during the settle window wins; the older value must not be published
on_display "python3 /tmp/fake-horizon-owner.py --text OLDVALUE --placeholder-ms 300 --run-seconds 3" &
sleep 1
on_display "python3 /tmp/fake-horizon-owner.py --text NEWVALUE --placeholder-ms 300 --run-seconds 12" &
sleep 5
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'text=NEWVALUE' <<< "$info" || fail "stale value published after a rapid second copy: $info"
wait
```

- [ ] **Step 6: Run the tests, then commit**

Run: `./tests/clipboard-relay.sh`
Expected: PASS, `echo OK`.

```bash
git add horizon-clipboard-relay tests/clipboard-relay.sh
git commit -m "fix: survive vanishing owners and stale values during settle"
```

---

### Task 4: Wire into browser mode

**Files:**
- Modify: `Dockerfile:81-99` (the `horizon-session` block), and add a `COPY`
- Modify: `tests/image-check.sh`

**Interfaces:**
- Consumes: `horizon-clipboard-relay` from Task 1.
- Produces: `/usr/local/bin/horizon-clipboard-relay` in the image, started by `horizon-session`.

- [ ] **Step 1: Write the failing assertion in `tests/image-check.sh`**

Add after the existing `horizon-session` check:

```bash
[[ $(cx pgrep -c -f horizon-clipboard-relay) -ge 1 ]] || fail "clipboard relay not running in the browser session"
cx test -x /usr/local/bin/horizon-clipboard-relay || fail "relay not installed or not executable"
! cx grep -q 'DLP_Log' /usr/local/bin/horizon-session || fail "verbose DLP logging would ship"
! cx grep -q 'SendPrimary' /usr/local/bin/horizon-session || fail "SendPrimary was changed"
```

Note the `! ... || fail` shape rather than `... && fail`: these scripts run under
`set -euo pipefail`, where a bare failing command as the last statement of a line
aborts the script instead of reporting.

The `SendPrimary` assertion pins the spec's decision to leave middle-click paste
alone: the flag must stay absent from the `Xvnc` invocation, keeping its default
of 0.

- [ ] **Step 2: Run it to verify it fails**

Run: `sudo podman build -t localhost/horizon-client-toolbox . && ./tests/image-check.sh`
Expected: FAIL — `relay not installed or not executable`.

- [ ] **Step 3: Install and start the relay**

In `Dockerfile`, `COPY horizon-clipboard-relay /usr/local/bin/horizon-clipboard-relay` and `chmod 755` it. This is the Dockerfile's first `COPY` of a repo file — the existing scripts are written inline with `printf`, which is unworkable for a file this size, so the file lives in the repo and is copied in.

In the `horizon-session` script, start it after `openbox &` and before the client loop:

```sh
horizon-clipboard-relay &
```

It inherits `DISPLAY=:1`, which the script already exports, and dies with the session when `horizon-session` exits.

- [ ] **Step 4: Run the test to verify it passes**

Run: `sudo podman build -t localhost/horizon-client-toolbox . && ./tests/image-check.sh`
Expected: PASS, `echo OK`.

- [ ] **Step 5: Add the display-loss test** (Review Focus 3)

`tests/image-check.sh` already kills `Xvnc` and waits for the session to come back. Extend that block:

```bash
# the relay must not survive its display: it is restarted with the session
[[ $(cx pgrep -c -f horizon-clipboard-relay) == 1 ]] || fail "relay duplicated or missing after Xvnc restart: $(cx pgrep -c -f horizon-clipboard-relay)"
```

If it fails with a count above 1, make the relay exit when its X connection breaks: set an `XSetIOErrorHandler` that exits non-zero, since the default Xlib behaviour on I/O error is to terminate anyway but the recorded-and-ignored error handler from Task 3 must not swallow it.

- [ ] **Step 6: Run and commit**

Run: `./tests/image-check.sh && ./tests/clipboard-relay.sh`
Expected: both PASS.

```bash
git add Dockerfile tests/image-check.sh horizon-clipboard-relay
git commit -m "feat: run the clipboard relay in browser mode sessions"
```

---

### Task 5: Wire into client mode

**Files:**
- Modify: `horizon-toolbox.sh:87-94` (`client()`)

**Interfaces:**
- Consumes: the relay installed by Task 4.
- Produces: `client()` starts the relay against the host display before exec'ing the client.

- [ ] **Step 1: Write the failing test**

Add to `tests/clipboard-relay.sh` a section that does not need a real X server: assert the wiring exists and is idempotent.

```bash
# client mode starts exactly one relay against the host display
grep -q 'horizon-clipboard-relay' ./horizon-toolbox.sh || fail "client mode does not start the relay"
grep -A3 'horizon-clipboard-relay' ./horizon-toolbox.sh | grep -q 'pgrep' || fail "no guard against starting a second relay"
```

- [ ] **Step 2: Run it to verify it fails**

Run: `./tests/clipboard-relay.sh`
Expected: FAIL — `client mode does not start the relay`.

- [ ] **Step 3: Implement in `client()`**

Before the final `exec`, start the relay detached in the container with the same `DISPLAY` and `XAUTHORITY` env the client gets, only if one is not already running:

```bash
"${PODMAN[@]}" exec "$NAME" pgrep -f horizon-clipboard-relay >/dev/null ||
    "${PODMAN[@]}" exec -d --user "$USER_NAME" "${env[@]}" "$NAME" /usr/local/bin/horizon-clipboard-relay
```

`${env[@]}` is the array `client()` already builds, so `DISPLAY`, `HOME`, `XAUTHORITY` and `PULSE_SERVER` carry over unchanged. Place it after the `env+=` lines and before `exec`.

- [ ] **Step 4: Run the test to verify it passes**

Run: `./tests/clipboard-relay.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add horizon-toolbox.sh tests/clipboard-relay.sh
git commit -m "feat: start the clipboard relay in client mode"
```

- [x] **Step 6: Verify with the user against a real VDI — not automatable** (done 2026-12-04; both questions answered yes, and the run found a separate host-side blocker — see the spec's "Client-mode verification run" section)

Two things in the spec are predicted, not measured, and only a live client-mode session answers them:

1. Does a fresh ownership change from the relay **clear an already-latched** Wayland clipboard? If not, the relay prevents the latch but cannot cure one, and that limitation goes in `TROUBLESHOOTING.md`.
2. Does the relay's **unmapped** window propagate through `xwayland-satellite`? Horizon's own owner window is unmapped and override-redirect and works most of the time, so expect yes — but synthetic tests suggested otherwise, so measure. If it fails, map a 1×1 window and re-measure.

**This must run on a fresh desktop session.** The spec records that the host's
X → Wayland bridge degrades within a session: the identical test succeeded twice
and then failed six consecutive times an hour later, with the Wayland clipboard
going empty whenever an X client claimed the selection. A drifted bridge fails
regardless of whether the relay works, so testing against one proves nothing and
would produce a false negative. Restarting `xwayland-satellite` or logging out
and back in is the suspected reset, untested.

Procedure:

1. Start a fresh desktop session, or at minimum restart `xwayland-satellite`.
2. Establish the baseline **before** involving Horizon: run the fake owner from
   `tests/fake-horizon-owner.py` with `--placeholder-ms 0` and confirm the text
   reaches `wl-paste`. If that fails, the bridge is already degraded — reset it
   and start again. Do not proceed to step 3 without this baseline.
3. `./horizon-toolbox.sh start`, connect the VPN and the VDI.
4. Copy half a dozen distinct strings in the remote desktop, tracing selection
   owner, `WM_NAME`, `map_state`, X content and `wl-paste` together on one
   timeline.
5. Re-run the step 2 baseline afterwards. If it now fails, the session drifted
   during the test and the run is void.

Record the result in the spec under the client-mode section, including whether
the baseline held at both ends. Do not mark this task complete on prediction.

---

### Task 6: Documentation

**Files:**
- Modify: `README.md`, `TROUBLESHOOTING.md`

**Interfaces:**
- Consumes: the finished relay and the Task 5 Step 6 findings.
- Produces: nothing code depends on.

- [ ] **Step 1: Update `README.md`**

In the browser-mode bullet list, replace the unqualified "clipboard both ways" claim with one that states the focus requirement: the browser tab must be **focused** for the clipboard to sync, because Chromium refuses `navigator.clipboard.write()` from an unfocused document. Add the relay to the components table near line 15, one line.

- [ ] **Step 2: Update `TROUBLESHOOTING.md`**

Add one symptom entry in the file's existing symptom → commands → fix shape:

- *Symptom:* text copied in the VDI arrives as a single space, or the host clipboard stops updating entirely.
- *Cause:* Horizon claims the X `CLIPBOARD` selection before it has the text and serves `" "` for ~300 ms, updating in place with no second ownership event. Xvnc reads at +1 ms and never re-reads; `xwayland-satellite` reads at +5 ms and usually but not always re-reads, and latches on failure.
- *Confirm:* the commands that read the selection owner and its content on the relevant display.
- *Fix:* the relay should be running — `pgrep -f horizon-clipboard-relay`.

Add a second, separate warning: **`-DLP_Log=verbose` on `Xvnc` writes clipboard contents and every keystroke to the journal, including passwords.** Use it only for debugging, never leave it on, and treat any journal captured with it as containing credentials.

- [ ] **Step 3: Verify the claims are true, then commit**

Re-read both files against the spec; every number quoted must be one the spec records. Then:

```bash
git add README.md TROUBLESHOOTING.md
git commit -m "docs: clipboard relay, focus requirement, DLP_Log warning"
```

---

### Task 7: Upstream report

**Files:**
- Create: `docs/upstream/kasmvnc-clipboard-race.md`

**Interfaces:**
- Consumes: the spec's measurements.
- Produces: nothing code depends on.

- [ ] **Step 1: Write the report**

A self-contained bug report for the KasmVNC project: Xvnc probes a new selection owner about 1 ms after `SelectionSetOwner` and never re-reads, so any owner that publishes its data asynchronously — Omnissa Horizon's Linux client does, with a ~300 ms placeholder — is captured at its placeholder value forever. Include the `Selection:` debug trace showing `Sending text part of binary clipboard to clients (1 bytes)`, the contrasting 13-byte trace for a synchronous owner, the KasmVNC version (`1.5.2`, `kasmvncserver_oracle_9_1.5.2_x86_64.rpm`), and a reproducer pointer to `tests/fake-horizon-owner.py`. Suggest re-reading on `PropertyNotify` for the selection, or a short re-probe after announcing.

Do not include any real clipboard content or credentials from the diagnosis logs.

- [ ] **Step 2: Commit**

```bash
git add docs/upstream/kasmvnc-clipboard-race.md
git commit -m "docs: upstream report for the KasmVNC selection re-read bug"
```

- [ ] **Step 3: Hand to the user to file**

The report is for the user to post; do not open issues on their behalf.
