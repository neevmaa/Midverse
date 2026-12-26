#!/usr/bin/env python3
"""Verify the built app is a complete native, unsigned device build."""
import hashlib, json, pathlib, plistlib, subprocess, sys
root=pathlib.Path(__file__).resolve().parents[1]
app=pathlib.Path(sys.argv[1])
manifest=json.loads((root/"Scripts/offline-assets.sha256.json").read_text())
source=plistlib.loads((root/"TAAW/Info.plist").read_bytes())
actual=plistlib.loads((app/"Info.plist").read_bytes())
for key in ("CFBundleDisplayName","CFBundleVersion","CFBundleShortVersionString"):
    assert actual[key]==source[key],(key,actual[key],source[key])
binary=app/actual["CFBundleExecutable"]
assert subprocess.check_output(["lipo","-archs",str(binary)],text=True).strip()=="arm64"
assert "WebKit.framework" not in subprocess.check_output(["otool","-L",str(binary)],text=True)
for name,expected in manifest.items():
    h=hashlib.sha256()
    with (app/"NativeAssets"/name).open("rb") as f:
        for chunk in iter(lambda:f.read(1048576),b""): h.update(chunk)
    assert h.hexdigest()==expected,name
print(f"Verified {actual['CFBundleDisplayName']} {actual['CFBundleShortVersionString']} ({actual['CFBundleVersion']}), arm64, {len(manifest)} offline assets.")
