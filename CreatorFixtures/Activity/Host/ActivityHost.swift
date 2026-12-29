// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

@main
@MainActor
struct ActivityHost: App {
    private let flags = ProcessInfo.processInfo.arguments
    // The generated adapter selects the editor's actual scene contract.
    // Probe-only launches never initialize the shared media services.
    @StateObject private var workspace = ActivityFixtureWorkspace()

    var body: some Scene {
        WindowGroup {
            Group {
                if flags.contains("--activity-live") { workspace.editor }
                else if flags.contains("--activity-large") { WindowProbe().dynamicTypeSize(.accessibility2) }
                else { WindowProbe() }
            }
            .environment(\.editorPalette, flags.contains("--pink") ? .cuteAngel : .classic)
            .preferredColorScheme(.dark)
        }
    }
}

/// A real resize of the available space. This never simulates pointer or
/// keyboard events. XCUITest drives each visible affordance independently.
@MainActor
private struct WindowProbe: View {
    @State private var width: CGFloat = 640
    @State private var height: CGFloat = 480
    @State private var scope = UUID()
    @State private var scanID = UUID()
    @State private var done = 2
    @State private var active = true
    @State private var notice = true
    @State private var blocked = false
    @State private var clicks = 0
    @State private var cancellations = 0
    @State private var flags = 0

    private var entries: [ActivityDockItem] {
        let captured = scanID
        var rows: [ActivityDockItem] = []
        if active {
            rows.append(.init(slot: .scan, token: captured.uuidString, phase: .working, title: "Scan",
                              completed: done, total: 8,
                              primary: .init(actText("Cancel scan"), "xmark.circle", confirm: true) {
                guard captured == scanID, active, !blocked else { return }
                active = false
                cancellations += 1
            }))
        }
        if notice {
            rows.append(.init(slot: .notice, token: "notice", phase: .info, title: actText("Workspace update"),
                              detail: "The result stays available until you dismiss it.",
                              primary: .init(actText("Dismiss"), "xmark") { notice = false }))
        }
        return rows
    }

    var body: some View {
        VStack {
            Text(verbatim: "Clicks \(clicks) · Cancels \(cancellations) · Tasks \(entries.count) · Changes \(flags)")
                .accessibilityIdentifier("probe.result")
            HStack {
                control("Small") { width = 206; height = 270 }
                control("Phone") { width = 320; height = 370 }
                control("Wide") { width = 640; height = 480 }
                control("Work") { done = min(8, done + 1) }
                control("Replace") { scope = UUID(); scanID = UUID(); done = 0; flags += 1 }
                control("Block") { blocked.toggle() }
            }
            .font(.subheadline)
            .buttonStyle(.bordered)
            VStack(alignment: .leading) {
                Button("Edit underneath") { clicks += 1 }
                    .frame(minHeight: 46).accessibilityIdentifier("probe.edit")
                Spacer()
                ProbeControls()
            }
            .padding(.horizontal, 12)
            .frame(width: width, height: height, alignment: .topLeading)
            .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("probe.stage")
            .activityDock(items: entries, scope: scope, blocked: blocked)
        }
        .padding()
    }

    private func control(_ name: String, _ apply: @escaping () -> Void) -> some View {
        Button(name, action: apply).accessibilityIdentifier("probe." + name)
    }
}

private struct ProbeControls: View {
    @Environment(\.activityDockControls) private var tasks
    var body: some View {
        if let tasks {
            Button("Tasks", action: tasks.toggle).frame(minHeight: 44)
                .accessibilityIdentifier("probe.tasks")
        }
    }
}
