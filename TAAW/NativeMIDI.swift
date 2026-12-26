import Foundation

struct NativePianoNote: Codable, Equatable {
    var n:Int
    var t:Double
    var d:Double
    var h:String
    var v:Double=0.65
    var role:String=""
    var sourceId:Int = -1
    var modelOnsetScore:Double? = nil
    var end:Double{t+d}
}
struct NativeTempo: Equatable {
    let tick:Int
    let bpm:Double
}
struct NativeMeter: Equatable {
    let tick:Int
    let numerator:Int
    let denominator:Int
}
struct NativeBeat: Equatable {
    let time:Double
    let bar:Int
    let beat:Int
    let numerator:Int
    let denominator:Int
    let bpm:Double
}
struct NativeLesson {
    var notes:[NativePianoNote]
    var pedals:[NativePedal]
    var duration:Double
    var ppq:Int=480
    var tempos:[NativeTempo]=[NativeTempo(tick:0,bpm:120)]
    var meters:[NativeMeter]=[NativeMeter(tick:0,numerator:4,denominator:4)]
    var name:String
    var beatGrid:[NativeBeat]{
        let endTick=tick(duration),signature=meters.sorted{$0.tick<$1.tick}
        var events=signature
        if events.isEmpty || events[0].tick>0 {events.insert(NativeMeter(tick:0,numerator:4,denominator:4),at:0)}
        var result=[NativeBeat](),bar=1
        for (i,m) in events.enumerated(){
            let next=i+1<events.count ? min(endTick,events[i+1].tick):endTick
            let step=max(1,ppq*4/max(1,m.denominator));var t=m.tick,count=0
            while t<=next && (i+1==events.count || t<events[i+1].tick) && result.count<20000{
                let bpm=tempos.last(where:{$0.tick<=t})?.bpm ?? 120
                result.append(NativeBeat(time:seconds(t),bar:bar+count/max(1,m.numerator),beat:count%max(1,m.numerator)+1,numerator:m.numerator,denominator:m.denominator,bpm:bpm))
                count+=1;t+=step
            }
            bar+=Int(ceil(Double(count)/Double(max(1,m.numerator))))
        }
        return result
    }
    func seconds(_ tick:Int)->Double{
        var t=0,time=0.0,bpm=120.0
        for tempo in tempos where tempo.tick<=tick{
            time+=Double(max(0,tempo.tick-t))*60/(bpm*Double(ppq));t=tempo.tick;bpm=max(1,tempo.bpm)
        }
        return time+Double(max(0,tick-t))*60/(bpm*Double(ppq))
    }
    func tick(_ seconds:Double)->Int{
        var t=0,ts=0.0,bpm=120.0
        for event in tempos{
            let dt=Double(max(0,event.tick-t))*60/(bpm*Double(ppq))
            if ts+dt>seconds{break}
            ts+=dt;t=event.tick;bpm=max(1,event.bpm)
        }
        return max(0,t+Int(((seconds-ts)*bpm*Double(ppq)/60).rounded()))
    }
    func pedalValue(_ number:Int,at time:Double)->Double{
        pedals.last(where:{$0.number==number && $0.time<=time+0.000001})?.value ?? 0
    }
    func sustainedEnd(_ n:NativePianoNote)->Double{
        if pedalValue(64,at:n.end)<0.5{return min(duration,n.end)}
        return min(duration,pedals.first(where:{$0.number==64 && $0.time>n.end && $0.value<0.5})?.time ?? duration)
    }
    static func handAssignments(_ notes:[NativePianoNote])->[String]{
        let ordered=notes.indices.sorted{if notes[$0].t==notes[$1].t{return notes[$0].n<notes[$1].n};return notes[$0].t<notes[$1].t}
        var groups=[[Int]]()
        for idx in ordered{
            if let last=groups.last?.first,notes[idx].t-notes[last].t<=0.035{groups[groups.count-1].append(idx)}else{groups.append([idx])}
        }
        var result=[String](repeating:"R",count:notes.count),lc=47.0,rc=72.0
        for group in groups{
            let g=group.sorted{notes[$0].n<notes[$1].n}
            var best=Double.infinity,split=0,bl=lc,br=rc
            for i in 0...g.count{
                let lower=g.prefix(i).map{Double(notes[$0].n)},upper=g.dropFirst(i).map{Double(notes[$0].n)}
                let left=lower.isEmpty ? lc:median(lower),right=upper.isEmpty ? rc:median(upper)
                let ls=(lower.max() ?? 0)-(lower.min() ?? 0),rs=(upper.max() ?? 0)-(upper.min() ?? 0)
                let a=lower.isEmpty ? 0:abs(left-lc)*0.65+max(0,left-62)*0.85+max(0,ls-12)*3
                let b=upper.isEmpty ? 0:abs(right-rc)*0.65+max(0,57-right)*0.85+max(0,rs-12)*3
                let cost=a+b+Double(max(0,lower.count-5)+max(0,upper.count-5))*3+((lower.isEmpty || upper.isEmpty) && g.count>2 ? 3:0)
                if cost<best{best=cost;split=i;bl=left;br=right}
            }
            for (i,idx) in g.enumerated(){result[idx]=i<split ? "L":"R"}
            if split>0{lc=0.5*(lc+bl)};if split<g.count{rc=0.5*(rc+br)}
        }
        return result
    }
    static func transcribed(_ notes:[DetectedNote],pedals:[NativePedal],duration:Double,name:String,tempos:[NativeTempo],meters:[NativeMeter])->NativeLesson{
        var source=notes.filter{$0.pitch>=21 && $0.pitch<=108 && $0.start>=0 && $0.duration>0 && $0.start<duration}.map{NativePianoNote(n:$0.pitch,t:$0.start,d:min($0.duration,duration-$0.start),h:"",v:$0.amplitude,modelOnsetScore:($0.confidence.isFinite && (0.0...1.0).contains($0.confidence)) ? $0.confidence:nil)}
        let hands=handAssignments(source)
        for i in source.indices{source[i].h=hands[i]}
        return NativeLesson(notes:source,pedals:pedals,duration:duration,tempos:tempos,meters:meters,name:name)
    }
}
private struct MIDIReader {
    let bytes:[UInt8];var i=0
    mutating func byte()throws->UInt8{guard i<bytes.count else{throw StudioError.message("Truncated MIDI file.")};defer{i+=1};return bytes[i]}
    mutating func data(_ n:Int)throws->[UInt8]{guard n>=0,i+n<=bytes.count else{throw StudioError.message("Invalid MIDI chunk.")};defer{i+=n};return Array(bytes[i..<i+n])}
    mutating func int(_ n:Int)throws->Int{var v=0;for _ in 0..<n{v=v<<8|Int(try byte())};return v}
    mutating func vlq()throws->Int{var v=0;for _ in 0..<4{let b=try byte();v=(v<<7)|Int(b&0x7f);if b&0x80==0{return v}};throw StudioError.message("Invalid MIDI delta time.")}
}
enum NativeMIDI {
    struct TickNote{let pitch:Int;let start:Int;let end:Int;let velocity:Int;let track:Int}
    struct TickPedal{let number:Int;let tick:Int;let value:Double}
    static func read(_ data:Data,name:String)throws->NativeLesson{
        var r=MIDIReader(bytes:Array(data))
        guard String(bytes:try r.data(4),encoding:.ascii)=="MThd" else{throw StudioError.message("Not a MIDI file.")}
        let headerLen=try r.int(4);guard headerLen>=6 else{throw StudioError.message("Invalid MIDI header.")}
        let format=try r.int(2),tracks=try r.int(2),ppq=try r.int(2)
        guard format<=1,ppq>0,ppq<32768,tracks>0,tracks<4096 else{throw StudioError.message("Unsupported MIDI timing format.")}
        _=try r.data(headerLen-6)
        var notes=[TickNote](),pedals=[TickPedal](),tempos=[NativeTempo](),meters=[NativeMeter](),names=[String](),endTick=0
        for track in 0..<tracks{
            guard String(bytes:try r.data(4),encoding:.ascii)=="MTrk" else{throw StudioError.message("Invalid MIDI track.")}
            let size=try r.int(4);var m=MIDIReader(bytes:try r.data(size)),tick=0,running:UInt8=0,trackName=""
            var active=[Int:[(Int,Int)]](),trackHasNotes=false
            while m.i<m.bytes.count{
                tick+=try m.vlq();guard tick<Int.max/4 else{throw StudioError.message("MIDI time exceeds limit.")}
                var status=try m.byte()
                if status<0x80{guard running>=0x80 else{throw StudioError.message("Invalid MIDI running status.")};m.i-=1;status=running}
                if status==0xff{
                    let type=try m.byte(),n=try m.vlq(),v=try m.data(n)
                    if type==0x51,v.count==3{let us=Int(v[0])*65536+Int(v[1])*256+Int(v[2]);if us>0{tempos.append(NativeTempo(tick:tick,bpm:60_000_000/Double(us)))}}
                    if type==0x58,v.count>=2,v[0]>0,v[1]<8{meters.append(NativeMeter(tick:tick,numerator:Int(v[0]),denominator:1<<Int(v[1])))}
                    if type==0x03{trackName=String(decoding:v,as:UTF8.self)}
                    if type==0x06,String(decoding:v,as:UTF8.self)=="TAAW_SOURCE_END"{endTick=max(endTick,tick)}
                    if type==0x2f{break}
                }else if status==0xf0 || status==0xf7{let n=try m.vlq();_=try m.data(n);running=0}
                else if status<0xf0 {
                    running=status
                    let event=status&0xf0,channel=Int(status&0x0f),a=Int(try m.byte())
                    let b=(event==0xc0 || event==0xd0) ? 0:Int(try m.byte())
                    if channel==9{continue}
                    let key=channel*128+a
                    if event==0x90 && b>0{active[key,default:[]].append((tick,b))}
                    else if event==0x80 || (event==0x90 && b==0){
                        if var queue=active[key],!queue.isEmpty{
                            let first=queue.removeFirst();active[key]=queue
                            if a>=21 && a<=108 && tick>first.0{notes.append(TickNote(pitch:a,start:first.0,end:tick,velocity:first.1,track:track));trackHasNotes=true}
                        }
                    }else if event==0xb0 && (a==64 || a==67){pedals.append(TickPedal(number:a,tick:tick,value:Double(b)/127))}
                }else{throw StudioError.message("Unsupported system event in MIDI track.")}
            }
            if trackHasNotes{endTick=max(endTick,tick)}
            names.append(trackName)
        }
        guard !notes.isEmpty else{throw StudioError.message("No playable piano-range notes in this MIDI.")}
        if tempos.isEmpty || !tempos.contains(where:{$0.tick==0}){tempos.append(NativeTempo(tick:0,bpm:120))}
        if meters.isEmpty || !meters.contains(where:{$0.tick==0}){meters.append(NativeMeter(tick:0,numerator:4,denominator:4))}
        tempos=tempos.sorted{$0.tick<$1.tick};meters=meters.sorted{$0.tick<$1.tick}
        var lesson=NativeLesson(notes:[],pedals:[],duration:0,ppq:ppq,tempos:tempos,meters:meters,name:name)
        let sorted=notes.sorted{$0.start==$1.start ? $0.pitch<$1.pitch:$0.start<$1.start}
        let trackGroups=Dictionary(grouping:notes,by:{$0.track})
        let medians=trackGroups.mapValues{median($0.map{Double($0.pitch)})}
        let low=medians.values.min() ?? 0,high=medians.values.max() ?? 0
        lesson.notes=sorted.map{n in
            let trackName=names[n.track].lowercased(),hand:String
            if trackName.contains("left") || trackName.contains("bass") || trackName=="lh"{hand="L"}
            else if trackName.contains("right") || trackName.contains("treble") || trackName=="rh"{hand="R"}
            else if medians.count>1 && high-low>=8{hand=(medians[n.track] ?? 0)<(low+high)/2 ? "L":"R"}
            else{hand=""}
            return NativePianoNote(n:n.pitch,t:lesson.seconds(n.start),d:max(0.01,lesson.seconds(n.end)-lesson.seconds(n.start)),h:hand,v:Double(n.velocity)/127)
        }
        let hands=NativeLesson.handAssignments(lesson.notes)
        for i in lesson.notes.indices where lesson.notes[i].h.isEmpty{lesson.notes[i].h=hands[i]}
        var seen=Set<String>()
        lesson.pedals=pedals.sorted{$0.tick<$1.tick}.compactMap{p in
            let k="\(p.number):\(p.tick):\(p.value)";if !seen.insert(k).inserted{return nil}
            return NativePedal(number:p.number,time:lesson.seconds(p.tick),value:p.value)
        }
        lesson.duration=max(0.15,lesson.seconds(endTick),lesson.notes.map(\.end).max() ?? 0)
        return lesson
    }
    static func write(_ lesson:NativeLesson)->Data{
        func big(_ n:Int,_ bytes:Int)->[UInt8]{(0..<bytes).reversed().map{UInt8(truncatingIfNeeded:n>>($0*8))}}
        func vlq(_ value:Int)->[UInt8]{var n=max(0,value),a=[UInt8(n&127)];n>>=7;while n>0{a.insert(UInt8(n&127)|0x80,at:0);n>>=7};return a}
        struct Event{let t:Int;let rank:Int;let data:[UInt8]}
        func track(_ e:[Event],_ duration:Int)->[UInt8]{
            var out=[UInt8](),last=0
            for i in e.sorted(by:{$0.t==$1.t ? $0.rank<$1.rank:$0.t<$1.t}){out+=vlq(i.t-last);out+=i.data;last=i.t}
            out+=vlq(max(0,duration-last))+[0xff,0x2f,0]
            return Array("MTrk".utf8)+big(out.count,4)+out
        }
        var meta=[Event]()
        for t in lesson.tempos{let us=bounded(Int((60_000_000/t.bpm).rounded()),1,0xffffff);meta.append(Event(t:t.tick,rank:0,data:[0xff,0x51,3]+big(us,3)))}
        for m in lesson.meters{meta.append(Event(t:m.tick,rank:1,data:[0xff,0x58,4,UInt8(clamping:m.numerator),UInt8(clamping:Int(log2(Double(max(1,m.denominator))))),24,8]))}
        let end=lesson.tick(lesson.duration),marker=Array("TAAW_SOURCE_END".utf8);meta.append(Event(t:end,rank:4,data:[0xff,0x06]+vlq(marker.count)+marker))
        var bytes=Array("MThd".utf8)+big(6,4)+big(1,2)+big(3,2)+big(lesson.ppq,2)+track(meta,end)
        for (channel,hand) in ["L","R"].enumerated(){
            let name=Array((hand=="L" ? "Left hand":"Right hand").utf8)
            var events=[Event(t:0,rank:0,data:[0xff,0x03]+vlq(name.count)+name),Event(t:0,rank:1,data:[UInt8(0xc0+channel),0])]
            for note in lesson.notes where note.h==hand{
                let t=lesson.tick(note.t),e=max(t+1,lesson.tick(note.end)),nt=UInt8(clamping:note.n),vel=UInt8(clamping:bounded(Int((127*note.v).rounded()),1,127))
                events.append(Event(t:t,rank:3,data:[UInt8(0x90+channel),nt,vel]));events.append(Event(t:e,rank:2,data:[UInt8(0x80+channel),nt,0]))
            }
            for pedal in lesson.pedals{events.append(Event(t:lesson.tick(pedal.time),rank:1,data:[UInt8(0xb0+channel),UInt8(clamping:pedal.number),UInt8(clamping:bounded(Int((127*pedal.value).rounded()),0,127))]))}
            bytes+=track(events,end)
        }
        return Data(bytes)
    }
}
