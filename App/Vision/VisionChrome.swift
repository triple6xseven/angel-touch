// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Matte, neutral chrome from the six review images. This appearance is
/// scoped to the Vision presentation; the existing OG choice is untouched.
enum VisionChrome {
    static let ground = Color(red: 15/255, green: 19/255, blue: 25/255)
    static let panel = Color(red: 22/255, green: 27/255, blue: 34/255)
    static let raised = Color(red: 35/255, green: 41/255, blue: 49/255)
    static let accent = Color(red: 162/255, green: 139/255, blue: 246/255)
    static let border = Color.white.opacity(0.13)
    static let audio = Color(red: 29/255, green: 52/255, blue: 53/255)
    static var palette: EditorPalette {
        // Use the ordinary underlying palette identity, never write it to the
        // old appearance preference or trigger Angel Glass's optical effects.
        EditorPalette(theme: .classic, ground: ground, panel: panel, raised: raised,
                      mint: accent, lavender: accent, hairline: border)
    }
}

struct VisionPanel: ViewModifier {
    var radius: CGFloat = 10
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background(VisionChrome.panel, in: shape)
            .overlay { shape.strokeBorder(VisionChrome.border).allowsHitTesting(false) }
    }
}

struct VisionInterfacePicker: View {
    var isLocked = false
    @AppStorage(VisionInterfaceMode.storageKey) private var stored = VisionInterfaceMode.og.rawValue
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Workspace interface").font(.headline).accessibilityAddTraits(.isHeader)
            Picker("Interface", selection: Binding(
                get: { VisionInterfaceMode.read(stored) },
                set: { stored = $0.rawValue }
            )) {
                Text("OG").tag(VisionInterfaceMode.og)
                Text("Vision").tag(VisionInterfaceMode.vision)
            }.pickerStyle(.segmented)
                .accessibilityIdentifier("settings.workspaceInterface")
                .disabled(isLocked)
            if isLocked { Text("Finish or cancel the open editing draft before changing the layout.").font(.caption).foregroundStyle(.secondary) }
            Text("Switch workspace layout only. Your original files, projects, theme and editing history stay intact.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(12).modifier(VisionPanel())
    }
}

/// A host-provided action. Unavailable capabilities are labelled and
/// disabled, not wired to unrelated commands just to match the reference.
struct VisionCommand: Identifiable {
    let title: String
    let icon: String
    let action: (() -> Void)?
    var unavailableReason: String? = nil
    var id: String { title }
}

struct VisionCommandStrip: View {
    let commands: [VisionCommand]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(commands) { command in
                    Button {
                        command.action?()
                    } label: {
                        Label(command.title, systemImage: command.icon)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(VisionChrome.raised, in: RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                    .disabled(command.action == nil)
                    .accessibilityHint(command.unavailableReason ?? "")
                    .accessibilityIdentifier("vision.command." + command.title)
                }
            }.padding(.horizontal, 6)
        }.modifier(VisionPanel())
         .accessibilityIdentifier("vision.command.strip")
    }
}

/// Small distinct wing mark, drawn as native vector paths; no image textures.
struct VisionWingMark: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            var wings = Path()
            func side(_ mirror: Bool) {
                func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                    .init(x: (mirror ? 1-x : x)*w, y: y*h)
                }
                wings.move(to: p(0.48,0.42))
                wings.addQuadCurve(to: p(0.07,0.13), control: p(0.25,0.39))
                wings.addQuadCurve(to: p(0.19,0.54), control: p(0.01,0.39))
                wings.addQuadCurve(to: p(0.43,0.70), control: p(0.26,0.64))
                wings.addLine(to: p(0.35,0.80))
                wings.addQuadCurve(to: p(0.48,0.63), control: p(0.44,0.79))
                wings.move(to: p(0.15,0.35)); wings.addQuadCurve(to: p(0.43,0.52), control:p(0.26,0.43))
                wings.move(to: p(0.20,0.52)); wings.addQuadCurve(to: p(0.43,0.61), control:p(0.30,0.57))
            }
            side(false); side(true)
            context.stroke(wings, with: .color(VisionChrome.accent),
                           style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
        }.frame(width: 34,height: 26).accessibilityHidden(true)
    }
}
