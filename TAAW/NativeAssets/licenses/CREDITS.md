# Midiverse — third-party credits

Native on-device iOS music studio. All imported recordings remain on the device.

## Credits
- web-audio-separation (MIT), https://github.com/incidentist/web-audio-separation — reference implementation for the native vocal separation path.
- UVR MDX-NET Voc_FT: Ultimate Vocal Remover model by UVR developers, https://github.com/Anjok07/ultimatevocalremovergui ; binary source: https://huggingface.co/Blane187/all_public_uvr_models/resolve/main/UVR-MDX-NET-Voc_FT.onnx
- Spotify Basic Pitch (Apache 2.0), https://github.com/spotify/basic-pitch-ts
- ONNX Runtime (MIT), https://github.com/microsoft/onnxruntime
- TensorFlow.js (Apache 2.0), https://github.com/tensorflow/tfjs
- @tonejs/midi (MIT), https://github.com/Tonejs/Midi
- Salamander Grand Piano by Alexander Holm, CC BY 3.0 (embedded note samples).

## Detailed solo-piano model
Transkun V2 (MIT, Yujia Yan, Frank Cwitkowitz and Zhiyao Duan), model source:
https://github.com/Yujia-Yan/Transkun
ONNX export: https://huggingface.co/TuesdayCrowd/transkun-onnx
Frontend and interval-decoding reference: https://github.com/TuesdayCrowd/audio-claudio (Unlicense).
The piano model analyzes polyphonic notes, velocities, offsets and pedal on the device.
The general-instrument engine remains Basic Pitch. The trained 16-second windows and 8-second overlaps keep acoustic context;
transcription is an estimate and may need corrections. Larger model, slower on mobile.

## Independent piano difficulty voicings
Each level starts from the full source transcription. Voice-leading and hand-span controls can change the octave or hand of an existing note, align close chord attacks, and shorten releases. Original is never modified. No missing material or new musical attacks are generated.
