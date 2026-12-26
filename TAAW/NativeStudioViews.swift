import SwiftUI
import UIKit

// State snapshots from the offline local engine. All visible UI and gestures
// in this file are native SwiftUI; only numeric data crosses the engine bridge.
struct NativeStudioState: Decodable, Equatable {
    var loaded = false
    var name = ""
    var duration = 0.0
    var a = 0.0
    var b = 0.0
    var sourcePosition = 0.0
    var sourcePlaying = false
    var karaoke = false
    var karaokeRange = ""
    var karaokePosition = 0.0
    var karaokeDuration = 0.0
    var karaokePlaying = false
    var canSaveMidi = false
    var busy = false
    var canCancel = false
    var status = "Files stay on your device. No upload or paid API."
}

struct NativePianoState: Decodable, Equatable {
    var loaded = false
    var duration = 0.0
    var position = 0.0
    var speed = 1.0
    var loop = false
    var lo = 0.0
    var hi = 0.0
    var hand = "B"
    var revision = 0
    var playing = false
    var loading = false
    var preview = false
    var status = ""
    var measure = ""
    var pedal = ""
    var level = "original"
    var details = ""
}


private let accent = StudioPalette.accent
private let leftTint = StudioPalette.lavender
private let muted = Color.white.opacity(0.64)
private let pianoDark = Color(red: 0.09, green: 0.09, blue: 0.12)

private func timeText(_ time: Double, precise: Bool = false) -> String {
    let value = max(0, time.isFinite ? time : 0)
    let centiseconds = Int((value * 100).rounded())
    let minutes = centiseconds / 6000
    let seconds = centiseconds / 100 % 60
    if precise { return String(format: "%d:%02d.%02d", minutes, seconds, centiseconds % 100) }
    return String(format: "%d:%02d", minutes, seconds)
}

private struct PanelStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(15)
            .background {
                RoundedRectangle(cornerRadius: 23).fill(.ultraThinMaterial)
                    .overlay { RoundedRectangle(cornerRadius: 23).fill(.black.opacity(0.13)) }
                    .overlay { RoundedRectangle(cornerRadius: 23).strokeBorder(.white.opacity(0.15), lineWidth: 1) }
            }
    }
}

private struct StudioButtonStyle: ButtonStyle {
    var prominent = false
    var selected = false
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 15, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.72)
            .foregroundStyle(prominent ? Color.black.opacity(0.88) : selected ? accent : Color.white)
            .frame(maxWidth: .infinity)
            .frame(height: compact ? 36 : 46)
            .padding(.horizontal, compact ? 7 : 9)
            .background {
                Capsule().fill(prominent ? accent : selected ? accent.opacity(0.18) : Color.white.opacity(0.09))
                    .overlay { Capsule().strokeBorder(prominent ? accent : selected ? accent.opacity(0.40) : .white.opacity(0.15), lineWidth: 1) }
            }
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.80 : 1)
    }
}

private struct NativeHeading: View {
    let eyebrow: String
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(spacing: 7) {
            Text(eyebrow).font(.system(size: 10, weight: .semibold)).tracking(2.1)
                .foregroundStyle(accent)
            Text(title).font(.system(size: 28, weight: .bold)).tracking(-1)
                .multilineTextAlignment(.center)
            if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(muted) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct EmptyStudioCard: View {
    var piano: Bool
    var body: some View {
        VStack(spacing: 15) {
            Image(systemName: piano ? "pianokeys" : "waveform")
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 78, height: 78)
                .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 24))
                .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(accent.opacity(0.28)) }
            Text(piano ? "Ready for your music" : "Start with a recording")
                .font(.headline)
            Text(piano ? "Open MIDI or sheet music from the folder above, or convert audio in Music Studio." : "Tap the folder above to import from Files or Photos.")
                .font(.subheadline).foregroundStyle(muted).multilineTextAlignment(.center)
            if !piano {
                Text("AUDIO · VIDEO · MIDI · SHEET").font(.caption.weight(.semibold)).tracking(2).foregroundStyle(accent)
            }
        }
        .padding(.vertical, 27)
        .frame(maxWidth: .infinity)
        .modifier(PanelStyle())
    }
}

struct NativeStudioSurface: View {
    @ObservedObject var model: StudioModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        // Two native scroll views retain independent state when the tab changes.
        ZStack {
            ScrollView {
                NativeMusicStudio(model: model)
                    .padding(.horizontal, 12).padding(.top, 5).padding(.bottom, 118)
                    .frame(maxWidth: 740)
                    .frame(maxWidth: .infinity)
            }
            .modifier(StudioScrollEdgeOverride())
            .opacity(model.selectedTab == .studio ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.selectedTab)
            .allowsHitTesting(model.selectedTab == .studio)
            .accessibilityHidden(model.selectedTab != .studio)
            ScrollView {
                NativePianoStudio(model: model)
                    .padding(.horizontal, 12).padding(.top, 5).padding(.bottom, 118)
                    .frame(maxWidth: 900)
                    .frame(maxWidth: .infinity)
            }
            .modifier(StudioScrollEdgeOverride())
            .opacity(model.selectedTab == .piano ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.selectedTab)
            .allowsHitTesting(model.selectedTab == .piano)
            .accessibilityHidden(model.selectedTab != .piano)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// The root supplies a matched pair of native tinted material fades.
// Prevent the system from drawing a second, grey scroll-edge strip.
private struct StudioScrollEdgeOverride: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: [.top, .bottom])
        } else {
            content
        }
    }
}

private struct NativeMusicStudio: View {
    @ObservedObject var model: StudioModel
    var s: NativeStudioState { model.studioState }
    var body: some View {
        VStack(spacing: 13) {
            NativeHeading(eyebrow: "YOUR PRIVATE", title: "Music Studio")
            if s.loaded {
                VStack(spacing: 12) {
                    Text(s.name).font(.headline).multilineTextAlignment(.center).lineLimit(3)
                    NativeRangeTrack(duration: s.duration, start: s.a, end: s.b, position: s.a + s.sourcePosition, peaks: model.wavePeaks, notes: [], isLoop: false) { a, b, _ in
                        model.command("sourceRange", a, b)
                    }
                    .frame(height: 105)
                    .disabled(s.busy)
                    Text("\(timeText(s.a, precise: true)) – \(timeText(s.b, precise: true)) · \(String(format: "%.2f", max(0,s.b-s.a)))s")
                        .font(.caption.weight(.semibold)).foregroundStyle(accent).monospacedDigit()
                    StudioRangeFields(start: s.a, end: s.b, duration: s.duration) { field, value in
                        model.command(field == .start ? "sourceStart" : "sourceEnd", value)
                    }.disabled(s.busy)
                    NativeAudioPlayer(playing: s.sourcePlaying, position: s.sourcePosition, duration: max(0,s.b-s.a), play: {model.command("sourcePlay")}, seek: {model.command("sourceSeek", $0)})
                        .disabled(s.busy)
                    Divider().overlay(.white.opacity(0.06))
                    HStack {
                        Text("TRANSCRIPTION").font(.caption2.weight(.semibold)).tracking(1).foregroundStyle(muted)
                        Spacer()
                        Text("Professional · Precision").font(.caption.weight(.semibold))
                    }
                    HStack {
                        Button("Remove vocals") { model.command("separate") }.buttonStyle(StudioButtonStyle(prominent:true))
                        Button("Audio to MIDI") { model.command("direct") }.buttonStyle(StudioButtonStyle())
                    }.disabled(s.busy)
                    if s.karaoke {
                        VStack(spacing: 9) {
                            Text(s.karaokeRange).font(.caption.weight(.semibold)).foregroundStyle(accent)
                            NativeAudioPlayer(playing:s.karaokePlaying,position:s.karaokePosition,duration:s.karaokeDuration,play:{model.command("karaokePlay")},seek:{model.command("karaokeSeek",$0)})
                            HStack(spacing: 7) {
                                Button("Save karaoke"){model.command("saveKaraoke")}.buttonStyle(StudioButtonStyle())
                                Button("Convert to MIDI"){model.command("transcribe")}.buttonStyle(StudioButtonStyle(prominent:true))
                            }
                        }
                        .padding(10)
                        .background(.black.opacity(0.12),in:RoundedRectangle(cornerRadius:18))
                        .disabled(s.busy)
                    }
                    if s.canSaveMidi {
                        Button("Save performance MIDI") { model.command("saveMidi") }.buttonStyle(StudioButtonStyle()).disabled(s.busy)
                    }
                    if s.canCancel {
                        Button("Cancel processing") { model.command("cancel") }.buttonStyle(StudioButtonStyle())
                    }
                    if s.busy { ProgressView().tint(accent) }
                    Text(s.status).font(.caption).foregroundStyle(muted).multilineTextAlignment(.center)
                }
                .modifier(PanelStyle())
            } else {
                EmptyStudioCard(piano:false)
                if s.canSaveMidi {
                    Button("Save performance MIDI") { model.command("saveMidi") }.buttonStyle(StudioButtonStyle())
                }
                Text(s.status).font(.caption).foregroundStyle(muted).multilineTextAlignment(.center)
            }
            if model.canSaveLibraryPiece || model.librarySaving {
                Button(model.librarySaving ? "Saving…" : (model.currentLibraryID == nil ? "Save to Library":"Update Library Piece")) {
                    model.saveLibraryPiece()
                }.buttonStyle(StudioButtonStyle()).disabled(!model.canSaveLibraryPiece)
            }
            HStack(spacing: 6) {
                Circle().fill(accent).frame(width: 5,height:5)
                Text("ON-DEVICE PROCESSING · No paid API").font(.caption2).tracking(0.8).foregroundStyle(muted)
            }
        }
    }
}

private struct StudioRangeFields: View {
    let start: Double
    let end: Double
    let duration: Double
    let changed: (StudioRangeEndpoint, Double) -> Void
    @State private var startText = ""
    @State private var endText = ""
    @State private var draft = StudioRangeDraft()
    @FocusState private var focused: StudioRangeEndpoint?

    var body: some View {
        HStack(spacing: 8) {
            timeField("Start", field: .start, text: $startText)
            timeField("End", field: .end, text: $endText)
        }
        .onAppear { refresh(.start); refresh(.end) }
        .onChange(of: start) { _, _ in
            if draft.active != .start { refresh(.start) }
        }
        .onChange(of: end) { _, _ in
            if draft.active != .end { refresh(.end) }
        }
        .onChange(of: focused) { old, new in
            if let old { commit(old) }
            if let new {
                refresh(new)
                draft.begin(new, text: text(for: new))
            }
        }
        // Both fields share a single focus target and a single Done action.
        .toolbar {
            if focused != nil {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { finishEditing() }
                }
            }
        }
    }

    private func timeField(_ title: String, field: StudioRangeEndpoint,
                           text: Binding<String>) -> some View {
        HStack {
            Text(title).font(.caption).foregroundStyle(muted)
            Group {
                if #available(iOS 18.0, *) {
                    StudioSelectableTimeField(title: title, field: field,
                                              text: text, focus: $focused)
                } else {
                    TextField(title, text: text)
                        .focused($focused, equals: field)
                        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { notification in
                            guard let input = notification.object as? UITextField else { return }
                            // iOS 17 fallback using the native text-input selection API.
                            DispatchQueue.main.async {
                                guard focused == field, input.isFirstResponder,
                                      input.text == text.wrappedValue else { return }
                                input.selectedTextRange = input.textRange(from: input.beginningOfDocument, to: input.endOfDocument)
                            }
                        }
                }
            }
            .keyboardType(.decimalPad)
            .multilineTextAlignment(.trailing)
            .font(.system(size: 16, weight: .medium)).monospacedDigit()
            .onSubmit { finishEditing() }
            .accessibilityLabel("\(title) time in seconds")
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(.black.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.13)) }
    }

    private func text(for field: StudioRangeEndpoint) -> String {
        field == .start ? startText : endText
    }

    private func display(_ value: Double, for field: StudioRangeEndpoint) {
        let formatted = String(format: "%.2f", value)
        if field == .start { startText = formatted } else { endText = formatted }
    }

    private func refresh(_ field: StudioRangeEndpoint) {
        display(field == .start ? start : end, for: field)
    }

    private func commit(_ field: StudioRangeEndpoint) {
        guard draft.active == field else { return }
        if let requested = draft.finish(field, text: text(for: field)) {
            let value = clampedStudioEndpoint(field, requested: requested,
                                              start: start, end: end, duration: duration)
            // Display the newly accepted value, never a stale pre-commit snapshot.
            display(value, for: field)
            changed(field, value)
        } else {
            refresh(field)
        }
    }

    private func finishEditing() {
        if let field = focused { commit(field) }
        focused = nil
    }
}

// Native SwiftUI selection (iOS 18+): select the entire time on entry,
// leaving deliberate caret movements and subsequent typing untouched.
@available(iOS 18.0, *)
private struct StudioSelectableTimeField: View {
    let title: String
    let field: StudioRangeEndpoint
    @Binding var text: String
    var focus: FocusState<StudioRangeEndpoint?>.Binding
    @State private var selection: TextSelection?

    var body: some View {
        TextField(title, text: $text, selection: $selection)
            .focused(focus, equals: field)
            .onChange(of: focus.wrappedValue) { _, new in
                if new == field {
                    // Apply after the field receives focus and the shared draft
                    // has refreshed its canonical display value.
                    Task { @MainActor in
                        await Task.yield()
                        guard focus.wrappedValue == field else { return }
                        selection = TextSelection(range: text.startIndex..<text.endIndex)
                    }
                } else {
                    selection = nil
                }
            }
    }
}

private struct NativeAudioPlayer: View {
    var playing: Bool
    var position: Double
    var duration: Double
    let play: () -> Void
    let seek: (Double) -> Void
    var body: some View {
        HStack(spacing: 7) {
            Button(action:play) {
                Image(systemName:playing ? "pause.fill" : "play.fill").font(.system(size:14,weight:.semibold))
                    .foregroundStyle(.black).frame(width:42,height:42).background(accent,in:Circle())
            }
            .buttonStyle(.plain).accessibilityLabel(playing ? "Pause audio":"Play audio")
            Text(timeText(position,precise:true)).font(.system(size:10)).monospacedDigit()
            NativeScrubber(value: position, min: 0, max: duration, step: 0.01, label:"Playback position", changed:seek)
            Text(timeText(duration,precise:true)).font(.system(size:10)).monospacedDigit()
        }
        .padding(7).background(.black.opacity(0.15),in:RoundedRectangle(cornerRadius:20))
        .overlay { RoundedRectangle(cornerRadius:20).strokeBorder(.white.opacity(0.13)) }
    }
}

private struct NativeScrubber: View {
    let value: Double
    let min: Double
    let max: Double
    let step: Double
    let label: String
    let changed: (Double) -> Void
    @State private var dragValue: Double? = nil
    @State private var editing = false
    var body: some View {
        let upper = Swift.max(min + step,max)
        Slider(value:Binding(get:{Swift.min(upper,Swift.max(min,dragValue ?? value))},set:{v in if editing {dragValue=v};changed(v)}),in:min...upper,step:step,onEditingChanged:{active in
            editing=active
            if !active {if let v=dragValue {changed(v)};dragValue=nil}
        })
        .tint(accent).accessibilityLabel(label).disabled(max<=min)
    }
}

private struct NativeRangeTrack: View {
    let duration: Double
    let start: Double
    let end: Double
    let position: Double
    let peaks: [Double]
    let notes: [NativePianoNote]
    let isLoop: Bool
    let changed: (Double,Double,String) -> Void
    @State private var drag: DragSelection? = nil
    @State private var localRange: ClosedRange<Double>? = nil
    private struct DragSelection { let kind:String;let start:Double;let end:Double;let touch:Double }
    var body: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 17
            let width = max(1,geometry.size.width-2*inset)
            let a = localRange?.lowerBound ?? start
            let b = localRange?.upperBound ?? end
            let x1 = inset+width*fraction(a)
            let x2 = inset+width*fraction(b)
            let height = geometry.size.height
            ZStack(alignment:.topLeading) {
                RoundedRectangle(cornerRadius:15).fill(.black.opacity(0.26))
                    .frame(width:width,height:height-10).offset(x:inset,y:5)
                Canvas { ctx,size in
                    let track=CGRect(x:inset,y:5,width:width,height:max(1,height-10))
                    let fill=CGRect(x:x1,y:5,width:max(1,x2-x1),height:height-10)
                    ctx.fill(Path(roundedRect:fill,cornerRadius:12),with:.color(accent.opacity(0.10)))
                    ctx.stroke(Path(roundedRect:fill,cornerRadius:12),with:.color(accent.opacity(0.75)),lineWidth:1.6)
                    if !isLoop {
                        let count=min(peaks.count,max(12,Int(width/6)))
                        if count>0 {
                            for index in 0..<count {
                                let sample=min(peaks.count-1,index*peaks.count/count)
                                let xx=inset+(CGFloat(index)+0.5)*width/CGFloat(count)
                                let amplitude=max(2,CGFloat(peaks[sample])*track.height*0.4)
                                let rect=CGRect(x:xx-1.8,y:height/2-amplitude,width:3.6,height:amplitude*2)
                                ctx.fill(Path(roundedRect:rect,cornerRadius:2),with:.color(xx>=x1 && xx<=x2 ? accent:muted.opacity(0.5)))
                            }
                        }
                    } else {
                        for note in notes {
                            let x=inset+width*fraction(note.t)
                            let w=max(2,width*fraction(note.t+note.d)-width*fraction(note.t))
                            let y=CGFloat(note.h=="L" ? 0.66:0.35)*height
                            ctx.fill(Path(roundedRect:CGRect(x:x,y:y,width:w,height:3),cornerRadius:1.3),with:.color((note.h=="L" ? leftTint:accent).opacity(0.76)))
                        }
                    }
                    let playhead=inset+width*fraction(position)
                    ctx.fill(Path(roundedRect:CGRect(x:playhead-0.9,y:2,width:1.8,height:height-4),cornerRadius:1),with:.color(.white))
                }.accessibilityHidden(true)
                handle("A",color:accent,isLoop:isLoop)
                    .position(x:x1,y:height/2)
                    .accessibilityLabel("Range start")
                    .accessibilityValue(timeText(a,precise:true))
                    .accessibilityAdjustableAction { direction in
                        let delta=direction == .increment ? 0.1 : -0.1
                        changed(max(0,min(b-0.1,a+delta)),b,"start")
                    }
                handle("B",color:isLoop ? leftTint:accent,isLoop:isLoop)
                    .position(x:x2,y:height/2)
                    .accessibilityLabel("Range end")
                    .accessibilityValue(timeText(b,precise:true))
                    .accessibilityAdjustableAction { direction in
                        let delta=direction == .increment ? 0.1 : -0.1
                        changed(a,min(duration,max(a+0.1,b+delta)),"end")
                    }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { value in
                guard duration>0 else{return}
                let t=max(0,min(duration,Double((value.startLocation.x-inset)/width)*duration))
                if drag==nil {
                    let da=abs(value.startLocation.x-x1),db=abs(value.startLocation.x-x2)
                    let kind=da<=22 || db<=22 ? (da<db ? "start":"end") : (t>start && t<end ? "move": da<db ? "start":"end")
                    drag=DragSelection(kind:kind,start:start,end:end,touch:t)
                }
                guard let drag else{return}
                let delta=Double(value.translation.width/width)*duration
                let minLen=min(0.1,duration)
                var na=drag.start,nb=drag.end
                if drag.kind=="start"{na=max(0,min(drag.end-minLen,drag.start+delta))}
                else if drag.kind=="end"{nb=min(duration,max(drag.start+minLen,drag.end+delta))}
                else {let length=drag.end-drag.start;na=max(0,min(duration-length,drag.start+delta));nb=na+length}
                localRange=na...max(na,nb);changed(na,nb,drag.kind)
            }.onEnded { _ in
                if let r=localRange,let d=drag {changed(r.lowerBound,r.upperBound,d.kind)}
                drag=nil;localRange=nil
            })
        }
    }
    private func fraction(_ value:Double)->CGFloat{CGFloat(max(0,min(1,value/max(0.001,duration))))}
    private func handle(_ name:String,color:Color,isLoop:Bool)->some View{
        ZStack {
            RoundedRectangle(cornerRadius:isLoop ? 9:15).fill(color)
                .overlay { RoundedRectangle(cornerRadius:isLoop ? 9:15).strokeBorder(.white.opacity(0.24)) }
            if isLoop { Text(name).font(.system(size:15,weight:.bold)).foregroundStyle(.black.opacity(0.86)) }
            else { Capsule().fill(.black.opacity(0.65)).frame(width:4,height:22) }
        }
        .frame(width:isLoop ? 25:27,height:isLoop ? 33:62)
        .shadow(color:.black.opacity(0.4),radius:4,y:2)
        .frame(width:44,height:isLoop ? 44:76)
        .contentShape(Rectangle())
    }
}

private struct NativePianoStudio: View {
    @ObservedObject var model: StudioModel
    @State private var editedNote: NativeNoteSelection?
    var p:NativePianoState{model.pianoState}
    var body: some View {
        VStack(spacing:13) {
            NativeHeading(eyebrow:"CONCERT GRAND",title:p.loaded ? "Transcribed Piece":"Piano")
            if p.loaded {
                NativePianoRoll(state:p,notes:model.pianoNotes,editingNotes:model.noteEditingActive,
                                noteSelected:{ editedNote=model.noteSelectionForEditing($0) },
                                keyPlayed:{ model.command("key",$0) })
                    .disabled(model.studioState.busy || model.librarySaving)
                VStack(spacing:10) {
                    Text("DRAG LOOP RANGE").font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(muted)
                    NativeRangeTrack(duration:p.duration,start:p.lo,end:p.hi,position:p.position,peaks:[],notes:model.pianoNotes,isLoop:true){a,b,kind in
                        model.command("loopRange",a,b,kind == "end" ? "end":"start")
                    }.frame(height:38).padding(.horizontal,3)
                    HStack {
                        ForEach(0..<5,id:\.self){i in
                            Text(timeText(p.duration*Double(i)/4)).font(.caption2).monospacedDigit().foregroundStyle(muted)
                            if i<4 {Spacer()}
                        }
                    }.padding(.horizontal,17)
                    Divider()
                    HStack(spacing:8){
                        Button(p.loading ? "Loading…" : p.playing ? "Ⅱ Pause":"▶ Play"){model.command("pianoPlay")}
                            .buttonStyle(StudioButtonStyle(prominent:true,compact:true)).frame(width:78)
                            .accessibilityLabel(p.playing ? "Pause piano":"Play piano")
                        NativeScrubber(value:p.position,min:0,max:p.duration,step:0.01,label:"Piano position"){model.command("seek",$0)}
                        Button(p.loop ? "Loop on":"Loop off"){model.command("loop")}
                            .buttonStyle(StudioButtonStyle(selected:p.loop,compact:true)).frame(width:78)
                            .accessibilityAddTraits(p.loop ? .isSelected:[])
                    }
                    HStack(spacing:8){
                        Text("Speed").font(.caption).frame(width:78)
                        NativeScrubber(value:p.speed,min:0.25,max:1.25,step:0.05,label:"Playback speed"){model.command("speed",$0)}
                        Text("\(Int((p.speed*100).rounded()))%").font(.caption).monospacedDigit().frame(width:78)
                    }
                    HStack(spacing:6){
                        Text(p.status).foregroundStyle(accent)
                        Text(p.measure).foregroundStyle(muted)
                        if !p.pedal.isEmpty {Text(p.pedal).foregroundStyle(p.pedal=="Pedal down" ? accent:muted)}
                    }.font(.caption2).multilineTextAlignment(.center)
                    if model.studioState.busy{Text("Studio is processing audio…").font(.caption).foregroundStyle(muted)}
                }
                .modifier(PanelStyle())
                .disabled(model.studioState.busy || model.librarySaving)
                HStack(spacing:10) {
                    NativeDropdown(title:"ARRANGEMENT",value:p.level,options:[("original","Original"),("beginner","Beginner"),("intermediate","Intermediate"),("advanced","Advanced")]){model.command("difficulty",$0)}
                    NativeDropdown(title:"PRACTICE HAND",value:p.hand,options:[("B","Both"),("L","Left"),("R","Right")]){model.command("hand",$0)}
                }.disabled(model.studioState.busy || model.librarySaving)
                Text(p.details).font(.caption).foregroundStyle(muted).multilineTextAlignment(.center)
                HStack(spacing:18) {
                    legend("Left hand",color:leftTint,active:p.hand != "R")
                    legend("Right hand",color:accent,active:p.hand != "L")
                }.font(.caption).foregroundStyle(muted)
                HStack(spacing:8) {
                    Button {
                        if model.noteEditingActive { model.endNoteEditing() }
                        else { model.beginNoteEditing() }
                    } label: {
                        Label(model.noteEditingActive ? "Done editing":"Edit notes",
                              systemImage:model.noteEditingActive ? "checkmark":"pencil")
                    }
                    .buttonStyle(StudioButtonStyle(selected:model.noteEditingActive,compact:true))
                    if model.noteEditingActive {
                        Button { model.undoNoteEdit() } label: { Label("Undo",systemImage:"arrow.uturn.backward") }
                            .buttonStyle(StudioButtonStyle(compact:true))
                            .disabled(!model.canUndoNoteEdit)
                        if model.studioState.canSaveMidi {
                            Button { model.exportEditedMidi() } label: { Image(systemName:"square.and.arrow.up") }
                                .buttonStyle(StudioButtonStyle(compact:true))
                                .accessibilityLabel("Export corrected MIDI")
                        }
                    }
                }.disabled(model.studioState.busy || model.importing || model.librarySaving)
                if model.noteEditingActive {
                    VStack(spacing:6) {
                        Text("Tap falling notes to correct the Original arrangement.").font(.caption).foregroundStyle(muted)
                        HStack(spacing:14) {
                            Button("Select nearest note") { editedNote=model.nearestEditableNote() }
                                .font(.caption.weight(.semibold))
                            if model.noteReviewCount>0 {
                                Button {
                                    editedNote=model.nextReviewNote()
                                } label: {
                                    Label("Review next • \(model.noteReviewCount)",systemImage:"exclamationmark.diamond")
                                }
                                .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                            }
                        }.tint(accent)
                    }
                }
                NativeGuidedPracticePanel(model:model)
                    .disabled(model.studioState.busy || model.importing || model.librarySaving)
                Button(model.librarySaving ? "Saving…" : (model.currentLibraryID == nil ? "Save to Library":"Update Library Piece")) {
                    model.saveLibraryPiece()
                }.buttonStyle(StudioButtonStyle()).disabled(!model.canSaveLibraryPiece)
            } else {EmptyStudioCard(piano:true)}
        }
        .sheet(item:$editedNote) { selection in
            NativeNoteEditor(selection:selection,lessonDuration:p.duration,commit:{ selection,replacement in
                model.applyNoteEdit(selection,replacement:replacement)
            })
        }
    }
    private func legend(_ label:String,color:Color,active:Bool)->some View{
        HStack(spacing:5){RoundedRectangle(cornerRadius:3).fill(active ? color:.gray.opacity(0.6)).frame(width:12,height:12);Text(label)}
            .opacity(active ? 1:0.52)
            .accessibilityLabel(label+(active ? " active":" inactive"))
    }
}

private struct NativeDropdown: View {
    let title:String
    let value:String
    let options:[(String,String)]
    let changed:(String)->Void
    var body:some View{
        VStack(spacing:6){
            Text(title).font(.caption2.weight(.semibold)).tracking(1.3).foregroundStyle(muted)
            Menu {
                ForEach(options,id:\.0){item in
                    Button {changed(item.0)} label:{
                        if item.0==value {Label(item.1,systemImage:"checkmark")}else{Text(item.1)}
                    }
                }
            } label: {
                HStack {
                    Spacer(minLength:0)
                    Text(options.first(where:{$0.0==value})?.1 ?? value).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    Spacer(minLength:0)
                    Image(systemName:"chevron.down").font(.caption.weight(.semibold)).foregroundStyle(muted)
                }.padding(.horizontal,13).frame(height:45)
                .background(.ultraThinMaterial,in:RoundedRectangle(cornerRadius:15))
                .overlay {RoundedRectangle(cornerRadius:15).strokeBorder(.white.opacity(0.15))}
            }.accessibilityLabel(title).accessibilityValue(options.first(where:{$0.0==value})?.1 ?? value)
        }.frame(maxWidth:.infinity)
    }
}

private struct PianoKeyLayout {
    let n:Int
    let rect:CGRect
    let black:Bool
}
private func isBlack(_ n:Int)->Bool{[1,3,6,8,10].contains(n%12)}
private func keyName(_ n:Int)->String{
    let names=["C","C♯","D","D♯","E","F","F♯","G","G♯","A","A♯","B"]
    return names[n%12]+(n%12==0 ? String(n/12-1):"")
}
private func pianoLayout(_ notes:[NativePianoNote],width:CGFloat,height:CGFloat)->[PianoKeyLayout]{
    let valid=notes.map(\.n).filter{(21...108).contains($0)}
    guard let low=valid.min(),let high=valid.max(),width>0 else{return []}
    var mn=max(21,low-3),mx=min(108,high+3)
    if isBlack(mn)&&mn>21{mn-=1};if isBlack(mx)&&mx<108{mx+=1}
    var white=0.0
    var raw:[(Int,Double,Double,Bool)]=[]
    for n in 21...108{
        let black=isBlack(n)
        if n>=mn&&n<=mx{raw.append((n,black ? white-0.32:white,black ? 0.64:1,black))}
        if !black{white+=1}
    }
    guard let left=raw.map({$0.1}).min(),let right=raw.map({$0.1+$0.2}).max(),right>left else{return []}
    let scale=Double(width)/(right-left)
    return raw.sorted{if $0.3==$1.3{return $0.0<$1.0};return !$0.3 && $1.3}.map { n,x,w,black in
        PianoKeyLayout(n:n,rect:CGRect(x:(x-left)*scale,y:0,width:w*scale,height:Double(height)*(black ? 0.61:1)),black:black)
    }
}

private struct NativePianoRoll: View {
    let state:NativePianoState
    let notes:[NativePianoNote]
    let editingNotes:Bool
    let noteSelected:(Int)->Void
    let keyPlayed:(Int)->Void
    @State private var lastKey:Int?=nil
    private let fallingNotesHeight: CGFloat = 132
    private let keyboardHeight: CGFloat = 90
    var body:some View {
        VStack(spacing:0) {
            Canvas { ctx,size in
                let layout=pianoLayout(notes,width:size.width,height:keyboardHeight)
                let ahead=2.0*162/205
                let pos=state.position
                ctx.fill(Path(CGRect(origin:.zero,size:size)),with:.color(pianoDark))
                for k in layout where !k.black {
                    var line=Path();line.move(to:CGPoint(x:k.rect.minX,y:0));line.addLine(to:CGPoint(x:k.rect.minX,y:size.height))
                    ctx.stroke(line,with:.color(.white.opacity(k.n%12==0 ? 0.16:0.05)),lineWidth:0.7)
                }
                let first=Int(ceil(pos)),last=Int(floor(pos+ahead))
                if first<=last {
                    for t in first...last {
                        let y=size.height*(1-CGFloat((Double(t)-pos)/ahead))
                        var path=Path();path.move(to:CGPoint(x:0,y:y));path.addLine(to:CGPoint(x:size.width,y:y))
                        ctx.stroke(path,with:.color(.white.opacity(0.13)),lineWidth:0.7)
                        ctx.draw(Text(timeText(Double(t))).font(.system(size:10)).foregroundStyle(muted),at:CGPoint(x:5,y:max(8,y-6)),anchor:.leading)
                    }
                }
                for note in notes {
                    guard let rect=noteRect(note,layout:layout,size:size) else { continue }
                    ctx.fill(Path(rect),with:.color((note.h=="L" ? leftTint:accent).opacity(note.t<=pos+0.04 ? 1:0.84)))
                    if editingNotes && NativeNoteEditing.shouldReview(note) {
                        ctx.stroke(Path(rect),with:.color(.orange),lineWidth:1.6)
                    }
                }
            }
            .frame(height:fallingNotesHeight)
            .overlay {
                if editingNotes {
                    GeometryReader { proxy in
                        Color.clear.contentShape(Rectangle())
                            .gesture(SpatialTapGesture().onEnded { tap in
                                if let index=hitNote(tap.location,size:proxy.size) { noteSelected(index) }
                            })
                    }.accessibilityHidden(true)
                }
            }
            .accessibilityLabel(editingNotes ? "Falling notes. Tap a note or use Select nearest note to edit." : "Falling piano notes")
            Rectangle().fill(accent).frame(height:1.5)
            GeometryReader { proxy in
                let layout=pianoLayout(notes,width:proxy.size.width,height:proxy.size.height)
                let whiteKeys=layout.filter{!$0.black}
                let unlabeledEdgeKeys=Set([whiteKeys.first?.n,whiteKeys.last?.n].compactMap{$0})
                let filtered=notes.filter{state.hand=="B"||$0.h==state.hand}
                let active=filtered.filter{$0.t<=state.position+0.045 && $0.t+$0.d>state.position-0.035}
                let future=filtered.first{$0.t>=state.position-0.085}
                let highlighted=state.preview && active.isEmpty && future != nil ? filtered.filter{abs($0.t-(future?.t ?? 0))<=0.025}:active
                Canvas { ctx,size in
                    for key in layout {
                        let hit=highlighted.first{$0.n==key.n}
                        let color:Color=hit.map{$0.h=="L" ? leftTint:accent} ?? (key.black ? Color(red:0.15,green:0.15,blue:0.18):Color(red:0.91,green:0.90,blue:0.86))
                        let r=key.rect.insetBy(dx:0.55,dy:0)
                        ctx.fill(Path(r),with:.color(color))
                        ctx.stroke(Path(key.rect),with:.color(pianoDark),lineWidth:0.6)
                        if (!key.black && !unlabeledEdgeKeys.contains(key.n)) || (key.black && hit != nil && r.width>=10) {
                            let font=min(12,max(5,r.width*0.65))
                            ctx.draw(Text(keyName(key.n)).font(.system(size:font,weight:.bold)).foregroundStyle(pianoDark),at:CGPoint(x:r.midX,y:r.maxY-7),anchor:.center)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance:0).onChanged { value in
                    if let key=layout.reversed().first(where:{$0.rect.contains(value.location)}),key.n != lastKey {
                        lastKey=key.n;keyPlayed(key.n)
                    }
                }.onEnded { _ in lastKey=nil })
                .accessibilityLabel("Piano keyboard")
            }.frame(height:keyboardHeight)
        }
        .clipShape(RoundedRectangle(cornerRadius:23))
        .overlay {RoundedRectangle(cornerRadius:23).strokeBorder(.white.opacity(0.14),lineWidth:1)}
        // Fade the upper edge of the roll, including its rim, into the
        // true black studio behind it. Preserve full opacity at the strike
        // line and keyboard; the timing horizon and note geometry are unchanged.
        .mask { PianoRollTopFade() }
    }
    private func noteRect(_ note:NativePianoNote,layout:[PianoKeyLayout],size:CGSize)->CGRect? {
        let pos=state.position,ahead=2.0*162/205
        guard (state.hand=="B" || state.hand==note.h), note.t<=pos+ahead, note.end>=pos,
              let k=layout.first(where:{$0.n==note.n}) else { return nil }
        let top=max(0,size.height*(1-CGFloat((note.end-pos)/ahead)))
        let bottom=min(size.height,size.height*(1-CGFloat((note.t-pos)/ahead)))
        guard bottom>top else { return nil }
        return CGRect(x:k.rect.minX+0.7,y:top,width:max(1,k.rect.width-1.4),height:max(1,bottom-top))
    }
    private func hitNote(_ point:CGPoint,size:CGSize)->Int? {
        let layout=pianoLayout(notes,width:size.width,height:keyboardHeight)
        // Canvas paints in array order. Select the topmost drawn rectangle
        // by original source index, even when adjacent notes share pitch.
        for i in notes.indices.reversed() {
            if let rect=noteRect(notes[i],layout:layout,size:size),rect.contains(point) { return i }
        }
        // Make a very short note selectable, only when no visible rect was hit.
        for i in notes.indices.reversed() {
            if let rect=noteRect(notes[i],layout:layout,size:size),
               rect.insetBy(dx:0,dy:-5).contains(point) { return i }
        }
        return nil
    }
}

// A short, smooth alpha ramp makes notes emerge from blackness at the top.
// The opaque remainder keeps both the keyboard and its hit targets unchanged.
private struct PianoRollTopFade: View {
    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.07), location: 0.15),
                    .init(color: .black.opacity(0.40), location: 0.42),
                    .init(color: .black.opacity(0.84), location: 0.76),
                    .init(color: .black, location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: 46)
            Color.black
        }
    }
}
