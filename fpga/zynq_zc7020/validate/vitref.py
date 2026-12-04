"""Bit-exact software model of the chip's Viterbi decoder (numpy).

Same decisions as tt_um_viterbi_core: hard-decision add-compare-select with
ties to predecessor 0, start from state 0, best state = the highest-numbered
state among the minima, and after every symbol a traceback of D - (K-1)
survivor rows from the best state (or state 0 with force_state0); the decision
read from the oldest of those rows is the output bit, D-1 symbols behind the
input. Metrics here are plain integers, normalized only to keep them small, so
agreement with the hardware also checks its 4-bit metric arithmetic.

Generators are masks on the register {state, new_bit} with the new bit in the
LSB, the way the RTL parameters G0_OCT / G1_OCT are used.
"""
import numpy as np


def _parity(x):
    return bin(x).count("1") & 1


class Code:
    def __init__(self, k, g0, g1, d):
        self.k, self.g0, self.g1, self.d = k, g0, g1, d
        self.m = k - 1
        self.s = 1 << self.m
        self.rows = d - self.m
        s, m = self.s, self.m
        # encoder output for register value {state, bit}
        self.enc_table = [(_parity(r & g0) << 1) | _parity(r & g1) for r in range(2 * s)]
        j = np.arange(s)
        self.p0 = j >> 1
        self.p1 = (j >> 1) | (s >> 1)
        exp0 = np.array([self.enc_table[((int(p) << 1) | (int(x) & 1)) & (2 * s - 1)]
                         for p, x in zip(self.p0, j)])
        exp1 = np.array([self.enc_table[((int(p) << 1) | (int(x) & 1)) & (2 * s - 1)]
                         for p, x in zip(self.p1, j)])
        ham = np.array([0, 1, 1, 2])
        # branch metric tables: [received symbol][destination state]
        self.bm0 = np.stack([ham[exp0 ^ r] for r in range(4)]).astype(np.int32)
        self.bm1 = np.stack([ham[exp1 ^ r] for r in range(4)]).astype(np.int32)

    # ------------------------------------------------------------------ encoder
    def encode(self, bits, tail=True, state=0):
        """Symbols {c0, c1} for bits, plus K-1 zero tail bits if tail."""
        mask = self.s - 1
        out = []
        for b in list(bits) + ([0] * self.m if tail else []):
            b &= 1
            out.append(self.enc_table[(state << 1) | b])
            state = ((state << 1) | b) & mask
        return out

    # ------------------------------------------------------------------ decoder
    def decode_batch(self, syms, force0=False):
        """syms: array [B, T] of 2-bit symbols, B independent streams from
        reset. Returns array [B, T - (D-1)] of decoded bits (empty if T < D).

        Instead of walking back through the survivor rows after every symbol,
        each state carries the last D-(K-1) decisions of its survivor path
        (register exchange); the bit the hardware's traceback reads from its
        oldest row is the oldest of those, for the state the traceback starts
        from. decode_batch_traceback() is the literal version."""
        syms = np.asarray(syms)
        if syms.ndim == 1:
            syms = syms[None, :]
        b_n, t_n = syms.shape
        s, rows, d = self.s, self.rows, self.d
        half = s >> 1
        pm = np.full((b_n, s), 200, dtype=np.int16)
        pm[:, 0] = 0
        rtype = np.uint32 if rows <= 32 else np.uint64
        reg = np.zeros((b_n, s), dtype=rtype)
        one = rtype(1)
        out = np.zeros((b_n, max(0, t_n - (d - 1))), dtype=np.uint8)
        ar = np.arange(b_n)
        bm0 = self.bm0.astype(np.int16)
        bm1 = self.bm1.astype(np.int16)
        top = rtype(rows - 1)
        for t in range(t_n):
            r = syms[:, t]
            m0 = np.repeat(pm[:, :half], 2, axis=1) + bm0[r]     # predecessor j>>1
            m1 = np.repeat(pm[:, half:], 2, axis=1) + bm1[r]     # predecessor (j>>1) + S/2
            sv = m1 < m0
            pm = np.where(sv, m1, m0)
            pm -= pm.min(axis=1, keepdims=True)
            reg = (np.where(sv, np.repeat(reg[:, half:], 2, axis=1),
                            np.repeat(reg[:, :half], 2, axis=1)) << one) | sv.astype(rtype)
            if t >= d - 1:
                if force0:
                    hist = reg[:, 0]
                else:
                    hist = reg[ar, (s - 1) - np.argmin(pm[:, ::-1], axis=1)]
                out[:, t - (d - 1)] = (hist >> top) & one
        return out

    def decode_batch_traceback(self, syms, force0=False):
        """The same, the way the hardware does it: a traceback through the
        survivor rows after every symbol. Slow; used to check decode_batch."""
        syms = np.asarray(syms)
        if syms.ndim == 1:
            syms = syms[None, :]
        b_n, t_n = syms.shape
        s, rows, d = self.s, self.rows, self.d
        pm = np.full((b_n, s), 1000, dtype=np.int32)
        pm[:, 0] = 0
        hist = np.zeros((rows, b_n, s), dtype=np.uint8)
        out = np.zeros((b_n, max(0, t_n - (d - 1))), dtype=np.uint8)
        ar = np.arange(b_n)
        top = s >> 1
        for t in range(t_n):
            r = syms[:, t]
            m0 = pm[:, self.p0] + self.bm0[r]
            m1 = pm[:, self.p1] + self.bm1[r]
            sv = m1 < m0
            pm = np.where(sv, m1, m0)
            pm -= pm.min(axis=1, keepdims=True)
            hist[t % rows] = sv
            if t >= d - 1:
                if force0:
                    st = np.zeros(b_n, dtype=np.int64)
                else:
                    st = (s - 1) - np.argmin(pm[:, ::-1], axis=1)
                bit = None
                for i in range(rows):
                    bit = hist[(t - i) % rows][ar, st]
                    st = (bit.astype(np.int64) * top) | (st >> 1)
                out[:, t - (d - 1)] = bit
        return out

    def encode_batch(self, bits):
        """bits: array [B, T] -> symbols [B, T], every stream from state 0."""
        bits = np.asarray(bits, dtype=np.int64)
        table = np.array(self.enc_table, dtype=np.uint8)
        state = np.zeros(bits.shape[0], dtype=np.int64)
        out = np.zeros(bits.shape, dtype=np.uint8)
        mask = self.s - 1
        for t in range(bits.shape[1]):
            reg = (state << 1) | bits[:, t]
            out[:, t] = table[reg]
            state = reg & mask
        return out

    def decode(self, syms, force0=False):
        return [int(x) for x in self.decode_batch(np.asarray(syms)[None, :], force0)[0]]


# ---------------------------------------------------------------- Mode 1 packing
def pack_symbols(symbols):
    """4 symbols per byte, first in time in bits [1:0]; zero-padded."""
    symbols = list(symbols) + [0] * (-len(symbols) % 4)
    return bytes(symbols[i] | symbols[i + 1] << 2 | symbols[i + 2] << 4 | symbols[i + 3] << 6
                 for i in range(0, len(symbols), 4))


def unpack_symbols(data):
    return [(b >> s) & 3 for b in data for s in (0, 2, 4, 6)]


def unpack_bits(data):
    """Decoded bytes -> bits, LSB first (bit_packer_8x)."""
    return [(b >> i) & 1 for b in data for i in range(8)]


def pack_bits(bits):
    """Whole bytes only, LSB first: what Mode 1 hands out for these bits."""
    return bytes(sum(bits[i + j] << j for j in range(8)) for i in range(0, len(bits) - 7, 8))


if __name__ == "__main__":
    import random
    import time
    rng = random.Random(1)
    for k, g0, g1, d in ((7, 0o117, 0o155, 32), (7, 0o171, 0o133, 42), (5, 0o23, 0o35, 24), (3, 0o7, 0o5, 12)):
        c = Code(k, g0, g1, d)
        info = [rng.randrange(2) for _ in range(300)]
        sy = c.encode(info) + [0] * (d - 1)
        assert c.decode(sy)[:300] == info, (k, "clean")
        for i in rng.sample(range(300), 12):
            sy[i] ^= 1 << rng.randrange(2)
        dec = c.decode(sy)
        # heavy noise: the two formulations must agree bit for bit
        nrng = np.random.default_rng(k)
        bits = nrng.integers(0, 2, (64, 400))
        noisy = c.encode_batch(bits) ^ (nrng.random((64, 400)) < 0.08) ^ (2 * (nrng.random((64, 400)) < 0.08))
        for f0 in (False, True):
            a, b = c.decode_batch(noisy, f0), c.decode_batch_traceback(noisy, f0)
            assert (a == b).all(), (k, f0)
        print(f"K={k} D={d}: clean ok, 12 flips -> {sum(x != y for x, y in zip(dec, info))} errors, "
              f"register exchange == traceback on 64 noisy streams "
              f"({int((a[:, :400 - d] != bits[:, :400 - d + 0][:, :a.shape[1]]).sum())} bit errors at p=8%)")
    c = Code(7, 0o117, 0o155, 32)
    nrng = np.random.default_rng(0)
    sy = nrng.integers(0, 4, (4096, 300), dtype=np.uint8)
    t0 = time.perf_counter()
    c.decode_batch(sy)
    dt = time.perf_counter() - t0
    print(f"model speed: {4096 * 300 / dt / 1e6:.2f} Mbit/s")
