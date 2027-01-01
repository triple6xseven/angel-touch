// SPDX-License-Identifier: MIT
import Foundation

/// Durable identity only: no user paths, photo-library IDs, bytes or images.
/// The platform renderer must verify the actual input/output files and their
/// decoded metadata before calling a `verified` admission method below.
public struct BatchCutoutOptions: Codable, Equatable, Sendable {
    public enum Style: String, Codable, Sendable { case transparentPNG, sticker }
    public let style: Style
    public let radius: Int
    public let margin: Int

    public init?(style: Style, radius: Int = 0, margin: Int = 0) {
        self.style = style; self.radius = radius; self.margin = margin
        guard isValid else { return nil }
    }
    public var isValid: Bool {
        switch style {
        case .transparentPNG: return radius == 0 && margin == 0
        case .sticker: return (1...128).contains(radius) && (1...128).contains(margin)
        }
    }
}

/// The renderer may admit only a color/depth representation it can verify
/// after decoding. Do not silently convert an unsupported profile/depth.
/// An embedded profile is bound by its verified ICC digest. Standard sRGB
/// may use its PNG standard tag instead of an embedded profile.
public enum BatchCutoutColor: Codable, Equatable, Sendable {
    case standardSRGB8
    case embeddedRGB8(iccSHA256: String)

    public var isValid: Bool {
        switch self {
        case .standardSRGB8: return true
        case .embeddedRGB8(let digest): return BatchCutoutFileIdentity.isDigest(digest)
        }
    }
}

public struct BatchCutoutFileIdentity: Codable, Equatable, Sendable {
    public let bytes: Int64
    public let sha256: String
    public init?(bytes: Int64, sha256: String) {
        self.bytes = bytes; self.sha256 = sha256
        guard isValid else { return nil }
    }
    public var isValid: Bool {
        (1...BatchCutoutJournal.maximumItemBytes).contains(bytes) && Self.isDigest(sha256)
    }
    public static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public struct BatchCutoutGeometry: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public init?(width: Int, height: Int) {
        self.width = width; self.height = height
        guard isValid else { return nil }
    }
    public var isValid: Bool {
        (1...8192).contains(width) && (1...8192).contains(height) &&
            width <= BatchCutoutJournal.maximumOutputPixels / height
    }
    public var validSource: Bool { isValid && width <= BatchCutoutJournal.maximumSourcePixels / height }
    public func contains(_ rect: PixelRect) -> Bool {
        isValid && rect.x >= 0 && rect.y >= 0 && rect.width > 0 && rect.height > 0 &&
            rect.x < width && rect.y < height && rect.width <= width - rect.x && rect.height <= height - rect.y
    }
    public func expectedOutput(options: BatchCutoutOptions, foreground: PixelRect) -> Self? {
        guard validSource, options.isValid, contains(foreground) else { return nil }
        if options.style == .transparentPNG { return self }
        let pad = options.radius + options.margin // checked above, no overflow
        return Self(width: foreground.width + 2 * pad, height: foreground.height + 2 * pad)
    }
}

public struct BatchCutoutInputReceipt: Codable, Equatable, Sendable {
    public let batchID: UUID
    public let itemID: UUID
    public let file: BatchCutoutFileIdentity
    public let upright: BatchCutoutGeometry
    public let color: BatchCutoutColor
    public init(batchID: UUID, itemID: UUID, file: BatchCutoutFileIdentity,
                upright: BatchCutoutGeometry, color: BatchCutoutColor) {
        self.batchID = batchID; self.itemID = itemID; self.file = file; self.upright = upright; self.color = color
    }
    public var isValid: Bool { file.isValid && upright.validSource && color.isValid }
}

/// Per-item receipt written alongside the PNG before atomically publishing
/// their containing directory. A valid matching orphan directory can be
/// adopted after process death without repeating expensive Vision inference.
public struct BatchCutoutResultReceipt: Codable, Equatable, Sendable {
    public let engineVersion: Int
    public let input: BatchCutoutInputReceipt
    public let options: BatchCutoutOptions
    public let file: BatchCutoutFileIdentity
    public let output: BatchCutoutGeometry
    public let color: BatchCutoutColor
    /// Visible source alpha × matte support, not the Vision mask alone.
    public let foreground: PixelRect
    public let transparentPixels: Int
    public let nonzeroAlphaPixels: Int

    public init(engineVersion: Int = 1, input: BatchCutoutInputReceipt, options: BatchCutoutOptions,
                file: BatchCutoutFileIdentity, output: BatchCutoutGeometry, color: BatchCutoutColor,
                foreground: PixelRect, transparentPixels: Int, nonzeroAlphaPixels: Int) {
        self.engineVersion = engineVersion; self.input = input; self.options = options; self.file = file
        self.output = output; self.color = color; self.foreground = foreground
        self.transparentPixels = transparentPixels; self.nonzeroAlphaPixels = nonzeroAlphaPixels
    }
    public var isValid: Bool {
        guard engineVersion == 1, input.isValid, options.isValid, file.isValid,
              color == input.color, output == input.upright.expectedOutput(options: options, foreground: foreground),
              output.isValid, transparentPixels > 0, nonzeroAlphaPixels > 0 else { return false }
        // An exact multi-pixel source bounding box cannot be witnessed by a
        // singleton. A sticker preserves source support and reserves its clear
        // outer margin; the radius may grow the support only inside that margin.
        let minimum = foreground.width == 1 && foreground.height == 1 ? 1 : 2
        let maximum = (output.width - 2 * options.margin) * (output.height - 2 * options.margin)
        let supportLimit = options.style == .transparentPNG ? foreground.width * foreground.height : maximum
        guard nonzeroAlphaPixels >= minimum, nonzeroAlphaPixels <= supportLimit else { return false }
        let area = output.width * output.height
        return transparentPixels <= area && nonzeroAlphaPixels <= area &&
            transparentPixels == area - nonzeroAlphaPixels
    }
}

/// Bounded, serial job journal. The platform adapter atomically stores this
/// value and the per-item input/result receipts. No Photos writes happen here.
public struct BatchCutoutJournal: Codable, Equatable, Sendable {
    public static let maximumItems = 50
    public static let maximumItemBytes: Int64 = 64 * 1024 * 1024
    public static let maximumSourceBytes: Int64 = 512 * 1024 * 1024
    public static let maximumOutputBytes: Int64 = 512 * 1024 * 1024
    // Explicit upper bounds, not a promise of physical-device memory support.
    public static let maximumSourcePixels = 24_000_000
    public static let maximumOutputPixels = 30_000_000
    public static let maximumJournalBytes = 96 * 1024

    public enum Phase: String, Codable, Sendable { case awaitingSource, staged, rendering, ready, failed }
    public enum Failure: String, Codable, Sendable {
        case providerUnavailable, unsupportedSource, noForeground, invalidMask, writeFailed, corruptResult, outputLimit
    }
    public struct Item: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public fileprivate(set) var phase: Phase = .awaitingSource
        public fileprivate(set) var input: BatchCutoutInputReceipt?
        public fileprivate(set) var result: BatchCutoutResultReceipt?
        public fileprivate(set) var attempt: UUID?
        public fileprivate(set) var failure: Failure?
    }

    public let version: Int
    public let id: UUID
    public let options: BatchCutoutOptions
    public private(set) var items: [Item]

    public init?(count: Int, options: BatchCutoutOptions) {
        guard (1...Self.maximumItems).contains(count), options.isValid else { return nil }
        version = 1; id = UUID(); self.options = options
        items = (0..<count).map { _ in Item(id: UUID()) }
    }
    public var readyIDs: [UUID] { items.filter { $0.phase == .ready }.map(\.id) }
    public var completedCount: Int { items.filter { $0.phase == .ready || $0.phase == .failed }.count }

    public var isValid: Bool {
        guard version == 1, options.isValid, (1...Self.maximumItems).contains(items.count),
              Set(items.map(\.id)).count == items.count,
              items.filter({ $0.phase == .rendering }).count <= 1 else { return false }
        var inputBytes: Int64 = 0, outputBytes: Int64 = 0
        for item in items {
            if let input = item.input {
                guard input.isValid, input.batchID == id, input.itemID == item.id,
                      input.file.bytes <= Self.maximumSourceBytes - inputBytes else { return false }
                inputBytes += input.file.bytes
            }
            if let result = item.result {
                guard result.isValid, result.input == item.input, result.options == options,
                      result.file.bytes <= Self.maximumOutputBytes - outputBytes else { return false }
                outputBytes += result.file.bytes
            }
            switch item.phase {
            case .awaitingSource: guard item.input == nil && item.result == nil && item.attempt == nil && item.failure == nil else { return false }
            case .staged: guard item.input != nil && item.result == nil && item.attempt == nil && item.failure == nil else { return false }
            case .rendering: guard item.input != nil && item.result == nil && item.attempt != nil && item.failure == nil else { return false }
            case .ready: guard item.input != nil && item.result != nil && item.attempt == nil && item.failure == nil else { return false }
            case .failed: guard item.result == nil && item.attempt == nil && item.failure != nil else { return false }
            }
        }
        return true
    }

    public static func decodeBounded(_ data: Data) -> Self? {
        guard data.count <= maximumJournalBytes,
              let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else { return nil }
        return value
    }

    /// Verified staged input may be adopted from an orphan input directory.
    /// A mismatch never replaces another input or alters a ready item.
    public mutating func admitVerifiedInput(_ receipt: BatchCutoutInputReceipt) -> Bool {
        guard isValid, receipt.isValid, receipt.batchID == id,
              let index = items.firstIndex(where: { $0.id == receipt.itemID }) else { return false }
        if items[index].phase == .staged { return items[index].input == receipt }
        guard items[index].phase == .awaitingSource else { return false }
        var candidate = self
        candidate.items[index].input = receipt; candidate.items[index].phase = .staged
        guard candidate.isValid else { return false }
        self = candidate; return true
    }

    public mutating func begin(_ itemID: UUID) -> UUID? {
        guard isValid, !items.contains(where: { $0.phase == .rendering }),
              let index = items.firstIndex(where: { $0.id == itemID && $0.phase == .staged }) else { return nil }
        let attempt = UUID()
        items[index].phase = .rendering; items[index].attempt = attempt
        return attempt
    }

    public mutating func pause(_ itemID: UUID, attempt: UUID) -> Bool {
        guard isValid, let index = items.firstIndex(where: { $0.id == itemID && $0.phase == .rendering && $0.attempt == attempt }) else { return false }
        items[index].phase = .staged; items[index].attempt = nil; return true
    }

    /// Caller must verify actual complete PNG, input digest, receipt and
    /// directory identity; check the same attempt again before atomic rename.
    public mutating func commitVerifiedResult(_ receipt: BatchCutoutResultReceipt, attempt: UUID) -> Bool {
        guard isValid, let index = items.firstIndex(where: { $0.id == receipt.input.itemID && $0.phase == .rendering && $0.attempt == attempt }) else { return false }
        return publish(receipt, index: index)
    }

    /// Restore-only operation after the former worker is gone. Adopt only a
    /// verified complete directory for the exact input/job and options. A
    /// valid committed result wins even if its journal was still rendering.
    public mutating func recoverVerifiedResult(_ receipt: BatchCutoutResultReceipt) -> Bool {
        guard isValid, let index = items.firstIndex(where: { $0.id == receipt.input.itemID }) else { return false }
        if items[index].phase == .ready { return items[index].result == receipt }
        guard items[index].phase == .staged || items[index].phase == .rendering else { return false }
        return publish(receipt, index: index)
    }

    private mutating func publish(_ receipt: BatchCutoutResultReceipt, index: Int) -> Bool {
        guard receipt.isValid, receipt.options == options, receipt.input == items[index].input else { return false }
        var candidate = self
        candidate.items[index].phase = .ready; candidate.items[index].attempt = nil; candidate.items[index].result = receipt
        guard candidate.isValid else { return false }
        self = candidate; return true
    }

    /// On restore, call only after attempting verified orphan adoption.
    public mutating func resumeInterrupted() {
        guard isValid else { return }
        for index in items.indices where items[index].phase == .rendering {
            items[index].phase = .staged; items[index].attempt = nil
        }
    }

    public mutating func fail(_ itemID: UUID, attempt: UUID?, reason: Failure) -> Bool {
        guard isValid, let index = items.firstIndex(where: { $0.id == itemID }),
              items[index].phase != .ready, items[index].phase != .failed,
              items[index].attempt == attempt else { return false }
        items[index].phase = .failed; items[index].attempt = nil; items[index].failure = reason
        return true
    }

    /// Missing/corrupt committed output must not stay publicly ready. The
    /// store never deletes a previously exported/shared Photos item.
    public mutating func invalidateReady(_ itemID: UUID) -> Bool {
        guard isValid, let index = items.firstIndex(where: { $0.id == itemID && $0.phase == .ready }) else { return false }
        items[index].phase = .failed; items[index].result = nil; items[index].failure = .corruptResult
        return true
    }
}
