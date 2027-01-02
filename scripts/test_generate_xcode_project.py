import hashlib
import os
import re
import subprocess
import zipfile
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


    def test_runner_reuses_verified_archive_and_rejects_corrupt_cache(self):
        # Exercise the production shell logic with a tiny self-contained
        # archive and an exact fixture digest, not Apple's native binary.
        original = Path(os.environ.get("ANGEL_XCODEGEN_SCRIPT", Path(__file__).with_name("generate-xcode-project.sh")))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "fixture.zip"
            with zipfile.ZipFile(archive, "w") as zipped:
                binary = zipfile.ZipInfo("xcodegen/bin/xcodegen")
                binary.create_system = 3
                binary.external_attr = 0o100755 << 16
                zipped.writestr(binary, '#!/bin/sh\nif [ "$1" = --version ]; then echo "Version: 2.49.1"; else touch project-generated; fi\n')
                zipped.writestr("xcodegen/share/xcodegen/SettingPresets/fixture", "")
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            script = root / "generate.sh"
            script.write_text(re.sub(r"(?m)^digest=[0-9a-f]{64}$", "digest=" + digest, original.read_text()))
            bins = root / "bin"
            bins.mkdir()
            for name, contents in {
                "uname": '#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo arm64;; esac\n',
                "lipo": '#!/bin/sh\nexit 0\n',
                "curl": '#!/bin/sh\n[ ! -e "$TRACE" ] || exit 16\ntouch "$TRACE"\nwhile [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then cp "$FIXTURE" "$2"; exit; fi; shift; done\nexit 1\n',
            }.items():
                path = bins / name
                path.write_text(contents)
                path.chmod(0o755)
            runner = root / "runner"
            runner.mkdir()
            env = {**os.environ, "PATH": str(bins) + ":" + os.environ["PATH"],
                   "RUNNER_TEMP": str(runner), "TRACE": str(root / "downloaded"), "FIXTURE": str(archive)}
            for label in ("baseline", "candidate"):
                project = root / label
                project.mkdir()
                result = subprocess.run(["bash", str(script)], cwd=project, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue((project / "project-generated").is_file())
            cached = runner / ("angel-xcodegen-2.49.1-" + digest + ".zip")
            self.assertEqual(cached.read_bytes(), archive.read_bytes())
            cached.write_bytes(b"corrupt")
            third = root / "third"
            third.mkdir()
            result = subprocess.run(["bash", str(script)], cwd=third, env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("FAILED", result.stdout + result.stderr)
            self.assertFalse((third / "project-generated").exists())
            self.assertEqual(cached.read_bytes(), b"corrupt")
