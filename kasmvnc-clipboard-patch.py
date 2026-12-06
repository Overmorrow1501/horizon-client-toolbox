#!/usr/bin/env python3
"""Patch KasmVNC 1.5.2's web client so a clipboard write the browser refused is not lost.

KasmVNC writes the server's clipboard to the browser once, and a Chromium tab that is not focused
refuses (`Document is not focused`). The text was then dropped, and on the next click in the tab
the page sent the host's clipboard up - overwriting the copy in the VDI as well. Patched:

- a refused write is kept as pending;
- when the tab regains focus, the page reads the host clipboard. If it is still what the page last
  knew was there (the user copied nothing on the host meanwhile), the pending value is written to
  the host and nothing is sent up. Otherwise the host's newer copy is sent up, as before.

Edits are exact string replacements on the minified bundle. Every anchor must occur exactly once,
or nothing is written and the script exits 1 naming the anchor: a KasmVNC upgrade must fail the
image build, not ship a half-patched page.

Usage: kasmvnc-clipboard-patch.py BUNDLE.js | --anchors
"""
from __future__ import annotations

import sys

# (name, find, replace). `In` is the bundle's string/byte hash, `Ve` its error logger.
EDITS = [
    ("reset",
     'this._clipHash=0,this._mouseLastScreenIndex===0?',
     'this._htbHost=this._clipHash||this._htbHost,this._clipHash=0,this._mouseLastScreenIndex===0?'),
    ("write-ok",
     'navigator.clipboard.write([new ClipboardItem(e)]).then(()=>{t&&(this._clipHash=In(t))}',
     'navigator.clipboard.write([new ClipboardItem(e)]).then(()=>{this._htbPending=null,t&&(this._clipHash=In(t))}'),
    ("write-fail",
     'r=>{Ve("Error writing to client clipboard: "+r),',
     'r=>{Ve("Error writing to client clipboard: "+r),this._htbPending={e:e,t:t},'),
    ("text-ok",
     'navigator.clipboard.writeText(t).then(()=>{this._clipHash=In(t)}',
     'navigator.clipboard.writeText(t).then(()=>{this._htbPending=null,this._clipHash=In(t)}'),
    ("check",
     'checkLocalClipboard(){',
     '_htbResolve(){const p=this._htbPending;if(!p||this._htbBusy)return;this._htbBusy=!0,'
     'this._resendClipboardNextUserDrivenEvent=!1,navigator.clipboard.readText().then(s=>s,()=>null)'
     '.then(s=>{if(this._htbPending!==p)return;this._htbPending=null;s!==null&&In(s)===this._htbHost?'
     'this._write_binary_clipboard(p.e,p.t):(this._resendClipboardNextUserDrivenEvent=!0,'
     'this.checkLocalClipboard())}).finally(()=>{this._htbBusy=!1})}'
     'checkLocalClipboard(){if(this._htbPending){this._htbResolve();return}'),
    ("focus",
     '_handleFocusChange(e){',
     '_handleFocusChange(e){e.type=="focus"&&this._htbPending&&setTimeout(()=>this._htbResolve(),0);'),
]


def main(argv: "list[str]") -> int:
    if argv == ["--anchors"]:
        for _, find, _ in EDITS:
            print(find)
        return 0
    if len(argv) != 1:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    path = argv[0]
    with open(path, encoding="utf-8") as f:
        src = f.read()
    if "_htbPending" in src:
        # Some replacements contain their own anchor, so a second run would not trip on all of them.
        print("%s: already patched, not patching again" % path, file=sys.stderr)
        return 1
    bad = [(name, src.count(find)) for name, find, _ in EDITS if src.count(find) != 1]
    for name, n in bad:
        print("anchor %s: found %d times, expected 1" % (name, n), file=sys.stderr)
    if bad:
        print("%s: not patched" % path, file=sys.stderr)
        return 1
    for _, find, replace in EDITS:
        src = src.replace(find, replace, 1)
    with open(path, "w", encoding="utf-8") as f:
        f.write(src)
    print("%s: patched %d anchors" % (path, len(EDITS)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
