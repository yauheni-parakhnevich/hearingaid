#!/usr/bin/env python3
"""Subscribe to hearingaid's audio.sock and print per-track seconds and RMS.

Usage: scripts/live-probe.py [seconds]   (default 15)
"""
import json, math, os, socket, struct, sys, time
from array import array

PATH = os.path.expanduser("~/Library/Application Support/hearingaid/audio.sock")
NAMES = {0: "you", 1: "others", 2: "room"}
secs = float(sys.argv[1]) if len(sys.argv) > 1 else 15.0

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(PATH)
buf, stats, end = b"", {}, time.time() + secs
while time.time() < end:
    s.settimeout(max(0.1, end - time.time()))
    try:
        chunk = s.recv(65536)
    except socket.timeout:
        break
    if not chunk:
        break
    buf += chunk
    while len(buf) >= 5:
        track, n = struct.unpack(">BI", buf[:5])
        if len(buf) < 5 + n:
            break
        payload, buf = buf[5:5 + n], buf[5 + n:]
        if track == 255:
            print("event", json.loads(payload))
            continue
        a = array("h"); a.frombytes(payload)
        st = stats.setdefault(NAMES.get(track, track), [0, 0.0])
        st[0] += len(a); st[1] += sum(x * x for x in a)
for name, (n, sq) in stats.items():
    rms = math.sqrt(sq / n) if n else 0
    print(f"{name}: {n / 16000:.1f}s  rms={rms:.0f}  {'SILENT' if rms < 30 else 'ok'}")
