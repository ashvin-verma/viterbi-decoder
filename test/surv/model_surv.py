"""Reference for viterbi_core_ip with surv_unit: any ROWS, NDEC bits per traceback.

The add-compare-select, its tie rules and the choice of the best state are those of test/ip/model.py
(logical state domain, unbounded metrics); the traceback is written out again here for ROWS and NDEC.
For NDEC = 1 and ROWS = Q*(K-1) the output must equal test/ip/model.py's: checked with `same`.
usage: model_surv.py <out prefix> <K> <ROWS> <NDEC> <hard|soft> <n symbols> <seed> <mode> [same] [tie0]
"""
import sys, os, numpy as np
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'ip'))
import model as ipm
ipm.CODES.setdefault(6, (0o65, 0o57))      # 53, 75: for a K with (2^(K-2)) mod 3 = 1

def decode(rx, doubt, K, ROWS, NDEC, MAG, init, tie0=False):
    M = K - 1; S = 1 << M
    s = np.arange(S); b = s & 1; p0 = s >> 1; p1 = p0 | (S >> 1)
    G = ipm.CODES[K]
    e0 = np.stack([ipm.par(((p0 << 1) | b) & g) for g in G], 1)
    pm = np.full(S, init, dtype=np.int64); pm[0] = 0
    par6 = ipm.par(s)
    hist = []; out = []; peak = 0; prev_min = 0
    LEN = ROWS - NDEC + 1; T0 = ROWS + M - NDEC
    nsplit = 0
    for t in range(len(rx)):
        mag = MAG - doubt[t]
        c0 = ((e0 != rx[t]) * mag).sum(1); c1 = ((e0 == rx[t]) * mag).sum(1)
        m0 = pm[p0] + c0; m1 = pm[p1] + c1
        if tie0:   # acs_bfly TIE0: the predecessor in bank 0 (even parity) wins a tie
            d = np.where(par6[p0] == 0, m1 < m0, m1 <= m0).astype(np.int8)
        else:      # the predecessor whose oldest bit equals the new bit wins
            d = np.where(b == 0, m1 < m0, m1 <= m0).astype(np.int8)
        pm = np.where(d, m1, m0); hist.append(d)
        r = t % M
        a = ((s >> ((r + 1) % M)) | (s << (M - (r + 1) % M))) & (S - 1)
        f = M - 1 - r; bank = par6[a]; a0 = np.where(bank, a ^ (1 << f), a); n = a0 & (S // 2 - 1)
        mn = pm.min(); peak = max(peak, int((pm - prev_min).max())); prev_min = mn
        c = np.flatnonzero(pm == mn); key = n[c] * 2 + (1 - bank[c]); st = int(c[np.argmax(key)])
        if t >= T0 and (t - T0) % NDEC == 0:
            x = st; got = []
            for k in range(LEN):
                dd = int(hist[t - k][x]); x = (x >> 1) | (dd << (M - 1)); got.append(dd)
            out.extend(got[::-1][:NDEC])
    return np.array(out, dtype=np.int8), peak

if __name__ == '__main__':
    pre, K, ROWS, NDEC, kind, N, seed, mode = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5], int(sys.argv[6]), int(sys.argv[7]), sys.argv[8]
    rng = np.random.default_rng(seed); MAG = 3 if kind == 'soft' else 1
    SP = {5: 5, 7: 8, 9: 10}.get(K, 2 * (K - 1)); W = int(np.ceil(np.log2((SP + 1) * MAG + 1))); init = 1 << (W - 1)
    bits = rng.integers(0, 2, N); tx = ipm.encode(bits, K)
    if mode == 'clean': rx = tx.copy(); doubt = np.zeros_like(tx)
    elif mode == 'random':
        rx = rng.integers(0, 2, tx.shape)
        doubt = rng.integers(0, MAG + 1, tx.shape) if kind == 'soft' else np.zeros_like(tx)
    else:
        ebn0 = 10 ** (float(mode) / 10); sig = np.sqrt(1 / (2 * 0.5 * ebn0))
        y = (1 - 2 * tx) + sig * rng.standard_normal(tx.shape); rx = (y < 0).astype(int)
        doubt = (3 - np.minimum(np.rint(np.abs(y) / 0.33), 3)).astype(int) if kind == 'soft' else np.zeros_like(tx)
    tie0 = 'tie0' in sys.argv[9:]
    out, peak = decode(rx, doubt, K, ROWS, NDEC, MAG, init, tie0)
    assert peak < (1 << W), peak
    same = ''
    if 'same' in sys.argv[9:] and not tie0 and NDEC == 1 and ROWS % (K - 1) == 0:
        ref, _ = ipm.decode(rx, doubt, K, ROWS // (K - 1), MAG, init)
        assert (ref == out).all(), 'differs from test/ip/model.py'
        same = ', same as test/ip/model.py'
    with open(pre + '.in', 'w') as f:
        for r, d in zip(rx, doubt): f.write('%x\n' % ((r[0] << 5) | (r[1] << 4) | (d[0] << 2) | d[1]))
    open(pre + '.exp', 'w').write(''.join('%d\n' % b for b in out))
    open(pre + '.n', 'w').write('%d\n' % len(out))
    e = (out != bits[:len(out)]).mean()
    print(f'K={K} ROWS={ROWS} NDEC={NDEC} {kind} {mode}: {N} symbols, {len(out)} bits, BER vs sent {e:.2e}, peak {peak}{same}')
