import Foundation
@main struct SheetTest {
    static func expect(_ condition:Bool,_ why:String){if !condition{fatalError(why)}}
    static func main()throws{
        let tokens="*clefF4 <t> *clefG2 <b> *k[] <t> *k[] <b> *M4/4 <t> *M4/4 <b> 4 GG <t> 4 e <b> 4 BB <t> 4 f <b> 4 D <t> 4 g <b> 4 C <t> 4 b <b> = <t> = <b> 4 GG <t> 4 a <b> 4 BB <t> 4 g <b> 4 D <t> 4 f <b> 4 C <t> 4 e <b> = <t> = <b> *- <t> *-"
        let page=try NativeKernScore.parse(tokens)
        expect(page.notes.count==16,"actual AI output note count")
        expect(page.notes.first?.pitch==43 && page.notes[1].pitch==64,"engraved bass/treble pitches")
        expect(page.notes[2].start==480 && page.length==3840,"eight written beats")
        var merged=SheetTicks();merged.append(page);merged.append(page)
        expect(merged.notes.count==32 && merged.length==7680,"multiple systems")
        let rhythm="""
*clefF4\t*clefG2
*M4/4\t*M4/4
*MM90\t*
2C\t4c[
.\t4c]
4r\t8d# 8f#
.\t8g
4E\t4r
=\t=
*-\t*-
"""
        var score=try NativeKernScore.parseKern(rhythm)
        expect(score.notes.count==6,"chords, tie join, rests")
        let c=score.notes.first(where:{$0.pitch==60})!
        expect(c.start==0 && c.end==960,"tie duration")
        expect(score.notes.contains(where:{$0.pitch==63 && $0.start==960 && $0.end==1200}),"sharp and eighth")
        expect(score.length==1920,"four written beats")
        score.pedals=[SheetTickPedal(tick:0,value:1),SheetTickPedal(tick:960,value:0)]
        let lesson=try score.lesson(name:"Test")
        expect(lesson.tempos.first?.bpm==90,"written tempo")
        expect(abs(lesson.duration-8.0/3.0)<0.0001,"tempo seconds")
        expect(lesson.pedals.count==2 && abs(lesson.pedals[1].time-4.0/3.0)<0.001,"pedal timing")
        let exported=NativeMIDI.write(lesson)
        let roundtrip=try NativeMIDI.read(exported,name:"Test")
        expect(roundtrip.notes.count==lesson.notes.count && roundtrip.pedals.count==2,"MIDI round trip")
        do{_ = try NativeKernScore.parse("*clefG2 <b> 4 c");fatalError("truncated scan accepted")}catch{}
        let imperfect="*clefF4 <t> *clefG2 <b> *M4/4 <t> *M4/4 <b> 2 C <t> 4 c <b> 4 E <t> 4 d <b> . <t> 4 e <b> = <t> = <b> 4 G <t> 4 f"
        do{_ = try NativeKernScore.parse(imperfect);fatalError("strict decoder should reject misaligned/truncated input")}catch{}
        let repaired=try NativeKernScore.parse(imperfect,recovery:true)
        expect(repaired.notes.count==7,"recovery preserves only recognized pitches")
        expect(Set(repaired.notes.map(\.pitch))==Set([48,52,55,60,62,64,65]),"recovery may not invent notes")
        expect(!repaired.warnings.isEmpty,"recovery needs visible warning")
        do{_ = try NativeKernScore.parse("*clefG2 <b> 4 c",recovery:true);fatalError("empty/very low evidence recovery accepted")}catch{}
        // Exact Polyphonic-TrOMR output on a separately engraved four-bar
        // exercise with chords, different durations and a second voice.
        let upper="clef-G2+keySignature-CM+timeSignature-4/4+note-C5_quarter+note-E5_eighth+note-D5_eighth+note-G4_quarter+note-A4_quarter+barline+note-F4_half|note-A4_half+note-E4_quarter+rest-quarter|rest-quarter+barline+note-E4_half|note-C5_quarter+note-E5_eighth+note-D5_eighth+note-G4_quarter|rest-half+note-A4_quarter+barline+note-F4_half|note-A4_half+note-E4_quarter+note-G4_whole|rest-quarter+barline"
        let lower="clef-F4+keySignature-CM+timeSignature-4/4+note-C3_half+note-E3_half+barline+note-F3_whole+barline+note-C3_half+note-E3_half+barline+note-F3_whole+barline"
        let rh=try NativeTrOMRScore.parse(upper,hand:"R")
        let lh=try NativeTrOMRScore.parse(lower,hand:"L")
        let pair=try NativeTrOMRScore.merge(rh,lh,expectedBars:4)
        expect(pair.length==7680 && pair.barStarts.count==5,"musical staff systems align at four written bars")
        expect(pair.notes.filter{$0.hand=="R"}.count==17,"right hand kept all 17 valid recognized notes")
        expect(pair.notes.filter{$0.hand=="L"}.count==6,"left hand preserved all 6 recognized notes")
        expect(!pair.notes.contains(where:{$0.pitch==67 && $0.start>=7200}),"impossible whole note crossing visible final bar omitted")
        let k=try NativeTrOMRScore.parse("clef-G2+keySignature-DM+timeSignature-4/4+note-F4_quarter+note-F4N_quarter+note-F4_quarter+note-C5_quarter+barline",hand:"R")
        expect(k.notes.map(\.pitch)==[66,65,65,73],"key signature and natural carry in measure")
        print("Sheet parser: actual model tokens, multiple systems, pitch, meter, chords, ties, rests, tempo, pedal, MIDI export, truncation PASS")
    }
}
