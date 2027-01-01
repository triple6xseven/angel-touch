# Angel Touch roadmap

## Current state · 30 December 2026

[Release and device-use evidence](../README.md) records the current working product, including successful regular use on a physical iPhone.

**Verified reference baseline.** [0.3.29 · build 246](https://github.com/triple6xseven/angel-touch/releases/tag/angel-build-246) maps to [`e67584891655a52c2eddb1bfb2e72ade5bd8bd53`](https://github.com/triple6xseven/angel-touch/commit/e67584891655a52c2eddb1bfb2e72ade5bd8bd53). Both CI jobs and [publication](https://github.com/triple6xseven/angel-touch/actions/runs/52717861555) succeeded. The [build record](../README.md#get-the-build) includes the pinned unsigned IPA digest; use the [release list](https://github.com/triple6xseven/angel-touch/releases/latest) for newer downloads.

- **Editing.** Local draft library, portable editable backups, ordered import, multi-lane timeline, ripple operations, one playback clock, clip mix and fade through black. Constant rates, editable velocity sections, Smooth Join, freeze frames, camera paths, effect keyframes and ordered picture effects are part of the baseline.
- **Photo and picture.** Vision cutout and brush correction, Retouch, Fast Crop, Fast Markup, source framing, masks and static-camera background repair. The landscape workspace includes adjustable panels, compact controls and Quick Pocket.
- **Review and output.** Highlight suggestions, quiet-gap review, Game Events, Motion picks, Beat Guide and supported on-device transcription. Clean or captioned MP4, SRT, M4A, clean PNG and a single background movie snapshot up to 1080p.

**Physical iPhone compatibility: complete.** I use the installed editor regularly on my iPhone. On December 29 I reconfirmed smooth, responsive operation without noticeable lag, especially in the landscape workspace. On December 30 I successfully queued five photos for background removal and sticker creation. These are hands-on observations; new builds and quantitative benchmarks have their own acceptance checks.

**Simulator-qualified.** The [native checks](../scripts/capture-simulator.sh) exercise synthetic media and selected real encode/decode paths, including audio, speed, freeze, effects, privacy and backup restoration. Quantitative frame pacing, memory and thermal measurements, OCR accuracy across games and speech support across locales remain independent work.

**Unsupported in this release.** General video reversal, cross-dissolves with overlapping source handles, generative removal, persistent multi-job background rendering, guaranteed background execution after suspension and universal high-resolution codec support.

## In review / next

These proposals are outside the verified build 246 baseline. Check the linked reviews and exact main commit before moving a feature to released status.

| Area | Scope | Integration boundary |
| --- | --- | --- |
| [#86](https://github.com/triple6xseven/angel-touch/pull/86) | Photo Studio and Fast Photo stable layout during cutout and retouch; floating readable notices | Repeat the same mounted photo sequence; verify the exact native revision. |
| [#87](https://github.com/triple6xseven/angel-touch/pull/87) | Optional Angel Glass appearance, precision rulers with optional haptics, and six original cinematic grades | Preserve both existing appearances and legacy slider layouts by default; native review before release. |
| [#57](https://github.com/triple6xseven/angel-touch/pull/57) | Creative transitions, audio pitch policy, inspection preview and bounded reverse copy | Coordinate project decoding, playback and export together. |
| [#54](https://github.com/triple6xseven/angel-touch/pull/54) | Director 2.0, local media analysis and speech, batch cutout | Keep suggestions reviewable and tied to the correct source. |
| [#56](https://github.com/triple6xseven/angel-touch/pull/56) | Dynamic Captions 2.0, based on #54 | Verify saved projects, compositing and frame-level output after integration. |

### Editable backup compatibility for creative transitions and MultiZone

The creative transition and four-window source-layout candidates use timeline
schema versions 12 and 13 respectively. Ordinary single/dual-zone and
fade-to-black projects retain the earlier schema. An inactive sequence can
contain new features, so the complete document and editable backup must reject
incompatible older readers rather than silently dropping that sequence.
Make an editable backup before applying these tools if you expect to return
to an older build; exporting a movie is not an editable backup.

MultiZone keeps the source selector and Add button above the scrolling
inspector. A selected upper window can move left or right, or be removed
without changing other source rectangles. The final upper window can only be
removed by explicitly choosing Single crop. These edits are staged in Framing
until Apply and use the same source clock; the order changes neither audio
nor the original file. Portable tests cover all six four-zone reorderings,
reversal, invalid indices, removal and Undo/Redo. Mounted crop/reorder and
decoded media are separately required in the native run.

On December 31 the actual prior reader (main
[`e99b83a`](https://github.com/triple6xseven/angel-touch/commit/e99b83a8471265be863e8f507c49a43fce96f45c))
and the new reader passed a 36-case Linux compatibility check:
each read six synthetic projects as a flat timeline, a two-sequence document
with an unedited active sequence, and an editable archive manifest. The new
reader accepted all 18; the prior reader accepted all nine compatible
inputs and rejected all nine requiring new schema features. This tests
manifest and project decoding, not physical-device archive I/O or export.

To reproduce, build both isolated checkouts with the same Linux Swift
toolchain, then pass the prior and current `swift build --show-bin-path`
directories to [check-project-compatibility.sh](../scripts/check-project-compatibility.sh).
The portable regression also checks refusal of a forged version downgrade
inside an inactive sequence.

### Creator Tools priorities

1. **Timeline navigation (merged after build 161).** [#58](https://github.com/triple6xseven/angel-touch/pull/58) adds Fit, 1×–64× zoom, frame stepping and cut jumps. The [release-mode fixture](https://github.com/triple6xseven/angel-touch/actions/runs/52461693112/job/162291884242) compared the index with a full scan for 240 queries on 8,192 clips. These are query checks, not iPhone frame-rate measurements. Follow-up device usability checks include accessibility and Dynamic Type.
2. **Markers and range.** Start with session-only notes, color, IN/OUT and snap to nearby cuts, playhead and markers. Provide exact manual steps. Select whole clips by range or track. Before enabling batch edits, verify one undoable transaction, selection and playhead restoration, collision rejection, retained source curves and transitions. Keep persistence and track mix controls behind a coordinated project and render change.
3. **Export Studio.** Queue immutable snapshots for the existing 1080p route, validate options before work and make cancellation, failure, retry and interrupted state explicit. Require a decoded file and audio check before expanding the encoder or resolution matrix. A range selector alone cannot authorize a partial export.
4. **Audio timeline.** Derive a bounded waveform from measured local PCM. Preserve unknown spans, invalidate on source replacement and map retimed clips through `ClipTimeMap`. Check scrolling, cancellation and memory use with large inputs.

## Release and device checks

- Preserve the native iOS 18+ application, bundle ID `io.github.triple6xseven.zxctouch` and editable projects. Accept compatible older documents and reject unsupported formats. Resolve concurrent schema changes before assigning versions.
- Keep provider imports, original files and project references safe. Test the backup boundary with 512 and 513 assets, 4 GiB payloads and 8 MiB manifests. Plan an early size check and recovery after interrupted operations without automatically discarding media.
- Require green `editing-core` and `ios-native` for the exact revision. Inspect the final unsigned package, executable, identifier, minimum OS, assets and checksum. Keep previously published releases immutable.
- Initial iPhone compatibility is confirmed through my regular use. For new releases, repeat portrait and landscape editing, orientation changes and narrow layout. Use the same clips for before/after seek latency, dropped frames, peak memory, battery and thermal measurements.
- Verify local and provider-backed media, interruptions, offline recognition, original bytes and decoded output. Keep personal recordings and credentials out of public fixtures.

## Technology decisions

| Layer | Technology | Decision |
|---|---|---|
| Interface | SwiftUI | Keep native, fast timeline gestures, accessible controls, compact and landscape layouts. |
| Editing engine | AVFoundation / AVAssetReader, AVAssetWriter, AVMutableComposition | Keep native hardware-backed decode/encode and one edited project graph. Use VideoToolbox where measured and needed. |
| GPU effects | Core Image today; Metal/Metal Performance Shaders next | Core Image already gives a real accelerated path for grade/key/masks. Add custom Metal shader stages only where a common compositor and measured benefit justify it; no second incompatible renderer. |
| PixelSnap | Swift geometry + Accelerate/vImage | Improve robust boundary classification and vectorized image analysis, no model required for ordinary cases. |
| MultiZone | Existing synchronized MultiView + Core Image/Metal | Extend two regions to reusable layouts, pixel-exact mapping, separate optional overlays and a common original clock. |
| Local intelligence | Vision, Core ML | Vision for face/OCR/object evidence; optional trained models for semantic analysis, segmentation, depth and speech. Quantized models and device capability tiers, benchmark before default enablement. |
| Audio analysis | AVFoundation + Accelerate/vDSP | Real PCM, efficient FFT/onset/pacing, beat markers and tempo estimates. Reuse existing bounded tape rather than repeat scans. |
| Captions | On-device Apple Speech (existing), evaluate whisper.cpp and Core ML | Test local multilingual ASR including word timestamps and confidence; optional model packs, no Python. Compare word error rate, latency, peak memory and energy on owned device. Faster Whisper is a research baseline, not an iOS Python dependency. |
| Project storage | Versioned Codable JSON + separately owned media and portable backups | Keep canonical JSON, typed edits, atomic transactions. Consider SwiftData only as a derived search/cache index after measurement, not a second source of truth. |
| CI/build | XcodeGen, GitHub Actions | Keep unsigned IPA and native/portable tests; preserve separate simulator and physical-device facts. |

---

# Archived planning notes · through 29 December 2026

The following entries preserve earlier proposals, build checkpoints and experiment results in their original sequence. References to *candidate*, *pending*, *next* and *current* below describe those historical checkpoints. Use the dated summary above for the release baseline and current priorities.

## Historical build 80 baseline and follow-up candidates

- **Released baseline (build 80, 0.2.1):** local timeline, import/export,
  crop/pixel magnet, synchronized MultiView, highlights/pacing/game-event
  analysis, beat guide, local captions/SRT/burn-in, clip audio gain/fades,
  grade, green screen/overlay, timeline M4A and clean PNG. Native proofs are
  synthetic. At the time of this entry, my hands-on testing was still pending.
- **#20, merged source:** reorder, ripple trim and delete, extended photos,
  Motion Picks for silent footage, pinned manual shots. PR native and portable
  green (203 tests); main build #83 publication retry pending at this checkpoint.
- **#21, candidate green (217 tests + five native receipts):** Photo Studio,
  Vision subject cutout/manual erase-restore brush, photo filters/background
  replacement and PNG/JPEG, source-frame extraction, project organizer,
  seven camera movement presets, slideshow, English/Russian. Ready on main;
  wait for ordered publish.
- **#22, candidate:** portable editable project backup/restore. Local
  `.angeltouch` stream with manifest/per-original digests, no overwrite,
  cap 4 GiB/512 sources/8 MiB project manifest. Core and iOS compilation
  successful; native restoration/export proof pending.
- **#23, candidate:** fixed privacy blur/pixelation/opaque cover, initial
  face suggestion, bounded local generic tracking of selected face, plate or
  other object. Source-anchored v5, shared render graph, no silent fallback,
  reject lost tracking, review required. Single region and 30-second track
  limit for first implementation. Native tests pending at this checkpoint.
- **Background repair candidate:** real clean reference frame patch to
  remove an object from a static camera shot. v6 retains masks and all earlier
  fields. User chooses a frame where object is absent. This is useful removal,
  not generative inpainting; native tests required. General moving-camera
  object removal is separately planned.

## Implementation order following the active stack

### 1. Timeline and timing foundation (highest leverage)

- Constant speed and **Velocity / Speed Ramp**: a single monotonic source↔
  timeline time mapping with exact source intervals, keyframes, trim, split,
  reverse/hold and undo. AVFoundation time scaling first; then pitch-preserving
  audio and quality modes for slow motion, avoiding hidden frame duplication.
  First variable-rate candidate: exact rational forward segments (0.25×–4×),
  source-complete stepped presets, project schema v8, trim/split/ripple/undo
  and portable-draft restoration. A source-time graph with a draggable marker
  supports adding and joining sections, precise rate choices, actual output
  duration and one Apply/Undo. Caption, beat and motion projections share
  the same clock. Native preview and MP4 checks are mandatory; continuous
  speed curves, pitch preservation, optical flow and reverse/hold combinations
  remain separate qualification work. Smooth Join candidate: local 4–8-step
  monotonic acceleration transition across two editable sections, exact original
  source extent and output duration, rejects overshoot/invalid grids. Actual
  native video/audio qualification is required; not continuous motion interpolation.
  Freeze Frame candidate: capture a clean, privacy-preserving composited canvas
  at the 30fps playhead, insert a 0.5–3s editable still with global ripple of
  all tracks, silence/caption gap during the hold, one Undo. Up to 1920px per
  side initially; reject transitions or incompatible retime boundaries.
- Native **Beat Sync**: snap transitions/cuts/velocity keyframes to verified
  beat markers, selectable bar density and confidence; original audio and
  timeline untouched until a reviewed proposal is applied.
- Shared timed effect descriptor/parameter curves, frame budget and
  independent render parity. Add **RGB Glitch**, chromatic aberration,
  **Camera Shake**, **Motion Blur** (real motion-dependent sampling, not
  whole-frame blur), **Cinematic Glow**, film grain, crop-relative lens vignette and artistic tilt-shift focus, and color looks. Effects
  should be bounded, reversible, aesthetic presets with adjustable intensity.
- **Dynamic Captions**: word-level timings and safe word highlighting,
  editable transcript, layout templates (safe margins, contrast, optional
  animation), export burn-in and SRT separately. Existing cue-level captions
  are the fallback when exact word timing is unavailable.
- **3D Zoom / Parallax**: start with real camera moves (already in #21);
  editable 2–16 source-anchored camera keys with 100–250% zoom, bounded pan,
  interpolated translation and one Apply/Undo. Preview/export reuse native motion
  ramps; actual retimed video fixture required. This is 2D framing, not depth.
  Optional depth estimation and foreground segmentation with Core ML for
  actual layered parallax. No required model for ordinary editing.

### 2. Media Intelligence Engine

One bounded source analysis index, keyed by immutable source identity, source
time range, analysis version and model ID. Publish independent observations
and unknown ranges rather than inventing confidence. Async jobs, cancellation,
model unloading, memory limits and source-safe reuse.

- Speech → editable word/utterance observations and language/timing quality.
- Visual motion → existing Motion Picks and sustained activity evidence.
- Scene cuts → histogram/perceptual features, stable shots, hard cut detector.
- Music → PCM RMS/FFT/onsets, beat/bar confidence and tempo candidates.
- Game highlights → combine motion, audio, HUD/event OCR, actual domain-specific
  evidence where supported; don't label a loud flash a kill without evidence.
- Composition → face/person/objects, safe portrait crop, MultiZone suggestions,
  boundary checks and privacy region proposals.
- Background: fixed selected-region mask and simple known-background clean
  plate first; next multiple masks, keyframe corrections, automatic plate OCR
  proposals, background/foreground segmentation, then local temporal
  inpainting for moving cameras. Compare lightweight Core ML/C++ model
  candidates with real video (temporal flicker, edges, occlusion, RAM, thermal
  load); no promise of universal object removal before its actual test.
- Asset-free/rights-cleared editing templates and user-supplied media only;
  never rely on copyrighted embedded soundtracks or remote media collection.

### 3. AI Editing Director

```text
Local video, photos, user-provided music
          ↓
Media Intelligence (versioned timestamped evidence)
          ↓
Director (request → explicit editable edit plan)
          ↓
Typed commands + validation + single undo transaction
          ↓
Editable Timeline / native preview
          ↓
Same GPU Render Engine / independently checked output
```

A request such as "Make a dynamic 30-second short from my game recording,
choose the best observed moments, align them with the music and add restrained
velocity and motion effects" should create a reviewable project with actual
cuts, captions, effects, and audio tracks. First ship deterministic
templates/scoring/planning over evidence; compare optional local language
models for natural-language instruction, not a giant model doing video
decoding. Keep each action typed, bounded, and verifiable. The director can
explain why it chose a shot, permit manual pins/replacements and undo as a
group; a human can revise any individual edit. No forced API subscription,
external AI may be explicitly opt-in later. Optional native integrations/MCP
should call the same edit commands, not duplicate state or pretend to edit
via screenshots.

### 4. PixelSnap qualification matrix

| Fixture | Required result |
|---|---|
| White and black bars | Accurate outer boundary; original unchanged. |
| JPEG compression ringing/artifacts | Robust edge detection and no clipping valid content. |
| Transparent PNG | Remove only transparent outer margins. |
| Dark photograph without bars | No false cropping. |
| Moving subject in a video | Consistent conservative crop across observed frames, no clipping. |
| Asymmetric margins | Four independent measured sides. |
| Ambiguous boundary | Conservative preview; explicit user approval, no destructive crop. |

Use actual decoded image/video fixtures, EXIF rotations, odd source
dimensions, off-center regions and boundary pixels. Compare predicted crop
with known fixture truth; track false positives, missed border and runtime
p50/p95. Keep manual pixel-exact adjustment for uncertain results.

### Fast Crop Screenshot Borders — everyday utility

- Home shortcut, explicit ordered Photos selection of up to 50 images. Use
  the same native upright-pixel detector as timeline Smart Crop; connect
  it to standalone Photo Studio too. Never silently downsample an automatic
  crop, guess a boundary, or generate a duplicate when there is no reliable
  border. Treat black system UI/home indicators as ambiguous unless a
  strongly verified screenshot-specific rule and manual review distinguish
  them from real content. Preserve exact source pixels and dimensions.
- A single app-owned serial worker stages provider inputs, persists a bounded
  UUID journal, crops/validates actual PNGs, reports real counts and lets
  users navigate other tools. Persist already-staged inputs and outputs;
  resume staged work after restart, require reselection for provider items
  that were not yet locally copied. 64 MiB per file, 512 MiB input/output
  total per queue, no source path stored in journal. Explicit pause,
  resume, per-item review/share/manual editing, and local batch cleanup.
  A UIKit background assertion may allow a short completion interval;
  handle expiration, resume on foreground, never promise processing after
  suspension or termination. Extend this durable job model to import/export
  and other passive operations, rather than holding an editor-wide lock.
- First video background export candidate: independent immutable
  project/caption snapshot and one render lane, explicit Export in background
  for up to 1080p, ordinary timeline editing remains enabled, no mutation
  of the current player's composition by the export, honest preparing/rendering
  phases and cancellable operation, generic completion notification and explicit
  share of a current or earlier snapshot. Pause playback at admission; larger
  canvases keep the existing dedicated export. Prevent concurrent source
  scans, photo batch and foreground full exports to bound resources; cancel
  on memory warning or finite background expiration. The movie snapshot is
  session-local initially, not a promise of resuming after process death.
  Native fixture verifies independently decoded snapshot dimensions after
  an actual editor canvas change and unchanged original bytes.

- Default save creates only verified cropped copies after explicit Save.
  Original Photos assets remain untouched. Uncertain Photos commit recovery
  must not automatically repeat writes. Next: optional read/write permission
  on demand to offer the latest screenshot and up to five recent screenshots,
  letting the user decline and choose any other photos; do not read recent
  media on normal application startup. The explicit recent picker selects
  only the newest allowed screenshot initially, with an opt-in to select
  the additional five, manual toggles, and a Screenshots / All images
  system picker that does not request broad library access. Recent lookup
  honors limited Photos permission, excludes Hidden assets, does not initiate
  iCloud downloads, keeps at most six ephemeral thumbnails, and revalidates
  the selected asset and embedded orientation at staging. No persistent
  Photos identifier or thumbnail in the queue journal.
- Settings output choice: Keep originals (default), Edit in Photos
  (nondestructive PHContentEditingOutput with an adjustment record and a
  recoverable original; Photos stores a rendered JPEG with adjustment data,
  not a lossless PNG-in-place), and Remove originals after saving verified copies
  (explicit confirmation, read/write access, revalidate exact selected
  assets, verify successful output before a separate deletion transaction).
  Never implement deletion as an automatic fallback for failed saves,
  ambiguous crops, Live Photos or unsupported assets. These two optional
  write modes need separate native/device qualification. The reversible
  candidate admits at most six current-session screenshot identities per
  confirmed transaction, revalidates read/write access, edit capability,
  exact staged/current SHA-256, full upright source/crop dimensions, embedded
  orientation, opaque pixels, and modification date before a single PhotoKit
  change block. Refused sources do not trigger any fallback write. The
  preferred output setting only presents a mode; it is not consent. The
  local JPEG/identity fixture qualifies rendering, but an actual Photos
  edit and Revert need a device test. Delete-original remains intentionally
  unimplemented until a separately verified save/delete and confirmation flow.

- References: Apple Photos contentEditingOutput and UIKit extending app
  background execution time; actual behavior is framework/OS constrained.


## Open-source study targets and license gates

Verified public repository links/declared top-level licenses on 2026-12-28.
These are research candidates, not dependencies. Before reuse, pin an exact
commit, review actual source/submodule/asset/model licenses, required notices,
distribution terms and iOS suitability. Do not copy restricted components.

| Repository | What to study | Reuse decision |
|---|---|---|
| [Sprocket](https://github.com/SprocketVideo/Sprocket), [architecture](https://github.com/SprocketVideo/Sprocket/blob/main/ARCHITECTURE.md), [plan](https://github.com/SprocketVideo/Sprocket/blob/main/PLAN.md) | Pure timeline model, native decode/GPU composition, shared preview/export, render cache, proxy policy, time maps, undoable commands and MCP as consumer of command interface. | [MIT root](https://github.com/SprocketVideo/Sprocket/blob/main/LICENSE); desktop C#/.NET/FFmpeg/Skia alpha. Study first; port only useful concepts or individually verified permissive material, no C# desktop runtime in iOS. |
| [Kadro](https://github.com/kadro-studio/kadro) | CapCut-like dynamics and beat-synced montage, templates, local AI workflow, proxy UX. | [MIT + Commons Clause](https://github.com/kadro-studio/kadro/blob/main/LICENSE) restricts selling software whose value substantially derives from it. **Design inspiration only; do not copy code into commercial Angel Touch without separate permission.** Electron/WebGL2 stack not used. |
| [Auto-Editor](https://github.com/WyattBlue/auto-editor) | Conservative automatic pacing, silence/motion segmentation and interoperable timeline ideas. | Declares Unlicense; inspect component terms if reuse. Reimplement native, no Python runtime. |
| [Cutlass](https://github.com/1mrnewton/cutlass) | Agent uses same edit tools as human, command registry/MCP, native mobile constraints, effects and exports. | Root MIT/Apache-2.0 dual license; review individual dependencies. Native iOS/Android capability differs from desktop; no assumption that full desktop engine works on a memory-constrained iPhone. |
| [MLT Framework](https://github.com/mltframework/mlt) | Mature non-linear scheduling, producers/consumers, effect graph. | LGPL-2.1 root with optional GPL components. Architecture only for now; no engine replacement. |
| [Shotcut](https://github.com/mltframework/shotcut) | Proven NLE UX, filters, timeline/codec workflows and QA. | GPLv3; reference only, no code copied to MIT app. |
| [Faster Whisper](https://github.com/SYSTRAN/faster-whisper) | CTranslate2 ASR evaluation and timestamp methodology. | Root MIT; Python wrapper is a reference baseline only. |
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp) | C/C++ local ASR, Metal/Core ML choices and iOS examples. | MIT root; audit exact code, model weights and terms before bundling. Benchmark small model and native Swift bridge; no dependency now. |

[CapCut's velocity guide](https://www.capcut.com/resource/how-to-do-velocity-on-capcut)
is a feature/workflow reference for speed ramps and music timing, not a
license to copy source, proprietary presets or media. Our differentiator:
native editable output, local/private by default, original-source integrity,
repeatable verified quality and a smooth manual alternative to AI.

## Acceptance and ongoing real-device regression testing

- I confirmed initial compatibility in regular use on December 29, 2026. Continue release-specific regression testing. Keep stable prior IPA
  available, same bundle ID, no forced reinstall or loss of drafts.
- Use synthetic CI media + my local test clips (games, portrait,
  car plates, faces, licensed or personally supplied music) without uploading
  originals, secrets or private recordings to the public repository.
- Test iPhone portrait/landscape, 1080p 30/60, long clips, several layers,
  pinch/drag/trim responsiveness, memory peak and thermal throttling,
  model-load/unload, cancellation, foreground/background resume, file-provider
  import, signing/update and backup recovery. 4K capability and heavier
  models are optional, not default performance claims.
- For each milestone, compare repeatable before/after output and real measured
  latency/memory; report negatives and failure to track or detect. Avoid
  claiming privacy certainty, generative removal, automatic kills or
  word-perfect speech based only on synthetic fixtures.

### Timing foundation implementation checkpoint (0.3.4 candidate)

The EditingCore `ClipTimeMap` is the canonical checked boundary/sample map,
with a zero-allocation linear path and bounded, strictly monotone piecewise
knots. Integer mapping uses full-width multiplication/division (no floating
point rounding of absolute clocks). Split/trim, caption projection, beat
markers, source-frame selection, timeline length and geometry now call the
separate clock APIs; tracked privacy uses the same source clock in the native
compositor. Existing v1–v6 documents retain identical 1x semantics and schema.

The piecewise curve is **not yet persisted or editable**. Native composition
still rejects retiming; reverse-rendering, holds, pitch preservation and
optical flow are not shipped. Before enabling speed controls, add an explicit
new project schema, slice/re-anchor curves on trim/split, ripple by timeline
duration, handle exact native track intersections and scale the individual
segments, including audio/delayed tracks, masks and motion cuts. Test real
decoded variable-rate frames, A/V sync, caption timestamps, saved project
roundtrip, and edits at every boundary. Never silently render 1x or drop an
effect. No performance claim until a physical-device run.

### Constant rate candidate (0.3.5)

Edit → Speed introduces 0.25×, 0.5×, 1×, 2× and 4×, one undoable change
that ripples subsequent clips only on the chosen lane. Video and embedded
audio share the same rational native composition scaling; source-time captions,
gain, mask and camera-motion positions keep their anchors. A separate audio
lane can be retimed independently. Existing projects keep their old schema,
v7 is emitted only if a clip uses a nonunit rate. Exact 600Hz source/cut grid
required: unavailable speed options are disabled, invalid cuts fail explicitly
rather than silently trim or drift. Run automatic highlight/quiet-gap work
before retiming (1× required for that workflow). No claim of pitch-preserving
audio, optical flow, smooth variable-rate curves, reverse rendering or device
performance. Native qualification observes actual four-rate MP4 frames and
audio, split/reopen and exact captions. Source media remains unmodified.
Apple references: [native track scaling](https://developer.apple.com/documentation/avfoundation/avmutablecompositiontrack/scaletimerange(_:toduration:)),
[exact time multiplication](https://developer.apple.com/documentation/coremedia/cmtimemultiplybyratio(_:multiplier:divisor:)).

### Everyday interaction and appearance (0.3.6 candidate, hands-on feedback)

In my December 28 testing I found a crop interaction gap: the existing
thirds grid was drawn over an already-cropped preview and every drag was pan.
Free crop now has a full oriented-source viewport, independent corner handles,
move-inside-frame gesture, normalized source bounds (not preview pixels), one
undo per completed drag, and rotate/flip mapping. Inspect actual decoded PNG
dimensions and independent source-colored pixels at both preview/export scales.
The crop tool deliberately shows the original source for precise selection;
Looks/Adjust/Original comparison remain available to review the resulting edit.

Compact contextual inspectors reclaim usable space in portrait and landscape,
with an explicit expanded preview mode, 44-point target requirements, responsive
large-text behavior and no cropping the visible image merely to fill a panel.
Prioritize meaningful information density (selected source/range, active tool,
progress, available output), not decorative filler or tiny tap targets.
Glass is limited to control groups: native Liquid Glass when iOS 26 supports
it, regular material on iOS 18–25, opaque contrast on Reduce Transparency.
Short local tool transitions respect Reduce Motion; never animate every frame
of preview, gesture or progress updates. No app-wide animated blur shaders.

Photo subject detection, background loading and PNG export show a nonmodal
operation bar, with safe controls scoped by operation and mask-intent checks.
A completed PNG is opened deliberately by the user. Source-only video
analysis (motion/highlights/quiet gaps/game text/beat markers/local speech)
uses an independent cancellable scan lane; selection and ordinary edits can
continue while the analyzer reads its snapshot. Review results explicitly
before applying; revalidate exact clip/asset, source fingerprint and canvas
where required. Progress counts actually visited bins or audio timeline
seconds, with unknown-total stages indeterminate; never invent wall-time ETA.
Full-video export still owns the render lock and may release the preview on
memory-constrained devices. In-app background tasks are not a guarantee of
execution after iOS suspends the app.

### Next appearance and usability milestones

- Settings screen: retain the existing default theme; add a user-selectable
  **Cute / Angel** theme, with original small 8-bit wings inspired by the
  existing brand (draw a distinct vector/pixel mark, not a copied asset).
  Store preferences locally, use semantic color tokens across start, projects,
  editor and Photo Studio, preview before applying, preserve contrast, avoid
  recoloring media/export pixels. Keep controls consistent across themes.
- Prioritize compact phone layouts and landscape, intentional full-preview
  expansion, responsive navigation and accessibility at large text sizes.
  Add native UI geometry/touch, long-session memory and task-cancellation
  checks on a physical iPhone; simulator screenshots alone are not touch proof.
- Compare the daily workflow with
  [YouTube Create's current App Store listing](https://apps.apple.com/us/app/youtube-create-video-editor/id6476327393)
  and [official audio/beat guide](https://support.google.com/youtube/answer/13521394?co=GENIE.Platform%3DiOS):
  editable AI draft, clip timing, transitions, captions, background cutout,
  voiceover, noise reduction, templates, 4K/60 where hardware qualifies,
  text/sticker overlays and beat matching. Improve the useful local workflows
  rather than clone its interface, assets, music library or online AI.
- Direct [US](https://apps.apple.com/us/app/youtube-create-video-editor/id6476327393?platform=iphone&see-all=reviews),
  [UK](https://apps.apple.com/gb/app/youtube-create-video-editor/id6476327393?platform=iphone&see-all=reviews)
  and [Canada](https://apps.apple.com/ca/app/youtube-create/id6476327393?platform=iphone&see-all=reviews)
  App Store review samples report crashes or stuck export, lost audio,
  import black screens/game capture issues, unwanted speed changes and
  requests for keyframes. These are individual reports, not a prevalence
  estimate. Turn them into acceptance fixtures: cancel/retry and no partial
  publication; duration/frame/audio evidence; screen recording import;
  check silent tracks, exact speed and saved timelines; keyframe controls.
- Preserve the prior SwiftUI/AVFoundation/Core Image stack, optional native
  Metal/Accelerate/Vision/Core ML/whisper.cpp roadmap, versioned JSON, CI and
  XcodeGen. No mandatory server, Python, Electron or web wrapper. StoreKit 2
  and AdMob remain separate future business options, not added SDKs.
  Next major editing engine stages stay variable Velocity, Beat Sync, timed
  effects, word-level captions, 3D/parallax and the editable AI director.


### Settings, portable glass and project navigation (0.3.7 candidate)

- A visible Home button returns from the project library without opening an
  unrelated draft. Start imports create a fresh document only on the first
  successful edit; cancellation does not publish an empty project.
- A visible per-draft delete action requires explicit confirmation. Remove
  only the selected validated project document and its title; preserve
  shared source media, other drafts, and existing exports. Native test
  compares source/document bytes, removes unreadable documents, and rejects links.
- Settings persist Classic or Cute Angel appearance locally. An original
  integer-grid wing sprite replaces the icon-like illustration on the home
  screen. Immutable environment palette is UI-only, including timeline,
  projects, photo and auxiliary controls. Existing project and media encoding
  are unchanged. Test real simulator screenshots and preference relaunch.
- Own iOS 18+ glass: one native material for backdrop blur plus custom
  optical tint, directional sheen, asymmetric rim and a small depth shadow.
  Same code path on iOS 18 and later, opaque accessibility fallback, no
  render-loop shader or content resampling. Does not claim physically
  accurate refraction; physical iPhone frame timing remains to be measured.

- Replace the blocking Editor Notice alert with a compact nonmodal workspace
  banner: animated arrival, accessible full details, intentional dismissal and
  no fabricated ETA. Keep destructive decisions and export choices explicit.
  The banner participates in layout instead of covering edit controls.

### P0 — Landscape-first personal editing workspace (design direction, Dec 28)

Landscape on iPhone is a first-class editing mode, not a rotated portrait
layout. It has priority over decorative additions and new isolated tools.
The goal is the control and flexibility of an iPad/PC editor within a free,
native iPhone application, with the speed and comfort of direct touch.

1. Responsive docked preview, timeline and inspector; independently scrolling
   content, thumb-reachable transport and a compact workspace/pause menu
   (Home, Projects, Settings, layout controls, resume without losing the edit).
   The user can resize the split, rearrange or collapse panels, temporarily
   maximize preview or timeline, and reset the layout. Store the arrangement
   locally; on rotation or narrow widths clamp panels and preserve the edit.
2. Detachable in-app inspector windows, movable with a dedicated drag handle,
   snap-to-edge and restore-to-dock; bound position and size to safe areas
   and ensure that playback and timeline gestures remain available. This is
   an app-owned workspace, not a claim of unsupported iPhone OS multitasking.
   Use one playback/session graph, not duplicated AVPlayers or rendered video.
3. Passive analysis, indexing, media loading and suitable exports should use
   bounded cancellable background work from immutable snapshots; commit only
   verified results through a serialized edit transaction. Keep a compact
   task list with real progress, result review and useful notification.
   Continue editing while read-only work runs; measure memory/CPU/latency
   and handle app suspension explicitly. Keep exclusive native render lock
   where concurrent decoder pressure would corrupt or exhaust the device.
4. Acceptance: 896×414 pt iPhone logical landscape with safe area, 414×896
   portrait, 320×568 narrow, simulator and my own touch testing;
   no hidden controls, overlapping windows or inaccessible 44pt drag targets;
   repeated resize/dock/restore, rotation during drag, app relaunch persistence,
   accessibility/reduced-motion/reduced-transparency and correct output.
   Profile frame pacing and CPU/RAM on physical phone before claiming gains.

### P1 — Visible media intelligence and targeted Retouch

- Cutout: visualize the real Vision-generated segmentation result, progressive
  mask reveal with edge highlight/sweep and source-to-result comparison.
  Animation must represent the available result; during unknown-total
  inference show an honest indeterminate stage, not a fake pixel scan or ETA.
  Local, cancellable, respect Reduce Motion; preserve precise manual brush
  edits/Undo, avoid gratuitous canvas animation during editing.
- Retouch: source-anchored spot healing/blemish correction on photos, adjustable
  radius/falloff, before/after, grouped undo and shared preview/export.
  Begin with a local bounded neighborhood or sampled clean patch; retain skin
  texture and unrelated pixels, reject ambiguous/large replacements rather
  than blur the face. Native decoded PNG quality/geometry tests, memory bound,
  no invasive model or remote service required.

#### First docked layout increment (hands-on screenshot feedback)

My iPhone screenshots showed the same vertical scroll moving both the
landscape video and its transport while clipping the tool shelf; the tall
brand/export header also occupied scarce vertical space. The candidate
introduces a compact 44pt command bar (minimal Angel wordmark, Add, canvas,
undo/redo, focus and workspace menu with Export), adjustable/swap-able docked
preview and inspector, independent scrolling, and one-tap Timeline/Tools
tabs with a vertically wrapping action grid. Layout fraction, side and tab
are local preferences, with clamp/reset and maximize preview. The exact
geometry is covered by pure Swift tests; real native landscape screenshots
are required for both modes. Detachable floating inspectors and more flexible
layouts remain subsequent work; physical finger gestures and latency are
not yet measured.

#### Floating inspector increment (in review)

The selected clip's Tools shelf can detach into one movable, resizable
in-app window. The dock continues to show the timeline, and the same
editor session and AVPlayer remain authoritative. The dedicated top drag
handle snaps to the bounded workspace edges, with corner placement and
size commands as accessible alternatives; a dedicated bottom handle
resizes without crossing the safe area. Dock, maximize and reset are
explicit controls. When the landscape room is temporarily too small for
the floating window, the tools fall back to the dock without overwriting
the stored placement. Portrait and accessibility layout are untouched.
The pure geometry tests cover extreme/corrupted input, clamping, snapping,
anchored resizing and persistence. Native screenshots/relaunch are
required; they are not proof of physical gestures or performance.

Landscape task results use a single-height status lane. Active measured scan
progress and cancellation remain visible, while completed review actions and
notices are grouped in one reachable menu rather than stacking multiple
full-width rows above the workspace. Portrait retains its expanded task strip.

#### Video/photo timeline Smart Crop as background analysis (next candidate)

Smart Crop now captures one immutable source snapshot at the tap, processes
the original locally through the existing cancellable single analysis lane,
and reports actual visited image/video sample bins. The user can keep editing
other clips while the scan runs. Findings appear in the existing task updates
area; an explicit Review opens the real source region editor prefilled with
the proposed bounds. The user can adjust or cancel without mutating the
project. Apply rechecks the exact source clip, file fingerprint, project epoch
and canvas; it cannot redirect to a subsequently selected clip. Only the
confirmed edit takes the short mutation lock, and Undo restores the previous
framing. Synthetic native qualification checks source A while B is selected,
pending review, apply, exact Undo, preserved original and stale canvas reject.

### Landscape-first workspace — Quick Pocket and native inline controls (candidate)

Physical iPhone feedback: preserve the resizable split and compact preview/transport.
Replace the oversized secondary Tools button with a persistent, contextual
Quick Pocket. Pin, remove, reorder and reset stable tool IDs; show direct
actions only when valid for the current media, but keep the full tool catalog.
Photo duration and gain-only audio adjustment stay in the workspace; advanced
editing still uses the dedicated inspector. Gain changes preserve existing
source-anchored fades. The same resizable native layout is available on wide
iPad landscape; actual iPad hardware validation remains future work. iPhone and
iPad are the target platforms, not desktop builds. Future experiments: more
user-arranged widgets and controls, direct drag ordering, configurable per-task
presets. Do not equate this first bounded pocket with a general window manager.

Keep actual native image previews, timeline, transport and tool targets usable
at the smallest supported landscape sizes. Validate stored ordering, cancellation,
undo, and selection changes. Capture genuine simulator evidence including
preview, timeline, a quick control, persisted relaunch, and inline photo duration.
Physical iPhone testing is distinct from Simulator qualification.

File and Photos preparation follows the same cancellable decoder lane as
source scans: bounded batch, measured item count, explicit addition to the current
timeline as one undoable edit, and discard uncommitted copies on cancellation.

**Physical-device testing (2026-12-28).** I tested the editor on my iPhone: it ran smoothly and responsively without noticeable lag. The resizable landscape workspace and compact preview/transport worked particularly well. This was hands-on testing, not an instrumented benchmark of frame rate, memory or temperature.

### Timed picture effect foundation (candidate)

The first effect is Cinematic Glow (highlight-selective Core Image Gaussian bloom), with adjustable
strength and a steady or smooth attack/release envelope. The canonical
source clock, not a second per-frame clock, drives the envelope through cuts
and velocity. Schema v9 is emitted only for an effect-bearing project;
earlier projects remain compatible. The native custom compositor applies
the effect after privacy redaction and crop, before placement; letterboxing
and other layers stay untouched. The initial effect is not combinable with
chroma-key transparency: explicitly remove it before using green screen.
The Frame tools and configurable Quick Pocket reach the same compact panel.
No new GPU context or texture cache. Android/desktop/server runtimes are
not added. Native qualification requires actual decoded start/half/peak MP4
frames, pre-encode preview agreement and unchanged source bytes, and saves
the real comparison PNGs. More timed styles, keyframes and motion-dependent
sampling are subsequent work; physical-device performance is not measured.

RGB Split extends the same timed-effect descriptor and v9 project without a
second timeline. Three Core Image channel planes sample the cropped source:
red and blue displace in opposite directions while green stays centered.
The displacement scales with the source short edge, capped at 24 pixels;
sampling clamps at crop boundaries. Native proof checks actual red/blue
fringes, stationary white center, black bars, and preview/encoded MP4
agreement. The shared panel can switch styles without losing the source
clock. This is chromatic separation, not a reconstruction of motion blur.

Camera Shake uses a deterministic, bounded dual-axis source-time pose on the
same effect descriptor. Two independent low-frequency blends per axis are
sampled from the canonical clock; the effect has no random state or frame
history. A constant zoom for steady strength covers the maximum translation,
with smooth zoom/amplitude for the breathe envelope. The native graph applies
one affine transform to the cropped/redacted picture and clips output to
the same bounds, without losing the letterbox or revealing outside-crop
pixels. Native proof measures the moving square's centroid at two known
source positions, preview/export agreement and edge coverage. Beat-locked
timeline accents and true motion-vector blur remain separate future work.

Camera Motion Blur is an opt-in, camera-only shutter effect. Three bounded
affine taps cover a half-frame exposure on the output clock, evaluated
through the canonical source map and blended in linear SDR with normalized
1/4, 1/2, 1/4 weights. Every tap samples the same already cropped and
redacted source frame; it cannot cross a clip cut or infer movement of
subjects. The center-strength-zero path bypasses all extra work. No new
renderer, intermediate frame cache, or optical-flow model. Other picture
layers and caption overlays are not smeared. Camera motion introduces up
to 1.066× zoom (about 6.2% less visible source span); edge coverage is
qualified, not unchanged framing. True per-object motion remains separate.

Custom source curves extend the same descriptor with five bounded strength
controls at 0/25/50/75/100% of the original effect interval. Smoothstep
interpolation is monotone within each segment and cannot overshoot. The
inspector plots the exact evaluator used in preview/export. Reopening an
effect after a split preserves its original source anchor unless the user
explicitly reanchors to the selected clip. Older steady/breathe descriptors
decode without curve data; malformed custom values fail closed. Native proof
decodes two unequal glow peaks separated by a dark trough, compares the
actual preview, and checks original media and letterbox. Arbitrary-position
keyframes and beat-locked output-time curves remain later work.

Film Grain reuses the timed picture graph and custom strength curve. One
immutable bounded 256×256 RGBA texture (256 KiB) uses deterministic
monochrome values around linear gray. Source-time phase translation at
24 Hz is stable across preview/export and cuts; lazy affine tiling and
linear-SDR soft-light blending preserve black/white endpoints, with zero
strength bypassing the graph. The effect never samples outside the selected
redacted crop and does not create per-frame noise buffers or a new context.
Native qualification measures actual decoded texture variation in a flat
gray patch, different temporal phases, native preview agreement, unchanged
black bars, white center and original bytes. Physical GPU cost is not
measured yet; this is procedural film-like texture, not a physical film model.

Ordered Effect Stack: up to three distinct effects, each with its own
source anchor, strength and curve. Camera Shake and Camera Motion Blur are
mutually exclusive because the latter already includes motion. The compact
draft inspector adds/removes/reorders/selects effects; Apply commits one
undoable project edit. A one-effect project still emits v9, multiple
effects emit v10, and removal returns to the earlier schema number.
A lower schema number alone does not guarantee old-reader compatibility.
Unknown/dual/noncanonical representation, duplicate style, excessive
stack length and unsupported sources fail closed. Native composition
applies the ordered lazy graph to the already cropped/redacted picture
before placement, with no extra media frame cache. Qualification proves
actual RGB separation and glow simultaneously in a decoded export against
a single-effect control and real native preview. Physical GPU cost of
combinations remains to be qualified.


Cross-version portable-manifest qualification: the exact Build 134 source
tree accepted plain v1 and legacy RGB v9 manifests, restored independent asset
IDs, and refused Shake v9, Film Grain v9, custom-curve v9 and stacked v10.
The effect-stack candidate accepted all six, retained effect descriptors
through independent asset remapping, and all input manifest bytes remained
unchanged. This is a core decoder test, not a physical downgrade/install
test. Back up important drafts before applying newer effects.


### Compact landscape window controls (next qualification)
- The landscape preview has no full-width command header. Project, import, history and workspace controls share a trailing vertical rail inside the safe area whenever it fits, with a compact row on narrow or short inspectors; canvas and preview focus remain in the workspace menu.
- Quick Pocket includes an inline drag-to-reorder grid of pinned tools, including temporarily unavailable ones. Drops update only the saved tool preference, not the project.
- Floating tools support minimize, maximize, restore, close and a magnetic dock toggle. Move near the neighboring inspector boundary to dock with a highlighted outline; the explicit Dock tools action remains available. Docked timeline and tools share the inspector side-by-side on wider screens, vertically on tall enough compact screens, with an ordinary tab fallback in very short windows. Restored floating geometry is preserved independently.
- Scope: one detachable tool panel, not arbitrary multi-window creation. Native gesture, rotation, compact-height and touch qualification on iPhone still required.

### Free-position picture effect keyframes (next qualification)
- The existing fixed five-point curve remains unchanged. Keys mode supports
  2–16 strictly ordered source-relative points at 0.1% precision, with fixed
  endpoints and independent 0–100% levels relative to overall strength.
- Drag graph handles, select adjacent keys, use accessible precision sliders
  or tap blank graph space to choose the insertion position. Add/remove is
  draft-only; Apply commits one existing stack edit. Smoothstep follows the
  same canonical source clock across cuts and velocity, binary-searches the
  small curve without per-frame allocation, and cannot overshoot. Narrow
  peaks remain visible in the graph because each segment is sampled.
- Converting steady, breathe or the five-point curve preserves its exact shape. New envelope
  identifier is intentionally rejected by older readers, even with the same
  v9/v10 project schema; use a pre-edit backup for old-version rollback.
- Native qualification checks an actual nonuniform glow curve at 20/30/80%
  across a split, reopening, preview/export agreement and untouched input.
  This is source keyframing, not beat-locked output-time automation or
  physical-device gesture qualification.

### Fast Markup and crop ergonomics (2026-12-29)

- Ordered picker for up to 10 photos; one bounded upright preview, independent
  vector strokes and Undo/Redo per image; Next/Back keeps session edits. New
  PNG copies only, at most 4096px, no original replacement. Photo Studio can
  hand off its current fully rendered recipe to Markup. Native single-touch
  surface supports pen, line, arrow, rectangle and ellipse; a deliberate
  endpoint hold can straighten a clearly recognized line or closed shape.
  Ambiguous strokes remain ink. Session-only edits, explicit Save All.
- Crop shelf spends width-limited portrait slack on controls without making
  the source picture smaller; explicit 44pt hit regions and native adjustment
  sliders with decorative ruler ticks. Remove orphan landscape divider.
  Native proof uses synthetic media; actual finger targets and dwell must be
  verified on a real device.

### Feedback closure checklist (2026-12-30)

- Adjustment controls: restore input ownership (no parent decoration gesture), preserve final drag displacement and slow horizontal intent. Require mounted gesture evidence in both themes and ruler modes, rather than a callback-only check.
- Photo/Framing crop: independently track up to four corners; one-finger interior move, source-grid bounds, one commit at final lift. Distinguish deterministic four-contact geometry tests from Simulator gesture tests.
- Rhythm: explain analysis before scanning, show the result in the originating panel, pick a picture and an actual eligible cut marker. No invented beat grid or automatic changes. Existing Director soundtrack work is separate.
- GAP: select a clip, tap a gap or use Clips and gaps, then move exactly into the indicated interval without moving neighbors. One Undo.
- Local sound library and player: implementation is in the creator-tools workstream (PR #75), not part of the current published build. The integration candidate also supports importing up to 50 selected local files in order, sequential verified copies, visible progress, and explicit counts for imported, duplicate, failed, and unprocessed items; cancellation retains committed copies. Native batch admission and cancellation receipts are required before publication. Native qualification and actual sequence-aware “Add to timeline” admission, persistent playlists and background playback remain to be verified/implemented. Do not duplicate its storage/player or merge an unsuccessful native run.
- Next open usability work: preserve analysis if the user explicitly minimizes Privacy/Subject panels (not the same as iOS background execution); direct trimming for constant-speed clips, including exact source timing; individually dockable quick-tool widgets rather than a single floating inspector; more than two source regions in MultiZone with preview/export agreement. Keep these separate from current, qualified functionality.


### Creative transitions

- Adjacent picture cuts support bounded black, white, blur and zoom transitions without retiming or overlap. Audio and captions retain the authored clock. Creative modes use the existing grade compositor on supported canvases up to 4K.
- Version 12 distinguishes creative styles from subject-matte version 11, including sequence duplication and shared-asset documents. Older black-only projects retain their original encoding.
- Native decoded picture, preview and PCM qualification `CREATIVE_TRANSITIONS_V1` is required before release. These are stylized cuts, not overlapping crossfades.

### MultiZone source windows

- Candidate expands the same synchronized source to up to four regions: one primary view and up to three equally spaced upper windows. Preview and export share the pixel-grid placement, keep the same clock, preserve the original source and do not duplicate audio. Native MP4 and PNG qualification is required before release. Legacy one/two-window projects retain their encoding and geometry.
