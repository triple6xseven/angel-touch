#!/usr/bin/env bash
# Dedicated Release qualification on the acquired macOS runner. Creates and
# deletes only its own disposable Simulator.
set -euo pipefail
[[ $# -eq 5 ]] || { echo "Usage: $0 output-directory runtime-id device-type-id candidate-build-number debug-seed-app" >&2; exit 2; }
ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$1"; OUT=$(cd "$1" && pwd)
RUNTIME=$2; DEVICE_TYPE=$3; BUILD=$4; SEED_APP=$5
[[ -f "$SEED_APP/AngelTouch" && -f "$SEED_APP/Info.plist" ]] || { echo "Missing DEBUG seed app" >&2; exit 2; }
BUNDLE=io.github.triple6xseven.zxctouch
BASELINE=313d6f22bf30c510c49f671dace7a0929d3ed6ad
[[ "$(uname -s)" == Darwin && "$BUILD" =~ ^[0-9]+$ && "$BUILD" != 297 ]] || { echo 'macOS and a distinct numeric candidate build are required.' >&2; exit 2; }
[[ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ]] || { echo 'Candidate tracked source is dirty.' >&2; exit 2; }
# Shallow CI callers must explicitly fetch the pinned source before invoking.
# No network or substitute baseline is selected by this script.
git -C "$ROOT" cat-file -e "$BASELINE^{commit}" || { echo "Pinned Build297 source is not available; fetch $BASELINE first." >&2; exit 2; }
[[ ! -e "$OUT/upgrade-before.json" && ! -e "$OUT/Angel-native-upgrade.xcresult" ]]
SCRATCH=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/angel-upgrade.XXXXXX")
DEVICE=""
cleanup() {
  local status=$?
  if [[ -n "$DEVICE" ]]; then
    if [[ "$status" -ne 0 ]]; then
      xcrun simctl io "$DEVICE" screenshot "$OUT/upgrade-failure.png" >/dev/null 2>&1 || true
      xcrun simctl spawn "$DEVICE" log show --last 3m --predicate 'process == "AngelTouch"' > "$OUT/upgrade-failure.log" 2>&1 || true
    fi
    xcrun simctl shutdown "$DEVICE" >/dev/null 2>&1 || true
    xcrun simctl delete "$DEVICE" >/dev/null 2>&1 || true
  fi
  rm -rf "$SCRATCH"
  return "$status"
}
trap cleanup EXIT
mkdir "$SCRATCH/baseline"
git -C "$ROOT" archive "$BASELINE" | tar -xf - -C "$SCRATCH/baseline"
(
  cd "$SCRATCH/baseline"
  # Reuse the already verified archive on this runner, but independently
  # enforce the archived baseline generator's own pinned digest.
  if [[ -n "${RUNNER_TEMP:-}" ]]; then
    baseline_pin=$(sed -n 's/^digest=//p' scripts/generate-xcode-project.sh)
    candidate_pin=$(sed -n 's/^digest=//p' "$ROOT/scripts/generate-xcode-project.sh")
    baseline_version=$(sed -n 's/^version=//p' scripts/generate-xcode-project.sh)
    candidate_version=$(sed -n 's/^version=//p' "$ROOT/scripts/generate-xcode-project.sh")
    [[ "$baseline_pin" =~ ^[0-9a-f]{64}$ && "$baseline_pin" == "$candidate_pin" &&
       "$baseline_version" == "$candidate_version" ]]
    archive="$RUNNER_TEMP/angel-xcodegen-$baseline_version-$baseline_pin.zip"
    bash "$ROOT/scripts/generate-xcode-project.sh"
    bash scripts/generate-xcode-project.sh --verify-only "$archive"
  else
    bash scripts/generate-xcode-project.sh
  fi
  xcodebuild -project AngelTouch.xcodeproj -scheme AngelTouch -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$SCRATCH/old-build" \
    CURRENT_PROJECT_VERSION=297 ENABLE_DEBUG_DYLIB=NO CODE_SIGNING_ALLOWED=NO build
) 2>&1 | tee "$OUT/upgrade-baseline-build.log"
OLD="$SCRATCH/old-build/Build/Products/Debug-iphonesimulator/AngelTouch.app"
test -f "$OLD/AngelTouch"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$OLD/Info.plist")" == "$BUNDLE" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$OLD/Info.plist")" == 297 ]]
printf 'rebuilt-simulator-baseline=%s\ncandidate-source=%s\ncandidate-tree=%s\nruntime=%s\ncandidate-configuration=Release\n' \
  "$BASELINE" "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse HEAD^{tree})" "$RUNTIME" > "$OUT/upgrade-build-identity.txt"
DEVICE=$(xcrun simctl create "Angel Touch Upgrade CI ${RANDOM}" "$DEVICE_TYPE" "$RUNTIME")
xcrun simctl boot "$DEVICE"
xcrun simctl bootstatus "$DEVICE" -b
# Build the app and its specific test runner once. Do not let the test
# invocation rebuild an app after the in-place installation boundary.
cd "$ROOT"
bash scripts/generate-xcode-project.sh
UI_DERIVED_DATA="$SCRATCH/candidate-build"
xcodebuild -project AngelTouch.xcodeproj -scheme AngelTouchUpgrade -configuration Release \
  -destination "id=$DEVICE" -derivedDataPath "$UI_DERIVED_DATA" \
  CURRENT_PROJECT_VERSION="$BUILD" SWIFT_OPTIMIZATION_LEVEL=-O ENABLE_DEBUG_DYLIB=NO CODE_SIGNING_ALLOWED=NO \
  -showBuildSettings -json > "$SCRATCH/release-build-settings.json"
python3 "$ROOT/scripts/verify_upgrade_fixtures.py" release-settings "$SCRATCH/release-build-settings.json" "$OUT/upgrade-release-settings.json"
xcodebuild -project AngelTouch.xcodeproj -scheme AngelTouchUpgrade -configuration Release \
  -destination "id=$DEVICE" -derivedDataPath "$UI_DERIVED_DATA" \
  CURRENT_PROJECT_VERSION="$BUILD" SWIFT_OPTIMIZATION_LEVEL=-O ENABLE_DEBUG_DYLIB=NO CODE_SIGNING_ALLOWED=NO build-for-testing \
  2>&1 | tee "$OUT/upgrade-candidate-build.log"
PRODUCTS="$UI_DERIVED_DATA/Build/Products"
APP="$PRODUCTS/Release-iphonesimulator/AngelTouch.app"
[[ -f "$APP/AngelTouch" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")" == "$BUNDLE" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Info.plist")" == "$BUILD" ]]
XCTESTRUN=$(python3 "$ROOT/scripts/verify_upgrade_fixtures.py" test-product "$PRODUCTS" "$APP")
hash_executable() { shasum -a 256 "$1/AngelTouch" | awk '{print $1}'; }
CANDIDATE_HASH=$(hash_executable "$APP")
OLD_HASH=$(hash_executable "$OLD")
[[ "$CANDIDATE_HASH" != "$OLD_HASH" ]]
printf 'baseline-executable=%s\ncandidate-executable=%s\ncandidate-build=%s\n' \
  "$OLD_HASH" "$CANDIDATE_HASH" "$BUILD" >> "$OUT/upgrade-build-identity.txt"
verify_installed() {
  local phase=$1 expected=$2 installed actual
  installed=$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" app)
  actual=$(hash_executable "$installed")
  [[ "$actual" == "$expected" ]] || { echo "Executable mismatch at $phase" >&2; exit 1; }
  printf '%s=%s\n' "$phase" "$actual" >> "$OUT/upgrade-build-identity.txt"
}
# Populate Photos on the fresh VM using the current disposable DEBUG app.
# Remove this seed app BEFORE the old project is created: the subsequent
# baseline-to-Release installation never uninstalls or erases anything.
xcrun simctl install "$DEVICE" "$SEED_APP"
SEED_DATA=$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data)
xcrun simctl launch "$DEVICE" "$BUNDLE" --angel-picker-seed
python3 - "$SEED_DATA/tmp/angel-picker-seed/ready" <<'PY'
import pathlib, sys, time
p=pathlib.Path(sys.argv[1])
for _ in range(180):
    if p.is_file() and p.read_text()=='ready': sys.exit(0)
    time.sleep(1)
sys.exit('DEBUG photo seed failed')
PY
xcrun simctl addmedia "$DEVICE" "$SEED_DATA/tmp/angel-picker-seed/QA-no-border.png"
xcrun simctl addmedia "$DEVICE" "$SEED_DATA/tmp/angel-picker-seed/QA-motion.mov"
xcrun simctl terminate "$DEVICE" "$BUNDLE"
xcrun simctl uninstall "$DEVICE" "$BUNDLE"
xcrun simctl install "$DEVICE" "$OLD"
verify_installed baseline-installed "$OLD_HASH"
DATA=$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data)
wait_count() {
  python3 - "$DATA" "$1" <<'PY'
import pathlib, sys, time
root = pathlib.Path(sys.argv[1]) / 'Library' / 'Application Support' / 'ZXCWorkspace'
expected = int(sys.argv[2])
for _ in range(180):
    found = list(root.glob('draft-*.json'))
    if len(found) == expected and all(p.stat().st_size > 0 for p in found):
        sys.exit(0)
    if len(found) > expected:
        sys.exit('Unexpected extra baseline drafts')
    time.sleep(1)
sys.exit('Old app did not persist its fixture')
PY
}
# These two existing Build297 debug routes use its native importer and save
# routines to write real photo/video projects, not files fabricated by the new app.
xcrun simctl launch "$DEVICE" "$BUNDLE" --angel-activity-dock-ui-test
wait_count 1
xcrun simctl terminate "$DEVICE" "$BUNDLE"
xcrun simctl launch "$DEVICE" "$BUNDLE" --angel-gesture-ui-test
wait_count 2
xcrun simctl terminate "$DEVICE" "$BUNDLE"
# The OS may assign a different physical container directory when updating.
# Stamp the already-populated old container exactly once. No part of the
# harness copies this random marker or any project data to the new path.
python3 - "$DATA" <<'PYMARKER'
import pathlib, secrets, sys
marker = pathlib.Path(sys.argv[1]) / "Library" / "Application Support" / "AngelUpgradeContinuity.bin"
with marker.open("xb") as stream:
    stream.write(secrets.token_bytes(32))
PYMARKER
python3 "$ROOT/scripts/verify_upgrade_fixtures.py" capture "$DATA" "$OUT/upgrade-before.json"
# This is the actual installation boundary: no uninstall, erase or container copy.
xcrun simctl install "$DEVICE" "$APP"
verify_installed candidate-installed "$CANDIDATE_HASH"
# Resolve the authoritative app container again; get_app_container can
# briefly return a path removed during installation. A changed UUID alone
# is not evidence of data loss. Require continuity of the pre-install
# random marker AND exact old draft/source bytes on the same Simulator.
resolve_current_data() {
  local current prior="" attempt
  for ((attempt=0; attempt<90; attempt++)); do
    current=$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data 2>/dev/null) || current=""
    if [[ -n "$current" && -d "$current" && -f "$current/Library/Application Support/AngelUpgradeContinuity.bin" ]]; then
      if [[ "$current" == "$prior" ]]; then printf '%s\n' "$current"; return 0; fi
      prior="$current"
    else
      prior=""
    fi
    sleep 1
  done
  echo "Current app container did not retain the pre-install continuity marker." >&2
  return 1
}
# Normal launch prompts CoreSimulator to finish any pending container
# migration. It uses no test or debug arguments; bytes are checked after it.
xcrun simctl launch "$DEVICE" "$BUNDLE"
DATA=$(resolve_current_data)
xcrun simctl terminate "$DEVICE" "$BUNDLE"
python3 "$ROOT/scripts/verify_upgrade_fixtures.py" verify "$DATA" "$OUT/upgrade-before.json" > "$OUT/upgrade-after-install.json"
verify_installed candidate-before-tests "$CANDIDATE_HASH"
xcodebuild -xctestrun "$XCTESTRUN" \
  -destination "id=$DEVICE" \
  -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
  -resultBundlePath "$OUT/Angel-native-upgrade.xcresult" \
  -only-testing:AngelTouchUpgradeUITests/UpgradePlaybackTests/testNativeInPlaceUpgradeOldProjectsAndFreshImport \
  test-without-building 2>&1 | tee "$OUT/Angel-native-upgrade.log"
verify_installed candidate-after-tests "$CANDIDATE_HASH"
grep -E 'testNativeInPlaceUpgradeOldProjectsAndFreshImport.*passed' "$OUT/Angel-native-upgrade.log"
DATA=$(resolve_current_data)
python3 "$ROOT/scripts/verify_upgrade_fixtures.py" verify "$DATA" "$OUT/upgrade-before.json" > "$OUT/upgrade-after-open.json"
python3 "$ROOT/scripts/verify_upgrade_fixtures.py" receipt "$DATA" "$OUT/upgrade-before.json" \
  --log "$OUT/Angel-native-upgrade.log" --identity "$OUT/upgrade-build-identity.txt" > "$OUT/upgrade-receipt.json"
