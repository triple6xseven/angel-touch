#!/usr/bin/env python3
"""Real Blender 5.3.0 importer, using exact generated 25-fps Swift witness.

Run with opentimelineio==0.18.1, ffmpeg and the official Blender 5.3.0 binary:
  python verify-blender-otio.py swift-test.log /path/to/blender
Only synthetic silent MP4s and temporary copies are created. No production
media paths, user settings or alias maps are read or modified.
"""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import opentimelineio as otio

assert otio.__version__ == "0.18.1"
log = Path(sys.argv[1]).read_text(encoding="utf-8")
records = re.findall(r"ANGEL_OTIO_WITNESS_25=([A-Za-z0-9+/=]+)", log)
assert len(records) == 1
raw = base64.b64decode(records[0], validate=True)
blender = str(Path(sys.argv[2]).resolve())

PROBE = r"""
import bpy,json,sys
assert bpy.app.version == (5,3,0)
r=bpy.ops.wm.otio_import(filepath=sys.argv[-1],relative_path=False)
assert r=={'FINISHED'}
sc=bpy.data.scenes['Angel Touch Picture Cut List']
ed=sc.sequence_editor
strips=[]
if ed:
    for s in ed.strips_all:
        strips.append(dict(kind=s.type,name=s.name,start=s.frame_final_start,
            end=s.frame_final_end,source_in=s.frame_offset_start,
            path=getattr(s,'filepath',''),channel=s.channel))
print('ANGEL_BLENDER_RECEIPT='+json.dumps(dict(version=bpy.app.version_string,
  build=bpy.app.build_hash.decode(),fps=sc.render.fps,base=sc.render.fps_base,
  start=sc.frame_start,end=sc.frame_end,strips=strips),sort_keys=True))
"""

with tempfile.TemporaryDirectory(prefix="angel-blender-witness-") as directory:
    root = Path(directory)
    source_a, source_b = root / "synthetic-a.mp4", root / "synthetic-b.mp4"
    for path, generator in [(source_a, "testsrc2"), (source_b, "smptebars")]:
        subprocess.run(["ffmpeg","-v","error","-f","lavfi","-i",
            f"{generator}=size=128x72:rate=25:duration=2","-an","-c:v","libx264",
            "-pix_fmt","yuv420p",str(path)],check=True,timeout=30)
    offline = root / "offline.otio"
    offline.write_bytes(raw)
    tl = otio.adapters.read_from_string(raw.decode(),"otio_json")
    assert tl.global_start_time == otio.opentime.RationalTime(0,25)
    for clip in tl.find_clips():
        assert isinstance(clip.media_reference,otio.schema.MissingReference)
        path = {"Source 1":source_a,"Source 2":source_b}[clip.media_reference.name]
        clip.media_reference=otio.schema.ExternalReference(
            target_url=path.as_uri(),available_range=otio.opentime.TimeRange(
                otio.opentime.RationalTime(0,25),otio.opentime.RationalTime(50,25)))
    linked = root / "linked-test-only.otio"
    otio.adapters.write_to_file(tl,str(linked))
    # Counterexample from the former writer: only remove the explicit origin.
    tl.global_start_time=None
    no_origin = root / "old-null-origin-test-only.otio"
    otio.adapters.write_to_file(tl,str(no_origin))
    probe = root / "probe.py"
    probe.write_text(PROBE,encoding="utf-8")
    config, cache = root/"config",root/"cache"
    config.mkdir();cache.mkdir()
    env=dict(os.environ,XDG_CONFIG_HOME=str(config),XDG_CACHE_HOME=str(cache))

    def run(path):
        result=subprocess.run([blender,"-b","--factory-startup","--python-exit-code","17",
            "--python",str(probe),"--",str(path)],env=env,capture_output=True,text=True,timeout=60)
        assert result.returncode==0,result.stdout+result.stderr
        receipt=re.findall(r"ANGEL_BLENDER_RECEIPT=(.+)",result.stdout)
        assert len(receipt)==1,result.stdout+result.stderr
        return json.loads(receipt[0]),result.stdout+result.stderr

    neg, warnings=run(offline)
    assert neg["strips"]==[]
    assert warnings.count("was not imported, its media is not supported")==3
    assert neg["fps"]==25 and neg["base"]==1
    old,_=run(no_origin)
    assert old["fps"]==24 and old["base"]==1
    old_strips=sorted(old["strips"],key=lambda x:x["start"])
    assert len(old_strips)==3
    assert old_strips[2]["source_in"]==21
    assert old_strips[2]["end"]>old["end"]+1
    pos,_=run(linked)
    assert pos["fps"]==25 and pos["base"]==1
    assert pos["start"]==0 and pos["end"]==12
    strips=sorted(pos["strips"],key=lambda x:x["start"])
    assert [s["kind"] for s in strips]==["MOVIE"]*3
    assert [s["name"] for s in strips]==["Cut 1","Cut 2","Cut 3"]
    assert [(s["start"],s["end"],s["source_in"]) for s in strips]==[(2,5,10),(6,8,4),(8,13,22)]
    assert [Path(s["path"]).resolve() for s in strips]==[source_a,source_b,source_a]
    assert [s["channel"] for s in strips]==[1,1,1]
    assert strips[0]["start"]==2 and strips[1]["start"]-strips[0]["end"]==1
    assert strips[-1]["end"]*24==312
    assert offline.read_bytes()==raw
    print("BLENDER_OTIO_WITNESS_V1",json.dumps({
        "version":pos["version"],"build":pos["build"],
        "sha256":hashlib.sha256(raw).hexdigest(),
        "offline_skipped":3,"old_fps":old["fps"],"old_third_source_in":21,
        "linked_fps":pos["fps"],"cuts":[[s["start"],s["end"],s["source_in"]] for s in strips],
        "gaps":[2,1],"total_ticks":312,"repeated_source":True,"audio_strips":0
    },sort_keys=True))
