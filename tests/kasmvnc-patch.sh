#!/usr/bin/env bash
# Checks kasmvnc-clipboard-patch.py on synthetic bundles (runs on the host, needs python3): ./tests/kasmvnc-patch.sh
# The patch edits KasmVNC's minified page by exact string match. What must hold: it applies when
# every anchor is there exactly once, and otherwise it fails loudly and leaves the file untouched -
# a KasmVNC upgrade must break the image build, never ship a half-patched page.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PATCH=$(dirname "$HERE")/kasmvnc-clipboard-patch.py
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mapfile -t anchors < <(python3 "$PATCH" --anchors)
(( ${#anchors[@]} == 6 )) || fail "expected 6 anchors, got ${#anchors[@]}"

# every anchor once: applies, and the page carries the new code
f="$T/ok.js"; printf 'x;' > "$f"; printf '%s;' "${anchors[@]}" >> "$f"
python3 "$PATCH" "$f" > "$T/out" 2>&1 || fail "patch refused a bundle with every anchor once: $(cat "$T/out")"
for marker in _htbPending _htbHost _htbResolve; do
    grep -q "$marker" "$f" || fail "patched bundle lacks $marker"
done

# patching twice fails: the anchors are gone, so a re-run cannot double-apply
cp "$f" "$T/twice.before"
! python3 "$PATCH" "$f" > "$T/out" 2>&1 || fail "patch applied twice"
grep -q 'already patched' "$T/out" || fail "second run did not say it was already patched: $(cat "$T/out")"
cmp -s "$f" "$T/twice.before" || fail "a failed run modified the file"

# an anchor found twice fails, naming it, and leaves the file byte-identical
g="$T/dup.js"; printf '%s;' "${anchors[@]}" "${anchors[0]}" > "$g"
cp "$g" "$T/dup.before"
! python3 "$PATCH" "$g" > "$T/out" 2>&1 || fail "patch accepted a duplicated anchor"
grep -q 'anchor reset: found 2 times, expected 1' "$T/out" || fail "duplicate not reported: $(cat "$T/out")"
cmp -s "$g" "$T/dup.before" || fail "a failed run modified the file"

# a later anchor missing fails too, even though the earlier ones matched
h="$T/missing.js"; printf '%s;' "${anchors[@]:0:5}" > "$h"
cp "$h" "$T/missing.before"
! python3 "$PATCH" "$h" > "$T/out" 2>&1 || fail "patch accepted a bundle missing an anchor"
cmp -s "$h" "$T/missing.before" || fail "a failed run modified the file"

echo OK
