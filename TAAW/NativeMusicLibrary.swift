import Foundation

/// Persist the canonical lesson as values, not a MIDI round trip. MIDI ticks
/// are integral; the live transcription can contain sub-tick expression timing.
struct NativeLibraryLesson: Codable {
    struct Pedal: Codable { var number:Int; var time:Double; var value:Double }
    struct Tempo: Codable { var tick:Int; var bpm:Double }
    struct Meter: Codable { var tick:Int; var numerator:Int; var denominator:Int }
    var name:String
    var duration:Double
    var ppq:Int
    var notes:[NativePianoNote]
    var pedals:[Pedal]
    var tempos:[Tempo]
    var meters:[Meter]

    init(_ lesson:NativeLesson) {
        name=lesson.name;duration=lesson.duration;ppq=lesson.ppq;notes=lesson.notes
        pedals=lesson.pedals.map{Pedal(number:$0.number,time:$0.time,value:$0.value)}
        tempos=lesson.tempos.map{Tempo(tick:$0.tick,bpm:$0.bpm)}
        meters=lesson.meters.map{Meter(tick:$0.tick,numerator:$0.numerator,denominator:$0.denominator)}
    }

    func restored() throws -> NativeLesson {
        guard duration.isFinite,duration>=0,duration<1_000_000,ppq>0,ppq<=32767,
              notes.count<=2_000_000, Self.valid(notes,duration:duration),
              pedals.allSatisfy({$0.time.isFinite && $0.time>=0 && $0.value.isFinite}),
              tempos.allSatisfy({$0.tick>=0 && $0.bpm.isFinite && $0.bpm>0 && $0.bpm<=3000}),
              meters.allSatisfy({$0.tick>=0 && $0.numerator>0 && $0.numerator<=256 && $0.denominator>0 && $0.denominator<=1024})
        else { throw NativeLibraryError.invalid("The saved lesson is damaged.") }
        return NativeLesson(notes:notes,pedals:pedals.map{NativePedal(number:$0.number,time:$0.time,value:$0.value)},
                            duration:duration,ppq:ppq,tempos:tempos.map{NativeTempo(tick:$0.tick,bpm:$0.bpm)},
                            meters:meters.map{NativeMeter(tick:$0.tick,numerator:$0.numerator,denominator:$0.denominator)},name:name)
    }

    static func valid(_ notes:[NativePianoNote],duration:Double)->Bool {
        notes.allSatisfy{(21...108).contains($0.n) && $0.t.isFinite && $0.d.isFinite && $0.v.isFinite &&
            $0.t>=0 && $0.t<=duration+0.01 && $0.d>0 && $0.d<=duration+0.01 &&
            $0.end<=duration+0.05 && (0...1).contains($0.v)}
    }
}

struct NativeLibraryProgress: Codable, Equatable {
    var position=0.0
    var speed=1.0
    var loop=false
    var lo=0.0
    var hi=0.0
    var hand="B"
    var level="original"
    var sourceStart=0.0
    var sourceEnd=0.0
    var sourcePosition=0.0
    var karaokePosition=0.0
    var tab="studio"
    // A checkpoint is intentionally small and independent from the audio.
}

struct NativeLibraryManifest: Codable {
    var schema=1
    var id:UUID
    var revision=UUID()
    var title:String
    var updatedAt=Date()
    var sourceName:String
    var sourceDisplayName:String
    var sourceDuration:Double
    var wavePeaks:[Double]
    var karaokeRange:String
    var lesson:NativeLibraryLesson?
    var arrangements:[String:[NativePianoNote]]
    var assets:[String:String]=[:]
    var defaultProgress:NativeLibraryProgress
}

struct NativeLibraryEntry: Identifiable, Equatable {
    var id:UUID
    var title:String
    var updatedAt:Date
    var duration:Double
    var position:Double
    var hasSource:Bool
    var hasKaraoke:Bool
    var hasLesson:Bool
    var available:Bool=true
}

struct NativeLibraryFiles {
    var source:URL?=nil
    var karaoke:URL?=nil
    var midi:URL?=nil
    var original:URL?=nil
    var generatedMIDI:Data?=nil
}

struct NativeLibraryOpened {
    var manifest:NativeLibraryManifest
    var progress:NativeLibraryProgress
    var folder:URL
    var source:URL?
    var karaoke:URL?
    var midi:URL?
    var original:URL?
}

enum NativeLibraryError: LocalizedError {
    case invalid(String)
    var errorDescription:String? { switch self {case .invalid(let message):return message} }
}

/// Files are copied into private Application Support. Assets use unique names;
/// atomically replacing the manifest commits a complete new generation. The
/// old generation remains readable if copying or encoding fails.
struct NativeMusicLibraryStore {
    private struct Checkpoint:Codable {
        var id:UUID
        var progress:NativeLibraryProgress
        var updatedAt:Date
    }
    private static let lock=NSRecursiveLock()
    private let root:URL
    private let fm=FileManager.default

    init(root:URL?=nil) throws {
        if let root { self.root=root }
        else {
            let base=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            self.root=base.appendingPathComponent("MidiverseMusicLibrary",isDirectory:true)
        }
        try fm.createDirectory(at:self.root,withIntermediateDirectories:true)
        #if os(iOS)
        // The media library is local only; do not silently upload large private
        // recordings as part of the application's automatic backup.
        var local=self.root
        var values=URLResourceValues();values.isExcludedFromBackup=true
        try local.setResourceValues(values)
        #endif
    }

    private func synchronized<T>(_ body:()->T)->T {
        Self.lock.lock();defer{Self.lock.unlock()};return body()
    }
    private func synchronizedThrowing<T>(_ body:()throws->T) rethrows ->T {
        Self.lock.lock();defer{Self.lock.unlock()};return try body()
    }
    private func directory(_ id:UUID)->URL { root.appendingPathComponent(id.uuidString,isDirectory:true) }
    private func readManifest(_ id:UUID)throws->NativeLibraryManifest {
        let value=try JSONDecoder().decode(NativeLibraryManifest.self,from:Data(contentsOf:directory(id).appendingPathComponent("piece.json")))
        guard value.id==id,value.schema==1,value.sourceDuration.isFinite,value.sourceDuration>=0,
              value.sourceDuration<1_000_000,value.wavePeaks.allSatisfy({$0.isFinite}) else {
            throw NativeLibraryError.invalid("This saved piece could not be read.")
        }
        for name in value.assets.values { _=try asset(name,in:directory(id)) }
        return value
    }
    private func checkpoint(_ m:NativeLibraryManifest)->Checkpoint {
        if let bytes=try? Data(contentsOf:directory(m.id).appendingPathComponent("progress.json")),
           let value=try? JSONDecoder().decode(Checkpoint.self,from:bytes),value.id==m.id,value.updatedAt>=m.updatedAt {
            return value
        }
        return Checkpoint(id:m.id,progress:m.defaultProgress,updatedAt:m.updatedAt)
    }
    private func asset(_ name:String,in folder:URL)throws->URL {
        guard !name.isEmpty,name != ".",name != "..",!name.hasPrefix("."),
              !name.contains("/"),!name.contains("\\") else { throw NativeLibraryError.invalid("A saved file name is invalid.") }
        let url=folder.appendingPathComponent(name,isDirectory:false)
        let values=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        guard values.isRegularFile==true,values.isSymbolicLink != true else{
            throw NativeLibraryError.invalid("A saved media file is unavailable.")
        }
        return url
    }
    private func safeExtension(_ url:URL?,fallback:String)->String {
        let ext=url?.pathExtension.lowercased() ?? ""
        return !ext.isEmpty && ext.count<=12 && ext.unicodeScalars.allSatisfy{CharacterSet.alphanumerics.contains($0)} ? ext:fallback
    }
    private func writeJSON<T:Encodable>(_ value:T,at url:URL)throws {
        try JSONEncoder().encode(value).write(to:url,options:.atomic)
    }
    private func cleanOrphans(in dir:URL,using manifest:NativeLibraryManifest) {
        let keep=Set(manifest.assets.values)
        for url in (try? fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)) ?? [] {
            let name=url.lastPathComponent
            guard name.hasPrefix("asset-"),!keep.contains(name) else{continue}
            try? fm.removeItem(at:url)
        }
    }
    private func stage(_ key:String,url:URL?,generated:Data?,fallback:String,old:NativeLibraryManifest?,dir:URL,created:inout [URL])throws->String? {
        guard url != nil || generated != nil else { return nil }
        if generated==nil,let url,let previous=old?.assets[key],let existing=try? asset(previous,in:dir),
           fm.contentsEqual(atPath:existing.path,andPath:url.path) {return previous}
        let name="asset-"+key+"-"+UUID().uuidString+"."+safeExtension(generated == nil ? url:nil,fallback:fallback)
        let target=dir.appendingPathComponent(name)
        created.append(target)
        if let generated {try generated.write(to:target,options:.atomic)}
        else if let url {try fm.copyItem(at:url,to:target)}
        return name
    }

    func entries()throws->[NativeLibraryEntry] {
        try synchronizedThrowing {
            let dirs=try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey],options:[.skipsHiddenFiles])
            return dirs.compactMap{url -> NativeLibraryEntry? in
                guard let id=UUID(uuidString:url.lastPathComponent),
                      let values=try? url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
                      values.isDirectory==true,values.isSymbolicLink != true else{return nil}
                guard let m=try? readManifest(id) else{
                    return NativeLibraryEntry(id:id,title:"Unavailable piece",updatedAt:.distantPast,duration:0,position:0,hasSource:false,hasKaraoke:false,hasLesson:false,available:false)
                }
                let saved=checkpoint(m)
                return NativeLibraryEntry(id:id,title:m.title,updatedAt:max(m.updatedAt,saved.updatedAt),
                    duration:max(0,m.lesson?.duration ?? m.sourceDuration),position:saved.progress.position,
                    hasSource:m.assets["source"] != nil,hasKaraoke:m.assets["karaoke"] != nil,hasLesson:m.lesson != nil)
            }.sorted{$0.updatedAt>$1.updatedAt}
        }
    }

    func save(_ input:NativeLibraryManifest,files:NativeLibraryFiles)throws {
        try synchronizedThrowing {
            var m=input;m.revision=UUID();m.updatedAt=Date();m.assets=[:]
            let dir=directory(m.id),exists=fm.fileExists(atPath:dir.path)
            let old=exists ? try readManifest(m.id):nil // never replace an unreadable existing piece
            var created=[URL]()
            do {
                try fm.createDirectory(at:dir,withIntermediateDirectories:true)
                m.assets["source"]=try stage("source",url:files.source,generated:nil,fallback:"wav",old:old,dir:dir,created:&created)
                m.assets["karaoke"]=try stage("karaoke",url:files.karaoke,generated:nil,fallback:"wav",old:old,dir:dir,created:&created)
                m.assets["midi"]=try stage("midi",url:files.midi,generated:files.generatedMIDI,fallback:"mid",old:old,dir:dir,created:&created)
                m.assets["original"]=try stage("original",url:files.original,generated:nil,fallback:"mid",old:old,dir:dir,created:&created)
                guard m.lesson != nil || m.assets["source"] != nil else {throw NativeLibraryError.invalid("Open a recording or piece before saving.")}
                try writeJSON(m,at:dir.appendingPathComponent("piece.json"))
            }catch {
                if !exists {try? fm.removeItem(at:dir)}
                else {for url in created{try? fm.removeItem(at:url)}}
                throw error
            }
            cleanOrphans(in:dir,using:m)
        }
    }

    /// Update an edited lesson without touching large audio assets.
    func saveLesson(id:UUID,lesson:NativeLibraryLesson,arrangements:[String:[NativePianoNote]],midi:Data,progress:NativeLibraryProgress)throws {
        try synchronizedThrowing {
            var m=try readManifest(id)
            let dir=directory(id);var created=[URL]()
            do {
                m.assets["midi"]=try stage("midi",url:nil,generated:midi,fallback:"mid",old:m,dir:dir,created:&created)
                m.lesson=lesson;m.arrangements=arrangements;m.defaultProgress=progress
                m.revision=UUID();m.updatedAt=Date()
                try writeJSON(m,at:dir.appendingPathComponent("piece.json"))
            }catch {for url in created{try? fm.removeItem(at:url)};throw error}
            cleanOrphans(in:dir,using:m)
        }
    }

    func saveProgress(id:UUID,progress:NativeLibraryProgress)throws {
        try synchronizedThrowing {
            let dir=directory(id)
            guard fm.fileExists(atPath:dir.appendingPathComponent("piece.json").path) else {
                throw NativeLibraryError.invalid("The saved piece is unavailable.")
            }
            try writeJSON(Checkpoint(id:id,progress:progress,updatedAt:Date()),at:dir.appendingPathComponent("progress.json"))
        }
    }

    func open(_ id:UUID)throws->NativeLibraryOpened {
        try synchronizedThrowing {
            let m=try readManifest(id);let p=checkpoint(m).progress
            if let lesson=m.lesson { _=try lesson.restored() }
            let folder=fm.temporaryDirectory.appendingPathComponent("Midiverse-Library-"+UUID().uuidString,isDirectory:true)
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            do {
                func copy(_ kind:String,_ fallback:String,_ displayName:String)throws->URL? {
                    guard let name=m.assets[kind] else{return nil}
                    let original=try asset(name,in:directory(id))
                    let child=folder.appendingPathComponent(kind,isDirectory:true)
                    try fm.createDirectory(at:child,withIntermediateDirectories:true)
                    let clean=String(URL(fileURLWithPath:displayName).deletingPathExtension().lastPathComponent.prefix(100))
                    let safe=(clean.isEmpty || clean=="." || clean=="..") ? fallback:clean
                    let target=child.appendingPathComponent(safe+"."+safeExtension(original,fallback:fallback))
                    try fm.copyItem(at:original,to:target)
                    return target
                }
                return try NativeLibraryOpened(manifest:m,progress:p,folder:folder,
                    source:copy("source","wav",m.sourceDisplayName),
                    karaoke:copy("karaoke","wav",m.sourceName+"-karaoke.wav"),
                    midi:copy("midi","mid",m.title+"-performance.mid"),
                    original:copy("original","mid",m.title+"-original"))
            }catch {try? fm.removeItem(at:folder);throw error}
        }
    }
    func delete(_ id:UUID)throws {
        // Scope deletion to the UUID folder only. Working copies of an open
        // piece are separate, so deleting a saved entry cannot remove imports.
        try synchronizedThrowing {try fm.removeItem(at:directory(id))}
    }
}

#if os(iOS) && canImport(SwiftUI)
import SwiftUI

struct NativeMusicLibraryView: View {
    @ObservedObject var model:StudioModel
    @Environment(\.dismiss) private var dismiss
    @State private var remove:NativeLibraryEntry?
    @State private var error:String?
    @State private var search=""
    private var entries:[NativeLibraryEntry] {
        search.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? model.libraryItems :
        model.libraryItems.filter{$0.title.localizedCaseInsensitiveContains(search)}
    }
    var body:some View {
        NavigationStack {
            Group {
                if model.libraryItems.isEmpty {
                    VStack(spacing:14) {
                        Image(systemName:"music.note.list").font(.system(size:44,weight:.light)).foregroundStyle(StudioPalette.accent)
                        Text("Your music, in one place.").font(.headline)
                        Text("Open a piece and choose Save to Library. Your recordings, arrangements and practice position stay on this device.")
                            .multilineTextAlignment(.center).font(.subheadline).foregroundStyle(.secondary)
                    }.padding(30).frame(maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    List(entries) { entry in
                        Button {
                            Task {
                                do {try await model.openLibraryPiece(entry.id);dismiss()}
                                catch {self.error=error.localizedDescription}
                            }
                        } label: {
                            HStack(spacing:13) {
                                Image(systemName:entry.hasLesson ? "pianokeys":"waveform")
                                    .font(.title2).foregroundStyle(StudioPalette.accent).frame(width:36)
                                VStack(alignment:.leading,spacing:6) {
                                    Text(entry.title).font(.headline).foregroundStyle(.primary)
                                    HStack(spacing:5) {
                                        if entry.hasSource {Label("Audio",systemImage:"waveform")}
                                        if entry.hasKaraoke {Label("Karaoke",systemImage:"mic.slash")}
                                        if entry.hasLesson {Label("MIDI",systemImage:"pianokeys")}
                                        if !entry.available {Text("Unavailable")}
                                    }.font(.caption2).foregroundStyle(.secondary)
                                    if entry.hasLesson,entry.duration>0 {
                                        ProgressView(value:min(1,max(0,entry.position/entry.duration)))
                                            .tint(StudioPalette.accent)
                                        Text("Resume · "+Self.time(entry.position)+" / "+Self.time(entry.duration)).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if model.currentLibraryID==entry.id {Image(systemName:"checkmark.circle.fill").foregroundStyle(StudioPalette.accent)}
                            }.padding(.vertical,8)
                        }
                        .buttonStyle(.plain).disabled(model.librarySaving || model.importing || !entry.available)
                        .swipeActions(edge:.trailing,allowsFullSwipe:false) {
                            Button(role:.destructive){remove=entry}label:{Label("Delete",systemImage:"trash")}
                                .disabled(model.librarySaving || model.importing)
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                    }.listStyle(.insetGrouped).scrollContentBackground(.hidden)
                     .searchable(text:$search,prompt:"Find a piece")
                }
            }
            .background(.black)
            .navigationTitle("Music Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("Done"){dismiss()}.disabled(model.librarySaving || model.importing)
                }
                ToolbarItem(placement:.topBarTrailing) {
                    Button {
                        model.saveLibraryPiece()
                    } label: {Label("Save current piece",systemImage:"plus")}
                    .disabled(!model.canSaveLibraryPiece)
                }
            }
            .overlay(alignment:.bottom) {
                if model.librarySaving || model.importing {
                    HStack(spacing:10){ProgressView();Text(model.librarySaving ? "Saving…" : "Opening…")}
                        .font(.subheadline).padding().background(.regularMaterial,in:Capsule()).padding()
                }
            }
            .task { model.refreshLibrary() }
            .interactiveDismissDisabled(model.librarySaving || model.importing)
            .confirmationDialog("Delete this saved piece?",isPresented:Binding(get:{remove != nil},set:{if !$0{remove=nil}}),titleVisibility:.visible) {
                if let entry=remove {
                    Button("Delete \(entry.title)",role:.destructive) {
                        do {try model.deleteLibraryPiece(entry.id)}
                        catch {self.error=error.localizedDescription}
                        remove=nil
                    }
                }
                Button("Cancel",role:.cancel){remove=nil}
            } message:{Text("This removes the library copy and its saved practice progress. Your imported originals outside Midiverse are not changed.")}
            .alert("Library",isPresented:Binding(get:{error != nil},set:{if !$0{error=nil}})) {
                Button("OK",role:.cancel){error=nil}
            } message:{Text(error ?? "")}
        }.tint(StudioPalette.accent).preferredColorScheme(.dark)
    }
    private static func time(_ value:Double)->String {
        let seconds=Int(value.isFinite ? min(1_000_000,max(0,value)):0)
        return String(format:"%d:%02d",seconds/60,seconds%60)
    }
}
#endif
