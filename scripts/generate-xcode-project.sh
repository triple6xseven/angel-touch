#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# XcodeGen 2.49.1 upstream universal macOS binary, verified against the
# digest published at https://github.com/yonaskolb/XcodeGen/releases/tag/2.49.1.
# Avoid a fresh Homebrew source build (and all its dependency clones) on every
# native CI run. Any archive mismatch is a hard failure, never a fallback.
set -euo pipefail

version=2.49.1
digest=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
verify_archive() {
  printf '%s  %s\n' "$digest" "$1" | shasum -a 256 -c -
  unzip -tq "$1"
}

if [[ "${1:-}" == "--verify-only" && $# -eq 2 ]]; then
  verify_archive "$2"
  exit 0
fi
[[ $# -eq 0 ]] || { echo "Usage: $0 [--verify-only archive]" >&2; exit 2; }
[[ "$(uname -s)" == Darwin ]] || { echo "Native XcodeGen requires macOS." >&2; exit 1; }

scratch=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/angel-xcodegen.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
archive="$scratch/xcodegen.zip"
curl -fsSL --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 120 \
  "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip" -o "$archive"
verify_archive "$archive"
unzip -q "$archive" -d "$scratch"
binary="$scratch/xcodegen/bin/xcodegen"
test -x "$binary"
test -d "$scratch/xcodegen/share/xcodegen/SettingPresets"
lipo "$binary" -verify_arch "$(uname -m)"
actual=$("$binary" --version)
printf '%s\n' "$actual"
[[ "$actual" == "Version: $version" || "$actual" == "$version" ]] || {
  echo "Unexpected XcodeGen version." >&2
  exit 1
}
"$binary" generate
