// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Place across the clip's true width. Only the visible intersection gets a
/// drawing surface. This passive view never takes taps, seeks or changes gain.
@MainActor
struct TimelineWaveform: View {
    let asset: MediaAsset
    let clip: Clip
    let visibleTicks: Range<Int64>
    let tint: Color

    private struct Request: Equatable {
        let assetID: UUID
        let filename: String
        let duration: Int64
        let tiles: [WaveformEnvelope.Tile]
    }

    private struct Presentation {
        let request: Request
        let source: AudioWaveformCache.Source
        var tiles: [WaveformEnvelope] = []
        var noAudio = false
    }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var phase
    @State private var displayed: Presentation?

    var body: some View {
        GeometryReader { geometry in
            // Do not schedule disk access for thousands of sub-pixel edits
            // in a fit view. The normal task starts when the user zooms in.
            if phase == .active, geometry.size.width >= 8,
               asset.id == clip.assetID, asset.kind != .image, !clip.reversed,
               let map = clip.timeMap, map.sourceEnd <= asset.durationTicks {
                strip(map, width: geometry.size.width, height: geometry.size.height)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onDisappear { displayed = nil }
        .onChange(of: phase) { _, value in
            if value != .active { displayed = nil }
        }
    }

    @ViewBuilder
    private func strip(_ map: ClipTimeMap, width: CGFloat, height: CGFloat) -> some View {
        let start = max(visibleTicks.lowerBound, map.timelineStart)
        let end = min(visibleTicks.upperBound, map.timelineEnd)
        let tiles = WaveformEnvelope.tiles(map: map, visible: visibleTicks, width: Double(width))
        let request = Request(assetID: asset.id, filename: asset.filename, duration: asset.durationTicks, tiles: tiles)
        if !tiles.isEmpty, start < end, height > 0 {
            let scale = width / CGFloat(map.timelineDuration)
            let current = displayed?.request == request ? displayed : nil
            Canvas { context, size in
                guard current?.noAudio != true else { return }
                let center = size.height / 2
                // Unknown regions remain dotted. Observed silence is a
                // continuous line; translucent peaks surround solid RMS.
                var unknown = Path()
                unknown.move(to: CGPoint(x: 0, y: center))
                unknown.addLine(to: CGPoint(x: size.width, y: center))
                context.stroke(unknown, with: .color(tint.opacity(0.42)),
                               style: StrokeStyle(lineWidth: 1, dash: [1, 3]))
                var peaks = Path()
                var body = Path()
                for envelope in current?.tiles ?? [] {
                    for (index, measurement) in envelope.levels.enumerated() {
                        guard let level = measurement,
                              let source = envelope.tile.sourceRange(at: index),
                              let interval = map.timelineRange(forSourceRange: source),
                              interval.upperBound > start, interval.lowerBound < end else { continue }
                        let x = CGFloat(max(start, interval.lowerBound) - start) * scale
                        let right = CGFloat(min(end, interval.upperBound) - start) * scale
                        let peak = Self.height(level.peak, within: size.height)
                        let rms = Self.height(level.rms, within: size.height)
                        // A sparse measured window can project to less than one
                        // physical pixel. Draw a tick at its location, never
                        // stretch it to cover the gap before the next probe.
                        let markWidth = min(size.width, max(1 / max(1, displayScale), right - x))
                        let markX = max(0, min(size.width - markWidth, (x + right - markWidth) / 2))
                        peaks.addRect(CGRect(x: markX, y: center - peak / 2, width: markWidth, height: peak))
                        body.addRect(CGRect(x: markX, y: center - rms / 2, width: markWidth, height: rms))
                    }
                }
                context.fill(peaks, with: .color(tint.opacity(0.42)))
                context.fill(body, with: .color(tint))
            }
            .frame(width: CGFloat(end - start) * scale, height: height)
            .offset(x: CGFloat(start - map.timelineStart) * scale)
            .task(id: request, priority: .utility) { await load(request) }
        }
    }

    /// Fixed -60...0 dBFS display scale. No per-clip normalization.
    private nonisolated static func height(_ amplitude: Float, within height: CGFloat) -> CGFloat {
        let fraction = 1 + log10(max(0.001, Double(amplitude))) / 3
        return min(height, max(1, CGFloat(fraction) * height))
    }

    private func load(_ request: Request) async {
        // Debounce rapidly changing pan/zoom requests before touching disk.
        do { try await Task.sleep(nanoseconds: 65_000_000) } catch { return }
        let cache = AudioWaveformCache.shared
        guard let source = await cache.source(for: asset), !Task.isCancelled else {
            if !Task.isCancelled { displayed = nil }
            return
        }
        var result = Presentation(request: request, source: source)
        if let prior = displayed, prior.source == source {
            result.tiles = prior.tiles.filter { request.tiles.contains($0.tile) }
            result.noAudio = prior.noAudio
        }
        displayed = result
        guard !result.noAudio else { return }
        for tile in request.tiles where !result.tiles.contains(where: { $0.tile == tile }) {
            var retryDelay: UInt64 = 80_000_000
            // Do not permanently skip a visible tile just because two other
            // clips were decoding for a few seconds. One cancellable sleep per
            // strip; the cache still owns at most two workers, with no queue.
            while true {
                guard !Task.isCancelled else { return }
                let outcome = await cache.load(source: source, tile: tile)
                guard !Task.isCancelled else { return }
                switch outcome {
                case .measured(let envelope, _):
                    result.tiles.append(envelope)
                    displayed = result
                case .noAudio:
                    result.noAudio = true
                    displayed = result
                    return
                case .unavailable:
                    // The file may have been replaced while decoding. Never
                    // keep a partial waveform from a now-stale source.
                    if await cache.source(for: asset) != source, !Task.isCancelled { displayed = nil }
                    return
                case .busy:
                    do { try await Task.sleep(nanoseconds: retryDelay) }
                    catch { return }
                    retryDelay = min(retryDelay * 2, 1_000_000_000)
                    continue
                }
                break
            }
        }
    }
}
