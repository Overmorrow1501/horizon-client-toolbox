# Fixing the VDI → host clipboard in browser mode

Date: 2026-12-03
Status: proposed, awaiting approval

## Intent and why

In browser mode, copying inside the remote desktop does not give you the text on
your host. It looks like the clipboard is broken or empty. It is not: a single
space character (`" "`) is delivered instead of the text. The goal is that
copying in the VDI puts the real text on the host clipboard, in browser mode, on
this image.

This matters because browser mode is the mode that works on any host display
stack, and a one-way clipboard makes it painful for ordinary work.

## What is actually wrong (measured, not inferred)

A race between the Horizon client and KasmVNC over the X11 `CLIPBOARD`
selection on the container's display `:1`.

1. You copy in the VDI. Blast delivers the clipboard notification to
   `horizon-protocol`.
2. `horizon-protocol` immediately claims the X `CLIPBOARD` selection — **before
   it has the text**. For roughly 300 ms it answers selection conversion
   requests with one byte, a space.
3. Xvnc (KasmVNC 1.5.2) does exactly what X11 says to do: on the ownership
   change it probes the new owner. It does so within about **1 ms**, reads the
   placeholder, and forwards one byte to the browser.
4. `horizon-protocol` then fills in the real text **in place**. No second
   `SelectionSetOwner` event is generated, so Xvnc is never told to re-read, and
   never does.

Measured on the live session:

```
11:26:41.248  Xvnc: Sending text part of binary clipboard to clients (1 bytes)
11:26:41.248  Xvnc: DLP: sent 1 (1 requested) clipboard bytes, id 11: ' '
11:26:41.252  selection reads as len=1  [ ]           <- placeholder
11:26:41.552  selection reads as len=8  [BANANA99]    <- real text, 304 ms later
```

The successful trace for an ordinary X client, for comparison:

```
Selection owner change for CLIPBOARD
Got clipboard notification, probing for formats
Requesting TARGETS for CLIPBOARD selection       -> ok
Compatible format found, notifying clients
Requesting UTF8_STRING for CLIPBOARD selection   -> ok
Sending text part of binary clipboard to clients (13 bytes)   <- "BASELINEXCLIP"
```

### Legs verified working, so they stay out of scope

| Leg | Evidence |
|---|---|
| host → browser → Xvnc → `:1` | 439-byte host text readable on `:1` |
| `:1` → horizon-client → VDI | `CPClipboard_SetItem size:440` = 439 bytes + NUL |
| VDI → horizon-protocol → `:1` | selection owner `0xa00002` = `horizon-protocol`, correct text after ~300 ms |
| `:1` → Xvnc → browser → host clipboard | `FOCUSTEST1715429023` arrived in the host clipboard |

### Ruled out, so they stay out of scope

- VDI clipboard policy — the agent reports `ClipboardPolicy_Bidirectional`.
- KasmVNC limits — `SendCutText=1`, `AcceptCutText=1`, `DLP_ClipSendMax=0`,
  `DLP_ClipAcceptMax=0`, `DLP_ClipDelay=0`.
- Compression hiding the payload — the clipboard goes out as uncompressed
  `text/plain` plus payload.
- Conversion failure — `horizon-protocol` answers `TARGETS`, `UTF8_STRING`,
  `STRING`, `TEXT`, `COMPOUND_TEXT` correctly, and refuses mime targets cleanly
  without hanging.
- In-place update without an ownership change — refuted: `horizon-protocol`
  genuinely re-took ownership from `xclip` and was still not forwarded.
- Ctrl+C not reaching the VDI — refuted: the text does arrive on `:1`.
- The browser — Brave receives and writes the clipboard correctly. It does
  require the tab to be focused, which is normal Chromium behaviour for
  `navigator.clipboard.write()`, not a bug.

## Goals

- Copying text in the VDI puts that text on the host clipboard, in browser mode
  and in client mode.
- The existing host → VDI direction keeps working unchanged.
- **Non-text clipboard content passes through untouched.** The relay must read
  the owner's `TARGETS` and act only when the content is plain text, leaving
  anything it does not fully understand alone. Without this, claiming the
  selection would downgrade a rich clipboard to plain text — which would matter
  for content originating in the browser (KasmVNC's `DLP_ClipTypes` default
  handles `text/html` and `image/png`) and the moment Horizon gains image
  support.
- A regression test that reproduces the race without needing a VDI, a VPN or a
  smart card.

## Non-goals

- Patching or rebuilding KasmVNC from source. The image deliberately installs
  the prebuilt EL9 RPM; building it here would be a large, permanent maintenance
  cost. We report the bug upstream instead.
- **Images and file lists on the clipboard — because this client does not offer
  them, not as a scope choice.** Probed directly: `horizon-protocol` advertises
  only `TIMESTAMP, TARGETS, MULTIPLE, TEXT, STRING, UTF8_STRING, COMPOUND_TEXT`,
  and explicitly refuses `text/plain`, `text/html` and `image/png`
  ("cannot convert"). The 2609 release notes confirm clipboard image support is
  for Windows/Mac clients pasting *into* a Linux VDI, not for the Linux client.
  The `GetFileListBufFromClipboard: No file list found` log lines are the client
  inspecting the *host* clipboard for files to send inward, the opposite
  direction. So there is nothing to carry outward; this is the full extent of
  what is available, not a limitation being accepted. The user also confirmed
  text only.
- `PRIMARY`/middle-click paste. The user chose to leave it alone, so
  `SendPrimary` stays at 0 and the relay does not touch `PRIMARY`.

## Anti-goals — things that would make this a failure even if the clipboard works

- Shipping `-DLP_Log=verbose`, or any logging of clipboard contents or
  keystrokes. During diagnosis this flag wrote the user's username, password and
  full keystroke sequence into the container journal. It must not reach the
  image.
- Breaking the host → VDI direction, or introducing a loop where text bounces
  between host and VDI.
- Adding a privileged or network-exposed component.

## Constraints

- Stock `kasmvncserver` EL9 RPM, as pinned by `ENV KASMVNC_URL`.
- Rootful podman, `--rm`, systemd inside. Anything added must survive container
  recreation, so it belongs in the image, not in a running container.
- Browser mode runs as the invoking user via `horizon-browser@<user>.service`;
  the Horizon client and the display both run as that user.
- The CodeReady Builder dependency already adds ~330 MB. Keep additions small.
- No new listening ports; the nftables rule on 6901 stays as it is.

## Approaches considered

**1. Clipboard relay in the container — chosen for phase 2.**
A small daemon on `:1` watches the `CLIPBOARD` selection. When
`horizon-protocol` owns it, the relay waits for the content to settle, then
claims the selection itself and republishes the real text. Xvnc sees a fresh
ownership change from an ordinary X client — which we proved it forwards
correctly — and sends the right bytes.
Trades off: adds a component and a polling loop, and needs loop-avoidance.
Does not fix the underlying KasmVNC behaviour. But it is additive, keeps the
prebuilt RPM, and is small. This is also the established remedy in this problem
family; see TigerVNC #1207 and the xrdp/KasmVNC clipboard bridge in
welles/nixos-config#255, which uses the same re-read-with-timeout shape.

**2. Patch KasmVNC to re-probe.** Fixes the real cause — have Xvnc re-read
shortly after announcing, or on content change. Rejected as the delivery
mechanism because it requires building KasmVNC from source, against the
Dockerfile's deliberate choice to use the RPM. Still worth filing upstream.

**3. Report upstream and ship nothing.** Honest and free, but leaves the
clipboard broken indefinitely.

**4. Upgrade the Horizon client — considered and dropped at the user's
direction.** The image pins client 2512.1 (8.17.1, build 22261155021); the
current release is 2609 (22 Oct 2026). Their clipboard work is *not* this bug:
2609 adds clipboard **images** for Windows/Mac clients into Linux VDI, and
client-side clipboard **policy** controls; policy was never our problem. Nothing
in 2603/2606/2609 mentions the Linux client's X11 selection handling. It was
briefly proposed as a cheap one-build experiment on the chance of an unlisted
fix, and the user dropped it. Not pursued. An upgrade may still be worth doing
later on unrelated merits — 2609 claims CapsLock/NumLock/ScrollLock now sync
reliably on Linux, the area the `XSetModifierMapping` shim works around.

## Plan of record

Build the relay (approach 1) against the currently pinned client, plus the
regression test. File the underlying behaviour upstream with KasmVNC.

### Relay design

- **Language and tool:** Python with `ctypes` against `libX11`. The image already
  ships `python3` and `libX11.so.6` — both verified present in the running
  container — so this adds **no packages**, where a shell implementation would
  need a new `xclip` dependency. Working ctypes code for both halves (owning a
  selection and reading one, including `TARGETS` enumeration) already exists
  from the diagnosis and can be cleaned up rather than written from scratch.
  Polling is still the mechanism: there is no X event when Horizon fills in the
  data, so event-driven ownership tracking alone cannot see the change. My call,
  not the user's; it supersedes an earlier note in this document that proposed
  shell plus `xclip`.
- **Trigger:** poll the `CLIPBOARD` selection a few times a second.
- **Text-only guard:** read `TARGETS` first and act only when the content is
  plain text. If the owner advertises formats the relay does not handle, do
  nothing and leave that selection alone (see Goals).
- **Settle rule:** when the owner is `horizon-protocol` and the content differs
  from what we last relayed, re-read until the value is stable across two
  consecutive reads, with a hard timeout of about 2 s so a hung owner cannot
  wedge the relay.
- **Republish:** claim `CLIPBOARD` with the settled text, making the relay an
  ordinary X client owner, which Xvnc forwards.
- **Loop-avoidance:** remember the last value relayed and the last value that
  arrived from the browser, and never republish either. Note a benign
  consequence: when the relay takes ownership, Horizon reads it and echoes the
  same text back to the VDI. Same content, so it settles immediately; acceptable.
- **Safety of taking ownership:** verified during diagnosis that
  `horizon-protocol` re-acquires the selection cleanly after another client
  steals it, so stealing it does not break the host → VDI direction.
- **Lifecycle, browser mode:** started from `horizon-session` alongside openbox,
  so it lives and dies with the display and the session, as the session user.
- **Lifecycle, client mode:** `horizon-toolbox.sh client` execs the client
  directly, so there is no session script to hook. The relay has to be started
  alongside it, against the host `$DISPLAY`. Same file, same image; only the
  launch point differs.
- **Logging:** never log clipboard contents. Counts and sizes only, if anything.

### Regression test

A reproducer that needs no VDI: a helper that claims `CLIPBOARD` and imitates
Horizon — answering conversions with `" "` for ~300 ms, then with the real text,
updating in place without re-asserting ownership. Then assert the real text
reaches a VNC client. This fails against today's image and passes with the relay,
and it is the artifact that proves the fix rather than asserting it.

Fits alongside the existing `tests/image-check.sh` and `tests/browser-smoke.sh`.

## Client mode — measured, and it changes the scope

The user confirmed client mode fails. I predicted it would work, on the grounds
that an ordinary app reads the selection at paste time rather than at the
ownership change. **That prediction was wrong**, and the measurement says why.

Host: NixOS, niri (Wayland), X `:0` provided by `xwayland-satellite`, plus
`wl-paste --type text --watch cliphist store`.

**The same race is present, with the same timing.** Copying `PAPERINO` in the
VDI in client mode, polling `CLIPBOARD` on `:0`:

```
13:04:22.790 len=24  owner=0x200002   name=None               [SENTINEL_BEFORE_VDI_COPY]
13:04:32.311 len=1   owner=0x1400002  name='horizon-protocol' [ ]
13:04:32.607 len=8   owner=0x1400002  name='horizon-protocol' [PAPERINO]
```

296 ms, against 304 ms in browser mode. One root cause, two modes. The eager
reader here is `xwayland-satellite` rather than Xvnc.

**The Wayland bridge also reads inside the placeholder window.** Measured with a
test owner that mimics Horizon's `TARGETS` list but serves real text
immediately:

```
+  0.3 ms  requestor=0x200002  target=TARGETS      -> TARGETS list
+  5.5 ms  requestor=0x200003  target=TEXT         -> real text
+ 10.8 ms  requestor=0x200003  target=UTF8_STRING  -> real text
+ 57 ms onward: re-requests TEXT every ~110 ms, indefinitely
```

The data fetch lands at ~5 ms — far inside the ~300 ms window.

**A hard design constraint found by accident: the owner's window must be
mapped.** With an unmapped owner window, the bridge probes `TARGETS` and then
never requests the data, and the host clipboard does not change at all. With a
mapped and focused window, the text reaches the host clipboard. An earlier
conclusion that "X → Wayland is broken on this host" was wrong; the unmapped
window was the confound. Any relay that must serve client mode has to own the
selection from a window the bridge will accept, which rules out the simplest
`xclip`-style unmapped owner for that mode.

### Resolved: client mode latches on the placeholder

A 25 ms trace of owner window, `map_state`, `override_redirect`, X content and
Wayland clipboard together, across copies the user reported as working
(`AAA2`, `AAA5`) and not working (`AAA10`):

```
14:36:39.985 owner=horizon-protocol map=Unmapped or=1 x=[ ]      wl=[ ]
14:36:40.264 owner=horizon-protocol map=Unmapped or=1 x=[AAA2]   wl=[AAA2]    <- worked, +279 ms
14:36:47.068 owner=horizon-protocol map=Unmapped or=1 x=[ ]      wl=[ ]
14:36:47.353 owner=horizon-protocol map=Unmapped or=1 x=[AAA5]   wl=[AAA5]    <- worked, +285 ms
14:36:52.804 owner=horizon-protocol map=Unmapped or=1 x=[AAA5]   wl=[]        <- Wayland emptied
14:36:52.836 owner=horizon-protocol map=Unmapped or=1 x=[ ]      wl=[ ]
14:36:53.118 owner=horizon-protocol map=Unmapped or=1 x=[AAA10]  wl=[ ]       <- failed
14:37:00.703 owner=horizon-protocol map=Unmapped or=1 x=[AAA10]  wl=[ ]       <- still latched
14:37:28.609 owner=horizon-protocol map=Unmapped or=1 x=[BBBB1X] wl=[ ]       <- later copies poisoned
```

On success the bridge publishes `" "` and then re-reads about 280 ms later and
publishes the real text. On failure that re-read does not happen, the Wayland
clipboard **latches at `" "`**, and every later copy fails too even though the X
selection holds the correct text throughout. That latch is why the user
experiences client mode as simply broken: one miss poisons the session.

`wl-copy` on the host sets the clipboard normally while latched, so the Wayland
selection itself is not wedged — only the bridge's view of the X owner is.

**A host-side copy does not clear the latch.** With the host clipboard set to
`UNSTICK_PROBE` by `wl-copy`, three further VDI copies were all ignored, while
the X selection tracked them correctly throughout (the VDI-side values were throwaway
keyboard input and are shown as `VDICOPY1`/`VDICOPY2`, since this repo is public and the
timings are the whole point of the trace):

```
14:39:36.687 x=[ ]           wl=[UNSTICK_PROBE]
14:39:36.973 x=[VDICOPY1]    wl=[UNSTICK_PROBE]   <- +286 ms
14:39:55.382 x=[VDICOPY1]    wl=[UNSTICK_PROBE]   <- +312 ms
14:40:08.380 x=[VDICOPY2]    wl=[UNSTICK_PROBE]   <- +280 ms
```

The two sides stay desynchronised: X holds the VDI text, Wayland holds the
host text, and the bridge reconciles neither. Placeholder duration across all
measurements is consistently ~280–310 ms.

The only clearing event observed is **restarting the Horizon session**: a new
`horizon-protocol` means a new owner window, and the bridge re-syncs. That is
the current workaround for a user, and it is expensive. It also means the
intermittency compounds — a session is one missed copy away from a dead
clipboard until reconnect.

### The bridge's behaviour drifts within a session

Two further findings, both relevant to how client mode must be verified.

**What drives the bridge's re-read is unknown.** The ~110 ms re-polling is what
rescues the race when client mode works, so it matters. The hypothesis that
`wl-paste --type text --watch cliphist store` drives it was tested and is
**wrong**: with the watcher running a test owner served 3 conversion requests
(`TARGETS`, `TEXT`, `UTF8_STRING`); with it killed, 2. The watcher accounts for
exactly one extra read, not for sustained polling. Treat the trigger as
unidentified.

**The host's X → Wayland path degrades over a session.** The identical test
(mapped owner, unfocused, 300 ms placeholder) succeeded at 14:25 and 14:29 with
sustained 110 ms re-polling, and then failed six consecutive times at 15:0x —
same script, same flags, same display. The failure signature also changed: the
Wayland clipboard goes **empty** when an X client claims the selection, instead
of receiving `" "` and then the real text. This is plausibly the same latch seen
in client mode, provoked on the host side by an hour of repeatedly claiming and
dropping the X selection.

Consequences:

- That six-run comparison can distinguish request counts but carries no
  information about success or failure, because its control condition no longer
  reproduces its own earlier result. It is recorded here as a negative result
  about `cliphist` only.
- **Client-mode verification must run on a fresh session.** A drifted bridge
  fails regardless of whether the relay works, so testing against one proves
  nothing. Restarting `xwayland-satellite` or the compositor session is the
  suspected reset; this was not tested.
- Wayland-only copy and paste is unaffected throughout, so a degraded bridge is
  invisible in normal desktop use and only shows up for X clients.

### Corrections to earlier conclusions in this document

Recorded because they were stated with more confidence than the evidence
supported, and because they shaped the design for a while:

- **"Client mode cannot work because the owner window must be mapped" is
  wrong.** The trace shows Horizon's real owner window is
  `map_state=Unmapped, override_redirect=1`, and propagation still succeeds
  much of the time. The synthetic owner tests that produced the mapping rule
  (unmapped: no fetch; mapped: fetch; override-redirect+mapped: no fetch) did
  not faithfully reproduce the real client, so no mapping requirement should be
  assumed for the relay. Whether the relay's window needs to be mapped is an
  empirical question to settle once the relay exists, not a constraint to design
  around up front.
- **"Client mode fails deterministically" is wrong.** It is intermittent per
  copy, then latched for the rest of the session.
- An earlier claim that "X to Wayland propagation is broken on this host" was
  also wrong; it came from a test whose owner window was unmapped.

Horizon's copy left the host clipboard **completely unchanged** — not even the
space arrived. By the model above it should have published `" "` at ~5 ms, and
the bridge's ~110 ms re-polling should then have picked up the real text at
+296 ms. Neither happened. Horizon has a mapped, focused window, so the mapping
constraint does not explain it.

### Consequence for scope

One root cause, two consequences, and the same fix addresses both:

| Reader | Re-reads after the race? | Failure |
|---|---|---|
| Xvnc (KasmVNC) | no, reads once at +1 ms | always delivers `" "` |
| `xwayland-satellite` | usually, at ~280 ms | intermittent, then latches at `" "` |

The relay removes the placeholder from ever being observable: it waits for the
content to settle and then claims the selection itself. That gives Xvnc a fresh
ownership change carrying the real text (proven to work in browser mode), and
gives the Wayland bridge a fresh ownership change too, which is exactly the
trigger its re-read otherwise supplies only unreliably.

Client mode still needs its own verification run, because the relay's effect on
the bridge is predicted rather than measured.

### Client-mode verification run — 2026-12-04 (measured, supersedes the drift theory)

Plan Task 5 Step 6. Host: NixOS, niri 26.04, `xwayland-satellite` 0.8.3 on `:0`,
live VDI session in client mode. The relay ran on the host against `:0` under a
nix-provided python3; X-wise that is identical to the container (same socket,
same display), and it avoided disturbing a live session.

**Both open questions are answered, both as "yes".**

1. **Does a fresh ownership change clear an already-latched Wayland clipboard?**
   Yes. The Wayland clipboard held one stale value for ~5 minutes across many X
   selection changes, and a fresh claim replaced it the moment X focus was held.
   No latch resists a fresh claim. What this document called a latch is the focus
   gate described below.
2. **Does the relay's unmapped window propagate through `xwayland-satellite`?**
   Yes. The relay's own unmapped 1x1 window reached `wl-paste` end to end:
   fake `horizon-protocol` published, the relay settled and claimed, and
   `wl-paste` returned the relay's value. The mapped-window fallback is not
   needed and should be dropped.

**The real blocker, and it is two facts in combination.**

- **Horizon publishes the guest clipboard to X when its window loses focus**, not
  at Ctrl+C. Six publish events across four runs, every one within 150 ms of
  focus leaving the VDI window, and zero publishes during ~4 minutes of
  cumulative focused time (longest quiet focused stretch: 97 s).
- **`xwayland-satellite` can only set the Wayland selection while an X11 window
  holds X input focus.** With `xfocus=none` a correct X owner is ignored, mapped
  or unmapped; with X focus held it propagates immediately.

So focus-out to a **Wayland** window publishes with `xfocus=none`, the satellite
drops it, and the host clipboard never updates — that is the reported symptom.
Focus-out to another **X11** window publishes with X focus held and the clipboard
arrives. Same copy, same relay, same farm; only the focus destination differed:

```
10:48:17 -> 10:48:38  VDI focused, 21 s, nothing published (X still 'BBB222')
10:48:38.405  focus moved to the Horizon client window   xfocus=0xa00007  (X11)
10:48:38.762  horizon-protocol  len=1  ' '        WL=' '
10:48:39.086  horizon-protocol  len=6  'CCC333'   WL='CCC333'    (+324 ms)
10:48:40.225  relay republishes len=6  'CCC333'   WL='CCC333'
```

**The satellite's Wayland offer is lazy.** In the trace above `wl-paste` returned
`" "` and then the real text while `horizon-protocol` still owned the selection,
before the relay republished — so the offer resolves its data from X at paste
time rather than snapshotting at the ownership change. This is the real
explanation for "usually, at ~280 ms" and for the erratic results: the
placeholder only bites a Wayland paste that happens inside the ~320 ms window.

**Correction: "The bridge's behaviour drifts within a session" is not
supported.** Every apparent degradation in this run was reproduced and explained
by X input focus alone. Tests that failed with a native Wayland window focused
passed immediately with X focus held, in both directions, with no session restart
and no satellite restart. The 14:25/14:29-pass-then-15:0x-fail pattern is
consistent with focus differing between runs. Consequently the plan's
fresh-desktop-session requirement is unnecessary; what a client-mode test must
control is **X input focus**, which the plan's procedure never mentioned.

**Relay status in client mode: correct, but necessary rather than sufficient.**
On this host the relay is not what rescues the clipboard, because lazy proxying
already defeats the placeholder for a human-speed paste. The relay stays
essential for browser mode, where Xvnc snapshots eagerly at +1 ms.

Measurements on this farm: placeholder 320, 321, 321, 322, 324, 324 ms — above
the 279-312 ms band recorded earlier, which is why no 300 ms sleep may be
hard-coded. Relay settle 811-813 ms over 5 reads, well inside the 2000 ms cap.

Verified live in passing: the relay never logged contents (none of 9 distinct
clipboard values appears in 2452 log lines across 7 publishes); it left a
`some-other-client` owner alone and readable; and it logged `another owner took
CLIPBOARD; the last published value is no longer there` when the host clipboard
took the selection, then relayed the next VDI copy again.

Baseline, as the plan requires at both ends: the opening baseline appeared to
fail, but that was this same focus artifact (the terminal was focused) and it
passed once X focus was held; the closing baseline passed. **The run is valid.**

**The blocker is a known upstream bug, already fixed, not yet released.** Found by
searching after the measurement, not before.
[xwayland-satellite PR #431](https://github.com/Supreeeme/xwayland-satellite/pull/431)
replaces the `wl_data_device` selection bridge with `ext-data-control-v1`, merged
2026-11-21; release 0.8.3 is from 2026-09-24 and predates it, which is why this
host reproduces the gate. Upstream's stated root cause matches the measurement
exactly: `wl_data_device.set_selection` needs a recent input-event serial,
satellite's only serial comes from keyboard events on X11 surfaces, and without
one the compositor silently skips registering the source. The PR's headline case
is an X11 client setting the clipboard before any X11 window has *ever* held
focus (`last_kb_serial == None`); the case here is the variant where focus was
held earlier and then lost, which the same change covers by preferring
data-control unconditionally. So the fix is to upgrade satellite past 0.8.3 —
nothing in this image changes, and writing a `wl-copy` push from the relay would
duplicate work already merged upstream.

By contrast, **Horizon's publish-on-focus-out behaviour is not documented
anywhere found.** Omnissa documents only `Clipboard.Direction` (0-3, direction
only) in `/etc/omnissa/config`; no focus-related clipboard setting appears in the
Linux client docs or release notes. Treat that half as this project's own
finding. No existing upstream issue was found for the KasmVNC eager-read bug
either, so the Task 7 report is still worth filing. Unrelated host-config note: this host's
`~/.config/niri/config.kdl` spawns a second `xwayland-satellite` that takes `:1`
with no clients while niri starts its own on `:0`; not implicated in any finding
above, but it should be removed.

## Risks

- **The relay steals the selection from Horizon.** Verified safe during
  diagnosis (`horizon-protocol` re-acquired it cleanly after `xclip` took it),
  but it is the one behaviour that could regress the working host → VDI
  direction, so the test must cover both directions.
- **A genuine single-space copy is indistinguishable from the placeholder at
  the moment it appears.** The settle rule handles it correctly rather than
  special-casing it: a real `" "` stays stable across re-reads and gets
  published; the placeholder changes and the later value wins. No space-specific
  logic should be added.
- **The 300 ms figure is one measurement on one farm.** The settle rule must not
  hard-code a 300 ms sleep; it must wait for stability with a generous cap, so a
  slower farm or a larger payload still works.
- **Polling costs.** A few reads a second via `xclip` is cheap but not free, and
  each read talks to whatever owns the selection. The timeout exists so a hung
  owner degrades the relay rather than wedging it.

## Left to the builder

- Exact poll interval, settle count and timeout values.
- Script layout and where the relay file lives in the image.
- Whether the relay also mirrors `PRIMARY` (note `SendPrimary=0` in the current
  Xvnc invocation, so `PRIMARY` is not sent to clients today — the default
  should be to leave that alone).
- Form of the test helper.

Written as my call, not the user's: the relay is farm-agnostic — it keys off the
selection owner being `horizon-protocol`, never off a broker hostname — because
whether this image must serve farms beyond the one it was developed against
was asked and not answered, and farm-agnostic is the safer default.
