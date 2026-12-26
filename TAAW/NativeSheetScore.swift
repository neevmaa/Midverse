import Foundation

// A written score is stored in ticks first; only source-recognized pitches
// enter the lesson. Do not use the audio transcription/arrangement heuristics
// to guess missing notes or change written rhythms.
enum SheetReadError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return "Sheet could not be read." }
}
struct SheetTickNote {
    var pitch: Int
    var start: Int
    var end: Int
    var hand: String
    var velocity: Double = 0.65
}
struct SheetTickPedal {
    var tick: Int
    var number: Int = 64
    var value: Double
}
struct SheetTicks {
    static let ppq = 480
    var notes: [SheetTickNote] = []
    var tempos: [NativeTempo] = []
    var meters: [NativeMeter] = []
    var pedals: [SheetTickPedal] = []
    var barStarts: [Int] = [0]
    var length: Int = 0
    var warnings: [String] = []
    var writtenMeter: NativeMeter? { meters.last }
    mutating func append(_ page: SheetTicks) {
        let offset = length
        notes += page.notes.map { var n = $0; n.start += offset; n.end += offset; return n }
        tempos += page.tempos.map { NativeTempo(tick: offset + $0.tick, bpm: $0.bpm) }
        for m in page.meters {
            if let last = meters.last, last.numerator == m.numerator && last.denominator == m.denominator { continue }
            meters.append(NativeMeter(tick: offset+m.tick, numerator:m.numerator, denominator:m.denominator))
        }
        pedals += page.pedals.map { var p = $0; p.tick += offset; return p }
        barStarts += page.barStarts.map { $0 + offset }.filter { $0 > (barStarts.last ?? 0) }
        warnings += page.warnings
        length += page.length
    }
    func lesson(name: String) throws -> NativeLesson {
        guard !notes.isEmpty, length > 0, notes.count <= 100_000 else { throw SheetReadError.message("No reliable playable piano notes were recognized.") }
        var tempoByTick = [Int:Double](); tempoByTick[0] = 120
        for t in tempos where t.bpm.isFinite && t.bpm >= 20 && t.bpm <= 300 { tempoByTick[t.tick] = t.bpm }
        let sortedTempos = tempoByTick.keys.sorted().map { NativeTempo(tick:$0,bpm:tempoByTick[$0]!) }
        var meterByTick = [0:NativeMeter(tick:0,numerator:4,denominator:4)]
        for m in meters { meterByTick[m.tick]=m }
        let sortedMeters = meterByTick.keys.sorted().compactMap { meterByTick[$0] }
        var lesson = NativeLesson(notes:[],pedals:[],duration:0,ppq:Self.ppq,tempos:sortedTempos,meters:sortedMeters,name:name)
        let sorted = notes.sorted { $0.start == $1.start ? $0.pitch < $1.pitch : $0.start < $1.start }
        lesson.notes = sorted.enumerated().map { i,n in
            let t=lesson.seconds(n.start), d=max(0.015,lesson.seconds(n.end)-t)
            return NativePianoNote(n:n.pitch,t:t,d:d,h:n.hand,v:n.velocity,role:"written",sourceId:i)
        }
        lesson.pedals = pedals.sorted{ $0.tick < $1.tick }.map { NativePedal(number:$0.number,time:lesson.seconds($0.tick),value:$0.value) }
        lesson.duration = max(lesson.seconds(length), lesson.notes.map(\.end).max() ?? 0)
        return lesson
    }
}

enum NativeKernScore {
    private struct Voice {
        var next = 0
        var hand: String
        var ties: [Int:Int] = [:]
    }
    private static let ryth = try! NSRegularExpression(pattern: #"^(\d+)(\.*)"#)
    private static let pitched = try! NSRegularExpression(pattern: #"([A-Ga-g])\1*(?:[#\-n]*)"#)
    private static let tone = ["C":0,"D":2,"E":4,"F":5,"G":7,"A":9,"B":11]

    static func parse(_ raw: String, recovery:Bool=false) throws -> SheetTicks {
        // SMT uses space-delimited symbols, <s> for a chord separator,
        // <t> for parallel spines, <b> for successive time rows.
        let kern = raw.components(separatedBy:.whitespacesAndNewlines)
            .filter{ !$0.isEmpty && !["<bos>","<eos>","<pad>"].contains($0) }
            .map{ $0 == "<t>" ? "\t" : ($0 == "<b>" ? "\n" : ($0 == "<s>" ? " " : $0)) }.joined()
        guard (kern.contains("*clef") || recovery), kern.contains("\n"), raw.count < 160_000 else {
            throw SheetReadError.message("The scan did not contain readable standard staff notation.")
        }
        return try parseKern(kern,recovery:recovery)
    }
    static func parseKern(_ kern: String, recovery:Bool=false) throws -> SheetTicks {
        var result=SheetTicks(), voices=[Voice](), cursor=0, lastBar=0, repeatStart=0
        var repeated=Set<Int>(), terminated=false, currentMeter=(4,4), seenData=false
        var rejectedRows=0, dataRows=0
        func fail(_ s:String) -> SheetReadError { .message("Sheet rhythm is ambiguous: "+s+". Try a clearer, straight-on image.") }
        for line in kern.split(whereSeparator: \.isNewline) {
            var fields=line.split(separator:"\t",omittingEmptySubsequences:false).map{String($0).trimmingCharacters(in:.whitespaces)}
            guard !fields.isEmpty, !line.hasPrefix("!") else{continue}
            if fields.allSatisfy({$0.hasPrefix("**")}){continue}
            if recovery{fields=fields.map{$0.isEmpty ? ".":$0}}
            if voices.isEmpty {
                guard fields.count <= 4, !terminated else { throw fail("unexpected voice count") }
                voices=fields.indices.map{Voice(hand:fields.count>1 && $0==0 ? "L":"R")}
            }
            if fields.count != voices.count {
                guard recovery else {throw fail("inconsistent staff/voice structure")}
                // A missing/null column is ambiguous: do not assign its
                // pitch to the wrong hand. Normalize only an unambiguous
                // merge of adjacent same-hand voices; otherwise skip row.
                while voices.count>fields.count,
                      let i=voices.indices.dropLast().first(where:{voices[$0].hand==voices[$0+1].hand}) {
                    let other=voices.remove(at:i+1)
                    voices[i].next=max(voices[i].next,other.next)
                    for (pitch,index) in other.ties {voices[i].ties[pitch]=index}
                    result.warnings.append("An omitted voice merge was recovered.")
                }
                guard fields.count==voices.count else{
                    rejectedRows+=1
                    result.warnings.append("An ambiguous notation row could not be assigned to a staff.")
                    continue
                }
            }
            if fields.allSatisfy({$0.hasPrefix("*")}) {
                if fields.allSatisfy({$0=="*-"}) { terminated=true; break }
                for i in fields.indices {
                    let f=fields[i]
                    if !seenData {
                        if f.hasPrefix("*clefF") { voices[i].hand="L" }
                        if f.hasPrefix("*clefG") { voices[i].hand="R" }
                    }
                    if f.hasPrefix("*M") && !f.hasPrefix("*MM") {
                        let parts=f.dropFirst(2).split(separator:"/")
                        if parts.count==2,let a=Int(parts[0]),let b=Int(parts[1]),(1...32).contains(a),[1,2,4,8,16,32,64].contains(b) {
                            if result.meters.last?.numerator != a || result.meters.last?.denominator != b{
                                result.meters.append(NativeMeter(tick:cursor,numerator:a,denominator:b)); currentMeter=(a,b)
                            }
                        }
                    } else if f.hasPrefix("*MM"),let bpm=Double(f.dropFirst(3)),(20...300).contains(bpm) {
                        if result.tempos.last?.tick != cursor {result.tempos.append(NativeTempo(tick:cursor,bpm:bpm))}
                    }
                }
                if fields.contains("*^") || fields.contains("*v") || fields.contains("*-") {
                    var rebuilt=[Voice](), i=0
                    while i<fields.count {
                        switch fields[i] {
                        case "*^": rebuilt.append(voices[i]); rebuilt.append(voices[i])
                        case "*v":
                            var merged=voices[i]; var j=i+1
                            while j<fields.count && fields[j]=="*v" {if voices[j].hand != merged.hand {if !recovery{throw fail("cross-staff voice merge")};result.warnings.append("A cross-staff voice merge needs review.")}; merged.next=max(merged.next,voices[j].next); for (p,n) in voices[j].ties{merged.ties[p]=n}; j+=1}
                            if j<=i+1 && !recovery{throw fail("unpaired voice merge")};rebuilt.append(merged);i=j-1
                        case "*-":break
                        default: rebuilt.append(voices[i])
                        }
                        i+=1
                    }
                    guard !rebuilt.isEmpty,rebuilt.count<=8 else{throw fail("too many voices")}
                    voices=rebuilt
                }
                continue
            }
            if fields.allSatisfy({$0.hasPrefix("=")}) {
                let boundary=voices.map(\.next).max() ?? cursor
                if boundary > cursor {cursor=boundary}
                if cursor>lastBar {
                    let span=cursor-lastBar, expected=currentMeter.0*SheetTicks.ppq*4/currentMeter.1
                    if lastBar>0 && abs(span-expected)>2 && !fields.contains(where:{$0.hasPrefix("==")}) {result.warnings.append("A measure has unexpected duration.")}
                    if result.barStarts.last != cursor{result.barStarts.append(cursor)}
                    lastBar=cursor
                }
                let f=fields[0]
                if f.contains(":|"), cursor>repeatStart, !repeated.contains(cursor) {
                    // Replay a written repeat once, with the same source notes.
                    // Never invent notes for endings; ambiguous repeats are flagged.
                    let span=cursor-repeatStart
                    guard span>0,span<=SheetTicks.ppq*4*256 else{throw fail("repeat exceeds limit")}
                    let original=result.notes.filter{$0.start>=repeatStart && $0.start<cursor}
                    if original.count>0 {
                        let originalBars=result.barStarts.filter{$0>repeatStart && $0<=cursor}
                        result.notes += original.map{var n=$0;n.start+=span;n.end+=span;return n}
                        result.barStarts += originalBars.map{$0+span}
                        let meters=result.meters.filter{$0.tick>=repeatStart && $0.tick<cursor}
                        result.meters += meters.map{NativeMeter(tick:$0.tick+span,numerator:$0.numerator,denominator:$0.denominator)}
                        let tempos=result.tempos.filter{$0.tick>=repeatStart && $0.tick<cursor}
                        result.tempos += tempos.map{NativeTempo(tick:$0.tick+span,bpm:$0.bpm)}
                        repeated.insert(cursor);cursor+=span;lastBar=cursor
                        for i in voices.indices {voices[i].next+=span;voices[i].ties.removeAll()}
                    }
                }
                if f.contains("|:") {repeatStart=cursor}
                continue
            }
            if fields.allSatisfy({$0=="."}) {continue}
            seenData=true;dataRows+=1
            // Advance only from the minimum time of spines with a written event.
            let eventFields=fields.indices.filter{fields[$0] != "."}
            guard !eventFields.isEmpty else{continue}
            let at=eventFields.map{voices[$0].next}.min() ?? cursor
            cursor=max(cursor,at)
            for i in eventFields {
                let field=fields[i]
                if field.hasPrefix("*") || field.isEmpty {
                    if !recovery{throw fail("invalid event")}
                    rejectedRows+=1;continue
                }
                if abs(voices[i].next-cursor)>2 {
                    if !recovery{throw fail("voices do not align")}
                    // Keep the printed rhythmic duration and each voice's
                    // own earliest available start; do not compress a held note.
                    result.warnings.append("Independent voice timing needs review.")
                }
                let onset=recovery ? max(cursor,voices[i].next):cursor
                let chord=field.split(separator:" ").map(String.init)
                guard let first=chord.first,let dur=duration(first) else{
                    if !recovery{throw fail("a note or rest has no written duration")}
                    rejectedRows+=1;result.warnings.append("A note or rest without a readable duration was omitted.");continue
                }
                let grace=first.contains("q")
                let end=onset+(grace ? 30:dur)
                for token in chord {
                    if token.contains("r") {continue}
                    guard let pitch=pitch(token), (21...108).contains(pitch) else{
                        if !recovery{throw fail("an unreadable or out-of-range pitch")}
                        result.warnings.append("An unreadable or out-of-range pitch was omitted.");continue
                    }
                    let continues=token.contains("_") || token.contains("]")
                    if continues,let idx=voices[i].ties[pitch],result.notes.indices.contains(idx),abs(result.notes[idx].end-onset)<=2 {
                        result.notes[idx].end=end
                        if token.contains("]"){voices[i].ties.removeValue(forKey:pitch)}
                    } else {
                        if continues {result.warnings.append("A tie could not be joined.")}
                        let note=SheetTickNote(pitch:pitch,start:onset,end:end,hand:voices[i].hand)
                        result.notes.append(note)
                        if token.contains("[") {voices[i].ties[pitch]=result.notes.count-1}
                    }
                }
                if !grace{voices[i].next=onset+dur}
            }
            guard result.notes.count<=100_000, cursor<SheetTicks.ppq*60*60 else{throw fail("score exceeds limit")}
            // Time is independent for each voice; a null token holds its
            // previous note. A new row may start before another voice ends.
            if let next=voices.map(\.next).min(){cursor=max(cursor,next)}
        }
        if !terminated {
            guard recovery,!result.notes.isEmpty else{throw fail("recognition ended before the score ended")}
            result.warnings.append("The final score delimiter was not recognized; check the end of this staff.")
        }
        guard !result.notes.isEmpty else{throw fail("no readable pitched notes")}
        if recovery {
            guard result.notes.count>=2, rejectedRows<=max(2,dataRows/3) else{throw fail("too many unreadable notation rows")}
            if !kern.contains("*clef"){result.warnings.append("The clef header was not readable; verify hand assignments.")}
        }
        result.length=max(cursor,voices.map(\.next).max() ?? 0,result.notes.map(\.end).max() ?? 0)
        if result.barStarts.last != result.length{result.barStarts.append(result.length)}
        return result
    }
    private static func duration(_ s:String)->Int?{
        if s.contains("q"){return 30}
        let r=NSRange(s.startIndex...,in:s)
        guard let m=ryth.firstMatch(in:s,range:r),let a=Range(m.range(at:1),in:s),let n=Int(s[a]),n>=0,n<=192 else{return nil}
        let dots=Range(m.range(at:2),in:s).map{s[$0].count} ?? 0
        let multiplier=(0...min(dots,3)).reduce(0.0){$0+pow(0.5,Double($1))}
        if n==0 {
            // Humdrum reciprocal 0 is a breve; 00 a longa.
            let zeros=s[a].count
            guard zeros<=3 else{return nil}
            return Int(Double(4*SheetTicks.ppq)*pow(2,Double(zeros))*multiplier)
        }
        return max(1,Int((Double(4*SheetTicks.ppq)/Double(n)*multiplier).rounded()))
    }
    private static func pitch(_ s:String)->Int?{
        let range=NSRange(s.startIndex...,in:s)
        guard let m=pitched.firstMatch(in:s,range:range),let r=Range(m.range,in:s),let c=s[r].first,let base=tone[String(c).uppercased()] else{return nil}
        let tok=s[r], count=tok.filter{$0==c}.count
        let octave=c.isLowercase ? 3+count : 4-count
        let alt=tok.filter{$0=="#"}.count-tok.filter{$0=="-"}.count
        return (octave+1)*12+base+alt
    }
}

// Polyphonic-TrOMR recognizes one physical staff into an explicit symbolic
// event stream. Parallel notation is separated by |, successive events by +.
// Unlike audio-derived hand inference, staff geometry assigns the actual hand.
enum NativeTrOMRScore {
    private static let pitchRegex=try! NSRegularExpression(pattern:#"^note-([A-G])([0-9])([#bN]*)_([a-z_0-9.]+)$"#)
    private static let tones=["C":0,"D":2,"E":4,"F":5,"G":7,"A":9,"B":11]
    private static let sharpKeys=["CM":0,"GM":1,"DM":2,"AM":3,"EM":4,"BM":5,"F#M":6,"C#M":7]
    private static let flatKeys=["FM":1,"BbM":2,"EbM":3,"AbM":4,"DbM":5,"GbM":6,"CbM":7]
    private static let beats=["breve":8.0,"long":16.0,"whole":4.0,"half":2.0,"quarter":1.0,"eighth":0.5,"sixteenth":0.25,"thirty_second":0.125,"sixty_fourth":0.0625,"hundred_twenty_eighth":0.03125,"256th":0.015625,"512th":0.0078125]
    private static func duration(_ name:String)->Int? {
        let base=String(name.prefix(while:{$0 != "."}))
        guard let b=beats[base] else{return nil}
        let dots=min(3,name.filter{$0=="."}.count)
        return max(1,Int((b*Double(SheetTicks.ppq)*(0...dots).reduce(0.0){$0+pow(0.5,Double($1))}).rounded()))
    }
    static func parse(_ raw:String,hand:String,defaultMeter:(Int,Int)=(4,4))throws->SheetTicks {
        guard raw.count<80_000,raw.contains("clef-") else{throw SheetReadError.message("Staff model did not recognize a readable clef.")}
        var s=SheetTicks(), cursor=0,barStart=0,maxEnd=0,meter=defaultMeter
        var key=[String:Int](),accidentals=[String:Int](),bad=0,events=0
        var measureStartNote=0
        func closeBar(){
            // Do not treat an impossible extra whole note in a late chord
            // as another bar. A staff model does not encode ties; omit only
            // notes that cross the visible bar by more than a tick.
            let expected=barStart+meter.0*SheetTicks.ppq*4/max(1,meter.1)
            if cursor<=expected+2 && maxEnd>expected+2 {
                let existing=Array(s.notes[measureStartNote...])
                let filtered=existing.filter{$0.end<=expected+2}
                if filtered.count<existing.count {
                    s.notes.replaceSubrange(measureStartNote...,with:filtered)
                    s.warnings.append("A duration crossing a visible barline was uncertain and omitted.")
                    maxEnd=max(cursor,filtered.map(\.end).max() ?? cursor)
                }
            }
            let end=max(cursor,maxEnd)
            if end>barStart{
                s.barStarts.append(end);barStart=end;cursor=end;maxEnd=end
                measureStartNote=s.notes.count
            }
            accidentals.removeAll()
        }
        for row in raw.split(separator:"+"){
            let item=String(row).trimmingCharacters(in:.whitespacesAndNewlines)
            if item.hasPrefix("clef-"){continue}
            if item.hasPrefix("keySignature-") {
                let k=String(item.dropFirst("keySignature-".count));key.removeAll()
                if let n=sharpKeys[k]{for c in "FCGDAEB".prefix(n){key[String(c)]=1}}
                else if let n=flatKeys[k]{for c in "BEADGCF".prefix(n){key[String(c)] = -1}}
                else{s.warnings.append("Key signature was not fully recognized.")}
                continue
            }
            if item.hasPrefix("timeSignature-"){
                let m=String(item.dropFirst("timeSignature-".count))
                let parts=m.split(separator:"/")
                if parts.count==2,let a=Int(parts[0]),let b=Int(parts[1]),(1...32).contains(a),[1,2,4,8,16,32,64].contains(b){meter=(a,b);s.meters.append(NativeMeter(tick:cursor,numerator:a,denominator:b))}
                else if m=="C" || m=="C|" {meter=m=="C" ? (4,4):(2,2);s.meters.append(NativeMeter(tick:cursor,numerator:meter.0,denominator:meter.1))}
                continue
            }
            if item=="barline"{closeBar();continue}
            if item.hasPrefix("multirest-"),let bars=Int(item.dropFirst("multirest-".count)),(1...64).contains(bars){
                for _ in 0..<bars {cursor+=meter.0*SheetTicks.ppq*4/max(1,meter.1);closeBar()}
                continue
            }
            var lengths=[Int]()
            for member in item.split(separator:"|"){
                let token=String(member)
                if token.hasPrefix("rest-"),let d=duration(String(token.dropFirst(5))){lengths.append(d);continue}
                guard let match=pitchRegex.firstMatch(in:token,range:NSRange(token.startIndex...,in:token)),
                      let name=Range(match.range(at:1),in:token),let oct=Range(match.range(at:2),in:token),
                      let sign=Range(match.range(at:3),in:token),let dur=Range(match.range(at:4),in:token),
                      let octave=Int(token[oct]),let base=tones[String(token[name])],let d=duration(String(token[dur]))
                else{bad+=1;continue}
                let letter=String(token[name]),acc=String(token[sign]),writtenPitch=letter+String(octave)
                let alter:Int
                if !acc.isEmpty {alter=acc=="N" ? 0:acc.filter{$0=="#"}.count-acc.filter{$0=="b"}.count;accidentals[writtenPitch]=alter}
                else{alter=accidentals[writtenPitch] ?? key[letter] ?? 0}
                let pitch=(octave+1)*12+base+alter
                guard (21...108).contains(pitch) else{bad+=1;continue}
                lengths.append(d)
                s.notes.append(SheetTickNote(pitch:pitch,start:cursor,end:cursor+d,hand:hand))
                maxEnd=max(maxEnd,cursor+d)
            }
            if let advance=lengths.min(){cursor+=advance;events+=1}
            if cursor>SheetTicks.ppq*60*60 || s.notes.count>20_000{throw SheetReadError.message("Staff exceeds recognition limits.")}
        }
        closeBar();s.length=max(cursor,maxEnd)
        guard s.length>0,events>0,bad<=max(2,events/4) else{throw SheetReadError.message("Staff rhythm could not be read reliably.")}
        if bad>0{s.warnings.append("Some unreadable staff tokens were omitted.")}
        return s
    }
    static func merge(_ right:SheetTicks,_ left:SheetTicks,expectedBars:Int=0)throws->SheetTicks{
        let rb=right.barStarts,lb=left.barStarts
        guard rb.count==lb.count,rb.count>=2 else{throw SheetReadError.message("Upper and lower staff measure counts disagree.")}
        if expectedBars>0,abs(rb.count-1-expectedBars)>1{throw SheetReadError.message("Recognized measures do not match visible barlines.")}
        var result=SheetTicks();var offset=0
        for i in 0..<(rb.count-1){
            let rlen=rb[i+1]-rb[i],llen=lb[i+1]-lb[i]
            let length=max(rlen,llen)
            guard length>0 else{continue}
            if abs(rlen-llen)>2{result.warnings.append("Upper and lower written measure durations differ; check the rhythm.")}
            result.notes += right.notes.filter{$0.start>=rb[i] && $0.start<rb[i+1]}.map{var n=$0;n.start+=offset-rb[i];n.end+=offset-rb[i];return n}
            result.notes += left.notes.filter{$0.start>=lb[i] && $0.start<lb[i+1]}.map{var n=$0;n.start+=offset-lb[i];n.end+=offset-lb[i];return n}
            let source=right.meters.isEmpty ? left.meters:right.meters
            let start=right.meters.isEmpty ? lb[i]:rb[i]
            if let m=source.last(where:{$0.tick<=start}),result.meters.last?.numerator != m.numerator || result.meters.last?.denominator != m.denominator{
                result.meters.append(NativeMeter(tick:offset,numerator:m.numerator,denominator:m.denominator))
            }
            offset+=length;result.barStarts.append(offset)
        }
        result.length=offset;result.warnings+=right.warnings+left.warnings
        guard !result.notes.isEmpty else{throw SheetReadError.message("No playable staff notes recognized.")}
        return result
    }
}
