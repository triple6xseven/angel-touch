import struct
import subprocess
from unittest.mock import patch
import tempfile
import unittest
from pathlib import Path

from normalize_landscape_capture import normalize, png_dimensions


class NormalizeLandscapeCaptureTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.marker = self.root / "scene"
        self.marker.write_text("landscapeRight 750.0x320.0")
        self.raw = self.root / "raw.png"
        self.target = self.root / "target.png"

    @staticmethod
    def header(path, width, height):
        # Header-only unit fixture; the end-to-end runner uses actual PNGs.
        path.write_bytes(b"\x89PNG\r\n\x1a\n" + struct.pack(">I", 13) + b"IHDR" + struct.pack(">II", width, height))

    def test_native_landscape_is_copied(self):
        self.header(self.raw, 2622, 1206)
        self.assertEqual(normalize(self.marker, self.raw, self.target), (2622, 1206))
        self.assertEqual(self.raw.read_bytes(), self.target.read_bytes())

    def test_portrait_raster_requires_observed_landscape_scene(self):
        self.header(self.raw, 1206, 2622)
        original = self.raw.read_bytes()
        calls = []
        def rotate(raw, target):
            calls.append(png_dimensions(raw))
            self.header(target, 2622, 1206)
        self.assertEqual(normalize(self.marker, self.raw, self.target, rotate=rotate), (2622, 1206))
        self.assertEqual(calls, [(1206, 2622)])
        self.assertEqual(self.raw.read_bytes(), original)
        for marker in ["portrait 320x750", "750x320", "landscapeRight 320x750", "landscapeRight 750x0", "landscapeRight 499x300"]:
            self.marker.write_text(marker)
            with self.assertRaises(ValueError):
                normalize(self.marker, self.raw, self.target, rotate=rotate)
        self.assertEqual(len(calls), 1)

    def test_wrong_dimensions_and_overwrite_rejected(self):
        self.header(self.raw, 1206, 2622)
        with self.assertRaises(ValueError):
            normalize(self.marker, self.raw, self.target, rotate=lambda _raw, target: self.header(target, 1206, 2622))
        with self.assertRaises(ValueError):
            normalize(self.marker, self.raw, self.raw)


    def test_timed_out_rotation_rejects_partial_result_and_preserves_raw(self):
        self.header(self.raw, 1206, 2622)
        original = self.raw.read_bytes()
        def stall(cmd, *, check, timeout):
            self.assertTrue(check)
            self.assertEqual(timeout, 60)
            self.header(self.target, 2622, 1206)
            raise subprocess.TimeoutExpired(cmd, timeout)
        with patch("normalize_landscape_capture.subprocess.run", side_effect=stall):
            with self.assertRaisesRegex(RuntimeError, "rotation timed out"):
                normalize(self.marker, self.raw, self.target)
        self.assertFalse(self.target.exists())
        self.assertEqual(self.raw.read_bytes(), original)
