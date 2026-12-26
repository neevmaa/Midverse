import Foundation
struct NativePedal:Equatable{var number:Int;var time:Double;var value:Double}
struct DetectedNote {var pitch:Int=0;var start:Double=0;var duration:Double=0;var amplitude:Double=0;var confidence:Double=1;var voice:Int=0}
enum StudioError:LocalizedError{case message(String);var errorDescription:String?{if case let .message(s)=self{return s};return nil}}
func median(_ x:[Double])->Double{let y=x.sorted();return y.isEmpty ? 0:y[y.count/2]}
func bounded(_ x:Double,_ a:Double,_ b:Double)->Double{min(b,max(a,x))}

func bounded(_ x:Int,_ a:Int,_ b:Int)->Int{min(b,max(a,x))}
