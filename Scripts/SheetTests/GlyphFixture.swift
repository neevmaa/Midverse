import Foundation
import CoreGraphics
import CoreText
import ImageIO
let w=1000,h=780
let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.setFillColor(CGColor(gray:1,alpha:1));ctx.fill(CGRect(x:0,y:0,width:w,height:h));ctx.setStrokeColor(CGColor(gray:0,alpha:1));ctx.setFillColor(CGColor(gray:0,alpha:1))
let data=CGDataProvider(url:URL(fileURLWithPath:CommandLine.arguments[1]) as CFURL)!,cgfont=CGFont(data)!,font=CTFontCreateWithGraphicsFont(cgfont,56,nil,nil)
func line(_ x:CGFloat,_ y:CGFloat,_ x2:CGFloat,_ y2:CGFloat,_ width:CGFloat=1.4){ctx.setLineWidth(width);ctx.move(to:CGPoint(x:x,y:y));ctx.addLine(to:CGPoint(x:x2,y:y2));ctx.strokePath()}
func glyph(_ cp:UInt16,_ x:CGFloat,_ y:CGFloat){var c=cp,g=CGGlyph(0);CTFontGetGlyphsForCharacters(font,&c,&g,1);var point=CGPoint(x:x,y:y);CTFontDrawGlyphs(font,&g,&point,1,ctx)}
func note(_ x:CGFloat,_ y:CGFloat,_ stem:Bool=true){glyph(0xE0A4,x,y);if stem{line(x+15,y,x+15,y+42,1.8)}}
for y in [CGFloat(625),CGFloat(455),CGFloat(255),CGFloat(85)]{for k in 0..<5{line(90,y+CGFloat(k*14),920,y+CGFloat(k*14))};glyph(y==625 || y==255 ? 0xE050:0xE062,102,y+14);glyph(0xE084,155,y+42);glyph(0xE084,155,y+14)}
for y in [CGFloat(625),CGFloat(255)] {line(90,y+56,90,y-170);line(545,y+56,545,y-170);line(920,y+56,920,y-170,2.5)}
for (i,y) in [CGFloat(625),632,639,653,646,639,632,625].enumerated(){let x=CGFloat([218,300,385,468,585,670,755,840][i]);note(x,y)}
for (i,y) in [CGFloat(455),469,483,476,455,469,483,476].enumerated(){note(CGFloat([218,300,385,468,585,670,755,840][i]),y)}
for (i,y) in [CGFloat(255),262,269,283,276,269,262,255].enumerated(){note(CGFloat([218,300,385,468,585,670,755,840][i]),y)}
for (i,y) in [CGFloat(85),99,113,106,85,99,113,106].enumerated(){note(CGFloat([218,300,385,468,585,670,755,840][i]),y)}
glyph(0xE650,218,410);glyph(0xE655,468,410);glyph(0xE52D,218,540);glyph(0xE4C0,468,701)
let img=ctx.makeImage()!,dest=CGImageDestinationCreateWithURL(URL(fileURLWithPath:CommandLine.arguments[2]) as CFURL,"public.png" as CFString,1,nil)!;CGImageDestinationAddImage(dest,img,nil);CGImageDestinationFinalize(dest)
