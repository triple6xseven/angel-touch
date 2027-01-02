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
  for source in SoundShelf SoundShelfSearch; do
    git -C "$repo" show "$commit:Sources/EditingCore/$source.swift" > "$scratch/$label/$source.swift"
  done
  cp "$here/sound-shelf.swift" "$scratch/$label/main.swift"
  opt=(); [[ "$config" != release ]] || opt=(-O)
  swiftc "${opt[@]}" "$scratch/$label/"*.swift -o "$scratch/run-$label"
done
python3 - "$output/fixture.json" <<'PY'
import json,sys
with open(sys.argv[1],"x") as f:
    json.dump([dict(title=["Beat","Café","Rush","Street","Осень","BEAT"][i%6]+f" {i%40}",
                    suffix=["wav","m4a"][i%2],tags=[["rain","FOLEY"],["night","Café"],["Night"],["rain","night"]][i%4],
                    favorite=i%3==0,seconds=float(i%60+1),bytes=25000+i%31,date=float(i%8))
               for i in range(2048)],f,sort_keys=True,ensure_ascii=False)
PY
python3 "$here/paired.py" core "$output" "$scratch/run-base" "$scratch/run-head" "$repeats"
python3 "$here/summarize.py" "$output"
