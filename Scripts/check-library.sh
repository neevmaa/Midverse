#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -o "$tmp/library-test" "$root/Scripts/SheetTests/SheetStubs.swift" "$root/TAAW/NativeMIDI.swift" "$root/TAAW/NativeMusicLibrary.swift" "$root/Scripts/LibraryTests/LibraryTest.swift"
"$tmp/library-test"
