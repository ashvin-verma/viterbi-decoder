# SPDX-License-Identifier: Apache-2.0
"""What is new on the second chip (tt_um_ashvin_viterbi2, src/project_v2.v):

  * soft input in Mode 0: a 2-bit doubt for each code bit on uio_in[3:0]
    (0 = sure ... 3 = erased),
  * the receive options, read from uio_in[7:4] while the receive path is held
    in reset: the CCSDS punctured rates (depunctured on chip) and the inverted
    second code bit,
  * the self-test (rate code 7),
  * uo_out[7:6], the growth of the best path metric per symbol,
  * the path-metric memory, which the transmitter borrows for its
    Reed-Solomon parity.

Expected decoded bits come from test/ip/model.py, the reference model of the
core (plain state numbering, metrics never normalised but held at 15 above the
minimum as the chip's 4-bit metrics are, its two tie rules written out): every
stream here, noisy or not, is compared with it bit for bit. The expected
metric growth is worked out in this file.
"""

import os
import random
import sys
from collections import deque

import cocotb
import numpy as np
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

import test as base            # test.py: the decoder's pins and helpers
import test_ccsds as tx        # the transmitter's driver and reference

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "ip"))
import model as ref            # noqa: E402  (test/ip/model.py)

GL_TEST = base.GL_TEST
K, M, S, D = base.K, base.M, base.S, base.D
ROWS = base.V2_ROWS if base.V2 else 33   # survivor rows: the model's traceback reads as many
TIE0 = True                    # PACK = 2 compares with acs_bfly TIE0 = 1: bank 0 wins ties
MAG = 3                        # a sure code bit that disagrees costs this much
PMW = 4                        # metric bits (project_v2.v), saturating
PM_MAX = (1 << PMW) - 1        # a metric is held at this, above the minimum one symbol before
INIT = 1 << (PMW - 1)          # metric of the states other than 0 before the first symbol
SYM_CLOCKS = base.SYM_CLOCKS
BIT_CLOCKS = base.BIT_CLOCKS

# Receive options, uio_in[7:4] while the receive path is held.
RATE_SELFTEST = 7
OPT_INV = 8                    # second code bit (C2) arrives inverted
RATE_NAME = {0: "1/2", 1: "2/3", 2: "3/4", 3: "5/6", 4: "7/8"}


def vtest(gl=False, **kw):
    """cocotb.test for the second chip only (see vtest in test.py)."""
    return base.vtest(gl=gl, v1=False, **kw)


# ===========================================================================
# Reference
# ===========================================================================
def puncture_mask(rate, n):
    """Per bit time: bit 1 = C1 is sent, bit 0 = C2 is sent (CCSDS 131.0-B
    table 3-1, the same table the transmitter tests use)."""
    if rate == 0:
        return np.full(n, 3, dtype=int)
    c1, c2 = tx.PUNCTURE[rate]
    pat = [(int(a) << 1) | int(b) for a, b in zip(c1, c2)]
    return np.array([pat[t % len(pat)] for t in range(n)], dtype=int)


def awgn(code, ebn0_db, rng, rate=0.5):
    """Code bits through BPSK and white noise, then the receiver's slicer: a
    hard bit and how far from sure it is, in four steps."""
    sigma = np.sqrt(1 / (2 * rate * 10 ** (ebn0_db / 10)))
    y = (1 - 2 * code) + sigma * rng.standard_normal(code.shape)
    hard = (y < 0).astype(int)
    doubt = (3 - np.minimum(np.rint(np.abs(y) / 0.33), 3)).astype(int)
    return hard, doubt


class Stream:
    """A received stream: what the pins carry in each bit time, and what the
    core sees after the depuncturer. rx, doubt: N x 2 arrays, column 0 = C1."""

    def __init__(self, rx, doubt=None, rate=0, inv=False, flush=D - 1, junk=None):
        rx = np.array(rx, dtype=int).reshape(-1, 2)
        doubt = np.zeros_like(rx) if doubt is None else np.array(doubt, dtype=int).reshape(-1, 2)
        # Erased symbols after the data push its last bits out, whatever state
        # the encoder stopped in: they cost no path anything.
        rx = np.vstack([rx, np.zeros((flush, 2), dtype=int)])
        doubt = np.vstack([doubt, np.full((flush, 2), MAG, dtype=int)])
        n = len(rx)
        mask = puncture_mask(rate, n)
        junk = junk or random.Random(n)
        self.rate, self.inv, self.n = rate, inv, n
        # the core's view: a code bit that was not sent is an erasure
        self.rx = rx
        self.doubt = doubt.copy()
        self.doubt[mask == 1, 0] = MAG
        self.doubt[mask == 2, 1] = MAG
        # the pins: {C1, C2} with their doubts, or the one bit that was sent on
        # the upper pin of each pair and anything at all on the lower one
        self.pins = []
        for t in range(n):
            c1, c2 = int(rx[t, 0]), int(rx[t, 1]) ^ int(inv)
            d1, d2 = int(doubt[t, 0]), int(doubt[t, 1])
            if mask[t] == 3:
                self.pins.append(((c1 << 1) | c2, (d1 << 2) | d2))
            elif mask[t] == 2:
                self.pins.append(((c1 << 1) | junk.randrange(2), (d1 << 2) | junk.randrange(4)))
            else:
                self.pins.append(((c2 << 1) | junk.randrange(2), (d2 << 2) | junk.randrange(4)))

    @property
    def opts(self):
        return self.rate | (OPT_INV if self.inv else 0)

    def bits(self):
        """The decoded bits, from the reference model of the core."""
        out, peak = ref.decode(self.rx, self.doubt, K, None, MAG, INIT, sat=PM_MAX, tie0=TIE0, rows=ROWS)
        assert peak <= PM_MAX, f"reference model: stored metric {peak} above {PM_MAX}"
        return [int(b) for b in out]

    def growth(self):
        """Growth of the best path metric in each symbol (uo_out[7:6])."""
        return metric_growth(self.rx, self.doubt)


def as_taken(pins, rate, inv=False):
    """The Stream a chip with these options makes of pins that were laid out
    for other ones: what the depuncturer hands the core at each bit time."""
    st = Stream(np.zeros((len(pins), 2), dtype=int), rate=rate, inv=inv, flush=0)
    mask = puncture_mask(rate, len(pins))
    for t, (sym, dbt) in enumerate(pins):
        hi, lo, dh, dl = sym >> 1, (sym & 1) ^ int(inv), dbt >> 2, dbt & 3
        if mask[t] == 3:
            st.rx[t], st.doubt[t] = (hi, lo), (dh, dl)
        elif mask[t] == 2:
            st.rx[t], st.doubt[t] = (hi, 0), (dh, MAG)
        else:
            st.rx[t], st.doubt[t] = (0, hi ^ int(inv)), (MAG, dh)
    st.pins = list(pins)
    return st


# All 128 branches of the trellis: from state s with input bit b the encoder
# register is (s << 1) | b, the next state its low M bits.
_REG = np.arange(2 * S)
_NEXT = _REG & (S - 1)
_FROM = _REG >> 1
_EXP = np.stack([np.array([bin(r & g).count("1") & 1 for r in _REG]) for g in (base.G0_OCT, base.G1_OCT)], 1)


def metric_growth(rx, doubt):
    """Viterbi forward pass with metrics that are never normalised: how much
    the smallest one grows in each symbol. Starts as the core does, state 0 at
    0 and the others at INIT, and holds every metric at PM_MAX above the
    minimum of the symbol before, as the core's 4-bit metrics are. No
    addresses, no survivors, and no tie rule comes into it."""
    pm = np.full(S, INIT, dtype=np.int64)
    pm[0] = 0
    prev, out = 0, []
    for r, d in zip(np.asarray(rx), np.asarray(doubt)):
        cost = ((_EXP != r) * (MAG - d)).sum(1)
        new = np.full(S, np.iinfo(np.int64).max, dtype=np.int64)
        np.minimum.at(new, _NEXT, pm[_FROM] + cost)
        pm = np.minimum(new, prev + PM_MAX)
        out.append(int(pm.min()) - prev)
        prev = int(pm.min())
    return out


def code_bits(bits):
    """N x 2 code bits {C1, C2} of an information sequence, from state 0."""
    return ref.encode(np.array(bits, dtype=int), K)


def _self_check():
    """The reference model's encoder against the one the first chip's tests
    use (test.py), and the growth of a clean and of a spoilt stream."""
    bits = [random.Random(7).randrange(2) for _ in range(100)]
    code = code_bits(bits)
    assert [int(a) << 1 | int(b) for a, b in code] == base.conv_encode(bits)[:100]
    assert sum(metric_growth(code, np.zeros_like(code))) == 0
    code[50, 0] ^= 1
    assert sum(metric_growth(code, np.zeros_like(code))) == MAG


_self_check()


def prbs15(n):
    """The self-test's source: b(n) = b(n-14) ^ b(n-15), register all ones."""
    reg, out = [1] * 15, []           # reg[0] = newest
    for _ in range(n):
        b = reg[13] ^ reg[14]
        out.append(b)
        reg = [b] + reg[:14]
    return out


# ===========================================================================
# Driver
# ===========================================================================
async def run_stream(dut, pins, gaps=None, junk=None, ui=0):
    """Mode 0: one (ui_in[2:1], uio_in[3:0]) pair per bit time, each offered
    until the chip takes it. Symbol valid stays high (every symbol goes in on
    the first edge the chip is ready) unless gaps, a random.Random, drops it
    for a few clocks now and then. junk, a random.Random, puts anything on
    uio_in[7:4]: the options are not read there once the chip is ready.

    Returns the decoded bits and the uo_out[7:6] reading for each symbol. The
    reading is taken SYM_CLOCKS + 1 edges after the one that took the symbol,
    and uo_out[7:6] must not change at any other edge."""
    bits, growth = [], []
    due = deque()
    n = len(pins)
    i = edge = wait = 0
    valid = False
    last_cost = None
    last_accept = 0

    def offer():
        nonlocal valid
        sym, dbt = pins[i]
        dut.uio_in.value = (dbt & 0xF) | ((junk.randrange(16) << 4) if junk else 0)
        dut.ui_in.value = ui | 1 | ((sym & 3) << 1)
        valid = True

    offer()
    while i < n or edge < last_accept + BIT_CLOCKS + 4:
        await RisingEdge(dut.clk)
        edge += 1
        assert edge < last_accept + 40 * SYM_CLOCKS, f"stuck after {i} of {n} symbols"
        uo = tx.uo_rx(dut)                       # raises on an X it should not see
        assert int(dut.uio_oe.value) == 0, "uio driven by the chip in Mode 0"
        if uo & 1:
            bits.append((uo >> 1) & 1)
        cost = uo >> 6
        if due and edge == due[0]:
            due.popleft()
            growth.append(cost)
        elif last_cost is not None:
            assert cost == last_cost, \
                f"uo_out[7:6] went {last_cost} -> {cost} at edge {edge}, not a symbol time after one was taken"
        last_cost = cost
        if valid and (uo >> 2) & 1:
            # valid was high before this edge and the chip ready: taken on it
            last_accept = edge
            due.append(edge + SYM_CLOCKS + 1)
            i += 1
            valid = False
            if i < n:
                wait = gaps.randrange(1, 4 * SYM_CLOCKS) if gaps and gaps.random() < 0.2 else 0
            if i == n or wait:
                dut.ui_in.value = ui
        if not valid and i < n:
            if wait:
                wait -= 1
            else:
                offer()
    dut.uio_in.value = 0
    return bits, growth


async def check_stream(dut, what, st, gaps=None, junk=None, reset=True):
    """Reset with the stream's options held as the chip asks, run it, and
    compare every decoded bit and every metric-growth reading with the
    reference. Returns the decoded bits."""
    tx._clock(dut)
    if reset:
        await base._reset(dut, st.opts)
    bits, growth = await run_stream(dut, st.pins, gaps, junk)
    want = st.bits()
    assert len(bits) == len(want), f"{what}: {len(bits)} decoded bits, {len(want)} expected"
    wrong = [k for k, (a, b) in enumerate(zip(bits, want)) if a != b]
    assert not wrong, f"{what}: {len(wrong)} of {len(want)} bits differ from the reference, first at {wrong[:8]}"
    want_g = st.growth()
    assert len(growth) == len(want_g), f"{what}: {len(growth)} uo_out[7:6] readings for {len(want_g)} symbols"
    wrong = [k for k, (a, b) in enumerate(zip(growth, want_g)) if a != b]
    assert not wrong, (f"{what}: uo_out[7:6] differs from the growth of the best metric at "
                       f"{len(wrong)} of {len(want_g)} symbols, first at {wrong[:8]}: "
                       f"{[growth[k] for k in wrong[:8]]} for {[want_g[k] for k in wrong[:8]]}")
    return bits


def _errors(bits, info):
    return sum(int(a) != int(b) for a, b in zip(bits, info))


# ===========================================================================
# Soft input
# ===========================================================================
@vtest(gl=True)
async def test_soft_noisy_stream(dut):
    """White noise at Eb/N0 = 3 dB with the slicer's doubts on uio_in[3:0]:
    every decoded bit and every uo_out[7:6] reading as the reference has them.
    The same with pauses between symbols."""
    rng = np.random.default_rng(31)
    n = 300 if GL_TEST else 600
    info = rng.integers(0, 2, n)
    hard, doubt = awgn(code_bits(info), 3.0, rng)
    st = Stream(hard, doubt)
    bits = await check_stream(dut, "soft, 3 dB", st)
    flips = int((hard != code_bits(info)).sum())
    dut._log.info(f"soft input, 3 dB: {flips} of {2 * n} code bits wrong on the channel, "
                  f"{_errors(bits, info)} of {n} decoded bits wrong, all as the reference")
    assert max(st.growth()) == 3 and sum(st.growth()) > 0, "stream too clean to say anything about uo_out[7:6]"
    if not GL_TEST:
        await check_stream(dut, "soft, 3 dB, with pauses", st, gaps=random.Random(5))


@vtest()
async def test_soft_beats_hard(dut):
    """The same noise (Eb/N0 = 2.5 dB) decoded three times: with the doubts,
    and as hard decisions with uio_in[3:0] at 0101 (doubt 1, as the datasheet
    asks) and at 0. All as the (saturating) reference; the doubts must cut the
    decoded errors to less than a quarter. Hard bits with doubt 1 must also
    decode exactly as with unbounded metrics: saturation never changes a bit
    when no doubt is 0."""
    rng = np.random.default_rng(2)
    n = 1200
    info = rng.integers(0, 2, n)
    hard, doubt = awgn(code_bits(info), 2.5, rng)
    e_soft = _errors(await check_stream(dut, "soft, 2.5 dB", Stream(hard, doubt)), info)
    one = Stream(hard, np.ones_like(hard))
    bits1 = await check_stream(dut, "hard, doubt 1, 2.5 dB", one)
    wide, _ = ref.decode(one.rx, one.doubt, K, None, MAG, INIT, tie0=TIE0, rows=ROWS)
    assert bits1 == [int(b) for b in wide], \
        f"hard bits with doubt 1: {_errors(bits1, wide)} bits differ from the decode with unbounded metrics"
    e_hard = _errors(bits1, info)
    zero = Stream(hard)
    bits0 = await check_stream(dut, "hard, doubt 0, 2.5 dB", zero)
    wide, _ = ref.decode(zero.rx, zero.doubt, K, None, MAG, INIT, tie0=TIE0, rows=ROWS)
    dut._log.info(f"2.5 dB, {n} bits: {e_hard} wrong as hard decisions with doubt 1, {_errors(bits0, info)} "
                  f"with doubt 0 ({_errors(bits0, wide)} of them changed by saturation), {e_soft} with doubts")
    assert e_hard >= 25, f"only {e_hard} errors with hard decisions: the noise is too light to compare"
    assert 4 * e_soft < e_hard, f"doubts did not help: {e_soft} errors with them, {e_hard} without"


@vtest(gl=True)
async def test_erasures(dut):
    """A code bit with doubt 3 costs nothing whatever its value. A clean stream
    with 30% of its code bits erased and replaced by coin flips decodes without
    an error. Four symbols in a row erased (8 code bits, under the free
    distance of 10) are bridged; the same four inverted and called sure are
    not."""
    rng = np.random.default_rng(77)
    n = 200 if GL_TEST else 300
    info = rng.integers(0, 2, n)
    code = code_bits(info)

    erased = rng.random(code.shape) < 0.3
    rx = np.where(erased, rng.integers(0, 2, code.shape), code)
    st = Stream(rx, np.where(erased, MAG, 0))
    bits = await check_stream(dut, "30% erased", st)
    assert _errors(bits, info) == 0 and len(bits) == n, \
        f"{_errors(bits, info)} errors with {int(erased.sum())} of {code.size} code bits erased"
    assert sum(st.growth()) == 0, "erased bits must not cost the best path anything"

    burst = slice(60, 64)
    rx = code.copy()
    rx[burst] ^= 1
    doubt = np.zeros_like(code)
    doubt[burst] = MAG
    bits = await check_stream(dut, "four symbols erased", Stream(rx, doubt))
    assert _errors(bits, info) == 0, f"{_errors(bits, info)} errors across four erased symbols"
    bits = await check_stream(dut, "four symbols inverted", Stream(rx))
    e = _errors(bits, info)
    assert e > 0, "four inverted symbols decoded clean: the burst is no test of the erasures"
    dut._log.info(f"erasures: {int(erased.sum())} of {code.size} scattered, and a burst of 8, cost nothing; "
                  f"the same burst as sure bits: {e} decoded errors")


# ===========================================================================
# Receive options: punctured rates, inverted second bit
# ===========================================================================
# Eb/N0 at which each rate still decodes most of its bits: enough noise that
# erasures, doubts and channel errors all meet in one stream.
_RATE_EBN0 = {1: 3.0, 2: 3.5, 3: 4.5, 4: 5.5}
_RATE_OF = {1: 2 / 3, 2: 3 / 4, 3: 5 / 6, 4: 7 / 8}


async def _punctured(dut, rate, n, seed, inv=False, gaps=None, junk=None):
    rng = np.random.default_rng(seed)
    info = rng.integers(0, 2, n)
    hard, doubt = awgn(code_bits(info), _RATE_EBN0[rate], rng, _RATE_OF[rate])
    st = Stream(hard, doubt, rate=rate, inv=inv)
    bits = await check_stream(dut, f"rate {RATE_NAME[rate]}", st, gaps=gaps, junk=junk)
    mask = puncture_mask(rate, n)
    sent = int((mask & 1).sum() + (mask >> 1).sum())
    dut._log.info(f"rate {RATE_NAME[rate]}{', C2 inverted' if inv else ''}: {n} bits in {sent} channel "
                  f"symbols at {_RATE_EBN0[rate]} dB, {_errors(bits, info)} decoded errors, all as the reference")
    return bits, info


@vtest()
async def test_punctured_rates(dut):
    """Rate codes 1 to 4 on uio_in[6:4]: 2/3, 3/4, 5/6 and 7/8 as the pins get
    them (two channel symbols in a bit time, or the one that was sent on
    ui_in[2] with its doubt on uio_in[3:2] and anything on the other pins),
    with noise, with and without pauses. Bits and metric growth as the
    reference."""
    for rate in (1, 2, 3, 4):
        await _punctured(dut, rate, 420, 40 + rate)
        await _punctured(dut, rate, 210, 50 + rate, gaps=random.Random(rate))


@vtest(gl=True)
async def test_punctured_rate_7_8(dut):
    """The longest pattern (seven bit times, eight channel symbols), short
    enough for the gate-level run."""
    bits, info = await _punctured(dut, 4, 280 if GL_TEST else 420, 61)
    assert _errors(bits, info) < len(info) // 10, "rate 7/8 hardly decodes: wrong pattern?"


@vtest(gl=True)
async def test_second_bit_inverted(dut):
    """uio_in[7] while held: the second code bit arrives inverted, as CCSDS
    sends it at rate 1/2. The same pins decode clean with the option, and not
    without it."""
    rng = np.random.default_rng(88)
    n = 160 if GL_TEST else 300
    info = rng.integers(0, 2, n)
    code = code_bits(info)
    st = Stream(code, inv=True)
    bits = await check_stream(dut, "C2 inverted", st)
    assert bits == [int(b) for b in info], f"{_errors(bits, info)} errors with the inversion option"
    assert sum(st.growth()) == 0

    # the same pins with the option off: to the chip, a stream with every C2 wrong
    off = as_taken(st.pins, rate=0)
    bits = await check_stream(dut, "C2 inverted, option off", off)
    e = _errors(bits, info)
    assert e > n // 10, f"only {e} errors without the option: the pins do not show it at work"
    if not GL_TEST:
        # and with a punctured rate, where the transmitter does not invert but a link may
        await _punctured(dut, 2, 240, 91, inv=True)
    dut._log.info(f"C2 inverted: clean with uio_in[7], {e} of {n} bits wrong without")


@vtest(gl=True)
async def test_mode1_with_options(dut):
    """Mode 1 (bytes of four symbol pairs) goes through the same depuncturer,
    and its hard bits reach the core with a doubt of 1: rate 3/4 with C2
    inverted, and a wrong code bit now and then. The bytes read back are the
    reference's bits, all right, and uo_out[7:6] follows the reference too:
    2 for each wrong bit that was sent, and nothing at any other edge."""
    tx._clock(dut)
    rng = np.random.default_rng(93)
    nbytes = 60
    info = rng.integers(0, 2, 4 * nbytes)
    code = code_bits(info)
    hit = np.arange(9, len(info) - D, 23)
    col = rng.integers(0, 2, len(hit))
    code[hit, col] ^= 1
    st = Stream(code, np.ones_like(code), rate=2, inv=True, flush=0)
    mask = puncture_mask(2, st.n)
    n_sent = sum(int(mask[t] >> (1 - c) & 1) for t, c in zip(hit, col))   # wrong bits that went out
    await base._reset(dut, st.opts)
    base._m1_set_mode1(dut)
    await ClockCycles(dut.clk, 2)
    data = base._pack_symbols_to_bytes([sym for sym, _ in st.pins])
    want = st.bits()

    # uo_out[7:6] after each symbol: the core took one at the edge after which
    # ready (uo_out[2], on in Mode 1 too) went low; read it a symbol time later.
    growth, odd, stop = [], [], []

    async def watch():
        due, edge, last_rdy, last_cost = deque(), 0, 0, None
        while not stop:
            await RisingEdge(dut.clk)
            edge += 1
            uo = base._uo_int(dut)
            rdy, cost = uo >> 2 & 1, uo >> 6
            if last_rdy and not rdy:
                due.append(edge + SYM_CLOCKS)
            if due and edge == due[0]:
                due.popleft()
                growth.append(cost)
            elif last_cost is not None and cost != last_cost:
                odd.append(edge)
            last_rdy, last_cost = rdy, cost

    watcher = cocotb.start_soon(watch())
    out, sent = [], 0
    for _ in range(nbytes * 5 * SYM_CLOCKS):
        if sent == nbytes and len(out) == len(want) // 8:
            break
        if base._m1_get_byte_out_valid(dut):
            base._m1_set_read_en(dut, 1)
            await RisingEdge(dut.clk)
            assert int(dut.uio_oe.value) == 0xFF, "uio_oe not 0xFF while read_en"
            out.append(int(dut.uio_out.value))
            base._m1_set_read_ack(dut, 1)
            await RisingEdge(dut.clk)
            base._m1_set_read_ack(dut, 0)
            base._m1_set_read_en(dut, 0)
            await RisingEdge(dut.clk)
        elif sent < nbytes and base._m1_get_byte_in_ready(dut):
            assert int(dut.uio_oe.value) == 0, "uio driven by the chip while the host writes a byte"
            dut.uio_in.value = data[sent]
            base._m1_set_byte_valid(dut, 1)
            await RisingEdge(dut.clk)
            base._m1_set_byte_valid(dut, 0)
            sent += 1
            await RisingEdge(dut.clk)
        else:
            await RisingEdge(dut.clk)
    # the last symbols bring no whole byte: wait for their readings
    for _ in range(8 * SYM_CLOCKS):
        if len(growth) >= st.n:
            break
        await RisingEdge(dut.clk)
    await ClockCycles(dut.clk, 2 * SYM_CLOCKS)
    stop.append(1)
    await watcher
    assert not base._m1_get_byte_out_valid(dut), "a byte more than the symbols sent can make"
    dut.uio_in.value = 0
    got = base._unpack_output_bytes_to_bits(out)
    assert sent == nbytes and len(got) == len(want) // 8 * 8, \
        f"{sent} of {nbytes} bytes in, {len(got)} bits out, {len(want) // 8 * 8} expected"
    assert got == want[:len(got)], f"{_errors(got, want)} bits differ from the reference"
    assert got == [int(b) for b in info[:len(got)]], f"{_errors(got, info)} decoded errors"
    assert not odd, f"uo_out[7:6] changed at edges {odd[:5]}, not a symbol time after a symbol was taken"
    want_g = st.growth()
    assert growth == want_g, (f"uo_out[7:6]: {len(growth)} readings for {len(want_g)} symbols, "
                              f"{sum(growth)} in all for {sum(want_g)}")
    assert sum(growth) == 2 * n_sent and set(growth) <= {0, 2}, \
        f"uo_out[7:6] adds up to {sum(growth)} for {n_sent} wrong hard bits (2 each)"
    dut._log.info(f"Mode 1 at rate 3/4 with C2 inverted: {len(out)} bytes out, all right; "
                  f"{n_sent} wrong bits sent, uo_out[7:6] 2 for each")
    await base._reset(dut)


# ---------------------------------------------------------------------------
# How the options are taken
# ---------------------------------------------------------------------------
# Every rising clock edge that finds the receive path held (rst_n low or
# ui_in[6] high, and the two edges after) copies uio_in[7:4]. Ready rises
# after the second of those two edges, so the last copy is the one of the edge
# that makes the chip ready. Which options the chip took shows in how it
# decodes: one punctured stream fits one rate.

async def _release_and_watch(dut, uio_by_edge, ui_after=0):
    """The receive path is held by rst_n (low) or by ui_in[6] (high). Release
    it, put uio_by_edge[k] on uio_in for the k-th rising edge after the
    release, and return what ready showed at each."""
    seen = []
    dut.uio_in.value = uio_by_edge[0]
    dut.ui_in.value = ui_after
    dut.rst_n.value = 1
    for k in range(len(uio_by_edge)):
        await RisingEdge(dut.clk)
        seen.append(tx.uo_rx(dut) >> 2 & 1)
        if k + 1 < len(uio_by_edge):
            dut.uio_in.value = uio_by_edge[k + 1]
    assert seen == [0, 0, 1], f"ready at the edges after the release: {seen}"


@vtest(gl=True)
async def test_options_taken_while_held(dut):
    """The options are those on uio_in[7:4] at the second rising edge after
    rst_n rises, the edge that brings ready: what was there before does not
    count, and nothing after it does. The same after transmit mode, where uio
    carried the transmitter's bytes until then."""
    tx._clock(dut)
    rng = np.random.default_rng(101)
    n = 150 if GL_TEST else 210
    info = rng.integers(0, 2, n)
    hard, doubt = awgn(code_bits(info), 4.0, rng, 3 / 4)
    right = Stream(hard, doubt, rate=2, inv=True)       # what the stream is: rate 3/4, C2 inverted
    other = 4                                           # rate 7/8, no inversion
    wrong = as_taken(right.pins, rate=other)            # what a chip with those options makes of it

    async def in_reset(uio):
        dut.rst_n.value = 0
        dut.ui_in.value = 0
        dut.uio_in.value = uio
        await ClockCycles(dut.clk, 20 if GL_TEST else 5)

    # 1. Other options all through reset and at the first edge, the right ones
    #    for the second edge only, and anything on uio_in[7:4] after it.
    await in_reset(other << 4)
    await _release_and_watch(dut, [other << 4, right.opts << 4, 0xF0])
    await check_stream(dut, "options at the last held edge", right, junk=random.Random(1), reset=False)

    # 2. The right options through reset and the first edge, the others at the
    #    second: the chip is at rate 7/8 without inversion, and makes of these
    #    pins exactly what the reference does at that rate.
    await in_reset(right.opts << 4)
    await _release_and_watch(dut, [right.opts << 4, other << 4, right.opts << 4])
    bits = await check_stream(dut, "options changed at the last held edge", wrong, reset=False)
    assert _errors(bits, info) > n // 10, "decoded as if the first options had stuck"

    if not GL_TEST:
        # 3. Out of transmit mode. Its last byte, still on uio at the first edge,
        #    says self-test; the right options are there for the second.
        await tx._run(dut, [bytes([0x12, 0x34, 0x7F])], rand_en=1, bypass=0, reset=False)
        await FallingEdge(dut.clk)
        await _release_and_watch(dut, [0x7F, right.opts << 4, 0x70])
        await check_stream(dut, "options after transmit mode", right, junk=random.Random(2), reset=False)

        # 4. The byte left on uio through both edges: the chip takes it for
        #    options (0x4.: rate 7/8), as it says it will.
        await tx._run(dut, [bytes([0x12, 0x34, other << 4])], rand_en=1, bypass=0, reset=False)
        await FallingEdge(dut.clk)
        await _release_and_watch(dut, [other << 4, other << 4, 0])
        await check_stream(dut, "transmitter's last byte left on uio", wrong, reset=False)
    dut._log.info("options: the ones on uio_in[7:4] at the edge that brings ready, and no others")
    await base._reset(dut)


# ===========================================================================
# Self-test (rate code 7)
# ===========================================================================
async def _selftest(dut, nsym, flips=None, doubts=None, ui=0, gaps=None):
    """Run the self-test for nsym symbols: ui_in[0] gives the pace, flips[k]
    goes on ui_in[2:1] for symbol k (code bits to invert), doubts[k] on
    uio_in[3:0]. Returns the decoded bits, the uo_out[7:6] readings, and for
    each decoded bit (mismatch pulse, fail, pass) as the pins showed them one
    clock after it."""
    flips = flips or {}
    doubts = doubts or {}
    tx._clock(dut)
    await base._reset(dut, RATE_SELFTEST, ui=ui)
    assert tx.uo_rx(dut) >> 3 & 7 == 0, "pass, mismatch or fail shown before the self-test ran"
    bits, growth, flags = [], [], []
    due = deque()
    i = edge = wait = 0
    last_accept = 0
    valid = False
    pending = False          # a decoded bit was seen at the edge before

    def offer():
        nonlocal valid
        dut.uio_in.value = doubts.get(i, 0)
        dut.ui_in.value = ui | 1 | (flips.get(i, 0) << 1)
        valid = True

    offer()
    while i < nsym or edge < last_accept + BIT_CLOCKS + 4:
        await RisingEdge(dut.clk)
        edge += 1
        assert edge < last_accept + 40 * SYM_CLOCKS, f"stuck after {i} of {nsym} symbols"
        uo = tx.uo_rx(dut)
        assert int(dut.uio_oe.value) == 0, "uio driven by the chip in the self-test"
        if pending:
            flags.append((uo >> 4 & 1, uo >> 3 & 1, uo >> 5 & 1))
        else:
            assert not uo >> 4 & 1, "mismatch pulse with no decoded bit before it"
        pending = bool(uo & 1)
        if pending:
            bits.append(uo >> 1 & 1)
        if due and edge == due[0]:
            due.popleft()
            growth.append(uo >> 6)
        if valid and uo >> 2 & 1:
            last_accept = edge
            due.append(edge + SYM_CLOCKS + 1)
            i += 1
            valid = False
            if i < nsym:
                wait = gaps.randrange(1, 3 * SYM_CLOCKS) if gaps and gaps.random() < 0.1 else 0
            if i == nsym or wait:
                dut.ui_in.value = ui
        if not valid and i < nsym:
            if wait:
                wait -= 1
            else:
                offer()
    dut.uio_in.value = 0
    return bits, growth, flags


def _selftest_reference(nsym, flips=None, doubts=None):
    """What the chip's own source, encoder, decoder and checker make of it:
    the source bits, the decoded bits, the metric growth, and (mismatch, fail,
    pass) after each decoded bit."""
    flips = flips or {}
    doubts = doubts or {}
    src = prbs15(nsym)
    rx = code_bits(src)
    doubt = np.zeros_like(rx)
    for k, f in flips.items():
        rx[k] ^= (f >> 1 & 1, f & 1)
    for k, d in doubts.items():
        doubt[k] = (d >> 2, d & 3)
    out, _ = ref.decode(rx, doubt, K, None, MAG, INIT, sat=PM_MAX, tie0=TIE0, rows=ROWS)
    bits = [int(b) for b in out]
    flags, fail = [], 0
    for k, b in enumerate(bits):
        bad = int(k >= 15 and b != bits[k - 14] ^ bits[k - 15])
        fail |= bad
        flags.append((bad, fail, int(k + 1 >= 1023 and not fail)))
    return src, bits, metric_growth(rx, doubt), flags


def _selftest_compare(what, got, want):
    bits, growth, flags = got
    _, w_bits, w_growth, w_flags = want
    assert bits == w_bits, \
        f"{what}: {_errors(bits, w_bits)} decoded bits differ from the reference ({len(bits)} of {len(w_bits)})"
    assert growth == w_growth, f"{what}: uo_out[7:6] differs from the reference"
    wrong = [k for k, (a, b) in enumerate(zip(flags, w_flags)) if a != b]
    assert len(flags) == len(w_flags) and not wrong, \
        (f"{what}: mismatch/fail/pass differ after bit {wrong[:5]}: "
         f"{[flags[k] for k in wrong[:5]]} for {[w_flags[k] for k in wrong[:5]]}")


@vtest()
async def test_selftest_clean_pass(dut):
    """Clock and reset alone: the decoded bits are the PRBS-15 sequence, no
    mismatch, pass (uo_out[5]) rises with the 1023rd decoded bit and stays,
    fail (uo_out[3]) stays low, uo_out[7:6] stays 0. ui_in[7] (Mode 1) means
    nothing in the self-test."""
    nsym = 1023 + D - 1 + 40
    got = await _selftest(dut, nsym, ui=0x80)
    want = _selftest_reference(nsym)
    _selftest_compare("clean", got, want)
    bits, growth, flags = got
    assert bits == want[0][:len(bits)], "decoded bits are not the PRBS-15 sequence"
    assert [f[2] for f in flags] == [0] * 1022 + [1] * (len(flags) - 1022), "pass did not rise with bit 1023"
    assert not any(f[0] or f[1] for f in flags), "mismatch or fail on a clean run"
    assert sum(growth) == 0
    dut._log.info(f"self-test, clean: {len(bits)} bits, pass after 1023, no mismatch")
    await base._reset(dut)


@vtest()
async def test_selftest_corrects_sparse_errors(dut):
    """One code bit inverted every 40 symbols through ui_in[2:1]: all
    corrected, pass as on a clean run, and uo_out[7:6] shows each of them (3 in
    all for every inverted bit that was called sure; nothing for one that
    comes with doubt 3 on uio_in[3:0]). With pauses in the pace."""
    nsym = 1023 + D - 1 + 30
    flips = {k: (2 if (k // 40) % 2 else 1) for k in range(7, nsym - D, 40)}
    doubts = {k: (0xC if f == 2 else 0x3) for k, f in list(flips.items())[::5]}
    got = await _selftest(dut, nsym, flips, doubts, gaps=random.Random(9))
    want = _selftest_reference(nsym, flips, doubts)
    _selftest_compare("sparse errors", got, want)
    bits, growth, flags = got
    assert bits == want[0][:len(bits)], "an inverted code bit came through as a decoded error"
    assert flags[-1] == (0, 0, 1) and not any(f[0] for f in flags), f"not passing: {flags[-1]}"
    assert sum(growth) == MAG * (len(flips) - len(doubts)), \
        f"uo_out[7:6] adds up to {sum(growth)} for {len(flips) - len(doubts)} inverted code bits called sure"
    dut._log.info(f"self-test, {len(flips)} inverted code bits ({len(doubts)} of them erased): all corrected, "
                  f"pass, metric growth {sum(growth)}")
    await base._reset(dut)


@vtest()
async def test_selftest_burst_fails(dut):
    """Fourteen symbols in a row with both code bits inverted: decoded errors,
    mismatch pulses (uo_out[4]), fail (uo_out[3]) from the first of them on,
    and no pass, however long the run goes on after it."""
    nsym = 100 + 14 + 1023 + D + 40
    flips = {k: 3 for k in range(100, 114)}
    got = await _selftest(dut, nsym, flips)
    want = _selftest_reference(nsym, flips)
    _selftest_compare("burst", got, want)
    bits, growth, flags = got
    n_bad = sum(f[0] for f in flags)
    first = next(k for k, f in enumerate(flags) if f[0])
    assert n_bad > 0 and 100 - D <= first <= 114 + D, f"{n_bad} mismatches, first after bit {first}"
    assert all(f[1] == 0 for f in flags[:first]) and all(f[1] == 1 for f in flags[first:]), "fail is not sticky"
    assert not any(f[2] for f in flags), "pass after a mismatch"
    dut._log.info(f"self-test, burst of 14 symbols: {_errors(bits, want[0])} decoded errors, "
                  f"{n_bad} mismatch pulses, fail from bit {first} on, no pass in {len(bits)} bits")
    await base._reset(dut)


@vtest(gl=True)
async def test_selftest_pass_then_burst(dut):
    """The two in one run, for the gate-level run too: pass after 1023 clean
    bits (three inverted code bits on the way are corrected), then a burst:
    pass falls, fail rises, and both stay."""
    start = 1023 + D - 1 + 40
    nsym = start + 14 + 3 * D
    flips = {200: 1, 500: 2, 800: 1}
    flips.update({k: 3 for k in range(start, start + 14)})
    got = await _selftest(dut, nsym, flips)
    want = _selftest_reference(nsym, flips)
    _selftest_compare("pass, then a burst", got, want)
    bits, growth, flags = got
    assert flags[1022] == (0, 0, 1) and flags[1021][2] == 0, "pass did not rise with bit 1023"
    assert flags[-1][1:] == (1, 0), f"after the burst: fail, pass = {flags[-1][1:]}"
    assert sum(growth[:start]) == 3 * MAG, "uo_out[7:6] did not show the three corrected bits"
    dut._log.info(f"self-test: pass after 1023 bits, {sum(f[0] for f in flags)} mismatches and fail after the burst")
    await base._reset(dut)


# ===========================================================================
# uo_out[7:6]
# ===========================================================================
@vtest(gl=True)
async def test_metric_growth_output(dut):
    """uo_out[7:6] is 0 after reset and all through a clean stream, 3 for each
    wrong code bit the decoder puts right, follows the reference through soft
    noise at 1 dB (every value from 0 to 3) and at 4 dB (less than half of it
    on average), reads 0 in transmit mode and is cleared by it. (That it
    changes only a symbol time after a symbol went in is checked in every
    stream of this file.)"""
    rng = np.random.default_rng(111)
    n = 120 if GL_TEST else 300
    info = rng.integers(0, 2, n)
    code = code_bits(info)

    clean = Stream(code)
    await check_stream(dut, "clean", clean)
    assert set(clean.growth()) == {0}

    rx = code.copy()
    hit = np.arange(10, n - 10, 17)                 # far enough apart to be corrected one by one
    rx[hit, rng.integers(0, 2, len(hit))] ^= 1
    spoilt = Stream(rx)
    bits = await check_stream(dut, "hard decisions, scattered errors", spoilt)
    g = spoilt.growth()
    assert _errors(bits, info) == 0 and sum(g) == MAG * len(hit) and set(g) == {0, MAG}, \
        f"reference: {_errors(bits, info)} decoded errors, growth {sum(g)} for {len(hit)} wrong code bits"

    hard, doubt = awgn(code, 1.0, rng)
    heavy = Stream(hard, doubt)
    await check_stream(dut, "soft, 1 dB", heavy)
    g = heavy.growth()
    assert {1, 2, 3} <= set(g), f"1 dB did not bring out every value of uo_out[7:6]: {sorted(set(g))}"
    mean = sum(g) / len(g)
    hard, doubt = awgn(code, 4.0, rng)
    light = Stream(hard, doubt)
    await check_stream(dut, "soft, 4 dB", light)
    mean4 = sum(light.growth()) / light.n
    assert 0 < mean4 < mean / 2, f"mean growth {mean4:.3f} at 4 dB, {mean:.3f} at 1 dB: no measure of the noise"

    # A stream that stops on a wrong code bit leaves 3 on the pins. Transmit
    # mode shows 0 there, and clears it: 0 again when the decoder is back.
    rx = code[:40].copy()
    rx[39, 0] ^= 1
    await base._reset(dut)
    assert tx.uo_rx(dut) >> 6 == 0, "uo_out[7:6] not 0 after reset"
    _, growth = await run_stream(dut, Stream(rx, flush=0).pins)
    assert growth[-1] == MAG and tx.uo_rx(dut) >> 6 == MAG, \
        f"uo_out[7:6] after a wrong code bit: {growth[-1]}, then {tx.uo_rx(dut) >> 6}"
    await FallingEdge(dut.clk)
    dut.ui_in.value = 1 << 6
    await RisingEdge(dut.clk)
    assert int(dut.uo_out.value) >> 6 == 0, "uo_out[7:6] not 0 in transmit mode"
    await _leave_tx(dut)
    assert tx.uo_rx(dut) >> 6 == 0, "uo_out[7:6] not cleared by transmit mode"
    dut._log.info(f"uo_out[7:6]: 0 on a clean stream, 3 for each of {len(hit)} corrected code bits, "
                  f"mean {mean:.3f} at 1 dB and {mean4:.3f} at 4 dB, as the reference at every symbol; cleared by transmit mode")


# ===========================================================================
# One memory for the decoder's metrics and the transmitter's parity
# ===========================================================================
async def _leave_tx(dut, opts=0, ui=0):
    """Transmitter off, with the receive options on uio_in until ready."""
    await FallingEdge(dut.clk)
    await _release_and_watch(dut, [(opts & 0xF) << 4] * 3, ui_after=ui)
    dut.uio_in.value = 0


@vtest(gl=True)
async def test_shared_memory_tx_rx_tx(dut):
    """No rst_n between any two of these. The decoder runs a noisy soft stream
    and is cut off in mid-sweep; the transmitter sends a Reed-Solomon frame
    (every symbol checked); the decoder runs another stream, bit for bit and
    growth for growth as from reset; the transmitter sends a second frame over
    whatever metrics that left in the memory."""
    tx._clock(dut)
    rng = np.random.default_rng(121)
    n = 100 if GL_TEST else 300
    frames = list(tx.RS_CODEWORDS)

    info = rng.integers(0, 2, n)
    hard, doubt = awgn(code_bits(info), 2.0, rng)
    await base._reset(dut)
    # a stream the decoder is in the middle of: no flush, and one more symbol
    # offered, which it takes a clock before ui_in[6] rises
    await run_stream(dut, Stream(hard, doubt, flush=0).pins)
    dut.ui_in.value = 1
    await tx._run(dut, frames[:1], rand_en=1, bypass=0, rs=True, reset=False)

    info = rng.integers(0, 2, n)
    hard, doubt = awgn(code_bits(info), 2.5, rng)
    st = Stream(hard, doubt)
    await _leave_tx(dut, st.opts)
    await check_stream(dut, "after the transmitter, no rst_n", st, reset=False)

    await tx._run(dut, frames[1:2], rand_en=1, bypass=0, rs=True, reset=False, ready_prob=0.7, seed=3)
    await _leave_tx(dut)
    dut._log.info("decoder, transmitter (RS), decoder, transmitter (RS) on one memory, no reset: all as the reference")


@vtest(gl=True)
async def test_tx_cut_short_then_rx(dut):
    """ui_in[6] dropped while the transmitter is folding a byte into the
    parity (its write pulses running), with the decoder's first symbol already
    waiting: the first sweep writes every metric word without reading it, so
    the decode is the reference's, wherever in the update the cut falls."""
    tx._clock(dut)
    rng = np.random.default_rng(131)
    frame = next(iter(tx.RS_CODEWORDS))
    n = 50
    cuts = (0, 1, 2, 3, 9, 17, 30, 32, 33, 40)
    for cut in cuts:
        cfg = await tx._start(dut, rand_en=1, bypass=0, rs=True)
        # bytes in, symbols out, until a few bytes are in the parity
        sent = 0
        for _ in range(600):
            await FallingEdge(dut.clk)
            dut.uio_in.value = frame[sent]
            dut.ui_in.value = cfg | 1 | (1 << 4) | ((sent == 0) << 1)
            await RisingEdge(dut.clk)
            if int(dut.uo_out.value) & 1:
                sent += 1
                if sent == 4:
                    break
        assert sent == 4, "transmitter took no bytes"
        # the fourth byte was taken at this edge: its parity update is the next 32 clocks
        await FallingEdge(dut.clk)
        dut.ui_in.value = cfg | (1 << 4)
        for _ in range(cut):
            await RisingEdge(dut.clk)
        info = rng.integers(0, 2, n)
        hard, doubt = awgn(code_bits(info), 3.0, rng)
        st = Stream(hard, doubt)
        # out of transmit mode with the first symbol already offered (options 0)
        await check_stream(dut, f"transmitter cut {cut} clocks into a parity update", st, reset=False)
    dut._log.info(f"transmitter cut off at {len(cuts)} points of a parity update: the decode after it is the reference's")


@vtest(gl=True)
async def test_tx_first_byte_at_once(dut):
    """The other way round: the decoder is cut off in mid-sweep and a byte is
    at the transmitter's input from the clock ui_in[6] rises, without the sync
    marker that would give the memory 32 symbol times first. Reed-Solomon
    frame, encoder bypassed: the bits are the randomized codeword. Then the
    decoder again, still without rst_n: the cut may have fallen into a write
    of the metrics or (34 clocks in) of a survivor row, and the reset it brings
    moves the word select under that write; no trace of it in the bits."""
    tx._clock(dut)
    rng = np.random.default_rng(141)
    frame = next(iter(tx.RS_CODEWORDS))
    want = [(sym, single, False) for sym, single, _ in tx.reference([frame], 1, 1, rs=True)[32:]]
    leads = (1, 2, 17, 34)
    for lead in leads:
        info = rng.integers(0, 2, 60)
        hard, doubt = awgn(code_bits(info), 2.0, rng)
        await base._reset(dut)
        await run_stream(dut, Stream(hard, doubt, flush=0).pins)
        # one more symbol, and `lead` clocks into its sweep
        dut.uio_in.value = 0
        dut.ui_in.value = 1
        for _ in range(lead):
            await RisingEdge(dut.clk)
        cfg = (1 << 6) | (1 << 2) | (1 << 5) | (1 << 3)      # transmit, randomizer, bypass, RS
        got, qi = [], 0
        dut.uio_in.value = frame[0]
        dut.ui_in.value = cfg | 1 | (1 << 4)
        for _ in range(60 * 255):
            await RisingEdge(dut.clk)
            uo = int(dut.uo_out.value)
            if uo >> 1 & 1:
                got.append((uo >> 2 & 3, bool(uo >> 5 & 1), bool(uo >> 4 & 1)))
            if uo & 1 and qi < 223:
                qi += 1
            await FallingEdge(dut.clk)
            if qi < 223:
                dut.uio_in.value = frame[qi]
                dut.ui_in.value = cfg | 1 | (1 << 4)
            else:
                dut.ui_in.value = cfg | (1 << 4)
            if len(got) == len(want):
                break
        diff = next((k for k, (a, b) in enumerate(zip(got, want)) if a != b), None)
        assert got == want, (f"decoder cut {lead} clocks into a sweep: {len(got)} of {len(want)} symbols, "
                             f"first difference at {diff}")
        await RisingEdge(dut.clk)
        hard, doubt = awgn(code_bits(info), 3.0, rng)
        await _leave_tx(dut)
        await check_stream(dut, f"after a cut {lead} clocks into a sweep, no rst_n", Stream(hard, doubt), reset=False)
    dut._log.info(f"a Reed-Solomon frame begun on the clock transmit mode starts, at {len(leads)} points of a "
                  f"sweep: as the reference")


@vtest(gl=True)
async def test_reset_at_every_clock(dut):
    """The core's reset is asynchronous. Let it fall at every clock of a
    symbol: as rst_n right after a rising edge, where a write pulse starts, and
    as ui_in[6] right after a falling edge, where one ends. The word selects
    move under the running pulse, so any word may be written; the decode that
    follows is the reference's all the same."""
    tx._clock(dut)
    rng = np.random.default_rng(151)
    n = 12
    await base._reset(dut)
    for cut in range(2 * SYM_CLOCKS):
        by_tx = cut % 2 == 1
        if GL_TEST and cut // 2 % 2 == by_tx:
            continue                             # half of them
        # noise, so that the memories hold something, then a symbol to cut
        await run_stream(dut, [(int(rng.integers(4)), 0) for _ in range(3)])
        dut.ui_in.value = 1 | int(rng.integers(4)) << 1
        await ClockCycles(dut.clk, 1 + cut // 2)
        if by_tx:
            await FallingEdge(dut.clk)
            dut.ui_in.value = 1 << 6
        else:
            dut.rst_n.value = 0
            dut.ui_in.value = 0
        await ClockCycles(dut.clk, 3)
        hard, doubt = awgn(code_bits(rng.integers(0, 2, n)), 2.0, rng)
        await _leave_tx(dut)                     # both resets off, ready two clocks later
        await check_stream(dut, f"{'ui_in[6]' if by_tx else 'rst_n'} {cut // 2} clocks into a symbol",
                           Stream(hard, doubt), reset=False)
    dut._log.info("reset at every clock of a symbol: the decode after it is the reference's")


# ===========================================================================
# The chip's own transmitter into its own decoder
# ===========================================================================
async def _loopback(dut, rate, frames, rs, inv_option):
    """Transmit at a rate code, then (no rst_n) decode what came out with the
    matching receive options, straight from pin to pin: uo_out[3:2] to
    ui_in[2:1]. At rate 1/2 the transmitter inverts C2; inv_option=False undoes
    that here instead of on the chip."""
    got = await tx._run(dut, frames, rand_en=1, bypass=0, rs=rs, punc=rate)
    junk = random.Random(rate)
    pins = []
    for sym, single, _first in got:
        if rate == 0 and not inv_option:
            sym ^= 1
        pins.append(((sym | junk.randrange(2)) if single else sym, 0))
    # erased symbols flush the last bits out: the stream does not end in state 0
    pins += [(0, 0xF)] * (D - 1)
    opts = rate | (OPT_INV if (rate == 0 and inv_option) else 0)
    await _leave_tx(dut, opts)
    bits, growth = await run_stream(dut, pins)
    want = tx._stream_bits(frames, 1, rs)
    assert len(bits) == len(want), f"rate {RATE_NAME[rate]}: {len(bits)} decoded bits for {len(want)} sent"
    wrong = [k for k in range(len(want)) if bits[k] != want[k]]
    assert not wrong, f"rate {RATE_NAME[rate]}: {len(wrong)} of {len(want)} bits wrong, first at {wrong[:8]}"
    assert sum(growth) == 0, f"rate {RATE_NAME[rate]}: the decoder saw errors in the transmitter's symbols"
    dut._log.info(f"loopback at rate {RATE_NAME[rate]}{' (C2 inverted, undone on chip)' if opts & OPT_INV else ''}: "
                  f"{len(got)} symbols out, {len(bits)} bits back, all right")


@vtest()
async def test_loopback_every_rate(dut):
    """Each rate code from the transmitter through the pins into the decoder
    with the same code, plain frames. Rate 1/2 with the on-chip inversion
    option and without."""
    frames = tx._frames(171, 2, lo=12, hi=24)
    await _loopback(dut, 0, frames, rs=False, inv_option=True)
    await _loopback(dut, 0, frames, rs=False, inv_option=False)
    for rate in (1, 2, 3, 4):
        await _loopback(dut, rate, frames, rs=False, inv_option=False)


@vtest(gl=True)
async def test_loopback_rs_rate_3_4(dut):
    """The whole chain once: sync marker, Reed-Solomon, randomizer, encoder,
    puncturing to 3/4, and back through depuncturer and decoder, the parity
    and then the metrics in the one memory."""
    await _loopback(dut, 2, list(tx.RS_CODEWORDS)[2:3], rs=True, inv_option=False)


# ===========================================================================
@vtest()
async def test_core_checks_at_the_end(dut):
    """RTL only: tb.v's checks of what the latch memories rely on (see
    test_core_overlap_checks in test.py) counted no violation in the tests of
    test_ccsds and of this file either."""
    tx._clock(dut)
    await ClockCycles(dut.clk, 2)
    n = int(dut.core_check_errors.value)
    assert n == 0, f"{n} core check violations (see CORE CHECK FAILED lines in the log)"
    dut._log.info("Core checks PASSED (0 violations)")
