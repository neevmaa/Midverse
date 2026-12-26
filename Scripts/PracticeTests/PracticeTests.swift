import Foundation

// Synthetic source-only note fixture. Compile with NativeGuidedPractice.swift
// on macOS, where the UIKit/CoreMIDI UI section is excluded.
struct NativePianoNote {
    var n: Int
    var t: Double
    var h: String
}
@main struct PracticeTests {
    static func main() {
        let notes = [
            NativePianoNote(n:60,t:0,h:"R"),
            NativePianoNote(n:64,t:0.018,h:"R"),
            NativePianoNote(n:48,t:0.012,h:"L"),
            NativePianoNote(n:62,t:0.75,h:"R"),
            NativePianoNote(n:50,t:0.752,h:"L"),
            NativePianoNote(n:67,t:1.5,h:"R"),
            NativePianoNote(n:69,t:1.55,h:"R"),
            NativePianoNote(n:71,t:2.5,h:"R")
        ]
        var p = NativePracticeSession()
        precondition(p.begin(notes:notes,hand:"R",from:0,lower:0,upper:2,loop:false))
        precondition(p.count == 4 && p.expected == Set([60,64]) && p.position == 0)
        precondition(p.press(61) == .unchanged && p.wrong == 1 && p.position == 0)
        precondition(p.press(60) == .unchanged && p.remaining == [64] && p.correct == 1)
        precondition(p.press(60) == .unchanged && p.correct == 1)
        precondition(p.press(64) == .step(0.75) && p.completed == 1)
        precondition(p.press(62) == .step(1.5))
        precondition(p.press(67) == .step(1.55))
        precondition(p.press(69) == .finished(2))
        precondition(!p.isActive && p.isComplete && p.correct == 5 && p.wrong == 1 && p.accuracy == 83)
        precondition(p.difficultRange == 0...2)
        precondition(p.press(71) == .unchanged)
        precondition(p.begin(notes:notes,hand:"B",from:0.7,lower:0.7,upper:1.5,loop:true))
        precondition(p.count == 1 && p.expected == Set([50,62]))
        precondition(p.press(50) == .unchanged && p.press(62) == .step(0.75) && p.cycles == 1)
        p.stop()
        precondition(!p.isActive && p.press(62) == .unchanged)
        precondition(!p.begin(notes:notes,hand:"L",from:2,lower:2,upper:2.3,loop:false))
        precondition(!p.begin(notes:notes,hand:"B",from:.nan,lower:0,upper:3,loop:false))
        var decoder = NativePracticeMIDIDecoder()
        let a = decoder.noteOns(in:[0x90,60,100,0xF8,64,90,64,0,0xB0,64,127,0xC0,1,0x80,60,20,0x90,48,1])
        precondition(a.map{$0.pitch} == [60,64,48] && a.map{$0.velocity} == [100,90,1])
        precondition(decoder.noteOns(in:[65]).isEmpty)
        precondition(decoder.noteOns(in:[0xF8,70]).map{$0.pitch} == [65])
        precondition(decoder.noteOns(in:[0xF0,0x7D,60,100,0xF7,65,100]).isEmpty)
        precondition(decoder.noteOns(in:[0x91,20,100,109,100,60,80]).map{$0.pitch} == [60])
        print("Guided practice regression tests passed")
    }
}

