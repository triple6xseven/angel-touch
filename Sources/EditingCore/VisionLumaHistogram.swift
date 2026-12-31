// SPDX-License-Identifier: MIT

/// Display-only luma occupancy for the fixed, bounded SDR RGBA sample.
/// Alpha is an admission condition, not a luminance measurement. Distinguish
/// unknown data from a valid sample with no fully opaque pixels.
public enum VisionLumaHistogram: Equatable, Sendable {
    public static let columns = 128
    public static let rows = 72
    public static let levels = 64
    public static let byteCount = columns * rows * 4

    case unavailable
    case noOpaquePixels
    case measured(bins: [UInt16], opaquePixels: Int)

    public static func measure(rgba: [UInt8]) -> Self {
        VisionSDRSampleScopes.measure(rgba:rgba).luma
    }
}

/// Exact RGB code-value distributions from the same opaque SDR sample.
/// A global histogram, not a spatial parade or HDR signal meter.
public struct VisionRGBHistogram: Equatable, Sendable {
    public let red, green, blue: [UInt16]
    public let opaquePixels: Int
    public var maximumBin: UInt16 { max(red.max() ?? 0,green.max() ?? 0,blue.max() ?? 0) }
}

public struct VisionSDRSampleScopes: Equatable, Sendable {
    public let luma: VisionLumaHistogram
    public let rgb: VisionRGBHistogram?

    public static func measure(rgba: [UInt8]) -> Self {
        let w=VisionLumaHistogram.columns,h=VisionLumaHistogram.rows,levels=VisionLumaHistogram.levels
        guard rgba.count == VisionLumaHistogram.byteCount else { return .init(luma:.unavailable,rgb:nil) }
        var result=[UInt16](repeating:0,count:w*levels)
        var red=[UInt16](repeating:0,count:256),green=red,blue=red
        var opaque=0
        for y in 0..<h {
            for x in 0..<w {
                let p=(y*w+x)*4
                guard rgba[p+3]==255 else { continue }
                let r=Int(rgba[p]),g=Int(rgba[p+1]),b=Int(rgba[p+2])
                let weighted=2126*r+7152*g+722*b
                let level=weighted*(levels-1)/2_550_000
                result[x*levels+level]+=1
                red[r]+=1;green[g]+=1;blue[b]+=1
                opaque+=1
            }
        }
        guard opaque>0 else { return .init(luma:.noOpaquePixels,rgb:nil) }
        return .init(luma:.measured(bins:result,opaquePixels:opaque),
                     rgb:VisionRGBHistogram(red:red,green:green,blue:blue,opaquePixels:opaque))
    }
}
