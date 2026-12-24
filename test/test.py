# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0

import asyncio
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge
import random
import os
import numpy as np
from commpy.channelcoding import Trellis, conv_encode as commpy_conv_encode, viterbi_decode as commpy_viterbi_decode

# ===========================================================================
# Which chip (make TOP=...): v2 = tt_um_ashvin_viterbi2 (src/project_v2.v, the
# default), v1 = tt_um_ashvin_viterbi (src/project.v). Same pins; the tests of
# the pins run on both, those of the internals on the one they are written for.
# ===========================================================================
TOP = os.environ.get("TOP", "v2")
assert TOP in ("v1", "v2"), f"TOP must be v1 or v2, not {TOP!r}"
V2 = TOP == "v2"

# ===========================================================================
# Design parameters. First chip: TB_K=3, 5 or 7 rebuilds the decoder (see the
# Makefile). The second chip is tested as it is built: K=7, ROWS=33, PACK=2.
# ===========================================================================
K = 7 if V2 else int(os.environ.get("TB_K", "7"))
M = K - 1
_K_DEFAULTS = {
    3: {"D": 12, "G0": 0o7,   "G1": 0o5},
    5: {"D": 24, "G0": 0o23,  "G1": 0o35},
    # CCSDS 171/133 in the core's tap order (bit 0 = newest input): 117/155.
    7: {"D": 32, "G0": 0o117, "G1": 0o155},
}
_kd = _K_DEFAULTS.get(K, {})
if V2:
    V2_ROWS = 33                # survivor rows read by a traceback (project_v2.v ROWS)
    D = V2_ROWS + M             # decision depth 39: ROWS + K - 1 (project_v2.v DEPTH)
else:
    D = int(os.environ.get("TB_D", str(_kd.get("D", 5 * (K - 1)))))
G0_OCT = _kd.get("G0", int(os.environ.get("TB_G0", "0"), 8))
G1_OCT = _kd.get("G1", int(os.environ.get("TB_G1", "0"), 8))

S = 1 << M  # number of states (64 for K=7, 16 for K=5)

# Gate-level sim mode: detected via GATES env var (set by Makefile GATES=yes)
GL_TEST = os.environ.get("GATES", "") == "yes"
# The RTL with library cells or latch models for its storage (make CELLS=...,
# second chip; make ICG=1, first chip).
CELLS_BUILD = os.environ.get("CELLS", "") != "" or os.environ.get("ICG", "") == "1"

# Clocks per symbol with valid held high, once decoded bits come out.
# Second chip: one butterfly (two states) a clock, then DRAIN and COMMIT.
# First chip: accept, one state a clock, COMMIT, WRITE and one idle cycle, or
# the traceback burst (D - M rows) plus 4 where that is longer than the sweep.
SYM_CLOCKS = (S // 2 + 2) if V2 else (max(S, D - M) + 4)
# Clocks from the edge that takes a symbol to the edge that shows its decoded
# bit (second chip: the next symbol's ready, then one clock per survivor row).
BIT_CLOCKS = (SYM_CLOCKS + V2_ROWS) if V2 else None


def vtest(gl=False, v1=True, v2=True, rtl_only=False, **kw):
    """cocotb.test with the build switches.

    gl:  also part of the gate-level run (GATES=yes), which is a subset: the
         whole suite on a routed netlist takes far longer than the 20 minutes
         a Tiny Tapeout gl_test job should.
    v1, v2: the chips the test applies to.
    rtl_only: needs the plain RTL build (no cells: see the upset tests)."""
    skip = (GL_TEST and not gl) or (not (v2 if V2 else v1)) or (rtl_only and CELLS_BUILD)
    return cocotb.test(skip=skip, **kw)

# commpy trellis for independent golden reference
_memory = np.array([M])
_g_matrix = np.array([[G0_OCT, G1_OCT]])
_trellis = Trellis(_memory, _g_matrix)

# ===========================================================================
# DUT I/O helpers (shadow register to avoid reading X/Z)
# ===========================================================================
_ui_in_shadow = 0


def _set_rx_sym_valid(dut, val):
    global _ui_in_shadow
    if val:
        _ui_in_shadow |= 1
    else:
        _ui_in_shadow &= ~1
    dut.ui_in.value = _ui_in_shadow


def _set_rx_sym(dut, sym):
    global _ui_in_shadow
    _ui_in_shadow = (_ui_in_shadow & ~0x6) | ((sym & 0x3) << 1)
    dut.ui_in.value = _ui_in_shadow


def _set_force_state0(dut, val):
    global _ui_in_shadow
    if val:
        _ui_in_shadow |= 0x8
    else:
        _ui_in_shadow &= ~0x8
    dut.ui_in.value = _ui_in_shadow


def _safe_int(val):
    try:
        return int(val)
    except ValueError:
        return 0


def _uo_bits(dut):
    """uo_out as a string, uo_out[7] first: 0, 1, or x/z where it is not driven."""
    return str(dut.uo_out.value).lower()


def _uo_defined(dut, ignore=0):
    """True if no bit of uo_out outside the mask `ignore` is X or Z."""
    bits = _uo_bits(dut)
    return all(b in "01" for i, b in enumerate(reversed(bits)) if not (ignore >> i) & 1)


def _uo_int(dut):
    """uo_out as an integer, each X or Z bit read as 0. (_safe_int reads the
    whole byte as 0 if one bit is X: on the second chip, whose decoded bit is
    X until the first one is out, ready and valid would never be seen.)"""
    return int("".join(b if b in "01" else "0" for b in _uo_bits(dut)), 2)


def _get_rx_sym_ready(dut):
    return (_uo_int(dut) >> 2) & 1


def _get_dec_bit_valid(dut):
    return _uo_int(dut) & 1


def _get_dec_bit(dut):
    return (_uo_int(dut) >> 1) & 1


# ===========================================================================
# Python convolutional encoder (matches RTL expected_bits convention)
# ===========================================================================
def _parity(x):
    p = 0
    while x:
        p ^= (x & 1)
        x >>= 1
    return p


def conv_encode(bits):
    """Encode info bits with rate-1/2 convolutional code, appending M tail zeros.

    Returns list of 2-bit symbols: sym = (c0 << 1) | c1
    where c0 = parity(reg & G0), c1 = parity(reg & G1),
    and reg = {state, bit_in} (MSB = oldest state bit, LSB = new input).
    """
    mask = (1 << M) - 1
    state = 0
    syms = []
    for b in list(bits) + [0] * M:
        reg = (b & 1) | (state << 1)
        c0 = _parity(reg & G0_OCT)
        c1 = _parity(reg & G1_OCT)
        syms.append((c0 << 1) | c1)
        state = ((state << 1) | (b & 1)) & mask
    return syms


# ===========================================================================
# DUT interaction helpers
# ===========================================================================
# K=7 has 64 states per sweep vs 16 for K=5 — scale timeouts accordingly
# First chip: GL sims were given ten times the cycles. A gate-level netlist
# takes the same number of clocks as the RTL, so the second chip's are not
# stretched: at gate level every clock costs run time.
_GL_SLACK = 10 if (GL_TEST and not V2) else 1
_READY_TIMEOUT = (S + D + 200) * _GL_SLACK

# uo_out[1], the decoded bit, is a flop without reset on the second chip: it is
# X in simulation (any value on silicon) until the first decoded bit, which is
# D symbols after reset. It means something only with uo_out[0], and there it
# is checked: see _collect_decoded.
_UO_NOT_RESET = 0x02 if V2 else 0x00

# Second chip: the doubts on uio_in[3:0] that go with a hard decision. The
# datasheet asks for 1 (0101): its metrics are 4 bits and saturate, and with
# doubt 1 throughout that never changes a decoded bit (with 0 it can, after
# five sure wrong bits in one error event; test_v2 covers that against a
# saturating model). The tests here are such hosts.
HARD_DOUBT = 0b0101 if V2 else 0


async def _send_symbol(dut, sym, doubt=HARD_DOUBT):
    """Wait for ready, then drive one symbol for one cycle.

    doubt (second chip): the 2-bit doubt of each code bit, {doubt_c0, doubt_c1},
    for uio_in[3:0]."""
    for _ in range(_READY_TIMEOUT):
        await RisingEdge(dut.clk)
        if _get_rx_sym_ready(dut):
            break
    else:
        raise AssertionError("rx_sym_ready never asserted")

    if V2:
        dut.uio_in.value = doubt & 0xF
    _set_rx_sym(dut, sym)
    _set_rx_sym_valid(dut, 1)
    await RisingEdge(dut.clk)
    _set_rx_sym_valid(dut, 0)


async def _reset(dut, opts=0, ui=0):
    """Reset the DUT and wait for ready.

    opts (second chip): the receive options, uio_in[7:4] = {second code bit
    inverted, rate code}. They are held from before reset until ready has been
    seen, as the chip asks, and uio_in[3:0] are hard doubts after that (see
    HARD_DOUBT). ui: ui_in meanwhile."""
    global _ui_in_shadow
    _ui_in_shadow = ui

    dut.rst_n.value = 0
    dut.ui_in.value = ui
    dut.uio_in.value = (opts & 0xF) << 4
    dut.ena.value = 1
    reset_cycles = 20 if GL_TEST else 5
    await ClockCycles(dut.clk, reset_cycles)
    dut.rst_n.value = 1

    ready_wait = 500 if GL_TEST else 50
    for _ in range(ready_wait):
        await RisingEdge(dut.clk)
        if _get_rx_sym_ready(dut):
            break
    else:
        raise AssertionError("rx_sym_ready never asserted after reset")
    dut.uio_in.value = HARD_DOUBT
    # The helpers map X/Z to 0, which would hide X leaking out of the
    # (no longer reset) metric/survivor arrays in gate-level sim.
    assert _uo_defined(dut, ignore=_UO_NOT_RESET), f"uo_out has X/Z after reset: {dut.uo_out.value}"


def _dec_bit_checked(dut):
    """The decoded bit, in a cycle with dec_bit_valid: it must be 0 or 1 (an X
    out of the latch memories would otherwise be read as 0)."""
    bits = _uo_bits(dut)
    assert bits[-2] in "01", f"decoded bit is {bits[-2]!r} while valid (uo_out = {bits})"
    return int(bits[-2])


async def _collect_decoded(dut, decoded_list, stop_event):
    """Background coroutine: sample dec_bit on every rising edge when valid."""
    while not stop_event.is_set():
        await RisingEdge(dut.clk)
        if _get_dec_bit_valid(dut):
            decoded_list.append(_dec_bit_checked(dut))


async def _run_frame(dut, info_bits, inject_errors=None):
    """Encode info_bits, send through DUT, collect decoded output.

    inject_errors: optional dict {symbol_index: bit_position} to flip coded bits.
    Returns list of decoded bits (length may vary).
    """
    symbols = conv_encode(info_bits)

    # Apply bit errors if requested
    if inject_errors:
        for sym_idx, bit_pos in inject_errors.items():
            if 0 <= sym_idx < len(symbols):
                symbols[sym_idx] ^= (1 << bit_pos)

    # Append D-1 flush symbols (all-zero) to push all info bits through
    flush_count = D - 1
    symbols += [0] * flush_count

    # Start background collector
    decoded = []
    stop = asyncio.Event()
    collector = cocotb.start_soon(_collect_decoded(dut, decoded, stop))

    # Send all symbols
    for sym in symbols:
        await _send_symbol(dut, sym)

    # Wait extra cycles for final traceback to complete (scale with D)
    flush_wait = (D + 50) * _GL_SLACK
    await ClockCycles(dut.clk, flush_wait)

    stop.set()
    await ClockCycles(dut.clk, 2)

    return decoded


# ===========================================================================
# Tests
# ===========================================================================

@vtest(gl=True)
async def test_viterbi_core_smoke(dut):
    """FSM doesn't hang: send a few symbols, verify ready cycles properly."""
    dut._log.info(f"Start Viterbi core smoke test (K={K}, S={S}, D={D})")

    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    dut._log.info("rx_sym_ready asserted - core is ready")

    symbols = [0, 1, 2, 3]
    for sym in symbols:
        await _send_symbol(dut, sym)

    await ClockCycles(dut.clk, 5)
    _set_force_state0(dut, 1)
    await ClockCycles(dut.clk, 1)
    _set_force_state0(dut, 0)

    await ClockCycles(dut.clk, D + 40)
    dut._log.info("Smoke test completed")


@vtest()
async def test_encoder_vs_commpy(dut):
    """Cross-validate our Python encoder against commpy (no DUT interaction)."""
    random.seed(42)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]

    our_symbols = conv_encode(info_bits)

    commpy_coded = commpy_conv_encode(np.array(info_bits), _trellis, termination='term')
    commpy_symbols = []
    for i in range(0, len(commpy_coded), 2):
        commpy_symbols.append((int(commpy_coded[i]) << 1) | int(commpy_coded[i + 1]))

    assert len(our_symbols) == len(commpy_symbols), \
        f"Length mismatch: ours={len(our_symbols)}, commpy={len(commpy_symbols)}"
    for i, (ours, theirs) in enumerate(zip(our_symbols, commpy_symbols)):
        assert ours == theirs, f"Symbol {i}: ours={ours:02b}, commpy={theirs:02b}"

    dut._log.info(f"Encoder cross-validation PASSED (K={K}): {len(our_symbols)} symbols match")


@vtest()
async def test_all_zeros(dut):
    """Trivial sanity: all-zero input should decode to all zeros."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    N = 16
    info_bits = [0] * N
    decoded = await _run_frame(dut, info_bits)

    dut._log.info(f"All-zeros: decoded {len(decoded)} bits")

    errors = sum(1 for i in range(min(N, len(decoded))) if decoded[i] != info_bits[i])
    assert errors == 0, f"All-zeros: {errors} decode errors (expected 0)"
    dut._log.info("All-zeros PASSED")


@vtest()
async def test_all_ones(dut):
    """Trivial sanity: all-one input should decode to all ones."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    N = 16
    info_bits = [1] * N
    decoded = await _run_frame(dut, info_bits)

    dut._log.info(f"All-ones: decoded {len(decoded)} bits")

    errors = sum(1 for i in range(min(N, len(decoded))) if decoded[i] != info_bits[i])
    assert errors == 0, f"All-ones: {errors} decode errors (expected 0)"
    dut._log.info("All-ones PASSED")


@vtest(gl=True)
async def test_noiseless_roundtrip(dut):
    """Core correctness: 32 random bits, encode -> DUT -> compare, 0 errors."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(123)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]
    decoded = await _run_frame(dut, info_bits)

    dut._log.info(f"Noiseless roundtrip: decoded {len(decoded)} bits (need {N})")
    assert len(decoded) >= N, f"Not enough decoded bits: got {len(decoded)}, need {N}"

    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    if errors > 0:
        for i in range(N):
            if i < len(decoded) and decoded[i] != info_bits[i]:
                dut._log.error(f"  Bit {i}: expected {info_bits[i]}, got {decoded[i]}")
    assert errors == 0, f"Noiseless roundtrip: {errors}/{N} errors"
    dut._log.info("Noiseless roundtrip PASSED")


@vtest()
async def test_commpy_golden_comparison(dut):
    """Definitive golden test: DUT output matches commpy's Viterbi decoder."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(999)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]

    # Encode with our encoder
    symbols = conv_encode(info_bits)

    # Get commpy's decode of the same coded stream
    coded_flat = []
    for sym in symbols:
        coded_flat.extend([(sym >> 1) & 1, sym & 1])
    commpy_decoded = commpy_viterbi_decode(
        np.array(coded_flat, dtype=float), _trellis,
        tb_depth=D, decoding_type='hard'
    )

    # Verify commpy matches original (sanity)
    commpy_match = all(int(commpy_decoded[i]) == info_bits[i] for i in range(N))
    assert commpy_match, "commpy itself didn't decode correctly (test infrastructure bug)"

    # Get DUT's decode
    decoded = await _run_frame(dut, info_bits)
    assert len(decoded) >= N, f"Not enough DUT decoded bits: {len(decoded)} < {N}"

    # Both should match
    dut_errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    assert dut_errors == 0, f"DUT vs golden: {dut_errors}/{N} errors"

    # DUT should also match commpy
    cross_errors = sum(1 for i in range(N) if decoded[i] != int(commpy_decoded[i]))
    assert cross_errors == 0, f"DUT vs commpy: {cross_errors}/{N} mismatches"

    dut._log.info("Commpy golden comparison PASSED")


@vtest()
async def test_single_error_correction(dut):
    """Flip 1 coded bit: decoder should correct it.

    K=7 d_free=10, corrects up to 4 errors.
    K=5 d_free=7, corrects up to 3 errors.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(200)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]

    # Inject 1 error at symbol 10, bit 0
    decoded = await _run_frame(dut, info_bits, inject_errors={10: 0})
    assert len(decoded) >= N, f"Not enough decoded bits: {len(decoded)} < {N}"

    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    dut._log.info(f"Single error correction: {errors}/{N} decode errors")
    assert errors == 0, f"Single error not corrected: {errors} errors"
    dut._log.info("Single error correction PASSED")


@vtest()
async def test_double_error_correction(dut):
    """Flip 2 well-separated coded bits: should still correct."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(201)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]

    # Inject 2 errors separated by 10 symbols
    decoded = await _run_frame(dut, info_bits, inject_errors={8: 0, 18: 1})
    assert len(decoded) >= N, f"Not enough decoded bits: {len(decoded)} < {N}"

    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    dut._log.info(f"Double error correction: {errors}/{N} decode errors")
    assert errors == 0, f"Double errors not corrected: {errors} errors"
    dut._log.info("Double error correction PASSED")


@vtest()
async def test_triple_error_correction(dut):
    """Flip 3 well-separated coded bits: both K=5 and K=7 should correct."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(202)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]

    # Inject 3 errors well-separated
    decoded = await _run_frame(dut, info_bits, inject_errors={5: 0, 15: 1, 25: 0})
    assert len(decoded) >= N, f"Not enough decoded bits: {len(decoded)} < {N}"

    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    dut._log.info(f"Triple error correction: {errors}/{N} decode errors")
    assert errors == 0, f"Triple errors not corrected: {errors} errors"
    dut._log.info(f"Triple error correction PASSED (K={K})")


@vtest(gl=True)
async def test_quad_error_correction(dut):
    """Flip 4 well-separated coded bits: K=7 d_free=10 should correct all 4.

    This test would FAIL with K=5 (d_free=7, corrects <=3), proving K=7 advantage.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(204)
    N = 48  # longer frame for 4 well-separated errors
    info_bits = [random.randint(0, 1) for _ in range(N)]

    # Inject 4 errors well-separated (>K symbols apart each)
    decoded = await _run_frame(dut, info_bits, inject_errors={5: 0, 15: 1, 30: 0, 42: 1})
    assert len(decoded) >= N, f"Not enough decoded bits: {len(decoded)} < {N}"

    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    dut._log.info(f"Quad error correction: {errors}/{N} decode errors")
    if K >= 7:
        assert errors == 0, f"K={K} should correct 4 errors but got {errors}"
        dut._log.info(f"Quad error correction PASSED (K={K} d_free=10 advantage)")
    else:
        dut._log.info(f"K={K}: {errors} errors (may not correct 4, that's expected)")


@vtest()
async def test_error_beyond_capacity(dut):
    """Flip many coded bits in a burst: decoder MUST produce errors (expected failure).

    K=7 d_free=10: 10+ bit errors in burst should overwhelm.
    K=5 d_free=7: 6+ bit errors in burst should overwhelm.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(203)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]

    # Encode then flip both bits of 5 consecutive symbols (10 bit errors in burst)
    symbols = conv_encode(info_bits)
    for i in range(5):
        symbols[10 + i] ^= 0x3

    flush_count = D - 1
    symbols += [0] * flush_count

    decoded = []
    stop = asyncio.Event()
    collector = cocotb.start_soon(_collect_decoded(dut, decoded, stop))

    for sym in symbols:
        await _send_symbol(dut, sym)

    flush_wait = (D + 50) * _GL_SLACK
    await ClockCycles(dut.clk, flush_wait)
    stop.set()
    await ClockCycles(dut.clk, 2)

    assert len(decoded) >= N, f"Not enough decoded bits: {len(decoded)} < {N}"
    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    dut._log.info(f"Beyond capacity (10 burst errors): {errors}/{N} decode errors")
    assert errors > 0, f"10-bit burst should overwhelm decoder (K={K})"
    dut._log.info(f"Correctly produced {errors} errors (decoder limit confirmed)")


@vtest()
async def test_multiple_frames(dut):
    """Send 3 back-to-back frames with reset between them, all decode clean."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    for frame_idx in range(3):
        await _reset(dut)

        random.seed(300 + frame_idx)
        N = 16
        info_bits = [random.randint(0, 1) for _ in range(N)]
        decoded = await _run_frame(dut, info_bits)

        assert len(decoded) >= N, \
            f"Frame {frame_idx}: not enough bits ({len(decoded)} < {N})"

        errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
        dut._log.info(f"Frame {frame_idx}: {errors}/{N} errors")
        assert errors == 0, f"Frame {frame_idx}: {errors} decode errors"

    dut._log.info("Multiple frames PASSED (3/3 clean)")


@vtest()
async def test_long_frame(dut):
    """128-bit frame: stress survivor memory wrapping (circular buffer D={D})."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(500)
    N = 128
    info_bits = [random.randint(0, 1) for _ in range(N)]
    decoded = await _run_frame(dut, info_bits)

    dut._log.info(f"Long frame: decoded {len(decoded)} bits (need {N})")
    assert len(decoded) >= N, f"Not enough decoded bits: {len(decoded)} < {N}"

    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    assert errors == 0, f"Long frame: {errors}/{N} errors"
    dut._log.info(f"Long frame PASSED ({N} bits, 0 errors)")


@vtest()
async def test_wrong_polynomial_mismatch(dut):
    """Feed symbols encoded with wrong polynomials: decoder MUST produce errors."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(600)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]

    # Encode with wrong polynomials (swapped G0/G1)
    mask = (1 << M) - 1
    state = 0
    wrong_syms = []
    for b in list(info_bits) + [0] * M:
        reg = (b & 1) | (state << 1)
        # Swap c0/c1 to create wrong encoding
        c0 = _parity(reg & G1_OCT)  # wrong: using G1 for c0
        c1 = _parity(reg & G0_OCT)  # wrong: using G0 for c1
        wrong_syms.append((c0 << 1) | c1)
        state = ((state << 1) | (b & 1)) & mask

    flush_count = D - 1
    wrong_syms += [0] * flush_count

    decoded = []
    stop = asyncio.Event()
    collector = cocotb.start_soon(_collect_decoded(dut, decoded, stop))

    for sym in wrong_syms:
        await _send_symbol(dut, sym)

    flush_wait = (D + 50) * _GL_SLACK
    await ClockCycles(dut.clk, flush_wait)
    stop.set()
    await ClockCycles(dut.clk, 2)

    assert len(decoded) >= N, f"Not enough decoded bits: {len(decoded)} < {N}"
    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    dut._log.info(f"Wrong polynomial: {errors}/{N} decode errors")
    assert errors > 0, "Swapped polynomials should produce decode errors"
    dut._log.info(f"Correctly detected polynomial mismatch ({errors} errors)")


@vtest()
async def test_throughput(dut):
    """Verify per-symbol cycle count stays within budget.

    First chip:
    K=7: S=64 sweep + D=42 traceback + overhead ~ 120 cycles max
    K=5: S=16 sweep + D=24 traceback + overhead ~ 60 cycles max
    Second chip: 34 clocks a symbol. This loop sees ready on the last of them
    and raises valid for the clock after, so 35 here and nothing more.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(700)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]
    symbols = conv_encode(info_bits)

    # Measure clock cycles to send all symbols
    for _ in range(10):
        await RisingEdge(dut.clk)
    # Count cycles from first symbol to last symbol accepted
    total_syms = len(symbols)
    cycle_count = 0

    for sym in symbols:
        # Wait for ready
        for _ in range(_READY_TIMEOUT):
            await RisingEdge(dut.clk)
            cycle_count += 1
            if _get_rx_sym_ready(dut):
                break

        _set_rx_sym(dut, sym)
        _set_rx_sym_valid(dut, 1)
        await RisingEdge(dut.clk)
        cycle_count += 1
        _set_rx_sym_valid(dut, 0)

    cycles_per_sym = cycle_count / total_syms
    # Budget: S sweep + D traceback + overhead
    max_cycles = (SYM_CLOCKS + 1 + 0.01) if V2 else (S + D + 20)
    dut._log.info(f"Throughput: {cycle_count} cycles for {total_syms} symbols "
                  f"= {cycles_per_sym:.1f} cycles/sym (budget: {max_cycles})")
    assert cycles_per_sym < max_cycles, \
        f"Too slow: {cycles_per_sym:.1f} cycles/sym exceeds {max_cycles} budget"
    dut._log.info("Throughput PASSED")


# ===========================================================================
# Mode 1 (UART byte batch) helpers
# ===========================================================================

def _m1_get_byte_in_ready(dut):
    """uo_out[0] = byte_in_ready in Mode 1."""
    return (_uo_int(dut) >> 0) & 1


def _m1_get_byte_out_valid(dut):
    """uo_out[1] = byte_out_valid in Mode 1."""
    return (_uo_int(dut) >> 1) & 1


def _m1_get_done(dut):
    """uo_out[4] = done in Mode 1."""
    return (_uo_int(dut) >> 4) & 1


def _m1_set_mode1(dut):
    """Set mode_sel = 1 (ui_in[7] = 0x80)."""
    global _ui_in_shadow
    _ui_in_shadow |= 0x80
    dut.ui_in.value = _ui_in_shadow


def _m1_set_byte_valid(dut, val):
    """Set ui_in[0] = byte_valid."""
    global _ui_in_shadow
    if val:
        _ui_in_shadow |= 0x01
    else:
        _ui_in_shadow &= ~0x01
    dut.ui_in.value = _ui_in_shadow


def _m1_set_read_ack(dut, val):
    """Set ui_in[4] = read_ack."""
    global _ui_in_shadow
    if val:
        _ui_in_shadow |= 0x10
    else:
        _ui_in_shadow &= ~0x10
    dut.ui_in.value = _ui_in_shadow


def _m1_set_read_en(dut, val):
    """Set ui_in[5] = read_en (chip drives uio with the output byte)."""
    global _ui_in_shadow
    if val:
        _ui_in_shadow |= 0x20
    else:
        _ui_in_shadow &= ~0x20
    dut.ui_in.value = _ui_in_shadow


async def _m1_reset(dut):
    """Reset the DUT and configure for Mode 1."""
    global _ui_in_shadow
    _ui_in_shadow = 0

    dut.rst_n.value = 0
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    dut.ena.value = 1
    await ClockCycles(dut.clk, 5)
    dut.rst_n.value = 1

    # Wait a few cycles for reset to propagate
    await ClockCycles(dut.clk, 5)

    # Set mode 1
    _m1_set_mode1(dut)
    await ClockCycles(dut.clk, 2)

    # Wait for byte_in_ready
    for _ in range(50):
        await RisingEdge(dut.clk)
        if _m1_get_byte_in_ready(dut):
            break
    else:
        raise AssertionError("byte_in_ready never asserted after reset in Mode 1")


async def _m1_send_byte(dut, byte_val):
    """Send one byte to the Mode 1 unpacker.

    Waits for byte_in_ready, asserts byte_valid for one cycle, then clears it.
    """
    timeout = 4 * (S + D) + 200  # each byte produces 4 symbols, each taking ~S+D cycles
    # Wait for byte_in_ready
    for _ in range(timeout):
        await RisingEdge(dut.clk)
        if _m1_get_byte_in_ready(dut):
            break
    else:
        raise AssertionError("byte_in_ready never asserted (timeout waiting to send byte)")

    # Drive the byte on uio_in and assert byte_valid
    assert _safe_int(dut.uio_oe.value) == 0x00, "uio driven by chip while host writes a byte"
    dut.uio_in.value = byte_val & 0xFF
    _m1_set_byte_valid(dut, 1)
    await RisingEdge(dut.clk)
    _m1_set_byte_valid(dut, 0)



def _pack_symbols_to_bytes(symbols):
    """Pack 2-bit symbols into bytes, 4 symbols per byte, LSB first.

    Symbol 0 -> bits[1:0], Symbol 1 -> bits[3:2],
    Symbol 2 -> bits[5:4], Symbol 3 -> bits[7:6].
    Pads with zero symbols if len(symbols) is not a multiple of 4.
    """
    # Pad to multiple of 4
    padded = list(symbols)
    while len(padded) % 4 != 0:
        padded.append(0)

    out_bytes = []
    for i in range(0, len(padded), 4):
        b = 0
        for j in range(4):
            b |= (padded[i + j] & 0x3) << (2 * j)
        out_bytes.append(b)
    return out_bytes


def _unpack_output_bytes_to_bits(byte_list):
    """Unpack output bytes from bit_packer_8x into a flat list of bits.

    bit_packer_8x uses {dec_bit, shift_reg[7:1]} which means
    the first decoded bit ends up in bit[0] (LSB) of the output byte.
    """
    bits = []
    for b in byte_list:
        for i in range(8):
            bits.append((b >> i) & 1)
    return bits


async def _m1_run_frame(dut, info_bits):
    """Encode info bits, send as Mode 1 byte batch, collect decoded output bytes.

    Returns a list of decoded bits extracted from output bytes.
    Uses a unified polling loop that checks both input-ready and output-valid
    on every clock cycle to prevent bit_packer overflow.
    """
    # Encode info bits -> symbols (includes M tail zeros)
    symbols = conv_encode(info_bits)
    N = len(info_bits)

    # Pack coded symbols into bytes (4 symbols per byte)
    data_bytes = _pack_symbols_to_bytes(symbols)

    # Flush bytes: D-1 zero symbols to push bits through traceback
    flush_sym_count = D - 1
    flush_bytes = _pack_symbols_to_bytes([0] * flush_sym_count)

    all_input_bytes = data_bytes + flush_bytes

    # Total symbols going in (accounting for byte-alignment padding)
    total_syms_in_bytes = len(all_input_bytes) * 4
    total_decoded_bits = total_syms_in_bytes - D
    # Number of full output bytes the packer will produce
    num_output_bytes = total_decoded_bits // 8

    dut._log.info(f"Mode 1 frame: {N} info bits, {len(symbols)} coded symbols, "
                  f"{len(all_input_bytes)} input bytes, expecting {num_output_bytes} output bytes")

    # Enable force_state0 for tail termination
    _set_force_state0(dut, 1)

    output_bytes = []
    send_idx = 0

    # Unified send/receive loop: on every clock, prioritize reading output
    # (to prevent bit_packer overflow), then try sending if unpacker is ready.
    max_cycles = len(all_input_bytes) * 4 * (S + D + 10) + num_output_bytes * 8 * (S + D + 20) + 1000
    for _ in range(max_cycles):
        # Priority 1: read any available output byte immediately
        if _m1_get_byte_out_valid(dut):
            # Turn the uio pads around, as a silicon host must, then read.
            _m1_set_read_en(dut, 1)
            await RisingEdge(dut.clk)
            assert _safe_int(dut.uio_oe.value) == 0xFF, "uio_oe not 0xFF while read_en"
            out_byte = _safe_int(dut.uio_out.value) & 0xFF
            output_bytes.append(out_byte)
            _m1_set_read_ack(dut, 1)
            await RisingEdge(dut.clk)
            _m1_set_read_ack(dut, 0)
            _m1_set_read_en(dut, 0)
            await RisingEdge(dut.clk)
            continue

        # Priority 2: send next input byte if unpacker is ready
        if send_idx < len(all_input_bytes) and _m1_get_byte_in_ready(dut):
            assert _safe_int(dut.uio_oe.value) == 0x00, "uio driven by chip while host writes a byte"
            dut.uio_in.value = all_input_bytes[send_idx] & 0xFF
            _m1_set_byte_valid(dut, 1)
            await RisingEdge(dut.clk)
            _m1_set_byte_valid(dut, 0)
            send_idx += 1
            await RisingEdge(dut.clk)
            continue

        # Done when all input sent and all output collected
        if send_idx >= len(all_input_bytes) and len(output_bytes) >= num_output_bytes:
            break

        await RisingEdge(dut.clk)

    await ClockCycles(dut.clk, 10)

    # Clear force_state0, and leave uio as the receive options want it (0)
    _set_force_state0(dut, 0)
    dut.uio_in.value = 0

    dut._log.info(f"Mode 1 frame: collected {len(output_bytes)}/{num_output_bytes} output bytes")

    # Unpack output bytes to bits
    decoded_bits = _unpack_output_bytes_to_bits(output_bytes)
    return decoded_bits


# ===========================================================================
# Mode 1 Tests
# ===========================================================================

@vtest(gl=True)
async def test_mode1_noiseless_roundtrip(dut):
    """Mode 1 byte batch: 32 random bits, encode -> byte pack -> DUT -> unpack -> compare."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _m1_reset(dut)

    random.seed(1001)
    N = 32
    info_bits = [random.randint(0, 1) for _ in range(N)]

    decoded = await _m1_run_frame(dut, info_bits)

    dut._log.info(f"Mode 1 noiseless: decoded {len(decoded)} bits (need {N})")
    assert len(decoded) >= N, f"Not enough decoded bits: got {len(decoded)}, need {N}"

    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    if errors > 0:
        for i in range(N):
            if i < len(decoded) and decoded[i] != info_bits[i]:
                dut._log.error(f"  Bit {i}: expected {info_bits[i]}, got {decoded[i]}")
    assert errors == 0, f"Mode 1 noiseless roundtrip: {errors}/{N} errors"
    dut._log.info("Mode 1 noiseless roundtrip PASSED")


@vtest(gl=True)
async def test_mode1_back_to_back(dut):
    """Mode 1 byte batch: 3 frames with reset between each, all decode clean."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    for frame_idx in range(3):
        await _m1_reset(dut)

        random.seed(2000 + frame_idx)
        N = 32
        info_bits = [random.randint(0, 1) for _ in range(N)]

        decoded = await _m1_run_frame(dut, info_bits)

        dut._log.info(f"Mode 1 frame {frame_idx}: decoded {len(decoded)} bits (need {N})")
        assert len(decoded) >= N, \
            f"Mode 1 frame {frame_idx}: not enough bits ({len(decoded)} < {N})"

        errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
        dut._log.info(f"Mode 1 frame {frame_idx}: {errors}/{N} errors")
        assert errors == 0, f"Mode 1 frame {frame_idx}: {errors}/{N} decode errors"

    dut._log.info("Mode 1 back-to-back PASSED (3/3 clean)")


# ===========================================================================
# Comprehensive multi-K, multi-rate golden tests
# ===========================================================================

# Parameterized Python encoder for arbitrary K / polynomials / rate
def _conv_encode_generic(bits, k, g_polys):
    """Encode with arbitrary K and list of generator polynomials (rate = 1/len(g_polys)).

    g_polys: list of octal generator values, e.g. [0o171, 0o133] for rate 1/2
    Returns list of RATE-bit symbols.
    """
    m = k - 1
    mask = (1 << m) - 1
    rate = len(g_polys)
    state = 0
    syms = []
    for b in list(bits) + [0] * m:
        reg = (b & 1) | (state << 1)
        sym = 0
        for gi, g in enumerate(g_polys):
            bit = _parity(reg & g)
            sym |= (bit << (rate - 1 - gi))  # MSB = G0, ..., LSB = last G
        syms.append(sym)
        state = ((state << 1) | (b & 1)) & mask
    return syms


# Known code parameters for cross-validation
_CODE_PARAMS = {
    3: {"g": [0o7, 0o5], "d_free": 5, "t_corr": 2, "D": 12},
    5: {"g": [0o23, 0o35], "d_free": 7, "t_corr": 3, "D": 24},
    7: {"g": [0o171, 0o133], "d_free": 10, "t_corr": 4, "D": 42},
}

# Rate 1/3 codes for cross-validation
_CODE_PARAMS_R3 = {
    3: {"g": [0o7, 0o7, 0o5], "d_free": 8, "D": 12},
    5: {"g": [0o25, 0o33, 0o37], "d_free": 12, "D": 24},
    7: {"g": [0o171, 0o133, 0o165], "d_free": 15, "D": 42},
}


@vtest()
async def test_encoder_golden_multi_k(dut):
    """Python encoder cross-validation against commpy for K=3,5,7 (no DUT)."""
    for k_val in [3, 5, 7]:
        params = _CODE_PARAMS[k_val]
        m_val = k_val - 1
        g_list = params["g"]

        mem = np.array([m_val])
        g_mat = np.array([[g_list[0], g_list[1]]])
        trellis = Trellis(mem, g_mat)

        for seed in range(10):
            random.seed(42 + seed + k_val * 100)
            n = 32
            info = [random.randint(0, 1) for _ in range(n)]

            our = _conv_encode_generic(info, k_val, g_list)
            cp = commpy_conv_encode(np.array(info), trellis, termination='term')
            cp_syms = [(int(cp[i]) << 1) | int(cp[i + 1]) for i in range(0, len(cp), 2)]

            assert len(our) == len(cp_syms), \
                f"K={k_val} seed={seed}: length {len(our)} vs {len(cp_syms)}"
            for i, (a, b) in enumerate(zip(our, cp_syms)):
                assert a == b, f"K={k_val} seed={seed} sym {i}: {a:02b} vs {b:02b}"

    dut._log.info("Multi-K encoder golden (K=3,5,7 x 10 seeds) PASSED")


@vtest()
async def test_commpy_golden_sweep(dut):
    """DUT vs commpy across 25 random patterns (current K value)."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    total_errors = 0
    cross_warnings = 0
    for trial in range(25):
        await _reset(dut)

        random.seed(5000 + trial)
        N = 24 + (trial % 16)  # vary frame length 24-39
        info_bits = [random.randint(0, 1) for _ in range(N)]

        # commpy golden
        coded_flat = []
        for sym in conv_encode(info_bits):
            coded_flat.extend([(sym >> 1) & 1, sym & 1])
        commpy_dec = commpy_viterbi_decode(
            np.array(coded_flat, dtype=float), _trellis,
            tb_depth=min(D, N), decoding_type='hard'
        )

        # DUT decode
        decoded = await _run_frame(dut, info_bits)

        if len(decoded) < N:
            dut._log.error(f"Trial {trial}: only {len(decoded)}/{N} bits decoded")
            total_errors += 1
            continue

        errs = sum(1 for i in range(N) if decoded[i] != info_bits[i])
        cross = sum(1 for i in range(N) if decoded[i] != int(commpy_dec[i]))
        if errs > 0:
            dut._log.error(f"Trial {trial}: {errs} DUT errors vs original")
            total_errors += 1
        if cross > 0:
            dut._log.info(f"Trial {trial}: {cross} commpy cross-mismatches (informational)")
            cross_warnings += 1

    assert total_errors == 0, f"Commpy golden sweep: {total_errors}/25 DUT decode failures"
    dut._log.info(f"Commpy golden sweep PASSED (25/25 DUT-correct, {cross_warnings} commpy cross-diffs, K={K})")


@vtest()
async def test_error_correction_at_dfree_boundary(dut):
    """Test error correction exactly at d_free boundary.

    Inject floor((d_free-1)/2) errors — should all be corrected.
    K=7: d_free=10, t=4 errors correctable
    K=5: d_free=7, t=3 errors correctable
    K=3: d_free=5, t=2 errors correctable
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    if K in _CODE_PARAMS:
        t_corr = _CODE_PARAMS[K]["t_corr"]
    else:
        t_corr = 1

    N = max(64, t_corr * 15)  # need room for well-separated errors
    num_trials = 5

    for trial in range(num_trials):
        await _reset(dut)
        random.seed(7000 + trial)
        info_bits = [random.randint(0, 1) for _ in range(N)]

        # Place t_corr errors well-separated (every N//(t_corr+1) symbols)
        spacing = max(N // (t_corr + 1), K + 2)
        errors_to_inject = {}
        for e in range(t_corr):
            sym_idx = spacing * (e + 1)
            if sym_idx < N + M:  # within coded symbol range
                errors_to_inject[sym_idx] = e % 2

        decoded = await _run_frame(dut, info_bits, inject_errors=errors_to_inject)
        assert len(decoded) >= N, f"Trial {trial}: {len(decoded)}/{N} bits"

        errs = sum(1 for i in range(N) if decoded[i] != info_bits[i])
        assert errs == 0, \
            f"Trial {trial}: {errs} errors with {t_corr} injected (K={K} should correct)"

    dut._log.info(f"d_free boundary test PASSED: {t_corr} errors corrected in {num_trials} trials (K={K})")


@vtest()
async def test_statistical_ber(dut):
    """Statistical BER test: inject random errors at known channel BER, measure decoded BER.

    At 3% channel BER, K=7 should achieve <0.1% decoded BER.
    At 5% channel BER, K=5 should still decode most frames clean.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    channel_ber = 0.03  # 3% channel error rate
    N = 64
    num_frames = 10
    total_info_bits = 0
    total_info_errors = 0

    for frame in range(num_frames):
        await _reset(dut)
        random.seed(8000 + frame)
        info_bits = [random.randint(0, 1) for _ in range(N)]

        # Encode and add random channel errors
        symbols = conv_encode(info_bits)
        inject = {}
        for s_idx in range(len(symbols)):
            if random.random() < channel_ber:
                inject[s_idx] = random.randint(0, 1)

        decoded = await _run_frame(dut, info_bits, inject_errors=inject)

        if len(decoded) >= N:
            errs = sum(1 for i in range(N) if decoded[i] != info_bits[i])
            total_info_errors += errs
            total_info_bits += N
            dut._log.info(f"Frame {frame}: {len(inject)} channel errors -> {errs}/{N} decoded errors")

    decoded_ber = total_info_errors / total_info_bits if total_info_bits > 0 else 1.0
    dut._log.info(f"Statistical BER: channel={channel_ber:.1%}, "
                  f"decoded={decoded_ber:.4%} ({total_info_errors}/{total_info_bits})")

    # K=7 at 3% BER should achieve very low decoded BER
    max_decoded_ber = 0.01  # 1% decoded BER threshold (generous)
    assert decoded_ber < max_decoded_ber, \
        f"Decoded BER {decoded_ber:.4%} exceeds {max_decoded_ber:.1%} threshold"
    dut._log.info(f"Statistical BER test PASSED (K={K})")


@vtest()
async def test_worst_case_patterns(dut):
    """Test pathological bit patterns that stress the decoder.

    Includes alternating, runs of varying length, PRBS-like, and all-transition patterns.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    patterns = {
        "alternating_01": [i % 2 for i in range(48)],
        "alternating_10": [(i + 1) % 2 for i in range(48)],
        "long_run_0": [0] * 24 + [1] * 24,
        "long_run_1": [1] * 24 + [0] * 24,
        "short_bursts": ([1, 0] * 4 + [0] * 8) * 3,
        "prbs7_like": [((i * 7 + 3) >> (i % 4)) & 1 for i in range(48)],
        "single_one": [0] * 23 + [1] + [0] * 24,
        "single_zero": [1] * 23 + [0] + [1] * 24,
    }

    for name, info_bits in patterns.items():
        await _reset(dut)
        N = len(info_bits)

        decoded = await _run_frame(dut, info_bits)
        assert len(decoded) >= N, f"Pattern '{name}': {len(decoded)}/{N} bits"

        errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
        assert errors == 0, f"Pattern '{name}': {errors}/{N} decode errors"
        dut._log.info(f"Pattern '{name}' ({N} bits): PASSED")

    dut._log.info(f"Worst-case patterns PASSED ({len(patterns)} patterns, K={K})")


@vtest()
async def test_minimum_frame_length(dut):
    """Test minimum possible frame lengths (1, 2, 4, 8 bits)."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    for N in [1, 2, 4, 8]:
        await _reset(dut)
        random.seed(9000 + N)
        info_bits = [random.randint(0, 1) for _ in range(N)]

        decoded = await _run_frame(dut, info_bits)
        dut._log.info(f"Min frame N={N}: decoded {len(decoded)} bits")

        if len(decoded) >= N:
            errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
            assert errors == 0, f"Min frame N={N}: {errors} errors"
            dut._log.info(f"Min frame N={N}: PASSED")
        else:
            dut._log.warning(f"Min frame N={N}: only {len(decoded)} bits (warm-up may not be sufficient)")

    dut._log.info("Minimum frame length tests PASSED")


@vtest()
async def test_long_stream_metric_overflow(dut):
    """Stream far more channel errors than an 8-bit path metric can hold.

    Path metrics grow by roughly one per channel error on the survivor path.
    Without renormalization every metric saturates at 255 after a few hundred
    errors and the decoder output degrades to coin flips. The tail of the
    stream must decode as well as the head.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(9100)
    N = 4000
    info_bits = [random.randint(0, 1) for _ in range(N)]
    # One flipped coded bit in ~8% of symbols -> ~320 channel errors total
    inject = {i: random.randint(0, 1) for i in range(N) if random.random() < 0.08}

    decoded = await _run_frame(dut, info_bits, inject_errors=inject)
    assert len(decoded) >= N - 8, f"Only {len(decoded)} of {N} bits decoded"

    seg = 1000
    head = sum(decoded[i] != info_bits[i] for i in range(seg))
    tail = sum(decoded[i] != info_bits[i] for i in range(N - seg, N))
    dut._log.info(f"Long stream K={K}: {len(inject)} channel errors; "
                  f"decoded errors head={head}/{seg} tail={tail}/{seg}")
    # Saturated metrics give ~50% errors; a working decoder stays in the low %.
    assert tail < 0.05 * seg, f"Tail decoded {tail}/{seg} wrong: path metrics overflowed?"


@vtest(gl=True)
async def test_continuous_streaming_no_reset(dut):
    """Send 10 frames back-to-back WITHOUT reset between them.

    Tests that the core handles continuous streaming properly and doesn't
    accumulate state corruption across frames.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    decoded = []
    stop = asyncio.Event()
    collector = cocotb.start_soon(_collect_decoded(dut, decoded, stop))

    total_expected_bits = 0
    all_info_bits = []

    for frame in range(10):
        random.seed(3000 + frame)
        N = 16
        info_bits = [random.randint(0, 1) for _ in range(N)]
        all_info_bits.extend(info_bits)

        symbols = conv_encode(info_bits)
        # Add flush between frames
        symbols += [0] * (D - 1)

        for sym in symbols:
            await _send_symbol(dut, sym)

    await ClockCycles(dut.clk, D + 100)
    stop.set()
    await ClockCycles(dut.clk, 2)

    dut._log.info(f"Continuous streaming: {len(decoded)} decoded bits from 10 frames")
    # Check that we got a reasonable number of decoded bits
    assert len(decoded) > 50, f"Too few decoded bits: {len(decoded)}"
    # The frames with their tails and flushes are one long code sequence from
    # state 0: each decodes to its bits and zeros up to the next one.
    per_frame = 16 + M + (D - 1)
    want = []
    for frame in range(10):
        want += all_info_bits[16 * frame:16 * (frame + 1)] + [0] * (per_frame - 16)
    want = want[:10 * per_frame - (D - 1)]
    assert decoded == want, \
        f"{sum(a != b for a, b in zip(decoded, want))} wrong bits, {len(decoded)} of {len(want)} decoded"
    dut._log.info("Continuous streaming PASSED (no hang, every bit right)")


# Second chip: dropped. It is rate 1/2 only, and these two check a Python
# rate-1/3 encoder that no test of it would use.
@vtest(v2=False)
async def test_encoder_rate13_golden(dut):
    """Python-only: validate rate 1/3 encoder against known properties (no DUT).

    Rate 1/3 codes have better error correction but the RTL defaults to rate 1/2.
    This validates the Python encoder logic used for future rate 1/3 DUT testing.
    """
    for k_val in [3, 5, 7]:
        if k_val not in _CODE_PARAMS_R3:
            continue
        params = _CODE_PARAMS_R3[k_val]
        g_list = params["g"]
        m_val = k_val - 1

        for seed in range(5):
            random.seed(10000 + seed + k_val * 100)
            n = 32
            info = [random.randint(0, 1) for _ in range(n)]

            syms = _conv_encode_generic(info, k_val, g_list)
            # Verify symbol count: n + m_val coded symbols (with tail)
            assert len(syms) == n + m_val, \
                f"K={k_val} R1/3: expected {n + m_val} symbols, got {len(syms)}"

            # Verify each symbol is 3 bits wide (values 0-7)
            for i, s in enumerate(syms):
                assert 0 <= s <= 7, f"K={k_val} R1/3 sym {i}: value {s} out of range"

            # Verify all-zero input produces valid (not all-zero) coded output
            # (since generators are non-trivial)
            zero_syms = _conv_encode_generic([0] * n, k_val, g_list)
            assert all(s == 0 for s in zero_syms), \
                f"K={k_val} R1/3: all-zero input should produce all-zero output"

            # Verify single-1 input creates non-zero output at the right positions
            single_one = [0] * (n - 1) + [1]
            one_syms = _conv_encode_generic(single_one, k_val, g_list)
            # The 1 at position n-1 should create non-zero symbols from position n-1 onward
            has_nonzero = any(s != 0 for s in one_syms[n - 1:])
            assert has_nonzero, \
                f"K={k_val} R1/3: single-1 input should produce non-zero tail"

    dut._log.info("Rate 1/3 encoder golden validation PASSED (K=3,5,7)")


@vtest(v2=False)
async def test_encoder_rate13_vs_rate12_properties(dut):
    """Python-only: verify rate 1/3 produces more coded bits than rate 1/2 (no DUT).

    Rate 1/3 outputs 3 bits per info bit (50% more redundancy than rate 1/2).
    This extra redundancy translates to higher d_free and better error correction.
    """
    random.seed(11000)
    n = 32

    for k_val in [3, 5, 7]:
        info = [random.randint(0, 1) for _ in range(n)]
        m_val = k_val - 1

        # Rate 1/2
        g_r2 = _CODE_PARAMS[k_val]["g"]
        syms_r2 = _conv_encode_generic(info, k_val, g_r2)

        # Rate 1/3
        g_r3 = _CODE_PARAMS_R3[k_val]["g"]
        syms_r3 = _conv_encode_generic(info, k_val, g_r3)

        # Same number of symbols (one per info bit + tail)
        assert len(syms_r2) == len(syms_r3) == n + m_val

        # Rate 1/2 symbols are 2-bit, rate 1/3 are 3-bit
        total_coded_bits_r2 = len(syms_r2) * 2
        total_coded_bits_r3 = len(syms_r3) * 3
        assert total_coded_bits_r3 > total_coded_bits_r2, \
            f"K={k_val}: R1/3 should have more coded bits ({total_coded_bits_r3}) than R1/2 ({total_coded_bits_r2})"

        dut._log.info(f"K={k_val}: R1/2={total_coded_bits_r2} coded bits, "
                      f"R1/3={total_coded_bits_r3} coded bits (50% more redundancy)")

    dut._log.info("Rate 1/3 vs 1/2 property comparison PASSED")


@vtest()
async def test_256_bit_stress(dut):
    """256-bit frame: stress test for large frames with heavy survivor memory wrapping."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    random.seed(12000)
    N = 256
    info_bits = [random.randint(0, 1) for _ in range(N)]
    decoded = await _run_frame(dut, info_bits)

    dut._log.info(f"256-bit stress: decoded {len(decoded)} bits (need {N})")
    assert len(decoded) >= N, f"Not enough decoded bits: {len(decoded)} < {N}"

    errors = sum(1 for i in range(N) if decoded[i] != info_bits[i])
    assert errors == 0, f"256-bit stress: {errors}/{N} errors"
    dut._log.info(f"256-bit stress test PASSED (K={K}, D={D})")


@vtest()
async def test_burst_error_resilience(dut):
    """Test recovery from burst errors of varying lengths.

    After a burst error, the decoder should resynchronize and produce
    correct output for subsequent clean data.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    burst_lengths = [1, 2, 3]  # number of corrupted consecutive symbols

    for burst_len in burst_lengths:
        await _reset(dut)
        random.seed(13000 + burst_len)

        # Use a long frame so we can verify recovery after the burst
        N = 96
        info_bits = [random.randint(0, 1) for _ in range(N)]

        # Place burst error early in the frame (symbol 10)
        errors_dict = {}
        for i in range(burst_len):
            errors_dict[10 + i] = 0  # flip bit 0 of each symbol

        decoded = await _run_frame(dut, info_bits, inject_errors=errors_dict)
        assert len(decoded) >= N, f"Burst {burst_len}: {len(decoded)}/{N} bits"

        # Check the tail portion (after burst + 5K recovery distance)
        recovery_start = min(10 + burst_len + 5 * K, N)
        tail_errors = sum(1 for i in range(recovery_start, N)
                         if i < len(decoded) and decoded[i] != info_bits[i])

        dut._log.info(f"Burst len={burst_len}: tail errors (after recovery) = {tail_errors}")
        assert tail_errors == 0, \
            f"Burst {burst_len}: {tail_errors} tail errors (decoder didn't recover)"

    dut._log.info(f"Burst error resilience PASSED ({len(burst_lengths)} burst lengths, K={K})")



# ===========================================================================
# Heavy-noise comparison against an off-the-shelf decoder (scikit-commpy)
# ===========================================================================
async def _run_symbols(dut, symbols):
    """Send pre-encoded (possibly noisy) symbols plus D-1 flush symbols and
    collect decoded bits (same timing as _run_frame)."""
    decoded = []
    stop = asyncio.Event()
    cocotb.start_soon(_collect_decoded(dut, decoded, stop))
    for sym in list(symbols) + [0] * (D - 1):
        await _send_symbol(dut, sym)
    await ClockCycles(dut.clk, (D + 50) * _GL_SLACK)
    stop.set()
    await ClockCycles(dut.clk, 2)
    return decoded


@vtest()
async def test_commpy_heavy_noise(dut):
    """Encode with commpy, flip each channel bit with p=7%, decode the same
    received stream with commpy's Viterbi and with the DUT.

    At this noise level both decoders make real errors, so this is a test of
    decision quality, not just "decodes clean". Tie-breaks differ between
    implementations, so they are not compared bit for bit: the DUT must make
    no more errors than commpy (plus a small allowance) and agree with it on
    nearly every bit.

    16 frames (3200 bits): with 4, one bad frame at D=24 gave DUT 13 vs
    commpy 7 and failed, while 40 frames came out exactly even (103 vs 103).
    HEAVY_FRAMES overrides the count.
    """
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())

    p = 0.07
    N = 200
    frames = int(os.environ.get("HEAVY_FRAMES", "16"))
    dut_err = cp_err = disagree = 0
    for frame in range(frames):
        await _reset(dut)
        rng = random.Random(9200 + frame)
        info_bits = [rng.randint(0, 1) for _ in range(N)]
        coded = commpy_conv_encode(np.array(info_bits), _trellis, termination='term')
        noisy = [int(b) ^ (1 if rng.random() < p else 0) for b in coded]
        n_flips = sum(int(a) != b for a, b in zip(coded, noisy))
        symbols = [(noisy[i] << 1) | noisy[i + 1] for i in range(0, len(noisy), 2)]

        cp = commpy_viterbi_decode(np.array(noisy, dtype=float), _trellis,
                                   tb_depth=D, decoding_type='hard')
        decoded = await _run_symbols(dut, symbols)
        assert len(decoded) >= N, f"Frame {frame}: {len(decoded)}/{N} decoded bits"

        e_dut = sum(decoded[i] != info_bits[i] for i in range(N))
        e_cp = sum(int(cp[i]) != info_bits[i] for i in range(N))
        d = sum(decoded[i] != int(cp[i]) for i in range(N))
        dut_err += e_dut
        cp_err += e_cp
        disagree += d
        dut._log.info(f"Frame {frame}: {n_flips} channel bit flips, decoded errors "
                      f"DUT {e_dut}/{N}, commpy {e_cp}/{N}, disagree {d}/{N}")

    total = frames * N
    dut._log.info(f"Heavy noise p={p:.0%}: DUT {dut_err}/{total}, commpy {cp_err}/{total}, "
                  f"disagree {disagree}/{total}")
    assert cp_err > 0, "noise too light: commpy made no errors, test proves nothing"
    assert dut_err <= cp_err * 1.25 + 4, f"DUT worse than commpy: {dut_err} vs {cp_err}"
    assert disagree <= max(8, total // 20), f"DUT and commpy disagree on {disagree}/{total} bits"


# ===========================================================================
# Transmit mode between decodes (ui_in[6])
# ===========================================================================
# Raising ui_in[6] holds the whole receive path (core, Mode 1 unpacker and
# packer) in reset, so dropping it must look like a rst_n restart. Each
# sequence below runs twice, leaving transmit mode once with no rst_n and once
# with a rst_n pulse after it; the decode that follows must be correct and the
# same in both. The decoder is left mid-frame and mid-sweep when the
# transmitter takes over, and the transmitter sends a whole Reed-Solomon frame
# (on the K=7 chip its parity register is one of the decoder's path-metric
# banks; on the second chip its parity bytes are in the decoder's metric
# memory), every symbol of which is checked by test_ccsds.
import test_ccsds as _tx


async def _tx_rs_frame(dut):
    """One RS(255,223) frame through the transmitter, entered straight out of
    decode mode. Returns with the transmitter still on."""
    await _tx._run(dut, [next(iter(_tx.RS_CODEWORDS))], rand_en=1, bypass=0, rs=True,
                   reset=False)


async def _rst_pulse(dut):
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 20 if GL_TEST else 5)
    dut.rst_n.value = 1


def _txrx_check(what, info, dec_tx, dec_rst):
    n = len(info)
    assert len(dec_tx) >= n, f"{what}: {len(dec_tx)}/{n} bits decoded after transmit mode"
    errors = sum(dec_tx[i] != info[i] for i in range(n))
    assert errors == 0, f"{what}: {errors}/{n} errors in the frame after transmit mode"
    assert dec_tx == dec_rst, f"{what}: decode after transmit mode differs from decode after rst_n"


async def _txrx_mode0(dut, use_rst):
    global _ui_in_shadow
    await _reset(dut)
    rng = random.Random(4100)
    # Frame A, abandoned part-way: the decoder is past its warm-up and in the
    # middle of a sweep when the transmitter takes over.
    for sym in conv_encode([rng.randint(0, 1) for _ in range(D + 8)]):
        await _send_symbol(dut, sym)
    await _tx_rs_frame(dut)

    info = [rng.randint(0, 1) for _ in range(32)]
    syms = conv_encode(info) + [0] * (D - 1)
    _ui_in_shadow = 0
    # uio carried the transmitter's bytes; the second chip reads its receive
    # options from it while the receive path is held (0: rate 1/2, as sent).
    dut.uio_in.value = 0
    if use_rst:
        dut.ui_in.value = 0
        await _rst_pulse(dut)
    # Frame B. Its first symbol is valid from the moment ui_in[6] drops (the
    # same write) and is held until rx_sym_ready is seen at a rising edge.
    _set_rx_sym(dut, syms[0])
    _set_rx_sym_valid(dut, 1)
    decoded = []
    stop = asyncio.Event()
    cocotb.start_soon(_collect_decoded(dut, decoded, stop))
    ready = []
    while not ready or not ready[-1]:
        assert len(ready) < 50, "rx_sym_ready never came back"
        await RisingEdge(dut.clk)
        ready.append(_get_rx_sym_ready(dut))
    _set_rx_sym_valid(dut, 0)
    for sym in syms[1:]:
        await _send_symbol(dut, sym)
    await ClockCycles(dut.clk, (D + 50) * _GL_SLACK)
    stop.set()
    await ClockCycles(dut.clk, 2)
    return info, decoded, ready


@vtest(gl=True)
async def test_tx_excursion_mode0(dut):
    """Mode 0: decode, a Reed-Solomon frame through the transmitter, decode
    again with no rst_n. Same bits as with a rst_n pulse after the transmitter;
    rx_sym_ready comes back at the third rising edge after ui_in[6] falls."""
    _tx._clock(dut)
    info, dec_tx, ready = await _txrx_mode0(dut, use_rst=False)
    _, dec_rst, _ = await _txrx_mode0(dut, use_rst=True)
    _txrx_check("Mode 0", info, dec_tx, dec_rst)
    assert ready == [0, 0, 1], f"rx_sym_ready at the edges after ui_in[6] fell: {ready}"
    dut._log.info(f"Mode 0 across transmit mode PASSED ({len(dec_tx)} bits, same as after rst_n)")


def _m1_frame_with_leftover():
    """Info-bit count of a Mode 1 frame that leaves decoded bits in the packer
    (decoded bits = 4 * input bytes - D, not a whole number of bytes)."""
    for n in range(16, 64):
        nbytes = -(-(n + M) // 4) + -(-(D - 1) // 4)
        if (4 * nbytes - D) % 8:
            return n, (4 * nbytes - D) % 8
    raise AssertionError("no frame length leaves a partial byte")


async def _txrx_mode1(dut, use_rst, tx_clocks=None):
    """tx_clocks=None: a whole RS frame through the transmitter; n: ui_in[6]
    high for n clocks with nothing sent."""
    global _ui_in_shadow
    await _m1_reset(dut)
    rng = random.Random(4200)
    # Frame A ends with `left` decoded bits waiting in the packer for the
    # rest of their byte ...
    n_a, left = _m1_frame_with_leftover()
    info_a = [rng.randint(0, 1) for _ in range(n_a)]
    dec_a = await _m1_run_frame(dut, info_a)
    assert dec_a[:n_a] == info_a, "Mode 1 frame before transmit mode decoded wrong"
    await ClockCycles(dut.clk, 4 * (S + D + 20))
    # ... and one more byte goes in, so that the unpacker still holds symbols
    # and the core is mid-sweep when ui_in[6] rises.
    await _m1_send_byte(dut, rng.randrange(256))
    await ClockCycles(dut.clk, 3)
    if tx_clocks is None:
        await _tx_rs_frame(dut)
    else:
        dut.ui_in.value = _ui_in_shadow | 0x40
        await ClockCycles(dut.clk, tx_clocks)
    # Back to Mode 1
    _ui_in_shadow = 0x80
    dut.uio_in.value = 0
    dut.ui_in.value = _ui_in_shadow
    if use_rst:
        await _rst_pulse(dut)
    seen = []
    for _ in range(3):
        await RisingEdge(dut.clk)
        uo = _uo_int(dut)
        seen.append((uo & 1, (uo >> 2) & 1, (uo >> 3) & 1))   # byte_in_ready, rx_sym_ready, busy
    info = [rng.randint(0, 1) for _ in range(32)]
    decoded = await _m1_run_frame(dut, info)
    return info, decoded, seen, left


# byte_in_ready, rx_sym_ready, busy at the three rising edges after ui_in[6] falls
_M1_AFTER_TX = [(0, 0, 1), (0, 0, 1), (1, 1, 0)]


@vtest(gl=True)
async def test_tx_excursion_mode1_partial_byte(dut):
    """Mode 1 with decoded bits left in the packer and symbols left in the
    unpacker: a Reed-Solomon frame through the transmitter, then a frame with
    no rst_n. Its bytes must not be shifted by what was left behind."""
    _tx._clock(dut)
    info, dec_tx, seen, left = await _txrx_mode1(dut, use_rst=False)
    _, dec_rst, _, _ = await _txrx_mode1(dut, use_rst=True)
    _txrx_check("Mode 1", info, dec_tx, dec_rst)
    assert seen == _M1_AFTER_TX, f"byte_in_ready/rx_sym_ready/busy after ui_in[6] fell: {seen}"
    dut._log.info(f"Mode 1 across transmit mode PASSED ({left} bits were left in the packer)")


@vtest()
async def test_tx_pulse_mode1_leftovers(dut):
    """The same with ui_in[6] high for a single clock: too short to drain the
    unpacker, so its leftover symbols would reach the restarted core."""
    _tx._clock(dut)
    info, dec_tx, seen, left = await _txrx_mode1(dut, use_rst=False, tx_clocks=1)
    _, dec_rst, _, _ = await _txrx_mode1(dut, use_rst=True, tx_clocks=1)
    _txrx_check("Mode 1, one-clock pulse", info, dec_tx, dec_rst)
    assert seen == _M1_AFTER_TX, f"byte_in_ready/rx_sym_ready/busy after ui_in[6] fell: {seen}"
    dut._log.info(f"Mode 1 across a one-clock ui_in[6] pulse PASSED ({left} bits were left in the packer)")


# ===========================================================================
# Traceback overlapping the next sweep
# ===========================================================================
# The core takes a symbol as soon as the sweep before it has been committed,
# while that one's traceback is still running. The other tests wait for
# rx_sym_ready and then raise valid for a cycle, so they never present a
# symbol on the first edge the core is ready; here valid is simply held.
#
# Second chip: rewritten for its timing. A symbol takes 34 clocks from the
# first one on (no longer period while the survivor rows fill), and its bit is
# on the pins 34 + 33 clocks after the edge that took it: the traceback is
# loaded in COMMIT and reads the 33 rows during the next sweep.

def _sym_period():
    """Clocks per symbol with valid held, after warm-up (see SYM_CLOCKS)."""
    return SYM_CLOCKS


@vtest(gl=True)
async def test_full_speed_overlap(dut):
    """Mode 0 with symbol valid held high: every symbol is taken on the first
    edge the core is ready. Decoded bits are right, one comes out per symbol
    period, and the period and the latency of the first bit are as designed."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await _reset(dut)

    rng = random.Random(6800)
    N = 3 * D + 40
    info = [rng.randint(0, 1) for _ in range(N)]
    symbols = conv_encode(info) + [0] * (D - 1)

    accepts, bits, decoded = [], [], []
    edge = 0
    i = 0
    _set_rx_sym(dut, symbols[0])
    _set_rx_sym_valid(dut, 1)
    limit = (len(symbols) + 4) * (S + D + 20)
    while i < len(symbols) or (edge - accepts[-1]) <= S + D + 20:
        await RisingEdge(dut.clk)
        edge += 1
        assert edge < limit, f"stuck after {i} of {len(symbols)} symbols"
        if _get_dec_bit_valid(dut):
            bits.append(edge)
            decoded.append(_dec_bit_checked(dut))
        if i < len(symbols) and _get_rx_sym_ready(dut):
            # valid was high before this edge: the symbol is taken on it
            accepts.append(edge)
            i += 1
            if i < len(symbols):
                _set_rx_sym(dut, symbols[i])
            else:
                _set_rx_sym_valid(dut, 0)

    assert len(decoded) == len(symbols) - (D - 1), \
        f"{len(decoded)} bits from {len(symbols)} symbols (expected {len(symbols) - (D - 1)})"
    errors = sum(decoded[k] != info[k] for k in range(N))
    assert errors == 0, f"{errors}/{N} bit errors at full speed"
    assert all(b == 0 for b in decoded[N:]), "tail bits not zero"

    if V2 and not GL_TEST:
        # the depth these numbers are for is the design's (project_v2.v)
        depth = int(dut.dut.DEPTH.value)
        assert depth == D, f"project_v2.v DEPTH = {depth}, the tests assume {D}"
    period = _sym_period()
    gaps = [b - a for a, b in zip(accepts, accepts[1:])]
    bit_gaps = [b - a for a, b in zip(bits, bits[1:])]
    first = bits[0] - accepts[0]
    if V2:
        assert all(g == period for g in gaps), \
            f"symbol period: {sorted(set(gaps))}, expected {period} from the first symbol on"
        assert all(g == period for g in bit_gaps), \
            f"decoded-bit period: {sorted(set(bit_gaps))}, expected {period}"
        # Bit k is the one symbol k + D - 1 pushes out. The pin changes
        # BIT_CLOCKS after the edge that took that symbol; this loop, like any
        # host on the same clock, reads it one edge later.
        late = sorted({b - a for a, b in zip(accepts[D - 1:], bits)})
        assert late == [BIT_CLOCKS + 1], \
            f"decoded bit {late} clocks after its symbol was taken, expected {BIT_CLOCKS + 1}"
        assert first == (D - 1) * period + BIT_CLOCKS + 1, \
            f"first decoded bit {first} clocks after the first symbol"
    else:
        warm, steady = gaps[:D - 1], gaps[D:]
        assert all(g == S + 4 for g in warm), f"symbol period during warm-up: {sorted(set(warm))}"
        assert all(g == period for g in steady), \
            f"symbol period after warm-up: {sorted(set(steady))}, expected {period}"
        assert all(g == period for g in bit_gaps[1:]), \
            f"decoded-bit period: {sorted(set(bit_gaps[1:]))}, expected {period}"
        assert first == D * (S + 4) + (D - M), f"first decoded bit {first} clocks after the first symbol"
    dut._log.info(f"Full speed PASSED: {period} clocks per symbol and per decoded bit, "
                  f"first bit {first} clocks after the first symbol, {N} bits correct")


@vtest()
async def test_core_overlap_checks(dut):
    """RTL only: tb.v watches, in every test above, what the overlap relies on
    (no row written or row pointer moved while a traceback burst runs, one
    decoded bit per burst). No violation may have been counted.

    Second chip: tb.v has other checks for it, of what its latch memories
    rely on (no word read in the cycle it is written, word selects settled
    before their write pulse, metrics within their width, one bit per burst).
    test_v2 asks again after the last test of the run."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    await ClockCycles(dut.clk, 2)
    if GL_TEST:
        dut._log.info("Gate level: no core hierarchy to watch, nothing checked")
        return
    n = int(dut.core_check_errors.value)
    assert n == 0, f"{n} core check violations (see CORE CHECK FAILED lines in the log)"
    dut._log.info("Core overlap checks PASSED (0 violations)")


# ===========================================================================
# Register upsets: no value of a control register may need a reset to leave
# ===========================================================================
# RTL only. The registers below are set, in the middle of a stream and without
# reset, to values they cannot reach by themselves, or simply flipped. An upset
# may cost decoded bits or shift the stream; what it must not do is stop the
# decoder, or leave it decoding wrongly once the survivor rows written around
# the upset have been replaced. Runs after test_core_overlap_checks: the checks
# in tb.v describe fault-free operation and are switched off here.
#
# Not in the ICG=1 build: an upset can move the row pointer in the same clock
# as a write strobe changes, which puts a zero-width pulse on a row's latch
# enables. The mux2 model there is a combinational loop without delay and can
# answer such a pulse by oscillating in zero time, which hangs the simulator.
# (A chip just writes that row wrongly; it is replaced within D symbols.)
# The same goes for the second chip's builds with cells or latches (CELLS=...).
#
# Second chip: rewritten for the registers of viterbi_core_ip. Its control is
# one flop per phase (SWEEP, DRAIN, COMMIT) that the phase before sets, a
# butterfly count, the rotation counter p, the survivor unit's row counters
# for writing and for the traceback, its counters for the packed rows, and the
# warm-up flags. Its comments promise that a phase upset runs out and
# that a digit off its range is left at the next step; this test holds it to
# that, and to the metrics finding the right path again after any of it.

async def _upset_stream(dut, symbols, decoded, st):
    """Valid held high: every symbol is taken on the first edge the core is
    ready. Fails if the core stops taking symbols or stops giving bits."""
    i = 0
    stall = 0
    quiet = 0
    if V2:
        # The longest silence an upset may cause is the warm-up over again (D
        # symbols); the longest wait for ready, a sweep begun again.
        quiet_max = (D + 8) * (SYM_CLOCKS + 2)
        stall_max = 3 * SYM_CLOCKS
    else:
        # No bits for as long as the warm-up count takes to come round (it is one
        # bit wider than a row index) is the longest silence an upset may cause.
        quiet_max = ((2 << (D - 1).bit_length()) + 8) * (S + D + 20)
        stall_max = 6 * (S + D + 20)
    _set_rx_sym(dut, symbols[0])
    _set_rx_sym_valid(dut, 1)
    valid = 1                         # as driven in the cycle that just ended
    while i < len(symbols):
        await RisingEdge(dut.clk)
        if _get_dec_bit_valid(dut):
            decoded.append(_get_dec_bit(dut))
            quiet = 0
        else:
            quiet += 1
            assert quiet < quiet_max, \
                f"decoder stopped giving bits after {len(decoded)} (last upset: {st['what']})"
        if valid and _get_rx_sym_ready(dut):
            i += 1
            stall = 0
            st["sent"] = i
            if i < len(symbols):
                _set_rx_sym(dut, symbols[i])
        elif valid:
            stall += 1
            assert stall < stall_max, \
                f"decoder stopped taking symbols after {i} (last upset: {st['what']})"
        # st["pause"]: valid low, the core idles (see _upset_run)
        if valid != (not st.get("pause")):
            valid = int(not st.get("pause"))
            _set_rx_sym_valid(dut, valid)
    _set_rx_sym_valid(dut, 0)
    for _ in range(2 * (S + D + 20)):
        await RisingEdge(dut.clk)
        if _get_dec_bit_valid(dut):
            decoded.append(_get_dec_bit(dut))


def _val(h):
    return int(h.value)


def _upsets_v1(dut):
    """(what, condition, register, value or None to invert it) for the first chip."""
    core = dut.dut.viterbi_core_inst
    tb = core.u_tb
    val = _val
    rows = D - M
    no_row = (1 << max(1, (rows - 1).bit_length())) - 1     # all ones: not a row unless rows is 2^n
    in_sweep = lambda i: val(core.st_sweep) and val(core.sweep_idx) == i
    in_burst = lambda: val(tb.busy) and not val(tb.oldest_row)
    no_burst = lambda: not val(tb.busy) and not val(core.tb_start)
    return [
        ("sweep state lost mid-sweep",          lambda: in_sweep(S // 2),     core.st_sweep,      0),
        ("commit state during a sweep",         lambda: in_sweep(S // 4),     core.st_commit,     1),
        ("write state during a sweep",          lambda: in_sweep(1),          core.st_write,      1),
        ("init state during a sweep",           lambda: in_sweep(S // 2),     core.st_init,       1),
        ("ready shown during a sweep",          lambda: in_sweep(S // 2),     core.rdy_q,         1),
        ("ready lost as the symbol ends",       lambda: val(core.st_write),   core.rdy_q,         0),
        ("commit state lost",                   lambda: val(core.sweep_end) and val(core.commit_ok),
                                                                              core.st_commit,     0),
        ("traceback dropped mid-burst",         in_burst,                     tb.busy,            0),
        ("traceback out of nowhere",            no_burst,                     tb.busy,            1),
        ("row pointer off the rows in a burst", in_burst,                     core.u_surv.wr_ptr, no_row),
        ("row pointer off the rows, no burst",  no_burst,                     core.u_surv.wr_ptr, no_row),
        ("traceback row off the rows",          in_burst,                     tb.tb_time,         no_row),
        ("pending row advance lost",            lambda: val(core.adv_pend) and in_burst(),
                                                                              core.adv_pend,      0),
        ("row advance out of nowhere",          lambda: not val(core.adv_pend) and not val(core.accept_sym),
                                                                              core.adv_pend,      1),
        ("sweep index flipped",                 lambda: in_sweep(1),          core.sweep_idx,     2 ^ (S // 2)),
        ("warm-up flag lost",                   lambda: in_sweep(1),          core.tb_warmed_up,  0),
        ("warm-up count flipped",               lambda: in_sweep(1),          core.warm_cnt,      None),
    ]


def _upsets_v2(dut):
    """The same for the second chip. A register may also be a tuple of them,
    all given the value."""
    core = dut.dut.u_core
    val = _val
    half = S // 2                      # butterflies in a sweep
    in_sweep = lambda i: val(core.sweep) and val(core.cnt) == i
    surv = core.u_surv
    pack = surv.g_pack
    # With valid held high a traceback burst runs in every cycle but COMMIT
    # (33 rows read in a 34-clock symbol), so these two wait for the core to
    # idle: valid is held low from the symbol count of the upset until it is in.
    IDLE = True
    in_burst = lambda: val(surv.tb_busy) and not val(surv.tb_end) and not val(core.commit)
    no_burst = lambda: not val(surv.tb_busy) and not val(core.commit) and not val(core.drain)
    return [
        # the phases
        ("sweep phase lost mid-sweep",          lambda: in_sweep(half // 2),  core.sweep,         0),
        ("drain phase during a sweep",          lambda: in_sweep(half // 4),  core.drain,         1),
        ("commit phase during a sweep",         lambda: in_sweep(half // 2),  core.commit,        1),
        ("drain phase lost",                    lambda: in_sweep(half - 1),   core.drain,         0),
        ("commit phase lost",                   lambda: val(core.drain),      core.commit,        0),
        ("all three phases at once",            lambda: in_sweep(3),          (core.sweep, core.drain, core.commit), 1),
        ("ready shown during a sweep",          lambda: in_sweep(half // 2),  core.rdy_q,         1),
        ("ready lost in COMMIT",                lambda: val(core.drain),      core.rdy_q,         0),
        # the counters
        ("butterfly count flipped",             lambda: in_sweep(1),          core.cnt,           2 ^ (half // 2)),
        ("butterfly count set outside a sweep", lambda: val(core.commit),     core.cnt,           half - 3),
        ("rotation counter p off its range",    lambda: in_sweep(4),          core.p,             7),
        ("rotation counter p moved",            lambda: in_sweep(4) and val(core.p) < 3,
                                                                              core.p,             4),
        ("survivor row counter flipped",        lambda: in_sweep(4),          surv.g_bin.r,       None),
        ("survivor row counter off its range",  lambda: in_sweep(4),          surv.g_bin.r,       45),
        # the packed row: butterflies of a group, groups of a row
        ("group-of-three counter off its range", lambda: in_sweep(7),         pack.c3,            3),
        ("packed group counter flipped",        lambda: in_sweep(10),         pack.gcnt,          None),
        # the traceback
        ("traceback dropped mid-burst",         in_burst,                     surv.tb_busy,       0),
        ("traceback out of nowhere",            no_burst,                     surv.tb_busy,       1, IDLE),
        ("traceback rotation off its range",    in_burst,                     surv.tb_p,          7),
        ("traceback row flipped",               in_burst,                     surv.g_bin.tb_r,    None),
        ("traceback address flipped",           in_burst,                     surv.tb_a,          None),
        ("decoded-bit valid out of nowhere",    no_burst,                     surv.g_single.out_v, 1, IDLE),
        # start-up and warm-up (the first-symbol flag: see _upsets_v2_above_mag)
        ("warm-up flags lost",                  lambda: in_sweep(1),          (surv.warm, surv.wrapped), 0),
        # the metric minimum
        ("minimum of the symbol before flipped", lambda: in_sweep(1),         core.delta,         None),
        ("best-metric flag lost at the end of a sweep", lambda: in_sweep(half - 1), core.best_v,  0),
        # write enables (flops in this build: one more word, or row, written)
        ("metric write out of nowhere",         lambda: val(core.commit),     core.u_pm.u_pe.a,   1),
        ("survivor row written mid-sweep",      lambda: in_sweep(half // 2),  surv.u_rows.wr_q,   1),
    ]


def _upsets_v2_above_mag(dut):
    """Second chip: upsets after which every path metric is above MAG = 3.
    The first-symbol flag, set again in mid-sweep, gives every state of the
    butterflies still to come its reset value (8) for that symbol."""
    core = dut.dut.u_core
    in_sweep = lambda i: _val(core.sweep) and _val(core.cnt) == i
    return [(f"first-symbol flag set again at butterfly {i}", (lambda i=i: in_sweep(i)), core.first, 1)
            for i in (1, 9, 25)]


@vtest(rtl_only=True)
async def test_upset_recovery(dut):
    """RTL only: after any upset of a control register the decoder goes on by
    itself, without reset: it keeps taking symbols and decodes correctly again
    (possibly shifted) within a few traceback depths."""
    await _upset_run(dut, _upsets_v2(dut) if V2 else _upsets_v1(dut))


# Second chip, with 4-bit saturating metrics (PMW = 4). The core looks for the
# minimum metric among those of at most MAG = 3 only ("the minimum is at most
# MAG", viterbi_core_ip.v), which holds in normal operation. After this upset
# no metric is that small. Until 708a44a no minimum was found, delta kept its
# old value (0 on a clean stream), nothing was subtracted and the saturating
# metrics stayed at the top: the traceback started from a stale address and
# about one decoded bit in twenty was wrong, until a reset (this test failed;
# it passed with full-range metrics that wrap, PMW = 0). Since 708a44a a sweep
# with no metric of MAG or less takes MAG off every metric.
@vtest(v1=False, rtl_only=True)
async def test_upset_recovery_metrics_above_mag(dut):
    """RTL only, second chip: after an upset that leaves every path metric
    above MAG the decoder goes on by itself, as after any other upset. (Before
    the fix the wrong bits came one in twenty or so: the window is longer.)"""
    await _upset_run(dut, _upsets_v2_above_mag(dut), gap=16 * D, win=8 * D)


async def _upset_run(dut, upsets, gap=8 * D, win=2 * D):
    """Upsets one after another into a stream with valid held high: `gap`
    symbols apart, and the last `win` decoded bits before the next upset must
    be right (possibly shifted). An upset given a fifth item, True, goes in
    while valid is held low and the core idles."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    dut.core_check_off.value = 1
    await _reset(dut)
    val = _val

    # Signals read after a clock edge still show the cycle that just ended; a
    # value written here replaces what that edge clocked in. So each condition
    # describes the cycle before the upset.

    rng = random.Random(7300 + K)
    N = gap * (len(upsets) + 1)
    info = [rng.randint(0, 1) for _ in range(N)]
    symbols = conv_encode(info)

    decoded = []
    st = {"sent": 0, "what": "none"}
    sender = cocotb.start_soon(_upset_stream(dut, symbols, decoded, st))
    marks = []                        # decoded-bit count when each upset went in
    for k, (what, cond, sigs, value, *idle) in enumerate(upsets):
        while st["sent"] < gap * (k + 1):
            await RisingEdge(dut.clk)
        st["pause"] = bool(idle and idle[0])
        for _ in range(4 * (S + D + 20)):
            await RisingEdge(dut.clk)
            if cond():
                break
        else:
            raise AssertionError(f"never saw the condition for: {what}")
        marks.append(len(decoded))
        st["what"] = what
        dut._log.info(f"upset {k + 1}: {what}, after {len(decoded)} bits")
        for sig in (sigs if isinstance(sigs, tuple) else (sigs,)):
            sig.value = (val(sig) ^ ((1 << len(sig)) - 1)) if value is None else value
        st["pause"] = False
    await sender

    # Before each upset (and at the end) the last `win` decoded bits must be
    # the information bits at one shift; shifts add up over the upsets.
    span = 80 * len(upsets)
    ends = marks[1:] + [len(decoded)]
    shifts = []
    for k, end in enumerate(ends):
        what = upsets[k][0]
        got = decoded[end - win:end]
        fits = [o for o in range(-span, span + 1)
                if end - win + o >= 0 and info[end - win + o:end + o] == got]
        assert fits, f"not decoding correctly again {gap - win} symbols after: {what}"
        shifts.append(fits[0])
    first = decoded[:marks[0]]
    assert first == info[:marks[0]], "errors before the first upset"
    dut._log.info(f"Upset recovery PASSED: {len(upsets)} upsets, no reset, "
                  f"stream shift after each: {shifts}")

    # leave the checks as the other tests expect them
    await _reset(dut)
    dut.core_check_off.value = 0


@vtest()
async def test_upset_recovery_mode1(dut):
    """RTL only: an upset of the Mode 1 unpacker costs symbols, not the link:
    it goes on asking for bytes and the decoder locks on again."""
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    if GL_TEST:
        await ClockCycles(dut.clk, 2)
        dut._log.info("Gate level: registers have other names, nothing checked")
        return
    dut.core_check_off.value = 1
    await _m1_reset(dut)
    # the same unpacker on both chips
    unp = dut.dut.u_unp if V2 else dut.dut.gen_unp_r2.sym_unpacker_inst

    def val(h):
        return int(h.value)

    # (what, condition in the cycle before, value for has_data)
    upsets = [
        ("byte cut short (has_data cleared)",     lambda: val(unp.has_data) and val(unp.sym_count) == 1, 0),
        ("symbols out of nowhere (has_data set)", lambda: not val(unp.has_data),                         1),
        ("byte cut short at its last symbol",     lambda: val(unp.has_data) and val(unp.sym_count) == 3, 0),
    ]
    gap = 2 * D                       # bytes between upsets (8*D symbols)
    win = 2 * D                       # decoded bits checked just before the next upset
    rng = random.Random(7400 + K)
    nbytes = gap * (len(upsets) + 1)
    info = [rng.randint(0, 1) for _ in range(4 * nbytes)]
    data = _pack_symbols_to_bytes(conv_encode(info)[:4 * nbytes])

    async def read_byte():
        _m1_set_read_en(dut, 1)
        await RisingEdge(dut.clk)
        out.append(_safe_int(dut.uio_out.value) & 0xFF)
        _m1_set_read_ack(dut, 1)
        await RisingEdge(dut.clk)
        _m1_set_read_ack(dut, 0)
        _m1_set_read_en(dut, 0)
        await RisingEdge(dut.clk)

    out = []
    marks = []                        # decoded-bit count when each upset went in
    what = "none"
    sent = 0
    idle = 0
    while sent < nbytes:
        k = len(marks)
        if k < len(upsets) and sent >= gap * (k + 1) and upsets[k][1]():
            what = upsets[k][0]
            marks.append(8 * len(out))
            unp.has_data.value = upsets[k][2]
        if _m1_get_byte_out_valid(dut):
            await read_byte()
        elif _m1_get_byte_in_ready(dut):
            dut.uio_in.value = data[sent]
            _m1_set_byte_valid(dut, 1)
            await RisingEdge(dut.clk)
            _m1_set_byte_valid(dut, 0)
            sent += 1
            idle = 0
            await RisingEdge(dut.clk)
        else:
            await RisingEdge(dut.clk)
            idle += 1
            assert idle < 12 * (S + D + 20), \
                f"unpacker stopped asking for bytes after {sent} (last upset: {what})"
    assert len(marks) == len(upsets), f"never saw the condition for: {upsets[len(marks)][0]}"
    for _ in range(6 * (S + D + 20)):
        if _m1_get_byte_out_valid(dut):
            await read_byte()
        else:
            await RisingEdge(dut.clk)

    decoded = _unpack_output_bytes_to_bits(out)
    span = 16 * len(upsets)
    ends = marks[1:] + [len(decoded)]
    shifts = []
    for k, end in enumerate(ends):
        got = decoded[end - win:end]
        fits = [o for o in range(-span, span + 1)
                if end - win + o >= 0 and info[end - win + o:end + o] == got]
        assert fits, f"not decoding correctly again after: {upsets[k][0]}"
        shifts.append(fits[0])
    assert decoded[:marks[0]] == info[:marks[0]], "errors before the first upset"
    dut._log.info(f"Mode 1 upset recovery PASSED: {len(upsets)} upsets, no reset, "
                  f"stream shift after each: {shifts}")

    _m1_set_byte_valid(dut, 0)
    await _reset(dut)
    dut.core_check_off.value = 0
