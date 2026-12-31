import SwiftUI

/// Separate disposable qualification app; never opens production workspaces.
@main
struct AudioSyncFixtureHost:App {
    var body: some Scene { WindowGroup { Text("Audio Sync qualification") } }
}
