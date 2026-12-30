#!/usr/bin/env bash
# Run only on a disposable authorized macOS CI checkout, once the shared
# native queue permits. Compile the exact proposed host, run the real UI tests
# with the existing test scheme, retain actual XCResult screenshot attachments.
set -euo pipefail

[[ $# -eq 1 ]] || { echo "Usage: $0 /absolute/path/to/artifacts" >&2; exit 2; }
OUT="$1"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || { echo 'Expected clean disposable checkout'; exit 2; }
ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"
PATCH=Qualification/VisionInterface/host-integration-review.patch
FIXTURE=AppUITests/VisionInterfaceTests.swift
[[ ! -e "$FIXTURE" ]]
git apply --check "$PATCH"
# Existing host source remains uncommitted; never publish this checkout.
DEVICE=""
cleanup() {
  local result=$?
  if [[ -n "$DEVICE" ]]; then
    xcrun simctl shutdown "$DEVICE" >/dev/null 2>&1 || true
    xcrun simctl delete "$DEVICE" >/dev/null 2>&1 || true
  fi
  rm -f "$FIXTURE"
  git restore -- App/ZXCApp.swift App/EditorTheme.swift App/EditorView.swift App/ColorGradePanel.swift App/CaptionReview.swift App/RegionEditor.swift
  git diff --exit-code || result=1
  exit "$result"
}
trap cleanup EXIT
git apply "$PATCH"
cp Qualification/VisionInterface/VisionInterfaceTests.swift "$FIXTURE"
git rev-parse HEAD > "$OUT/vision-source.txt"
xcodegen generate
xcodebuild -project AngelTouch.xcodeproj -scheme AngelTouch -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$OUT/release-build" \
  CODE_SIGNING_ALLOWED=NO build 2>&1 | tee "$OUT/vision-release-compile.log"
selection=$(xcrun simctl list devices available --json | python3 -c '
import json, re, sys
choices=[]
for runtime, devices in json.load(sys.stdin)["devices"].items():
    m=re.search(r"\.iOS-(\d+(?:-\d+)*)$",runtime)
    if not m: continue
    ver=tuple(map(int,m.group(1).split("-")))
    if ver<(18,): continue
    for d in devices:
        if d.get("isAvailable") and d.get("name","").startswith("iPhone") and d.get("deviceTypeIdentifier"):
            name=d["name"]
            preference={"iPhone XS Max":7,"iPhone 14 Plus":6,"iPhone 16":5,"iPhone SE (3rd generation)":4}.get(name,0)
            choices.append((ver,preference,name,runtime,d["deviceTypeIdentifier"]))
if not choices: sys.exit("No iOS 18+ iPhone template")
_,_,_,runtime,kind=max(choices)
print(runtime,kind)
')
read -r RUNTIME DEVICE_TYPE <<< "$selection"
DEVICE=$(xcrun simctl create "Angel Vision Review ${RANDOM}" "$DEVICE_TYPE" "$RUNTIME")
xcrun simctl boot "$DEVICE"
xcrun simctl bootstatus "$DEVICE" -b
printf '%s\n' "$RUNTIME" "$DEVICE_TYPE" > "$OUT/vision-runtime.txt"
xcodebuild -project AngelTouch.xcodeproj -scheme AngelTouchGestures \
  -configuration Debug -destination "id=$DEVICE" -derivedDataPath "$OUT/ui-build" \
  -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
  -only-testing:AngelTouchUITests/VisionInterfaceTests \
  -resultBundlePath "$OUT/Angel-Vision-UI.xcresult" CODE_SIGNING_ALLOWED=NO test \
  2>&1 | tee "$OUT/vision-ui-tests.log"
grep -Ei 'testNativeVisionSwitchPreservesTrimUndoAndOG.*passed' "$OUT/vision-ui-tests.log"
grep -Ei 'testNativeVisionSequenceSwitchKeepsIndependentUndo.*passed' "$OUT/vision-ui-tests.log"
grep -Ei 'testNativeVisionSixSurfaceCaptures.*passed' "$OUT/vision-ui-tests.log"
