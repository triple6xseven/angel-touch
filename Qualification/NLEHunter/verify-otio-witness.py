#!/usr/bin/env python3
"""Verify exact synthetic Swift-test bytes, not a separately generated timeline.

Run with opentimelineio==0.18.1 installed in a disposable qualification
environment. Pass a raw CI job log or local swift test log as input.
"""
import base64
import hashlib
import json
import re
import sys
import opentimelineio as otio

assert otio.__version__ == "0.18.1"
log = open(sys.argv[1], encoding="utf-8").read()
records = {}
for match in re.finditer(r"ANGEL_OTIO_WITNESS_(600|25)=([A-Za-z0-9+/=]+)", log):
    rate = int(match.group(1))
    assert rate not in records, f"duplicate witness {rate}"
    records[rate] = base64.b64decode(match.group(2), validate=True)
assert set(records) == {25, 600}

def ticks(time, rate):
    assert time.rate == rate
    t = time.value * (600 // rate)
    assert t == int(t)
    return int(t)

def verify(timeline, rate):
    assert isinstance(timeline, otio.schema.Timeline)
    if rate == 600:
        assert timeline.global_start_time is None
    else:
        assert ticks(timeline.global_start_time, rate) == 0
    assert len(timeline.tracks) == 1
    track = timeline.tracks[0]
    assert track.kind == otio.schema.TrackKind.Video
    assert len(track) == 5
    assert [type(x).__name__ for x in track] == ["Gap", "Clip", "Gap", "Clip", "Clip"]
    assert ticks(timeline.duration(), rate) == 312
    for node, start, duration, source in zip(track, [0,48,120,144,192],
                                            [48,72,24,48,120], [0,240,0,96,528]):
        span = node.range_in_parent()
        assert ticks(span.start_time, rate) == start
        assert ticks(span.duration, rate) == duration
        assert ticks(node.source_range.start_time, rate) == source
        assert ticks(node.source_range.duration, rate) == duration
        assert node.enabled and not node.effects and not node.markers
    for i, alias in [(1,"Source 1"),(3,"Source 2"),(4,"Source 1")]:
        clip = track[i]
        assert isinstance(clip.media_reference, otio.schema.MissingReference)
        assert clip.active_media_reference_key == "DEFAULT_MEDIA"
        assert clip.media_reference.name == alias
        assert clip.media_reference.available_range is None

for rate, raw in sorted(records.items()):
    d = json.loads(raw)
    assert "private" not in raw.decode() and "target_url" not in raw.decode()
    assert d["metadata"]["angel_touch"]["source_frame_rate"] == "unknown"
    timeline = otio.adapters.read_from_string(raw.decode(), "otio_json")
    verify(timeline, rate)
    again = otio.adapters.read_from_string(otio.adapters.write_to_string(timeline, "otio_json"), "otio_json")
    verify(again, rate)
    print(f"OTIO_PICTURE_CUTLIST_V1 rate={rate} 5 items, 312 ticks, three cuts, 2 gaps, relink aliases, roundtrip OK, sha256={hashlib.sha256(raw).hexdigest()}")

# These are the exact newly emitted selection bytes, not a reconstruction.
selections = {}
for match in re.finditer(r"ANGEL_OTIO_RANGE_WITNESS_(CUTS|GAPS)=([A-Za-z0-9+/=]+)", log):
    key = match.group(1)
    assert key not in selections, f"duplicate selection witness {key}"
    selections[key] = base64.b64decode(match.group(2), validate=True)
assert set(selections) == {"CUTS", "GAPS"}

def verify_selection(timeline, key):
    rate = 25
    assert isinstance(timeline, otio.schema.Timeline)
    assert ticks(timeline.global_start_time, rate) == 0
    assert len(timeline.tracks) == 1
    track = timeline.tracks[0]
    assert track.kind == otio.schema.TrackKind.Video
    expected = {
        "CUTS": [("Clip", 0,48,264,"Source 1"), ("Gap",48,24,0,None),
                 ("Clip",72,48,96,"Source 2"), ("Clip",120,24,528,"Source 1")],
        "GAPS": [("Gap",0,24,0,None), ("Clip",24,72,240,"Source 1"),
                 ("Gap",96,24,0,None)],
    }[key]
    assert len(track) == len(expected)
    assert ticks(timeline.duration(), rate) == sum(row[2] for row in expected)
    for node, (kind, start, duration, source, alias) in zip(track, expected):
        assert type(node).__name__ == kind
        span = node.range_in_parent()
        assert ticks(span.start_time, rate) == start
        assert ticks(span.duration, rate) == duration
        assert ticks(node.source_range.start_time, rate) == source
        assert ticks(node.source_range.duration, rate) == duration
        assert node.enabled and not node.effects and not node.markers
        if alias:
            assert isinstance(node.media_reference, otio.schema.MissingReference)
            assert node.media_reference.name == alias
            assert node.media_reference.available_range is None

for key, raw in sorted(selections.items()):
    assert b"private" not in raw and b"target_url" not in raw
    timeline = otio.adapters.read_from_string(raw.decode(), "otio_json")
    verify_selection(timeline, key)
    verify_selection(otio.adapters.read_from_string(
        otio.adapters.write_to_string(timeline, "otio_json"), "otio_json"), key)
    print(f"OTIO_SELECTED_REGION_V1 {key} roundtrip OK, sha256={hashlib.sha256(raw).hexdigest()}")
