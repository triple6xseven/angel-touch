#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Summarize only a complete result from the byte-equivalent witness run."""
import hashlib
import json
from pathlib import Path
import statistics
import sys

folder = Path(sys.argv[1])
identity = dict(line.split("=", 1) for line in (folder / "identity.txt").read_text().splitlines())
left = json.loads((folder / "timings-base.json").read_text())
right = json.loads((folder / "timings-head.json").read_text())
before = (folder / "witness-base.json").read_bytes()
after = (folder / "witness-head.json").read_bytes()
assert before == after and left.keys() == right.keys()
n = int(identity["repeats"])
assert all(len(a) == n and len(right[k]) == n and min(a + right[k]) > 0 for k, a in left.items())
record = {
    **identity,
    "toolchain": (folder / "toolchain.txt").read_text().strip(),
    "unit": "milliseconds",
    "fixture_sha256": hashlib.sha256((folder / "fixture.json").read_bytes()).hexdigest(),
    "witness_sha256": hashlib.sha256(before).hexdigest(),
    "exact_witness_match": True,
    "metrics": {k: {"base_samples_ms": a, "head_samples_ms": right[k],
                    "base_median_ms": statistics.median(a), "head_median_ms": statistics.median(right[k])}
                for k, a in sorted(left.items())}
}
if (folder / "paired-method.json").is_file():
    record.update(json.loads((folder / "paired-method.json").read_text()))
if (folder / "host.txt").is_file():
    record["host"] = (folder / "host.txt").read_text().splitlines()
with (folder / "result.json").open("x") as handle:
    json.dump(record, handle, indent=2, sort_keys=True)
    handle.write("\n")
print(json.dumps(record, indent=2, sort_keys=True))
