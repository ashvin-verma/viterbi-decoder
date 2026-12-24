#!/usr/bin/env python3
"""Quantiser step search: for each code rate, the step (in units of the signal
amplitude) that gives the lowest BER at long decision depth, for each input
format. Run in WSL: ber_steps.py <vitsim> <outdir> [threads]"""
import math, subprocess, sys, os, json

vitsim, outdir = sys.argv[1], sys.argv[2]
threads = sys.argv[3] if len(sys.argv) > 3 else "5"
os.makedirs(outdir, exist_ok=True)
RATES = {12: (0.5, 4.0), 23: (2 / 3, 4.6), 34: (0.75, 5.2), 56: (5 / 6, 6.0), 78: (0.875, 6.6)}
K = {"q1": [0.8, 1.0, 1.2, 1.4, 1.6, 1.8, 2.0, 2.3], "q2": [0.5, 0.6, 0.7, 0.8, 0.9, 1.0, 1.15, 1.3],
     "q3": [0.35, 0.42, 0.5, 0.57, 0.65, 0.72, 0.8, 0.9], "r8": [0.3, 0.38, 0.46, 0.54, 0.62, 0.7]}
best = {}
for r, (R, e) in RATES.items():
    sigma = math.sqrt(1 / (2 * R * 10 ** (e / 10)))
    cfgs = []
    for q, ks in K.items():
        for k in ks:
            cfgs.append("%s:%.4f" % (q, k * sigma))
    raw = os.path.join(outdir, "steps_%d.txt" % r)
    if not os.path.exists(raw):
        out = subprocess.run([vitsim, "ber", "-r", str(r), "-e", str(e), "-n", "150000000", "-t", threads, "-s", "11",
                              "-c", ",".join(cfgs), "-d", "32,128"], capture_output=True, text=True).stdout
        open(raw, "w").write(out)
    res = {}
    for ln in open(raw):
        f = ln.split()
        if f and f[0] == "BER" and f[8] == "128":
            q, st = f[6].split(":")
            res.setdefault(q, []).append((float(st), float(f[14]), float(f[16])))
    print("rate %d  Eb/N0 %.2f dB  sigma %.4f" % (r, e, sigma))
    for q, lst in res.items():
        b = min(lst, key=lambda x: x[1])
        best.setdefault(str(r), {})[q] = b[0]
        print("  %s: " % q + "  ".join("%.3f(%.2fs):%.2e" % (s, s / sigma, ber) for s, ber, _ in lst))
        print("      best step %.4f A = %.2f sigma, BER %.3e (+-%.0f%%)" % (b[0], b[0] / sigma, b[1], 100 * b[2]))
json.dump(best, open(os.path.join(outdir, "best_steps.json"), "w"), indent=1)
