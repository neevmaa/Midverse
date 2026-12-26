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


// Vector SMuFL engravings contain actual noteheads, clefs, rests, flags,
// and drawn stems/beams. This conservative reader uses their coordinates
// and checks every measure against the written meter before producing MIDI.
// Unsupported layouts fall back to optical recognition, never guessed notes.
enum NativeVectorScore {
    struct P: Equatable { var x: Double; var y: Double }
    struct Line { var a:P; var b:P }
    struct Box { var x0:Double; var y0:Double; var x1:Double; var y1:Double }
    struct Glyph { var code:Int; var p:P }
    struct Drawing {
        var glyphs=[Glyph](); var lines=[Line](); var fills=[Box]()
        var ties=[Line]()
    }
    private struct Matrix {
        var a=1.0,b=0.0,c=0.0,d=1.0,e=0.0,f=0.0
        init(){}
        init(_ n:[Double]) {a=n[0];b=n[1];c=n[2];d=n[3];e=n[4];f=n[5]}
        func at(_ p:P)->P {P(x:a*p.x+c*p.y+e,y:b*p.x+d*p.y+f)}
        func then(_ other:Matrix)->Matrix {
            Matrix([a*other.a+c*other.b,b*other.a+d*other.b,a*other.c+c*other.d,b*other.c+d*other.d,
                    a*other.e+c*other.f+e,b*other.e+d*other.f+f])
        }
    }
    private static func fail(_ s:String)->SheetReadError { .message("Vector notation: "+s) }
    // Embedded ToUnicode CMaps support both individual mappings and compact
    // scalar/array ranges. Only musical symbols in the SMuFL PUA are used.
    static func cmap(_ text:String)->[Int:Int] {
        let token = try! NSRegularExpression(pattern:"<[0-9A-Fa-f]+>|\\[|\\]|beginbfchar|endbfchar|beginbfrange|endbfrange")
        let tokens=token.matches(in:text,range:NSRange(text.startIndex...,in:text)).compactMap{m->String? in Range(m.range,in:text).map{String(text[$0])}}
        func hex(_ s:String)->Int? { guard s.first=="<",s.last==">" else{return nil};return Int(s.dropFirst().dropLast(),radix:16) }
        var map=[Int:Int](),i=0
        while i<tokens.count {
            let type=tokens[i];i+=1
            if type=="beginbfchar"{
                while i+1<tokens.count,tokens[i] != "endbfchar" {
                    if let a=hex(tokens[i]),let b=hex(tokens[i+1]),(0xE000...0xF8FF).contains(b){map[a]=b}
                    i+=2
                }
            }else if type=="beginbfrange"{
                while i+2<tokens.count,tokens[i] != "endbfrange"{
                    guard let lo=hex(tokens[i]),let hi=hex(tokens[i+1]),hi>=lo,hi-lo<=4096 else{break}
                    i+=2
                    if tokens[i]=="["{
                        i+=1;var code=lo
                        while i<tokens.count,tokens[i] != "]"{
                            if let v=hex(tokens[i]),(0xE000...0xF8FF).contains(v),code<=hi{map[code]=v}
                            code+=1;i+=1
                        }
                        if i<tokens.count{i+=1}
                    }else{
                        if let v=hex(tokens[i]){for code in lo...hi where (0xE000...0xF8FF).contains(v+code-lo){map[code]=v+code-lo}}
                        i+=1
                    }
                }
            }
        }
        return map
    }
    // Parse the explicit positioning operations of vector score PDFs.
    // Page user space is converted to top-left coordinates; nested graphic
    // transforms are tracked. Reject multiglyph musical strings when the
    // PDF does not explicitly position each glyph (font advances unknown).
    static func drawing(content:String,fonts:[String:[Int:Int]],pageLeft:Double,pageTop:Double)throws->Drawing{
        guard content.utf8.count<8_000_000 else{throw fail("page content too large")}
        let re=try! NSRegularExpression(pattern:#"<[0-9A-Fa-f\s]+>|/[A-Za-z0-9_.+#-]+|\[[^\]]*\]|\((?:\\.|[^\\)])*\)|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?|[A-Za-z][A-Za-z*']*"#)
        var g=Matrix(),stack=[Matrix](),tm=Matrix(),font="",args=[String](),paths=[[P]](),curve=false,curveEnd:Line?
        var result=Drawing(),count=0
        func world(_ x:Double,_ y:Double)->P{
            let p=g.at(P(x:x,y:y));return P(x:p.x-pageLeft,y:pageTop-p.y)
        }
        func finish(stroke:Bool,fill:Bool){
            for path in paths where path.count>=2 {
                if stroke && !curve{
                    for i in 1..<path.count {result.lines.append(Line(a:path[i-1],b:path[i]))}
                }
                if fill && !curve && (4...5).contains(path.count){
                    let xs=path.map(\.x),ys=path.map(\.y)
                    if let a=xs.min(),let b=xs.max(),let c=ys.min(),let d=ys.max(),b>a,d>c{
                        result.fills.append(Box(x0:a,y0:c,x1:b,y1:d))
                    }
                }
            }
            if fill,curve,let line=curveEnd{ result.ties.append(line) }
            paths=[];curve=false;curveEnd=nil
        }
        for match in re.matches(in:content,range:NSRange(content.startIndex...,in:content)) {
            count+=1;if count>900_000{throw fail("too many drawing commands")}
            guard let range=Range(match.range,in:content) else{continue}
            let t=String(content[range])
            if t.hasPrefix("/") || t.hasPrefix("<") || t.hasPrefix("[") || t.hasPrefix("(") || Double(t) != nil {
                args.append(t);if args.count>128{args.removeAll()};continue
            }
            let n=args.compactMap(Double.init)
            switch t{
            case "q":stack.append(g);if stack.count>128{throw fail("graphics nesting too deep")}
            case "Q":if let last=stack.popLast(){g=last}
            case "cm":if n.count==6{g=g.then(Matrix(n))}
            case "BT":tm=Matrix()
            case "Tf":if let name=args.first,name.hasPrefix("/"){font=String(name.dropFirst())}
            case "Tm":if n.count==6{tm=Matrix(n)}
            case "Td","TD":if n.count==2{tm=tm.then(Matrix([1,0,0,1,n[0],n[1]]))}
            case "Tj":
                if let map=fonts[font],let code=args.last,code.hasPrefix("<"),code.hasSuffix(">"){
                    let payload=code.dropFirst().dropLast().filter{!$0.isWhitespace}
                    if payload.count != 4{throw fail("unpositioned multiple music symbols")}
                    if let id=Int(payload,radix:16),let symbol=map[id]{
                        let p=tm.at(P(x:0,y:0))
                        result.glyphs.append(Glyph(code:symbol,p:world(p.x,p.y)))
                    }
                }
            case "TJ":if fonts[font] != nil{throw fail("unpositioned music glyph array")}
            case "m":if n.count==2{paths.append([world(n[0],n[1])])}
            case "l":if n.count==2,!paths.isEmpty{paths[paths.count-1].append(world(n[0],n[1]))}
            case "h":if let first=paths.last?.first,!paths.isEmpty,paths.last?.last != first{paths[paths.count-1].append(first)}
            case "c","v","y":
                if n.count>=4,let first=paths.last?.first{
                    let p=world(n[n.count-2],n[n.count-1])
                    if !curve{curveEnd=Line(a:first,b:p)}
                    curve=true;paths[paths.count-1].append(p)
                }
            case "S","s":finish(stroke:true,fill:false)
            case "f","f*","F":finish(stroke:false,fill:true)
            case "B","B*","b","b*":finish(stroke:true,fill:true)
            case "n":finish(stroke:false,fill:false)
            default:break
            }
            args.removeAll(keepingCapacity:true)
        }
        guard result.glyphs.count<=12000,result.lines.count<=60000 else{throw fail("notation too dense")}
        return result
    }
    private struct Staff {var top:Double;var bottom:Double;var space:Double}
    private struct Head {var p:P;var pitch:Int;var staff:Int;var dur:Int;var stem:Int;var id:Int}
    private struct Event {var x:Double;var dur:Int;var heads:[Head];var rest:Bool}
    private struct Positioned {var head:Head;var index:Int;var start:Int;var end:Int}
    private static let names=[0,2,4,5,7,9,11]
    private static let restDuration=[0xE4E3:1920,0xE4E4:960,0xE4E5:480,0xE4E6:240,0xE4E7:120,0xE4E8:60,0xE4E9:30]
    private static let flagBeams=[0xE240:1,0xE241:1,0xE242:2,0xE243:2,0xE244:3,0xE245:3,0xE246:4,0xE247:4]
    private static let accidental=[0xE260:-1,0xE261:0,0xE262:1,0xE263:2,0xE264:-2]
    private static func notehead(_ c:Int)->Bool{(0xE0A2...0xE0A4).contains(c)}
    static func parse(_ drawing:Drawing,pageWidth:Double,previousMeter:(Int,Int)?=nil,cancel:()->Bool={false})throws->SheetTicks{
        let glyphs=drawing.glyphs,lines=drawing.lines
        let noteGlyphs=glyphs.filter{notehead($0.code)}
        func bounded(_ p:P)->Bool{p.x.isFinite && p.y.isFinite && abs(p.x)<1_000_000 && abs(p.y)<1_000_000}
        guard !noteGlyphs.isEmpty,(100...20_000).contains(pageWidth),glyphs.allSatisfy({bounded($0.p)}),lines.allSatisfy({bounded($0.a) && bounded($0.b)}) else{throw fail("no valid positioned noteheads")}
        // A repeat/endings, ottava or unresolved key signature needs a more
        // complete semantic reader. Decline rather than invent repeats/pitches.
        guard !glyphs.contains(where:{(0xE040...0xE04D).contains($0.code) || (0xE510...0xE51F).contains($0.code)}) else{throw fail("unsupported navigation or octave notation")}
        var rows=[Int:Double]()
        for line in lines where abs(line.a.y-line.b.y)<0.14 && abs(line.a.x-line.b.x)>20{
            rows[Int((line.a.y*10).rounded()),default:0]+=abs(line.a.x-line.b.x)
        }
        let ys=rows.filter{$0.value>pageWidth*0.44}.map{Double($0.key)/10}.sorted()
        var staves=[Staff](),i=0
        while i+4<ys.count{
            let gap=(ys[i+4]-ys[i])/4
            if gap>=2,gap<24,(0..<4).allSatisfy({abs(ys[i+$0+1]-ys[i+$0]-gap)<max(0.32,gap*0.07)}){
                staves.append(Staff(top:ys[i],bottom:ys[i+4],space:gap));i+=5
            }else{i+=1}
        }
        guard staves.count>=2,staves.count.isMultiple(of:2),staves.count<=40 else{throw fail("no clear piano grand staves")}
        func staff(_ y:Double)->Int{
            staves.indices.min(by:{abs(y-(staves[$0].top+staves[$0].bottom)/2)<abs(y-(staves[$1].top+staves[$1].bottom)/2)}) ?? 0
        }
        var meter=previousMeter
        let digits=glyphs.filter{(0xE080...0xE089).contains($0.code)}
        let first=staves[0],mid=(first.top+first.bottom)/2
        let firstDigits=digits.filter{staff($0.p.y)==0}
        if !firstDigits.isEmpty {
            let upper=firstDigits.filter{$0.p.y<mid}.sorted{$0.p.x<$1.p.x}
            let lower=firstDigits.filter{$0.p.y>mid}.sorted{$0.p.x<$1.p.x}
            func number(_ g:[Glyph])->Int?{Int(g.map{String($0.code-0xE080)}.joined())}
            guard let u=number(upper),let l=number(lower),(1...12).contains(u),[2,4,8,16].contains(l) else{throw fail("ambiguous written time signature")}
            meter=(u,l)
        }else if glyphs.contains(where:{$0.code==0xE08A && staff($0.p.y)==0}){meter=(4,4)}
        else if glyphs.contains(where:{$0.code==0xE08B && staff($0.p.y)==0}){meter=(2,2)}
        guard let meter else{throw fail("no written time signature")}
        // Do not silently ignore meter changes after the initial grand staff.
        if digits.contains(where:{staff($0.p.y)>1}) {throw fail("additional time signatures require optical verification")}
        let nominal=SheetTicks.ppq*4*meter.0/meter.1
        var score=SheetTicks(meters:[NativeMeter(tick:0,numerator:meter.0,denominator:meter.1)])
        let clefs=glyphs.filter{$0.code==0xE050 || $0.code==0xE062}
        let vertical=lines.filter{abs($0.a.x-$0.b.x)<0.2}.map{(x:$0.a.x,y0:min($0.a.y,$0.b.y),y1:max($0.a.y,$0.b.y))}
        let stems=vertical.filter{$0.y1-$0.y0>=staves.map(\.space).min()!*1.55 && $0.y1-$0.y0<=staves.map(\.space).max()!*8.2}
        let signs=glyphs.filter{accidental[$0.code] != nil}
        var matchedSigns=Set<Int>(),headCount=0,positioned=[Positioned]()
        var keyByHand=[Int:[Int:Int]]()
        for sys in stride(from:0,to:staves.count,by:2){
            if cancel(){throw CancellationError()}
            let a=staves[sys],b=staves[sys+1],space=a.space
            guard abs(a.space-b.space)<space*0.20,b.top>a.bottom,b.top-a.bottom<space*24 else{throw fail("unsupported staff separation")}
            let barLines=vertical.filter{$0.y0<a.top+space*0.13 && $0.y1>b.top-space*0.13}.map(\.x).sorted()
            var bars=[Double]()
            for x in barLines{if let last=bars.last,x-last<space{continue};bars.append(x)}
            guard bars.count>=2,bars.count<=80 else{throw fail("unclear measure boundaries")}
            for bar in 0..<(bars.count-1){
                if cancel(){throw CancellationError()}
                let left=bars[bar],right=bars[bar+1]
                var hands=[[Event](),[Event]()],lengths=[Int](),onsets=[(Double,Int,Int)]()
                var durations=[(Head,Int,Int)]()
                for (hi,si) in [sys,sys+1].enumerated(){
                    let st=staves[si],g=st.space
                    let selected=noteGlyphs.enumerated().filter{staff($0.element.p.y)==si && $0.element.p.x>left && $0.element.p.x<right}.sorted{$0.element.p.x<$1.element.p.x}
                    let localRests=glyphs.filter{restDuration[$0.code] != nil && staff($0.p.y)==si && $0.p.x>left && $0.p.x<right}
                    // Explicit key signatures are before the first rhythmic
                    // event and precede a written meter. Confirm standard
                    // letter order, otherwise defer to the optical reader.
                    let localClefs=clefs.filter{staff($0.p.y)==si}
                    var key=keyByHand[hi] ?? [:],inBar=[Int:Int]()
                    if bar==0,let initialClef=localClefs.min(by:{$0.p.x<$1.p.x}){
                        let rhythmX=(selected.map{$0.element.p.x}+localRests.map{$0.p.x}).min() ?? right
                        let timeX=digits.filter{staff($0.p.y)==si}.map(\.p.x).min()
                        let sigLimit=min(rhythmX-g*1.8,timeX ?? rhythmX-g*1.8)
                        let candidate=signs.enumerated().filter{staff($0.element.p.y)==si && $0.element.p.x>initialClef.p.x+g && $0.element.p.x<sigLimit}.sorted{$0.element.p.x<$1.element.p.x}
                        if !candidate.isEmpty{
                            let vals=candidate.compactMap{accidental[$0.element.code]}
                            guard vals.count<=7,Set(vals).count==1,let val=vals.first,abs(val)==1 else{throw fail("ambiguous key signature")}
                            let order=val==1 ? [3,0,4,1,5,2,6]:[6,2,5,1,4,0,3]
                            var found=[Int]();for c in candidate{
                                let step=Int(((st.bottom-c.element.p.y)/(g/2)).rounded())
                                let bottom=initialClef.code==0xE050 ? 30:18
                                let degree=((bottom+step)%7+7)%7;found.append(degree)
                            }
                            guard found==Array(order.prefix(found.count)) else{throw fail("unconfirmed key signature")}
                            key=Dictionary(uniqueKeysWithValues:found.map{($0,val)})
                            keyByHand[hi]=key
                            for c in candidate{matchedSigns.insert(c.offset)}
                        }
                    }
                    var groups=[Int:[Head]]()
                    for (idx,ng) in selected{
                        let p=ng.p
                        guard let clef=localClefs.filter({$0.p.x<p.x}).max(by:{$0.p.x<$1.p.x}) else{throw fail("note before clef")}
                        let sf=(st.bottom-p.y)/(g/2),step=Int(sf.rounded())
                        guard abs(sf-Double(step))<0.22 else{throw fail("notehead not on a staff step")}
                        let degree=(clef.code==0xE050 ? 30:18)+step
                        guard (0...62).contains(degree) else{throw fail("pitch outside a piano staff")}
                        let near=signs.enumerated().filter{!matchedSigns.contains($0.offset) && staff($0.element.p.y)==si && $0.element.p.x>left && p.x>$0.element.p.x && p.x-$0.element.p.x<g*3 && abs($0.element.p.y-p.y)<g*0.30}.min(by:{abs($0.element.p.x-p.x)<abs($1.element.p.x-p.x)})
                        if let near,let acc=accidental[near.element.code]{inBar[degree]=acc;matchedSigns.insert(near.offset)}
                        let pitch=(degree/7+1)*12+names[degree%7]+(inBar[degree] ?? key[degree%7] ?? 0)
                        guard (21...108).contains(pitch) else{throw fail("pitch outside the keyboard")}
                        var dur=ng.code==0xE0A2 ? 1920:ng.code==0xE0A3 ? 960:480,stemID = -idx-1
                        if ng.code != 0xE0A2 {
                            let candidates=stems.enumerated().filter{_,s in
                                min(abs(s.x-p.x),abs(s.x-(p.x+g*1.2)))<g*0.27 && s.y0-g*0.4<=p.y && p.y<=s.y1+g*0.4
                            }
                            func distance(_ x:Int)->Double{
                                let s=stems[x]
                                return min(abs(s.x-p.x),abs(s.x-(p.x+g*1.2)))+max(0,s.y0-p.y,p.y-s.y1)*0.2
                            }
                            guard let best=candidates.min(by:{distance($0.offset)<distance($1.offset)}) else{throw fail("notehead without a detected stem")}
                            stemID=best.offset
                            let stem=best.element,up=abs(stem.x-(p.x+g*1.2))<abs(stem.x-p.x),tip=up ? stem.y0:stem.y1
                            if ng.code==0xE0A4 {
                                let beams=drawing.fills.filter{$0.x1-$0.x0>=g*1.05 && $0.x1-$0.x0<pageWidth*0.5 && $0.y1-$0.y0<g*3 && $0.y1-$0.y0>g*0.25 && $0.x0-g*0.15<=stem.x && stem.x<=$0.x1+g*0.15 && $0.y0-g*1.65<=tip && tip<=$0.y1+g*1.65}.count
                                let flag=glyphs.compactMap{f->Int? in
                                    guard let count=flagBeams[f.code],abs(f.p.x-stem.x)<g*0.45,abs(f.p.y-tip)<g*0.8 else{return nil}
                                    return count
                                }.max() ?? 0
                                let n=max(beams,flag);guard n<=4 else{throw fail("uncertain beam count")}
                                dur=480/(1<<n)
                            }
                        }
                        let dots=glyphs.filter{$0.code==0xE1E7 && staff($0.p.y)==si && $0.p.x>p.x+g*0.7 && $0.p.x<p.x+g*2.8 && abs($0.p.y-p.y)<g*0.7}.count
                        if dots==1{dur=dur*3/2}else if dots==2{dur=dur*7/4}else if dots>2{throw fail("uncertain augmentation dots")}
                        groups[stemID,default:[]].append(Head(p:p,pitch:pitch,staff:si,dur:dur,stem:stemID,id:idx))
                        headCount+=1
                    }
                    for heads in groups.values{
                        guard let h=heads.first,heads.allSatisfy({$0.dur==h.dur}) else{throw fail("conflicting chord durations")}
                        hands[hi].append(Event(x:heads.map(\.p.x).min()!,dur:h.dur,heads:heads,rest:false))
                    }
                    for rest in localRests{
                        if let d=restDuration[rest.code]{hands[hi].append(Event(x:rest.p.x,dur:rest.code==0xE4E3 ? nominal:d,heads:[],rest:true))}
                    }
                    let events=hands[hi].sorted{$0.x<$1.x}
                    if events.count==1,events[0].rest,localRests.first?.code==0xE4E3{lengths.append(nominal);continue}
                    guard !events.isEmpty else{throw fail("staff has no explicit notes or rests")}
                    var columns=[[Event]]()
                    for event in events{
                        if let c=columns.last,let f=c.first,abs(event.x-f.x)<g*0.6{columns[columns.count-1].append(event)}
                        else{columns.append([event])}
                    }
                    var t=0
                    for column in columns{
                        guard let f=column.first,let advance=column.map(\.dur).min(),advance>0 else{throw fail("invalid rhythm value")}
                        onsets.append((f.x,t,hi))
                        for e in column{for h in e.heads{durations.append((h,t,t+h.dur))}}
                        t+=advance
                    }
                    lengths.append(t)
                }
                guard lengths.count==2,lengths[0]==lengths[1],lengths[0]>0,
                      (lengths[0]==nominal || (score.length==0 && lengths[0]<nominal) || (sys+2==staves.count && bar+2==bars.count && lengths[0]<nominal)) else{throw fail("written hands disagree with measure duration")}
                for x in onsets{for y in onsets where x.2 != y.2 && abs(x.0-y.0)<space*0.6{
                    guard x.1==y.1 else{throw fail("simultaneous hands disagree")}
                }}
                let len=lengths[0]
                guard durations.allSatisfy({$0.2<=len}) else{throw fail("note duration extends past a barline")}
                for (head,start,end) in durations{
                    let n=SheetTickNote(pitch:head.pitch,start:score.length+start,end:score.length+end,hand:head.staff.isMultiple(of:2) ? "R":"L")
                    positioned.append(Positioned(head:head,index:score.notes.count,start:n.start,end:n.end));score.notes.append(n)
                }
                score.length+=len;score.barStarts.append(score.length)
            }
        }
        guard headCount==noteGlyphs.count,matchedSigns.count==signs.count,!score.notes.isEmpty else{throw fail("not every printed note or accidental was accounted for")}
        // Only merge a tie when a curve directly connects two consecutive
        // identical staff pitches and the curve endpoints sit by the heads.
        var removed=Set<Int>()
        for curve in drawing.ties{
            if cancel(){throw CancellationError()}
            let lo=curve.a.x<curve.b.x ? curve.a:curve.b,hi=curve.a.x<curve.b.x ? curve.b:curve.a
            for st in staves.indices{
                let g=staves[st].space
                guard hi.x-lo.x>g*1.0,abs(hi.y-lo.y)<g*0.65 else{continue}
                let lower=positioned.filter{$0.head.staff==st && abs($0.head.p.x+g*0.6-lo.x)<g*1.4 && abs($0.head.p.y-lo.y)<g*0.9}
                let upper=positioned.filter{$0.head.staff==st && abs($0.head.p.x+g*0.6-hi.x)<g*1.4 && abs($0.head.p.y-hi.y)<g*0.9}
                for l in lower{
                    let r=upper.filter{$0.head.pitch==l.head.pitch && $0.start==l.end && $0.index != l.index}
                    if r.count==1,!removed.contains(l.index),!removed.contains(r[0].index){
                        score.notes[l.index].end=score.notes[r[0].index].end;removed.insert(r[0].index)
                    }
                }
            }
        }
        if !removed.isEmpty{score.notes=score.notes.enumerated().filter{!removed.contains($0.offset)}.map(\.element)}
        // SMuFL dynamics affect velocity, without modifying the source pitches.
        let dynamics:[Int:Double]=[0xE520:0.48,0xE522:0.82,0xE529:0.28,0xE52A:0.36,0xE52B:0.43,0xE52C:0.58,0xE52D:0.72,0xE52F:0.90,0xE530:0.96]
        var marks=[(Int,Double)]()
        for g in glyphs{if let v=dynamics[g.code]{
            let s=staff(g.p.y)/2
            if let n=positioned.filter({$0.head.staff/2==s}).min(by:{abs($0.head.p.x-g.p.x)<abs($1.head.p.x-g.p.x)}){
                marks.append((n.start,v))
            }
        }}
        marks.sort{$0.0<$1.0}
        for i in score.notes.indices{if let m=marks.last(where:{$0.0<=score.notes[i].start}){score.notes[i].velocity=m.1}}
        // Explicit SMuFL sustain-pedal marks and fermatas are associated with
        // the nearest observed onset in their system. Open-ended pedals are
        // not invented. Source: W3C SMuFL 1.4 keyboard techniques / holds.
        var pedals=[(Int,Bool)](),holds=Set<Int>()
        for glyph in glyphs where [0xE650,0xE655,0xE4C0,0xE4C1].contains(glyph.code){
            let sys=staff(glyph.p.y)/2
            guard let n=positioned.filter({$0.head.staff/2==sys}).min(by:{abs($0.head.p.x-glyph.p.x)<abs($1.head.p.x-glyph.p.x)}) else{continue}
            if glyph.code==0xE650 || glyph.code==0xE655{pedals.append((n.start,glyph.code==0xE650))}
            else{holds.insert(n.start)}
        }
        var down:Int?
        for (tick,state) in pedals.sorted(by:{$0.0<$1.0}){
            if state{if down==nil{down=tick}}
            else if let begin=down,tick>begin{
                score.pedals.append(SheetTickPedal(tick:begin,value:1));score.pedals.append(SheetTickPedal(tick:tick,value:0));down=nil
            }
        }
        let nextTicks=Set(score.notes.map(\.start)).sorted()
        for tick in holds.sorted(){
            if let end=nextTicks.first(where:{$0>tick}) {
                score.tempos.append(NativeTempo(tick:tick,bpm:80));score.tempos.append(NativeTempo(tick:end,bpm:120))
            }
        }
        score.warnings.append("Embedded notation read directly; check complex ties, phrasing and expressive tempo changes against the printed score.")
        return score
    }
}
