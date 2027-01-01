# Angel Touch — NLE Hunter, 30 December 2026

## Evidence and boundaries

This research and implementation are anchored to [`40db26380bf7a1a05e6d9957906042fef13eba16`](https://github.com/triple6xseven/angel-touch/commit/40db26380bf7a1a05e6d9957906042fef13eba16). [Build 259](https://github.com/triple6xseven/angel-touch/releases/tag/angel-build-259) was published at that commit; [CI run 52768361884](https://github.com/triple6xseven/angel-touch/actions/runs/52768361884) has successful Linux, iOS and publication jobs. GitHub lists an unsigned IPA asset; this is not physical-device qualification of build 259. Build 246 in the roadmap remains a pinned historical reference, not the latest release.

Angel Touch already has a non-destructive source graph, half-open 600 Hz time maps, variable-rate spans, undo/redo, native preview/export, multicell layout, caption projection and portable editable archives. The goal is a better real editing workflow, not a feature-count comparison. No external editor source, dependency or media was copied. The upstream references below inform original behavior; retain MIT licensing and avoid importing GPL components.

Do not duplicate active reviews: [#54](https://github.com/triple6xseven/angel-touch/pull/54) / [#56](https://github.com/triple6xseven/angel-touch/pull/56) Director and Dynamic Captions, [#57](https://github.com/triple6xseven/angel-touch/pull/57) native creative transition/audio timing, [#61](https://github.com/triple6xseven/angel-touch/pull/61) markers/ranges/snapping, [#62](https://github.com/triple6xseven/angel-touch/pull/62) shortcuts and match frame, [#64](https://github.com/triple6xseven/angel-touch/pull/64) queued exports, [#65](https://github.com/triple6xseven/angel-touch/pull/65) media I/O, [#67](https://github.com/triple6xseven/angel-touch/pull/67) source waveform/fades, [#69](https://github.com/triple6xseven/angel-touch/pull/69) multiselection, [#72](https://github.com/triple6xseven/angel-touch/pull/72) edit review (already detects visual gaps), [#89](https://github.com/triple6xseven/angel-touch/pull/89) sequences and timeline tools. These are review stacks/independent checkpoints, not all features of this exact released build. Keep their owners' file boundaries.

## First implementation slices — portable candidate, native mount pending

| Feature | Evidence and contract | Acceptance / handoff |
| --- | --- | --- |
| Source Slip | [Kdenlive editing tools](https://docs.kdenlive.org/en/cutting_and_assembling/editing.html), [Blender VSE Slip](https://docs.blender.org/manual/en/latest/editors/video_sequencer/sequencer/toolbar/slip.html). Replace selected source range while both cut positions and the rate plan stay fixed. Existing Trim deliberately cannot extend a velocity window; Slip is a different edit, not a loosened Trim. | `SourceSlipEdit` is a reviewed value transaction; no schema change and no media writes. Existing source-anchored motion/envelope limits constrain available handles; privacy mask/clean plate reject until explicitly reviewed. Preserve assets, transitions, other lanes and captions. Host owner can present source in/out preview, snap based on verified source/timeline data and commit once via `ProjectHistory`; recheck live asset identity before asynchronous apply. Tests cover old failure, all 600 timeline samples, boundary/undo/reopen/no-op/stale and content protection. |
| Find in Edit | [Kdenlive speech editor](https://docs.kdenlive.org/en/effects_and_filters/speech_to_text.html), [auto-editor subtitle predicates](https://auto-editor.com/ref/edit). Search the assembled edit using canonical `CaptionTimeline.projected`, not a second ASR pass. | `TimelineTranscriptSearch` bounded, immutable, paginated cue search; Unicode matching, repeated source/split/Velocity, stale page guards and cancellation. A hit is an editorial group interval, not exact word speech time. Trimmed groups can retain text from the original cue. Rebuild off the main actor on timeline/transcript revision and cancel superseded work. Admission caps source assets/clips/cues/text before projection; the retained payload cap is not an RSS claim. UI owner binds results to existing seek and does not render a fake word clock. Before #56 integration, keep this labeled legacy cue-text search or project the actually admitted DynamicCaptionTimeline groups (which can drop non-intersecting groups independently of the fallback cue text); do not claim dynamic visible-text parity. |

## Prioritized next opportunities (not implemented here)

1. **Fast still-thumbnail identity (portable key model and native adapter candidate):** `App/TimelineThumbnail.swift` keys by source tick, but ImageIO always decodes the same primary still. Canonicalize admitted image ticks only, never video ticks or purpose/file-identity keys. A capacity-32 reference LRU on 40 positions over two passes has 80 old misses vs 1 canonical image miss; this is a key-model counterexample, not device decode time. [GESAsset](https://gstreamer.freedesktop.org/documentation/gst-editing-services/gesasset.html) distinguishes derived/cache identity from timeline instances; [FFmpeg demux/seek](https://ffmpeg.org/doxygen/trunk/group__lavf__decoding.html) separates container discovery from exact decoded frame proof. The Hunter branch now wires `ThumbnailSourceClock` into the native thumbnail key and stale identity recheck; only an admitted image tick maps to zero. A portable key test checks the LRU counterexample and video/invalid ticks. Native DebugWorkspaceSmoke adds forty source positions requiring the same decoded CGImage instance, separate cover purpose and exclusive endpoint rejection; actual Simulator receipt is still required. Coordinate thumbnail/fixture integration with the host owner and measure real device decode count/time separately.
2. **Editable picture cut-list interchange:** [OpenTimelineIO](https://opentimelineio.readthedocs.io/en/latest/tutorials/otio-timeline-structure.html) ([Apache-2.0 upstream](https://github.com/AcademySoftwareFoundation/OpenTimelineIO/blob/44236713c1db295a6ffc66189ae98dbdfd0cb9c4/LICENSE.txt)) provides explicit source ranges/gaps. Implement original Swift writer, initially picture-only, strict conform and non-leaking relative references. Reject unsupported time warps/effects/masked content instead of silent flattening. Test with upstream OTIO offline; do not claim Resolve/Blender import parity until real import. 600 ticks are an edit clock, not source frame rate. A `.video` asset does not prove embedded audio presence or range.
3. **Coarse two-source audio sync suggestion:** [Kdenlive Align to Reference](https://docs.kdenlive.org/en/cutting_and_assembling/right_click_menu.html#align-to-reference). Existing `AudioEvidence` 20 ms RMS bins can suggest a bounded lag with measured coverage, multiple independent informative windows and ambiguity/clock-drift rejection. Independent synthetic same-envelope signals can have exactly zero RMS difference despite near-zero PCM correlation; never call a match verified audio identity or automatically move a clip. A reviewed candidate needs user audition/raw-PCM confirmation. Do not duplicate #67 waveform: source min/max and actual observed silence/gaps are not RMS or post-mix levels ([Audacity](https://manual.audacityteam.org/man/audacity_waveform.html)).
4. **Scene evidence reliability:** [PySceneDetect adaptive detector](https://www.scenedetect.com/docs/latest/api/detectors.html) distinguishes neighboring evidence from scene changes; `#54` `VideoEvidence.swift` currently treats missing neighboring activity as zero for an isolated jump. Counterexample: two frames A/B or A/A/B/failed decode can become a cut even when the neighbor is unobserved, whereas A/A/B/B is supported and A/A/B/A should abstain. Give the #54 owner this fixture before altering its admitted plan. [whisper.cpp](https://github.com/ggml-org/whisper.cpp/blob/c331e9ca30b539cb5104150cabd654b6d6cd011c/README.md#word-level-timestamp-experimental) identifies word clocks as experimental; don't fabricate timing or bundle another mandatory model. No second decoder or motion scan.

## Qualification

Initial Hunter implementation [`7302db5`](https://github.com/triple6xseven/angel-touch/commit/7302db5cec22e06c05b9a7d80b709209987c8e94) passed [366/366 Swift 6.2.4 Linux tests](https://github.com/triple6xseven/angel-touch/actions/runs/52792317373), including six new Slip/search tests. Follow-up [`52e24b5`](https://github.com/triple6xseven/angel-touch/commit/52e24b558588919c4dd0fcdec2808b64141ca33e) passed [369/369](https://github.com/triple6xseven/angel-touch/actions/runs/52792791906), including nine new Slip/search tests covering admission budgets, cancellation, and source anchor/stale cases. Independent reviews found no graph defect in Slip, and identified the need to bound transcript preprocessing separately from retained matches; the follow-up adds that admission and coverage. Portable tests on the isolated Hunter branch do not start a Mac job; common CI and mounted integration are separate. Do not publish a release or claim NLE parity until native preview/edit/export, accessible interaction, project reopening, cancellation, true picture/audio checks and physical iPhone resource usage are independently qualified. Keep the existing Smart Reframe terminal-marker witness red until proven, not merely a correct frame count. Add actual implementation status and exact CI receipts rather than relabeling these candidates shipped.

## Audio sync — review-only candidate

`AudioSyncScan` admits sparse, fully observed 20ms first-track RMS bins from
the existing `AudioEvidence.beatSamples` path. It preserves asset ID, source
start and selected extent, refuses duplicates/off-grid values, distinguishes
unknown from zero and excludes the final partial bin from matching. This is
not another decoder, waveform cache, or ASR pass.

`AudioSyncSuggestion` searches ±250 bins (±5s), requiring three disjoint
100-bin windows selected in advance within the common interior. Minimum
scans are 16s; shorter, flat, weak, periodic, boundary, incomplete or
inconsistent evidence abstains. Every competing shift requires ≥80%
observed pairs (a sparse alias at 75% could otherwise be omitted and make
a false unique match). Best correlation ≥.85, separation ≥.10 including
adjacent bins, and at least three informative quarters per window reject
single-click dominance. All three winning lags must be exactly equal.
Cancellation is checked per lag, preprocessing is capped at 15,000 bins
per scan, and the scoring loop inspects at most 150,300 pair slots plus
300 winning-quarter slots; this is a computation bound, not a phone
benchmark or total decode cost.

For reference[i] matching candidate[i+L], the selected candidate range
start belongs `-12*L` timeline ticks relative to the reference range
start. It is an audition suggestion, never a trim, a verified PCM match,
or a confidence probability. Even unrelated orthogonal PCM can share an
identical RMS envelope. Independent auditions/raw-PCM validation remain
required. Do not mount an auto-apply button.

Host handoff: reuse the single scan lane and existing first-track PCM
reader, pin distinct clip/asset snapshots, actual range-specific file
identities, workspace epoch, project and active sequence. Recheck both
snapshots/keys after scan and before presenting the audition. Only admit
normal forward, unretimed audio/video clips; show first track explicitly,
refuse requested mixes/other tracks/absence. For 1× forward only,
desired candidate clip start =
reference clip timelineStart + (referenceScanStart-referenceClip.sourceStart)
- (candidateScanStart-candidateClip.sourceStart) - 12L.
Check arithmetic, nonnegative placement and existing graph constraints;
a move relative to current candidate placement is not the same quantity.
No graph mutation, UI mount, native decoder or physical-device performance
claim in this portable candidate.

## OpenTimelineIO — offline picture cut-list candidate

`PictureCutListOTIO` writes an original, deterministic Timeline.1 / Stack.1 /
Track.1 / Clip.2 / Gap.1 JSON graph with one Video track. This follows the
[OTIO serialized schema at 0.18.1](https://opentimelineio.readthedocs.io/en/v0.18.1/tutorials/otio-serialized-schema-only-fields.html).
No OTIO dependency is linked into Angel Touch. The writer takes the selected
sequence's immutable, validated Project, with explicit picture-only scope.

* Precise half-open 600 Hz source and timeline intervals, leading and interior
  gaps, no invented trailing gap. Optional strict integer editorial rates
  24/25/30/50/60 only when **every** used source and timeline boundary aligns;
  never round, infer physical source FPS or claim arbitrary NTSC conform.
  Source/timeline endpoints are capped below Double's exact integer range
  even for a subsequent 600 Hz rescale.
* Only ordinary forward video on track zero; refuse other lanes, stills
  (virtual source extent is not an interoperable file range), audio clips,
  explicit captions, transitions, crop, grade, effects, reverse, speed,
  velocity, gain, masks and matte data. Compare with a clean Clip value to
  fail closed when a new non-default stored field participates in equality.
  An embedded audio track is unknown and intentionally **not** exported;
  importing/relinking in another editor may require disabling its audio.
  Canvas layout and rendering are not modeled.
* Offline MissingReference.1 only: no URL, filename, project/clip/asset UUID,
  user title, source extent, caption text or unused catalog rows. Stable
  aliases by first use distinguish same-basename assets and repeat references.
  Local alias→asset ID map is not Codable and is separate from shared Data.
  Cut times, order and repeated-source relationships still disclose editing
  information; this is not anonymity.
* 512 assets, 2,048 cuts, 32,768 cues and 16 MiB input text admission before
  validation, at most 4,096 Track children, maximum 8 MiB JSON, cancellation before
  and after encoding. These are bounds, not measured iPhone RSS.
* No file side effects. The native host must pin project ID, workspace epoch,
  active sequence, exact selected Project, operation token and local alias map
  before off-main export; recheck all after work and before publishing a
  completed temporary share lease. Never publish stale work, never share the
  map with the .otio file, label picture timing/explicit relink/no audio or
  media. Opening another editor is a separate user action.
* Portable tests emit synthetic exact Swift-generated JSON as base64 witness.
  `Qualification/NLEHunter/verify-otio-witness.py` reads that test log using
  pinned upstream OpenTimelineIO 0.18.1, checks actual decoded types, source
  ranges, parent placement, two gaps, repeated aliases, total 312 ticks and
  roundtrip. No application import, relink, export UI or physical iPhone test
  is implied.

## Audio Sync native bridge and placement review

The native adapter `AudioSyncNativeScan` uses existing first-track PCM
`AudioEvidence.beatSamples` sequentially, with exact source-range roundtrip
to the existing 600 kHz reader clock. Both staged-original stat keys are
captured before the first await and checked between reads, after correlation,
and before consumption; nil keys are refused, not compared as nil==nil.
Metadata is ordinary replacement detection, not a byte digest. There are no
new persisted buffers, cache writes or UI state, and the host must admit the
pair through the existing single scan lane.

`AudioSyncReview` binds two distinct, normal-forward clips and explicit
16–300s source subranges to the complete Project snapshot plus project ID,
sequence, workspace epoch, caller-issued edit revision and request token.
It computes a read-only proposed timeline start using both canonical
ClipTimeMap boundaries and the measured relative offset, never changing
source trims. A trial graph is validated for lane overlap or transition
loss; negative/overflow/stale/mismatched placements refuse, exact touching
and no-op are permitted. No automatic apply or new undo entry is created.
The host must issue fresh revision/request identity on edit/undo/reopen,
use the Result-specific native placement method (which checks both file
identities and its own review), never cache/re-associate a bare proposal,
and use its existing user-confirmed edit pipeline if a move is desired.

The isolated `audio-sync-fixture.yml` is an opt-in hosted XCTest, NOT a new
automatic Mac workflow. On an assigned idle native runner, generate the
spec and run the AudioSyncFixture scheme in a disposable iOS Simulator:
`xcodegen generate --spec audio-sync-fixture.yml` then
`xcodebuild -project AudioSyncFixture.xcodeproj -scheme AudioSyncFixture
-destination 'platform=iOS Simulator,id=<assigned-UDID>' -parallel-testing-enabled NO
-resultBundlePath <fresh-path>.xcresult test`. It builds the production
sources and uses a separate minimal host; no production workspace opens.
The fixture creates original diagnostic mono PCM16 WAVs (32s, 48kHz),
asserts authored SHA-256, imports both into the fixture's own container,
checks measured RMS and the selected +17 bin lag (different trimmed
origins), exact proposed start 756, source hashes and pre-cancel.
Synchronous phase callbacks replace each owned source atomically at the
other scan's boundary; both stale pairs must refuse, even with identical
bytes and path. Clean up only the fixture imports. Native typecheck, actual
XCTest and physical-device timing are still required; isolated Linux
parse only does not constitute a native receipt. Do not run a new native
job until the shared Mac queue permits it.

### Snapshot-bound picture cut-list review

`PictureCutListReview` now prepares the existing strict OTIO exporter on an
immutable, bounded Project plus the host's project key, sequence identity,
workspace epoch, edit revision and request identity. Only counts, duration,
rate and byte count are exposed for review. The share-data and local-relink
methods separately require the *current* graph and context. Identical offline
JSON does not establish source identity: a same-timing replacement asset or
an unused catalog change can produce identical bytes and must still invalidate
the previous review. Similarly, reopening, switching sequences, undoing to
identical values or superseding a request needs a new context token.

Host contract: prepare off the main actor, compare against live context on
return, stage **only** the returned Data in the existing private output lease,
and recheck the review immediately before passing that lease to ShareLink.
Discard stale or cancelled staging via the existing host cleanup. Do not
stage or share the local alias map, and do not cache/share a previous naked
Data value after another edit. This does not inspect source file bytes,
create a share sheet, manage temporary files, or prove another NLE's import.
The mounted host integration remains a separate qualification.

### Explicit frame-rate origin and Blender 5.3

A real Blender 5.3.0 Linux import (build 02f0899d78e3) of the original
25 fps witness demonstrated that missing references give three warnings
and no strips. Even after test-only prelinking, a null global start selected
24 fps and rounded the third source in-point from 22 to 21 frames; the strip
extended past the scene's final frame. A zero-valued RationalTime at the chosen
explicit frame conform fixes that importer behavior. The 600 Hz project-clock
mode retains a null global start rather than claiming 600 fps playback.

`Qualification/NLEHunter/verify-blender-otio.py` exercises the official
Blender 5.3.0 binary against exact Swift CI witness bytes, with a separate
OTIO test copy referencing two generated silent 25 fps MP4s and a
null-origin counterexample. Check 3 strips, 2 gaps, exact trim and placement,
repeated-source identity, scene frame range and no audio strips. The private
offline file remains unchanged and is expected to produce no imported
strips in this Blender version. This is not a production relink feature or
an import-ready file, nor evidence for other NLEs.

### Mixed-rate rendered-picture counterexample

The 25 fps linked-import proof is structural and same-rate only. The optional
`Qualification/NLEHunter/verify-blender-mixed-rate.py` additionally encodes
unique eight-bit picture IDs into two synthetic silent sources, 30 and 25 fps,
and decodes the original video via FFmpeg before rendering the imported VSE.
It uses exact CI OTIO bytes with a separate test-only 0.8 s third in-point
(20 scene frames, 24 original frames) and preserves the two timeline gaps.
Keep Blender's imported canvas/scale and make the imported scene active;
otherwise background capture is not a valid picture witness.

Observed on Blender 5.3.0 build 02f0899d78e3: mixed-rate strip geometry is
correct but rendered first pictures use 30 fps source indices 10 and 20
rather than the exact 12 and 24. A separate 25 fps FFmpeg-conformed test proxy
preserves the intended source pictures at those common boundaries, and all
13 rendered frames match its independently decoded codes including black
gaps. This is a downstream importer limitation in this fixture, not a reason
to falsify OTIO timestamps or silently transcode originals. No production
proxy/relink feature, VFR/audio equivalence, or other editor claim follows.

### Subject-matte source-slip compatibility

On the published Build 288 project model, a verified foreground matte
covers a bounded source interval. A 2400-tick source with a 600-tick clip
and matte coverage [300,1500) previously advertised starts 0...1800,
even though the graph refuses 299 and 901. The slip review now intersects
the matte's actual coverage (300...900) with the existing audio/motion
handles. It also refuses a changed matte catalog record (even an otherwise
valid replacement filename with the same ID and duration). A native host
must still freshly check the physical source and matte files. The regression
fixture exercises both endpoints, the old over-admission calculation and
actual validator, the audio intersection, JSON reopening, and a stale mask
record. This is portable graph qualification, not an installed Slip UI.

### Additional portable safeguards

- Audio Sync requires correlation >= 0.85 in at least three quarters of every winning window, not merely simultaneous variation. Three loud coincident clicks over otherwise shifted low-variance signals must abstain. This is not waveform identity or guaranteed alignment.
- Timeline transcript search counts up to 65,536 intersected source cues before canonical projection, including intervals that collapse at speed; trimmed-away cues do not consume the cap. This bounds admitted intersection work, not device latency.

### Exact selected region and conform review

The offline picture cut-list can now explicitly export a half-open timeline
selection. It projects each intersected cut through the existing unit-speed
ClipTimeMap, starts the exported timeline at zero, retains leading, interior
and trailing gaps inside the selection, and assigns private relink aliases
only to used sources. A gap-only/empty/out-of-project selection is refused;
the complete graph must still meet the strict picture-only/no-effects
contract. No source is transcoded, modified, or linked silently. The default
whole-timeline JSON remains unchanged, and the original selection origin
stays local. Frame conform never rounds: the local summary lists exactly
which supported editorial rates divide all emitted boundaries and both
selected endpoints; it does not claim source footage FPS or importer fidelity.
The host must pass the live selection in addition to the current project,
sequence, epoch, revision and request at share/relink time. It cannot consume
an earlier region when the graph and context otherwise match.

Synthetic Swift tests include a partial first and last cut, repeated source,
inside gap, selection ending at the next cut, leading/trailing gaps, gap-only
refusal, one-tick off-grid refusal and stale region. The optional upstream
OpenTimelineIO witness checks the exact 25fps selected-region JSON, including
parent/source times, all gaps and roundtrip. No native UI or live relink claim.
