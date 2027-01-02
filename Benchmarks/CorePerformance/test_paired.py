#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Portable orchestration regressions; no Swift installation required."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import wave

from paired import compare


class PairedTests(unittest.TestCase):
    def core(self, folder, altered=None, bad_metric=None):
        (folder / "fixture.json").write_text("fixture")
        seen = []

        def fake(args, check):
            label, _, source, timings, witness, count = args
            seen.append(label)
            Path(timings).write_text(json.dumps({"x": [bad_metric if bad_metric is not None else len(seen)]}))
            Path(witness).write_bytes(b"bad" if altered == len(seen) else b"same")
        with patch("paired.subprocess.run", side_effect=fake):
            compare(folder, {"base": "base", "head": "head"}, 4, "core")
        return seen

    def test_alternating_order_and_raw_pair_alignment(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            self.assertEqual(self.core(folder), ["base", "head", "head", "base"]*2)
            self.assertEqual(json.loads((folder/"timings-base.json").read_text()), {"x": [1, 4, 5, 8]})
            self.assertEqual(json.loads((folder/"timings-head.json").read_text()), {"x": [2, 3, 6, 7]})
            self.assertEqual((folder/"witness-base.json").read_bytes(), (folder/"witness-head.json").read_bytes())

    def test_intermediate_mismatch_cannot_be_hidden_by_last_output(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            with self.assertRaisesRegex(ValueError, "witness differs"):
                self.core(folder, altered=2)
            self.assertFalse((folder/"paired-method.json").exists())
            self.assertFalse((folder/"result.json").exists())

    def test_nonfinite_or_zero_timing_rejected(self):
        for number in [float("nan"), float("inf"), 0]:
            with tempfile.TemporaryDirectory() as root:
                with self.assertRaisesRegex(ValueError, "finite positive"):
                    self.core(Path(root), bad_metric=number)

    def test_wav_validates_every_output_not_only_last(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            with wave.open(str(folder/"source.wav"), "wb") as w:
                w.setparams((1, 2, 48000, 0, "NONE", "not compressed"))
                w.writeframes(b"\x01\x02")
            for name in ("identity.txt", "toolchain.txt", "host.txt"):
                (folder/name).write_text("base=base\nhead=head\n" if name == "identity.txt" else "test")
            seen = []

            def fake(args, check):
                label, source, output_dir, timings, count = args
                seen.append(label)
                Path(timings).write_text("[1.0]")
                dest = Path(output_dir)/"copy-01.wav"
                dest.write_bytes(Path(source).read_bytes())
                if len(seen) == 2:
                    with dest.open("r+b") as f:
                        f.seek(-2, 2)
                        f.write(b"\x02\x01")
            with patch("paired.subprocess.run", side_effect=fake):
                with self.assertRaisesRegex(ValueError, "PCM changed"):
                    compare(folder, {"base": "base", "head": "head"}, 2, "wav")
            self.assertFalse((folder/"result.json").exists())


if __name__ == "__main__":
    unittest.main()
