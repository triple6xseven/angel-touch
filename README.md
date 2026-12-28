# Angel Touch

Free, local-first video and photo editor for iOS 18+. Open a local file and edit without an account, AI credits, subscriptions or an export watermark.

[Development roadmap and architecture decisions](docs/ROADMAP.md)

## 0.3.0 — Photo studio and camera motion

- Choose **Photo studio** from the start screen or Projects. You can also use the filters icon above a video preview. In **Frame**, open the selected original photo or extract a source frame from inside the selected video. Extraction reads the uncomposited source at the playhead, before timeline crops, motion and captions.
- **Cutout → Magnet** uses Apple Vision on demand. Tap one subject, use **Add** to keep another, or choose **Remove background** for all detected subjects. **Erase** and **Restore** work even when Vision cannot find a subject. A magnifier helps place each stroke. Use clear, blurred or solid backdrops, adjust the edges, add a white outline or choose another background photo from Photos or Files. Replacement photos fill the final frame from the center.
- **Looks** previews nine effects on your image. **Adjust** changes exposure, contrast, saturation, warmth and vignette. **Crop** supports five aspect options, rotation, mirroring, zoom and drag to reframe. Compare against **Original**, undo or redo edits and reset.
- **Export** creates a fresh sRGB PNG with alpha. Save to Photos, share to Files or add a new three-second still to the active timeline. Video uses a black background for transparency. For a smaller file, prepare a JPEG copy at 60–100% quality. Choose the full output size, 2048 px or 1080 px when the source is large enough. Transparent areas become white in JPEG. Check the actual file size before sharing.
- Photo edits last for the current session, so save a copy before closing. Inputs are decoded up to 1600 pixels on the long side for preview and up to 4096 for output, before cropping. Vision runs on preview pixels. On export, the original helps refine the resized mask and the brush strokes are drawn at output resolution.
- **Frame → Motion** adds push in, pull out, four drift directions and punch on forward-playing photos and videos with one view. Trimming within the original range and splitting preserve the original motion curve; restoring source beyond its anchor reapplies the same preset across the new selection. Motion remains active with color grade and green screen. Pick **None** to remove it. Motion projects use format v4 and require this build. Projects without motion use v1/v2, or v3 when a photo has extended virtual duration. v4 supports both extended photos and motion. Existing grade, key, audio and captions are retained on save.
- For a slideshow, use **Motion** to alternate zoom or drift across unanimated photos on one track. **Edit → Close gaps** moves clips on that track only. Both actions support one-step undo.
- **Projects** shows cover thumbnails, clip counts and durations. Search, sort, rename or save an independent copy without copying media. The start screen, library, photo tools and key timeline controls support Russian and English. Some detailed editor panels still use English.

Editing and rendering run on device. iCloud-only originals may need to download through the system picker first. The app never sends an image to a server when recognition fails. Review [the design notes and device test plan](docs/RESEARCH.md#photo-studio-and-motion) before distribution.

**Early development.** The first native editor includes Files import (video, still image and audio), Photos video import, non-destructive clip edits, undo/redo, canvas presets, local project persistence, AVFoundation preview and MP4 export. These are implemented in source; CI compiles the app, and real-device validation is still required.

The next native stage adds Smart Crop (local image/video samples), manual source framing, and MultiView from two synchronized regions of the same original, with one shared audio track. These edits are persisted on individual clips, non-destructive, and use the same AVFoundation composition for preview and export. The simulator workflow exercises synthetic crop and two-view export and captures actual app screenshots. Physical-device speed and media-format coverage still need qualification.

The next iteration integrates the local highlight ranker with audio-RMS and bounded visual-motion extraction from a recorded clip (up to 15 minutes). Users can review candidates and append selected cuts while preserving the original; no verified kill detection or cloud upload. Manual framing adds a true source-pixel grid and 1-pixel edge nudges when the original dimensions are known. Corner-only marks do not trigger unsafe automatic edge removal. For oversized stills, the current rendered proxy differs from the original pixel grid. Native synthetic audio/video/trim-range checks are run by the simulator workflow; actual device performance is not yet measured.

The Smart Media Index stores bounded local scalar evidence for reuse between highlight and quiet-gap workflows, with explicit cache-hit reporting and original-media preservation. Review can export just the selected gapless montage as a separate MP4, without altering the project. See [research and design rationale](docs/RESEARCH.md). Green-screen compositing uses the source matte in the native picture pipeline; see the Green screen and overlays section for scope and limits. Reverse is supported in timeline metadata, not media rendering. The caption stage adds opt-in local speech recognition where the iPhone supports the selected language, review and correction, source-timed persistence, preview captions, and a separate SRT export. MP4 export can explicitly include frame-aligned captions in a selected local style, or keep video clean; SRT remains a separate option. Burn-in supports up to UHD 4K; for larger Original or 8K canvases use clean MP4 plus SRT, or explicitly choose a smaller canvas. Unsupported on-device recognition never falls back to uploading media. See the [architecture](docs/ARCHITECTURE.md).

Game Events adds an explicit on-device Vision OCR pass (at most five minutes of selected footage), recognizes a bounded game-banner vocabulary and requires a newly confirmed phrase plus independent sound or motion evidence. Ordinary highlights and quiet-gap analysis do not run OCR. The game-event score is a review ranking, not verified gameplay intent, kill count, or accuracy. A first-draft selector offers whole candidate windows under a 15/30/60-second ceiling; it preserves originals and exports separately. See [research notes](docs/RESEARCH.md) for limitations.

Beat Guide analyzes a selected local soundtrack or recorded clip (up to five minutes), marks observed periodic attacks and provides optional estimated tempo. Navigate to markers or explicitly split a selected clip at a nearby legal beat, even when the guide belongs to another audio track. No automatic retiming, licensed-music dependency or fabricated beat grid.

The editor workspace uses a time-proportional, zoomable multi-lane timeline, a real playback clock and transport, source thumbnails, and grouped contextual editing tools. Responsive layout and reduced-motion support are designed for mobile use; physical-device performance still needs verification.

The audio mixer adds independent clip volume (0–100%), mute, and linear fade-in/fade-out in the Audio tools. These are non-destructive, source-time edits shared by native playback and MP4 export. Cutting or duplicating a clip keeps its existing gain curve instead of restarting its fades; applying new settings deliberately re-anchors the curve. Overlapping audio lanes are mixed independently; no loudness normalization or automatic limiter is implied. Local highlight, speech and beat analysis still reads the original source. See [architecture](docs/ARCHITECTURE.md).

The Color Grade tool offers non-destructive per-picture exposure, contrast, saturation and warmth, plus editable presets. Applying changes uses the same native composition in playback and MP4 export, including captioned output. Neutral editing retains the original built-in composition path. Graded rendering is an explicitly SDR, square-pixel workflow up to UHD 4K; unsupported formats fail clearly rather than silently dropping the grade.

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

### Quick outputs for everyday edits

The Export menu offers clean/captioned MP4, timeline audio as M4A using the actual mix, and a clean PNG from the paused playhead (up to 1920 px). Share each completed output into Photos/Files/other apps. The source and project remain unchanged; this is not a screenshot of the editor.

### Green screen and overlays

Select a picture clip, scrub to the intended timeline time and use **Frame → Overlay at playhead** to place it on an available upper picture lane without copying its audio. Open **Frame → Green screen** to review a local source sample on a checkerboard, adjust green threshold, edge softness and shadow protection, then Apply. The actual lower picture appears through keyed areas; without a lower picture the canvas stays black. Undo restores edit state, not the original file. Native SDR effect canvases are bounded to 4K.


## 0.2.2 — basic timeline editing

- Arrange moves a selected clip earlier/later within its lane and can delete
  it while closing the time it occupied. Original media, unrelated gaps and
  other lanes are unchanged; all edits participate in Undo/Redo.
- Ripple trim opens the entire source range again, allowing previously
  removed footage to be restored. It keeps the selected clip anchored and
  shifts later clips on that lane by the exact duration delta. Disable
  ripple to trim within the current interval without moving other clips.
- A photo duration can be set from 0.25 to 60 seconds. Its native still proxy
  is stretched in the actual AVFoundation composition, not padded with black.
  Extended photo projects use format v3 to avoid silent misrender in old
  versions; other photo instances, source bytes and separate audio remain
  unchanged.
- The portable core tests ordering, gap preservation, undo, overflow and
  atomic rejection. Native simulator smoke exports a reordered green 3-second
  still + red 7-second still and checks the actual red frame at second 8.
  Physical iPhone touch/codec performance is separate.

## 0.2.3 — Motion picks for silent/visually active videos

Select a video, open AI, and choose **Motion picks**. This mode scans
observed visual movement alone, without decoding sound or running OCR, ranks
whole nonoverlapping 2–5 second windows, and opens an editable 15-second
draft by default. Change its budget to 30/60 seconds, preview each shot,
export a separate MP4 or append the chosen windows. No originals are changed.

Motion picks is deliberately distinct from dual-cue Highlights and
Game Events. A candidate is not a classified event or promise of virality.
Repeated motion across time bins and sufficient known-frame coverage are
required; static video, one-frame flashes, duplicate timestamps, unknown
frames and audio-only peaks cannot manufacture a suggestion. The small
visual-only cache cannot be mistaken for a full audio/motion evidence tape.
The portable test exercises silent, static, sparse and continuous inputs,
and native CI uses a real generated silent video plus MP4 export/readback.
Physical gameplay still needs testing; for some very slow scenes a manual
selection may be more appropriate.

## 0.2.4 — Keep this shot

In AI → Motion picks, **Keep this shot** starts from the paused playhead
in the selected video. Adjust the source start and 1/2/3/5/8-second duration,
use ±0.1-second nudges, then **Pin and preview**. The chosen source interval
remains whole in the 15/30/60-second auto draft, before time is allocated to
ranked detections. If it overlaps a detection, that detection is temporarily
excluded rather than duplicated or cut. Removing the pin restores the
original ranked candidates. This also works when motion scanning returns
no suggestions. The pin is a manual creative decision, not an AI event.

The portable planner checks exact budget reservation, overlap and invalid
ranges. Native CI checks a real quiet source interval mixed with motion
candidates, including the resulting decoded MP4 image. The original source
and timeline remain untouched until an explicit append. Physical phone
interaction and real-gameplay editorial quality still require testing.

### Portable editable project backups (local)
From **Projects → … → Create project backup**, save the resulting
`.angeltouch` file to Files using Share. **Restore project backup** creates
a separate draft and new original-media references; it never replaces the
current project. The backup includes the selected draft's original media and
editable timeline, including captions, transitions, color grade, chroma key,
motion and audio envelopes. No cloud service or external library is required.
The bounded uncompressed stream stores exact lengths and SHA-256 digests of
the manifest and each original; corrupt files, unknown versions and incorrect
source metadata are rejected. The format is not encrypted: keep copies private.
Current limit: 4 GiB of originals, 512 assets, 8 MiB project manifest. Keep enough
free disk for temporary files and restored originals. Share into Files rather
than relying on the temporary export. Native CI checks real source bytes,
independent IDs, decoded MP4 and rejected corruption; physical XS Max remains
untested.

**Before testing newer effects on an important project:** create an editable
backup *before* applying the new effect. New readers preserve older drafts,
but older IPAs may reject newer effect styles or curves even when the
project still declares v9; stacked effects declare v10. Restoring a compatible
pre-edit backup creates a separate project. A backup made after applying
new effects does not make the project compatible with an older reader.
A rendered MP4 is not an editable rollback point.

### Privacy masks for recorded media
Select a forward photo or video and open **Frame → Privacy mask**.
Choose a raw source region (portrait footage may appear sideways in this
picker because it uses encoded coordinates) and blur, pixelate or apply an
opaque cover. On video, **Find face** proposes the largest visible face at
the chosen source frame; adjust it manually. To follow a face, plate or
other selected object, go to the start, select it and choose **Track selected
region** (up to 30 seconds; samples at 6 Hz, up to 512px, with padded unions
and confidence rejection). If tracking loses the object, the partial track
is not applied. Review the entire preview and **export**, especially
occlusions and motion between samples. These are editing tools, not
guaranteed anonymization; opaque covers are strongest. The original source,
source-frame tools and thumbnails remain unmasked. Masks are one region per
clip, non-destructive, source anchored, validated on restore and preserved by
split/trim/duplicate; expanding a tracked clip beyond its evidence is rejected.
Projects with a mask use format v5; earlier v1–v4 remain readable, while
older apps cannot silently discard a mask. Preview, MP4 and timeline PNG use
the same custom compositor, with the established 4K/square-pixel limits.
Native CI checks blur/pixelation and tracking with a **synthetic** moving target.
No automatic number plate recognition, guaranteed face coverage, or
generative object removal is claimed.

Native API references:
[Apple Vision object tracking](https://developer.apple.com/documentation/vision/vntrackobjectrequest)
and [raw encoded image aperture](https://developer.apple.com/documentation/avfoundation/avassetimagegenerator/aperturemode-swift.struct/encodedpixels).

### Background repair (static camera)
In **Frame → Background repair**, choose a clean reference frame from the
original video where the object is absent, mark the region in the target,
review the target frames and Apply. Real pixels from the clean frame replace
only the selected region before grade/key/mask/crop/motion. This is a true
clean-plate composite, not a blur or a generative inpainting model. It works
best with a fixed camera and stable lighting; moving camera, changing
background or objects present in every frame require a future method.
Only the copied reference patch is retained in the render graph. The bounds
are 4K source geometry, no more than half of a frame per patch, up to 8 unique
patches and a total 8 Mi pixels. Source bytes remain untouched. Editable
format v6 preserves privacy masks, motion and every previous field; older
apps refuse the document rather than silently dropping the repair.
