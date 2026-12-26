import Foundation
import Darwin
import AVFoundation
import AudioToolbox
import QuartzCore

struct GrandSampleMeta:Decodable {let root:Int;let layer:Int;let file:String;let duration:Double;let bytes:Int}
final class NativeGrandBank: @unchecked Sendable {
    struct Sample{let root:Int;let layer:Int;let channels:[[Float]];let rate:Double;var bytes:Int{(channels.first?.count ?? 0)*channels.count*4}}
    private let lock=NSLock()
    private var cache=[String:(Sample,Double)](),cost=0
    private var metadata:[String:GrandSampleMeta]=[:]
    private var generation=0
    private let budget=96*1024*1024
    private let work=DispatchQueue(label:"Midiverse.GrandBank",qos:.userInitiated)
    static func root(_ n:Int)->Int{bounded(21+3*Int((Double(n-21)/3).rounded()),21,108)}
    static func layer(_ v:Double)->Int{v<0.22 ? 0:v<0.40 ? 1:v<0.60 ? 2:v<0.80 ? 3:4}
    static func key(_ n:Int,_ v:Double)->String{"\(root(n))-\(layer(v))"}
    func clear(){lock.lock();generation+=1;cache.removeAll();cost=0;lock.unlock()}
    func cached(_ n:Int,_ v:Double)->Sample?{
        lock.lock();defer{lock.unlock()}
        let k=Self.key(n,v)
        if let e=cache[k]{cache[k]=(e.0,CACurrentMediaTime());return e.0}
        let r=Self.root(n),l=Self.layer(v)
        if let index=(0..<5).filter({cache["\(r)-\($0)"] != nil}).min(by:{abs($0-l)<abs($1-l)}),
           let e=cache["\(r)-\(index)"]{cache["\(r)-\(index)"]=(e.0,CACurrentMediaTime());return e.0}
        return nil
    }
    private func load(_ key:String,token:Int)throws{
        lock.lock();if generation != token{lock.unlock();throw CancellationError()}
        if cache[key] != nil{lock.unlock();return}
        lock.unlock()
        if metadata.isEmpty{
            let rows=try JSONDecoder().decode([GrandSampleMeta].self,from:Data(contentsOf:assetURL("grand/manifest.json")))
            metadata=Dictionary(uniqueKeysWithValues:rows.map{("\($0.root)-\($0.layer)",$0)})
        }
        guard let meta=metadata[key] else{throw StudioError.message("Grand piano sample missing.")}
        let clip=try PCMClip.read(assetURL("grand/"+meta.file)).resampled(32000).stereo()
        let sample=Sample(root:meta.root,layer:meta.layer,channels:clip.channels,rate:32000)
        lock.lock();defer{lock.unlock()}
        if generation != token{throw CancellationError()}
        if cache[key]==nil{cache[key]=(sample,CACurrentMediaTime());cost+=sample.bytes}
        if cost>budget{
            for (k,e) in cache.sorted(by:{$0.value.1<$1.value.1}) where k != key{
                cache.removeValue(forKey:k);cost-=e.0.bytes;if cost<=budget{break}
            }
        }
    }
    func prepare(_ notes:[NativePianoNote],position:Double,completion:@escaping(Result<Void,Error>)->Void){
        lock.lock();let token=generation;lock.unlock()
        work.async {
            do{
                let near=notes.filter{$0.end>=position-0.15 && $0.t<position+7}
                var seen=Set<String>()
                for n in near{
                    let key=Self.key(n.n,n.v)
                    if seen.insert(key).inserted{try self.load(key,token:token)}
                }
                if near.isEmpty,let first=notes.first{try self.load(Self.key(first.n,first.v),token:token)}
                DispatchQueue.main.async{completion(.success(()))}
                // Continue streaming only the upcoming source notes, not the
                // whole 150-layer bank. A cancellation releases the cache.
            }catch{DispatchQueue.main.async{completion(.failure(error))}}
        }
    }
    private var prefetching=false
    func prefetch(_ notes:[NativePianoNote],position:Double){
        lock.lock();if prefetching{lock.unlock();return};prefetching=true;let token=generation;lock.unlock()
        work.async{
            defer{self.lock.lock();self.prefetching=false;self.lock.unlock()}
            let near=notes.filter{$0.t>=position && $0.t<position+5}
            var seen=Set<String>()
            for n in near{let key=Self.key(n.n,n.v);if seen.insert(key).inserted{try? self.load(key,token:token)}}
        }
    }
}
@MainActor final class NativeGrandPlayer {
    let bank=NativeGrandBank()
    private var engine:AVAudioEngine?
    private var nodes=[AVAudioPlayerNode]()
    private var until=[Double]()
    private let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:32000,channels:2,interleaved:false)!
    private var dynamics:AVAudioUnitEffect?
    func start()throws{
        if let engine,engine.isRunning{return}
        if engine==nil{
            let audio=AVAudioEngine()
            let desc=AudioComponentDescription(componentType:kAudioUnitType_Effect,componentSubType:kAudioUnitSubType_DynamicsProcessor,componentManufacturer:kAudioUnitManufacturer_Apple,componentFlags:0,componentFlagsMask:0)
            let effect=AVAudioUnitEffect(audioComponentDescription:desc)
            let mix=AVAudioMixerNode()
            audio.attach(mix);audio.attach(effect)
            audio.connect(mix,to:effect,format:format);audio.connect(effect,to:audio.mainMixerNode,format:format)
            if let tree=effect.auAudioUnit.parameterTree{
                for p in tree.allParameters{
                    let name=p.displayName.lowercased()
                    if name.contains("threshold"){p.value = -12}
                    else if name.contains("attack"){p.value=0.010}
                    else if name.contains("release"){p.value=0.24}
                }
            }
            for _ in 0..<32{let node=AVAudioPlayerNode();audio.attach(node);audio.connect(node,to:mix,format:format);nodes.append(node);until.append(0)}
            engine=audio;dynamics=effect
        }
        try AVAudioSession.sharedInstance().setCategory(.playback,mode:.default)
        try AVAudioSession.sharedInstance().setActive(true)
        engine?.prepare();try engine?.start()
    }
    var hasPendingVoices: Bool {
        let now = CACurrentMediaTime()
        return until.contains { $0 > now }
    }
    func stopVoices(){
        for i in nodes.indices{nodes[i].stop();until[i]=0}
    }
    func release(){
        stopVoices();engine?.stop();engine=nil;nodes=[];until=[];dynamics=nil;bank.clear()
    }
    func tone(_ note:NativePianoNote,seconds:Double,delay:Double=0){
        guard let sample=bank.cached(note.n,note.v),let engine,engine.isRunning,!nodes.isEmpty else{return}
        let ratio=pow(2,Double(note.n-sample.root)/12),sourceCount=sample.channels[0].count
        let dur=min(Double(sourceCount)/sample.rate/ratio-0.012,max(0.025,seconds))
        guard dur>0 else{return}
        let release=min(0.65,max(0.18,0.28+min(seconds,0.6)*0.38+(note.n>=82 ? 0.12:0)))
        let size=max(1,min(Int(Double(sourceCount)/ratio),Int((dur+release+0.01)*32000)))
        guard let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(size)),let ptr=buffer.floatChannelData else{return}
        buffer.frameLength=AVAudioFrameCount(size)
        let centers=[0.13,0.31,0.50,0.70,0.92]
        let gain=bounded(0.52*pow((note.v+0.025)/centers[sample.layer],0.55),0.27,0.78)
        for j in 0..<size{
            let t=Double(j)/32000,x=Double(j)*ratio,i=min(sourceCount-1,Int(x)),b=min(sourceCount-1,i+1),f=Float(x-Double(i))
            let envelope:Double
            if t<0.003{envelope=0.0001+(gain-0.0001)*t/0.003}else if t<=dur{envelope=gain}
            else{envelope=gain*pow(0.0001/gain,bounded((t-dur)/release,0,1))}
            for ch in 0..<2{let channel=sample.channels[ch];ptr[ch][j]=(channel[i]+(channel[b]-channel[i])*f)*Float(envelope)}
        }
        let now=CACurrentMediaTime()
        let slot=until.indices.filter{until[$0]<=now}.first ?? until.indices.min(by:{until[$0]<until[$1]})!
        let node=nodes[slot];node.stop()
        node.scheduleBuffer(buffer,at:nil,options:[])
        let start=AVAudioTime(hostTime:mach_absolute_time()+AVAudioTime.hostTime(forSeconds:max(0,delay)))
        node.play(at:start);until[slot]=now+max(0,delay)+Double(size)/32000
    }
}
