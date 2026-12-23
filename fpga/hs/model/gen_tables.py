#!/usr/bin/env python3
"""Tables of the hardware Gaussian generator (fpga/hs/rtl/hsv_gauss.v).

  hsv_ftab.mem  radius r = sqrt(-2 ln u) of Box-Muller, index {e[5:0], m[6:0]}:
                u = 2^-(e+1) * (1 + (m + 0.5)/128), i.e. e leading zeros and
                seven more bits. Unsigned, 13 fraction bits (17 bits).
  hsv_trig.mem  cos(2 pi (i + 0.5) / 2048), signed, 16 fraction bits (18 bits).
                sin is the same table read 512 entries back.

`gen_tables.py check` enumerates every (e, m, angle) the hardware can produce
with its probability and compares the distribution of r*cos with N(0,1).
"""
import math
import os
import sys

EB, MB, NA, RF, TF = 6, 7, 2048, 13, 16
HERE = os.path.dirname(os.path.abspath(__file__))
RTL = os.path.normpath(os.path.join(HERE, "..", "rtl"))


def ftab():
    out = []
    for e in range(1 << EB):
        for m in range(1 << MB):
            u = 2.0 ** -(e + 1) * (1 + (m + 0.5) / (1 << MB))
            out.append(int(round(math.sqrt(-2.0 * math.log(u)) * (1 << RF))))
    return out


def trig():
    return [int(round(math.cos(2 * math.pi * (i + 0.5) / NA) * (1 << TF))) for i in range(NA)]


def write():
    f, t = ftab(), trig()
    assert max(f) < (1 << 17) and max(abs(x) for x in t) < (1 << 17)
    with open(os.path.join(RTL, "hsv_ftab.mem"), "w", newline="\n") as fh:
        fh.write("\n".join("%05x" % v for v in f) + "\n")
    with open(os.path.join(RTL, "hsv_trig.mem"), "w", newline="\n") as fh:
        fh.write("\n".join("%05x" % (v & 0x3FFFF) for v in t) + "\n")
    print("wrote %d radius and %d angle entries to %s" % (len(f), len(t), RTL))


def check():
    import numpy as np
    from scipy.stats import norm
    r = np.array(ftab(), dtype=np.float64) / (1 << RF)
    pr = np.repeat(2.0 ** -(np.arange(1 << EB) + 1.0), 1 << MB) / (1 << MB)
    pr[-(1 << MB):] *= 2                      # the last e also stands for "all 64 bits zero"
    c = np.array(trig(), dtype=np.float64) / (1 << TF)
    # the hardware rounds r*c to 20 fraction bits
    x = np.floor(np.outer(r, c) * (1 << 20) + 0.5).ravel() / (1 << 20)
    w = np.repeat(pr / NA, NA)
    o = np.argsort(x, kind="stable")
    x, cw = x[o], np.cumsum(w[o])
    t = np.linspace(-9, 9, 3601)
    F = np.concatenate([[0.0], cw])[np.searchsorted(x, t, side="right")]
    print("largest radius %.3f, variance %.6f, total probability %.12f" % (r.max(), float((w[o] * x * x).sum()), cw[-1]))
    print("max |F - Phi| = %.2e" % np.abs(F - norm.cdf(t)).max())
    for tt in (1, 2, 3, 4, 5, 6, 7, 8):
        print("  P(x > %d sigma) / Q(%d) - 1 = %+.1e" % (tt, tt, w[o][x > tt].sum() / norm.sf(tt) - 1))


if __name__ == "__main__":
    (check if len(sys.argv) > 1 and sys.argv[1] == "check" else write)()
