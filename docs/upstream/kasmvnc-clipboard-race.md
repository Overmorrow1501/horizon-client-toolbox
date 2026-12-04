# Xvnc probes a new CLIPBOARD owner once, ~1 ms after the ownership change, and never re-reads

**Project:** KasmVNC
**Version:** 1.5.2 (`kasmvncserver_oracle_9_1.5.2_x86_64.rpm`), Oracle Linux 9
**Component:** X11 clipboard / selection handling in `Xvnc`
**Impact:** any selection owner that publishes its data asynchronously is captured at whatever it
served in the first instant, permanently, for every copy in the session.

## Summary

When the X `CLIPBOARD` selection changes owner, `Xvnc` probes the new owner for formats and data
immediately — about 1 ms later in our traces — and then never looks again. ICCCM does not require
an owner to have its data ready at the moment it calls `XSetSelectionOwner`, and an owner that
changes what it serves **in place** generates no second `SelectionSetOwner` event. For such an
owner, `Xvnc` forwards the placeholder to the browser and no later copy ever corrects it.

We hit this with Omnissa Horizon's Linux client, which claims `CLIPBOARD` before it has the text
and answers conversions with a single space (`" "`, 1 byte) for ~280-325 ms before filling in the
real value. The user's browser clipboard therefore receives one space for every copy made inside
the remote desktop.

This is not specific to Horizon — it is a general consequence of reading a selection exactly once,
at the earliest possible moment.

## Evidence

`Xvnc` with selection debug logging, at the moment of a copy whose real payload was 8 bytes:

```
11:26:41.248  Xvnc: Sending text part of binary clipboard to clients (1 bytes)
11:26:41.248  Xvnc: DLP: sent 1 (1 requested) clipboard bytes, id 11: ' '
11:26:41.252  selection reads as len=1  [ ]           <- placeholder, read independently on :1
11:26:41.552  selection reads as len=8  [BANANA99]    <- real text, 304 ms later, same owner window
```

`Xvnc` sent 1 byte at `.248`. The owner's data became correct at `.552`, in place, with no
ownership change — and nothing further was sent.

For contrast, the same `Xvnc` handles a synchronous owner (`xclip`) correctly, which is what
establishes that only the timing differs:

```
Selection owner change for CLIPBOARD
Got clipboard notification, probing for formats
Requesting TARGETS for CLIPBOARD selection       -> ok
Compatible format found, notifying clients
Requesting UTF8_STRING for CLIPBOARD selection   -> ok
Sending text part of binary clipboard to clients (13 bytes)   <- "BASELINEXCLIP"
```

Placeholder durations, thirteen copies over two sessions against the same deployment:

| Session | Copies | Durations (ms) |
| --- | --- | --- |
| 2026-12-03 | 7 | 279, 280, 285, 286, 296, 304, 312 |
| 2026-12-04 | 6 | 320, 321, 321, 322, 324, 324 |

Note that the two sets do not overlap: the second session sits entirely above the first, on the
same client and the same deployment. So the duration is not a stable property to code against — it
shifts between sessions, let alone between deployments. What is stable is the ratio: every one of
these is more than 250 times the ~1 ms read. A fix must not assume any particular duration.

Ruled out as explanations, for completeness: `SendCutText=1`, `AcceptCutText=1`,
`DLP_ClipSendMax=0`, `DLP_ClipAcceptMax=0`, `DLP_ClipDelay=0`; the payload goes out as
uncompressed `text/plain`; and the owner answers `TARGETS`, `UTF8_STRING`, `STRING`, `TEXT` and
`COMPOUND_TEXT` correctly throughout, refusing mime targets cleanly rather than hanging.

## Reproducer

No VDI or Horizon client needed. `tests/fake-horizon-owner.py` in
[horizon-client-toolbox](https://github.com/Overmorrow1501/horizon-client-toolbox) imitates the
behaviour in ~150 lines of Python and `ctypes`: it claims `CLIPBOARD` exactly once, serves
`--placeholder` for `--placeholder-ms`, then serves `--text`, updating in place with no
re-announcement.

```bash
# on the Xvnc display
python3 tests/fake-horizon-owner.py --text REPRODUCED --placeholder-ms 300 --run-seconds 15
```

Expected: the browser clipboard receives `REPRODUCED`.
Actual: it receives a single space, and keeps it for the rest of the session.

Setting `--placeholder-ms 0` makes the same script work correctly, which isolates the timing as the
only variable.

## Suggested fixes

Either would be sufficient:

1. **Re-read on `PropertyNotify` for the selection data**, so an owner updating its value in place
   is noticed. This is the complete fix, and it also covers owners that update more than once.
2. **Re-probe a short while after announcing** — read again at, say, 500 ms and 1 s after the
   ownership change and send the value if it differs. Cheap, no protocol subtleties, and enough
   for every case we observed.

For reference, `xwayland-satellite` does not have this problem, and the reason is instructive: it
hands Wayland an offer that is **lazy**, resolving the data from X at paste time rather than
snapshotting it at the ownership change. We confirmed this directly — `wl-paste` returned `" "`
and then the real text while the placeholder owner still held the selection, with no second
ownership event in between. A reader that resolves late gets the right bytes for free, because a
human pastes far later than 325 ms.

That is the strongest argument for fix 1 over fix 2: the problem is not the length of the window
but the decision to resolve the value at the earliest possible instant and cache it. Any fixed
re-probe schedule is a guess at a duration that already moved by 45 ms between two sessions of the
same deployment.

## Workaround in use

A small relay on the same display watches `CLIPBOARD`, waits for the content to stop changing, and
then claims the selection itself. `Xvnc` sees a fresh ownership change from an ordinary,
synchronous owner — the case it already handles correctly — and forwards the right bytes. It works,
but it is an extra component on the display and it cannot help anyone who is not running it.

---

*No credentials or real clipboard contents from the diagnosis logs are reproduced here. The sample
strings (`BANANA99`, `BASELINEXCLIP`) are throwaway values that were copied deliberately to produce
the traces.*
