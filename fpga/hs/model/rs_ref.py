#!/usr/bin/env python3
"""Reference for fpga/hs/rtl/rs_dec.v: CCSDS Reed-Solomon (255,223) decoding.

Field GF(2^8), polynomial 0x187; generator roots alpha^(11*(112+j)), j = 0..31;
16 correctable symbols. Encoder and the dual-basis tables come from
fpga/zynq_zc7020/validate/ccsds_ref.py (checked there against gr-satellites).

Two decoders, written independently of each other:

  rs_decode()    textbook: syndromes, Berlekamp-Massey with inversion, Chien,
                 Forney with Omega = S*Lambda mod x^32. Gives the expected
                 results for the RTL testbench.
  ribm_decode()  the arithmetic of the RTL, step for step: reformulated
                 inversionless Berlekamp-Massey (RiBM) on 49 cells, and the
                 error value from the high half of S*Lambda. `selftest` runs
                 the two against each other.

Commands:
  rs_ref.py selftest [n]
  rs_ref.py gen <outprefix> <dual 0|1> <mode> <codewords> <seed>
       mode: b2b (no gaps), gaps (random gaps), trunc (gaps, cut-off codewords
       and stray bytes), rst (as b2b/gaps, with resets in the middle of the
       stream). Writes <outprefix>_stim.hex (one line per clock: bit 11 = rst,
       bit 10 = last byte of a codeword that completes, bit 9 = in_valid,
       bit 8 = in_first, bits 7:0 = in_byte) and <outprefix>_exp.hex (per
       codeword that comes out, whole or cut by a reset: 255 lines of expected
       out_byte, then one line {fail, nerr[4:0]}).
"""
import json
import os
import random
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.normpath(os.path.join(_HERE, "..", "..", "zynq_zc7020", "validate")))
import ccsds_ref as cr  # noqa: E402

EXP, LOG = cr._EXP, cr._LOG
TO_DUAL, TO_CONV = cr._TO_DUAL, cr._TO_CONV
N, K, T2, T = 255, 223, 32, 16
FCR, PRIM = 112, 11
ROOTS = [EXP[(PRIM * (FCR + j)) % 255] for j in range(T2)]


def gmul(a, b):
    return 0 if a == 0 or b == 0 else EXP[LOG[a] + LOG[b]]


def ginv(a):
    return EXP[255 - LOG[a]]


def beta(n):
    """(alpha^11)^n"""
    return EXP[(PRIM * n) % 255]


def encode(data):
    """223 conventional-basis bytes -> 255-byte codeword, conventional basis."""
    dual = cr.rs_codeword(bytes(TO_DUAL[d] for d in data))
    return [TO_CONV[b] for b in dual]


def syndromes(r):
    out = []
    for j in range(T2):
        s = 0
        for b in r:
            s = gmul(s, ROOTS[j]) ^ b
        out.append(s)
    return out


def poly_eval(p, x):
    y = 0
    for c in reversed(p):
        y = gmul(y, x) ^ c
    return y


# ------------------------------------------------------------------ textbook
def rs_decode(r):
    """r: 255 conventional bytes in transmission order.
    Returns (bytes out, nerr, fail). On fail the bytes are r unchanged."""
    r = list(r)
    S = syndromes(r)
    if not any(S):
        return r, 0, False
    lam, B, L, m, b = [1], [1], 0, 1, 1
    for n in range(T2):
        d = S[n]
        for i in range(1, L + 1):
            if i < len(lam):
                d ^= gmul(lam[i], S[n - i])
        if d == 0:
            m += 1
            continue
        coef = gmul(d, ginv(b))
        new = lam + [0] * max(0, len(B) + m - len(lam))
        for i, bb in enumerate(B):
            new[i + m] ^= gmul(coef, bb)
        if 2 * L <= n:
            B, b, L, m = lam, d, n + 1 - L, 1
        else:
            m += 1
        lam = new
    while len(lam) > 1 and lam[-1] == 0:
        lam.pop()
    if L > T or len(lam) - 1 != L:
        return r, 0, True
    # error at transmitted index k has locator X = beta^(254-k), 1/X = beta^(k+1)
    pos = [k for k in range(N) if poly_eval(lam, beta(k + 1)) == 0]
    if len(pos) != L:
        return r, 0, True
    omega = [0] * T2
    for i, a in enumerate(S):
        for j, c in enumerate(lam):
            if i + j < T2:
                omega[i + j] ^= gmul(a, c)
    dlam = [lam[i] if i % 2 == 1 else 0 for i in range(1, len(lam))]   # Lambda'
    out = r[:]
    for k in pos:
        xi = beta(k + 1)
        x = beta(254 - k)
        num = gmul(poly_eval(omega, xi), EXP[(LOG[x] * (255 + 1 - FCR)) % 255])
        den = poly_eval(dlam, xi)
        if den == 0:
            return r, 0, True
        out[k] ^= gmul(num, ginv(den))
    if any(syndromes(out)):
        return r, 0, True
    return out, L, False


# ------------------------------------------------------------------ as the RTL
def ribm(S):
    """Reformulated inversionless Berlekamp-Massey on 3t+1 = 49 cells.
    Returns (lam[0..16], omh[0..15], k): k = 32 - 2L."""
    d = list(S) + [0] * T + [1]
    th = list(d)
    gamma, k = 1, 0
    for _ in range(T2):
        d0 = d[0]
        sel = d0 != 0 and k >= 0
        nd = [gmul(gamma, d[i + 1] if i + 1 <= 3 * T else 0) ^ gmul(d0, th[i]) for i in range(3 * T + 1)]
        if sel:
            th = [d[i + 1] if i + 1 <= 3 * T else 0 for i in range(3 * T + 1)]
            gamma, k = d0, -k - 1
        else:
            k += 1
        d = nd
    return d[T:2 * T + 1], d[:T], k


def ribm_decode(r):
    """Same results as rs_decode, by the RTL's arithmetic:
    at step k (transmitted index), with y = beta^(k+1):
        root   iff  sum_j lam[j] y^j == 0
        value  =    sum_j omh[j] y^(j+144)  /  sum_{j odd} lam[j] y^j
    fail iff L > 16 or the number of roots over the 255 steps is not L."""
    r = list(r)
    lam, omh, k = ribm(syndromes(r))
    if k < 0:
        return r, 0, True
    L = (T2 - k) // 2
    out, roots = r[:], 0
    for kk in range(N):
        y = beta(kk + 1)
        if poly_eval(lam, y) != 0:
            continue
        roots += 1
        w = 0
        for j, c in enumerate(omh):
            w ^= gmul(c, EXP[(LOG[y] * (j + FCR + T2)) % 255])
        lo = 0
        for j in range(1, T + 1, 2):
            lo ^= gmul(lam[j], EXP[(LOG[y] * j) % 255])
        out[kk] ^= gmul(w, ginv(lo)) if lo else 0
    if roots != L:
        return r, 0, True
    return out, L, False


# ------------------------------------------------------------------ test data
def gr_vectors():
    path = os.path.normpath(os.path.join(_HERE, "..", "..", "..", "test", "ccsds_rs_vectors.json"))
    with open(path) as fh:
        return [[TO_CONV[b] for b in bytes.fromhex(c)] for c in json.load(fh)["codewords"]]


def corrupt(cw, nerr, rng, force=()):
    pos = set(p for p in force if 0 <= p < N)
    while len(pos) < nerr:
        pos.add(rng.randrange(N))
    out = list(cw)
    for p in list(pos)[:max(nerr, len(pos))]:
        out[p] ^= rng.randrange(1, 256)
    return out


def long_lfsr_word(rng):
    """A word for which Berlekamp-Massey ends with L = 17 (k < 0): a codeword
    with 15 errors, plus a multiple of prod_{j=0..30} (x - root_j), which
    changes the last syndrome only. Far from every codeword."""
    gp = [1]
    for j in range(T2 - 1):
        nxt = [0] * (len(gp) + 1)
        for i, c in enumerate(gp):
            nxt[i + 1] ^= c
            nxt[i] ^= gmul(c, ROOTS[j])
        gp = nxt
    w = corrupt(encode([rng.randrange(256) for _ in range(K)]), 15, rng)
    c = rng.randrange(1, 256)
    for d, coef in enumerate(gp):
        w[254 - d] ^= gmul(c, coef)
    return w


def make_cases(n, rng):
    """List of (received conventional bytes, note). Mix of every error count."""
    cases = [(cw, "gr-satellites clean") for cw in gr_vectors()]
    cases += [(long_lfsr_word(rng), "99 errors (L = 17)") for _ in range(3)]
    i = 0
    while len(cases) < n:
        cw = encode([rng.randrange(256) for _ in range(K)])
        sel = i % 8
        if sel < 5:
            ne = i % 17                                   # 0..16
        elif sel < 7:
            ne = 17 + (i * 7) % 24                        # 17..40
        else:
            ne = 16
        force = ()
        if i % 5 == 1:
            force = (0,)
        elif i % 5 == 2:
            force = (254,)
        elif i % 5 == 3:
            force = (0, 254, 223 + rng.randrange(32))
        if ne == 0:
            force = ()
        elif len(force) > ne:
            force = force[:ne]
        cases.append((corrupt(cw, ne, rng, force), "%d errors" % ne))
        i += 1
    return cases


def selftest(n=400):
    rng = random.Random(20261223)
    assert cr.check_rs_vectors() == 6
    for cw in gr_vectors():
        assert not any(syndromes(cw)), "gr-satellites codeword has syndromes"
    nfail = nmis = 0
    for t in range(n):
        data = [rng.randrange(256) for _ in range(K)]
        cw = encode(data)
        ne = t % 41
        rx = corrupt(cw, ne, rng, (0, 254) if t % 3 == 0 and ne >= 2 else ())
        a = rs_decode(rx)
        b = ribm_decode(rx)
        assert a == b, "decoders disagree at %d errors" % ne
        if ne <= T:
            assert a == (cw, ne, False), "not corrected at %d errors" % ne
        else:
            nfail += a[2]
            nmis += (not a[2])
    for _ in range(5):
        w = long_lfsr_word(rng)
        assert ribm(syndromes(w))[2] < 0 and rs_decode(w) == ribm_decode(w) == (w, 0, True)
    print("selftest: %d words, textbook and RiBM arithmetic agree; beyond 16 errors: %d flagged, %d decoded to another codeword"
          % (n, nfail, nmis))


LAT = 497          # clocks from the last byte in to the first byte out


def gen(prefix, dual, mode, ncw, seed):
    rng = random.Random(seed)
    stim, blocks = [], []          # blocks: [index of last byte in stim, 256 expected entries]
    conv_out = (lambda v: TO_DUAL[v]) if dual else (lambda v: v)
    stats = {"clean": 0, "corrected": 0, "fail": 0, "miscorrected": 0, "truncated": 0, "stray": 0,
             "resets": 0, "lost to reset": 0, "cut by reset": 0}

    def idle(n):
        for _ in range(n):
            stim.append(rng.randrange(0x200) & 0x1FF)          # valid = 0, first/byte random

    def reset():
        """A reset now. Codewords still inside the decoder are lost; one whose
        burst has begun is cut. Keeps a few clocks away from the two edges so
        that the expectation does not hang on one clock."""
        while True:
            nr, edge = len(stim), False
            for nl, _ in blocks:
                first = nl + LAT + 1                           # testbench clock of its first byte
                if abs(first - nr) <= 4 or abs(first + 254 - nr) <= 4:
                    edge = True
            if not edge:
                break
            idle(3)
        keep = []
        for nl, blk in blocks:
            first = nl + LAT + 1
            if first > nr:
                stim[nl] &= ~0x400                             # never comes out
                stats["lost to reset"] += 1
                continue
            if first + 254 > nr:
                stats["cut by reset"] += 1
            keep.append([nl, blk])
        blocks[:] = keep
        for _ in range(rng.randrange(1, 4)):
            stim.append(0x800 | (rng.randrange(0x400)))        # inputs do anything during reset
        stats["resets"] += 1

    for _ in range(8):
        stim.append(0x800)
    idle(8)
    for ci, (rx, note) in enumerate(make_cases(ncw, rng)):
        wire = [conv_out(v) for v in rx]
        gaps = mode in ("gaps", "trunc") or (mode == "rst" and (ci // 16) % 2 == 1)
        if mode == "rst" and ci % 9 == 4:
            # reset in the middle of this codeword: it is lost with those in flight
            cut = rng.randrange(1, N)
            for i, b in enumerate(wire[:cut]):
                stim.append(0x200 | (0x100 if i == 0 else 0) | b)
            reset()
            for b in wire[cut:]:
                stim.append(0x200 | b)                         # the rest: stray bytes, ignored
            stats["lost to reset"] += 1
            continue
        if mode == "rst" and ci % 9 == 8:
            idle(rng.randrange(0, 900))                        # reset between codewords, any phase
            reset()
        if mode == "trunc" and ci % 4 == 2:
            cut = rng.choice([1, 2, 100, 253, 254])            # cut-off codeword first
            junk = [rng.randrange(256) for _ in range(cut)]
            for i, b in enumerate(junk):
                stim.append(0x200 | (0x100 if i == 0 else 0) | b)
                if rng.random() < 0.3:
                    idle(rng.randrange(1, 4))
            stats["truncated"] += 1
        for i, b in enumerate(wire):
            nl = len(stim)                                     # ends as the index of the last byte
            stim.append((0x400 if i == N - 1 else 0) | 0x200 | (0x100 if i == 0 else 0) | b)
            if gaps and i != N - 1:
                if rng.random() < 0.25:
                    idle(rng.randrange(1, 5))
                elif rng.random() < 0.002:
                    idle(rng.randrange(200, 700))
        if mode == "trunc" and ci % 4 == 0:
            for _ in range(rng.randrange(1, 6)):               # stray bytes, no in_first
                stim.append(0x200 | rng.randrange(256))
            stats["stray"] += 1
        if gaps and rng.random() < 0.5:
            idle(rng.randrange(1, 40))
        out, nerr, fail = rs_decode(rx)
        ne_true = int(note.split()[0]) if note[0].isdigit() else 0
        if fail:
            stats["fail"] += 1
        elif ne_true > T:
            stats["miscorrected"] += 1
        elif nerr:
            stats["corrected"] += 1
        else:
            stats["clean"] += 1
        blocks.append([nl, [conv_out(v) for v in out] + [(0x20 if fail else 0) | nerr]])
    idle(1400)
    exp = [e for _, blk in blocks for e in blk]
    with open(prefix + "_stim.hex", "w") as fh:
        fh.write("\n".join("%03x" % s for s in stim) + "\n")
    with open(prefix + "_exp.hex", "w") as fh:
        fh.write("\n".join("%02x" % e for e in exp) + "\n")
    print("%s dual=%d: %d codewords sent (%s); expect %d out, %d clocks" % (mode, dual, ncw,
          ", ".join("%s %d" % kv for kv in stats.items() if kv[1]), len(blocks), len(stim)))
    return len(stim), len(blocks)


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "selftest":
        selftest(int(sys.argv[2]) if len(sys.argv) > 2 else 400)
    elif len(sys.argv) == 7 and sys.argv[1] == "gen":
        gen(sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5]), int(sys.argv[6]))
    else:
        sys.exit(__doc__)
