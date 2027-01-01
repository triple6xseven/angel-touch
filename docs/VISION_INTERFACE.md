# Vision interface / OG compatibility

**Scope:** the six user-approved graphite/lavender concepts: Edit, Library,
Director, Captions, Color and Velocity. This branch is an opt-in alternative
layout, not a replacement of the user's existing OG presentation.

## Implementation and ownership

- The independent mode key `angel.interface.layout.v1` defaults to OG and
  resolves unknown values to OG. The prior appearance key stays unchanged.
- `App/Vision/` contains the matte style tokens, vector wing mark, mode picker,
  adaptive six-workspace shell, real project cards, velocity panel, inspector,
  cue strip, same-sample crop and color reviews and measured SDR sample scope.
  It neither loads a second project history nor instantiates an AVPlayer.
- `VisionWorkspaceLayout` is deterministic safe-area geometry; 44-point
  controls are preferred to squeezing panels. On narrow or accessibility
  widths, preserve the same regions in a vertical scrolling layout.
- `Qualification/VisionInterface/host-integration-review.patch` is a review
  proposal against main `8a6bc7d` (includes ProjectDocument and native gesture target). It must be applied by the shared host
  integrator after checking their current diff. The branch does **not** commit
  any changes to EditorView, ZXCApp, EditorTheme, RegionEditor, CaptionReview,
  ColorGradePanel, project.yml, the renderer or shared CI. XcodeGen already
  discovers the new App files via the existing App source tree.
- The patch changes layout selection inside the same EditorView and existing
  sheets, retains the single CutDesk/AVPlayer, host queue, existing lifecycle,
  epoch/selection validation, project storage and Undo. Keep the existing
  privacy-preserving start route: recent covers appear only on explicit
  Projects navigation. The existing ProjectLibrary remains the real
  management route for restore, backup, rename/copy and confirmed deletion.

## Six screens: real capability boundary

| Surface | Real adapter in review | Remaining parity with concept |
|---|---|---|
| Edit | Existing player/transport, timeline, selection, split/trim, speed, audio, export and real source-region inspector; OG tools reachable | Slip awaits Hunter integration; affine transform/opacity cannot masquerade as normalized crop; actual native screenshot |
| Library | Real WorkspaceDraft project list/cover, title, source names, date, duration, existing task control and management actions | Volume usage and export codec/ETA are not available from current logical project summaries; don't invent a storage denominator |
| Director | Same RegionEditor state, original source sample + cropped sample, manual MultiView, existing exact edge controls, source thumbnail strip | Real subject-path proposals, evidence and lock belong to branch Smart Reframe/#54; no invented confidence percentages or tracking claims |
| Captions | Existing cue-review draft, authentic source sample, source-clock cue intervals and same apply transaction | #56 group editing, observed group timing and animated styles require combined native integration; no fabricated waveform or word intervals |
| Color | Existing committed/draft color samples, same look selection and actual Exposure/Contrast/Saturation/Warmth; new wipe and bounded opaque SDR luma | ClipColorGrade lacks lift/gamma/gain, HSL qualifiers and channel curves; cannot promise or label a different operation as one of them |
| Velocity | Same rational VelocityDraft and apply callback, actual section steps, duration, bounds, split/merge/smoothing/undoable commit; source sample only | Not Bézier interpolation, independent L/R waveform and Audio Sync not yet admitted; no duplicated mono waveform |

The concept images are UI references, not source footage, real measured
evidence or raster interface textures. Layout should follow their region
relationships, icon hierarchy and palette without copying sample data.

## Native qualification before merging or claiming visual parity

1. Recheck current main and active PRs; coordinate host owner. Apply the review
   patch in an **isolated** native candidate first, then build with existing
   XcodeGen and iOS 18+ tools. Do not start a parallel macOS job while other
   agreed native checks are active.
2. On the repository's synthetic media fixtures, capture all six native
   surfaces at XS Max-class landscape and portrait safe-area dimensions,
   also 200%/accessibility type, Reduce Motion and increased contrast.
   Compare region anchors with the six reference concepts; require all
   operations reachable and no clipped or overlapping elements.
3. On actual same controller instance record selected ID, project encoded
   bytes, playhead and AVPlayer identity, toggle OG → Vision → OG and
   relaunch. Confirm selection, exact media clock, jobs, undo history,
   preference persistence and prior OG appearance are unchanged. Test while
   paused, after cancel, and with an active draft (switch locked).
4. Open/import real fixture, edit/apply/undo, export actual file, reopen,
   compare native receipt/caption boundaries with existing gates. Do not
   turn screenshots into artificial render evidence.
5. Native Vision-qualified routes need real data from each admitted backend.
   Keep the missing capabilities explicitly unavailable until qualification.
   No physical-device performance claim from Linux or Simulator.

## Evidence

Portable layout tests verify valid wide regions, absence of rectangle
overlap, safe-area bounds and opt-in mode fallback/independence from project
encoding. Native source and review patch require separate compilation and
qualification; portable suite passing alone does not prove a switch is mounted
or six native screenshots match.

## Rebased native review preparation

The new main's multi-sequence document/history and native gesture test target
are preserved. The alternate editor's real timeline retains the existing
sequence rail, direct trim and move callbacks and zoomable player. The native
review script in `Qualification/VisionInterface/run-native-review.sh` applies
the review patch only in a clean disposable checkout, copies the independent
UI tests into the existing test target, compiles Release, and runs three XCTest
cases on a newly created simulator, retaining actual XCResult attachments for
all six routes. It is not scheduled or enabled by the portable workflow.
The authored caption fixture is a DEBUG-only cue, not speech recognition.
The review candidate still shows manual framing until Smart Reframe is
integrated, and legacy cue review until Dynamic Captions is integrated.
Actual screenshot parity, gestures, UI type checking and native result
must be verified before an integration claim.

The additional two-sequence native witness uses the existing authored
sequence-demo fixture, chooses a remapped alternative clip, trims in that
sequence, toggles Vision and OG, undoes only the alternative edit and
checks the original sequence source range/label unchanged. A relaunch of
the original gesture fixture proves mode preference persistence, not
project-document reopen. The capture device/runtime is selected at run time;
record it and the actual image orientation for each receipt. The six routes
have mixed portrait/landscape orientations, not all six in both orientations
or a physical XS Max claim.

The review host keeps the original canvas selector and committed-caption
preview toggle, style selector, and SRT prepare/share route in the scrollable
Vision preview. The authored cue fixture carries the same admitted source
identity as real recognition; the native six-surface case now commits the cue,
toggles preview, chooses Bold, sets 720 × 1280 through the real canvas menu,
prepares SRT, and checks all resulting controls after switching back to OG.
The native witness is planned, not executed; it verifies SRT readiness rather
than inspecting exported bytes and does not expand the current #56 capability.

The bounded Vision luma scope distinguishes unavailable measurement, a valid
sample with no fully opaque pixels, and measured occupancy. The previous
all-transparent sample produced an empty graph labeled as measured, while a
failed conversion could remain in the measuring state indefinitely. The shared
portable histogram counts only opaque pixels in the same fixed 128 × 72 RGBA
sample, retains exact per-column 64-bin occupancy, and never presents absence
as black; tests cover black, white, primaries, transparency, malformed sizes
and full-sample count conservation. It is encoded SDR sample luma, not a
calibrated video/HDR waveform. Native CG sampling/typecheck remains a separate
gate.

Framing review uses the actual project canvas rather than assuming every crop
is 9:16. A newly added MultiView follows the current host transaction and
proposes 1080 × 1920; an existing MultiView or single crop keeps the current
canvas. The preview places the decoded representative sample through shared
CompositionGeometry, fitting the entire single crop and filling the two
quantized MultiView regions. It does not silently center-crop a single chosen
region again. Native export pixel parity is still a separate gate.

## Larger review pass: six workflows, one existing interface branch

- Library: one ordered host-summary pass, exact type filters, recovery state
  distinct from empty, late filename hits and visible matching names, bounded
  first 48 cards with explicit expansion. No second index or filesystem scan.
- Inspector: canonical source/timeline ranges and rate, stored color and
  source-anchored audio envelope, timed effect inventory, stored cue presence
  (unknown vs empty), and actual host routes. Not media probe results.
- Captions: ephemeral review-row UUID and current edited text on source cue
  ruler, unique half-open hits and explicit previous/next controls; ambiguous,
  invalid or gap hits do not select a word. Real editor Apply remains the
  only mutation and clipped invalid timing stays marked.
- Color: RGB code-value histogram plus the existing spatial luma from one
  bounded opaque SDR source-sample traversal. Each channel uses a shared
  peak scale; transparent or unavailable input is not measured. The fixed
  header no longer hides the multi-line current/draft status.
- Velocity: source and output offsets from the edited plan's shared clock,
  exact tick nudges, legal split witness, accessible cursor movement separate
  from section navigation. No extra sample decode or synthetic waveform.
- Qualification: precise integer timeline-edge comparisons, select original
  sequence before waiting for its fixture UUID, do not silently pass absent
  edited/Undo edges, horizontal command reachability, actual RGB scope and
  corrected-caption text witness. Native typecheck, actual UI and screenshots
  remain pending; portable green is not proof of an installed interface.

Six independent read-only reviewers returned exact counterexamples for this
patch. One author preserves the ownership boundary; the existing Vision
branch and review artifact are used rather than a new feature branch.

The planned native six-surface test now decodes each actual screenshot PNG,
requires its expected landscape/portrait orientation and distinct SHA-256,
and asserts that all six names were captured. The Captions overview is
captured before opening the keyboard; the edited draft is an extra image.
Velocity now applies the 2× rate on the authored 600-tick clip, witnesses
the draft output cursor at 150 ticks and timeline edge 1200 → 900, then
undoes to 1200 through the real editor. These are native test requirements,
not a claim that the latest native test has executed.

## Pending PR 94 compatibility review (not a qualified release)

Reviewed owner head `14e6219e7c17abfd75be2f836614506e0511625e` with
Vision candidate `0c2329abfe36accc1a81c880e4089ee1c9d2105c`. New MultiZone
has up to three upper cells plus the main cell. The old representative
sample called the two-cell portrait helper even for a four-cell layout.
It also proposed 1080 × 1920 when adding a stack to an existing
720 × 1280 portrait sequence, although the host now preserves that size.
The review calls the host's canonical `stackedViews` and
`FramingInteraction.outputCanvas` instead. Three pending XCTest cases
cover the 107/107/106 pixel partition and reorder, existing portrait
resolution, and three upper cells that cannot fit a two-pixel canvas.
The independent arithmetic oracle confirms these counterexamples;
Swift compilation and native screenshot execution remain required.

The disposable host patch also preserves PR 94's source switcher, extra
window editing and existing canvas accessibility value. The original host
patch failed at EditorView and RegionEditor; the updated patch passes
`git apply --check` against this exact review tree, and the six shared
files remain unchanged outside the patch. PR 94's native compile failed
at a duplicate fixture-local audio declaration; the owner retains that
repair. Do not mount or dispatch this review until the current main is
qualified, the Mac lane clears and the host patch is rechecked against
the final base. No production integration, release or native proof.

The cue ruler uses the same forward half-open point bounds to draw and hit-test each band. Exact adjacent joints select the right cue, immediately preceding points select the left, and gaps/overlaps abstain. No player or ASR timing is inferred.
