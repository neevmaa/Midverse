import Foundation

/// Guided practice uses the performed source note groups, never generated notes.
/// The engine is independent of CoreMIDI, SwiftUI and real-time audio for deterministic tests.
struct NativePracticeSession: Equatable {
    struct Step: Equatable {
        let time: Double
        let pitches: Set<Int>
    }
    enum Advance: Equatable {
        case unchanged
        case step(Double)
        case finished(Double)
    }
    private(set) var steps: [Step] = []
    private(set) var index = 0
    private(set) var matched: Set<Int> = []
    private(set) var mistakes: [Int: Int] = [:]
    private(set) var correct = 0
    private(set) var wrong = 0
    private(set) var completed = 0
    private(set) var cycles = 0
    private(set) var isActive = false
    private(set) var isComplete = false
    private(set) var lower = 0.0
    private(set) var upper = 0.0
    private(set) var repeats = false
    private(set) var lastWrong: Int?
    
    var expected: Set<Int> { steps.indices.contains(index) ? steps[index].pitches : [] }
    var remaining: [Int] { expected.subtracting(matched).sorted() }
    var count: Int { steps.count }
    var stepNumber: Int { isComplete ? count : min(index + 1, count) }
    var position: Double? { steps.indices.contains(index) ? steps[index].time : nil }
    var accuracy: Int? { correct + wrong > 0 ? Int((100 * Double(correct) / Double(correct + wrong)).rounded()) : nil }

    @discardableResult
    mutating func begin(notes: [NativePianoNote], hand: String, from: Double,
                        lower: Double, upper: Double, loop: Bool) -> Bool {
        self = Self()
        guard from.isFinite, lower.isFinite, upper.isFinite, upper > lower else { return false }
        self.lower = lower
        self.upper = upper
        repeats = loop
        let valid = notes.filter { n in
            (hand == "B" || n.h == hand) && (21...108).contains(n.n) &&
                n.t.isFinite && n.t >= lower - 0.000001 && n.t < upper
        }.sorted { $0.t == $1.t ? $0.n < $1.n : $0.t < $1.t }
        // Coincident attacks within 35 ms form one step; grouping is anchored to
        // the first note, so a chain of close arpeggio attacks cannot merge endlessly.
        for n in valid {
            if let previous = steps.last, n.t - previous.time <= 0.035 {
                steps[steps.count - 1] = Step(time: previous.time, pitches: previous.pitches.union([n.n]))
            } else {
                steps.append(Step(time: n.t, pitches: [n.n]))
            }
        }
        guard !steps.isEmpty else { return false }
        // A range beginning in the middle of a group starts at that group's first
        // attack; otherwise jump to the first playable attack after the playhead.
        if let current = steps.firstIndex(where: { $0.time >= max(from, lower) - 0.035 }) {
            index = current
        } else {
            index = 0
        }
        isActive = true
        return true
    }

    mutating func stop() {
        isActive = false
        matched = []
        lastWrong = nil
    }

    @discardableResult
    mutating func press(_ note: Int) -> Advance {
        guard isActive, steps.indices.contains(index), (21...108).contains(note) else { return .unchanged }
        guard expected.contains(note) else {
            wrong += 1
            mistakes[index, default: 0] += 1
            lastWrong = note
            return .unchanged
        }
        guard matched.insert(note).inserted else { return .unchanged }
        correct += 1
        lastWrong = nil
        guard matched == expected else { return .unchanged }
        matched = []
        completed += 1
        if index + 1 < steps.count {
            index += 1
            return .step(steps[index].time)
        }
        cycles += 1
        if repeats {
            index = 0
            return .step(steps[0].time)
        }
        isActive = false
        isComplete = true
        index = steps.count
        return .finished(upper)
    }

    /// A short, bounded excerpt centred on the most frequently mistaken attack.
    /// Ties resolve to the earliest attack for repeatable behaviour.
    var difficultRange: ClosedRange<Double>? {
        guard let hardest = mistakes.keys.sorted(by: {
            let a = mistakes[$0] ?? 0, b = mistakes[$1] ?? 0
            return a == b ? $0 < $1 : a > b
        }).first, steps.indices.contains(hardest) else { return nil }
        let start = max(lower, steps[hardest].time - 2.0)
        let end = min(upper, max(steps[hardest].time + 2.5, start + 0.1))
        guard end > start else { return nil }
        return start...end
    }
}

/// MIDI 1.0 byte stream decoder: running status, real-time interleaving, channel
/// pressure/controllers, and velocity-zero note-offs are handled without treating
/// non-note messages as piano attacks. Each input endpoint owns its own decoder.
struct NativePracticeMIDIDecoder {
    private var runningStatus: UInt8?
    private var data: [UInt8] = []
    private var inSysEx = false
    
    mutating func noteOns(in bytes: [UInt8]) -> [(pitch: Int, velocity: Int)] {
        var notes: [(pitch: Int, velocity: Int)] = []
        for byte in bytes {
            if byte >= 0xF8 { continue } // system real-time may interrupt any message
            if byte >= 0x80 {
                data.removeAll(keepingCapacity: true)
                if byte == 0xF0 { inSysEx = true; runningStatus = nil }
                else if byte == 0xF7 { inSysEx = false; runningStatus = nil }
                else if byte >= 0xF0 { inSysEx = false; runningStatus = nil }
                else { inSysEx = false; runningStatus = byte }
                continue
            }
            guard !inSysEx, let status = runningStatus else { continue }
            data.append(byte)
            let kind = status & 0xF0
            let size = (kind == 0xC0 || kind == 0xD0) ? 1 : 2
            guard data.count == size else { continue }
            if kind == 0x90, data[1] > 0, (21...108).contains(Int(data[0])) {
                notes.append((Int(data[0]), Int(data[1])))
            }
            data.removeAll(keepingCapacity: true)
        }
        return notes
    }
}

#if canImport(CoreMIDI) && canImport(SwiftUI) && canImport(UIKit)
import CoreMIDI
import SwiftUI
import UIKit
import CoreAudioKit

@MainActor final class NativeGuidedMIDIInput {
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var sources = Set<MIDIEndpointRef>()
    private var decoders: [MIDIEndpointRef: NativePracticeMIDIDecoder] = [:]
    private let note: (Int, Int) -> Void
    private let status: (String) -> Void

    init(note: @escaping (Int, Int) -> Void, status: @escaping (String) -> Void) {
        self.note = note
        self.status = status
    }
    
    func start() {
        if client != 0 { refresh(); return }
        let result = MIDIClientCreateWithBlock("Midiverse guided practice" as CFString, &client) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        guard result == noErr else {
            client = 0
            status("MIDI unavailable · tap Connect keyboard to retry")
            return
        }
        let input = MIDIInputPortCreateWithBlock(client, "Midiverse notes" as CFString, &port) { [weak self] list, ref in
            // Copy while the CoreMIDI callback owns packet storage. Neither the
            // pointer nor callback-owned memory crosses to the main actor.
            guard let ref,
                  let packetOffset = MemoryLayout<MIDIPacketList>.offset(of: \.packet),
                  let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \.data) else { return }
            let endpoint = MIDIEndpointRef(UInt(bitPattern: ref))
            var packet = UnsafeRawPointer(list).advanced(by: packetOffset).assumingMemoryBound(to: MIDIPacket.self)
            var bytes: [UInt8] = []
            for _ in 0..<Int(list.pointee.numPackets) {
                let length = Int(packet.pointee.length)
                let start = UnsafeRawPointer(packet).advanced(by: dataOffset).assumingMemoryBound(to: UInt8.self)
                bytes.append(contentsOf: UnsafeBufferPointer(start: start, count: length))
                packet = UnsafePointer(MIDIPacketNext(packet))
            }
            Task { @MainActor [weak self, bytes] in self?.receive(bytes, endpoint: endpoint) }
        }
        guard input == noErr else {
            MIDIClientDispose(client)
            client = 0
            port = 0
            status("MIDI input unavailable · tap Connect keyboard to retry")
            return
        }
        refresh()
    }

    func refresh() {
        guard client != 0, port != 0 else { return }
        var available = Set<MIDIEndpointRef>()
        for index in 0..<MIDIGetNumberOfSources() {
            let endpoint = MIDIGetSource(index)
            if endpoint != 0 { available.insert(endpoint) }
        }
        for endpoint in sources.subtracting(available) {
            MIDIPortDisconnectSource(port, endpoint)
            sources.remove(endpoint)
            decoders.removeValue(forKey: endpoint)
        }
        for endpoint in available.subtracting(sources) {
            guard let ref = UnsafeMutableRawPointer(bitPattern: Int(endpoint)) else { continue }
            if MIDIPortConnectSource(port, endpoint, ref) == noErr { sources.insert(endpoint) }
        }
        if sources.isEmpty {
            status("No MIDI keyboard · on-screen keys also work")
        } else {
            let names = sources.sorted().map { endpoint -> String in
                var name: Unmanaged<CFString>?
                if MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name) == noErr,
                   let name { return name.takeRetainedValue() as String }
                return "MIDI input"
            }
            status("Connected · " + names.joined(separator: ", "))
        }
    }
    
    private func receive(_ bytes: [UInt8], endpoint: MIDIEndpointRef) {
        guard sources.contains(endpoint) else { return }
        var decoder = decoders[endpoint] ?? NativePracticeMIDIDecoder()
        let notes = decoder.noteOns(in: bytes)
        decoders[endpoint] = decoder
        for input in notes { note(input.pitch, input.velocity) }
    }

    func stop() {
        if port != 0 { MIDIPortDispose(port); port = 0 }
        if client != 0 { MIDIClientDispose(client); client = 0 }
        sources.removeAll()
        decoders.removeAll()
    }

    deinit {
        if port != 0 { MIDIPortDispose(port) }
        if client != 0 { MIDIClientDispose(client) }
    }
}

struct NativeBluetoothMIDISettings: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> CABTMIDICentralViewController { CABTMIDICentralViewController() }
    func updateUIViewController(_ uiViewController: CABTMIDICentralViewController, context: Context) {}
}

struct NativeGuidedPracticePanel: View {
    @ObservedObject var model: StudioModel
    @State private var showBluetooth = false
    @State private var expanded = false
    private var practice: NativePracticeSession { model.guidedPractice }
    private let accent = StudioPalette.accent
    private let secondary = Color.white.opacity(0.64)

    var body: some View {
        VStack(spacing: 11) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName:"pianokeys").foregroundStyle(accent)
                    Text("GUIDED PRACTICE").font(.caption.weight(.semibold)).tracking(1.5)
                    if practice.isActive { Text("· Waiting").font(.caption2).foregroundStyle(accent) }
                    Spacer()
                    Image(systemName:expanded || practice.isActive ? "chevron.up" : "chevron.down")
                }.foregroundStyle(secondary).frame(minHeight:30)
            }.buttonStyle(.plain).accessibilityLabel(expanded ? "Collapse guided practice" : "Expand guided practice")
            if expanded || practice.isActive {
            HStack(spacing: 8) {
                Button {
                    model.toggleGuidedPractice()
                } label: {
                    Label(practice.isActive ? "End practice" : "Start practice",
                          systemImage: practice.isActive ? "stop.fill" : "pianokeys")
                        .font(.subheadline.weight(.semibold)).frame(maxWidth:.infinity).padding(.vertical, 10)
                        .foregroundStyle(practice.isActive ? accent : .black)
                        .background(practice.isActive ? accent.opacity(0.14) : accent, in: Capsule())
                }.buttonStyle(.plain)
                Button {
                    model.connectGuidedMIDI()
                    showBluetooth = true
                } label: {
                    Label("Connect keyboard", systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption.weight(.semibold)).frame(maxWidth:.infinity).padding(.vertical, 11)
                        .foregroundStyle(accent).background(accent.opacity(0.12), in: Capsule())
                }.buttonStyle(.plain)
            }
            Text(model.midiInputStatus).font(.caption2).foregroundStyle(secondary).multilineTextAlignment(.center)
            if practice.isActive {
                Text("Play " + practice.remaining.map(Self.pitchName).joined(separator:" · "))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(accent).multilineTextAlignment(.center)
                    .accessibilityLabel("Play notes " + practice.remaining.map(Self.pitchName).joined(separator:", "))
                if let wrong = practice.lastWrong {
                    Text("Try again · \(Self.pitchName(wrong)) is not in this group").font(.caption2).foregroundStyle(.orange)
                }
            } else if practice.isComplete {
                Text("Practice complete").font(.subheadline.weight(.semibold)).foregroundStyle(accent)
            } else if practice.count == 0 {
                Text("The roll waits until every note in the current group is played.")
                    .font(.caption).foregroundStyle(secondary).multilineTextAlignment(.center)
            }
            if practice.count > 0 {
                HStack(spacing: 12) {
                    Text("Group \(practice.stepNumber)/\(practice.count)")
                    Text("\(practice.wrong) mistakes")
                    if let accuracy = practice.accuracy { Text("\(accuracy)% accuracy") }
                    if practice.repeats, practice.cycles > 0 { Text("\(practice.cycles) loops") }
                }.font(.caption2).monospacedDigit().foregroundStyle(secondary).multilineTextAlignment(.center)
                if practice.difficultRange != nil {
                    Button("Practice hardest passage", systemImage:"repeat") { model.practiceHardestPassage() }
                        .font(.caption.weight(.semibold)).foregroundStyle(accent)
                }
            }
            }
        }.padding(.horizontal,14).padding(.vertical,expanded || practice.isActive ? 14 : 8)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius:23))
            .overlay { RoundedRectangle(cornerRadius:23).strokeBorder(.white.opacity(0.12),lineWidth:1) }
            .sheet(isPresented:$showBluetooth,onDismiss:{model.connectGuidedMIDI()}) {
                NavigationStack {
                    NativeBluetoothMIDISettings()
                        .navigationTitle("Bluetooth MIDI")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { showBluetooth=false } } }
                }
            }
    }
    
    static func pitchName(_ pitch: Int) -> String {
        let names = ["C","C♯","D","D♯","E","F","F♯","G","G♯","A","A♯","B"]
        return names[pitch % 12] + String(pitch / 12 - 1)
    }
}
#endif

