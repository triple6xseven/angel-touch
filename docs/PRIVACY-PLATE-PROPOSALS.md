# Local plate region suggestions

The Privacy Mask panel can inspect the currently displayed raw source frame
using a single bounded local Vision OCR request, up to 1024 pixels per side.
The existing generic 512-pixel tracking and Clean Plate paths retain their
prior bounds. The user can choose among at most five suggestions, adjust the
region manually, and explicitly Apply or track it from any reviewed source frame.
No OCR result changes the project by itself.

The portable geometry policy accepts only reliable, mixed ASCII alphanumeric
text of a plausible physical aspect and size, adds conservative margins and
maps supported cardinal track orientations back to raw-source coordinates.
Unsupported mirrored or arbitrary transforms abstain. OCR can miss small,
blurred, occluded, unusual, or non-Latin plates, and unrelated text can look
like a plate. No vehicle identity, registration database lookup, cloud service,
or jurisdiction-specific validation is involved. Recognized strings are not
stored in proposals, logs, receipts, or projects. A stale frame token or a
cancelled scan cannot publish its suggestions to another source frame.

Safety: even an opaque mask must be reviewed against the whole plate for all
frames; sampled tracking is not proof of continuous coverage. Blur and
pixelation are not guaranteed anonymity. This first feature offers one
reviewable region at a time; it does not automatically redact all plates.

Portable tests exercise confidence and shape negatives, orientation mapping,
edge clipping, and bounded deterministic deduplication. The mandatory
PLATE_OCR_PROPOSALS_V1 native fixture runs actual Vision on synthetic mixed
text, two readable negatives, and a rotated source, and probes the explicit
opaque cover and unchanged outside pixels. No real-world detection rate or
physical-device speed is claimed.

## Track from a reviewed frame

Select a visible plate or another region at any source position in a
clip up to five minutes. Tracking starts from the actual displayed raw
frame timestamp, then independently scans backward and forward at
100-tick steps. Both directions must cover the entire selected clip;
missing or regressing observations reject the result. A repeated
presentation frame can extend only the immediate terminal boundary.
Scrubbing away, changing the region, cancelling, or an unrelated anchor
timestamp rejects the result rather than applying a stale path. Review
the entire export; sampled tracking is not an anonymity guarantee.
Longer tracks keep the same six-observations-per-second cadence; the
bounded path holds at most 1,803 lightweight regions, not decoded video
frames. The panel reports progress and supports cancellation without
committing a partial path. Longer than five minutes requires splitting
the clip. Older builds (including build 255) reject more than 302
observations, even in an otherwise familiar project format. They cannot
reopen such editable drafts; keep a pre-edit portable project backup
before using a longer path and do not downgrade to edit it. The panel
warns before Apply when the actual path exceeds this threshold. The
portable regression checks 302 and 303 observations through project
encode/decode. LONG_PRIVACY_TRACK_V1 requires a native 32-second fixture,
middle-anchor tracking, full-path serialization and actual exported
cover pixels past the former 30-second limit.

BIDIRECTIONAL_PRIVACY_V1 uses a disposable moving target, a middle-frame
selection, actual native tracker results and decoded cover pixels on
both sides of the anchor. It does not claim tracking accuracy on arbitrary
real license plates or physical-device performance.

## Direct region selection

Draw region opens a drag-only selection layer on the fitted raw image,
not its letterbox. Reverse drags are valid; endpoints outside the image
are clipped, tiny or invalid selections are refused, and the previous
region stays unchanged while drawing. The renderer is not recomputed on
every drag event; only the outline changes until a valid release. Numbered
OCR proposals appear on the exact preview coordinates with independent
44-point selection buttons and a list for accessibility. Precision sliders
and explicit Apply remain available. Native PRIVACY_DRAW_REGION_V1 checks
raw-source cover pixels and an unaffected control; it is not a physical
gesture test.
