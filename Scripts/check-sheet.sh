#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Use the production MIDI implementation and only stand-ins for unrelated audio types.
swiftc -o "$tmp/sheet-test" "$root/Scripts/SheetTests/SheetStubs.swift" "$root/TAAW/NativeMIDI.swift" "$root/TAAW/NativeSheetScore.swift" "$root/Scripts/SheetTests/SheetTest.swift"
"$tmp/sheet-test"
