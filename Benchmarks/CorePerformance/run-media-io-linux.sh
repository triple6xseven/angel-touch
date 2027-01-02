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
python3 "$here/paired.py" wav "$output" "$scratch/run-base" "$scratch/run-head" "$repeats"
cat "$output/result.json"
