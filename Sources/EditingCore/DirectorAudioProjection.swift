// SPDX-License-Identifier: MIT
import Foundation

/// A high-resolution energy pass can serve the rhythm analyzer and coarse
/// ranking without a second PCM decode. Groups are five exact 20ms bins;
/// only completely observed groups become RMS. This is intentionally NOT
/// the legacy quarter-second cache semantics.
public enum DirectorAudioProjection {
    public static func coarse(from fine: [HighlightSample], durationTicks: Int64) -> [HighlightSample] {
        let scale = Int64(Project.timescale)
        let bin: Int64 = 12 // 20ms at 600Hz
        let group: Int64 = 60 // 100ms
        guard scale == 600, durationTicks > 0, durationTicks <= 300 * scale,
              fine.count <= 15_000 else { return [] }
        let count = Int((durationTicks + bin - 1) / bin)
        var values = [Double?](repeating: nil, count: count)
        var repeated = Set<Int>()
        for item in fine {
            guard item.time.isFinite, item.time >= 0, item.time < Double(durationTicks)/Double(scale),
                  let rms = item.audioRMS, rms.isFinite, (0...1).contains(rms),
                  item.sceneActivity == nil, item.textEvidence == nil else { continue }
            let scaled = item.time * Double(scale)
            let i = min(count-1, Int(scaled / Double(bin)))
            let left = Int64(i) * bin
            let expected = (Double(left) + Double(min(bin, durationTicks-left))/2) / Double(scale)
            guard abs(item.time-expected) <= 1e-8 else { continue }
            if values[i] != nil { repeated.insert(i) }
            values[i] = rms
        }
        var result: [HighlightSample] = []
        for first in stride(from: 0, to: count, by: 5) {
            let last = min(count, first + 5)
            var squares = 0.0, duration: Int64 = 0
            for i in first..<last {
                guard let rms = values[i], !repeated.contains(i) else { duration = 0; break }
                let length = min(bin, durationTicks - Int64(i) * bin)
                squares += rms * rms * Double(length)
                duration += length
            }
            guard duration > 0 else { continue }
            let start = Int64(first) * bin
            // Complete final partial groups are valid; omitted one is unknown.
            guard duration == min(group, durationTicks - start) else { continue }
            result.append(HighlightSample(time: (Double(start) + Double(duration)/2) / Double(scale),
                                          audioRMS: sqrt(squares / Double(duration))))
        }
        return result
    }
}
