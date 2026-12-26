import Foundation
import AVFoundation
import CoreMedia
#if canImport(MusicUnderstanding)
import MusicUnderstanding
#endif

struct NativeRhythmResult {
    var tempos:[NativeTempo]
    var meters:[NativeMeter]
    var bpm:Double
    var confidence:Double
    var stableTriple:Bool=false
}
struct NativeRhythm {
    private struct Attack {var time:Double;var weight:Double}
    private static func mean(_ array:[Double])->Double{array.reduce(0,+)/Double(max(1,array.count))}
    private static func percentile(_ a:[Double],_ p:Double)->Double{let x=a.sorted();return x.isEmpty ? 0:x[min(x.count-1,Int(Double(x.count)*p))]}
    private static func wrap(_ t:Double,_ period:Double)->Double{t-(t/period).rounded()*period}
    static func signal(_ pcm:[Float],rate:Double=22050)throws->([Double],[Double],Double){
        let hop=Int((rate/100).rounded()),count=(pcm.count+hop-1)/hop,n=2048,fft=try NativeFFT(n)
        let window=(0..<n).map{Float(0.5-0.5*cos(2*Double.pi*Double($0)/Double(n)))}
        let bins=[max(1,Int(50*Double(n)/rate)),Int(220*Double(n)/rate),Int(1500*Double(n)/rate),min(n/2,Int(7000*Double(n)/rate))]
        var previous=[Double](repeating:0,count:n/2),bands=[[Double]](repeating:[Double](repeating:0,count:count),count:3)
        var frame=[Float](repeating:0,count:n)
        for f in 0..<count{
            let start=f*hop-n/2
            for i in 0..<n{let j=start+i;frame[i]=(j>=0 && j<pcm.count ? pcm[j]:0)*window[i]}
            let x=fft.transform(frame)
            for b in 0..<3{if bins[b]<bins[b+1]{for k in bins[b]..<bins[b+1]{
                let level=log1p(hypot(Double(x.real[k]),Double(x.imag[k])))
                if f>0{bands[b][f]+=max(0,level-previous[k])};previous[k]=level
            }}}
        }
        var all=[Double](repeating:0,count:count),low=all
        for b in 0..<3{
            let scale=max(1e-8,percentile(bands[b],0.95))
            for i in 0..<count{let v=bounded(bands[b][i]/scale,0,3);all[i]+=v/3;if b==0{low[i]=v}}
        }
        func smooth(_ a:[Double])->[Double]{a.indices.map{0.5*a[$0]+0.25*($0>0 ? a[$0-1]:0)+0.25*($0+1<a.count ? a[$0+1]:0)}}
        return(smooth(all),smooth(low),rate/Double(hop))
    }
    static func estimate(_ pcm:[Float],notes:[DetectedNote],duration:Double)throws->NativeRhythmResult{
        let fallback=NativeRhythmResult(tempos:[NativeTempo(tick:0,bpm:120)],meters:[NativeMeter(tick:0,numerator:4,denominator:4)],bpm:120,confidence:0)
        guard duration>=2,notes.count>=3 else{return fallback}
        let (novelty,low,fps)=try signal(pcm)
        guard novelty.count>5 else{return fallback}
        var onset=[Double](repeating:0,count:novelty.count)
        for note in notes{let at=Int((note.start*fps).rounded());for d in -4...4 where at+d>=0 && at+d<onset.count{
            onset[at+d]+=bounded(note.amplitude,0.12,1)*exp(-0.5*pow(Double(d)/1.5,2))
        }}
        let scale=max(1e-8,percentile(onset,0.98))
        let mix=novelty.indices.map{0.56*novelty[$0]+0.44*bounded(onset[$0]/scale,0,3)}
        let center=mean(mix)
        func corr(_ lag:Int)->Double{
            guard lag>0,lag<mix.count else{return 0};var a=0.0,b=0.0,c=0.0
            for i in 0..<mix.count-lag{let x=mix[i]-center,y=mix[i+lag]-center;a+=x*y;b+=x*x;c+=y*y}
            return a/max(1e-9,sqrt(b*c))
        }
        let minLag=Int(floor(fps*60/205)),maxLag=Int(ceil(fps*60/44))
        var correlations=[Double](repeating:0,count:2*maxLag+2)
        for i in max(1,minLag-1)..<correlations.count{correlations[i]=corr(i)}
        var candidates=[(lag:Int,score:Double,bpm:Double)]()
        for i in minLag...maxLag where correlations[i]>=correlations[i-1] && correlations[i]>=correlations[i+1]{
            let bpm=60*fps/Double(i),score=correlations[i]+0.36*max(0,correlations[2*i])+0.12*max(0,correlations[Int((Double(i)/2).rounded())])-0.035*abs(log2(bpm/90))
            candidates.append((i,score,bpm))
        }
        candidates.sort{$0.score>$1.score}
        guard let best=candidates.first,correlations[best.lag]>=0.065 else{return fallback}
        func refine(_ lag:Int)->Double{
            let l=correlations[lag-1],c=correlations[lag],r=correlations[lag+1],den=l-2*c+r
            return Double(lag)+(den < -1e-5 ? bounded(0.5*(l-r)/den,-0.5,0.5):0)
        }
        var lag=refine(best.lag)
        if best.bpm>=110,let double=candidates.first(where:{abs(Double($0.lag)/(2*lag)-1)<0.035 && $0.bpm>=48 && $0.score>best.score*0.92}){lag=refine(double.lag)}
        var period=lag/fps,phase=0.0,phaseScore = -Double.infinity
        func interp(_ data:[Double],_ at:Double)->Double{
            guard at>=0,at<Double(data.count-1) else{return 0};let i=Int(at),f=at-Double(i);return data[i]*(1-f)+data[i+1]*f
        }
        for f in 0..<max(1,Int(lag)){
            var t=Double(f),sum=0.0,count=0
            while t<min(Double(mix.count-1),lag*20){sum+=interp(mix,t)+0.4*interp(mix,t+lag/2)+0.12*interp(mix,t+lag/4)+0.12*interp(mix,t+lag*0.75);count+=1;t+=lag}
            let score=sum/Double(max(1,count));if score>phaseScore{phaseScore=score;phase=Double(f)/fps}
        }
        var attackGroups=[[DetectedNote]]()
        for n in sortedNotes(notes){
            if let g=attackGroups.last,n.start-(g.first?.start ?? n.start)<=0.045,!g.contains(where:{$0.pitch==n.pitch}){attackGroups[attackGroups.count-1].append(n)}else{attackGroups.append([n])}
        }
        let attacks=attackGroups.map{Attack(time:median($0.map(\.start)),weight:1+min(0.5,0.1*Double($0.count)))}
        func coherence(_ events:[Attack],_ p:Double,_ at:Double)->Double{
            let sigma=min(0.055,p*0.15)
            return events.reduce(0){$0+$1.weight*exp(-0.5*pow(wrap($1.time-at,p)/sigma,2))}/max(1e-8,events.reduce(0){$0+$1.weight})
        }
        var noveltyEvents=[Attack]()
        let floor=percentile(novelty,0.65),noveltyScale=max(1e-8,percentile(novelty,0.95))
        if novelty.count>5{for i in 2..<novelty.count-2 where novelty[i]>=floor && novelty[i]>=novelty[i-1] && novelty[i]>novelty[i+1]{
            let a=Attack(time:Double(i)/fps,weight:bounded(novelty[i]/noveltyScale,0.08,1.5))
            if let last=noveltyEvents.last,a.time-last.time<0.075{if a.weight>last.weight{noveltyEvents[noveltyEvents.count-1]=a}}else{noveltyEvents.append(a)}
        }}
        struct Pulse{let p:Double;let phase:Double;let notes:Double;let audio:Double;let score:Double}
        func fit(_ nominal:Double)->Pulse?{
            let bound=min(0.055,max(0.023,nominal*0.055)),step=max(0.00022,min(0.001,nominal/(max(duration,8)*22)))
            var best:Pulse?,p=nominal-bound
            while p<=nominal+bound{
                defer{p+=step}
                if p<0.23 || p>1.5{continue}
                var re=0.0,im=0.0
                for a in attacks{let v=2*Double.pi*a.time/p;re+=cos(v)*a.weight;im+=sin(v)*a.weight}
                let seed=atan2(im,re)*p/(2*Double.pi)
                for d in stride(from:-0.03,through:0.0301,by:0.015){
                    let q=wrap(seed+d,p),ns=coherence(attacks,p,q),ascore=max(coherence(noveltyEvents,p,q-0.025),coherence(noveltyEvents,p,q),coherence(noveltyEvents,p,q+0.025)),score=0.79*ns+0.21*ascore
                    if best==nil || score>best!.score{best=Pulse(p:p,phase:q,notes:ns,audio:ascore,score:score)}
                }
            }
            return best
        }
        var meter=4,stableTriple=false,confidence=bounded(correlations[best.lag],0,1)
        let bpm=60/period
        if bpm>=43 && bpm<=78 && duration>=8 && notes.count>=18 && confidence>=0.12 && attacks.count>=12 && noveltyEvents.count>=12,
           let triple=fit(period/3),let duple=fit(period/2){
            let aligned=attacks.filter{abs(wrap($0.time-triple.phase,triple.p))<=min(0.095,triple.p*0.24)}
            let slots=Set(aligned.map{Int((($0.time-triple.phase)/triple.p).rounded())})
            let slotCounts=(0..<3).map{k in aligned.filter{((Int((($0.time-triple.phase)/triple.p).rounded())%3)+3)%3==k}.count}
            let frac=Double(aligned.count)/Double(max(1,attacks.count)),coverage=Double(slots.count)/max(1,duration/triple.p)
            let spread=median(aligned.map{abs(wrap($0.time-triple.phase,triple.p))})
            let quad=fit(period/4)
            if triple.notes>=0.58 && triple.audio>=0.30 && frac>=0.67 && coverage>=0.33 && Double(slotCounts.min() ?? 0)>=max(3,Double(slotCounts.max() ?? 0)*0.2) && triple.score>duple.score+0.07 && (quad==nil || triple.score>=quad!.score-0.035) && spread<=0.075{
                period=triple.p;phase=triple.phase;meter=3;stableTriple=true;confidence=max(confidence,triple.score)
            }
        }
        if !stableTriple{
            var accents=[Double](),t=phase
            while t<duration && accents.count<500{accents.append(interp(low,t*fps)+0.35*interp(mix,t*fps));t+=period}
            func meterScore(_ count:Int)->Double{let groups=(0..<count).map{k in mean(accents.indices.filter{$0%count==k}.map{accents[$0]})};return ((groups.max() ?? 0)-(groups.min() ?? 0))/(mean(groups)+0.1)}
            if meterScore(3)>meterScore(4)*1.6 && meterScore(3)>0.35{meter=3}
        }
        let scoreBPM=60/period
        var tempos=[NativeTempo(tick:0,bpm:scoreBPM)]
        // For non-stable meter, fit local beat duration against nearby source
        // attacks and acoustic novelty instead of quantizing any notes.
        if !stableTriple{
            var at=max(0,phase),current=period,chunk=0
            while at<duration && chunk<5000{
                let expected=at+4*current
                let begin=at,end=min(duration,expected)
                let nearby=attacks.filter{$0.time>=begin-0.12 && $0.time<=end+0.12}
                var corrections=[Double]()
                for e in nearby{let d=wrap(e.time-at,current/2);if abs(d)<current*0.16{corrections.append(d)}}
                let adjustment=corrections.count>=4 ? bounded(median(corrections)/4,-current*0.025,current*0.025):0
                current=bounded(current+adjustment,period*0.90,period*1.10)
                if chunk>0{tempos.append(NativeTempo(tick:chunk*4*480,bpm:60/current))}
                at+=4*current;chunk+=1
            }
        }
        return NativeRhythmResult(tempos:tempos,meters:[NativeMeter(tick:0,numerator:meter,denominator:4)],bpm:scoreBPM,confidence:confidence,stableTriple:stableTriple)
    }
    static func apple(_ url:URL,fallback:NativeRhythmResult,duration:Double)async->NativeRhythmResult{
        #if canImport(MusicUnderstanding)
        if #available(iOS 27.0,*),!fallback.stableTriple{
            do{
                let session=try await MusicUnderstandingSession(asset:AVURLAsset(url:url))
                let result=try await session.analyze(for:[.rhythm])
                guard let rhythm=result.rhythm else{return fallback}
                let beats=rhythm.beats.map{CMTimeGetSeconds($0)}.filter{$0.isFinite && $0>=0 && $0<=duration+0.1}.sorted()
                guard beats.count>=4 else{return fallback}
                let gaps=(1..<beats.count).map{beats[$0]-beats[$0-1]}.filter{$0>=0.22 && $0<=1.7}
                let period=median(gaps),bpm=60/max(1e-8,period)
                guard Double(gaps.count)>=Double(beats.count-1)*0.78,bpm>=40,bpm<=240,beats[0]<=period*2.5 else{return fallback}
                let ratio=bpm/fallback.bpm
                if fallback.confidence>0.25 && ratio>1.8 && ratio<2.2{return fallback}
                let first=max(0,Int((beats[0]/period).rounded())),firstEnd=min(2,beats.count-1)
                var tempo=[NativeTempo(tick:0,bpm:bounded(60*Double(first+firstEnd)/max(0.01,beats[firstEnd]),40,240))]
                for i in firstEnd..<beats.count-1{
                    let b=60/(beats[i+1]-beats[i]);if b<40 || b>240{return fallback}
                    tempo.append(NativeTempo(tick:(first+i)*480,bpm:b))
                }
                var meter=fallback.meters.first?.numerator ?? 4
                let bars=rhythm.bars.map{CMTimeGetSeconds($0)}.filter{$0.isFinite}
                if bars.count>1{
                    var counts=[Int:Int]()
                    for i in 0..<bars.count-1{
                        let n=beats.filter{$0>=bars[i]-0.06 && $0<bars[i+1]-0.06}.count
                        if n>=2 && n<=6{counts[n,default:0]+=1}
                    }
                    if let mode=counts.max(by:{$0.value<$1.value}),Double(mode.value)>Double(counts.values.reduce(0,+))*0.6,[2,3,4].contains(mode.key){meter=mode.key}
                }
                return NativeRhythmResult(tempos:tempo,meters:[NativeMeter(tick:0,numerator:meter,denominator:4)],bpm:bpm,confidence:max(fallback.confidence,0.5))
            }catch{return fallback}
        }
        #endif
        return fallback
    }
}
