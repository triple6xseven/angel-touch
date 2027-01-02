#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Alternate revision order, verify every retained measured output outside timing."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import statistics
import subprocess
import wave


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def pcm(path):
    h = hashlib.sha256()
    with wave.open(str(path), "rb") as w:
        params = w.getparams()[:4]
        for block in iter(lambda: w.readframes(262144), b""):
            h.update(block)
    return params, h.hexdigest()


def samples(path, kind):
    result = json.loads(path.read_text())
    if kind == "wav":
        result = {"wave_tag_verified_copy": result}
    if not isinstance(result, dict) or not result:
        raise ValueError("Missing benchmark metrics")
    for value in result.values():
        if (not isinstance(value, list) or len(value) != 1
                or type(value[0]) not in (int, float)
                or not math.isfinite(value[0]) or value[0] <= 0):
            raise ValueError("Expected one finite positive measurement per metric")
    return result


def compare(folder, commands, repeats, kind):
    """A fresh subdirectory per invocation; refuse partial/mismatched results."""
    if not 1 <= repeats <= 20:
        raise ValueError("Repeat bound")
    initial = "base"
    order = []
    timings = {"base": {}, "head": {}}
    expected = None
    original = folder / ("source.wav" if kind == "wav" else "fixture.json")
    original_hash = digest(original)
    original_pcm = pcm(original) if kind == "wav" else None
    measured_wav_hashes = []
    for i in range(repeats):
        labels = (initial, "head" if initial == "base" else "base")
        initial = labels[1]
        order.append(list(labels))
        for label in labels:
            run = folder / f"pair-{i+1:02d}-{label}"
            run.mkdir()
            timing_path = run / "timings.json"
            if kind == "core":
                witness_path = run / "witness.json"
                args = ["check", str(original), str(timing_path), str(witness_path), "1"]
            else:
                args = [str(original), str(run), str(timing_path), "1"]
                witness_path = run / "copy-01.wav"
            subprocess.run([commands[label], *args], check=True)
            data = samples(timing_path, kind)
            if timings[label] and timings[label].keys() != data.keys():
                raise ValueError("Workload changed within revision")
            for key, value in data.items():
                timings[label].setdefault(key, []).extend(value)
            if digest(original) != original_hash:
                raise ValueError("Original fixture changed")
            if kind == "core":
                witness = witness_path.read_bytes()
            else:
                witness = digest(witness_path)
                if pcm(witness_path) != original_pcm:
                    raise ValueError("Decoded PCM changed")
                measured_wav_hashes.append({"pair": i+1, "revision": label, "sha256": witness})
                # Keep the final measured file from each revision; never hold
                # an unbounded collection of large files on the benchmark host.
                if i != repeats - 1:
                    witness_path.unlink()
            if expected is None:
                expected = witness
            elif expected != witness:
                raise ValueError("Output witness differs between measurements")
    if timings["base"].keys() != timings["head"].keys():
        raise ValueError("Workload changed between revisions")
    report = {
        "pair_order": order,
        "warmup": "one untimed operation per metric per fresh invocation; WAV warm-up verifies internally",
        "cache_policy": "warm; fixture hashing and per-copy verification outside measured interval; no cache flush or host isolation",
        "witness_scope": ("all measured full outputs and decoded PCM" if kind == "wav"
                          else "complete witness from every independent invocation; each measurement checked against its warm-up"),
    }
    if kind == "core":
        for label in timings:
            (folder / f"timings-{label}.json").write_text(json.dumps(timings[label]))
            (folder / f"witness-{label}.json").write_bytes(expected)
        (folder / "paired-method.json").write_text(json.dumps(report, indent=2))
    else:
        identity = dict(line.split("=", 1) for line in (folder / "identity.txt").read_text().splitlines())
        a, b = [timings[k]["wave_tag_verified_copy"] for k in ("base", "head")]
        record = dict(identity, **report,
                      toolchain=(folder/"toolchain.txt").read_text().strip(),
                      host=(folder/"host.txt").read_text().splitlines(),
                      unit="milliseconds", fixture="generated mono 48 kHz 16-bit PCM, no music",
                      file_bytes=original.stat().st_size, source_sha256=original_hash,
                      copied_sha256=expected, pcm_sha256=original_pcm[1],
                      source_unchanged=True, exact_output_match=True, exact_pcm_match=True,
                      measured_output_hashes=measured_wav_hashes,
                      metrics={"wave_tag_verified_copy": {
                          "base_samples_ms": a, "head_samples_ms": b,
                          "base_median_ms": statistics.median(a), "head_median_ms": statistics.median(b)}})
        with (folder/"result.json").open("x") as f:
            json.dump(record, f, indent=2, sort_keys=True)
            f.write("\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kind", choices=["core", "wav"])
    parser.add_argument("folder", type=Path)
    parser.add_argument("base")
    parser.add_argument("head")
    parser.add_argument("repeats", type=int)
    args = parser.parse_args()
    compare(args.folder, {"base": args.base, "head": args.head}, args.repeats, args.kind)
