#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
model=TAAW/NativeAssets/precision/piano_note_pedal.onnx
sha=cb715b94afb73676a994e879e406d158201a0d4e89c8f1e094bcf82bc546f0a2
if [[ -f "$model" ]] && printf '%s  %s\n' "$sha" "$model" | shasum -a 256 -c -; then exit 0; fi
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
curl --fail --location --retry 3 --max-time 300 "https://huggingface.co/leejsool/dsmuse-models/resolve/d592f33075d1bd9bc3301033e364ea6289e87e2a/piano_note_pedal.onnx" -o "$tmp"
printf '%s  %s\n' "$sha" "$tmp" | shasum -a 256 -c -
mv "$tmp" "$model"
