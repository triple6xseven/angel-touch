#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Run only on an owned Linux checkout; no CI, install, upload or media access.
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
# Record only performance-relevant host attributes, not hostnames or paths.
{
  printf 'kernel_arch='; uname -sm
  printf 'logical_cpus='; nproc
  if [[ -r /etc/os-release ]]; then grep '^PRETTY_NAME=' /etc/os-release || true; fi
  if [[ -r /proc/cpuinfo ]]; then grep -m1 '^model name' /proc/cpuinfo || true; fi
} > "$output/host.txt"
printf 'base=%s\nhead=%s\nconfiguration=%s\nrepeats=%s\njobs=%s\n' "$base" "$head" "$config" "$repeats" "$jobs" > "$output/identity.txt"
for label in base head; do
  commit="$base"; [[ "$label" == base ]] || commit="$head"
  git -C "$repo" worktree add --detach "$scratch/$label" "$commit"
  swift build --package-path "$scratch/$label" -c "$config" -j "$jobs" --scratch-path "$scratch/build-$label" >"$output/build-$label.log" 2>&1
  bin="$(swift build --package-path "$scratch/$label" -c "$config" --scratch-path "$scratch/build-$label" --show-bin-path)"
  opt=(); [[ "$config" != release ]] || opt=(-O)
  swiftc "${opt[@]}" -I "$bin/Modules" "$here/main.swift" "$bin"/EditingCore.build/*.swift.o -o "$scratch/run-$label"
done
"$scratch/run-base" make "$output/fixture.json"
for label in base head; do
  "$scratch/run-$label" check "$output/fixture.json" "$output/timings-$label.json" "$output/witness-$label.json" "$repeats"
done
cmp "$output/witness-base.json" "$output/witness-head.json"
sha256sum "$output/fixture.json" "$output/witness-base.json" "$output/witness-head.json" > "$output/checksums.txt"
python3 "$here/summarize.py" "$output"
