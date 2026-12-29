# SPDX-License-Identifier: MIT
"""Use independently generated media and independent metadata/decoder readers."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from PIL import Image, IptcImagePlugin


OUTPUT = dict(title="Кадр 2", artist="Лина", album="Desk", genre="Documentary",
              date="2026", comment="日本語", copyright="© 2026")
IPTC = {5: "title", 80: "artist", 116: "copyright", 120: "comment"}


def run(*args):
    return subprocess.check_output(args, timeout=60)


def generate(root):
    for progressive in (False, True):
        file = root / f"jpeg-{int(progressive)}.jpg"
        with Image.new("RGB", (81, 65), (2, 90, 150)) as photo:
            photo.save(file, progressive=progressive, quality=91)
        yield file
    common = ["ffmpeg", "-v", "error", "-n", "-f", "lavfi", "-i",
              "aevalsrc=if(eq(n\\,256)\\,0.2\\,0):s=44100:d=0.1"]
    tags = ["-metadata", "title=First", "-metadata", "copyright=Original"]
    for codec in ("pcm_u8", "pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_f32le"):
        file = root / f"{codec}.wav"
        run(*common, "-c:a", codec, *tags, file)
        yield file
    for ext in ("mp4", "m4a"):
        for fast in (False, True):
            file = root / f"clip-{int(fast)}.{ext}"
            video = ["-f", "lavfi", "-i", "testsrc2=size=80x80:r=25:d=0.1",
                     "-c:v", "libx264"] if ext == "mp4" else []
            run(*common, *video, "-c:a", "aac", *tags,
                *(["-movflags", "+faststart"] if fast else []), file)
            yield file


def tags(path):
    if path.suffix == ".jpg":
        with Image.open(path) as photo:
            data = IptcImagePlugin.getiptcinfo(photo) or {}
            return {key: data.get((2, code), b"").decode("utf-8") for code, key in IPTC.items()}
    info = run("ffprobe", "-v", "error", "-show_entries", "format_tags", "-of", "json", path)
    return json.loads(info)["format"].get("tags", {})


def streams(path, copy):
    return run("ffmpeg", "-v", "error", "-i", path, "-map", "0",
               *(["-c", "copy"] if copy else []), "-f", "streamhash", "-hash", "sha256", "-")


def prove(path, result):
    observed = tags(result)
    keys = IPTC.values() if path.suffix == ".jpg" else OUTPUT.keys()
    for key in keys:
        if observed.get(key) != OUTPUT[key]:
            raise AssertionError(f"{path.name} missing {key} or wrong encoding")
    for copy in (True, False):
        # A JPEG packet includes its APP13. Check its decoded pixels here.
        if copy and path.suffix == ".jpg":
            continue
        expected = streams(path, copy)
        if not expected or streams(result, copy) != expected:
            raise AssertionError(f"{path.name} changed streams, compressed={copy}")


def main():
    with tempfile.TemporaryDirectory() as directory:
        for path in generate(Path(directory)):
            before = hashlib.sha256(path.read_bytes()).digest()
            try:
                prove(path, path)
            except AssertionError:
                pass
            else:
                raise AssertionError("an unmodified file was accepted")
            result = path.with_stem("edited-" + path.stem)
            run(sys.argv[1], path, result)
            prove(path, result)
            if hashlib.sha256(path.read_bytes()).digest() != before:
                raise AssertionError("original has changed")
            print("round trip", path.name)


if __name__ == "__main__":
    main()
