import SwiftUI
import Accelerate
import QuartzCore
import UIKit
import UniformTypeIdentifiers
import AVFoundation
import CoreMedia
import AudioToolbox
import PhotosUI
import CoreTransferable

// Photos provides a temporary movie URL. Copy only the selected video before
// the provider releases it; stage/extract it immediately and delete the copy.
struct PickedVideo: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-Photo-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(received.file.lastPathComponent)
            do { try FileManager.default.copyItem(at: received.file, to: target) }
            catch { try? FileManager.default.removeItem(at: folder); throw error }
            return PickedVideo(url: target)
        }
    }
}
struct PickedSheetImage: Transferable {
    let url:URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType:.image) { received in
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-Photo-"+UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let target=folder.appendingPathComponent(received.file.lastPathComponent)
            do{try FileManager.default.copyItem(at:received.file,to:target)}
            catch{try? FileManager.default.removeItem(at:folder);throw error}
            return PickedSheetImage(url:target)
        }
    }
}
struct SharedExport: Identifiable {
    let id = UUID()
    let url: URL
}
enum StudioTab: String { case studio, piano }

enum ImportKind: String, Identifiable { case audio, midi, video, sheet; var id: String { rawValue } }

// MARK: - Source range editing (pure state, independently testable)
enum StudioRangeEndpoint: Hashable {
    case start, end
}

struct StudioRangeDraft {
    private(set) var active: StudioRangeEndpoint?
    private var initialText = ""

    mutating func begin(_ field: StudioRangeEndpoint, text: String) {
        active = field
        initialText = text
    }

    // Consume the draft exactly once. Done followed by focus loss cannot
    // replay the previous display value or mutate the other endpoint.
    mutating func finish(_ field: StudioRangeEndpoint, text: String) -> Double? {
        guard active == field else { return nil }
        active = nil
        guard text != initialText else { return nil }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard let value = Double(cleaned), value.isFinite else { return nil }
        return value
    }
}

func clampedStudioEndpoint(_ field: StudioRangeEndpoint, requested: Double,
                           start: Double, end: Double, duration: Double) -> Double {
    let total = max(0, duration)
    let gap = min(0.1, total)
    switch field {
    case .start:
        return max(0, min(requested, max(0, min(total, end) - gap)))
    case .end:
        return min(total, max(requested, min(total, max(0, start) + gap)))
    }
}
// MARK: - Source range editing end

private final class ProcessingCancellation: @unchecked Sendable {
    private let lock=NSLock()
    private var value=false
    func cancel(){lock.lock();value=true;lock.unlock()}
    func cancelled()->Bool{lock.lock();defer{lock.unlock()};return value}
}

@MainActor final class StudioModel: NSObject, ObservableObject {
    @Published var studioState=NativeStudioState()
    @Published var pianoState=NativePianoState()
    @Published var pianoNotes:[NativePianoNote]=[]
    @Published var wavePeaks:[Double]=[]
    @Published var ready=false
    @Published var selectedTab:StudioTab = .studio
    @Published var failure:String?
    @Published var notice:String?
    @Published var sharing:SharedExport?
    @Published var importing=false
    @Published var importStatus="Opening file…"
    @Published var sheetImportCancellable=false
    @Published var guidedPractice=NativePracticeSession()
    @Published var midiInputStatus="No MIDI keyboard · on-screen keys also work"
    private var guidedMIDI:NativeGuidedMIDIInput?
    @Published private(set) var libraryItems:[NativeLibraryEntry]=[]
    @Published private(set) var currentLibraryID:UUID?
    @Published private(set) var librarySaving=false

    private var sourceURL:URL?, sourceFolder:URL?, karaokeURL:URL?, midiURL:URL?
    private var sourcePlayer:AVAudioPlayer?, karaokePlayer:AVAudioPlayer?
    private var sourceName="Recording"
    private var lesson:NativeLesson?
    private var arrangements=[String:[NativePianoNote]]()
    private var beatGrid=[NativeBeat]()
    private let grand=NativeGrandPlayer()
    private let tabHaptic=UISelectionFeedbackGenerator()
    private var timer:Timer?
    private var anchorTime=0.0,anchorPosition=0.0
    private var playToken=0,scheduledIndex=0
    private var processing:ProcessingCancellation?
    private var lastPrefetch=0.0
    private var interruptedObserver:NSObjectProtocol?
    private var started=false
    private var libraryStore:NativeMusicLibraryStore?
    private var originalImportedURL:URL?, originalImportedFolder:URL?, libraryWorkingFolder:URL?
    private var lastLibraryProgress:NativeLibraryProgress?
    private var lastLibraryCheckpointTime=0.0

    // Note editing operates on the Original lesson, not an arranged octave.
    @Published private(set) var noteEditingActive = false
    @Published private(set) var canUndoNoteEdit = false
    private var noteEditorRevision = UUID()
    private var noteEditorHistory: [NativeLesson] = []
    private var noteReviewCursor = -1

    var noteReviewCount: Int {
        lesson?.notes.filter(NativeNoteEditing.shouldReview).count ?? 0
    }
    func beginNoteEditing() {
        guard ready, !importing, !studioState.busy, !librarySaving, lesson != nil else { return }
        stopAll()
        if pianoState.level != "original" { setDifficulty("original") }
        guard pianoState.level == "original" else { return }
        noteReviewCursor = -1
        noteEditingActive = true
        pianoState.status = "Editing · tap a falling note"
    }
    func endNoteEditing() {
        guard noteEditingActive else { return }
        noteEditingActive = false
        if pianoState.loaded && !pianoState.playing {
            pianoState.status = "Paused · " + formatTime(pianoState.position)
        }
    }
    func resetNoteEditor() {
        noteEditorRevision = UUID()
        noteEditingActive = false
        noteEditorHistory.removeAll()
        canUndoNoteEdit = false
        noteReviewCursor = -1
    }
    func noteSelectionForEditing(_ index: Int) -> NativeNoteSelection? {
        guard noteEditingActive, !importing, !studioState.busy, !librarySaving, pianoState.level == "original",
              let lesson, lesson.notes.indices.contains(index), pianoNotes.indices.contains(index),
              lesson.notes[index] == pianoNotes[index] else { return nil }
        return NativeNoteSelection(index: index, revision: noteEditorRevision, note: lesson.notes[index])
    }
    func nextReviewNote() -> NativeNoteSelection? {
        guard noteEditingActive, let lesson else { return nil }
        let candidates = lesson.notes.indices.filter { NativeNoteEditing.shouldReview(lesson.notes[$0]) }
        guard let index = candidates.first(where: { $0 > noteReviewCursor }) ?? candidates.first,
              let selection = noteSelectionForEditing(index) else { return nil }
        noteReviewCursor = index
        // Place the selected note within the visible falling-note window.
        setPosition(max(0, selection.note.t - 0.55))
        return selection
    }
    func nearestEditableNote() -> NativeNoteSelection? {
        guard noteEditingActive, let lesson else { return nil }
        let notes = lesson.notes
        let pos = pianoState.position
        let available = notes.indices.filter {
            (pianoState.hand == "B" || notes[$0].h == pianoState.hand)
        }
        let index = available.first(where: { notes[$0].t >= pos - 0.000001 })
            ?? available.last
        guard let index, let selection = noteSelectionForEditing(index) else { return nil }
        setPosition(max(0, selection.note.t - 0.55))
        return selection
    }
    func applyNoteEdit(_ selection: NativeNoteSelection, replacement: NativePianoNote?) -> String? {
        guard noteEditingActive, !importing, !studioState.busy, !librarySaving, pianoState.level == "original",
              selection.revision == noteEditorRevision, let previous = lesson else {
            return "The piece changed. Close this editor and select the note again."
        }
        do {
            let changed = try NativeNoteEditing.revised(previous, index: selection.index,
                                                        expected: selection.note, replacing: replacement)
            if changed.notes == previous.notes { return nil }
            try commitEditedLesson(changed)
            noteEditorHistory.append(previous)
            if noteEditorHistory.count > 12 { noteEditorHistory.removeFirst(noteEditorHistory.count-12) }
            canUndoNoteEdit = true
            pianoState.status = "Note corrected · original updated"
            noteEditorDidCommit()
            return nil
        } catch { return error.localizedDescription }
    }
    func undoNoteEdit() {
        guard !importing, !studioState.busy, !librarySaving, let previous = noteEditorHistory.last else { return }
        do {
            try commitEditedLesson(previous)
            noteEditorHistory.removeLast()
            canUndoNoteEdit = !noteEditorHistory.isEmpty
            pianoState.status = "Correction undone"
            noteEditorDidCommit()
        } catch { notice = "Cannot undo note correction: \(error.localizedDescription)" }
    }
    private func commitEditedLesson(_ value: NativeLesson) throws {
        // Stage and atomically write first; the old lesson and working file are
        // retained if disk space or file creation fails.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-MIDI-"+UUID().uuidString,isDirectory:true)
        let base = String(URL(fileURLWithPath:value.name).lastPathComponent.prefix(100))
        let file = dir.appendingPathComponent((base.isEmpty ? "Piece" : base)+"-edited.mid")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try NativeMIDI.write(value).write(to: file, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        stopAll()
        if let old = midiURL, old.deletingLastPathComponent().lastPathComponent.hasPrefix("Midiverse-MIDI-") {
            try? FileManager.default.removeItem(at: old.deletingLastPathComponent())
        }
        midiURL = file
        studioState.canSaveMidi = true
        lesson = value
        guidedPractice=NativePracticeSession()
        arrangements = ["original": value.notes]
        pianoNotes = value.notes
        pianoState.level = "original"
        pianoState.revision += 1
        pianoState.details = "\(value.notes.count) notes · manually reviewed source"
        noteEditorRevision = UUID()
        noteReviewCursor = -1
        setPosition(pianoState.position)
    }
    private func noteEditorDidCommit() {
        persistLibraryLessonIfSaved()
    }
    func exportEditedMidi() {
        guard !importing, !studioState.busy, let midiURL else { return }
        export(midiURL)
    }


    func start(){
        guard !started else{return};started=true;failure=nil
        do{
            _=try assetURL("dettato/transcriber.onnx");_=try assetURL("separator/vocals.onnx");_=try assetURL("grand/manifest.json")
            try AVAudioSession.sharedInstance().setCategory(.playback,mode:.default)
            ready=true
            connectGuidedMIDI()
            refreshLibrary()
            tabHaptic.prepare()
            timer=Timer(timeInterval:0.016,repeats:true){[weak self] _ in
                Task{@MainActor in self?.tick()}
            }
            if let timer{RunLoop.main.add(timer,forMode:.common)}
            interruptedObserver=NotificationCenter.default.addObserver(forName:AVAudioSession.interruptionNotification,object:nil,queue:.main){[weak self] n in
                if let value=n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,value==AVAudioSession.InterruptionType.began.rawValue{
                    Task{@MainActor in self?.stopAll()}
                }
            }
        }catch{failure=error.localizedDescription}
    }
    func retry(){
        guard !studioState.busy,!importing,!librarySaving else{processing?.cancel();notice="Wait for the current task before restarting.";return}
        stopAll();checkpointLibraryProgress(force:true);detachLibrarySession();grand.release();cleanupWorkingFiles();resetNoteEditor()
        lesson=nil;arrangements=[:];beatGrid=[];wavePeaks=[];pianoNotes=[]
        studioState=NativeStudioState();pianoState=NativePianoState();guidedPractice=NativePracticeSession();selectedTab = .studio
        ready=true;failure=nil
    }
    private func cleanupWorkingFiles(){
        sourcePlayer=nil;karaokePlayer=nil
        if let folder=sourceFolder{try? FileManager.default.removeItem(at:folder)}
        if let url=karaokeURL{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        if let url=midiURL{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        if let folder=originalImportedFolder{try? FileManager.default.removeItem(at:folder)}
        if let folder=libraryWorkingFolder{try? FileManager.default.removeItem(at:folder)}
        sourceURL=nil;sourceFolder=nil;karaokeURL=nil;midiURL=nil
        originalImportedURL=nil;originalImportedFolder=nil;libraryWorkingFolder=nil
    }
    func selectTab(_ tab:StudioTab){
        guard ready,tab != selectedTab else{return}
        // Update selection and deliver one soft system selection tick immediately.
        selectedTab=tab
        if tab != .piano { endNoteEditing() }
        tabHaptic.selectionChanged()
        tabHaptic.prepare()
        // Avoid synchronously stopping dozens of unused audio nodes and
        // publishing redundant playback state on every idle tab switch.
        if guidedPractice.isActive || pianoState.playing || pianoState.loading || studioState.sourcePlaying ||
            studioState.karaokePlaying || grand.hasPendingVoices {
            stopAll()
        }
        checkpointLibraryProgress(force:true)
    }
    func importPhotoMedia(_ item:PhotosPickerItem){
        guard ready,!importing,!studioState.busy,!librarySaving else{return}
        checkpointLibraryProgress(force:true)
        let isImage=item.supportedContentTypes.contains(where:{$0.conforms(to:.image)})
        importing=true;importStatus=isImage ? "Loading sheet photo…":"Loading video from Photos…"
        Task{
            do{
                if isImage{
                    guard let picture=try await item.loadTransferable(type:PickedSheetImage.self) else{throw StudioError.message("Photo could not be opened.")}
                    importing=false;importFile(picture.url,as:.sheet,temporaryFolder:picture.url.deletingLastPathComponent())
                }else{
                    guard let video=try await item.loadTransferable(type:PickedVideo.self) else{throw StudioError.message("Video could not be opened.")}
                    importing=false;importFile(video.url,as:.video,temporaryFolder:video.url.deletingLastPathComponent())
                }
            }catch{importing=false;notice=error.localizedDescription}
        }
    }
    nonisolated private static func overview(_ url:URL)throws->(Double,[Double]){
        let file=try AVAudioFile(forReading:url,commonFormat:.pcmFormatFloat32,interleaved:false)
        let duration=Double(file.length)/file.processingFormat.sampleRate
        guard file.length>0,duration.isFinite,duration>0 else{throw StudioError.message("No audio was found.")}
        let n=160,sz=min(65536,Int(file.length)),channels=min(2,Int(file.processingFormat.channelCount))
        guard let buffer=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(max(1,sz))) else{throw StudioError.message("Unable to read audio waveform.")}
        var peaks=[Double](repeating:0,count:n)
        for i in 0..<n{
            let a=Int64(i)*file.length/Int64(n),b=min(file.length,Int64(i+1)*file.length/Int64(n))
            file.framePosition=a;var cursor=a
            while cursor<b{
                let count=AVAudioFrameCount(min(Int64(sz),b-cursor));try file.read(into:buffer,frameCount:count)
                guard let p=buffer.floatChannelData,buffer.frameLength>0 else{break}
                for c in 0..<channels{var peak:Float=0;vDSP_maxmgv(p[c],1,&peak,vDSP_Length(buffer.frameLength));peaks[i]=max(peaks[i],Double(peak))}
                cursor+=Int64(buffer.frameLength)
            }
        }
        let maxPeak=max(0.02,peaks.max() ?? 0)
        return(duration,peaks.map{$0/maxPeak})
    }
    func importFile(_ source:URL,as kind:ImportKind,temporaryFolder:URL?=nil){
        guard ready,!importing,!studioState.busy,!librarySaving else{notice="Please wait for the current task to finish.";return}
        stopAll();checkpointLibraryProgress(force:true);importing=true;importStatus="Opening file…"
        let name=source.lastPathComponent
        let type=UTType(filenameExtension:source.pathExtension)
        let isSheet=kind == .sheet || type?.conforms(to:.image)==true || type?.conforms(to:.pdf)==true || ["pdf","jpg","jpeg","png","heic","heif","tiff","tif","bmp","webp"].contains(source.pathExtension.lowercased())
        Task{
            do{
                if isSheet{
                    grand.release()
                    let cancellation=ProcessingCancellation();processing=cancellation
                    sheetImportCancellable=true
                    defer{sheetImportCancellable=false;if processing===cancellation{processing=nil}}
                    importStatus="Preparing sheet recognition…"
                    let progress:(String)->Void={[weak self] message in
                        DispatchQueue.main.async{guard let self,self.processing===cancellation,!cancellation.cancelled() else{return};self.importStatus=message}
                    }
                    let result=try await Task.detached(priority:.userInitiated){()->(NativeSheetResult,URL,URL) in
                        let scoped=source.startAccessingSecurityScopedResource();defer{if scoped{source.stopAccessingSecurityScopedResource()};if let temporaryFolder{try? FileManager.default.removeItem(at:temporaryFolder)}}
                        let scan=try NativeSheetReader.read(source,cancel:cancellation.cancelled,progress:progress)
                        if cancellation.cancelled(){throw CancellationError()}
                        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-MIDI-"+UUID().uuidString,isDirectory:true)
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                        let midi=folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent+"-sheet.mid")
                        let originalFolder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-Original-"+UUID().uuidString,isDirectory:true)
                        do{
                            try NativeMIDI.write(scan.lesson).write(to:midi)
                            try FileManager.default.createDirectory(at:originalFolder,withIntermediateDirectories:true)
                            let original=originalFolder.appendingPathComponent(name);try FileManager.default.copyItem(at:source,to:original)
                            return(scan,midi,original)
                        }catch{
                            try? FileManager.default.removeItem(at:folder);try? FileManager.default.removeItem(at:originalFolder);throw error
                        }
                    }.value
                    if cancellation.cancelled(){
                        try? FileManager.default.removeItem(at:result.1.deletingLastPathComponent())
                        try? FileManager.default.removeItem(at:result.2.deletingLastPathComponent());throw CancellationError()
                    }
                    detachLibrarySession();cleanupWorkingFiles();wavePeaks=[];studioState=NativeStudioState()
                    originalImportedURL=result.2;originalImportedFolder=result.2.deletingLastPathComponent()
                    sourceName=result.0.lesson.name
                    midiURL=result.1;studioState.canSaveMidi=true;studioState.status=result.0.summary
                    loadLesson(result.0.lesson)
                    pianoState.status=result.0.summary
                    selectedTab = .piano
                    notice=result.0.warning
                }else if kind == .midi || ["mid","midi"].contains(source.pathExtension.lowercased()){
                    let result=try await Task.detached(priority:.userInitiated){()->(NativeLesson,URL,URL) in
                        let scoped=source.startAccessingSecurityScopedResource();defer{if scoped{source.stopAccessingSecurityScopedResource()};if let temporaryFolder{try? FileManager.default.removeItem(at:temporaryFolder)}}
                        let bytes=try Data(contentsOf:source)
                        let lesson=try NativeMIDI.read(bytes,name:source.deletingPathExtension().lastPathComponent)
                        let originalFolder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-Original-"+UUID().uuidString,isDirectory:true)
                        let midiFolder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-MIDI-"+UUID().uuidString,isDirectory:true)
                        do{
                            try FileManager.default.createDirectory(at:originalFolder,withIntermediateDirectories:true)
                            try FileManager.default.createDirectory(at:midiFolder,withIntermediateDirectories:true)
                            let original=originalFolder.appendingPathComponent(name),midi=midiFolder.appendingPathComponent(name)
                            try bytes.write(to:original);try bytes.write(to:midi)
                            return(lesson,midi,original)
                        }catch{
                            try? FileManager.default.removeItem(at:originalFolder);try? FileManager.default.removeItem(at:midiFolder);throw error
                        }
                    }.value
                    detachLibrarySession();cleanupWorkingFiles();wavePeaks=[];studioState=NativeStudioState()
                    midiURL=result.1;originalImportedURL=result.2;originalImportedFolder=result.2.deletingLastPathComponent()
                    sourceName=result.0.name
                    studioState.canSaveMidi=true;loadLesson(result.0);studioState.status="MIDI loaded · \(result.0.notes.count) notes.";selectedTab = .piano
                }else{
                    let result=try await Task.detached(priority:.userInitiated){()->(URL,URL,String,Double,[Double]) in
                        let scoped=source.startAccessingSecurityScopedResource();defer{if scoped{source.stopAccessingSecurityScopedResource()};if let temporaryFolder{try? FileManager.default.removeItem(at:temporaryFolder)}}
                        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-Source-"+UUID().uuidString,isDirectory:true)
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                        do{
                            let local=folder.appendingPathComponent(name);try FileManager.default.copyItem(at:source,to:local)
                            let type=UTType(filenameExtension:source.pathExtension)
                            let isVideo=kind == .video || type?.conforms(to:.movie)==true || type?.conforms(to:.video)==true || ["mp4","mov","m4v","avi","mkv","webm","3gp"].contains(source.pathExtension.lowercased())
                            var audio=local
                            if isVideo{
                                audio=folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent+"-audio.wav")
                                try Self.transcodeLocalAudio(local,to:audio);try? FileManager.default.removeItem(at:local)
                            }
                            var description:(Double,[Double])
                            do{description=try Self.overview(audio)}catch{
                                let converted=folder.appendingPathComponent("Decoded.wav")
                                try Self.transcodeLocalAudio(audio,to:converted);audio=converted;description=try Self.overview(audio)
                            }
                            return(audio,folder,isVideo ? audio.lastPathComponent:name,description.0,description.1)
                        }catch{try? FileManager.default.removeItem(at:folder);throw error}
                    }.value
                    // Keep the old source and lesson until the replacement is playable.
                    let player:AVAudioPlayer
                    do{player=try AVAudioPlayer(contentsOf:result.0);player.prepareToPlay()}
                    catch{try? FileManager.default.removeItem(at:result.1);throw error}
                    detachLibrarySession();cleanupWorkingFiles()
                    resetNoteEditor();guidedPractice=NativePracticeSession()
                    lesson=nil;arrangements=[:];beatGrid=[];pianoNotes=[];pianoState=NativePianoState()
                    sourceURL=result.0;sourceFolder=result.1;sourceName=URL(fileURLWithPath:result.2).deletingPathExtension().lastPathComponent
                    let originalCandidate=result.1.appendingPathComponent(name)
                    if originalCandidate != result.0 && FileManager.default.fileExists(atPath:originalCandidate.path) {
                        originalImportedURL=originalCandidate // retained encoded audio if native decoding required a WAV
                    }
                    sourcePlayer=player
                    wavePeaks=result.4;studioState=NativeStudioState()
                    studioState.loaded=true;studioState.name=result.2;studioState.duration=result.3;studioState.a=0;studioState.b=result.3
                    studioState.status="Drag the range handles, then remove vocals or convert audio to MIDI."
                    selectedTab = .studio
                }
            }catch{if error is CancellationError{notice="Sheet recognition cancelled."}else{notice="Could not open \(name): \(error.localizedDescription)"}}
            importing=false
        }
    }
    func command(_ name:String,_ a:Any=NSNull(),_ b:Any=NSNull(),_ which:String=""){
        guard ready else{return}
        if librarySaving && name != "stop"{return}
        if studioState.busy && !["cancel","stop"].contains(name){return}
        if importing && name != "stop" && name != "cancel"{return}
        defer{
            if ["difficulty","pianoPlay","hand","loop","stop","sourcePlay","karaokePlay","sourceStart","sourceEnd"].contains(name){
                checkpointLibraryProgress(force:true)
            }else if ["sourceRange","sourceSeek","karaokeSeek","seek","speed","loopRange"].contains(name){
                checkpointLibraryProgress()
            }
        }
        func number(_ value:Any)->Double?{if let n=value as? Double,n.isFinite{return n};if let n=value as? Int{return Double(n)};return nil}
        switch name{
        case "sourceRange":if let a=number(a),let b=number(b){setSourceRange(a,b)}
        case "sourceStart":
            if let value=number(a),studioState.loaded {
                let start=clampedStudioEndpoint(.start,requested:value,start:studioState.a,end:studioState.b,duration:studioState.duration)
                setSourceRange(start,studioState.b)
            }
        case "sourceEnd":
            if let value=number(a),studioState.loaded {
                let end=clampedStudioEndpoint(.end,requested:value,start:studioState.a,end:studioState.b,duration:studioState.duration)
                setSourceRange(studioState.a,end)
            }
        case "sourcePlay":toggleSource()
        case "sourceSeek":if let v=number(a){sourcePlayer?.currentTime=studioState.a+bounded(v,0,max(0,studioState.b-studioState.a));studioState.sourcePosition=sourcePlayer.map{max(0,$0.currentTime-studioState.a)} ?? 0}
        case "karaokePlay":toggleKaraoke()
        case "karaokeSeek":if let t=number(a),let p=karaokePlayer{p.currentTime=bounded(t,0,p.duration);studioState.karaokePosition=p.currentTime}
        case "separate":process(separate:true,karaoke:false)
        case "direct":process(separate:false,karaoke:false)
        case "transcribe":process(separate:false,karaoke:true)
        case "saveKaraoke":if let url=karaokeURL{export(url)}
        case "saveMidi":if let url=midiURL{export(url)}
        case "cancel":processing?.cancel();if importing{importStatus="Cancelling…"}else{studioState.status="Cancelling…"}
        case "stop":stopAll()
        case "difficulty":if let level=a as? String{setDifficulty(level)}
        case "pianoPlay":togglePiano()
        case "seek":if let t=number(a){seekPiano(t)}
        case "speed":if let speed=number(a){setSpeed(speed)}
        case "hand":if let hand=a as? String,["B","L","R"].contains(hand),hand != pianoState.hand{stopGuidedPractice();guidedPractice=NativePracticeSession();pianoState.hand=hand;grand.stopVoices();resetSchedule()}
        case "loop":stopGuidedPractice();pianoState.loop.toggle();if pianoState.loop && (pianoState.position<pianoState.lo || pianoState.position>=pianoState.hi){seekPiano(pianoState.lo)}
        case "loopRange":
            if let a=number(a),let b=number(b),pianoState.loaded{
                pausePiano();let minLength=min(0.1,pianoState.duration)
                pianoState.lo=bounded(a,0,max(0,pianoState.duration-minLength))
                pianoState.hi=bounded(b,pianoState.lo+minLength,pianoState.duration)
                pianoState.loop=true;pianoState.preview=true;setPosition(which=="end" ? pianoState.hi:pianoState.lo)
                pianoState.status="Loop preview · "+String(format:"%.2fs",pianoState.position)
            }
        case "key":
            if let p=number(a),p>=21 && p<=108{if guidedPractice.isActive{guidedPracticePress(Int(p))};tapKey(Int(p))}
        default:break
        }
    }
    private func setSourceRange(_ a:Double,_ b:Double){
        guard studioState.loaded else{return}
        let minLength=min(0.1,studioState.duration)
        studioState.a=bounded(a,0,max(0,studioState.duration-minLength));studioState.b=bounded(b,studioState.a+minLength,studioState.duration)
        if let player=sourcePlayer{
            if !player.isPlaying || player.currentTime<studioState.a || player.currentTime>=studioState.b{player.currentTime=studioState.a}
            studioState.sourcePosition=max(0,player.currentTime-studioState.a)
        }
    }
    private func toggleSource(){
        guard let player=sourcePlayer else{return}
        if player.isPlaying{player.pause();studioState.sourcePlaying=false;return}
        pausePiano();karaokePlayer?.pause();studioState.karaokePlaying=false
        if player.currentTime<studioState.a || player.currentTime>=studioState.b-0.005{player.currentTime=studioState.a}
        do{try AVAudioSession.sharedInstance().setActive(true);studioState.sourcePlaying=player.play()}catch{studioState.status=error.localizedDescription}
    }
    private func toggleKaraoke(){
        guard let player=karaokePlayer else{return}
        if player.isPlaying{player.pause();studioState.karaokePlaying=false;return}
        pausePiano();sourcePlayer?.pause();studioState.sourcePlaying=false
        if player.currentTime>=player.duration-0.005{player.currentTime=0}
        do{try AVAudioSession.sharedInstance().setActive(true);studioState.karaokePlaying=player.play()}catch{studioState.status=error.localizedDescription}
    }
    private func stopAll(){
        pausePiano();sourcePlayer?.pause();karaokePlayer?.pause();studioState.sourcePlaying=false;studioState.karaokePlaying=false
        checkpointLibraryProgress(force:true)
    }
    private func process(separate:Bool,karaoke:Bool){
        guard !studioState.busy,let url=karaoke ? karaokeURL:sourceURL else{return}
        stopAll();grand.release()
        let a=karaoke ? 0:studioState.a,b=karaoke ? studioState.karaokeDuration:studioState.b,name=sourceName
        let cancellation=ProcessingCancellation();processing=cancellation;studioState.busy=true;studioState.canCancel=true
        studioState.status=separate ? "Loading native vocal-removal model…":"Preparing native professional transcription…"
        let progress:(String)->Void = {[weak self] message in
            DispatchQueue.main.async{guard let self,self.processing===cancellation,!cancellation.cancelled() else{return};self.studioState.status=message}
        }
        Task{
            var succeeded=false
            do{
                if separate{
                    let output=try await Task.detached(priority:.userInitiated){
                        let clip=try PCMClip.read(url,start:a,end:b)
                        let instrumental=try NativeMDXSeparator.separate(clip,cancel:cancellation.cancelled,progress:progress)
                        if cancellation.cancelled(){throw CancellationError()}
                        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-Karaoke-"+UUID().uuidString,isDirectory:true)
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                        let output=folder.appendingPathComponent(name+"-karaoke.wav")
                        try instrumental.writeWAV(output);return output
                    }.value
                    guard !cancellation.cancelled() else{try? FileManager.default.removeItem(at:output.deletingLastPathComponent());throw CancellationError()}
                    if let old=karaokeURL{try? FileManager.default.removeItem(at:old.deletingLastPathComponent())}
                    karaokeURL=output;karaokePlayer=try AVAudioPlayer(contentsOf:output);karaokePlayer?.prepareToPlay()
                    studioState.karaoke=true;studioState.karaokePosition=0;studioState.karaokeDuration=karaokePlayer?.duration ?? 0
                    studioState.karaokeRange=String(format:"Karaoke instrumental · %.2fs – %.2fs",a,b)
                    studioState.status=String(format:"Karaoke ready · full %.2fs selection processed.",studioState.karaokeDuration)
                    if let old=midiURL{try? FileManager.default.removeItem(at:old.deletingLastPathComponent())};midiURL=nil;studioState.canSaveMidi=false
                }else{
                    let result=try await Task.detached(priority:.userInitiated){()->(NativeLesson,URL) in
                        let clip=try PCMClip.read(url,start:a,end:b)
                        let (notes,pedals)=try NativeProfessionalTranscriber.transcribe(clip,cancel:cancellation.cancelled,progress:progress)
                        if cancellation.cancelled(){throw CancellationError()}
                        progress("Analyzing source tempo and meter")
                        let mono=try clip.resampled(22050,mono:true)
                        let fallback=try NativeRhythm.estimate(mono.mono,notes:notes,duration:clip.duration)
                        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-MIDI-"+UUID().uuidString,isDirectory:true)
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                        do{
                            let rhythmURL=folder.appendingPathComponent("rhythm.wav");try mono.writeWAV(rhythmURL)
                            let rhythm=await NativeRhythm.apple(rhythmURL,fallback:fallback,duration:clip.duration)
                            try? FileManager.default.removeItem(at:rhythmURL)
                            if cancellation.cancelled(){throw CancellationError()}
                            let lesson=NativeLesson.transcribed(notes,pedals:pedals,duration:clip.duration,name:name,tempos:rhythm.tempos,meters:rhythm.meters)
                            let midi=folder.appendingPathComponent(name+"-performance.mid")
                            try NativeMIDI.write(lesson).write(to:midi)
                            return(lesson,midi)
                        }catch{try? FileManager.default.removeItem(at:folder);throw error}
                    }.value
                    if cancellation.cancelled(){try? FileManager.default.removeItem(at:result.1.deletingLastPathComponent());throw CancellationError()}
                    if let old=midiURL{try? FileManager.default.removeItem(at:old.deletingLastPathComponent())}
                    midiURL=result.1;studioState.canSaveMidi=true;loadLesson(result.0)
                    studioState.status="MIDI ready · \(result.0.notes.count) source notes · Original performance."
                    selectedTab = .piano
                }
                succeeded=true
            }catch{
                studioState.status=cancellation.cancelled() || error is CancellationError ? "Processing cancelled.":"Processing could not finish: "+error.localizedDescription
            }
            if processing===cancellation{processing=nil;studioState.busy=false;studioState.canCancel=false}
            if succeeded,currentLibraryID != nil{saveLibraryPiece()}
        }
    }
    private func export(_ url:URL){
        do{
            let dir=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-Export-"+UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            let output=dir.appendingPathComponent(url.lastPathComponent);try FileManager.default.copyItem(at:url,to:output)
            sharing=SharedExport(url:output)
        }catch{notice="Couldn't export: "+error.localizedDescription}
    }
    func cleanupExport(_ url:URL){if url.deletingLastPathComponent().lastPathComponent.hasPrefix("Midiverse-Export-"){try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}}
    private func loadLesson(_ value:NativeLesson){
        resetNoteEditor()
        pausePiano();guidedPractice=NativePracticeSession();grand.release();lesson=value;beatGrid=value.beatGrid
        arrangements=["original":value.notes];pianoNotes=value.notes;pianoState=NativePianoState();pianoState.loaded=true;pianoState.duration=value.duration;pianoState.hi=value.duration
        pianoState.level="original";pianoState.details=NativeArrangement.details(value.notes,level:"original");pianoState.status="Ready · grand piano";setPosition(0)
    }
    private func setDifficulty(_ level:String){
        guard let lesson,NativeArrangement.descriptions[level] != nil else{return}
        if level != "original" { endNoteEditing() }
        pausePiano()
        guidedPractice=NativePracticeSession()
        if arrangements[level]==nil{arrangements[level]=NativeArrangement.arrange(lesson,level:level)}
        guard let notes=arrangements[level],!notes.isEmpty else{pianoState.status="No playable notes for this arrangement.";return}
        pianoNotes=notes;pianoState.level=level;pianoState.revision+=1;pianoState.details=NativeArrangement.details(notes,level:level);resetSchedule()
        pianoState.status="Ready · "+level
    }
    private func visibleNotes()->[NativePianoNote]{pianoNotes.filter{pianoState.hand=="B" || $0.h==pianoState.hand}}
    private func resetSchedule(){scheduledIndex=pianoNotes.firstIndex{$0.t>=max(0,pianoState.position-0.035)} ?? pianoNotes.count}
    private func setPosition(_ t:Double){
        pianoState.position=bounded(t,0,pianoState.duration);anchorPosition=pianoState.position;anchorTime=CACurrentMediaTime();grand.stopVoices();resetSchedule();updateMeasure()
    }
    private func setSpeed(_ value:Double){
        let speed=bounded(value,0.25,1.25)
        anchorPosition=pianoState.position;anchorTime=CACurrentMediaTime();pianoState.speed=speed
        if pianoState.playing{grand.stopVoices();resetSchedule();pianoState.status="Playing · \(Int((speed*100).rounded()))%"}
    }
    private func seekPiano(_ t:Double){
        stopGuidedPractice()
        let playing=pianoState.playing
        if playing{pausePiano()}
        pianoState.preview=false;setPosition(t)
        if playing{startPiano()}
    }
    private func pausePiano(){
        stopGuidedPractice()
        playToken+=1;pianoState.playing=false;pianoState.loading=false;grand.stopVoices()
        if pianoState.loaded{pianoState.status="Paused · "+formatTime(pianoState.position)}
    }
    private func togglePiano(){if pianoState.playing || pianoState.loading{pausePiano()}else{startPiano()}}
    private func startPiano(){
        stopGuidedPractice()
        endNoteEditing()
        guard pianoState.loaded,!visibleNotes().isEmpty else{pianoState.status="No notes for this hand.";return}
        sourcePlayer?.pause();karaokePlayer?.pause();studioState.sourcePlaying=false;studioState.karaokePlaying=false
        if pianoState.position>=pianoState.duration-0.08 || pianoState.loop && (pianoState.position<pianoState.lo || pianoState.position>=pianoState.hi-0.06){setPosition(pianoState.loop ? pianoState.lo:0)}
        playToken+=1;let token=playToken;pianoState.loading=true;pianoState.status="Loading acoustic grand piano…"
        let notes=pianoNotes.map{n in var value=n;if (lesson?.pedalValue(67,at:n.t) ?? 0)>=0.5{value.v*=0.76};return value}
        grand.bank.prepare(notes,position:pianoState.position){[weak self] result in
            guard let self,self.playToken==token,self.pianoState.loading else{return}
            self.pianoState.loading=false
            do{try result.get();try self.grand.start();self.pianoState.preview=false;self.pianoState.playing=true
                self.anchorTime=CACurrentMediaTime();self.anchorPosition=self.pianoState.position;self.resetSchedule()
                self.pianoState.status="Playing · \(Int((self.pianoState.speed*100).rounded()))%";self.lastPrefetch=0
            }catch{self.pianoState.status="Audio not ready · tap Play again"}
        }
    }
    private func tapKey(_ n:Int,velocity:Double=0.7){
        guard pianoState.loaded else{return}
        sourcePlayer?.pause();karaokePlayer?.pause()
        let velocity=bounded(velocity,0.05,1.0)
        let note=NativePianoNote(n:n,t:0,d:0.32,h:"R",v:velocity)
        if grand.bank.cached(n,velocity) != nil{do{try grand.start();grand.tone(note,seconds:0.32)}catch{pianoState.status=error.localizedDescription}}
        else{grand.bank.prepare([note],position:0){[weak self] result in
            guard let self,!self.studioState.busy else{return}
            if case .success=result{do{try self.grand.start();self.grand.tone(note,seconds:0.32)}catch{self.pianoState.status=error.localizedDescription}}
        }}
    }
    func connectGuidedMIDI(){
        if guidedMIDI==nil {
            guidedMIDI=NativeGuidedMIDIInput(note:{[weak self] note,velocity in
                guard let self,self.guidedPractice.isActive,self.selectedTab == .piano,
                    !self.studioState.busy,!self.importing,!self.librarySaving else{return}
                self.guidedPracticePress(note)
                self.tapKey(note,velocity:Double(velocity)/127.0)
            },status:{[weak self] value in
                guard let self,self.midiInputStatus != value else{return}
                self.midiInputStatus=value
            })
        }
        guidedMIDI?.start()
    }
    func toggleGuidedPractice(){
        if guidedPractice.isActive{stopGuidedPractice();grand.stopVoices();checkpointLibraryProgress(force:true)}
        else{startGuidedPractice()}
    }
    func stopGuidedPractice(){
        guard guidedPractice.isActive else{return}
        guidedPractice.stop();pianoState.preview=false
        if pianoState.loaded{pianoState.status="Practice paused · "+formatTime(pianoState.position)}
    }
    private func startGuidedPractice(){
        guard ready,pianoState.loaded,!studioState.busy,!importing,!librarySaving,selectedTab == .piano else{return}
        endNoteEditing();stopAll();connectGuidedMIDI()
        let lower=pianoState.loop ? pianoState.lo:0
        let upper=pianoState.loop ? pianoState.hi:pianoState.duration
        let current=pianoState.position>=upper-0.01 || pianoState.position<lower ? lower:pianoState.position
        guard guidedPractice.begin(notes:pianoNotes,hand:pianoState.hand,from:current,lower:lower,upper:upper,loop:pianoState.loop),
              let position=guidedPractice.position else{pianoState.status="No notes for this practice range and hand.";return}
        setPosition(position);pianoState.preview=true
        pianoState.status="Guided practice · waiting for notes"
        checkpointLibraryProgress(force:true)
    }
    private func setGuidedPosition(_ t:Double){
        pianoState.position=bounded(t,0,pianoState.duration);anchorPosition=pianoState.position;anchorTime=CACurrentMediaTime();resetSchedule();updateMeasure()
    }
    private func guidedPracticePress(_ note:Int){
        switch guidedPractice.press(note){
        case .unchanged: break
        case .step(let next):
            setGuidedPosition(next);pianoState.preview=true
            pianoState.status="Guided practice · waiting for notes"
        case .finished(let end):
            setGuidedPosition(end);pianoState.preview=false
            pianoState.status="Guided practice complete"
            checkpointLibraryProgress(force:true)
        }
    }
    func practiceHardestPassage(){
        guard ready,pianoState.loaded,!studioState.busy,!importing,!librarySaving,let range=guidedPractice.difficultRange else{return}
        // Existing loop slider keeps its review range and seek semantics.
        command("loopRange",range.lowerBound,range.upperBound,"start")
        startGuidedPractice()
    }

    private func tick(){
        defer{checkpointLibraryProgress()}
        if studioState.sourcePlaying,let p=sourcePlayer{
            if !p.isPlaying || p.currentTime>=studioState.b-0.003{p.pause();p.currentTime=min(studioState.b,p.duration);studioState.sourcePlaying=false}
            studioState.sourcePosition=bounded(p.currentTime-studioState.a,0,max(0,studioState.b-studioState.a))
        }
        if studioState.karaokePlaying,let p=karaokePlayer{
            studioState.karaokePosition=p.currentTime
            if !p.isPlaying{studioState.karaokePlaying=false;studioState.karaokePosition=p.duration}
        }
        guard pianoState.playing,let lesson else{return}
        let now=CACurrentMediaTime()
        var pos=min(pianoState.duration,anchorPosition+(now-anchorTime)*pianoState.speed)
        if pianoState.loop && pos>=pianoState.hi-0.012{setPosition(pianoState.lo);pos=pianoState.lo}
        if pos>=pianoState.duration-0.015 {pianoState.position=pianoState.duration;pausePiano();updateMeasure();return}
        pianoState.position=pos
        while scheduledIndex<pianoNotes.count && pianoNotes[scheduledIndex].t<=pos+0.025{
            var n=pianoNotes[scheduledIndex];scheduledIndex+=1
            if (pianoState.hand=="B" || n.h==pianoState.hand) && n.t>=pos-0.08{
                let duration=max(0.025,lesson.sustainedEnd(n)-n.t)/pianoState.speed
                if lesson.pedalValue(67,at:n.t)>=0.5{n.v*=0.76}
                grand.tone(n,seconds:duration,delay:max(0,n.t-pos)/pianoState.speed)
            }
        }
        if now-lastPrefetch>=1{lastPrefetch=now;grand.bank.prefetch(pianoNotes,position:pos)}
        updateMeasure()
    }
    private func formatTime(_ t:Double)->String{String(format:"%d:%02d",Int(t)/60,Int(t)%60)}
    private func updateMeasure(){
        guard let lesson else{return}
        let t=min(pianoState.position,max(0,pianoState.duration-0.00001))
        if let beat=beatGrid.last(where:{$0.time<=t+0.000001}){
            pianoState.measure=String(format:"Bar %d · Beat %d · %d/%d · %.1f BPM",beat.bar,beat.beat,beat.numerator,beat.denominator,beat.bpm)
        }
        pianoState.pedal=lesson.pedals.contains(where:{$0.number==64}) ? (lesson.pedalValue(64,at:t)>=0.5 ? "Pedal down":"Pedal up"):""
    }

    // MARK: - Local music library
    var canSaveLibraryPiece:Bool{
        ready && !librarySaving && !importing && !studioState.busy && (sourceURL != nil || lesson != nil)
    }
    private func musicLibrary()throws->NativeMusicLibraryStore{
        if let libraryStore{return libraryStore}
        let store=try NativeMusicLibraryStore();libraryStore=store;return store
    }
    func refreshLibrary(){
        do{libraryItems=try musicLibrary().entries()}
        catch{notice="Couldn't read Music Library: "+error.localizedDescription}
    }
    private func captureLibraryProgress()->NativeLibraryProgress{
        NativeLibraryProgress(position:pianoState.position,speed:pianoState.speed,loop:pianoState.loop,
            lo:pianoState.lo,hi:pianoState.hi,hand:pianoState.hand,level:pianoState.level,
            sourceStart:studioState.a,sourceEnd:studioState.b,sourcePosition:studioState.sourcePosition,
            karaokePosition:studioState.karaokePosition,tab:selectedTab.rawValue)
    }
    private func detachLibrarySession(){
        currentLibraryID=nil;lastLibraryProgress=nil;lastLibraryCheckpointTime=0
    }
    // On pause, controls, tab change and background, commit a tiny checkpoint.
    // During playback, at most every five seconds; never copy audio or write MIDI
    // from the 60Hz playback timer.
    func checkpointLibraryProgress(force:Bool=false){
        guard let id=currentLibraryID,!librarySaving,!importing,!studioState.busy else{return}
        let now=CACurrentMediaTime()
        guard force || now-lastLibraryCheckpointTime>=5 else{return}
        let p=captureLibraryProgress()
        guard p != lastLibraryProgress else{return}
        lastLibraryCheckpointTime=now
        do{try musicLibrary().saveProgress(id:id,progress:p);lastLibraryProgress=p}
        catch{if force{notice="Couldn't save practice position: "+error.localizedDescription}}
    }
    func saveLibraryPiece(){
        guard canSaveLibraryPiece else{return}
        stopAll()
        let id=currentLibraryID ?? UUID(),p=captureLibraryProgress()
        let title=(lesson?.name ?? sourceName).trimmingCharacters(in:.whitespacesAndNewlines)
        let snapshot=NativeLibraryManifest(id:id,title:title.isEmpty ? "Untitled Piece":title,
            sourceName:sourceName,sourceDisplayName:studioState.name,sourceDuration:studioState.duration,
            wavePeaks:wavePeaks,karaokeRange:studioState.karaokeRange,lesson:lesson.map{NativeLibraryLesson($0)},
            arrangements:arrangements,defaultProgress:p)
        let files=NativeLibraryFiles(source:sourceURL,karaoke:karaokeURL,midi:midiURL,original:originalImportedURL,
            generatedMIDI:midiURL==nil ? lesson.map{NativeMIDI.write($0)}:nil)
        librarySaving=true
        Task{
            defer{librarySaving=false}
            do{
                let store=try musicLibrary()
                try await Task.detached(priority:.utility){try store.save(snapshot,files:files)}.value
                currentLibraryID=id;lastLibraryProgress=p;lastLibraryCheckpointTime=CACurrentMediaTime()
                refreshLibrary()
                if pianoState.loaded{pianoState.status="Saved to Music Library"}
                if studioState.loaded{studioState.status="Saved to Music Library."}
            }catch{notice="Couldn't save piece: "+error.localizedDescription}
        }
    }
    // Called by the editor only after a committed edit/undo. Persist exact
    // canonical lesson and a new current MIDI without copying source audio.
    func persistLibraryLessonIfSaved(){
        guard let id=currentLibraryID,let lesson,!librarySaving,!importing,!studioState.busy else{return}
        let archived=NativeLibraryLesson(lesson),cache=arrangements,performance=NativeMIDI.write(lesson),p=captureLibraryProgress()
        librarySaving=true
        Task{
            defer{librarySaving=false}
            do{
                let store=try musicLibrary()
                try await Task.detached(priority:.utility){
                    try store.saveLesson(id:id,lesson:archived,arrangements:cache,midi:performance,progress:p)
                }.value
                lastLibraryProgress=p;lastLibraryCheckpointTime=CACurrentMediaTime()
                refreshLibrary()
            }catch{notice="Couldn't save edited lesson: "+error.localizedDescription}
        }
    }
    func openLibraryPiece(_ id:UUID)async throws{
        guard ready,!librarySaving,!importing,!studioState.busy else{
            throw NativeLibraryError.invalid("Wait for the current task to finish.")
        }
        stopAll();checkpointLibraryProgress(force:true)
        importing=true;importStatus="Opening saved piece…"
        defer{importing=false}
        let store=try musicLibrary()
        let loaded=try await Task.detached(priority:.userInitiated){try store.open(id)}.value
        var installed=false
        defer{if !installed{try? FileManager.default.removeItem(at:loaded.folder)}}
        let m=loaded.manifest,p=loaded.progress
        let restored=try m.lesson?.restored()
        let source=try loaded.source.map{try AVAudioPlayer(contentsOf:$0)}
        let karaoke=try loaded.karaoke.map{try AVAudioPlayer(contentsOf:$0)}
        source?.prepareToPlay();karaoke?.prepareToPlay()
        func number(_ value:Double,_ fallback:Double=0)->Double{value.isFinite ? value:fallback}

        // Only after all assets decode successfully replace the current session.
        detachLibrarySession();cleanupWorkingFiles();grand.release()
        resetNoteEditor();guidedPractice=NativePracticeSession()
        lesson=nil;arrangements=[:];beatGrid=[];pianoNotes=[];pianoState=NativePianoState();studioState=NativeStudioState()
        libraryWorkingFolder=loaded.folder
        sourceURL=loaded.source;sourceFolder=loaded.source?.deletingLastPathComponent();sourcePlayer=source
        karaokeURL=loaded.karaoke;karaokePlayer=karaoke
        midiURL=loaded.midi;originalImportedURL=loaded.original;originalImportedFolder=loaded.original?.deletingLastPathComponent()
        sourceName=m.sourceName;wavePeaks=m.wavePeaks
        if let source{
            studioState.loaded=true;studioState.name=m.sourceDisplayName;studioState.duration=source.duration
            let minimum=min(0.1,source.duration)
            studioState.a=bounded(number(p.sourceStart),0,max(0,source.duration-minimum))
            studioState.b=bounded(number(p.sourceEnd,source.duration),studioState.a+minimum,source.duration)
            studioState.sourcePosition=bounded(number(p.sourcePosition),0,max(0,studioState.b-studioState.a))
            source.currentTime=studioState.a+studioState.sourcePosition
        }
        if let karaoke{
            studioState.karaoke=true;studioState.karaokeDuration=karaoke.duration;studioState.karaokeRange=m.karaokeRange
            studioState.karaokePosition=bounded(number(p.karaokePosition),0,karaoke.duration)
            karaoke.currentTime=studioState.karaokePosition
        }
        studioState.canSaveMidi=loaded.midi != nil
        studioState.status="Opened from Music Library."
        if let restored{
            loadLesson(restored)
            for (key,notes) in m.arrangements where key != "original" && NativeArrangement.descriptions[key] != nil &&
                !notes.isEmpty && NativeLibraryLesson.valid(notes,duration:restored.duration){
                arrangements[key]=notes
            }
            if NativeArrangement.descriptions[p.level] != nil,p.level != "original"{setDifficulty(p.level)}
            pianoState.hand=["B","L","R"].contains(p.hand) ? p.hand:"B"
            pianoState.speed=bounded(number(p.speed,1),0.25,1.25)
            let minimum=min(0.1,pianoState.duration)
            pianoState.lo=bounded(number(p.lo),0,max(0,pianoState.duration-minimum))
            pianoState.hi=bounded(number(p.hi,pianoState.duration),pianoState.lo+minimum,pianoState.duration)
            pianoState.loop=p.loop
            setPosition(number(p.position))
            pianoState.status="Resumed · "+formatTime(pianoState.position)
        }
        let requestedTab=StudioTab(rawValue:p.tab) ?? .studio
        selectedTab=restored==nil ? .studio:(source==nil ? .piano:requestedTab)
        installed=true;currentLibraryID=id;lastLibraryProgress=captureLibraryProgress();lastLibraryCheckpointTime=CACurrentMediaTime()
        refreshLibrary()
    }
    func deleteLibraryPiece(_ id:UUID)throws{
        guard !librarySaving,!importing,!studioState.busy else{throw NativeLibraryError.invalid("Wait for the current task to finish.")}
        try musicLibrary().delete(id)
        if currentLibraryID==id{detachLibrarySession()}
        refreshLibrary()
    }
    // MARK: - Local music library end
    nonisolated private static func transcodeLocalAudio(_ input: URL, to output: URL) throws {
     let asset=AVURLAsset(url:input)
     guard let track=asset.tracks(withMediaType:.audio).first else { throw CocoaError(.fileReadCorruptFile) }
     let reader=try AVAssetReader(asset:asset)
     let settings:[String:Any]=[AVFormatIDKey:kAudioFormatLinearPCM,AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false]
     let audio=AVAssetReaderTrackOutput(track:track,outputSettings:settings)
     guard reader.canAdd(audio) else{throw CocoaError(.fileReadCorruptFile)}
     reader.add(audio);guard reader.startReading() else{throw reader.error ?? CocoaError(.fileReadCorruptFile)}
     guard FileManager.default.createFile(atPath:output.path,contents:nil) else {throw CocoaError(.fileWriteUnknown)}
     let file=try FileHandle(forWritingTo:output);defer{try? file.close()}
     try file.write(contentsOf:Data(repeating:0,count:44))
     var bytes: UInt64=0, sampleRate:UInt32=0, channels:UInt16=0
     while let sample=audio.copyNextSampleBuffer(){
       guard let desc=CMSampleBufferGetFormatDescription(sample),let a=CMAudioFormatDescriptionGetStreamBasicDescription(desc),let block=CMSampleBufferGetDataBuffer(sample) else{throw CocoaError(.fileReadCorruptFile)}
       if sampleRate==0{sampleRate=UInt32(a.pointee.mSampleRate.rounded());channels=UInt16(a.pointee.mChannelsPerFrame)}
       guard UInt32(a.pointee.mSampleRate.rounded())==sampleRate,UInt16(a.pointee.mChannelsPerFrame)==channels,a.pointee.mBitsPerChannel==16 else{throw CocoaError(.fileReadCorruptFile)}
       let size=CMBlockBufferGetDataLength(block);var data=Data(count:size)
       let status=data.withUnsafeMutableBytes { raw in CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:size,destination:raw.baseAddress!) }
       guard status==0 else{throw CocoaError(.fileReadCorruptFile)}
       try file.write(contentsOf:data);bytes+=UInt64(size)
       guard bytes<=UInt64(UInt32.max)-36 else{throw CocoaError(.fileWriteOutOfSpace)}
     }
     guard reader.status == .completed,bytes>0,channels>0,sampleRate>0 else{throw reader.error ?? CocoaError(.fileReadCorruptFile)}
     var header=Data()
     func str(_ s:String){header.append(contentsOf:s.utf8)}
     func put<T:FixedWidthInteger>(_ v:T){var z=v.littleEndian;withUnsafeBytes(of:&z){header.append(contentsOf:$0)}}
     str("RIFF");put(UInt32(bytes+36));str("WAVE");str("fmt ");put(UInt32(16));put(UInt16(1));put(channels);put(sampleRate);put(sampleRate*UInt32(channels)*2);put(channels*2);put(UInt16(16));str("data");put(UInt32(bytes))
     try file.seek(toOffset:0);try file.write(contentsOf:header)
     print("Native AVAssetReader decoded",bytes,"bytes",sampleRate,"Hz",channels,"channels")
    }

}
