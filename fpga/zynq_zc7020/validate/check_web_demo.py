#!/usr/bin/env python3
"""Check the web demo end to end through its HTTP API: decode a message on the
FPGA for each K given (the server loads that K's bitstream), with channel
errors and the trellis capture, then switch K back.

    python check_web_demo.py [--url http://localhost:5000] [--ks 7,5,7]
"""
import argparse
import json
import sys
import time
import urllib.request


def call(url, payload=None, timeout=30):
    data = None if payload is None else json.dumps(payload).encode()
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"},
                                 method="POST" if data is not None else "GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read())
    except urllib.error.HTTPError as e:
        return {"error": f"HTTP {e.code}: {e.read()[:300].decode(errors='replace')}"}


def decode(base, k, message, error_rate, trellis):
    r = call(base + "/api/decode", {"message": message, "error_rate": error_rate, "k": k, "trellis": trellis})
    if "error" in r:
        return False, r["error"]
    if r.get("async"):
        job = r["job_id"]
        t0 = time.time()
        while True:
            time.sleep(0.4)
            r = call(f"{base}/api/job/{job}")
            if r.get("status") in ("done", "error") or "error" in r or time.time() - t0 > 90:
                break
        if r.get("status") != "done":
            return False, f"job ended as {r.get('status')}: {r.get('error') or r.get('message')}"
        r = r.get("result") or r
        if isinstance(r, dict) and "results" in r:
            r = r["results"][0]
    text = r.get("decoded_text")
    tr = r.get("trellis") or {}
    info = (f"{r.get('channel_errors', r.get('num_channel_errors', '?'))} channel errors, "
            f"{r.get('bit_errors')} bit errors after decoding, {r.get('decode_time_ms')} ms, "
            f"trellis from {tr.get('source', 'none')}")
    return text == message, (info if text == message else f"decoded {text!r} ({info})")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://localhost:5000")
    ap.add_argument("--ks", default="7,5,7")
    a = ap.parse_args()
    base = a.url.rstrip("/")
    st = call(base + "/api/status")
    print(f"server: mode {st.get('mode')}, K={st.get('k')}, {st.get('polynomials')}, "
          f"board K={st.get('fpga_k')}, programmed {st.get('programmed')}")
    ok_all = st.get("mode") == "FPGA"
    msg = "Viterbi on the PYNQ-Z2: hello from the validation run."
    for k in [int(x) for x in a.ks.split(",")]:
        ok, info = decode(base, k, msg, 1.0, trellis=True)
        print(f"[{'PASS' if ok else 'FAIL'}] decode on the FPGA, K={k}, 1% symbol errors: {info}")
        ok_all &= ok
    r = call(base + "/api/switch_k", {"k": 5})
    ok = bool(r.get("success")) and r.get("mode") == "FPGA"
    print(f"[{'PASS' if ok else 'FAIL'}] switch to K=5: {r.get('message') or r.get('error')}")
    ok_all &= ok
    time.sleep(1.5)
    r = call(base + "/api/switch_k", {"k": 7})
    ok = bool(r.get("success")) and r.get("mode") == "FPGA"
    print(f"[{'PASS' if ok else 'FAIL'}] switch back to K=7: {r.get('message') or r.get('error')}")
    ok_all &= ok
    ok, info = decode(base, 7, msg, 0.0, trellis=False)
    print(f"[{'PASS' if ok else 'FAIL'}] decode on the FPGA after the switch, K=7: {info}")
    ok_all &= ok
    st = call(base + "/api/status")
    print(f"server now: mode {st.get('mode')}, K={st.get('k')}, board K={st.get('fpga_k')}, programmed {st.get('programmed')}")
    sys.exit(0 if ok_all else 1)


if __name__ == "__main__":
    main()
