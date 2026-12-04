"""cocotb system test of the transmit engine and the decode/transmit switching.

The checks themselves live in ../validate/checks.py and talk to the design
through fbdev.FrameBuf; here they get a bus that drives the AXI-Lite port of
the simulated frame buffer. run_validation.py runs the same functions against
the board, with larger sizes.

    make SIM=icarus COCOTB_TEST_MODULES=test_txrx                    (K=7, web-demo build)
    TB_VARIANT=chip make SIM=icarus COCOTB_TEST_MODULES=test_txrx    (the chip's configuration)
Environment: TXRX_SWEEP=<n> hand-over delays swept (default 150),
             TXRX_ITER=<n> random switching sequences (default 16),
             BER_GOLDEN_OUT=<file> write the BER tester's counters for
             run_validation.py (use TB_LANES = the bitstream's lane count).
"""
import json
import os
import sys

import cocotb
from cocotb.task import bridge, resume
from cocotb.triggers import ClockCycles

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "validate"))
sys.path.insert(0, os.path.join(HERE, "..", "scripts"))
import checks as ck          # noqa: E402
import fbdev as fd           # noqa: E402
from chip_params import chip_params, min_wm   # noqa: E402
from test_fb_system import axi_read, axi_write, setup   # noqa: E402

VARIANT = os.environ.get("TB_VARIANT", "demo")
K = chip_params()["k"] if VARIANT == "chip" else int(os.environ.get("TB_K", "7"))
CLOCKS_PER_MS = 50_000
WAIT_CAP = 600_000           # clocks; nothing here takes longer


class SimBus:
    def __init__(self, dut):
        self.dut = dut
        self.calls = 0

    async def _run(self, ops):
        dut, res = self.dut, []
        for op in ops:
            kind = op[0]
            if kind == "w":
                await axi_write(dut, op[1], op[2])
            elif kind == "wn":
                for i, v in enumerate(op[2]):
                    await axi_write(dut, op[1] + 4 * i, v)
            elif kind == "r":
                res.append([await axi_read(dut, op[1] + 4 * i) for i in range(op[2])])
            elif kind == "wait":
                _, addr, mask, value, ms = op
                left = min(WAIT_CAP, int(ms * CLOCKS_PER_MS))
                while True:
                    v = await axi_read(dut, addr)
                    if (v & mask) == value:
                        res.append([v, 1])
                        break
                    if left <= 0:
                        res.append([v, 0])
                        break
                    await ClockCycles(dut.clk, 40)
                    left -= 45
            elif kind == "sleep":
                await ClockCycles(dut.clk, max(1, int(op[1] * 50)))
            else:
                raise ValueError(kind)
        return res

    def run(self, ops):
        self.calls += 1
        return resume(self._run)(ops)

    def idle(self, clocks):
        resume(self._idle)(clocks)

    async def _idle(self, clocks):
        await ClockCycles(self.dut.clk, clocks)


async def start(dut):
    await setup(dut)
    bus = SimBus(dut)
    ctx = await bridge(lambda: ck.Ctx(fd.FrameBuf(bus), seed=2026, log=dut._log.info))()
    return bus, ctx


async def run(dut, ctx, fn, *args, **kw):
    msg = await bridge(lambda: fn(ctx, *args, **kw))()
    dut._log.info("%s: %s", fn.__name__, msg)
    return msg


@cocotb.test()
async def test_identity_and_register_map(dut):
    bus, ctx = await start(dut)
    expect = None
    if VARIANT == "chip":
        cp = chip_params()
        expect = {"k": cp["k"], "d": cp["d"], "g0": cp["g0"], "g1": cp["g1"], "variant": 1,
                  "dbg": False, "wm": min_wm(cp["k"]), "ber_wm": min_wm(cp["k"]),
                  "ber_txpar": cp["k"] == 7}
    await run(dut, ctx, ck.check_identity, expect)
    await run(dut, ctx, ck.check_register_map)


@cocotb.test()
async def test_mode1_frames_vs_model(dut):
    """Legacy frame path (rst_n per frame), clean and noisy, also with
    force_state0: byte-exact against the software model."""
    bus, ctx = await start(dut)
    await run(dut, ctx, ck.check_frames, 8, max_bytes=48, batch=8)
    await run(dut, ctx, ck.check_frames, 2, flip_rates=(0.07,), min_bytes=256, batch=2, salt="full")
    await run(dut, ctx, ck.check_frames, 4, max_bytes=40, force0=True, batch=4)


@cocotb.test()
async def test_mode1_stream_without_reset(dut):
    bus, ctx = await start(dut)
    await run(dut, ctx, ck.check_stream, 2, 0.04)


@cocotb.test()
async def test_tx_against_ccsds_reference(dut):
    bus, ctx = await start(dut)
    await run(dut, ctx, ck.check_tx_configs, n_random=4)
    await run(dut, ctx, ck.check_tx_session)


@cocotb.test()
async def test_tx_rs_vectors(dut):
    bus, ctx = await start(dut)
    await run(dut, ctx, ck.check_tx_rs_vectors)


@cocotb.test(skip=(K != 7))
async def test_tx_rx_loopback(dut):
    """Forward loopback where the decoder has the transmitter's generators;
    with the bit-reversed pair the forward loopback must fail and the
    time-reversed one work."""
    bus, ctx = await start(dut)
    if ctx.ccsds_order:
        await run(dut, ctx, ck.check_loopback, 1)
    else:
        assert ctx.reversed_order, "K=7 with unknown generators"
        try:
            await run(dut, ctx, ck.check_loopback, 1, noise=(0.0,))
        except AssertionError as e:
            dut._log.info("forward loopback fails as expected with reversed generators: %s", e)
        else:
            raise AssertionError("forward loopback passed with reversed generators")
        await run(dut, ctx, ck.check_loopback_reversed, 1)


@cocotb.test()
async def test_ready_hold_after_tx(dut):
    bus, ctx = await start(dut)
    await run(dut, ctx, ck.check_ready_hold)


@cocotb.test()
async def test_switching_random(dut):
    bus, ctx = await start(dut)
    await run(dut, ctx, ck.check_switching, int(os.environ.get("TXRX_ITER", "16")))


@cocotb.test()
async def test_switching_delay_sweep(dut):
    """The transmitter takes over at every clock of the first symbols of a
    decode (reset pulse, first bytes, every phase of a sweep and its
    traceback), with a short frame so that each case is quick."""
    bus, ctx = await start(dut)
    n = int(os.environ.get("TXRX_SWEEP", "150"))
    await run(dut, ctx, ck.check_switching, n, salt="sweep", delays=list(range(n)),
              frame_bytes=(ctx.d + ctx.m + 3) // 4 + 2)


@cocotb.test()
async def test_ber_tester_counters(dut):
    """A clean run (no errors, the design's clocks per bit) and fixed-seed
    noisy runs. With BER_GOLDEN_OUT the counters are written out: the board
    must reproduce them exactly."""
    bus, ctx = await start(dut)
    sleep = lambda s: bus.idle(3000)
    lanes = ctx.info["ber_lanes_status"]
    await run(dut, ctx, ck.check_ber_clean, 300 * lanes, sleep=sleep)
    runs = [(int(0.03 * 2**32), 1200 * lanes, 0x1234_5678), (int(0.06 * 2**32), 1500 * lanes, 0xC0FFEE11),
            (int(0.005 * 2**32), 1000 * lanes, 0x0BADF00D)]
    out_path = os.environ.get("BER_GOLDEN_OUT")
    if out_path:
        n = int(os.environ.get("BER_GOLDEN_BITS", "6000"))
        runs = [(int(p * 2**32), n * lanes, seed) for p, seed in
                ((0.02, 0x1234_5678), (0.045, 0xC0FFEE11), (0.07, 0x0BADF00D), (0.10, 0x5EED5EED))]
    golden = []
    for thresh, maxbits, seed in runs:
        r = await bridge(lambda: ck.ber_run(ctx, thresh, maxbits, seed, sleep=sleep))()
        assert r["bits"] >= maxbits and r["chbits"] >= 2 * r["bits"]
        p = thresh / 2**32
        assert abs(r["flips"] / r["chbits"] - p) < 0.2 * p + 0.002, (r, p)
        golden.append({"thresh": thresh, "maxbits": maxbits, "seed": seed,
                       **{k: r[k] for k in ("bits", "errs", "flips", "chbits", "cycles")}})
        dut._log.info("BER run p=%.3f seed=%08x: %s", p, seed, golden[-1])
    # the same run twice gives the same counters
    await run(dut, ctx, ck.check_ber_golden, golden[:1], sleep=sleep)
    if out_path:
        i = ctx.info
        with open(out_path, "w") as fh:
            json.dump({"config": {k: i[k] for k in ("k", "d", "g0", "g1", "lanes", "ber_wm", "ber_txpar")},
                       "runs": golden}, fh, indent=1)
        dut._log.info("wrote %s", out_path)
