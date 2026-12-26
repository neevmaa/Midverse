import Foundation
import AVFoundation
import Accelerate

enum StudioError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}
func bounded<T: Comparable>(_ v:T,_ low:T,_ high:T)->T{max(low,min(high,v))}
func floatData(_ values:[Float])->Data{values.withUnsafeBytes{Data($0)}}
func floats(_ data:Data)->[Float]{
    let count=data.count/MemoryLayout<Float>.size
    var out=[Float](repeating:0,count:count)
    _ = out.withUnsafeMutableBytes{data.copyBytes(to:$0)}
    return out
}
func assetURL(_ relative:String)throws->URL{
    guard let root=Bundle.main.resourceURL else{throw StudioError.message("Native model resources unavailable.")}
    let url=root.appendingPathComponent("NativeAssets").appendingPathComponent(relative)
    guard FileManager.default.fileExists(atPath:url.path) else {throw StudioError.message("Missing local asset: "+relative)}
    return url
}
func nativeTensor(_ model:NativeTensorRunner,_ input:[Float],_ shape:[Int])throws->[String:[Float]]{
    let outputs=try model.run(input:floatData(input),shape:shape.map{NSNumber(value:$0)})
    return outputs.mapValues(floats)
}
struct PCMClip {
    let sampleRate:Double
    var channels:[[Float]]
    var length:Int{channels.first?.count ?? 0}
    var duration:Double{Double(length)/sampleRate}
    var mono:[Float]{
        guard channels.count>1 else{return channels.first ?? []}
        var out=[Float](repeating:0,count:length)
        for i in 0..<length{out[i]=(channels[0][i]+channels[1][i])*0.5}
        return out
    }
    func stereo()->PCMClip{
        if channels.count==1{return PCMClip(sampleRate:sampleRate,channels:[channels[0],channels[0]])}
        return PCMClip(sampleRate:sampleRate,channels:Array(channels.prefix(2)))
    }
    func wavePeaks(count:Int=160)->[Double]{
        guard length>0 else{return []}
        var peaks=[Double](repeating:0,count:count)
        for j in 0..<count{
            let a=j*length/count,b=min(length,(j+1)*length/count+1),step=max(1,(b-a)/240)
            if b>a{for channel in channels{for i in stride(from:a,to:b,by:step){peaks[j]=max(peaks[j],Double(abs(channel[i])))}}}
        }
        let maxPeak=max(0.02,peaks.max() ?? 0);return peaks.map{$0/maxPeak}
    }
    func resampled(_ rate:Double,mono:Bool=false)throws->PCMClip{
        let source=mono ? [self.mono] : channels
        guard !source.isEmpty,length>0 else{throw StudioError.message("No audio samples.")}
        if rate==sampleRate{return PCMClip(sampleRate:rate,channels:source)}
        guard let inputFormat=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:sampleRate,channels:AVAudioChannelCount(source.count),interleaved:false),
              let outputFormat=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:rate,channels:AVAudioChannelCount(source.count),interleaved:false),
              let buffer=AVAudioPCMBuffer(pcmFormat:inputFormat,frameCapacity:AVAudioFrameCount(length)),
              let out=AVAudioPCMBuffer(pcmFormat:outputFormat,frameCapacity:AVAudioFrameCount(ceil(Double(length)*rate/sampleRate)+256)),
              let converter=AVAudioConverter(from:inputFormat,to:outputFormat),let ptr=buffer.floatChannelData else{throw StudioError.message("Unable to prepare native audio converter.")}
        buffer.frameLength=AVAudioFrameCount(length)
        for c in source.indices{source[c].withUnsafeBufferPointer{ptr[c].update(from:$0.baseAddress!,count:length)}}
        converter.sampleRateConverterQuality=AVAudioQuality.max.rawValue
        var supplied=false,error:NSError?
        let status=converter.convert(to:out,error:&error){_,flag in
            if supplied{flag.pointee = .endOfStream;return nil}
            supplied=true;flag.pointee = .haveData;return buffer
        }
        if status == .error{throw error ?? StudioError.message("Native resampling failed.")}
        guard let p=out.floatChannelData,out.frameLength>0 else{throw StudioError.message("Native resampler returned no audio.")}
        let wanted=max(1,Int(ceil(Double(length)*rate/sampleRate)))
        var result:[[Float]]=[]
        for c in source.indices{
            var arr=Array(UnsafeBufferPointer(start:p[c],count:min(wanted,Int(out.frameLength))))
            if arr.count<wanted{arr.append(contentsOf:repeatElement(0,count:wanted-arr.count))}
            result.append(arr)
        }
        return PCMClip(sampleRate:rate,channels:result)
    }
    static func read(_ url:URL,start:Double=0,end:Double?=nil)throws->PCMClip{
        let file=try AVAudioFile(forReading:url,commonFormat:.pcmFormatFloat32,interleaved:false)
        let sr=file.processingFormat.sampleRate
        let a=bounded(Int64((start*sr).rounded()),0,max(0,file.length-1))
        let b=bounded(Int64(((end ?? Double(file.length)/sr)*sr).rounded()),a+1,file.length)
        guard b>a else{throw StudioError.message("Selected audio is empty.")}
        guard b-a<=Int64(UInt32.max),let buffer=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(b-a)) else{throw StudioError.message("Selected audio is too long.")}
        file.framePosition=a;try file.read(into:buffer,frameCount:AVAudioFrameCount(b-a))
        guard let ptr=buffer.floatChannelData,buffer.frameLength>0 else{throw StudioError.message("No decoded audio.")}
        let ch=min(2,Int(file.processingFormat.channelCount))
        return PCMClip(sampleRate:sr,channels:(0..<ch).map{Array(UnsafeBufferPointer(start:ptr[$0],count:Int(buffer.frameLength)))})
    }
    func writeWAV(_ url:URL)throws{
        guard !channels.isEmpty,length>0,
              let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:sampleRate,channels:AVAudioChannelCount(channels.count),interleaved:false),
              let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(length)),
              let p=buffer.floatChannelData else{throw StudioError.message("Unable to save selected audio.")}
        buffer.frameLength=AVAudioFrameCount(length)
        for c in channels.indices{channels[c].withUnsafeBufferPointer{p[c].update(from:$0.baseAddress!,count:length)}}
        let settings:[String:Any]=[AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:sampleRate,AVNumberOfChannelsKey:channels.count,AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false]
        let file=try AVAudioFile(forWriting:url,settings:settings,commonFormat:.pcmFormatFloat32,interleaved:false)
        try file.write(from:buffer)
    }
}
final class NativeFFT {
    let count:Int
    private let forward:vDSP_DFT_Setup
    private let inverse:vDSP_DFT_Setup
    private var zeros:[Float],real:[Float],imag:[Float]
    init(_ count:Int)throws{
        self.count=count
        guard let f=vDSP_DFT_zop_CreateSetup(nil,vDSP_Length(count),.FORWARD) else{throw StudioError.message("Native FFT unavailable for \(count) samples.")}
        guard let inv=vDSP_DFT_zop_CreateSetup(nil,vDSP_Length(count),.INVERSE) else{vDSP_DFT_DestroySetup(f);throw StudioError.message("Native inverse FFT unavailable.")}
        forward=f;inverse=inv;zeros=[Float](repeating:0,count:count);real=zeros;imag=zeros
    }
    deinit{vDSP_DFT_DestroySetup(forward);vDSP_DFT_DestroySetup(inverse)}
    func transform(_ input:[Float])->(real:[Float],imag:[Float]){
        vDSP_DFT_Execute(forward,input,zeros,&real,&imag)
        return (real,imag)
    }
    func invert(_ r:[Float],_ i:[Float])->[Float]{
        vDSP_DFT_Execute(inverse,r,i,&real,&imag)
        var scalar=1/Float(count),out=[Float](repeating:0,count:count)
        vDSP_vsmul(real,1,&scalar,&out,1,vDSP_Length(count))
        return out
    }
}
extension Array where Element==Float {
    func window(_ start:Int,_ size:Int)->[Float]{
        var block=[Float](repeating:0,count:size)
        let a=Swift.max(start,0),b=Swift.min(count,start+size)
        if a<b{block.replaceSubrange((a-start)..<(b-start),with:self[a..<b])}
        return block
    }
}
struct NativeMDXSeparator {
    // Same UVR-MDX-NET-Voc_FT weights, STFT, overlap and compensation as 2.0.
    static func separate(_ clip:PCMClip,cancel:()->Bool,progress:(String)->Void)throws->PCMClip{
        let input=try clip.resampled(44100).stereo()
        let length=input.length
        guard length>0 else{throw StudioError.message("No selected audio.")}
        let model=try NativeTensorRunner(modelPath:assetURL("separator/vocals.onnx").path)
        let fftSize=7680,hop=1024,dimF=3072,dimT=256,trim=3840,chunk=1024*255
        let gen=chunk-2*trim,paddedSize=trim+length+gen+trim-length%gen
        let fft=try NativeFFT(fftSize)
        let window=(0..<fftSize).map{Float(0.5*(1-cos(2*Double.pi*Double($0)/Double(fftSize))))}
        let overlapWindow=(0..<chunk).map{Float(0.5*(1-cos(2*Double.pi*Double($0)/Double(chunk-1))))}
        var peak:Float=0
        for channel in input.channels{var p:Float=0;vDSP_maxmgv(channel,1,&p,vDSP_Length(channel.count));peak=max(peak,p)}
        let normal:Float=peak>0.9 ? 0.9/peak : peak>0 && peak<0.6 ? 0.6/peak : 1
        var padded=[[Float]](repeating:[Float](repeating:0,count:paddedSize),count:2)
        for c in 0..<2{for i in 0..<length{padded[c][i+trim]=input.channels[c][i]*normal}}
        let step=chunk*3/4,last=max(0,paddedSize-chunk)
        var starts=Array(stride(from:0,through:last,by:step))
        if starts.isEmpty{starts=[0]}
        if (starts.last ?? 0)+chunk<length+2*trim && starts.last != last{starts.append(last)}
        guard (starts.last ?? 0)+chunk>=length+trim else{throw StudioError.message("Incomplete separation window coverage.")}
        let centered=(dimT-1)*hop+fftSize
        var env=[Float](repeating:1e-8,count:centered)
        for t in 0..<dimT{let at=t*hop;for j in 0..<fftSize{env[at+j]+=window[j]*window[j]}}
        var sum=[[Float]](repeating:[Float](repeating:0,count:paddedSize),count:2),weight=[Float](repeating:0,count:paddedSize)
        for (idx,start) in starts.enumerated(){
            if cancel(){throw CancellationError()}
            progress("Removing vocals · segment \(idx+1) of \(starts.count)")
            try autoreleasepool {
                var spec=[Float](repeating:0,count:4*dimF*dimT)
                for ch in 0..<2{
                    let x=Array(padded[ch][start..<start+chunk])
                    var reflect=[Float](repeating:0,count:chunk+2*trim)
                    for i in 0..<trim{reflect[i]=x[trim-i];reflect[trim+chunk+i]=x[chunk-2-i]}
                    reflect.replaceSubrange(trim..<trim+chunk,with:x)
                    var frame=[Float](repeating:0,count:fftSize)
                    for t in 0..<dimT{
                        if t%32==0 && cancel(){throw CancellationError()}
                        let a=t*hop;for j in 0..<fftSize{frame[j]=reflect[a+j]*window[j]}
                        let bins=fft.transform(frame)
                        for f in 3..<dimF{
                            spec[(ch*2*dimF+f)*dimT+t]=bins.real[f]
                            spec[((ch*2+1)*dimF+f)*dimT+t]=bins.imag[f]
                        }
                    }
                }
                let out=try nativeTensor(model,spec,[1,4,dimF,dimT])
                guard let predicted=out.values.first(where:{$0.count==4*dimF*dimT}) else{throw StudioError.message("Unexpected vocal model output.")}
                for ch in 0..<2{
                    var rec=[Float](repeating:0,count:centered)
                    var r=[Float](repeating:0,count:fftSize),i=r
                    for t in 0..<dimT{
                        r[0]=predicted[(ch*2*dimF)*dimT+t];i[0]=0
                        for f in 1..<dimF{
                            let pr=predicted[(ch*2*dimF+f)*dimT+t],pi=predicted[((ch*2+1)*dimF+f)*dimT+t]
                            r[f]=pr;i[f]=pi;r[fftSize-f]=pr;i[fftSize-f] = -pi
                        }
                        let inverse=fft.invert(r,i),a=t*hop
                        for j in 0..<fftSize{rec[a+j]+=inverse[j]*window[j]}
                    }
                    for j in 0..<chunk{sum[ch][start+j]+=rec[trim+j]/env[trim+j]*overlapWindow[j]}
                }
                for j in 0..<chunk{weight[start+j]+=overlapWindow[j]}
            }
        }
        var result=[[Float]](repeating:[Float](repeating:0,count:length),count:2)
        var outPeak:Float=0
        for c in 0..<2{for j in 0..<length{
            let at=j+trim;guard weight[at]>0 else{throw StudioError.message("Vocal removal did not cover the selected range.")}
            let vocal=sum[c][at]/(weight[at]+1e-8)*peak
            let v=padded[c][at]-1.021*vocal;result[c][j]=v;outPeak=max(outPeak,abs(v))
        }}
        let scale:Float=outPeak>0.9 ? 0.9/outPeak : outPeak>0 && outPeak<0.6 ? 0.6/outPeak : 1
        for c in 0..<2{for j in 0..<length{result[c][j]*=scale}}
        return PCMClip(sampleRate:44100,channels:result)
    }
}
