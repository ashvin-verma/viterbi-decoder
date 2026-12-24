#!/usr/bin/env python3
"""Path-metric spread of the K=7 171/133 code (masks 0o117/0o155 in the core's
tap order): tables and the exact worst case of the stored value.

Conventions (as in src/expected_bits.v): reg = (pred << 1) | b, 7 bits,
outputs parity(reg & 0o117), parity(reg & 0o155), next state = reg & 63.
Soft input: sign + magnitude 0..MAG; a code bit that disagrees with the sign
costs its magnitude.

Stored value of state s after symbol t+1:  M_{t+1}(s) - min_s' M_t(s').

Everything here is computed from weights of paths in the code trellis; the
proof that these numbers are the exact worst case over all received
sequences is in docs/v2_survivor_notes.md, and spread_search.cpp checks them
by exhaustive and directed search over received sequences.
"""
import sys

K = 7
M = K - 1
S = 1 << M
G = (0o117, 0o155)
INF = 10 ** 6


def par(x):
    return bin(x).count("1") & 1


def out_w(pred, b, g=G):
    r = (pred << 1) | b
    return sum(par(r & gi) for gi in g)


# weight of the branch pred -> succ in the difference (linear) trellis
def step(vec, g=G):
    """vec[s] = min weight of a path ending in s; one trellis step."""
    new = [INF] * S
    for p in range(S):
        if vec[p] >= INF:
            continue
        for b in (0, 1):
            n = ((p << 1) | b) & (S - 1)
            w = vec[p] + out_w(p, b, g)
            if w < new[n]:
                new[n] = w
    return new


def tables(T=64, g=G):
    # W0[t][d]: min weight of a t-step path from state 0 to d
    # Vp[t][d]: min weight of a t-step path from any state != 0 to d
    W0 = [[0] + [INF] * (S - 1)]
    Vp = [[INF] + [0] * (S - 1)]
    for _ in range(T):
        W0.append(step(W0[-1], g))
        Vp.append(step(Vp[-1], g))
    # W[d]: min weight of a path of any length from 0 to d (zero loop at 0 is free)
    W = W0[-1]
    assert W == W0[-2] == W0[T // 2], "W0 has not converged"
    return W0, Vp, W


def g_pair(u, v, mag):
    """Largest min(u + c, v + cb) over one received symbol: each of the two
    code bits has magnitude 0..mag and counts against exactly one of the two
    predecessors (their branch labels are complements)."""
    best = 0
    for m1 in range(mag + 1):
        for m2 in range(mag + 1):
            for c, cb in ((0, m1 + m2), (m1, m2), (m2, m1), (m1 + m2, 0)):
                best = max(best, min(u + c, v + cb))
    return best


def stored_max(B, mag):
    """Worst stored value one symbol after the spreads B[d] (already times mag)."""
    return max(g_pair(B[x], B[x | (S >> 1)], mag) for x in range(S >> 1))


def main():
    W0, Vp, W = tables()
    print("code", [oct(x) for x in G], "K", K)
    print("W = max_d min weight 0 -> d :", max(W))
    hist = {}
    for d in range(S):
        hist.setdefault(W[d], []).append(d)
    for w in sorted(hist):
        print("  weight %d: %2d states %s" % (w, len(hist[w]), " ".join("%02o" % d for d in hist[w]) if len(hist[w]) <= 12 else ""))
    # length of the shortest minimum-weight path, per state
    Lmin = [next(t for t in range(len(W0)) if W0[t][d] == W[d]) for d in range(S)]
    print("longest of the shortest min-weight paths:", max(Lmin), "steps")
    print("pairs (x, x+32) with both weights = W:", [(x, x | 32) for x in range(32) if W[x] == max(W) and W[x | 32] == max(W)])
    print()
    print("t   max W0_t (reachable)  unreachable  max Vp_t")
    for t in range(0, 20):
        reach = [w for w in W0[t] if w < INF]
        print("%2d  %3d                   %3d          %3d" % (t, max(reach), S - len(reach), max(v for v in Vp[t] if v < INF)))
    print()
    for mag in (1, 2, 3, 7):
        ss = stored_max([mag * w for w in W], mag)
        print("mag 0..%d: steady-state spread = %d, stored max = %d" % (mag, mag * max(W), ss))
    print()
    # start-up: state 0 starts at 0, the others at C
    mag = 3
    print("start-up, mag 0..3: worst spread and worst stored value against C (state 0 = 0, others = C)")
    print("  C   max spread (at t)   max stored (at t)   fits 5 bits")
    for C in list(range(0, 33)) + [INF]:
        worst_sp, worst_st = (0, 0), (0, 0)
        for t in range(0, 60):
            if C >= INF and t < M:
                continue          # C = inf: unreachable states are not defined before t = M
            B = [min(mag * W0[t][d], C + mag * Vp[t][d]) for d in range(S)]
            sp = max(B)
            st = stored_max(B, mag)
            if sp > worst_sp[0]:
                worst_sp = (sp, t)
            if st > worst_st[0]:
                worst_st = (st, t + 1)
        cs = "inf" if C >= INF else "%3d" % C
        print("  %s  %3d (t=%2d)         %3d (t=%2d)          %s" % (cs, worst_sp[0], worst_sp[1], worst_st[0], worst_st[1], "yes" if worst_st[0] <= 31 else "NO"))
    # per-time detail for a few C
    for C in (21, 22, 24, 25, 27, INF):
        row = []
        for t in range(0, 24):
            if C >= INF and t < M:
                row.append(" -")
                continue
            B = [min(mag * W0[t][d], C + mag * Vp[t][d]) for d in range(S)]
            row.append("%2d" % stored_max(B, mag))
        print("stored max at t+1, C=%s:" % ("inf" if C >= INF else C), " ".join(row))
    # start-state protection: cheapest wrong start. A path that starts in state
    # sigma != 0 pays C; how many code bits (weight) must it also disagree in
    # before it has merged with the right path, as a function of how many of the
    # first information bits it gets wrong.
    print()
    print("min weight of a path from a state != 0 that merges with the all-zero path (any input bits):",
          min(Vp[t][0] for t in range(1, 40)))
    # paths from sigma != 0 with at least one wrong information bit: track a flag
    # vec[(s, flag)]
    cur = {(s, 0): 0 for s in range(1, S)}
    best_wrong = INF
    for t in range(1, 60):
        nxt = {}
        for (s, f), w in cur.items():
            for b in (0, 1):
                n = ((s << 1) | b) & (S - 1)
                key = (n, f | b)
                ww = w + out_w(s, b)
                if ww < nxt.get(key, INF):
                    nxt[key] = ww
        cur = nxt
        if (0, 1) in cur:
            best_wrong = min(best_wrong, cur[(0, 1)])
    print("min weight of a path from a state != 0 with a wrong information bit, back to state 0:", best_wrong,
          " (free distance: 10)")


if __name__ == "__main__":
    main()
