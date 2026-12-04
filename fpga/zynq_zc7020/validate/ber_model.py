#!/usr/bin/env python3
"""Bit error rate of the decoder model (vitref.Code, bit-exact with the RTL)
on a binary symmetric channel: the reference the board's BER tester is compared
with. The channel flips each code bit with probability thresh / 2^32, exactly
as ber_tester.v does.

    python ber_model.py [--out ber_reference_chip.json] [--workers 8]

Parameters default to the chip's (src/project.v). Takes a few minutes; the
result is kept in the repository and reused by run_validation.py as long as
K, D and the generators match.
"""
import argparse
import json
import os
import sys
import time
from multiprocessing import Pool

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "scripts"))
sys.path.insert(0, os.path.join(HERE, "..", "web"))
import vitref as vr                     # noqa: E402

SKIP = 64          # decoded bits dropped at the start of each stream (start-up from the known state)
BLOCK = 4096       # decoded bits counted per stream
STREAMS = 1024     # streams per work unit

# flip probability, decoded bits to simulate
POINTS = [(0.010, 4.0e8), (0.020, 2.0e8), (0.030, 6.0e7), (0.045, 4.0e7),
          (0.060, 4.0e7), (0.080, 3.0e7), (0.100, 3.0e7)]


def thresh_of(p):
    return min(0xFFFFFFFF, int(round(p * 2 ** 32)))


def _unit(args):
    k, g0, g1, d, thresh, seed = args
    code = vr.Code(k, g0, g1, d)
    rng = np.random.default_rng(seed)
    t = SKIP + BLOCK + d - 1
    bits = rng.integers(0, 2, (STREAMS, t), dtype=np.uint8)
    syms = code.encode_batch(bits)
    f = rng.integers(0, 2 ** 32, (STREAMS, t, 2), dtype=np.uint64) < thresh
    noisy = syms ^ ((f[:, :, 0].astype(np.uint8) << 1) | f[:, :, 1].astype(np.uint8))
    dec = code.decode_batch(noisy)
    errs = (dec[:, SKIP:SKIP + BLOCK] != bits[:, SKIP:SKIP + BLOCK]).sum(axis=1)
    return errs.astype(np.int64), int(f.sum()), int(f.size)


def run_point(pool, k, g0, g1, d, p, bits, seed0):
    thresh = thresh_of(p)
    units = max(1, int(np.ceil(bits / (STREAMS * BLOCK))))
    res = pool.map(_unit, [(k, g0, g1, d, thresh, seed0 + 7919 * i) for i in range(units)], chunksize=1)
    errs = np.concatenate([r[0] for r in res])
    n_bits = errs.size * BLOCK
    mean = errs.mean()
    disp = float(errs.var(ddof=1) / mean) if mean > 0 else 1.0
    return {"p": thresh / 2 ** 32, "thresh": thresh, "bits": int(n_bits), "errs": int(errs.sum()),
            "ber": float(errs.sum() / n_bits),
            # variance of an error count = dispersion x its mean (errors come in bursts)
            "dispersion": max(1.0, disp),
            "channel_flips": sum(r[1] for r in res), "channel_bits": sum(r[2] for r in res)}


def main():
    from chip_params import chip_params
    cp = chip_params()
    ap = argparse.ArgumentParser()
    ap.add_argument("--k", type=int, default=cp["k"])
    ap.add_argument("--d", type=int, default=cp["d"])
    ap.add_argument("--g0", type=lambda s: int(s, 0), default=cp["g0"])
    ap.add_argument("--g1", type=lambda s: int(s, 0), default=cp["g1"])
    ap.add_argument("--scale", type=float, default=1.0, help="multiply the bit counts")
    ap.add_argument("--workers", type=int, default=8)
    ap.add_argument("--out", default=os.path.join(HERE, "ber_reference_chip.json"))
    a = ap.parse_args()
    out = {"config": {"k": a.k, "d": a.d, "g0": a.g0, "g1": a.g1},
           "note": "vitref.Code.decode_batch on a BSC; SKIP/BLOCK/STREAMS = %d/%d/%d" % (SKIP, BLOCK, STREAMS),
           "points": []}
    with Pool(a.workers) as pool:
        for i, (p, bits) in enumerate(POINTS):
            t0 = time.time()
            r = run_point(pool, a.k, a.g0, a.g1, a.d, p, bits * a.scale, 1000003 * (i + 1))
            out["points"].append(r)
            print(f"p={r['p']:.4f}: {r['errs']} errors in {r['bits']:.3g} bits, BER {r['ber']:.3e}, "
                  f"dispersion {r['dispersion']:.1f}  ({time.time() - t0:.0f} s)", flush=True)
            with open(a.out, "w") as fh:
                json.dump(out, fh, indent=1)
    print("wrote", a.out)


if __name__ == "__main__":
    main()
