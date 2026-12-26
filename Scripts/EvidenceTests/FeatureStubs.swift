import Foundation
enum StudioError:Error {case message(String)}
func bounded<T:Comparable>(_ v:T,_ lo:T,_ hi:T)->T { max(lo,min(hi,v)) }
struct DetectedNote:Equatable {var pitch:Int;var start:Double;var duration:Double;var amplitude:Double;var confidence:Double=1;var voice:Int=1;var end:Double{start+duration}}
func floatData(_ a:[Float])->Data{a.withUnsafeBytes{Data($0)}}
func floats(_ data:Data)->[Float]{[]}
func assetURL(_ path:String)throws->URL{URL(fileURLWithPath:path)}
extension Array where Element==Float {func window(_ s:Int,_ n:Int)->[Float]{[]}}
final class DettatoRunner {
 static func hasEvidenceBudget()->Bool{true}
 init(modelPath:String)throws{}
 func hidden(pcm:Data,spans:Data,weights:Data)throws->Data{Data()}
 func repair(inputs:[Data],noteCount:Int)throws->Data{Data()}
}


struct PitchProbe {func tone(_ pitch:Int,_ time:Double,_ harmonic:Int=1)->Double{0.01}}
