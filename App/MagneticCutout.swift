// SPDX-License-Identifier: MIT
import Foundation
import CoreGraphics
import CoreImage
import CoreVideo
import EditingCore
@preconcurrency import Vision

/// One Vision pass per upright, bounded photo. Keep the handler paired with
/// its observation and serialize matte generation when taps arrive quickly.
actor MagneticCutout {
    private let handler: VNImageRequestHandler
    private let observation: VNInstanceMaskObservation
    private let width: Int
    private let height: Int
    nonisolated let instanceCount: Int

    private enum Issue: LocalizedError {
        case unavailable, noSubjects, missed, invalidMask

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "This device couldn’t analyze the photo locally. Try another image."
            case .noSubjects:
                return "No subject found. Try a photo with a clearer foreground."
            case .missed:
                return "No subject here. Tap closer to the center of the subject."
            case .invalidMask:
                return "Couldn’t create a cutout from this photo. Try a different subject."
            }
        }
    }

    init(image: CGImage) async throws {
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        do {
            try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                try autoreleasepool { try handler.perform([request]) }
            }, onCancel: { request.cancel() })
        } catch {
            try Task.checkCancellation()
            throw Issue.unavailable
        }
        try Task.checkCancellation()
        guard let result = request.results?.first, !result.allInstances.isEmpty else {
            throw Issue.noSubjects
        }
        self.handler = handler
        observation = result
        width = image.width
        height = image.height
        instanceCount = result.allInstances.count
    }

    /// Points use the full image's normalized top-left coordinate system.
    /// Nil selects every foreground instance, never the background.
    func mask(at point: CGPoint?) throws -> CIImage {
        try mask(at: point.map { [$0] } ?? [])
    }

    /// Combine multiple selections before refining edges, preserving soft
    /// coverage around hair and thin outlines at the input photo resolution.
    func mask(at points: [CGPoint]) throws -> CIImage {
        try Task.checkCancellation()
        let selected = try Self.instances(at: points, labels: observation.instanceMask,
                                          all: observation.allInstances)
        return try renderInstances(selected)
    }

    /// The video adapter uses the same Vision request/handler pair and
    /// generates a bounded association grid. Numeric labels never cross
    /// frame boundaries as identity.
    func associationGrid() throws -> SubjectLabelGrid {
        let buffer=observation.instanceMask
        guard CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(buffer,.readOnly)==kCVReturnSuccess else{throw Issue.invalidMask}
        defer {CVPixelBufferUnlockBaseAddress(buffer,.readOnly)}
        let w=CVPixelBufferGetWidth(buffer),h=CVPixelBufferGetHeight(buffer),stride=CVPixelBufferGetBytesPerRow(buffer)
        guard w>0,h>0,stride>=w,let base=CVPixelBufferGetBaseAddress(buffer) else{throw Issue.invalidMask}
        let scale=min(1,Double(SubjectLabelGrid.maximumDimension)/Double(max(w,h)))
        let gw=max(1,Int((Double(w)*scale).rounded())),gh=max(1,Int((Double(h)*scale).rounded()))
        let bytes=base.assumingMemoryBound(to:UInt8.self)
        var labels=[UInt8]();labels.reserveCapacity(gw*gh)
        for y in 0..<gh {
            for x in 0..<gw {
                let col=min(w-1,Int((Double(x)+0.5)*Double(w)/Double(gw)))
                let row=min(h-1,Int((Double(y)+0.5)*Double(h)/Double(gh)))
                let label=bytes[row*stride+col]
                labels.append(observation.allInstances.contains(Int(label)) ? label : 0)
            }
        }
        guard let grid=SubjectLabelGrid(width:gw,height:gh,labels:labels) else{throw Issue.invalidMask}
        return grid
    }

    func mask(forFrameLabel label:UInt8)throws->CIImage {
        guard label>0,observation.allInstances.contains(Int(label)) else{throw Issue.missed}
        return try renderInstances(IndexSet(integer:Int(label)))
    }

    private func renderInstances(_ selected:IndexSet)throws->CIImage {
        let buffer: CVPixelBuffer
        do {
            buffer = try autoreleasepool {
                try observation.generateScaledMaskForImage(forInstances: selected, from: handler)
            }
        } catch {
            try Task.checkCancellation()
            throw Issue.invalidMask
        }
        try Task.checkCancellation()
        guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height
        else { throw Issue.invalidMask }
        // The channel is coverage, so preserve linear values through Core Image.
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    }

    private static func instances(at points: [CGPoint], labels: CVPixelBuffer,
                                  all: IndexSet) throws -> IndexSet {
        guard !all.isEmpty else { throw Issue.noSubjects }
        if points.isEmpty { return all }

        // Vision's instance map is a padded grid of 8-bit labels, with zero
        // reserved for background. It is distinct from the soft output matte.
        let w = CVPixelBufferGetWidth(labels), h = CVPixelBufferGetHeight(labels)
        let stride = CVPixelBufferGetBytesPerRow(labels)
        guard CVPixelBufferGetPixelFormatType(labels) == kCVPixelFormatType_OneComponent8,
              w > 0, h > 0, stride >= w,
              CVPixelBufferLockBaseAddress(labels, .readOnly) == kCVReturnSuccess
        else { throw Issue.invalidMask }
        defer { CVPixelBufferUnlockBaseAddress(labels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(labels) else { throw Issue.invalidMask }
        let bytes = base.assumingMemoryBound(to: UInt8.self)

        // Magnetize only near a contour. A distant background tap should
        // leave the previous selection intact instead of picking all subjects.
        let radius = min(32, min(w, h) / 50)
        var selected = IndexSet()
        for point in points {
            try Task.checkCancellation()
            guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x),
                  (0...1).contains(point.y) else { throw Issue.missed }
            let x = min(w - 1, Int(point.x * CGFloat(w)))
            let y = min(h - 1, Int(point.y * CGFloat(h)))
            var label = Int(bytes[y * stride + x])
            if label == 0 {
                var best = radius * radius + 1
                for row in max(0, y - radius)...min(h - 1, y + radius) {
                    for column in max(0, x - radius)...min(w - 1, x + radius) {
                        let dx = x - column, dy = y - row
                        let distance = dx * dx + dy * dy
                        let candidate = Int(bytes[row * stride + column])
                        if distance < best, candidate > 0, all.contains(candidate) {
                            label = candidate
                            best = distance
                        }
                    }
                }
            }
            guard label > 0, all.contains(label) else { throw Issue.missed }
            selected.insert(label)
        }
        return selected
    }
}

#if DEBUG
extension MagneticCutout {
    /// Deterministic simulator witness for the same lookup used on a device.
    /// It does not claim that a simulator runs Vision's segmentation model.
    static func qualify() throws -> String {
        let w = 113, h = 101
        var buffer: CVPixelBuffer?
        let alignment = [kCVPixelBufferBytesPerRowAlignmentKey: 64] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_OneComponent8,
                                  alignment, &buffer) == kCVReturnSuccess,
              let labels = buffer, CVPixelBufferLockBaseAddress(labels, []) == kCVReturnSuccess
        else { throw Issue.invalidMask }
        do {
            defer { CVPixelBufferUnlockBaseAddress(labels, []) }
            guard let base = CVPixelBufferGetBaseAddress(labels) else { throw Issue.invalidMask }
            let stride = CVPixelBufferGetBytesPerRow(labels)
            let bytes = base.initializeMemory(as: UInt8.self, repeating: 0, count: h * stride)
            bytes[0] = 3
            bytes[2] = 7
            bytes[(h - 1) * stride + (w - 1)] = 9
        }
        let all: IndexSet = [3, 7, 9]
        let end = CGPoint(x: 1, y: 1)
        let near = CGPoint(x: 3.5 / CGFloat(w), y: 0)
        guard try instances(at: [], labels: labels, all: all) == all,
              try instances(at: [near], labels: labels, all: all) == [7],
              try instances(at: [.zero, end, end], labels: labels, all: all) == [3, 9]
        else { throw Issue.invalidMask }
        for point in [CGPoint(x: 0.5, y: 0.5), CGPoint(x: -0.1, y: 0),
                      CGPoint(x: CGFloat.nan, y: 1)] {
            do {
                _ = try instances(at: [end, point], labels: labels, all: all)
                throw Issue.invalidMask
            } catch Issue.missed {}
        }
        return "Magnetic cutout: padded labels, edge snap, multi-select and background misses verified."
    }
}
#endif
