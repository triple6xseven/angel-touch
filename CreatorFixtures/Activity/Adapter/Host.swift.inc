    // Activities are derived from the live window. Only operation identities,
    // never rendered results or player instances, are held by confirmations.
    @MainActor private var activityItems: [ActivityDockItem] {
        let epoch = desk.workspaceEpoch
        func current() -> Bool {
            desk.workspaceEpoch == epoch && desk.busy == nil
        }
        func projectReady() -> Bool {
            current() && desk.isProjectOpen
        }

        var result = ActivityDockItem.jobs(
            exports: backgroundMovie, crops: fastCrop,
            openExports: {
                guard current(), !showFastCrop else { return }
                showBackgroundMovies = true
            },
            openCrops: {
                guard current(), !showBackgroundMovies else { return }
                showFastCrop = true
            }
        )

        if desk.isProjectOpen, let progress = desk.scanStatus, let id = desk.activityScanID {
            result.append(.init(
                slot: .scan, token: id.uuidString, phase: .working,
                title: NSLocalizedString(progress.title, comment: ""),
                completed: progress.completed, total: progress.total,
                primary: .init(actText("Cancel scan"), "xmark.circle", confirm: true) {
                    guard projectReady(), desk.activityScanID == id, desk.scanStatus != nil else { return }
                    desk.cancelScan()
                }
            ))
        }

        if desk.isProjectOpen, let batch = desk.pendingImport, batch.epoch == epoch, !batch.assets.isEmpty {
            let ids = batch.assets.map(\.id)
            func stillPrepared() -> Bool {
                guard projectReady(), let pending = desk.pendingImport else { return false }
                return pending.epoch == epoch && pending.assets.map(\.id) == ids
            }
            result.append(.init(
                slot: .prepared, token: ids.map(\.uuidString).joined(separator: "-"), phase: .ready,
                title: actFormat("%lld prepared items", Int64(ids.count)),
                primary: .init(actText("Add to timeline"), "plus.circle") {
                    Task { @MainActor in
                        guard stillPrepared() else { return }
                        await desk.applyPreparedImport()
                    }
                },
                secondary: .init(actText("Discard"), "trash", confirm: true) {
                    guard stillPrepared() else { return }
                    desk.discardPreparedImport()
                }
            ))
        }

        if desk.isProjectOpen, let request = desk.pendingHighlights {
            let id = request.id
            result.append(.init(
                slot: .moments, token: id.uuidString, phase: .ready,
                title: actText("Moments ready"), detail: request.asset.filename,
                primary: .init(actText("Review"), "sparkles") {
                    guard projectReady(), desk.pendingHighlights?.id == id else { return }
                    desk.reviewHighlights()
                }
            ))
        }

        if desk.isProjectOpen, let request = desk.pendingCaptions {
            let id = request.id
            result.append(.init(
                slot: .captions, token: id.uuidString, phase: .ready,
                title: actText("Captions ready"), detail: request.asset.filename,
                primary: .init(actText("Review"), "captions.bubble") {
                    guard projectReady(), desk.pendingCaptions?.id == id else { return }
                    desk.reviewCaptions()
                }
            ))
        }

        if desk.isProjectOpen, let crop = desk.pendingCrop, crop.source.epoch == epoch {
            let id = crop.activityID
            result.append(.init(
                slot: .border, token: id.uuidString, phase: .ready,
                title: actText("Border crop ready"), detail: crop.source.asset.filename,
                primary: .init(actText("Review"), "crop") {
                    guard projectReady(), desk.pendingCrop?.activityID == id else { return }
                    openCropReview()
                },
                secondary: .init(actText("Discard"), "trash", confirm: true) {
                    guard projectReady(), desk.pendingCrop?.activityID == id else { return }
                    desk.clearCropReview()
                }
            ))
        }

        if desk.isProjectOpen, let message = desk.scanNotice {
            result.append(.init(
                slot: .scanNotice, token: message, phase: .warning,
                title: actText("Scan update"), detail: NSLocalizedString(message, comment: ""),
                primary: .init(actText("Dismiss"), "xmark") {
                    guard projectReady(), desk.scanNotice == message else { return }
                    desk.clearScanNotice()
                }
            ))
        }

        if let message = desk.note {
            result.append(.init(
                slot: .notice, token: message, phase: .info,
                title: actText("Workspace update"), detail: NSLocalizedString(message, comment: ""),
                primary: .init(actText("Dismiss"), "xmark") {
                    guard current(), desk.note == message else { return }
                    desk.note = nil
                }
            ))
        }
        return result
    }
