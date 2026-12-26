# Angel Touch

Free, local-first video and photo editor for iOS 18+. Open a local file and edit without an account, AI credits, subscriptions or an export watermark.

## 0.3.0 — Photo studio and camera motion

- Choose **Photo studio** from the start screen or Projects. You can also use the filters icon above a video preview. In **Frame**, open the selected original photo or extract a source frame from inside the selected video. Extraction reads the uncomposited source at the playhead, before timeline crops, motion and captions.
- **Cutout → Magnet** uses Apple Vision on demand. Tap one subject, use **Add** to keep another, or choose **Remove background** for all detected subjects. **Erase** and **Restore** work even when Vision cannot find a subject. A magnifier helps place each stroke. Use clear, blurred or solid backdrops, adjust the edges, add a white outline or choose another background photo from Photos or Files. Replacement photos fill the final frame from the center.
- **Looks** previews nine effects on your image. **Adjust** changes exposure, contrast, saturation, warmth and vignette. **Crop** supports five aspect options, rotation, mirroring, zoom and drag to reframe. Compare against **Original**, undo or redo edits and reset.
- **Export** creates a fresh sRGB PNG with alpha. Save to Photos, share to Files or add a new three-second still to the active timeline. Video uses a black background for transparency. For a smaller file, prepare a JPEG copy at 60–100% quality. Choose the full output size, 2048 px or 1080 px when the source is large enough. Transparent areas become white in JPEG. Check the actual file size before sharing.
- Photo edits last for the current session, so save a copy before closing. Inputs are decoded up to 1600 pixels on the long side for preview and up to 4096 for output, before cropping. Vision runs on preview pixels. On export, the original helps refine the resized mask and the brush strokes are drawn at output resolution.
- **Frame → Motion** adds push in, pull out, four drift directions and punch on forward-playing photos and videos with one view. Trimming and splitting preserve the original motion curve. Pick **None** to remove it. Motion projects use format v4 and require this build. Projects with no motion still use v1/v2.
- For a slideshow, use **Motion** to alternate zoom or drift across unanimated photos on one track. **Edit → Close gaps** moves clips on that track only. Both actions support one-step undo.
- **Projects** shows cover thumbnails, clip counts and durations. Search, sort, rename or save an independent copy without copying media. The start screen, library, photo tools and key timeline controls support Russian and English. Some detailed editor panels still use English.

Editing and rendering run on device. iCloud-only originals may need to download through the system picker first. The app never sends an image to a server when recognition fails. Review [the design notes and device test plan](docs/RESEARCH.md#photo-studio-and-motion) before distribution.

**Early development.** The first native editor includes Files import (video, still image and audio), Photos video import, non-destructive clip edits, undo/redo, canvas presets, local project persistence, AVFoundation preview and MP4 export. These are implemented in source; CI compiles the app, and real-device validation is still required.

The next native stage adds Smart Crop (local image/video samples), manual source framing, and MultiView from two synchronized regions of the same original, with one shared audio track. These edits are persisted on individual clips, non-destructive, and use the same AVFoundation composition for preview and export. The simulator workflow exercises synthetic crop and two-view export and captures actual app screenshots. Physical-device speed and media-format coverage still need qualification.

The next iteration integrates the local highlight ranker with audio-RMS and bounded visual-motion extraction from a recorded clip (up to 15 minutes). Users can review candidates and append selected cuts while preserving the original; no verified kill detection or cloud upload. Manual framing adds a true source-pixel grid and 1-pixel edge nudges when the original dimensions are known. Corner-only marks do not trigger unsafe automatic edge removal. For oversized stills, the current rendered proxy differs from the original pixel grid. Native synthetic audio/video/trim-range checks are run by the simulator workflow; actual device performance is not yet measured.

The Smart Media Index stores bounded local scalar evidence for reuse between highlight and quiet-gap workflows, with explicit cache-hit reporting and original-media preservation. Review can export just the selected gapless montage as a separate MP4, without altering the project. See [research and design rationale](docs/RESEARCH.md). Chroma key is still a portable matte reference, not native rendering. Reverse is supported in timeline metadata, not media rendering. The caption stage adds opt-in local speech recognition where the iPhone supports the selected language, review and correction, source-timed persistence, preview captions, and a separate SRT export. MP4 export can explicitly include frame-aligned captions in a selected local style, or keep video clean; SRT remains a separate option. Burn-in supports up to UHD 4K; for larger Original or 8K canvases use clean MP4 plus SRT, or explicitly choose a smaller canvas. Unsupported on-device recognition never falls back to uploading media. See the [architecture](docs/ARCHITECTURE.md).

Game Events adds an explicit on-device Vision OCR pass (at most five minutes of selected footage), recognizes a bounded game-banner vocabulary and requires a newly confirmed phrase plus independent sound or motion evidence. Ordinary highlights and quiet-gap analysis do not run OCR. The game-event score is a review ranking, not verified gameplay intent, kill count, or accuracy. A first-draft selector offers whole candidate windows under a 15/30/60-second ceiling; it preserves originals and exports separately. See [research notes](docs/RESEARCH.md) for limitations.

Beat Guide analyzes a selected local soundtrack or recorded clip (up to five minutes), marks observed periodic attacks and provides optional estimated tempo. Navigate to markers or explicitly split a selected clip at a nearby legal beat, even when the guide belongs to another audio track. No automatic retiming, licensed-music dependency or fabricated beat grid.

The editor workspace uses a time-proportional, zoomable multi-lane timeline, a real playback clock and transport, source thumbnails, and grouped contextual editing tools. Responsive layout and reduced-motion support are designed for mobile use; physical-device performance still needs verification.

The audio mixer adds independent clip volume (0–100%), mute, and linear fade-in/fade-out in the Audio tools. These are non-destructive, source-time edits shared by native playback and MP4 export. Cutting or duplicating a clip keeps its existing gain curve instead of restarting its fades; applying new settings deliberately re-anchors the curve. Overlapping audio lanes are mixed independently; no loudness normalization or automatic limiter is implied. Local highlight, speech and beat analysis still reads the original source. See [architecture](docs/ARCHITECTURE.md).

## 0.2 device-feedback update

- Photos and video import are explicitly available from the system Photos
  chooser; Files accepts stills, movies and audio. Ordered multi-selection
  stages one item at a time and commits the selection as one undoable edit.
  The original remains an app-owned source; an extensionless image provider
  file is identified before media import.
- Projects: the Back button leaves the editor and opens a local draft
  library with New and reopen. Old project.json is preserved, and other
  drafts have independent UUID documents. Cancel or leave during an operation;
  the editor does not accept a replacement edit while cancellation drains.
  A cloud-backed provider copy may take time to drain.
- Select the second visual clip of an adjacent primary-track cut and tap
  Fade through black (or Remove fade). The transition is rendered in the
  shared native preview/export composition and does not change original
  audio or duration. Older builds cannot read transition-bearing v2 drafts.
  Cross-dissolve, wipe and other transition styles are not yet implemented.
- Highlights adds a sensitive dual-cue fallback when strict review has no
  candidates; single-channel peaks still do not claim a highlight. The
  scan reports how much audio, motion and text evidence it measured.
  Short game-event scans sample text more often. A missing decoded frame
  no longer automatically aborts a scan or creates motion across the gap.
  These remain deterministic, reviewable candidates, not a game-specific
  neural event classifier.
- The portable core and native simulator receipt cover transition timing,
  old draft preservation, provider bridge / actual still MP4, dual-cue
  controls, and decoded transition pixels. Actual PhotosPicker gestures,
  long iCloud imports, real iPhone performance and speech recognition still
  require physical-device confirmation.

## Develop

* Swift 6: `swift test` runs the portable core on Linux or macOS.
* macOS with Xcode supporting iOS 18: `brew install xcodegen`, `xcodegen generate`, open `AngelTouch.xcodeproj`.
* GitHub Actions creates an unsigned device IPA artifact; sign locally with your own Apple account before installation. No credentials in this repository. A successful build alone is not a real iPhone test.

License: MIT.

## 0.2.1 — Angel Touch, original canvas and update channel

The repository, build target, executable and display name use Angel Touch.
The original iOS bundle identifier (io.github.triple6xseven.zxctouch) is
retained so subsequent local signing can reuse the existing app identity.
Use the same signing account and provisioning identity as the original
installation. Builds briefly published with the alternate angeltouch
identifier have a separate private container; iOS does not automatically
transfer their projects. Do not remove any installation containing media
or projects that have not been backed up. Internal media folder names are
unchanged.

The canvas menu accepts the selected source's original upright dimensions
when even and within UHD 8K (7680 × 4320 or its portrait equivalent), plus
720p, 1080p, 1440p, 4K and 8K landscape/portrait options. The preview's render
scale is limited separately to 1920 pixels on the longest side; the exported
composition uses its requested size. High-quality export creates bounded
still intermediates from the owned originals instead of relying on the
1920-pixel preview image. Choosing an oversized preset for a small input
cannot invent source detail. Timing currently remains 30 fps.

Above UHD the explicit HEVC reader/writer path checks actual local encoder
availability, streams composited frames and PCM/AAC audio with cancellation,
and verifies decoded/encoded video dimensions and duration before publishing
the MP4. A device that cannot encode those dimensions reports an error, not
a fake 8K file. 8K hardware support and physical-device performance are not
established on iPhone XS Max. Test the actual exported file on a capable
device; simulator qualification is only a smaller encoder/geometry witness.

**Updates:** approved public CI releases are created only after both portable
and native simulator jobs succeed, and only for the current main. The IPA is
unsigned: use Sideloadly or AltStore Classic with your own Apple account.
Once a release has been verified, the stable download/source locations are:

- [Releases](https://github.com/triple6xseven/angel-touch/releases)
- [Unsigned IPA](https://github.com/triple6xseven/angel-touch/releases/latest/download/Angel-Touch-unsigned.ipa)
- [AltStore Classic source](https://github.com/triple6xseven/angel-touch/releases/latest/download/altstore-source.json)

AltStore must be paired with AltServer; a free Apple ID still requires the
usual periodic refresh. The editor itself does not install executable code.
The publisher embeds the CI build number, validates the real IPA metadata,
publishes a build-pinned URL and hash, and makes the release visible only
after all assets have been uploaded.
