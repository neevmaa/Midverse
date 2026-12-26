#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -o "$tmp/editor-test" "$root/Scripts/SheetTests/SheetStubs.swift" "$root/TAAW/NativeMIDI.swift" "$root/TAAW/NativeNoteEditor.swift" "$root/Scripts/EditorTests/EditorTest.swift"
"$tmp/editor-test"

