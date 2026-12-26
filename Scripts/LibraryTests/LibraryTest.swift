import Foundation

@main struct LibraryTest {
    static func main() throws {
        let fm=FileManager.default
        let temp=fm.temporaryDirectory.appendingPathComponent("Midiverse-LibraryTest-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:temp,withIntermediateDirectories:true)
        defer{try? fm.removeItem(at:temp)}
        let root=temp.appendingPathComponent("library",isDirectory:true)
        let store=try NativeMusicLibraryStore(root:root)
        let audio=temp.appendingPathComponent("original.wav")
        let karaoke=temp.appendingPathComponent("karaoke.wav")
        let original=temp.appendingPathComponent("original.mid")
        let bytes=Data([0x12,0x44,0x17]),karaokeBytes=Data([0x33,0x55]),originalBytes=Data([0xAB,0xCD,0xEF])
        try bytes.write(to:audio);try karaokeBytes.write(to:karaoke);try originalBytes.write(to:original)
        // Synthetic original notes only; no user recording is used.
        let n=NativePianoNote(n:61,t:0.127831,d:0.484513,h:"R",v:0.723413)
        let source=NativeLesson(notes:[n],pedals:[NativePedal(number:64,time:0.231,value:1)],
            duration:5.25,ppq:480,tempos:[NativeTempo(tick:0,bpm:117.3)],
            meters:[NativeMeter(tick:0,numerator:3,denominator:4)],name:"Fixture")
        var p=NativeLibraryProgress();p.position=1.57;p.speed=0.75;p.level="advanced";p.hand="L";p.loop=true;p.lo=1.0;p.hi=2.75
        p.sourceStart=0.5;p.sourceEnd=4.5;p.sourcePosition=1.75;p.karaokePosition=0.9;p.tab="piano"
        let id=UUID()
        let manifest=NativeLibraryManifest(id:id,title:"Fixture",sourceName:"Fixture",sourceDisplayName:"original.wav",
            sourceDuration:5.25,wavePeaks:[0.2,0.7],karaokeRange:"Test range",lesson:NativeLibraryLesson(source),
            arrangements:["original":[n],"advanced":[n]],defaultProgress:p)
        let files=NativeLibraryFiles(source:audio,karaoke:karaoke,midi:nil,original:original,generatedMIDI:NativeMIDI.write(source))
        try store.save(manifest,files:files)
        let entries=try store.entries()
        precondition(entries.count==1 && entries[0].title=="Fixture" && entries[0].hasSource && entries[0].hasKaraoke && entries[0].hasLesson)
        let first=try store.open(id)
        defer{try? fm.removeItem(at:first.folder)}
        let restored=try first.manifest.lesson!.restored()
        precondition(restored.notes==source.notes && restored.pedals==source.pedals && restored.tempos==source.tempos && restored.meters==source.meters)
        precondition(first.manifest.arrangements["advanced"]==[n] && first.progress==p)
        let firstAudio=try Data(contentsOf:first.source!)
        let firstOriginal=try Data(contentsOf:first.original!)
        precondition(firstAudio==bytes && firstOriginal==originalBytes)
        precondition(first.source!.path.hasPrefix(fm.temporaryDirectory.path) && !first.source!.path.hasPrefix(root.path+"/"))
        // Small checkpoint writes leave media and canonical lesson unchanged.
        let priorFiles=first.manifest.assets
        p.position=2.43;p.speed=0.5
        try store.saveProgress(id:id,progress:p)
        let resumed=try store.open(id);defer{try? fm.removeItem(at:resumed.folder)}
        precondition(resumed.progress==p && resumed.manifest.assets==priorFiles)
        // Edit canonical notes without copying or replacing source/karaoke files.
        var changed=source;changed.notes[0].n=62
        try store.saveLesson(id:id,lesson:NativeLibraryLesson(changed),arrangements:["original":changed.notes],
            midi:NativeMIDI.write(changed),progress:p)
        let edited=try store.open(id);defer{try? fm.removeItem(at:edited.folder)}
        precondition(edited.manifest.lesson!.notes==changed.notes)
        precondition(edited.manifest.assets["source"]==priorFiles["source"])
        precondition(edited.manifest.assets["karaoke"]==priorFiles["karaoke"])
        precondition(edited.manifest.assets["original"]==priorFiles["original"])
        precondition(edited.manifest.assets["midi"] != priorFiles["midi"])
        // A failed replacement must not damage the previous complete generation.
        let badFiles=NativeLibraryFiles(source:temp.appendingPathComponent("nonexistent.wav"),karaoke:karaoke,midi:nil,original:original,generatedMIDI:NativeMIDI.write(source))
        do{try store.save(manifest,files:badFiles);preconditionFailure("Expected failed source copy")}catch{}
        let unchanged=try store.open(id);defer{try? fm.removeItem(at:unchanged.folder)}
        precondition(unchanged.manifest.lesson!.notes==changed.notes)
        try store.delete(id)
        let remaining=try store.entries()
        precondition(remaining.isEmpty)
        precondition(fm.fileExists(atPath:unchanged.source!.path) && fm.fileExists(atPath:audio.path))
        print("Library regression passed: exact performance state, local media, checkpoints, atomic failed save recovery, independent working copies.")
    }
}
