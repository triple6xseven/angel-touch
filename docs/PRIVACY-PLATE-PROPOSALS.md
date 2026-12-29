# Local plate region suggestions

The Privacy Mask panel can inspect the currently displayed raw source frame
using a single bounded local Vision OCR request, up to 1024 pixels per side.
The existing generic 512-pixel tracking and Clean Plate paths retain their
prior bounds. The user can choose among at most five suggestions, adjust the
region manually, and explicitly Apply or track it from the first source frame.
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
