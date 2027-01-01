# Smart Reframe & MultiZone Intelligence — standalone local proposal

Base main: `10f5a802f341d86010aa7cbb782b841a832245d4`. No shared editor,
renderer, workspace history, privacy, audio, project schema, or common CI
changes. This is a reviewable source-space plan, not an installed UI feature.
Pending Director #54, Dynamic Captions #56 and Media I/O #65 keep their own
branches and qualification. In particular #54's DirectorEvidence has scalar
channels and possible discontinuity brackets, not subject boxes; a face or
crop is never inferred from audio activity or gaming text.

## What is implemented

- `SmartReframeScan` reads only verified private app-owned originals using the
  existing whole-file EvidenceCache identity pattern, a serial cancellable native
  worker, 120 s maximum per request, 240 requests maximum, and thumbnail bounds
  512×512. Require one readable video track, cardinal/mirrored display
  transform, stable full square-pixel aperture. Prefer transformed image
  generation once, pass the upright image to Vision as .up, convert Vision
  lower-left boxes to source-normalized top-left. Reject repeat/out-of-bin PTS;
  store actual rational PTS and projected 600Hz tick, not request timestamps.
  The first bounded seek targets the selected source start, reducing the
  artificial uncovered prefix from midpoint-only sampling. The last of
  multiple bins seeks the inclusive final source tick with a bounded backward
  tolerance, while interior bins seek their midpoints. The actual result may
  precede the terminal request; it is not invented. If the first actual
  picture is later, the prefix remains unavailable; the plan never paints
  back to the requested time. A short single-bin scan has only a start seek.
  Faces, human rectangles and attention saliency fallback are separate observed
  types. Confidence is Vision's value, not a probability that a shot is good.
  A candidate must pass the same 0.60 eligibility threshold in both detector
  fallback and planning. Weak detections do not suppress a stronger fallback;
  stop as soon as a stage supplies eligible evidence.
  A large change in a tiny gray raster is only a possible discontinuity;
  missing observations break continuity. No raw image cache, server or model
  downloads. Thumbnail byte estimate is not peak RAM.
- The portable planner uses exact 9:16 physical aspect by source dimensions,
  bounded zoom and movement, dead-zone containment, comparable-object union,
  edge constraints and full-frame fallback for unrepresentable or lost targets.
  Actual source boxes are protected at measured observations, not proof about
  unsampled content. Interpolation only within a continuous bounded interval;
  explicit held/interpolated decisions are not new observations. Source ticks
  drive decisions through the canonical ClipTimeMap.sourceSample once. No
  second velocity clock. Freeze has a different asset; no source plan attaches
  to it. Manual full-frame edits and explicit reaction dismissal are protected
  by expected revision; replacement refuses to overwrite authored choices.
  On review-file reopen, automatic keys and the non-dismissed reaction
  suggestion must match a reconstruction from the retained evidence. Explicit
  manual key replacements/insertions are retained; missing automatic keys or
  protection cannot silently turn a changed JSON file into measured evidence.
- Possible reaction inset: sustained measured rectangle and face inside it,
  three distinct samples across at least one source second, stable rectangle,
  differential local change and observed outside activity. A static HUD,
  simple global motion, multiple equally qualifying candidates, or missing
  evidence cannot by themselves establish a webcam. Animated inset and real
  camera are not necessarily distinguishable; suggestion is **possible**
  reaction only and requires human selection. No automatic canvas mutation.
- Graph adapter only on explicitly selected existing 9:16 canvas and untouched
  clip. Static crop uses ClipVisualLayout. A representable continuous moving
  proposal may use a bounded source envelope plus existing CameraCurve (at
  most 16 knots; 1–2.5× zoom). Validate quantized pose against source bounds and
  target retention at sample/adjacent/rate-related timeline checks; otherwise
  return needsReview. Full 16:9 fit alone needs 3.16049× to fill portrait,
  which the current graph cannot represent. Broad sweeps and discontinuous
  shots can require explicitly reviewed segment splits; this adapter does not
  mutate timeline or silently approximate them. MultiView and motion are
  mutually exclusive per Timeline validation. A confirmed static stack uses
  CompositionGeometry's actual fill visibility in both cells (rounded seam);
  .full primary does not mean full gameplay visible. Default protected source
  and observed inset range must fit; the actual filled camera cell retains
  the union of every measured face in the qualifying interval, not just the
  final face. Simultaneous qualifying faces within an inset are protected
  as one order-independent envelope before temporal aggregation. Manual
  out-of-evidence override is
  explicit. Both layers sample the same frame and use existing single audio.

## Host handoff

The owner passes asset/clip and captures project ID, history revision, workspace
epoch and selected canvas before launching. Revalidate request epoch, staged-file
identity, exact live graph and plan revision before preview/Apply. Trim/split use
immutable source observations; re-evaluation is not permission to override an
existing motion or layout. The adapter returns a typed graph proposal, rather
than saving anything. The pure `applyingReviewedGraph` and
`applyingConfirmedReaction` adapters build a validated candidate from the live
project, requiring the reviewed clip, asset and explicit canvas to match. They
change only the target's layout/motion and preserve unrelated current edits,
audio and source captions. They do not write history/disk. The integrator may use
one ProjectHistory.edit transaction only after human review; no renderer or
schema migration introduced here.

At main `0aebec15ffff16e0e1071a22a49d34c7dfe0cb02`, the shared CutDesk already
has captureScanSource/sourceKey, runScan, cropIsCurrent, run, commit and replace.
Use the same whole-file key for scanning and sourceIsCurrent before Apply.
Capture the full live project (and project ID, workspace epoch, request token,
review revision and verified source identity) immediately before preparing the
candidate. Existing replace awaits MediaPipeline.prepare before saving; the
integrator must re-check that captured state at the post-await pre-save boundary,
not just at the initial button action, then publish the player and one history
entry. An exact unchanged target may be reviewed despite selection elsewhere;
never redirect to the new selection or restore an old whole-project snapshot.
Explicitly serialize Apply against mutation/background export, and share the
existing scan lane rather than adding an independent decoder. Existing
frameEdit's automatic MultiView canvas switch is not permitted for this adapter.
Do not change whole-project canvas automatically. Persist only versioned plan JSON with actual rational observations and engine label
using SmartReframePlan.encodeBounded/decodeBounded (2 MiB limit) in a separate review store, not through
the shared project format until designated integrator agrees. Capture manual
dismissal and revision state alongside analysis; compare both on reopening.
`SmartReframeScan.revalidateRestored` accepts the bounded decoded plan, checks
the current native engine/version and fresh whole-file metadata stamp, and
re-reads the exact same AV track descriptor used by the original scan, without
rerunning Vision. It rejects a changed stamp or dimensions/orientation even if
the restored JSON is structurally valid. This is not a content hash and does
not replace the host's epoch/selection/project checks after the suspension.

## Portable qualification

`swift test`, with synthetic observed rectangles, real exact geometry and time
contracts; not a native Vision recall claim. Test includes motion/edge/dead zone,
disjoint comparable subjects, abrupt jump/loss/fallback, portrait source, observed
inset vs static/global-motion/insufficient evidence, actual post-fill protection,
velocity/source-sample boundary, split/reopen/freeze identity, stale source and
manual revision, and 240-sample bounded planner loop. Report elapsed loop timing,
encoded plan size and Linux process lifetime VmHWM separately, not mobile RSS or
native-analysis timing.

## Prepared independent native harness — do not enqueue until existing Mac jobs finish

`smart-reframe-fixture.yml` is standalone, excludes the production @main, reuses
actual shared native preview/export and generates its own silent synthetic 640×360
MP4 with four independently authored moving color markers. The fixture invokes
real Vision scan on a staged original (records actual observed/unavailable
counts, elapsed time, thumbnail estimate and process lifetime high-water).
Requires actual native first and last PTS for the authored 60-frame source. It
separately injects the known synthetic target as a graph oracle, rather than
claiming a colored target is a real face detection. Tests exact 9:16 output and
actual source-sampled marker locations in preview/export at multiple PTS through
velocity and split/reopen. An independent serial AVAssetReader lane also requires
all 75 exact output PTS and all 300 marker pixel checks, including the terminal
picture, without retaining decoded frames. Portable geometry checks the same 75
actual graph poses and marker bounds; original SHA checked. Two separate 12-frame
authored clips use a 90-degree track transform and a horizontal mirror with four
asymmetric gray quadrants; test the actual native upright dimensions and 16x16
raster corner order, not Vision recall. Each checks a pre-canceled scan, stale
request epoch, and changed modification metadata while verifying unchanged
media bytes. Each also reopens the encoded review, validates the real source
descriptor, refuses a same-stamp wrong-width control and rejects the persisted
review after changing the disposable asset metadata. These extra assets are
disposable fixture-only originals. A separate static MultiZone A/V fixture
authored two color-pattern regions and a single nonmusical 0.60–0.80s PCM
diagnostic pulse. It uses explicitly confirmed manual ROIs, not an invented
face or Vision positive. The 360×640 export must decode all 60 output pictures
with two distinct changing cell markers and the exact y=256 seam. Decode
original, same-timing no-layout control, and stacked audio separately into
20ms RMS bins. Require one pulse event, interior PCM coverage, matching event
timing (one-bin tolerance), and stack/control RMS 0.90–1.10 so that duplicated
summed sound cannot pass merely because there is one encoded track. Compare
control/source RMS 0.85–1.15 too. Motion, static MultiZone A/V and actual
Vision recall are distinct claims; the latter still needs rights-cleared
human footage and is not certified by these authored fixtures. A native failure is a real
qualification blocker, not grounds for silently weakening the test.

An exact branch-only GitHub Actions template is stored inert under
`docs/SMART_REFRAME_NATIVE_WORKFLOW.yml`. It must not be copied into
`.github/workflows/` until the preexisting Mac checks finish. It pins the
installed simulator runtime, rejects stale receipts, validates every required
receipt field, and preserves the exact source SHA and environment metadata.

When the integrator authorizes the Mac runner:

```sh
xcodegen generate --spec smart-reframe-fixture.yml
xcodebuild -project SmartReframeFixture.xcodeproj -scheme SmartReframeFixture \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/smart-reframe-build CODE_SIGNING_ALLOWED=NO build
# Boot a verified installed iOS 18.x simulator; record actual model/runtime/Xcode/SHA.
# Install Debug-iphonesimulator/SmartReframeFixture.app and launch
# io.github.triple6xseven.smartreframefixture. Verify the actual JSON receipt
# in its Documents folder, no stale result, and archive with environment sidecar.
```

Further independent native cases: mirrored and 90/270-degree video, moving
background/pan versus actual detection, disappearing target at cut, distinct
simultaneous subjects, false HUD/minimap, real rights-cleared face/reaction
footage, preserved HUD in confirmed MultiView with one audio track, actual
Freeze insertion and undo/reopen on joined host, cancellation and repeated
analysis. No synthetic shape qualifies Vision face recall, no Simulator result
qualifies physical XS Max speed. No new Mac CI launched by this branch.

### Temporary Xcode 16.4 compatibility review
The previous exact fixture failed compiling the shared waveform on Xcode 16.4 before Simulator. The branch now carries only a review patch, not a change to the shared source. Native CI applies it in its disposable checkout, records the original blob `4925af4d295956889dbfd2366a647e5a62202b31`, reviewed blob `7b4e5503c3cf4e081a8d8dc4c05e8441b6481a6f`, patch SHA-256 `834791f786dd3597f7ffb2359289fb080e70becd0cc80da0943d0c338d6f85f3`, and effective Git tree, then restores the shared file even on failure. Existing render assertions remain unchanged. A passing run demonstrates the reviewed effective tree, not the untouched production tree or physical device. The owner must integrate and qualify the shared source separately.
