#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
[[ $# -ge 3 && $# -le 4 ]] || { echo "Usage: $0 BASE HEAD NEW_OUTPUT_DIR [repeats]" >&2; exit 2; }
[[ "$(uname -s)" == Linux ]]
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
base="$(git -C "$repo" rev-parse --verify "$1^{commit}")"
head="$(git -C "$repo" rev-parse --verify "$2^{commit}")"
output="$3"; repeats="${4:-6}"; config="${CONFIG:-release}"
[[ "$repeats" =~ ^([1-9]|1[0-9]|20)$ && "$config" =~ ^(debug|release)$ ]]
mkdir "$output"
output="$(cd "$output" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
swift --version > "$output/toolchain.txt"
printf 'base=%s\nhead=%s\nconfiguration=%s\nrepeats=%s\n' "$base" "$head" "$config" "$repeats" > "$output/identity.txt"
{
  printf 'kernel_arch='; uname -sm
  printf 'logical_cpus='; nproc
  if [[ -r /etc/os-release ]]; then grep '^PRETTY_NAME=' /etc/os-release || true; fi
  if [[ -r /proc/cpuinfo ]]; then grep -m1 '^model name' /proc/cpuinfo || true; fi
} > "$output/host.txt"
for label in base head; do
  commit="$base"; [[ "$label" == base ]] || commit="$head"
  mkdir "$scratch/$label"
  git -C "$repo" show "$commit:App/VideoEvidence.swift" > "$scratch/source-$label.swift"
  python3 "$here/extract-motion-compare.py" "$scratch/source-$label.swift" "$scratch/$label/compare.swift"
  cp "$here/motion-compare.swift" "$scratch/$label/main.swift"
  opt=(); [[ "$config" != release ]] || opt=(-O)
  swiftc "${opt[@]}" "$scratch/$label/"*.swift -o "$scratch/run-$label"
done
printf '[0,25,100]\n' > "$output/fixture.json"
python3 "$here/paired.py" core "$output" "$scratch/run-base" "$scratch/run-head" "$repeats"
python3 "$here/summarize.py" "$output"
