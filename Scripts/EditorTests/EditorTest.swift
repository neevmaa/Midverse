import Foundation

@main struct NativeNoteEditorTests {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }
    static func main() throws {
        let duplicate = NativePianoNote(n:60,t:0.25,d:0.15,h:"R",v:0.55,modelOnsetScore:0.44)
        let separate = NativePianoNote(n:62,t:0.28,d:0.25,h:"R",v:0.7)
        let end = NativePianoNote(n:64,t:0.9,d:0.1,h:"L",v:0.7)
        let original = NativeLesson(notes:[duplicate,duplicate,separate,end],
                                    pedals:[NativePedal(number:64,time:0.1,value:1),NativePedal(number:64,time:0.8,value:0)],
                                    duration:1.2,tempos:[NativeTempo(tick:0,bpm:93)],meters:[NativeMeter(tick:0,numerator:3,denominator:4)],name:"Synthetic exercise")
        require(NativeNoteEditing.shouldReview(duplicate),"Actual weak model score must be flagged")
        require(!NativeNoteEditing.shouldReview(separate),"Imported notes have no review score")
        var changed=duplicate;changed.n=61;changed.d=0.21;changed.v=0.82;changed.h="L"
        let edited=try NativeNoteEditing.revised(original,index:1,expected:duplicate,replacing:changed)
        require(edited.notes.count==4,"Correction cannot add or drop unrelated notes")
        require(edited.notes.filter{$0 == duplicate}.count==1,"Exactly one duplicate must be corrected by array identity")
        let correction=edited.notes.first{$0.n==61}!
        require(correction.t==duplicate.t && correction.n==61 && correction.h=="L" && correction.d==0.21 && correction.v==0.82,"Requested fields must change without shifting onset")
        require(correction.modelOnsetScore==nil,"Manual review supersedes raw model evidence")
        require(edited.duration==original.duration && edited.tempos==original.tempos && edited.meters==original.meters && edited.pedals==original.pedals,"Tempo, meter, pedals, and clip duration stay identical")
        var overlap=duplicate;overlap.n=62
        do {
            _=try NativeNoteEditing.revised(original,index:1,expected:duplicate,replacing:overlap)
            fatalError("Would allow a new same-channel overlapping pitch")
        } catch { }
        do {
            _=try NativeNoteEditing.revised(original,index:0,expected:separate,replacing:changed)
            fatalError("Would allow stale selection")
        } catch { }
        let deleted=try NativeNoteEditing.revised(edited,index:0,expected:duplicate,replacing:nil)
        require(deleted.notes.count==3 && !deleted.notes.contains(duplicate),"Deletion must target exactly one source occurrence")
        let roundtrip=try NativeMIDI.read(NativeMIDI.write(edited),name:"Synthetic exercise")
        require(roundtrip.notes.count==edited.notes.count,"Edited MIDI must export with the same note count")
        require(roundtrip.notes.contains{$0.n==61 && $0.h=="L" && abs($0.t-correction.t)<0.004 && abs($0.d-correction.d)<0.004 && abs($0.v-correction.v)<0.01},"Corrected pitch/hand/timing/velocity survive export")
        require(roundtrip.notes.allSatisfy{$0.modelOnsetScore==nil},"MIDI import does not manufacture model evidence")
        let previousJSON = #"{"n":60,"t":0.1,"d":0.1,"h":"R","v":0.5,"role":"","sourceId":-1}"#.data(using:.utf8)!
        let old=try JSONDecoder().decode(NativePianoNote.self,from:previousJSON)
        require(old.modelOnsetScore==nil,"Backward-compatible local project decoding")
        print("Native note editor: duplicate identity, edit, delete, overlap, retained expression, MIDI round-trip, raw review evidence all passed")
    }
}

