#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreVideo
import CoreGraphics
import EditingCore

/// Native end-to-end synthetic recorded-video fixture. Test tones are diagnostic
/// signals, not music; no footage, people, user media or external resources.
@MainActor
enum DebugHighlightSmoke {
    struct Receipt: Codable { let ok: Bool; let observations: [String] }
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    /// Durable DEBUG-only stage marker for process termination diagnostics.
    static func stage(_ label: String) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("zxc-smoke-stage")
        try? Data(label.utf8).write(to: path, options: .atomic)
        print("ZXC smoke stage: " + label)
    }

    static func run() async {
        let fm = FileManager.default
        do {
            let folder = try fm.url(for: .documentDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            let path = folder.appendingPathComponent("ZXC-highlight-receipt.json")
            try? fm.removeItem(at: path)
            var notes: [String] = []
            var success = false
            do {
                stage("highlight evidence")
                try await qualify(notes: &notes)
                stage("game event OCR")
                notes.append(try await DebugGameEventSmoke.run())
                stage("beat guide")
                notes.append(try await DebugBeatSmoke.run())
                stage("editor workspace")
                notes.append(try await DebugWorkspaceSmoke.run())
                stage("caption burn fixture")
                notes.append(try await DebugCaptionBurnSmoke.run())
                stage("all assertions passed")
                success = true
            } catch {
                notes.append("Failure: " + error.localizedDescription)
            }
            let bytes = try JSONEncoder().encode(Receipt(ok: success, observations: notes))
            try bytes.write(to: path, options: .atomic)
            print("ZXC highlight smoke: " + String(decoding: bytes, as: UTF8.self))
        } catch { print("ZXC highlight smoke receipt failed: \(error)") }
    }

    private static func qualify(notes: inout [String]) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-highlight-"+UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let video = root.appendingPathComponent("video.mov")
        let audio = root.appendingPathComponent("evidence.wav")
        let muxed = root.appendingPathComponent("synthetic.mp4")
        try await writeVideo(video)
        try writeAudio(audio)
        let direct = try await AudioEvidence.samples(url: audio, start: 10.31, duration: 0.53)
        guard direct.count == 3, let first = direct.first, let last = direct.last,
              abs(first.time - 0.125) < 0.002, abs(last.time - 0.515) < 0.002,
              direct.allSatisfy({ sample in
                  guard let rms = sample.audioRMS else { return false }
                  return rms > 0.54 && rms < 0.62
              }) else {
            throw Failure(detail: "Anti-phase stereo partial-bin RMS or range alignment did not match.")
        }
        notes.append("Anti-phase stereo retains RMS with three disjoint partial-range bins.")
        try await mux(video: video, audio: audio, target: muxed)
        let asset = try await MediaPipeline.importFile(muxed)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks)
        let originalURL = try MediaPipeline.mediaURL(for: asset)
        // The small synthetic fixture may be compared byte-for-byte; never
        // read a user's real recording wholesale in this diagnostic.
        let originalBytes = try Data(contentsOf: originalURL)
        let originalClip = clip
        let freshStarted = ProcessInfo.processInfo.systemUptime
        let full = try await HighlightScan.suggest(asset: asset, clip: clip, profile: .highlights)
        let freshMS = (ProcessInfo.processInfo.systemUptime - freshStarted) * 1_000
        guard !full.cacheHit, full.observationCount > 0 else {
            throw Failure(detail: "A distinct imported asset must start with a nonempty fresh evidence scan.")
        }
        let repeatedStarted = ProcessInfo.processInfo.systemUptime
        let repeated = try await HighlightScan.suggest(asset: asset, clip: clip, profile: .highlights)
        let repeatedMS = (ProcessInfo.processInfo.systemUptime - repeatedStarted) * 1_000
        guard repeated.cacheHit, repeated.observationCount == full.observationCount,
              repeated.suggestions == full.suggestions else {
            throw Failure(detail: "Repeat highlight analysis did not reuse exactly the same observations and suggestions.")
        }
        notes.append("Fresh evidence: \(full.observationCount) observations; second same-profile query was a cache hit with exactly equal suggestions.")
        notes.append(String(format: "Monotonic elapsed: fresh highlights %.3f ms; repeat highlights %.3f ms.", freshMS, repeatedMS))
        let results = full.suggestions
        for hit in results {
            notes.append("Candidate \(hit.peakTime)s [\(hit.start), \(hit.end)] score \(hit.score) cues \(hit.evidence.map(\.rawValue))")
        }
        let trueEvent = results.filter { $0.peakTime >= 10.0 && $0.peakTime <= 13.2 &&
            $0.evidence.contains(.audio) && $0.evidence.contains(.motion) }
        guard trueEvent.count == 1, results.count == 1,
              let selected = trueEvent.first, selected.start <= 11.5, selected.end >= 11.0 else {
            throw Failure(detail: "Expected exactly one dual-cue suggestion near 11s; audio-only at 6s and motion-only at 16s must not be suggested.")
        }
        notes.append("One dual-cue video suggestion; two negative-control single-cue events suppressed.")

        // The separate motion profile can reuse a full tape but must not
        // interpret sound-only peaks as visual activity.
        let motionFromFull = try await HighlightScan.suggest(asset: asset, clip: clip, profile: .motionPicks)
        guard motionFromFull.cacheHit, motionFromFull.audioCount == 0,
              motionFromFull.suggestions.contains(where: { (10...13).contains($0.peakTime) }),
              motionFromFull.suggestions.contains(where: { (16...19).contains($0.peakTime) }),
              !motionFromFull.suggestions.contains(where: { (5...7).contains($0.peakTime) }),
              motionFromFull.suggestions.allSatisfy({ $0.evidence == [.motion] }) else {
            throw Failure(detail: "Motion picks failed to distinguish observed moving shots from an audio-only peak.")
        }
        // Scan actual video-only media, not fabricated timestamp samples. A
        // motion-only cache hit must not contaminate the dual-cue cache.
        let silent = try await MediaPipeline.importFile(video)
        defer { try? MediaPipeline.discardUncommittedImport(silent) }
        let silentClip = Clip(assetID: silent.id, sourceDurationTicks: silent.durationTicks)
        let silentURL = try MediaPipeline.mediaURL(for: silent)
        let silentBytes = try Data(contentsOf: silentURL)
        let freshMotion = try await HighlightScan.suggest(asset: silent, clip: silentClip, profile: .motionPicks)
        let repeatedMotion = try await HighlightScan.suggest(asset: silent, clip: silentClip, profile: .motionPicks)
        guard !freshMotion.cacheHit, repeatedMotion.cacheHit,
              freshMotion.audioCount == 0, freshMotion.motionCount > 0,
              freshMotion.suggestions == repeatedMotion.suggestions,
              freshMotion.suggestions.contains(where: { (16...19).contains($0.peakTime) }) else {
            throw Failure(detail: "Silent motion-only decode/repeat did not return real moving shots.")
        }
        let strictSilent = try await HighlightScan.suggest(asset: silent, clip: silentClip, profile: .highlights)
        guard !strictSilent.cacheHit, strictSilent.reusedMotion,
              strictSilent.motionCount == freshMotion.motionCount, strictSilent.suggestions.isEmpty else {
            throw Failure(detail: "Motion-only cache incorrectly became a full audio/motion cache or minted a dual-cue event.")
        }
        let silentProject = Project(assets: [silent], clips: [silentClip], canvasWidth: 320, canvasHeight: 180)
        guard let motionReview = HighlightReviewRequest(original: silentClip, asset: silent, project: silentProject,
            suggestions: freshMotion.suggestions, profile: .motionPicks) else {
            throw Failure(detail: "Observed motion could not be represented in review.")
        }
        let motionIndices = HighlightDraftPlanner.select(durations: motionReview.candidates.map(\.durationTicks),
            scores: motionReview.candidates.map(\.rankScore), budgetTicks: 9000)
        let silentDraft = try motionReview.montageProject(ids: motionIndices.map { motionReview.candidates[$0].id })
        let rendered = try await MediaPipeline.prepare(silentDraft, fullResolutionStills: true)
        let silentMP4 = root.appendingPathComponent("motion-only-draft.mp4")
        try await MediaPipeline.export(rendered, to: silentMP4)
        let output = AVURLAsset(url: silentMP4)
        let outputDuration = try await output.load(.duration).seconds
        let expectedDuration = Double(silentDraft.clips.reduce(Int64.zero) { $0 + $1.sourceDurationTicks }) / Double(Project.timescale)
        guard !motionIndices.isEmpty, outputDuration <= 15.1, abs(outputDuration - expectedDuration) < 0.1,
              !(try await output.loadTracks(withMediaType: .video)).isEmpty,
              (try await output.loadTracks(withMediaType: .audio)).isEmpty,
              silentProject.clips == [silentClip], try Data(contentsOf: silentURL) == silentBytes else {
            throw Failure(detail: "Video-only motion draft did not export the reviewed whole intervals or preserve original bytes.")
        }
        notes.append("Native silent video: motion-only candidates at actual moving intervals, separate repeat cache, dual-cue negative intact, real MP4 \(outputDuration)s, no audio invented.")

        // An explicitly selected quiet shot is not an inferred event. Use
        // an exact source interval absent from the observed motion candidates,
        // render it through the same review/export path, and decode its image.
        let pinStart: Int64 = 1950 // 3.25s, inside the static grey fixture
        let pinLength: Int64 = 1200
        guard !motionReview.candidates.contains(where: {
            $0.sourceStartTicks < pinStart + pinLength &&
                pinStart < $0.sourceStartTicks + $0.durationTicks
        }), let pinned = motionReview.withPin(offset: pinStart, duration: pinLength),
              let shot = pinned.candidates.first, shot.isPinned, shot.suggestion == nil,
              shot.sourceStartTicks == pinStart, shot.durationTicks == pinLength,
              let pinnedIDs = pinned.draftIDs(budgetTicks: 9000), pinnedIDs.contains(shot.id),
              pinned.draftIDs(budgetTicks: pinLength - 1) == nil,
              pinned.draftIDs(budgetTicks: pinLength) == [shot.id],
              motionReview.withPin(offset: silentClip.sourceDurationTicks, duration: 1) == nil
        else { throw Failure(detail: "A quiet user-selected shot vanished, became evidence, or was shortened to fit.") }
        let pinnedDraft = try pinned.montageProject(ids: pinnedIDs)
        guard pinnedDraft.clips.first?.sourceStartTicks == pinStart,
              pinnedDraft.clips.first?.sourceDurationTicks == pinLength,
              pinnedDraft.clips.first?.timelineStartTicks == 0,
              pinnedDraft.clips.count >= 2,
              pinnedDraft.clips.reduce(Int64.zero, { $0 + $1.sourceDurationTicks }) <= 9000
        else { throw Failure(detail: "Pin was not in the native draft's exact chronological range.") }
        // Verify a pin can be made even if the scanner emitted zero candidates.
        guard let blank = HighlightReviewRequest(original: silentClip, asset: silent, project: silentProject,
                                                 suggestions: [], profile: .motionPicks),
              let manual = blank.withPin(offset: pinStart, duration: pinLength),
              let manualIDs = manual.draftIDs(budgetTicks: 9000), manualIDs.count == 1,
              try manual.montageProject(ids: manualIDs).clips.first?.sourceStartTicks == pinStart
        else { throw Failure(detail: "A source with zero candidates cannot be pinned manually.") }

        let pinnedMedia = try await MediaPipeline.prepare(pinnedDraft, fullResolutionStills: true)
        let pinnedMP4 = root.appendingPathComponent("pinned-draft.mp4")
        try await MediaPipeline.export(pinnedMedia, to: pinnedMP4)
        let pinnedOutput = AVURLAsset(url: pinnedMP4)
        let pinOutputDuration = try await pinnedOutput.load(.duration).seconds
        let pinExpectedDuration = Double(pinnedDraft.clips.reduce(Int64.zero) { $0 + $1.sourceDurationTicks }) / Double(Project.timescale)
        let actual = try await thumbnail(pinnedOutput, at: 0.75)
        let pinPreview = try await MediaPipeline.prepare(pinned.previewProject(shot))
        let previewItem = pinPreview.makePlayerItem()
        let preview = try await thumbnail(previewItem.asset, at: 0.75, composition: previewItem.videoComposition)
        let source = try await thumbnail(AVURLAsset(url: silentURL), at: 4.0)
        let moving = try await thumbnail(AVURLAsset(url: silentURL), at: 11.0)
        guard abs(pinOutputDuration - pinExpectedDuration) < 0.1,
              thumbnailDifference(actual, source) < 10, thumbnailDifference(actual, preview) < 10,
              thumbnailDifference(actual, moving) > 25,
              silentProject.clips == [silentClip], try Data(contentsOf: silentURL) == silentBytes
        else { throw Failure(detail: "Exported pin failed decoded quiet-shot comparison or modified the source.") }
        notes.append("Native pinned draft: quiet 3.25–5.25s source interval retained with no fabricated evidence, preview and real MP4 frame matched the quiet source rather than moving checkerboard, original unchanged.")

        // Reuse the measurements but change what they mean: removal of known
        // quiet intervals proposes the retained windows, not the quiet gaps.
        // Our fixture contains known quiet < .03 RMS, nearly static video,
        // sound-only, motion-only, and paired events. No generated evidence
        // or fabricated zeroes are passed directly into the planner.
        let pacingStarted = ProcessInfo.processInfo.systemUptime
        let quiet = try await HighlightScan.suggest(asset: asset, clip: clip, profile: .removeSilence)
        let pacingMS = (ProcessInfo.processInfo.systemUptime - pacingStarted) * 1_000
        notes.append(String(format: "Monotonic elapsed: cached cross-profile pacing %.3f ms.", pacingMS))
        guard quiet.cacheHit, quiet.observationCount == full.observationCount else {
            throw Failure(detail: "Switching to remove silence must reuse the measured evidence tape.")
        }
        let keep = quiet.suggestions
        let seconds = Double(clip.sourceDurationTicks) / Double(Project.timescale)
        guard !keep.isEmpty,
              keep.allSatisfy({ $0.start.isFinite && $0.end.isFinite &&
                  $0.start >= 0 && $0.start < $0.end && $0.end <= seconds }),
              zip(keep, keep.dropFirst()).allSatisfy({ $0.0.end <= $0.1.start }),
              keep.reduce(0.0, { $0 + $1.end - $1.start }) < seconds else {
            throw Failure(detail: "Known quiet spans should produce nonempty, ordered, bounded retained windows.")
        }
        for time in [6.5, 11.5, 17.5] {
            guard keep.contains(where: { $0.start <= time && time < $0.end }) else {
                throw Failure(detail: "Remove silence discarded known activity at \(time)s (one cue alone is enough to protect it).")
            }
        }
        let quietProbes = [3.0, 8.5, 14.5]
        let removed = quietProbes.filter { time in
            !keep.contains(where: { $0.start <= time && time < $0.end })
        }
        // Native decode uncertainty can legitimately protect a bin. Require
        // real evidence of removing a quiet interior without insisting that
        // every theoretically quiet bin was observed by the decoder.
        guard !removed.isEmpty else {
            throw Failure(detail: "Remove silence failed to exclude any synthetic quiet interior.")
        }
        notes.append("Remove silence kept all three active probes and excluded \(removed.count)/3 quiet interior probes.")
        let wholeProject = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        guard let pacing = HighlightReviewRequest(original: clip, asset: asset, project: wholeProject,
                suggestions: keep, profile: .removeSilence, cacheHit: quiet.cacheHit,
                observationCount: quiet.observationCount),
              pacing.candidates.count == keep.count else {
            throw Failure(detail: "Pacing review did not preserve all proposed retained windows.")
        }
        let scale = Double(Project.timescale)
        for (window, candidate) in zip(keep, pacing.candidates) {
            let from = Int64((window.start * scale).rounded())
            let to = Int64((window.end * scale).rounded())
            let preview = pacing.previewProject(candidate)
            guard candidate.sourceStartTicks == clip.sourceStartTicks + from,
                  candidate.durationTicks == to - from,
                  candidate.sourceStartTicks + candidate.durationTicks <= clip.sourceStartTicks + clip.sourceDurationTicks,
                  preview.clips.first?.sourceStartTicks == candidate.sourceStartTicks,
                  preview.clips.first?.sourceDurationTicks == candidate.durationTicks else {
                throw Failure(detail: "Pacing review did not map a retained window to its exact source ticks.")
            }
            try preview.validate()
        }
        notes.append("Remove silence reused \(quiet.observationCount) observations; retained ordered windows: " +
                     keep.map { "[\($0.start), \($0.end))" }.joined(separator: ", "))
        // The separate, direct montage-export action uses the same transient
        // project builder as the review sheet, without editing the workspace.
        let montage = try pacing.montageProject(ids: pacing.candidates.map(\.id))
        let orderedMontage = montage.clips.sorted { $0.timelineStartTicks < $1.timelineStartTicks }
        var endTick: Int64 = 0
        guard orderedMontage.count == pacing.candidates.count else {
            throw Failure(detail: "Montage must include all accepted review windows.")
        }
        for item in orderedMontage {
            guard item.timelineStartTicks == endTick, item.assetID == asset.id,
                  item.visualLayout == clip.visualLayout else {
                throw Failure(detail: "Direct montage is not gapless or lost the source framing.")
            }
            endTick += item.sourceDurationTicks
        }
        guard endTick > 0, endTick < clip.sourceDurationTicks else {
            throw Failure(detail: "Direct montage duration did not shorten the source.")
        }
        let montageURL = root.appendingPathComponent("direct-montage.mp4")
        let render = try await MediaPipeline.prepare(montage)
        try await MediaPipeline.export(render, to: montageURL)
        let actualMontage = AVURLAsset(url: montageURL)
        let actualDuration = try await actualMontage.load(.duration).seconds
        let actualAudio = try await actualMontage.loadTracks(withMediaType: .audio)
        guard actualDuration.isFinite, abs(actualDuration - Double(endTick) / scale) <= 0.1,
              !actualAudio.isEmpty else {
            throw Failure(detail: "Exported montage has wrong duration or missing audio.")
        }
        notes.append("Direct gapless montage MP4 verified: \(actualDuration)s, original project unchanged.")

        let trimmed = Clip(assetID: asset.id, sourceStartTicks: Int64(Project.timescale)*8,
                           sourceDurationTicks: Int64(Project.timescale)*7)
        let changedRange = try await HighlightScan.suggest(asset: asset, clip: trimmed, profile: .highlights)
        guard !changedRange.cacheHit, changedRange.observationCount > 0 else {
            throw Failure(detail: "A different source range incorrectly reused full-clip evidence.")
        }
        let inner = changedRange.suggestions
        guard inner.count == 1, let localized = inner.first,
              localized.peakTime >= 2.0, localized.peakTime <= 5.2,
              localized.start >= 0, localized.end <= 7 else {
            throw Failure(detail: "Trimmed highlight timestamps were not relative to the selected source range.")
        }
        let project = Project(assets: [asset], clips: [trimmed], canvasWidth: 320, canvasHeight: 180)
        guard let review = HighlightReviewRequest(original: trimmed, asset: asset, project: project, suggestions: inner),
              let candidate = review.candidates.first,
              candidate.sourceStartTicks >= trimmed.sourceStartTicks,
              candidate.sourceStartTicks + candidate.durationTicks <= trimmed.sourceStartTicks + trimmed.sourceDurationTicks,
              review.previewProject(candidate).clips.first?.sourceStartTicks == candidate.sourceStartTicks else {
            throw Failure(detail: "Highlight review did not correctly project relative suggestions to real source ticks.")
        }
        try review.previewProject(candidate).validate()
        notes.append("Trimmed 8–15s event at \(localized.peakTime)s; review converts to actual source ticks.")
        let draftBudget = Int64(Project.timescale) * 15
        let draftIndices = HighlightDraftPlanner.select(durations: review.candidates.map(\.durationTicks),
            scores: review.candidates.map(\.rankScore), budgetTicks: draftBudget)
        let draft = try review.montageProject(ids: draftIndices.map { review.candidates[$0].id })
        guard draft.clips.count == 1, let draftClip = draft.clips.first,
              draftClip.timelineStartTicks == 0, draftClip.sourceStartTicks == candidate.sourceStartTicks,
              draftClip.sourceDurationTicks == candidate.durationTicks,
              draftClip.sourceDurationTicks <= draftBudget,
              project.clips == [trimmed], try Data(contentsOf: originalURL) == originalBytes
        else { throw Failure(detail: "First draft lost its original whole interval or modified its source.") }
        notes.append("First-draft montage preserves the exact whole reviewed source interval and fits its ceiling.")

        // A one-tick offset with the same duration may produce nearly the
        // same semantic ranking, but its exact source clock/key is different.
        // A second scan of that exact key is required to hit the new tape.
        let shifted = Clip(assetID: asset.id, sourceStartTicks: trimmed.sourceStartTicks + 1,
                           sourceDurationTicks: trimmed.sourceDurationTicks)
        let shiftedFirst = try await HighlightScan.suggest(asset: asset, clip: shifted, profile: .highlights)
        guard !shiftedFirst.cacheHit, shiftedFirst.observationCount > 0,
              !shiftedFirst.suggestions.isEmpty,
              shiftedFirst.suggestions.allSatisfy({ $0.start >= 0 && $0.start < $0.end &&
                  $0.end <= 7 && $0.peakTime >= $0.start && $0.peakTime < $0.end }) else {
            throw Failure(detail: "One-tick shifted trim must miss the old exact key and remain source-relative.")
        }
        let shiftedAgain = try await HighlightScan.suggest(asset: asset, clip: shifted, profile: .highlights)
        guard shiftedAgain.cacheHit, shiftedAgain.observationCount == shiftedFirst.observationCount,
              shiftedAgain.suggestions == shiftedFirst.suggestions,
              clip == originalClip, project.clips == [trimmed], wholeProject.clips == [clip],
              try Data(contentsOf: originalURL) == originalBytes else {
            throw Failure(detail: "Shifted key replay changed evidence, source bytes or the source clip/project ranges.")
        }
        notes.append("Shift by one source tick: cache miss, exact repeat hit, original file byte-identical and clip ranges unchanged.")
        try await qualifyCaptions(asset: asset, clip: trimmed, root: root,
                                  originalURL: originalURL, originalBytes: originalBytes, notes: &notes)
        try await qualifyCacheClear(asset:asset,clip:clip,originalURL:originalURL,originalBytes:originalBytes,
                                    silent:silent,silentClip:silentClip,silentURL:silentURL,silentBytes:silentBytes,
                                    expectedFull:full.suggestions,expectedMotion:freshMotion.suggestions,notes:&notes)
    }

    private static func qualifyCacheClear(asset:MediaAsset,clip:Clip,originalURL:URL,originalBytes:Data,
                                          silent:MediaAsset,silentClip:Clip,silentURL:URL,silentBytes:Data,
                                          expectedFull:[HighlightSuggestion],expectedMotion:[HighlightSuggestion],
                                          notes:inout [String]) async throws {
        let cache=EvidenceCache.shared
        try await cache.clear()
        let motion=try await HighlightScan.suggest(asset:silent,clip:silentClip,profile:.motionPicks)
        let motionRepeat=try await HighlightScan.suggest(asset:silent,clip:silentClip,profile:.motionPicks)
        let motionOnlyUsage=try await cache.storageUsage()
        guard !motion.cacheHit,motionRepeat.cacheHit,motion.suggestions==expectedMotion,
              motionOnlyUsage.diskBytes==0,motionOnlyUsage.canClear,motionOnlyUsage.sessionEntries==1
        else{throw Failure(detail:"Motion-only cache must be clearable without reporting disk bytes.")}
        let assetMotion=try await HighlightScan.suggest(asset:asset,clip:clip,profile:.motionPicks)
        let full=try await HighlightScan.suggest(asset:asset,clip:clip,profile:.highlights)
        let fullRepeat=try await HighlightScan.suggest(asset:asset,clip:clip,profile:.highlights)
        let admitted=await cache.scanAdmission()
        let combinedUsage=try await cache.storageUsage()
        guard !assetMotion.cacheHit, !full.cacheHit, full.reusedMotion,
              full.motionCount == assetMotion.motionCount, fullRepeat.cacheHit, !fullRepeat.reusedMotion,
              full.suggestions==expectedFull, fullRepeat.suggestions==expectedFull,
              combinedUsage.diskBytes>0,combinedUsage.sessionEntries==3,
              let motionKey=EvidenceCache.key(for:silentURL,assetID:silent.id,startTicks:silentClip.sourceStartTicks,durationTicks:silentClip.sourceDurationTicks),
              let fullKey=EvidenceCache.key(for:originalURL,assetID:asset.id,startTicks:clip.sourceStartTicks,durationTicks:clip.sourceDurationTicks),
              let motionTape=await cache.loadMotion(motionKey,admitted:admitted),
              let fullTape=await cache.load(fullKey,admitted:admitted)
        else{throw Failure(detail:"Real full and motion-only evidence must remain distinct and reusable.")}
        try await cache.clear()
        let newAdmission=await cache.scanAdmission()
        guard newAdmission != admitted else{throw Failure(detail:"Clear did not retire the scan admission.")}
        // Recreate the publication ordering of an already admitted decoder
        // returning after Clear. The attempts use real previously decoded
        // tapes and the same production actor entry points as HighlightScan.
        await cache.store(fullTape,for:fullKey,admitted:admitted)
        await cache.storeMotion(motionTape,for:motionKey,admitted:admitted)
        let after=try await cache.storageUsage()
        let staleFull=await cache.load(fullKey,admitted:newAdmission)
        let staleMotion=await cache.loadMotion(motionKey,admitted:newAdmission)
        guard !after.canClear,after.sessionEntries==0,after.diskBytes==0,staleFull==nil,staleMotion==nil
        else{throw Failure(detail:"Clear left or resurrected cached evidence.")}
        let freshAgain=try await HighlightScan.suggest(asset:asset,clip:clip,profile:.highlights)
        let motionAgain=try await HighlightScan.suggest(asset:silent,clip:silentClip,profile:.motionPicks)
        guard !freshAgain.cacheHit,!motionAgain.cacheHit,
              freshAgain.suggestions==expectedFull,motionAgain.suggestions==expectedMotion,
              try Data(contentsOf:originalURL)==originalBytes,try Data(contentsOf:silentURL)==silentBytes
        else{throw Failure(detail:"Post-clear scan failed freshness, suggestions, or original bytes.")}
        try await cache.clear()
        notes.append("MOTION_TO_FULL_REUSE_V1: actual distinct video-only and sound/motion scans reused the exact visual channel with freshly inspected audio; full-cache hits remained distinct.")
        notes.append("ANALYSIS_CACHE_CLEAR_V1: actual video-only and sound/motion scans, repeat hits, zero disk bytes for motion-only with clearable session entry, both caches empty after Clear including stale admission writes, both fresh rescans identical results, source bytes intact.")
    }

    private static func qualifyCaptions(asset: MediaAsset, clip: Clip, root: URL,
                                        originalURL: URL, originalBytes: Data,
                                        notes: inout [String]) async throws {
        // This is the exact native extraction used for recognition, from a
        // synthetic selected range. CI never asks for Speech authorization or
        // runs a speech recognizer. Test tones are not a spoken transcript.
        let audioURL = root.appendingPathComponent("caption-range.m4a")
        let extractionStarted = ProcessInfo.processInfo.systemUptime
        try await SpeechTranscriber.extractAudio(asset: asset, clip: clip, to: audioURL)
        let extractionMS = (ProcessInfo.processInfo.systemUptime - extractionStarted) * 1_000
        let extracted = AVURLAsset(url: audioURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let extractedTime = try await extracted.load(.duration)
        let audioTracks = try await extracted.loadTracks(withMediaType: .audio)
        let videoTracks = try await extracted.loadTracks(withMediaType: .video)
        let scale = Double(Project.timescale)
        let expectedDuration = Double(clip.sourceDurationTicks) / scale
        guard extractedTime.isNumeric, extractedTime.seconds.isFinite,
              abs(extractedTime.seconds - expectedDuration) <= 0.05,
              audioTracks.count == 1, videoTracks.isEmpty,
              let track = audioTracks.first else {
            throw Failure(detail: "Caption audio extraction must yield the selected audio-only duration.")
        }
        let audioRange = try await track.load(.timeRange)
        guard audioRange.start.isNumeric, audioRange.duration.isNumeric,
              abs(audioRange.start.seconds) <= 0.05,
              abs(audioRange.duration.seconds - expectedDuration) <= 0.05 else {
            throw Failure(detail: "Caption audio track did not begin at zero or span the selected source range.")
        }

        // Prove rebasing, not merely duration: relative 3.25s lies within the
        // fixture's original loud 11.25s region; relative 0.5s is quiet. A
        // mistakenly extracted first seven seconds would fail the loud probe.
        let quietAudio = try await AudioEvidence.samples(url: audioURL, start: 0.5, duration: 0.5)
        let loudAudio = try await AudioEvidence.samples(url: audioURL, start: 3.25, duration: 0.5)
        guard quietAudio.count == 2, loudAudio.count == 2,
              quietAudio.allSatisfy({ $0.audioRMS.map { $0 < 0.10 } ?? false }),
              loudAudio.allSatisfy({ $0.audioRMS.map { $0 > 0.30 } ?? false }) else {
            throw Failure(detail: "Caption audio extraction did not preserve the selected source's quiet and loud probes.")
        }
        notes.append(String(format: "Caption audio: %.3fs audio-only M4A, correct source offset and zero-based track, %.3f ms extraction.",
                            extractedTime.seconds, extractionMS))

        // These are invented word timings, not Speech output. Generate two
        // separated cues and replace captions inside the selected range only.
        let first = CaptionWord(timestamp: 0.5, duration: 0.5, text: "First")
        let second = CaptionWord(timestamp: 3.25, duration: 0.75, text: "Second")
        let generated = CaptionTimeline.cues(words: [first, second],
            sourceStartTicks: clip.sourceStartTicks, sourceDurationTicks: clip.sourceDurationTicks)
        let unit = Int64(Project.timescale)
        guard generated.count == 2,
              generated.map(\.startTicks) == [8 * unit + 300, 11 * unit + 150],
              generated.map(\.durationTicks) == [300, 450],
              generated.map(\.text) == ["First", "Second"] else {
            throw Failure(detail: "Synthetic relative word times were not rebased to exact source captions.")
        }

        var captioned = asset
        captioned.captionCues = [
            CaptionCue(startTicks: unit, durationTicks: 300, text: "Before"),
            CaptionCue(startTicks: 9 * unit + 300, durationTicks: 300, text: "Stale"),
            CaptionCue(startTicks: 16 * unit, durationTicks: 300, text: "After")
        ]
        var work = Project(assets: [captioned], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        try work.validate()
        try work.replaceCaptions(assetID: captioned.id, sourceStartTicks: clip.sourceStartTicks,
                                 sourceDurationTicks: clip.sourceDurationTicks, with: generated)
        let stored = work.assets.first?.captionCues ?? []
        guard stored.map(\.text) == ["Before", "First", "Second", "After"],
              stored.map(\.startTicks) == [unit, 8 * unit + 300, 11 * unit + 150, 16 * unit],
              stored.map(\.durationTicks) == [300, 300, 450, 300] else {
            throw Failure(detail: "Range-limited caption replacement lost unrelated cues or kept the stale cue.")
        }

        // Exercise real timeline edits, not precomputed projection records.
        // A duplicate follows the original 7s clip. A second duplicate is
        // non-ripple trimmed at 8.75–9.25, retaining only the latter half of
        // the first caption at timeline 14.75–15.0.
        _ = try work.duplicate(clipID: clip.id)
        let cropped = try work.duplicate(clipID: clip.id)
        try work.trim(clipID: cropped, sourceStartTicks: 8 * unit + 450, sourceDurationTicks: 300)
        try work.validate()
        let projected = try CaptionTimeline.projected(project: work)
        let expectedStarts: [Int64] = [300, 3 * unit + 150, 7 * unit + 300,
                                      10 * unit + 150, 14 * unit + 450]
        guard projected.map(\.startTicks) == expectedStarts,
              projected.map(\.durationTicks) == [300, 450, 300, 450, 150],
              projected.map(\.text) == ["First", "Second", "First", "Second", "First"],
              projected.allSatisfy({ $0.track == clip.track }),
              CaptionTimeline.activeText(at: 299, cues: projected).isEmpty,
              CaptionTimeline.activeText(at: 300, cues: projected) == "First",
              CaptionTimeline.activeText(at: 600, cues: projected).isEmpty,
              CaptionTimeline.activeText(at: 10 * unit + 150, cues: projected) == "Second",
              CaptionTimeline.activeText(at: 14 * unit + 450, cues: projected) == "First",
              CaptionTimeline.activeText(at: 15 * unit, cues: projected).isEmpty else {
            throw Failure(detail: "Projected or active captions no longer match duplicate/trim source boundaries.")
        }

        let previewIndex = CaptionPreviewIndex(cues: projected)
        for tick in 0...(16 * unit) {
            guard previewIndex.activeText(at: tick) == CaptionTimeline.activeText(at: tick, cues: projected) else {
                throw Failure(detail: "Indexed caption preview diverged from canonical projection at tick \(tick).")
            }
        }
        notes.append("Caption preview index agrees with the canonical projection over 9,601 ticks.")
        let srt = try CaptionTimeline.srt(project: work)
        let lines = srt.split(whereSeparator: \.isNewline).map(String.init)
        guard lines == [
            "1", "00:00:00,500 --> 00:00:01,000", "First",
            "2", "00:00:03,250 --> 00:00:04,000", "Second",
            "3", "00:00:07,500 --> 00:00:08,000", "First",
            "4", "00:00:10,250 --> 00:00:11,000", "Second",
            "5", "00:00:14,750 --> 00:00:15,000", "First"
        ], work.assets.count == 1, work.clips.count == 3,
              try Data(contentsOf: originalURL) == originalBytes else {
            throw Failure(detail: "SRT timestamps differ from the actual projected timeline, or the source media changed.")
        }
        notes.append("Caption timeline: two synthetic source cues; preserved out-of-range captions, exact duplicated and clipped projection, active half-open intervals and five exact SRT entries. Original media unchanged. No speech recognition or authorization used.")
    }

    private static func writeAudio(_ path: URL) throws {
        let rate = 16_000, seconds = 20, count = rate * seconds
        var data = Data()
        data.reserveCapacity(44 + count*4)
        func text(_ s: String) { data.append(contentsOf: s.utf8) }
        func u32(_ v: UInt32) { var q = v.littleEndian; withUnsafeBytes(of: &q) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var q = v.littleEndian; withUnsafeBytes(of: &q) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(UInt32(36 + count*4)); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(2); u32(UInt32(rate)); u32(UInt32(rate*4)); u16(4); u16(16)
        text("data"); u32(UInt32(count*4))
        for index in 0..<count {
            let t = Double(index) / Double(rate)
            let loud = (6..<7).contains(t) || (10.25..<12.75).contains(t)
            let scale = loud ? 0.82 : 0.022
            let sample = Int16((sin(t * 2 * .pi * 440) * scale * Double(Int16.max)).rounded())
            u16(UInt16(bitPattern: sample)); u16(UInt16(bitPattern: -sample))
        }
        try data.write(to: path, options: .atomic)
    }

    private static func thumbnail(_ asset: AVAsset, at seconds: Double, composition: AVVideoComposition? = nil) async throws -> [UInt8] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, _) = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
        // Preserve the checkerboard's spatial contrast while comparing decoded
        // images with tolerance for H.264 re-encoding/color quantization.
        let width = 32, height = 24
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                    CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw Failure(detail: "Cannot decode thumbnail for pinned-shot pixel verification.") }
        return bytes
    }

    private static func thumbnailDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        let delta = a.indices.filter { $0 % 4 != 3 }.reduce(0) { $0 + abs(Int(a[$1]) - Int(b[$1])) }
        return Double(delta) / Double(a.count * 3 / 4)
    }

    private static func writeVideo(_ path: URL) async throws {
        let w = 320, h = 180, fps = 16, frames = 20*fps
        let writer = try AVAssetWriter(outputURL: path, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        guard writer.canAdd(input) else { throw Failure(detail: "Cannot add video input.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure(detail: "Cannot start video fixture.") }
        writer.startSession(atSourceTime: .zero)
        var finished = false
        defer { if !finished, writer.status == .writing { writer.cancelWriting() } }
        guard let pool = adaptor.pixelBufferPool else { throw Failure(detail: "No pixel buffer pool.") }
        for i in 0..<frames {
            try Task.checkCancellation()
            let deadline = Date().addingTimeInterval(30)
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard Date() < deadline, writer.status == .writing else { throw writer.error ?? Failure(detail: "Video writer timed out.") }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let b = buffer else {
                throw Failure(detail: "Video fixture buffer unavailable.")
            }
            let t = Double(i)/Double(fps)
            let pattern = (10.25..<12.75).contains(t) || (16.25..<18.75).contains(t)
            guard CVPixelBufferLockBaseAddress(b, []) == kCVReturnSuccess else { throw Failure(detail: "Pixel lock failed.") }
            let result: Bool = {
                defer { CVPixelBufferUnlockBaseAddress(b, []) }
                guard let context = CGContext(data: CVPixelBufferGetBaseAddress(b), width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b),
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                    CGImageAlphaInfo.premultipliedFirst.rawValue) else { return false }
                // Sustained spatial motion, not a global luminance flash.
                // Quarter-second phase inversion aligns with the short-clip
                // sampler while keeping display-average intensity constant.
                context.setFillColor(red: 0.44, green: 0.44, blue: 0.44, alpha: 1)
                context.fill(CGRect(x: 0,y: 0,width: w,height: h))
                if pattern {
                    let phase = i / (fps / 4)
                    for y in 0..<6 {
                        for x in 0..<8 {
                            let shade: CGFloat = ((x+y+phase) % 2 == 0) ? 0.92 : 0.06
                            context.setFillColor(red: shade, green: shade, blue: shade, alpha: 1)
                            context.fill(CGRect(x: x*(w/8), y: y*(h/6), width: w/8, height: h/6))
                        }
                    }
                } else {
                    context.setFillColor(red: 0.3, green: 0.6, blue: 0.8, alpha: 1)
                    context.fill(CGRect(x: 12 + i % 8, y: 12, width: 16, height: 16))
                }
                return true
            }()
            guard result, adaptor.append(b, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps))) else {
                throw writer.error ?? Failure(detail: "Video fixture frame failed.")
            }
        }
        writer.endSession(atSourceTime: CMTime(seconds: 20, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure(detail: "Fixture encoding failed.") }
        finished = true
    }

    private static func mux(video: URL, audio: URL, target: URL) async throws {
        let v = AVURLAsset(url: video), a = AVURLAsset(url: audio)
        let comp = AVMutableComposition()
        for (asset,type) in [(v,AVMediaType.video),(a,AVMediaType.audio)] {
            guard let source = try await asset.loadTracks(withMediaType: type).first,
                  let dest = comp.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw Failure(detail: "Fixture input track missing.") }
            let range = try await source.load(.timeRange)
            try dest.insertTimeRange(range, of: source, at: .zero)
        }
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality),
              export.supportedFileTypes.contains(.mp4) else { throw Failure(detail: "Fixture cannot mux.") }
        try await export.export(to: target, as: .mp4)
    }
}
#endif
