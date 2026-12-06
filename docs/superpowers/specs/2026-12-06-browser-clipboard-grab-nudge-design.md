# Browser mode: make VDI → host copies reliable (grab nudge + faster relay + page patch)

Date: 2026-12-06. Status: design, awaiting approval.

## Intent

In browser mode (KasmVNC on :1, page in a Chromium browser), copying text in the Windows VDI and
pasting it on the host works only sometimes, and in Horizon's **View → Full** almost never. When it
fails the host gets a single space or its old text, and Windows' own clipboard is often overwritten
too. The goal is that a copy made in the VDI reaches the host clipboard whenever the user stays in
the tab for a moment after copying, in both Full and Windowed, and that a failed delivery never
destroys the copy.

## What was measured (2026-12-06, live VDI, Brave on niri; full traces in the session ledger)

1. **Horizon fetches the guest clipboard only when it loses its keyboard grab.** Every handover of
   CLIPBOARD to `horizon-protocol` on :1 came 0.04–0.33 s after a real `FocusIn NotifyUngrab` on the
   VDI window (15/15 including the spike). Ctrl+C and right-click → Copy produce no X event and no
   Horizon log line while the grab is held (`CPClipboard_SetItem` in `horizon-protocol-*.log` is
   written only at the ungrab). Nothing in the container can observe a copy as it happens.
2. The grab is released when the :1 pointer leaves Horizon's window. Windowed leaves a thin
   uncovered strip that the mouse sometimes crosses on the way out; Full covers the display, so a
   copy waits until the next mode switch.
3. **A synthetic (XSendEvent) ungrab focus event is ignored.** A real pointer move onto a 1×1
   override-redirect window of ours and back (`XWarpPointer`, 50 ms) releases the grab and Horizon
   publishes within ~0.1 s; Horizon re-grabs on return. In ~3 min of normal use with an
   input-pause trigger (Full mode: typing, drag-select, Shift+arrows, Ctrl+A/Z, Alt+Tab, window
   drags) Horizon handed over 11/11 copies and the user saw nothing odd in Windows, including 4
   nudges that overlapped a key/button press.
4. After handover the text needs ~1.4 s to reach the browser: placeholder (1-byte space, 280–330 ms)
   + relay stability window (`--poll-ms 200 × (--settle-reads 4 − 1)`) and polling. Chromium refuses
   `navigator.clipboard.write` from an unfocused document ("Document is not focused"); KasmVNC 1.5.2
   tries once and never retries. 4/11 copies in the spike failed only on this.
5. **KasmVNC then overwrites the guest.** After any window focus/blur, the first mousedown on the
   canvas reads the host clipboard and sends it up if its hash differs from `_clipHash`; a failed
   write leaves `_clipHash = 0`, so it always differs. Seen 9 times: Windows' copy replaced by the
   host's space or old text.
6. Relay bug: `settle()` (`horizon-clipboard-relay:445-471`) never re-checks the owner. When Xvnc
   took CLIPBOARD mid-settle (a browser upload), the relay republished the host's text as Horizon's.
7. Host Wayland/Xorg/xwayland-satellite are not involved in browser mode (Brave is native Wayland;
   every write it attempted landed in ~10 ms).

## Goals

- **A.** Copies made in the VDI reach X on :1 shortly after the user's input pauses, in Full and
  Windowed, without the user doing anything.
- **C1.** Relay publishes within ~0.1 s of Horizon's real text replacing the placeholder; never
  publishes a value read from an owner other than Horizon.
- **C2.** The page never sends the host clipboard into the VDI just because a write failed, and a
  VDI copy that could not be written is written when the user returns to the tab, unless the user
  copied something on the host in the meantime.
- Ctrl+C (release) → host clipboard in ~0.8 s typical.

## Non-goals

- Client mode (Horizon on the host's display): different blocker (xwayland-satellite focus bug,
  TROUBLESHOOTING.md), and warping the host pointer under Wayland is not available. Unchanged.
- Writing to the host clipboard while the tab is unfocused: forbidden by the browser. A copy left
  behind in under ~0.8 s still lands only on return to the tab.
- Rich (non-text) clipboard content: the relay keeps leaving it alone.
- Filing upstream reports (Omnissa: publish-on-ungrab; KasmVNC: no retry + upload after failed
  write). Worth doing later; not part of this change.

## Anti-goals (failure even if it "works")

- Reading or logging which keys are pressed, or any clipboard content. The nudge helper may only
  know "some key or button is down: yes/no". Logs carry timestamps and byte counts only.
- Visible or functional disturbance in Windows: cursor jumps, lost/doubled/stuck keys or clicks,
  broken drags or selections.
- A copy in Windows destroyed by something the user did not do.
- Patching KasmVNC in a way that silently disappears on a KasmVNC upgrade.

## Approaches considered

- **A — nudge Horizon's grab from inside the container (chosen, with C).** Only component that makes
  Full mode work at all, transparent to the user; costs a new small process that moves the :1
  pointer for 50 ms after input pauses.
- **B — keep an uncovered strip around Horizon's window.** No new code, but relies on the mouse
  path (fast exits and keyboard exits miss it), doesn't help Full, keeps the 1.4 s delay. Rejected.
- **C alone.** Fixes the clobber and latency but not the fact that Horizon doesn't hand over the
  copy; Full mode stays broken. Rejected as the only change.
- Trigger options for A: on a copy-specific X event (refuted: none exists, finding 1); a synthetic
  focus event (refuted, finding 3); fixed 1 s timer (works, more grab churn, ~0.5 s extra latency);
  **after input pauses (chosen by the user)**.

## Design

### A. `horizon-clipboard-nudge` (new, python3 + libX11 via ctypes, like the relay)

- Started by `horizon-session` next to the relay, on :1; dies with the session.
- Polls every ~30 ms: `XQueryKeymap` (any non-zero byte) or `XQueryPointer` button mask
  (Button1–5). Reduces both to one boolean immediately; never stores or logs which key.
- After activity, once input has been idle for `--idle-ms` (default 300), performs one nudge:
  map a pre-created 1×1 InputOnly override-redirect window at (0,0), raise, warp the pointer onto
  it, hold `--hold-ms` (default 50), warp back to the saved position, unmap.
- One nudge per idle transition (no repeats while idle). Only when the pointer is inside a
  `Horizon-client` window (otherwise there is no grab to release) — builder's call how to test it.
- `--verbose` logs nudge timestamps and whether input arrived during the hold; nothing else.
- Survives X errors like the relay does; exits when the display goes away.

### C1. Relay settle rule (`horizon-clipboard-relay`)

- During settle, re-read the owner on every poll; if it is no longer the window that started the
  round, abandon the round (no publish, log it). Fixes finding 6.
- Detect a new owner sooner: default `--poll-ms` drops from 200 to 50 (one XGetSelectionOwner per
  poll; negligible), so the round usually starts while the placeholder is still being served.
- Faster rule: poll at ~50 ms during a round. Publish as soon as the value has **changed from the
  first value read in this round** and then read the same twice running. If it never changes,
  publish once it has been stable for the existing window (~600 ms), so owners without a
  placeholder and a genuine one-space copy still go through, only slower. `--settle-cap-ms` still
  bounds the round. The rule stays farm-agnostic: no placeholder length or byte value is hard-coded.
- Keep existing behaviour otherwise (owner-name match, text-only guard, no-churn, INCR, logging
  rules, `last_published` invalidation).

### C2. KasmVNC page patch (`/usr/share/kasmvnc/www/assets/ui-*.js`, KasmVNC 1.5.2)

Behaviour:
- Track `hostHash`: hash of what the page last knew to be on the host clipboard (set on a
  successful down-write and on an up-send).
- When a down-write fails, keep the value as `pending` (items + text) instead of dropping it.
- On the tab regaining focus (window `focus` event, not only the next canvas mousedown, so a
  keyboard-only return works): if `pending`, read the host clipboard. If its hash equals
  `hostHash` (user did not copy on the host meanwhile) write `pending` to the host and **do not**
  send anything up. Otherwise drop `pending` and send the host value up as today.
- While `pending` exists, the existing mousedown upload path must not send the host value up
  before the check above has run.
- A newer server clipboard replaces `pending`.

Mechanism: an image-build step applies the patch by exact string match against the minified
bundle and **fails the build** if any anchor is not found or is found more than once; patched
markers are asserted in `tests/image-check.sh`. Anchors today: `_write_binary_clipboard(e,t){…}`,
`checkLocalClipboard(){…}`, `_handleFocusChange(e){…}`, and `this._clipHash=0` in
`_handleBinaryClipboard`. Exact edit technique (sed, a small patch script, or injected JS) is the
builder's call, as long as the fail-loud property holds.

## Constraints

- Image: Oracle Linux 9, python3.9 (needs `from __future__ import annotations`), libX11 present,
  no new packages. KasmVNC 1.5.2 (`kasmvncserver-1.5.2-1.el9`).
- Never enable `-DLP_Log=verbose`.
- Public repo: no hostnames, user names or clipboard contents in docs, tests or logs.

## Verification

- Automated, no VDI (`tests/clipboard-relay.sh` style, against :1 in the built image):
  - C1: fake Horizon owner with a 300 ms placeholder → relay owns CLIPBOARD within ~0.45 s of the
    real value appearing (today ~1 s). Another client claiming CLIPBOARD mid-round → relay does not
    publish its value. Existing suite still passes.
  - A: a fake owner window that grabs the keyboard and counts real `NotifyUngrab` events; inject a
    key with `xdotool` → exactly one nudge after idle, pointer restored to the same position, no
    nudge while a key is held.
  - C2: `image-check.sh` asserts the patch markers are present in the served bundle.
- Live (user, VDI): Full and Windowed, Ctrl+C and right-click Copy, stay ~1 s then paste on host →
  real text; leave immediately → space/old text on host, return to the tab → real text on host and
  Windows' clipboard unchanged; copy on host, return → host text pasted in Windows; 5 min normal use
  with no oddities in Windows.

## Verification run (2026-12-06, live Windows VDI, Brave on niri, image built from this branch)

- Every VDI copy in Full and Windowed reached X and was republished by the relay 0.42-0.45 s after
  Horizon's claim (relay `settled ... in 316-371 ms`); the host had the real text ~0.55 s after the
  claim. Sizes from 5 bytes to 63701 bytes (INCR) all arrived.
- C2: a copy whose write was refused (tab left immediately) landed on the host when the user came
  back to the tab, and nothing was uploaded into the VDI. Host -> VDI worked every time (5/5).
- Nudge: 141 nudges over the session, 7 overlapping a key or button press; the user saw nothing odd
  in Windows.
- Found and fixed during the run: Horizon re-claims CLIPBOARD with the value the relay already
  published (after a grab release, no new copy); the relay declined to re-claim and the host was left
  with the forwarded placeholder (a space). The relay now forgets its published value whenever it
  loses ownership; a test reproduces the case. After the fix the same situation occurred live once
  (500 bytes re-claimed) and the host got the text.
- Not exercised: the known gap below (no `skipped pointer-not-over-class` was logged all session).

## Known gap (measured live, not designed around)

Windowed with the pointer parked outside Horizon's window: Horizon holds no grab then, so a nudge is
moot and it is unknown when Horizon fetches a copy typed with the keyboard. The live verification
includes this case; if it fails, it gets its own follow-up.

## Calls made while writing (not discussed)

- The nudge is a separate process, not folded into the relay: the relay's settle round blocks for
  up to `--settle-cap-ms`, which would delay nudges.
- Relay idle poll 200 → 50 ms (above).
- C2 retries on the window `focus` event rather than only on the next canvas click, so returning
  with Alt+Tab/keyboard also delivers.

## Left to the builder

Process supervision details, exact patch technique (fail-loud required), hash function reuse in the
page (the bundle's `In()`), tests' fake-grab harness shape, doc updates (README limitation bullet,
TROUBLESHOOTING section rewritten around the grab finding, Dockerfile comment).
