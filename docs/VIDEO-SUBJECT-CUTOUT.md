# Selected subject cutout on video

The first implementation uses the same local Vision instance model and
selection engine as Photo Studio, plus frame-local temporal association.
Tap a subject on the first reviewed source frame. Confirm the silhouette,
analyze the clip, then Apply. The generated grayscale matte is a separate
catalog asset, not a flattened or modified original. The existing
compositor reads the matte and original source on synchronized tracks.
Choose existing lower layers, or insert a photo or sufficiently long video
from project media, Photos or Files directly behind the subject. A new
background is imported together with the matte on Apply, as one undoable
edit. Invalid, too-short, or cancelled imports leave the project unchanged.
Reapplying with new background media adds another independent lower clip.
Remove subject cutout only removes the mask, not the separate timeline media;
use the normal track controls to replace or remove a background deliberately.
Background video is muted
by default; the original clip retains its sound and timeline duration.

The initial bound is a 30-second source interval, at most 1,800 decoded
frames, bounded 512-pixel inference/coverage frames, cardinal non-mirrored
source orientation, and compatible forward media. The first source boundary
must match a decoded presentation frame. A missing, ambiguous or grouped
subject stops the entire operation; no partial matte is applied and no
original background is silently substituted. Local inference does not
guarantee arbitrary-object segmentation or identity through occlusions.
After a matte is applied, direct trim snaps and clamps to its verified source
coverage; it cannot extend into an unanalysed frame. Fine trim shows the
actual 600 Hz timeline ticks and dims marks outside legal bounds.
Review the exported result. The application does not promise realtime
Vision inference.

The editable project's v11 format recognizes hidden subject-matte media
assets. Legacy and multi-sequence backups remap their immutable UUIDs
with other media. Older builds cannot open these new drafts, including
an inactive retained matte in the source catalog. Keep a portable backup
before editing with a new format; do not downgrade the editor for those
drafts. Existing projects without subject-matte media retain their format.
The portable draft contains original media, not a flattened redacted share.

Qualification is split: portable tests exercise reordered label IDs, lost,
split and merged objects, exact coverage, one atomic background edit,
serialization, and backup remapping. The mandatory
SUBJECT_MATTE_COMPOSITOR_V1 native fixture uses an independently authored
moving mask with a hole, encoded video, a photo and changing video as
background, nonzero source trim, actual MP4 and preview pixels at three
times, and untouched originals. It is not proof of Vision inference
accuracy on arbitrary physical-device footage. Real clips require
separate testing; mirrored orientation and recovery from ambiguous frames
are not admitted in the initial implementation.
