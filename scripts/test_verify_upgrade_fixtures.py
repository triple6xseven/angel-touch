import json
import os
import plistlib
import subprocess
from pathlib import Path
import tempfile
import unittest
import uuid

from verify_upgrade_fixtures import capture, verify, qualification_receipt, binary_identity, test_product, release_settings


class UpgradeFixtureTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / self.uid()
        self.root.mkdir()
        self.support = self.root / "Library" / "Application Support"
        self.docs = self.support / "ZXCWorkspace"
        self.docs.mkdir(parents=True)
        self.photo = self.fixture("image")
        self.movie = self.fixture("video")
        self.lineage = self.support / "AngelUpgradeContinuity.bin"
        self.lineage.write_bytes(uuid.uuid4().bytes + uuid.uuid4().bytes)
        self.before = capture(self.root)

    @staticmethod
    def uid():
        return str(uuid.uuid4()).upper()

    def fixture(self, kind, clips=3):
        project_id, asset = self.uid(), self.uid()
        name = "source.png" if kind == "image" else "source.mov"
        original = self.support / "ZXC-Media" / asset / "original" / name
        original.parent.mkdir(parents=True)
        original.write_bytes((kind + " sample bytes").encode())
        doc = self.docs / ("draft-" + project_id + ".json")
        doc.write_text(json.dumps({"assets": [{"id": asset, "kind": kind, "filename": name}],
                                  "clips": [{"id": self.uid(), "assetID": asset} for _ in range(clips)]}))
        return doc, original

    def native_log(self, fresh_id, photo_id=None):
        return "\n".join(["Test Case '-[AngelTouchUpgradeUITests.UpgradePlaybackTests testNativeInPlaceUpgradeOldProjectsAndFreshImport]' passed (31.200 seconds).",
                          *["ANGEL_UPGRADE_OPENED|" + d["projectID"] + "|" + d["kind"] for d in self.before["drafts"]],
                          "ANGEL_UPGRADE_FRESH_IMPORT|" + fresh_id] + (["ANGEL_UPGRADE_FRESH_PHOTO_STUDIO|" + photo_id] if photo_id else []))

    def test_receipt_requires_actual_opened_ids_and_distinct_saved_video(self):
        fresh, _ = self.fixture("video", clips=1)
        fresh_id = fresh.stem.removeprefix("draft-")
        photo, _ = self.fixture("image", clips=1)
        photo_id = photo.stem.removeprefix("draft-")
        log = self.native_log(fresh_id, photo_id)
        self.assertTrue(qualification_receipt(self.root, self.before, log)["ok"])
        with self.assertRaisesRegex(ValueError, "do not match baseline"):
            qualification_receipt(self.root, self.before, log.replace(self.before["drafts"][0]["projectID"], self.uid()))
        with self.assertRaisesRegex(ValueError, "did not pass"):
            qualification_receipt(self.root, self.before, log.replace("passed", "failed"))
        with self.assertRaisesRegex(ValueError, "distinct fresh import"):
            qualification_receipt(self.root, self.before, self.native_log(self.before["drafts"][0]["projectID"], photo_id))
        fresh.unlink()
        with self.assertRaisesRegex(ValueError, "Missing or empty fixture"):
            qualification_receipt(self.root, self.before, log)

    def test_receipt_rejects_failure_and_extra_project(self):
        fresh, _ = self.fixture("video", clips=1)
        fresh_id = fresh.stem.removeprefix("draft-")
        photo, _ = self.fixture("image", clips=1)
        photo_id = photo.stem.removeprefix("draft-")
        log = self.native_log(fresh_id, photo_id)
        self.assertTrue(qualification_receipt(self.root, self.before, log)["ok"])
        with self.assertRaisesRegex(ValueError, "did not pass"):
            qualification_receipt(self.root, self.before, log.replace("passed (", "not passed ("))
        with self.assertRaisesRegex(ValueError, "did not pass"):
            qualification_receipt(self.root, self.before, log + "\n" + log.splitlines()[0].replace("passed", "failed"))
        with self.assertRaisesRegex(ValueError, "do not match baseline"):
            qualification_receipt(self.root, self.before, log + "\n" + log.splitlines()[1])
        self.fixture("image", clips=1)
        with self.assertRaisesRegex(ValueError, "Unexpected additional project"):
            qualification_receipt(self.root, self.before, log)

    def test_receipt_requires_distinct_saved_photo_studio_and_relaunch(self):
        fresh, _ = self.fixture("video", clips=1)
        fresh_id = fresh.stem.removeprefix("draft-")
        photo, _ = self.fixture("image", clips=1)
        photo_id = photo.stem.removeprefix("draft-")
        log = self.native_log(fresh_id, photo_id)
        result = qualification_receipt(self.root, self.before, log)
        self.assertEqual(result["freshPhotoStudioID"], photo_id)
        for bad in (log.replace("ANGEL_UPGRADE_FRESH_PHOTO_STUDIO|" + photo_id, ""),
                    log.replace(photo_id, fresh_id),
                    log + "\nANGEL_UPGRADE_FRESH_PHOTO_STUDIO|" + photo_id):
            with self.assertRaisesRegex(ValueError, "distinct fresh Photo Studio"):
                qualification_receipt(self.root, self.before, bad)
        photo.unlink()
        with self.assertRaisesRegex(ValueError, "Missing or empty fixture"):
            qualification_receipt(self.root, self.before, log)

    def test_product_rejects_other_target_and_duplicate_specs(self):
        products = self.root / "products"
        app = products / "Debug-iphonesimulator" / "AngelTouch.app"
        app.mkdir(parents=True)
        other = products / "Other.app"
        other.mkdir()
        spec = products / "Upgrade.xctestrun"
        with spec.open("wb") as f:
            plistlib.dump({"TestConfigurations": [{"TestTargets": [{"UITargetAppPath":
                "__TESTROOT__/Debug-iphonesimulator/AngelTouch.app"}]}]}, f)
        self.assertEqual(test_product(products, app), spec.resolve(strict=True))
        # macOS temp roots can appear under /var and /private/var.
        alias = self.root / "products-alias"
        alias.symlink_to(products, target_is_directory=True)
        self.assertEqual(test_product(alias, alias / "Debug-iphonesimulator" / "AngelTouch.app"), (alias / spec.name).resolve(strict=True))
        with self.assertRaisesRegex(ValueError, "another app"):
            test_product(products, other)
        (products / "Duplicate.xctestrun").write_bytes(spec.read_bytes())
        with self.assertRaisesRegex(ValueError, "one generated"):
            test_product(products, app)

    def test_binary_identity_rejects_reinstalled_or_missing_executable(self):
        old, new = "a" * 64, "b" * 64
        evidence = "\n".join(["candidate-configuration=Release", f"baseline-executable={old}", f"baseline-installed={old}",
                              f"candidate-executable={new}", f"candidate-installed={new}",
                              f"candidate-before-tests={new}", f"candidate-after-tests={new}"])
        self.assertTrue(binary_identity(evidence)["sameExecutableBeforeAndAfterXCTest"])
        for key in ("candidate-installed", "candidate-before-tests", "candidate-after-tests"):
            with self.assertRaisesRegex(ValueError, key):
                binary_identity(evidence.replace(f"{key}={new}", f"{key}={old}"))
        with self.assertRaisesRegex(ValueError, "candidate-after-tests"):
            binary_identity(evidence.rsplit("\n", 1)[0])
        with self.assertRaisesRegex(ValueError, "indistinguishable"):
            binary_identity(evidence.replace(new, old))

    def test_release_settings_reject_debug_and_wrong_platform(self):
        settings = {"CONFIGURATION": "Release", "SWIFT_OPTIMIZATION_LEVEL": "-O", "PLATFORM_NAME": "iphonesimulator"}
        self.assertEqual(release_settings([{"target": "AngelTouch", "buildSettings": settings}])["configuration"], "Release")
        for overrides in ({"SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG"}, {"OTHER_SWIFT_FLAGS": "-D DEBUG"}, {"OTHER_SWIFT_FLAGS": "-DDEBUG"},
                          {"SWIFT_OPTIMIZATION_LEVEL": "-Onone"}, {"CONFIGURATION": "Debug"}, {"PLATFORM_NAME": "iphoneos"}):
            with self.assertRaises(ValueError):
                release_settings([{"target": "AngelTouch", "buildSettings": settings | overrides}])

    def test_exact_persisted_bytes_and_extra_fresh_import(self):
        self.fixture("image")  # an additional fresh picker import is allowed
        self.assertTrue(verify(self.root, self.before)["ok"])

    def test_same_size_original_mutation_rejected(self):
        original = self.movie[1]
        original.write_bytes(b"!" + original.read_bytes()[1:])
        with self.assertRaisesRegex(ValueError, "Old draft/source changed"):
            verify(self.root, self.before)

    def test_document_rewrite_rejected_on_read_only_open(self):
        with self.photo[0].open("a") as writer:
            writer.write("\n")
        with self.assertRaisesRegex(ValueError, "Old draft/source changed"):
            verify(self.root, self.before)

    def test_relocated_container_preserves_exact_lineage_and_bytes(self):
        target = self.root.with_name(self.uid())
        self.root.rename(target)
        self.assertFalse(self.root.exists())
        result = verify(target, self.before)
        self.assertTrue(result["ok"])
        self.assertEqual(result["containerID"], target.name)
        self.assertEqual(result["baselineContainerID"], self.root.name)
        self.assertEqual(result["lineage"], self.before["lineage"])
        self.assertTrue(result["containerRelocated"])

    def test_recreated_container_rejected_even_with_same_draft_bytes(self):
        target = self.root.with_name(self.uid())
        self.root.rename(target)
        witness = target / "Library" / "Application Support" / self.lineage.name
        witness.write_bytes(b"X" * 32)
        with self.assertRaisesRegex(ValueError, "lineage changed"):
            verify(target, self.before)
        witness.unlink()
        with self.assertRaisesRegex(ValueError, "Missing or empty fixture"):
            verify(target, self.before)

    def test_resolver_requeries_after_stale_path_then_uses_live_container(self):
        target = self.root.with_name(self.uid())
        missing = self.root
        self.root.rename(target)
        empty = self.root.with_name(self.uid())
        empty.mkdir()
        counter = Path(self.tmp.name) / "attempts"
        counter.write_text("0")
        script = Path(__file__).with_name("run-upgrade-qualification.sh").read_text()
        start = script.index("resolve_current_data() {")
        end = script.index("\n# Normal launch", start)
        fixture = r'''
xcrun() {
  local n
  n=$(cat "$COUNTER")
  n=$((n+1)); printf '%s' "$n" > "$COUNTER"
  case "$n" in
    1) printf '%s\n' "$MISSING";;
    2) printf '%s\n' "$EMPTY";;
    *) printf '%s\n' "$LIVE";;
  esac
}
sleep() { :; }
DEVICE=fixture
BUNDLE=fixture
'''
        env = os.environ | {"COUNTER": str(counter), "MISSING": str(missing), "EMPTY": str(empty), "LIVE": str(target)}
        result = subprocess.run(["bash", "-c", fixture + script[start:end] + "\nresolve_current_data"], env=env, text=True, capture_output=True, check=True)
        self.assertEqual(result.stdout.strip(), str(target))
        self.assertEqual(counter.read_text(), "4")
        self.assertTrue(verify(Path(result.stdout.strip()), self.before)["ok"])

    def test_lineage_symlink_rejected_even_if_bytes_match(self):
        other = self.root / "other-marker"
        self.lineage.rename(other)
        self.lineage.symlink_to(other)
        with self.assertRaisesRegex(ValueError, "Symlink"):
            verify(self.root, self.before)

    def test_missing_original_is_not_a_usable_old_draft(self):
        self.movie[1].unlink()
        with self.assertRaisesRegex(ValueError, "Missing or empty fixture"):
            verify(self.root, self.before)

    def test_path_escape_in_draft_is_rejected(self):
        doc = self.photo[0]
        data = json.loads(doc.read_text())
        data["assets"][0]["filename"] = "../../outside.png"
        doc.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "Invalid source basename"):
            verify(self.root, self.before)

    def test_symlink_original_rejected_even_if_bytes_match(self):
        original = self.movie[1]
        target = self.root / "other.mov"
        target.write_bytes(original.read_bytes())
        original.unlink()
        original.symlink_to(target)
        with self.assertRaisesRegex(ValueError, "Symlink"):
            verify(self.root, self.before)


if __name__ == "__main__":
    unittest.main()
