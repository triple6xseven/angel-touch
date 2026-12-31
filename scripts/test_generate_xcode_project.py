import subprocess
import tempfile
import unittest
from pathlib import Path


class XcodeGenPinTests(unittest.TestCase):
    def test_tampered_archive_is_rejected_without_extraction_or_execution(self):
        script = Path(__file__).with_name("generate-xcode-project.sh")
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "xcodegen.zip"
            archive.write_bytes(b"not the upstream pinned release")
            result = subprocess.run(["bash", str(script), "--verify-only", str(archive)],
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(list(Path(directory).iterdir()), [archive])
            self.assertIn("FAILED", result.stdout + result.stderr)
