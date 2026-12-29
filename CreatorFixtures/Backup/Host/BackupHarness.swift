// SPDX-License-Identifier: MIT
import SwiftUI

// Debug-only host. The fixture mounts the real panel without opening editor storage.
@main
struct BackupHarness: App {
    var body: some Scene {
        WindowGroup { BackupPreflightFixture() }
    }
}
