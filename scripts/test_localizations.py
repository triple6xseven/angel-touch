"""Verify the bundled English and Russian strings without requiring Xcode."""
import json
import plistlib
import re
import unittest
from pathlib import Path


APP = Path(__file__).resolve().parents[1] / "App"
QUOTED = r'"(?:[^"\\]|\\.)*"'
ENTRY = re.compile(rf"({QUOTED})\s*=\s*({QUOTED})\s*;")
SKIP = re.compile(r"(?:\s+|//[^\n]*|/\*.*?\*/)*", re.DOTALL)
FORMAT = re.compile(r"%(?:(\d+)\$)?([-+#0]*\d*(?:\.\d+)?(?:hh|ll|[hljztL])?[@diuoxXfFeEgGaAcsp])")


def placeholders(text):
    # Explicit argument positions let a translation change the word order.
    matches = FORMAT.findall(text.replace("%%", ""))
    return sorted((int(position or i), kind) for i, (position, kind) in enumerate(matches, 1))


class LocalizationTests(unittest.TestCase):
    def strings(self, language, table):
        path = APP / f"{language}.lproj" / f"{table}.strings"
        text = path.read_text(encoding="utf-8-sig")
        entries = {}
        offset = SKIP.match(text).end()
        while offset < len(text):
            entry = ENTRY.match(text, offset)
            self.assertIsNotNone(entry, f"Malformed entry in {path} at offset {offset}")
            key, value = map(json.loads, entry.groups())
            self.assertTrue(key.strip() and value.strip(), f"Empty key or value in {path}: {key!r}")
            self.assertNotIn(key, entries, f"Duplicate key in {path}: {key!r}")
            entries[key] = value
            offset = SKIP.match(text, entry.end()).end()
        return entries

    def bilingual(self, table):
        en, ru = (self.strings(language, table) for language in ("en", "ru"))
        self.assertSetEqual(set(en), set(ru))
        for key in en:
            with self.subTest(table=table, key=key):
                self.assertEqual(placeholders(en[key]), placeholders(ru[key]))
                if placeholders(key):
                    self.assertEqual(placeholders(key), placeholders(en[key]))
        return en, ru

    def test_editor_resources(self):
        en, ru = self.bilingual("Localizable")
        required = {
            "StudioStart.swift": ("Video editor", "Photo studio"),
            "PhotoStudio.swift": ("Pick a photo", "Export photo"),
            "PhotoStage.swift": ("Photo preview",),
            "StudioControls.swift": ("Remove background", "background.clear", "crop.original"),
            "StudioJPEG.swift": ("JPEG copy", "Share JPEG"),
            "MotionMenu.swift": ("motion.punch", "Close gaps"),
            "LocalPrivacy.swift": ("Privacy and storage", "Clear analysis cache",
                                   "Analysis cache on disk", "Session cache entries", "Cache size unavailable", "Couldn’t clear the cache.",
                                   "privacy.processing", "privacy.providers", "privacy.retention",
                                   "privacy.exports", "privacy.analysis", "privacy.permissions",
                                   "privacy.links", "Project support on GitHub"),
            "ProjectLibrary.swift": ("New project", "Search projects"),
            "EditorView.swift": ("Split here", "Auto captions"),
        }
        for filename, keys in required.items():
            source = (APP / filename).read_text(encoding="utf-8")
            for key in keys:
                with self.subTest(filename=filename, key=key):
                    self.assertIn(f'"{key}"', source)
                    self.assertIn(key, en)
                    self.assertNotEqual(ru[key], en[key])
                    if re.fullmatch(r"[a-z][A-Za-z0-9]*(?:\.[A-Za-z0-9]+)+", key):
                        self.assertNotEqual(en[key], key)

    def test_activity_widget_resources(self):
        en, ru = self.bilingual("StudioActivity")
        for key in ("Floating task widget", "Show all tasks", "Hide widget", "Dismiss",
                    "Export queue paused · %lld waiting", "Resume or stop the queue to unlock media tasks."):
            self.assertIn(key, en)
            self.assertNotEqual(en[key], ru[key])

    def test_export_studio_resources(self):
        en, ru = self.bilingual("ExportStudio")
        for key in ("Start queued exports", "Start the saved jobs without exporting your open timeline again.", "Finish the current media task and try again."):
            self.assertIn(key, en)
            self.assertNotEqual(en[key], ru[key])

    def test_backup_originals_resources(self):
        self.bilingual("BackupOriginals")

    def test_privacy_manifest(self):
        manifest = plistlib.loads((APP / "PrivacyInfo.xcprivacy").read_bytes())
        self.assertIs(manifest["NSPrivacyTracking"], False)
        self.assertEqual(manifest["NSPrivacyTrackingDomains"], [])
        self.assertEqual(manifest["NSPrivacyCollectedDataTypes"], [])
        reason_entries = manifest["NSPrivacyAccessedAPITypes"]
        reasons = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"])
                   for e in reason_entries}
        self.assertEqual(len(reasons), len(reason_entries))
        self.assertEqual(reasons, {
            "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1", "DDA9.1", "3B52.1"},
            "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1"},
            "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1"},
            "NSPrivacyAccessedAPICategoryDiskSpace": {"E174.1"},
        })

    def test_permission_resources(self):
        en, ru = self.bilingual("InfoPlist")
        project = (APP.parent / "project.yml").read_text(encoding="utf-8")
        required = {"NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription",
                    "NSSpeechRecognitionUsageDescription"}
        declared = set(re.findall(r"INFOPLIST_KEY_(NS\w+UsageDescription):", project))
        self.assertLessEqual(required, declared)
        self.assertLessEqual(declared, set(en))
        for key in required:
            self.assertNotEqual(en[key], ru[key])


if __name__ == "__main__":
    unittest.main()
