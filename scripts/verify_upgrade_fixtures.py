"""Read-only evidence comparing disposable Simulator drafts across an install.

This never copies or repairs app data. Capture after the rebuilt prior app
has saved its photo/video fixtures, verify after the candidate has explicitly
reopened both. Native playback evidence is a separate required witness.
"""
import argparse
import hashlib
import json
import plistlib
import re
from pathlib import Path
import uuid


def require(condition, message):
    if not condition:
        raise ValueError(message)


def uuid_string(value):
    require(isinstance(value, str), "Expected UUID string")
    require(str(uuid.UUID(value)).upper() == value, "Noncanonical UUID")
    return value


def regular(path, root):
    # Reject every symlink component below the disposable container, including
    # original media directories: a fixture must never read another owner.
    relative = path.relative_to(root)
    cursor = root
    for part in relative.parts:
        cursor = cursor / part
        require(not cursor.is_symlink(), "Symlink in fixture path: " + str(relative))
    require(path.is_file() and path.stat().st_size > 0, "Missing or empty fixture: " + str(relative))
    return path


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return {"bytes": path.stat().st_size, "sha256": h.hexdigest()}


def read_draft(root, project_id, expected_clips=3):
    support = root / "Library" / "Application Support"
    doc = regular(support / "ZXCWorkspace" / ("draft-" + uuid_string(project_id) + ".json"), root)
    raw = json.loads(doc.read_bytes())
    require(isinstance(raw, dict), "Malformed draft")
    # The particular Build297 writer fixture is flat, one asset/three clips.
    # Refuse an envelope or arbitrary project instead of certifying the wrong case.
    assets, clips = raw.get("assets"), raw.get("clips")
    require(isinstance(assets, list) and len(assets) == 1, "Expected one source asset")
    require(isinstance(clips, list) and len(clips) == expected_clips, "Unexpected number of persisted fixture clips")
    asset = assets[0]
    asset_id = uuid_string(asset["id"])
    require(asset["kind"] in ("image", "video"), "Unexpected source kind")
    filename = asset["filename"]
    require(isinstance(filename, str) and filename not in ("", ".", "..") and
            not any(c in filename for c in ("/", "\\", "\x00")), "Invalid source basename")
    clip_ids = [uuid_string(c["id"]) for c in clips]
    require(len(set(clip_ids)) == expected_clips and all(c["assetID"] == asset_id for c in clips), "Invalid fixture clip references")
    original = regular(support / "ZXC-Media" / asset_id / "original" / filename, root)
    return {"projectID": project_id, "kind": asset["kind"], "assetID": asset_id,
            "clipIDs": sorted(clip_ids), "document": digest(doc), "original": digest(original)}


def lineage(root):
    # CoreSimulator can relocate the application data directory on update.
    # This random, pre-install witness is never copied by the test harness.
    marker = regular(root / "Library" / "Application Support" / "AngelUpgradeContinuity.bin", root)
    require(marker.stat().st_size == 32, "Invalid lineage marker size")
    return digest(marker)


def capture(root):
    root = root.resolve(strict=True)
    folder = root / "Library" / "Application Support" / "ZXCWorkspace"
    ids = sorted(p.stem.removeprefix("draft-") for p in folder.glob("draft-*.json"))
    require(len(ids) == 2, "Expected exactly two old app fixtures on fresh Simulator")
    drafts = [read_draft(root, item) for item in ids]
    require({d["kind"] for d in drafts} == {"image", "video"}, "Expected one photo and one video fixture")
    return {"containerID": root.name, "lineage": lineage(root), "drafts": drafts}


def verify(root, before):
    root = root.resolve(strict=True)
    require(lineage(root) == before["lineage"], "App data lineage changed; not an in-place upgrade")
    drafts = before["drafts"]
    require(len(drafts) == 2 and {d["kind"] for d in drafts} == {"image", "video"}, "Invalid baseline manifest")
    require(len({d["projectID"] for d in drafts}) == 2, "Duplicate baseline ID")
    for old in drafts:
        require(read_draft(root, old["projectID"]) == old, "Old draft/source changed: " + old["projectID"])
    return {"ok": True, "containerID": root.name, "baselineContainerID": before["containerID"],
            "containerRelocated": root.name != before["containerID"], "lineage": before["lineage"], "drafts": drafts}


def qualification_receipt(root, before, log):
    root = root.resolve(strict=True)
    verified = verify(root, before)
    # Match the actual XCTest result line, not arbitrary text containing
    # "passed", and reject repeated or contradictory terminal outcomes.
    outcomes = re.findall(r"^Test Case '-\[AngelTouchUpgradeUITests\.UpgradePlaybackTests "
                          r"testNativeInPlaceUpgradeOldProjectsAndFreshImport\]' (passed|failed) "
                          r"\([0-9.]+ seconds\)\.\s*$", log, re.MULTILINE)
    require(outcomes == ["passed"] and "** TEST FAILED **" not in log,
            "Native upgrade test did not pass exactly once")
    opened = re.findall(r"^ANGEL_UPGRADE_OPENED\|([A-F0-9-]{36})\|(image|video)\s*$", log, re.MULTILINE)
    require(len(opened) == 2 and set(opened) == {(d["projectID"], d["kind"]) for d in before["drafts"]},
            "Actual reopened project IDs do not match baseline")
    fresh = re.findall(r"^ANGEL_UPGRADE_FRESH_IMPORT\|([A-F0-9-]{36})\s*$", log, re.MULTILINE)
    require(len(fresh) == 1 and fresh[0] not in {d["projectID"] for d in before["drafts"]},
            "Missing distinct fresh import")
    fresh_id = fresh[0]
    require(read_draft(root, fresh_id, expected_clips=1)["kind"] == "video", "Fresh import is not a saved video")
    baseline_ids = {d["projectID"] for d in before["drafts"]}
    fresh_photo = re.findall(r"^ANGEL_UPGRADE_FRESH_PHOTO_STUDIO\|([A-F0-9-]{36})\s*$", log, re.MULTILINE)
    require(len(fresh_photo) == 1 and fresh_photo[0] not in baseline_ids | {fresh_id},
            "Missing distinct fresh Photo Studio draft")
    photo_id = fresh_photo[0]
    require(read_draft(root, photo_id, expected_clips=1)["kind"] == "image", "Fresh Photo Studio draft is not a saved photo")
    actual_ids = {p.stem.removeprefix("draft-") for p in
                  (root / "Library" / "Application Support" / "ZXCWorkspace").glob("draft-*.json")}
    require(actual_ids == baseline_ids | {fresh_id, photo_id},
            "Unexpected additional project after upgrade")
    return {"ok": True, "witness": "REBUILT_BASELINE_UPGRADE_V1", "opened": sorted(opened),
            "freshImportID": fresh_id, "freshPhotoStudioID": photo_id, "oldBytesUnchanged": True,
            "dataContinuity": {k: verified[k] for k in ("containerID", "baselineContainerID", "containerRelocated", "lineage")}}


def test_product(products, app):
    """Bind the unique generated test specification to the overlaid app."""
    products, app = products.resolve(strict=True), app.resolve(strict=True)
    specs = list(products.glob("*.xctestrun"))
    require(len(specs) == 1, "Expected one generated upgrade test specification")
    spec = specs[0]
    def target_paths(node):
        if isinstance(node, dict):
            for key, value in node.items():
                if key == "UITargetAppPath":
                    yield value
                else:
                    yield from target_paths(value)
        elif isinstance(node, list):
            for element in node:
                yield from target_paths(element)
    with spec.open("rb") as stream:
        paths = list(target_paths(plistlib.load(stream)))
    require(len(paths) == 1 and isinstance(paths[0], str), "Expected one UI target app path")
    target = Path(paths[0].replace("__TESTROOT__", str(spec.parent)))
    require(target.is_absolute() and target.resolve(strict=True) == app,
            "Test specification targets another app")
    return spec


def release_settings(entries):
    settings = [item["buildSettings"] for item in entries if item.get("target") == "AngelTouch"]
    require(len(settings) == 1, "Expected one AngelTouch app build settings record")
    settings = settings[0]
    require(settings.get("CONFIGURATION") == "Release" and settings.get("SWIFT_OPTIMIZATION_LEVEL") in ("-O", "-Osize"),
            "Candidate app is not optimized Release")
    flags = str(settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "")) + " " + str(settings.get("OTHER_SWIFT_FLAGS", ""))
    require(not re.search(r"(?:\bDEBUG\b|(?:^|\s)-DDEBUG\b)", flags), "Candidate app contains DEBUG compilation condition")
    require(settings.get("PLATFORM_NAME") == "iphonesimulator", "Wrong candidate platform")
    return {"configuration": "Release", "optimization": settings["SWIFT_OPTIMIZATION_LEVEL"], "debugCondition": False}


def binary_identity(raw):
    pairs = [line.split("=", 1) for line in raw.splitlines() if line]
    require(all(len(pair) == 2 for pair in pairs), "Malformed build identity record")
    data = dict(pairs)
    require(len(data) == len(pairs), "Duplicate build identity key")
    require(data.get("candidate-configuration") == "Release", "Candidate configuration is not Release")
    old, new = data.get("baseline-executable", ""), data.get("candidate-executable", "")
    require(all(re.fullmatch(r"[a-f0-9]{64}", h) for h in (old, new)) and old != new,
            "Missing or indistinguishable baseline/candidate executable")
    require(data.get("baseline-installed") == old, "Baseline installed executable mismatch")
    for key in ("candidate-installed", "candidate-before-tests", "candidate-after-tests"):
        require(data.get(key) == new, "Candidate executable mismatch at " + key)
    return {"baselineSHA256": old, "candidateSHA256": new,
            "sameExecutableBeforeAndAfterXCTest": True}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("mode", choices=("capture", "verify", "receipt", "test-product", "release-settings"))
    cli.add_argument("container", type=Path)
    cli.add_argument("manifest", type=Path)
    cli.add_argument("--log", type=Path)
    cli.add_argument("--identity", type=Path)
    args = cli.parse_args()
    if args.mode == "release-settings":
        with args.manifest.open("x", encoding="utf-8") as out:
            json.dump(release_settings(json.loads(args.container.read_text())), out, sort_keys=True)
    elif args.mode == "test-product":
        print(test_product(args.container, args.manifest))
    elif args.mode == "capture":
        manifest = capture(args.container)
        # Never replace an already captured baseline receipt.
        with args.manifest.open("x", encoding="utf-8") as out:
            json.dump(manifest, out, sort_keys=True, indent=2)
    elif args.mode == "verify":
        print(json.dumps(verify(args.container, json.loads(args.manifest.read_text())), sort_keys=True))
    else:
        require(args.log is not None and args.identity is not None, "Native XCTest log and build identity required")
        result = qualification_receipt(args.container, json.loads(args.manifest.read_text()),
                                       args.log.read_text(errors="replace"))
        result["binaryIdentity"] = binary_identity(args.identity.read_text())
        result["scope"] = "Two flat, single-source, three-clip drafts from a rebuilt Build297 Debug Simulator app, reopened by optimized Release Simulator candidate; fresh Video Editor and Home Photo Studio drafts persisted and reopened"
        print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
