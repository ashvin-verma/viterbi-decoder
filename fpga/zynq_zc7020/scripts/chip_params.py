#!/usr/bin/env python3
"""The chip's own decoder parameters: the defaults of tt_um_ashvin_viterbi in
src/project.v. The chip-configuration FPGA build, its simulation and the
validation script all take K, D and the generators from here, so the FPGA
cannot drift from what is taped out.

    python chip_params.py            K=7 D=32 G0=0o117 G1=0o155
    python chip_params.py --make     -Ptb_fb_system.K=7 -Ptb_fb_system.D=32 ...
    python chip_params.py --tcl      7 32 79 109
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT_V = os.path.normpath(os.path.join(HERE, "..", "..", "..", "src", "project.v"))


def _num(text):
    text = text.strip().replace("_", "")
    m = re.fullmatch(r"(\d*)'([hHdDoObB])([0-9a-fA-F]+)", text)
    if m:
        return int(m.group(3), {"h": 16, "d": 10, "o": 8, "b": 2}[m.group(2).lower()])
    return int(text)


def chip_params(path=PROJECT_V):
    with open(path, encoding="utf-8") as fh:
        src = fh.read()
    head = src[src.index("module tt_um_ashvin_viterbi"):]
    head = head[:head.index(") (")]
    out = {}
    for key, name in (("k", "K"), ("d", "D_TB"), ("rate", "RATE"), ("g0", "G0_OCT"), ("g1", "G1_OCT")):
        m = re.search(r"parameter\s+" + name + r"\s*=\s*([^,\s/]+)", head)
        if not m:
            raise ValueError(f"no default for {name} in {path}")
        out[key] = _num(m.group(1))
    return out


def min_wm(k, rate=2):
    """Path-metric bits of the chip build (project.v min_wm, no debug taps)."""
    w = 1
    while (1 << w) <= rate * k:
        w += 1
    return w


if __name__ == "__main__":
    p = chip_params()
    if "--make" in sys.argv:
        print(" ".join(f"-Ptb_fb_system.{n}={p[k]}" for n, k in (("K", "k"), ("D", "d"), ("G0", "g0"), ("G1", "g1"))))
    elif "--tcl" in sys.argv:
        print(p["k"], p["d"], p["g0"], p["g1"])
    else:
        print(f"K={p['k']} D={p['d']} G0=0o{p['g0']:o} G1=0o{p['g1']:o} rate=1/{p['rate']} Wm={min_wm(p['k'], p['rate'])}")
