"""Adapter drift and scope checks. No generated Swift source goes to disk."""

from pathlib import Path
import runpy
import unittest
from unittest.mock import patch

host = runpy.run_path(str(Path(__file__).with_name("make_host.py")))

# Reproduce the small set of #54 anchors on a checkout without that branch.
# The remaining two protected regions come from the checked-out EditorView.
BATCH = """                if homeVisible {
                    HStack { Spacer(minLength: 0); batchStatus }.padding(.horizontal, 12)
                }
"""
LIFECYCLE = "        .modifier(OptionalBatchLifecycle(controller: services.batch))\n"
INSET = "        .safeAreaInset(edge: .top, spacing: 0) {\n            VStack(spacing: 0) {\n"


class AdapterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.editor = host["EDITOR"].read_text(encoding="utf-8")
        cls.fragment = host["TEMPLATE"].read_text(encoding="utf-8")

    def scene_source(self):
        if "EditorWorkspaceServices" in self.editor:
            return self.editor
        ownership = """final class EditorWorkspaceServices: ObservableObject {}
struct EditorWorkspaceScene: View {
    var body: some View {
        Group {
            if services.primaryScene == identifier {
                EditorView(services: services)
            }
        }.onAppear { services.claimScene(identifier) }
            .onDisappear { services.releaseScene(identifier) }
    }
}
struct EditorView: View {
    @MainActor init(services: EditorWorkspaceServices) {
    }
"""
        return (self.editor.replace("struct EditorView: View {\n", ownership)
                .replace(INSET, LIFECYCLE + INSET + BATCH)
                .replace("await fastCrop.restore()\n#if DEBUG", "await fastCrop.restore()\n\n#if DEBUG"))

    def test_only_one_surface_and_debug_only_startup(self):
        result = host["render"](self.editor, self.fragment)
        self.assertIn(host["DOCK"] + host["BUSY"], result)
        self.assertEqual(result.count(".activityDock("), 1)
        self.assertNotIn("scanStrip(", result)
        self.assertNotIn("EditorNoticeBanner(", result)
        self.assertRegex(result, r'await fastCrop\.restore\(\)\n\n?#if DEBUG\n +if startupTest\.contains\("--activity-live"\)')
        self.assertEqual(result.count("final class ActivityFixtureWorkspace:"), 1)
        if "EditorWorkspaceServices" not in self.editor:
            self.assertIn("var editor: some View { EditorView() }", result)
            self.assertNotIn("EditorWorkspaceServices", result)
        self.assertNotIn("--activity-live", self.fragment)
        for slot in ("scan", "prepared", "moments", "captions", "border", "scanNotice", "notice"):
            self.assertEqual(result.count("slot: ." + slot + ","), 1)

    def test_batch_tile_and_primary_scene_survive(self):
        source = self.scene_source()
        result = host["render"](source, self.fragment)
        self.assertIn(LIFECYCLE + INSET + BATCH + "            }\n        }\n" + host["DOCK"] + host["BUSY"], result)
        self.assertEqual(result.count("batchStatus"), source.count("batchStatus"))
        start = "struct EditorWorkspaceScene: View {"
        self.assertIn(source[source.index(start):source.index("struct EditorView: View {")], result)
        self.assertEqual(result.count("private lazy var services = EditorWorkspaceServices()"), 1)
        self.assertIn("var editor: some View { EditorWorkspaceScene(services: services) }", result)
        self.assertNotIn("var editor: some View { EditorView() }", result)
        self.assertNotIn("EditorNoticeBanner(", result)
        self.assertNotIn("scanStrip(", result)
        self.assertEqual(result.count("--activity-live"), 1)

    def test_incomplete_or_unreviewed_scene_routes_fail_closed(self):
        source = self.scene_source()
        for marker in (BATCH, LIFECYCLE, "struct EditorWorkspaceScene: View {",
                       "if services.primaryScene == identifier {", "EditorView(services: services)",
                       "services.claimScene(identifier)", "services.releaseScene(identifier)",
                       "init(services: EditorWorkspaceServices)", "batchStatus }.padding"):
            self.assertIn(marker, source)
            with self.subTest(marker=marker), self.assertRaises(ValueError):
                host["render"](source.replace(marker, ""), self.fragment)
        for marker in (BATCH, "await fastCrop.restore()", 'let startupTest = ProcessInfo.processInfo.arguments'):
            with self.subTest(duplicate=marker), self.assertRaises(ValueError):
                host["render"](source.replace(marker, marker + marker), self.fragment)

    def test_new_routes_and_missing_anchors_require_review(self):
        for old in ("showBackgroundMovies=true", "scanResultCount", "struct CropReview {",
                    "scanStrip(compact: phoneLandscape)", "busyOverlay(busy)", "await fastCrop.restore()"):
            with self.subTest(anchor=old), self.assertRaises(ValueError):
                host["render"](self.editor.replace(old, "changed"), self.fragment)

    def test_no_second_mount_or_non_debug_seed(self):
        rendered = host["render"](self.editor, self.fragment)
        for source, fragment in ((rendered, self.fragment), (self.editor, self.fragment * 2),
                                 (self.editor + "--activity-live", self.fragment),
                                 (self.editor, self.fragment + "--activity-live")):
            with self.assertRaises(ValueError):
                host["render"](source, fragment)
        for join in ("\n#if RELEASE\n", "\n            startAnotherTask()\n#if DEBUG\n"):
            altered = self.editor.replace("await fastCrop.restore()", "await fastCrop.restore()" + join)
            with self.subTest(join=join), self.assertRaises(ValueError):
                host["render"](altered, self.fragment)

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
