import Foundation
import CoreGraphics
import ImageIO
import Vision
import CoreImage
import CoreText
import PDFKit

struct NativeSheetResult {
    var lesson: NativeLesson
    var summary: String
    var warning: String
}

// Use embedded SMuFL glyph coordinates before optical inference when a PDF
// supplies a supported vector engraving. Nothing is downloaded or uploaded.
private enum VectorPDFSource {
    private static func string(_ stream:CGPDFStreamRef)->String? {
        var format=CGPDFDataFormat.raw
        guard let raw=CGPDFStreamCopyData(stream,&format),format == .raw else{return nil}
        let data=raw as Data
        guard data.count<8_000_000 else{return nil}
        return String(data:data,encoding:.ascii)
    }
    static func extract(_ page:CGPDFPage,cancel:()->Bool)throws->NativeVectorScore.Drawing{
        func fail(_ s:String)->SheetReadError{.message("Vector PDF: "+s)}
        guard page.rotationAngle%360==0,let dictionary=page.dictionary else{throw fail("unsupported page rotation")}
        let box=page.getBoxRect(.cropBox)
        var sections=[String](),stream:CGPDFStreamRef?,array:CGPDFArrayRef?
        if CGPDFDictionaryGetStream(dictionary,"Contents",&stream),let stream,let text=string(stream){
            sections=[text]
        }else if CGPDFDictionaryGetArray(dictionary,"Contents",&array),let array{
            guard CGPDFArrayGetCount(array)<=128 else{throw fail("too many page content streams")}
            for i in 0..<CGPDFArrayGetCount(array){
                var item:CGPDFStreamRef?
                guard CGPDFArrayGetStream(array,i,&item),let item,let text=string(item) else{throw fail("unsupported page content stream")}
                sections.append(text)
            }
        }else{throw fail("no vector content")}
        let content=sections.joined(separator:"\n")
        guard content.utf8.count<8_000_000 else{throw fail("page content too large")}
        var resources:CGPDFDictionaryRef?,current=dictionary
        for _ in 0..<8 {
            if CGPDFDictionaryGetDictionary(current,"Resources",&resources){break}
            var parent:CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(current,"Parent",&parent),let parent else{break}
            current=parent
        }
        var fonts:CGPDFDictionaryRef?
        guard let resources,CGPDFDictionaryGetDictionary(resources,"Font",&fonts),let fonts else{throw fail("no embedded font resources")}
        let regex=try! NSRegularExpression(pattern:#"/([A-Za-z0-9_.+#-]+)\s+[-+0-9.]+\s+Tf\b"#)
        let names=Set(regex.matches(in:content,range:NSRange(content.startIndex...,in:content)).compactMap{m in Range(m.range(at:1),in:content).map{String(content[$0])}})
        var maps=[String:[Int:Int]]()
        for name in names{
            if cancel(){throw CancellationError()}
            var font:CGPDFDictionaryRef?
            guard name.withCString({CGPDFDictionaryGetDictionary(fonts,$0,&font)}),let font else{continue}
            var toUnicode:CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(font,"ToUnicode",&toUnicode),let toUnicode,let mapping=string(toUnicode) else{continue}
            let map=NativeVectorScore.cmap(mapping)
            if map.values.contains(where:{(0xE0A2...0xE0A4).contains($0) || $0==0xE050 || $0==0xE062}){maps[name]=map}
        }
        guard !maps.isEmpty else{throw fail("no positioned SMuFL symbols")}
        let drawing=try NativeVectorScore.drawing(content:content,fonts:maps,pageLeft:Double(box.minX),pageTop:Double(box.maxY))
        if cancel(){throw CancellationError()}
        return drawing
    }
}

private struct SheetRaster {
    let width: Int, height: Int
    let pixels: [UInt8]
    init(_ image: CGImage) throws {
        let w=image.width,h=image.height
        width=w;height=h
        guard w>=160,h>=55,w<=2200,h<=3000 else {throw SheetReadError.message("The sheet image is too small or too large.")}
        var bytes=[UInt8](repeating:255,count:w*h)
        let ok=bytes.withUnsafeMutableBytes { ptr -> Bool in
            guard let c=CGContext(data:ptr.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else{return false}
            c.setFillColor(CGColor(gray:1,alpha:1));c.fill(CGRect(x:0,y:0,width:w,height:h))
            c.interpolationQuality = .high
            c.draw(image,in:CGRect(x:0,y:0,width:w,height:h));return true
        }
        guard ok else{throw SheetReadError.message("Could not render the notation image.")}
        pixels=bytes
    }
    struct Staff {
        var top:Int, bottom:Int, spacing:Double
    }
    struct System {
        var top:Int,bottom:Int,staves:[Staff]
    }
    // Detect sets of five nearly equally spaced long ink rows. Only use
    // segmentation when the geometry supports it; otherwise use full-page AI.
    func staffs()->[Staff] {
        var rows=[Int](),activeStart:Int?=nil
        let strideX=max(1,width/900)
        for y in 0..<height {
            var dark=0,longest=0,run=0,gap=0
            for x in stride(from:0,to:width,by:strideX) {
                if pixels[y*width+x]<205{ dark+=1;run+=1;gap=0;longest=max(longest,run) }
                else if run>0 && gap<2{gap+=1;run+=1}
                else{run=0;gap=0}
            }
            let isLine=dark*strideX>width*20/100 && longest*strideX>width*12/100
            if isLine {if activeStart==nil{activeStart=y}}
            else if let a=activeStart {if y-a<=max(8,width/100){rows.append((a+y-1)/2)};activeStart=nil}
        }
        var result=[Staff](),i=0
        while i+4<rows.count {
            let a=rows[i],gap=Double(rows[i+4]-a)/4
            if gap>=3 && gap<=Double(max(45,width/22)),
               (0..<4).allSatisfy({abs(Double(rows[i+$0+1]-rows[i+$0])-gap)<=max(2,gap*0.22)}) {
                result.append(Staff(top:a,bottom:rows[i+4],spacing:gap));i+=5
            }else{i+=1}
        }
        return result
    }
    func systems()->[System] {
        let s=staffs()
        guard s.count>=2,s.count.isMultiple(of:2),s.count<=30 else{return []}
        // Piano grand staff, in reading order. A split must have enough space
        // for the lower-staff notation and the next system's tempo directions.
        var result=[System]()
        for i in stride(from:0,to:s.count,by:2){
            let a=s[i],b=s[i+1]
            guard b.top>a.bottom, Double(b.top-a.bottom)<a.spacing*20,
                  abs(a.spacing-b.spacing)<max(3,a.spacing*0.3) else{return []}
            let top=i==0 ? max(0,a.top-Int(a.spacing*6)) : (s[i-1].bottom+a.top)/2
            let bottom=i+2==s.count ? min(height,b.bottom+Int(b.spacing*6)) : (b.bottom+s[i+2].top)/2
            guard bottom-top>=55 else{return []}
            result.append(System(top:top,bottom:bottom,staves:[a,b]))
        }
        return result
    }
    func image(crop:System)->CGImage? {
        let h=crop.bottom-crop.top
        guard h>0 else{return nil}
        let data=Data(pixels[(crop.top*width)..<(crop.bottom*width)])
        guard let provider=CGDataProvider(data:data as CFData) else{return nil}
        return CGImage(width:width,height:h,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:width,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
    }
    func staffImage(_ staff:Staff,in system:System)->CGImage?{
        // Give the staff model its own clef, notes and ledger lines, but not
        // the neighboring piano staff. Keep modest margins for stems/flags.
        let margin=max(18,Int(staff.spacing*3.2))
        var y0=max(system.top,staff.top-margin),y1=min(system.bottom,staff.bottom+margin)
        if let index=system.staves.firstIndex(where:{$0.top==staff.top}){
            if index>0{y0=max(y0,(system.staves[index-1].bottom+staff.top)/2)}
            if index+1<system.staves.count{y1=min(y1,(staff.bottom+system.staves[index+1].top)/2)}
        }
        guard y1-y0>=25 else{return nil}
        let h=y1-y0
        var left=width,right=0
        for y in y0..<y1 {
            var n=0,minX=width,maxX=0
            for x in 0..<width where pixels[y*width+x]<220{n+=1;minX=min(minX,x);maxX=max(maxX,x)}
            if n>=3{left=min(left,minX);right=max(right,maxX)}
        }
        guard right>left else{return nil}
        let padX=max(12,Int(staff.spacing*1.5))
        left=max(0,left-padX);right=min(width-1,right+padX)
        let w=right-left+1
        // TrOMR input aspect must fit its 128 × 1280 encoder. Padding
        // vertically prevents a long system being truncated at the right.
        let outH=max(55,h,Int(ceil(Double(w)/9.5)))
        let offset=(outH-h)/2
        var buffer=[UInt8](repeating:255,count:w*outH)
        for y in 0..<h{
            let start=(y0+y)*width+left
            buffer.replaceSubrange((y+offset)*w..<(y+offset+1)*w,with:pixels[start..<(start+w)])
        }
        guard let provider=CGDataProvider(data:Data(buffer) as CFData) else{return nil}
        return CGImage(width:w,height:outH,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
    }
    // Crop whitespace instead of presenting a tiny score at the top of a
    // large page. A contrast-enhanced variant is a second, independent read.
    // Keep the unmodified original raster for all glyph/marking geometry.
    func recognitionImage(contrast:Bool,system:Bool)->CGImage? {
        var left=width,right=0,top=height,bottom=0
        let threshold:UInt8=225
        for y in 0..<height {
            var count=0,minX=width,maxX=0
            for x in 0..<width where pixels[y*width+x]<threshold{count+=1;minX=min(minX,x);maxX=max(maxX,x)}
            if count>=max(3,width/320){left=min(left,minX);right=max(right,maxX);top=min(top,y);bottom=max(bottom,y)}
        }
        guard right>left,bottom>top else{return nil}
        let margin=max(12,Int(Double(width)*0.015))
        left=max(0,left-margin);right=min(width-1,right+margin)
        top=max(0,top-margin);bottom=min(height-1,bottom+margin)
        let cw=right-left+1,ch=bottom-top+1
        let minHeight=system ? 280:ch
        let outH=max(minHeight,ch),offset=(outH-ch)/2
        var out=[UInt8](repeating:255,count:cw*outH)
        for y in 0..<ch{for x in 0..<cw{
            let v=pixels[(y+top)*width+x+left]
            out[(y+offset)*cw+x]=contrast ? UInt8(max(0,min(255,(Int(v)-90)*255/125))):v
        }}
        guard let provider=CGDataProvider(data:Data(out) as CFData) else{return nil}
        return CGImage(width:cw,height:outH,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:cw,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
    }
    // Find narrow, horizontally broad ink groups after suppressing staff
    // lines. Only a count-matched group is used to associate expression marks
    // with exact recognized event onsets; otherwise association is approximate.
    func noteColumns(system:System,barlines:[Int])->[[Int]] {
        guard barlines.count>=2,let top=system.staves.first else{return []}
        let space=top.spacing,radius=max(2,Int(space*0.24)),pad=max(2,Int(space*1.2))
        var strength=[Int](repeating:0,count:width)
        for staff in system.staves {
            let a=max(0,staff.top-system.top-pad),b=min(height-1,staff.bottom-system.top+pad)
            guard b>a else{continue}
            for y in a...b{
                let pos=Double(y-(staff.top-system.top))/staff.spacing
                if pos >= -0.07 && pos<=4.07 && abs(pos-pos.rounded())<0.13{continue}
                for x in radius..<(width-radius){
                    if pixels[y*width+x]<150 && pixels[y*width+x-radius]<190 && pixels[y*width+x+radius]<190{strength[x]+=1}
                }
            }
        }
        var columns=[Int](),start:Int?=nil
        for x in 0..<width{
            if strength[x]>=max(3,Int(space*0.23)){if start==nil{start=x}}
            else if let a=start{
                if x-a>=2,x-a<=Int(space*3.5){let peak=(a..<x).max(by:{strength[$0]<strength[$1]}) ?? a;columns.append(peak)}
                start=nil
            }
        }
        var merged=[Int]()
        for x in columns{if let last=merged.last,x-last<Int(space*0.75){merged[merged.count-1]=(last+x)/2}else{merged.append(x)}}
        return (0..<(barlines.count-1)).map{i in merged.filter{$0>barlines[i]+radius && $0<barlines[i+1]-radius}}
    }
    func barlines(for system:System)->[Int] {
        guard let upper=system.staves.first,let lower=system.staves.last,lower.bottom>upper.top else{return []}
        let y1=upper.top,y2=lower.bottom,span=y2-y1
        var xs=[Int](),start:Int?=nil
        for x in 0..<width {
            var ink=0
            for y in y1..<y2 where pixels[y*width+x]<150 {ink+=1}
            if ink>span*75/100{if start==nil{start=x}}
            else if let a=start{if x-a<max(12,width/70){xs.append((a+x-1)/2)};start=nil}
        }
        // Combine adjacent strokes of double barlines.
        var result=[Int]()
        for x in xs {
            if let last=result.last, x-last<Int(max(4,upper.spacing*1.2)) {result[result.count-1]=(last+x)/2}
            else{result.append(x)}
        }
        return result
    }
}

enum NativeSheetReader {
    static func read(_ url:URL, cancel:()->Bool, progress:(String)->Void) throws -> NativeSheetResult {
        let name=url.deletingPathExtension().lastPathComponent
        let isPDF=url.pathExtension.lowercased()=="pdf"
        let pdf=isPDF ? CGPDFDocument(url as CFURL):nil
        if isPDF && pdf==nil{throw SheetReadError.message("The PDF is unreadable or password protected.")}
        let count=pdf?.numberOfPages ?? 1
        guard count>0,count<=40 else{throw SheetReadError.message("Please select a PDF with 1–40 pages.")}
        let fullPath=try assetURL("sheet/smt-fp-grandstaff-q8_0.gguf").path
        // The compact full-page model was independently verified on both cropped systems.
        // Use it per system when the geometry is clear to avoid skipping lines.
        // CPU inference is reliable even on devices without Metal compute
        // support; model contexts are freed between document imports.
        setenv("SMT_OCR_FORCE_CPU","1",1)
        setenv("TROMR_OCR_FORCE_CPU","1",1)
        let threads=Int32(min(4,max(2,ProcessInfo.processInfo.activeProcessorCount-1)))
        func recognizeRaw(_ image:CGImage)throws->String{
            if cancel(){throw CancellationError()}
            // Fresh context per image: release encoder and decoder cache
            // between independent recognition attempts on memory-limited iOS.
            guard let context=fullPath.withCString({smt_ocr_init($0,threads)}) else{
                throw SheetReadError.message("The offline notation model could not load.")
            }
            defer{smt_ocr_free(context)}
            let input:CGImage
            if image.width*image.height>1_050_000{
                let scale=sqrt(1_050_000.0/Double(image.width*image.height))
                let w=max(160,Int(Double(image.width)*scale)),h=max(100,Int(Double(image.height)*scale))
                guard let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else{throw SheetReadError.message("Not enough memory to prepare this page.")}
                c.setFillColor(CGColor(gray:1,alpha:1));c.fill(CGRect(x:0,y:0,width:w,height:h));c.interpolationQuality = .high;c.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
                guard let resized=c.makeImage() else{throw SheetReadError.message("Could not prepare this page.")}
                input=resized
            }else{input=image}
            let raster=try SheetRaster(input)
            var length:Int32=0
            let output=raster.pixels.withUnsafeBufferPointer { bytes in
                smt_ocr_recognize_raw(context,bytes.baseAddress,Int32(raster.width),Int32(raster.height),1,&length)
            }
            if cancel(){throw CancellationError()}
            guard let output,length>0,length<160_000 else{throw SheetReadError.message("The model could not read printed piano notation.")}
            return String(cString:output)
        }
        func recognizeStaff(_ image:CGImage,hand:String,meter:(Int,Int))throws->SheetTicks{
            if cancel(){throw CancellationError()}
            let path=try assetURL("sheet/tromr-q8_0.gguf").path
            guard let context=path.withCString({tromr_ocr_init($0,threads)}) else{throw SheetReadError.message("The alternate staff model could not load.")}
            defer{tromr_ocr_free(context)}
            let raster=try SheetRaster(image)
            var length:Int32=0
            let output=raster.pixels.withUnsafeBufferPointer{tromr_ocr_recognize_raw(context,$0.baseAddress,Int32(raster.width),Int32(raster.height),1,&length)}
            if cancel(){throw CancellationError()}
            guard let output,length>0,length<80_000 else{throw SheetReadError.message("The alternate staff model returned no readable notes.")}
            return try NativeTrOMRScore.parse(String(cString:output),hand:hand,defaultMeter:meter)
        }
        func recognizePair(_ raster:SheetRaster,system:SheetRaster.System,expectedBars:Int,expectedOnsets:Int,label:String)throws->SheetTicks{
            guard system.staves.count==2,let upper=raster.staffImage(system.staves[0],in:system),let lower=raster.staffImage(system.staves[1],in:system) else{throw SheetReadError.message("Two piano staves could not be isolated.")}
            progress(label+" · reading right hand")
            let right=try autoreleasepool{try recognizeStaff(upper,hand:"R",meter:(4,4))}
            if cancel(){throw CancellationError()}
            progress(label+" · reading left hand")
            let initial=right.meters.first.map{($0.numerator,$0.denominator)} ?? (4,4)
            let left=try autoreleasepool{try recognizeStaff(lower,hand:"L",meter:initial)}
            let score=try NativeTrOMRScore.merge(right,left,expectedBars:expectedBars)
            if expectedOnsets>=8 && Set(score.notes.map(\.start)).count<max(3,expectedOnsets/2){throw SheetReadError.message("Staff recognition missed too many visible note positions.")}
            return score
        }
        func recognize(_ image:CGImage,system:Bool,expectedBars:Int,expectedOnsets:Int,label:String)throws->SheetTicks{
            let raster=try SheetRaster(image)
            var rawResults=[String](),candidates=[(SheetTicks,Bool)](),lastIssue="No readable notation"
            func satisfactory(_ score:SheetTicks)->Bool{
                let barCount=max(1,score.barStarts.count-1)
                let onsets=Set(score.notes.map(\.start)).count
                guard score.notes.count>=2 else{return false}
                if expectedBars>0 && abs(barCount-expectedBars)>1{return false}
                if expectedOnsets>=8 && (onsets<max(3,expectedOnsets/2) || onsets>expectedOnsets*3){return false}
                // Catastrophic repeated decoder tokens can create hundreds of
                // notes or a single sustained pitch across imaginary measures.
                if expectedBars>0 {
                    let meter=score.meters.first
                    let ticks=SheetTicks.ppq*4*(meter?.numerator ?? 4)/max(1,meter?.denominator ?? 4)
                    if score.length>ticks*(expectedBars+2)*2{return false}
                }
                if onsets>=24 && Set(score.notes.map(\.pitch)).count==1 && expectedOnsets>=8{return false}
                return true
            }
            // Prefer the geometrically cropped, ordinary grayscale render.
            // Retry a stronger contrast render only after a failed/weak read.
            for contrast in [false,true]{
                if cancel(){throw CancellationError()}
                if contrast{progress(label+" · retrying clearer contrast")}
                guard let prepared=raster.recognitionImage(contrast:contrast,system:system) else{continue}
                do{
                    let raw=try autoreleasepool{try recognizeRaw(prepared)}
                    rawResults.append(raw)
                    do{
                        let score=try NativeKernScore.parse(raw)
                        if satisfactory(score){return score}
                        candidates.append((score,false))
                        lastIssue="Recognized measure or note count did not match the visible score"
                    }catch{lastIssue=error.localizedDescription}
                }catch is CancellationError{throw CancellationError()}
                catch{lastIssue=error.localizedDescription}
            }
            // After both readings fail strict validation, recover only
            // explicitly recognized notes/rhythms. Never synthesize pitches.
            for raw in rawResults{
                if let score=try? NativeKernScore.parse(raw,recovery:true){candidates.append((score,true))}
            }
            func quality(_ c:(SheetTicks,Bool))->Double{
                let bars=max(1,c.0.barStarts.count-1)
                let onsets=Set(c.0.notes.map(\.start)).count
                let barPenalty=expectedBars>0 ? Double(abs(bars-expectedBars))*12:0
                let countPenalty=expectedOnsets>0 ? Double(abs(onsets-expectedOnsets))*0.4:0
                return (satisfactory(c.0) ? 100:0)-barPenalty-countPenalty-Double(Set(c.0.warnings).count)*3-(c.1 ? 4:0)+Double(min(40,onsets))*0.25
            }
            if let best=candidates.filter({satisfactory($0.0)}).max(by:{quality($0)<quality($1)}),best.0.notes.count>=2 {
                var score=best.0
                if best.1{score.warnings.append("Some musical voice structure needed recovery; check note timing.")}
                if !satisfactory(score){score.warnings.append("The visual note or measure count was uncertain; the lesson may be incomplete.")}
                return score
            }
            throw SheetReadError.message(label+": "+lastIssue)
        }
        var full=SheetTicks(),recognizedSystems=0,markedTempo=0,pedalPairs=0,missed=[String](),vectorPages=0
        for page in 0..<count {
            if cancel(){throw CancellationError()}
            let pageLabel="Page \(page+1) of \(count)"
            progress("Reading sheet · "+pageLabel)
            var embeddedHeadCount=0
            if let pdf,let p=pdf.page(at:page+1){
                do{
                    progress("Reading embedded notation · "+pageLabel)
                    let drawing=try VectorPDFSource.extract(p,cancel:cancel)
                    embeddedHeadCount=drawing.glyphs.filter{(0xE0A2...0xE0A4).contains($0.code)}.count
                    let previous=full.writtenMeter.map{($0.numerator,$0.denominator)}
                    var score=try NativeVectorScore.parse(drawing,pageWidth:Double(p.getBoxRect(.cropBox).width),previousMeter:previous,cancel:cancel)
                    // Explicit numerical tempo is still read locally from the
                    // page. No pitch or rhythm may be altered by text OCR.
                    if let image=try? rasterize(p){
                        let marks=readMarkings(image:image,system:nil,barlines:[],score:&score)
                        markedTempo+=marks.0
                    }
                    pedalPairs+=score.pedals.count/2
                    full.append(score);recognizedSystems+=1;vectorPages+=1
                    continue
                }catch is CancellationError{throw CancellationError()}
                catch{progress("Reading printed notation · "+pageLabel)}
            }
            let image:CGImage
            if let pdf,let p=pdf.page(at:page+1){image=try rasterize(p)}
            else if isPDF{throw SheetReadError.message("PDF page \(page+1) could not be opened.")}
            else{image=try photo(url)}
            let raster=try SheetRaster(image)
            let systems=raster.systems()
            var pageScore=SheetTicks(),pageMissed=[String](),pageTempos=0,pagePedals=0
            if !systems.isEmpty{
                for (i,system) in systems.enumerated(){
                    if cancel(){throw CancellationError()}
                    let label="Page \(page+1)/\(count) · system \(i+1)/\(systems.count)"
                    progress("Reading "+label)
                    guard let cropped=raster.image(crop:system) else{pageMissed.append(label);continue}
                    let bars=raster.barlines(for:system)
                    let local=try SheetRaster(cropped)
                    let columns=local.noteColumns(system:system,barlines:bars)
                    let expectedOnsets=columns.reduce(0){$0+$1.count}
                    do{
                        let expectedBars=max(0,bars.count-1)
                        var score:SheetTicks
                        // The dedicated per-staff model has a much smaller
                        // decode limit and reads realistic engraving better.
                        // Native SMT++ is retained automatically when the
                        // two-staff result disagrees with visible measures.
                        do {
                            score=try recognizePair(raster,system:system,expectedBars:expectedBars,expectedOnsets:expectedOnsets,label:label)
                            score.warnings.append("Staff-model reading: verify ties and complex repeat signs against the source.")
                        }catch is CancellationError{throw CancellationError()}
                        catch{
                            progress(label+" · trying full-system notation model")
                            score=try recognize(cropped,system:true,expectedBars:expectedBars,expectedOnsets:expectedOnsets,label:label)
                        }
                        if bars.count>=2 && abs(bars.count-score.barStarts.count)>1{score.warnings.append("Visible measure count and recognized measure count differ.")}
                        let marks=readMarkings(image:cropped,system:system,barlines:bars,score:&score)
                        pageTempos+=marks.0;pagePedals+=marks.1
                        pageScore.append(score)
                    }catch is CancellationError{throw CancellationError()}
                    catch{pageMissed.append(label+" ("+error.localizedDescription+")")}
                }
            }
            // A failed system no longer aborts the whole file. Retry the
            // complete page once; use it only if it is at least as complete
            // as the successfully decoded systems. Never append both copies.
            if systems.isEmpty || !pageMissed.isEmpty {
                progress("Retrying complete "+pageLabel)
                let expectedBars=systems.reduce(0){$0+max(0,raster.barlines(for:$1).count-1)}
                do{
                    var fallback=try recognize(image,system:false,expectedBars:expectedBars,expectedOnsets:0,label:pageLabel)
                    let count=readMarkings(image:image,system:nil,barlines:[],score:&fallback)
                    if pageScore.notes.isEmpty || (fallback.notes.count>=pageScore.notes.count &&
                        (expectedBars==0 || abs(fallback.barStarts.count-1-expectedBars)<=1)){
                        pageScore=fallback;pageTempos=count.0;pagePedals=count.1;pageMissed=[]
                        pageScore.warnings.append("Complete-page recognition used; check the score against the original.")
                    }
                }catch is CancellationError{throw CancellationError()}
                catch{if pageScore.notes.isEmpty{pageMissed.append(pageLabel+" ("+error.localizedDescription+")")}}
            }
            // The vector glyph count is independent evidence even when
            // the full vector rhythm parser cannot handle a complex score.
            // Never replace a real score with a visually impossible AI result.
            if embeddedHeadCount>=8 && (pageScore.notes.count>Int(Double(embeddedHeadCount)*1.25) ||
                                           pageScore.notes.count<max(3,embeddedHeadCount/2)){
                pageMissed.append(pageLabel+" (optical output disagreed with the embedded notehead count)")
                pageScore=SheetTicks()
            }
            if !pageScore.notes.isEmpty{
                full.append(pageScore);markedTempo+=pageTempos;pedalPairs+=pagePedals
                recognizedSystems+=max(1,systems.count-pageMissed.count)
            }
            missed+=pageMissed
        }
        guard !full.notes.isEmpty else{throw SheetReadError.message("No playable notation was recognized. "+(missed.first ?? "Try a clearer, upright printed piano score."))}
        if !missed.isEmpty{full.warnings.append("Some systems could not be read: "+missed.joined(separator:"; ")+". This is a partial lesson, not the complete score.")}
        if cancel(){throw CancellationError()}
        let lesson=try full.lesson(name:name)
        let status=(missed.isEmpty ? (vectorPages==count ? "Vector sheet read":"Sheet read"):"Partial sheet")+" · \(lesson.notes.count) notes · \(count) page\(count==1 ? "":"s")"
        var messages=[vectorPages==count ? "The embedded music symbols were read directly and the durations of both hands were checked against the written measures. No AI-generated note guesses were used. Review complex phrasing and performance markings." : "Optical recognition is a draft: check it against the original score. Common engraved pedal, dynamic and fermata shapes are checked separately when bar geometry is reliable. Complex notation, handwritten music and expression markings may still be missed."]
        if markedTempo==0 {messages.append("No explicit numerical tempo was confidently read; practice tempo defaults to 120 BPM.") }
        else{messages.append("\(markedTempo) numerical tempo marking\(markedTempo==1 ? "":"s") applied.")}
        if pedalPairs>0{messages.append("\(pedalPairs) paired pedal indication\(pedalPairs==1 ? "":"s") applied approximately to recognized note onsets.")}
        if !full.warnings.isEmpty{messages.append("\(Set(full.warnings).count) structural warning(s): "+Set(full.warnings).sorted().joined(separator:" "))}
        return NativeSheetResult(lesson:lesson,summary:status,warning:messages.joined(separator:"\n\n"))
    }
    private static func photo(_ url:URL)throws->CGImage{
        guard let source=CGImageSourceCreateWithURL(url as CFURL,nil),
              let image=CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:1800] as CFDictionary) else{
            throw SheetReadError.message("Could not open the selected image.")
        }
        // Correct obvious photographs of a page when Vision has identified
        // a document rectangle. Already-cropped screenshots are untouched.
        if image.height>image.width {
            let request=VNDetectDocumentSegmentationRequest()
            if (try? VNImageRequestHandler(cgImage:image,options:[:]).perform([request])) != nil,
               let box=request.results?.first,
               box.confidence>0.85,box.boundingBox.width>0.50,box.boundingBox.height>0.50,
               box.boundingBox.width*box.boundingBox.height<0.94 {
                let original=CIImage(cgImage:image),w=CGFloat(image.width),h=CGFloat(image.height)
                func v(_ p:CGPoint)->CIVector{CIVector(x:p.x*w,y:p.y*h)}
                let corrected=original.applyingFilter("CIPerspectiveCorrection",parameters:["inputTopLeft":v(box.topLeft),"inputTopRight":v(box.topRight),"inputBottomLeft":v(box.bottomLeft),"inputBottomRight":v(box.bottomRight)])
                if corrected.extent.width>=160,corrected.extent.height>=100,
                   let out=CIContext(options:[.cacheIntermediates:false]).createCGImage(corrected,from:corrected.extent){return out}
            }
        }
        return image
    }
    private static func rasterize(_ page:CGPDFPage)throws->CGImage{
        let box=page.getBoxRect(.cropBox)
        guard box.width>0,box.height>0 else{throw SheetReadError.message("PDF page has invalid dimensions.")}
        let rotated=abs(page.rotationAngle)%180==90
        let pw=rotated ? box.height:box.width,ph=rotated ? box.width:box.height
        let scale=min(1500/pw,2100/ph)
        let w=max(1,Int((pw*scale).rounded())),h=max(1,Int((ph*scale).rounded()))
        guard let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else{throw SheetReadError.message("Unable to render PDF page.")}
        let rect=CGRect(x:0,y:0,width:w,height:h)
        ctx.setFillColor(CGColor(gray:1,alpha:1));ctx.fill(rect)
        ctx.concatenate(page.getDrawingTransform(.cropBox,rect:rect,rotate:0,preserveAspectRatio:true));ctx.drawPDFPage(page)
        guard let image=ctx.makeImage() else{throw SheetReadError.message("Unable to render PDF page.")}
        return image
    }

    // Vision is a separate, on-device text recognition pass. It does not
    // claim to decode engraving glyphs that are absent from the AI vocabulary.
    // Only clear metronome numbers and paired literal pedal tokens are used.
    private static func readMarkings(image:CGImage,system:SheetRaster.System?,barlines:[Int],score:inout SheetTicks)->(Int,Int){
        let request=VNRecognizeTextRequest();request.recognitionLevel = .accurate;request.usesLanguageCorrection=false
        _ = try? VNImageRequestHandler(cgImage:image,options:[:]).perform([request])
        let regex=try! NSRegularExpression(pattern:#"(?:=\s*|\b(?:BPM)\s*[:=]?\s*)([0-9]{2,3})\b|\b([0-9]{2,3})\s*BPM\b"#,options:.caseInsensitive)
        let onsets=Array(Set(score.notes.map(\.start)+[0,score.length])).sorted()
        let bars=score.barStarts
        let reliableBars=barlines.count==bars.count && bars.count>=2
        let localRaster=try? SheetRaster(image)
        let noteX=system.flatMap{sys in localRaster.map{r in
            r.noteColumns(system:sys,barlines:barlines)
        }} ?? []
        func tickAt(_ x:Double)->Int?{
            guard reliableBars else{return nil}
            let xx=x*Double(image.width)
            guard let idx=(0..<(barlines.count-1)).first(where:{xx>=Double(barlines[$0])-4 && xx<=Double(barlines[$0+1])+4}) else{return nil}
            let candidates=onsets.filter{$0>=bars[idx] && $0<bars[idx+1]}
            if idx<noteX.count,!candidates.isEmpty {
                var columns=noteX[idx]
                // The first measure includes clef / key / time-signature
                // glyphs before the first note; only use the trailing columns
                // if there is a modest number of extra header components.
                if idx==0,columns.count>candidates.count,columns.count-candidates.count<=5{
                    columns=Array(columns.suffix(candidates.count))
                }
                if columns.count==candidates.count,let near=columns.indices.min(by:{abs(Double(columns[$0])-xx)<abs(Double(columns[$1])-xx)}){
                    return candidates[near]
                }
            }
            let frac=max(0,min(1,(xx-Double(barlines[idx]))/Double(max(1,barlines[idx+1]-barlines[idx]))))
            let guess=Double(bars[idx]) + frac*Double(bars[idx+1]-bars[idx])
            return onsets.filter{$0>=bars[idx] && $0<=bars[idx+1]}.min(by:{abs(Double($0)-guess)<abs(Double($1)-guess)})
        }
        var markings=[(Int,Double)](), pedals=[(Int,Bool)]()
        for observation in request.results ?? [] {
            guard let c=observation.topCandidates(1).first,c.confidence>=0.70 else{continue}
            let text=c.string.trimmingCharacters(in:.whitespacesAndNewlines),b=observation.boundingBox
            let x=Double(b.midX),y=1-Double(b.midY)
            let above=system.map{y<Double($0.staves[0].top-$0.top)/Double(image.height)+0.035} ?? (y<0.27)
            let below=system.map{y>Double($0.staves[1].bottom-$0.top)/Double(image.height)-0.02} ?? false
            if above,let m=regex.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)){
                let range=m.range(at:1).location != NSNotFound ? m.range(at:1):m.range(at:2)
                if let r=Range(range,in:text),let bpm=Double(text[r]),(20...300).contains(bpm),let t=(x<0.30 ? 0:tickAt(x)){
                    markings.append((t,bpm))
                }
            }
            if below,let t=tickAt(x), c.confidence>=0.85 {
                let lower=text.lowercased()
                if lower=="ped." || lower=="ped" || lower=="𝆮"{pedals.append((t,true))}
                if lower=="*" || lower=="𝆯" || lower=="senza ped."{pedals.append((t,false))}
            }
        }
        var dynamics=[(Int,Double)](), holds=Set<Int>()
        if let system,reliableBars,let raster=try? SheetRaster(image){
            for mark in SheetGlyphScanner.scan(raster,system:system) {
                guard let t=tickAt(mark.x) else{continue}
                switch mark.kind {
                case .pedalDown:pedals.append((t,true))
                case .pedalUp:pedals.append((t,false))
                case .dynamic(let velocity):dynamics.append((t,velocity))
                case .fermata:holds.insert(t)
                }
            }
        }
        for (t,bpm) in markings.sorted(by:{$0.0<$1.0}){score.tempos.append(NativeTempo(tick:t,bpm:bpm))}
        // Dynamics change the intensity of notes, never their pitches.
        let sortedDynamics=dynamics.sorted{$0.0<$1.0}
        for i in score.notes.indices {
            if let d=sortedDynamics.last(where:{$0.0<=score.notes[i].start}) {score.notes[i].velocity=d.1}
        }
        // Only explicitly matched fermata glyphs cause a hold. A fermata has
        // no exact duration in notation; use a restrained 1.5× practice hold.
        for tick in holds.sorted(){
            let end=onsets.first(where:{$0>tick}) ?? score.length
            if end>tick {
                let old=score.tempos.sorted{$0.tick<$1.tick}.last(where:{$0.tick<=tick})?.bpm ?? 120
                score.tempos.append(NativeTempo(tick:tick,bpm:old/1.5))
                if !score.tempos.contains(where:{$0.tick==end}){score.tempos.append(NativeTempo(tick:end,bpm:old))}
            }
        }
        var down:Int?,pairs=0
        for (t,state) in pedals.sorted(by:{$0.0<$1.0}) {
            if state{if down==nil{down=t}}
            else if let a=down,t>a{score.pedals.append(SheetTickPedal(tick:a,value:1));score.pedals.append(SheetTickPedal(tick:t,value:0));down=nil;pairs+=1}
        }
        return(markings.count,pairs)
    }
}

// Small supplemental SMuFL shape recognizer. It uses the bundled Bravura
// outline as an observation template, not a composer. Uncertain glyphs are
// ignored, and pedal activation requires a separately matched release.
private enum SheetGlyphScanner {
    enum Kind {case pedalDown,pedalUp,fermata,dynamic(Double)}
    struct Match {var x:Double;var kind:Kind}
    struct Box {
        var x0:Int,y0:Int,x1:Int,y1:Int
        var w:Int{x1-x0+1};var h:Int{y1-y0+1}
        func union(_ o:Box)->Box{Box(x0:min(x0,o.x0),y0:min(y0,o.y0),x1:max(x1,o.x1),y1:max(y1,o.y1))}
    }
    struct Template {var w:Double;var h:Double;var mask:[Bool];var kind:Kind}
    static func scan(_ raster:SheetRaster,system:SheetRaster.System)->[Match] {
        guard let fontURL=Bundle.main.url(forResource:"Bravura",withExtension:"otf",subdirectory:"NativeAssets/sheet"),
              let provider=CGDataProvider(url:fontURL as CFURL),let cg=CGFont(provider),
              let top=system.staves.first,let bottom=system.staves.last else{return []}
        let spacing=(top.spacing+bottom.spacing)/2
        let font=CTFontCreateWithGraphicsFont(cg,CGFloat(spacing*4),nil,nil)
        func templates(_ definitions:[(UInt16,Kind)])->[Template] {
            definitions.compactMap{cp,kind in
                var c=cp,g=CGGlyph(0);guard CTFontGetGlyphsForCharacters(font,&c,&g,1),let path=CTFontCreatePathForGlyph(font,g,nil) else{return nil}
                let b=path.boundingBoxOfPath
                guard b.width>2,b.height>2 else{return nil}
                let w=max(4,Int(ceil(b.width))),h=max(4,Int(ceil(b.height)))
                var bytes=[UInt8](repeating:255,count:w*h)
                let valid=bytes.withUnsafeMutableBytes{ptr->Bool in
                    guard let ctx=CGContext(data:ptr.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else{return false}
                    ctx.setFillColor(CGColor(gray:1,alpha:1));ctx.fill(CGRect(x:0,y:0,width:w,height:h));ctx.setFillColor(CGColor(gray:0,alpha:1));ctx.translateBy(x:-b.minX,y:-b.minY);ctx.addPath(path);ctx.fillPath();return true
                }
                return valid ? Template(w:b.width,h:b.height,mask:normalize(bytes,width:w,box:Box(x0:0,y0:0,x1:w-1,y1:h-1)),kind:kind):nil
            }
        }
        let pedalTemplates=templates([(0xE650,.pedalDown),(0xE655,.pedalUp)])
        let dynTemplates=templates([(0xE520,.dynamic(0.42)),(0xE52B,.dynamic(0.31)),(0xE52C,.dynamic(0.55)),(0xE52D,.dynamic(0.72)),(0xE522,.dynamic(0.84)),(0xE52F,.dynamic(0.94))])
        let above=templates([(0xE4C0,.fermata)]),below=templates([(0xE4C1,.fermata)])
        let t=top.top-system.top,b=bottom.bottom-system.top
        let bands:[(Int,Int,[Template])]=[
            (max(0,b+Int(spacing*0.35)),min(raster.height,b+Int(spacing*6)),pedalTemplates),
            (max(0,top.bottom-system.top+Int(spacing*0.3)),min(raster.height,bottom.top-system.top-Int(spacing*0.3)),dynTemplates),
            (max(0,t-Int(spacing*4)),max(0,t-Int(spacing*0.15)),above),
            (max(0,b+Int(spacing*0.3)),min(raster.height,b+Int(spacing*3)),below)
        ]
        var result=[Match]()
        for (y0,y1,ts) in bands where y1-y0>4 && !ts.isEmpty {
            let components=components(raster,y0:y0,y1:y1,spacing:spacing)
            var candidates=components
            // Fermata dot and arch, and some pedal letters, are disconnected.
            for i in components.indices {
                var merged=components[i],count=1
                for j in components.indices.dropFirst(i+1).prefix(5) {
                    let q=components[j]
                    if q.x0-merged.x1>Int(spacing*0.7){break}
                    let verticalGap=max(q.y0-merged.y1,merged.y0-q.y1)
                    if verticalGap>Int(spacing*0.7){continue}
                    merged=merged.union(q);count+=1
                    if merged.w<=Int(spacing*7),merged.h<=Int(spacing*4),count<=4 {candidates.append(merged)}
                }
            }
            var hits=[(Double,Box,Kind)]()
            for box in candidates {
                let mask=normalize(raster.pixels,width:raster.width,box:box)
                for template in ts {
                    guard abs(Double(box.w)/template.w-1)<0.38,abs(Double(box.h)/template.h-1)<0.38,
                          abs(log((Double(box.w)/Double(box.h))/(template.w/template.h)))<0.24 else{continue}
                    var both=0,union=0
                    for i in mask.indices{if mask[i] || template.mask[i]{union+=1};if mask[i] && template.mask[i]{both+=1}}
                    let score=Double(both)/Double(max(1,union))
                    let floor:Double
                    switch template.kind {
                    case .pedalDown:floor=0.65 // distinctive script; paired release required
                    case .pedalUp:floor=0.74
                    case .dynamic:floor=0.77
                    case .fermata:floor=0.82
                    }
                    if score>=floor{hits.append((score,box,template.kind))}
                }
            }
            var used=[Box]()
            for (_,box,kind) in hits.sorted(by:{$0.0>$1.0}) {
                if used.contains(where:{abs(($0.x0+$0.x1)-(box.x0+box.x1))<Int(spacing*2) && abs(($0.y0+$0.y1)-(box.y0+box.y1))<Int(spacing*2)}){continue}
                used.append(box)
                let x:Double
                switch kind{case .pedalDown:x=Double(box.x0);default:x=Double(box.x0+box.x1)/2}
                result.append(Match(x:x/Double(raster.width),kind:kind))
            }
        }
        return result
    }
    private static func normalize(_ pixels:[UInt8],width:Int,box:Box)->[Bool]{
        var result=[Bool]();result.reserveCapacity(32*24)
        for y in 0..<24 {for x in 0..<32{
            let xx=box.x0+min(box.w-1,Int((Double(x)+0.5)*Double(box.w)/32))
            let yy=box.y0+min(box.h-1,Int((Double(y)+0.5)*Double(box.h)/24))
            result.append(pixels[yy*width+xx]<160)
        }}
        return result
    }
    private static func components(_ r:SheetRaster,y0:Int,y1:Int,spacing:Double)->[Box]{
        let width=r.width,h=y1-y0
        guard h>0 else{return[]}
        var seen=[UInt8](repeating:0,count:width*h),result=[Box]()
        // Ignore the margin (clef, page number and braces). Use four-connected
        // components, then match the engraving outline with a strict threshold.
        for y in 0..<h {for x in max(1,width/16)..<max(2,width-width/30) {
            let i=y*width+x
            guard seen[i]==0,r.pixels[(y+y0)*width+x]<150 else{continue}
            var stack=[i],box=Box(x0:x,y0:y+y0,x1:x,y1:y+y0),area=0
            seen[i]=1
            while let index=stack.popLast(){
                area+=1;let xx=index%width,yy=index/width
                box.x0=min(box.x0,xx);box.x1=max(box.x1,xx);box.y0=min(box.y0,yy+y0);box.y1=max(box.y1,yy+y0)
                for (nx,ny) in [(xx-1,yy),(xx+1,yy),(xx,yy-1),(xx,yy+1)] where nx>=0 && nx<width && ny>=0 && ny<h{
                    let j=ny*width+nx
                    if seen[j]==0,r.pixels[(ny+y0)*width+nx]<150{seen[j]=1;stack.append(j)}
                }
            }
            if area>=3,box.w<=Int(spacing*7),box.h<=Int(spacing*4){result.append(box)}
        }}
        return result.sorted{$0.x0==$1.x0 ? $0.y0<$1.y0:$0.x0<$1.x0}
    }
}

