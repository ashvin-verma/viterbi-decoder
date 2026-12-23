#!/usr/bin/env python3
"""Reference models and test-vector generators for the CCSDS receive chain
(fpga/hs/rtl/ccsds_frame.v, hsv_sync.v, ccsds_rx.v).

The transmit side is fpga/zynq_zc7020/validate/ccsds_ref.py (ASM, randomiser,
RS(255,223) dual basis, K=7 encoder with G2 inverted at rate 1/2, puncturing).

  chain_ref.py fsync <outprefix> <seed>     bit stream + expected bytes for tb_ccsds_frame
  chain_ref.py ilv   <outprefix> <seed>     byte blocks for tb_ccsds_ilv
  chain_ref.py sync  <outprefix> <seed> <rate> <ebn0> <bits> <junk0> <junk1> <slips>
                                            channel symbols for tb_hsv_sync
  chain_ref.py chain <outprefix> <seed> <rate> <ebn0> <depth> <frames> <junk0> <junk1> [<rs> <flen>]
                                            soft symbols + expected frames for tb_ccsds_rx
"""
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.normpath(os.path.join(HERE, "..", "..", "zynq_zc7020", "validate")))
import ccsds_ref as cr  # noqa: E402

ASM32 = 0x1ACFFC1D


def fsync_model(bits, frame_bytes, tol, miss_max=3):
    """ccsds_fsync, bit for bit. Returns [(byte, first, last)], and the lock
    flag after every bit."""
    out, lock_trace = [], []
    st, sh, inv, lock = "S", 0, 0, 0
    in_asm = False
    bcnt = acnt = rem = mcnt = byt = 0
    first = False
    for b in bits:
        sh = ((sh << 1) | b) & 0xFFFFFFFF
        pc = bin(sh ^ ASM32).count("1")
        m_n, m_i = pc <= tol, pc >= 32 - tol
        if st == "S":
            if m_n or m_i:
                inv, st = int(m_i and not m_n) if not m_n else 0, "C"
                inv = 1 if (m_i and not m_n) else (1 if m_i and m_n else 0)   # RTL: inv <= m_i
                inv = int(m_i)
                in_asm, bcnt, rem, first, mcnt = False, 0, frame_bytes - 1, True, 0
        elif not in_asm:
            byt = ((byt << 1) | (b ^ inv)) & 0xFF
            bcnt += 1
            if bcnt == 8:
                bcnt = 0
                out.append((byt, int(first), int(rem == 0)))
                first = False
                if rem == 0:
                    in_asm, acnt = True, 0
                rem -= 1
        else:
            acnt += 1
            if acnt == 32:
                in_asm, bcnt, rem, first = False, 0, frame_bytes - 1, True
                if (m_i if inv else m_n):
                    mcnt, st, lock = 0, "L", 1
                elif st == "C" or mcnt == miss_max - 1:
                    st, lock = "S", 0
                else:
                    mcnt += 1
        lock_trace.append(lock)
    return out, lock_trace


def gen_fsync(pre, seed, frame_bytes=64, tol=2):
    rng = random.Random(seed)
    rand = cr.randomizer(frame_bytes)
    bits, frames = [], []

    def frame(asm_errs=0, invert=0, bad_asm=False):
        data = bytes(rng.randrange(256) for _ in range(frame_bytes))
        frames.append(data)
        asm = list(cr.bits_msb(cr.ASM))
        if bad_asm:
            asm = [rng.randrange(2) for _ in range(32)]
        for p in rng.sample(range(32), asm_errs):
            asm[p] ^= 1
        body = cr.bits_msb(bytes(x ^ y for x, y in zip(data, rand)))
        return [x ^ invert for x in asm + body]

    bits += [rng.randrange(2) for _ in range(777)]
    for _ in range(6):
        bits += frame()
    bits += frame(asm_errs=2)
    bits += frame(asm_errs=3)              # one miss, lock holds
    for _ in range(3):
        bits += frame()
    for _ in range(4):
        bits += frame(bad_asm=True)        # three misses: back to search
    bits += [rng.randrange(2) for _ in range(301)]   # bit slip
    for _ in range(5):
        bits += frame(invert=1)            # inverted stream
    bits += frame(invert=1, asm_errs=1)
    bits += [rng.randrange(2) for _ in range(5)]
    for _ in range(4):
        bits += frame()
    bits += [0] * 64
    exp, lock = fsync_model(bits, frame_bytes, tol)
    # the bytes after derandomising (what the chain gives out)
    der = []
    k = 0
    for byte, first, last in exp:
        if first:
            k = 0
        der.append((byte ^ rand[k % frame_bytes], first, last))
        k += 1
    with open(pre + "_bits.hex", "w") as fh:
        fh.write("\n".join(str(b) for b in bits) + "\n")
    with open(pre + "_exp.hex", "w") as fh:
        fh.write("\n".join("%03x" % ((f << 9) | (l << 8) | b) for b, f, l in der) + "\n")
    good = sum(1 for i in range(0, len(der) - frame_bytes + 1)
               if der[i][1] and bytes(x[0] for x in der[i:i + frame_bytes]) in frames)
    print("fsync vectors: %d bits, %d bytes expected, %d of %d frames recovered by the model, lock at end %d"
          % (len(bits), len(der), good, len(frames), lock[-1]))


def gen_ilv(pre, seed, depth=5, blocks=4):
    rng = random.Random(seed)
    stim, exp = [], []
    for _ in range(blocks):
        cws = [[rng.randrange(256) for _ in range(255)] for _ in range(depth)]
        chan = [cws[k % depth][k // depth] for k in range(255 * depth)]
        stim += [(b | (0x100 if k == 0 else 0)) for k, b in enumerate(chan)]
        for c in range(depth):
            for p in range(255):
                exp.append(cws[c][p] | (0x100 if p == 0 else 0) | (0x200 if (c == depth - 1 and p == 254) else 0) | (c << 12))
    with open(pre + "_in.hex", "w") as fh:
        fh.write("\n".join("%03x" % v for v in stim) + "\n")
    with open(pre + "_exp.hex", "w") as fh:
        fh.write("\n".join("%04x" % v for v in exp) + "\n")
    print("ilv vectors: depth %d, %d blocks, %d bytes" % (depth, blocks, len(stim)))


# ----------------------------------------------------------------- hsv_sync
PUNC_KEEP = {0: ["11"], 1: ["11", "01"], 2: ["11", "01", "10"],
             3: ["11", "01", "10", "01", "10"],
             4: ["11", "01", "01", "01", "10", "01", "10"]}     # {C1, C2} per phase


def prbs31(n, seed):
    s = (seed & 0x7FFFFFFF) | 1
    out = []
    for _ in range(n):
        b = ((s >> 30) ^ (s >> 27)) & 1
        s = ((s << 1) | b) & 0x7FFFFFFF
        out.append(b)
    return out


def channel_symbols(bits, rate):
    """Encoder + puncturing as transmitted (C2 inverted at rate 1/2)."""
    enc = cr.ConvEnc(invert=(rate == 0))
    keep = PUNC_KEEP[rate]
    out = []
    for k, u in enumerate(bits):
        sym = enc.bit(u)
        kp = keep[k % len(keep)]
        if kp[0] == "1":
            out.append(sym >> 1)
        if kp[1] == "1":
            out.append(sym & 1)
    return out


def quantise(chan, ebn0, rate, rng, gain=3.0):
    """BPSK, noise, 15-level quantiser -> {hard, mag[2:0]}."""
    import numpy as np
    num, den = {0: (1, 2), 1: (2, 3), 2: (3, 4), 3: (5, 6), 4: (7, 8)}[rate]
    esn0 = 10 ** (ebn0 / 10) * num / den
    sigma = gain / (2 * esn0) ** 0.5
    y = gain * (1 - 2 * np.array(chan)) + sigma * rng.standard_normal(len(chan))
    mag = np.minimum(7, np.floor(np.abs(y) + 0.5)).astype(int)
    return [int(h) << 3 | int(m) for h, m in zip(y < 0, mag)]


def depunc_model(syms, flags, rate, inv_c2):
    """hsv_depunc for one stream: [(s0, s1)]. flags[k]: slip given together
    with symbol k (drops symbol k + 1)."""
    keep = PUNC_KEEP[rate]
    out, ph, have, first, spend = [], 0, False, 0, False
    for sym, fl in zip(syms, flags):
        drop, spend = spend, bool(fl)
        if drop:
            continue
        kp = keep[ph]
        c2 = sym ^ (8 if inv_c2 else 0)
        if kp == "11" and not have:
            first, have = sym, True
            continue
        if kp == "11":
            out.append((first, c2))
        elif kp == "10":
            out.append((sym, 0))
        else:
            out.append((0, c2))
        have = False
        ph = (ph + 1) % len(keep)
    return out


def gen_sync(pre, seed, rate, ebn0, nbits, junk0, junk1, nslip):
    import numpy as np
    rng = np.random.default_rng(seed)
    prng = random.Random(seed)
    for s, junk in enumerate((junk0, junk1)):
        bits = prbs31(nbits, 0x1234567 * (s + 1) + seed)
        chan = [prng.randrange(2) for _ in range(junk)] + channel_symbols(bits, rate)
        syms = quantise(chan, ebn0, rate, rng)
        flags = [0] * len(syms)
        for k in prng.sample(range(100, len(syms) - 100), nslip):
            flags[k] = 1
        steps = depunc_model(syms, flags, rate, rate == 0)
        with open("%s_s%d.hex" % (pre, s), "w") as fh:
            fh.write("\n".join("%02x" % (f << 4 | v) for v, f in zip(syms, flags)) + "\n")
        with open("%s_e%d.hex" % (pre, s), "w") as fh:
            fh.write("\n".join("%02x" % (a << 4 | b) for a, b in steps) + "\n")
    print("sync vectors: rate %d, %.1f dB, %d bits, junk %d/%d, %d scripted slips"
          % (rate, ebn0, nbits, junk0, junk1, nslip))


# ----------------------------------------------------------------- whole chain
def codeblock(data, depth):
    """223*depth data bytes -> 255*depth bytes as transmitted (before the
    randomiser): symbol interleaving of depth codewords, 131.0-B 4.3.5."""
    assert len(data) == 223 * depth
    cws = [bytes(data[i::depth]) for i in range(depth)]
    cws = [c + bytes(cr.rs_parity(c)) for c in cws]
    return bytes(cws[k % depth][k // depth] for k in range(255 * depth))


def gen_chain(pre, seed, rate, ebn0, depth, nframes, junk0, junk1, rs=1, flen=0):
    """Two streams of frames: ASM + randomised codeblock (rs = 1) or ASM +
    randomised flen data bytes (rs = 0), convolutionally encoded, punctured,
    noisy. Stream 1 is sent inverted. Expected: the data bytes of every
    frame."""
    import numpy as np
    rng = np.random.default_rng(seed)
    prng = random.Random(seed)
    nd = 223 * depth if rs else flen
    for s, junk in enumerate((junk0, junk1)):
        bits, exp = [], []
        for _ in range(nframes):
            data = bytes(prng.randrange(256) for _ in range(nd))
            exp.append(data)
            body = codeblock(data, depth) if rs else data
            body = bytes(x ^ y for x, y in zip(body, cr.randomizer(len(body))))
            bits += cr.bits_msb(cr.ASM + body)
        bits += cr.bits_msb(cr.ASM) + [prng.randrange(2) for _ in range(700)]   # flushes the last frame
        chan = [prng.randrange(2) for _ in range(junk)] + channel_symbols(bits, rate)
        if s == 1:
            chan = [c ^ 1 for c in chan]
        syms = quantise(chan, ebn0, rate, rng)
        with open("%s_s%d.hex" % (pre, s), "w") as fh:
            fh.write("\n".join("%x" % v for v in syms) + "\n")
        with open("%s_x%d.hex" % (pre, s), "w") as fh:
            fh.write("\n".join("%02x" % b for d in exp for b in d) + "\n")
    print("chain vectors: rate %d, %.1f dB, rs %d depth %d, %d frames of %d data bytes, junk %d/%d"
          % (rate, ebn0, rs, depth, nframes, nd, junk0, junk1))


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "fsync":
        gen_fsync(sys.argv[2], int(sys.argv[3]))
    elif mode == "sync":
        gen_sync(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), float(sys.argv[5]),
                 *(int(a) for a in sys.argv[6:10]))
    elif mode == "chain":
        gen_chain(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), float(sys.argv[5]),
                  *(int(a) for a in sys.argv[6:]))
    elif mode == "ilv":
        gen_ilv(sys.argv[2], int(sys.argv[3]), *(int(a) for a in sys.argv[4:]))
    else:
        sys.exit(__doc__)
