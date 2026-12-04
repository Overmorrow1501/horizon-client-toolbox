#!/usr/bin/env python3
"""Trace the CLIPBOARD selection over time: owner, WM_NAME, map state and size.

Prints a line only when something changes, so one copy shows up as a short timeline. Deliberately
prints sizes and never contents, so a trace is safe to paste into a bug report.
"""
from __future__ import annotations

import argparse
import ctypes
import importlib.util
import os
import sys
import time
from ctypes import POINTER, byref, c_int, c_ulong, c_void_p

_LIB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "clipboard-lib.py")
_spec = importlib.util.spec_from_file_location("clipboard_lib", _LIB)
cl = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cl)

X = cl.X


class XWindowAttributes(ctypes.Structure):
    _fields_ = [
        ("x", c_int), ("y", c_int), ("width", c_int), ("height", c_int), ("border_width", c_int),
        ("depth", c_int), ("visual", c_void_p), ("root", c_ulong), ("class_", c_int),
        ("bit_gravity", c_int), ("win_gravity", c_int), ("backing_store", c_int),
        ("backing_planes", c_ulong), ("backing_pixel", c_ulong), ("save_under", c_int),
        ("colormap", c_ulong), ("map_installed", c_int), ("map_state", c_int),
        ("all_event_masks", c_ulong), ("your_event_mask", c_ulong),
        ("do_not_propagate_mask", c_ulong), ("override_redirect", c_int), ("screen", c_void_p),
    ]


X.XGetWindowAttributes.argtypes = [c_void_p, c_ulong, POINTER(XWindowAttributes)]
X.XGetWindowAttributes.restype = c_int

MAP_STATE = {0: "Unmapped", 1: "Unviewable", 2: "Viewable"}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=os.environ.get("DISPLAY", ""))
    ap.add_argument("--selection", default="CLIPBOARD")
    ap.add_argument("--interval-ms", type=int, default=50)
    ap.add_argument("--seconds", type=float, default=60.0)
    args = ap.parse_args()

    d = cl.open_display(args.display)
    win = cl.make_window(d)
    deadline = time.monotonic() + args.seconds
    last = None

    while time.monotonic() < deadline:
        owner, name = cl.selection_owner(d, args.selection)
        mapped, orr = "-", "-"
        if owner:
            attrs = XWindowAttributes()
            if X.XGetWindowAttributes(d, c_ulong(owner), byref(attrs)):
                mapped = MAP_STATE.get(attrs.map_state, "?")
                orr = str(attrs.override_redirect)
        text = cl.selection_text(d, win, args.selection, timeout=1.0) if owner else None
        size = -1 if text is None else len(text)
        targets = ",".join(cl.selection_targets(d, win, args.selection, timeout=1.0)) if owner else ""
        row = (owner, name, mapped, orr, size, targets)
        if row != last:
            now = time.time()
            print("%s.%03d owner=0x%x name=%s map=%s or=%s len=%d targets=%s"
                  % (time.strftime("%H:%M:%S", time.localtime(now)), int(now * 1000) % 1000,
                     owner, name or "-", mapped, orr, size, targets), flush=True)
            last = row
        time.sleep(args.interval_ms / 1000.0)
    return 0


if __name__ == "__main__":
    sys.exit(main())
