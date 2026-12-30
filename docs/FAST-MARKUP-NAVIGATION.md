# Fast Markup navigation and border crop

Fast Markup keeps one edit document per selected photo, ordered independently of
navigation. One finger draws; two fingers pan, pinch and rotate the canvas. On
release, rotations within four degrees of a cardinal angle snap to it. Viewing
transforms are not exported. Use Rotate photo or Apply snapped rotation to
commit a quarter-turn; use Reset photo view to return to the original view.

Auto crop detects neutral, transparent and sufficiently uniform colored borders.
Crop all scans the selection sequentially, skips previously adjusted crop frames
and leaves ambiguous images alone. Adjust crop frame permits independent manual
corrections in source coordinates. Undo/redo tracks strokes, crop and rotation
in one chronological history. Source files are never modified by detection.

The default output is a new PNG copy (up to 4096 px). Settings additionally
offer an opt-in reversible Photos edit. No asset is deleted. This path requires
current asset identity, unchanged source bytes, a supported PNG Photos rendition,
native full-resolution dimensions, compatible color profile and verified
capture metadata; otherwise it refuses the edit. The original remains in Photos
for Revert. A new copy is never silently substituted. The strict path does not
claim bit-for-bit identity with a JPEG original or universal metadata retention.
Photos format support and actual gestures require native/device qualification.

Portable tests exercise exact crop geometry, undo/redo, affine inverse mapping,
cardinal snap and the colored-matte conservative detector. The simulator fixture
additionally requires actual cropped and quarter-turned PNG pixel witnesses.
