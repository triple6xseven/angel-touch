import Foundation

/// Counts refer to actual visited source bins, not a guessed total runtime.
struct MediaScanProgress: Equatable, Sendable {
    let title: String
    var completed: Int? = nil
    var total: Int? = nil
    let timestamp = DispatchTime.now().uptimeNanoseconds
}
typealias MediaScanProgressSink = @Sendable (MediaScanProgress) -> Void

/// One local throttle per sequential native stage. Initial/final updates are
/// immediate; sample ticks never flood the main actor during fast decoding.
struct MediaBinProgress {
    let title: String
    let total: Int
    let sink: MediaScanProgressSink?
    private var last = -Double.infinity
    init(title: String, total: Int, sink: MediaScanProgressSink?) {
        self.title = title; self.total = total; self.sink = sink
    }
    mutating func report(_ completed: Int) {
        guard let sink else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard completed == 0 || completed == total || now - last >= 0.25 else { return }
        last = now
        sink(MediaScanProgress(title: title, completed: completed, total: total))
    }
}
