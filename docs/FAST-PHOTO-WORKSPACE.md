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

A session-owned serial Vision worker uses the existing MagneticCutout adapter
and PhotoRenderer, rather than a second segmentation engine. Only one owned
8-bit grayscale matte PNG per source is retained (up to ten at a 1,600px
proxy); whole-image decoder surfaces and Vision observations are not retained
for every item. The mask and outline are rendered in upright source space,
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

The quick matte keeps all foreground instances returned by Vision; selecting
a specific object remains a Photo Studio operation. Transparent PNG export
does not imply that re-importing the still into a video preserves alpha.

The interactive batch stays usable during an in-app scan; it does not claim
durable execution after closing the workspace, iOS suspension or process
death. Partial completed items remain reviewable on cancellation. Crop-only
background queue remains durable. The independently developed durable
Batch Cutout queue is not duplicated here; its host and large-batch
integration remain a separate qualification boundary.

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
- Vision accuracy, photo picker touch layout, actual Photos save permissions,
  real-phone performance and the durable large-batch cutout handoff still
  require native/device qualification. The deterministic matte is not
  evidence of segmentation accuracy.
