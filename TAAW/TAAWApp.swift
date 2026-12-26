import SwiftUI
import UIKit
import UniformTypeIdentifiers
import PhotosUI
import CoreTransferable

@main struct TAAWApp: App {
    var body: some Scene {
        WindowGroup { StudioLaunchRoot().preferredColorScheme(.dark) }
    }
}

// The app's accent colors derive from the glass-wave icon.
// Blue and lavender remain distinct in the two-hand practice UI.
enum StudioPalette {
    static let accent = Color(red: 0.49, green: 0.67, blue: 1.0)
    static let lavender = Color(red: 0.78, green: 0.68, blue: 0.96)
}

struct StudioView: View {
    @StateObject private var model = StudioModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var importRequest: ImportKind?
    @State private var showAbout = false
    @State private var showLibrary = false
    @State private var showPhotos = false
    @State private var selectedVideo: PhotosPickerItem?
    @State private var showRestart = false
    @State private var activeIconName: String?
    @State private var changingAppIcon = false
    var body: some View {
        // Standard system navigation bars, menu buttons, and sheets
        // automatically take on real Liquid Glass in iOS/iPadOS 26 and 27.
        NavigationStack {
            ZStack {
                StudioBackdrop()
                    .ignoresSafeArea(.container, edges: .all)
                if model.ready {
                    NativeStudioSurface(model: model)
                }
                if !model.ready {
                    VStack(spacing: 16) {
                        Image(systemName: "pianokeys").font(.system(size: 48, weight: .light))
                            .foregroundStyle(.secondary)
                        if let error = model.failure {
                            Text("Studio unavailable").font(.title2.bold())
                            Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Button("Restart studio") { model.retry() }.buttonStyle(.borderedProminent)
                        } else {
                            ProgressView()
                            Text("Opening your piano studio").font(.headline)
                            Text("All models are stored on your device.").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }.multilineTextAlignment(.center).padding(30).frame(maxWidth: 460)
                }
                if model.importing {
                    VStack {
                        Spacer()
                        HStack(spacing: 10) { ProgressView(); Text(model.importStatus).font(.subheadline.weight(.medium)); if model.sheetImportCancellable { Button("Cancel") { model.command("cancel") }.font(.caption.weight(.semibold)) } }
                            .padding(.vertical, 12).padding(.horizontal, 18)
                            .modifier(StudioGlassNotice())
                            .padding(.bottom, 90)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                // Use a single mirrored material for both edges, extending
                // behind the status bar and home indicator. The native
                // toolbar and floating glass controls stay above this layer.
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        StudioEdgeBlur(edge: .top)
                            .frame(height: geometry.safeAreaInsets.top + 25)
                        Spacer(minLength: 0)
                        if model.ready {
                            StudioEdgeBlur(edge: .bottom)
                                .frame(height: geometry.safeAreaInsets.bottom + 112)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(.container, edges: [.top, .bottom])
                }
                // The decorative overlay has its own full-height geometry:
                // ignore the keyboard only here, not in the scrollable content.
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .overlay {
                // This flexible layer is anchored to the physical safe area
                // at the screen bottom; the keyboard covers it instead of
                // pushing either tab above the keyboard.
                GeometryReader { _ in
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if model.ready {
                            StudioFloatingNavigation(selection: model.selectedTab) { model.selectTab($0) }
                                .padding(.horizontal, 20)
                                .padding(.bottom, 8)
                                .accessibilityElement(children: .contain)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .ignoresSafeArea(.keyboard, edges: .bottom)
            }
            .navigationTitle("M I D I V E R S E")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { importRequest = .midi } label: { Label("Open MIDI", systemImage: "pianokeys") }
                        Button { showPhotos = true } label: { Label("Open Photos", systemImage: "photo.on.rectangle") }
                        Button { importRequest = .audio } label: { Label("Open Files", systemImage: "waveform") }
                        Divider()
                        Button { showLibrary = true } label: { Label("Music Library", systemImage: "music.note.list") }
                    } label: { Label("Import", systemImage: "folder") }
                    .menuOrder(.fixed)
                    .disabled(!model.ready || model.importing || model.studioState.busy || model.librarySaving)
                    .accessibilityLabel("Import audio, video, MIDI or sheet music")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Menu {
                            Button { changeAppIcon(to: nil) } label: {
                                Label("Original · Color", systemImage: activeIconName == nil ? "checkmark" : "circle")
                            }
                            Button { changeAppIcon(to: "AppIconMonochrome") } label: {
                                Label("Monochrome", systemImage: activeIconName == "AppIconMonochrome" ? "checkmark" : "circle")
                            }
                        } label: {
                            Label("App icon", systemImage: "app.dashed")
                        }
                        .disabled(changingAppIcon)
                        Button { showAbout = true } label: { Label("About and help", systemImage: "info.circle") }
                        Button(role: .destructive) { showRestart = true } label: { Label("Restart studio", systemImage: "arrow.clockwise") }
                    } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("Studio options")
                }
            }
            .task {
                model.start()
                activeIconName = UIApplication.shared.alternateIconName
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { model.command("stop"); model.checkpointLibraryProgress(force:true) }
                if phase == .active { activeIconName = UIApplication.shared.alternateIconName }
            }
            .photosPicker(isPresented: $showPhotos, selection: $selectedVideo, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
            .onChange(of: selectedVideo) { _, item in
                guard let item else { return }
                selectedVideo = nil
                model.importPhotoMedia(item)
            }
            .sheet(item: $importRequest) { request in
                NativeFilePicker(kind: request) { url in
                    importRequest = nil
                    if let url = url { model.importFile(url, as: request) }
                }
                .ignoresSafeArea()
                .presentationDetents([.large])
            }
            .sheet(item: $model.sharing) { export in
                ActivityShare(url: export.url) { model.cleanupExport(export.url) }
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showAbout) { AboutStudio() }
            .sheet(isPresented: $showLibrary) { NativeMusicLibraryView(model:model) }
            .alert("M I D I V E R S E", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
                Button("OK", role: .cancel) { model.notice = nil }
            } message: { Text(model.notice ?? "") }
            .confirmationDialog("Restart the studio?", isPresented: $showRestart, titleVisibility: .visible) {
                Button("Restart", role: .destructive) { model.retry() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Save any MIDI or karaoke files before restarting.") }
        }
        .background(Color.black.ignoresSafeArea())
        .tint(StudioPalette.accent)
    }

    // Apple owns the Home Screen icon selection and confirmation. Passing
    // nil restores the original icon; no reinstall, preference hacks or web API.
    private func changeAppIcon(to name: String?) {
        let app = UIApplication.shared
        guard app.supportsAlternateIcons else {
            model.notice = "This installation does not support alternate Home Screen icons."
            return
        }
        guard !changingAppIcon, app.alternateIconName != name else { return }
        changingAppIcon = true
        app.setAlternateIconName(name) { error in
            Task { @MainActor in
                changingAppIcon = false
                activeIconName = UIApplication.shared.alternateIconName
                if let error {
                    model.notice = "Could not change the app icon: " + error.localizedDescription
                }
            }
        }
    }
}

// Matching native backdrop material, darkest at the screen edges and
// smoothly transparent toward the content. No solid grey navigation strip.
struct StudioEdgeBlur: View {
    let edge: VerticalEdge
    var body: some View {
        Rectangle()
            .fill(.regularMaterial)
            .overlay { Rectangle().fill(.black.opacity(0.82)) }
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black.opacity(0.97), location: 0.35),
                        .init(color: .black.opacity(0.80), location: 0.57),
                        .init(color: .black.opacity(0.33), location: 0.78),
                        .init(color: .black.opacity(0.06), location: 0.94),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: edge == .top ? .top : .bottom,
                    endPoint: edge == .top ? .bottom : .top
                )
            }
    }
}

// A true black, edge-to-edge studio backdrop. Cards and controls retain
// their existing glass materials.
struct StudioBackdrop: View {
    var body: some View {
        Color.black
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

// The picker returns an app-owned copy, including files from iCloud Drive.
// A dedicated request identity prevents the audio/MIDI mode from going stale.
struct NativeFilePicker: UIViewControllerRepresentable {
    let kind: ImportKind
    let completion: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let extensions = kind == .audio ? ["mp3","wav","m4a","aac","flac","ogg","aiff","aif","caf","opus","mp4","mov","m4v","avi","mkv","webm","3gp","pdf","jpg","jpeg","png","heic","heif","tif","tiff","bmp","webp","mid","midi"] : ["mid","midi"]
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
            + (kind == .audio ? [.audio, .movie, .video, .image, .pdf, .data] : [.data])
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: (URL?) -> Void
        init(completion: @escaping (URL?) -> Void) { self.completion = completion }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            completion(urls.first)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion(nil) }
    }
}

// The two destinations are native SwiftUI views sharing persistent engine state.
struct StudioFloatingNavigation: View {
    var selection: StudioTab
    var select: (StudioTab) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let accent = StudioPalette.accent
    private let gap: CGFloat = 5
    private let tabHeight: CGFloat = 49

    var body: some View {
        HStack(spacing: gap) {
            tab(.studio, title: "Studio", symbol: "waveform")
            tab(.piano, title: "Piano", symbol: "pianokeys")
        }
        .frame(height: tabHeight)
        .background(alignment: .leading) {
            // One persistent capsule, not two inserted/removed views.
            // Only its horizontal transform animates, even during rapid taps.
            GeometryReader { geometry in
                let width = max(0, (geometry.size.width - gap) / 2)
                Capsule()
                    .fill(accent.opacity(0.15))
                    .overlay { Capsule().strokeBorder(accent.opacity(0.20), lineWidth: 1) }
                    .frame(width: width, height: tabHeight)
                    .offset(x: selection == .studio ? 0 : width + gap)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.24, extraBounce: 0), value: selection)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .padding(5)
        .frame(maxWidth: 300)
        .modifier(StudioFloatingMaterial())
    }

    private func tab(_ tab: StudioTab, title: String, symbol: String) -> some View {
        let selected = selection == tab
        return Button {
            select(tab)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .medium))
                    .frame(height: 23)
                Text(title).font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(selected ? accent : Color.white.opacity(0.78))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: selected)
            .frame(maxWidth: .infinity)
            .frame(height: tabHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab == .studio ? "Music Studio" : "Piano and arrangements")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct StudioFloatingMaterial: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
                .shadow(color: .black.opacity(0.30), radius: 15, y: 8)
        } else {
            content.background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 1) }
                .shadow(color: .black.opacity(0.35), radius: 15, y: 8)
        }
    }
}

struct StudioGlassNotice: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
        #else
        content.background(.regularMaterial, in: Capsule())
        #endif
    }
}

struct ActivityShare: UIViewControllerRepresentable {
    let url: URL
    let completion: () -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in completion() }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct AboutStudio: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("M I D I V E R S E").font(.largeTitle.bold())
                        Text("Your private piano practice studio").foregroundStyle(.secondary)
                    }.padding(.vertical, 8)
                }
                Section("On your device") {
                    Label("Local vocal separation", systemImage: "waveform")
                    Label("Professional Dettato + piano expression", systemImage: "cpu")
                    Label("Original performance timing", systemImage: "metronome")
                    Label("No server processing or paid API", systemImage: "lock.shield")
                }
                Section("Practice") {
                    Text("Import audio or video from Files, video from Photos, or MIDI. Video audio is extracted locally. Select a passage, then convert it. Practice each hand, change speed, and drag the loop handles. Open Edit notes to fix the original MIDI. Guided practice waits for the correct note group; connect a USB or Bluetooth MIDI keyboard or use the on-screen keys.")
                    Text("Export WAV or MIDI with the buttons in the studio. The system share sheet lets you save the file to Files. Save to Library keeps your imported and processed files, current transcription and practice position on this device. Open Music Library from the folder menu to resume.")
                    Text("Long recordings can use significant memory; keep the app open and use shorter passages if iOS stops the engine.")
                }
                Section("Design") {
                    Text("The entire interface and audio engine run natively on iOS. The floating Studio and Piano tabs use system Liquid Glass. Drag the rounded waveform handles to select audio, and switch tabs without losing your work.")
                }
            }
            .scrollContentBackground(.hidden)
            .background {
                Color.black.ignoresSafeArea()
            }
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}


// Native, one-shot launch animation. The iOS launch screen itself is static
// black; this layer appears over the already-initializing studio on first open.
private struct StudioLaunchRoot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isLaunching = true
    @State private var launchStart = Date()

    var body: some View {
        ZStack {
            StudioView()
                .allowsHitTesting(!isLaunching)
                .accessibilityHidden(isLaunching)
            if isLaunching {
                MidiverseLaunchAnimation(start: launchStart, reduceMotion: reduceMotion)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .accessibilityHidden(true)
                    .zIndex(1)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(isLaunching)
        .task {
            guard isLaunching else { return }
            launchStart = Date()
            // Match the approved 3.1-second animation; never replay it when
            // changing tabs, reopening a sheet, or returning from background.
            do {
                try await Task.sleep(nanoseconds: reduceMotion ? 550_000_000 : 3_100_000_000)
            } catch { return }
            finishLaunch()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && isLaunching { isLaunching = false }
        }
    }

    private func finishLaunch() {
        guard isLaunching else { return }
        if reduceMotion { isLaunching = false }
        else { withAnimation(.easeOut(duration: 0.14)) { isLaunching = false } }
    }
}

private struct MidiverseLaunchAnimation: View {
    let start: Date
    let reduceMotion: Bool

    private struct Strand {
        let color: Color
        let startTime: Double
        let arrival: Double
        let points: [CGPoint]
    }

    private static func unit(_ value: Double) -> Double { min(1, max(0, value)) }
    private static func smooth(_ from: Double, _ to: Double, _ value: Double) -> Double {
        let x = unit((value - from) / (to - from))
        return x * x * (3 - 2 * x)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { timeline in
            Canvas(opaque: true, colorMode: .nonLinear) { canvas, size in
                let t = max(0, timeline.date.timeIntervalSince(start))
                render(canvas, size: size, time: t)
            }
        }
        .background(Color.black)
    }

    private func render(_ canvas: GraphicsContext, size: CGSize, time: Double) {
        var ctx = canvas
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
        guard size.width > 0, size.height > 0 else { return }
        // The waveform has the same proportion as the approved phone preview.
        // Endpoints extend outside the actual viewport, including iPad and landscape.
        let scale = min(min(size.width / 720, size.height / 1000), 0.95)
        let halfW = size.width / (2 * scale)
        let halfH = size.height / (2 * scale)
        ctx.translateBy(x: size.width / 2, y: size.height / 2)
        ctx.scaleBy(x: scale, y: scale)
        let logoRect = CGRect(x: -230, y: -213, width: 460, height: 460)
        let logo = ctx.resolve(Image("LaunchWave"))
        if reduceMotion {
            ctx.draw(logo, in: logoRect)
            return
        }
        let strands = [
            Strand(color: Color(red: 178.0/255, green: 151.0/255, blue: 1),
                   startTime: 0, arrival: 0.95,
                   points: [CGPoint(x: -halfW-65, y: -halfH*0.61),
                            CGPoint(x: -halfW*0.73, y: -halfH*0.16),
                            CGPoint(x: -halfW*0.51, y: -halfH*0.44),
                            CGPoint(x: -77, y: -76)]),
            Strand(color: Color(red: 65.0/255, green: 112.0/255, blue: 1),
                   startTime: 0.08, arrival: 1.06,
                   points: [CGPoint(x: halfW+60, y: -halfH*0.62),
                            CGPoint(x: halfW*0.46, y: -halfH*0.48),
                            CGPoint(x: halfW*0.67, y: -halfH*0.22),
                            CGPoint(x: 62, y: -89)]),
            Strand(color: Color(red: 226.0/255, green: 234.0/255, blue: 1),
                   startTime: 0.16, arrival: 1.16,
                   points: [CGPoint(x: halfW*0.51, y: halfH+75),
                            CGPoint(x: halfW*0.10, y: halfH*0.58),
                            CGPoint(x: -halfW*0.61, y: halfH*0.29),
                            CGPoint(x: -5, y: 94)])
        ]
        for strand in strands { drawStrand(strand, into: ctx, time: time) }

        let fade = 1 - Self.smooth(2.55, 3.10, time)
        guard fade > 0 else { return }
        // A soft radial wave of visibility spreads inward from each arriving
        // strand. The approved logo's actual translucent pixels supply color.
        func drawLogo(in layer: inout GraphicsContext) {
            if time < 2.05 {
                layer.clipToLayer { mask in
                    for s in strands {
                        let radius = CGFloat(max(0, (time - (s.arrival - 0.12)) * 340))
                        guard radius > 0 else { continue }
                        let center = s.points[3]
                        let inner = max(0, radius - 109)
                        let strength = Self.smooth(s.arrival - 0.12, s.arrival + 0.20, time)
                        let area = CGRect(x: center.x-radius, y: center.y-radius,
                                          width: radius*2, height: radius*2)
                        mask.fill(Path(ellipseIn: area),
                                  with: .radialGradient(Gradient(colors: [.white.opacity(strength), .clear]),
                                                        center: center, startRadius: inner, endRadius: radius))
                    }
                }
            }
            layer.draw(logo, in: logoRect)
        }
        ctx.drawLayer { halo in
            halo.opacity = fade * 0.36
            halo.addFilter(.blur(radius: 24))
            halo.drawLayer { layer in drawLogo(in: &layer) }
        }
        ctx.drawLayer { primary in
            primary.opacity = fade
            drawLogo(in: &primary)
        }
        // A quiet moving glint follows the incoming colors before the mark settles.
        let glintPhase = Self.unit((time - 1.05) / 0.78)
        let glint = sin(Double.pi * glintPhase)
        if glint > 0.001 {
            ctx.drawLayer { light in
                light.opacity = fade * 0.10 * glint
                light.blendMode = .screen
                light.clipToLayer { mask in drawLogo(in: &mask) }
                let x = -160 + CGFloat(glintPhase) * 350
                let band = CGRect(x: x - 62, y: -235, width: 124, height: 490)
                light.fill(Path(band), with: .linearGradient(
                    Gradient(colors: [.clear, .white, .clear]),
                    startPoint: CGPoint(x: band.minX, y: 0),
                    endPoint: CGPoint(x: band.maxX, y: 0)))
            }
        }
    }

    private func point(_ strand: Strand, _ value: Double, _ time: Double) -> CGPoint {
        let v = CGFloat(value), u = 1 - v, p = strand.points
        let a = u*u*u, b = 3*u*u*v, c = 3*u*v*v, d = v*v*v
        let x = a*p[0].x + b*p[1].x + c*p[2].x + d*p[3].x
        let y = a*p[0].y + b*p[1].y + c*p[2].y + d*p[3].y
        let flutter = CGFloat(sin(value * Double.pi) * sin(11*value - 3.8*time) * 7*(1-value))
        return CGPoint(x: x+flutter, y: y+flutter*0.48)
    }

    private func drawStrand(_ strand: Strand, into ctx: GraphicsContext, time: Double) {
        let age = (time - strand.startTime) / (strand.arrival - strand.startTime)
        guard age > 0, time < strand.arrival + 0.53 else { return }
        let head = Self.unit(age < 1 ? 1-pow(1-age, 1.3) : 1)
        let tail = age <= 1 ? max(0, head-0.68) :
            0.32 + 0.68 * Self.smooth(strand.arrival, strand.arrival+0.42, time)
        let fade = Self.smooth(strand.startTime, strand.startTime+0.12, time) *
            (1-Self.smooth(strand.arrival+0.14, strand.arrival+0.43, time))
        if head > tail && fade > 0 {
            let curve = Path { p in
                p.move(to: point(strand, tail, time))
                for j in 1...64 {
                    p.addLine(to: point(strand, tail+(head-tail)*Double(j)/64, time))
                }
            }
            ctx.stroke(curve, with: .color(strand.color.opacity(0.045*fade)),
                       style: StrokeStyle(lineWidth: 19, lineCap: .round, lineJoin: .round))
            ctx.stroke(curve, with: .color(strand.color.opacity(0.12*fade)),
                       style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round))
            for j in 0..<52 {
                let u = Double(j)/52, v = Double(j+1)/52
                let taper = pow(sin(Double.pi*(u*0.92+0.03)), 0.65)
                let segment = Path { p in
                    p.move(to: point(strand, tail+(head-tail)*u, time))
                    p.addLine(to: point(strand, tail+(head-tail)*v, time))
                }
                ctx.stroke(segment, with: .color(strand.color.opacity(0.86*fade*taper)),
                           style: StrokeStyle(lineWidth: CGFloat(1.1+3*taper), lineCap: .round))
                ctx.stroke(segment, with: .color(.white.opacity(0.34*fade*taper)),
                           style: StrokeStyle(lineWidth: 0.65, lineCap: .round))
            }
        }
        let arrival = Self.smooth(strand.arrival-0.23, strand.arrival+0.04, time) *
            (1-Self.smooth(strand.arrival+0.09, strand.arrival+0.53, time))
        if arrival > 0 {
            let c = strand.points[3]
            let rect = CGRect(x: c.x-64, y: c.y-64, width: 128, height: 128)
            ctx.fill(Path(ellipseIn: rect), with: .radialGradient(
                Gradient(stops: [.init(color: strand.color.opacity(0.24*arrival), location: 0),
                                 .init(color: strand.color.opacity(0.065*arrival), location: 0.4),
                                 .init(color: .clear, location: 1)]),
                center: c, startRadius: 0, endRadius: 64))
        }
    }
}
