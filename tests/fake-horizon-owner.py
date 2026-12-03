#!/usr/bin/env python3
"""Imitates horizon-protocol's half of the clipboard race, with no VDI, VPN or smart card.

It claims CLIPBOARD exactly once and then changes what it answers conversions with *in place*:
the placeholder for --placeholder-ms, the real text afterwards. No second XSetSelectionOwner, so
an eager reader that probes once on the ownership change and never re-reads is captured at the
placeholder value forever - which is the bug.
"""
from __future__ import annotations

import argparse
import importlib.util
import os
import sys
import time

_LIB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "clipboard-lib.py")
_spec = importlib.util.spec_from_file_location("clipboard_lib", _LIB)
cl = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cl)

import ctypes  # noqa: E402  (after cl, which loads libX11)
from ctypes import byref, c_char_p, c_int, c_long, c_ulong, c_void_p  # noqa: E402

X = cl.X
DEFAULT_TARGETS = "TIMESTAMP,TARGETS,MULTIPLE,TEXT,STRING,UTF8_STRING,COMPOUND_TEXT"
TEXT_TARGETS = ("TEXT", "STRING", "UTF8_STRING", "COMPOUND_TEXT")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=os.environ.get("DISPLAY", ""))
    ap.add_argument("--text", default="")
    ap.add_argument("--text-file", default=None,
                    help="read the real text from this file; argv cannot carry a large payload")
    ap.add_argument("--placeholder", default=" ")
    ap.add_argument("--placeholder-ms", type=int, default=300)
    ap.add_argument("--run-seconds", type=float, default=15.0)
    ap.add_argument("--name", default="horizon-protocol")
    ap.add_argument("--targets", default=DEFAULT_TARGETS)
    ap.add_argument("--incr-chunk", type=int, default=65536,
                    help="values larger than this are served with the INCR protocol, as a real "
                         "owner must for anything over the maximum request size")
    ap.add_argument("--mapped", action="store_true",
                    help="map the owner window (Horizon's real one is unmapped)")
    args = ap.parse_args()

    if args.text_file:
        with open(args.text_file, "rb") as fh:
            real = fh.read()
    else:
        real = args.text.encode()
    placeholder = args.placeholder.encode()

    d = cl.open_display(args.display)
    win = cl.make_window(d, mapped=args.mapped)
    cl.set_name(d, win, args.name)

    a = {n: cl.atom(d, n) for n in ("CLIPBOARD", "TARGETS", "TIMESTAMP", "MULTIPLE", "INCR",
                                    "UTF8_STRING", "TEXT", "STRING", "COMPOUND_TEXT")}
    advertised = [t.strip() for t in args.targets.split(",") if t.strip()]
    advertised_atoms = [cl.atom(d, t) for t in advertised]

    X.XSetSelectionOwner(d, c_ulong(a["CLIPBOARD"]), c_ulong(win), c_ulong(0))
    X.XFlush(d)
    if int(X.XGetSelectionOwner(d, c_ulong(a["CLIPBOARD"]))) != win:
        print("fake-horizon-owner: failed to take CLIPBOARD", file=sys.stderr)
        return 1

    t0 = time.monotonic()
    deadline = t0 + args.run_seconds
    transfers = {}
    ev = cl.XEvent()

    def value_now() -> bytes:
        return real if (time.monotonic() - t0) * 1000.0 >= args.placeholder_ms else placeholder

    def refuse(req, sel, target, when):
        send_notify(req, sel, target, 0, when)

    def send_notify(req, sel, target, prop, when):
        out = cl.XEvent()
        out.xselection.type = cl.SelectionNotify
        out.xselection.display = ctypes.cast(d, c_void_p)
        out.xselection.requestor = c_ulong(req)
        out.xselection.selection = c_ulong(sel)
        out.xselection.target = c_ulong(target)
        out.xselection.property = c_ulong(prop)
        out.xselection.time = c_ulong(when)
        X.XSendEvent(d, c_ulong(req), c_int(0), c_long(0), byref(out))
        X.XFlush(d)

    def put_bytes(req, prop, atype, data):
        buf = ctypes.create_string_buffer(data, len(data)) if data else ctypes.create_string_buffer(1)
        X.XChangeProperty(d, c_ulong(req), c_ulong(prop), c_ulong(atype), c_int(8),
                          c_int(cl.PropModeReplace), ctypes.cast(buf, c_void_p), c_int(len(data)))

    def put_longs(req, prop, atype, values):
        arr = (c_long * max(1, len(values)))(*values) if values else (c_long * 1)()
        X.XChangeProperty(d, c_ulong(req), c_ulong(prop), c_ulong(atype), c_int(32),
                          c_int(cl.PropModeReplace), ctypes.cast(arr, c_void_p), c_int(len(values)))

    def serve(e):
        req = int(e.requestor)
        sel = int(e.selection)
        target = int(e.target)
        prop = int(e.property)
        when = int(e.time)
        if prop == 0:            # obsolete requestor convention
            prop = target
        name = cl.atom_name(d, target)
        if target == a["TARGETS"]:
            put_longs(req, prop, cl.XA_ATOM, advertised_atoms)
            send_notify(req, sel, target, prop, when)
            return
        if target == a["TIMESTAMP"]:
            put_longs(req, prop, cl.XA_INTEGER, [0])
            send_notify(req, sel, target, prop, when)
            return
        if name in TEXT_TARGETS and name in advertised:
            data = value_now()
            atype = target if name in ("UTF8_STRING", "COMPOUND_TEXT") else cl.XA_STRING
            if len(data) > args.incr_chunk:
                X.XSelectInput(d, c_ulong(req), c_long(cl.PropertyChangeMask))
                put_longs(req, prop, a["INCR"], [len(data)])
                send_notify(req, sel, target, prop, when)
                transfers[(req, prop)] = [data, 0, atype]
                return
            put_bytes(req, prop, atype, data)
            send_notify(req, sel, target, prop, when)
            return
        refuse(req, sel, target, when)   # "cannot convert", the way the real client refuses mime targets

    def next_chunk(req, prop):
        state = transfers.get((req, prop))
        if state is None:
            return
        data, off, atype = state
        chunk = data[off:off + args.incr_chunk]
        put_bytes(req, prop, atype, chunk)
        X.XFlush(d)
        if not chunk:
            del transfers[(req, prop)]
        else:
            state[1] = off + len(chunk)

    while time.monotonic() < deadline:
        if X.XPending(d):
            X.XNextEvent(d, byref(ev))
            if ev.type == cl.SelectionRequest:
                serve(ev.xselectionrequest)
            elif ev.type == cl.PropertyNotify and ev.xproperty.state == cl.PropertyDelete:
                next_chunk(int(ev.xproperty.window), int(ev.xproperty.atom))
            continue
        time.sleep(0.002)
    return 0


if __name__ == "__main__":
    sys.exit(main())
