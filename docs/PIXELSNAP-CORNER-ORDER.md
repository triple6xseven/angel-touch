# PixelSnap nested borders

A source with black vertical strips covering the ends of white horizontal
strips exposes an order dependency: scanning full rows first misses white
strips; after stripping the columns those rows were never retried. The same
image transposed could crop correctly.

The detector now measures both full axes and evaluates the two legal
corner-removal sequences, reusing measurements if the span is unchanged.
Every removed line passes the existing tone/alpha/soft-pixel budget and
content boundary test. Nested results use the tighter independently verified
rectangle; incomparable results keep the union of the retained rectangles.
The algorithm does not construct an unverified intersection. Identical
adjacent contiguous rows can reuse a previously verified whole-row result
only after byte-for-byte comparison (no acceptance by sparse probes).

The regression matrix uses 96 synthetic rasters with different corner
ownership, asymmetric one-pixel and wider borders, transparency/opaque colors,
flips and row padding. A contrasting pixel in the upper border remains in the
retained picture; a second pixel witness checks the identical-row fast path.
A native qualification is added for a 160×120 encoded PNG with black outer
columns, white inner rows and known blue content. It must export a 140×102 PNG
with a matching retained corner and unchanged source bytes.

Colored mattes still require the explicit opt-in and strong boundary
threshold introduced by Fast Markup. This does not claim semantic knowledge
of the pictured object, physical iPhone timing or lossless editing of all
Photos formats. The original remains available.

## Portable detector benchmark

Swift 6.2.4, optimized Linux x86-64 build, 3840×2160 in-memory RGBA,
20 measured runs after one warm-up, no disk decode/encode or device claim.
Compare the same fixture bytes and colored-matte option before/after:

| Fixture | Before p50 / p95 (ms) | After p50 / p95 (ms) | Output |
| --- | ---: | ---: | --- |
| Black letterbox | 35.76 / 43.78 | 36.37 / 46.36 | Same |
| Mixed corners | 2.68 / 3.14 | 3.69 / 4.29 | Full 3560×1870 interior instead of 3560×2160 |
| Uniform black | 57.35 / 66.21 | 44.19 / 49.10 | Same, abstain |
| One-pixel bottom | 45.15 / 52.50 | 43.53 / 51.18 | Same |

Timing is a local synthetic sample, not a guarantee of faster Photos import.
The mixed-corner case costs about 1 ms more in this run because it actually
finds the missing boundary. The unchanged letterbox case also costs slightly
more. The identical-row path reduces the blank-image cost in this sample.
Run the same standalone harness with the respective source revision:

```sh
cp scripts/benchmark-pixelsnap.swift /tmp/main.swift
swiftc -O Sources/EditingCore/SmartCrop.swift /tmp/main.swift -o /tmp/pixelsnap
/tmp/pixelsnap
```
