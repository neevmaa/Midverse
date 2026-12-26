#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
font="$root/TAAW/NativeAssets/sheet/Bravura.otf"
swift "$root/Scripts/SheetTests/GlyphFixture.swift" "$font" "$tmp/fixture.png"
python3 - "$root" "$tmp" "$font" <<'PY'
import sys,pathlib,json
root,tmp,font=sys.argv[1:]
s=(pathlib.Path(root)/"TAAW/NativeSheetReader.swift").read_text()
r=s[s.index("private struct SheetRaster"):s.index("enum NativeSheetReader")]
g=s[s.index("private enum SheetGlyphScanner"):]
g=g.replace('Bundle.main.url(forResource:"Bravura",withExtension:"otf",subdirectory:"NativeAssets/sheet")','Optional(URL(fileURLWithPath:'+json.dumps(font)+'))')
assertions=(pathlib.Path(root)/"Scripts/SheetTests/GlyphAssertions.txt").read_text()
(pathlib.Path(tmp)/"test.swift").write_text("import Foundation\nimport CoreGraphics\nimport CoreText\nimport ImageIO\nenum SheetReadError:Error{case message(String)}\n"+r+g+assertions)
PY
swift "$tmp/test.swift" "$tmp/fixture.png"
