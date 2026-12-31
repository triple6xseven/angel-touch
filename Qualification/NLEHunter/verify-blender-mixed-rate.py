#!/usr/bin/env python3
"""Real decoded-picture counterexample for Blender 5.3.0 mixed-rate import.

Requires upstream opentimelineio==0.18.1, Pillow, ffmpeg and the official
Blender 5.3.0 executable. Invoke with the exact Swift CI test log and Blender
path. Only temporary synthetic silent sources and a test-only conformed
proxy are produced. This does not change the production offline writer.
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
from PIL import Image
import opentimelineio as otio

assert otio.__version__ == "0.18.1"
rows = re.findall(r"ANGEL_OTIO_WITNESS_25=([A-Za-z0-9+/=]+)",
                  Path(sys.argv[1]).read_text(encoding="utf-8"))
assert len(rows) == 1
raw = base64.b64decode(rows[0], validate=True)
blender = str(Path(sys.argv[2]).resolve())
WIDTH, HEIGHT = 128, 72
FRAME_BYTES = WIDTH * HEIGHT * 3

PROBE = r"""
import bpy,json,sys
from pathlib import Path
assert bpy.app.version == (5,3,0)
path,out=map(Path,sys.argv[-2:])
assert bpy.ops.wm.otio_import(filepath=str(path),relative_path=False)=={'FINISHED'}
sc=bpy.data.scenes['Angel Touch Picture Cut List']
# Without making the imported scene active, background sequencer renders
# may produce black frames. Keep the importer's canvas/scale unchanged.
bpy.context.window.scene=sc
sc.render.engine='BLENDER_WORKBENCH'
sc.render.image_settings.file_format='PNG'
sc.render.image_settings.color_mode='RGB'
sc.render.use_sequencer=True
sc.view_settings.view_transform='Standard'
assert sc.render.fps==25 and sc.render.fps_base==1
assert sc.frame_start==0 and sc.frame_end==12
strips=sorted(sc.sequence_editor.strips_all,key=lambda s:s.frame_final_start)
assert all(s.type=='MOVIE' for s in strips)
assert [(s.frame_final_start,s.frame_final_end,s.frame_offset_start) for s in strips]==[(2,5,10),(6,8,4),(8,13,20)]
for frame in range(13):
    sc.frame_set(frame)
    sc.render.filepath=str(out/f'frame{frame:02}.png')
    bpy.ops.render.render(write_still=True)
print('MIXED_RENDER_RECEIPT='+json.dumps(dict(build=bpy.app.build_hash.decode(),
    rates=[s.fps for s in strips],render_count=13)))
"""

def pattern(code):
    return bytes(
        235 if code & (1 << ((y // 36) * 4 + x // 32)) else 20
        for y in range(HEIGHT) for x in range(WIDTH) for _ in range(3)
    )

def frame_code(image):
    w, h = image.size
    values = [image.getpixel((w*x//WIDTH,h*y//HEIGHT))[0]
              for y in (18,54) for x in (16,48,80,112)]
    # Large binary-patch centers, not pixel-exact compression comparisons.
    assert all(v < 64 or v > 192 for v in values), values
    return sum(1 << i for i,v in enumerate(values) if v > 128)

def command(args):
    return subprocess.run(args,check=True,capture_output=True,timeout=60).stdout

def decoded_codes(path):
    data = command(["ffmpeg","-v","error","-i",str(path),"-f","rawvideo","-pix_fmt","rgb24","-"])
    assert len(data) % FRAME_BYTES == 0
    return [frame_code(Image.frombytes("RGB",(WIDTH,HEIGHT),data[i:i+FRAME_BYTES]))
            for i in range(0,len(data),FRAME_BYTES)]

with tempfile.TemporaryDirectory(prefix="angel-blender-mixed-rate-") as directory:
    root = Path(directory)
    source_a, source_b, proxy = [root/name for name in ("source30.mp4","source25.mp4","proxy25.mp4")]
    for path, fps, origin in [(source_a,30,1),(source_b,25,101)]:
        source = path.with_suffix(".rgb")
        source.write_bytes(b"".join(pattern(origin+i) for i in range(2*fps)))
        command(["ffmpeg","-v","error","-f","rawvideo","-pixel_format","rgb24",
                 "-video_size",f"{WIDTH}x{HEIGHT}","-framerate",str(fps),"-i",str(source),
                 "-c:v","libx264","-crf","12","-pix_fmt","yuv420p","-an",str(path)])
    command(["ffmpeg","-v","error","-i",str(source_a),"-vf","fps=25","-c:v","libx264",
             "-crf","12","-pix_fmt","yuv420p","-an",str(proxy)])
    codes_a, codes_b, codes_proxy = map(decoded_codes,(source_a,source_b,proxy))
    assert codes_a==list(range(1,61)) and codes_b==list(range(101,151))
    assert len(codes_proxy)==50 and codes_proxy[10]==13 and codes_proxy[20]==25

    offline = root/"offline.otio"
    offline.write_bytes(raw)
    timeline = otio.adapters.read_from_string(raw.decode(),"otio_json")
    assert timeline.global_start_time==otio.opentime.RationalTime(0,25)
    for clip in timeline.find_clips():
        alias=clip.media_reference.name
        path,fps={"Source 1":(source_a,30),"Source 2":(source_b,25)}[alias]
        clip.media_reference=otio.schema.ExternalReference(
            target_url=path.as_uri(),available_range=otio.opentime.TimeRange(
                otio.opentime.RationalTime(0,fps),otio.opentime.RationalTime(2*fps,fps)))
        if clip.name=="Cut 3":
            # Make the second repeated source in-point an exact common
            # 0.8-second boundary: 20 scene frames, 24 original frames.
            # This explicitly differs from the original Swift witness's 22/25s.
            clip.source_range=otio.opentime.TimeRange(
                otio.opentime.RationalTime(20,25),clip.source_range.duration)
    mixed = root/"mixed.otio"
    otio.adapters.write_to_file(timeline,str(mixed))
    for clip in timeline.find_clips():
        if clip.name!="Cut 2":
            clip.media_reference.target_url=proxy.as_uri()
            clip.media_reference.available_range=otio.opentime.TimeRange(
                otio.opentime.RationalTime(0,25),otio.opentime.RationalTime(50,25))
    conformed=root/"proxy.otio"
    otio.adapters.write_to_file(timeline,str(conformed))
    probe=root/"probe.py";probe.write_text(PROBE,encoding="utf-8")
    config=root/"config";cache=root/"cache";config.mkdir();cache.mkdir()
    env=dict(os.environ,XDG_CONFIG_HOME=str(config),XDG_CACHE_HOME=str(cache))

    def render(path):
        out=root/path.stem;out.mkdir()
        result=subprocess.run([blender,"-b","--factory-startup","--python-exit-code","17",
            "--python",str(probe),"--",str(path),str(out)],env=env,capture_output=True,text=True,timeout=90)
        assert result.returncode==0,result.stdout+result.stderr
        reports=re.findall(r"MIXED_RENDER_RECEIPT=(.+)",result.stdout)
        assert len(reports)==1,result.stdout+result.stderr
        ids=[]
        for i in range(13):
            with Image.open(out/f"frame{i:02}.png") as file:
                image=file.convert("RGB")
                ids.append(frame_code(image))
                if i in (0,1,5): assert image.getextrema()==((0,0),(0,0),(0,0))
        return json.loads(reports[0]),ids

    original,negative=render(mixed)
    positive,corrected=render(conformed)
    assert original["rates"]==[30,25,30] and positive["rates"]==[25,25,25]
    # Blender 5.3.0 applies scene frame indices 10 and 20 to original
    # 30-fps media; exact time-correct source indices would be 12 and 24.
    assert negative==[0,0,*codes_a[10:13],0,*codes_b[4:6],*codes_a[20:25]]
    assert negative[2]==11 and negative[8]==21
    assert corrected==[0,0,*codes_proxy[10:13],0,*codes_b[4:6],*codes_proxy[20:25]]
    assert corrected[2]==codes_a[12] and corrected[8]==codes_a[24]
    assert offline.read_bytes()==raw
    print("BLENDER_MIXED_RATE_WITNESS_V1",json.dumps({
        "build":positive["build"],"witness_sha256":hashlib.sha256(raw).hexdigest(),
        "third_trim_test_override":"20/25 seconds","raw_mixed_frame_ids":negative,
        "conformed_proxy_frame_ids":corrected,"exact_source_indices":[12,24],
        "observed_mixed_source_indices":[10,20],"gap_frames":[0,1,5],
        "rendered_frames":26,"test_only_proxy":True
    },sort_keys=True))
