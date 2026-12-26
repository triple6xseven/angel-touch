# ZXC Touch

Local-first AI video editor for iOS. The goal is a fast, touch-first, non-destructive editing workflow on everyday iPhones, with smart crop, multi-view vertical clips, and offline highlight suggestions.

**Early development.** The first native editor includes Files import (video, still image and audio), Photos video import, non-destructive clip edits, undo/redo, canvas presets, local project persistence, AVFoundation preview and MP4 export. These are implemented in source; CI compiles the app, and real-device validation is still required.

The next native stage adds Smart Crop (local image/video samples), manual source framing, and MultiView from two synchronized regions of the same original, with one shared audio track. These edits are persisted on individual clips, non-destructive, and use the same AVFoundation composition for preview and export. The simulator workflow exercises synthetic crop and two-view export and captures actual app screenshots. Physical-device speed and media-format coverage still need qualification.

The next iteration integrates the local highlight ranker with audio-RMS and bounded visual-motion extraction from a recorded clip (up to 15 minutes). Users can review candidates and append selected cuts while preserving the original; no verified kill detection or cloud upload. Manual framing adds a true source-pixel grid and 1-pixel edge nudges when the original dimensions are known. Corner-only marks do not trigger unsafe automatic edge removal. For oversized stills, the current rendered proxy differs from the original pixel grid. Native synthetic audio/video/trim-range checks are run by the simulator workflow; actual device performance is not yet measured.

The Smart Media Index stores bounded local scalar evidence for reuse between highlight and quiet-gap workflows, with explicit cache-hit reporting and original-media preservation. Review can export just the selected gapless montage as a separate MP4, without altering the project. See [research and design rationale](docs/RESEARCH.md). Chroma key is still a portable matte reference, not native rendering. Reverse is supported in timeline metadata, not media rendering. The caption stage adds opt-in local speech recognition where the iPhone supports the selected language, review and correction, source-timed persistence, preview captions, and a separate SRT export. MP4 export can explicitly include frame-aligned captions in a selected local style, or keep video clean; SRT remains a separate option. Unsupported on-device recognition never falls back to uploading media. See the [architecture](docs/ARCHITECTURE.md).

Game Events adds an explicit on-device Vision OCR pass (at most five minutes of selected footage), recognizes a bounded game-banner vocabulary and requires a newly confirmed phrase plus independent sound or motion evidence. Ordinary highlights and quiet-gap analysis do not run OCR. The game-event score is a review ranking, not verified gameplay intent, kill count, or accuracy. A first-draft selector offers whole candidate windows under a 15/30/60-second ceiling; it preserves originals and exports separately. See [research notes](docs/RESEARCH.md) for limitations.

Beat Guide analyzes a selected local soundtrack or recorded clip (up to five minutes), marks observed periodic attacks and provides optional estimated tempo. Navigate to markers or explicitly split a selected clip at a nearby legal beat, even when the guide belongs to another audio track. No automatic retiming, licensed-music dependency or fabricated beat grid.

The editor workspace uses a time-proportional, zoomable multi-lane timeline, a real playback clock and transport, source thumbnails, and grouped contextual editing tools. Responsive layout and reduced-motion support are designed for mobile use; physical-device performance still needs verification.

The audio mixer adds independent clip volume (0–100%), mute, and linear fade-in/fade-out in the Audio tools. These are non-destructive, source-time edits shared by native playback and MP4 export. Cutting or duplicating a clip keeps its existing gain curve instead of restarting its fades; applying new settings deliberately re-anchors the curve. Overlapping audio lanes are mixed independently; no loudness normalization or automatic limiter is implied. Local highlight, speech and beat analysis still reads the original source. See [architecture](docs/ARCHITECTURE.md).

The Color Grade tool offers non-destructive per-picture exposure, contrast, saturation and warmth, plus editable presets. Applying changes uses the same native composition in playback and MP4 export, including captioned output. Neutral editing retains the original built-in composition path. Graded rendering is an explicitly SDR, square-pixel workflow; unsupported formats fail clearly rather than silently dropping the grade.

## Develop

* Swift 6: `swift test` runs the portable core on Linux or macOS.
* macOS with Xcode supporting iOS 18: `brew install xcodegen`, `xcodegen generate`, open `ZXCTouch.xcodeproj`.
* GitHub Actions creates an unsigned device IPA artifact; sign locally with your own Apple account before installation. No credentials in this repository. A successful build alone is not a real iPhone test.

License: MIT.
