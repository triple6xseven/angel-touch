// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Read the settled player's composition time, including a subframe offset.
/// The workspace and lanes do not subscribe to a new playback clock. Only
/// assistive readers need periodic refreshes while the player is moving.
@MainActor
struct TimelinePositionValue: ViewModifier {
    let playhead: () -> Int64
    let pending: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scene

    func body(content: Content) -> some View {
        if voiceOver && scene == .active && !pending {
            TimelineView(.periodic(from: .now, by: 0.3)) { _ in
                content.accessibilityValue(Text(verbatim: value))
            }
        } else {
            content.accessibilityValue(Text(verbatim: value))
        }
    }

    private var value: String {
        guard !pending else { return proText("Seeking") }
        let tick = playhead()
        let offset = tick % TimelineNavigationPlan.stepTicks
        let formatted = TimelineTimecode.format(tick)
        return offset == 0 ? formatted : proFormat("%@ + %lld ticks", formatted, offset)
    }
}
