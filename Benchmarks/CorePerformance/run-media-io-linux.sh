#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Generated PCM only; no external media, installation, upload or CI.
set -euo pipefail
[[ $# -ge 3 && $# -le 4 ]] || { echo "Usage: $0 BASE HEAD NEW_OUTPUT_DIR [repeats]" >&2; exit 2; }
[[ "$(uname -s)" == Linux ]] || { echo "This runner is qualified on Linux only." >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
base="$(git -C "$repo" rev-parse --verify "$1^{commit}")"
head="$(git -C "$repo" rev-parse --verify "$2^{commit}")"
output="$3"; repeats="${4:-5}"; jobs="${JOBS:-4}"; config="${CONFIG:-release}"
[[ "$repeats" =~ ^([1-9]|1[0-9]|20)$ && "$jobs" =~ ^[1-9][0-9]*$ && "$config" =~ ^(debug|release)$ ]]
mkdir "$output"
output="$(cd "$output" && pwd)"
scratch="$(mktemp -d)"
cleanup() {
  git -C "$repo" worktree remove "$scratch/base" >/dev/null 2>&1 || true
  git -C "$repo" worktree remove "$scratch/head" >/dev/null 2>&1 || true
  rm -rf "$scratch"
}
trap cleanup EXIT
swift --version > "$output/toolchain.txt"
printf 'base=%s\nhead=%s\nconfiguration=%s\nrepeats=%s\njobs=%s\n' "$base" "$head" "$config" "$repeats" "$jobs" > "$output/identity.txt"
{
  printf 'kernel_arch='; uname -sm
  printf 'logical_cpus='; nproc
  if [[ -r /etc/os-release ]]; then grep '^PRETTY_NAME=' /etc/os-release || true; fi
  if [[ -r /proc/cpuinfo ]]; then grep -m1 '^model name' /proc/cpuinfo || true; fi
  printf 'filesystem='; stat -f -c %T "$output"
} > "$output/host.txt"
for label in base head; do
  commit="$base"; [[ "$label" == base ]] || commit="$head"
  git -C "$repo" worktree add --detach "$scratch/$label" "$commit"
  swift build --package-path "$scratch/$label" -c "$config" -j "$jobs" --scratch-path "$scratch/build-$label" >"$output/build-$label.log" 2>&1
  bin="$(swift build --package-path "$scratch/$label" -c "$config" --scratch-path "$scratch/build-$label" --show-bin-path)"
  opt=(); [[ "$config" != release ]] || opt=(-O)
  swiftc "${opt[@]}" -I "$bin/Modules" "$here/media-io.swift" "$bin"/EditingCore.build/*.swift.o -o "$scratch/run-$label"
  mkdir "$output/$label"
done
python3 - "$output/source.wav" <<'PY'
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setparams((1, 2, 48000, 0, "NONE", "not compressed"))
    block = bytes(range(256)) * 1024
    for _ in range(256):
        w.writeframesraw(block)
    w.writeframesraw(b"\x03\x07")  # final partial block, deliberate nonzero bytes
PY
before="$(sha256sum "$output/source.wav" | awk '{print $1}')"
for label in base head; do
  "$scratch/run-$label" "$output/source.wav" "$output/$label" "$output/timings-$label.json" "$repeats"
done
after="$(sha256sum "$output/source.wav" | awk '{print $1}')"
[[ "$before" == "$after" ]]
python3 - "$output" "$repeats" <<'PY'
import hashlib, json, statistics, sys, wave
from pathlib import Path
p = Path(sys.argv[1])
n = int(sys.argv[2])
def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1024*1024), b""):
            h.update(b)
    return h.hexdigest()
def pcm(path):
    h = hashlib.sha256()
    with wave.open(str(path), "rb") as w:
        params = w.getparams()
        for b in iter(lambda: w.readframes(262144), b""):
            h.update(b)
    return (params[:4], h.hexdigest())
src = p/"source.wav"
base, head = [p/k/f"copy-{n:02d}.wav" for k in ("base", "head")]
assert digest(base) == digest(head)
assert pcm(src) == pcm(base) == pcm(head)
a, b = [json.loads((p/f"timings-{k}.json").read_text()) for k in ("base", "head")]
assert len(a) == len(b) == n and min(a+b) > 0
record = dict(line.split("=", 1) for line in (p/"identity.txt").read_text().splitlines())
record.update(toolchain=(p/"toolchain.txt").read_text().strip(), host=(p/"host.txt").read_text().splitlines(),
              unit="milliseconds", fixture="generated mono 48 kHz 16-bit PCM, no music",
              file_bytes=src.stat().st_size, source_sha256=digest(src),
              copied_sha256=digest(base), pcm_sha256=pcm(src)[1],
              source_unchanged=True, exact_output_match=True, exact_pcm_match=True,
              metrics={"wave_tag_verified_copy": {"base_samples_ms": a, "head_samples_ms": b,
                  "base_median_ms": statistics.median(a), "head_median_ms": statistics.median(b)}})
with (p/"result.json").open("x") as f:
    json.dump(record,f,indent=2,sort_keys=True)
    f.write("\n")
print(json.dumps(record,indent=2,sort_keys=True))
PY
