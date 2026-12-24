#!/usr/bin/env python3
"""Driver and command line for the full build (rtl/top_hs.v): BER tester lanes
and the CCSDS receive chain.

  hs_board.py [bus] info
  hs_board.py [bus] ber  --rate 1/2 --ebn0 3,4,5 [--seconds 10] [--errors 1000] [--qmode 15|8|hard] [--lanes 4]
  hs_board.py [bus] fer  --rate 1/2 --ebn0 2.0,2.2 [--depth 5] [--seconds 10]
  hs_board.py --local decode --rate 1/2 [--ebn0 4] [--depth 1] [--frames 20]

bus:  --local              on the board, as root, through /dev/mem (default)
      --agent http://<board>:<port>
                           from the PC through pynq_agent/agent.py: loads this
                           bitstream, keeps the web demo off the board meanwhile
                           and puts the demo back at the end (LOAD.md)

ber     every lane measures the same point with its own noise; prints decoded
        bit error rate, channel error rate against theory and, at rate 1/2, the
        union bound.
fer     the receive chain on its on-chip signal: frames of the concatenated
        code (Reed-Solomon 255,223, interleaving depth 1..8) with noise.
decode  the receive chain on symbols from DDR (rtl/hsv_dma.v): random frames
        on both streams, noise from this program, written to a DMA buffer;
        the chain's DMA reads it at its own rate and writes the frames to a
        buffer per stream, which are read back and compared. On the board
        only (--local): the buffers come from PYNQ's allocator.

The register sequences run against the RTL in sim/test_hs_top.py. They have not
been run on hardware.
"""
import argparse
import math
import os
import random
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hs_ccsds as hc  # noqa: E402

BASE, SIZE = 0x43C00000, 0x40000
SYS, BER, RX = 0x00000, 0x01000, 0x10000
DMA = RX + 0x80
MAGIC = 0x48535631
F_ACLK = 50e6
RATES = {"1/2": 0, "2/3": 1, "3/4": 2, "5/6": 3, "7/8": 4}
QMODE = {"15": 0, "8": 1, "hard": 2}
GAIN = {0: 32768, 1: 22528, 2: 32768}          # amplitude 4.0, 2.75, 4.0 quantiser steps


class LocalBus:
    """/dev/mem on the board; same operations as fbdev.AgentBus."""

    def __init__(self):
        import mmap
        import struct
        fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.mem = memoryview(mmap.mmap(fd, SIZE, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=BASE)).cast("I")
        os.close(fd)
        assert struct.calcsize("I") == 4

    def run(self, ops):
        m, res = self.mem, []
        for op in ops:
            k = op[0]
            if k == "w":
                m[op[1] // 4] = op[2] & 0xFFFFFFFF
            elif k == "wn":
                for i, v in enumerate(op[2]):
                    m[op[1] // 4 + i] = v & 0xFFFFFFFF
            elif k == "r":
                res.append([m[op[1] // 4 + i] for i in range(op[2])])
            elif k == "wait":
                end = time.monotonic() + op[4] / 1000
                while True:
                    v = m[op[1] // 4]
                    if (v & op[2]) == op[3] or time.monotonic() > end:
                        res.append([v, int((v & op[2]) == op[3])])
                        break
            elif k == "sleep":
                time.sleep(op[1] / 1000)
        return res


class PynqMem:
    """DMA buffers on the board: PYNQ's allocator (contiguous memory with a
    physical address). S_AXI_HP0 does not look into the processor's caches, so
    a buffer is flushed before the DMA reads it and invalidated before what the
    DMA wrote is read. The port must be in its 64-bit mode (bit 0 of
    AFI_RDCHAN_CTRL and AFI_WRCHAN_CTRL, 0xF8008000/14, cleared here; it is
    the reset value)."""

    AFI0 = 0xF8008000

    class Buf:
        def __init__(self, raw):
            self.raw = raw
            self.addr = int(getattr(raw, "physical_address", None) or raw.device_address)

    def __init__(self):
        import mmap
        from pynq import allocate
        import numpy
        self.allocate, self.np = allocate, numpy
        fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        afi = memoryview(mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=self.AFI0)).cast("I")
        os.close(fd)
        for off in (0x00, 0x14):
            if afi[off // 4] & 1:
                print(f"AFI0 register {self.AFI0 + off:#x} was in 32-bit mode; setting 64-bit", file=sys.stderr)
                afi[off // 4] = afi[off // 4] & ~1

    def alloc(self, nwords):
        return self.Buf(self.allocate(shape=(max(nwords, 1),), dtype="u8"))

    def write(self, buf, words):
        buf.raw[:len(words)] = self.np.array(words, dtype=self.np.uint64)
        buf.raw.flush()

    def read(self, buf, n):
        buf.raw.invalidate()
        return [int(x) for x in buf.raw[:n]]

    def free(self, buf):
        buf.raw.freebuffer()


class AgentSession:
    """Through the board's agent (zynq_zc7020/pynq_agent/agent.py): takes the
    lease, which keeps the web demo off the board, loads viterbi_ps7_k7hs.bit,
    and at the end loads the demo's bitstream again and gives the lease back.
    If this program dies, the agent does the same once the lease has run out."""

    TTL = 300

    def __init__(self, url, owner="hs"):
        sys.path.insert(0, os.path.normpath(os.path.join(HERE, "..", "..", "zynq_zc7020", "validate")))
        import fbdev
        self.bus = fbdev.AgentBus(url, token=os.environ.get("AGENT_TOKEN", ""))
        self.owner = f"{owner}-{os.getpid()}"

    def __enter__(self):
        ping = self.bus.call("/ping")
        if ping.get("lease"):
            raise RuntimeError(f"the board is leased to {ping['lease']}")
        self.k = ping.get("k") or 7
        self.bus.call("/lease", {"owner": self.owner, "ttl_s": self.TTL})
        self.bus.owner = self.owner
        try:
            self.bus.call("/program", {"k": 7, "variant": "hs"}, timeout=90)
        except Exception:
            self.__exit__()
            raise
        time.sleep(0.05)                             # MMCM lock
        return self.bus

    def __exit__(self, *exc):
        try:
            self.bus.call("/program", {"k": self.k}, timeout=90)
        finally:
            self.bus.call("/lease", {"owner": self.owner, "release": True})


def seed_reg(seed):
    """Small numbers -> SEED registers that give different runs (bits 31 and 0 are ignored)."""
    return ((random.getrandbits(30) if seed is None else seed) << 1) & 0x7FFFFFFE


def qf(x):
    return 0.5 * math.erfc(x / math.sqrt(2))


def channel_theory(qmode, gain, scale):
    """Rate of wrong signs behind the quantiser. The 15-level one rounds to
    nearest, so its sign changes half a step below zero (what lies there has
    magnitude 0, an erasure)."""
    g, s = gain / 8192, scale / 8192
    return (qf((g + 0.5) / s) + qf((g - 0.5) / s)) / 2 if qmode == 0 else qf(g / s)


def union_bound(e_db):
    """Rate 1/2 (171,133), unquantised soft decision."""
    c = [36, 211, 1404, 11633, 77433, 502690, 3322763, 21292910, 134365911, 843425871]
    e = 10 ** (e_db / 10)
    return sum(ck * qf(math.sqrt((10 + 2 * i) * e)) for i, ck in enumerate(c))


class Board:
    def __init__(self, bus):
        self.bus = bus
        r = bus.run([["r", SYS, 8]])[0]
        if r[0] != MAGIC:
            raise RuntimeError(f"no hs build at 0x{BASE:x}: reads 0x{r[0]:08x}")
        self.lanes = (r[1] >> 8) & 255
        self.khz_b, self.khz_r = r[2], r[4]
        self.build = r[6]

    def info(self):
        r = self.bus.run([["r", SYS, 8]])[0]
        f = [r[i] * 32 / 2 ** 20 * F_ACLK / 1e6 for i in (3, 5)]
        return {"build": f"{r[6]:08x}", "lanes": self.lanes, "mmcm_locked": r[1] & 1, "clocks_on": r[1] >> 1 & 1,
                "ber_mhz": self.khz_b / 1e3, "ber_mhz_measured": f[0],
                "rx_mhz": self.khz_r / 1e3, "rx_mhz_measured": f[1], "lock_losses": r[7] >> 16}

    def clocks(self, ber=True, rx=True):
        """Stop or start the two fast clocks (a stopped one saves its power)."""
        self.bus.run([["w", SYS + 0x1C, (0 if ber else 2) | (0 if rx else 4)]])

    # ------------------------------------------------------------ BER tester
    def ber_start(self, rate, qmode, gain, scale, seed=1, limit=0):
        """limit: clk cycles to run (0: until ber_stop)."""
        self.bus.run([["w", BER + 0x00, 2], ["w", BER + 0x08, rate | qmode << 4], ["w", BER + 0x0C, gain],
                      ["w", BER + 0x10, scale], ["w", BER + 0x14, seed & 0xFFFFFFFF],
                      ["w", BER + 0x18, limit & 0xFFFFFFFF], ["w", BER + 0x1C, limit >> 32],
                      ["w", BER + 0x00, 1]])

    def ber_lanes(self, n):
        """Only the first n lanes run from the next start on (less power, less heat)."""
        self.bus.run([["w", BER + 0x28, (1 << n) - 1]])

    def ber_stop(self):
        self.bus.run([["w", BER, 2]])

    def ber_running(self):
        return self.bus.run([["r", BER + 4, 1]])[0][0] & 1

    def ber_read(self):
        """Snapshot of all lanes: (cycles, [(errors, bits, channel errors)])."""
        res = self.bus.run([["w", BER, 4], ["wait", BER + 4, 2, 2, 100], ["r", BER + 0x20, 2],
                            *[["r", BER + 0x100 + 0x20 * i, 6] for i in range(self.lanes)]])
        if not res[0][1]:
            raise RuntimeError("no snapshot: is the clock of the BER lanes on?")
        two = lambda v, i: v[i] | v[i + 1] << 32
        return two(res[1], 0), [(two(v, 0), two(v, 2), two(v, 4)) for v in res[2:]]

    def ber_point(self, rate, ebn0, qmode=0, seconds=10.0, max_errors=0, seed=None):
        num, den = hc.RATE[rate]
        gain = GAIN[qmode]
        scale = round(gain / math.sqrt(2 * num / den * 10 ** (ebn0 / 10)))
        self.ber_start(rate, qmode, gain, scale, seed_reg(seed))
        end = time.monotonic() + seconds
        while True:
            time.sleep(max(0.0, min(0.5, end - time.monotonic())))
            cyc, v = self.ber_read()
            if time.monotonic() >= end or (max_errors and sum(e for e, _, _ in v) >= max_errors):
                break
        self.ber_stop()
        errs, bits, raw = (sum(x[i] for x in v) for i in range(3))
        on = sum(x[1] > 0 for x in v)
        return {"ebn0": ebn0, "bits": bits, "errs": errs, "ber": errs / max(bits, 1),
                "raw": raw / max(2 * cyc * on, 1), "raw_theory": channel_theory(qmode, gain, scale),
                "union_bound": union_bound(ebn0) if rate == 0 else None, "per_lane": v}

    # ------------------------------------------------------------ receive chain
    def rx_setup(self, rate, depth=1, loop=False, rs=True, frame_bytes=None, derand=True, auto=True, tol=2,
                 qmode=0, gain=GAIN[0], scale=0, seed=1, thresh=None, oneshot=False):
        mode = (rate | (8 if rate == 0 else 0) | auto << 4 | derand << 5 | rs << 6 | 1 << 7 | tol << 8
                | qmode << 12 | loop << 15 | depth << 16 | oneshot << 20)
        self.bus.run([["w", RX, 2], ["w", RX + 0x08, mode], ["w", RX + 0x0C, frame_bytes or 255 * depth],
                      ["w", RX + 0x10, hc.THRESH[rate] if thresh is None else thresh],
                      ["w", RX + 0x14, gain], ["w", RX + 0x18, scale], ["w", RX + 0x1C, seed & 0xFFFFFFFF]])

    def rx_expect(self, frame):
        frame = bytes(frame) + b"\0" * (-len(frame) % 4)
        self.bus.run([["wn", RX + 0x1000, [int.from_bytes(frame[i:i + 4], "little") for i in range(0, len(frame), 4)]]])

    def rx_loop(self, sym):
        w = hc.pack_loop(sym)
        if len(sym) % 32 or len(w) > 4096:
            raise ValueError("loop length")
        self.bus.run([["wn", RX + 0x8000, w], ["w", RX + 0x20, len(w) - 1]])

    def rx_start(self):
        """Resets the chain and lets it run (the FIFOs are empty then). Returns once it runs."""
        r = self.bus.run([["w", RX, 1], ["wait", RX + 4, 1, 1, 100]])
        if not r[0][1]:
            raise RuntimeError("receive chain does not start")

    def rx_stop(self):
        self.bus.run([["w", RX, 2]])

    def rx_clear(self):
        self.bus.run([["w", RX, 8]])

    def rx_slip(self, stream):
        self.bus.run([["w", RX, 0x10 << stream]])

    def rx_status(self):
        s = self.bus.run([["r", RX + 4, 1]])[0][0]
        return {"running": s & 1, "lock": [s >> 2 & 1, s >> 3 & 1], "inv": [s >> 4 & 1, s >> 5 & 1],
                "ovf": [s >> 6 & 1, s >> 7 & 1]}

    NAMES = ("frames", "bad", "flagged", "undetected", "bytes_wrong", "codewords", "cw_failed", "corrected",
             "slips", "windows", "mis", "lock_losses", "ring")

    def rx_counters(self):
        res = self.bus.run([["w", RX, 4], ["wait", RX + 4, 2, 2, 100], ["r", RX + 0x40, 4],
                            ["r", RX + 0x100, 13], ["r", RX + 0x140, 13]])
        g = res[1]
        return ({"raw": g[0] | g[1] << 32, "symbols": g[2] | g[3] << 32},
                [dict(zip(self.NAMES, v)) for v in res[2:4]])

    DMA_BITS = ("reading", "writing", "write_idle", "read_error", "write_error", "full0", "full1",
                "fifo_ovf0", "fifo_ovf1", "drained")

    def rx_dma_status(self):
        v = self.bus.run([["r", DMA + 0x18, 1], ["r", DMA + 0x1C, 1], ["r", DMA + 0x20, 4]])
        st = {k: v[0][0] >> i & 1 for i, k in enumerate(self.DMA_BITS)}
        st.update(words_read=v[1][0], out_words=v[2][0:2], out_frames=v[2][2:4])
        return st

    def rx_dma(self, mem, words, nbytes, frames=None, out_words=None, timeout=10.0, settle=0.02):
        """Symbol words (hs_ccsds.pack_pairs) through the running chain by DMA:
        from a buffer in DDR into the chain at its own rate, frames of nbytes
        back into a buffer per stream. Waits (timeout) until all symbols are in
        the chain, then until per stream frames[s] frames are out, settle
        seconds at the most, then until the last write is done. mem hands out the buffers (PynqMem
        on the board). Returns ([records of stream 0, of stream 1], status,
        seconds from the start until the last symbol was in the chain)."""
        per = (nbytes + 7) // 8 + 1
        if out_words is None:
            out_words = per * (max(frames) if frames else len(words) // per) + 64
        inb, outs = mem.alloc(len(words)), [mem.alloc(out_words) for _ in range(2)]
        try:
            mem.write(inb, words)
            r = self.bus.run([["r", DMA + 0x18, 1],
                              ["w", DMA + 0x00, inb.addr], ["w", DMA + 0x04, len(words)],
                              ["w", DMA + 0x08, outs[0].addr], ["w", DMA + 0x0C, out_words],
                              ["w", DMA + 0x10, outs[1].addr], ["w", DMA + 0x14, out_words],
                              ["w", DMA + 0x18, 4], ["w", DMA + 0x18, 1]])
            if r[0][0] & 1:
                raise RuntimeError("the DMA is still reading")
            t0 = time.monotonic()
            while not self.bus.run([["wait", DMA + 0x18, 0x201, 0x200, 100]])[0][1]:
                if time.monotonic() - t0 > timeout:
                    raise RuntimeError(f"DMA input does not finish: {self.rx_dma_status()}")
            t_in = time.monotonic() - t0
            end = time.monotonic() + settle
            while time.monotonic() < end:
                n = self.bus.run([["r", DMA + 0x28, 2]])[0]
                if frames and all(n[s] >= frames[s] for s in range(2)):
                    break
                time.sleep(min(0.002, settle))
            self.bus.run([["wait", DMA + 0x18, 4, 4, 100]])
            st = self.rx_dma_status()
            recs = [self.records_of(mem.read(outs[s], min(st["out_words"][s], out_words)), nbytes) for s in range(2)]
            return recs, st, t_in
        finally:
            for buf in [inb] + outs:
                mem.free(buf)

    @staticmethod
    def records_of(words, nbytes):
        """Words the DMA wrote for a stream -> [(frame bytes, flagged, differs from the
        expected frame, frame number)] (record format: rtl/hsv_dma.v)."""
        k, n, out = 0, (nbytes + 7) // 8, []
        while k + n < len(words):
            st = words[k + n]
            if st >> 24 & 0xFF != 0xA5 or st & 0xFFFF != nbytes:
                raise ValueError(f"no status word at word {k + n}: {st:#018x}")
            data = b"".join(w.to_bytes(8, "little") for w in words[k:k + n])[:nbytes]
            out.append((data, bool(st >> 16 & 1), bool(st >> 17 & 1), st >> 32))
            k += n + 1
        return out

    def rx_ring(self, stream, start, count):
        """count ring words from number start on, with flags: [(word, flags)]."""
        base, out = RX + 0x4000 + 0x2000 * stream, []
        while count > 0:
            n = min(count, 1024 - start % 1024)
            d, f = self.bus.run([["r", base + 4 * (start % 1024), n], ["r", base + 0x1000 + 4 * (start % 1024), n]])
            out += list(zip(d, f))
            start, count = start + n, count - n
        return out

    @staticmethod
    def frames_of(ring, nbytes):
        """Ring words -> [(frame bytes, flagged)]; cut-off frames are left out."""
        out, cur = [], None
        for w, f in ring:
            if f & 1:
                cur = bytearray()
            if cur is None:
                continue
            cur += w.to_bytes(4, "little")
            if f & 2:
                if (len(cur) + 3) // 4 * 4 == (nbytes + 3) // 4 * 4:
                    out.append((bytes(cur[:nbytes]), bool(f & 4)))
                cur = None
        return out

    def fer_point(self, rate, ebn0, depth=1, seconds=10.0, seed=None, settle=0.05):
        """Concatenated code on the on-chip signal. ebn0 counts everything the
        code adds (inner rate, Reed-Solomon parity; not the marker)."""
        num, den = hc.RATE[rate]
        gain = GAIN[0]
        scale = round(gain / math.sqrt(2 * num / den * 223 / 255 * 10 ** (ebn0 / 10)))
        data = hc.rand_bytes(random.Random(4711), 223 * depth)
        sym, _ = hc.closed_loop(data, rate, depth)
        self.rx_setup(rate, depth, loop=True, gain=gain, scale=scale,
                      seed=seed_reg(seed))
        self.rx_loop(sym)
        self.rx_expect(data)
        self.rx_start()
        time.sleep(settle)
        self.rx_clear()
        end = time.monotonic() + seconds
        while time.monotonic() < end:                # (every access renews the agent's lease)
            time.sleep(max(0.0, min(20.0, end - time.monotonic())))
            g, st = self.rx_counters()
        self.rx_stop()
        return {"ebn0": ebn0, "raw": g["raw"] / max(g["symbols"], 1), "raw_theory": channel_theory(0, gain, scale), "streams": st}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--local", action="store_true")
    ap.add_argument("--agent")
    ap.add_argument("cmd", choices=("info", "ber", "fer", "decode"))
    ap.add_argument("--rate", default="1/2", choices=RATES)
    ap.add_argument("--ebn0", default="4")
    ap.add_argument("--seconds", type=float, default=10.0)
    ap.add_argument("--errors", type=int, default=0)
    ap.add_argument("--lanes", type=int, default=4,
                    help="ber: lanes that run, 0 = all (default 4: all 13 at full activity are estimated\n"
                         "at 7.6 W, over the junction limit without a heat sink; results/post_route.md)")
    ap.add_argument("--qmode", default="15", choices=QMODE)
    ap.add_argument("--depth", type=int, default=1)
    ap.add_argument("--frames", type=int, default=20)
    a = ap.parse_args()
    if a.agent:
        if a.cmd == "decode":
            raise SystemExit("decode needs DMA buffers in the board's memory: run it on the board (--local)")
        with AgentSession(a.agent) as bus:
            command(a, Board(bus))
    else:
        command(a, Board(LocalBus()))


def command(a, b):
    rate, points = RATES[a.rate], [float(x) for x in a.ebn0.split(",")]
    if a.cmd == "info":
        for k, v in b.info().items():
            print(f"{k:18s} {v}")
    elif a.cmd == "ber":
        b.ber_lanes(min(a.lanes, b.lanes) if a.lanes > 0 else b.lanes)
        print("Eb/N0     bits      errors   BER        channel    theory     union bound")
        for e in points:
            p = b.ber_point(rate, e, QMODE[a.qmode], a.seconds, a.errors)
            ub = f"{p['union_bound']:.3e}" if p["union_bound"] is not None else "-"
            print(f"{e:5.2f}  {p['bits']:.3e} {p['errs']:9d}  {p['ber']:.3e}  {p['raw']:.4e} {p['raw_theory']:.4e}  {ub}", flush=True)
    elif a.cmd == "fer":
        for e in points:
            p = b.fer_point(rate, e, a.depth, a.seconds)
            print(f"{e:5.2f} dB  channel {p['raw']:.4e} (theory {p['raw_theory']:.4e})")
            for s, c in enumerate(p["streams"]):
                print(f"   stream {s}: {c['frames']} frames, {c['bad']} wrong, {c['flagged']} flagged, {c['undetected']} wrong "
                      f"and not flagged; {c['codewords']} codewords, {c['cw_failed']} failed, {c['corrected']} symbols "
                      f"corrected; {c['lock_losses']} lock losses, {c['slips']} slips", flush=True)
    else:
        num, den = hc.RATE[rate]
        esn0 = points[0] + 10 * math.log10(num / den * 223 / 255)
        rng = random.Random(a.frames)
        frames, soft = [], []
        for s in range(2):
            frames.append([hc.rand_bytes(rng, 223 * a.depth) for _ in range(a.frames)])
            tail = hc.cr.bits_msb(hc.cr.ASM) + [rng.randrange(2) for _ in range(800)]
            bits = [x for f in frames[s] for x in hc.frame_bits(f, a.depth)] + tail
            soft.append(hc.quantise(hc.encode(bits, rate), esn0, rng))
        words = hc.pack_pairs(*soft)
        b.rx_setup(rate, a.depth)
        b.rx_start()
        recs, st, t_in = b.rx_dma(DmaMem(), words, 223 * a.depth, frames=[a.frames] * 2)
        b.rx_stop()
        for s in range(2):
            ok = sum(f in frames[s] for f, _, _, _ in recs[s])
            print(f"stream {s}: {len(frames[s])} frames sent, {len(recs[s])} received, {ok} of them right, "
                  f"{sum(fl for _, fl, _, _ in recs[s])} flagged")
        print(f"{16 * len(words)} symbols in {t_in * 1e3:.2f} ms ({16 * len(words) / max(t_in, 1e-9) / 1e6:.1f} Msymbol/s, "
              f"with this program's polling); DMA {st}")


DmaMem = PynqMem            # (the simulation puts its memory model here)


if __name__ == "__main__":
    main()
