import SwiftUI
import UIKit

/// Status is an overlay of the existing picture allocation, never a sibling
/// in its VStack/HStack. A changing string cannot resize the stage or shelf.
struct PhotoFloatingStatus<Status: View>: ViewModifier {
    @ViewBuilder var status: () -> Status
    func body(content: Content) -> some View {
        content.overlay(alignment: .topTrailing) {
            status()
                .frame(maxWidth: 292)
                .padding(8)
        }
    }
}

struct PhotoNoticeBubble: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: String
    let dismiss: () -> Void
    @State private var details = false
    @State private var appeared = false

    var body: some View {
        HStack(spacing: 0) {
            Button { details = true } label: {
                HStack(spacing: 7) {
                    PixelAngelMark(palette: palette)
                        .frame(width: 28, height: 24)
                        .scaleEffect(appeared || reduceMotion ? 1 : 0.75)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("Show details")
                            .font(.caption2)
                            .foregroundStyle(palette.mint)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 7)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(message))
            .accessibilityHint(Text("Show details"))
            .popover(isPresented: $details) {
                ScrollView {
                    Text(message).font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                .frame(idealWidth: 280, maxWidth: 360, idealHeight: 130, maxHeight: 240)
                .presentationCompactAdaptation(.popover)
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.vertical, 3)
        .modifier(EditorGlass(radius: 22))
        .accessibilityIdentifier("photo-floating-notice")
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.7)) {
                appeared = true
            }
        }
        .onChange(of: message) { _, _ in details = false }
    }
}

#if DEBUG
/// Small native SwiftUI layout counterexample used by the existing Photo
/// Studio receipt. This qualifies the layout primitive, not a physical tap.
@MainActor
enum PhotoFloatingStatusQualification {
    static func run() throws -> String {
        let proposal = CGSize(width: 320, height: 600)
        let baseline = Color.clear.frame(width: 280, height: 290)
        let before = UIHostingController(rootView: baseline).sizeThatFits(in: proposal)
        let old = UIHostingController(rootView: VStack(spacing: 4) {
            Text("Result changes the available editor height").frame(height: 44)
            baseline
        }).sizeThatFits(in: proposal)
        let during = UIHostingController(rootView: baseline.modifier(PhotoFloatingStatus {
            EditorTaskBar(title: "Finding subjects on device", cancel: {})
        })).sizeThatFits(in: proposal)
        let after = UIHostingController(rootView: baseline.modifier(PhotoFloatingStatus {
            PhotoNoticeBubble(message: "Cutout: 0 changed · 0 unchanged · 1 unavailable. Review before saving. No subject here.", dismiss: {})
        })).sizeThatFits(in: proposal)
        let again = UIHostingController(rootView: baseline.modifier(PhotoFloatingStatus {
            EditorTaskBar(title: "Sampling nearby texture", cancel: {})
        })).sizeThatFits(in: proposal)
        try RetouchQualification.require(old.height > before.height + 40 &&
                                          abs(during.height - before.height) < 0.5 &&
                                          abs(after.height - before.height) < 0.5 &&
                                          abs(again.height - before.height) < 0.5 &&
                                          abs(during.width - before.width) < 0.5 &&
                                          abs(after.width - before.width) < 0.5 &&
                                          abs(again.width - before.width) < 0.5,
                                         "Photo status changed the proposed layout")
        return "PHOTO_STATUS_OVERLAY_V1 old=\(old.height) stable=\(before.height)/\(during.height)/\(after.height)/\(again.height)"
    }
}
#endif
