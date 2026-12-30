# MIDIVERSE 3.0.17 — native iOS / iPadOS

3.0.17 adds three native, offline tools: the original-note editor (pitch, duration, velocity, hand, delete, undo and corrected MIDI export; orange marks are weaker raw model evidence, not probabilities); guided USB/Bluetooth MIDI practice and on-screen keys (wait for the current chord, track mistakes and repeat the hardest passage); and a private on-device Music Library with saved original audio, karaoke, sheet/MIDI originals, exact canonical performance, arrangements and practice playhead. Save a piece from Studio or Piano and reopen it from the folder menu. The app does not upload your music.

Run `bash Scripts/check-editor.sh`, `bash Scripts/check-library.sh` and the `PracticeTests` command in the iOS build workflow for synthetic note, local storage and MIDI message regressions.

3.0.13 adds a direct offline vector notation reader for supported PDF scores with embedded SMuFL symbols. Positions of noteheads, clefs, stems, beams, flags, rests, accidentals and meter are decoded against the drawn staves; both hands must agree with the written bar durations. Optical recognition remains for photographs and unsupported layouts, with stronger rejection of inconsistent results. Complex phrasing and expression still require review.

3.0.12 additionally reduces the falling-note display from 162 to 132 points, retaining the 90-point keyboard and the same time horizon. The combined window is 55 points shorter than 3.0.8, and only the two outermost white keys omit their note labels; no audio-engine changes.

3.0.9 removes the accent dots from both page headings, renames the Studio eyebrow to YOUR PRIVATE, and reduces the keyboard height from 115 to 90 points without changing the falling-note preview horizon or transcription engine.

3.0.8 adds the optional on-device Dettato evidence repair transformer for source-associated note durations. Each proposed edit also has to pass a direct acoustic pitch-energy check. It does not insert, remove, repitch or retime note starts. A memory guard and error fallback preserve the existing path on lower-memory devices.

3.0.7 makes the floating bar more compact (300 by 59 points), uses a single responsive 0.24-second selection capsule translation with subtle native selection feedback, and avoids unnecessary audio stops on idle tab changes.

3.0.6 fixes source range edits with a single Done commit and independent endpoint bounds, automatically selects the full time value on focus, and anchors the navigation and fades while the keyboard is presented.

3.0.5 adds a smooth top-edge fade on the piano roll so notes emerge from the black backdrop, without changing note timing or keyboard geometry.

3.0.4 removes the Studio subtitle and places the existing import actions in fixed order: Open MIDI, Open Photos, Open Files.

3.0.3 introduces the selected tall asymmetrical glass waveform icon and coordinated periwinkle-blue and lavender interface accents. Alternative icon concepts and the previous app icon are archived in the project's icons/ directory (not bundled in the app).

3.0.2 uses a pure black background and matching black-tinted native progressive material fades above and below the content. Native Liquid Glass controls remain unchanged. No audio or model changes.

Fully native SwiftUI interface. AVFoundation handles file import, video audio extraction, preview, WAV export and concert grand playback. Native ONNX Runtime runs the same bundled UVR-MDX-NET-Voc_FT, Dettato, Transkun, Basic Pitch and independent high-resolution piano models, with Swift signal-processing and source-only note validation. Native MIDI parsing/export, hand assignment, source-only arrangements and local rhythm analysis. No WebKit, JavaScript, WebAssembly, localhost HTTP server, internet access or paid API.

Build: open TAAW.xcodeproj in Xcode, use iOS SDK 27.3 and select your signing team for device install, or run Scripts/build-unsigned-ipa.sh for an unsigned IPA. The app is for iOS 17+ with iOS 27 Liquid Glass and Music Understanding where available.

### Sheet music import (3.0.12)
Files accepts PDF/images and Photos accepts images as well as videos. Printed piano scores are processed locally by SMT++ (MIT) with staff-system detection. Original playback respects recognized notes, rests, chords, ties, meter, repeats and hand/staff assignment. A separate native Vision/SMuFL pass recognizes explicit metronome marks and common engraved pedal, dynamics and fermata indications when reliable bar geometry is available. Sheet OCR remains a draft: compare against the score; difficult scans, performance signs, handwritten scores, advanced repeat/endings and complex engraving may be missed. Uncertain notation is not filled with invented notes. If no explicit tempo is recognized, use 120 BPM (practice speed remains adjustable).
Run `Scripts/check-sheet.sh` for actual-model token parsing, multiple systems, rhythm, ties, MIDI, pedal and tempo regression tests.

Run `Scripts/check-sheet-glyphs.sh` to verify the engraved pedal down/up, mf and fermata templates and no false marks on a clean second system.

### Sheet import reliability (3.0.12)
Staff detection now accommodates lightly engraved lines. Recognition removes blank page margins, retries with strengthened contrast, isolates each inference context, and uses bounded input dimensions. The decoder first attempts strict parsing and only recovers explicitly recognized note pitches and durations when both strict reads fail. Partial or uncertain results are disclosed with the affected page/system rather than discarding the entire file. Added decoder regression cases for timing mismatch and truncated notation.
The updated recognizer includes an independent Apache-2.0 Polyphonic-TrOMR staff model. When two staves are clearly detected, it reads each hand separately and aligns the observed measures, using SMT++ if the staff readings are ambiguous. This avoids the full-page model's long decoding on some cropped systems. Note ties and uncommon marks may still need review.

### Cloud build (free standard GitHub Actions runner)
Open **Actions → Build Midiverse unsigned IPA → Run workflow**. The workflow checks the iOS 27.3 SDK, fetches the exact licensed high-resolution piano model, executes native command-line regression tests, and builds for physical iPhone/iPad hardware without a simulator. It verifies the complete app bundle and uploads `Midiverse.ipa` and its SHA-256 checksum for one day. The publish workflow verifies the IPA, updates the single rolling release and removes older test downloads only after the replacement is ready. [Download the latest IPA](https://github.com/neevmaa/Midverse/releases/latest/download/Midiverse.ipa). Sign the unsigned IPA using your own authorized signing identity before installation. No signing keys or provisioning profiles belong in this repository.

For a local checkout, first run `bash Scripts/fetch-build-assets.sh`. The large piano model is fetched from its pinned upstream CC BY 4.0 ONNX export and checked against its original SHA-256; all bundled resources are checked by the build workflow. Third-party license and attribution notices are in `TAAW/NativeAssets` and `TAAW/Vendor`. No license is granted for the app's own source or branding merely by making the repository public.

## Contribute & Support

Thoughtful feedback, bug reports and improvements help this project grow. If you enjoy the app and would like to support its continued development, you can buy NIMA a coffee.

[![Support NIMA](docs/donate.svg)](https://buymeacoffee.com/flyapp)
