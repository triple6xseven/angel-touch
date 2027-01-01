# Fast Photo — unified quick photo workspace

The interactive workflow admits one ordered selection (up to ten). Crop,
Markup and Cutout share each source's immutable provider copy, one source-space
document, viewport and bounded undo/redo history. Provider transfers are
coalesced per selected item and bounded to 64 MiB per source and 512 MiB
per session. A user can remove reliable
black, white, transparent or colored margins (current/all), adjust crop handles,
draw or select shapes, rotate the view or output, remove the background
(current/all), and switch between transparent and white sticker-outline
variants without re-importing the photo. A compact, scrollable numbered photo rail supports direct jumps, previous/next,
and untouched/unsaved/saved accessibility states without loading thumbnails.
The same rail provides a batch save control, with its label and copy policy
derived from the unsaved recipes instead of the currently displayed photo.
The large recoverable Fast Crop
queue (up to 50) remains accessible from the same Home card.


## Large queue review — next qualification

Tap **Review photos** or any owned result row to compare the original and
cropped output. Compare adapts to portrait/landscape, with full original or
cropped preview available independently. Previous/next follows the original
selection order and skips entries without an owned source or currently saving.
An unchanged or unverified photo has its original preview only. Review neither
writes Photos nor retries a save. The existing per-row manual edit and share
buttons remain available when leaving review. Include or exclude individual
ready outputs from **Save N selected copies** without deleting their local
results. This session-only selection is separate from original edits. Copy
admission captures the exact ordered IDs and journal before requesting Photos
permission; an interrupted save quarantines only that admitted subset.

Only one 960px-bounded preview pair is retained. The actor validates the exact
journal, private regular file, byte count and oriented dimensions before
previewing; a stale selection or unavailable local file cannot display another
row's result. The preview uses the same source frame index as the border scan.
Native acceptance requires actual original 320×180 and cropped 320×167 pixels,
no-border original-only, stale-save rejection, and mounted next/previous/Done
navigation through a disposable queue. Portable navigation tests are green;
new native evidence is required before release.

A session-owned serial Vision worker uses the existing MagneticCutout adapter
and PhotoRenderer, rather than a second segmentation engine. Owned 8-bit grayscale matte PNGs are keyed by immutable source and
subject selection. The ten all-subject results have a reserved budget,
alongside up to twenty explicitly selected target mattes across the session
(at a 1,600px proxy). Accepted history results are never evicted or silently
recomputed. Only the most recent source's Vision observation is retained for
reuse; no per-photo resident decoder cache. The mask and outline are rendered in upright source space,
then markup, crop and quarter-turns use the single existing raster path.
Both crop and cutout commit each finished item independently. No result is
applied if cancelled before that item's commit or the relevant recipe was
edited during the scan. Separate crop and cutout revision stamps reject
edit/Undo/Redo races even when visible values return to their starting
state; ink and cardinal rotation do not invalidate source-space analysis.
The captured stamp is two counters rather than a copy of the undo history. A missing, empty or all-opaque
matte is an error; never render the original while claiming to have cut it
out. Unsupported >4096-pixel sources are refused for Quick Cutout rather than
silently reducing their dimensions.

Remove background keeps all foreground instances returned by Vision. Choose
subject temporarily displays the full original, even after crop or cutout;
tap one foreground instance to keep it. The review viewport is preserved.
The same source's recognition is reused across taps. Background misses leave
the previous target unchanged; outline changes and batch updates preserve
explicit per-photo targets. All subjects restores the automatic full selection.
Undo, subject fit, preview and exported pixels all use the same immutable
target key. Transparent PNG export does not imply that re-importing the still
into a video preserves alpha.

The interactive batch stays usable during an in-app scan; it does not claim
durable execution after closing the workspace, iOS suspension or process
death. Partial completed items remain reviewable on cancellation. Crop-only
background queue remains durable. The independently developed durable
Batch Cutout queue is not duplicated here; its host and large-batch
integration remain a separate qualification boundary.

Copy saving admits immutable ordered recipes and their owned file handles
at the user's tap, reports accepted copies out of the selected total, and
keeps navigation, ink, crop adjustment and existing outline styles usable.
New scans and additional saves remain excluded while the serial encoder and
Photos transaction are busy. Stop drains the current admitted item and starts
no more; successful receipts mark only that captured recipe as saved, never
a newer edit. Closing remains blocked while a copy is being committed. This
is a session-local queue, not a promise of background execution after iOS
suspension or restart. Original edits remain separately confirmed and exclusive.

Cutout results are deliberate new PNG copies (transparent canvas, optional
white outline), not replacements of Photos originals. Current output
settings still apply to crop/markup-only items, with explicit confirmed
Photos editing as before. No asset deletion. Original filenames/content are
not logged. Fit subject explicitly proposes a padded crop from observed mask support;
its outward-rounded bounds include room for the outline. The existing
manual crop and Undo remain available; review the suggestion before saving.

Qualification:
- portable tests verify one undo/redo stream and output identity across
  crop, ink, transparent cutout, outline and rotation; independent scan
  versions reject stale crop, cutout and fit results after Undo/Redo, while
  unrelated ink/color and orientation changes remain compatible;
- native seeded 25-fast-markup screenshot requires the mounted four-item
  pending/untouched/saved review rail and the explicit batch-copy action. The states are fixture states, not
  evidence that physical Photos saving or touches were exercised;
- native QUICK_PHOTO_V1 fixture requires actual PNG dimensions 360×260
  and 260×360; an asymmetric synthetic matte verifies orientation, clear
  background, white outline, retained ink and foreground, and unchanged
  source bytes; missing matte must be refused.
- QUICK_PHOTO_TARGET_V1 checks two different immutable target mattes for
  the same source, actual PNG alpha on opposing sides, independent subject
  fit, Undo restoration, unknown-target refusal and unchanged original.
- QUICK_PHOTO_COPY_QUEUE_V1 exports an admitted snapshot while the visible
  recipe changes, verifies actual PNG pixels against that snapshot, accepts
  one stopped receipt, retains the newer edit as pending and admits no later
  item. It does not write to the simulator or user's Photos library.
- Vision accuracy, photo picker touch layout, actual Photos save permissions,
  real-phone performance and the durable large-batch cutout handoff still
  require native/device qualification. The deterministic matte is not
  evidence of segmentation accuracy.

### Compare the untouched input

The eye next to the view controls opens the full original image, without
the current crop, rotation, markup or cutout. The review viewport is
independent: pan, pinch or rotate it without moving the edited photo.
Back to edits restores the existing edit recipe and viewport. Save and the
batch output actions are disabled while the original is on screen; moving
to another photo or retrying a source ends comparison. This never changes
the original asset, undo history, or any copy already admitted to the
background queue.
