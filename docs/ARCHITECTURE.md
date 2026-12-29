# Angel Touch architecture

**Owner-tested (qualitative) · 29 December 2026.** The owner reports a polished, smooth and responsive editing experience on a real iPhone with no noticeable lag. The 28 December report highlighted the resizable landscape workspace, compact preview and transport. The exact build is unknown. There are no device FPS, memory or thermal measurements in that report.

**Shipped on main / released.** This document describes [0.3.29, build 161](https://github.com/triple6xseven/angel-touch/releases/tag/angel-build-161) at [`a930818efceb05c9ef553dba789a27a51f7bbfa3`](https://github.com/triple6xseven/angel-touch/tree/a930818efceb05c9ef553dba789a27a51f7bbfa3). CI passed both required jobs. Baseline regression results were 324 Swift and 5 Python tests passed.

## Runtime boundaries

The iOS 18+ application targets arm64, including iPhone XS Max and iPad. [XcodeGen](../project.yml) builds `AngelTouch` with bundle ID `io.github.triple6xseven.zxctouch`. [Swift Package Manager](../Package.swift) exposes the portable `EditingCore` library from package `ZXCEditing`. Keep these internal identifiers stable across updates.

| Layer | Responsibility |
| --- | --- |
| [EditingCore](../Sources/EditingCore) | Swift value types, project validation, time mapping, geometry, analysis rules, history and bounded plans. Portable tests run without UIKit or AVFoundation. |
| [Editor and CutDesk](../App/EditorView.swift) | Serialize edits, prepare playback, coordinate selections and seeks, save projects and manage the in-memory history. |
| [Workspace](../App/TimelineWorkspace.swift) | Project proportional lanes, gaps, thumbnails and ruler onto a viewport. The playhead follows the editor's existing player. Zoom and layout change display geometry. |
| [Media pipeline](../App/MediaPipeline.swift) | Prepare AVFoundation compositions, apply the audio mix and select the supported picture path for preview and output. |
| [Photo studio](../App/PhotoStudio.swift) | Session edits over a local still or frame, with explicit render, copy and timeline handoff. |

## Clock, edits and compatibility

[Project](../Sources/EditingCore/Timeline.swift) references original media by asset ID. Source and timeline intervals use integer ticks at 600 Hz and half-open bounds. At the native 30 fps output rate a frame spans 20 ticks. The same time can belong to clips on different tracks. Overlapping clips on one track, missing sources, arithmetic overflow and invalid transition windows fail validation.

Use [ClipTimeMap](../Sources/EditingCore/ClipTimeMap.swift) for source and project time conversions. A clip's timeline duration can differ from its source duration. Constant speeds use exact ratios. Velocity sections map successive source spans to successive output spans. Smooth Join inserts bounded intermediate steps while preserving the original span and duration. Trimming and splitting retain source-time anchors for captions, gain, masks, motion and effects. A [freeze frame](../Sources/EditingCore/FreezeFrameEdit.swift) inserts a captured still and shifts affected lanes together. Invalid cut or transition boundaries reject the operation.

Stage an edit in a value copy and validate before installing it. `ProjectHistory.edit` stores one previous project per genuine change. Empty edits preserve redo. Media rebuilds may fail, so CutDesk installs the staged history after a successful replacement. History stores project values, excluding decoded frames. UI-only session state and the current playback clock stay outside saved project JSON.

| Document format | Feature requiring that level |
| --- | --- |
| v1–v3 | Original timeline, transitions, extended still durations |
| v4–v6 | Motion, privacy masks, clean-plate repair |
| v7–v8 | Constant speed, segmented velocity |
| v9–v10 | Timed picture effect, ordered effect stack |

The writer selects the highest required representation. The reader validates the format, feature combinations and project timescale. An older reader may reject unfamiliar effect styles or curves even at the same format level. Some older readers can ignore optional fields such as grades or audio envelopes. Keep a pre-edit backup when switching builds. The [archive manifest](../Sources/EditingCore/PortableDraft.swift) has separate limits of 512 originals, 4 GiB total source bytes and 8 MiB manifest data. Every referenced project asset counts. Restore creates independent references and checks lengths and digests. The archive is unencrypted.

## Real media paths

### Picture geometry and effects

`ClipVisualLayout` describes normalized upright crop and synchronized MultiView regions. The pipeline maps them to source geometry. MultiView adds a second picture region and uses source audio once. The crop magnet rounds to original pixel coordinates and supports one-pixel nudges. A proxy may have fewer pixels than the original.

Neutral projects can use the built-in composition path. [GradeVideoCompositor](../App/GradeVideoCompositor.swift) handles custom SDR picture instructions. The geometry bridge converts top-left display coordinates into Core Image coordinates. Color grade adjusts exposure, warmth, saturation and contrast on the source, preserving the canvas background. Green screen uses the ungraded source for the matte. Preview and exports share the edit instructions. Fade through black keeps the original adjacent cut and leaves audio unchanged.

[TimedPictureEffect](../Sources/EditingCore/TimedPictureEffect.swift) defines a source-relative envelope, custom controls or keyframes. A stack accepts up to three distinct compatible effects. Shake and camera blur exclude each other. Motion, privacy masks and clean-plate references also stay source anchored. A failed track cannot supply unobserved privacy coverage. Source previews and original files remain sensitive.

The neutral preview limits its longest edge to 1920 pixels. Custom composition retains logical canvas dimensions within the supported SDR and geometry bounds. A clean high-resolution request can require a separate HEVC reader/writer path with explicit codec, written dimensions and duration checks. Large-canvas support depends on actual media, geometry and device encoder availability.

### Audio and captions

[ClipAudioEnvelope](../Sources/EditingCore/ClipAudioEnvelope.swift) defines bounded linear gain and fades over an absolute source interval. The interval must cover the selected audio. Changing the controls reanchors the envelope. Analysis reads the original source independently of edit gain.

A logical lane can use two native audio tracks. Neutral regions avoid automation and adjusted regions carry explicit volume events and ramps. This split addresses a decoded regression where a muted interval affected a following unity interval. The pipeline projects the actual available audio interval, including delayed starts. Playback and exports use the same mix. Independent lanes can sum. There is no automatic limiter.

SRT and MP4 captions share source-to-project cue projection. [Caption export](../App/CaptionBurnExport.swift) first renders a private silent movie for projects with pictures. It verifies the decoded 30 fps grid, overlays bounded text textures and writes the final video. This costs a second picture encode and temporary storage. The audio path reads the original composition mix and encodes AAC once. An audio-only project uses a black canvas generated on the output grid. A cue that cannot occupy an output frame must be reported. The captioned path is bounded to UHD 4K.

### Session tools and analysis

[PhotoRenderer](../App/PhotoRenderer.swift) applies the Vision matte and manual corrections to the local photo recipe. The result can become a new file or a copy in a project. Fast Markup keeps independent stroke histories per selected image. Fast Crop can save new copies or request a reversible Photos edit after source-identity checks.

Highlight and quiet-gap analysis reuse bounded evidence for the selected source. Unknown samples stay unknown. Game Events adds explicit OCR. Beat Guide projects observed attacks and invalidates on source changes. [Apple Speech requests](../App/SpeechTranscriber.swift) require on-device language support, user permission and a selection of at most 60 seconds. Review and application remain separate steps. Details and negative controls are in [research](RESEARCH.md).

### Background and quick exports

[BackgroundExportSnapshot](../Sources/EditingCore/BackgroundExportSnapshot.swift) captures the project key, value and optional caption style. [BackgroundMovieQueue](../App/BackgroundMovieQueue.swift) admits a single active snapshot. Its independent preparation uses the same media pipeline without replacing the live player item. The cap is 1920 pixels per edge and 1920 × 1080 pixels total. Expiration cancels the task. The UI retains up to four temporary result references. Dismissing a reference leaves the file available to active sharing providers.

Quick output uses the actual mix for M4A and the settled composition frame for clean PNG, capped at 1920 pixels on the longest edge. Share completed files before the temporary cache expires.

## Evidence and handoff

- **Simulator-qualified.** [The simulator gate](../scripts/capture-simulator.sh) checks generated media and receipts. Examples include composed picture geometry, stack pixels, decoded audio levels, caption timing, freeze and velocity edits, source integrity and workspace behavior.
- **In review / next.** The [roadmap](ROADMAP.md) separates #54, #56, #57 and Creator Tools from this baseline. Coordinate changes to the saved schema, media graph and editor host before connecting project-wide controls.
- **Unsupported.** Build 161 has no general reverse renderer, persistent multi-job export queue or guarantee that iOS background execution will continue. Native smoke tests cover selected examples. Actual device measurements and broader codec qualification remain independent work.

[CI](../.github/workflows/ios.yml) builds unsigned arm64 Release separately from the Debug Simulator app. Publishing waits for `editing-core` and `ios-native` and a current-main check. The user supplies signing credentials locally for installation.
