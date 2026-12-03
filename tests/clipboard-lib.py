"""ctypes/libX11 helpers shared by the clipboard test harness.

Deliberately NOT imported by horizon-clipboard-relay: the relay ships in the image and has to
stand alone as one file. The small duplication between the two is intentional; this library
exists so the three test scripts share one implementation.

The image ships Python 3.9, so no PEP 604 annotations at runtime.
"""
from __future__ import annotations

import ctypes
import ctypes.util
import time
from ctypes import POINTER, byref, c_char_p, c_int, c_long, c_ubyte, c_ulong, c_void_p

Atom = c_ulong
Window = c_ulong

# X event types and masks we use
PropertyNotify = 28
SelectionClear = 29
SelectionRequest = 30
SelectionNotify = 31
PropertyNewValue = 0
PropertyDelete = 1
PropertyChangeMask = 1 << 22
PropModeReplace = 0

XA_ATOM = 4
XA_INTEGER = 19
XA_STRING = 31


class XSelectionEvent(ctypes.Structure):
    _fields_ = [
        ("type", c_int), ("serial", c_ulong), ("send_event", c_int), ("display", c_void_p),
        ("requestor", Window), ("selection", Atom), ("target", Atom), ("property", Atom),
        ("time", c_ulong),
    ]


class XSelectionRequestEvent(ctypes.Structure):
    _fields_ = [
        ("type", c_int), ("serial", c_ulong), ("send_event", c_int), ("display", c_void_p),
        ("owner", Window), ("requestor", Window), ("selection", Atom), ("target", Atom),
        ("property", Atom), ("time", c_ulong),
    ]


class XSelectionClearEvent(ctypes.Structure):
    _fields_ = [
        ("type", c_int), ("serial", c_ulong), ("send_event", c_int), ("display", c_void_p),
        ("window", Window), ("selection", Atom), ("time", c_ulong),
    ]


class XPropertyEvent(ctypes.Structure):
    _fields_ = [
        ("type", c_int), ("serial", c_ulong), ("send_event", c_int), ("display", c_void_p),
        ("window", Window), ("atom", Atom), ("time", c_ulong), ("state", c_int),
    ]


class XEvent(ctypes.Union):
    _fields_ = [
        ("type", c_int),
        ("xselection", XSelectionEvent),
        ("xselectionrequest", XSelectionRequestEvent),
        ("xselectionclear", XSelectionClearEvent),
        ("xproperty", XPropertyEvent),
        ("pad", c_long * 24),
    ]


def _load() -> ctypes.CDLL:
    lib = ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")
    lib.XOpenDisplay.argtypes = [c_char_p]
    lib.XOpenDisplay.restype = c_void_p
    lib.XCloseDisplay.argtypes = [c_void_p]
    lib.XInternAtom.argtypes = [c_void_p, c_char_p, c_int]
    lib.XInternAtom.restype = Atom
    lib.XGetAtomName.argtypes = [c_void_p, Atom]
    lib.XGetAtomName.restype = c_void_p
    lib.XDefaultRootWindow.argtypes = [c_void_p]
    lib.XDefaultRootWindow.restype = Window
    lib.XCreateSimpleWindow.argtypes = [c_void_p, Window, c_int, c_int, c_int, c_int, c_int,
                                        c_ulong, c_ulong]
    lib.XCreateSimpleWindow.restype = Window
    lib.XStoreName.argtypes = [c_void_p, Window, c_char_p]
    lib.XFetchName.argtypes = [c_void_p, Window, POINTER(c_void_p)]
    lib.XFetchName.restype = c_int
    lib.XGetSelectionOwner.argtypes = [c_void_p, Atom]
    lib.XGetSelectionOwner.restype = Window
    lib.XSetSelectionOwner.argtypes = [c_void_p, Atom, Window, c_ulong]
    lib.XConvertSelection.argtypes = [c_void_p, Atom, Atom, Atom, Window, c_ulong]
    lib.XGetWindowProperty.argtypes = [c_void_p, Window, Atom, c_long, c_long, c_int, Atom,
                                       POINTER(Atom), POINTER(c_int), POINTER(c_ulong),
                                       POINTER(c_ulong), POINTER(POINTER(c_ubyte))]
    lib.XGetWindowProperty.restype = c_int
    lib.XChangeProperty.argtypes = [c_void_p, Window, Atom, Atom, c_int, c_int, c_void_p, c_int]
    lib.XDeleteProperty.argtypes = [c_void_p, Window, Atom]
    lib.XSelectInput.argtypes = [c_void_p, Window, c_long]
    lib.XSendEvent.argtypes = [c_void_p, Window, c_int, c_long, POINTER(XEvent)]
    lib.XNextEvent.argtypes = [c_void_p, POINTER(XEvent)]
    lib.XPending.argtypes = [c_void_p]
    lib.XPending.restype = c_int
    lib.XFlush.argtypes = [c_void_p]
    lib.XSync.argtypes = [c_void_p, c_int]
    lib.XFree.argtypes = [c_void_p]
    lib.XMapWindow.argtypes = [c_void_p, Window]
    return lib


X = _load()

_ERRORS: list = []
_HANDLER_T = ctypes.CFUNCTYPE(c_int, c_void_p, c_void_p)


def _on_error(_d, _e):
    """Record and ignore. A selection owner can vanish between two calls, and Xlib's default
    handler would take the process down with it."""
    _ERRORS.append(1)
    return 0


_ERROR_HANDLER = _HANDLER_T(_on_error)
X.XSetErrorHandler(_ERROR_HANDLER)


def open_display(name: str) -> ctypes.c_void_p:
    d = X.XOpenDisplay(name.encode() if name else None)
    if not d:
        raise RuntimeError("cannot open display %r" % (name,))
    return c_void_p(d)


def atom(d, name: str) -> int:
    return int(X.XInternAtom(d, name.encode(), 0))


def atom_name(d, a: int) -> str:
    p = X.XGetAtomName(d, Atom(a))
    if not p:
        return "?"
    try:
        return ctypes.cast(p, c_char_p).value.decode("utf-8", "replace")
    finally:
        X.XFree(p)


def make_window(d, mapped: bool = False) -> int:
    """A 1x1 window to own selections from and to receive conversions on."""
    w = X.XCreateSimpleWindow(d, X.XDefaultRootWindow(d), -10, -10, 1, 1, 0, 0, 0)
    X.XSelectInput(d, Window(w), c_long(PropertyChangeMask))
    if mapped:
        X.XMapWindow(d, Window(w))
    X.XFlush(d)
    return int(w)


def set_name(d, win: int, name: str) -> None:
    X.XStoreName(d, Window(win), name.encode())
    X.XFlush(d)


def selection_owner(d, sel: str = "CLIPBOARD") -> "tuple[int, str | None]":
    w = int(X.XGetSelectionOwner(d, Atom(atom(d, sel))))
    if not w:
        return (0, None)
    p = c_void_p()
    if X.XFetchName(d, Window(w), byref(p)) and p:
        try:
            return (w, ctypes.cast(p, c_char_p).value.decode("utf-8", "replace"))
        finally:
            X.XFree(p)
    return (w, None)


def _get_prop(d, win: int, prop: int, delete: int = 0, length: int = 0):
    """(type, format, bytes, bytes_after). `bytes` is the raw property data; for format 32 the
    server hands back C longs, which is why callers of 32-bit properties go through _prop_longs."""
    atype, afmt = Atom(0), c_int(0)
    nitems, after = c_ulong(0), c_ulong(0)
    data = POINTER(c_ubyte)()
    r = X.XGetWindowProperty(d, Window(win), Atom(prop), c_long(0), c_long(length), c_int(delete),
                             Atom(0), byref(atype), byref(afmt), byref(nitems), byref(after),
                             byref(data))
    if r != 0:
        return (0, 0, b"", 0)
    try:
        if not data or nitems.value == 0:
            return (int(atype.value), int(afmt.value), b"", int(after.value))
        if afmt.value == 8:
            width = 1
        elif afmt.value == 16:
            width = 2
        else:
            width = ctypes.sizeof(c_long)
        raw = ctypes.string_at(data, nitems.value * width)
        return (int(atype.value), int(afmt.value), raw, int(after.value))
    finally:
        if data:
            X.XFree(data)


def _prop_longs(raw: bytes) -> "list[int]":
    n = len(raw) // ctypes.sizeof(c_long)
    arr = (c_long * n).from_buffer_copy(raw[: n * ctypes.sizeof(c_long)])
    return [int(v) for v in arr]


def _await_notify(d, win: int, sel_atom: int, deadline: float):
    """The SelectionNotify answering our conversion, or None on timeout/refusal."""
    ev = XEvent()
    while time.monotonic() < deadline:
        if X.XPending(d):
            X.XNextEvent(d, byref(ev))
            if (ev.type == SelectionNotify and int(ev.xselection.requestor) == win
                    and int(ev.xselection.selection) == sel_atom):
                return int(ev.xselection.property)
            continue
        time.sleep(0.002)
    return None


def _read_incr(d, win: int, prop: int, deadline: float):
    """Accumulate INCR chunks until a zero-length one arrives. Deleting the property is what asks
    the owner for the next chunk, so the read and the delete have to be the same call."""
    X.XDeleteProperty(d, Window(win), Atom(prop))
    X.XFlush(d)
    chunks = []
    ev = XEvent()
    while time.monotonic() < deadline:
        if X.XPending(d):
            X.XNextEvent(d, byref(ev))
            if (ev.type == PropertyNotify and int(ev.xproperty.window) == win
                    and int(ev.xproperty.atom) == prop
                    and ev.xproperty.state == PropertyNewValue):
                _, _, chunk, _ = _get_prop(d, win, prop, delete=1, length=0x3FFFFFF)
                X.XFlush(d)
                if not chunk:
                    return b"".join(chunks)
                chunks.append(chunk)
            continue
        time.sleep(0.002)
    return None


def _convert(d, win: int, sel: str, target: str, timeout: float):
    """Convert `sel` to `target` into a scratch property on `win`; returns (type, format, bytes)."""
    sel_atom = atom(d, sel)
    prop = atom(d, "_CLIPLIB_" + target.replace("/", "_").replace(";", "_").replace("=", "_"))
    X.XSelectInput(d, Window(win), c_long(PropertyChangeMask))
    X.XDeleteProperty(d, Window(win), Atom(prop))
    X.XConvertSelection(d, Atom(sel_atom), Atom(atom(d, target)), Atom(prop), Window(win),
                        c_ulong(0))
    X.XFlush(d)
    deadline = time.monotonic() + timeout
    answered = _await_notify(d, win, sel_atom, deadline)
    if not answered:
        return None
    atype, afmt, _, after = _get_prop(d, win, prop, length=0)
    if atype == atom(d, "INCR"):
        raw = _read_incr(d, win, prop, deadline)
        return None if raw is None else (atype, 8, raw)
    atype, afmt, raw, _ = _get_prop(d, win, prop, delete=1, length=(after >> 2) + 2)
    return (atype, afmt, raw)


def selection_targets(d, win: int, sel: str = "CLIPBOARD", timeout: float = 1.0) -> "list[str]":
    got = _convert(d, win, sel, "TARGETS", timeout)
    if not got:
        return []
    atype, afmt, raw = got
    if atype != XA_ATOM or afmt != 32:
        return []
    return [atom_name(d, a) for a in _prop_longs(raw) if a]


def selection_text(d, win: int, sel: str = "CLIPBOARD", timeout: float = 2.0) -> "str | None":
    got = _convert(d, win, sel, "UTF8_STRING", timeout)
    if not got:
        return None
    _, _, raw = got
    return raw.decode("utf-8", "replace")
