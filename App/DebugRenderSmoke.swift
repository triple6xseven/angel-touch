#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Simulator-only qualification with a deliberately artificial, local image.
/// Never modifies the user's editing workspace or requires any sign-in.
@MainActor
enum DebugRenderSmoke {
    struct Receipt: Codable {
        let ok: Bool
        let observations: [String]
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run() async {
        let fm = FileManager.default
        var observed: [String] = []
        do {
            let folder = try fm.url(for: .documentDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            let receipt = folder.appendingPathComponent("ZXC-smoke-receipt.json")
            try? fm.removeItem(at: receipt)
            for name in ["Angel-multizone-export.png", "Angel-multizone-export.mp4", "Angel-multizone-reordered.png"] {
                try? fm.removeItem(at: folder.appendingPathComponent(name))
            }
            var okay = false
            do {
                try await qualify(observations: &observed)
                okay = true
            } catch {
                observed.append("Failure: " + error.localizedDescription)
            }
            let json = try JSONEncoder().encode(Receipt(ok: okay, observations: observed))
            try json.write(to: receipt, options: .atomic)
            print("ZXC render smoke: " + String(decoding: json, as: UTF8.self))
        } catch {
            print("ZXC render smoke receipt failed: \(error)")
        }
    }

    private static func qualify(observations: inout [String]) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ZXC-smoke-"+UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("synthetic-layout.png")
        try fixture(to: source)
        observations.append(try MagneticCutout.qualify())
        observations.append(try StudioLab.qualifyBrush())
        observations.append(try PhotoRenderer.smokeTest())
        observations.append(try await MarkupQualification.qualify())
        observations.append(try await StudioJPEG.qualify())
        observations.append(try await FastCropStore.qualify(in: root))
        observations.append(try await FastCropPhotosEditor.qualify(source:source,in:root))
        observations.append(try await BatchCutoutQualification.run(in: root))
        observations.append(try await BatchCutoutQualification.actualVisionIfRequested(in: root))
        let asset = try await MediaPipeline.importFile(source)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks)
        guard let detected = try await MediaAnalysis.smartCrop(asset: asset, clip: clip),
              abs(detected.x - 0.025) <= 0.005,
              abs(detected.y - 8.0/180) <= 0.006,
              abs(detected.width - 0.95) <= 0.005,
              abs(detected.height - 164.0/180) <= 0.006 else {
            throw Failure(message: "Smart Crop did not preserve the synthetic 8-pixel bounds.")
        }
        observations.append("Smart Crop: retained 304 × 164 content from 320 × 180.")
        // The standalone Photo Studio uses the same detector, but renders
        // through its own upright crop recipe rather than the video timeline.
        let photoLab = StudioLab()
        let bytesBeforePhotoCrop = try Data(contentsOf: source)
        let (studioSource, _) = try await photoLab.open(url: source, owner: nil)
        guard studioSource.width == 320, studioSource.height == 180,
              let suggestion = try await photoLab.detectPhotoBorders(), suggestion == detected else {
            throw Failure(message: "Photo Studio did not share the verified border detection.")
        }
        var photoRecipe = StudioRecipe()
        photoRecipe.edit.setUprightFreeCrop(suggestion)
        let photoTrimmed = try await photoLab.display(photoRecipe)
        guard photoTrimmed.width == 304, photoTrimmed.height == 164,
              isRed(try pixel(photoTrimmed, x: 25, y: 30)),
              isGreen(try pixel(photoTrimmed, x: 280, y: 30)),
              try Data(contentsOf: source) == bytesBeforePhotoCrop else {
            throw Failure(message: "Standalone photo border crop dimensions, colors or original bytes failed.")
        }
        observations.append("PHOTO_STUDIO_SMART_CROP_V1: actual Photo Studio shared detection and 304 × 164 rendered crop; red/green content and original preserved.")

        guard let left = UnitRegion(x: 0.025, y: 8.0/180, width: 0.475, height: 164.0/180),
              let right = UnitRegion(x: 0.5, y: 8.0/180, width: 0.475, height: 164.0/180),
              let leftOnly = ClipVisualLayout(primary: left),
              let stacked = ClipVisualLayout(primary: left, webcam: right, cameraFraction: 0.5) else {
            throw Failure(message: "Invalid synthetic source regions.")
        }
        var cropped = clip
        cropped.visualLayout = leftOnly
        let cp = try await MediaPipeline.prepare(Project(assets: [asset], clips: [cropped],
                                                          canvasWidth: 320, canvasHeight: 320))
        let cropURL = root.appendingPathComponent("crop.mp4")
        try await MediaPipeline.export(cp, to: cropURL)
        let cropImage = try await frame(cropURL)
        let center = try pixel(cropImage, x: cropImage.width/2, y: cropImage.height/2)
        guard isRed(center) else {
            throw Failure(message: "Crop center should be red, got \(center).")
        }
        observations.append("Actual crop MP4 center: red \(center).")

        var multi = clip
        multi.visualLayout = stacked
        let prepared = try await MediaPipeline.prepare(Project(assets: [asset], clips: [multi],
                                                               canvasWidth: 320, canvasHeight: 320))
        let multiURL = root.appendingPathComponent("multiview.mp4")
        try await MediaPipeline.export(prepared, to: multiURL)
        let image = try await frame(multiURL)
        let top = try pixel(image, x: image.width/2, y: image.height/4)
        let bottom = try pixel(image, x: image.width/2, y: image.height*3/4)
        guard isGreen(top), isRed(bottom) else {
            throw Failure(message: "MultiView top must be green and bottom red; found \(top), \(bottom).")
        }
        observations.append("Actual MultiView MP4: green top \(top), red bottom \(bottom).")
        let quickFrameURL = root.appendingPathComponent("quick-frame.png")
        let quickFrame = try await QuickOutput.frame(prepared, requestedTick: 601, durationTicks: 1_800, to: quickFrameURL)
        guard quickFrame.kind == .frame, quickFrame.detail.hasPrefix("1.00 s"),
              let quickSource = CGImageSourceCreateWithURL(quickFrameURL as CFURL, nil),
              let quickImage = CGImageSourceCreateImageAtIndex(quickSource, 0, nil),
              quickImage.width == 320, quickImage.height == 320,
              isGreen(try pixel(quickImage, x: 160, y: 80)),
              isRed(try pixel(quickImage, x: 160, y: 240)) else {
            throw Failure(message: "Quick PNG did not preserve the actual MultiView picture/time.")
        }
        observations.append("Quick clean PNG: exact 1.00s 320×320 frame; both MultiView source colors verified.")


        // A four-view source (three upper windows and a primary below).
        // Color alternation distinguishes each shared boundary, including the
        // odd 320/3 split. Same prepared timeline for MP4 and the PNG preview.
        guard let fourLayout=ClipVisualLayout(primary:left,webcam:right,cameraFraction:0.5,
                                               extraWindows:[left,right]) else {
            throw Failure(message:"Could not create four source windows.")
        }
        let toneURL=root.appendingPathComponent("zone-diagnostic.wav")
        try DebugAudioMixSmoke.writeDiagnosticWave(toneURL,frequency:733,early:0.23,later:0.23,length:3)
        let tone=try await MediaPipeline.importFile(toneURL)
        defer { try? MediaPipeline.discardUncommittedImport(tone) }
        let zoneAudio=Clip(assetID:tone.id,sourceDurationTicks:1800,track:1)
        let base=try await MediaPipeline.prepare(Project(assets:[asset,tone],clips:[clip,zoneAudio],canvasWidth:320,canvasHeight:180))
        let baseURL=root.appendingPathComponent("zone-source.mp4")
        try await MediaPipeline.export(base,to:baseURL)
        let embedded=try await MediaPipeline.importFile(baseURL)
        defer { try? MediaPipeline.discardUncommittedImport(embedded) }
        let unchanged=try Data(contentsOf:MediaPipeline.mediaURL(for:embedded))
        var four=Clip(assetID:embedded.id,sourceDurationTicks:1800)
        four.visualLayout=fourLayout
        let fourProject=Project(assets:[embedded],clips:[four],canvasWidth:320,canvasHeight:320)
        let fourPrepared=try await MediaPipeline.prepare(fourProject)
        let fourURL=root.appendingPathComponent("four-zone.mp4")
        try await MediaPipeline.export(fourPrepared,to:fourURL)
        let fourFrame=try await frame(fourURL)
        let fourPNG=root.appendingPathComponent("four-zone.png")
        _ = try await QuickOutput.frame(fourPrepared,requestedTick:601,durationTicks:1_800,to:fourPNG)
        guard let fourSource=CGImageSourceCreateWithURL(fourPNG as CFURL,nil),
              let fourPreview=CGImageSourceCreateImageAtIndex(fourSource,0,nil) else {
            throw Failure(message:"Four-window preview could not be decoded.")
        }
        for picture in [fourFrame,fourPreview] {
            guard picture.width==320,picture.height==320,
                  isGreen(try pixel(picture,x:52,y:80)),
                  isRed(try pixel(picture,x:160,y:80)),
                  isGreen(try pixel(picture,x:267,y:80)),
                  isRed(try pixel(picture,x:160,y:240)) else {
                throw Failure(message:"Four-window render changed source geometry.")
            }
        }
        let fourMovie=AVURLAsset(url:fourURL)
        let originalRMS=try await DebugAudioMixSmoke.rms(baseURL,start:1.2)
        let exportedRMS=try await DebugAudioMixSmoke.rms(fourURL,start:1.2)
        guard try await fourMovie.loadTracks(withMediaType:.audio).count == 1,
              originalRMS > 0.1,abs(exportedRMS/originalRMS-1)<0.06,
              abs(try await fourMovie.load(.duration).seconds-3)<0.04,
              try Data(contentsOf:MediaPipeline.mediaURL(for:embedded))==unchanged,
              try Data(contentsOf:source)==bytesBeforePhotoCrop else {
            throw Failure(message:"Four-window export altered source or clock.")
        }
        // A real frame from the reordered project must move the red upper
        // cell to the far right, leaving the primary and original untouched.
        guard let reordered=fourLayout.movingUpperWindow(from:1,to:2) else {
            throw Failure(message:"Four-window reorder was not admitted.")
        }
        var reorderedProject=fourProject
        reorderedProject.clips[0].visualLayout=reordered
        let reorderedPrepared=try await MediaPipeline.prepare(reorderedProject)
        let reorderedPNG=root.appendingPathComponent("reordered-zone.png")
        _ = try await QuickOutput.frame(reorderedPrepared,requestedTick:601,durationTicks:1_800,to:reorderedPNG)
        guard let reorderedSource=CGImageSourceCreateWithURL(reorderedPNG as CFURL,nil),
              let reorderedFrame=CGImageSourceCreateImageAtIndex(reorderedSource,0,nil),
              reorderedFrame.width==320,reorderedFrame.height==320,
              isGreen(try pixel(reorderedFrame,x:52,y:80)),
              isGreen(try pixel(reorderedFrame,x:160,y:80)),
              isRed(try pixel(reorderedFrame,x:267,y:80)),
              isRed(try pixel(reorderedFrame,x:160,y:240)),
              try Data(contentsOf:MediaPipeline.mediaURL(for:embedded))==unchanged else {
            throw Failure(message:"Reordered four-window preview did not preserve the source regions.")
        }
        // Preserve the exact qualified media before the scratch directory is
        // removed. These are rendered outputs, not screenshots of the editor.
        let evidence = try fm.url(for: .documentDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true)
        for (file, name) in [(fourPNG, "Angel-multizone-export.png"), (fourURL, "Angel-multizone-export.mp4"), (reorderedPNG, "Angel-multizone-reordered.png")] {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 8 * 1024 * 1024 else {
                throw Failure(message: "Four-window render witness exceeded fixture byte budget.")
            }
            try Data(contentsOf: file).write(to: evidence.appendingPathComponent(name), options: .atomic)
        }
        observations.append("MULTIZONE_FOUR_V1: actual 320×320 MP4 and same-time PNG with four source regions, original bytes, single authored clock and embedded PCM level preserved. MULTIZONE_REORDER_RENDER_V1: same source and time, reordered upper row green/green/red, red primary and original bytes preserved.")

        // The Photos provider bridge must own a usable extensionless still
        // before its ephemeral provider URL disappears.
        let provider = root.appendingPathComponent("provider-without-extension")
        try fm.copyItem(at: source, to: provider)
        let picked = try PickerOwnedFile.copy(provider, image: true)
        let expected = try Data(contentsOf: source)
        try fm.removeItem(at: provider)
        let photo = try await MediaPipeline.importFile(picked.url)
        defer { try? MediaPipeline.discardUncommittedImport(photo) }
        picked.discard()
        guard photo.kind == .image, photo.durationTicks == 1800,
              try Data(contentsOf: MediaPipeline.mediaURL(for: photo)) == expected else {
            throw Failure(message: "Photo provider bridge failed original ownership/duration.")
        }
        let plain = Clip(assetID: photo.id, sourceDurationTicks: 1800)
        let stillProject = Project(assets: [photo], clips: [plain], canvasWidth: 320, canvasHeight: 180)
        let still = try await MediaPipeline.prepare(stillProject)
        let stillURL = root.appendingPathComponent("imported-photo.mp4")
        try await MediaPipeline.export(still, to: stillURL)
        observations.append(try await StudioSource.qualify(photo: source, video: stillURL))
        observations.append(try await MotionSmoke.qualify(stillProject, in: root))
        observations.append(try await MotionSmoke.qualifyCustom(videoURL: stillURL, in: root))
        let stillFrame = try await frame(stillURL)
        guard isRed(try pixel(stillFrame, x: stillFrame.width/4, y: stillFrame.height/2)),
              isGreen(try pixel(stillFrame, x: 3*stillFrame.width/4, y: stillFrame.height/2)) else {
            throw Failure(message: "Imported still was not rendered in the actual MP4.")
        }
        observations.append("Extensionless Photos provider → owned source → 3s still MP4, decoded red/green pixels.")

        // A genuine transition through black on the real shared render graph.
        guard let rightOnly = ClipVisualLayout(primary: right) else { throw Failure(message: "Invalid right crop.") }
        let second = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks,
                          timelineStartTicks: asset.durationTicks, visualLayout: rightOnly)
        var montage = Project(assets: [asset], clips: [cropped, second], canvasWidth: 320, canvasHeight: 320)
        try montage.setDip(into: second.id, durationTicks: 600)
        let movie = try await MediaPipeline.prepare(montage)
        let transitionURL = root.appendingPathComponent("dip.mp4")
        try await MediaPipeline.export(movie, to: transitionURL)
        let before = try await frame(transitionURL, seconds: 2)
        let midway = try await frame(transitionURL, seconds: 3)
        let after = try await frame(transitionURL, seconds: 4)
        let pre = try pixel(before, x: before.width/2, y: before.height/2)
        let mid = try pixel(midway, x: midway.width/2, y: midway.height/2)
        let post = try pixel(after, x: after.width/2, y: after.height/2)
        let partial = try await frame(transitionURL, seconds: 2.7)
        let faded = try pixel(partial, x: partial.width/2, y: partial.height/2)
        guard isRed(pre), mid.prefix(3).allSatisfy({ $0 < 30 }), isGreen(post),
              faded[0] > 30, Int(faded[0]) < Int(pre[0]) - 20 else {
            throw Failure(message: "Fade through black must produce actual intermediate opacity, black cut and green follow-through; got \(pre), \(faded), \(mid), \(post).")
        }
        let item = movie.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        preview.requestedTimeToleranceBefore = .zero
        preview.requestedTimeToleranceAfter = .zero
        let actualPreview = try await preview.image(at: CMTime(seconds: 3, preferredTimescale: 600)).image
        let previewMid = try pixel(actualPreview, x: actualPreview.width/2, y: actualPreview.height/2)
        guard previewMid.prefix(3).allSatisfy({ $0 < 30 }) else {
            throw Failure(message: "Preview and export use different transition pictures.")
        }
        observations.append("Native transition: original 6s timeline, red → intermediate opacity → black → green; preview and export agree.")

        // The original still proxy lasts three seconds. Resize one virtual
        // image to seven seconds, reorder the pair, and verify a decoded
        // frame well beyond that proxy duration is still the correct picture.
        var edited = Project(assets: [asset], clips: [cropped, second], canvasWidth: 320, canvasHeight: 320)
        try edited.setPhotoDuration(clipID: cropped.id, durationTicks: 4200)
        guard try edited.moveClip(second.id, direction: .earlier) else {
            throw Failure(message: "Photo clips could not be reordered.")
        }
        let editedPrepared = try await MediaPipeline.prepare(edited, fullResolutionStills: true)
        let editedURL = root.appendingPathComponent("extended-reordered-stills.mp4")
        try await MediaPipeline.export(editedPrepared, to: editedURL)
        let early = try await frame(editedURL, seconds: 1)
        let late = try await frame(editedURL, seconds: 8)
        let elapsed = try await AVURLAsset(url: editedURL).load(.duration).seconds
        guard abs(elapsed - 10) < 0.1,
              isGreen(try pixel(early, x: early.width/2, y: early.height/2)),
              isRed(try pixel(late, x: late.width/2, y: late.height/2)) else {
            throw Failure(message: "Reordered and extended photo export did not preserve the full ten-second timeline.")
        }
        observations.append("Native edit: reordered three-second green + seven-second red still; actual 10s MP4, red remains visible at 8s.")

        // An inexpensive native witness for the same exact HEVC reader/writer
        // used above UHD, without requiring the CI simulator to encode 8K.
        let tones = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: tones) }
        let audio = try await MediaPipeline.importFile(tones)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        var exactMontage = montage
        exactMontage.assets.append(audio)
        exactMontage.clips.append(Clip(assetID: audio.id, sourceDurationTicks: min(audio.durationTicks, 3600), track: 1))
        let exactPrepared = try await MediaPipeline.prepare(exactMontage, fullResolutionStills: true)
        observations.append(try await MediaPipeline.qualifyExactHEVC(exactPrepared,
            to: root.appendingPathComponent("exact-hevc.mp4")))
        // M4A uses the same prepared timeline mix, not just an original
        // source file. Compare the actual encoded unity and half-gain waves.
        let audioURL = root.appendingPathComponent("unity.m4a")
        let mixedURL = root.appendingPathComponent("half.m4a")
        let first = try await QuickOutput.audio(exactPrepared, durationTicks: 3_600, to: audioURL)
        guard let audioClip = exactMontage.clips.first(where: { $0.assetID == audio.id }) else {
            throw Failure(message: "Quick audio fixture lost its selected source.")
        }
        let sourceBytes = try Data(contentsOf: MediaPipeline.mediaURL(for: audio))
        var half = exactMontage
        try half.setAudioEnvelope(clipID: audioClip.id, gainPercent: 50, fadeInTicks: 0, fadeOutTicks: 0)
        let halfPrepared = try await MediaPipeline.prepare(half)
        _ = try await QuickOutput.audio(halfPrepared, durationTicks: 3_600, to: mixedURL)
        let unityPCM = try await AudioEvidence.samples(url: audioURL, start: 0.125, duration: 0.25)
        let halfPCM = try await AudioEvidence.samples(url: mixedURL, start: 0.125, duration: 0.25)
        let unityRMS = unityPCM.compactMap(\.audioRMS).max() ?? 0
        let halfRMS = halfPCM.compactMap(\.audioRMS).max() ?? 0
        guard first.kind == .audio, unityRMS > 0.05, abs(halfRMS / unityRMS - 0.5) <= 0.08,
              try Data(contentsOf: MediaPipeline.mediaURL(for: audio)) == sourceBytes else {
            throw Failure(message: "Quick M4A did not retain the actual timeline audio mix.")
        }
        observations.append("Quick timeline M4A: 6s, one audio/no video, decoded half-gain ratio \(halfRMS / unityRMS), original unchanged.")


        // Save/reopen two independent draft documents without touching a user's
        // workspace; older project.json is preserved byte for byte.
        let drafts = root.appendingPathComponent("drafts", isDirectory: true)
        try fm.createDirectory(at: drafts, withIntermediateDirectories: false)
        try WorkspaceProjects.save(stillProject, id: WorkspaceProjects.legacyID, root: drafts)
        let legacy = try WorkspaceProjects.url(for: WorkspaceProjects.legacyID, root: drafts)
        let bytes = try Data(contentsOf: legacy)
        let id = UUID().uuidString
        try WorkspaceProjects.save(montage, id: id, root: drafts)
        guard try WorkspaceProjects.list(root: drafts).count == 2,
              try WorkspaceProjects.read(id, root: drafts) == montage,
              try WorkspaceProjects.read(WorkspaceProjects.legacyID, root: drafts) == stillProject,
              try Data(contentsOf: legacy) == bytes else {
            throw Failure(message: "Independent draft save/reopen modified the legacy project.")
        }
        observations.append("Local project store: legacy and second UUID draft reopen independently, legacy bytes unchanged.")
        observations.append(try WorkspaceProjects.qualifyLibrary(in: drafts))
        // The backup must reopen as an independently owned editable draft.
        // Test actual still+audio files, extended photo clocks, motion, grade,
        // key, captions and the saved audio envelope through a native export.
        var portable = stillProject
        let photoID = portable.clips[0].id
        try portable.setPhotoDuration(clipID: photoID, durationTicks: 4200)
        try portable.setMotion(clipID: photoID, preset: .driftLeft)
        guard let grade = ClipColorGrade(exposureQuarterStops: 1, contrastPercent: 100,
                                         saturationPercent: 100, warmthPercent: 0) else {
            throw Failure(message: "Invalid portable grade fixture.")
        }
        portable.clips[0].colorGrade = grade
        portable.clips[0].chromaKey = .standard
        var sound = audio
        sound.captionCues = [CaptionCue(startTicks: 300, durationTicks: 600, text: "Backup witness")]
        portable.assets.append(sound)
        let soundClip = Clip(assetID: sound.id, sourceDurationTicks: min(sound.durationTicks, 3600), track: 1)
        portable.clips.append(soundClip)
        try portable.setAudioEnvelope(clipID: soundClip.id, gainPercent: 50, fadeInTicks: 0, fadeOutTicks: 0)
        let archive = try await PortableDraftArchive.create(project: portable, title: "Native backup witness", root: root)
        let beforeCount = try WorkspaceProjects.list(root: drafts).count
        let restoredID = try await PortableDraftArchive.restore(archive, draftRoot: drafts, tempRoot: root)
        let reopened = try WorkspaceProjects.read(restoredID, root: drafts)
        defer { for asset in reopened.assets { try? MediaPipeline.discardUncommittedImport(asset) } }
        let mapping = Dictionary(uniqueKeysWithValues: zip(reopened.assets, portable.assets).map { ($0.id, $1.id) })
        guard Set(portable.assets.map(\.id)).isDisjoint(with: reopened.assets.map(\.id)),
              reopened.assets.count == portable.assets.count,
              try WorkspaceProjects.list(root: drafts).count == beforeCount + 1,
              try WorkspaceProjects.list(root: drafts).first(where: { $0.id == restoredID })?.title == "Native backup witness",
              try Data(contentsOf: legacy) == bytes else {
            throw Failure(message: "Portable backup overwrote existing draft or reused original ownership.")
        }
        var normalized = reopened
        for i in normalized.assets.indices {
            guard let id = mapping[normalized.assets[i].id] else { throw Failure(message: "Missing restored original mapping.") }
            normalized.assets[i].id = id
        }
        for i in normalized.clips.indices {
            guard let id = mapping[normalized.clips[i].assetID] else { throw Failure(message: "Missing restored clip mapping.") }
            normalized.clips[i].assetID = id
        }
        guard normalized == portable,
              try CaptionTimeline.projected(project: reopened) == CaptionTimeline.projected(project: portable) else {
            throw Failure(message: "Portable restore lost editable timeline, effects or caption data.")
        }
        for (original, copy) in zip(portable.assets, reopened.assets) {
            guard try Data(contentsOf: MediaPipeline.mediaURL(for: original)) ==
                      Data(contentsOf: MediaPipeline.mediaURL(for: copy)) else {
                throw Failure(message: "Portable restore changed original media bytes.")
            }
        }
        let restoredPrepared = try await MediaPipeline.prepare(reopened, fullResolutionStills: true)
        let originalPrepared = try await MediaPipeline.prepare(portable, fullResolutionStills: true)
        let restoredMovie = root.appendingPathComponent("restored.mp4")
        let originalMovie = root.appendingPathComponent("before-backup.mp4")
        try await MediaPipeline.export(originalPrepared, to: originalMovie)
        try await MediaPipeline.export(restoredPrepared, to: restoredMovie)
        guard abs(try await AVURLAsset(url: restoredMovie).load(.duration).seconds - 7) < 0.1 else {
            throw Failure(message: "Restored timeline duration changed.")
        }
        for time in [1.0, 5.0] {
            let a = try await frame(originalMovie, seconds: time)
            let b = try await frame(restoredMovie, seconds: time)
            let before = try pixel(a, x: a.width/2, y: a.height/2)
            let after = try pixel(b, x: b.width/2, y: b.height/2)
            guard (time == 1.0 ? isRed(before) : before.prefix(3).allSatisfy { $0 < 45 }),
                  zip(before.prefix(3), after.prefix(3)).allSatisfy({ abs(Int($0.0) - Int($0.1)) <= 5 }) else {
                throw Failure(message: "Restored decoded image changed at \(time)s.")
            }
        }
        let beforePCM = try await AudioEvidence.samples(url: originalMovie, start: 0.125, duration: 0.25)
        let afterPCM = try await AudioEvidence.samples(url: restoredMovie, start: 0.125, duration: 0.25)
        let beforeRMS = beforePCM.compactMap(\.audioRMS).max() ?? 0
        let afterRMS = afterPCM.compactMap(\.audioRMS).max() ?? 0
        guard beforeRMS > 0.02, abs(afterRMS / beforeRMS - 1) < 0.08 else {
            throw Failure(message: "Restored audio mix changed.")
        }

        // Flip only the final digest of a small disposable fixture. A
        // corrupted backup must not publish a new draft.
        let corrupt = root.appendingPathComponent("damaged.angeltouch")
        var damaged = try Data(contentsOf: archive)
        damaged[damaged.index(before: damaged.endIndex)] ^= 1
        try damaged.write(to: corrupt)
        do {
            _ = try await PortableDraftArchive.restore(corrupt, draftRoot: drafts, tempRoot: root)
            throw Failure(message: "Damaged backup was accepted.")
        } catch PortableDraftArchive.Issue.checksum { }
        guard try WorkspaceProjects.list(root: drafts).count == beforeCount + 1,
              try Data(contentsOf: legacy) == bytes else {
            throw Failure(message: "Corrupted backup left a new draft or modified the legacy project.")
        }
        observations.append("Portable backup: exact original photo/audio bytes, independent IDs, grade/key/motion/extended duration/caption/audio envelope survived reopen; 7s real MP4 picture/audio matched; damaged digest rejected without a new draft.")

        // Adopt a legacy snapshot without rewriting its bytes; then migrate
        // a separate draft, preserve its inactive sequence and back up both.
        let legacyDoc = try WorkspaceProjects.readDocument(WorkspaceProjects.legacyID, root: drafts)
        guard legacyDoc.activeProject == stillProject, try Data(contentsOf: legacy) == bytes else {
            throw Failure(message: "Reading a legacy sequence document rewrote its source.")
        }
        let docID = UUID().uuidString
        try WorkspaceProjects.save(portable, id: docID, root: drafts)
        let baselineDoc = try WorkspaceProjects.readDocument(docID, root: drafts)
        var document = baselineDoc
        let primarySequenceID = document.activeSequenceID
        let alt = try document.duplicate(primarySequenceID, title: "Alternative edit")
        var altEdit = document.activeProject
        altEdit.canvasWidth = 640; altEdit.canvasHeight = 360
        try document.commitActive(altEdit, expectedSequenceID: alt)
        try WorkspaceProjects.saveDocument(document, id: docID, expected: baselineDoc, root: drafts)
        guard try WorkspaceProjects.readDocument(docID, root: drafts) == document,
              try WorkspaceProjects.read(docID, root: drafts) == altEdit else {
            throw Failure(message: "Two-sequence project did not reopen with its active edit.")
        }
        do {
            try WorkspaceProjects.save(altEdit, id: docID, root: drafts)
            throw Failure(message: "Flat writer was allowed to discard inactive sequences.")
        } catch TimelineError.unsupportedFormat { }
          catch DecodingError.keyNotFound(_, _) { }
        do {
            try WorkspaceProjects.saveDocument(document, id: docID, expected: baselineDoc, root: drafts)
            throw Failure(message: "Stale document rewrite was accepted.")
        } catch SequenceDocumentError.staleSequence { }
        let whole = try await PortableDraftArchive.create(document: document, title: "All sequences", root: root)
        let wholeID = try await PortableDraftArchive.restore(whole, draftRoot: drafts, tempRoot: root)
        let restoredDocument = try WorkspaceProjects.readDocument(wholeID, root: drafts)
        defer { for asset in restoredDocument.assets { try? MediaPipeline.discardUncommittedImport(asset) } }
        let remap = Dictionary(uniqueKeysWithValues: zip(document.assets, restoredDocument.assets).map { ($0.id, $1.id) })
        guard restoredDocument == (try document.remappingAssets(remap)),
              restoredDocument.sequences.count == 2, restoredDocument.activeProject.canvasWidth == 640,
              try restoredDocument.project(sequenceID: primarySequenceID).canvasWidth == portable.canvasWidth,
              try WorkspaceProjects.readDocument(docID, root: drafts) == document,
              try Data(contentsOf: legacy) == bytes else {
            throw Failure(message: "Restored archive lost inactive sequences or overwrote the source.")
        }
        for (original, copy) in zip(document.assets, restoredDocument.assets) {
            guard try Data(contentsOf: MediaPipeline.mediaURL(for: original)) ==
                      Data(contentsOf: MediaPipeline.mediaURL(for: copy)) else {
                throw Failure(message: "Sequence restore changed shared original bytes.")
            }
        }
        observations.append("SEQUENCE_BACKUP_V1: actual shared photo/audio bytes once per archive, two sequence timelines and canvas sizes preserved, flat overwrite and stale migration refused, legacy source unchanged.")


    }

    static func fixture(to url: URL) throws {
        guard let ctx = CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8,
                                  bytesPerRow: 320*4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(message: "Cannot allocate fixture.")
        }
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        ctx.setFillColor(red: 0.85, green: 0.04, blue: 0.04, alpha: 1)
        ctx.fill(CGRect(x: 8, y: 8, width: 152, height: 164))
        ctx.setFillColor(red: 0.04, green: 0.8, blue: 0.04, alpha: 1)
        ctx.fill(CGRect(x: 160, y: 8, width: 152, height: 164))
        guard let image = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure(message: "Cannot construct synthetic PNG.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure(message: "PNG write failed.") }
    }

    private static func frame(_ url: URL, seconds: Double = 1) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, _) = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
        return image
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        guard let part = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            throw Failure(message: "Cannot read verification pixel.")
        }
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                      CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { throw Failure(message: "Cannot convert verification pixel.") }
        return bytes
    }

    private static func isRed(_ p: [UInt8]) -> Bool {
        Int(p[0]) > Int(p[1]) + 60 && Int(p[0]) > Int(p[2]) + 60 && p[0] > 100
    }
    private static func isGreen(_ p: [UInt8]) -> Bool {
        Int(p[1]) > Int(p[0]) + 60 && Int(p[1]) > Int(p[2]) + 60 && p[1] > 100
    }
}
#endif
