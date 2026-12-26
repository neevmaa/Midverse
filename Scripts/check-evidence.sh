#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
{ printf 'import Foundation\n'; sed -n '/^\/\/ Derived numerical feature definitions from Dettato/,$p' "$root/TAAW/NativeInference.swift"; } > "$tmp/NativeEvidence.swift"
swiftc -o "$tmp/test-evidence" "$root/Scripts/EvidenceTests/FeatureStubs.swift" "$tmp/NativeEvidence.swift" "$root/Scripts/EvidenceTests/FeatureTest.swift"
"$tmp/test-evidence" "$root/Scripts/EvidenceTests/feature-fixture.json"
