import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Foundation
func hex(_ text:UInt32)->CGColor{CGColor(red:CGFloat((text>>16)&255)/255,green:CGFloat((text>>8)&255)/255,blue:CGFloat(text&255)/255,alpha:1)}
let c=CGContext(data:nil,width:1024,height:1024,bitsPerComponent:8,bytesPerRow:4096,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
c.translateBy(x:0,y:1024);c.scaleBy(x:1,y:-1)
let tile=CGPath(roundedRect:CGRect(x:64,y:64,width:896,height:896),cornerWidth:216,cornerHeight:216,transform:nil)
c.saveGState();c.addPath(tile);c.clip()
let gradient=CGGradient(colorsSpace:CGColorSpaceCreateDeviceRGB(),colors:[hex(0x172746),hex(0x0a182d)] as CFArray,locations:[0,1])!
c.drawLinearGradient(gradient,start:CGPoint(x:100,y:100),end:CGPoint(x:924,y:924),options:[]);c.restoreGState()
c.addPath(CGPath(roundedRect:CGRect(x:68,y:68,width:888,height:888),cornerWidth:212,cornerHeight:212,transform:nil));c.setStrokeColor(hex(0x5abfe5).copy(alpha:0.26)!);c.setLineWidth(6);c.strokePath()
c.setLineCap(.round);c.setLineWidth(72);c.setStrokeColor(hex(0xa0e5ff));c.move(to:CGPoint(x:624,y:624));c.addLine(to:CGPoint(x:787,y:787));c.strokePath()
let circle=CGRect(x:257,y:257,width:408,height:408);c.setFillColor(hex(0x10213a));c.fillEllipse(in:circle);c.setStrokeColor(hex(0xa0e5ff));c.setLineWidth(46);c.strokeEllipse(in:circle)
for (x,y,h,color) in [(361,459,100,0x4ac7e8),(433,412,147,0x61daf2),(505,355,204,0xa0e5ff)]{
 c.setFillColor(hex(UInt32(color)));c.addPath(CGPath(roundedRect:CGRect(x:x,y:y,width:56,height:h),cornerWidth:15,cornerHeight:15,transform:nil));c.fillPath()
}
let path=URL(fileURLWithPath:CommandLine.arguments.count>1 ? CommandLine.arguments[1]:"assets/logo.png")
let dest=CGImageDestinationCreateWithURL(path as CFURL,UTType.png.identifier as CFString,1,nil)!
CGImageDestinationAddImage(dest,c.makeImage()!,nil)
precondition(CGImageDestinationFinalize(dest))
