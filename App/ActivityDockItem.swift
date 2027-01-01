// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

func actText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "StudioActivity", comment: "")
}

func actFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: actText(key), locale: Locale.current, arguments: arguments)
}

/// Recreated from live owners each time the scene updates. The presentation
/// layer only stores route IDs, never the closures or the results they open.
@MainActor
struct ActivityDockItem: Identifiable {
    typealias Slot = ActivityDockFeed.Slot
    typealias Phase = ActivityDockFeed.Phase
    typealias ID = ActivityDockFeed.ID

    struct Action {
        let title: String
        let symbol: String
        let confirm: Bool
        let perform: @MainActor () -> Void

        init(_ title: String, _ symbol: String, confirm: Bool = false, perform: @escaping @MainActor () -> Void) {
            self.title = title
            self.symbol = symbol
            self.confirm = confirm
            self.perform = perform
        }
    }

    nonisolated let signal: ActivityDockFeed.Signal
    nonisolated var id: ID { signal.id }
    let title: String
    let detail: String
    let primary: Action?
    let secondary: Action?

    init(slot: Slot, token: String, phase: Phase, title: String, detail: String = "",
         completed: Int? = nil, total: Int? = nil, primary: Action? = nil, secondary: Action? = nil) {
        signal = .init(slot: slot, token: token, phase: phase, completed: completed, total: total)
        self.title = title
        self.detail = detail
        self.primary = primary
        self.secondary = secondary
    }

    var symbol: String {
        switch id.slot {
        case .exports: "film.stack.fill"
        case .crops: "crop"
        case .scan: "viewfinder"
        case .prepared: "tray.and.arrow.down.fill"
        case .moments: "sparkles"
        case .captions: "captions.bubble.fill"
        case .border: "aspectratio"
        case .scanNotice: "exclamationmark.triangle.fill"
        case .notice: "info.circle.fill"
        }
    }

    var label: String {
        if let count = signal.count {
            return actFormat("%lld of %lld", Int64(count.done), Int64(count.total))
        }
        switch signal.phase {
        case .working: return actText("In progress")
        case .paused: return actText("Paused")
        case .ready: return actText("Ready")
        case .warning: return actText("Check result")
        case .info: return actText("Update")
        }
    }

    func color(_ palette: EditorPalette) -> Color {
        switch signal.phase {
        case .working, .ready: palette.mint
        case .info, .paused: palette.lavender
        case .warning: Color(red: 1.0, green: 0.73, blue: 0.43)
        }
    }

    /// The full sheets remain the only owners of saving, retry, resuming
    /// and sharing. No activity can start a Photos write or change a project
    /// by merely being shown, moved, hidden or brought to the front.
    static func jobs(exports: BackgroundMovieQueue, crops: FastCropController,
                     openExports: @escaping @MainActor () -> Void,
                     openCrops: @escaping @MainActor () -> Void) -> [Self] {
        var items: [Self] = []
        let finished = exports.receipts
        let waiting = exports.jobs.filter { $0.status.queued }
        let status = exports.activityStatus
        if let phase = status.phase {
            let title: String
            if status.heldPause { title = actFormat("Export queue paused · %lld waiting", Int64(status.waiting)) }
            else if exports.issue != nil { title = actText("Export update") }
            else if exports.running {
                switch exports.phase {
                case .rendering: title = actText("Rendering video")
                case .checking: title = actText("Checking video")
                default: title = actText("Preparing video")
                }
            } else if !waiting.isEmpty { title = actText("Exports staged") }
            else { title = actText("Export complete") }
            var detail: [String] = []
            if let message = exports.issue { detail.append(NSLocalizedString(message, comment: "")) }
            if !finished.isEmpty { detail.append(actFormat("Videos ready · %lld", Int64(finished.count))) }
            if status.heldPause { detail.append(actText("Resume or stop the queue to unlock media tasks.")) }
            else if !waiting.isEmpty { detail.append(actFormat("Exports waiting · %lld", Int64(waiting.count))) }
            let identity = exports.attempt?.uuidString ?? waiting.first?.id.uuidString ?? finished.last?.id.uuidString ?? "export-update"
            items.append(.init(slot: .exports, token: identity, phase: phase, title: title,
                               detail: detail.joined(separator: "\n"),
                               primary: .init(actText("Open exports"), "arrow.up.right", perform: openExports)))
        }
        let batch = crops.batch
        if let status = ActivityDockFeed.CropStatus(batch: batch, running: crops.running, saving: crops.saving,
                                                   hasIssue: crops.issue != nil) {
            var detail: [String] = []
            if let message = crops.issue { detail.append(NSLocalizedString(message, comment: "")) }
            if status.uncertain { detail.append(actText("Check Photos before saving again.")) }
            if status.ready > 0 { detail.append(actFormat("Crops ready · %lld", Int64(status.ready))) }
            if status.noBorder > 0 { detail.append(String(localized:"\(status.noBorder) photos need no border crop")) }
            if status.failed > 0 { detail.append(actFormat("Could not check · %lld", Int64(status.failed))) }
            var pause: Action?
            if status.canPause, let id = batch?.id {
                pause = .init(actText("Pause"), "pause.fill") { [weak crops] in
                    guard let crops, crops.running, !crops.saving, crops.batch?.id == id else { return }
                    crops.pause()
                }
            }
            items.append(.init(slot: .crops, token: batch?.id.uuidString ?? "batch-update",
                               phase: status.phase, title: crops.saving ? actText("Saving crops") : actText("Fast crop"),
                               detail: detail.joined(separator: "\n"),
                               completed: status.count?.done, total: status.count?.total,
                               primary: .init(actText("Open queue"), "arrow.up.right", perform: openCrops),
                               secondary: pause))
        }
        return items
    }
}
