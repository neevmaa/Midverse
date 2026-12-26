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
        // Original synthetic exercise, not a copied score: three measures,
        // pickup/rests, beamed sixteenths, a sharp carried across its bar,
        // and exact two-staff temporal alignment in an embedded SMuFL PDF.
        let cmapText="1 beginbfrange <0001> <0005> [<E0A4> <E050> <E062> <E082> <E084>] endbfrange 1 beginbfchar <0006> <E260> endbfchar"
        let glyphMap=NativeVectorScore.cmap(cmapText)
        expect(glyphMap[1]==0xE0A4 && glyphMap[6]==0xE260,"SMuFL Unicode ranges")
        let raw="1 0 0 -1 0 800 cm q 1 0 0 1 20 30 cm BT /F1 20 Tf 1 0 0 -1 0 0 Tm 10 15 Td <0001> Tj ET 0 10 m 280 10 l S Q"
        let extracted=try NativeVectorScore.drawing(content:raw,fonts:["F1":glyphMap],pageLeft:0,pageTop:800)
        expect(extracted.glyphs.count==1 && abs(extracted.glyphs[0].p.x-30)<0.01 && abs(extracted.glyphs[0].p.y-15)<0.01,"positioned glyph coordinates under nested PDF transforms")
        expect(extracted.lines.count==1 && abs(extracted.lines[0].a.y-40)<0.01,"vector graphics coordinates")
        var vec=NativeVectorScore.Drawing()
        func point(_ x:Double,_ y:Double)->NativeVectorScore.P{.init(x:x,y:y)}
        func line(_ x:Double,_ y:Double,_ x2:Double,_ y2:Double){vec.lines.append(.init(a:point(x,y),b:point(x2,y2)))}
        func glyph(_ code:Int,_ x:Double,_ y:Double){vec.glyphs.append(.init(code:code,p:point(x,y)))}
        for y in [100.0,160.0]{for i in 0...4{line(40,y+Double(i)*5,560,y+Double(i)*5)}}
        for x in [40.0,200.0,360.0,560.0]{line(x,99.8,x,160.2);line(x,160,x,180)}
        glyph(0xE050,50,115);glyph(0xE062,50,165)
        for y in [105.0,165.0]{glyph(0xE082,74,y);glyph(0xE084,74,y+10)}
        func note(_ x:Double,_ y:Double,_ flag:Int?=nil){
            glyph(0xE0A4,x,y);line(x+6,y-17,x+6,y)
            if let flag{glyph(flag,x+6,y-17)}
        }
        // Two quarter notes per staff.
        note(95,120);note(145,115);note(95,180);note(145,175)
        // Four eighth notes vs. two quarters, with an explicit beam across
        // the right hand and the correct lower-staff onset positions.
        for x in [220.0,250.0,280.0,310.0]{note(x,115)}
        vec.fills.append(.init(x0:226,y0:96.75,x1:316,y1:99.25))
        note(220,175);note(280,170)
        // An accidental repeated within a bar, and one full-measure rest.
        glyph(0xE262,393,117.5);note(401,117.5);note(480,117.5);glyph(0xE4E3,456,170)
        let vscore=try NativeVectorScore.parse(vec,pageWidth:600)
        expect(vscore.notes.count==12,"exact source notehead count")
        expect(vscore.meters.first?.numerator==2 && vscore.meters.first?.denominator==4,"written 2/4")
        expect(vscore.barStarts==[0,960,1920,2880],"three precisely timed bars")
        expect(vscore.notes.filter{$0.start>=1920}.map(\.pitch)==[66,66],"written sharp and bar carry")
        expect(vscore.notes.filter{$0.hand=="R" && $0.start>=960 && $0.start<1920}.map{$0.end-$0.start}==[240,240,240,240],"beam-derived rhythm")
        var badVec=vec;badVec.glyphs.append(.init(code:0xE0A4,p:point(544,115)))
        do{_ = try NativeVectorScore.parse(badVec,pageWidth:600);fatalError("Unaccounted noteheads accepted")}catch{}
        print("Embedded vector score: PDF transforms, SMuFL pitch, written rhythm, two staffs, accidentals and fail-closed validation PASS")
        print("Sheet parser: actual model tokens, multiple systems, pitch, meter, chords, ties, rests, tempo, pedal, MIDI export, truncation PASS")
    }
}

