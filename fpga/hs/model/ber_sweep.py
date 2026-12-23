#!/usr/bin/env python3
"""BER curves from the bit-exact model of the on-chip tester (hsv_model hw:
same PRBS, encoder, Gaussian generator, quantiser and decoder as hsv_ber.v),
against theory.

  ber_sweep.py <hsv_model binary> <dir of the .mem tables> <out.tsv> [procs] [scale of the bit counts]

Each point is split over several model runs with different seeds; the runs
are spread over worker processes.
"""
import math
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

RATE = {0: (1, 2), 1: (2, 3), 2: (3, 4), 3: (5, 6), 4: (7, 8)}
CHUNK = 5_000_000


def qf(x):
    return 0.5 * math.erfc(x / math.sqrt(2))


def union_bound(e_db):
    """Rate 1/2 (171,133), unquantised soft decision."""
    c = [36, 211, 1404, 11633, 77433, 502690, 3322763, 21292910, 134365911, 843425871]
    e = 10 ** (e_db / 10)
    return sum(ck * qf(math.sqrt(2 * (10 + 2 * i) * 0.5 * e)) for i, ck in enumerate(c))


def points(k):
    pts = []
    soft = [(2.0, 2e6), (2.5, 2e6), (3.0, 4e6), (3.5, 1e7), (4.0, 4e7), (4.5, 2e8), (5.0, 8e8), (5.5, 3e9)]
    for e, n in soft:
        pts.append((0, 0, 32768, e, n * k))        # 15 levels, amplitude 4.0 steps
        pts.append((0, 1, 22528, e, n * k))        # 8 levels, amplitude 2.75 steps
    for e, n in [(4.0, 2e6), (5.0, 5e6), (6.0, 4e7), (6.5, 1e8), (7.0, 4e8)]:
        pts.append((0, 2, 32768, e, n * k))        # hard decision
    for rate, es in [(1, (4.0, 4.5, 5.0)), (2, (4.5, 5.0, 5.5)), (3, (5.5, 6.0, 6.5)), (4, (6.0, 6.5, 7.0))]:
        for i, e in enumerate(es):
            pts.append((rate, 0, 32768, e, (2e7, 5e7, 1.5e8)[i] * k))
    return pts


def main():
    model, memdir, out = sys.argv[1:4]
    procs = int(sys.argv[4]) if len(sys.argv) > 4 else 6
    k = float(sys.argv[5]) if len(sys.argv) > 5 else 1.0
    jobs = []
    for pi, (rate, qmode, gain, e, n) in enumerate(points(k)):
        num, den = RATE[rate]
        scale = round(gain / math.sqrt(2 * num / den * 10 ** (e / 10)))
        nchunk = max(1, math.ceil(n / CHUNK))
        nsym = int(min(n, CHUNK))
        per = 4                                     # cores (seeds are per run) per model call
        for c0 in range(0, nchunk, per):
            jobs.append((pi, rate, qmode, gain, scale, e, min(per, nchunk - c0), nsym, 1000 + 97 * pi + c0))

    def run(job):
        pi, rate, qmode, gain, scale, e, ncore, nsym, seed = job
        r = subprocess.run(["nice", "-n", "10", model, "hw", memdir, str(ncore), "2", "124", str(rate), str(qmode),
                            str(gain), str(scale), str(seed), str(nsym)], capture_output=True, text=True, check=True)
        bits = errs = raw = sym = 0
        for line in r.stdout.splitlines():
            f = line.replace(";", " ").replace("(", " ").split()
            i = f.index("all:")
            bits += int(f[i + 2]); errs += int(f[i + 4]); sym += int(f[i + 6]); raw += int(f[i + 8])
        return pi, bits, errs, sym, raw

    acc = {}
    with ThreadPoolExecutor(procs) as ex:
        for pi, bits, errs, sym, raw in ex.map(run, jobs):
            a = acc.setdefault(pi, [0, 0, 0, 0])
            a[0] += bits; a[1] += errs; a[2] += sym; a[3] += raw
    with open(out, "w") as fh:
        fh.write("rate\tqmode\tgain\tscale\tebn0_db\tbits\terrs\tber\traw_ser\traw_theory\tunion_bound_r12\n")
        for pi, (rate, qmode, gain, e, n) in enumerate(points(k)):
            num, den = RATE[rate]
            scale = round(gain / math.sqrt(2 * num / den * 10 ** (e / 10)))
            bits, errs, sym, raw = acc[pi]
            s = gain / scale
            # the sign of the quantiser output: 15 levels round to nearest (threshold at -0.5 step)
            th = (qf(s + 0.5 * 8192 / scale) + qf(s - 0.5 * 8192 / scale)) / 2 if qmode == 0 else qf(s)
            fh.write("%d/%d\t%d\t%d\t%d\t%.1f\t%d\t%d\t%.3e\t%.5e\t%.5e\t%s\n" % (
                num, den, qmode, gain, scale, e, bits, errs, errs / bits, raw / (2 * sym), th,
                "%.3e" % union_bound(e) if rate == 0 else "-"))
    print(open(out).read())


if __name__ == "__main__":
    main()
