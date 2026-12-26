import Foundation

/// Stable within one displayed Original lesson revision. Index, not pitch/time,
/// identifies the source occurrence, including exact duplicate notes.
struct NativeNoteSelection: Identifiable {
    let id = UUID()
    let index: Int
    let revision: UUID
    let note: NativePianoNote
}

enum NativeNoteEditing {
    static let reviewThreshold = 0.57 // Same low-onset boundary used by source verification.
    static func shouldReview(_ note: NativePianoNote) -> Bool {
        guard let raw = note.modelOnsetScore, raw.isFinite else { return false }
        return raw <= reviewThreshold
    }
    static func pitchName(_ pitch: Int) -> String {
        guard (21...108).contains(pitch) else { return "\(pitch)" }
        let names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
        return "\(names[pitch % 12])\(pitch / 12 - 1)"
    }

    // Existing source note is the only note touched. Preserve source onset,
    // tempo, meter, pedals and clip duration, never infer an extra note.
    static func revised(_ lesson: NativeLesson, index: Int, expected: NativePianoNote,
                        replacing replacement: NativePianoNote?) throws -> NativeLesson {
        guard lesson.notes.indices.contains(index), lesson.notes[index] == expected else {
            throw StudioError.message("This note is no longer selected. Tap it again.")
        }
        var next = lesson
        if var replacement {
            guard replacement.n >= 21, replacement.n <= 108,
                  replacement.t.isFinite, replacement.t == expected.t,
                  replacement.d.isFinite, replacement.d > 0,
                  replacement.end <= lesson.duration + 0.000_001,
                  replacement.v.isFinite, (1.0/127.0...1.0).contains(replacement.v),
                  ["L", "R"].contains(replacement.h) else {
                throw StudioError.message("Choose a valid piano pitch, duration, hand and velocity within this piece.")
            }
            // MIDI note-off messages share a channel and pitch, so reject any
            // *new* same-hand, same-pitch overlap caused by this edit. Existing
            // imported overlaps can still have their velocity corrected.
            if replacement.n != expected.n || replacement.h != expected.h || replacement.d > expected.d {
                let newStart = lesson.tick(replacement.t), newEnd = max(newStart+1,lesson.tick(replacement.end))
                let oldStart = lesson.tick(expected.t), oldEnd = max(oldStart+1,lesson.tick(expected.end))
                for (i, note) in lesson.notes.enumerated() where i != index && note.n == replacement.n && note.h == replacement.h {
                    let start = lesson.tick(note.t), end = max(start+1,lesson.tick(note.end))
                    let newOverlap = min(newEnd,end) - max(newStart,start)
                    let existingOverlap = note.n == expected.n && note.h == expected.h
                        ? max(0, min(oldEnd,end) - max(oldStart,start)) : 0
                    if newOverlap > existingOverlap {
                        throw StudioError.message("This edit would overlap another note at the same pitch and hand. Shorten its duration or change its pitch.")
                    }
                }
            }
            replacement.d = min(replacement.d, lesson.duration - replacement.t)
            // A successful manual review supersedes the model's suggestion.
            replacement.modelOnsetScore = nil
            replacement.sourceId = expected.sourceId
            replacement.role = expected.role
            next.notes[index] = replacement
        } else {
            guard lesson.notes.count > 1 else {
                throw StudioError.message("A playable piece needs at least one note.")
            }
            next.notes.remove(at: index)
        }
        // Stable sort for exact duplicates; scheduler expects ascending onset.
        next.notes = next.notes.enumerated().sorted {
            if $0.element.t != $1.element.t { return $0.element.t < $1.element.t }
            if $0.element.n != $1.element.n { return $0.element.n < $1.element.n }
            return $0.offset < $1.offset
        }.map(\.element)
        return next
    }
}

#if os(iOS) && canImport(SwiftUI)
import SwiftUI

struct NativeNoteEditor: View {
    @Environment(\.dismiss) private var dismiss
    let selection: NativeNoteSelection
    let lessonDuration: Double
    let commit: (NativeNoteSelection, NativePianoNote?) -> String?
    @State private var draft: NativePianoNote
    @State private var error: String?
    @State private var confirmDelete = false

    init(selection: NativeNoteSelection, lessonDuration: Double,
         commit: @escaping (NativeNoteSelection, NativePianoNote?) -> String?) {
        self.selection = selection
        self.lessonDuration = lessonDuration
        self.commit = commit
        _draft = State(initialValue: selection.note)
    }

    private var velocity: Binding<Double> {
        Binding(get: { min(127, max(1, (draft.v*127).rounded())) },
                set: { draft.v = $0 / 127 })
    }
    private var durationLimits: ClosedRange<Double> {
        // Keep even extremely short supplied notes editable.
        let upper = max(0.000001, lessonDuration - draft.t)
        return min(0.001, upper)...upper
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Original onset")
                        Spacer()
                        Text(String(format: "%.3f s", selection.note.t)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Stepper(value: $draft.n, in: 21...108) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Pitch")
                            Text("\(NativeNoteEditing.pitchName(draft.n)) · MIDI \(draft.n)")
                                .font(.title2.weight(.semibold)).foregroundStyle(StudioPalette.accent)
                        }
                    }
                    HStack {
                        Button("− octave") { draft.n = max(21, draft.n - 12) }.buttonStyle(.borderless)
                        Spacer()
                        Button("+ octave") { draft.n = min(108, draft.n + 12) }.buttonStyle(.borderless)
                    }.foregroundStyle(StudioPalette.accent)
                    Stepper(value: $draft.d, in: durationLimits, step: 0.01) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Duration")
                            Text(String(format: "%.3f seconds", draft.d)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text("Velocity")
                            Spacer()
                            Text("\(Int(velocity.wrappedValue)) / 127").monospacedDigit().foregroundStyle(.secondary)
                        }
                        Slider(value: velocity, in: 1...127, step: 1)
                    }
                    Picker("Hand", selection: $draft.h) {
                        Text("Left").tag("L")
                        Text("Right").tag("R")
                    }.pickerStyle(.segmented)
                } header: {
                    Text("Note properties")
                } footer: {
                    Text("The source onset, other notes, tempo, meter and pedals are preserved.")
                }
                if NativeNoteEditing.shouldReview(selection.note) {
                    Section {
                        Label("Weaker model onset evidence", systemImage: "exclamationmark.diamond")
                            .foregroundStyle(.orange)
                        if let score = selection.note.modelOnsetScore {
                            Text(String(format: "Raw onset score: %.3f. This is a review hint, not a calibrated probability.", score))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let error {
                    Section { Text(error).font(.footnote).foregroundStyle(.orange) }
                }
                Section {
                    Button("Delete note", role: .destructive) { confirmDelete = true }
                }
            }
            .navigationTitle("Edit note")
            .navigationBarTitleDisplayMode(.inline)
            .tint(StudioPalette.accent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(draft) }.fontWeight(.semibold)
                }
            }
            .confirmationDialog("Delete this source note?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete note", role: .destructive) { save(nil) }
            } message: {
                Text("You can undo this change in the piano editor.")
            }
        }
        .preferredColorScheme(.dark)
    }

    private func save(_ replacement: NativePianoNote?) {
        if let error = commit(selection, replacement) { self.error = error }
        else { dismiss() }
    }
}
#endif

