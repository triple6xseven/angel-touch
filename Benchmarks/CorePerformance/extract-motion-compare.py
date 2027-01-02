#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
import sys
from pathlib import Path
src=Path(sys.argv[1]).read_text()
signature="private static func compare(_ old: GrayFrame, _ next: GrayFrame) -> Difference? {"
start=src.index(signature)
assert src.count(signature)==1
pos=start+len(signature)
depth=1
while depth:
    if pos>=len(src):
        raise ValueError("Unclosed compare method")
    if src[pos]=="{": depth+=1
    elif src[pos]=="}": depth-=1
    pos+=1
fn=src[start:pos].replace("private static func compare", "func compare", 1)
Path(sys.argv[2]).write_text("import Foundation\nstruct GrayFrame {let width,height:Int;let luminance:[UInt8]}\nstruct Difference {let activity:Double;let broadJump:Bool}\n"+fn+"\n")
