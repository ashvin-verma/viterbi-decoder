"""Register-level tests of the full build: host/hs_board.py against the RTL of
rtl/top_hs.v (tb_hs_top.v), through the AXI4-Lite port. See run_top.sh.

Checked against independent references: the BER lane's counters against
model/hsv_model.cpp (hw mode), the noise channel of the receive chain against
the same generator written in Python (below), and the frames that come out
against the frames sent (encoder: zynq_zc7020/validate/ccsds_ref.py), also
after a trip through the DMA and the memory model of tb_hs_top.v.
"""
import os
import random
import re
import subprocess
import sys

import cocotb
import cocotb.utils
from cocotb.task import bridge, resume
from cocotb.triggers import ClockCycles, RisingEdge, Timer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "host"))
import hs_board as hb       # noqa: E402
import hs_ccsds as hc       # noqa: E402

MODEL = os.environ.get("HSV_MODEL", os.path.expanduser("~/hsv/hsv_model"))
MEMDIR = os.path.join(HERE, "..", "rtl")


class SimBus:
    def __init__(self, dut):
        self.p = dut.dut.u_system
        self.dut = dut

    async def write(self, addr, data, strb=15):
        p = self.p
        p.awaddr.value, p.wdata.value, p.wstrb.value = hb.BASE + addr, data & 0xFFFFFFFF, strb
        p.awvalid.value, p.wvalid.value, p.bready.value = 1, 1, 1
        aw = w = True
        while aw or w:
            await RisingEdge(p.clk)
            if aw and p.M_AXI_awready.value == 1:
                p.awvalid.value, aw = 0, False
            if w and p.M_AXI_wready.value == 1:
                p.wvalid.value, w = 0, False
        while p.M_AXI_bvalid.value != 1:
            await RisingEdge(p.clk)
        await RisingEdge(p.clk)
        p.bready.value = 0

    async def read(self, addr):
        p = self.p
        p.araddr.value, p.arvalid.value, p.rready.value = hb.BASE + addr, 1, 1
        while True:
            await RisingEdge(p.clk)
            if p.M_AXI_arready.value == 1:
                break
        p.arvalid.value = 0
        while True:
            await RisingEdge(p.clk)
            if p.M_AXI_rvalid.value == 1:
                v = int(p.M_AXI_rdata.value)
                break
        p.rready.value = 0
        await RisingEdge(p.clk)
        return v

    async def _run(self, ops):
        res = []
        for op in ops:
            k = op[0]
            if k == "w":
                await self.write(op[1], op[2])
            elif k == "wn":
                for i, v in enumerate(op[2]):
                    await self.write(op[1] + 4 * i, v)
            elif k == "r":
                res.append([await self.read(op[1] + 4 * i) for i in range(op[2])])
            elif k == "wait":
                for _ in range(20000):
                    v = await self.read(op[1])
                    if (v & op[2]) == op[3]:
                        break
                res.append([v, int((v & op[2]) == op[3])])
            elif k == "sleep":
                await ClockCycles(self.p.clk, max(1, int(op[1] * 50000)))
        return res

    def run(self, ops):
        return resume(self._run)(ops)

    def idle(self, clocks):
        resume(self._idle)(clocks)

    async def _idle(self, clocks):
        await ClockCycles(self.p.clk, clocks)


async def boot(dut):
    bus = SimBus(dut)
    dut.dut.u_system.resetn.value = 0
    await ClockCycles(dut.dut.u_system.clk, 20)
    dut.dut.u_system.resetn.value = 1
    await ClockCycles(dut.dut.u_system.clk, 200)
    return bus


# ------------------------------------------------ the noise channel once more, in Python
M32 = 0xFFFFFFFF


class Lfsr113:
    def __init__(self, seed, salt):
        self.z = [(seed ^ salt ^ c) | 0x80000000 for c in (0x03707344, 0xA4093822, 0x299F31D0, 0x082EFA98)]

    def next(self):
        z = self.z
        o = z[0] ^ z[1] ^ z[2] ^ z[3]
        for i, (mask, up, a, b) in enumerate(((0xFFFFFFFE, 18, 6, 13), (0xFFFFFFF8, 2, 2, 27),
                                              (0xFFFFFFF0, 7, 13, 21), (0xFFFFFF80, 13, 3, 12))):
            z[i] = (((z[i] & mask) << up) & M32) ^ ((((z[i] << a) & M32) ^ z[i]) >> b)
        return o


class Taus88:
    def __init__(self, seed, salt):
        self.s = [(seed ^ salt ^ c) | 0x80000000 for c in (0x243F6A88, 0x85A308D3, 0x13198A2E)]

    def next(self):
        s = self.s
        o = s[0] ^ s[1] ^ s[2]
        for i, (mask, up, a, b) in enumerate(((0xFFFFFFFE, 12, 13, 19), (0xFFFFFFF8, 4, 2, 25), (0xFFFFFFF0, 17, 3, 11))):
            s[i] = (((s[i] & mask) << up) & M32) ^ ((((s[i] << a) & M32) ^ s[i]) >> b)
        return o


def noise_model(seed, salt, n):
    """The first n samples of hsv_gauss's n0, 20 fraction bits."""
    ftab = [int(x, 16) for x in open(os.path.join(MEMDIR, "hsv_ftab.mem")).read().split()]
    trig = [int(x, 16) for x in open(os.path.join(MEMDIR, "hsv_trig.mem")).read().split()]
    trig = [t - 0x40000 if t & 0x20000 else t for t in trig]
    a, b, c = Lfsr113(seed, salt ^ 0x1F83D9AB), Taus88(seed, salt ^ 0x5BE0CD19), Lfsr113(seed, salt ^ 0xCBBB9D5D)
    out = []
    for _ in range(n):
        w, wc = a.next() << 32 | b.next(), c.next()
        e = 64 - w.bit_length() if w else 63
        out.append((trig[wc >> 7 & 2047] * ftab[e << 7 | wc & 127] + 256) >> 9)
    return out


def channel_model(bits, noise, gain, scale):
    """hsv_awgn in the 15-level mode: {hard, mag} per bit."""
    out = []
    for c, n in zip(bits, noise):
        q = (n * scale + ((-gain if c else gain) << 20) + (1 << 32)) >> 33
        out.append((8 if q < 0 else 0) | min(7, abs(q)))
    return out


@cocotb.test()
async def test_identity(dut):
    bus = await boot(dut)

    def body():
        b = hb.Board(bus)
        bus.idle(1100)
        i = b.info()
        dut._log.info("%s", i)
        assert i["build"] == "1234abcd" and i["mmcm_locked"] and i["clocks_on"]
        # unmapped addresses, partial writes
        assert bus.run([["r", 0x2F000, 1]])[0][0] == 0xDEADBEEF
        rx = hb.RX
        bus.run([["w", rx + 0x1C, 0xCAFE1234]])
        resume(bus.write)(rx + 0x1C, 0xFFFFFFFF, 3)
        assert bus.run([["r", rx + 0x1C, 1]])[0][0] == 0xCAFE1234
        # stopping a clock stops it, and the block comes back as it was
        b.clocks(ber=False, rx=True)
        bus.idle(20)
        ck0 = int(dut.dut.u_sys.g_f[0].fdiv.value)
        bus.idle(20)
        assert int(dut.dut.u_sys.g_f[0].fdiv.value) == ck0
        b.clocks()
        bus.idle(20)
        assert int(dut.dut.u_sys.g_f[0].fdiv.value) != ck0
        # frequency counters, over a shortened window
        for f in (dut.dut.u_sys.g_f[0], dut.dut.u_sys.g_f[1]):
            f.cnt.value = 0
        dut.dut.u_sys.win.value = 2 ** 20 - 4096
        bus.idle(4200)
        r = bus.run([["r", hb.SYS, 8]])[0]
        mhz = [r[i] * 32 / 4096 * 50 for i in (3, 5)]
        dut._log.info("measured clocks %s MHz", mhz)
        assert all(abs(m - 350) < 1 for m in mhz)
        # resetting the MMCM: comes back by itself
        bus.run([["w", hb.SYS + 0x1C, 1]])
        r = bus.run([["wait", hb.SYS + 4, 3, 0, 10], ["wait", hb.SYS + 4, 3, 3, 10]])
        assert r[0][1] and r[1][1], r

    await bridge(body)()


@cocotb.test()
async def test_ber_lane_against_model(dut):
    bus = await boot(dut)

    def body():
        b = hb.Board(bus)
        gain, scale, seed, cycles = 32768, 26025, 77, 12000
        b.ber_start(0, 0, gain, scale, seed, cycles)
        while not b.ber_running():
            pass
        while b.ber_running():
            bus.idle(200)
        cyc, v = b.ber_read()
        out = subprocess.run([MODEL, "hw", MEMDIR, str(b.lanes), "2", "124", "0", "0", str(gain), str(scale), str(seed),
                              str(cyc), "21", str(v[0][1]), str(-(cyc - 7))], capture_output=True, text=True, check=True).stdout
        for lane, (errs, bits, raw) in enumerate(v):
            m = re.search(r"core %d: raw\(\d+ sym\) (\d+); bits (\d+) errs (\d+) raw" % lane, out)
            dut._log.info("lane %d: cyc %d bits %d errs %d raw %d; model errs %s raw %s", lane, cyc, bits, errs, raw, m[3], m[1])
            assert (bits, errs, raw) == (int(m[2]), int(m[3]), int(m[1]))
            assert errs > 20
        if b.lanes > 1:              # all but the first switched off: it alone counts, and the same as before
            b.ber_lanes(1)
            b.ber_start(0, 0, gain, scale, seed, cycles)
            while not b.ber_running():
                pass
            while b.ber_running():
                bus.idle(200)
            cyc2, v2 = b.ber_read()
            dut._log.info("one lane on: %s", v2)
            assert cyc2 == cyc and v2[0] == v[0] and all(x == (0, 0, 0) for x in v2[1:])
        b.clocks(ber=False)          # the rest runs faster without it

    await bridge(body)()


def rx_common(dut, b, bus):
    b.clocks(ber=False)
    st = b.rx_status()
    assert not st["running"]


@cocotb.test()
async def test_rx_channel_and_loop(dut):
    """Loop source: symbols into the chain bit for bit as the model says, then
    whole frames, compared by the hardware."""
    bus = await boot(dut)
    seen = []

    async def watch():
        u = dut.dut.u_rxu
        while len(seen) < 6000:
            await RisingEdge(u.clk)
            if u.i_v.value == 1:
                seen.append((int(u.i_s.value), int(u.slot.value)))

    def body():
        b = hb.Board(bus)
        rx_common(dut, b, bus)
        rng = random.Random(5)
        data = rng.randbytes(223)
        sym, n = hc.closed_loop(data, 0)
        gain, scale, seed = 32768, 23900, 4242          # Es/N0 -0.27 dB: Eb/N0 2.7 dB at rate 1/2
        b.rx_setup(0, loop=True, gain=gain, scale=scale, seed=seed)
        b.rx_loop(sym)
        b.rx_expect(data)
        b.rx_start()
        # 9 frames per stream
        bus.idle(int(9 * 4144 * 2 / 7))
        g, st = b.rx_counters()
        s0 = b.rx_status()
        ring = b.rx_ring(0, 0, min(st[0]["ring"], 1024))
        b.rx_stop()
        dut._log.info("%s %s %s", s0, g, st)
        # channel: both streams get the loop's bits, the noise runs on clock by clock
        bits = [sym[(k // 2) % len(sym)] for k in range(6000)]
        got = [s for s, _ in seen]
        # the generator runs from the end of the reset, the first symbol comes some 230 clocks later
        noise = noise_model(seed, 0xC2B2AE35, 500 + len(got))
        lag = next((d for d in range(500) if channel_model(bits[:200], noise[d:d + 200], gain, scale) == got[:200]), None)
        assert lag is not None, "noise does not follow the model"
        assert channel_model(bits, noise[lag:lag + len(got)], gain, scale) == got
        flips = sum((s >> 3) != c for s, c in zip(got, bits))
        dut._log.info("channel equals the model over %d symbols (noise offset %d), %d signs flipped", len(got), lag, flips)
        for s in range(2):
            c = st[s]
            assert s0["lock"][s] and c["frames"] >= 5 and c["bad"] == c["flagged"] == c["undetected"] == 0, c
            assert c["corrected"] > 0 and c["cw_failed"] == 0
        fr = hb.Board.frames_of(ring, 223)
        assert len(fr) >= 4 and all(f == data and not bad for f, bad in fr)
        assert abs(g["raw"] / g["symbols"] - hb.channel_theory(0, gain, scale)) < 0.006

    t = cocotb.start_soon(watch())
    await bridge(body)()
    t.cancel()


@cocotb.test()
async def test_rx_wrong_expectation_and_slip(dut):
    """The comparison notices one wrong byte; a slip asked for by the host
    throws the chain out of step and automatic node sync brings it back."""
    bus = await boot(dut)

    def body():
        b = hb.Board(bus)
        rx_common(dut, b, bus)
        data = random.Random(6).randbytes(223)
        sym, _ = hc.closed_loop(data, 4)                # 7/8: 2368 symbols a frame
        b.rx_setup(4, loop=True, scale=9000)
        b.rx_loop(sym)
        wrong = bytearray(data)
        wrong[100] ^= 1
        b.rx_expect(wrong)
        b.rx_start()
        while not all(b.rx_status()["lock"]):
            bus.idle(500)
        bus.idle(int(3 * 2368 * 2 / 7))
        _, st = b.rx_counters()
        assert all(c["frames"] == c["bad"] == c["undetected"] == c["bytes_wrong"] > 0 for c in st), st
        b.rx_expect(data)
        bus.idle(int(2 * 2368 * 2 / 7))
        b.rx_clear()
        bus.idle(int(3 * 2368 * 2 / 7))
        _, st = b.rx_counters()
        assert all(c["frames"] >= 2 and c["bad"] == 0 and c["slips"] == 0 for c in st), st
        b.rx_slip(1)
        while b.rx_counters()[1][1]["slips"] < 7:       # one of eight alignments: seven more to go round
            bus.idle(2000)
        while not b.rx_status()["lock"][1]:
            bus.idle(500)
        bus.idle(int(3 * 2368 * 2 / 7))
        b.rx_clear()
        bus.idle(int(3 * 2368 * 2 / 7))
        _, st = b.rx_counters()
        dut._log.info("after the slip: %s", st)
        assert all(c["frames"] >= 2 and c["bad"] == 0 and c["slips"] == 0 for c in st), st
        assert st[0]["lock_losses"] == 0

    await bridge(body)()


class SimMem:
    """The memory model of tb_hs_top.v (hsv_axi_mem) as the board's DDR, in
    place of hs_board.PynqMem: buffers handed out one after the other, each at
    skew bytes into a 128-byte block (the DMA cuts its bursts there), written
    and read through VPI."""

    class Buf:
        def __init__(self, addr):
            self.addr = addr

    def __init__(self, dut, start=0x1000, skew=0):
        self.m, self.top, self.skew = dut.dut.u_system.u_mem.mem, start, skew

    def alloc(self, nwords):
        a = (self.top + 127) // 128 * 128 + self.skew
        self.top = a + 8 * nwords
        return self.Buf(a)

    def write(self, buf, words):
        resume(self._write)(buf, words)

    async def _write(self, buf, words):
        for i, w in enumerate(words):
            self.m[buf.addr // 8 + i].value = w
        await Timer(1, "ns")

    def read(self, buf, n):
        return resume(self._read)(buf, n)

    async def _read(self, buf, n):
        return [int(self.m[buf.addr // 8 + i].value) for i in range(n)]

    def free(self, buf):
        pass


class SimTime:
    @staticmethod
    def monotonic():
        return cocotb.utils.get_sim_time("ns") * 1e-9

    @staticmethod
    def sleep(s):
        SimTime.bus.idle(max(1, int(min(s, 150e-6) * 50e6)))      # (50 ms of settling time would take hours)


@cocotb.test()
async def test_rx_dma(dut):
    """Two different noisy signals from memory through the DMA, stream 1
    inverted and a symbol late, depth 2 (frames of 56 words, five bursts and
    more each); the memory pauses at random on every handshake (a quarter of
    the clocks). The frames written back into memory must be those sent, the
    chain must have had a symbol in every clock, and the memory model must
    not have seen a protocol fault."""
    bus = await boot(dut)
    sysm = dut.dut.u_system
    sysm.hp_stall.value, sysm.hp_rlat.value = 64, 12

    def body():
        real, hb.time = hb.time, SimTime
        SimTime.bus = bus
        try:
            b = hb.Board(bus)
            rx_common(dut, b, bus)
            rng, depth, nfr = random.Random(11), 2, 5
            frames, soft = [], []
            for s in range(2):
                fr = [rng.randbytes(223 * depth) for _ in range(nfr)]
                bits = [x for f in fr for x in hc.frame_bits(f, depth)] + hc.cr.bits_msb(hc.cr.ASM) + [rng.randrange(2) for _ in range(900)]
                ch = [rng.randrange(2)] * s + [c ^ s for c in hc.encode(bits, 0)]
                frames.append(fr)
                soft.append(hc.quantise(ch, -0.2, rng, gain=3.0))
            words = hc.pack_pairs(*soft)
            b.rx_setup(0, depth)
            b.rx_start()
            mem = SimMem(dut, skew=0x38)
            recs, st, t_in = b.rx_dma(mem, words, 223 * depth, settle=100e-6)
            g, cnt = b.rx_counters()
            s0 = b.rx_status()
            b.rx_stop()
            dut._log.info("DMA %s, chain %s %s %s", st, s0, g, cnt)
            for k in ("read_error", "write_error", "full0", "full1", "fifo_ovf0", "fifo_ovf1"):
                assert st[k] == 0, k
            assert st["drained"] and st["write_idle"] and st["words_read"] == len(words)
            assert s0["inv"] == [0, 1] and s0["ovf"] == [0, 0]
            assert g["symbols"] == 16 * len(words)
            for s in range(2):
                out = [f for f, _, _, _ in recs[s]]
                dut._log.info("stream %d: %d of %d frames back in memory", s, len(out), nfr)
                assert len(out) >= nfr - 2 and out == frames[s][-len(out):]
                assert [n for _, _, _, n in recs[s]] == list(range(len(out)))
                assert not any(fl for _, fl, _, _ in recs[s])
                assert cnt[s]["frames"] == len(out) and st["out_frames"][s] == len(out)
                assert st["out_words"][s] == len(out) * (56 + 1)
            assert cnt[1]["slips"] == 1
        finally:
            hb.time = real

    await bridge(body)()
    tb = dut
    n, span = int(tb.dma_syms.value), int(tb.dma_last.value) - int(tb.dma_first.value) + 1
    errs, nar, naw, mx = (int(x.value) for x in (sysm.hp_errors, sysm.hp_ar, sysm.hp_aw, sysm.hp_max_rd))
    dut._log.info("chain: %d symbols from the DMA in %d clk_r cycles; memory: %d reads, %d writes, "
                  "up to %d reads in flight, %d faults", n, span, nar, naw, mx, errs)
    assert errs == 0 and mx >= 2
    assert span - n <= 16, "the chain waited for symbols"


@cocotb.test()
async def test_rx_dma_buffer_full(dut):
    """Buffers that hold two frames and a bit: the third frame is dropped and
    flagged, the two before it are whole. Then writing is started again into
    new buffers and the next signal goes through as well."""
    bus = await boot(dut)

    def body():
        real, hb.time = hb.time, SimTime
        SimTime.bus = bus
        try:
            b = hb.Board(bus)
            rx_common(dut, b, bus)
            rng = random.Random(12)
            mem = SimMem(dut)
            for rnd, nbuf in ((0, 2 * 29 + 5), (1, None)):
                fr = [rng.randbytes(223) for _ in range(4)]
                lead = [rng.randrange(2) for _ in range(256)]           # the decoder settles meanwhile
                bits = lead + [x for f in fr for x in hc.frame_bits(f, 1)] + hc.cr.bits_msb(hc.cr.ASM) + [rng.randrange(2) for _ in range(900)]
                sym = hc.quantise(hc.encode(bits, 4), 7.0, rng)          # 7/8, clean
                b.rx_setup(4, 1)
                b.rx_start()
                recs, st, _ = b.rx_dma(mem, hc.pack_pairs(sym, sym), 223, out_words=nbuf, settle=100e-6)
                b.rx_stop()
                dut._log.info("round %d: DMA %s, %s frames", rnd, st, [len(r) for r in recs])
                for s in range(2):
                    out = [f for f, _, _, _ in recs[s]]
                    assert out == fr[:len(out)] and len(out) == (2 if nbuf else 4), (s, len(out))
                    assert st["full%d" % s] == (1 if nbuf else 0)
                    assert st["out_frames"][s] == 4
                assert st["write_error"] == st["read_error"] == 0
        finally:
            hb.time = real

    await bridge(body)()
    assert int(dut.dut.u_system.hp_errors.value) == 0


@cocotb.test()
async def test_commands(dut):
    """The measuring functions and the command line of hs_board.py as they
    are, with the simulation's clock instead of the wall clock."""
    bus = await boot(dut)

    def body():
        real, hb.time = hb.time, SimTime
        SimTime.bus = bus
        try:
            b = hb.Board(bus)
            p = b.ber_point(0, 2.0, seconds=60e-6, seed=3)
            dut._log.info("ber_point %s", {k: p[k] for k in ("bits", "errs", "ber", "raw", "raw_theory")})
            assert p["bits"] > 15000 and 1e-3 < p["ber"] < 2e-2 and abs(p["raw"] - p["raw_theory"]) < 0.006
            b.clocks(ber=False)
            f = b.fer_point(0, 3.3, depth=1, seconds=150e-6, seed=5, settle=120e-6)
            dut._log.info("fer_point %s", f)
            for c in f["streams"]:
                assert c["frames"] >= 5 and c["bad"] == 0 and c["corrected"] > 0
            sys.argv = ["hs_board.py", "decode", "--rate", "7/8", "--ebn0", "6", "--frames", "6"]
            hb.LocalBus = lambda: bus
            hb.DmaMem = lambda: SimMem(dut, skew=0x08)
            hb.main()
        finally:
            hb.time = real

    await bridge(body)()
