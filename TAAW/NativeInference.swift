import Foundation
import Accelerate

struct DetectedNote: Equatable {
    var pitch:Int
    var start:Double
    var duration:Double
    var amplitude:Double
    var confidence:Double=1
    var voice:Int=0
    var end:Double{start+duration}
}
struct NativePedal: Equatable { var number:Int;var time:Double;var value:Double }
func sortedNotes(_ notes:[DetectedNote])->[DetectedNote]{notes.sorted{$0.start==$1.start ? $0.pitch<$1.pitch:$0.start<$1.start}}
func median(_ x:[Double])->Double{let a=x.sorted();return a.isEmpty ? 0:a[a.count/2]}
func closeSource(_ notes:[DetectedNote],_ n:DetectedNote,_ tolerance:Double=0.075)->Bool{
    notes.contains{$0.pitch==n.pitch && abs($0.start-n.start)<=tolerance && min($0.end,n.end)-max($0.start,n.start)>=min(0.04,n.duration*0.65)}
}
func sourceFrequency(_ pitch:Int)->Double{440*pow(2,Double(pitch-69)/12)}
struct PitchProbe {
    let pcm:[Float];let rate:Double
    func tone(_ pitch:Int,_ time:Double,_ harmonic:Int=1)->Double{
        let f=sourceFrequency(pitch)*Double(harmonic)
        guard f<rate*0.43 else{return 0}
        let len=max(2,Int((rate*bounded(5/f,0.040,0.115)).rounded())),at=Int((time*rate).rounded())-len/2
        let w=2*Double.pi*f/rate,cs=cos(w),sn=sin(w)
        var re=0.0,im=0.0,a=1.0,b=0.0,weight=0.0
        for i in 0..<len{
            let win=0.5-0.5*cos(2*Double.pi*Double(i)/Double(len-1))
            let k=at+i,v=(k>=0 && k<pcm.count ? Double(pcm[k]):0)*win
            re+=v*a;im+=v*b;weight+=win;let na=a*cs-b*sn;b=b*cs+a*sn;a=na
        }
        return hypot(re,im)/max(weight,1)
    }
    func energy(_ note:DetectedNote)->Double{
        let at=max(0,Int((note.start*rate).rounded())),f=sourceFrequency(note.pitch)
        let len=min(pcm.count-at,max(32,Int((rate*min(max(0.075,5/f),max(0.02,note.duration),0.16)).rounded())))
        if len<32{return 0}
        var sum=0.0
        for h in 1...4 where f*Double(h)<rate*0.43{
            let w=2*Double.pi*f*Double(h)/rate,cs=cos(w),sn=sin(w)
            var a=1.0,b=0.0,re=0.0,im=0.0
            for i in 0..<len{
                let v=Double(pcm[at+i])*(0.5-0.5*cos(2*Double.pi*Double(i)/Double(len-1)))
                re+=v*a;im+=v*b;let na=a*cs-b*sn;b=b*cs+a*sn;a=na
            }
            sum+=(re*re+im*im)/Double(len*len*h*h)
        }
        return sqrt(sum)
    }
}
struct NativeDettato {
    static func maps(_ mono:[Float],precision:Bool,cancel:()->Bool,progress:(String)->Void)throws->[[Float]]{
        let model=try DettatoRunner(modelPath:assetURL(precision ? "precision/piano_note_pedal.onnx":"dettato/transcriber.onnx").path)
        let window=precision ? 160000:128000,frameHop=precision ? 160:320,step=precision ? 80000:32000
        let heads=precision ? 4:6,rows=precision ? 1000:400,outputRows=precision ? 1001:400
        let frames=(mono.count+frameHop-1)/frameHop
        var maps=[[Float]](repeating:[Float](repeating:0,count:frames*88),count:heads)
        var weight=[Float](repeating:0,count:frames)
        let taper=(0..<rows).map{Float(0.5-0.5*cos(2*Double.pi*Double($0+1)/Double(rows+1)))}
        let starts=Array(stride(from:-window/2,to:mono.count,by:step))
        for (idx,start) in starts.enumerated(){
            if cancel(){throw CancellationError()}
            progress("\(precision ? "High-resolution verification":"Dettato") · window \(idx+1)/\(starts.count)")
            try autoreleasepool {
                let chunk=mono.window(start,window)
                let out=floats(try model.runWindow(floatData(chunk)))
                guard out.count==heads*outputRows*88 else{throw StudioError.message("Invalid native piano model dimensions.")}
                let frame=start/frameHop,a=max(0,frame),b=min(frames,frame+rows)
                if a<b{for t in a..<b{
                    let j=t-frame,w=taper[j];weight[t]+=w
                    for h in 0..<heads{let src=(h*outputRows+j)*88,dst=t*88;for p in 0..<88{maps[h][dst+p]+=out[src+p]*w}}
                }}
            }
        }
        for h in 0..<heads{for t in 0..<frames{let w=max(1e-7,weight[t]);for p in 0..<88{maps[h][t*88+p]/=w}}}
        return maps
    }
    static func decode(_ maps:[[Float]],duration:Double,extendSustained:Bool=true)->[DetectedNote]{
        guard maps.count==6,!maps[0].isEmpty else{return []}
        let frames=maps[0].count/88
        func peak(_ m:[Float],_ t:Int,_ p:Int,_ th:Float)->Bool{
            let c=m[t*88+p],a=t>0 ? m[(t-1)*88+p]:-1,b=t+1<frames ? m[(t+1)*88+p]:-1
            return c>=th && c>a && c>=b
        }
        func refine(_ m:[Float],_ t:Int,_ p:Int)->Double{
            let c=m[t*88+p],a=t>0 ? m[(t-1)*88+p]:c,b=t+1<frames ? m[(t+1)*88+p]:c,den=2*(c-min(a,b))
            return den>1e-6 ? Double(bounded((b-a)/den,-0.5,0.5)):0
        }
        var notes=[DetectedNote]()
        for voice in 0..<2{
            let on=maps[voice*3],fr=maps[voice*3+1],off=maps[voice*3+2],th:Float=voice==0 ? 0.25:0.30
            for p in 0..<88{
                var starts=[Int](),ends=[Int](),lows=[Int]()
                for t in 0..<frames{
                    if peak(on,t,p,th){starts.append(t)}
                    if peak(off,t,p,0.30){ends.append(t)}
                    if fr[t*88+p]<0.4 && (t+1>=frames || fr[(t+1)*88+p]<0.4){lows.append(t)}
                }
                var accepted=[Int]()
                for t in starts.sorted(by:{on[$0*88+p]==on[$1*88+p] ? $0<$1:on[$0*88+p]>on[$1*88+p]}){
                    if !accepted.contains(where:{abs($0-t)<=3}){accepted.append(t)}
                }
                starts=accepted.sorted()
                var e=0,l=0
                for (idx,t0) in starts.enumerated(){
                    let u0=Double(t0)+refine(on,t0,p),next=idx+1<starts.count ? starts[idx+1]:frames
                    while l<lows.count && lows[l]<t0+1{l+=1};while e<ends.count && ends[e]<t0+2{e+=1}
                    let ef=l<lows.count ? lows[l]:frames,eo=e<ends.count ? ends[e]:frames
                    let u1:Double
                    if eo<frames && eo<=min(ef,next){u1=Double(eo)+refine(off,eo,p)}
                    else if ef<=next{u1=Double(ef)-0.5}else{u1=Double(next)+(next<frames ? refine(on,next,p):0)}
                    let start=bounded(u0*0.02,0,duration),end=bounded(max(u1*0.02,start+0.02),start,duration)
                    if end>start+0.001{
                        let confidence=Double(on[bounded(Int(u0.rounded()),0,frames-1)*88+p])
                        notes.append(DetectedNote(pitch:p+21,start:start,duration:end-start,amplitude:bounded(confidence,0.1,1),confidence:confidence,voice:voice+1))
                    }
                }
            }
        }
        notes=sortedNotes(notes)
        if !extendSustained{return notes}
        for idx in notes.indices{
            let n=notes[idx],p=n.pitch-21,voice=n.voice-1,at=Int((n.end/0.02).rounded())
            if at<0 || at>=frames-1{continue}
            let next=notes[(idx+1)...].first(where:{$0.pitch==n.pitch && $0.voice==n.voice})?.start ?? duration
            let fr=maps[voice*3+1],off=maps[voice*3+2],cap=min(frames-1,Int(floor(min(next,n.end+0.5)/0.02)))
            if cap<at{continue};var missing=0,last=at
            for t in at...cap{if fr[t*88+p]>=0.30{missing=0;last=t}else{missing+=1;if missing>=3{break}}}
            if last>=at+2 && fr[min(frames-1,at+1)*88+p]>=0.30 && off[at*88+p]<0.7{
                let end=min(next,duration,Double(last)*0.02+0.01)
                if end>n.end{notes[idx].duration=end-n.start}
            }
        }
        return notes
    }
    static func precisionDecode(_ maps:[[Float]],duration:Double)->[DetectedNote]{
        guard maps.count==4 else{return []}
        let total=maps[0].count/88
        let onset=maps[0],offset=maps[1],frame=maps[2],velocity=maps[3]
        var notes=[DetectedNote]()
        for p in 0..<88{
            func peaks(_ m:[Float],_ th:Float,_ radius:Int)->([Bool],[Double]){
                var flags=[Bool](repeating:false,count:total),shift=[Double](repeating:0,count:total)
                if total<=2*radius{return(flags,shift)}
                for i in radius..<total-radius{
                    let x=m[i*88+p];if x<=th{continue}
                    var monotone=true
                    for j in 0..<radius{if m[(i-j)*88+p]<m[(i-j-1)*88+p] || m[(i+j)*88+p]<m[(i+j+1)*88+p]{monotone=false;break}}
                    if !monotone{continue}
                    let l=m[(i-1)*88+p],r=m[(i+1)*88+p],den=2*(x-min(l,r))
                    flags[i]=true;shift[i]=den>1e-8 ? Double(bounded((r-l)/den,-0.5,0.5)):0
                }
                return (flags,shift)
            }
            let on=peaks(onset,0.3,2),off=peaks(offset,0.3,4)
            var start = -1,dis = -1,release = -1
            func add(_ s:Int,_ e:Int,_ shift:Double){
                let a=bounded((Double(s)+on.1[s])/100,0,duration),b=bounded(max(a+0.01,(Double(e)+shift)/100),a,duration)
                if b>a{notes.append(DetectedNote(pitch:p+21,start:a,duration:b-a,amplitude:bounded(Double(velocity[s*88+p]),0.02,1),confidence:Double(onset[s*88+p])))}
            }
            for i in 0..<total{
                if on.0[i]{if start>=0{add(start,max(start+1,i-1),0);dis = -1;release = -1};start=i}
                if start>=0 && i>start{
                    if frame[i*88+p]<=0.1 && dis<0{dis=i}
                    if off.0[i] && release<0{release=i}
                    if dis>=0{let e=release>=0 && release-start>dis-release ? release:dis;add(start,e,off.1[e]);start = -1;dis = -1;release = -1}
                    if start>=0 && (i-start>=600 || i==total-1){add(start,i,off.1[i]);start = -1;dis = -1;release = -1}
                }
            }
        }
        return sortedNotes(notes)
    }
    static func needsPrecision(_ notes:[DetectedNote])->Bool{
        notes.contains{n in notes.contains{p in abs(p.start-n.start)<0.1 && ((abs(p.pitch-n.pitch)==1 && n.duration>0.45 && p.duration>0.45) || (n.confidence<0.65 && p.duration>0.24 && [12,19,24,28,31].contains(n.pitch-p.pitch)))}}
    }
}
struct NativeSourceVerification {
    static func mergeExpression(_ detected:[DetectedNote],_ piano:[DetectedNote],_ pedals:[NativePedal],_ probe:PitchProbe)->([DetectedNote],[NativePedal]){
        let energies=detected.map(probe.energy),sorted=energies.sorted(),ref=sorted.isEmpty ? 0.01:sorted[Int(Double(sorted.count)*0.85)]
        var matches=0
        let result=detected.enumerated().map{idx,n -> DetectedNote in
            var value=n
            if let p=piano.filter({$0.pitch==n.pitch && abs($0.start-n.start)<0.105 && min($0.end,n.end)>max($0.start,n.start)}).min(by:{abs($0.start-n.start)<abs($1.start-n.start)}){
                matches+=1;value.amplitude=bounded(p.amplitude,0.02,1)
            }else{value.amplitude=bounded(0.13+0.47*pow(energies[idx]/max(ref,0.00001),0.43),0.10,0.82)}
            return value
        }
        return(result,matches>=min(4,result.count) && Double(matches)/Double(max(1,result.count))>=0.25 ? pedals:[])
    }
    static func validate(_ input:[DetectedNote],probe:PitchProbe,other:[DetectedNote],piano:[DetectedNote],precision:[DetectedNote])->[DetectedNote]{
        var notes=sortedNotes(input),removed=Set<Int>()
        for i in notes.indices{
            let n=notes[i]
            if n.confidence>0.57 || n.duration>0.42 || closeSource(other,n){continue}
            let lower=notes.filter{$0.pitch<n.pitch && [12,19,24,28,31].contains(n.pitch-$0.pitch) && abs($0.start-n.start)<=0.09 && $0.duration>=max(0.24,n.duration*2.2) && $0.confidence>=0.63}.sorted{abs($0.start-n.start)<abs($1.start-n.start)}
            for p in lower{
                let h=Int((sourceFrequency(n.pitch)/sourceFrequency(p.pitch)).rounded()),t0=max(n.start,p.start)+0.045
                let times=[t0,t0+0.045,t0+0.09,t0+0.15].filter{$0<p.end}
                if times.count<2{continue}
                let ratio=median(times.map{probe.tone(n.pitch,$0)/max(1e-7,probe.tone(p.pitch,$0,h))})
                let upper=median(times.map{probe.tone(n.pitch,$0)}),fund=median(times.map{probe.tone(p.pitch,$0)})
                let corroborated=closeSource(piano,n) || closeSource(precision.filter{$0.duration>=0.25},n)
                if ratio>0.55 && ratio<1.75 && fund>0.0002 && upper<fund*1.15 && (!corroborated || n.duration<=0.075){removed.insert(i);break}
            }
        }
        var previous=[Int:Int]()
        for i in notes.indices where !removed.contains(i){
            let n=notes[i],t=n.start
            if let idx=previous[n.pitch]{
                let p=notes[idx]
                if abs(t-p.start)<=0.022 && min(p.end,n.end)>t+0.012 && p.voice != 0 && n.voice != 0 && p.voice != n.voice{
                    notes[idx].duration=max(p.end,n.end)-p.start;notes[idx].amplitude=max(p.amplitude,n.amplitude);notes[idx].confidence=max(p.confidence,n.confidence);removed.insert(i);continue
                }
                if t-p.end<=0.055 && t-p.start>=0.075 && p.duration>=0.13 && n.duration<=(n.pitch<=52 ? 0.42:0.25) && !closeSource(other,n) && !closeSource(piano,n){
                    var ratios=[Double](),drops=[Double](),pre=[Double]()
                    for h in 1...3{
                        let left=[-0.12,-0.08,-0.04].map{probe.tone(n.pitch,t+$0,h)}
                        let right=[0.025,0.055,0.09].map{probe.tone(n.pitch,t+min($0,n.duration*0.72),h)}
                        let a=median(left),b=right.max() ?? 0
                        pre.append(a);ratios.append(b/max(a,1e-7));drops.append(b/max(min(left[2],probe.tone(n.pitch,t,h)),1e-7))
                    }
                    let continuous=pre[0]>0.00018 && probe.tone(n.pitch,t)>pre[0]*0.55 && ratios[0]>0.50
                    let attack=ratios[0]>1.40 || ratios[1]>1.85 && pre[1]>0.00014 || ratios[2]>1.85 && pre[2]>0.00014 || drops[0]>1.85 || drops[1]>2.6 && pre[1]>0.00014 || drops[2]>2.6 && pre[2]>0.00014
                    if continuous && !attack{notes[idx].duration=max(p.end,n.end)-p.start;removed.insert(i);continue}
                }
            }
            previous[n.pitch]=i
        }
        return notes.enumerated().filter{!removed.contains($0.offset)}.map(\.element)
    }
    static func reconcile(_ notes:[DetectedNote],_ precision:[DetectedNote],probe:PitchProbe,secondary:[DetectedNote])->[DetectedNote]{
        let duration=Double(probe.pcm.count)/probe.rate
        return notes.map{n in
            guard let p=precision.filter({$0.pitch==n.pitch && abs($0.start-n.start)<0.07}).min(by:{abs($0.start-n.start)<abs($1.start-n.start)}) else{return n}
            var value=n
            let near=notes.contains{abs($0.pitch-n.pitch)==1 && abs($0.start-n.start)<0.1 && $0.duration>0.65}
            let short=secondary.filter{$0.pitch==n.pitch && abs($0.start-n.start)<0.095 && $0.duration<0.20}
            if near && n.duration>0.45 && p.duration<0.18 && p.duration<n.duration*0.28 && !short.isEmpty {
                let next=min(n.duration,max(0.03,p.end-n.start,short.map{$0.end-n.start}.max() ?? 0))
                if next<n.duration*0.5{value.duration=next;return value}
            }
            let lower=notes.contains{$0.pitch<n.pitch && [12,19,24,28,31].contains(n.pitch-$0.pitch) && abs($0.start-n.start)<0.09 && $0.duration>0.24}
            if lower && n.confidence<0.65 && p.duration>n.duration+0.35 && p.duration>0.4{
                let ref=[0.05,0.12,0.20].map{probe.tone(n.pitch,n.start+$0)}.max() ?? 0
                let next=notes.filter{$0.pitch==n.pitch && $0.start>n.start+0.025}.map(\.start).min() ?? duration
                var last=n.end,miss=0
                let cap=min(duration,next,p.end,n.end+1.5)
                if ref>0.0001{
                    var t=n.end+0.05
                    while t<cap{if probe.tone(n.pitch,t)>=ref*0.22{last=t;miss=0}else{miss+=1;if miss>=3{break}};t+=0.05}
                    if last>n.end+0.15{value.duration=last-n.start}
                }
            }
            return value
        }
    }
}
struct NativeBasicPitch {
    static func transcribe(_ mono:[Float],cancel:()->Bool,progress:(String)->Void)throws->[DetectedNote]{
        let model=try NativeTensorRunner(modelPath:assetURL("basic-pitch/nmp.onnx").path)
        var padded=[Float](repeating:0,count:mono.count+3840+43844);padded.replaceSubrange(3840..<3840+mono.count,with:mono)
        let total=Int(floor(Double(mono.count)*86/22050)),windows=(mono.count+3840+36163)/36164
        if total<3{return []}
        var frame=[Float](repeating:0,count:total*88),onset=frame,h=0
        for w in 0..<windows where h<total{
            if cancel(){throw CancellationError()}
            progress("Independent pitch evidence · \(w+1)/\(windows)")
            try autoreleasepool{
                let out=try nativeTensor(model,Array(padded[w*36164..<w*36164+43844]),[1,43844,1])
                guard let f=out["StatefulPartitionedCall:1"],let o=out["StatefulPartitionedCall:2"],f.count==15136,o.count==15136 else{throw StudioError.message("Basic Pitch returned unexpected output.")}
                let n=min(142,total-h),a=1320,b=a+n*88
                frame.replaceSubrange(h*88..<(h+n)*88,with:f[a..<b]);onset.replaceSubrange(h*88..<(h+n)*88,with:o[a..<b]);h+=n
            }
        }
        return decode(frame,onset,total)
    }
    static func decode(_ frames:[Float],_ onsets:[Float],_ count:Int)->[DetectedNote]{
        var combined=[Float](repeating:0,count:frames.count),highest:Float=0,peak:Float=0
        for t in frames.indices{
            highest=max(highest,onsets[t])
            if t>=176{let v=max(0,min(frames[t]-frames[t-88],frames[t]-frames[t-176]));combined[t]=v;peak=max(peak,v)}
        }
        let scale:Float=peak>0 ? highest/peak:0
        for t in combined.indices{combined[t]=max(onsets[t],combined[t]*scale)}
        var remain=frames,result=[DetectedNote]()
        func suppress(_ t:Int,_ p:Int){let i=t*88+p;remain[i]=0;if p>0{remain[i-1]=0};if p<87{remain[i+1]=0}}
        func time(_ t:Int)->Double{Double(t)*256/22050-0.010326077097505668*Double(t/172)}
        func add(_ a:Int,_ b:Int,_ p:Int){
            guard b-a>6,a>=0,b<=count else{return}
            var amp:Double=0
            for t in a..<b{amp+=Double(frames[t*88+p])}
            result.append(DetectedNote(pitch:p+21,start:time(a),duration:time(b)-time(a),amplitude:amp/Double(b-a),confidence:Double(max(onsets[a*88+p],combined[a*88+p]))))
        }
        for t in stride(from:count-2,through:1,by:-1){
            for p in stride(from:87,through:0,by:-1){
                let i=t*88+p,v=combined[i]
                if !(v>0.6 && v>combined[i-88] && v>combined[i+88]){continue}
                var e=t+1,miss=0
                while e<count-1 && miss<11{miss=remain[e*88+p]<0.4 ? miss+1:0;e+=1}
                e-=miss
                if e-t>6{for j in t..<e{suppress(j,p)};add(t,e,p)}
            }
        }
        let candidates=remain.indices.filter{remain[$0]>0.4}.sorted{remain[$0]==remain[$1] ? $0<$1:remain[$0]>remain[$1]}
        for i in candidates{
            if remain[i]<=0.4{continue}
            let t=i/88,p=i%88;remain[i]=0
            var s=t+1,miss=0
            while s<count-1 && miss<11{miss=remain[s*88+p]<0.4 ? miss+1:0;suppress(s,p);s+=1}
            let end=s-1-miss;s=t-1;miss=0
            while s>0 && miss<11{miss=remain[s*88+p]<0.4 ? miss+1:0;suppress(s,p);s-=1}
            add(s+1+miss,end,p)
        }
        return sortedNotes(result)
    }
}
struct NativeTranskun {
    private struct Interval{let begin:Int;let end:Int;let track:Int}
    private struct Event{let pitch:Int;let start:Double;var end:Double;let onset:Bool;var offset:Bool;let velocity:Int}
    private static let hopTime=1024.0/44100
    private static func bernoulli(_ raw:Float)->Double{
        let x=Double(raw);if x>25{return 0.5};if x < -25{return -0.5}
        let t=1/(1+exp(-x)),o=t-0.5
        let r=abs(o)<0.001 ? 0.5+(1.0/3+16.0/45*o*o)*o:t/(2*t-1)+1/(log(1-t)-log(t))
        return bounded((r-0.5)/0.99,-0.5,0.5)
    }
    static func transcribe(_ pcm:[Float],cancel:()->Bool,progress:(String)->Void)throws->([DetectedNote],[NativePedal]){
        let mel=floats(try Data(contentsOf:assetURL("transkun/freq2mels.f32"))),windows=floats(try Data(contentsOf:assetURL("transkun/windows.f32")))
        guard mel.count==2049*229,windows.count==6*4096 else{throw StudioError.message("Invalid Transkun frontend.")}
        let fft=try NativeFFT(4096)
        var lo=[Int](repeating:2049,count:229),hi=[Int](repeating:-1,count:229)
        for m in 0..<229{for f in 0..<2049 where mel[f*229+m] != 0{lo[m]=min(lo[m],f);hi[m]=f}}
        let stride=Int(ceil(3*44100/1024))*1024,pad=stride,size=stride*2,count=(pad+pcm.count+stride-1)/stride
        var forced=[Int](repeating:pad/1024,count:90),events=[Int:[Event]]()
        // Run one pair of bounded six-second windows at a time. Native ORT
        // frees each result and does not retain a WASM linear-memory heap.
        let model=try NativeTensorRunner(modelPath:assetURL("transkun/transkun.onnx").path)
        let heads=try NativeTensorRunner(modelPath:assetURL("transkun/transkun-heads.onnx").path)
        for index in 0..<count{
            if cancel(){throw CancellationError()}
            progress("Piano expression · segment \(index+1) of \(count)")
            let start=index*stride-pad,segment=pcm.window(start,size)
            let out:[Event] = try autoreleasepool {
                let frames=(segment.count+1023)/1024+1
                var padded=[Float](repeating:0,count:(frames-1)*1024+4096)
                padded.replaceSubrange(2048..<2048+segment.count,with:segment)
                var sum=0.0,sq=0.0
                for f in 0..<frames{for j in 0..<4096{let v=Double(padded[f*1024+j]);sum+=v;sq+=v*v}}
                let n=Double(frames*4096),mean=sum/n,variance=max(0,(sq-sum*sum/n)/(n-1)),scale=1/(sqrt(variance)+1e-8)
                let b=log(1e-5)
                var features=[Float](repeating:0,count:frames*229*6),frame=[Float](repeating:0,count:4096),power=[Float](repeating:0,count:2049)
                for f in 0..<frames{
                    if f%24==0 && cancel(){throw CancellationError()}
                    for k in 0..<6 {
                        for j in 0..<4096{frame[j]=Float((Double(padded[f*1024+j])-mean)*scale)*windows[k*4096+j]}
                        let spectrum=fft.transform(frame)
                        for j in 0..<2049{power[j]=(spectrum.real[j]*spectrum.real[j]+spectrum.imag[j]*spectrum.imag[j])/4096}
                        for m in 0..<229{
                            var value=0.0
                            if lo[m]<=hi[m]{for j in lo[m]...hi[m]{value+=Double(power[j])*Double(mel[j*229+m])}}
                            features[(f*229+m)*6+k]=Float((log(value+1e-5)-b)/(-b))
                        }
                    }
                }
                var modelOut=try nativeTensor(model,features,[1,frames,229,6])
                guard let scores=modelOut.values.first(where:{$0.count==frames*frames*90}),let ctx=modelOut.values.first(where:{$0.count==90*frames*256}) else{throw StudioError.message("Unexpected Transkun evidence.")}
                modelOut.removeAll()
                var dp=[Float](repeating:0,count:frames*90),next=[Int](repeating:-1,count:(frames-1)*90)
                for s in 0..<90{dp[(frames-1)*90+s]=max(0,scores[((frames-1)*frames+frames-1)*90+s])}
                for e in Swift.stride(from:frames-2,through:0,by:-1){
                    for s in 0..<90{
                        var best=dp[(e+1)*90+s],pos = -1
                        for u in e+1..<frames{
                            let value=dp[u*90+s]+scores[(u*frames+e)*90+s]
                            if value>best{best=value;pos=u}
                        }
                        next[e*90+s]=pos;dp[e*90+s]=best+max(0,scores[(e*frames+e)*90+s])
                    }
                }
                var flat=[Interval]()
                for s in 0..<90{
                    var i=bounded(forced[s],0,frames-1)
                    while i<frames-1{
                        if scores[(i*frames+i)*90+s]>0{flat.append(Interval(begin:i,end:i,track:s))}
                        let e=next[i*90+s]
                        if e<0{i+=1}else{flat.append(Interval(begin:i,end:e,track:s));i=e}
                    }
                    if scores[((frames-1)*frames+frames-1)*90+s]>0{flat.append(Interval(begin:frames-1,end:frames-1,track:s))}
                }
                if flat.isEmpty{forced=[Int](repeating:0,count:90);return []}
                var attr=[Float](repeating:0,count:flat.count*768)
                for (i,n) in flat.enumerated(){
                    let a=(n.track*frames+n.begin)*256,b=(n.track*frames+n.end)*256,base=i*768
                    for j in 0..<256{let v=ctx[a+j],w=ctx[b+j];attr[base+j]=v;attr[base+256+j]=w;attr[base+512+j]=v*w}
                }
                let output=try nativeTensor(heads,attr,[flat.count,768])
                guard let vel=output.values.first(where:{$0.count==flat.count*128}),let of=output.values.first(where:{$0.count==flat.count*4}) else{throw StudioError.message("Unexpected Transkun attributes.")}
                var finish=[Int](repeating:0,count:90),last=[Double](repeating:0,count:90),events=[Event]()
                for (i,n) in flat.enumerated(){
                    var velocity=0,best = -Float.infinity
                    for v in 0..<128 where vel[i*128+v]>best{best=vel[i*128+v];velocity=v}
                    let p=n.track==0 ? -64:n.track==1 ? -67:n.track+19
                    let on=n.begin>0 || of[i*4+2]>0,off=n.end<frames-1 || of[i*4+3]>0
                    let a=max(last[n.track],(Double(n.begin)+bernoulli(of[i*4]))*hopTime),b=max(a+1e-8,(Double(n.end)+bernoulli(of[i*4+1]))*hopTime)
                    last[n.track]=b;if off{finish[n.track]=n.end}
                    let origin=Double(start)/44100
                    events.append(Event(pitch:p,start:max(0,a+origin),end:max(b+origin,max(0,a+origin)),onset:on,offset:off,velocity:bounded(velocity,1,127)))
                }
                forced=finish.map{max(0,$0-stride/1024)}
                return events.sorted{if $0.start != $1.start{return $0.start<$1.start};if $0.end != $1.end{return $0.end<$1.end};return $0.pitch<$1.pitch}
            }
            for e in out{
                var list=events[e.pitch] ?? []
                if let last=list.last,e.start<last.end{
                    if e.onset{list[list.count-1]=e}else{list[list.count-1].end=max(last.end,e.end);list[list.count-1].offset=e.offset}
                }else if e.onset{list.append(e)}
                events[e.pitch]=list
            }
        }
        let duration=Double(pcm.count)/44100
        var notes=[DetectedNote](),pedals=[NativePedal]()
        for (pitch,var items) in events{
            if !items.isEmpty{items[items.count-1].offset=true}
            let valid=items.filter(\.offset).sorted{$0.start<$1.start}
            for (idx,e) in valid.enumerated(){
                let a=bounded(e.start,0,duration),b=bounded(min(e.end,idx+1<valid.count ? valid[idx+1].start:duration),0,duration)
                if b-a<0.012{continue}
                if pitch>=21 && pitch<=108{notes.append(DetectedNote(pitch:pitch,start:a,duration:b-a,amplitude:Double(e.velocity)/127))}
                else if pitch == -64 || pitch == -67{pedals.append(NativePedal(number:-pitch,time:a,value:1));pedals.append(NativePedal(number:-pitch,time:b,value:0))}
            }
        }
        return(sortedNotes(notes),pedals.sorted{$0.time==$1.time ? $0.value<$1.value:$0.time<$1.time})
    }
}
struct NativeProfessionalTranscriber {
    static func transcribe(_ clip:PCMClip,cancel:()->Bool,progress:(String)->Void)throws->([DetectedNote],[NativePedal]){
        let mono=try clip.resampled(16000,mono:true).mono,probe=PitchProbe(pcm:mono,rate:16000)
        let (detected,proposals)=try autoreleasepool{() throws -> ([DetectedNote],[NativeEvidence.Proposal]) in
            let maps=try NativeDettato.maps(mono,precision:false,cancel:cancel,progress:progress)
            let length=Double(mono.count)/16000
            let detected=NativeDettato.decode(maps,duration:length)
            guard !detected.isEmpty,DettatoRunner.hasEvidenceBudget() else{return(detected,[])}
            let raw=NativeDettato.decode(maps,duration:length,extendSustained:false)
            do{return(detected,try NativeEvidence.proposals(raw,maps:maps,pcm:mono,cancel:cancel,progress:progress))}
            catch{if cancel(){throw CancellationError()};progress("AI duration evidence unavailable; retaining original timing.");return(detected,[])}
        }
        guard !detected.isEmpty else{throw StudioError.message("No pitched notes detected by Dettato.")}
        if cancel(){throw CancellationError()}
        var piano=[DetectedNote](),pedals=[NativePedal](),other=[DetectedNote](),precision=[DetectedNote]()
        do {let input=try clip.resampled(44100,mono:true).mono
            (piano,pedals)=try NativeTranskun.transcribe(input,cancel:cancel,progress:progress)
        }catch{if cancel(){throw CancellationError()};progress("Piano expression unavailable; preserving detected notes.")}
        var notes: [DetectedNote]
        (notes,pedals)=NativeSourceVerification.mergeExpression(detected,piano,pedals,probe)
        do{let input=try clip.resampled(22050,mono:true).mono;other=try NativeBasicPitch.transcribe(input,cancel:cancel,progress:progress)}
        catch{if cancel(){throw CancellationError()};progress("Independent pitch model unavailable; checking acoustic evidence.")}
        if NativeDettato.needsPrecision(notes){
            do {precision=try autoreleasepool{let maps=try NativeDettato.maps(mono,precision:true,cancel:cancel,progress:progress);return NativeDettato.precisionDecode(maps,duration:Double(mono.count)/16000)}}
            catch{if cancel(){throw CancellationError()};progress("High-resolution verifier unavailable.")}
        }
        if cancel(){throw CancellationError()}
        progress("Verifying source note attacks")
        notes=NativeSourceVerification.validate(notes,probe:probe,other:other,piano:piano,precision:precision)
        if !precision.isEmpty{notes=NativeSourceVerification.reconcile(notes,precision,probe:probe,secondary:piano)}
        if !proposals.isEmpty{
            progress("Refining source-supported note durations")
            notes=NativeEvidence.refine(notes,proposals,duration:Double(mono.count)/16000,probe:probe)
        }
        guard !notes.isEmpty else{throw StudioError.message("No source-supported piano notes detected.")}
        return(sortedNotes(notes),pedals)
    }
}

// Derived numerical feature definitions from Dettato (Copyright 2026 KobiMusic),
// Apache License 2.0, source 097b0bd3061ff367e36d4f9a1b9970aa0a62ae1a.
// Native Swift implementation for Midiverse; only source-associated note end proposals
// may be adopted, never model insertions/deletions or replacement pitches/onsets.

struct NativeEvidence {
    static let channels=368
    static let dimension=769
    struct Proposal {
        let pitch:Int
        let voice:Int
        let sourceStart:Double
        let proposedStart:Double
        let proposedEnd:Double
        let keep:Double
    }
    struct Lane {
        let a:Int
        let b:Int
        let p:Int
        let voice:Int
    }
    static func lanes(_ notes:[DetectedNote],frames:Int)->[Lane]{
        notes.map{n in
            let a=bounded(Int((n.start/0.02).rounded(.toNearestOrEven)),0,frames-1)
            let b=bounded(Int((n.end/0.02).rounded(.toNearestOrEven)),a+1,frames)
            return Lane(a:a,b:b,p:n.pitch-21,voice:n.voice)
        }
    }
    static func mapFeatures(_ maps:[[Float]],_ lane:Lane)->[Float]{
        let a=lane.a,b=lane.b,p=lane.p,v=(lane.voice-1)*3,T=maps[0].count/88,span=max(1,b-a)
        func val(_ head:Int,_ t:Int,_ key:Int)->Float{guard key>=0 && key<88 else{return 0};return maps[head][bounded(t,0,T-1)*88+key]}
        var out=( -2...2).map{val(v,a+$0,p)}
        for j in 0..<8{out.append(val(v+1,a+j*span/8,p))}
        for j in [1,3,6,12]{out.append(val(v+1,b-1+j,p))}
        out.append((1...5).map{a-$0>=0 ? val(v+1,a-$0,p):0}.max() ?? 0)
        var peak:Float=0,loc:Float=0
        if a+1<min(b+12,T){for t in (a+1)..<min(b+12,T){
            let x=val(v+2,t,p);if t==a+1 || x>peak{peak=x;loc=min(Float(t-a)/Float(span),2)}
        }}
        out += [peak,loc,val(v+2,b-1,p)]
        let o=3-v
        out.append((-1...1).map{val(o,a+$0,p)}.max() ?? 0)
        out.append(val(o+1,a,p))
        out.append((0..<4).map{val(o+1,a+$0*span/4,p)}.reduce(0,+)/4)
        out.append(lane.voice==2 ? 1:0)
        for delta in [-1,1,-12,12,19,24]{out.append((-1...1).map{val(0,a+$0,p+delta)}.max() ?? 0)}
        return out
    }
    static func standardize(_ x:ArraySlice<Float>)->(Float,[Float]){
        let mean=x.reduce(Float(0),+)/Float(channels)
        let std=sqrt(x.reduce(Float(0)){$0+($1-mean)*($1-mean)}/Float(channels))+0.000001
        let z=x.map{(bounded(($0-mean)/std,-3.96,3.96)*32).rounded(.toNearestOrEven)/32}
        return (Float(Float16(log(std))),z)
    }
    static func context(on:[Float],dur:[Float],pitch:[Int])->[Float]{
        func sl(_ x:Float)->Float{(x<0 ? -1:1)*log1p(abs(x)*20)}
        var result=[Float]();result.reserveCapacity(on.count*8)
        for i in on.indices{
            var previous:Float=10,previousGap:Float=10,next:Float=10,chord:Float=0,dense:Float=0,near:Float=0
            for j in on.indices{
                let dt=on[j]-on[i],ad=abs(dt)
                if ad<0.035{chord+=1};if ad<0.5{dense+=1}
                if i != j && pitch[i]==pitch[j]{
                    if ad<0.25{near+=1}
                    if dt<=0 && -dt<previous{previous = -dt;previousGap=on[i]-(on[j]+dur[j])}
                    if dt>0 && dt<next{next=dt}
                }
            }
            let overlap=next<10 ? dur[i]-next:-10
            result += [sl(previous),sl(previousGap),sl(next),sl(overlap),log1p(chord),log1p(dense),log1p(dense),log1p(near)]
        }
        return result
    }
    static func grid(on:[Float])->[Float]{
        let periods=(0..<72).map{exp(log(0.18)+Double($0)/71*(log(1.5)-log(0.18)))}
        let ph=periods.map{period -> (Double,Double) in
            let angle=on.map{2*Double.pi*Double($0)/period}
            let a=angle.reduce(0){$0+cos($1)},b=angle.reduce(0){$0+sin($1)}
            return (atan2(b,a),hypot(a,b)/Double(max(1,on.count)))
        }
        var ranks=ph.map{ $0.1 },selected=[Int]()
        for _ in 0..<2{
            let k=ranks.indices.max{a,b in ranks[a]==ranks[b] ? a>b:ranks[a]<ranks[b]} ?? 0
            selected.append(k)
            for j in max(0,k-3)...min(ranks.count-1,k+3){ranks[j] = -1}
        }
        return on.flatMap{t in
            selected.flatMap{k -> [Float] in
                let base=2*Double.pi*Double(t)/periods[k]-ph[k].0
                var f=[Float]()
                for m in [1,2,3,4,6,8]{f += [Float(sin(Double(m)*base)),Float(cos(Double(m)*base))]}
                return f+[Float(ph[k].1),Float(log(periods[k]))]
            }
        }
    }
    static func boxBin(_ logits:ArraySlice<Float>,_ half:Int)->Int{
        let mx=logits.max() ?? 0
        let p=logits.map{exp(Double($0-mx))}
        var prefix=[0.0];for x in p{prefix.append(prefix.last!+x)}
        var best=0,value = -Double.infinity
        for i in p.indices{
            let mass=prefix[min(p.count,i+half+1)]-prefix[max(0,i-half)]
            if mass>value{best=i;value=mass}
        }
        return best
    }
    static func i64(_ a:[Int])->Data{a.map{Int64($0)}.withUnsafeBytes{Data($0)}}
    static func i32(_ a:[Int])->Data{a.map{Int32($0)}.withUnsafeBytes{Data($0)}}
    static func proposals(_ notes:[DetectedNote],maps:[[Float]],pcm:[Float],cancel:()->Bool,progress:(String)->Void)throws->[Proposal]{
        guard DettatoRunner.hasEvidenceBudget(),!notes.isEmpty,notes.count<=12000,maps.count==6,maps[0].count>=88 else{return []}
        let frames=maps[0].count/88,ls=lanes(notes,frames:frames)
        let taper=(0..<400).map{Float(0.5-0.5*cos(2*Double.pi*Double($0+1)/401))}
        let starts=Array(stride(from:-64000,to:pcm.count,by:32000))
        var wsum=[Float](repeating:0,count:frames)
        for start in starts{
            let g=start/320,a=max(0,g),b=min(frames,g+400)
            if a<b{for t in a..<b{wsum[t]+=taper[t-g]}}
        }
        // The hidden tensor is never retained in Swift or accumulated across a song.
        // Native runner reduces it to the current notes' weighted onset / mean vectors.
        var hidden=[Float](repeating:0,count:notes.count*2*channels)
        try autoreleasepool{
            let model=try DettatoRunner(modelPath:assetURL("dettato/transcriber-taps.onnx").path)
            for (i,start) in starts.enumerated(){
                if cancel(){throw CancellationError()}
                let g=start/320,lo=max(0,g),hi=min(frames,g+400)
                let sel=ls.indices.filter{ls[$0].b>lo && ls[$0].a<hi}
                if sel.isEmpty{continue}
                guard DettatoRunner.hasEvidenceBudget() else{throw StudioError.message("Insufficient memory for the optional duration model.")}
                progress("AI duration evidence · window \(i+1)/\(starts.count)")
                try autoreleasepool{
                    var weight=[Float](repeating:0,count:400)
                    for t in lo..<hi{weight[t-g]=taper[t-g]/max(wsum[t],0.000001)}
                    let spans=sel.flatMap{[ls[$0].a-g,ls[$0].b-g,ls[$0].p]}
                    let data=try model.hidden(pcm:floatData(pcm.window(start,128000)),spans:i32(spans),weights:floatData(weight))
                    let part=floats(data)
                    guard part.count==sel.count*2*channels,part.allSatisfy({$0.isFinite}) else{throw StudioError.message("Invalid AI duration evidence.")}
                    for (k,j) in sel.enumerated(){for c in 0..<(2*channels){hidden[j*2*channels+c]+=part[k*2*channels+c]}}
                }
            }
        }
        if cancel(){throw CancellationError()}
        var ev=[Float]();ev.reserveCapacity(notes.count*dimension)
        for i in notes.indices{
            let k=i*2*channels
            for c in (k+channels)..<(k+2*channels){hidden[c]/=Float(max(1,ls[i].b-ls[i].a))}
            let (s0,z0)=standardize(hidden[k..<(k+channels)]),(s1,z1)=standardize(hidden[(k+channels)..<(k+2*channels)])
            ev += mapFeatures(maps,ls[i]).map{Float(Float16($0))}+[s0,s1]+z0+z1
        }
        hidden.removeAll(keepingCapacity:false)
        guard DettatoRunner.hasEvidenceBudget() else{return []}
        let model=try DettatoRunner(modelPath:assetURL("dettato/evidence.onnx").path)
        var groups=[Int:[Int]]()
        for j in notes.indices{groups[Int(floor(notes[j].start/8)),default:[]].append(j)}
        var result=[Proposal]()
        for block in groups.keys.sorted(){
            if cancel(){throw CancellationError()}
            guard let ids=groups[block],!ids.isEmpty,ids.count<=512 else{continue}
            progress("AI duration analysis · segment \(block+1)/\((groups.keys.max() ?? 0)+1)")
            let t0=Double(block)*8
            let pitch=ids.map{notes[$0].pitch}
            let on=ids.map{Float((notes[$0].start*10000).rounded()/10000-t0)}
            let dur=ids.map{Float(max(0.001,((notes[$0].end*10000).rounded()-(notes[$0].start*10000).rounded())/10000))}
            let velocity=ids.map{bounded(Int((1+126*(notes[$0].confidence-0.25)/0.75).rounded(.toNearestOrEven)),1,127)}
            let rows=ids.flatMap{Array(ev[($0*dimension)..<(($0+1)*dimension)])}
            let data=try model.repair(inputs:[i64([Int](repeating:0,count:ids.count)),i64(pitch),i64(velocity),floatData(on),floatData(dur),floatData(rows),floatData(context(on:on,dur:dur,pitch:pitch)),floatData(grid(on:on))],noteCount:ids.count)
            let out=floats(data),n=ids.count
            guard out.count==n*(1+201+161),out.allSatisfy({$0.isFinite}) else{throw StudioError.message("Invalid AI duration prediction.")}
            for (k,j) in ids.enumerated(){
                let don=boxBin(out[(n+k*201)..<(n+(k+1)*201)],10)
                let dr=boxBin(out[(202*n+k*161)..<(202*n+(k+1)*161)],3)
                let start=Double(on[k])+t0+Double(don)*0.005-0.5
                let end=start+max(0.01,Double(dur[k])*exp(Double(dr)*0.05-4))
                let keep=1/(1+exp(-Double(out[k])))
                if start.isFinite && end.isFinite && start>=t0 && start<t0+8{
                    result.append(Proposal(pitch:pitch[k],voice:notes[j].voice,sourceStart:notes[j].start,proposedStart:start,proposedEnd:end,keep:keep))
                }
            }
        }
        return result
    }
    // A bounded edit policy deliberately leaves the learned note count, pitch,
    // onset, velocity, and pedal events under control of the stable engine.
    static func acousticSupports(_ n:DetectedNote,target:Double,probe:PitchProbe)->Bool{
        let a=min(n.end,target),b=max(n.end,target)
        // The model proposes a release, but direct measurement of the source must
        // also support its direction. Retain original timing if evidence is weak.
        let early=[0.04,0.08,0.13,0.18].map{n.start+$0}.filter{$0<a}
        let refTimes=early.isEmpty ? [(n.start+a)/2]:early
        let ref=refTimes.map{probe.tone(n.pitch,$0)}.max() ?? 0
        guard ref>0.0001 else{return false}
        let measured=(0..<4).map{j in probe.tone(n.pitch,a+0.02+(b-a-0.04)*Double(j)/3)}.sorted()
        let ratio=(measured[1]+measured[2])/(2*ref)
        return target>n.end ? ratio>=0.20:ratio<0.10
    }
    static func refine(_ notes:[DetectedNote],_ proposals:[Proposal],duration:Double,probe:PitchProbe)->[DetectedNote]{
        var used=Set<Int>()
        return notes.enumerated().map{ i,n in
            guard let k=proposals.indices.filter({!used.contains($0) && proposals[$0].pitch==n.pitch && abs(proposals[$0].sourceStart-n.start)<0.05}).min(by:{abs(proposals[$0].sourceStart-n.start)<abs(proposals[$1].sourceStart-n.start)}) else{return n}
            used.insert(k)
            let p=proposals[k]
            guard p.keep>=0.65,abs(p.proposedStart-n.start)<=0.06 else{return n}
            let next=notes[(i+1)...].first(where:{$0.pitch==n.pitch && $0.start>n.start+0.001})?.start ?? duration
            let end=min(duration,next,p.proposedEnd),change=end-n.end
            guard end>=n.start+0.03,abs(change)>=0.10,abs(change)<=0.80,acousticSupports(n,target:end,probe:probe) else{return n}
            var updated=n;updated.duration=end-n.start;return updated
        }
    }
}

