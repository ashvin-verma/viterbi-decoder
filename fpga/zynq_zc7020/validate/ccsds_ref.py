"""Software reference for the chip's CCSDS transmitter (CCSDS 131.0-B).

ASM, pseudo-randomizer, Reed-Solomon (255,223) in the dual basis, the K=7
(171,133) convolutional encoder with G2 inverted, and the punctured rates.
Independent of the RTL: the RS encoder is the textbook LFSR over GF(2^8) with
Berlekamp's dual-basis conversion, and check_rs_vectors() compares it with the
gr-satellites codewords in test/ccsds_rs_vectors.json.
"""
import json
import os

ASM = bytes.fromhex("1ACFFC1D")
RS_K, RS_PARITY = 223, 32

# CCSDS 131.0-B-5 table 3-1: (C1 row, C2 row) per rate code (uio_in[2:0])
PUNCTURE = {1: ("10", "11"), 2: ("101", "110"), 3: ("10101", "11010"),
            4: ("1000101", "1111010")}
RATE_NAME = {0: "1/2", 1: "2/3", 2: "3/4", 3: "5/6", 4: "7/8"}


def bits_msb(data):
    return [(b >> (7 - i)) & 1 for b in data for i in range(8)]


def bytes_msb(bits):
    """Whole bytes only; a trailing partial byte is dropped."""
    out = bytearray()
    for i in range(0, len(bits) - 7, 8):
        v = 0
        for b in bits[i:i + 8]:
            v = (v << 1) | b
        out.append(v)
    return bytes(out)


def randomizer(n):
    """h(x) = x^8 + x^7 + x^5 + x^3 + 1, all-ones seed; first bytes FF 48 0E C0."""
    s, out = 0xFF, bytearray()
    for _ in range(n):
        out.append(s)
        for _ in range(8):
            s = ((s << 1) & 0xFF) | ((s ^ (s >> 2) ^ (s >> 4) ^ (s >> 7)) & 1)
    return bytes(out)


# ----------------------------------------------------------------- Reed-Solomon
_GF_POLY = 0x187            # x^8 + x^7 + x^2 + x + 1
_FCR, _PRIM = 112, 11       # roots alpha^(11*(112+j)), j = 0..31
_TAL = (0x8D, 0xEF, 0xEC, 0x86, 0xFA, 0x99, 0xAF, 0x7B)   # Berlekamp's basis change


def _build_rs():
    exp, log = [0] * 510, [0] * 256
    x = 1
    for i in range(255):
        exp[i] = exp[i + 255] = x
        log[x] = i
        x <<= 1
        if x & 0x100:
            x ^= _GF_POLY
    gen = [1]                                   # coefficients, lowest degree first
    for j in range(RS_PARITY):
        root = exp[(_PRIM * (_FCR + j)) % 255]
        nxt = [0] * (len(gen) + 1)
        for i, c in enumerate(gen):
            nxt[i + 1] ^= c                     # c * x
            if c:
                nxt[i] ^= exp[log[c] + log[root]]
        gen = nxt
    to_dual, to_conv = [0] * 256, [0] * 256
    for i in range(256):
        v = 0
        for j in range(8):
            for k in range(8):
                if i >> k & 1:
                    v ^= _TAL[7 - k] & (1 << j)
        to_dual[i] = v
        to_conv[v] = i
    return exp, log, gen, to_dual, to_conv


_EXP, _LOG, _GEN, _TO_DUAL, _TO_CONV = _build_rs()


def rs_parity(data):
    """32 parity bytes for 223 data bytes, both in the dual basis, in the order
    they are transmitted."""
    assert len(data) == RS_K
    reg = [0] * RS_PARITY                       # reg[0] is the next symbol out
    for d in data:
        fb = _TO_CONV[d] ^ reg[0]
        reg = reg[1:] + [0]
        if fb:
            lf = _LOG[fb]
            for j in range(RS_PARITY):
                g = _GEN[RS_PARITY - 1 - j]
                if g:
                    reg[j] ^= _EXP[lf + _LOG[g]]
    return bytes(_TO_DUAL[r] for r in reg)


def rs_codeword(data):
    return bytes(data) + rs_parity(data)


def rs_vector_file():
    here = os.path.dirname(os.path.abspath(__file__))
    return os.path.normpath(os.path.join(here, "..", "..", "..", "test", "ccsds_rs_vectors.json"))


def check_rs_vectors(path=None):
    """Compare rs_parity() with the gr-satellites codewords shipped with the
    chip's tests. Returns the number of codewords checked."""
    with open(path or rs_vector_file()) as fh:
        words = [bytes.fromhex(c) for c in json.load(fh)["codewords"]]
    for i, cw in enumerate(words):
        assert len(cw) == 255, f"vector {i}: {len(cw)} bytes"
        got = rs_parity(cw[:RS_K])
        assert got == cw[RS_K:], f"RS reference disagrees with gr-satellites vector {i}"
    return len(words)


# ------------------------------------------------------------- convolutional code
class ConvEnc:
    """G1 = 1+D+D^2+D^3+D^6 (171), G2 = 1+D^2+D^3+D^5+D^6 (133); G2 inverted at
    rate 1/2, not on the punctured codes (131.0-B 3.4.1). State runs on across
    frames."""

    def __init__(self, invert=True):
        self.d = [0] * 6
        self.inv = int(invert)

    def bit(self, u):
        d = self.d
        g1 = u ^ d[0] ^ d[1] ^ d[2] ^ d[5]
        g2 = self.inv ^ u ^ d[1] ^ d[2] ^ d[4] ^ d[5]
        self.d = [u] + d[:5]
        return (g1 << 1) | g2


class TxModel:
    """The transmitter from the moment ui_in[6] rises: send(data, first) gives
    the capture entries for one run of the engine, as it packs them (bit 3
    first symbol of an ASM, bit 2 single symbol, bits 1:0 the symbol). State
    carries over between runs of one transmit session: encoder, puncture
    phase, randomizer position and the Reed-Solomon block. A frame without
    `first` carries on the one before (no ASM)."""

    def __init__(self, rand_en=1, bypass=0, rs=0, punc=0):
        self.rand_en, self.bypass, self.rs, self.punc = int(rand_en), int(bypass), int(rs), punc
        self.enc = ConvEnc(invert=(punc == 0))
        self.phase = 0
        self.rs_buf = bytearray()
        self.rand_pos = 0
        self.sent = bytearray()          # every byte serialized so far, ASM included

    def stream_bytes(self, data, first):
        if first:
            self.rs_buf = bytearray()
            self.rand_pos = 0
        body = bytearray()
        for b in data:
            body.append(b)
            if self.rs:
                self.rs_buf.append(b)
                if len(self.rs_buf) == RS_K:
                    body += rs_parity(bytes(self.rs_buf))
                    self.rs_buf = bytearray()
        if self.rand_en:
            seq = randomizer(self.rand_pos + len(body))[self.rand_pos:]
            body = bytearray(x ^ y for x, y in zip(body, seq))
        self.rand_pos += len(body)
        chunk = (ASM if first and data else b"") + bytes(body)
        self.sent += chunk
        return chunk

    def send(self, data, first=True):
        out = []
        for i, u in enumerate(bits_msb(self.stream_bytes(data, first))):
            f = 8 if (first and i == 0) else 0
            if self.bypass:
                out.append(f | (u << 1))
                continue
            sym = self.enc.bit(u)
            if self.punc:
                c1, c2 = PUNCTURE[self.punc]
                k = self.phase % len(c1)
                self.phase += 1
                if c1[k] == "0":                 # C2 only, sent in sym[1]
                    out.append(f | 4 | ((sym & 1) << 1))
                    continue
                if c2[k] == "0":                 # C1 only
                    out.append(f | 4 | (sym & 2))
                    continue
            out.append(f | sym)
        return out


def tx_reference(data, rand_en=1, bypass=0, rs=0, punc=0, first=True):
    """Capture entries for one run from a transmitter just switched on."""
    return TxModel(rand_en, bypass, rs, punc).send(data, first)


def channel_bits(entries):
    """Channel bits in time order."""
    out = []
    for e in entries:
        out.append(e >> 1 & 1)
        if not e & 4:
            out.append(e & 1)
    return out


def loopback_symbols(entries):
    """Rate-1/2 capture entries -> decoder symbols {c0, c1}: c0 = G1 as sent,
    c1 = G2 with the CCSDS inversion undone."""
    assert not any(e & 4 for e in entries), "punctured stream: depuncture first"
    return [(e & 3) ^ 1 for e in entries]


if __name__ == "__main__":
    assert randomizer(12) == bytes.fromhex("FF480EC09A0D70BC8E2C93AD")
    print("RS vectors checked:", check_rs_vectors())
