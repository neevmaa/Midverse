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

    func start(){
        guard !started else{return};started=true;failure=nil
        do{
            _=try assetURL("dettato/transcriber.onnx");_=try assetURL("separator/vocals.onnx");_=try assetURL("grand/manifest.json")
            try AVAudioSession.sharedInstance().setCategory(.playback,mode:.default)
            ready=true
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
        guard !studioState.busy,!importing else{processing?.cancel();notice="Cancel processing before restarting.";return}
        stopAll();grand.release();cleanupWorkingFiles()
        lesson=nil;arrangements=[:];beatGrid=[];wavePeaks=[];pianoNotes=[]
        studioState=NativeStudioState();pianoState=NativePianoState();selectedTab = .studio
        ready=true;failure=nil
    }
    private func cleanupWorkingFiles(){
        sourcePlayer=nil;karaokePlayer=nil
        if let folder=sourceFolder{try? FileManager.default.removeItem(at:folder)}
        if let url=karaokeURL{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        if let url=midiURL{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        sourceURL=nil;sourceFolder=nil;karaokeURL=nil;midiURL=nil
    }
    func selectTab(_ tab:StudioTab){
        guard ready,tab != selectedTab else{return}
        // Update selection and deliver one soft system selection tick immediately.
        selectedTab=tab
        tabHaptic.selectionChanged()
        tabHaptic.prepare()
        // Avoid synchronously stopping dozens of unused audio nodes and
        // publishing redundant playback state on every idle tab switch.
        if pianoState.playing || pianoState.loading || studioState.sourcePlaying ||
            studioState.karaokePlaying || grand.hasPendingVoices {
            stopAll()
        }
    }
    func importPhotoMedia(_ item:PhotosPickerItem){
        guard ready,!importing,!studioState.busy else{return}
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
        guard ready,!importing,!studioState.busy else{notice="Please wait for the current task to finish.";return}
        stopAll();importing=true;importStatus="Opening file…"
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
                    let result=try await Task.detached(priority:.userInitiated){()->(NativeSheetResult,URL) in
                        let scoped=source.startAccessingSecurityScopedResource();defer{if scoped{source.stopAccessingSecurityScopedResource()};if let temporaryFolder{try? FileManager.default.removeItem(at:temporaryFolder)}}
                        let scan=try NativeSheetReader.read(source,cancel:cancellation.cancelled,progress:progress)
                        if cancellation.cancelled(){throw CancellationError()}
                        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("Midiverse-MIDI-"+UUID().uuidString,isDirectory:true)
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                        let midi=folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent+"-sheet.mid")
                        do{try NativeMIDI.write(scan.lesson).write(to:midi);return(scan,midi)}
                        catch{try? FileManager.default.removeItem(at:folder);throw error}
                    }.value
                    if cancellation.cancelled(){try? FileManager.default.removeItem(at:result.1.deletingLastPathComponent());throw CancellationError()}
                    cleanupWorkingFiles();wavePeaks=[];studioState=NativeStudioState()
                    midiURL=result.1;studioState.canSaveMidi=true;studioState.status=result.0.summary
                    loadLesson(result.0.lesson)
                    pianoState.status=result.0.summary
                    selectedTab = .piano
                    notice=result.0.warning
                }else if kind == .midi || ["mid","midi"].contains(source.pathExtension.lowercased()){
                    let result=try await Task.detached(priority:.userInitiated){
                        let scoped=source.startAccessingSecurityScopedResource();defer{if scoped{source.stopAccessingSecurityScopedResource()};if let temporaryFolder{try? FileManager.default.removeItem(at:temporaryFolder)}}
                        return try NativeMIDI.read(Data(contentsOf:source),name:source.deletingPathExtension().lastPathComponent)
                    }.value
                    if let midiURL{try? FileManager.default.removeItem(at:midiURL.deletingLastPathComponent())}
                    midiURL=nil;studioState.canSaveMidi=false;loadLesson(result);studioState.status="MIDI loaded · \(result.notes.count) notes.";selectedTab = .piano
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
                    // Keep the old source until the replacement was actually decoded.
                    cleanupWorkingFiles()
                    sourceURL=result.0;sourceFolder=result.1;sourceName=URL(fileURLWithPath:result.2).deletingPathExtension().lastPathComponent
                    sourcePlayer=try AVAudioPlayer(contentsOf:result.0);sourcePlayer?.prepareToPlay()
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
        if studioState.busy && !["cancel","stop"].contains(name){return}
        if importing && name != "stop" && name != "cancel"{return}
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
        case "hand":if let hand=a as? String,["B","L","R"].contains(hand){pianoState.hand=hand;grand.stopVoices();resetSchedule()}
        case "loop":pianoState.loop.toggle();if pianoState.loop && (pianoState.position<pianoState.lo || pianoState.position>=pianoState.hi){seekPiano(pianoState.lo)}
        case "loopRange":
            if let a=number(a),let b=number(b),pianoState.loaded{
                pausePiano();let minLength=min(0.1,pianoState.duration)
                pianoState.lo=bounded(a,0,max(0,pianoState.duration-minLength))
                pianoState.hi=bounded(b,pianoState.lo+minLength,pianoState.duration)
                pianoState.loop=true;pianoState.preview=true;setPosition(which=="end" ? pianoState.hi:pianoState.lo)
                pianoState.status="Loop preview · "+String(format:"%.2fs",pianoState.position)
            }
        case "key":
            if let p=number(a),p>=21 && p<=108{tapKey(Int(p))}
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
            }catch{
                studioState.status=cancellation.cancelled() || error is CancellationError ? "Processing cancelled.":"Processing could not finish: "+error.localizedDescription
            }
            if processing===cancellation{processing=nil;studioState.busy=false;studioState.canCancel=false}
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
        pausePiano();grand.release();lesson=value;beatGrid=value.beatGrid
        arrangements=["original":value.notes];pianoNotes=value.notes;pianoState=NativePianoState();pianoState.loaded=true;pianoState.duration=value.duration;pianoState.hi=value.duration
        pianoState.level="original";pianoState.details=NativeArrangement.details(value.notes,level:"original");pianoState.status="Ready · grand piano";setPosition(0)
    }
    private func setDifficulty(_ level:String){
        guard let lesson,NativeArrangement.descriptions[level] != nil else{return}
        pausePiano()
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
        let playing=pianoState.playing
        if playing{pausePiano()}
        pianoState.preview=false;setPosition(t)
        if playing{startPiano()}
    }
    private func pausePiano(){
        playToken+=1;pianoState.playing=false;pianoState.loading=false;grand.stopVoices()
        if pianoState.loaded{pianoState.status="Paused · "+formatTime(pianoState.position)}
    }
    private func togglePiano(){if pianoState.playing || pianoState.loading{pausePiano()}else{startPiano()}}
    private func startPiano(){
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
    private func tapKey(_ n:Int){
        guard pianoState.loaded else{return}
        sourcePlayer?.pause();karaokePlayer?.pause()
        let note=NativePianoNote(n:n,t:0,d:0.32,h:"R",v:0.7)
        if grand.bank.cached(n,0.7) != nil{do{try grand.start();grand.tone(note,seconds:0.32)}catch{pianoState.status=error.localizedDescription}}
        else{grand.bank.prepare([note],position:0){[weak self] result in
            guard let self,!self.studioState.busy else{return}
            if case .success=result{do{try self.grand.start();self.grand.tone(note,seconds:0.32)}catch{self.pianoState.status=error.localizedDescription}}
        }}
    }
    private func tick(){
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
