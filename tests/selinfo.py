#!/usr/bin/env python3
"""One-shot selection query, the assertion primitive for the clipboard tests.

Prints exactly: owner=0x%x name=%s len=%d text=%s
`name` is - when the owner has no WM_NAME; len and text are empty/0 when there is nothing to read.
"""
from __future__ import annotations

import argparse
import importlib.util
import os
import sys

_LIB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "clipboard-lib.py")
_spec = importlib.util.spec_from_file_location("clipboard_lib", _LIB)
cl = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cl)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=os.environ.get("DISPLAY", ""))
    ap.add_argument("--selection", default="CLIPBOARD")
    ap.add_argument("--targets", action="store_true", help="print the TARGETS list instead")
    args = ap.parse_args()

    d = cl.open_display(args.display)
    win = cl.make_window(d)
    owner, name = cl.selection_owner(d, args.selection)

    if args.targets:
        print("owner=0x%x name=%s targets=%s"
              % (owner, name or "-", ",".join(cl.selection_targets(d, win, args.selection))))
        return 0

    text = cl.selection_text(d, win, args.selection) if owner else None
    if text is None:
        text = ""
    print("owner=0x%x name=%s len=%d text=%s" % (owner, name or "-", len(text), text))
    return 0


if __name__ == "__main__":
    sys.exit(main())
