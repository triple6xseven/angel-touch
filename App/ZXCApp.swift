import SwiftUI

@main
struct ZXCApp: App {
    @AppStorage(EditorTheme.storageKey) private var appearance = EditorTheme.classic.rawValue
    init() {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--angel-experimental-glass") {
            UserDefaults.standard.set(EditorTheme.experimentalGlass.rawValue, forKey: EditorTheme.storageKey)
        } else if ProcessInfo.processInfo.arguments.contains("--angel-theme-demo") {
            UserDefaults.standard.set(EditorTheme.cuteAngel.rawValue, forKey: EditorTheme.storageKey)
        }
#endif
    }

    private var theme: EditorTheme { EditorTheme(rawValue: appearance) ?? .classic }

    var body: some Scene {
        WindowGroup {
            EditorView()
                .preferredColorScheme(.dark)
                .environment(\.editorPalette, theme.palette)
                .tint(theme.palette.mint)
        }
    }
}
