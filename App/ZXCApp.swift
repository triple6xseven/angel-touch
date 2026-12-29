import SwiftUI

@main
@MainActor
struct ZXCApp: App {
    @StateObject private var services = EditorWorkspaceServices()
    @AppStorage(EditorTheme.storageKey) private var appearance = EditorTheme.classic.rawValue
    init() {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--angel-theme-demo") {
            UserDefaults.standard.set(EditorTheme.cuteAngel.rawValue, forKey: EditorTheme.storageKey)
        }
#endif
    }

    private var theme: EditorTheme { EditorTheme(rawValue: appearance) ?? .classic }

    var body: some Scene {
        WindowGroup {
            EditorWorkspaceScene(services: services)
                .preferredColorScheme(.dark)
                .environment(\.editorPalette, theme.palette)
                .tint(theme.palette.mint)
        }
    }
}
