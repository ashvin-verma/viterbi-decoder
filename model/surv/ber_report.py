#!/usr/bin/env python3
"""Eb/N0 at BER 1e-4 and 1e-5 from the raw campaign files, by log-linear
interpolation between the two grid points that bracket the target, with the
standard error that the block variance of the error counts gives.
usage: ber_report.py <outdir[,outdir2...]> [rate ...]   -> prints markdown tables
Several directories are merged (a supplementary run with other depths); BER_DEPTHS
names the depths to print, the last one is the reference of the loss table."""
import math, os, sys

outdirs = sys.argv[1].split(",")
rates = [int(x) for x in sys.argv[2:]] or [12, 23, 34, 56, 78]
DEPTHS = [int(x) for x in os.environ.get("BER_DEPTHS", "16,20,24,28,32,40,48,64,96,128").split(",")]
TARGETS = [1e-4, 1e-5]
NAME = {"h": "hard", "q1": "mag 0..1", "q2": "mag 0..2", "q3": "mag 0..3", "r8": "8-level", "q512": "unquantised"}
ORDER = ["h", "q1", "q2", "q3", "r8", "q512"]


def load(r):
    pts = {}                      # (cfg, D) -> [(ebn0, ber, relse, err)]
    steps = {}
    for outdir in outdirs:
        for g in ("soft", "hard"):
            fn = os.path.join(outdir, "raw_%d_%s.txt" % (r, g))
            if not os.path.exists(fn):
                continue
            for ln in open(fn):
                f = ln.split()
                if f and f[0] == "BER":
                    c = f[6].split(":")
                    steps[c[0]] = c[1] if len(c) > 1 else ""
                    pts.setdefault((c[0], int(f[8])), []).append((float(f[4]), float(f[14]), float(f[16]), float(f[12])))
    # runs that share a point (other noise) are pooled: bits and errors add up
    for k, v in pts.items():
        by = {}
        for e, b, s, n in v:
            by.setdefault(e, []).append((n / b if b else 0.0, n, s))
        out = []
        for e, l in sorted(by.items()):
            if len(l) > 1:
                l = [x for x in l if x[0]] or l[:1]          # a run without errors says too little to weigh
            bits = sum(x[0] for x in l); n = sum(x[1] for x in l)
            out.append((e, n / bits if bits else 0.0, math.sqrt(sum((x[1] * x[2]) ** 2 for x in l)) / n if n else 0.0, n))
        pts[k] = out
    return pts, steps


def cross(lst, target):
    """-> (ebn0, se) or None / '>x'"""
    for (e1, b1, s1, n1), (e2, b2, s2, n2) in zip(lst, lst[1:]):
        if b1 >= target > b2 and n2 >= 20:
            l1, l2, lt = math.log10(b1), math.log10(b2), math.log10(target)
            w = (l1 - lt) / (l1 - l2)
            e = e1 + w * (e2 - e1)
            slope = (l2 - l1) / (e2 - e1)                       # decades per dB (negative)
            se_l = math.hypot((1 - w) * s1, w * s2) / math.log(10)
            return e, abs(se_l / slope)
    if lst and lst[-1][1] >= target:
        return ">%.1f" % lst[-1][0]
    if lst and lst[0][1] < target:
        return "<%.1f" % lst[0][0]
    return None


def fmt(x):
    if x is None:
        return "-"
    if isinstance(x, str):
        return x
    return "%.2f" % x[0]


def main():
    allres = {}
    for r in rates:
        pts, steps = load(r)
        if not pts:
            continue
        print("\n## Rate %d/%d\n" % (r // 10, r % 10))
        print("Quantiser steps (signal amplitude = 1): " + ", ".join("%s %s" % (NAME[c], steps[c]) for c in ORDER if c in steps and steps[c] and c != "q512"))
        for tgt in TARGETS:
            print("\nEb/N0 [dB] at BER %.0e (largest standard error in the table: see the last line)\n" % tgt)
            print("| input | " + " | ".join("D=%d" % d for d in DEPTHS) + " |")
            print("|---|" + "---|" * len(DEPTHS))
            worst = 0
            for c in ORDER:
                row = []
                for d in DEPTHS:
                    x = cross(pts.get((c, d), []), tgt)
                    allres[(r, c, d, tgt)] = x
                    if isinstance(x, tuple):
                        worst = max(worst, x[1])
                    row.append(fmt(x))
                print("| %s | " % NAME[c] + " | ".join(row) + " |")
            print("\nlargest standard error: %.3f dB" % worst)
        # gain over the taped-out decoder (hard, D=32) and loss against D=128
        for tgt in TARGETS:
            ref = allres.get((r, "h", 32, tgt))
            if not isinstance(ref, tuple):
                continue
            print("\nGain over hard decision D=32 (%.2f dB) at BER %.0e, in dB\n" % (ref[0], tgt))
            print("| input | " + " | ".join("D=%d" % d for d in DEPTHS) + " |")
            print("|---|" + "---|" * len(DEPTHS))
            for c in ORDER:
                row = []
                for d in DEPTHS:
                    x = allres.get((r, c, d, tgt))
                    row.append("%+.2f" % (ref[0] - x[0]) if isinstance(x, tuple) else fmt(x))
                print("| %s | " % NAME[c] + " | ".join(row) + " |")
        for tgt in TARGETS:
            print("\nLoss against D=%d of the same input format at BER %%.0e, in dB\n" % DEPTHS[-1] % tgt)
            print("| input | " + " | ".join("D=%d" % d for d in DEPTHS[:-1]) + " |")
            print("|---|" + "---|" * (len(DEPTHS) - 1))
            for c in ORDER:
                inf = allres.get((r, c, DEPTHS[-1], tgt))
                row = []
                for d in DEPTHS[:-1]:
                    x = allres.get((r, c, d, tgt))
                    row.append("%.2f" % (x[0] - inf[0]) if isinstance(x, tuple) and isinstance(inf, tuple) else fmt(x))
                print("| %s | " % NAME[c] + " | ".join(row) + " |")


if __name__ == "__main__":
    main()
