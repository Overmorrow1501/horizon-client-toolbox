#!/usr/bin/env python3
"""Measure how long CLIPBOARD stays with one owner before another takes it.

Prints ms=<int>: the time from the selection owner's WM_NAME first equalling --from-name until it
equals --to-name, polled every 5 ms. Prints `timeout` and exits 1 if that never happens. Reads
owner names only, never contents.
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


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=os.environ.get("DISPLAY", ""))
    ap.add_argument("--selection", default="CLIPBOARD")
    ap.add_argument("--from-name", required=True)
    ap.add_argument("--to-name", required=True)
    ap.add_argument("--timeout-s", type=float, default=5.0)
    args = ap.parse_args()

    d = cl.open_display(args.display)
    deadline = time.monotonic() + args.timeout_s
    started = None
    while time.monotonic() < deadline:
        _, name = cl.selection_owner(d, args.selection)
        now = time.monotonic()
        if started is None and name == args.from_name:
            started = now
        elif started is not None and name == args.to_name:
            print("ms=%d" % int((now - started) * 1000), flush=True)
            return 0
        time.sleep(0.005)
    print("timeout", flush=True)
    return 1


if __name__ == "__main__":
    sys.exit(main())
