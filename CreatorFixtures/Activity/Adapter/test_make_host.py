"""Adapter drift and scope checks. No generated Swift source goes to disk."""

from pathlib import Path
import runpy
import unittest
from unittest.mock import patch

host = runpy.run_path(str(Path(__file__).with_name("make_host.py")))


class AdapterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.editor = host["EDITOR"].read_text(encoding="utf-8")
        cls.fragment = host["TEMPLATE"].read_text(encoding="utf-8")

    def test_only_one_surface_and_debug_only_startup(self):
        result = host["render"](self.editor, self.fragment)
        self.assertIn(host["DOCK"] + host["BUSY"], result)
        self.assertEqual(result.count(".activityDock("), 1)
        self.assertNotIn("scanStrip(", result)
        self.assertNotIn("EditorNoticeBanner(", result)
        self.assertIn('await fastCrop.restore()\n#if DEBUG\n            if startupTest.contains("--activity-live")', result)
        self.assertNotIn("--activity-live", self.fragment)
        for slot in ("scan", "prepared", "moments", "captions", "border", "scanNotice", "notice"):
            self.assertEqual(result.count("slot: ." + slot + ","), 1)

    def test_new_routes_and_missing_anchors_require_review(self):
        for old in ("showBackgroundMovies=true", "scanResultCount", "struct CropReview {",
                    "scanStrip(compact: phoneLandscape)", "busyOverlay(busy)", "await fastCrop.restore()"):
            with self.subTest(anchor=old), self.assertRaises(ValueError):
                host["render"](self.editor.replace(old, "changed"), self.fragment)

    def test_target_is_new_swift_source_under_fixture(self):
        child = Path("build/ActivityFixture/Live/EditorView.swift")
        with patch("os.path.lexists", return_value=False):
            self.assertEqual(host["target"](child), child)
            self.assertEqual(host["target"](host["ROOT"] / child), child)
            for path in ("App/EditorView.swift", host["EDITOR"], "build/ActivityFixture/../../App/EditorView.swift",
                         "build/ActivityFixtures/Host.swift", "build/ActivityFixture/Host.swift.inc",
                         "build/ActivityFixture/sub/../Host.swift", "build/ActivityFixture/Host:foo.swift"):
                with self.subTest(path=path), self.assertRaises(ValueError):
                    host["target"](path)
        with patch("os.path.lexists", return_value=True), self.assertRaises(FileExistsError):
            host["target"](child)


if __name__ == "__main__":
    unittest.main()
