"""Read-only evidence comparing disposable Simulator drafts across an install.

This never copies or repairs app data. Capture after the rebuilt prior app
has saved its photo/video fixtures, verify after the candidate has explicitly
reopened both. Native playback evidence is a separate required witness.
"""
import argparse
import hashlib
import json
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


def capture(root):
    root = root.resolve(strict=True)
    folder = root / "Library" / "Application Support" / "ZXCWorkspace"
    ids = sorted(p.stem.removeprefix("draft-") for p in folder.glob("draft-*.json"))
    require(len(ids) == 2, "Expected exactly two old app fixtures on fresh Simulator")
    drafts = [read_draft(root, item) for item in ids]
    require({d["kind"] for d in drafts} == {"image", "video"}, "Expected one photo and one video fixture")
    return {"containerID": root.name, "drafts": drafts}


def verify(root, before):
    root = root.resolve(strict=True)
    require(root.name == before["containerID"], "App data container changed; not an in-place upgrade")
    drafts = before["drafts"]
    require(len(drafts) == 2 and {d["kind"] for d in drafts} == {"image", "video"}, "Invalid baseline manifest")
    require(len({d["projectID"] for d in drafts}) == 2, "Duplicate baseline ID")
    for old in drafts:
        require(read_draft(root, old["projectID"]) == old, "Old draft/source changed: " + old["projectID"])
    return {"ok": True, "containerID": root.name, "drafts": drafts}


def qualification_receipt(root, before, log):
    root = root.resolve(strict=True)
    verify(root, before)
    require(re.search(r"testNativeInPlaceUpgradeOldProjectsAndFreshImport.*passed", log) is not None
            and "** TEST FAILED **" not in log, "Native upgrade test did not pass")
    opened = set(re.findall(r"ANGEL_UPGRADE_OPENED\|([A-F0-9-]{36})\|(image|video)", log))
    require(opened == {(d["projectID"], d["kind"]) for d in before["drafts"]},
            "Actual reopened project IDs do not match baseline")
    fresh = set(re.findall(r"ANGEL_UPGRADE_FRESH_IMPORT\|([A-F0-9-]{36})", log))
    require(len(fresh) == 1 and not fresh & {d["projectID"] for d in before["drafts"]},
            "Missing distinct fresh import")
    fresh_id = fresh.pop()
    require(read_draft(root, fresh_id, expected_clips=1)["kind"] == "video", "Fresh import is not a saved video")
    return {"ok": True, "witness": "REBUILT_BASELINE_UPGRADE_V1", "opened": sorted(opened),
            "freshImportID": fresh_id, "oldBytesUnchanged": True}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("mode", choices=("capture", "verify", "receipt"))
    cli.add_argument("container", type=Path)
    cli.add_argument("manifest", type=Path)
    cli.add_argument("--log", type=Path)
    args = cli.parse_args()
    if args.mode == "capture":
        manifest = capture(args.container)
        # Never replace an already captured baseline receipt.
        with args.manifest.open("x", encoding="utf-8") as out:
            json.dump(manifest, out, sort_keys=True, indent=2)
    elif args.mode == "verify":
        print(json.dumps(verify(args.container, json.loads(args.manifest.read_text())), sort_keys=True))
    else:
        require(args.log is not None, "Native XCTest log required")
        print(json.dumps(qualification_receipt(args.container, json.loads(args.manifest.read_text()),
                                               args.log.read_text(errors="replace")), sort_keys=True))


if __name__ == "__main__":
    main()
