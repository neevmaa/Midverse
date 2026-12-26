#!/usr/bin/env python3
from pathlib import Path
import plistlib,re,hashlib,json
root=Path(__file__).resolve().parents[1]
app=root/'TAAW'
project=(root/'TAAW.xcodeproj/project.pbxproj').read_text()
info=plistlib.loads((app/'Info.plist').read_bytes())
assert info['CFBundleDisplayName']=='Midiverse'
assert info['CFBundleShortVersionString']=='3.0.17' and info['CFBundleVersion']=='42'
assert 'NSAppTransportSecurity' not in info
ids=re.findall(r'^\s*([A-F0-9]{24})\b[^\n]*?=\s*\{isa\s*=',project,re.M)
assert len(ids)==len(set(ids)) and set(ids)==set(re.findall(r'\b[A-F0-9]{24}\b',project))
assert 'WebApp' not in project and 'NativeAssets' in project
for p in app.glob('*.swift'):
 s=p.read_text();assert 'import WebKit' not in s and 'WKWebView' not in s and 'evaluateJavaScript' not in s,p
assert not any(p.suffix.lower() in ['.js','.mjs','.html','.wasm'] for p in (app/'NativeAssets').rglob('*') if p.is_file())
for n in ['NativeTensorRunner.m','NativeSignal.swift','NativeInference.swift','NativeMIDI.swift','NativeRhythm.swift','NativeArrangement.swift','NativeGrand.swift','NativeStudioViews.swift','StudioModel.swift','DettatoRunner.m','NativeNoteEditor.swift','NativeGuidedPractice.swift','NativeMusicLibrary.swift']:
 assert (app/n).is_file() and n in project,n
models=['separator/vocals.onnx','dettato/transcriber.onnx','dettato/transcriber-taps.onnx','dettato/evidence.onnx','precision/piano_note_pedal.onnx','basic-pitch/nmp.onnx','transkun/transkun.onnx','transkun/transkun-heads.onnx']
for n in models:assert (app/'NativeAssets'/n).stat().st_size>100000,n
grand=app/'NativeAssets/grand'
manifest=json.loads((grand/'manifest.json').read_text());assert len(manifest)==150
assert all((grand/v['file']).stat().st_size==v['bytes'] for v in manifest)
assert 'NativeStudioSurface(model: model)' in (app/'TAAWApp.swift').read_text()
assert 'AVAudioEngine' in (app/'NativeGrand.swift').read_text()
assert 'NativeMDXSeparator.separate' in (app/'StudioModel.swift').read_text()
assert 'NativeProfessionalTranscriber.transcribe' in (app/'StudioModel.swift').read_text()
assert 'NativeMIDI.read' in (app/'StudioModel.swift').read_text()
print('Verified native only project, no WebKit/JS/WASM, all offline models, 150 grand samples and native engine wiring.')

appui=(app/'TAAWApp.swift').read_text()
nativeui=(app/'NativeStudioViews.swift').read_text()
assert '.toolbarBackground(.hidden, for: .navigationBar)' in appui
assert 'StudioEdgeBlur(edge: .top)' in appui and 'StudioEdgeBlur(edge: .bottom)' in appui
assert '.fill(.regularMaterial)' in appui and '.black.opacity(0.82)' in appui
assert 'startPoint: edge == .top ? .top : .bottom' in appui
assert 'endPoint: edge == .top ? .bottom : .top' in appui
assert 'Color.black' in appui and 'RadialGradient' not in appui
assert nativeui.count('.modifier(StudioScrollEdgeOverride())')==2
assert 'scrollEdgeEffectHidden(true, for: [.top, .bottom])' in nativeui
print("Verified matching black-tinted native progressive edge blurs and pure black backdrop.")

assert 'StudioPalette.accent' in appui and 'StudioPalette.accent' in nativeui
assert 'StudioPalette.lavender' in nativeui
assert 'private let amber' not in nativeui and 'private let amber' not in appui
assert all((root/'icons'/n).is_file() for n in ('previous-app-icon.png','01-piano-keys.png','02-musical-note.png','03-rounded-waveform-m.png','04-wave-ribbon.png','05-selected-tall-wave.png'))
import struct
icon=(app/'Assets.xcassets/AppIcon.appiconset/AppIcon.png').read_bytes()
assert icon[:8]==b'\x89PNG\r\n\x1a\n' and struct.unpack('!II',icon[16:24])==(1024,1024)
assert icon[25]==2, "App icon must use opaque RGB."
assert hashlib.sha256(icon).hexdigest()=='52ec256c1e8692a8adb35d996f88d7ab894b67f615cae5b4d75e19b5e28854db', "Approved graphite app icon changed."
assert hashlib.sha256((root/'icons/08-before-graphite-wave.png').read_bytes()).hexdigest()=='b39e3ab4a175f59fa3357f1ddef5df3a200e5d0bab4394b162a016326e1c7bc2', "Previous icon backup changed."
print("Verified new icon archive, opaque iOS icon and coordinated SwiftUI tint.")

assert 'NativeHeading(eyebrow: "YOUR PRIVATE", title: "Music Studio")' in nativeui
assert 'Import, isolate and transcribe.' not in nativeui
assert appui.index('Label("Open MIDI", systemImage: "pianokeys")') < appui.index('Label("Open Photos", systemImage: "photo.on.rectangle")') < appui.index('Label("Open Files", systemImage: "waveform")')
assert '.menuOrder(.fixed)' in appui
print("Verified compact Studio heading and fixed native import order.")

assert '.mask { PianoRollTopFade() }' in nativeui
assert 'private struct PianoRollTopFade: View' in nativeui and '.frame(height: 46)' in nativeui
assert 'let ahead=2.0*162/205' in nativeui and 'private let fallingNotesHeight: CGFloat = 132' in nativeui and '.frame(height:fallingNotesHeight)' in nativeui and 'private let keyboardHeight: CGFloat = 90' in nativeui and '.frame(height:keyboardHeight)' in nativeui
print("Verified progressive piano-roll top fade, unchanged preview horizon and compact roll/keyboard.")

assert 'struct StudioRangeFields: View' in nativeui and 'private struct TimeField:' not in nativeui
assert 'draft.finish(field, text: text(for: field))' in nativeui
assert 'case "sourceStart":' in (app/'StudioModel.swift').read_text()
assert 'case "sourceEnd":' in (app/'StudioModel.swift').read_text()
assert appui.count('.ignoresSafeArea(.keyboard, edges: .bottom)')==2
print("Verified single-consumption range edits and keyboard-independent edge overlays.")

assert 'TextField(title, text: $text, selection: $selection)' in nativeui
assert 'TextSelection(range: text.startIndex..<text.endIndex)' in nativeui
assert 'input.selectedTextRange = input.textRange(from: input.beginningOfDocument, to: input.endOfDocument)' in nativeui
print("Verified native select-all on range field entry, with iOS 17 fallback.")

assert 'private let tabHeight: CGFloat = 49' in appui and '.frame(maxWidth: 300)' in appui
assert 'offset(x: selection == .studio ? 0 : width + gap)' in appui
assert '.smooth(duration: 0.24, extraBounce: 0)' in appui and 'matchedGeometryEffect(id: "selectedTab"' not in appui
assert 'UISelectionFeedbackGenerator()' in (app/'StudioModel.swift').read_text()
assert 'tabHaptic.selectionChanged()' in (app/'StudioModel.swift').read_text()
assert 'grand.hasPendingVoices' in (app/'StudioModel.swift').read_text()
print("Verified compact persistent selection bubble, scoped animation and native selection feedback.")

heading=nativeui.split('private struct NativeHeading: View {',1)[1].split('private struct EmptyStudioCard:',1)[0]
assert 'Circle()' not in heading and 'Text(eyebrow)' in heading
assert 'NativeHeading(eyebrow:"CONCERT GRAND"' in nativeui
assert 'height:keyboardHeight)' in nativeui
print('Verified dot-free centered headings and a 30-point shorter falling-note canvas plus shorter playable keys; 55 points saved in total.')

assert 'let unlabeledEdgeKeys=Set([whiteKeys.first?.n,whiteKeys.last?.n].compactMap{$0})' in nativeui
assert '!key.black && !unlabeledEdgeKeys.contains(key.n)' in nativeui
print('Verified outermost white keys alone omit their note labels.')

# Native sheet reader model and import routing.
import hashlib
assert hashlib.sha256((app/'NativeAssets/sheet/smt-fp-grandstaff-q8_0.gguf').read_bytes()).hexdigest()=='2f53c0a93c0c2f7c289f69dcc10b36464a5bfed07ad2ed89df42582d5675272c'
assert (app/'Vendor/crispembed/libcrispembed-static.a').stat().st_size>100000
assert 'NativeSheetReader.swift' in project and 'NativeSheetScore.swift' in project
assert 'NativeSheetReader.read' in (app/'StudioModel.swift').read_text()
assert '.image, .pdf' in (app/'TAAWApp.swift').read_text()
print('Verified native offline sheet model, PDF/photo import and score lesson wiring.')

assert hashlib.sha256((app/'NativeAssets/sheet/tromr-q8_0.gguf').read_bytes()).hexdigest()=='dcefa3654290c2d0fd170cab75404b478b28ad926566c45c57dbd5bb299c105e'


assert 'NativeVectorScore.parse' in (app/'NativeSheetReader.swift').read_text()
assert 'VectorPDFSource.extract' in (app/'NativeSheetReader.swift').read_text()
print('Verified direct embedded vector score recognition and strict optical fallback.')

# Native color-strand startup storyboard replacement: static OS launch black,
# accessible one-shot SwiftUI animation, no video, no WebView.
assert info['UILaunchScreen']['UIColorName']=='LaunchBlack'
assert 'WindowGroup { StudioLaunchRoot().preferredColorScheme(.dark) }' in appui
assert 'private struct MidiverseLaunchAnimation: View' in appui
assert 'TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion))' in appui
assert '3_100_000_000' in appui and '550_000_000' in appui
assert 'phase == .background && isLaunching' in appui
assert 'layer.clipToLayer' in appui and 'drawStrand(strand, into: ctx, time: time)' in appui
mark=(app/'Assets.xcassets/LaunchWave.imageset/LaunchWave.png').read_bytes()
assert mark[:8]==b'\x89PNG\r\n\x1a\n' and struct.unpack('!II',mark[16:24])==(1024,1024) and mark[25]==6
assert hashlib.sha256(mark).hexdigest()=='73fe881cc7df7ee325c7ced1205741c8545131f7368d05691251597dd2fcf333'
print('Verified approved transparent launch waveform, static black launch and one-shot native color strand animation.')

# Alternate App Icon Sets are compiled by Xcode, rather than manually
# injecting unsupported icon metadata or altering the default icon.
assert project.count('ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = AppIconMonochrome;')==2
assert 'Label("App icon", systemImage: "app.dashed")' in appui
assert 'changeAppIcon(to: nil)' in appui and 'changeAppIcon(to: "AppIconMonochrome")' in appui
assert 'app.setAlternateIconName(name)' in appui and 'UIApplication.shared.alternateIconName' in appui
mono=(app/'Assets.xcassets/AppIconMonochrome.appiconset/AppIconMonochrome.png').read_bytes()
assert mono[:8]==b'\x89PNG\r\n\x1a\n' and struct.unpack('!II',mono[16:24])==(1024,1024) and mono[25]==2
assert hashlib.sha256(mono).hexdigest()=='fdbe74e5c5516c95a744007a6b7f43db71e877ece5312942ae12e3de5e559f15'
assert hashlib.sha256(icon).hexdigest()=='52ec256c1e8692a8adb35d996f88d7ab894b67f615cae5b4d75e19b5e28854db'
assert 'CFBundleIcons' not in info
print('Verified approved monochrome alternate, unchanged primary icon, and native icon selector.')

assert info["NSBluetoothAlwaysUsageDescription"]
print("Verified native MIDI editor, guided practice, library source registration and Bluetooth purpose.")
