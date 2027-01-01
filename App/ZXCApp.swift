import SwiftUI
import EditingCore

@main
struct ZXCApp: App {
    @AppStorage(EditorTheme.storageKey) private var appearance = EditorTheme.classic.rawValue
    init() {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--angel-precision-rulers") {
            UserDefaults.standard.set(true, forKey: AdjustmentRulerPreference.storageKey)
        } else if ProcessInfo.processInfo.arguments.contains("--angel-theme-demo") ||
                    ProcessInfo.processInfo.arguments.contains("--angel-slider-legacy") {
            UserDefaults.standard.set(false, forKey: AdjustmentRulerPreference.storageKey)
        }
        if ProcessInfo.processInfo.arguments.contains("--angel-glass-demo") {
            UserDefaults.standard.set(EditorTheme.angelGlass.rawValue, forKey: EditorTheme.storageKey)
        } else if ProcessInfo.processInfo.arguments.contains("--angel-slider-classic") {
            UserDefaults.standard.set(EditorTheme.classic.rawValue, forKey: EditorTheme.storageKey)
        } else if ProcessInfo.processInfo.arguments.contains("--angel-theme-demo") {
            UserDefaults.standard.set(EditorTheme.cuteAngel.rawValue, forKey: EditorTheme.storageKey)
        }
#endif
    }

    private var theme: EditorTheme { EditorTheme(rawValue: appearance) ?? .classic }

    var body: some Scene {
        WindowGroup {
            Group {
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--angel-playlist-bulk-ui-test") { DebugPlaylistUIHost() }
                else { EditorView() }
#else
                EditorView()
#endif
            }
                .preferredColorScheme(.dark)
                .environment(\.editorPalette, theme.palette)
                .tint(theme.palette.mint)
        }
    }
}
