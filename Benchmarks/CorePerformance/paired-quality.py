#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Compare deliberately non-equivalent policies with independent predeclared labels."""
import json,sys,subprocess,hashlib,statistics,math
from pathlib import Path
folder=Path(sys.argv[1])
commands=dict(base=sys.argv[2],head=sys.argv[3])
n=int(sys.argv[4])
def require(condition, message):
    if not condition: raise ValueError(message)
require(1<=n<=20,"Repeat bound")
fixture=folder/"fixture.json"
source_hash=hashlib.sha256(fixture.read_bytes()).hexdigest()
labels={"base":{"TP":456,"TN":488,"FP":120,"FN":120},"head":{"TP":576,"TN":608,"FP":0,"FN":0}}
times={"base":{},"head":{}}
witness={}
order=[]
for i in range(n):
    pair=["base","head"] if i%2==0 else ["head","base"]
    order.append(pair)
    for label in pair:
        dest=folder/f"pair-{i+1:02d}-{label}";dest.mkdir()
        t=dest/"timings.json"; w=dest/"witness.json"
        subprocess.run([commands[label],str(fixture),str(t),str(w)],check=True)
        actual=json.loads(w.read_text())
        require(actual["alignment"]==labels[label],"Unexpected alignment result")
        require(actual["mixed_moments"]==([15] if label=="base" else [15,41]),"Unexpected mixed-event result")
        require(actual["single_cue_control"]==[15],"Single-cue control failed")
        raw=w.read_bytes()
        if label in witness:require(witness[label]==raw,"Unstable revision witness")
        else:witness[label]=raw
        data=json.loads(t.read_text())
        if times[label]:require(times[label].keys()==data.keys(),"Inconsistent metrics")
        for k,values in data.items():
            require(len(values)==1 and type(values[0]) in (int,float) and math.isfinite(values[0]) and values[0]>0,"Invalid timing")
            times[label].setdefault(k,[]).extend(values)
        require(hashlib.sha256(fixture.read_bytes()).hexdigest()==source_hash,"Fixture changed")
require(times["base"].keys()==times["head"].keys(),"Metric mismatch")
record=dict(line.split("=",1) for line in (folder/"identity.txt").read_text().splitlines())
record.update(toolchain=(folder/"toolchain.txt").read_text().strip(),
              host=(folder/"host.txt").read_text().splitlines(),unit="milliseconds",
              fixture_sha256=source_hash,pair_order=order,source_unchanged=True,
              exact_witness_match=False, intentional_policy_change=True,
              witness_scope="all per-revision outputs stable; alignment synthetic ground-truth labels; mixed and single-cue controls",
              witnesses={k:hashlib.sha256(v).hexdigest() for k,v in witness.items()},
              quality={k:dict(alignment=json.loads(v)["alignment"],mixed_moments=json.loads(v)["mixed_moments"],
                              single_cue_control=json.loads(v)["single_cue_control"]) for k,v in witness.items()},
              metrics={k:dict(base_samples_ms=a,head_samples_ms=times["head"][k],
                  base_median_ms=statistics.median(a),head_median_ms=statistics.median(times["head"][k])) for k,a in times["base"].items()})
with (folder/"result.json").open("x") as f:json.dump(record,f,sort_keys=True,indent=2);f.write("\n")
print(json.dumps(record,sort_keys=True,indent=2))
