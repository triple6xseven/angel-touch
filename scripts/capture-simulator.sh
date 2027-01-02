#!/usr/bin/env bash
# Real simulator smoke/screenshot capture. Uses a newly created disposable iPhone,
# never an existing device or personal Photos media. Requires Xcode and python3.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 /path/to/AngelTouch.app /path/to/artifacts" >&2
  exit 2
fi
APP="$1"
OUT="$2"
[[ -f "$APP/Info.plist" && -f "$APP/AngelTouch" ]] || { echo "Missing built simulator app" >&2; exit 2; }
mkdir -p "$OUT"
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")

# Prefer an installed iOS 18 runtime for the supported-device regression
# checks. Otherwise use the newest installed compatible runtime. Use the existing definitions only as a template for a fresh VM.
selection=$(xcrun simctl list devices available --json | python3 -c '
import json, re, sys
choices = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    m = re.search(r"\.iOS-(\d+(?:-\d+)*)$", runtime)
    if not m:
        continue
    ver = tuple(map(int, m.group(1).split("-")))
    if ver < (18,):
        continue
    for dev in devices:
        name, kind = dev.get("name", ""), dev.get("deviceTypeIdentifier", "")
        if dev.get("isAvailable") and name.startswith("iPhone") and kind:
            preference = {"iPhone 16": 5, "iPhone 17": 5, "iPhone 16 Pro": 4, "iPhone 17 Pro": 4}.get(name, 0)
            choices.append((ver, preference, name, runtime, kind))
if not choices:
    sys.exit("No available iPhone template for iOS 18+ simulator; install a compatible runtime in Xcode.")
ios18 = [entry for entry in choices if entry[0][0] == 18]
_, _, _, runtime, kind = max(ios18 or choices)
print(runtime, kind)
')
read -r RUNTIME DEVICE_TYPE <<< "$selection"
[[ -n "$RUNTIME" && -n "$DEVICE_TYPE" ]] || exit 2
DEVICE=$(xcrun simctl create "Angel Touch CI ${RANDOM}" "$DEVICE_TYPE" "$RUNTIME")
cleanup() {
  local status=$?
  # Preserve bounded, synthetic-only failure evidence before deleting the VM.
  # Never turn an absent/failed receipt into a passing job.
  if [[ "$status" -ne 0 && -n "${DATA:-}" ]]; then
    if [[ -s "$DATA/tmp/zxc-smoke-stage" ]]; then
      cp "$DATA/tmp/zxc-smoke-stage" "$OUT/ZXC-smoke-stage.txt" || true
    fi
    python3 - "$DEVICE" "${PID:-0}" "$OUT" <<'PYDIAG' || true
import json, pathlib, shutil, subprocess, sys, time
udid, pid, out = sys.argv[1:]
out = pathlib.Path(out)
# The disposable simulator contains only our fixture. Match the precise app PID.
for attempt in range(3):
    found = False
    for p in pathlib.Path.home().joinpath("Library/Logs/DiagnosticReports").glob("AngelTouch*.ips"):
        try:
            if p.stat().st_size > 2_000_000 or time.time() - p.stat().st_mtime > 900:
                continue
            lines = p.read_text(errors="replace").splitlines()
            body = json.loads("\n".join(lines[1:]))
            if int(body.get("pid", -1)) == int(pid):
                shutil.copyfile(p, out / "ZXC-crash.ips")
                found = True
                break
        except (OSError, ValueError, TypeError):
            continue
    if found:
        break
    time.sleep(2)
try:
    log = subprocess.run(["xcrun", "simctl", "spawn", udid, "log", "show", "--last", "4m",
                          "--style", "compact", "--predicate", 'process == "AngelTouch"'],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20, check=False)
    (out / "ZXC-native-log.txt").write_bytes(log.stdout[-150_000:])
except (OSError, subprocess.TimeoutExpired):
    pass
PYDIAG
  fi
  # This UDID belongs only to the simulator created above.
  xcrun simctl shutdown "$DEVICE" >/dev/null 2>&1 || true
  xcrun simctl delete "$DEVICE" >/dev/null 2>&1 || true
}
trap cleanup EXIT
printf '%s\n' "Simulator runtime: $RUNTIME" "Device type: $DEVICE_TYPE"
xcrun simctl boot "$DEVICE"
xcrun simctl bootstatus "$DEVICE" -b
xcrun simctl install "$DEVICE" "$APP"
xcrun simctl status_bar "$DEVICE" override --time '9:41' --dataNetwork wifi \
  --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 \
  --batteryState discharging --batteryLevel 100 || true
launch() {
  local result started=$SECONDS
  printf 'Simulator launch at %ss: %s\n' "$started" "$*" >&2
  case "${1:-}" in
    ""|--angel-startup-private|--angel-startup-resume|--angel-startup-interrupted|--angel-picker-seed|--angel-fast-crop-home-demo|--angel-markup-demo|--angel-home-demo|--angel-export-studio-smoke)
      result=$(xcrun simctl launch "$DEVICE" "$BUNDLE_ID" "$@")
      ;;
    *)
      result=$(xcrun simctl launch "$DEVICE" "$BUNDLE_ID" --angel-use-demo-workspace "$@")
      ;;
  esac
  echo "$result"
  printf 'Simulator launched in %ss\n' "$((SECONDS-started))" >&2
  PID=$(printf '%s\n' "$result" | awk -F ': ' -v id="$BUNDLE_ID" '$1 == id {print $2}')
  [[ "$PID" =~ ^[0-9]+$ ]] || { echo "simctl did not report an app PID" >&2; exit 1; }
}
assert_alive() {
  kill -0 "$PID" 2>/dev/null || { echo "Simulator app exited (PID $PID)" >&2; exit 1; }
}
wait_file() {
  local f="$1" seconds="$2" i started=$SECONDS
  for ((i=0; i<seconds; i++)); do
    assert_alive
    if [[ -s "$f" ]]; then
      printf 'Ready after %ss: %s\n' "$((SECONDS-started))" "${f##*/}"
      return 0
    fi
    if (( i > 0 && i % 60 == 0 )) && [[ "${f##*/}" == "ZXC-highlight-receipt.json" && -s "$DATA/tmp/zxc-smoke-stage" ]]; then
      printf 'Native highlight suite still running (%ss): ' "$i"
      cat "$DATA/tmp/zxc-smoke-stage"; printf '\n'
    fi
    sleep 1
  done
  echo "No readiness/receipt file after ${seconds}s: ${f##*/}" >&2
  return 1
}
screenshot() {
  local path="$1" started=$SECONDS
  assert_alive
  printf 'Capturing at %ss: %s\n' "$started" "${path##*/}"
  python3 - "$DEVICE" "$path" <<'PYSCREEN'
import subprocess, sys
try:
    subprocess.run(["xcrun", "simctl", "io", sys.argv[1], "screenshot", sys.argv[2]],
                   check=True, timeout=90)
except subprocess.TimeoutExpired:
    sys.exit("Simulator screenshot exceeded 90 seconds: " + sys.argv[2])
PYSCREEN
  printf 'Captured in %ss: %s\n' "$((SECONDS-started))" "${path##*/}"
  assert_alive
  [[ -s "$path" ]] || return 1
  file -b "$path" | grep -q '^PNG image data,'
  # Capture the actual device-size PNG. Avoid accidental unbounded artifacts.
  local size
  size=$(stat -f '%z' "$path")
  [[ "$size" -le 16000000 ]] || { echo 'Screenshot exceeds the 16 MB limit' >&2; rm -f "$path"; return 1; }
}

# The mounted suites share the seeded disposable Photos library, but must
# not share a long-running SpringBoard/AX service after native render stress.
# Restarting this exact CI-created simulator preserves its app and Photos data.
reboot_for_mounted_suite() {
  local suite="$1"
  printf '%s\n' "Restarting disposable simulator before $suite"
  xcrun simctl shutdown "$DEVICE" || return 1
  xcrun simctl boot "$DEVICE" || return 1
  xcrun simctl bootstatus "$DEVICE" -b || return 1
}

retain_mounted_failure() {
  local suite="$1" status="$2"
  [[ "$status" -ne 0 ]] || return 0
  # Capture the current suite's failure state before any reboot. The
  # diagnostic command has a hard time/size bound and cannot change verdict.
  python3 - "$DEVICE" "$OUT" "$suite" <<'PYMOUNTED' || true
import pathlib, subprocess, sys
device, output, suite = sys.argv[1:]
out = pathlib.Path(output)
try:
    log = subprocess.run(["xcrun", "simctl", "spawn", device, "log", "show",
                          "--last", "5m", "--style", "compact", "--predicate",
                          'process == "AngelTouch" OR process == "SpringBoard" OR process CONTAINS[c] "PhotosUI" OR process CONTAINS[c] "accessibility"'],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=30, check=False)
    (out / ("Angel-mounted-" + suite + "-failure.log")).write_bytes(log.stdout[-250_000:])
except (OSError, subprocess.TimeoutExpired):
    pass
PYMOUNTED
}

run_mounted_gestures() {
  # Exercise real XCUIAutomation gestures on the same disposable simulator;
  # retain the native test result and fail rather than treating a screen capture
  # or a pure model call as evidence of touch arbitration.
  UI_DERIVED_DATA=$(cd "$(dirname "$APP")/../../.." && pwd) || return 1
  # Separate the remote Photos picker and playlist from the long gesture
  # process. Their retained results remain mandatory; no rerun masks a failure.
  local picker_status=0 gestures_status=0 playlist_status=0
  reboot_for_mounted_suite picker || return 1
  xcodebuild -project AngelTouch.xcodeproj -scheme AngelTouchGestures \
    -configuration Debug -destination "id=$DEVICE" \
    -derivedDataPath "$UI_DERIVED_DATA" \
    -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
    -only-testing:AngelTouchUITests/PickerStabilizationTests \
    -resultBundlePath "$OUT/Angel-native-picker-tests.xcresult" \
    CODE_SIGNING_ALLOWED=NO test 2>&1 | tee "$OUT/Angel-native-gesture-tests.log" || picker_status=$?
  retain_mounted_failure picker "$picker_status"
  reboot_for_mounted_suite playlist || return 1
  xcodebuild -project AngelTouch.xcodeproj -scheme AngelTouchGestures \
    -configuration Debug -destination "id=$DEVICE" \
    -derivedDataPath "$UI_DERIVED_DATA" \
    -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
    -only-testing:AngelTouchUITests/PlaylistBulkTests \
    -resultBundlePath "$OUT/Angel-native-playlist-tests.xcresult" \
    CODE_SIGNING_ALLOWED=NO test 2>&1 | tee -a "$OUT/Angel-native-gesture-tests.log" || playlist_status=$?
  retain_mounted_failure playlist "$playlist_status"
  reboot_for_mounted_suite gestures || return 1
  xcodebuild -project AngelTouch.xcodeproj -scheme AngelTouchGestures \
    -configuration Debug -destination "id=$DEVICE" \
    -derivedDataPath "$UI_DERIVED_DATA" \
    -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
    -skip-testing:AngelTouchUITests/PickerStabilizationTests \
    -skip-testing:AngelTouchUITests/PlaylistBulkTests \
    -resultBundlePath "$OUT/Angel-native-gesture-tests.xcresult" \
    CODE_SIGNING_ALLOWED=NO test 2>&1 | tee -a "$OUT/Angel-native-gesture-tests.log" || gestures_status=$?
  retain_mounted_failure gestures "$gestures_status"
  [[ "$picker_status" -eq 0 && "$playlist_status" -eq 0 && "$gestures_status" -eq 0 ]] || {
    echo "Mounted suite status: picker=$picker_status playlist=$playlist_status gestures=$gestures_status" >&2
    return 1
  }
  # A zero-test scheme is not proof. Require the exact named test to have run.
  grep -Ei 'testNativePinchTrimMoveAndUndo.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeOptionalTaskDockKeepsEditorGeometryAndNotice.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativePassivePreviewRecoveryDoesNotBlockWorkspace.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  printf '%s\n' 'PREVIEW_REPAIR_REACHABILITY_UI_V1: real mounted task panel and fullscreen open with one tap during held item-scoped repair; Cancel drains, Retry remains visible, original Add geometry and Undo state preserved.' > "$OUT/Angel-native-preview-repair-tests.txt" || return 1
  printf '%s\n' 'ACTIVITY_DOCK_UI_V1: actual XCTest opts in, checks stable add control geometry, hides and restores the unread notice, dismisses it, and opts out.' > "$OUT/Angel-native-activity-dock-tests.txt" || return 1
  grep -Ei 'testNativeCommandPaletteTimecodeRecovery.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  printf '%s\n' 'COMMAND_PALETTE_RECOVERY_UI_V1: actual phone editor command search and keypad, invalid entry cancellation, settled valid seek, focus restoration/release and no edit history.' > "$OUT/Angel-native-command-palette-tests.txt" || return 1
  grep -Ei 'testNativeClipAdjustmentDetails.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  printf '%s\n' 'CLIP_ADJUSTMENT_UI_V1: actual XCTest opens exact edit count and details, closes without moving controls, and reaches clip actions. TIMELINE_FIND_UI_V1: actual Find command filters to the graded clip, displays the same active edits and reveals without creating history.' > "$OUT/Angel-native-adjustment-tests.txt" || return 1
  grep -Ei 'testNativeTransparentPhotoToolSwitches.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeAdjustmentDragAcrossThemes.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeCropCornerAndUndo.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeMultiZoneSelectionReorderAndApply.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeFastPhotoMatteAndManualGuide.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeFastPhotoNoticePinAndExpiry.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  printf '%s\n' 'FAST_PHOTO_MATTE_UI_V1: actual visible manual crop, content guide snap, Undo and exact auto crop, direct notice scroll and landscape reachability. FAST_PHOTO_NOTICE_UI_V1: pinned notification survives the configured deadline and unpin expires without obstructing crop controls.' > "$OUT/Angel-native-fastphoto-matte-tests.txt" || return 1
  grep -Ei 'testNativeFastCropReviewNavigation.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativePlaylistFromFilteredSounds.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeVideoEditorRealPhotoAndVideoImportReopen.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeFastCropStartStaysVisible.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativePhotoProjectSaveFromLibrary.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativePhotoRotationKeepsControls.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativePhotoPinchIsInspectionNotEditing.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  grep -Ei 'testNativeExportStaysStableAndOpensOnFirstTapDuringPreview.*passed' "$OUT/Angel-native-gesture-tests.log" || return 1
  printf '%s\n' 'PHOTO_PINCH_INSPECTION_UI_V1: actual Looks, Cutout Erase and Retouch pinch, pan and device rotation without creating edit history. PHOTO_EXPORT_STABLE_UI_V1: actual held preview, stable reachable Export and one tap opens result.' > "$OUT/Angel-native-photo-inspection-tests.txt" || return 1
  printf '%s\n' 'REAL_PHOTOS_IMPORT_UI_V1: actual Photos picker cancels twice without saving drafts, retries photo and video, commits exactly one draft per retry and reopens after relaunch. FAST_CROP_START_UI_V1: real photo selected, no-border check remains mounted, completed queue discoverable after explicit close. PHOTO_PROJECT_SAVE_UI_V1: real Photo Studio from Projects saves rendered photo into new editable timeline. PHOTO_ROTATION_LAYOUT_UI_V1: real Rotate and Undo preserve inspector geometry and reachable controls.' > "$OUT/Angel-native-stabilization-tests.txt" || return 1
  printf '%s\n' 'SOUND_PLAYLIST_BULK_UI_V1: actual XCTest filters an isolated three-sound library to two favorites, captures displayed sounds, creates a named playlist, clears favorite filter and verifies only the captured two remain.' > "$OUT/Angel-native-playlist-bulk-tests.txt" || return 1
  printf '%s\n' 'FAST_CROP_REVIEW_UI_V1: actual XCTest opens paired original/cropped previews, moves to original-only next row, skips missing input, returns to pair and closes without saving.' > "$OUT/Angel-native-fast-crop-review-tests.txt" || return 1
  printf '%s\n' 'MULTIZONE_GESTURE_UI_V1: actual XCTest selects four source windows, drags the fourth crop, reorders, removes, re-adds, applies and undoes once.' > "$OUT/Angel-native-multizone-tests.txt" || return 1
  printf '%s\n' 'ADJUSTMENT_GESTURE_UI_V1: actual XCTest verifies four theme/ruler combinations, real exposure change and single Undo/Redo.' > "$OUT/Angel-native-ruler-gesture-tests.txt" || return 1
  printf '%s\n' 'CROP_TOUCH_UI_V1: actual XCTest drags one mounted corner and undoes exactly; four-contact geometry is separately tested in EditingCore.' > "$OUT/Angel-native-crop-touch-tests.txt" || return 1
  printf '%s\n' 'PHOTO_TOOL_SWITCH_UI_V1: actual XCTest selects Cutout, Retouch, Markup, Looks, Adjust, Crop and returns; settled stage frame and transparent patch pixel comparisons passed.' > "$OUT/Angel-native-photo-switch-tests.txt" || return 1
  printf '%s\n' 'NATIVE_GESTURE_UI_V1: actual XCTest pinch, pan, reset, close, direct trim, stationary hold, drag across lanes, and Undo passed. PREVIEW_ROTATION_UI_V1: actual landscape vertical pan, portrait centered fit and landscape restored focus passed.' > "$OUT/Angel-native-gesture-tests.txt" || return 1
}

launch
DATA=$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE_ID" data)
# Build264 first launch took about 85s after the simulator system-app boot stall.
# Continue to require actual readiness; allow a bounded cold-start window.
wait_file "$DATA/tmp/zxc-empty-ready" 180
sleep 2
screenshot "$OUT/01-empty.png"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
# Obtain both blocking media proofs first on a fresh disposable workspace.
# The complete qualification remains mandatory on success. A failure stops
# before the unrelated expensive OCR and screenshots, but not before the
# other independent media proof has been attempted.
set +e
(
  set -e

xcrun simctl terminate "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1 || true
launch --angel-export-studio-smoke
export_studio="$DATA/tmp/angel-export-studio-receipt.json"
wait_file "$export_studio" 600
cp "$export_studio" "$OUT/Angel-export-studio-receipt.json"
python3 - "$OUT/Angel-export-studio-receipt.json" <<'PYEXPORT'
import json,sys
receipt=json.load(open(sys.argv[1]))
if receipt.get("ok") is not True or not all(any(marker in item for item in receipt.get("observations", []))
                                        for marker in ("EXPORT_STUDIO_V1", "QUEUED_NATIVE_DECODE_RETRY_V1", "EXPORT_PAUSED_PRESENTATION_V1", "DECODED_EXPORT_COVERAGE_V1", "DECODED_PTS_WITNESS_V1", "DECODED_PCM_COVERAGE_V1", "QUEUED_VIDEO_RETRY_V1", "QUEUED_SUFFIX_41_V1", "QUEUED_CAPTION_SUFFIX_V1")):
    sys.exit("Native Export Studio qualification failed: " + repr(receipt))
PYEXPORT
assert_alive


)
EXPORT_STUDIO_STATUS=$?
# Keep the failing export process evidence before launching another smoke.
if [[ "$EXPORT_STUDIO_STATUS" != 0 ]]; then
  python3 - "$DEVICE" "$OUT/Angel-export-studio-failure.log" <<'PYEXPORTLOG' || true
import pathlib, subprocess, sys
try:
    log = subprocess.run(["xcrun", "simctl", "spawn", sys.argv[1], "log", "show", "--last", "4m",
                          "--style", "compact", "--predicate", 'process == "AngelTouch"'],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20, check=False)
    pathlib.Path(sys.argv[2]).write_bytes(log.stdout[-1_000_000:])
except (OSError, subprocess.TimeoutExpired):
    pass
PYEXPORTLOG
fi
(
  set -e
# Constant-rate composition, independently decoded picture/audio clock.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1 || true
launch --angel-speed-smoke
speed="$DATA/tmp/angel-speed-receipt.json"
wait_file "$speed" 420
cp "$speed" "$OUT/Angel-speed-receipt.json"
for fixture in Angel-retimed-extent-retry.txt Angel-silent-split.mp4 Angel-silent-split-native-control.mp4 Angel-velocity-half.mp4 Angel-velocity-unity.mp4 Angel-velocity-decode-recovered.mp4 Angel-velocity-smooth.mp4 Angel-velocity-smooth-alternative.mp4 Angel-freeze.mp4; do
  if [[ -s "$DATA/tmp/$fixture" ]]; then cp "$DATA/tmp/$fixture" "$OUT/$fixture"; fi
done
python3 - "$OUT/Angel-speed-receipt.json" <<'PYSPEED'
import json, sys
with open(sys.argv[1]) as file:
    receipt = json.load(file)
if not isinstance(receipt, dict) or receipt.get("ok") is not True:
    sys.exit("Native speed smoke did not pass; see Angel-speed-receipt.json")
if not any("RETIMED_AUDIO_EXTENT_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Retimed native terminal audio extent witness missing")
if not any("RETIMED_DECODE_RECOVERY_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Retimed native decode recovery witness missing")
if not any("TERMINAL_PCM_PREFIX_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native terminal PCM range-copy witness missing")
if not any("SILENT_SPLIT_GRID_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Silent split picture grid witness missing")
if not any("VELOCITY_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Variable-rate native smoke marker missing")
if not any("VELOCITY_SMOOTH_JOIN_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Smooth join native smoke marker missing")
if not any("FREEZE_FRAME_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Freeze frame native smoke marker missing")
print("Native playback speed, velocity and freeze frame smoke receipt passed")
PYSPEED
assert_alive


)
SPEED_STATUS=$?
set -e
[[ "$EXPORT_STUDIO_STATUS" -eq 0 && "$SPEED_STATUS" -eq 0 ]] || {
  echo "Early native media qualification failed: export=$EXPORT_STUDIO_STATUS speed=$SPEED_STATUS" >&2
  exit 1
}
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1 || true
# Reset only disposable state so the remaining full smoke begins from the
# same clean app container it used before these independent fixtures.
xcrun simctl uninstall "$DEVICE" "$BUNDLE_ID"
xcrun simctl install "$DEVICE" "$APP"
DATA=$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE_ID" data)
# Run mounted interaction independently before the long render suite on this
# same runner. Preserve failure evidence, then reset only the disposable app.
MOUNTED_GESTURES_STATUS=0
# Seed only this disposable Simulator's actual Photos library. The mounted
# test selects these assets through the system picker, not an injected item.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1 || true
launch --angel-picker-seed
wait_file "$DATA/tmp/angel-picker-seed/ready" 120
xcrun simctl addmedia "$DEVICE" "$DATA/tmp/angel-picker-seed/QA-no-border.png" "$DATA/tmp/angel-picker-seed/QA-motion.mov"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1 || true
run_mounted_gestures || MOUNTED_GESTURES_STATUS=$?
# The always-upload step retains the actual XCTest log, recordings and
# result bundle on failure. Do not spend another render pass on a red UI.
[[ "$MOUNTED_GESTURES_STATUS" -eq 0 ]] || { echo 'Mounted gesture qualification failed; inspect retained XCTest result' >&2; exit 1; }
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl uninstall "$DEVICE" "$BUNDLE_ID"
xcrun simctl install "$DEVICE" "$APP"
DATA=$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE_ID" data)
launch --zxc-demo --zxc-smoke --zxc-highlight-smoke
# Import readiness is written atomically by the DEBUG editor, after its real
# media pipeline succeeds and a clip exists. A mere launch isn't sufficient.
wait_file "$DATA/tmp/zxc-demo-ready" 100
sleep 3
screenshot "$OUT/02-demo.png"
if cmp -s "$OUT/01-empty.png" "$OUT/02-demo.png"; then
  echo 'Empty and populated screen PNGs are byte-identical' >&2
  exit 1
fi
# Keep screenshots even if native render tests are unsupported or fail. The
# simulator job is still red unless an independently produced receipt says ok.
receipt="$DATA/Documents/ZXC-smoke-receipt.json"
# Studio pixel checks, extended stills and both motion render paths add native exports.
wait_file "$receipt" 300
cp "$receipt" "$OUT/ZXC-smoke-receipt.json"
python3 - "$OUT/ZXC-smoke-receipt.json" <<'PY'
import json, sys
with open(sys.argv[1]) as file:
    receipt = json.load(file)
if not isinstance(receipt, dict) or receipt.get("ok") is not True:
    sys.exit("Native render smoke test did not pass; see ZXC-smoke-receipt.json")
if not any("FAST_CROP_BATCH_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Fast crop real pixel/journal fixture missing")
if not any("FAST_CROP_RESELECT_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Fast crop 50-input recovery and reselection fixture missing")
if not any("FAST_CROP_MOVED_SOURCE_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Fast crop completed-move recovery fixture missing")
if not any("FAST_CROP_REVIEW_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Fast crop actual before/after review fixture missing")
if not any("FAST_CROP_COPY_SUBSET_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Fast crop exact selected-save receipt missing")
for marker in ("CINEMATIC_LOOKS_V1", "MARKUP_PNG_V1", "MARKUP_CROP_V2", "PIXELSNAP_NESTED_V2", "PIXELSNAP_DIM_HEADER_V1", "QUICK_PHOTO_V1", "QUICK_PHOTO_TARGET_V1", "QUICK_PHOTO_COPY_QUEUE_V1", "CAMERA_PATH_V1", "BACKGROUND_BLUR_V1", "PHOTO_STUDIO_SMART_CROP_V1", "MULTIZONE_FOUR_V1", "MULTIZONE_REORDER_RENDER_V1", "RETOUCH_V1", "MASK_REVEAL_V1", "FAST_CROP_REVERSIBLE_RENDER_V1", "PROJECT_SIZE_V1", "SEQUENCE_BACKUP_V1"):
    if not any(marker in observation for observation in receipt.get("observations", [])):
        sys.exit("Missing required photo integration proof: " + marker)
print("Native render, retouch, background blur, Photo Studio crop and fast crop batch smoke receipts passed")
PY
for name in ZXC-camera-path-red.png ZXC-camera-path-green.png Angel-markup-source.png Angel-markup-result.png Angel-quick-photo-cutout.png Angel-quick-photo-sticker.png Angel-quick-photo-rotated.png Angel-quick-photo-left.png Angel-quick-photo-right.png Angel-quick-photo-queued.png Angel-multizone-export.png Angel-multizone-reordered.png; do
  actual="$DATA/Documents/$name"
  wait_file "$actual" 30
  file -b "$actual" | grep -q '^PNG image data,'
  [[ "$(stat -f '%z' "$actual")" -le 4000000 ]] || exit 1
  cp "$actual" "$OUT/$name"
done
# Exact verified rendered output, separate from the mounted UI screenshots.
four_movie="$DATA/Documents/Angel-multizone-export.mp4"
wait_file "$four_movie" 30
[[ "$(stat -f '%z' "$four_movie")" -le 8388608 ]] || exit 1
cp "$four_movie" "$OUT/Angel-multizone-export.mp4"
highlight="$DATA/Documents/ZXC-highlight-receipt.json"
# On the standard Intel runner the 112 native OCR samples can each take
# several seconds. The former 420s budget expired while Vision was still
# decoding frames (Builds 101/103). Keep all assertions; allow a bounded
# 20-minute receipt window and report the current synthetic test stage.
wait_file "$highlight" 1200
cp "$highlight" "$OUT/ZXC-highlight-receipt.json"
python3 - "$OUT/ZXC-highlight-receipt.json" <<'PYTEST'
import json, sys
with open(sys.argv[1]) as file:
    receipt = json.load(file)
if not isinstance(receipt, dict) or receipt.get("ok") is not True:
    sys.exit("Native highlight smoke test did not pass; see ZXC-highlight-receipt.json")
if not any("ANALYSIS_CACHE_CLEAR_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native analysis cache clearing proof missing")
for marker in ("ADJUSTMENT_RULER_V1", "RULER_SCROLL_ARBITRATION_V1"):
    if not any(marker in observation for observation in receipt.get("observations", [])):
        sys.exit("Native adjustment ruler proof missing: " + marker)
if not any("PROJECT_COVER_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native high-resolution project cover proof missing")
if not any("LEGACY_PHOTO_PROXY_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native legacy photo proxy recovery proof missing")
if not any("SHARED_PLATE_RECOVERY_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native shared generated plate recovery proof missing")
if not any("PREVIEW_ITEM_STATUS_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native failed player item recovery proof missing")
for marker in ("PREVIEW_END_FAILURE_NOTICE_V1", "COMPATIBLE_PREVIEW_MEDIA_V1"):
    if not any(marker in observation for observation in receipt.get("observations", [])):
        sys.exit("Native playback recovery proof missing: " + marker)
print("Native highlight smoke receipt passed")
PYTEST
# This PNG is a decoded frame of the real captioned MP4, not a UI
# mockup or a manually drawn reference. The receipt must pass first.
frame="$DATA/Documents/ZXC-captioned-frame.png"
wait_file "$frame" 30
frame_size=$(stat -f '%z' "$frame")
[[ "$frame_size" -le 4000000 ]] || { echo 'Caption frame exceeds 4 MB' >&2; exit 1; }
file -b "$frame" | grep -q '^PNG image data,'
cp "$frame" "$OUT/03-captioned-frame.png"
assert_alive
# Keep the cumulative prior gate intact. Start the new encoded audio fixture
# in a fresh process, so its independent receipt can localize failures.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --zxc-audio-smoke --zxc-mix-demo
audio="$DATA/tmp/zxc-audio-mix-receipt.json"
wait_file "$audio" 180
cp "$audio" "$OUT/ZXC-audio-mix-receipt.json"
python3 - "$OUT/ZXC-audio-mix-receipt.json" <<'PYAUDIO'
import json, sys
with open(sys.argv[1]) as file:
    receipt = json.load(file)
if not isinstance(receipt, dict) or receipt.get("ok") is not True:
    sys.exit("Native audio mix smoke test did not pass; see ZXC-audio-mix-receipt.json")
print("Native audio mix smoke receipt passed")
PYAUDIO
wait_file "$DATA/tmp/zxc-mix-demo-ready" 60
sleep 2
screenshot "$OUT/04-audio-mix.png"
assert_alive
# Color grade uses an independent process/receipt, leaving every prior gate
# unchanged and making native compositor failures attributable to this tool.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --zxc-grade-smoke --zxc-grade-demo
grade="$DATA/tmp/zxc-color-grade-receipt.json"
wait_file "$grade" 730
cp "$grade" "$OUT/ZXC-color-grade-receipt.json"
python3 - "$OUT/ZXC-color-grade-receipt.json" <<'PYGRADE'
import json, sys
with open(sys.argv[1]) as file:
    receipt = json.load(file)
if not isinstance(receipt, dict) or receipt.get("ok") is not True:
    sys.exit("Native color grade smoke did not pass; see ZXC-color-grade-receipt.json")
if not any("TIMED_GLOW_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Timed glow native receipt missing")
if not any("RGB_SPLIT_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("RGB split native receipt missing")
if not any("CAMERA_SHAKE_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Camera shake native receipt missing")
if not any("CAMERA_MOTION_BLUR_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Camera motion blur native receipt missing")
if not any("EFFECT_CURVE_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native custom effect curve receipt missing")
if not any("EFFECT_KEYFRAMES_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native free keyframe receipt missing")
if not any("FILM_GRAIN_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native film grain receipt missing")
if not any("CREATIVE_TRANSITIONS_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Creative transition native receipt missing")
if not any("LENS_EFFECTS_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native lens effect receipt missing")
if not any("EFFECT_STACK_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native effect stack receipt missing")
print("Native color grade and timed picture effect receipts passed")
PYGRADE
for name in ZXC-grade-baseline.png ZXC-grade-result.png ZXC-effect-start.png ZXC-effect-peak.png ZXC-rgb-preview.png ZXC-rgb-export.png ZXC-shake-left.png ZXC-shake-right.png ZXC-blur-sharp.png ZXC-blur-trail.png ZXC-curve-trough.png ZXC-curve-peak.png ZXC-keys-trough.png ZXC-keys-peak.png ZXC-grain-off.png ZXC-grain-on.png ZXC-stack-single.png ZXC-stack-combined.png ZXC-lens-off.png ZXC-lens-vignette.png ZXC-lens-tilt.png ZXC-transition-white.png ZXC-transition-blur.png ZXC-transition-base.png ZXC-transition-zoom.png; do
  actual="$DATA/Documents/$name"
  wait_file "$actual" 30
  image_size=$(stat -f '%z' "$actual")
  [[ "$image_size" -le 4000000 ]] || { echo "Decoded color frame exceeds 4 MB" >&2; exit 1; }
  file -b "$actual" | grep -q '^PNG image data,'
  cp "$actual" "$OUT/$name"
done
wait_file "$DATA/tmp/zxc-grade-demo-ready" 60
sleep 2
screenshot "$OUT/05-color-grade.png"
assert_alive
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --zxc-key-smoke
key="$DATA/tmp/zxc-green-screen-receipt.json"
wait_file "$key" 300
cp "$key" "$OUT/ZXC-green-screen-receipt.json"
python3 - "$OUT/ZXC-green-screen-receipt.json" <<'PYKEY'
import json, sys
with open(sys.argv[1]) as file:
    receipt = json.load(file)
if not isinstance(receipt, dict) or receipt.get("ok") is not True:
    sys.exit("Native green screen smoke did not pass; see ZXC-green-screen-receipt.json")
if not any("SUBJECT_MATTE_COMPOSITOR_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Moving subject matte native background proof missing")
print("Native green screen smoke receipt passed")
PYKEY
for name in ZXC-key-before.png ZXC-key-after.png Angel-subject-photo-background.png Angel-subject-video-background.png; do
  actual="$DATA/Documents/$name"
  wait_file "$actual" 30
  image_size=$(stat -f '%z' "$actual")
  [[ "$image_size" -le 4000000 ]] || { echo "Decoded key frame exceeds 4 MB" >&2; exit 1; }
  file -b "$actual" | grep -q '^PNG image data,'
  cp "$actual" "$OUT/$name"
done
assert_alive
printf '%s\n' "Captured native editor plus decoded caption, color and green screen MP4 proof; app alive."

xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
# Reopen the generated arcade movie in the actual photo editor. The marker
# follows frame decode, effect swatches, grouped undo/redo and PNG export.
for lang in en ru; do
  plutil -lint "$APP/$lang.lproj/Localizable.strings" "$APP/$lang.lproj/InfoPlist.strings"
done
launch --angel-photo-demo --angel-glass-demo --angel-precision-rulers -AppleLanguages "(ru)" -AppleLocale ru_RU
wait_file "$DATA/tmp/angel-photo-ready" 75
# Dot B's photo-ready marker follows the actor history checks. Preserve their
# actual independently produced receipt and fail if any required witness is absent.
history="$DATA/tmp/angel-retouch-history.json"
wait_file "$history" 10
cp "$history" "$OUT/Angel-retouch-history.json"
python3 - "$OUT/Angel-retouch-history.json" "$OUT/ZXC-smoke-receipt.json" <<'PYRETOUCH'
import json, sys
history = json.load(open(sys.argv[1]))
smoke = json.load(open(sys.argv[2]))
expected = {"marker":"RETOUCH_HISTORY_V1", "undoRedo":"passed", "originalUnchanged":"true",
            "pngAlphaDelta":"0", "groupUndoCount":"1", "groupRedoCount":"1",
            "editDeleteStableID":"true", "staleNoOp":"true", "cancelNoOp":"true"}
assert all(history.get(key) == value for key, value in expected.items()), history
assert 0 <= int(history["pngMaxChannelDelta"]) <= 1, history
assert 1 <= int(history["actualBatchAccepted"]) <= 2, history
assert "MASK_INFERENCE_V1" in history["maskInference"], history
assert "PHOTO_WORKSPACE_V1" in history["photoWorkflow"], history
assert "PHOTO_STATUS_OVERLAY_V1" in history["photoStatusLayout"], history
assert "PHOTO_SWITCH_FRAME_V1" in history["photoWorkflow"], history
assert "PHOTO_MARKUP_CONTINUITY_V1" in history["photoWorkflow"], history
assert history.get("photoOneTapExport") == "PHOTO_EXPORT_ONE_TAP_V1", history
assert smoke.get("ok") is True, smoke
observations = " ".join(smoke.get("observations", []))
for marker in ("RETOUCH_V1", "LIGHT_MATCH_V1", "RETOUCH_SCALE_V1", "RETOUCH_DETAIL_V1",
               "MASK_REVEAL_V1", "STROKE_GEOMETRY_V1", "BATCH_CAPACITY_V1", "RETOUCH_PERF_V1"):
    assert marker in observations, "Missing " + marker
print("Retouch actor history and native pixel qualification passed")
PYRETOUCH
sleep 2
screenshot "$OUT/06-photo-studio.png"
folder=$(cat "$DATA/tmp/angel-photo-ready")
[[ "$folder" =~ ^Angel-Photo-[a-fA-F0-9-]{36}$ ]]
photo="$DATA/tmp/$folder/Angel-Photo.png"
[[ -s "$photo" ]]
file -b "$photo" | grep -q '^PNG image data,'
cp "$photo" "$OUT/07-studio-export.png"
assert_alive
printf '%s\n' "Captured the editor, audio mix and photo studio plus decoded MP4 and exported PNG."
# Real crop viewport, from the same source but an independently edited rectangle.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-photo-demo --angel-crop-demo -AppleLanguages "(ru)" -AppleLocale ru_RU
wait_file "$DATA/tmp/angel-crop-ready" 75
sleep 2
screenshot "$OUT/08-photo-crop.png"
folder=$(cat "$DATA/tmp/angel-crop-ready")
[[ "$folder" =~ ^Angel-Photo-[a-fA-F0-9-]{36}$ ]]
photo="$DATA/tmp/$folder/Angel-Photo.png"
[[ -s "$photo" ]]
file -b "$photo" | grep -q '^PNG image data,'
cp "$photo" "$OUT/09-free-crop-export.png"
assert_alive
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-scan-ui-smoke
scan_ui="$DATA/tmp/angel-scan-ui-receipt.json"
wait_file "$scan_ui" 120
cp "$scan_ui" "$OUT/Angel-scan-ui-receipt.json"
python3 - "$OUT/Angel-scan-ui-receipt.json" <<'PYSCANUI'
import json, sys
receipt = json.load(open(sys.argv[1]))
if receipt.get("ok") is not True:
    sys.exit("Nonmodal scan smoke failed: " + repr(receipt))
if not any("SMART_CROP_BACKGROUND_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Background crop qualification is missing")
for marker in ("FRAMING_ADMISSION_V1","FRAMING_SNAPSHOT_V1","FRAMING_CANVAS_PRESERVATION_V1"):
    if not any(marker in observation for observation in receipt.get("observations", [])):
        sys.exit("Framing admission and Undo proof missing: " + marker)
if not all(any(marker in observation for observation in receipt.get("observations", []))
           for marker in ("EXPORT_RESUME_HOST_V1", "FOREGROUND_EXPORT_PLAYHEAD_V1", "BACKGROUND_EXPORT_PREVIEW_DRAIN_V1")):
    sys.exit("Explicit staged export host proof missing")
if not any("BACKGROUND_MOVIE_SNAPSHOT_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Background movie snapshot native fixture missing")
if not any("DIRECT_TIMELINE_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native direct timeline trim and move proof missing")
if not any("SEQUENCE_WORKSPACE_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native multi-sequence workspace proof missing")
if not any("CROSS_SEQUENCE_HISTORY_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Native cross-sequence history target proof missing")
if not any("SOUND_SHELF_HOST_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Missing real sound shelf host receipt")
if not any("SOUND_SHELF_BATCH_IMPORT_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Missing real sound shelf batch import receipt")
if not any("SOUND_PLAYLISTS_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Missing local playlist persistence receipt")
if not any("SOUND_PLAYLIST_BULK_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Missing exact bulk playlist membership receipt")
if not any("SOUND_PLAYLIST_ADMISSION_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Missing live sound availability admission receipt")
if not any("SOUND_PLAYLIST_PLAYBACK_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Missing real foreground playlist playback receipt")
if not any("SOUND_PLAYLIST_COMPLETION_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Missing delayed playlist finish receipt")
if not any("CREATOR_BATCH_HOST_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Missing real batch host receipt")
if not all(any(marker in observation for observation in receipt.get("observations", []))
           for marker in ("BACKGROUND_IMPORT_V1", "IMPORT_DRAIN_UI_STATE_V1")):
    sys.exit("Background import qualification is missing")
if not any("PREVIEW_NONBLOCKING_RECOVERY_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Passive preview repair blocked workspace or failed cancellation qualification")
if not any("PREVIEW_PLAY_INTENT_V1" in observation for observation in receipt.get("observations", [])):
    raise SystemExit("Native playback intent qualification missing")
if not any("FIRST_IMPORT_FINAL_ADMISSION_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("First import final admission witness missing")
if not any("FIRST_VIDEO_IMPORT_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("First video import qualification missing")
if not any("BACKUP_PREFLIGHT_HOST_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Production backup preflight receipt missing")
print("Nonmodal scan, crop, import, snapshot export and backup check smoke passed")
PYSCANUI
assert_alive
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-framing-ready"
launch --angel-framing-demo
wait_file "$DATA/tmp/angel-framing-ready" 60
sleep 2
screenshot "$OUT/32-framing-preview.png"
assert_alive



# Privacy masks: actual moving fixture, three export styles, local Vision
# tracking, transparent-key compositor compatibility through saved timeline.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-privacy-smoke
privacy="$DATA/tmp/angel-privacy-receipt.json"
wait_file "$privacy" 480
cp "$privacy" "$OUT/Angel-privacy-receipt.json"
python3 - "$OUT/Angel-privacy-receipt.json" <<'PYPRIVACY'
import json, sys
with open(sys.argv[1]) as file:
    receipt = json.load(file)
if not isinstance(receipt, dict) or receipt.get("ok") is not True:
    sys.exit("Native privacy smoke did not pass; see Angel-privacy-receipt.json")
if not any("PLATE_OCR_PROPOSALS_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Local plate OCR proposal qualification missing")
if not any("BIDIRECTIONAL_PRIVACY_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Middle-frame tracking proof missing")
if not any("PRIVACY_DRAW_REGION_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Direct raw privacy geometry proof missing")
if not any("LONG_PRIVACY_TRACK_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Long privacy tracking proof missing")
if not any("SOURCE_FRAME_PRIVACY_NOTICE_V1" in observation for observation in receipt.get("observations", [])):
    sys.exit("Original-source privacy context proof missing")
print("Native privacy smoke receipt passed")
PYPRIVACY
for name in Angel-privacy-source-frame.png Angel-privacy-before.png Angel-privacy-blur.png Angel-privacy-tracked-cover.png Angel-privacy-plate-source.png Angel-privacy-plate-cover.png Angel-privacy-anchor-before.png Angel-privacy-anchor-after.png Angel-privacy-drawn-cover.png Angel-privacy-long-tail.png; do
  actual="$DATA/Documents/$name"
  wait_file "$actual" 30
  file -b "$actual" | grep -q '^PNG image data,'
  cp "$actual" "$OUT/$name"
done
assert_alive


# Static camera object removal: clean reference background is real footage.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-clean-plate-smoke
repair="$DATA/tmp/angel-clean-plate-receipt.json"
wait_file "$repair" 180
cp "$repair" "$OUT/Angel-clean-plate-receipt.json"
python3 - "$OUT/Angel-clean-plate-receipt.json" <<'PYREPAIR'
import json, sys
with open(sys.argv[1]) as file:
    receipt = json.load(file)
if not isinstance(receipt, dict) or receipt.get("ok") is not True:
    sys.exit("Native background repair smoke did not pass; see Angel-clean-plate-receipt.json")
print("Native background repair smoke receipt passed")
PYREPAIR
for name in Angel-repair-before.png Angel-repair-after.png; do
  actual="$DATA/Documents/$name"
  wait_file "$actual" 30
  file -b "$actual" | grep -q '^PNG image data,'
  cp "$actual" "$OUT/$name"
done
assert_alive

# Cold-start privacy must be measured with an existing valid project.
# These two launches intentionally do not use the DEBUG demo bypass.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-startup-private
wait_file "$DATA/tmp/angel-startup-private-ready" 90
[[ "$(cat "$DATA/tmp/angel-startup-private-ready")" == ready ]]
screenshot "$OUT/20-private-startup.png"
cp "$DATA/tmp/angel-startup-private-ready" "$OUT/Angel-startup-private.txt"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-startup-resume
wait_file "$DATA/tmp/angel-startup-resume-ready" 120
[[ "$(cat "$DATA/tmp/angel-startup-resume-ready")" == ready ]]
cp "$DATA/tmp/angel-startup-resume-ready" "$OUT/Angel-startup-resume.txt"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-startup-interrupted
wait_file "$DATA/tmp/angel-startup-interrupted-ready" 120
[[ "$(cat "$DATA/tmp/angel-startup-interrupted-ready")" == LEGACY_OPEN_RECOVERY_V1 ]]
cp "$DATA/tmp/angel-startup-interrupted-ready" "$OUT/Angel-startup-interrupted.txt"

# Actual native settings and project navigation screens, with the same custom
# glass path on iOS 18+; verify the appearance survives a fresh process.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-theme-demo --angel-projects-demo
wait_file "$DATA/tmp/angel-projects-ready" 120
nav="$DATA/tmp/angel-project-navigation-receipt.json"
wait_file "$nav" 120
cp "$nav" "$OUT/Angel-project-navigation-receipt.json"
python3 - "$OUT/Angel-project-navigation-receipt.json" <<'PYNAV'
import json, sys
receipt = json.load(open(sys.argv[1]))
if receipt.get("ok") is not True:
    sys.exit("Workspace navigation smoke failed: " + repr(receipt))
PYNAV
[[ "$(cat "$DATA/tmp/angel-projects-ready")" == ready ]]
sleep 2
screenshot "$OUT/10-cute-projects.png"
assert_alive
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-home-demo
wait_file "$DATA/tmp/angel-home-ready" 60
[[ "$(cat "$DATA/tmp/angel-home-ready")" == ready ]]
sleep 2
screenshot "$OUT/11-cute-home.png"
assert_alive
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-settings-demo
wait_file "$DATA/tmp/angel-settings-ready" 60
[[ "$(cat "$DATA/tmp/angel-settings-ready")" == ready ]]
sleep 2
screenshot "$OUT/12-appearance-settings.png"
assert_alive

# Actual compact phone landscape, with both inspector modes and no duplicate player.
# Preserve raw pixels: some Simulator runtimes return landscapeRight content
# as a portrait display raster (observed Build104). Only normalize after
# the current app instance records the actual UIKit scene orientation.
capture_landscape() {
  local marker="$1" path="$2" raw="${2%.png}-raw.png"
  wait_file "$marker" 90
  screenshot "$raw"
  printf 'Normalizing at %ss: %s\n' "$SECONDS" "${raw##*/}"
  python3 "$(dirname "$0")/normalize_landscape_capture.py" "$marker" "$raw" "$path"
  cp "$marker" "${path%.png}-scene.txt"
  assert_alive
}
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-landscape-ready"
launch --angel-landscape-demo
capture_landscape "$DATA/tmp/angel-landscape-ready" "$OUT/13-landscape-timeline.png"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-landscape-tools-ready"
launch --angel-landscape-tools-demo
capture_landscape "$DATA/tmp/angel-landscape-tools-ready" "$OUT/14-landscape-tools.png"
python3 - "$OUT/13-landscape-timeline.png" "$OUT/14-landscape-tools.png" <<'PYLAND'
import hashlib, struct, sys
hashes = []
for path in sys.argv[1:]:
    with open(path, "rb") as f:
        data = f.read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    w, h = struct.unpack(">II", data[16:24])
    assert w > h, (path, w, h)
    hashes.append(hashlib.sha256(data).digest())
assert hashes[0] != hashes[1], "Timeline and tools captures are identical"
PYLAND

# Floating tools use the actual editor and one shared AVPlayer. Relaunch the
# app with no new placement values to prove preferences survive the process.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-floating-ready"
launch --angel-floating-demo
capture_landscape "$DATA/tmp/angel-floating-ready" "$OUT/15-floating-tools.png"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-floating-restored-ready"
launch --angel-floating-restored-demo
capture_landscape "$DATA/tmp/angel-floating-restored-ready" "$OUT/16-floating-restored.png"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-quick-pocket-ready"
launch --angel-quick-pocket-demo
capture_landscape "$DATA/tmp/angel-quick-pocket-ready" "$OUT/17-quick-pocket.png"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-quick-pocket-restored-ready"
launch --angel-quick-pocket-restored-demo
capture_landscape "$DATA/tmp/angel-quick-pocket-restored-ready" "$OUT/18-quick-pocket-restored.png"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-quick-photo-ready"
launch --angel-quick-photo-demo
capture_landscape "$DATA/tmp/angel-quick-photo-ready" "$OUT/19-inline-photo-duration.png"
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-velocity-editor-ready"
launch --angel-velocity-editor-demo
capture_landscape "$DATA/tmp/angel-velocity-editor-ready" "$OUT/21-velocity-editor.png"

# Genuine screenshots of all new window layouts. These launches seed the
# presentation state; they are not claims of a physical touch/drag test.
for state in min max dock; do
  xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
  rm -f "$DATA/tmp/angel-window-${state}-ready"
  launch "--angel-window-${state}-demo"
  capture_landscape "$DATA/tmp/angel-window-${state}-ready" "$OUT/23-window-${state}.png"
done
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-pocket-reorder-ready"
launch --angel-pocket-reorder-demo
capture_landscape "$DATA/tmp/angel-pocket-reorder-ready" "$OUT/24-pocket-reorder.png"
python3 - "$OUT/23-window-min.png" "$OUT/23-window-max.png" "$OUT/23-window-dock.png" "$OUT/24-pocket-reorder.png" <<'PYWINDOW'
import hashlib, struct, sys
hashes = set()
for path in sys.argv[1:]:
    with open(path, "rb") as f:
        data = f.read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    w, h = struct.unpack(">II", data[16:24])
    assert w > h, (path, w, h)
    hashes.add(hashlib.sha256(data).digest())
assert len(hashes) == 4, "Expected four distinct window presentations"
PYWINDOW

xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-fast-crop-home-ready"
launch --angel-fast-crop-home-demo
wait_file "$DATA/tmp/angel-fast-crop-home-ready" 60
[[ "$(cat "$DATA/tmp/angel-fast-crop-home-ready")" == ready ]]
sleep 2
screenshot "$OUT/22-fast-crop-picker.png"


python3 - "$OUT/14-landscape-tools.png" "$OUT/15-floating-tools.png" "$OUT/16-floating-restored.png" <<'PYFLOAT'
import hashlib, struct, sys
hashes = []
for path in sys.argv[1:]:
    with open(path, "rb") as f:
        data = f.read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    w, h = struct.unpack(">II", data[16:24])
    assert w > h, (path, w, h)
    hashes.append(hashlib.sha256(data).digest())
assert hashes[0] != hashes[1] and hashes[0] != hashes[2], "Floating tools must differ from docked tools"
PYFLOAT

# Actual native seeded Markup canvas, not a physical touch/Photos test.
# Launch without --angel-use-demo-workspace: restoring the editor after Home
# appears can dismiss the test cover and capture an unrelated editor screen.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-markup-ready"
launch --angel-markup-demo
wait_file "$DATA/tmp/angel-markup-ready" 60
[[ "$(cat "$DATA/tmp/angel-markup-ready")" == ready ]]
sleep 2
screenshot "$OUT/25-fast-markup.png"
assert_alive

# Read-only original comparison: same seeded photo and exact same edit recipe.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
rm -f "$DATA/tmp/angel-markup-ready"
launch --angel-markup-demo --angel-markup-compare
wait_file "$DATA/tmp/angel-markup-ready" 60
[[ "$(cat "$DATA/tmp/angel-markup-ready")" == original-read-only ]]
screenshot "$OUT/26-fast-photo-original.png"
assert_alive
python3 - "$OUT/25-fast-markup.png" "$OUT/26-fast-photo-original.png" <<'PYCOMPARE'
import hashlib, struct, sys
images = [open(path, "rb").read() for path in sys.argv[1:]]
assert all(image.startswith(b"\x89PNG\r\n\x1a\n") for image in images)
assert struct.unpack(">II", images[0][16:24]) == struct.unpack(">II", images[1][16:24])
assert hashlib.sha256(images[0]).digest() != hashlib.sha256(images[1]).digest(), "Original and edited comparison must produce distinct native screens"
PYCOMPARE

# Actual full-screen player uses the current project. Its readiness also
# requires normalized viewport focus/rotation checks, not a mock bitmap.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-fullscreen-demo
wait_file "$DATA/tmp/angel-fullscreen-ready" 90
[[ "$(cat "$DATA/tmp/angel-fullscreen-ready")" == ready ]]
sleep 2
screenshot "$OUT/30-full-screen-preview.png"
cp "$DATA/tmp/angel-fullscreen-ready" "$OUT/Angel-fullscreen-ready.txt"
# Actual mounted sequence tab rail after a native duplicate operation.
xcrun simctl terminate "$DEVICE" "$BUNDLE_ID"
launch --angel-sequence-demo
wait_file "$DATA/tmp/angel-sequence-ready" 100
[[ "$(cat "$DATA/tmp/angel-sequence-ready")" == ready ]]
sleep 2
screenshot "$OUT/31-independent-sequences.png"
cp "$DATA/tmp/angel-sequence-ready" "$OUT/Angel-sequence-ready.txt"
