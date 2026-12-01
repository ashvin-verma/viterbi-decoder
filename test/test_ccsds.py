# SPDX-License-Identifier: Apache-2.0
"""CCSDS transmit mode (ui_in[6] = 1): ASM + randomizer + K=7 (171,133) encoder
with inverted G2, checked against a Python reference of CCSDS 131.0-B."""

import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, Timer

GL_TEST = os.environ.get("GATES") == "yes"
# Gate-level sim uses unit gate delays, so give combinational outputs time to settle.
HALF = 50 if GL_TEST else 5

ASM = bytes.fromhex("1ACFFC1D")
# First bytes of the CCSDS pseudo-randomizer sequence (131.0-B, all-ones seed)
RAND_HEAD = bytes.fromhex("FF480EC09A0D70BC8E2C93AD")


# --------------------------- reference model ---------------------------
def randomizer(n):
    s, out = 0xFF, []
    for _ in range(n):
        out.append(s)
        for _ in range(8):
            s = ((s << 1) & 0xFF) | (((s >> 0) ^ (s >> 2) ^ (s >> 4) ^ (s >> 7)) & 1)
    return bytes(out)


def bits_msb(data):
    return [(b >> (7 - i)) & 1 for b in data for i in range(8)]


class ConvEnc:
    """K=7, G1 = 1+D+D^2+D^3+D^6 (171), G2 = 1+D^2+D^3+D^5+D^6 (133), G2 inverted."""
    def __init__(self):
        self.d = [0] * 6          # d[0] = u(n-1) ... d[5] = u(n-6)

    def bit(self, u):
        d = self.d
        g1 = u ^ d[0] ^ d[1] ^ d[2] ^ d[5]
        g2 = 1 ^ u ^ d[1] ^ d[2] ^ d[4] ^ d[5]
        self.d = [u] + d[:5]
        return (g1 << 1) | g2


def reference(frames, rand_en, bypass):
    """frames: list of byte strings. Returns list of (sym, first) per output symbol."""
    enc, out = ConvEnc(), []
    for fr in frames:
        payload = bytes(a ^ b for a, b in zip(fr, randomizer(len(fr)))) if rand_en else fr
        for i, u in enumerate(bits_msb(ASM + payload)):
            out.append(((u << 1) if bypass else enc.bit(u), i == 0))
    return out


def _libfec_style(bits):
    """Phil Karn's libfec convention: sr = (sr << 1) | bit (bit 0 = newest),
    V27POLYA = 0x4f (171), V27POLYB = 0x6d (133); CCSDS sends A, then B inverted.
    Note commpy reads octal generators bit-reversed, so it is not a reference here."""
    sr, out = 0, []
    for u in bits:
        sr = ((sr << 1) | u) & 0x7F
        out.append((bin(sr & 0x4F).count("1") & 1) << 1 | (1 ^ bin(sr & 0x6D).count("1") & 1))
    return out


def test_reference_self_check():
    assert randomizer(len(RAND_HEAD)) == RAND_HEAD
    rng = random.Random(3)
    bits = [rng.randrange(2) for _ in range(200)]
    enc = ConvEnc()
    assert [enc.bit(u) for u in bits] == _libfec_style(bits)


# ------------------------------- driver --------------------------------
async def _start(dut, rand_en, bypass):
    test_reference_self_check()
    cocotb.start_soon(Clock(dut.clk, 2 * HALF, unit="ns").start())
    dut.ena.value = 1
    dut.uio_in.value = 0
    dut.ui_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 20 if GL_TEST else 5)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)
    cfg = (1 << 6) | (rand_en << 2) | (bypass << 5)
    dut.ui_in.value = cfg
    await ClockCycles(dut.clk, 2)
    assert dut.uio_oe.value == 0, "uio must be inputs in TX mode"
    return cfg


async def _run(dut, frames, rand_en, bypass, ready_prob=1.0, seed=1):
    rng = random.Random(seed)
    cfg = await _start(dut, rand_en, bypass)
    want = reference(frames, rand_en, bypass)
    queue = [(b, i == 0) for fr in frames for i, b in enumerate(fr)]
    got, qi, idle = [], 0, 0
    # Drive on the falling edge; check handshakes with the values held just
    # before the rising edge (in_ready is combinational on in_first).
    while len(got) < len(want):
        await FallingEdge(dut.clk)
        # drive this cycle
        v = cfg
        if qi < len(queue):
            b, first = queue[qi]
            dut.uio_in.value = b
            v |= 1 | (first << 1)
        if rng.random() < ready_prob:
            v |= 1 << 4
        dut.ui_in.value = v
        await Timer(HALF - 1, unit="ns")   # settle, still before the rising edge
        uo = int(dut.uo_out.value)
        if (v & 1) and (uo & 1):
            qi += 1
        if (v >> 4 & 1) and (uo >> 1 & 1):
            got.append((uo >> 2 & 3, bool(uo >> 4 & 1)))
            idle = 0
        else:
            idle += 1
            assert idle < 200, f"stalled after {len(got)}/{len(want)} symbols"
    for k, (g, w) in enumerate(zip(got, want)):
        assert g == w, f"symbol {k}: got {g} want {w}"
    dut._log.info("CCSDS TX: %d frames, %d symbols match (rand=%d bypass=%d ready=%.2f)",
                  len(frames), len(got), rand_en, bypass, ready_prob)
    return got


def _frames(seed, n, lo=4, hi=40):
    rng = random.Random(seed)
    return [bytes(rng.randrange(256) for _ in range(rng.randrange(lo, hi))) for _ in range(n)]


@cocotb.test()
async def test_ccsds_tx_asm_randomizer_bypass(dut):
    """Encoder bypassed: output bits are ASM followed by randomized data."""
    await _run(dut, _frames(11, 3), rand_en=1, bypass=1)


@cocotb.test()
async def test_ccsds_tx_encoded_stream(dut):
    """Full chain, multiple frames, continuous encoder state across frames."""
    await _run(dut, _frames(12, 4), rand_en=1, bypass=0)


@cocotb.test()
async def test_ccsds_tx_no_randomizer(dut):
    await _run(dut, _frames(13, 2), rand_en=0, bypass=0)


@cocotb.test()
async def test_ccsds_tx_backpressure(dut):
    """Random out_ready stalls must not drop or repeat symbols."""
    await _run(dut, _frames(14, 3), rand_en=1, bypass=0, ready_prob=0.4, seed=7)


@cocotb.test()
async def test_ccsds_tx_randomizer_full_period(dut):
    """A 300-byte all-zero frame exposes the randomizer sequence past its 255-bit period."""
    await _run(dut, [bytes(300)], rand_en=1, bypass=1)


@cocotb.test()
async def test_ccsds_tx_dump_for_ots_decoder(dut):
    """Eight 223-byte frames through the full chain. With CCSDS_DUMP=<dir>, the
    chip's symbols and the payloads are written out so an off-the-shelf CCSDS
    decoder (gr-satellites) can check them independently."""
    frames = _frames(21, 8, lo=223, hi=224)
    got = await _run(dut, frames, rand_en=1, bypass=0)
    out = os.environ.get("CCSDS_DUMP")
    if out:
        os.makedirs(out, exist_ok=True)
        with open(os.path.join(out, "symbols.bin"), "wb") as fh:
            # one byte per channel bit, G1 then (inverted) G2, as sent on air
            fh.write(bytes(b for sym, _ in got for b in (sym >> 1, sym & 1)))
        with open(os.path.join(out, "frames.bin"), "wb") as fh:
            fh.write(b"".join(frames))
