#!/usr/bin/env python3
"""Live checks for streamed color / variable-resolution image decode.

    python test_image_stream.py [http://localhost:5000]

* 512x512 RGB at 0% errors, streamed: the bytes pulled while the job runs
  must reassemble to the exact original image.
* 300x200 RGB at 8%, streamed, K=7: decoded bytes match the final bit-error
  count; coding beats sending uncoded.
* 96x64 gray, compare all K, streamed: every run fills completely.
* Size limits are enforced.
"""
import base64
import json
import random
import sys
import time
import urllib.error
import urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:5000"
fails = 0


def check(ok, msg):
    global fails
    print(("  PASS " if ok else "  FAIL ") + msg)
    fails += 0 if ok else 1


def call(path, body=None, timeout=60):
    for _ in range(30):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(BASE + path, data, {"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            if e.code == 429:
                time.sleep(2)
                continue
            return e.code, json.loads(e.read() or b"{}")
    raise RuntimeError("rate limited")


def image(w, h, ch, seed):
    rng = random.Random(seed)
    # smooth gradients plus noise: realistic, and every byte value appears
    return bytes(((x * 255 // max(1, w - 1)) + (y * 255 // max(1, h - 1)) * c + rng.randrange(16)) & 0xFF
                 for y in range(h) for x in range(w) for c in range(ch))


def bit_errors(a, b):
    return sum(bin(x ^ y).count("1") for x, y in zip(a, b))


def stream(w, h, ch, pct, k=7, compare=False, seed=1):
    px = image(w, h, ch, seed)
    st, sub = call("/api/decode_image", {"width": w, "height": h, "channels": ch, "stream": True,
                                         "pixels": base64.b64encode(px).decode(),
                                         "error_rate": pct, "k": k, "compare": compare})
    assert st == 200 and "job_id" in sub, (st, sub)
    ks = [3, 5, 7, 9] if compare else [k]
    bufs = [bytearray() for _ in ks]
    run, uncoded, polls, partial_seen = 0, None, 0, False
    t0 = time.time()
    while time.time() - t0 < 600:
        q = f"/api/job/{sub['job_id']}?run={run}&from={len(bufs[run])}" + ("" if uncoded else "&uncoded=1")
        st, j = call(q)
        polls += 1
        s = j.get("stream")
        if s:
            if s.get("uncoded_b64") and uncoded is None:
                uncoded = base64.b64decode(s["uncoded_b64"])
            chunk = base64.b64decode(s["b64"])
            bufs[run] += chunk
            if j["status"] == "decoding" and 0 < len(bufs[run]) < len(px):
                partial_seen = True
            if len(bufs[run]) >= len(px) and run < len(ks) - 1:
                run += 1
                continue
        if j["status"] == "error":
            raise RuntimeError(j)
        if j["status"] == "done" and len(bufs[-1]) >= len(px) and uncoded is not None:
            return px, bufs, uncoded, j["result"], polls, partial_seen, time.time() - t0
        time.sleep(0.3)
    raise RuntimeError("timeout")


print("=== 512x512 color, 0% errors, K=7, streamed ===")
px, bufs, unc, res, polls, partial, dt = stream(512, 512, 3, 0)
check(bytes(bufs[0]) == px, f"streamed bytes reassemble the exact image ({len(px)} bytes, {polls} polls, {dt:.1f} s)")
check(partial, "image arrived in pieces while the FPGA was still decoding")
r = res["runs"][0]
check(r["bit_errors"] == 0 and r["decode_method"] == "FPGA", f"0 bit errors on FPGA, {r['n_frames']} frames, "
      f"{r['hw_ms']:.0f} ms board time, {r['throughput_kbps']} kbit/s")
check("decoded_b64" not in r and "uncoded_b64" not in res, "final result omits the streamed bytes")

print("=== 300x200 color, 8% errors, K=7, streamed ===")
px, bufs, unc, res, polls, partial, dt = stream(300, 200, 3, 8, seed=2)
r = res["runs"][0]
be = bit_errors(px, bufs[0])
check(be == r["bit_errors"], f"streamed bytes carry exactly the reported {r['bit_errors']} bit errors")
ue = bit_errors(px, unc)
check(ue == res["uncoded_bit_errors"], f"uncoded reference matches its count ({ue})")
check(r["bit_errors"] < ue / 5, f"coding helps: {r['bit_errors']} vs {ue} uncoded bit errors")
check(abs(r["channel_ber"] - 8) < 0.5, f"channel hit rate {r['channel_ber']}% for 8%")

print("=== 96x64 gray, compare all K, 5%, streamed ===")
px, bufs, unc, res, polls, partial, dt = stream(96, 64, 1, 5, compare=True, seed=3)
check([r["k"] for r in res["runs"]] == [3, 5, 7, 9], "runs for K=3,5,7,9")
for r, b in zip(res["runs"], bufs):
    check(len(b) == len(px) and bit_errors(px, b) == r["bit_errors"],
          f"K={r['k']}: complete, {r['bit_errors']} bit errors")

print("=== limits ===")
st, j = call("/api/decode_image", {"width": 600, "height": 600, "channels": 3,
                                   "pixels": base64.b64encode(bytes(600 * 600 * 3)).decode()})
check(st in (400, 413), f"600x600 color refused ({st})")
st, j = call("/api/decode_image", {"width": 10, "height": 10, "channels": 2,
                                   "pixels": base64.b64encode(bytes(200)).decode()})
check(st == 400, f"channels=2 refused ({st})")

print("\nALL PASS" if not fails else f"\n{fails} FAILED")
sys.exit(1 if fails else 0)
