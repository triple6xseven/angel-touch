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
    @AppStorage("angel.notice.autoHide") private var autoHide = true
    @AppStorage("angel.notice.seconds") private var seconds = 10
    @State private var pinned = false
    // SwiftUI resets gesture state on cancellation as well as a normal end.
    @GestureState private var reading = false
#if DEBUG
    @State private var observedScrollOffset = 0
#endif
    @State private var countdown = UUID()
    @State private var appeared = false

    private struct TimerKey:Equatable {
        let message:String
        let autoHide:Bool
        let seconds:Int
        let paused:Bool
        let countdown:UUID
    }

    var body: some View {
        HStack(spacing: 7) {
            PixelAngelMark(palette: palette)
                .frame(width: 28, height: 24)
                .scaleEffect(appeared || reduceMotion ? 1 : 0.75)
                .accessibilityHidden(true)
            VStack(alignment:.leading,spacing:2) {
                ScrollView(.horizontal,showsIndicators:false) {
                    Text(message).font(.caption.weight(.semibold))
                        .fixedSize(horizontal:true,vertical:false)
                        .accessibilityIdentifier("photo.notice.text")
#if DEBUG
                        .accessibilityValue(String(observedScrollOffset))
#endif
                }
                .accessibilityIdentifier("photo.notice.scroll")
#if DEBUG
                .onScrollGeometryChange(for: Int.self) { geometry in
                    Int(max(0, geometry.visibleRect.minX).rounded())
                } action: { _, offset in observedScrollOffset = offset }
#endif
                .simultaneousGesture(DragGesture(minimumDistance:3)
                    .updating($reading) { _, flag, _ in flag = true })
                .onTapGesture { pinned.toggle();countdown=UUID() }
                .accessibilityHint("Swipe to read. Tap to keep the notification.")
                Button { pinned.toggle();countdown=UUID() } label:{
                    Text(pinned ? "Pinned · tap to unpin" : "Swipe to read · tap to pin")
                        .font(.caption2).foregroundStyle(palette.mint)
                        .lineLimit(1)
                }.buttonStyle(.plain)
                 .accessibilityIdentifier("photo.notice.pin")
            }.frame(maxWidth:.infinity,alignment:.leading)
                .frame(minHeight:44)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.leading,7).padding(.vertical,3)
        .modifier(EditorGlass(radius: 22))
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("photo-floating-notice")
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.7)) { appeared = true }
        }
        .onChange(of: message) { _, _ in pinned=false;countdown=UUID() }
        .task(id:TimerKey(message:message,autoHide:autoHide,seconds:seconds,paused:pinned||reading,countdown:countdown)) {
            guard autoHide,!pinned,!reading else {return}
            do {try await Task.sleep(nanoseconds:UInt64(max(3,min(120,seconds)))*1_000_000_000)}
            catch {return}
            guard !Task.isCancelled,!pinned,!reading else {return}
            dismiss()
        }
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
