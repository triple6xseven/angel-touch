"""Synthetic metadata contract tests. Never publish or sign these fixtures."""
import hashlib
import plistlib
import tempfile
import unittest
from pathlib import Path
from zipfile import ZipFile

from make_update_source import BUNDLE, ROOT, source


class ReleaseIdentityTests(unittest.TestCase):
    def make_fixture(self, directory, **overrides):
        ipa = Path(directory) / "fixture.ipa"
        values = {
            "CFBundleIdentifier": BUNDLE,
            "CFBundleExecutable": "AngelTouch",
            "CFBundleDisplayName": "Angel Touch",
            "CFBundleShortVersionString": "0.2.1",
            "CFBundleVersion": "19",
            "MinimumOSVersion": "18.0",
            "NSPhotoLibraryUsageDescription": "Local media",
            "NSSpeechRecognitionUsageDescription": "Local captions",
        }
        values.update(overrides)
        with ZipFile(ipa, "w") as archive:
            archive.writestr("Payload/AngelTouch.app/Info.plist", plistlib.dumps(values))
        return ipa

    def test_exact_identity_and_build_pinned_links(self):
        with tempfile.TemporaryDirectory() as directory:
            ipa = self.make_fixture(directory)
            result = source(ipa, "angel-build-19", "1" * 40)
            self.assertEqual(result["identifier"], "io.github.triple6xseven.zxctouch.source")
            self.assertEqual(result["website"], "https://github.com/triple6xseven/angel-touch")
            app = result["apps"][0]
            self.assertEqual(app["bundleIdentifier"], "io.github.triple6xseven.zxctouch")
            self.assertIn("/angel-touch/", app["iconURL"])
            version = app["versions"][0]
            self.assertEqual(version["downloadURL"], ROOT + "/releases/download/angel-build-19/Angel-Touch-unsigned.ipa")
            self.assertIn(hashlib.sha256(ipa.read_bytes()).hexdigest(), version["localizedDescription"])

    def test_alternate_identity_or_wrong_build_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            alternate = self.make_fixture(directory, CFBundleIdentifier="io.github.triple6xseven.angeltouch")
            with self.assertRaises(ValueError):
                source(alternate, "angel-build-19", "1" * 40)
            correct = self.make_fixture(directory)
            with self.assertRaises(ValueError):
                source(correct, "angel-build-20", "1" * 40)
            wrong_exec = self.make_fixture(directory, CFBundleExecutable="ZXCTouch")
            with self.assertRaises(ValueError):
                source(wrong_exec, "angel-build-19", "1" * 40)


if __name__ == "__main__":
    unittest.main()
