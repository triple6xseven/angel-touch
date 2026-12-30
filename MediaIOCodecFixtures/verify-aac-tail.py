#!/usr/bin/env python3
"""Independent offline AAC tail witness for the authored VFR corpus.

Requires ffmpeg/ffprobe with AAC support (qualified with 7.1.6). No iOS
qualification is implied. Deliberately handles only the small v0, 48 kHz,
two-edit synthetic files authored here; no production media parser.
"""
import array
import hashlib
import json
import math
from pathlib import Path
import struct
import sys
import subprocess
import tempfile
import wave

RATE = 48_000
ORIGINAL = Path(__file__).with_name("vfr-rotated-offset.mp4")
SOURCE_SHA = "303a4d8340df06c2683073790ec5f0106f30733d0363a68d648a15de13fabe46"


def run(*cmd):
    return subprocess.check_output(cmd)


def write_signal(path):
    with wave.open(str(path), "wb") as w:
        w.setparams((2, 2, RATE, 0, "NONE", "not compressed"))
        frames = bytearray()
        for i in range(2 * RATE):
            t = i / RATE
            left = .25 * math.sin(2 * math.pi * 400 * t) if .15 <= t < .30 else 0
            right = .25 * math.sin(2 * math.pi * 600 * t) if .65 <= t < .80 else 0
            # Non-musical diagnostic marker, including the last 256 samples.
            if i >= 93600:
                left = .35 * math.cos(2 * math.pi * 1200 * t)
                right = .28 * math.cos(2 * math.pi * 1700 * t)
            frames += struct.pack("<hh", round(left * 32767), round(right * 32767))
        w.writeframes(frames)


def edit_fields(data):
    def u32(p):
        return struct.unpack_from(">I", data, p)[0]

    def boxes(a, z):
        while a < z:
            size, kind = struct.unpack_from(">I4s", data, a)
            assert 8 <= size <= z - a
            yield kind, a, size
            a += size

    def child(a, size, kind):
        return next((x, n) for k, x, n in boxes(a + 8, a + size) if k == kind)

    moov = next((x, n) for k, x, n in boxes(0, len(data)) if k == b"moov")
    mvhd = child(*moov, b"mvhd")[0]
    assert data[mvhd + 8] == 0 and u32(mvhd + 20) == RATE
    for kind, a, size in boxes(moov[0] + 8, sum(moov)):
        if kind != b"trak":
            continue
        mdia = child(a, size, b"mdia")
        hdlr = child(*mdia, b"hdlr")[0]
        if data[hdlr + 16:hdlr + 20] != b"soun":
            continue
        mdhd = child(*mdia, b"mdhd")[0]
        assert data[mdhd + 8] == 0 and u32(mdhd + 20) == RATE
        tkhd = child(a, size, b"tkhd")[0]
        elst = child(*child(a, size, b"edts"), b"elst")[0]
        assert data[tkhd + 8] == data[elst + 8] == 0
        assert u32(elst + 12) == 2 and u32(elst + 20) == 0xffffffff
        assert u32(elst + 24) == u32(elst + 36) == 0x10000
        assert u32(elst + 32) == 0  # second edit reads track media from zero
        start, length = u32(elst + 16), u32(elst + 28)
        assert u32(tkhd + 28) == start + length
        return start, length, elst + 28, tkhd + 28
    raise AssertionError("no authored audio edit")


def inspect(path):
    start, length, _, _ = edit_fields(path.read_bytes())
    probe = json.loads(run("ffprobe", "-v", "error", "-select_streams", "a:0",
                           "-show_entries", "stream=time_base,sample_rate,channels,start_pts,duration_ts:frame=pts,nb_samples",
                           "-show_frames", "-of", "json", str(path)))
    stream, = probe["streams"]
    assert stream["sample_rate"] == str(RATE) and stream["channels"] == 2
    assert stream["time_base"] == "1/48000"
    expected = start
    for f in probe["frames"]:
        assert int(f["pts"]) == expected
        expected += int(f["nb_samples"])
    # The decoder may emit packet padding outside the edit. The known edit
    # determines what is presented, not the number of decoded packet samples.
    raw = run("ffmpeg", "-v", "error", "-i", str(path), "-map", "0:a:0",
              "-c:a", "pcm_f32le", "-f", "f32le", "-")
    assert len(raw) == (expected - start) * 8 and expected >= start + length
    return {"start": start, "length": length, "decoder_end": expected,
            "reported_duration": int(stream["duration_ts"]), "pcm": raw}


def rms(raw):
    a = array.array("f")
    a.frombytes(raw)
    assert a.itemsize == 4 and len(a) > 0
    if sys.byteorder != "little":
        a.byteswap()
    return [math.sqrt(sum(v * v for v in a[ch::2]) / (len(a) // 2)) for ch in (0, 1)]


def compare(source, out):
    # A same-codec passthrough comparison may admit extra decoded padding
    # but must cover every sample in the source's presented edit interval.
    if source["start"] != out["start"] or source["length"] > out["length"]:
        return False
    n = source["length"] * 8
    return len(source["pcm"]) >= n and len(out["pcm"]) >= n and source["pcm"][:n] == out["pcm"][:n]


def main():
    original = ORIGINAL.read_bytes()
    assert hashlib.sha256(original).hexdigest() == SOURCE_SHA
    with tempfile.TemporaryDirectory(prefix="aac-tail-witness-") as tmp:
        root = Path(tmp)
        wav, mp4, mov, short = [root / n for n in ("gold.wav", "source.mp4", "remux.mov", "short.mov")]
        write_signal(wav)
        run("ffmpeg", "-v", "error", "-i", str(ORIGINAL), "-itsoffset", "0.3", "-i", str(wav),
            "-map", "0:v:0", "-map", "1:a:0", "-c:v", "copy", "-c:a", "aac",
            "-b:a", "192k", "-movie_timescale", str(RATE), str(mp4))
        run("ffmpeg", "-v", "error", "-i", str(mp4), "-map", "0", "-c", "copy",
            "-movie_timescale", str(RATE), str(mov))
        source, positive = inspect(mp4), inspect(mov)
        assert source["start"] + source["length"] == 110400
        assert compare(source, positive)
        assert positive["length"] - source["length"] == 256
        # Preserve *all* packets in a container whose presented audio edit
        # ends exactly 256 samples before the source. No reencoding.
        data = bytearray(mov.read_bytes())
        start, _, length_pos, duration_pos = edit_fields(data)
        short_length = source["length"] - 256
        struct.pack_into(">I", data, length_pos, short_length)
        struct.pack_into(">I", data, duration_pos, start + short_length)
        short.write_bytes(data)
        negative = inspect(short)
        assert negative["length"] == short_length
        assert negative["pcm"] == positive["pcm"]
        assert not compare(source, negative)
        # Separate decoded-output negative, with metadata left intact.
        cutoff = source["length"] * 8 - 256 * 8
        truncated = {**positive, "pcm": positive["pcm"][:cutoff]}
        assert not compare(source, truncated)
        shifted = {**positive, "start": positive["start"] + 1}
        assert not compare(source, shifted)
        altered = bytearray(positive["pcm"])
        altered[cutoff:cutoff+8] = bytes(8)
        assert not compare(source, {**positive, "pcm": bytes(altered)})
        tail = source["pcm"][cutoff:source["length"] * 8]
        tail_rms = rms(tail)
        assert min(tail_rms) > .1
        # The earlier RMS windows remain byte-identical on the negative.
        early = [(round((a*RATE-source["start"])), round((b*RATE-source["start"])))
                 for a, b in ((.46, .59), (.96, 1.09), (.32, .40), (.81, .89))]
        assert all(source["pcm"][a*8:b*8] == negative["pcm"][a*8:b*8] for a, b in early)
        assert ORIGINAL.read_bytes() == original
        def facts(x):
            return {k: v for k, v in x.items() if k != "pcm"}
        print(json.dumps({"ok": True, "source": facts(source), "positive": facts(positive),
                          "negative": facts(negative), "negative_early_windows_identical": True,
                          "negative_decoded_packet_bytes_identical": True, "negative_truncated_pcm_rejected": True,
                          "negative_shifted_start_rejected": True, "negative_changed_sample_rejected": True,
                          "missing_samples": 256, "missing_ms": 256/RATE*1000,
                          "missing_tail_rms_LR": tail_rms, "source_unchanged": True,
                          "scope": "FFmpeg reference and authored edit-list oracle; not AVFoundation or production proof."},
                         indent=2))


if __name__ == "__main__":
    main()
