# Rate-1/n decoding tests on tt_um_viterbi_core directly (the TT top only
# exposes rate 1/2 and 1/3 pins). Run via Makefile.rate, which sets the core
# parameters from the same environment variables read here:
#   RATE_K=7 RATE_POLYS=117,127,155,171 RATE_D=32 make -f Makefile.rate
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

K = int(os.environ.get("RATE_K", "7"))
POLYS = [int(p, 8) for p in os.environ.get("RATE_POLYS", "117,127,155,171").split(",")]
D = int(os.environ.get("RATE_D", "32"))
M = K - 1
N_OUT = len(POLYS)


def _parity(x):
    return bin(x).count("1") & 1


def _bit_pos(i):
    """Symbol bit for polynomial i: G0 -> bit 1, G1 -> bit 0, Gi -> bit i."""
    return 1 if i == 0 else 0 if i == 1 else i


def conv_encode(bits):
    mask = (1 << M) - 1
    state = 0
    syms = []
    for b in list(bits) + [0] * M:
        reg = (b & 1) | (state << 1)
        sym = 0
        for i, g in enumerate(POLYS):
            sym |= _parity(reg & g) << _bit_pos(i)
        syms.append(sym)
        state = ((state << 1) | (b & 1)) & mask
    return syms


async def _reset(dut):
    dut.rst.value = 1
    dut.rx_sym_valid.value = 0
    dut.rx_sym.value = 0
    dut.force_state0.value = 0
    await ClockCycles(dut.clk, 5)
    dut.rst.value = 0
    await ClockCycles(dut.clk, 2)


async def _run(dut, symbols):
    decoded = []

    async def collect():
        while True:
            await RisingEdge(dut.clk)
            if dut.dec_bit_valid.value == 1:
                decoded.append(int(dut.dec_bit.value))

    col = cocotb.start_soon(collect())
    for sym in symbols + [0] * (D - 1):
        for _ in range((1 << M) + D + 200):
            await RisingEdge(dut.clk)
            if dut.rx_sym_ready.value == 1:
                break
        else:
            raise AssertionError("rx_sym_ready never asserted")
        dut.rx_sym.value = sym
        dut.rx_sym_valid.value = 1
        await RisingEdge(dut.clk)
        dut.rx_sym_valid.value = 0
    await ClockCycles(dut.clk, (1 << M) + 2 * D + 50)
    col.kill()
    return decoded


async def _decode_with_errors(dut, seed, n_bits, err_every):
    random.seed(seed)
    bits = [random.randint(0, 1) for _ in range(n_bits)]
    syms = conv_encode(bits)
    n_err = 0
    if err_every:
        for i in range(err_every // 2, len(syms), err_every):
            syms[i] ^= 1 << random.randrange(N_OUT)
            n_err += 1
    decoded = await _run(dut, syms)
    assert len(decoded) >= n_bits, f"only {len(decoded)} decoded bits, need {n_bits}"
    errors = sum(a != b for a, b in zip(decoded[:n_bits], bits))
    dut._log.info(f"K={K} rate 1/{N_OUT} polys={[oct(p) for p in POLYS]}: "
                  f"{n_err} channel errors -> {errors}/{n_bits} decoded errors")
    return errors


@cocotb.test()
async def test_rate_noiseless(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    assert await _decode_with_errors(dut, 1, 64, 0) == 0


@cocotb.test()
async def test_rate_spaced_errors(dut):
    """One flipped channel bit every 3*K symbols is well inside the free distance."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    assert await _decode_with_errors(dut, 2, 96, 3 * K) == 0


@cocotb.test()
async def test_rate_long_stream(dut):
    """Long stream with errors: the true path metrics outgrow the stored width many times over."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await _reset(dut)
    assert await _decode_with_errors(dut, 3, 400, 2 * K) == 0
