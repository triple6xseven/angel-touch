import SwiftUI

@main
struct ZXCApp: App {
    var body: some Scene {
        WindowGroup {
            EditorView()
                .preferredColorScheme(.dark)
                .tint(EditorPalette.mint)
        }
    }
}
