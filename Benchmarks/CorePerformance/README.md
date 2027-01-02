# Angel Touch core performance ledger

This directory records **measured comparisons**, not estimates of iPhone FPS. Keep the history append-only: each record names the exact before/after commits, toolchain, build configuration, workload and output-equivalence witness.

## Existing measurements

| Date (UTC) | Candidate | Qualification | Record |
|---|---|---|---|
| 2027-01-02 | `ec28f09`, `18df196` | Linux Debug, 729 and 735 tests passed | [Historical Debug measurements](records/20270102-debug.history.json) |
| 2027-01-02 | `18df196` | Linux Release, 5 repeats, exact complete witness match | [Main vs performance core](records/20270102-release-main-vs-perf.json) |
| 2027-01-02 | `35ad4b6` | Linux Release, 5 repeats, exact complete witness match; 737 Swift tests | [Backup validation and memory](records/20270102-release-backup.json) |
| 2027-01-02 | `503913b` | Linux Release, 5 repeats, exact output and decoded PCM; 739 Swift tests | [Verified WAV file streaming](records/20270102-release-media-io.json) |
| 2027-01-02 | `1e563fe` | Linux Release, 6 balanced pairs, all witnesses identical; 741 Swift tests | [Transition inspector](records/20270102-release-transition-inspector.json) |
| 2027-01-02 | `f1ecdaf` | Linux Release, 6 balanced pairs, exact query order; 742 Swift tests | [Sound Shelf search](records/20270102-release-sound-shelf.json) |
| 2027-01-02 | `56aa2d7` | Linux Release, 6 balanced pairs, exact rank and grayscale comparison witnesses; 744 Swift tests | [Moment rank](records/20270102-release-moment-rank.json), [Motion comparison](records/20270102-release-motion-compare.json) |
| 2027-01-02 | `7530f90` | Linux Release, 6 balanced pairs, intentional policy correction; 748 Swift tests | [Moment review quality and speed](records/20270102-release-moment-review-quality.json) |

The historical first comparison was a one-shot, source-derived baseline inside a Swift host executable. The second performed five runs of each separately compiled revision. Do not mix Debug and Release timings or compare them to Simulator or physical-device performance. The log digests are receipts from those runs; the old logs are not included here.

Release medians from main to `18df196` (ms, same fixture/compiler):

| Workload | Main | Candidate |
|---|---:|---:|
| Transition pruning | 1,512.89 | 1.68 |
| Velocity guide | 0.576 | 0.006 |
| Document decoding | 347.67 | 28.15 |
| Document encoding | 364.72 | 25.28 |
| Backup preflight (synthetic metadata) | 1,090.49 | 66.93 |

These are synthetic stress workloads, not general app speedups. The Jan 2 cloud environment observed Debian 13 (x86_64), AMD EPYC 9V74, nine available logical CPUs, no CPU pinning; shared-host contention is uncontrolled. Future records include non-identifying host attributes.

Backup follow-up `18df196 → 35ad4b6` (Release, ms): manifest encoding 30.54 → 24.80, decoding 32.28 → 29.05; full synthetic preflight 53.99 → 55.84 (no measured speedup on this small fixture). Removing the eager flattened clip array avoids a **logical** 17,563,648-byte contiguous allocation at the 32,768-clip limit, based on the observed Linux Swift `MemoryLayout<Clip>.stride` of 536 bytes. This is not a measured RSS reduction or an iPhone memory figure. All metrics, including slowdowns/noise, are retained.

Transition inspector follow-up `10e70a5 → 1e563fe` (Release, six balanced pairs, three inspector selections in the stress timeline): predecessor lookup 6.269 → 0.623 ms and maximum symmetric duration 134.257 → 4.496 ms. All output witnesses match; unrelated workload timing drift (including 58.90 → 62.97 ms backup preflight) is retained, not attributed to the inspector change.

## Reproduce a comparison

From a clean, owned Linux checkout with Swift 6.2.x, Python 3.11 or newer and Git, fetch the two revisions if they are not already available locally. Run:

```sh
CONFIG=release JOBS=4 Benchmarks/CorePerformance/run-linux.sh BASE_SHA HEAD_SHA /tmp/angel-benchmark-new 5
```

The output path must not exist. The script creates disposable detached worktrees, compiles both exact revisions with the same compiler and mode, uses one deterministic generated fixture and does not edit the checked-out branch. All measurements are offline; there is no user media, network access inside the workload, deployment, or CI job. Use `CONFIG=debug` for explicitly labeled Debug results.

The workload includes:

- 8,192 clips, 512 assets, 128 adjacent transitions near the end of the timeline; transition pruning, predecessor lookup and maximum symmetric duration in the inspector.
- 1,024 observed rhythm markers in a 256-piece alternating Velocity plan near the integer clock boundary.
- Five minutes of silence, constant tone and synthetic RMS pulse evidence (not music).
- 32 sequences, 32 assets, 3,840 shared caption cues, validation / canonical document encode / decode.
- Portable manifest encode/decode and backup preflight using measured synthetic file lengths; no actual file throughput is claimed.

New comparisons alternate base/head and head/base in independent one-measurement invocations, after each invocation's own warm-up (manifest encode is already initialized). Each timed result is checked against its semantic witness. Every invocation's complete witness must match byte-for-byte, including exact timing/marker bits and sorted-key project JSON. The runner refuses to summarize mismatches or nonfinite measurements and records paired execution order and all samples. This is warm-cache testing without host isolation, not a cold-disk measurement. Historical records retain their original grouped execution order. Manifest semantics, not unordered JSON keys, are the contract. The output directory retains builds/logs, raw timings, fixture and witnesses; only the compact verified result belongs in this ledger.

## Reproduce verified file streaming

```sh
CONFIG=release JOBS=4 Benchmarks/CorePerformance/run-media-io-linux.sh BASE_SHA HEAD_SHA /tmp/angel-media-io-new 5
```

This separate runner generates an actual 64 MiB PCM WAV file (67,108,910 bytes, 48 kHz mono 16-bit, deterministic diagnostic bytes, no music). It times `WaveInfoTags.copy`, which writes a separate tagged file, synchronizes it and independently verifies every preserved byte. For new comparisons, alternating paired invocations independently hash every measured output, decode its PCM with Python's WAV reader, compare exact format/PCM, and verify the source SHA after every invocation. Only the final measured file from each revision is retained. The historical Jan 2 grouped-order comparison independently checked the last retained output from each revision; internal copy verification ran on every output. The recorded Jan 2 run was additionally verified with FFmpeg decoded PCM on all three files; the hash matches the ledger.

Release median: **90.47 → 46.58 ms** for the measured Linux overlay filesystem (five runs, one warm-up; caches and host scheduling uncontrolled). This measures the verified WAV metadata-copy operation, not general import, transcoding, disk bandwidth or physical iPhone performance. The source and outputs are generated test files, not committed assets.

Orchestration regression checks (no Swift required):
```sh
cd Benchmarks/CorePerformance
python3 -m unittest -v test_paired.py
```

## Reproduce the Sound Shelf search comparison

```sh
CONFIG=release Benchmarks/CorePerformance/run-sound-shelf-linux.sh BASE_SHA HEAD_SHA /tmp/angel-sound-shelf-new 6
```

This runner separately compiles the two relevant exact source files from each revision with the same Swift compiler and generated 2,048-item metadata fixture. It measures index construction and 30 mixed filter/sort queries, with full ordered ID and tag witnesses across every pair; each measured query result also equals its same-process warm-up's full Item arrays. It does not open or decode sound files.

Release medians `9a2c6dc → f1ecdaf`: 30 queries 91.36 → 26.54 ms; index construction 22.02 → 33.21 ms. Rebuilding the immutable catalogue costs more, while repeated search is cheaper. Four arrays of integer positions retain at most 65,536 logical bytes for 2,048 rows on the observed 64-bit platform (not RSS); no duplicate media or mutable shared cache. The existing app constructs its catalogue off the main actor. This workload amortizes the measured rebuild overhead across roughly 6 average queries; selective queries and frequent catalogue edits may have different tradeoffs.

## Reproduce the moment analysis performance-only comparison

```sh
CONFIG=release Benchmarks/CorePerformance/run-moment-rank-linux.sh BASE_SHA HEAD_SHA /tmp/angel-rank-new 6
CONFIG=release Benchmarks/CorePerformance/run-motion-compare-linux.sh BASE_SHA HEAD_SHA /tmp/angel-compare-new 6
```

The first runner compiles the complete exact HighlightRanker source per revision, with 3,600 simulated 0.25-second observations per 900-second trace (quiet, periodic two-channel bursts, deterministic mixed/missing observations). It compares ordered peak/start/end/score binary64 bits and evidence across all measurements in strict, sensitive and event-text profiles. The second extracts the exact bounded grayscale comparison function from each revision's VideoEvidence adapter and compiles it independently. It uses 512 generated 160×90 raster pairs per sample at 0%, 25% and 100% identical pairs, and checks all 2,352 geometry/noise/exposure/motion boundary cases with bitwise activity and broad-jump witnesses. This measures the scalar and raster algorithms, not AVFoundation or Vision decoding.

Release `4d30b74 → 56aa2d7`: mixed strict rank 14.55 → 10.45 ms, bursts strict 6.14 → 4.31 ms; all nine ranking workloads and all raster witnesses match. Fully static comparison 19.12 → 9.56 ms; 25% static 41.04 → 37.18 ms; full-motion comparison 52.97 → 49.30 ms (shared-host variability). The native adapter also reuses prior exact-key motion-only measurements when a new full audio/motion scan is requested; in the 900 s 2 Hz path that can avoid 1,800 repeated frame requests. Native OCR still runs fresh; Apple-framework compile, decode timing and device quality await the existing integration qualification. No iPhone speed multiplier is claimed.

## Reproduce the corrected review policy

```sh
CONFIG=release Benchmarks/CorePerformance/run-moment-review-linux.sh BASE_SHA HEAD_SHA /tmp/angel-review-new 6
```

This comparison intentionally permits different outputs across revisions, but every revision's full witness stays identical across all six balanced pairs. The former strict-or-sensitive fallback is tested against the corrected strict-plus-nonoverlapping-sensitive review. Ground truth here is only synthetic: 1,184 pairs of two known measured channel peaks with independently placed quiet observations. The former bucket timestamp gave 456 true positives, 488 true negatives, 120 false positives and 120 misses. The corrected actual measured-peak alignment gives 576 true positives and 608 true negatives, no false positives or misses **on these defined cases only**. A separate mixed-strength case retains the 15 s strict candidate and supplements the 41 s measured moderate candidate; the single-channel control still returns only the 15 s candidate. The existing threshold, cue requirement and strict priority remain.

Release `4d30b74 → 7530f90`, end-to-end rank policy only, 3,600 observations: quiet 12.60 → 9.22 ms, bursts 7.27 → 5.15 ms, mixed 32.70 → 24.03 ms. The mixed-intensity workload costs 6.83 → 10.17 ms because it now performs the supplemental sensitive search when strict candidates leave room. The extra work is disclosed rather than advertised as universal acceleration. Additional actual Swift regressions check partial-bin motion support in both directions and all 178,320 valid exact 840-tick OCR gaps versus 178,320 one-tick-late negatives. The latter boundary check permits only one binary64 rounding ulp. No subjective highlight precision or recall, codec throughput, or physical-device performance is established. Native staged-media correctness remains pending.

## Reading the results

Use medians of repeated runs; retain the raw samples. Host contention, compiler version, thermal/power behavior and fixture scale matter. File bytes, decoded frames, original-media integrity and real production runtime remain separate gates. Do not infer native UI, export, storage, camera, codec or physical iPhone improvements from these core calculations. Add actual physical-device entries only with device, OS, signed build and real input/output proof.
