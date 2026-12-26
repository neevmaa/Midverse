import Foundation
@main struct Verify {
 static func main()throws {
    let fixture=try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))) as! [String:[Double]]
    func verify(_ name:String,_ values:[Float],tol:Double=0.00005){
      let ref=fixture[name]!
      precondition(values.count==ref.count)
      let delta=zip(values,ref).map{abs(Double($0.0)-$0.1)}.max() ?? 0
      print(name,"maximum error",delta)
      precondition(delta<tol)
    }
    let on:[Float]=[0.1,0.12,0.4,0.6],dur:[Float]=[0.2,0.1,0.3,0.25],pitch=[60,64,60,67]
    verify("ctx",NativeEvidence.context(on:on,dur:dur,pitch:pitch))
    verify("grid",NativeEvidence.grid(on:on),tol:0.001)
    var maps=[[Float]]()
    for h in 0..<6{
       var head=[Float]()
       for t in 0..<30{for p in 0..<88{head.append(Float((h+1)*10000+t*100+p)/100000)}}
       maps.append(head)
    }
    verify("map",NativeEvidence.mapFeatures(maps,NativeEvidence.Lane(a:3,b:12,p:40,voice:2)))
    let n=DetectedNote(pitch:60,start:0.2,duration:0.2,amplitude:0.7)
    let n2=DetectedNote(pitch:64,start:0.5,duration:0.1,amplitude:0.6)
    let proposals=[NativeEvidence.Proposal(pitch:60,voice:1,sourceStart:0.2,proposedStart:0.2,proposedEnd:0.56,keep:0.98),NativeEvidence.Proposal(pitch:64,voice:1,sourceStart:0.5,proposedStart:0.5,proposedEnd:0.9,keep:0.4),NativeEvidence.Proposal(pitch:72,voice:1,sourceStart:0.0,proposedStart:0.0,proposedEnd:0.5,keep:0.99)]
    let results=NativeEvidence.refine([n,n2],proposals,duration:2,probe:PitchProbe())
    precondition(results.count==2 && results[0].pitch==n.pitch && results[0].start==n.start && results[0].amplitude==n.amplitude && abs(results[0].end-0.56)<0.00001 && results[1]==n2)
    precondition(!NativeEvidence.acousticSupports(n,target:0.23,probe:PitchProbe()))
    print("Duration-only invariants and acoustic rejection passed")
 }
}

