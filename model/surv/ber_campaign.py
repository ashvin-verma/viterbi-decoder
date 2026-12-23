#!/usr/bin/env python3
"""BER campaign: for each code rate, walk Eb/N0 upwards in 0.25 dB steps and
decode with every input format and decision depth on the same noise.
The number of bits per point follows the smallest BER still of interest
(target ~2500 errors there). Resumable: points already in the raw file are
skipped.  Run in WSL:  ber_campaign.py <vitsim> <outdir> <threads> [rate ...]
Environment, for a supplementary run into a directory of its own:
BER_DEPTHS (list of depths), BER_FORMATS (of q1,q2,q3,r8,q512), BER_GROUPS (of soft,hard)."""
import math, subprocess, sys, os, time

vitsim, outdir, threads = sys.argv[1], sys.argv[2], sys.argv[3]
rates = [int(x) for x in sys.argv[4:]] or [12, 23, 34, 56, 78]
os.makedirs(outdir, exist_ok=True)
R = {12: 0.5, 23: 2 / 3, 34: 0.75, 56: 5 / 6, 78: 0.875}
E_OP = {12: 4.0, 23: 4.6, 34: 5.2, 56: 6.0, 78: 6.6}        # where the steps were optimised (ber_steps.py)
KSTEP = {"q1": 1.3, "q2": 0.85, "q3": 0.65, "r8": 0.58}     # step / sigma at E_OP: flat optimum for every rate
START = {"soft": {12: 2.5, 23: 3.0, 34: 3.5, 56: 4.25, 78: 4.75}, "hard": {12: 4.5, 23: 5.25, 34: 5.75, 56: 6.5, 78: 7.25}}
SPAN = 6.0
DEPTHS = os.environ.get("BER_DEPTHS", "16,20,24,28,32,40,48,64,96,128")
FORMATS = os.environ.get("BER_FORMATS", "q1,q2,q3,r8,q512").split(",")
GROUPS = os.environ.get("BER_GROUPS", "soft,hard").split(",")
FLOOR = 2.5e-6          # below this an entry is done
# BER_NMAX_SCALE < 1 cuts the largest runs (the machine is shared): 0.3 still
# gives about 1500 errors at BER 1e-5, +-0.02 dB.
SCALE = float(os.environ.get("BER_NMAX_SCALE", "1"))
NMIN, NMAX = 3e7, {"soft": 5e8 * SCALE, "hard": 1e9 * SCALE}


def cfgs(group, r):
    if group == "hard":
        return ["h"]
    sig = math.sqrt(1 / (2 * R[r] * 10 ** (E_OP[r] / 10)))
    return [c for c in ["%s:%.4f" % (q, k * sig) for q, k in KSTEP.items()] + ["q512:0.0078125"] if c.split(":")[0] in FORMATS]


def parse(text):
    """-> {ebn0: {(cfg, D): (bits, err, ber, relse)}}"""
    res = {}
    for ln in text.splitlines():
        f = ln.split()
        if f and f[0] == "BER":
            res.setdefault(float(f[4]), {})[(f[6], int(f[8]))] = (float(f[10]), float(f[12]), float(f[14]), float(f[16]))
    return res


for r in rates:
    for group in GROUPS:
        raw = os.path.join(outdir, "raw_%d_%s.txt" % (r, group))
        done = parse(open(raw).read()) if os.path.exists(raw) else {}
        e = START[group][r]
        n = NMIN
        step = 0.25
        while e <= START[group][r] + SPAN + 1e-9:
            key = round(e, 3)
            if key not in done:
                t0 = time.time()
                out = subprocess.run([vitsim, "ber", "-r", str(r), "-e", "%.3f" % e, "-n", str(int(n)), "-t", threads, "-s", "2026",
                                      "-c", ",".join(cfgs(group, r)), "-d", DEPTHS], capture_output=True, text=True).stdout
                open(raw, "a").write(out)
                done.update(parse(out))
                print("rate %d %s Eb/N0 %.2f: %.0e bits, %.0f s" % (r, group, e, n, time.time() - t0), flush=True)
            pt = done[key]
            live = [v[2] for v in pt.values() if v[2] >= FLOOR]
            if not live:
                break
            # next point: BER drops by about 2.5 per 0.25 dB
            n = min(NMAX[group], max(NMIN, 2500 * 2.5 / max(min(live), FLOOR)))
            # only the short depths left: coarser grid
            if all(v[2] < FLOOR for (c, d), v in pt.items() if d >= 32) and any(d < 32 for (c, d) in pt):
                step = 0.5
            e += step
print("campaign done", flush=True)
