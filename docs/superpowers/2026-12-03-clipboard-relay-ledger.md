# SDD ledger — plan: docs/superpowers/plans/2026-12-03-clipboard-relay.md

Spec: docs/superpowers/specs/2026-12-03-kasmvnc-clipboard-design.md (read at setup)
Worktree: .claude/worktrees/clipboard-relay on branch worktree-clipboard-relay (user consented)

## Pre-flight (shared interfaces between tasks)

- Task 1 (relay) -> Task 4 (install in image): Task 1 Step 1's test starts the image
  in browser mode and asserts `name=horizon-clipboard-relay`, but nothing installs or
  starts the relay in the image until Task 4. The test as written can never pass at
  Task 1 time.
  Ruling: tests/clipboard-relay.sh `podman cp`s the repo's horizon-clipboard-relay into
  the container and starts it on :1 itself, killing any already-running relay first —
  why: keeps Task 1's test self-contained and, after Task 4, keeps it testing the repo's
  copy rather than whatever is baked into the image; also avoids two relays contending
  for CLIPBOARD on :1 — cost if wrong: the test no longer proves the image's own relay
  starts, which is exactly what Task 4 Step 1's image-check.sh assertion covers instead.
- Task 1 Interfaces -> Task 1 Step 6 (INCR test): 300 kB passed via `--text` exceeds
  Linux MAX_ARG_STRLEN (128 KiB per argv entry), so the documented `--text` route cannot
  carry the INCR payload.
  Ruling: `--text-file` is mandatory rather than the conditional fallback Step 6 calls it
  — why: argv cannot hold 300 kB, and the plan already sanctions --text-file for this
  case — cost if wrong: none; --text remains for the small cases.
- Task 1 (tests/selinfo.py) -> Task 3 Step 2b: Step 2b needs `--selection PRIMARY`, which
  Task 1's Interfaces omit. Additive, no conflict — added in Task 3 as the plan says.
- Task 1 (relay TARGETS read) -> Task 2 (text-only guard): Task 2 reuses Task 1's TARGETS
  machinery. Consistent.
- Task 4 (/usr/local/bin/horizon-clipboard-relay) -> Task 5 (client() starts it).
  Consistent.

## Task 1

Task 1: Ruling: image ships Python 3.9.25 (verified: `rpm -q python3` -> python3-3.9.25-16.0.1.el9_9), so the plan's `str | None` / `list[str]` signatures cannot be evaluated at runtime (PEP 604 needs 3.10+) — every file carries `from __future__ import annotations` so the documented signatures stay verbatim — cost if wrong: none, the directive is a no-op on newer Pythons.
Task 1: Ruling: libX11 confirmed in the image (`ldconfig -p` -> /lib64/libX11.so.6, loads via ctypes) and python3 present, so the no-new-packages constraint holds.
Task 1: Ruling: Tasks 1-3 run against the CI image of main (docker.io/overmorrow1501/horizon-client-toolbox, same Dockerfile as HEAD) retagged localhost/horizon-client-toolbox, instead of a 2 GB local rebuild — why: those tests inject the relay with `podman cp`, so image contents other than python3/libX11 are irrelevant; Task 4 changes the Dockerfile and does the real build — cost if wrong: if the CI image drifted from main's Dockerfile, Tasks 1-3 tested against a slightly different base; Task 4's build re-runs the whole suite against the freshly built image.
Task 1: Ruling: the plan's Step 2 expects the RED run to print `text=` showing the placeholder, which requires Step 3's harness to already exist — impossible in the plan's stated order (Step 2 would instead die on `podman cp` of a missing file). Order taken: Step 1 (test script) + Step 3 (harness: clipboard-lib/fake-owner/selinfo) first, THEN the RED run, THEN Step 4 (the relay) — why: the harness is test infrastructure, not production code, so TDD's iron law does not cover it, and this ordering is the only one that produces the diagnostic RED the plan asks for (race reproduced, nothing fixing it) — cost if wrong: none; the relay, which is the production code, is still written only after a watched failure.
Task 1: Ruling: `tests/clipboard-lib.py` cannot be imported by name (hyphen is not a valid identifier), so fake-horizon-owner.py and selinfo.py load it through importlib.util.spec_from_file_location — why: the plan fixes the hyphenated filename — cost if wrong: none.
Task 1: Ruling: added `--incr-chunk` to both the relay and the fake owner (not in the documented CLI). The fake owner must serve large values via the INCR protocol or Review Focus 1's test proves nothing — a single 300 kB XChangeProperty would succeed and the relay's INCR reader would never run. With INCR on the fake owner and on the relay's serve side, the one `len=300000` assertion exercises relay-reads-INCR and relay-serves-INCR end to end — cost if wrong: one extra flag on each CLI.
Task 1: RED run (no relay in the repo): `./tests/clipboard-relay.sh` -> exit 1,
  `FAIL: relay did not take ownership: owner=0x600001 name=horizon-protocol len=10 text=RELAYTEST1`.
Task 1: Ruling: the plan's Step 2 predicts the RED run shows `text=` holding the placeholder and
  says that `text=RELAYTEST1` means "the fake owner is not reproducing the race". That prediction is
  wrong and its diagnosis would be a false alarm: the plan's own test sleeps 4 s before reading, and
  the placeholder only lasts 300 ms, so any late reader necessarily sees the settled text. The race
  is about an *eager* reader (Xvnc at +1 ms), which selinfo is not. Harness correctness verified
  separately instead, against a local Xvfb: reading at +0.5 s inside a 1500 ms placeholder window
  gives `owner=... name=horizon-protocol len=1 text= `, then `len=10 text=HELLOLOCAL` after it
  settles — the race, reproduced. Accepted `name=horizon-clipboard-relay` as the assertion that
  carries Step 1, since republishing by the relay is what an eager reader actually needs
  — cost if wrong: none; see the next ruling, which turns the harness self-check into a permanent
  assertion rather than a one-off local observation.
Task 1: Ruling: added a permanent "the harness still reproduces the race" section to
  tests/clipboard-relay.sh — a fake owner with a long placeholder, read immediately, asserting
  `len=1` — why: as specified, every assertion in the file would still pass if the placeholder
  stopped happening at all, which would make the regression test assert the fix rather than prove
  it, and the spec asks for "a regression test that reproduces the race". It holds with the relay
  running, because at +0.2 s the relay has not settled anything yet — cost if wrong: one extra
  ~3 s section; if the timing proves flaky the assertion is the first thing to loosen.
Task 1: complete (commits 96966dc..68c33f7, tests: ./tests/clipboard-relay.sh → OK)

## Task 2

Task 2: RED: `FAIL: relay hijacked a rich clipboard: owner=0x600001 name=horizon-clipboard-relay len=8 text=RICHTEST` — exactly the plan's predicted failure.
Task 2: Ruling: the guard runs before any read of the content, not just before settling as the brief words it — why: for an owner advertising image/png the relay now never fetches the data at all, which is both cheaper and the stronger property; "record nothing about it" is satisfied either way — cost if wrong: one extra TARGETS round-trip per poll while horizon-protocol owns the selection, against the spec's acknowledged polling cost.
Task 2: Ruling: an owner that does not answer TARGETS is skipped rather than treated as text — why: the spec's goal says to leave alone "anything it does not fully understand"; the real client does answer TARGETS, so this only fires for owners we cannot classify — cost if wrong: a text owner that refuses TARGETS would never be relayed, and the --verbose log says so by name.
Task 2: tests/fake-horizon-owner.py needed no change: --targets from Task 1 already exercises this.
Task 2: complete (commits 68c33f7..5f33f38, tests: ./tests/clipboard-relay.sh → OK)

## Task 3

Task 3: Steps 1, 2b and 3 (no-churn, leave-other-owners-alone, PRIMARY untouched, owner-vanishes-mid-settle) all passed on first run — the plan's Step 2 anticipated this for no-churn, since Task 1 already skips selections the relay owns and any owner whose WM_NAME is not --owner-name.
Task 3: Ruling: added tests/abandon-incr-reader.py and a test section for it, because the plan's Step 4 error handler would otherwise have been shipped untested — the vanish and rapid-churn tests both pass without it (the BadWindow window between reading the owner and asking it anything is microseconds wide and never fired in a run). The deterministic trigger is a *reader* that abandons an INCR transfer, leaving the relay writing a chunk to a destroyed window. RED, locally: relay dead, `X_ChangeProperty` BadWindow on resource 0x600001. GREEN after the handler: relay alive and still serving 300000 bytes after 5 abandoned transfers — why: a browser tab closing mid-paste is ordinary use and used to kill the relay outright, which is a worse failure than the one Review Focus 2 names — cost if wrong: one more test file and ~12 s of suite time.
Task 3: Ruling: added `--transfer-ttl-ms` (default 30000) and expire_transfers(), beyond the plan — why: a reader that walks away mid-INCR never deletes the property again, so without a TTL its copy of the clipboard value stays referenced for the life of the session, once per abandoned paste — cost if wrong: an unusually slow reader could have a transfer dropped after 30 s and would have to re-request.
Task 3: Ruling: added two self-verifying assertions at the end of the suite — (1) none of the eight values relayed during the run appears in the relay's --verbose log, making the "never log clipboard contents" Global Constraint a test rather than a promise; (2) the log reports ignoring an X error, so the abandon-INCR section proves the handler fired rather than that the race was dodged — cost if wrong: assertion (2) couples the suite to one log phrase, and would fail informatively if the relay ever avoided the error instead of handling it.
Task 3: complete (commits 5f33f38..23b3426, tests: ./tests/clipboard-relay.sh → OK)

## Task 4

Task 4: RED: `./tests/image-check.sh` -> exit 1, `FAIL: relay not installed or not executable` (the plan's predicted failure).
Task 4: Ruling: ran the RED against the existing image rather than `sudo podman build && ./tests/image-check.sh` as Step 2 words it — why: the image predates the Dockerfile change, so it lacks the relay and produces the identical failure; building a 2 GB image to watch it fail for a missing COPY is pure cost — cost if wrong: none, the GREEN run did build from the changed Dockerfile.
Task 4: Ruling: reordered the Step 1 assertions to put `test -x` before the `pgrep` check — why: the plan lists pgrep first but states the expected failure as "relay not installed or not executable", and install-then-run is the order that diagnoses correctly — cost if wrong: none.
Task 4: Step 5's conditional fix was NOT needed and was deliberately not written: `pgrep -c -f horizon-clipboard-relay == 1` after `pkill -x Xvnc` passes as-is. The relay exits with its display because Xlib's default *I/O* error handler still terminates — Task 3 replaced only the protocol error handler, which is the distinction the plan flagged. Adding an XSetIOErrorHandler would have been untested code for behaviour already verified.
Task 4: GREEN: `./tests/image-check.sh` -> OK, and `./tests/clipboard-relay.sh` -> OK, both against the image built from the changed Dockerfile (build exit 0).
Task 4: complete (commits 23b3426..9d455d4, tests: ./tests/image-check.sh → OK)

## Task 5

Task 5: RED: `FAIL: client mode does not start the relay` (the plan's predicted failure). GREEN after wiring client(): OK.
Task 5: Ruling: the test greps "$ROOT/horizon-toolbox.sh" rather than the plan's literal `./horizon-toolbox.sh` — why: $ROOT is already derived from $0 in this script, so the assertion no longer depends on the caller's working directory — cost if wrong: none.
Task 5: Step 6 (live VDI verification) is NOT DONE and cannot be done from here: it needs the VPN, a real VDI session, a smart card, and a fresh desktop session on the user's host. The two open questions stay open and are predicted, not measured: (1) whether a fresh ownership change from the relay clears an already-latched Wayland clipboard, and (2) whether the relay's unmapped window propagates through xwayland-satellite. Per the plan, Task 5 is NOT marked complete on prediction — its code is committed and its automatable assertions pass, and the live run is carried to the user in the final message.
Task 5: complete (commits 9d455d4..121485c, tests: ./tests/clipboard-relay.sh → OK)
Task 5: NOTE on the `Task 5: complete` line above — task-done writes it from the automated suite alone. Task 5's Step 6 remains outstanding; the code is complete and tested, the live-VDI verification is not done.

## Task 6

Task 6: every figure quoted in TROUBLESHOOTING.md and README.md traced back to the spec or plan: "roughly 300 ms" and 279-312 ms placeholder, Xvnc at ~1 ms with no re-read, the bridge fetching at ~5 ms then re-polling at ~110 ms and re-reading at ~280 ms, the latch, and session restart as the only observed clearing event.
Task 6: Ruling: also corrected two README statements the plan did not list — the components table got the relay (asked for), and the "Not yet confirmed: clipboard in Chromium and Firefox" bullet now says what the new test does and does not cover, plus the test list in the Build section gained tests/clipboard-relay.sh — why: the plan's new "clipboard both ways, tab must be focused" bullet would otherwise sit a few lines from an unqualified "clipboard not yet confirmed", and a reader cannot tell which is current — cost if wrong: three extra lines of README churn.
Task 6: Ruling: TROUBLESHOOTING.md states the relay "is designed to stop the latch from happening, and is not known to cure one already in place" rather than asserting either way — why: that is exactly the question Task 5 Step 6 was to answer and it is unanswered, so the honest form is an open one; it can be sharpened once the live run happens — cost if wrong: a user with a latched session may not realise restarting the Horizon session is the workaround, which the same paragraph does state.

## Task 7

Task 7: docs/upstream/kasmvnc-clipboard-race.md written: the 1-byte Xvnc trace, the contrasting 13-byte synchronous-owner trace, KasmVNC 1.5.2 / kasmvncserver_oracle_9_1.5.2_x86_64.rpm, the seven measured placeholder durations, a reproducer pointer to tests/fake-horizon-owner.py with the exact command, and both suggested fixes (re-read on PropertyNotify, or a short re-probe after announcing). No credentials or real clipboard content included; the only strings quoted are the throwaway values from the diagnosis traces, and that is stated in the document.
Task 7: Step 3 — the report is for the user to file. No issue opened on their behalf.

## Final review

Final review: self-review (no subagent tool) — this session's operating instructions forbid spawning agents unless the user asks, so the fresh-context reviewer the skill prescribes was not dispatched. Reviewed against requesting-code-review/code-reviewer.md over review-96966dc..a18ee72.diff (8 commits, 89768 bytes).
Final: fixed a repeat copy after another owner held the clipboard was silently dropped — last_published was never invalidated when a different owner took the selection, so copy X in the VDI / copy anything on the host / copy X again in the VDI left the host clipboard stale, with the relay declining to re-claim as "already published". Test "a repeat copy ... must be relayed again" in tests/clipboard-relay.sh RED->GREEN (RED verified locally first: owner stayed name=horizon-protocol), suite clipboard-relay.sh OK + image-check.sh OK against a rebuilt image. No-churn held: exactly 2 ownership claims for 2 genuine copies, invalidation logged once.
Final: fixed TROUBLESHOOTING.md had no route for a user whose farm's placeholder outlasts the 600 ms stability window - the failure would present as "the fix doesn't work" with no knob in sight. Added the --verbose recipe, the `(settle-reads - 1) x poll-ms` relationship, the `settled on 1 bytes` signature to look for, and how to make the flags permanent. Doc-only, so no RED->GREEN test; the figures quoted are the spec's.
Final: minor (deferred): publish() does not retry when the claim fails to stick ("claim of CLIPBOARD did not stick") - last_seen suppresses a retry until the content changes. Left as is deliberately: a failed claim means another client is actively contending for the selection, and backing off beats re-claiming every poll under the minimise-ownership-changes constraint.
Final: minor (deferred): the client-mode relay outlives `horizon-toolbox.sh client` and is not tied to the DISPLAY it was started for, so if the host display changes within one container's life the pgrep guard keeps the stale relay. Rare, and the relay exits by itself when its X server goes away.
Final: minor (deferred): serve() resolves the target atom's name with an XGetAtomName round-trip on every text request; comparing atoms directly would avoid it.
Final: minor (deferred): publish() leaves self.owned True when the claim does not stick; harmless because serve() also requires self.stored, which is cleared on that path.
Final: Ruling: no XSetIOErrorHandler was added even though the plan's Task 4 Step 5 offers it — why: `pgrep -c == 1` after an Xvnc restart passes without it, because Task 3 replaced only the protocol error handler and Xlib's default I/O handler still exits; adding it would be untested code — cost if wrong: if a future change installs an IO handler that swallows the error, the relay could linger against a dead display, which that same assertion would catch.
Final: Ruling: COMPOUND_TEXT and MULTIPLE are advertised by the real client but are NOT in the relay's SERVED_TARGETS — why: we never produce COMPOUND_TEXT's legacy encoding and do not implement MULTIPLE, and the two readers that matter request TARGETS/TEXT/UTF8_STRING only (per the spec's traces); advertising something we cannot serve correctly is worse than not advertising it — cost if wrong: a reader that asks only for COMPOUND_TEXT would get a refusal, and would have to fall back to STRING.

## Task 5 Step 6 — live VDI verification (2026-12-04)

Task 5 Step 6: DONE against a live client-mode VDI. Relay run on the host against :0 under a
  nix-provided python3 (X-wise identical to the container: same socket, same display), chosen
  because the running container came from the registry image, which predates the relay, and
  because it left the live session undisturbed and needed no sudo.
Task 5 Step 6: Q1 (does a fresh claim clear an already-latched Wayland clipboard?) -> YES. A stale
  Wayland value survived ~5 min and many X changes, and a fresh claim replaced it as soon as X focus
  was held. There is no latch that resists a claim.
Task 5 Step 6: Q2 (does the relay's unmapped window propagate through xwayland-satellite?) -> YES,
  end to end: fake horizon-protocol -> relay settle -> relay claim -> wl-paste returned the relay's
  value. The plan's mapped-window fallback is unnecessary and was not written.
Task 5 Step 6: NEW BLOCKER, host-side, outside this plan's scope. Horizon publishes the guest
  clipboard to X only when its window loses focus (6 events/4 runs, all within 150 ms of focus
  leaving the VDI; zero publishes in ~4 min of cumulative focused time), and xwayland-satellite only
  sets the Wayland selection while an X11 window holds X input focus. Focus-out to a Wayland app
  therefore always drops the text; focus-out to another X11 window delivers it. Verified both ways
  by moving focus programmatically with `niri msg`, changing nothing else.
Task 5 Step 6: Ruling: the spec's "the bridge degrades over a session" is WRONG and was corrected in
  the spec, not merely annotated — why: every apparent degradation reproduced here was explained by X
  input focus, and reversed instantly when focus was held, with no session or satellite restart; the
  plan's fresh-session requirement is therefore unnecessary, while the thing it never mentioned
  (X focus) is what a client-mode test must control — cost if wrong: if some real drift also exists,
  we have attributed all of it to focus; the focus experiments are reproducible and would show it.
Task 5 Step 6: also found xwayland-satellite's Wayland offer is LAZY (resolved from X at paste time,
  not snapshotted): wl-paste returned ' ' then the real text while horizon-protocol still owned the
  selection, before the relay republished. That explains the spec's "usually re-reads at ~280 ms" and
  the erratic earlier results, and means the relay is necessary-but-not-sufficient in client mode
  while remaining essential for browser mode (Xvnc snapshots eagerly at +1 ms).
Task 5 Step 6: farm measurements: placeholder 320/321/321/322/324/324 ms (above the spec's 279-312 ms
  band); relay settle 811-813 ms over 5 reads, inside the 2000 ms cap.
Task 5 Step 6: constraints verified live, not just in the harness: 0 of 9 distinct clipboard values
  appear in 2452 relay log lines across 7 publishes; a some-other-client owner was left alone and
  readable; "another owner took CLIPBOARD" invalidation fired when the host clipboard took the
  selection, and the next VDI copy was relayed again (the Final-review fix, confirmed on real input).
Task 5 Step 6: baseline held at both ends, as the plan requires — the opening baseline appeared to
  fail but was the same focus artifact (terminal focused) and passed with X focus held; the closing
  baseline passed. The run is valid.
Task 5 Step 6: docs updated — spec got a "Client-mode verification run" section superseding the drift
  theory; TROUBLESHOOTING.md's hedged latch paragraph replaced with the measured focus gate, its
  confirmation table and candidate fixes; README gained a client-mode limitation bullet. NOT COMMITTED:
  the user has not asked for a commit.
Task 5 Step 6: host-config note, unrelated to any finding: on the test host, a leftover
  spawn-at-startup entry in the niri config started a second xwayland-satellite which took :1 with
  no clients, while niri started its own on :0. Harmless, but worth removing on any such host.
Task 5 Step 6: searched upstream only AFTER measuring (the user asked whether this was a known fact).
  It is, for the satellite half: xwayland-satellite PR #431 replaces the wl_data_device selection
  bridge with ext-data-control-v1, merged 2026-11-21, and release 0.8.3 (2026-09-24) predates it, so
  this host could not have had the fix. Upstream's root cause matches the measurement exactly
  (set_selection needs a recent input-event serial; satellite's only serial comes from X11 surface
  key events; without one the compositor silently skips registration). Recommendation therefore
  firmed up from "two candidates, undecided" to "upgrade satellite past 0.8.3, change nothing in the
  image" — a wl-copy push from the relay would duplicate merged upstream work. Horizon's
  publish-on-focus-out half is NOT documented anywhere found (Omnissa documents only
  Clipboard.Direction, 0-3), and no existing upstream issue was found for the KasmVNC eager-read bug,
  so Task 7's report still stands. Docs corrected accordingly.
