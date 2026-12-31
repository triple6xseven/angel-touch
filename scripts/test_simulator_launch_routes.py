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


if __name__ == "__main__":
    unittest.main()
