import Foundation
let w=3840,h=2160
let cases=["plain","letterbox","mixedCorners","uniform","onePixel"]
func image(_ kind:String)->[UInt8] {
    var p=[UInt8](repeating:255,count:w*h*4)
    for y in 0..<h {for x in 0..<w {
        let c:(UInt8,UInt8,UInt8)
        switch kind {
        case "letterbox": c = (y<180 || y>=h-180) ? (0,0,0):(85,130,180)
        case "mixedCorners": c = (x<180 || x>=w-100) ? (0,0,0):(y<170 || y>=h-120) ? (255,255,255):(85,130,180)
        case "uniform": c=(0,0,0)
        case "onePixel": c=y==h-1 ? (0,0,0):(85,130,180)
        default: c=(UInt8(40+x%90),UInt8(50+y%80),180)
        }
        let i=(y*w+x)*4;p[i]=c.0;p[i+1]=c.1;p[i+2]=c.2
    }}
    return p
}
for kind in cases {
    let p=image(kind)
    var times=[Double]();var r:SmartCropResult?
    for i in 0..<21 {
        let t=DispatchTime.now().uptimeNanoseconds
        r=SmartCrop.detect(rgba:p,width:w,height:h,allowColoredBorders:true)
        let dt=Double(DispatchTime.now().uptimeNanoseconds-t)/1e6
        if i>0 {times.append(dt)}
    }
    let a=times.sorted(); let b=r!.rect!
    print("\(kind) \(b.x),\(b.y),\(b.width),\(b.height) p50=\(String(format:"%.3f",a[a.count/2])) p95=\(String(format:"%.3f",a[Int((Double(a.count)*0.95).rounded(.up))-1]))ms")
}
