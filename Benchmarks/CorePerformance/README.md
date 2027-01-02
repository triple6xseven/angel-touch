# Angel Touch core performance ledger

This directory records **measured comparisons**, not estimates of iPhone FPS. Keep the history append-only: each record names the exact before/after commits, toolchain, build configuration, workload and output-equivalence witness.

## Existing measurements

| Date (UTC) | Candidate | Qualification | Record |
|---|---|---|---|
| 2027-01-02 | `ec28f09`, `18df196` | Linux Debug, 729 and 735 tests passed | [Historical Debug measurements](records/20270102-debug.history.json) |
| 2027-01-02 | `18df196` | Linux Release, 5 repeats, exact complete witness match | [Main vs performance core](records/20270102-release-main-vs-perf.json) |

The historical first comparison was a one-shot, source-derived baseline inside a Swift host executable. The second performed five runs of each separately compiled revision. Do not mix Debug and Release timings or compare them to Simulator or physical-device performance. The log digests are receipts from those runs; the old logs are not included here.

Release medians from main to `18df196` (ms, same fixture/compiler):

| Workload | Main | Candidate |
|---|---:|---:|
| Transition pruning | 1,512.89 | 1.68 |
| Velocity guide | 0.576 | 0.006 |
| Document decoding | 347.67 | 28.15 |
| Document encoding | 364.72 | 25.28 |
| Backup preflight (synthetic metadata) | 1,090.49 | 66.93 |

These are synthetic stress workloads, not general app speedups.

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

## Reading the results

Use medians of repeated runs; retain the raw samples. Host contention, compiler version, thermal/power behavior and fixture scale matter. File bytes, decoded frames, original-media integrity and real production runtime remain separate gates. Do not infer native UI, export, storage, camera, codec or physical iPhone improvements from these core calculations. Add actual physical-device entries only with device, OS, signed build and real input/output proof.
