// SPDX-License-Identifier: MIT
@preconcurrency import Foundation
import CoreTransferable
import UniformTypeIdentifiers
import PhotosUI
import SwiftUI
import EditingCore

/// Dedicated temporary paths; no user names or photo identifiers persist.
enum BatchCutoutProvider {
    static var temporaryRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("angel-batch-provider-v1", isDirectory: true)
    }

    /// The imported file is valid only inside this callback. The selected
    /// Photos representation is copied without format conversion.
    struct Picked: Transferable {
        let lease: BatchCutoutProviderLease
        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(importedContentType: .image) { received in
                let source = received.file, root = temporaryRoot
                let worker = Task.detached(priority: .userInitiated) {
                    try BatchCutoutProviderLease.copy(source, root: root)
                }
                let lease = try await withTaskCancellationHandler(operation: {
                    try await worker.value
                }, onCancel: { worker.cancel() })
                return Picked(lease: lease)
            }
        }
    }

    @MainActor
    static func photo(_ item: PhotosPickerItem) async throws -> BatchCutoutProviderLease {
        guard let picked = try await item.loadTransferable(type: Picked.self) else {
            throw BatchCutoutRenderFailure(.providerUnavailable)
        }
        return picked.lease
    }

    /// Security-scoped Files URLs are resolved only when staging one item.
    /// Keep the scope through coordinated read and bounded copy; no bookmark
    /// or user path is stored in the durable journal.
    static func file(_ url: URL, root: URL = temporaryRoot) async throws -> BatchCutoutProviderLease {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            var error: NSError?
            var result: Result<BatchCutoutProviderLease, Error>?
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { readable in
                result = Result {
                    try Task.checkCancellation()
                    return try BatchCutoutProviderLease.copy(readable, root: root)
                }
            }
            try Task.checkCancellation()
            if let error { throw error }
            guard let result else { throw BatchCutoutRenderFailure(.providerUnavailable) }
            return try result.get()
        }
        return try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: {
            worker.cancel()
            coordinator.cancel()
        })
    }
}
