#!/usr/bin/env python3
"""Imitate the Horizon client's keyboard grab, for testing horizon-clipboard-nudge without a VDI.

Maps one override-redirect window covering the screen with WM_CLASS --class
(or, with --managed, a normal window the window manager frames). Like Horizon (measured
2026-12-06), it grabs the keyboard when the pointer enters it and releases the grab when the pointer
leaves - which is the moment Horizon fetches the guest clipboard. Every real (non-synthetic,
NotifyNormal) LeaveNotify appends one line `leave` to --log, so the log counts the nudges.
"""
from __future__ import annotations

import argparse
import ctypes
import os
import sys
import time
from ctypes import POINTER, Structure, Union, byref, c_char_p, c_int, c_long, c_uint, c_ulong, c_void_p

X = ctypes.CDLL("libX11.so.6")
X.XOpenDisplay.restype = c_void_p
X.XOpenDisplay.argtypes = [c_char_p]
X.XDefaultRootWindow.restype = c_ulong
X.XDefaultRootWindow.argtypes = [c_void_p]
X.XDefaultScreen.argtypes = [c_void_p]
X.XDisplayWidth.argtypes = [c_void_p, c_int]
X.XDisplayHeight.argtypes = [c_void_p, c_int]


class XSetWindowAttributes(Structure):
    _fields_ = [("background_pixmap", c_ulong), ("background_pixel", c_ulong),
                ("border_pixmap", c_ulong), ("border_pixel", c_ulong), ("bit_gravity", c_int),
                ("win_gravity", c_int), ("backing_store", c_int), ("backing_planes", c_ulong),
                ("backing_pixel", c_ulong), ("save_under", c_int), ("event_mask", c_long),
                ("do_not_propagate_mask", c_long), ("override_redirect", c_int),
                ("colormap", c_ulong), ("cursor", c_ulong)]


class XCrossingEvent(Structure):
    _fields_ = [("type", c_int), ("serial", c_ulong), ("send_event", c_int), ("display", c_void_p),
                ("window", c_ulong), ("root", c_ulong), ("subwindow", c_ulong), ("time", c_ulong),
                ("x", c_int), ("y", c_int), ("x_root", c_int), ("y_root", c_int), ("mode", c_int),
                ("detail", c_int), ("same_screen", c_int), ("focus", c_int), ("state", c_uint)]


class XEvent(Union):
    _fields_ = [("type", c_int), ("xcrossing", XCrossingEvent), ("pad", c_long * 24)]


class XClassHint(Structure):
    _fields_ = [("res_name", c_char_p), ("res_class", c_char_p)]


X.XCreateWindow.restype = c_ulong
X.XCreateWindow.argtypes = [c_void_p, c_ulong, c_int, c_int, c_uint, c_uint, c_uint, c_int, c_uint,
                            c_void_p, c_ulong, POINTER(XSetWindowAttributes)]
X.XSetClassHint.argtypes = [c_void_p, c_ulong, POINTER(XClassHint)]
X.XMapRaised.argtypes = [c_void_p, c_ulong]
X.XPending.argtypes = [c_void_p]
X.XNextEvent.argtypes = [c_void_p, POINTER(XEvent)]
X.XGrabKeyboard.argtypes = [c_void_p, c_ulong, c_int, c_int, c_int, c_ulong]
X.XUngrabKeyboard.argtypes = [c_void_p, c_ulong]
X.XFlush.argtypes = [c_void_p]

ENTER, LEAVE, NOTIFY_NORMAL = 7, 8, 0
ENTER_MASK, LEAVE_MASK = 1 << 4, 1 << 5
CW_OVERRIDE_REDIRECT, CW_EVENT_MASK = 1 << 9, 1 << 11
GRAB_ASYNC = 1


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=os.environ.get("DISPLAY", ""))
    ap.add_argument("--class", dest="klass", default="Horizon-client")
    ap.add_argument("--log", required=True)
    ap.add_argument("--run-seconds", type=float, default=20.0)
    ap.add_argument("--managed", action="store_true",
                    help="a normal window the window manager reparents into a frame, as the real "
                         "Horizon window is under openbox, instead of an override-redirect one")
    args = ap.parse_args()

    d = c_void_p(X.XOpenDisplay(args.display.encode() or None))
    if not d.value:
        sys.exit("cannot open display")
    root = X.XDefaultRootWindow(d)
    scr = X.XDefaultScreen(d)
    a = XSetWindowAttributes()
    a.override_redirect = 0 if args.managed else 1
    a.event_mask = ENTER_MASK | LEAVE_MASK
    klass = 1 if args.managed else 2  # InputOutput (framed by the WM) or InputOnly
    win = X.XCreateWindow(d, root, 0, 0, X.XDisplayWidth(d, scr), X.XDisplayHeight(d, scr), 0, 0, klass,
                          None, CW_OVERRIDE_REDIRECT | CW_EVENT_MASK, byref(a))
    hint = XClassHint(b"fake-grab", args.klass.encode())
    X.XSetClassHint(d, win, byref(hint))
    X.XMapRaised(d, win)
    X.XFlush(d)

    ev = XEvent()
    deadline = time.monotonic() + args.run_seconds
    while time.monotonic() < deadline:
        while X.XPending(d):
            X.XNextEvent(d, byref(ev))
            c = ev.xcrossing
            if c.send_event or c.mode != NOTIFY_NORMAL:
                continue
            if ev.type == ENTER:
                X.XGrabKeyboard(d, win, 1, GRAB_ASYNC, GRAB_ASYNC, 0)
            elif ev.type == LEAVE:
                X.XUngrabKeyboard(d, 0)
                with open(args.log, "a") as f:
                    f.write("leave\n")
            X.XFlush(d)
        time.sleep(0.005)
    return 0


if __name__ == "__main__":
    sys.exit(main())
