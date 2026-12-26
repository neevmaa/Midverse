import Foundation

enum NativeArrangement {
    struct Chord {var root:Int?;var pcs:[Int];var score:Double;var kind:Int}
    struct Group {
        var time:Double;var beat:Int;var notes:[NativePianoNote]
        var harmony=Chord(root:nil,pcs:[],score:0,kind:-1)
        var period=0.5;var lowMid=47.0;var activeBass=Double.infinity
        var candidates:[(NativePianoNote,Double)]=[]
    }
    struct Config{
        let limit:Int;let span:Int;let bassRange:ClosedRange<Int>;let center:Int;let motion:Double;let bassMode:Int;let inner:Bool
    }
    static let descriptions=[
        "original":"Unchanged source notes and timing.",
        "beginner":"Connected melody · simple bass at harmonic accents · one note per hand.",
        "intermediate":"Melody, bass and source chord colors · comfortable voice leading.",
        "advanced":"Full source texture and phrasing · refined two-hand concert voicings."
    ]
    static let configs=[
        "beginner":Config(limit:1,span:0,bassRange:33...60,center:47,motion:1.05,bassMode:1,inner:false),
        "intermediate":Config(limit:3,span:10,bassRange:25...65,center:44,motion:0.7,bassMode:2,inner:true),
        "advanced":Config(limit:5,span:12,bassRange:21...72,center:43,motion:0.35,bassMode:0,inner:true)
    ]
    static func pc(_ p:Int)->Int{(p%12+12)%12}
    static func arrange(_ lesson:NativeLesson,level:String)->[NativePianoNote]{
        guard let cfg=configs[level] else{return lesson.notes}
        var notes: [NativePianoNote] = []
        for (idx, n) in lesson.notes.enumerated() { var value = n; value.sourceId = idx; notes.append(value) }
        notes.sort { a,b in
            if a.t == b.t {return a.n < b.n}
            return a.t < b.t
        }
        guard !notes.isEmpty else{return []}
        let beats=lesson.beatGrid
        let step=60/max(30,min(300,lesson.tempos.first?.bpm ?? 120))
        func index(_ t:Double)->Int{
            guard !beats.isEmpty else{return max(0,Int(t/step))}
            var lo=0,hi=beats.count-1
            while lo<hi{let mid=(lo+hi+1)/2;if beats[mid].time<=t+0.018{lo=mid}else{hi=mid-1}}
            return lo
        }
        func length(_ i:Int)->Double{
            if i+1<beats.count{return bounded(beats[i+1].time-beats[i].time,0.16,2.5)}
            return step
        }
        let templates=[[0,4,7],[0,3,7],[0,3,6],[0,4,8],[0,2,7],[0,5,7],[0,4,7,10],[0,4,7,11],[0,3,7,10],[0,3,6,10]]
        struct ChordState{var score:Double;var path:[Chord]}
        var chordStates=[ChordState(score:0,path:[])]
        for (i,beat) in beats.enumerated(){
            let start=beat.time-0.12*length(i),stop=beat.time+length(i)
            var hist=[Double](repeating:0,count:12),bottom=hist
            for n in notes where n.t<stop+0.02 && n.end>start{
                let overlap=max(0,min(n.end,stop)-max(n.t,start)),w=min(overlap,length(i))*(0.45+0.55*n.v)
                hist[pc(n.n)]+=w;if n.h=="L" || n.n<55{bottom[pc(n.n)]+=w*(n.n<48 ? 1.3:1)}
            }
            let sum=hist.reduce(0,+),base=bottom.reduce(0,+)
            var candidates=[Chord]()
            if sum>1e-5 && hist.filter({$0>sum*0.075}).count>=2{
                for root in 0..<12{for (k,c) in templates.enumerated(){
                    let pcs=c.map{pc(root+$0)},inside=pcs.reduce(0){$0+hist[$1]}/sum,observed=pcs.filter{hist[$0]>sum*0.065}.count
                    let score=inside*2.2-(1-inside)*1.6+(base>0 ? bottom[root]/base*0.72:0)+hist[root]/sum*0.25-0.24*Double(pcs.count-observed)
                    if observed>=2{candidates.append(Chord(root:root,pcs:pcs,score:score,kind:k))}
                }}
            }
            candidates=Array(candidates.sorted{$0.score>$1.score}.prefix(7));candidates.append(Chord(root:nil,pcs:[],score:sum>0.001 ? 0.63:1,kind:-1))
            chordStates=candidates.map{chord in
                chordStates.map{prev in
                    let p=prev.path.last,same=chord.root==p?.root && chord.kind==p?.kind,rootSame=chord.root==p?.root
                    let penalty=same ? 0:rootSame ? 0.12:(chord.root==nil || p?.root==nil) ? 0.16:0.36
                    return ChordState(score:prev.score+chord.score-penalty,path:prev.path+[chord])
                }.max(by:{$0.score<$1.score})!
            }
        }
        let harmony=chordStates.max(by:{$0.score<$1.score})?.path ?? []
        var groups=[Group]()
        for n in notes{
            let b=index(n.t),tol=bounded(length(b)*0.075,0.016,0.047)
            if let g=groups.last,n.t-g.time<=tol{groups[groups.count-1].notes.append(n)}
            else{groups.append(Group(time:n.t,beat:b,notes:[n]))}
        }
        let left=notes.filter{$0.h=="L"},right=notes.filter{$0.h=="R"}
        let rightMid=right.isEmpty ? median(notes.map{Double($0.n)}):median(right.map{Double($0.n)})
        let leftMid=left.isEmpty ? rightMid-12:median(left.map{Double($0.n)})
        let split = !left.isEmpty && !right.isEmpty && rightMid-leftMid>4
        for i in groups.indices{
            var g=groups[i]
            let period=length(g.beat),radius=period*2.6
            let local=notes.filter{$0.t>=g.time-radius && $0.t<=g.time+radius}
            let upper=local.filter{!split || $0.h=="R"}
            let upperMid=(upper.isEmpty ? local:upper).isEmpty ? rightMid:median((upper.isEmpty ? local:upper).map{Double($0.n)})
            let top=g.notes.map(\.n).max() ?? 60
            let cutoffStart = g.time - 0.055
            let cutoffEnd = g.time + 0.035
            let activeUpper: [NativePianoNote] = local.filter { n in
                n.t < cutoffStart && n.end > cutoffEnd && (!split || n.h == "R")
            }
            g.harmony=g.beat<harmony.count ? harmony[g.beat]:Chord(root:nil,pcs:[],score:0,kind:-1);g.period=period
            let localLeft=local.filter{split ? $0.h=="L":Double($0.n)<upperMid-5}
            g.lowMid=localLeft.isEmpty ? leftMid:median(localLeft.map{Double($0.n)})
            let soundingBass = localLeft.filter { n in n.t < g.time - 0.045 && n.end > g.time + 0.04 }
            g.activeBass = soundingBass.map { Double($0.n) }.min() ?? Double.infinity
            g.candidates=Array(g.notes.map{n -> (NativePianoNote,Double) in
                let upperWeight=bounded((Double(n.n)-upperMid)/10,-1.1,1.1),d=bounded(n.d/period,0,2)
                var score=1.1+upperWeight+(split ? (n.h=="R" ? 1.1:-1.8):0.15)+(n.n==top ? 0.75:-Double(top-n.n)*0.17)+0.48*d+0.35*n.v
                if activeUpper.contains(where:{$0.n>n.n+4}){score-=0.65}
                if split && n.h=="L" && g.notes.contains(where:{$0.h=="R"}){score-=1.8}
                if split && n.h=="L" && Double(n.n)<leftMid+5{score-=2.15}
                return(n,score)
            }.sorted{$0.1>$1.1}.prefix(5))
            groups[i]=g
        }
        struct MelodyState{let score:Double;let last:NativePianoNote?;let chosen:Set<Int>}
        var beam=[MelodyState(score:0,last:nil,chosen:[])]
        for g in groups{
            var next=[MelodyState]()
            for state in beam{
                let sounding=(state.last?.end ?? -100)>g.time+0.025, gap=g.time-(state.last?.end ?? -100)
                let top=g.candidates.first?.1 ?? 0
                next.append(MelodyState(score:state.score-(top>2.2 && !sounding ? 0.55:0),last:state.last,chosen:state.chosen))
                for (n,v) in g.candidates where v>=0.2{
                    let distance=abs(n.n-(state.last?.n ?? n.n))
                    var penalty=gap<g.period*1.6 ? Double(max(0,distance-3))*0.195:0
                    if sounding,let p=state.last{
                        if p.n>n.n+3{penalty+=1.25}
                        if n.n==p.n && n.t-p.t<0.08{penalty+=0.8}
                        if n.d<g.period*0.2 && n.n<p.n{penalty+=1}
                    }
                    var chosen=state.chosen;chosen.insert(n.sourceId)
                    next.append(MelodyState(score:state.score+v-1.85-penalty,last:n,chosen:chosen))
                }
            }
            next.sort{$0.score>$1.score};var seen=Set<Int>();beam=[]
            for b in next where seen.insert(b.last?.sourceId ?? -1).inserted{beam.append(b);if beam.count>=18{break}}
        }
        let melody=beam.first?.chosen ?? []
        var candidates=[(Group,NativePianoNote)]()
        for g in groups{
            let high=g.notes.first(where:{melody.contains($0.sourceId)})?.n ?? 128
            let pool=g.notes.filter{n in
                if melody.contains(n.sourceId) || n.n>=high{return false}
                let threshold=min(leftMid+7,g.lowMid+4)
                let low=Double(n.n)<=threshold && (split ? n.h=="L" || Double(n.n)<=leftMid:Double(n.n)<rightMid-4 || g.notes.count>1)
                let anchor=g.harmony.root==pc(n.n) && n.d>g.period*0.85 && Double(n.n)<=g.lowMid+6 && n.h=="L"
                return (low || anchor) && !(g.activeBass+7<Double(n.n) && n.d<g.period*0.95)
            }
            guard let low=pool.map({ (n:NativePianoNote) in n.n }).min() else{continue}
            func score(_ n:NativePianoNote)->Double{(n.h=="L" ? 1.1:0)+(n.n==low ? 1.2:-Double(n.n-low)*0.18)+bounded(n.d/g.period,0,1.8)*0.55+(g.harmony.root==pc(n.n) ? 0.65:0)}
            if let n=pool.max(by:{score($0)<score($1)}){candidates.append((g,n))}
        }
        var bass=[NativePianoNote](),last:(Group,NativePianoNote)?
        for candidate in candidates{
            let (g,n)=candidate
            if cfg.bassMode==0{bass.append(n);continue}
            guard let (pg,p)=last else{bass.append(n);last=candidate;continue}
            let newPitch=pc(n.n) != pc(p.n),later=g.beat != pg.beat
            let rootChanged=g.harmony.root != nil && pg.harmony.root != nil && g.harmony.root != pg.harmony.root
            let accent=g.beat<beats.count && beats[g.beat].beat==1
            let moving=cfg.bassMode==2 && !later && newPitch && n.t-p.t>=g.period*0.47 && n.n<p.n+3 && p.end<=n.t+0.055
            if moving || later && (rootChanged || newPitch || accent || n.t-p.end>0.055 || g.beat-pg.beat>=2){bass.append(n);last=candidate}
        }
        let bassIDs=Set(bass.map(\.sourceId))
        struct BassState{let cost:Double;let p:Int?;let note:NativePianoNote?;let path:[Int:Int]}
        var bassBeam=[BassState(cost:0,p:nil,note:nil,path:[:])]
        for n in bass{
            var choices=cfg.bassRange.filter{pc($0)==pc(n.n)}
            if choices.isEmpty{choices=[n.n]}
            bassBeam=choices.map{p in
                bassBeam.map{state in
                    let jump=p-(state.p ?? p),realJump=n.n-(state.note?.n ?? n.n),gap=n.t-(state.note?.end ?? -100)
                    let w=level=="advanced" ? 1.7:level=="intermediate" ? 1.15:0.85
                    let cost=Double(abs(p-n.n))*w+Double(abs(p-cfg.center))*0.14+(gap<1.5 ? Double(max(0,abs(jump)-5))*cfg.motion+0.10*Double(abs(jump-realJump)):0)
                    var path=state.path;path[n.sourceId]=p
                    return BassState(cost:state.cost+cost,p:p,note:n,path:path)
                }.min(by:{$0.cost<$1.cost})!
            }
        }
        let bassPitches=bassBeam.min(by:{$0.cost<$1.cost})?.path ?? [:]
        var retainedInner:Set<Int>?=nil
        if level=="intermediate"{
            var byBeat=[Int:[(NativePianoNote,Group)]]()
            for g in groups{for n in g.notes where !melody.contains(n.sourceId) && !bassIDs.contains(n.sourceId){byBeat[g.beat,default:[]].append((n,g))}}
            var keep=Set<Int>()
            for (beat,a) in byBeat{
                let all=groups.filter{$0.beat==beat}.flatMap(\.notes),mel=all.filter{melody.contains($0.sourceId)}.count,hasBass=all.contains{bassIDs.contains($0.sourceId)}
                let cap=mel>=4 ? 1:hasBass ? 2:3
                if a.count<=cap{keep.formUnion(a.map{$0.0.sourceId});continue}
                var marked=Set<Int>(),distinct=Set<Int>()
                let spread=(a.last?.0.t ?? 0)-(a.first?.0.t ?? 0)
                if spread>(a.first?.1.period ?? step)*0.24 && cap>=2,let first=a.first,let last=a.last{marked.insert(first.0.sourceId);marked.insert(last.0.sourceId);distinct.insert(pc(first.0.n));distinct.insert(pc(last.0.n))}
                func score(_ item:(NativePianoNote,Group))->Double{
                    let (n,g)=item,third=g.harmony.pcs.count>1 && g.harmony.pcs[1]==pc(n.n)
                    return (third ? 1.7:0)+(g.harmony.pcs.contains(pc(n.n)) ? 1:0)+(distinct.contains(pc(n.n)) ? 0:0.9)+bounded(n.d/g.period,0,1.4)*0.7+n.v*0.6
                }
                for (n,_) in a.sorted(by:{score($0)>score($1)}){if marked.count>=cap{break};if !distinct.contains(pc(n.n)) || spread>0.08{marked.insert(n.sourceId);distinct.insert(pc(n.n))}}
                keep.formUnion(marked)
            }
            retainedInner=keep
        }
        var out=[NativePianoNote](),active=[Int](),center=[String:Int](),kept=Set<Int>()
        let rank=["inner":1,"bass":2,"melody":3]
        func role(_ n:NativePianoNote)->String{melody.contains(n.sourceId) ? "melody":bassIDs.contains(n.sourceId) ? "bass":"inner"}
        for g in groups{
            let anchors=g.notes.filter{role($0) != "inner"}.sorted{if $0.t==$1.t{return (rank[role($0)] ?? 0)>(rank[role($1)] ?? 0)};return $0.t<$1.t}
            let inner=g.notes.filter{role($0)=="inner" && (retainedInner?.contains($0.sourceId) ?? true)}
            var chosen=anchors
            if cfg.inner{chosen+=inner.sorted{
                func score(_ n:NativePianoNote)->Double{(g.harmony.pcs.contains(pc(n.n)) ? 1.5:0)+bounded(n.d/g.period,0,1.5)*0.7+n.v*0.9}
                return score($0)>score($1)
            }}
            for n in chosen{
                if kept.contains(n.sourceId){continue}
                let r=role(n),preferred=r=="melody" ? "R":r=="bass" ? "L":n.h
                if r=="inner" && level=="intermediate"{
                    let same=out.filter{abs($0.t-n.t)<0.008}
                    if same.count>=4 || same.contains(where:{pc($0.n)==pc(n.n)}){continue}
                }
                active=active.filter{out[$0].end>g.time+0.00001}
                var best:(String,Int,Double,[Int])?
                for hand in (r=="inner" ? [preferred,preferred=="L" ? "R":"L"]:[preferred]){
                    let pitches=r=="melody" ? [n.n]:r=="bass" ? [bassPitches[n.sourceId] ?? n.n,n.n]:[n.n,n.n-12,n.n+12]
                    for p in Array(Set(pitches)).sorted() where p>=21 && p<=108{
                        let current=active.filter{out[$0].h==hand && out[$0].end>n.t+0.00001 && out[$0].t<n.end-0.00001}
                        let other=active.filter{out[$0].h != hand && out[$0].end>n.t+0.00001 && out[$0].t<n.end-0.00001}
                        var victims=(current+other).filter{i in let x=out[i];return x.h==hand ? x.n==p:hand=="L" ? x.n<=p:x.n>=p}
                        func canRelease(_ i:Int)->Bool{let x=out[i];return x.t<n.t-0.008 && (rank[x.role] ?? 1)<=(rank[r] ?? 1) && (r != "inner" || x.role=="inner")}
                        if victims.contains(where:{!canRelease($0)}){continue}
                        func fits()->Bool{let a=current.filter{!victims.contains($0)},pitches=[p]+a.map{out[$0].n};return a.count<cfg.limit && (pitches.max() ?? p)-(pitches.min() ?? p)<=cfg.span}
                        while !fits(){guard let v=current.filter({!victims.contains($0) && canRelease($0)}).min(by:{(rank[out[$0].role] ?? 1)<(rank[out[$1].role] ?? 1)}) else{break};victims.append(v)}
                        if !fits(){continue}
                        let target=r=="bass" ? bassPitches[n.sourceId] ?? n.n:n.n,travel=center[hand].map{abs(p-$0)} ?? 0
                        let cost=Double(abs(p-target))*(r=="inner" ? 1.1:1.7)+(hand != preferred ? 0.7:0)+Double(max(0,travel-7))*0.07+victims.reduce(0){$0+(out[$1].end-n.t)*(0.8+Double(rank[out[$1].role] ?? 1))}
                        if best==nil || cost<best!.2{best=(hand,p,cost,victims)}
                    }
                }
                if let fit=best{
                    for v in fit.3{out[v].d=max(0.001,min(out[v].d,n.t-out[v].t));active.removeAll{$0==v}}
                    var item=n;item.n=fit.1;item.h=fit.0;item.role=r;item.v=bounded(n.v*(level=="advanced" || r=="melody" ? 1:r=="bass" ? 0.86:0.80),0.02,1)
                    out.append(item);active.append(out.count-1);center[fit.0]=fit.1;kept.insert(n.sourceId)
                }
            }
        }
        return out.filter{$0.d>0.001}.sorted{$0.t==$1.t ? $0.n<$1.n:$0.t<$1.t}
    }
    static func details(_ notes:[NativePianoNote],level:String)->String{
        let d=descriptions[level] ?? ""
        if level=="original"{return "\(notes.count) source notes · "+d}
        let melody=notes.filter{$0.role=="melody"}.count,bass=notes.filter{$0.role=="bass"}.count,inner=notes.filter{$0.role=="inner"}.count
        return d+" · \(melody) melody / \(bass) bass"+(inner>0 ? " / \(inner) chord tones":"")
    }
}
