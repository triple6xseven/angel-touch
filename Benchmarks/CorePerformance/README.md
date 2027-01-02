# Angel Touch core performance ledger

This directory records **measured comparisons**, not estimates of iPhone FPS. Keep the history append-only: each record names the exact before/after commits, toolchain, build configuration, workload and output-equivalence witness.

## Existing measurements

| Date (UTC) | Candidate | Qualification | Record |
|---|---|---|---|
| 2027-01-02 | `ec28f09`, `18df196` | Linux Debug, 729 and 735 tests passed | [Historical Debug measurements](records/20270102-debug.history.json) |
| 2027-01-02 | `18df196` | Linux Release, 5 repeats, exact complete witness match | [Main vs performance core](records/20270102-release-main-vs-perf.json) |
| 2027-01-02 | `35ad4b6` | Linux Release, 5 repeats, exact complete witness match; 737 Swift tests | [Backup validation and memory](records/20270102-release-backup.json) |
| 2027-01-02 | `503913b` | Linux Release, 5 repeats, exact output and decoded PCM; 739 Swift tests | [Verified WAV file streaming](records/20270102-release-media-io.json) |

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

## Reproduce a comparison

From a clean, owned Linux checkout with Swift 6.2.x, Python 3 and Git, fetch the two revisions if they are not already available locally. Run:

```sh
CONFIG=release JOBS=4 Benchmarks/CorePerformance/run-linux.sh BASE_SHA HEAD_SHA /tmp/angel-benchmark-new 5
```

The output path must not exist. The script creates disposable detached worktrees, compiles both exact revisions with the same compiler and mode, uses one deterministic generated fixture and does not edit the checked-out branch. All measurements are offline; there is no user media, network access inside the workload, deployment, or CI job. Use `CONFIG=debug` for explicitly labeled Debug results.

The workload includes:

- 8,192 clips, 512 assets, 128 adjacent transitions near the end of the timeline.
- 1,024 observed rhythm markers in a 256-piece alternating Velocity plan near the integer clock boundary.
- Five minutes of silence, constant tone and synthetic RMS pulse evidence (not music).
- 32 sequences, 32 assets, 3,840 shared caption cues, validation / canonical document encode / decode.
- Portable manifest encode/decode and backup preflight using measured synthetic file lengths; no actual file throughput is claimed.

Each timed operation runs a warm-up (except manifest encode, whose baseline was already initialized), compares repeated outputs with a semantic witness, and records individual milliseconds. The runner compares the full before/after witness byte-for-byte, including exact timing/marker bits and sorted-key project JSON. It refuses to summarize mismatches. Manifest semantics, not unordered JSON keys, are the contract. The output directory retains builds/logs, raw timings, fixture and witnesses; only the compact verified result belongs in this ledger.

## Reproduce verified file streaming

```sh
CONFIG=release JOBS=4 Benchmarks/CorePerformance/run-media-io-linux.sh BASE_SHA HEAD_SHA /tmp/angel-media-io-new 5
```

This separate runner generates an actual 64 MiB PCM WAV file (67,108,910 bytes, 48 kHz mono 16-bit, deterministic diagnostic bytes, no music). It times `WaveInfoTags.copy`, which writes a separate tagged file, synchronizes it and independently verifies every preserved byte. Untimed checks compare the complete output SHA-256 between revisions, decode PCM with Python's WAV reader, check exact format/PCM and confirm the source SHA is unchanged. The recorded Jan 2 run was additionally verified with FFmpeg decoded PCM on all three files; the hash matches the ledger.

Release median: **90.47 → 46.58 ms** for the measured Linux overlay filesystem (five runs, one warm-up; caches and host scheduling uncontrolled). This measures the verified WAV metadata-copy operation, not general import, transcoding, disk bandwidth or physical iPhone performance. The source and outputs are generated test files, not committed assets.

## Reading the results

Use medians of repeated runs; retain the raw samples. Host contention, compiler version, thermal/power behavior and fixture scale matter. File bytes, decoded frames, original-media integrity and real production runtime remain separate gates. Do not infer native UI, export, storage, camera, codec or physical iPhone improvements from these core calculations. Add actual physical-device entries only with device, OS, signed build and real input/output proof.
