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
  for source in HighlightRanker; do
    git -C "$repo" show "$commit:Sources/EditingCore/$source.swift" > "$scratch/$label/$source.swift"
  done
  cp "$here/moment-review.swift" "$scratch/$label/main.swift"
  opt=(); [[ "$config" != release ]] || opt=(-O)
  flags=(); [[ "$label" != head ]] || flags=(-D CANDIDATE)
  swiftc "${opt[@]}" "${flags[@]}" "$scratch/$label/"*.swift -o "$scratch/run-$label"
done
python3 - "$output/fixture.json" <<'PYFIX'
import json,sys,random
r=random.Random(38491)
quiet=[dict(time=i*.25,a=.20,m=.30,e=None) for i in range(3600)]
bursts=[dict(time=i*.25,a=.95 if i%193<4 else .20,m=.91 if i%193<4 else .30,
             e=.85 if i%193==1 else None) for i in range(3600)]
mixed=[dict(time=i*.25,a=r.random() if i%9 else None,m=r.random() if i%13 else None,
            e=r.random() if i%17==0 else None) for i in range(3600)]
intensity=[dict(time=i*.25,a=(1 if i%241==60 else .10 if i%241==164 else .04),
                m=(1 if i%241==60 else .20 if i%241==164 else .08),e=None) for i in range(3600)]
with open(sys.argv[1],"x") as f:json.dump(dict(quiet=quiet,bursts=bursts,mixed=mixed,intensity=intensity),f,sort_keys=True)
PYFIX
python3 "$here/paired-quality.py" "$output" "$scratch/run-base" "$scratch/run-head" "$repeats"
