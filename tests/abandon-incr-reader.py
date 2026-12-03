#!/usr/bin/env python3
"""Start an INCR read of CLIPBOARD and die in the middle of it.

The owner is then left writing the next chunk to a destroyed window, which is a BadWindow, and
Xlib's default error handler answers a BadWindow by terminating the process. That is a real way
for the relay to be killed by a reader it does not control - a browser tab closing mid-paste -
so it is worth triggering on purpose rather than waiting for the race to show up in the field.
"""
from __future__ import annotations

import importlib.util
import os
import sys
import time
from ctypes import byref, c_int, c_long, c_ulong, c_void_p

_LIB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "clipboard-lib.py")
_spec = importlib.util.spec_from_file_location("clipboard_lib", _LIB)
cl = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cl)

X = cl.X


def main() -> int:
    display = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("DISPLAY", "")
    d = cl.open_display(display)
    win = cl.make_window(d)
    sel, prop = cl.atom(d, "CLIPBOARD"), cl.atom(d, "_ABANDON_READ")
    incr = cl.atom(d, "INCR")

    X.XSelectInput(d, c_ulong(win), c_long(cl.PropertyChangeMask))
    X.XDeleteProperty(d, c_ulong(win), c_ulong(prop))
    X.XConvertSelection(d, c_ulong(sel), c_ulong(cl.atom(d, "UTF8_STRING")), c_ulong(prop),
                        c_ulong(win), c_ulong(0))
    X.XFlush(d)

    deadline = time.monotonic() + 3.0
    answered = cl._await_notify(d, win, sel, deadline)
    if not answered:
        print("abandon-incr-reader: no SelectionNotify", file=sys.stderr)
        return 2
    atype, _, _, _ = cl._get_prop(d, win, prop, length=0)
    if atype != incr:
        print("abandon-incr-reader: owner did not offer INCR", file=sys.stderr)
        return 3

    # Ask for the first chunk, then vanish without collecting the rest.
    X.XDeleteProperty(d, c_ulong(win), c_ulong(prop))
    X.XFlush(d)
    os._exit(0)


if __name__ == "__main__":
    sys.exit(main())
