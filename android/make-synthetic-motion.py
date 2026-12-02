#!/usr/bin/env python3
"""Attach a generated MP4 to a JPEG for emulator testing (never a camera sample)."""
import argparse
from pathlib import Path
import struct

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("jpeg", type=Path)
parser.add_argument("mp4", type=Path)
parser.add_argument("output", type=Path)
args = parser.parse_args()
still, video = args.jpeg.read_bytes(), args.mp4.read_bytes()
if not still.startswith(b"\xff\xd8") or video[4:8] != b"ftyp":
    raise SystemExit("Expected a JPEG and an ftyp-based MP4")
xmp = f'''<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:C="http://ns.google.com/photos/1.0/camera/" C:MicroVideo="1" C:MicroVideoVersion="1" C:MicroVideoOffset="{len(video)}" C:MicroVideoPresentationTimestampUs="0"/></rdf:RDF></x:xmpmeta>'''.encode()
payload = b"http://ns.adobe.com/xap/1.0/\0" + xmp
args.output.write_bytes(still[:2] + b"\xff\xe1" + struct.pack(">H", len(payload) + 2) + payload + still[2:] + video)
print(f"Synthetic fixture: {args.output}, video bytes={len(video)}. Not an original camera sample.")
