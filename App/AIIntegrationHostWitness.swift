// SPDX-License-Identifier: MIT
#if DEBUG
import SwiftUI
import UIKit

/// The mounted panel reports its own nonzero layout; the marker uses the
/// actual UIKit scene orientation and size, not a simulated screenshot crop.
@MainActor
enum AIIntegrationHostWitness {
    static func mark(_ name: String, panelSize: CGSize) async {
        guard panelSize.width >= 100, panelSize.height >= 80 else { return }
        for _ in 0..<20 {
            guard !Task.isCancelled else { return }
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }), scene.interfaceOrientation == .landscapeRight {
                let size = scene.coordinateSpace.bounds.size
                if size.width > size.height, size.width >= 500 {
                    let marker = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                    try? Data("landscapeRight \(size.width)x\(size.height)".utf8).write(to: marker, options: .atomic)
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
#endif
