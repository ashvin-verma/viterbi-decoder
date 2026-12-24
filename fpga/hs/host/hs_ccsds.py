"""Signals for the receive chain of the full build (rtl/hsv_rx_unit.v): CCSDS
131.0-B frames as channel symbols, closed loops for the loop memory, soft
symbols for the DMA. Pure Python, no numpy, so it also runs on the
board. The coding itself is fpga/zynq_zc7020/validate/ccsds_ref.py."""
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
for d in (HERE, os.path.normpath(os.path.join(HERE, "..", "..", "zynq_zc7020", "validate"))):
    if os.path.exists(os.path.join(d, "ccsds_ref.py")):
        sys.path.insert(0, d)
        break
import ccsds_ref as cr  # noqa: E402

RATE = {0: (1, 2), 1: (2, 3), 2: (3, 4), 3: (5, 6), 4: (7, 8)}
# {C1, C2} sent, per phase of the puncture pattern
KEEP = {0: ["11"], 1: ["11", "01"], 2: ["11", "01", "10"], 3: ["11", "01", "10", "01", "10"],
        4: ["11", "01", "01", "01", "10", "01", "10"]}
# node sync threshold per rate (measured, table in rtl/hsv_sync.v)
THRESH = {0: 450, 1: 235, 2: 160, 3: 100, 4: 70}
LOOP_SYMBOLS = 131072


def rand_bytes(rng, n):
    return bytes(rng.getrandbits(8) for _ in range(n))       # (Random.randbytes needs Python 3.9)


def codeblock(data, depth):
    """223*depth data bytes -> 255*depth as transmitted, before the randomiser."""
    if len(data) != 223 * depth:
        raise ValueError(f"{len(data)} data bytes, need {223 * depth}")
    cws = [cr.rs_codeword(bytes(data[i::depth])) for i in range(depth)]
    return bytes(cws[k % depth][k // depth] for k in range(255 * depth))


def frame_bits(data, depth=1, rs=True):
    """One transfer frame: marker + randomised codeblock (or bare data)."""
    body = codeblock(data, depth) if rs else bytes(data)
    body = bytes(x ^ y for x, y in zip(body, cr.randomizer(len(body))))
    return cr.bits_msb(cr.ASM + body)


def encode(bits, rate, enc=None):
    """Channel bits in the order sent. enc: ConvEnc to carry on from."""
    enc = enc or cr.ConvEnc(invert=(rate == 0))
    keep, out = KEEP[rate], []
    for k, u in enumerate(bits):
        s, kp = enc.bit(u), keep[k % len(keep)]
        if kp[0] == "1":
            out.append(s >> 1)
        if kp[1] == "1":
            out.append(s & 1)
    return out


def closed_loop(data, rate, depth=1, rs=True, invert=False):
    """Channel bits of the same frame over and over, as many times as it takes
    for the end to join up with the start: puncture phase and 32-bit words
    come out even, and the encoder starts in the state it ends in. Returns
    (bits, frames in the loop)."""
    fb = frame_bits(data, depth, rs)
    num, den = RATE[rate]
    period = len(KEEP[rate])
    n = next(n for n in range(1, 1000)
             if n * len(fb) % period == 0 and n * len(fb) * den // num % 32 == 0)
    bits = fb * n
    enc = cr.ConvEnc(invert=(rate == 0))
    enc.d = [bits[-1 - i] for i in range(6)]
    sym = encode(bits, rate, enc)
    if len(sym) > LOOP_SYMBOLS:
        raise ValueError(f"loop of {len(sym)} symbols does not fit ({LOOP_SYMBOLS})")
    return [s ^ int(invert) for s in sym], n


def pack_loop(sym):
    """Channel bits -> words of the loop memory, first symbol in bit 0."""
    return [sum(b << i for i, b in enumerate(sym[k:k + 32])) for k in range(0, len(sym), 32)]


def pack_pairs(s0, s1=()):
    """Two streams' {hard, mag} symbols -> 64-bit words for the DMA (rtl/hsv_dma.v):
    byte k holds symbol k of stream 0 in bits 3:0 and of stream 1 in bits 7:4,
    eight bytes to a word, the first in bits 7:0. The shorter stream and the
    last word are filled up with erasures (mag 0)."""
    n = max(len(s0), len(s1))
    n += -n % 8
    b = bytes(((s0[k] & 15) if k < len(s0) else 0) | (((s1[k] & 15) if k < len(s1) else 0) << 4) for k in range(n))
    return [int.from_bytes(b[i:i + 8], "little") for i in range(0, n, 8)]


def quantise(chan, esn0_db, rng=None, gain=4.0):
    """BPSK + Gaussian noise -> {hard, mag[2:0]}, 15 levels, amplitude = gain steps."""
    rng = rng or random.Random(1)
    sigma = gain / (2 * 10 ** (esn0_db / 10)) ** 0.5
    out = []
    for c in chan:
        y = (-gain if c else gain) + rng.gauss(0, sigma)
        out.append((8 if y < 0 else 0) | min(7, int(abs(y) + 0.5)))
    return out
