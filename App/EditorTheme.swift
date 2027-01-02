import SwiftUI
import EditingCore

enum EditorTheme: String, CaseIterable {
    case classic, cuteAngel, angelGlass
    static let storageKey = "angel.appearance.v1"

    var title: LocalizedStringKey {
        switch self {
        case .classic: "Classic"
        case .cuteAngel: "Cute Angel"
        case .angelGlass: "Angel Glass"
        }
    }

    var palette: EditorPalette {
        switch self {
        case .classic: .classic
        case .cuteAngel: .cuteAngel
        case .angelGlass: .angelGlass
        }
    }
}

/// UI-only tokens. No source pixels, renderer instructions or project data depend on appearance.
/// Keep the classic RGB values intact for existing users.
struct EditorPalette {
    let theme: EditorTheme
    let ground: Color
    let panel: Color
    let raised: Color
    let mint: Color
    let lavender: Color
    let hairline: Color

    static let classic = Self(
        theme: .classic,
        ground: Color(red: 0.045, green: 0.054, blue: 0.073),
        panel: Color(red: 0.085, green: 0.100, blue: 0.129),
        raised: Color(red: 0.125, green: 0.145, blue: 0.179),
        mint: Color(red: 0.46, green: 0.93, blue: 0.79),
        lavender: Color(red: 0.75, green: 0.70, blue: 0.98),
        hairline: Color.white.opacity(0.13)
    )

    static let cuteAngel = Self(
        theme: .cuteAngel,
        ground: Color(red: 0.085, green: 0.048, blue: 0.13),
        panel: Color(red: 0.16, green: 0.09, blue: 0.21),
        raised: Color(red: 0.25, green: 0.15, blue: 0.30),
        mint: Color(red: 1.00, green: 0.64, blue: 0.80),
        lavender: Color(red: 0.80, green: 0.72, blue: 1.00),
        hairline: Color(red: 0.95, green: 0.82, blue: 1.0).opacity(0.21)
    )

    static let angelGlass = Self(
        theme: .angelGlass,
        ground: Color(red: 0.045, green: 0.047, blue: 0.087),
        panel: Color(red: 0.12, green: 0.10, blue: 0.19),
        raised: Color(red: 0.24, green: 0.22, blue: 0.34),
        mint: Color(red: 1.00, green: 0.75, blue: 0.91),
        lavender: Color(red: 0.68, green: 0.82, blue: 1.00),
        hairline: Color.white.opacity(0.23)
    )

}

private struct EditorPaletteKey: EnvironmentKey {
    static let defaultValue = EditorPalette.classic
}

extension EnvironmentValues {
    var editorPalette: EditorPalette {
        get { self[EditorPaletteKey.self] }
        set { self[EditorPaletteKey.self] = newValue }
    }
}

/// Original stepped sprite, not the app-icon feather illustration.
/// Draw directly from small integer-grid runs; no image decode, animation or asset texture.
struct PixelAngelMark: View {
    let palette: EditorPalette
    var body: some View {
        Canvas { context, canvas in
            draw(in: context, canvas: canvas)
        }.accessibilityHidden(true)
    }

    private func draw(in context: GraphicsContext, canvas: CGSize) {
            let cell = max(1, floor(min(canvas.width / 28, canvas.height / 14)))
            let x = floor((canvas.width - 26 * cell) / 2)
            let y = floor((canvas.height - 11 * cell) / 2)
            // Left wing spans x=1...11. Right wing is reflected around the centre.
            let rows: [(Int, Int, Int)] = [
                (0, 1, 2), (1, 1, 4), (2, 1, 6), (3, 2, 8),
                (4, 3, 10), (5, 2, 11), (6, 3, 10), (7, 4, 9),
                (8, 6, 8)
            ]
            var body = Path()
            var shine = Path()
            for (row, first, last) in rows {
                let width = CGFloat(last - first + 1) * cell
                let py = y + CGFloat(row + 2) * cell
                body.addRect(CGRect(x: x + CGFloat(first) * cell, y: py, width: width, height: cell))
                body.addRect(CGRect(x: x + CGFloat(25 - last) * cell, y: py, width: width, height: cell))
                if row < 5 {
                    shine.addRect(CGRect(x: x + CGFloat(first) * cell, y: py, width: cell, height: cell))
                    shine.addRect(CGRect(x: x + CGFloat(25 - first) * cell, y: py, width: cell, height: cell))
                }
            }
            let wingGradient = Gradient(colors: [.white, palette.lavender, palette.mint])
            context.fill(body, with: .linearGradient(wingGradient, startPoint: CGPoint(x: x, y: y),
                                                     endPoint: CGPoint(x: x, y: y + 11 * cell)))
            context.fill(shine, with: .color(.white.opacity(0.85)))
            var halo = Path()
            for (cx, cy, width) in [(11, 0, 4), (10, 1, 1), (15, 1, 1), (11, 2, 4)] {
                halo.addRect(CGRect(x: x + CGFloat(cx) * cell, y: y + CGFloat(cy) * cell,
                                    width: CGFloat(width) * cell, height: cell))
            }
            context.fill(halo, with: .color(Color(red: 1, green: 0.85, blue: 0.57)))
            var heart = Path()
            for (cx, cy, width) in [(11, 5, 1), (14, 5, 1), (11, 6, 4), (12, 7, 2)] {
                heart.addRect(CGRect(x: x + CGFloat(cx) * cell, y: y + CGFloat(cy) * cell,
                                     width: CGFloat(width) * cell, height: cell))
            }
            context.fill(heart, with: .color(palette.mint))
    }
}

struct EditorSettings: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(EditorTheme.storageKey) private var selected = EditorTheme.classic.rawValue
    @AppStorage(AdjustmentRulerPreference.storageKey) private var precisionRulers =
        AdjustmentRulerPreference.defaultEnabled
    @AppStorage(AdjustmentRuler.hapticsKey) private var tactileFeedback = true
    @AppStorage(WorkspaceStartup.resumeKey) private var resumeLastProject = false
    @AppStorage("angel.notice.autoHide") private var noticeAutoHide = true
    @AppStorage("angel.notice.seconds") private var noticeSeconds = 10
    @AppStorage(FastCropOutputMode.storageKey) private var fastCropMode = FastCropOutputMode.copies.rawValue
    @AppStorage(MarkupOutputMode.storageKey) private var markupMode = MarkupOutputMode.copies.rawValue

    private var palette: EditorPalette { (EditorTheme(rawValue: selected) ?? .classic).palette }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Appearance").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("A personal look for Angel Touch. Your exported media stays the same.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    ForEach(EditorTheme.allCases, id: \.self) { theme in
                        themeRow(theme)
                    }
                    Text("Interaction").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Toggle("Precision rulers", isOn: $precisionRulers)
                        .padding(12).background(palette.raised, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("settings.precisionRulers")
                    Text("Off by default. Keep the existing sliders or try the new interactive rulers.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Adjustment haptics", isOn: $tactileFeedback)
                        .padding(12).background(palette.raised, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("settings.adjustmentHaptics")
                    Text("Feel major ruler divisions while adjusting. Turn off to stop custom vibration.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Notifications").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Toggle("Automatically hide photo notifications",isOn:$noticeAutoHide)
                        .padding(12).background(palette.raised,in:RoundedRectangle(cornerRadius:12))
                        .accessibilityIdentifier("settings.noticeAutoHide")
                    if noticeAutoHide {
                        Stepper("Hide after \(noticeSeconds) seconds",value:$noticeSeconds,in:3...120,step:1)
                            .padding(12).background(palette.raised,in:RoundedRectangle(cornerRadius:12))
                            .accessibilityIdentifier("settings.noticeSeconds")
                    }
                    Text("Swipe within a photo notification to read. Tap to keep it on screen. Progress and actions are never automatically dismissed.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Privacy & startup").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Toggle("Resume last project on launch", isOn: $resumeLastProject)
                        .padding(12).background(palette.raised, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("settings.resumeLastProject")
                    Text("Off by default. Angel Touch opens Home without showing your saved projects. Enable only if you want to resume automatically.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Fast crop output").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Picker("Preferred output",selection:$fastCropMode) {
                        Text("Keep originals · PNG copies").tag(FastCropOutputMode.copies.rawValue)
                        Text("Edit in Photos · reversible JPEG").tag(FastCropOutputMode.reversibleEdit.rawValue)
                    }.pickerStyle(.menu)
                        .padding(12).background(palette.raised,in:RoundedRectangle(cornerRadius:12))
                    Text("Every Photos edit requires a separate confirmation and exact source verification. No original is deleted.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Fast Photo output").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Toggle("Edit the existing Photos photo",isOn:Binding(get:{MarkupOutputMode.read(markupMode) == .editOriginal},set:{markupMode=($0 ? MarkupOutputMode.editOriginal:MarkupOutputMode.copies).rawValue}))
                        .padding(12).background(palette.raised,in:RoundedRectangle(cornerRadius:12))
                        .accessibilityIdentifier("settings.markupEditOriginal")
                    Text("Off by default: Save creates a PNG copy. On: confirm a reversible edit of the same selected asset, only when Photos supports a verified full-resolution PNG with compatible capture metadata.")
                        .font(.caption).foregroundStyle(.secondary)
                    Label("Native effects · Local editing", systemImage: "lock.shield")
                        .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                    Text(verbatim: installedBuildLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("installedBuildIdentity")
                }.padding(16).frame(maxWidth: 600).frame(maxWidth: .infinity)
            }
            .background(palette.ground.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        // Preview the selected palette within the presented settings sheet as well.
        .environment(\.editorPalette, (EditorTheme(rawValue: selected) ?? .classic).palette)
        .tint((EditorTheme(rawValue: selected) ?? .classic).palette.mint)
    }

    /// Read the running app bundle, not a workflow number or network manifest.
    /// The installed device and a Debug Simulator may have different builds.
    private var installedBuildLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
        return "Angel Touch · Version " + version + " · Build " + build
    }

    private func themeRow(_ theme: EditorTheme) -> some View {
        let active = (EditorTheme(rawValue: selected) ?? .classic) == theme
        let colors = theme.palette
        return Button {
            selected = theme.rawValue
        } label: {
            HStack(spacing: 12) {
                if !typeSize.isAccessibilitySize {
                    PixelAngelMark(palette: colors)
                        .frame(width: 92, height: 66)
                        .background(colors.panel, in: RoundedRectangle(cornerRadius: 13))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(theme.title).font(.headline)
                    if theme == .angelGlass {
                        Text("Responsive glass · optional").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 4) {
                        ForEach(0..<3) { index in
                            Circle().fill([colors.ground, colors.mint, colors.lavender][index])
                                .frame(width: 15, height: 15)
                        }
                    }.accessibilityHidden(true)
                }.layoutPriority(1)
                Spacer(minLength: 0)
                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(active ? colors.mint : Color.secondary)
                    .font(.title2)
            }.padding(10).background(colors.raised.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}
