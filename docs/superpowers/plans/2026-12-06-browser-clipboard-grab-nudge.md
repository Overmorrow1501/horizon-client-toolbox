# Browser-mode VDI → host clipboard: grab nudge, faster relay, KasmVNC page patch — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A copy made in the Windows VDI reaches the host clipboard ~0.8 s after the user's input pauses, in Horizon Full and Windowed, and a refused browser write is delivered on return instead of overwriting Windows' clipboard.

**Architecture:** A new X client on :1 (`horizon-clipboard-nudge`) moves the pointer out of Horizon's window for 50 ms after input pauses, which makes Horizon fetch and publish the guest clipboard. The existing relay publishes as soon as Horizon's placeholder is replaced and abandons a round when the owner changes. An image-build step patches KasmVNC 1.5.2's minified page so a refused write is kept and resolved on focus.

**Tech Stack:** python3.9 + libX11 via ctypes (like `horizon-clipboard-relay`), bash test scripts driving `sudo podman`, xdotool, KasmVNC 1.5.2 minified JS.

**Spec:** `docs/superpowers/specs/2026-12-06-browser-clipboard-grab-nudge-design.md`

## Global Constraints

- Oracle Linux 9 image, python 3.9: every python file starts with `from __future__ import annotations`; no new packages (python3, libX11.so.6, xdotool already installed).
- KasmVNC is `kasmvncserver-1.5.2-1.el9`; the page bundle is the single file matching `/usr/share/kasmvnc/www/assets/ui-*.js`.
- Never log or print clipboard contents or which keys are pressed; logs carry timestamps, byte counts and yes/no input state only.
- Never add `-DLP_Log` to `Xvnc`.
- Public repo: no hostnames, user names or real clipboard values in code, tests or docs.
- Tests follow the existing pattern: `sudo podman`, the repo's copy of a script is `podman cp`'d into the container and any image-started copy is killed first; `set -euo pipefail`, negative checks written `! cmd || fail "…"`.
- Commits: author `Overmorrow1501 <25981829+Overmorrow1501@users.noreply.github.com>` via `git -c user.name=… -c user.email=… commit` (no global git identity on this host); end messages with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Never stage `horizon-toolbox.sh` (user's unrelated local change).

## Review Focus

1. A long mouse drag or a held modifier in Windows must not be interrupted: no nudge while any key or button is down — test in Task 2 (`xdotool keydown`/`mousedown` → zero nudges until release).
2. Pointer over a non-Horizon window (e.g. the server-selector launcher) must not be warped — test in Task 2 (`--class` mismatch → zero nudges).
3. The browser uploads the host clipboard while the relay is mid-round → relay must not republish that value as Horizon's — test in Task 1.
4. Xvnc restart must leave exactly one nudge process, like the relay — assertion in Task 2's image-check addition.
5. A non-ASCII host clipboard hashes differently on the page's two code paths (`In(string)` vs `In(utf8 bytes)`) → the patch must fall back to today's upload, never to writing a stale VDI value — encoded in Task 3's `_htbResolve` rule (unequal hash → upload) and checked in Task 4's live run.

---

### Task 1: Relay — faster settle, abandon a round when the owner changes

**Files:**
- Modify: `horizon-clipboard-relay` (`settle()` ~445-471, `evaluate()` ~500-540, `main()` args ~557-575)
- Create: `tests/time-to-owner.py`
- Modify: `tests/clipboard-relay.sh`
- Modify: `TROUBLESHOOTING.md` (relay tuning section that names `--settle-reads`)

**Interfaces:**
- Produces: relay CLI `--poll-ms` (default **50**, was 200), `--stable-ms` (default **600**, replaces `--settle-reads`), `--settle-cap-ms` (default 2000, unchanged). Verbose log lines `owner changed mid-round, abandoning` and `settled on N bytes after R reads in T ms` (existing wording kept).
- Produces: `tests/time-to-owner.py --from-name NAME --to-name NAME --timeout-s S` → prints `ms=<int>` (time from the selection owner's WM_NAME first equalling `--from-name` until it equals `--to-name`, polled every 5 ms) or `timeout`; exit 0/1.

- [ ] **Step 1: Write the failing tests** (append to `tests/clipboard-relay.sh`, and copy `time-to-owner.py` in with the other helpers)

```bash
# the relay publishes soon after the placeholder is replaced (C1). Today ~900-1300 ms; target ~450.
on_display "python3 /tmp/time-to-owner.py --from-name horizon-protocol --to-name horizon-clipboard-relay --timeout-s 5" > /tmp/t2o.out &
t2o=$!
sleep 0.3
on_display "python3 /tmp/fake-horizon-owner.py --text FASTSETTLE --placeholder-ms 300 --run-seconds 8" &
wait $t2o || fail "relay never took ownership: $(cat /tmp/t2o.out)"
ms=$(sed -n 's/^ms=//p' /tmp/t2o.out)
(( ms <= 650 )) || fail "relay too slow after the placeholder: ${ms} ms (want <= 650)"
wait

# another client taking CLIPBOARD mid-round (a browser upload) is never republished as Horizon's
on_display "python3 /tmp/fake-horizon-owner.py --text VDIVALUE --placeholder-ms 1500 --run-seconds 10" &
sleep 0.2
on_display "python3 /tmp/fake-horizon-owner.py --text HOSTVALUE --placeholder-ms 0 --run-seconds 10 --name some-other-client" &
sleep 4
info=$(on_display "python3 /tmp/selinfo.py")
grep -q 'name=some-other-client' <<< "$info" || fail "relay republished another owner's value mid-round: $info"
grep -q 'owner changed mid-round' <(cx cat /tmp/relay.log) || fail "relay did not log abandoning the round"
wait
```

- [ ] **Step 2: Run to verify both fail**

Run: `./tests/clipboard-relay.sh` (against the current image retagged or built)
Expected: `FAIL: relay too slow after the placeholder: <~1000> ms`; after temporarily commenting that block, `FAIL: relay republished another owner's value mid-round`.

- [ ] **Step 3: Implement the settle rule in `settle(self, first: bytes, owner: int) -> bytes | None`**

Rule (the only algorithm the tests don't pin): keep `first` and its read time. Every `--poll-ms`: if `self.owner()[0] != owner` → log `owner changed mid-round, abandoning`, return `None`. Read `v`. If `v != first`, a change happened: publish `v` as soon as two consecutive reads after the change are equal. If no change has happened and `--stable-ms` has elapsed since `first` → return `first`. `--settle-cap-ms` → return newest (existing behaviour). `evaluate()` passes the owner window it read. Replace `--settle-reads` with `--stable-ms`; `--poll-ms` default 50.

- [ ] **Step 4: Run the full suite**

Run: `./tests/clipboard-relay.sh`
Expected: `OK` (existing sections — single space, INCR 300000, rich content, no churn, other owner, abandoned INCR, no-content-in-log — still pass).

- [ ] **Step 5: Update `TROUBLESHOOTING.md`** tuning text: stability window is `--stable-ms`; the fast path publishes ~2 polls after the placeholder is replaced; replace the `--settle-reads 8` example with `--stable-ms 1200`.

- [ ] **Step 6: Commit** `fix(relay): publish once the placeholder is replaced; never republish a mid-round owner change`

---

### Task 2: `horizon-clipboard-nudge` — release Horizon's grab after input pauses, shipped in the image

**Files:**
- Create: `horizon-clipboard-nudge` (repo root, executable, like the relay)
- Create: `tests/fake-grab-window.py`
- Create: `tests/clipboard-nudge.sh`
- Modify: `Dockerfile` (COPY next to the relay; `horizon-clipboard-nudge &` after `horizon-clipboard-relay &` in `horizon-session`; `chmod 755`)
- Modify: `tests/image-check.sh`

**Interfaces:**
- Produces: `horizon-clipboard-nudge [--display D] [--idle-ms 300] [--hold-ms 50] [--poll-ms 30] [--class Horizon-client] [--verbose]`. Verbose lines exactly: `nudged input-during-hold=yes|no` and `skipped pointer-not-over-class`, each prefixed with a timestamp; nothing else per event.
- Produces: `tests/fake-grab-window.py --class CLASS --log PATH --run-seconds S`: maps a top-level window covering the root with WM_CLASS `CLASS`; on a real `EnterNotify` it calls `XGrabKeyboard`, on a real `LeaveNotify` it ungrabs (Horizon's observed behaviour); appends `leave` to `PATH` for each non-synthetic LeaveNotify.

- [ ] **Step 1: Write `tests/clipboard-nudge.sh`** (same container setup as `clipboard-relay.sh`; kill any image-started nudge; run the repo copy with `--verbose >>/tmp/nudge.log`). Assertions:

```bash
start_fake() { on_display "python3 /tmp/fake-grab-window.py --class $1 --log /tmp/grab.log --run-seconds 25" & sleep 2; }
leaves() { cx sh -c 'grep -c ^leave /tmp/grab.log || true'; }
pos() { on_display "xdotool getmouselocation" | cut -d' ' -f1,2; }

start_fake Horizon-client
on_display "xdotool mousemove 400 300"; sleep 1; cx sh -c ': > /tmp/grab.log'
before=$(pos)
on_display "xdotool key a"; sleep 1
[[ $(leaves) == 1 ]] || fail "expected exactly one nudge after an input pause, got $(leaves)"
[[ $(pos) == "$before" ]] || fail "pointer not restored: $before -> $(pos)"
sleep 2; [[ $(leaves) == 1 ]] || fail "nudged again while idle"

on_display "xdotool keydown shift"; sleep 1.5
[[ $(leaves) == 1 ]] || fail "nudged while a key was held"
on_display "xdotool keyup shift"; sleep 1
[[ $(leaves) == 2 ]] || fail "no nudge after the held key was released"

on_display "xdotool mousedown 1"; sleep 1.5
[[ $(leaves) == 2 ]] || fail "nudged during a mouse drag"
on_display "xdotool mouseup 1"; sleep 1
[[ $(leaves) == 3 ]] || fail "no nudge after the button was released"
wait

start_fake Some-other-app
on_display "xdotool mousemove 400 300"; sleep 1; cx sh -c ': > /tmp/grab.log'
on_display "xdotool key a"; sleep 1
[[ $(leaves) == 0 ]] || fail "warped the pointer over a non-Horizon window"
wait

! cx grep -vE '^[0-9:.]+ (nudged input-during-hold=(yes|no)|skipped pointer-not-over-class|nudge: .*ms)$' /tmp/nudge.log ||
    fail "nudge log carries something other than timestamps and yes/no"
echo OK
```

- [ ] **Step 2: Run to verify it fails**

Run: `./tests/clipboard-nudge.sh`
Expected: fails at the `podman cp` of the missing `horizon-clipboard-nudge` or `expected exactly one nudge … got 0`.

- [ ] **Step 3: Implement `horizon-clipboard-nudge`**

Port the validated spike (`XQueryKeymap` any non-zero byte, `XQueryPointer` mask `0x1f00`, pre-created 1×1 InputOnly override-redirect window at (0,0) mapped+raised only for the hold, `XWarpPointer` out and back to the saved root position). Class check: the top-level ancestor of the window under the pointer (`XQueryTree` up to the root's child) has `WM_CLASS` class equal to `--class`; on mismatch log `skipped pointer-not-over-class` and do nothing. One nudge per idle transition. Install a protocol X error handler like the relay's; keep Xlib's default I/O handler so the process exits with its display.

- [ ] **Step 4: Run to verify it passes**

Run: `./tests/clipboard-nudge.sh`
Expected: `OK`

- [ ] **Step 5: Ship it.** Dockerfile: `COPY horizon-clipboard-nudge /usr/local/bin/`, start line `'horizon-clipboard-nudge &'` after the relay with a one-line comment (Horizon fetches the guest clipboard only when it loses its keyboard grab). `tests/image-check.sh`, after the relay assertions:

```bash
cx test -x /usr/local/bin/horizon-clipboard-nudge || fail "nudge not installed or not executable"
[[ $(cx pgrep -c -f horizon-clipboard-nudge) == 1 ]] || fail "nudge duplicated or missing after Xvnc restart: $(cx pgrep -c -f horizon-clipboard-nudge)"
```

Run: `sudo podman build -t localhost/horizon-client-toolbox . && ./tests/image-check.sh && ./tests/clipboard-nudge.sh && ./tests/clipboard-relay.sh`
Expected: three `OK`.

- [ ] **Step 6: Commit** `feat: nudge Horizon's keyboard grab after input pauses so it publishes the guest clipboard`

---

### Task 3: KasmVNC page patch — keep a refused write, resolve it on focus, never clobber the VDI

**Files:**
- Create: `kasmvnc-clipboard-patch.py` (repo root)
- Create: `tests/kasmvnc-patch.sh` (runs on the host with python3, no container)
- Modify: `Dockerfile` (COPY + run the patch right after KasmVNC is installed; delete the script afterwards)
- Modify: `tests/image-check.sh`

**Interfaces:**
- Produces: `kasmvnc-clipboard-patch.py BUNDLE.js` → rewrites in place; exit 0. Exit 1 with `anchor <name>: found <n> times, expected 1` if any anchor count ≠ 1, leaving the file untouched. `kasmvnc-clipboard-patch.py --anchors` prints each anchor on its own line (for the test fixture).
- Produces: in the served bundle, the identifiers `_htbPending`, `_htbHost`, `_htbResolve` (marker for image-check).

Anchors and replacements (exact strings from KasmVNC 1.5.2; the JS is fixed copy, not left to the implementer):

| Name | Find (exactly once) | Replace with |
|---|---|---|
| `reset` | `this._clipHash=0,this._mouseLastScreenIndex===0?` | `this._htbHost=this._clipHash\|\|this._htbHost,this._clipHash=0,this._mouseLastScreenIndex===0?` |
| `write-ok` | `navigator.clipboard.write([new ClipboardItem(e)]).then(()=>{t&&(this._clipHash=In(t))}` | `navigator.clipboard.write([new ClipboardItem(e)]).then(()=>{this._htbPending=null,t&&(this._clipHash=In(t))}` |
| `write-fail` | `r=>{Ve("Error writing to client clipboard: "+r),` | `r=>{Ve("Error writing to client clipboard: "+r),this._htbPending={e:e,t:t},` |
| `text-ok` | `navigator.clipboard.writeText(t).then(()=>{this._clipHash=In(t)}` | `navigator.clipboard.writeText(t).then(()=>{this._htbPending=null,this._clipHash=In(t)}` |
| `check` | `checkLocalClipboard(){` | `_htbResolve(){const p=this._htbPending;if(!p\|\|this._htbBusy)return;this._htbBusy=!0,this._resendClipboardNextUserDrivenEvent=!1,navigator.clipboard.readText().then(s=>s,()=>null).then(s=>{if(this._htbPending!==p)return;this._htbPending=null;s!==null&&In(s)===this._htbHost?this._write_binary_clipboard(p.e,p.t):(this._resendClipboardNextUserDrivenEvent=!0,this.checkLocalClipboard())}).finally(()=>{this._htbBusy=!1})}checkLocalClipboard(){if(this._htbPending){this._htbResolve();return}` |
| `focus` | `_handleFocusChange(e){` | `_handleFocusChange(e){e.type=="focus"&&this._htbPending&&setTimeout(()=>this._htbResolve(),0);` |

`\|` in the table is markdown escaping: the JS contains a plain `|` (so `\|\|` is `||`).
`fake-grab-window.py` (Task 2) and nothing here depends on window managers: the fake window is
override-redirect, so it sits above the session's own windows without decorations.

`In(string)` is the same hash the page applies to `t` on a successful write, so "host unchanged" is `In(readText()) === _htbHost`. Anything else (changed host copy, read refused, non-ASCII mismatch) falls through to today's upload.

- [ ] **Step 1: Write `tests/kasmvnc-patch.sh`**: build a fixture from `--anchors` (each anchor once, separated by `;`), assert patch exits 0 and the file contains `_htbPending`, `_htbResolve`; run the patch a second time on the patched fixture → exit 1 mentioning `anchor reset: found 0 times`; a fixture with `reset` duplicated → exit 1 and the file is byte-identical to before.
- [ ] **Step 2: Run to verify it fails** — Run: `./tests/kasmvnc-patch.sh` — Expected: fails (script missing).
- [ ] **Step 3: Implement `kasmvnc-clipboard-patch.py`** with the table above (count every anchor before writing anything).
- [ ] **Step 4: Run** `./tests/kasmvnc-patch.sh` — Expected: `OK`.
- [ ] **Step 5: Ship it.** Dockerfile, after the KasmVNC install RUN: `COPY kasmvnc-clipboard-patch.py /tmp/` and `RUN set -- /usr/share/kasmvnc/www/assets/ui-*.js && [ $# -eq 1 ] && python3 /tmp/kasmvnc-clipboard-patch.py "$1" && rm /tmp/kasmvnc-clipboard-patch.py` (a second bundle or a failed anchor fails the build). `tests/image-check.sh`: fetch `index.html`, extract the `assets/ui-*.js` name, `curl` it and assert `_htbResolve` is served. Run build + `./tests/image-check.sh` → `OK`.
- [ ] **Step 6: Commit** `feat: patch the KasmVNC page to keep a refused clipboard write and deliver it on focus`

---

### Task 4: Docs and live verification

**Files:**
- Modify: `README.md` (browser-mode clipboard bullet: works in Full and Windowed; stay in the tab ~1 s, otherwise it lands when you return; components table gains the nudge and the page patch; test list gains `clipboard-nudge.sh`, `kasmvnc-patch.sh`)
- Modify: `TROUBLESHOOTING.md` (new section: "Browser mode: copies from the VDI arrive late or as a space" — the grab finding, how to check `pgrep -af horizon-clipboard-nudge`, `--verbose` recipe, the remaining ~0.8 s limit)
- Modify: `docs/superpowers/specs/2026-12-06-browser-clipboard-grab-nudge-design.md` (record the live results in a "Verification run" section)

- [ ] **Step 1: Update README and TROUBLESHOOTING** as above; every figure quoted must come from the spec.
- [ ] **Step 2: Live run with the user** (rebuilt image, `horizon-toolbox.sh browser`), recording timestamps/sizes only: Full and Windowed × Ctrl+C and right-click Copy, stay ~1 s → host has the text; leave immediately → return to the tab → host has the text and pasting in Windows still gives the VDI copy; copy on the host → return → paste in Windows gives the host text; Windowed with the pointer parked outside Horizon's window (the spec's known gap) → record the outcome; 5 minutes of normal use → user reports no oddities.
- [ ] **Step 3: Write the results into the spec's "Verification run" section**; if the known-gap case fails, note it there as a follow-up, do not fix it here.
- [ ] **Step 4: Commit** `docs: browser-mode clipboard — the grab nudge, the page patch, and the remaining limit`
