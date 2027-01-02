"""Check which native fixtures may restore the demo editing graph."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class SimulatorLaunchRoutesTests(unittest.TestCase):
    def test_only_editor_fixtures_restore_demo_workspace(self):
        default_script = Path(__file__).with_name("capture-simulator.sh")
        script = Path(os.environ.get("ANGEL_CAPTURE_SCRIPT", default_script)).read_text()
        launch = script[script.index("launch() {"):script.index("assert_alive() {")]
        cases = [
            ([], False),
            (["--angel-startup-private"], False),
            (["--angel-startup-resume"], False),
            (["--angel-startup-interrupted"], False),
            (["--angel-picker-seed"], False),
            (["--angel-fast-crop-home-demo"], False),
            (["--angel-markup-demo"], False),
            (["--angel-home-demo"], False),
            (["--angel-export-studio-smoke"], False),
            (["--angel-theme-demo", "--angel-projects-demo"], True),
            (["--zxc-demo", "--zxc-smoke"], True),
            (["--angel-sequence-demo"], True),
        ]
        with tempfile.TemporaryDirectory() as directory:
            for args, demo in cases:
                with self.subTest(args=args):
                    trace = Path(directory) / "args"
                    shell = '''
set -euo pipefail
DEVICE=disposable
BUNDLE_ID=io.github.triple6xseven.zxctouch
xcrun() {
  printf '%s\\n' "$@" > "$TRACE"
  printf '%s: 12345\\n' "$BUNDLE_ID"
}
''' + launch + '\nlaunch "$@"\n[[ "$PID" == "12345" ]]'
                    subprocess.run(["bash", "-c", shell, "test", *args],
                                   env={**os.environ, "TRACE": str(trace)},
                                   capture_output=True, check=True)
                    expected = ["simctl", "launch", "disposable", "io.github.triple6xseven.zxctouch"]
                    if demo:
                        expected.append("--angel-use-demo-workspace")
                    self.assertEqual(trace.read_text().splitlines(), expected + args)

    def test_blocking_media_proofs_run_before_expensive_ui_and_ocr(self):
        default_script = Path(__file__).with_name("capture-simulator.sh")
        script = Path(os.environ.get("ANGEL_CAPTURE_SCRIPT", default_script)).read_text()
        export = script.index("launch --angel-export-studio-smoke")
        speed = script.index("launch --angel-speed-smoke")
        combined = script.index('[[ "$EXPORT_STUDIO_STATUS" -eq 0 && "$SPEED_STATUS" -eq 0 ]]')
        mounted = script.index("run_mounted_gestures || MOUNTED_GESTURES_STATUS=$?")
        expensive = script.index("launch --zxc-demo --zxc-smoke --zxc-highlight-smoke")
        self.assertLess(export, speed)
        self.assertLess(speed, combined)
        self.assertLess(combined, mounted)
        seed = script.index("launch --angel-picker-seed")
        addmedia = script.index('xcrun simctl addmedia "$DEVICE"')
        self.assertLess(combined, seed)
        self.assertLess(seed, addmedia)
        self.assertLess(addmedia, mounted)
        self.assertLess(mounted, expensive)
        ui_gate = script.index('[[ "$MOUNTED_GESTURES_STATUS" -eq 0 ]]')
        self.assertLess(mounted, ui_gate)
        self.assertLess(ui_gate, expensive)
        self.assertEqual(script.count("launch --angel-export-studio-smoke"), 1)
        self.assertEqual(script.count("launch --angel-speed-smoke"), 1)


    def test_mounted_suites_restart_disposable_simulator_without_erasing_state(self):
        script = Path(__file__).with_name("capture-simulator.sh").read_text()
        helper = script[script.index("reboot_for_mounted_suite() {"):script.index("run_mounted_gestures() {")]
        with tempfile.TemporaryDirectory() as directory:
            trace = Path(directory) / "trace"
            shell = """
set -euo pipefail
DEVICE=disposable
xcrun() { printf '%s\n' "$*" >> "$TRACE"; }
""" + helper + '\nreboot_for_mounted_suite picker'
            subprocess.run(["bash", "-c", shell], env={**os.environ,"TRACE":str(trace)},
                           capture_output=True, check=True)
            self.assertEqual(trace.read_text().splitlines(),
                             ["simctl shutdown disposable", "simctl boot disposable",
                              "simctl bootstatus disposable -b"])
            trace.unlink()
            fail_boot = shell.replace("xcrun() {", "xcrun() { [[ \"$2\" != boot ]] || { echo \"$*\" >> \"$TRACE\"; return 1; };")
            self.assertNotEqual(fail_boot, shell)
            result = subprocess.run(["bash", "-c", fail_boot],
                                    env={**os.environ,"TRACE":str(trace)},
                                    capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(trace.read_text().splitlines(),
                             ["simctl shutdown disposable", "simctl boot disposable"])
        # Boot readiness is mandatory for every target, with no silent fallback.
        for suite in ["picker","playlist","gestures"]:
            self.assertIn(f"reboot_for_mounted_suite {suite} || return 1", script)

    def test_release_upgrade_and_debug_capture_are_independent_hard_gates(self):
        workflow = Path(__file__).resolve().parents[1].joinpath(".github/workflows/ios.yml").read_text()
        release = workflow.index("- name: Qualify in-place upgrade on optimized Release Simulator")
        capture = workflow.index("- name: Capture actual Simulator screens and render smoke receipt")
        self.assertLess(release, capture)
        self.assertIn("id: debug_simulator_build", workflow)
        self.assertIn("if: ${{ !cancelled() && steps.debug_simulator_build.outcome == 'success' }}",
                      workflow[capture:capture+320])
        self.assertNotIn("continue-on-error:", workflow[release:capture+300])


if __name__ == "__main__":
    unittest.main()
